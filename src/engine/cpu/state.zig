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
/// translate to plain RAM (vm/machine.zig): by VA page, they answer "is this page plain RAM that
/// the EL may read (write), and where is it". They aren't ASID-tagged: they hold upper half
/// (TTBR1) pages only if their mapping is global, so a new ASID or TTBR0 only drops the lower
/// half.
///
/// 4096 entries per EL, and an index with higher VA bits folded in (`group`): with 1024 entries
/// indexed by the low bits of the page number, most of the kernel's misses in fork and exec
/// were pages that had pushed each other out, and every miss costs JIT code a slow exit.
/// EL0's table has two ways per set (`ways`, side by side: one cache line): direct-mapped, two
/// hot pages of a program that shared an entry pushed each other out on every access, and
/// where they landed was up to ASLR, so the same program ran up to half again as slow in some
/// runs as in others (a shell loop: a slow exit or more per iteration in about one run of
/// ten). A fill goes to way 0 and moves the page that was there to way 1, so two pages of a set
/// stay in it; a hit in way 1 swaps the two (`lookup`), so way 0, which JIT code looks at first
/// and on its fast path, has the page used last (without the swap, sort with its own vCPU took
/// up to a tenth longer). JIT code and the engine look up the same way, so both leave the same
/// contents. EL1's table stays direct-mapped, and kernel code keeps its one check per access:
/// the second way's check costs JIT code where it only runs a few times (the boot takes about
/// 5% longer for EL0's), and the kernel's pages don't move from run to run like a program's
/// (KASLR aside).
/// Dropping entries scans no more of the tables than it has to, so the size costs little
/// there: `flushLower` (every address space switch) only goes over the sets filled in the
/// lower half since the last time (`lower`), and `flushVa` only over those that can hold a
/// page of a mapping of the largest size filled in that half (`shift`), a single set for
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

    /// By the EL whose permissions apply (LDTR/STTR at EL1 use EL0's): set i is entries
    /// `ways(el)` * i on.
    el: [2][entries]Entry = @splat(@splat(.{})),
    /// The sets filled with a lower half page since `flushLower` (EL * `entries` + the set's
    /// first entry), the first `n_lower` of them; `n_lower` > `max_lower` if there were more.
    lower: [max_lower]u16 = undefined,
    n_lower: u32 = 0,
    /// log2 of the largest mapping a page was filled from, per VA half (0 lower, 1 upper),
    /// since that half was last dropped: 12 (or less) if all were 4 KiB pages.
    shift: [2]u8 = .{ 0, 0 },
    /// Whether EL1's table may have pages that EL0 may access too, per VA half: `dropUser` drops
    /// them.
    user: [2]bool = .{ false, false },

    /// The ways per set of `el`'s table.
    pub fn ways(el: u1) usize {
        return if (el == 0) 2 else 1;
    }

    /// The sets of `el`'s table.
    pub fn sets(el: u1) usize {
        return entries / ways(el);
    }

    /// The set of `va`'s page in `el`'s table: the VA page number, with the bits from
    /// `indexFold(el)` up folded in, but for the lowest of them. The low bits alone made pages
    /// 16 MiB apart share an entry, and the kernel uses such pages together: its image and the
    /// linear map's alias of it, or two slabs, so they pushed each other out on every access (in
    /// up to a third of the kernel's accesses that left JIT code, depending on where KASLR put
    /// things). The pages of a mapping of up to 2^`indexFold(el)` bytes keep an aligned run of
    /// sets (`flushVa`).
    ///
    /// Bit 0 of the set is bit 0 of the page number, with nothing folded into it, so two
    /// neighbouring pages are never in one set, also where a carry changes all the bits that
    /// are folded in, and from the last page to page 0. `lookup` relies on it: it looks in the
    /// set of an access's first byte for the page of its last byte, and if both pages of an
    /// access across pages were in one set, it would find the second page and give the first
    /// bytes the physical memory in front of it. (Folding the bits in one place further left,
    /// to lose none, made Linux's kernel pages push each other out about a fifth more often.)
    pub fn group(el: u1, va: u64) usize {
        return firstOf(el, va) / ways(el);
    }

    /// 24 for EL1's 4096 sets, 23 for EL0's 2048.
    pub fn indexFold(el: u1) u6 {
        return @intCast(12 + @ctz(@as(u64, sets(el))));
    }

    /// How `group` is worked out, here and by JIT code (jit/emit.zig `tlbAddress`): the set's
    /// byte offset in the EL's table is the XOR of two parts of the VA, each shifted right and
    /// masked.
    pub const index: [2]Index = .{ indexOf(0), indexOf(1) };

    const Index = struct {
        low: Part,
        high: Part,

        const Part = struct { shift: u6, mask: u64 };
    };

    fn indexOf(el: u1) Index {
        const set_bytes: u64 = ways(el) * @sizeOf(Entry);
        const scale: u6 = @intCast(@ctz(set_bytes));
        const mask = (sets(el) - 1) * set_bytes;
        return .{
            .low = .{ .shift = 12 - scale, .mask = mask },
            // Not into bit 0 of the set.
            .high = .{ .shift = indexFold(el) - scale, .mask = mask & ~set_bytes },
        };
    }

    /// The first entry of `va`'s set in `el`'s table.
    fn firstOf(el: u1, va: u64) usize {
        const i = index[el];
        return @intCast(((va >> i.low.shift & i.low.mask) ^ (va >> i.high.shift & i.high.mask)) / @sizeOf(Entry));
    }

    /// The entry of the page of an access to `va` whose last byte is at `last` (the same page,
    /// or none: an access across pages isn't in it, see `group`), if the EL may read (`write`:
    /// write) it: way 0, then (EL0's) way 1, which then swaps with way 0. JIT code looks it up
    /// the same way (jit/emit.zig `tlbAddress`), so both leave the same contents.
    pub fn lookup(t: *FastTlb, el: u1, va: u64, last: u64, write: bool) ?*const Entry {
        const w = t.el[el][firstOf(el, va)..][0..ways(el)];
        const page = last & ~@as(u64, 0xfff);
        if ((if (write) w[0].write else w[0].read) == page) return &w[0];
        if (w.len == 1 or (if (write) w[1].write else w[1].read) != page) return null;
        std.mem.swap(Entry, &w[0], &w[1]);
        return &w[0];
    }

    /// `lookup` without the swap (for check mode's report).
    pub fn peek(t: *const FastTlb, el: u1, va: u64, last: u64, write: bool) ?*const Entry {
        const page = last & ~@as(u64, 0xfff);
        for (t.el[el][firstOf(el, va)..][0..ways(el)]) |*e| {
            if ((if (write) e.write else e.read) == page) return e;
        }
        return null;
    }

    /// Fills the entry of `va`'s page for `el` (all fills come here: `lower` and `shift` must
    /// know of them): way 0 of its set, and the page that was there (if another) to way 1. A
    /// stale entry of the same page in way 1 goes, so a page is in one way only.
    pub fn fill(t: *FastTlb, el: u1, va: u64, entry: Entry) void {
        const w = t.el[el][firstOf(el, va)..][0..ways(el)];
        if (w.len == 2) {
            const page = entry.page();
            if (w[1].page() != null and w[1].page() == page) w[1] = .{};
            if (w[0].page()) |old| if (old != page) {
                w[1] = w[0];
            };
        }
        w[0] = entry;
        const half: usize = @intCast(va >> 55 & 1);
        const shift: u8 = @intCast(64 - @clz(~entry.span));
        t.shift[half] = @max(t.shift[half], shift);
        if (half != 0) return;
        if (t.n_lower < max_lower) t.lower[t.n_lower] = @intCast(@as(usize, el) * entries + firstOf(el, va));
        t.n_lower +|= 1;
    }

    pub fn flush(t: *FastTlb) void {
        t.el = @splat(@splat(.{}));
        t.n_lower = 0;
        t.shift = .{ 0, 0 };
        t.user = .{ false, false };
    }

    /// Drops the lower half (TTBR0) pages.
    pub fn flushLower(t: *FastTlb) void {
        if (t.n_lower <= max_lower) {
            for (t.lower[0..t.n_lower]) |k| {
                const el: u1 = @intCast(k / entries);
                for (t.el[el][k % entries ..][0..ways(el)]) |*e| dropLower(e);
            }
        } else for (&t.el) |*table| for (table) |*e| dropLower(e);
        t.n_lower = 0;
        t.shift[0] = 0;
        t.user[0] = false;
    }

    /// Drops the pages that EL0 may access from EL1's table, when PSTATE.PAN gets set (and those of
    /// EL1 alone in the same half: nothing here tells them apart, and the kernel has its own in the
    /// other). EL1's table gets no more of them until PAN is clear again (vm/machine.zig
    /// `translateData`). Every exception from EL0 comes here: mostly there is nothing to drop.
    pub inline fn dropUser(t: *FastTlb) void {
        if (t.user[0] or t.user[1]) t.dropUserPages();
    }

    noinline fn dropUserPages(t: *FastTlb) void {
        if (t.user[0] and t.n_lower <= max_lower) {
            // Off the list too: it would only grow while the kernel sets and clears PAN.
            var n: u32 = 0;
            for (t.lower[0..t.n_lower]) |k| {
                if (k >= entries) dropLower(&t.el[1][k - entries]) else {
                    t.lower[n] = k;
                    n += 1;
                }
            }
            t.n_lower = n;
        } else if (t.user[0]) for (&t.el[1]) |*e| dropLower(e);
        if (t.user[1]) for (&t.el[1]) |*e| {
            const page = e.page() orelse continue;
            if (page >> 55 & 1 != 0) e.* = .{};
        };
        t.user = .{ false, false };
    }

    fn dropLower(e: *Entry) void {
        const page = e.page() orelse return;
        if (page >> 55 & 1 == 0) e.* = .{};
    }

    /// Drops the pages of the mapping that contains `va` (sign-extended from bit 55), whatever
    /// their top byte (tagged addresses). A page of a mapping of 2^`shift` bytes is in one of
    /// the sets of that aligned run of pages.
    pub fn flushVa(t: *FastTlb, va: u64) void {
        const shift = @max(t.shift[@intCast(va >> 55 & 1)], 12);
        for (&t.el, 0..) |*table, i| {
            const el: u1 = @intCast(i);
            const n: usize = if (shift - 12 >= @ctz(@as(u64, sets(el)))) sets(el) else @as(usize, 1) << @intCast(shift - 12);
            const first = group(el, va) & ~(n - 1);
            for (table[ways(el) * first ..][0 .. ways(el) * n]) |*e| {
                const page = e.page() orelse continue;
                if ((page ^ va) & e.span & 0x00ff_ffff_ffff_ffff == 0) e.* = .{};
            }
        }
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
    /// PSTATE.PAN: EL1's loads and stores fault on pages that EL0 may access (LDTR and STTR
    /// don't). Set it with `exception.setPan`.
    pan: u8 = 0,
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
    r[@intFromEnum(Reg.sctlr_el1)] = @import("sysreg.zig").sctlr_reset;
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
    try std.testing.expect(t.lookup(0, user + 0x1000, user + 0x1000, false) == null);
    try std.testing.expect(t.lookup(0, user, user, false) != null);
    // TLBI of another page of the block drops it.
    t.flushVa(kernel + 0x10_0000);
    try std.testing.expect(t.lookup(1, kernel + 0x5000, kernel + 0x5000, false) == null);
    t.fill(1, kernel, .{ .read = kernel, .span = ~@as(u64, 0xfff) });
    // EL1's lower half entries go too (an access at EL1 to a user page), the upper half's stay.
    t.fill(1, user + 0x7000, .{ .read = user + 0x7000, .span = ~@as(u64, 0xfff) });
    t.flushLower();
    try std.testing.expect(t.lookup(0, user, user, true) == null);
    try std.testing.expect(t.lookup(1, user + 0x7000, user + 0x7000, false) == null);
    try std.testing.expect(t.lookup(1, kernel, kernel, false) != null);

    // PAN set: EL1's lower half goes, and its upper half only if EL0 may access a page there.
    t.fill(0, user, .{ .read = user, .span = ~@as(u64, 0xfff) });
    t.fill(1, user, .{ .read = user, .span = ~@as(u64, 0xfff) });
    t.dropUser();
    try std.testing.expect(t.lookup(1, user, user, false) != null);
    t.user[0] = true;
    t.dropUser();
    try std.testing.expect(t.lookup(1, user, user, false) == null);
    try std.testing.expect(t.lookup(0, user, user, false) != null);
    try std.testing.expect(t.lookup(1, kernel, kernel, false) != null);
    try std.testing.expectEqual(1, t.n_lower);
    t.user[1] = true;
    t.dropUser();
    try std.testing.expect(t.lookup(1, kernel, kernel, false) == null);
    try std.testing.expectEqual(.{ false, false }, .{ t.user[0], t.user[1] });

    // Upper-half pages stay; more fills than `lower` holds: everything is scanned.
    t.fill(0, user, .{ .read = user, .span = ~@as(u64, 0xfff) });
    t.fill(0, kernel, .{ .read = kernel, .span = ~@as(u64, 0xfff) });
    for (0..FastTlb.max_lower + 1) |k| {
        const va = 0x1080_0000 + k * 0x1000;
        t.fill(0, va, .{ .read = va, .span = ~@as(u64, 0xfff) });
    }
    t.fill(1, user, .{ .read = user, .span = ~@as(u64, 0xfff) });
    t.user[0] = true;
    t.dropUser();
    try std.testing.expect(t.lookup(1, user, user, false) == null);
    t.flushLower();
    for (&t.el) |*table| for (table) |*e| {
        if (e.read != FastTlb.invalid) try std.testing.expect(e.read >> 55 & 1 != 0);
    };
    try std.testing.expect(t.lookup(0, kernel, kernel, false) != null);
    try std.testing.expectEqual(0, t.n_lower);

    // A lower-half page of a 2 MiB block: TLBI by any VA of it reaches its entry.
    t.fill(0, 0x60_3000, .{ .read = 0x60_3000, .span = ~@as(u64, 0x1f_ffff) });
    t.flushVa(0x7f_f000);
    try std.testing.expect(t.lookup(0, 0x60_3000, 0x60_3000, false) == null);
    // A 1 GiB one: any entry.
    t.fill(0, 0x4123_4000, .{ .read = 0x4123_4000, .span = ~@as(u64, 0x3fff_ffff) });
    t.flushVa(0x4000_0000);
    try std.testing.expect(t.lookup(0, 0x4123_4000, 0x4123_4000, false) == null);

    // Two pages of one EL0 set both stay; a third pushes out the one used longest ago. An
    // access across pages is in none.
    t.flush();
    const a: u64 = 0x40_0000;
    const b: u64 = a + 0x100_2000;
    const c: u64 = a + 0x200_4000;
    try std.testing.expectEqual(FastTlb.group(0, a), FastTlb.group(0, b));
    try std.testing.expectEqual(FastTlb.group(0, a), FastTlb.group(0, c));
    t.fill(0, a, .{ .read = a, .write = a, .span = ~@as(u64, 0xfff) });
    t.fill(0, b, .{ .read = b, .span = ~@as(u64, 0xfff) });
    try std.testing.expect(t.lookup(0, a + 8, a + 15, true) != null);
    try std.testing.expect(t.lookup(0, b, b + 7, false) != null);
    try std.testing.expect(t.lookup(0, b, b + 7, true) == null);
    try std.testing.expect(t.lookup(0, a + 0xffc, a + 0x1003, false) == null);
    // b again, writable now: one entry for it.
    t.fill(0, b, .{ .read = b, .write = b, .span = ~@as(u64, 0xfff) });
    try std.testing.expect(t.lookup(0, b, b, true) != null);
    try std.testing.expect(t.lookup(0, a, a, true) != null);
    // (a was used last, in way 1: it swapped to way 0.)
    try std.testing.expectEqual(a, t.el[0][2 * FastTlb.group(0, a)].read);
    try std.testing.expect(t.peek(0, b, b, false) != null);
    try std.testing.expectEqual(a, t.el[0][2 * FastTlb.group(0, a)].read);
    t.fill(0, c, .{ .read = c, .span = ~@as(u64, 0xfff) });
    try std.testing.expect(t.lookup(0, c, c, false) != null);
    try std.testing.expect(t.lookup(0, a, a, false) != null);
    try std.testing.expect(t.lookup(0, b, b, false) == null);
    // TLBI by VA reaches either way.
    t.flushVa(c);
    try std.testing.expect(t.lookup(0, c, c, false) == null);
    try std.testing.expect(t.lookup(0, a, a, false) != null);
    t.fill(0, c, .{ .read = c, .span = ~@as(u64, 0xfff) });
    t.flushVa(a);
    try std.testing.expect(t.lookup(0, a, a, false) == null);
    try std.testing.expect(t.lookup(0, c, c, false) != null);
    t.flushLower();
    try std.testing.expect(t.lookup(0, c, c, false) == null);

    // EL1's table is direct-mapped: two pages of one entry push each other out.
    const k2 = kernel + 0x200_2000;
    try std.testing.expectEqual(FastTlb.group(1, kernel), FastTlb.group(1, k2));
    t.fill(1, kernel, .{ .read = kernel, .span = ~@as(u64, 0xfff) });
    t.fill(1, k2, .{ .read = k2, .span = ~@as(u64, 0xfff) });
    try std.testing.expect(t.lookup(1, kernel, kernel, false) == null);
    try std.testing.expect(t.lookup(1, k2, k2, false) != null);
}

