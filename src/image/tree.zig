//! A file tree to put on a disk image: directories, regular files (their contents in memory or in
//! a host file), symlinks, device nodes, FIFOs and sockets, with permissions, owners and times.
//! Hard links are entries that share a node. `fromDir` reads one from a host directory; the OCI
//! builder (image/oci.zig) fills one from image layers.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;

pub const Kind = enum { file, dir, symlink, char, block, fifo, socket };

pub const Data = union(enum) {
    bytes: []const u8,
    /// A host file (relative to the working directory, or absolute) of `Node.size` bytes.
    path: []const u8,
    /// `Node.size` bytes at `offset` in a host file (a file in an uncompressed tar archive).
    range: struct { path: []const u8, offset: u64 },
};

/// Opens the host file of `Data.path` or `Data.range`. Freestanding code (the page's OCI pull,
/// in wasm) has no files: its trees keep their data in memory (`Data.bytes`), or in files that
/// `reader` reads (`readAt`).
pub fn openFile(io: Io, path: []const u8) Io.File.OpenError!Io.File {
    if (builtin.os.tag == .freestanding) return error.FileNotFound;
    return Io.Dir.cwd().openFile(io, path, .{});
}

/// Files that aren't the host's: what `Data.path` and `Data.range` name is read by `read` instead
/// (synchronously: the page's OCI pull reads OPFS files through JS, see src/ocipull/). Null (the
/// host tools): the host's files.
pub const Reader = struct {
    ctx: *anyopaque,
    /// Up to `dst.len` bytes of `path` at `offset` (fewer only at its end).
    read: *const fn (ctx: *anyopaque, path: []const u8, offset: u64, dst: []u8) error{InputOutput}!usize,
};
pub var reader: ?Reader = null;

/// Up to `dst.len` bytes of the file `path` at `offset` (fewer only at its end): `reader`'s, else
/// the host's.
pub fn readAt(io: Io, path: []const u8, offset: u64, dst: []u8) (Io.File.OpenError || Io.File.ReadPositionalError)!usize {
    if (reader) |r| return r.read(r.ctx, path, offset, dst);
    const f = try openFile(io, path);
    defer f.close(io);
    return f.readPositionalAll(io, dst, offset);
}

pub const Node = struct {
    kind: Kind,
    /// Permission bits, with setuid, setgid and sticky (07777).
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    /// Seconds since the epoch.
    mtime: i64 = 0,
    /// Regular files.
    size: u64 = 0,
    data: Data = .{ .bytes = "" },
    /// Symlinks.
    target: []const u8 = "",
    /// Device nodes.
    major: u32 = 0,
    minor: u32 = 0,
    /// Directories, kept sorted by name.
    children: std.ArrayList(Entry) = .empty,
    /// The writer's: inode number (0: not assigned yet) and entries referring to the node.
    ino: u32 = 0,
    links: u32 = 0,

    pub fn find(n: *const Node, name: []const u8) ?*Node {
        const i = n.index(name) orelse return null;
        return n.children.items[i].node;
    }

    fn index(n: *const Node, name: []const u8) ?usize {
        for (n.children.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return i;
        }
        return null;
    }
};

pub const Entry = struct {
    name: []const u8,
    node: *Node,
};

pub const Error = error{ OutOfMemory, NotADirectory, BadName };

