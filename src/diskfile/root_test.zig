//! Tests of the image readers against images qemu-img made (testdata/formats.sh), as they are and
//! damaged.

const std = @import("std");
const root = @import("root.zig");
const image = @import("image");
const Image = root.Image;
const Source = root.Source;
const Vhd = @import("vhd.zig").Vhd;
const Vhdx = @import("vhdx.zig").Vhdx;
const testing = std.testing;

const disk_size = (5 << 20) + 512;

/// The disk of the fixtures (formats.sh).
fn content(gpa: std.mem.Allocator) ![]u8 {
    const disk = try gpa.alloc(u8, disk_size);
    @memset(disk, 0);
    for ([_][2]usize{ .{ 0, 100 << 10 }, .{ (2 << 20) - (100 << 10), 300 << 10 }, .{ disk_size - 1536, 1536 } }) |range| {
        var at = range[0];
        while (at < range[0] + range[1]) : (at += 8) _ = std.fmt.bufPrint(disk[at..][0..8], "{d:0>7}\n", .{at / 512}) catch unreachable;
    }
    return disk;
}

const Fixture = struct { name: []const u8, format: []const u8, bytes: []const u8 };

fn fixture(comptime name: []const u8, format: []const u8) Fixture {
    return .{ .name = name, .format = format, .bytes = @embedFile("testdata/" ++ name ++ ".zst") };
}

const fixtures = [_]Fixture{
    fixture("v2.qcow2", "qcow2"),   fixture("v3.qcow2", "qcow2"),   fixture("deflate.qcow2", "qcow2"), fixture("zstd.qcow2", "qcow2"),
    fixture("sparse.vmdk", "vmdk"), fixture("stream.vmdk", "vmdk"), fixture("dynamic.vdi", "vdi"),     fixture("fixed.vdi", "vdi"),
    fixture("dynamic.vhd", "vhd"),  fixture("fixed.vhd", "vhd"),    fixture("dynamic.vhdx", "vhdx"),   fixture("fixed.vhdx", "vhdx"),
};

/// The image in the fixture.
fn unpack(gpa: std.mem.Allocator, f: Fixture) ![]u8 {
    var in: std.Io.Reader = .fixed(f.bytes);
    const buffer = try gpa.alloc(u8, 32 << 20);
    defer gpa.free(buffer);
    var d: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = 32 << 20 });
    var out: std.Io.Writer = .fixed(buffer);
    return gpa.dupe(u8, buffer[0..try d.reader.streamRemaining(&out)]);
}

fn get(comptime name: []const u8) ![]u8 {
    for (fixtures) |f| if (std.mem.eql(u8, f.name, name)) return unpack(testing.allocator, f);
    unreachable;
}

test "diskfile: each format's images are the disk they were made from" {
    const gpa = testing.allocator;
    const disk = try content(gpa);
    defer gpa.free(disk);
    const out = try gpa.alloc(u8, disk.len + 4096);
    defer gpa.free(out);
    for (fixtures) |f| {
        errdefer std.debug.print("{s}\n", .{f.name});
        const bytes = try unpack(gpa, f);
        defer gpa.free(bytes);
        const slice: []const u8 = bytes;
        var report: root.Report = .{};
        var im = Image.open(gpa, .fixed(&slice), &report) catch |err| {
            std.debug.print("{s}\n", .{report.text()});
            return err;
        };
        defer im.close();
        try testing.expectEqualStrings(f.format, @tagName(im.format));
        // (VHDs are made of whole MiB: zeros follow.)
        try testing.expect(im.size() >= disk.len and im.size() < disk.len + (1 << 20) + 1);
        // All at once, then pieces of any size and place, across blocks.
        try testing.expect(try im.read(0, out));
        try testing.expectEqualSlices(u8, disk, out[0..disk.len]);
        try testing.expect(std.mem.allEqual(u8, out[disk.len..], 0));
        var prng: std.Random.DefaultPrng = .init(7);
        const random = prng.random();
        for (0..200) |_| {
            const at = random.uintLessThan(usize, disk.len);
            const len = random.uintLessThan(usize, @min(200 << 10, disk.len - at) + 1);
            const any = try im.read(at, out[0..len]);
            try testing.expectEqualSlices(u8, disk[at..][0..len], out[0..len]);
            if (!any) try testing.expect(std.mem.allEqual(u8, disk[at..][0..len], 0));
        }
        // What isn't in the image is known without looking. (A fixed image has it all, and the VHDs'
        // blocks are too big.)
        if (!std.mem.startsWith(u8, f.name, "fixed") and !std.mem.startsWith(u8, f.format, "vhd")) try testing.expect(!try im.read(3 << 20, out[0 .. 512 << 10]));
        try testing.expect(!try im.read(im.size(), out[0..512]));
    }
}

