//! virtio-snd (virtio 1.2, 5.14) on the virtio-mmio transport: the guest's sound card, with one
//! playback stream of 48 kHz stereo S16 (the guest's ALSA converts everything else). Linux's driver
//! is virtio_snd.
//!
//! Queues: control (0), events (1: the device has none to tell), transmit (2: what the guest plays,
//! a buffer per period) and receive (3: what it records; there is no such stream yet, so its
//! buffers come back with an error). Over the control queue the driver asks what streams there are
//! and sets one up (SET_PARAMS, PREPARE), starts and stops it, and lets go of it (RELEASE, which
//! gives back every buffer it had).
//!
//! What plays is in a ring (`Ring`) in the shared memory, which the page's AudioWorklet reads
//! (web/sound-worklet.js). The stream's time is the host's clock, never the page: a buffer goes back
//! to the driver once as much time passed as it lasts, whether anybody hears it or not (no click
//! on the page yet, a page without sound), so the guest never waits for the page. `poll` does that,
//! which vCPU 0's worker calls after every slice; it says when the next buffer is due, and the
//! worker sleeps no longer. The buffers are copied into the ring up to `lead` ahead of that time, so
//! that a worker that is a little late leaves no gap.
//!
//! The page's sound card has a clock of its own, a few parts in 10,000 off the host's at most. As
//! long as the page plays, the stream's clock follows it (`speed`), as a real card's would.
//!
//! All with the bus's device lock held, but the page's side of the ring. Not in check mode: the
//! machine has no sound card there (main.zig `Vm.attachSound`).

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Hook = @import("console.zig").Hook;
const Queue = queue.Queue;

pub const device_id = 25;
pub const queue_max = 64;

pub const ctrl_queue = 0;
pub const event_queue = 1;
pub const tx_queue = 2;
pub const rx_queue = 3;
pub const n_queues = 4;

/// Frames a second, and bytes a frame (two channels of S16).
pub const rate = 48_000;
pub const frame_bytes = 4;
/// The ring's frames (a power of two: its indexes wrap at 2^32): 341 ms.
pub const ring_frames = 16 << 10;
/// Buffers are copied while less than this is there to play: 80 ms.
pub const lead = 80 * rate / 1000;
/// The longest buffer (170 ms), so that one fits in after `lead`, and what the page still plays
/// (web/sound-worklet.js) is there too.
pub const max_buffer_frames = 8 << 10;
/// A worker that comes this late (ms) hadn't run at all (a paused machine, a snapshot, a computer
/// that slept): the stream stood still like the guest, else all its buffers would be over at once.
const paused_ms = 250;

/// Request codes (struct virtio_snd_hdr) and their answers' status.
pub const R = struct {
    pub const jack_info = 1;
    pub const jack_remap = 2;
    pub const pcm_info = 0x0100;
    pub const pcm_set_params = 0x0101;
    pub const pcm_prepare = 0x0102;
    pub const pcm_release = 0x0103;
    pub const pcm_start = 0x0104;
    pub const pcm_stop = 0x0105;
    pub const chmap_info = 0x0200;
};
pub const S = struct {
    pub const ok = 0x8000;
    pub const bad_msg = 0x8001;
    pub const not_supp = 0x8002;
    pub const io_err = 0x8003;
};

const format_s16 = 5; // VIRTIO_SND_PCM_FMT_S16
const rate_48000 = 7; // VIRTIO_SND_PCM_RATE_48000
const dir_output = 0; // VIRTIO_SND_D_OUTPUT
/// struct virtio_snd_pcm_info.
pub const pcm_info_bytes = 32;

/// The streams: the playback one. (A second one, for recording, would take the receive queue.)
pub const n_streams = 1;

/// What the page reads of a stream (web/sound-worklet.js, web/sound.js: the same offsets), all in
/// frames since the machine started, wrapping at 2^32. The engine writes the first part, the page
/// the second.
pub const Ring = extern struct {
    /// The page may play up to here.
    limit: u32 = 0,
    /// Where the stream is by its clock: what the guest thinks was heard.
    pos: u32 = 0,
    /// `closed`, `open` or `running`.
    state: u32 = closed,
    /// How often the guest had nothing more to play in a running stream (its end too), and buffers
    /// that were refused.
    dry: u32 = 0,
    refused: u32 = 0,

    /// Where the page is, whether it plays (else it waits for more), and how often it began to.
    read: u32 = 0,
    playing: u32 = 0,
    starts: u32 = 0,
    /// How often the page had nothing to play although the guest had, and how often it skipped
    /// what was too late.
    underruns: u32 = 0,
    skips: u32 = 0,
    _pad: [6]u32 = @splat(0),

    frames: [ring_frames]u32 = @splat(0),

    pub const closed = 0;
    pub const open = 1;
    pub const running = 2;
};

comptime {
    std.debug.assert(@offsetOf(Ring, "read") == 20 and @offsetOf(Ring, "frames") == 64);
}

/// A stream's state (5.14.6.6.1), as the driver's requests change it.
const State = enum(u8) { idle, set, prepared, running, stopped };

const Buffer = struct {
    head: u16,
    frames: u32,
};

const Stream = struct {
    state: State = .idle,
    /// The driver's buffers in the ring, `len` of them from `first` on; the first one has played
    /// `played` frames.
    buffers: [queue_max]Buffer = undefined,
    first: u32 = 0,
    len: u32 = 0,
    played: u32 = 0,
    /// Frames in them that haven't played.
    left: u32 = 0,
    /// The host's time (ms) up to which the stream has played, null when its clock stood still, and
    /// the part of a frame since.
    at: ?f64 = null,
    part: f64 = 0,
    /// How fast the stream's clock goes, against the host's (`follow`).
    speed: f64 = 1,
    /// The page's `starts` when `lag` was measured: how far (frames) it was behind the stream's clock.
    starts: u32 = 0,
    lag: f64 = 0,

    fn buffer(s: *Stream, i: u32) *Buffer {
        return &s.buffers[(s.first + i) % queue_max];
    }
};

