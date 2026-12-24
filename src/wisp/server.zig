//! The Wisp server behind `wasm-vm wisp`: WebSocket connections that each carry many TCP and UDP
//! streams to the internet.
//!
//! One connection:
//! 1. HTTP: `GET /healthz` answers 200; anything but a WebSocket upgrade on the configured path
//!    is refused (404/426/400), then the Origin allowlist (403) and the token (401) are checked
//!    before upgrading. The token comes in a header (the `wisp-token.<token>` subprotocol or
//!    `Authorization: Bearer`), never in the URL: a request with `?token=` is refused (401), as
//!    query strings end up in logs, and nothing logs a request's query. A plain GET of the path
//!    gets the same checks before its 426, and every refusal has `Access-Control-Allow-Origin: *`:
//!    a browser doesn't tell a page why its WebSocket was refused, so the page asks that way
//!    (web/net.js diagnoseWisp), its token as `Authorization: Bearer`, whose CORS preflight
//!    (`OPTIONS`) the server allows for the origins it allows. Nothing is allocated for a
//!    connection before that but its buffers.
//! 2. Wisp v2 when the client sent `Sec-WebSocket-Protocol` (INFO handshake: UDP and stream
//!    confirmation extensions, and wasm-vm's half-close, ICMP echo, ICMP errors and downlink
//!    flow control ones, see frame.zig), else v1; then the CONTINUE on stream 0 with the
//!    per-stream window.
//! 3. Packets are decoded as they arrive. CONNECT opens a stream: the egress policy, DNS, a
//!    non-blocking connect (with a timeout), then DATA both ways until either side closes. With
//!    the half-close extension, a SHUTDOWN from the client shuts down the writing side of the
//!    socket once the buffered DATA went out; the destination's EOF ends the stream, unless the
//!    downlink half-close extension is on too: then the client gets a SHUTDOWN and the stream
//!    goes on until the client is done as well.
//!
//! ICMP errors (the extension): the UDP and ICMP sockets of a connection that has it set
//! `IP_RECVERR` / `IPV6_RECVERR`, so the kernel queues the ICMP errors they get (from any router
//! on the way, with its address) instead of dropping them; the server reads the queue whenever a
//! receive or send reports an error, and passes each on. A send that fails because the server
//! itself has no route (or a local firewall refuses it) becomes such an error without an address.
//! HOP_LIMIT sets the socket's `IP_TTL` / `IPV6_UNICAST_HOPS`. None of this needs privileges.
//!
//! ICMP errors and the TTL for TCP (the TCP ICMP errors extension): a TCP stream's socket has
//! `IP_RECVERR` / `IPV6_RECVERR` while it connects, so an ICMP error that ends the connect is in
//! its error queue (with the router's address), and the client gets it before the CLOSE. Once
//! connected the option goes off again: an established connection takes ICMP errors as the kernel
//! does by default (soft errors, retried; the path MTU), instead of failing at the first. A
//! CONNECT_HOP_LIMIT sets the socket's TTL / hop limit before the connect (and one SYN
//! retransmission at most, `TCP_SYNCNT`): a traceroute probe, which a router on the way answers
//! with a time exceeded. Probes pass the egress policy like every stream, each on its own, and
//! `Config.probe_rate` limits how many a connection may open.
//!
//! ICMP echo streams use ping sockets (`SOCK_DGRAM`, `IPPROTO_ICMP`/`IPPROTO_ICMPV6`), which
//! Linux allows the groups in `net.ipv4.ping_group_range` (both families), or raw sockets
//! (`CAP_NET_RAW`); `detectIcmp` finds out which, per family, and the server offers the
//! extension for those it can ping. One socket per stream, connected to the destination: the
//! kernel picks the echo identifier of a ping socket and passes it only its replies; with a raw
//! socket the server picks one and filters the replies by it.
//!
//! Published ports (the extension, only with `Config.publish`): a client may ask the server to
//! listen on a port, and gets the connections that come in on it as streams. The server listens on
//! the addresses `publish` names and no others, only while a client asked for the port, and for one
//! client at a time: the listening sockets close with its connection. The egress policy has no say
//! in these: they come in. Each client has at most `Config.max_inbound` of them (more are reset),
//! and what comes from outside can't hold up the rest of the connection: a stream reads at most
//! `wisp.inbound_window` ahead of the client, and what waits for a slow or stuck peer is bounded on
//! its own (`inbound_buffer`), not taken from the connection's `session_buffer`. One on which
//! nothing has come from either side for `Config.inbound_silent_timeout` is reset, and keepalives
//! find the peers that are gone.
//!
//! Threads: one event loop (epoll, edge-triggered, non-blocking sockets) runs every connection
//! and every stream. Name lookups block in Zig 0.16's resolver, so they run on a small pool of
//! `Config.dns_threads` threads at most, which exit when idle. So a server has two threads at
//! rest (the caller's, waiting, and the loop) however many streams it serves.
//!
//! Memory stays bounded: each TCP stream buffers at most one CONTINUE window of packets (see
//! `wisp.ServerWindow`), all streams of a connection together at most `Config.session_buffer`
//! bytes (the connection stops reading the WebSocket until the destinations catch up), and a
//! slow client stops the reads from its destinations (TCP backpressure) once `out_high` bytes
//! wait for it, instead of buffering more. With the downlink flow control extension a TCP
//! stream's reads also stop once the client has as many of its bytes as it said it can take, until
//! its CREDIT says it took some.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const linux = std.os.linux;
const websocket = @import("websocket");
const ws = websocket.server;
const wisp = @import("frame.zig");
const Policy = @import("policy.zig").Policy;
const log = std.log.scoped(.wisp);

pub const Config = struct {
    policy: Policy = .{},
    /// The shared secret clients must present; null accepts everyone (local development only).
    token: ?[]const u8,
    /// The WebSocket endpoint; Wisp clients expect a trailing slash.
    path: []const u8 = "/",
    /// Allowed `Origin` values; empty allows any. Requests without an Origin (non-browser
    /// clients) are allowed either way.
    origins: []const []const u8 = &.{},
    max_connections: u32 = 256,
    /// Streams open at once per connection.
    max_streams: u32 = 128,
    /// Bytes per second per connection and direction; 0 is unlimited.
    rate: u64 = 0,
    udp: bool = true,
    /// wasm-vm's half-close extension (SHUTDOWN from the client).
    half_close: bool = true,
    /// wasm-vm's downlink half-close extension (SHUTDOWN from the server).
    downlink_half_close: bool = true,
    /// wasm-vm's ICMP errors extension (ICMP_ERROR, HOP_LIMIT).
    icmp_errors: bool = true,
    /// wasm-vm's downlink flow control extension (CREDIT).
    downlink_credit: bool = true,
    /// wasm-vm's TCP ICMP errors extension (CONNECT_HOP_LIMIT, ICMP_ERROR for TCP connects).
    tcp_icmp_errors: bool = true,
    /// TTL-limited TCP connects (CONNECT_HOP_LIMIT, traceroute's probes) a connection may open
    /// per second, in bursts of up to `ProbeLimiter.burst_seconds`' worth; 0 is unlimited.
    probe_rate: u32 = 16,
    /// wasm-vm's ICMP echo extension: the sockets to ping with (`detectIcmp`), none: not offered.
    icmp: IcmpSockets = .{},
    /// The per-stream CONTINUE window, in packets.
    window: u32 = 128,
    /// The largest WebSocket message (one Wisp packet) a client may send.
    max_message: u32 = 1 << 20,
    /// Bytes buffered towards destinations across a connection's streams.
    session_buffer: usize = 16 << 20,
    handshake_timeout: Io.Duration = .fromSeconds(10),
    connect_timeout: Io.Duration = .fromSeconds(10),
    /// A UDP stream with no datagrams either way for this long is closed (0x47).
    udp_idle_timeout: Io.Duration = .fromSeconds(120),
    ping_interval: Io.Duration = .fromSeconds(30),
    /// A connection that sends nothing (not even pongs) for this long is dropped.
    idle_timeout: Io.Duration = .fromSeconds(90),
    /// Name lookups at once (each on a thread of its own while it runs).
    dns_threads: u32 = 8,
    /// wasm-vm's published ports extension: where the server may listen for a client (none: not
    /// offered). Every address once, with a port.
    publish: []const net.IpAddress = &.{},
    /// Connections into a client's side at once.
    max_inbound: u32 = wisp.max_inbound,
    /// One of them with no data yet, either way, is reset after this long, and so is one whose
    /// client is done but whose peer has taken nothing of the rest for this long.
    inbound_silent_timeout: Io.Duration = .fromSeconds(60),
};

/// How the server can send echo requests to one family.
pub const IcmpSocket = enum {
    none,
    /// Unprivileged ICMP sockets (`net.ipv4.ping_group_range`).
    ping,
    /// Raw sockets (`CAP_NET_RAW`).
    raw,
};

pub const IcmpSockets = struct {
    ipv4: IcmpSocket = .none,
    ipv6: IcmpSocket = .none,

    /// The ICMP extension's payload: the families there are sockets for.
    pub fn families(i: IcmpSockets) u8 {
        return (if (i.ipv4 != .none) wisp.icmp_ipv4 else 0) | (if (i.ipv6 != .none) wisp.icmp_ipv6 else 0);
    }

    fn of(i: IcmpSockets, address: net.IpAddress) IcmpSocket {
        return switch (address) {
            .ip4 => i.ipv4,
            .ip6 => i.ipv6,
        };
    }
};

/// Which sockets this process may ping with: a ping socket if it can open one, else a raw one.
/// (Whether there is a route, e.g. for IPv6, shows only when the pings go out.)
pub fn detectIcmp() IcmpSockets {
    return .{
        .ipv4 = icmpSocketKind(linux.AF.INET, linux.IPPROTO.ICMP),
        .ipv6 = icmpSocketKind(linux.AF.INET6, linux.IPPROTO.ICMPV6),
    };
}

fn icmpSocketKind(family: u32, protocol: u32) IcmpSocket {
    for ([_]IcmpSocket{ .ping, .raw }) |kind| {
        const fd = openIcmp(family, protocol, kind) catch continue;
        _ = linux.close(fd);
        return kind;
    }
    return .none;
}

fn openIcmp(family: u32, protocol: u32, kind: IcmpSocket) error{Unavailable}!Fd {
    const mode: u32 = if (kind == .raw) linux.SOCK.RAW else linux.SOCK.DGRAM;
    const rc = linux.socket(family, mode | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, protocol);
    if (linux.errno(rc) != .SUCCESS) return error.Unavailable;
    return @intCast(rc);
}

/// The stack size of the server's threads (the event loop and the DNS workers), and of the Io
/// pool `wasm-vm wisp` runs it on. Below 2 MiB, transparent huge pages cannot back the stacks.
/// The deepest path (a name lookup) uses well under 256 KiB.
pub const stack_size = 1 << 20;

