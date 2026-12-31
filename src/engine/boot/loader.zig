//! The direct loader: boots a full disk image without firmware. It reads the partition table
//! (GPT, else MBR, else the whole disk is one filesystem) and the LVM volumes on the partitions
//! (boot/lvm.zig), finds the filesystems it can read (ext2/3/4, FAT, btrfs, XFS, ISO 9660), looks for
//! a boot configuration on them (`ConfigKind`; boot/bootcfg.zig), and picks an entry: its kernel,
//! initrds and command line. The engine then reads the kernel and the initrds into RAM and boots
//! the kernel as boot/image.zig does (raw, gzip, zstd or EFI zboot).
//!
//! What disks made for UEFI have on their EFI system partition is read, not run: GRUB's grub.cfg
//! there, which leads to the real one, systemd-boot's menu (with the entries of the extended boot
//! loader partition, if there is one), and unified kernel images, whose kernel, initrd and command
//! line are sections of the file (boot/uki.zig). Ubuntu's arm64 kernel (from 26.04) is one with only the
//! kernel in it (and device trees for some laptops), under its usual name.
//!
//! Without a configuration the entries are the kernels in /boot and / (boot/kernels.zig), the
//! newest first, each with its own initrd; the root filesystem is the one with that kernel's
//! modules, or with an /etc/fstab, and the command line says where it is.
//!
//! On btrfs, paths are looked up in the default subvolume, then from the top level (boot/btrfs.zig),
//! then in the subvolume installers put the root filesystem in (`root_subvolumes`), or for an
//! entry's kernel and initrds in that of its `rootflags=subvol=` or `subvolid=`.
//!
//! A CD or DVD image is an ISO 9660 filesystem from the disk's start (boot/iso9660.zig), and most have
//! a partition table too, with their EFI system partition in it. What they boot, an installer or a
//! live system, looks for its medium on every disk by itself, but for Debian's installer, which
//! is told (`withMedium`).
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
const xfs = @import("xfs.zig");
const iso9660 = @import("iso9660.zig");
const lvm = @import("lvm.zig");
const bootcfg = @import("bootcfg.zig");
const kernels = @import("kernels.zig");
const uki = @import("uki.zig");
const image = @import("image.zig");

pub const Error = disk.Error || error{
    /// No partition holds a filesystem the loader can read.
    NoFilesystem,
    /// None of the filesystems has a boot configuration with an entry, or a kernel to boot
    /// without one.
    NoBootConfig,
    /// The selected entry doesn't exist.
    NoEntry,
    /// The entry's kernel or an initrd isn't there.
    FileNotFound,
    Unsupported,
};

/// A filesystem on the disk.
pub const Volume = struct {
    /// Where it is: the partition or the logical volume.
    name: Name,
    fs: union(enum) { ext4: ext4.Fs, fat: fat.Fs, btrfs: btrfs.Fs, xfs: xfs.Fs, iso9660: iso9660.Fs },
    /// The filesystem's UUID as GRUB and Linux write it (FAT: XXXX-XXXX, ISO 9660: the time
    /// it was made, the others: 8-4-4-4-12).
    uuid: []const u8,
    label: []const u8,
    /// btrfs: the subvolume with the root filesystem, if that isn't the default one
    /// (`findSubvolume`).
    subvolume: []const u8 = "",
    /// What the partition's type says it is for: the EFI system partition, or the "extended boot
    /// loader partition" next to it.
    role: enum { other, esp, xbootldr } = .other,

    pub const File = union(enum) { ext4: ext4.Inode, fat: fat.Node, btrfs: btrfs.Inode, xfs: xfs.Inode, iso9660: iso9660.Node };

    pub fn kind(v: *const Volume) []const u8 {
        return switch (v.fs) {
            .ext4 => "ext4",
            .fat => |f| @tagName(f.type),
            .btrfs => "btrfs",
            .xfs => "xfs",
            .iso9660 => "iso9660",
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
            .xfs => |*f| {
                const i = try f.lookup(path) orelse return null;
                return if (i.kind() == .file) .{ .xfs = i } else null;
            },
            .iso9660 => |*f| {
                const n = try f.lookup(path) orelse return null;
                return if (n.kind == .file) .{ .iso9660 = n } else null;
            },
        }
    }

    pub fn size(file: File) u64 {
        return switch (file) {
            .ext4 => |i| i.size,
            .fat => |n| n.size,
            .btrfs => |i| i.size,
            .xfs => |i| i.size,
            .iso9660 => |n| n.size,
        };
    }

    /// Reads `len` bytes of the file from `offset` (see `ext4.Fs.read`).
    pub fn read(v: *Volume, file: File, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        switch (v.fs) {
            .ext4 => |*f| try f.read(&file.ext4, offset, dst, len, data),
            .fat => |*f| try f.read(file.fat, offset, dst, len, data),
            .btrfs => |*f| try f.read(&file.btrfs, offset, dst, len, data),
            .xfs => |*f| try f.read(&file.xfs, offset, dst, len, data),
            .iso9660 => |*f| try f.read(file.iso9660, offset, dst, len, data),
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
                for (try f.list(dir, null)) |e| try names.append(gpa, e.name);
            },
            .btrfs => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (dir.kind() != .dir) return null;
                for (try f.list(&dir)) |e| try names.append(gpa, e.name);
            },
            .xfs => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (dir.kind() != .dir) return null;
                for (try f.list(&dir, null)) |e| try names.append(gpa, e.name);
            },
            .iso9660 => |*f| {
                const dir = try f.lookup(path) orelse return null;
                if (dir.kind != .dir) return null;
                for (try f.list(dir)) |e| try names.append(gpa, e.name);
            },
        }
        return names.items;
    }
};

