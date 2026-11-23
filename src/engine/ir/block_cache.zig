//! Translated blocks of one vCPU, keyed by guest virtual PC and translation context, plus the
//! JIT regions that run them.
//!
//! A block is found by its PC, the context it was lowered in (EL, SP selection, MMU and SCTLR
//! controls: a64/decode.zig `Context`) and its address space: a block from a global page (or
//! from before the MMU was on) serves every ASID, one from a non-global page only its own. So
//! switching address spaces needs no flush, and TLB maintenance drops just the blocks it names
//! (`invalidateTranslations`), the way it drops TLB entries. Writes to code are tracked by
//! physical page (`invalidatePage`), whatever VA the code runs at.
//!
//! Fixed-size storage without an allocator: blocks and their ops are appended to arrays, and
//! when either is full everything is dropped (`reset`). Invalidation drops the matching blocks
//! together with every JIT region that contains one. Entries stay valid until the next
//! `builder`, `reset` or invalidation, so callers must not keep them across translations;
//! `generation` changes whenever blocks are dropped.
//!
//! A JIT region is one wasm function that runs a batch of blocks (jit/module.zig). Every block
//! that is part of a region points at it with its entry index into the function, so the
//! dispatcher can enter the region at any of its blocks. All blocks of a region share their
//! context and address space, so entering at any of them is valid whenever that one is. A block
//! can be part of several regions (a region copies the code of the blocks it grows into) but
//! points at one, so a region also lists the physical pages of its blocks' code, and dropping a
//! block drops every region with code on its page.

const std = @import("std");
const ir = @import("ir.zig");
const normalize = @import("../cpu/tlb.zig").normalize;

pub const page_shift = 12;

/// Where a block came from, besides its PC.
pub const Key = struct {
    /// The translation context (a64/decode.zig `Context` as bits).
    ctx: u16 = 0,
    asid: u16 = 0,
    /// The block serves every ASID: it came from a global page, or the MMU was off.
    global: bool = true,
    /// Translated with the MMU on, so TLB maintenance applies to it.
    translated: bool = false,
    /// log2 of the size of the mapping of its page (for TLBI by VA).
    shift: u6 = page_shift,
    /// The physical page of its code.
    ppage: u64 = 0,

    fn sameSpace(k: Key, other: Key) bool {
        return k.ctx == other.ctx and k.global == other.global and (k.global or k.asid == other.asid);
    }
};

/// What TLB maintenance invalidates.
pub const Translations = union(enum) {
    /// TLBI VMALLE1.
    all,
    /// TLBI ASIDE1: the non-global blocks of the ASID.
    asid: u16,
    /// TLBI VAE1 (an ASID: its blocks and global ones) or VAAE1 (null: any ASID), for the
    /// mapping that contains `va` (sign-extended from bit 55).
    va: struct { va: u64, asid: ?u16 },
};

