//! ICMPv6 (RFC 4443) as the gateway speaks it: Neighbor Discovery (RFC 4861) for its addresses,
//! router advertisements for SLAAC (RFC 4862) with the DNS server in them (RDNSS, RFC 8106), and
//! the messages' checksum.

const std = @import("std");
const ipv4 = @import("ipv4.zig");
const ipv6 = @import("ipv6.zig");
const eth = @import("eth.zig");

pub const type_unreachable = 1;
pub const type_echo_request = 128;
pub const type_echo_reply = 129;
pub const type_router_solicitation = 133;
pub const type_router_advertisement = 134;
pub const type_neighbor_solicitation = 135;
pub const type_neighbor_advertisement = 136;

/// Destination unreachable codes.
pub const code_no_route = 0;
pub const code_prohibited = 1;
pub const code_address_unreachable = 3;
pub const code_port_unreachable = 4;

const opt_source_mac = 1;
const opt_target_mac = 2;
const opt_prefix = 3;
const opt_mtu = 5;
const opt_rdnss = 25;

/// Neighbor Discovery's messages travel one hop only, with this hop limit.
pub const hop_limit = 255;
/// How long the guest keeps the gateway as its default router and the DNS server, in seconds
/// (the most RFC 4861 allows); advertisements repeat well before that (`ra_interval_ms`).
pub const router_lifetime_s = 9000;
pub const ra_interval_ms = 600_000;
/// The prefix's addresses never expire.
const infinite: u32 = 0xffff_ffff;

pub const RouterConfig = struct {
    mac: eth.Mac,
    /// The /64 the guest makes its address in.
    prefix: [8]u8,
    dns: ipv6.Addr,
    mtu: u32 = 1500,
};

pub const ra_len = 16 + 8 + 8 + 32 + 24;
pub const na_len = 24 + 8;

/// Writes a router advertisement (checksum zero) into `buf`: the gateway as the default router,
/// the prefix on-link and for autoconfiguration, the MTU and the DNS server.
pub fn writeRa(buf: *[ra_len]u8, cfg: RouterConfig) void {
    @memset(buf, 0);
    buf[0] = type_router_advertisement;
    buf[4] = 64; // the hop limit for the guest's packets
    std.mem.writeInt(u16, buf[6..8], router_lifetime_s, .big);
    var o: []u8 = buf[16..];
    o[0] = opt_source_mac;
    o[1] = 1;
    o[2..8].* = cfg.mac;
    o = o[8..];
    o[0] = opt_mtu;
    o[1] = 1;
    std.mem.writeInt(u32, o[4..8], cfg.mtu, .big);
    o = o[8..];
    o[0] = opt_prefix;
    o[1] = 4;
    o[2] = 64;
    o[3] = 0xc0; // on-link, autonomous
    std.mem.writeInt(u32, o[4..8], infinite, .big);
    std.mem.writeInt(u32, o[8..12], infinite, .big);
    o[16..24].* = cfg.prefix;
    o = o[32..];
    o[0] = opt_rdnss;
    o[1] = 3;
    std.mem.writeInt(u32, o[4..8], router_lifetime_s, .big);
    o[8..24].* = cfg.dns;
}

/// The target of a neighbor solicitation, or null if `msg` isn't a valid one.
pub fn solicitedTarget(msg: []const u8) ?ipv6.Addr {
    if (msg.len < 24 or msg[0] != type_neighbor_solicitation or msg[1] != 0) return null;
    return msg[8..24].*;
}

/// Writes a neighbor advertisement (checksum zero) for `target` at `mac`, from a router:
/// `solicited` if it answers a solicitation from a host with an address.
pub fn writeNa(buf: *[na_len]u8, target: ipv6.Addr, mac: eth.Mac, solicited: bool) void {
    @memset(buf, 0);
    buf[0] = type_neighbor_advertisement;
    buf[4] = 0x80 | 0x20 | @as(u8, if (solicited) 0x40 else 0); // router, override
    buf[8..24].* = target;
    buf[24] = opt_target_mac;
    buf[25] = 1;
    buf[26..32].* = mac;
}

/// Fills in the checksum of the ICMPv6 message `msg` from `src` to `dst`.
pub fn seal(msg: []u8, src: ipv6.Addr, dst: ipv6.Addr) void {
    msg[2] = 0;
    msg[3] = 0;
    const c = ~ipv4.fold(ipv4.sum(ipv6.pseudo(src, dst, ipv6.proto_icmp, msg.len), msg));
    std.mem.writeInt(u16, msg[2..4], c, .big);
}

/// Whether the checksum of `msg` from `src` to `dst` is right.
pub fn valid(msg: []const u8, src: ipv6.Addr, dst: ipv6.Addr) bool {
    return ipv4.fold(ipv4.sum(ipv6.pseudo(src, dst, ipv6.proto_icmp, msg.len), msg)) == 0xffff;
}

test writeRa {
    var ra: [ra_len]u8 = undefined;
    const dns: ipv6.Addr = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 };
    writeRa(&ra, .{ .mac = .{ 1, 2, 3, 4, 5, 6 }, .prefix = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0 }, .dns = dns });
    const src: ipv6.Addr = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    seal(&ra, src, ipv6.all_nodes);
    try std.testing.expect(valid(&ra, src, ipv6.all_nodes));
    try std.testing.expect(!valid(&ra, src, dns));
    try std.testing.expectEqual(router_lifetime_s, std.mem.readInt(u16, ra[6..8], .big));
    // The options: source MAC, MTU, prefix, RDNSS, each its length in units of 8 bytes.
    var at: usize = 16;
    for ([_]u8{ opt_source_mac, opt_mtu, opt_prefix, opt_rdnss }) |kind| {
        try std.testing.expectEqual(kind, ra[at]);
        at += @as(usize, ra[at + 1]) * 8;
    }
    try std.testing.expectEqual(ra_len, at);
    try std.testing.expectEqualSlices(u8, &dns, ra[ra_len - 16 ..]);
}

test writeNa {
    var na: [na_len]u8 = undefined;
    const target: ipv6.Addr = .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 };
    writeNa(&na, target, .{ 1, 2, 3, 4, 5, 6 }, true);
    try std.testing.expectEqual(0xe0, na[4]);
    try std.testing.expectEqual(null, solicitedTarget(&na));
    na[0] = type_neighbor_solicitation;
    try std.testing.expectEqual(target, solicitedTarget(&na).?);
}