pub const Sound = struct {
    transport: mmio.Transport,
    stream: Stream,
    ring: Ring,
    /// Called when `poll` has something to do again: the stream started, or has buffers again.
    on_play: ?Hook = null,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(d: *Sound, mem: queue.Memory, gic: *Gic, irq: u32) void {
        d.transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq };
        d.stream = .{};
        @memset(std.mem.asBytes(&d.ring), 0);
        d.on_play = null;
        d.transport.backend = .{
            .ctx = d,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc,
            .n_queues = n_queues,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    pub fn device(d: *Sound, base: u64) Device {
        return d.transport.device(base);
    }

    pub fn reset(d: *Sound) void {
        d.transport.reset();
    }

    /// Snapshots (vm/snapshot.zig): the transport, how many streams follow, and each one's state and
    /// buffers. Not what is in the ring: the buffers are the device's until they have played, so
    /// they're still in the guest's RAM (`loaded`).
    pub fn save(d: *const Sound, w: *snapshot.Writer) snapshot.Error!void {
        const s = &d.stream;
        try d.transport.save(w);
        try w.value(@as(u8, n_streams));
        try w.value(@intFromEnum(s.state));
        try w.value(s.played);
        try w.value(s.len);
        for (0..s.len) |i| {
            const b = s.buffers[(s.first + i) % queue_max];
            try w.value(b.head);
            try w.value(b.frames);
        }
    }

    pub fn load(d: *Sound, r: *snapshot.Reader) snapshot.Error!void {
        try d.transport.load(r);
        var s: Stream = .{};
        if (try r.value(u8) != n_streams) return error.Corrupt;
        const state = try r.value(u8);
        s.state = std.enums.fromInt(State, state) orelse return error.Corrupt;
        s.played = try r.value(u32);
        s.len = try r.value(u32);
        if (s.len > queue_max) return error.Corrupt;
        for (s.buffers[0..s.len]) |*b| {
            b.* = .{ .head = try r.value(u16), .frames = try r.value(u32) };
            if (b.frames > max_buffer_frames) return error.Corrupt;
            s.left += b.frames;
        }
        // (`fetch` never has more, which the ring's room depends on.)
        if (s.played > if (s.len > 0) s.buffers[0].frames else 0) return error.Corrupt;
        s.left -= s.played;
        if (s.left >= lead + max_buffer_frames) return error.Corrupt;
        d.stream = s;
    }

    /// After a snapshot's RAM is in place too: the buffers the stream had, in the ring again.
    pub fn loaded(d: *Sound) void {
        const s = &d.stream;
        var at = d.ring.pos -% s.played;
        for (0..s.len) |i| {
            const b = s.buffer(@intCast(i));
            if (d.copy(b.head, at) != b.frames) d.silence(at, b.frames);
            at +%= b.frames;
        }
        d.publish();
    }

    /// Whether `poll` has anything to do (without the lock).
    pub fn running(d: *const Sound) bool {
        return @atomicLoad(u32, &d.ring.state, .acquire) == Ring.running;
    }

    /// Gives back the buffers that have played by the host's time `now` (ms), and takes more. Returns
    /// how long (ms) until the next one has, null if there is none.
    pub fn poll(d: *Sound, now: f64) ?f64 {
        const s = &d.stream;
        const t = &d.transport;
        const q = &t.regs.queues[tx_queue];
        if (s.state != .running) return null;
        d.fetch();
        if (s.len == 0) return null;
        const dt = now - (s.at orelse now);
        s.at = now;
        if (dt > 0 and dt < paused_ms) s.part += dt * rate / 1000 * s.speed;
        var frames: u32 = @intFromFloat(s.part);
        s.part -= @floatFromInt(frames);
        var done = false;
        // (No more than the queue holds at a time, however fast the guest is with new ones.)
        for (0..queue_max) |_| {
            if (s.len == 0) break;
            const b = s.buffer(0);
            const n = @min(frames, b.frames - s.played);
            s.played += n;
            s.left -= n;
            d.ring.pos +%= n;
            frames -= n;
            if (s.played < b.frames) break;
            s.played = 0;
            s.first = (s.first + 1) % queue_max;
            s.len -= 1;
            d.giveBack(q, b.head, S.ok);
            done = true;
            d.fetch();
        }
        if (done) t.publish(q);
        d.fetch();
        if (s.len == 0) {
            // The guest has nothing more: the stream's clock stands still until it does.
            d.ring.dry +%= 1;
            s.at = null;
            s.part = 0;
            s.speed = 1;
        } else {
            // (What's left of the time is for the next call.)
            s.part = @min(s.part + @as(f64, @floatFromInt(frames)), paused_ms * rate / 1000);
            d.follow();
        }
        d.publish();
        if (s.len == 0) return null;
        return @max(@as(f64, @floatFromInt(s.buffer(0).frames - s.played)) - s.part, 0) * 1000 / rate;
    }

    /// Sets the speed of the stream's clock: a little slower than the host's while the page is
    /// further behind than when it began to play, a little faster while it is less (0.5 % at 20 ms),
    /// so that both go on together. As the host's while the page doesn't play.
    fn follow(d: *Sound) void {
        const s = &d.stream;
        s.speed = 1;
        const lag = @as(f64, @floatFromInt(d.behind() orelse return)) + s.part;
        const starts = @atomicLoad(u32, &d.ring.starts, .acquire);
        if (starts != s.starts) {
            s.starts = starts;
            s.lag = lag;
        }
        const drift = lag - s.lag;
        // (A page that suddenly stopped isn't a slow one.)
        if (@abs(drift) > rate / 10) return;
        s.speed = 1 - std.math.clamp(drift / (rate / 50) * 0.005, -0.005, 0.005);
    }

    /// How many frames the page is behind the stream's clock (less than 0: ahead), if it plays.
    fn behind(d: *const Sound) ?i32 {
        if (@atomicLoad(u32, &d.ring.playing, .acquire) == 0) return null;
        const lag: i32 = @bitCast(d.ring.pos -% @atomicLoad(u32, &d.ring.read, .acquire));
        return if (lag < -ring_frames or lag > ring_frames) null else lag;
    }

    /// Takes the driver's buffers into the ring while less than `lead` is there to play.
    fn fetch(d: *Sound) void {
        const s = &d.stream;
        const t = &d.transport;
        const q = &t.regs.queues[tx_queue];
        if (s.state != .prepared and s.state != .running) return;
        var refused = false;
        for (0..queue_max) |_| {
            if (s.left >= lead or s.len == queue_max) break;
            const head = q.pop(&t.mem) orelse break;
            const frames = d.copy(head, d.ring.pos +% s.left) orelse {
                d.ring.refused +%= 1;
                d.giveBack(q, head, S.bad_msg);
                refused = true;
                continue;
            };
            s.buffer(s.len).* = .{ .head = head, .frames = frames };
            s.len += 1;
            s.left += frames;
        }
        if (refused) t.publish(q);
    }

    /// Copies the transmit buffer at `head` (struct virtio_snd_pcm_xfer, then the samples) into the
    /// ring from frame `at` on. Returns its frames, or null if it's none for the stream.
    fn copy(d: *Sound, head: u16, at: u32) ?u32 {
        const t = &d.transport;
        var descs: [queue_max]queue.Desc = undefined;
        var pieces: [queue_max]queue.Piece = undefined;
        const chain = t.regs.queues[tx_queue].walk(&t.mem, head, &descs) catch return null;
        var id: [4]u8 = undefined;
        if (!gather(&t.mem, chain, &id) or std.mem.readInt(u32, &id, .little) != 0) return null;
        const len = length(chain, false) - id.len;
        if (len > max_buffer_frames * frame_bytes or len % frame_bytes != 0) return null;
        const samples = Queue.slice(&t.mem, chain, false, id.len, len, &pieces) orelse return null;
        const ring = std.mem.sliceAsBytes(&d.ring.frames);
        var to: usize = at % ring_frames * frame_bytes;
        for (samples) |p| {
            const from = t.mem.ram[@intCast(p.offset)..][0..p.len];
            const n = @min(from.len, ring.len - to);
            @memcpy(ring[to..][0..n], from[0..n]);
            @memcpy(ring[0 .. from.len - n], from[n..]);
            to = (to + from.len) % ring.len;
        }
        return @intCast(len / frame_bytes);
    }

    fn silence(d: *Sound, at: u32, frames: u32) void {
        for (0..frames) |i| d.ring.frames[(at +% i) % ring_frames] = 0;
    }

    /// Puts the buffer at `head` on the used ring, with its status (struct virtio_snd_pcm_status, the
    /// end of what the device writes: before it are a recording's samples). `Transport.publish`
    /// shows the driver.
    fn giveBack(d: *Sound, q: *Queue, head: u16, status: u32) void {
        const t = &d.transport;
        var descs: [queue_max]queue.Desc = undefined;
        var written: u32 = 0;
        if (q.walk(&t.mem, head, &descs)) |chain| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], status, .little);
            // latency_bytes: how long until what plays now is heard.
            std.mem.writeInt(u32, bytes[4..8], @intCast(@max(d.behind() orelse 0, 0) * frame_bytes), .little);
            const room = length(chain, true);
            if (room >= bytes.len and scatter(&t.mem, chain, room - bytes.len, &bytes)) written = std.math.lossyCast(u32, room);
        } else |_| {}
        q.put(&t.mem, head, written);
    }

    /// The page's view of the stream, once it's all in the ring.
    fn publish(d: *Sound) void {
        const s = &d.stream;
        const r = &d.ring;
        // (Stopped, what had its time still plays to its end.)
        @atomicStore(u32, &r.pos, r.pos, .release);
        @atomicStore(u32, &r.limit, if (s.state == .running) r.pos +% s.left else r.pos, .release);
        @atomicStore(u32, &r.state, switch (s.state) {
            .idle, .set => Ring.closed,
            .prepared, .stopped => Ring.open,
            .running => Ring.running,
        }, .release);
    }

    /// Every buffer of the stream goes back to the driver, played or not.
    fn release(d: *Sound) void {
        const s = &d.stream;
        const t = &d.transport;
        const q = &t.regs.queues[tx_queue];
        for (0..s.len) |i| d.giveBack(q, s.buffer(@intCast(i)).head, S.ok);
        var any = s.len > 0;
        for (0..queue_max) |_| {
            d.giveBack(q, q.pop(&t.mem) orelse break, S.ok);
            any = true;
        }
        if (any) t.publish(q);
        s.* = .{ .state = s.state, .starts = s.starts, .lag = s.lag };
    }

    /// The driver's requests.
    fn control(d: *Sound) void {
        const t = &d.transport;
        const q = &t.regs.queues[ctrl_queue];
        while (q.pop(&t.mem)) |head| {
            var descs: [8]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            var answer: [4 + n_streams * pcm_info_bytes]u8 = @splat(0);
            const status, const len = d.request(chain, answer[4..]);
            std.mem.writeInt(u32, answer[0..4], status, .little);
            t.complete(q, head, if (scatter(&t.mem, chain, 0, answer[0 .. 4 + len])) @intCast(4 + len) else 0);
        }
    }

    /// Carries out the request in `chain`: its status, and how much of `info` answers it.
    fn request(d: *Sound, chain: []const queue.Desc, info: []u8) struct { u32, usize } {
        const mem = &d.transport.mem;
        var bytes: [24]u8 = @splat(0);
        const len = length(chain, false);
        const got = bytes[0..@intCast(@min(len, bytes.len))];
        if (got.len < 4 or !gather(mem, chain, got)) return .{ S.bad_msg, 0 };
        const word = std.mem.bytesAsSlice(u32, &bytes);
        const code = std.mem.littleToNative(u32, word[0]);
        switch (code) {
            // struct virtio_snd_query_info: hdr, start_id, count, size.
            R.pcm_info => {
                const start = std.mem.littleToNative(u32, word[1]);
                const count = std.mem.littleToNative(u32, word[2]);
                if (len < 16 or start > n_streams or count > n_streams - start or std.mem.littleToNative(u32, word[3]) != pcm_info_bytes) return .{ S.bad_msg, 0 };
                for (0..count) |i| {
                    const p = info[i * pcm_info_bytes ..][0..pcm_info_bytes];
                    std.mem.writeInt(u64, p[8..16], 1 << format_s16, .little);
                    std.mem.writeInt(u64, p[16..24], 1 << rate_48000, .little);
                    p[24..27].* = .{ dir_output, 2, 2 };
                }
                return .{ S.ok, count * pcm_info_bytes };
            },
            // struct virtio_snd_pcm_hdr: hdr, stream_id.
            R.pcm_set_params, R.pcm_prepare, R.pcm_release, R.pcm_start, R.pcm_stop => {
                if (len < 8 or std.mem.littleToNative(u32, word[1]) != 0) return .{ S.bad_msg, 0 };
                if (code == R.pcm_set_params and len < 24) return .{ S.bad_msg, 0 };
                return .{ d.change(code, &bytes), 0 };
            },
            else => return .{ S.not_supp, 0 },
        }
    }

    /// A request that changes the stream's state.
    fn change(d: *Sound, code: u32, bytes: *const [24]u8) u32 {
        const s = &d.stream;
        const from = s.state;
        switch (code) {
            // struct virtio_snd_pcm_set_params: hdr, buffer_bytes, period_bytes, features, channels,
            // format, rate.
            R.pcm_set_params => {
                if (from == .running or from == .stopped) return S.bad_msg;
                const buffer_bytes = std.mem.readInt(u32, bytes[8..12], .little);
                const period = std.mem.readInt(u32, bytes[12..16], .little);
                if (period == 0 or period % frame_bytes != 0 or buffer_bytes == 0 or buffer_bytes % period != 0) return S.bad_msg;
                if (period > max_buffer_frames * frame_bytes or std.mem.readInt(u32, bytes[16..20], .little) != 0 or
                    !std.mem.eql(u8, bytes[20..23], &.{ 2, format_s16, rate_48000 })) return S.not_supp;
                d.release();
                s.state = .set;
            },
            R.pcm_prepare => {
                if (from == .idle or from == .running) return S.bad_msg;
                if (from == .stopped) d.release();
                s.state = .prepared;
            },
            R.pcm_start => {
                if (from != .prepared and from != .stopped) return S.bad_msg;
                s.state = .running;
                d.fetch();
            },
            R.pcm_stop => {
                if (from != .running) return S.bad_msg;
                s.state = .stopped;
                s.at = null;
            },
            R.pcm_release => {
                if (from == .idle) return S.bad_msg;
                d.release();
                s.state = .set;
            },
            else => unreachable,
        }
        d.publish();
        if (s.state == .running) if (d.on_play) |h| h.f(h.ctx);
        return S.ok;
    }

    fn notify(ctx: *anyopaque, index: u32) void {
        const d: *Sound = @ptrCast(@alignCast(ctx));
        const s = &d.stream;
        switch (index) {
            ctrl_queue => d.control(),
            tx_queue => {
                const rested = s.len == 0;
                d.fetch();
                d.publish();
                if (s.state == .running and rested and s.len > 0) if (d.on_play) |h| h.f(h.ctx);
                // (None for a stream that isn't set up.)
                if (s.state == .idle or s.state == .set) d.refuse(tx_queue);
            },
            rx_queue => d.refuse(rx_queue),
            else => {},
        }
    }

    /// Gives a queue's buffers back with an error.
    fn refuse(d: *Sound, index: u32) void {
        const t = &d.transport;
        const q = &t.regs.queues[index];
        var any = false;
        for (0..queue_max) |_| {
            d.giveBack(q, q.pop(&t.mem) orelse break, S.io_err);
            any = true;
        }
        if (any) t.publish(q);
    }

    fn config(_: *anyopaque, offset: u32) u8 {
        // struct virtio_snd_config: jacks, streams, chmaps.
        return if (offset == 4) n_streams else 0;
    }

    fn resetBackend(ctx: *anyopaque) void {
        const d: *Sound = @ptrCast(@alignCast(ctx));
        // (The page's place in the ring stays: so does the engine's.)
        d.stream = .{ .starts = d.stream.starts };
        d.publish();
    }
};

