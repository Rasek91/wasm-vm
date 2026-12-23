//! Disk images for `wasm-vm image --disk`: a raw image, or a qcow2 image (versions 2 and 3) read
//! as the raw disk it holds. qcow2 is only ever converted here; the page never sees it.
//!
//! qcow2 (QEMU's docs/interop/qcow2.rst): the disk is cut into clusters (512 B to 2 MiB). A
//! two-level table (L1 → L2) maps each cluster to its place in the file, or says it is
//! unallocated (zeros, or the backing file's), all zeros (v3), or compressed (zlib's raw deflate,
//! or zstd with the compression type of v3). Big-endian throughout.
//!
//! Supported: v2 and v3, compressed clusters (deflate and zstd), zero clusters, backing files
//! (raw or qcow2, by name relative to the image, a few levels deep; which ones may be read,
//! backing.zig decides) and dirty images (the refcounts may be stale, the data isn't). Refused with a reason: encryption, external data
//! files, extended L2 entries (subclusters), images marked corrupt and unknown incompatible
//! features. Snapshots are ignored: the disk is the active one.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const Backing = @import("backing.zig").Backing;

pub const magic = "QFI\xfb";

pub const Error = error{
    /// Not a qcow2 file, or its header is impossible.
    NotQcow2,
    UnsupportedVersion,
    Encrypted,
    ExternalDataFile,
    ExtendedL2,
    MarkedCorrupt,
    UnknownFeature,
    UnknownCompression,
    /// A table or cluster points outside the file, or a compressed cluster doesn't inflate to
    /// one cluster.
    Corrupt,
    /// Backing files nest deeper than `max_backing_depth`.
    BackingTooDeep,
};

pub const max_backing_depth = 8;

const incompat_dirty = 1 << 0;
const incompat_corrupt = 1 << 1;
const incompat_data_file = 1 << 2;
const incompat_compression = 1 << 3;
const incompat_extended_l2 = 1 << 4;

const l2_compressed: u64 = 1 << 62;
const l2_zero: u64 = 1;
/// Bits 9 to 55: the offset of a cluster or table in the file.
const offset_mask: u64 = 0x00ff_ffff_ffff_fe00;

pub const Compression = enum(u8) { zlib = 0, zstd = 1 };

/// Clusters by what they are, counted as they are read.
pub const Stats = struct {
    data: u64 = 0,
    compressed: u64 = 0,
    zero: u64 = 0,
    unallocated: u64 = 0,
};

/// The parsed header (what the reader needs of it).
pub const Header = struct {
    version: u32,
    cluster_bits: u6,
    size: u64,
    l1_size: u32,
    l1_offset: u64,
    backing_offset: u64,
    backing_len: u32,
    compression: Compression,
    dirty: bool,

    pub fn parse(h: []const u8) Error!Header {
        if (h.len < 72 or !std.mem.eql(u8, h[0..4], magic)) return error.NotQcow2;
        const be = struct {
            fn u32_(b: []const u8, at: usize) u32 {
                return std.mem.readInt(u32, b[at..][0..4], .big);
            }
            fn u64_(b: []const u8, at: usize) u64 {
                return std.mem.readInt(u64, b[at..][0..8], .big);
            }
        };
        const version = be.u32_(h, 4);
        if (version != 2 and version != 3) return error.UnsupportedVersion;
        const cluster_bits = be.u32_(h, 20);
        if (cluster_bits < 9 or cluster_bits > 21) return error.NotQcow2;
        if (be.u32_(h, 32) != 0) return error.Encrypted;
        var header: Header = .{
            .version = version,
            .cluster_bits = @intCast(cluster_bits),
            .size = be.u64_(h, 24),
            .l1_size = be.u32_(h, 36),
            .l1_offset = be.u64_(h, 40),
            .backing_offset = be.u64_(h, 8),
            .backing_len = be.u32_(h, 16),
            .compression = .zlib,
            .dirty = false,
        };
        if (version == 3) {
            if (h.len < 104) return error.NotQcow2;
            const incompat = be.u64_(h, 72);
            if (incompat & incompat_corrupt != 0) return error.MarkedCorrupt;
            if (incompat & incompat_data_file != 0) return error.ExternalDataFile;
            if (incompat & incompat_extended_l2 != 0) return error.ExtendedL2;
            if (incompat & ~@as(u64, incompat_dirty | incompat_compression) != 0) return error.UnknownFeature;
            header.dirty = incompat & incompat_dirty != 0;
            const header_len = be.u32_(h, 100);
            if (incompat & incompat_compression != 0) {
                if (header_len <= 104 or h.len <= 104) return error.NotQcow2;
                header.compression = std.enums.fromInt(Compression, h[104]) orelse return error.UnknownCompression;
            }
        }
        // Every cluster of the disk needs an L1 entry.
        const l2_bits = header.cluster_bits - 3;
        const per_l1 = @as(u64, 1) << (header.cluster_bits + l2_bits);
        if (header.size > 1 << 56 or std.math.divCeil(u64, header.size, per_l1) catch unreachable > header.l1_size) return error.NotQcow2;
        if (header.backing_len > 1023) return error.NotQcow2;
        return header;
    }
};

