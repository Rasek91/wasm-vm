//! Snapshots: the whole running machine as bytes, so the page can save it to OPFS and a later page
//! can resume it instead of booting (web/snapshot.js).
//!
//! A snapshot is a `Header`, then the sections, then the data:
//! - The header says what the snapshot is of: the format, the layout of everything saved as raw
//!   bytes (`layout`), the memory model, the vCPUs, the RAM, the image (an id the page gives) and
//!   the devices in their virtio-mmio slots. A machine only loads a snapshot whose header matches
//!   its own (`Config.check` says what doesn't). The engine's version is there too, but isn't
//!   compared: another build loads the snapshot if all that matches ("Other builds" below).
//! - The sections hold the state: each vCPU's registers, timers and PSCI power state, the machine's
//!   clock bookkeeping, and every device's state (each device saves and loads its own), all as a
//!   tag, a length and the bytes. They end with the RAM's and the display pool's page lists.
//! - The data, from `Header.data_offset` on: the RAM pages that aren't all zeros (a fresh machine's
//!   RAM is all zeros, so those are the only ones that differ from it) and the display pool's units
//!   in use, in the order of `Saved.extents`. The page moves them between the file and the memory
//!   itself: the engine only says where they are (`Extent`).
//!
//! What isn't saved: translations (block cache, JIT regions, TLBs: rebuilt after a load), the
//! exclusive monitors (cleared: a store-exclusive after a load fails, and the guest tries again;
//! kept in check mode, which goes on exactly as it would have), what vCPUs queued for each other
//! (moot without translations), the host's side of the network (its connections can't be
//! restored: net/nat.zig starts over), check mode's reference machine (the same as the vCPU's at a
//! snapshot: main.zig `Vm.snapshot` checks, and a load copies it again) and anything the page
//! keeps.
//!
//! Where it's from: a snapshot may be a file from anywhere (an import, an image's prebuilt one), so a
//! load trusts nothing in it. What later code relies on is checked first, and the snapshot refused
//! (`Error.Corrupt`) if it isn't what a running machine could have saved: `Reader.value` checks that
//! bools and enums are values of their type, each device's `load` its indexes, lengths and offsets
//! into RAM. What the guest could have set itself needs no check: the devices expect anything there.
//! The last thing from the file, the display's backing tables in the data, `Vm.restored` checks.
//!
//! Other builds: `layout` sees a change of the saved types, but not of what their values mean. A
//! change of one of these must raise `format_version`, or a snapshot of the build before resumes
//! into a wrong machine:
//! - What a saved field says: its unit, its encoding, what 0 is, which of two fields holds the
//!   current value (the vCPU's registers: `State.get`, `exception.selectSp`; the `Timer`'s rates;
//!   the GIC's bits; pool offsets and RAM offsets in the devices).
//! - What a section holds, and in which order (`save`, and each device's).
//! - What the guest found out at its boot and goes on using: an address or interrupt of a device, a
//!   CPU feature (ID registers), a device's feature. Something new is fine (this guest doesn't use
//!   it), as long as the state from before means that it's off. Something gone or moved is not.
//! What the engine derives (translations, lines and deadlines, damage, hash tables) belongs here
//! only if a load can't work it out again. The last test in this file notices the changes a program
//! can see, and asks.

const std = @import("std");
const machine = @import("machine.zig");
const Machine = machine.Machine;
const state = @import("../cpu/state.zig");
const State = state.State;
const smp = @import("../cpu/smp.zig");
const exception = @import("../cpu/exception.zig");
const sysreg = @import("../cpu/sysreg.zig");
const timer = @import("../dev/timer.zig");
const gic = @import("../dev/gic.zig");
const Pl011 = @import("../dev/pl011.zig").Pl011;
const Pl031 = @import("../dev/pl031.zig").Pl031;
const mmio = @import("../dev/virtio/mmio.zig");
const queue = @import("../dev/virtio/queue.zig");
const blk = @import("../dev/virtio/blk.zig");
const scsi = @import("../dev/virtio/scsi.zig");
const net = @import("../dev/virtio/net.zig");
const p9 = @import("../dev/virtio/p9.zig");
const gpu = @import("../dev/virtio/gpu.zig");
const input = @import("../dev/virtio/input.zig");
const console = @import("../dev/virtio/console.zig");

pub const magic = "wvm-snap".*;
/// Raised when a snapshot of the build before would mean something else to this one and `layout`
/// doesn't see it ("Other builds" above).
pub const format_version = 1;
/// Pages in the RAM's page list.
pub const page_size = 4096;
/// Where the data starts: the header and the sections rounded up to this.
pub const data_align = 64 << 10;

pub const Error = error{
    /// The buffer is too small for the sections.
    NoSpace,
    /// The sections end early or don't parse, or hold what no machine saves.
    Corrupt,
};

/// Appends to a fixed buffer.
pub const Writer = struct {
    buf: []u8,
    end: usize = 0,

    pub fn bytes(w: *Writer, b: []const u8) Error!void {
        if (b.len > w.buf.len - w.end) return error.NoSpace;
        @memcpy(w.buf[w.end..][0..b.len], b);
        w.end += b.len;
    }

    /// The bytes of `v` as they are in memory: a number, an array or one of the types `layout` is of.
    pub fn value(w: *Writer, v: anytype) Error!void {
        comptime if (!covered(@TypeOf(v))) @compileError(@typeName(@TypeOf(v)) ++ " goes into snapshots, but isn't in `raw_types`");
        try w.bytes(std.mem.asBytes(&v));
    }

    /// Starts a section: `finish` ends it.
    pub fn begin(w: *Writer, tag: *const [4]u8) Error!usize {
        try w.bytes(tag);
        try w.value(@as(u32, 0));
        return w.end;
    }

    pub fn finish(w: *Writer, start: usize) void {
        std.mem.writeInt(u32, w.buf[start - 4 ..][0..4], @intCast(w.end - start), .little);
    }
};

/// Takes from a byte slice.
pub const Reader = struct {
    buf: []const u8,
    at: usize = 0,

    pub fn bytes(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.buf.len - r.at) return error.Corrupt;
        defer r.at += n;
        return r.buf[r.at..][0..n];
    }

    /// The next value of type `T`, as `Writer.value` wrote it.
    pub fn value(r: *Reader, comptime T: type) Error!T {
        const from = try r.bytes(@sizeOf(T));
        if (!valid(T, from[0..@sizeOf(T)])) return error.Corrupt;
        var v: T = undefined;
        @memcpy(std.mem.asBytes(&v), from);
        return v;
    }

    /// The next value of type `T`, a struct of statistics (u64s that only count up): none so high
    /// that it could overflow as the machine goes on.
    pub fn counters(r: *Reader, comptime T: type) Error!T {
        const v = try r.value(T);
        inline for (@typeInfo(T).@"struct".fields) |f| if (@field(v, f.name) >= max_count) return error.Corrupt;
        return v;
    }

    /// The next section, which must be `tag`, as a reader of its own.
    pub fn section(r: *Reader, tag: *const [4]u8) Error!Reader {
        if (!std.mem.eql(u8, try r.bytes(4), tag)) return error.Corrupt;
        const len = std.mem.readInt(u32, (try r.bytes(4))[0..4], .little);
        return .{ .buf = try r.bytes(len) };
    }

    /// Whether everything was read.
    pub fn done(r: *const Reader) Error!void {
        if (r.at != r.buf.len) return error.Corrupt;
    }
};

/// More than a machine ever counts (instructions, bytes, ticks), with room to go on from there.
pub const max_count = 1 << 62;

/// Whether `bytes` are a value of type `T`: a bool that is 0 or 1, an enum with one of its values, all
/// the way down (any other would be illegal behaviour as soon as it's a `T`). Every number is one.
fn valid(comptime T: type, bytes: *const [@sizeOf(T)]u8) bool {
    if (comptime anything(T)) return true;
    switch (@typeInfo(T)) {
        .bool => return bytes[0] <= 1,
        .@"enum" => |e| {
            const v = std.mem.readInt(std.meta.Int(.unsigned, 8 * @sizeOf(T)), bytes, .little);
            inline for (e.fields) |f| if (v == f.value) return true;
            return false;
        },
        .array => |a| {
            for (0..a.len) |i| if (!valid(a.child, bytes[i * @sizeOf(a.child) ..][0..@sizeOf(a.child)])) return false;
            return true;
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| if (!valid(f.type, bytes[@offsetOf(T, f.name)..][0..@sizeOf(f.type)])) return false;
            return true;
        },
        else => comptime unreachable,
    }
}

/// Whether any bytes are a value of type `T`.
fn anything(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        // (One of fewer bits than its bytes have wouldn't be: none is saved.)
        .int => |i| if (i.bits == 8 * @sizeOf(T)) true else @compileError("no " ++ @typeName(T) ++ " in snapshots"),
        .float => true,
        .array => |a| anything(a.child),
        .vector => |v| anything(v.child),
        .@"struct" => |s| for (s.fields) |f| {
            if (!anything(f.type)) break false;
        } else true,
        // The GIC's connections, null in a snapshot: its `load` keeps its own and never looks at them.
        .optional => |o| @typeInfo(o.child) == .pointer or o.child == gic.Gic.Wake,
        else => false,
    };
}

/// What sits in a virtio-mmio slot.
pub const SlotKind = enum(u8) {
    none,
    blk,
    net,
    p9,
    gpu,
    keyboard,
    tablet,
    mouse,
    console,
    // Later than the first layout, which stays the same: no snapshot from before has one (`hashType`).
    scsi,
    sound,
};

pub const Slot = extern struct {
    kind: SlotKind = .none,
    _pad: [7]u8 = @splat(0),
    /// A disk's sectors, the CD drives, the display's pool units.
    size: u64 = 0,
};

