//! virtio-blk (virtio 1.x, 5.2) on the virtio-mmio transport: one request queue, 512-byte
//! sectors, reads, writes, flushes, discards, write zeroes and GET_ID.
//!
//! The disk's contents live outside the engine (web/disk.js fetches chunks lazily and keeps the
//! writes), so the device only parses requests and completes them:
//! - When the driver notifies the queue, the device takes every available chain and turns it
//!   into a `Request`: kind, sector, and the RAM pieces of its data. GET_ID and malformed
//!   requests are answered at once; the others wait in `pending`. A discard or write zeroes has
//!   one range (max_discard_seg and max_write_zeroes_seg are 1): its sector and length go into the
//!   request's own, and it has no data pieces. The host makes the range read as zeros either way.
//! - The host takes them (`take`, vCPU 0's worker), moves the data between guest RAM and the disk
//!   itself, and then calls `complete`, which tells the machine about the RAM it wrote, writes the
//!   status, returns the chain on the used ring and interrupts the driver.
//! Both run with the bus's device lock held. Requests carry an id with a generation, so a
//! completion that arrives after the driver reset the device is ignored.
//!
//! Check mode (vm/check.zig): the reference machine has a device of its own that parses the same
//! chains into the same slots (`mirror`), but never hands them out; each completion of the vCPU's
//! device is applied to it too, with the data copied from the vCPU's RAM (`completeMirror`).

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Queue = queue.Queue;
const Piece = queue.Piece;

pub const device_id = 2;
pub const sector_size = 512;
/// The queue size the driver may choose up to, and so the requests in flight at most.
pub const queue_max = 128;
/// Data buffers per request (VIRTIO_BLK_F_SEG_MAX); a chain also has a header and a status.
pub const seg_max = 126;
/// The largest data buffer (VIRTIO_BLK_F_SIZE_MAX).
pub const size_max = 1 << 20;

pub const f_size_max: u64 = 1 << 1;
pub const f_seg_max: u64 = 1 << 2;
pub const f_ro: u64 = 1 << 5;
pub const f_blk_size: u64 = 1 << 6;
pub const f_flush: u64 = 1 << 9;
pub const f_discard: u64 = 1 << 13;
pub const f_write_zeroes: u64 = 1 << 14;

/// The most sectors one discard or write zeroes may cover (its length in bytes fits a u32).
pub const max_zero_sectors = 1 << 22;
/// What a discard's range should be aligned to, in sectors: the disk's chunks (128 KiB, web/disk.js),
/// which are then dropped whole.
pub const discard_alignment = 256;

/// Request types.
pub const t_in = 0;
pub const t_out = 1;
pub const t_flush = 4;
pub const t_get_id = 8;
pub const t_discard = 11;
pub const t_write_zeroes = 13;
/// A write zeroes' flag: the device may unmap the range (it does either way).
const zeroes_unmap = 1;

/// Status values.
pub const s_ok = 0;
pub const s_ioerr = 1;
pub const s_unsupp = 2;

/// GET_ID's answer, zeros after a shorter one: Linux has it as the disk's `serial`, and in
/// /dev/disk/by-id.
pub const id_len = 20;

/// A request for the host (web/disk.js reads it by these offsets): `kind` and `sector` from the
/// header, and the RAM pieces (offsets into guest RAM) the data goes to or comes from.
pub const Request = extern struct {
    id: u32,
    kind: u32,
    sector: u64,
    /// Data bytes (a multiple of the sector size); a discard's or write zeroes' range, in bytes from
    /// `sector` on.
    len: u32,
    n_pieces: u32,
    pieces: [seg_max]Piece,
    // The device's own part.
    head: u16,
    state: State,
    /// The RAM offset of the status byte.
    status: u64,

    pub const State = enum(u8) { free, pending, taken };

    pub fn data(r: *const Request) []const Piece {
        return r.pieces[0..r.n_pieces];
    }
};

