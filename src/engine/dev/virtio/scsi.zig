//! virtio-scsi (virtio 1.x, 5.6) on the virtio-mmio transport, with CD drives: each a target of its
//! own with one logical unit, a CD/DVD-ROM drive (SPC-3, MMC-5) that reads, whose medium the host
//! puts in and takes out while the guest runs. Linux has them as /dev/sr0 and on.
//!
//! - The control queue's requests and the commands that need no data from the medium are answered at
//!   once. A READ becomes a `blk.Request` that waits for the host as a disk's do (dev/virtio/blk.zig):
//!   `take`, then `complete`.
//! - The event queue's buffers are kept and never used: a drive tells about its medium when it's asked,
//!   as Linux does (GET EVENT STATUS NOTIFICATION, and the unit attention after a change).
//! - A change of the medium (`change`, the host's) or the guest's own eject answers the drive's reads that
//!   still wait with an error. One that the host works on ends with the old medium's data.
//! - The guest locks the drive while it uses the medium (PREVENT ALLOW MEDIUM REMOVAL). `askEject` is the
//!   button on the drive: the guest hears of it, and may eject. `change` doesn't ask.
//!
//! Commands come from the guest's programs too (SG_IO), so anything in them may be wrong: such a
//! command gets a CHECK CONDITION, and a request that isn't one a failure, or nothing.
//!
//! Check mode has a mirror, as blk.zig does: it answers the same commands, and each completion of the
//! vCPU's device is applied to it too.

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const blk = @import("blk.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Queue = queue.Queue;
const Piece = queue.Piece;

pub const device_id = 8;
/// Drives at most.
pub const max_drives = 4;
/// Reads in flight at most, of all drives.
pub const slots_max = 32;
const queue_max = 128;
/// A medium's blocks, in bytes and in the sectors that a disk counts in.
pub const block_size = 2048;
const block_sectors = block_size / blk.sector_size;

const q_control = 0;
const q_request = 2;

/// struct virtio_scsi_req_cmd: the LUN (8), an id (8), task attribute, priority and CRN, then the CDB.
const request_len = 19 + cdb_len;
const cdb_len = 32;
/// struct virtio_scsi_resp_cmd: the sense data's length, the residual count, the status qualifier,
/// the status, the response, and the sense data.
const response_len = 12 + sense_max;
const sense_max = 96;

// The response field.
const r_ok = 0;
const r_overrun = 1;
const r_bad_target = 3;
const r_busy = 5;
const r_failure = 9;
const r_function_rejected = 11;
const r_incorrect_lun = 12;

/// The SCSI status CHECK CONDITION: the sense data says what's wrong.
const check_condition = 2;

/// Sense key, additional sense code and its qualifier.
const Sense = struct {
    key: u4,
    asc: u8,
    ascq: u8 = 0,

    const none: Sense = .{ .key = 0, .asc = 0 };
    const no_medium: Sense = .{ .key = 2, .asc = 0x3a, .ascq = 1 };
    const tray_open: Sense = .{ .key = 2, .asc = 0x3a, .ascq = 2 };
    const read_error: Sense = .{ .key = 3, .asc = 0x11 };
    const invalid_command: Sense = .{ .key = 5, .asc = 0x20 };
    const out_of_range: Sense = .{ .key = 5, .asc = 0x21 };
    const invalid_field: Sense = .{ .key = 5, .asc = 0x24 };
    const no_saved_page: Sense = .{ .key = 5, .asc = 0x39 };
    const locked: Sense = .{ .key = 5, .asc = 0x53, .ascq = 2 };
    const changed: Sense = .{ .key = 6, .asc = 0x28 };

    const len = 18;

    /// Fixed-format sense data.
    fn write(s: Sense, out: *[len]u8) void {
        out.* = @splat(0);
        out[0] = 0x70;
        out[2] = s.key;
        out[7] = len - 8;
        out[12] = s.asc;
        out[13] = s.ascq;
    }
};

/// Media events of GET EVENT STATUS NOTIFICATION, as it numbers them.
const Event = enum(u8) { none = 0, eject_request = 1, new_media = 2, media_removal = 3 };

pub const Drive = struct {
    /// The medium's size in 512-byte sectors, whole blocks (0: none).
    sectors: u64 = 0,
    /// Which medium it is, the first, the next...: a read is of the one it was asked of.
    medium: u32 = 0,
    /// The tray is open: the guest ejected the medium.
    open: bool = false,
    /// The guest prevents the medium's removal.
    locked: bool = false,
    /// The next command learns that the medium changed.
    changed: bool = false,
    event: Event = .none,
    /// The guest ejected the medium, and the host doesn't know yet.
    ejected: bool = false,
    /// (Set by a load only: reads of an earlier medium wait.)
    stale: bool = false,

    fn blocks(d: *const Drive) u64 {
        return d.sectors / block_sectors;
    }

    /// Why there's no medium to use.
    fn missing(d: *const Drive) Sense {
        return if (d.open) .tray_open else .no_medium;
    }

    /// The current profile of GET CONFIGURATION: a medium that fits onto a CD is one.
    fn profile(d: *const Drive) u16 {
        return if (d.sectors == 0) 0 else if (d.blocks() <= 80 * 60 * 75) profile_cd else profile_dvd;
    }
};

const profile_cd = 0x08;
const profile_dvd = 0x10;

/// What a command comes to.
const Answer = union(enum) {
    /// GOOD, with this much of the reply buffer.
    good: usize,
    sense: Sense,
    /// `n` blocks from `block` on, which the medium has.
    read: struct { block: u64, n: u32 },
};

const Slot = struct {
    /// What the host sees (`status` isn't used).
    r: blk.Request,
    drive: u8,
    /// `Drive.medium` when it was asked.
    medium: u32,
    /// What the data buffers have more than the read fills.
    residual: u32,
    /// Where the response goes.
    n_response: u8,
    response: [response_pieces]Piece,
};

/// A response in more pieces than these isn't answered (Linux has it in one).
const response_pieces = 8;

pub const Scsi = struct {
    transport: mmio.Transport,
    drives: [max_drives]Drive = @splat(.{}),
    n_drives: u32 = 0,
    /// Check mode's reference device: reads are parsed but not handed out.
    mirror: bool = false,
    slots: [slots_max]Slot = undefined,
    /// Slots of reads waiting to be taken, oldest first.
    pending: [slots_max]u8 = undefined,
    pending_len: u32 = 0,
    /// Bumped by every reset: completions of older reads are ignored.
    generation: u32 = 0,
    on_request: ?blk.Hook = null,

    /// Sets the device up in place (the transport points back at it), without a drive.
    pub fn init(s: *Scsi, mem: queue.Memory, gic: *Gic, irq: u32) void {
        s.* = .{ .transport = .{ .backend = .{
            .ctx = s,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc,
            .n_queues = 3,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        }, .mem = mem, .gic = gic, .irq = irq } };
        for (&s.slots) |*x| x.r.state = .free;
    }

    /// Gives the device `n` empty drives.
    pub fn attach(s: *Scsi, n: u32) void {
        s.n_drives = n;
    }

    pub fn device(s: *Scsi, base: u64) Device {
        return s.transport.device(base);
    }

    pub fn reset(s: *Scsi) void {
        s.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping this
    /// device's own memory, GIC and hook; it becomes a mirror.
    pub fn copyFrom(s: *Scsi, other: *const Scsi) void {
        s.transport.regs = other.transport.regs;
        s.drives = other.drives;
        s.n_drives = other.n_drives;
        s.slots = other.slots;
        s.pending_len = 0;
        s.generation = other.generation;
        s.mirror = true;
    }

    /// Snapshots (vm/snapshot.zig): the transport, the drives, the reads in flight and the order they
    /// wait in. (Piece by piece: a type of its own would change `snapshot.layout`.)
    pub fn save(s: *const Scsi, w: *snapshot.Writer) snapshot.Error!void {
        try s.transport.save(w);
        try w.value(s.generation);
        for (s.drives[0..s.n_drives]) |d| {
            try w.value(d.sectors);
            try w.value(d.medium);
            try w.value([4]u8{ @intFromBool(d.open), @intFromBool(d.locked), @intFromBool(d.changed), @intFromEnum(d.event) });
        }
        try w.value(s.pending_len);
        try w.value(s.pending);
        var n: u32 = 0;
        for (s.slots) |x| n += @intFromBool(x.r.state != .free);
        try w.value(n);
        for (&s.slots, 0..) |*x, slot| {
            if (x.r.state == .free) continue;
            try w.value([3]u8{ @intCast(slot), x.drive, x.n_response });
            try w.value([2]u32{ x.medium, x.residual });
            try w.value(x.r);
            for (x.response) |p| try w.value([2]u64{ p.offset, p.len });
        }
    }

    /// Takes a snapshot's state (the drives have the same media). Reads the host had taken wait to be
    /// taken again, or for an error if their medium was gone already.
    pub fn load(s: *Scsi, r: *snapshot.Reader) snapshot.Error!void {
        try s.transport.load(r);
        s.generation = try r.value(u32);
        for (s.drives[0..s.n_drives]) |*d| {
            if (try r.value(u64) != d.sectors) return error.Corrupt;
            d.medium = try r.value(u32);
            const bits = try r.value([4]u8);
            for (bits[0..3]) |b| if (b > 1) return error.Corrupt;
            d.open, d.locked, d.changed = .{ bits[0] != 0, bits[1] != 0, bits[2] != 0 };
            d.event = std.enums.fromInt(Event, bits[3]) orelse return error.Corrupt;
            d.ejected = false;
            d.stale = false;
        }
        const n_pending = try r.value(u32);
        if (n_pending > slots_max) return error.Corrupt;
        s.pending = try r.value([slots_max]u8);
        for (&s.slots) |*x| x.r.state = .free;
        const n = try r.value(u32);
        if (n > slots_max) return error.Corrupt;
        for (0..n) |_| {
            const slot, const drive, const n_response = try r.value([3]u8);
            if (slot >= slots_max or s.slots[slot].r.state != .free) return error.Corrupt;
            var x: Slot = undefined;
            x.drive = drive;
            x.n_response = n_response;
            x.medium, x.residual = try r.value([2]u32);
            x.r = try r.value(blk.Request);
            for (&x.response) |*p| {
                const v = try r.value([2]u64);
                p.* = .{ .offset = v[0], .len = std.math.cast(u32, v[1]) orelse return error.Corrupt };
            }
            if (!s.sound(&x, slot)) return error.Corrupt;
            if (x.medium != s.drives[drive].medium) s.drives[drive].stale = true;
            s.slots[slot] = x;
        }
        // Every read waits exactly once: the pending ones in their order, then the taken ones.
        var waits: [slots_max]bool = @splat(false);
        for (s.pending[0..n_pending]) |slot| {
            if (slot >= slots_max or waits[slot] or s.slots[slot].r.state != .pending) return error.Corrupt;
            waits[slot] = true;
        }
        s.pending_len = n_pending;
        for (&s.slots, 0..) |*x, slot| {
            if (x.r.state == .free or waits[slot]) continue;
            if (x.r.state != .taken) return error.Corrupt;
            x.r.state = .pending;
            s.pending[s.pending_len] = @intCast(slot);
            s.pending_len += 1;
        }
    }

    /// Whether a snapshot's `x` for slot `slot` is a read that `command` makes: the host moves its data
    /// without another look.
    fn sound(s: *const Scsi, x: *const Slot, slot: u8) bool {
        const ram = s.transport.mem.ram.len;
        const q = &x.r;
        if (q.state == .free or q.kind != blk.t_in or q.id != (s.generation << 8 | slot) or q.n_pieces > blk.seg_max or
            x.drive >= s.n_drives or x.n_response > response_pieces) return false;
        if (sum(q.data(), ram) != @as(u64, q.len) or sum(x.response[0..x.n_response], ram) != @as(u64, response_len)) return false;
        const d = &s.drives[x.drive];
        if (q.len % block_size != 0 or q.sector % block_sectors != 0) return false;
        // (Of an earlier medium it's only answered, and only the host had it still.)
        if (x.medium != d.medium) return q.state == .taken;
        return q.sector <= d.sectors and q.len / blk.sector_size <= d.sectors - q.sector;
    }

    /// The length of `pieces`, null if one isn't in RAM.
    fn sum(pieces: []const Piece, ram: u64) ?u64 {
        var len: u64 = 0;
        for (pieces) |p| {
            if (p.offset > ram or p.len > ram - p.offset) return null;
            len += p.len;
        }
        return len;
    }

    /// Another medium of `sectors` 512-byte sectors (whole blocks) into drive `i`, whose tray closes, or
    /// none (0). False, and nothing changed, while the host works on one of its reads.
    pub fn change(s: *Scsi, i: u32, sectors: u64) bool {
        for (&s.slots) |*x| if (x.r.state == .taken and x.drive == i) return false;
        const d = &s.drives[i];
        // (Before the guest has a driver, the medium was there all along.)
        const running = s.transport.driverOk();
        d.* = .{
            .sectors = sectors / block_sectors * block_sectors,
            .medium = d.medium +% 1,
            .changed = running and sectors > 0,
            .event = if (!running) .none else if (sectors > 0) .new_media else .media_removal,
        };
        s.dropStale(i);
        return true;
    }

    /// The button on drive `i`: the guest hears of it at its next look for events.
    pub fn askEject(s: *Scsi, i: u32) void {
        s.drives[i].event = .eject_request;
    }

    /// Whether the guest ejected drive `i`'s medium since the last call.
    pub fn takeEjected(s: *Scsi, i: u32) bool {
        defer s.drives[i].ejected = false;
        return s.drives[i].ejected;
    }

    /// Answers the reads that wait for a medium that drive `i` has no more.
    fn dropStale(s: *Scsi, i: u32) void {
        const d = &s.drives[i];
        d.stale = false;
        for (&s.slots, 0..) |*x, slot| {
            if (x.r.state != .pending or x.drive != i or x.medium == d.medium) continue;
            s.unqueue(@intCast(slot));
            s.finish(x, if (d.sectors > 0) .changed else d.missing());
        }
    }

    /// Takes `slot` off the pending ones (a mirror's aren't there).
    fn unqueue(s: *Scsi, slot: u8) void {
        const at = std.mem.findScalar(u8, s.pending[0..s.pending_len], slot) orelse return;
        std.mem.copyForwards(u8, s.pending[at .. s.pending_len - 1], s.pending[at + 1 .. s.pending_len]);
        s.pending_len -= 1;
    }

    /// The oldest read from drive `i` waiting for the host, now taken by it, or null.
    pub fn take(s: *Scsi, i: u32) ?*blk.Request {
        if (s.drives[i].stale) s.dropStale(i);
        for (s.pending[0..s.pending_len]) |slot| {
            const x = &s.slots[slot];
            if (x.drive != i) continue;
            s.unqueue(slot);
            x.r.state = .taken;
            return &x.r;
        }
        return null;
    }

    /// Check mode: what `take` of drive `i` did, which took read `id` or none. An eject answers the
    /// reads that wait, but not the ones with the host: both devices have to tell them apart.
    pub fn takeMirror(s: *Scsi, i: u32, id: ?u32) void {
        if (s.drives[i].stale) s.dropStale(i);
        if (s.find(id orelse return)) |x| x.r.state = .taken;
    }

    /// Reads from drive `i` waiting to be taken.
    pub fn waiting(s: *const Scsi, i: u32) u32 {
        var n: u32 = 0;
        for (s.pending[0..s.pending_len]) |slot| n += @intFromBool(s.slots[slot].drive == i);
        return n;
    }

    /// The read with this id while it is in flight.
    fn find(s: *Scsi, id: u32) ?*Slot {
        const x = &s.slots[(id & 0xff) % slots_max];
        if (x.r.state == .free or x.r.id != id) return null;
        return x;
    }

    /// Finishes the read the host took with one of blk.zig's statuses: the host has put its data into
    /// the pieces in RAM. Ignored if the device was reset since.
    pub fn complete(s: *Scsi, id: u32, status: u8) void {
        const x = s.find(id) orelse return;
        if (x.r.state != .taken) return;
        s.finish(x, if (status == blk.s_ok) null else .read_error);
    }

    /// Check mode: finishes this device's copy of read `id` like `complete`, with the data copied from
    /// `source` (the vCPU's RAM, which the host wrote).
    pub fn completeMirror(s: *Scsi, id: u32, status: u8, source: []const u8) void {
        const x = s.find(id) orelse return;
        if (x.r.state != .taken) return;
        if (status == blk.s_ok) for (x.r.data()) |p| {
            const at: usize = @intCast(p.offset);
            @memcpy(s.transport.mem.ram[at..][0..p.len], source[at..][0..p.len]);
        };
        s.finish(x, if (status == blk.s_ok) null else .read_error);
    }

    /// Answers a read: done (null), or not.
    fn finish(s: *Scsi, x: *Slot, sense: ?Sense) void {
        if (sense == null) for (x.r.data()) |p| s.transport.mem.wrote(p.offset, p.len);
        x.r.state = .free;
        const len = if (sense == null) x.r.len else 0;
        s.respond(x.r.head, x.response[0..x.n_response], .{ .residual = x.residual +| (x.r.len - len), .sense = sense, .data = len });
    }

    const Response = struct {
        response: u8 = r_ok,
        residual: u32 = 0,
        sense: ?Sense = null,
        /// Bytes written into the data buffers.
        data: u32 = 0,
    };

    /// Writes the response of the request at `head` to `pieces`, and hands the chain back.
    fn respond(s: *Scsi, head: u16, pieces: []const Piece, r: Response) void {
        var out: [response_len]u8 = @splat(0);
        if (r.sense) |sense| {
            std.mem.writeInt(u32, out[0..4], Sense.len, .little);
            out[10] = check_condition;
            sense.write(out[12..][0..Sense.len]);
        }
        std.mem.writeInt(u32, out[4..8], r.residual, .little);
        out[11] = r.response;
        s.scatter(pieces, &out);
        s.transport.complete(&s.transport.regs.queues[q_request], head, response_len + r.data);
    }

    /// Writes `bytes` to `pieces` of guest RAM, which have as much room.
    fn scatter(s: *Scsi, pieces: []const Piece, bytes: []const u8) void {
        const mem = &s.transport.mem;
        var at: usize = 0;
        for (pieces) |p| {
            @memcpy(mem.ram[@intCast(p.offset)..][0..p.len], bytes[at..][0..p.len]);
            mem.wrote(p.offset, p.len);
            at += p.len;
        }
    }

    /// Reads the first `out.len` bytes that the chain has for the device. False if it has fewer.
    fn gather(s: *Scsi, chain: []const queue.Desc, out: []u8) bool {
        const mem = &s.transport.mem;
        var pieces: [request_len]Piece = undefined;
        const ps = Queue.slice(mem, chain, false, 0, out.len, &pieces) orelse return false;
        var at: usize = 0;
        for (ps) |p| {
            @memcpy(out[at..][0..p.len], mem.ram[@intCast(p.offset)..][0..p.len]);
            at += p.len;
        }
        return true;
    }

    fn config(_: *anyopaque, offset: u32) u8 {
        // struct virtio_scsi_config. (The sense and CDB sizes, which the driver may change, stay: Linux
        // writes these ones.)
        var c: [36]u8 = @splat(0);
        std.mem.writeInt(u32, c[0..4], 1, .little); // num_queues
        std.mem.writeInt(u32, c[4..8], blk.seg_max, .little);
        std.mem.writeInt(u32, c[8..12], 0xffff, .little); // max_sectors
        std.mem.writeInt(u32, c[12..16], slots_max / 2, .little); // cmd_per_lun
        std.mem.writeInt(u32, c[16..20], 16, .little); // event_info_size
        std.mem.writeInt(u32, c[20..24], sense_max, .little);
        std.mem.writeInt(u32, c[24..28], cdb_len, .little);
        std.mem.writeInt(u16, c[30..32], max_drives - 1, .little); // max_target
        return if (offset < c.len) c[offset] else 0;
    }

    fn resetBackend(ctx: *anyopaque) void {
        const s: *Scsi = @ptrCast(@alignCast(ctx));
        for (&s.slots) |*x| x.r.state = .free;
        s.pending_len = 0;
        s.generation +%= 1;
        for (&s.drives) |*d| {
            d.locked = false;
            d.changed = false;
            d.event = .none;
            d.stale = false;
        }
    }

    fn notify(ctx: *anyopaque, index: u32) void {
        const s: *Scsi = @ptrCast(@alignCast(ctx));
        const t = &s.transport;
        const q = t.queueOf(index) orelse return;
        var told = false;
        switch (index) {
            q_control => while (q.pop(&t.mem)) |head| s.control(q, head),
            q_request => while (q.pop(&t.mem)) |head| {
                if (s.command(q, head)) told = true;
            },
            else => {},
        }
        if (told and !s.mirror) if (s.on_request) |h| h.f(h.ctx);
    }

    const Lun = enum { ok, no_target, no_lun };

    /// Whether the LUN field `lun` of a request names a drive, whose number goes to `drive`.
    fn select(s: *const Scsi, lun: *const [8]u8, drive: *u8) Lun {
        // 1, the target, then the logical unit: 0, in either form.
        if (lun[0] != 1 or lun[1] >= s.n_drives) return .no_target;
        if (lun[2] & 0xbf != 0 or lun[3] != 0) return .no_lun;
        drive.* = lun[1];
        return .ok;
    }

    /// A control request. Nothing runs that could be aborted, but for the reads with the host, which it
    /// finishes: the driver waits for those.
    fn control(s: *Scsi, q: *Queue, head: u16) void {
        const mem = &s.transport.mem;
        var descs: [8]queue.Desc = undefined;
        const chain = q.walk(mem, head, &descs) catch return s.transport.complete(q, head, 0);
        var head_bytes: [4]u8 = undefined;
        if (!s.gather(chain, &head_bytes)) return s.transport.complete(q, head, 0);
        var out: [5]u8 = @splat(0);
        var len: usize = 1;
        switch (std.mem.readInt(u32, &head_bytes, .little)) {
            0 => { // task management: type, subtype, LUN, id
                var request: [24]u8 = undefined;
                var drive: u8 = 0;
                out[0] = if (!s.gather(chain, &request)) r_failure else switch (s.select(request[8..16], &drive)) {
                    .no_target => r_bad_target,
                    .no_lun => r_incorrect_lun,
                    .ok => for (&s.slots) |*x| {
                        if (x.r.state != .free and x.drive == drive) break r_function_rejected;
                    } else r_ok,
                };
            },
            1, 2 => len = 5, // asynchronous notifications: none to report (event_actual 0)
            else => out[0] = r_failure,
        }
        var pieces: [5]Piece = undefined;
        const ps = Queue.slice(mem, chain, true, 0, len, &pieces) orelse return s.transport.complete(q, head, 0);
        s.scatter(ps, out[0..len]);
        s.transport.complete(q, head, @intCast(len));
    }

    /// Carries out the command at `head`, or makes a read of it; whether the host has to hear of it.
    fn command(s: *Scsi, q: *Queue, head: u16) bool {
        const t = &s.transport;
        const mem = &t.mem;
        var descs: [blk.seg_max + 2 + response_pieces]queue.Desc = undefined;
        const chain = q.walk(mem, head, &descs) catch {
            // Nothing sensible to answer: give it back untouched.
            t.complete(q, head, 0);
            return false;
        };
        var room: u64 = 0;
        for (chain) |d| room += if (d.write) d.len else 0;
        var response: [response_pieces]Piece = undefined;
        const rp = Queue.slice(mem, chain, true, 0, response_len, &response) orelse {
            t.complete(q, head, 0);
            return false;
        };
        room -= response_len;
        const left = std.math.lossyCast(u32, room);
        var request: [request_len]u8 = undefined;
        if (!s.gather(chain, &request)) {
            s.respond(head, rp, .{ .response = r_failure, .residual = left });
            return false;
        }
        var drive: u8 = 0;
        if (s.select(request[0..8], &drive) != .ok) {
            s.respond(head, rp, .{ .response = r_bad_target, .residual = left });
            return false;
        }
        const d = &s.drives[drive];
        var reply: [reply_max]u8 = @splat(0);
        var pieces: [blk.seg_max]Piece = undefined;
        const had = d.medium;
        switch (execute(d, drive, request[19..], &reply)) {
            .sense => |sense| s.respond(head, rp, .{ .sense = sense, .residual = left }),
            .good => |n| {
                const len: u32 = @intCast(@min(n, room));
                const ps = Queue.slice(mem, chain, true, response_len, len, &pieces) orelse {
                    s.respond(head, rp, .{ .response = r_failure, .residual = left });
                    return false;
                };
                s.scatter(ps, reply[0..len]);
                s.respond(head, rp, .{ .residual = left - len, .data = len });
            },
            .read => |read| {
                const len = @as(u64, read.n) * block_size;
                if (len > room) {
                    s.respond(head, rp, .{ .response = r_overrun, .residual = left });
                    return false;
                }
                const slot = for (&s.slots, 0..) |*x, i| {
                    if (x.r.state == .free) break i;
                } else {
                    s.respond(head, rp, .{ .response = r_busy, .residual = left });
                    return false;
                };
                const x = &s.slots[slot];
                const ps = Queue.slice(mem, chain, true, response_len, len, &x.r.pieces) orelse {
                    s.respond(head, rp, .{ .response = r_failure, .residual = left });
                    return false;
                };
                x.r.id = s.generation << 8 | @as(u32, @intCast(slot));
                x.r.kind = blk.t_in;
                x.r.sector = read.block * block_sectors;
                x.r.len = @intCast(len);
                x.r.n_pieces = @intCast(ps.len);
                x.r.head = head;
                x.r.state = .pending;
                x.r.status = 0;
                x.drive = drive;
                x.medium = d.medium;
                x.residual = left - x.r.len;
                x.response = @splat(.{ .offset = 0, .len = 0 });
                @memcpy(x.response[0..rp.len], rp);
                x.n_response = @intCast(rp.len);
                if (s.mirror) return false;
                s.pending[s.pending_len] = @intCast(slot);
                s.pending_len += 1;
                return true;
            },
        }
        if (d.medium == had) return false;
        // The guest ejected it.
        s.dropStale(drive);
        return true;
    }
};

/// The longest reply to a command.
const reply_max = 128;

/// The SCSI command `cdb` to drive `d`, its number `n`. `out` is all zeros, for the reply.
fn execute(d: *Drive, n: u8, cdb: *const [cdb_len]u8, out: *[reply_max]u8) Answer {
    // Up to so much of a reply the command wants (its allocation length).
    const short = std.mem.readInt(u16, cdb[7..9], .big);
    switch (cdb[0]) {
        // INQUIRY
        0x12 => return inquiry(n, cdb, out),
        // REPORT LUNS: the only one
        0xa0 => {
            std.mem.writeInt(u32, out[0..4], 8, .big);
            return good(16, std.mem.readInt(u32, cdb[6..10], .big));
        },
        // REQUEST SENSE: what no command told yet (each one has its own with it)
        0x03 => {
            const s: Sense = if (d.changed) .changed else .none;
            d.changed = false;
            s.write(out[0..Sense.len]);
            return good(Sense.len, cdb[4]);
        },
        // GET EVENT STATUS NOTIFICATION
        0x4a => return events(d, cdb, short, out),
        // GET CONFIGURATION
        0x46 => return configuration(d, cdb, short, out),
        else => {},
    }
    if (d.changed) {
        d.changed = false;
        return .{ .sense = .changed };
    }
    switch (cdb[0]) {
        // TEST UNIT READY
        0x00 => return if (d.sectors == 0) .{ .sense = d.missing() } else .{ .good = 0 },
        // START STOP UNIT: the tray (with a power condition or without LoEj, nothing to do)
        0x1b => {
            if (cdb[4] & 0xf2 != 2) return .{ .good = 0 };
            if (cdb[4] & 1 != 0) {
                d.open = false;
                return .{ .good = 0 };
            }
            if (d.locked and !d.open) return .{ .sense = .locked };
            if (d.sectors > 0) {
                d.sectors = 0;
                d.medium +%= 1;
                d.ejected = true;
                d.event = .media_removal;
            }
            d.open = true;
            return .{ .good = 0 };
        },
        // PREVENT ALLOW MEDIUM REMOVAL
        0x1e => {
            d.locked = cdb[4] & 1 != 0;
            return .{ .good = 0 };
        },
        // MODE SENSE (6), (10)
        0x1a => return modes(d, cdb, 4, cdb[4], out),
        0x5a => return modes(d, cdb, 8, short, out),
        // What's left is about the medium.
        0x25, 0x28, 0xa8, 0x43, 0x51 => if (d.sectors == 0) return .{ .sense = d.missing() },
        else => return .{ .sense = .invalid_command },
    }
    switch (cdb[0]) {
        // READ CAPACITY (10)
        0x25 => {
            std.mem.writeInt(u32, out[0..4], std.math.lossyCast(u32, d.blocks() - 1), .big);
            std.mem.writeInt(u32, out[4..8], block_size, .big);
            return .{ .good = 8 };
        },
        // READ (10), (12)
        0x28, 0xa8 => {
            const block: u64 = std.mem.readInt(u32, cdb[2..6], .big);
            const count: u32 = if (cdb[0] == 0x28) short else std.mem.readInt(u32, cdb[6..10], .big);
            if (block > d.blocks() or count > d.blocks() - block) return .{ .sense = .out_of_range };
            // (A request's length fits a u32.)
            if (count > std.math.maxInt(u32) / block_size) return .{ .sense = .invalid_field };
            return if (count == 0) .{ .good = 0 } else .{ .read = .{ .block = block, .n = count } };
        },
        // READ TOC/PMA/ATIP
        0x43 => return contents(d, cdb, short, out),
        // READ DISC INFORMATION: one finished session with one track
        0x51 => {
            if (cdb[1] & 7 != 0) return .{ .sense = .invalid_field };
            out[1] = 32;
            out[2..7].* = .{ 0x0e, 1, 1, 1, 1 };
            out[7] = 0x20; // for any use
            return good(34, short);
        },
        else => unreachable,
    }
}

fn good(len: usize, wanted: u32) Answer {
    return .{ .good = @min(len, wanted) };
}

fn inquiry(n: u8, cdb: *const [cdb_len]u8, out: *[reply_max]u8) Answer {
    const wanted = std.mem.readInt(u16, cdb[3..5], .big);
    out[0] = 5; // a CD/DVD device
    const serial = [_]u8{ 'w', 'a', 's', 'm', '-', 'v', 'm', '-', 's', 'r', '0' + n };
    if (cdb[1] & 1 == 0) {
        if (cdb[2] != 0) return .{ .sense = .invalid_field };
        out[1] = 0x80; // with removable media
        out[2] = 5; // SPC-3
        out[3] = 2;
        out[4] = 36 - 5;
        out[7] = 2; // command queueing
        out[8..36].* = ("wasm-vm " ++ "CD-ROM          " ++ "1.0 ").*;
        return good(36, wanted);
    }
    // Vital product data.
    out[1] = cdb[2];
    switch (cdb[2]) {
        0x00 => {
            out[3] = 3;
            out[4..7].* = .{ 0x00, 0x80, 0x83 };
            return good(7, wanted);
        },
        0x80 => {
            out[3] = serial.len;
            out[4..][0..serial.len].* = serial;
            return good(4 + serial.len, wanted);
        },
        // The device's name: vendor and serial number.
        0x83 => {
            const id = "wasm-vm ".* ++ serial;
            out[3] = 4 + id.len;
            out[4..8].* = .{ 2, 1, 0, id.len };
            out[8..][0..id.len].* = id;
            return good(8 + id.len, wanted);
        },
        else => return .{ .sense = .invalid_field },
    }
}

fn events(d: *Drive, cdb: *const [cdb_len]u8, wanted: u32, out: *[reply_max]u8) Answer {
    const media = 4;
    if (cdb[1] & 1 == 0) return .{ .sense = .invalid_field }; // (only to be polled)
    out[3] = 1 << media; // what there is
    if (cdb[4] & 1 << media == 0) {
        out[1] = 2;
        out[2] = 0x80; // none of those asked for
        return good(4, wanted);
    }
    out[1] = 6;
    out[2] = media;
    out[4] = @intFromEnum(d.event);
    out[5] = @as(u8, @intFromBool(d.open)) | @as(u8, @intFromBool(d.sectors > 0)) << 1;
    if (wanted > 4) d.event = .none;
    return good(8, wanted);
}

fn configuration(d: *const Drive, cdb: *const [cdb_len]u8, wanted: u32, out: *[reply_max]u8) Answer {
    const profile = d.profile();
    const cd = profile == profile_cd;
    const dvd = profile == profile_dvd;
    const Feature = struct { code: u16, version: u8 = 0, persistent: bool = false, current: bool, data: []const u8 };
    const tray = 0x29; // it can lock, eject, and has a tray
    for ([_]Feature{
        .{ .code = 0x00, .persistent = true, .current = true, .data = &.{ 0, profile_dvd, @intFromBool(dvd), 0, 0, profile_cd, @intFromBool(cd), 0 } },
        .{ .code = 0x01, .version = 2, .persistent = true, .current = true, .data = &.{ 0, 0, 0, 1, 1, 0, 0, 0 } }, // core: SCSI
        .{ .code = 0x03, .version = 2, .persistent = true, .current = true, .data = &.{ tray, 0, 0, 0 } },
        .{ .code = 0x10, .current = profile != 0, .data = &.{ 0, 0, block_size >> 8, 0, 0, 16, 0, 0 } }, // random reads
        .{ .code = 0x1e, .current = cd, .data = &.{ 0, 0, 0, 0 } }, // CD
        .{ .code = 0x1f, .current = dvd, .data = &.{ 0, 0, 0, 0 } }, // DVD
    }, 0..) |f, i| {
        if (i == 0) {
            std.mem.writeInt(u16, out[6..8], profile, .big);
            std.mem.writeInt(u32, out[0..4], 4, .big);
        }
        const first = std.mem.readInt(u16, cdb[2..4], .big);
        if (switch (cdb[1] & 3) {
            0 => f.code < first,
            1 => f.code < first or !f.current,
            2 => f.code != first,
            else => return .{ .sense = .invalid_field },
        }) continue;
        const at = 4 + std.mem.readInt(u32, out[0..4], .big);
        std.mem.writeInt(u16, out[at..][0..2], f.code, .big);
        out[at + 2] = f.version << 2 | @as(u8, @intFromBool(f.persistent)) << 1 | @intFromBool(f.current);
        out[at + 3] = @intCast(f.data.len);
        @memcpy(out[at + 4 ..][0..f.data.len], f.data);
        std.mem.writeInt(u32, out[0..4], @intCast(at + f.data.len), .big);
    }
    return good(4 + std.mem.readInt(u32, out[0..4], .big), wanted);
}

/// MODE SENSE, whose reply starts with `header` bytes.
fn modes(d: *const Drive, cdb: *const [cdb_len]u8, header: usize, wanted: u32, out: *[reply_max]u8) Answer {
    if (cdb[2] >> 6 == 3) return .{ .sense = .no_saved_page };
    const page = cdb[2] & 0x3f;
    // (What could be changed: nothing.)
    const changeable = cdb[2] >> 6 == 1;
    var end = header;
    if (page == 0x01 or page == 0x3f) { // read error recovery
        out[end..][0..2].* = .{ 0x01, 10 };
        end += 12;
    }
    if (page == 0x2a or page == 0x3f) { // capabilities
        out[end..][0..2].* = .{ 0x2a, 18 };
        if (!changeable) {
            const speed = 50 * 176; // (kB/s)
            out[end + 2] = 0x3b; // reads CD-R, CD-RW, DVD-ROM, DVD-R and DVD-RAM
            out[end + 4] = 0x70; // mode 2, form 1 and 2, several sessions
            out[end + 6] = 0x29 | @as(u8, @intFromBool(d.locked)) << 1; // locks, ejects, has a tray
            std.mem.writeInt(u16, out[end + 8 ..][0..2], speed, .big);
            std.mem.writeInt(u16, out[end + 12 ..][0..2], 2048, .big); // buffer, KiB
            std.mem.writeInt(u16, out[end + 14 ..][0..2], speed, .big);
        }
        end += 20;
    }
    if (end == header) return .{ .sense = .invalid_field };
    if (header == 4) out[0] = @intCast(end - 1) else std.mem.writeInt(u16, out[0..2], @intCast(end - 2), .big);
    return good(end, wanted);
}

/// READ TOC/PMA/ATIP: the table of contents of a medium with one data track, or its sessions.
fn contents(d: *const Drive, cdb: *const [cdb_len]u8, wanted: u32, out: *[reply_max]u8) Answer {
    const lead_out = 0xaa;
    const Entry = struct {
        fn write(e: *[8]u8, track: u8, block: u64, minutes: bool) void {
            e.* = .{ 0, 0x14, track, 0, 0, 0, 0, 0 }; // a data track
            if (minutes) {
                const at = block + 150;
                e[5] = std.math.lossyCast(u8, at / (60 * 75));
                e[6] = @intCast(at / 75 % 60);
                e[7] = @intCast(at % 75);
            } else std.mem.writeInt(u32, e[4..8], std.math.lossyCast(u32, block), .big);
        }
    };
    const minutes = cdb[1] & 2 != 0;
    out[2] = 1;
    out[3] = 1;
    var end: usize = 4;
    // (Drives from before had the format in the control byte.)
    switch (if (cdb[2] & 0xf != 0) cdb[2] & 0xf else cdb[9] >> 6) {
        0 => {
            if (cdb[6] > 1 and cdb[6] != lead_out) return .{ .sense = .invalid_field };
            if (cdb[6] <= 1) {
                Entry.write(out[end..][0..8], 1, 0, minutes);
                end += 8;
            }
            Entry.write(out[end..][0..8], lead_out, d.blocks(), minutes);
            end += 8;
        },
        1 => {
            Entry.write(out[end..][0..8], 1, 0, minutes);
            end += 8;
        },
        else => return .{ .sense = .invalid_field },
    }
    std.mem.writeInt(u16, out[0..2], @intCast(end - 2), .big);
    return good(end, wanted);
}

/// Tests: the request for `n` blocks from `block` on of drive `drive`.
pub fn testRead(drive: u8, block: u32, n: u16) [request_len]u8 {
    var cdb: [10]u8 = @splat(0);
    cdb[0] = 0x28;
    std.mem.writeInt(u32, cdb[2..6], block, .big);
    std.mem.writeInt(u16, cdb[7..9], n, .big);
    return testRequest(drive, &cdb);
}

pub fn testRequest(drive: u8, cdb: []const u8) [request_len]u8 {
    var r: [request_len]u8 = @splat(0);
    r[0..3].* = .{ 1, drive, 0x40 };
    @memcpy(r[19..][0..cdb.len], cdb);
    return r;
}

const TestDevice = struct {
    ram: queue.TestRam = .{},
    gic: Gic = .{},
    irq: u32 = 0,
    scsi: Scsi = undefined,
    hooked: u32 = 0,
    head: u16 = 0,

    const base = 0x4000_0000;
    const desc = base + 0x1000;
    const request = 0x5000;
    const response = 0x6000;
    const data = 0x8000;

    /// A device with two drives, a CD of 1000 blocks in the first.
    fn create() !*TestDevice {
        const d = try std.testing.allocator.create(TestDevice);
        d.* = .{};
        d.gic.attach(0, &d.irq);
        d.scsi.init(d.ram.memory(), &d.gic, 48);
        d.scsi.attach(2);
        d.scsi.on_request = .{ .ctx = d, .f = hook };
        try std.testing.expect(d.scsi.change(0, 4000));
        d.start();
        return d;
    }

    /// What the driver sets up.
    fn start(d: *TestDevice) void {
        for (0..3) |i| {
            const at = base + 0x1000 * @as(u64, @intCast(i));
            d.scsi.transport.regs.queues[i] = .{ .num = 16, .ready = true, .desc = desc, .driver = at + 0x9000, .device = at + 0xc000 };
        }
        d.scsi.transport.regs.status = mmio.status_driver_ok;
    }

    fn hook(ctx: *anyopaque) void {
        const d: *TestDevice = @ptrCast(@alignCast(ctx));
        d.hooked += 1;
    }

    /// Makes a request available on queue `q`: `out`, then the response and `room` bytes of data in one
    /// buffer (at 0x6000 + 0x800 * n).
    fn submit(d: *TestDevice, q: u32, n: u16, out: []const u8, room: u32) void {
        const at: u32 = request + 0x100 * @as(u32, n);
        @memcpy(d.ram.bytes[at..][0..out.len], out);
        const head = 2 * n;
        d.ram.desc(desc, head, base + at, @intCast(out.len), queue.test_flags.next, head + 1);
        d.ram.desc(desc, head + 1, base + response + 0x800 * @as(u64, n), room, queue.test_flags.write, 0);
        d.ram.offer(&d.scsi.transport.regs.queues[q], head);
        Scsi.notify(&d.scsi, q);
    }

    const Reply = struct {
        sense: ?[3]u8,
        response: u8,
        residual: u32,
        data: []const u8,
    };

    /// The response of request `n`, which had `room` for data: its last one in the used ring. (An eject
    /// answers the reads that wait after itself.)
    fn reply(d: *TestDevice, n: u16, room: u32) !Reply {
        const m = d.ram.memory();
        const q = &d.scsi.transport.regs.queues[q_request];
        var entry: u64 = undefined;
        for (1..4) |back| {
            if (back > q.used_idx) return error.TestUnexpectedResult;
            entry = q.device + 4 + 8 * ((q.used_idx - back) % 16);
            if (m.read(u32, entry).? == 2 * n) break;
        } else return error.TestUnexpectedResult;
        const written = m.read(u32, entry + 4).?;
        const b = d.ram.bytes[response + 0x800 * @as(usize, n) ..];
        const residual = std.mem.readInt(u32, b[4..8], .little);
        if (b[11] == r_ok) try std.testing.expectEqual(room, residual + written - response_len);
        const sensed = b[10] == check_condition;
        try std.testing.expectEqual(@as(u32, if (sensed) Sense.len else 0), std.mem.readInt(u32, b[0..4], .little));
        return .{ .sense = if (sensed) .{ b[12 + 2], b[12 + 12], b[12 + 13] } else null, .response = b[11], .residual = residual, .data = b[response_len..written] };
    }

    /// The answer to `cdb` from drive `drive`, with room for 0x400 bytes.
    fn ask(d: *TestDevice, drive: u8, cdb: []const u8) !Reply {
        d.submit(q_request, 0, &testRequest(drive, cdb), response_len + 0x400);
        return d.reply(0, 0x400);
    }

    fn good(d: *TestDevice, cdb: []const u8, data_wanted: []const u8) !void {
        const r = try d.ask(0, cdb);
        try std.testing.expectEqual(null, r.sense);
        try std.testing.expectEqual(r_ok, r.response);
        try std.testing.expectEqualSlices(u8, data_wanted, r.data);
    }

    fn fails(d: *TestDevice, drive: u8, cdb: []const u8, s: Sense) !void {
        try std.testing.expectEqual([3]u8{ s.key, s.asc, s.ascq }, (try d.ask(drive, cdb)).sense);
    }
};

const test_unit_ready = [_]u8{ 0, 0, 0, 0, 0, 0 };
const get_event = [_]u8{ 0x4a, 1, 0, 0, 0x10, 0, 0, 0, 8, 0 };
const eject = [_]u8{ 0x1b, 0, 0, 0, 2, 0 };
const close = [_]u8{ 0x1b, 0, 0, 0, 3, 0 };

test "Scsi: what the drive says about itself and its medium" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    try d.good(&test_unit_ready, "");
    const r = try d.ask(0, &.{ 0x12, 0, 0, 0, 36, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 5, 0x80, 5, 2, 31 }, r.data[0..5]);
    try std.testing.expectEqualStrings("wasm-vm CD-ROM          1.0 ", r.data[8..36]);
    try std.testing.expectEqual(0x400 - 36, r.residual);
    try d.good(&.{ 0x12, 0, 0, 0, 5, 0 }, &.{ 5, 0x80, 5, 2, 31 });
    try d.good(&.{ 0x12, 1, 0, 0, 255, 0 }, &.{ 5, 0, 0, 3, 0, 0x80, 0x83 });
    try d.good(&.{ 0x12, 1, 0x80, 0, 255, 0 }, "\x05\x80\x00\x0bwasm-vm-sr0");
    try d.good(&.{ 0x12, 1, 0x83, 0, 255, 0 }, "\x05\x83\x00\x17\x02\x01\x00\x13wasm-vm wasm-vm-sr0");
    try d.fails(0, &.{ 0x12, 1, 0xb0, 0, 255, 0 }, .invalid_field);
    try d.fails(0, &.{ 0x12, 0, 1, 0, 255, 0 }, .invalid_field);
    try d.good(&.{ 0xa0, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0, 0 }, &(.{ 0, 0, 0, 8 } ++ .{0} ** 12));
    try d.good(&.{ 3, 0, 0, 0, 18, 0 }, &(.{0x70} ++ .{0} ** 6 ++ .{10} ++ .{0} ** 10));
    try d.good(&.{ 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &.{ 0, 0, 0x03, 0xe7, 0, 0, 8, 0 });
    // The table of contents, by blocks and by minutes; the sessions.
    try d.good(&.{ 0x43, 0, 0, 0, 0, 0, 0, 0, 100, 0 }, &.{ 0, 18, 1, 1, 0, 0x14, 1, 0, 0, 0, 0, 0, 0, 0x14, 0xaa, 0, 0, 0, 0x03, 0xe8 });
    try d.good(&.{ 0x43, 2, 0, 0, 0, 0, 0xaa, 0, 100, 0 }, &.{ 0, 10, 1, 1, 0, 0x14, 0xaa, 0, 0, 0, 15, 25 });
    try d.good(&.{ 0x43, 0, 1, 0, 0, 0, 0, 0, 100, 0 }, &.{ 0, 10, 1, 1, 0, 0x14, 1, 0, 0, 0, 0, 0 });
    try d.good(&.{ 0x43, 0, 0, 0, 0, 0, 0, 0, 100, 0x40 }, &.{ 0, 10, 1, 1, 0, 0x14, 1, 0, 0, 0, 0, 0 });
    try d.fails(0, &.{ 0x43, 0, 0, 0, 0, 0, 2, 0, 100, 0 }, .invalid_field);
    try d.fails(0, &.{ 0x43, 0, 5, 0, 0, 0, 0, 0, 100, 0 }, .invalid_field);
    try std.testing.expectEqual(34, (try d.ask(0, &.{ 0x51, 0, 0, 0, 0, 0, 0, 0, 34, 0 })).data.len);
    // The profile: a CD; the features there are now.
    const f = try d.ask(0, &.{ 0x46, 1, 0, 0, 0, 0, 0, 1, 0, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 56, 0, 0, 0, 8, 0, 0, 3, 8, 0, 0x10, 0, 0, 0, 8, 1, 0, 0, 1 }, f.data[0..22]);
    try std.testing.expectEqual(60, f.data.len);
    try d.good(&.{ 0x46, 2, 0, 3, 0, 0, 0, 1, 0, 0 }, &.{ 0, 0, 0, 12, 0, 0, 0, 8, 0, 3, 0x0b, 4, 0x29, 0, 0, 0 });
    try d.fails(0, &.{ 0x46, 3, 0, 0, 0, 0, 0, 1, 0, 0 }, .invalid_field);
    // The capabilities, in both forms; what can be changed; every page.
    const c = try d.ask(0, &.{ 0x1a, 0, 0x2a, 0, 255, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 23, 0, 0, 0, 0x2a, 18, 0x3b, 0, 0x70, 0, 0x29 }, c.data[0..11]);
    try std.testing.expectEqual(24, c.data.len);
    try d.good(&(.{ 0x5a, 0, 0x6a } ++ .{0} ** 4 ++ .{ 0, 100, 0 }), &(.{ 0, 26, 0, 0, 0, 0, 0, 0, 0x2a, 18 } ++ .{0} ** 18));
    try std.testing.expectEqual(36, (try d.ask(0, &.{ 0x1a, 0, 0x3f, 0, 255, 0 })).data.len);
    try d.fails(0, &.{ 0x1a, 0, 0x08, 0, 255, 0 }, .invalid_field);
    try d.fails(0, &.{ 0x1a, 0, 0xea, 0, 255, 0 }, .no_saved_page);
    // Writes, and what isn't a command.
    for ([_]u8{ 0x2a, 0xaa, 0x04, 0x55, 0xbe, 0xff }) |op| try d.fails(0, &.{op}, .invalid_command);
    // The empty drive; a DVD.
    for ([_]u8{ 0, 0x25, 0x28, 0xa8, 0x43, 0x51 }) |op| try d.fails(1, &.{op}, .no_medium);
    try std.testing.expect(d.scsi.change(1, 4 << 21));
    try d.fails(1, &test_unit_ready, .changed);
    const dvd = try d.ask(1, &.{ 0x46, 2, 0, 0x1f, 0, 0, 0, 0, 100, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 12, 0, 0, 0, 0x10, 0, 0x1f, 1, 4, 0, 0, 0, 0 }, dvd.data);
}

test "Scsi: reads go through the host" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const s = &d.scsi;
    d.submit(q_request, 0, &testRead(0, 998, 1), response_len + 2048 + 100);
    try std.testing.expectEqual(1, d.hooked);
    try std.testing.expectEqual(1, s.waiting(0));
    try std.testing.expectEqual(0, s.waiting(1));
    try std.testing.expectEqual(null, s.take(1));
    const r = s.take(0).?;
    try std.testing.expectEqual(null, s.take(0));
    try std.testing.expectEqual(blk.t_in, r.kind);
    try std.testing.expectEqual(998 * 4, r.sector);
    try std.testing.expectEqual(2048, r.len);
    try std.testing.expectEqual(1, r.n_pieces);
    try std.testing.expectEqual(TestDevice.response + response_len, r.pieces[0].offset);
    @memset(d.ram.bytes[TestDevice.response + response_len ..][0..2048], 0xab);
    s.complete(r.id, blk.s_ok);
    const done = try d.reply(0, 2148);
    try std.testing.expectEqual(null, done.sense);
    try std.testing.expect(std.mem.allEqual(u8, done.data, 0xab) and done.data.len == 2048);
    try std.testing.expectEqual(100, done.residual);
    s.complete(r.id, blk.s_ioerr); // (finished already)
    // READ (12), which the host can't do.
    d.submit(q_request, 0, &testRequest(0, &.{ 0xa8, 0, 0, 0, 0, 5, 0, 0, 0, 1, 0, 0 }), response_len + 2048);
    s.complete(s.take(0).?.id, blk.s_ioerr);
    try std.testing.expectEqual([3]u8{ 3, 0x11, 0 }, (try d.reply(0, 2048)).sense);
    // None at all, too many, from outside, for a buffer that's too short.
    try d.good(&.{ 0x28, 0, 0, 0, 0x03, 0xe8, 0, 0, 0, 0 }, "");
    try d.fails(0, &.{ 0x28, 0, 0, 0, 0x03, 0xe8, 0, 0, 1, 0 }, .out_of_range);
    try d.fails(0, &.{ 0x28, 0, 0xff, 0xff, 0xff, 0xff, 0, 0xff, 0xff, 0 }, .out_of_range);
    try d.fails(0, &.{ 0xa8, 0, 0, 0, 0, 1, 0xff, 0xff, 0xff, 0xff, 0, 0 }, .out_of_range);
    try std.testing.expectEqual(r_overrun, (try d.ask(0, &.{ 0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0 })).response);
    // No such drive, no such unit.
    try std.testing.expectEqual(r_bad_target, (try d.ask(2, &test_unit_ready)).response);
    var other = testRequest(0, &test_unit_ready);
    other[3] = 1;
    d.submit(q_request, 0, &other, response_len);
    try std.testing.expectEqual(r_bad_target, (try d.reply(0, 0)).response);
    // Too little for a request or for a response.
    d.submit(q_request, 0, other[0..20], response_len);
    try std.testing.expectEqual(r_failure, (try d.reply(0, 0)).response);
    const q = &s.transport.regs.queues[q_request];
    const used = q.used_idx;
    d.submit(q_request, 0, &other, response_len - 1);
    try std.testing.expectEqual(used + 1, q.used_idx);
    // A driver that resets the device: the read is gone.
    d.submit(q_request, 0, &testRead(0, 0, 1), response_len + 2048);
    const lost = s.take(0).?.id;
    s.reset();
    s.complete(lost, blk.s_ok);
    try std.testing.expectEqual(0, q.used_idx);
    try std.testing.expectEqual(4000, s.drives[0].sectors);
}

test "Scsi: the medium goes and comes" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const s = &d.scsi;
    const drive = &s.drives[0];
    try d.good(&get_event, &.{ 0, 6, 4, 0x10, 0, 2, 0, 0 });
    // The guest uses it: it can't eject it itself, and is asked to.
    try d.good(&.{ 0x1e, 0, 0, 0, 1, 0 }, "");
    try std.testing.expect(drive.locked);
    try d.fails(0, &eject, .locked);
    s.askEject(0);
    try d.good(&.{ 0x4a, 1, 0, 0, 0x10, 0, 0, 0, 4, 0 }, &.{ 0, 6, 4, 0x10 });
    try d.good(&get_event, &.{ 0, 6, 4, 0x10, 1, 2, 0, 0 });
    try d.good(&get_event, &.{ 0, 6, 4, 0x10, 0, 2, 0, 0 });
    // It lets go of it, and ejects it: the host hears of it, once.
    try d.good(&.{ 0x1e, 0, 0, 0, 0, 0 }, "");
    try std.testing.expect(!s.takeEjected(0));
    d.hooked = 0;
    try d.good(&eject, "");
    try std.testing.expectEqual(1, d.hooked);
    try std.testing.expect(s.takeEjected(0));
    try std.testing.expect(!s.takeEjected(0));
    try d.fails(0, &test_unit_ready, .tray_open);
    try d.good(&get_event, &.{ 0, 6, 4, 0x10, 3, 1, 0, 0 });
    try d.good(&close, "");
    try d.fails(0, &test_unit_ready, .no_medium);
    try d.good(&eject, "");
    try std.testing.expect(!s.takeEjected(0));
    // Another one, which closes the tray: the first command says so, but for those that ask anyway.
    try std.testing.expect(s.change(0, 8));
    try std.testing.expectEqual(5, (try d.ask(0, &.{ 0x12, 0, 0, 0, 36, 0 })).data[0]);
    try d.good(&get_event, &.{ 0, 6, 4, 0x10, 2, 2, 0, 0 });
    try d.fails(0, &test_unit_ready, .changed);
    try d.good(&test_unit_ready, "");
    try d.good(&.{ 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &.{ 0, 0, 0, 1, 0, 0, 8, 0 });
    // REQUEST SENSE tells it too. No events of any other kind, and none without a question.
    try std.testing.expect(s.change(0, 4000));
    try std.testing.expectEqual(0x28, (try d.ask(0, &.{ 3, 0, 0, 0, 18, 0 })).data[12]);
    try d.good(&test_unit_ready, "");
    try d.good(&.{ 0x4a, 1, 0, 0, 0x40, 0, 0, 0, 8, 0 }, &.{ 0, 2, 0x80, 0x10 });
    try d.fails(0, &.{ 0x4a, 0, 0, 0, 0x10, 0, 0, 0, 8, 0 }, .invalid_field);

    // While the host reads from it, it stays. A read that waits then is of the old one.
    d.submit(q_request, 1, &testRead(0, 0, 0), response_len);
    d.submit(q_request, 1, &testRead(0, 0, 1), response_len + 2048);
    d.submit(q_request, 2, &testRead(0, 1, 1), response_len + 2048);
    const first = s.take(0).?.id;
    try std.testing.expect(!s.change(0, 0));
    try std.testing.expect(s.change(1, 0));
    s.complete(first, blk.s_ok);
    try std.testing.expect(s.change(0, 0));
    try std.testing.expectEqual(0, s.waiting(0));
    try std.testing.expectEqual([3]u8{ 2, 0x3a, 1 }, (try d.reply(2, 2048)).sense);
    // The guest ejects it while the host reads: that read ends as it began.
    try std.testing.expect(s.change(0, 4000));
    try d.fails(0, &test_unit_ready, .changed);
    d.submit(q_request, 1, &testRead(0, 0, 1), response_len + 2048);
    const taken = s.take(0).?.id;
    d.submit(q_request, 2, &testRead(0, 1, 1), response_len + 2048);
    try d.good(&eject, "");
    try std.testing.expectEqual(0, s.waiting(0));
    s.complete(taken, blk.s_ok);
    try std.testing.expectEqual(2048, (try d.reply(1, 2048)).data.len);
}

test "Scsi: more reads than there's room for, and the control queue" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const s = &d.scsi;
    const q = &s.transport.regs.queues[q_request];
    // (The same chain again and again: only what comes back counts.)
    for (0..slots_max) |_| d.submit(q_request, 0, &testRead(0, 0, 1), response_len + 2048);
    try std.testing.expectEqual(slots_max, s.waiting(0));
    try std.testing.expectEqual(0, q.used_idx);
    d.submit(q_request, 1, &testRead(0, 0, 1), response_len + 2048);
    try std.testing.expectEqual(r_busy, (try d.reply(1, 2048)).response);
    try d.good(&test_unit_ready, "");

    const control = struct {
        fn ask(t: *TestDevice, request: []const u8, room: u32) []const u8 {
            t.submit(q_control, 0, request, room);
            const c = &t.scsi.transport.regs.queues[q_control];
            const len = t.ram.memory().read(u32, c.device + 8 + 8 * @as(u64, (c.used_idx - 1) % 16)).?;
            return t.ram.bytes[TestDevice.response..][0..len];
        }
    }.ask;
    // Task management (the unit's reset): not while its reads are with the host.
    const reset = [_]u8{0} ** 4 ++ [_]u8{5} ++ [_]u8{0} ** 3 ++ [_]u8{ 1, 0, 0x40 } ++ [_]u8{0} ** 13;
    try std.testing.expectEqualSlices(u8, &.{r_function_rejected}, control(d, &reset, 1));
    while (s.take(0)) |r| s.complete(r.id, blk.s_ok);
    try std.testing.expectEqualSlices(u8, &.{r_ok}, control(d, &reset, 1));
    var other = reset;
    other[9] = 7;
    try std.testing.expectEqualSlices(u8, &.{r_bad_target}, control(d, &other, 1));
    try std.testing.expectEqualSlices(u8, &.{r_failure}, control(d, reset[0..23], 1));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0 }, control(d, &(.{ 2, 0, 0, 0 } ++ .{0} ** 12), 5));
    try std.testing.expectEqualSlices(u8, &.{r_failure}, control(d, &.{ 9, 0, 0, 0 }, 5));
    try std.testing.expectEqualSlices(u8, "", control(d, &.{ 1, 0 }, 5));
    try std.testing.expectEqualSlices(u8, "", control(d, &.{ 1, 0, 0, 0 }, 4));
}