/// What a snapshot is of: a machine only loads snapshots of a machine like itself.
pub const Config = extern struct {
    /// 32 or 64: the engine build.
    memory: u32,
    n_cpus: u32,
    ram_bytes: u64,
    /// The image the page booted, as the page names it (a hash).
    image: [32]u8,
    n_slots: u32,
    _pad: u32 = 0,
    slots: [machine.max_virtio]Slot,

    /// The machine's configuration, with the page's image id.
    pub fn of(m: *const Machine, image: [32]u8) Config {
        var c: Config = .{
            .memory = @bitSizeOf(usize),
            .n_cpus = m.n_cpus,
            .ram_bytes = m.bus.ram.len,
            .image = image,
            .n_slots = m.n_slots,
            .slots = @splat(.{}),
        };
        for (m.blks[0..m.n_disks]) |*b| c.slots[slotOf(&b.transport)] = .{ .kind = .blk, .size = b.sectors };
        if (m.has_scsi) c.slots[slotOf(&m.scsi.transport)] = .{ .kind = .scsi, .size = m.scsi.n_drives };
        if (m.has_net) c.slots[slotOf(&m.net.transport)] = .{ .kind = .net };
        if (m.has_p9) c.slots[slotOf(&m.p9.transport)] = .{ .kind = .p9 };
        if (m.has_gpu) c.slots[slotOf(&m.gpu.transport)] = .{ .kind = .gpu, .size = m.gpu.savedUnits() };
        for (m.inputs[0..m.n_inputs]) |*d| c.slots[slotOf(&d.transport)] = .{ .kind = switch (d.kind) {
            .keyboard => .keyboard,
            .tablet => .tablet,
            .mouse => .mouse,
        } };
        if (m.has_console) c.slots[slotOf(&m.console.transport)] = .{ .kind = .console };
        if (m.has_sound) c.slots[slotOf(&m.sound.transport)] = .{ .kind = .sound };
        return c;
    }

    /// The virtio-mmio slot a device took when it was attached: its interrupt says which.
    fn slotOf(t: *const mmio.Transport) usize {
        return t.irq - machine.virtio_irq;
    }

    /// Whether the machine has a keyboard for its power button (its last device, and its only input
    /// device: it has no display) that `saved` doesn't: machines without a display had none before
    /// #259. The guest of such a snapshot doesn't know of it (its device tree has the slots of its
    /// boot), so it stays as it is after a reset: `load` leaves it so.
    fn newPowerButton(c: *const Config, saved: *const Config) bool {
        if (c.n_slots == 0 or saved.n_slots != c.n_slots - 1) return false;
        for (c.slots[0..c.n_slots], 0..) |s, i| {
            const last = i == c.n_slots - 1;
            if (last != (s.kind == .keyboard)) return false;
            if (!last and !std.meta.eql(s, saved.slots[i])) return false;
        }
        return true;
    }

    /// Whether a snapshot of `saved` loads into a machine of `c`; if not, `why` says why.
    pub fn check(c: *const Config, saved: *const Config, why: *std.Io.Writer) bool {
        if (saved.memory != c.memory) {
            why.print("the snapshot is of the engine{d} build, this is engine{d}", .{ saved.memory, c.memory }) catch {};
        } else if (saved.n_cpus != c.n_cpus) {
            why.print("the snapshot has {d} vCPUs, this machine {d}", .{ saved.n_cpus, c.n_cpus }) catch {};
        } else if (saved.ram_bytes != c.ram_bytes) {
            why.print("the snapshot has {d} MiB of RAM, this machine {d} MiB", .{ saved.ram_bytes >> 20, c.ram_bytes >> 20 }) catch {};
        } else if (!std.mem.eql(u8, &saved.image, &c.image)) {
            why.print("the snapshot is of another image", .{}) catch {};
        } else if (!c.newPowerButton(saved) and (saved.n_slots != c.n_slots or !c.fits(saved))) {
            why.print("the snapshot's devices are {f}, this machine's {f}", .{ saved.devices(), c.devices() }) catch {};
        } else return true;
        return false;
    }

    /// Whether the devices are the same. A display's pool may be the large one in one of the two, where
    /// the other has the usual (gpu.zig `savedUnits`): `load` checks that the machine has room for the
    /// snapshot's.
    fn fits(c: *const Config, saved: *const Config) bool {
        for (&saved.slots, &c.slots) |s, mine| {
            if (std.mem.eql(u8, std.mem.asBytes(&s), std.mem.asBytes(&mine))) continue;
            if (s.kind != .gpu or mine.kind != .gpu) return false;
            for ([2]u64{ s.size, mine.size }) |n| if (n != gpu.base_units and n != gpu.max_units) return false;
        }
        return true;
    }

    /// The devices, for messages ("blk(2097152) net gpu keyboard ...").
    fn devices(c: *const Config) Devices {
        return .{ .c = c };
    }

    const Devices = struct {
        c: *const Config,

        pub fn format(d: Devices, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (d.c.n_slots == 0) return w.writeAll("none");
            for (d.c.slots[0..@min(d.c.n_slots, machine.max_virtio)], 0..) |s, i| {
                if (i > 0) try w.writeByte(' ');
                try w.writeAll(@tagName(s.kind));
                if (s.kind == .blk) try w.print("({d} sectors)", .{s.size});
                if (s.kind == .scsi) try w.print("(CD drives: {d})", .{s.size});
            }
        }
    };
};

/// The snapshot's first bytes (web/snapshot.js reads `format` to `data_offset`).
pub const Header = extern struct {
    magic: [8]u8 = magic,
    format: u32 = format_version,
    /// The version of the engine that saved it (main.zig `version`).
    engine: u32,
    layout: u64 = layout,
    /// The sections after the header and their CRC-32.
    sections_len: u32,
    sections_crc: u32,
    /// Where the data starts in the snapshot, and its length.
    data_offset: f64,
    data_len: f64,
    /// The page's clock (milliseconds) when the snapshot was taken.
    now_ms: f64,
    config: Config,
};

comptime {
    // web/snapshot.js reads these.
    std.debug.assert(@offsetOf(Header, "format") == 8);
    std.debug.assert(@offsetOf(Header, "engine") == 12);
    std.debug.assert(@offsetOf(Header, "layout") == 16);
    std.debug.assert(@offsetOf(Header, "sections_len") == 24);
    std.debug.assert(@offsetOf(Header, "data_offset") == 32);
    std.debug.assert(@offsetOf(Header, "data_len") == 40);
    std.debug.assert(@offsetOf(Header, "now_ms") == 48);
    std.debug.assert(@offsetOf(Header, "config") + @offsetOf(Config, "image") == 72);
    std.debug.assert(@sizeOf(Header) <= 512);
}

/// A piece of the memory whose bytes are part of the data (web/snapshot.js reads these): `len`
/// bytes at address `addr`.
pub const Extent = extern struct {
    addr: f64,
    len: f64,
};

/// The types whose values the snapshot holds as raw bytes (`Writer.value` takes no others, but for
/// numbers and arrays), and the vCPU's register numbers, which index its saved registers.
const raw_types = .{
    state.Reg,                    timer.Timer,               smp.Power,
    gic.Gic,                      @FieldType(Pl011, "regs"), @FieldType(Pl031, "regs"),
    mmio.Transport.Regs,          blk.Request,               input.Kind,
    input.Stats,                  input.Event,               gpu.Resource,
    gpu.Scanout,                  gpu.Cursor,                gpu.Replug,
    gpu.Stats,                    gpu.Display,               console.Control,
    console.Stats,                p9.Stats,                  p9.Kind,
    @FieldType(p9.Node, "state"), p9.Fid,                    Config,
    Slot,                         Run,
};

fn covered(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float, .bool => true,
        .array => |a| covered(a.child),
        .vector => |v| covered(v.child),
        else => for (raw_types) |R| {
            if (R == T) break true;
        } else false,
    };
}

/// What the raw bytes in a snapshot are: the fields of `raw_types` with their offsets, types and the
/// names of their values, all the way down, and the sizes that offsets and page numbers count in. A
/// build where any of it differs can't load the snapshots of this one. (web/snapshot.js reads it
/// from the name of an export, main.zig.)
pub const layout: u64 = layout: {
    @setEvalBranchQuota(1_000_000);
    var h = std.hash.Fnv1a_64.init();
    for (.{ page_size, gpu.unit, @typeInfo(@FieldType(State, "regs")).array.len }) |n| hashInt(&h, n);
    for (raw_types) |T| hashType(&h, T);
    break :layout h.final();
};

fn hashInt(comptime h: *std.hash.Fnv1a_64, comptime n: comptime_int) void {
    h.update(&std.mem.toBytes(@as(u64, @bitCast(@as(i64, n)))));
}

fn hashType(comptime h: *std.hash.Fnv1a_64, comptime T: type) void {
    h.update(@tagName(@typeInfo(T)));
    hashInt(h, @sizeOf(T));
    switch (@typeInfo(T)) {
        .int => |i| h.update(@tagName(i.signedness)),
        .array => |a| hashType(h, a.child),
        .vector => |v| hashType(h, v.child),
        .optional => |o| hashType(h, o.child),
        .@"enum" => |e| for (e.fields) |f| {
            if (T == SlotKind and f.value > @intFromEnum(SlotKind.console)) continue;
            h.update(f.name);
            hashInt(h, f.value);
        },
        .@"struct" => |s| for (s.fields) |f| {
            h.update(f.name);
            hashInt(h, @bitOffsetOf(T, f.name));
            hashType(h, f.type);
        },
        .bool, .float, .pointer => {},
        else => @compileError("no " ++ @typeName(T) ++ " in snapshots"),
    }
}

/// The runs of RAM pages that aren't all zeros: at most `max_runs` (when there would be more, runs
/// with a few zero pages between them are merged).
pub const max_runs = 1 << 16;

pub const Run = extern struct {
    first: u32,
    n: u32,
};

/// Whether the page holds only zeros.
pub fn zeroPage(page: *const [page_size]u8) bool {
    const V = @Vector(16, u8);
    const words: *align(1) const [page_size / 16]V = @ptrCast(page);
    var i: usize = 0;
    while (i < words.len) : (i += 8) {
        var acc: V = words[i];
        inline for (1..8) |k| acc |= words[i + k];
        if (@reduce(.Or, acc) != 0) return false;
    }
    return true;
}

/// Finds the runs of pages of `ram` that aren't all zeros, merging runs that are at most `gap`
/// zero pages apart. Returns null if there are more than `out` holds.
pub fn findRuns(ram: []const u8, gap: u32, out: []Run) ?[]Run {
    const n_pages: u32 = @intCast(ram.len / page_size);
    var n: usize = 0;
    var p: u32 = 0;
    while (p < n_pages) : (p += 1) {
        if (zeroPage(ram[@as(usize, p) * page_size ..][0..page_size])) continue;
        if (n > 0 and p - (out[n - 1].first + out[n - 1].n) <= gap) {
            out[n - 1].n = p + 1 - out[n - 1].first;
            continue;
        }
        if (n == out.len) return null;
        out[n] = .{ .first = p, .n = 1 };
        n += 1;
    }
    return out[0..n];
}

/// The runs of RAM pages to save, at most `out.len` of them (with zero pages merged in as needed).
pub fn ramRuns(ram: []const u8, out: []Run) []Run {
    var gap: u32 = 0;
    while (true) : (gap = if (gap == 0) 1 else gap * 2) {
        if (findRuns(ram, gap, out)) |runs| return runs;
    }
}

