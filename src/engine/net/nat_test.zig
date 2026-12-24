//! The network stack (nat.zig) between a fake guest, which sends and parses Ethernet frames, and
//! a fake Wisp server, which reads the outbox and answers with packets.

const std = @import("std");
const wisp = @import("wisp_client");
const frame = wisp.frame;
const nat = @import("nat.zig");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");
const ipv6 = @import("ipv6.zig");
const ndp = @import("ndp.zig");
const arp = @import("arp.zig");
const udp = @import("udp.zig");
const dhcp = @import("dhcp.zig");
const tcp = @import("tcp.zig");
const testing = std.testing;
const Addr = ipv4.Addr;

const guest_mac: eth.Mac = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
const gateway: Addr = .{ 10, 0, 2, 2 };
const dns: Addr = .{ 10, 0, 2, 3 };
const guest: Addr = .{ 10, 0, 2, 15 };
const remote: Addr = .{ 93, 184, 215, 14 };

fn ip6(comptime text: []const u8) ipv6.Addr {
    return comptime (std.Io.net.Ip6Address.parse(text, 0) catch unreachable).bytes;
}

const guest6 = ip6("2001:db8::5054:ff:fe12:3456");
const guest_link = ip6("fe80::5054:ff:fe12:3456");
const gateway6 = ip6("2001:db8::2");
const gateway_link = ip6("fe80::2");
const dns6 = ip6("2001:db8::3");
const remote6 = ip6("2606:2800:21f:cb07:6820:80da:af6b:8b2c");

/// A frame the guest got, parsed.
const Got = struct {
    bytes: [nat.max_frame]u8,
    len: usize,

    fn ethOf(g: *const Got) eth.Frame {
        return eth.parse(g.bytes[0..g.len]).?;
    }

    fn ipOf(g: *const Got) ipv4.Packet {
        return ipv4.parse(g.ethOf().payload, false).?;
    }

    fn tcpOf(g: *const Got) tcp.Parsed {
        const p = g.ipOf();
        // The checksum over the pseudo-header must come out right.
        std.debug.assert(ipv4.fold(ipv4.sum(ipv4.pseudo(p.src, p.dst, ipv4.proto_tcp, p.payload.len), p.payload)) == 0xffff);
        return tcp.parse(p.payload).?;
    }

    fn udpOf(g: *const Got) udp.Datagram {
        return udp.parse(g.ipOf().payload).?;
    }

    fn ip6Of(g: *const Got) ipv6.Packet {
        const f = g.ethOf();
        std.debug.assert(f.ethertype == eth.type_ipv6);
        return ipv6.parse(f.payload, false).?;
    }

    /// The IPv6 packet's payload, its checksum checked.
    fn upper6(g: *const Got) []const u8 {
        const p = g.ip6Of();
        std.debug.assert(ipv4.fold(ipv4.sum(ipv6.pseudo(p.src, p.dst, p.next, p.payload.len), p.payload)) == 0xffff);
        return p.payload;
    }

    fn tcp6Of(g: *const Got) tcp.Parsed {
        std.debug.assert(g.ip6Of().next == ipv6.proto_tcp);
        return tcp.parse(g.upper6()).?;
    }

    fn udp6Of(g: *const Got) udp.Datagram {
        std.debug.assert(g.ip6Of().next == ipv6.proto_udp);
        return udp.parse(g.upper6()).?;
    }
};

const T = struct {
    s: nat.Stack,
    now: i64 = 0,
    buf: [70000]u8 = undefined,
    got: [64]Got = undefined,
    n_got: usize = 0,
    packets: [64]frame.Packet = undefined,
    /// The TTL / hop limit of the guest's IP packets (not of its ICMPv6 ones).
    ttl: u8 = 64,
    /// Copies of the packets the client sent.
    arena: std.heap.ArenaAllocator,

    /// A stack without IPv6 (whose probe would show up among the streams).
    fn create() !*T {
        return createWith(.{ .ipv6 = false });
    }

    fn createWith(cfg: nat.Config) !*T {
        const t = try testing.allocator.create(T);
        t.* = .{ .s = undefined, .arena = .init(testing.allocator) };
        t.s.init(cfg);
        return t;
    }

    /// With IPv6: connects to Wisp, and the server reaches the probe (`reach`) or refuses it.
    fn connect6(t: *T, reach: bool) !void {
        try t.connect(128);
        const opened = try t.sent();
        try testing.expectEqual(1, opened.len);
        try testing.expectEqualStrings("2606:4700:4700::1111", opened[0].payload.connect.hostname);
        try testing.expectEqual(53, opened[0].payload.connect.port);
        try testing.expectEqual(nat.Reach6.probing, t.s.reach6);
        const reply: frame.Packet = if (reach)
            .{ .stream_id = opened[0].stream_id, .payload = .{ .@"continue" = 128 } }
        else
            .{ .stream_id = opened[0].stream_id, .payload = .{ .close = .unreachable_host } };
        try testing.expectEqual(.accepted, t.server(reply));
        try testing.expectEqual(if (reach) nat.Reach6.yes else nat.Reach6.no, t.s.reach6);
        // The probe's stream is closed again.
        const closed = try t.sent();
        try testing.expectEqual(@intFromBool(reach), closed.len);
        if (reach) try testing.expectEqual(opened[0].stream_id, closed[0].stream_id);
    }

    fn destroy(t: *T) void {
        t.arena.deinit();
        testing.allocator.destroy(t);
    }

    fn expectCounts(t: *T, n_tcp: u32, n_udp: u32) !void {
        const c = t.s.counts();
        try testing.expectEqual(n_tcp, c.tcp);
        try testing.expectEqual(n_udp, c.udp);
    }

    // The server's side.

    fn server(t: *T, p: frame.Packet) nat.Feed {
        var b: [70000]u8 = undefined;
        return t.s.wispInput(p.encode(&b) catch unreachable);
    }

    /// The v2 handshake with UDP and stream confirmation, and a window of `window`.
    fn connect(t: *T, window: u32) !void {
        return t.connectWith(window, false, 0);
    }

    /// `connect` with wasm-vm's extensions: half-close, and ICMP for the families `icmp`.
    fn connectWith(t: *T, window: u32, half_close: bool, icmp: u8) !void {
        return t.connectExt(window, .{ .half_close = half_close, .icmp = icmp });
    }

    const Extensions = struct {
        half_close: bool = false,
        icmp: u8 = 0,
        downlink_half_close: bool = false,
        icmp_errors: bool = false,
        downlink_credit: bool = false,
        tcp_icmp_errors: bool = false,
    };

    fn connectExt(t: *T, window: u32, e: Extensions) !void {
        t.s.wispOpen();
        var exts: [64]u8 = undefined;
        var n = try frame.putExtension(&exts, 0, .udp, "");
        n = try frame.putExtension(&exts, n, .stream_confirmation, "");
        if (e.half_close) n = try frame.putExtension(&exts, n, .half_close, "");
        if (e.icmp != 0) n = try frame.putExtension(&exts, n, .icmp, &.{e.icmp});
        if (e.downlink_half_close) n = try frame.putExtension(&exts, n, .downlink_half_close, "");
        if (e.icmp_errors) n = try frame.putExtension(&exts, n, .icmp_errors, "");
        if (e.downlink_credit) n = try frame.putExtension(&exts, n, .downlink_credit, "");
        if (e.tcp_icmp_errors) n = try frame.putExtension(&exts, n, .tcp_icmp_errors, "");
        try testing.expectEqual(.accepted, t.server(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } }));
        try testing.expectEqual(.accepted, t.server(.{ .stream_id = 0, .payload = .{ .@"continue" = window } }));
        try testing.expect(t.s.client.ready());
        t.s.client.drained();
    }

    /// What the client sent since the last call (after a poll).
    fn sent(t: *T) ![]frame.Packet {
        t.s.poll(t.now);
        var it: wisp.RecordIterator = .{ .bytes = t.s.client.outbox() };
        var n: usize = 0;
        while (it.next()) |bytes| : (n += 1) {
            // Copy: the outbox is emptied below.
            const copy = try t.arena.allocator().dupe(u8, bytes);
            t.packets[n] = try frame.decode(copy);
        }
        t.s.client.drained();
        return t.packets[0..n];
    }

    // The guest's side.

    fn guestIp(t: *T, dst: Addr, proto: u8, payload_len: usize) []u8 {
        const at = eth.header_len + ipv4.header_len;
        eth.write(&t.buf, .{ 0x52, 0x55, 0x0a, 0, 2, 2 }, guest_mac, eth.type_ipv4);
        ipv4.write(t.buf[eth.header_len..], guest, dst, proto, 1, 0x4000, payload_len);
        const h = t.buf[eth.header_len..][0..ipv4.header_len];
        if (t.ttl != h[8]) {
            h[8] = t.ttl;
            h[10] = 0;
            h[11] = 0;
            std.mem.writeInt(u16, h[10..12], ~ipv4.fold(ipv4.sum(0, h)), .big);
        }
        return t.buf[0 .. at + payload_len];
    }

    fn guestUdp(t: *T, src_port: u16, dst: Addr, dst_port: u16, payload: []const u8) void {
        const at = eth.header_len + ipv4.header_len;
        @memcpy(t.buf[at + udp.header_len ..][0..payload.len], payload);
        udp.write(t.buf[at..], guest, dst, src_port, dst_port, payload.len);
        t.s.guestFrame(t.guestIp(dst, ipv4.proto_udp, udp.header_len + payload.len), false);
    }

    fn guestTcp(t: *T, src_port: u16, dst: Addr, dst_port: u16, seq: u32, ack_: u32, flags: u8, data: []const u8) void {
        const at = eth.header_len + ipv4.header_len;
        @memcpy(t.buf[at + tcp.header_len ..][0..data.len], data);
        tcp.write(t.buf[at..], src_port, dst_port, .{ .seq = seq, .ack = ack_, .flags = flags, .wnd = 0xffff });
        t.s.guestFrame(t.guestIp(dst, ipv4.proto_tcp, tcp.header_len + data.len), false);
    }

    fn guestSyn(t: *T, src_port: u16, dst: Addr, dst_port: u16, seq: u32) void {
        const at = eth.header_len + ipv4.header_len;
        tcp.write(t.buf[at..], src_port, dst_port, .{ .seq = seq, .ack = 0, .flags = tcp.syn, .wnd = 0xffff, .syn_options = .{ .mss = 1460, .wscale = 7 } });
        t.s.guestFrame(t.guestIp(dst, ipv4.proto_tcp, tcp.syn_header_len), false);
    }

    /// An echo request from the guest to `dst` with identifier `ident`.
    fn guestPing(t: *T, dst: Addr, ident: u16, seq: u16) void {
        const at = eth.header_len + ipv4.header_len;
        const m = t.buf[at..][0..12];
        m.* = .{ 8, 0, 0, 0, 0, 0, 0, 0, 'p', 'i', 'n', 'g' };
        std.mem.writeInt(u16, m[4..6], ident, .big);
        std.mem.writeInt(u16, m[6..8], seq, .big);
        std.mem.writeInt(u16, m[2..4], ~ipv4.fold(ipv4.sum(0, m)), .big);
        t.s.guestFrame(t.guestIp(dst, ipv4.proto_icmp, m.len), false);
    }

    fn guestIp6(t: *T, src: ipv6.Addr, dst: ipv6.Addr, next: u8, hop_limit: u8, payload_len: usize) []u8 {
        const at = eth.header_len + ipv6.header_len;
        eth.write(&t.buf, .{ 0x52, 0x55, 0x0a, 0, 2, 2 }, guest_mac, eth.type_ipv6);
        ipv6.write(t.buf[eth.header_len..], src, dst, next, hop_limit, payload_len);
        return t.buf[0 .. at + payload_len];
    }

    fn guestIcmp6(t: *T, src: ipv6.Addr, dst: ipv6.Addr, msg: []const u8) void {
        const at = eth.header_len + ipv6.header_len;
        @memcpy(t.buf[at..][0..msg.len], msg);
        ndp.seal(t.buf[at..][0..msg.len], src, dst);
        t.s.guestFrame(t.guestIp6(src, dst, ipv6.proto_icmp, 255, msg.len), false);
    }

    fn guestUdp6(t: *T, src_port: u16, dst: ipv6.Addr, dst_port: u16, payload: []const u8) void {
        const at = eth.header_len + ipv6.header_len;
        @memcpy(t.buf[at + udp.header_len ..][0..payload.len], payload);
        const n = udp.header_len + payload.len;
        udp.writeWithPseudo(t.buf[at..], ipv6.pseudo(guest6, dst, ipv6.proto_udp, n), src_port, dst_port, payload.len);
        t.s.guestFrame(t.guestIp6(guest6, dst, ipv6.proto_udp, t.ttl, n), false);
    }

    fn guestTcp6(t: *T, src_port: u16, dst: ipv6.Addr, dst_port: u16, seq: u32, ack_: u32, flags: u8, data: []const u8) void {
        const at = eth.header_len + ipv6.header_len;
        @memcpy(t.buf[at + tcp.header_len ..][0..data.len], data);
        tcp.write(t.buf[at..], src_port, dst_port, .{ .seq = seq, .ack = ack_, .flags = flags, .wnd = 0xffff });
        t.s.guestFrame(t.guestIp6(guest6, dst, ipv6.proto_tcp, 64, tcp.header_len + data.len), false);
    }

    fn guestSyn6(t: *T, src_port: u16, dst: ipv6.Addr, dst_port: u16, seq: u32) void {
        const at = eth.header_len + ipv6.header_len;
        tcp.write(t.buf[at..], src_port, dst_port, .{ .seq = seq, .ack = 0, .flags = tcp.syn, .wnd = 0xffff, .syn_options = .{ .mss = 1440, .wscale = 7 } });
        t.s.guestFrame(t.guestIp6(guest6, dst, ipv6.proto_tcp, t.ttl, tcp.syn_header_len), false);
    }

    /// Takes every frame the stack has for the guest.
    fn receive(t: *T) []Got {
        t.s.poll(t.now);
        t.n_got = 0;
        while (t.n_got < t.got.len) {
            const g = &t.got[t.n_got];
            const f = t.s.nextFrame(&g.bytes) orelse break;
            g.len = f.len;
            t.n_got += 1;
        }
        return t.got[0..t.n_got];
    }
};