/// The filesystems on the disk. `skipped` gets those it found but can't read ("partition 2
/// (unsupported)", "volume vg/data (striped LVM volume)").
pub fn volumes(gpa: std.mem.Allocator, d: *Disk, skipped: *std.Io.Writer) Error![]Volume {
    const parts: []const disk.Partition = if (try gpt.read(gpa, d)) |p| p else if (try mbr.read(gpa, d)) |p| p else &.{.{ .number = 0, .start = 0, .size = d.size }};
    var out: std.ArrayList(Volume) = .empty;
    var pvs: std.ArrayList(lvm.Pv) = .empty;
    var missing = false;
    for (parts) |p| {
        const name: Name = .{ .number = p.number };
        const found = probePartition(gpa, p.part(d), name) catch |err| switch (err) {
            error.Missing => {
                missing = true;
                continue;
            },
            // Something the probes don't understand is not a filesystem to boot from.
            error.Corrupt, error.Unsupported, error.OutOfRange => {
                skip(skipped, name, reason(err));
                continue;
            },
            else => return err,
        };
        switch (found) {
            .nothing => {},
            .filesystem => |v| {
                try out.append(gpa, v);
                out.items[out.items.len - 1].role = if (p.mbr_type == 0xef or p.isType("c12a7328-f81f-11d2-ba4b-00a0c93ec93b")) .esp else if (p.mbr_type == 0xea or p.isType("bc13c2ff-59e6-4262-a352-b275fd6f7172")) .xbootldr else .other;
            },
            .lvm => |pv| try pvs.append(gpa, pv),
            .encrypted => skip(skipped, name, "encrypted"),
        }
    }
    // A CD image's filesystem is the whole disk, whatever its partitions are. (After them: an installed
    // disk may have an old one's start where nothing is now.)
    if (!(parts.len == 1 and parts[0].number == 0)) {
        if (probeIso(gpa, .whole(d), .{})) |found| {
            if (found) |v| try out.append(gpa, v);
        } else |err| switch (err) {
            error.Missing => missing = true,
            error.Corrupt, error.Unsupported, error.OutOfRange => skip(skipped, .{}, reason(err)),
            else => return err,
        }
    }
    if (missing) return error.Missing;
    const lvs = lvm.volumes(gpa, pvs.items) catch |err| switch (err) {
        error.Corrupt, error.Unsupported => blk: {
            skipped.print("{s}the LVM volumes ({s})", .{ if (skipped.end > 0) ", " else "", reason(err) }) catch {};
            break :blk &.{};
        },
        else => return err,
    };
    for (lvs) |lv| {
        const name: Name = .{ .lv = .{ .vg = lv.vg, .name = lv.name } };
        const part = switch (lv.data) {
            .part => |p| p,
            .unreadable => |why| {
                skip(skipped, name, why);
                continue;
            },
        };
        const found = probe(gpa, part, name) catch |err| switch (err) {
            error.Missing => {
                missing = true;
                continue;
            },
            error.Corrupt, error.Unsupported, error.OutOfRange => {
                skip(skipped, name, reason(err));
                continue;
            },
            else => return err,
        };
        if (found) |v| try out.append(gpa, v) else if (try encrypted(part)) skip(skipped, name, "encrypted");
    }
    if (missing) return error.Missing;
    return out.items;
}

fn skip(skipped: *std.Io.Writer, name: Name, why: []const u8) void {
    skipped.print("{s}{f} ({s})", .{ if (skipped.end > 0) ", " else "", name, why }) catch {};
}

fn reason(err: Error) []const u8 {
    return if (err == error.Unsupported) "unsupported" else "corrupt";
}

/// What a partition holds.
const Found = union(enum) { nothing, filesystem: Volume, lvm: lvm.Pv, encrypted };

fn probePartition(gpa: std.mem.Allocator, part: Part, name: Name) Error!Found {
    if (try lvm.probe(gpa, part)) |pv| return .{ .lvm = pv };
    if (try probe(gpa, part, name)) |v| return .{ .filesystem = v };
    return if (try encrypted(part)) .encrypted else .nothing;
}

/// Whether it is a LUKS container.
fn encrypted(part: Part) Error!bool {
    var b: [6]u8 = undefined;
    if (part.size < b.len) return false;
    try part.read(0, &b);
    return std.mem.eql(u8, &b, "LUKS\xba\xbe");
}

fn probe(gpa: std.mem.Allocator, part: Part, name: Name) Error!?Volume {
    if (try ext4.Fs.probe(gpa, part)) |f| {
        var text: [36]u8 = undefined;
        const uuid = formatUuid(f.uuid, &text);
        return .{ .name = name, .fs = .{ .ext4 = f }, .uuid = try gpa.dupe(u8, uuid), .label = try gpa.dupe(u8, f.labelText()) };
    }
    if (try fat.Fs.probe(gpa, part)) |f| {
        var text: [9]u8 = undefined;
        return .{ .name = name, .fs = .{ .fat = f }, .uuid = try gpa.dupe(u8, f.uuidText(&text)), .label = try gpa.dupe(u8, f.labelText()) };
    }
    if (try btrfs.Fs.probe(gpa, part)) |f| {
        var text: [36]u8 = undefined;
        const uuid = formatUuid(f.fsid, &text);
        return .{ .name = name, .fs = .{ .btrfs = f }, .uuid = try gpa.dupe(u8, uuid), .label = f.labelText() };
    }
    if (try xfs.Fs.probe(gpa, part)) |f| {
        var text: [36]u8 = undefined;
        const uuid = formatUuid(f.uuid, &text);
        return .{ .name = name, .fs = .{ .xfs = f }, .uuid = try gpa.dupe(u8, uuid), .label = try gpa.dupe(u8, f.labelText()) };
    }
    return probeIso(gpa, part, name);
}

