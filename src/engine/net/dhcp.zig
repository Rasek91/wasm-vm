//! The gateway's DHCP server (RFC 2131, RFC 2132): one guest, one address. It answers DISCOVER
//! with an OFFER and REQUEST with an ACK (or a NAK for another address), INFORM with the
//! options alone, and ignores the rest.

const std = @import("std");
const ipv4 = @import("ipv4.zig");
const eth = @import("eth.zig");

pub const server_port = 67;
pub const client_port = 68;

/// The fixed part of a message, up to and including the magic cookie.
const fixed_len = 240;
/// BOOTP's minimum message size: replies are padded to it.
const min_len = 300;
const magic = [4]u8{ 99, 130, 83, 99 };

pub const discover = 1;
pub const offer = 2;
pub const request = 3;
pub const ack = 5;
pub const nak = 6;
pub const inform = 8;

const opt_pad = 0;
const opt_subnet = 1;
const opt_router = 3;
const opt_dns = 6;
const opt_broadcast = 28;
const opt_requested = 50;
const opt_lease = 51;
const opt_type = 53;
const opt_server = 54;
const opt_renewal = 58;
const opt_rebinding = 59;
const opt_end = 255;

pub const lease_seconds = 86400;

pub const Config = struct {
    server: ipv4.Addr,
    guest: ipv4.Addr,
    netmask: ipv4.Addr,
    dns: ipv4.Addr,
};

/// Where a reply goes.
pub const Reply = struct {
    len: usize,
    dst_ip: ipv4.Addr,
    dst_mac: eth.Mac,
};

/// The reply to the client message `msg` (a UDP payload to port 67) in `out` (at least
/// `min_len` bytes), or null if there is nothing to answer.
pub fn answer(cfg: Config, msg: []const u8, out: []u8) ?Reply {
    if (msg.len < fixed_len or msg[0] != 1 or msg[1] != 1 or msg[2] != 6) return null;
    if (!std.mem.eql(u8, msg[236..240], &magic)) return null;
    var kind: ?u8 = null;
    var requested: ?ipv4.Addr = null;
    var server: ?ipv4.Addr = null;
    var i: usize = fixed_len;
    while (i < msg.len) {
        const code = msg[i];
        if (code == opt_end) break;
        if (code == opt_pad) {
            i += 1;
            continue;
        }
        if (i + 2 > msg.len or i + 2 + msg[i + 1] > msg.len) return null;
        const value = msg[i + 2 ..][0..msg[i + 1]];
        switch (code) {
            opt_type => if (value.len == 1) {
                kind = value[0];
            },
            opt_requested => if (value.len == 4) {
                requested = value[0..4].*;
            },
            opt_server => if (value.len == 4) {
                server = value[0..4].*;
            },
            else => {},
        }
        i += 2 + value.len;
    }
    const ciaddr: ipv4.Addr = msg[12..16].*;
    const chaddr: eth.Mac = msg[28..34].*;
    const broadcast_flag = msg[10] & 0x80 != 0;
    const reply_kind: u8 = switch (kind orelse return null) {
        discover => offer,
        request => blk: {
            // A REQUEST for another server's offer isn't ours to answer.
            if (server) |s| if (!std.mem.eql(u8, &s, &cfg.server)) return null;
            const want = requested orelse ciaddr;
            break :blk if (std.mem.eql(u8, &want, &cfg.guest)) ack else nak;
        },
        inform => ack,
        else => return null,
    };

    @memset(out[0..min_len], 0);
    out[0] = 2; // BOOTREPLY
    out[1] = 1;
    out[2] = 6;
    @memcpy(out[4..8], msg[4..8]); // xid
    @memcpy(out[10..12], msg[10..12]); // flags
    @memcpy(out[12..16], &ciaddr);
    if (reply_kind != nak and kind != inform) @memcpy(out[16..20], &cfg.guest);
    @memcpy(out[20..24], &cfg.server);
    @memcpy(out[28..44], msg[28..44]); // chaddr
    @memcpy(out[236..240], &magic);
    var o: usize = fixed_len;
    o = put(out, o, opt_type, &.{reply_kind});
    o = put(out, o, opt_server, &cfg.server);
    if (reply_kind != nak) {
        if (kind != inform) {
            o = put(out, o, opt_lease, &std.mem.toBytes(std.mem.nativeToBig(u32, lease_seconds)));
            o = put(out, o, opt_renewal, &std.mem.toBytes(std.mem.nativeToBig(u32, lease_seconds / 2)));
            o = put(out, o, opt_rebinding, &std.mem.toBytes(std.mem.nativeToBig(u32, lease_seconds / 8 * 7)));
        }
        o = put(out, o, opt_subnet, &cfg.netmask);
        o = put(out, o, opt_router, &cfg.server);
        o = put(out, o, opt_dns, &cfg.dns);
        var bcast: ipv4.Addr = undefined;
        for (&bcast, cfg.guest, cfg.netmask) |*b, g, m| b.* = g | ~m;
        o = put(out, o, opt_broadcast, &bcast);
    }
    out[o] = opt_end;
    o += 1;

    // A client with an address gets the reply there; one without, at its MAC and the offered
    // address unless it asked for a broadcast. NAKs are broadcast.
    const unicast = !std.mem.eql(u8, &ciaddr, &@as(ipv4.Addr, @splat(0)));
    const to_broadcast = reply_kind == nak or (!unicast and broadcast_flag);
    return .{
        .len = @max(o, min_len),
        .dst_ip = if (to_broadcast) ipv4.broadcast else if (unicast) ciaddr else cfg.guest,
        .dst_mac = if (to_broadcast) eth.broadcast else chaddr,
    };
}