pub const Tree = struct {
    arena: std.mem.Allocator,
    root: *Node,

    /// An empty tree (a root directory, 0755) whose nodes and names live in `arena`.
    pub fn init(arena: std.mem.Allocator) Error!Tree {
        const root = try arena.create(Node);
        root.* = .{ .kind = .dir, .mode = 0o755 };
        return .{ .arena = arena, .root = root };
    }

    pub fn node(t: *Tree, n: Node) Error!*Node {
        const p = try t.arena.create(Node);
        p.* = n;
        return p;
    }

    /// Puts `child` into `dir` as `name`, replacing an entry of that name.
    pub fn put(t: *Tree, dir: *Node, name: []const u8, child: *Node) Error!void {
        if (dir.kind != .dir) return error.NotADirectory;
        if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, '/') != null or
            std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadName;
        if (dir.index(name)) |i| {
            dir.children.items[i].node = child;
            return;
        }
        const owned = try t.arena.dupe(u8, name);
        const at = for (dir.children.items, 0..) |e, i| {
            if (std.mem.order(u8, e.name, name) == .gt) break i;
        } else dir.children.items.len;
        try dir.children.insert(t.arena, at, .{ .name = owned, .node = child });
    }

    /// Removes the entry `name` from `dir`, if there is one.
    pub fn remove(_: *Tree, dir: *Node, name: []const u8) void {
        const i = dir.index(name) orelse return;
        _ = dir.children.orderedRemove(i);
    }

    /// The node at `path` (relative to the root, `/`-separated), if any.
    pub fn lookup(t: *const Tree, path: []const u8) ?*Node {
        var n = t.root;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (n.kind != .dir) return null;
            n = n.find(name) orelse return null;
        }
        return n;
    }

    /// The directory at `path`, created (0755, root's) with its parents if missing.
    pub fn mkdirs(t: *Tree, path: []const u8) Error!*Node {
        var n = t.root;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (n.find(name)) |c| {
                if (c.kind != .dir) return error.NotADirectory;
                n = c;
                continue;
            }
            const d = try t.node(.{ .kind = .dir, .mode = 0o755 });
            try t.put(n, name, d);
            n = d;
        }
        return n;
    }

    /// Adds a regular file with these contents at `path` (its directory must exist).
    pub fn addFile(t: *Tree, path: []const u8, bytes: []const u8, mode: u16) Error!*Node {
        const dir = t.lookup(std.fs.path.dirname(path) orelse "") orelse return error.NotADirectory;
        const f = try t.node(.{ .kind = .file, .mode = mode, .size = bytes.len, .data = .{ .bytes = bytes } });
        try t.put(dir, std.fs.path.basename(path), f);
        return f;
    }
};

pub const DirOptions = struct {
    /// Every node's owner (null: the host's).
    uid: ?u32 = 0,
    gid: ?u32 = 0,
};

pub const ReadError = Error || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.ReadFileAllocError ||
    error{ StatFailed, ReadLinkFailed, NameTooLong, ChmodFailed };

/// Reads the host directory `path` into `t.root` (the root takes the directory's mode and time).
/// File contents stay on the host (`Data.path`) and are read when the image is written, but for
/// files their owner, the user running this, may not read (see `readOwnUnreadable`).
pub fn fromDir(t: *Tree, io: Io, path: []const u8, options: DirOptions) ReadError!void {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const st = try statAt(dir, ".");
    setAttributes(t.root, st, options);
    var links: std.AutoHashMapUnmanaged(u64, *Node) = .empty;
    try readDir(t, io, dir, path, t.root, options, &links);
}

fn readDir(
    t: *Tree,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    into: *Node,
    options: DirOptions,
    links: *std.AutoHashMapUnmanaged(u64, *Node),
) ReadError!void {
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const name = try t.arena.dupe(u8, e.name);
        const full = try std.fs.path.join(t.arena, &.{ path, name });
        const st = try statAt(dir, name);
        const fmt = st.mode & linux.S.IFMT;
        const kind: Kind = switch (fmt) {
            linux.S.IFREG => .file,
            linux.S.IFDIR => .dir,
            linux.S.IFLNK => .symlink,
            linux.S.IFCHR => .char,
            linux.S.IFBLK => .block,
            linux.S.IFIFO => .fifo,
            linux.S.IFSOCK => .socket,
            else => continue,
        };
        // Hard links: one node for all the names of a host inode.
        if (kind != .dir and st.nlink > 1) {
            if (links.get(st.ino)) |n| {
                try t.put(into, name, n);
                continue;
            }
        }
        const n = try t.node(.{ .kind = kind, .mode = 0 });
        setAttributes(n, st, options);
        switch (kind) {
            .file => {
                n.size = st.size;
                n.data = .{ .path = full };
                if (st.mode & 0o400 == 0 and st.uid == linux.geteuid()) {
                    if (try readOwnUnreadable(t.arena, io, dir, name, st.mode)) |bytes| {
                        n.size = bytes.len;
                        n.data = .{ .bytes = bytes };
                    }
                }
            },
            .symlink => {
                var buffer: [4096]u8 = undefined;
                const len = dir.readLink(io, name, &buffer) catch return error.ReadLinkFailed;
                n.target = try t.arena.dupe(u8, buffer[0..len]);
            },
            .char, .block => {
                n.major = st.rdev_major;
                n.minor = st.rdev_minor;
            },
            else => {},
        }
        if (kind != .dir and st.nlink > 1) try links.put(t.arena, st.ino, n);
        try t.put(into, name, n);
        if (kind == .dir) {
            var sub = try dir.openDir(io, name, .{ .iterate = true });
            defer sub.close(io);
            try readDir(t, io, sub, full, n, options, links);
        }
    }
}

