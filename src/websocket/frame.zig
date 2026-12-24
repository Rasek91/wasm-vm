//! RFC 6455 WebSocket framing: frame headers, masking, close payloads, the handshake's accept
//! key and the fragmentation rules. Pure functions on byte slices, no I/O and no allocation, so
//! the engine (wasm32/wasm64 freestanding) can use them as well as the native server.

const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,

    /// Close, ping and pong: at most 125 bytes, never fragmented, allowed between fragments.
    pub fn isControl(op: Opcode) bool {
        return @intFromEnum(op) & 0x8 != 0;
    }

    fn isKnown(op: Opcode) bool {
        return switch (op) {
            .continuation, .text, .binary, .close, .ping, .pong => true,
            _ => false,
        };
    }
};

/// The longest frame header: 2 bytes, an 8-byte extended length and a 4-byte mask key.
pub const max_header_len = 14;
/// Control frames carry at most this many payload bytes.
pub const max_control_len = 125;

pub const Header = struct {
    fin: bool = true,
    opcode: Opcode,
    /// Clients mask every frame they send; servers never mask.
    mask: ?[4]u8 = null,
    len: u64,

    /// Writes the header to the front of `buffer` and returns it.
    pub fn encode(h: Header, buffer: *[max_header_len]u8) []u8 {
        buffer[0] = @as(u8, @intFromBool(h.fin)) << 7 | @intFromEnum(h.opcode);
        const mask_bit: u8 = if (h.mask != null) 0x80 else 0;
        var n: usize = 2;
        if (h.len <= 125) {
            buffer[1] = mask_bit | @as(u8, @intCast(h.len));
        } else if (h.len <= 0xffff) {
            buffer[1] = mask_bit | 126;
            std.mem.writeInt(u16, buffer[2..4], @intCast(h.len), .big);
            n = 4;
        } else {
            buffer[1] = mask_bit | 127;
            std.mem.writeInt(u64, buffer[2..10], h.len, .big);
            n = 10;
        }
        if (h.mask) |key| {
            buffer[n..][0..4].* = key;
            n += 4;
        }
        return buffer[0..n];
    }
};

pub const HeaderError = error{
    /// RSV1-3 are set but no extension was negotiated.
    ReservedBits,
    UnknownOpcode,
    /// A control frame without FIN.
    FragmentedControl,
    /// A control frame over 125 bytes.
    ControlTooLong,
    /// A length that fits a shorter encoding (RFC 6455 5.2 requires the minimal one).
    NonMinimalLength,
    /// A 64-bit length with the top bit set.
    LengthTooLarge,
};

/// The total header length implied by its first two bytes (2 to 14).
pub fn headerLen(first: [2]u8) usize {
    const masked: usize = if (first[1] & 0x80 != 0) 4 else 0;
    return switch (first[1] & 0x7f) {
        126 => 4 + masked,
        127 => 10 + masked,
        else => 2 + masked,
    };
}

/// Decodes the frame header at the start of `bytes`. Returns null when `bytes` doesn't hold the
/// whole header yet (see `headerLen`), else the header and its length.
pub fn decodeHeader(bytes: []const u8) HeaderError!?struct { Header, usize } {
    if (bytes.len < 2) return null;
    const n = headerLen(bytes[0..2].*);
    if (bytes.len < n) return null;
    if (bytes[0] & 0x70 != 0) return error.ReservedBits;
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(bytes[0])));
    if (!opcode.isKnown()) return error.UnknownOpcode;
    const fin = bytes[0] & 0x80 != 0;
    var len: u64 = bytes[1] & 0x7f;
    var at: usize = 2;
    if (len == 126) {
        len = std.mem.readInt(u16, bytes[2..4], .big);
        if (len <= 125) return error.NonMinimalLength;
        at = 4;
    } else if (len == 127) {
        len = std.mem.readInt(u64, bytes[2..10], .big);
        if (len >> 63 != 0) return error.LengthTooLarge;
        if (len <= 0xffff) return error.NonMinimalLength;
        at = 10;
    }
    if (opcode.isControl()) {
        if (!fin) return error.FragmentedControl;
        if (len > max_control_len) return error.ControlTooLong;
    }
    const mask: ?[4]u8 = if (bytes[1] & 0x80 != 0) bytes[at..][0..4].* else null;
    return .{ .{ .fin = fin, .opcode = opcode, .mask = mask, .len = len }, n };
}

