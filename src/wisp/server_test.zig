//! In-process end-to-end tests of the Wisp server over loopback: a TCP echo server, a UDP echo
//! server and a TCP sink as destinations, and a minimal WebSocket + Wisp client. Loopback is
//! denied by default; these tests allow 127.0.0.0/8 and ::1 explicitly.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const linux = std.os.linux;
const testing = std.testing;
const websocket = @import("websocket");
const wsframe = websocket.frame;
const wisp = @import("frame.zig");
const server = @import("server.zig");
const policy = @import("policy.zig");
const localnets = @import("localnets.zig");

const token = "test-token-0123456789";

/// Echoes every TCP connection back; a connection that sends "quit" is closed.
const Echo = struct {
    listener: net.Server,
    open: std.atomic.Value(u32) = .init(0),
    group: Io.Group = .init,

    fn run(e: *Echo, io: Io) Io.Cancelable!void {
        defer e.group.cancel(io);
        while (true) {
            const stream = e.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            e.group.concurrent(io, serve, .{ e, io, stream }) catch stream.close(io);
        }
    }

    fn serve(e: *Echo, io: Io, stream: net.Stream) Io.Cancelable!void {
        _ = e.open.fetchAdd(1, .monotonic);
        defer _ = e.open.fetchSub(1, .monotonic);
        defer stream.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        var writer = stream.writer(io, &.{});
        while (true) {
            const bytes = reader.interface.peekGreedy(1) catch return;
            if (std.mem.eql(u8, bytes, "quit")) return;
            writer.interface.writeAll(bytes) catch return;
            reader.interface.tossBuffered();
        }
    }
};

/// Echoes UDP datagrams.
fn udpEcho(socket: *const net.Socket, io: Io) Io.Cancelable!void {
    var buffer: [2048]u8 = undefined;
    while (true) {
        const message = socket.receive(io, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        socket.send(io, &message.from, message.data) catch {};
    }
}

/// A WebSocket + Wisp client, enough for the tests.
const Client = struct {
    io: Io,
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    recv_buffer: [128 << 10]u8 = undefined,
    send_buffer: [128 << 10]u8 = undefined,
    payload: [128 << 10]u8 = undefined,

    /// Connects and sends the upgrade request; returns the response status.
    fn connect(c: *Client, io: Io, port: u16, target: []const u8, extra_headers: []const u8) !u16 {
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        c.io = io;
        c.stream = try address.connect(io, .{ .mode = .stream });
        c.reader = c.stream.reader(io, &c.recv_buffer);
        c.writer = c.stream.writer(io, &c.send_buffer);
        const w = &c.writer.interface;
        try w.print("GET {s} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n{s}\r\n", .{ target, extra_headers });
        try w.flush();
        const r = &c.reader.interface;
        const status_line = try r.takeDelimiterInclusive('\n');
        const status = try std.fmt.parseInt(u16, status_line[9..12], 10);
        var accept_ok = false;
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.ascii.startsWithIgnoreCase(line, "sec-websocket-accept: ")) {
                accept_ok = std.mem.eql(u8, std.mem.trimEnd(u8, line[22..], "\r\n"), &wsframe.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
            }
        }
        if (status == 101) try testing.expect(accept_ok);
        return status;
    }

    fn close(c: *Client) void {
        c.stream.close(c.io);
    }

    fn send(c: *Client, packet: wisp.Packet) !void {
        var buffer: [128 << 10]u8 = undefined;
        const bytes = try packet.encode(&buffer);
        const key: [4]u8 = .{ 1, 2, 3, 4 };
        var header_buffer: [wsframe.max_header_len]u8 = undefined;
        try c.writer.interface.writeAll((wsframe.Header{ .opcode = .binary, .mask = key, .len = bytes.len }).encode(&header_buffer));
        wsframe.applyMask(key, bytes, 0);
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.flush();
    }

    /// The next Wisp packet (pings are skipped); null when the server closed.
    fn receive(c: *Client) !?wisp.Packet {
        const r = &c.reader.interface;
        while (true) {
            const first = r.peekArray(2) catch return null;
            const n = wsframe.headerLen(first.*);
            const h, _ = (try wsframe.decodeHeader(try r.peek(n))).?;
            r.toss(n);
            try testing.expectEqual(null, h.mask);
            const payload = c.payload[0..@intCast(h.len)];
            try r.readSliceAll(payload);
            switch (h.opcode) {
                .binary => return try wisp.decode(payload),
                .close => return null,
                .ping, .pong => continue,
                else => return error.UnexpectedOpcode,
            }
        }
    }

    fn expectPacket(c: *Client, expected: wisp.Packet) !void {
        const p = (try c.receive()) orelse return error.ConnectionClosed;
        try testing.expectEqualDeep(expected, p);
    }
};

const Fixture = struct {
    io: Io,
    echo: Echo,
    echo_future: Io.Future(Io.Cancelable!void),
    udp: net.Socket,
    udp_future: Io.Future(Io.Cancelable!void),
    /// Accepts and never reads.
    sink: net.Server,
    listener: net.Server,
    server: server.Server,
    server_future: Io.Future(server.Server.ServeError!void),
    rules: [2]policy.Rule,

    fn start(f: *Fixture, io: Io, config: server.Config) !void {
        const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
        f.io = io;
        f.echo = .{ .listener = try loopback.listen(io, .{}) };
        f.echo_future = try io.concurrent(Echo.run, .{ &f.echo, io });
        f.udp = try loopback.bind(io, .{ .mode = .dgram });
        f.udp_future = try io.concurrent(udpEcho, .{ &f.udp, io });
        f.sink = try loopback.listen(io, .{});
        f.rules = .{ try policy.Rule.parse("127.0.0.0/8"), try policy.Rule.parse("::1") };
        var c = config;
        c.policy.allow = &f.rules;
        f.listener = try loopback.listen(io, .{});
        f.server = .init(testing.allocator, io, c);
        f.server_future = try io.concurrent(server.Server.serve, .{ &f.server, &f.listener });
    }

    fn stop(f: *Fixture) void {
        const io = f.io;
        f.server_future.cancel(io) catch {};
        f.listener.deinit(io);
        f.echo_future.cancel(io) catch {};
        f.echo.listener.deinit(io);
        f.udp_future.cancel(io) catch {};
        f.udp.close(io);
        f.sink.deinit(io);
    }

    fn port(f: *const Fixture) u16 {
        return f.listener.socket.address.getPort();
    }
};

