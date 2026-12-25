//! Tests of the direct loader's readers (src/engine/boot/) against disk images made by the
//! image tools (src/image/): our ext4 and FAT writers, mkfs.ext4 and mkfs.vfat when the host has
//! them, and the btrfs, XFS, LVM and ISO 9660 fixtures in src/engine/boot/testdata/. A module
//! of its own, so that it can see both directories.

const std = @import("std");
const Io = std.Io;
const disk = @import("engine/boot/disk.zig");
const ext4 = @import("engine/boot/ext4.zig");
const fat = @import("engine/boot/fat.zig");
const btrfs = @import("engine/boot/btrfs.zig");
const xfs = @import("engine/boot/xfs.zig");
const lvm = @import("engine/boot/lvm.zig");
const iso9660 = @import("engine/boot/iso9660.zig");
const uki = @import("engine/boot/uki.zig");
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
    try testing.expectEqualStrings("/boot/grub/grub.cfg", p.config.?);
    try testing.expectEqual(1, p.volume.name.number);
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
    try testing.expectEqual(15, p.volume.name.number);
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
    try testing.expectEqual(2, p.volume.name.number);
    try testing.expectEqualStrings("/extlinux/../Image", p.kernel.path);
    try testing.expectEqualStrings("console=ttyAMA0 root=/dev/vda2", p.cmdline);

    // A filesystem on the whole disk (no partition table), and one without a configuration.
    const bare_slice: []const u8 = boot;
    var bd = disk.memory(&bare_slice);
    p = try loader.plan(arena, &bd, "", &why);
    try testing.expectEqual(0, p.volume.name.number);
    const none_slice: []const u8 = root;
    var nd = disk.memory(&none_slice);
    why = .fixed(&why_buffer);
    try testing.expectError(error.NoBootConfig, loader.plan(arena, &nd, "", &why));
    try testing.expectEqualStrings("no extlinux.conf, loader entries, unified kernel image or grub.cfg with an entry, and no arm64 kernel (vmlinuz*, Image*) in /boot or /, on the disk (ext4)", why.buffered());
}

// btrfs: filesystems mkfs.btrfs made (src/engine/boot/testdata/btrfs.sh, which says what is on
// them), zstd-compressed.

fn btrfsFixture(arena: std.mem.Allocator, comptime name: []const u8) ![]u8 {
    return fixture(arena, "btrfs-" ++ name);
}

/// A fixture, decompressed.
fn fixture(arena: std.mem.Allocator, comptime name: []const u8) ![]u8 {
    var in: Io.Reader = .fixed(@embedFile("engine/boot/testdata/" ++ name ++ ".img.zst"));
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
    try testing.expectEqualStrings("/boot/loader/entries", p.config.?);
    try testing.expectEqualStrings("btrfs", p.volume.kind());
    try testing.expectEqualStrings("d751d330-1a8f-4e36-a511-d727edf3dbca", p.volume.uuid);
    try testing.expectEqual(1, p.volume.name.number);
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
    try testing.expectEqualStrings("no partition with an ext2/3/4, btrfs, XFS, FAT or ISO 9660 filesystem; can't read the disk (unsupported)", why.buffered());
}

test "btrfs reader: sizes of 0 in the superblock" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try btrfsFixture(arena, "ubuntu");
    var d = disk.memory(&@as([]const u8, bytes));
    const sb = bytes[0x10000..][0..4096];
    // The sector size and the node size.
    for ([_]usize{ 0x90, 0x94 }) |field| {
        const saved = sb[field..][0..4].*;
        sb[field..][0..4].* = @splat(0);
        std.mem.writeInt(u32, sb[0..4], std.hash.crc.Crc32Iscsi.hash(sb[32..]), .little);
        try testing.expectError(error.Corrupt, btrfs.Fs.probe(arena, .whole(&d)));
        sb[field..][0..4].* = saved;
    }
}

// XFS: filesystems mkfs.xfs made and the kernel filled (testdata/xfs.sh).

/// What the scripts' `numbered` makes: a line of 8 bytes, its number the KiB it is in.
fn numbered(arena: std.mem.Allocator, size: usize) ![]u8 {
    const out = try arena.alloc(u8, size);
    var line: [8]u8 = undefined;
    for (out, 0..) |*b, i| {
        if (i % 8 == 0) _ = try std.fmt.bufPrint(&line, "{d:0>7}\n", .{i / 1024});
        b.* = line[i % 8];
    }
    return out;
}

/// As `numbered`, with an arm64 kernel's header.
fn kernelBytes(arena: std.mem.Allocator, size: usize) ![]u8 {
    const out = try numbered(arena, size);
    @memset(out[0..64], 0);
    out[56..60].* = "ARM\x64".*;
    return out;
}

fn expectXfsFile(fs: *xfs.Fs, path: []const u8, want: []const u8) !void {
    const i = try fs.lookup(path) orelse {
        std.debug.print("not found: {s}\n", .{path});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(xfs.Kind.file, i.kind());
    try testing.expectEqual(want.len, i.size);
    const got = try testing.allocator.alloc(u8, want.len + 100);
    defer testing.allocator.free(got);
    try fs.read(&i, 0, got, got.len, true);
    try testing.expectEqualSlices(u8, want, got[0..want.len]);
    try testing.expect(std.mem.allEqual(u8, got[want.len..], 0));
    for ([_]usize{ 0, 1, 1023, 4095, 8191, 999999, 1003999 }) |at| if (at < want.len) {
        const n = @min(want.len - at, 9000);
        try fs.read(&i, at, got[0..n], n, false);
        try testing.expectEqualSlices(u8, want[at..][0..n], got[0..n]);
    };
}

/// `numbered`, with only every other block of `block` bytes written, `count` of them.
fn everyOther(arena: std.mem.Allocator, block: usize, count: usize) ![]u8 {
    const out = try numbered(arena, (2 * count - 1) * block);
    for (0..count - 1) |k| @memset(out[(2 * k + 1) * block ..][0..block], 0);
    return out;
}

fn expectEntries(fs: *xfs.Fs, path: []const u8, want: usize) !void {
    const dir = (try fs.lookup(path)).?;
    const entries = try fs.list(&dir, null);
    try testing.expectEqual(want, entries.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |e| try testing.expect((try seen.getOrPut(fs.gpa, e.name)).found_existing == false);
}

test "XFS reader: version 5, directories in every form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try fixture(arena, "xfs-v5");
    var d = disk.memory(&@as([]const u8, bytes));
    var fs = (try xfs.Fs.probe(arena, .whole(&d))).?;
    try testing.expect(fs.v5 and fs.ftype);
    try testing.expectEqualStrings("fedora-root", fs.labelText());
    try expectXfsFile(&fs, "/boot/vmlinuz-6.10.3-200.fc42", try kernelBytes(arena, 100000));
    try expectXfsFile(&fs, "/boot/vmlinuz", try kernelBytes(arena, 9000));
    try expectXfsFile(&fs, "/labelled", try numbered(arena, 3000));
    try expectXfsFile(&fs, "/fragmented", try everyOther(arena, 4096, 100));
    const sparse = try arena.alloc(u8, 3000000);
    @memset(sparse, 0);
    @memcpy(sparse[1000000..1005000], (try numbered(arena, 1005000))[1000000..]);
    try expectXfsFile(&fs, "/sparse", sparse);
    // (Links to one file, and in /short a symlink.)
    try expectEntries(&fs, "/short", 6);
    try expectEntries(&fs, "/block", 40);
    try expectEntries(&fs, "/leaf", 300);
    try expectEntries(&fs, "/node", 3000);
    try expectXfsFile(&fs, "/node/entry-with-a-longer-name-0", "node\n");
    try expectXfsFile(&fs, "/node/entry-with-a-longer-name-2999", "node\n");
    try expectXfsFile(&fs, "/leaf/../block//./entry-with-a-longer-name-39", "block\n");
    for ([_][]const u8{ "/node/entry-with-a-longer-name-3000", "/loop", "/loop/x", "/sparse/x", "/nothing/x" }) |path| {
        try testing.expectEqual(null, try fs.lookup(path));
    }
    const fstab = (try fs.lookup("/short/absolute")).?;
    try testing.expect(std.mem.endsWith(u8, try fs.readAll(&fstab, 1000), "/ xfs defaults 0 0\n"));
    try testing.expectEqual(fstab.ino, (try fs.lookup("/slow")).?.ino);
    try testing.expectError(error.Unsupported, fs.readAll(&fstab, 10));
}

test "XFS reader: small blocks, larger directory blocks, B+trees of two levels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try fixture(arena, "xfs-small");
    var d = disk.memory(&@as([]const u8, bytes));
    var fs = (try xfs.Fs.probe(arena, .whole(&d))).?;
    try testing.expectEqual(1024, fs.block_size);
    try testing.expectEqual(8192, fs.dir_block_size);
    try expectXfsFile(&fs, "/fragmented", try everyOther(arena, 1024, 2600));
    try expectEntries(&fs, "/many", 1101);
    try expectEntries(&fs, "/other", 700);
    try expectXfsFile(&fs, "/other/1099-" ++ "y" ** 200, try numbered(arena, 2000));
    try testing.expectEqual(null, try fs.lookup("/other/0400-" ++ "y" ** 200));
    // (A symlink of two blocks.)
    try expectXfsFile(&fs, "/slow", try numbered(arena, 2000));
}

