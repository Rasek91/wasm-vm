//! The server side of RFC 6455 on top of `std.http.Server`: checking an upgrade request,
//! answering it, then reading messages (reassembling fragments, answering pings and the close
//! handshake) and writing them from several tasks at once.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const frame = @import("frame.zig");

pub const Opcode = frame.Opcode;
pub const CloseCode = frame.CloseCode;

/// What an upgrade request lacks, and the HTTP status to answer it with.
pub const UpgradeError = error{
    /// Not a WebSocket upgrade at all (426 Upgrade Required).
    NotUpgrade,
    /// An upgrade with a missing or malformed field (400 Bad Request).
    BadUpgrade,
    /// A version other than 13 (426 with `Sec-WebSocket-Version: 13`).
    UnsupportedVersion,
};

pub fn status(err: UpgradeError) http.Status {
    return switch (err) {
        error.NotUpgrade, error.UnsupportedVersion => .upgrade_required,
        error.BadUpgrade => .bad_request,
    };
}

/// The fields of an upgrade request that matter, borrowed from the request head.
pub const Upgrade = struct {
    /// The request target without the query.
    path: []const u8,
    /// The query, without `?`, or empty.
    query: []const u8,
    key: []const u8,
    origin: ?[]const u8,
    /// `Sec-WebSocket-Protocol`, as sent (comma-separated; see `ProtocolIterator`).
    protocols: ?[]const u8,
    authorization: ?[]const u8,

    /// Checks `request` for a valid WebSocket upgrade (RFC 6455 4.2.1).
    pub fn parse(request: *const http.Server.Request) UpgradeError!Upgrade {
        const head = &request.head;
        const target = head.target;
        const q = std.mem.findScalar(u8, target, '?');
        var u: Upgrade = .{
            .path = target[0 .. q orelse target.len],
            .query = if (q) |i| target[i + 1 ..] else "",
            .key = "",
            .origin = null,
            .protocols = null,
            .authorization = null,
        };
        var upgrade = false;
        var connection_upgrade = false;
        var key: ?[]const u8 = null;
        var version: ?[]const u8 = null;
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) {
                upgrade = hasToken(h.value, "websocket");
            } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
                connection_upgrade = connection_upgrade or hasToken(h.value, "upgrade");
            } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) {
                key = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-version")) {
                version = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                u.origin = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-protocol")) {
                u.protocols = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                u.authorization = h.value;
            }
        }
        if (!upgrade or !connection_upgrade) return error.NotUpgrade;
        if (head.method != .GET or head.version != .@"HTTP/1.1") return error.BadUpgrade;
        if (head.content_length != null or head.transfer_encoding != .none) return error.BadUpgrade;
        if (!std.mem.eql(u8, version orelse return error.BadUpgrade, "13")) return error.UnsupportedVersion;
        u.key = key orelse return error.BadUpgrade;
        if (!frame.validKey(u.key)) return error.BadUpgrade;
        return u;
    }

    /// The value of the query parameter `name` (not percent-decoded), if present.
    pub fn queryParam(u: *const Upgrade, name: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, u.query, '&');
        while (it.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
        }
        return null;
    }

    pub fn protocolIterator(u: *const Upgrade) ProtocolIterator {
        return .{ .it = std.mem.splitScalar(u8, u.protocols orelse "", ',') };
    }
};

/// The subprotocols a client offered, trimmed, empty entries skipped.
pub const ProtocolIterator = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    pub fn next(p: *ProtocolIterator) ?[]const u8 {
        while (p.it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len != 0) return name;
        }
        return null;
    }
};

/// Whether a comma-separated header value contains `token` (case-insensitive).
fn hasToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, raw, " \t"), token)) return true;
    }
    return false;
}

/// Writes the 101 response that completes the handshake (not flushed). `protocol` must be one the
/// client offered.
pub fn writeAccept(out: *Io.Writer, key: []const u8, protocol: ?[]const u8) Io.Writer.Error!void {
    try out.writeAll("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: ");
    try out.writeAll(&frame.acceptKey(key));
    if (protocol) |p| try out.print("\r\nsec-websocket-protocol: {s}", .{p});
    try out.writeAll("\r\n\r\n");
}

