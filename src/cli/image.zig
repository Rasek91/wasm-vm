//! `wasm-vm image`: builds a bootable image directory for `?image=`: vm.json, the kernel, an
//! initramfs and the root disk as chunks (image/chunk.zig), the disk an ext4 filesystem made from a
//! directory (image/ext4_writer.zig) or a disk image given as it is.

const std = @import("std");
const Io = std.Io;
const image = @import("image");

/// The guest's /init (src/guest/init.zig, built for aarch64 Linux).
const init_elf = @embedFile("init.elf");

pub const usage =
    \\usage: wasm-vm image --rootfs <dir|disk image> --kernel <file> --out <dir>
    \\                     [--modules <dir> | --initrd <file>] [--load <module,...>]
    \\                     [--append <cmdline>] [--size <MiB> | --free <MiB>] [--ram <MiB>]
    \\                     [--chunk-size <KiB>] [--raw <file>]
    \\  --rootfs      directory to put on an ext4 disk (files owned by root), or a disk image
    \\  --kernel      arm64 Linux kernel (Image, Image.gz or vmlinuz.efi)
    \\  --out         the image directory to write (vm.json, kernel, initrd, chunks/)
    \\  --modules     the kernel's /lib/modules/<version>: the initramfs gets the modules for
    \\                the disk (--load) and an /init that mounts it
    \\  --initrd      an initramfs to use instead
    \\  --load        modules for the initramfs (default: virtio_mmio,virtio_blk,ext4)
    \\  --append      kernel command line (default: console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw)
    \\  --size        the filesystem's size (default: what the files need plus --free)
    \\  --free        free space on the filesystem (default: 256)
    \\  --ram         guest RAM (default: 512)
    \\  --chunk-size  chunk size (default: 128)
    \\  --raw         also write the disk as a raw (sparse) file, for e2fsck
    \\
;

pub const Options = struct {
    rootfs: []const u8 = "",
    kernel: []const u8 = "",
    out: []const u8 = "",
    modules: ?[]const u8 = null,
    initrd: ?[]const u8 = null,
    load: []const u8 = "virtio_mmio,virtio_blk,ext4",
    append: []const u8 = "console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw",
    size_mib: ?u64 = null,
    free_mib: u64 = 256,
    ram_mib: u32 = 512,
    chunk_kib: u32 = 128,
    raw: ?[]const u8 = null,
};

pub fn parseArgs(args: []const [:0]const u8) error{InvalidArgs}!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 == args.len) return error.InvalidArgs;
        const flag = args[i];
        const value = args[i + 1];
        const eql = struct {
            fn f(a: []const u8, comptime b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (eql(flag, "--rootfs")) {
            o.rootfs = value;
        } else if (eql(flag, "--kernel")) {
            o.kernel = value;
        } else if (eql(flag, "--out")) {
            o.out = value;
        } else if (eql(flag, "--modules")) {
            o.modules = value;
        } else if (eql(flag, "--initrd")) {
            o.initrd = value;
        } else if (eql(flag, "--load")) {
            o.load = value;
        } else if (eql(flag, "--append")) {
            o.append = value;
        } else if (eql(flag, "--size")) {
            o.size_mib = try number(u64, value, 1);
        } else if (eql(flag, "--free")) {
            o.free_mib = try number(u64, value, 0);
        } else if (eql(flag, "--ram")) {
            o.ram_mib = try number(u32, value, 16);
        } else if (eql(flag, "--chunk-size")) {
            o.chunk_kib = try number(u32, value, 4);
            if (!std.math.isPowerOfTwo(o.chunk_kib) or o.chunk_kib > 16 << 10) return error.InvalidArgs;
        } else if (eql(flag, "--raw")) {
            o.raw = value;
        } else return error.InvalidArgs;
    }
    if (o.rootfs.len == 0 or o.kernel.len == 0 or o.out.len == 0) return error.InvalidArgs;
    if (o.modules != null and o.initrd != null) return error.InvalidArgs;
    return o;
}

fn number(comptime T: type, text: []const u8, min: T) error{InvalidArgs}!T {
    const n = std.fmt.parseInt(T, text, 10) catch return error.InvalidArgs;
    return if (n < min) error.InvalidArgs else n;
}

