//! The chunked disk format the page loads lazily (web/disk.js): the disk cut into fixed-size
//! chunks, each stored as `chunks/<hash>` (compressed) where <hash> is the first 16 bytes of the
//! SHA-256 of its uncompressed bytes, in hex. All-zero chunks aren't stored, and equal chunks are
//! stored once. vm.json lists them in order (`Index`).

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;

pub const Compression = enum {
    none,
    @"deflate-raw",
};

pub const Hash = [32]u8;

pub const Options = struct {
    chunk_size: u32 = 128 << 10,
    compression: Compression = .@"deflate-raw",
    level: flate.Compress.Options = .default,
    /// Also writes the disk here as a raw file (the all-zero chunks as holes).
    raw: ?Io.File = null,
};

/// What gets cut into chunks: `size` bytes that `read` renders.
pub const Source = struct {
    ctx: *const anyopaque,
    size: u64,
    read: *const fn (ctx: *const anyopaque, io: Io, offset: u64, out: []u8) anyerror!void,
};

pub const Index = struct {
    size: u64,
    chunk_size: u32,
    compression: Compression,
    /// null: all zeros.
    chunks: []?Hash,
    /// Chunk files written (after deduplication) and their total size.
    stored: u64 = 0,
    stored_bytes: u64 = 0,

    pub fn deinit(index: *Index, gpa: std.mem.Allocator) void {
        gpa.free(index.chunks);
    }

    /// vm.json's `disk` object.
    pub fn writeJson(index: *const Index, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"size\":{d},\"chunk_size\":{d},\"compression\":\"{t}\",\"chunks\":[", .{ index.size, index.chunk_size, index.compression });
        for (index.chunks, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            if (i % 8 == 0) try w.writeByte('\n');
            if (c) |h| try w.print("\"{s}\"", .{&h}) else try w.writeAll("null");
        }
        try w.writeAll("]}");
    }
};

pub fn hashOf(bytes: []const u8) Hash {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16], .lower);
}

/// Cuts `source` (its size a multiple of the chunk size) into chunks, written to `dir/chunks/`.
pub fn write(gpa: std.mem.Allocator, io: Io, source: Source, dir: Io.Dir, options: Options) !Index {
    if (options.chunk_size == 0 or options.chunk_size % 512 != 0 or source.size % options.chunk_size != 0) return error.BadChunkSize;
    var chunks_dir = try dir.createDirPathOpen(io, "chunks", .{});
    defer chunks_dir.close(io);
    const n: usize = @intCast(source.size / options.chunk_size);
    var index: Index = .{
        .size = source.size,
        .chunk_size = options.chunk_size,
        .compression = options.compression,
        .chunks = try gpa.alloc(?Hash, n),
    };
    errdefer index.deinit(gpa);
    const bytes = try gpa.alloc(u8, options.chunk_size);
    defer gpa.free(bytes);
    // Deflate can grow incompressible data a little.
    const packed_bytes = try gpa.alloc(u8, options.chunk_size + options.chunk_size / 8 + 1024);
    defer gpa.free(packed_bytes);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    var seen: std.AutoHashMapUnmanaged(Hash, void) = .empty;
    defer seen.deinit(gpa);

    for (index.chunks, 0..) |*c, i| {
        try source.read(source.ctx, io, @as(u64, i) * options.chunk_size, bytes);
        if (std.mem.allEqual(u8, bytes, 0)) {
            c.* = null;
            continue;
        }
        if (options.raw) |f| try f.writePositionalAll(io, bytes, @as(u64, i) * options.chunk_size);
        const h = hashOf(bytes);
        c.* = h;
        if ((try seen.getOrPut(gpa, h)).found_existing) continue;
        const stored = switch (options.compression) {
            .none => bytes,
            .@"deflate-raw" => stored: {
                var out: Io.Writer = .fixed(packed_bytes);
                compress.* = try .init(&out, window, .raw, options.level);
                try compress.writer.writeAll(bytes);
                try compress.finish();
                break :stored out.buffered();
            },
        };
        try chunks_dir.writeFile(io, .{ .sub_path = &h, .data = stored });
        index.stored += 1;
        index.stored_bytes += stored.len;
    }
    if (options.raw) |f| try f.setLength(io, source.size);
    return index;
}

/// A source over bytes in memory.
pub fn memorySource(bytes: *const []const u8) Source {
    return .{ .ctx = @ptrCast(bytes), .size = bytes.len, .read = struct {
        fn f(ctx: *const anyopaque, _: Io, offset: u64, out: []u8) anyerror!void {
            const b: *const []const u8 = @ptrCast(@alignCast(ctx));
            @memcpy(out, b.*[@intCast(offset)..][0..out.len]);
        }
    }.f };
}

test write {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Four chunks of 4 KiB: data, zeros, the same data again, incompressible data.
    const disk = try gpa.alloc(u8, 4 * 4096);
    defer gpa.free(disk);
    @memset(disk, 0);
    for (disk[0..4096], 0..) |*x, i| x.* = @truncate(i / 7);
    @memcpy(disk[2 * 4096 ..][0..4096], disk[0..4096]);
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(disk[3 * 4096 ..]);
    const slice: []const u8 = disk;

    var index = try write(gpa, io, memorySource(&slice), tmp.dir, .{ .chunk_size = 4096 });
    defer index.deinit(gpa);
    try std.testing.expectEqual(4, index.chunks.len);
    try std.testing.expectEqual(null, index.chunks[1]);
    try std.testing.expectEqual(index.chunks[0].?, index.chunks[2].?);
    try std.testing.expectEqual(2, index.stored);
    try std.testing.expectEqualStrings(&hashOf(disk[3 * 4096 ..]), &index.chunks[3].?);

    // The stored chunks inflate to the disk's bytes.
    for ([_]usize{ 0, 3 }) |i| {
        const name = try std.fmt.allocPrint(gpa, "chunks/{s}", .{&index.chunks[i].?});
        defer gpa.free(name);
        const stored = try tmp.dir.readFileAlloc(io, name, gpa, .unlimited);
        defer gpa.free(stored);
        if (i == 0) try std.testing.expect(stored.len < 1024);
        var in: Io.Reader = .fixed(stored);
        var window: [flate.max_window_len]u8 = undefined;
        var decompress: flate.Decompress = .init(&in, .raw, &window);
        var out: [4096]u8 = undefined;
        try decompress.reader.readSliceAll(&out);
        try std.testing.expectEqualSlices(u8, disk[i * 4096 ..][0..4096], &out);
        try std.testing.expectError(error.EndOfStream, decompress.reader.takeByte());
    }

    var json_buffer: [1024]u8 = undefined;
    var json: Io.Writer = .fixed(&json_buffer);
    try index.writeJson(&json);
    const parsed = try std.json.parseFromSlice(struct {
        size: u64,
        chunk_size: u32,
        compression: []const u8,
        chunks: []const ?[]const u8,
    }, gpa, json.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(4 * 4096, parsed.value.size);
    try std.testing.expectEqualStrings("deflate-raw", parsed.value.compression);
    try std.testing.expectEqual(null, parsed.value.chunks[1]);
    try std.testing.expectEqualStrings(&index.chunks[3].?, parsed.value.chunks[3].?);

    try std.testing.expectError(error.BadChunkSize, write(gpa, io, memorySource(&slice), tmp.dir, .{ .chunk_size = 3 * 4096 }));
}
