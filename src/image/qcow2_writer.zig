//! Lays out a new qcow2 image (version 3, clusters of 64 KiB, no compression) for a disk whose clusters
//! with data are known: the metadata first, then those clusters in the disk's order. So the file can be
//! written from its start to its end, once, and nothing holds more of it than a cluster. What isn't
//! data has no cluster, and reads as zeros.
//!
//! The file: the header's cluster, the refcount table, its blocks, the L1 table, the L2 tables of
//! the 512 MiB pieces of the disk with data in them, the data.

const std = @import("std");
const qcow2 = @import("qcow2.zig");

pub const cluster_bits = 16;
pub const cluster_size = 1 << cluster_bits;
const l2_entries = cluster_size / 8;
/// Refcounts are 16 bits each (refcount_order 4).
const block_entries = cluster_size / 2;
/// In an L1 or L2 entry: what it points to has a refcount of one.
const copied = 1 << 63;

/// The L1 table that every version of QEMU reads (32 MiB) is far from this: 2 TiB are one cluster of it.
const max_size = 1 << 41;

pub const Layout = struct {
    gpa: std.mem.Allocator,
    /// The disk's size in bytes.
    size: u64,
    /// A bit for each cluster of the disk, the first one the lowest of the first byte: it has data. The
    /// caller's, unchanged while the layout is used.
    map: []const u8,
    /// The L2 tables in the file: which 512 MiB of the disk each is of, and how many clusters with data
    /// are before those.
    tables: []Table,
    /// Clusters of each part of the file.
    refcount_table: usize,
    refcount_blocks: usize,
    data: usize,

    const Table = struct { index: usize, before: usize };
    const l1_clusters = 1;

    /// The bytes of a map for a disk of `size` bytes.
    pub fn mapLen(size: u64) error{BadSize}!usize {
        if (size == 0 or size % 512 != 0 or size > max_size) return error.BadSize;
        return std.math.divCeil(usize, clusters(size), 8) catch unreachable;
    }

    fn clusters(size: u64) usize {
        return @intCast(std.math.divCeil(u64, size, cluster_size) catch unreachable);
    }

    pub fn init(gpa: std.mem.Allocator, size: u64, map: []const u8) error{ BadSize, OutOfMemory }!Layout {
        if (map.len != try mapLen(size)) return error.BadSize;
        var tables: std.ArrayList(Table) = .empty;
        errdefer tables.deinit(gpa);
        var data: usize = 0;
        for (0..std.math.divCeil(usize, map.len, l2_entries / 8) catch unreachable) |i| {
            const part = map[i * (l2_entries / 8) .. @min(map.len, (i + 1) * (l2_entries / 8))];
            var n: usize = 0;
            for (part) |byte| n += @popCount(byte);
            if (n > 0) try tables.append(gpa, .{ .index = i, .before = data });
            data += n;
        }
        // (The refcounts count the clusters they're in too.)
        const rest = 1 + l1_clusters + tables.items.len + data;
        var refcount_table: usize = 1;
        var blocks: usize = 1;
        while (true) {
            const need = std.math.divCeil(usize, rest + refcount_table + blocks, block_entries) catch unreachable;
            const need_table = std.math.divCeil(usize, need, l2_entries) catch unreachable;
            if (need <= blocks and need_table <= refcount_table) break;
            blocks = @max(blocks, need);
            refcount_table = @max(refcount_table, need_table);
        }
        return .{ .gpa = gpa, .size = size, .map = map, .tables = try tables.toOwnedSlice(gpa), .refcount_table = refcount_table, .refcount_blocks = blocks, .data = data };
    }

    pub fn deinit(l: *Layout) void {
        l.gpa.free(l.tables);
    }

    fn l1At(l: *const Layout) usize {
        return 1 + l.refcount_table + l.refcount_blocks;
    }

    /// The clusters before the data: `metadata` gives each.
    pub fn metadataClusters(l: *const Layout) usize {
        return l.l1At() + l1_clusters + l.tables.len;
    }

    /// All of the file.
    pub fn fileClusters(l: *const Layout) usize {
        return l.metadataClusters() + l.data;
    }

    /// Cluster `index` of the file, one of the metadata's, into `out`.
    pub fn metadata(l: *const Layout, index: usize, out: *[cluster_size]u8) void {
        @memset(out, 0);
        const blocks_at = 1 + l.refcount_table;
        const l1_at = l.l1At();
        const l2_at = l1_at + l1_clusters;
        if (index == 0) {
            l.header(out);
        } else if (index < blocks_at) {
            const first = (index - 1) * l2_entries;
            for (first..@min(first + l2_entries, l.refcount_blocks)) |i| put(u64, out, i - first, position(blocks_at + i));
        } else if (index < l1_at) {
            const first = (index - blocks_at) * block_entries;
            for (first..@max(first, @min(first + block_entries, l.fileClusters()))) |i| put(u16, out, i - first, 1);
        } else if (index < l2_at) {
            for (l.tables, l2_at..) |t, at| put(u64, out, t.index, position(at) | copied);
        } else {
            const t = l.tables[index - l2_at];
            var at = l.metadataClusters() + t.before;
            const part = l.map[t.index * (l2_entries / 8) ..];
            for (0..@min(l2_entries, part.len * 8)) |i| {
                if (part[i / 8] >> @intCast(i % 8) & 1 == 0) continue;
                put(u64, out, i, position(at) | copied);
                at += 1;
            }
        }
    }

    fn header(l: *const Layout, out: *[cluster_size]u8) void {
        out[0..4].* = qcow2.magic.*;
        const length = 104;
        for ([_]struct { usize, u32 }{
            .{ 4, 3 }, // the version
            .{ 20, cluster_bits },
            .{ 36, @intCast(std.math.divCeil(u64, l.size, cluster_size * l2_entries) catch unreachable) }, // the L1 table's entries
            .{ 56, @intCast(l.refcount_table) },
            .{ 96, 4 }, // refcount_order
            .{ 100, length },
        }) |f| std.mem.writeInt(u32, out[f[0]..][0..4], f[1], .big);
        std.mem.writeInt(u64, out[24..32], l.size, .big);
        std.mem.writeInt(u64, out[40..48], position(l.l1At()), .big);
        std.mem.writeInt(u64, out[48..56], cluster_size, .big); // the refcount table
    }

    fn position(cluster: usize) u64 {
        return @as(u64, cluster) << cluster_bits;
    }

    fn put(comptime T: type, out: *[cluster_size]u8, index: usize, value: T) void {
        std.mem.writeInt(T, out[index * @sizeOf(T) ..][0..@sizeOf(T)], value, .big);
    }
};

