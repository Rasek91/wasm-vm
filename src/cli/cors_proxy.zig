//! `wasm-vm cors-proxy`: a small HTTP proxy that adds CORS headers, for the page's fetch network
//! (`#net=fetch&proxy=http://127.0.0.1:8082/`). Package mirrors (deb.debian.org,
//! dl-cdn.alpinelinux.org and the others) send no CORS headers, so the page's fetch() can't read
//! them; through this proxy it can.
//!
//! A request is `GET` or `HEAD /[<token>/]<url>`, the URL as it is (`/https://host/path?query`)
//! or percent-encoded (`/https%3A%2F%2Fhost%2Fpath`); `OPTIONS` answers the browser's CORS
//! preflight. The proxy fetches the URL (http or https; it follows up to 5 redirects itself,
//! checking each), and streams the response back with `Access-Control-Allow-Origin` and the
//! headers apt and apk read exposed (Content-Length, Content-Range, ETag, Last-Modified...). It
//! passes on the request headers that make downloads resumable and cacheable (Range, If-Range,
//! If-Modified-Since, If-None-Match, Cache-Control...), never cookies or credentials.
//!
//! Safe by default, so it doesn't become an open proxy:
//! - it listens on 127.0.0.1; any other address needs a token (`--token-file`, `--token-env`) or
//!   an allow-list (`--allow <host> --allow-only`), or it refuses to start;
//! - only http:// and https:// URLs, to ports 80 and 443 (others with `--allow port:N`);
//! - the egress policy of `wasm-vm wisp` (src/wisp/policy.zig): private, loopback, link-local
//!   (cloud metadata) and other non-public addresses are refused unless `--allow` names them,
//!   every address a name resolves to is checked, and the proxy connects only to a checked one
//!   (so a name pointed at a private address stays blocked); with `--deny-local-nets` the networks
//!   this machine is on too, whose addresses may be public;
//! - only GET and HEAD; `--origin` limits the pages that may use it;
//! - it answers fetch() only: a browser that opens or frames one of its URLs (Sec-Fetch-Mode and
//!   -Dest say so) gets a 403, and every answer is sandboxed (Content-Security-Policy), so a
//!   server's HTML never runs as a page of the proxy's own origin, which could use the proxy
//!   without an Origin header;
//! - for the same reason a request without an Origin must name the proxy by an address, as
//!   localhost or by a `--public-host` (DNS rebinding: a page whose name now points here);
//! - one request in is one request out: a URL (decoded, or a redirect's) with a space, a control
//!   or a non-ASCII byte, or a header value with a line break, could end the request line or the
//!   header early and start another request on the connection to the server, which is refused (and
//!   so is a server's answer with a line break in a header);
//! - nobody keeps a connection for nothing (`Timeouts`), and at `--max-conns` a new one takes the
//!   place of the one that has waited longest for a request.
//!
//! The proxy sees what the guest fetches in plain text: under #net=fetch TLS ends in the page
//! anyway, and the proxy makes its own https connection to the server.
//!
//! `--registry` makes it a proxy for the page's OCI pull too (`#oci=<ref>&proxy=...`: the page
//! fetches the registry's, and its token endpoint's, URLs as `/<url>`, as for #net=fetch): it
//! passes the page's `Authorization` header on (the anonymous token or the one the credentials
//! got, on the registry's requests; the credentials of `&auth=`, on the token endpoint's) to the
//! URL asked for only, never along a redirect to another host (a blob's CDN), and passes the
//! registry's `WWW-Authenticate` challenge and `Docker-Content-Digest` back, readable by the page.
//! Blob redirects are followed here (each checked by the policy), so the page never needs the
//! CDN's CORS either. The challenge's realm is left as it is: the page sends the token request
//! through the proxy itself (and checks the real token URL before it gives it credentials).

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const net = Io.net;
const http = std.http;
const sentWithBody = @import("serve.zig").sentWithBody;
const wisp = @import("wisp");
const wisp_cli = @import("wisp.zig");
const Policy = wisp.policy.Policy;
const log = std.log.scoped(.cors_proxy);

pub const usage =
    \\usage: wasm-vm cors-proxy [options]
    \\  --addr <ip>         address to listen on (default: 127.0.0.1). Any other address needs
    \\                      a token or --allow-only: no open proxy on a network
    \\  --port <port>       port to listen on (default: 8082)
    \\  --token-file <f>    file holding a token (>= 16 characters of A-Z a-z 0-9 . _ ~ -) that
    \\                      requests must start with: /<token>/https://...
    \\  --token-env <name>  environment variable holding the token
    \\  --allow <rule>      allow a CIDR / IP (lifts the default denial of private, loopback and
    \\                      link-local ranges), a port (port:8080; default: 80 and 443 only) or a
    \\                      hostname (deb.debian.org, *.debian.org; with --allow-only); repeatable
    \\  --deny <rule>       deny a CIDR / IP, port or hostname; wins over --allow; repeatable
    \\  --allow-only        allow only the hosts and CIDRs --allow names (port rules don't
    \\                      count: the ports are 80, 443 and the allowed ones anyway)
    \\  --deny-local-nets   deny the networks this machine is on and its own addresses, public
    \\                      ones too (a LAN's IPv6, a VPS), and follow their changes; an
    \\                      --allow CIDR lifts it
    \\  --origin <origin>   allowed page Origin (e.g. https://user.github.io); repeatable;
    \\                      default: any
    \\  --public-host <name>  a name this proxy is reached by (behind a reverse proxy) for requests
    \\                      without an Origin (curl, a page on the same name); repeatable.
    \\                      Always: localhost, IP addresses and the names of --origin
    \\  --max-conns <n>     connections at once (default: 64); a new one takes the place of an idle one
    \\  --registry          also for the page's OCI pull (#oci=<ref>&proxy=...): pass the page's
    \\                      Authorization header on (to the URL asked for, never along a redirect
    \\                      to another host) and the registry's WWW-Authenticate back
    \\The page uses it with #net=fetch&proxy=http://127.0.0.1:8082/ (with a token:
    \\proxy=http://127.0.0.1:8082/<token>/), all hosts or the ones &proxyhosts= lists, e.g.
    \\  wasm-vm cors-proxy --allow deb.debian.org --allow security.debian.org --allow-only
    \\The proxy sees the guest's requests and responses in plain text (TLS ends in the page); with
    \\--registry, the images pulled through it and their tokens (and the credentials of &auth=).
    \\
;

pub const Options = struct {
    addr: []const u8 = "127.0.0.1",
    port: u16 = 8082,
    token_file: ?[]const u8 = null,
    token_env: ?[]const u8 = null,
    allow: []const wisp.policy.Rule = &.{},
    deny: []const wisp.policy.Rule = &.{},
    allow_only: bool = false,
    deny_local_nets: bool = false,
    origins: []const []const u8 = &.{},
    public_hosts: []const []const u8 = &.{},
    max_connections: u32 = 64,
    registry: bool = false,
};

pub fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8) error{ InvalidArgs, OutOfMemory }!Options {
    var options: Options = .{};
    var allow: std.ArrayList(wisp.policy.Rule) = .empty;
    var deny: std.ArrayList(wisp.policy.Rule) = .empty;
    var origins: std.ArrayList([]const u8) = .empty;
    var public_hosts: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (std.mem.eql(u8, flag, "--allow-only")) {
            options.allow_only = true;
            continue;
        }
        if (std.mem.eql(u8, flag, "--deny-local-nets")) {
            options.deny_local_nets = true;
            continue;
        }
        if (std.mem.eql(u8, flag, "--registry")) {
            options.registry = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.InvalidArgs;
        const value = args[i];
        if (std.mem.eql(u8, flag, "--addr")) {
            _ = net.IpAddress.parse(value, 0) catch return error.InvalidArgs;
            options.addr = value;
        } else if (std.mem.eql(u8, flag, "--port")) {
            options.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--token-file")) {
            options.token_file = value;
        } else if (std.mem.eql(u8, flag, "--token-env")) {
            if (value.len == 0) return error.InvalidArgs;
            options.token_env = value;
        } else if (std.mem.eql(u8, flag, "--allow")) {
            try allow.append(arena, wisp.policy.Rule.parse(value) catch return error.InvalidArgs);
        } else if (std.mem.eql(u8, flag, "--deny")) {
            try deny.append(arena, wisp.policy.Rule.parse(value) catch return error.InvalidArgs);
        } else if (std.mem.eql(u8, flag, "--origin")) {
            try origins.append(arena, value);
        } else if (std.mem.eql(u8, flag, "--public-host")) {
            net.HostName.validate(value) catch return error.InvalidArgs;
            try public_hosts.append(arena, value);
        } else if (std.mem.eql(u8, flag, "--max-conns")) {
            options.max_connections = std.fmt.parseInt(u32, value, 10) catch return error.InvalidArgs;
            if (options.max_connections == 0) return error.InvalidArgs;
        } else return error.InvalidArgs;
    }
    if (options.token_file != null and options.token_env != null) return error.InvalidArgs;
    options.allow = allow.items;
    options.deny = deny.items;
    options.origins = origins.items;
    options.public_hosts = public_hosts.items;
    return options;
}

/// Whether the proxy may listen on `address` with these options: a loopback address always,
/// any other only with a token or an allow-list of hosts or CIDRs (`allow_list`: the policy
/// restricts the addresses; port rules alone don't).
pub fn safeToListen(address: net.IpAddress, token: bool, allow_list: bool) bool {
    return token or allow_list or isLoopback(address);
}

fn isLoopback(address: net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &(.{0} ** 15 ++ .{1})),
    };
}

/// Serves until the process is killed.
pub fn run(gpa: std.mem.Allocator, io: Io, options: Options, env: *const std.process.Environ.Map) !void {
    var contents: []u8 = &.{};
    defer gpa.free(contents);
    var token: ?[]const u8 = null;
    if (options.token_file) |path| {
        contents = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096)) catch |err| {
            log.err("--token-file {s}: {t}", .{ path, err });
            return err;
        };
        token = std.mem.trim(u8, contents, " \t\r\n");
    } else if (options.token_env) |name| {
        token = std.mem.trim(u8, env.get(name) orelse {
            log.err("--token-env {s}: the variable is not set", .{name});
            return error.InvalidToken;
        }, " \t\r\n");
    }
    if (token) |t| if (!wisp_cli.validToken(t)) {
        log.err("the token must be 16 to 256 characters of A-Z a-z 0-9 . _ ~ -", .{});
        return error.InvalidToken;
    };

    const address = try net.IpAddress.parse(options.addr, options.port);
    var policy: Policy = .{ .allow = options.allow, .deny = options.deny, .allow_only = options.allow_only };
    if (!safeToListen(address, token != null, policy.restrictsAddresses())) {
        log.err("--addr {s} is not a loopback address: anyone who reaches it could use the proxy. " ++
            "Give it a token (--token-file, --token-env) or an allow-list (--allow <host> ... --allow-only)", .{options.addr});
        return error.OpenProxy;
    }

    var local: wisp.localnets.LocalNets = undefined;
    if (options.deny_local_nets) {
        try wisp_cli.startLocalNets(&local, gpa, io);
        policy.local = &local;
    }
    defer if (options.deny_local_nets) local.deinit();
    var watching: ?Io.Future(Io.Cancelable!void) = if (options.deny_local_nets) try io.concurrent(wisp.localnets.LocalNets.watch, .{&local}) else null;
    defer if (watching) |*w| w.cancel(io) catch {};

    var proxy: Proxy = try .init(gpa, io, .{
        .policy = policy,
        .token = token,
        .origins = options.origins,
        .public_hosts = options.public_hosts,
        .max_connections = options.max_connections,
        .registry = options.registry,
    });
    defer proxy.deinit();
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    log.info("listening on http://{f}/ ({s}, {d} allow / {d} deny rules{s}, {d} origins{s}): use #net=fetch&proxy=http://{f}/{s}{s}", .{
        address,
        if (token != null) "token required" else "no token",
        options.allow.len,
        options.deny.len,
        if (options.allow_only) ", allow-only" else "",
        options.origins.len,
        if (options.registry) ", registry" else "",
        address,
        if (token != null) "<token>/" else "",
        if (options.registry) " or #oci=<ref>&proxy=..." else "",
    });
    try proxy.serve(&listener);
}

pub const Config = struct {
    policy: Policy = .{},
    /// What request paths must start with (/<token>/); null: nothing.
    token: ?[]const u8 = null,
    /// Allowed `Origin` values; empty allows any. Requests without an Origin (not from a page)
    /// are allowed either way.
    origins: []const []const u8 = &.{},
    /// Names the proxy is reached by, besides localhost and IP addresses (see `Proxy.knownHost`).
    public_hosts: []const []const u8 = &.{},
    max_connections: u32 = 64,
    /// For the page's OCI pull too: Authorization passed on (not along redirects to another
    /// host), WWW-Authenticate and Docker-Content-Digest back.
    registry: bool = false,
    timeouts: Timeouts = .{},
};

pub const Timeouts = struct {
    /// For a request's head (and the body of one that has it, a POST: it is read and refused).
    head: Io.Duration = .fromSeconds(10),
    /// Between two requests on a connection.
    idle: Io.Duration = .fromSeconds(60),
    /// To connect to the server, TLS too. (Looking its name up has the resolver's own limits.)
    connect: Io.Duration = .fromSeconds(30),
    /// For the head of the server's answer.
    answer: Io.Duration = .fromSeconds(30),
    /// For the next bytes of the answer's body, however long all of it takes.
    stall: Io.Duration = .fromSeconds(60),
    /// The same for the client, which takes none. Longer: a page takes its download only as fast as
    /// the guest does, and the guest may be paused.
    client_stall: Io.Duration = .fromSeconds(300),
};

/// Request headers passed on to the server (the browser's User-Agent too, as the one header
/// http.Client writes).
const forwarded = [_][]const u8{
    "accept",            "accept-language", "range",               "if-range",
    "if-modified-since", "if-none-match",   "if-unmodified-since", "cache-control",
    "pragma",
};

