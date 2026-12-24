//! TCP termination (RFC 9293): the gateway's end of each of the guest's connections. The bytes
//! the guest sends collect in the connection's `up` ring until they go out on its Wisp stream;
//! the bytes of the stream wait in its `down` ring until the guest has acknowledged them.
//!
//! A connection the guest opens starts with its SYN, in `connecting` while the stream opens;
//! once the server confirmed it (`connected`), the SYN-ACK goes out (`syn_received`), and the
//! guest's ACK of it makes the connection `established`. One into the guest (`connect`) starts with
//! our SYN (`syn_sent`), which the guest's SYN-ACK makes `established` and its RST refuses.
//!
//! What goes to the guest is pulled (`output`): one segment per call, whenever the guest's
//! virtio-net has a receive buffer for it. Data is sent up to the guest's window, in segments of
//! at most its MSS, and kept until acknowledged. Losses are repaired go-back-N: after a
//! retransmission timeout (doubling up to `max_rto_ms`) or three duplicate ACKs, sending starts
//! over at the first unacknowledged byte. A zero window is probed. There is no congestion
//! control: the link to the guest is a memory copy, paced by its receive buffers and window.
//!
//! From the guest, segments are taken in order only (out-of-order ones are dropped and answered
//! with a duplicate ACK; the guest retransmits), up to the room in `up`, which is the advertised
//! window. ACKs are delayed only until the next `output`, so a batch of segments gets one.
//!
//! Closing: the remote's clean close (`remoteClosed`) becomes a FIN after the last byte. Wisp
//! itself has no half-close, so without wasm-vm's half-close extension the guest's FIN can't be
//! passed on as such: the connection lingers so a reply to a half-closed request can still come
//! back (`wantsStreamClose`), and then the stream is closed and a FIN follows. With it, the FIN
//! goes on as a SHUTDOWN once everything before it went out (`wantsShutdown`), and the stream
//! stays open until the remote closes, or has been silent for `half_closed_idle_ms`
//! (`halfClosedIdle`). The other way round, the remote's FIN (Wisp's CLOSE, or with the downlink
//! half-close extension a SHUTDOWN, after which the guest may go on sending) becomes a FIN after
//! the remote's last byte, and the guest has `fin_wait_ms` without a byte either way to close its
//! side. Errors on either side become an RST.

const std = @import("std");
const Ring = @import("ring.zig").Ring;

pub const fin: u8 = 0x01;
pub const syn: u8 = 0x02;
pub const rst: u8 = 0x04;
pub const psh: u8 = 0x08;
pub const ack: u8 = 0x10;

pub const header_len = 20;
/// The header with a SYN's or SYN-ACK's options (MSS, NOP, window scale).
pub const syn_header_len = 28;
/// The largest payload sent to the guest (an MTU of 1500).
pub const max_mss = 1460;
/// The window scale advertised to a guest that offers scaling (and offered with our SYN).
pub const our_shift = 2;

pub const base_rto_ms = 1000;
pub const max_rto_ms = 16_000;
pub const max_retries = 12;
/// How long the SYN may wait for the stream to connect (the server gives up after 10 s).
/// And how long the guest may take to answer ours.
pub const connect_timeout_ms = 30_000;
/// After the guest's FIN: how long the remote may stay silent before the stream is closed, if it
/// had sent nothing yet (a half-closed request waiting for its reply) or had (a finished
/// exchange).
pub const linger_ms = 30_000;
pub const linger_after_data_ms = 1000;
/// With the half-close extension: how long a half-closed connection may stay without data from
/// the remote before the stream is closed after all (a remote that never closes would hold its
/// slot forever; conntrack gives such connections 2 minutes).
pub const half_closed_idle_ms = 600_000;
/// How long the guest may stay without a byte either way before it closes its side, after the
/// remote's FIN was acknowledged.
pub const fin_wait_ms = 120_000;

pub const Segment = struct {
    seq: u32,
    ack: u32,
    flags: u8,
    wnd: u16,
    /// SYN options.
    mss: ?u16 = null,
    wscale: ?u8 = null,
    data: []const u8 = "",
};

pub const Parsed = struct {
    src_port: u16,
    dst_port: u16,
    seg: Segment,
};

/// Parses a TCP segment (the checksum isn't checked, as for UDP).
pub fn parse(bytes: []const u8) ?Parsed {
    if (bytes.len < header_len) return null;
    const off = @as(usize, bytes[12] >> 4) * 4;
    if (off < header_len or off > bytes.len) return null;
    var seg: Segment = .{
        .seq = std.mem.readInt(u32, bytes[4..8], .big),
        .ack = std.mem.readInt(u32, bytes[8..12], .big),
        .flags = bytes[13],
        .wnd = std.mem.readInt(u16, bytes[14..16], .big),
        .data = bytes[off..],
    };
    var opts = bytes[header_len..off];
    while (opts.len > 0) {
        switch (opts[0]) {
            0 => break,
            1 => opts = opts[1..],
            else => {
                if (opts.len < 2 or opts[1] < 2 or opts[1] > opts.len) break;
                const v = opts[2..opts[1]];
                if (opts[0] == 2 and v.len == 2) seg.mss = std.mem.readInt(u16, v[0..2], .big);
                if (opts[0] == 3 and v.len == 1) seg.wscale = v[0];
                opts = opts[opts[1]..];
            },
        }
    }
    return .{
        .src_port = std.mem.readInt(u16, bytes[0..2], .big),
        .dst_port = std.mem.readInt(u16, bytes[2..4], .big),
        .seg = seg,
    };
}

/// A segment for the guest: its header fields, and how many payload bytes `output` wrote.
pub const Out = struct {
    seq: u32,
    ack: u32,
    flags: u8,
    wnd: u16,
    len: usize = 0,
    /// A SYN's options: our MSS and our window scale (a SYN-ACK's: if the guest offered scaling).
    syn_options: ?struct { mss: u16, wscale: ?u8 } = null,

    pub fn headerLen(o: Out) usize {
        return if (o.syn_options != null) syn_header_len else header_len;
    }
};