/// Waits up to two seconds for `done`.
fn eventually(io: Io, context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
    for (0..200) |_| {
        if (done(context)) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "http: health check, paths and tokens" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = token, .path = "/wisp/" });
    defer f.stop();

    const cases = [_]struct { []const u8, []const u8, u16 }{
        .{ "/wisp/", "", 401 },
        .{ "/wisp/?token=wrong", "", 401 },
        // (A token in the URL is refused, even the right one, even with the right one in a header.)
        .{ "/wisp/?token=" ++ token, "Sec-WebSocket-Protocol: wisp-v2\r\n", 401 },
        .{ "/wisp/?a=1&TOKEN=" ++ token, "Sec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n", 401 },
        .{ "/wisp/?token=" ++ token, "Authorization: Bearer " ++ token ++ "\r\n", 401 },
        .{ "/wisp/", "Authorization: Bearer " ++ token ++ "\r\n", 101 },
        .{ "/wisp/", "Authorization: Bearer nope\r\n", 401 },
        .{ "/wisp/?x=1", "Authorization: bearer " ++ token ++ "\r\n", 101 },
        .{ "/wisp/", "Sec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n", 101 },
        .{ "/wisp/", "Sec-WebSocket-Protocol: wisp-v2, wisp-token.nope\r\n", 401 },
        .{ "/other/?token=" ++ token, "", 404 },
    };
    for (cases) |case| {
        var c: Client = undefined;
        const status = try c.connect(io, f.port(), case[0], case[1]);
        c.close();
        try testing.expectEqual(case[2], status);
    }

    // Health check and plain GETs (a page asking why its WebSocket failed): the token is checked
    // as for an upgrade, then 426; every refusal readable by any page.
    for ([_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "/healthz", "", "HTTP/1.1 200 OK", false },
        .{ "/wisp/", "", "HTTP/1.1 401 Unauthorized", true },
        .{ "/wisp/", "Authorization: Bearer wrong\r\n", "HTTP/1.1 401 Unauthorized", true },
        .{ "/wisp/", "Authorization: Bearer " ++ token ++ "\r\n", "HTTP/1.1 426 Upgrade Required", true },
        .{ "/wisp/?token=wrong", "", "HTTP/1.1 401 Unauthorized", true },
        .{ "/wisp/?token=" ++ token, "", "HTTP/1.1 401 Unauthorized", true },
        .{ "/other/", "", "HTTP/1.1 404 Not Found", true },
    }) |case| {
        _ = try expectRequest(io, f.port(), "GET", case[0], case[1], case[2], case[3], null);
    }
    // A token in the URL: why, in the answer.
    var answer: [1024]u8 = undefined;
    const body = try expectRequest(io, f.port(), "GET", "/wisp/?token=" ++ token, "", "HTTP/1.1 401 Unauthorized", true, &answer);
    try testing.expect(std.mem.indexOf(u8, body, "doesn't take a token in the URL") != null);
    try testing.expect(std.mem.indexOf(u8, body, token) == null);
}

/// A request (`method`, `target`, `headers`: more of them) answers `status_line`, with
/// `Access-Control-Allow-Origin: *` if `cors`. With `body`, returns the answer's body read into it.
fn expectRequest(
    io: Io,
    port: u16,
    method: []const u8,
    target: []const u8,
    headers: []const u8,
    status_line: []const u8,
    cors: bool,
    body: ?[]u8,
) ![]const u8 {
    var seen: [8][]const u8 = undefined;
    var head: [1024]u8 = undefined;
    const got = try requestHead(io, port, method, target, headers, status_line, &head, &seen, body);
    var allowed = false;
    for (got.headers) |line| {
        if (std.ascii.eqlIgnoreCase(line, "access-control-allow-origin: *")) allowed = true;
    }
    try testing.expectEqual(cors, allowed);
    return got.body;
}

const Answer = struct { headers: []const []const u8, body: []const u8 };

/// Sends a request and checks the status line; the answer's header lines (up to `seen.len`,
/// copied into `head`) and its body (into `body`, if given: up to its length or the end).
fn requestHead(
    io: Io,
    port: u16,
    method: []const u8,
    target: []const u8,
    headers: []const u8,
    status_line: []const u8,
    head: []u8,
    seen: [][]const u8,
    body: ?[]u8,
) !Answer {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buffer: [512]u8 = undefined;
    var w = stream.writer(io, &buffer);
    try w.interface.print("{s} {s} HTTP/1.1\r\nHost: x\r\n{s}\r\n", .{ method, target, headers });
    try w.interface.flush();
    var rb: [1024]u8 = undefined;
    var r = stream.reader(io, &rb);
    try testing.expectEqualStrings(status_line, std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n"));
    var n: usize = 0;
    var used: usize = 0;
    while (true) {
        const line = std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        if (n < seen.len and used + line.len <= head.len) {
            @memcpy(head[used..][0..line.len], line);
            seen[n] = head[used..][0..line.len];
            used += line.len;
            n += 1;
        }
    }
    var got: usize = 0;
    if (body) |b| {
        while (got < b.len) {
            const k = r.interface.readSliceShort(b[got..]) catch break;
            if (k == 0) break;
            got += k;
        }
    }
    return .{ .headers = seen[0..n], .body = if (body) |b| b[0..got] else "" };
}

/// Whether the answer has the header line `line` (any case).
fn hasHeader(answer: Answer, line: []const u8) bool {
    for (answer.headers) |h| if (std.ascii.eqlIgnoreCase(h, line)) return true;
    return false;
}

test "http: the origin allowlist, for upgrades and plain GETs" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = token, .path = "/", .origins = &.{"https://ok.example"} });
    defer f.stop();

    const cases = [_]struct { []const u8, u16 }{
        .{ "Origin: https://evil.example\r\nSec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n", 403 },
        .{ "Origin: https://OK.example\r\nSec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n", 101 },
        // (The origin first: a page it doesn't allow learns nothing about the token.)
        .{ "Origin: https://evil.example\r\n", 403 },
    };
    for (cases) |case| {
        var c: Client = undefined;
        const status = try c.connect(io, f.port(), "/", case[0]);
        c.close();
        try testing.expectEqual(case[1], status);
    }
    const bearer = "Authorization: Bearer " ++ token ++ "\r\n";
    _ = try expectRequest(io, f.port(), "GET", "/", "Origin: https://evil.example\r\n" ++ bearer, "HTTP/1.1 403 Forbidden", true, null);
    _ = try expectRequest(io, f.port(), "GET", "/", "Origin: https://evil.example\r\n", "HTTP/1.1 403 Forbidden", true, null);
    _ = try expectRequest(io, f.port(), "GET", "/", "Origin: https://ok.example\r\n", "HTTP/1.1 401 Unauthorized", true, null);
    _ = try expectRequest(io, f.port(), "GET", "/", "Origin: https://ok.example\r\nAuthorization: Bearer nope\r\n", "HTTP/1.1 401 Unauthorized", true, null);
    _ = try expectRequest(io, f.port(), "GET", "/", "Origin: https://ok.example\r\n" ++ bearer, "HTTP/1.1 426 Upgrade Required", true, null);

    // The preflight of the page's GET with its token as Authorization: allowed for an allowed
    // origin (and Chrome's Private Network Access), refused without CORS headers for another.
    var head: [1024]u8 = undefined;
    var seen: [8][]const u8 = undefined;
    const ask = "Access-Control-Request-Method: GET\r\nAccess-Control-Request-Headers: authorization\r\n";
    const ok = try requestHead(io, f.port(), "OPTIONS", "/", "Origin: https://ok.example\r\n" ++ ask ++ "Access-Control-Request-Private-Network: true\r\n", "HTTP/1.1 204 No Content", &head, &seen, null);
    try testing.expect(hasHeader(ok, "access-control-allow-origin: *"));
    try testing.expect(hasHeader(ok, "access-control-allow-headers: authorization"));
    try testing.expect(hasHeader(ok, "access-control-allow-methods: GET"));
    try testing.expect(hasHeader(ok, "access-control-allow-private-network: true"));
    const evil = try requestHead(io, f.port(), "OPTIONS", "/", "Origin: https://evil.example\r\n" ++ ask, "HTTP/1.1 403 Forbidden", &head, &seen, null);
    try testing.expect(!hasHeader(evil, "access-control-allow-origin: *"));
    try testing.expect(!hasHeader(evil, "access-control-allow-headers: authorization"));
    _ = try requestHead(io, f.port(), "OPTIONS", "/other/", "Origin: https://ok.example\r\n" ++ ask, "HTTP/1.1 404 Not Found", &head, &seen, null);
}