/// One accepted WebSocket. One task reads (`readMessage`); any task may write (`writeMessage`,
/// `ping`, `close`), whole frames at a time under a lock.
pub const Conn = struct {
    io: Io,
    in: *Io.Reader,
    out: *Io.Writer,
    assembler: frame.Assembler,
    /// Holds the message being reassembled, `max_message` bytes.
    message: []u8,
    write_lock: Io.Mutex = .init,
    /// Set once a close frame went out; nothing may follow it.
    close_sent: bool = false,
    /// When the last frame arrived (awake clock, ns), for keepalive timeouts.
    last_receive: std.atomic.Value(i64),

    pub fn init(io: Io, in: *Io.Reader, out: *Io.Writer, message_buffer: []u8) Conn {
        return .{
            .io = io,
            .in = in,
            .out = out,
            .assembler = .{ .max_message = message_buffer.len },
            .message = message_buffer,
            .last_receive = .init(now(io)),
        };
    }

    pub const ReadError = error{
        /// The peer broke the protocol; the close code says how. A close frame was sent.
        Protocol,
        /// The peer closed the connection, or the transport failed.
        Closed,
    } || Io.Cancelable;

    pub const Message = struct { opcode: Opcode, data: []u8 };

    /// Reads the next text or binary message, answering control frames on the way. Returns null
    /// after the close handshake. The data is valid until the next call.
    pub fn readMessage(c: *Conn) ReadError!?Message {
        while (true) {
            const first = c.in.peekArray(2) catch return error.Closed;
            const n = frame.headerLen(first.*);
            const bytes = c.in.peek(n) catch return error.Closed;
            const h, _ = (frame.decodeHeader(bytes) catch return c.fail(.protocol_error)).?;
            c.in.toss(n);
            c.last_receive.store(now(c.io), .monotonic);
            // Clients mask everything (RFC 6455 5.1).
            const key = h.mask orelse return c.fail(.protocol_error);
            switch (c.assembler.frame(h) catch |err| return c.fail(switch (err) {
                error.MessageTooBig => .message_too_big,
                else => .protocol_error,
            })) {
                .control => {
                    var payload_buffer: [frame.max_control_len]u8 = undefined;
                    const payload = payload_buffer[0..@intCast(h.len)];
                    c.in.readSliceAll(payload) catch return error.Closed;
                    frame.applyMask(key, payload, 0);
                    switch (h.opcode) {
                        .ping => c.writeMessage(.pong, &.{payload}) catch return error.Closed,
                        .pong => {},
                        .close => {
                            const status_frame = frame.decodeClose(payload) catch return c.fail(.protocol_error);
                            // Echo the status, then the server closes the TCP connection.
                            c.close(status_frame.code orelse .normal, "");
                            return null;
                        },
                        else => unreachable,
                    }
                },
                .data => |d| {
                    const start: usize = @intCast(d.offset);
                    const payload = c.message[start..][0..@intCast(h.len)];
                    c.in.readSliceAll(payload) catch return error.Closed;
                    frame.applyMask(key, payload, 0);
                    if (!d.last) continue;
                    const data = c.message[0 .. start + payload.len];
                    if (d.opcode == .text and !std.unicode.utf8ValidateSlice(data)) return c.fail(.invalid_payload);
                    return .{ .opcode = d.opcode, .data = data };
                },
            }
        }
    }

    /// Sends a close frame with `code` and reports the protocol error.
    fn fail(c: *Conn, code: CloseCode) ReadError {
        c.close(code, "");
        return error.Protocol;
    }

    pub const WriteError = error{ WriteFailed, Closed };

    /// Writes one unfragmented message made of `parts`.
    pub fn writeMessage(c: *Conn, opcode: Opcode, parts: []const []const u8) WriteError!void {
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        return c.writeFrameLocked(opcode, parts);
    }

    /// Takes the write lock for several `writeFrameLocked` calls, so other writers can check a
    /// condition and write atomically with respect to each other.
    pub fn lock(c: *Conn) void {
        c.write_lock.lockUncancelable(c.io);
    }

    pub fn unlock(c: *Conn) void {
        c.write_lock.unlock(c.io);
    }

    /// Writes one frame; the caller holds the write lock.
    pub fn writeFrameLocked(c: *Conn, opcode: Opcode, parts: []const []const u8) WriteError!void {
        if (c.close_sent) return error.Closed;
        var len: u64 = 0;
        for (parts) |p| len += p.len;
        var header_buffer: [frame.max_header_len]u8 = undefined;
        const header = (frame.Header{ .opcode = opcode, .len = len }).encode(&header_buffer);
        c.out.writeAll(header) catch return error.WriteFailed;
        for (parts) |p| c.out.writeAll(p) catch return error.WriteFailed;
        c.out.flush() catch return error.WriteFailed;
    }

    /// Sends a ping unless another task is writing (a busy writer shows the connection is in use
    /// anyway). Returns false if the connection is closed.
    pub fn ping(c: *Conn) bool {
        if (!c.write_lock.tryLock()) return true;
        defer c.write_lock.unlock(c.io);
        c.writeFrameLocked(.ping, &.{}) catch return false;
        return true;
    }

    /// Sends a close frame, once. Errors are ignored: the connection is going away either way.
    pub fn close(c: *Conn, code: CloseCode, reason: []const u8) void {
        c.write_lock.lockUncancelable(c.io);
        defer c.write_lock.unlock(c.io);
        if (c.close_sent) return;
        var buffer: [frame.max_control_len]u8 = undefined;
        c.writeFrameLocked(.close, &.{frame.encodeClose(code, reason, &buffer)}) catch {};
        c.close_sent = true;
    }

    /// Nanoseconds since the last frame arrived.
    pub fn idle(c: *const Conn) i64 {
        return now(c.io) - c.last_receive.load(.monotonic);
    }
};