/// Writes the header of `o` at the front of `buf` (the payload follows it there).
pub fn write(buf: []u8, src_port: u16, dst_port: u16, o: Out) void {
    const n = o.headerLen();
    std.mem.writeInt(u16, buf[0..2], src_port, .big);
    std.mem.writeInt(u16, buf[2..4], dst_port, .big);
    std.mem.writeInt(u32, buf[4..8], o.seq, .big);
    std.mem.writeInt(u32, buf[8..12], o.ack, .big);
    buf[12] = @intCast(n / 4 << 4);
    buf[13] = o.flags;
    std.mem.writeInt(u16, buf[14..16], o.wnd, .big);
    @memset(buf[16..20], 0);
    if (o.syn_options) |opts| {
        buf[20] = 2;
        buf[21] = 4;
        std.mem.writeInt(u16, buf[22..24], opts.mss, .big);
        buf[24] = 1;
        buf[25] = 3;
        buf[26] = 3;
        buf[27] = opts.wscale orelse 0;
        // Without scaling: a NOP option instead.
        if (opts.wscale == null) @memset(buf[24..28], 1);
    }
}

fn lt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

fn le(a: u32, b: u32) bool {
    return a == b or lt(a, b);
}

pub const State = enum(u8) {
    free,
    /// The guest's SYN arrived; the stream is connecting.
    connecting,
    /// Our SYN is out, the guest hasn't answered it yet.
    syn_sent,
    /// The SYN-ACK is out, the guest hasn't acknowledged it yet.
    syn_received,
    established,
    /// Over: nothing more to send (a pending RST goes out first).
    closed,
};

pub const Input = enum {
    ok,
    /// The guest reset the connection, or refused ours: close the stream.
    reset,
};

/// No timer.
const never = std.math.maxInt(i64);

