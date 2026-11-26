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
pub const FastTlb = extern struct {
    pub const entries = 1024;
    /// Tags never match a page address (whose low 12 bits are 0).
    pub const invalid: u64 = 1;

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

    pub fn index(va: u64) usize {
        return @intCast(va >> 12 & (entries - 1));
    }

    pub fn flush(t: *FastTlb) void {
        t.el = @splat(@splat(.{}));
    }

    /// Drops the lower half (TTBR0) pages.
    pub fn flushLower(t: *FastTlb) void {
        for (&t.el) |*table| for (table) |*e| {
            const page = e.page() orelse continue;
            if (page >> 55 & 1 == 0) e.* = .{};
        };
    }

    /// Drops the pages of the mapping that contains `va` (sign-extended from bit 55), whatever
    /// their top byte (tagged addresses).
    pub fn flushVa(t: *FastTlb, va: u64) void {
        for (&t.el) |*table| for (table) |*e| {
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
/// 8 KiB, which went away with 16 KiB. The fast TLB takes 64 KiB of each.
pub const stride = 128 << 10;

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
    var t: FastTlb = .{};
    const user: u64 = 0x40_0000;
    const kernel: u64 = 0xffff_0000_4020_0000;
    t.el[0][FastTlb.index(user)] = .{ .read = user, .write = user, .span = ~@as(u64, 0xfff) };
    t.el[0][FastTlb.index(user + 0x1000)] = .{ .read = user + 0x1000, .span = ~@as(u64, 0xfff) };
    // A page of a 2 MiB block.
    t.el[1][FastTlb.index(kernel + 0x5000)] = .{ .read = kernel + 0x5000, .span = ~@as(u64, 0x1f_ffff) };
    t.flushVa(user + 0x1234);
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(user + 0x1000)].read);
    try std.testing.expectEqual(user, t.el[0][FastTlb.index(user)].read);
    // TLBI of another page of the block drops it.
    t.flushVa(kernel + 0x10_0000);
    try std.testing.expectEqual(FastTlb.invalid, t.el[1][FastTlb.index(kernel + 0x5000)].read);
    t.el[1][FastTlb.index(kernel)] = .{ .read = kernel, .span = ~@as(u64, 0xfff) };
    t.flushLower();
    try std.testing.expectEqual(FastTlb.invalid, t.el[0][FastTlb.index(user)].write);
    try std.testing.expectEqual(kernel, t.el[1][FastTlb.index(kernel)].read);
}