/// Bytes of the chain that the device reads (or writes).
fn length(chain: []const queue.Desc, writable: bool) u64 {
    var n: u64 = 0;
    for (chain) |c| {
        if (c.write == writable) n += c.len;
    }
    return n;
}

/// The first bytes of what the driver sent, false if there are fewer (or outside RAM).
fn gather(mem: *const queue.Memory, chain: []const queue.Desc, out: []u8) bool {
    var pieces: [8]queue.Piece = undefined;
    var at: usize = 0;
    for (Queue.slice(mem, chain, false, 0, out.len, &pieces) orelse return false) |p| {
        @memcpy(out[at..][0..p.len], mem.ram[@intCast(p.offset)..][0..p.len]);
        at += p.len;
    }
    return true;
}

/// Writes `bytes` into the room the driver gave, from its byte `from` on; false if there's too little.
fn scatter(mem: *const queue.Memory, chain: []const queue.Desc, from: u64, bytes: []const u8) bool {
    var pieces: [8]queue.Piece = undefined;
    var at: usize = 0;
    for (Queue.slice(mem, chain, true, from, bytes.len, &pieces) orelse return false) |p| {
        @memcpy(mem.ram[@intCast(p.offset)..][0..p.len], bytes[at..][0..p.len]);
        mem.wrote(p.offset, p.len);
        at += p.len;
    }
    return true;
}