pub const Conn = struct {
    state: State = .free,
    // The guest's side.
    rcv_nxt: u32 = 0,
    up: Ring,
    /// The window last advertised, in bytes.
    adv_wnd: u32 = 0,
    guest_fin: bool = false,
    // Our side.
    iss: u32 = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    /// The highest sequence number sent so far (plus one).
    snd_max: u32 = 0,
    down: Ring,
    /// The guest's window, scaled, and the segment it came with.
    snd_wnd: u32 = 0,
    wl1: u32 = 0,
    wl2: u32 = 0,
    mss: u16 = 536,
    /// The MSS our SYN or SYN-ACK offers.
    max_seg: u16 = max_mss,
    snd_shift: u5 = 0,
    rcv_shift: u5 = 0,
    offered_scale: bool = false,
    /// The remote is done: a FIN follows the last byte in `down`.
    remote_fin: bool = false,
    fin_acked: bool = false,
    need_ack: bool = false,
    syn_due: bool = false,
    rst_due: bool = false,
    /// What the guest acknowledged that isn't our SYN: it takes the port pair for an older
    /// connection, which an RST from there ends.
    stale_ack: ?u32 = null,
    probe_due: bool = false,
    dupacks: u8 = 0,
    retries: u8 = 0,
    rto: u32 = base_rto_ms,
    /// When the retransmission (or zero-window probe) timer fires.
    timer_at: i64 = never,
    /// When the state began to wait for something (connect, the guest's FIN).
    since: i64 = 0,
    /// The last data from the remote and from the guest, and the guest's FIN.
    last_down: i64 = 0,
    last_up: i64 = 0,
    fin_at: i64 = 0,
    /// Remote bytes before the guest's FIN.
    down_before_fin: bool = false,
    down_total: u64 = 0,
    up_total: u64 = 0,

    pub fn init(up: []u8, down: []u8) Conn {
        return .{ .up = .{ .buf = up }, .down = .{ .buf = down } };
    }

    /// Starts the connection from the guest's SYN, with our initial sequence number `iss`.
    /// `max_seg`: the largest payload that fits the MTU (`max_mss` over IPv4, less over IPv6).
    pub fn open(c: *Conn, now: i64, s: Segment, iss: u32, max_seg: u16) void {
        const up = c.up.buf;
        const down = c.down.buf;
        c.* = init(up, down);
        c.state = .connecting;
        c.since = now;
        c.rcv_nxt = s.seq +% 1;
        c.iss = iss;
        c.snd_una = iss;
        c.snd_nxt = iss;
        c.snd_max = iss;
        c.mss = @min(s.mss orelse 536, max_seg);
        c.max_seg = max_seg;
        if (s.wscale) |w| {
            c.offered_scale = true;
            c.snd_shift = @intCast(@min(w, 14));
            c.rcv_shift = our_shift;
        }
        // A SYN's window is never scaled.
        c.snd_wnd = s.wnd;
        c.wl1 = s.seq;
        c.wl2 = iss;
    }

    /// Starts a connection into the guest: our SYN goes out next. `iss` and `max_seg` as for `open`.
    pub fn connect(c: *Conn, now: i64, iss: u32, max_seg: u16) void {
        const up = c.up.buf;
        const down = c.down.buf;
        c.* = init(up, down);
        c.state = .syn_sent;
        c.syn_due = true;
        c.since = now;
        c.iss = iss;
        c.snd_una = iss;
        c.snd_nxt = iss;
        c.snd_max = iss;
        c.max_seg = max_seg;
    }

    /// The stream is connected: answer the SYN.
    pub fn connected(c: *Conn, now: i64) void {
        if (c.state != .connecting) return;
        c.state = .syn_received;
        c.syn_due = true;
        c.since = now;
    }

    /// Resets the connection: an RST goes out next, then it is over.
    pub fn abort(c: *Conn) void {
        if (c.state == .free or c.state == .closed) return;
        c.state = .closed;
        c.rst_due = true;
    }

    /// The sequence number of the first byte in `down`.
    fn base(c: *const Conn) u32 {
        return switch (c.state) {
            .connecting, .syn_sent, .syn_received => c.iss +% 1,
            else => c.snd_una,
        };
    }

    /// Takes bytes from the remote if they all fit into `down`.
    pub fn remoteData(c: *Conn, now: i64, bytes: []const u8) bool {
        if (c.remote_fin) return true; // nothing may follow the FIN
        if (bytes.len > c.down.free()) return false;
        c.down.write(bytes);
        c.down_total += bytes.len;
        c.last_down = now;
        return true;
    }

    /// The remote closed: cleanly (a FIN after the data), or not (an RST).
    pub fn remoteClosed(c: *Conn, clean: bool) void {
        if (!clean or c.state == .connecting) return c.abort();
        c.remote_fin = true;
    }

    fn window(c: *Conn) u16 {
        const free: u32 = @intCast(c.up.free());
        const w: u16 = @intCast(@min(free >> c.rcv_shift, 0xffff));
        c.adv_wnd = @as(u32, w) << c.rcv_shift;
        return w;
    }

    /// `n` bytes of `up` went out on the stream: the window grew, maybe enough to tell the guest.
    pub fn drained(c: *Conn, n: usize) void {
        c.up.discard(n);
        c.up_total += n;
        const free: u32 = @intCast(c.up.free());
        const threshold: u32 = @min(@as(u32, @intCast(c.up.buf.len / 2)), 4 * max_mss);
        if (free >= c.adv_wnd + threshold) c.need_ack = true;
    }

    /// Handles a segment from the guest.
    pub fn input(c: *Conn, now: i64, s: Segment) Input {
        switch (c.state) {
            .free, .closed => return .ok,
            .connecting => {
                // The guest giving up; its SYN retransmissions wait for the stream.
                if (s.flags & rst != 0) {
                    c.state = .closed;
                    return .reset;
                }
                return .ok;
            },
            .syn_sent => return c.answered(s),
            .syn_received, .established => {},
        }
        if (s.flags & rst != 0) {
            // Only an RST in the window counts (RFC 5961, without the challenge ACK).
            if (s.seq == c.rcv_nxt or (lt(c.rcv_nxt, s.seq) and lt(s.seq, c.rcv_nxt +% @max(c.adv_wnd, 1)))) {
                c.state = .closed;
                return .reset;
            }
            return .ok;
        }
        if (s.flags & syn != 0) {
            // A retransmitted SYN gets the SYN-ACK again; any other SYN an ACK.
            if (c.state == .syn_received and s.seq +% 1 == c.rcv_nxt) c.syn_due = true else c.need_ack = true;
            return .ok;
        }
        if (s.flags & ack == 0) return .ok;
        if (c.state == .syn_received) {
            if (s.ack != c.iss +% 1) return .ok;
            c.state = .established;
            c.snd_una = s.ack;
            if (lt(c.snd_nxt, c.snd_una)) c.snd_nxt = c.snd_una;
            c.retries = 0;
            c.rto = base_rto_ms;
            c.timer_at = never;
            c.updateWindow(s);
        } else {
            c.acknowledge(now, s);
        }
        c.receive(now, s);
        return .ok;
    }

    /// The guest's answer to our SYN (RFC 9293 3.10.7.3; its own SYN on the same ports is no
    /// answer: ignored).
    fn answered(c: *Conn, s: Segment) Input {
        if (s.flags & ack == 0) return .ok;
        if (s.ack != c.iss +% 1 or c.snd_max == c.iss) {
            if (s.flags & rst == 0) c.stale_ack = s.ack;
            return .ok;
        }
        if (s.flags & rst != 0) {
            c.state = .closed;
            return .reset;
        }
        if (s.flags & syn == 0) return .ok;
        c.state = .established;
        c.rcv_nxt = s.seq +% 1;
        c.snd_una = s.ack;
        c.snd_nxt = s.ack;
        c.mss = @min(s.mss orelse 536, c.max_seg);
        if (s.wscale) |w| {
            c.snd_shift = @intCast(@min(w, 14));
            c.rcv_shift = our_shift;
        }
        c.snd_wnd = s.wnd;
        c.wl1 = s.seq;
        c.wl2 = s.ack;
        c.syn_due = false;
        c.need_ack = true;
        c.retries = 0;
        c.rto = base_rto_ms;
        c.timer_at = never;
        return .ok;
    }

    fn updateWindow(c: *Conn, s: Segment) void {
        if (lt(c.wl1, s.seq) or (c.wl1 == s.seq and le(c.wl2, s.ack))) {
            c.snd_wnd = @as(u32, s.wnd) << c.snd_shift;
            c.wl1 = s.seq;
            c.wl2 = s.ack;
        }
    }

    fn acknowledge(c: *Conn, now: i64, s: Segment) void {
        if (lt(c.snd_max, s.ack)) {
            // It acknowledges what was never sent.
            c.need_ack = true;
            return;
        }
        const old_wnd = c.snd_wnd;
        c.updateWindow(s);
        if (lt(c.snd_una, s.ack)) {
            const acked = s.ack -% c.snd_una;
            const data = @min(acked, c.down.len);
            c.down.discard(data);
            if (acked > data and c.remote_fin) {
                c.fin_acked = true;
                c.last_down = now; // (the guest's time to close starts here, however long ago the last byte was)
            }
            c.snd_una = s.ack;
            if (lt(c.snd_nxt, c.snd_una)) c.snd_nxt = c.snd_una;
            c.dupacks = 0;
            c.retries = 0;
            c.rto = base_rto_ms;
            c.timer_at = if (c.snd_una != c.snd_max) now + c.rto else never;
        } else if (s.ack == c.snd_una and s.data.len == 0 and s.flags & fin == 0 and c.snd_wnd == old_wnd and c.snd_una != c.snd_max) {
            c.dupacks += 1;
            // Fast retransmit, once per loss.
            if (c.dupacks == 3) c.snd_nxt = c.snd_una;
        }
        if (old_wnd == 0 and c.snd_wnd > 0) {
            // The window opened: no more probes.
            c.probe_due = false;
            if (c.snd_una == c.snd_max) {
                c.timer_at = never;
                c.rto = base_rto_ms;
            }
        }
    }

    fn receive(c: *Conn, now: i64, s: Segment) void {
        var seq = s.seq;
        var data = s.data;
        if (lt(seq, c.rcv_nxt)) {
            const old = c.rcv_nxt -% seq;
            if (old > data.len) {
                // Entirely old (a keepalive, a window probe, a retransmitted FIN).
                if (data.len > 0 or s.flags & fin != 0) c.need_ack = true;
                return;
            }
            data = data[old..];
            seq = c.rcv_nxt;
        }
        if (data.len > 0) {
            c.need_ack = true;
            if (c.guest_fin or seq != c.rcv_nxt) return; // after its FIN, or out of order
            const n = @min(data.len, c.up.free());
            c.up.write(data[0..n]);
            c.rcv_nxt +%= @intCast(n);
            if (n > 0) c.last_up = now;
            if (n < data.len) return; // past the window: the rest (and a FIN) comes again
        }
        if (s.flags & fin == 0) return;
        c.need_ack = true;
        if (!c.guest_fin and seq +% @as(u32, @intCast(data.len)) == c.rcv_nxt) {
            c.rcv_nxt +%= 1;
            c.guest_fin = true;
            c.fin_at = now;
            c.down_before_fin = c.down_total > 0;
        }
    }

    /// Fires the timers due at `now`: retransmissions (or an abort after too many of them),
    /// zero-window probes, and the timeouts of connecting and of waiting for the guest's FIN.
    pub fn tick(c: *Conn, now: i64) void {
        switch (c.state) {
            .free, .closed => return,
            .connecting => if (now - c.since > connect_timeout_ms) return c.abort(),
            .syn_sent => if (now - c.since > connect_timeout_ms) return c.abort(),
            .syn_received, .established => {},
        }
        if (c.remote_fin and c.fin_acked and !c.guest_fin and now - @max(c.last_down, c.last_up) > fin_wait_ms) return c.abort();
        if (now < c.timer_at) return;
        c.rto = @min(c.rto * 2, max_rto_ms);
        if (c.state == .established and c.snd_wnd == 0 and c.down.len > 0) {
            // The guest's window is closed: probe it. What was in flight lay beyond it, so it
            // starts over once the window opens, and none of this counts as a loss.
            c.snd_nxt = c.snd_una;
            c.probe_due = true;
            c.timer_at = now + c.rto;
            return;
        }
        if (c.snd_una == c.snd_max) {
            c.timer_at = never;
            return;
        }
        c.retries += 1;
        if (c.retries > max_retries) return c.abort();
        c.timer_at = now + c.rto;
        if (c.state == .established) c.snd_nxt = c.snd_una else c.syn_due = true;
    }

    /// Bytes in `down` not sent yet.
    fn unsent(c: *const Conn) usize {
        const done = c.snd_nxt -% c.base();
        return c.down.len -| done;
    }

    /// The next segment for the guest, with its payload written into `payload`; null if there is
    /// nothing to send.
    pub fn output(c: *Conn, now: i64, payload: []u8) ?Out {
        return c.outputUpTo(now, payload, c.mss);
    }

    /// `output` for a guest that takes segmentation-offload segments: the payload may be larger
    /// than the MSS (as much as `payload` holds); the guest's stack takes it as segments of `mss`.
    pub fn outputLarge(c: *Conn, now: i64, payload: []u8) ?Out {
        return c.outputUpTo(now, payload, std.math.maxInt(u32));
    }

    fn outputUpTo(c: *Conn, now: i64, payload: []u8, max_seg: u32) ?Out {
        if (c.rst_due) {
            c.rst_due = false;
            return .{ .seq = c.snd_nxt, .ack = c.rcv_nxt, .flags = rst | ack, .wnd = 0 };
        }
        switch (c.state) {
            .free, .closed, .connecting => return null,
            .syn_sent => {
                if (c.stale_ack) |seq| {
                    // (Then our SYN again, without waiting for its timeout.)
                    c.stale_ack = null;
                    c.syn_due = true;
                    return .{ .seq = seq, .ack = 0, .flags = rst, .wnd = 0 };
                }
                if (!c.syn_due) return null;
                c.syn_due = false;
                c.snd_nxt = c.iss +% 1;
                c.snd_max = c.snd_nxt;
                if (c.timer_at == never) c.timer_at = now + c.rto;
                c.adv_wnd = @min(@as(u32, @intCast(c.up.free())), 0xffff);
                return .{
                    .seq = c.iss,
                    .ack = 0,
                    .flags = syn,
                    .wnd = @intCast(c.adv_wnd),
                    .syn_options = .{ .mss = c.max_seg, .wscale = our_shift },
                };
            },
            .syn_received => {
                if (!c.syn_due) return null;
                c.syn_due = false;
                c.snd_nxt = c.iss +% 1;
                c.snd_max = c.snd_nxt;
                if (c.timer_at == never) c.timer_at = now + c.rto;
                c.need_ack = false;
                const free: u32 = @intCast(c.up.free());
                c.adv_wnd = @min(free, 0xffff);
                return .{
                    .seq = c.iss,
                    .ack = c.rcv_nxt,
                    .flags = syn | ack,
                    .wnd = @intCast(c.adv_wnd),
                    .syn_options = .{ .mss = c.max_seg, .wscale = if (c.offered_scale) our_shift else null },
                };
            },
            .established => {},
        }
        if (c.probe_due) {
            c.probe_due = false;
            c.need_ack = false;
            return .{ .seq = c.snd_una -% 1, .ack = c.rcv_nxt, .flags = ack, .wnd = c.window() };
        }
        const data_end = c.snd_una +% @as(u32, @intCast(c.down.len));
        const wnd_end = c.snd_una +% c.snd_wnd;
        if (lt(c.snd_nxt, data_end) and lt(c.snd_nxt, wnd_end)) {
            const n: u32 = @min(data_end -% c.snd_nxt, wnd_end -% c.snd_nxt, max_seg, @as(u32, @intCast(payload.len)));
            c.down.copy(c.snd_nxt -% c.snd_una, payload[0..n]);
            var flags = ack;
            const seq = c.snd_nxt;
            c.snd_nxt +%= n;
            if (c.snd_nxt == data_end) {
                flags |= psh;
                if (c.remote_fin and !c.fin_acked) {
                    flags |= fin;
                    c.snd_nxt +%= 1;
                }
            }
            c.sent(now);
            return .{ .seq = seq, .ack = c.rcv_nxt, .flags = flags, .wnd = c.window(), .len = n };
        }
        if (c.remote_fin and !c.fin_acked and c.snd_nxt == data_end) {
            c.snd_nxt +%= 1;
            c.sent(now);
            return .{ .seq = data_end, .ack = c.rcv_nxt, .flags = fin | ack, .wnd = c.window() };
        }
        if (c.need_ack) {
            c.need_ack = false;
            return .{ .seq = c.snd_nxt, .ack = c.rcv_nxt, .flags = ack, .wnd = c.window() };
        }
        if (c.snd_wnd == 0 and c.unsent() > 0 and c.timer_at == never) c.timer_at = now + c.rto;
        return null;
    }

    fn sent(c: *Conn, now: i64) void {
        if (lt(c.snd_max, c.snd_nxt)) c.snd_max = c.snd_nxt;
        c.need_ack = false;
        if (c.timer_at == never or c.probe_due) c.timer_at = now + c.rto;
    }

    /// Whether the stream should be closed now: the guest sent its FIN, everything before it
    /// went out, and the remote stayed quiet long enough (or the guest has seen its FIN).
    pub fn wantsStreamClose(c: *const Conn, now: i64) bool {
        if (!c.guest_fin or c.up.len > 0 or c.remote_fin) return false;
        const quiet: i64 = if (c.down_before_fin) linger_after_data_ms else linger_ms;
        return now - @max(c.fin_at, c.last_down) >= quiet;
    }

    /// Whether the guest's FIN can go to the remote (the half-close extension): it came, and
    /// everything before it went out.
    pub fn wantsShutdown(c: *const Conn) bool {
        return c.state == .established and c.guest_fin and c.up.len == 0 and !c.remote_fin;
    }

    /// Whether a half-closed connection's remote has been silent for too long.
    pub fn halfClosedIdle(c: *const Conn, now: i64) bool {
        if (!c.guest_fin or c.remote_fin) return false;
        return now - @max(c.fin_at, c.last_down) >= half_closed_idle_ms;
    }

    /// Whether the connection is over and its slot can go: closed (after the RST), or both FINs
    /// acknowledged (after the last ACK).
    pub fn finished(c: *const Conn) bool {
        return switch (c.state) {
            .free => false,
            .closed => !c.rst_due,
            .connecting, .syn_sent, .syn_received => false,
            .established => c.guest_fin and c.fin_acked and !c.need_ack,
        };
    }
};

