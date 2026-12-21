//! The server side of RFC 6455 on top of `std.http.Server`: checking an upgrade request,
//! answering it, then reading messages (reassembling fragments, answering pings and the close
//! handshake) and queueing frames, on buffers an event loop fills and drains.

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

    /// The fields `parse` reads of any request, without checking it is an upgrade (`key` empty):
    /// the origin, the subprotocols and the authorization of a plain GET.
    pub fn fields(request: *const http.Server.Request) Upgrade {
        const target = request.head.target;
        const q = std.mem.findScalar(u8, target, '?');
        var u: Upgrade = .{
            .path = target[0 .. q orelse target.len],
            .query = if (q) |i| target[i + 1 ..] else "",
            .key = "",
            .origin = null,
            .protocols = null,
            .authorization = null,
        };
        var it = request.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                u.origin = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-protocol")) {
                u.protocols = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                u.authorization = h.value;
            }
        }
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

/// One accepted WebSocket, driven by an event loop: nothing here touches a socket. The caller puts
/// what arrives into `readBuffer` / `received`, takes messages with `next` (answering pings and
/// the close handshake on the way) and sends `pending` / `sent`. Writes queue whole frames.
pub const Conn = struct {
    gpa: std.mem.Allocator,
    assembler: frame.Assembler,
    /// Bytes from the peer; `in.items[in_start..]` are not consumed yet.
    in: std.ArrayList(u8) = .empty,
    in_start: usize = 0,
    /// The length of the frame starting at `in_start` once its header arrived, so that
    /// `readBuffer` makes room for all of it.
    want: usize = 0,
    /// The message `next` returned, until `consume`.
    held: ?Held = null,
    /// A fragmented message being reassembled.
    fragments: std.ArrayList(u8) = .empty,
    /// Bytes for the peer; `out.items[out_start..]` are not sent yet.
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    /// Set once a close frame went out; nothing may follow it.
    close_sent: bool = false,
    /// When the last frame header arrived (awake clock, ns), for keepalive timeouts.
    last_receive: i64,

    const Held = struct { message: Message, frame_len: usize };

    /// How much `readBuffer` offers at least.
    pub const read_size = 16 << 10;

    pub fn init(gpa: std.mem.Allocator, max_message: usize, t: i64) Conn {
        return .{ .gpa = gpa, .assembler = .{ .max_message = max_message }, .last_receive = t };
    }

    pub fn deinit(c: *Conn) void {
        c.in.deinit(c.gpa);
        c.fragments.deinit(c.gpa);
        c.out.deinit(c.gpa);
    }

    /// Room to read into, at least `read_size` bytes, more if a frame being received needs it.
    /// Not while a message is held.
    pub fn readBuffer(c: *Conn) error{OutOfMemory}![]u8 {
        std.debug.assert(c.held == null);
        if (c.in_start > 0) {
            const rest = c.in.items[c.in_start..];
            std.mem.copyForwards(u8, c.in.items[0..rest.len], rest);
            c.in.items.len = rest.len;
            c.in_start = 0;
        }
        const need = @max(read_size, c.want -| c.in.items.len);
        try c.in.ensureUnusedCapacity(c.gpa, need);
        return c.in.unusedCapacitySlice();
    }

    /// `n` bytes were read into `readBuffer`.
    pub fn received(c: *Conn, n: usize) void {
        c.in.items.len += n;
    }

    /// The bytes received and not consumed yet (the HTTP request before the upgrade).
    pub fn input(c: *const Conn) []u8 {
        return c.in.items[c.in_start..];
    }

    /// Consumes `n` bytes of `input` (the HTTP request head).
    pub fn discard(c: *Conn, n: usize) void {
        c.in_start += n;
    }

    pub const ReadError = error{
        /// The peer broke the protocol; the close code says how. A close frame was queued.
        Protocol,
        /// The peer closed the WebSocket; the close frame was answered.
        Closed,
        OutOfMemory,
    };

    pub const Message = struct { opcode: Opcode, data: []u8 };

    /// The next text or binary message, or null until more bytes arrive. Control frames are
    /// answered on the way. The message stays valid (and `next` returns it again) until `consume`.
    pub fn next(c: *Conn, t: i64) ReadError!?Message {
        if (c.held) |h| return h.message;
        while (true) {
            const bytes = c.in.items[c.in_start..];
            const h, const n = (frame.decodeHeader(bytes) catch return c.fail(.protocol_error)) orelse return null;
            c.last_receive = t;
            // Clients mask everything (RFC 6455 5.1).
            const key = h.mask orelse return c.fail(.protocol_error);
            // Refuse a message that can't fit before waiting for its payload.
            var probe = c.assembler;
            _ = probe.frame(h) catch |err| return c.fail(switch (err) {
                error.MessageTooBig => .message_too_big,
                else => .protocol_error,
            });
            const frame_len = n + @as(usize, @intCast(h.len));
            if (bytes.len < frame_len) {
                c.want = frame_len;
                return null;
            }
            c.want = 0;
            const payload = bytes[n..frame_len];
            unmask(key, payload);
            switch (c.assembler.frame(h) catch unreachable) {
                .control => {
                    c.in_start += frame_len;
                    switch (h.opcode) {
                        .ping => c.writeMessage(.pong, &.{payload}) catch |err| switch (err) {
                            error.Closed => return error.Closed,
                            error.OutOfMemory => return error.OutOfMemory,
                        },
                        .pong => {},
                        .close => {
                            const status_frame = frame.decodeClose(payload) catch return c.fail(.protocol_error);
                            // Echo the status, then the server closes the TCP connection.
                            c.close(status_frame.code orelse .normal, "");
                            return error.Closed;
                        },
                        else => unreachable,
                    }
                },
                .data => |d| {
                    var message: Message = .{ .opcode = d.opcode, .data = payload };
                    var held_len = frame_len;
                    if (d.offset != 0 or !d.last) {
                        try c.fragments.appendSlice(c.gpa, payload);
                        c.in_start += frame_len;
                        if (!d.last) continue;
                        message.data = c.fragments.items;
                        held_len = 0;
                    }
                    if (d.opcode == .text and !std.unicode.utf8ValidateSlice(message.data)) return c.fail(.invalid_payload);
                    c.held = .{ .message = message, .frame_len = held_len };
                    return message;
                },
            }
        }
    }

    /// Done with the message `next` returned.
    pub fn consume(c: *Conn) void {
        const h = c.held orelse return;
        c.in_start += h.frame_len;
        c.fragments.clearRetainingCapacity();
        c.held = null;
        if (c.in_start == c.in.items.len) {
            c.in.items.len = 0;
            c.in_start = 0;
        }
    }

    /// Queues a close frame with `code` and reports the protocol error.
    fn fail(c: *Conn, code: CloseCode) ReadError {
        c.close(code, "");
        return error.Protocol;
    }

    pub const WriteError = error{ Closed, OutOfMemory };

    /// Queues one unfragmented message made of `parts`.
    pub fn writeMessage(c: *Conn, opcode: Opcode, parts: []const []const u8) WriteError!void {
        if (c.close_sent) return error.Closed;
        var len: usize = 0;
        for (parts) |p| len += p.len;
        var header_buffer: [frame.max_header_len]u8 = undefined;
        const header = (frame.Header{ .opcode = opcode, .len = len }).encode(&header_buffer);
        try c.reserve(header.len + len);
        c.out.appendSliceAssumeCapacity(header);
        for (parts) |p| c.out.appendSliceAssumeCapacity(p);
    }

    /// Room at the end of the queue for a binary frame of up to `max` payload bytes, to fill in
    /// place (e.g. straight from a socket); `endFrame` queues it. Not after a close frame.
    pub fn beginFrame(c: *Conn, max: usize) error{OutOfMemory}![]u8 {
        std.debug.assert(max <= 0xffff and !c.close_sent);
        try c.reserve(4 + max);
        return c.out.unusedCapacitySlice()[4..][0..max];
    }

    /// Queues the frame `beginFrame` made room for, with its first `n` payload bytes.
    pub fn endFrame(c: *Conn, n: usize) void {
        const at = c.out.items.len;
        const room = c.out.unusedCapacitySlice();
        if (n < 126) {
            // A short header: move the payload up to it.
            std.mem.copyForwards(u8, room[2..][0..n], room[4..][0..n]);
            room[0..2].* = .{ 0x80 | @as(u8, @intFromEnum(Opcode.binary)), @intCast(n) };
            c.out.items.len = at + 2 + n;
        } else {
            room[0..4].* = .{ 0x80 | @as(u8, @intFromEnum(Opcode.binary)), 126, @intCast(n >> 8), @truncate(n) };
            c.out.items.len = at + 4 + n;
        }
    }

    /// Queues bytes that are not a frame (the HTTP response).
    pub fn writeRaw(c: *Conn, bytes: []const u8) error{OutOfMemory}!void {
        try c.reserve(bytes.len);
        c.out.appendSliceAssumeCapacity(bytes);
    }

    fn reserve(c: *Conn, n: usize) error{OutOfMemory}!void {
        // Move the unsent bytes to the front rather than grow past what was sent, when that
        // moves no more than was sent (so each byte moves once at most).
        const unsent = c.out.items.len - c.out_start;
        if (c.out_start > 0 and c.out_start >= unsent and c.out.unusedCapacitySlice().len < n) {
            const rest = c.out.items[c.out_start..];
            std.mem.copyForwards(u8, c.out.items[0..rest.len], rest);
            c.out.items.len = rest.len;
            c.out_start = 0;
        }
        try c.out.ensureUnusedCapacity(c.gpa, n);
    }

    /// Queues a ping unless frames are waiting to go out (a busy connection shows it is in use
    /// anyway). Returns false if the connection is closed.
    pub fn ping(c: *Conn) bool {
        if (c.close_sent) return false;
        if (c.pending().len != 0) return true;
        c.writeMessage(.ping, &.{}) catch return false;
        return true;
    }

    /// Queues a close frame, once. Errors are ignored: the connection is going away either way.
    pub fn close(c: *Conn, code: CloseCode, reason: []const u8) void {
        if (c.close_sent) return;
        var buffer: [frame.max_control_len]u8 = undefined;
        c.writeMessage(.close, &.{frame.encodeClose(code, reason, &buffer)}) catch {};
        c.close_sent = true;
    }

    /// The bytes waiting to be sent.
    pub fn pending(c: *const Conn) []const u8 {
        return c.out.items[c.out_start..];
    }

    /// `n` bytes of `pending` went out.
    pub fn sent(c: *Conn, n: usize) void {
        c.out_start += n;
        if (c.out_start == c.out.items.len) {
            c.out.items.len = 0;
            c.out_start = 0;
        }
    }

    /// Frees buffers that are empty but grew large, so an idle connection holds little memory.
    pub fn shrink(c: *Conn) void {
        const keep = 64 << 10;
        if (c.held == null and c.in.items.len == c.in_start and c.in.capacity > keep) {
            c.in.clearAndFree(c.gpa);
            c.in_start = 0;
        }
        if (c.fragments.items.len == 0 and c.fragments.capacity > keep) c.fragments.clearAndFree(c.gpa);
        if (c.pending().len == 0 and c.out.capacity > keep) {
            c.out.clearAndFree(c.gpa);
            c.out_start = 0;
        }
    }

    /// Nanoseconds from the last frame to `t`.
    pub fn idle(c: *const Conn, t: i64) i64 {
        return t - c.last_receive;
    }
};