/// Opening `bytes` is refused, with `text` in the reason.
fn expectRefused(bytes: []const u8, text: []const u8) !void {
    var report: root.Report = .{};
    var im = Image.open(testing.allocator, .fixed(&bytes), &report) catch |err| {
        try testing.expectEqual(error.Refused, err);
        if (std.mem.indexOf(u8, report.text(), text) == null) {
            std.debug.print("not \"{s}\": {s}\n", .{ text, report.text() });
            return error.TestUnexpectedResult;
        }
        return;
    };
    im.close();
    std.debug.print("opened, and should have been refused: {s}\n", .{text});
    return error.TestUnexpectedResult;
}

/// Little- or big-endian numbers written into an image.
fn put(bytes: []u8, at: usize, comptime T: type, value: T, endian: std.builtin.Endian) void {
    std.mem.writeInt(T, bytes[at..][0..@divExact(@bitSizeOf(T), 8)], value, endian);
}

/// stream.vmdk with its header's copy at the end, the only one that says where the grain directory is.
fn footed(gpa: std.mem.Allocator) ![]u8 {
    const s = try get("stream.vmdk");
    defer gpa.free(s);
    const out = try gpa.alloc(u8, s.len + 3 * 512);
    @memset(out[s.len..], 0);
    @memcpy(out[0..s.len], s);
    put(out, s.len, u64, 1, .little);
    put(out, s.len + 12, u32, 3, .little);
    @memcpy(out[s.len + 512 ..][0..512], s[0..512]);
    put(out, 56, u64, std.math.maxInt(u64), .little);
    return out;
}