comptime {
    // web/disk.js reads these.
    std.debug.assert(@offsetOf(Request, "kind") == 4);
    std.debug.assert(@offsetOf(Request, "sector") == 8);
    std.debug.assert(@offsetOf(Request, "len") == 16);
    std.debug.assert(@offsetOf(Request, "n_pieces") == 20);
    std.debug.assert(@offsetOf(Request, "pieces") == 24);
    std.debug.assert(@sizeOf(Piece) == 16);
}

/// Called when a request starts waiting in `pending`.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

pub const Blk = struct {
    transport: mmio.Transport,
    /// The disk's size in sectors (0: no disk).
    sectors: u64 = 0,
    read_only: bool = false,
    /// Check mode's reference device: requests are parsed but not handed out.
    mirror: bool = false,
    requests: [queue_max]Request = undefined,
    /// Slots of requests waiting to be taken, oldest first.
    pending: [queue_max]u8 = undefined,
    pending_head: u32 = 0,
    pending_len: u32 = 0,
    /// Bumped by every reset: completions of older requests are ignored.
    generation: u32 = 0,
    serial: [id_len]u8 = @splat(0),
    on_request: ?Hook = null,

    /// Sets the device up in place (the transport points back at it), without a disk.
    pub fn init(b: *Blk, mem: queue.Memory, gic: *Gic, irq: u32) void {
        b.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq } };
        b.setBackend();
        for (&b.requests) |*r| r.state = .free;
        b.setSerial("wasm-vm");
    }

    fn setBackend(b: *Blk) void {
        b.transport.backend = .{
            .ctx = b,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc | f_size_max | f_seg_max | f_blk_size | f_flush |
                if (b.read_only) f_ro else f_discard | f_write_zeroes,
            .n_queues = 1,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    /// Gives the device a disk of `sectors` sectors.
    pub fn attach(b: *Blk, sectors: u64, read_only: bool) void {
        b.sectors = sectors;
        b.read_only = read_only;
        b.setBackend();
    }

    /// The disk's serial number (at most `id_len` bytes count), before the guest boots. A snapshot
    /// brings the one its guest saw.
    pub fn setSerial(b: *Blk, serial: []const u8) void {
        b.serial = @splat(0);
        const n = @min(serial.len, id_len);
        @memcpy(b.serial[0..n], serial[0..n]);
    }

    pub fn device(b: *Blk, base: u64) Device {
        return b.transport.device(base);
    }

    pub fn reset(b: *Blk) void {
        b.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping
    /// this device's own memory, GIC and hook; it becomes a mirror.
    pub fn copyFrom(b: *Blk, other: *const Blk) void {
        b.transport.regs = other.transport.regs;
        b.sectors = other.sectors;
        b.read_only = other.read_only;
        b.requests = other.requests;
        b.pending_len = 0;
        b.generation = other.generation;
        b.serial = other.serial;
        b.mirror = true;
        b.setBackend();
        // Requests the host took are completed on both sides; the ones still pending are too.
        for (&b.requests) |*r| {
            if (r.state == .taken) r.state = .pending;
        }
    }

    /// Snapshots (vm/snapshot.zig): the transport, the requests in flight and the order they wait
    /// in.
    pub fn save(b: *const Blk, w: *snapshot.Writer) snapshot.Error!void {
        try b.transport.save(w);
        try w.value(b.generation);
        try w.value(b.serial);
        try w.value(b.pending_len);
        for (0..b.pending_len) |i| try w.value(b.pending[(b.pending_head + i) % queue_max]);
        var n: u32 = 0;
        for (b.requests) |r| n += @intFromBool(r.state != .free);
        try w.value(n);
        for (&b.requests, 0..) |*r, slot| {
            if (r.state == .free) continue;
            try w.value(@as(u8, @intCast(slot)));
            try w.value(r.*);
        }
    }

    /// Takes a snapshot's state (the disk is the same). Requests the host had taken are lost with
    /// the host that took them: they wait to be taken again (reads and writes can be redone).
    pub fn load(b: *Blk, r: *snapshot.Reader) snapshot.Error!void {
        try b.transport.load(r);
        b.generation = try r.value(u32);
        b.serial = try r.value([id_len]u8);
        const n_pending = try r.value(u32);
        if (n_pending > queue_max) return error.Corrupt;
        for (b.pending[0..n_pending]) |*p| p.* = try r.value(u8);
        for (&b.requests) |*q| q.state = .free;
        const n = try r.value(u32);
        if (n > queue_max) return error.Corrupt;
        for (0..n) |_| {
            const slot = try r.value(u8);
            if (slot >= queue_max or b.requests[slot].state != .free) return error.Corrupt;
            const q = try r.value(Request);
            if (!b.sound(&q, slot)) return error.Corrupt;
            b.requests[slot] = q;
        }
        // Every request waits exactly once: the pending ones in their order, then the taken ones.
        var waits: [queue_max]bool = @splat(false);
        for (b.pending[0..n_pending]) |slot| {
            if (slot >= queue_max or waits[slot] or b.requests[slot].state != .pending) return error.Corrupt;
            waits[slot] = true;
        }
        b.pending_head = 0;
        b.pending_len = n_pending;
        for (&b.requests, 0..) |*q, slot| {
            if (q.state == .free or waits[slot]) continue;
            if (q.state != .taken) return error.Corrupt;
            q.state = .pending;
            b.pending[b.pending_len] = @intCast(slot);
            b.pending_len += 1;
        }
    }

    /// Whether a snapshot's request `q` for `slot` is one that `start` makes. The host moves its data
    /// between the disk and the pieces without another look, so they must be in guest RAM.
    fn sound(b: *const Blk, q: *const Request, slot: u8) bool {
        const ram = b.transport.mem.ram.len;
        if (q.state == .free or q.id != (b.generation << 8 | slot) or q.status >= ram or q.n_pieces > seg_max) return false;
        var len: u64 = 0;
        for (q.data()) |p| {
            if (p.offset > ram or p.len > ram - p.offset) return false;
            len += p.len;
        }
        switch (q.kind) {
            t_in => if (len != q.len) return false,
            t_out => if (len != q.len or b.read_only) return false,
            t_flush => return q.n_pieces == 0 and q.len == 0,
            t_discard, t_write_zeroes => if (q.n_pieces != 0 or q.len > max_zero_sectors * sector_size or b.read_only) return false,
            else => return false,
        }
        return q.len % sector_size == 0 and q.sector <= b.sectors and q.len / sector_size <= b.sectors - q.sector;
    }

    /// The oldest request waiting for the host, now taken by it, or null.
    pub fn take(b: *Blk) ?*Request {
        if (b.pending_len == 0) return null;
        const slot = b.pending[b.pending_head];
        b.pending_head = (b.pending_head + 1) % queue_max;
        b.pending_len -= 1;
        const r = &b.requests[slot];
        r.state = .taken;
        return r;
    }

    /// Requests waiting to be taken.
    pub fn waiting(b: *const Blk) u32 {
        return b.pending_len;
    }

    /// The request with this id while it is in flight.
    pub fn find(b: *Blk, id: u32) ?*Request {
        const r = &b.requests[id % queue_max];
        if (r.state == .free or r.id != id) return null;
        return r;
    }

    /// Finishes the request the host took: the host has moved its data (for a read, into the
    /// pieces in RAM). Ignored if the device was reset since.
    pub fn complete(b: *Blk, id: u32, status: u8) void {
        const r = b.find(id) orelse return;
        if (r.state != .taken) return;
        b.finish(r, status);
    }

    /// Check mode: finishes this device's copy of request `id` like `complete`, with a read's data
    /// copied from `source` (the vCPU's RAM, which the host wrote).
    pub fn completeMirror(b: *Blk, id: u32, status: u8, source: []const u8) void {
        const r = b.find(id) orelse return;
        if (r.kind == t_in and status == s_ok) {
            const ram = b.transport.mem.ram;
            for (r.data()) |p| {
                const at: usize = @intCast(p.offset);
                @memcpy(ram[at..][0..p.len], source[at..][0..p.len]);
            }
        }
        b.finish(r, status);
    }

    fn finish(b: *Blk, r: *Request, status: u8) void {
        const mem = &b.transport.mem;
        var written: u32 = 1;
        if (r.kind == t_in and status == s_ok) {
            for (r.data()) |p| mem.wrote(p.offset, p.len);
            written += r.len;
        }
        mem.ram[@intCast(r.status)] = status;
        mem.wrote(r.status, 1);
        r.state = .free;
        b.transport.complete(&b.transport.regs.queues[0], r.head, written);
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const b: *Blk = @ptrCast(@alignCast(ctx));
        // struct virtio_blk_config: capacity, size_max, seg_max, geometry, blk_size, topology,
        // writeback, num_queues, then the discard's and the write zeroes' limits.
        var c: [0x3c]u8 = @splat(0);
        std.mem.writeInt(u64, c[0x00..0x08], b.sectors, .little);
        std.mem.writeInt(u32, c[0x08..0x0c], size_max, .little);
        std.mem.writeInt(u32, c[0x0c..0x10], seg_max, .little);
        std.mem.writeInt(u32, c[0x14..0x18], sector_size, .little);
        std.mem.writeInt(u32, c[0x24..0x28], max_zero_sectors, .little); // max_discard_sectors
        std.mem.writeInt(u32, c[0x28..0x2c], 1, .little); // max_discard_seg
        std.mem.writeInt(u32, c[0x2c..0x30], discard_alignment, .little);
        std.mem.writeInt(u32, c[0x30..0x34], max_zero_sectors, .little); // max_write_zeroes_sectors
        std.mem.writeInt(u32, c[0x34..0x38], 1, .little); // max_write_zeroes_seg
        c[0x38] = 1; // write_zeroes_may_unmap
        return if (offset < c.len) c[offset] else 0;
    }

    fn resetBackend(ctx: *anyopaque) void {
        const b: *Blk = @ptrCast(@alignCast(ctx));
        for (&b.requests) |*r| r.state = .free;
        b.pending_head = 0;
        b.pending_len = 0;
        b.generation +%= 1;
    }

    fn notify(ctx: *anyopaque, index: u32) void {
        const b: *Blk = @ptrCast(@alignCast(ctx));
        const t = &b.transport;
        const q = t.queueOf(index) orelse return;
        var queued = false;
        while (q.pop(&t.mem)) |head| {
            if (b.start(q, head)) queued = true;
        }
        if (queued and !b.mirror) if (b.on_request) |h| h.f(h.ctx);
    }

    /// Turns the chain at `head` into a request; whether it waits for the host.
    fn start(b: *Blk, q: *Queue, head: u16) bool {
        const t = &b.transport;
        const mem = &t.mem;
        var descs: [seg_max + 2]queue.Desc = undefined;
        const chain = q.walk(mem, head, &descs) catch {
            // Nothing sensible to answer: give it back untouched.
            t.complete(q, head, 0);
            return false;
        };
        var readable: u64 = 0;
        var writable: u64 = 0;
        for (chain) |d| {
            if (d.write) writable += d.len else readable += d.len;
        }
        // The status is the last byte the device may write.
        var status_piece: [1]Piece = undefined;
        if (writable == 0) {
            t.complete(q, head, 0);
            return false;
        }
        const status = (Queue.slice(mem, chain, true, writable - 1, 1, &status_piece) orelse {
            t.complete(q, head, 0);
            return false;
        })[0].offset;
        var header: [16]u8 = undefined;
        var header_pieces: [16]Piece = undefined;
        const hp = Queue.slice(mem, chain, false, 0, 16, &header_pieces) orelse return b.answer(q, head, status, s_ioerr, 0);
        var at: usize = 0;
        for (hp) |p| {
            @memcpy(header[at..][0..p.len], mem.ram[@intCast(p.offset)..][0..p.len]);
            at += p.len;
        }
        const kind = std.mem.readInt(u32, header[0..4], .little);
        const sector = std.mem.readInt(u64, header[8..16], .little);

        const slot = for (&b.requests, 0..) |*r, i| {
            if (r.state == .free) break i;
        } else return b.answer(q, head, status, s_ioerr, 0);
        const r = &b.requests[slot];
        r.kind = kind;
        r.sector = sector;
        r.head = head;
        r.status = status;
        r.n_pieces = 0;
        r.len = 0;
        switch (kind) {
            t_in, t_out => {
                const in = kind == t_in;
                const len = if (in) writable - 1 else readable - 16;
                const from: u64 = if (in) 0 else 16;
                const pieces = Queue.slice(mem, chain, in, from, len, &r.pieces) orelse return b.answer(q, head, status, s_ioerr, 0);
                if (len % sector_size != 0 or len > std.math.maxInt(u32) or sector > b.sectors or len / sector_size > b.sectors - sector)
                    return b.answer(q, head, status, s_ioerr, 0);
                if (!in and b.read_only) return b.answer(q, head, status, s_ioerr, 0);
                r.n_pieces = @intCast(pieces.len);
                r.len = @intCast(len);
            },
            t_flush => {},
            t_discard, t_write_zeroes => {
                if (b.read_only) return b.answer(q, head, status, s_unsupp, 0);
                // One struct virtio_blk_discard_write_zeroes: sector, num_sectors, flags.
                if (readable != 16 + 16) return b.answer(q, head, status, s_unsupp, 0);
                var range: [16]u8 = undefined;
                var range_pieces: [16]Piece = undefined;
                const rp = Queue.slice(mem, chain, false, 16, 16, &range_pieces) orelse return b.answer(q, head, status, s_ioerr, 0);
                at = 0;
                for (rp) |p| {
                    @memcpy(range[at..][0..p.len], mem.ram[@intCast(p.offset)..][0..p.len]);
                    at += p.len;
                }
                const first = std.mem.readInt(u64, range[0..8], .little);
                const n = std.mem.readInt(u32, range[8..12], .little);
                const flags = std.mem.readInt(u32, range[12..16], .little);
                const allowed: u32 = if (kind == t_write_zeroes) zeroes_unmap else 0;
                if (flags & ~allowed != 0 or n > max_zero_sectors) return b.answer(q, head, status, s_unsupp, 0);
                if (first > b.sectors or n > b.sectors - first) return b.answer(q, head, status, s_ioerr, 0);
                r.sector = first;
                r.len = n * sector_size;
            },
            t_get_id => {
                var pieces: [seg_max]Piece = undefined;
                const n = @min(writable - 1, id_len);
                const ps = Queue.slice(mem, chain, true, 0, n, &pieces) orelse return b.answer(q, head, status, s_ioerr, 0);
                var from: usize = 0;
                for (ps) |p| {
                    @memcpy(mem.ram[@intCast(p.offset)..][0..p.len], b.serial[from..][0..p.len]);
                    mem.wrote(p.offset, p.len);
                    from += p.len;
                }
                return b.answer(q, head, status, s_ok, @intCast(n));
            },
            else => return b.answer(q, head, status, s_unsupp, 0),
        }
        r.id = b.generation << 8 | @as(u32, @intCast(slot));
        r.state = .pending;
        if (!b.mirror) {
            b.pending[(b.pending_head + b.pending_len) % queue_max] = @intCast(slot);
            b.pending_len += 1;
        }
        return true;
    }

    /// Completes a request at once with `status`, after `data` bytes written into its buffers.
    fn answer(b: *Blk, q: *Queue, head: u16, status_offset: u64, status: u8, data: u32) bool {
        const mem = &b.transport.mem;
        mem.ram[@intCast(status_offset)] = status;
        mem.wrote(status_offset, 1);
        b.transport.complete(q, head, data + 1);
        return false;
    }
};

const TestDevice = struct {
    ram: queue.TestRam = .{},
    gic: Gic = .{},
    irq: u32 = 0,
    blk: Blk = undefined,
    hooked: u32 = 0,

    const base = 0x4000_0000;
    const desc = base + 0x1000;
    const avail = base + 0x2000;
    const used = base + 0x3000;

    fn create() !*TestDevice {
        const d = try std.testing.allocator.create(TestDevice);
        d.* = .{};
        d.gic.attach(0, &d.irq);
        d.gic.distWrite(0, 0x000, .b32, 1);
        d.gic.distWrite(0, 0x104, .b32, 1 << 16);
        d.gic.distWrite(0, 0x830, .b8, 1);
        d.gic.cpuWrite(0, 0x00, .b32, 1);
        d.gic.cpuWrite(0, 0x04, .b32, 0xff);
        d.blk.init(d.ram.memory(), &d.gic, 48);
        d.blk.attach(2048, false);
        d.blk.on_request = .{ .ctx = d, .f = hook };
        // What the driver sets up.
        const q = &d.blk.transport.regs.queues[0];
        q.* = .{ .num = 16, .ready = true, .desc = desc, .driver = avail, .device = used };
        d.blk.transport.regs.status = mmio.status_driver_ok;
        return d;
    }

    fn hook(ctx: *anyopaque) void {
        const d: *TestDevice = @ptrCast(@alignCast(ctx));
        d.hooked += 1;
    }

    /// Makes a request available: header at 0x8000 + 32 * head, data buffers, status byte at
    /// 0xf000 + head; notifies.
    fn submit(d: *TestDevice, head: u16, kind: u32, sector: u64, data: []const [2]u32) void {
        const m = d.ram.memory();
        const header = base + 0x8000 + 32 * @as(u64, head);
        _ = m.write(u32, header, kind);
        _ = m.write(u64, header + 8, sector);
        var i = head;
        d.ram.desc(desc, i, header, 16, queue.test_flags.next, i + 1);
        for (data) |b| {
            i += 1;
            const readable = kind == t_out or kind == t_discard or kind == t_write_zeroes;
            const flags: u16 = if (readable) queue.test_flags.next else queue.test_flags.next | queue.test_flags.write;
            d.ram.desc(desc, i, base + b[0], b[1], flags, i + 1);
        }
        i += 1;
        d.ram.desc(desc, i, base + 0xf000 + @as(u64, head), 1, queue.test_flags.write, 0);
        d.ram.offer(&d.blk.transport.regs.queues[0], head);
        Blk.notify(&d.blk, 0);
    }

    fn status(d: *TestDevice, head: u16) u8 {
        return d.ram.bytes[0xf000 + head];
    }

    /// The used ring's entry `i`: head and length.
    fn usedEntry(d: *TestDevice, i: u16) [2]u32 {
        const m = d.ram.memory();
        return .{ m.read(u32, used + 4 + 8 * @as(u64, i)).?, m.read(u32, used + 8 + 8 * @as(u64, i)).? };
    }
};

test "Blk reads, writes and flushes through the host" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const b = &d.blk;

    // A read of 4 KiB in two buffers (one crossing into the next page).
    d.submit(0, t_in, 8, &.{ .{ 0x9000, 3072 }, .{ 0xa000, 1024 } });
    try std.testing.expectEqual(1, d.hooked);
    try std.testing.expectEqual(1, b.waiting());
    const r = b.take().?;
    try std.testing.expectEqual(null, b.take());
    try std.testing.expectEqual(t_in, r.kind);
    try std.testing.expectEqual(8, r.sector);
    try std.testing.expectEqual(4096, r.len);
    try std.testing.expectEqual(2, r.n_pieces);
    try std.testing.expectEqual(0x9000, r.pieces[0].offset);
    try std.testing.expectEqual(1024, r.pieces[1].len);
    // The host fills the buffers and completes it.
    @memset(d.ram.bytes[0x9000..0xa400], 0xab);
    d.ram.bytes[0xf000] = 0xff;
    const writes = d.ram.writes;
    b.complete(r.id, s_ok);
    try std.testing.expect(d.ram.writes >= writes + 4); // two pieces, the status, the used ring
    try std.testing.expectEqual(s_ok, d.status(0));
    try std.testing.expectEqual([2]u32{ 0, 4097 }, d.usedEntry(0));
    try std.testing.expectEqual(1, d.irq & 1);
    // A second completion of the same id does nothing.
    b.complete(r.id, s_ok);
    try std.testing.expectEqual(1, d.ram.memory().read(u16, TestDevice.used + 2));

    // A write and a flush, completed out of order.
    d.submit(4, t_out, 100, &.{.{ 0x9000, 512 }});
    d.submit(8, t_flush, 0, &.{});
    const w = b.take().?;
    const f = b.take().?;
    try std.testing.expectEqual(t_out, w.kind);
    try std.testing.expectEqual(512, w.len);
    try std.testing.expectEqual(t_flush, f.kind);
    try std.testing.expectEqual(0, f.len);
    b.complete(f.id, s_ok);
    b.complete(w.id, s_ok);
    try std.testing.expectEqual([2]u32{ 8, 1 }, d.usedEntry(1));
    try std.testing.expectEqual([2]u32{ 4, 1 }, d.usedEntry(2));
}

test "Blk answers GET_ID and bad requests itself" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const b = &d.blk;

    d.submit(0, t_get_id, 0, &.{.{ 0x9000, 20 }});
    try std.testing.expectEqual(0, b.waiting());
    try std.testing.expectEqualStrings("wasm-vm", d.ram.bytes[0x9000..0x9007]);
    try std.testing.expectEqual(s_ok, d.status(0));
    try std.testing.expectEqual([2]u32{ 0, 21 }, d.usedEntry(0));

    // Another serial, as long as there is room for, and cut off after that; a snapshot has it.
    b.setSerial("wasm-vm-0123456789abcdef");
    d.submit(0, t_get_id, 0, &.{.{ 0x9000, 20 }});
    try std.testing.expectEqualStrings("wasm-vm-0123456789ab", d.ram.bytes[0x9000..0x9014]);
    b.setSerial("x");
    d.submit(0, t_get_id, 0, &.{.{ 0x9000, 20 }});
    try std.testing.expectEqualStrings("x" ++ "\x00" ** 19, d.ram.bytes[0x9000..0x9014]);

    // Past the end of the disk, not whole sectors, an unknown type.
    d.submit(4, t_in, 2047, &.{.{ 0x9000, 1024 }});
    try std.testing.expectEqual(s_ioerr, d.status(4));
    d.submit(8, t_in, 0, &.{.{ 0x9000, 100 }});
    try std.testing.expectEqual(s_ioerr, d.status(8));
    d.submit(12, 99, 0, &.{});
    try std.testing.expectEqual(s_unsupp, d.status(12));
    try std.testing.expectEqual(0, b.waiting());
    try std.testing.expectEqual(0, d.hooked);

    // Read-only disks refuse writes.
    b.attach(2048, true);
    try std.testing.expect(b.transport.backend.features & f_ro != 0);
    d.submit(0, t_out, 0, &.{.{ 0x9000, 512 }});
    try std.testing.expectEqual(s_ioerr, d.status(0));
}