test "v1: tcp streams, flow control, close reasons" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null, .window = 4, .max_streams = 6 });
    defer f.stop();

    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", ""));
    defer c.close();
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 4 } });

    // Echo 40 packets through a window of 4: the client waits for CONTINUE.
    const echo_port = f.echo.listener.socket.address.getPort();
    try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });
    var window: wisp.ClientWindow = .init(4);
    var sent: usize = 0;
    var echoed: usize = 0;
    var continues: usize = 0;
    var expected: [40 * 100]u8 = undefined;
    for (&expected, 0..) |*b, i| b.* = @truncate(i * 7);
    var received: [40 * 100]u8 = undefined;
    while (echoed < expected.len) {
        while (sent < 40 and window.take()) : (sent += 1) {
            try c.send(.{ .stream_id = 1, .payload = .{ .data = expected[sent * 100 ..][0..100] } });
        }
        const p = (try c.receive()).?;
        try testing.expectEqual(1, p.stream_id);
        switch (p.payload) {
            .data => |d| {
                @memcpy(received[echoed..][0..d.len], d);
                echoed += d.len;
            },
            .@"continue" => |n| {
                window.update(n);
                continues += 1;
            },
            else => return error.UnexpectedPacket,
        }
    }
    try testing.expectEqualSlices(u8, &expected, &received);
    try testing.expect(continues >= 9);

    // The destination closing sends CLOSE 0x02.
    try c.send(.{ .stream_id = 1, .payload = .{ .data = "quit" } });
    while (true) {
        const p = (try c.receive()).?;
        if (p.payload == .@"continue") continue;
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .close = .voluntary } }, p);
        break;
    }

    // Refusals: a closed port, blocked addresses, port 25, a bad hostname, an unknown type.
    const closed_port = closed: {
        const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
        var l = try loopback.listen(io, .{});
        defer l.deinit(io);
        break :closed l.socket.address.getPort();
    };
    const refusals = [_]struct { wisp.Connect, wisp.CloseReason }{
        .{ .{ .stream_type = .tcp, .port = 25, .hostname = "127.0.0.1" }, .blocked },
        .{ .{ .stream_type = .tcp, .port = 80, .hostname = "10.0.0.1" }, .blocked },
        .{ .{ .stream_type = .tcp, .port = 80, .hostname = "169.254.169.254" }, .blocked },
        .{ .{ .stream_type = .tcp, .port = 80, .hostname = "[fe80::1]" }, .blocked },
        .{ .{ .stream_type = .tcp, .port = 80, .hostname = "::ffff:10.0.0.1" }, .blocked },
        .{ .{ .stream_type = .tcp, .port = 80, .hostname = "bad_host!" }, .invalid_info },
        .{ .{ .stream_type = .tcp, .port = 0, .hostname = "127.0.0.1" }, .invalid_info },
        .{ .{ .stream_type = @enumFromInt(3), .port = 80, .hostname = "127.0.0.1" }, .invalid_info },
        .{ .{ .stream_type = .tcp, .port = closed_port, .hostname = "127.0.0.1" }, .connection_refused },
    };
    for (refusals, 10..) |case, id| {
        try c.send(.{ .stream_id = @intCast(id), .payload = .{ .connect = case[0] } });
        try c.expectPacket(.{ .stream_id = @intCast(id), .payload = .{ .close = case[1] } });
    }

    // Stream limit: 6 open streams to the sink, the 7th is throttled.
    const sink_port = f.sink.socket.address.getPort();
    for (100..107) |id| {
        try c.send(.{ .stream_id = @intCast(id), .payload = .{ .connect = .{ .stream_type = .tcp, .port = sink_port, .hostname = "127.0.0.1" } } });
    }
    try c.expectPacket(.{ .stream_id = 106, .payload = .{ .close = .throttled } });
    // Closing one makes room for one more.
    try c.send(.{ .stream_id = 100, .payload = .{ .close = .voluntary } });
    try io.sleep(.fromMilliseconds(200), .awake);
    for (107..109) |id| {
        try c.send(.{ .stream_id = @intCast(id), .payload = .{ .connect = .{ .stream_type = .tcp, .port = sink_port, .hostname = "127.0.0.1" } } });
    }
    try c.expectPacket(.{ .stream_id = 108, .payload = .{ .close = .throttled } });
}

test "--deny-local-nets: this machine's networks are blocked, also those it gets while it runs" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    localnets.Fake.nets = &.{ "5.6.7.8/24", "2a02:1:2:3::5/64" };
    var local: localnets.LocalNets = try .init(testing.allocator, io, localnets.Fake.read);
    defer local.deinit();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null, .policy = .{ .local = &local } });
    defer f.stop();
    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", ""));
    defer c.close();
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    for ([_][]const u8{ "5.6.7.1", "2a02:1:2:3::1", "::ffff:5.6.7.1", "64:ff9b::506:701", "2a02:1:2:4::1" }, 1..) |host, id| {
        // The last one is on the network it gets while it runs.
        if (id == 5) {
            localnets.Fake.nets = &.{"2a02:1:2:4::5/64"};
            try testing.expect(try local.refresh());
        }
        for ([_]wisp.StreamType{ .tcp, .udp }) |kind| {
            const stream_id: u32 = @as(u32, @intCast(id)) * 2 + @intFromBool(kind == .udp);
            try c.send(.{ .stream_id = stream_id, .payload = .{ .connect = .{ .stream_type = kind, .port = 80, .hostname = host } } });
            try c.expectPacket(.{ .stream_id = stream_id, .payload = .{ .close = .blocked } });
        }
    }
    // The allow rules' addresses are as they were.
    try c.send(.{ .stream_id = 20, .payload = .{ .connect = .{ .stream_type = .tcp, .port = f.echo.listener.socket.address.getPort(), .hostname = "127.0.0.1" } } });
    try c.send(.{ .stream_id = 20, .payload = .{ .data = "hello" } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 20, .payload = .{ .data = "hello" } }, try nextNotContinue(&c));
}

