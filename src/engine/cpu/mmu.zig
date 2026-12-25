//! Stage 1 translation of the EL1&0 regime: 4 KiB granule, up to 48-bit VAs split between
//! TTBR0_EL1 (bit 55 clear) and TTBR1_EL1 (bit 55 set), walks starting at level 0, 1 or 2 by
//! TCR_EL1.TxSZ, block mappings at levels 1 and 2, and the ARMv8.0 permission model: AP and
//! APTable, UXN/PXN and their table forms, WXN, no privileged execution of EL0-writable pages,
//! and no execution from Device memory; PAN (ARMv8.1: EL1's loads and stores to pages that EL0 may
//! access fault) and E0PD (ARMv8.5: EL0 accesses to a half fault).
//! Hardware access flag management is ARMv8.1, so AF = 0 faults.
//!
//! The walk reads descriptors from guest RAM through the bus; descriptors anywhere else give a
//! synchronous external abort on the walk. Output addresses are 48 bits.

const std = @import("std");
const state = @import("state.zig");
const State = state.State;
const sysreg = @import("sysreg.zig");
const tlb = @import("tlb.zig");
const Tlb = tlb.Tlb;
const Bus = @import("../vm/machine.zig").Bus;

pub const Fault = struct {
    kind: Kind,
    level: u2 = 0,
    /// The access crosses into the next page, and the fault is there: FAR gets the first
    /// address of that page (an address that faulted), so the OS faults in the right page.
    next_page: bool = false,

    pub const Kind = enum { address_size, translation, access_flag, permission, alignment, walk_abort };

    /// The fault status code (DFSC/IFSC) of ESR_ELx and PAR_EL1.
    pub fn status(f: Fault) u6 {
        const base: u6 = switch (f.kind) {
            .address_size => 0b000000,
            .translation => 0b000100,
            .access_flag => 0b001000,
            .permission => 0b001100,
            .walk_abort => 0b010100,
            .alignment => return 0b100001,
        };
        return base | f.level;
    }
};

pub const Access = enum { read, write, fetch };

/// Whose permissions apply to an access: EL0's (also to LDTR and STTR at EL1) or EL1's, without or
/// with PSTATE.PAN (which doesn't matter to fetches).
pub const As = enum {
    el0,
    el1,
    el1_pan,

    /// Those of the vCPU's fetches, and of its loads and stores but LDTR and STTR.
    pub fn of(s: *const State) As {
        return if (s.el == 0) .el0 else if (s.pan == 0) .el1 else .el1_pan;
    }
};

/// A successful translation.
pub const Mapping = struct {
    /// The PA of the page.
    pa: u64,
    /// The MAIR attribute byte. With the MMU off it is Normal memory (see `translate`).
    attr: u8 = 0xff,
    /// What the EL of the access may do with the page, for filling the fast TLB.
    readable: bool = true,
    writable: bool = true,
    /// Whether EL0 may access it: EL1 may not, with PSTATE.PAN.
    user: bool = false,
    /// Whether the mapping is global (else it belongs to the current ASID), and log2 of its
    /// size (for TLBI by VA).
    global: bool = true,
    shift: u6 = 12,

    /// Device memory (attribute 0b0000xxxx): unaligned accesses fault, nothing executes.
    pub fn device(m: Mapping) bool {
        return m.attr >> 4 == 0;
    }
};

pub const Result = union(enum) {
    ok: Mapping,
    fault: Fault,
};

const oa_mask: u64 = 0x0000_ffff_ffff_f000;
const desc_af = 1 << 10;
const desc_ng = 1 << 11;