/// XORs `data` with the mask `key` in place (masking and unmasking are the same). `offset` is
/// the position of `data[0]` within the frame's payload, for payloads processed in pieces.
pub fn applyMask(key: [4]u8, data: []u8, offset: usize) void {
    for (data, offset..) |*b, i| b.* ^= key[i & 3];
}

const accept_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// The Sec-WebSocket-Accept value for a client's Sec-WebSocket-Key.
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key);
    sha1.update(accept_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha1.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// Whether `key` is a valid Sec-WebSocket-Key: the base64 encoding of 16 bytes.
pub fn validKey(key: []const u8) bool {
    var nonce: [16]u8 = undefined;
    // (`decode` writes as much as the key holds: 24 characters can be 16, 17 or 18 bytes.)
    const len = std.base64.standard.Decoder.calcSizeForSlice(key) catch return false;
    if (key.len != 24 or len != nonce.len) return false;
    std.base64.standard.Decoder.decode(&nonce, key) catch return false;
    return true;
}

/// Close status codes (RFC 6455 7.4.1).
pub const CloseCode = enum(u16) {
    normal = 1000,
    going_away = 1001,
    protocol_error = 1002,
    unsupported_data = 1003,
    /// Never sent: a close frame without a status.
    no_status = 1005,
    /// Never sent: the connection dropped without a close frame.
    abnormal = 1006,
    invalid_payload = 1007,
    policy_violation = 1008,
    message_too_big = 1009,
    mandatory_extension = 1010,
    internal_error = 1011,
    _,

    /// Whether a peer may send `code` in a close frame.
    pub fn isValid(code: CloseCode) bool {
        const n = @intFromEnum(code);
        return switch (n) {
            1000...1003, 1007...1011 => true,
            3000...4999 => true,
            else => false,
        };
    }
};

pub const Close = struct {
    /// Null when the frame carried no status (reported as 1005).
    code: ?CloseCode,
    reason: []const u8,
};

/// Parses a close frame's payload: empty, or a valid status code and a UTF-8 reason.
pub fn decodeClose(payload: []const u8) error{InvalidClose}!Close {
    if (payload.len == 0) return .{ .code = null, .reason = "" };
    if (payload.len == 1) return error.InvalidClose;
    const code: CloseCode = @enumFromInt(std.mem.readInt(u16, payload[0..2], .big));
    if (!code.isValid()) return error.InvalidClose;
    const reason = payload[2..];
    if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidClose;
    return .{ .code = code, .reason = reason };
}

/// Writes a close frame payload (the status and up to 123 bytes of reason) into `buffer`.
pub fn encodeClose(code: CloseCode, reason: []const u8, buffer: *[max_control_len]u8) []u8 {
    std.mem.writeInt(u16, buffer[0..2], @intFromEnum(code), .big);
    const n = @min(reason.len, max_control_len - 2);
    @memcpy(buffer[2..][0..n], reason[0..n]);
    return buffer[0 .. 2 + n];
}

/// The fragmentation rules (RFC 6455 5.4): data frames form messages, a message is one frame
/// with FIN or a text/binary frame without FIN followed by continuation frames up to one with
/// FIN, and control frames may come between the fragments. Tracks the message being received
/// and enforces a maximum message size.
pub const Assembler = struct {
    max_message: u64,
    /// The opcode of the message being received, if it started but didn't finish.
    opcode: ?Opcode = null,
    /// Payload bytes of the message so far.
    len: u64 = 0,

    pub const Error = error{
        /// A continuation frame without a message to continue.
        UnexpectedContinuation,
        /// A new text/binary frame while a fragmented message is unfinished.
        ExpectedContinuation,
        MessageTooBig,
    };

    pub const Frame = union(enum) {
        /// A control frame: handle it on its own, the message state is unchanged.
        control,
        /// Data frame payload belonging at `offset` of the message `opcode`; when `last`, the
        /// message ends with it.
        data: struct { opcode: Opcode, offset: u64, last: bool },
    };

    /// Classifies the next frame. On success the caller reads the frame's payload, and for data
    /// frames, when `last`, has a complete message of `offset + h.len` bytes.
    pub fn frame(a: *Assembler, h: Header) Error!Frame {
        if (h.opcode.isControl()) return .control;
        const opcode = switch (h.opcode) {
            .continuation => a.opcode orelse return error.UnexpectedContinuation,
            else => if (a.opcode != null) return error.ExpectedContinuation else h.opcode,
        };
        if (h.len > a.max_message - a.len) return error.MessageTooBig;
        const offset = a.len;
        if (h.fin) {
            a.opcode = null;
            a.len = 0;
        } else {
            a.opcode = opcode;
            a.len += h.len;
        }
        return .{ .data = .{ .opcode = opcode, .offset = offset, .last = h.fin } };
    }
};

const testing = std.testing;

test "header encoding" {
    var buffer: [max_header_len]u8 = undefined;
    const cases = [_]struct { Header, []const u8 }{
        .{ .{ .opcode = .text, .len = 5 }, &.{ 0x81, 0x05 } },
        .{ .{ .opcode = .text, .len = 5, .mask = .{ 0x37, 0xfa, 0x21, 0x3d } }, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d } },
        .{ .{ .fin = false, .opcode = .text, .len = 3 }, &.{ 0x01, 0x03 } },
        .{ .{ .opcode = .continuation, .len = 2 }, &.{ 0x80, 0x02 } },
        .{ .{ .opcode = .ping, .len = 5 }, &.{ 0x89, 0x05 } },
        .{ .{ .opcode = .binary, .len = 125 }, &.{ 0x82, 125 } },
        .{ .{ .opcode = .binary, .len = 126 }, &.{ 0x82, 0x7e, 0x00, 0x7e } },
        .{ .{ .opcode = .binary, .len = 256 }, &.{ 0x82, 0x7e, 0x01, 0x00 } },
        .{ .{ .opcode = .binary, .len = 0xffff }, &.{ 0x82, 0x7e, 0xff, 0xff } },
        .{ .{ .opcode = .binary, .len = 65536 }, &.{ 0x82, 0x7f, 0, 0, 0, 0, 0, 1, 0, 0 } },
        .{ .{ .opcode = .binary, .len = 65536, .mask = .{ 1, 2, 3, 4 } }, &.{ 0x82, 0xff, 0, 0, 0, 0, 0, 1, 0, 0, 1, 2, 3, 4 } },
    };
    for (cases) |case| {
        const bytes = case[0].encode(&buffer);
        try testing.expectEqualSlices(u8, case[1], bytes);
        try testing.expectEqual(bytes.len, headerLen(bytes[0..2].*));
        const decoded, const n = (try decodeHeader(bytes)).?;
        try testing.expectEqual(bytes.len, n);
        try testing.expectEqual(case[0], decoded);
        // Every proper prefix asks for more bytes.
        for (0..bytes.len) |i| try testing.expectEqual(null, try decodeHeader(bytes[0..i]));
    }
}