/// The contents of a file of ours that we may not read (no u+r: busybox-suid's bin/bbsuid is
/// 4111), read through a moment of u+r, after which the file has its own mode again; the node
/// keeps that mode too. Null: the file can be read as it is (root may read any file).
fn readOwnUnreadable(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, mode: u32) ReadError!?[]u8 {
    if (dir.openFile(io, name, .{})) |f| {
        f.close(io);
        return null;
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => |e| return e,
    }
    try chmodAt(dir, name, (mode & 0o7777) | 0o400);
    const bytes = dir.readFileAlloc(io, name, arena, .unlimited);
    try chmodAt(dir, name, mode & 0o7777);
    return try bytes;
}

fn chmodAt(dir: Io.Dir, name: []const u8, mode: u32) error{ ChmodFailed, NameTooLong }!void {
    var buffer: [std.fs.max_name_bytes + 1]u8 = undefined;
    if (linux.errno(linux.fchmodat(dir.handle, try zeroTerminated(&buffer, name), mode)) != .SUCCESS) return error.ChmodFailed;
}

fn zeroTerminated(buffer: *[std.fs.max_name_bytes + 1]u8, name: []const u8) error{NameTooLong}![:0]const u8 {
    if (name.len >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = 0;
    return buffer[0..name.len :0];
}

fn setAttributes(n: *Node, st: linux.Statx, options: DirOptions) void {
    n.mode = @intCast(st.mode & 0o7777);
    n.uid = options.uid orelse st.uid;
    n.gid = options.gid orelse st.gid;
    n.mtime = st.mtime.sec;
}

fn statAt(dir: Io.Dir, name: []const u8) error{ StatFailed, NameTooLong }!linux.Statx {
    var buffer: [std.fs.max_name_bytes + 1]u8 = undefined;
    var st: linux.Statx = undefined;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .GID = true, .INO = true, .SIZE = true, .MTIME = true };
    const rc = linux.statx(dir.handle, try zeroTerminated(&buffer, name), linux.AT.SYMLINK_NOFOLLOW, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
    return st;
}

test Tree {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var t = try Tree.init(arena_state.allocator());
    const etc = try t.mkdirs("etc/init.d");
    _ = try t.addFile("etc/hostname", "vm\n", 0o644);
    try std.testing.expectEqual(etc, t.lookup("/etc/init.d/"));
    try std.testing.expectEqual(3, t.lookup("etc/hostname").?.size);
    _ = try t.addFile("etc/a", "", 0o644);
    // Sorted by name; replacing keeps one entry.
    const names = t.lookup("etc").?.children.items;
    try std.testing.expectEqualStrings("a", names[0].name);
    try std.testing.expectEqualStrings("init.d", names[2].name);
    _ = try t.addFile("etc/a", "x", 0o600);
    try std.testing.expectEqual(3, t.lookup("etc").?.children.items.len);
    try std.testing.expectEqual(1, t.lookup("etc/a").?.size);
    t.remove(t.lookup("etc").?, "a");
    try std.testing.expectEqual(null, t.lookup("etc/a"));
    try std.testing.expectError(error.NotADirectory, t.mkdirs("etc/hostname/x"));
    try std.testing.expectError(error.BadName, t.put(t.root, "..", etc));
}

test "fromDir: a file its owner may not read keeps its mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/bin/bbsuid", .data = "suid\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/bin/sh", .data = "sh\n" });
    try chmodAt(tmp.dir, "root/bin/bbsuid", 0o4111);
    const root = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/root", .{tmp.sub_path});
    defer std.testing.allocator.free(root);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var t = try Tree.init(arena_state.allocator());
    try fromDir(&t, io, root, .{});
    const suid = t.lookup("bin/bbsuid").?;
    try std.testing.expectEqual(0o4111, suid.mode);
    try std.testing.expectEqual(5, suid.size);
    // Read now, through a moment of u+r (or as it is, by root: then when the image is written).
    switch (suid.data) {
        .bytes => |b| try std.testing.expectEqualStrings("suid\n", b),
        .path => try std.testing.expectEqual(0, linux.geteuid()),
        .range => return error.TestUnexpectedResult,
    }
    // A readable file stays on the host.
    try std.testing.expect(t.lookup("bin/sh").?.data == .path);
    // The host file has its own mode again.
    var bin = try tmp.dir.openDir(io, "root/bin", .{});
    defer bin.close(io);
    try std.testing.expectEqual(0o104111, (try statAt(bin, "bbsuid")).mode);
}