/// Translates `va` for an access of `kind` with the permissions of `as`, through the TLB.
/// With the MMU off, VA = PA; data accesses then count as Normal memory rather than Device, so
/// unaligned ones don't fault (deviation: the bare tests rely on it, and QEMU is lenient too).
pub fn translate(bus: *const Bus, s: *const State, t: *Tlb, va: u64, kind: Access, as: As) Result {
    const sctlr = s.get(.sctlr_el1);
    if (sctlr & sysreg.sctlr_m == 0) return .{ .ok = .{ .pa = va & ~@as(u64, 0xfff) } };

    const h = halfOf(s, va) orelse return .{ .fault = .{ .kind = .translation } };
    // E0PD: EL0 can't reach that half at all, mapped or not (a level 0 translation fault).
    if (as == .el0 and s.get(.tcr_el1) & @as(u64, if (h.upper) sysreg.tcr_e0pd1 else sysreg.tcr_e0pd0) != 0)
        return .{ .fault = .{ .kind = .translation } };
    const page = tlb.normalize(va) & ~@as(u64, 0xfff);
    const asid = sysreg.asid(s);
    const entry = t.lookupCurrent(page, asid, bus, Bus.readRam) orelse blk: {
        const e = switch (walk(bus, s, va, h.upper, h.inputsize)) {
            .entry => |e| e,
            .fault => |f| return .{ .fault = f },
        };
        var cached = e;
        cached.va = page;
        cached.asid = asid;
        t.insert(cached);
        break :blk t.lookup(page, asid).?;
    };
    return check(entry, kind, as, sctlr);
}

/// Which half of the VA space `va` is in, and its size; null if it is in neither (a
/// translation fault).
const Half = struct { upper: bool, inputsize: u7 };

fn halfOf(s: *const State, va: u64) ?Half {
    const tcr = s.get(.tcr_el1);
    const upper = va >> 55 & 1 != 0;
    const tbi = tcr & @as(u64, if (upper) sysreg.tcr_tbi1 else sysreg.tcr_tbi0) != 0;
    const tsz: u6 = @truncate(if (upper) tcr >> 16 else tcr);
    const inputsize: u7 = 64 - @as(u7, std.math.clamp(tsz, 16, 39));
    // The bits above the input size (up to bit 55 with TBI, else 63) must all equal bit 55.
    const top: u7 = if (tbi) 56 else 64;
    const high: u64 = if (top == 64) ~@as(u64, 0) << @intCast(inputsize) else (@as(u64, 1) << @intCast(top)) - (@as(u64, 1) << @intCast(inputsize));
    if (va & high != if (upper) high else 0) return null;
    if (tcr & @as(u64, if (upper) sysreg.tcr_epd1 else sysreg.tcr_epd0) != 0) return null;
    return .{ .upper = upper, .inputsize = inputsize };
}

/// What translating `va` finds now, without changing the TLB: the TLB's entry for it (if
/// any) and what a walk of the tables gives. Null with the MMU off or outside both halves.
/// For check mode's divergence reports.
pub const Probe = struct { cached: ?tlb.Entry, walked: Walk };

pub fn probe(bus: *const Bus, s: *const State, t: *Tlb, va: u64) ?Probe {
    if (s.get(.sctlr_el1) & sysreg.sctlr_m == 0) return null;
    const h = halfOf(s, va) orelse return null;
    const cached = t.lookup(tlb.normalize(va) & ~@as(u64, 0xfff), sysreg.asid(s));
    return .{ .cached = if (cached) |e| e.* else null, .walked = walk(bus, s, va, h.upper, h.inputsize) };
}

/// Applies the permissions of a TLB entry to an access.
fn check(e: *const tlb.Entry, kind: Access, as: As, sctlr: u64) Result {
    const el0 = e.ap & 1 != 0;
    const read_only = e.ap & 2 != 0;
    const el0_writable = el0 and !read_only;
    const allowed = switch (as) {
        .el0 => el0,
        .el1 => true,
        .el1_pan => !el0,
    };
    const wxn = sctlr & sysreg.sctlr_wxn != 0;
    const m: Mapping = .{
        .pa = e.pa,
        .attr = e.attr,
        .readable = allowed,
        .writable = !read_only and allowed,
        .user = el0,
        .global = e.global,
        .shift = e.shift,
    };
    const ok = switch (kind) {
        .read => m.readable,
        .write => m.writable,
        .fetch => if (as == .el0)
            !e.uxn and !(wxn and el0_writable)
        else
            !e.pxn and !el0_writable and !(wxn and !read_only) and !m.device(),
    };
    if (!ok) return .{ .fault = .{ .kind = .permission, .level = e.level } };
    return .{ .ok = m };
}