test "header errors" {
    const cases = [_]struct { []const u8, HeaderError }{
        .{ &.{ 0xc2, 0x00 }, error.ReservedBits },
        .{ &.{ 0x92, 0x00 }, error.ReservedBits },
        .{ &.{ 0x83, 0x00 }, error.UnknownOpcode },
        .{ &.{ 0x8b, 0x00 }, error.UnknownOpcode },
        .{ &.{ 0x09, 0x00 }, error.FragmentedControl },
        .{ &.{ 0x88, 0x7e, 0x00, 0x7e }, error.ControlTooLong },
        .{ &.{ 0x82, 0x7e, 0x00, 0x05 }, error.NonMinimalLength },
        .{ &.{ 0x82, 0x7f, 0, 0, 0, 0, 0, 0, 0xff, 0xff }, error.NonMinimalLength },
        .{ &.{ 0x82, 0x7f, 0x80, 0, 0, 0, 0, 0, 0, 0 }, error.LengthTooLarge },
    };
    for (cases) |case| try testing.expectError(case[1], decodeHeader(case[0]));
}

test "masking (RFC 6455 5.7)" {
    // A masked "Hello" from the RFC.
    const frame = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    const h, const n = (try decodeHeader(&frame)).?;
    try testing.expectEqual(6, n);
    var payload = frame[6..].*;
    applyMask(h.mask.?, &payload, 0);
    try testing.expectEqualStrings("Hello", &payload);

    // Unmasking in pieces gives the same result.
    var pieces = frame[6..].*;
    applyMask(h.mask.?, pieces[0..3], 0);
    applyMask(h.mask.?, pieces[3..], 3);
    try testing.expectEqualStrings("Hello", &pieces);
}

