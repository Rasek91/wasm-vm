//! The TLB of one vCPU: cached stage 1 translations of the EL1&0 regime, tagged with their ASID
//! (or global), so switching address spaces needs no flush.
//!
//! 4-way set associative over 4 KiB VA pages. A block mapping (2 MiB, 1 GiB) is cached one 4 KiB
//! page at a time, and every entry remembers the size of its mapping so TLBI by VA removes all
//! of it. VAs are kept sign-extended from bit 55, which is how TLBI names them and how the top
//! byte is ignored (TBI).
//!
//! An entry is used only while the final descriptor it came from still holds the same value in
//! RAM (one read instead of a walk); otherwise the tables are walked again. So the TLB never
//! answers differently from the tables: when the guest changes a descriptor, the old
//! translation is gone at once, as if its entry had been evicted then, rather than at the TLBI
//! that follows. That window is real: fork write-protects the parent's pages first and
//! flushes its TLB entries only when it is done, and other threads of the parent may run in
//! between. Which entries a TLB holds then doesn't matter, and check mode's two machines,
//! whose TLBs fill and evict in different orders, agree (vm/check.zig). Only the fast TLB in
//! front of it keeps stale entries until the TLBI, the same on both (vm/machine.zig `fastPa`).
//!
//! In front of it, `State.fast_tlb` holds the "plain RAM, may read/write" answers per EL for
//! the JIT's inline lookups (cpu/state.zig). It is not ASID-tagged, so its upper half holds
//! global pages only: an ASID or TTBR0 change and TLBI by ASID drop its lower half, TLBI by VA
//! the pages of that mapping, and a regime change or TLBI of everything all of it.

const std = @import("std");

pub const Entry = struct {
    /// The VA of the 4 KiB page, sign-extended from bit 55; `invalid` if the way is empty.
    va: u64 = invalid,
    /// The PA of the 4 KiB page.
    pa: u64 = 0,
    asid: u16 = 0,
    global: bool = false,
    /// log2 of the size of the mapping the page belongs to: 12, 21 or 30.
    shift: u6 = 12,
    /// The level of the final descriptor (for permission fault syndromes).
    level: u2 = 3,
    /// AP[2:1] after the hierarchical APTable controls: bit 1 = read-only, bit 0 = EL0 access.
    ap: u2 = 0,
    uxn: bool = false,
    pxn: bool = false,
    /// The MAIR_EL1 attribute byte of the mapping.
    attr: u8 = 0,
    /// The final descriptor of the walk and its PA: a hit is used only while the descriptor
    /// still holds this value (see the module comment).
    desc: u64 = 0,
    desc_pa: u64 = 0,

    const invalid: u64 = 1;

    fn matches(e: *const Entry, va: u64, asid: u16) bool {
        return e.va == va and (e.global or e.asid == asid);
    }

    /// Whether the entry's mapping contains `va` (sign-extended from bit 55).
    fn covers(e: *const Entry, va: u64) bool {
        return e.va != invalid and e.va >> e.shift == va >> e.shift;
    }
};

/// Sign-extends a VA from bit 55: TTBR0 addresses get top byte 0x00, TTBR1 addresses 0xff.
pub fn normalize(va: u64) u64 {
    return @bitCast(@as(i64, @bitCast(va << 8)) >> 8);
}

pub const Tlb = struct {
    pub const sets = 256;
    pub const ways = 4;

    set: [sets][ways]Entry = @splat(@splat(.{})),
    /// The way each set replaces next.
    victim: [sets]u8 = @splat(0),
    /// log2 of the largest mapping inserted per VA half (0 lower, 1 upper) since `flushAll`:
    /// TLBI by VA looks only at the sets that can hold a page of such a mapping (`flushVa`).
    shift: [2]u6 = .{ 12, 12 },

    fn setOf(va: u64) usize {
        return @intCast(va >> 12 & (sets - 1));
    }

    /// The entry for the page of `va` (normalized, page-aligned) under `asid`.
    pub fn lookup(t: *Tlb, va: u64, asid: u16) ?*const Entry {
        for (&t.set[setOf(va)]) |*e| {
            if (e.matches(va, asid)) return e;
        }
        return null;
    }

    /// The entry for the page of `va` under `asid`, if it is still current: its descriptor
    /// in RAM (read by `readRam`) still holds the value it was made from. A stale entry is
    /// dropped.
    pub fn lookupCurrent(t: *Tlb, va: u64, asid: u16, ctx: anytype, comptime readRam: fn (@TypeOf(ctx), u64) ?u64) ?*const Entry {
        for (&t.set[setOf(va)]) |*e| {
            if (!e.matches(va, asid)) continue;
            if (readRam(ctx, e.desc_pa) == e.desc) return e;
            e.va = Entry.invalid;
        }
        return null;
    }

    /// Adds an entry, in an empty way if there is one, else round robin.
    pub fn insert(t: *Tlb, entry: Entry) void {
        const i = setOf(entry.va);
        const half: usize = @intCast(entry.va >> 55 & 1);
        t.shift[half] = @max(t.shift[half], entry.shift);
        for (&t.set[i]) |*e| if (e.va == Entry.invalid) {
            e.* = entry;
            return;
        };
        const way = t.victim[i];
        t.victim[i] = (way + 1) % ways;
        t.set[i][way] = entry;
    }

    /// TLBI VMALLE1.
    pub fn flushAll(t: *Tlb) void {
        t.* = .{};
    }

    /// TLBI ASIDE1: the non-global entries of `asid`.
    pub fn flushAsid(t: *Tlb, asid: u16) void {
        for (&t.set) |*s| for (s) |*e| {
            if (!e.global and e.asid == asid) e.va = Entry.invalid;
        };
    }

    /// TLBI VAE1/VALE1 (`asid` set: global entries and those of the ASID) and VAAE1/VAALE1
    /// (`asid` null: any ASID), for the mapping that contains `va` (normalized). The pages of
    /// a mapping of 2^`shift` bytes are in the sets of that aligned run of pages: one set for
    /// 4 KiB pages.
    pub fn flushVa(t: *Tlb, va: u64, asid: ?u16) void {
        const shift = t.shift[@intCast(va >> 55 & 1)];
        const n: usize = if (shift - 12 >= @ctz(@as(usize, sets))) sets else @as(usize, 1) << @intCast(shift - 12);
        const first = setOf(va) & ~(n - 1);
        for (t.set[first..][0..n]) |*s| for (s) |*e| {
            if (!e.covers(va)) continue;
            if (asid) |a| if (!e.global and e.asid != a) continue;
            e.va = Entry.invalid;
        };
    }
};