/// A disk image to read: raw, or qcow2 (with its backing chain).
pub const Disk = struct {
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    /// The file's length.
    file_size: u64,
    /// The disk's size.
    size: u64,
    format: Format,

    pub const Format = union(enum) {
        raw,
        qcow2: *Qcow2,
    };

    /// Opens `path` (in `dir`), a raw or qcow2 image, by its first bytes. `files` opens the
    /// backing files, or refuses to.
    pub fn open(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, files: *Backing) !Disk {
        return openFile(gpa, io, dir, try dir.openFile(io, path, .{}), path, files, 0);
    }

    /// Takes `file` (closes it on an error, too), found at `path`.
    fn openFile(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, file: Io.File, path: []const u8, files: *Backing, depth: u32) anyerror!Disk {
        errdefer file.close(io);
        const st = try file.stat(io);
        var head: [512]u8 = @splat(0);
        const got = try file.readPositionalAll(io, &head, 0);
        if (got < 4 or !std.mem.eql(u8, head[0..4], magic)) {
            return .{ .gpa = gpa, .io = io, .file = file, .file_size = st.size, .size = st.size, .format = .raw };
        }
        const q = try gpa.create(Qcow2);
        errdefer gpa.destroy(q);
        q.* = try Qcow2.init(gpa, io, file, st.size, head[0..got]);
        errdefer q.deinit();
        if (q.header.backing_offset != 0 and q.header.backing_len > 0) {
            if (depth + 1 >= max_backing_depth) return error.BackingTooDeep;
            var name_buf: [1023]u8 = undefined;
            const name = name_buf[0..q.header.backing_len];
            if (try file.readPositionalAll(io, name, q.header.backing_offset) != name.len) return error.Corrupt;
            q.backing_name = try gpa.dupe(u8, name);
            const backing = try gpa.create(Disk);
            errdefer gpa.destroy(backing);
            const opened = try files.open(io, dir, path, name);
            backing.* = try openFile(gpa, io, dir, opened.file, opened.path, files, depth + 1);
            // From here on `q.deinit` closes it.
            q.backing = backing;
        }
        return .{ .gpa = gpa, .io = io, .file = file, .file_size = st.size, .size = q.header.size, .format = .{ .qcow2 = q } };
    }

    pub fn close(d: *Disk) void {
        switch (d.format) {
            .raw => {},
            .qcow2 => |q| {
                q.deinit();
                d.gpa.destroy(q);
            },
        }
        d.file.close(d.io);
    }

    /// Reads the disk's bytes at `offset` (zeros past its end).
    pub fn read(d: *Disk, offset: u64, out: []u8) anyerror!void {
        switch (d.format) {
            .raw => {
                if (offset >= d.file_size) return @memset(out, 0);
                const got = try d.file.readPositionalAll(d.io, out, offset);
                @memset(out[got..], 0);
            },
            .qcow2 => |q| try q.read(d.file, d.file_size, offset, out),
        }
    }

    pub fn formatName(d: *const Disk) []const u8 {
        return switch (d.format) {
            .raw => "raw",
            .qcow2 => |q| if (q.header.version == 2) "qcow2 v2" else "qcow2 v3",
        };
    }
};