/// The vCPUs' states for `save` and `load` (by index), and the host's part of the shared directory.
pub const Parts = struct {
    cpus: []const *State,
    /// The 9P server behind the shared directory, if there is one (between requests).
    server: ?*p9.Server = null,
};

/// A snapshot in a buffer: its first `len` bytes (the header and the sections) and then the data,
/// which is the memory of `extents` (from the header's data offset on).
pub const Saved = struct {
    len: usize,
    extents: []const Extent,
};

const header_len = std.mem.alignForward(usize, @sizeOf(Header), 16);

/// Saves machine `m` into `buf`: the header and the sections at its start, the extents after them.
/// The vCPUs must not run meanwhile (they are between run slices).
pub fn save(m: *Machine, parts: Parts, engine: u32, image: [32]u8, now_ms: f64, buf: []u8) Error!Saved {
    // The sections in the first three quarters of the buffer, scratch space and the extents in the
    // last.
    const half = (buf.len - buf.len / 4) / 16 * 16;
    if (half < header_len) return error.NoSpace;
    var w: Writer = .{ .buf = buf[0..half], .end = header_len };
    var s = try w.begin("mach");
    try w.value(@as(u8, @intFromBool(m.psci)));
    try w.value(@atomicLoad(u32, &m.halted, .seq_cst));
    try w.value(m.counter_floor);
    w.finish(s);
    for (parts.cpus, 0..) |cpu, i| {
        s = try w.begin("cpu ");
        try saveCpu(cpu, &m.cpus[i], &w);
        w.finish(s);
    }
    s = try w.begin("gic ");
    try m.gic.save(&w);
    w.finish(s);
    s = try w.begin("uart");
    try m.uart.save(&w);
    w.finish(s);
    s = try w.begin("rtc ");
    try m.rtc.save(&w);
    w.finish(s);
    for (m.blks[0..m.n_disks]) |*b| {
        s = try w.begin("blk ");
        try b.save(&w);
        w.finish(s);
    }
    if (m.has_scsi) {
        s = try w.begin("scsi");
        try m.scsi.save(&w);
        w.finish(s);
    }
    if (m.has_net) {
        s = try w.begin("net ");
        try m.net.save(&w);
        w.finish(s);
    }
    if (m.has_p9) {
        s = try w.begin("9p  ");
        try m.p9.save(&w);
        try w.value(@as(u8, @intFromBool(parts.server != null)));
        if (parts.server) |server| try server.save(&w);
        w.finish(s);
    }
    if (m.has_gpu) {
        s = try w.begin("gpu ");
        try m.gpu.save(&w);
        w.finish(s);
    }
    for (m.inputs[0..m.n_inputs]) |*d| {
        s = try w.begin("inpt");
        try d.save(&w);
        w.finish(s);
    }
    if (m.has_console) {
        s = try w.begin("cons");
        try m.console.save(&w);
        w.finish(s);
    }
    if (m.has_sound) {
        s = try w.begin("snd ");
        try m.sound.save(&w);
        w.finish(s);
    }
    // The page lists: the RAM's pages that aren't zeros, the pool's units in use. Found in the
    // scratch half of the buffer, copied into their sections.
    const scratch = buf[half..];
    const runs_out: []Run = @alignCast(std.mem.bytesAsSlice(Run, scratch[0 .. scratch.len / @sizeOf(Run) * @sizeOf(Run)]));
    const found = ramRuns(m.bus.ram, runs_out[0..@min(runs_out.len, max_runs)]);
    s = try w.begin("ram ");
    try w.value(@as(u32, @intCast(found.len)));
    const ram_runs = w.end;
    try w.bytes(std.mem.sliceAsBytes(found));
    w.finish(s);
    var pool_runs: []align(1) const Run = &.{};
    if (m.has_gpu and m.gpu.host != null) {
        const pool = m.gpu.poolRuns(runs_out[0..@min(runs_out.len, gpu.max_units)]) orelse return error.NoSpace;
        s = try w.begin("pool");
        try w.value(@as(u32, @intCast(pool.len)));
        const at = w.end;
        try w.bytes(std.mem.sliceAsBytes(pool));
        w.finish(s);
        pool_runs = std.mem.bytesAsSlice(Run, buf[at..][0 .. pool.len * @sizeOf(Run)]);
    }
    const extents = try extentsOf(m, std.mem.bytesAsSlice(Run, buf[ram_runs..][0 .. found.len * @sizeOf(Run)]), pool_runs, scratch);
    var data_len: u64 = 0;
    for (extents) |e| data_len += @intFromFloat(e.len);
    const sections = buf[header_len..w.end];
    const header: Header = .{
        .engine = engine,
        .sections_len = @intCast(sections.len),
        .sections_crc = crc(sections),
        .data_offset = @floatFromInt(std.mem.alignForward(usize, w.end, data_align)),
        .data_len = @floatFromInt(data_len),
        .now_ms = now_ms,
        .config = .of(m, image),
    };
    @memset(buf[0..header_len], 0);
    @memcpy(buf[0..@sizeOf(Header)], std.mem.asBytes(&header));
    return .{ .len = w.end, .extents = extents };
}

/// The memory of the data: the RAM runs, then the pool runs.
fn extentsOf(m: *Machine, ram_runs: []align(1) const Run, pool_runs: []align(1) const Run, out_bytes: []u8) Error![]const Extent {
    const n = ram_runs.len + pool_runs.len;
    const start = std.mem.alignForward(usize, @intFromPtr(out_bytes.ptr), @alignOf(Extent)) - @intFromPtr(out_bytes.ptr);
    if (out_bytes.len < start + n * @sizeOf(Extent)) return error.NoSpace;
    const out: []Extent = @alignCast(std.mem.bytesAsSlice(Extent, out_bytes[start..][0 .. n * @sizeOf(Extent)]));
    const ram = @intFromPtr(m.bus.ram.ptr);
    for (ram_runs, out[0..ram_runs.len]) |run, *e| {
        e.* = .{ .addr = @floatFromInt(ram + @as(usize, run.first) * page_size), .len = @floatFromInt(@as(usize, run.n) * page_size) };
    }
    if (pool_runs.len > 0) {
        const pool = @intFromPtr(m.gpu.host.?.pool.ptr);
        for (pool_runs, out[ram_runs.len..]) |run, *e| {
            e.* = .{ .addr = @floatFromInt(pool + @as(usize, run.first) * gpu.unit), .len = @floatFromInt(@as(usize, run.n) * gpu.unit) };
        }
    }
    return out;
}

fn saveCpu(s: *const State, mb: *smp.Mailbox, w: *Writer) Error!void {
    try w.value(s.regs);
    try w.value(s.pc);
    try w.value(s.insns);
    // (PAN came later: snapshots from before have it clear, as those guests' kernels expect.)
    try w.value([3]u8{ s.el, s.spsel, s.il | s.pan << 1 });
    try w.value(s.v);
    try w.value(s.timer);
    mb.lock.acquire();
    defer mb.lock.release();
    try w.value(@atomicLoad(smp.Power, &mb.power, .seq_cst));
    try w.value(mb.entry);
    try w.value(mb.context);
}

fn loadCpu(s: *State, mb: *smp.Mailbox, r: *Reader, virtual_time: bool) Error!void {
    const mpidr = s.get(.mpidr_el1);
    s.regs = try r.value(@TypeOf(s.regs));
    if (s.get(.mpidr_el1) != mpidr) return error.Corrupt;
    sysreg.normalize(s);
    s.pc = try r.value(u64);
    s.insns = try r.value(u64);
    s.el, s.spsel, const bits = try r.value([3]u8);
    if (s.el > 1 or s.spsel > s.el or bits > 3) return error.Corrupt;
    s.il = bits & 1;
    s.pan = bits >> 1;
    s.v = try r.value(@TypeOf(s.v));
    s.timer = try r.value(timer.Timer);
    if (s.insns >= max_count or !timer.valid(s)) return error.Corrupt;
    const power = try r.value(smp.Power);
    mb.lock.acquire();
    defer mb.lock.release();
    mb.reset(power);
    mb.entry = try r.value(u64);
    mb.context = try r.value(u64);
    // The exclusive monitor is clear; the time until the next sync isn't the vCPU's (no rate
    // measurement from it); nothing is translated. Check mode (one vCPU on the virtual clock)
    // goes on exactly as the run would have: the monitor stays (it compares values, and RAM is
    // the same), and whether the vCPU waited for an interrupt decides whether its counter skips
    // ahead to the next timer (dev/timer.zig `syncVirtual`).
    if (!virtual_time) {
        s.set(.excl_addr, state.excl_none);
        s.timer.idled = 1;
    }
    s.limit = 0;
    s.fast_tlb.flush();
}

/// Why `load` failed.
pub const LoadError = Error || error{
    /// Not a snapshot of this machine (or of a build with another format or layout): `why` says why.
    Mismatch,
};