pub const BlockCache = struct {
    pub const max_blocks = 65535;
    pub const max_ops = 1024 * 1024;
    /// Region ids are table slots (jit/module.zig), so this also bounds the JIT's table use.
    pub const max_regions = 4096;
    /// A region spans at most this many guest pages, so invalidation stays cheap to track.
    pub const max_region_pages = 4;
    /// Open addressing with linear probing; at least twice `max_blocks` keeps the probes short.
    /// A power of two, for the multiplicative hash.
    const map_len = std.math.ceilPowerOfTwoAssert(usize, 2 * max_blocks);
    const hash_shift: u6 = 64 - @ctz(@as(u64, map_len));

    pub const Entry = struct {
        block: ir.Block,
        key: Key,
        /// Interpreted executions, to find hot blocks.
        hits: u32 = 0,
        /// The region that runs this block (id + 1, 0 = none) and the block's index in it.
        region: u16 = 0,
        region_entry: u16 = 0,
        /// The JIT declined or failed this block: keep interpreting it.
        no_jit: bool = false,
        /// False once the block was invalidated.
        live: bool = true,

        /// Whether the block may run in context `ctx` with ASID `asid`.
        pub fn serves(e: *const Entry, ctx: u16, asid: u16) bool {
            return e.key.ctx == ctx and (e.key.global or e.key.asid == asid);
        }

        /// Whether `other` runs in exactly the same contexts and address spaces.
        pub fn sameSpace(e: *const Entry, other: *const Entry) bool {
            return e.key.sameSpace(other.key);
        }
    };

    pub const Region = struct {
        live: bool,
        /// The physical pages of its blocks' code.
        pages: [max_region_pages]u64,
        n_pages: u8,
    };

    /// Entry index + 1 per slot, 0 = empty.
    map: [map_len]u16,
    entries: [max_blocks]Entry,
    ops: [max_ops]ir.Op,
    regions: [max_regions]Region,
    /// Scratch space for interpreting a block.
    values: ir.Values,
    n_blocks: u32,
    n_ops: u32,
    n_regions: u32,
    /// Changes whenever blocks are dropped.
    generation: u32,
    counters: Counters,

    /// Why blocks were dropped (for vm_stat). The owner zeroes them.
    pub const Counters = struct {
        /// Everything dropped: full, or out of region ids.
        resets: u64 = 0,
        /// Invalidations that dropped blocks: by writes to code, by TLB maintenance.
        code_writes: u64 = 0,
        tlbi: u64 = 0,
        /// Blocks dropped by invalidations.
        dropped: u64 = 0,
    };

    /// Drops every block and region. Also initializes a fresh cache.
    pub fn reset(c: *BlockCache) void {
        @memset(&c.map, 0);
        c.n_blocks = 0;
        c.n_ops = 0;
        c.n_regions = 0;
        c.generation +%= 1;
        c.counters.resets +%= 1;
    }

    /// The block at `pc` for context `ctx` and ASID `asid`.
    pub fn lookup(c: *BlockCache, pc: u64, ctx: u16, asid: u16) ?*Entry {
        var i = slot(pc);
        while (c.map[i] != 0) : (i = (i + 1) % map_len) {
            const e = &c.entries[c.map[i] - 1];
            if (e.block.pc == pc and e.serves(ctx, asid)) return e;
        }
        return null;
    }

    /// True if `builder` can start a block without dropping everything.
    pub fn hasRoom(c: *const BlockCache) bool {
        return c.n_blocks < max_blocks and max_ops - c.n_ops >= ir.max_block_ops;
    }

    /// A builder for a new block at `pc` over the free op storage. Resets the cache first if a
    /// full block might not fit.
    pub fn builder(c: *BlockCache, pc: u64) ir.Builder {
        if (!c.hasRoom()) c.reset();
        return .init(pc, c.ops[c.n_ops..][0..ir.max_block_ops]);
    }

    /// Adds the block `b` built (from the latest `builder` call).
    pub fn insert(c: *BlockCache, b: *const ir.Builder, key: Key) *Entry {
        const index = c.n_blocks;
        c.entries[index] = .{ .block = b.block(), .key = key };
        c.n_blocks += 1;
        c.n_ops += @intCast(b.len);
        c.link(index);
        return &c.entries[index];
    }

    fn link(c: *BlockCache, index: u32) void {
        var i = slot(c.entries[index].block.pc);
        while (c.map[i] != 0) i = (i + 1) % map_len;
        c.map[i] = @intCast(index + 1);
    }

    /// Registers a region with code on the physical `pages` and returns its id, or null if all
    /// ids are taken (the caller resets the cache).
    pub fn addRegion(c: *BlockCache, pages: []const u64) ?u16 {
        if (c.n_regions == max_regions) return null;
        const id = c.n_regions;
        c.regions[id] = .{ .live = true, .pages = undefined, .n_pages = @intCast(pages.len) };
        @memcpy(c.regions[id].pages[0..pages.len], pages);
        c.n_regions += 1;
        return @intCast(id);
    }

    /// Drops every block whose code is on the physical page `ppage` (the guest wrote to it).
    pub fn invalidatePage(c: *BlockCache, ppage: u64) void {
        c.invalidate(ppage, &c.counters.code_writes, struct {
            fn f(page: u64, e: *const Entry) bool {
                return e.key.ppage == page;
            }
        }.f);
    }

    /// Drops the blocks whose translation TLB maintenance invalidates.
    pub fn invalidateTranslations(c: *BlockCache, what: Translations) void {
        c.invalidate(what, &c.counters.tlbi, struct {
            fn f(w: Translations, e: *const Entry) bool {
                const k = e.key;
                if (!k.translated) return false;
                return switch (w) {
                    .all => true,
                    .asid => |a| !k.global and k.asid == a,
                    .va => |x| (normalize(e.block.pc) ^ x.va) >> k.shift == 0 and
                        (if (x.asid) |a| k.global or k.asid == a else true),
                };
            }
        }.f);
    }

    /// Drops the blocks `matches` selects and every region that contains one (every region with
    /// code on the page of one). Blocks of a dropped region that stay go back to the
    /// interpreter.
    fn invalidate(c: *BlockCache, arg: anytype, counter: *u64, comptime matches: fn (@TypeOf(arg), *const Entry) bool) void {
        var dropped: u64 = 0;
        // The pages of the dropped blocks (all regions go if there are too many).
        var pages: [16]u64 = undefined;
        var n_pages: usize = 0;
        var all_regions = false;
        for (c.entries[0..c.n_blocks]) |*e| {
            if (!e.live or !matches(arg, e)) continue;
            e.live = false;
            dropped += 1;
            if (std.mem.indexOfScalar(u64, pages[0..n_pages], e.key.ppage) != null) continue;
            if (n_pages == pages.len) {
                all_regions = true;
            } else {
                pages[n_pages] = e.key.ppage;
                n_pages += 1;
            }
        }
        if (dropped == 0) return;
        for (c.regions[0..c.n_regions]) |*r| {
            if (!r.live) continue;
            for (r.pages[0..r.n_pages]) |page| {
                if (all_regions or std.mem.indexOfScalar(u64, pages[0..n_pages], page) != null) r.live = false;
            }
        }
        counter.* +%= 1;
        c.counters.dropped +%= dropped;
        c.generation +%= 1;
        @memset(&c.map, 0);
        for (c.entries[0..c.n_blocks], 0..) |*e, i| {
            if (!e.live) continue;
            if (e.region != 0 and !c.regions[e.region - 1].live) {
                e.region = 0;
                e.hits = 0;
            }
            c.link(@intCast(i));
        }
    }

    fn slot(pc: u64) usize {
        // Fibonacci hashing of the instruction index.
        const h = (pc >> 2) *% 0x9e37_79b9_7f4a_7c15;
        return @intCast(h >> hash_shift);
    }
};

