//! `wasm-vm wisp`: the Wisp server that gives the browser VM its TCP/UDP network.
//!
//! Plain ws:// (TLS is the hosting platform's job). Clients present a token, and an egress
//! policy keeps the server from being an open proxy (see src/wisp/policy.zig).

const std = @import("std");
const Io = std.Io;
const wisp = @import("wisp");
const log = std.log.scoped(.wisp);

pub const usage =
    \\usage: wasm-vm wisp --token-file <file> [options]
    \\       wasm-vm wisp --token-env <name> [options]
    \\       wasm-vm wisp --insecure-no-token [options]
    \\  --token-file <f>    file holding the token clients must present (>= 16 characters of
    \\                      A-Z a-z 0-9 . _ ~ -; e.g. `openssl rand -hex 32 > token`)
    \\  --token-env <name>  environment variable holding the token (a platform's secret)
    \\  --insecure-no-token accept everyone: local development only
    \\  --addr <ip>         address to listen on (default: 127.0.0.1; 0.0.0.0 in containers)
    \\  --port <port>       port to listen on (default: 8081)
    \\  --path <path>       WebSocket endpoint (default: /)
    \\  --allow <rule>      allow a CIDR / IP (lifts the default private-range denial), a port
    \\                      (port:25, port:6660-6669) or a hostname (example.com, *.example.com;
    \\                      with --allow-only); repeatable
    \\  --deny <rule>       deny a CIDR / IP, port or hostname; wins over --allow; repeatable
    \\  --allow-only        allow only destinations the --allow rules match: an --allow CIDR
    \\                      or hostname, and with --allow port: rules one of those ports
    \\                      (port rules alone restrict the ports only: --allow port:443
    \\                      --allow-only is any public address on port 443)
    \\  --deny-local-nets   deny the networks this machine is on and its own addresses, public
    \\                      ones too (a LAN's IPv6, a VPS), and follow their changes; an
    \\                      --allow CIDR lifts it
    \\  --origin <origin>   allowed browser Origin (e.g. https://user.github.io); repeatable;
    \\                      default: any
    \\  --max-streams <n>   streams per connection (default: 128)
    \\  --max-conns <n>     connections at once (default: 256)
    \\  --publish <ip:port>  let a client have the connections that come in on this address and
    \\                      port, for its guest (e.g. 127.0.0.1:2222; [::1]:2222): the server
    \\                      listens there only while a client with the token asks for the port,
    \\                      for one at a time; repeatable. 0.0.0.0 is everyone who can reach
    \\                      this machine. Not with --insecure-no-token
    \\  --rate <bytes/s>    bandwidth per connection and direction, K/M/G = 1024^n
    \\                      (default: unlimited)
    \\  --no-udp            refuse UDP streams
    \\  --no-half-close     don't offer wasm-vm's TCP half-close extensions, either way (the
    \\                      guest's FIN then waits for the remote to go quiet instead, and
    \\                      the remote's ends the connection)
    \\  --no-downlink-half-close
    \\                      don't offer the downlink one only (the remote's FIN ends the
    \\                      connection, the guest can't send after it)
    \\  --no-icmp           don't offer wasm-vm's ICMP extensions: echo (ping beyond the
    \\                      gateway) and errors (also TCP's). Echo needs ping sockets (sysctl
    \\                      net.ipv4.ping_group_range including the server's group) or raw
    \\                      ones (CAP_NET_RAW); the log says what it found
    \\  --no-icmp-errors    don't offer the ICMP errors one only (ICMP errors from routers and
    \\                      destinations for UDP and pings, the TTL of the guest's datagrams:
    \\                      traceroute)
    \\  --no-tcp-icmp-errors
    \\                      don't offer wasm-vm's TCP ICMP errors extension (the TTL of the
    \\                      guest's TCP connects and the ICMP errors routers send for them:
    \\                      traceroute -T, tcptraceroute)
    \\  --probe-rate <n>    TTL-limited TCP connects (traceroute -T's probes) per second and
    \\                      connection, in bursts of up to 4 s' worth; 0: unlimited
    \\                      (default: 16)
    \\  --no-downlink-credit
    \\                      don't offer wasm-vm's downlink flow control extension (the client
    \\                      then gets the destinations' data as fast as they send it, and
    \\                      buffers what its guest can't take yet)
    \\Clients send the token as a `wisp-token.<t>` entry of Sec-WebSocket-Protocol (browsers:
    \\new WebSocket(url, ["wisp-v2", "wisp-token." + t])), or as `Authorization: Bearer <t>`;
    \\never in the URL: a request with `?token=` is refused (401).
    \\
;

pub const Options = struct {
    token_file: ?[]const u8 = null,
    token_env: ?[]const u8 = null,
    insecure_no_token: bool = false,
    addr: []const u8 = "127.0.0.1",
    port: u16 = 8081,
    path: []const u8 = "/",
    allow: []const wisp.policy.Rule = &.{},
    deny: []const wisp.policy.Rule = &.{},
    allow_only: bool = false,
    deny_local_nets: bool = false,
    origins: []const []const u8 = &.{},
    max_streams: u32 = 128,
    max_connections: u32 = 256,
    rate: u64 = 0,
    udp: bool = true,
    half_close: bool = true,
    downlink_half_close: bool = true,
    icmp: bool = true,
    icmp_errors: bool = true,
    tcp_icmp_errors: bool = true,
    probe_rate: u32 = 16,
    downlink_credit: bool = true,
    publish: []const Io.net.IpAddress = &.{},
};

pub fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8) error{ InvalidArgs, OutOfMemory }!Options {
    var options: Options = .{};
    var allow: std.ArrayList(wisp.policy.Rule) = .empty;
    var deny: std.ArrayList(wisp.policy.Rule) = .empty;
    var origins: std.ArrayList([]const u8) = .empty;
    var publish: std.ArrayList(Io.net.IpAddress) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (std.mem.eql(u8, flag, "--insecure-no-token")) {
            options.insecure_no_token = true;
            continue;
        } else if (std.mem.eql(u8, flag, "--allow-only")) {
            options.allow_only = true;
            continue;
        } else if (std.mem.eql(u8, flag, "--deny-local-nets")) {
            options.deny_local_nets = true;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-udp")) {
            options.udp = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-half-close")) {
            options.half_close = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-downlink-half-close")) {
            options.downlink_half_close = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-icmp")) {
            options.icmp = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-icmp-errors")) {
            options.icmp_errors = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-tcp-icmp-errors")) {
            options.tcp_icmp_errors = false;
            continue;
        } else if (std.mem.eql(u8, flag, "--no-downlink-credit")) {
            options.downlink_credit = false;
            continue;
        }
        i += 1;
        if (i == args.len) return error.InvalidArgs;
        const value = args[i];
        if (std.mem.eql(u8, flag, "--token-file")) {
            options.token_file = value;
        } else if (std.mem.eql(u8, flag, "--token-env")) {
            if (value.len == 0) return error.InvalidArgs;
            options.token_env = value;
        } else if (std.mem.eql(u8, flag, "--addr")) {
            options.addr = value;
        } else if (std.mem.eql(u8, flag, "--port")) {
            options.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--path")) {
            if (value.len == 0 or value[0] != '/') return error.InvalidArgs;
            options.path = value;
        } else if (std.mem.eql(u8, flag, "--allow")) {
            try allow.append(arena, wisp.policy.Rule.parse(value) catch return error.InvalidArgs);
        } else if (std.mem.eql(u8, flag, "--deny")) {
            try deny.append(arena, wisp.policy.Rule.parse(value) catch return error.InvalidArgs);
        } else if (std.mem.eql(u8, flag, "--origin")) {
            try origins.append(arena, value);
        } else if (std.mem.eql(u8, flag, "--max-streams")) {
            options.max_streams = std.fmt.parseInt(u32, value, 10) catch return error.InvalidArgs;
            if (options.max_streams == 0) return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--max-conns")) {
            options.max_connections = std.fmt.parseInt(u32, value, 10) catch return error.InvalidArgs;
            if (options.max_connections == 0) return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--probe-rate")) {
            options.probe_rate = std.fmt.parseInt(u32, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--publish")) {
            const address = Io.net.IpAddress.parseLiteral(value) catch return error.InvalidArgs;
            if (address.getPort() == 0) return error.InvalidArgs;
            for (publish.items) |other| if (address.eql(&other)) return error.InvalidArgs;
            try publish.append(arena, address);
        } else if (std.mem.eql(u8, flag, "--rate")) {
            options.rate = parseRate(value) catch return error.InvalidArgs;
        } else return error.InvalidArgs;
    }
    // Exactly one of the three: no accidental open servers, no ambiguity.
    const sources = @as(u8, @intFromBool(options.token_file != null)) + @intFromBool(options.token_env != null) +
        @intFromBool(options.insecure_no_token);
    if (sources != 1) return error.InvalidArgs;
    options.allow = allow.items;
    options.deny = deny.items;
    options.origins = origins.items;
    options.publish = publish.items;
    return options;
}

/// Bytes per second: digits with an optional K, M or G (powers of 1024).
pub fn parseRate(text: []const u8) error{InvalidRate}!u64 {
    if (text.len == 0) return error.InvalidRate;
    const shift: u6 = switch (std.ascii.toUpper(text[text.len - 1])) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        else => 0,
    };
    const digits = if (shift == 0) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return error.InvalidRate;
    return std.math.shlExact(u64, n, shift) catch error.InvalidRate;
}

/// Characters a token may use: safe unescaped in a URL query, an HTTP header and a
/// Sec-WebSocket-Protocol token.
pub fn validToken(token: []const u8) bool {
    if (token.len < 16 or token.len > 256) return false;
    for (token) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '~', '-' => {},
        else => return false,
    };
    return true;
}

/// `--deny-local-nets`, for `wasm-vm cors-proxy` too: this machine's networks, logged.
pub fn startLocalNets(local: *wisp.localnets.LocalNets, gpa: std.mem.Allocator, io: Io) !void {
    local.* = wisp.localnets.LocalNets.init(gpa, io, wisp.localnets.readKernel) catch |err| {
        std.log.scoped(.local_nets).err("--deny-local-nets: this machine's networks can't be read ({t}), so they can't be denied: not starting. " ++
            "Name them with --deny <CIDR> instead", .{err});
        return err;
    };
    local.report();
}

/// Who can connect to a published address, and whether that is more than this machine.
fn reach(address: Io.net.IpAddress) struct { others: bool, text: []const u8 } {
    const Policy = wisp.policy.Policy;
    switch (address) {
        .ip4 => |a| {
            if (a.bytes[0] == 127) return .{ .others = false, .text = "programs on this machine only" };
            if (std.mem.allEqual(u8, &a.bytes, 0)) return .{ .others = true, .text = "EVERYONE who can reach this machine, on any of its networks (the internet too, if it has a public address)" };
        },
        .ip6 => |a| {
            if (std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1) return .{ .others = false, .text = "programs on this machine only" };
            if (std.mem.allEqual(u8, &a.bytes, 0)) return .{ .others = true, .text = "EVERYONE who can reach this machine over IPv6, on any of its networks (the internet too, if it has a public address)" };
        },
    }
    // (The egress policy's defaults know which addresses are public.)
    return .{ .others = true, .text = if ((Policy{}).allowsAddress(address, false)) "EVERYONE on the internet" else "everyone on that address's network" };
}

/// Serves until the process is killed.
pub fn run(gpa: std.mem.Allocator, io: Io, options: Options, env: *const std.process.Environ.Map) !void {
    var token: ?[]const u8 = null;
    var contents: []u8 = &.{};
    defer gpa.free(contents);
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
    if (token) |t| {
        if (!validToken(t)) {
            log.err("{s} {s}: the token must be 16 to 256 characters of A-Z a-z 0-9 . _ ~ -", .{
                if (options.token_file != null) "--token-file" else "--token-env",
                options.token_file orelse options.token_env.?,
            });
            return error.InvalidToken;
        }
    } else {
        // (Any web page could have the port then, and answer as the guest.)
        if (options.publish.len > 0) {
            log.err("--publish needs a token (--token-file or --token-env): without one any client could take the ports", .{});
            return error.InvalidToken;
        }
        log.warn("!!! --insecure-no-token: ANYONE who can reach this port can use it as a proxy.", .{});
        log.warn("!!! Use it on a loopback address for local development only.", .{});
    }

    // An Io of its own with small stacks (see `wisp.server.stack_size`). The server runs on an
    // event-loop thread and a few DNS threads of its own; this Io serves their clocks, locks and
    // name lookups, and this thread waits on it.
    var threaded: Io.Threaded = .init(gpa, .{ .stack_size = wisp.server.stack_size });
    defer threaded.deinit();
    const wio = threaded.io();

    var local: wisp.localnets.LocalNets = undefined;
    if (options.deny_local_nets) try startLocalNets(&local, gpa, wio);
    defer if (options.deny_local_nets) local.deinit();
    var watching: ?Io.Future(Io.Cancelable!void) = if (options.deny_local_nets) try wio.concurrent(wisp.localnets.LocalNets.watch, .{&local}) else null;
    defer if (watching) |*w| w.cancel(wio) catch {};

    const address = try Io.net.IpAddress.parse(options.addr, options.port);
    var listener = try address.listen(wio, .{ .reuse_address = true });
    defer listener.deinit(wio);

    for (options.publish) |published| {
        wisp.server.tryListen(published) catch |err| {
            log.err("--publish {f}: {s}", .{ published, switch (err) {
                error.AddressInUse => "another program (or this server) has the port",
                error.AddressUnavailable => "not an address of this machine",
                error.AccessDenied => "not allowed to listen there (ports below 1024 need privileges)",
                else => @errorName(err),
            } });
            return err;
        };
        const who = reach(published);
        if (who.others) {
            log.warn("!!! --publish {f}: {s} gets to the guest of the client that asks for port {d}.", .{ published, who.text, published.getPort() });
        } else {
            log.info("--publish {f}: {s} get to the guest of the client that asks for port {d}", .{ published, who.text, published.getPort() });
        }
    }

    const icmp: wisp.server.IcmpSockets = if (options.icmp) wisp.server.detectIcmp() else .{};
    if (options.icmp and icmp.families() == 0) {
        log.warn("icmp: no ping sockets (sysctl net.ipv4.ping_group_range doesn't include group {d}) and no raw sockets (CAP_NET_RAW): no ping beyond the gateway", .{std.os.linux.getgid()});
    }

    var server: wisp.server.Server = .init(gpa, wio, .{
        .policy = .{
            .allow = options.allow,
            .deny = options.deny,
            .allow_only = options.allow_only,
            .local = if (options.deny_local_nets) &local else null,
        },
        .token = token,
        .path = options.path,
        .origins = options.origins,
        .max_connections = options.max_connections,
        .max_streams = options.max_streams,
        .rate = options.rate,
        .udp = options.udp,
        .half_close = options.half_close,
        .downlink_half_close = options.half_close and options.downlink_half_close,
        .icmp = icmp,
        .icmp_errors = options.icmp and options.icmp_errors,
        .downlink_credit = options.downlink_credit,
        .tcp_icmp_errors = options.icmp and options.tcp_icmp_errors,
        .probe_rate = options.probe_rate,
        .publish = options.publish,
    });
    var rate_text: [10]u8 = undefined;
    log.info("listening on ws://{f}{s} ({s}, {d} allow / {d} deny rules{s}, {d} streams per connection, rate {s}, udp {s}, half-close {s}, downlink half-close {s}, icmp ipv4 {t}, ipv6 {t}, icmp errors {s}, tcp icmp errors {s} ({s} probes/s), downlink credit {s})", .{
        address,
        options.path,
        if (token != null) "token required" else "NO TOKEN",
        options.allow.len,
        options.deny.len,
        if (options.allow_only) ", allow-only" else "",
        options.max_streams,
        if (options.rate == 0) "unlimited" else "limited",
        if (options.udp) "on" else "off",
        if (options.half_close) "on" else "off",
        if (options.half_close and options.downlink_half_close) "on" else "off",
        icmp.ipv4,
        icmp.ipv6,
        if (options.icmp and options.icmp_errors) "on" else "off",
        if (options.icmp and options.tcp_icmp_errors) "on" else "off",
        if (options.probe_rate == 0) "unlimited" else std.fmt.bufPrint(&rate_text, "{d}", .{options.probe_rate}) catch unreachable,
        if (options.downlink_credit) "on" else "off",
    });
    try server.serve(&listener);
}

test parseArgs {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const from_env = try parseArgs(arena, &.{ "--token-env", "WISP_TOKEN" });
    try std.testing.expectEqualStrings("WISP_TOKEN", from_env.token_env.?);
    try std.testing.expectEqual(null, from_env.token_file);

    const defaults = try parseArgs(arena, &.{ "--token-file", "t" });
    try std.testing.expectEqualStrings("t", defaults.token_file.?);
    try std.testing.expectEqualStrings("127.0.0.1", defaults.addr);
    try std.testing.expectEqual(8081, defaults.port);
    try std.testing.expectEqual(128, defaults.max_streams);
    try std.testing.expect(defaults.udp);
    try std.testing.expect(defaults.half_close and defaults.icmp and defaults.downlink_half_close and defaults.icmp_errors and defaults.downlink_credit);
    try std.testing.expect(defaults.tcp_icmp_errors);
    try std.testing.expectEqual(16, defaults.probe_rate);
    try std.testing.expect(!defaults.deny_local_nets);

    const o = try parseArgs(arena, &.{
        "--insecure-no-token",  "--addr",       "0.0.0.0",         "--port",            "7860",                     "--path",           "/wisp/",
        "--allow",              "10.0.0.0/8",   "--allow",         "port:25",           "--deny",                   "1.1.1.1",          "--allow-only",
        "--origin",             "https://a.b",  "--rate",          "2M",                "--max-streams",            "16",               "--max-conns",
        "4",                    "--no-udp",     "--no-half-close", "--no-icmp",         "--no-downlink-half-close", "--no-icmp-errors", "--no-downlink-credit",
        "--no-tcp-icmp-errors", "--probe-rate", "3",               "--deny-local-nets",
    });
    const published = try parseArgs(arena, &.{ "--token-file", "t", "--publish", "127.0.0.1:2222", "--publish", "[::1]:2222" });
    try std.testing.expectEqual(2, published.publish.len);
    try std.testing.expectEqual(2222, published.publish[0].getPort());
    try std.testing.expect(published.publish[1] == .ip6);
    try std.testing.expectEqual(0, o.publish.len);
    try std.testing.expect(o.insecure_no_token);
    try std.testing.expectEqual(7860, o.port);
    try std.testing.expectEqualStrings("/wisp/", o.path);
    try std.testing.expectEqual(2, o.allow.len);
    try std.testing.expectEqual(1, o.deny.len);
    try std.testing.expect(o.allow_only and o.deny_local_nets);
    try std.testing.expectEqualStrings("https://a.b", o.origins[0]);
    try std.testing.expectEqual(2 << 20, o.rate);
    try std.testing.expectEqual(16, o.max_streams);
    try std.testing.expectEqual(4, o.max_connections);
    try std.testing.expect(!o.udp);
    try std.testing.expect(!o.half_close and !o.icmp and !o.downlink_half_close and !o.icmp_errors and !o.downlink_credit);
    try std.testing.expect(!o.tcp_icmp_errors);
    try std.testing.expectEqual(3, o.probe_rate);

    const invalid = [_][]const []const u8{
        &.{}, // no token and no --insecure-no-token
        &.{ "--token-file", "t", "--insecure-no-token" },
        &.{ "--token-file", "t", "--token-env", "T" },
        &.{ "--token-env", "T", "--insecure-no-token" },
        &.{ "--token-env", "" },
        &.{ "--token-file", "t", "--allow", "nope_" },
        &.{ "--token-file", "t", "--rate", "x" },
        &.{ "--token-file", "t", "--path", "wisp" },
        &.{ "--token-file", "t", "--max-streams", "0" },
        &.{ "--token-file", "t", "--probe-rate", "-1" },
        &.{ "--token-file", "t", "--port" },
        &.{ "--token-file", "t", "--publish", "2222" },
        &.{ "--token-file", "t", "--publish", "127.0.0.1" },
        &.{ "--token-file", "t", "--publish", "127.0.0.1:0" },
        &.{ "--token-file", "t", "--publish", "localhost:2222" },
        &.{ "--token-file", "t", "--publish", "127.0.0.1:2222", "--publish", "127.0.0.1:2222" },
        &.{ "--token-file", "t", "--bogus", "1" },
    };
    for (invalid) |args| {
        var z: [16][:0]const u8 = undefined;
        for (args, 0..) |a, i| z[i] = try arena.dupeZ(u8, a);
        try std.testing.expectError(error.InvalidArgs, parseArgs(arena, z[0..args.len]));
    }
}

test reach {
    const cases = [_]struct { []const u8, bool }{
        .{ "127.0.0.1:1", false },  .{ "127.1.2.3:1", false }, .{ "[::1]:1", false },
        .{ "0.0.0.0:1", true },     .{ "[::]:1", true },       .{ "192.168.1.2:1", true },
        .{ "100.100.1.2:1", true }, .{ "8.8.8.8:1", true },    .{ "[fd00::1]:1", true },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], reach(try Io.net.IpAddress.parseLiteral(case[0])).others);
    try std.testing.expectEqualStrings("EVERYONE on the internet", reach(try Io.net.IpAddress.parseLiteral("8.8.8.8:1")).text);
    try std.testing.expectEqualStrings("everyone on that address's network", reach(try Io.net.IpAddress.parseLiteral("192.168.1.2:1")).text);
}

test parseRate {
    try std.testing.expectEqual(1000, try parseRate("1000"));
    try std.testing.expectEqual(512 << 10, try parseRate("512K"));
    try std.testing.expectEqual(1 << 30, try parseRate("1g"));
    try std.testing.expectError(error.InvalidRate, parseRate(""));
    try std.testing.expectError(error.InvalidRate, parseRate("M"));
    try std.testing.expectError(error.InvalidRate, parseRate("99999999999999G"));
}

test validToken {
    try std.testing.expect(validToken("0123456789abcdef"));
    try std.testing.expect(validToken("A-b_c.d~e-0123456789"));
    try std.testing.expect(!validToken("short"));
    try std.testing.expect(!validToken("0123456789abcdef/"));
    try std.testing.expect(!validToken("0123456789 abcdef"));
}