test "ARP, DHCP and ping on the segment" {
    const t = try T.create();
    defer t.destroy();
    // Who has 10.0.2.2? The gateway; 10.0.2.99 nobody.
    eth.write(&t.buf, eth.broadcast, guest_mac, eth.type_arp);
    arp.write(t.buf[eth.header_len..], .{ .op = arp.op_request, .sender_mac = guest_mac, .sender_ip = guest, .target_mac = @splat(0), .target_ip = gateway });
    t.s.guestFrame(t.buf[0 .. eth.header_len + arp.len], false);
    arp.write(t.buf[eth.header_len..], .{ .op = arp.op_request, .sender_mac = guest_mac, .sender_ip = guest, .target_mac = @splat(0), .target_ip = .{ 10, 0, 2, 99 } });
    t.s.guestFrame(t.buf[0 .. eth.header_len + arp.len], false);
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    const reply = arp.parse(got[0].ethOf().payload).?;
    try testing.expectEqual(arp.op_reply, reply.op);
    try testing.expectEqual(gateway, reply.sender_ip);
    try testing.expectEqual(t.s.cfg.gateway_mac, reply.sender_mac);
    try testing.expectEqual(guest_mac, got[0].ethOf().dst);

    // DHCP: DISCOVER from 0.0.0.0 to the broadcast address gets an OFFER of 10.0.2.15.
    var msg: [300]u8 = @splat(0);
    msg[0] = 1;
    msg[1] = 1;
    msg[2] = 6;
    msg[28..34].* = guest_mac;
    msg[236..240].* = .{ 99, 130, 83, 99 };
    msg[240..243].* = .{ 53, 1, dhcp.discover };
    msg[243] = 255;
    const at = eth.header_len + ipv4.header_len;
    @memcpy(t.buf[at + udp.header_len ..][0..msg.len], &msg);
    udp.write(t.buf[at..], @splat(0), ipv4.broadcast, 68, 67, msg.len);
    eth.write(&t.buf, eth.broadcast, guest_mac, eth.type_ipv4);
    ipv4.write(t.buf[eth.header_len..], @splat(0), ipv4.broadcast, ipv4.proto_udp, 1, 0, udp.header_len + msg.len);
    t.s.guestFrame(t.buf[0 .. at + udp.header_len + msg.len], false);
    got = t.receive();
    try testing.expectEqual(1, got.len);
    const d = got[0].udpOf();
    try testing.expectEqual(67, d.src_port);
    try testing.expectEqual(68, d.dst_port);
    try testing.expectEqual(dhcp.offer, d.payload[242]);
    try testing.expectEqualSlices(u8, &guest, d.payload[16..20]);
    try testing.expectEqual(gateway, got[0].ipOf().src);

    // Ping the gateway (and the DNS address): the reply echoes the data, checksum right.
    const ping = [_]u8{ 8, 0, 0, 0, 0x12, 0x34, 0, 1, 'a', 'b', 'c' };
    var icmp = ping;
    std.mem.writeInt(u16, icmp[2..4], ~ipv4.fold(ipv4.sum(0, &icmp)), .big);
    for ([_]Addr{ gateway, dns, remote }) |to| {
        @memcpy(t.buf[at..][0..icmp.len], &icmp);
        t.s.guestFrame(t.guestIp(to, ipv4.proto_icmp, icmp.len), false);
    }
    got = t.receive();
    try testing.expectEqual(2, got.len);
    const echo = got[1].ipOf();
    try testing.expectEqual(dns, echo.src);
    try testing.expectEqual(0, echo.payload[0]);
    try testing.expectEqualSlices(u8, ping[4..], echo.payload[4..]);
    try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(0, echo.payload)));
}

test "UDP: DNS to the resolver, flows, idle close, fragments" {
    const t = try T.create();
    defer t.destroy();
    // Before Wisp is up: dropped.
    t.guestUdp(4000, dns, 53, "query");
    try testing.expectEqual(0, (try t.sent()).len);
    try t.connect(128);

    t.guestUdp(4000, dns, 53, "query");
    t.guestUdp(4000, dns, 53, "again");
    t.guestUdp(4001, remote, 123, "ntp");
    const sent = try t.sent();
    try testing.expectEqual(5, sent.len);
    const c = sent[0].payload.connect;
    try testing.expectEqual(frame.StreamType.udp, c.stream_type);
    try testing.expectEqualStrings("1.1.1.1", c.hostname);
    try testing.expectEqual(53, c.port);
    try testing.expectEqualStrings("query", sent[1].payload.data);
    try testing.expectEqual(sent[0].stream_id, sent[2].stream_id);
    try testing.expectEqualStrings("93.184.215.14", sent[3].payload.connect.hostname);
    try testing.expect(sent[3].stream_id != sent[0].stream_id);

    // The answer comes from the DNS address, to the guest's port.
    try testing.expectEqual(.accepted, t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .data = "answer" } }));
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(dns, got[0].ipOf().src);
    const d = got[0].udpOf();
    try testing.expectEqual(53, d.src_port);
    try testing.expectEqual(4000, d.dst_port);
    try testing.expectEqualStrings("answer", d.payload);
    try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(ipv4.pseudo(dns, guest, ipv4.proto_udp, got[0].ipOf().payload.len), got[0].ipOf().payload)));

    // A datagram larger than the MTU arrives in fragments.
    var big: [4000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i * 7);
    _ = t.server(.{ .stream_id = sent[3].stream_id, .payload = .{ .data = &big } });
    got = t.receive();
    try testing.expectEqual(3, got.len);
    var whole: [udp.header_len + 4000]u8 = undefined;
    var off: usize = 0;
    for (got, 0..) |*g, i| {
        const p = ipv4.parse(g.ethOf().payload, false).?;
        try testing.expect(p.fragment);
        const frag = std.mem.readInt(u16, g.ethOf().payload[6..8], .big);
        try testing.expectEqual(off / 8, frag & 0x1fff);
        try testing.expectEqual(i < 2, frag & 0x2000 != 0);
        @memcpy(whole[off..][0..p.payload.len], p.payload);
        off += p.payload.len;
    }
    try testing.expectEqual(whole.len, off);
    try testing.expectEqualSlices(u8, &big, udp.parse(&whole).?.payload);

    // DNS flows close after 10 s idle, others after 60 s.
    t.now = nat.dns_idle_ms;
    const closed = try t.sent();
    try testing.expectEqual(1, closed.len);
    try testing.expectEqual(sent[0].stream_id, closed[0].stream_id);
    try testing.expectEqual(frame.CloseReason.voluntary, closed[0].payload.close);
    t.now = nat.udp_idle_ms;
    try testing.expectEqual(sent[3].stream_id, (try t.sent())[0].stream_id);
    try t.expectCounts(0, 0);
}

test "UDP: a refused flow gets the guest an ICMP port unreachable; a clean close nothing" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(128);
    t.guestUdp(5000, remote, 123, "ntp");
    t.guestUdp(5001, remote, 9999, "x");
    const sent = try t.sent();
    try testing.expectEqual(4, sent.len);
    try testing.expectEqual(.accepted, t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = .connection_refused } }));
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    const p = got[0].ipOf();
    try testing.expectEqual(ipv4.proto_icmp, p.proto);
    try testing.expectEqual(remote, p.src);
    try testing.expectEqual(guest, p.dst);
    try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(0, p.payload)));
    try testing.expectEqualSlices(u8, &.{ 3, 3 }, p.payload[0..2]);
    // The quoted datagram: from the guest's port to the remote's.
    const quoted = ipv4.parse(p.payload[8..], false).?;
    try testing.expectEqual(guest, quoted.src);
    try testing.expectEqual(remote, quoted.dst);
    try testing.expectEqual(5000, std.mem.readInt(u16, p.payload[28..30], .big));
    try testing.expectEqual(123, std.mem.readInt(u16, p.payload[30..32], .big));
    try t.expectCounts(0, 1);
    try testing.expectEqual(.accepted, t.server(.{ .stream_id = sent[2].stream_id, .payload = .{ .close = .voluntary } }));
    got = t.receive();
    try testing.expectEqual(0, got.len);
    try t.expectCounts(0, 0);
}

