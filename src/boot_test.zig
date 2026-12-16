//! Tests of the direct loader's readers (src/engine/boot/) against disk images made by the
//! image tools (src/image/): our ext4 and FAT writers, mkfs.ext4 and mkfs.vfat when the host has
//! them, and mkfs.btrfs's filesystems in src/engine/boot/testdata/. A module of its own, so that
//! it can see both directories.

const std = @import("std");
const Io = std.Io;
const disk = @import("engine/boot/disk.zig");
const ext4 = @import("engine/boot/ext4.zig");
const fat = @import("engine/boot/fat.zig");
const btrfs = @import("engine/boot/btrfs.zig");
const gpt = @import("engine/boot/gpt.zig");
const loader = @import("engine/boot/loader.zig");
const ext4_writer = @import("image/ext4_writer.zig");
const fat_writer = @import("image/fat_writer.zig");
const tree = @import("image/tree.zig");

const testing = std.testing;

/// Bytes that differ by position, for file contents.
fn pattern(arena: std.mem.Allocator, len: usize, seed: u8) ![]u8 {
    const out = try arena.alloc(u8, len);
    for (out, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 4096 +% seed);
    return out;
}

/// Adds a file, and the directories it is in.
fn add(t: *tree.Tree, path: []const u8, bytes: []const u8, mode: u16) !void {
    if (std.fs.path.dirname(path)) |dir| _ = try t.mkdirs(dir);
    _ = try t.addFile(path, bytes, mode);
}

/// Renders an ext4 image from our writer.
fn ext4Image(arena: std.mem.Allocator, t: *tree.Tree) ![]u8 {
    var img = try ext4_writer.plan(arena, testing.io, t, .{ .free_bytes = 2 << 20, .uuid = .{ 0xbb, 0xa8, 0xec, 0x68, 0xd9, 0xff, 0x4e, 0xf0, 0x8c, 0x8f, 0x02, 0xd7, 0xae, 0x2e, 0x88, 0x0b }, .label = "root", .time = 1700000000 });
    defer img.deinit();
    const bytes = try arena.alloc(u8, @intCast(img.size()));
    try img.render(testing.io, 0, bytes);
    return bytes;
}

fn expectFile(fs: *ext4.Fs, path: []const u8, want: []const u8) !void {
    const i = try fs.lookup(path) orelse {
        std.debug.print("not found: {s}\n", .{path});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(want.len, i.size);
    const got = try fs.gpa.alloc(u8, want.len);
    // File data reads, with an odd start too.
    try fs.read(&i, 0, got, got.len, true);
    try testing.expectEqualSlices(u8, want, got);
    if (want.len > 5000) {
        try fs.read(&i, 4999, got[0..100], 100, false);
        try testing.expectEqualSlices(u8, want[4999..][0..100], got[0..100]);
    }
}

test "ext4 reader: our writer's filesystem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try tree.Tree.init(arena);
    const small = "console=ttyAMA0\n";
    try add(&t, "boot/grub/grub.cfg", small, 0o644);
    const kernel = try pattern(arena, 3 << 20, 1);
    try add(&t, "boot/vmlinuz-6.12", kernel, 0o644);
    // Every other block zero: holes, so many extents that they need a leaf block.
    const sparse = try pattern(arena, 600 * 4096 + 77, 2);
    for (0..300) |k| @memset(sparse[(2 * k + 1) * 4096 ..][0..4096], 0);
    try add(&t, "boot/sparse", sparse, 0o644);
    const bin = try t.mkdirs("usr/bin");
    for (0..500) |k| try add(&t, try std.fmt.allocPrint(arena, "usr/bin/tool-{d}", .{k}), try std.fmt.allocPrint(arena, "#{d}", .{k}), 0o755);
    try t.put(try t.mkdirs("boot"), "vmlinuz", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = "vmlinuz-6.12" }));
    try t.put(bin, "abs", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = "/boot/grub/../grub/grub.cfg" }));
    const long_target = try std.fmt.allocPrint(arena, "/{s}/../boot/grub/grub.cfg", .{"x" ** 100});
    _ = try t.mkdirs("x" ** 100);
    try t.put(bin, "slow", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = long_target }));
    try t.put(bin, "loop", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = "loop" }));

    const bytes = try ext4Image(arena, &t);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var fs = (try ext4.Fs.probe(arena, .whole(&d))).?;
    try testing.expectEqualStrings("root", fs.labelText());
    try expectFile(&fs, "/boot/grub/grub.cfg", small);
    try expectFile(&fs, "boot/vmlinuz-6.12", kernel);
    try expectFile(&fs, "/boot/vmlinuz", kernel);
    try expectFile(&fs, "/boot/sparse", sparse);
    try expectFile(&fs, "/usr/bin/tool-499", "#499");
    try expectFile(&fs, "/usr/bin/abs", small);
    try expectFile(&fs, "/usr/bin/slow", small);
    try expectFile(&fs, "/usr/./bin/../bin/tool-7", "#7");
    try testing.expectEqual(null, try fs.lookup("/usr/bin/loop"));
    try testing.expectEqual(null, try fs.lookup("/usr/bin/tool-500"));
    try testing.expectEqual(null, try fs.lookup("/boot/grub/grub.cfg/x"));
    const root = try fs.inode(ext4.root_ino);
    try testing.expectEqual(4, (try fs.list(&root, null)).len); // boot, usr, lost+found, x...

    // Not ext4.
    const zeros: []const u8 = try arena.alloc(u8, 8192);
    @memset(@constCast(zeros), 0);
    var z = disk.memory(&zeros);
    try testing.expectEqual(null, try ext4.Fs.probe(arena, .whole(&z)));
}

