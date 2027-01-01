//! virtio-snd (virtio 1.2, 5.14) on the virtio-mmio transport: the guest's sound card, with a
//! playback stream and a recording one of 48 kHz stereo S16 (the guest's ALSA converts everything
//! else). Linux's driver is virtio_snd.
//!
//! Queues: control (0), events (1: the device has none to tell), transmit (2: what the guest plays,
//! a buffer per period) and receive (3: room for what it records, the same way). Over the control
//! queue the driver asks what streams there are and sets one up (SET_PARAMS, PREPARE), starts and
//! stops it, and lets go of it (RELEASE, which gives back every buffer it had).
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
//! What the guest records comes from a ring too (`Mic`), into which the page's other AudioWorklet
//! writes the visitor's microphone (web/mic-worklet.js), while the visitor has it on. That stream's
//! time is the host's clock as well: a buffer goes back once as much time passed as it lasts, with
//! silence where the microphone is off or too late, so a program that records never waits for the
//! visitor either. What was heard is in the ring and the guest's RAM only: never in a snapshot's
//! device state, and the page clears the ring once the microphone is off.
//!
//! All with the bus's device lock held, but the page's side of the rings. Not in check mode: the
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
const dir_input = 1; // VIRTIO_SND_D_INPUT
/// struct virtio_snd_pcm_info, struct virtio_snd_pcm_status.
pub const pcm_info_bytes = 32;
const status_bytes = 8;

/// The streams: the playback one, and the recording one. (A machine from a snapshot of before there
/// was a second one has the first only, `Sound.n_streams`.)
pub const play_stream = 0;
pub const record_stream = 1;
pub const max_streams = 2;

/// What the microphone's ring has in hand after a buffer was filled, for a page that is a little late:
/// 30 ms. Much more than that (50 ms) is skipped: the page came in a burst, or the guest was paused.
pub const mic_margin = 30 * rate / 1000;
const mic_late = 50 * rate / 1000;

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

/// The visitor's microphone (web/mic-worklet.js, web/mic.js: the same offsets), in frames as in
/// `Ring`. The engine writes the first part, the page the second and the frames.
pub const Mic = extern struct {
    /// The recording stream's state, as `Ring.state`: the page writes only while it's `Ring.running`.
    state: u32 = Ring.closed,
    /// Where the guest is.
    read: u32 = 0,
    /// How often the guest began to hear the microphone, how often there was too little of it (silence
    /// instead), and how often some was skipped.
    starts: u32 = 0,
    gaps: u32 = 0,
    skips: u32 = 0,

    /// Whether the visitor has it on (else the guest hears silence, whatever is in `frames`), and up to
    /// where the page wrote.
    on: u32 = 0,
    write: u32 = 0,
    _pad: [9]u32 = @splat(0),

    frames: [ring_frames]u32 = @splat(0),
};

comptime {
    std.debug.assert(@offsetOf(Ring, "read") == 20 and @offsetOf(Ring, "frames") == 64);
    std.debug.assert(@offsetOf(Mic, "on") == 20 and @offsetOf(Mic, "frames") == 64);
    std.debug.assert(max_buffer_frames + mic_margin + mic_late < ring_frames);
}

/// A stream's state (5.14.6.6.1), as the driver's requests change it.
const State = enum(u8) { idle, set, prepared, running, stopped };

const Buffer = struct {
    head: u16,
    frames: u32,
};

const Stream = struct {
    state: State = .idle,
    /// The driver's buffers that the device has (in the ring, for playback), `len` of them from `first`
    /// on; the first one has played (or recorded) `played` frames.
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

    /// The frames that went by until the host's time `now` (ms).
    fn elapsed(s: *Stream, now: f64) u32 {
        const dt = now - (s.at orelse now);
        s.at = now;
        if (dt > 0 and dt < paused_ms) s.part += dt * rate / 1000 * s.speed;
        const frames: u32 = @intFromFloat(s.part);
        s.part -= @floatFromInt(frames);
        return frames;
    }

    /// `frames` of them go by in the first buffer; returns how many did, and whether it's over.
    fn advance(s: *Stream, frames: u32) struct { u32, bool } {
        const b = s.buffer(0);
        const n = @min(frames, b.frames - s.played);
        s.played += n;
        s.left -= n;
        if (s.played < b.frames) return .{ n, false };
        s.played = 0;
        s.first = (s.first + 1) % queue_max;
        s.len -= 1;
        return .{ n, true };
    }

    /// `frames` are left of the time that went by, for the next call.
    fn keep(s: *Stream, frames: u32) void {
        s.part = @min(s.part + @as(f64, @floatFromInt(frames)), paused_ms * rate / 1000);
    }

    /// The guest has no more buffers: the stream's clock stands still until it does.
    fn rest(s: *Stream) void {
        s.at = null;
        s.part = 0;
        s.speed = 1;
    }

    /// How long (ms) until the first buffer is over.
    fn due(s: *Stream) f64 {
        return @max(@as(f64, @floatFromInt(s.buffer(0).frames - s.played)) - s.part, 0) * 1000 / rate;
    }

    fn save(s: *const Stream, w: *snapshot.Writer) snapshot.Error!void {
        try w.value(@intFromEnum(s.state));
        try w.value(s.played);
        try w.value(s.len);
        for (0..s.len) |i| {
            const b = s.buffers[(s.first + i) % queue_max];
            try w.value(b.head);
            try w.value(b.frames);
        }
    }

    fn load(r: *snapshot.Reader) snapshot.Error!Stream {
        var s: Stream = .{};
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
        if (s.played > if (s.len > 0) s.buffers[0].frames else 0) return error.Corrupt;
        s.left -= s.played;
        return s;
    }
};

