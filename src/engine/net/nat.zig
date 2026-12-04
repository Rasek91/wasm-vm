//! The guest's network: a user-space TCP/IP stack and NAT behind its virtio-net, with Wisp as
//! the way out. The guest sees one Ethernet segment with a gateway (QEMU's user networking
//! addresses: 10.0.2.2, DNS 10.0.2.3, the guest 10.0.2.15/24):
//! - ARP: the gateway answers for its addresses.
//! - DHCP (dhcp.zig): the guest gets its address, the gateway and the DNS server.
//! - ICMP: echo requests to the gateway and the DNS address are answered; ICMP can't go out over
//!   Wisp, so pings elsewhere get nothing.
//! - TCP to anywhere else is terminated here (tcp.zig) and each connection becomes one Wisp TCP
//!   stream to its destination; UDP flows (guest port, destination) one Wisp UDP stream each.
//!   Connections to the gateway itself are refused.
//! - DNS: what the guest sends to the DNS address (port 53, UDP or TCP) goes to the resolver
//!   (`Config.resolver`, default 1.1.1.1:53), and the replies come back from the DNS address.
//!
//! The host feeds the guest's frames to `guestFrame`, the server's Wisp messages to `wispInput`,
//! calls `poll` regularly with the time, sends what collects in the outbox (`client.outbox`)
//! and asks for frames for the guest with `nextFrame` while the guest has receive buffers:
//! control frames (ARP, DHCP, ICMP, UDP, RSTs) wait in a queue, TCP segments are made on demand
//! from the connections in turn. A Wisp DATA packet that doesn't fit into its connection's
//! buffer is `held`: the host keeps it, and the stream's packets after it, and offers it again
//! later (the server has no flow control towards the client).
//!
//! A UDP flow the server refuses (CLOSE with connection refused, host unreachable, blocked) gets
//! the guest an ICMP destination unreachable for it, so its socket sees the error at once.
//!
//! Not handled: IP fragments from the guest (dropped; replies to the guest are fragmented),
//! IPv6, and ICMP beyond the gateway.

const std = @import("std");
const wisp = @import("wisp_client");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");
const arp = @import("arp.zig");
const udp = @import("udp.zig");
const dhcp = @import("dhcp.zig");
const tcp = @import("tcp.zig");
const Ring = @import("ring.zig").Ring;
const Addr = ipv4.Addr;
const CloseReason = wisp.frame.CloseReason;

pub const Config = struct {
    guest_mac: eth.Mac = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    gateway_mac: eth.Mac = .{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 },
    gateway: Addr = .{ 10, 0, 2, 2 },
    dns: Addr = .{ 10, 0, 2, 3 },
    guest: Addr = .{ 10, 0, 2, 15 },
    netmask: Addr = .{ 255, 255, 255, 0 },
    resolver: Addr = .{ 1, 1, 1, 1 },
    resolver_port: u16 = 53,
};

pub const max_tcp = 64;
pub const max_udp = 64;
/// Per connection: bytes from the guest on their way out, bytes for the guest until it has
/// acknowledged them.
pub const up_size = 64 << 10;
pub const down_size = 256 << 10;
pub const outbox_size = 1 << 20;
/// Control frames waiting for the guest's receive buffers.
pub const frames_size = 256 << 10;
/// Ethernet + IPv4 + TCP/UDP headers of a full-sized frame, and its size.
pub const max_frame = eth.header_len + 1500;
const tcp_payload_at = eth.header_len + ipv4.header_len + tcp.header_len;
/// The largest UDP payload.
pub const max_datagram = 65507;
pub const udp_idle_ms = 60_000;
pub const dns_idle_ms = 10_000;

/// Wisp stream users: the connection's index, with this bit for UDP flows.
const udp_user = 0x8000_0000;

/// What became of a Wisp message.
pub const Feed = enum(u32) {
    accepted = 0,
    /// A DATA packet for a connection without room for it: offer it again later, and the
    /// stream's DATA and CLOSE packets after it only after it.
    held = 1,
    /// The server broke the protocol: drop the connection.
    failed = 2,
};

pub const Stats = struct {
    frames_in: u64 = 0,
    frames_out: u64 = 0,
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,
    dropped: u64 = 0,
    tcp_opened: u64 = 0,
    udp_opened: u64 = 0,
    /// Payload bytes through Wisp streams: to the remotes and from them.
    up: u64 = 0,
    down: u64 = 0,
    held: u64 = 0,
};

