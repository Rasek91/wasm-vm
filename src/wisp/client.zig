//! The client side of Wisp, for the engine's user-space network stack (engine/net/nat.zig): the
//! handshake, the stream table with each TCP stream's flow-control window, and the packets to
//! send, queued in an outbox the host drains onto the WebSocket. No I/O and no allocation: the
//! host feeds every message it receives to `receive` and sends every record of the outbox.
//!
//! Handshake: the first packet tells the version. A v2 server (the page offered the `wisp-v2`
//! subprotocol and the server took it) starts with INFO; the client answers with its own INFO
//! (UDP and stream confirmation, and those of wasm-vm's extensions the server listed: the two
//! half-closes, ICMP echo, ICMP errors (also TCP's), and downlink flow control if the owner set
//! `credit_window`, see frame.zig) and then waits for the CONTINUE on stream 0, as a v1 server
//! sends it first. That CONTINUE carries the window every TCP stream starts with.
//!
//! Streams: ids count up from 1, picked so that `id % max_streams` is a free slot, which makes
//! the lookup a single index. With stream confirmation (v2), a TCP stream is connected when its
//! first CONTINUE arrives (`Event.connected`); without it, as soon as it is opened. A CONTINUE
//! replaces the stream's allowance. UDP and ICMP streams have no flow control. A CLOSE from the
//! server frees the slot; one from the client too (the server sends nothing back).
//!
//! Streams the other way, for connections into the guest (`accept`): their ids have the top bit
//! set (`inbound_bit`), which the client's own never have, and whoever opens one picks it. No
//! packet opens one, so a server can't: the page does, for what it lets in (web/inbound.js), and
//! the stream's packets may then come from the page or the server. From there the sides are as
//! for the client's own streams, with both half-closes and the downlink flow control whether the
//! server has the extensions or not:
//! - The client says CONTINUE once the guest took the connection (its number, the downlink window
//!   `inbound_window`: how many bytes of DATA the opener may be ahead of the guest; it needn't wait
//!   for the CONTINUE with them), or CLOSE with why it didn't: refused, no answer in time, the
//!   guest's firewall (blocked), no room for more (throttled).
//! - DATA both ways, the opener's as far as the client's CREDITs allow, the client's as far as the
//!   opener's CONTINUEs do; SHUTDOWN after the last of it.
//! - CLOSE from the client once both sides are done (voluntary) or the guest reset the connection
//!   (network error); from the opener whenever it wants, with the reason voluntary the guest still
//!   gets what came before it.
//!
//! The outbox holds records of a little-endian u32 length and that many bytes of one packet.

const std = @import("std");
pub const frame = @import("frame.zig");

pub const max_streams = 256;
/// Streams into the guest at once: half of what its network stack has connections for.
pub const max_inbound = frame.max_inbound;
pub const inbound_bit = frame.inbound_bit;
pub const inbound_window = frame.inbound_window;
/// The largest DATA payload the client sends: every packet counts once against the window,
/// whatever its size, and the server caps messages at 1 MiB.
pub const max_data = 64 << 10;
/// What an outbox record adds to a packet.
pub const record_header = 4;

pub const Version = enum(u8) { v1 = 1, v2 = 2 };

pub const State = enum(u8) {
    /// No WebSocket.
    closed,
    /// Waiting for the server's INFO (v2) or initial CONTINUE.
    handshake,
    ready,
};

pub const Stream = struct {
    /// 0: the slot is free.
    id: u32 = 0,
    kind: frame.StreamType = .tcp,
    window: frame.ClientWindow = .{ .remaining = 0 },
    /// The server confirmed the TCP stream (or the protocol has no confirmations).
    connected: bool = false,
    /// The owner's handle for the stream, given back with its events.
    user: u32 = 0,
};

pub const Event = union(enum) {
    /// Nothing for the owner (a packet for a stream it no longer has, a CONTINUE on stream 0, ...).
    none,
    /// The handshake is done: streams can be opened.
    ready,
    /// A TCP stream is connected (stream confirmation).
    connected: u32,
    data: struct { user: u32, id: u32, bytes: []const u8 },
    /// A TCP stream may send again (a CONTINUE).
    window: u32,
    /// The server closed the stream; its slot is free.
    closed: struct { user: u32, reason: frame.CloseReason },
    /// The destination is done sending on the TCP stream (the downlink half-close extension); the
    /// stream stays open for the client's data.
    shutdown: u32,
    /// An ICMP error for the UDP or ICMP stream (the ICMP errors extension); it stays open. Or one
    /// that ended a TCP stream's connect (the TCP ICMP errors extension); its CLOSE follows.
    icmp_error: struct { user: u32, err: frame.IcmpError },
};

pub const ReceiveError = error{
    /// The server broke the protocol (a malformed packet, the handshake out of order, a CLOSE on
    /// stream 0): the connection should be dropped.
    Protocol,
};