/// Loads the header and sections of a snapshot (`bytes`) into machine `m`, which must be set up
/// like the one it was taken of (the header says how, which `load` checks first) and not running.
/// Returns the extents whose memory the snapshot's data goes into (in `out`, after it). Then the
/// caller loads the data and drops the translations (`Vm.restored` in main.zig).
pub fn load(m: *Machine, parts: Parts, image: [32]u8, bytes: []const u8, out: []u8, why: *std.Io.Writer) LoadError![]const Extent {
    const header = try readHeader(bytes, why);
    const config = Config.of(m, image);
    if (!config.check(&header.config, why)) return error.Mismatch;
    for (header.config.slots) |slot| if (slot.kind == .gpu and slot.size > m.gpu.units) {
        why.print("the snapshot's display is larger than {d}x{d}, and this machine's is not set up for that", .{ gpu.mode_width, gpu.mode_height }) catch {};
        return error.Mismatch;
    };
    if (bytes.len < header_len or bytes.len - header_len < header.sections_len) return error.Corrupt;
    const sections = bytes[header_len..][0..header.sections_len];
    if (crc(sections) != header.sections_crc) return error.Corrupt;

    var r: Reader = .{ .buf = sections };
    var sec = try r.section("mach");
    m.psci = try sec.value(u8) != 0;
    @atomicStore(u32, &m.halted, try sec.value(u32), .seq_cst);
    m.counter_floor = try sec.value(u64);
    if (m.counter_floor >= max_count) return error.Corrupt;
    try sec.done();
    if (parts.cpus.len != m.n_cpus) return error.Corrupt;
    for (parts.cpus, 0..) |cpu, i| {
        sec = try r.section("cpu ");
        try loadCpu(cpu, &m.cpus[i], &sec, m.virtual_time);
        try sec.done();
    }
    m.bus.lock.acquire();
    defer m.bus.lock.release();
    sec = try r.section("gic ");
    try m.gic.load(&sec);
    try sec.done();
    sec = try r.section("uart");
    try m.uart.load(&sec);
    try sec.done();
    sec = try r.section("rtc ");
    try m.rtc.load(&sec);
    try sec.done();
    for (m.blks[0..m.n_disks]) |*b| {
        sec = try r.section("blk ");
        try b.load(&sec);
        try sec.done();
    }
    if (m.has_scsi) {
        sec = try r.section("scsi");
        try m.scsi.load(&sec);
        try sec.done();
    }
    if (m.has_net) {
        sec = try r.section("net ");
        try m.net.load(&sec);
        try sec.done();
    }
    if (m.has_p9) {
        sec = try r.section("9p  ");
        try m.p9.load(&sec);
        if (try sec.value(u8) != 0) {
            const server = parts.server orelse return error.Corrupt;
            try server.load(&sec);
        }
        try sec.done();
    }
    if (m.has_gpu) {
        sec = try r.section("gpu ");
        try m.gpu.load(&sec);
        try sec.done();
    }
    if (config.newPowerButton(&header.config)) m.inputs[0].reset() else for (m.inputs[0..m.n_inputs]) |*d| {
        sec = try r.section("inpt");
        try d.load(&sec);
        try sec.done();
    }
    if (m.has_console) {
        sec = try r.section("cons");
        try m.console.load(&sec);
        try sec.done();
    }
    if (m.has_sound) {
        sec = try r.section("snd ");
        try m.sound.load(&sec);
        try sec.done();
    }
    sec = try r.section("ram ");
    const ram_runs = try loadRuns(&sec);
    const n_pages = m.bus.ram.len / page_size;
    for (ram_runs) |run| if (@as(u64, run.first) + run.n > n_pages) return error.Corrupt;
    var pool_runs: []align(1) const Run = &.{};
    if (m.has_gpu and m.gpu.host != null) {
        sec = try r.section("pool");
        pool_runs = try loadRuns(&sec);
        for (pool_runs) |run| if (@as(u64, run.first) + run.n > m.gpu.units) return error.Corrupt;
    }
    try r.done();
    const extents = try extentsOf(m, ram_runs, pool_runs, out);
    var data_len: u64 = 0;
    for (extents) |e| data_len += @intFromFloat(e.len);
    if (@as(f64, @floatFromInt(data_len)) != header.data_len) return error.Corrupt;
    return extents;
}

/// A page list, which is the rest of the section: how many runs, and the runs.
fn loadRuns(r: *Reader) Error![]align(1) const Run {
    const n = try r.value(u32);
    const bytes = try r.bytes(r.buf.len - r.at);
    if (bytes.len % @sizeOf(Run) != 0 or bytes.len / @sizeOf(Run) != n) return error.Corrupt;
    return std.mem.bytesAsSlice(Run, bytes);
}

/// The header of a snapshot, if it is one of this engine's format and layout.
pub fn readHeader(bytes: []const u8, why: *std.Io.Writer) LoadError!Header {
    if (bytes.len < @sizeOf(Header)) return error.Corrupt;
    var header: Header = undefined;
    @memcpy(std.mem.asBytes(&header), bytes[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.magic, &magic)) return error.Corrupt;
    if (header.format != format_version or header.layout != layout) {
        why.print("the snapshot is of an engine build that saves the machine another way (format {d}, layout {x:0>16}; this one: {d}, {x:0>16})", .{ header.format, header.layout, format_version, layout }) catch {};
        return error.Mismatch;
    }
    if (!valid(Header, bytes[0..@sizeOf(Header)])) return error.Corrupt;
    return header;
}

/// The CRC-32 of the sections (corruption shows up before any state is touched).
pub fn crc(bytes: []const u8) u32 {
    return std.hash.Crc32.hash(bytes);
}

test Writer {
    var buf: [64]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const s = try w.begin("abcd");
    try w.value(@as(u32, 7));
    try w.value([2]u8{ 1, 2 });
    w.finish(s);
    try w.value(@as(u16, 9));
    try std.testing.expectError(error.NoSpace, w.bytes(&@as([64]u8, @splat(0))));

    var wrong: Reader = .{ .buf = buf[0..w.end] };
    try std.testing.expectError(error.Corrupt, wrong.section("abce"));
    var r: Reader = .{ .buf = buf[0..w.end] };
    var sec = try r.section("abcd");
    try std.testing.expectEqual(7, try sec.value(u32));
    try std.testing.expectError(error.Corrupt, sec.done());
    try std.testing.expectEqual([2]u8{ 1, 2 }, try sec.value([2]u8));
    try sec.done();
    try std.testing.expectEqual(9, try r.value(u16));
    try std.testing.expectError(error.Corrupt, r.value(u8));
}

test "zero pages and runs" {
    const gpa = std.testing.allocator;
    const ram = try gpa.alignedAlloc(u8, .@"16", 16 * page_size);
    defer gpa.free(ram);
    @memset(ram, 0);
    var out: [16]Run = undefined;
    try std.testing.expectEqual(0, ramRuns(ram, &out).len);
    // Partial pages: one byte at the end of page 1, one at the start of page 2, the middle of 5,
    // and the very last byte of the RAM.
    ram[2 * page_size - 1] = 1;
    ram[2 * page_size] = 2;
    ram[5 * page_size + 1000] = 3;
    ram[16 * page_size - 1] = 4;
    try std.testing.expect(zeroPage(ram[0..page_size]));
    try std.testing.expect(!zeroPage(ram[page_size..][0..page_size]));
    try std.testing.expectEqualSlices(Run, &.{ .{ .first = 1, .n = 2 }, .{ .first = 5, .n = 1 }, .{ .first = 15, .n = 1 } }, ramRuns(ram, &out));
    // With room for two runs only, the runs at most a gap apart merge (zero pages come along).
    try std.testing.expectEqual(null, findRuns(ram, 0, out[0..2]));
    try std.testing.expectEqualSlices(Run, &.{ .{ .first = 1, .n = 5 }, .{ .first = 15, .n = 1 } }, ramRuns(ram, out[0..2]));
    try std.testing.expectEqualSlices(Run, &.{.{ .first = 1, .n = 15 }}, ramRuns(ram, out[0..1]));
}

/// A test machine with every kind of device, the display's host side and the 9P server.
const Rig = struct {
    t: *machine.TestMachine,
    pool: []align(16) u8,
    display: *gpu.Display,
    server: *p9.Server,

    const units = 8;

    fn create(gpa: std.mem.Allocator, n_cpus: u32, with_net: bool) !Rig {
        const rig = try createSized(gpa, n_cpus, with_net, units);
        @memset(rig.pool, 0);
        return rig;
    }

    /// With a pool of `n_units` units, whose bytes are left as they come (the large one's are many).
    fn createSized(gpa: std.mem.Allocator, n_cpus: u32, with_net: bool, n_units: u32) !Rig {
        const t = try machine.TestMachine.createSmp(gpa, 1 << 20, n_cpus);
        errdefer t.destroy(gpa);
        const pool = try gpa.alignedAlloc(u8, .@"16", n_units * gpu.unit);
        errdefer gpa.free(pool);
        const display = try gpa.create(gpu.Display);
        errdefer gpa.destroy(display);
        display.* = .{ .pool = 0x1000 };
        const server = try gpa.create(p9.Server);
        server.init();
        const m = &t.machine;
        _ = m.attachDisk(2048, false).?;
        std.debug.assert(m.attachDrives(1));
        if (with_net) std.debug.assert(m.attachNet(.{ 2, 0, 0, 0, 0, 1 }));
        std.debug.assert(m.attachShare("share"));
        std.debug.assert(m.attachGpu(640, 480, n_units, .{ .pool = pool, .display = display }));
        for ([_]input.Kind{ .keyboard, .tablet, .mouse }) |k| _ = m.attachInput(k).?;
        return .{ .t = t, .pool = pool, .display = display, .server = server };
    }

    fn destroy(r: Rig, gpa: std.mem.Allocator) void {
        gpa.destroy(r.server);
        gpa.destroy(r.display);
        gpa.free(r.pool);
        r.t.destroy(gpa);
    }

    fn states(r: Rig, out: *[smp.max_cpus]*State) []const *State {
        out[0] = &r.t.state;
        for (r.t.others, 1..) |c, i| out[i] = &c.state;
        return out[0 .. 1 + r.t.others.len];
    }

    fn parts(r: Rig, out: *[smp.max_cpus]*State) Parts {
        return .{ .cpus = r.states(out), .server = r.server };
    }
};

const test_image: [32]u8 = @splat(0xab);

