//! Architectural state of one vCPU.
//!
//! Nothing in the engine keeps CPU state in globals: every function gets the `State` it works on,
//! so each vCPU worker can run its own `State` on the shared memory.

const std = @import("std");
const Timer = @import("../dev/timer.zig").Timer;

/// Registers as the IR names them. X0–X30 come first, so `regs[n]` is Xn. After them come SP,
/// NZCV and the system registers that are plain storage: the decoder lowers MRS/MSR of those to
/// `get`/`set` (cpu/sysreg.zig), so JIT code keeps them in locals like any other register.
pub const Reg = enum(u8) {
    sp = 31,
    /// The condition flags in their PSTATE position: N = bit 31, Z = 30, C = 29, V = 28.
    nzcv = 32,
    /// PSTATE.{D,A,I,F} in their SPSR position (bits 9:6).
    daif,
    /// The banked stack pointers. The current one lives in `sp`; its bank is stale until the
    /// stack pointer is switched (exception.zig `selectSp`).
    sp_el0,
    sp_el1,
    elr_el1,
    spsr_el1,
    esr_el1,
    far_el1,
    vbar_el1,
    sctlr_el1,
    tcr_el1,
    ttbr0_el1,
    ttbr1_el1,
    mair_el1,
    contextidr_el1,
    cpacr_el1,
    par_el1,
    tpidr_el0,
    tpidrro_el0,
    tpidr_el1,
    mdscr_el1,
    csselr_el1,
    /// Only `simd` ops access FPCR and FPSR (not `get`/`set`): FP instructions update FPSR in
    /// `State` behind the JIT's back.
    fpcr,
    fpsr,
    cntkctl_el1,
    /// The exclusive monitor (cpu/exclusive.zig): the address the last load-exclusive marked
    /// (`excl_none` if none) and the value(s) it loaded.
    excl_addr,
    excl_lo,
    excl_hi,
    /// Read-only: the vCPU's affinity (set at reset).
    mpidr_el1,
    _,

    pub const count = @intFromEnum(Reg.mpidr_el1) + 1;

    /// General-purpose register Xn (n < 31; register number 31 means XZR or SP, which the
    /// decoder resolves per encoding).
    pub fn x(n: u5) Reg {
        std.debug.assert(n < 31);
        return @enumFromInt(n);
    }
};

/// PSTATE bits in SPSR positions.
pub const daif_d = 1 << 9;
pub const daif_a = 1 << 8;
pub const daif_i = 1 << 7;
pub const daif_f = 1 << 6;
pub const daif_all = daif_d | daif_a | daif_i | daif_f;

/// `Reg.excl_addr` when no address is marked for exclusive access.
pub const excl_none = std.math.maxInt(u64);