pub const Qcow2 = struct {
    gpa: std.mem.Allocator,
    io: Io,
    header: Header,
    l1: []u64,
    /// L2 tables read so far, by their offset in the file.
    l2: std.AutoHashMapUnmanaged(u64, []u64) = .empty,
    backing: ?*Disk = null,
    backing_name: ?[]const u8 = null,
    /// The last compressed cluster, inflated (reads are often smaller than a cluster).
    cluster: []u8,
    cluster_at: ?u64 = null,
    /// A compressed cluster's bytes as stored.
    packed_bytes: []u8,
    zstd_window: ?[]u8 = null,
    stats: Stats = .{},

    fn init(gpa: std.mem.Allocator, io: Io, file: Io.File, file_size: u64, head: []const u8) !Qcow2 {
        const header = try Header.parse(head);
        const cluster_size = @as(usize, 1) << header.cluster_bits;
        if (header.l1_offset % 512 != 0 or header.l1_offset + @as(u64, header.l1_size) * 8 > file_size) return error.Corrupt;
        const l1 = try gpa.alloc(u64, header.l1_size);
        errdefer gpa.free(l1);
        if (try file.readPositionalAll(io, std.mem.sliceAsBytes(l1), header.l1_offset) != l1.len * 8) return error.Corrupt;
        for (l1) |*e| e.* = std.mem.bigToNative(u64, e.*);
        const cluster = try gpa.alloc(u8, cluster_size);
        errdefer gpa.free(cluster);
        // A compressed cluster takes at most a cluster plus the sector it starts in, as stored.
        const packed_bytes = try gpa.alloc(u8, cluster_size + 1024);
        errdefer gpa.free(packed_bytes);
        return .{ .gpa = gpa, .io = io, .header = header, .l1 = l1, .cluster = cluster, .packed_bytes = packed_bytes };
    }

    fn deinit(q: *Qcow2) void {
        var it = q.l2.valueIterator();
        while (it.next()) |t| q.gpa.free(t.*);
        q.l2.deinit(q.gpa);
        q.gpa.free(q.l1);
        q.gpa.free(q.cluster);
        q.gpa.free(q.packed_bytes);
        if (q.zstd_window) |w| q.gpa.free(w);
        if (q.backing) |b| {
            b.close();
            q.gpa.destroy(b);
        }
        if (q.backing_name) |n| q.gpa.free(n);
    }

    fn clusterSize(q: *const Qcow2) u64 {
        return @as(u64, 1) << q.header.cluster_bits;
    }

    /// The L2 entry of disk cluster `index`, 0 if its L2 table isn't allocated.
    fn entry(q: *Qcow2, file: Io.File, file_size: u64, index: u64) !u64 {
        const l2_bits = q.header.cluster_bits - 3;
        const l1_index = index >> l2_bits;
        const table_at = q.l1[@intCast(l1_index)] & offset_mask;
        if (table_at == 0) return 0;
        const gop = try q.l2.getOrPut(q.gpa, table_at);
        if (!gop.found_existing) {
            errdefer _ = q.l2.remove(table_at);
            if (table_at + q.clusterSize() > file_size) return error.Corrupt;
            const table = try q.gpa.alloc(u64, @intCast(q.clusterSize() / 8));
            errdefer q.gpa.free(table);
            if (try file.readPositionalAll(q.io, std.mem.sliceAsBytes(table), table_at) != q.clusterSize()) return error.Corrupt;
            for (table) |*e| e.* = std.mem.bigToNative(u64, e.*);
            gop.value_ptr.* = table;
        }
        return gop.value_ptr.*[@intCast(index & ((@as(u64, 1) << l2_bits) - 1))];
    }

    fn read(q: *Qcow2, file: Io.File, file_size: u64, offset: u64, out: []u8) !void {
        const cs = q.clusterSize();
        var pos = offset;
        var done: usize = 0;
        while (done < out.len) {
            const in_cluster = pos & (cs - 1);
            const n: usize = @intCast(@min(out.len - done, cs - in_cluster));
            const dst = out[done..][0..n];
            if (pos >= q.header.size) {
                @memset(dst, 0);
            } else {
                const index = pos >> q.header.cluster_bits;
                const e = try q.entry(file, file_size, index);
                if (e & l2_compressed != 0) {
                    try q.inflate(file, file_size, e, index);
                    @memcpy(dst, q.cluster[@intCast(in_cluster)..][0..n]);
                    q.count(in_cluster, .compressed);
                } else if (q.header.version == 3 and e & l2_zero != 0) {
                    @memset(dst, 0);
                    q.count(in_cluster, .zero);
                } else if (e & offset_mask != 0) {
                    const at = (e & offset_mask) + in_cluster;
                    if (at + n > file_size) return error.Corrupt;
                    if (try file.readPositionalAll(q.io, dst, at) != n) return error.Corrupt;
                    q.count(in_cluster, .data);
                } else if (q.backing) |b| {
                    try b.read(pos, dst);
                    q.count(in_cluster, .unallocated);
                } else {
                    @memset(dst, 0);
                    q.count(in_cluster, .unallocated);
                }
            }
            done += n;
            pos += n;
        }
    }

    fn count(q: *Qcow2, in_cluster: u64, comptime what: std.meta.FieldEnum(Stats)) void {
        if (in_cluster == 0) @field(q.stats, @tagName(what)) += 1;
    }

    /// Inflates the compressed cluster `index` (L2 entry `e`) into `q.cluster`.
    fn inflate(q: *Qcow2, file: Io.File, file_size: u64, e: u64, index: u64) !void {
        if (q.cluster_at == index) return;
        q.cluster_at = null;
        const x: u6 = @intCast(62 - (@as(u32, q.header.cluster_bits) - 8));
        const at = e & ((@as(u64, 1) << x) - 1);
        const sectors = (e & ~l2_compressed & ~(@as(u64, 1) << 63)) >> x;
        if (at >= file_size) return error.Corrupt;
        const len: usize = @intCast(@min((sectors + 1) * 512 - (at & 511), file_size - at, q.packed_bytes.len));
        const stored = q.packed_bytes[0..len];
        if (try file.readPositionalAll(q.io, stored, at) != len) return error.Corrupt;
        var in: Io.Reader = .fixed(stored);
        var out: Io.Writer = .fixed(q.cluster);
        const got = switch (q.header.compression) {
            .zlib => got: {
                var d: flate.Decompress = .init(&in, .raw, &.{});
                break :got d.reader.streamRemaining(&out) catch return error.Corrupt;
            },
            .zstd => got: {
                if (q.zstd_window == null) q.zstd_window = try q.gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                var d: zstd.Decompress = .init(&in, q.zstd_window.?, .{});
                // The stored bytes may go on past the frame (the rest of the last sector).
                d.reader.readSliceAll(q.cluster) catch return error.Corrupt;
                break :got q.cluster.len;
            },
        };
        if (got != q.cluster.len) return error.Corrupt;
        q.cluster_at = index;
    }
};