/// Builds the image directory, reporting on `log`.
pub fn run(gpa: std.mem.Allocator, io: Io, o: Options, log: *Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = Io.Dir.cwd();
    const chunk_size = o.chunk_kib << 10;

    try cwd.createDirPath(io, o.out);
    var out = try cwd.openDir(io, o.out, .{});
    defer out.close(io);

    // The disk.
    const disk_start = Io.Clock.awake.now(io);
    var fs: ?image.ext4.Image = null;
    defer if (fs) |*f| f.deinit();
    var raw_file: ?Io.File = null;
    defer if (raw_file) |f| f.close(io);
    var raw_size: u64 = 0;
    const st = try cwd.statFile(io, o.rootfs, .{});
    if (st.kind == .directory) {
        var tree = try image.tree.Tree.init(arena);
        try image.tree.fromDir(&tree, io, o.rootfs, .{});
        const time = newest(tree.root);
        var uuid: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&time), &uuid, .{});
        fs = try image.ext4.plan(gpa, io, &tree, .{
            .blocks = if (o.size_mib) |m| m << 20 >> 12 else null,
            .free_bytes = o.free_mib << 20,
            .align_blocks = chunk_size / image.ext4.block_size,
            .uuid = uuid[0..16].*,
            .label = "root",
            .time = time,
        });
        const f = &fs.?;
        try log.print("ext4: {d} MiB, {d} files, {d} directories, {d} inodes and {d} MiB used ({d:.1} s)\n", .{
            f.size() >> 20,
            f.files,
            f.dirs,
            f.used_inodes,
            f.used_blocks * image.ext4.block_size >> 20,
            seconds(io, disk_start),
        });
        try log.flush();
        if (o.raw) |path| {
            const file = try cwd.createFile(io, path, .{});
            defer file.close(io);
            const buffer = try gpa.alloc(u8, 1 << 20);
            defer gpa.free(buffer);
            try image.ext4.writeRaw(f, io, file, buffer);
        }
    } else {
        raw_file = try cwd.openFile(io, o.rootfs, .{});
        raw_size = std.mem.alignForward(u64, st.size, chunk_size);
    }

    const source: image.chunk.Source = if (fs) |*f| .{ .ctx = f, .size = f.size(), .read = struct {
        fn read(ctx: *const anyopaque, io_: Io, offset: u64, buf: []u8) anyerror!void {
            const img: *const image.ext4.Image = @ptrCast(@alignCast(ctx));
            try img.render(io_, offset, buf);
        }
    }.read } else .{ .ctx = &raw_file.?, .size = raw_size, .read = struct {
        fn read(ctx: *const anyopaque, io_: Io, offset: u64, buf: []u8) anyerror!void {
            const file: *const Io.File = @ptrCast(@alignCast(ctx));
            const got = try file.readPositionalAll(io_, buf, offset);
            @memset(buf[got..], 0);
        }
    }.read };
    const chunk_start = Io.Clock.awake.now(io);
    var index = try image.chunk.write(gpa, io, source, out, .{ .chunk_size = chunk_size });
    defer index.deinit(gpa);
    var zero: usize = 0;
    for (index.chunks) |c| zero += @intFromBool(c == null);
    try log.print("disk: {d} chunks of {d} KiB, {d} all zero, {d} stored ({d:.1} MiB compressed, {d:.1} s)\n", .{
        index.chunks.len,
        o.chunk_kib,
        zero,
        index.stored,
        @as(f64, @floatFromInt(index.stored_bytes)) / (1 << 20),
        seconds(io, chunk_start),
    });

    // The kernel and the initramfs.
    const kernel = try cwd.readFileAlloc(io, o.kernel, arena, .limited(512 << 20));
    try out.writeFile(io, .{ .sub_path = "kernel", .data = kernel });
    const initrd: ?[]const u8 = if (o.initrd) |path|
        try cwd.readFileAlloc(io, path, arena, .limited(1 << 30))
    else if (o.modules) |path| initrd: {
        var dir = try cwd.openDir(io, path, .{});
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, o.load, ',');
        while (it.next()) |name| try names.append(arena, name);
        break :initrd try image.initramfs.build(arena, io, init_elf, dir, names.items);
    } else null;
    if (initrd) |bytes| try out.writeFile(io, .{ .sub_path = "initrd", .data = bytes });
    try log.print("kernel: {d:.1} MiB, initrd: {d:.1} MiB\n", .{ mib(kernel.len), mib(if (initrd) |b| b.len else 0) });

    // vm.json.
    var json: Io.Writer.Allocating = try .initCapacity(gpa, 64 << 10);
    defer json.deinit();
    const w = &json.writer;
    try w.print("{{\"version\":1,\"kernel\":\"kernel\",", .{});
    if (initrd != null) try w.writeAll("\"initrd\":\"initrd\",");
    try w.print("\"append\":{f},\"ram\":{d},\"disk\":", .{ std.json.fmt(o.append, .{}), o.ram_mib });
    try index.writeJson(w);
    try w.writeAll("}\n");
    try out.writeFile(io, .{ .sub_path = "vm.json", .data = json.written() });
    try log.print("wrote {s}/vm.json\n", .{o.out});
}