/// A physical key for test blocks at `pc` (MMU off).
fn physical(pc: u64) Key {
    return .{ .ppage = pc >> page_shift };
}

test BlockCache {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();

    // Fill the cache completely; every block stays reachable until the reset.
    for (0..BlockCache.max_blocks) |i| {
        const pc = 0x4000_0000 + 4 * i;
        try std.testing.expectEqual(null, c.lookup(pc, 0, 0));
        var b = c.builder(pc);
        _ = b.imm(i);
        b.exit = .{ .jump = pc + 4 };
        b.insns = 1;
        try std.testing.expectEqual(pc, c.insert(&b, physical(pc)).block.pc);
    }
    for (0..BlockCache.max_blocks) |i| {
        const e = c.lookup(0x4000_0000 + 4 * i, 0, 0).?;
        try std.testing.expectEqual(ir.Op{ .imm = i }, e.block.ops[0]);
    }
    try std.testing.expect(!c.hasRoom());

    // The next builder has to drop everything.
    var b = c.builder(0x5000_0000);
    try std.testing.expectEqual(null, c.lookup(0x4000_0000, 0, 0));
    b.exit = .{ .jump = 0 };
    _ = c.insert(&b, physical(0x5000_0000));
    try std.testing.expect(c.lookup(0x5000_0000, 0, 0) != null);
}