pub const Sound = struct {
    transport: mmio.Transport,
    /// How many of the streams there are (`max_streams`, or as many as the snapshot's machine had: its
    /// guest looked once, at its boot).
    n_streams: u32,
    stream: Stream,
    ring: Ring,
    record: Stream,
    mic: Mic,
    /// The guest hears the microphone: the ring had enough in hand once, and never too little since.
    hearing: bool,
    /// Called when `poll` has something to do again: a stream started, or has buffers again.
    on_play: ?Hook = null,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(d: *Sound, mem: queue.Memory, gic: *Gic, irq: u32) void {
        d.transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq };
        d.n_streams = max_streams;
        d.stream = .{};
        @memset(std.mem.asBytes(&d.ring), 0);
        d.record = .{};
        @memset(std.mem.asBytes(&d.mic), 0);
        d.hearing = false;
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
        d.n_streams = max_streams;
        d.transport.reset();
    }

    /// Snapshots (vm/snapshot.zig): the transport, how many streams follow, and each one's state and
    /// buffers. Not what is in the rings: the buffers are the device's until they're over, so what plays
    /// is still in the guest's RAM (`loaded`), and what the microphone hears isn't kept.
    pub fn save(d: *const Sound, w: *snapshot.Writer) snapshot.Error!void {
        try d.transport.save(w);
        try w.value(@as(u8, @intCast(d.n_streams)));
        try d.stream.save(w);
        if (d.n_streams > record_stream) try d.record.save(w);
    }

    pub fn load(d: *Sound, r: *snapshot.Reader) snapshot.Error!void {
        try d.transport.load(r);
        const n = try r.value(u8);
        if (n == 0 or n > max_streams) return error.Corrupt;
        const s = try Stream.load(r);
        // (`fetch` never has more, which the ring's room depends on.)
        if (s.left >= lead + max_buffer_frames) return error.Corrupt;
        d.record = if (n > record_stream) try .load(r) else .{};
        d.stream = s;
        d.n_streams = n;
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
        d.listen();
        d.publish();
    }

    /// Whether `poll` has anything to do (without the lock).
    pub fn running(d: *const Sound) bool {
        return @atomicLoad(u32, &d.ring.state, .acquire) == Ring.running or @atomicLoad(u32, &d.mic.state, .acquire) == Ring.running;
    }

    /// Gives back the buffers that are over by the host's time `now` (ms), and takes more. Returns how
    /// long (ms) until the next one is, null if there is none.
    pub fn poll(d: *Sound, now: f64) ?f64 {
        const play = d.pollPlay(now);
        const record = d.pollRecord(now) orelse return play;
        return @min(play orelse record, record);
    }

    fn pollPlay(d: *Sound, now: f64) ?f64 {
        const s = &d.stream;
        const t = &d.transport;
        const q = &t.regs.queues[tx_queue];
        if (s.state != .running) return null;
        d.fetch();
        if (s.len == 0) return null;
        var frames = s.elapsed(now);
        var done = false;
        // (No more than the queue holds at a time, however fast the guest is with new ones.)
        for (0..queue_max) |_| {
            if (s.len == 0) break;
            const head = s.buffer(0).head;
            const n, const over = s.advance(frames);
            d.ring.pos +%= n;
            frames -= n;
            if (!over) break;
            d.giveBack(q, head, S.ok, @intCast(@max(d.behind() orelse 0, 0)));
            done = true;
            d.fetch();
        }
        if (done) t.publish(q);
        d.fetch();
        if (s.len == 0) {
            d.ring.dry +%= 1;
            s.rest();
        } else {
            s.keep(frames);
            d.follow();
        }
        d.publish();
        return if (s.len == 0) null else s.due();
    }

    /// The same for what the guest records: a buffer is filled when it's over.
    fn pollRecord(d: *Sound, now: f64) ?f64 {
        const s = &d.record;
        const t = &d.transport;
        const q = &t.regs.queues[rx_queue];
        if (s.state != .running) return null;
        d.take();
        if (s.len == 0) return null;
        var frames = s.elapsed(now);
        var done = false;
        for (0..queue_max) |_| {
            if (s.len == 0) break;
            const b = s.buffer(0).*;
            const n, const over = s.advance(frames);
            frames -= n;
            if (!over) break;
            d.fill(b);
            d.giveBack(q, b.head, S.ok, if (d.hearing) @min(@atomicLoad(u32, &d.mic.write, .acquire) -% d.mic.read, ring_frames) else 0);
            done = true;
            d.take();
        }
        if (done) t.publish(q);
        if (s.len == 0) s.rest() else s.keep(frames);
        d.publish();
        return if (s.len == 0) null else s.due();
    }

    /// Takes the driver's buffers to record into.
    fn take(d: *Sound) void {
        const s = &d.record;
        const t = &d.transport;
        const q = &t.regs.queues[rx_queue];
        if (s.state != .prepared and s.state != .running) return;
        var refused = false;
        for (0..queue_max) |_| {
            if (s.len == queue_max) break;
            const head = q.pop(&t.mem) orelse break;
            const frames = d.room(head) orelse {
                d.giveBack(q, head, S.bad_msg, 0);
                refused = true;
                continue;
            };
            s.buffer(s.len).* = .{ .head = head, .frames = frames };
            s.len += 1;
            s.left += frames;
        }
        if (refused) t.publish(q);
    }

    /// The frames that fit into the receive buffer at `head` (struct virtio_snd_pcm_xfer to read, then
    /// room for the samples and the status), or null if it's none for the stream.
    fn room(d: *Sound, head: u16) ?u32 {
        const t = &d.transport;
        var descs: [queue_max]queue.Desc = undefined;
        const chain = t.regs.queues[rx_queue].walk(&t.mem, head, &descs) catch return null;
        var id: [4]u8 = undefined;
        if (!gather(&t.mem, chain, &id) or std.mem.readInt(u32, &id, .little) != record_stream) return null;
        const len = std.math.sub(u64, length(chain, true), status_bytes) catch return null;
        if (len > max_buffer_frames * frame_bytes or len % frame_bytes != 0) return null;
        return @intCast(len / frame_bytes);
    }

    /// Fills a receive buffer with what the microphone heard, and with silence where that isn't enough.
    fn fill(d: *Sound, b: Buffer) void {
        const t = &d.transport;
        var descs: [queue_max]queue.Desc = undefined;
        var pieces: [queue_max]queue.Piece = undefined;
        const heard = d.hear(b.frames) * frame_bytes;
        const from = d.mic.read % ring_frames * frame_bytes;
        d.mic.read +%= heard / frame_bytes;
        const chain = t.regs.queues[rx_queue].walk(&t.mem, b.head, &descs) catch return;
        const ring = std.mem.sliceAsBytes(&d.mic.frames);
        var at: usize = 0;
        for (Queue.slice(&t.mem, chain, true, 0, b.frames * frame_bytes, &pieces) orelse return) |p| {
            const to = t.mem.ram[@intCast(p.offset)..][0..p.len];
            const n = @min(to.len, heard -| at);
            const start = (from + at) % ring.len;
            const first = @min(n, ring.len - start);
            @memcpy(to[0..first], ring[start..][0..first]);
            @memcpy(to[first..n], ring[0 .. n - first]);
            @memset(to[n..], 0);
            t.mem.wrote(p.offset, p.len);
            at += to.len;
        }
    }

    /// How many of the next `frames` the microphone has (from `mic.read` on): none while it's off, nor
    /// until there is `mic_margin` more than that, so that a page that is a little late leaves no gap.
    /// The stream's clock follows the microphone's (as `follow`), by what is in hand.
    fn hear(d: *Sound, frames: u32) u32 {
        const m = &d.mic;
        d.record.speed = 1;
        if (@atomicLoad(u32, &m.on, .acquire) == 0) {
            d.listen();
            return 0;
        }
        const write = @atomicLoad(u32, &m.write, .acquire);
        const want = frames + mic_margin;
        if (!d.hearing) {
            if (write -% m.read < want) return 0;
            d.hearing = true;
            m.starts +%= 1;
            m.read = write -% want;
        }
        if (write -% m.read > want + mic_late) {
            m.skips +%= 1;
            m.read = write -% want;
        }
        const there = write -% m.read;
        if (there < frames) {
            // (`mic_margin` stays in hand, so that the next buffer is whole again: the silence is as long as
            // what is missing and that, not a whole buffer, which may be long.)
            m.gaps +%= 1;
            d.hearing = there > mic_margin;
            return there -| mic_margin;
        }
        const drift = @as(f64, @floatFromInt(there)) - want;
        d.record.speed = 1 + std.math.clamp(drift / (rate / 50) * 0.005, -0.005, 0.005);
        return frames;
    }

    /// The guest hears nothing that was said before now.
    fn listen(d: *Sound) void {
        d.hearing = false;
        d.mic.read = @atomicLoad(u32, &d.mic.write, .acquire);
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
                d.giveBack(q, head, S.bad_msg, 0);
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
        if (!gather(&t.mem, chain, &id) or std.mem.readInt(u32, &id, .little) != play_stream) return null;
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
    /// end of what the device writes: before it are a recording's samples), which says how many frames
    /// behind the sound is. `Transport.publish` shows the driver.
    fn giveBack(d: *Sound, q: *Queue, head: u16, status: u32, late: u32) void {
        const t = &d.transport;
        var descs: [queue_max]queue.Desc = undefined;
        var written: u32 = 0;
        if (q.walk(&t.mem, head, &descs)) |chain| {
            var bytes: [status_bytes]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], status, .little);
            // latency_bytes
            std.mem.writeInt(u32, bytes[4..8], late * frame_bytes, .little);
            const len = length(chain, true);
            if (len >= bytes.len and scatter(&t.mem, chain, len - bytes.len, &bytes)) written = std.math.lossyCast(u32, len);
        } else |_| {}
        q.put(&t.mem, head, written);
    }

    /// The page's view of the streams, once it's all in the ring.
    fn publish(d: *Sound) void {
        const s = &d.stream;
        const r = &d.ring;
        // (Stopped, what had its time still plays to its end.)
        @atomicStore(u32, &r.pos, r.pos, .release);
        @atomicStore(u32, &r.limit, if (s.state == .running) r.pos +% s.left else r.pos, .release);
        @atomicStore(u32, &r.state, shown(s.state), .release);
        @atomicStore(u32, &d.mic.state, shown(d.record.state), .release);
    }

    fn shown(state: State) u32 {
        return switch (state) {
            .idle, .set => Ring.closed,
            .prepared, .stopped => Ring.open,
            .running => Ring.running,
        };
    }

    /// Every buffer of stream `id` goes back to the driver, played (or filled) or not.
    fn release(d: *Sound, id: u32) void {
        const s = d.streamOf(id);
        const t = &d.transport;
        const q = &t.regs.queues[if (id == play_stream) tx_queue else rx_queue];
        for (0..s.len) |i| d.giveBack(q, s.buffer(@intCast(i)).head, S.ok, 0);
        var any = s.len > 0;
        for (0..queue_max) |_| {
            d.giveBack(q, q.pop(&t.mem) orelse break, S.ok, 0);
            any = true;
        }
        if (any) t.publish(q);
        s.* = .{ .state = s.state, .starts = s.starts, .lag = s.lag };
    }

    fn streamOf(d: *Sound, id: u32) *Stream {
        return if (id == play_stream) &d.stream else &d.record;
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
            var answer: [4 + max_streams * pcm_info_bytes]u8 = @splat(0);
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
                if (len < 16 or start > d.n_streams or count > d.n_streams - start or std.mem.littleToNative(u32, word[3]) != pcm_info_bytes) return .{ S.bad_msg, 0 };
                for (0..count) |i| {
                    const p = info[i * pcm_info_bytes ..][0..pcm_info_bytes];
                    std.mem.writeInt(u64, p[8..16], 1 << format_s16, .little);
                    std.mem.writeInt(u64, p[16..24], 1 << rate_48000, .little);
                    p[24..27].* = .{ if (start + i == play_stream) dir_output else dir_input, 2, 2 };
                }
                return .{ S.ok, count * pcm_info_bytes };
            },
            // struct virtio_snd_pcm_hdr: hdr, stream_id.
            R.pcm_set_params, R.pcm_prepare, R.pcm_release, R.pcm_start, R.pcm_stop => {
                const id = std.mem.littleToNative(u32, word[1]);
                if (len < 8 or id >= d.n_streams) return .{ S.bad_msg, 0 };
                if (code == R.pcm_set_params and len < 24) return .{ S.bad_msg, 0 };
                return .{ d.change(id, code, &bytes), 0 };
            },
            else => return .{ S.not_supp, 0 },
        }
    }

    /// A request that changes the state of stream `id`.
    fn change(d: *Sound, id: u32, code: u32, bytes: *const [24]u8) u32 {
        const s = d.streamOf(id);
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
                d.release(id);
                s.state = .set;
            },
            R.pcm_prepare => {
                if (from == .idle or from == .running) return S.bad_msg;
                if (from == .stopped) d.release(id);
                s.state = .prepared;
            },
            R.pcm_start => {
                if (from != .prepared and from != .stopped) return S.bad_msg;
                s.state = .running;
                if (id == play_stream) {
                    d.fetch();
                } else {
                    d.listen();
                    d.take();
                }
            },
            R.pcm_stop => {
                if (from != .running) return S.bad_msg;
                s.state = .stopped;
                s.at = null;
            },
            R.pcm_release => {
                if (from == .idle) return S.bad_msg;
                d.release(id);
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
            rx_queue => {
                const r = &d.record;
                const rested = r.len == 0;
                d.take();
                if (r.state == .running and rested and r.len > 0) if (d.on_play) |h| h.f(h.ctx);
                if (r.state == .idle or r.state == .set) d.refuse(rx_queue);
            },
            else => {},
        }
    }

    /// Gives a queue's buffers back with an error.
    fn refuse(d: *Sound, index: u32) void {
        const t = &d.transport;
        const q = &t.regs.queues[index];
        var any = false;
        for (0..queue_max) |_| {
            d.giveBack(q, q.pop(&t.mem) orelse break, S.io_err, 0);
            any = true;
        }
        if (any) t.publish(q);
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const d: *const Sound = @ptrCast(@alignCast(ctx));
        // struct virtio_snd_config: jacks, streams, chmaps.
        return if (offset == 4) @intCast(d.n_streams) else 0;
    }

    fn resetBackend(ctx: *anyopaque) void {
        const d: *Sound = @ptrCast(@alignCast(ctx));
        // (The page's place in the rings stays: so does the engine's.)
        d.stream = .{ .starts = d.stream.starts };
        d.record = .{};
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

    /// A recording stream, set up and started.
    fn record(r: Rig) !void {
        try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_set_params, 1, 4 * period * frame_bytes, period * frame_bytes, 0, params(2, 5, 7) }, &.{}));
        for ([_]u32{ R.pcm_prepare, R.pcm_start }) |code| try std.testing.expectEqual(S.ok, r.ask(&.{ code, 1 }, &.{}));
    }

    /// Makes room `i` (of 8) for `frames` frames available: as Linux, the header, the samples in two
    /// pieces and the status.
    fn listen(r: Rig, i: u16, frames: u32) void {
        const at = buffers + buffer_size * @as(usize, i);
        const q = r.queueAt(rx_queue);
        const write = queue.test_flags.write;
        const next = queue.test_flags.next;
        std.mem.writeInt(u32, r.ram.bytes[at..][0..4], record_stream, .little);
        @memset(r.ram.bytes[at + 4 .. at + buffer_size], 0xee);
        const half = frames / 2 * frame_bytes;
        const table = 0x7000 + 0x40 * @as(u64, i);
        r.ram.desc(base + table, 0, base + at, 4, next, 1);
        r.ram.desc(base + table, 1, base + at + 4, half, write | next, 2);
        r.ram.desc(base + table, 2, base + at + 4 + half, frames * frame_bytes - half, write | next, 3);
        r.ram.desc(base + table, 3, base + at + buffer_size - 8, 8, write, 0);
        r.ram.desc(q.desc, i, base + table, 4 * 16, queue.test_flags.indirect, 0);
        r.ram.offer(q, i);
        r.notifyQueue(rx_queue);
    }

    /// The frames in room `i`.
    fn heard(r: Rig, i: u16) [period]u32 {
        return @bitCast(r.ram.bytes[buffers + buffer_size * @as(usize, i) + 4 ..][0 .. 4 * period].*);
    }

    /// Whether they're silence.
    fn silent(r: Rig, i: u16) !void {
        try std.testing.expectEqual(@as([period]u32, @splat(0)), r.heard(i));
    }

    /// The page's microphone: `frames` more that count up.
    fn say(r: Rig, frames: u32) void {
        const m = &r.d.mic;
        for (0..frames) |_| {
            m.frames[m.write % ring_frames] = m.write;
            m.write +%= 1;
        }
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
    try std.testing.expectEqual(.{ 0, 2, 0 }, .{ dev.read(dev.ctx, 0, 0x100, .b32), dev.read(dev.ctx, 0, 0x104, .b32), dev.read(dev.ctx, 0, 0x108, .b32) });
    var info: [32]u8 = undefined;
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 0, 1, 32 }, &info));
    try std.testing.expectEqualSlices(u8, &(.{0} ** 8 ++ .{ 0x20, 0, 0, 0, 0, 0, 0, 0 } ++ .{ 0x80, 0, 0, 0, 0, 0, 0, 0 } ++ .{ 0, 2, 2, 0, 0, 0, 0, 0 }), &info);
    var both: [64]u8 = undefined;
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 0, 2, 32 }, &both));
    try std.testing.expectEqualSlices(u8, &info, both[0..32]);
    info[24] = dir_input;
    try std.testing.expectEqualSlices(u8, &info, both[32..]);
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 1, 1, 32 }, both[0..32]));
    try std.testing.expectEqualSlices(u8, &info, both[0..32]);
    // None, or more than there are, and sizes that aren't the structure's.
    try std.testing.expectEqual(S.ok, r.ask(&.{ R.pcm_info, 2, 0, 32 }, &.{}));
    for ([_][3]u32{ .{ 0, 3, 32 }, .{ 1, 2, 32 }, .{ 2, 1, 32 }, .{ 0xffff_ffff, 2, 32 }, .{ 1, 0xffff_ffff, 32 }, .{ 0, 1, 31 }, .{ 0, 1, 0 } }) |q| {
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
        .{ 1, 2, S.bad_msg },                    .{ 1, 0xffff_ffff, S.bad_msg },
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
    // Nor has what the guest would record into: that stream isn't set up.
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
    const idle = 1 + 4 + 4; // the recording stream
    const at = w.end - idle - 3 * (2 + 4) - 4 - 4 - 1 - 1;
    for ([_]struct { usize, u8 }{
        .{ at, 0 }, .{ at, 1 }, .{ at, 3 }, // the streams
        .{ at + 1, 9 }, // its state
        .{ at + 3, 2 }, .{ at + 5, 0xff }, // more played than there is
        .{ at + 6, 65 }, .{ at + 6, 2 }, // more buffers, or fewer than follow
        .{ at + 10 + 4, 1 }, // a buffer too long
        .{ w.end - idle, 9 }, .{ w.end - 1, 1 }, // the other stream's state and buffers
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

test "Sound: what the guest records comes on time, silence while the microphone is off" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    const m = &r.d.mic;
    // (Close to where the indexes wrap.)
    m.write = 0xffff_fe00;
    try r.record();
    try std.testing.expectEqual(Ring.running, m.state);
    try std.testing.expectEqual(Ring.closed, r.d.ring.state);
    try std.testing.expect(r.d.running());
    for (0..4) |i| r.listen(@intCast(i), Rig.period);
    // It's off: what is in the ring all the same isn't heard, and the buffers take their 10 ms.
    r.say(4000);
    try std.testing.expectEqual(10, r.d.poll(0).?);
    try std.testing.expectApproxEqAbs(1, r.d.poll(9).?, 0.03);
    try std.testing.expectEqual(0, r.used(rx_queue));
    try std.testing.expectApproxEqAbs(8, r.d.poll(12).?, 0.03);
    try std.testing.expectEqual(1, r.used(rx_queue));
    try std.testing.expectEqual(S.ok, r.status(0));
    // (The status is the last thing written: Linux takes the samples' length from it.)
    try std.testing.expectEqual(Rig.period * frame_bytes + 8, r.ram.memory().read(u32, r.queueAt(rx_queue).device + 4 + 4).?);
    try r.silent(0);
    // On: silence until there are 30 ms in hand, then every frame once and in order, from what was said
    // that long ago.
    m.on = 1;
    _ = r.d.poll(21);
    try r.silent(1);
    for (0..2) |i| r.listen(@intCast(i), Rig.period);
    var next: ?u32 = null;
    var i: u16 = 2;
    var now: f64 = 21;
    while (now < 1021) : (now += 10) {
        r.say(Rig.period);
        _ = r.d.poll(now + 10);
        const first = r.heard(i % 4);
        if (next) |n| {
            for (&first, 0..) |v, k| try std.testing.expectEqual(n +% @as(u32, @intCast(k)), v);
            next = n +% Rig.period;
        } else if (m.starts > 0) {
            try std.testing.expectEqual(m.write -% mic_margin -% Rig.period, first[0]);
            next = first[0] +% Rig.period;
        } else try r.silent(i % 4);
        r.listen(i % 4, Rig.period);
        i += 1;
    }
    try std.testing.expect(next != null);
    try std.testing.expectEqual(.{ 1, 0, 0 }, .{ m.starts, m.gaps, m.skips });
    try std.testing.expectEqual(1 + 1 + 100, r.used(rx_queue));
    // The page stops writing: what is there, then silence, still on time.
    for (0..4) |_| {
        now += 10;
        _ = r.d.poll(now);
        r.listen(i % 4, Rig.period);
        i += 1;
    }
    try std.testing.expectEqual(1, m.gaps);
    // It comes in a burst, as after a pause: the guest hears only the end of it.
    r.say(ring_frames - 100);
    _ = r.d.poll(now + 10);
    try std.testing.expectEqual(m.write -% mic_margin -% Rig.period, r.heard(i % 4)[0]);
    r.listen(i % 4, Rig.period);
    r.say(8000);
    _ = r.d.poll(now + 20);
    try std.testing.expectEqual(1, m.skips);
    try std.testing.expectEqual(m.write -% mic_margin -% Rig.period, r.heard((i + 1) % 4)[0]);
    r.listen((i + 1) % 4, Rig.period);
    // Off: silence from the next buffer on, whatever the page left in the ring; on again, nothing of it.
    m.on = 0;
    _ = r.d.poll(now + 30);
    try r.silent((i + 2) % 4);
    r.listen((i + 2) % 4, Rig.period);
    m.on = 1;
    _ = r.d.poll(now + 40);
    try r.silent((i + 3) % 4);
    // Without a buffer the clock stands still; a new one starts it.
    try std.testing.expectEqual(null, r.d.poll(now + 90));
    r.listen((i + 3) % 4, Rig.period);
    try std.testing.expectEqual(10, r.d.poll(now + 500).?);
    // Released: everything is back, and the page needn't write.
    for ([_]u32{ R.pcm_stop, R.pcm_release }) |code| try std.testing.expectEqual(S.ok, r.ask(&.{ code, 1 }, &.{}));
    try std.testing.expectEqual(Ring.closed, m.state);
    try std.testing.expectEqual(0, r.d.record.len);
    try std.testing.expect(!r.d.running());
}

test "Sound: a microphone that is late once costs no whole buffer" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    const m = &r.d.mic;
    try r.record();
    m.on = 1;
    // (Buffers of 100 ms: their samples are where nothing else is.)
    const frames = 4800;
    r.ram.desc(Rig.base + 0x7000, 0, Rig.base + 0x5200, 4, queue.test_flags.next, 1);
    r.ram.desc(Rig.base + 0x7000, 1, Rig.base + 0xa000, 4 * frames, queue.test_flags.write | queue.test_flags.next, 2);
    r.ram.desc(Rig.base + 0x7000, 2, Rig.base + 0x5000, 8, queue.test_flags.write, 0);
    std.mem.writeInt(u32, r.ram.bytes[0x5200..][0..4], record_stream, .little);
    const q = r.queueAt(rx_queue);
    r.ram.desc(q.desc, 0, Rig.base + 0x7000, 3 * 16, queue.test_flags.indirect, 0);
    // (The same one twice: the clock stands still without a next one.)
    r.ram.offer(q, 0);
    var last: u32 = 0;
    for (0..10) |i| {
        r.ram.offer(q, 0);
        r.notifyQueue(rx_queue);
        if (i == 0) _ = r.d.poll(0);
        // 40 ms of it come after the sixth buffer's end, not before.
        r.say(if (i == 5) 2880 else if (i == 6) 4800 + 1920 else if (i == 0) 9600 else 4800);
        _ = r.d.poll(@floatFromInt(100 * (i + 1)));
        const got: [frames]u32 = @bitCast(r.ram.bytes[0xa000..][0 .. 4 * frames].*);
        for (got, 0..) |v, k| {
            // 10 ms are missing, and 30 ms more keep the margin.
            if (i == 5 and k >= frames - 1920) {
                try std.testing.expectEqual(0, v);
            } else {
                if (i > 0) try std.testing.expectEqual(last + 1, v);
                last = v;
            }
        }
    }
    try std.testing.expectEqual(.{ 1, 1, 0 }, .{ m.starts, m.gaps, m.skips });
}

test "Sound: playing and recording at once, each with its own clock and state" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    r.offer(0, Rig.period);
    r.offer(1, Rig.period);
    r.notifyQueue(tx_queue);
    try std.testing.expectEqual(S.ok, r.command(R.pcm_start));
    try std.testing.expectEqual(10, r.d.poll(0).?);
    try r.record();
    r.listen(2, 240);
    // The next one due is the one of 5 ms.
    _ = r.d.poll(7);
    try std.testing.expectApproxEqAbs(3, r.d.poll(7).?, 0.03);
    try std.testing.expectApproxEqAbs(1, r.d.poll(11).?, 0.03);
    try std.testing.expectEqual(.{ 1, 0 }, .{ r.used(tx_queue), r.used(rx_queue) });
    _ = r.d.poll(12.1);
    try std.testing.expectEqual(.{ 1, 1 }, .{ r.used(tx_queue), r.used(rx_queue) });
    for ([_]u32{ R.pcm_stop, R.pcm_release }) |code| try std.testing.expectEqual(S.ok, r.ask(&.{ code, 1 }, &.{}));
    try std.testing.expectEqual(State.running, r.d.stream.state);
    try std.testing.expectEqual(1, r.d.stream.len);
}