pub const Client = struct {
    state: State = .closed,
    version: Version = .v1,
    /// Both sides support UDP streams (v1 servers always do).
    udp: bool = true,
    /// v2 stream confirmation is on.
    confirm: bool = false,
    /// The half-close extension is on (`shutdown`).
    half_close: bool = false,
    /// The downlink half-close extension is on (`Event.shutdown`).
    downlink_half_close: bool = false,
    /// The ICMP errors extension is on (`Event.icmp_error`, `hopLimit`).
    icmp_errors: bool = false,
    /// The TCP ICMP errors extension is on (`connectHopLimit`, `Event.icmp_error` for TCP streams).
    tcp_icmp_errors: bool = false,
    /// The families the server can ping (`frame.icmp_ipv4 | frame.icmp_ipv6`), 0 without the
    /// ICMP extension.
    icmp: u8 = 0,
    /// The downlink window the owner asks for (the downlink flow control extension; 0: none),
    /// kept across connections, and whether the server took it: the owner then sends `credit`
    /// for the bytes it takes from each TCP stream.
    credit_window: u32 = 0,
    credit: bool = false,
    /// The window every TCP stream starts with (the CONTINUE on stream 0).
    buffer_size: u32 = 0,
    next_id: u32 = 1,
    live: u32 = 0,
    streams: [max_streams]Stream = @splat(.{}),
    inbound: [max_inbound]Stream = @splat(.{}),
    out: []u8,
    out_len: usize = 0,

    pub fn init(out: []u8) Client {
        return .{ .out = out };
    }

    /// The WebSocket is open: start the handshake.
    pub fn open(c: *Client) void {
        c.reset();
        c.state = .handshake;
    }

    /// The WebSocket is gone: every stream with it (the owner drops its own state).
    pub fn reset(c: *Client) void {
        const out = c.out;
        const next = c.next_id;
        const window = c.credit_window;
        c.* = .{ .out = out, .next_id = next, .credit_window = window };
    }

    pub fn ready(c: *const Client) bool {
        return c.state == .ready;
    }

    /// The outbox's records so far; `drained` empties it.
    pub fn outbox(c: *const Client) []const u8 {
        return c.out[0..c.out_len];
    }

    pub fn drained(c: *Client) void {
        c.out_len = 0;
    }

    /// Whether a packet of `n` bytes still fits into the outbox.
    pub fn room(c: *const Client, n: usize) bool {
        return c.out.len - c.out_len >= record_header + n;
    }

    /// The open stream with this id.
    pub fn find(c: *Client, id: u32) ?*Stream {
        if (id == 0) return null;
        if (isInbound(id)) {
            return for (&c.inbound) |*s| {
                if (s.id == id) break s;
            } else null;
        }
        const s = &c.streams[id % max_streams];
        return if (s.id == id) s else null;
    }

    pub fn isInbound(id: u32) bool {
        return id & inbound_bit != 0;
    }

    /// Takes a stream into the guest that the other side opened with the free id `id` and a window
    /// of `window` packets; false if there are too many.
    pub fn accept(c: *Client, id: u32, window: u32, user: u32) bool {
        std.debug.assert(isInbound(id) and c.find(id) == null);
        const s = for (&c.inbound) |*s| {
            if (s.id == 0) break s;
        } else return false;
        s.* = .{ .id = id, .kind = .tcp, .window = .init(window), .connected = true, .user = user };
        return true;
    }

    /// Says that the guest took the connection of the stream `id`. False if the outbox has no room
    /// for it.
    pub fn accepted(c: *Client, id: u32) bool {
        if (!c.room(frame.header_len + 4)) return false;
        c.put(.{ .stream_id = id, .payload = .{ .@"continue" = inbound_window } });
        return true;
    }

    /// Says why there is no stream `id` into the guest (one `accept` didn't take). False if the
    /// outbox has no room for it.
    pub fn refuse(c: *Client, id: u32, reason: frame.CloseReason) bool {
        if (!c.room(frame.header_len + 1)) return false;
        c.put(.{ .stream_id = id, .payload = .{ .close = reason } });
        return true;
    }

    /// Opens a stream to `host`:`port` (an IP literal or a name) and returns its id; null if the
    /// client isn't ready, the table or the outbox is full, or the server has no UDP (no ICMP).
    pub fn connect(c: *Client, kind: frame.StreamType, host: []const u8, port: u16, user: u32) ?u32 {
        return c.openStream(kind, host, port, user, 0);
    }

    /// Opens a TCP stream whose packets go out with the TTL / hop limit `hop_limit` (1-255; the
    /// TCP ICMP errors extension), as `connect`.
    pub fn connectHopLimit(c: *Client, host: []const u8, port: u16, hop_limit: u8, user: u32) ?u32 {
        std.debug.assert(c.tcp_icmp_errors and hop_limit != 0);
        return c.openStream(.tcp, host, port, user, hop_limit);
    }

    fn openStream(c: *Client, kind: frame.StreamType, host: []const u8, port: u16, user: u32, hop_limit: u8) ?u32 {
        if (c.state != .ready or c.live == max_streams) return null;
        if (kind == .udp and !c.udp) return null;
        if (kind == .icmp and c.icmp == 0) return null;
        const packet_len = frame.header_len + 3 + host.len + @intFromBool(hop_limit != 0);
        if (!c.room(packet_len)) return null;
        var id = c.next_id;
        while (id == 0 or c.streams[id % max_streams].id != 0) id = (id + 1) & ~@as(u32, inbound_bit);
        c.next_id = (id + 1) & ~@as(u32, inbound_bit);
        c.streams[id % max_streams] = .{
            .id = id,
            .kind = kind,
            .window = .init(c.buffer_size),
            .connected = kind != .tcp or !c.confirm,
            .user = user,
        };
        c.live += 1;
        const target: frame.Connect = .{ .stream_type = kind, .port = port, .hostname = host };
        c.put(.{ .stream_id = id, .payload = if (hop_limit == 0) .{ .connect = target } else .{ .connect_hop_limit = .{ .hop_limit = hop_limit, .connect = target } } });
        return id;
    }

    /// Whether DATA can go out on the stream now: it is connected and (TCP) has allowance.
    pub fn canSend(c: *Client, id: u32) bool {
        const s = c.find(id) orelse return false;
        return s.connected and (s.kind != .tcp or s.window.remaining > 0);
    }

    /// Queues one DATA packet with the bytes of `parts` (at most `max_data` in all), taking one
    /// packet of the stream's allowance. False if it can't go now (see `canSend`) or the outbox is
    /// full.
    pub fn send(c: *Client, id: u32, parts: []const []const u8) bool {
        var n: usize = 0;
        for (parts) |p| n += p.len;
        std.debug.assert(n <= max_data);
        if (!c.canSend(id) or !c.room(frame.header_len + n)) return false;
        const s = c.find(id).?;
        if (s.kind == .tcp) _ = s.window.take();
        c.putRecord(frame.header_len + n);
        c.append(&frame.header(.data, id));
        for (parts) |p| c.append(p);
        return true;
    }

    /// Half-closes the TCP stream (the half-close extension): nothing more is sent on it, the
    /// server passes the end on to the destination and the stream stays open for what comes
    /// back. False if the outbox has no room for it.
    pub fn shutdown(c: *Client, id: u32) bool {
        std.debug.assert(c.half_close or isInbound(id));
        if (c.find(id) == null) return true;
        if (!c.room(frame.header_len)) return false;
        c.put(.{ .stream_id = id, .payload = .shutdown });
        return true;
    }

    /// Sets the TTL / hop limit of the UDP or ICMP stream's next datagrams (the ICMP errors
    /// extension; 0: the server's default). False if the outbox has no room for it.
    pub fn hopLimit(c: *Client, id: u32, ttl: u8) bool {
        std.debug.assert(c.icmp_errors);
        if (c.find(id) == null) return true;
        if (!c.room(frame.header_len + 1)) return false;
        c.put(.{ .stream_id = id, .payload = .{ .hop_limit = ttl } });
        return true;
    }

    /// Tells the server the TCP stream may send `n` more bytes (the downlink flow control
    /// extension). False if the outbox has no room for it.
    pub fn grant(c: *Client, id: u32, n: u32) bool {
        std.debug.assert(c.credit or isInbound(id));
        if (c.find(id) == null) return true;
        if (!c.room(frame.header_len + 4)) return false;
        c.put(.{ .stream_id = id, .payload = .{ .credit = n } });
        return true;
    }

    /// Closes the stream (its slot is free at once; the server sends nothing back). Returns
    /// false, keeping the stream, if the outbox has no room for the CLOSE.
    pub fn close(c: *Client, id: u32, reason: frame.CloseReason) bool {
        const s = c.find(id) orelse return true;
        if (!c.room(frame.header_len + 1)) return false;
        c.free(s);
        c.put(.{ .stream_id = id, .payload = .{ .close = reason } });
        return true;
    }

    fn free(c: *Client, s: *Stream) void {
        if (!isInbound(s.id)) c.live -= 1;
        s.* = .{};
    }

    /// Handles one message from the server.
    pub fn receive(c: *Client, bytes: []const u8) ReceiveError!Event {
        const p = frame.decode(bytes) catch |err| switch (err) {
            // Packet types of later versions.
            error.UnknownType => return .none,
            error.Truncated => return error.Protocol,
        };
        switch (c.state) {
            .closed => return .none,
            .handshake => return c.handshake(p),
            .ready => {},
        }
        switch (p.payload) {
            .data => |d| {
                const s = c.find(p.stream_id) orelse return .none;
                return .{ .data = .{ .user = s.user, .id = s.id, .bytes = d } };
            },
            .@"continue" => |remaining| {
                if (p.stream_id == 0) return .none;
                const s = c.find(p.stream_id) orelse return .none;
                if (s.kind != .tcp) return .none;
                s.window.update(remaining);
                if (!s.connected) {
                    s.connected = true;
                    return .{ .connected = s.user };
                }
                return .{ .window = s.user };
            },
            .close => |reason| {
                if (p.stream_id == 0) return error.Protocol;
                const s = c.find(p.stream_id) orelse return .none;
                const user = s.user;
                c.free(s);
                return .{ .closed = .{ .user = user, .reason = reason } };
            },
            .shutdown => {
                if (!c.downlink_half_close and !isInbound(p.stream_id)) return .none;
                const s = c.find(p.stream_id) orelse return .none;
                if (s.kind != .tcp) return .none;
                return .{ .shutdown = s.user };
            },
            .icmp_error => |e| {
                const s = c.find(p.stream_id) orelse return .none;
                if (!(if (s.kind == .tcp) c.tcp_icmp_errors else c.icmp_errors)) return .none;
                return .{ .icmp_error = .{ .user = s.user, .err = e } };
            },
            // Servers don't open streams; INFO belongs to the handshake; the published ports
            // extension is the page's (web/forward.js): it answers its packets and opens what it
            // lets in.
            .connect, .info, .hop_limit, .credit, .connect_hop_limit, .listen, .listening, .accept => return .none,
        }
    }

    fn handshake(c: *Client, p: frame.Packet) ReceiveError!Event {
        if (p.stream_id != 0) return error.Protocol;
        switch (p.payload) {
            .info => |info| {
                if (c.version == .v2 or info.major < 2) return error.Protocol;
                c.version = .v2;
                var server_udp = false;
                var publish = false;
                var it: frame.ExtensionIterator = .{ .bytes = info.extensions };
                while (it.next() catch return error.Protocol) |ext| switch (ext.id) {
                    .udp => server_udp = true,
                    .stream_confirmation => c.confirm = true,
                    .half_close => c.half_close = true,
                    .downlink_half_close => c.downlink_half_close = true,
                    .icmp_errors => c.icmp_errors = true,
                    .tcp_icmp_errors => c.tcp_icmp_errors = true,
                    .publish => publish = true,
                    .icmp => c.icmp = if (ext.payload.len > 0) ext.payload[0] & (frame.icmp_ipv4 | frame.icmp_ipv6) else 0,
                    .downlink_credit => c.credit = c.credit_window >= frame.min_downlink_window,
                    else => {},
                };
                c.udp = server_udp;
                // wasm-vm's own extensions only for a server that has them: other servers get
                // the INFO they always did.
                var extensions: [64]u8 = undefined;
                var n = frame.putExtension(&extensions, 0, .udp, "") catch unreachable;
                n = frame.putExtension(&extensions, n, .stream_confirmation, "") catch unreachable;
                if (c.half_close) n = frame.putExtension(&extensions, n, .half_close, "") catch unreachable;
                if (c.icmp != 0) n = frame.putExtension(&extensions, n, .icmp, "") catch unreachable;
                if (c.downlink_half_close) n = frame.putExtension(&extensions, n, .downlink_half_close, "") catch unreachable;
                if (c.icmp_errors) n = frame.putExtension(&extensions, n, .icmp_errors, "") catch unreachable;
                if (c.credit) {
                    var window: [4]u8 = undefined;
                    std.mem.writeInt(u32, &window, c.credit_window, .little);
                    n = frame.putExtension(&extensions, n, .downlink_credit, &window) catch unreachable;
                }
                if (c.tcp_icmp_errors) n = frame.putExtension(&extensions, n, .tcp_icmp_errors, "") catch unreachable;
                if (publish) n = frame.putExtension(&extensions, n, .publish, "") catch unreachable;
                c.put(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = extensions[0..n] } } });
                return .none;
            },
            .@"continue" => |size| {
                c.buffer_size = size;
                c.state = .ready;
                return .ready;
            },
            else => return error.Protocol,
        }
    }

    fn put(c: *Client, p: frame.Packet) void {
        const n = p.len();
        std.debug.assert(c.room(n));
        c.putRecord(n);
        _ = p.encode(c.out[c.out_len..]) catch unreachable;
        c.out_len += n;
    }

    fn putRecord(c: *Client, n: usize) void {
        std.mem.writeInt(u32, c.out[c.out_len..][0..4], @intCast(n), .little);
        c.out_len += record_header;
    }

    fn append(c: *Client, bytes: []const u8) void {
        @memcpy(c.out[c.out_len..][0..bytes.len], bytes);
        c.out_len += bytes.len;
    }
};