test "TCP through Wisp: connect, data both ways, a held packet, close" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(2);
    t.guestSyn(40000, remote, 80, 1000);
    var sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    const id = sent[0].stream_id;
    try testing.expectEqual(frame.StreamType.tcp, sent[0].payload.connect.stream_type);
    try testing.expectEqual(80, sent[0].payload.connect.port);
    // No SYN-ACK before the server confirms the stream.
    try testing.expectEqual(0, t.receive().len);
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 2 } });
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    const sa = got[0].tcpOf();
    try testing.expectEqual(tcp.syn | tcp.ack, sa.seg.flags);
    try testing.expectEqual(1001, sa.seg.ack);
    try testing.expectEqual(80, sa.src_port);
    try testing.expectEqual(40000, sa.dst_port);
    try testing.expectEqual(remote, got[0].ipOf().src);
    var ours = sa.seg.seq +% 1;

    // The request goes out as DATA; the guest gets an ACK.
    t.guestTcp(40000, remote, 80, 1001, ours, tcp.ack, "GET / HTTP/1.0\r\n\r\n");
    sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqualStrings("GET / HTTP/1.0\r\n\r\n", sent[0].payload.data);
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(1001 + 18, got[0].tcpOf().seg.ack);

    // The window allows two packets: the third piece waits for a CONTINUE.
    t.guestTcp(40000, remote, 80, 1019, ours, tcp.ack, "a");
    _ = try t.sent();
    t.guestTcp(40000, remote, 80, 1020, ours, tcp.ack, "b");
    try testing.expectEqual(0, (try t.sent()).len);
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 2 } });
    sent = try t.sent();
    try testing.expectEqualStrings("b", sent[0].payload.data);
    _ = t.receive();

    // The reply: more than the connection buffers. What doesn't fit is held until the guest
    // acknowledges what it got.
    var reply: [nat.down_size + 10_000]u8 = undefined;
    for (&reply, 0..) |*b, i| b.* = @truncate(i * 13);
    const chunk = 32 << 10;
    var fed: usize = 0;
    var held = false;
    while (fed < reply.len) {
        const n = @min(chunk, reply.len - fed);
        if (t.server(.{ .stream_id = id, .payload = .{ .data = reply[fed..][0..n] } }) == .held) {
            held = true;
            break;
        }
        fed += n;
    }
    try testing.expect(held);
    try testing.expectEqual(nat.down_size / chunk * chunk, fed);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(testing.allocator);
    while (received.items.len < reply.len) {
        got = t.receive();
        for (got) |*g| {
            const s = g.tcpOf();
            try testing.expectEqual(ours +% @as(u32, @intCast(received.items.len)), s.seg.seq);
            try received.appendSlice(testing.allocator, s.seg.data);
        }
        t.guestTcp(40000, remote, 80, 1021, ours +% @as(u32, @intCast(received.items.len)), tcp.ack, "");
        while (fed < reply.len) {
            const n = @min(chunk, reply.len - fed);
            if (t.server(.{ .stream_id = id, .payload = .{ .data = reply[fed..][0..n] } }) == .held) break;
            fed += n;
        }
    }
    try testing.expectEqualSlices(u8, &reply, received.items);
    ours +%= @intCast(reply.len);

    // The remote closes: a FIN. The guest closes too; the slot frees, no CLOSE goes back.
    _ = t.server(.{ .stream_id = id, .payload = .{ .close = .voluntary } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(tcp.fin | tcp.ack, got[0].tcpOf().seg.flags);
    t.guestTcp(40000, remote, 80, 1021, ours +% 1, tcp.ack | tcp.fin, "");
    got = t.receive();
    try testing.expectEqual(1022, got[0].tcpOf().seg.ack);
    try testing.expectEqual(0, (try t.sent()).len);
    try t.expectCounts(0, 0);
}

test "TCP: refused, not ready, the gateway, a lost WebSocket, the guest's FIN and RST" {
    const t = try T.create();
    defer t.destroy();
    // Not connected to Wisp: RST at once.
    t.guestSyn(40001, remote, 443, 50);
    var got = t.receive();
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
    try testing.expectEqual(51, got[0].tcpOf().seg.ack);

    try t.connect(128);
    // The server refuses the port: RST.
    t.guestSyn(40001, remote, 443, 50);
    var sent = try t.sent();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = .connection_refused } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
    // The policy blocks the host, or it is unreachable: an ICMP error quoting the SYN (its ports
    // and sequence number), and the connection is gone.
    for ([_]struct { frame.CloseReason, u8 }{ .{ .blocked, 13 }, .{ .unreachable_host, 1 }, .{ .connect_timeout, 1 } }) |case| {
        t.guestSyn(40001, remote, 443, 50);
        sent = try t.sent();
        _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = case[0] } });
        got = t.receive();
        try testing.expectEqual(1, got.len);
        const p = got[0].ipOf();
        try testing.expectEqual(ipv4.proto_icmp, p.proto);
        try testing.expectEqual(remote, p.src);
        try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(0, p.payload)));
        try testing.expectEqualSlices(u8, &.{ 3, case[1] }, p.payload[0..2]);
        const quoted = ipv4.parse(p.payload[8..], true).?;
        try testing.expectEqual(ipv4.proto_tcp, quoted.proto);
        try testing.expectEqual(guest, quoted.src);
        try testing.expectEqual(remote, quoted.dst);
        try testing.expectEqual(40001, std.mem.readInt(u16, quoted.payload[0..2], .big));
        try testing.expectEqual(443, std.mem.readInt(u16, quoted.payload[2..4], .big));
        try testing.expectEqual(50, std.mem.readInt(u32, quoted.payload[4..8], .big));
        try t.expectCounts(0, 0);
    }
    // Connections to the gateway itself are refused here; stray segments get an RST.
    t.guestSyn(40002, gateway, 22, 50);
    t.guestTcp(40003, remote, 80, 5, 77, tcp.ack, "x");
    got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
    try testing.expectEqual(tcp.rst, got[1].tcpOf().seg.flags);
    try testing.expectEqual(77, got[1].tcpOf().seg.seq);
    try testing.expectEqual(0, (try t.sent()).len);

    // A connection whose WebSocket goes away is reset.
    t.guestSyn(40004, remote, 80, 9);
    sent = try t.sent();
    const id = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 128 } });
    const sa = t.receive()[0].tcpOf().seg;
    t.guestTcp(40004, remote, 80, 10, sa.seq +% 1, tcp.ack, "");
    t.s.wispClosed();
    got = t.receive();
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
    _ = t.receive();
    try t.expectCounts(0, 0);

    // The guest's FIN after the exchange: the stream closes a second later, then a FIN.
    try t.connect(128);
    t.guestSyn(40005, remote, 80, 9);
    sent = try t.sent();
    const id2 = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id2, .payload = .{ .@"continue" = 128 } });
    const sa2 = t.receive()[0].tcpOf().seg;
    t.guestTcp(40005, remote, 80, 10, sa2.seq +% 1, tcp.ack, "");
    _ = t.server(.{ .stream_id = id2, .payload = .{ .data = "banner" } });
    try testing.expectEqualStrings("banner", t.receive()[0].tcpOf().seg.data);
    t.guestTcp(40005, remote, 80, 10, sa2.seq +% 7, tcp.ack | tcp.fin, "");
    _ = t.receive();
    try testing.expectEqual(0, (try t.sent()).len);
    t.now += tcp.linger_after_data_ms;
    sent = try t.sent();
    try testing.expectEqual(frame.CloseReason.voluntary, sent[0].payload.close);
    got = t.receive();
    try testing.expectEqual(tcp.fin | tcp.ack, got[0].tcpOf().seg.flags);
    t.guestTcp(40005, remote, 80, 11, sa2.seq +% 8, tcp.ack, "");
    _ = t.receive();
    try t.expectCounts(0, 0);

    // The guest resets: the stream closes at once.
    t.guestSyn(40006, remote, 80, 9);
    sent = try t.sent();
    const id3 = sent[0].stream_id;
    t.guestTcp(40006, remote, 80, 10, 0, tcp.rst, "");
    sent = try t.sent();
    try testing.expectEqual(id3, sent[0].stream_id);
    try testing.expectEqual(frame.CloseReason.voluntary, sent[0].payload.close);
    _ = t.receive();
    try t.expectCounts(0, 0);
}

test "NAT: each connection its own stream; DNS over TCP goes to the resolver" {
    const t = try T.create();
    defer t.destroy();
    t.s.cfg.resolver = .{ 9, 9, 9, 9 };
    t.s.cfg.resolver_port = 5353;
    try t.connect(128);
    t.guestSyn(50000, remote, 80, 1);
    t.guestSyn(50001, remote, 80, 1);
    t.guestSyn(50000, .{ 1, 2, 3, 4 }, 80, 1);
    t.guestSyn(50002, dns, 53, 1);
    // A retransmitted SYN opens nothing new.
    t.guestSyn(50000, remote, 80, 1);
    const sent = try t.sent();
    try testing.expectEqual(4, sent.len);
    var ids: [4]u32 = undefined;
    for (sent, &ids) |p, *id| id.* = p.stream_id;
    for (ids, 0..) |a, i| for (ids[i + 1 ..]) |b| try testing.expect(a != b);
    try testing.expectEqualStrings("1.2.3.4", sent[2].payload.connect.hostname);
    try testing.expectEqualStrings("9.9.9.9", sent[3].payload.connect.hostname);
    try testing.expectEqual(5353, sent[3].payload.connect.port);
    try t.expectCounts(4, 0);
    // Each confirmation answers its own SYN, from the address the guest used.
    _ = t.server(.{ .stream_id = ids[3], .payload = .{ .@"continue" = 128 } });
    _ = t.server(.{ .stream_id = ids[1], .payload = .{ .@"continue" = 128 } });
    const got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(50001, got[0].tcpOf().dst_port);
    try testing.expectEqual(remote, got[0].ipOf().src);
    try testing.expectEqual(50002, got[1].tcpOf().dst_port);
    try testing.expectEqual(dns, got[1].ipOf().src);
    try testing.expectEqual(53, got[1].tcpOf().src_port);
    // A protocol error from the server.
    try testing.expectEqual(.failed, t.s.wispInput("\x02\x01"));
}

test "IPv6: no router advertisements while the server can't reach IPv6" {
    const t = try T.createWith(.{});
    defer t.destroy();
    const rs = [_]u8{ ndp.type_router_solicitation, 0, 0, 0, 0, 0, 0, 0 };
    // Not connected yet: no answer.
    t.guestIcmp6(guest_link, ip6("ff02::2"), &rs);
    t.now = 3_600_000;
    try testing.expectEqual(0, t.receive().len);
    try t.connect6(false);
    t.guestIcmp6(guest_link, ip6("ff02::2"), &rs);
    t.now += 3_600_000;
    try testing.expectEqual(0, t.receive().len);
    // The gateway still answers on the link.
    const ping = [_]u8{ ndp.type_echo_request, 0, 0, 0, 0x12, 0x34, 0, 1 };
    t.guestIcmp6(guest_link, gateway_link, &ping);
    try testing.expectEqual(1, t.receive().len);
    // Another server is asked again.
    t.s.wispClosed();
    try t.connect6(true);
    try testing.expectEqual(ndp.type_router_advertisement, t.receive()[0].upper6()[0]);
}