test "XFS reader: version 4" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try fixture(arena, "xfs-v4");
    var d = disk.memory(&@as([]const u8, bytes));
    var fs = (try xfs.Fs.probe(arena, .whole(&d))).?;
    try testing.expect(!fs.v5 and !fs.ftype);
    try expectXfsFile(&fs, "/boot/Image.link", try numbered(arena, 50000));
    try expectEntries(&fs, "/many", 150);
    try expectXfsFile(&fs, "/many/entry-with-a-longer-name-149", &(.{0} ** 1000));
}

/// As `loadsCleanly`, reading some files too.
fn readsCleanly(heap: []u8, bytes: []const u8, paths: []const []const u8) bool {
    var fba: std.heap.FixedBufferAllocator = .init(heap);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    var fs = (xfs.Fs.probe(fba.allocator(), .whole(&d)) catch return false) orelse return false;
    var buffer: [8192]u8 = undefined;
    var good = true;
    for (paths) |path| {
        const i = (fs.lookup(path) catch null) orelse {
            good = false;
            continue;
        };
        if (i.kind() == .dir) {
            _ = fs.list(&i, null) catch {
                good = false;
            };
            continue;
        }
        var at: u64 = 0;
        while (at < @min(i.size, 6 << 20)) : (at += buffer.len) fs.read(&i, at, &buffer, buffer.len, at % 16384 == 0) catch {
            good = false;
            break;
        };
    }
    return good;
}

test "XFS reader: corrupt and truncated filesystems fail cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heap = try arena.alloc(u8, 4 << 20);
    var prng: std.Random.DefaultPrng = .init(263);
    const r = prng.random();
    const Block = struct { at: usize, size: usize, sum: ?usize };
    inline for (.{ "v5", "small", "v4" }) |name| {
        const paths: []const []const u8 = if (comptime std.mem.eql(u8, name, "v5"))
            &.{ "/boot/vmlinuz", "/node", "/leaf/entry-with-a-longer-name-299", "/block", "/short/absolute", "/slow", "/fragmented", "/sparse" }
        else if (comptime std.mem.eql(u8, name, "small"))
            &.{ "/slow", "/many", "/fragmented" }
        else
            &.{ "/boot/Image.link", "/many" };
        const bytes = try fixture(arena, "xfs-" ++ name);
        try testing.expect(readsCleanly(heap, bytes, paths));
        var d = disk.memory(&@as([]const u8, bytes));
        const fs = (try xfs.Fs.probe(arena, .whole(&d))).?;
        const loads = loadsCleanly(heap, bytes);
        try testing.expectEqual(comptime std.mem.eql(u8, name, "v5"), loads);
        // The metadata, by kind (there are far more of some), and where each has its checksum.
        var kinds: [5]std.ArrayList(Block) = @splat(.empty);
        try kinds[0].append(arena, .{ .at = 0, .size = 512, .sum = 224 });
        var at: usize = 0;
        while (at + fs.dir_block_size <= bytes.len) : (at += fs.inode_size) {
            const b = bytes[at..];
            if (std.mem.eql(u8, b[0..2], "IN") and b[4] >= 2 and b[4] <= 3 and std.mem.readInt(u16, b[2..4], .big) != 0) {
                try kinds[1].append(arena, .{ .at = at, .size = fs.inode_size, .sum = 100 });
            }
            const magics = [_]struct { []const u8, usize, usize, ?usize }{
                .{ "XDB3", 2, fs.dir_block_size, 4 }, .{ "XDD3", 2, fs.dir_block_size, 4 },    .{ "BMA3", 3, fs.block_size, 64 },
                .{ "XSLM", 4, fs.block_size, 12 },    .{ "XD2B", 2, fs.dir_block_size, null }, .{ "XD2D", 2, fs.dir_block_size, null },
                .{ "BMAP", 3, fs.block_size, null },
            };
            for (magics) |m| if (std.mem.eql(u8, b[0..4], m[0])) try kinds[m[1]].append(arena, .{ .at = at, .size = m[2], .sum = m[3] });
        }
        const saved = try arena.alloc(u8, fs.dir_block_size);
        var good: u32 = 0;
        for (0..1200) |_| {
            var kind = r.uintLessThan(usize, kinds.len);
            while (kinds[kind].items.len == 0) kind = r.uintLessThan(usize, kinds.len);
            const b = kinds[kind].items[r.uintLessThan(usize, kinds[kind].items.len)];
            const block = bytes[b.at..][0..b.size];
            @memcpy(saved[0..b.size], block);
            for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
                const where = if (r.boolean()) r.uintLessThan(usize, @min(b.size, 256)) else r.uintLessThan(usize, b.size);
                switch (r.uintLessThan(u8, 5)) {
                    0 => block[where] ^= @as(u8, 1) << r.int(u3),
                    1 => block[where] = r.int(u8),
                    2 => if (where + 8 <= b.size) std.mem.writeInt(u64, block[where..][0..8], r.int(u64), .big),
                    3 => if (where + 4 <= b.size) std.mem.writeInt(u32, block[where..][0..4], r.uintLessThan(u32, 0x30000), .big),
                    // Numbers a little off: neighbouring blocks, inodes and counts.
                    else => if (where + 2 <= b.size) {
                        const field = block[where & ~@as(usize, 1) ..][0..2];
                        std.mem.writeInt(u16, field, std.mem.readInt(u16, field, .big) +% r.uintLessThan(u16, 9) -% 4, .big);
                    },
                }
            }
            if (fs.v5) if (b.sum) |sum| std.mem.writeInt(u32, block[sum..][0..4], xfs.checksum(block, sum), .little);
            if (readsCleanly(heap, bytes, paths)) good += 1;
            _ = loadsCleanly(heap, bytes);
            @memcpy(block, saved[0..b.size]);
        }
        try testing.expect(good > 0 and good < 1200);
        for (0..200) |_| {
            const cut = bytes[0..r.uintLessThan(usize, bytes.len)];
            _ = readsCleanly(heap, cut, paths);
            _ = loadsCleanly(heap, cut);
        }
        try testing.expect(readsCleanly(heap, bytes, paths));
        // Without the checksum made right, nothing passes.
        if (fs.v5) {
            bytes[20] ^= 1;
            var broken = disk.memory(&@as([]const u8, bytes));
            try testing.expectError(error.Corrupt, xfs.Fs.probe(arena, .whole(&broken)));
        }
    }
}