/// Splits an outbox into its packets.
pub const RecordIterator = struct {
    bytes: []const u8,

    pub fn next(it: *RecordIterator) ?[]const u8 {
        if (it.bytes.len < record_header) return null;
        const n = std.mem.readInt(u32, it.bytes[0..4], .little);
        const p = it.bytes[record_header..][0..n];
        it.bytes = it.bytes[record_header + n ..];
        return p;
    }
};

const testing = std.testing;

/// A fake server: encodes packets for the client and decodes the client's outbox.
const Fake = struct {
    buffer: [256]u8 = undefined,

    fn packet(f: *Fake, p: frame.Packet) []const u8 {
        return p.encode(&f.buffer) catch unreachable;
    }

    /// The client's packets since the last call, decoded (slices into the outbox).
    fn sent(c: *Client, out: []frame.Packet) ![]frame.Packet {
        var it: RecordIterator = .{ .bytes = c.outbox() };
        var n: usize = 0;
        while (it.next()) |bytes| : (n += 1) out[n] = try frame.decode(bytes);
        return out[0..n];
    }
};

test "v2 handshake: INFO both ways, then the CONTINUE on stream 0" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .data = "x" } })));
    c.open();
    var exts: [16]u8 = undefined;
    var n = try frame.putExtension(&exts, 0, .udp, "");
    n = try frame.putExtension(&exts, n, .stream_confirmation, "");
    try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } })));
    try testing.expect(!c.ready());
    try testing.expect(c.confirm and c.udp);
    var packets: [8]frame.Packet = undefined;
    const sent = try Fake.sent(&c, &packets);
    try testing.expectEqual(1, sent.len);
    const info = sent[0].payload.info;
    try testing.expectEqual(2, info.major);
    var it: frame.ExtensionIterator = .{ .bytes = info.extensions };
    try testing.expectEqual(frame.ExtensionId.udp, (try it.next()).?.id);
    try testing.expectEqual(frame.ExtensionId.stream_confirmation, (try it.next()).?.id);
    c.drained();
    try testing.expectEqual(Event.ready, try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 128 } })));
    try testing.expectEqual(.v2, c.version);
    try testing.expectEqual(128, c.buffer_size);
}