/// The downlinks of a connection stop reading their destinations while this much waits to go to
/// the client.
const out_high = 256 << 10;
/// Reading from a client stops while this much waits to go to it (pongs and CONTINUEs).
const out_max = 1 << 20;
/// The most read from a TCP destination at once.
const down_chunk = 32 << 10;
/// The window of a stream into the client's side, in packets, and the bytes it may buffer (what
/// clients send is at most 64 KiB a packet; one that sends more than this ahead is cut off).
const inbound_packets = 16;
const inbound_buffer = 2 << 20;
/// The largest HTTP request head (the old reader buffer).
const max_head = 16 << 10;
/// How often timeouts are checked and pings go out.
const tick_interval = 500 * std.time.ns_per_ms;
/// How long an idle DNS worker waits for more work before it exits.
const dns_idle = 10 * std.time.ns_per_s;
/// Work done for one connection or stream before others get their turn.
const max_messages_per_turn = 64;
const max_packets_per_turn = 32;
const max_chunks_per_turn = 4;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    connections: std.atomic.Value(u32) = .init(0),
    next_id: std.atomic.Value(u64) = .init(1),

    pub fn init(gpa: std.mem.Allocator, io: Io, config: Config) Server {
        return .{ .gpa = gpa, .io = io, .config = config };
    }

    pub const ServeError = error{ SystemResources, Unexpected, OutOfMemory } || std.Thread.SpawnError || Io.Cancelable;

    /// Serves `listener` until canceled, on an event-loop thread of its own (the calling task
    /// waits). The listener is switched to non-blocking mode.
    pub fn serve(s: *Server, listener: *net.Server) ServeError!void {
        const loop = try s.gpa.create(Loop);
        defer s.gpa.destroy(loop);
        try loop.init(s, listener.socket.handle);
        defer loop.deinit();
        const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Loop.run, .{loop});
        loop.finished.wait(s.io) catch |err| {
            loop.stop();
            thread.join();
            return err;
        };
        thread.join();
        return error.Unexpected;
    }

    const Accepted = struct { v2: bool };

    /// Checks the request and either answers it with an error (null) or upgrades it.
    fn accept(s: *Server, request: *http.Server.Request, id: u64, peer: net.IpAddress) !?Accepted {
        const target = request.head.target;
        const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
        if (request.head.method == .GET and std.mem.eql(u8, path, "/healthz")) {
            try request.respond("ok\n", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} });
            return null;
        }
        if (!std.mem.eql(u8, path, s.config.path)) return s.refuse(request, id, peer, .not_found, "unknown path", null);
        if (request.head.method == .OPTIONS) return s.preflight(request, id, peer);
        const upgrade = ws.Upgrade.parse(request) catch |err| {
            if (err == error.NotUpgrade and request.head.method == .GET) {
                const plain = ws.Upgrade.fields(request);
                if (!s.originAllowed(plain.origin)) return s.refuse(request, id, peer, .forbidden, "origin not allowed (plain GET)", null);
                if (queryToken(plain.query)) return s.refuseQueryToken(request, id, peer);
                if (!s.authorized(&plain)) return s.refuse(request, id, peer, .unauthorized, "missing or wrong token (plain GET)", null);
            }
            const version: ?http.Header = if (err == error.UnsupportedVersion) .{ .name = "sec-websocket-version", .value = "13" } else null;
            return s.refuse(request, id, peer, ws.status(err), @errorName(err), version);
        };
        if (!s.originAllowed(upgrade.origin)) return s.refuse(request, id, peer, .forbidden, "origin not allowed", null);
        if (queryToken(upgrade.query)) return s.refuseQueryToken(request, id, peer);
        if (!s.authorized(&upgrade)) return s.refuse(request, id, peer, .unauthorized, "missing or wrong token", null);

        // Echo a subprotocol the client offered (browsers require it), never the token one.
        var protocol: ?[]const u8 = null;
        var it = upgrade.protocolIterator();
        while (it.next()) |p| {
            if (std.mem.startsWith(u8, p, token_protocol_prefix)) continue;
            if (std.mem.eql(u8, p, "wisp-v2")) {
                protocol = p;
                break;
            }
            if (protocol == null) protocol = p;
        }
        const v2 = upgrade.protocols != null;
        const out = request.server.out;
        try ws.writeAccept(out, upgrade.key, protocol);
        try out.flush();
        return .{ .v2 = v2 };
    }

    /// Answers the CORS preflight of a page's plain GET with its token as `Authorization: Bearer`
    /// (diagnoseWisp): allowed for the origins the server allows, else 403 without CORS headers
    /// (the page's GET then fails; without the header it learns its 403).
    fn preflight(s: *Server, request: *http.Server.Request, id: u64, peer: net.IpAddress) !?Accepted {
        const plain = ws.Upgrade.fields(request);
        var private_network = false;
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "access-control-request-private-network")) private_network = std.mem.eql(u8, h.value, "true");
        }
        if (!s.originAllowed(plain.origin)) {
            log.info("conn {d} {f}: 403 origin not allowed (preflight)", .{ id, peer });
            try request.respond("403 Forbidden\n", .{ .status = .forbidden, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} });
            return null;
        }
        log.debug("conn {d} {f}: 204 preflight", .{ id, peer });
        var headers: [6]http.Header = .{
            .{ .name = "access-control-allow-origin", .value = "*" },
            .{ .name = "access-control-allow-methods", .value = "GET" },
            .{ .name = "access-control-allow-headers", .value = "authorization" },
            .{ .name = "access-control-max-age", .value = "600" },
            .{ .name = "vary", .value = "origin" },
            undefined,
        };
        var n: usize = 5;
        // (Chrome's Private Network Access: a public page asking a server on a private network.)
        if (private_network) {
            headers[n] = .{ .name = "access-control-allow-private-network", .value = "true" };
            n += 1;
        }
        try request.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = headers[0..n] });
        return null;
    }

    /// A token in the URL's query: refused whatever it is, with why (the query isn't logged).
    fn refuseQueryToken(s: *Server, request: *http.Server.Request, id: u64, peer: net.IpAddress) !?Accepted {
        return s.refuseWith(request, id, peer, .unauthorized, "token in the URL query, refused", null, query_token_text);
    }

    fn refuse(
        s: *Server,
        request: *http.Server.Request,
        id: u64,
        peer: net.IpAddress,
        status: http.Status,
        why: []const u8,
        extra: ?http.Header,
    ) !?Accepted {
        return s.refuseWith(request, id, peer, status, why, extra, null);
    }

    /// `why` goes to the log, `body` (else the status) to the client.
    fn refuseWith(
        s: *Server,
        request: *http.Server.Request,
        id: u64,
        peer: net.IpAddress,
        status: http.Status,
        why: []const u8,
        extra: ?http.Header,
        body: ?[]const u8,
    ) !?Accepted {
        _ = s;
        log.info("conn {d} {f}: {d} {s}", .{ id, peer, @intFromEnum(status), why });
        var text_buffer: [64]u8 = undefined;
        const text = body orelse std.fmt.bufPrint(&text_buffer, "{d} {s}\n", .{ @intFromEnum(status), status.phrase() orelse "" }) catch unreachable;
        // (Any page may read why: it learns no more than a WebSocket's own failure tells it.)
        var headers: [3]http.Header = .{ .{ .name = "content-type", .value = "text/plain" }, .{ .name = "access-control-allow-origin", .value = "*" }, undefined };
        var n: usize = 2;
        if (extra) |h| {
            headers[2] = h;
            n = 3;
        }
        try request.respond(text, .{ .status = status, .keep_alive = false, .extra_headers = headers[0..n] });
        return null;
    }

    fn originAllowed(s: *const Server, origin: ?[]const u8) bool {
        if (s.config.origins.len == 0) return true;
        const o = origin orelse return true;
        for (s.config.origins) |allowed| if (std.ascii.eqlIgnoreCase(o, allowed)) return true;
        return false;
    }

    /// The token may come as `Authorization: Bearer` or a `wisp-token.<token>` subprotocol
    /// (browsers can't set headers on a WebSocket, but can offer subprotocols); never in the URL
    /// (`queryToken`).
    fn authorized(s: *const Server, upgrade: *const ws.Upgrade) bool {
        const token = s.config.token orelse return true;
        var ok = false;
        if (upgrade.authorization) |value| {
            const bearer = "Bearer ";
            if (value.len > bearer.len and std.ascii.eqlIgnoreCase(value[0..bearer.len], bearer))
                ok = ok or tokenEql(token, std.mem.trim(u8, value[bearer.len..], " "));
        }
        var it = upgrade.protocolIterator();
        while (it.next()) |p| {
            if (std.mem.startsWith(u8, p, token_protocol_prefix)) ok = ok or tokenEql(token, p[token_protocol_prefix.len..]);
        }
        return ok;
    }
};

pub const token_protocol_prefix = "wisp-token.";

/// What a client that sent its token in the URL gets told (with a 401).
pub const query_token_text = "401 Unauthorized: wasm-vm wisp doesn't take a token in the URL (?token=), which logs and " ++
    "browser histories keep: send it as the WebSocket subprotocol wisp-token.<token> or as Authorization: Bearer <token>\n";

/// Whether the query (without `?`) has a `token` parameter (with a value or without, any case,
/// percent-encoded or not).
pub fn queryToken(query: []const u8) bool {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const name = pair[0 .. std.mem.findScalar(u8, pair, '=') orelse pair.len];
        var buffer: [16]u8 = undefined;
        if (name.len > buffer.len) continue;
        @memcpy(buffer[0..name.len], name);
        if (std.ascii.eqlIgnoreCase(std.Uri.percentDecodeInPlace(buffer[0..name.len]), "token")) return true;
    }
    return false;
}

/// Compares tokens in constant time (for any lengths) by comparing their SHA-256 digests.
pub fn tokenEql(expected: []const u8, given: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var a: [Sha256.digest_length]u8 = undefined;
    var b: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(expected, &a, .{});
    Sha256.hash(given, &b, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, a, b);
}

/// A token bucket: `rate` bytes per second, bursts of up to one second's worth.
pub const Limiter = struct {
    rate: u64,
    tokens: i64,
    last: i64,

    pub fn init(rate: u64, t: i64) Limiter {
        return .{ .rate = rate, .tokens = @intCast(@min(rate, std.math.maxInt(i32))), .last = t };
    }

    /// Takes `n` bytes' worth at time `t` (ns) and returns how long to wait before sending them.
    pub fn reserve(l: *Limiter, t: i64, n: usize) i64 {
        if (l.rate == 0) return 0;
        const rate: i64 = @intCast(@min(l.rate, std.math.maxInt(i32)));
        const refill = @divTrunc(@as(i128, t - l.last) * rate, std.time.ns_per_s);
        l.last = t;
        l.tokens = @intCast(@min(rate, l.tokens + refill));
        l.tokens -= @intCast(n);
        if (l.tokens >= 0) return 0;
        return @divTrunc(-l.tokens * std.time.ns_per_s, rate);
    }
};

/// Counts the TTL-limited TCP connects (traceroute's probes) of a connection: `rate` a second,
/// and bursts of up to `burst_seconds`' worth (a traceroute sends many at once); 0 is unlimited.
pub const ProbeLimiter = struct {
    rate: u32,
    /// The time saved up, in ns: each probe takes a `rate`th of a second of it.
    saved: i64,
    last: i64,

    pub const burst_seconds = 4;

    pub fn init(rate: u32, t: i64) ProbeLimiter {
        return .{ .rate = rate, .saved = burst_seconds * std.time.ns_per_s, .last = t };
    }

    /// Whether a probe may go out at time `t` (ns); takes its share if so.
    pub fn take(l: *ProbeLimiter, t: i64) bool {
        if (l.rate == 0) return true;
        const cost: i64 = @divTrunc(std.time.ns_per_s, l.rate);
        l.saved = @min(burst_seconds * std.time.ns_per_s, l.saved + @max(0, t - l.last));
        l.last = t;
        if (l.saved < cost) return false;
        l.saved -= cost;
        return true;
    }
};

const Node = std.DoublyLinkedList.Node;
const Fd = linux.fd_t;

/// What the loop knows about a socket: the part of a connection or stream that epoll events
/// point to (edge-triggered: `readable` / `writable` stay set until a call would block).
const Source = struct {
    kind: enum { session, stream, port },
    /// In the run queue (or, once dead, the graveyard).
    node: Node = .{},
    /// The run-queue generation it is queued in, 0 if none (see `Loop.enqueue`).
    queued: u64 = 0,
    dead: bool = false,
    readable: bool = false,
    writable: bool = false,
};

const listener_tag = 0;
const wake_tag = 1;