/// Runs a host program; false if the host doesn't have it.
fn host(io: Io, argv: []const []const u8) !bool {
    Io.Dir.cwd().access(io, argv[0], .{}) catch return false;
    const result = try std.process.run(testing.allocator, io, .{ .argv = argv });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("{s}:\n{s}{s}\n", .{ argv[0], result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
    return true;
}

test "ext4 reader: mkfs.ext4's filesystems (journal, 64bit, metadata_csum, htree, inline data, ext2)" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, "src/boot/grub");
    try tmp.dir.createDirPath(io, "src/many");
    const big = try pattern(arena, 700 << 10, 3); // past the double indirect blocks at 1 KiB
    try tmp.dir.writeFile(io, .{ .sub_path = "src/boot/vmlinuz", .data = big });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/boot/grub/grub.cfg", .data = "menuentry x { linux /boot/vmlinuz }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tiny", .data = "inline" });
    for (0..800) |k| {
        const name = try std.fmt.allocPrint(arena, "src/many/entry-with-a-longer-name-{d}", .{k});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name[9..] });
    }
    try tmp.dir.symLink(io, "boot/vmlinuz", "src/vmlinuz", .{});

    const mkfs = "/usr/sbin/mkfs.ext4";
    const src = try std.fmt.allocPrint(arena, "{s}/src", .{base});
    const cases = [_][]const []const u8{
        &.{ "-b", "4096" }, // the host's defaults: journal, 64bit, metadata_csum, ...
        &.{ "-b", "1024", "-O", "inline_data" },
        &.{ "-t", "ext2", "-b", "1024" },
        &.{ "-b", "2048", "-O", "meta_bg,^resize_inode" },
    };
    for (cases, 0..) |options, k| {
        const img = try std.fmt.allocPrint(arena, "{s}/fs{d}.img", .{ base, k });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ mkfs, "-q", "-F", "-d", src, "-L", "fixture" });
        try argv.appendSlice(arena, options);
        try argv.appendSlice(arena, &.{ img, "16M" });
        if (!try host(io, argv.items)) return;
        // Index the big directory (htree), as a filesystem that grew would have.
        _ = host(io, &.{ "/usr/sbin/e2fsck", "-fyD", img }) catch {};
        const bytes = try tmp.dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "fs{d}.img", .{k}), arena, .unlimited);
        const slice: []const u8 = bytes;
        var d = disk.memory(&slice);
        var fs = (try ext4.Fs.probe(arena, .whole(&d))).?;
        try testing.expectEqualStrings("fixture", fs.labelText());
        try expectFile(&fs, "/boot/vmlinuz", big);
        try expectFile(&fs, "/vmlinuz", big);
        try expectFile(&fs, "/tiny", "inline");
        try expectFile(&fs, "/many/entry-with-a-longer-name-0", "entry-with-a-longer-name-0");
        try expectFile(&fs, "/many/entry-with-a-longer-name-799", "entry-with-a-longer-name-799");
        try testing.expectEqual(null, try fs.lookup("/many/entry-with-a-longer-name-800"));
        const many = (try fs.lookup("/many")).?;
        try testing.expectEqual(800, (try fs.list(&many, null)).len);
    }
}