/// Response headers passed back (Content-Length is the response's own); a page may read them.
const passed_back = [_][]const u8{
    "content-type",     "content-range",       "accept-ranges", "etag", "last-modified",
    "cache-control",    "expires",             "date",          "age",  "content-encoding",
    "content-language", "content-disposition",
};
/// And with --registry.
const passed_back_registry = [_][]const u8{ "www-authenticate", "docker-content-digest", "docker-distribution-api-version" };
const exposed = "Content-Length, Content-Type, Content-Range, Accept-Ranges, ETag, Last-Modified, " ++
    "Cache-Control, Expires, Date, Age, Content-Encoding, Content-Language, Content-Disposition, X-Cors-Proxy-Error";
const exposed_registry = exposed ++ ", WWW-Authenticate, Docker-Content-Digest, Docker-Distribution-Api-Version";

const max_redirects = 5;
/// Tries more for a request on a kept connection the server closed meanwhile.
const max_retries = 3;
const max_url = 8 << 10;
/// How often timeouts are checked.
const tick_interval: Io.Duration = .fromMilliseconds(500);
/// The largest body of a redirect that is read to keep the connection to the server.
const max_redirect_body = 64 << 10;

/// A client's connection. Its reads and writes block in std's HTTP code, so `Proxy.watch` keeps
/// the time: it shuts down the socket that a deadline is for, which ends the read or write.
const Visitor = struct {
    node: std.DoublyLinkedList.Node = .{},
    stream: net.Stream,
    /// Awake ns since when it has had no request (nor all of its head), null while it has one.
    waiting: ?i64,
    deadline: ?i64 = null,
    /// What is shut down at the deadline: the client's connection, or the one to the server.
    on: net.Stream,
    expired: bool = false,
    /// It had to make room for another (it's off the list).
    evicted: bool = false,
};