const Loop = struct {
    server: *Server,
    gpa: std.mem.Allocator,
    io: Io,
    config: *const Config,
    epoll: Fd,
    /// An eventfd: DNS results are in, or `stop` was called.
    wake: Fd,
    listener: Fd,
    /// Accepting may not block (edge-triggered), unless paused until `accept_resume`.
    listener_ready: bool = true,
    accept_resume: i64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Set when `run` returns.
    finished: Io.Event = .unset,
    sessions: std.DoublyLinkedList = .{},
    /// The echo identifier of the next ICMP stream on a raw socket.
    next_ident: u16 = 1,
    /// Sources with work to do; `batch` is the part being worked through, `generation` the
    /// queue's (`generation - 1` the batch's).
    queue: std.DoublyLinkedList = .{},
    batch: std.DoublyLinkedList = .{},
    generation: u64 = 2,
    /// Sessions with bytes to send.
    dirty: std.DoublyLinkedList = .{},
    /// Dead sources, freed at the end of the iteration (events may still name them until then).
    graveyard: std.DoublyLinkedList = .{},
    /// Sessions waiting for their bandwidth limiter.
    paused: u32 = 0,
    next_tick: i64 = 0,
    /// Reads from destinations land here first.
    scratch: []u8,
    resolver: Resolver,
    /// `Config.publish`.
    ports: []Port,

    const InitError = error{ SystemResources, Unexpected, OutOfMemory };

    fn init(l: *Loop, server: *Server, listener: Fd) InitError!void {
        const epoll = try sysFd(linux.epoll_create1(linux.EPOLL.CLOEXEC));
        errdefer _ = linux.close(epoll);
        const wake = try sysFd(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
        errdefer _ = linux.close(wake);
        const scratch = try server.gpa.alloc(u8, max_datagram + 1);
        errdefer server.gpa.free(scratch);
        const ports = try server.gpa.alloc(Port, server.config.publish.len);
        errdefer server.gpa.free(ports);
        for (ports, server.config.publish) |*p, address| p.* = .{ .loop = l, .address = address };
        l.* = .{
            .server = server,
            .gpa = server.gpa,
            .io = server.io,
            .config = &server.config,
            .epoll = epoll,
            .wake = wake,
            .listener = listener,
            .scratch = scratch,
            .ports = ports,
            .resolver = .{ .io = server.io, .wake = wake, .max = @max(1, server.config.dns_threads) },
        };
        const flags = linux.fcntl(listener, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return error.Unexpected;
        if (linux.errno(linux.fcntl(listener, linux.F.SETFL, flags | @as(usize, 1 << @bitOffsetOf(linux.O, "NONBLOCK")))) != .SUCCESS) return error.Unexpected;
        try l.watch(listener, listener_tag);
        try l.watch(wake, wake_tag);
    }

    fn deinit(l: *Loop) void {
        _ = linux.close(l.epoll);
        _ = linux.close(l.wake);
        l.gpa.free(l.scratch);
        l.gpa.free(l.ports);
    }

    /// Asks `run` to end every connection and return (from any thread).
    fn stop(l: *Loop) void {
        l.stopping.store(true, .release);
        signal(l.wake);
    }

    fn watch(l: *Loop, fd: Fd, data: usize) error{ SystemResources, Unexpected }!void {
        var event: linux.epoll_event = .{
            .events = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.RDHUP | linux.EPOLL.ET,
            .data = .{ .ptr = data },
        };
        switch (linux.errno(linux.epoll_ctl(l.epoll, linux.EPOLL.CTL_ADD, fd, &event))) {
            .SUCCESS => {},
            .NOMEM, .NOSPC => return error.SystemResources,
            else => return error.Unexpected,
        }
    }

    fn run(l: *Loop) void {
        defer l.finished.set(l.io);
        var events: [256]linux.epoll_event = undefined;
        l.next_tick = now(l.io) + tick_interval;
        while (!l.stopping.load(.acquire)) {
            const rc = linux.epoll_wait(l.epoll, &events, events.len, l.timeout(now(l.io)));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => |e| {
                    log.err("epoll_wait: {t}", .{e});
                    break;
                },
            }
            // Only flags and the queue change here: nothing dies while events may name it.
            var resolved = false;
            for (events[0..rc]) |event| switch (event.data.ptr) {
                listener_tag => l.listener_ready = true,
                wake_tag => {
                    var count: u64 = undefined;
                    _ = linux.read(l.wake, std.mem.asBytes(&count), 8);
                    resolved = true;
                },
                else => |ptr| {
                    const src: *Source = @ptrFromInt(ptr);
                    const in = linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR;
                    const out = linux.EPOLL.OUT | linux.EPOLL.HUP | linux.EPOLL.ERR;
                    if (event.events & in != 0) src.readable = true;
                    if (event.events & out != 0) src.writable = true;
                    l.enqueue(src);
                },
            };
            const t = now(l.io);
            if (resolved) l.resolver.collect(l);
            l.acceptAll(t);
            l.timers(t);
            l.work();
            l.flushAll();
            l.bury();
        }
        l.shutdown();
    }

    /// Milliseconds until something is due (0 if work is queued).
    fn timeout(l: *Loop, t: i64) i32 {
        if (l.queue.first != null or l.dirty.first != null) return 0;
        var due = l.next_tick;
        if (l.listener_ready) due = @min(due, l.accept_resume);
        if (l.paused > 0) {
            var it = l.sessions.first;
            while (it) |node| : (it = node.next) {
                const s: *Session = @fieldParentPtr("node", node);
                if (s.up_resume) |r| due = @min(due, r);
                if (s.down_resume) |r| due = @min(due, r);
            }
        }
        if (due <= t) return 0;
        return @intCast(@min(std.math.maxInt(i32), @divFloor(due - t + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
    }

    /// Queues `src` to run in the next `work` (once, however often it is queued).
    fn enqueue(l: *Loop, src: *Source) void {
        if (src.dead or src.queued == l.generation or src.queued == l.generation - 1) return;
        src.queued = l.generation;
        l.queue.append(&src.node);
    }

    fn unqueue(l: *Loop, src: *Source) void {
        if (src.queued == l.generation) l.queue.remove(&src.node) else if (src.queued == l.generation - 1) l.batch.remove(&src.node);
        src.queued = 0;
    }

    /// Runs what is queued. What gets queued meanwhile waits for the next iteration, so busy
    /// sources take turns with new events.
    fn work(l: *Loop) void {
        l.batch = l.queue;
        l.queue = .{};
        l.generation += 1;
        while (l.batch.popFirst()) |node| {
            const src: *Source = @fieldParentPtr("node", node);
            src.queued = 0;
            switch (src.kind) {
                .session => @as(*Session, @fieldParentPtr("src", src)).process(),
                .stream => @as(*Stream, @fieldParentPtr("src", src)).process(),
                .port => @as(*Port, @fieldParentPtr("src", src)).process(),
            }
        }
    }

    fn markDirty(l: *Loop, s: *Session) void {
        if (s.dirty or s.src.dead) return;
        s.dirty = true;
        l.dirty.append(&s.flush_node);
    }

    fn flushAll(l: *Loop) void {
        while (l.dirty.popFirst()) |node| {
            const s: *Session = @fieldParentPtr("flush_node", node);
            s.dirty = false;
            s.flush();
        }
    }

    fn bury(l: *Loop) void {
        while (l.graveyard.popFirst()) |node| {
            const src: *Source = @fieldParentPtr("node", node);
            switch (src.kind) {
                .session => {
                    const s: *Session = @fieldParentPtr("src", src);
                    s.ws.deinit();
                    l.gpa.destroy(s);
                },
                .stream => {
                    const st: *Stream = @fieldParentPtr("src", src);
                    l.gpa.free(st.ring);
                    l.gpa.destroy(st);
                },
                // (These live as long as the loop.)
                .port => unreachable,
            }
        }
    }

    fn shutdown(l: *Loop) void {
        while (l.sessions.first) |node| {
            const s: *Session = @fieldParentPtr("node", node);
            s.end(false);
        }
        l.bury();
        l.resolver.stop(l.gpa);
    }

    fn acceptAll(l: *Loop, t: i64) void {
        if (!l.listener_ready or t < l.accept_resume) return;
        for (0..64) |_| {
            var address: Io.Threaded.PosixAddress = undefined;
            var len: linux.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
            const rc = linux.accept4(l.listener, &address.any, &len, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => l.open(@intCast(rc), Io.Threaded.addressFromPosix(&address), t),
                .AGAIN => {
                    l.listener_ready = false;
                    return;
                },
                .INTR, .CONNABORTED, .PROTO, .PERM => {},
                else => |e| {
                    log.err("accept: {s}", .{switch (e) {
                        .MFILE => "ProcessFdQuotaExceeded",
                        .NFILE => "SystemFdQuotaExceeded",
                        .NOBUFS, .NOMEM => "SystemResources",
                        else => @tagName(e),
                    }});
                    l.accept_resume = t + 100 * std.time.ns_per_ms;
                    return;
                },
            }
        }
    }

    /// A new connection: it gets a session right away, refused (503) if too many are open.
    fn open(l: *Loop, fd: Fd, peer: net.IpAddress, t: i64) void {
        const server = l.server;
        const id = server.next_id.fetchAdd(1, .monotonic);
        const full = server.connections.fetchAdd(1, .monotonic) >= l.config.max_connections;
        const s = l.gpa.create(Session) catch {
            _ = linux.close(fd);
            _ = server.connections.fetchSub(1, .monotonic);
            return;
        };
        s.* = .{
            .loop = l,
            .fd = fd,
            .id = id,
            .peer = peer,
            .ws = .init(l.gpa, l.config.max_message, t),
            .udp = l.config.udp,
            .up_limit = .init(l.config.rate, t),
            .down_limit = .init(l.config.rate, t),
            .probes = .init(l.config.probe_rate, t),
            .started = t,
            .deadline = t + nanoseconds(l.config.handshake_timeout),
            .last_ping = t,
        };
        l.watch(fd, @intFromPtr(&s.src)) catch {
            _ = linux.close(fd);
            s.ws.deinit();
            l.gpa.destroy(s);
            _ = server.connections.fetchSub(1, .monotonic);
            return;
        };
        l.sessions.append(&s.node);
        // Frames are queued and sent together once per loop iteration, so Nagle's algorithm
        // only adds delay (a small DATA waiting behind an unacknowledged CONTINUE).
        const one: c_int = 1;
        _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(c_int));
        if (full) {
            log.warn("conn {d} {f}: refused, {d} connections open", .{ id, peer, l.config.max_connections });
            s.ws.writeRaw("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            s.end(true);
        }
    }

    fn timers(l: *Loop, t: i64) void {
        if (l.paused > 0) {
            var it = l.sessions.first;
            while (it) |node| {
                it = node.next;
                const s: *Session = @fieldParentPtr("node", node);
                s.resume_(t);
            }
        }
        if (t < l.next_tick) return;
        l.next_tick = t + tick_interval;
        // (Those whose last accept failed for want of a file descriptor or memory.)
        for (l.ports) |*p| if (p.src.readable) l.enqueue(&p.src);
        var it = l.sessions.first;
        while (it) |node| {
            it = node.next;
            const s: *Session = @fieldParentPtr("node", node);
            s.tick(t);
        }
    }
};

/// An address of `Config.publish`, and the client the server listens there for, if any.
const Port = struct {
    src: Source = .{ .kind = .port },
    loop: *Loop,
    address: net.IpAddress,
    session: ?*Session = null,
    fd: Fd = -1,

    fn open(p: *Port, s: *Session) ListenError!void {
        const fd = try listenOn(p.address);
        errdefer _ = linux.close(fd);
        p.src.readable = false;
        p.loop.watch(fd, @intFromPtr(&p.src)) catch return error.SystemResources;
        p.fd = fd;
        p.session = s;
    }

    /// (Connections the server hasn't accepted yet are reset.)
    fn close(p: *Port) void {
        if (p.session == null) return;
        _ = linux.close(p.fd);
        p.fd = -1;
        p.session = null;
        p.loop.unqueue(&p.src);
        p.src.readable = false;
    }

    /// Accepts what came in.
    fn process(p: *Port) void {
        const l = p.loop;
        const s = p.session orelse return;
        for (0..16) |_| {
            if (!p.src.readable) return;
            // The client is behind with what it has: the connections wait with the system.
            if (s.ws.pending().len >= out_high) {
                s.out_blocked = true;
                return;
            }
            var address: Io.Threaded.PosixAddress = undefined;
            var len: linux.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
            const rc = linux.accept4(p.fd, &address.any, &len, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
            switch (linux.errno(rc)) {
                .SUCCESS => s.cameIn(p.address.getPort(), @intCast(rc), Io.Threaded.addressFromPosix(&address)),
                .AGAIN => p.src.readable = false,
                .INTR, .CONNABORTED, .PROTO, .PERM => {},
                // Again at the next tick (`Loop.timers`).
                else => |e| return log.err("accept on {f}: {t}", .{ p.address, e }),
            }
        }
        l.enqueue(&p.src);
    }
};

pub const ListenError = error{ AddressInUse, AddressUnavailable, AccessDenied, SystemResources, Unexpected };

/// A non-blocking listening socket on `address`; [::] is IPv6 only, so 0.0.0.0 can have the same port.
fn listenOn(address: net.IpAddress) ListenError!Fd {
    const family: u32 = switch (address) {
        .ip4 => linux.AF.INET,
        .ip6 => linux.AF.INET6,
    };
    const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.AddressUnavailable,
        else => return error.SystemResources,
    }
    const fd: Fd = @intCast(rc);
    errdefer _ = linux.close(fd);
    const one: c_int = 1;
    // (A port whose last connections are still in TIME_WAIT.)
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int));
    if (address == .ip6) _ = linux.setsockopt(fd, linux.SOL.IPV6, linux.IPV6.V6ONLY, std.mem.asBytes(&one), @sizeOf(c_int));
    var storage: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(&address, &storage);
    for ([_]usize{ linux.bind(fd, &storage.any, len), linux.listen(fd, 128) }) |result| switch (linux.errno(result)) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.Unexpected,
    };
    return fd;
}

/// Whether the server could listen on `address` now (`wasm-vm wisp` asks at its start, so that a
/// wrong --publish shows at once and not when a client comes).
pub fn tryListen(address: net.IpAddress) ListenError!void {
    _ = linux.close(try listenOn(address));
}

const Session = struct {
    src: Source = .{ .kind = .session },
    loop: *Loop,
    fd: Fd,
    id: u64,
    peer: net.IpAddress,
    ws: ws.Conn,
    phase: enum {
        /// Reading the HTTP request.
        http,
        /// Wisp v2: waiting for the client's INFO.
        info,
        open,
        /// Over: sending what is queued (an HTTP error, a close frame), then closing.
        closing,
    } = .http,
    /// Whether clients may open UDP streams (v2: if both sides announced the extension).
    udp: bool,
    /// v2 stream confirmation: a CONTINUE once a TCP stream's socket is connected.
    confirm: bool = false,
    /// wasm-vm's extensions, if both sides announced them: SHUTDOWN, and the families of ICMP
    /// streams.
    half_close: bool = false,
    icmp: u8 = 0,
    downlink_half_close: bool = false,
    icmp_errors: bool = false,
    tcp_icmp_errors: bool = false,
    publish: bool = false,
    /// The downlink window of every TCP stream (the downlink flow control extension), 0: none.
    credit_window: u32 = 0,
    started: i64,
    /// The handshake must be over by then, or (closing) the queue sent.
    deadline: i64,
    last_ping: i64,
    /// In `Loop.sessions`.
    node: Node = .{},
    /// In `Loop.dirty` while `dirty`.
    flush_node: Node = .{},
    dirty: bool = false,
    /// The streams the client can address.
    streams: std.AutoHashMapUnmanaged(u32, *Stream) = .empty,
    /// Every stream alive, including those the client closed that still flush.
    all: std.DoublyLinkedList = .{},
    live: u32 = 0,
    /// How many of them came in on a published port, and the id of the next.
    inbound: u32 = 0,
    next_inbound: u32 = wisp.inbound_bit,
    /// Bytes waiting in the buffers of the client's own streams.
    buffered: usize = 0,
    /// A DATA packet waits (held by `ws`) for `buffered` to shrink.
    budget_blocked: bool = false,
    /// Reading the client waits for the queue to it to drain.
    read_blocked: bool = false,
    /// The downlinks wait for the queue to the client to drain.
    out_blocked: bool = false,
    up_limit: Limiter,
    down_limit: Limiter,
    /// CONNECT_HOP_LIMITs (the TCP ICMP errors extension).
    probes: ProbeLimiter,
    /// Bandwidth waits: no uplink (downlink) moves until then.
    up_resume: ?i64 = null,
    down_resume: ?i64 = null,
    /// What a downlink read before the downlink limiter said to wait.
    down_held: ?struct { stream: *Stream, data: []u8 } = null,
    up_bytes: u64 = 0,
    down_bytes: u64 = 0,
    opened: u32 = 0,

    fn config(s: *const Session) *const Config {
        return s.loop.config;
    }

    fn process(s: *Session) void {
        switch (s.phase) {
            .http => s.readRequest(),
            .info, .open => s.readMessages(),
            .closing => {},
        }
        if (!s.src.dead and (s.ws.pending().len > 0 or s.phase == .closing)) s.loop.markDirty(s);
    }

    const Recv = union(enum) { data: usize, again, closed };

    fn recv(s: *Session, buffer: []u8) Recv {
        while (true) {
            const rc = linux.recvfrom(s.fd, buffer.ptr, buffer.len, 0, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => return if (rc == 0) .closed else .{ .data = rc },
                .INTR => continue,
                .AGAIN => {
                    s.src.readable = false;
                    return .again;
                },
                else => return .closed,
            }
        }
    }

    fn readRequest(s: *Session) void {
        while (true) {
            const in = s.ws.input();
            var parser: http.HeadParser = .{};
            const head_len = parser.feed(in);
            if (parser.state == .finished) return s.request(head_len);
            if (in.len >= max_head) return s.end(false);
            if (!s.src.readable) return;
            const buffer = s.ws.readBuffer() catch return s.end(false);
            switch (s.recv(buffer[0..@min(buffer.len, max_head - in.len)])) {
                .data => |n| s.ws.received(n),
                .again => return,
                .closed => return s.end(false),
            }
        }
    }

    /// The request head is in: answer it, and upgrade or close.
    fn request(s: *Session, head_len: usize) void {
        const gpa = s.loop.gpa;
        var reader: Io.Reader = .fixed(s.ws.input()[0..head_len]);
        var response: Io.Writer.Allocating = .init(gpa);
        defer response.deinit();
        var http_server: http.Server = .init(&reader, &response.writer);
        var head = http_server.receiveHead() catch return s.end(false);
        const accepted = s.loop.server.accept(&head, s.id, s.peer) catch return s.end(false);
        s.ws.writeRaw(response.written()) catch return s.end(false);
        // Frames the client sent right after the request stay in the input.
        s.ws.discard(head_len);
        const a = accepted orelse return s.end(true);

        log.info("conn {d} {f}: open, wisp v{d}", .{ s.id, s.peer, @as(u8, if (a.v2) 2 else 1) });
        s.ws.last_receive = now(s.loop.io);
        // Frames may have come with the request: read on.
        s.loop.enqueue(&s.src);
        if (!a.v2) return s.ready();
        s.phase = .info;
        var extensions: [64]u8 = undefined;
        var n: usize = 0;
        if (s.udp) n = wisp.putExtension(&extensions, n, .udp, "") catch unreachable;
        n = wisp.putExtension(&extensions, n, .stream_confirmation, "") catch unreachable;
        if (s.config().half_close) n = wisp.putExtension(&extensions, n, .half_close, "") catch unreachable;
        const families = s.config().icmp.families();
        if (families != 0) n = wisp.putExtension(&extensions, n, .icmp, &.{families}) catch unreachable;
        if (s.config().downlink_half_close) n = wisp.putExtension(&extensions, n, .downlink_half_close, "") catch unreachable;
        if (s.config().icmp_errors) n = wisp.putExtension(&extensions, n, .icmp_errors, "") catch unreachable;
        if (s.config().downlink_credit) n = wisp.putExtension(&extensions, n, .downlink_credit, "") catch unreachable;
        if (s.config().tcp_icmp_errors) n = wisp.putExtension(&extensions, n, .tcp_icmp_errors, "") catch unreachable;
        if (s.config().publish.len > 0) n = wisp.putExtension(&extensions, n, .publish, "") catch unreachable;
        s.sendPacket(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = extensions[0..n] } } }) catch return s.end(false);
    }

    /// The handshake is over: the initial CONTINUE, then packets.
    fn ready(s: *Session) void {
        s.sendPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = s.config().window } }) catch return s.end(false);
        s.phase = .open;
    }

    /// The v2 client's answer to INFO.
    fn info(s: *Session, bytes: []const u8) void {
        const packet = wisp.decode(bytes) catch {
            s.ws.close(.protocol_error, "expected INFO");
            return s.end(true);
        };
        switch (packet.payload) {
            .info => |i| {
                var client_udp = false;
                var it: wisp.ExtensionIterator = .{ .bytes = i.extensions };
                while (it.next() catch {
                    s.ws.close(.protocol_error, "bad INFO");
                    return s.end(true);
                }) |ext| switch (ext.id) {
                    .udp => client_udp = true,
                    .stream_confirmation => s.confirm = true,
                    .half_close => s.half_close = s.config().half_close,
                    .icmp => s.icmp = s.config().icmp.families(),
                    .downlink_half_close => s.downlink_half_close = s.config().downlink_half_close,
                    .icmp_errors => s.icmp_errors = s.config().icmp_errors,
                    .tcp_icmp_errors => s.tcp_icmp_errors = s.config().tcp_icmp_errors,
                    .publish => s.publish = s.config().publish.len > 0,
                    .downlink_credit => if (s.config().downlink_credit and ext.payload.len >= 4) {
                        const window = std.mem.readInt(u32, ext.payload[0..4], .little);
                        if (window >= wisp.min_downlink_window) s.credit_window = window;
                    },
                    else => {},
                };
                s.udp = s.udp and client_udp;
                s.ready();
            },
            .close => |reason| {
                log.info("conn {d}: client refused the handshake ({s})", .{ s.id, reasonName(reason) });
                s.end(false);
            },
            else => {
                s.ws.close(.protocol_error, "expected INFO");
                s.end(true);
            },
        }
    }

    fn readMessages(s: *Session) void {
        for (0..max_messages_per_turn) |_| {
            if (s.budget_blocked) return;
            if (s.ws.pending().len >= out_max) {
                s.read_blocked = true;
                return;
            }
            const message = s.ws.next(now(s.loop.io)) catch |err| return s.end(err != error.OutOfMemory);
            if (message) |m| {
                if (s.phase == .info) {
                    s.info(m.data);
                } else if (m.opcode != .binary) {
                    s.ws.close(.unsupported_data, "binary messages only");
                    return s.end(true);
                } else if (!s.handlePacket(m.data)) {
                    // The connection's buffer budget is spent: wait for the uplinks.
                    s.budget_blocked = true;
                    return;
                }
                if (s.src.dead or s.phase == .closing) return;
                s.ws.consume();
                continue;
            }
            if (!s.src.readable) return;
            const buffer = s.ws.readBuffer() catch return s.end(false);
            switch (s.recv(buffer)) {
                .data => |n| s.ws.received(n),
                .again => return,
                .closed => return s.end(false),
            }
        }
        s.loop.enqueue(&s.src);
    }

    /// Returns false if the packet must wait (the connection's buffer budget is spent).
    fn handlePacket(s: *Session, bytes: []const u8) bool {
        const packet = wisp.decode(bytes) catch |err| {
            log.debug("conn {d}: bad packet: {t}", .{ s.id, err });
            return true;
        };
        switch (packet.payload) {
            .connect => |c| s.connect(packet.stream_id, c, 0),
            .connect_hop_limit => |c| s.connect(packet.stream_id, c.connect, c.hop_limit),
            .data => |d| return s.data(packet.stream_id, d),
            .close => |reason| s.clientClose(packet.stream_id, reason),
            .shutdown => s.clientShutdown(packet.stream_id),
            .hop_limit => |ttl| s.hopLimit(packet.stream_id, ttl),
            .credit => |n| s.credit(packet.stream_id, n),
            .listen => |port| s.listen(port),
            // The client's end took a connection that came in (its window is a fixed one, see
            // `Stream.allowance`).
            .@"continue" => if (s.streams.get(packet.stream_id)) |st| if (st.inbound) {
                log.debug("conn {d} stream {d}: the client took it", .{ s.id, st.id });
            },
            // Servers only send ICMP_ERROR, LISTENING and ACCEPT; INFO belongs to the handshake.
            .info, .icmp_error, .listening, .accept => {},
        }
        return true;
    }

    /// A CONNECT, or (`hop_limit` != 0) a CONNECT_HOP_LIMIT.
    fn connect(s: *Session, id: u32, c: wisp.Connect, hop_limit: u8) void {
        if (id == 0) return;
        if (hop_limit != 0 and (!s.tcp_icmp_errors or c.stream_type != .tcp)) return s.refuse(id, c, .invalid_info);
        const gpa = s.loop.gpa;
        const host = std.mem.trim(u8, c.hostname, " ");
        const kind: wisp.StreamType = switch (c.stream_type) {
            .tcp => .tcp,
            .udp => if (s.udp) .udp else return s.refuse(id, c, .invalid_info),
            .icmp => if (s.icmp != 0) .icmp else return s.refuse(id, c, .invalid_info),
            _ => return s.refuse(id, c, .invalid_info),
        };
        // ICMP has no ports.
        if ((c.port == 0 and kind != .icmp) or host.len == 0 or host.len > 255) return s.refuse(id, c, .invalid_info);
        if (s.streams.contains(id)) {
            // A duplicate id belongs to a stream that is still open: leave it alone.
            return log.debug("conn {d}: duplicate stream {d}", .{ s.id, id });
        }
        if (s.live - s.inbound >= s.config().max_streams) return s.refuse(id, c, .throttled);
        const t = now(s.loop.io);
        if (hop_limit != 0 and !s.probes.take(t)) return s.refuse(id, c, .throttled);

        const st = gpa.create(Stream) catch return s.refuse(id, c, .throttled);
        st.* = .{
            .session = s,
            .id = id,
            .kind = kind,
            .port = c.port,
            .host_buffer = undefined,
            .host_len = @intCast(host.len),
            .window = .init(s.config().window),
            .credited = kind == .tcp and s.credit_window > 0,
            .allowance = if (kind == .tcp) s.credit_window else 0,
            .started = t,
            .deadline = t + nanoseconds(s.config().connect_timeout),
            .last_active = t,
            .ttl = hop_limit,
        };
        @memcpy(st.host_buffer[0..host.len], host);
        s.streams.put(gpa, id, st) catch {
            gpa.destroy(st);
            return s.refuse(id, c, .throttled);
        };
        s.live += 1;
        s.all.append(&st.node);
        s.opened += 1;
        st.start();
    }

    /// A LISTEN: the server listens on the published addresses with that port for this client, if
    /// no other has it, and says so or why not.
    fn listen(s: *Session, port: u16) void {
        if (!s.publish) return;
        const ports = s.loop.ports;
        var published = false;
        for (ports) |*p| if (p.address.getPort() == port) {
            published = true;
            const other = p.session orelse continue;
            if (other == s) continue;
            log.info("conn {d}: can't have port {d}: conn {d} has it", .{ s.id, port, other.id });
            return s.sendPacket(.{ .stream_id = 0, .payload = .{ .listening = .{ .port = port, .reason = .port_taken } } }) catch {};
        };
        if (!published) {
            log.info("conn {d}: can't have port {d}: not published", .{ s.id, port });
            return s.sendPacket(.{ .stream_id = 0, .payload = .{ .listening = .{ .port = port, .reason = .blocked } } }) catch {};
        }
        var buffer: [128]u8 = undefined;
        var text: Io.Writer = .fixed(&buffer);
        for (ports) |*p| if (p.address.getPort() == port) {
            if (p.session == null) p.open(s) catch |err| {
                log.warn("conn {d}: can't listen on {f}: {t}", .{ s.id, p.address, err });
                for (ports) |*q| if (q.session == s and q.address.getPort() == port) q.close();
                return s.sendPacket(.{ .stream_id = 0, .payload = .{ .listening = .{ .port = port, .reason = .listen_failed } } }) catch {};
            };
            // (As many as fit: it's for people.)
            text.print("{s}{f}", .{ if (text.end == 0) "" else ", ", p.address }) catch {};
        };
        log.info("conn {d} {f}: listening on {s} for it", .{ s.id, s.peer, text.buffered() });
        s.sendPacket(.{ .stream_id = 0, .payload = .{ .listening = .{ .port = port, .reason = wisp.Listening.listens, .text = text.buffered() } } }) catch {};
    }

    /// A connection from `peer` came in on the published `port`: a stream for the client, or an RST
    /// if it has too many.
    fn cameIn(s: *Session, port: u16, fd: Fd, peer: net.IpAddress) void {
        const gpa = s.loop.gpa;
        if (s.inbound >= s.config().max_inbound) {
            log.info("conn {d}: reset {f} on port {d}: {d} connections are open", .{ s.id, peer, port, s.inbound });
            return closeReset(fd);
        }
        var id = s.next_inbound;
        while (s.streams.contains(id)) id = nextInbound(id);
        s.next_inbound = nextInbound(id);
        const t = now(s.loop.io);
        const st = gpa.create(Stream) catch return closeReset(fd);
        st.* = .{
            .session = s,
            .id = id,
            .kind = .tcp,
            .inbound = true,
            .port = peer.getPort(),
            .host_buffer = undefined,
            .host_len = 0,
            .window = .init(inbound_packets),
            .credited = true,
            .allowance = wisp.inbound_window,
            .started = t,
            .deadline = t,
            .last_active = t,
            .fd = fd,
            .resolved = peer,
            .phase = .connected,
        };
        var from_buffer: [80]u8 = undefined;
        const from = std.fmt.bufPrint(&from_buffer, "{f}", .{peer}) catch "";
        const host = from[0 .. std.mem.findScalarLast(u8, from, ':') orelse 0];
        @memcpy(st.host_buffer[0..host.len], host);
        st.host_len = @intCast(host.len);
        s.streams.put(gpa, id, st) catch {
            gpa.destroy(st);
            return closeReset(fd);
        };
        s.loop.watch(fd, @intFromPtr(&st.src)) catch {
            _ = s.streams.remove(id);
            gpa.destroy(st);
            return closeReset(fd);
        };
        s.live += 1;
        s.inbound += 1;
        s.opened += 1;
        s.all.append(&st.node);
        const options = [_]struct { i32, u32, c_int }{
            .{ linux.IPPROTO.TCP, linux.TCP.NODELAY, 1 },
            .{ linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1 },
            .{ linux.IPPROTO.TCP, linux.TCP.KEEPIDLE, 60 },
            .{ linux.IPPROTO.TCP, linux.TCP.KEEPINTVL, 15 },
            .{ linux.IPPROTO.TCP, linux.TCP.KEEPCNT, 4 },
        };
        for (options) |o| _ = linux.setsockopt(fd, o[0], o[1], std.mem.asBytes(&o[2]), @sizeOf(c_int));
        log.info("conn {d} stream {d}: open tcp from {s} on port {d}", .{ s.id, id, from, port });
        s.sendPacket(.{ .stream_id = id, .payload = .{ .accept = .{ .port = port, .window = inbound_packets, .from = from } } }) catch st.end(.network_error);
    }

    fn nextInbound(id: u32) u32 {
        return if (id == wisp.max_accept_id) wisp.inbound_bit else id + 1;
    }

    /// The client took `n` more bytes of the TCP stream (downlink flow control): it may send them.
    fn credit(s: *Session, id: u32, n: u32) void {
        const st = s.streams.get(id) orelse return;
        if (!st.credited) return;
        st.allowance +|= n;
        if (st.credit_blocked and st.allowance > 0) {
            st.credit_blocked = false;
            s.loop.enqueue(&st.src);
        }
    }

    /// Answers a CONNECT that never became a stream.
    fn refuse(s: *Session, id: u32, c: wisp.Connect, reason: wisp.CloseReason) void {
        log.info("conn {d} stream {d}: refused {s} {s}:{d}: {s}", .{
            s.id, id, streamTypeName(c.stream_type), printable(c.hostname), c.port, reasonName(reason),
        });
        s.sendPacket(.{ .stream_id = id, .payload = .{ .close = reason } }) catch {};
    }

    fn data(s: *Session, id: u32, payload: []const u8) bool {
        const st = s.streams.get(id) orelse return true;
        // The connection-wide budget: wait for the uplinks rather than buffer more. (Peers from
        // outside that take nothing mustn't hold up the client's own streams.)
        if (!st.inbound and s.buffered > 0 and s.buffered + payload.len > s.config().session_buffer) return false;
        // Nothing may follow a SHUTDOWN.
        if (st.state != .open or st.shutdown) return true;
        switch (st.kind) {
            .tcp => st.window.receive() catch {
                // The client ignores CONTINUE: the stream ends (0x49).
                st.overrun = true;
                s.loop.enqueue(&st.src);
                return true;
            },
            // UDP has no flow control: drop datagrams that don't fit.
            else => if (st.count == st.window.limit() or payload.len > max_datagram) return true,
        }
        if (st.inbound and st.waiting + payload.len > inbound_buffer) {
            st.overrun = true;
            s.loop.enqueue(&st.src);
            return true;
        }
        var rest = payload;
        var reserved = false;
        if (st.phase == .connected and st.count == 0 and !st.overrun and s.up_resume == null) {
            // Nothing queued before it: straight to the destination if it takes it.
            const t = now(s.loop.io);
            const wait = s.up_limit.reserve(t, payload.len);
            reserved = true;
            if (wait > 0) {
                s.pauseUp(t + wait);
            } else {
                const n = st.sendNow(payload) orelse return true;
                if (n == payload.len) {
                    st.packetSent(payload.len);
                    return true;
                }
                rest = payload[n..];
            }
        }
        const copy = s.loop.gpa.dupe(u8, rest) catch {
            st.overrun = true;
            s.loop.enqueue(&st.src);
            return true;
        };
        st.push(copy) catch {
            s.loop.gpa.free(copy);
            st.overrun = true;
            s.loop.enqueue(&st.src);
            return true;
        };
        st.reserved = reserved;
        st.up += payload.len - rest.len;
        st.waiting += copy.len;
        if (!st.inbound) s.buffered += copy.len;
        if (st.phase == .connected) s.loop.enqueue(&st.src);
        return true;
    }

    /// `n` bytes buffered for the stream went to its destination (or were dropped).
    fn release(s: *Session, st: *Stream, n: usize) void {
        st.waiting -= n;
        if (st.inbound) return;
        s.buffered -= n;
        if (s.budget_blocked) {
            s.budget_blocked = false;
            s.loop.enqueue(&s.src);
        }
    }

    /// The client closed a stream: what is buffered still goes out, then the socket closes.
    /// No CLOSE goes back.
    fn clientClose(s: *Session, id: u32, reason: wisp.CloseReason) void {
        const st = (s.streams.fetchRemove(id) orelse return).value;
        if (st.state != .open) return;
        st.state = .client_closed;
        st.reason = reason;
        st.close_sent = true;
        // Not connected yet: nothing buffered can go anywhere.
        if (st.phase != .connected) return st.finish();
        // (The client's end refused the connection, or it broke: so does this one.)
        if (st.inbound and reason != .voluntary) return st.finish();
        st.last_active = now(s.loop.io);
        s.loop.enqueue(&st.src);
    }

    /// The client is done sending on a TCP stream (the half-close extension): once what is
    /// buffered went out, the socket's writing side is shut down (`Stream.uplink`).
    fn clientShutdown(s: *Session, id: u32) void {
        const st = s.streams.get(id) orelse return;
        if (!s.half_close and !st.inbound) return;
        if (st.kind != .tcp or st.state != .open or st.shutdown) return;
        st.shutdown = true;
        if (st.phase == .connected) s.loop.enqueue(&st.src);
    }

    /// The TTL / hop limit of a UDP or ICMP stream's next datagrams (the ICMP errors extension).
    fn hopLimit(s: *Session, id: u32, ttl: u8) void {
        if (!s.icmp_errors) return;
        const st = s.streams.get(id) orelse return;
        if (st.kind == .tcp or st.state != .open) return;
        st.ttl = ttl;
        if (st.fd != null) st.applyTtl();
    }

    /// Queues a packet on the connection (not for stream DATA/CLOSE: see `Stream.send`).
    fn sendPacket(s: *Session, packet: wisp.Packet) ws.Conn.WriteError!void {
        var buffer: [256]u8 = undefined;
        const bytes = packet.encode(&buffer) catch unreachable;
        try s.ws.writeMessage(.binary, &.{bytes});
        s.loop.markDirty(s);
    }

    fn flush(s: *Session) void {
        if (s.src.dead) return;
        while (s.src.writable) {
            const bytes = s.ws.pending();
            if (bytes.len == 0) break;
            const rc = linux.sendto(s.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => s.ws.sent(rc),
                .INTR => {},
                .AGAIN => s.src.writable = false,
                else => return s.end(false),
            }
        }
        const left = s.ws.pending().len;
        if (s.phase == .closing) {
            if (left == 0) s.destroy();
            return;
        }
        if (left > out_high) return;
        if (s.out_blocked) {
            s.out_blocked = false;
            s.wakeStreams(.down);
            for (s.loop.ports) |*p| if (p.session == s) s.loop.enqueue(&p.src);
        }
        if (s.read_blocked) {
            s.read_blocked = false;
            s.loop.enqueue(&s.src);
        }
    }

    /// Queues the streams that may have work in that direction.
    fn wakeStreams(s: *Session, direction: enum { up, down }) void {
        var it = s.all.first;
        while (it) |node| : (it = node.next) {
            const st: *Stream = @fieldParentPtr("node", node);
            if (st.phase != .connected) continue;
            const work = switch (direction) {
                .up => st.count > 0,
                .down => st.src.readable,
            };
            if (work) s.loop.enqueue(&st.src);
        }
    }

    /// The uplinks wait for the limiter until `t`.
    fn pauseUp(s: *Session, t: i64) void {
        if (s.up_resume == null and s.down_resume == null) s.loop.paused += 1;
        s.up_resume = t;
    }

    fn pauseDown(s: *Session, t: i64) void {
        if (s.up_resume == null and s.down_resume == null) s.loop.paused += 1;
        s.down_resume = t;
    }

    /// Ends the bandwidth waits that are over.
    fn resume_(s: *Session, t: i64) void {
        const was_paused = s.up_resume != null or s.down_resume != null;
        if (s.up_resume) |r| if (t >= r) {
            s.up_resume = null;
            s.wakeStreams(.up);
        };
        if (s.down_resume) |r| if (t >= r) {
            s.down_resume = null;
            if (s.down_held) |held| {
                s.down_held = null;
                held.stream.sendData(held.data);
                s.loop.gpa.free(held.data);
            }
            s.wakeStreams(.down);
        };
        if (was_paused and s.up_resume == null and s.down_resume == null) s.loop.paused -= 1;
    }

    fn tick(s: *Session, t: i64) void {
        switch (s.phase) {
            .http, .info => if (t > s.deadline) {
                log.debug("{f}: handshake timed out", .{s.peer});
                return s.end(false);
            },
            .closing => {
                if (t > s.deadline) s.destroy();
                return;
            },
            .open => {},
        }
        if (s.phase == .http) return;
        if (s.ws.idle(t) > nanoseconds(s.config().idle_timeout)) {
            log.info("{f}: no frames for {d}s, dropping", .{ s.peer, @divTrunc(nanoseconds(s.config().idle_timeout), std.time.ns_per_s) });
            return s.end(false);
        }
        if (t - s.last_ping >= nanoseconds(s.config().ping_interval)) {
            s.last_ping = t;
            if (s.ws.ping()) s.loop.markDirty(s);
        }
        var it = s.all.first;
        while (it) |node| {
            it = node.next;
            const st: *Stream = @fieldParentPtr("node", node);
            st.tick(t);
        }
        s.ws.shrink();
    }

    /// Ends the connection: every stream ends, and the socket closes once what is queued for the
    /// client went out (`flush`), or right away.
    fn end(s: *Session, flush_first: bool) void {
        if (s.src.dead) return;
        if (s.phase == .closing) {
            if (!flush_first) s.destroy();
            return;
        }
        const upgraded = s.phase == .info or s.phase == .open;
        s.teardown(upgraded);
        if (flush_first and s.ws.pending().len > 0) {
            s.phase = .closing;
            s.deadline = now(s.loop.io) + nanoseconds(s.config().handshake_timeout);
            s.loop.markDirty(s);
            return;
        }
        s.destroy();
    }

    /// Ends every stream (without CLOSE: the connection is going away) and logs the totals.
    fn teardown(s: *Session, log_totals: bool) void {
        const l = s.loop;
        for (l.ports) |*p| if (p.session == s) p.close();
        while (s.all.first) |node| {
            const st: *Stream = @fieldParentPtr("node", node);
            if (st.state == .open) st.reason = .network_error;
            st.close_sent = true;
            st.finish();
        }
        s.streams.deinit(l.gpa);
        s.streams = .empty;
        if (s.up_resume != null or s.down_resume != null) l.paused -= 1;
        s.up_resume = null;
        s.down_resume = null;
        s.budget_blocked = false;
        if (!log_totals) return;
        log.info("conn {d} {f}: close, {d} streams, up {d} B, down {d} B, {d}s", .{
            s.id,         s.peer,                                              s.opened, s.up_bytes,
            s.down_bytes, @divTrunc(now(l.io) - s.started, std.time.ns_per_s),
        });
    }

    fn destroy(s: *Session) void {
        const l = s.loop;
        if (s.src.dead) return;
        if (s.phase != .closing) s.teardown(false);
        s.src.dead = true;
        l.unqueue(&s.src);
        if (s.dirty) {
            l.dirty.remove(&s.flush_node);
            s.dirty = false;
        }
        l.sessions.remove(&s.node);
        _ = linux.close(s.fd);
        _ = l.server.connections.fetchSub(1, .monotonic);
        l.graveyard.append(&s.src.node);
    }
};