test "v2 handshake with wasm-vm's extensions: half-close, ICMP and published ports" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    c.open();
    var exts: [40]u8 = undefined;
    var n = try frame.putExtension(&exts, 0, .udp, "");
    n = try frame.putExtension(&exts, n, .stream_confirmation, "");
    n = try frame.putExtension(&exts, n, .half_close, "");
    n = try frame.putExtension(&exts, n, .icmp, &.{frame.icmp_ipv4});
    n = try frame.putExtension(&exts, n, .publish, "");
    _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } }));
    try testing.expect(c.half_close);
    try testing.expectEqual(frame.icmp_ipv4, c.icmp);
    var packets: [8]frame.Packet = undefined;
    var sent = try Fake.sent(&c, &packets);
    var it: frame.ExtensionIterator = .{ .bytes = sent[0].payload.info.extensions };
    var ids: [5]frame.ExtensionId = undefined;
    for (&ids) |*id| id.* = (try it.next()).?.id;
    try testing.expectEqual(null, try it.next());
    try testing.expectEqualSlices(frame.ExtensionId, &.{ .udp, .stream_confirmation, .half_close, .icmp, .publish }, &ids);
    c.drained();
    _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }));

    // ICMP streams are ready at once, without flow control.
    const ping = c.connect(.icmp, "1.1.1.1", 0, 3).?;
    try testing.expect(c.canSend(ping));
    for (0..20) |_| try testing.expect(c.send(ping, &.{"\x08\x00\x00\x00\x00\x00\x00\x01"}));
    const ev = try c.receive(f.packet(.{ .stream_id = ping, .payload = .{ .data = "\x00\x00\x00\x00\x00\x00\x00\x01" } }));
    try testing.expectEqual(3, ev.data.user);
    c.drained();

    // SHUTDOWN after the stream's data.
    const id = c.connect(.tcp, "1.2.3.4", 80, 4).?;
    _ = try c.receive(f.packet(.{ .stream_id = id, .payload = .{ .@"continue" = 8 } }));
    try testing.expect(c.send(id, &.{"x"}));
    try testing.expect(c.shutdown(id));
    sent = try Fake.sent(&c, &packets);
    try testing.expectEqual(3, sent.len);
    try testing.expectEqual(frame.Payload.shutdown, sent[2].payload);
    try testing.expectEqual(id, sent[2].stream_id);
    // The stream stays open for the reply.
    try testing.expect(c.find(id) != null);

    // Without the extensions (a server that doesn't list them) the INFO is as before and there
    // is no ICMP.
    var plain: Client = .init(&out);
    plain.open();
    n = try frame.putExtension(&exts, 0, .udp, "");
    _ = try plain.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } }));
    sent = try Fake.sent(&plain, &packets);
    it = .{ .bytes = sent[0].payload.info.extensions };
    try testing.expectEqual(frame.ExtensionId.udp, (try it.next()).?.id);
    try testing.expectEqual(frame.ExtensionId.stream_confirmation, (try it.next()).?.id);
    try testing.expectEqual(null, try it.next());
    plain.drained();
    _ = try plain.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }));
    try testing.expect(!plain.half_close);
    try testing.expectEqual(null, plain.connect(.icmp, "1.1.1.1", 0, 3));
}