test "FAT reader: our writer's FAT12, FAT16 and FAT32" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big = try pattern(arena, 300 << 10, 4);
    const files = [_]fat_writer.File{
        .{ .name = "user-data", .data = "#cloud-config\n" },
        .{ .name = "meta-data", .data = "instance-id: x\n" },
        .{ .name = "EFI/debian/grubaa64.efi", .data = big },
        .{ .name = "EFI/debian/grub.cfg", .data = "search.fs_uuid x root\n" },
        .{ .name = "loader/entries/a-very-long-entry-name-for-lfn.conf", .data = "linux /vmlinuz\n" },
        .{ .name = "empty", .data = "" },
    };
    for ([_]struct { fat_writer.Type, u64 }{ .{ .fat12, 2 << 20 }, .{ .fat16, 8 << 20 }, .{ .fat32, 40 << 20 } }) |case| {
        const bytes = try fat_writer.build(arena, &files, .{ .size = case[1], .type = case[0], .label = "CIDATA", .serial = 0x8f3a1c31 });
        const slice: []const u8 = bytes;
        var d = disk.memory(&slice);
        var fs = (try fat.Fs.probe(arena, .whole(&d))).?;
        try testing.expectEqual(@as(fat.Type, @enumFromInt(@intFromEnum(case[0]))), fs.type);
        try testing.expectEqualStrings("CIDATA", fs.labelText());
        var uuid: [9]u8 = undefined;
        try testing.expectEqualStrings("8F3A-1C31", fs.uuidText(&uuid));
        for (files) |f| {
            const node = (try fs.lookup(f.name)).?;
            try testing.expectEqual(f.data.len, node.size);
            const got = try arena.alloc(u8, f.data.len);
            try fs.read(node, 0, got, got.len, true);
            try testing.expectEqualSlices(u8, f.data, got);
        }
        // Case-insensitive, an odd offset, and the directories.
        const node = (try fs.lookup("/efi/DEBIAN/GrubAA64.EFI")).?;
        var part: [1000]u8 = undefined;
        try fs.read(node, 70001, &part, part.len, false);
        try testing.expectEqualSlices(u8, big[70001..][0..1000], &part);
        try testing.expectEqual(null, try fs.lookup("/EFI/nope"));
        try testing.expectEqual(5, (try fs.list(fs.rootNode(), null)).len);
        try testing.expect((try fs.lookup("/EFI/debian/..")).?.dir);
    }
}

test "FAT reader: mkfs.vfat's filesystems" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    for ([_]struct { []const u8, u64, fat.Type }{ .{ "12", 2 << 20, .fat12 }, .{ "16", 32 << 20, .fat16 }, .{ "32", 64 << 20, .fat32 } }) |case| {
        const name = try std.fmt.allocPrint(arena, "fat{s}.img", .{case[0]});
        const f = try tmp.dir.createFile(io, name, .{});
        try f.setLength(io, case[1]);
        f.close(io);
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
        if (!try host(io, &.{ "/usr/sbin/mkfs.vfat", "-F", case[0], "-n", "ESP", "-i", "12345678", path })) return;
        const bytes = try tmp.dir.readFileAlloc(io, name, arena, .unlimited);
        const slice: []const u8 = bytes;
        var d = disk.memory(&slice);
        var fs = (try fat.Fs.probe(arena, .whole(&d))).?;
        try testing.expectEqual(case[2], fs.type);
        try testing.expectEqualStrings("ESP", fs.labelText());
        var uuid: [9]u8 = undefined;
        try testing.expectEqualStrings("1234-5678", fs.uuidText(&uuid));
        try testing.expectEqual(0, (try fs.list(fs.rootNode(), null)).len);
        try testing.expectEqual(null, try fs.lookup("/EFI"));
    }
}