pub const Walk = union(enum) {
    entry: tlb.Entry,
    fault: Fault,
};

fn walk(bus: *const Bus, s: *const State, va: u64, upper: bool, inputsize: u7) Walk {
    const levels: u7 = (inputsize - 12 + 8) / 9;
    var level: u2 = @intCast(4 - levels);
    var bits: u7 = inputsize - 12 - 9 * (levels - 1);
    const ttbr = s.get(if (upper) .ttbr1_el1 else .ttbr0_el1);
    var table = ttbr & 0x0000_ffff_ffff_fffe & ~((@as(u64, 8) << @intCast(bits)) - 1);
    // The hierarchical controls of the table descriptors on the way.
    var ap_table: u2 = 0;
    var uxn = false;
    var pxn = false;
    while (true) {
        const shift: u6 = @intCast(12 + 9 * @as(u7, 3 - level));
        const index = va >> shift & ((@as(u64, 1) << @intCast(bits)) - 1);
        const desc = bus.readRam(table + 8 * index) orelse return .{ .fault = .{ .kind = .walk_abort, .level = level } };
        if (desc & 1 == 0) return .{ .fault = .{ .kind = .translation, .level = level } };
        if (level < 3 and desc & 2 != 0) {
            table = desc & oa_mask;
            ap_table |= @truncate(desc >> 61);
            uxn = uxn or desc >> 60 & 1 != 0;
            pxn = pxn or desc >> 59 & 1 != 0;
            level += 1;
            bits = 9;
            continue;
        }
        // A block at level 0, or a reserved level 3 encoding.
        if (level == 0 or (level == 3 and desc & 2 == 0)) return .{ .fault = .{ .kind = .translation, .level = level } };
        if (desc & desc_af == 0) return .{ .fault = .{ .kind = .access_flag, .level = level } };

        const offset = va & ((@as(u64, 1) << shift) - 1) & ~@as(u64, 0xfff);
        var ap: u2 = @truncate(desc >> 6);
        ap |= ap_table & 2; // APTable[1]: no writes
        if (ap_table & 1 != 0) ap &= 2; // APTable[0]: no EL0 access
        const attr_index: u3 = @truncate(desc >> 2);
        return .{ .entry = .{
            .pa = (desc & oa_mask & ~((@as(u64, 1) << shift) - 1)) | offset,
            .global = desc & desc_ng == 0,
            .shift = shift,
            .level = level,
            .ap = ap,
            .uxn = uxn or desc >> 54 & 1 != 0,
            .pxn = pxn or desc >> 53 & 1 != 0,
            .attr = @truncate(s.get(.mair_el1) >> (8 * @as(u6, attr_index))),
            .desc = desc,
            .desc_pa = table + 8 * index,
        } };
    }
}

/// AT S1E1R/W, S1E1RP/WP and S1E0R/W: the PAR_EL1 value for translating `va` (vm/machine.zig
/// `translateAt`, which translates through the machine, does the same).
pub fn at(bus: *const Bus, s: *const State, t: *Tlb, va: u64, write: bool, as: As) u64 {
    return par(translate(bus, s, t, va, if (write) .write else .read, as));
}

/// The PAR_EL1 value for the result of an AT.
pub fn par(result: Result) u64 {
    return switch (result) {
        // ATTR in 63:56, PA in 47:12, SH = 0b11 (inner shareable) for Normal memory.
        .ok => |m| @as(u64, m.attr) << 56 | (m.pa & oa_mask) | @as(u64, if (m.device()) 0b10 else 0b11) << 7,
        // F = 1, FST, and bit 11 RES1.
        .fault => |f| 1 << 11 | @as(u64, f.status()) << 1 | 1,
    };
}

// Tests: page tables in a test machine's RAM.

const machine = @import("../vm/machine.zig");