test "IPv6: router advertisements, neighbor discovery, ping" {
    const t = try T.createWith(.{});
    defer t.destroy();
    // The server reaches IPv6: an advertisement at once, unasked.
    try t.connect6(true);
    t.now = 1000;
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(ndp.type_router_advertisement, got[0].upper6()[0]);

    // A router solicitation gets an advertisement to all nodes: the prefix, the DNS address.
    t.guestIcmp6(guest_link, ip6("ff02::2"), &.{ ndp.type_router_solicitation, 0, 0, 0, 0, 0, 0, 0 });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(eth.Mac{ 0x33, 0x33, 0, 0, 0, 1 }, got[0].ethOf().dst);
    var p = got[0].ip6Of();
    try testing.expectEqual(gateway_link, p.src);
    try testing.expectEqual(ipv6.all_nodes, p.dst);
    try testing.expectEqual(255, p.hop_limit);
    const ra = got[0].upper6();
    try testing.expectEqual(ndp.type_router_advertisement, ra[0]);
    try testing.expectEqual(ndp.router_lifetime_s, std.mem.readInt(u16, ra[6..8], .big));
    try testing.expectEqualSlices(u8, gateway6[0..8], ra[16 + 8 + 8 + 16 ..][0..8]);
    try testing.expectEqualSlices(u8, &dns6, ra[ra.len - 16 ..]);
    try testing.expectEqualSlices(u8, &t.s.cfg.gateway_mac, ra[18..24]);
    // And again every 10 minutes.
    t.now += ndp.ra_interval_ms - 1;
    try testing.expectEqual(0, t.receive().len);
    t.now += 1;
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(ndp.type_router_advertisement, got[0].upper6()[0]);

    // Who has fe80::2, 2001:db8::3? The gateway (solicited, router, override). The guest's own
    // address (duplicate address detection) and other addresses: nobody.
    var ns: [32]u8 = @splat(0);
    ns[0] = ndp.type_neighbor_solicitation;
    for ([_]ipv6.Addr{ gateway_link, dns6, guest6, ip6("2001:db8::99") }) |target| {
        ns[8..24].* = target;
        t.guestIcmp6(guest_link, target, &ns);
    }
    ns[8..24].* = guest6;
    t.guestIcmp6(ipv6.unspecified, ip6("ff02::1:ff12:3456"), &ns);
    got = t.receive();
    try testing.expectEqual(2, got.len);
    for (got, [_]ipv6.Addr{ gateway_link, dns6 }) |*g, target| {
        try testing.expectEqual(guest_mac, g.ethOf().dst);
        p = g.ip6Of();
        try testing.expectEqual(target, p.src);
        try testing.expectEqual(guest_link, p.dst);
        try testing.expectEqual(255, p.hop_limit);
        const na = g.upper6();
        try testing.expectEqual(ndp.type_neighbor_advertisement, na[0]);
        try testing.expectEqual(0xe0, na[4]);
        try testing.expectEqualSlices(u8, &target, na[8..24]);
        try testing.expectEqualSlices(u8, &t.s.cfg.gateway_mac, na[26..32]);
    }

    // Echo requests to the gateway's addresses are answered; others aren't.
    const ping = [_]u8{ ndp.type_echo_request, 0, 0, 0, 0x12, 0x34, 0, 1, 'a', 'b', 'c' };
    t.guestIcmp6(guest6, gateway6, &ping);
    t.guestIcmp6(guest_link, gateway_link, &ping);
    t.guestIcmp6(guest6, remote6, &ping);
    got = t.receive();
    try testing.expectEqual(2, got.len);
    for (got, [_]ipv6.Addr{ gateway6, gateway_link }, [_]ipv6.Addr{ guest6, guest_link }) |*g, from, to| {
        p = g.ip6Of();
        try testing.expectEqual(from, p.src);
        try testing.expectEqual(to, p.dst);
        const echo = g.upper6();
        try testing.expectEqual(ndp.type_echo_reply, echo[0]);
        try testing.expectEqualSlices(u8, ping[4..], echo[4..]);
    }

    // With IPv6 off, the guest's IPv6 frames go nowhere.
    t.s.cfg.ipv6 = false;
    t.guestIcmp6(guest_link, ip6("ff02::2"), &.{ ndp.type_router_solicitation, 0, 0, 0, 0, 0, 0, 0 });
    t.guestIcmp6(guest6, gateway6, &ping);
    try testing.expectEqual(0, t.receive().len);
}

test "IPv6: TCP and UDP through Wisp by address, DNS to the resolver, refusals" {
    const t = try T.createWith(.{});
    defer t.destroy();
    try t.connect6(true);
    _ = t.receive();
    t.guestSyn6(40000, remote6, 443, 1000);
    t.guestUdp6(4000, dns6, 53, "query");
    t.guestUdp6(4001, remote6, 123, "ntp");
    var sent = try t.sent();
    try testing.expectEqual(5, sent.len);
    try testing.expectEqual(frame.StreamType.tcp, sent[0].payload.connect.stream_type);
    try testing.expectEqualStrings("2606:2800:21f:cb07:6820:80da:af6b:8b2c", sent[0].payload.connect.hostname);
    try testing.expectEqual(443, sent[0].payload.connect.port);
    try testing.expectEqualStrings("1.1.1.1", sent[1].payload.connect.hostname);
    try testing.expectEqualStrings("query", sent[2].payload.data);
    try testing.expectEqualStrings("2606:2800:21f:cb07:6820:80da:af6b:8b2c", sent[3].payload.connect.hostname);
    const tcp_id = sent[0].stream_id;
    const dns_id = sent[1].stream_id;
    const ntp_id = sent[3].stream_id;

    // The SYN-ACK comes from the IPv6 address and offers the IPv6 MSS.
    _ = t.server(.{ .stream_id = tcp_id, .payload = .{ .@"continue" = 128 } });
    _ = t.server(.{ .stream_id = dns_id, .payload = .{ .data = "answer" } });
    var got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(dns6, got[0].ip6Of().src);
    try testing.expectEqual(guest6, got[0].ip6Of().dst);
    try testing.expectEqual(53, got[0].udp6Of().src_port);
    try testing.expectEqualStrings("answer", got[0].udp6Of().payload);
    const sa = got[1].tcp6Of();
    try testing.expectEqual(remote6, got[1].ip6Of().src);
    try testing.expectEqual(tcp.syn | tcp.ack, sa.seg.flags);
    try testing.expectEqual(1440, sa.seg.mss.?);
    const ours = sa.seg.seq +% 1;

    // Data both ways, full-sized segments within the MTU.
    t.guestTcp6(40000, remote6, 443, 1001, ours, tcp.ack, "hello");
    sent = try t.sent();
    try testing.expectEqualStrings("hello", sent[0].payload.data);
    var reply: [3000]u8 = undefined;
    for (&reply, 0..) |*b, i| b.* = @truncate(i * 5);
    _ = t.server(.{ .stream_id = tcp_id, .payload = .{ .data = &reply } });
    got = t.receive();
    var received: usize = 0;
    for (got) |*g| {
        try testing.expect(g.len <= nat.max_frame);
        const seg = g.tcp6Of().seg;
        try testing.expectEqualSlices(u8, reply[received..][0..seg.data.len], seg.data);
        received += seg.data.len;
    }
    try testing.expectEqual(reply.len, received);

    // A datagram larger than the MTU arrives in IPv6 fragments.
    var big: [4000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i * 7);
    _ = t.server(.{ .stream_id = ntp_id, .payload = .{ .data = &big } });
    got = t.receive();
    try testing.expectEqual(3, got.len);
    var whole: [udp.header_len + 4000]u8 = undefined;
    var off: usize = 0;
    for (got, 0..) |*g, i| {
        try testing.expect(g.len <= nat.max_frame);
        const p = g.ip6Of();
        try testing.expect(p.fragment);
        try testing.expectEqual(ipv6.proto_udp, p.next);
        const fh = g.ethOf().payload[ipv6.header_len..][0..8];
        try testing.expectEqual(off, std.mem.readInt(u16, fh[2..4], .big) & 0xfff8);
        try testing.expectEqual(i < 2, fh[3] & 1 != 0);
        @memcpy(whole[off..][0..p.payload.len], p.payload);
        off += p.payload.len;
    }
    try testing.expectEqual(whole.len, off);
    try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(ipv6.pseudo(remote6, guest6, ipv6.proto_udp, whole.len), &whole)));
    try testing.expectEqualSlices(u8, &big, udp.parse(&whole).?.payload);

    // The server can't reach the address: the flow gets an ICMPv6 unreachable quoting it, and so
    // does the connection's SYN.
    _ = t.server(.{ .stream_id = ntp_id, .payload = .{ .close = .unreachable_host } });
    t.guestSyn6(40001, remote6, 80, 50);
    sent = try t.sent();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = .unreachable_host } });
    got = t.receive();
    try testing.expectEqual(2, got.len);
    const icmp = got[0].upper6();
    try testing.expectEqual(remote6, got[0].ip6Of().src);
    try testing.expectEqualSlices(u8, &.{ ndp.type_unreachable, ndp.code_address_unreachable }, icmp[0..2]);
    const quoted = ipv6.parse(icmp[8..], false).?;
    try testing.expectEqual(guest6, quoted.src);
    try testing.expectEqual(remote6, quoted.dst);
    try testing.expectEqual(4001, std.mem.readInt(u16, quoted.payload[0..2], .big));
    try testing.expectEqual(123, std.mem.readInt(u16, quoted.payload[2..4], .big));
    const icmp_tcp = got[1].upper6();
    try testing.expectEqualSlices(u8, &.{ ndp.type_unreachable, ndp.code_address_unreachable }, icmp_tcp[0..2]);
    const quoted_tcp = ipv6.parse(icmp_tcp[8..], true).?;
    try testing.expectEqual(ipv6.proto_tcp, quoted_tcp.next);
    try testing.expectEqual(40001, std.mem.readInt(u16, quoted_tcp.payload[0..2], .big));
    try testing.expectEqual(80, std.mem.readInt(u16, quoted_tcp.payload[2..4], .big));
    try testing.expectEqual(50, std.mem.readInt(u32, quoted_tcp.payload[4..8], .big));

    // The segment's own addresses (the gateway, link-local, multicast) don't go out.
    t.guestSyn6(40002, gateway6, 22, 50);
    t.guestSyn6(40003, ip6("fe80::1"), 22, 50);
    t.guestUdp6(4002, ip6("ff02::1:2"), 547, "dhcpv6");
    t.guestUdp6(4003, ip6("2001:db8::99"), 9, "x");
    try testing.expectEqual(0, (try t.sent()).len);
    got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcp6Of().seg.flags);
    try testing.expectEqual(gateway6, got[0].ip6Of().src);
}

test "half-close extension: the guest's FIN goes out as a SHUTDOWN, the reply comes whenever" {
    const t = try T.create();
    defer t.destroy();
    try t.connectWith(128, true, 0);
    try testing.expect(t.s.client.half_close);
    t.guestSyn(40000, remote, 7, 1000);
    var sent = try t.sent();
    const id = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 128 } });
    const ours = t.receive()[0].tcpOf().seg.seq +% 1;
    // A request and a FIN (`printf x | nc -N`): DATA, then SHUTDOWN, in order.
    t.guestTcp(40000, remote, 7, 1001, ours, tcp.ack | tcp.fin, "x");
    sent = try t.sent();
    try testing.expectEqual(2, sent.len);
    try testing.expectEqualStrings("x", sent[0].payload.data);
    try testing.expectEqual(frame.Payload.shutdown, sent[1].payload);
    try testing.expectEqual(id, sent[1].stream_id);
    try testing.expectEqual(1003, t.receive()[0].tcpOf().seg.ack);
    // A minute later the stream is still open (without the extension it would have closed after
    // 30 s), and the answer gets through, then the remote's FIN.
    t.now += 60_000;
    try testing.expectEqual(0, (try t.sent()).len);
    _ = t.server(.{ .stream_id = id, .payload = .{ .data = "late answer" } });
    var got = t.receive();
    try testing.expectEqualStrings("late answer", got[0].tcpOf().seg.data);
    _ = t.server(.{ .stream_id = id, .payload = .{ .close = .voluntary } });
    got = t.receive();
    try testing.expectEqual(tcp.fin | tcp.ack, got[got.len - 1].tcpOf().seg.flags);
    t.guestTcp(40000, remote, 7, 1003, ours +% 12, tcp.ack, "");
    _ = t.receive();
    try testing.expectEqual(0, (try t.sent()).len);
    try t.expectCounts(0, 0);

    // A remote that never answers nor closes: the stream goes after `half_closed_idle_ms`.
    t.guestSyn(40001, remote, 7, 1000);
    sent = try t.sent();
    const id2 = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id2, .payload = .{ .@"continue" = 128 } });
    const ours2 = t.receive()[0].tcpOf().seg.seq +% 1;
    t.guestTcp(40001, remote, 7, 1001, ours2, tcp.ack | tcp.fin, "");
    sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(frame.Payload.shutdown, sent[0].payload);
    _ = t.receive();
    t.now += tcp.half_closed_idle_ms - 1;
    try testing.expectEqual(0, (try t.sent()).len);
    t.now += 1;
    sent = try t.sent();
    try testing.expectEqual(frame.CloseReason.voluntary, sent[0].payload.close);
    try testing.expectEqual(tcp.fin | tcp.ack, t.receive()[0].tcpOf().seg.flags);
}