/// The device in a machine's RAM, and its driver.
const Rig = struct {
    ram: *queue.TestRam,
    gic: *Gic,
    d: *Sound,
    played: u32 = 0,

    const base = 0x4000_0000;
    /// The control requests, and the transmit buffers (each with its header and status) from here on.
    const requests = 0x6000;
    const buffers = 0x8000;
    const buffer_size = 0x800;
    const period = 480;

    fn create(gpa: std.mem.Allocator) !Rig {
        const ram = try gpa.create(queue.TestRam);
        errdefer gpa.destroy(ram);
        ram.* = .{};
        const gic = try gpa.create(Gic);
        errdefer gpa.destroy(gic);
        gic.* = .{};
        const d = try gpa.create(Sound);
        d.init(ram.memory(), gic, 48);
        const r: Rig = .{ .ram = ram, .gic = gic, .d = d };
        r.connect();
        return r;
    }

    fn destroy(r: Rig, gpa: std.mem.Allocator) void {
        gpa.destroy(r.d);
        gpa.destroy(r.gic);
        gpa.destroy(r.ram);
    }

    fn connect(r: Rig) void {
        r.d.transport.regs.status = mmio.status_driver_ok;
        for (r.d.transport.regs.queues[0..n_queues], 0..) |*q, i| {
            const at = base + 0x1000 * i;
            q.* = .{ .num = 16, .ready = true, .desc = at, .driver = at + 0x400, .device = at + 0x800 };
        }
    }

    fn queueAt(r: Rig, i: u32) *Queue {
        return &r.d.transport.regs.queues[i];
    }

    fn notifyQueue(r: Rig, i: u32) void {
        const dev = r.d.device(0);
        dev.write(dev.ctx, 0, 0x050, .b32, i);
    }

    fn used(r: Rig, i: u32) u16 {
        return r.ram.memory().read(u16, r.queueAt(i).device + 2).?;
    }

    /// Sends a control request, returns its status; `info` gets what follows it.
    fn ask(r: Rig, words: []const u32, info: []u8) u32 {
        const at = 0x6000;
        const q = r.queueAt(ctrl_queue);
        @memcpy(r.ram.bytes[at..][0 .. 4 * words.len], std.mem.sliceAsBytes(words));
        @memset(r.ram.bytes[at + 0x100 ..][0..0x100], 0xee);
        r.ram.desc(q.desc, 0, base + at, @intCast(4 * words.len), queue.test_flags.next, 1);
        r.ram.desc(q.desc, 1, base + at + 0x100, 4, queue.test_flags.write | queue.test_flags.next, 2);
        r.ram.desc(q.desc, 2, base + at + 0x104, @intCast(info.len), queue.test_flags.write, 0);
        r.ram.offer(q, 0);
        r.notifyQueue(ctrl_queue);
        @memcpy(info, r.ram.bytes[at + 0x104 ..][0..info.len]);
        return r.ram.memory().read(u32, base + at + 0x100).?;
    }

    fn command(r: Rig, code: u32) u32 {
        return r.ask(&.{ code, 0 }, &.{});
    }

    fn params(channels: u32, format: u32, r: u32) u32 {
        return channels | format << 8 | r << 16;
    }

    fn setUp(r: Rig) !void {
        try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_set_params, 0, 4 * period * frame_bytes, period * frame_bytes, 0, params(2, 5, 7) }, &.{}));
        try std.testing.expectEqual(S.ok, r.command(R.pcm_prepare));
    }

    /// Makes buffer `i` (of 8) available: `frames` frames that count up from what came before.
    fn offer(r: *Rig, i: u16, frames: u32) void {
        const at = buffers + buffer_size * @as(usize, i);
        const q = r.queueAt(tx_queue);
        std.mem.writeInt(u32, r.ram.bytes[at..][0..4], 0, .little);
        for (0..frames) |k| {
            std.mem.writeInt(u32, r.ram.bytes[at + 4 + 4 * k ..][0..4], r.played, .little);
            r.played += 1;
        }
        // (Linux: the header, the samples in several pieces, the status.)
        const half = frames / 2 * frame_bytes;
        r.ram.desc(q.desc, 2 * i, base + at, 4 + half, queue.test_flags.next, 2 * i + 1);
        const rest = frames * frame_bytes - half;
        const table = 0x7000 + 0x40 * @as(u64, i);
        r.ram.desc(base + table, 0, base + at, 4, queue.test_flags.next, 1);
        r.ram.desc(base + table, 1, base + at + 4, half, queue.test_flags.next, 2);
        r.ram.desc(base + table, 2, base + at + 4 + half, rest, queue.test_flags.next, 3);
        r.ram.desc(base + table, 3, base + at + buffer_size - 8, 8, queue.test_flags.write, 0);
        r.ram.desc(q.desc, i, base + table, 4 * 16, queue.test_flags.indirect, 0);
        @memset(r.ram.bytes[at + buffer_size - 8 ..][0..8], 0xee);
        r.ram.offer(q, i);
    }

    fn status(r: Rig, i: u16) u32 {
        return std.mem.readInt(u32, r.ram.bytes[buffers + buffer_size * @as(usize, i) + buffer_size - 8 ..][0..4], .little);
    }

    /// Whether the ring has the frames `from` up to `to` of what `offer` counted, from index `at` on.
    fn hasFrames(r: Rig, at: u32, from: u32, to: u32) !void {
        for (from..to, 0..) |v, i| try std.testing.expectEqual(v, r.d.ring.frames[(at +% i) % ring_frames]);
    }
};

