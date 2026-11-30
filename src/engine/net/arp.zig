//! ARP for IPv4 over Ethernet (RFC 826): the gateway answers for its own addresses.

const std = @import("std");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");

pub const len = 28;
pub const op_request = 1;
pub const op_reply = 2;

pub const Packet = struct {
    op: u16,
    sender_mac: eth.Mac,
    sender_ip: ipv4.Addr,
    target_mac: eth.Mac,
    target_ip: ipv4.Addr,
};

pub fn parse(bytes: []const u8) ?Packet {
    if (bytes.len < len) return null;
    if (std.mem.readInt(u16, bytes[0..2], .big) != 1 or std.mem.readInt(u16, bytes[2..4], .big) != eth.type_ipv4) return null;
    if (bytes[4] != 6 or bytes[5] != 4) return null;
    return .{
        .op = std.mem.readInt(u16, bytes[6..8], .big),
        .sender_mac = bytes[8..14].*,
        .sender_ip = bytes[14..18].*,
        .target_mac = bytes[18..24].*,
        .target_ip = bytes[24..28].*,
    };
}

pub fn write(buf: []u8, p: Packet) void {
    const b = buf[0..len];
    std.mem.writeInt(u16, b[0..2], 1, .big);
    std.mem.writeInt(u16, b[2..4], eth.type_ipv4, .big);
    b[4] = 6;
    b[5] = 4;
    std.mem.writeInt(u16, b[6..8], p.op, .big);
    b[8..14].* = p.sender_mac;
    b[14..18].* = p.sender_ip;
    b[18..24].* = p.target_mac;
    b[24..28].* = p.target_ip;
}

test parse {
    var buf: [len]u8 = undefined;
    const p: Packet = .{ .op = op_request, .sender_mac = .{ 1, 2, 3, 4, 5, 6 }, .sender_ip = .{ 10, 0, 2, 15 }, .target_mac = @splat(0), .target_ip = .{ 10, 0, 2, 2 } };
    write(&buf, p);
    try std.testing.expectEqualDeep(p, parse(&buf).?);
    buf[5] = 16;
    try std.testing.expectEqual(null, parse(&buf));
}