test "v2 handshake with the downlink half-close and ICMP errors extensions" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    var exts: [64]u8 = undefined;
    var n = try frame.putExtension(&exts, 0, .udp, "");
    n = try frame.putExtension(&exts, n, .stream_confirmation, "");
    n = try frame.putExtension(&exts, n, .downlink_half_close, "");
    n = try frame.putExtension(&exts, n, .icmp_errors, "");
    const with = exts[0..n];
    // The same packets reach a client whose server doesn't list them: they are ignored.
    for ([_]bool{ true, false }) |listed| {
        c.open();
        const info: []const u8 = if (listed) with else exts[0..10];
        _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = info } } }));
        try testing.expectEqual(listed, c.downlink_half_close);
        try testing.expectEqual(listed, c.icmp_errors);
        var packets: [8]frame.Packet = undefined;
        const sent = try Fake.sent(&c, &packets);
        var it: frame.ExtensionIterator = .{ .bytes = sent[0].payload.info.extensions };
        var count: usize = 0;
        while (try it.next()) |ext| : (count += 1) {
            if (!listed) try testing.expect(ext.id != .downlink_half_close and ext.id != .icmp_errors);
        }
        try testing.expectEqual(@as(usize, if (listed) 4 else 2), count);
        c.drained();
        _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }));

        const tcp_id = c.connect(.tcp, "1.2.3.4", 80, 4).?;
        const udp_id = c.connect(.udp, "1.2.3.4", 33434, 5).?;
        _ = try c.receive(f.packet(.{ .stream_id = tcp_id, .payload = .{ .@"continue" = 8 } }));
        const shut = try c.receive(f.packet(.{ .stream_id = tcp_id, .payload = .shutdown }));
        const err = try c.receive(f.packet(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = "\x0a\x00\x00\x01", .original = "abc" } } }));
        // Neither on the other kind of stream.
        try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = udp_id, .payload = .shutdown })));
        try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = tcp_id, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 1, .from = "" } } })));
        if (!listed) {
            try testing.expectEqual(Event.none, shut);
            try testing.expectEqual(Event.none, err);
            continue;
        }
        try testing.expectEqual(Event{ .shutdown = 4 }, shut);
        try testing.expectEqual(5, err.icmp_error.user);
        try testing.expectEqual(11, err.icmp_error.err.icmp_type);
        try testing.expectEqualSlices(u8, "\x0a\x00\x00\x01", err.icmp_error.err.from);
        try testing.expectEqualStrings("abc", err.icmp_error.err.original);
        // The stream stays open after both; HOP_LIMIT goes out on it.
        try testing.expect(c.find(tcp_id) != null and c.find(udp_id) != null);
        c.drained();
        try testing.expect(c.hopLimit(udp_id, 3));
        const hop = try Fake.sent(&c, &packets);
        try testing.expectEqualDeep(frame.Packet{ .stream_id = udp_id, .payload = .{ .hop_limit = 3 } }, hop[0]);
        c.drained();
    }
}