pub const Proxy = struct {
    io: Io,
    config: Config,
    client: http.Client,
    /// The connections (`Visitor`), at most `max_connections`; the oldest first.
    visitors: std.DoublyLinkedList = .{},
    visitor_count: u32 = 0,
    /// For `visitors` and what's in them. A socket is closed only when no deadline is on it.
    mutex: Io.Mutex = .init,
    /// It listens on a loopback address (`serve`).
    loopback: bool = true,

    pub fn init(gpa: std.mem.Allocator, io: Io, config: Config) !Proxy {
        var p: Proxy = .{
            .io = io,
            .config = config,
            .client = .{ .allocator = gpa, .io = io, .read_buffer_size = 16 << 10 },
        };
        // The system's CA certificates, once: connections to https servers are made here with
        // the address the policy checked, so http.Client doesn't load them itself.
        const t = Io.Clock.real.now(io);
        p.client.ca_bundle.rescan(gpa, io, t) catch |err| {
            log.err("loading the system's CA certificates: {t}", .{err});
            return err;
        };
        p.client.now = t;
        return p;
    }

    pub fn deinit(p: *Proxy) void {
        p.client.deinit();
    }

    pub fn serve(p: *Proxy, listener: *net.Server) Io.Cancelable!void {
        const io = p.io;
        p.loopback = isLoopback(listener.socket.address);
        var group: Io.Group = .init;
        defer group.cancel(io);
        group.concurrent(io, watch, .{p}) catch |err| log.err("no timeouts: {t}", .{err});
        while (true) {
            const stream = listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            group.concurrent(io, serveConnection, .{ p, stream }) catch {
                stream.close(io);
            };
        }
    }

    /// Ends what is past its deadline.
    fn watch(p: *Proxy) Io.Cancelable!void {
        while (true) {
            try p.io.sleep(tick_interval, .awake);
            try p.mutex.lock(p.io);
            defer p.mutex.unlock(p.io);
            const t = now(p.io);
            var it = p.visitors.first;
            while (it) |node| : (it = node.next) {
                const v: *Visitor = @fieldParentPtr("node", node);
                if (t <= v.deadline orelse continue) continue;
                v.deadline = null;
                v.expired = true;
                v.on.shutdown(p.io, .both) catch {};
            }
        }
    }

    /// Takes a new connection in, for the one that has waited longest for a request if there are
    /// `max_connections` (its browser opens another when it needs one). False if all are at work.
    fn enter(p: *Proxy, v: *Visitor) bool {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (p.visitor_count >= p.config.max_connections) {
            var oldest: ?*Visitor = null;
            var it = p.visitors.first;
            while (it) |node| : (it = node.next) {
                const other: *Visitor = @fieldParentPtr("node", node);
                const since = other.waiting orelse continue;
                if (oldest == null or since < oldest.?.waiting.?) oldest = other;
            }
            const out = oldest orelse return false;
            out.evicted = true;
            out.stream.shutdown(p.io, .both) catch {};
            p.remove(out);
        }
        p.visitors.append(&v.node);
        p.visitor_count += 1;
        return true;
    }

    fn leave(p: *Proxy, v: *Visitor) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (!v.evicted) p.remove(v);
    }

    fn remove(p: *Proxy, v: *Visitor) void {
        p.visitors.remove(&v.node);
        p.visitor_count -= 1;
    }

    /// Starts the time for the next read or write on `stream`.
    fn arm(p: *Proxy, v: *Visitor, stream: net.Stream, limit: Io.Duration) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        v.on = stream;
        v.expired = false;
        v.deadline = now(p.io) + @as(i64, @intCast(limit.toNanoseconds()));
    }

    /// Stops it; true if it was up (and the stream is shut down).
    fn disarm(p: *Proxy, v: *Visitor) bool {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        v.deadline = null;
        return v.expired;
    }

    /// The connection has a request now, or (`false`) waits for the next. False if it is lost.
    fn working(p: *Proxy, v: *Visitor, is: bool) bool {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        v.waiting = if (is) null else now(p.io);
        v.deadline = null;
        return !v.expired and !v.evicted;
    }

    fn serveConnection(p: *Proxy, stream: net.Stream) Io.Cancelable!void {
        const io = p.io;
        defer stream.close(io);
        var recv_buffer: [16 << 10]u8 = undefined;
        var send_buffer: [16 << 10]u8 = undefined;
        var reader = stream.reader(io, &recv_buffer);
        var writer = stream.writer(io, &send_buffer);
        // The client's side of `client_stall`: the kernel's limit for data that the other end doesn't
        // acknowledge or has no room for. (A deadline on the write would not see the client take
        // some of it: a write returns when all of it is in the socket's buffer.)
        const ms: c_uint = @intCast(p.config.timeouts.client_stall.toMilliseconds());
        _ = linux.setsockopt(stream.socket.handle, linux.IPPROTO.TCP, linux.TCP.USER_TIMEOUT, std.mem.asBytes(&ms), @sizeOf(c_uint));
        var visitor: Visitor = .{ .stream = stream, .waiting = now(io), .on = stream };
        if (!p.enter(&visitor)) {
            writer.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\nconnection: close\r\ncontent-length: 0\r\n") catch {};
            for (isolation) |h| writer.interface.print("{s}: {s}\r\n", .{ h.name, h.value }) catch {};
            writer.interface.writeAll("\r\n") catch {};
            writer.interface.flush() catch {};
            return;
        }
        defer p.leave(&visitor);
        var server: http.Server = .init(&reader.interface, &writer.interface);
        var first = true;
        while (server.reader.state == .ready) : (first = false) {
            if (!first) {
                if (!p.working(&visitor, false)) return;
                p.arm(&visitor, stream, p.config.timeouts.idle);
                reader.interface.fill(1) catch return;
            }
            p.arm(&visitor, stream, p.config.timeouts.head);
            var request = server.receiveHead() catch return;
            // Refused (a POST: 405), and the rest of the connection is its body: read, without a look at it, so
            // that closing doesn't take the answer away from a client that still sends, within the
            // head's time. (http.Server's own way to skip a body asserts that it is all there, which
            // is up to the client.) Never left for the next receiveHead: a request in the body of a GET would
            // be answered too, and a reverse proxy gives that answer to somebody else.
            if (sentWithBody(&request.head)) {
                request.head.keep_alive = false;
                p.handle(&visitor, &request) catch return;
                stream.shutdown(io, .send) catch return;
                _ = reader.interface.discardRemaining() catch {};
                return;
            }
            if (!p.working(&visitor, true)) return;
            p.handle(&visitor, &request) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
        }
    }

    /// One request; an error closes the connection.
    fn handle(p: *Proxy, visitor: *Visitor, request: *http.Server.Request) !void {
        var origin: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        var fetch: FetchMetadata = .{};
        var preflight_headers: ?[]const u8 = null;
        var private_network = false;
        var user_agent: []const u8 = "wasm-vm-cors-proxy";
        var authorization: ?[]const u8 = null;
        var passed: [forwarded.len]http.Header = undefined;
        var nf: usize = 0;
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                origin = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "host")) {
                host = h.value;
            } else if (startsWithIgnoreCase(h.name, "sec-fetch-")) {
                fetch.add(h);
            } else if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-headers")) {
                preflight_headers = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-private-network")) {
                private_network = std.ascii.eqlIgnoreCase(h.value, "true");
            } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                user_agent = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                if (p.config.registry) authorization = h.value;
            } else for (forwarded) |name| {
                if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
                if (nf < passed.len) {
                    passed[nf] = .{ .name = name, .value = h.value };
                    nf += 1;
                }
                break;
            }
        }
        var cors: Cors = .{ .registry = p.config.registry };
        if (p.config.origins.len > 0) {
            if (origin) |o| {
                for (p.config.origins) |allowed| {
                    if (std.mem.eql(u8, o, allowed)) break;
                } else return fail(request, &cors, .forbidden, "wasm-vm cors-proxy: pages of {s} may not use this proxy\n", .{o});
                cors.origin = o;
            }
        }

        const target = request.head.target;
        if (std.mem.eql(u8, target, "/healthz")) return request.respond("ok\n", .{ .extra_headers = cors.headers() });
        if (fetch.document) return fail(request, &cors, .forbidden, "wasm-vm cors-proxy: this proxy is for a page's fetch(), not for opening a URL in the browser\n", .{});
        // Without an Origin: not from a page (curl), or from one that doesn't have to say which:
        // an image or script of any page, or a fetch() of a page on the proxy's own origin.
        if (origin == null) {
            if (p.config.origins.len > 0 and fetch.present and !(fetch.same_origin and p.originHost(host)))
                return fail(request, &cors, .forbidden, "wasm-vm cors-proxy: only the pages --origin lists may use this proxy, and this request doesn't say which it is from\n", .{});
            if (!p.knownHost(host)) return fail(request, &cors, .forbidden, "wasm-vm cors-proxy: this proxy isn't known as {s} (--public-host adds a name)\n", .{host.?});
        }
        var url_buffer: [max_url]u8 = undefined;
        const url = parseTarget(target, p.config.token, &url_buffer) catch |err| switch (err) {
            error.Unauthorized => return fail(request, &cors, .unauthorized, "wasm-vm cors-proxy: no token or a wrong one: requests are /<token>/<url>\n", .{}),
            error.BadUrl => return fail(request, &cors, .bad_request, "wasm-vm cors-proxy: requests are /{s}<http or https URL>\n", .{if (p.config.token != null) "<token>/" else ""}),
            error.UnescapedUrl => return fail(request, &cors, .bad_request, "wasm-vm cors-proxy: the URL has a space, a control or a non-ASCII character: " ++
                "percent-encode it (%20, or %2520 in a URL that is encoded as a whole)\n", .{}),
        };

        if (sentWithBody(&request.head) and !request.head.method.requestHasBody())
            return fail(request, &cors, .bad_request, "wasm-vm cors-proxy: a {t} has no body\n", .{request.head.method});
        switch (request.head.method) {
            .OPTIONS => return preflight(request, &cors, preflight_headers, private_network),
            .GET, .HEAD => {},
            else => return fail(request, &cors, .method_not_allowed, "wasm-vm cors-proxy: only GET and HEAD\n", .{}),
        }
        const headers = passed[0..nf];
        const safe = for (headers) |h| {
            if (!safeValue(h.value)) break false;
        } else safeValue(user_agent) and safeValue(authorization orelse "");
        if (!safe) return fail(request, &cors, .bad_request, "wasm-vm cors-proxy: a request header has a line break or a NUL in it\n", .{});
        return p.forward(visitor, request, &cors, url, headers, user_agent, authorization);
    }

    /// Whether a request without an Origin may name the proxy as `host` (its Host header). A page
    /// on evil.test whose name then points to the proxy's address (DNS rebinding) is on the
    /// proxy's origin for the browser, so it fetches without an Origin and reads the answers; over
    /// http:// to such a name there is no Sec-Fetch-* either. Its Host is still evil.test. (An
    /// address can't be rebound.) Not looked at where it protects nothing: with a token, which such
    /// a page doesn't know, and on a network address that any page may use.
    fn knownHost(p: *const Proxy, host: ?[]const u8) bool {
        if (p.config.token != null or (!p.loopback and p.config.origins.len == 0)) return true;
        // (Browsers always send one.)
        const name = hostName(host orelse return true);
        if (name.len > 2 and name[0] == '[' and name[name.len - 1] == ']') return if (net.IpAddress.parseIp6(name[1 .. name.len - 1], 0)) |_| true else |_| false;
        if (net.IpAddress.parseIp4(name, 0)) |_| return true else |_| {}
        if (std.ascii.eqlIgnoreCase(name, "localhost")) return true;
        for (p.config.public_hosts) |known| if (std.ascii.eqlIgnoreCase(name, known)) return true;
        return p.originHost(host);
    }

    /// Whether `host` is that of an `--origin`: the page and the proxy behind one reverse proxy.
    fn originHost(p: *const Proxy, host: ?[]const u8) bool {
        const h = host orelse return false;
        for (p.config.origins) |origin| {
            const at = std.mem.indexOf(u8, origin, "://") orelse continue;
            if (std.ascii.eqlIgnoreCase(origin[at + 3 ..], h)) return true;
        }
        return false;
    }

    /// Fetches `url` (following redirects) and streams the response back. `authorization` (with
    /// --registry) goes to `first_url`'s host only: a redirect to another (scheme, host, port)
    /// drops it for the rest of the chain, as a browser does.
    fn forward(p: *Proxy, visitor: *Visitor, request: *http.Server.Request, cors: *Cors, first_url: []u8, headers: []const http.Header, user_agent: []const u8, first_authorization: ?[]const u8) !void {
        const io = p.io;
        const method = request.head.method;
        var urls: [2][max_url]u8 = undefined;
        var url: []const u8 = first_url;
        var redirects: u32 = 0;
        var authorization = first_authorization;
        var first_host: [net.HostName.max_len]u8 = undefined;
        var first: ?Origin = null;
        while (true) {
            const uri = std.Uri.parse(url) catch return fail(request, cors, .bad_request, "wasm-vm cors-proxy: not a URL: {s}\n", .{url});
            var host_buffer: [net.HostName.max_len]u8 = undefined;
            const dest = destination(uri, &host_buffer) catch return fail(request, cors, .bad_request, "wasm-vm cors-proxy: only http and https URLs with a host, not {s}\n", .{url});
            var addresses: [16]net.IpAddress = undefined;
            const n = resolve(io, &p.config.policy, &dest, &addresses) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Blocked => {
                    log.info("{t} {s}:{d}: refused by the policy", .{ method, dest.host, dest.port });
                    return fail(request, cors, .forbidden, "wasm-vm cors-proxy: {s} port {d} is not allowed (private and local addresses, ports but 80 and 443, " ++
                        "and with --allow-only the hosts not listed are refused)\n", .{ dest.host, dest.port });
                },
                error.Unresolvable => return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s} doesn't resolve\n", .{dest.host}),
            };
            if (first) |o| {
                if (!o.same(&dest)) authorization = null;
            } else first = .of(&dest, &first_host);
            p.refreshClock();
            var upstream: Fetch = undefined;
            p.open(visitor, &upstream, method, uri, &dest, addresses[0..n], headers, user_agent, authorization) catch |err| {
                log.info("{t} {s}:{d}: {t}", .{ method, dest.host, dest.port, err });
                if (err == error.Canceled) return error.Canceled;
                if (err == error.Timeout) return fail(request, cors, .gateway_timeout, "wasm-vm cors-proxy: {s}: no answer from the server in time\n", .{url});
                return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: {t}\n", .{ url, err });
            };
            defer p.finish(visitor, &upstream);
            const head = &upstream.response.head;
            const status = @intFromEnum(head.status);
            if (head.location != null and switch (status) {
                301, 302, 303, 307, 308 => true,
                else => false,
            }) {
                if (redirects == max_redirects) return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: more than {d} redirects\n", .{ url, max_redirects });
                // The next URL, resolved against this one, written out in the other buffer.
                const next = &urls[redirects % 2];
                var aux: [max_url]u8 = undefined;
                const location = head.location.?;
                if (location.len > aux.len) return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: a redirect too long\n", .{url});
                const resolved = resolveRedirect(uri, location, &aux) catch return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: a redirect to a bad URL\n", .{url});
                var w: Io.Writer = .fixed(next);
                resolved.writeToStream(&w, .{ .scheme = true, .authority = true, .path = true, .query = true }) catch
                    return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: a redirect too long\n", .{url});
                if (!escaped(w.buffered())) return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s}: a redirect to a bad URL\n", .{url});
                url = w.buffered();
                redirects += 1;
                continue;
            }
            // The page answers a registry's challenge with its credentials, and can't tell that this
            // one is of another host, which the registry redirects to: not passed back.
            if (p.config.registry and head.status == .unauthorized and !first.?.same(&dest))
                return fail(request, cors, .unauthorized, "wasm-vm cors-proxy: {s} (where the registry redirects to) wants credentials: they only go to the registry itself\n", .{dest.host});
            return p.respond(visitor, request, cors, &upstream, &dest);
        }
    }

    /// Gives the connection to the server back for the next request, unless the rest of the answer
    /// is still on it. (http.Client would read all of that, however long it is, and take a 304's
    /// Content-Length for a body.)
    fn finish(p: *Proxy, visitor: *Visitor, fetch: *Fetch) void {
        const connection = fetch.request.connection.?;
        const reader = &fetch.request.reader;
        if (reader.state == .received_head and fetch.request.method.responseHasBody()) {
            if (!hasBody(fetch.response.head.status)) {
                reader.state = .ready;
            } else if ((fetch.response.head.content_length orelse std.math.maxInt(u64)) > max_redirect_body) {
                connection.closing = true;
            } else {
                p.arm(visitor, connection.stream_reader.stream, p.config.timeouts.answer);
                _ = fetch.response.reader(&.{}).discardRemaining() catch {};
                if (p.disarm(visitor)) connection.closing = true;
            }
        }
        fetch.request.deinit();
    }

    const Fetch = struct {
        request: http.Client.Request,
        response: http.Client.Response,
    };

    /// Connects to the first of `addresses` that answers, sends the request and receives the
    /// response's head into `fetch` (in place: the response points to the request).
    fn open(p: *Proxy, visitor: *Visitor, fetch: *Fetch, method: http.Method, uri: std.Uri, dest: *const Destination, addresses: []const net.IpAddress, headers: []const http.Header, user_agent: []const u8, authorization: ?[]const u8) !void {
        // A connection kept from an earlier request may have been closed by the server meanwhile
        // (idle keep-alive connections are, after a few seconds on some): the request fails before
        // any answer then, and is sent again (GET and HEAD only, so that's safe); the failed
        // connection is closed, so the next try takes another or a new one.
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            return p.openOnce(visitor, fetch, method, uri, dest, addresses, headers, user_agent, authorization) catch |err| switch (err) {
                error.HttpConnectionClosing, error.WriteFailed, error.ReadFailed => if (tries < max_retries) continue else err,
                else => err,
            };
        }
    }

    fn openOnce(p: *Proxy, visitor: *Visitor, fetch: *Fetch, method: http.Method, uri: std.Uri, dest: *const Destination, addresses: []const net.IpAddress, headers: []const http.Header, user_agent: []const u8, authorization: ?[]const u8) !void {
        const connection = try p.connect(dest, addresses);
        fetch.request = p.client.request(method, uri, .{
            .connection = connection,
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .accept_encoding = .{ .override = "identity" },
                .authorization = if (authorization) |a| .{ .override = a } else .omit,
            },
            .extra_headers = headers,
        }) catch |err| {
            p.client.connection_pool.release(connection, p.io);
            return err;
        };
        errdefer {
            // (Not back into the pool: it failed.)
            if (fetch.request.connection) |c| c.closing = true;
            fetch.request.deinit();
        }
        p.arm(visitor, connection.stream_reader.stream, p.config.timeouts.answer);
        const answer = exchange(&fetch.request);
        if (p.disarm(visitor)) return error.Timeout;
        fetch.response = answer catch |err| {
            // (Not a connection that was closed, which `open` would try again.)
            const stopped = if (connection.stream_reader.err) |e| e == error.Canceled else if (connection.stream_writer.err) |e| e == error.Canceled else false;
            return if (stopped) error.Canceled else err;
        };
    }

    fn exchange(request: *http.Client.Request) !http.Client.Response {
        try request.sendBodiless();
        return request.receiveHead(&.{});
    }

    /// A connection to the server: one kept from an earlier request, or a new one to the first of
    /// `addresses` that answers. Each gets its share of the time, so one that is silent leaves
    /// some for the next.
    fn connect(p: *Proxy, dest: *const Destination, addresses: []const net.IpAddress) !*http.Client.Connection {
        const host: net.HostName = .{ .bytes = dest.host };
        if (p.client.connection_pool.findConnection(p.io, .{ .host = host, .port = dest.port, .protocol = dest.protocol })) |kept| return kept;
        const end = now(p.io) + @as(i64, @intCast(p.config.timeouts.connect.toNanoseconds()));
        var last: anyerror = error.ConnectionRefused;
        for (addresses, 0..) |address, i| {
            const left = end - now(p.io);
            if (left <= 0) return error.Timeout;
            var text: [64]u8 = undefined;
            return p.connectWithin(@divTrunc(left, @as(i64, @intCast(addresses.len - i))), .{
                .host = .{ .bytes = ipText(address, &text) },
                .port = dest.port,
                .protocol = dest.protocol,
                .proxied_host = host,
                .proxied_port = dest.port,
            }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    last = err;
                    continue;
                },
            };
        }
        return last;
    }

    /// http.Client's connect, canceled after `limit` ns: it has no timeout of its own, nor a socket
    /// yet that `watch` could shut down.
    fn connectWithin(p: *Proxy, limit: i64, options: http.Client.ConnectTcpOptions) !*http.Client.Connection {
        const io = p.io;
        var done: Io.Event = .unset;
        var future = try io.concurrent(connectTask, .{ p, options, &done });
        const end = now(io) + limit;
        while (!done.isSet()) {
            const left = end - now(io);
            if (left <= 0) break;
            done.waitTimeout(io, .{ .duration = .{ .raw = .fromNanoseconds(left), .clock = .awake } }) catch |err| switch (err) {
                // (Or woken for nothing.)
                error.Timeout => {},
                error.Canceled => {
                    if (future.cancel(io)) |connection| {
                        connection.closing = true;
                        p.client.connection_pool.release(connection, io);
                    } else |_| {}
                    return error.Canceled;
                },
            };
        }
        // (It may have made it at the last moment.)
        return future.cancel(io) catch |err| return if (err == error.Canceled) error.Timeout else err;
    }

    fn connectTask(p: *Proxy, options: http.Client.ConnectTcpOptions, done: *Io.Event) http.Client.ConnectTcpError!*http.Client.Connection {
        defer done.set(p.io);
        return p.client.connectTcpOptions(options);
    }

    fn respond(p: *Proxy, visitor: *Visitor, request: *http.Server.Request, cors: *Cors, upstream: *Fetch, dest: *const Destination) !void {
        const head = upstream.response.head;
        const status = @intFromEnum(head.status);
        // The headers to pass back, copied: the head's memory goes once the body is read.
        var copy: [8 << 10]u8 = undefined;
        var used: usize = 0;
        var headers: [passed_back.len + passed_back_registry.len + Cors.max]http.Header = undefined;
        var n: usize = 0;
        for (cors.headers()) |h| {
            headers[n] = h;
            n += 1;
        }
        const names: []const []const u8 = if (cors.registry) &(passed_back ++ passed_back_registry) else &passed_back;
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            for (names) |name| {
                if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
                if (!safeValue(h.value)) return fail(request, cors, .bad_gateway, "wasm-vm cors-proxy: {s} answered with a line break or a NUL in a header\n", .{dest.host});
                if (n == headers.len or h.value.len > copy.len - used) break;
                @memcpy(copy[used..][0..h.value.len], h.value);
                headers[n] = .{ .name = name, .value = copy[used..][0..h.value.len] };
                used += h.value.len;
                n += 1;
                break;
            }
        }
        const no_body = request.head.method == .HEAD or !hasBody(head.status);
        // (No buffer: what is read is written as it is.)
        var body = try request.respondStreaming(&.{}, .{
            .content_length = if (hasBody(head.status)) head.content_length else 0,
            .respond_options = .{ .status = head.status, .extra_headers = headers[0..n] },
        });
        if (no_body) {
            log.info("{t} {s}:{d}: {d}", .{ request.head.method, dest.host, dest.port, status });
            try body.writer.flush();
            try request.server.out.flush();
            return;
        }
        var transfer_buffer: [64 << 10]u8 = undefined;
        const reader = upstream.response.reader(&transfer_buffer);
        const connection = upstream.request.connection.?;
        var bytes: u64 = 0;
        while (true) {
            // The time is for each read alone, not for the writes (the client's, `client_stall`).
            p.arm(visitor, connection.stream_reader.stream, p.config.timeouts.stall);
            const read = reader.peekGreedy(1);
            const late = p.disarm(visitor);
            const err: anyerror = if (late) error.Timeout else if (read) |data| blk: {
                body.writer.writeAll(data) catch |e| break :blk e;
                // Passed on at once: of a slow answer the client sees what there is.
                body.flush() catch |e| break :blk e;
                bytes += data.len;
                reader.toss(data.len);
                continue;
            } else |e| e;
            if (err == error.EndOfStream) break;
            log.info("{t} {s}:{d}: {d}, broke off after {d} bytes: {t}", .{ request.head.method, dest.host, dest.port, status, bytes, err });
            return err;
        }
        try body.end();
        log.info("{t} {s}:{d}: {d}, {d} bytes", .{ request.head.method, dest.host, dest.port, status, bytes });
    }

    /// Certificates are checked against `client.now`: keep it within an hour.
    fn refreshClock(p: *Proxy) void {
        const t = Io.Clock.real.now(p.io);
        const last = p.client.now orelse return;
        if (t.nanoseconds - last.nanoseconds < std.time.ns_per_hour) return;
        p.client.ca_bundle_lock.lockUncancelable(p.io);
        defer p.client.ca_bundle_lock.unlock(p.io);
        p.client.now = t;
    }
};

fn now(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).toNanoseconds());
}

/// Whether an answer to a GET with this status has a body (whatever its Content-Length says).
fn hasBody(status: http.Status) bool {
    return status != .no_content and status != .not_modified and status.class() != .informational;
}

/// The URL a redirect leads to, `location` resolved against `uri`; in `aux`, which has room for it.
/// std's resolver takes names only as hosts, not [an IPv6 address], so it gets no host to look at
/// for a relative one, and an absolute one with an address is taken as it is (`destination` checks
/// it).
fn resolveRedirect(uri: std.Uri, location: []const u8, aux: []u8) !std.Uri {
    @memcpy(aux[0..location.len], location);
    var base = uri;
    base.host = null;
    var rest = aux;
    var resolved = base.resolveInPlace(location.len, &rest) catch |err| switch (err) {
        error.InvalidHostName => return if (std.mem.startsWith(u8, location, "//"))
            std.Uri.parseAfterScheme(uri.scheme, aux[0..location.len])
        else
            std.Uri.parse(aux[0..location.len]),
        else => return err,
    };
    // Relative: it has the scheme of the base (not one of its own, without a host).
    if (resolved.host == null and resolved.scheme.ptr == uri.scheme.ptr) {
        resolved.host = uri.host;
        resolved.port = uri.port;
    }
    return resolved;
}