/// A GPT disk like Debian's cloud images: partition 15 a FAT ESP at 1 MiB, partition 1 the
/// root filesystem after it.
fn gptDisk(arena: std.mem.Allocator, esp: []const u8, root: []const u8) ![]u8 {
    const esp_lba = 2048;
    const root_lba = esp_lba + esp.len / 512;
    const bytes = try arena.alloc(u8, (root_lba + root.len / 512 + 64) * 512);
    @memset(bytes, 0);
    gpt.testTable(bytes, &.{ .{ root_lba, root_lba + root.len / 512 - 1, 0 }, .{ esp_lba, root_lba - 1, 14 } });
    @memcpy(bytes[esp_lba * 512 ..][0..esp.len], esp);
    @memcpy(bytes[root_lba * 512 ..][0..root.len], root);
    return bytes;
}

fn planOf(d: *disk.Disk, gpa: std.mem.Allocator, selector: []const u8, why: *Io.Writer) loader.Error!loader.Plan {
    const p = try loader.plan(gpa, d, selector, why);
    // Then the files, as the engine reads them.
    const k = try gpa.alloc(u8, @intCast(p.kernel.size()));
    try p.kernel.read(k);
    for (p.initrds) |i| try i.read(try gpa.alloc(u8, @intCast(i.size())));
    return p;
}

test "loader: a GPT disk with grub.cfg on ext4, as Debian's cloud images" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try tree.Tree.init(arena);
    const kernel = try pattern(arena, 1 << 20, 5);
    const initrd = try pattern(arena, 300 << 10, 6);
    try add(&t, "boot/vmlinuz-6.12.118+deb13-cloud-arm64", kernel, 0o644);
    try add(&t, "boot/initrd.img-6.12.118+deb13-cloud-arm64", initrd, 0o644);
    try add(&t, "boot/grub/grub.cfg",
        \\set default="0"
        \\menuentry 'Debian GNU/Linux' --class debian $menuentry_id_option 'gnulinux-simple' {
        \\    insmod ext2
        \\    set root='hd0,gpt1'
        \\    search --no-floppy --fs-uuid --set=root bba8ec68-d9ff-4ef0-8c8f-02d7ae2e880b
        \\    linux /boot/vmlinuz-6.12.118+deb13-cloud-arm64 root=PARTUUID=ab357ec5 ro
        \\    initrd /boot/initrd.img-6.12.118+deb13-cloud-arm64
        \\}
        \\menuentry 'Other' { linux /nope }
    , 0o644);
    const root = try ext4Image(arena, &t);
    const esp = try fat_writer.build(arena, &.{
        .{ .name = "EFI/debian/grub.cfg", .data = "search.fs_uuid bba8ec68-d9ff-4ef0-8c8f-02d7ae2e880b root hd0,gpt1\nconfigfile $prefix/grub.cfg\n" },
    }, .{ .size = 4 << 20, .type = .fat16 });
    const bytes = try gptDisk(arena, esp, root);

    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    // As the page runs it: chunks arrive after each attempt that asked for them.
    const p, const rounds = try disk.withFetches(arena, bytes, 128 << 10, planOf, .{ arena, "", &why });
    try testing.expectEqualStrings("Debian GNU/Linux", p.title);
    try testing.expectEqualStrings("root=PARTUUID=ab357ec5 ro", p.cmdline);
    try testing.expectEqualStrings("/boot/grub/grub.cfg", p.config);
    try testing.expectEqual(1, p.volume.number);
    try testing.expectEqual(kernel.len, p.kernel.size());
    try testing.expectEqual(1, p.initrds.len);
    try testing.expect(rounds > 3 and rounds < 30);

    // The files' bytes.
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    const q = try loader.plan(arena, &d, "", &why);
    const k = try arena.alloc(u8, kernel.len);
    try q.kernel.read(k);
    try testing.expectEqualSlices(u8, kernel, k);
    const i = try arena.alloc(u8, initrd.len);
    try q.initrds[0].read(i);
    try testing.expectEqualSlices(u8, initrd, i);

    // Another entry: its kernel isn't there.
    why = .fixed(&why_buffer);
    try testing.expectError(error.FileNotFound, loader.plan(arena, &d, "Other", &why));
    try testing.expectEqualStrings("entry \"Other\" of /boot/grub/grub.cfg: no kernel /nope", why.buffered());
    why = .fixed(&why_buffer);
    try testing.expectError(error.NoEntry, loader.plan(arena, &d, "5", &why));
}

