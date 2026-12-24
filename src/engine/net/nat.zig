//! The guest's network: a user-space TCP/IP stack and NAT behind its virtio-net, with Wisp as
//! the way out. The guest sees one Ethernet segment with a gateway (QEMU's user networking
//! addresses: 10.0.2.2, DNS 10.0.2.3, the guest 10.0.2.15/24; for IPv6 the prefix
//! 2001:db8::/64, the gateway fe80::2 and 2001:db8::2, DNS 2001:db8::3):
//! - ARP: the gateway answers for its addresses.
//! - DHCP (dhcp.zig): the guest gets its address, the gateway and the DNS server.
//! - IPv6 (`Config.ipv6`; ipv6.zig, ndp.zig): Neighbor Discovery for the gateway's addresses, and
//!   router advertisements (at once, to a router solicitation, every 10 minutes) with the prefix for
//!   SLAAC, the gateway as the default router, the MTU and the DNS address (RDNSS). The prefix
//!   is a documentation one, but global: programs prefer IPv6 to destinations that have it, as
//!   they would on a real network. The guest's addresses in it are whatever it makes up.
//!   Whether the Wisp server can reach IPv6 at all is found out first: once it is ready, a TCP
//!   stream to `Config.probe6` (Cloudflare's DNS, like the default resolver) is opened and
//!   closed again. Only if it connects are there router advertisements; if not, the guest keeps
//!   just its link-local address and uses IPv4 as before, so programs that try only the first
//!   address of a name (busybox wget) don't fail on servers without IPv6.
//! - ICMP and ICMPv6: echo requests to the gateway and the DNS address are answered here. Wisp has
//!   no ICMP: pings elsewhere get nothing, unless the server has wasm-vm's ICMP extension
//!   (wisp/frame.zig) for the destination's family. Then each (guest address, echo identifier,
//!   destination) is an ICMP stream, closed after `icmp_idle_ms` without requests, and the
//!   replies come back with the guest's identifier.
//! - ICMP errors from beyond (wasm-vm's ICMP errors extension): the ICMP errors the server's UDP
//!   and ICMP sockets get (unreachable, time exceeded, ... from a router on the way or the
//!   destination) reach the guest from the address that sent them, quoting the guest's packet.
//!   The guest's TTL / hop limit goes with its datagrams and echo requests (`hopLimit`): the
//!   gateway counts as a hop, so one of 1 gets the guest a time exceeded from the gateway itself,
//!   any other below 64 goes on one less (traceroute). An echo request the server can't send (no
//!   route, the policy) gets a destination unreachable from the gateway.
//! - TCP traceroute (wasm-vm's TCP ICMP errors extension): a SYN with a TTL below 64 (a probe
//!   of `traceroute -T` or `tcptraceroute`; the guest's own connections have 64) beyond the gateway
//!   gets a time exceeded from the gateway with a TTL of 1, and otherwise goes to the server
//!   with one less (CONNECT_HOP_LIMIT), so a router on the way answers it. Its ICMP error reaches
//!   the guest from that router, quoting the SYN; the destination's SYN-ACK or RST comes back
//!   as for any connection. A probe nobody answers ends without a word to the guest (no RST:
//!   that would look like the destination's answer). Another SYN on the same ports with another
//!   TTL or sequence number is another probe (tcptraceroute sends them all from one port). Any
//!   TCP connect that fails for an ICMP error a router sent (unreachable, ...) gets the guest that
//!   error, from that router, instead of one from the destination.
//! - TCP to anywhere else is terminated here (tcp.zig) and each connection becomes one Wisp TCP
//!   stream to its destination; UDP flows (guest address and port, destination) one Wisp UDP
//!   stream each. IPv6 destinations go to the server as IPv6 literals: it connects over IPv6 if
//!   it can, and if it can't, the stream is refused at once and the guest falls back to IPv4 (an
//!   RST for TCP, an ICMPv6 unreachable for UDP). Connections to the gateway are refused.
//! - TCP into the guest (`connectGuest`): the page opens these for connections from outside it lets
//!   in. The guest sees them coming from the gateway (10.0.2.2) and a port of 49152-65535, whoever
//!   connects: it always has a way to answer that address, on its own segment, also without a
//!   default route, and a real source could be one of the guest's own (127.0.0.1 on the page's
//!   machine, a container network of the guest's). They go to 10.0.2.15, over IPv4 only.
//! - DNS: what the guest sends to a DNS address (port 53, UDP or TCP) goes to the resolver
//!   (`Config.resolver`, default 1.1.1.1:53), and the replies come back from the DNS address.
//!
//! The host feeds the guest's frames to `guestFrame`, the server's Wisp messages to `wispInput`,
//! calls `poll` regularly with the time, sends what collects in the outbox (`client.outbox`)
//! and asks for frames for the guest with `nextFrame` while the guest has receive buffers:
//! control frames (ARP, DHCP, ICMP, UDP, RSTs) wait in a queue, TCP segments are made on demand
//! from the connections in turn. A Wisp DATA packet that doesn't fit into its connection's
//! buffer is `held`: the host keeps it, and the stream's packets after it, and offers it again
//! later (Wisp has no flow control towards the client). With wasm-vm's downlink flow control
//! extension (wisp/frame.zig) the server sends each TCP stream at most `credit_window` bytes
//! ahead of what the guest took, so the host holds a little at most, and CREDIT tells it what
//! the guest took (`grantDown`).
//!
//! A UDP flow the server refuses (CLOSE with connection refused, host unreachable, blocked) gets
//! the guest an ICMP destination unreachable for it, so its socket sees the error at once. So does
//! a TCP connection the server can't open because the host is unreachable, the connect timed out
//! or the policy blocks it (a host unreachable, or administratively prohibited): the guest's
//! connect fails with "no route to host" rather than "connection refused". A refused port (and any
//! other failure) gets the guest an RST, as from a real host.
//!
//! The guest's FIN: with wasm-vm's half-close extension it goes to the server as a SHUTDOWN, and
//! the connection stays open for the reply (tcp.zig); without it, it lingers until the remote has
//! been quiet for a while. The remote's FIN: with the downlink half-close extension the server
//! sends a SHUTDOWN, which becomes the FIN to the guest, and the stream stays open for what the
//! guest still sends; without it, the server closes the stream, and the guest's later data gets
//! an RST.
//!
//! Not handled: IP fragments from the guest (dropped; datagrams to the guest are fragmented),
//! DHCPv6, ICMP beyond echo and errors, the TTLs of TCP segments after the SYN, and ICMP errors
//! from beyond the gateway for established TCP connections (the server's TCP deals with them:
//! the guest's connection ends at the gateway).

const std = @import("std");
const wisp = @import("wisp_client");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");
const ipv6 = @import("ipv6.zig");
const ndp = @import("ndp.zig");
const arp = @import("arp.zig");
const udp = @import("udp.zig");
const dhcp = @import("dhcp.zig");
const tcp = @import("tcp.zig");
const Ring = @import("ring.zig").Ring;
const Addr = ipv4.Addr;
const CloseReason = wisp.frame.CloseReason;

/// An address of either family; IPv4 ones IPv4-mapped (`::ffff:a.b.c.d`), which never appear in
/// IPv6 packets on the wire (`ipv6.isIpv4Like`).
pub const Ip = ipv6.Addr;

pub fn mapped(a: Addr) Ip {
    return .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ a;
}

