//! The small initramfs `wasm-vm image` builds: /init (src/guest/init.zig) and the kernel modules
//! the root filesystem needs (dependencies first, as modules.dep says), gzipped newc cpio. The
//! Alpine initramfs is ~9 MB and would still need ext4 from the modloop; this one is ~1 MB.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;

/// The modules for a virtio-blk disk with ext4 (Alpine's virt kernel has them as modules).
pub const default_modules = [_][]const u8{ "virtio_mmio", "virtio_blk", "ext4" };

/// The paths (relative to the modules directory) of `wanted` and what they depend on, each once,
/// dependencies first. `dep` is modules.dep's text.
pub fn resolve(gpa: std.mem.Allocator, dep: []const u8, wanted: []const []const u8) ![]const []const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: std.StringHashMapUnmanaged([]const u8) = .empty; // name -> modules.dep line
    var lines = std.mem.tokenizeScalar(u8, dep, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try paths.put(arena, try normalized(arena, moduleName(line[0..colon])), line);
    }
    var order: std.ArrayList([]const u8) = .empty;
    errdefer order.deinit(gpa);
    var done: std.StringHashMapUnmanaged(bool) = .empty; // path -> loaded (false: being visited)
    for (wanted) |name| try visit(arena, gpa, &paths, &done, &order, name, 0);
    return order.toOwnedSlice(gpa);
}

fn visit(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    paths: *const std.StringHashMapUnmanaged([]const u8),
    done: *std.StringHashMapUnmanaged(bool),
    order: *std.ArrayList([]const u8),
    name: []const u8,
    depth: u32,
) !void {
    const line = paths.get(try normalized(arena, name)) orelse return error.UnknownModule;
    const colon = std.mem.indexOfScalar(u8, line, ':').?;
    const path = line[0..colon];
    if (done.get(path)) |loaded| {
        if (!loaded) return error.DependencyLoop;
        return;
    }
    try done.put(arena, path, false);
    // modules.dep lists the dependencies so that the last one loads first.
    var deps: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
    while (it.next()) |d| try deps.append(arena, moduleName(d));
    var i = deps.items.len;
    while (i > 0) {
        i -= 1;
        try visit(arena, gpa, paths, done, order, deps.items[i], depth + 1);
    }
    try done.put(arena, path, true);
    try order.append(gpa, path);
}

fn normalized(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, name);
    std.mem.replaceScalar(u8, out, '-', '_');
    return out;
}

/// "kernel/fs/ext4/ext4.ko.gz" -> "ext4" (dashes are underscores in module names).
fn moduleName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return base[0 .. std.mem.indexOf(u8, base, ".ko") orelse base.len];
}

/// A newc cpio archive under construction.
pub const Cpio = struct {
    bytes: std.ArrayList(u8) = .empty,
    ino: u32 = 1,

    pub const Kind = enum(u32) { file = 0o100000, dir = 0o040000, char = 0o020000 };

    pub fn add(c: *Cpio, gpa: std.mem.Allocator, name: []const u8, kind: Kind, mode: u32, data: []const u8, rdev: [2]u32) !void {
        const fields = [_]u32{
            c.ino, @intFromEnum(kind) | mode, 0, 0, if (kind == .dir) 2 else 1, 0, @intCast(data.len), 0, 0, rdev[0], rdev[1], @intCast(name.len + 1), 0,
        };
        c.ino += 1;
        try c.bytes.appendSlice(gpa, "070701");
        for (fields) |f| try c.bytes.print(gpa, "{x:0>8}", .{f});
        try c.bytes.appendSlice(gpa, name);
        try c.bytes.append(gpa, 0);
        try c.pad(gpa);
        try c.bytes.appendSlice(gpa, data);
        try c.pad(gpa);
    }

    fn pad(c: *Cpio, gpa: std.mem.Allocator) !void {
        while (c.bytes.items.len % 4 != 0) try c.bytes.append(gpa, 0);
    }

    pub fn finish(c: *Cpio, gpa: std.mem.Allocator) ![]u8 {
        try c.add(gpa, "TRAILER!!!", .file, 0, "", .{ 0, 0 });
        return c.bytes.toOwnedSlice(gpa);
    }
};

/// A file to add to the initramfs (its directory is made, 0755).
pub const File = struct {
    name: []const u8,
    data: []const u8,
    mode: u32 = 0o644,
};

/// The gzipped initramfs: /init and the modules (with their dependencies) from `modules_dir`
/// (a /lib/modules/<version> directory), or none, and `files` (/container/ for an OCI image).
pub fn build(gpa: std.mem.Allocator, io: Io, init_elf: []const u8, modules_dir: ?Io.Dir, wanted: []const []const u8, files: []const File) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cpio: Cpio = .{};
    try cpio.add(arena, "dev", .dir, 0o755, "", .{ 0, 0 });
    try cpio.add(arena, "dev/console", .char, 0o600, "", .{ 5, 1 });
    try cpio.add(arena, "proc", .dir, 0o555, "", .{ 0, 0 });
    try cpio.add(arena, "newroot", .dir, 0o755, "", .{ 0, 0 });
    if (modules_dir) |dir| {
        const dep = try dir.readFileAlloc(io, "modules.dep", arena, .limited(16 << 20));
        const paths = try resolve(arena, dep, wanted);
        try cpio.add(arena, "modules", .dir, 0o755, "", .{ 0, 0 });
        var order: std.ArrayList(u8) = .empty;
        for (paths) |path| {
            var data = try dir.readFileAlloc(io, path, arena, .limited(64 << 20));
            if (std.mem.endsWith(u8, path, ".gz")) {
                data = try gunzip(arena, data);
            } else if (!std.mem.endsWith(u8, path, ".ko")) return error.UnsupportedModuleCompression;
            const name = try std.fmt.allocPrint(arena, "{s}.ko", .{moduleName(path)});
            try cpio.add(arena, try std.fmt.allocPrint(arena, "modules/{s}", .{name}), .file, 0o644, data, .{ 0, 0 });
            try order.print(arena, "{s}\n", .{name});
        }
        try cpio.add(arena, "modules/order", .file, 0o644, order.items, .{ 0, 0 });
    }
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    for (files) |f| {
        if (std.fs.path.dirname(f.name)) |dir| if (!(try dirs.getOrPut(arena, dir)).found_existing) {
            try cpio.add(arena, dir, .dir, 0o755, "", .{ 0, 0 });
        };
        try cpio.add(arena, f.name, .file, f.mode, f.data, .{ 0, 0 });
    }
    try cpio.add(arena, "init", .file, 0o755, init_elf, .{ 0, 0 });
    const archive = try cpio.finish(arena);

    var out: Io.Writer.Allocating = try .initCapacity(gpa, archive.len / 2 + 4096);
    errdefer out.deinit();
    const window = try arena.alloc(u8, flate.max_window_len);
    const compress = try arena.create(flate.Compress);
    compress.* = try .init(&out.writer, window, .gzip, .best);
    try compress.writer.writeAll(archive);
    try compress.finish();
    return out.toOwnedSlice();
}