test "Sound: the recording's clock follows the microphone's" {
    const gpa = std.testing.allocator;
    for ([_]f64{ 1, 1.001, 0.999, 1.004 }) |page| {
        var r = try Rig.create(gpa);
        defer r.destroy(gpa);
        const m = &r.d.mic;
        try r.record();
        m.on = 1;
        for (0..8) |i| r.listen(@intCast(i), Rig.period);
        var now: f64 = 0;
        var i: u16 = 0;
        var prng: std.Random.DefaultPrng = .init(282);
        while (now < 60_000) : (now += prng.random().float(f64) * 20) {
            // (It writes 10 ms at a time.)
            m.write = @as(u32, @intFromFloat(now * 48 * page)) / 480 * 480;
            _ = r.d.poll(now);
            while (r.d.record.len < 8) : (i += 1) r.listen(i % 8, Rig.period);
        }
        errdefer std.debug.print("the microphone's clock {d}: {d} gaps, {d} skips\n", .{ page, m.gaps, m.skips });
        try std.testing.expectEqual(.{ 1, 0, 0 }, .{ m.starts, m.gaps, m.skips });
    }
}

test "Sound: room no driver would make for a recording" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.record();
    const m = &r.d.mic;
    m.on = 1;
    const q = r.queueAt(rx_queue);
    const mem = r.ram.memory();
    const next = queue.test_flags.next;
    const write = queue.test_flags.write;
    const header = Rig.base + 0x5200;
    const status = Rig.base + 0x5000;
    _ = mem.write(u32, header, record_stream);
    // Refused at once: the samples' length, the header's address, and the status's length.
    const Case = struct { len: u32 = 1920, header: u64 = header, status: u32 = 8 };
    const cases = [_]Case{
        .{ .header = status }, // the other stream's
        .{ .header = std.math.maxInt(u64) },
        .{ .len = 1922 },
        .{ .len = frame_bytes * (max_buffer_frames + 1) },
        .{ .len = 0xffff_fffc },
        .{ .len = 3, .status = 4 }, // no room for the answer
        .{ .len = 1920, .status = 0xffff_ffff },
    };
    for (cases, 0..) |c, n| {
        _ = mem.write(u32, status, 0);
        r.ram.desc(q.desc, 0, c.header, 4, next, 1);
        r.ram.desc(q.desc, 1, Rig.base + 0x8000, c.len, next | write, 2);
        r.ram.desc(q.desc, 2, status, c.status, write, 0);
        r.ram.offer(q, 0);
        r.notifyQueue(rx_queue);
        try std.testing.expectEqual(n + 1, r.used(rx_queue));
        try std.testing.expectEqual(0, r.d.record.len);
    }
    // Room outside RAM, or changed to that while it's the device's, takes its time and nothing is written.
    for ([_]u64{ 0, Rig.base + 0xff00, std.math.maxInt(u64) - 100 }) |addr| {
        r.ram.desc(q.desc, 0, header, 4, next, 1);
        r.ram.desc(q.desc, 1, addr, 1920, next | write, 2);
        r.ram.desc(q.desc, 2, status, 8, write, 0);
        r.ram.offer(q, 0);
        r.notifyQueue(rx_queue);
        r.say(4000);
        const before = r.used(rx_queue);
        _ = r.d.poll(0);
        _ = r.d.poll(11);
        try std.testing.expectEqual(before + 1, r.used(rx_queue));
    }
    r.listen(0, Rig.period);
    _ = r.d.poll(0);
    r.ram.desc(Rig.base + 0x7000, 1, std.math.maxInt(u64), 0xffff_ffff, next | write, 9);
    _ = r.d.poll(11);
    // Empty ones are over at once, but no more of them in one look than the queue holds.
    r.ram.desc(q.desc, 0, header, 4, next, 2);
    r.ram.desc(q.desc, 2, status, 8, write, 0);
    for (0..8) |_| r.ram.offer(q, 0);
    r.notifyQueue(rx_queue);
    try std.testing.expectEqual(8, r.d.record.len);
    _ = r.d.poll(20);
    try std.testing.expectEqual(0, r.d.record.len);
    // The queue goes away under it.
    r.listen(1, Rig.period);
    _ = r.d.poll(30);
    q.* = .{};
    try std.testing.expectEqual(null, r.d.poll(41));
}