test "ICMP extension: echo beyond the gateway, by identifier; without it, nothing" {
    const t = try T.create();
    defer t.destroy();
    try t.connectWith(128, false, frame.icmp_ipv4);
    t.guestPing(remote, 0x1234, 1);
    t.guestPing(remote, 0x1234, 2);
    t.guestPing(remote, 0x4321, 1);
    t.guestPing(gateway, 0x1234, 1);
    t.guestPing(.{ 10, 0, 2, 77 }, 0x1234, 1);
    // One stream per identifier and destination; the gateway answers itself, the segment stays.
    const sent = try t.sent();
    try testing.expectEqual(5, sent.len);
    try testing.expectEqualDeep(frame.Connect{ .stream_type = .icmp, .port = 0, .hostname = "93.184.215.14" }, sent[0].payload.connect);
    const id = sent[0].stream_id;
    try testing.expectEqual(id, sent[1].stream_id);
    try testing.expectEqual(id, sent[2].stream_id);
    try testing.expectEqualSlices(u8, &.{ 8, 0 }, sent[1].payload.data[0..2]);
    try testing.expectEqual(2, std.mem.readInt(u16, sent[2].payload.data[6..8], .big));
    try testing.expect(sent[3].stream_id != id);
    try testing.expectEqual(frame.StreamType.icmp, sent[3].payload.connect.stream_type);
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(gateway, got[0].ipOf().src);
    try testing.expectEqual(2, t.s.counts().icmp);

    // The reply comes with the server socket's identifier and checksum: the guest gets its own.
    var reply = [_]u8{ 0, 0, 0xde, 0xad, 0x99, 0x99, 0, 2, 'p', 'i', 'n', 'g' };
    _ = t.server(.{ .stream_id = id, .payload = .{ .data = &reply } });
    // Not an echo reply: dropped.
    reply[0] = 3;
    _ = t.server(.{ .stream_id = id, .payload = .{ .data = &reply } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    const p = got[0].ipOf();
    try testing.expectEqual(ipv4.proto_icmp, p.proto);
    try testing.expectEqual(remote, p.src);
    try testing.expectEqual(guest, p.dst);
    try testing.expectEqual(0xffff, ipv4.fold(ipv4.sum(0, p.payload)));
    try testing.expectEqualSlices(u8, &.{ 0, 0 }, p.payload[0..2]);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0, 2, 'p', 'i', 'n', 'g' }, p.payload[4..]);

    // Idle flows close.
    t.now += nat.icmp_idle_ms;
    const closed = try t.sent();
    try testing.expectEqual(2, closed.len);
    try testing.expectEqual(frame.CloseReason.voluntary, closed[0].payload.close);
    try testing.expectEqual(0, t.s.counts().icmp);

    // A server that can't ping IPv4 (or doesn't have the extension): pings go nowhere, silently.
    for ([_]u8{ frame.icmp_ipv6, 0 }) |families| {
        try t.connectWith(128, false, families);
        t.guestPing(remote, 0x1234, 3);
        try testing.expectEqual(0, (try t.sent()).len);
        try testing.expectEqual(0, t.receive().len);
    }
}

test "ICMP extension: ICMPv6 echo" {
    const t = try T.createWith(.{});
    defer t.destroy();
    try t.connectWith(128, false, frame.icmp_ipv4 | frame.icmp_ipv6);
    // No probe in this test.
    t.s.reach6 = .no;
    const ping = [_]u8{ ndp.type_echo_request, 0, 0, 0, 0x12, 0x34, 0, 7, 'v', '6' };
    t.guestIcmp6(guest6, remote6, &ping);
    // Multicast and the segment stay here.
    t.guestIcmp6(guest6, ip6("ff02::1"), &ping);
    t.guestIcmp6(guest6, ip6("2001:db8::99"), &ping);
    const sent = try t.sent();
    try testing.expectEqual(2, sent.len);
    try testing.expectEqualDeep(frame.Connect{ .stream_type = .icmp, .port = 0, .hostname = "2606:2800:21f:cb07:6820:80da:af6b:8b2c" }, sent[0].payload.connect);
    try testing.expectEqualSlices(u8, &.{ ndp.type_echo_request, 0 }, sent[1].payload.data[0..2]);
    try testing.expectEqualSlices(u8, ping[4..], sent[1].payload.data[4..]);
    const reply = [_]u8{ ndp.type_echo_reply, 0, 0, 0, 0x77, 0x77, 0, 7, 'v', '6' };
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .data = &reply } });
    const got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(remote6, got[0].ip6Of().src);
    try testing.expectEqual(guest6, got[0].ip6Of().dst);
    const m = got[0].upper6();
    try testing.expectEqual(ndp.type_echo_reply, m[0]);
    try testing.expectEqualSlices(u8, ping[4..], m[4..]);
}

test "downlink half-close extension: the remote's FIN as a SHUTDOWN, the guest's data after it" {
    const t = try T.create();
    defer t.destroy();
    try t.connectExt(128, .{ .downlink_half_close = true });
    try testing.expect(t.s.client.downlink_half_close);
    t.guestSyn(40000, remote, 7, 1000);
    var sent = try t.sent();
    const id = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 128 } });
    const ours = t.receive()[0].tcpOf().seg.seq +% 1;
    t.guestTcp(40000, remote, 7, 1001, ours, tcp.ack, "");
    // The remote sends, then shuts its sending side down: the data, then a FIN.
    _ = t.server(.{ .stream_id = id, .payload = .{ .data = "hello" } });
    _ = t.server(.{ .stream_id = id, .payload = .shutdown });
    var got = t.receive();
    try testing.expectEqualStrings("hello", got[0].tcpOf().seg.data);
    try testing.expect(got[got.len - 1].tcpOf().seg.flags & tcp.fin != 0);
    t.guestTcp(40000, remote, 7, 1001, ours +% 6, tcp.ack, "");
    _ = t.receive();
    // The guest goes on sending for minutes (more than `fin_wait_ms` in all): its data goes out on
    // the same stream.
    for (0..3) |i| {
        t.now += 100_000;
        t.guestTcp(40000, remote, 7, 1001 + @as(u32, @intCast(i)) * 5, ours +% 6, tcp.ack | tcp.psh, "after");
        sent = try t.sent();
        try testing.expectEqual(1, sent.len);
        try testing.expectEqual(id, sent[0].stream_id);
        try testing.expectEqualStrings("after", sent[0].payload.data);
        got = t.receive();
        try testing.expectEqual(1, got.len);
        try testing.expectEqual(tcp.ack, got[0].tcpOf().seg.flags);
    }
    try t.expectCounts(1, 0);
    // Then its FIN: once it is acknowledged, the stream closes (the server sends what it has
    // first, then closes the socket).
    t.guestTcp(40000, remote, 7, 1016, ours +% 6, tcp.ack | tcp.fin, "");
    got = t.receive();
    try testing.expectEqual(1017, got[0].tcpOf().seg.ack);
    sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(frame.CloseReason.voluntary, sent[0].payload.close);
    try t.expectCounts(0, 0);

    // A SHUTDOWN while a DATA packet is held: it waits its turn with the host (web/net.js), so
    // the FIN still comes after all the data. Without the extension a SHUTDOWN means nothing.
    try t.connect(128);
    t.guestSyn(40001, remote, 7, 1000);
    sent = try t.sent();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .@"continue" = 128 } });
    _ = t.receive();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .shutdown });
    got = t.receive();
    try testing.expectEqual(0, got.len);
}

/// The ICMP message of a frame the guest got, with its checksum checked, and the source.
fn icmpOf(g: *const Got) struct { src: Addr, m: []const u8 } {
    const p = g.ipOf();
    std.debug.assert(p.proto == ipv4.proto_icmp);
    std.debug.assert(ipv4.fold(ipv4.sum(0, p.payload)) == 0xffff);
    return .{ .src = p.src, .m = p.payload };
}

test "ICMP errors extension: errors from beyond for UDP and pings, the guest's TTLs" {
    const t = try T.create();
    defer t.destroy();
    try t.connectExt(128, .{ .icmp = frame.icmp_ipv4, .icmp_errors = true });
    try testing.expect(t.s.client.icmp_errors);
    const router: Addr = .{ 192, 0, 2, 1 };

    // TTL 1: the gateway is the first hop, the guest gets a time exceeded from it at once.
    t.ttl = 1;
    t.guestUdp(40000, remote, 33434, "probe");
    t.guestPing(remote, 0x1234, 1);
    try testing.expectEqual(0, (try t.sent()).len);
    var got = t.receive();
    try testing.expectEqual(2, got.len);
    for (got, [_]u8{ ipv4.proto_udp, ipv4.proto_icmp }) |*g, proto| {
        const e = icmpOf(g);
        try testing.expectEqual(gateway, e.src);
        try testing.expectEqualSlices(u8, &.{ 11, 0 }, e.m[0..2]);
        const quoted = ipv4.parse(e.m[8..], false).?;
        try testing.expectEqual(guest, quoted.src);
        try testing.expectEqual(remote, quoted.dst);
        try testing.expectEqual(proto, quoted.proto);
    }
    try testing.expectEqual(40000, std.mem.readInt(u16, icmpOf(&got[0]).m[28..30], .big));
    try testing.expectEqual(33434, std.mem.readInt(u16, icmpOf(&got[0]).m[30..32], .big));
    try testing.expectEqualSlices(u8, &.{ 8, 0 }, icmpOf(&got[1]).m[28..30]);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0, 1 }, icmpOf(&got[1]).m[32..36]);

    // TTL 3: out with 2 (HOP_LIMIT before the datagram, only when it changes); 64: the server's
    // default again.
    t.ttl = 3;
    t.guestUdp(40000, remote, 33435, "probe");
    t.guestUdp(40000, remote, 33435, "probe");
    t.guestPing(remote, 0x1234, 2);
    var sent = try t.sent();
    try testing.expectEqual(7, sent.len);
    const udp_id = sent[0].stream_id;
    try testing.expectEqual(frame.Payload{ .hop_limit = 2 }, sent[1].payload);
    try testing.expectEqualStrings("probe", sent[2].payload.data);
    try testing.expectEqualStrings("probe", sent[3].payload.data);
    const ping_id = sent[4].stream_id;
    try testing.expectEqual(frame.StreamType.icmp, sent[4].payload.connect.stream_type);
    try testing.expectEqual(frame.Payload{ .hop_limit = 2 }, sent[5].payload);
    t.ttl = 64;
    t.guestUdp(40000, remote, 33435, "probe");
    sent = try t.sent();
    try testing.expectEqual(2, sent.len);
    try testing.expectEqual(frame.Payload{ .hop_limit = 0 }, sent[0].payload);

    // The errors: from the router that sent them, quoting the guest's packet (the echo request
    // with the sequence number the server says).
    _ = t.server(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router, .original = "probe" } } });
    _ = t.server(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 3, .from = &remote } } });
    _ = t.server(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 0, .from = "" } } });
    _ = t.server(.{ .stream_id = ping_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router, .original = &.{ 8, 0, 0xaa, 0xbb, 0x77, 0x77, 0, 2 } } } });
    _ = t.server(.{ .stream_id = ping_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 4, .info = 1400, .from = &router } } });
    // Not ICMP errors, or an address of the other family: dropped.
    _ = t.server(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 0, .code = 0, .from = &router } } });
    _ = t.server(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 1, .from = &ip6("2001:db8::1") } } });
    got = t.receive();
    try testing.expectEqual(5, got.len);
    const expected = [_]struct { Addr, [2]u8 }{ .{ router, .{ 11, 0 } }, .{ remote, .{ 3, 3 } }, .{ gateway, .{ 3, 0 } }, .{ router, .{ 11, 0 } }, .{ router, .{ 3, 4 } } };
    for (got, expected, 0..) |*g, want, i| {
        const e = icmpOf(g);
        try testing.expectEqual(want[0], e.src);
        try testing.expectEqualSlices(u8, &want[1], e.m[0..2]);
        if (i < 3) {
            try testing.expectEqual(40000, std.mem.readInt(u16, e.m[28..30], .big));
            try testing.expectEqual(33435, std.mem.readInt(u16, e.m[30..32], .big));
        } else {
            try testing.expectEqualSlices(u8, &.{ 8, 0 }, e.m[28..30]);
            try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0, 2 }, e.m[32..36]);
        }
    }
    // "Fragmentation needed" carries the next-hop MTU.
    try testing.expectEqual(1400, std.mem.readInt(u16, icmpOf(&got[4]).m[6..8], .big));
    // The flows stay.
    try t.expectCounts(0, 1);
    try testing.expectEqual(1, t.s.counts().icmp);

    // A ping the server can't send (the policy, no route): an unreachable from the gateway,
    // quoting the last request.
    _ = t.server(.{ .stream_id = ping_id, .payload = .{ .close = .blocked } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(gateway, icmpOf(&got[0]).src);
    try testing.expectEqualSlices(u8, &.{ 3, 13 }, icmpOf(&got[0]).m[0..2]);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0, 2 }, icmpOf(&got[0]).m[32..36]);
    try testing.expectEqual(0, t.s.counts().icmp);

    // Without the extension: TTLs don't matter, errors and failed pings go unreported.
    try t.connectExt(128, .{ .icmp = frame.icmp_ipv4 });
    t.ttl = 1;
    t.guestUdp(40000, remote, 33434, "probe");
    t.guestPing(remote, 0x1234, 3);
    sent = try t.sent();
    try testing.expectEqual(4, sent.len);
    for (sent) |p| try testing.expect(p.payload != .hop_limit);
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router } } });
    _ = t.server(.{ .stream_id = sent[2].stream_id, .payload = .{ .close = .blocked } });
    try testing.expectEqual(0, t.receive().len);
}