const testing = std.testing;

/// A fake guest TCP for the tests: sends a byte stream to the connection and receives one, with
/// segments it gets lost or reordered on purpose.
const Peer = struct {
    seq: u32,
    /// The next byte expected from the gateway.
    rcv_nxt: u32 = 0,
    received: std.ArrayList(u8) = .empty,
    wnd: u16 = 0xffff,
    got_fin: bool = false,

    fn deliver(p: *Peer, gpa: std.mem.Allocator, o: Out, data: []const u8) !void {
        if (o.flags & syn != 0) {
            p.rcv_nxt = o.seq +% 1;
            return;
        }
        if (o.seq != p.rcv_nxt) return; // out of order: dropped
        try p.received.appendSlice(gpa, data);
        p.rcv_nxt +%= @intCast(data.len);
        if (o.flags & fin != 0) {
            p.rcv_nxt +%= 1;
            p.got_fin = true;
        }
    }

    fn ackSeg(p: *const Peer) Segment {
        return .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack, .wnd = p.wnd };
    }
};

const TestConn = struct {
    up: [4096]u8 = undefined,
    down: [16384]u8 = undefined,
    c: Conn = undefined,

    /// Handshake with a guest offering window scale 7 and MSS 1000.
    fn establish(t: *TestConn, p: *Peer) !void {
        t.c = .init(&t.up, &t.down);
        t.c.open(0, .{ .seq = p.seq, .ack = 0, .flags = syn, .wnd = 0xffff, .mss = 1000, .wscale = 7 }, 5000, max_mss);
        p.seq +%= 1;
        var buf: [2048]u8 = undefined;
        try testing.expectEqual(null, t.c.output(0, &buf));
        t.c.connected(0);
        const sa = t.c.output(0, &buf).?;
        try testing.expectEqual(syn | ack, sa.flags);
        try testing.expectEqual(5000, sa.seq);
        try testing.expectEqual(p.seq, sa.ack);
        try testing.expectEqual(1460, sa.syn_options.?.mss);
        try testing.expectEqual(our_shift, sa.syn_options.?.wscale.?);
        p.rcv_nxt = 5001;
        try testing.expectEqual(.ok, t.c.input(0, p.ackSeg()));
        try testing.expectEqual(.established, t.c.state);
        try testing.expectEqual(1000, t.c.mss);
    }
};

