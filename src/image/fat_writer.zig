//! Builds a small FAT filesystem (FAT12, FAT16 or FAT32) with files in its root directory, in
//! memory: the cloud-init NoCloud seed disk of `wasm-vm image --cidata` (a filesystem labelled
//! CIDATA with user-data and meta-data), and FAT images for the tests of the page's FAT reader.
//!
//! 512-byte sectors, two FATs, no partition table (the whole disk is the filesystem, which
//! Linux and blkid take as they do a floppy). File names may have directories (`a/b/c`). Every
//! entry gets a long name (VFAT), so names like `user-data` keep their case; the short names
//! are just unique.

const std = @import("std");

pub const sector_size = 512;

pub const Type = enum { fat12, fat16, fat32 };

pub const File = struct {
    /// The path, directories separated by `/`.
    name: []const u8,
    data: []const u8,
};

pub const Options = struct {
    /// The image's size (a multiple of the sector size).
    size: u64 = 1 << 20,
    type: Type = .fat12,
    /// Up to 11 characters (upper case, as FAT stores it).
    label: []const u8 = "NO NAME",
    serial: u32 = 0x2026_0901,
    /// Sectors per cluster (null: the smallest that keeps the cluster count in the type's range).
    cluster_sectors: ?u8 = null,
};

pub const Error = error{ OutOfMemory, BadSize, BadName, TooManyFiles, NoSpace };

const attr_volume_id = 0x08;
const attr_directory = 0x10;
const attr_archive = 0x20;
const attr_lfn = 0x0f;
/// 2026-01-01 00:00 in FAT's date and time format.
const fat_date: u16 = (2026 - 1980) << 9 | 1 << 5 | 1;

/// The cluster count ranges that decide the type (Microsoft's FAT spec, which Linux follows).
pub fn typeOf(clusters: u64) Type {
    if (clusters < 4085) return .fat12;
    if (clusters < 65525) return .fat16;
    return .fat32;
}

const Geometry = struct {
    cluster_sectors: u32,
    reserved: u32,
    root_entries: u32,
    fat_sectors: u32,
    clusters: u32,

    fn rootSectors(g: Geometry) u32 {
        return g.root_entries * 32 / sector_size;
    }

    fn dataStart(g: Geometry) u32 {
        return g.reserved + 2 * g.fat_sectors + g.rootSectors();
    }
};

fn geometry(total: u32, t: Type, cluster_sectors: u32) ?Geometry {
    var g: Geometry = .{
        .cluster_sectors = cluster_sectors,
        .reserved = if (t == .fat32) 32 else 1,
        .root_entries = switch (t) {
            .fat12 => 224,
            .fat16 => 512,
            .fat32 => 0,
        },
        .fat_sectors = 1,
        .clusters = 0,
    };
    // The FATs' size depends on the cluster count, which depends on it: iterate.
    for (0..8) |_| {
        const fixed = g.reserved + g.rootSectors() + 2 * g.fat_sectors;
        if (fixed >= total) return null;
        g.clusters = (total - fixed) / cluster_sectors;
        const fat_bytes: u64 = switch (t) {
            .fat12 => (@as(u64, g.clusters) + 2) * 3 / 2 + 1,
            .fat16 => (@as(u64, g.clusters) + 2) * 2,
            .fat32 => (@as(u64, g.clusters) + 2) * 4,
        };
        const need: u32 = @intCast(ceilDiv(fat_bytes, sector_size));
        if (need <= g.fat_sectors) break;
        g.fat_sectors = need;
    }
    return if (typeOf(g.clusters) == t) g else null;
}