/// Builds qcow2 files for the tests: one L1 entry per L2 table, the clusters given.
pub const TestBuilder = struct {
    gpa: std.mem.Allocator,
    cluster_bits: u6 = 9,
    size: u64,
    version: u32 = 3,
    compression: Compression = .zlib,
    backing: []const u8 = "",
    /// The L2 entry of each disk cluster; `data` holds what the entries point at.
    entries: std.AutoArrayHashMapUnmanaged(u64, Cluster) = .empty,

    pub const Cluster = union(enum) {
        data: []const u8,
        /// The stored (compressed) bytes, placed at an odd offset as QEMU does.
        compressed: []const u8,
        zero,
    };

    pub fn deinit(b: *TestBuilder) void {
        b.entries.deinit(b.gpa);
    }

    pub fn build(b: *TestBuilder) ![]u8 {
        const cs = @as(u64, 1) << b.cluster_bits;
        const l2_entries = cs / 8;
        const l1_size: u32 = @intCast(@max(1, std.math.divCeil(u64, b.size, cs * l2_entries) catch unreachable));
        var file: std.ArrayList(u8) = .empty;
        errdefer file.deinit(b.gpa);
        // Cluster 0: the header (and the backing file's name); then the L1 table; then one L2
        // table per L1 entry; then the data.
        try file.appendNTimes(b.gpa, 0, @intCast(cs));
        const l1_at = file.items.len;
        try file.appendNTimes(b.gpa, 0, @intCast(std.mem.alignForward(u64, l1_size * 8, cs)));
        const l2_at = file.items.len;
        try file.appendNTimes(b.gpa, 0, @intCast(cs * l1_size));
        for (0..l1_size) |i| std.mem.writeInt(u64, file.items[l1_at + 8 * i ..][0..8], (l2_at + cs * i) | 1 << 63, .big);
        var it = b.entries.iterator();
        while (it.next()) |kv| {
            const index = kv.key_ptr.*;
            const e: u64 = switch (kv.value_ptr.*) {
                .zero => l2_zero,
                .data => |bytes| e: {
                    const at = file.items.len;
                    try file.appendSlice(b.gpa, bytes);
                    try file.appendNTimes(b.gpa, 0, @intCast(cs - bytes.len));
                    break :e at | 1 << 63;
                },
                .compressed => |bytes| e: {
                    try file.appendNTimes(b.gpa, 0, 100);
                    const at = file.items.len;
                    try file.appendSlice(b.gpa, bytes);
                    const x: u6 = @intCast(62 - (@as(u32, b.cluster_bits) - 8));
                    const sectors = (at + bytes.len - 1) / 512 - at / 512;
                    try file.appendNTimes(b.gpa, 0xee, @intCast(std.mem.alignForward(u64, file.items.len, 512) - file.items.len));
                    break :e at | sectors << x | l2_compressed;
                },
            };
            std.mem.writeInt(u64, file.items[l2_at + 8 * index ..][0..8], e, .big);
        }
        const h = file.items[0..@intCast(cs)];
        @memcpy(h[0..4], magic);
        std.mem.writeInt(u32, h[4..8], b.version, .big);
        if (b.backing.len > 0) {
            @memcpy(h[256..][0..b.backing.len], b.backing);
            std.mem.writeInt(u64, h[8..16], 256, .big);
            std.mem.writeInt(u32, h[16..20], @intCast(b.backing.len), .big);
        }
        std.mem.writeInt(u32, h[20..24], b.cluster_bits, .big);
        std.mem.writeInt(u64, h[24..32], b.size, .big);
        std.mem.writeInt(u32, h[36..40], l1_size, .big);
        std.mem.writeInt(u64, h[40..48], l1_at, .big);
        if (b.version == 3) {
            std.mem.writeInt(u32, h[96..100], 4, .big);
            std.mem.writeInt(u32, h[100..104], 112, .big);
            if (b.compression != .zlib) {
                std.mem.writeInt(u64, h[72..80], incompat_compression, .big);
                h[104] = @intFromEnum(b.compression);
            }
        } else {
            // v2 has no zero flag: a zero cluster is unallocated.
            for (b.entries.values()) |c| std.debug.assert(c != .zero);
        }
        return file.toOwnedSlice(b.gpa);
    }
};