test "invalidatePage drops the page's blocks and the regions that contain them" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();

    const pcs = [_]u64{ 0x4000_0000, 0x4000_0100, 0x4000_1000, 0x4000_2000 };
    for (pcs) |pc| {
        var b = c.builder(pc);
        b.exit = .{ .jump = pc };
        b.insns = 1;
        _ = c.insert(&b, physical(pc));
    }
    // Region 0 covers pages 0x40000 and 0x40001, region 1 only page 0x40002, and region 2
    // (pointed at by no block) copied the code of the block on page 0x40000 too.
    const r0 = c.addRegion(&.{ 0x40000, 0x40001 }).?;
    const r1 = c.addRegion(&.{0x40002}).?;
    const r2 = c.addRegion(&.{ 0x40002, 0x40000 }).?;
    for (pcs[0..3], 0..) |pc, i| {
        const e = c.lookup(pc, 0, 0).?;
        e.region = r0 + 1;
        e.region_entry = @intCast(i);
    }
    c.lookup(pcs[3], 0, 0).?.region = r1 + 1;

    const generation = c.generation;
    c.invalidatePage(0x40000);
    try std.testing.expect(c.generation != generation);
    try std.testing.expectEqual(null, c.lookup(pcs[0], 0, 0));
    try std.testing.expectEqual(null, c.lookup(pcs[1], 0, 0));
    // The block on page 0x40001 stays, but its region is gone.
    try std.testing.expectEqual(0, c.lookup(pcs[2], 0, 0).?.region);
    try std.testing.expectEqual(r1 + 1, c.lookup(pcs[3], 0, 0).?.region);
    try std.testing.expect(!c.regions[r0].live and c.regions[r1].live and !c.regions[r2].live);

    // The page can be translated again.
    var b = c.builder(pcs[0]);
    b.exit = .{ .jump = 0 };
    _ = c.insert(&b, physical(pcs[0]));
    try std.testing.expect(c.lookup(pcs[0], 0, 0) != null);
}

test "blocks by context and address space, and TLB maintenance" {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();

    // The same VA in ASIDs 1 and 2 (different physical pages), a global kernel block in a
    // 2 MiB mapping, and a block from before the MMU was on.
    const Case = struct { pc: u64, key: Key };
    const cases = [_]Case{
        .{ .pc = 0x40_0000, .key = .{ .ctx = 1, .asid = 1, .global = false, .translated = true, .ppage = 0x41000 } },
        .{ .pc = 0x40_0000, .key = .{ .ctx = 1, .asid = 2, .global = false, .translated = true, .ppage = 0x42000 } },
        .{ .pc = 0xffff_0000_4012_3000, .key = .{ .ctx = 3, .translated = true, .shift = 21, .ppage = 0x40123 } },
        .{ .pc = 0x4000_0000, .key = .{ .ctx = 5, .ppage = 0x40000 } },
    };
    for (cases) |x| {
        var b = c.builder(x.pc);
        b.exit = .{ .jump = 0 };
        _ = c.insert(&b, x.key);
    }
    try std.testing.expectEqual(0x41000, c.lookup(0x40_0000, 1, 1).?.key.ppage);
    try std.testing.expectEqual(0x42000, c.lookup(0x40_0000, 1, 2).?.key.ppage);
    try std.testing.expectEqual(null, c.lookup(0x40_0000, 1, 3));
    try std.testing.expectEqual(null, c.lookup(0x40_0000, 3, 1)); // another context
    try std.testing.expect(c.lookup(0xffff_0000_4012_3000, 3, 9) != null);

    // TLBI VAE1 of ASID 2 leaves ASID 1 alone; TLBI VAAE1 anywhere in the 2 MiB mapping drops
    // the global block.
    c.invalidateTranslations(.{ .va = .{ .va = 0x40_0000, .asid = 2 } });
    try std.testing.expectEqual(null, c.lookup(0x40_0000, 1, 2));
    try std.testing.expect(c.lookup(0x40_0000, 1, 1) != null);
    c.invalidateTranslations(.{ .va = .{ .va = 0xffff_0000_4010_0000, .asid = 7 } });
    try std.testing.expectEqual(null, c.lookup(0xffff_0000_4012_3000, 3, 9));
    // TLBI ASIDE1, then everything: the block from before the MMU stays.
    c.invalidateTranslations(.{ .asid = 1 });
    try std.testing.expectEqual(null, c.lookup(0x40_0000, 1, 1));
    c.invalidateTranslations(.all);
    try std.testing.expect(c.lookup(0x4000_0000, 5, 0) != null);
}