/// The filesystem's bytes (`options.size` of them), owned by the caller.
pub fn build(gpa: std.mem.Allocator, files: []const File, options: Options) Error![]u8 {
    if (options.size % sector_size != 0 or options.size / sector_size > std.math.maxInt(u32)) return error.BadSize;
    const total: u32 = @intCast(options.size / sector_size);
    const found: ?Geometry = if (options.cluster_sectors) |spc| geometry(total, options.type, spc) else g: {
        var spc: u32 = 1;
        while (spc <= 128) : (spc *= 2) if (geometry(total, options.type, spc)) |g| break :g g;
        break :g null;
    };
    const g = found orelse return error.BadSize;
    const cluster_bytes = g.cluster_sectors * sector_size;

    const disk = try gpa.alloc(u8, options.size);
    errdefer gpa.free(disk);
    @memset(disk, 0);
    var label: [11]u8 = @splat(' ');
    @memcpy(label[0..@min(11, options.label.len)], options.label[0..@min(11, options.label.len)]);

    // The boot sector (and on FAT32 the FSInfo sector and the backup boot sector).
    const b = disk[0..sector_size];
    b[0..3].* = .{ 0xeb, 0x58, 0x90 };
    @memcpy(b[3..11], "WASM-VM ");
    put(u16, b, 11, sector_size);
    b[13] = @intCast(g.cluster_sectors);
    put(u16, b, 14, @intCast(g.reserved));
    b[16] = 2;
    put(u16, b, 17, @intCast(g.root_entries));
    if (total < 0x10000 and options.type != .fat32) put(u16, b, 19, @intCast(total)) else put(u32, b, 32, total);
    b[21] = 0xf8;
    put(u16, b, 24, 32);
    put(u16, b, 26, 64);
    const ext: usize = if (options.type == .fat32) ext: {
        put(u32, b, 36, g.fat_sectors);
        put(u32, b, 44, 2); // the root directory's cluster
        put(u16, b, 48, 1); // FSInfo
        put(u16, b, 50, 6); // backup boot sector
        break :ext 64;
    } else ext: {
        put(u16, b, 22, @intCast(g.fat_sectors));
        break :ext 36;
    };
    b[ext] = 0x80;
    b[ext + 2] = 0x29;
    put(u32, b, ext + 3, options.serial);
    @memcpy(b[ext + 7 ..][0..11], &label);
    @memcpy(b[ext + 18 ..][0..8], switch (options.type) {
        .fat12 => "FAT12   ",
        .fat16 => "FAT16   ",
        .fat32 => "FAT32   ",
    });
    b[510] = 0x55;
    b[511] = 0xaa;

    // Clusters from 2 on: on FAT32 the root directory first, then the files in order.
    var fat: std.ArrayList(u32) = .empty;
    defer fat.deinit(gpa);
    try fat.appendSlice(gpa, &.{ 0x0fff_fff8, 0x0fff_ffff });
    const data_start = @as(u64, g.dataStart()) * sector_size;
    const Chain = struct {
        fn alloc(list: *std.ArrayList(u32), a: std.mem.Allocator, clusters: u32, n: u64) !u32 {
            if (n == 0) return 0;
            const first: u32 = @intCast(list.items.len);
            if (first + n > clusters + 2) return error.NoSpace;
            for (0..n) |i| try list.append(a, if (i + 1 == n) 0x0fff_ffff else first + @as(u32, @intCast(i)) + 1);
            return first;
        }
    };

    // The directory tree from the paths; directories get their clusters first (FAT32's root
    // directory at cluster 2), then the files' data in order.
    const Dir = struct {
        path: []const u8,
        parent: usize,
        cluster: u32 = 0,
        /// Entries: (name, file index or null for a subdirectory, its directory index).
        children: std.ArrayList(struct { name: []const u8, file: ?usize, dir: usize }) = .empty,
        bytes: u64 = 0,
    };
    var dirs: std.ArrayList(Dir) = .empty;
    defer {
        for (dirs.items) |*d| d.children.deinit(gpa);
        dirs.deinit(gpa);
    }
    try dirs.append(gpa, .{ .path = "", .parent = 0 });
    for (files, 0..) |f, fi| {
        var parent: usize = 0;
        var it = std.mem.splitScalar(u8, f.name, '/');
        var part = it.first();
        while (it.next()) |next| : (part = next) {
            const path = f.name[0 .. @intFromPtr(part.ptr) - @intFromPtr(f.name.ptr) + part.len];
            const existing = for (dirs.items, 0..) |d, k| {
                if (std.mem.eql(u8, d.path, path)) break k;
            } else null;
            parent = existing orelse k: {
                try checkName(part);
                try dirs.append(gpa, .{ .path = path, .parent = parent });
                try dirs.items[parent].children.append(gpa, .{ .name = part, .file = null, .dir = dirs.items.len - 1 });
                break :k dirs.items.len - 1;
            };
        }
        try checkName(part);
        try dirs.items[parent].children.append(gpa, .{ .name = part, .file = fi, .dir = 0 });
    }
    for (dirs.items, 0..) |*d, k| {
        // The label (root) or . and .., then each entry's long name entries and short entry.
        d.bytes = if (k == 0) 32 else 64;
        for (d.children.items) |c| d.bytes += 32 * (1 + ceilDiv(c.name.len, 13));
        if (k == 0 and options.type != .fat32) {
            if (d.bytes > g.root_entries * 32) return error.TooManyFiles;
            continue;
        }
        d.cluster = try Chain.alloc(&fat, gpa, g.clusters, @max(1, ceilDiv(d.bytes, cluster_bytes)));
    }
    var starts = try gpa.alloc(u32, files.len);
    defer gpa.free(starts);
    for (files, 0..) |f, i| {
        starts[i] = try Chain.alloc(&fat, gpa, g.clusters, ceilDiv(f.data.len, cluster_bytes));
        if (starts[i] != 0) @memcpy(disk[data_start + @as(u64, starts[i] - 2) * cluster_bytes ..][0..f.data.len], f.data);
    }
    var dir: std.ArrayList(u8) = .empty;
    defer dir.deinit(gpa);
    var numbered: usize = 0;
    for (dirs.items, 0..) |d, k| {
        dir.clearRetainingCapacity();
        var entry: [32]u8 = @splat(0);
        if (k == 0) {
            @memcpy(entry[0..11], &label);
            entry[11] = attr_volume_id;
            put(u16, &entry, 24, fat_date);
            try dir.appendSlice(gpa, &entry);
        } else {
            for ([_][]const u8{ ".", ".." }, [_]u32{ d.cluster, if (d.parent == 0) 0 else dirs.items[d.parent].cluster }) |dots, cluster| {
                entry = @splat(0);
                @memset(entry[0..11], ' ');
                @memcpy(entry[0..dots.len], dots);
                entry[11] = attr_directory;
                put(u16, &entry, 16, fat_date);
                put(u16, &entry, 24, fat_date);
                put(u16, &entry, 20, @intCast(cluster >> 16));
                put(u16, &entry, 26, @truncate(cluster));
                try dir.appendSlice(gpa, &entry);
            }
        }
        for (d.children.items) |c| {
            numbered += 1;
            if (c.file) |fi| {
                try appendEntries(gpa, &dir, c.name, files[fi].data.len, attr_archive, numbered, starts[fi]);
            } else {
                try appendEntries(gpa, &dir, c.name, 0, attr_directory, numbered, dirs.items[c.dir].cluster);
            }
        }
        const at = if (k == 0 and options.type != .fat32)
            @as(u64, g.reserved + 2 * g.fat_sectors) * sector_size
        else
            data_start + @as(u64, d.cluster - 2) * cluster_bytes;
        @memcpy(disk[at..][0..dir.items.len], dir.items);
    }

    // The FATs.
    for (0..2) |copy| {
        const at = (@as(u64, g.reserved) + copy * g.fat_sectors) * sector_size;
        const table = disk[at..][0 .. g.fat_sectors * sector_size];
        for (fat.items, 0..) |v, n| switch (options.type) {
            .fat12 => {
                const x: u16 = @intCast(v & 0xfff);
                const o = n * 3 / 2;
                if (n % 2 == 0) {
                    table[o] = @truncate(x);
                    table[o + 1] = (table[o + 1] & 0xf0) | @as(u8, @intCast(x >> 8));
                } else {
                    table[o] = (table[o] & 0x0f) | @as(u8, @truncate(x << 4));
                    table[o + 1] = @intCast(x >> 4);
                }
            },
            .fat16 => put(u16, table, n * 2, @intCast(v & 0xffff)),
            .fat32 => put(u32, table, n * 4, v),
        };
    }
    if (options.type == .fat32) {
        const info = disk[sector_size..][0..sector_size];
        put(u32, info, 0, 0x4161_5252);
        put(u32, info, 484, 0x6141_7272);
        put(u32, info, 488, g.clusters + 2 - @as(u32, @intCast(fat.items.len)));
        put(u32, info, 492, @intCast(fat.items.len));
        info[510] = 0x55;
        info[511] = 0xaa;
        @memcpy(disk[6 * sector_size ..][0..sector_size], b);
    }
    return disk;
}