test "v2: handshake, udp, stream confirmation, abrupt disconnect" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = token });
    defer f.stop();

    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n"));
    const info = (try c.receive()).?;
    try testing.expectEqual(0, info.stream_id);
    try testing.expectEqual(2, info.payload.info.major);
    var server_udp = false;
    var server_confirm = false;
    var it: wisp.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    while (try it.next()) |ext| switch (ext.id) {
        .udp => server_udp = true,
        .stream_confirmation => server_confirm = true,
        else => {},
    };
    try testing.expect(server_udp and server_confirm);
    var exts: [16]u8 = undefined;
    var n = try wisp.putExtension(&exts, 0, .udp, "");
    n = try wisp.putExtension(&exts, n, .stream_confirmation, "");
    try c.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });

    // UDP: a datagram there and back.
    const udp_port = f.udp.address.getPort();
    try c.send(.{ .stream_id = 5, .payload = .{ .connect = .{ .stream_type = .udp, .port = udp_port, .hostname = "127.0.0.1" } } });
    try c.send(.{ .stream_id = 5, .payload = .{ .data = "ping" } });
    try c.expectPacket(.{ .stream_id = 5, .payload = .{ .data = "ping" } });

    // TCP with confirmation: a CONTINUE once connected, then data.
    const echo_port = f.echo.listener.socket.address.getPort();
    for (6..9) |id| {
        try c.send(.{ .stream_id = @intCast(id), .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "localhost" } } });
    }
    var confirmed: usize = 0;
    while (confirmed < 3) {
        const p = (try c.receive()).?;
        try testing.expectEqual(wisp.Payload{ .@"continue" = 128 }, p.payload);
        confirmed += 1;
    }
    try c.send(.{ .stream_id = 7, .payload = .{ .data = "hello" } });
    try c.expectPacket(.{ .stream_id = 7, .payload = .{ .data = "hello" } });
    // The echo server counts a connection once its task runs, which may lag the connect.
    try eventually(io, &f, struct {
        fn done(fx: *Fixture) bool {
            return fx.echo.open.load(.monotonic) == 3;
        }
    }.done);

    // Dropping the WebSocket closes every destination socket.
    c.close();
    try eventually(io, &f, struct {
        fn done(fx: *Fixture) bool {
            return fx.echo.open.load(.monotonic) == 0 and fx.server.connections.load(.monotonic) == 0;
        }
    }.done);
}

test "big and fragmented messages, many streams, shutdown with streams open" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null, .max_streams = 300 });
    defer f.stop();

    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", ""));
    defer c.close();
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    const echo_port = f.echo.listener.socket.address.getPort();
    const echo: wisp.Payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } };

    // 4 MiB through one stream in 64 packets, sent before reading anything back: the server
    // buffers towards the echo server and holds the echoes back meanwhile.
    try c.send(.{ .stream_id = 1, .payload = echo });
    const packet_len = 64 << 10;
    var expected: [packet_len]u8 = undefined;
    for (&expected, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    for (0..64) |_| try c.send(.{ .stream_id = 1, .payload = .{ .data = &expected } });
    var echoed: usize = 0;
    while (echoed < 64 * packet_len) {
        const p = (try c.receive()).?;
        try testing.expectEqual(1, p.stream_id);
        switch (p.payload) {
            .data => |d| {
                try testing.expectEqualSlices(u8, expected[echoed % packet_len ..][0..@min(d.len, packet_len - echoed % packet_len)], d[0..@min(d.len, packet_len - echoed % packet_len)]);
                echoed += d.len;
            },
            .@"continue" => {},
            else => return error.UnexpectedPacket,
        }
    }
    try testing.expectEqual(64 * packet_len, echoed);

    // One packet in three WebSocket frames with a ping in between, written a byte at a time.
    var frames: [256]u8 = undefined;
    var n: usize = 0;
    const packet = wisp.header(.data, 1) ++ "fragmented!".*;
    n += clientFrame(frames[n..], false, .binary, packet[0..7]);
    n += clientFrame(frames[n..], true, .ping, "p");
    n += clientFrame(frames[n..], false, .continuation, packet[7..12]);
    n += clientFrame(frames[n..], true, .continuation, packet[12..]);
    for (frames[0..n]) |b| {
        try c.writer.interface.writeByte(b);
        try c.writer.interface.flush();
    }
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (got.items.len < "fragmented!".len) {
        const p = (try c.receive()).?;
        if (p.payload == .@"continue") continue;
        try got.appendSlice(testing.allocator, p.payload.data);
    }
    try testing.expectEqualStrings("fragmented!", got.items);

    // 250 streams at once.
    for (2..252) |id| try c.send(.{ .stream_id = @intCast(id), .payload = echo });
    for (2..252) |id| {
        var buffer: [16]u8 = undefined;
        try c.send(.{ .stream_id = @intCast(id), .payload = .{ .data = try std.fmt.bufPrint(&buffer, "hello {d}", .{id}) } });
    }
    var seen: std.DynamicBitSetUnmanaged = try .initEmpty(testing.allocator, 252);
    defer seen.deinit(testing.allocator);
    var count: usize = 0;
    while (count < 250) {
        const p = (try c.receive()).?;
        if (p.payload == .@"continue") continue;
        var buffer: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "hello {d}", .{p.stream_id}), p.payload.data);
        try testing.expect(!seen.isSet(p.stream_id));
        seen.set(p.stream_id);
        count += 1;
    }
    try eventually(io, &f, struct {
        fn done(fx: *Fixture) bool {
            return fx.echo.open.load(.monotonic) == 251;
        }
    }.done);
    // The fixture stops the server with all of them open.
}

/// A masked client frame; returns its length.
fn clientFrame(buffer: []u8, fin: bool, opcode: wsframe.Opcode, payload: []const u8) usize {
    const key: [4]u8 = .{ 9, 8, 7, 6 };
    var header_buffer: [wsframe.max_header_len]u8 = undefined;
    const header = (wsframe.Header{ .fin = fin, .opcode = opcode, .mask = key, .len = payload.len }).encode(&header_buffer);
    @memcpy(buffer[0..header.len], header);
    @memcpy(buffer[header.len..][0..payload.len], payload);
    wsframe.applyMask(key, buffer[header.len..][0..payload.len], 0);
    return header.len + payload.len;
}

test "packets sent along with the upgrade request" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null });
    defer f.stop();

    // A v1 client that doesn't wait for the 101: request, CONNECT and DATA in one write.
    const address: net.IpAddress = .{ .ip4 = .loopback(f.port()) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var bytes: [512]u8 = undefined;
    var n: usize = 0;
    const request = "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    @memcpy(bytes[0..request.len], request);
    n += request.len;
    var packet: [64]u8 = undefined;
    const echo_port = f.echo.listener.socket.address.getPort();
    n += clientFrame(bytes[n..], true, .binary, try (wisp.Packet{ .stream_id = 3, .payload = .{
        .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" },
    } }).encode(&packet));
    n += clientFrame(bytes[n..], true, .binary, try (wisp.Packet{ .stream_id = 3, .payload = .{ .data = "early" } }).encode(&packet));
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(bytes[0..n]);

    var c: Client = undefined;
    c.io = io;
    c.stream = stream;
    c.reader = stream.reader(io, &c.recv_buffer);
    const r = &c.reader.interface;
    try testing.expectEqualStrings("HTTP/1.1 101 Switching Protocols\r\n", try r.takeDelimiterInclusive('\n'));
    while (!std.mem.eql(u8, try r.takeDelimiterInclusive('\n'), "\r\n")) {}
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    try c.expectPacket(.{ .stream_id = 3, .payload = .{ .data = "early" } });
}