/// The newest modification time in the tree (the filesystem's times, so that the same files
/// give the same image).
fn newest(n: *const image.tree.Node) i64 {
    var t = n.mtime;
    if (n.kind == .dir) for (n.children.items) |e| {
        t = @max(t, newest(e.node));
    };
    return t;
}

fn seconds(io: Io, start: Io.Timestamp) f64 {
    const ns = start.durationTo(Io.Clock.awake.now(io)).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn mib(n: usize) f64 {
    return @as(f64, @floatFromInt(n)) / (1 << 20);
}

test parseArgs {
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k" }));
    const o = try parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--modules", "m", "--size", "300", "--chunk-size", "64" });
    try std.testing.expectEqualStrings("m", o.modules.?);
    try std.testing.expectEqual(300, o.size_mib.?);
    try std.testing.expectEqual(64, o.chunk_kib);
    try std.testing.expectEqual(512, o.ram_mib);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--chunk-size", "96" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--modules", "m", "--initrd", "i" }));
}

test run {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(base);
    try tmp.dir.createDirPath(io, "root/etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/etc/hostname", .data = "vm\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Image", .data = "kernel" });
    const path = struct {
        fn f(b: []const u8, name: []const u8) ![:0]u8 {
            return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ b, name }, 0);
        }
    }.f;
    const root = try path(base, "root");
    defer gpa.free(root);
    const kernel = try path(base, "Image");
    defer gpa.free(kernel);
    const out = try path(base, "out");
    defer gpa.free(out);
    const o = try parseArgs(&.{ "--rootfs", root, "--kernel", kernel, "--out", out, "--free", "4", "--ram", "256" });
    var log_buffer: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);
    try run(gpa, io, o, &log);

    const json = try tmp.dir.readFileAlloc(io, "out/vm.json", gpa, .unlimited);
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(struct {
        version: u32,
        kernel: []const u8,
        append: []const u8,
        ram: u32,
        disk: struct { size: u64, chunk_size: u32, compression: []const u8, chunks: []const ?[]const u8 },
    }, gpa, json, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqual(256, v.ram);
    try std.testing.expectEqualStrings("console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw", v.append);
    try std.testing.expectEqual(v.disk.size, v.disk.chunks.len * v.disk.chunk_size);
    try std.testing.expect(v.disk.size >= 4 << 20);
    // The superblock's chunk is stored, most of the empty filesystem isn't.
    try std.testing.expect(v.disk.chunks[0] != null);
    var zero: usize = 0;
    for (v.disk.chunks) |c| zero += @intFromBool(c == null);
    try std.testing.expect(zero > v.disk.chunks.len / 2);
    const stored = try std.fmt.allocPrint(gpa, "out/chunks/{s}", .{v.disk.chunks[0].?});
    defer gpa.free(stored);
    try tmp.dir.access(io, stored, .{});
    const k = try tmp.dir.readFileAlloc(io, "out/kernel", gpa, .unlimited);
    defer gpa.free(k);
    try std.testing.expectEqualStrings("kernel", k);
}