/// The largest UDP payload.
const max_datagram = 65507;

const Stream = struct {
    src: Source = .{ .kind = .stream },
    session: *Session,
    /// In `Session.all`.
    node: Node = .{},
    id: u32,
    kind: wisp.StreamType,
    /// A connection that came in on a published port: `host` and `port` are who connected.
    inbound: bool = false,
    port: u16,
    host_buffer: [255]u8,
    host_len: u8,
    started: i64,
    /// The connect timeout (resolving and connecting).
    deadline: i64,
    /// Awake ns of the last datagram either way (UDP idle timeout); of an inbound connection the
    /// client closed, of the last bytes the peer took.
    last_active: i64,
    up: u64 = 0,
    down: u64 = 0,
    phase: enum { resolving, connecting, connected } = .resolving,
    /// The destination's addresses, checked against the policy, tried in order.
    addresses: [16]net.IpAddress = undefined,
    address_count: u8 = 0,
    next_address: u8 = 0,
    /// Whether an `--allow` hostname rule matched (see `Policy.allowsAddress`).
    named: bool = false,
    /// Why the last address failed.
    failure: OpenError = error.Unreachable,
    resolved: ?net.IpAddress = null,
    /// The socket, from the first connect attempt on.
    fd: ?Fd = null,
    /// The name lookup in progress.
    job: ?*Job = null,
    window: wisp.ServerWindow,
    /// Packets from the client waiting for the destination, `count` of them from `head`. Grows
    /// as needed, up to `window.limit()` packets.
    ring: [][]u8 = &.{},
    head: usize = 0,
    count: usize = 0,
    /// Their bytes.
    waiting: usize = 0,
    /// Bytes of the head packet already sent.
    offset: usize = 0,
    /// The head packet's bandwidth was taken from the limiter.
    reserved: bool = false,
    state: enum {
        open,
        /// The client sent CLOSE: flush the buffer, then end.
        client_closed,
    } = .open,
    reason: wisp.CloseReason = .voluntary,
    /// Set once a CLOSE for the stream was sent or received: nothing more goes to the client.
    close_sent: bool = false,
    /// The client broke flow control, or memory ran out.
    overrun: bool = false,
    /// The destination closed its side (or failed).
    remote_done: bool = false,
    /// The client sent SHUTDOWN; `shut` once the socket's writing side is shut down.
    shutdown: bool = false,
    shut: bool = false,
    /// ICMP: the stream pings through a raw socket, with this echo identifier.
    raw: bool = false,
    ident: u16 = 0,
    /// UDP and ICMP: the TTL / hop limit of the datagrams (HOP_LIMIT); TCP: of the connection's
    /// packets (CONNECT_HOP_LIMIT). 0 for the default.
    ttl: u8 = 0,
    /// TCP with the downlink flow control extension, and inbound connections: the DATA bytes the client can still take
    /// (`allowance`); at 0 the destination isn't read (`credit_blocked`) until a CREDIT comes.
    credited: bool = false,
    allowance: u64 = 0,
    credit_blocked: bool = false,

    fn host(st: *const Stream) []const u8 {
        return st.host_buffer[0..st.host_len];
    }

    /// Appends a packet for the destination (there is room under the window's limit).
    fn push(st: *Stream, packet: []u8) error{OutOfMemory}!void {
        if (st.count == st.ring.len) {
            const gpa = st.session.loop.gpa;
            const bigger = try gpa.alloc([]u8, @min(@max(4, 2 * st.ring.len), st.window.limit()));
            for (0..st.count) |i| bigger[i] = st.ring[(st.head + i) % st.ring.len];
            gpa.free(st.ring);
            st.ring = bigger;
            st.head = 0;
        }
        st.ring[(st.head + st.count) % st.ring.len] = packet;
        st.count += 1;
    }

    fn process(st: *Stream) void {
        switch (st.phase) {
            .resolving => {},
            .connecting => st.checkConnect(),
            .connected => {
                st.uplink();
                if (!st.src.dead) st.downlink();
            },
        }
    }

    fn tick(st: *Stream, t: i64) void {
        switch (st.phase) {
            .resolving, .connecting => if (t > st.deadline) st.openFailed(error.Timeout),
            .connected => if (st.kind != .tcp and st.state == .open and
                t - st.last_active > nanoseconds(st.session.config().udp_idle_timeout)) st.end(.data_timeout),
        }
        if (!st.inbound or st.src.dead) return;
        // From outside comes also what only holds a place: nothing said since it connected, or
        // nothing taken of what is left once the client is done.
        const quiet = nanoseconds(st.session.config().inbound_silent_timeout);
        switch (st.state) {
            .open => if (st.up == 0 and st.down == 0 and st.count == 0 and t - st.started > quiet) st.end(.data_timeout),
            .client_closed => if (t - st.last_active > quiet) {
                st.reason = .data_timeout;
                st.finish();
            },
        }
    }

    /// Ends the stream for `reason` (unless the client closed it) and sends CLOSE with the
    /// reason it ended for (once, and not if the client closed the stream itself).
    fn end(st: *Stream, reason: wisp.CloseReason) void {
        if (st.src.dead) return;
        if (st.state == .open) st.reason = reason;
        st.send(.close, &[_]u8{@intFromEnum(st.reason)}) catch {};
        st.finish();
    }

    /// Removes the stream, closes its socket and logs its totals. Freed at the end of the
    /// loop's iteration.
    fn finish(st: *Stream) void {
        const s = st.session;
        const l = s.loop;
        if (st.src.dead) return;
        st.src.dead = true;
        l.unqueue(&st.src);
        if (s.streams.get(st.id)) |current| {
            if (current == st) _ = s.streams.remove(st.id);
        }
        var dropped: usize = 0;
        while (st.count > 0) : (st.count -= 1) {
            const packet = st.ring[st.head];
            st.head = (st.head + 1) % st.ring.len;
            dropped += packet.len;
            l.gpa.free(packet);
        }
        s.release(st, dropped);
        if (s.down_held) |held| if (held.stream == st) {
            l.gpa.free(held.data);
            s.down_held = null;
        };
        s.live -= 1;
        if (st.inbound) s.inbound -= 1;
        if (st.job) |job| l.resolver.cancel(l.gpa, job);
        st.job = null;
        // (A peer that didn't get everything must not take the end for a clean one.)
        if (st.fd) |fd| if (st.inbound and (st.reason != .voluntary or dropped > 0)) closeReset(fd) else {
            _ = linux.close(fd);
        };
        st.fd = null;
        if (st.phase == .connected) {
            const t = now(l.io);
            log.info("conn {d} stream {d}: close {s} {s}:{d}: {s}, up {d} B, down {d} B, {d} ms", .{
                s.id,                  st.id, streamTypeName(st.kind), st.host(),                                     st.port,
                reasonName(st.reason), st.up, st.down,                 @divTrunc(t - st.started, std.time.ns_per_ms),
            });
        }
        s.up_bytes += st.up;
        s.down_bytes += st.down;
        s.all.remove(&st.node);
        l.graveyard.append(&st.src.node);
    }

    const SendError = error{
        /// CLOSE went out (or came in) already.
        StreamClosed,
        /// The WebSocket is gone.
        SessionGone,
    };

    /// Queues a packet for this stream; nothing follows a CLOSE.
    fn send(st: *Stream, packet_type: wisp.PacketType, payload: []const u8) SendError!void {
        const s = st.session;
        if (st.close_sent) return error.StreamClosed;
        if (packet_type == .close) st.close_sent = true;
        const header = wisp.header(packet_type, st.id);
        s.ws.writeMessage(.binary, &.{ &header, payload }) catch return error.SessionGone;
        s.loop.markDirty(s);
    }

    fn sendContinue(st: *Stream, window: u32) void {
        st.send(.@"continue", &std.mem.toBytes(std.mem.nativeToLittle(u32, window))) catch {};
    }

    /// Destination → client.
    fn sendData(st: *Stream, bytes: []const u8) void {
        st.send(.data, bytes) catch |err| switch (err) {
            error.StreamClosed => return,
            error.SessionGone => return st.end(.network_error),
        };
        st.down += bytes.len;
        if (st.kind != .tcp) st.last_active = now(st.session.loop.io);
    }

    /// Client → destination, from the buffer, until the socket would block.
    fn uplink(st: *Stream) void {
        const s = st.session;
        const l = s.loop;
        var sent: usize = 0;
        while (true) {
            // The CLOSE carries the reason.
            if (st.overrun) return st.end(.throttled);
            if (st.count == 0) {
                if (st.state == .client_closed) return st.end(.voluntary);
                if (st.shutdown and !st.shut) {
                    st.shut = true;
                    _ = linux.shutdown(st.fd.?, linux.SHUT.WR);
                    log.debug("conn {d} stream {d}: half-closed", .{ s.id, st.id });
                    // The destination was done already (downlink half-close): both are.
                    if (st.remote_done) return st.end(.voluntary);
                }
                return;
            }
            if (sent == max_packets_per_turn) return l.enqueue(&st.src);
            if (s.up_resume != null) return;
            const packet = st.ring[st.head];
            if (!st.reserved) {
                st.reserved = true;
                const t = now(l.io);
                const wait = s.up_limit.reserve(t, packet.len);
                if (wait > 0) return s.pauseUp(t + wait);
            }
            if (!st.src.writable) return;
            const n = st.sendNow(packet[st.offset..]) orelse return;
            st.offset += n;
            if (st.inbound and n > 0) st.last_active = now(l.io);
            if (st.offset < packet.len) {
                if (st.src.writable) continue;
                return;
            }
            // The packet is out.
            st.head = (st.head + 1) % st.ring.len;
            st.count -= 1;
            st.offset = 0;
            st.reserved = false;
            sent += 1;
            const len = packet.len;
            l.gpa.free(packet);
            s.release(st, len);
            st.packetSent(len);
            if (st.src.dead) return;
        }
    }

    /// Sends `bytes` (a whole datagram for UDP) if the socket takes them without blocking, and
    /// returns how many went; null if the stream ended.
    fn sendNow(st: *Stream, bytes: []const u8) ?usize {
        const s = st.session;
        const fd = st.fd.?;
        if (!st.src.writable) return 0;
        var retried = false;
        while (true) {
            switch (st.kind) {
                .tcp => {
                    if (bytes.len == 0) return 0;
                    const rc = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
                    switch (linux.errno(rc)) {
                        .SUCCESS => return rc,
                        .INTR => continue,
                        .AGAIN => {
                            st.src.writable = false;
                            return 0;
                        },
                        else => {
                            st.end(.network_error);
                            return null;
                        },
                    }
                },
                .icmp => {
                    const message = st.echoRequest(bytes) orelse return bytes.len;
                    const rc = linux.sendto(fd, message.ptr, message.len, 0, null, 0);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        .AGAIN => {
                            st.src.writable = false;
                            return 0;
                        },
                        // No route, ICMP errors: pings get lost too (or, with the ICMP errors
                        // extension, the client hears of it).
                        else => |e| {
                            if (st.sendFailed(e, bytes, &retried)) continue;
                            if (st.src.dead) return null;
                        },
                    }
                    st.last_active = now(s.loop.io);
                    return bytes.len;
                },
                else => {
                    var storage: Io.Threaded.PosixAddress = undefined;
                    const len = Io.Threaded.addressToPosix(&st.resolved.?, &storage);
                    const rc = linux.sendto(fd, bytes.ptr, bytes.len, 0, &storage.any, len);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        .AGAIN => {
                            st.src.writable = false;
                            return 0;
                        },
                        // ICMP errors, oversized datagrams: UDP is lossy anyway (with the ICMP
                        // errors extension the client hears of them).
                        else => |e| {
                            if (st.sendFailed(e, bytes, &retried)) continue;
                            if (st.src.dead) return null;
                        },
                    }
                    st.last_active = now(s.loop.io);
                    return bytes.len;
                },
            }
        }
    }

    /// The client's echo request in `bytes`, ready for the stream's socket; null if it isn't one
    /// (dropped). A ping socket sets the identifier and checksum itself; for a raw one they are
    /// set here (the kernel does the ICMPv6 checksum).
    fn echoRequest(st: *Stream, bytes: []const u8) ?[]const u8 {
        const v4 = st.resolved.? == .ip4;
        const request: u8 = if (v4) 8 else 128;
        if (bytes.len < 8 or bytes.len > max_datagram or bytes[0] != request or bytes[1] != 0) return null;
        if (!st.raw) return bytes;
        const m = st.session.loop.scratch[0..bytes.len];
        @memcpy(m, bytes);
        std.mem.writeInt(u16, m[4..6], st.ident, .big);
        m[2] = 0;
        m[3] = 0;
        if (v4) std.mem.writeInt(u16, m[2..4], internetChecksum(m), .big);
        return m;
    }

    /// A datagram (`bytes`, from the client) couldn't be sent: `errno`. Without the ICMP errors
    /// extension it is lost, as UDP datagrams and pings are. With it, the socket's error queue is
    /// passed on first: the failure may have been an earlier datagram's ICMP error, which the
    /// send reported (true: send it again, once). Otherwise a missing route or a local refusal
    /// is reported as an ICMP error from no one in particular.
    fn sendFailed(st: *Stream, errno: linux.E, bytes: []const u8, retried: *bool) bool {
        const s = st.session;
        log.debug("conn {d} stream {d}: send: {t}", .{ s.id, st.id, errno });
        if (!s.icmp_errors) return false;
        if (st.readErrors() > 0 and !retried.*) {
            retried.* = true;
            return true;
        }
        if (st.src.dead) return false;
        const v4 = st.resolved.? == .ip4;
        const kind: struct { u8, u8 } = switch (errno) {
            .NETUNREACH => if (v4) .{ 3, 0 } else .{ 1, 0 },
            .HOSTUNREACH => if (v4) .{ 3, 1 } else .{ 1, 3 },
            .ACCES, .PERM => if (v4) .{ 3, 13 } else .{ 1, 1 },
            else => return false,
        };
        st.sendIcmpError(.{ .icmp_type = kind[0], .code = kind[1], .from = "", .original = bytes[0..@min(bytes.len, wisp.IcmpError.max_original)] });
        return false;
    }

    /// Passes the ICMP errors queued for the stream's socket on to the client (the ICMP errors
    /// extension) and returns how many there were.
    fn readErrors(st: *Stream) usize {
        const fd = st.fd orelse return 0;
        var count: usize = 0;
        // Bounded: errors keep coming while it reads.
        for (0..64) |_| {
            var data: [wisp.IcmpError.max_original]u8 = undefined;
            var control: [256]u8 align(@alignOf(linux.cmsghdr)) = undefined;
            var iov = [_]std.posix.iovec{.{ .base = &data, .len = data.len }};
            var msg: linux.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = 1,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = linux.recvmsg(fd, &msg, linux.MSG.ERRQUEUE | linux.MSG.DONTWAIT);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return count,
            }
            count += 1;
            const original = data[0..@min(rc, data.len)];
            // The control messages: one IP_RECVERR / IPV6_RECVERR with the error and the address
            // of the host that sent it.
            const cmsg_header = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), @sizeOf(usize));
            var at: usize = 0;
            while (at + cmsg_header <= msg.controllen) {
                const h = std.mem.bytesToValue(linux.cmsghdr, control[at..][0..@sizeOf(linux.cmsghdr)]);
                if (h.len < cmsg_header or at + h.len > msg.controllen) break;
                const recverr = (h.level == linux.SOL.IP and h.type == linux.IP.RECVERR) or
                    (h.level == linux.SOL.IPV6 and h.type == linux.IPV6.RECVERR);
                if (recverr) st.queuedError(control[at + cmsg_header .. at + h.len], original);
                if (st.src.dead) return count;
                at += std.mem.alignForward(usize, h.len, @sizeOf(usize));
            }
        }
        return count;
    }

    /// One error from the queue: a `struct sock_extended_err`, then the offender's address.
    fn queuedError(st: *Stream, ee: []const u8, original: []const u8) void {
        if (ee.len < 16) return;
        const origin = ee[4];
        // Only ICMP and ICMPv6 errors (not the local ones, such as a datagram too big to send).
        if (origin != 2 and origin != 3) return;
        // A raw socket gets the errors for every raw socket's pings to the host: only its own.
        if (st.kind == .icmp and st.raw and (original.len < 6 or std.mem.readInt(u16, original[4..6], .big) != st.ident)) return;
        var from: []const u8 = "";
        const offender = ee[16..];
        if (offender.len >= 8 and std.mem.readInt(u16, offender[0..2], .native) == linux.AF.INET) {
            from = offender[4..8];
        } else if (offender.len >= 24 and std.mem.readInt(u16, offender[0..2], .native) == linux.AF.INET6) {
            from = offender[8..24];
        }
        st.sendIcmpError(.{
            .icmp_type = ee[5],
            .code = ee[6],
            .info = std.mem.readInt(u32, ee[8..12], .native),
            .from = from,
            // TCP: the server's own SYN, of no use to the client.
            .original = if (st.kind == .tcp) "" else original,
        });
    }

    fn sendIcmpError(st: *Stream, e: wisp.IcmpError) void {
        var buffer: [64]u8 = undefined;
        const bytes = (wisp.Packet{ .stream_id = st.id, .payload = .{ .icmp_error = e } }).encode(&buffer) catch unreachable;
        st.send(.icmp_error, bytes[wisp.header_len..]) catch |err| switch (err) {
            error.StreamClosed => return,
            error.SessionGone => return st.end(.network_error),
        };
        st.last_active = now(st.session.loop.io);
    }

    /// Sets the socket's TTL / hop limit (`ttl`; 0: the default again).
    fn applyTtl(st: *Stream) void {
        const fd = st.fd orelse return;
        const value: c_int = if (st.ttl == 0) -1 else st.ttl;
        const level: i32, const name: u32 = switch (st.resolved.?) {
            .ip4 => .{ linux.SOL.IP, linux.IP.TTL },
            .ip6 => .{ linux.SOL.IPV6, linux.IPV6.UNICAST_HOPS },
        };
        _ = linux.setsockopt(fd, level, name, std.mem.asBytes(&value), @sizeOf(c_int));
    }

    /// A new UDP or ICMP socket: with the ICMP errors extension, it queues the ICMP errors it gets
    /// (with the address of the host that sent them), and has the stream's TTL.
    fn setupDatagram(st: *Stream) void {
        if (!st.session.icmp_errors) return;
        st.setRecvErr(true);
        if (st.ttl != 0) st.applyTtl();
    }

    /// A new TCP socket, before its connect to `address` (the stream's `resolved`): with the TCP
    /// ICMP errors extension, it queues the ICMP errors the connect gets; a probe's SYN goes out
    /// with the stream's TTL, and once more at most (a traceroute waits a few seconds per probe).
    fn setupConnect(st: *Stream, fd: Fd, address: net.IpAddress) void {
        if (!st.session.tcp_icmp_errors) return;
        st.fd = fd;
        st.resolved = address;
        st.setRecvErr(true);
        if (st.ttl != 0) {
            st.applyTtl();
            const one: c_int = 1;
            _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.SYNCNT, std.mem.asBytes(&one), @sizeOf(c_int));
        }
        st.fd = null;
    }

    /// Turns the socket's `IP_RECVERR` / `IPV6_RECVERR` on or off (off empties its error queue).
    fn setRecvErr(st: *Stream, on: bool) void {
        const value: c_int = @intFromBool(on);
        const level: i32, const name: u32 = switch (st.resolved.?) {
            .ip4 => .{ linux.SOL.IP, linux.IP.RECVERR },
            .ip6 => .{ linux.SOL.IPV6, linux.IPV6.RECVERR },
        };
        _ = linux.setsockopt(st.fd.?, level, name, std.mem.asBytes(&value), @sizeOf(c_int));
    }

    /// A packet of `len` bytes went to the destination: count it and open a new window if due.
    fn packetSent(st: *Stream, len: usize) void {
        st.up += len;
        if (st.kind == .tcp) {
            const grant = if (st.state == .open) st.window.drain() else null;
            if (grant) |g| st.sendContinue(g);
        }
    }

    /// Destination → client, until the socket would block, the client's queue is full or the
    /// downlink limiter says to wait.
    fn downlink(st: *Stream) void {
        const s = st.session;
        const l = s.loop;
        const fd = st.fd.?;
        if (st.remote_done and st.src.readable and !st.close_sent and st.state == .open) {
            // Downlink half-closed: the socket stays for the uplink. Only a failure (the
            // destination resets the connection) is news now.
            st.src.readable = false;
            var err: i32 = 0;
            var len: linux.socklen_t = @sizeOf(i32);
            _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&err), &len);
            if (err != 0) return st.end(.network_error);
        }
        if (st.close_sent or st.remote_done or st.state != .open) return;
        var chunks: usize = 0;
        while (st.src.readable) {
            if (chunks == max_chunks_per_turn) return l.enqueue(&st.src);
            if (s.down_resume != null) return;
            if (s.ws.pending().len >= out_high) {
                s.out_blocked = true;
                return;
            }
            if (st.credited and st.allowance == 0) {
                st.credit_blocked = true;
                return;
            }
            chunks += 1;
            // The WebSocket is gone (a close frame went out): the stream can't go on.
            if (s.ws.close_sent) return st.end(.network_error);
            // Straight into the queue to the client, after the frame and packet headers.
            const max: usize = if (st.kind != .tcp) max_datagram + 1 else if (st.credited) @intCast(@min(down_chunk, st.allowance)) else down_chunk;
            const room = s.ws.beginFrame(wisp.header_len + max) catch return st.end(.network_error);
            const into = room[wisp.header_len..][0..max];
            const n = switch (st.kind) {
                .tcp => tcp: {
                    const rc = linux.recvfrom(fd, into.ptr, into.len, 0, null, null);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        .AGAIN => {
                            st.src.readable = false;
                            return;
                        },
                        else => return st.remoteDone(.network_error),
                    }
                    if (rc == 0) return st.remoteDone(.voluntary);
                    if (st.credited) st.allowance -= rc;
                    break :tcp rc;
                },
                .icmp => icmp: {
                    const rc = linux.recvfrom(fd, into.ptr, into.len, 0, null, null);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        .AGAIN => {
                            st.src.readable = false;
                            return;
                        },
                        // An ICMP error queued for the socket: nothing for the client, unless it
                        // has the ICMP errors extension.
                        else => {
                            if (st.session.icmp_errors) _ = st.readErrors();
                            if (st.src.dead) return;
                            continue;
                        },
                    }
                    break :icmp st.echoReply(into[0..rc]) orelse continue;
                },
                else => udp: {
                    var from: Io.Threaded.PosixAddress = undefined;
                    var from_len: linux.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
                    const rc = linux.recvfrom(fd, into.ptr, into.len, 0, &from.any, &from_len);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        .AGAIN => {
                            st.src.readable = false;
                            return;
                        },
                        else => {
                            // An ICMP error (only reported with the ICMP errors extension).
                            if (!st.session.icmp_errors) return st.end(.network_error);
                            _ = st.readErrors();
                            if (st.src.dead) return;
                            continue;
                        },
                    }
                    // Only the destination may answer (no full-cone NAT).
                    if (!sameEndpoint(Io.Threaded.addressFromPosix(&from), st.resolved.?)) continue;
                    break :udp rc;
                },
            };
            const t = now(l.io);
            const wait = s.down_limit.reserve(t, n);
            if (wait > 0) {
                const copy = l.gpa.dupe(u8, into[0..n]) catch return st.end(.network_error);
                s.down_held = .{ .stream = st, .data = copy };
                return s.pauseDown(t + wait);
            }
            room[0..wisp.header_len].* = wisp.header(.data, st.id);
            s.ws.endFrame(wisp.header_len + n);
            l.markDirty(s);
            st.down += n;
            if (st.kind != .tcp) st.last_active = t;
        }
    }

    /// What the stream's ICMP socket received, moved to the front of `bytes` as the echo reply
    /// for the client; its length, or null if it isn't one (a raw socket gets every ICMP message
    /// from the destination, after the IPv4 header).
    fn echoReply(st: *const Stream, bytes: []u8) ?usize {
        const v4 = st.resolved.? == .ip4;
        var m = bytes;
        if (st.raw and v4) {
            if (m.len < 20) return null;
            const ihl = @as(usize, m[0] & 0x0f) * 4;
            if (ihl < 20 or ihl > m.len) return null;
            m = m[ihl..];
        }
        const reply: u8 = if (v4) 0 else 129;
        if (m.len < 8 or m[0] != reply or m[1] != 0) return null;
        if (st.raw and std.mem.readInt(u16, m[4..6], .big) != st.ident) return null;
        std.mem.copyForwards(u8, bytes[0..m.len], m);
        return m.len;
    }

    /// The destination closed or failed: end the stream, unless the client closed it and the
    /// uplink is still flushing. With the downlink half-close, the destination's clean end (its
    /// FIN) goes to the client as a SHUTDOWN instead, and the stream stays for the client's data
    /// until it is done too.
    fn remoteDone(st: *Stream, reason: wisp.CloseReason) void {
        st.remote_done = true;
        if (st.state == .client_closed) return;
        if (reason != .voluntary or st.kind != .tcp or !(st.session.downlink_half_close or st.inbound) or st.shut) return st.end(reason);
        st.send(.shutdown, "") catch |err| switch (err) {
            error.StreamClosed => return,
            error.SessionGone => return st.end(.network_error),
        };
        // Until something happens on the socket again (see `downlink`).
        st.src.readable = false;
        log.debug("conn {d} stream {d}: the destination half-closed", .{ st.session.id, st.id });
    }

    const OpenError = error{ Invalid, Blocked, Unreachable, Timeout, Refused, Network, Throttled } || Io.Cancelable;

    fn openFailed(st: *Stream, err: OpenError) void {
        const reason = openReason(err);
        log.info("conn {d} stream {d}: refused {s} {s}:{d}: {s}", .{ st.session.id, st.id, streamTypeName(st.kind), st.host(), st.port, reasonName(reason) });
        st.end(reason);
    }

    /// Checks the destination against the policy, then resolves it (on the DNS pool) or
    /// connects right away.
    fn start(st: *Stream) void {
        const policy = &st.session.config().policy;
        if (st.kind != .icmp and !policy.allowsPort(st.port)) return st.openFailed(error.Blocked);
        if (parseLiteral(st.host(), st.port)) |address| {
            st.addresses[0] = address;
            st.address_count = 1;
            return st.checkAddresses();
        }
        _ = net.HostName.init(st.host()) catch return st.openFailed(error.Invalid);
        if (!policy.allowsHost(st.host())) return st.openFailed(error.Blocked);
        st.named = policy.hostAllowed(st.host());
        const l = st.session.loop;
        st.job = l.resolver.submit(l.gpa, st) catch return st.openFailed(error.Throttled);
    }

    /// The name lookup is over.
    fn resolvedTo(st: *Stream, job: *const Job) void {
        const n = job.result catch |err| return st.openFailed(err);
        @memcpy(st.addresses[0..n], job.addresses[0..n]);
        st.address_count = @intCast(n);
        st.checkAddresses();
    }

    fn checkAddresses(st: *Stream) void {
        const s = st.session;
        const policy = &s.config().policy;
        const addresses = st.addresses[0..st.address_count];
        // Every address must pass: one name may not lead into the private network.
        for (addresses) |address| {
            if (!policy.allowsAddress(address, st.named)) {
                log.info("conn {d} stream {d}: {s} resolves to {f}, blocked", .{ s.id, st.id, st.host(), address });
                return st.openFailed(error.Blocked);
            }
        }
        // IPv4 first: hosts without IPv6 connectivity are common, and failing over costs time.
        std.mem.sort(net.IpAddress, addresses, {}, struct {
            fn lessThan(_: void, a: net.IpAddress, b: net.IpAddress) bool {
                return a == .ip4 and b == .ip6;
            }
        }.lessThan);
        st.tryNext();
    }

    /// Connects (TCP) or binds a socket (UDP) for the next address; the stream is refused when
    /// none is left.
    fn tryNext(st: *Stream) void {
        const l = st.session.loop;
        while (st.next_address < st.address_count) {
            const address = st.addresses[st.next_address];
            st.next_address += 1;
            st.resolved = address;
            const family: u32 = switch (address) {
                .ip4 => linux.AF.INET,
                .ip6 => linux.AF.INET6,
            };
            if (st.kind == .icmp) {
                if (st.openEcho(address)) return;
                continue;
            }
            const mode: u32 = if (st.kind == .tcp) linux.SOCK.STREAM else linux.SOCK.DGRAM;
            const rc = linux.socket(family, mode | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(rc) != .SUCCESS) {
                st.failure = if (linux.errno(rc) == .AFNOSUPPORT) error.Unreachable else error.Network;
                continue;
            }
            const fd: Fd = @intCast(rc);
            var storage: Io.Threaded.PosixAddress = undefined;
            switch (st.kind) {
                .tcp => {
                    st.setupConnect(fd, address);
                    const len = Io.Threaded.addressToPosix(&address, &storage);
                    const e = linux.errno(linux.connect(fd, &storage.any, len));
                    if (e != .SUCCESS and e != .INPROGRESS) {
                        _ = linux.close(fd);
                        st.failure = connectError(e);
                        continue;
                    }
                    l.watch(fd, @intFromPtr(&st.src)) catch {
                        _ = linux.close(fd);
                        st.failure = error.Network;
                        continue;
                    };
                    st.fd = fd;
                    st.src.readable = false;
                    st.src.writable = false;
                    st.phase = .connecting;
                    if (e == .SUCCESS) return st.connected();
                    return;
                },
                else => {
                    const local: net.IpAddress = switch (address) {
                        .ip4 => .{ .ip4 = .unspecified(0) },
                        .ip6 => .{ .ip6 = .unspecified(0) },
                    };
                    const len = Io.Threaded.addressToPosix(&local, &storage);
                    if (linux.errno(linux.bind(fd, &storage.any, len)) != .SUCCESS) {
                        _ = linux.close(fd);
                        st.failure = error.Network;
                        continue;
                    }
                    l.watch(fd, @intFromPtr(&st.src)) catch {
                        _ = linux.close(fd);
                        st.failure = error.Network;
                        continue;
                    };
                    st.fd = fd;
                    st.setupDatagram();
                    st.src.writable = true;
                    return st.connected();
                },
            }
        }
        st.openFailed(st.failure);
    }

    /// An ICMP socket connected to `address` (so it gets only what comes from there); false (and
    /// `failure`) if there is none for its family or it can't be set up.
    fn openEcho(st: *Stream, address: net.IpAddress) bool {
        const l = st.session.loop;
        const kind = l.config.icmp.of(address);
        if (kind == .none) {
            st.failure = error.Unreachable;
            return false;
        }
        const fd = switch (address) {
            .ip4 => openIcmp(linux.AF.INET, linux.IPPROTO.ICMP, kind),
            .ip6 => openIcmp(linux.AF.INET6, linux.IPPROTO.ICMPV6, kind),
        } catch {
            st.failure = error.Network;
            return false;
        };
        var storage: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(&address, &storage);
        const e = linux.errno(linux.connect(fd, &storage.any, len));
        if (e != .SUCCESS) {
            _ = linux.close(fd);
            st.failure = connectError(e);
            return false;
        }
        l.watch(fd, @intFromPtr(&st.src)) catch {
            _ = linux.close(fd);
            st.failure = error.Network;
            return false;
        };
        st.fd = fd;
        st.setupDatagram();
        st.raw = kind == .raw;
        if (st.raw) {
            st.ident = l.next_ident;
            l.next_ident +%= 1;
        }
        st.src.writable = true;
        st.connected();
        return true;
    }

    /// A non-blocking connect finished, one way or the other.
    fn checkConnect(st: *Stream) void {
        if (!st.src.writable and !st.src.readable) return;
        const fd = st.fd.?;
        var err: i32 = 0;
        var len: linux.socklen_t = @sizeOf(i32);
        _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&err), &len);
        if (err == 0) {
            // Not done yet (connecting sockets become writable when they are).
            if (!st.src.writable) return;
            return st.connected();
        }
        st.failure = connectError(@enumFromInt(err));
        // With the TCP ICMP errors extension: the ICMP error that ended the connect, if one did,
        // for the client (a probe's, or the last address's: others are tried first).
        const errors = if (st.session.tcp_icmp_errors and (st.ttl != 0 or st.next_address == st.address_count)) st.readErrors() else 0;
        if (st.src.dead) return;
        _ = linux.close(fd);
        st.fd = null;
        if (errors > 0) return st.openFailed(st.failure);
        st.tryNext();
    }

    fn connected(st: *Stream) void {
        const s = st.session;
        st.phase = .connected;
        if (st.kind == .tcp) {
            const one: c_int = 1;
            _ = linux.setsockopt(st.fd.?, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&one), @sizeOf(c_int));
            if (s.tcp_icmp_errors) st.setRecvErr(false);
        }
        log.info("conn {d} stream {d}: open {s} {s}:{d} via {f}", .{ s.id, st.id, streamTypeName(st.kind), st.host(), st.port, st.resolved.? });
        if (st.kind == .tcp and s.confirm) st.sendContinue(st.window.grant());
        s.loop.enqueue(&st.src);
    }
};