test "Sound: a snapshot of a guest that records has nothing of what was said" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    const m = &r.d.mic;
    try r.record();
    m.on = 1;
    for (0..4) |i| r.listen(@intCast(i), Rig.period);
    _ = r.d.poll(0);
    @memset(&m.frames, 0x5a5b_5c5d);
    m.write = 5000;
    _ = r.d.poll(15);
    try std.testing.expectEqual(0x5a5b_5c5d, r.heard(0)[0]);
    var buf: [2048]u8 = undefined;
    var w: snapshot.Writer = .{ .buf = &buf };
    try r.d.save(&w);
    try std.testing.expectEqual(null, std.mem.find(u8, buf[0..w.end], &.{ 0x5d, 0x5c })); // (nor of a part of it)
    // It goes on in another page, whose microphone is off.
    var o = try Rig.create(gpa);
    defer o.destroy(gpa);
    o.ram.* = r.ram.*;
    var from: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try o.d.load(&from);
    try from.done();
    o.d.loaded();
    try std.testing.expect(o.d.running());
    try std.testing.expectEqual(0, o.d.mic.on);
    try std.testing.expectEqual(5, o.d.poll(1_000_000).?);
    _ = o.d.poll(1_000_006);
    try o.silent(1);
    try std.testing.expectEqual(2, o.used(rx_queue));
}