// LVM: two physical volumes with one group (testdata/lvm.sh), on a disk's partitions.

const pv_size = 16 << 20;

test "LVM: a linear volume in segments on two physical volumes, the others say what they are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pvs = try fixture(arena, "lvm");
    const bytes = try gptDisk(arena, pvs[0..pv_size], pvs[pv_size..]);
    var d = disk.memory(&@as([]const u8, bytes));
    var skipped_buffer: [512]u8 = undefined;
    var skipped: Io.Writer = .fixed(&skipped_buffer);
    const vols = try loader.volumes(arena, &d, &skipped);
    try testing.expectEqualStrings("volume vg-0/mirrored (raid1 LVM volume), volume vg-0/pool (thin-pool LVM volume), " ++
        "volume vg-0/thin (thin LVM volume), volume vg-0/striped (striped LVM volume)", skipped.buffered());
    try testing.expectEqual(1, vols.len);
    try testing.expectEqualStrings("lvmroot", vols[0].label);
    try testing.expectEqual(3, vols[0].fs.ext4.part.runs.len);
    try expectFile(&vols[0].fs.ext4, "/data", try numbered(arena, 6000000));

    // One of the two alone: the volume is partly on the other.
    var alone = disk.memory(&@as([]const u8, pvs[0..pv_size]));
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    try testing.expectError(error.NoFilesystem, loader.plan(arena, &alone, "", &why));
    try testing.expect(std.mem.indexOf(u8, why.buffered(), "volume vg-0/root (LVM volume, partly on another disk)") != null);
}

/// Changes a physical volume's metadata text: `text`, of the same length, with its checksums.
fn setMetadata(pv: []u8, text: []const u8) void {
    const area = pv[4096..];
    const size: usize = @intCast(std.mem.readInt(u64, area[32..40], .little));
    const offset: usize = @intCast(std.mem.readInt(u64, area[40..48], .little));
    const first = @min(text.len, size - offset);
    @memcpy(area[offset..][0..first], text[0..first]);
    @memcpy(area[512..][0 .. text.len - first], text[first..]);
    std.mem.writeInt(u32, area[56..60], lvm.checksum(&.{text}), .little);
    std.mem.writeInt(u32, area[0..4], lvm.checksum(&.{area[4..512]}), .little);
}

test "LVM: corrupt metadata fails cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heap = try arena.alloc(u8, 4 << 20);
    const pvs = try fixture(arena, "lvm");
    const bytes = try gptDisk(arena, pvs[0..pv_size], pvs[pv_size..]);
    const both = [_][]u8{ bytes[2048 * 512 ..][0..pv_size], bytes[2048 * 512 + pv_size ..][0..pv_size] };
    const Check = struct {
        /// Whether the root volume's filesystem is found and its file read.
        fn root(h: []u8, b: []const u8) bool {
            var fba: std.heap.FixedBufferAllocator = .init(h);
            const gpa = fba.allocator();
            var d = disk.memory(&b);
            var skipped_buffer: [512]u8 = undefined;
            var skipped: Io.Writer = .fixed(&skipped_buffer);
            const vols = loader.volumes(gpa, &d, &skipped) catch return false;
            if (vols.len == 0) return false;
            const f = (vols[0].find("/etc/hostname") catch return false) orelse return false;
            var out: [8]u8 = undefined;
            vols[0].read(f, 0, &out, 8, true) catch return false;
            return std.mem.eql(u8, &out, "fixture\n");
        }
    };
    try testing.expect(Check.root(heap, bytes));
    const pv = (try lvm.probe(arena, blk: {
        const d = try arena.create(disk.Disk);
        const slice = try arena.create([]const u8);
        slice.* = both[0];
        d.* = disk.memory(slice);
        break :blk .whole(d);
    })).?;
    const text = pv.text.?;
    var prng: std.Random.DefaultPrng = .init(264);
    const r = prng.random();
    var good: u32 = 0;
    const copy = try arena.alloc(u8, text.len);
    for (0..2000) |round| {
        if (round % 4 == 3) {
            // The label's sector or the area's header.
            const label = r.boolean();
            const b = both[r.uintLessThan(usize, 2)][if (label) 512 else 4096..][0..512];
            const saved = b.*;
            const where = r.uintLessThan(usize, if (label) 160 else 72);
            if (r.boolean()) b[where] = r.int(u8) else std.mem.writeInt(u64, b[where..][0..8], r.int(u64) >> r.int(u6), .little);
            if (label) std.mem.writeInt(u32, b[16..20], lvm.checksum(&.{b[20..]}), .little) else std.mem.writeInt(u32, b[0..4], lvm.checksum(&.{b[4..]}), .little);
            if (Check.root(heap, bytes)) good += 1;
            b.* = saved;
            continue;
        }
        @memcpy(copy, text);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const where = r.uintLessThan(usize, copy.len);
            switch (r.uintLessThan(u8, 4)) {
                0 => copy[where] = r.int(u8),
                1 => copy[where] = "{}[]=,\"# 0129\n"[r.uintLessThan(usize, 14)],
                // A number changed or made huge.
                2 => {
                    const digit = std.mem.indexOfAnyPos(u8, copy, where, "0123456789") orelse continue;
                    const n = @min(r.intRangeAtMost(usize, 1, 20), copy.len - digit);
                    for (copy[digit..][0..n]) |*c| c.* = '0' + r.uintLessThan(u8, 10);
                },
                // A piece of it moved somewhere else.
                else => {
                    const n = @min(r.uintLessThan(usize, 200), copy.len - where);
                    std.mem.copyForwards(u8, copy[r.uintLessThan(usize, copy.len - n + 1)..][0..n], text[where..][0..n]);
                },
            }
        }
        for (both) |b| setMetadata(b, copy);
        if (Check.root(heap, bytes)) good += 1;
        for (both) |b| setMetadata(b, text);
    }
    try testing.expect(good > 0 and good < 2000);
    try testing.expect(Check.root(heap, bytes));

    // Of two copies the newer one counts.
    const older = try arena.dupe(u8, text);
    const seqno = std.mem.indexOf(u8, older, "seqno = ").? + 8;
    older[seqno] = '0';
    const type_at = std.mem.indexOf(u8, older, "vg-0 {").?;
    older[type_at + 1] = 'X';
    setMetadata(both[0], older);
    try testing.expect(Check.root(heap, bytes));
    var d = disk.memory(&@as([]const u8, bytes));
    var skipped: Io.Writer = .fixed(heap[0..512]);
    try testing.expectEqualStrings("vg-0", (try loader.volumes(arena, &d, &skipped))[0].name.lv.?.vg);
    // And a checksum that is wrong only takes its own copy away.
    setMetadata(both[0], text);
    both[0][4096 + 56] ^= 1;
    try testing.expect(!Check.root(heap, bytes));
}

// Disks without a boot configuration.

fn expectPlan(bytes: []const u8, selector: []const u8, cmdline: []const u8, what: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    // As the page reads the disk: chunks that arrive a round after they were asked for.
    const p, const rounds = disk.withFetches(arena, bytes, 128 << 10, planOf, .{ arena, selector, &why }) catch |err| {
        std.debug.print("{t}: {s}\n", .{ err, why.buffered() });
        return err;
    };
    try testing.expect(rounds <= 12);
    try testing.expectEqualStrings(cmdline, p.cmdline);
    try testing.expectEqualStrings(what, try std.fmt.allocPrint(arena, "{f}", .{p}));
}

fn expectNoPlan(bytes: []const u8, selector: []const u8, want: loader.Error, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var d = disk.memory(&bytes);
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    try testing.expectError(want, planOf(&d, arena_state.allocator(), selector, &why));
    try testing.expectEqualStrings(text, why.buffered());
}

