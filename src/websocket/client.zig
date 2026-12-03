//! The client side of RFC 6455 over a blocking `Io.Reader` / `Io.Writer` pair, e.g. a TCP
//! stream's: the opening handshake, masked frames, messages reassembled from fragments, pings
//! answered and the close handshake. Plain ws:// only; test/e2e drives Chrome's DevTools with it.

const std = @import("std");
const Io = std.Io;
const frame = @import("frame.zig");

pub const Opcode = frame.Opcode;
pub const CloseCode = frame.CloseCode;

pub const HandshakeOptions = struct {
    /// The Host header, e.g. `127.0.0.1:9222`.
    host: []const u8,
    /// The request target: path and query.
    path: []const u8 = "/",
    /// Subprotocols to offer (Sec-WebSocket-Protocol), in order of preference.
    protocols: []const []const u8 = &.{},
    /// 16 random bytes, sent base64-encoded as Sec-WebSocket-Key.
    nonce: [16]u8,
};

pub const HandshakeError = error{
    /// The server answered with another status than 101 (`status` in the result says which).
    NotSwitching,
    /// A 101 without `Upgrade: websocket` and `Connection: Upgrade`.
    BadUpgrade,
    /// A missing or wrong Sec-WebSocket-Accept.
    BadAccept,
    /// A subprotocol the client didn't offer.
    BadProtocol,
    /// A malformed status line or header, or a head that doesn't fit the reader's buffer.
    BadResponse,
} || Io.Reader.Error || Io.Writer.Error;

pub const Handshake = struct {
    /// The response status: 101 once the handshake succeeded.
    status: u16,
    /// The index in `options.protocols` of the subprotocol the server picked, if any.
    protocol: ?usize,
};

/// Sends the upgrade request and reads the server's response head (RFC 6455 4.1). On success the
/// connection carries frames from here on. A status other than 101 returns `error.NotSwitching`
/// after reading the head; `status` holds it.
pub fn handshake(r: *Io.Reader, w: *Io.Writer, options: HandshakeOptions, status: *u16) HandshakeError!Handshake {
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &options.nonce);
    try w.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n", .{ options.path, options.host, &key });
    if (options.protocols.len > 0) {
        try w.writeAll("Sec-WebSocket-Protocol: ");
        for (options.protocols, 0..) |p, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", p });
        try w.writeAll("\r\n");
    }
    try w.writeAll("\r\n");
    try w.flush();

    const status_line = try takeLine(r);
    // "HTTP/1.1 101 Switching Protocols"
    if (status_line.len < 12 or !std.mem.startsWith(u8, status_line, "HTTP/1.1 ") or
        (status_line.len > 12 and status_line[12] != ' '))
        return error.BadResponse;
    status.* = std.fmt.parseInt(u16, status_line[9..12], 10) catch return error.BadResponse;
    var upgrade = false;
    var connection = false;
    var accept_ok = false;
    var protocol: ?usize = null;
    const expected = frame.acceptKey(&key);
    while (true) {
        const line = try takeLine(r);
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadResponse;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            upgrade = std.ascii.eqlIgnoreCase(value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |t| connection = connection or std.ascii.eqlIgnoreCase(std.mem.trim(u8, t, " \t"), "upgrade");
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
            accept_ok = std.mem.eql(u8, value, &expected);
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
            protocol = for (options.protocols, 0..) |p, i| {
                if (std.mem.eql(u8, p, value)) break i;
            } else return error.BadProtocol;
        }
    }
    if (status.* != 101) return error.NotSwitching;
    if (!upgrade or !connection) return error.BadUpgrade;
    if (!accept_ok) return error.BadAccept;
    return .{ .status = status.*, .protocol = protocol };
}

/// One header line without its CRLF (or bare LF).
fn takeLine(r: *Io.Reader) HandshakeError![]const u8 {
    const line = r.takeDelimiterInclusive('\n') catch |err| return switch (err) {
        error.StreamTooLong => error.BadResponse,
        error.EndOfStream => error.EndOfStream,
        error.ReadFailed => error.ReadFailed,
    };
    return std.mem.trimEnd(u8, line, "\r\n");
}