/// Closes a TCP socket with an RST.
fn closeReset(fd: Fd) void {
    const linger: linux.linger = .{ .onoff = 1, .linger = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.LINGER, std.mem.asBytes(&linger), @sizeOf(linux.linger));
    _ = linux.close(fd);
}

fn connectError(e: linux.E) Stream.OpenError {
    return switch (e) {
        .CONNREFUSED => error.Refused,
        .NETUNREACH, .HOSTUNREACH, .AFNOSUPPORT, .NETDOWN => error.Unreachable,
        .TIMEDOUT => error.Timeout,
        else => error.Network,
    };
}

/// A name lookup, from `Resolver.submit` until the loop collects it.
const Job = struct {
    node: Node = .{},
    /// Cleared when the stream ended meanwhile (only the loop touches this).
    stream: ?*Stream,
    /// Guarded by the resolver's mutex.
    state: enum { pending, running, done } = .pending,
    host_buffer: [255]u8,
    host_len: u8,
    port: u16,
    addresses: [16]net.IpAddress = undefined,
    result: Stream.OpenError!usize = 0,
};

/// Blocking name lookups on up to `max` threads, which exit after `dns_idle` without work.
const Resolver = struct {
    io: Io,
    /// The loop's eventfd, signaled when a job is done.
    wake: Fd,
    max: u32,
    mutex: Io.Mutex = .init,
    pending: std.DoublyLinkedList = .{},
    pending_count: u32 = 0,
    done: std.DoublyLinkedList = .{},
    /// Workers waiting for a job.
    idle: u32 = 0,
    stopping: bool = false,
    /// Workers alive; read without the lock when stopping.
    workers: std.atomic.Value(u32) = .init(0),
    /// Bumped (and woken) when there is a job or `stopping` is set.
    signal: std.atomic.Value(u32) = .init(0),

    fn submit(r: *Resolver, gpa: std.mem.Allocator, st: *Stream) error{ OutOfMemory, SystemResources }!*Job {
        const job = try gpa.create(Job);
        job.* = .{ .stream = st, .host_buffer = st.host_buffer, .host_len = st.host_len, .port = st.port };
        r.mutex.lockUncancelable(r.io);
        r.pending.append(&job.node);
        r.pending_count += 1;
        const spawn = r.pending_count > r.idle and r.workers.load(.monotonic) < r.max;
        if (spawn) _ = r.workers.fetchAdd(1, .monotonic);
        r.mutex.unlock(r.io);
        if (spawn) {
            if (std.Thread.spawn(.{ .stack_size = stack_size }, work, .{r})) |thread| {
                thread.detach();
            } else |_| {
                r.mutex.lockUncancelable(r.io);
                const stranded = r.workers.fetchSub(1, .monotonic) == 1;
                if (stranded) {
                    r.pending.remove(&job.node);
                    r.pending_count -= 1;
                }
                r.mutex.unlock(r.io);
                if (stranded) {
                    gpa.destroy(job);
                    return error.SystemResources;
                }
            }
        }
        _ = r.signal.fetchAdd(1, .release);
        r.io.futexWake(u32, &r.signal.raw, 1);
        return job;
    }

    /// The stream of `job` ended: the job is dropped (now, or when it comes back).
    fn cancel(r: *Resolver, gpa: std.mem.Allocator, job: *Job) void {
        r.mutex.lockUncancelable(r.io);
        const pending = job.state == .pending;
        if (pending) {
            r.pending.remove(&job.node);
            r.pending_count -= 1;
        }
        r.mutex.unlock(r.io);
        if (pending) gpa.destroy(job) else job.stream = null;
    }

    /// Hands the finished jobs to their streams (on the loop).
    fn collect(r: *Resolver, l: *Loop) void {
        r.mutex.lockUncancelable(r.io);
        var done = r.done;
        r.done = .{};
        r.mutex.unlock(r.io);
        while (done.popFirst()) |node| {
            const job: *Job = @fieldParentPtr("node", node);
            if (job.stream) |st| {
                st.job = null;
                st.resolvedTo(job);
            }
            l.gpa.destroy(job);
        }
    }

    fn work(r: *Resolver) void {
        const io = r.io;
        r.mutex.lockUncancelable(io);
        var idle_since: ?i64 = null;
        while (!r.stopping) {
            if (r.pending.popFirst()) |node| {
                r.pending_count -= 1;
                const job: *Job = @fieldParentPtr("node", node);
                job.state = .running;
                r.mutex.unlock(io);
                job.result = lookup(io, job.host_buffer[0..job.host_len], job.port, &job.addresses);
                r.mutex.lockUncancelable(io);
                job.state = .done;
                r.done.append(&job.node);
                signal(r.wake);
                idle_since = null;
                continue;
            }
            const t = now(io);
            const since = idle_since orelse t;
            idle_since = since;
            if (t - since >= dns_idle) break;
            const seq = r.signal.load(.acquire);
            r.idle += 1;
            r.mutex.unlock(io);
            io.futexWaitTimeout(u32, &r.signal.raw, seq, .{ .duration = .{
                .raw = .fromNanoseconds(dns_idle - (t - since)),
                .clock = .awake,
            } }) catch {};
            r.mutex.lockUncancelable(io);
            r.idle -= 1;
        }
        r.mutex.unlock(io);
        // The last touch of `r`: once it reads 0, `stop` may free it.
        _ = r.workers.fetchSub(1, .release);
    }

    /// Drops the jobs not started, waits for the running ones, and frees what is left.
    fn stop(r: *Resolver, gpa: std.mem.Allocator) void {
        r.mutex.lockUncancelable(r.io);
        r.stopping = true;
        r.pending_count = 0;
        var dropped = r.pending;
        r.pending = .{};
        r.mutex.unlock(r.io);
        while (dropped.popFirst()) |node| gpa.destroy(@as(*Job, @fieldParentPtr("node", node)));
        _ = r.signal.fetchAdd(1, .release);
        r.io.futexWake(u32, &r.signal.raw, std.math.maxInt(u32));
        // A lookup in progress takes up to the resolver's timeout.
        while (r.workers.load(.acquire) != 0) r.io.sleep(.fromMilliseconds(5), .awake) catch {};
        while (r.done.popFirst()) |node| gpa.destroy(@as(*Job, @fieldParentPtr("node", node)));
    }
};