/// `frame.applyMask` for a whole payload, 32 bytes at a time.
fn unmask(key: [4]u8, data: []u8) void {
    const V = @Vector(32, u8);
    var pattern: [32]u8 = undefined;
    for (&pattern, 0..) |*b, i| b.* = key[i & 3];
    const k: V = pattern;
    var i: usize = 0;
    while (i + 32 <= data.len) : (i += 32) {
        const v: V = data[i..][0..32].*;
        data[i..][0..32].* = v ^ k;
    }
    frame.applyMask(key, data[i..], i);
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

/// Feeds `bytes` to `c` in pieces of `step` bytes, collecting messages (as "opcode:data;").
fn feed(c: *Conn, bytes: []const u8, step: usize, log: *std.ArrayList(u8)) (Conn.ReadError || error{TestExpectedEqual})!void {
    var at: usize = 0;
    while (true) {
        while (try c.next(0)) |m| {
            try log.print(testing.allocator, "{d}:{s};", .{ @intFromEnum(m.opcode), m.data });
            // Held until consumed.
            try testing.expectEqual(m.data.ptr, (try c.next(0)).?.data.ptr);
            c.consume();
        }
        if (at == bytes.len) return;
        const buffer = try c.readBuffer();
        const n = @min(step, bytes.len - at, buffer.len);
        @memcpy(buffer[0..n], bytes[at..][0..n]);
        c.received(n);
        at += n;
    }
}

test "reading messages" {
    var input: [512]u8 = undefined;
    var n: usize = 0;
    n += clientFrame(input[n..], false, .binary, "abc").len;
    n += clientFrame(input[n..], true, .ping, "p!").len;
    n += clientFrame(input[n..], true, .continuation, "def").len;
    n += clientFrame(input[n..], true, .text, "héllo").len;
    n += clientFrame(input[n..], true, .binary, "xyz").len;
    n += clientFrame(input[n..], true, .close, "\x03\xe8bye").len;

    // All at once, a byte at a time, and in between.
    for ([_]usize{ n, 1, 3, 7 }) |step| {
        var c: Conn = .init(testing.allocator, 16, 0);
        defer c.deinit();
        var log: std.ArrayList(u8) = .empty;
        defer log.deinit(testing.allocator);
        try testing.expectError(error.Closed, feed(&c, input[0..n], step, &log));
        try testing.expectEqualStrings("2:abcdef;1:héllo;2:xyz;", log.items);
        // The pong, then the echoed close: unmasked server frames.
        try testing.expectEqualSlices(u8, "\x8a\x02p!\x88\x02\x03\xe8", c.pending());
        try testing.expectError(error.Closed, c.writeMessage(.binary, &.{"late"}));
    }
}

test "protocol errors close the connection" {
    const Case = struct { []const u8, []const u8 };
    var frames: [4][64]u8 = undefined;
    const cases = [_]Case{
        // Unmasked client frame.
        .{ "\x82\x01x", "\x88\x02\x03\xea" },
        // Too big for the 16-byte message: refused as soon as the header is in.
        .{ clientFrame(&frames[0], true, .binary, "0123456789abcdefg")[0..6], "\x88\x02\x03\xf1" },
        // Continuation without a message.
        .{ clientFrame(&frames[1], true, .continuation, "x"), "\x88\x02\x03\xea" },
        // Invalid UTF-8 in a text message.
        .{ clientFrame(&frames[2], true, .text, "\xff"), "\x88\x02\x03\xef" },
        // Invalid close code.
        .{ clientFrame(&frames[3], true, .close, "\x03\xed"), "\x88\x02\x03\xea" },
    };
    for (cases) |case| {
        var c: Conn = .init(testing.allocator, 16, 0);
        defer c.deinit();
        var log: std.ArrayList(u8) = .empty;
        defer log.deinit(testing.allocator);
        try testing.expectError(error.Protocol, feed(&c, case[0], 64, &log));
        try testing.expectEqualSlices(u8, case[1], c.pending());
    }
    // A frame that hasn't fully arrived is no message yet.
    var c: Conn = .init(testing.allocator, 16, 0);
    defer c.deinit();
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(testing.allocator);
    try feed(&c, "\x82\x81\x00", 64, &log);
    try testing.expectEqual(0, log.items.len);
    try testing.expectEqual(0, c.pending().len);
}

test "writing messages" {
    var c: Conn = .init(testing.allocator, 0, 0);
    defer c.deinit();
    try c.writeMessage(.binary, &.{ "\x02\x01\x00\x00\x00", "hi" });
    try testing.expectEqualSlices(u8, "\x82\x07\x02\x01\x00\x00\x00hi", c.pending());
    c.sent(3);
    try testing.expectEqualSlices(u8, "\x01\x00\x00\x00hi", c.pending());
    c.sent(6);
    try testing.expectEqual(0, c.pending().len);
    const big: [65536]u8 = @splat('x');
    try c.writeMessage(.binary, &.{&big});
    try testing.expectEqualSlices(u8, "\x82\x7f\x00\x00\x00\x00\x00\x01\x00\x00", c.pending()[0..10]);
    try testing.expectEqual(65546, c.pending().len);
    // Busy: no ping.
    try testing.expect(c.ping());
    try testing.expectEqual(65546, c.pending().len);
    c.sent(65546);
    c.shrink();
    try testing.expectEqual(0, c.out.capacity);
    try testing.expect(c.ping());
    try testing.expectEqualSlices(u8, "\x89\x00", c.pending());
    c.sent(2);
    c.close(.going_away, "");
    c.close(.normal, "");
    try testing.expectEqualSlices(u8, "\x88\x02\x03\xe9", c.pending());
    try testing.expect(!c.ping());
}

test "frames filled in place" {
    var c: Conn = .init(testing.allocator, 0, 0);
    defer c.deinit();
    for ([_]usize{ 3, 125, 126, 300 }) |n| {
        const room = try c.beginFrame(400);
        for (room[0..n], 0..) |*b, i| b.* = @truncate(i);
        c.endFrame(n);
        var expected: Conn = .init(testing.allocator, 0, 0);
        defer expected.deinit();
        try expected.writeMessage(.binary, &.{room[0..0]});
        var payload: [400]u8 = undefined;
        for (payload[0..n], 0..) |*b, i| b.* = @truncate(i);
        expected.out.clearRetainingCapacity();
        try expected.writeMessage(.binary, &.{payload[0..n]});
        try testing.expectEqualSlices(u8, expected.pending(), c.pending());
        c.sent(c.pending().len);
    }
}

test unmask {
    var a: [100]u8 = undefined;
    for (&a, 0..) |*b, i| b.* = @truncate(i * 7);
    var b = a;
    const key: [4]u8 = .{ 1, 0x80, 0x33, 0xfe };
    for (0..a.len) |n| {
        unmask(key, a[0..n]);
        frame.applyMask(key, b[0..n], 0);
        try testing.expectEqualSlices(u8, &b, &a);
    }
}