test "Sound: a machine from a snapshot with one stream can't record until its next boot" {
    const gpa = std.testing.allocator;
    var r = try Rig.create(gpa);
    defer r.destroy(gpa);
    try r.setUp();
    r.offer(0, Rig.period);
    r.notifyQueue(tx_queue);
    // As #281 saved it: one stream, and nothing after it.
    var buf: [2048]u8 = undefined;
    var w: snapshot.Writer = .{ .buf = &buf };
    try r.d.transport.save(&w);
    try w.value(@as(u8, 1));
    try r.d.stream.save(&w);
    var o = try Rig.create(gpa);
    defer o.destroy(gpa);
    o.ram.* = r.ram.*;
    var from: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try o.d.load(&from);
    try from.done();
    o.d.loaded();
    const streams = struct {
        fn f(d: *Sound) u64 {
            const dev = d.device(0);
            return dev.read(dev.ctx, 0, 0x104, .b32);
        }
    }.f;
    var info: [32]u8 = undefined;
    for (0..2) |_| {
        try std.testing.expectEqual(1, streams(o.d));
        try std.testing.expectEqual(S.ok, o.ask(&.{ R.pcm_info, 0, 1, 32 }, &info));
        try std.testing.expectEqual(S.bad_msg, o.ask(&.{ R.pcm_info, 1, 1, 32 }, &info));
        try std.testing.expectEqual(S.bad_msg, o.ask(&.{ R.pcm_set_params, 1, 7680, 1920, 0, Rig.params(2, 5, 7) }, &.{}));
        // Its next snapshot is one of the same, and the driver starting again changes nothing.
        w = .{ .buf = &buf };
        try o.d.save(&w);
        from = .{ .buf = buf[0..w.end] };
        try o.d.load(&from);
        try from.done();
        o.d.transport.reset();
        o.connect();
    }
    o.listen(1, Rig.period);
    try std.testing.expectEqual(S.io_err, o.status(1));
    o.d.reset();
    try std.testing.expectEqual(2, streams(o.d));
}
