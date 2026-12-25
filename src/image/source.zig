//! Where the readers of disk image formats (qcow2.zig, src/diskfile/) get the image's bytes from: a
//! file of `wasm-vm image`, or one of the visitor's in the page. Everything in an image is untrusted,
//! so every read is checked against the file's size, and what a reader keeps of an image's tables,
//! which can claim to be of any size, is a fixed number of pages.

const std = @import("std");

pub const Source = struct {
    ctx: *anyopaque,
    /// The file's length.
    size: u64,
    /// Fills `out` from `offset`, all of it within the file.
    readFn: *const fn (ctx: *anyopaque, offset: u64, out: []u8) anyerror!void,

    /// Fills `out` from `offset`. error.Corrupt: that's not all in the file.
    pub fn read(s: Source, offset: u64, out: []u8) anyerror!void {
        if (offset > s.size or out.len > s.size - offset) return error.Corrupt;
        if (out.len > 0) try s.readFn(s.ctx, offset, out);
    }

    /// Bytes in memory as an image's (tests).
    pub fn fixed(bytes: *const []const u8) Source {
        return .{ .ctx = @ptrCast(@constCast(bytes)), .size = bytes.len, .readFn = struct {
            fn read(ctx: *anyopaque, offset: u64, out: []u8) anyerror!void {
                const b: *const []const u8 = @ptrCast(@alignCast(ctx));
                @memcpy(out, b.*[@intCast(offset)..][0..out.len]);
            }
        }.read };
    }
};

/// The numbers in an image's tables, wherever they are in the file, through a cache of its pages.
pub const Tables = struct {
    gpa: std.mem.Allocator,
    source: Source,
    pages: [max_pages]Page = @splat(.{}),
    used: usize = 0,
    /// Counts lookups; a page's `at` is its last one.
    clock: u64 = 0,

    pub const page_size = 64 << 10;
    const max_pages = 64;

    const Page = struct { number: u64 = 0, at: u64 = 0, bytes: []u8 = &.{} };

    pub fn deinit(t: *Tables) void {
        for (t.pages[0..t.used]) |p| t.gpa.free(p.bytes);
        t.used = 0;
    }

    /// The number at `offset` of the file.
    pub fn int(t: *Tables, comptime T: type, offset: u64, endian: std.builtin.Endian) anyerror!T {
        const n = @divExact(@bitSizeOf(T), 8);
        if (offset > t.source.size or n > t.source.size - offset) return error.Corrupt;
        const in: usize = @intCast(offset % page_size);
        if (in + n > page_size) {
            var bytes: [n]u8 = undefined;
            try t.source.read(offset, &bytes);
            return std.mem.readInt(T, &bytes, endian);
        }
        const bytes = try t.page(offset / page_size);
        return std.mem.readInt(T, bytes[in..][0..n], endian);
    }

    fn page(t: *Tables, number: u64) anyerror![]const u8 {
        t.clock += 1;
        // The one that wasn't looked at for the longest makes room.
        var oldest: usize = 0;
        for (t.pages[0..t.used], 0..) |*p, k| {
            if (p.number == number) {
                p.at = t.clock;
                return p.bytes;
            }
            if (p.at < t.pages[oldest].at) oldest = k;
        }
        const offset = number * page_size;
        const len: usize = @intCast(@min(page_size, t.source.size - offset));
        if (t.used < max_pages) {
            t.pages[t.used] = .{ .bytes = try t.gpa.alloc(u8, page_size) };
            oldest = t.used;
            t.used += 1;
        }
        const p = &t.pages[oldest];
        // (No page's, should the read fail.)
        p.number = std.math.maxInt(u64);
        p.at = 0;
        @memset(p.bytes[len..], 0);
        try t.source.read(offset, p.bytes[0..len]);
        p.number = number;
        p.at = t.clock;
        return p.bytes;
    }
};

test "source: reads stay in the file, tables of any size take a few pages" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 100 * Tables.page_size + 6);
    defer gpa.free(bytes);
    for (0..bytes.len / 4) |i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], @intCast(i), .little);
    const slice: []const u8 = bytes;
    const source: Source = .fixed(&slice);
    var out: [8]u8 = undefined;
    try source.read(bytes.len - 8, &out);
    try source.read(bytes.len, out[0..0]);
    for ([_]u64{ bytes.len - 7, bytes.len, bytes.len + 1, std.math.maxInt(u64) }) |at| try std.testing.expectError(error.Corrupt, source.read(at, &out));

    var tables: Tables = .{ .gpa = gpa, .source = source };
    defer tables.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..5000) |_| {
        const i = prng.random().uintLessThan(u32, @intCast(bytes.len / 4));
        try std.testing.expectEqual(i, try tables.int(u32, 4 * @as(u64, i), .little));
    }
    try std.testing.expectEqual(Tables.max_pages, tables.used);
    // Across two pages, and at the file's end.
    try std.testing.expectEqual(std.mem.readInt(u64, bytes[Tables.page_size - 3 ..][0..8], .big), try tables.int(u64, Tables.page_size - 3, .big));
    _ = try tables.int(u32, bytes.len - 4, .little);
    for ([_]u64{ bytes.len - 3, bytes.len, std.math.maxInt(u64) }) |at| try std.testing.expectError(error.Corrupt, tables.int(u32, at, .little));
}