/// Accepts one connection, reads it to the end, then sends back what it read and closes.
fn answerAtEof(listener: *net.Server, io: Io) Io.Cancelable!void {
    const stream = listener.accept(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer stream.close(io);
    var buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var got: [256]u8 = undefined;
    var n: usize = 0;
    while (reader.interface.peekGreedy(1)) |bytes| {
        const k = @min(bytes.len, got.len - n);
        @memcpy(got[n..][0..k], bytes[0..k]);
        n += k;
        reader.interface.tossBuffered();
    } else |_| {}
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(got[0..n]) catch {};
}

/// The next packet that isn't a CONTINUE.
fn nextNotContinue(c: *Client) !wisp.Packet {
    while (true) {
        const p = (try c.receive()) orelse return error.ConnectionClosed;
        if (p.payload != .@"continue") return p;
    }
}

test "wasm-vm's extensions: half-close and ICMP echo, and without them" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    const icmp = server.detectIcmp();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null, .icmp = icmp });
    defer f.stop();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var eof = try loopback.listen(io, .{});
    defer eof.deinit(io);
    var eof_future = try io.concurrent(answerAtEof, .{ &eof, io });
    defer eof_future.cancel(io) catch {};

    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    defer c.close();
    const info = (try c.receive()).?;
    var server_half_close = false;
    var server_icmp: ?[]const u8 = null;
    var it: wisp.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    while (try it.next()) |ext| switch (ext.id) {
        .half_close => server_half_close = true,
        .icmp => server_icmp = ext.payload,
        else => {},
    };
    try testing.expect(server_half_close);
    if (icmp.families() == 0) {
        try testing.expectEqual(null, server_icmp);
    } else {
        try testing.expectEqualSlices(u8, &.{icmp.families()}, server_icmp.?);
    }
    var exts: [32]u8 = undefined;
    var n = try wisp.putExtension(&exts, 0, .udp, "");
    n = try wisp.putExtension(&exts, n, .stream_confirmation, "");
    n = try wisp.putExtension(&exts, n, .half_close, "");
    n = try wisp.putExtension(&exts, n, .icmp, "");
    try c.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });

    // A destination that answers only once it sees the end: DATA, SHUTDOWN (DATA after it is
    // dropped), then the answer and the destination's close.
    try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = eof.socket.address.getPort(), .hostname = "127.0.0.1" } } });
    try c.send(.{ .stream_id = 1, .payload = .{ .data = "hello" } });
    try c.send(.{ .stream_id = 1, .payload = .shutdown });
    try c.send(.{ .stream_id = 1, .payload = .{ .data = "dropped" } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .data = "hello" } }, try nextNotContinue(&c));
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .close = .voluntary } }, try nextNotContinue(&c));

    // ICMP: blocked like any address; an echo there and back for each family the server can
    // ping (and only echo requests go out).
    try c.send(.{ .stream_id = 2, .payload = .{ .connect = .{ .stream_type = .icmp, .port = 0, .hostname = "10.0.0.1" } } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 2, .payload = .{ .close = if (icmp.families() == 0) .invalid_info else .blocked } }, try nextNotContinue(&c));
    for ([_]struct { server.IcmpSocket, []const u8, u8, u8 }{ .{ icmp.ipv4, "127.0.0.1", 8, 0 }, .{ icmp.ipv6, "::1", 128, 129 } }, 3..) |case, id| {
        if (case[0] == .none) continue;
        const stream_id: u32 = @intCast(id);
        try c.send(.{ .stream_id = stream_id, .payload = .{ .connect = .{ .stream_type = .icmp, .port = 0, .hostname = case[1] } } });
        try c.send(.{ .stream_id = stream_id, .payload = .{ .data = &.{ 3, 0, 0, 0, 0, 0, 0, 9 } } });
        try c.send(.{ .stream_id = stream_id, .payload = .{ .data = &.{ case[2], 0, 0, 0, 0x12, 0x34, 0, 5, 'w', 'v' } } });
        const p = try nextNotContinue(&c);
        try testing.expectEqual(stream_id, p.stream_id);
        const reply = p.payload.data;
        try testing.expectEqual(10, reply.len);
        try testing.expectEqual(case[3], reply[0]);
        try testing.expectEqualSlices(u8, &.{ 0, 5, 'w', 'v' }, reply[6..]);
    }

    // A client without the extensions: SHUTDOWN is ignored, ICMP streams refused.
    var plain: Client = undefined;
    try testing.expectEqual(101, try plain.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    defer plain.close();
    _ = (try plain.receive()).?;
    n = try wisp.putExtension(&exts, 0, .stream_confirmation, "");
    try plain.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
    try plain.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    const echo_port = f.echo.listener.socket.address.getPort();
    try plain.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });
    try plain.send(.{ .stream_id = 1, .payload = .shutdown });
    try plain.send(.{ .stream_id = 1, .payload = .{ .data = "still open" } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .data = "still open" } }, try nextNotContinue(&plain));
    try plain.send(.{ .stream_id = 2, .payload = .{ .connect = .{ .stream_type = .icmp, .port = 0, .hostname = "127.0.0.1" } } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 2, .payload = .{ .close = .invalid_info } }, try nextNotContinue(&plain));
}

/// What `sendThenRead`'s destination read after its own end.
const AfterEnd = struct {
    got: [256]u8 = undefined,
    len: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn isDone(a: *AfterEnd) bool {
        return a.done.load(.acquire);
    }
};