/// An ext4 filesystem with these files (a kernel's or an initrd's contents by their names).
fn rootImage(arena: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var t: tree.Tree = try .init(arena);
    for (paths) |path| {
        const name = std.fs.path.basename(path);
        const kernel = std.mem.startsWith(u8, name, "vmlinuz") or std.mem.startsWith(u8, name, "Image");
        try add(&t, path, if (kernel) try kernelBytes(arena, 5000) else if (std.mem.eql(u8, name, "fstab")) "UUID=x / ext4 defaults 0 1\n" else "x", 0o644);
    }
    return ext4Image(arena, &t);
}

fn uuidOf(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var d = disk.memory(&bytes);
    var skipped: Io.Writer = .fixed(&.{});
    return (try loader.volumes(arena, &d, &skipped))[0].uuid;
}

test "loader: without a configuration, the newest kernel with its own initrd" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { files: []const []const u8, kernel: []const u8, initrd: []const u8, count: []const u8 };
    const cases = [_]Case{
        // Debian
        .{ .files = &.{ "boot/vmlinuz-6.1.0-9-arm64", "boot/initrd.img-6.1.0-9-arm64", "boot/vmlinuz-6.1.0-32-arm64", "boot/initrd.img-6.1.0-32-arm64" }, .kernel = "/boot/vmlinuz-6.1.0-32-arm64", .initrd = "/boot/initrd.img-6.1.0-32-arm64", .count = "newest of 2 kernels" },
        // Fedora
        .{ .files = &.{ "boot/vmlinuz-6.9.12-200.fc40.aarch64", "boot/initramfs-6.9.12-200.fc40.aarch64.img", "boot/vmlinuz-6.10.3-200.fc40.aarch64", "boot/initramfs-6.10.3-200.fc40.aarch64.img", "boot/vmlinuz-0-rescue-ab", "boot/initramfs-0-rescue-ab.img" }, .kernel = "/boot/vmlinuz-6.10.3-200.fc40.aarch64", .initrd = "/boot/initramfs-6.10.3-200.fc40.aarch64.img", .count = "newest of 3 kernels" },
        // Arch Linux ARM
        .{ .files = &.{ "boot/Image", "boot/Image.gz", "boot/initramfs-linux.img", "boot/initramfs-linux-fallback.img" }, .kernel = "/boot/Image", .initrd = "/boot/initramfs-linux.img", .count = "newest of 2 kernels" },
        // Alpine
        .{ .files = &.{ "boot/vmlinuz-virt", "boot/initramfs-virt" }, .kernel = "/boot/vmlinuz-virt", .initrd = "/boot/initramfs-virt", .count = "only kernel" },
        // openSUSE
        .{ .files = &.{ "boot/Image-6.4.0-150600.23-default", "boot/initrd-6.4.0-150600.23-default" }, .kernel = "/boot/Image-6.4.0-150600.23-default", .initrd = "/boot/initrd-6.4.0-150600.23-default", .count = "only kernel" },
        // In the root directory; and a newer kernel whose initrd is missing.
        .{ .files = &.{ "vmlinuz", "initrd.img" }, .kernel = "/vmlinuz", .initrd = "/initrd.img", .count = "only kernel" },
        .{ .files = &.{ "boot/vmlinuz-6.2", "boot/vmlinuz-6.1", "boot/initrd.img-6.1" }, .kernel = "/boot/vmlinuz-6.1", .initrd = "/boot/initrd.img-6.1", .count = "newest of 2 kernels" },
    };
    for (cases) |c| {
        const bytes = try rootImage(arena, try std.mem.concat(arena, []const u8, &.{ c.files, &.{"etc/fstab"} }));
        const cmdline = try std.fmt.allocPrint(arena, "root=UUID={s} rootfstype=ext4 ro", .{try uuidOf(arena, bytes)});
        try expectPlan(bytes, "", cmdline, try std.fmt.allocPrint(arena, "{s} on the disk (ext4), initrd {s}, root on the disk (ext4); no boot configuration on the disk, so took the {s}", .{ c.kernel, c.initrd, c.count }));
    }
}

test "loader: without a configuration, the entry chosen, no initrd, no root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty = try rootImage(arena, &.{"x"});
    const two = try rootImage(arena, &.{ "boot/Image-6.1", "boot/Image-6.2", "etc/os-release" });
    // Without an initrd the root is a device name; without an fstab it is mounted read-write.
    try expectPlan(try gptDisk(arena, empty, two), "", "root=/dev/vda1 rootfstype=ext4 rw", "/boot/Image-6.2 on partition 1 (ext4), no initrd, root on partition 1 (ext4); no boot configuration on the disk, so took the newest of 2 kernels");
    for ([_][]const u8{ "1", "/boot/Image-6.1", "6.1" }) |selector| {
        try expectPlan(two, selector, "root=/dev/vda rootfstype=ext4 rw", "/boot/Image-6.1 on the disk (ext4), no initrd, root on the disk (ext4); no boot configuration on the disk, so took one of 2 kernels");
    }
    try expectNoPlan(two, "7", error.NoEntry, "no kernel \"7\", and there is no boot configuration; there are: 0 \"/boot/Image-6.2\" 1 \"/boot/Image-6.1\"");
    // A disk with a kernel and an initrd only (they boot alone), and with a kernel only.
    try expectPlan(try rootImage(arena, &.{ "vmlinuz", "initrd" }), "", "", "/vmlinuz on the disk (ext4), initrd /initrd, no root filesystem found; no boot configuration on the disk, so took the only kernel");
    try expectNoPlan(try rootImage(arena, &.{"vmlinuz"}), "", error.NoBootConfig, "no root filesystem for /vmlinuz on the disk: none has an /etc/fstab or /etc/os-release");
    // Another machine's kernel, next to an encrypted partition.
    var t: tree.Tree = try .init(arena);
    try add(&t, "boot/vmlinuz-6.1.0-amd64", "MZ" ++ "x" ** 100, 0o644);
    const luks = try arena.alloc(u8, 1 << 20);
    @memset(luks, 0);
    luks[0..6].* = "LUKS\xba\xbe".*;
    try expectNoPlan(try gptDisk(arena, try ext4Image(arena, &t), luks), "", error.NoBootConfig, "no extlinux.conf, loader entries, unified kernel image or grub.cfg with an entry, and no arm64 kernel (vmlinuz*, Image*) in /boot or /, on partition 15 (ext4); " ++
        "/boot/vmlinuz-6.1.0-amd64 isn't one; can't read partition 1 (encrypted)");
}