fn put(out: []u8, at: usize, code: u8, value: []const u8) usize {
    out[at] = code;
    out[at + 1] = @intCast(value.len);
    @memcpy(out[at + 2 ..][0..value.len], value);
    return at + 2 + value.len;
}

/// A client message for the tests.
fn testMessage(buf: []u8, kind: u8, extra: []const u8, flags: u8) []u8 {
    @memset(buf, 0);
    buf[0] = 1;
    buf[1] = 1;
    buf[2] = 6;
    buf[4..8].* = .{ 0xde, 0xad, 0xbe, 0xef };
    buf[10] = flags;
    buf[28..34].* = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    @memcpy(buf[236..240], &magic);
    var o: usize = fixed_len;
    o = put(buf, o, opt_type, &.{kind});
    @memcpy(buf[o..][0..extra.len], extra);
    o += extra.len;
    buf[o] = opt_end;
    return buf[0 .. o + 1];
}

/// The value of option `code` in a reply.
fn option(msg: []const u8, code: u8) ?[]const u8 {
    var i: usize = fixed_len;
    while (i < msg.len and msg[i] != opt_end) : (i += 2 + msg[i + 1]) {
        if (msg[i] == code) return msg[i + 2 ..][0..msg[i + 1]];
    }
    return null;
}

const test_cfg: Config = .{ .server = .{ 10, 0, 2, 2 }, .guest = .{ 10, 0, 2, 15 }, .netmask = .{ 255, 255, 255, 0 }, .dns = .{ 10, 0, 2, 3 } };

test "DISCOVER, REQUEST: offer and acknowledge the guest's address" {
    var buf: [400]u8 = undefined;
    var out: [600]u8 = undefined;
    const r = answer(test_cfg, testMessage(&buf, discover, "", 0), &out).?;
    try std.testing.expectEqual(min_len, r.len);
    try std.testing.expectEqual([4]u8{ 10, 0, 2, 15 }, r.dst_ip);
    try std.testing.expectEqual(eth.Mac{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 }, r.dst_mac);
    try std.testing.expectEqual(2, out[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, out[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 15 }, out[16..20]);
    try std.testing.expectEqualSlices(u8, &.{offer}, option(&out, opt_type).?);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 2 }, option(&out, opt_router).?);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 3 }, option(&out, opt_dns).?);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, option(&out, opt_subnet).?);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 255 }, option(&out, opt_broadcast).?);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0x51, 0x80 }, option(&out, opt_lease).?);

    // Broadcast flag: the reply is broadcast.
    const b = answer(test_cfg, testMessage(&buf, discover, "", 0x80), &out).?;
    try std.testing.expectEqual(ipv4.broadcast, b.dst_ip);
    try std.testing.expectEqual(eth.broadcast, b.dst_mac);

    const req = answer(test_cfg, testMessage(&buf, request, &.{ opt_requested, 4, 10, 0, 2, 15, opt_server, 4, 10, 0, 2, 2 }, 0), &out).?;
    try std.testing.expectEqualSlices(u8, &.{ack}, option(&out, opt_type).?);
    try std.testing.expectEqual([4]u8{ 10, 0, 2, 15 }, req.dst_ip);
}

test "REQUEST for another address, another server; INFORM; junk" {
    var buf: [400]u8 = undefined;
    var out: [600]u8 = undefined;
    const r = answer(test_cfg, testMessage(&buf, request, &.{ opt_requested, 4, 192, 168, 1, 7 }, 0), &out).?;
    try std.testing.expectEqualSlices(u8, &.{nak}, option(&out, opt_type).?);
    try std.testing.expectEqual(ipv4.broadcast, r.dst_ip);
    try std.testing.expectEqual(null, option(&out, opt_router));
    try std.testing.expectEqual(null, answer(test_cfg, testMessage(&buf, request, &.{ opt_requested, 4, 10, 0, 2, 15, opt_server, 4, 10, 0, 2, 9 }, 0), &out));

    // A renewal: the client has its address (ciaddr) and gets the ACK there.
    const msg = testMessage(&buf, request, "", 0);
    msg[12..16].* = .{ 10, 0, 2, 15 };
    const renew = answer(test_cfg, msg, &out).?;
    try std.testing.expectEqualSlices(u8, &.{ack}, option(&out, opt_type).?);
    try std.testing.expectEqual([4]u8{ 10, 0, 2, 15 }, renew.dst_ip);

    _ = answer(test_cfg, testMessage(&buf, inform, "", 0), &out).?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, out[16..20]);
    try std.testing.expectEqual(null, option(&out, opt_lease));
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 3 }, option(&out, opt_dns).?);

    try std.testing.expectEqual(null, answer(test_cfg, testMessage(&buf, 7, "", 0), &out)); // RELEASE
    try std.testing.expectEqual(null, answer(test_cfg, buf[0..100], &out));
    const truncated = testMessage(&buf, discover, &.{ opt_requested, 40 }, 0);
    try std.testing.expectEqual(null, answer(test_cfg, truncated[0 .. truncated.len - 1], &out));
}
