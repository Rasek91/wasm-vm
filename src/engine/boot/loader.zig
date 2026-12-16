//! The direct loader: boots a full disk image without firmware. It reads the partition table
//! (GPT, else MBR, else the whole disk is one filesystem), finds the filesystems it can read
//! (ext2/3/4, FAT, btrfs), looks for a boot configuration on them (extlinux.conf, then Boot Loader
//! Specification entries, then grub.cfg; boot/bootcfg.zig), and picks an entry: its kernel,
//! initrds and command line. The engine then reads the kernel and the initrds into RAM and
//! boots the kernel as boot/image.zig does (raw, gzip, zstd or EFI zboot).
//!
//! On btrfs, paths are looked up in the default subvolume, then from the top level, then (for
//! the entry's kernel and initrds) in the subvolume of the entry's `rootflags=subvol=` or
//! `subvolid=` (boot/btrfs.zig).
//!
//! Everything here is read through `disk.Disk`, whose bytes may not have arrived yet: see
//! boot/disk.zig for how a load is repeated until they have. To ask for many chunks at once,
//! the probes of all partitions and the searches of all filesystems go on past a miss and fail
//! with `error.Missing` only at the end.

const std = @import("std");
const disk = @import("disk.zig");
const Disk = disk.Disk;
const Part = disk.Part;
const gpt = @import("gpt.zig");
const mbr = @import("mbr.zig");
const ext4 = @import("ext4.zig");
const fat = @import("fat.zig");
const btrfs = @import("btrfs.zig");
const bootcfg = @import("bootcfg.zig");

pub const Error = disk.Error || error{
    /// No partition holds a filesystem the loader can read.
    NoFilesystem,
    /// None of the filesystems has a boot configuration with an entry.
    NoBootConfig,
    /// The selected entry doesn't exist.
    NoEntry,
    /// The entry's kernel or an initrd isn't there.
    FileNotFound,
    Unsupported,
};

/// A filesystem on the disk.
pub const Volume = struct {
    /// The partition's number (0: the whole disk).
    number: u32,
    fs: union(enum) { ext4: ext4.Fs, fat: fat.Fs, btrfs: btrfs.Fs },
    /// The filesystem's UUID as GRUB and Linux write it (ext4, btrfs: 8-4-4-4-12; FAT: XXXX-XXXX).
    uuid: []const u8,
    label: []const u8,

    pub const File = union(enum) { ext4: ext4.Inode, fat: fat.Node, btrfs: btrfs.Inode };

    pub fn kind(v: *const Volume) []const u8 {
        return switch (v.fs) {
            .ext4 => "ext4",
            .fat => |f| @tagName(f.type),
            .btrfs => "btrfs",
        };
    }

    /// The regular file at `path`, or null.
    pub fn find(v: *Volume, path: []const u8) Error!?File {
        switch (v.fs) {
            .ext4 => |*f| {
                const i = try f.lookup(path) orelse return null;
                return if (i.kind() == .file) .{ .ext4 = i } else null;
            },
            .fat => |*f| {
                const n = try f.lookup(path) orelse return null;
                return if (n.dir) null else .{ .fat = n };
            },
            .btrfs => |*f| {
                const i = try f.lookup(path) orelse return null;
                return if (i.kind() == .file) .{ .btrfs = i } else null;
            },
        }
    }

    pub fn size(file: File) u64 {
        return switch (file) {
            .ext4 => |i| i.size,
            .fat => |n| n.size,
            .btrfs => |i| i.size,
        };
    }

    /// Reads `len` bytes of the file from `offset` (see `ext4.Fs.read`).
    pub fn read(v: *Volume, file: File, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        switch (v.fs) {
            .ext4 => |*f| try f.read(&file.ext4, offset, dst, len, data),
            .fat => |*f| try f.read(file.fat, offset, dst, len, data),
            .btrfs => |*f| try f.read(&file.btrfs, offset, dst, len, data),
        }
    }

    /// The file at `path` (metadata reads), or null if there is none.
    pub fn readAll(v: *Volume, gpa: std.mem.Allocator, path: []const u8, max: u64) Error!?[]u8 {
        const file = try v.find(path) orelse return null;
        if (size(file) > max) return error.Unsupported;
        const out = try gpa.alloc(u8, @intCast(size(file)));
        try v.read(file, 0, out, out.len, false);
        return out;
    }

    /// The names of the files in directory `path`, or null if there is no such directory.
    pub fn list(v: *Volume, gpa: std.mem.Allocator, path: []const u8) Error!?[]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        switch (v.fs) {
            .ext4 => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (dir.kind() != .dir) return null;
                for (try f.list(&dir, null)) |e| try names.append(gpa, e.name);
            },
            .fat => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (!dir.dir) return null;
                for (try f.list(dir, null)) |e| if (!e.node.dir) try names.append(gpa, e.name);
            },
            .btrfs => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (dir.kind() != .dir) return null;
                for (try f.list(&dir)) |e| try names.append(gpa, e.name);
            },
        }
        return names.items;
    }
};