fn gunzip(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var in: Io.Reader = .fixed(data);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var decompress: flate.Decompress = .init(&in, .gzip, window);
    return decompress.reader.allocRemaining(gpa, .limited(256 << 20));
}

test resolve {
    const gpa = std.testing.allocator;
    const dep =
        \\kernel/fs/mbcache.ko:
        \\kernel/fs/ext4/ext4.ko: kernel/lib/crc/crc16.ko kernel/fs/mbcache.ko kernel/fs/jbd2/jbd2.ko
        \\kernel/fs/jbd2/jbd2.ko:
        \\kernel/lib/crc/crc16.ko:
        \\kernel/drivers/virtio/virtio_mmio.ko:
        \\kernel/drivers/block/virtio_blk.ko.gz:
        \\kernel/a/loop-a.ko: kernel/a/loop_b.ko
        \\kernel/a/loop_b.ko: kernel/a/loop-a.ko
        \\
    ;
    const order = try resolve(gpa, dep, &default_modules);
    defer gpa.free(order);
    const want = [_][]const u8{
        "kernel/drivers/virtio/virtio_mmio.ko", "kernel/drivers/block/virtio_blk.ko.gz",
        "kernel/fs/jbd2/jbd2.ko",               "kernel/fs/mbcache.ko",
        "kernel/lib/crc/crc16.ko",              "kernel/fs/ext4/ext4.ko",
    };
    try std.testing.expectEqual(want.len, order.len);
    for (want, order) |w, o| try std.testing.expectEqualStrings(w, o);
    try std.testing.expectError(error.UnknownModule, resolve(gpa, dep, &.{"nope"}));
    try std.testing.expectError(error.DependencyLoop, resolve(gpa, dep, &.{"loop_a"}));
}

test build {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "modules.dep", .data = "kernel/x.ko: kernel/y.ko.gz\nkernel/y.ko.gz:\n" });
    try tmp.dir.createDirPath(io, "kernel");
    try tmp.dir.writeFile(io, .{ .sub_path = "kernel/x.ko", .data = "module x" });
    // y is gzipped.
    {
        var out: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
        defer out.deinit();
        const window = try gpa.alloc(u8, flate.max_window_len);
        defer gpa.free(window);
        const compress = try gpa.create(flate.Compress);
        defer gpa.destroy(compress);
        compress.* = try .init(&out.writer, window, .gzip, .default);
        try compress.writer.writeAll("module y");
        try compress.finish();
        try tmp.dir.writeFile(io, .{ .sub_path = "kernel/y.ko.gz", .data = out.written() });
    }
    const gz = try build(gpa, io, "ELF", tmp.dir, &.{"x"}, &.{
        .{ .name = "container/cmd", .data = "/bin/sh\x00" },
        .{ .name = "container/ids", .data = "0 0\n" },
    });
    defer gpa.free(gz);
    const archive = try gunzip(gpa, gz);
    defer gpa.free(archive);

    // Walk the archive.
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var at: usize = 0;
    var order: []const u8 = "";
    var y: []const u8 = "";
    while (true) {
        const h = archive[at..][0..110];
        try std.testing.expectEqualStrings("070701", h[0..6]);
        const field = struct {
            fn f(hh: []const u8, i: usize) !u32 {
                return std.fmt.parseInt(u32, hh[6 + 8 * i ..][0..8], 16);
            }
        }.f;
        const size = try field(h, 6);
        const name_len = try field(h, 11);
        const name = archive[at + 110 ..][0 .. name_len - 1];
        at = std.mem.alignForward(usize, at + 110 + name_len, 4);
        const data = archive[at..][0..size];
        at = std.mem.alignForward(usize, at + size, 4);
        if (std.mem.eql(u8, name, "TRAILER!!!")) break;
        try names.print(gpa, "{s} ", .{name});
        if (std.mem.eql(u8, name, "dev/console")) try std.testing.expectEqual(0o020600, try field(h, 1));
        if (std.mem.eql(u8, name, "modules/order")) order = data;
        if (std.mem.eql(u8, name, "modules/y.ko")) y = data;
    }
    try std.testing.expectEqualStrings("dev dev/console proc newroot modules modules/y.ko modules/x.ko modules/order container container/cmd container/ids init ", names.items);
    try std.testing.expectEqualStrings("y.ko\nx.ko\n", order);
    try std.testing.expectEqualStrings("module y", y);
}