/// An open WebSocket after `handshake`. Every frame it sends is masked with a key from `random`.
pub const Client = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    gpa: std.mem.Allocator,
    random: std.Random,
    assembler: frame.Assembler,
    /// The message being received, and the last one `read` returned (valid until the next `read`).
    message: std.ArrayList(u8) = .empty,
    /// Set once a close frame went out; nothing may follow it.
    close_sent: bool = false,
    /// The status the server closed with (null: none given), after `read` returned `error.Closed`.
    close_code: ?CloseCode = null,

    pub fn init(gpa: std.mem.Allocator, reader: *Io.Reader, writer: *Io.Writer, random: std.Random, max_message: u64) Client {
        return .{ .reader = reader, .writer = writer, .gpa = gpa, .random = random, .assembler = .{ .max_message = max_message } };
    }

    pub fn deinit(c: *Client) void {
        c.message.deinit(c.gpa);
    }

    pub const WriteError = error{Closed} || Io.Writer.Error;

    /// Sends one unfragmented message.
    pub fn write(c: *Client, opcode: Opcode, payload: []const u8) WriteError!void {
        try c.writeFrame(true, opcode, payload);
        try c.writer.flush();
    }

    /// Sends one frame (not flushed). A fragmented message is a text or binary frame without
    /// `fin`, then continuation frames, the last with `fin`.
    pub fn writeFrame(c: *Client, fin: bool, opcode: Opcode, payload: []const u8) WriteError!void {
        if (c.close_sent) return error.Closed;
        var key: [4]u8 = undefined;
        c.random.bytes(&key);
        var header_buffer: [frame.max_header_len]u8 = undefined;
        try c.writer.writeAll((frame.Header{ .fin = fin, .opcode = opcode, .mask = key, .len = payload.len }).encode(&header_buffer));
        // The payload stays the caller's: mask a copy, a piece at a time.
        var masked: [4096]u8 = undefined;
        var at: usize = 0;
        while (at < payload.len) {
            const n = @min(masked.len, payload.len - at);
            @memcpy(masked[0..n], payload[at..][0..n]);
            frame.applyMask(key, masked[0..n], at);
            try c.writer.writeAll(masked[0..n]);
            at += n;
        }
        if (opcode == .close) c.close_sent = true;
    }

    /// Starts the close handshake; `read` then returns `error.Closed` once the server answered.
    pub fn close(c: *Client, code: CloseCode, reason: []const u8) WriteError!void {
        var buffer: [frame.max_control_len]u8 = undefined;
        try c.write(.close, frame.encodeClose(code, reason, &buffer));
    }

    pub const Message = struct { opcode: Opcode, data: []u8 };

    pub const ReadError = error{
        /// The server broke the protocol (a masked frame, a bad header, invalid UTF-8 in a text
        /// message, a message over the maximum). A close frame was sent if it still could be.
        Protocol,
        /// The server closed the WebSocket (`close_code`); its close frame was answered.
        Closed,
        OutOfMemory,
    } || Io.Reader.Error || Io.Writer.Error;

    /// The next text or binary message, put together from its fragments. Pings are answered and
    /// pongs skipped on the way. The data is valid until the next `read`.
    pub fn read(c: *Client) ReadError!Message {
        c.message.clearRetainingCapacity();
        while (true) {
            const first = try c.reader.peekArray(2);
            const n = frame.headerLen(first.*);
            const h, _ = (frame.decodeHeader(try c.reader.peek(n)) catch return c.fail(.protocol_error)).?;
            c.reader.toss(n);
            // Servers never mask (RFC 6455 5.1).
            if (h.mask != null) return c.fail(.protocol_error);
            const kind = c.assembler.frame(h) catch |err| return c.fail(switch (err) {
                error.MessageTooBig => .message_too_big,
                else => .protocol_error,
            });
            switch (kind) {
                .control => {
                    var buffer: [frame.max_control_len]u8 = undefined;
                    const payload = buffer[0..@intCast(h.len)];
                    try c.reader.readSliceAll(payload);
                    switch (h.opcode) {
                        .ping => if (!c.close_sent) try c.write(.pong, payload),
                        .pong => {},
                        .close => {
                            const status = frame.decodeClose(payload) catch return c.fail(.protocol_error);
                            c.close_code = status.code;
                            // Echo the status, unless this answers our own close frame.
                            if (!c.close_sent) c.close(status.code orelse .normal, "") catch {};
                            return error.Closed;
                        },
                        else => unreachable,
                    }
                },
                .data => |d| {
                    const len: usize = @intCast(h.len);
                    try c.message.ensureUnusedCapacity(c.gpa, len);
                    const dest = c.message.unusedCapacitySlice()[0..len];
                    try c.reader.readSliceAll(dest);
                    c.message.items.len += len;
                    if (!d.last) continue;
                    if (d.opcode == .text and !std.unicode.utf8ValidateSlice(c.message.items)) return c.fail(.invalid_payload);
                    return .{ .opcode = d.opcode, .data = c.message.items };
                },
            }
        }
    }

    fn fail(c: *Client, code: CloseCode) ReadError {
        if (!c.close_sent) c.close(code, "") catch {};
        return error.Protocol;
    }
};