/// The scheme, host and port of a URL (to tell where a redirect goes).
const Origin = struct {
    host: []const u8,
    port: u16,
    protocol: http.Client.Protocol,

    fn of(dest: *const Destination, buffer: *[net.HostName.max_len]u8) Origin {
        @memcpy(buffer[0..dest.host.len], dest.host);
        return .{ .host = buffer[0..dest.host.len], .port = dest.port, .protocol = dest.protocol };
    }

    fn same(o: Origin, dest: *const Destination) bool {
        return o.port == dest.port and o.protocol == dest.protocol and std.ascii.eqlIgnoreCase(o.host, dest.host);
    }
};

/// What the browser says about a request (Sec-Fetch-*; only to https:// and to this machine).
const FetchMetadata = struct {
    present: bool = false,
    same_origin: bool = false,
    /// For a tab, a frame or a plugin, where the answer would run as a page.
    document: bool = false,

    fn add(f: *FetchMetadata, h: http.Header) void {
        f.present = true;
        if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) {
            f.same_origin = std.mem.eql(u8, h.value, "same-origin");
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-mode")) {
            if (std.mem.eql(u8, h.value, "navigate")) f.document = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-dest")) {
            for ([_][]const u8{ "document", "iframe", "frame", "object", "embed" }) |dest| {
                if (std.mem.eql(u8, h.value, dest)) f.document = true;
            }
        }
    }
};

/// On every response: opened as a page all the same (a browser that sends no Sec-Fetch-*), it
/// gets an origin of its own and runs and loads nothing, and it isn't taken for another type than
/// it says; a page with Cross-Origin-Embedder-Policy may still have it.
const isolation = [_]http.Header{
    .{ .name = "content-security-policy", .value = "sandbox; default-src 'none'" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "cross-origin-resource-policy", .value = "cross-origin" },
};

/// The CORS headers of a response, and the `isolation` ones.
const Cors = struct {
    /// The page's Origin, when `--origin` lists it; else any (`*`).
    origin: ?[]const u8 = null,
    /// --registry: the registry's headers exposed too.
    registry: bool = false,
    list: [max]http.Header = undefined,

    const max = 3 + isolation.len;

    fn headers(c: *Cors) []const http.Header {
        c.list[0] = .{ .name = "access-control-allow-origin", .value = c.origin orelse "*" };
        c.list[1] = .{ .name = "access-control-expose-headers", .value = if (c.registry) exposed_registry else exposed };
        c.list[2..][0..isolation.len].* = isolation;
        if (c.origin == null) return c.list[0 .. max - 1];
        c.list[max - 1] = .{ .name = "vary", .value = "Origin" };
        return &c.list;
    }
};

/// An answer of the proxy itself (not the server's): `X-Cors-Proxy-Error: 1` tells the page so.
fn fail(request: *http.Server.Request, cors: *Cors, status: http.Status, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch fmt;
    var headers: [Cors.max + 2]http.Header = undefined;
    const c = cors.headers();
    @memcpy(headers[0..c.len], c);
    headers[c.len] = .{ .name = "content-type", .value = "text/plain; charset=utf-8" };
    headers[c.len + 1] = .{ .name = "x-cors-proxy-error", .value = "1" };
    try request.respond(text, .{ .status = status, .extra_headers = headers[0 .. c.len + 2] });
}

/// The answer to a CORS preflight: GET and HEAD, with whatever headers the page asks for (only
/// the ones in `forwarded` reach the server).
fn preflight(request: *http.Server.Request, cors: *Cors, asked: ?[]const u8, private_network: bool) !void {
    var headers: [Cors.max + 4]http.Header = undefined;
    const c = cors.headers();
    @memcpy(headers[0..c.len], c);
    var n = c.len;
    headers[n] = .{ .name = "access-control-allow-methods", .value = "GET, HEAD" };
    headers[n + 1] = .{ .name = "access-control-max-age", .value = "600" };
    n += 2;
    if (asked) |names| if (headerList(names)) {
        headers[n] = .{ .name = "access-control-allow-headers", .value = names };
        n += 1;
    };
    // Chrome's Private Network Access: a public page asking a proxy on this machine.
    if (private_network) {
        headers[n] = .{ .name = "access-control-allow-private-network", .value = "true" };
        n += 1;
    }
    try request.respond("", .{ .status = .no_content, .extra_headers = headers[0..n] });
}

/// Whether `text` is a comma-separated list of header names (safe to echo).
fn headerList(text: []const u8) bool {
    if (text.len == 0 or text.len > 1024) return false;
    for (text) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', ',', ' ' => {},
        else => return false,
    };
    return true;
}

/// The URL in a request target `/[<token>/]<url>` (the URL as it is, or percent-encoded),
/// written to `buffer` with a lowercase scheme and the `//` after it (a slash merged on the
/// way is put back). What it returns is `escaped`.
pub fn parseTarget(target: []const u8, token: ?[]const u8, buffer: []u8) error{ Unauthorized, BadUrl, UnescapedUrl }![]u8 {
    if (target.len == 0 or target[0] != '/') return error.BadUrl;
    var rest = target[1..];
    if (token) |t| {
        if (rest.len <= t.len or rest[t.len] != '/' or !timingSafeEql(rest[0..t.len], t)) return error.Unauthorized;
        rest = rest[t.len + 1 ..];
    }
    if (rest.len > buffer.len - 1) return error.BadUrl;
    @memcpy(buffer[0..rest.len], rest);
    var url = buffer[0..rest.len];
    if (startsWithIgnoreCase(url, "http%3a") or startsWithIgnoreCase(url, "https%3a")) url = std.Uri.percentDecodeInPlace(url);
    // (After the decoding, which makes a line break of %0D%0A; one that wasn't encoded at all is
    // still in the target, too: http.Server ends its first line at CR LF only, not at a lone LF.)
    if (!escaped(url)) return error.UnescapedUrl;
    const scheme_len: usize = if (startsWithIgnoreCase(url, "https:")) 5 else if (startsWithIgnoreCase(url, "http:")) 4 else return error.BadUrl;
    for (url[0..scheme_len]) |*ch| ch.* = std.ascii.toLower(ch.*);
    const after = url[scheme_len + 1 ..];
    if (std.mem.startsWith(u8, after, "//")) {
        if (after.len == 2 or after[2] == '/') return error.BadUrl;
    } else if (std.mem.startsWith(u8, after, "/") and after.len > 1 and after[1] != '/') {
        std.mem.copyBackwards(u8, buffer[scheme_len + 2 .. url.len + 1], buffer[scheme_len + 1 .. url.len]);
        buffer[scheme_len + 1] = '/';
        url = buffer[0 .. url.len + 1];
    } else return error.BadUrl;
    const uri = std.Uri.parse(url) catch return error.BadUrl;
    if (uri.user != null or uri.password != null or uri.host == null) return error.BadUrl;
    // A fragment isn't sent to a server.
    if (std.mem.findScalar(u8, url, '#')) |i| url = url[0..i];
    return url;
}

/// Whether `url` can be a request's target as it is: http.Client writes it without a look at it,
/// so a space would end the target and a line break the whole request line. Only visible ASCII;
/// everything else is percent-encoded in a URL.
fn escaped(url: []const u8) bool {
    for (url) |ch| if (ch <= ' ' or ch >= 0x7f) return false;
    return true;
}

/// Whether a header's value can be passed on (http.Client writes it as it is too): http.Server
/// ends a line at CR LF only, so a lone CR or LF is still in the value, and many servers take
/// it for the end of the line.
fn safeValue(value: []const u8) bool {
    return std.mem.findAny(u8, value, "\r\n\x00") == null;
}

/// A Host header's value without the port.
fn hostName(host: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, host, ':') orelse return host;
    if (host[0] == '[' and host[host.len - 1] == ']') return host;
    return host[0..colon];
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn timingSafeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// Where a URL points.
pub const Destination = struct {
    /// The host as in the URL (no brackets around an IPv6 address).
    host: []const u8,
    port: u16,
    protocol: http.Client.Protocol,
    /// The host is an IP address.
    literal: ?net.IpAddress,
};

pub fn destination(uri: std.Uri, host_buffer: *[net.HostName.max_len]u8) error{BadUrl}!Destination {
    const protocol: http.Client.Protocol = if (std.mem.eql(u8, uri.scheme, "https"))
        .tls
    else if (std.mem.eql(u8, uri.scheme, "http")) .plain else return error.BadUrl;
    const component = uri.host orelse return error.BadUrl;
    var host = component.toRaw(host_buffer) catch return error.BadUrl;
    if (host.len == 0) return error.BadUrl;
    const port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80);
    var literal: ?net.IpAddress = null;
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') {
        host = host[1 .. host.len - 1];
        literal = net.IpAddress.parseIp6(host, port) catch return error.BadUrl;
    } else if (net.IpAddress.parseIp4(host, port)) |a| {
        literal = a;
    } else |_| {
        net.HostName.validate(host) catch return error.BadUrl;
    }
    return .{ .host = host, .port = port, .protocol = protocol, .literal = literal };
}

/// Ports 80 and 443, and the ones an allow rule names; never the denied ones.
pub fn allowsPort(policy: *const Policy, port: u16) bool {
    if (policy.deniesPort(port)) return false;
    if (port == 80 or port == 443) return true;
    for (policy.allow) |rule| if (rule == .ports and rule.ports.contains(port)) return true;
    return false;
}

/// Checks `dest` against the policy and resolves it: the addresses to connect to (IPv4 first),
/// each of them allowed.
pub fn resolve(io: Io, policy: *const Policy, dest: *const Destination, out: []net.IpAddress) error{ Blocked, Unresolvable, Canceled }!usize {
    if (!allowsPort(policy, dest.port)) return error.Blocked;
    if (dest.literal) |address| {
        if (!policy.allowsAddress(address, false)) return error.Blocked;
        out[0] = address;
        return 1;
    }
    if (!policy.allowsHost(dest.host)) return error.Blocked;
    const named = policy.hostAllowed(dest.host);
    const name = net.HostName.init(dest.host) catch return error.Unresolvable;
    var results: [64]net.HostName.LookupResult = undefined;
    var queue: Io.Queue(net.HostName.LookupResult) = .init(&results);
    name.lookup(io, &queue, .{ .port = dest.port }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Unresolvable,
    };
    var n: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| {
            // Every address must pass: one name may not lead into the private network.
            if (!policy.allowsAddress(address, named)) return error.Blocked;
            if (n < out.len) {
                out[n] = address;
                n += 1;
            }
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    if (n == 0) return error.Unresolvable;
    std.mem.sort(net.IpAddress, out[0..n], {}, struct {
        fn lessThan(_: void, a: net.IpAddress, b: net.IpAddress) bool {
            return a == .ip4 and b == .ip6;
        }
    }.lessThan);
    return n;
}

/// An address as http.Client's resolver takes it (no port, no brackets).
fn ipText(address: net.IpAddress, buffer: *[64]u8) []const u8 {
    return switch (address) {
        .ip4 => |a| std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
        .ip6 => |a| std.fmt.bufPrint(buffer, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
            std.mem.readInt(u16, a.bytes[0..2], .big),   std.mem.readInt(u16, a.bytes[2..4], .big),
            std.mem.readInt(u16, a.bytes[4..6], .big),   std.mem.readInt(u16, a.bytes[6..8], .big),
            std.mem.readInt(u16, a.bytes[8..10], .big),  std.mem.readInt(u16, a.bytes[10..12], .big),
            std.mem.readInt(u16, a.bytes[12..14], .big), std.mem.readInt(u16, a.bytes[14..16], .big),
        }),
    } catch unreachable;
}

const testing = std.testing;

test parseArgs {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const defaults = try parseArgs(arena, &.{});
    try testing.expectEqualStrings("127.0.0.1", defaults.addr);
    try testing.expectEqual(8082, defaults.port);
    try testing.expectEqual(null, defaults.token_file);
    try testing.expect(!defaults.allow_only and !defaults.deny_local_nets);

    const o = try parseArgs(arena, &.{
        "--addr",  "0.0.0.0",       "--port",       "9000",              "--token-env", "T",        "--allow",     "deb.debian.org",
        "--allow", "port:8080",     "--allow-only", "--deny",            "1.1.1.1",     "--origin", "https://a.b", "--max-conns",
        "8",       "--public-host", "p.test",       "--deny-local-nets",
    });
    try testing.expectEqualStrings("0.0.0.0", o.addr);
    try testing.expectEqual(9000, o.port);
    try testing.expectEqualStrings("T", o.token_env.?);
    try testing.expectEqual(2, o.allow.len);
    try testing.expectEqual(1, o.deny.len);
    try testing.expect(o.allow_only and o.deny_local_nets);
    try testing.expectEqualStrings("https://a.b", o.origins[0]);
    try testing.expectEqual(8, o.max_connections);
    try testing.expectEqualStrings("p.test", o.public_hosts[0]);

    const invalid = [_][]const []const u8{
        &.{ "--token-file", "t", "--token-env", "T" },
        &.{ "--token-env", "" },
        &.{ "--addr", "localhost" },
        &.{ "--allow", "nope_" },
        &.{ "--max-conns", "0" },
        &.{ "--public-host", "https://p.test" },
        &.{"--port"},
        &.{ "--bogus", "1" },
    };
    for (invalid) |args| {
        var z: [8][:0]const u8 = undefined;
        for (args, 0..) |a, i| z[i] = try arena.dupeZ(u8, a);
        try testing.expectError(error.InvalidArgs, parseArgs(arena, z[0..args.len]));
    }
}

test "no open proxy: other addresses than loopback need a token or an allow-list" {
    const ip = struct {
        fn f(text: []const u8) net.IpAddress {
            return net.IpAddress.parse(text, 0) catch unreachable;
        }
    }.f;
    try testing.expect(safeToListen(ip("127.0.0.1"), false, false));
    try testing.expect(safeToListen(ip("::1"), false, false));
    try testing.expect(!safeToListen(ip("0.0.0.0"), false, false));
    try testing.expect(!safeToListen(ip("::"), false, false));
    try testing.expect(!safeToListen(ip("192.168.1.2"), false, false));
    try testing.expect(safeToListen(ip("0.0.0.0"), true, false));
    try testing.expect(safeToListen(ip("0.0.0.0"), false, true));

    // Port rules alone aren't an allow-list: the proxy would reach any public host.
    const ports: Policy = .{ .allow_only = true, .allow = &.{try .parse("port:8080")} };
    try testing.expect(!ports.restrictsAddresses());
    const hosts: Policy = .{ .allow_only = true, .allow = &.{ try .parse("deb.debian.org"), try .parse("port:8080") } };
    try testing.expect(hosts.restrictsAddresses());
    // Its ports stay 80, 443 and the allowed ones, with --allow-only too.
    for ([_]*const Policy{ &ports, &hosts }) |p| {
        try testing.expect(allowsPort(p, 80) and allowsPort(p, 443) and allowsPort(p, 8080));
        try testing.expect(!allowsPort(p, 22) and !allowsPort(p, 25));
    }
    const denied: Policy = .{ .allow = &.{try .parse("port:8080")}, .deny = &.{try .parse("port:443")} };
    try testing.expect(!allowsPort(&denied, 443) and allowsPort(&denied, 8080));
}

