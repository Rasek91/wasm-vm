//! The network stack (nat.zig) between a fake guest, which sends and parses Ethernet frames, and
//! a fake Wisp server, which reads the outbox and answers with packets.

const std = @import("std");
const wisp = @import("wisp_client");
const frame = wisp.frame;
const nat = @import("nat.zig");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");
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
};

const T = struct {
    s: nat.Stack,
    now: i64 = 0,
    buf: [70000]u8 = undefined,
    got: [64]Got = undefined,
    n_got: usize = 0,
    packets: [64]frame.Packet = undefined,
    /// Copies of the packets the client sent.
    arena: std.heap.ArenaAllocator,

    fn create() !*T {
        const t = try testing.allocator.create(T);
        t.* = .{ .s = undefined, .arena = .init(testing.allocator) };
        t.s.init(.{});
        return t;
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
        t.s.wispOpen();
        var exts: [16]u8 = undefined;
        var n = try frame.putExtension(&exts, 0, .udp, "");
        n = try frame.putExtension(&exts, n, .stream_confirmation, "");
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
    // The server refuses (policy, unreachable, ...): RST.
    t.guestSyn(40001, remote, 443, 50);
    var sent = try t.sent();
    _ = t.server(.{ .stream_id = sent[0].stream_id, .payload = .{ .close = .blocked } });
    got = t.receive();
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(tcp.rst | tcp.ack, got[0].tcpOf().seg.flags);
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