test "diskfile: images that need something else are refused by name" {
    const gpa = testing.allocator;
    try expectRefused("", "isn't a disk image");
    try expectRefused("QFI", "isn't a disk image");
    try expectRefused("KDMV", "damaged");
    try expectRefused("QFI\xfb", "damaged");
    try expectRefused("conectix", "damaged");
    {
        const q = try get("v3.qcow2");
        defer gpa.free(q);
        // The incompatible features, at 72.
        for ([_]struct { u64, []const u8 }{ .{ 2, "marked corrupt" }, .{ 4, "in another file" }, .{ 16, "subclusters" }, .{ 1 << 40, "a feature" } }) |case| {
            put(q, 72, u64, case[0], .big);
            try expectRefused(q, case[1]);
        }
        put(q, 72, u64, 0, .big);
        put(q, 32, u32, 2, .big);
        try expectRefused(q, "encrypted");
        put(q, 32, u32, 0, .big);
        put(q, 4, u32, 4, .big);
        try expectRefused(q, "version");
        put(q, 4, u32, 3, .big);
        // A backing file; its name is the image's, so it's shown as text.
        const name = "../\x1b[31m<key>\n" ++ "x" ** 200;
        @memcpy(q[4096..][0..name.len], name);
        put(q, 8, u64, 4096, .big);
        put(q, 16, u32, name.len, .big);
        try expectRefused(q, "on top of another one, \"../?[31m<key>?" ++ "x" ** 86 ++ "...\", and");
        put(q, 8, u64, std.math.maxInt(u64), .big);
        try expectRefused(q, "damaged");
    }
    {
        const v = try get("sparse.vmdk");
        defer gpa.free(v);
        const text_at = 512 * std.mem.readInt(u64, v[28..36], .little);
        const text = v[@intCast(text_at)..][0 .. 20 * 512];
        const kind = std.mem.indexOf(u8, text, "monolithicSparse").?;
        @memcpy(text[kind..][0..16], "vmfsSparse\"     ");
        try expectRefused(v, "of a kind this page doesn't read (\"vmfsSparse\")");
        @memcpy(text[kind..][0..16], "monolithicSparse");
        const parent = std.mem.indexOf(u8, text, "parentCID=ffffffff").?;
        text[parent + 10] = '1';
        try expectRefused(v, "differencing");
        text[parent + 10] = 'f';
        // An extent of a split image has no descriptor.
        put(v, 36, u64, 0, .little);
        try expectRefused(v, "one part of a VMDK image of several files");
        put(v, 36, u64, 20, .little);
        put(v, 4, u32, 9, .little);
        try expectRefused(v, "version 9");
        put(v, 4, u32, 1, .little);
        // As VMware writes a stream: the header doesn't know where the directory is, a footer does.
        const disk = try content(gpa);
        defer gpa.free(disk);
        const s = try footed(gpa);
        defer gpa.free(s);
        var report: root.Report = .{};
        const slice: []const u8 = s;
        var im = try Image.open(gpa, .fixed(&slice), &report);
        defer im.close();
        const out = try gpa.alloc(u8, disk.len);
        defer gpa.free(out);
        _ = try im.read(0, out);
        try testing.expectEqualSlices(u8, disk, out);
        try expectRefused(s[0 .. s.len - 512], "cut off");
        try expectRefused(s[0..2000], "cut off");
        const flat = "# Disk DescriptorFile\nversion=1\nCID=1\nparentCID=ffffffff\ncreateType=\"monolithicFlat\"\n\nRW 8 FLAT \"my disk-flat.vmdk\" 0\n";
        try expectRefused(flat, "in the file \"my disk-flat.vmdk\" next to it");
        try expectRefused("# Disk DescriptorFile\ncreateType=\"twoGbMaxExtentSparse\"\nRW 8 SPARSE \"a-s001.vmdk\"\nRW 8 SPARSE \"a-s002.vmdk\"\n", "(\"twoGbMaxExtentSparse\"). Its disk is in 2 other files");
    }
    {
        const v = try get("dynamic.vdi");
        defer gpa.free(v);
        put(v, 76, u32, 4, .little);
        try expectRefused(v, "differencing");
        put(v, 76, u32, 1, .little);
        put(v, 360, u32, 4096, .little);
        try expectRefused(v, "sectors of 4096");
        put(v, 360, u32, 512, .little);
        put(v, 68, u32, 0x0000_0001, .little);
        try expectRefused(v, "version 0.1");
    }
    {
        const v = try get("dynamic.vhd");
        defer gpa.free(v);
        // Its footer damaged: the copy at the start does. Then that one too.
        v[v.len - 1] = 1;
        var report: root.Report = .{};
        const slice: []const u8 = v;
        var im = try Image.open(gpa, .fixed(&slice), &report);
        im.close();
        v[511] = 1;
        try expectRefused(v, "checksum");
        put(v, 60, u32, 4, .big);
        put(v, v.len - 512 + 60, u32, 4, .big);
        Vhd.seal(v);
        try expectRefused(v, "differencing");
        const f = try get("fixed.vhd");
        defer gpa.free(f);
        try expectRefused(f[f.len - 512 ..], "cut off");
    }
    {
        const v = try get("dynamic.vhdx");
        defer gpa.free(v);
        // The header with the higher sequence number has a log.
        const first = std.mem.readInt(u64, v[(64 << 10) + 8 ..][0..8], .little);
        const second = std.mem.readInt(u64, v[(128 << 10) + 8 ..][0..8], .little);
        const newest: usize = if (first > second) 64 << 10 else 128 << 10;
        v[newest + 48] = 1;
        Vhdx.seal(v);
        try expectRefused(v, "wasn't closed");
        // Damaged, the other one counts.
        v[newest + 4] +%= 1;
        var report: root.Report = .{};
        const slice: []const u8 = v;
        var im = try Image.open(gpa, .fixed(&slice), &report);
        im.close();
        v[(64 << 10) + 4] +%= 1;
        v[(128 << 10) + 4] +%= 1;
        try expectRefused(v, "neither of its headers");
    }
}

/// An allocator that gives at most `max` bytes at once.
const Limited = struct {
    child: std.mem.Allocator,
    max: usize,
    used: usize = 0,
    most: usize = 0,

    fn allocator(l: *Limited) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (l.used + len > l.max) return null;
        l.used += len;
        l.most = @max(l.most, l.used);
        return l.child.rawAlloc(len, alignment, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        l.used -= memory.len;
        l.child.rawFree(memory, alignment, ra);
    }
};