const TcpEntry = struct {
    conn: tcp.Conn,
    /// The destination as the guest addressed it (the DNS address for DNS over TCP).
    addr: Addr = @splat(0),
    port: u16 = 0,
    guest_port: u16 = 0,
    /// The Wisp stream while it is open (0: none, or it is closed).
    stream: u32 = 0,
};

const UdpFlow = struct {
    /// 0: the slot is free.
    stream: u32 = 0,
    guest_port: u16 = 0,
    addr: Addr = @splat(0),
    port: u16 = 0,
    last: i64 = 0,
};

pub const Stack = struct {
    cfg: Config,
    client: wisp.Client,
    tcp: [max_tcp]TcpEntry,
    udp: [max_udp]UdpFlow,
    frames: Ring,
    now: i64,
    ip_id: u16,
    isn: u32,
    next_tcp: usize,
    stats: Stats,
    up_bufs: [max_tcp][up_size]u8,
    down_bufs: [max_tcp][down_size]u8,
    out_buf: [outbox_size]u8,
    frames_buf: [frames_size]u8,
    /// A whole UDP datagram for the guest, before it is cut into fragments.
    datagram: [udp.header_len + max_datagram]u8,
    scratch: [max_frame]u8,

    /// Sets the stack up in place (the buffers aren't touched: it's large).
    pub fn init(s: *Stack, cfg: Config) void {
        s.cfg = cfg;
        s.client = .init(&s.out_buf);
        for (&s.tcp, 0..) |*e, i| e.* = .{ .conn = .init(&s.up_bufs[i], &s.down_bufs[i]) };
        s.udp = @splat(.{});
        s.frames = .{ .buf = &s.frames_buf };
        s.now = 0;
        s.ip_id = 0;
        s.isn = 0x1234_5678;
        s.next_tcp = 0;
        s.stats = .{};
    }

    /// The WebSocket is open: start the Wisp handshake.
    pub fn wispOpen(s: *Stack) void {
        s.wispClosed();
        s.client.open();
    }

    /// The WebSocket is gone, and every stream with it: connections are reset, flows dropped.
    pub fn wispClosed(s: *Stack) void {
        s.client.reset();
        for (&s.tcp) |*e| {
            e.stream = 0;
            e.conn.abort();
        }
        s.udp = @splat(.{});
    }

    /// Handles a message from the Wisp server.
    pub fn wispInput(s: *Stack, bytes: []const u8) Feed {
        const ev = s.client.receive(bytes) catch return .failed;
        switch (ev) {
            .none, .ready, .window => {},
            .connected => |user| if (user & udp_user == 0) s.tcp[user].conn.connected(s.now),
            .data => |d| {
                if (d.user & udp_user != 0) {
                    s.stats.down += d.bytes.len;
                    s.udpDown(&s.udp[d.user & ~@as(u32, udp_user)], d.bytes);
                    return .accepted;
                }
                const e = &s.tcp[d.user];
                if (e.conn.state == .closed) return .accepted;
                if (d.bytes.len > down_size) {
                    // Larger than the buffer ever gets: it can never be taken.
                    e.conn.abort();
                    s.closeStream(e, .client_error);
                    return .accepted;
                }
                if (!e.conn.remoteData(s.now, d.bytes)) {
                    s.stats.held += 1;
                    return .held;
                }
                s.stats.down += d.bytes.len;
            },
            .closed => |c| {
                if (c.user & udp_user != 0) {
                    const flow = &s.udp[c.user & ~@as(u32, udp_user)];
                    const code: ?u8 = switch (c.reason) {
                        .connection_refused => 3, // port unreachable
                        .unreachable_host, .connect_timeout => 1, // host unreachable
                        .blocked => 13, // administratively prohibited
                        else => null,
                    };
                    if (code) |k| s.icmpUnreachable(flow, k);
                    flow.* = .{};
                } else {
                    const e = &s.tcp[c.user];
                    e.stream = 0;
                    e.conn.remoteClosed(c.reason == .voluntary);
                }
            },
        }
        return .accepted;
    }

    /// Handles a frame from the guest. `gso`: a segmentation-offload frame (its IP total length
    /// may not cover it).
    pub fn guestFrame(s: *Stack, bytes: []const u8, gso: bool) void {
        s.stats.frames_in += 1;
        s.stats.bytes_in += bytes.len;
        const f = eth.parse(bytes) orelse return s.drop();
        switch (f.ethertype) {
            eth.type_arp => s.handleArp(f),
            eth.type_ipv4 => {
                const p = ipv4.parse(f.payload, gso) orelse return s.drop();
                if (p.fragment or !std.mem.eql(u8, &f.src, &s.cfg.guest_mac)) return s.drop();
                switch (p.proto) {
                    ipv4.proto_icmp => s.handleIcmp(p),
                    ipv4.proto_udp => s.handleUdp(p),
                    ipv4.proto_tcp => s.handleTcp(p),
                    else => s.drop(),
                }
            },
            else => s.drop(),
        }
    }

    fn drop(s: *Stack) void {
        s.stats.dropped += 1;
    }

    /// Timers, the streams' traffic and the slots of finished connections. Call regularly with
    /// the time in milliseconds (on a monotonic clock).
    pub fn poll(s: *Stack, now: i64) void {
        s.now = now;
        for (&s.tcp) |*e| {
            const c = &e.conn;
            if (c.state == .free) continue;
            c.tick(now);
            if (c.wantsStreamClose(now)) {
                s.closeStream(e, .voluntary);
                if (e.stream == 0) c.remoteClosed(true);
            }
            // Data from the guest for a stream that is gone: it can't be delivered.
            if (e.stream == 0 and c.up.len > 0) c.abort();
            if (c.state == .closed) s.closeStream(e, .voluntary);
            s.flushUp(e);
            if (c.finished()) {
                s.closeStream(e, .voluntary);
                if (e.stream == 0) c.state = .free;
            }
        }
        for (&s.udp) |*u| {
            if (u.stream == 0) continue;
            const idle: i64 = if (u.port == 53) dns_idle_ms else udp_idle_ms;
            if (now - u.last >= idle and s.client.close(u.stream, .voluntary)) u.* = .{};
        }
    }

    /// Sends what the guest wrote, as far as the stream's window and the outbox allow.
    fn flushUp(s: *Stack, e: *TcpEntry) void {
        const c = &e.conn;
        while (e.stream != 0 and c.up.len > 0) {
            const n = @min(c.up.len, wisp.max_data);
            const parts = c.up.slices(0, n);
            if (!s.client.send(e.stream, &parts)) return;
            s.stats.up += n;
            c.drained(n);
        }
    }

    fn closeStream(s: *Stack, e: *TcpEntry, reason: CloseReason) void {
        if (e.stream == 0) return;
        if (s.client.close(e.stream, reason)) e.stream = 0;
    }

    /// The next frame for the guest, written into `out` (`max_frame` bytes at least).
    pub fn nextFrame(s: *Stack, out: []u8) ?[]u8 {
        if (s.frames.len > 0) {
            var len: [2]u8 = undefined;
            s.frames.copy(0, &len);
            const n = std.mem.readInt(u16, &len, .little);
            s.frames.copy(2, out[0..n]);
            s.frames.discard(2 + n);
            return s.sent(out[0..n]);
        }
        for (0..max_tcp) |i| {
            const index = (s.next_tcp + i) % max_tcp;
            const e = &s.tcp[index];
            if (e.conn.state == .free) continue;
            const o = e.conn.output(s.now, out[tcp_payload_at..][0..tcp.max_mss]) orelse continue;
            s.next_tcp = index + 1;
            return s.sent(s.tcpFrame(out, e.addr, e.port, e.guest_port, o));
        }
        return null;
    }

    fn sent(s: *Stack, f: []u8) []u8 {
        s.stats.frames_out += 1;
        s.stats.bytes_out += f.len;
        return f;
    }

    /// Wraps the segment `o` (payload in place at `tcp_payload_at`) into a frame from
    /// `addr`:`port`.
    fn tcpFrame(s: *Stack, out: []u8, addr: Addr, port: u16, guest_port: u16, o: tcp.Out) []u8 {
        const at = eth.header_len + ipv4.header_len;
        const len = o.headerLen() + o.len;
        tcp.write(out[at..], port, guest_port, o);
        const c = ~ipv4.fold(ipv4.sum(ipv4.pseudo(addr, s.cfg.guest, ipv4.proto_tcp, len), out[at..][0..len]));
        std.mem.writeInt(u16, out[at + 16 ..][0..2], c, .big);
        s.ipHeader(out, addr, s.cfg.guest, ipv4.proto_tcp, 0x4000, len);
        eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
        return out[0 .. at + len];
    }

    fn ipHeader(s: *Stack, out: []u8, src: Addr, dst: Addr, proto: u8, frag: u16, len: usize) void {
        ipv4.write(out[eth.header_len..], src, dst, proto, s.ip_id, frag, len);
        s.ip_id +%= 1;
    }

    /// Queues a control frame; dropped if the queue is full.
    fn queue(s: *Stack, f: []const u8) void {
        if (s.frames.free() < 2 + f.len) return s.drop();
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(f.len), .little);
        s.frames.write(&len);
        s.frames.write(f);
    }

    fn isOurs(s: *const Stack, a: Addr) bool {
        return std.mem.eql(u8, &a, &s.cfg.gateway) or std.mem.eql(u8, &a, &s.cfg.dns);
    }

    /// Addresses that stay on the segment: the subnet, broadcast and multicast.
    fn isLocal(s: *const Stack, a: Addr) bool {
        if (a[0] >= 224) return true;
        for (a, s.cfg.guest, s.cfg.netmask) |x, g, m| {
            if (x & m != g & m) return false;
        }
        return true;
    }

    fn handleArp(s: *Stack, f: eth.Frame) void {
        const p = arp.parse(f.payload) orelse return s.drop();
        if (p.op != arp.op_request or !s.isOurs(p.target_ip)) return;
        const out = &s.scratch;
        eth.write(out, p.sender_mac, s.cfg.gateway_mac, eth.type_arp);
        arp.write(out[eth.header_len..], .{
            .op = arp.op_reply,
            .sender_mac = s.cfg.gateway_mac,
            .sender_ip = p.target_ip,
            .target_mac = p.sender_mac,
            .target_ip = p.sender_ip,
        });
        s.queue(out[0 .. eth.header_len + arp.len]);
    }

    fn handleIcmp(s: *Stack, p: ipv4.Packet) void {
        // Echo requests to the gateway's addresses.
        const m = p.payload;
        if (m.len < 8 or m[0] != 8 or !s.isOurs(p.dst)) return s.drop();
        const at = eth.header_len + ipv4.header_len;
        if (at + m.len > max_frame) return s.drop();
        const out = &s.scratch;
        @memcpy(out[at..][0..m.len], m);
        out[at] = 0; // echo reply
        out[at + 2] = 0;
        out[at + 3] = 0;
        std.mem.writeInt(u16, out[at + 2 ..][0..2], ~ipv4.fold(ipv4.sum(0, out[at..][0..m.len])), .big);
        s.ipHeader(out, p.dst, s.cfg.guest, ipv4.proto_icmp, 0, m.len);
        eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
        s.queue(out[0 .. at + m.len]);
    }

    /// An ICMP destination unreachable (`code`) for the flow's datagrams, from its destination:
    /// it quotes an IP and UDP header like theirs, which is what the guest matches it by.
    fn icmpUnreachable(s: *Stack, flow: *const UdpFlow, code: u8) void {
        const at = eth.header_len + ipv4.header_len;
        const len = 8 + ipv4.header_len + udp.header_len;
        const out = &s.scratch;
        const m = out[at..][0..len];
        @memset(m[0..8], 0);
        m[0] = 3;
        m[1] = code;
        ipv4.write(m[8..], s.cfg.guest, flow.addr, ipv4.proto_udp, 0, 0x4000, udp.header_len);
        std.mem.writeInt(u16, m[28..30], flow.guest_port, .big);
        std.mem.writeInt(u16, m[30..32], flow.port, .big);
        std.mem.writeInt(u16, m[32..34], udp.header_len, .big);
        std.mem.writeInt(u16, m[34..36], 0, .big);
        std.mem.writeInt(u16, m[2..4], ~ipv4.fold(ipv4.sum(0, m)), .big);
        s.ipHeader(out, flow.addr, s.cfg.guest, ipv4.proto_icmp, 0, len);
        eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
        s.queue(out[0 .. at + len]);
    }

    fn handleUdp(s: *Stack, p: ipv4.Packet) void {
        const d = udp.parse(p.payload) orelse return s.drop();
        if (d.dst_port == dhcp.server_port) return s.handleDhcp(d);
        var dst = p.dst;
        var port = d.dst_port;
        if (std.mem.eql(u8, &p.dst, &s.cfg.dns) and d.dst_port == 53) {
            dst = s.cfg.resolver;
            port = s.cfg.resolver_port;
        } else if (s.isLocal(p.dst) or std.mem.eql(u8, &p.dst, &ipv4.broadcast)) {
            return s.drop();
        }
        const flow = s.findFlow(d.src_port, p.dst, d.dst_port) orelse s.openFlow(d.src_port, p.dst, d.dst_port, dst, port) orelse return s.drop();
        flow.last = s.now;
        if (!s.client.send(flow.stream, &.{d.payload})) return s.drop();
        s.stats.up += d.payload.len;
    }

    fn findFlow(s: *Stack, guest_port: u16, addr: Addr, port: u16) ?*UdpFlow {
        for (&s.udp) |*u| {
            if (u.stream != 0 and u.guest_port == guest_port and u.port == port and std.mem.eql(u8, &u.addr, &addr)) return u;
        }
        return null;
    }

    fn openFlow(s: *Stack, guest_port: u16, addr: Addr, port: u16, remote: Addr, remote_port: u16) ?*UdpFlow {
        const index = for (s.udp, 0..) |u, i| {
            if (u.stream == 0) break i;
        } else return null;
        var host: [16]u8 = undefined;
        const stream = s.client.connect(.udp, hostName(&host, remote), remote_port, udp_user | @as(u32, @intCast(index))) orelse return null;
        s.udp[index] = .{ .stream = stream, .guest_port = guest_port, .addr = addr, .port = port, .last = s.now };
        s.stats.udp_opened += 1;
        return &s.udp[index];
    }

    /// A datagram from the flow's remote: to the guest, in fragments if needed.
    fn udpDown(s: *Stack, flow: *UdpFlow, payload: []const u8) void {
        if (payload.len > max_datagram) return s.drop();
        flow.last = s.now;
        const total = udp.header_len + payload.len;
        @memcpy(s.datagram[udp.header_len..][0..payload.len], payload);
        udp.write(&s.datagram, flow.addr, s.cfg.guest, flow.port, flow.guest_port, payload.len);
        s.sendIp(flow.addr, ipv4.proto_udp, s.datagram[0..total]);
    }

    /// Queues an IP packet to the guest, cut into fragments of at most 1480 bytes if needed.
    fn sendIp(s: *Stack, src: Addr, proto: u8, payload: []const u8) void {
        const at = eth.header_len + ipv4.header_len;
        const max = max_frame - at;
        const id = s.ip_id;
        var off: usize = 0;
        while (true) {
            const n = @min(payload.len - off, max);
            const last = off + n == payload.len;
            const out = &s.scratch;
            @memcpy(out[at..][0..n], payload[off..][0..n]);
            const more: u16 = if (last) 0 else 0x2000;
            const frag: u16 = if (last and off == 0) 0x4000 else @as(u16, @intCast(off / 8)) | more;
            ipv4.write(out[eth.header_len..], src, s.cfg.guest, proto, id, frag, n);
            eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
            s.queue(out[0 .. at + n]);
            off += n;
            if (last) break;
        }
        s.ip_id +%= 1;
    }

    fn handleDhcp(s: *Stack, d: udp.Datagram) void {
        var reply: [576]u8 = undefined;
        const r = dhcp.answer(.{ .server = s.cfg.gateway, .guest = s.cfg.guest, .netmask = s.cfg.netmask, .dns = s.cfg.dns }, d.payload, &reply) orelse return;
        const at = eth.header_len + ipv4.header_len;
        const out = &s.scratch;
        @memcpy(out[at + udp.header_len ..][0..r.len], reply[0..r.len]);
        udp.write(out[at..], s.cfg.gateway, r.dst_ip, dhcp.server_port, dhcp.client_port, r.len);
        ipv4.write(out[eth.header_len..], s.cfg.gateway, r.dst_ip, ipv4.proto_udp, s.ip_id, 0, udp.header_len + r.len);
        s.ip_id +%= 1;
        eth.write(out, r.dst_mac, s.cfg.gateway_mac, eth.type_ipv4);
        s.queue(out[0 .. at + udp.header_len + r.len]);
    }

    fn handleTcp(s: *Stack, p: ipv4.Packet) void {
        const t = tcp.parse(p.payload) orelse return s.drop();
        const seg = t.seg;
        const e = s.findTcp(t.src_port, p.dst, t.dst_port) orelse return s.newTcp(p, t);
        const c = &e.conn;
        if (seg.flags & tcp.syn != 0 and seg.flags & tcp.ack == 0 and c.state != .connecting and c.state != .syn_received) {
            // The guest reuses the port pair: the old connection is over.
            s.closeStream(e, .voluntary);
            c.state = .free;
            e.stream = 0;
            return s.newTcp(p, t);
        }
        if (c.input(s.now, seg) == .reset) s.closeStream(e, .voluntary);
        if (e.stream == 0 and c.up.len > 0) c.abort();
        s.flushUp(e);
    }

    fn findTcp(s: *Stack, guest_port: u16, addr: Addr, port: u16) ?*TcpEntry {
        for (&s.tcp) |*e| {
            if (e.conn.state != .free and e.guest_port == guest_port and e.port == port and std.mem.eql(u8, &e.addr, &addr)) return e;
        }
        return null;
    }

    /// A segment for no connection: a SYN opens one; anything else but an RST gets an RST.
    fn newTcp(s: *Stack, p: ipv4.Packet, t: tcp.Parsed) void {
        const seg = t.seg;
        if (seg.flags & tcp.rst != 0) return;
        if (seg.flags & tcp.syn == 0 or seg.flags & tcp.ack != 0) return s.reset(p, t);
        var remote = p.dst;
        var remote_port = t.dst_port;
        if (std.mem.eql(u8, &p.dst, &s.cfg.dns) and t.dst_port == 53) {
            remote = s.cfg.resolver;
            remote_port = s.cfg.resolver_port;
        } else if (s.isLocal(p.dst)) {
            return s.reset(p, t);
        }
        if (!s.client.ready()) return s.reset(p, t);
        const index = for (s.tcp, 0..) |e, i| {
            if (e.conn.state == .free) break i;
        } else return s.reset(p, t);
        var host: [16]u8 = undefined;
        const stream = s.client.connect(.tcp, hostName(&host, remote), remote_port, @intCast(index)) orelse return s.reset(p, t);
        const e = &s.tcp[index];
        e.addr = p.dst;
        e.port = t.dst_port;
        e.guest_port = t.src_port;
        e.stream = stream;
        s.isn = s.isn *% 1_103_515_245 +% 12_345 +% @as(u32, @truncate(@as(u64, @bitCast(s.now))));
        e.conn.open(s.now, seg, s.isn);
        if (s.client.find(stream).?.connected) e.conn.connected(s.now);
        s.stats.tcp_opened += 1;
    }

    /// Answers a segment with an RST (RFC 9293 3.10.7.1).
    fn reset(s: *Stack, p: ipv4.Packet, t: tcp.Parsed) void {
        const seg = t.seg;
        var len: u32 = @intCast(seg.data.len);
        if (seg.flags & tcp.syn != 0) len += 1;
        if (seg.flags & tcp.fin != 0) len += 1;
        const o: tcp.Out = if (seg.flags & tcp.ack != 0)
            .{ .seq = seg.ack, .ack = 0, .flags = tcp.rst, .wnd = 0 }
        else
            .{ .seq = 0, .ack = seg.seq +% len, .flags = tcp.rst | tcp.ack, .wnd = 0 };
        s.queue(s.tcpFrame(&s.scratch, p.dst, t.dst_port, t.src_port, o));
    }

    /// Live connections and flows.
    pub fn counts(s: *const Stack) struct { tcp: u32, udp: u32 } {
        var n: u32 = 0;
        for (&s.tcp) |*e| {
            if (e.conn.state != .free) n += 1;
        }
        var m: u32 = 0;
        for (&s.udp) |*u| {
            if (u.stream != 0) m += 1;
        }
        return .{ .tcp = n, .udp = m };
    }
};

/// The dotted-quad form of `a`, for a CONNECT.
fn hostName(buf: *[16]u8, a: Addr) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }) catch unreachable;
}