test "v2 handshake with the TCP ICMP errors extension: CONNECT_HOP_LIMIT, errors on TCP streams" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    var exts: [64]u8 = undefined;
    var n = try frame.putExtension(&exts, 0, .udp, "");
    n = try frame.putExtension(&exts, n, .stream_confirmation, "");
    const without = n;
    n = try frame.putExtension(&exts, n, .tcp_icmp_errors, "");
    for ([_]bool{ true, false }) |listed| {
        c.open();
        _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..if (listed) n else without] } } }));
        try testing.expectEqual(listed, c.tcp_icmp_errors);
        // Without the ICMP errors extension for UDP and ICMP streams.
        try testing.expect(!c.icmp_errors);
        var packets: [8]frame.Packet = undefined;
        var it: frame.ExtensionIterator = .{ .bytes = (try Fake.sent(&c, &packets))[0].payload.info.extensions };
        var echoed = false;
        while (try it.next()) |ext| echoed = echoed or ext.id == .tcp_icmp_errors;
        try testing.expectEqual(listed, echoed);
        c.drained();
        _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }));
        const tcp_id = (if (listed) c.connectHopLimit("1.2.3.4", 80, 3, 7) else c.connect(.tcp, "1.2.3.4", 80, 7)).?;
        const sent = try Fake.sent(&c, &packets);
        if (listed) {
            try testing.expectEqualDeep(frame.Packet{ .stream_id = tcp_id, .payload = .{ .connect_hop_limit = .{
                .hop_limit = 3,
                .connect = .{ .stream_type = .tcp, .port = 80, .hostname = "1.2.3.4" },
            } } }, sent[0]);
        }
        c.drained();
        const udp_id = c.connect(.udp, "1.2.3.4", 33434, 8).?;
        const err = try c.receive(f.packet(.{ .stream_id = tcp_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = "\x0a\x00\x00\x01" } } }));
        // Not on UDP streams: that is the other extension.
        try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = udp_id, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = "" } } })));
        if (!listed) {
            try testing.expectEqual(Event.none, err);
            continue;
        }
        try testing.expectEqual(7, err.icmp_error.user);
        try testing.expectEqualSlices(u8, "\x0a\x00\x00\x01", err.icmp_error.err.from);
        try testing.expectEqual(Event{ .closed = .{ .user = 7, .reason = .unreachable_host } }, try c.receive(f.packet(.{ .stream_id = tcp_id, .payload = .{ .close = .unreachable_host } })));
    }
}