/// The IPv4 address `a` stands for, if it is one.
pub fn asIpv4(a: Ip) ?Addr {
    if (!std.mem.eql(u8, a[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) return null;
    return a[12..16].*;
}

fn ip6(comptime text: []const u8) Ip {
    return comptime (std.Io.net.Ip6Address.parse(text, 0) catch unreachable).bytes;
}

pub const Config = struct {
    guest_mac: eth.Mac = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    gateway_mac: eth.Mac = .{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 },
    gateway: Addr = .{ 10, 0, 2, 2 },
    dns: Addr = .{ 10, 0, 2, 3 },
    guest: Addr = .{ 10, 0, 2, 15 },
    netmask: Addr = .{ 255, 255, 255, 0 },
    resolver: Addr = .{ 1, 1, 1, 1 },
    resolver_port: u16 = 53,
    /// IPv6 on the segment: off, the guest's IPv6 frames are dropped and it gets no router
    /// advertisements (so no address or route beyond its link-local one).
    ipv6: bool = true,
    /// The /64 of the segment, and the gateway's and DNS addresses in it.
    prefix: [8]u8 = ip6("2001:db8::")[0..8].*,
    gateway6: Ip = ip6("2001:db8::2"),
    dns6: Ip = ip6("2001:db8::3"),
    /// The gateway's link-local address: the guest's default router.
    gateway_link: Ip = ip6("fe80::2"),
    /// Where the server must be able to connect for the guest to get IPv6 routes.
    probe6: Ip = ip6("2606:4700:4700::1111"),
    probe6_port: u16 = 53,
};

/// Whether the server reaches IPv6 (`Config.probe6`).
pub const Reach6 = enum(u8) {
    /// IPv6 is off, or not tried yet (the server isn't ready).
    unknown,
    probing,
    yes,
    no,
};

pub const max_tcp = 64;
pub const max_udp = 64;
/// Per connection: bytes from the guest on their way out, bytes for the guest until it has
/// acknowledged them.
pub const up_size = 64 << 10;
pub const down_size = 256 << 10;
/// Downlink flow control: what a TCP stream may send ahead of what the guest took (the host
/// holds what doesn't fit the connection's buffer yet: data at hand when the guest speeds up,
/// rather than a round trip to the server), and CREDIT once the guest took this much.
pub const credit_window = 1 << 20;
pub const credit_step = 16 << 10;
pub const outbox_size = 1 << 20;
/// Control frames waiting for the guest's receive buffers.
pub const frames_size = 256 << 10;
/// A full-sized frame (an MTU of 1500).
pub const max_frame = eth.header_len + 1500;
/// The largest TCP payload of a segmentation-offload frame for the guest (`Offload`): its IP
/// packet stays within 64 KiB for both families.
pub const max_large_payload = 0xffff - ipv6.header_len - tcp.header_len;
/// The largest frame `nextFrameWith` makes.
pub const max_large_frame = eth.header_len + ipv6.header_len + tcp.header_len + max_large_payload;

/// What the guest's network card lets the stack do with the frames it makes for it.
pub const Offload = struct {
    /// TCP segments larger than the MSS (segmentation offload), over IPv4 and over IPv6.
    large4: bool = false,
    large6: bool = false,
    /// TCP checksums over the pseudo-header only: the guest takes them as checked.
    partial_csum: bool = false,
};

/// A frame for the guest and how it was made.
pub const Frame = struct {
    bytes: []u8,
    /// A TCP segment larger than the MSS: the guest's stack takes it as segments of `mss`.
    large: bool = false,
    mss: u16 = 0,
    /// Its Ethernet, IP and TCP headers.
    headers: u16 = 0,
    /// The TCP checksum covers the pseudo-header only; the TCP header is at `l4_at`.
    partial: bool = false,
    l4_at: u16 = 0,
    /// An IPv6 one (else IPv4).
    ipv6: bool = false,
};
/// The largest UDP payload.
pub const max_datagram = 65507;
pub const udp_idle_ms = 60_000;
pub const dns_idle_ms = 10_000;
/// ICMP echo flows (the ICMP extension).
pub const max_icmp = 16;
pub const icmp_idle_ms = 30_000;
/// A TCP probe the server never answers is given up after this long (it ends sooner).
pub const probe_timeout_ms = 20_000;
/// The guest's TTL / hop limit below which its SYNs are traceroute's probes.
const default_ttl = 64;
/// The gateway's ports for connections into the guest: from here to the last.
const first_dynamic_port = 49152;

/// Wisp stream users: the connection's index, with this bit for UDP flows, this one for ICMP
/// flows; the IPv6 probe.
const udp_user = 0x8000_0000;
const probe_user = 0x4000_0000;
const icmp_user = 0x2000_0000;

/// Why a UDP flow's destination can't be reached.
const Unreachable = enum { port, host, prohibited };

/// What became of a Wisp message.
pub const Feed = enum(u32) {
    accepted = 0,
    /// A DATA packet for a connection without room for it: offer it again later, and the
    /// stream's DATA, SHUTDOWN and CLOSE packets after it only after it.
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
    icmp_opened: u64 = 0,
    /// Payload bytes through Wisp streams: to the remotes and from them.
    up: u64 = 0,
    down: u64 = 0,
    held: u64 = 0,
    /// Connections into the guest that it took.
    tcp_inbound: u64 = 0,
};

const TcpEntry = struct {
    conn: tcp.Conn,
    /// The destination as the guest addressed it (the DNS address for DNS over TCP).
    addr: Ip = @splat(0),
    port: u16 = 0,
    /// The guest's end (IPv6: one of its addresses).
    guest: Ip = @splat(0),
    guest_port: u16 = 0,
    /// The Wisp stream while it is open (0: none, or it is closed).
    stream: u32 = 0,
    /// The guest's FIN went out as a SHUTDOWN (the half-close extension).
    shut: bool = false,
    /// The bytes of `conn.down` the guest had taken when the last CREDIT went out (downlink flow
    /// control).
    credited: u64 = 0,
    /// The guest's SYN had a TTL below 64 (a traceroute probe; the TCP ICMP errors extension):
    /// the stream's packets go out with one less. Its TTL and IPv4 identification.
    probe: bool = false,
    syn_ttl: u8 = 0,
    ip_id: u16 = 0,
    /// A connection into the guest: `addr` and `port` are the gateway's end.
    inbound: bool = false,
    /// The opener knows that the guest took it.
    told: bool = false,
    /// Why the stream closes if the connection ends without both FINs (into the guest; the server
    /// of the others only hears that the guest is gone).
    lost: CloseReason = .voluntary,
};

const UdpFlow = struct {
    /// 0: the slot is free.
    stream: u32 = 0,
    guest: Ip = @splat(0),
    guest_port: u16 = 0,
    addr: Ip = @splat(0),
    port: u16 = 0,
    last: i64 = 0,
    /// The TTL the server sends the datagrams with (`hopLimit`), 0 for its default.
    ttl: u8 = 0,
};

/// Echo requests from one guest address with one identifier to one destination.
const IcmpFlow = struct {
    /// 0: the slot is free.
    stream: u32 = 0,
    guest: Ip = @splat(0),
    addr: Ip = @splat(0),
    ident: u16 = 0,
    /// The sequence number of the last request.
    seq: u16 = 0,
    last: i64 = 0,
    ttl: u8 = 0,
};

/// What an ICMP error quotes of the guest's packet it is about: an IP header from `guest` to
/// `addr` and the start of what follows it, at least the first 8 bytes of its `proto` header
/// (UDP: the ports, length and checksum; TCP: the ports and the sequence number; ICMP: the echo
/// request's type, code, checksum, identifier and sequence number), which is what the guest
/// matches it by. Some programs look further (busybox's IPv6 traceroute at the UDP payload's
/// start), so up to 16 bytes are quoted where they are known.
const Quote = struct {
    guest: Ip,
    addr: Ip,
    proto: u8,
    head: [max_quote]u8,
    head_len: u8 = 8,
    /// The IPv4 identification of the guest's packet (tcptraceroute matches the errors by it).
    ip_id: u16 = 0,

    const max_quote = 16;

    /// A UDP or TCP header's first 8 bytes: the ports and `word` (UDP: length and checksum,
    /// TCP: the sequence number).
    fn ports(guest: Ip, guest_port: u16, addr: Ip, port: u16, proto: u8, word: u32) Quote {
        var q: Quote = .{ .guest = guest, .addr = addr, .proto = proto, .head = @splat(0) };
        std.mem.writeInt(u16, q.head[0..2], guest_port, .big);
        std.mem.writeInt(u16, q.head[2..4], port, .big);
        std.mem.writeInt(u32, q.head[4..8], word, .big);
        return q;
    }

    /// The SYN the TCP connection began with.
    fn syn(e: *const TcpEntry) Quote {
        var q: Quote = .ports(e.guest, e.guest_port, e.addr, e.port, ipv4.proto_tcp, e.conn.rcv_nxt -% 1);
        q.ip_id = e.ip_id;
        return q;
    }

    fn udpFlow(flow: *const UdpFlow) Quote {
        return ports(flow.guest, flow.guest_port, flow.addr, flow.port, ipv4.proto_udp, @as(u32, udp.header_len) << 16);
    }

    /// The flow's echo request with sequence number `seq`.
    fn echo(flow: *const IcmpFlow, seq: u16) Quote {
        const v4 = asIpv4(flow.addr) != null;
        var q: Quote = .{ .guest = flow.guest, .addr = flow.addr, .proto = if (v4) ipv4.proto_icmp else ipv6.proto_icmp, .head = @splat(0) };
        q.head[0] = if (v4) 8 else ndp.type_echo_request;
        std.mem.writeInt(u16, q.head[4..6], flow.ident, .big);
        std.mem.writeInt(u16, q.head[6..8], seq, .big);
        return q;
    }
};

/// An IP packet from the guest, of either family.
const Packet = struct {
    src: Ip,
    dst: Ip,
    /// TTL or hop limit.
    ttl: u8,
    /// The IPv4 identification.
    id: u16 = 0,
    payload: []const u8,
};

/// No timer.
const never = std.math.maxInt(i64);

pub const Stack = struct {
    cfg: Config,
    client: wisp.Client,
    tcp: [max_tcp]TcpEntry,
    udp: [max_udp]UdpFlow,
    icmp: [max_icmp]IcmpFlow,
    frames: Ring,
    now: i64,
    ip_id: u16,
    /// The identification of the next IPv6 datagram sent in fragments.
    frag_id: u32,
    /// When the next unsolicited router advertisement goes out (once there was one).
    ra_at: i64,
    reach6: Reach6,
    probe_stream: u32,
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
        s.client.credit_window = credit_window;
        for (&s.tcp, 0..) |*e, i| e.* = .{ .conn = .init(&s.up_bufs[i], &s.down_bufs[i]) };
        s.udp = @splat(.{});
        s.icmp = @splat(.{});
        s.frames = .{ .buf = &s.frames_buf };
        s.now = 0;
        s.ip_id = 0;
        s.frag_id = 0;
        s.ra_at = never;
        s.reach6 = .unknown;
        s.probe_stream = 0;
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
        // The next server is asked again.
        s.reach6 = .unknown;
        s.probe_stream = 0;
        for (&s.tcp) |*e| {
            e.stream = 0;
            // A probe just goes unanswered.
            if (e.probe and e.conn.state == .connecting) e.conn.state = .free;
            e.conn.abort();
        }
        s.udp = @splat(.{});
        s.icmp = @splat(.{});
    }

    /// Handles a message from the Wisp server.
    pub fn wispInput(s: *Stack, bytes: []const u8) Feed {
        const ev = s.client.receive(bytes) catch return .failed;
        switch (ev) {
            .none, .ready, .window => {},
            .shutdown => |user| if (user & (udp_user | icmp_user | probe_user) == 0) {
                // The remote's FIN, after its data; the stream stays open for the guest's.
                const e = &s.tcp[user];
                if (e.conn.state != .closed and e.conn.state != .free) e.conn.remoteClosed(true);
            },
            .icmp_error => |ie| s.errorDown(ie.user, ie.err),
            .connected => |user| if (user == probe_user) {
                s.probed(true);
            } else if (user & udp_user == 0) s.tcp[user].conn.connected(s.now),
            .data => |d| {
                if (d.user == probe_user) return .accepted;
                if (d.user & udp_user != 0) {
                    s.stats.down += d.bytes.len;
                    s.udpDown(&s.udp[d.user & ~@as(u32, udp_user)], d.bytes);
                    return .accepted;
                }
                if (d.user & icmp_user != 0) {
                    s.stats.down += d.bytes.len;
                    s.echoDown(&s.icmp[d.user & ~@as(u32, icmp_user)], d.bytes);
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
                if (c.user == probe_user) {
                    s.probe_stream = 0;
                    s.probed(false);
                } else if (c.user & udp_user != 0) {
                    const flow = &s.udp[c.user & ~@as(u32, udp_user)];
                    const why: ?Unreachable = switch (c.reason) {
                        .connection_refused => .port,
                        .unreachable_host, .connect_timeout => .host,
                        .blocked => .prohibited,
                        else => null,
                    };
                    if (why) |w| s.icmpUnreachable(flow.addr, .udpFlow(flow), w);
                    flow.* = .{};
                } else if (c.user & icmp_user != 0) {
                    const flow = &s.icmp[c.user & ~@as(u32, icmp_user)];
                    // With the ICMP errors extension, an echo request the server couldn't send
                    // gets an error from the gateway, as from a router without a way there.
                    const why: ?Unreachable = if (!s.client.icmp_errors) null else switch (c.reason) {
                        .unreachable_host, .connect_timeout => .host,
                        .blocked => .prohibited,
                        else => null,
                    };
                    if (why) |w| s.icmpUnreachable(s.gatewayOf(flow.addr), .echo(flow, flow.seq), w);
                    flow.* = .{};
                } else {
                    const e = &s.tcp[c.user];
                    e.stream = 0;
                    if (e.probe and e.conn.state == .connecting) {
                        s.probeClosed(e, c.reason);
                        return .accepted;
                    }
                    // A connect that failed for the host: an ICMP error for the guest's SYN.
                    const why: ?Unreachable = if (e.conn.state != .connecting) null else switch (c.reason) {
                        .unreachable_host, .connect_timeout => .host,
                        .blocked => .prohibited,
                        else => null,
                    };
                    if (why) |w| {
                        s.icmpUnreachable(e.addr, .syn(e), w);
                        e.conn.state = .free;
                    } else e.conn.remoteClosed(c.reason == .voluntary);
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
                const q: Packet = .{ .src = mapped(p.src), .dst = mapped(p.dst), .ttl = p.ttl, .id = p.id, .payload = p.payload };
                switch (p.proto) {
                    ipv4.proto_icmp => s.handleIcmp(p),
                    ipv4.proto_udp => s.handleUdp(q),
                    ipv4.proto_tcp => s.handleTcp(q),
                    else => s.drop(),
                }
            },
            eth.type_ipv6 => {
                if (!s.cfg.ipv6) return s.drop();
                const p = ipv6.parse(f.payload, gso) orelse return s.drop();
                if (p.fragment or !std.mem.eql(u8, &f.src, &s.cfg.guest_mac)) return s.drop();
                if (ipv6.isIpv4Like(p.dst) or (ipv6.isIpv4Like(p.src) and p.next != ipv6.proto_icmp)) return s.drop();
                const q: Packet = .{ .src = p.src, .dst = p.dst, .ttl = p.hop_limit, .payload = p.payload };
                switch (p.next) {
                    ipv6.proto_icmp => s.handleIcmp6(f, p),
                    ipv6.proto_udp => s.handleUdp(q),
                    ipv6.proto_tcp => s.handleTcp(q),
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
            if (e.probe and c.state == .connecting and now - c.since > probe_timeout_ms) {
                s.forget(e);
                continue;
            }
            c.tick(now);
            const give_up = if (s.halfClose(e)) e.shut and c.halfClosedIdle(now) else c.wantsStreamClose(now);
            if (give_up) {
                s.closeStream(e, .voluntary);
                if (e.stream == 0) c.remoteClosed(true);
            }
            // Data from the guest for a stream that is gone: it can't be delivered.
            if (e.stream == 0 and c.up.len > 0) c.abort();
            if (c.state == .closed) s.closeStream(e, e.lost);
            s.opened(e);
            s.flushUp(e);
            s.shutdownUp(e);
            s.grantDown(e);
            // (After the remote's FIN, with the downlink half-close, the guest's last data may
            // still wait for the stream's window.)
            if (c.finished() and (c.state == .closed or c.up.len == 0)) {
                s.closeStream(e, .voluntary);
                if (e.stream == 0) c.state = .free;
            }
        }
        for (&s.udp) |*u| {
            if (u.stream == 0) continue;
            const idle: i64 = if (u.port == 53) dns_idle_ms else udp_idle_ms;
            if (now - u.last >= idle and s.client.close(u.stream, .voluntary)) u.* = .{};
        }
        for (&s.icmp) |*f| {
            if (f.stream != 0 and now - f.last >= icmp_idle_ms and s.client.close(f.stream, .voluntary)) f.* = .{};
        }
        if (s.cfg.ipv6 and s.reach6 == .unknown and s.client.ready()) s.probe();
        if (s.probe_stream != 0 and s.reach6 != .probing and s.client.close(s.probe_stream, .voluntary)) s.probe_stream = 0;
        if (now >= s.ra_at and s.reach6 == .yes) s.routerAdvertisement();
    }

    /// Asks the server for a TCP stream to `Config.probe6`.
    fn probe(s: *Stack) void {
        var host: [max_host]u8 = undefined;
        const stream = s.client.connect(.tcp, hostName(&host, s.cfg.probe6), s.cfg.probe6_port, probe_user) orelse return;
        s.probe_stream = stream;
        s.reach6 = .probing;
        // A server without stream confirmation (Wisp v1) can't say: assume it can.
        if (s.client.find(stream).?.connected) s.probed(true);
    }

    /// The probe connected (the stream is closed again on the next poll), or it was refused.
    fn probed(s: *Stack, yes: bool) void {
        if (s.reach6 != .probing) return;
        s.reach6 = if (yes) .yes else .no;
        // Advertise at once: the guest may have asked already.
        if (yes) s.routerAdvertisement();
    }

    /// Sends what the guest wrote, as far as the stream's window and the outbox allow.
    fn flushUp(s: *Stack, e: *TcpEntry) void {
        const c = &e.conn;
        if (e.inbound and !e.told) return;
        while (e.stream != 0 and c.up.len > 0) {
            const n = @min(c.up.len, wisp.max_data);
            const parts = c.up.slices(0, n);
            if (!s.client.send(e.stream, &parts)) return;
            s.stats.up += n;
            c.drained(n);
        }
    }

    /// Tells the server what the guest took from the connection's buffer since the last CREDIT
    /// (downlink flow control), once it is `credit_step` or more.
    fn grantDown(s: *Stack, e: *TcpEntry) void {
        if (!(s.client.credit or e.inbound) or e.stream == 0) return;
        const taken = e.conn.down_total - e.conn.down.len;
        const n = taken - e.credited;
        if (n < credit_step) return;
        if (s.client.grant(e.stream, @intCast(n))) e.credited = taken;
    }

    /// Whether the guest's FIN can go to the other side on its own.
    fn halfClose(s: *const Stack, e: *const TcpEntry) bool {
        return s.client.half_close or e.inbound;
    }

    /// Tells who opened a connection into the guest once the guest took it, before anything else
    /// goes out on the stream.
    fn opened(s: *Stack, e: *TcpEntry) void {
        if (!e.inbound or e.told or e.stream == 0 or e.conn.state != .established) return;
        if (!s.client.accepted(e.stream)) return;
        e.told = true;
        e.lost = .network_error;
        s.stats.tcp_inbound += 1;
    }

    /// Passes the guest's FIN on (the half-close extension), once what came before it went out.
    fn shutdownUp(s: *Stack, e: *TcpEntry) void {
        if (!s.halfClose(e) or e.shut or e.stream == 0 or !e.conn.wantsShutdown()) return;
        if (s.client.shutdown(e.stream)) e.shut = true;
    }

    fn closeStream(s: *Stack, e: *TcpEntry, reason: CloseReason) void {
        if (e.stream == 0) return;
        if (s.client.close(e.stream, reason)) e.stream = 0;
    }

    /// Ends the connection without a word to the guest (a probe without an answer, or with an
    /// ICMP error instead): free at once, or once its stream's CLOSE has room in the outbox.
    fn forget(s: *Stack, e: *TcpEntry) void {
        e.conn.state = .closed;
        e.conn.rst_due = false;
        s.closeStream(e, .voluntary);
        if (e.stream == 0) e.conn.state = .free;
    }

    /// The server closed a probe's stream before it connected, with no ICMP error from the way
    /// (which would have ended it already): a refused port is the destination's answer (an
    /// RST), no way there (the server's own) or the policy an error from the gateway, as from a
    /// router without a route, and anything else (no answer in time, too many probes) nothing.
    fn probeClosed(s: *Stack, e: *TcpEntry, reason: CloseReason) void {
        const why: Unreachable = switch (reason) {
            .connection_refused => return e.conn.remoteClosed(false),
            .unreachable_host => .host,
            .blocked => .prohibited,
            else => return s.forget(e),
        };
        s.icmpUnreachable(s.gatewayOf(e.addr), .syn(e), why);
        s.forget(e);
    }

    /// The next frame for the guest, written into `out` (`max_frame` bytes at least).
    pub fn nextFrame(s: *Stack, out: []u8) ?[]u8 {
        const f = s.nextFrameWith(out, .{}) orelse return null;
        return f.bytes;
    }

    /// The next frame for the guest, written into `out` (`max_frame` bytes at least, and with
    /// `offload` TCP segments as large as `out` holds, up to `max_large_frame`).
    pub fn nextFrameWith(s: *Stack, out: []u8, offload: Offload) ?Frame {
        if (s.frames.len > 0) {
            var len: [2]u8 = undefined;
            s.frames.copy(0, &len);
            const n = std.mem.readInt(u16, &len, .little);
            s.frames.copy(2, out[0..n]);
            s.frames.discard(2 + n);
            return .{ .bytes = s.sent(out[0..n]) };
        }
        for (0..max_tcp) |i| {
            const index = (s.next_tcp + i) % max_tcp;
            const e = &s.tcp[index];
            if (e.conn.state == .free) continue;
            const at = tcpPayloadAt(e.addr);
            const large = if (asIpv4(e.addr) != null) offload.large4 else offload.large6;
            const o = (if (large)
                e.conn.outputLarge(s.now, out[at..@min(out.len, at + max_large_payload)])
            else
                e.conn.output(s.now, out[at..max_frame])) orelse continue;
            s.next_tcp = index + 1;
            const bytes = s.sent(s.tcpFrame(out, e.addr, e.port, e.guest, e.guest_port, o, offload.partial_csum));
            return .{
                .bytes = bytes,
                .large = o.len > e.conn.mss,
                .mss = e.conn.mss,
                .headers = @intCast(ipPayloadAt(e.addr) + o.headerLen()),
                .partial = offload.partial_csum,
                .l4_at = @intCast(ipPayloadAt(e.addr)),
                .ipv6 = asIpv4(e.addr) == null,
            };
        }
        return null;
    }

    fn sent(s: *Stack, f: []u8) []u8 {
        s.stats.frames_out += 1;
        s.stats.bytes_out += f.len;
        return f;
    }

    /// Where a frame from `addr` has its IP payload.
    fn ipPayloadAt(addr: Ip) usize {
        return eth.header_len + @as(usize, if (asIpv4(addr) != null) ipv4.header_len else ipv6.header_len);
    }

    /// Where a TCP segment from `addr` has its payload (the room after it is the MSS).
    fn tcpPayloadAt(addr: Ip) usize {
        return ipPayloadAt(addr) + tcp.header_len;
    }

    /// Wraps the segment `o` (payload in place at `tcpPayloadAt(addr)`) into a frame from
    /// `addr`:`port` to `guest`:`guest_port`. `partial`: its checksum covers the pseudo-header
    /// only (as a sender that leaves the rest to its card writes it).
    fn tcpFrame(s: *Stack, out: []u8, addr: Ip, port: u16, guest: Ip, guest_port: u16, o: tcp.Out, partial: bool) []u8 {
        const at = ipPayloadAt(addr);
        const len = o.headerLen() + o.len;
        tcp.write(out[at..], port, guest_port, o);
        const sum = if (asIpv4(addr)) |a4|
            ipv4.pseudo(a4, asIpv4(guest).?, ipv4.proto_tcp, len)
        else
            ipv6.pseudo(addr, guest, ipv6.proto_tcp, len);
        const check = if (partial) ipv4.fold(sum) else ~ipv4.fold(ipv4.sum(sum, out[at..][0..len]));
        std.mem.writeInt(u16, out[at + 16 ..][0..2], check, .big);
        s.ipFrame(out, addr, guest, ipv4.proto_tcp, len);
        return out[0 .. at + len];
    }

    /// Writes the IP and Ethernet headers for `len` bytes of `proto` from `src` to `dst`, in place
    /// before `ipPayloadAt(src)` (IPv4: not to be fragmented).
    fn ipFrame(s: *Stack, out: []u8, src: Ip, dst: Ip, proto: u8, len: usize) void {
        if (asIpv4(src)) |a4| {
            s.ipHeader(out, a4, asIpv4(dst).?, proto, 0x4000, len);
            eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
        } else {
            ipv6.write(out[eth.header_len..], src, dst, proto, 64, len);
            eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv6);
        }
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

    fn isOurs6(s: *const Stack, a: Ip) bool {
        return std.mem.eql(u8, &a, &s.cfg.gateway_link) or std.mem.eql(u8, &a, &s.cfg.gateway6) or
            std.mem.eql(u8, &a, &s.cfg.dns6);
    }

    /// A DNS address of the gateway.
    fn isDns(s: *const Stack, a: Ip) bool {
        return std.mem.eql(u8, &a, &mapped(s.cfg.dns)) or std.mem.eql(u8, &a, &s.cfg.dns6);
    }

    /// Addresses that stay on the segment: the subnet, broadcast and multicast; for IPv6 also
    /// link-local ones and the special ones.
    fn isLocal(s: *const Stack, ip: Ip) bool {
        const a = asIpv4(ip) orelse return ipv6.isMulticast(ip) or ipv6.isLinkLocal(ip) or
            ipv6.isIpv4Like(ip) or std.mem.eql(u8, ip[0..8], &s.cfg.prefix);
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
        // Echo requests: to the gateway's addresses answered here, others through Wisp.
        const m = p.payload;
        if (m.len >= 8 and m[0] == 3 and s.isOurs(p.dst)) return s.guestUnreachable(m);
        if (m.len < 8 or m[0] != 8) return s.drop();
        if (!s.isOurs(p.dst)) return s.echoOut(mapped(p.src), mapped(p.dst), m, p.ttl);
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

    /// The guest's ICMP destination unreachable `m` to the gateway: its firewall rejects our SYN of
    /// a connection into it (iptables' REJECT answers with one by default, not with an RST).
    fn guestUnreachable(s: *Stack, m: []const u8) void {
        const quoted = m[8..];
        if (quoted.len < ipv4.header_len or quoted[9] != ipv4.proto_tcp) return s.drop();
        const at = @as(usize, quoted[0] & 0xf) * 4;
        if (at < ipv4.header_len or quoted.len < at + 8) return s.drop();
        const port = std.mem.readInt(u16, quoted[at..][0..2], .big);
        const guest_port = std.mem.readInt(u16, quoted[at + 2 ..][0..2], .big);
        const e = s.findTcp(mapped(quoted[16..20].*), guest_port, mapped(quoted[12..16].*), port) orelse return s.drop();
        if (e.conn.state != .syn_sent or std.mem.readInt(u32, quoted[at + 4 ..][0..4], .big) != e.conn.iss) return s.drop();
        e.lost = switch (m[1]) {
            0, 1 => .unreachable_host,
            9, 10, 13 => .blocked,
            else => .connection_refused,
        };
        e.conn.state = .closed;
        s.closeStream(e, e.lost);
    }

    /// ICMPv6 from the guest: Neighbor Discovery and echo requests for the gateway's addresses.
    /// (Checksums aren't checked, as for UDP.)
    fn handleIcmp6(s: *Stack, f: eth.Frame, p: ipv6.Packet) void {
        const m = p.payload;
        if (m.len < 8) return s.drop();
        switch (m[0]) {
            ndp.type_router_solicitation => {
                if (p.hop_limit != ndp.hop_limit) return s.drop();
                if (s.reach6 == .yes) s.routerAdvertisement();
            },
            ndp.type_neighbor_solicitation => {
                if (p.hop_limit != ndp.hop_limit) return s.drop();
                const target = ndp.solicitedTarget(m) orelse return s.drop();
                if (!s.isOurs6(target)) return;
                // From the unspecified address: duplicate address detection, answered to all.
                const dad = std.mem.eql(u8, &p.src, &ipv6.unspecified);
                const dst = if (dad) ipv6.all_nodes else p.src;
                const na = s.scratch[eth.header_len + ipv6.header_len ..][0..ndp.na_len];
                ndp.writeNa(na, target, s.cfg.gateway_mac, !dad);
                s.icmp6Frame(target, dst, if (dad) ipv6.multicastMac(dst) else f.src, ndp.hop_limit, na.len);
            },
            ndp.type_echo_request => {
                if (!s.isOurs6(p.dst)) return s.echoOut(p.src, p.dst, m, p.hop_limit);
                if (eth.header_len + ipv6.header_len + m.len > max_frame) return s.drop();
                const reply = s.scratch[eth.header_len + ipv6.header_len ..][0..m.len];
                @memcpy(reply, m);
                reply[0] = ndp.type_echo_reply;
                s.icmp6Frame(p.dst, p.src, f.src, 64, m.len);
            },
            // Multicast listener reports, the guest's own advertisements: nothing to do.
            else => s.drop(),
        }
    }

    /// Advertises the gateway as the router, to every node; the next one in 10 minutes.
    fn routerAdvertisement(s: *Stack) void {
        s.ra_at = s.now + ndp.ra_interval_ms;
        const ra = s.scratch[eth.header_len + ipv6.header_len ..][0..ndp.ra_len];
        ndp.writeRa(ra, .{ .mac = s.cfg.gateway_mac, .prefix = s.cfg.prefix, .dns = s.cfg.dns6 });
        s.icmp6Frame(s.cfg.gateway_link, ipv6.all_nodes, ipv6.multicastMac(ipv6.all_nodes), ndp.hop_limit, ra.len);
    }

    /// Queues the ICMPv6 message of `len` bytes in place in `scratch`, from `src` to `dst` (at
    /// `mac`), with its checksum.
    fn icmp6Frame(s: *Stack, src: Ip, dst: Ip, mac: eth.Mac, hop_limit: u8, len: usize) void {
        const out = &s.scratch;
        const at = eth.header_len + ipv6.header_len;
        ndp.seal(out[at..][0..len], src, dst);
        ipv6.write(out[eth.header_len..], src, dst, ipv6.proto_icmp, hop_limit, len);
        eth.write(out, mac, s.cfg.gateway_mac, eth.type_ipv6);
        s.queue(out[0 .. at + len]);
    }

    /// An ICMP destination unreachable from `from` about the guest's packet `q`.
    fn icmpUnreachable(s: *Stack, from: Ip, q: Quote, why: Unreachable) void {
        if (asIpv4(q.addr) != null) {
            s.icmpError(from, q, 3, switch (why) {
                .port => 3,
                .host => 1,
                .prohibited => 13,
            }, 0);
        } else {
            s.icmpError(from, q, ndp.type_unreachable, switch (why) {
                .port => ndp.code_port_unreachable,
                .host => ndp.code_address_unreachable,
                .prohibited => ndp.code_prohibited,
            }, 0);
        }
    }

    /// The gateway's address in the family of `addr`.
    fn gatewayOf(s: *const Stack, addr: Ip) Ip {
        return if (asIpv4(addr) != null) mapped(s.cfg.gateway) else s.cfg.gateway6;
    }

    /// An ICMP error (ICMPv6 for IPv6) of `icmp_type` and `code` from `from` to the guest: it
    /// quotes an IP header and the first 8 bytes of the guest's packet (`q`). `info`: the MTU of
    /// "fragmentation needed" / "packet too big", the pointer of "parameter problem".
    fn icmpError(s: *Stack, from: Ip, q: Quote, icmp_type: u8, code: u8, info: u32) void {
        const out = &s.scratch;
        const at = ipPayloadAt(q.addr);
        const m = out[at..];
        @memset(m[0..8], 0);
        m[0] = icmp_type;
        m[1] = code;
        var head = m[8..];
        if (asIpv4(q.addr)) |a4| {
            if (icmp_type == 3 and code == 4) std.mem.writeInt(u16, m[6..8], @truncate(info), .big);
            if (icmp_type == 12) m[4] = @truncate(info);
            ipv4.write(m[8..], asIpv4(q.guest).?, a4, q.proto, q.ip_id, 0x4000, q.head_len);
            head = m[8 + ipv4.header_len ..];
        } else {
            if (icmp_type == 2 or icmp_type == 4) std.mem.writeInt(u32, m[4..8], info, .big);
            ipv6.write(m[8..], q.guest, q.addr, q.proto, 64, q.head_len);
            head = m[8 + ipv6.header_len ..];
        }
        @memcpy(head[0..q.head_len], q.head[0..q.head_len]);
        const len = @intFromPtr(head.ptr) + q.head_len - @intFromPtr(m.ptr);
        if (asIpv4(from)) |f4| {
            std.mem.writeInt(u16, m[2..4], ~ipv4.fold(ipv4.sum(0, m[0..len])), .big);
            s.ipHeader(out, f4, asIpv4(q.guest).?, ipv4.proto_icmp, 0, len);
            eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv4);
        } else {
            ndp.seal(m[0..len], from, q.guest);
            s.ipFrame(out, from, q.guest, ipv6.proto_icmp, len);
        }
        s.queue(out[0 .. at + len]);
    }

    /// A datagram or echo request from the guest with a TTL of 1 (or less) to a destination
    /// beyond the gateway: a time exceeded from the gateway (the ICMP errors extension). `upper`:
    /// the packet's `proto` header and what follows (8 bytes at least).
    fn timeExceeded(s: *Stack, p: Packet, proto: u8, upper: []const u8) void {
        var q: Quote = .{ .guest = p.src, .addr = p.dst, .proto = proto, .head = @splat(0), .ip_id = p.id };
        q.head_len = @intCast(@min(upper.len, Quote.max_quote));
        @memcpy(q.head[0..q.head_len], upper[0..q.head_len]);
        s.icmpError(s.gatewayOf(p.dst), q, if (asIpv4(p.dst) != null) 11 else 3, 0, 0);
    }

    /// The guest's TTL `ttl` (2 or more) for a datagram or echo request on `stream`, whose
    /// datagrams the server sends with `current` (the ICMP errors extension): one less, for the
    /// gateway, if it is below 64; the server's default (0) for the usual ones. Tells the server
    /// if that changes; false if the outbox has no room for it.
    fn hopLimit(s: *Stack, stream: u32, current: *u8, ttl: u8) bool {
        if (!s.client.icmp_errors) return true;
        const want: u8 = if (ttl >= 64) 0 else ttl - 1;
        if (want == current.*) return true;
        if (!s.client.hopLimit(stream, want)) return false;
        current.* = want;
        return true;
    }

    /// An ICMP error from beyond the gateway for a UDP or ICMP flow (the ICMP errors extension),
    /// or one that ended a TCP connect (the TCP ICMP errors extension, its CLOSE follows): to the
    /// guest from the host that sent it (the gateway if the server didn't say), quoting the
    /// guest's packet.
    fn errorDown(s: *Stack, user: u32, e: wisp.frame.IcmpError) void {
        var connect: ?*TcpEntry = null;
        const q: Quote = if (user & udp_user != 0) udp: {
            const flow = &s.udp[user & ~@as(u32, udp_user)];
            if (flow.stream == 0) return s.drop();
            flow.last = s.now;
            // The UDP header, then the start of the datagram as far as the server knows it.
            var q: Quote = .udpFlow(flow);
            const n: u8 = @intCast(@min(e.original.len, Quote.max_quote - 8));
            @memcpy(q.head[8..][0..n], e.original[0..n]);
            q.head_len = 8 + n;
            std.mem.writeInt(u16, q.head[4..6], udp.header_len + n, .big);
            break :udp q;
        } else if (user & icmp_user != 0) icmp: {
            const flow = &s.icmp[user & ~@as(u32, icmp_user)];
            if (flow.stream == 0) return s.drop();
            // The request it is about, if the server knows it.
            const seq = if (e.original.len >= 8) std.mem.readInt(u16, e.original[6..8], .big) else flow.seq;
            break :icmp .echo(flow, seq);
        } else if (user & probe_user == 0) tcp: {
            const entry = &s.tcp[user];
            if (entry.conn.state != .connecting) return s.drop();
            connect = entry;
            break :tcp .syn(entry);
        } else return s.drop();
        const v4 = asIpv4(q.addr) != null;
        const ok_type = if (v4)
            e.icmp_type == 3 or e.icmp_type == 11 or e.icmp_type == 12
        else
            e.icmp_type >= 1 and e.icmp_type <= 4;
        if (!ok_type) return s.drop();
        const from: Ip = switch (e.from.len) {
            0 => s.gatewayOf(q.addr),
            4 => if (v4) mapped(e.from[0..4].*) else return s.drop(),
            16 => if (!v4 and !ipv6.isIpv4Like(e.from[0..16].*)) e.from[0..16].* else return s.drop(),
            else => return s.drop(),
        };
        // The connect is over: the error says so, without an RST after it.
        if (connect) |entry| s.forget(entry);
        s.icmpError(from, q, e.icmp_type, e.code, e.info);
    }

    /// An echo request (`m`, ICMP or ICMPv6) from the guest to `dst` beyond the segment: out on
    /// the flow's ICMP stream if the server can ping that family, else dropped (no reply, as
    /// without the extension).
    fn echoOut(s: *Stack, src: Ip, dst: Ip, m: []const u8, ttl: u8) void {
        const family = if (asIpv4(dst) != null) wisp.frame.icmp_ipv4 else wisp.frame.icmp_ipv6;
        if (s.isLocal(dst) or m.len > wisp.max_data) return s.drop();
        if (s.client.icmp_errors and ttl <= 1) return s.timeExceeded(.{ .src = src, .dst = dst, .ttl = ttl, .payload = m }, if (asIpv4(dst) != null) ipv4.proto_icmp else ipv6.proto_icmp, m);
        if (s.client.icmp & family == 0) return s.drop();
        const ident = std.mem.readInt(u16, m[4..6], .big);
        const flow = for (&s.icmp) |*f| {
            if (f.stream != 0 and f.ident == ident and std.mem.eql(u8, &f.addr, &dst) and std.mem.eql(u8, &f.guest, &src)) break f;
        } else s.openEcho(src, ident, dst) orelse return s.drop();
        flow.last = s.now;
        flow.seq = std.mem.readInt(u16, m[6..8], .big);
        if (!s.hopLimit(flow.stream, &flow.ttl, ttl)) return s.drop();
        if (!s.client.send(flow.stream, &.{m})) return s.drop();
        s.stats.up += m.len;
    }

    fn openEcho(s: *Stack, guest: Ip, ident: u16, addr: Ip) ?*IcmpFlow {
        const index = for (s.icmp, 0..) |f, i| {
            if (f.stream == 0) break i;
        } else return null;
        var host: [max_host]u8 = undefined;
        const stream = s.client.connect(.icmp, hostName(&host, addr), 0, icmp_user | @as(u32, @intCast(index))) orelse return null;
        s.icmp[index] = .{ .stream = stream, .guest = guest, .addr = addr, .ident = ident, .last = s.now };
        s.stats.icmp_opened += 1;
        return &s.icmp[index];
    }

    /// An echo reply from the flow's destination: to the guest, with its identifier.
    fn echoDown(s: *Stack, flow: *IcmpFlow, bytes: []const u8) void {
        if (bytes.len < 8 or bytes.len > max_datagram) return s.drop();
        const v4 = asIpv4(flow.addr);
        const reply: u8 = if (v4 != null) 0 else ndp.type_echo_reply;
        if (bytes[0] != reply or bytes[1] != 0) return s.drop();
        flow.last = s.now;
        const m = s.datagram[0..bytes.len];
        @memcpy(m, bytes);
        std.mem.writeInt(u16, m[4..6], flow.ident, .big);
        if (v4) |a4| {
            m[2] = 0;
            m[3] = 0;
            std.mem.writeInt(u16, m[2..4], ~ipv4.fold(ipv4.sum(0, m)), .big);
            s.sendIp(a4, ipv4.proto_icmp, m);
        } else {
            ndp.seal(m, flow.addr, flow.guest);
            s.sendIp6(flow.addr, flow.guest, ipv6.proto_icmp, m);
        }
    }

    fn handleUdp(s: *Stack, p: Packet) void {
        const d = udp.parse(p.payload) orelse return s.drop();
        if (asIpv4(p.dst) != null and d.dst_port == dhcp.server_port) return s.handleDhcp(d);
        var dst = p.dst;
        var port = d.dst_port;
        const to_dns = s.isDns(p.dst) and d.dst_port == 53;
        if (to_dns) {
            dst = mapped(s.cfg.resolver);
            port = s.cfg.resolver_port;
        } else if (s.isLocal(p.dst) or std.mem.eql(u8, &p.dst, &mapped(ipv4.broadcast))) {
            return s.drop();
        } else if (s.client.icmp_errors and p.ttl <= 1) {
            return s.timeExceeded(p, ipv4.proto_udp, p.payload);
        }
        const flow = s.findFlow(p.src, d.src_port, p.dst, d.dst_port) orelse
            s.openFlow(p.src, d.src_port, p.dst, d.dst_port, dst, port) orelse return s.drop();
        flow.last = s.now;
        if (!to_dns and !s.hopLimit(flow.stream, &flow.ttl, p.ttl)) return s.drop();
        if (!s.client.send(flow.stream, &.{d.payload})) return s.drop();
        s.stats.up += d.payload.len;
    }

    fn findFlow(s: *Stack, guest: Ip, guest_port: u16, addr: Ip, port: u16) ?*UdpFlow {
        for (&s.udp) |*u| {
            if (u.stream != 0 and u.guest_port == guest_port and u.port == port and
                std.mem.eql(u8, &u.addr, &addr) and std.mem.eql(u8, &u.guest, &guest)) return u;
        }
        return null;
    }

    /// A new flow; with every slot taken, the one quiet for longest makes room (traceroute's
    /// probes are a flow each).
    fn openFlow(s: *Stack, guest: Ip, guest_port: u16, addr: Ip, port: u16, remote: Ip, remote_port: u16) ?*UdpFlow {
        const index = for (s.udp, 0..) |u, i| {
            if (u.stream == 0) break i;
        } else evict: {
            var oldest: usize = 0;
            for (s.udp, 0..) |u, i| {
                if (u.last < s.udp[oldest].last) oldest = i;
            }
            if (!s.client.close(s.udp[oldest].stream, .voluntary)) return null;
            s.udp[oldest] = .{};
            break :evict oldest;
        };
        var host: [max_host]u8 = undefined;
        const stream = s.client.connect(.udp, hostName(&host, remote), remote_port, udp_user | @as(u32, @intCast(index))) orelse return null;
        s.udp[index] = .{ .stream = stream, .guest = guest, .guest_port = guest_port, .addr = addr, .port = port, .last = s.now };
        s.stats.udp_opened += 1;
        return &s.udp[index];
    }

    /// A datagram from the flow's remote: to the guest, in fragments if needed.
    fn udpDown(s: *Stack, flow: *UdpFlow, payload: []const u8) void {
        if (payload.len > max_datagram) return s.drop();
        flow.last = s.now;
        const total = udp.header_len + payload.len;
        @memcpy(s.datagram[udp.header_len..][0..payload.len], payload);
        if (asIpv4(flow.addr)) |a4| {
            udp.write(&s.datagram, a4, asIpv4(flow.guest).?, flow.port, flow.guest_port, payload.len);
            s.sendIp(a4, ipv4.proto_udp, s.datagram[0..total]);
        } else {
            const sum = ipv6.pseudo(flow.addr, flow.guest, ipv6.proto_udp, total);
            udp.writeWithPseudo(&s.datagram, sum, flow.port, flow.guest_port, payload.len);
            s.sendIp6(flow.addr, flow.guest, ipv6.proto_udp, s.datagram[0..total]);
        }
    }

    /// Queues an IPv6 packet to the guest; larger than the MTU, it goes in fragments of at
    /// most 1448 bytes.
    fn sendIp6(s: *Stack, src: Ip, dst: Ip, proto: u8, payload: []const u8) void {
        const out = &s.scratch;
        const at = eth.header_len + ipv6.header_len;
        eth.write(out, s.cfg.guest_mac, s.cfg.gateway_mac, eth.type_ipv6);
        if (at + payload.len <= max_frame) {
            ipv6.write(out[eth.header_len..], src, dst, proto, 64, payload.len);
            @memcpy(out[at..][0..payload.len], payload);
            return s.queue(out[0 .. at + payload.len]);
        }
        const max = (max_frame - at - ipv6.frag_header_len) / 8 * 8;
        const id = s.frag_id;
        s.frag_id +%= 1;
        var off: usize = 0;
        while (off < payload.len) {
            const n = @min(payload.len - off, max);
            const more = off + n < payload.len;
            ipv6.write(out[eth.header_len..], src, dst, 44, 64, ipv6.frag_header_len + n);
            ipv6.writeFragment(out[at..], proto, off, more, id);
            @memcpy(out[at + ipv6.frag_header_len ..][0..n], payload[off..][0..n]);
            s.queue(out[0 .. at + ipv6.frag_header_len + n]);
            off += n;
        }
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

    /// Opens a TCP connection from the gateway to the guest's `port` for the stream `id`, which the
    /// caller picked (wisp/client.zig: with `inbound_bit`, and none that is open); `window`: how many
    /// DATA packets the client may send on it at first. What becomes of it goes out on the stream:
    /// a CONTINUE or a CLOSE with the reason. `held`: the outbox is full, try again once it is empty.
    pub fn connectGuest(s: *Stack, id: u32, port: u16, window: u32) Feed {
        if (!wisp.Client.isInbound(id) or s.client.find(id) != null or port == 0) return .failed;
        if (!s.client.ready()) return s.refused(id, .unreachable_host);
        const index = for (s.tcp, 0..) |e, i| {
            if (e.conn.state == .free) break i;
        } else return s.refused(id, .throttled);
        const addr = mapped(s.cfg.gateway);
        const guest = mapped(s.cfg.guest);
        const isn = s.nextIsn();
        // Any that isn't in use: the guest may still remember the last ones (TIME_WAIT).
        var from: u16 = first_dynamic_port + @as(u16, @truncate((isn >> 12) % (0x10000 - first_dynamic_port)));
        while (s.findTcp(guest, port, addr, from) != null) from = if (from == 0xffff) first_dynamic_port else from + 1;
        if (!s.client.accept(id, window, @intCast(index))) return s.refused(id, .throttled);
        const e = &s.tcp[index];
        e.* = .{
            .conn = e.conn,
            .addr = addr,
            .port = from,
            .guest = guest,
            .guest_port = port,
            .stream = id,
            .inbound = true,
            .lost = .connect_timeout,
        };
        e.conn.connect(s.now, isn, @intCast(max_frame - tcpPayloadAt(addr)));
        return .accepted;
    }

    fn refused(s: *Stack, id: u32, reason: CloseReason) Feed {
        return if (s.client.refuse(id, reason)) .accepted else .held;
    }

    fn nextIsn(s: *Stack) u32 {
        s.isn = s.isn *% 1_103_515_245 +% 12_345 +% @as(u32, @truncate(@as(u64, @bitCast(s.now))));
        return s.isn;
    }

    fn handleTcp(s: *Stack, p: Packet) void {
        const t = tcp.parse(p.payload) orelse return s.drop();
        const seg = t.seg;
        const opening = seg.flags & tcp.syn != 0 and seg.flags & (tcp.ack | tcp.rst) == 0;
        // A traceroute probe with a TTL of 1: the gateway is the first hop.
        if (opening and p.ttl <= 1 and s.client.tcp_icmp_errors and !s.isLocal(p.dst)) return s.timeExceeded(p, ipv4.proto_tcp, p.payload);
        const e = s.findTcp(p.src, t.src_port, p.dst, t.dst_port) orelse return s.newTcp(p, t);
        const c = &e.conn;
        if (opening and (c.state == .connecting or c.state == .syn_received) and (e.probe or s.isProbe(p, t.dst_port)) and
            (seg.seq != c.rcv_nxt -% 1 or p.ttl != e.syn_ttl or p.id != e.ip_id))
        {
            // Another probe from the same ports: the last one's answer no longer matters.
            s.forget(e);
            if (c.state != .free) return s.drop();
            return s.newTcp(p, t);
        }
        if (seg.flags & tcp.syn != 0 and seg.flags & tcp.ack == 0 and !e.inbound and c.state != .connecting and c.state != .syn_received) {
            // The guest reuses the port pair: the old connection is over.
            s.closeStream(e, .voluntary);
            c.state = .free;
            e.stream = 0;
            return s.newTcp(p, t);
        }
        const waiting = c.state == .syn_sent;
        if (c.input(s.now, seg) == .reset) {
            if (waiting) e.lost = .connection_refused;
            s.closeStream(e, e.lost);
        }
        s.opened(e);
        if (e.stream == 0 and c.up.len > 0) c.abort();
        s.flushUp(e);
        s.shutdownUp(e);
    }

    fn findTcp(s: *Stack, guest: Ip, guest_port: u16, addr: Ip, port: u16) ?*TcpEntry {
        for (&s.tcp) |*e| {
            if (e.conn.state != .free and e.guest_port == guest_port and e.port == port and
                std.mem.eql(u8, &e.addr, &addr) and std.mem.eql(u8, &e.guest, &guest)) return e;
        }
        return null;
    }

    /// Whether a SYN from the guest (`p`, to `port`) is a traceroute probe: a TTL below the
    /// default, beyond the gateway, with the TCP ICMP errors extension.
    fn isProbe(s: *const Stack, p: Packet, port: u16) bool {
        return s.client.tcp_icmp_errors and p.ttl < default_ttl and !(s.isDns(p.dst) and port == 53) and !s.isLocal(p.dst);
    }

    /// A segment for no connection: a SYN opens one; anything else but an RST gets an RST.
    fn newTcp(s: *Stack, p: Packet, t: tcp.Parsed) void {
        const seg = t.seg;
        if (seg.flags & tcp.rst != 0) return;
        if (seg.flags & tcp.syn == 0 or seg.flags & tcp.ack != 0) return s.reset(p, t);
        var remote = p.dst;
        var remote_port = t.dst_port;
        if (s.isDns(p.dst) and t.dst_port == 53) {
            remote = mapped(s.cfg.resolver);
            remote_port = s.cfg.resolver_port;
        } else if (s.isLocal(p.dst)) {
            return s.reset(p, t);
        }
        // A probe that can't go out is unanswered: an RST would be the destination's answer.
        const ttl_limited = s.isProbe(p, t.dst_port);
        if (!s.client.ready()) return if (ttl_limited) s.drop() else s.reset(p, t);
        const index = for (s.tcp, 0..) |e, i| {
            if (e.conn.state == .free) break i;
        } else return if (ttl_limited) s.drop() else s.reset(p, t);
        var host: [max_host]u8 = undefined;
        const stream = (if (ttl_limited)
            s.client.connectHopLimit(hostName(&host, remote), remote_port, p.ttl - 1, @intCast(index))
        else
            s.client.connect(.tcp, hostName(&host, remote), remote_port, @intCast(index))) orelse
            return if (ttl_limited) s.drop() else s.reset(p, t);
        const e = &s.tcp[index];
        e.* = .{
            .conn = e.conn,
            .addr = p.dst,
            .port = t.dst_port,
            .guest = p.src,
            .guest_port = t.src_port,
            .stream = stream,
            .probe = ttl_limited,
            .syn_ttl = p.ttl,
            .ip_id = p.id,
        };
        e.conn.open(s.now, seg, s.nextIsn(), @intCast(max_frame - tcpPayloadAt(p.dst)));
        if (s.client.find(stream).?.connected) e.conn.connected(s.now);
        s.stats.tcp_opened += 1;
    }

    /// Answers a segment with an RST (RFC 9293 3.10.7.1).
    fn reset(s: *Stack, p: Packet, t: tcp.Parsed) void {
        const seg = t.seg;
        var len: u32 = @intCast(seg.data.len);
        if (seg.flags & tcp.syn != 0) len += 1;
        if (seg.flags & tcp.fin != 0) len += 1;
        const o: tcp.Out = if (seg.flags & tcp.ack != 0)
            .{ .seq = seg.ack, .ack = 0, .flags = tcp.rst, .wnd = 0 }
        else
            .{ .seq = 0, .ack = seg.seq +% len, .flags = tcp.rst | tcp.ack, .wnd = 0 };
        s.queue(s.tcpFrame(&s.scratch, p.dst, t.dst_port, p.src, t.src_port, o, false));
    }

    /// Live connections and flows.
    /// How many bytes of DATA the Wisp stream `id` takes now: the room in its connection's
    /// buffer; the most there is for other streams (they take everything).
    pub fn roomFor(s: *Stack, id: u32) usize {
        const st = s.client.find(id) orelse return std.math.maxInt(usize);
        if (st.user & (udp_user | icmp_user | probe_user) != 0) return std.math.maxInt(usize);
        const c = &s.tcp[st.user].conn;
        if (c.state == .closed or c.remote_fin) return std.math.maxInt(usize);
        return c.down.free();
    }

    pub fn counts(s: *const Stack) struct { tcp: u32, udp: u32, icmp: u32 } {
        var n: u32 = 0;
        for (&s.tcp) |*e| {
            if (e.conn.state != .free) n += 1;
        }
        var m: u32 = 0;
        for (&s.udp) |*u| {
            if (u.stream != 0) m += 1;
        }
        var k: u32 = 0;
        for (&s.icmp) |*f| {
            if (f.stream != 0) k += 1;
        }
        return .{ .tcp = n, .udp = m, .icmp = k };
    }
};

const max_host = 46;

/// `a` as text for a CONNECT: dotted quad, or the IPv6 literal (no brackets).
fn hostName(buf: *[max_host]u8, ip: Ip) []const u8 {
    if (asIpv4(ip)) |a| return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }) catch unreachable;
    const u: std.Io.net.Ip6Address.Unresolved = .{ .bytes = ip, .interface_name = null };
    return std.fmt.bufPrint(buf, "{f}", .{u}) catch unreachable;
}
