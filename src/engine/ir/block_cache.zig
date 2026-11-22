//! Translated blocks of one vCPU, keyed by guest physical PC, plus the JIT regions that run them.
//!
//! Fixed-size storage without an allocator: blocks and their ops are appended to arrays, and
//! when either is full everything is dropped (`reset`). Self-modifying code drops only the
//! blocks of the written page (`invalidatePage`), together with every JIT region that contains
//! one of them. Entries stay valid until the next `builder`, `reset` or `invalidatePage` call, so
//! callers must not keep them across translations.
//!
//! A JIT region is one wasm function that runs a batch of blocks (jit/module.zig). Every block
//! that is part of a region points at it with its entry index into the function, so the
//! dispatcher can enter the region at any of its blocks.

const std = @import("std");
const ir = @import("ir.zig");

pub const page_shift = 12;

pub const BlockCache = struct {
    pub const max_blocks = 8192;
    pub const max_ops = 128 * 1024;
    /// Region ids are table slots (jit/module.zig), so this also bounds the JIT's table use.
    pub const max_regions = 4096;
    /// A region spans at most this many guest pages, so invalidation stays cheap to track.
    pub const max_region_pages = 4;
    /// Open addressing with linear probing; twice `max_blocks` keeps the probes short.
    const map_len = 2 * max_blocks;
    const hash_shift: u6 = 64 - @ctz(@as(u64, map_len));

    pub const Entry = struct {
        block: ir.Block,
        /// Interpreted executions, to find hot blocks.
        hits: u32 = 0,
        /// The region that runs this block (id + 1, 0 = none) and the block's index in it.
        region: u16 = 0,
        region_entry: u16 = 0,
        /// The JIT declined or failed this block: keep interpreting it.
        no_jit: bool = false,
        /// False once the block's page was invalidated.
        live: bool = true,
    };

    pub const Region = struct {
        pages: [max_region_pages]u64,
        n_pages: u8,
        live: bool,

        fn touches(r: *const Region, page: u64) bool {
            return std.mem.indexOfScalar(u64, r.pages[0..r.n_pages], page) != null;
        }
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

    /// Drops every block and region. Also initializes a fresh cache.
    pub fn reset(c: *BlockCache) void {
        @memset(&c.map, 0);
        c.n_blocks = 0;
        c.n_ops = 0;
        c.n_regions = 0;
    }

    pub fn lookup(c: *BlockCache, pc: u64) ?*Entry {
        var i = slot(pc);
        while (c.map[i] != 0) : (i = (i + 1) % map_len) {
            const e = &c.entries[c.map[i] - 1];
            if (e.block.pc == pc) return e;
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
    pub fn insert(c: *BlockCache, b: *const ir.Builder) *Entry {
        std.debug.assert(c.lookup(b.pc) == null);
        const index = c.n_blocks;
        c.entries[index] = .{ .block = b.block() };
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

    /// Registers a region over the given guest pages and returns its id, or null if all ids
    /// are taken (the caller resets the cache).
    pub fn addRegion(c: *BlockCache, pages: []const u64) ?u16 {
        std.debug.assert(pages.len <= max_region_pages);
        if (c.n_regions == max_regions) return null;
        const id = c.n_regions;
        c.regions[id] = .{ .pages = undefined, .n_pages = @intCast(pages.len), .live = true };
        @memcpy(c.regions[id].pages[0..pages.len], pages);
        c.n_regions += 1;
        return @intCast(id);
    }

    /// Drops every block on the guest page `page` (the guest wrote to it) and every region that
    /// contains one. Blocks of a dropped region on other pages stay, back on the interpreter.
    pub fn invalidatePage(c: *BlockCache, page: u64) void {
        for (c.regions[0..c.n_regions]) |*r| {
            if (r.live and r.touches(page)) r.live = false;
        }
        @memset(&c.map, 0);
        for (c.entries[0..c.n_blocks], 0..) |*e, i| {
            if (!e.live) continue;
            if (e.block.pc >> page_shift == page) {
                e.live = false;
                continue;
            }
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

test BlockCache {
    const c = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(c);
    c.reset();

    // Fill the cache completely; every block stays reachable until the reset.
    for (0..BlockCache.max_blocks) |i| {
        const pc = 0x4000_0000 + 4 * i;
        try std.testing.expectEqual(null, c.lookup(pc));
        var b = c.builder(pc);
        _ = b.imm(i);
        b.exit = .{ .jump = pc + 4 };
        b.insns = 1;
        try std.testing.expectEqual(pc, c.insert(&b).block.pc);
    }
    for (0..BlockCache.max_blocks) |i| {
        const e = c.lookup(0x4000_0000 + 4 * i).?;
        try std.testing.expectEqual(ir.Op{ .imm = i }, e.block.ops[0]);
    }
    try std.testing.expect(!c.hasRoom());

    // The next builder has to drop everything.
    var b = c.builder(0x5000_0000);
    try std.testing.expectEqual(null, c.lookup(0x4000_0000));
    b.exit = .{ .jump = 0 };
    _ = c.insert(&b);
    try std.testing.expect(c.lookup(0x5000_0000) != null);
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
        _ = c.insert(&b);
    }
    // Region 0 covers pages 0x40000 and 0x40001, region 1 only page 0x40002.
    const r0 = c.addRegion(&.{ 0x40000, 0x40001 }).?;
    const r1 = c.addRegion(&.{0x40002}).?;
    for (pcs[0..3], 0..) |pc, i| {
        const e = c.lookup(pc).?;
        e.region = r0 + 1;
        e.region_entry = @intCast(i);
    }
    c.lookup(pcs[3]).?.region = r1 + 1;

    c.invalidatePage(0x40000);
    try std.testing.expectEqual(null, c.lookup(pcs[0]));
    try std.testing.expectEqual(null, c.lookup(pcs[1]));
    // The block on page 0x40001 stays, but its region is gone.
    try std.testing.expectEqual(0, c.lookup(pcs[2]).?.region);
    try std.testing.expectEqual(r1 + 1, c.lookup(pcs[3]).?.region);
    try std.testing.expect(!c.regions[r0].live and c.regions[r1].live);

    // The page can be translated again.
    var b = c.builder(pcs[0]);
    b.exit = .{ .jump = 0 };
    _ = c.insert(&b);
    try std.testing.expect(c.lookup(pcs[0]) != null);
}