test "Sound: what there is, and setting a stream up" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    const dev = r.d.device(0);
    try std.testing.expectEqual(25, dev.read(dev.ctx, 0, 0x008, .b32));
    try std.testing.expectEqual(.{ 0, 1, 0 }, .{ dev.read(dev.ctx, 0, 0x100, .b32), dev.read(dev.ctx, 0, 0x104, .b32), dev.read(dev.ctx, 0, 0x108, .b32) });
    var info: [32]u8 = undefined;
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 0, 1, 32 }, &info));
    try std.testing.expectEqualSlices(u8, &(.{0} ** 8 ++ .{ 0x20, 0, 0, 0, 0, 0, 0, 0 } ++ .{ 0x80, 0, 0, 0, 0, 0, 0, 0 } ++ .{ 0, 2, 2, 0, 0, 0, 0, 0 }), &info);
    // None, or more than there are, and sizes that aren't the structure's.
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 1, 0, 32 }, &.{}));
    for ([_][3]u32{ .{ 0, 2, 32 }, .{ 1, 1, 32 }, .{ 0xffff_ffff, 2, 32 }, .{ 1, 0xffff_ffff, 32 }, .{ 0, 1, 31 }, .{ 0, 1, 0 } }) |q| {
        try std.testing.expectEqual(S.bad_msg, r.ask(&.{ R.pcm_info, q[0], q[1], q[2] }, &info));
        try std.testing.expect(std.mem.allEqual(u8, &info, 0xee));
    }
    // An answer without the room for it isn't written.
    _ = r.ask(&.{ R.pcm_info, 0, 1, 32 }, info[0..31]);
    try std.testing.expect(std.mem.allEqual(u8, info[0..31], 0xee));
    // Requests of other parts, and ones cut short.
    for ([_]u32{ R.jack_info, R.jack_remap, R.chmap_info, 0, 0xffff_ffff }) |code| try std.testing.expectEqual(S.not_supp, r.ask(&.{ code, 0, 1, 24 }, &info));
    for ([_][]const u32{ &.{}, &.{R.pcm_start}, &.{ R.pcm_info, 0, 1 }, &.{ R.pcm_set_params, 0, 1920, 1920, 0 } }) |words| try std.testing.expectEqual(S.bad_msg, r.ask(words, &.{}));

    // Nothing works before SET_PARAMS and PREPARE, or for another stream.
    for ([_]u32{ R.pcm_prepare, R.pcm_start, R.pcm_stop, R.pcm_release }) |code| try std.testing.expectEqual(S.bad_msg, r.command(code));
    const good = [_]u32{ R.pcm_set_params, 0, 7680, 1920, 0, Rig.params(2, 5, 7) };
    const Case = struct { usize, u32, u32 };
    for ([_]Case{
        .{ 1, 1, S.bad_msg },                    .{ 1, 0xffff_ffff, S.bad_msg },
        .{ 2, 0, S.bad_msg },                    .{ 2, 7681, S.bad_msg },
        .{ 3, 0, S.bad_msg },                    .{ 3, 1919, S.bad_msg },
        .{ 3, 0xffff_fffc, S.bad_msg },          .{ 4, 1, S.not_supp },
        .{ 5, Rig.params(1, 5, 7), S.not_supp }, .{ 5, Rig.params(2, 6, 7), S.not_supp },
        .{ 5, Rig.params(2, 5, 6), S.not_supp }, .{ 5, 0xffff_ffff, S.not_supp },
    }) |c| {
        var words = good;
        words[c[0]] = c[1];
        try std.testing.expectEqual(c[2], r.ask(&words, &.{}));
    }
    var long = good;
    long[2] = 4 * (max_buffer_frames + 1);
    long[3] = long[2];
    try std.testing.expectEqual(S.not_supp, r.ask(&long, &.{}));
    try std.testing.expectEqual(State.idle, r.d.stream.state);
    try std.testing.expectEqual(S.ok, r.ask(&good, &.{}));
    try std.testing.expectEqual(S.bad_msg, r.command(R.pcm_start));
    try std.testing.expectEqual(Ring.closed, r.d.ring.state);
    try std.testing.expectEqual(S.ok, r.command(R.pcm_prepare));
    try std.testing.expectEqual(Ring.open, r.d.ring.state);
    try std.testing.expectEqual(S.bad_msg, r.command(R.pcm_stop));
    try std.testing.expectEqual(S.ok, r.command(R.pcm_start));
    try std.testing.expectEqual(Ring.running, r.d.ring.state);
    for ([_]u32{ R.pcm_start, R.pcm_prepare }) |code| try std.testing.expectEqual(S.bad_msg, r.command(code));
    try std.testing.expectEqual(S.bad_msg, r.ask(&good, &.{}));
    try std.testing.expectEqual(S.ok, r.command(R.pcm_stop));
    try std.testing.expectEqual(S.ok, r.command(R.pcm_release));
    try std.testing.expectEqual(Ring.closed, r.d.ring.state);
    // (After an underrun Linux goes on from here.)
    try std.testing.expectEqual(S.ok, r.command(R.pcm_prepare));
    r.d.reset();
    try std.testing.expectEqual(State.idle, r.d.stream.state);
}

