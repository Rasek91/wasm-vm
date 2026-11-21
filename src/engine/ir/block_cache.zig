//! Translated blocks of one vCPU, keyed by guest PC.
//!
//! Fixed-size storage without an allocator: blocks and their ops are appended to arrays, and
//! when either is full everything is dropped (`reset`, which is also the invalidate-all for
//! self-modifying code until there is something finer). Blocks stay valid until the next
//! `builder` call, so callers must not keep them across translations.

const std = @import("std");
const ir = @import("ir.zig");

pub const BlockCache = struct {
    pub const max_blocks = 4096;
    pub const max_ops = 64 * 1024;
    /// Open addressing with linear probing; twice `max_blocks` keeps the probes short.
    const map_len = 2 * max_blocks;
    const hash_shift: u6 = 64 - @ctz(@as(u64, map_len));

    /// Block index + 1 per slot, 0 = empty.
    map: [map_len]u16,
    blocks: [max_blocks]ir.Block,
    ops: [max_ops]ir.Op,
    n_blocks: u32,
    n_ops: u32,

    /// Drops every block. Also initializes a fresh cache.
    pub fn reset(c: *BlockCache) void {
        @memset(&c.map, 0);
        c.n_blocks = 0;
        c.n_ops = 0;
    }

    pub fn lookup(c: *const BlockCache, pc: u64) ?*const ir.Block {
        var i = slot(pc);
        while (c.map[i] != 0) : (i = (i + 1) % map_len) {
            const block = &c.blocks[c.map[i] - 1];
            if (block.pc == pc) return block;
        }
        return null;
    }

    /// A builder for a new block at `pc` over the free op storage. Resets the cache first if a
    /// full block might not fit.
    pub fn builder(c: *BlockCache, pc: u64) ir.Builder {
        if (c.n_blocks == max_blocks or max_ops - c.n_ops < ir.max_block_ops) c.reset();
        return .init(pc, c.ops[c.n_ops..][0..ir.max_block_ops]);
    }

    /// Adds the block `b` built (from the latest `builder` call).
    pub fn insert(c: *BlockCache, b: *const ir.Builder) *const ir.Block {
        std.debug.assert(c.lookup(b.pc) == null);
        const index = c.n_blocks;
        c.blocks[index] = b.block();
        c.n_blocks += 1;
        c.n_ops += @intCast(b.len);

        var i = slot(b.pc);
        while (c.map[i] != 0) i = (i + 1) % map_len;
        c.map[i] = @intCast(index + 1);
        return &c.blocks[index];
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
        try std.testing.expectEqual(pc, c.insert(&b).pc);
    }
    for (0..BlockCache.max_blocks) |i| {
        const block = c.lookup(0x4000_0000 + 4 * i).?;
        try std.testing.expectEqual(ir.Op{ .imm = i }, block.ops[0]);
    }

    // The next builder has to drop everything.
    var b = c.builder(0x5000_0000);
    try std.testing.expectEqual(null, c.lookup(0x4000_0000));
    b.exit = .{ .jump = 0 };
    _ = c.insert(&b);
    try std.testing.expect(c.lookup(0x5000_0000) != null);
}