const Tables = struct {
    t: *machine.TestMachine,
    next: u64,

    /// A zeroed 4 KiB table in RAM; returns its PA.
    fn table(p: *Tables) u64 {
        const pa = p.next;
        p.next += 4096;
        @memset(p.t.ram[@intCast(pa - machine.ram_base)..][0..4096], 0);
        return pa;
    }

    fn put(p: *Tables, table_pa: u64, index: u64, desc: u64) void {
        std.mem.writeInt(u64, p.t.ram[@intCast(table_pa - machine.ram_base + 8 * index)..][0..8], desc, .little);
    }
};

// Descriptor bits for the tests.
const valid = 1;
const table_bit = 2;
const page_bits = valid | table_bit | desc_af;
const ap_el0 = 1 << 6;
const ap_ro = 1 << 7;
const attr_normal = 1 << 2; // MAIR index 1
const uxn_bit = 1 << 54;
const pxn_bit = 1 << 53;

fn testMachine() !struct { *machine.TestMachine, *Tlb } {
    const t = try machine.TestMachine.create(std.testing.allocator, 1 << 20);
    const tl = try std.testing.allocator.create(Tlb);
    tl.* = .{};
    t.state.set(.mair_el1, 0xff00); // index 0: Device-nGnRnE, index 1: Normal
    t.state.set(.tcr_el1, 16 | 16 << 16 | 2 << 30 | sysreg.tcr_as); // 48-bit VAs both halves
    t.state.set(.sctlr_el1, sysreg.sctlr_res1 | sysreg.sctlr_m);
    return .{ t, tl };
}