/// The JIT's per-EL lookup tables in front of the TLB, filled by interpreted accesses that
/// translate to plain RAM (vm/machine.zig): direct-mapped by VA page, they answer "is this page
/// plain RAM that the EL may read (write), and where is it". They aren't ASID-tagged: they hold
/// upper half (TTBR1) pages only if their mapping is global, so a new ASID or TTBR0 only drops
/// the lower half.
///
/// 4096 entries per EL, and an index with higher VA bits folded in (`index`): with 1024 entries
/// indexed by the low bits of the page number, most of the kernel's misses in fork and exec
/// were pages that had pushed each other out, and every miss costs JIT code a slow exit.
/// Dropping entries scans no more of the tables than it has to, so the size costs little
/// there: `flushLower` (every address space switch) only goes over the entries filled in the
/// lower half since the last time (`lower`), and `flushVa` only over those that can hold a
/// page of a mapping of the largest size filled in that half (`shift`), a single entry for
/// 4 KiB pages.
pub const FastTlb = extern struct {
    pub const entries = 4096;
    /// Tags never match a page address (whose low 12 bits are 0).
    pub const invalid: u64 = 1;
    /// The most lower-half fills `lower` lists; more and `flushLower` scans everything.
    pub const max_lower = 512;

    pub const Entry = extern struct {
        /// The VA page (address with the low 12 bits clear) if the EL may read it, else `invalid`.
        read: u64 = invalid,
        /// The same for writes.
        write: u64 = invalid,
        /// Added to a VA of the page, gives its offset into guest RAM.
        addend: u64 = 0,
        /// Clears the offset into the mapping (page or block) the page is from, for TLBI by VA.
        span: u64 = 0,

        fn page(e: Entry) ?u64 {
            if (e.read != invalid) return e.read;
            if (e.write != invalid) return e.write;
            return null;
        }
    };

    /// By the EL whose permissions apply (LDTR/STTR at EL1 use EL0's).
    el: [2][entries]Entry = @splat(@splat(.{})),
    /// The entries filled with a lower half page since `flushLower` (EL * `entries` + index),
    /// the first `n_lower` of them; `n_lower` > `max_lower` if there were more.
    lower: [max_lower]u16 = undefined,
    n_lower: u32 = 0,
    /// log2 of the largest mapping a page was filled from, per VA half (0 lower, 1 upper),
    /// since that half was last dropped: 12 (or less) if all were 4 KiB pages.
    shift: [2]u8 = .{ 0, 0 },

    /// The index of `va`'s entry: the VA page number, with the bits from `index_fold` up
    /// folded in. The low bits alone made pages 16 MiB apart share an entry, and the kernel uses
    /// such pages together: its image and the linear map's alias of it, or two slabs, so they
    /// pushed each other out on every access (in up to a third of the kernel's accesses that
    /// left JIT code, depending on where KASLR put things). The pages of a mapping of up to
    /// 2^`index_fold` bytes keep an aligned run of indices (`flushVa`).
    pub fn index(va: u64) usize {
        return @intCast((va >> 12 ^ va >> index_fold) & (entries - 1));
    }

    pub const index_fold = 24;

    /// Fills the entry of `va`'s page for `el` (all fills come here: `lower` and `shift` must
    /// know of them).
    pub fn fill(t: *FastTlb, el: u1, va: u64, entry: Entry) void {
        const i = index(va);
        t.el[el][i] = entry;
        const half: usize = @intCast(va >> 55 & 1);
        const shift: u8 = @intCast(64 - @clz(~entry.span));
        t.shift[half] = @max(t.shift[half], shift);
        if (half != 0) return;
        if (t.n_lower < max_lower) t.lower[t.n_lower] = @intCast(@as(usize, el) * entries + i);
        t.n_lower +|= 1;
    }

    pub fn flush(t: *FastTlb) void {
        t.el = @splat(@splat(.{}));
        t.n_lower = 0;
        t.shift = .{ 0, 0 };
    }

    /// Drops the lower half (TTBR0) pages.
    pub fn flushLower(t: *FastTlb) void {
        if (t.n_lower <= max_lower) {
            for (t.lower[0..t.n_lower]) |k| dropLower(&t.el[k / entries][k % entries]);
        } else for (&t.el) |*table| for (table) |*e| dropLower(e);
        t.n_lower = 0;
        t.shift[0] = 0;
    }

    fn dropLower(e: *Entry) void {
        const page = e.page() orelse return;
        if (page >> 55 & 1 == 0) e.* = .{};
    }

    /// Drops the pages of the mapping that contains `va` (sign-extended from bit 55), whatever
    /// their top byte (tagged addresses). A page of a mapping of 2^`shift` bytes is in one of
    /// the entries of that aligned run of pages.
    pub fn flushVa(t: *FastTlb, va: u64) void {
        const shift = @max(t.shift[@intCast(va >> 55 & 1)], 12);
        const n: usize = if (shift - 12 >= @ctz(@as(usize, entries))) entries else @as(usize, 1) << @intCast(shift - 12);
        const first = index(va) & ~(n - 1);
        for (&t.el) |*table| for (table[first..][0..n]) |*e| {
            const page = e.page() orelse continue;
            if ((page ^ va) & e.span & 0x00ff_ffff_ffff_ffff == 0) e.* = .{};
        };
    }
};

/// JIT code reads and writes the fields at fixed offsets (jit/emit.zig), so the layout is part of
/// the JIT ABI.
pub const State = extern struct {
    regs: [Reg.count]u64 = reset_regs,
    pc: u64 = 0,
    /// Not architectural: the guest instructions this vCPU has completed. It lives here so JIT
    /// code can count without calling back into the engine.
    insns: u64 = 0,
    /// PSTATE.EL (0 or 1) and PSTATE.SP (0: SP_EL0, 1: SP_ELx; always 0 at EL0).
    el: u8 = 1,
    spsel: u8 = 1,
    /// PSTATE.IL: the last exception return was illegal, so the next instruction takes an
    /// Illegal State exception.
    il: u8 = 0,
    _pad: u8 = 0,
    /// Pending interrupt lines (bit 0 IRQ, bit 1 FIQ), raised by the interrupt controller
    /// (dev/gic.zig) and checked between dispatch steps. May be written by other threads.
    irq: u32 = 0,
    /// JIT regions leave at a back edge once `insns` has reached this (atomic). The engine sets
    /// it to the end of the run slice or the next timer deadline; other vCPUs set it to 0 to
    /// make a running region leave soon (cpu/smp.zig `Mailbox.kick`).
    limit: u64 = 0,
    /// Not architectural: the wasm address of the vCPU's links (ir/block_cache.zig `Links`), for
    /// JIT code. jit/module.zig `Jit.call` sets it: modules don't have it in them, so that every
    /// vCPU's modules of the same code are the same bytes (V8 compiles those once).
    links: u64 = 0,
    /// The SIMD&FP registers V0–V31 (lane 0 in the low bits), then scratch registers for the
    /// structure loads and stores (cpu/a64/simd.zig). Only `vload`, `vstore` and `simd` ops
    /// touch them (ir/ir.zig), never JIT locals.
    v: [32 + 4]u128 align(16) = @splat(0),
    fast_tlb: FastTlb align(64) = .{},
    /// The generic timer and the vCPU's view of the system counter. Only the engine uses it.
    timer: Timer = .{},

    pub fn get(s: *const State, r: Reg) u64 {
        return s.regs[@intFromEnum(r)];
    }

    pub fn set(s: *State, r: Reg, v: u64) void {
        s.regs[@intFromEnum(r)] = v;
    }
};

