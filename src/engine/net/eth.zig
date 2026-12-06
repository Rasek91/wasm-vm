//! Ethernet II frames, as the guest's virtio-net sends and receives them (no FCS, no VLANs).

const std = @import("std");

pub const Mac = [6]u8;
pub const header_len = 14;
pub const broadcast: Mac = @splat(0xff);

pub const type_ipv4 = 0x0800;
pub const type_arp = 0x0806;
pub const type_ipv6 = 0x86dd;

pub const Frame = struct {
    dst: Mac,
    src: Mac,
    ethertype: u16,
    payload: []const u8,
};

pub fn parse(bytes: []const u8) ?Frame {
    if (bytes.len < header_len) return null;
    return .{
        .dst = bytes[0..6].*,
        .src = bytes[6..12].*,
        .ethertype = std.mem.readInt(u16, bytes[12..14], .big),
        .payload = bytes[header_len..],
    };
}

/// Writes the header at the front of `buf`.
pub fn write(buf: []u8, dst: Mac, src: Mac, ethertype: u16) void {
    buf[0..6].* = dst;
    buf[6..12].* = src;
    std.mem.writeInt(u16, buf[12..14], ethertype, .big);
}

test parse {
    var buf: [20]u8 = @splat(0);
    write(&buf, broadcast, .{ 1, 2, 3, 4, 5, 6 }, type_arp);
    const f = parse(&buf).?;
    try std.testing.expectEqual(type_arp, f.ethertype);
    try std.testing.expectEqual(broadcast, f.dst);
    try std.testing.expectEqual(6, f.payload.len);
    try std.testing.expectEqual(null, parse(buf[0..13]));
}