test "loader: BLS entries on a FAT ESP, extlinux.conf on an MBR disk, a bare filesystem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);

    // systemd-boot style: the kernels on the ESP, the root filesystem without any.
    const kernel = try pattern(arena, 200 << 10, 7);
    const esp = try fat_writer.build(arena, &.{
        .{ .name = "loader/loader.conf", .data = "default arch-old.conf\n" },
        .{ .name = "loader/entries/arch.conf", .data = "title Arch\nlinux /vmlinuz-linux\ninitrd /initramfs-linux.img\noptions root=LABEL=root rw\n" },
        .{ .name = "loader/entries/arch-old.conf", .data = "title Arch (old)\nlinux /vmlinuz-old\noptions root=LABEL=root ro\n" },
        .{ .name = "vmlinuz-linux", .data = kernel },
        .{ .name = "vmlinuz-old", .data = kernel[0..1000] },
        .{ .name = "initramfs-linux.img", .data = "cpio" },
    }, .{ .size = 4 << 20, .type = .fat16 });
    var t = try tree.Tree.init(arena);
    try add(&t, "etc/hostname", "x\n", 0o644);
    const root = try ext4Image(arena, &t);
    const bytes = try gptDisk(arena, esp, root);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var p = try loader.plan(arena, &d, "", &why);
    try testing.expectEqualStrings("Arch (old)", p.title);
    try testing.expectEqual(15, p.volume.number);
    p = try loader.plan(arena, &d, "Arch", &why);
    try testing.expectEqualStrings("root=LABEL=root rw", p.cmdline);
    try testing.expectEqualStrings("cpio", blk: {
        const b = try arena.alloc(u8, 4);
        try p.initrds[0].read(b);
        break :blk b;
    });

    // extlinux.conf on the second MBR partition, with relative paths.
    var t2 = try tree.Tree.init(arena);
    try add(&t2, "extlinux/extlinux.conf", "default l\nlabel l\n  kernel ../Image\n  append console=ttyAMA0 root=/dev/vda2\n", 0o644);
    try add(&t2, "Image", kernel, 0o644);
    const boot = try ext4Image(arena, &t2);
    const mbr_disk = try arena.alloc(u8, (2048 + boot.len / 512 + 2048) * 512);
    @memset(mbr_disk, 0);
    const e = mbr_disk[446 + 16 ..][0..16];
    e[4] = 0x83;
    std.mem.writeInt(u32, e[8..12], 2048, .little);
    std.mem.writeInt(u32, e[12..16], @intCast(boot.len / 512), .little);
    mbr_disk[510] = 0x55;
    mbr_disk[511] = 0xaa;
    @memcpy(mbr_disk[2048 * 512 ..][0..boot.len], boot);
    const mbr_slice: []const u8 = mbr_disk;
    var md = disk.memory(&mbr_slice);
    p = try loader.plan(arena, &md, "", &why);
    try testing.expectEqual(2, p.volume.number);
    try testing.expectEqualStrings("/extlinux/../Image", p.kernel.path);
    try testing.expectEqualStrings("console=ttyAMA0 root=/dev/vda2", p.cmdline);

    // A filesystem on the whole disk (no partition table), and one without a configuration.
    const bare_slice: []const u8 = boot;
    var bd = disk.memory(&bare_slice);
    p = try loader.plan(arena, &bd, "", &why);
    try testing.expectEqual(0, p.volume.number);
    const none_slice: []const u8 = root;
    var nd = disk.memory(&none_slice);
    why = .fixed(&why_buffer);
    try testing.expectError(error.NoBootConfig, loader.plan(arena, &nd, "", &why));
    try testing.expectEqualStrings("no extlinux.conf, loader entries or grub.cfg with an entry on the disk (ext4)", why.buffered());
}

// btrfs: filesystems mkfs.btrfs made (src/engine/boot/testdata/btrfs.sh, which says what is on
// them), zstd-compressed.

/// A fixture, decompressed.
fn btrfsFixture(arena: std.mem.Allocator, comptime name: []const u8) ![]u8 {
    var in: Io.Reader = .fixed(@embedFile("engine/boot/testdata/btrfs-" ++ name ++ ".img.zst"));
    // Straight into a buffer that holds it all (the fixtures are 101 MiB at most).
    const buffer = try arena.alloc(u8, 128 << 20);
    var d: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = 128 << 20 });
    var out: Io.Writer = .fixed(buffer);
    const n = try d.reader.streamRemaining(&out);
    return buffer[0..n];
}