test "save and load a machine: vCPUs, devices, RAM and the display pool" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 2, true);
    defer a.destroy(gpa);
    const m = &a.t.machine;

    // vCPU 0 in the middle of something, at EL0; vCPU 1 asked to start by PSCI.
    const s = &a.t.state;
    for (&s.regs, 0..) |*x, i| if (i < 31) {
        x.* = 0x1111 * i;
    };
    s.set(.tpidr_el0, 0xfeed);
    s.set(.excl_addr, machine.ram_base + 0x100);
    s.v[7] = 0x0123_4567_89ab_cdef_fedc_ba98_7654_3210;
    s.pc = machine.ram_base + 0x4000;
    s.insns = 123_456;
    s.el = 0;
    s.spsel = 0;
    s.pan = 1;
    s.timer.cval = .{ 5000, 6000 };
    s.timer.ctl = .{ timer.ctl_enable, 0 };
    s.fast_tlb.el[0][3].read = 0x3000;
    try std.testing.expectEqual(psciOn(m, 1), 0);
    m.psci = true;
    m.counter_floor = 777;
    // The devices.
    m.gic.enabled = true;
    m.gic.spi_enabled[1] = 0xf0f0;
    m.gic.priority[40] = 0x80;
    m.gic.cpus[1].pmr = 0xf0;
    m.uart.regs.imsc = Pl011.int_rx;
    try std.testing.expectEqual(5, m.uartInput("hello"));
    m.rtc.offset = -42;
    const b = &m.blks[0];
    b.transport.regs.status = 0xf;
    b.transport.regs.queues[0] = .{ .num = 64, .ready = true, .desc = 1, .driver = 2, .device = 3, .last_avail = 9, .used_idx = 7 };
    b.requests[3] = std.mem.zeroes(blk.Request);
    b.requests[3] = .{ .id = 3, .kind = blk.t_in, .sector = 8, .len = 512, .n_pieces = 1, .pieces = undefined, .head = 1, .state = .pending, .status = 100 };
    b.requests[3].pieces[0] = .{ .offset = 0x2000, .len = 512 };
    b.requests[5] = b.requests[3];
    b.requests[5].id = 5;
    b.requests[5].state = .taken;
    b.pending[0] = 3;
    b.pending_head = 0;
    b.pending_len = 1;
    m.net.transport.regs.status = 7;
    m.p9.transport.regs.queues[0].num = 128;
    m.p9.generation = 3;
    a.server.msize = 65536;
    const g = &m.gpu;
    g.transport.regs.status = 0xf;
    g.resources[2] = .{ .id = 7, .width = 4, .height = 2, .pixels = 1, .pixel_units = 1, .has_backing = true, .entries = 3, .entry_units = 1, .n_entries = 1, .backing_len = 32 };
    g.used[0] = 0b1010;
    g.scanout = .{ .resource = 7, .rect = .{ .x = 0, .y = 0, .w = 4, .h = 2 } };
    g.cursor = .{ .resource = 7, .x = 10, .y = 20 };
    g.mode = .{ 800, 600 };
    @memset(a.pool[1 * gpu.unit ..][0..gpu.unit], 0x11);
    @memset(a.pool[3 * gpu.unit ..][0..gpu.unit], 0x33);
    @memset(a.pool[2 * gpu.unit ..][0..gpu.unit], 0x22); // not in use: not saved
    a.display.cursor[5] = 0x55;
    a.display.cursor_visible = 1;
    const tablet = &m.inputs[1];
    tablet.head = input.ring_capacity - 1;
    tablet.len = 2;
    tablet.ring[input.ring_capacity - 1] = .{ .type = 3, .code = 0, .value = 100 };
    tablet.ring[0] = .{ .type = 0, .code = 0, .value = 0 };
    tablet.select = 1;
    // RAM: a few pages, partly written.
    a.t.ram[0] = 1;
    a.t.ram[5 * page_size + 17] = 2;
    @memset(a.t.ram[100 * page_size ..][0 .. 3 * page_size], 0x77);
    a.t.ram[a.t.ram.len - 1] = 3;

    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(m, a.parts(&states), 0x010203, test_image, 1234.5, buf);
    // The snapshot's data: what the page writes after the sections.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    for (saved.extents) |e| {
        const p: [*]const u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
        try data.appendSlice(gpa, p[0..@intFromFloat(e.len)]);
    }
    // The zero pages and the free pool unit aren't in it.
    try std.testing.expectEqual(4 + 2, saved.extents.len);
    try std.testing.expectEqual(6 * page_size + 2 * gpu.unit, data.items.len);
    const snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(snap);
    const header = std.mem.bytesToValue(Header, snap[0..@sizeOf(Header)]);
    try std.testing.expectEqual(1234.5, header.now_ms);
    try std.testing.expectEqual(@as(f64, @floatFromInt(data.items.len)), header.data_len);
    try std.testing.expect(header.data_offset >= @as(f64, @floatFromInt(saved.len)));

    // A new page: the same machine, set up but not booted.
    const c = try Rig.create(gpa, 2, true);
    defer c.destroy(gpa);
    const n = &c.t.machine;
    var why_buf: [256]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    var c_states: [smp.max_cpus]*State = undefined;
    const extents = try load(n, c.parts(&c_states), test_image, snap, buf, &why);
    var at: usize = 0;
    for (extents) |e| {
        const p: [*]u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
        const len: usize = @intFromFloat(e.len);
        @memcpy(p[0..len], data.items[at..][0..len]);
        at += len;
    }
    try std.testing.expectEqual(data.items.len, at);

    try std.testing.expectEqualSlices(u8, a.t.ram, c.t.ram);
    const t = &c.t.state;
    for (0..31) |i| try std.testing.expectEqual(0x1111 * i, t.regs[i]);
    try std.testing.expectEqual(0xfeed, t.get(.tpidr_el0));
    try std.testing.expectEqual(state.excl_none, t.get(.excl_addr));
    try std.testing.expectEqual(s.v[7], t.v[7]);
    try std.testing.expectEqual(.{ s.pc, s.insns, @as(u8, 0), @as(u8, 0) }, .{ t.pc, t.insns, t.el, t.spsel });
    try std.testing.expectEqual(.{ 0, 1 }, .{ t.il, t.pan });
    try std.testing.expectEqual(s.timer.cval, t.timer.cval);
    try std.testing.expectEqual(s.timer.ctl, t.timer.ctl);
    try std.testing.expectEqual(1, t.timer.idled);
    try std.testing.expectEqual(state.FastTlb.invalid, t.fast_tlb.el[0][3].read);
    try std.testing.expectEqual(1, machine.cpuIndexOf(&c.t.others[0].state));
    try std.testing.expectEqual(smp.Power.pending, n.cpus[1].power);
    try std.testing.expectEqual(machine.ram_base + 0x80, n.cpus[1].entry);
    try std.testing.expectEqual(smp.Power.on, n.cpus[0].power);
    try std.testing.expect(n.psci);
    try std.testing.expectEqual(777, n.counter_floor);
    try std.testing.expect(n.gic.enabled);
    try std.testing.expectEqual(0xf0f0, n.gic.spi_enabled[1]);
    try std.testing.expectEqual(0x80, n.gic.priority[40]);
    try std.testing.expectEqual(0xf0, n.gic.cpus[1].pmr);
    try std.testing.expectEqual(&c.t.state.irq, n.gic.outputs[0].?);
    try std.testing.expectEqual(5, n.uart.rx_len);
    try std.testing.expectEqualStrings("hello", n.uart.rx[0..5]);
    try std.testing.expectEqual(Pl011.int_rx, n.uart.regs.imsc);
    try std.testing.expectEqual(-42, n.rtc.offset);
    const nb = &n.blks[0];
    try std.testing.expectEqual(b.transport.regs.queues[0], nb.transport.regs.queues[0]);
    // The request the host had taken waits again, after the one that was waiting.
    try std.testing.expectEqual(2, nb.pending_len);
    try std.testing.expectEqual(3, nb.take().?.id);
    try std.testing.expectEqual(5, nb.take().?.id);
    try std.testing.expectEqual(0x2000, nb.requests[5].pieces[0].offset);
    try std.testing.expectEqual(null, nb.take());
    try std.testing.expectEqual(7, n.net.transport.regs.status);
    try std.testing.expectEqual(128, n.p9.transport.regs.queues[0].num);
    try std.testing.expectEqual(3, n.p9.generation);
    try std.testing.expectEqual(65536, c.server.msize);
    const ng = &n.gpu;
    try std.testing.expectEqual(g.resources, ng.resources);
    try std.testing.expectEqual(g.used, ng.used);
    try std.testing.expectEqual(g.cursor, ng.cursor);
    try std.testing.expectEqual(.{ 800, 600 }, .{ ng.mode[0], ng.mode[1] });
    try std.testing.expectEqualSlices(u8, a.pool[gpu.unit .. 2 * gpu.unit], c.pool[gpu.unit .. 2 * gpu.unit]);
    try std.testing.expectEqualSlices(u8, a.pool[3 * gpu.unit ..], c.pool[3 * gpu.unit ..]);
    try std.testing.expect(std.mem.allEqual(u8, c.pool[2 * gpu.unit ..][0..gpu.unit], 0));
    // The display the page reads, rebuilt: the scanout all damaged, the cursor as it was.
    const d = c.display;
    try std.testing.expectEqual(0x1000, d.pool);
    try std.testing.expectEqual(.{ 1, gpu.unit, 4, 2, 16 }, .{ d.enabled, d.pixels, d.width, d.height, d.stride });
    try std.testing.expectEqual(.{ 0, 0, 4, 2 }, .{ d.dirty_x0, d.dirty_y0, d.dirty_x1, d.dirty_y1 });
    try std.testing.expectEqual(0x55, d.cursor[5]);
    try std.testing.expectEqual(1, d.cursor_visible);
    try std.testing.expectEqual(0, d.lock);
    try std.testing.expect(d.serial != 0);
    const nt = &n.inputs[1];
    try std.testing.expectEqual(.{ 0, 2, 1 }, .{ nt.head, nt.len, nt.select });
    try std.testing.expectEqual(100, nt.ring[0].value);
    try std.testing.expectEqual(input.Kind.mouse, n.inputs[2].kind);

    // The restored vCPU runs on: `b .` at its PC (EL0, MMU off).
    std.mem.writeInt(u32, c.t.ram[0x4000..][0..4], 0x14000000, .little);
    c.t.state.el = 1;
    try std.testing.expectEqual(machine.Stop.self_loop, c.t.run(10));
}