/// The filesystems on the disk. `skipped` gets those it found but can't read ("partition 2
/// (unsupported)").
pub fn volumes(gpa: std.mem.Allocator, d: *Disk, skipped: *std.Io.Writer) Error![]Volume {
    const parts: []const disk.Partition = if (try gpt.read(gpa, d)) |p| p else if (try mbr.read(gpa, d)) |p| p else &.{.{ .number = 0, .start = 0, .size = d.size }};
    var out: std.ArrayList(Volume) = .empty;
    var missing = false;
    for (parts) |p| {
        const v = probe(gpa, p.part(d), p.number) catch |err| switch (err) {
            error.Missing => {
                missing = true;
                continue;
            },
            // Something the probes don't understand is not a filesystem to boot from.
            error.Corrupt, error.Unsupported, error.OutOfRange => {
                skipped.print("{s}{f} ({s})", .{ if (skipped.end > 0) ", " else "", Name{ .number = p.number }, switch (err) {
                    error.Unsupported => "unsupported",
                    else => "corrupt",
                } }) catch {};
                continue;
            },
            else => return err,
        } orelse continue;
        try out.append(gpa, v);
    }
    if (missing) return error.Missing;
    return out.items;
}

fn probe(gpa: std.mem.Allocator, part: Part, number: u32) Error!?Volume {
    if (try ext4.Fs.probe(gpa, part)) |f| {
        var text: [36]u8 = undefined;
        const uuid = formatUuid(f.uuid, &text);
        return .{ .number = number, .fs = .{ .ext4 = f }, .uuid = try gpa.dupe(u8, uuid), .label = try gpa.dupe(u8, f.labelText()) };
    }
    if (try fat.Fs.probe(gpa, part)) |f| {
        var text: [9]u8 = undefined;
        return .{ .number = number, .fs = .{ .fat = f }, .uuid = try gpa.dupe(u8, f.uuidText(&text)), .label = try gpa.dupe(u8, f.labelText()) };
    }
    if (try btrfs.Fs.probe(gpa, part)) |f| {
        var text: [36]u8 = undefined;
        const uuid = formatUuid(f.fsid, &text);
        return .{ .number = number, .fs = .{ .btrfs = f }, .uuid = try gpa.dupe(u8, uuid), .label = f.labelText() };
    }
    return null;
}

/// An ext4 or btrfs UUID (big-endian bytes) in its text form.
fn formatUuid(u: [16]u8, out: *[36]u8) []const u8 {
    var at: usize = 0;
    for (u, 0..) |b, k| {
        if (k == 4 or k == 6 or k == 8 or k == 10) {
            out[at] = '-';
            at += 1;
        }
        _ = std.fmt.bufPrint(out[at..][0..2], "{x:0>2}", .{b}) catch unreachable;
        at += 2;
    }
    return out;
}

/// A file of the boot entry, found.
pub const Located = struct {
    volume: *Volume,
    file: Volume.File,
    path: []const u8,

    pub fn size(l: Located) u64 {
        return Volume.size(l.file);
    }

    /// Reads the whole file into `dst` (file data reads), or prefetches it if `dst` is null.
    pub fn read(l: Located, dst: ?[]u8) Error!void {
        try l.volume.read(l.file, 0, dst, l.size(), true);
    }
};

/// What to boot.
pub const Plan = struct {
    kernel: Located,
    initrds: []Located,
    cmdline: []const u8,
    title: []const u8,
    /// Where the configuration was: its path, and its volume.
    config: []const u8,
    volume: *Volume,
};

const ConfigKind = enum { extlinux, bls, grub };