/// Accepts one connection, sends "hello" and shuts its sending side down, then reads to the end.
fn sendThenRead(listener: *net.Server, io: Io, result: *AfterEnd) Io.Cancelable!void {
    defer result.done.store(true, .release);
    const stream = listener.accept(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll("hello") catch return;
    stream.shutdown(io, .send) catch return;
    var buffer: [256]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    while (reader.interface.peekGreedy(1)) |bytes| {
        const k = @min(bytes.len, result.got.len - result.len);
        @memcpy(result.got[result.len..][0..k], bytes[0..k]);
        result.len += k;
        reader.interface.tossBuffered();
    } else |_| {}
}

/// A v2 client listing the extensions in `ids` (and UDP and stream confirmation).
fn handshake(c: *Client, io: Io, port: u16, ids: []const wisp.ExtensionId) !void {
    try testing.expectEqual(101, try c.connect(io, port, "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    _ = (try c.receive()).?;
    var exts: [64]u8 = undefined;
    var n = try wisp.putExtension(&exts, 0, .udp, "");
    n = try wisp.putExtension(&exts, n, .stream_confirmation, "");
    for (ids) |id| n = try wisp.putExtension(&exts, n, id, "");
    try c.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
}

test "wasm-vm's extensions: downlink half-close and ICMP errors" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null });
    defer f.stop();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };

    // The server lists both.
    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    const info = (try c.receive()).?;
    var listed: [2]bool = .{ false, false };
    var it: wisp.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    while (try it.next()) |ext| switch (ext.id) {
        .downlink_half_close => listed[0] = true,
        .icmp_errors => listed[1] = true,
        else => {},
    };
    try testing.expectEqual([2]bool{ true, true }, listed);
    c.close();

    // A destination that sends, ends its side and then waits for the client's data: DATA, then
    // SHUTDOWN, and the stream stays open for the client's DATA. The client's SHUTDOWN ends it.
    for ([_]bool{ true, false }) |uplink_shutdown| {
        var dest = try loopback.listen(io, .{});
        defer dest.deinit(io);
        var after: AfterEnd = .{};
        var dest_future = try io.concurrent(sendThenRead, .{ &dest, io, &after });
        defer dest_future.cancel(io) catch {};
        try handshake(&c, io, f.port(), &.{ .half_close, .downlink_half_close });
        defer c.close();
        try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = dest.socket.address.getPort(), .hostname = "127.0.0.1" } } });
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .data = "hello" } }, try nextNotContinue(&c));
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .shutdown }, try nextNotContinue(&c));
        try c.send(.{ .stream_id = 1, .payload = .{ .data = "after " } });
        try c.send(.{ .stream_id = 1, .payload = .{ .data = "the end" } });
        if (uplink_shutdown) {
            // Both sides are done: the server ends the stream.
            try c.send(.{ .stream_id = 1, .payload = .shutdown });
            try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .close = .voluntary } }, try nextNotContinue(&c));
        } else {
            // The client closes it: what it sent still goes out first.
            try c.send(.{ .stream_id = 1, .payload = .{ .close = .voluntary } });
        }
        try eventually(io, &after, AfterEnd.isDone);
        try testing.expectEqualStrings("after the end", after.got[0..after.len]);
    }

    // Without the downlink half-close the destination's end closes the stream, as before.
    {
        var dest = try loopback.listen(io, .{});
        defer dest.deinit(io);
        var after: AfterEnd = .{};
        var dest_future = try io.concurrent(sendThenRead, .{ &dest, io, &after });
        defer dest_future.cancel(io) catch {};
        try handshake(&c, io, f.port(), &.{.half_close});
        defer c.close();
        try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = dest.socket.address.getPort(), .hostname = "127.0.0.1" } } });
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .data = "hello" } }, try nextNotContinue(&c));
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .close = .voluntary } }, try nextNotContinue(&c));
    }

    // ICMP errors: a UDP datagram to a closed port gets a port unreachable from the host (with
    // the start of the datagram), over IPv4 and IPv6, and the stream stays open. HOP_LIMIT is
    // taken (no answer).
    try handshake(&c, io, f.port(), &.{.icmp_errors});
    defer c.close();
    const cases = [_]struct { net.IpAddress, []const u8, []const u8, u8, u8 }{
        .{ loopback, "127.0.0.1", &.{ 127, 0, 0, 1 }, 3, 3 },
        .{ .{ .ip6 = .loopback(0) }, "::1", &(net.Ip6Address.loopback(0).bytes), 1, 4 },
    };
    for (cases, 1..) |case, id| {
        // A port nobody listens on (bound and closed again).
        const closed = try case[0].bind(io, .{ .mode = .dgram });
        const port = closed.address.getPort();
        closed.close(io);
        const stream_id: u32 = @intCast(id);
        try c.send(.{ .stream_id = stream_id, .payload = .{ .connect = .{ .stream_type = .udp, .port = port, .hostname = case[1] } } });
        try c.send(.{ .stream_id = stream_id, .payload = .{ .hop_limit = 5 } });
        for (0..2) |_| {
            try c.send(.{ .stream_id = stream_id, .payload = .{ .data = "probe-datagram" } });
            const p = try nextNotContinue(&c);
            try testing.expectEqual(stream_id, p.stream_id);
            const e = p.payload.icmp_error;
            try testing.expectEqual(case[3], e.icmp_type);
            try testing.expectEqual(case[4], e.code);
            try testing.expectEqualSlices(u8, case[2], e.from);
            try testing.expectEqualStrings("probe-da", e.original);
        }
    }

    // A client without the extension gets no errors: the stream just stays.
    var plain: Client = undefined;
    try handshake(&plain, io, f.port(), &.{});
    defer plain.close();
    const closed = try loopback.bind(io, .{ .mode = .dgram });
    const port = closed.address.getPort();
    closed.close(io);
    try plain.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .udp, .port = port, .hostname = "127.0.0.1" } } });
    try plain.send(.{ .stream_id = 1, .payload = .{ .data = "probe" } });
    try plain.send(.{ .stream_id = 1, .payload = .{ .hop_limit = 5 } });
    try plain.send(.{ .stream_id = 1, .payload = .{ .data = "probe" } });
    const echo_port = f.echo.listener.socket.address.getPort();
    try plain.send(.{ .stream_id = 2, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });
    try plain.send(.{ .stream_id = 2, .payload = .{ .data = "next" } });
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 2, .payload = .{ .data = "next" } }, try nextNotContinue(&plain));
}

/// Accepts one connection and sends `len` bytes (i * 7 for byte i), then closes it.
fn sendMany(listener: *net.Server, io: Io, len: usize) Io.Cancelable!void {
    const stream = listener.accept(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    var buffer: [4096]u8 = undefined;
    var sent: usize = 0;
    while (sent < len) {
        const n = @min(buffer.len, len - sent);
        for (buffer[0..n], sent..) |*b, i| b.* = @truncate(i * 7);
        writer.interface.writeAll(buffer[0..n]) catch return;
        sent += n;
    }
}

test "wasm-vm's extensions: downlink flow control (CREDIT)" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null });
    defer f.stop();
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    const window = wisp.min_downlink_window;
    const total = 3 * window;

    var dest = try loopback.listen(io, .{});
    defer dest.deinit(io);
    var dest_future = try io.concurrent(sendMany, .{ &dest, io, total });
    defer dest_future.cancel(io) catch {};

    // The server lists it; the client takes it with a window of 64 KiB.
    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    defer c.close();
    const info = (try c.receive()).?;
    var listed = false;
    var it: wisp.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    while (try it.next()) |ext| listed = listed or ext.id == .downlink_credit;
    try testing.expect(listed);
    var exts: [64]u8 = undefined;
    var n = try wisp.putExtension(&exts, 0, .stream_confirmation, "");
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, window, .little);
    n = try wisp.putExtension(&exts, n, .downlink_credit, &w);
    try c.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
    try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = dest.socket.address.getPort(), .hostname = "127.0.0.1" } } });
    const echo_port = f.echo.listener.socket.address.getPort();
    try c.send(.{ .stream_id = 2, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });

    // The window, then nothing more from the stream until a CREDIT: an echo on another stream
    // comes back first. A CREDIT of 1000 lets exactly 1000 more through; one for the rest, all
    // of it and the CLOSE.
    var got: usize = 0;
    for ([_]usize{ window, window + 1000, total }, 0..) |until, round| {
        if (round == 1) try c.send(.{ .stream_id = 1, .payload = .{ .credit = 1000 } });
        if (round == 2) try c.send(.{ .stream_id = 1, .payload = .{ .credit = total } });
        while (got < until) {
            const p = try nextNotContinue(&c);
            try testing.expectEqual(1, p.stream_id);
            for (p.payload.data, got..) |b, i| try testing.expectEqual(@as(u8, @truncate(i * 7)), b);
            got += p.payload.data.len;
        }
        try testing.expectEqual(until, got);
        if (round == 2) break;
        try c.send(.{ .stream_id = 2, .payload = .{ .data = "ping" } });
        try testing.expectEqualDeep(wisp.Packet{ .stream_id = 2, .payload = .{ .data = "ping" } }, try nextNotContinue(&c));
    }
    try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .close = .voluntary } }, try nextNotContinue(&c));
}