fn deflateRaw(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c: flate.Compress = try .init(&out.writer, window, .raw, .default);
    try c.writer.writeAll(bytes);
    try c.finish();
    return out.toOwnedSlice();
}

test "qcow2: data, compressed, zero and unallocated clusters, v2 and v3" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var a: [512]u8 = undefined;
    for (&a, 0..) |*x, i| x.* = @truncate(i *% 7 +% 3);
    var c: [512]u8 = undefined;
    for (&c, 0..) |*x, i| x.* = @truncate(i / 9);
    const packed_c = try deflateRaw(gpa, &c);
    defer gpa.free(packed_c);

    for ([_]u32{ 2, 3 }) |version| {
        // 200 KiB: 400 clusters of 512 bytes, 64 entries per L2 table, so 7 L1 entries.
        var b: TestBuilder = .{ .gpa = gpa, .size = 200 << 10, .version = version };
        defer b.deinit();
        try b.entries.put(gpa, 0, .{ .data = &a });
        try b.entries.put(gpa, 1, .{ .compressed = packed_c });
        if (version == 3) try b.entries.put(gpa, 2, .zero);
        try b.entries.put(gpa, 399, .{ .data = &c });
        const bytes = try b.build();
        defer gpa.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "d.qcow2", .data = bytes });

        var files: Backing = .init(gpa, "d.qcow2", &.{});
        defer files.deinit();
        var d = try Disk.open(gpa, io, tmp.dir, "d.qcow2", &files);
        defer d.close();
        try std.testing.expectEqual(200 << 10, d.size);
        var out: [2048]u8 = undefined;
        try d.read(0, &out);
        try std.testing.expectEqualSlices(u8, &a, out[0..512]);
        try std.testing.expectEqualSlices(u8, &c, out[512..1024]);
        try std.testing.expect(std.mem.allEqual(u8, out[1024..], 0));
        // Unaligned, across clusters (the compressed one again, from its cache).
        try d.read(300, out[0..500]);
        try std.testing.expectEqualSlices(u8, a[300..], out[0..212]);
        try std.testing.expectEqualSlices(u8, c[0..288], out[212..500]);
        // The last cluster, and past the end.
        try d.read(399 * 512 + 500, out[0..100]);
        try std.testing.expectEqualSlices(u8, c[500..], out[0..12]);
        try std.testing.expect(std.mem.allEqual(u8, out[12..100], 0));
        const s = d.format.qcow2.stats;
        // Counted per read that starts a cluster: cluster 1 was read twice.
        try std.testing.expectEqual(2, s.compressed);
        try std.testing.expectEqual(@as(u64, if (version == 3) 1 else 0), s.zero);
    }
}