const extlinux_paths = [_][]const u8{ "/extlinux/extlinux.conf", "/boot/extlinux/extlinux.conf" };
const bls_dirs = [_][]const u8{ "/loader/entries", "/boot/loader/entries" };
const grub_paths = [_][]const u8{ "/boot/grub/grub.cfg", "/grub/grub.cfg", "/boot/grub2/grub.cfg", "/grub2/grub.cfg" };
/// Boot configurations are read up to this size.
const max_config = 1 << 20;

const Found = struct { config: bootcfg.Config, path: []const u8, volume: *Volume };

/// The first boot configuration with an entry: extlinux.conf on any volume, else BLS entries,
/// else grub.cfg.
fn findConfig(gpa: std.mem.Allocator, vols: []Volume) Error!?Found {
    for (std.enums.values(ConfigKind)) |k| {
        var missing = false;
        for (vols) |*v| {
            const found = configOn(gpa, v, k) catch |err| switch (err) {
                error.Missing => {
                    missing = true;
                    continue;
                },
                error.Corrupt, error.Unsupported, error.OutOfRange => continue,
                else => return err,
            };
            // Only take a later volume's configuration once the earlier ones are known.
            if (found) |f| return if (missing) error.Missing else f;
        }
        if (missing) return error.Missing;
    }
    return null;
}

fn configOn(gpa: std.mem.Allocator, v: *Volume, k: ConfigKind) Error!?Found {
    switch (k) {
        .extlinux => for (extlinux_paths) |path| {
            const text = try v.readAll(gpa, path, max_config) orelse continue;
            const c = try bootcfg.extlinux(gpa, text, std.fs.path.dirnamePosix(path) orelse "/");
            if (c.entries.len > 0) return .{ .config = c, .path = path, .volume = v };
        },
        .bls => for (bls_dirs) |dir| {
            const names = try v.list(gpa, dir) orelse continue;
            var files: std.ArrayList(bootcfg.BlsFile) = .empty;
            for (names) |name| {
                if (!std.mem.endsWith(u8, name, ".conf")) continue;
                const path = try std.mem.concat(gpa, u8, &.{ dir, "/", name });
                const text = try v.readAll(gpa, path, max_config) orelse continue;
                try files.append(gpa, .{ .name = name, .text = text });
            }
            const loader_conf = try std.mem.concat(gpa, u8, &.{ std.fs.path.dirnamePosix(dir).?, "/loader.conf" });
            const conf = try v.readAll(gpa, loader_conf, 64 << 10) orelse "";
            const c = try bootcfg.bls(gpa, files.items, conf);
            if (c.entries.len > 0) return .{ .config = c, .path = dir, .volume = v };
        },
        .grub => for (grub_paths) |path| {
            const text = try v.readAll(gpa, path, max_config) orelse continue;
            const c = try bootcfg.grub(gpa, text);
            if (c.entries.len > 0) return .{ .config = c, .path = path, .volume = v };
        },
    }
    return null;
}

/// The volume an entry's device names (null: the configuration's).
fn volumeOf(gpa: std.mem.Allocator, vols: []Volume, device: ?bootcfg.Device, default: *Volume) Error!?*Volume {
    const d = device orelse return default;
    for (vols) |*v| {
        const match = switch (d) {
            .partition => |n| v.number == n,
            .fs_uuid => |u| std.ascii.eqlIgnoreCase(v.uuid, u),
            .label => |l| std.mem.eql(u8, v.label, l),
            .file => |path| try v.find(path) != null or blk: {
                // `search --file` may name a directory too.
                const names = try v.list(gpa, path);
                break :blk names != null;
            },
        };
        if (match) return v;
    }
    return null;
}

/// Finds a file of the entry: on its device, as written, or under /boot when the configuration
/// is there and the path is relative to the boot partition it would otherwise have been on.
fn locate(gpa: std.mem.Allocator, vols: []Volume, found: Found, device: ?bootcfg.Device, raw_path: []const u8) Error!?Located {
    const path_device, const path = bootcfg.grubPath(raw_path);
    const v = try volumeOf(gpa, vols, path_device orelse device, found.volume) orelse return null;
    if (try v.find(path)) |f| return .{ .volume = v, .file = f, .path = path };
    if (std.mem.startsWith(u8, found.path, "/boot/") and !std.mem.startsWith(u8, path, "/boot/")) {
        const under = try std.mem.concat(gpa, u8, &.{ "/boot", if (path.len > 0 and path[0] == '/') "" else "/", path });
        if (try v.find(under)) |f| return .{ .volume = v, .file = f, .path = under };
    }
    return null;
}