test parseTarget {
    var buffer: [256]u8 = undefined;
    const t = "0123456789abcdef";
    try testing.expectEqualStrings("https://deb.debian.org/debian/dists/trixie/InRelease", try parseTarget("/https://deb.debian.org/debian/dists/trixie/InRelease", null, &buffer));
    try testing.expectEqualStrings("http://a.b/x?y=1&z=2", try parseTarget("/http%3A%2F%2Fa.b%2Fx%3Fy%3D1%26z%3D2", null, &buffer));
    try testing.expectEqualStrings("https://a.b/c", try parseTarget("/HTTPS:/a.b/c", null, &buffer));
    try testing.expectEqualStrings("https://a.b/c", try parseTarget("/" ++ t ++ "/https://a.b/c#frag", t, &buffer));
    try testing.expectEqualStrings("https://a.b/c", try parseTarget("/" ++ t ++ "/https%3a%2f%2fa.b%2fc", t, &buffer));
    try testing.expectError(error.Unauthorized, parseTarget("/https://a.b/c", t, &buffer));
    try testing.expectError(error.Unauthorized, parseTarget("/0123456789abcdeX/https://a.b/c", t, &buffer));
    try testing.expectError(error.Unauthorized, parseTarget("/" ++ t, t, &buffer));
    for ([_][]const u8{
        "",          "/",             "/a.b/c",     "/ftp://a.b/c",          "/file:///etc/passwd", "/gopher://a.b/", "/javascript:alert(1)",
        "/https://", "/https:///etc", "/https:a.b", "/https://user:pw@a.b/", "/https://user@a.b/",  "x/https://a.b/",
    }) |target| {
        _ = parseTarget(target, null, &buffer) catch |err| {
            try testing.expectEqual(error.BadUrl, err);
            continue;
        };
        std.debug.print("{s} accepted\n", .{target});
        return error.TestUnexpectedResult;
    }
    var small: [8]u8 = undefined;
    try testing.expectError(error.BadUrl, parseTarget("/https://a.b/long", null, &small));

    // What is encoded in the URL itself stays so: only the encoding of the whole URL is undone.
    try testing.expectEqualStrings("https://a.b/x%20y%0D%0A?q=%C3%A9", try parseTarget("/https://a.b/x%20y%0D%0A?q=%C3%A9", null, &buffer));
    try testing.expectEqualStrings("https://a.b/x%20y%0D%0A?q=%C3%A9", try parseTarget("/https%3A%2F%2Fa.b%2Fx%2520y%250D%250A%3Fq%3D%25C3%25A9", null, &buffer));
    try testing.expectEqualStrings("http://[2606:4700::1111]:8080/x", try parseTarget("/http://[2606:4700::1111]:8080/x", null, &buffer));
    try testing.expectEqualStrings("http://[2606:4700::1111]:8080/x", try parseTarget("/http%3A%2F%2F%5B2606%3A4700%3A%3A1111%5D%3A8080%2Fx", null, &buffer));
}

test "parseTarget: no byte that ends a request line, encoded or not, anywhere in the URL" {
    var buffer: [256]u8 = undefined;
    var t: [256]u8 = undefined;
    for (0..256) |byte| {
        const ch: u8 = @intCast(byte);
        const refused = ch <= 0x20 or ch >= 0x7f;
        for ([_][2][]const u8{
            .{ "http%3A%2F%2Fa.b%2Fx", "y" },     .{ "http%3A%2F%2Fa.b%2Fx%3Fq%3D", "y" },
            .{ "http%3A%2F%2Fa", "b.c%2Fx" },     .{ "http%3A%2F%2F%5B2606%3A4700%3A%3A1", "%5D%2Fx" },
            .{ "http%3A%2F%2Fa.b%3A80", "%2Fx" }, .{ "http%3A%2F%2Fa.b%2Fx%23", "y" },
            .{ "HTTPS%3a", "%2F%2Fa.b%2Fx" },     .{ "https%3A%2F%2Fa.b%2Fx", "" },
        }) |around| {
            const got = parseTarget(try std.fmt.bufPrint(&t, "/{s}%{X:0>2}{s}", .{ around[0], ch, around[1] }), null, &buffer);
            if (refused) try testing.expectError(error.UnescapedUrl, got);
        }
        // Not encoded, as a client other than a browser can send it.
        const got = parseTarget(try std.fmt.bufPrint(&t, "/http://a.b/x{c}y", .{ch}), null, &buffer);
        if (refused) try testing.expectError(error.UnescapedUrl, got) else _ = try got;
    }
}

fn destinationOf(url: []const u8, buffer: *[net.HostName.max_len]u8) !Destination {
    return destination(try std.Uri.parse(url), buffer);
}

test "the policy: private destinations are refused, allow rules and --allow-only" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var buffer: [net.HostName.max_len]u8 = undefined;
    var out: [16]net.IpAddress = undefined;
    const default: Policy = .{};
    // Private, loopback, link-local (cloud metadata), and names that resolve to them.
    for ([_][]const u8{
        "http://127.0.0.1/",       "http://10.1.2.3/",   "http://192.168.0.1/", "http://172.16.0.1/",
        "http://169.254.169.254/", "http://[::1]/",      "http://[fe80::1]/",   "http://[::ffff:127.0.0.1]/",
        "http://0.0.0.0/",         "http://localhost/",  "http://a.localhost/", "https://100.64.0.1/",
        // Ports but 80 and 443, and SMTP.
        "http://1.1.1.1:8080/",    "http://1.1.1.1:25/", "https://1.1.1.1:22/",
    }) |url| {
        const dest = try destinationOf(url, &buffer);
        if (resolve(io, &default, &dest, &out)) |_| {
            std.debug.print("{s} allowed\n", .{url});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Blocked, err);
    }
    for ([_][]const u8{ "http://1.1.1.1/", "https://1.1.1.1/", "https://[2606:4700:4700::1111]/" }) |url| {
        const dest = try destinationOf(url, &buffer);
        try testing.expectEqual(1, try resolve(io, &default, &dest, &out));
    }

    // An allow CIDR and port lift the defaults; deny wins.
    const local: Policy = .{
        .allow = &.{ try .parse("127.0.0.0/8"), try .parse("::1"), try .parse("port:8080") },
        .deny = &.{ try .parse("127.0.0.9"), try .parse("port:8081") },
    };
    try testing.expectEqual(1, try resolve(io, &local, &(try destinationOf("http://127.0.0.1:8080/", &buffer)), &out));
    try testing.expect(try resolve(io, &local, &(try destinationOf("http://localhost:8080/", &buffer)), &out) >= 1);
    try testing.expectError(error.Blocked, resolve(io, &local, &(try destinationOf("http://127.0.0.9/", &buffer)), &out));
    try testing.expectError(error.Blocked, resolve(io, &local, &(try destinationOf("http://127.0.0.1:8081/", &buffer)), &out));
    try testing.expectError(error.Blocked, resolve(io, &local, &(try destinationOf("http://10.0.0.1/", &buffer)), &out));

    // An allow-list: only the hosts it names, and a listed name still may not lead to a private
    // address (localhost resolves to 127.0.0.1 without DNS).
    const only: Policy = .{
        .allow = &.{ try .parse("localhost"), try .parse("*.example.com") },
        .deny = &.{try .parse("bad.example.com")},
        .allow_only = true,
    };
    try testing.expectError(error.Blocked, resolve(io, &only, &(try destinationOf("http://localhost/", &buffer)), &out));
    try testing.expectError(error.Blocked, resolve(io, &only, &(try destinationOf("http://1.1.1.1/", &buffer)), &out));
    try testing.expectError(error.Blocked, resolve(io, &only, &(try destinationOf("http://deb.debian.org/", &buffer)), &out));
    try testing.expectError(error.Blocked, resolve(io, &only, &(try destinationOf("http://bad.example.com/", &buffer)), &out));
    try testing.expect(only.allowsHost("www.example.com"));

    try testing.expectError(error.BadUrl, destinationOf("ftp://a.b/", &buffer));
    try testing.expectError(error.BadUrl, destinationOf("http://a_b/", &buffer));
}

test ipText {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("1.2.3.4", ipText(try net.IpAddress.parse("1.2.3.4", 0), &buffer));
    const v6 = ipText(try net.IpAddress.parse("2001:db8::1", 0), &buffer);
    try testing.expectEqualStrings("2001:db8:0:0:0:0:0:1", v6);
    try testing.expect((try net.IpAddress.parse(v6, 0)).eql(&(try net.IpAddress.parse("2001:db8::1", 0))));
}

/// The upstream of the end-to-end tests: /file (Range: bytes=a-b gives a 206), /redirect (a 302
/// to /file), /notmodified (304), /headers (the request headers it got, as the body); a registry:
/// /v2/x/manifests/latest (a 401 with a Bearer challenge without `Authorization: Bearer t`),
/// /v2/x/manifests/away (a 302 to another host's, with its challenge),
/// /v2/x/blobs/away (a 307 to another host's /headers: localhost for 127.0.0.1, its CDN) and
/// /v2/x/blobs/same (a 307 to its own /headers). /echo... answers with the target it got, and
/// /to/<hex> is a 302 to these bytes, /etag/<hex> a 200 with them as its ETag.
/// And servers with a problem: /hang never answers, /stalled stops in its body, /away-stalled is a
/// redirect to /hang that stops in its body, /away-endless one to /file whose body never ends,
/// /flood never ends either; /drip takes 5 s for its body, and /cached is a 304 with a
/// Content-Length.
const Upstream = struct {
    listener: net.Server,
    /// The requests it got.
    requests: std.atomic.Value(u32) = .init(0),

    const file = "0123456789abcdefghijklmnopqrstuvwxyz";

    fn run(u: *Upstream, io: Io) Io.Cancelable!void {
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = u.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            group.concurrent(io, serveOne, .{ u, io, stream }) catch stream.close(io);
        }
    }

    fn serveOne(u: *Upstream, io: Io, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(io);
        const port = u.listener.socket.address.getPort();
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var r = stream.reader(io, &rb);
        var w = stream.writer(io, &wb);
        var server: http.Server = .init(&r.interface, &w.interface);
        while (server.reader.state == .ready) {
            var request = server.receiveHead() catch return;
            _ = u.requests.fetchAdd(1, .monotonic);
            const target = request.head.target;
            const ok = if (std.mem.eql(u8, target, "/file")) blk: {
                var range: ?[]const u8 = null;
                var it = request.iterateHeaders();
                while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "range")) {
                    range = h.value;
                };
                const common = [_]http.Header{ .{ .name = "etag", .value = "\"v1\"" }, .{ .name = "x-secret", .value = "s" } };
                if (range) |value| {
                    const spec = value["bytes=".len..];
                    const dash = std.mem.indexOfScalar(u8, spec, '-').?;
                    const a = std.fmt.parseInt(usize, spec[0..dash], 10) catch 0;
                    const b = std.fmt.parseInt(usize, spec[dash + 1 ..], 10) catch file.len - 1;
                    var cr: [64]u8 = undefined;
                    const headers = common ++ [_]http.Header{.{ .name = "content-range", .value = std.fmt.bufPrint(&cr, "bytes {d}-{d}/{d}", .{ a, b, file.len }) catch unreachable }};
                    break :blk request.respond(file[a .. b + 1], .{ .status = .partial_content, .extra_headers = &headers });
                }
                break :blk request.respond(file, .{ .extra_headers = &common });
            } else if (std.mem.eql(u8, target, "/redirect"))
                request.respond("", .{ .status = .found, .extra_headers = &.{.{ .name = "location", .value = "/file" }} })
            else if (std.mem.eql(u8, target, "/away"))
                request.respond("", .{ .status = .found, .extra_headers = &.{.{ .name = "location", .value = "http://169.254.169.254/latest/meta-data/" }} })
            else if (std.mem.eql(u8, target, "/v2/x/manifests/latest")) blk: {
                var bearer = false;
                var it = request.iterateHeaders();
                while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                    bearer = std.mem.eql(u8, h.value, "Bearer t");
                };
                if (bearer) break :blk request.respond("{}", .{ .extra_headers = &.{.{ .name = "docker-content-digest", .value = "sha256:00" }} });
                var challenge: [128]u8 = undefined;
                break :blk request.respond("", .{ .status = .unauthorized, .extra_headers = &.{.{
                    .name = "www-authenticate",
                    .value = std.fmt.bufPrint(&challenge, "Bearer realm=\"http://127.0.0.1:{d}/token\",service=\"s\"", .{port}) catch unreachable,
                }} });
            } else if (std.mem.eql(u8, target, "/v2/x/manifests/away")) blk: {
                var location: [64]u8 = undefined;
                break :blk request.respond("", .{ .status = .found, .extra_headers = &.{.{
                    .name = "location",
                    .value = std.fmt.bufPrint(&location, "http://localhost:{d}/v2/x/manifests/latest", .{port}) catch unreachable,
                }} });
            } else if (std.mem.eql(u8, target, "/v2/x/blobs/away")) blk: {
                var location: [64]u8 = undefined;
                break :blk request.respond("", .{ .status = .temporary_redirect, .extra_headers = &.{.{
                    .name = "location",
                    .value = std.fmt.bufPrint(&location, "http://localhost:{d}/headers", .{port}) catch unreachable,
                }} });
            } else if (std.mem.eql(u8, target, "/v2/x/blobs/same"))
                request.respond("", .{ .status = .temporary_redirect, .extra_headers = &.{.{ .name = "location", .value = "/headers" }} })
            else if (std.mem.eql(u8, target, "/notmodified"))
                request.respond("", .{ .status = .not_modified, .transfer_encoding = .none })
            else if (std.mem.eql(u8, target, "/dropped"))
                request.respond("dropped", .{})
            else if (std.mem.startsWith(u8, target, "/echo")) blk: {
                var copy: [4096]u8 = undefined;
                @memcpy(copy[0..target.len], target);
                break :blk request.respond(copy[0..target.len], .{});
            } else if (std.mem.startsWith(u8, target, "/to/")) blk: {
                var location: [128]u8 = undefined;
                const to = std.fmt.hexToBytes(&location, target["/to/".len..]) catch unreachable;
                break :blk request.respond("", .{ .status = .found, .extra_headers = &.{.{ .name = "location", .value = to }} });
            } else if (std.mem.eql(u8, target, "/hang")) {
                return io.sleep(.fromSeconds(3600), .awake);
            } else if (std.mem.eql(u8, target, "/stalled") or std.mem.eql(u8, target, "/away-stalled")) {
                const head = if (target[1] == 's') "HTTP/1.1 200 OK\r\n" else "HTTP/1.1 302 Found\r\nlocation: /hang\r\n";
                w.interface.print("{s}content-length: 10\r\n\r\n012", .{head}) catch return;
                w.interface.flush() catch return;
                return io.sleep(.fromSeconds(3600), .awake);
            } else if (std.mem.eql(u8, target, "/flood") or std.mem.eql(u8, target, "/away-endless")) {
                const head = if (target[1] == 'f') "HTTP/1.1 200 OK\r\n" else "HTTP/1.1 302 Found\r\nlocation: /file\r\n";
                w.interface.print("{s}\r\n", .{head}) catch return;
                while (true) w.interface.writeAll(file) catch return;
            } else if (std.mem.eql(u8, target, "/drip")) {
                w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\n") catch return;
                for (0..50) |_| {
                    w.interface.writeAll(".") catch return;
                    w.interface.flush() catch return;
                    try io.sleep(.fromMilliseconds(100), .awake);
                }
                return;
            } else if (std.mem.eql(u8, target, "/cached")) {
                w.interface.writeAll("HTTP/1.1 304 Not Modified\r\ncontent-length: 36\r\n\r\n") catch return;
                w.interface.flush() catch return;
                server.reader.state = .ready;
                continue;
            } else if (std.mem.startsWith(u8, target, "/etag/")) blk: {
                var etag: [128]u8 = undefined;
                const value = std.fmt.hexToBytes(&etag, target["/etag/".len..]) catch unreachable;
                break :blk request.respond("body", .{ .extra_headers = &.{.{ .name = "etag", .value = value }} });
            } else if (std.mem.eql(u8, target, "/headers")) blk: {
                var out: [2048]u8 = undefined;
                var ow: Io.Writer = .fixed(&out);
                var it = request.iterateHeaders();
                while (it.next()) |h| ow.print("{s}: {s}\n", .{ h.name, h.value }) catch {};
                break :blk request.respond(ow.buffered(), .{});
            } else request.respond("", .{ .status = .not_found });
            ok catch return;
            // /notmodified and /dropped: the connection closed after the answer (/dropped without
            // saying so, as a server does to a kept connection that stays idle).
            if (std.mem.eql(u8, target, "/notmodified") or std.mem.eql(u8, target, "/dropped")) return;
        }
    }
};