fn checkName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 255 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadName;
    for (name) |c| if (c < 0x20 or c >= 0x7f or std.mem.indexOfScalar(u8, "\\/:*?\"<>|", c) != null) return error.BadName;
}

/// An entry's long name entries (last part first) and its short entry, named `X~<n>`.
fn appendEntries(gpa: std.mem.Allocator, dir: *std.ArrayList(u8), name: []const u8, len: u64, attr: u8, n: usize, start: u32) Error!void {
    if (len > std.math.maxInt(u32)) return error.NoSpace;
    var short: [11]u8 = @splat(' ');
    short[0] = std.ascii.toUpper(if (std.ascii.isAlphanumeric(name[0])) name[0] else '_');
    _ = std.fmt.bufPrint(short[1..8], "~{d}", .{n}) catch return error.TooManyFiles;
    var sum: u8 = 0;
    for (short) |c| sum = (sum >> 1 | sum << 7) +% c;

    const parts = ceilDiv(name.len, 13);
    var p = parts;
    while (p > 0) : (p -= 1) {
        var e: [32]u8 = @splat(0);
        e[0] = @intCast(p | if (p == parts) @as(usize, 0x40) else 0);
        e[11] = attr_lfn;
        e[13] = sum;
        const offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
        for (offsets, 0..) |o, k| {
            const at = (p - 1) * 13 + k;
            const ch: u16 = if (at < name.len) name[at] else if (at == name.len) 0 else 0xffff;
            put(u16, &e, o, ch);
        }
        try dir.appendSlice(gpa, &e);
    }
    var e: [32]u8 = @splat(0);
    @memcpy(e[0..11], &short);
    e[11] = attr;
    put(u16, &e, 16, fat_date);
    put(u16, &e, 18, fat_date);
    put(u16, &e, 24, fat_date);
    put(u16, &e, 20, @intCast(start >> 16));
    put(u16, &e, 26, @truncate(start));
    put(u32, &e, 28, @intCast(len));
    try dir.appendSlice(gpa, &e);
}