/// Finds what to boot: the entry `selector` picks (bootcfg.select) of the first boot
/// configuration. On a failure other than `error.Missing`, `why` says what went wrong.
pub fn plan(gpa: std.mem.Allocator, d: *Disk, selector: []const u8, why: *std.Io.Writer) Error!Plan {
    var skipped_buffer: [256]u8 = undefined;
    var skipped: std.Io.Writer = .fixed(&skipped_buffer);
    const vols = try volumes(gpa, d, &skipped);
    if (vols.len == 0) {
        why.writeAll("no partition with an ext2/3/4, btrfs or FAT filesystem") catch {};
        if (skipped.end > 0) why.print("; can't read {s}", .{skipped.buffered()}) catch {};
        return error.NoFilesystem;
    }
    const found = try findConfig(gpa, vols) orelse {
        why.writeAll("no extlinux.conf, loader entries or grub.cfg with an entry on ") catch {};
        for (vols, 0..) |v, i| why.print("{s}{f} ({s})", .{ if (i > 0) ", " else "", volumeName(v), v.kind() }) catch {};
        if (skipped.end > 0) why.print("; can't read {s}", .{skipped.buffered()}) catch {};
        return error.NoBootConfig;
    };
    const index = bootcfg.select(found.config, selector) orelse {
        why.print("no entry \"{s}\" in {s} on {f}; there are:", .{ selector, found.path, volumeName(found.volume.*) }) catch {};
        for (found.config.entries, 0..) |e, i| why.print(" {d} \"{s}\"", .{ i, e.title }) catch {};
        return error.NoEntry;
    };
    const e = found.config.entries[index];
    // The entry's root subvolume, for its files on btrfs.
    if (rootSubvol(e.cmdline)) |sub| for (vols) |*v| switch (v.fs) {
        .btrfs => |*f| try f.setSubvol(sub.path, sub.id),
        else => {},
    };
    const kernel = try locate(gpa, vols, found, e.device, e.kernel) orelse {
        why.print("entry \"{s}\" of {s}: no kernel {s}", .{ e.title, found.path, e.kernel }) catch {};
        return error.FileNotFound;
    };
    var initrds: std.ArrayList(Located) = .empty;
    for (e.initrds) |path| {
        try initrds.append(gpa, try locate(gpa, vols, found, e.device, path) orelse {
            why.print("entry \"{s}\" of {s}: no initrd {s}", .{ e.title, found.path, path }) catch {};
            return error.FileNotFound;
        });
    }
    return .{
        .kernel = kernel,
        .initrds = initrds.items,
        .cmdline = e.cmdline,
        .title = e.title,
        .config = found.path,
        .volume = found.volume,
    };
}

const Subvol = struct { path: ?[]const u8 = null, id: ?u64 = null };

/// The subvolume `rootflags=` names (`subvol=<path>` or `subvolid=<n>`), if it does.
fn rootSubvol(cmdline: []const u8) ?Subvol {
    var out: ?Subvol = null;
    var args = std.mem.tokenizeAny(u8, cmdline, " \t\n");
    while (args.next()) |arg| {
        const flags = if (std.mem.startsWith(u8, arg, "rootflags=")) arg["rootflags=".len..] else continue;
        var opts = std.mem.tokenizeScalar(u8, flags, ',');
        while (opts.next()) |o| {
            if (std.mem.startsWith(u8, o, "subvol=")) out = .{ .path = o["subvol=".len..] };
            if (std.mem.startsWith(u8, o, "subvolid=")) out = .{ .id = std.fmt.parseInt(u64, o["subvolid=".len..], 10) catch continue };
        }
    }
    return out;
}

test rootSubvol {
    try std.testing.expectEqualStrings("root", rootSubvol("ro rootflags=subvol=root quiet").?.path.?);
    try std.testing.expectEqual(256, rootSubvol("rootflags=compress=zstd,subvolid=256").?.id.?);
    try std.testing.expectEqualStrings("@/.snapshots/1/snapshot", rootSubvol("rootflags=subvol=@/.snapshots/1/snapshot,ro").?.path.?);
    try std.testing.expectEqual(null, rootSubvol("root=/dev/vda2 ro"));
}

/// "partition 1" or "the disk".
pub fn volumeName(v: Volume) Name {
    return .{ .number = v.number };
}

pub const Name = struct {
    number: u32,
    pub fn format(n: Name, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (n.number == 0) return w.writeAll("the disk");
        return w.print("partition {d}", .{n.number});
    }
};