const testing = std.testing;

const nonce: [16]u8 = "the sample nonce".*;
/// The accept key for `nonce` (base64 "dGhlIHNhbXBsZSBub25jZQ==", RFC 6455 1.3).
const accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";

test handshake {
    var out_buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&out_buffer);
    var r: Io.Reader = .fixed("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: wisp-v2\r\n\r\n\x81\x02hi");
    var status: u16 = 0;
    const result = try handshake(&r, &w, .{ .host = "127.0.0.1:9222", .path = "/devtools/browser/x", .protocols = &.{ "wisp-token.t", "wisp-v2" }, .nonce = nonce }, &status);
    try testing.expectEqual(101, result.status);
    try testing.expectEqual(1, result.protocol.?);
    try testing.expectEqualStrings("GET /devtools/browser/x HTTP/1.1\r\nHost: 127.0.0.1:9222\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" ++
        "Sec-WebSocket-Protocol: wisp-token.t, wisp-v2\r\n\r\n", w.buffered());
    // The first frame stays in the reader.
    try testing.expectEqualStrings("\x81\x02hi", r.buffered());

    const failures = [_]struct { []const u8, HandshakeError }{
        .{ "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\n\r\n", error.NotSwitching },
        .{ "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n", error.BadAccept },
        .{ "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\n\r\n", error.BadUpgrade },
        .{ "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ++ accept ++ "\r\nSec-WebSocket-Protocol: other\r\n\r\n", error.BadProtocol },
        .{ "HTTP/1.1 101\r\nno colon\r\n\r\n", error.BadResponse },
        .{ "SSH-2.0-OpenSSH\r\n\r\n", error.BadResponse },
        .{ "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n", error.EndOfStream },
    };
    for (failures) |case| {
        w = .fixed(&out_buffer);
        r = .fixed(case[0]);
        try testing.expectError(case[1], handshake(&r, &w, .{ .host = "h", .protocols = &.{"wisp-v2"}, .nonce = nonce }, &status));
    }
    try testing.expectEqual(101, status);
}

/// A client on a fixed input (what the server sent) and output, with a fixed mask key source.
const Fixture = struct {
    prng: std.Random.DefaultPrng = .init(1),
    in: Io.Reader,
    out_buffer: [1 << 16]u8 = undefined,
    out: Io.Writer = undefined,
    client: Client = undefined,

    fn init(f: *Fixture, input: []const u8, max_message: u64) void {
        f.in = .fixed(input);
        f.out = .fixed(&f.out_buffer);
        f.client = .init(testing.allocator, &f.in, &f.out, f.prng.random(), max_message);
    }

    /// The frames the client sent, unmasked: each must be masked.
    fn sent(f: *Fixture, payloads: *std.ArrayList(u8), opcodes: *std.ArrayList(Opcode)) !void {
        var bytes = f.out.buffered();
        while (bytes.len > 0) {
            const h, const n = (try frame.decodeHeader(bytes)).?;
            const len: usize = @intCast(h.len);
            const payload = bytes[n..][0..len];
            frame.applyMask(h.mask orelse return error.Unmasked, payload, 0);
            try payloads.appendSlice(testing.allocator, payload);
            try opcodes.append(testing.allocator, h.opcode);
            bytes = bytes[n + len ..];
        }
    }
};

test "masking" {
    var f: Fixture = .{ .in = undefined };
    f.init("", 1 << 20);
    defer f.client.deinit();
    // Longer than the masking buffer, so it's masked in pieces.
    var payload: [10_000]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 7);
    try f.client.write(.binary, &payload);
    try f.client.write(.text, "{\"id\":1}");

    var bytes = f.out.buffered();
    const h1, const n1 = (try frame.decodeHeader(bytes)).?;
    try testing.expectEqual(Opcode.binary, h1.opcode);
    try testing.expect(h1.fin);
    try testing.expectEqual(10_000, h1.len);
    const key1 = h1.mask.?;
    // On the wire the payload is masked, not the caller's bytes (and they are left alone).
    try testing.expect(!std.mem.eql(u8, bytes[n1..][0..100], payload[0..100]));
    frame.applyMask(key1, bytes[n1..][0..10_000], 0);
    try testing.expectEqualSlices(u8, &payload, bytes[n1..][0..10_000]);
    try testing.expectEqual(@as(u8, 7), payload[1]);

    bytes = bytes[n1 + 10_000 ..];
    const h2, const n2 = (try frame.decodeHeader(bytes)).?;
    // A fresh key for every frame.
    try testing.expect(!std.mem.eql(u8, &key1, &h2.mask.?));
    frame.applyMask(h2.mask.?, bytes[n2..], 0);
    try testing.expectEqualStrings("{\"id\":1}", bytes[n2..]);
}