test acceptKey {
    // The example from RFC 6455 1.3.
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try testing.expect(validKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25jZQ"));
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25jZQ==="));
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25j!Q=="));
    try testing.expect(!validKey(""));
    // 24 characters of 17 and 18 bytes.
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25jZQ0="));
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25jZQ0K"));
    try testing.expect(!validKey("dGhlIHNhbXBsZSBub25jZ==="));
}

test "close payloads" {
    var buffer: [max_control_len]u8 = undefined;
    const payload = encodeClose(.going_away, "bye", &buffer);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0xe9, 'b', 'y', 'e' }, payload);
    const close = try decodeClose(payload);
    try testing.expectEqual(CloseCode.going_away, close.code.?);
    try testing.expectEqualStrings("bye", close.reason);

    try testing.expectEqual(null, (try decodeClose("")).code);
    try testing.expectEqual(@as(CloseCode, @enumFromInt(4000)), (try decodeClose(&.{ 0x0f, 0xa0 })).code.?);
    // The reason is cut to fit a control frame.
    try testing.expectEqual(max_control_len, encodeClose(.normal, "x" ** 200, &buffer).len);

    const invalid = [_][]const u8{
        &.{0x03}, // a lone byte
        &.{ 0x03, 0xed }, // 1005 is never sent
        &.{ 0x03, 0xee }, // nor 1006
        &.{ 0x03, 0xf7 }, // 1015 (TLS failure) neither
        &.{ 0x03, 0xec }, // 1004 is reserved
        &.{ 0x00, 0x00 },
        &.{ 0x13, 0x88 }, // 5000
        &.{ 0x03, 0xe8, 0xff }, // invalid UTF-8
    };
    for (invalid) |bytes| try testing.expectError(error.InvalidClose, decodeClose(bytes));
}

test "fragmentation" {
    var a: Assembler = .{ .max_message = 10 };
    // One-frame messages.
    try testing.expectEqualDeep(Assembler.Frame{ .data = .{ .opcode = .binary, .offset = 0, .last = true } }, try a.frame(.{ .opcode = .binary, .len = 10 }));
    // A message in three fragments, a ping in between.
    try testing.expectEqualDeep(Assembler.Frame{ .data = .{ .opcode = .text, .offset = 0, .last = false } }, try a.frame(.{ .fin = false, .opcode = .text, .len = 3 }));
    try testing.expectEqual(Assembler.Frame.control, try a.frame(.{ .opcode = .ping, .len = 0 }));
    try testing.expectError(error.ExpectedContinuation, a.frame(.{ .opcode = .binary, .len = 1 }));
    try testing.expectEqualDeep(Assembler.Frame{ .data = .{ .opcode = .text, .offset = 3, .last = false } }, try a.frame(.{ .fin = false, .opcode = .continuation, .len = 4 }));
    try testing.expectEqualDeep(Assembler.Frame{ .data = .{ .opcode = .text, .offset = 7, .last = true } }, try a.frame(.{ .opcode = .continuation, .len = 3 }));
    // Done: no message to continue.
    try testing.expectError(error.UnexpectedContinuation, a.frame(.{ .opcode = .continuation, .len = 1 }));
    // Size limits, for single frames and for the sum of fragments.
    try testing.expectError(error.MessageTooBig, a.frame(.{ .opcode = .binary, .len = 11 }));
    _ = try a.frame(.{ .fin = false, .opcode = .binary, .len = 6 });
    try testing.expectError(error.MessageTooBig, a.frame(.{ .opcode = .continuation, .len = 5 }));
}