test "loader: without a configuration, /boot of its own, XFS, LVM and btrfs roots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The kernel's modules say which filesystem is its root: here not the kernel's own, which
    // looks like one too.
    const boot = try rootImage(arena, &.{ "vmlinuz-6.12", "initramfs-6.12.img", "etc/os-release" });
    const root = try rootImage(arena, &.{ "etc/fstab", "usr/lib/modules/6.12/modules.dep" });
    try expectPlan(try gptDisk(arena, boot, root), "", try std.fmt.allocPrint(arena, "root=UUID={s} rootfstype=ext4 ro", .{try uuidOf(arena, root)}), "/vmlinuz-6.12 on partition 15 (ext4), initrd /initramfs-6.12.img, root on partition 1 (ext4); no boot configuration on the disk, so took the only kernel");
    // XFS
    const v5 = try fixture(arena, "xfs-v5");
    try expectPlan(v5, "", "root=UUID=5f1d7a52-0123-4567-89ab-0123456789ab rootfstype=xfs ro", "/boot/vmlinuz-6.10.3-200.fc42 on the disk (xfs), initrd /boot/initramfs-6.10.3-200.fc42.img, root on the disk (xfs); no boot configuration on the disk, so took the newest of 4 kernels");
    // btrfs: found in the subvolume @, which its /etc/fstab names.
    try expectPlan(try fixture(arena, "btrfs-ubuntu"), "", "root=UUID=22222222-3333-4444-5555-666666666666 rootfstype=btrfs rootflags=subvol=@ ro", "/boot/vmlinuz-6.14.0-27-generic on the disk (btrfs), initrd /boot/initrd.img-6.14.0-27-generic, root on the disk (btrfs); no boot configuration on the disk, so took the only kernel");
    // An LVM root of two physical volumes, with the kernel on a partition of its own.
    const pvs = try fixture(arena, "lvm");
    const lvm_cmdline = "root=/dev/mapper/vg--0-root rd.lvm.lv=vg-0/root rootfstype=ext4 ro";
    const with_initrd = try rootImage(arena, &.{ "vmlinuz-6.12", "initrd.img-6.12" });
    try expectNoPlan(try gptDisk(arena, with_initrd, pvs[0..pv_size]), "", error.NoBootConfig, "no root filesystem for /vmlinuz-6.12 on partition 15: none has an /etc/fstab or /etc/os-release; can't read volume vg-0/mirrored (raid1 LVM volume), " ++
        "volume vg-0/pool (thin-pool LVM volume), volume vg-0/thin (thin LVM volume), volume vg-0/root (LVM volume, partly on another disk), volume vg-0/striped (striped LVM volume)");
    try expectPlan(try disks(arena, &.{ with_initrd, pvs[0..pv_size], pvs[pv_size..] }), "", lvm_cmdline, "/vmlinuz-6.12 on partition 1 (ext4), initrd /initrd.img-6.12, root on volume vg-0/root (ext4); no boot configuration on the disk, so took the only kernel");
    try expectNoPlan(try disks(arena, &.{ try rootImage(arena, &.{"vmlinuz-6.12"}), pvs[0..pv_size], pvs[pv_size..] }), "", error.NoBootConfig, "/vmlinuz-6.12 on partition 1 has no initrd, which a root filesystem on an LVM volume (volume vg-0/root) needs");
}

// Disks made for UEFI: what is on the EFI system partition.

/// Makes partition `number` of a `gptDisk` an EFI system partition, or the extended boot loader
/// partition.
fn setType(bytes: []u8, number: usize, kind: enum { esp, xbootldr }) void {
    bytes[1024 + 128 * (number - 1) ..][0..16].* = switch (kind) {
        .esp => .{ 0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b },
        .xbootldr => .{ 0xff, 0xc2, 0x13, 0xbc, 0xe6, 0x59, 0x62, 0x42, 0xa3, 0x52, 0xb2, 0x75, 0xfd, 0x6f, 0x71, 0x72 },
    };
}

/// A disk with these filesystems as partitions 1, 2...
fn disks(arena: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var size: usize = 2048 * 512;
    for (parts) |p| size += p.len;
    const bytes = try arena.alloc(u8, size + 64 * 512);
    @memset(bytes, 0);
    var entries: std.ArrayList(struct { u64, u64, u32 }) = .empty;
    var at: usize = 2048 * 512;
    for (parts, 0..) |p, i| {
        try entries.append(arena, .{ at / 512, (at + p.len) / 512 - 1, @intCast(i) });
        @memcpy(bytes[at..][0..p.len], p);
        at += p.len;
    }
    gpt.testTable(bytes, entries.items);
    return bytes;
}

fn espImage(arena: std.mem.Allocator, files: []const fat_writer.File) ![]u8 {
    return fat_writer.build(arena, files, .{ .size = 4 << 20, .type = .fat16 });
}

test "loader: grub.cfg on the EFI system partition leads to the right filesystem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var roots: [2][]u8 = undefined;
    for (&roots, 1..) |*root, n| {
        var t: tree.Tree = try .init(arena);
        try add(&t, "boot/vmlinuz", try kernelBytes(arena, 5000), 0o644);
        try add(&t, "boot/grub/grub.cfg", try std.fmt.allocPrint(arena, "menuentry 'System {d}' {{ linux /boot/vmlinuz root=/dev/vda{d} ro }}\n", .{ n, n }), 0o644);
        root.* = try ext4Image(arena, &t);
        // (The writer's UUID is the same for both. The superblock has no checksum.)
        root.*[1024 + 0x68] = @intCast(n);
    }
    const uuid = try uuidOf(arena, roots[1]);
    const stub = try std.fmt.allocPrint(arena, "search.fs_uuid {s} root hd0,gpt2 \nset prefix=($root)'/boot/grub'\nconfigfile $prefix/grub.cfg\n", .{uuid});
    const boot = "\"System 2\" from /boot/grub/grub.cfg on partition 2 (ext4)";
    var bytes = try disks(arena, &.{ roots[0], roots[1], try espImage(arena, &.{ .{ .name = "EFI/debian/grub.cfg", .data = stub }, .{ .name = "EFI/BOOT/grub.cfg", .data = "configfile (hd0,gpt1)/boot/grub/grub.cfg" } }) });
    try expectPlan(bytes, "", "root=/dev/vda2 ro", boot);
    // Only the directory for removable disks; its own menu; and leading nowhere: the first one.
    bytes = try disks(arena, &.{ roots[0], roots[1], try espImage(arena, &.{.{ .name = "EFI/BOOT/GRUB.CFG", .data = stub }}) });
    try expectPlan(bytes, "", "root=/dev/vda2 ro", boot);
    bytes = try disks(arena, &.{ roots[0], roots[1], try espImage(arena, &.{.{ .name = "EFI/BOOT/grub.cfg", .data = "set root=hd0,gpt2\nmenuentry Live { linux /boot/vmlinuz quiet }" }}) });
    try expectPlan(bytes, "", "quiet", "\"Live\" from /EFI/BOOT/grub.cfg on partition 3 (fat16)");
    bytes = try disks(arena, &.{ roots[0], roots[1], try espImage(arena, &.{.{ .name = "EFI/debian/grub.cfg", .data = "search.fs_uuid 1234 root\nset prefix=($root)/grub\nconfigfile $prefix/grub.cfg\n" }}) });
    try expectPlan(bytes, "", "root=/dev/vda1 ro", "\"System 1\" from /boot/grub/grub.cfg on partition 1 (ext4)");
}

test "loader: systemd-boot's menu on the EFI system partition and the one next to it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kernel = try kernelBytes(arena, 5000);
    const image = try uki.testImage(arena, &.{ .{ ".text", "stub" }, .{ ".cmdline", "root=LABEL=x ro\n" }, .{ ".uname", "6.12.1" }, .{ ".linux", kernel }, .{ ".initrd", "cpio" ** 200 } });
    const esp = try espImage(arena, &.{
        .{ .name = "loader/loader.conf", .data = "timeout 3\ndefault fedora-*\n" },
        .{ .name = "loader/entries/arch.conf", .data = "title Arch\nlinux /vmlinuz-linux\noptions root=LABEL=arch\n" },
        .{ .name = "vmlinuz-linux", .data = kernel },
        .{ .name = "EFI/Linux/none.efi", .data = image },
    });
    const boot = try espImage(arena, &.{
        .{ .name = "loader/entries/fedora-6.11.conf", .data = "title Fedora\nversion 6.11\nlinux /vmlinuz-6.11\ninitrd /initrd-6.11\noptions root=LABEL=fedora ro\n" },
        .{ .name = "vmlinuz-6.11", .data = kernel },
        .{ .name = "initrd-6.11", .data = "cpio" },
        .{ .name = "EFI/Linux/os-6.12.1.efi", .data = image },
        .{ .name = "EFI/Linux/readme.txt", .data = "x" },
    });
    const root = try rootImage(arena, &.{ "etc/fstab", "usr/lib/modules/6.12.1/modules.dep" });
    const bytes = try disks(arena, &.{ boot, root, esp });
    setType(bytes, 1, .xbootldr);
    setType(bytes, 3, .esp);
    try expectPlan(bytes, "", "root=LABEL=fedora ro", "\"Fedora\" from /loader/entries on partition 1 (fat16)");
    try expectPlan(bytes, "Arch", "root=LABEL=arch", "\"Arch\" from /loader/entries on partition 3 (fat16)");
    try expectPlan(bytes, "os-6.12.1", "root=LABEL=x ro", "\"os-6.12.1\" from /EFI/Linux/os-6.12.1.efi on partition 1 (fat16)");
    try expectNoPlan(bytes, "9", error.NoEntry, "no entry \"9\" in /loader/entries on partition 3; there are: 0 \"os-6.12.1\" 1 \"none (6.12.1)\" 2 \"Fedora\" 3 \"Arch\"");
    // Without the types each partition has its own menu.
    try expectPlan(try disks(arena, &.{ boot, root, esp }), "", "root=LABEL=x ro", "\"os-6.12.1\" from /EFI/Linux/os-6.12.1.efi on partition 1 (fat16)");
}