test "qcow2: a backing file, and what is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A raw base and an overlay that changes its second cluster and zeroes its third.
    var base: [4 * 512]u8 = undefined;
    for (&base, 0..) |*x, i| x.* = @truncate(i / 512 + 1);
    try tmp.dir.createDirPath(io, "img");
    try tmp.dir.writeFile(io, .{ .sub_path = "img/base.raw", .data = &base });
    const new: [512]u8 = @splat(0x55);
    var b: TestBuilder = .{ .gpa = gpa, .size = 8 * 512, .backing = "base.raw" };
    defer b.deinit();
    try b.entries.put(gpa, 1, .{ .data = &new });
    try b.entries.put(gpa, 2, .zero);
    const bytes = try b.build();
    defer gpa.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "img/top.qcow2", .data = bytes });

    var files: Backing = .init(gpa, "img/top.qcow2", &.{});
    defer files.deinit();
    var d = try Disk.open(gpa, io, tmp.dir, "img/top.qcow2", &files);
    defer d.close();
    var out: [8 * 512]u8 = undefined;
    try d.read(0, &out);
    try std.testing.expect(std.mem.allEqual(u8, out[0..512], 1));
    try std.testing.expect(std.mem.allEqual(u8, out[512..1024], 0x55));
    try std.testing.expect(std.mem.allEqual(u8, out[1024..1536], 0));
    try std.testing.expect(std.mem.allEqual(u8, out[1536..2048], 4));
    // Past the backing file's end: zeros.
    try std.testing.expect(std.mem.allEqual(u8, out[2048..], 0));
    try std.testing.expectEqualStrings("base.raw", d.format.qcow2.backing_name.?);

    // A missing backing file fails the open.
    var b2: TestBuilder = .{ .gpa = gpa, .size = 512, .backing = "nope.qcow2" };
    defer b2.deinit();
    const missing = try b2.build();
    defer gpa.free(missing);
    try tmp.dir.writeFile(io, .{ .sub_path = "img/missing.qcow2", .data = missing });
    try std.testing.expectError(error.FileNotFound, Disk.open(gpa, io, tmp.dir, "img/missing.qcow2", &files));

    // A backing chain that loops.
    var b3: TestBuilder = .{ .gpa = gpa, .size = 512, .backing = "loop.qcow2" };
    defer b3.deinit();
    const loop = try b3.build();
    defer gpa.free(loop);
    try tmp.dir.writeFile(io, .{ .sub_path = "img/loop.qcow2", .data = loop });
    try std.testing.expectError(error.BackingTooDeep, Disk.open(gpa, io, tmp.dir, "img/loop.qcow2", &files));

    // Headers that are refused.
    var h: [112]u8 = @splat(0);
    @memcpy(h[0..4], magic);
    std.mem.writeInt(u32, h[4..8], 3, .big);
    std.mem.writeInt(u32, h[20..24], 16, .big);
    std.mem.writeInt(u64, h[24..32], 1 << 30, .big);
    std.mem.writeInt(u32, h[36..40], 2, .big);
    std.mem.writeInt(u32, h[100..104], 112, .big);
    _ = try Header.parse(&h);
    std.mem.writeInt(u32, h[36..40], 1, .big);
    try std.testing.expectError(error.NotQcow2, Header.parse(&h)); // too small an L1 table
    std.mem.writeInt(u32, h[36..40], 2, .big);
    std.mem.writeInt(u32, h[32..36], 1, .big);
    try std.testing.expectError(error.Encrypted, Header.parse(&h));
    std.mem.writeInt(u32, h[32..36], 0, .big);
    for ([_]struct { u64, Error }{
        .{ incompat_corrupt, error.MarkedCorrupt },
        .{ incompat_data_file, error.ExternalDataFile },
        .{ incompat_extended_l2, error.ExtendedL2 },
        .{ 1 << 9, error.UnknownFeature },
    }) |case| {
        std.mem.writeInt(u64, h[72..80], case[0], .big);
        try std.testing.expectError(case[1], Header.parse(&h));
    }
    std.mem.writeInt(u64, h[72..80], incompat_dirty | incompat_compression, .big);
    h[104] = 1;
    const dirty = try Header.parse(&h);
    try std.testing.expect(dirty.dirty);
    try std.testing.expectEqual(.zstd, dirty.compression);
    h[104] = 7;
    try std.testing.expectError(error.UnknownCompression, Header.parse(&h));
    std.mem.writeInt(u32, h[4..8], 4, .big);
    try std.testing.expectError(error.UnsupportedVersion, Header.parse(&h));
    try std.testing.expectError(error.NotQcow2, Header.parse("QFI"));

    // A raw file is read as it is.
    var raw = try Disk.open(gpa, io, tmp.dir, "img/base.raw", &files);
    defer raw.close();
    try std.testing.expectEqualStrings("raw", raw.formatName());
    try std.testing.expectEqual(base.len, raw.size);
}