test "diskfile: damaged images give errors or wrong bytes, in little memory" {
    const gpa = testing.allocator;
    const out = try gpa.alloc(u8, 256 << 10);
    defer gpa.free(out);
    var prng: std.Random.DefaultPrng = .init(249);
    const random = prng.random();
    var opened: usize = 0;
    var refused: usize = 0;
    var bad_reads: usize = 0;
    for (fixtures) |f| {
        const good = try unpack(gpa, f);
        defer gpa.free(good);
        // The places that have something: the structures (and data), not the zeros between them.
        var places: std.ArrayList(u32) = .empty;
        defer places.deinit(gpa);
        for (good, 0..) |b, i| {
            // (Not the fixtures' lines, which are most of it.)
            const data = b == '\n' or std.ascii.isDigit(b);
            if (b != 0 and (!data or random.uintLessThan(u32, 1000) == 0)) try places.append(gpa, @intCast(i));
        }
        const bytes = try gpa.dupe(u8, good);
        defer gpa.free(bytes);
        for (0..400) |round| {
            var changed: [8]usize = undefined;
            const n = 1 + random.uintLessThan(usize, changed.len);
            for (changed[0..n]) |*at| {
                // Half of them in the first KiB, where most headers are.
                const place = if (random.boolean()) random.uintLessThan(usize, 1024) else places.items[random.uintLessThan(usize, places.items.len)] +| random.uintLessThan(u32, 8);
                at.* = @min(place, bytes.len - 1);
                bytes[at.*] = switch (random.uintLessThan(u32, 4)) {
                    0 => 0xff,
                    1 => bytes[at.*] ^ (@as(u8, 1) << random.int(u3)),
                    2 => 0,
                    else => random.int(u8),
                };
            }
            // With checksums that are right again, mostly: a hostile image has those.
            const sealed = round % 4 != 0;
            if (sealed) reseal(f, bytes);
            // Some cut short.
            const slice: []const u8 = if (round % 10 == 9) bytes[0..random.uintLessThan(usize, bytes.len)] else bytes;

            var limited: Limited = .{ .child = gpa, .max = 24 << 20 };
            var report: root.Report = .{};
            if (Image.open(limited.allocator(), .fixed(&slice), &report)) |opened_image| {
                var im = opened_image;
                defer im.close();
                opened += 1;
                const size = im.size();
                for (0..12) |k| {
                    const at = switch (k) {
                        0 => 0,
                        1 => size -| 512,
                        2 => size,
                        3 => 2 << 20,
                        else => random.uintLessThan(u64, @max(1, size)),
                    };
                    _ = im.read(at, out) catch |err| switch (err) {
                        error.Corrupt => bad_reads += 1,
                        else => return err,
                    };
                }
            } else |err| {
                if (err != error.Refused) return err;
                try testing.expect(report.text().len > 0);
                refused += 1;
            }
            try testing.expectEqual(0, limited.used);
            for (changed[0..n]) |at| bytes[at] = good[at];
            if (sealed) reseal(f, bytes);
        }
        try testing.expectEqualSlices(u8, good, bytes);
    }
    // (The loop gets everywhere.)
    try testing.expect(opened > 1000 and refused > 300 and bad_reads > 500);
}

fn reseal(f: Fixture, bytes: []u8) void {
    if (std.mem.eql(u8, f.format, "vhd")) Vhd.seal(bytes);
    if (std.mem.eql(u8, f.format, "vhdx")) Vhdx.seal(bytes);
}

test "diskfile: compressed data that asks for more than its cluster or grain is damaged" {
    const gpa = testing.allocator;
    var out: [512]u8 = undefined;
    // 16 MiB of zeros in a few KiB: twice, as the cluster of a qcow2 image and as a grain.
    const zeros = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    for ([_]std.compress.flate.Container{ .raw, .zlib }) |container| {
        var bomb: std.Io.Writer.Allocating = try .initCapacity(gpa, 64 << 10);
        defer bomb.deinit();
        var c: std.compress.flate.Compress = try .init(&bomb.writer, window, container, .default);
        try c.writer.writeAll(zeros);
        try c.finish();
        const bytes = switch (container) {
            .raw => q: {
                var b: image.qcow2.TestBuilder = .{ .gpa = gpa, .size = 1 << 20, .cluster_bits = 16 };
                defer b.deinit();
                try b.entries.put(gpa, 0, .{ .compressed = bomb.written() });
                break :q try b.build();
            },
            else => v: {
                const v = try get("stream.vmdk");
                // Its first grain.
                const directory: usize = @intCast(512 * std.mem.readInt(u64, v[56..64], .little));
                const table: usize = 512 * @as(usize, std.mem.readInt(u32, v[directory..][0..4], .little));
                const grain: usize = 512 * @as(usize, std.mem.readInt(u32, v[table..][0..4], .little));
                put(v, grain + 8, u32, @intCast(bomb.written().len), .little);
                // (What it overwrites doesn't matter: only this grain is read.)
                @memcpy(v[grain + 12 ..][0..@min(bomb.written().len, v.len - grain - 12)], bomb.written()[0..@min(bomb.written().len, v.len - grain - 12)]);
                break :v v;
            },
        };
        defer gpa.free(bytes);
        const slice: []const u8 = bytes;
        var limited: Limited = .{ .child = gpa, .max = 8 << 20 };
        var report: root.Report = .{};
        var im = try Image.open(limited.allocator(), .fixed(&slice), &report);
        defer im.close();
        try testing.expectError(error.Corrupt, im.read(0, &out));
        try testing.expect(limited.most < 1 << 20);
    }
}
