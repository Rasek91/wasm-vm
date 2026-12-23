//! Which backing files `wasm-vm image --disk` reads. A qcow2 image names its backing file, and a
//! downloaded one can name any file of this computer (an ssh key, say), which would then be on the
//! guest's disk. So there is one rule for the whole chain: a backing file is a regular file in the
//! directory of the image that was given (or below it), or one the user named (--allow-backing).
//! Where a file is, its real path says, with symlinks followed: that of the file as opened, so
//! what was checked is what is read. The reader (qcow2.zig) knows none of this.

const std = @import("std");
const Io = std.Io;

pub const Error = error{
    /// Outside the image's directory, and not named by the user.
    BackingOutside,
    /// A directory, a device or a pipe.
    BackingNotRegular,
    /// Not a file name but one of QEMU's block drivers: json:{...}, nbd://..., file:...
    BackingNotFile,
};

pub const Backing = struct {
    arena: std.heap.ArenaAllocator,
    /// The image given: its directory is the one backing files may be in.
    image: []const u8,
    /// The files the user named, compared by their real paths.
    allow: []const []const u8,
    /// The backing file last asked for (its real path once it's known): what an error is about.
    last: ?[]const u8 = null,

    pub const Opened = struct {
        file: Io.File,
        /// Its path as the chain gives it (the next name down the chain is relative to it).
        path: []const u8,
    };

    pub fn init(gpa: std.mem.Allocator, image: []const u8, allow: []const []const u8) Backing {
        return .{ .arena = .init(gpa), .image = image, .allow = allow };
    }

    pub fn deinit(b: *Backing) void {
        b.arena.deinit();
    }

    /// Opens `name`, the backing file the image at `from` names: relative to `from`'s directory,
    /// and `from`, like the image and the allowed files, relative to `dir`.
    pub fn open(b: *Backing, io: Io, dir: Io.Dir, from: []const u8, name: []const u8) !Opened {
        const arena = b.arena.allocator();
        b.last = try arena.dupe(u8, name);
        const absolute = std.fs.path.isAbsolute(name);
        if (!absolute and hasProtocol(name)) return error.BackingNotFile;
        const path = if (absolute) b.last.? else try std.fs.path.join(arena, &.{ directory(from), name });
        b.last = path;
        // Before the open, which would wait for a pipe's writer.
        if ((try dir.statFile(io, path, .{})).kind != .file) return error.BackingNotRegular;
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.BackingNotRegular;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const real = try arena.dupe(u8, buffer[0..try file.realPath(io, &buffer)]);
        b.last = real;
        if (!isBelow(real, try dir.realPathFileAlloc(io, directory(b.image), arena))) {
            for (b.allow) |allowed| {
                const n = dir.realPathFile(io, allowed, &buffer) catch continue;
                if (std.mem.eql(u8, buffer[0..n], real)) break;
            } else return error.BackingOutside;
        }
        return .{ .file = file, .path = path };
    }
};

fn directory(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

/// As QEMU tells a driver from a file: a colon before any slash (a file with one is ./a:b).
fn hasProtocol(name: []const u8) bool {
    const at = std.mem.findAny(u8, name, ":/") orelse return false;
    return name[at] == ':';
}

fn isBelow(path: []const u8, dir: []const u8) bool {
    if (path.len <= dir.len or !std.mem.startsWith(u8, path, dir)) return false;
    return std.fs.path.isSep(dir[dir.len - 1]) or std.fs.path.isSep(path[dir.len]);
}

test isBelow {
    try std.testing.expect(isBelow("/a/b", "/a"));
    try std.testing.expect(isBelow("/a/b/c", "/a"));
    try std.testing.expect(isBelow("/a", "/"));
    try std.testing.expect(!isBelow("/ab/c", "/a"));
    try std.testing.expect(!isBelow("/a", "/a"));
    try std.testing.expect(!isBelow("/b", "/a"));
}

test hasProtocol {
    for ([_][]const u8{ "json:{\"driver\":\"file\"}", "file:/etc/passwd", "nbd://h/x", "fat:rw:/home" }) |name| {
        try std.testing.expect(hasProtocol(name));
    }
    for ([_][]const u8{ "base.raw", "./a:b", "sub/a:b", "../a" }) |name| try std.testing.expect(!hasProtocol(name));
}