fn now(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).toNanoseconds());
}

const testing = std.testing;

/// Parses a request head the way `http.Server` would hand it over.
fn testUpgrade(head: []const u8) UpgradeError!Upgrade {
    var in: Io.Reader = .fixed(head);
    var out_buffer: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var server: http.Server = .init(&in, &out);
    const request = server.receiveHead() catch return error.BadUpgrade;
    // `Upgrade` borrows from the input, which outlives this call.
    return Upgrade.parse(&request);
}

test "upgrade requests" {
    const u = try testUpgrade("GET /wisp/?token=abc&x=1 HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: https://example.com\r\n" ++
        "Sec-WebSocket-Protocol: wisp-v2, wisp-token.s3cret\r\nAuthorization: Bearer xyz\r\n\r\n");
    try testing.expectEqualStrings("/wisp/", u.path);
    try testing.expectEqualStrings("abc", u.queryParam("token").?);
    try testing.expectEqualStrings("1", u.queryParam("x").?);
    try testing.expectEqual(null, u.queryParam("y"));
    try testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", u.key);
    try testing.expectEqualStrings("https://example.com", u.origin.?);
    try testing.expectEqualStrings("Bearer xyz", u.authorization.?);
    var it = u.protocolIterator();
    try testing.expectEqualStrings("wisp-v2", it.next().?);
    try testing.expectEqualStrings("wisp-token.s3cret", it.next().?);
    try testing.expectEqual(null, it.next());

    const base = "Host: h\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
    const cases = [_]struct { []const u8, UpgradeError }{
        .{ "GET / HTTP/1.1\r\n" ++ base ++ "\r\n", error.NotUpgrade },
        .{ "GET / HTTP/1.1\r\n" ++ base ++ "Upgrade: h2c\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", error.NotUpgrade },
        .{ "GET / HTTP/1.1\r\n" ++ base ++ "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n\r\n", error.NotUpgrade },
        .{ "POST / HTTP/1.1\r\n" ++ base ++ "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", error.BadUpgrade },
        .{ "GET / HTTP/1.0\r\n" ++ base ++ "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", error.BadUpgrade },
        .{ "GET / HTTP/1.1\r\n" ++ base ++ "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n", error.BadUpgrade },
        .{ "GET / HTTP/1.1\r\n" ++ base ++ "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 8\r\n\r\n", error.UnsupportedVersion },
        .{ "GET / HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", error.BadUpgrade },
        .{ "GET / HTTP/1.1\r\nSec-WebSocket-Key: short\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", error.BadUpgrade },
    };
    for (cases) |case| try testing.expectError(case[1], testUpgrade(case[0]));
}

test writeAccept {
    var buffer: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    try writeAccept(&out, "dGhlIHNhbXBsZSBub25jZQ==", "wisp-v2");
    try testing.expectEqualStrings("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n" ++
        "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nsec-websocket-protocol: wisp-v2\r\n\r\n", out.buffered());
}