test "handshake, data both ways, FINs" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 100 };
    defer p.received.deinit(testing.allocator);
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;

    // The guest sends 10 bytes: in `up`, acknowledged at the next output.
    try testing.expectEqual(.ok, c.input(1, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack | psh, .wnd = 100, .data = "GET / HTTP" }));
    p.seq += 10;
    try testing.expectEqual(10, c.up.len);
    const a = c.output(1, &buf).?;
    try testing.expectEqual(ack, a.flags);
    try testing.expectEqual(p.seq, a.ack);
    try testing.expectEqual(0, a.len);
    // The window: (4096 - 10) >> 2.
    try testing.expectEqual(1021, a.wnd);
    try testing.expectEqual(null, c.output(1, &buf));
    // The guest's window is scaled by 7.
    try testing.expectEqual(100 << 7, c.snd_wnd);

    // The remote answers with 2500 bytes: three segments of at most the MSS, PSH on the last.
    var reply: [2500]u8 = undefined;
    for (&reply, 0..) |*b, i| b.* = @truncate(i);
    try testing.expect(c.remoteData(2, &reply));
    var sizes: [3]usize = undefined;
    for (&sizes) |*s| {
        const o = c.output(2, &buf).?;
        try p.deliver(testing.allocator, o, buf[0..o.len]);
        s.* = o.len;
    }
    try testing.expectEqual([3]usize{ 1000, 1000, 500 }, sizes);
    try testing.expectEqual(null, c.output(2, &buf));
    try testing.expectEqualSlices(u8, &reply, p.received.items);
    try testing.expectEqual(.ok, c.input(3, p.ackSeg()));
    try testing.expectEqual(0, c.down.len);
    try testing.expectEqual(never, c.timer_at);

    // The remote closes: a FIN. The guest acknowledges it and closes too.
    c.remoteClosed(true);
    const f = c.output(4, &buf).?;
    try testing.expectEqual(fin | ack, f.flags);
    try p.deliver(testing.allocator, f, "");
    try testing.expect(p.got_fin);
    try testing.expectEqual(.ok, c.input(5, p.ackSeg()));
    try testing.expect(c.fin_acked);
    try testing.expect(!c.finished());
    try testing.expectEqual(.ok, c.input(6, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = fin | ack, .wnd = 100 }));
    try testing.expect(c.guest_fin);
    try testing.expect(!c.finished()); // the last ACK first
    const last = c.output(6, &buf).?;
    try testing.expectEqual(p.seq + 1, last.ack);
    try testing.expect(c.finished());
}