test "fragmentation, pings and close" {
    // From the server: a text message in three fragments with a ping between them, a pong, a
    // one-frame binary message, then a close frame with status 1001.
    const input = "\x01\x03{\"a" ++ "\x89\x04ping" ++ "\x00\x02\":" ++ "\x80\x02 1" ++ "\x8a\x00" ++
        "\x82\x7e\x01\x00" ++ "x" ** 256 ++ "\x88\x05\x03\xe9bye";
    var f: Fixture = .{ .in = undefined };
    f.init(input, 1 << 20);
    defer f.client.deinit();

    const m1 = try f.client.read();
    try testing.expectEqual(Opcode.text, m1.opcode);
    try testing.expectEqualStrings("{\"a\": 1", m1.data);
    const m2 = try f.client.read();
    try testing.expectEqual(Opcode.binary, m2.opcode);
    try testing.expectEqualStrings("x" ** 256, m2.data);
    try testing.expectError(error.Closed, f.client.read());
    try testing.expectEqual(CloseCode.going_away, f.client.close_code.?);
    try testing.expectError(error.Closed, f.client.write(.text, "late"));

    // The client answered the ping and echoed the close, both masked.
    var payloads: std.ArrayList(u8) = .empty;
    defer payloads.deinit(testing.allocator);
    var opcodes: std.ArrayList(Opcode) = .empty;
    defer opcodes.deinit(testing.allocator);
    try f.sent(&payloads, &opcodes);
    try testing.expectEqualSlices(Opcode, &.{ .pong, .close }, opcodes.items);
    try testing.expectEqualStrings("ping\x03\xe9", payloads.items);

    // The client fragments too.
    f.client.deinit();
    f.init("", 1 << 20);
    try f.client.writeFrame(false, .text, "frag");
    try f.client.writeFrame(true, .continuation, "ment");
    payloads.clearRetainingCapacity();
    opcodes.clearRetainingCapacity();
    try f.sent(&payloads, &opcodes);
    try testing.expectEqualSlices(Opcode, &.{ .text, .continuation }, opcodes.items);
    try testing.expectEqualStrings("fragment", payloads.items);
    const first, _ = (try frame.decodeHeader(f.out.buffered())).?;
    try testing.expect(!first.fin);
}

test "protocol errors" {
    const cases = [_]struct { []const u8, CloseCode }{
        // A masked frame from the server.
        .{ "\x81\x82\x01\x02\x03\x04ab", .protocol_error },
        // A continuation without a message.
        .{ "\x80\x01a", .protocol_error },
        // A new message while a fragmented one is unfinished.
        .{ "\x01\x01a\x81\x01b", .protocol_error },
        // Invalid UTF-8 in a text message.
        .{ "\x81\x01\xff", .invalid_payload },
        // Over the maximum message size (16 here), in one frame or in fragments.
        .{ "\x82\x11" ++ "x" ** 17, .message_too_big },
        .{ "\x02\x0a" ++ "x" ** 10 ++ "\x80\x0a" ++ "x" ** 10, .message_too_big },
        // A reserved bit.
        .{ "\xc1\x01a", .protocol_error },
    };
    for (cases) |case| {
        var f: Fixture = .{ .in = undefined };
        f.init(case[0], 16);
        defer f.client.deinit();
        try testing.expectError(error.Protocol, f.client.read());
        // It sent a close frame with the matching status.
        const h, const n = (try frame.decodeHeader(f.out.buffered())).?;
        try testing.expectEqual(Opcode.close, h.opcode);
        const payload = f.out.buffered()[n..];
        frame.applyMask(h.mask.?, payload, 0);
        try testing.expectEqual(case[1], (try frame.decodeClose(payload)).code.?);
    }
    // A connection that ends mid-frame.
    var f: Fixture = .{ .in = undefined };
    f.init("\x81\x05ab", 16);
    defer f.client.deinit();
    try testing.expectError(error.EndOfStream, f.client.read());
}
