//! What the direct loader boots from a disk without a boot configuration (one an installer left
//! that found no UEFI, or a bare root filesystem): which of a directory's files are kernels and
//! which is the newest, which initrd belongs to a kernel, and what /etc/fstab says about the root
//! filesystem. Only names and text: boot/loader.zig does the reading.
//!
//! - Kernels: `vmlinuz*` and `Image*`, by the version in the name (6.10 after 6.9, 6.12-rc1 before
//!   6.12). Names without a version (Alpine's vmlinuz-virt, Arch's Image) come after those with
//!   one, rescue and old kernels last.
//! - Initrds, for a kernel's version or flavour: initrd.img-<v> (Debian, Ubuntu), initramfs-<v>.img
//!   (Fedora, Arch), initrd-<v> (openSUSE), initramfs-<v> (Alpine); without one: initrd.img,
//!   initrd, initramfs.img, initramfs, and initramfs-linux.img (Arch Linux ARM's, next to Image).

const std = @import("std");
const versionOrder = @import("bootcfg.zig").versionOrder;

pub const Kernel = struct {
    /// The file's name.
    name: []const u8,
    /// What follows "vmlinuz-" or "Image-" (the compression's suffix cut), or "".
    version: []const u8,
    rank: enum { spare, unversioned, versioned },
};

/// The kernel a file called `name` is, or null if that isn't a kernel's name.
pub fn kernel(name: []const u8) ?Kernel {
    const rest = for ([_][]const u8{ "vmlinuz", "Image" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) break name[prefix.len..];
    } else return null;
    if (rest.len > 0 and rest[0] != '-' and rest[0] != '.') return null;
    // Files about a kernel.
    for ([_][]const u8{ ".hmac", ".sig", ".asc", ".sha256", ".sha512", ".p7s", ".p7b", "~" }) |s| {
        if (std.mem.endsWith(u8, rest, s)) return null;
    }
    var version = std.mem.trimStart(u8, rest, "-");
    for ([_][]const u8{ ".gz", ".zst", ".efi" }) |s| {
        if (std.mem.endsWith(u8, version, s)) version = version[0 .. version.len - s.len];
    }
    const spare = for ([_][]const u8{ "rescue", "fallback", ".old", ".bak", ".orig", ".rpmsave" }) |s| {
        if (std.mem.indexOf(u8, version, s) != null) break true;
    } else false;
    const versioned = version.len > 0 and std.ascii.isDigit(version[0]);
    return .{ .name = name, .version = version, .rank = if (spare) .spare else if (versioned) .versioned else .unversioned };
}

/// Whether kernel `a` goes before `b` (the newest first).
pub fn before(a: Kernel, b: Kernel) bool {
    if (a.rank != b.rank) return @intFromEnum(a.rank) > @intFromEnum(b.rank);
    if (a.rank == .unversioned) {
        // Arch's vmlinuz-linux before -linux-lts, Image before Image.gz.
        const o = std.mem.order(u8, a.version, b.version);
        return if (o != .eq) o == .lt else std.mem.lessThan(u8, a.name, b.name);
    }
    const o = order(a.version, b.version);
    return if (o != .eq) o == .gt else std.mem.lessThan(u8, a.name, b.name);
}

/// Compares kernel versions: the numbers, then a release after its candidates, then the rest.
fn order(a: []const u8, b: []const u8) std.math.Order {
    const x, const x_rest = numbers(a);
    const y, const y_rest = numbers(b);
    const o = versionOrder(x, y);
    if (o != .eq) return o;
    const rc = candidate(x_rest);
    if (rc != candidate(y_rest)) return if (rc) .lt else .gt;
    return versionOrder(x_rest, y_rest);
}

/// The dotted numbers a version starts with, and the rest.
fn numbers(v: []const u8) struct { []const u8, []const u8 } {
    var n: usize = 0;
    while (n < v.len and (std.ascii.isDigit(v[n]) or (v[n] == '.' and n + 1 < v.len and std.ascii.isDigit(v[n + 1])))) n += 1;
    return .{ v[0..n], v[n..] };
}

fn candidate(rest: []const u8) bool {
    return rest.len >= 3 and std.mem.indexOfScalar(u8, "-~._", rest[0]) != null and std.mem.startsWith(u8, rest[1..], "rc");
}

/// The initrd of a kernel of `version` among a directory's `names`, or null.
pub fn initrd(names: []const []const u8, version: []const u8) ?[]const u8 {
    const forms = [_]struct { []const u8, []const u8 }{ .{ "initrd.img", "" }, .{ "initramfs", ".img" }, .{ "initrd", "" }, .{ "initramfs", "" }, .{ "initrd", ".img" } };
    for (forms) |f| for (names) |name| {
        if (!std.mem.startsWith(u8, name, f[0]) or !std.mem.endsWith(u8, name, f[1]) or name.len < f[0].len + f[1].len) continue;
        const middle = name[f[0].len .. name.len - f[1].len];
        if (version.len == 0 and middle.len == 0) return name;
        if (version.len > 0 and middle.len > 0 and middle[0] == '-' and std.mem.eql(u8, middle[1..], version)) return name;
    };
    if (version.len == 0) return initrd(names, "linux");
    return null;
}