/// What btrfs.sh's `gen` writes: pseudo-random bytes, or numbered lines.
fn fixtureBytes(arena: std.mem.Allocator, kind: enum { random, text }, size: usize, seed: u64) ![]u8 {
    const out = try arena.alloc(u8, size);
    switch (kind) {
        .random => {
            var x = seed;
            for (out) |*b| {
                x = x *% 6364136223846793005 +% 1442695040888963407;
                b.* = @intCast(x >> 56);
            }
        },
        .text => {
            var text: Io.Writer.Allocating = .init(arena);
            var i: usize = 0;
            while (text.written().len < size) : (i += 1) try text.writer.print("line {d} of {d}\n", .{ i, seed });
            @memcpy(out, text.written()[0..size]);
        },
    }
    return out;
}

fn expectBtrfsFile(fs: *btrfs.Fs, path: []const u8, want: []const u8) !void {
    const i = try fs.lookup(path) orelse {
        std.debug.print("not found: {s}\n", .{path});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(btrfs.Kind.file, i.kind());
    try testing.expectEqual(want.len, i.size);
    const got = try fs.gpa.alloc(u8, want.len + 100);
    // File data reads, metadata reads, and from odd offsets across extents.
    try fs.read(&i, 0, got, got.len, true);
    try testing.expectEqualSlices(u8, want, got[0..want.len]);
    try testing.expect(std.mem.allEqual(u8, got[want.len..], 0));
    try fs.read(&i, 0, got, want.len, false);
    try testing.expectEqualSlices(u8, want, got[0..want.len]);
    for ([_]usize{ 1, 4095, 131000, 262100 }) |at| if (at < want.len) {
        const n = @min(want.len - at, 300);
        try fs.read(&i, at, got[0..n], n, false);
        try testing.expectEqualSlices(u8, want[at..][0..n], got[0..n]);
    };
}

test "btrfs reader: Fedora's layout (subvolumes under the top level, zstd)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try btrfsFixture(arena, "zstd");
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var fs = (try btrfs.Fs.probe(arena, .whole(&d))).?;
    try testing.expectEqualStrings("fedora", fs.labelText());
    try testing.expectEqual(btrfs.fs_tree_objectid, fs.default.id);

    const kernel = try fixtureBytes(arena, .random, 40000, 1);
    try expectBtrfsFile(&fs, "/boot/vmlinuz-6.1.0", kernel); // stored as it is
    try expectBtrfsFile(&fs, "/boot/vmlinuz", kernel); // a symlink
    try expectBtrfsFile(&fs, "/boot/initramfs-6.1.0.img", try fixtureBytes(arena, .text, 300000, 2)); // zstd extents
    try expectBtrfsFile(&fs, "/boot/grub2/grub.cfg", try fixtureBytes(arena, .text, 1500, 3)); // inline, zstd
    try expectBtrfsFile(&fs, "/root/etc/os-release", try fixtureBytes(arena, .text, 300, 4));
    try expectBtrfsFile(&fs, "/home/user/notes", try fixtureBytes(arena, .text, 10, 5));
    const sparse = try arena.alloc(u8, 700000);
    @memset(sparse, 0);
    @memset(sparse[300000..][0..5000], 'x');
    try expectBtrfsFile(&fs, "/root/sparse", sparse);
    try testing.expectEqual(null, try fs.lookup("/boot/nope"));
    try testing.expectEqual(null, try fs.lookup("/boot/vmlinuz-6.1.0/x"));
    const entries = (try fs.lookup("/boot/loader/entries")).?;
    try testing.expectEqual(1, (try fs.list(&entries)).len);

    // rootflags=subvol=root: its files are found from its top too.
    try testing.expectEqual(null, try fs.lookup("/etc/fstab"));
    try fs.setSubvol("root", null);
    try expectBtrfsFile(&fs, "/etc/fstab", "UUID=d751d330-1a8f-4e36-a511-d727edf3dbca / btrfs subvol=root 0 0\n");
    const id = fs.extra.?.id;
    fs.extra = null;
    try fs.setSubvol(null, id);
    try testing.expect(try fs.lookup("/etc/fstab") != null);

    // On a GPT disk with an ESP, as the page loads it: BLS in the boot subvolume.
    const esp = try fat_writer.build(arena, &.{
        .{ .name = "EFI/fedora/grub.cfg", .data = "search --no-floppy --fs-uuid --set=dev d751d330-1a8f-4e36-a511-d727edf3dbca\nset prefix=($dev)/boot/grub2\nconfigfile $prefix/grub.cfg\n" },
    }, .{ .size = 4 << 20, .type = .fat16 });
    const gpt_bytes = try gptDisk(arena, esp, bytes);
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    // In the engine's memory: 4 MiB for everything the loader keeps.
    const heap = try arena.alloc(u8, 4 << 20);
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    const p, const rounds = try disk.withFetches(fba.allocator(), gpt_bytes, 128 << 10, planOf, .{ fba.allocator(), "", &why });
    try testing.expectEqualStrings("Fedora Linux (6.1.0) 45 (Cloud Edition)", p.title);
    try testing.expectEqualStrings("root=UUID=d751d330-1a8f-4e36-a511-d727edf3dbca rootflags=subvol=root console=ttyAMA0", p.cmdline);
    try testing.expectEqualStrings("/boot/loader/entries", p.config);
    try testing.expectEqualStrings("btrfs", p.volume.kind());
    try testing.expectEqualStrings("d751d330-1a8f-4e36-a511-d727edf3dbca", p.volume.uuid);
    try testing.expectEqual(1, p.volume.number);
    try testing.expectEqual(kernel.len, p.kernel.size());
    try testing.expect(rounds > 3 and rounds < 30);
    const gpt_slice: []const u8 = gpt_bytes;
    var gd = disk.memory(&gpt_slice);
    fba.reset();
    const q = try loader.plan(fba.allocator(), &gd, "", &why);
    const k = try arena.alloc(u8, kernel.len);
    try q.kernel.read(k);
    try testing.expectEqualSlices(u8, kernel, k);
    const initrd = try arena.alloc(u8, @intCast(q.initrds[0].size()));
    try q.initrds[0].read(initrd);
    try testing.expectEqualSlices(u8, try fixtureBytes(arena, .text, 300000, 2), initrd);
}