test "loader: unified kernel images" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kernel = try kernelBytes(arena, 300000);
    const initrd = try numbered(arena, 200000);
    const image = try uki.testImage(arena, &.{ .{ ".text", "stub" }, .{ ".cmdline", "root=LABEL=x ro\n" }, .{ ".uname", "6.12.1" }, .{ ".linux", kernel }, .{ ".initrd", initrd } });
    const root = try rootImage(arena, &.{ "etc/fstab", "usr/lib/modules/6.12.1/modules.dep" });
    const uuid = try uuidOf(arena, root);

    // The bytes of the sections.
    var bytes = try gptDisk(arena, try espImage(arena, &.{.{ .name = "EFI/Linux/arch-linux.efi", .data = image }}), root);
    try expectPlan(bytes, "", "root=LABEL=x ro", "\"arch-linux (6.12.1)\" from /EFI/Linux/arch-linux.efi on partition 15 (fat16)");
    var d = disk.memory(&@as([]const u8, bytes));
    var why_buffer: [1024]u8 = undefined;
    var why: Io.Writer = .fixed(&why_buffer);
    const p = try loader.plan(arena, &d, "", &why);
    const k = try arena.alloc(u8, @intCast(p.kernel.size()));
    try p.kernel.read(k);
    try testing.expectEqualSlices(u8, kernel, k);
    try testing.expectEqual(1, p.initrds.len);
    const i = try arena.alloc(u8, @intCast(p.initrds[0].size()));
    try p.initrds[0].read(i);
    try testing.expectEqualSlices(u8, initrd, i);

    // Without a command line, or one without root=: the root filesystem is found by the modules.
    const with_root = try std.fmt.allocPrint(arena, "root=UUID={s} rootfstype=ext4 ro", .{uuid});
    const bare = try uki.testImage(arena, &.{ .{ ".linux", kernel }, .{ ".initrd", initrd }, .{ ".uname", "6.12.1" } });
    const quiet = try uki.testImage(arena, &.{ .{ ".cmdline", "quiet" }, .{ ".linux", kernel }, .{ ".initrd", initrd }, .{ ".uname", "6.12.1" } });
    bytes = try gptDisk(arena, try espImage(arena, &.{ .{ .name = "EFI/Linux/a.efi", .data = bare }, .{ .name = "EFI/Linux/b.efi", .data = quiet } }), root);
    try expectPlan(bytes, "a", with_root, "\"a (6.12.1)\" from /EFI/Linux/a.efi on partition 15 (fat16), root on partition 1 (ext4): its command line names none");
    try expectPlan(bytes, "b", try std.mem.concat(arena, u8, &.{ "quiet ", with_root }), "\"b (6.12.1)\" from /EFI/Linux/b.efi on partition 15 (fat16), root on partition 1 (ext4): its command line names none");

    // As the only program of the disk; and named by an entry, which has its own command line.
    bytes = try gptDisk(arena, try espImage(arena, &.{.{ .name = "EFI/BOOT/BOOTAA64.EFI", .data = image }}), root);
    try expectPlan(bytes, "", "root=LABEL=x ro", "\"BOOTAA64 (6.12.1)\" from /EFI/BOOT/BOOTAA64.EFI on partition 15 (fat16)");
    bytes = try gptDisk(arena, try espImage(arena, &.{ .{ .name = "a.efi", .data = image }, .{ .name = "loader/entries/a.conf", .data = "title A\nlinux /a.efi\noptions root=/dev/vda1\n" } }), root);
    try expectPlan(bytes, "", "root=/dev/vda1", "\"A\" from /a.efi on partition 15 (fat16)");

    // For another machine, and broken: named in the error.
    const other = try arena.dupe(u8, image);
    std.mem.writeInt(u16, other[0x44..0x46], 0x8664, .little);
    bytes = try gptDisk(arena, try espImage(arena, &.{.{ .name = "EFI/Linux/x64.efi", .data = other }}), root);
    const none = "no extlinux.conf, loader entries, unified kernel image or grub.cfg with an entry, and no arm64 kernel (vmlinuz*, Image*) in /boot or /, on partition 1 (ext4), partition 15 (fat16); ";
    try expectNoPlan(bytes, "", error.NoBootConfig, none ++ "/EFI/Linux/x64.efi isn't one");
    bytes = try gptDisk(arena, try espImage(arena, &.{.{ .name = "EFI/Linux/cut.efi", .data = image[0..10000] }}), root);
    try expectNoPlan(bytes, "", error.NoBootConfig, none ++ "/EFI/Linux/cut.efi isn't one");
    bytes = try gptDisk(arena, try espImage(arena, &.{ .{ .name = "x64.efi", .data = other }, .{ .name = "loader/entries/a.conf", .data = "title A\nlinux /x64.efi\n" } }), root);
    try expectNoPlan(bytes, "", error.Unsupported, "entry \"A\" of /loader/entries: /x64.efi isn't for arm64");
}

test "loader: a kernel in a stub with device trees, as Ubuntu's" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kernel = try kernelBytes(arena, 300000);
    const trees: [30]uki.TestSection = @splat(.{ ".dtbauto", "tree" ** 9 });
    const file = try uki.testImage(arena, &(trees ++ [_]uki.TestSection{ .{ ".uname", "7.0.0-30-generic" }, .{ ".linux", kernel } }));
    const conf = "menuentry 'Try' {\n linux /casper/vmlinuz --- console=tty0\n initrd /casper/initrd\n}\n";
    const live = try espImage(arena, &.{ .{ .name = "boot/grub/grub.cfg", .data = conf }, .{ .name = "casper/vmlinuz", .data = file }, .{ .name = "casper/initrd", .data = "cpio" } });
    // Without a configuration too.
    const bare = try espImage(arena, &.{ .{ .name = "vmlinuz-7.0.0-30-generic", .data = file }, .{ .name = "initrd.img-7.0.0-30-generic", .data = "cpio" }, .{ .name = "etc/fstab", .data = "" } });
    for ([_][]const u8{ live, bare }) |bytes| {
        var d = disk.memory(&@as([]const u8, bytes));
        var why_buffer: [1024]u8 = undefined;
        var why: Io.Writer = .fixed(&why_buffer);
        const p = try loader.plan(arena, &d, "", &why);
        const got = try arena.alloc(u8, @intCast(p.kernel.size()));
        try p.kernel.read(got);
        try testing.expectEqualSlices(u8, kernel, got);
        try testing.expectEqual(1, p.initrds.len);
        try testing.expectEqualStrings(if (bytes.ptr == live.ptr) "--- console=tty0" else "", p.cmdline);
    }
}