test "Sound: buffers go back as fast as they play, whoever listens" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    var woken: u32 = 0;
    r.d.on_play = .{ .ctx = &woken, .f = struct {
        fn f(ctx: *anyopaque) void {
            const n: *u32 = @ptrCast(@alignCast(ctx));
            n.* += 1;
        }
    }.f };
    // (Close to where the indexes wrap.)
    const start: u32 = 0xffff_ff00;
    r.d.ring.pos = start;
    try r.setUp();
    for (0..4) |i| r.offer(@intCast(i), Rig.period);
    r.notifyQueue(tx_queue);
    // In the ring already, but nothing plays yet.
    try r.hasFrames(start, 0, 4 * Rig.period);
    try std.testing.expectEqual(start, r.d.ring.limit);
    try std.testing.expectEqual(null, r.d.poll(1000));
    try std.testing.expectEqual(0, woken);
    try std.testing.expectEqual(S.ok, r.command(R.pcm_start));
    try std.testing.expectEqual(1, woken);
    try std.testing.expect(r.d.running());
    try std.testing.expectEqual(start +% 4 * Rig.period, r.d.ring.limit);
    // The clock starts with the first look, however long that took. A buffer lasts 10 ms.
    try std.testing.expectEqual(10, r.d.poll(5000).?);
    try std.testing.expectApproxEqAbs(3, r.d.poll(5007).?, 0.03);
    try std.testing.expectEqual(0, r.used(tx_queue));
    r.d.transport.regs.interrupt_status = 0;
    try std.testing.expectApproxEqAbs(9.5, r.d.poll(5010.5).?, 0.03);
    try std.testing.expectEqual(1, r.used(tx_queue));
    try std.testing.expectEqual(S.ok, r.status(0));
    try std.testing.expectEqual(0xeeee_eeee, r.status(1));
    try std.testing.expect(r.d.transport.regs.interrupt_status != 0);
    try std.testing.expectEqual(start +% 504, r.d.ring.pos);
    // It's offered again and follows the others; two are over by the next look.
    r.offer(0, Rig.period);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(1, woken);
    try std.testing.expectApproxEqAbs(9, r.d.poll(5031).?, 0.03);
    try std.testing.expectEqual(3, r.used(tx_queue));
    try std.testing.expectEqual(start +% 5 * Rig.period, r.d.ring.limit);
    try r.hasFrames(r.d.ring.pos, 31 * 48, 5 * Rig.period);
    // The end of it: the clock stands still until there's more, then a new look starts it.
    try std.testing.expectEqual(null, r.d.poll(5060));
    try std.testing.expectEqual(5, r.used(tx_queue));
    try std.testing.expectEqual(r.d.ring.limit, r.d.ring.pos);
    try std.testing.expectEqual(1, r.d.ring.dry);
    try std.testing.expectEqual(null, r.d.poll(5100));
    try std.testing.expectEqual(1, r.d.ring.dry);
    r.offer(1, Rig.period);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(2, woken);
    try std.testing.expectEqual(10, r.d.poll(5199).?);
    // A second of sound in steps as they come: a second.
    var now: f64 = 5199;
    var i: u16 = 2;
    const from = r.d.ring.pos;
    while (now < 6199) : (now += 7.3) {
        const before = r.used(tx_queue);
        try std.testing.expect(r.d.poll(now) != null);
        for (0..(r.used(tx_queue) -% before) + @as(u16, if (now == 5199) 1 else 0)) |_| {
            r.offer(i % 8, Rig.period);
            i += 1;
            r.notifyQueue(tx_queue);
        }
    }
    try std.testing.expectApproxEqAbs(48 * (now - 7.3 - 5199), @as(f64, @floatFromInt(r.d.ring.pos -% from)), 2);
    // The machine stood still for a minute: so did the sound.
    const at = r.d.ring.pos;
    const left = r.d.poll(now - 7.3).?;
    try std.testing.expectEqual(left, r.d.poll(now + 60_000).?);
    try std.testing.expectEqual(at, r.d.ring.pos);
    try std.testing.expect(r.d.poll(now + 60_005).? != left);
}