test "btrfs reader: a default subvolume, lzo, mixed block groups" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try btrfsFixture(arena, "lzo");
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var fs = (try btrfs.Fs.probe(arena, .whole(&d))).?;
    try testing.expect(fs.default.id >= 256);
    const kernel = try fixtureBytes(arena, .random, 40000, 6);
    try expectBtrfsFile(&fs, "/boot/Image", kernel);
    try expectBtrfsFile(&fs, "/vmlinuz", kernel); // an absolute symlink
    try expectBtrfsFile(&fs, "/boot/initrd.img", try fixtureBytes(arena, .text, 200000, 7)); // lzo extents
    try expectBtrfsFile(&fs, "/etc/small", try fixtureBytes(arena, .text, 1800, 9)); // inline, lzo
    try expectBtrfsFile(&fs, "/etc/many/entry-with-a-longer-name-599", "file 599\n");
    const many = (try fs.lookup("/etc/many")).?;
    try testing.expectEqual(600, (try fs.list(&many)).len);

    // The default subvolume's extlinux.conf, not the top level's.
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    const p, _ = try disk.withFetches(arena, bytes, 128 << 10, planOf, .{ arena, "", &why });
    try testing.expectEqualStrings("right", p.title);
    try testing.expectEqualStrings("root=LABEL=lzo rw", p.cmdline);
    try testing.expectEqualStrings("lzo", p.volume.label);
}

test "btrfs reader: 4 KiB nodes (a deeper tree), zlib" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try btrfsFixture(arena, "zlib");
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var fs = (try btrfs.Fs.probe(arena, .whole(&d))).?;
    try expectBtrfsFile(&fs, "/boot/vmlinuz", try fixtureBytes(arena, .text, 300000, 8)); // zlib extents
    try expectBtrfsFile(&fs, "/boot/small", try fixtureBytes(arena, .text, 1800, 10)); // inline, zlib
    try expectBtrfsFile(&fs, "/many/f0", "file 0\n");
    try expectBtrfsFile(&fs, "/many/f1999", "file 1999\n");
    const many = (try fs.lookup("/many")).?;
    try testing.expectEqual(2000, (try fs.list(&many)).len);
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    const p, _ = try disk.withFetches(arena, bytes, 128 << 10, planOf, .{ arena, "", &why });
    try testing.expectEqualStrings("zlib", p.title);
}