test "the guest's time to close after the remote's FIN, on a connection that was quiet before" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 100 };
    defer p.received.deinit(testing.allocator);
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // Not a byte either way until the remote closes.
    const closed = 10 * fin_wait_ms;
    c.remoteClosed(true);
    const f = c.output(closed, &buf).?;
    try p.deliver(testing.allocator, f, "");
    try testing.expectEqual(.ok, c.input(closed, p.ackSeg()));
    c.tick(closed + fin_wait_ms);
    try testing.expectEqual(.established, c.state);
    // What the guest sends then gives it more.
    try testing.expectEqual(.ok, c.input(closed + fin_wait_ms, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack | psh, .wnd = 100, .data = "late" }));
    c.up.discard(4);
    c.tick(closed + 2 * fin_wait_ms);
    try testing.expectEqual(.established, c.state);
    c.tick(closed + 2 * fin_wait_ms + 1);
    try testing.expectEqual(.closed, c.state);
}

test "the guest's FIN: linger, then the stream closes and a FIN follows" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 7 };
    defer p.received.deinit(testing.allocator);
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // A request and a FIN before any reply (a half-close).
    _ = c.input(10, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack | fin, .wnd = 100, .data = "req" });
    try testing.expect(c.guest_fin);
    try testing.expectEqual(p.seq + 4, c.output(10, &buf).?.ack);
    try testing.expect(!c.wantsStreamClose(10)); // "req" still has to go out
    c.drained(3);
    try testing.expect(!c.wantsStreamClose(10 + linger_ms - 1));
    // The reply comes within the linger time, then the remote goes quiet.
    try testing.expect(c.remoteData(5000, "answer"));
    try testing.expect(!c.wantsStreamClose(5000 + linger_ms - 1));
    try testing.expect(c.wantsStreamClose(5000 + linger_ms));
    c.remoteClosed(true);
    const o = c.output(5000 + linger_ms, &buf).?;
    try testing.expectEqual(fin | ack | psh, o.flags);
    try testing.expectEqualStrings("answer", buf[0..o.len]);
    try p.deliver(testing.allocator, o, buf[0..o.len]);
    p.seq += 4;
    _ = c.input(5000 + linger_ms, p.ackSeg());
    try testing.expect(c.finished());

    // After a finished exchange, a FIN closes the stream soon.
    var t2: TestConn = .{};
    var p2: Peer = .{ .seq = 1 };
    try t2.establish(&p2);
    try testing.expect(t2.c.remoteData(0, "hi"));
    _ = t2.c.input(10, .{ .seq = p2.seq, .ack = p2.rcv_nxt, .flags = ack | fin, .wnd = 100 });
    try testing.expect(t2.c.wantsStreamClose(10 + linger_after_data_ms));
}

test "resets: from the guest, from the remote, before the stream connects" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 1 };
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // An RST outside the window is ignored, one at rcv_nxt ends the connection.
    try testing.expectEqual(.ok, c.input(1, .{ .seq = p.seq +% 100_000, .ack = 0, .flags = rst, .wnd = 0 }));
    try testing.expectEqual(.reset, c.input(1, .{ .seq = p.seq, .ack = 0, .flags = rst, .wnd = 0 }));
    try testing.expect(c.finished());
    try testing.expectEqual(null, c.output(1, &buf));

    // The remote fails: an RST to the guest.
    try t.establish(&p);
    c.remoteClosed(false);
    const r = c.output(2, &buf).?;
    try testing.expectEqual(rst | ack, r.flags);
    try testing.expectEqual(5001, r.seq);
    try testing.expect(c.finished());

    // The stream is refused while connecting: an RST that acknowledges the SYN.
    c.open(0, .{ .seq = 900, .ack = 0, .flags = syn, .wnd = 1000 }, 77, max_mss);
    c.remoteClosed(true);
    const refused = c.output(0, &buf).?;
    try testing.expectEqual(rst | ack, refused.flags);
    try testing.expectEqual(901, refused.ack);
    try testing.expectEqual(536, c.mss);
    // No scaling offered: none used.
    c.open(0, .{ .seq = 900, .ack = 0, .flags = syn, .wnd = 1000 }, 77, max_mss);
    c.connected(0);
    try testing.expectEqual(null, c.output(0, &buf).?.syn_options.?.wscale);
    // A connect that takes too long.
    c.open(0, .{ .seq = 900, .ack = 0, .flags = syn, .wnd = 1000 }, 77, max_mss);
    c.tick(connect_timeout_ms + 1);
    try testing.expectEqual(rst | ack, c.output(0, &buf).?.flags);
}

test "a lost SYN-ACK is sent again; so is one for a retransmitted SYN" {
    var t: TestConn = .{};
    t.c = .init(&t.up, &t.down);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    c.open(0, .{ .seq = 10, .ack = 0, .flags = syn, .wnd = 1000, .mss = 1460 }, 300, max_mss);
    // Retransmitted SYNs while connecting are ignored.
    _ = c.input(500, .{ .seq = 10, .ack = 0, .flags = syn, .wnd = 1000 });
    try testing.expectEqual(null, c.output(500, &buf));
    c.connected(600);
    _ = c.output(600, &buf).?;
    try testing.expectEqual(null, c.output(600, &buf));
    c.tick(600 + base_rto_ms);
    try testing.expectEqual(syn | ack, c.output(1600, &buf).?.flags);
    _ = c.input(1700, .{ .seq = 10, .ack = 0, .flags = syn, .wnd = 1000 });
    try testing.expectEqual(syn | ack, c.output(1700, &buf).?.flags);
    // A wrong ACK doesn't establish it; the right one does, with data on it.
    _ = c.input(1800, .{ .seq = 11, .ack = 999, .flags = ack, .wnd = 1000 });
    try testing.expectEqual(.syn_received, c.state);
    _ = c.input(1800, .{ .seq = 11, .ack = 301, .flags = ack, .wnd = 1000, .data = "x" });
    try testing.expectEqual(.established, c.state);
    try testing.expectEqual(1, c.up.len);
}