test "Scsi: check mode's mirror answers the same" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const m = try TestDevice.create();
    defer std.testing.allocator.destroy(m);
    m.scsi.copyFrom(&d.scsi);
    d.submit(q_request, 0, &testRead(0, 3, 1), response_len + 2048);
    m.submit(q_request, 0, &testRead(0, 3, 1), response_len + 2048);
    try std.testing.expectEqual(0, m.scsi.waiting(0));
    try std.testing.expectEqual(0, m.hooked);
    const id = d.scsi.take(0).?.id;
    m.scsi.takeMirror(0, id);
    @memset(d.ram.bytes[TestDevice.response + response_len ..][0..2048], 0x5a);
    d.scsi.complete(id, blk.s_ok);
    m.scsi.completeMirror(id, blk.s_ok, &d.ram.bytes);
    // A read that no host took, and the eject that ends it.
    for ([_]*TestDevice{ d, m }) |t| {
        t.submit(q_request, 1, &testRead(0, 3, 1), response_len + 2048);
        try t.good(&eject, "");
    }
    try std.testing.expectEqualSlices(u8, &d.ram.bytes, &m.ram.bytes);
}

test "Scsi: save and load, and what a load refuses" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const s = &d.scsi;
    d.submit(q_request, 0, &testRead(0, 1, 1), response_len + 2048);
    d.submit(q_request, 1, &testRead(0, 2, 1), response_len + 2048);
    d.submit(q_request, 2, &testRead(0, 3, 1), response_len + 2048);
    _ = s.take(0).?;
    s.drives[0].locked = true;
    s.askEject(0);
    var buf: [16 << 10]u8 = undefined;
    var w: snapshot.Writer = .{ .buf = &buf };
    try s.save(&w);
    const saved = buf[0..w.end];

    const e = try TestDevice.create();
    defer std.testing.allocator.destroy(e);
    var r: snapshot.Reader = .{ .buf = saved };
    try e.scsi.load(&r);
    try r.done();
    try std.testing.expect(e.scsi.drives[0].locked);
    try std.testing.expectEqual(.eject_request, e.scsi.drives[0].event);
    // The ones that waited, then the one that was with the host.
    for ([_]u64{ 8, 12, 4 }) |sector| try std.testing.expectEqual(sector, e.scsi.take(0).?.sector);

    // Another medium in the drive.
    const other = try TestDevice.create();
    defer std.testing.allocator.destroy(other);
    try std.testing.expect(other.scsi.change(0, 4004));
    r = .{ .buf = saved };
    try std.testing.expectError(error.Corrupt, other.scsi.load(&r));
    // The guest ejected it while the host read: the read is answered once the machine runs (in check
    // mode on both sides).
    s.drives[0].locked = false;
    try d.good(&eject, "");
    w.end = 0;
    try s.save(&w);
    try std.testing.expect(e.scsi.change(0, 0) == false);
    e.scsi.reset();
    try std.testing.expect(e.scsi.change(0, 0));
    r = .{ .buf = buf[0..w.end] };
    try e.scsi.load(&r);
    try std.testing.expectEqual(1, e.scsi.waiting(0));
    const m = try TestDevice.create();
    defer std.testing.allocator.destroy(m);
    m.ram = e.ram;
    m.scsi.copyFrom(&e.scsi);
    try std.testing.expectEqual(null, e.scsi.take(0));
    m.scsi.takeMirror(0, null);
    try std.testing.expectEqual([3]u8{ 2, 0x3a, 2 }, (try e.reply(0, 2048)).sense);
    try std.testing.expectEqualSlices(u8, &e.ram.bytes, &m.ram.bytes);
}