fn probeIso(gpa: std.mem.Allocator, part: Part, name: Name) Error!?Volume {
    const f = try iso9660.Fs.probe(gpa, part) orelse return null;
    var text: [22]u8 = undefined;
    return .{ .name = name, .fs = .{ .iso9660 = f }, .uuid = try gpa.dupe(u8, f.uuidText(&text)), .label = try gpa.dupe(u8, f.labelText()) };
}

/// An ext4, btrfs or XFS UUID (big-endian bytes) in its text form.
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
    /// The part of it that counts (null: all of it): a unified kernel image's section.
    section: ?uki.Section = null,

    pub fn size(l: Located) u64 {
        return if (l.section) |s| s.size else Volume.size(l.file);
    }

    /// Reads all of it into `dst` (file data reads), or prefetches it if `dst` is null.
    pub fn read(l: Located, dst: ?[]u8) Error!void {
        try l.volume.read(l.file, if (l.section) |s| s.offset else 0, dst, l.size(), true);
    }
};

/// What to boot.
pub const Plan = struct {
    kernel: Located,
    initrds: []Located,
    cmdline: []const u8,
    title: []const u8,
    /// Where the configuration was: its path (null: there is none), and its volume, or the
    /// kernel's.
    config: ?[]const u8,
    volume: *Volume,
    /// The root filesystem, if the loader had to find it: without a configuration, or for an
    /// entry whose command line has none.
    root: ?*Volume = null,
    /// Without a configuration: how many kernels there are, and whether this is the first.
    kernels: usize = 0,
    newest: bool = true,

    /// What boots, for the page to show.
    pub fn format(p: Plan, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.config) |config| {
            try w.print("\"{s}\" from {s} on {f} ({s})", .{ p.title, config, p.volume.name, p.volume.kind() });
            if (p.root) |r| try w.print(", root on {f} ({s}): its command line names none", .{ r.name, r.kind() });
            return;
        }
        try w.print("{s} on {f} ({s}), ", .{ p.title, p.volume.name, p.volume.kind() });
        if (p.initrds.len > 0) try w.print("initrd {s}, ", .{p.initrds[0].path}) else try w.writeAll("no initrd, ");
        if (p.root) |r| try w.print("root on {f} ({s})", .{ r.name, r.kind() }) else try w.writeAll("no root filesystem found");
        try w.writeAll("; no boot configuration on the disk, so took ");
        if (p.kernels == 1) return w.writeAll("the only kernel");
        try w.print("{s} of {d} kernels", .{ if (p.newest) "the newest" else "one", p.kernels });
    }
};

/// The kinds of boot configuration, in the order they are looked for.
const ConfigKind = enum {
    extlinux,
    /// systemd-boot's menu: Boot Loader Specification entries and unified kernel images
    /// (`uki_dir`). Fedora's GRUB shows such entries too.
    bls,
    /// The grub.cfg of a distribution in its directory on the EFI system partition. It names the
    /// filesystem with the real one: on a disk with several, that is the one GRUB would show.
    grub_esp,
    grub,
    /// A unified kernel image as the program UEFI starts from a disk by itself.
    removable,
};

const uki_dir = "/EFI/Linux";
const removable_path = "/EFI/BOOT/BOOTAA64.EFI";
/// Unified kernel images, or distributions' directories, looked at on a filesystem.
const max_ukis = 64;
const extlinux_paths = [_][]const u8{ "/extlinux/extlinux.conf", "/boot/extlinux/extlinux.conf" };
const bls_dirs = [_][]const u8{ "/loader/entries", "/boot/loader/entries" };
const grub_paths = [_][]const u8{ "/boot/grub/grub.cfg", "/grub/grub.cfg", "/boot/grub2/grub.cfg", "/grub2/grub.cfg" };
/// Boot configurations are read up to this size.
const max_config = 1 << 20;

const FoundConfig = struct { kind: ConfigKind, config: bootcfg.Config, path: []const u8, volume: *Volume };