test "qcow2: backing files outside the image's directory are refused, unless named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The first bytes of the disk of `image`, with `allow` named.
    const T = struct {
        dir: Io.Dir,

        fn overlay(t: @This(), path: []const u8, backing: []const u8) !void {
            var b: TestBuilder = .{ .gpa = gpa, .size = 512, .backing = backing };
            defer b.deinit();
            const bytes = try b.build();
            defer gpa.free(bytes);
            try t.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        }

        fn expect(t: @This(), content: []const u8, path: []const u8, allow: []const []const u8) !void {
            var files: Backing = .init(gpa, path, allow);
            defer files.deinit();
            var d = try Disk.open(gpa, io, t.dir, path, &files);
            defer d.close();
            var out: [512]u8 = undefined;
            try d.read(0, &out);
            try std.testing.expectEqualStrings(content, std.mem.sliceTo(&out, 0));
        }

        fn refuse(t: @This(), err: anyerror, file: []const u8, path: []const u8, allow: []const []const u8) !void {
            var files: Backing = .init(gpa, path, allow);
            defer files.deinit();
            try std.testing.expectError(err, Disk.open(gpa, io, t.dir, path, &files));
            try std.testing.expectEqualStrings(file, files.last.?);
        }
    };
    const t: T = .{ .dir = tmp.dir };
    try tmp.dir.createDirPath(io, "img/sub");
    // Its name starts like the image's directory.
    try tmp.dir.createDirPath(io, "img2");
    try tmp.dir.writeFile(io, .{ .sub_path = "img2/key", .data = "secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "img/sub/base", .data = "base" });
    const key = try tmp.dir.realPathFileAlloc(io, "img2/key", arena);
    const base = try tmp.dir.realPathFileAlloc(io, "img/sub/base", arena);

    // An absolute name, ../ and a symlink, each as it is and as the last of a chain.
    try tmp.dir.symLink(io, "../img2/key", "img/link", .{});
    for ([_][]const u8{ key, "../img2/key", "sub/../../img2/key", "link" }) |name| {
        try t.overlay("img/top", name);
        try t.overlay("img/chain", "top");
        for ([_][]const u8{ "img/top", "img/chain" }) |path| {
            try t.refuse(error.BackingOutside, key, path, &.{});
            try t.refuse(error.BackingOutside, key, path, &.{ "img/sub/base", "img2", "nothing" });
            try t.expect("secret", path, &.{ "nothing", "img2/key" });
            try t.expect("secret", path, &.{key});
            try t.expect("secret", path, &.{"img/link"});
        }
    }

    // In the directory: below it, by an absolute name, and through a symlink to the directory.
    try tmp.dir.symLink(io, "img", "linked", .{ .is_directory = true });
    for ([_][]const u8{ "sub/base", "./sub/base", "../img/sub/base", base }) |name| {
        try t.overlay("img/top", name);
        try t.expect("base", "img/top", &.{});
        try t.expect("base", "linked/top", &.{});
    }

    // The rule goes by the directory of the image given, wherever the chain has got to: a named
    // backing file's own one, next to it, has to be named too.
    try t.overlay("img/top", "../img2/mid");
    try t.overlay("img2/mid", "key");
    try t.refuse(error.BackingOutside, key, "img/top", &.{"img2/mid"});
    try t.expect("secret", "img/top", &.{ "img2/mid", "img2/key" });
    // And one in a subdirectory may use a file above itself.
    try tmp.dir.writeFile(io, .{ .sub_path = "img/up", .data = "up" });
    try t.overlay("img/top", "sub/mid");
    try t.overlay("img/sub/mid", "../up");
    try t.expect("up", "img/top", &.{});

    // QEMU's other ways to name a backing file.
    for ([_][]const u8{ "json:{\"driver\":\"file\",\"filename\":\"/etc/passwd\"}", "file:base", "nbd://127.0.0.1/x" }) |name| {
        try t.overlay("img/top", name);
        try t.refuse(error.BackingNotFile, name, "img/top", &.{name});
    }

    // Not regular files, named or not: a directory, a device, and a pipe (nothing writes to it).
    try t.overlay("img/top", "sub");
    try t.refuse(error.BackingNotRegular, "img/sub", "img/top", &.{"img/sub"});
    if (@import("builtin").os.tag != .linux) return;
    try t.overlay("img/top", "/dev/zero");
    try t.refuse(error.BackingNotRegular, "/dev/zero", "img/top", &.{"/dev/zero"});
    const linux = std.os.linux;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(tmp.dir.handle, "img/pipe", linux.S.IFIFO | 0o600, 0)));
    try t.overlay("img/top", "pipe");
    try t.refuse(error.BackingNotRegular, "img/pipe", "img/top", &.{"img/pipe"});
}

test "qcow2: zstd clusters" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 512 bytes of "wasm-vm " made by `zstd -19 --no-check`, followed by padding as in an image.
    const frame = "\x28\xb5\x2f\xfd\x60\x00\x01\x7d\x00\x00\x40\x77\x61\x73\x6d\x2d\x76\x6d\x20\x01\x00\xf5\xd5\xcb\x05";
    var b: TestBuilder = .{ .gpa = gpa, .size = 1024, .compression = .zstd };
    defer b.deinit();
    try b.entries.put(gpa, 1, .{ .compressed = frame });
    const bytes = try b.build();
    defer gpa.free(bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "z.qcow2", .data = bytes });
    var files: Backing = .init(gpa, "z.qcow2", &.{});
    defer files.deinit();
    var d = try Disk.open(gpa, io, tmp.dir, "z.qcow2", &files);
    defer d.close();
    var out: [512]u8 = undefined;
    try d.read(512, &out);
    for (0..64) |i| try std.testing.expectEqualStrings("wasm-vm ", out[8 * i ..][0..8]);
}