test "loader: a disk for x86 PCs is told from one with nothing to boot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "this disk is for x86 PCs ({s}), and this machine is an arm64 one: it needs a disk for arm64 (aarch64)";
    const pc: fat_writer.File = .{ .name = "EFI/BOOT/BOOTX64.EFI", .data = "MZ" };
    const x64 = try kernelBytes(arena, 5000);
    @memset(x64[0..64], 0);
    @memcpy(x64[0x202..][0..4], "HdrS");
    var t: tree.Tree = try .init(arena);
    try add(&t, "boot/vmlinuz-6.1.0-9-amd64", x64, 0o644);
    // Without a configuration, and with one.
    const kernel_only = try ext4Image(arena, &t);
    try expectNoPlan(kernel_only, "", error.Unsupported, std.fmt.comptimePrint(text, .{"/boot/vmlinuz-6.1.0-9-amd64 on the disk"}));
    try add(&t, "boot/grub/grub.cfg", "menuentry 'Debian' { linux /boot/vmlinuz-6.1.0-9-amd64 root=/dev/vda1 ro }\n", 0o644);
    const debian = try ext4Image(arena, &t);
    try expectNoPlan(debian, "", error.Unsupported, std.fmt.comptimePrint(text, .{"/boot/vmlinuz-6.1.0-9-amd64 on the disk"}));
    // Only the EFI boot loader tells (what it boots can't be read, or isn't found).
    const empty = try rootImage(arena, &.{"x"});
    try expectNoPlan(try gptDisk(arena, try espImage(arena, &.{pc}), empty), "", error.Unsupported, std.fmt.comptimePrint(text, .{"/EFI/BOOT/BOOTX64.EFI on partition 15"}));
    // One for both, and one for neither, say what they did.
    const none = "no extlinux.conf, loader entries, unified kernel image or grub.cfg with an entry, and no arm64 kernel (vmlinuz*, Image*) in /boot or /, on partition 1 (ext4), partition 15 (fat16)";
    try expectNoPlan(try gptDisk(arena, try espImage(arena, &.{ pc, .{ .name = "EFI/BOOT/BOOTAA64.EFI", .data = "MZ" } }), empty), "", error.NoBootConfig, none);
    try expectNoPlan(try gptDisk(arena, try espImage(arena, &.{}), empty), "", error.NoBootConfig, none);
    // An arm64 disk that has a PC's boot loader too boots.
    const two = try rootImage(arena, &.{ "boot/Image-6.2", "etc/os-release" });
    try expectPlan(try gptDisk(arena, try espImage(arena, &.{pc}), two), "", "root=/dev/vda1 rootfstype=ext4 rw", "/boot/Image-6.2 on partition 1 (ext4), no initrd, root on partition 1 (ext4); no boot configuration on the disk, so took the only kernel");
}

test "loader: a corrupt unified kernel image fails cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heap = try arena.alloc(u8, 4 << 20);
    const image = try uki.testImage(arena, &.{ .{ ".cmdline", "root=LABEL=x ro\n" }, .{ ".uname", "6.12.1" }, .{ ".linux", try kernelBytes(arena, 300000) }, .{ ".initrd", try numbered(arena, 200000) } });
    const bytes = try gptDisk(arena, try espImage(arena, &.{.{ .name = "EFI/Linux/a.efi", .data = image }}), try rootImage(arena, &.{"etc/fstab"}));
    try testing.expect(loadsCleanly(heap, bytes));
    // Its headers: 64 bytes, then 24, 240 and 40 for each section.
    const at = std.mem.indexOf(u8, bytes, image[0..64]).?;
    const head = bytes[at..][0 .. 0x40 + 24 + 240 + 160];
    const saved = try arena.dupe(u8, head);
    var prng: std.Random.DefaultPrng = .init(264);
    const r = prng.random();
    var good: u32 = 0;
    for (0..3000) |_| {
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const where = if (r.boolean()) r.uintLessThan(usize, 0x58) else r.uintLessThan(usize, head.len - 3);
            if (r.boolean()) head[where] = r.int(u8) else std.mem.writeInt(u32, head[where..][0..4], r.int(u32) >> r.int(u5), .little);
        }
        if (loadsCleanly(heap, bytes)) good += 1;
        @memcpy(head, saved);
    }
    try testing.expect(good > 0 and good < 3000);
}

// CD and DVD images: small ones with the layouts of distributions' media (testdata/iso.sh).

fn isoFixture(arena: std.mem.Allocator, comptime name: []const u8) ![]u8 {
    return fixture(arena, "iso-" ++ name);
}

fn expectIsoFile(fs: *iso9660.Fs, path: []const u8, want: []const u8) !void {
    const n = try fs.lookup(path) orelse {
        std.debug.print("not found: {s}\n", .{path});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(iso9660.Kind.file, n.kind);
    try testing.expectEqual(want.len, n.size);
    // A little past the end: zeros.
    const got = try fs.gpa.alloc(u8, want.len + 10);
    try fs.read(n, 0, got, got.len, true);
    try testing.expectEqualSlices(u8, want, got[0..want.len]);
    try testing.expect(std.mem.allEqual(u8, got[want.len..], 0));
    if (want.len > 5000) {
        try fs.read(n, 4999, got[0..100], 100, false);
        try testing.expectEqualSlices(u8, want[4999..][0..100], got[0..100]);
    }
}

const long_name = "a-directory-with-quite-a-long-name-for-a-file-on-a-cd";

test "ISO 9660 reader: Rock Ridge" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var d = disk.memory(&@as([]const u8, try isoFixture(arena, "debian")));
    var fs = (try iso9660.Fs.probe(arena, .whole(&d))).?;
    try testing.expectEqualStrings("Debian 13.0.0 arm64 n", fs.labelText());
    var uuid: [22]u8 = undefined;
    try testing.expectEqualStrings("2025-06-15-15-06-40-00", fs.uuidText(&uuid));
    const kernel = try kernelBytes(arena, 9000);
    const initrd = try numbered(arena, 18000);
    try expectIsoFile(&fs, "/install.a64/vmlinuz", kernel);
    try expectIsoFile(&fs, "/install.a64/initrd.gz", initrd);
    try expectIsoFile(&fs, "/pool/" ++ long_name ++ "/" ++ long_name ++ "/" ++ long_name ++ "-" ++ long_name ++ "-" ++ long_name ++ "-" ++ long_name ++ ".txt", "long\n");
    // Symlinks, one of them longer than a record; "." and ".."; other case; what isn't there.
    try expectIsoFile(&fs, "/pool/linux", kernel);
    try expectIsoFile(&fs, "/pool/" ++ long_name ++ "/" ++ long_name ++ "-link", initrd);
    try expectIsoFile(&fs, "/debian/./debian/pool/../install.a64//vmlinuz", kernel);
    try expectIsoFile(&fs, "/INSTALL.A64/VMLinuz", kernel);
    try testing.expectEqual(null, try fs.lookup("/install.a64/vmlinuz/x"));
    try testing.expectEqual(null, try fs.lookup("/install"));
    try testing.expectEqual(iso9660.Kind.dir, (try fs.lookup("/")).?.kind);
    const names = try fs.list((try fs.lookup("/install.a64")).?);
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("gtk", names[0].name);
    try testing.expectEqualStrings("initrd.gz", names[1].name);

    // Directories that were moved.
    d = disk.memory(&@as([]const u8, try isoFixture(arena, "deep")));
    fs = (try iso9660.Fs.probe(arena, .whole(&d))).?;
    try expectIsoFile(&fs, "/1/2/3/4/5/6/7/8/9/vmlinuz", kernel);
    try expectIsoFile(&fs, "/1/2/3/4/5/6/7/8/9/10/initrd", initrd);
    try testing.expectEqual(0, (try fs.list((try fs.lookup("/rr_moved")).?)).len);
}