/// The registers at reset: EL1h with all of DAIF masked and the MMU off.
const reset_regs = blk: {
    var r: [Reg.count]u64 = @splat(0);
    r[@intFromEnum(Reg.daif)] = daif_all;
    r[@intFromEnum(Reg.sctlr_el1)] = @import("sysreg.zig").sctlr_res1;
    r[@intFromEnum(Reg.excl_addr)] = excl_none;
    r[@intFromEnum(Reg.mpidr_el1)] = 1 << 31;
    break :blk r;
};

/// vCPU states are placed this far apart: the stage 1 spike measured a 30% slowdown with
/// 8 KiB, which went away with 16 KiB. The fast TLB takes 257 KiB of each.
pub const stride = 512 << 10;

/// One vCPU's state padded to `stride`. Use arrays of these, aligned to `stride`.
pub const Slot = extern union {
    state: State,
    padding: [stride]u8,
};

comptime {
    std.debug.assert(@sizeOf(Slot) == stride);
    std.debug.assert(Reg.count <= 64);
}

test FastTlb {
    const t = try std.testing.allocator.create(FastTlb);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    const user: u64 = 0x40_0000;
    const kernel: u64 = 0xffff_0000_4020_0000;
    t.fill(0, user, .{ .read = user, .write = user, .span = ~@as(u64, 0xfff) });
    t.fill(0, user + 0x1000, .{ .read = user + 0x1000, .span = ~@as(u64, 0xfff) });
    // A page of a 2 MiB block.
    t.fill(1, kernel + 0x5000, .{ .read = kernel + 0x5000, .span = ~@as(u64, 0x1f_ffff) });
    try std.testing.expectEqual(.{ 12, 21 }, .{ t.shift[0], t.shift[1] });
    t.flushVa(user + 0x1234);
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(user + 0x1000)].read);
    try std.testing.expectEqual(user, t.el[0][FastTlb.index(user)].read);
    // TLBI of another page of the block drops it.
    t.flushVa(kernel + 0x10_0000);
    try std.testing.expectEqual(FastTlb.invalid, t.el[1][FastTlb.index(kernel + 0x5000)].read);
    t.fill(1, kernel, .{ .read = kernel, .span = ~@as(u64, 0xfff) });
    // EL1's lower half entries go too (an access at EL1 to a user page), the upper half's stay.
    t.fill(1, user + 0x7000, .{ .read = user + 0x7000, .span = ~@as(u64, 0xfff) });
    t.flushLower();
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(user)].write);
    try std.testing.expectEqual(FastTlb.invalid, t.el[1][FastTlb.index(user + 0x7000)].read);
    try std.testing.expectEqual(kernel, t.el[1][FastTlb.index(kernel)].read);

    // A lower-half entry that an upper-half page took over stays; more fills than `lower`
    // holds: everything is scanned.
    t.fill(0, user, .{ .read = user, .span = ~@as(u64, 0xfff) });
    t.fill(0, kernel, .{ .read = kernel, .span = ~@as(u64, 0xfff) });
    for (0..FastTlb.max_lower + 1) |k| {
        const va = 0x1080_0000 + k * 0x1000;
        t.fill(0, va, .{ .read = va, .span = ~@as(u64, 0xfff) });
    }
    t.flushLower();
    for (&t.el) |*table| for (table) |*e| {
        if (e.read != FastTlb.invalid) try std.testing.expect(e.read >> 55 & 1 != 0);
    };
    try std.testing.expectEqual(kernel, t.el[0][FastTlb.index(kernel)].read);
    try std.testing.expectEqual(0, t.n_lower);

    // A lower-half page of a 2 MiB block: TLBI by any VA of it reaches its entry.
    t.fill(0, 0x60_3000, .{ .read = 0x60_3000, .span = ~@as(u64, 0x1f_ffff) });
    t.flushVa(0x7f_f000);
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(0x60_3000)].read);
    // A 1 GiB one: any entry.
    t.fill(0, 0x4123_4000, .{ .read = 0x4123_4000, .span = ~@as(u64, 0x3fff_ffff) });
    t.flushVa(0x4000_0000);
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(0x4123_4000)].read);
}