test "Blk hands discards and write zeroes to the host with their range" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const b = &d.blk;
    try std.testing.expect(b.transport.backend.features & (f_discard | f_write_zeroes) == f_discard | f_write_zeroes);
    const m = d.ram.memory();
    const range = TestDevice.base + 0x9000;

    // A discard of sectors 256..767, a write zeroes (may unmap) of 1..2.
    _ = m.write(u64, range, 256);
    _ = m.write(u32, range + 8, 512);
    _ = m.write(u32, range + 12, 0);
    d.submit(0, t_discard, 0, &.{.{ 0x9000, 16 }});
    _ = m.write(u64, range + 16, 1);
    _ = m.write(u32, range + 24, 2);
    _ = m.write(u32, range + 28, zeroes_unmap);
    d.submit(4, t_write_zeroes, 0, &.{.{ 0x9010, 16 }});
    const dr = b.take().?;
    try std.testing.expectEqual(t_discard, dr.kind);
    try std.testing.expectEqual(256, dr.sector);
    try std.testing.expectEqual(512 * sector_size, dr.len);
    try std.testing.expectEqual(0, dr.n_pieces);
    const wz = b.take().?;
    try std.testing.expectEqual(t_write_zeroes, wz.kind);
    try std.testing.expectEqual(1, wz.sector);
    try std.testing.expectEqual(2 * sector_size, wz.len);
    b.complete(dr.id, s_ok);
    try std.testing.expectEqual([2]u32{ 0, 1 }, d.usedEntry(0));

    // Past the end, a discard with the unmap flag, two ranges: answered at once.
    _ = m.write(u64, range, 2000);
    _ = m.write(u32, range + 8, 100);
    d.submit(8, t_discard, 0, &.{.{ 0x9000, 16 }});
    try std.testing.expectEqual(s_ioerr, d.status(8));
    _ = m.write(u64, range, 0);
    _ = m.write(u32, range + 12, zeroes_unmap);
    d.submit(8, t_discard, 0, &.{.{ 0x9000, 16 }});
    try std.testing.expectEqual(s_unsupp, d.status(8));
    d.submit(8, t_write_zeroes, 0, &.{.{ 0x9000, 32 }});
    try std.testing.expectEqual(s_unsupp, d.status(8));
    try std.testing.expectEqual(0, b.waiting());

    // The limits in the config space; a read-only disk offers neither.
    try std.testing.expectEqual(1, Blk.config(b, 0x28));
    try std.testing.expectEqual(discard_alignment & 0xff, Blk.config(b, 0x2c));
    try std.testing.expectEqual(1, Blk.config(b, 0x38));
    b.attach(2048, true);
    try std.testing.expectEqual(0, b.transport.backend.features & (f_discard | f_write_zeroes));
}