test "wasm-vm's extensions: TCP ICMP errors (CONNECT_HOP_LIMIT), the policy and the probe limit" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var f: Fixture = undefined;
    try f.start(io, .{ .token = null, .probe_rate = 1 });
    defer f.stop();
    const echo_port = f.echo.listener.socket.address.getPort();

    // The server lists it.
    var c: Client = undefined;
    try testing.expectEqual(101, try c.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    const info = (try c.receive()).?;
    var listed = false;
    var it: wisp.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    while (try it.next()) |ext| listed = listed or ext.id == .tcp_icmp_errors;
    try testing.expect(listed);
    c.close();

    try handshake(&c, io, f.port(), &.{.tcp_icmp_errors});
    defer c.close();
    const probe = struct {
        fn connect(id: u32, host: []const u8, port: u16) wisp.Packet {
            return .{ .stream_id = id, .payload = .{ .connect_hop_limit = .{ .hop_limit = 5, .connect = .{ .stream_type = .tcp, .port = port, .hostname = host } } } };
        }
    };
    // A probe that reaches its destination is a TCP stream like any other.
    try c.send(probe.connect(1, "127.0.0.1", echo_port));
    try c.expectPacket(.{ .stream_id = 1, .payload = .{ .@"continue" = 128 } });
    try c.send(.{ .stream_id = 1, .payload = .{ .data = "ttl" } });
    try c.expectPacket(.{ .stream_id = 1, .payload = .{ .data = "ttl" } });
    try c.send(.{ .stream_id = 1, .payload = .{ .close = .voluntary } });
    // A refused port: the CLOSE, no ICMP error (an RST isn't one).
    const closed = try (net.IpAddress{ .ip6 = .loopback(0) }).listen(io, .{});
    const closed_port = closed.socket.address.getPort();
    var dead = closed;
    dead.deinit(io);
    try c.send(probe.connect(2, "::1", closed_port));
    try c.expectPacket(.{ .stream_id = 2, .payload = .{ .close = .connection_refused } });
    // The egress policy, as for every stream; only TCP.
    try c.send(probe.connect(3, "10.0.0.1", 80));
    try c.expectPacket(.{ .stream_id = 3, .payload = .{ .close = .blocked } });
    try c.send(.{ .stream_id = 4, .payload = .{ .connect_hop_limit = .{ .hop_limit = 5, .connect = .{ .stream_type = .udp, .port = 53, .hostname = "127.0.0.1" } } } });
    try c.expectPacket(.{ .stream_id = 4, .payload = .{ .close = .invalid_info } });
    // 1 a second, 4 s' worth at once: three so far (not the UDP one), one more, then no more.
    for (5..7) |id| try c.send(probe.connect(@intCast(id), "10.0.0.1", 80));
    try c.expectPacket(.{ .stream_id = 5, .payload = .{ .close = .blocked } });
    try c.expectPacket(.{ .stream_id = 6, .payload = .{ .close = .throttled } });
    // Plain CONNECTs aren't counted.
    try c.send(.{ .stream_id = 8, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });
    try c.expectPacket(.{ .stream_id = 8, .payload = .{ .@"continue" = 128 } });

    // A client without the extension can't send one.
    var plain: Client = undefined;
    try handshake(&plain, io, f.port(), &.{});
    defer plain.close();
    try plain.send(probe.connect(1, "127.0.0.1", echo_port));
    try plain.expectPacket(.{ .stream_id = 1, .payload = .{ .close = .invalid_info } });
}

test "the probe limit: a rate, bursts of 4 s' worth" {
    const s = std.time.ns_per_s;
    var l: server.ProbeLimiter = .init(4, 0);
    for (0..16) |_| try testing.expect(l.take(0));
    try testing.expect(!l.take(0));
    try testing.expect(!l.take(s / 8));
    try testing.expect(l.take(s / 4));
    try testing.expect(!l.take(s / 4));
    // Saved up again, no more than 16.
    var n: usize = 0;
    while (l.take(100 * s)) n += 1;
    try testing.expectEqual(16, n);
    var unlimited: server.ProbeLimiter = .init(0, 0);
    for (0..1000) |_| try testing.expect(unlimited.take(0));
}

/// A port that is this test's until `deinit`: bound, so that no other program gets it, but nobody
/// listens there. (Only given back, another test's server could have it a moment later.) Who
/// listens there has to set SO_REUSEADDR, as the server does.
const Reserved = struct {
    fd: linux.fd_t,
    address: net.IpAddress,

    fn init() !Reserved {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        var storage: Io.Threaded.PosixAddress = undefined;
        var len = Io.Threaded.addressToPosix(&.{ .ip4 = .loopback(0) }, &storage);
        if (linux.errno(linux.bind(fd, &storage.any, len)) != .SUCCESS) return error.AddressInUse;
        if (linux.errno(linux.getsockname(fd, &storage.any, &len)) != .SUCCESS) return error.Unexpected;
        // (Only now: with it before, the system could give a port that another one reserved.)
        const one: c_int = 1;
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(c_int))) != .SUCCESS) return error.Unexpected;
        return .{ .fd = fd, .address = Io.Threaded.addressFromPosix(&storage) };
    }

    fn deinit(r: Reserved) void {
        _ = linux.close(r.fd);
    }
};

/// Asks for `port` and gives what the server says.
fn askFor(c: *Client, port: u16) !wisp.Listening {
    try c.send(.{ .stream_id = 0, .payload = .{ .listen = port } });
    const p = (try c.receive()) orelse return error.ConnectionClosed;
    try testing.expectEqual(0, p.stream_id);
    try testing.expectEqual(port, p.payload.listening.port);
    return p.payload.listening;
}

/// The next packet, which must be an ACCEPT on `port`: its stream.
fn cameIn(c: *Client, port: u16) !u32 {
    const p = (try c.receive()) orelse return error.ConnectionClosed;
    try testing.expectEqual(port, p.payload.accept.port);
    try testing.expect(p.payload.accept.window > 0);
    try testing.expect(std.mem.startsWith(u8, p.payload.accept.from, "127.0.0.1:"));
    try testing.expect(p.stream_id & wisp.inbound_bit != 0 and p.stream_id <= wisp.max_accept_id);
    return p.stream_id;
}

/// What reading from a peer's connection ends with: 0 for the end, or the error.
fn endOf(stream: net.Stream, io: Io) !usize {
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var n: usize = 0;
    while (true) {
        const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return n,
            error.ReadFailed => return reader.err.?,
        };
        n += bytes.len;
        reader.interface.tossBuffered();
    }
}