test "a display's large pool: snapshots as a machine without it saves them, until a large mode is in use" {
    // (Not the testing allocator, which fills what it hands out: the pools stay untouched memory.)
    const gpa = std.heap.page_allocator;
    const base = try Rig.createSized(gpa, 1, false, gpu.base_units);
    defer base.destroy(gpa);
    const large = try Rig.createSized(gpa, 1, false, gpu.max_units);
    defer large.destroy(gpa);
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    var why_buf: [256]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    const four_k = gpu.max_mode_width * gpu.max_mode_height * 4 / gpu.unit;

    // The same resource in both: the same snapshot, which loads into both.
    for ([_]Rig{ base, large }) |r| {
        r.t.machine.gpu.resources[0] = .{ .id = 1, .width = 32, .height = 32, .pixels = gpu.base_units - 1, .pixel_units = 1 };
        r.t.machine.gpu.used[gpu.base_units / 64 - 1] = 1 << 63;
    }
    var saved = try save(&base.t.machine, base.parts(&states), 0, test_image, 0, buf);
    const small_snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(small_snap);
    saved = try save(&large.t.machine, large.parts(&states), 0, test_image, 0, buf);
    try std.testing.expectEqualSlices(u8, small_snap, buf[0..saved.len]);
    for ([_]Rig{ base, large }) |r| {
        const units = r.t.machine.gpu.units;
        r.t.machine.gpu.used = @splat(0);
        r.t.machine.gpu.resources[0] = .{};
        _ = try load(&r.t.machine, r.parts(&states), test_image, small_snap, buf, &why);
        try std.testing.expectEqual(units, r.t.machine.gpu.units);
        try std.testing.expectEqual(1, r.t.machine.gpu.unitsUsed());
        try std.testing.expectEqual(1, r.t.machine.gpu.count());
    }

    // The mode alone, then a buffer above the usual pool's size (a run of its own: a unit after the
    // first resource's is free): only the large one takes it.
    const g = &large.t.machine.gpu;
    for ([_]bool{ false, true }) |buffer| {
        if (buffer) {
            try std.testing.expect(g.resize(800, 600));
            g.resources[1] = .{ .id = 2, .width = gpu.max_mode_width, .height = gpu.max_mode_height, .pixels = gpu.base_units + 1, .pixel_units = four_k };
            for (gpu.base_units + 1..gpu.base_units + 1 + four_k) |i| g.used[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        } else {
            try std.testing.expect(!base.t.machine.gpu.resize(gpu.max_mode_width, gpu.max_mode_height));
            try std.testing.expect(g.resize(gpu.max_mode_width, gpu.max_mode_height));
        }
        const mode = g.mode;
        const used = g.used;
        saved = try save(&large.t.machine, large.parts(&states), 0, test_image, 0, buf);
        try std.testing.expectEqual(small_snap.len + (gpu.max_units - gpu.base_units) / 8 + @as(usize, if (buffer) @sizeOf(Run) else 0), saved.len);
        const snap = try gpa.dupe(u8, buf[0..saved.len]);
        defer gpa.free(snap);
        why = .fixed(&why_buf);
        try std.testing.expectError(error.Mismatch, load(&base.t.machine, base.parts(&states), test_image, snap, buf, &why));
        try std.testing.expectEqualStrings("the snapshot's display is larger than 2560x1600, and this machine's is not set up for that", why.buffered());
        g.used = @splat(0);
        g.resources = @splat(.{});
        g.mode = .{ 640, 480 };
        _ = try load(&large.t.machine, large.parts(&states), test_image, snap, buf, &why);
        try std.testing.expectEqual(mode, g.mode);
        try std.testing.expectEqual(used, g.used);
    }
}

/// PSCI CPU_ON of vCPU `index` at RAM + 0x80 (a PSCI return code).
fn psciOn(m: *Machine, index: u32) i64 {
    return m.cpuOn(index, machine.ram_base + 0x80, 9);
}

test "load refuses snapshots of other machines, images and builds, and damaged ones" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 2, true);
    defer a.destroy(gpa);
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(&a.t.machine, a.parts(&states), 0x010203, test_image, 0, buf);
    const snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(snap);

    const Case = struct {
        n_cpus: u32 = 2,
        net: bool = true,
        image: [32]u8 = test_image,
        /// Changes the snapshot.
        edit: ?*const fn ([]u8) void = null,
        err: LoadError,
        why: []const u8 = "",
    };
    const edits = struct {
        fn magic_(b: []u8) void {
            b[0] = 'x';
        }
        fn layout_(b: []u8) void {
            b[@offsetOf(Header, "layout")] ^= 1;
        }
        fn format_(b: []u8) void {
            b[@offsetOf(Header, "format")] += 1;
        }
        fn crc_(b: []u8) void {
            b[header_len + 9] ^= 0x40;
        }
        fn truncate(b: []u8) void {
            std.mem.writeInt(u32, b[@offsetOf(Header, "sections_len")..][0..4], @intCast(b.len), .little);
        }
    };
    const cases = [_]Case{
        .{ .n_cpus = 1, .err = error.Mismatch, .why = "the snapshot has 2 vCPUs, this machine 1" },
        .{ .net = false, .err = error.Mismatch, .why = "the snapshot's devices are blk(2048 sectors) scsi(CD drives: 1) net p9 gpu keyboard tablet mouse, this machine's blk(2048 sectors) scsi(CD drives: 1) p9 gpu keyboard tablet mouse" },
        .{ .image = @splat(1), .err = error.Mismatch, .why = "the snapshot is of another image" },
        .{ .edit = edits.magic_, .err = error.Corrupt },
        .{ .edit = edits.layout_, .err = error.Mismatch, .why = "the snapshot is of an engine build that saves the machine another way" },
        .{ .edit = edits.format_, .err = error.Mismatch, .why = "the snapshot is of an engine build that saves the machine another way" },
        .{ .edit = edits.crc_, .err = error.Corrupt },
        .{ .edit = edits.truncate, .err = error.Corrupt },
    };
    for (cases) |case| {
        const c = try Rig.create(gpa, case.n_cpus, case.net);
        defer c.destroy(gpa);
        const bytes = try gpa.dupe(u8, snap);
        defer gpa.free(bytes);
        if (case.edit) |f| f(bytes);
        var why_buf: [256]u8 = undefined;
        var why: std.Io.Writer = .fixed(&why_buf);
        var c_states: [smp.max_cpus]*State = undefined;
        try std.testing.expectError(case.err, load(&c.t.machine, c.parts(&c_states), case.image, bytes, buf, &why));
        try std.testing.expect(std.mem.startsWith(u8, why.buffered(), case.why));
    }
    // Another device is one too many; only the power button's keyboard may be new (below).
    const extra = try Rig.create(gpa, 2, true);
    defer extra.destroy(gpa);
    try std.testing.expect(extra.t.machine.attachConsole());
    var extra_buf: [256]u8 = undefined;
    var extra_why: std.Io.Writer = .fixed(&extra_buf);
    var extra_states: [smp.max_cpus]*State = undefined;
    try std.testing.expectError(error.Mismatch, load(&extra.t.machine, extra.parts(&extra_states), test_image, snap, buf, &extra_why));
    // A machine with other RAM.
    const t = try machine.TestMachine.create(gpa, 2 << 20);
    defer t.destroy(gpa);
    var why_buf: [256]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    var one = [_]*State{&t.state};
    try std.testing.expectError(error.Mismatch, load(&t.machine, .{ .cpus = &one }, test_image, snap, buf, &why));
    try std.testing.expectEqualStrings("the snapshot has 2 vCPUs, this machine 1", why.buffered());
}