test "Scsi: any request at all gets an answer or none, never a trap" {
    const d = try TestDevice.create();
    defer std.testing.allocator.destroy(d);
    const s = &d.scsi;
    const mem = &d.ram.bytes;
    var prng: std.Random.DefaultPrng = .init(253);
    const random = prng.random();
    const ops = [_]u8{ 0x00, 0x03, 0x12, 0x1a, 0x1b, 0x1e, 0x25, 0x28, 0x43, 0x46, 0x4a, 0x51, 0x5a, 0xa0, 0xa8 };
    var saved: [16 << 10]u8 = undefined;
    var answered: [ops.len]u32 = @splat(0);
    for (0..60_000) |round| {
        // A request with random fields, mostly of a command there is and to a drive there is, in one to
        // four pieces, with one to four pieces for the answer: some too short, some outside RAM.
        var out: [request_len]u8 = undefined;
        random.bytes(&out);
        if (random.uintLessThan(u8, 8) != 0) out[0..4].* = .{ 1, random.uintLessThan(u8, 3), 0, 0 };
        const op = random.uintLessThan(usize, ops.len);
        if (random.uintLessThan(u8, 8) != 0) out[19] = ops[op];
        if (random.boolean()) for (out[21..24]) |*b| {
            b.* = 0;
        };
        const q: u32 = if (random.uintLessThan(u8, 10) == 0) random.uintLessThan(u32, 3) else q_request;
        const at = 0x5000 + 0x100 * random.uintLessThan(u32, 4);
        @memcpy(mem[at..][0..out.len], &out);
        const n_out = random.intRangeAtMost(u16, 1, 4);
        const n_in = random.uintLessThan(u16, 5);
        var from: u32 = 0;
        for (0..n_out + n_in) |i| {
            const reads = i < n_out;
            const last = i == n_out + n_in - 1;
            const left = @as(u32, out.len) - from;
            const len = if (reads) (if (i == n_out - 1 and random.uintLessThan(u8, 8) != 0) left else random.uintAtMost(u32, left)) else switch (random.uintLessThan(u8, 6)) {
                0 => random.uintLessThan(u32, 16),
                1 => random.int(u32),
                else => 32 + random.uintLessThan(u32, 0x3000),
            };
            const addr = TestDevice.base + if (reads) at + from else 0x6000 + random.uintLessThan(u64, 0x2000);
            const flags: u16 = (if (last) @as(u16, 0) else queue.test_flags.next) | (if (reads) @as(u16, 0) else queue.test_flags.write);
            d.ram.desc(TestDevice.desc, @intCast(i), if (random.uintLessThan(u16, 200) == 0) random.int(u64) else addr, len, flags, @intCast(i + 1));
            if (reads) from += len;
        }
        const regs = &s.transport.regs.queues[q];
        const used = regs.used_idx;
        const waited = s.waiting(0) + s.waiting(1);
        d.ram.offer(regs, 0);
        Scsi.notify(s, q);
        // Handed back at once, or (a read) waiting: never lost. (An eject may end reads that waited.)
        if (q != 1) try std.testing.expect(regs.used_idx != used or s.waiting(0) + s.waiting(1) == waited + 1);
        if (q == q_request and regs.used_idx != used) answered[op] += 1;
        // The host's side, now and then.
        const drive = random.uintLessThan(u32, 2);
        switch (random.uintLessThan(u8, 8)) {
            0, 1, 2 => while (s.take(drive)) |r| {
                try std.testing.expect(r.sector + r.len / 512 <= 1 << 33);
                for (r.data()) |p| try std.testing.expect(p.offset + p.len <= mem.len);
                s.complete(r.id, random.uintLessThan(u8, 3));
            },
            3 => _ = s.take(drive),
            4 => {
                _ = s.change(drive, random.uintLessThan(u64, @as(u64, 1) << random.uintLessThan(u6, 34)));
                _ = s.takeEjected(drive);
            },
            5 => s.askEject(drive),
            6 => if (round % 97 == 0) {
                // A snapshot, as it is and with a byte changed.
                var w: snapshot.Writer = .{ .buf = &saved };
                try s.save(&w);
                if (random.boolean()) saved[random.uintLessThan(usize, w.end)] ^= @as(u8, 1) << random.int(u3);
                const drives = s.drives;
                var r: snapshot.Reader = .{ .buf = saved[0..w.end] };
                s.load(&r) catch {
                    s.reset();
                    s.drives = drives;
                };
                d.start();
            },
            else => if (random.uintLessThan(u8, 30) == 0) {
                s.reset();
                d.start();
            },
        }
        @memset(mem[0x9000..0xf000], 0);
        for (&s.transport.regs.queues) |*each| each.last_avail = 0;
    }
    for (answered) |n| try std.testing.expect(n > 100);
}