test "data to the guest with losses, reordering and a zero window" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 1 };
    defer p.received.deinit(testing.allocator);
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    const rand = prng.random();

    var source: [200_000]u8 = undefined;
    rand.bytes(&source);
    var fed: usize = 0;
    var now: i64 = 0;
    var held: ?struct { o: Out, data: [2048]u8 } = null;
    var rounds: usize = 0;
    while (p.received.items.len < source.len) : (rounds += 1) {
        try testing.expect(rounds < 100_000);
        now += 10;
        // The remote's data as it fits.
        while (fed < source.len) {
            const n = @min(source.len - fed, 3000);
            if (!c.remoteData(now, source[fed..][0..n])) break;
            fed += n;
        }
        if (fed == source.len and !c.remote_fin) c.remoteClosed(true);
        // The guest sometimes closes its window for a while.
        p.wnd = if (rounds % 97 < 5) 0 else 0xffff;
        // A burst of segments: 10% lost, some swapped with the next.
        var burst: usize = 0;
        while (burst < 8) : (burst += 1) {
            const o = c.output(now, &buf) orelse break;
            if (rand.uintLessThan(u8, 10) == 0) continue;
            if (held == null and rand.uintLessThan(u8, 8) == 0) {
                held = .{ .o = o, .data = undefined };
                @memcpy(held.?.data[0..o.len], buf[0..o.len]);
                continue;
            }
            try p.deliver(testing.allocator, o, buf[0..o.len]);
            if (held) |h| {
                try p.deliver(testing.allocator, h.o, h.data[0..h.o.len]);
                held = null;
            }
        }
        // Cumulative ACKs, sometimes lost too.
        if (rand.uintLessThan(u8, 10) != 0) _ = c.input(now, p.ackSeg());
        c.tick(now);
        try testing.expect(c.state == .established);
    }
    try testing.expectEqualSlices(u8, &source, p.received.items);
    try testing.expect(p.got_fin);
}

test "data from the guest: in order only, up to the window; window updates" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 1000 };
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // Out of order: dropped, a duplicate ACK.
    _ = c.input(1, .{ .seq = p.seq + 5, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = "world" });
    try testing.expectEqual(0, c.up.len);
    try testing.expectEqual(p.seq, c.output(1, &buf).?.ack);
    _ = c.input(1, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = "hello" });
    _ = c.input(1, .{ .seq = p.seq + 5, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = "world" });
    // A retransmission overlapping what came already: only the new part.
    _ = c.input(1, .{ .seq = p.seq + 8, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = "ld!" });
    try testing.expectEqual(11, c.up.len);
    var got: [11]u8 = undefined;
    c.up.copy(0, &got);
    try testing.expectEqualStrings("helloworld!", &got);
    p.seq += 11;
    _ = c.output(1, &buf);

    // Filling the window: what doesn't fit is dropped, and the window says 0.
    var big: [5000]u8 = @splat('x');
    _ = c.input(2, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = &big });
    try testing.expectEqual(4096, c.up.len);
    try testing.expectEqual(0, c.output(2, &buf).?.wnd);
    // A zero-window probe gets an ACK with the window.
    _ = c.input(3, .{ .seq = p.seq + 4085, .ack = p.rcv_nxt, .flags = ack, .wnd = 100, .data = "y" });
    try testing.expectEqual(0, c.output(3, &buf).?.wnd);
    // Draining a little isn't worth an update; draining half the ring is.
    c.drained(100);
    try testing.expectEqual(null, c.output(4, &buf));
    c.drained(2000);
    const upd = c.output(4, &buf).?;
    try testing.expectEqual(2100 >> our_shift, upd.wnd);
}

test "retransmissions give up; a zero window is probed" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 1 };
    try t.establish(&p);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // The guest closes its window: a probe follows after the timeout, not data.
    _ = c.input(0, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack, .wnd = 0 });
    try testing.expect(c.remoteData(0, "data"));
    try testing.expectEqual(null, c.output(0, &buf));
    c.tick(base_rto_ms);
    const probe = c.output(base_rto_ms, &buf).?;
    try testing.expectEqual(c.snd_una -% 1, probe.seq);
    try testing.expectEqual(0, probe.len);
    // The window opens: the data goes.
    _ = c.input(base_rto_ms + 1, .{ .seq = p.seq, .ack = p.rcv_nxt, .flags = ack, .wnd = 10 });
    try testing.expectEqual(4, c.output(base_rto_ms + 1, &buf).?.len);
    // Nobody acknowledges it: the timeouts double until it gives up.
    var now: i64 = base_rto_ms + 1;
    var resent: usize = 0;
    while (c.state == .established) {
        now += 1000;
        c.tick(now);
        if (c.state != .established) break;
        if (c.output(now, &buf)) |o| {
            if (o.len == 4) resent += 1;
        }
    }
    try testing.expectEqual(max_retries, resent);
    try testing.expect(now > 60_000);
    try testing.expectEqual(rst | ack, c.output(now, &buf).?.flags);
}