test "ISO 9660 reader: Joliet and plain names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try isoFixture(arena, "joliet");
    var d = disk.memory(&@as([]const u8, bytes));
    var fs = (try iso9660.Fs.probe(arena, .whole(&d))).?;
    const kernel = try kernelBytes(arena, 9000);
    const initrd = try numbered(arena, 18000);
    try expectIsoFile(&fs, "/boot/Vmlinuz-Long.Name-6.12.0-arm64", kernel);
    try expectIsoFile(&fs, "/boot/Initrd ä.img", initrd);
    // Without the Joliet descriptor.
    bytes[17 * 2048] = 0;
    fs = (try iso9660.Fs.probe(arena, .whole(&d))).?;
    try expectIsoFile(&fs, "/readme.txt", "plain\n");
    try expectIsoFile(&fs, "/boot/vmlinuz_.0_a", kernel);
    // Files the reader refuses: interleaved (the first record of the root directory that is one).
    const root = 28 * 2048;
    const at = root + std.mem.indexOf(u8, bytes[root..][0..2048], "README.TXT;1").? - 33;
    bytes[at + 26] = 1;
    const file = (try fs.lookup("/readme.txt")).?;
    var out: [6]u8 = undefined;
    try testing.expectError(error.Unsupported, fs.read(file, 0, &out, 6, true));
}

test "loader: install media with the layouts of Debian and Fedora" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const debian = try isoFixture(arena, "debian");
    const medium = "cdrom-detect/load_media=false cdrom-detect/manual_config=true cdrom-detect/cdrom_module=none cdrom-detect/cdrom_device=/dev/vda ";
    try expectPlan(debian, "", medium ++ "--- quiet", "\"Install\" from /boot/grub/grub.cfg on partition 1 (iso9660)");
    try expectPlan(debian, "Expert", medium ++ "priority=low ---", "\"... Expert install\" from /boot/grub/grub.cfg on partition 1 (iso9660)");
    // As another disk than the first.
    var d = disk.memory(&@as([]const u8, debian));
    d.letter = 'c';
    var why: Io.Writer = .fixed(&.{});
    const p = try planOf(&d, arena, "Graphical", &why);
    try testing.expect(std.mem.indexOf(u8, p.cmdline, "cdrom_device=/dev/vdc --- quiet") != null);
    try testing.expectEqualStrings("/install.a64/gtk/initrd.gz", p.initrds[0].path);

    const fedora = try isoFixture(arena, "fedora");
    const from = "from /EFI/BOOT/grub.cfg on partition 1 (iso9660)";
    try expectPlan(fedora, "", "inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 rd.live.check ro", "\"Test this media & install Fedora 42\" " ++ from);
    try expectPlan(fedora, "0", "inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 ro", "\"Install Fedora 42\" " ++ from);
    // Without the partition table: one filesystem.
    @memset(fedora[0..32768], 0);
    @memset(fedora[fedora.len - 512 ..], 0);
    try expectPlan(fedora, "0", "inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 ro", "\"Install Fedora 42\" from /EFI/BOOT/grub.cfg on the disk (iso9660)");

    try expectPlan(try isoFixture(arena, "deep"), "", "quiet", "\"Deep\" from /boot/grub/grub.cfg on the disk (iso9660)");
    try expectPlan(try isoFixture(arena, "joliet"), "", "quiet", "\"Joliet\" from /boot/grub/grub.cfg on the disk (iso9660)");
}

test "loader: a CD image's filesystem under a partition table that doesn't have it; an old one's on an installed disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The partition table of Alpine's: the EFI system partition only.
    const bytes = try isoFixture(arena, "deep");
    var padded = try arena.alloc(u8, bytes.len + 2048 * 512);
    @memset(padded, 0);
    @memcpy(padded[0..bytes.len], bytes);
    gpt.testTable(padded, &.{.{ bytes.len / 512, bytes.len / 512 + 100, 0 }});
    try expectPlan(padded, "", "quiet", "\"Deep\" from /boot/grub/grub.cfg on the disk (iso9660)");

    const installed = try disks(arena, &.{try rootImage(arena, &.{ "etc/fstab", "boot/vmlinuz-6.1", "boot/initrd.img-6.1" })});
    @memcpy(installed[32768..][0 .. 1 << 16], bytes[32768..][0 .. 1 << 16]);
    try expectPlan(installed, "", "root=UUID=bba8ec68-d9ff-4ef0-8c8f-02d7ae2e880b rootfstype=ext4 ro", "/boot/vmlinuz-6.1 on partition 1 (ext4), initrd /boot/initrd.img-6.1, root on partition 1 (ext4); no boot configuration on the disk, so took the only kernel");
}

test "ISO 9660 reader: corrupt and truncated filesystems fail cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heap = try arena.alloc(u8, 4 << 20);
    var prng: std.Random.DefaultPrng = .init(252);
    const r = prng.random();
    const Check = struct {
        /// Boots from it, and reads all of its directories: whether it boots.
        fn all(memory: []u8, bytes: []const u8) bool {
            const loaded = loadsCleanly(memory, bytes);
            var fba: std.heap.FixedBufferAllocator = .init(memory);
            var d = disk.memory(&bytes);
            var fs = (iso9660.Fs.probe(fba.allocator(), .whole(&d)) catch return loaded) orelse return loaded;
            walk(&fs, fs.root, 0);
            for ([_][]const u8{ "/pool/linux", "/debian/debian/pool/" ++ long_name ++ "/" ++ long_name ++ "-link", "/1/2/3/4/5/6/7/8/9/10/initrd", "/boot/Initrd ä.img" }) |path| {
                _ = fs.lookup(path) catch {};
            }
            return loaded;
        }
        fn walk(fs: *iso9660.Fs, dir: iso9660.Node, depth: u32) void {
            // (Changed ones may lead in circles.)
            if (depth == 12) return;
            const entries = fs.list(dir) catch return;
            for (entries[0..@min(entries.len, 12)]) |e| if (e.node.kind == .dir) walk(fs, e.node, depth + 1);
        }
    };
    inline for (.{ "debian", "fedora", "deep", "joliet" }) |name| {
        const bytes = try isoFixture(arena, name);
        try testing.expect(Check.all(heap, bytes));
        // The blocks up to the files: the descriptors, path tables and directories.
        const end: usize = 90 * 2048;
        var loaded: u32 = 0;
        for (0..2000) |_| {
            const block = bytes[r.intRangeLessThan(usize, 16, end / 2048) * 2048 ..][0..2048];
            if (std.mem.allEqual(u8, block, 0)) continue;
            const saved = block.*;
            for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                // (Most of a block is empty.)
                const where = if (r.boolean()) r.uintLessThan(usize, 300) else r.uintLessThan(usize, block.len);
                switch (r.uintLessThan(u8, 4)) {
                    0 => block[where] ^= @as(u8, 1) << r.int(u3),
                    1 => block[where] = r.int(u8),
                    2 => if (where + 4 <= block.len) std.mem.writeInt(u32, block[where..][0..4], r.int(u32), .little),
                    else => if (where + 4 <= block.len) std.mem.writeInt(u32, block[where..][0..4], r.uintLessThan(u32, 120), .little),
                }
            }
            if (Check.all(heap, bytes)) loaded += 1;
            block.* = saved;
        }
        // Many changes don't matter (unused bytes, other files).
        try testing.expect(loaded > 0);
        // Cut short anywhere.
        for (0..200) |_| _ = Check.all(heap, bytes[0..r.uintLessThan(usize, bytes.len)]);
        try testing.expect(Check.all(heap, bytes));
    }
}

test "ISO 9660 reader: a symlink that leads to itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try isoFixture(arena, "debian");
    // /pool/linux leads to itself.
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, at, "SL")) |k| : (at = k + 2) {
        // (Two components: "..", then "install.a64".)
        if (std.mem.indexOf(u8, bytes[k..][0..40], "install.a64") == null) continue;
        bytes[k + 5] = 2; // "."
        @memcpy(bytes[k + 9 ..][0..11], "linux/linux");
    }
    var d = disk.memory(&@as([]const u8, bytes));
    var fs = (try iso9660.Fs.probe(arena, .whole(&d))).?;
    try testing.expectEqual(null, try fs.lookup("/pool/linux"));
}