fn ceilDiv(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

fn put(comptime T: type, bytes: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], v, .little);
}

test build {
    const gpa = std.testing.allocator;
    const seed = try build(gpa, &.{
        .{ .name = "meta-data", .data = "instance-id: wasm-vm\n" },
        .{ .name = "user-data", .data = "#cloud-config\n" },
    }, .{ .label = "CIDATA" });
    defer gpa.free(seed);
    try std.testing.expectEqual(1 << 20, seed.len);
    try std.testing.expectEqualStrings("CIDATA     ", seed[43..54]);
    try std.testing.expectEqualStrings("FAT12   ", seed[54..62]);
    // The root directory starts with the label, then the long name of meta-data.
    const root = (1 + 2 * @as(usize, std.mem.readInt(u16, seed[22..24], .little))) * sector_size;
    try std.testing.expectEqualStrings("CIDATA     ", seed[root..][0..11]);
    try std.testing.expectEqual(0x41, seed[root + 32]);
    try std.testing.expectEqual('m', seed[root + 33]);

    try std.testing.expectError(error.BadName, build(gpa, &.{.{ .name = "a:b", .data = "" }}, .{}));
    try std.testing.expectError(error.BadName, build(gpa, &.{.{ .name = "a//b", .data = "" }}, .{}));
    try std.testing.expectError(error.BadSize, build(gpa, &.{}, .{ .size = 1000 }));
    // FAT32 needs at least 65525 clusters.
    try std.testing.expectError(error.BadSize, build(gpa, &.{}, .{ .type = .fat32, .cluster_sectors = 1 }));
    try std.testing.expectEqual(.fat16, typeOf(4085));
}