test "neighbouring pages are never in one set of the fast TLB" {
    const t = try std.testing.allocator.create(FastTlb);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    var prng: std.Random.DefaultPrng = .init(0x226);
    const random = prng.random();
    for ([_]u1{ 0, 1 }) |el| for (12..65) |bit| for (0..64) |round| {
        // The second page: a carry up to `bit` of the VA to get there, whatever is above it (the
        // first round nothing), and page 0, which follows the last page.
        const second: u64 = if (bit == 64) 0 else (if (round == 0) 1 else random.int(u64) | 1) << @intCast(bit);
        const first = second -% 0x1000;
        try std.testing.expect(FastTlb.group(el, first) != FastTlb.group(el, second));

        // So an access across the two is in neither page's entry, with both there.
        for ([_]u64{ first, second }) |page| t.fill(el, page, .{ .read = page, .write = page, .span = ~@as(u64, 0xfff) });
        for ([_]u64{ 2, 4, 8, 16 }) |bytes| for (1..bytes) |before| {
            const va = second -% before;
            for ([_]bool{ false, true }) |write| {
                try std.testing.expectEqual(null, t.peek(el, va, va +% (bytes - 1), write));
                try std.testing.expectEqual(null, t.lookup(el, va, va +% (bytes - 1), write));
            }
        };
        try std.testing.expect(t.lookup(el, first, first + 7, true) != null);
        try std.testing.expect(t.lookup(el, second, second + 7, true) != null);

        // An aligned run of 2^n pages has an aligned run of 2^n sets, one each (`flushVa`).
        const n = random.uintLessThan(usize, 5);
        const run = second & ~((@as(u64, 0x1000) << @intCast(n)) - 1);
        var seen: u16 = 0;
        for (0..@as(usize, 1) << @intCast(n)) |k| {
            const set = FastTlb.group(el, run + k * 0x1000);
            try std.testing.expectEqual(FastTlb.group(el, run) >> @intCast(n), set >> @intCast(n));
            seen |= @as(u16, 1) << @intCast(set & 0xf);
        }
        try std.testing.expectEqual(@as(usize, 1) << @intCast(n), @popCount(seen));
    };
}