test "wasm-vm's extensions: published ports, for one client at a time" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    const reserved = try Reserved.init();
    defer reserved.deinit();
    const address = reserved.address;
    const port = address.getPort();
    var f: Fixture = undefined;
    // (No rule allows the published address: the egress policy has no say in what comes in.)
    try f.start(io, .{ .token = token, .publish = &.{address} });
    defer f.stop();
    const headers = "Sec-WebSocket-Protocol: wisp-v2, wisp-token." ++ token ++ "\r\n";

    // Without the token there is nobody to ask.
    var stranger: Client = undefined;
    try testing.expectEqual(401, try stranger.connect(io, f.port(), "/", "Sec-WebSocket-Protocol: wisp-v2\r\n"));
    stranger.close();

    var clients: [2]Client = undefined;
    for (&clients) |*c| {
        try testing.expectEqual(101, try c.connect(io, f.port(), "/", headers));
        var it: wisp.ExtensionIterator = .{ .bytes = (try c.receive()).?.payload.info.extensions };
        var listed = false;
        while (try it.next()) |ext| listed = listed or ext.id == .publish;
        try testing.expect(listed);
        var exts: [8]u8 = undefined;
        const n = try wisp.putExtension(&exts, 0, .publish, "");
        try c.send(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } });
        try c.expectPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } });
    }
    const a = &clients[0];
    const b = &clients[1];
    defer b.close();

    // Nobody asked yet, and what isn't published isn't to be had: the port next to it, the server's own.
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    try testing.expectEqual(.blocked, (try askFor(a, port ^ 1)).reason);
    try testing.expectEqual(.blocked, (try askFor(a, f.port())).reason);
    try testing.expectEqual(.blocked, (try askFor(a, 0)).reason);

    for (0..2) |_| { // (asked again, it's still this client's)
        const got = try askFor(a, port);
        try testing.expectEqual(wisp.Listening.listens, got.reason);
        var text: [32]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&text, "{f}", .{address}), got.text);
    }
    try testing.expectEqual(.port_taken, (try askFor(b, port)).reason);

    // A connection: data and the ends both ways, without the half-close extensions.
    {
        const peer = try address.connect(io, .{ .mode = .stream });
        defer peer.close(io);
        const id = try cameIn(a, port);
        var writer = peer.writer(io, &.{});
        try writer.interface.writeAll("hello");
        try a.expectPacket(.{ .stream_id = id, .payload = .{ .data = "hello" } });
        try a.send(.{ .stream_id = id, .payload = .{ .@"continue" = wisp.inbound_window } });
        try peer.shutdown(io, .send);
        try a.expectPacket(.{ .stream_id = id, .payload = .shutdown });
        try a.send(.{ .stream_id = id, .payload = .{ .data = "good" } });
        try a.send(.{ .stream_id = id, .payload = .{ .data = "bye" } });
        try a.send(.{ .stream_id = id, .payload = .shutdown });
        try testing.expectEqual(7, try endOf(peer, io));
        try a.expectPacket(.{ .stream_id = id, .payload = .{ .close = .voluntary } });
    }
    // One the guest refuses is reset, and so is one that is open when the client goes.
    {
        const peer = try address.connect(io, .{ .mode = .stream });
        defer peer.close(io);
        try a.send(.{ .stream_id = try cameIn(a, port), .payload = .{ .close = .connection_refused } });
        try testing.expectError(error.ConnectionResetByPeer, endOf(peer, io));
    }
    const left = try address.connect(io, .{ .mode = .stream });
    defer left.close(io);
    _ = try cameIn(a, port);
    a.close();
    try testing.expectError(error.ConnectionResetByPeer, endOf(left, io));

    // The port is free with its client's connection.
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    try testing.expectEqual(wisp.Listening.listens, (try askFor(b, port)).reason);
}

test "published ports: what comes from outside is bounded" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .stack_size = server.stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    const reserved = try Reserved.init();
    defer reserved.deinit();
    const address = reserved.address;
    const other = try Reserved.init();
    defer other.deinit();
    const busy = other.address;
    const port = address.getPort();
    var f: Fixture = undefined;
    try f.start(io, .{
        .token = null,
        .publish = &.{ address, busy },
        .max_inbound = 2,
        .session_buffer = 256 << 10,
        .inbound_silent_timeout = .fromMilliseconds(700),
    });
    defer f.stop();
    var c: Client = undefined;
    try handshake(&c, io, f.port(), &.{.publish});
    defer c.close();
    // Another program has the port.
    var program = try busy.listen(io, .{ .reuse_address = true });
    defer program.deinit(io);
    try testing.expectEqual(.listen_failed, (try askFor(&c, busy.getPort())).reason);
    try testing.expectEqual(wisp.Listening.listens, (try askFor(&c, port)).reason);

    // One that floods and one that takes nothing; the third is one too many.
    const flood = try address.connect(io, .{ .mode = .stream });
    defer flood.close(io);
    const flood_id = try cameIn(&c, port);
    const stuck = try address.connect(io, .{ .mode = .stream });
    var stuck_open = true;
    defer if (stuck_open) stuck.close(io);
    const stuck_id = try cameIn(&c, port);
    const third = try address.connect(io, .{ .mode = .stream });
    try testing.expectError(error.ConnectionResetByPeer, endOf(third, io));
    third.close(io);

    // The flood: the window, and no more until a CREDIT; the rest stays with the peer.
    var writing = try io.concurrent(struct {
        fn run(stream: net.Stream, io_: Io) void {
            const chunk: [16 << 10]u8 = @splat('x');
            var writer = stream.writer(io_, &.{});
            for (0..4 * wisp.inbound_window / chunk.len) |_| writer.interface.writeAll(&chunk) catch return;
        }
    }.run, .{ flood, io });
    defer writing.await(io);
    var got: usize = 0;
    while (got < wisp.inbound_window) {
        const p = (try c.receive()).?;
        try testing.expectEqual(flood_id, p.stream_id);
        got += p.payload.data.len;
    }
    try testing.expectEqual(wisp.inbound_window, got);

    // The one that takes nothing: what waits for it is more than the connection's own budget, and
    // the client's other streams go on all the same.
    const echo_port = f.echo.listener.socket.address.getPort();
    try c.send(.{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = echo_port, .hostname = "127.0.0.1" } } });
    try c.expectPacket(.{ .stream_id = 1, .payload = .{ .@"continue" = 128 } });
    const chunk: [64 << 10]u8 = @splat('y');
    var allowance: usize = 16;
    var sent: usize = 0;
    // (Until the server lets it have no more: the socket's buffers are full, and its own.)
    while (true) {
        while (allowance > 0) : (allowance -= 1) {
            try c.send(.{ .stream_id = stuck_id, .payload = .{ .data = &chunk } });
            sent += chunk.len;
        }
        try c.send(.{ .stream_id = 1, .payload = .{ .data = "ping" } });
        var ping = false;
        while (!ping) {
            const p = (try c.receive()).?;
            if (p.stream_id == stuck_id) allowance = p.payload.@"continue" else {
                try testing.expectEqualDeep(wisp.Packet{ .stream_id = 1, .payload = .{ .data = "ping" } }, p);
                ping = true;
            }
        }
        if (allowance == 0) break;
        try testing.expect(sent < 64 << 20);
    }
    // The client is done, the peer still takes nothing: it is reset, and its place is free.
    try c.send(.{ .stream_id = stuck_id, .payload = .{ .close = .voluntary } });
    try io.sleep(.fromMilliseconds(1800), .awake);
    try testing.expectError(error.ConnectionResetByPeer, endOf(stuck, io));
    stuck.close(io);
    stuck_open = false;
    // One that says nothing, and gets nothing, is reset after a while.
    const silent = try address.connect(io, .{ .mode = .stream });
    defer silent.close(io);
    const silent_id = try cameIn(&c, port);
    try testing.expectError(error.ConnectionResetByPeer, endOf(silent, io));
    try c.expectPacket(.{ .stream_id = silent_id, .payload = .{ .close = .data_timeout } });

    // A CREDIT lets the flood go on; a client that sends without a window is cut off.
    try c.send(.{ .stream_id = flood_id, .payload = .{ .credit = 1000 } });
    var more: usize = 0;
    while (more < 1000) more += (try c.receive()).?.payload.data.len;
    try testing.expectEqual(1000, more);
    for (0..400) |_| c.send(.{ .stream_id = flood_id, .payload = .{ .data = &chunk } }) catch break;
    while (true) {
        const p = (try c.receive()).?;
        if (p.payload == .close) {
            try testing.expectEqualDeep(wisp.Packet{ .stream_id = flood_id, .payload = .{ .close = .throttled } }, p);
            break;
        }
    }
}