test "4-level walk, block mappings and the TTBR1 half" {
    const t, const tl = try testMachine();
    defer t.destroy(std.testing.allocator);
    defer std.testing.allocator.destroy(tl);
    var p: Tables = .{ .t = t, .next = machine.ram_base + 0x8_0000 };
    const l0 = p.table();
    const l1 = p.table();
    const l2 = p.table();
    const l3 = p.table();
    // VA 0x1234_5678_9000: L0 index 0x24, L1 0xd1, L2 0xb3, L3 0x189.
    const va: u64 = 0x1234_5678_9abc;
    p.put(l0, 0x24, l1 | valid | table_bit);
    p.put(l1, 0xd1, l2 | valid | table_bit);
    p.put(l2, 0xb3, l3 | valid | table_bit);
    p.put(l3, 0x189, 0x4001_2000 | page_bits | attr_normal);
    // A 2 MiB block at VA 0x20_0000 and a 1 GiB block at VA 0x4000_0000 (L1 index 1).
    p.put(l1, 0, l2 | valid | table_bit);
    p.put(l2, 1, 0x4020_0000 | valid | desc_af | attr_normal | desc_ng);
    p.put(l0, 0, l1 | valid | table_bit);
    p.put(l1, 1, 0x4000_0000 | valid | desc_af);
    t.state.set(.ttbr0_el1, l0 | 5 << 48);

    const r = translate(&t.machine.bus, &t.state, tl, va, .read, .el1);
    try std.testing.expectEqual(0x4001_2abc & ~@as(u64, 0xfff), r.ok.pa);
    try std.testing.expectEqual(0xff, r.ok.attr);
    try std.testing.expectEqual(0x4023_4000, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .write, .el1).ok.pa);
    const dev = translate(&t.machine.bus, &t.state, tl, 0x4567_8000, .read, .el1).ok;
    try std.testing.expectEqual(0x4567_8000, dev.pa);
    try std.testing.expect(dev.device());
    // Unmapped: a translation fault at the level of the invalid descriptor.
    try std.testing.expectEqual(Fault{ .kind = .translation, .level = 1 }, translate(&t.machine.bus, &t.state, tl, 0x8000_0000, .read, .el1).fault);
    try std.testing.expectEqual(Fault{ .kind = .translation, .level = 3 }, translate(&t.machine.bus, &t.state, tl, va + 0x1000, .read, .el1).fault);
    // Not canonical, and the TTBR1 half with nothing mapped.
    try std.testing.expectEqual(Fault{ .kind = .translation }, translate(&t.machine.bus, &t.state, tl, 0x0001_0000_0000_0000, .read, .el1).fault);
    try std.testing.expectEqual(Fault{ .kind = .walk_abort }, translate(&t.machine.bus, &t.state, tl, 0xffff_0000_0000_0000, .read, .el1).fault);
    t.state.set(.ttbr1_el1, l0);
    try std.testing.expectEqual(0x4023_4000, translate(&t.machine.bus, &t.state, tl, 0xffff_0000_0023_4567, .read, .el1).ok.pa);
    // E0PD1: EL0 gets a level 0 translation fault in the upper half, EL1 doesn't.
    t.state.set(.tcr_el1, t.state.get(.tcr_el1) | sysreg.tcr_e0pd1);
    try std.testing.expectEqual(Fault{ .kind = .translation }, translate(&t.machine.bus, &t.state, tl, 0xffff_0000_0023_4567, .read, .el0).fault);
    try std.testing.expectEqual(0x4023_4000, translate(&t.machine.bus, &t.state, tl, 0xffff_0000_0023_4567, .read, .el1).ok.pa);
    t.state.set(.tcr_el1, t.state.get(.tcr_el1) & ~@as(u64, sysreg.tcr_e0pd1));

    // A cached walk is used while its final descriptor holds the same value: a change to it
    // shows at once, TLBI or not.
    const block = 0x4020_0000 | valid | desc_af | attr_normal | desc_ng;
    p.put(l2, 1, block | ap_ro);
    try std.testing.expectEqual(Fault{ .kind = .permission, .level = 2 }, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .write, .el1).fault);
    p.put(l2, 1, 0);
    try std.testing.expectEqual(Fault{ .kind = .translation, .level = 2 }, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .read, .el1).fault);
    // Table descriptors above it are cached until a TLBI.
    p.put(l2, 1, block);
    try std.testing.expectEqual(0x4023_4000, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .write, .el1).ok.pa);
    p.put(l1, 0, 0);
    try std.testing.expectEqual(0x4023_4000, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .read, .el1).ok.pa);
    tl.flushVa(0x20_0000, 5);
    try std.testing.expectEqual(Fault{ .kind = .translation, .level = 1 }, translate(&t.machine.bus, &t.state, tl, 0x23_4567, .read, .el1).fault);
    // The global 1 GiB block is still cached for every ASID.
    t.state.set(.ttbr0_el1, l0 | 6 << 48);
    try std.testing.expect(tl.lookup(0x4567_8000, 6) != null);
}