/// Loads `bytes` as the page would (the plan, then its files) and returns whether it worked;
/// any error is fine, a crash or a hang is not.
fn loadsCleanly(heap: []u8, bytes: []const u8) bool {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    _ = planOf(&d, fba.allocator(), "", &why) catch return false;
    return true;
}

test "btrfs reader: corrupt and truncated filesystems fail cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heap = try arena.alloc(u8, 4 << 20);
    var prng: std.Random.DefaultPrng = .init(117);
    const r = prng.random();
    inline for (.{ "zstd", "lzo", "zlib" }) |name| {
        const bytes = try btrfsFixture(arena, name);
        try testing.expect(loadsCleanly(heap, bytes));
        var d = disk.memory(&@as([]const u8, bytes));
        const fs = (try btrfs.Fs.probe(arena, .whole(&d))).?;
        // The tree blocks (and the superblock): where the filesystem's id is, block-aligned.
        var nodes: std.ArrayList(usize) = .empty;
        var at: usize = 0;
        while (at + fs.nodesize <= bytes.len) : (at += fs.sectorsize) {
            if (std.mem.eql(u8, bytes[at + 0x20 ..][0..16], &fs.fsid)) try nodes.append(arena, at);
        }
        try testing.expect(nodes.items.len > 5);
        // Everything else that isn't zero (file data, compressed extents), by sector.
        var data: std.ArrayList(usize) = .empty;
        at = 0;
        while (at + fs.sectorsize <= bytes.len) : (at += fs.sectorsize) {
            if (!std.mem.allEqual(u8, bytes[at..][0..fs.sectorsize], 0)) try data.append(arena, at);
        }
        const saved = try arena.alloc(u8, fs.nodesize);
        var loaded: u32 = 0;
        for (0..1500) |round| {
            // A tree block with some of its bytes or fields changed, and its checksum made
            // right again (else that is all the reader would see).
            const node = if (round % 4 == 3) data.items[r.uintLessThan(usize, data.items.len)] else nodes.items[r.uintLessThan(usize, nodes.items.len)];
            const size: usize = if (node == 0x10000) 4096 else fs.nodesize;
            const block = bytes[node..][0..size];
            @memcpy(saved[0..size], block);
            for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                const where = if (r.boolean()) r.uintLessThan(usize, @min(size, 0x200)) else r.uintLessThan(usize, size);
                switch (r.uintLessThan(u8, 4)) {
                    0 => block[where] ^= @as(u8, 1) << r.int(u3),
                    1 => block[where] = r.int(u8),
                    2 => if (where + 8 <= size) std.mem.writeInt(u64, block[where..][0..8], r.int(u64), .little),
                    else => if (where + 4 <= size) std.mem.writeInt(u32, block[where..][0..4], r.uintLessThan(u32, 0x30000), .little),
                }
            }
            if (round % 4 != 3) std.mem.writeInt(u32, block[0..4], std.hash.crc.Crc32Iscsi.hash(block[32..]), .little);
            if (loadsCleanly(heap, bytes)) loaded += 1;
            @memcpy(block, saved[0..size]);
        }
        // Many changes don't matter (unused bytes, other files).
        try testing.expect(loaded > 0);
        // Cut short anywhere.
        for (0..200) |_| _ = loadsCleanly(heap, bytes[0..r.uintLessThan(usize, bytes.len)]);
        try testing.expect(loadsCleanly(heap, bytes));
    }
}

test "loader: a btrfs it can't read says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try btrfsFixture(arena, "zlib");
    // Two devices.
    std.mem.writeInt(u64, bytes[0x10000 + 0x88 ..][0..8], 2, .little);
    std.mem.writeInt(u32, bytes[0x10000..][0..4], std.hash.crc.Crc32Iscsi.hash(bytes[0x10000 + 32 ..][0 .. 4096 - 32]), .little);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    try testing.expectError(error.NoFilesystem, loader.plan(arena, &d, "", &why));
    try testing.expectEqualStrings("no partition with an ext2/3/4, btrfs or FAT filesystem; can't read the disk (unsupported)", why.buffered());
}