test "v2 handshake with the downlink flow control extension: the window, CREDIT" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    var exts: [64]u8 = undefined;
    var n = try frame.putExtension(&exts, 0, .udp, "");
    n = try frame.putExtension(&exts, n, .stream_confirmation, "");
    const without = n;
    n = try frame.putExtension(&exts, n, .downlink_credit, "");
    // Only when both the owner wants it and the server lists it.
    for ([_]u32{ 0, 256 << 10 }) |window| {
        for ([_]bool{ true, false }) |listed| {
            c.credit_window = window;
            c.open();
            const info = if (listed) exts[0..n] else exts[0..without];
            _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = info } } }));
            const on = listed and window > 0;
            try testing.expectEqual(on, c.credit);
            var packets: [8]frame.Packet = undefined;
            const sent = try Fake.sent(&c, &packets);
            var it: frame.ExtensionIterator = .{ .bytes = sent[0].payload.info.extensions };
            var found: ?[]const u8 = null;
            while (try it.next()) |ext| {
                if (ext.id == .downlink_credit) found = ext.payload;
            }
            if (on) try testing.expectEqualSlices(u8, "\x00\x00\x04\x00", found.?) else try testing.expectEqual(null, found);
            c.drained();
            _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }));
            if (!on) continue;
            const id = c.connect(.tcp, "1.2.3.4", 80, 4).?;
            c.drained();
            try testing.expect(c.grant(id, 65536));
            const credit = try Fake.sent(&c, &packets);
            try testing.expectEqualDeep(frame.Packet{ .stream_id = id, .payload = .{ .credit = 65536 } }, credit[0]);
            c.drained();
        }
    }
    // The window is kept across connections.
    c.reset();
    try testing.expectEqual(256 << 10, c.credit_window);
}

test "v1 fallback: the server starts with CONTINUE" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    c.open();
    try testing.expectEqual(Event.ready, try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 64 } })));
    try testing.expectEqual(.v1, c.version);
    try testing.expect(!c.confirm);
    try testing.expectEqual(0, c.outbox().len);
    // Without confirmations a TCP stream can send at once, up to the window.
    const id = c.connect(.tcp, "93.184.215.14", 80, 7).?;
    try testing.expect(c.canSend(id));
    try testing.expectEqual(64, c.find(id).?.window.remaining);
}

test "handshake errors" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    c.open();
    try testing.expectError(error.Protocol, c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .data = "x" } })));
    c.open();
    try testing.expectError(error.Protocol, c.receive(f.packet(.{ .stream_id = 3, .payload = .{ .@"continue" = 1 } })));
    c.open();
    try testing.expectError(error.Protocol, c.receive("\x02\x00"));
    c.open();
    // Unknown packet types are skipped.
    try testing.expectEqual(Event.none, try c.receive("\x09\x00\x00\x00\x00"));
    try testing.expectEqual(Event.ready, try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 8 } })));
    try testing.expectError(error.Protocol, c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .close = .unknown } })));
}

test "streams: confirmation, flow control, data, close" {
    var out: [4096]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    try testing.expectEqual(null, c.connect(.tcp, "1.2.3.4", 80, 1));
    c.open();
    var exts: [16]u8 = undefined;
    const n = try frame.putExtension(&exts, 0, .stream_confirmation, "");
    _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } }));
    _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 2 } }));
    c.drained();
    // No UDP extension from the server: no UDP streams.
    try testing.expectEqual(null, c.connect(.udp, "1.1.1.1", 53, 2));

    const id = c.connect(.tcp, "1.2.3.4", 443, 5).?;
    try testing.expectEqual(1, id);
    var packets: [8]frame.Packet = undefined;
    var sent = try Fake.sent(&c, &packets);
    try testing.expectEqualDeep(frame.Connect{ .stream_type = .tcp, .port = 443, .hostname = "1.2.3.4" }, sent[0].payload.connect);
    c.drained();
    // Not connected until the confirmation.
    try testing.expect(!c.send(id, &.{"early"}));
    try testing.expectEqual(Event{ .connected = 5 }, try c.receive(f.packet(.{ .stream_id = id, .payload = .{ .@"continue" = 2 } })));
    try testing.expect(c.send(id, &.{ "he", "llo" }));
    try testing.expect(c.send(id, &.{"!"}));
    try testing.expect(!c.send(id, &.{"no window"}));
    sent = try Fake.sent(&c, &packets);
    try testing.expectEqual(2, sent.len);
    try testing.expectEqualStrings("hello", sent[0].payload.data);
    try testing.expectEqual(id, sent[1].stream_id);
    c.drained();
    // A CONTINUE replaces the allowance.
    try testing.expectEqual(Event{ .window = 5 }, try c.receive(f.packet(.{ .stream_id = id, .payload = .{ .@"continue" = 1 } })));
    try testing.expect(c.send(id, &.{"a"}));
    try testing.expect(!c.canSend(id));

    const ev = try c.receive(f.packet(.{ .stream_id = id, .payload = .{ .data = "reply" } }));
    try testing.expectEqual(5, ev.data.user);
    try testing.expectEqualStrings("reply", ev.data.bytes);
    // Packets for streams the client doesn't have are ignored.
    try testing.expectEqual(Event.none, try c.receive(f.packet(.{ .stream_id = 99, .payload = .{ .data = "?" } })));
    try testing.expectEqual(Event{ .closed = .{ .user = 5, .reason = .voluntary } }, try c.receive(f.packet(.{ .stream_id = id, .payload = .{ .close = .voluntary } })));
    try testing.expectEqual(null, c.find(id));
    try testing.expectEqual(0, c.live);

    // The client's own close frees the slot and tells the server.
    c.drained();
    const id2 = c.connect(.tcp, "1.2.3.4", 22, 6).?;
    try testing.expectEqual(2, id2);
    try testing.expect(c.close(id2, .voluntary));
    try testing.expectEqual(null, c.find(id2));
    sent = try Fake.sent(&c, &packets);
    try testing.expectEqual(frame.CloseReason.voluntary, sent[1].payload.close);
}