test "load refuses what no machine saves: requests outside RAM, loops, numbers later code trusts" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 2, true);
    defer a.destroy(gpa);
    std.debug.assert(a.t.machine.attachConsole());
    const c = try Rig.create(gpa, 2, true);
    defer c.destroy(gpa);
    std.debug.assert(c.t.machine.attachConsole());
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);

    const T = struct {
        const ram_len = 1 << 20;
        const max = std.math.maxInt(u64);

        /// A machine with requests, a name tree and pictures, as `load` takes it.
        fn set(r: Rig) void {
            const m = &r.t.machine;
            const s = &r.t.state;
            s.insns = 1000;
            s.timer = .{ .base = 5000, .base_insns = 400 };
            m.halted = 0;
            m.counter_floor = 0;
            m.gic.cpus[0].n_running = 0;
            m.rtc.offset = -42;
            const b = &m.blks[0];
            b.generation = 2;
            b.transport.regs = .{};
            // (Rings outside RAM are the guest's business.)
            b.transport.regs.queues[0] = .{ .num = blk.queue_max, .ready = true, .desc = max, .driver = max - 15, .device = max - 4095 };
            for (&b.requests) |*q| q.state = .free;
            const two = [_]queue.Piece{ .{ .offset = 0x1000, .len = 512 }, .{ .offset = ram_len - 1536, .len = 1536 } };
            b.requests[1] = .{ .id = 0x201, .kind = blk.t_in, .sector = 2048 - 4, .len = 2048, .n_pieces = 2, .pieces = undefined, .head = 1, .state = .pending, .status = ram_len - 1 };
            b.requests[1].pieces[0..2].* = two;
            b.requests[2] = b.requests[1];
            b.requests[2].id = 0x202;
            b.requests[2].kind = blk.t_out;
            b.requests[2].state = .taken;
            b.requests[3] = .{ .id = 0x203, .kind = blk.t_flush, .sector = max, .len = 0, .n_pieces = 0, .pieces = undefined, .head = 1, .state = .pending, .status = 0 };
            b.requests[4] = .{ .id = 0x204, .kind = blk.t_discard, .sector = 0, .len = 2048 * 512, .n_pieces = 0, .pieces = undefined, .head = 1, .state = .pending, .status = 0 };
            b.pending[0..3].* = .{ 3, 1, 4 };
            b.pending_head = 0;
            b.pending_len = 3;
            // Fid 7 on "d/f" (nodes 5 and 9), fid 8 open on "g" (node 6), which is gone.
            const v = r.server;
            v.init();
            node(v, 5, 0, .linked, "d", 1, 0);
            node(v, 9, 5, .linked, "f", 1, 0);
            node(v, 6, 0, .detached, "g", 1, 1);
            v.nodes[0].refs = 3;
            v.fids[0] = .{ .fid = 7, .node = 9, .used = true };
            v.fids[1] = .{ .fid = 8, .node = 6, .used = true, .open = true };
            v.n_fids = 2;
            // Resource 7, 64 x 32 (2 units), with a backing (1 unit), shown; resource 8 without.
            const g = &m.gpu;
            g.mode = .{ 640, 480 };
            g.resources[0] = .{ .id = 7, .width = 64, .height = 32, .pixels = 1, .pixel_units = 2, .has_backing = true, .entries = 7, .entry_units = 1, .n_entries = 256 };
            g.resources[1] = .{ .id = 8, .width = 1, .height = 1, .pixels = 5, .pixel_units = 1 };
            g.used[0] = 0b1010_0110;
            g.scanout = .{ .resource = 7, .rect = .{ .x = 1, .y = 2, .w = 63, .h = 30 } };
            m.console.ctrl_len = 0;
        }

        fn node(v: *p9.Server, i: u32, parent: u32, st: @FieldType(p9.Node, "state"), name: []const u8, refs: u32, opens: u32) void {
            v.nodes[i] = .{ .parent = parent, .next = 0, .refs = refs, .opens = opens, .qid = i, .kind = .dir, .state = st, .name_len = @intCast(name.len), .name = undefined };
            @memcpy(v.nodes[i].name[0..name.len], name);
        }

        fn request(r: Rig, i: usize) *blk.Request {
            return &r.t.machine.blks[0].requests[i];
        }

        // The disk's requests.
        fn pieceBeyondRam(r: Rig) void {
            request(r, 1).pieces[1].offset += 1;
        }
        fn pieceFarAway(r: Rig) void {
            request(r, 1).pieces[0].offset = 1 << 33;
        }
        fn pieceOverflows(r: Rig) void {
            request(r, 1).pieces[0].offset = max - 511;
        }
        fn writeBeyondRam(r: Rig) void {
            request(r, 2).pieces[0].offset = ram_len;
        }
        fn totalTooLong(r: Rig) void {
            request(r, 1).len += 512;
        }
        fn totalTooShort(r: Rig) void {
            request(r, 1).len -= 512;
        }
        fn halfSector(r: Rig) void {
            request(r, 1).pieces[0].len -= 1;
            request(r, 1).len -= 1;
        }
        fn beyondDisk(r: Rig) void {
            request(r, 1).sector += 1;
        }
        fn sectorOverflows(r: Rig) void {
            request(r, 1).sector = max;
        }
        fn tooManyPieces(r: Rig) void {
            request(r, 1).n_pieces = blk.seg_max + 1;
        }
        fn flushWithData(r: Rig) void {
            request(r, 3).n_pieces = 1;
            request(r, 3).pieces[0] = .{ .offset = 0, .len = 0 };
        }
        fn discardBeyondDisk(r: Rig) void {
            request(r, 4).sector = 1;
        }
        fn otherKind(r: Rig) void {
            request(r, 1).kind = blk.t_get_id;
        }
        fn otherId(r: Rig) void {
            request(r, 1).id = 0x202;
        }
        fn oldId(r: Rig) void {
            request(r, 1).id = 0x101;
        }
        fn statusBeyondRam(r: Rig) void {
            request(r, 1).status = ram_len;
        }
        fn waitsTwice(r: Rig) void {
            r.t.machine.blks[0].pending[2] = 1;
        }
        fn neverWaits(r: Rig) void {
            r.t.machine.blks[0].pending_len = 2;
        }
        // The queues.
        fn oddQueue(r: Rig) void {
            r.t.machine.net.transport.regs.queues[0].num = 100;
        }
        fn largeQueue(r: Rig) void {
            r.t.machine.blks[0].transport.regs.queues[0].num = 2 * blk.queue_max;
        }
        fn readyWithoutSize(r: Rig) void {
            r.t.machine.p9.transport.regs.queues[0] = .{ .ready = true };
        }
        // The shared directory.
        fn itsOwnParent(r: Rig) void {
            // (Counted right: its own reference in place of the fid's.)
            r.server.nodes[9].parent = 9;
            r.server.nodes[9].refs = 2;
            r.server.nodes[5].refs = 0;
        }
        fn parentsInALoop(r: Rig) void {
            r.server.nodes[5].parent = 9;
            r.server.nodes[9].refs = 2;
            r.server.nodes[0].refs = 2;
        }
        fn noParent(r: Rig) void {
            r.server.nodes[9].parent = 10;
        }
        fn parentOutside(r: Rig) void {
            r.server.nodes[9].parent = p9.node_max;
        }
        fn parentFarOutside(r: Rig) void {
            r.server.nodes[9].parent = std.math.maxInt(u32);
        }
        fn upwards(r: Rig) void {
            node(r.server, 9, 5, .linked, "..", 1, 0);
        }
        fn aPath(r: Rig) void {
            node(r.server, 9, 5, .linked, "a/b", 1, 0);
        }
        fn noName(r: Rig) void {
            node(r.server, 9, 5, .linked, "", 1, 0);
        }
        fn rootNamed(r: Rig) void {
            node(r.server, 0, 0, .linked, "r", 3, 0);
        }
        fn rootGone(r: Rig) void {
            r.server.nodes[0].state = .detached;
        }
        fn tooFewRefs(r: Rig) void {
            r.server.nodes[5].refs = 0;
        }
        fn tooManyRefs(r: Rig) void {
            r.server.nodes[9].refs = 2;
        }
        fn notOpen(r: Rig) void {
            r.server.nodes[6].opens = 0;
        }
        fn sameFid(r: Rig) void {
            r.server.fids[1].fid = 7;
        }
        fn fidOfNothing(r: Rig) void {
            r.server.fids[0].node = 3;
        }
        fn fidOutside(r: Rig) void {
            r.server.fids[0].node = p9.node_max;
        }
        fn tinyMessages(r: Rig) void {
            r.server.msize = 7;
        }
        // The display.
        fn pixelsOutside(r: Rig) void {
            r.t.machine.gpu.resources[0].pixels = std.math.maxInt(u32);
        }
        fn tooFewUnits(r: Rig) void {
            r.t.machine.gpu.resources[0].height = 33;
        }
        fn huge(r: Rig) void {
            r.t.machine.gpu.resources[0].width = std.math.maxInt(u32);
        }
        fn sharedUnits(r: Rig) void {
            r.t.machine.gpu.resources[1].pixels = 2;
        }
        fn unitsNotInUse(r: Rig) void {
            r.t.machine.gpu.used[0] = 0b1010_0010;
        }
        fn longTable(r: Rig) void {
            r.t.machine.gpu.resources[0].n_entries = 257;
        }
        fn scanoutOutside(r: Rig) void {
            r.t.machine.gpu.scanout.rect.x = 2;
        }
        fn scanoutOverflows(r: Rig) void {
            r.t.machine.gpu.scanout.rect.y = std.math.maxInt(u32);
        }
        fn scanoutOfNothing(r: Rig) void {
            r.t.machine.gpu.scanout.resource = 9;
        }
        fn hugeMode(r: Rig) void {
            r.t.machine.gpu.mode[0] = std.math.maxInt(u32);
        }
        // The vCPUs, their timers, the GIC, the clock, counters.
        fn morePstate(r: Rig) void {
            r.t.state.il = 4;
        }
        fn el0OnItsOther(r: Rig) void {
            r.t.state.el = 0;
            r.t.state.spsel = 1;
        }
        fn noRate(r: Rig) void {
            r.t.state.timer.rate = 0;
        }
        fn highSpeed(r: Rig) void {
            r.t.state.timer.speed = max;
        }
        fn counterEnds(r: Rig) void {
            r.t.state.timer.base = max - 10;
        }
        fn counterStartsLater(r: Rig) void {
            r.t.state.timer.base_insns = 1001;
        }
        fn insnsEnd(r: Rig) void {
            r.t.state.insns = max;
            r.t.state.timer.base_insns = max;
        }
        fn floorEnds(r: Rig) void {
            r.t.machine.counter_floor = max;
        }
        fn runningTooMany(r: Rig) void {
            r.t.machine.gic.cpus[0].n_running = 17;
        }
        fn clockFarOff(r: Rig) void {
            r.t.machine.rtc.offset = std.math.maxInt(i64) / 2;
        }
        fn countedAll(r: Rig) void {
            r.t.machine.console.stats.kicks = max;
        }
    };
    inline for (.{ "", "pieceBeyondRam", "pieceFarAway", "pieceOverflows", "writeBeyondRam", "totalTooLong", "totalTooShort", "halfSector", "beyondDisk", "sectorOverflows", "tooManyPieces", "flushWithData", "discardBeyondDisk", "otherKind", "otherId", "oldId", "statusBeyondRam", "waitsTwice", "neverWaits", "oddQueue", "largeQueue", "readyWithoutSize", "itsOwnParent", "parentsInALoop", "noParent", "parentOutside", "parentFarOutside", "upwards", "aPath", "noName", "rootNamed", "rootGone", "tooFewRefs", "tooManyRefs", "notOpen", "sameFid", "fidOfNothing", "fidOutside", "tinyMessages", "pixelsOutside", "tooFewUnits", "huge", "sharedUnits", "unitsNotInUse", "longTable", "scanoutOutside", "scanoutOverflows", "scanoutOfNothing", "hugeMode", "morePstate", "el0OnItsOther", "noRate", "highSpeed", "counterEnds", "counterStartsLater", "insnsEnd", "floorEnds", "runningTooMany", "clockFarOff", "countedAll", "" }) |name| {
        errdefer std.debug.print("case {s}\n", .{name});
        const m = &a.t.machine;
        m.resetDevices();
        m.console.stats = .{};
        a.t.state = .{};
        T.set(a);
        if (name.len > 0) @field(T, name)(a);
        var states: [smp.max_cpus]*State = undefined;
        const saved = try save(m, a.parts(&states), 0, test_image, 0, buf);
        const snap = try gpa.dupe(u8, buf[0..saved.len]);
        defer gpa.free(snap);
        var why: std.Io.Writer = .fixed(&.{});
        const loaded = load(&c.t.machine, c.parts(&states), test_image, snap, buf, &why);
        if (name.len > 0) {
            try std.testing.expectError(error.Corrupt, loaded);
            continue;
        }
        _ = try loaded;
        const b = &c.t.machine.blks[0];
        for ([_]u32{ 0x203, 0x201, 0x204, 0x202 }) |id| try std.testing.expectEqual(id, b.take().?.id);
        try std.testing.expectEqual(null, b.take());
        try std.testing.expectEqual(4, c.server.nodeCount());
        try std.testing.expectEqual(2, c.server.fidCount());
    }
}

test "a guest from a snapshot older than PAN stays without it" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 1, false);
    defer a.destroy(gpa);
    const s = &a.t.state;
    // As an older build saved it: PSTATE.PAN and SPSR_EL1.PAN 0, SCTLR_EL1.SPAN (RES1) always set.
    s.el = 0;
    s.spsel = 0;
    s.set(.sctlr_el1, 0x30d0_0800);
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(&a.t.machine, a.parts(&states), 0, test_image, 0, buf);
    const snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(snap);
    s.pan = 1;
    s.set(.sctlr_el1, sysreg.sctlr_res1);
    var why: std.Io.Writer = .fixed(&.{});
    _ = try load(&a.t.machine, a.parts(&states), test_image, snap, buf, &why);
    try std.testing.expectEqual(0, s.pan);
    exception.takeSync(s, .svc, 0, s.pc);
    try std.testing.expectEqual(.{ 1, 0 }, .{ s.el, s.pan });
}

test "load masks the bits of system registers that a guest can't set" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 1, false);
    defer a.destroy(gpa);
    const s = &a.t.state;
    const mpidr = s.get(.mpidr_el1);
    for (&s.regs) |*r| r.* = std.math.maxInt(u64);
    s.set(.mpidr_el1, mpidr);
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(&a.t.machine, a.parts(&states), 0, test_image, 0, buf);
    const snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(snap);
    var why: std.Io.Writer = .fixed(&.{});
    _ = try load(&a.t.machine, a.parts(&states), test_image, snap, buf, &why);
    try std.testing.expectEqual(~@as(u64, 0x7ff), s.get(.vbar_el1));
    try std.testing.expectEqual(state.daif_all, s.get(.daif));
    try std.testing.expectEqual(0xf000_0000, s.get(.nzcv));
    try std.testing.expectEqual(std.math.maxInt(u64), s.get(.elr_el1));
    try std.testing.expectEqual(mpidr, s.get(.mpidr_el1));
}