test "Sound: only so much is copied ahead, stop pauses, release gives everything back" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    // 8 buffers of 10 ms are 80 ms: all in. The next one waits in the queue until one has played.
    for (0..8) |i| r.offer(@intCast(i), Rig.period);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(lead, r.d.stream.left);
    const q = r.queueAt(tx_queue);
    r.ram.offer(q, 0);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(1, q.availableCount(&r.d.transport.mem));
    _ = r.command(R.pcm_start);
    _ = r.d.poll(0);
    _ = r.d.poll(1);
    try std.testing.expectEqual(0, q.availableCount(&r.d.transport.mem));
    _ = r.d.poll(15);
    try std.testing.expectEqual(1, r.used(tx_queue));
    // Paused: what had its time plays to its end, the rest when it goes on, from the same place.
    try std.testing.expectEqual(S.ok, r.command(R.pcm_stop));
    try std.testing.expectEqual(720, r.d.ring.pos);
    try std.testing.expectEqual(720, r.d.ring.limit);
    try std.testing.expectEqual(null, r.d.poll(500));
    try std.testing.expectEqual(S.ok, r.command(R.pcm_start));
    try std.testing.expectEqual(5, r.d.poll(900).?);
    try std.testing.expectEqual(9 * Rig.period, r.d.ring.limit);
    // Released, all of them are back, the one still in the queue too, and the ring ends where it was.
    r.ram.offer(q, 1);
    try std.testing.expectEqual(S.ok, r.command(R.pcm_stop));
    try std.testing.expectEqual(S.ok, r.command(R.pcm_release));
    try std.testing.expectEqual(10, r.used(tx_queue));
    try std.testing.expectEqual(.{ 720, 720 }, .{ r.d.ring.pos, r.d.ring.limit });
    // What comes now has no stream.
    r.offer(2, Rig.period);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(11, r.used(tx_queue));
    try std.testing.expectEqual(S.io_err, r.status(2));
    // Nor is there one to record from.
    const rx = r.queueAt(rx_queue);
    r.ram.desc(rx.desc, 0, Rig.base + 0x5000, 0x100, queue.test_flags.write, 0);
    r.ram.offer(rx, 0);
    r.notifyQueue(rx_queue);
    try std.testing.expectEqual(1, r.used(rx_queue));
    try std.testing.expectEqual(S.io_err, r.ram.memory().read(u32, Rig.base + 0x50f8).?);
}

test "Sound: buffers no driver would make" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    _ = r.command(R.pcm_start);
    const q = r.queueAt(tx_queue);
    const m = r.ram.memory();
    const status = Rig.base + 0x5000;
    const next = queue.test_flags.next;
    const write = queue.test_flags.write;
    std.mem.writeInt(u32, r.ram.bytes[0x5100..][0..4], 1, .little);
    // The samples' address and length, the header's address, and the status's length.
    const Case = struct { addr: u64 = Rig.base + 0x8000, len: u32 = 1920, header: u64 = Rig.base + 0x5200, status: u32 = 8 };
    const cases = [_]Case{
        .{ .header = Rig.base + 0x5100 }, // another stream's
        .{ .len = 1922 }, // half a frame
        .{ .len = frame_bytes * (max_buffer_frames + 1), .addr = Rig.base },
        .{ .len = 0xffff_fffc },
        .{ .addr = Rig.base + 0xff00 }, // past the end of RAM
        .{ .addr = 0 },
        .{ .addr = std.math.maxInt(u64) - 100 },
        .{ .header = std.math.maxInt(u64) },
        .{ .len = 1922, .status = 7 }, // no room for the answer
        .{ .len = 1922, .status = 0xffff_ffff }, // or outside RAM
    };
    for (cases, 0..) |c, n| {
        _ = m.write(u32, status, 0);
        r.ram.desc(q.desc, 0, c.header, 4, next, 1);
        r.ram.desc(q.desc, 1, c.addr, c.len, next, 2);
        r.ram.desc(q.desc, 2, status, c.status, write, 0);
        r.ram.offer(q, 0);
        r.notifyQueue(tx_queue);
        try std.testing.expectEqual(n + 1, r.used(tx_queue));
        try std.testing.expectEqual(@as(u32, if (c.status == 8) S.bad_msg else 0), m.read(u32, status).?);
        try std.testing.expectEqual(0, r.d.stream.len);
    }
    // A chain that never ends, one that starts outside the table, and nothing but a status.
    r.ram.desc(q.desc, 0, Rig.base + 0x5200, 4, next, 0);
    r.ram.offer(q, 0);
    r.ram.offer(q, 0xffff);
    r.ram.offer(q, 2);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(cases.len + 3, r.used(tx_queue));
    try std.testing.expectEqual(cases.len + 3, r.d.ring.refused);
    // Empty buffers are over at once, but no more of them in one look than the queue holds.
    r.ram.desc(q.desc, 0, Rig.base + 0x5200, 4, 0, 0);
    for (0..8) |_| r.ram.offer(q, 0);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(8, r.d.stream.len);
    _ = r.d.poll(0);
    try std.testing.expectEqual(0, r.d.stream.len);
    // The driver changes a buffer's descriptors, and takes the queue away, while it plays.
    r.offer(0, Rig.period);
    r.offer(1, Rig.period);
    r.notifyQueue(tx_queue);
    _ = r.d.poll(0);
    r.ram.desc(q.desc, 0, std.math.maxInt(u64), 0xffff_ffff, next | write, 9);
    _ = r.d.poll(12);
    q.* = .{};
    try std.testing.expectEqual(null, r.d.poll(24));
    r.connect();
    q.desc = std.math.maxInt(u64) - 64;
    q.driver = q.desc;
    q.device = q.desc;
    for (0..n_queues) |i| r.notifyQueue(@intCast(i));
    _ = r.d.poll(30);
}