test "ICMP errors extension: IPv6" {
    const t = try T.createWith(.{});
    defer t.destroy();
    try t.connectExt(128, .{ .icmp = frame.icmp_ipv6, .icmp_errors = true });
    t.s.reach6 = .no;
    const router6 = ip6("2001:db8:ffff::1");
    t.ttl = 1;
    t.guestUdp6(40000, remote6, 33434, "probe");
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(gateway6, got[0].ip6Of().src);
    var m = got[0].upper6();
    try testing.expectEqualSlices(u8, &.{ 3, 0 }, m[0..2]);
    try testing.expectEqual(ipv6.proto_udp, m[8 + 6]);
    // The quote goes on into the datagram (busybox's traceroute6 matches by its start).
    try testing.expectEqualStrings("probe", m[56..]);
    t.ttl = 2;
    t.guestUdp6(40000, remote6, 33434, "probe");
    const sent = try t.sent();
    try testing.expectEqual(3, sent.len);
    try testing.expectEqual(frame.Payload{ .hop_limit = 1 }, sent[1].payload);
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 1, .code = 4, .from = &router6, .original = "probe" } } });
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 2, .code = 0, .info = 1280, .from = &router6 } } });
    // An IPv4 address for an IPv6 flow: dropped.
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 1, .code = 4, .from = &remote } } });
    got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(router6, got[0].ip6Of().src);
    try testing.expectEqual(guest6, got[0].ip6Of().dst);
    m = got[0].upper6();
    try testing.expectEqualSlices(u8, &.{ 1, 4 }, m[0..2]);
    const quoted = ipv6.parse(m[8..], false).?;
    try testing.expectEqual(guest6, quoted.src);
    try testing.expectEqual(remote6, quoted.dst);
    try testing.expectEqual(40000, std.mem.readInt(u16, m[48..50], .big));
    try testing.expectEqualStrings("probe", m[56..]);
    try testing.expectEqual(1280, std.mem.readInt(u32, got[1].upper6()[4..8], .big));
}

/// The TCP header an ICMP error to the guest quotes (IPv4): its ports and sequence number, and the
/// quoted IP header's identification.
fn quotedTcp(g: *const Got) struct { src: Addr, type_code: [2]u8, id: u16, src_port: u16, dst_port: u16, seq: u32 } {
    const e = icmpOf(g);
    const quoted = ipv4.parse(e.m[8..], false).?;
    std.debug.assert(quoted.proto == ipv4.proto_tcp and std.mem.eql(u8, &quoted.src, &guest));
    const h = e.m[28..];
    return .{
        .src = e.src,
        .type_code = e.m[0..2].*,
        .id = quoted.id,
        .src_port = std.mem.readInt(u16, h[0..2], .big),
        .dst_port = std.mem.readInt(u16, h[2..4], .big),
        .seq = std.mem.readInt(u32, h[4..8], .big),
    };
}

test "TCP ICMP errors extension: traceroute's probes, errors for connects" {
    const t = try T.create();
    defer t.destroy();
    try t.connectExt(128, .{ .tcp_icmp_errors = true });
    try testing.expect(t.s.client.tcp_icmp_errors and !t.s.client.icmp_errors);
    const router: Addr = .{ 192, 0, 2, 1 };

    // TTL 1: a time exceeded from the gateway, quoting the SYN; nothing for the server.
    t.ttl = 1;
    t.guestSyn(50000, remote, 80, 1000);
    try testing.expectEqual(0, (try t.sent()).len);
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    var q = quotedTcp(&got[0]);
    try testing.expectEqual(gateway, q.src);
    try testing.expectEqual([2]u8{ 11, 0 }, q.type_code);
    try testing.expectEqual(.{ 1, 50000, 80, 1000 }, .{ q.id, q.src_port, q.dst_port, q.seq });
    try t.expectCounts(0, 0);

    // TTL 3: out with 2; a router's time exceeded reaches the guest from it, and the CLOSE after
    // it nothing more (no RST: that would be the destination's answer).
    t.ttl = 3;
    t.guestSyn(50001, remote, 80, 2000);
    var sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(2, sent[0].payload.connect_hop_limit.hop_limit);
    try testing.expectEqualStrings("93.184.215.14", sent[0].payload.connect_hop_limit.connect.hostname);
    try testing.expectEqual(80, sent[0].payload.connect_hop_limit.connect.port);
    var id = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router } } });
    _ = t.server(.{ .stream_id = id, .payload = .{ .close = .unreachable_host } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    q = quotedTcp(&got[0]);
    try testing.expectEqual(router, q.src);
    try testing.expectEqual([2]u8{ 11, 0 }, q.type_code);
    try testing.expectEqual(.{ 50001, 2000 }, .{ q.src_port, q.seq });
    try t.expectCounts(0, 0);
    // (The engine closed the stream at the error; the server's CLOSE crossed it.)
    try testing.expectEqual(frame.Packet{ .stream_id = id, .payload = .{ .close = .voluntary } }, (try t.sent())[0]);

    // The destination answers: its SYN-ACK; the guest's RST (traceroute has no socket) ends it.
    t.ttl = 9;
    t.guestSyn(50002, remote, 80, 3000);
    sent = try t.sent();
    try testing.expectEqual(8, sent[0].payload.connect_hop_limit.hop_limit);
    id = sent[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 128 } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    const synack = got[0].tcpOf();
    try testing.expectEqual(tcp.syn | tcp.ack, synack.seg.flags);
    try testing.expectEqual(3001, synack.seg.ack);
    t.guestTcp(50002, remote, 80, 3001, 0, tcp.rst, "");
    sent = try t.sent();
    try testing.expectEqual(frame.Payload{ .close = .voluntary }, sent[0].payload);
    try t.expectCounts(0, 0);

    // A refused port is the destination's answer too (an RST); the policy or no way there an
    // unreachable from the gateway; no answer in time (or too many probes) nothing at all.
    for ([_]struct { frame.CloseReason, ?u8 }{ .{ .connection_refused, null }, .{ .blocked, 13 }, .{ .unreachable_host, 1 }, .{ .connect_timeout, null }, .{ .throttled, null } }, 0..) |case, i| {
        t.guestSyn(50003 + @as(u16, @intCast(i)), remote, 80, 4000);
        sent = try t.sent();
        _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = case[0] } });
        got = t.receive();
        if (case[0] == .connection_refused) {
            try testing.expectEqual(1, got.len);
            try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
            try testing.expectEqual(4001, got[0].tcpOf().seg.ack);
        } else if (case[1]) |code| {
            try testing.expectEqual(1, got.len);
            q = quotedTcp(&got[0]);
            try testing.expectEqual(gateway, q.src);
            try testing.expectEqual([2]u8{ 3, code }, q.type_code);
        } else try testing.expectEqual(0, got.len);
        // (The slot is free at the next poll.)
        t.s.poll(t.now);
        try t.expectCounts(0, 0);
    }

    // tcptraceroute: every probe from the same ports, with the same sequence number. A new TTL
    // is a new probe (the last one's stream closed); the same SYN again changes nothing.
    t.ttl = 3;
    t.guestSyn(50010, remote, 443, 5000);
    sent = try t.sent();
    const first = sent[0].stream_id;
    t.guestSyn(50010, remote, 443, 5000);
    try testing.expectEqual(0, (try t.sent()).len);
    t.ttl = 4;
    t.guestSyn(50010, remote, 443, 5000);
    sent = try t.sent();
    try testing.expectEqual(2, sent.len);
    try testing.expectEqual(frame.Packet{ .stream_id = first, .payload = .{ .close = .voluntary } }, sent[0]);
    try testing.expectEqual(3, sent[1].payload.connect_hop_limit.hop_limit);
    try t.expectCounts(1, 0);
    // The first one's late error is for a stream that is gone.
    _ = t.server(.{ .stream_id = first, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router } } });
    try testing.expectEqual(0, t.receive().len);
    _ = t.server(.{ .stream_id = sent[1].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router } } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(.{ 50010, 443, 5000 }, .{ quotedTcp(&got[0]).src_port, quotedTcp(&got[0]).dst_port, quotedTcp(&got[0]).seq });
    try t.expectCounts(0, 0);
    _ = t.server(.{ .stream_id = sent[1].stream_id, .payload = .{ .close = .unreachable_host } });
    try testing.expectEqual(1, (try t.sent()).len);

    // A probe the server never answers is given up, without a word to the guest.
    t.guestSyn(50011, remote, 443, 6000);
    _ = try t.sent();
    t.now += nat.probe_timeout_ms + 1;
    try testing.expectEqual(0, t.receive().len);
    try testing.expectEqual(frame.Payload{ .close = .voluntary }, (try t.sent())[0].payload);
    try t.expectCounts(0, 0);

    // The guest's own connections (TTL 64): a plain CONNECT; an error from a router that ends the
    // connect reaches the guest from it, and nothing after it.
    t.ttl = 64;
    t.guestSyn(50012, remote, 443, 7000);
    sent = try t.sent();
    try testing.expectEqual(frame.StreamType.tcp, sent[0].payload.connect.stream_type);
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 13, .from = &router } } });
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = .unreachable_host } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(router, quotedTcp(&got[0]).src);
    try testing.expectEqual([2]u8{ 3, 13 }, quotedTcp(&got[0]).type_code);
    try testing.expectEqual(7000, quotedTcp(&got[0]).seq);
    try t.expectCounts(0, 0);
    _ = try t.sent();
    // Once connected, an error is no longer for the connect: dropped.
    t.guestSyn(50013, remote, 443, 8000);
    sent = try t.sent();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .@"continue" = 128 } });
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 1, .from = &router } } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(tcp.syn | tcp.ack, got[0].tcpOf().seg.flags);
    // DNS over TCP to the gateway's address is no probe, whatever the TTL.
    t.ttl = 2;
    t.guestSyn(50014, dns, 53, 9000);
    sent = try t.sent();
    try testing.expectEqual(frame.StreamType.tcp, sent[0].payload.connect.stream_type);

    // Without the extension: TTLs don't matter, errors for TCP streams are ignored. (The new
    // WebSocket reset the last two connections.)
    try t.connectExt(128, .{ .icmp_errors = true });
    try testing.expectEqual(2, t.receive().len);
    t.ttl = 1;
    t.guestSyn(50020, remote, 80, 1000);
    sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(frame.StreamType.tcp, sent[0].payload.connect.stream_type);
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = &router } } });
    try testing.expectEqual(0, t.receive().len);
}