/// Wakes an eventfd's reader.
fn signal(fd: Fd) void {
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), 8);
}

fn sysFd(rc: usize) error{ SystemResources, Unexpected }!Fd {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .MFILE, .NFILE, .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

/// An IP literal, `[v6]` included, with `port`.
fn parseLiteral(host: []const u8, port: u16) ?net.IpAddress {
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    return net.IpAddress.parse(bare, port) catch null;
}

/// Resolves `host` into `out` (deduplicated); `error.Unreachable` if nothing comes back.
fn lookup(io: Io, host: []const u8, port: u16, out: []net.IpAddress) Stream.OpenError!usize {
    const name = net.HostName.init(host) catch return error.Invalid;
    var results: [64]net.HostName.LookupResult = undefined;
    var queue: Io.Queue(net.HostName.LookupResult) = .init(&results);
    // With room for 16 results or more, the lookup doesn't block on the queue.
    name.lookup(io, &queue, .{ .port = port }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Unreachable,
    };
    var n: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| {
            if (n == out.len) continue;
            for (out[0..n]) |seen| {
                if (sameEndpoint(seen, address)) break;
            } else {
                out[n] = address;
                n += 1;
            }
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    if (n == 0) return error.Unreachable;
    return n;
}

fn sameEndpoint(a: net.IpAddress, b: net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| b == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes) and x.port == b.ip4.port,
        .ip6 => |x| b == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes) and x.port == b.ip6.port,
    };
}