test "into the guest: our SYN, its answer, and data that waited for it" {
    var t: TestConn = .{};
    var p: Peer = .{ .seq = 900 };
    defer p.received.deinit(testing.allocator);
    t.c = .init(&t.up, &t.down);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    c.connect(0, 5000, max_mss);
    // What the other side sends already waits.
    try testing.expect(c.remoteData(0, "hello"));
    const s1 = c.output(0, &buf).?;
    try testing.expectEqual(syn, s1.flags);
    try testing.expectEqual(5000, s1.seq);
    try testing.expectEqual(0, s1.ack);
    try testing.expectEqual(4096, s1.wnd);
    try testing.expectEqual(max_mss, s1.syn_options.?.mss);
    try testing.expectEqual(our_shift, s1.syn_options.?.wscale.?);
    try testing.expectEqual(null, c.output(0, &buf));
    // No answer: again after the timeout, which doubles.
    c.tick(base_rto_ms - 1);
    try testing.expectEqual(null, c.output(base_rto_ms - 1, &buf));
    c.tick(base_rto_ms);
    try testing.expectEqual(syn, c.output(base_rto_ms, &buf).?.flags);
    c.tick(3 * base_rto_ms - 1);
    try testing.expectEqual(null, c.output(3 * base_rto_ms - 1, &buf));
    c.tick(3 * base_rto_ms);
    try testing.expectEqual(5000, c.output(3 * base_rto_ms, &buf).?.seq);
    // Segments that are no answer: the guest's own SYN, an ACK without one.
    try testing.expectEqual(.ok, c.input(3100, .{ .seq = 7, .ack = 0, .flags = syn, .wnd = 10 }));
    try testing.expectEqual(.ok, c.input(3100, .{ .seq = 7, .ack = 5001, .flags = ack, .wnd = 10 }));
    try testing.expectEqual(.syn_sent, c.state);
    // The SYN-ACK: its MSS and window scale count, its own window isn't scaled.
    const sa: Segment = .{ .seq = p.seq, .ack = 5001, .flags = syn | ack, .wnd = 8, .mss = 1000, .wscale = 7 };
    try testing.expectEqual(.ok, c.input(3200, sa));
    try testing.expectEqual(.established, c.state);
    try testing.expectEqual(8, c.snd_wnd);
    try testing.expectEqual(1000, c.mss);
    const d = c.output(3200, &buf).?;
    try testing.expectEqualStrings("hello", buf[0..d.len]);
    try testing.expectEqual(5001, d.seq);
    try testing.expectEqual(901, d.ack);
    // The guest didn't get that ACK and repeats the SYN-ACK: an ACK again.
    try testing.expectEqual(.ok, c.input(3300, sa));
    const again = c.output(3300, &buf).?;
    try testing.expectEqual(ack, again.flags);
    try testing.expectEqual(901, again.ack);
    // Data from the guest, and its window with the scale.
    try testing.expectEqual(.ok, c.input(3400, .{ .seq = 901, .ack = 5006, .flags = ack, .wnd = 3, .data = "hi" }));
    try testing.expectEqual(3 << 7, c.snd_wnd);
    try testing.expectEqual(2, c.up.len);
    try testing.expectEqual(0, c.down.len);
}

test "into the guest: refused, no answer, an older connection on the same ports" {
    var t: TestConn = .{};
    t.c = .init(&t.up, &t.down);
    const c = &t.c;
    var buf: [2048]u8 = undefined;
    // An RST that isn't for our SYN doesn't count; the one that is refuses, without a word back.
    c.connect(0, 5000, max_mss);
    try testing.expectEqual(.ok, c.input(0, .{ .seq = 0, .ack = 5001, .flags = rst | ack, .wnd = 0 })); // not sent yet
    _ = c.output(0, &buf).?;
    try testing.expectEqual(.ok, c.input(1, .{ .seq = 0, .ack = 4000, .flags = rst | ack, .wnd = 0 }));
    try testing.expectEqual(.ok, c.input(1, .{ .seq = 0, .ack = 0, .flags = rst, .wnd = 0 }));
    try testing.expectEqual(null, c.output(1, &buf));
    try testing.expectEqual(.reset, c.input(1, .{ .seq = 0, .ack = 5001, .flags = rst | ack, .wnd = 0 }));
    try testing.expect(c.finished());
    try testing.expectEqual(null, c.output(1, &buf));
    // No answer at all.
    c.connect(0, 6000, max_mss);
    var now: i64 = 0;
    var syns: usize = 0;
    while (c.state == .syn_sent) : (now += 500) {
        c.tick(now);
        if (c.output(now, &buf)) |o| {
            if (o.flags == syn) syns += 1;
        }
    }
    try testing.expectEqual(5, syns); // at 0, 1, 3, 7 and 15 s
    try testing.expect(now > connect_timeout_ms and now < connect_timeout_ms + 2000);
    // The guest still has the ports for an older connection: it answers with an ACK of that. An
    // RST from there ends it, and our SYN goes out again.
    c.connect(now, 7000, max_mss);
    _ = c.output(now, &buf).?;
    try testing.expectEqual(.ok, c.input(now, .{ .seq = 50, .ack = 1234, .flags = ack, .wnd = 9 }));
    const r = c.output(now, &buf).?;
    try testing.expectEqual(rst, r.flags);
    try testing.expectEqual(1234, r.seq);
    try testing.expectEqual(7000, c.output(now, &buf).?.seq);
    try testing.expectEqual(.ok, c.input(now, .{ .seq = 90, .ack = 7001, .flags = syn | ack, .wnd = 9 }));
    try testing.expectEqual(.established, c.state);
    // Neither side scales its window then, and the guest's segments are the smallest.
    try testing.expectEqual(536, c.mss);
    try testing.expectEqual(0, c.rcv_shift);
}

test parse {
    var buf: [40]u8 = undefined;
    const o: Out = .{ .seq = 1, .ack = 2, .flags = syn | ack, .wnd = 300, .syn_options = .{ .mss = 1460, .wscale = 2 } };
    write(&buf, 80, 4000, o);
    const s = parse(buf[0..syn_header_len]).?;
    try testing.expectEqual(80, s.src_port);
    try testing.expectEqual(4000, s.dst_port);
    try testing.expectEqual(1460, s.seg.mss.?);
    try testing.expectEqual(2, s.seg.wscale.?);
    try testing.expectEqual(syn | ack, s.seg.flags);
    try testing.expectEqual(0, s.seg.data.len);
    const plain = parse(buf[0..header_len]);
    try testing.expectEqual(null, plain); // the data offset says 28
    try testing.expect(lt(0xffff_fff0, 5));
    try testing.expect(!lt(5, 0xffff_fff0));
}