/// A request to the proxy: the status, the headers (lowercase names) and the body.
const Got = struct {
    status: u16,
    head: [4096]u8 = undefined,
    head_len: usize = 0,
    body: [4096]u8 = undefined,
    body_len: usize = 0,

    fn header(g: *const Got, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, g.head[0..g.head_len], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }

    fn bodyText(g: *const Got) []const u8 {
        return g.body[0..g.body_len];
    }
};

/// (`headers` may start with a Host of its own.)
fn ask(io: Io, port: u16, method: []const u8, target: []const u8, headers: []const u8) !Got {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wb: [4096]u8 = undefined;
    var w = stream.writer(io, &wb);
    const host = if (std.mem.startsWith(u8, headers, "Host:")) "" else "Host: 127.0.0.1:8082\r\n";
    try w.interface.print("{s} {s} HTTP/1.1\r\n{s}{s}Connection: close\r\n\r\n", .{ method, target, host, headers });
    try w.interface.flush();
    var rb: [16384]u8 = undefined;
    var r = stream.reader(io, &rb);
    var got: Got = .{ .status = 0 };
    const all = try r.interface.allocRemaining(testing.allocator, .limited(64 << 10));
    defer testing.allocator.free(all);
    const end = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.NoHead;
    got.status = try std.fmt.parseInt(u16, all[9..12], 10);
    @memcpy(got.head[0..end], all[0..end]);
    got.head_len = end;
    var body = all[end + 4 ..];
    if (got.header("transfer-encoding") != null) {
        // Chunked: one chunk is enough here.
        const nl = std.mem.indexOf(u8, body, "\r\n").?;
        const n = try std.fmt.parseInt(usize, body[0..nl], 16);
        body = body[nl + 2 ..][0..n];
    }
    @memcpy(got.body[0..body.len], body);
    got.body_len = body.len;
    return got;
}

test "end to end: CORS headers, ranges, HEAD, redirects, preflight, tokens and refusals" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();

    var port_rule: [16]u8 = undefined;
    const token = "test-token-0123456789";
    var proxy: Proxy = try .init(testing.allocator, io, .{
        .policy = .{ .allow = &.{ try .parse("127.0.0.1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) } },
        .token = token,
    });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();

    var url_buffer: [256]u8 = undefined;
    const base = try std.fmt.bufPrint(&url_buffer, "/{s}/http://127.0.0.1:{d}", .{ token, up_port });
    var t: [512]u8 = undefined;

    // A GET: the body, CORS headers, the server's ETag but not its other headers.
    var got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/file", .{base}), "Origin: http://page.test\r\n");
    try testing.expectEqual(200, got.status);
    try testing.expectEqualStrings(Upstream.file, got.bodyText());
    try testing.expectEqualStrings("*", got.header("access-control-allow-origin").?);
    try testing.expect(std.mem.indexOf(u8, got.header("access-control-expose-headers").?, "ETag") != null);
    try testing.expectEqualStrings("\"v1\"", got.header("etag").?);
    try testing.expectEqual(null, got.header("x-secret"));
    try testing.expectEqualStrings("36", got.header("content-length").?);

    // Percent-encoded, with a Range: a 206 with its Content-Range.
    var enc: [256]u8 = undefined;
    var ew: Io.Writer = .fixed(&enc);
    try std.Uri.Component.percentEncode(&ew, try std.fmt.bufPrint(&t, "http://127.0.0.1:{d}/file", .{up_port}), struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c);
        }
    }.f);
    var t2: [512]u8 = undefined;
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t2, "/{s}/{s}", .{ token, ew.buffered() }), "Range: bytes=2-5\r\n");
    try testing.expectEqual(206, got.status);
    try testing.expectEqualStrings("2345", got.bodyText());
    try testing.expectEqualStrings("bytes 2-5/36", got.header("content-range").?);

    // HEAD: the length, no body.
    got = try ask(io, port, "HEAD", try std.fmt.bufPrint(&t, "{s}/file", .{base}), "");
    try testing.expectEqual(200, got.status);
    try testing.expectEqualStrings("36", got.header("content-length").?);
    try testing.expectEqual(0, got.body_len);

    // A redirect is followed (and checked) here.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/redirect", .{base}), "");
    try testing.expectEqual(200, got.status);
    try testing.expectEqualStrings(Upstream.file, got.bodyText());

    // A kept connection the server closed: the next request on it is sent again on a new one.
    for (0..3) |_| {
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/dropped", .{base}), "");
        try testing.expectEqualStrings("dropped", got.bodyText());
        io.sleep(.fromMilliseconds(20), .awake) catch {};
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/file", .{base}), "");
        try testing.expectEqual(200, got.status);
    }

    // 304 passes through without a body.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/notmodified", .{base}), "If-None-Match: \"v1\"\r\n");
    try testing.expectEqual(304, got.status);

    // Only the listed request headers go on, never cookies or credentials.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/headers", .{base}), "Range: bytes=0-\r\nCookie: c=1\r\nAuthorization: Basic eDp5\r\nX-Other: 1\r\nUser-Agent: test-agent\r\n");
    try testing.expectEqual(200, got.status);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "range: bytes=0-") != null);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "user-agent: test-agent") != null);
    try testing.expect(std.ascii.indexOfIgnoreCase(got.bodyText(), "cookie") == null);
    try testing.expect(std.ascii.indexOfIgnoreCase(got.bodyText(), "authorization") == null);
    try testing.expect(std.ascii.indexOfIgnoreCase(got.bodyText(), "x-other") == null);

    // The preflight.
    got = try ask(io, port, "OPTIONS", try std.fmt.bufPrint(&t, "{s}/file", .{base}), "Origin: https://page.test\r\nAccess-Control-Request-Method: GET\r\n" ++
        "Access-Control-Request-Headers: cache-control, range\r\nAccess-Control-Request-Private-Network: true\r\n");
    try testing.expectEqual(204, got.status);
    try testing.expectEqualStrings("GET, HEAD", got.header("access-control-allow-methods").?);
    try testing.expectEqualStrings("cache-control, range", got.header("access-control-allow-headers").?);
    try testing.expectEqualStrings("true", got.header("access-control-allow-private-network").?);

    // Refused: no token, a wrong one, other methods and schemes, private and local destinations
    // the allow rules don't name (with CORS headers, so the page can read why).
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/file", .{up_port}), "");
    try testing.expectEqual(401, got.status);
    try testing.expectEqualStrings("*", got.header("access-control-allow-origin").?);
    try testing.expectEqualStrings("1", got.header("x-cors-proxy-error").?);
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/wrong-token-0123456789/http://127.0.0.1:{d}/file", .{up_port}), "");
    try testing.expectEqual(401, got.status);
    got = try ask(io, port, "POST", try std.fmt.bufPrint(&t, "{s}/file", .{base}), "Content-Length: 0\r\n");
    try testing.expectEqual(405, got.status);
    got = try ask(io, port, "GET", "/" ++ token ++ "/file:///etc/passwd", "");
    try testing.expectEqual(400, got.status);
    for ([_][]const u8{ "http://169.254.169.254/latest/meta-data/", "http://10.0.0.1/", "http://127.0.0.2/", "http://[::1]/", "http://127.0.0.1:22/" }) |url| {
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/{s}/{s}", .{ token, url }), "");
        try testing.expectEqual(403, got.status);
    }
    // A redirect to a refused destination is refused too; the server's errors pass through.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/away", .{base}), "");
    try testing.expectEqual(403, got.status);
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/nothing", .{base}), "");
    try testing.expectEqual(404, got.status);
    try testing.expectEqual(null, got.header("x-cors-proxy-error"));
    got = try ask(io, port, "GET", "/healthz", "");
    try testing.expectEqual(200, got.status);

    // Without --registry, a registry's challenge isn't passed back, nor Authorization on.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "{s}/v2/x/manifests/latest", .{base}), "Authorization: Bearer t\r\n");
    try testing.expectEqual(401, got.status);
    try testing.expectEqual(null, got.header("www-authenticate"));
    try testing.expect(std.mem.indexOf(u8, got.header("access-control-expose-headers").?, "WWW-Authenticate") == null);
}