/// The first boot configuration with an entry: of the first kind there is on any volume. `other`
/// gets the path of a unified kernel image that can't be used.
fn findConfig(gpa: std.mem.Allocator, vols: []Volume, other: *?[]const u8) Error!?FoundConfig {
    // Each volume by itself, but for systemd-boot, whose menu is of both of its partitions.
    var each: std.ArrayList([]const *Volume) = .empty;
    var menus: std.ArrayList([]const *Volume) = .empty;
    var both: std.ArrayList(*Volume) = .empty;
    for (vols) |*v| if (v.role == .esp) try both.append(gpa, v);
    for (vols) |*v| if (v.role == .xbootldr) try both.append(gpa, v);
    if (both.items.len > 0) try menus.append(gpa, both.items);
    for (vols) |*v| {
        const alone = try gpa.dupe(*Volume, &.{v});
        try each.append(gpa, alone);
        if (v.role == .other) try menus.append(gpa, alone);
    }
    for (std.enums.values(ConfigKind)) |k| {
        var missing = false;
        for (if (k == .bls) menus.items else each.items) |on| {
            const found = configOn(gpa, vols, on, k, other) catch |err| switch (err) {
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

fn configOn(gpa: std.mem.Allocator, vols: []Volume, on: []const *Volume, k: ConfigKind, other: *?[]const u8) Error!?FoundConfig {
    const v = on[0];
    switch (k) {
        .extlinux => for (extlinux_paths) |path| {
            const text = try v.readAll(gpa, path, max_config) orelse continue;
            const c = try bootcfg.extlinux(gpa, text, std.fs.path.dirnamePosix(path) orelse "/");
            if (c.entries.len > 0) return .{ .kind = k, .config = c, .path = path, .volume = v };
        },
        .bls => return menuOn(gpa, on, other),
        .grub_esp => {
            // (Fedora's media have a copy of it on their own filesystem.)
            if (v.fs != .fat and v.fs != .iso9660) return null;
            const names = try v.list(gpa, "/EFI") orelse return null;
            // The distributions' directories, then the one for removable disks.
            for ([_]bool{ false, true }) |boot| for (names[0..@min(names.len, max_ukis)]) |name| {
                if (std.ascii.eqlIgnoreCase(name, "BOOT") != boot) continue;
                const path = try std.mem.concat(gpa, u8, &.{ "/EFI/", name, "/grub.cfg" });
                if (try grubOn(gpa, vols, v, path, k)) |f| return f;
            };
        },
        .grub => for (grub_paths) |path| if (try grubOn(gpa, vols, v, path, k)) |f| return f,
        .removable => {
            if (v.fs != .fat) return null;
            const file = try ukiFile(gpa, v, removable_path, other) orelse return null;
            const c = try bootcfg.bls(gpa, &.{file}, "");
            return .{ .kind = k, .config = c, .path = removable_path, .volume = v };
        },
    }
    return null;
}

/// systemd-boot's menu on the volumes `on`: the entries and unified kernel images of all of them.
fn menuOn(gpa: std.mem.Allocator, on: []const *Volume, other: *?[]const u8) Error!?FoundConfig {
    var menu: Menu = .{ .gpa = gpa, .other = other };
    var missing = false;
    for (on) |v| menu.add(v, if (on.len > 1) .{ .partition = v.name.number } else null) catch |err| switch (err) {
        error.Missing => missing = true,
        error.Corrupt, error.Unsupported, error.OutOfRange => {},
        else => return err,
    };
    if (missing) return error.Missing;
    const c = try bootcfg.bls(gpa, menu.files.items, menu.loader_conf orelse "");
    if (c.entries.len == 0) return null;
    return .{ .kind = .bls, .config = c, .path = menu.path, .volume = menu.volume.? };
}

const Menu = struct {
    gpa: std.mem.Allocator,
    other: *?[]const u8,
    files: std.ArrayList(bootcfg.BlsFile) = .empty,
    /// The first loader.conf.
    loader_conf: ?[]const u8 = null,
    /// Where the first entries are.
    path: []const u8 = uki_dir,
    volume: ?*Volume = null,

    fn add(m: *Menu, v: *Volume, device: ?bootcfg.Device) Error!void {
        const gpa = m.gpa;
        const before = m.files.items.len;
        for (bls_dirs) |dir| {
            if (m.loader_conf == null) m.loader_conf = try v.readAll(gpa, try std.mem.concat(gpa, u8, &.{ std.fs.path.dirnamePosix(dir).?, "/loader.conf" }), 64 << 10);
            const names = try v.list(gpa, dir) orelse continue;
            for (names) |name| {
                if (!std.mem.endsWith(u8, name, ".conf")) continue;
                const text = try v.readAll(gpa, try std.mem.concat(gpa, u8, &.{ dir, "/", name }), max_config) orelse continue;
                try m.files.append(gpa, .{ .name = name, .text = text, .device = device, .dir = dir });
            }
            if (m.files.items.len == before) continue;
            if (m.volume == null) m.path = dir;
            break;
        }
        var missing = false;
        const names = try v.list(gpa, uki_dir) orelse &.{};
        for (names[0..@min(names.len, max_ukis)]) |name| {
            if (!uki.isEfi(name)) continue;
            const found = ukiFile(gpa, v, try std.mem.concat(gpa, u8, &.{ uki_dir, "/", name }), m.other) catch |err| switch (err) {
                error.Missing => {
                    missing = true;
                    continue;
                },
                else => return err,
            };
            var file = found orelse continue;
            file.device = device;
            file.dir = uki_dir;
            try m.files.append(gpa, file);
        }
        if (m.volume == null and m.files.items.len > 0) m.volume = v;
        if (missing) return error.Missing;
    }
};

/// The unified kernel image at `path`, as an entry of systemd-boot's menu. Null if there is none;
/// `other` gets the path if it is one that can't be used.
fn ukiFile(gpa: std.mem.Allocator, v: *Volume, path: []const u8, other: *?[]const u8) Error!?bootcfg.BlsFile {
    const file = try v.find(path) orelse return null;
    const u = readUki(v, file) catch |err| switch (err) {
        error.Corrupt => {
            other.* = path;
            return null;
        },
        else => return err,
    } orelse return null;
    if (!u.arm64) {
        other.* = path;
        return null;
    }
    return .{ .name = std.fs.path.basenamePosix(path), .uki = .{ .path = path, .version = try sectionText(gpa, v, file, u.uname, 256) } };
}

/// The unified kernel image `file` is, or null if it is something else.
fn readUki(v: *Volume, file: Volume.File) Error!?uki.Image {
    var head: [uki.head_size]u8 = undefined;
    const n: usize = @intCast(@min(head.len, Volume.size(file)));
    try v.read(file, 0, head[0..n], n, false);
    return uki.parse(head[0..n], Volume.size(file));
}

/// A section's text, or "" if there is none or it is longer than `max`.
fn sectionText(gpa: std.mem.Allocator, v: *Volume, file: Volume.File, section: ?uki.Section, max: usize) Error![]const u8 {
    const s = section orelse return "";
    if (s.size > max) return "";
    const text = try gpa.alloc(u8, @intCast(s.size));
    try v.read(file, s.offset, text, text.len, false);
    return uki.oneLine(text);
}

/// The grub.cfg at `path` on `v`, or the one it leads to, if that has an entry.
fn grubOn(gpa: std.mem.Allocator, vols: []Volume, v: *Volume, path: []const u8, k: ConfigKind) Error!?FoundConfig {
    const text = try v.readAll(gpa, path, max_config) orelse return null;
    const Reader = struct {
        gpa: std.mem.Allocator,
        vols: []Volume,
        start: *Volume,

        fn read(ctx: *anyopaque, device: ?bootcfg.Device, file: []const u8) bootcfg.FileError!?[]const u8 {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            const on = (volumeOf(r.gpa, r.vols, device, r.start) catch |err| return @errorCast(err)) orelse return null;
            return on.readAll(r.gpa, file, max_config) catch |err| switch (err) {
                // What GRUB couldn't read either.
                error.Corrupt, error.Unsupported, error.OutOfRange => null,
                else => @errorCast(err),
            };
        }
    };
    var reader: Reader = .{ .gpa = gpa, .vols = vols, .start = v };
    const c = try bootcfg.grub(gpa, text, path, .{ .ctx = &reader, .readFn = Reader.read });
    if (c.entries.len == 0) return null;
    const origin = c.origin.?;
    return .{ .kind = k, .config = c, .path = origin.path, .volume = try volumeOf(gpa, vols, origin.device, v) orelse v };
}

/// The volume an entry's device names (null: the configuration's).
fn volumeOf(gpa: std.mem.Allocator, vols: []Volume, device: ?bootcfg.Device, default: *Volume) Error!?*Volume {
    const d = device orelse return default;
    for (vols) |*v| {
        const match = switch (d) {
            .partition => |n| v.name.lv == null and v.name.number == n,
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
fn locate(gpa: std.mem.Allocator, vols: []Volume, found: FoundConfig, device: ?bootcfg.Device, raw_path: []const u8) Error!?Located {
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
/// configuration, or without one of the kernels there are. On a failure other than
/// `error.Missing`, `why` says what went wrong.
pub fn plan(gpa: std.mem.Allocator, d: *Disk, selector: []const u8, why: *std.Io.Writer) Error!Plan {
    var skipped_buffer: [256]u8 = undefined;
    var skipped: std.Io.Writer = .fixed(&skipped_buffer);
    const vols = try volumes(gpa, d, &skipped);
    if (vols.len == 0) {
        why.writeAll("no partition with an ext2/3/4, btrfs, XFS, FAT or ISO 9660 filesystem") catch {};
        if (skipped.end > 0) why.print("; can't read {s}", .{skipped.buffered()}) catch {};
        return error.NoFilesystem;
    }
    try findSubvolumes(vols);
    const failed = if (planOn(gpa, vols, selector, skipped.buffered(), why)) |found| blk: {
        // (Whether a unified kernel image is for arm64 is known by now.)
        if (found.kernel.section != null or !try x86Kernel(found.kernel)) {
            var p = found;
            p.cmdline = try withMedium(gpa, d, p);
            return p;
        }
        break :blk error.Unsupported;
    } else |err| err;
    // Most disks to download are for PCs, whose programs can't run here: that's what to say then.
    if (failed == error.Missing or failed == error.OutOfMemory) return failed;
    const found = try x86(gpa, vols) orelse return failed;
    why.end = 0;
    why.print("this disk is for x86 PCs ({s} on {f}), and this machine is an arm64 one: it needs a disk for arm64 (aarch64)", .{ found.path, found.volume.name }) catch {};
    return error.Unsupported;
}

/// The command line of `p`, and for Debian's installer where its medium is: it looks on CD drives and
/// USB sticks only, and asks if there is none. These are its answers (its manual: "Using boot
/// parameters to answer questions"), before the `---` after which they'd be the installed system's.
fn withMedium(gpa: std.mem.Allocator, d: *const Disk, p: Plan) Error![]const u8 {
    if (p.kernel.volume.fs != .iso9660 or !std.mem.startsWith(u8, p.kernel.path, "/install")) return p.cmdline;
    if (try p.kernel.volume.find("/.disk/info") == null) return p.cmdline;
    const own = std.mem.indexOf(u8, p.cmdline, "---") orelse p.cmdline.len;
    return std.fmt.allocPrint(gpa, "cdrom-detect/load_media=false cdrom-detect/manual_config=true cdrom-detect/cdrom_module=none " ++
        "cdrom-detect/cdrom_device=/dev/vd{c} {s}{s}", .{ d.letter, p.cmdline[0..own], p.cmdline[own..] });
}

/// Whether a kernel file is an x86 one (Documentation/arch/x86/boot.rst: "HdrS" in its setup header).
fn x86Kernel(kernel: Located) Error!bool {
    var b: [4]u8 = undefined;
    if (kernel.size() < 0x202 + b.len) return false;
    try kernel.volume.read(kernel.file, 0x202, &b, b.len, false);
    return std.mem.eql(u8, &b, "HdrS");
}

const pc_loader = "/EFI/BOOT/BOOTX64.EFI";

/// The file that tells that the disk, which doesn't boot, is for x86 PCs: their EFI boot loader or a
/// kernel of theirs. Null if there is none, or arm64's boot loader too.
fn x86(gpa: std.mem.Allocator, vols: []Volume) Error!?Located {
    var missing = false;
    var found: ?Located = null;
    for (vols) |*v| {
        const here = x86On(gpa, v) catch |err| switch (err) {
            error.Missing => {
                missing = true;
                continue;
            },
            error.Corrupt, error.Unsupported, error.OutOfRange => continue,
            else => return err,
        };
        found = found orelse here;
        if (try has(v, gpa, removable_path)) return null;
    }
    return if (missing) error.Missing else found;
}

fn x86On(gpa: std.mem.Allocator, v: *Volume) Error!?Located {
    if (try v.find(pc_loader)) |f| return .{ .volume = v, .file = f, .path = pc_loader };
    for (kernel_dirs) |dir| for (try v.list(gpa, dir) orelse continue) |name| {
        if (kernels.kernel(name) == null) continue;
        const path = try std.mem.concat(gpa, u8, &.{ if (dir.len > 1) dir else "", "/", name });
        const k: Located = .{ .volume = v, .file = try v.find(path) orelse continue, .path = path };
        if (try x86Kernel(k)) return k;
    };
    return null;
}

/// `plan` for the disk's filesystems. `skipped`: what of it can't be read.
fn planOn(gpa: std.mem.Allocator, vols: []Volume, selector: []const u8, skipped: []const u8, why: *std.Io.Writer) Error!Plan {
    var other: ?[]const u8 = null;
    const found = try findConfig(gpa, vols, &other) orelse return planKernel(gpa, vols, selector, skipped, other, why);
    const index = bootcfg.select(found.config, selector) orelse {
        why.print("no entry \"{s}\" in {s} on {f}; there are:", .{ selector, found.path, found.volume.name }) catch {};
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
    var out: Plan = .{
        .kernel = kernel,
        .initrds = undefined,
        .cmdline = e.cmdline,
        .title = e.title,
        // (systemd-boot's menu may be in several places.)
        .config = if (e.dir.len > 0) e.dir else found.path,
        .volume = if (found.kind == .bls) try volumeOf(gpa, vols, e.device, found.volume) orelse found.volume else found.volume,
    };
    var initrds: std.ArrayList(Located) = .empty;
    var version = if (kernels.kernel(std.fs.path.basenamePosix(kernel.path))) |k| k.version else "";
    if (try readUki(kernel.volume, kernel.file)) |u| {
        if (!u.arm64) {
            why.print("entry \"{s}\" of {s}: {s} isn't for arm64", .{ e.title, found.path, kernel.path }) catch {};
            return error.Unsupported;
        }
        out.kernel.section = u.linux;
        if (u.initrd) |s| try initrds.append(gpa, .{ .volume = kernel.volume, .file = kernel.file, .path = kernel.path, .section = s });
        // (As the stub does: its own command line, unless it is given one.)
        if (e.cmdline.len == 0) out.cmdline = try sectionText(gpa, kernel.volume, kernel.file, u.cmdline, max_cmdline);
        const uname = try sectionText(gpa, kernel.volume, kernel.file, u.uname, 256);
        if (uname.len > 0) version = uname;
        if (uki.isEfi(kernel.path)) {
            out.config = kernel.path;
            out.volume = kernel.volume;
        }
    }
    for (e.initrds) |path| {
        try initrds.append(gpa, try locate(gpa, vols, found, e.device, path) orelse {
            why.print("entry \"{s}\" of {s}: no initrd {s}", .{ e.title, found.path, path }) catch {};
            return error.FileNotFound;
        });
    }
    out.initrds = initrds.items;
    // systemd finds its root filesystem by the partitions' types if the command line names none,
    // but only on the disk that UEFI says it was started from.
    if ((found.kind == .bls or found.kind == .removable) and !namesRoot(out.cmdline)) {
        if (try rootOf(gpa, vols, kernel.volume, version)) |root| if (initrds.items.len > 0 or root.name.lv == null) {
            const args = try rootCmdline(gpa, root, initrds.items.len > 0);
            out.cmdline = if (out.cmdline.len > 0) try std.mem.concat(gpa, u8, &.{ out.cmdline, " ", args }) else args;
            out.root = root;
        };
    }
    return out;
}

/// The kernel takes no more (arm64's COMMAND_LINE_SIZE).
const max_cmdline = 2048;

/// Whether a command line says where the root filesystem is, or that the initrd knows.
fn namesRoot(cmdline: []const u8) bool {
    var args = std.mem.tokenizeAny(u8, cmdline, " \t");
    while (args.next()) |arg| for ([_][]const u8{ "root=", "roothash=", "usrhash=", "mount.usr=", "boot=", "init=", "rdinit=" }) |name| {
        if (std.mem.startsWith(u8, arg, name)) return true;
    };
    return false;
}

// Without a configuration

/// btrfs subvolumes that installers put the root filesystem in, without making them the default
/// one: Ubuntu's (and Arch's), Fedora's and Debian's.
const root_subvolumes = [_][]const u8{ "@", "root", "@rootfs" };

/// Finds the root filesystem's subvolume on the btrfs volumes whose default one is the top level,
/// so that its /boot and /etc are found.
fn findSubvolumes(vols: []Volume) Error!void {
    var missing = false;
    for (vols) |*v| switch (v.fs) {
        .btrfs => |*f| {
            if (f.default.id != btrfs.fs_tree_objectid) continue;
            findSubvolume(v, f) catch |err| switch (err) {
                error.Missing => missing = true,
                error.Corrupt, error.Unsupported, error.OutOfRange => {},
                else => return err,
            };
        },
        else => {},
    };
    if (missing) return error.Missing;
}

fn findSubvolume(v: *Volume, f: *btrfs.Fs) Error!void {
    if (try f.lookup("/etc") != null) return;
    for (root_subvolumes) |name| {
        try f.setSubvol(name, null);
        if (try f.lookup("/etc") != null) {
            v.subvolume = name;
            return;
        }
        f.extra = null;
    }
}

const kernel_dirs = [_][]const u8{ "/boot", "/" };
/// Kernels looked at, at most.
const max_kernels = 64;

/// A kernel on the disk, and its initrd's path.
const Choice = struct { volume: *Volume, kernel: kernels.Kernel, path: []const u8, initrd: ?[]const u8 };

/// Whether `v` has a file or directory at `path`; no, if what is there can't be read.
fn has(v: *Volume, gpa: std.mem.Allocator, path: []const u8) Error!bool {
    if (v.find(path)) |f| {
        if (f != null) return true;
        return try v.list(gpa, path) != null;
    } else |err| switch (err) {
        error.Corrupt, error.Unsupported, error.OutOfRange => return false,
        else => return err,
    }
}

/// The kernels in `dir`. `other` gets the path of one that isn't an arm64 kernel.
fn kernelsIn(gpa: std.mem.Allocator, v: *Volume, dir: []const u8, out: *std.ArrayList(Choice), other: *?[]const u8) Error!void {
    const names = try v.list(gpa, dir) orelse return;
    const prefix = if (dir.len > 1) dir else "";
    var missing = false;
    for (names) |name| {
        const k = kernels.kernel(name) orelse continue;
        if (out.items.len == max_kernels) break;
        const path = try std.mem.concat(gpa, u8, &.{ prefix, "/", name });
        const file = try v.find(path) orelse continue;
        var head: [image.header_size]u8 = @splat(0);
        const n: usize = @intCast(@min(head.len, Volume.size(file)));
        v.read(file, 0, head[0..n], n, false) catch |err| switch (err) {
            error.Missing => {
                missing = true;
                continue;
            },
            else => return err,
        };
        _ = image.format(head[0..n]) catch {
            const u = readUki(v, file) catch |err| switch (err) {
                error.Missing => {
                    missing = true;
                    continue;
                },
                error.Corrupt => null,
                else => return err,
            };
            if (u == null or !u.?.arm64) {
                other.* = path;
                continue;
            }
        };
        const initrd = kernels.initrd(names, k.version);
        try out.append(gpa, .{ .volume = v, .kernel = k, .path = path, .initrd = if (initrd) |i| try std.mem.concat(gpa, u8, &.{ prefix, "/", i }) else null });
    }
    if (missing) return error.Missing;
}

/// The volume with the root filesystem for a kernel of `version` on `kernel`: one with its
/// modules, else the first that looks like one, the kernel's own before the others.
fn rootOf(gpa: std.mem.Allocator, vols: []Volume, kernel: *Volume, version: []const u8) Error!?*Volume {
    var order: std.ArrayList(*Volume) = .empty;
    try order.append(gpa, kernel);
    for (vols) |*v| if (v != kernel) try order.append(gpa, v);
    var first: ?*Volume = null;
    for (order.items) |v| {
        if (v.fs == .fat) continue;
        if (!try has(v, gpa, "/etc/fstab") and !try has(v, gpa, "/etc/os-release")) continue;
        if (first == null) first = v;
        for ([_][]const u8{ "/lib/modules/", "/usr/lib/modules/" }) |modules| {
            if (try has(v, gpa, try std.mem.concat(gpa, u8, &.{ modules, version }))) return v;
        }
    }
    return first;
}

/// The command line that mounts `v` as the root filesystem.
fn rootCmdline(gpa: std.mem.Allocator, v: *Volume, with_initrd: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (v.name.lv) |lv| {
        // (dracut wants to be told which volumes to activate.)
        try out.print(gpa, "root={s} rd.lvm.lv={s}/{s}", .{ try lvm.mapperPath(gpa, lv.vg, lv.name), lv.vg, lv.name });
    } else if (with_initrd) {
        try out.print(gpa, "root=UUID={s}", .{v.uuid});
    } else {
        // (The kernel alone doesn't know filesystems' UUIDs. Of a disk it is the first virtio one.)
        try out.appendSlice(gpa, "root=/dev/vda");
        if (v.name.number > 0) try out.print(gpa, "{d}", .{v.name.number});
    }
    try out.print(gpa, " rootfstype={s}", .{v.kind()});
    const root: kernels.Root = if (v.readAll(gpa, "/etc/fstab", 64 << 10)) |text| kernels.fstabRoot(text orelse "") else |err| switch (err) {
        error.Corrupt, error.Unsupported, error.OutOfRange => .{},
        else => return err,
    };
    if (v.fs == .btrfs) {
        if (root.subvol.len > 0) try out.print(gpa, " rootflags={s}", .{root.subvol}) else if (v.subvolume.len > 0) try out.print(gpa, " rootflags=subvol={s}", .{v.subvolume});
    }
    try out.appendSlice(gpa, if (root.listed) " ro" else " rw");
    return out.items;
}

/// Plans a boot without a configuration: of the kernels there are, the one `selector` picks (as
/// an entry whose title is its path), by default the newest.
fn planKernel(gpa: std.mem.Allocator, vols: []Volume, selector: []const u8, skipped: []const u8, not_usable: ?[]const u8, why: *std.Io.Writer) Error!Plan {
    var choices: std.ArrayList(Choice) = .empty;
    var other = not_usable;
    var missing = false;
    for (vols) |*v| for (kernel_dirs) |dir| kernelsIn(gpa, v, dir, &choices, &other) catch |err| switch (err) {
        error.Missing => missing = true,
        error.Corrupt, error.Unsupported, error.OutOfRange => {},
        else => return err,
    };
    if (missing) return error.Missing;
    if (choices.items.len == 0) {
        why.writeAll("no extlinux.conf, loader entries, unified kernel image or grub.cfg with an entry, and no arm64 kernel (vmlinuz*, Image*) in /boot or /, on ") catch {};
        for (vols, 0..) |v, i| why.print("{s}{f} ({s})", .{ if (i > 0) ", " else "", v.name, v.kind() }) catch {};
        if (other) |path| why.print("; {s} isn't one", .{path}) catch {};
        if (skipped.len > 0) why.print("; can't read {s}", .{skipped}) catch {};
        return error.NoBootConfig;
    }
    // A distribution's kernel that has no initrd (yet: its installation was cut off) wouldn't
    // find its root, so one with an initrd goes first.
    std.mem.sort(Choice, choices.items, {}, struct {
        fn lt(_: void, a: Choice, b: Choice) bool {
            if (a.kernel.rank == b.kernel.rank and (a.initrd == null) != (b.initrd == null)) return a.initrd != null;
            return kernels.before(a.kernel, b.kernel);
        }
    }.lt);
    const entries = try gpa.alloc(bootcfg.Entry, choices.items.len);
    for (choices.items, entries) |c, *e| e.* = .{ .title = c.path, .id = c.kernel.name };
    const index = bootcfg.select(.{ .entries = entries }, selector) orelse {
        why.print("no kernel \"{s}\", and there is no boot configuration; there are:", .{selector}) catch {};
        for (entries, 0..) |e, i| why.print(" {d} \"{s}\"", .{ i, e.title }) catch {};
        return error.NoEntry;
    };
    const c = choices.items[index];
    const root = try rootOf(gpa, vols, c.volume, c.kernel.version);
    // (An initrd may be a whole system; but not if there is something that may be the root.)
    if (root == null and (c.initrd == null or skipped.len > 0)) {
        why.print("no root filesystem for {s} on {f}: none has an /etc/fstab or /etc/os-release", .{ c.path, c.volume.name }) catch {};
        if (skipped.len > 0) why.print("; can't read {s}", .{skipped}) catch {};
        return error.NoBootConfig;
    }
    if (c.initrd == null and root.?.name.lv != null) {
        why.print("{s} on {f} has no initrd, which a root filesystem on an LVM volume ({f}) needs", .{ c.path, c.volume.name, root.?.name }) catch {};
        return error.NoBootConfig;
    }
    var initrds: std.ArrayList(Located) = .empty;
    if (c.initrd) |path| if (try c.volume.find(path)) |f| try initrds.append(gpa, .{ .volume = c.volume, .file = f, .path = path });
    const file = try c.volume.find(c.path) orelse return error.FileNotFound;
    return .{
        .kernel = .{ .volume = c.volume, .file = file, .path = c.path, .section = if (try readUki(c.volume, file)) |u| u.linux else null },
        .initrds = initrds.items,
        .cmdline = if (root) |r| try rootCmdline(gpa, r, initrds.items.len > 0) else "",
        .title = c.path,
        .config = null,
        .volume = c.volume,
        .root = root,
        .kernels = choices.items.len,
        .newest = index == 0,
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

test {
    _ = kernels;
    _ = uki;
    _ = iso9660;
}

test namesRoot {
    try std.testing.expect(namesRoot("quiet root=UUID=1 ro"));
    try std.testing.expect(namesRoot("roothash=ab"));
    try std.testing.expect(!namesRoot("rootfstype=ext4 rootflags=subvol=@ console=ttyAMA0"));
    try std.testing.expect(!namesRoot(""));
}

test rootSubvol {
    try std.testing.expectEqualStrings("root", rootSubvol("ro rootflags=subvol=root quiet").?.path.?);
    try std.testing.expectEqual(256, rootSubvol("rootflags=compress=zstd,subvolid=256").?.id.?);
    try std.testing.expectEqualStrings("@/.snapshots/1/snapshot", rootSubvol("rootflags=subvol=@/.snapshots/1/snapshot,ro").?.path.?);
    try std.testing.expectEqual(null, rootSubvol("root=/dev/vda2 ro"));
}

/// Where a filesystem is: "partition 1", "volume fedora/root" or "the disk".
pub const Name = struct {
    /// The partition's number (0: the whole disk, or a logical volume).
    number: u32 = 0,
    lv: ?struct { vg: []const u8, name: []const u8 } = null,

    pub fn format(n: Name, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (n.lv) |lv| return w.print("volume {s}/{s}", .{ lv.vg, lv.name });
        if (n.number == 0) return w.writeAll("the disk");
        return w.print("partition {d}", .{n.number});
    }
};