fn openReason(err: Stream.OpenError) wisp.CloseReason {
    return switch (err) {
        error.Invalid => .invalid_info,
        error.Blocked => .blocked,
        error.Unreachable => .unreachable_host,
        error.Timeout => .connect_timeout,
        error.Refused => .connection_refused,
        error.Throttled => .throttled,
        error.Network, error.Canceled => .network_error,
    };
}

pub fn reasonName(reason: wisp.CloseReason) []const u8 {
    return switch (reason) {
        .unknown => "unknown (0x01)",
        .voluntary => "voluntary (0x02)",
        .network_error => "network error (0x03)",
        .incompatible_extensions => "incompatible extensions (0x04)",
        .invalid_info => "invalid (0x41)",
        .unreachable_host => "unreachable (0x42)",
        .connect_timeout => "connect timeout (0x43)",
        .connection_refused => "refused (0x44)",
        .data_timeout => "timed out (0x47)",
        .blocked => "blocked (0x48)",
        .throttled => "throttled (0x49)",
        .client_error => "client error (0x81)",
        .auth_invalid_password, .auth_invalid_signature, .auth_required => "auth (0xc*)",
        .port_taken => "port taken (0xe0)",
        .listen_failed => "can't listen (0xe1)",
        _ => "other",
    };
}