test Tlb {
    const t = try std.testing.allocator.create(Tlb);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    t.insert(.{ .va = 0x40_0000, .pa = 0x4000_0000, .asid = 1 });
    t.insert(.{ .va = 0x40_0000, .pa = 0x4100_0000, .asid = 2 });
    t.insert(.{ .va = normalize(0xffff_0000_0000_0000), .pa = 0x4000_0000, .global = true });
    try std.testing.expectEqual(0x4000_0000, t.lookup(0x40_0000, 1).?.pa);
    try std.testing.expectEqual(0x4100_0000, t.lookup(0x40_0000, 2).?.pa);
    try std.testing.expectEqual(null, t.lookup(0x40_0000, 3));
    try std.testing.expect(t.lookup(normalize(0xffff_0000_0000_0000), 7) != null);
    try std.testing.expect(t.lookup(normalize(0x00ff_0000_0000_0000), 7) != null); // TBI form

    t.flushAsid(1);
    try std.testing.expectEqual(null, t.lookup(0x40_0000, 1));
    try std.testing.expect(t.lookup(0x40_0000, 2) != null);
    try std.testing.expect(t.lookup(normalize(0xffff_0000_0000_0000), 1) != null);

    // A page of a 2 MiB block goes with TLBI by any VA in the block; other ASIDs stay.
    t.insert(.{ .va = 0x20_3000, .pa = 0x4020_3000, .asid = 2, .shift = 21 });
    t.insert(.{ .va = 0x20_3000, .pa = 0x5020_3000, .asid = 3, .shift = 21 });
    t.flushVa(0x3f_f000, 2);
    try std.testing.expectEqual(null, t.lookup(0x20_3000, 2));
    try std.testing.expect(t.lookup(0x20_3000, 3) != null);
    t.flushVa(0x20_0000, null);
    try std.testing.expectEqual(null, t.lookup(0x20_3000, 3));
    try std.testing.expect(t.lookup(0x40_0000, 2) != null);

    // Only the sets of the largest mapping of a half are looked at: a 4 KiB page of the upper
    // half leaves the lower half's 2 MiB block alone, and the other way round.
    try std.testing.expectEqual(.{ 21, 12 }, .{ t.shift[0], t.shift[1] });
    t.insert(.{ .va = 0x20_5000, .pa = 0x4020_5000, .asid = 2, .shift = 21 });
    t.flushVa(normalize(0xffff_0000_0020_5000), null);
    try std.testing.expect(t.lookup(0x20_5000, 2) != null);
    t.insert(.{ .va = normalize(0xffff_0000_0020_5000), .global = true, .shift = 30 });
    t.flushVa(normalize(0xffff_0000_3fff_f000), null);
    try std.testing.expectEqual(null, t.lookup(normalize(0xffff_0000_0020_5000), 0));
    try std.testing.expect(t.lookup(0x20_5000, 2) != null);

    // Replacement: a fifth page in a set evicts the oldest.
    for (0..5) |i| t.insert(.{ .va = 0x100_0000 + i * Tlb.sets * 4096, .global = true });
    try std.testing.expectEqual(null, t.lookup(0x100_0000, 0));
    try std.testing.expect(t.lookup(0x100_0000 + 4 * Tlb.sets * 4096, 0) != null);

    t.flushAll();
    try std.testing.expectEqual(null, t.lookup(0x40_0000, 2));
}