test "TCP ICMP errors extension: IPv6" {
    const t = try T.createWith(.{});
    defer t.destroy();
    try t.connectExt(128, .{ .tcp_icmp_errors = true });
    t.s.reach6 = .no;
    const router6 = ip6("2001:db8:ffff::1");
    t.ttl = 1;
    t.guestSyn6(50000, remote6, 80, 1000);
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(gateway6, got[0].ip6Of().src);
    var m = got[0].upper6();
    try testing.expectEqualSlices(u8, &.{ 3, 0 }, m[0..2]);
    try testing.expectEqual(ipv6.proto_tcp, m[8 + 6]);
    try testing.expectEqual(50000, std.mem.readInt(u16, m[48..50], .big));
    try testing.expectEqual(1000, std.mem.readInt(u32, m[52..56], .big));
    t.ttl = 5;
    t.guestSyn6(50001, remote6, 80, 2000);
    const sent = try t.sent();
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(4, sent[0].payload.connect_hop_limit.hop_limit);
    try testing.expectEqualStrings("2606:2800:21f:cb07:6820:80da:af6b:8b2c", sent[0].payload.connect_hop_limit.connect.hostname);
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 0, .from = &router6 } } });
    // An IPv4 address for an IPv6 stream: dropped (the connection stays until its CLOSE).
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 0, .from = &remote } } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(router6, got[0].ip6Of().src);
    m = got[0].upper6();
    try testing.expectEqualSlices(u8, &.{ 3, 0 }, m[0..2]);
    try testing.expectEqual(50001, std.mem.readInt(u16, m[48..50], .big));
    try testing.expectEqual(2000, std.mem.readInt(u32, m[52..56], .big));
    try t.expectCounts(0, 0);
    // The CLOSE of a stream the server closed too: it ignores it.
    try testing.expectEqual(frame.Payload{ .close = .voluntary }, (try t.sent())[0].payload);
}

test "UDP: with every flow taken, the one quiet for longest makes room" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(128);
    var first: u32 = 0;
    for (0..nat.max_udp) |i| {
        t.now += 1;
        t.guestUdp(@intCast(10000 + i), remote, 9, "x");
        const sent = try t.sent();
        if (i == 0) first = sent[0].stream_id;
    }
    try t.expectCounts(0, nat.max_udp);
    t.guestUdp(10000, remote, 9, "again");
    t.guestUdp(20000, remote, 9, "new");
    const sent = try t.sent();
    try testing.expectEqual(4, sent.len);
    try testing.expectEqual(first, sent[0].stream_id);
    // The second flow was the quietest then.
    try testing.expectEqual(frame.CloseReason.voluntary, sent[1].payload.close);
    try testing.expectEqualStrings("new", sent[3].payload.data);
    try t.expectCounts(0, nat.max_udp);
}

test "TCP: segments larger than the MSS for a card that takes them, checksums left to the guest" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(16);
    t.guestSyn(40000, remote, 80, 1000);
    const id = (try t.sent())[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 16 } });
    const ours = t.receive()[0].tcpOf().seg.seq +% 1;
    t.guestTcp(40000, remote, 80, 1001, ours, tcp.ack, "");
    // The guest's window: 0xffff << 7.
    var reply: [200_000]u8 = undefined;
    for (&reply, 0..) |*b, i| b.* = @truncate(i * 7);
    var fed: usize = 0;
    while (fed < reply.len) {
        const n = @min(32 << 10, reply.len - fed);
        try testing.expectEqual(.accepted, t.server(.{ .stream_id = id, .payload = .{ .data = reply[fed..][0..n] } }));
        fed += n;
    }
    t.s.poll(t.now);
    var out: [nat.max_large_frame]u8 = undefined;
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(testing.allocator);
    var large: usize = 0;
    while (t.s.nextFrameWith(&out, .{ .large4 = true, .partial_csum = true })) |f| {
        const p = ipv4.parse(eth.parse(f.bytes).?.payload, false).?;
        try testing.expect(f.partial);
        try testing.expectEqual(eth.header_len + ipv4.header_len, f.l4_at);
        try testing.expectEqual(eth.header_len + ipv4.header_len + tcp.header_len, f.headers);
        try testing.expect(!f.ipv6);
        // The checksum: the pseudo-header's sum, not complemented.
        try testing.expectEqual(ipv4.fold(ipv4.pseudo(p.src, p.dst, ipv4.proto_tcp, p.payload.len)), std.mem.readInt(u16, p.payload[16..18], .big));
        const s = tcp.parse(p.payload).?;
        try testing.expect(s.seg.data.len <= nat.max_large_payload);
        try testing.expectEqual(s.seg.data.len > 1460, f.large);
        if (f.large) {
            large += 1;
            try testing.expectEqual(1460, f.mss);
        }
        try testing.expectEqual(ours +% @as(u32, @intCast(received.items.len)), s.seg.seq);
        try received.appendSlice(testing.allocator, s.seg.data);
    }
    try testing.expectEqualSlices(u8, &reply, received.items);
    // 200 000 bytes in four frames: three of 65 475 bytes and the rest (3 575, more than the MSS).
    try testing.expectEqual(4, large);
    // Without the offload: segments of the MSS with full checksums, as before.
    t.guestTcp(40000, remote, 80, 1001, ours +% @as(u32, reply.len), tcp.ack, "");
    _ = t.server(.{ .stream_id = id, .payload = .{ .data = reply[0..5000] } });
    const got = t.receive();
    try testing.expectEqual(4, got.len);
    try testing.expectEqual(1460, got[0].tcpOf().seg.data.len);
}

test "downlink flow control extension: the window, CREDIT for what the guest takes" {
    const t = try T.create();
    defer t.destroy();
    try t.connectExt(16, .{ .downlink_credit = true });
    try testing.expect(t.s.client.credit);
    try testing.expectEqual(nat.credit_window, t.s.client.credit_window);
    t.guestSyn(40000, remote, 80, 1000);
    const id = (try t.sent())[0].stream_id;
    _ = t.server(.{ .stream_id = id, .payload = .{ .@"continue" = 16 } });
    const ours = t.receive()[0].tcpOf().seg.seq +% 1;
    t.guestTcp(40000, remote, 80, 1001, ours, tcp.ack, "");
    // The server sends a buffer's worth: it all fits (more of the window would be held).
    var reply: [nat.down_size]u8 = undefined;
    for (&reply, 0..) |*b, i| b.* = @truncate(i * 3);
    var fed: usize = 0;
    while (fed < reply.len) : (fed += 32 << 10) {
        try testing.expectEqual(.accepted, t.server(.{ .stream_id = id, .payload = .{ .data = reply[fed..][0 .. 32 << 10] } }));
    }
    try testing.expectEqual(0, (try t.sent()).len);
    // CREDIT once the guest took a step's worth, for all it took.
    var acked: u32 = 0;
    var credited: u64 = 0;
    while (acked < reply.len) {
        const got = t.receive();
        for (got) |*g| acked += @intCast(g.tcpOf().seg.data.len);
        t.guestTcp(40000, remote, 80, 1001, ours +% acked, tcp.ack, "");
        for (try t.sent()) |p| {
            try testing.expectEqual(id, p.stream_id);
            try testing.expect(p.payload.credit >= nat.credit_step);
            credited += p.payload.credit;
            try testing.expectEqual(@as(u64, acked), credited);
        }
    }
    try testing.expectEqual(nat.down_size, credited);
}

/// A stream into the guest: the other side of it, and the guest's.
const In = struct {
    t: *T,
    id: u32,
    /// The gateway's port, and the guest's.
    from: u16 = 0,
    port: u16,
    /// The guest's next sequence number, and the gateway's.
    seq: u32 = 9000,
    ack: u32 = 0,

    /// Opens it: the gateway's SYN reaches the guest.
    fn open(t: *T, n: u32, port: u16) !In {
        const id = wisp.inbound_bit | n;
        try testing.expectEqual(.accepted, t.s.connectGuest(id, port, 4));
        var in: In = .{ .t = t, .id = id, .port = port };
        try in.syn();
        return in;
    }

    fn syn(in: *In) !void {
        const got = in.t.receive();
        try testing.expectEqual(1, got.len);
        const s = got[0].tcpOf();
        try testing.expectEqual(gateway, got[0].ipOf().src);
        try testing.expectEqual(guest, got[0].ipOf().dst);
        try testing.expectEqual(in.port, s.dst_port);
        try testing.expect(s.src_port >= 49152);
        try testing.expectEqual(tcp.syn, s.seg.flags);
        try testing.expectEqual(1460, s.seg.mss.?);
        in.from = s.src_port;
        in.ack = s.seg.seq +% 1;
    }

    fn guestSends(in: *In, flags: u8, data: []const u8) void {
        in.t.guestTcp(in.port, gateway, in.from, in.seq, in.ack, flags, data);
        in.seq +%= @intCast(data.len + @intFromBool(flags & (tcp.syn | tcp.fin) != 0));
    }

    /// The guest takes it, and the opener hears so.
    fn accept(in: *In) !void {
        in.guestSends(tcp.syn | tcp.ack, "");
        const out = try in.t.sent();
        try testing.expectEqual(1, out.len);
        try testing.expectEqual(in.id, out[0].stream_id);
        try testing.expectEqual(1 << 20, out[0].payload.@"continue");
    }

    fn say(in: *In, payload: frame.Payload) !void {
        try testing.expectEqual(.accepted, in.t.server(.{ .stream_id = in.id, .payload = payload }));
    }

    fn expectClosed(in: *In, reason: frame.CloseReason) !void {
        const out = try in.t.sent();
        try testing.expectEqual(1, out.len);
        try testing.expectEqual(in.id, out[0].stream_id);
        try testing.expectEqual(reason, out[0].payload.close);
        // (After the RST, if one is due.)
        _ = in.t.receive();
        in.t.s.poll(in.t.now);
        try in.t.expectCounts(0, 0);
    }
};