test "Blk ignores completions from before a reset, and mirrors" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const b = &d.blk;
    d.submit(0, t_in, 0, &.{.{ 0x9000, 512 }});
    const r = b.take().?;
    const id = r.id;
    b.reset();
    d.blk.transport.regs.queues[0] = .{ .num = 16, .ready = true, .desc = TestDevice.desc, .driver = TestDevice.avail, .device = TestDevice.used };
    d.blk.transport.regs.status = mmio.status_driver_ok;
    _ = d.ram.memory().write(u16, TestDevice.avail + 2, 0);
    d.submit(0, t_in, 0, &.{.{ 0x9000, 512 }});
    b.complete(id, s_ok);
    try std.testing.expectEqual(0, d.ram.memory().read(u16, TestDevice.used + 2));
    const again = b.take().?;
    try std.testing.expect(again.id != id);
    try std.testing.expectEqual(r, again); // the same slot

    // A mirror (check mode's reference) gets the same request in the same slot and the data
    // from the other side's RAM.
    const m = try TestDevice.create();
    defer std.testing.allocator.destroy(m);
    m.blk.copyFrom(&d.blk);
    try std.testing.expect(m.blk.mirror);
    @memset(d.ram.bytes[0x9000..0x9200], 0x5a);
    b.complete(again.id, s_ok);
    m.blk.completeMirror(again.id, s_ok, &d.ram.bytes);
    try std.testing.expectEqualSlices(u8, d.ram.bytes[0x9000..0x9200], m.ram.bytes[0x9000..0x9200]);
    try std.testing.expectEqual(s_ok, m.status(0));
    try std.testing.expectEqual(1, m.ram.memory().read(u16, TestDevice.used + 2));
    // Both parse the next request into the same slot, the mirror without handing it out.
    m.ram.bytes = d.ram.bytes;
    d.submit(2, t_in, 4, &.{.{ 0x9000, 512 }});
    m.submit(2, t_in, 4, &.{.{ 0x9000, 512 }});
    try std.testing.expectEqual(0, m.blk.waiting());
    try std.testing.expectEqual(0, m.hooked);
    try std.testing.expectEqual(b.take().?.id, m.blk.find(b.requests[0].id).?.id);
}
