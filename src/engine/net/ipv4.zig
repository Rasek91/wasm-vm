//! IPv4 headers and the Internet checksum (RFC 791, RFC 1071).

const std = @import("std");

pub const Addr = [4]u8;
pub const header_len = 20;

pub const proto_icmp = 1;
pub const proto_tcp = 6;
pub const proto_udp = 17;

pub const broadcast: Addr = @splat(0xff);

pub const Packet = struct {
    src: Addr,
    dst: Addr,
    proto: u8,
    ttl: u8,
    /// The identification.
    id: u16,
    /// More fragments follow, or this one isn't the first.
    fragment: bool,
    /// The payload, cut to the header's total length.
    payload: []const u8,
};

/// Parses an IPv4 packet (options skipped); null if it is malformed or its header checksum is
/// wrong. `trust_length`: a GSO frame from the guest, whose total length may not cover it all.
pub fn parse(bytes: []const u8, trust_length: bool) ?Packet {
    if (bytes.len < header_len or bytes[0] >> 4 != 4) return null;
    const ihl = @as(usize, bytes[0] & 0xf) * 4;
    if (ihl < header_len or ihl > bytes.len) return null;
    if (fold(sum(0, bytes[0..ihl])) != 0xffff) return null;
    const total = std.mem.readInt(u16, bytes[2..4], .big);
    const end = if (trust_length) bytes.len else blk: {
        if (total < ihl or total > bytes.len) return null;
        break :blk total;
    };
    const frag = std.mem.readInt(u16, bytes[6..8], .big);
    return .{
        .src = bytes[12..16].*,
        .dst = bytes[16..20].*,
        .proto = bytes[9],
        .ttl = bytes[8],
        .id = std.mem.readInt(u16, bytes[4..6], .big),
        .fragment = frag & 0x3fff != 0,
        .payload = bytes[ihl..end],
    };
}

/// Writes a 20-byte header for `payload_len` bytes at the front of `buf`. `frag` is the flags and
/// fragment offset field (0x4000: don't fragment).
pub fn write(buf: []u8, src: Addr, dst: Addr, proto: u8, id: u16, frag: u16, payload_len: usize) void {
    const h = buf[0..header_len];
    h[0] = 0x45;
    h[1] = 0;
    std.mem.writeInt(u16, h[2..4], @intCast(header_len + payload_len), .big);
    std.mem.writeInt(u16, h[4..6], id, .big);
    std.mem.writeInt(u16, h[6..8], frag, .big);
    h[8] = 64;
    h[9] = proto;
    h[10] = 0;
    h[11] = 0;
    h[12..16].* = src;
    h[16..20].* = dst;
    std.mem.writeInt(u16, h[10..12], ~fold(sum(0, h)), .big);
}

/// The one's complement sum of `bytes` as big-endian 16-bit words (an odd last byte padded with
/// zero), added to `initial`, not yet folded.
pub fn sum(initial: u64, bytes: []const u8) u64 {
    var s = initial;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .big);
        s += (w >> 48) + (w >> 32 & 0xffff) + (w >> 16 & 0xffff) + (w & 0xffff);
    }
    while (i + 2 <= bytes.len) : (i += 2) s += std.mem.readInt(u16, bytes[i..][0..2], .big);
    if (i < bytes.len) s += @as(u64, bytes[i]) << 8;
    return s;
}

/// Folds a sum into 16 bits (its one's complement is the checksum).
pub fn fold(s: u64) u16 {
    var v = s;
    while (v >> 16 != 0) v = (v & 0xffff) + (v >> 16);
    return @intCast(v);
}

/// The sum of the TCP/UDP pseudo-header.
pub fn pseudo(src: Addr, dst: Addr, proto: u8, len: usize) u64 {
    return sum(0, &src) + sum(0, &dst) + proto + len;
}

test parse {
    var buf: [40]u8 = @splat(0xaa);
    write(&buf, .{ 10, 0, 2, 2 }, .{ 10, 0, 2, 15 }, proto_udp, 7, 0x4000, 12);
    const p = parse(&buf, false).?;
    try std.testing.expectEqual(proto_udp, p.proto);
    try std.testing.expectEqual(12, p.payload.len);
    try std.testing.expect(!p.fragment);
    try std.testing.expectEqual([4]u8{ 10, 0, 2, 15 }, p.dst);
    // A broken checksum, a total length past the end, a fragment.
    buf[10] ^= 1;
    try std.testing.expectEqual(null, parse(&buf, false));
    buf[10] ^= 1;
    try std.testing.expectEqual(null, parse(buf[0..30], false));
    try std.testing.expectEqual(10, parse(buf[0..30], true).?.payload.len);
    write(&buf, .{ 10, 0, 2, 2 }, .{ 10, 0, 2, 15 }, proto_udp, 7, 0x2000, 12);
    try std.testing.expect(parse(&buf, false).?.fragment);
}

test sum {
    // RFC 1071's example.
    try std.testing.expectEqual(0xddf2, fold(sum(0, &.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 })));
    try std.testing.expectEqual(0xddf2, fold(sum(0, &.{ 0x00, 0x01, 0xf2, 0x03 }) + sum(0, &.{ 0xf4, 0xf5, 0xf6, 0xf7 })));
    try std.testing.expectEqual(0x0100, fold(sum(0, &.{0x01})));
}