test "Sound: many short buffers take their time too" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    _ = r.command(R.pcm_start);
    // Of 10 frames each, 8 at a time (80 frames), looked at every millisecond (48).
    var given: u32 = 0;
    var now: f64 = 0;
    while (given < 4800) : (now += 1) {
        while (r.d.stream.len < 8 and given < 4800) : (given += 10) {
            r.offer(@intCast(given / 10 % 8), 10);
            r.notifyQueue(tx_queue);
        }
        _ = r.d.poll(now);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 100), now, 3);
}

test "Sound: the stream's clock follows the page's" {
    const gpa = std.testing.allocator;
    // The page's clock against the host's; what the stream's should be over a minute.
    for ([_]f64{ 1, 1.001, 0.999, 1.004 }) |page| {
        var r = try Rig.create(gpa);
        defer r.destroy(gpa);
        try r.setUp();
        _ = r.command(R.pcm_start);
        const ring = &r.d.ring;
        var i: u16 = 0;
        var now: f64 = 0;
        var prng: std.Random.DefaultPrng = .init(281);
        // (Looked at when a buffer is over, or while the guest is busy, and late at times.)
        while (now < 60_000) : (now += prng.random().float(f64) * 20) {
            while (r.d.stream.left < lead) : (i += 1) {
                r.offer(i % 8, Rig.period);
                r.notifyQueue(tx_queue);
                if (r.d.stream.len == 8) break;
            }
            _ = r.d.poll(now);
            if (now < 10) continue;
            // It reads in steps of 128 frames.
            ring.read = @as(u32, @intFromFloat((now - 10) * 48 * page)) / 128 * 128;
            ring.playing = 1;
            ring.starts = 1;
        }
        const lag: i32 = @bitCast(ring.pos -% ring.read);
        errdefer std.debug.print("the page's clock {d}: {d} frames behind\n", .{ page, lag });
        // (Not more than what is copied ahead is before it: it never waits.)
        try std.testing.expect(lag > -1000 and lag < 1500);
        // One that stopped doesn't slow the guest down.
        _ = r.d.poll(now);
        const pos = ring.pos;
        for (0..200) |_| {
            while (r.d.stream.len < 8) : (i += 1) {
                r.offer(i % 8, Rig.period);
                r.notifyQueue(tx_queue);
            }
            now += 5;
            _ = r.d.poll(now);
        }
        try std.testing.expectApproxEqAbs(48_000, @as(f64, @floatFromInt(ring.pos -% pos)), 300);
    }
}

test "Sound: a snapshot of a stream that plays" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    for (0..4) |i| r.offer(@intCast(i), Rig.period);
    r.notifyQueue(tx_queue);
    _ = r.command(R.pcm_start);
    _ = r.d.poll(0);
    _ = r.d.poll(15);
    var buf: [2048]u8 = undefined;
    var w: snapshot.Writer = .{ .buf = &buf };
    try r.d.save(&w);
    // Another page's machine, with the same RAM.
    var o = try Rig.create(gpa);
    defer o.destroy(gpa);
    o.ram.* = r.ram.*;
    o.d.ring.pos = 5000;
    var from: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try o.d.load(&from);
    try from.done();
    o.d.loaded();
    try std.testing.expect(o.d.running());
    try std.testing.expectEqual(5000 + 4 * Rig.period - 720, o.d.ring.limit);
    try o.hasFrames(5000, 720, 4 * Rig.period);
    try std.testing.expectEqual(5, o.d.poll(1_000_000).?);
    try std.testing.expectEqual(null, o.d.poll(1_000_040));
    try std.testing.expectEqual(4, o.used(tx_queue));
    // What no stream is.
    const at = w.end - 3 * (2 + 4) - 4 - 4 - 1 - 1;
    for ([_]struct { usize, u8 }{
        .{ at, 0 }, .{ at, 2 }, // the streams
        .{ at + 1, 9 }, // its state
        .{ at + 3, 2 }, .{ at + 5, 0xff }, // more played than there is
        .{ at + 6, 65 }, .{ at + 6, 2 }, // more buffers, or fewer than follow
        .{ at + 10 + 4, 1 }, // a buffer too long
    }) |c| {
        var bad = buf;
        bad[c[0]] = c[1];
        var b: snapshot.Reader = .{ .buf = bad[0..w.end] };
        try std.testing.expectError(error.Corrupt, if (o.d.load(&b)) b.done() else |e| e);
    }
    // One whose buffers aren't in RAM any more plays silence.
    var again: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try o.d.load(&again);
    @memset(o.ram.bytes[0x2000..0x3000], 0xff);
    o.d.loaded();
    const ring = &o.d.ring;
    for (0..4 * Rig.period - 720) |i| try std.testing.expectEqual(0, ring.frames[(ring.pos + i) % ring_frames]);
}