test "into the guest: data both ways, both half-closes, with a server without extensions" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(128);
    var in: In = try .open(t, 1, 22);
    // Nothing goes to the opener until the guest took it; what it sent already follows the SYN.
    try testing.expectEqual(0, (try t.sent()).len);
    try in.say(.{ .data = "early" });
    try testing.expectEqual(0, t.receive().len);
    try in.accept();
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("early", got[0].tcpOf().seg.data);
    try testing.expectEqual(in.seq, got[0].tcpOf().seg.ack);
    in.ack +%= 5;
    in.guestSends(tcp.ack, "SSH-2.0");
    var out = try t.sent();
    try testing.expectEqual(1, out.len);
    try testing.expectEqualStrings("SSH-2.0", out[0].payload.data);
    // The guest's FIN: a SHUTDOWN, and the opener's data still reaches it.
    in.guestSends(tcp.ack | tcp.fin, "bye");
    out = try t.sent();
    try testing.expectEqual(2, out.len);
    try testing.expectEqualStrings("bye", out[0].payload.data);
    try testing.expectEqual(frame.PacketType.shutdown, out[1].packetType());
    _ = t.receive();
    try in.say(.{ .data = "late" });
    try in.say(.shutdown);
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqualStrings("late", got[0].tcpOf().seg.data);
    try testing.expect(got[0].tcpOf().seg.flags & tcp.fin != 0);
    try testing.expectEqual(0, (try t.sent()).len);
    in.ack +%= 5;
    in.guestSends(tcp.ack, "");
    try in.expectClosed(.voluntary);
    try testing.expectEqual(1, t.s.stats.tcp_inbound);
    try testing.expectEqual(0, t.s.stats.tcp_opened);
}

test "into the guest: the opener's FIN first; the windows both ways" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(128);
    var in: In = try .open(t, 2, 80);
    try in.accept();
    _ = t.receive();
    // The guest's data goes out as far as the opener's window (4 packets), then as it grows.
    for (0..6) |_| {
        in.guestSends(tcp.ack, "x");
        t.s.poll(t.now);
    }
    var out = try t.sent();
    try testing.expectEqual(4, out.len);
    try in.say(.{ .@"continue" = 4 });
    out = try t.sent();
    try testing.expectEqual(1, out.len);
    try testing.expectEqualStrings("xx", out[0].payload.data);
    // The opener's data beyond the guest's buffer is held, and CREDIT says what the guest took.
    const chunk: [64 << 10]u8 = @splat('d');
    for (0..4) |_| try in.say(.{ .data = &chunk });
    try testing.expectEqual(.held, t.server(.{ .stream_id = in.id, .payload = .{ .data = &chunk } }));
    try testing.expectEqual(0, t.s.roomFor(in.id));
    _ = t.receive();
    in.ack +%= 32 << 10;
    in.guestSends(tcp.ack, "");
    out = try t.sent();
    try testing.expectEqual(1, out.len);
    try testing.expectEqual(32 << 10, out[0].payload.credit);
    try testing.expectEqual(32 << 10, t.s.roomFor(in.id));
    // The opener is gone, with data on its way: the guest gets that and the FIN, and what it still
    // sends an RST.
    try in.say(.{ .close = .voluntary });
    while (true) {
        const got = t.receive();
        if (got.len == 0) break;
        for (got) |*g| in.ack +%= @intCast(g.tcpOf().seg.data.len);
        in.guestSends(tcp.ack, "");
        if (got[got.len - 1].tcpOf().seg.flags & tcp.fin != 0) break;
    }
    in.guestSends(tcp.ack, "more");
    const got = t.receive();
    try testing.expect(got[got.len - 1].tcpOf().seg.flags & tcp.rst != 0);
    try testing.expectEqual(0, (try t.sent()).len);
    try t.expectCounts(0, 0);
}

test "into the guest: refused, rejected by its firewall, no answer, reset, no room" {
    const t = try T.create();
    defer t.destroy();
    // No connection to a server: at once.
    try testing.expectEqual(.accepted, t.s.connectGuest(wisp.inbound_bit, 22, 4));
    try testing.expectEqual(frame.CloseReason.unreachable_host, (try t.sent())[0].payload.close);
    try t.connect(128);
    // Nobody listens.
    var in: In = try .open(t, 1, 22);
    in.guestSends(tcp.rst | tcp.ack, "");
    try in.expectClosed(.connection_refused);
    // An ICMP error about the SYN: the firewall. (One about another SYN isn't.)
    for ([_]struct { code: u8, reason: frame.CloseReason }{ .{ .code = 3, .reason = .connection_refused }, .{ .code = 13, .reason = .blocked } }) |c| {
        in = try .open(t, 2, 23);
        for ([_]u32{ 1, 0 }) |off| {
            const at = eth.header_len + ipv4.header_len;
            const m = t.buf[at..][0 .. 8 + ipv4.header_len + 8];
            m[0..8].* = .{ 3, c.code, 0, 0, 0, 0, 0, 0 };
            ipv4.write(m[8..], gateway, guest, ipv4.proto_tcp, 0, 0x4000, tcp.syn_header_len);
            const quoted = m[8 + ipv4.header_len ..];
            std.mem.writeInt(u16, quoted[0..2], in.from, .big);
            std.mem.writeInt(u16, quoted[2..4], 23, .big);
            std.mem.writeInt(u32, quoted[4..8], in.ack -% 1 +% off, .big);
            t.s.guestFrame(t.guestIp(gateway, ipv4.proto_icmp, m.len), false);
            if (off == 1) try testing.expectEqual(0, (try t.sent()).len);
        }
        try in.expectClosed(c.reason);
        try testing.expectEqual(0, t.receive().len);
    }
    // No answer: the SYN again, then the end.
    in = try .open(t, 3, 24);
    t.now += 1000;
    try in.syn();
    t.now += 30_000;
    try in.expectClosed(.connect_timeout);
    // The opener gives up first: an RST, if the guest took it meanwhile.
    in = try .open(t, 4, 25);
    try in.say(.{ .close = .network_error });
    try testing.expectEqual(tcp.rst | tcp.ack, t.receive()[0].tcpOf().seg.flags);
    // The guest resets an open one.
    in = try .open(t, 5, 26);
    try in.accept();
    _ = t.receive();
    in.guestSends(tcp.rst, "");
    try in.expectClosed(.network_error);
    // A bad id, one in use, no port.
    in = try .open(t, 6, 27);
    try testing.expectEqual(.failed, t.s.connectGuest(in.id, 28, 4));
    try testing.expectEqual(.failed, t.s.connectGuest(7, 28, 4));
    try testing.expectEqual(.failed, t.s.connectGuest(wisp.inbound_bit | 7, 0, 4));
    // Half of the connections at most.
    for (1..wisp.max_inbound) |i| _ = try In.open(t, 100 + @as(u32, @intCast(i)), 27);
    try testing.expectEqual(.accepted, t.s.connectGuest(wisp.inbound_bit | 99, 27, 4));
    const out = try t.sent();
    try testing.expectEqual(1, out.len);
    try testing.expectEqual(frame.CloseReason.throttled, out[0].payload.close);
    t.guestSyn(40000, remote, 80, 1000);
    try testing.expectEqual(1, (try t.sent()).len);
    // The outbox is full: later.
    while (t.s.client.room(200 << 10)) _ = t.s.client.refuse(0, .unknown);
    t.s.client.out_len = t.s.client.out.len;
    try testing.expectEqual(.held, t.s.connectGuest(wisp.inbound_bit | 99, 27, 4));
}

test "into the guest: the gateway's ports, and one the guest still has for an older connection" {
    const t = try T.create();
    defer t.destroy();
    try t.connect(128);
    // Connections to one port of the guest have different ports of the gateway.
    var first: In = try .open(t, 1, 80);
    const isn = t.s.isn;
    try first.accept();
    _ = t.receive();
    // The same number comes up again: the next free port.
    t.s.isn = (isn -% 12_345) *% modInverse(1_103_515_245);
    var second: In = try .open(t, 2, 80);
    try testing.expectEqual(if (first.from == 0xffff) 49152 else first.from + 1, second.from);
    try second.accept();
    _ = t.receive();
    // To another port of the guest it is free.
    t.s.isn = (isn -% 12_345) *% modInverse(1_103_515_245);
    try testing.expectEqual(first.from, (try In.open(t, 3, 81)).from);
    // A SYN of the guest's from there doesn't touch the connection.
    t.guestSyn(80, gateway, first.from, 77);
    _ = t.receive();
    first.guestSends(tcp.ack, "still here");
    try testing.expectEqualStrings("still here", (try t.sent())[0].payload.data);
}

/// 1/a mod 2^32.
fn modInverse(a: u32) u32 {
    var x: u32 = a;
    for (0..5) |_| x *%= 2 -% a *% x;
    return x;
}

test "into the guest: a snapshot taken with a connection open" {
    // The guest goes on with its end of the connection, the gateway of the page that resumes it
    // starts over (the stack isn't part of a snapshot).
    const before = try T.create();
    defer before.destroy();
    try before.connect(128);
    var in: In = try .open(before, 1, 22);
    try in.accept();
    const t = try T.create();
    defer t.destroy();
    in.t = t;
    // What the guest sends on it gets an RST, before the page is connected and after.
    in.guestSends(tcp.ack, "x");
    var got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(tcp.rst, got[0].tcpOf().seg.flags);
    try testing.expectEqual(in.ack, got[0].tcpOf().seg.seq);
    try t.connect(128);
    // The new gateway may pick the same port while the guest still has the old connection there: the
    // guest answers the SYN with an ACK of that one, which ends it, and takes the next SYN.
    try testing.expectEqual(.accepted, t.s.connectGuest(in.id, 22, 4));
    const old_ack = in.ack;
    try in.syn();
    t.guestTcp(22, gateway, in.from, in.seq, old_ack +% 1000, tcp.ack, "");
    got = t.receive();
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(tcp.rst, got[0].tcpOf().seg.flags);
    try testing.expectEqual(old_ack +% 1000, got[0].tcpOf().seg.seq);
    try testing.expectEqual(tcp.syn, got[1].tcpOf().seg.flags);
    in.seq = 50_000;
    try in.accept();
}

test "into the guest: random segments and packets keep the stack sane" {
    const t = try T.create();
    defer t.destroy();
    var prng: std.Random.DefaultPrng = .init(0x269);
    const r = prng.random();
    try t.connect(16);
    var data: [600]u8 = @splat('r');
    var ins: [6]In = undefined;
    for (&ins, 0..) |*in, i| in.* = .{ .t = t, .id = wisp.inbound_bit | @as(u32, @intCast(i)), .port = 22 };
    for (0..20_000) |_| {
        const in = &ins[r.uintLessThan(usize, ins.len)];
        t.now += r.uintLessThan(u16, 300);
        switch (r.uintLessThan(u8, 8)) {
            0, 1 => if (t.s.client.find(in.id) == null) {
                try testing.expectEqual(.accepted, t.s.connectGuest(in.id, in.port, r.uintLessThan(u32, 5)));
                for (t.receive()) |*g| {
                    const s = g.tcpOf();
                    if (s.seg.flags != tcp.syn) continue;
                    in.from = s.src_port;
                    in.ack = s.seg.seq +% 1;
                }
                if (r.boolean()) in.guestSends(tcp.syn | tcp.ack, "");
            },
            2, 3, 4 => {
                const flags: u8 = if (r.uintLessThan(u8, 4) == 0) r.int(u8) & 0x1f else tcp.ack;
                if (r.uintLessThan(u8, 6) == 0) in.ack +%= r.uintLessThan(u32, 2000);
                in.guestSends(flags, data[0..r.uintLessThan(usize, data.len)]);
            },
            5, 6 => _ = t.server(.{ .stream_id = in.id, .payload = switch (r.uintLessThan(u8, 8)) {
                0 => .shutdown,
                1 => .{ .close = if (r.boolean()) .voluntary else .network_error },
                2 => .{ .@"continue" = r.uintLessThan(u32, 8) },
                3 => .{ .credit = 5 },
                else => .{ .data = data[0..r.uintLessThan(usize, data.len)] },
            } }),
            else => {
                _ = t.receive();
                t.s.poll(t.now);
            },
        }
        t.s.client.drained();
    }
    // Everything ends: the streams' slots are free again.
    t.s.wispClosed();
    _ = t.receive();
    t.s.poll(t.now);
    try t.expectCounts(0, 0);
    for (ins) |in| try testing.expectEqual(null, t.s.client.find(in.id));
}