test "--deny-local-nets: this machine's networks are refused, by address or redirect, and as they change" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();

    const Fake = wisp.localnets.Fake;
    Fake.nets = &.{ "5.6.7.8/24", "2a02:1:2:3::5/64" };
    var local: wisp.localnets.LocalNets = try .init(testing.allocator, io, Fake.read);
    defer local.deinit();
    var port_rule: [16]u8 = undefined;
    var proxy: Proxy = try .init(testing.allocator, io, .{ .policy = .{
        .allow = &.{ try .parse("127.0.0.1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) },
        .local = &local,
    } });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();

    var t: [512]u8 = undefined;
    for ([_][]const u8{ "http://5.6.7.1/", "http://[2a02:1:2:3::1]/", "http://[::ffff:5.6.7.1]/", "http://[64:ff9b::506:701]/", "http://[2a02:1:2:4::1]/" }, 0..) |url, i| {
        // The last one is on the network it gets while it runs.
        if (i == 4) {
            Fake.nets = &.{"2a02:1:2:4::5/64"};
            try testing.expect(try local.refresh());
        }
        var got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/{s}", .{url}), "");
        try testing.expectEqual(403, got.status);
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/to/{x}", .{ up_port, url }), "");
        try testing.expectEqual(403, got.status);
    }
    // The others are as they were (an --allow CIDR covers the test's server).
    const got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/file", .{up_port}), "");
    try testing.expectEqualStrings(Upstream.file, got.bodyText());
}

test "one request in is one request out: nothing smuggled in the URL, a redirect or a header" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();

    var port_rule: [16]u8 = undefined;
    var proxy: Proxy = try .init(testing.allocator, io, .{
        .policy = .{ .allow = &.{ try .parse("127.0.0.1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) } },
        .registry = true,
    });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();
    var t: [2048]u8 = undefined;

    // A whole second request in the encoded path, then one byte at a time: in the path, the
    // query, the host and the port. The server sees nothing of any.
    var got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http%3A%2F%2F127.0.0.1%3A{d}%2Fecho%20HTTP%2F1.1%0D%0AHost%3A%20a%0D%0A%0D%0APOST%20%2Fecho%2Fsmuggled", .{up_port}), "Origin: http://page.test\r\n");
    try testing.expectEqual(400, got.status);
    try testing.expectEqualStrings("*", got.header("access-control-allow-origin").?);
    try testing.expectEqualStrings("1", got.header("x-cors-proxy-error").?);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "percent-encode it (%20") != null);
    for ([_][]const u8{ "%0D", "%0A", "%20", "%00", "%09", "%7F", "%C3%A9" }) |bad| {
        for ([_][]const u8{
            try std.fmt.bufPrint(t[0..256], "/http%3A%2F%2F127.0.0.1%3A{d}%2Fecho{s}x", .{ up_port, bad }),
            try std.fmt.bufPrint(t[256..512], "/http%3A%2F%2F127.0.0.1%3A{d}%2Fecho%3Fq{s}x", .{ up_port, bad }),
            try std.fmt.bufPrint(t[512..768], "/http%3A%2F%2F127.0.0.1{s}%3A{d}%2Fecho", .{ bad, up_port }),
            try std.fmt.bufPrint(t[768..1024], "/http%3A%2F%2F127.0.0.1%3A{d}{s}%2Fecho", .{ up_port, bad }),
            // The host is decoded once more, for the policy and the connection.
            try std.fmt.bufPrint(t[1024..1280], "/http://127.0.0.1{s}:{d}/echo", .{ bad, up_port }),
        }) |target| {
            got = try ask(io, port, "GET", target, "");
            try testing.expectEqual(400, got.status);
        }
    }
    // Not encoded (no browser sends that): a lone LF is part of the target for http.Server.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/echo HTTP/1.1\nHost: a\nX: ", .{up_port}), "");
    try testing.expectEqual(400, got.status);
    // The headers passed on, with a lone CR or LF (or a NUL). (Another header after them:
    // http.HeadParser can miss a head's end right after a lone LF, and waits for more then.)
    for ([_][]const u8{ "Range", "Accept", "If-None-Match", "User-Agent", "Authorization" }) |name| {
        for ([_][]const u8{ "a\nX-Smuggled: 1", "a\rX-Smuggled: 1", "a\n", "a\x00b" }) |value| {
            var header: [64]u8 = undefined;
            got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/headers", .{up_port}), try std.fmt.bufPrint(&header, "{s}: {s}\r\nX-Last: 1\r\n", .{ name, value }));
            try testing.expectEqual(400, got.status);
        }
    }
    try testing.expectEqual(0, upstream.requests.load(.monotonic));

    // A redirect to such a URL: the server sees the request that it redirected only.
    var seen: u32 = 0;
    for ([_][]const u8{ "/echo\nX-Smuggled: 1", "/echo\rx", "/echo x", "/echo\x00", "/echo\tx", "/echo?q\x7f", "/echo\xc3\xa9", "echo\nx", "?q\nx", "http://127.0.0.1\n/echo", "//127.0.0.1/\n" }) |location| {
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/to/{x}", .{ up_port, location }), "");
        try testing.expectEqual(502, got.status);
        seen += 1;
        try testing.expectEqual(seen, upstream.requests.load(.monotonic));
    }

    // What is encoded in the URL reaches the server as it is, in both forms and in a redirect;
    // so do a long query and headers with a tab, UTF-8 and a token.
    const path = "/echo/a%20b%0D%0A/%C3%A9%2520?sig=a%2Bb%3D&n=~!$'()*,;:@[]";
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}{s}", .{ up_port, path }), "");
    try testing.expectEqualStrings(path, got.bodyText());
    var w: Io.Writer = .fixed(&t);
    try w.print("/http%3A%2F%2F127.0.0.1%3A{d}", .{up_port});
    try std.Uri.Component.percentEncode(&w, path, std.ascii.isAlphanumeric);
    got = try ask(io, port, "GET", w.buffered(), "");
    try testing.expectEqualStrings(path, got.bodyText());
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/to/{x}", .{ up_port, path }), "");
    try testing.expectEqualStrings(path, got.bodyText());
    var long: [3000]u8 = undefined;
    const target = try std.fmt.bufPrint(&long, "/http://127.0.0.1:{d}/echo?{s}", .{ up_port, "0123456789" ** 280 });
    got = try ask(io, port, "GET", target, "");
    try testing.expectEqualStrings(target[std.mem.indexOf(u8, target, "/echo").?..], got.bodyText());
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/headers", .{up_port}), "Accept: a\tb, \xc3\xa9\r\nAuthorization: Bearer eyJ.a-b_c~+/==\r\n");
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "accept: a\tb, \xc3\xa9\n") != null);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "authorization: Bearer eyJ.a-b_c~+/==\n") != null);
}

/// A connection to the proxy that stays open, unlike `ask`'s.
const Open = struct {
    stream: net.Stream,
    buffer: [4096]u8 = undefined,
    reader: net.Stream.Reader = undefined,

    /// (In place: the reader points to the buffer.)
    fn init(o: *Open, io: Io, port: u16) !void {
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        o.* = .{ .stream = try address.connect(io, .{ .mode = .stream }) };
        o.reader = o.stream.reader(io, &o.buffer);
    }

    fn send(o: *Open, io: Io, bytes: []const u8) !void {
        var w = o.stream.writer(io, &.{});
        try w.interface.writeAll(bytes);
    }

    /// The status of the next answer, read to its end.
    fn answer(o: *Open) !u16 {
        const r = &o.reader.interface;
        const status = try std.fmt.parseInt(u16, (try r.takeDelimiterInclusive('\n'))[9..12], 10);
        var length: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (startsWithIgnoreCase(line, "content-length: ")) length = try std.fmt.parseInt(usize, line["content-length: ".len..], 10);
        }
        try r.discardAll(length);
        return status;
    }

    /// Waits until the proxy closes it.
    fn closed(o: *Open) void {
        _ = o.reader.interface.discardRemaining() catch {};
    }
};