/// Builds a masked client frame.
fn clientFrame(buffer: []u8, fin: bool, opcode: Opcode, payload: []const u8) []u8 {
    const key: [4]u8 = .{ 0xa1, 0xb2, 0xc3, 0xd4 };
    var header_buffer: [frame.max_header_len]u8 = undefined;
    const header = (frame.Header{ .fin = fin, .opcode = opcode, .mask = key, .len = payload.len }).encode(&header_buffer);
    @memcpy(buffer[0..header.len], header);
    @memcpy(buffer[header.len..][0..payload.len], payload);
    frame.applyMask(key, buffer[header.len..][0..payload.len], 0);
    return buffer[0 .. header.len + payload.len];
}

test "reading messages" {
    var input: [512]u8 = undefined;
    var n: usize = 0;
    n += clientFrame(input[n..], false, .binary, "abc").len;
    n += clientFrame(input[n..], true, .ping, "p!").len;
    n += clientFrame(input[n..], true, .continuation, "def").len;
    n += clientFrame(input[n..], true, .text, "héllo").len;
    n += clientFrame(input[n..], true, .close, "\x03\xe8bye").len;

    var in: Io.Reader = .fixed(input[0..n]);
    var out_buffer: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var message_buffer: [16]u8 = undefined;
    var c: Conn = .init(testing.io, &in, &out, &message_buffer);

    const m1 = (try c.readMessage()).?;
    try testing.expectEqual(Opcode.binary, m1.opcode);
    try testing.expectEqualStrings("abcdef", m1.data);
    const m2 = (try c.readMessage()).?;
    try testing.expectEqual(Opcode.text, m2.opcode);
    try testing.expectEqualStrings("héllo", m2.data);
    try testing.expectEqual(null, try c.readMessage());
    // The pong, then the echoed close: unmasked server frames.
    try testing.expectEqualSlices(u8, "\x8a\x02p!\x88\x02\x03\xe8", out.buffered());
    try testing.expectError(error.Closed, c.writeMessage(.binary, &.{"late"}));
}

test "protocol errors close the connection" {
    const Case = struct { []const u8, []const u8 };
    var frames: [4][64]u8 = undefined;
    const cases = [_]Case{
        // Unmasked client frame.
        .{ "\x82\x01x", "\x88\x02\x03\xea" },
        // Too big for the 16-byte message buffer.
        .{ clientFrame(&frames[0], true, .binary, "0123456789abcdefg"), "\x88\x02\x03\xf1" },
        // Continuation without a message.
        .{ clientFrame(&frames[1], true, .continuation, "x"), "\x88\x02\x03\xea" },
        // Invalid UTF-8 in a text message.
        .{ clientFrame(&frames[2], true, .text, "\xff"), "\x88\x02\x03\xef" },
        // Invalid close code.
        .{ clientFrame(&frames[3], true, .close, "\x03\xed"), "\x88\x02\x03\xea" },
    };
    for (cases) |case| {
        var in: Io.Reader = .fixed(case[0]);
        var out_buffer: [64]u8 = undefined;
        var out: Io.Writer = .fixed(&out_buffer);
        var message_buffer: [16]u8 = undefined;
        var c: Conn = .init(testing.io, &in, &out, &message_buffer);
        try testing.expectError(error.Protocol, c.readMessage());
        try testing.expectEqualSlices(u8, case[1], out.buffered());
    }
    // A connection that ends mid-frame.
    var in: Io.Reader = .fixed("\x82\x81\x00");
    var out_buffer: [64]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var message_buffer: [16]u8 = undefined;
    var c: Conn = .init(testing.io, &in, &out, &message_buffer);
    try testing.expectError(error.Closed, c.readMessage());
}

test "writing messages" {
    var out_buffer: [70000]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    var in: Io.Reader = .fixed("");
    var c: Conn = .init(testing.io, &in, &out, &.{});
    try c.writeMessage(.binary, &.{ "\x02\x01\x00\x00\x00", "hi" });
    try testing.expectEqualSlices(u8, "\x82\x07\x02\x01\x00\x00\x00hi", out.buffered());
    out = .fixed(&out_buffer);
    const big: [65536]u8 = @splat('x');
    try c.writeMessage(.binary, &.{&big});
    try testing.expectEqualSlices(u8, "\x82\x7f\x00\x00\x00\x00\x00\x01\x00\x00", out.buffered()[0..10]);
    try testing.expectEqual(65546, out.buffered().len);
    out = .fixed(&out_buffer);
    c.close(.going_away, "");
    c.close(.normal, "");
    try testing.expectEqualSlices(u8, "\x88\x02\x03\xe9", out.buffered());
}