/// The root filesystem's line in an /etc/fstab.
pub const Root = struct {
    /// It is mounted read-only first and checked, as the distributions do (false: there is no
    /// line, so nothing would mount it read-write later).
    listed: bool = false,
    /// btrfs: its subvolume (`subvol=<path>` or `subvolid=<n>`), or "".
    subvol: []const u8 = "",
};

pub fn fstabRoot(text: []const u8) Root {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const device = fields.next() orelse continue;
        if (device[0] == '#') continue;
        if (!std.mem.eql(u8, fields.next() orelse continue, "/")) continue;
        var root: Root = .{ .listed = true };
        _ = fields.next(); // the type
        var options = std.mem.tokenizeScalar(u8, fields.next() orelse "", ',');
        while (options.next()) |o| {
            // (A path with spaces or such is escaped, which the kernel's command line can't have.)
            if (std.mem.indexOfAny(u8, o, "\\\"") != null) continue;
            if (std.mem.startsWith(u8, o, "subvol=") or (std.mem.startsWith(u8, o, "subvolid=") and root.subvol.len == 0)) root.subvol = o;
        }
        return root;
    }
    return .{};
}

fn expectOrder(want: []const []const u8) !void {
    var list: [16]Kernel = undefined;
    for (want, 0..) |name, i| list[want.len - 1 - i] = kernel(name).?;
    std.mem.sort(Kernel, list[0..want.len], {}, struct {
        fn lt(_: void, a: Kernel, b: Kernel) bool {
            return before(a, b);
        }
    }.lt);
    for (want, list[0..want.len]) |name, k| try std.testing.expectEqualStrings(name, k.name);
}

test before {
    try expectOrder(&.{ "vmlinuz-6.10.0-1-arm64", "vmlinuz-6.9.12-1-arm64", "vmlinuz-6.9.7-1-arm64", "vmlinuz-6.1.0-32-arm64", "vmlinuz-6.1.0-9-arm64", "vmlinuz" });
    try expectOrder(&.{ "vmlinuz-6.11.4-301.fc41.aarch64", "vmlinuz-6.11.4-300.fc41.aarch64", "vmlinuz-0-rescue-6a7b8c9d" });
    try expectOrder(&.{ "Image-6.12.1", "Image-6.12", "Image-6.12-rc7", "Image-6.12.0.old" });
    try expectOrder(&.{ "Image", "Image.gz" });
    try expectOrder(&.{ "vmlinuz-linux", "vmlinuz-linux-lts", "vmlinuz.old" });
    try expectOrder(&.{ "vmlinuz-lts", "vmlinuz-virt" });
}

test kernel {
    for ([_][]const u8{ "vmlinuz-6.1.hmac", ".vmlinuz-6.1.hmac", "vmlinux-6.1", "Images", "config-6.1", "vmlinuz_x", "Image-6.1~", "initrd.img", "" }) |name| {
        try std.testing.expectEqual(null, kernel(name));
    }
    try std.testing.expectEqualStrings("6.4.0-150600.23-default", kernel("Image-6.4.0-150600.23-default").?.version);
    try std.testing.expectEqualStrings("6.1", kernel("vmlinuz-6.1.gz").?.version);
}

test initrd {
    const eql = std.testing.expectEqualStrings;
    try eql("initrd.img-6.1.0-32-arm64", initrd(&.{ "initrd.img-6.1.0-3-arm64", "initrd.img-6.1.0-32-arm64", "initrd.img" }, "6.1.0-32-arm64").?);
    try eql("initramfs-6.11.4-300.fc41.aarch64.img", initrd(&.{ "initramfs-6.11.4-300.fc41.aarch64kdump.img", "initramfs-6.11.4-300.fc41.aarch64.img" }, "6.11.4-300.fc41.aarch64").?);
    try eql("initrd-6.4.0-default", initrd(&.{ "initrd", "initrd-6.4.0-default" }, "6.4.0-default").?);
    try eql("initramfs-virt", initrd(&.{ "initramfs-lts", "initramfs-virt" }, "virt").?);
    try eql("initramfs-linux.img", initrd(&.{ "initramfs-linux-fallback.img", "initramfs-linux.img" }, "linux").?);
    try eql("initramfs-linux.img", initrd(&.{"initramfs-linux.img"}, "").?);
    try eql("initrd.img", initrd(&.{ "initrd.img-6.1", "initrd.img" }, "").?);
    try std.testing.expectEqual(null, initrd(&.{ "initrd.img-6.1", "initrd.img" }, "6.2"));
    try std.testing.expectEqual(null, initrd(&.{"initrd.img-6.1"}, ""));
}

test fstabRoot {
    const r = fstabRoot(
        \\# / was on /dev/vda1
        \\UUID=1234 /boot ext4 defaults 0 2
        \\UUID=5678 / btrfs compress=zstd:1,subvolid=256,subvol=/@ 0 0
        \\tmpfs / tmpfs defaults
    );
    try std.testing.expect(r.listed);
    try std.testing.expectEqualStrings("subvol=/@", r.subvol);
    try std.testing.expectEqualStrings("subvolid=256", fstabRoot("x / btrfs subvolid=256").subvol);
    try std.testing.expectEqualStrings("", fstabRoot("x / btrfs subvol=a\\040b").subvol);
    try std.testing.expect(fstabRoot("x /").listed);
    try std.testing.expectEqualStrings("subvol=@", fstabRoot("x\t/\t btrfs\tsubvol=@\t0\r\n").subvol);
    try std.testing.expect(!fstabRoot("").listed);
}