/// Waits (a minute at most) until `value` is `expected`.
fn waitFor(io: Io, value: *std.atomic.Value(u32), expected: u32) !void {
    for (0..6000) |_| {
        if (value.load(.monotonic) == expected) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

// Each proxy has one short limit, and nothing here depends on a limit not being reached but /drip.
test "timeouts: silent clients and servers are given up, a slow but steady download isn't" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();
    // The kernel completes connections to it, but nobody answers them.
    var silent = try loopback.listen(io, .{});
    defer silent.deinit(io);
    const silent_port = silent.socket.address.getPort();

    var rules: [2][16]u8 = undefined;
    const policy: Policy = .{ .allow = &.{
        try .parse("127.0.0.1"),
        try .parse(try std.fmt.bufPrint(&rules[0], "port:{d}", .{up_port})),
        try .parse(try std.fmt.bufPrint(&rules[1], "port:{d}", .{silent_port})),
    } };
    const short: Io.Duration = .fromMilliseconds(200);
    const some: Io.Duration = .fromSeconds(3);
    const head, const idle, const connect, const answer, const stall, const client_stall, const steady = .{ 0, 1, 2, 3, 4, 5, 6 };
    var proxies: [7]Proxy = undefined;
    for (&proxies, [_]Timeouts{
        .{ .head = short },
        .{ .idle = short },
        .{ .connect = short },
        .{ .answer = short },
        .{ .stall = short },
        .{ .client_stall = short },
        .{ .head = some, .idle = some, .connect = some, .answer = some, .stall = some, .client_stall = some },
    }) |*p, timeouts| p.* = try .init(testing.allocator, io, .{ .policy = policy, .timeouts = timeouts });
    defer for (&proxies) |*p| p.deinit();
    var listeners: [7]net.Server = undefined;
    for (&listeners) |*l| l.* = try loopback.listen(io, .{});
    defer for (&listeners) |*l| l.deinit(io);
    var futures: [7]Io.Future(Io.Cancelable!void) = undefined;
    for (&futures, &proxies, &listeners) |*f, *p, *l| f.* = try io.concurrent(Proxy.serve, .{ p, l });
    defer for (&futures) |*f| f.cancel(io) catch {};
    var ports: [7]u16 = undefined;
    for (&ports, &listeners) |*port, *l| port.* = l.socket.address.getPort();
    var t: [128]u8 = undefined;
    var open: Open = undefined;

    // A connection that says nothing, stops in a request's head or in the body of a POST, or sends
    // a head whose end http.Server misses.
    for ([_][]const u8{
        "",
        "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n",
        "POST /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 10\r\n\r\n012",
        "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: a\n",
    }) |bytes| {
        try open.init(io, ports[head]);
        defer open.stream.close(io);
        try open.send(io, bytes);
        open.closed();
    }
    // One that asked for something and then nothing more.
    {
        try open.init(io, ports[idle]);
        defer open.stream.close(io);
        try open.send(io, "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        try testing.expectEqual(200, try open.answer());
        open.closed();
    }

    // A server that doesn't get through the TLS handshake.
    var got = try ask(io, ports[connect], "GET", try std.fmt.bufPrint(&t, "/https://127.0.0.1:{d}/", .{silent_port}), "");
    try testing.expectEqual(504, got.status);
    try testing.expectEqualStrings("1", got.header("x-cors-proxy-error").?);
    // One that doesn't answer (asked once only), or stops in a redirect's body.
    const before = upstream.requests.load(.monotonic);
    got = try ask(io, ports[answer], "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/hang", .{up_port}), "");
    try testing.expectEqual(504, got.status);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "no answer from the server in time") != null);
    try testing.expectEqual(before + 1, upstream.requests.load(.monotonic));
    got = try ask(io, ports[answer], "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/away-stalled", .{up_port}), "");
    try testing.expectEqual(504, got.status);
    try testing.expectEqual(before + 3, upstream.requests.load(.monotonic));
    // One that stops in the body: the client gets what there is, and an end that is too early.
    got = try ask(io, ports[stall], "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/stalled", .{up_port}), "");
    try testing.expectEqual(200, got.status);
    try testing.expectEqualStrings("10", got.header("content-length").?);
    try testing.expectEqualStrings("012", got.bodyText());

    // A client that takes nothing of an endless download.
    {
        try open.init(io, ports[client_stall]);
        defer open.stream.close(io);
        const requests = upstream.requests.load(.monotonic);
        try open.send(io, try std.fmt.bufPrint(&t, "GET /http://127.0.0.1:{d}/flood HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{up_port}));
        try waitFor(io, &upstream.requests, requests + 1);
        try waitFor(io, @ptrCast(&proxies[client_stall].visitor_count), 0);
    }

    // 5 s with limits of 3 s, each byte 100 ms after the other.
    got = try ask(io, ports[steady], "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/drip", .{up_port}), "");
    try testing.expectEqualStrings("." ** 50, got.bodyText());
    // No limit is needed for a redirect whose body never ends, nor for a 304 that gives the length
    // the file would have: neither is read.
    got = try ask(io, ports[head], "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/away-endless", .{up_port}), "");
    try testing.expectEqualStrings(Upstream.file, got.bodyText());
    try open.init(io, ports[idle]);
    defer open.stream.close(io);
    try open.send(io, try std.fmt.bufPrint(&t, "GET /http://127.0.0.1:{d}/cached HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\nGET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{up_port}));
    try testing.expectEqual(304, try open.answer());
    try testing.expectEqual(200, try open.answer());
}

test "--max-conns: a new connection takes the place of the one idle longest, never of one at work" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();
    var port_rule: [16]u8 = undefined;
    // (Limits that aren't reached here.)
    const long: Io.Duration = .fromSeconds(3600);
    var proxy: Proxy = try .init(testing.allocator, io, .{
        .policy = .{ .allow = &.{ try .parse("127.0.0.1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) } },
        .max_connections = 3,
        .timeouts = .{ .head = long, .idle = long, .answer = long },
    });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();
    const count: *std.atomic.Value(u32) = @ptrCast(&proxy.visitor_count);
    const healthz = "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";

    // Three that wait: the first in the middle of a request's head, the others after an answer.
    var open: [6]Open = undefined;
    try open[0].init(io, port);
    defer open[0].stream.close(io);
    try open[0].send(io, healthz[0..20]);
    try waitFor(io, count, 1);
    for (open[1..3], 2..) |*o, n| {
        try o.init(io, port);
        try o.send(io, healthz);
        try testing.expectEqual(200, try o.answer());
        try waitFor(io, count, @intCast(n));
    }
    defer for (open[1..3]) |*o| o.stream.close(io);

    // The fourth gets in, for the first; the others are still there.
    var t: [128]u8 = undefined;
    const hang = try std.fmt.bufPrint(&t, "GET /http://127.0.0.1:{d}/hang HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{up_port});
    try open[3].init(io, port);
    defer open[3].stream.close(io);
    try open[3].send(io, hang);
    open[0].closed();
    for (open[1..3]) |*o| {
        try o.send(io, healthz);
        try testing.expectEqual(200, try o.answer());
    }
    // All at work: the next one is turned away, and they aren't disturbed.
    for (open[1..3]) |*o| try o.send(io, hang);
    try waitFor(io, &upstream.requests, 3);
    try open[4].init(io, port);
    defer open[4].stream.close(io);
    try testing.expectEqual(503, try open[4].answer());
    try testing.expectEqual(3, count.load(.monotonic));
}

test "a POST is refused, with its body, without one or with half of one, and the proxy lives on" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var proxy: Proxy = try .init(testing.allocator, io, .{});
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();
    for (
        [_][]const u8{ "", "Content-Length: 3\r\n", "Transfer-Encoding: chunked\r\n", "Content-Length: 9\r\n", "Transfer-Encoding: chunked\r\n" },
        [_][]const u8{ "", "abc", "3\r\nabc\r\n0\r\n\r\n", "abc", "3\r\na" },
    ) |header, body| {
        var t: [256]u8 = undefined;
        var open: Open = undefined;
        try open.init(io, port);
        defer open.stream.close(io);
        try open.send(io, try std.fmt.bufPrint(&t, "POST /http://10.0.0.1/ HTTP/1.1\r\nHost: 127.0.0.1\r\n{s}\r\n{s}", .{ header, body }));
        try open.stream.shutdown(io, .send);
        try testing.expectEqual(405, try open.answer());
        open.closed();
    }
    // One request, one answer: what is in the body of a GET isn't the next request.
    const inner = "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    for ([_][]const u8{ "GET", "HEAD", "OPTIONS" }) |method| for ([_][]const u8{ "/http://10.0.0.1/", "/healthz" }) |target| for (
        [_][]const u8{ std.fmt.comptimePrint("Content-Length: {d}\r\n", .{inner.len}), "Transfer-Encoding: chunked\r\n" },
        [_][]const u8{ inner, std.fmt.comptimePrint("{x}\r\n{s}\r\n0\r\n\r\n", .{ inner.len, inner }) },
    ) |header, body| {
        var t: [256]u8 = undefined;
        var open: Open = undefined;
        try open.init(io, port);
        defer open.stream.close(io);
        try open.send(io, try std.fmt.bufPrint(&t, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n{s}\r\n{s}", .{ method, target, header, body }));
        try open.stream.shutdown(io, .send);
        const all = try open.reader.interface.allocRemaining(testing.allocator, .unlimited);
        defer testing.allocator.free(all);
        try testing.expectEqual(1, std.mem.count(u8, all, "HTTP/1.1 "));
        try testing.expect(std.mem.startsWith(u8, all, if (target[1] == 'h' and target[2] == 'e') "HTTP/1.1 200" else "HTTP/1.1 400"));
    };
    const got = try ask(io, port, "GET", "/healthz", "");
    try testing.expectEqual(200, got.status);
}

test resolveRedirect {
    for ([_][3][]const u8{
        .{ "http://a.b:81/x/y?q", "z", "http://a.b:81/x/z" },
        .{ "http://a.b:81/x/y?q", "/z/../w?r#f", "http://a.b:81/w?r" },
        .{ "http://a.b:81/x", "//c.d/y", "http://c.d/y" },
        .{ "http://a.b:81/x", "https://c.d/y", "https://c.d/y" },
        // From and to IPv6 literals.
        .{ "http://[2001:db8::1]:81/x/y", "z", "http://[2001:db8::1]:81/x/z" },
        .{ "https://[2001:db8::1]/x/y", "/z?r", "https://[2001:db8::1]/z?r" },
        .{ "http://[2001:db8::1]:81/x", "http://a.b/y", "http://a.b/y" },
        .{ "http://[2001:db8::1]:81/x", "https://[2001:db8::2]:82/y?r", "https://[2001:db8::2]:82/y?r" },
        .{ "https://a.b/x", "//[2001:db8::2]/y", "https://[2001:db8::2]/y" },
    }) |case| {
        var aux: [256]u8 = undefined;
        var out: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&out);
        try (try resolveRedirect(try .parse(case[0]), case[1], &aux)).writeToStream(&w, .{ .scheme = true, .authority = true, .path = true, .query = true });
        try testing.expectEqualStrings(case[2], w.buffered());
    }
    // A host that is none is still refused (here, or by `destination`), and so is none at all.
    for ([_][]const u8{ "http://a_b/", "http://[x]/", "http:/x" }) |location| {
        var aux: [256]u8 = undefined;
        var buffer: [net.HostName.max_len]u8 = undefined;
        const uri = resolveRedirect(try .parse("http://a.b/"), location, &aux) catch continue;
        try testing.expectError(error.BadUrl, destination(uri, &buffer));
    }
}

/// The headers that keep an answer from being a page of the proxy's origin, on every one of them.
fn expectIsolated(got: *const Got) !void {
    try testing.expectEqualStrings("sandbox; default-src 'none'", got.header("content-security-policy").?);
    try testing.expectEqualStrings("nosniff", got.header("x-content-type-options").?);
    try testing.expectEqualStrings("cross-origin", got.header("cross-origin-resource-policy").?);
}

test "fetch() only: no navigations, no pages of the proxy's own origin, no rebound names" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();
    var port_rule: [16]u8 = undefined;
    const policy: Policy = .{ .allow = &.{ try .parse("127.0.0.1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) } };

    // Without --origin, with it, with a token, and on a network address (as `serve` finds it).
    const token = "test-token-0123456789";
    const origins: []const []const u8 = &.{ "https://ok.test", "https://p.test:8443" };
    var proxies: [5]Proxy = undefined;
    for (&proxies, [_]Config{
        .{ .policy = policy, .public_hosts = &.{"public.test"} },
        .{ .policy = policy, .origins = origins },
        .{ .policy = policy, .origins = origins, .token = token },
        .{ .policy = policy },
        .{ .policy = policy, .origins = origins },
    }) |*p, config| p.* = try .init(testing.allocator, io, config);
    defer for (&proxies) |*p| p.deinit();
    var listeners: [5]net.Server = undefined;
    for (&listeners, 0..) |*l, i| l.* = try (if (i < 3) loopback else net.IpAddress{ .ip4 = .unspecified(0) }).listen(io, .{});
    defer for (&listeners) |*l| l.deinit(io);
    var futures: [5]Io.Future(Io.Cancelable!void) = undefined;
    for (&futures, &proxies, &listeners) |*f, *p, *l| f.* = try io.concurrent(Proxy.serve, .{ p, l });
    defer for (&futures) |*f| f.cancel(io) catch {};
    const any, const only, const with_token, const network, const network_only = .{ 0, 1, 2, 3, 4 };

    var t: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(t[0..64], "/http://127.0.0.1:{d}/file", .{up_port});
    const token_file = try std.fmt.bufPrint(t[64..], "/" ++ token ++ "{s}", .{file});

    const cors = "Sec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n";
    const Case = struct { proxy: usize, status: u16, headers: []const u8 };
    for ([_]Case{
        // Opened in a tab, framed, a plugin's: never, not even by a listed page.
        .{ .proxy = any, .status = 403, .headers = "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Sec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: object\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Sec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: embed\r\n" },
        .{ .proxy = only, .status = 403, .headers = "Origin: https://ok.test\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: frame\r\n" },
        .{ .proxy = with_token, .status = 403, .headers = "Sec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n" },
        // A page's fetch(), with whatever name a reverse proxy passes on.
        .{ .proxy = any, .status = 200, .headers = "Origin: https://page.test\r\nSec-Fetch-Site: cross-site\r\n" ++ cors },
        .{ .proxy = any, .status = 200, .headers = "Host: proxy.test\r\nOrigin: https://page.test\r\n" ++ cors },
        .{ .proxy = only, .status = 200, .headers = "Host: proxy.test\r\nOrigin: https://ok.test\r\nSec-Fetch-Site: cross-site\r\n" ++ cors },
        .{ .proxy = only, .status = 403, .headers = "Origin: null\r\nSec-Fetch-Site: cross-site\r\n" ++ cors },
        // From a page that doesn't say which: with --origin only one on the listed origin itself.
        .{ .proxy = any, .status = 200, .headers = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n" },
        .{ .proxy = only, .status = 403, .headers = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n" },
        .{ .proxy = only, .status = 403, .headers = "Sec-Fetch-Site: same-origin\r\n" ++ cors },
        .{ .proxy = only, .status = 200, .headers = "Host: p.test:8443\r\nSec-Fetch-Site: same-origin\r\n" ++ cors },
        .{ .proxy = only, .status = 403, .headers = "Host: p.test\r\nSec-Fetch-Site: same-origin\r\n" ++ cors },
        .{ .proxy = only, .status = 403, .headers = "Host: p.test:8443\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: script\r\n" },
        // No browser: curl.
        .{ .proxy = any, .status = 200, .headers = "" },
        .{ .proxy = only, .status = 200, .headers = "" },
        .{ .proxy = with_token, .status = 200, .headers = "" },
        // A name that isn't the proxy's (DNS rebinding), and the ones that are.
        .{ .proxy = any, .status = 403, .headers = "Host: evil.test:8082\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Host: 127.0.0.1.evil.test\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Host: [::1].evil.test:8082\r\n" },
        .{ .proxy = any, .status = 403, .headers = "Host: \r\n" },
        .{ .proxy = only, .status = 403, .headers = "Host: evil.test:8082\r\n" },
        .{ .proxy = network_only, .status = 403, .headers = "Host: evil.test:8082\r\n" },
        .{ .proxy = network, .status = 200, .headers = "Host: raspberrypi.local:8082\r\n" },
        .{ .proxy = with_token, .status = 200, .headers = "Host: raspberrypi.local:8082\r\n" },
        .{ .proxy = any, .status = 200, .headers = "Host: LOCALHOST:8082\r\n" },
        .{ .proxy = any, .status = 200, .headers = "Host: [::1]:8082\r\n" },
        .{ .proxy = any, .status = 200, .headers = "Host: [::1]\r\n" },
        .{ .proxy = network_only, .status = 200, .headers = "Host: 192.168.1.2:8082\r\n" },
        .{ .proxy = any, .status = 200, .headers = "Host: public.test\r\nSec-Fetch-Site: same-origin\r\n" ++ cors },
        .{ .proxy = only, .status = 200, .headers = "Host: ok.test\r\n" },
    }) |case| {
        const target = if (case.proxy == with_token) token_file else file;
        const got = try ask(io, listeners[case.proxy].socket.address.getPort(), "GET", target, case.headers);
        testing.expectEqual(case.status, got.status) catch |err| {
            std.debug.print("proxy {d}, {s}{s}\n", .{ case.proxy, case.headers, got.bodyText() });
            return err;
        };
        if (case.status == 200) try testing.expectEqualStrings(Upstream.file, got.bodyText());
        try expectIsolated(&got);
    }

    // The other answers: a preflight, a redirect followed, the server's error, the proxy's own,
    // /healthz (which may be opened in a tab, and by any name: it says nothing).
    const port = listeners[any].socket.address.getPort();
    var t2: [64]u8 = undefined;
    var got = try ask(io, port, "OPTIONS", file, "Origin: https://page.test\r\nAccess-Control-Request-Headers: range\r\nAccess-Control-Request-Private-Network: true\r\n" ++ cors);
    try testing.expectEqual(204, got.status);
    try testing.expectEqualStrings("true", got.header("access-control-allow-private-network").?);
    try expectIsolated(&got);
    for ([_]struct { []const u8, u16 }{ .{ "redirect", 200 }, .{ "away", 403 }, .{ "nothing", 404 }, .{ "notmodified", 304 } }) |case| {
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t2, "/http://127.0.0.1:{d}/{s}", .{ up_port, case[0] }), "");
        try testing.expectEqual(case[1], got.status);
        try expectIsolated(&got);
    }
    got = try ask(io, port, "GET", "/healthz", "Host: evil.test\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n");
    try testing.expectEqualStrings("ok\n", got.bodyText());
    try expectIsolated(&got);

    // A line break in a header the server answers with doesn't get to the page as two headers.
    for ([_][]const u8{ "a\nSet-Cookie: b=c", "a\rb", "a\x00b" }) |etag| {
        got = try ask(io, port, "GET", try std.fmt.bufPrint(&t2, "/http://127.0.0.1:{d}/etag/{x}", .{ up_port, etag }), "");
        try testing.expectEqual(502, got.status);
        try testing.expectEqual(null, got.header("etag"));
        try expectIsolated(&got);
    }
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t2, "/http://127.0.0.1:{d}/etag/{x}", .{ up_port, "\"a\tb\"" }), "");
    try testing.expectEqualStrings("\"a\tb\"", got.header("etag").?);
}

test "--registry: Authorization to the URL asked for only, the challenge passed back" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    var upstream: Upstream = .{ .listener = try loopback.listen(io, .{}) };
    defer upstream.listener.deinit(io);
    var upstream_future = try io.concurrent(Upstream.run, .{ &upstream, io });
    defer upstream_future.cancel(io) catch {};
    const up_port = upstream.listener.socket.address.getPort();

    var port_rule: [16]u8 = undefined;
    var proxy: Proxy = try .init(testing.allocator, io, .{
        .policy = .{ .allow = &.{ try .parse("127.0.0.1"), try .parse("::1"), try .parse(try std.fmt.bufPrint(&port_rule, "port:{d}", .{up_port})) } },
        .registry = true,
    });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();
    var t: [512]u8 = undefined;

    // The challenge (and that the page may read it), then the manifest with the token.
    var got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/v2/x/manifests/latest", .{up_port}), "Origin: http://page.test\r\n");
    try testing.expectEqual(401, got.status);
    try testing.expect(std.mem.startsWith(u8, got.header("www-authenticate").?, "Bearer realm=\"http://127.0.0.1:"));
    try testing.expect(std.mem.indexOf(u8, got.header("access-control-expose-headers").?, "WWW-Authenticate") != null);
    try testing.expectEqual(null, got.header("x-cors-proxy-error"));
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/v2/x/manifests/latest", .{up_port}), "Authorization: Bearer t\r\n");
    try testing.expectEqual(200, got.status);
    try testing.expectEqualStrings("sha256:00", got.header("docker-content-digest").?);

    // The challenge of a host the registry redirects to isn't passed back.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/v2/x/manifests/away", .{up_port}), "");
    try testing.expectEqual(401, got.status);
    try testing.expectEqual(null, got.header("www-authenticate"));
    try testing.expectEqualStrings("1", got.header("x-cors-proxy-error").?);

    // The URL asked for gets it (the token endpoint: the credentials).
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/headers", .{up_port}), "Authorization: Basic dTpw\r\nCookie: c=1\r\n");
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "authorization: Basic dTpw") != null);
    try testing.expect(std.ascii.indexOfIgnoreCase(got.bodyText(), "cookie") == null);
    // A redirect to another host (a blob's CDN) drops it; one to the same host keeps it.
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/v2/x/blobs/away", .{up_port}), "Authorization: Bearer t\r\n");
    try testing.expectEqual(200, got.status);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "host: localhost:") != null);
    try testing.expect(std.ascii.indexOfIgnoreCase(got.bodyText(), "authorization") == null);
    got = try ask(io, port, "GET", try std.fmt.bufPrint(&t, "/http://127.0.0.1:{d}/v2/x/blobs/same", .{up_port}), "Authorization: Bearer t\r\n");
    try testing.expectEqual(200, got.status);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "authorization: Bearer t") != null);
}

test "--origin: other pages are refused" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var proxy: Proxy = try .init(testing.allocator, io, .{ .origins = &.{"https://ok.test"} });
    defer proxy.deinit();
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var proxy_future = try io.concurrent(Proxy.serve, .{ &proxy, &listener });
    defer proxy_future.cancel(io) catch {};
    const port = listener.socket.address.getPort();
    var got = try ask(io, port, "GET", "/http://10.0.0.1/", "Origin: https://evil.test\r\n");
    try testing.expectEqual(403, got.status);
    try testing.expect(std.mem.indexOf(u8, got.bodyText(), "evil.test may not use") != null);
    got = try ask(io, port, "OPTIONS", "/http://10.0.0.1/", "Origin: https://ok.test\r\n");
    try testing.expectEqual(204, got.status);
    try testing.expectEqualStrings("https://ok.test", got.header("access-control-allow-origin").?);
    try testing.expectEqualStrings("Origin", got.header("vary").?);
}