const testing = std.testing;

/// A file of a `Layout`'s that is made as it's read: cluster c of the disk is all `c % 251 + 1`.
const Made = struct {
    layout: *const Layout,
    clusters: []const u64, // the disk's, with data

    fn read(ctx: *anyopaque, offset: u64, out: []u8) anyerror!void {
        const m: *Made = @ptrCast(@alignCast(ctx));
        const first = m.layout.metadataClusters();
        var done: usize = 0;
        while (done < out.len) {
            const at = offset + done;
            const index: usize = @intCast(at / cluster_size);
            const in: usize = @intCast(at % cluster_size);
            const n = @min(out.len - done, cluster_size - in);
            if (index < first) {
                var cluster: [cluster_size]u8 = undefined;
                m.layout.metadata(index, &cluster);
                @memcpy(out[done..][0..n], cluster[in..][0..n]);
            } else {
                @memset(out[done..][0..n], fill(m.clusters[index - first]));
            }
            done += n;
        }
    }

    fn fill(cluster: u64) u8 {
        return @intCast(cluster % 251 + 1);
    }
};

test "qcow2 writer: what our reader reads back is the disk, and every cluster is counted once" {
    const gpa = testing.allocator;
    const per_table = l2_entries;
    const Case = struct { size: u64, clusters: []const u64, dense: usize = 0 };
    for ([_]Case{
        .{ .size = 512, .clusters = &.{} },
        .{ .size = 512, .clusters = &.{0} },
        .{ .size = 3 * cluster_size + 1024, .clusters = &.{ 1, 3 } },
        // Pieces of the disk without data have no table, and the disk ends in a table's middle.
        .{ .size = 5 * per_table * cluster_size + 7 * cluster_size, .clusters = &.{ 0, per_table - 1, 3 * per_table, 5 * per_table + 6 } },
        // So much data that its refcounts take a second block, whose own cluster makes it so.
        .{ .size = 4 << 30, .clusters = &.{}, .dense = block_entries - 8 },
        .{ .size = 4 << 30, .clusters = &.{}, .dense = block_entries - 9 },
    }) |case| {
        errdefer std.debug.print("{d} bytes, {d} clusters, {d}\n", .{ case.size, case.clusters.len, case.dense });
        const map = try gpa.alloc(u8, try Layout.mapLen(case.size));
        defer gpa.free(map);
        @memset(map, 0);
        const clusters = try gpa.alloc(u64, case.clusters.len + case.dense);
        defer gpa.free(clusters);
        for (clusters, 0..) |*c, i| {
            c.* = if (i < case.clusters.len) case.clusters[i] else i;
            map[@intCast(c.* / 8)] |= @as(u8, 1) << @intCast(c.* % 8);
        }
        var layout: Layout = try .init(gpa, case.size, map);
        defer layout.deinit();
        var made: Made = .{ .layout = &layout, .clusters = clusters };
        const file_size = Layout.position(layout.fileClusters());
        var head: [512]u8 = undefined;
        try Made.read(&made, 0, &head);
        var q: qcow2.Qcow2 = try .init(gpa, .{ .ctx = &made, .size = file_size, .readFn = Made.read }, &head);
        defer q.deinit();
        try testing.expectEqual(case.size, q.header.size);
        var got: [cluster_size]u8 = undefined;
        for (0..Layout.clusters(case.size)) |c| {
            const has = map[c / 8] >> @intCast(c % 8) & 1 == 1;
            // (Of a big disk the clusters around data, and some.)
            if (!has and case.size > 1 << 20 and c % 97 != 0) continue;
            const n: usize = @intCast(@min(cluster_size, case.size - c * cluster_size));
            try testing.expectEqual(has, try q.read(c * cluster_size, got[0..n]));
            try testing.expect(std.mem.allEqual(u8, got[0..n], if (has) Made.fill(c) else 0));
        }
        // Each cluster of the file has a refcount of one, and nothing after the file has any.
        var blocks: [cluster_size]u8 = undefined;
        var counts: [cluster_size]u8 = undefined;
        var counted: usize = 0;
        for (0..layout.refcount_table) |t| {
            layout.metadata(1 + t, &blocks);
            for (0..l2_entries) |i| {
                const at = std.mem.readInt(u64, blocks[i * 8 ..][0..8], .big);
                if (at == 0) continue;
                try Made.read(&made, at, &counts);
                for (0..block_entries) |k| {
                    const count = std.mem.readInt(u16, counts[k * 2 ..][0..2], .big);
                    try testing.expectEqual(@intFromBool(counted < layout.fileClusters()), count);
                    counted += count;
                }
            }
        }
        try testing.expectEqual(layout.fileClusters(), counted);
    }
    try testing.expectError(error.BadSize, Layout.mapLen(0));
    try testing.expectError(error.BadSize, Layout.mapLen(1000));
    try testing.expectError(error.BadSize, Layout.mapLen(max_size + 512));
}