test "a value read from a snapshot is one of its type" {
    var r: Reader = .{ .buf = &.{ 1, 2, 10, 11 } };
    try std.testing.expectEqual(true, try r.value(bool));
    try std.testing.expectError(error.Corrupt, r.value(bool));
    try std.testing.expectEqual(.sound, try r.value(SlotKind));
    try std.testing.expectError(error.Corrupt, r.value(SlotKind));
    // Inside structs and arrays, and an enum with gaps.
    var res = std.mem.toBytes([2]gpu.Resource{ .{ .id = 1, .format = .r8g8b8x8 }, .{} });
    r = .{ .buf = &res };
    try std.testing.expectEqual(.r8g8b8x8, (try r.value([2]gpu.Resource))[0].format);
    const second = @sizeOf(gpu.Resource);
    res[second + @offsetOf(gpu.Resource, "format")] = 5;
    r = .{ .buf = &res };
    try std.testing.expectError(error.Corrupt, r.value([2]gpu.Resource));
    res[second + @offsetOf(gpu.Resource, "format")] = 1;
    res[second + @offsetOf(gpu.Resource, "has_backing")] = 0x80;
    r = .{ .buf = &res };
    try std.testing.expectError(error.Corrupt, r.value([2]gpu.Resource));
}

test "a header with an unknown device, and lists longer than their section" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 1, false);
    defer a.destroy(gpa);
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(&a.t.machine, a.parts(&states), 0, test_image, 0, buf);
    const snap = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(snap);
    const kind = @offsetOf(Header, "config") + @offsetOf(Config, "slots") + 2 * @sizeOf(Slot);
    // The last sections: the two page lists, both empty.
    const pool = snap.len - 4;
    for ([_][2]usize{ .{ kind, 0xee }, .{ pool, 1 }, .{ pool + 3, 0x20 } }) |change| {
        const at, const v = change;
        const bytes = try gpa.dupe(u8, snap);
        defer gpa.free(bytes);
        bytes[at] = @intCast(v);
        std.mem.writeInt(u32, bytes[@offsetOf(Header, "sections_crc")..][0..4], crc(bytes[header_len..]), .little);
        var why_buf: [256]u8 = undefined;
        var why: std.Io.Writer = .fixed(&why_buf);
        try std.testing.expectError(error.Corrupt, load(&a.t.machine, a.parts(&states), test_image, bytes, buf, &why));
    }
}

test "a machine with a power button resumes a snapshot from before it had one" {
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    // As worker.js sets a machine without a display up: a disk, the terminals, then the keyboard.
    const create = struct {
        fn f(a: std.mem.Allocator, button: bool) !*machine.TestMachine {
            const t = try machine.TestMachine.create(a, 1 << 20);
            errdefer t.destroy(a);
            try std.testing.expect(t.machine.attachDisk(2048, false) != null);
            try std.testing.expect(t.machine.attachConsole());
            if (button) try std.testing.expectEqual(0, t.machine.attachInput(.keyboard));
            return t;
        }
    }.f;
    const before = try create(gpa, false);
    defer before.destroy(gpa);
    before.machine.console.transport.regs.status = 7;
    var states = [_]*State{&before.state};
    const old = try gpa.dupe(u8, buf[0..(try save(&before.machine, .{ .cpus = &states }, 1, test_image, 0, buf)).len]);
    defer gpa.free(old);

    const now = try create(gpa, true);
    defer now.destroy(gpa);
    const button = &now.machine.inputs[0];
    try std.testing.expectEqual(machine.virtio_irq + 2, button.transport.irq);
    button.transport.regs.status = mmio.status_driver_ok;
    var why_buf: [256]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    var now_states = [_]*State{&now.state};
    _ = try load(&now.machine, .{ .cpus = &now_states }, test_image, old, buf, &why);
    try std.testing.expectEqual(7, now.machine.console.transport.regs.status);
    // No driver there: a press doesn't arrive, and the page asks the guest another way.
    const press = [_]input.Event{ .{ .type = input.ev_key, .code = input.key_power, .value = 1 }, .{ .type = input.ev_syn, .code = input.syn_report, .value = 0 } };
    try std.testing.expect(!button.send(&press));

    // Its own snapshots hold the button; a machine without one doesn't load them.
    button.transport.regs.status = mmio.status_driver_ok;
    const new = try gpa.dupe(u8, buf[0..(try save(&now.machine, .{ .cpus = &now_states }, 1, test_image, 0, buf)).len]);
    defer gpa.free(new);
    const again = try create(gpa, true);
    defer again.destroy(gpa);
    var again_states = [_]*State{&again.state};
    _ = try load(&again.machine, .{ .cpus = &again_states }, test_image, new, buf, &why);
    try std.testing.expect(again.machine.inputs[0].send(&press));
    try std.testing.expectError(error.Mismatch, load(&before.machine, .{ .cpus = &states }, test_image, new, buf, &why));
    try std.testing.expectEqualStrings("the snapshot's devices are blk(2048 sectors) console keyboard, this machine's blk(2048 sectors) console", why.buffered());
}

test "the sound card and the power button: which snapshots from before them load" {
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    // As worker.js sets a machine without a display up: a disk, the terminals, the sound card, the button.
    const Has = struct { sound: bool, button: bool };
    const create = struct {
        fn f(a: std.mem.Allocator, has: Has) !*machine.TestMachine {
            const t = try machine.TestMachine.create(a, 1 << 20);
            errdefer t.destroy(a);
            try std.testing.expect(t.machine.attachDisk(2048, false) != null);
            try std.testing.expect(t.machine.attachConsole());
            if (has.sound) try std.testing.expect(t.machine.attachSound());
            if (has.button) try std.testing.expectEqual(0, t.machine.attachInput(.keyboard));
            return t;
        }
    }.f;
    const all = [_]Has{ .{ .sound = false, .button = false }, .{ .sound = false, .button = true }, .{ .sound = true, .button = false }, .{ .sound = true, .button = true } };
    for (all) |saved| for (all) |now| {
        const a = try create(gpa, saved);
        defer a.destroy(gpa);
        a.machine.console.transport.regs.status = 7;
        if (saved.sound) a.machine.sound.transport.regs.status = 3;
        var a_states = [_]*State{&a.state};
        const snap = try gpa.dupe(u8, buf[0..(try save(&a.machine, .{ .cpus = &a_states }, 1, test_image, 0, buf)).len]);
        defer gpa.free(snap);
        const b = try create(gpa, now);
        defer b.destroy(gpa);
        var b_states = [_]*State{&b.state};
        var why_buf: [256]u8 = undefined;
        var why: std.Io.Writer = .fixed(&why_buf);
        const loaded = load(&b.machine, .{ .cpus = &b_states }, test_image, snap, buf, &why);
        // The button may be new, the sound card not: the page gives a machine one only if the snapshot's had it.
        if (saved.sound == now.sound and (now.button or !saved.button)) {
            _ = try loaded;
            try std.testing.expectEqual(7, b.machine.console.transport.regs.status);
            if (now.sound) try std.testing.expectEqual(3, b.machine.sound.transport.regs.status);
        } else try std.testing.expectError(error.Mismatch, loaded);
    };
}

test "save fails cleanly when the buffer is too small" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 1, false);
    defer a.destroy(gpa);
    var buf: [4096]u8 align(16) = undefined;
    var states: [smp.max_cpus]*State = undefined;
    try std.testing.expectError(error.NoSpace, save(&a.t.machine, a.parts(&states), 1, test_image, 0, &buf));
}

// A change here isn't a mistake, but users have snapshots of the builds before. `layout`: they only
// get the disk of those back, so change a saved type only if it's worth that. Otherwise ("Other
// builds" at the top): raise `format_version` if an old snapshot would now be read wrongly, or if a
// guest from before would miss something. Then put the new text in here.
test "what snapshots hold and what a resumed guest relies on: raise format_version, or confirm" {
    const gpa = std.testing.allocator;
    const a = try Rig.create(gpa, 1, true);
    defer a.destroy(gpa);
    const m = &a.t.machine;
    try std.testing.expect(m.attachConsole());
    try std.testing.expect(m.attachSound());
    const buf = try gpa.alignedAlloc(u8, .@"16", 4 << 20);
    defer gpa.free(buf);
    var states: [smp.max_cpus]*State = undefined;
    const saved = try save(m, a.parts(&states), 0, test_image, 0, buf);
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const w = &text.writer;
    try w.print("format {d}, layout {x:0>16}\nsections:", .{ format_version, layout });
    var r: Reader = .{ .buf = buf[header_len..saved.len] };
    while (r.at < r.buf.len) {
        const tag = r.buf[r.at..][0..4];
        try w.print(" {s} {d}", .{ std.mem.trimEnd(u8, tag, " "), (try r.section(tag)).buf.len });
    }
    // What the guest found: the memory map and interrupts, the CPU, the devices' features.
    try w.print("\nmap: {x} {x} {x} {x} {x} {d} {d}\ncpu: {x} {x} {x} {d}", .{
        machine.gic_dist_base,     machine.gic_cpu_base, machine.vmgenid_base, machine.virtio_base, machine.ram_base,
        machine.vmgenid_irq,       machine.virtio_irq,   sysreg.midr,          sysreg.ctr,          sysreg.dczid,
        @as(u32, timer.frequency),
    });
    for (1..8) |crm| for (0..8) |op2| {
        const id = sysreg.idRegister(@intCast(crm), @intCast(op2));
        if (id != 0) try w.print(" {d}.{d}={x}", .{ crm, op2, id });
    };
    try w.writeAll("\nfeatures:");
    for ([_]*const mmio.Transport{
        &m.blks[0].transport, &m.scsi.transport, &m.net.transport, &m.p9.transport, &m.gpu.transport, &m.inputs[0].transport, &m.console.transport, &m.sound.transport,
    }) |t| try w.print(" {d}:{x}", .{ t.backend.device_id, t.backend.features });
    try std.testing.expectEqualStrings(
        \\format 1, layout 350be5cc991befa4
        \\sections: mach 13 cpu 1199 gic 1616 uart 40 rtc 28 blk 320 scsi 348 net 288 9p 375 gpu 22026 inpt 330 inpt 330 inpt 330 cons 426 snd 298 ram 4 pool 4
        \\map: 8000000 8010000 9020000 a000000 40000000 35 48
        \\cpu: f0570 b444c004 4 62500000 4.0=1100000000110011 5.0=101006 6.0=11100110212120 6.1=211001 7.0=f000025 7.1=200000 7.2=1000000000000000
        \\features: 2:110006246 8:110000000 1:1100199a3 9:110000001 16:110000002 18:110000000 3:110000002 25:110000000
    , text.written());
}