test "stream ids skip slots in use, and the outbox fills up" {
    var out: [64]u8 = undefined;
    var c: Client = .init(&out);
    var f: Fake = .{};
    c.open();
    _ = try c.receive(f.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = 4 } }));
    const a = c.connect(.udp, "1.1.1.1", 53, 1).?;
    c.next_id = a + max_streams; // wraps around to a's slot
    c.drained();
    const b = c.connect(.udp, "1.1.1.1", 53, 2).?;
    try testing.expectEqual(a + max_streams + 1, b);
    try testing.expect(c.send(b, &.{"0123456789"}));
    try testing.expect(c.send(b, &.{"0123456789"}));
    // 64 bytes: the CONNECT (19), two DATA (19 each) and nothing more.
    try testing.expect(!c.send(b, &.{"0123456789"}));
    try testing.expectEqual(null, c.connect(.udp, "1.1.1.1", 53, 3));
    try testing.expect(!c.close(b, .voluntary));
    c.drained();
    try testing.expect(c.close(b, .voluntary));
    // A reset forgets the streams, but ids keep counting up.
    c.reset();
    try testing.expectEqual(null, c.find(a));
    try testing.expect(c.next_id > b);
}

test "streams into the guest: their own ids and table, no server opens one, extensions or not" {
    var out: [1 << 16]u8 = undefined;
    var c: Client = .init(&out);
    c.open();
    // A v1 server: no extension at all.
    var b: [64]u8 = undefined;
    _ = try c.receive(try (frame.Packet{ .stream_id = 0, .payload = .{ .@"continue" = 8 } }).encode(&b));
    const id = inbound_bit | 5;
    // A CONNECT from the server is nothing, and packets for a stream that isn't open are too.
    const asked: frame.Packet = .{ .stream_id = id, .payload = .{ .connect = .{ .stream_type = .tcp, .port = 22, .hostname = "" } } };
    try testing.expectEqual(.none, std.meta.activeTag(try c.receive(try asked.encode(&b))));
    try testing.expectEqual(.none, std.meta.activeTag(try c.receive(try (frame.Packet{ .stream_id = id, .payload = .{ .data = "x" } }).encode(&b))));
    try testing.expectEqual(null, c.find(id));
    try testing.expect(c.accept(id, 1, 7));
    try testing.expect(c.accepted(id));
    try testing.expect(c.send(id, &.{"a"}));
    try testing.expect(!c.send(id, &.{"b"})); // the window's one packet is gone
    _ = try c.receive(try (frame.Packet{ .stream_id = id, .payload = .{ .@"continue" = 2 } }).encode(&b));
    try testing.expect(c.send(id, &.{"b"}));
    try testing.expect(c.grant(id, 100));
    try testing.expect(c.shutdown(id));
    try testing.expectEqual(7, (try c.receive(try (frame.Packet{ .stream_id = id, .payload = .shutdown }).encode(&b))).shutdown);
    try testing.expectEqual(0, c.live);
    try testing.expect(c.close(id, .voluntary));
    try testing.expectEqual(null, c.find(id));
    // As many as there is room for; the client's own streams don't count.
    for (0..max_inbound) |i| try testing.expect(c.accept(inbound_bit | @as(u32, @intCast(i)), 1, 0));
    try testing.expect(!c.accept(id + max_inbound, 1, 0));
    const own = c.connect(.tcp, "h", 1, 0).?;
    try testing.expect(!Client.isInbound(own));
    try testing.expectEqual(1, c.live);
    // The client's ids never get there.
    c.next_id = inbound_bit - 1;
    const last = c.connect(.tcp, "h", 1, 0).?;
    try testing.expect(!Client.isInbound(last));
    try testing.expect(!Client.isInbound(c.connect(.tcp, "h", 1, 0).?));
}
