//! IPv6 headers (RFC 8200): the fixed header, the extension headers a guest may put before its
//! payload, the fragment header for datagrams to the guest, and the pseudo-header checksum.

const std = @import("std");
const ipv4 = @import("ipv4.zig");
const eth = @import("eth.zig");

pub const Addr = [16]u8;
pub const header_len = 40;
pub const frag_header_len = 8;

pub const proto_tcp = 6;
pub const proto_udp = 17;
pub const proto_icmp = 58;
const ext_hop_by_hop = 0;
const ext_routing = 43;
const ext_fragment = 44;
const ext_dest_options = 60;

pub const unspecified: Addr = @splat(0);
/// ff02::1, every node on the link.
pub const all_nodes: Addr = .{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

pub const Packet = struct {
    src: Addr,
    dst: Addr,
    /// The protocol after the extension headers.
    next: u8,
    hop_limit: u8,
    /// A fragment header was among them.
    fragment: bool,
    /// The payload after the extension headers, cut to the header's payload length.
    payload: []const u8,
};

/// Parses an IPv6 packet, skipping hop-by-hop, routing and destination options headers; null if
/// it is malformed. `trust_length`: a GSO frame from the guest, whose payload length may not
/// cover it all.
pub fn parse(bytes: []const u8, trust_length: bool) ?Packet {
    if (bytes.len < header_len or bytes[0] >> 4 != 6) return null;
    const len = std.mem.readInt(u16, bytes[4..6], .big);
    const end = if (trust_length) bytes.len else blk: {
        if (header_len + len > bytes.len) return null;
        break :blk header_len + len;
    };
    var next = bytes[6];
    var at: usize = header_len;
    var fragment = false;
    while (true) {
        switch (next) {
            ext_hop_by_hop, ext_routing, ext_dest_options => {
                if (at + 8 > end) return null;
                const n = (@as(usize, bytes[at + 1]) + 1) * 8;
                if (at + n > end) return null;
                next = bytes[at];
                at += n;
            },
            ext_fragment => {
                if (at + frag_header_len > end) return null;
                fragment = true;
                next = bytes[at];
                at += frag_header_len;
            },
            else => break,
        }
    }
    return .{
        .src = bytes[8..24].*,
        .dst = bytes[24..40].*,
        .next = next,
        .hop_limit = bytes[7],
        .fragment = fragment,
        .payload = bytes[at..end],
    };
}

/// Writes a 40-byte header for `payload_len` bytes at the front of `buf`.
pub fn write(buf: []u8, src: Addr, dst: Addr, next: u8, hop_limit: u8, payload_len: usize) void {
    const h = buf[0..header_len];
    std.mem.writeInt(u32, h[0..4], 6 << 28, .big);
    std.mem.writeInt(u16, h[4..6], @intCast(payload_len), .big);
    h[6] = next;
    h[7] = hop_limit;
    h[8..24].* = src;
    h[24..40].* = dst;
}

/// Writes a fragment header at the front of `buf`: `offset` in bytes (a multiple of 8), `more`
/// if fragments follow.
pub fn writeFragment(buf: []u8, next: u8, offset: usize, more: bool, id: u32) void {
    buf[0] = next;
    buf[1] = 0;
    std.mem.writeInt(u16, buf[2..4], @as(u16, @intCast(offset)) | @intFromBool(more), .big);
    std.mem.writeInt(u32, buf[4..8], id, .big);
}

/// The sum of the upper-layer pseudo-header (RFC 8200 8.1).
pub fn pseudo(src: Addr, dst: Addr, next: u8, len: usize) u64 {
    return ipv4.sum(0, &src) + ipv4.sum(0, &dst) + next + len;
}

/// The Ethernet address a multicast address maps to (RFC 2464 7): 33:33 and its last 32 bits.
pub fn multicastMac(a: Addr) eth.Mac {
    return .{ 0x33, 0x33, a[12], a[13], a[14], a[15] };
}

pub fn isMulticast(a: Addr) bool {
    return a[0] == 0xff;
}

pub fn isLinkLocal(a: Addr) bool {
    return a[0] == 0xfe and a[1] & 0xc0 == 0x80;
}

/// `::/96` (unspecified, loopback, IPv4-compatible) and `::ffff:0:0/96` (IPv4-mapped): never on
/// the wire between hosts.
pub fn isIpv4Like(a: Addr) bool {
    if (!std.mem.allEqual(u8, a[0..10], 0)) return false;
    return (a[10] == 0 and a[11] == 0) or (a[10] == 0xff and a[11] == 0xff);
}

test parse {
    var buf: [80]u8 = @splat(0xaa);
    const src: Addr = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    write(&buf, src, all_nodes, proto_udp, 255, 12);
    var p = parse(&buf, false).?;
    try std.testing.expectEqual(proto_udp, p.next);
    try std.testing.expectEqual(12, p.payload.len);
    try std.testing.expectEqual(255, p.hop_limit);
    try std.testing.expectEqual(all_nodes, p.dst);
    try std.testing.expect(!p.fragment);
    try std.testing.expectEqual(null, parse(buf[0..50], false));
    try std.testing.expectEqual(10, parse(buf[0..50], true).?.payload.len);
    // A hop-by-hop header (8 bytes) before ICMPv6, then a fragment header.
    write(&buf, src, all_nodes, ext_hop_by_hop, 1, 24);
    buf[40] = proto_icmp;
    buf[41] = 0;
    p = parse(&buf, false).?;
    try std.testing.expectEqual(proto_icmp, p.next);
    try std.testing.expectEqual(16, p.payload.len);
    buf[40] = ext_fragment;
    writeFragment(buf[48..], proto_udp, 0, true, 7);
    p = parse(&buf, false).?;
    try std.testing.expectEqual(proto_udp, p.next);
    try std.testing.expect(p.fragment);
    try std.testing.expectEqual(8, p.payload.len);
    // A header running past the payload.
    buf[41] = 3;
    try std.testing.expectEqual(null, parse(&buf, false));
}

test isIpv4Like {
    try std.testing.expect(isIpv4Like(unspecified));
    try std.testing.expect(isIpv4Like(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 10, 0, 2, 15 }));
    try std.testing.expect(!isIpv4Like(all_nodes));
    try std.testing.expect(isMulticast(all_nodes));
    try std.testing.expectEqual(eth.Mac{ 0x33, 0x33, 0, 0, 0, 1 }, multicastMac(all_nodes));
}