test "permissions" {
    const t, const tl = try testMachine();
    defer t.destroy(std.testing.allocator);
    defer std.testing.allocator.destroy(tl);
    var p: Tables = .{ .t = t, .next = machine.ram_base + 0x8_0000 };
    // A 39-bit VA space: the walk starts at level 1.
    t.state.set(.tcr_el1, 25 | 25 << 16 | 2 << 30);
    const l1 = p.table();
    const l2 = p.table();
    const l3 = p.table();
    p.put(l1, 0, l2 | valid | table_bit);
    p.put(l2, 0, l3 | valid | table_bit);
    const pages = [_]u64{
        page_bits | attr_normal, // 0: EL1 RW, EL0 none, executable at both
        page_bits | attr_normal | ap_el0, // 1: RW at both: PXN implied
        page_bits | attr_normal | ap_ro | ap_el0 | pxn_bit, // 2: RO at both, EL0 executable only
        page_bits | attr_normal | ap_ro | uxn_bit, // 3: EL1 RO and executable
        valid | table_bit | attr_normal, // 4: AF clear
        page_bits, // 5: Device
    };
    for (pages, 0..) |d, i| p.put(l3, i, 0x4000_0000 + 0x1000 * i | d);
    t.state.set(.ttbr0_el1, l1);

    const Case = struct { page: u64, kind: Access, as: As, ok: bool };
    const cases = [_]Case{
        .{ .page = 0, .kind = .write, .as = .el1, .ok = true },
        .{ .page = 0, .kind = .read, .as = .el0, .ok = false },
        .{ .page = 0, .kind = .fetch, .as = .el0, .ok = true }, // execute-only at EL0
        .{ .page = 1, .kind = .write, .as = .el0, .ok = true },
        .{ .page = 1, .kind = .fetch, .as = .el1, .ok = false },
        .{ .page = 1, .kind = .fetch, .as = .el0, .ok = true },
        .{ .page = 2, .kind = .write, .as = .el1, .ok = false },
        .{ .page = 2, .kind = .read, .as = .el0, .ok = true },
        .{ .page = 2, .kind = .fetch, .as = .el1, .ok = false },
        .{ .page = 2, .kind = .fetch, .as = .el0, .ok = true },
        .{ .page = 3, .kind = .fetch, .as = .el1, .ok = true },
        .{ .page = 3, .kind = .fetch, .as = .el0, .ok = false },
        .{ .page = 5, .kind = .fetch, .as = .el1, .ok = false },
        .{ .page = 5, .kind = .read, .as = .el1, .ok = true },
        // PAN: EL1 has no access to what EL0 may read or write, but fetches as without it.
        .{ .page = 0, .kind = .write, .as = .el1_pan, .ok = true },
        .{ .page = 1, .kind = .read, .as = .el1_pan, .ok = false },
        .{ .page = 1, .kind = .write, .as = .el1_pan, .ok = false },
        .{ .page = 2, .kind = .read, .as = .el1_pan, .ok = false },
        .{ .page = 3, .kind = .read, .as = .el1_pan, .ok = true },
        .{ .page = 3, .kind = .fetch, .as = .el1_pan, .ok = true },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const r = translate(&t.machine.bus, &t.state, tl, 0x1000 * c.page + 8, c.kind, c.as);
        if (c.ok) {
            try std.testing.expectEqual(0x4000_0000 + 0x1000 * c.page, r.ok.pa);
        } else try std.testing.expectEqual(Fault{ .kind = .permission, .level = 3 }, r.fault);
    }
    try std.testing.expectEqual(Fault{ .kind = .access_flag, .level = 3 }, translate(&t.machine.bus, &t.state, tl, 0x4000, .read, .el1).fault);
    // WXN: writable means not executable.
    t.state.set(.sctlr_el1, t.state.get(.sctlr_el1) | sysreg.sctlr_wxn);
    try std.testing.expectEqual(Fault{ .kind = .permission, .level = 3 }, translate(&t.machine.bus, &t.state, tl, 0x0, .fetch, .el1).fault);
    try std.testing.expect(translate(&t.machine.bus, &t.state, tl, 0x3000, .fetch, .el1) == .ok);
    // APTable[0] in the level 2 table descriptor takes EL0 access away below it.
    p.put(l2, 0, l3 | valid | table_bit | 1 << 61);
    tl.flushAll();
    try std.testing.expectEqual(Fault{ .kind = .permission, .level = 3 }, translate(&t.machine.bus, &t.state, tl, 0x1000, .read, .el0).fault);
    // AT reports the result in PAR_EL1.
    try std.testing.expectEqual(0xff << 56 | 0x4000_1000 | 0b11 << 7, at(&t.machine.bus, &t.state, tl, 0x1000, true, .el1));
    try std.testing.expectEqual(1 << 11 | 0b001111 << 1 | 1, at(&t.machine.bus, &t.state, tl, 0x1000, false, .el0));
    try std.testing.expectEqual(1 << 11 | 0b000110 << 1 | 1, at(&t.machine.bus, &t.state, tl, 0x20_0000, false, .el1));
}

test Fault {
    try std.testing.expectEqual(0b000111, (Fault{ .kind = .translation, .level = 3 }).status());
    try std.testing.expectEqual(0b001101, (Fault{ .kind = .permission, .level = 1 }).status());
    try std.testing.expectEqual(0b100001, (Fault{ .kind = .alignment }).status());
}
