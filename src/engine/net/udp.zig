//! UDP headers (RFC 768).

const std = @import("std");
const ipv4 = @import("ipv4.zig");

pub const header_len = 8;

pub const Datagram = struct {
    src_port: u16,
    dst_port: u16,
    payload: []const u8,
};

/// Parses a datagram (its checksum isn't checked: virtio doesn't corrupt frames, and with
/// checksum offload the guest leaves it to the device).
pub fn parse(bytes: []const u8) ?Datagram {
    if (bytes.len < header_len) return null;
    const n = std.mem.readInt(u16, bytes[4..6], .big);
    if (n < header_len or n > bytes.len) return null;
    return .{
        .src_port = std.mem.readInt(u16, bytes[0..2], .big),
        .dst_port = std.mem.readInt(u16, bytes[2..4], .big),
        .payload = bytes[header_len..n],
    };
}

/// Writes the header for the `payload_len` bytes after it in `buf`, with the checksum.
pub fn write(buf: []u8, src: ipv4.Addr, dst: ipv4.Addr, src_port: u16, dst_port: u16, payload_len: usize) void {
    writeWithPseudo(buf, ipv4.pseudo(src, dst, ipv4.proto_udp, header_len + payload_len), src_port, dst_port, payload_len);
}

/// `write` with the pseudo-header's sum given (IPv6's, say).
pub fn writeWithPseudo(buf: []u8, pseudo: u64, src_port: u16, dst_port: u16, payload_len: usize) void {
    const n = header_len + payload_len;
    std.mem.writeInt(u16, buf[0..2], src_port, .big);
    std.mem.writeInt(u16, buf[2..4], dst_port, .big);
    std.mem.writeInt(u16, buf[4..6], @intCast(n), .big);
    std.mem.writeInt(u16, buf[6..8], 0, .big);
    const c = ~ipv4.fold(ipv4.sum(pseudo, buf[0..n]));
    std.mem.writeInt(u16, buf[6..8], if (c == 0) 0xffff else c, .big);
}

test parse {
    var buf: [12]u8 = undefined;
    @memcpy(buf[8..], "ping");
    write(&buf, .{ 10, 0, 2, 15 }, .{ 10, 0, 2, 3 }, 1234, 53, 4);
    const d = parse(&buf).?;
    try std.testing.expectEqual(53, d.dst_port);
    try std.testing.expectEqualStrings("ping", d.payload);
    // The checksum over pseudo-header, header and payload comes out as zero.
    try std.testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(ipv4.pseudo(.{ 10, 0, 2, 15 }, .{ 10, 0, 2, 3 }, ipv4.proto_udp, 12), &buf)));
    try std.testing.expectEqual(null, parse(buf[0..7]));
    try std.testing.expectEqual(null, parse(buf[0..11]));
}