/// `host` for the log, unless it holds bytes that don't belong in one.
fn printable(host: []const u8) []const u8 {
    if (host.len > 255) return "<invalid hostname>";
    for (host) |c| if (c <= ' ' or c >= 0x7f) return "<invalid hostname>";
    return host;
}

fn streamTypeName(t: wisp.StreamType) []const u8 {
    return switch (t) {
        .tcp => "tcp",
        .udp => "udp",
        .icmp => "icmp",
        _ => "type?",
    };
}

/// The checksum of ICMP (RFC 1071) over `bytes`, whose checksum field is zero.
fn internetChecksum(bytes: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) sum += std.mem.readInt(u16, bytes[i..][0..2], .big);
    if (i < bytes.len) sum += @as(u32, bytes[i]) << 8;
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}

fn now(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).toNanoseconds());
}

fn nanoseconds(d: Io.Duration) i64 {
    return @intCast(d.toNanoseconds());
}

test {
    _ = @import("server_test.zig");
}

test Limiter {
    const s = std.time.ns_per_s;
    var l: Limiter = .init(1000, 0);
    // A second's worth goes at once, then the bucket is empty.
    try std.testing.expectEqual(0, l.reserve(0, 1000));
    try std.testing.expectEqual(s / 2, l.reserve(0, 500));
    // Refills at the rate, capped at one second's worth.
    try std.testing.expectEqual(0, l.reserve(10 * s, 1000));
    try std.testing.expectEqual(s, l.reserve(10 * s, 1000));
    var unlimited: Limiter = .init(0, 0);
    try std.testing.expectEqual(0, unlimited.reserve(0, 1 << 30));
}

test queryToken {
    try std.testing.expect(queryToken("token=abc"));
    try std.testing.expect(queryToken("a=1&token=abc&b=2"));
    try std.testing.expect(queryToken("TOKEN=abc"));
    try std.testing.expect(queryToken("token"));
    try std.testing.expect(queryToken("x=1&token="));
    try std.testing.expect(queryToken("%74oken=abc"));
    try std.testing.expect(!queryToken(""));
    try std.testing.expect(!queryToken("tokens=1&mytoken=2"));
    try std.testing.expect(!queryToken("a=token"));
}

test tokenEql {
    try std.testing.expect(tokenEql("s3cret", "s3cret"));
    try std.testing.expect(!tokenEql("s3cret", "s3cre"));
    try std.testing.expect(!tokenEql("s3cret", ""));
    try std.testing.expect(!tokenEql("s3cret", "S3cret"));
}
