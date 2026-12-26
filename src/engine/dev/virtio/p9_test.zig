//! The 9P2000.L server (p9.zig) against an in-memory directory that carries out its operations the
//! way web/share.js does on OPFS, driven by requests encoded as Linux's v9fs sends them.

const std = @import("std");
const p9 = @import("p9.zig");
const T = p9.T;
const E = p9.E;
const Kind = p9.Kind;

/// The host's directory: every path ("" the root) and what is there.
const Fake = struct {
    gpa: std.mem.Allocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    ops: u32 = 0,
    closes: u32 = 0,
    forgets: u32 = 0,
    /// Extended attributes by "<path>\x00<name>", and the values kept for xattr fids.
    xattrs: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    values: std.AutoArrayHashMapUnmanaged(u32, Value) = .empty,

    const Value = struct {
        bytes: std.ArrayList(u8) = .empty,
        /// Being written: the attribute's key, the size announced.
        key: ?[]u8 = null,
        size: usize = 0,
    };

    const Entry = struct {
        kind: Kind,
        data: std.ArrayList(u8) = .empty,
        // What share.js keeps in its metadata file (symbolic links' targets are their data).
        mode: u32 = 0,
        uid: u32 = 0,
        gid: u32 = 0,
        rdev: u64 = 0,
        mtime: p9.Time = .{ .sec = 1_700_000_000, .nsec = 123_500_000 },
        atime: ?p9.Time = null,
        /// Another name of the file at this path (a hard link).
        link_of: ?[]u8 = null,
    };

    fn init(gpa: std.mem.Allocator) !Fake {
        var f: Fake = .{ .gpa = gpa };
        try f.entries.put(gpa, try gpa.dupe(u8, ""), .{ .kind = .dir });
        return f;
    }

    fn deinit(f: *Fake) void {
        var it = f.entries.iterator();
        while (it.next()) |e| {
            f.gpa.free(e.key_ptr.*);
            e.value_ptr.data.deinit(f.gpa);
            if (e.value_ptr.link_of) |l| f.gpa.free(l);
        }
        f.entries.deinit(f.gpa);
        for (f.xattrs.keys(), f.xattrs.values()) |k, v| {
            f.gpa.free(k);
            f.gpa.free(v);
        }
        f.xattrs.deinit(f.gpa);
        for (f.values.values()) |*v| f.dropValue(v);
        f.values.deinit(f.gpa);
    }

    fn dropValue(f: *Fake, v: *Value) void {
        v.bytes.deinit(f.gpa);
        if (v.key) |k| f.gpa.free(k);
    }

    /// Keeps `v` for xattr fid `fid` (replacing what it had).
    fn keep(f: *Fake, fid: u32, v: Value) !void {
        const gop = try f.values.getOrPut(f.gpa, fid);
        if (gop.found_existing) f.dropValue(gop.value_ptr);
        gop.value_ptr.* = v;
    }

    fn xattrKey(f: *Fake, path: []const u8, name: []const u8) ![]u8 {
        return std.mem.concat(f.gpa, u8, &.{ f.primary(path), "\x00", name });
    }

    /// The path holding the data of the file at `path` (itself unless it's another name).
    fn primary(f: *Fake, path: []const u8) []const u8 {
        const e = f.entries.getPtr(path) orelse return path;
        return e.link_of orelse path;
    }

    fn add(f: *Fake, path: []const u8, kind: Kind, data: []const u8) !void {
        var e: Entry = .{ .kind = kind };
        try e.data.appendSlice(f.gpa, data);
        try f.entries.put(f.gpa, try f.gpa.dupe(u8, path), e);
    }

    fn get(f: *Fake, path: []const u8) ?*Entry {
        return f.entries.getPtr(f.primary(path));
    }

    fn drop(f: *Fake, path: []const u8) void {
        var kv = f.entries.fetchOrderedRemove(path).?;
        f.gpa.free(kv.key);
        kv.value.data.deinit(f.gpa);
        if (kv.value.link_of) |l| f.gpa.free(l);
    }

    /// The names of the file at `path`.
    fn linkCount(f: *Fake, path: []const u8) u32 {
        const p = f.primary(path);
        var n: u32 = 0;
        for (f.entries.keys(), f.entries.values()) |k, e| {
            if (std.mem.eql(u8, k, p) or (e.link_of != null and std.mem.eql(u8, e.link_of.?, p))) n += 1;
        }
        return n;
    }

    fn parentOf(path: []const u8) []const u8 {
        return path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
    }

    fn nameOf(path: []const u8) []const u8 {
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
        return path[slash + 1 ..];
    }

    fn children(f: *Fake, dir: []const u8, out: *std.ArrayList([]const u8)) !void {
        for (f.entries.keys()) |k| {
            if (k.len == 0 or !std.mem.eql(u8, parentOf(k), dir)) continue;
            try out.append(f.gpa, k);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
    }

    fn attr(e: *const Entry) p9.Attr {
        return .{ .kind = e.kind, .mode = e.mode, .uid = e.uid, .gid = e.gid, .rdev = e.rdev, .size = e.data.items.len, .atime = e.atime orelse e.mtime, .mtime = e.mtime, .ctime = e.mtime };
    }

    /// A new entry at `op.path` (EEXIST if there is one).
    fn make(f: *Fake, op: *p9.Op, kind: Kind, data: []const u8) !u32 {
        if (f.get(op.path) != null) return E.exist;
        const err = f.checkParent(op.path);
        if (err != 0) return err;
        try f.add(op.path, kind, data);
        const e = f.get(op.path).?;
        e.mode = op.mode;
        e.uid = op.uid;
        e.gid = op.gid;
        e.rdev = op.rdev;
        op.attrs[0] = attr(e);
        return 0;
    }

    /// A parent that exists and is a directory, else the errno.
    fn checkParent(f: *Fake, path: []const u8) u32 {
        const parent = f.get(parentOf(path)) orelse return E.noent;
        return if (parent.kind == .dir) 0 else E.notdir;
    }

    fn exec(f: *Fake, op: *p9.Op) void {
        f.ops += 1;
        op.err = f.run(op) catch E.io;
    }

    fn run(f: *Fake, op: *p9.Op) !u32 {
        switch (op.kind) {
            .forget => f.forgets += 1,
            .close => f.closes += 1,
            .fsync => {},
            .stat => {
                op.attrs[0] = attr(f.get(op.path) orelse return E.noent);
                const n = f.linkCount(op.path);
                if (n > 1) {
                    op.attrs[0].nlink = n;
                    op.attrs[0].ino = p9.pathHash(f.primary(op.path));
                }
            },
            .walk => {
                var path: std.ArrayList(u8) = .empty;
                defer path.deinit(f.gpa);
                try path.appendSlice(f.gpa, op.path);
                var it = std.mem.splitScalar(u8, op.path2, '/');
                while (it.next()) |name| {
                    if (std.mem.eql(u8, name, "..")) {
                        path.shrinkRetainingCapacity(parentOf(path.items).len);
                    } else if (!std.mem.eql(u8, name, ".")) {
                        if (f.get(path.items).?.kind != .dir) return E.notdir;
                        if (path.items.len > 0) try path.append(f.gpa, '/');
                        try path.appendSlice(f.gpa, name);
                    }
                    const e = f.get(path.items) orelse return E.noent;
                    op.attrs[op.n] = attr(e);
                    if (f.linkCount(path.items) > 1) op.attrs[op.n].ino = p9.pathHash(f.primary(path.items));
                    op.n += 1;
                }
            },
            .read => {
                const e = f.get(op.path) orelse return E.noent;
                const data = e.data.items;
                if (op.offset >= data.len) return 0;
                const n = @min(op.count, data.len - op.offset);
                @memcpy(op.out[0..n], data[@intCast(op.offset)..][0..n]);
                op.n = @intCast(n);
            },
            .write => {
                const e = f.get(op.path) orelse return E.noent;
                const end: usize = @intCast(op.offset + op.in.len);
                if (e.data.items.len < end) try e.data.appendNTimes(f.gpa, 0, end - e.data.items.len);
                @memcpy(e.data.items[@intCast(op.offset)..end], op.in);
                op.n = @intCast(op.in.len);
            },
            .truncate => {
                const e = f.get(op.path) orelse return E.noent;
                const size: usize = @intCast(op.offset);
                if (size < e.data.items.len) e.data.shrinkRetainingCapacity(size) else try e.data.appendNTimes(f.gpa, 0, size - e.data.items.len);
            },
            .readdir => {
                const e = f.get(op.path) orelse return E.noent;
                if (e.kind != .dir) return E.notdir;
                var names: std.ArrayList([]const u8) = .empty;
                defer names.deinit(f.gpa);
                try f.children(op.path, &names);
                var at: usize = 0;
                var budget: usize = op.count;
                for (names.items[@min(op.offset, names.items.len)..]) |k| {
                    const name = nameOf(k);
                    if (24 + name.len > budget) break;
                    budget -= 24 + name.len;
                    op.out[at] = @intCast(@intFromEnum(f.get(k).?.kind));
                    op.out[at + 1] = @intCast(name.len);
                    @memcpy(op.out[at + 2 ..][0..name.len], name);
                    at += 2 + name.len;
                    op.n += 1;
                }
            },
            .create => {
                if (f.get(op.path)) |e| {
                    if (e.kind == .dir) return E.isdir;
                    if (op.flags & p9.Op.create_excl != 0) return E.exist;
                    if (op.flags & p9.Op.create_trunc != 0) e.data.clearRetainingCapacity();
                } else {
                    return f.make(op, .file, "");
                }
                op.attrs[0] = attr(f.get(op.path).?);
            },
            .mkdir => return f.make(op, .dir, ""),
            .symlink => return f.make(op, .symlink, op.path2),
            .mknod => return f.make(op, if (op.mode & 0o170000 == 0o100000) .file else .special, ""),
            .readlink => {
                const e = f.get(op.path) orelse return E.noent;
                if (e.kind != .symlink) return E.inval;
                const n = @min(op.count, e.data.items.len);
                @memcpy(op.out[0..n], e.data.items[0..n]);
                op.n = @intCast(n);
            },
            .setattr => {
                const e = f.get(op.path) orelse return E.noent;
                if (op.valid & p9.setattr_size != 0) {
                    const size: usize = @intCast(op.offset);
                    if (size < e.data.items.len) e.data.shrinkRetainingCapacity(size) else try e.data.appendNTimes(f.gpa, 0, size - e.data.items.len);
                }
                if (op.valid & p9.setattr_mode != 0) e.mode = op.mode;
                if (op.valid & p9.setattr_uid != 0) e.uid = op.uid;
                if (op.valid & p9.setattr_gid != 0) e.gid = op.gid;
                if (op.valid & p9.setattr_mtime != 0) e.mtime = if (op.valid & p9.setattr_mtime_set != 0) op.mtime else .{ .sec = 1_800_000_000 };
                if (op.valid & p9.setattr_atime != 0) e.atime = if (op.valid & p9.setattr_atime_set != 0) op.atime else .{ .sec = 1_800_000_000 };
            },
            .remove => {
                const e = f.get(op.path) orelse return E.noent;
                const dir = op.flags & p9.Op.remove_dir != 0;
                if (dir and e.kind != .dir) return E.notdir;
                if (!dir and e.kind == .dir) return E.isdir;
                var names: std.ArrayList([]const u8) = .empty;
                defer names.deinit(f.gpa);
                try f.children(op.path, &names);
                if (names.items.len > 0) return E.notempty;
                f.drop(op.path);
            },
            .rename => {
                const src = f.get(op.path) orelse return E.noent;
                const err = f.checkParent(op.path2);
                if (err != 0) return err;
                if (f.get(op.path2)) |dst| {
                    if (dst.kind == .dir and src.kind != .dir) return E.isdir;
                    if (dst.kind != .dir and src.kind == .dir) return E.notdir;
                    var names: std.ArrayList([]const u8) = .empty;
                    defer names.deinit(f.gpa);
                    try f.children(op.path2, &names);
                    if (names.items.len > 0) return E.notempty;
                    f.drop(op.path2);
                }
                // The entry and everything below it.
                var moved: std.ArrayList([]const u8) = .empty;
                defer moved.deinit(f.gpa);
                for (f.entries.keys()) |k| {
                    if (std.mem.eql(u8, k, op.path) or (std.mem.startsWith(u8, k, op.path) and k.len > op.path.len and k[op.path.len] == '/'))
                        try moved.append(f.gpa, k);
                }
                for (moved.items) |k| {
                    const kv = f.entries.fetchOrderedRemove(k).?;
                    const new = try std.mem.concat(f.gpa, u8, &.{ op.path2, kv.key[op.path.len..] });
                    f.gpa.free(kv.key);
                    try f.entries.put(f.gpa, new, kv.value);
                }
            },
            .statfs => {
                op.total = 1 << 30;
                op.free = 1 << 29;
            },
            .link => {
                const e = f.get(op.path) orelse return E.noent;
                if (e.kind == .dir) return E.perm;
                if (f.entries.getPtr(op.path2) != null) return E.exist;
                const err = f.checkParent(op.path2);
                if (err != 0) return err;
                try f.entries.put(f.gpa, try f.gpa.dupe(u8, op.path2), .{ .kind = e.kind, .link_of = try f.gpa.dupe(u8, f.primary(op.path)) });
            },
            .xattrwalk => {
                if (f.get(op.path) == null) return E.noent;
                var v: Value = .{};
                errdefer v.bytes.deinit(f.gpa);
                if (op.path2.len == 0) {
                    const prefix = try std.mem.concat(f.gpa, u8, &.{ f.primary(op.path), "\x00" });
                    defer f.gpa.free(prefix);
                    for (f.xattrs.keys()) |k| {
                        if (!std.mem.startsWith(u8, k, prefix)) continue;
                        try v.bytes.appendSlice(f.gpa, k[prefix.len..]);
                        try v.bytes.append(f.gpa, 0);
                    }
                } else {
                    const key = try f.xattrKey(op.path, op.path2);
                    defer f.gpa.free(key);
                    try v.bytes.appendSlice(f.gpa, f.xattrs.get(key) orelse return E.nodata);
                }
                op.n = @intCast(v.bytes.items.len);
                try f.keep(op.fid, v);
            },
            .xattrcreate => {
                if (f.get(op.path) == null) return E.noent;
                const key = try f.xattrKey(op.path, op.path2);
                const there = f.xattrs.contains(key);
                if ((op.flags & 1 != 0 and there) or (op.flags & 2 != 0 and !there)) {
                    f.gpa.free(key);
                    return if (there) E.exist else E.nodata;
                }
                errdefer f.gpa.free(key);
                try f.keep(op.fid, .{ .key = key, .size = @intCast(op.offset) });
            },
            .xattrread => {
                const v = f.values.getPtr(op.fid) orelse return E.badf;
                const data = v.bytes.items;
                if (op.offset >= data.len) return 0;
                const n = @min(op.count, data.len - op.offset);
                @memcpy(op.out[0..n], data[@intCast(op.offset)..][0..n]);
                op.n = @intCast(n);
            },
            .xattrwrite => {
                const v = f.values.getPtr(op.fid) orelse return E.badf;
                const end: usize = @intCast(op.offset + op.in.len);
                if (end > v.size) return E.nospc;
                if (v.bytes.items.len < end) try v.bytes.appendNTimes(f.gpa, 0, end - v.bytes.items.len);
                @memcpy(v.bytes.items[@intCast(op.offset)..end], op.in);
                op.n = @intCast(op.in.len);
            },
            .xattrclunk => {
                var kv = f.values.fetchSwapRemove(op.fid) orelse return E.badf;
                defer f.dropValue(&kv.value);
                const key = kv.value.key orelse return 0;
                if (kv.value.bytes.items.len != kv.value.size) return E.inval;
                if (f.xattrs.fetchSwapRemove(key)) |old| {
                    f.gpa.free(old.key);
                    f.gpa.free(old.value);
                }
                if (kv.value.size == 0) return 0;
                try f.xattrs.put(f.gpa, try f.gpa.dupe(u8, key), try f.gpa.dupe(u8, kv.value.bytes.items));
            },
        }
        return 0;
    }
};

/// The guest's side: encodes requests, runs them through the server (and the fake for the host's
/// part), decodes the replies.
const Client = struct {
    server: *p9.Server,
    fake: *Fake,
    req: []u8,
    reply: []u8,
    tag: u16 = 1,
    last: []const u8 = "",

    fn rpc(c: *Client, kind: u8, args: anytype) ![]const u8 {
        var w: p9.Writer = .{ .buf = c.req, .at = 7 };
        inline for (args) |a| {
            switch (@TypeOf(a)) {
                u8, u16, u32, u64 => try w.int(@TypeOf(a), a),
                []const u8 => try w.str(a),
                [][]const u8, []const []const u8 => {
                    try w.int(u16, @intCast(a.len));
                    for (a) |s| try w.str(s);
                },
                Raw => {
                    @memcpy(w.buf[w.at..][0..a.bytes.len], a.bytes);
                    w.at += a.bytes.len;
                },
                else => @compileError("unsupported argument " ++ @typeName(@TypeOf(a))),
            }
        }
        std.mem.writeInt(u32, c.req[0..4], @intCast(w.at), .little);
        c.req[4] = kind;
        c.tag +%= 1;
        std.mem.writeInt(u16, c.req[5..7], c.tag, .little);
        const req = c.req[0..w.at];
        const n = switch (c.server.handle(req, c.reply)) {
            .reply => |n| n,
            .host => |op| blk: {
                c.fake.exec(op);
                break :blk c.server.finish(req, c.reply);
            },
        };
        const out = c.reply[0..n];
        try std.testing.expectEqual(n, std.mem.readInt(u32, out[0..4], .little));
        try std.testing.expectEqual(c.tag, std.mem.readInt(u16, out[5..7], .little));
        c.last = out;
        return out;
    }

    /// Runs a request that must succeed; returns its reply's body.
    fn ok(c: *Client, kind: u8, args: anytype) !p9.Reader {
        const out = try c.rpc(kind, args);
        if (out[4] == T.lerror + 1) {
            std.debug.print("request {d}: Rlerror {d}\n", .{ kind, std.mem.readInt(u32, out[7..11], .little) });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(kind + 1, out[4]);
        return .{ .buf = out, .at = 7 };
    }

    /// Runs a request that must fail with `errno`.
    fn fails(c: *Client, errno: u32, kind: u8, args: anytype) !void {
        const out = try c.rpc(kind, args);
        try std.testing.expectEqual(T.lerror + 1, out[4]);
        try std.testing.expectEqual(errno, std.mem.readInt(u32, out[7..11], .little));
    }

    fn walk(c: *Client, fid: u32, newfid: u32, names: []const []const u8) !u16 {
        var r = try c.ok(T.walk, .{ fid, newfid, names });
        return r.int(u16);
    }

    fn qidPath(r: *p9.Reader) !u64 {
        _ = try r.int(u8);
        _ = try r.int(u32);
        return r.int(u64);
    }

    fn open(c: *Client, fid: u32, flags: u32) !void {
        _ = try c.ok(T.lopen, .{ fid, flags });
    }

    fn readAll(c: *Client, fid: u32, gpa: std.mem.Allocator, chunk: u32) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        while (true) {
            var r = try c.ok(T.read, .{ fid, @as(u64, out.items.len), chunk });
            const n = try r.int(u32);
            if (n == 0) break;
            try out.appendSlice(gpa, try r.bytes(n));
        }
        return out.toOwnedSlice(gpa);
    }

    fn size(c: *Client, fid: u32) !u64 {
        var r = try c.ok(T.getattr, .{ fid, @as(u64, 0x7ff) });
        _ = try r.int(u64); // valid
        _ = try r.bytes(13); // qid
        _ = try r.bytes(12); // mode, uid, gid
        _ = try r.int(u64); // nlink
        _ = try r.int(u64); // rdev
        return r.int(u64);
    }

    /// The names of a directory fid's entries (opened), read `count` bytes at a time.
    fn list(c: *Client, fid: u32, count: u32, gpa: std.mem.Allocator, names: *std.ArrayList(u8)) !void {
        var offset: u64 = 0;
        while (true) {
            var r = try c.ok(T.readdir, .{ fid, offset, count });
            const n = try r.int(u32);
            if (n == 0) break;
            const end = r.at + n;
            while (r.at < end) {
                _ = try r.bytes(13);
                offset = try r.int(u64);
                const kind = try r.int(u8);
                try names.appendSlice(gpa, try r.str());
                try names.append(gpa, if (kind == 4) '/' else ' ');
            }
        }
    }
};

const Raw = struct { bytes: []const u8 };

const Setup = struct {
    server: *p9.Server,
    fake: *Fake,
    client: Client,

    fn create(gpa: std.mem.Allocator) !Setup {
        const server = try gpa.create(p9.Server);
        server.init();
        const fake = try gpa.create(Fake);
        fake.* = try Fake.init(gpa);
        const req = try gpa.alloc(u8, p9.max_msize);
        const reply = try gpa.alloc(u8, p9.max_msize);
        return .{ .server = server, .fake = fake, .client = .{ .server = server, .fake = fake, .req = req, .reply = reply } };
    }

    fn destroy(s: *Setup, gpa: std.mem.Allocator) void {
        gpa.free(s.client.req);
        gpa.free(s.client.reply);
        s.fake.deinit();
        gpa.destroy(s.fake);
        gpa.destroy(s.server);
    }

    /// Tversion and Tattach as v9fs mounts: fid 0 is the root.
    fn mount(s: *Setup, msize: u32) !void {
        const c = &s.client;
        var r = try c.ok(T.version, .{ msize, @as([]const u8, "9P2000.L") });
        try std.testing.expectEqual(@min(msize, p9.max_msize), try r.int(u32));
        try std.testing.expectEqualStrings("9P2000.L", try r.str());
        r = try c.ok(T.attach, .{ @as(u32, 0), @as(u32, std.math.maxInt(u32)), @as([]const u8, "root"), @as([]const u8, ""), @as(u32, 0) });
        try std.testing.expectEqual(0x80, try r.int(u8));
    }
};

fn s_(x: []const u8) []const u8 {
    return x;
}

test "mount, walk, getattr, read" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("hello.txt", .file, "hello, world\n");
    try t.fake.add("sub", .dir, "");
    try t.fake.add("sub/deep", .dir, "");
    try t.fake.add("sub/deep/f", .file, "deep file");
    try t.mount(128 << 10);
    try std.testing.expectEqual(1, t.fake.forgets);
    const c = &t.client;

    // Unknown versions are refused, and the msize is capped.
    var r = try c.ok(T.version, .{ @as(u32, 1 << 24), s_("9P2000.u") });
    try std.testing.expectEqual(p9.max_msize, try r.int(u32));
    try std.testing.expectEqualStrings("unknown", try r.str());
    try t.mount(128 << 10);

    try std.testing.expectEqual(1, try c.walk(0, 1, &.{"hello.txt"}));
    try std.testing.expectEqual(13, try c.size(1));
    try c.open(1, 0);
    const data = try c.readAll(1, gpa, 5);
    defer gpa.free(data);
    try std.testing.expectEqualStrings("hello, world\n", data);
    try c.fails(E.notdir, T.walk, .{ @as(u32, 1), @as(u32, 4), @as([]const []const u8, &.{"x"}) });
    // Reading a directory, a read past the end.
    try c.fails(E.isdir, T.read, .{ @as(u32, 0), @as(u64, 0), @as(u32, 10) });
    r = try c.ok(T.read, .{ @as(u32, 1), @as(u64, 100), @as(u32, 10) });
    try std.testing.expectEqual(0, try r.int(u32));
    _ = try c.ok(T.clunk, .{@as(u32, 1)});
    try std.testing.expectEqual(1, t.fake.closes);

    // Several names at once; the qids follow the path.
    r = try c.ok(T.walk, .{ @as(u32, 0), @as(u32, 2), @as([]const []const u8, &.{ "sub", "deep", "f" }) });
    try std.testing.expectEqual(3, try r.int(u16));
    try std.testing.expectEqual(p9.pathHash("sub"), try Client.qidPath(&r));
    try std.testing.expectEqual(p9.pathHash("sub/deep"), try Client.qidPath(&r));
    try std.testing.expectEqual(p9.pathHash("sub/deep/f"), try Client.qidPath(&r));
    try std.testing.expectEqual(9, try c.size(2));
    // ".." and "." walk back up.
    r = try c.ok(T.walk, .{ @as(u32, 2), @as(u32, 3), @as([]const []const u8, &.{ "..", ".", "..", "deep" }) });
    try std.testing.expectEqual(4, try r.int(u16));
    _ = try r.bytes(13 * 3);
    try std.testing.expectEqual(p9.pathHash("sub/deep"), try Client.qidPath(&r));
    try c.open(3, 0);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try c.list(3, 4096, gpa, &names);
    try std.testing.expectEqualStrings("./../f ", names.items);

    // A walk that stops partway: the qids so far, and no newfid; one that fails at once.
    r = try c.ok(T.walk, .{ @as(u32, 0), @as(u32, 4), @as([]const []const u8, &.{ "sub", "nope", "x" }) });
    try std.testing.expectEqual(1, try r.int(u16));
    try c.fails(E.badf, T.getattr, .{ @as(u32, 4), @as(u64, 0) });
    try c.fails(E.noent, T.walk, .{ @as(u32, 0), @as(u32, 4), @as([]const []const u8, &.{"nope"}) });
    try std.testing.expectEqual(1, try c.walk(0, 4, &.{ "hello.txt", "x" }));
    try c.fails(E.badf, T.getattr, .{ @as(u32, 4), @as(u64, 0) });
    try c.fails(E.inval, T.walk, .{ @as(u32, 0), @as(u32, 4), @as([]const []const u8, &.{"a/b"}) });
    // Fids in use, unknown fids.
    try c.fails(E.badf, T.walk, .{ @as(u32, 0), @as(u32, 2), @as([]const []const u8, &.{"sub"}) });
    try c.fails(E.badf, T.clunk, .{@as(u32, 99)});
    // A clone; a walk onto itself.
    try std.testing.expectEqual(0, try c.walk(0, 5, &.{}));
    try std.testing.expectEqual(1, try c.walk(5, 5, &.{"sub"}));
    try std.testing.expectEqual(4096, try c.size(5));

    // Unsupported things.
    try c.fails(E.perm, T.link, .{ @as(u32, 0), @as(u32, 5), s_("hard") });
    try c.fails(E.nodata, T.xattrwalk, .{ @as(u32, 0), @as(u32, 9), s_("user.x") });
    try c.fails(E.inval, T.readlink, .{@as(u32, 0)});
    try c.fails(E.opnotsupp, 0x7e, .{});
    // A message shorter than its size field says.
    var bad = [_]u8{ 20, 0, 0, 0, T.getattr, 1, 0 };
    const n = t.server.handle(&bad, c.reply).reply;
    try std.testing.expectEqual(11, n);
    try std.testing.expectEqual(T.lerror + 1, c.reply[4]);

    // Statfs, flush, locks.
    r = try c.ok(T.statfs, .{@as(u32, 0)});
    try std.testing.expectEqual(0x01021997, try r.int(u32));
    try std.testing.expectEqual(4096, try r.int(u32));
    try std.testing.expectEqual((1 << 30) / 4096, try r.int(u64));
    try std.testing.expectEqual((1 << 29) / 4096, try r.int(u64));
    _ = try c.ok(T.flush, .{@as(u16, 3)});
    r = try c.ok(T.lock, .{ @as(u32, 0), @as(u8, 1), @as(u32, 0), @as(u64, 0), @as(u64, 0), @as(u32, 42), s_("client") });
    try std.testing.expectEqual(0, try r.int(u8));
    r = try c.ok(T.getlock, .{ @as(u32, 0), @as(u8, 1), @as(u64, 5), @as(u64, 6), @as(u32, 42), s_("client") });
    try std.testing.expectEqual(2, try r.int(u8));
    try std.testing.expectEqual(5, try r.int(u64));

    // Everything clunked: the root is the only node left.
    for ([_]u32{ 0, 2, 3, 5 }) |fid| _ = try c.ok(T.clunk, .{fid});
    try std.testing.expectEqual(0, t.server.fidCount());
    try std.testing.expectEqual(1, t.server.nodeCount());
}

test "create, write, truncate, readdir in pieces" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.mount(512 << 10);
    const c = &t.client;

    // lcreate turns the directory's clone into the new, open file.
    try std.testing.expectEqual(0, try c.walk(0, 1, &.{}));
    var r = try c.ok(T.lcreate, .{ @as(u32, 1), s_("big.bin"), @as(u32, 0o102), @as(u32, 0o644), @as(u32, 0) });
    try std.testing.expectEqual(0, try r.int(u8));
    _ = try r.int(u32);
    try std.testing.expectEqual(p9.pathHash("big.bin"), try r.int(u64));
    // 1 MiB in 500 KiB writes (more than fits one message is refused by the client anyway).
    const big = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 2654435761 >> 13);
    var at: usize = 0;
    while (at < big.len) {
        const n: u32 = @intCast(@min(500 << 10, big.len - at));
        r = try c.ok(T.write, .{ @as(u32, 1), @as(u64, at), n, Raw{ .bytes = big[at..][0..n] } });
        try std.testing.expectEqual(n, try r.int(u32));
        at += n;
    }
    try std.testing.expectEqualSlices(u8, big, t.fake.get("big.bin").?.data.items);
    try std.testing.expectEqual(1 << 20, try c.size(1));
    const back = try c.readAll(1, gpa, 512 << 10);
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, big, back);
    // Truncation by setattr, and by opening with O_TRUNC.
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, 8), @as(u32, 0), @as(u32, 0), @as(u32, 0), @as(u64, 1000), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });
    try std.testing.expectEqual(1000, try c.size(1));
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, 1), @as(u32, 0o755), @as(u32, 0), @as(u32, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });
    try std.testing.expectEqual(1000, try c.size(1));
    _ = try c.ok(T.fsync, .{ @as(u32, 1), @as(u32, 0) });
    _ = try c.ok(T.clunk, .{@as(u32, 1)});
    try std.testing.expectEqual(1, try c.walk(0, 1, &.{"big.bin"}));
    try c.open(1, 0o1001);
    try std.testing.expectEqual(0, try c.size(1));
    try c.fails(E.isdir, T.lopen, .{ @as(u32, 0), @as(u32, 2) });
    try c.fails(E.notdir, T.lopen, .{ @as(u32, 1), @as(u32, 0o200000) });
    // O_EXCL on a file that is there.
    try std.testing.expectEqual(0, try c.walk(0, 2, &.{}));
    try c.fails(E.exist, T.lcreate, .{ @as(u32, 2), s_("big.bin"), @as(u32, 0o302), @as(u32, 0o644), @as(u32, 0) });
    try c.fails(E.inval, T.lcreate, .{ @as(u32, 2), s_(".."), @as(u32, 0o102), @as(u32, 0o644), @as(u32, 0) });
    try c.fails(E.notdir, T.lcreate, .{ @as(u32, 1), s_("x"), @as(u32, 0o102), @as(u32, 0o644), @as(u32, 0) });

    // Many entries, listed a few at a time: each once, in order, "." and ".." first.
    var expect: std.ArrayList(u8) = .empty;
    defer expect.deinit(gpa);
    try expect.appendSlice(gpa, "./../big.bin ");
    for (0..40) |i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "f{d:0>2}", .{i});
        try t.fake.add(name, if (i % 3 == 0) .dir else .file, "");
        try expect.appendSlice(gpa, name);
        try expect.append(gpa, if (i % 3 == 0) '/' else ' ');
    }
    _ = try c.ok(T.mkdir, .{ @as(u32, 0), s_("zdir"), @as(u32, 0o755), @as(u32, 0) });
    try expect.appendSlice(gpa, "zdir/");
    try c.fails(E.exist, T.mkdir, .{ @as(u32, 0), s_("zdir"), @as(u32, 0o755), @as(u32, 0) });
    try c.open(2, 0);
    for ([_]u32{ 40, 60, 4096 }) |count| {
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(gpa);
        try c.list(2, count, gpa, &names);
        try std.testing.expectEqualStrings(expect.items, names.items);
    }
    // Too small for even ".": EINVAL; the qids are the walks'.
    try c.fails(E.inval, T.readdir, .{ @as(u32, 2), @as(u64, 0), @as(u32, 10) });
    r = try c.ok(T.readdir, .{ @as(u32, 2), @as(u64, 2), @as(u32, 4096) });
    _ = try r.int(u32);
    try std.testing.expectEqual(p9.pathHash("big.bin"), try Client.qidPath(&r));
    try std.testing.expectEqual(3, try r.int(u64));
    try c.fails(E.notdir, T.readdir, .{ @as(u32, 1), @as(u64, 0), @as(u32, 4096) });

    for ([_]u32{ 0, 1, 2 }) |fid| _ = try c.ok(T.clunk, .{fid});
    try std.testing.expectEqual(1, t.server.nodeCount());
}

/// getattr's qid path and nlink.
fn inode(c: *Client, fid: u32) ![2]u64 {
    var r = try c.ok(T.getattr, .{ fid, @as(u64, 0x7ff) });
    _ = try r.int(u64); // valid
    const qid = try Client.qidPath(&r);
    _ = try r.bytes(12); // mode, uid, gid
    return .{ qid, try r.int(u64) };
}

test "hard links and extended attributes" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("a", .file, "data");
    try t.fake.add("d", .dir, "");
    try t.mount(128 << 10);
    const c = &t.client;

    // ln a d/b: both names are one file, with two names and one inode number.
    try std.testing.expectEqual(1, try c.walk(0, 1, &.{"a"}));
    try std.testing.expectEqual([2]u64{ p9.pathHash("a"), 1 }, try inode(c, 1));
    try std.testing.expectEqual(1, try c.walk(0, 2, &.{"d"}));
    _ = try c.ok(T.link, .{ @as(u32, 2), @as(u32, 1), s_("b") });
    var r = try c.ok(T.walk, .{ @as(u32, 2), @as(u32, 3), @as([]const []const u8, &.{"b"}) });
    try std.testing.expectEqual(1, try r.int(u16));
    try std.testing.expectEqual(p9.pathHash("a"), try Client.qidPath(&r));
    try std.testing.expectEqual([2]u64{ p9.pathHash("a"), 2 }, try inode(c, 1));
    try std.testing.expectEqual([2]u64{ p9.pathHash("a"), 2 }, try inode(c, 3));
    try c.open(3, 2);
    r = try c.ok(T.write, .{ @as(u32, 3), @as(u64, 4), @as(u32, 4), Raw{ .bytes = "more" } });
    try std.testing.expectEqual(4, try r.int(u32));
    try c.open(1, 0);
    const data = try c.readAll(1, gpa, 64);
    defer gpa.free(data);
    try std.testing.expectEqualStrings("datamore", data);
    // Onto a name that is there, of a directory.
    try c.fails(E.exist, T.link, .{ @as(u32, 0), @as(u32, 3), s_("a") });
    try c.fails(E.perm, T.link, .{ @as(u32, 0), @as(u32, 2), s_("d2") });

    // setfattr -n user.x -v 1 a: a clone becomes the attribute's fid, its write the value, the
    // clunk sets it.
    try std.testing.expectEqual(0, try c.walk(1, 4, &.{}));
    _ = try c.ok(T.xattrcreate, .{ @as(u32, 4), s_("user.x"), @as(u64, 1), @as(u32, 0) });
    try c.fails(E.badf, T.read, .{ @as(u32, 4), @as(u64, 0), @as(u32, 8) });
    r = try c.ok(T.write, .{ @as(u32, 4), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "1" } });
    try std.testing.expectEqual(1, try r.int(u32));
    _ = try c.ok(T.clunk, .{@as(u32, 4)});
    // getfattr through the other name: the size, then the value; the list of names.
    r = try c.ok(T.xattrwalk, .{ @as(u32, 3), @as(u32, 5), s_("user.x") });
    try std.testing.expectEqual(1, try r.int(u64));
    try c.fails(E.badf, T.write, .{ @as(u32, 5), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "2" } });
    const value = try c.readAll(5, gpa, 64);
    defer gpa.free(value);
    try std.testing.expectEqualStrings("1", value);
    _ = try c.ok(T.clunk, .{@as(u32, 5)});
    r = try c.ok(T.xattrwalk, .{ @as(u32, 1), @as(u32, 5), s_("") });
    try std.testing.expectEqual(7, try r.int(u64));
    const list = try c.readAll(5, gpa, 64);
    defer gpa.free(list);
    try std.testing.expectEqualStrings("user.x\x00", list);
    _ = try c.ok(T.clunk, .{@as(u32, 5)});
    // XATTR_CREATE of one that is there; newfid in use; a name too long.
    try std.testing.expectEqual(0, try c.walk(1, 6, &.{}));
    try c.fails(E.exist, T.xattrcreate, .{ @as(u32, 6), s_("user.x"), @as(u64, 1), @as(u32, 1) });
    try c.fails(E.badf, T.xattrwalk, .{ @as(u32, 1), @as(u32, 6), s_("user.x") });
    try c.fails(E.range, T.xattrwalk, .{ @as(u32, 1), @as(u32, 9), s_("user." ++ "x" ** 251) });
    // Removal (size 0, XATTR_REPLACE); then it's gone.
    _ = try c.ok(T.xattrcreate, .{ @as(u32, 6), s_("user.x"), @as(u64, 0), @as(u32, 2) });
    _ = try c.ok(T.clunk, .{@as(u32, 6)});
    try c.fails(E.nodata, T.xattrwalk, .{ @as(u32, 1), @as(u32, 6), s_("user.x") });
    // A value written only in part: the clunk fails, and the fid is gone anyway.
    try std.testing.expectEqual(0, try c.walk(1, 6, &.{}));
    _ = try c.ok(T.xattrcreate, .{ @as(u32, 6), s_("user.y"), @as(u64, 4), @as(u32, 0) });
    _ = try c.ok(T.write, .{ @as(u32, 6), @as(u64, 0), @as(u32, 2), Raw{ .bytes = "ab" } });
    try c.fails(E.inval, T.clunk, .{@as(u32, 6)});
    try c.fails(E.badf, T.clunk, .{@as(u32, 6)});
    // Only the values read are still kept (the host lets go of them on its own).
    for (t.fake.values.values()) |v| try std.testing.expectEqual(null, v.key);
}

test "mkdir, unlinkat, rename and renameat, remove" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("a", .dir, "");
    try t.fake.add("a/b", .dir, "");
    try t.fake.add("a/b/file", .file, "in a/b");
    try t.fake.add("other", .file, "other");
    try t.mount(64 << 10);
    const c = &t.client;

    // An open file deep inside a directory that moves: the fid follows it.
    try std.testing.expectEqual(3, try c.walk(0, 1, &.{ "a", "b", "file" }));
    try c.open(1, 0);
    try std.testing.expectEqual(1, try c.walk(0, 2, &.{"a"}));
    _ = try c.ok(T.renameat, .{ @as(u32, 0), s_("a"), @as(u32, 0), s_("moved") });
    try std.testing.expect(t.fake.get("moved/b/file") != null);
    try std.testing.expect(t.fake.get("a") == null);
    const data = try c.readAll(1, gpa, 100);
    defer gpa.free(data);
    try std.testing.expectEqualStrings("in a/b", data);
    try std.testing.expectEqual(4096, try c.size(2));
    // The moved node's qid is its new path's; a walk to the old path fails.
    var r = try c.ok(T.walk, .{ @as(u32, 0), @as(u32, 3), @as([]const []const u8, &.{"moved"}) });
    _ = try r.int(u16);
    try std.testing.expectEqual(p9.pathHash("moved"), try Client.qidPath(&r));
    try c.fails(E.noent, T.walk, .{ @as(u32, 0), @as(u32, 4), @as([]const []const u8, &.{"a"}) });
    // Into its own subdirectory: EINVAL; onto itself: nothing to do.
    try c.fails(E.inval, T.renameat, .{ @as(u32, 0), s_("moved"), @as(u32, 3), s_("x") });
    _ = try c.ok(T.renameat, .{ @as(u32, 0), s_("moved"), @as(u32, 0), s_("moved") });

    // Trename (the old way): the fid's file gets a new name in another directory, replacing one.
    try std.testing.expectEqual(1, try c.walk(0, 4, &.{"other"}));
    try std.testing.expectEqual(1, try c.walk(0, 5, &.{"moved"}));
    try std.testing.expectEqual(1, try c.walk(3, 6, &.{"b"}));
    _ = try c.ok(T.rename, .{ @as(u32, 4), @as(u32, 6), s_("file") });
    try std.testing.expectEqualStrings("other", t.fake.get("moved/b/file").?.data.items);
    try std.testing.expect(t.fake.get("other") == null);
    try std.testing.expectEqual(5, try c.size(4));
    // The replaced file's open fid is still there, but its path is gone.
    try c.fails(E.noent, T.getattr, .{ @as(u32, 1), @as(u64, 0) });
    try c.fails(E.busy, T.rename, .{ @as(u32, 0), @as(u32, 6), s_("root") });

    // unlinkat: a file, a directory that isn't empty, the wrong kinds, one that isn't there.
    try c.fails(E.notempty, T.unlinkat, .{ @as(u32, 0), s_("moved"), @as(u32, 0x200) });
    try c.fails(E.isdir, T.unlinkat, .{ @as(u32, 0), s_("moved"), @as(u32, 0) });
    try c.fails(E.notdir, T.unlinkat, .{ @as(u32, 6), s_("file"), @as(u32, 0x200) });
    _ = try c.ok(T.unlinkat, .{ @as(u32, 6), s_("file"), @as(u32, 0) });
    try c.fails(E.noent, T.unlinkat, .{ @as(u32, 6), s_("file"), @as(u32, 0) });
    try c.fails(E.noent, T.getattr, .{ @as(u32, 4), @as(u64, 0) });
    _ = try c.ok(T.mkdir, .{ @as(u32, 6), s_("new"), @as(u32, 0o755), @as(u32, 0) });
    try std.testing.expectEqual(Kind.dir, t.fake.get("moved/b/new").?.kind);
    _ = try c.ok(T.unlinkat, .{ @as(u32, 6), s_("new"), @as(u32, 0x200) });
    try c.fails(E.notdir, T.mkdir, .{ @as(u32, 4), s_("x"), @as(u32, 0o755), @as(u32, 0) });

    // Tremove clunks the fid whether it works or not.
    _ = try c.ok(T.remove, .{@as(u32, 6)});
    try std.testing.expect(t.fake.get("moved/b") == null);
    try c.fails(E.badf, T.clunk, .{@as(u32, 6)});
    try std.testing.expectEqual(0, try c.walk(0, 7, &.{}));
    try c.fails(E.busy, T.remove, .{@as(u32, 7)});
    try c.fails(E.badf, T.clunk, .{@as(u32, 7)});

    for ([_]u32{ 0, 1, 2, 3, 4, 5 }) |fid| _ = try c.ok(T.clunk, .{fid});
    try std.testing.expectEqual(0, t.server.fidCount());
    try std.testing.expectEqual(1, t.server.nodeCount());
}

test "the fid table: many fids, collisions, a full name tree" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("d", .dir, "");
    try t.mount(8192);
    const c = &t.client;
    // Fids spread out, clunked out of order.
    var fids: [64]u32 = undefined;
    for (&fids, 0..) |*f, i| {
        f.* = @intCast(1 + (i % 8) * (1 << 17) + (i / 8));
        try std.testing.expectEqual(1, try c.walk(0, f.*, &.{"d"}));
    }
    var i: usize = 0;
    while (i < fids.len) : (i += 3) _ = try c.ok(T.clunk, .{fids[i]});
    for (fids, 0..) |f, j| {
        if (j % 3 == 0) {
            try c.fails(E.badf, T.getattr, .{ f, @as(u64, 0) });
        } else {
            try std.testing.expectEqual(4096, try c.size(f));
        }
    }
    i = 1;
    while (i < fids.len) : (i += 1) {
        if (i % 3 != 0) _ = try c.ok(T.clunk, .{fids[i]});
    }
    try std.testing.expectEqual(1, t.server.fidCount());
    try std.testing.expectEqual(1, t.server.nodeCount());

    // A file per node until the tree is full: ENFILE, and nothing left behind.
    var buf: [16]u8 = undefined;
    var n: u32 = 0;
    while (n < p9.node_max) : (n += 1) {
        const name = try std.fmt.bufPrint(&buf, "f{d}", .{n});
        try t.fake.add(name, .file, "");
    }
    n = 0;
    while (true) : (n += 1) {
        const name = try std.fmt.bufPrint(&buf, "f{d}", .{n});
        const out = try c.rpc(T.walk, .{ @as(u32, 0), 10 + n, @as([]const []const u8, &.{name}) });
        if (out[4] == T.lerror + 1) {
            try std.testing.expectEqual(E.nfile, std.mem.readInt(u32, out[7..11], .little));
            break;
        }
    }
    try std.testing.expectEqual(p9.node_max - 1, n);
    // Every other one clunked (the table at half load, with deletions): the rest still work.
    n = 0;
    while (n < p9.node_max - 1) : (n += 2) _ = try c.ok(T.clunk, .{10 + n});
    n = 1;
    while (n < p9.node_max - 1) : (n += 2) try std.testing.expectEqual(0, try c.size(10 + n));
    try std.testing.expectEqual(p9.node_max / 2, t.server.fidCount());
    // A new session clunks them all.
    try t.mount(8192);
    try std.testing.expectEqual(1, t.server.fidCount());
    try std.testing.expectEqual(1, t.server.nodeCount());
}

test "a walk to a path that gets too long leaves no nodes behind" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    const part = "d" ** 255;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    for (0..31) |i| {
        if (i > 0) try path.append(gpa, '/');
        try path.appendSlice(gpa, part);
        try t.fake.add(path.items, .dir, "");
    }
    for ([_][]const u8{ "/" ++ "a" ** 100, "/" ++ "b" ** 200 }) |name| {
        try path.appendSlice(gpa, name);
        try t.fake.add(path.items, .dir, "");
    }
    try std.testing.expect(path.items.len > p9.max_path);
    try t.mount(64 << 10);
    const c = &t.client;
    const parts: [16][]const u8 = @splat(part);
    _ = try c.walk(0, 1, &parts);
    _ = try c.walk(1, 1, parts[0..15]);
    const nodes = t.server.nodeCount();
    try std.testing.expectEqual(32, nodes);
    // The first name is still short enough, the second isn't.
    try c.fails(E.nametoolong, T.walk, .{ @as(u32, 1), @as(u32, 2), @as([]const []const u8, &.{ "a" ** 100, "b" ** 200 }) });
    try std.testing.expectEqual(nodes, t.server.nodeCount());
    try std.testing.expectEqual(2, t.server.fidCount());
    // The way there is still good, and clunked it goes too.
    _ = try c.walk(1, 2, &.{"a" ** 100});
    _ = try c.ok(T.clunk, .{@as(u32, 1)});
    _ = try c.ok(T.clunk, .{@as(u32, 2)});
    try std.testing.expectEqual(1, t.server.nodeCount());
}

test "a snapshot of the server: the fids go on working after a load into a new server" {
    const gpa = std.testing.allocator;
    const snapshot = @import("../../vm/snapshot.zig");
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("a.txt", .file, "contents of a");
    try t.fake.add("sub", .dir, "");
    try t.fake.add("sub/b", .file, "bee");
    try t.mount(64 << 10);
    const c = &t.client;
    try std.testing.expectEqual(1, try c.walk(0, 1, &.{"a.txt"}));
    try c.open(1, 0);
    try std.testing.expectEqual(2, try c.walk(0, 2, &.{ "sub", "b" }));
    try std.testing.expectEqual(1, try c.walk(0, 3, &.{"sub"}));
    _ = try c.ok(T.clunk, .{@as(u32, 3)});

    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    var w: snapshot.Writer = .{ .buf = buf };
    try t.server.save(&w);
    // Far less than the whole server: only the nodes and fids in use.
    try std.testing.expect(w.end < 70 << 10);

    // A new page: the server starts over, then takes the snapshot.
    t.server.init();
    var r: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try t.server.load(&r);
    try r.done();
    try std.testing.expectEqual(3, t.server.fidCount());
    try std.testing.expectEqual(64 << 10, t.server.msize);
    // The open fid reads (the host opens the file by its path), the walked one too.
    const data = try c.readAll(1, gpa, 4);
    defer gpa.free(data);
    try std.testing.expectEqualStrings("contents of a", data);
    try std.testing.expectEqual(3, try c.size(2));
    try c.fails(E.badf, T.getattr, .{ @as(u32, 3), @as(u64, 0) });
    // New nodes come from the rebuilt free list; walks give the same qids.
    var q = try c.ok(T.walk, .{ @as(u32, 0), @as(u32, 4), @as([]const []const u8, &.{ "sub", "b" }) });
    try std.testing.expectEqual(2, try q.int(u16));
    try std.testing.expectEqual(p9.pathHash("sub"), try Client.qidPath(&q));
    try std.testing.expectEqual(p9.pathHash("sub/b"), try Client.qidPath(&q));
    _ = try c.ok(T.clunk, .{@as(u32, 4)});
    _ = try c.ok(T.clunk, .{@as(u32, 2)});
    _ = try c.ok(T.clunk, .{@as(u32, 1)});
    try std.testing.expectEqual(1, t.server.fidCount());

    // A damaged snapshot is refused.
    buf[3] = 0xff;
    var bad: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try std.testing.expectError(error.Corrupt, t.server.load(&bad));
}

test "the server's state after any requests is one that `load` takes" {
    const gpa = std.testing.allocator;
    const snapshot = @import("../../vm/snapshot.zig");
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.mount(64 << 10);
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    var prng: std.Random.DefaultPrng = .init(237);
    const random = prng.random();
    const names = [_][]const u8{ "a", "b", "c", "..", ".", "x" ** 200 };
    const c = &t.client;
    var most: u32 = 0;
    for (0..4000) |i| {
        // Few fids (0 is the root's) and names, so that requests meet; many of them fail.
        const fid = random.uintLessThan(u32, 12);
        const other = random.intRangeAtMost(u32, 1, 12);
        const a = names[random.uintLessThan(usize, names.len)];
        const b = names[random.uintLessThan(usize, names.len)];
        const mode: u32 = 0o755;
        _ = try switch (random.uintLessThan(u32, 24)) {
            0...6 => c.rpc(T.mkdir, .{ fid, a, mode, @as(u32, 0) }),
            7...16 => c.rpc(T.walk, .{ fid, if (random.boolean()) other else @max(fid, 1), @as([]const []const u8, (&[_][]const u8{ a, b, a, b, a })[0..random.uintAtMost(usize, 5)]) }),
            17 => c.rpc(T.lopen, .{ fid, @as(u32, 0) }),
            18 => c.rpc(T.lcreate, .{ other, a, @as(u32, 0o2), mode, @as(u32, 0) }),
            19 => c.rpc(T.unlinkat, .{ fid, a, @as(u32, if (random.boolean()) 0x200 else 0) }),
            20 => c.rpc(T.renameat, .{ fid, a, other, b }),
            21 => c.rpc(T.rename, .{ other, fid, b }),
            22 => c.rpc(T.remove, .{other}),
            else => c.rpc(T.clunk, .{other}),
        };
        // (A share comes or goes meanwhile.)
        if (i % 40 == 0) {
            if (random.boolean()) _ = t.server.share(names[i / 40 % 3], random.boolean()) else t.server.unshare(names[i / 40 % 3]);
        }
        if (i % 8 != 0) continue;
        var w: snapshot.Writer = .{ .buf = buf };
        try t.server.save(&w);
        const nodes = t.server.nodeCount();
        const fids = t.server.fidCount();
        most = @max(most, nodes);
        var r: snapshot.Reader = .{ .buf = buf[0..w.end] };
        try t.server.load(&r);
        try r.done();
        try std.testing.expectEqual(.{ nodes, fids }, .{ t.server.nodeCount(), t.server.fidCount() });
    }
    try std.testing.expect(most > 6);
}

/// Getattr's mode, uid, gid, rdev, size and the three times.
const Stat = struct { mode: u32, uid: u32, gid: u32, rdev: u64, size: u64, atime: p9.Time, mtime: p9.Time, ctime: p9.Time, qid_type: u8 };

fn statOf(c: *Client, fid: u32) !Stat {
    var r = try c.ok(T.getattr, .{ fid, @as(u64, 0x7ff) });
    _ = try r.int(u64); // valid
    const qid_type = try r.int(u8);
    _ = try r.bytes(12);
    var st: Stat = undefined;
    st.qid_type = qid_type;
    st.mode = try r.int(u32);
    st.uid = try r.int(u32);
    st.gid = try r.int(u32);
    _ = try r.int(u64); // nlink
    st.rdev = try r.int(u64);
    st.size = try r.int(u64);
    _ = try r.bytes(16); // blksize, blocks
    for ([_]*p9.Time{ &st.atime, &st.mtime, &st.ctime }) |t| {
        t.sec = try r.int(u64);
        t.nsec = @intCast(try r.int(u64));
    }
    return st;
}

test "modes, owners, times, symbolic links and device nodes" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("plain", .file, "data");
    try t.fake.add("dir", .dir, "");
    try t.mount(64 << 10);
    const c = &t.client;

    // What the host reports nothing about: root's, 0644 and 0755, the host's time.
    try std.testing.expectEqual(1, try c.walk(0, 1, &.{"plain"}));
    var st = try statOf(c, 1);
    try std.testing.expectEqual(0o100644, st.mode);
    try std.testing.expectEqual(0, st.uid);
    try std.testing.expectEqual(p9.Time{ .sec = 1_700_000_000, .nsec = 123_500_000 }, st.mtime);
    try std.testing.expectEqual(1, try c.walk(0, 2, &.{"dir"}));
    try std.testing.expectEqual(0o040755, (try statOf(c, 2)).mode);

    // chmod, chown, utimes: passed on as the guest gives them (the type bits stay the kind's).
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, p9.setattr_mode), @as(u32, 0o104755), @as(u32, 0), @as(u32, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, p9.setattr_uid | p9.setattr_gid), @as(u32, 0), @as(u32, 1000), @as(u32, 100), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });
    const mt = p9.setattr_mtime | p9.setattr_mtime_set | p9.setattr_atime | p9.setattr_atime_set;
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, mt), @as(u32, 0), @as(u32, 0), @as(u32, 0), @as(u64, 0), @as(u64, 1_600_000_000), @as(u64, 7), @as(u64, 1_500_000_000), @as(u64, 999_999_999) });
    st = try statOf(c, 1);
    try std.testing.expectEqual(0o104755, st.mode);
    try std.testing.expectEqual(1000, st.uid);
    try std.testing.expectEqual(100, st.gid);
    try std.testing.expectEqual(p9.Time{ .sec = 1_600_000_000, .nsec = 7 }, st.atime);
    try std.testing.expectEqual(p9.Time{ .sec = 1_500_000_000, .nsec = 999_999_999 }, st.mtime);
    try std.testing.expectEqual(4, st.size);
    // Nothing to set: no host operation.
    const ops = t.fake.ops;
    _ = try c.ok(T.setattr, .{ @as(u32, 1), @as(u32, 0), @as(u32, 0), @as(u32, 0), @as(u32, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });
    try std.testing.expectEqual(ops, t.fake.ops);
    try c.fails(E.isdir, T.setattr, .{ @as(u32, 2), @as(u32, p9.setattr_size), @as(u32, 0), @as(u32, 0), @as(u32, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0), @as(u64, 0) });

    // A user's attach: what its fids make is that user's, in the group the guest gives.
    _ = try c.ok(T.attach, .{ @as(u32, 10), @as(u32, std.math.maxInt(u32)), s_(""), s_(""), @as(u32, 1000) });
    try std.testing.expectEqual(1, try c.walk(10, 11, &.{"dir"}));
    try std.testing.expectEqual(0, try c.walk(11, 12, &.{}));
    _ = try c.ok(T.lcreate, .{ @as(u32, 12), s_("run.sh"), @as(u32, 0o102), @as(u32, 0o100750), @as(u32, 50) });
    try std.testing.expectEqual(0o100750, t.fake.get("dir/run.sh").?.mode);
    st = try statOf(c, 12);
    try std.testing.expectEqual(0o100750, st.mode);
    try std.testing.expectEqual(1000, st.uid);
    try std.testing.expectEqual(50, st.gid);
    var r = try c.ok(T.mkdir, .{ @as(u32, 11), s_("sub"), @as(u32, 0o700), @as(u32, 50) });
    try std.testing.expectEqual(0x80, try r.int(u8));
    try std.testing.expectEqual(0o700, t.fake.get("dir/sub").?.mode);
    try std.testing.expectEqual(1000, t.fake.get("dir/sub").?.uid);
    try std.testing.expectEqual(0o040700, (try statOf(c, try walkTo(c, 11, 13, "sub"))).mode);

    // A symbolic link: its qid, getattr, readlink; walks see it as a link, readdir too.
    r = try c.ok(T.symlink, .{ @as(u32, 11), s_("link"), s_("../plain"), @as(u32, 50) });
    try std.testing.expectEqual(0x02, try r.int(u8));
    try std.testing.expectEqualStrings("../plain", t.fake.get("dir/link").?.data.items);
    try std.testing.expectEqual(1, try c.walk(11, 14, &.{"link"}));
    st = try statOf(c, 14);
    try std.testing.expectEqual(0o120777, st.mode);
    try std.testing.expectEqual(0x02, st.qid_type);
    try std.testing.expectEqual(8, st.size);
    try std.testing.expectEqual(1000, st.uid);
    r = try c.ok(T.readlink, .{@as(u32, 14)});
    try std.testing.expectEqualStrings("../plain", try r.str());
    try c.fails(E.inval, T.readlink, .{@as(u32, 12)});
    try c.fails(E.exist, T.symlink, .{ @as(u32, 11), s_("link"), s_("x"), @as(u32, 0) });
    try c.fails(E.noent, T.symlink, .{ @as(u32, 11), s_("empty"), s_(""), @as(u32, 0) });
    try c.open(11, 0);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try listTypes(c, 11, gpa, &names);

    // Device nodes and FIFOs keep their type and number; mknod of a regular file makes one.
    r = try c.ok(T.mknod, .{ @as(u32, 11), s_("null"), @as(u32, 0o020666), @as(u32, 1), @as(u32, 3), @as(u32, 0) });
    try std.testing.expectEqual(0, try r.int(u8));
    st = try statOf(c, try walkTo(c, 11, 15, "null"));
    try std.testing.expectEqual(0o020666, st.mode);
    try std.testing.expectEqual((1 << 8) | 3, st.rdev);
    _ = try c.ok(T.mknod, .{ @as(u32, 11), s_("big"), @as(u32, 0o060600), @as(u32, 259), @as(u32, 300), @as(u32, 0) });
    try std.testing.expectEqual((300 & 0xff) | (259 << 8) | ((300 & 0xffff_ff00) << 12), t.fake.get("dir/big").?.rdev);
    _ = try c.ok(T.mknod, .{ @as(u32, 11), s_("fifo"), @as(u32, 0o010644), @as(u32, 0), @as(u32, 0), @as(u32, 0) });
    try std.testing.expectEqual(0o010644, (try statOf(c, try walkTo(c, 11, 16, "fifo"))).mode);
    _ = try c.ok(T.mknod, .{ @as(u32, 11), s_("reg"), @as(u32, 0o100600), @as(u32, 0), @as(u32, 0), @as(u32, 0) });
    try std.testing.expectEqual(Kind.file, t.fake.get("dir/reg").?.kind);
    try c.fails(E.inval, T.mknod, .{ @as(u32, 11), s_("d"), @as(u32, 0o040755), @as(u32, 0), @as(u32, 0), @as(u32, 0) });
    names.clearRetainingCapacity();
    try listTypes(c, 11, gpa, &names);
    try std.testing.expectEqualStrings("./4 ../4 big/0 fifo/0 link/10 null/0 reg/8 run.sh/8 sub/4 ", names.items);

    for ([_]u32{ 0, 1, 2, 10, 11, 12, 13, 14, 15, 16 }) |fid| _ = try c.ok(T.clunk, .{fid});
    try std.testing.expectEqual(1, t.server.nodeCount());
}

fn walkTo(c: *Client, from: u32, fid: u32, name: []const u8) !u32 {
    try std.testing.expectEqual(1, try c.walk(from, fid, &.{name}));
    return fid;
}

/// "name/d_type " for each entry of the open directory fid.
fn listTypes(c: *Client, fid: u32, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var r = try c.ok(T.readdir, .{ fid, @as(u64, 0), @as(u32, 4096) });
    const n = try r.int(u32);
    const end = r.at + n;
    while (r.at < end) {
        _ = try r.bytes(13 + 8);
        const kind = try r.int(u8);
        try out.appendSlice(gpa, try r.str());
        var buf: [8]u8 = undefined;
        try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "/{d} ", .{kind}));
    }
}

/// Walks from the root to `name` ("": itself) in the share `dir` ("": the root's own).
fn walkIn(c: *Client, fid: u32, dir: []const u8, name: []const u8) !void {
    var names: [2][]const u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ dir, name }) |part| if (part.len > 0) {
        names[n] = part;
        n += 1;
    };
    try std.testing.expectEqual(n, try c.walk(0, fid, names[0..n]));
}

const zero: u32 = 0;
/// Setattr's fields after `valid`: mode, owner, group, size and the two times.
const no_attrs = Raw{ .bytes = &[_]u8{0} ** (3 * 4 + 5 * 8) };

test "a read-only share: every message that would write is refused, and the host hears of none" {
    const gpa = std.testing.allocator;
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("ro", .dir, "");
    for ([_][]const u8{ "", "ro/" }) |at| {
        for ([_][]const u8{ "f", "d", "l" }, [_]Kind{ .file, .dir, .symlink }, [_][]const u8{ "text", "", "f" }) |name, kind, data| {
            const path = try std.mem.concat(gpa, u8, &.{ at, name });
            defer gpa.free(path);
            try t.fake.add(path, kind, data);
        }
    }
    try std.testing.expect(t.server.share("ro", true));
    const c = &t.client;
    const mode: u32 = 0o755;
    // The share by its name, then the root's own.
    for ([_][]const u8{ "ro", "" }) |dir| {
        if (dir.len == 0) try std.testing.expect(t.server.share("", true) and t.server.share("ro", false));
        try t.mount(64 << 10);
        try walkIn(c, 1, dir, "");
        try walkIn(c, 2, dir, "f");
        try walkIn(c, 3, dir, "d");
        try walkIn(c, 4, dir, "f");
        try c.open(4, 0);
        const ops = t.fake.ops;
        const f2: u32 = 2;
        const d: u32 = 1;
        try c.fails(E.rofs, T.lopen, .{ f2, @as(u32, 0o1) });
        try c.fails(E.rofs, T.lopen, .{ f2, @as(u32, 0o2) });
        try c.fails(E.rofs, T.lopen, .{ f2, @as(u32, 0o1002) });
        try c.fails(E.rofs, T.write, .{ @as(u32, 4), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "x" } });
        for ([_][]const u8{ "f", "new" }) |name| {
            try c.fails(E.rofs, T.lcreate, .{ d, name, @as(u32, 0o1002), mode, zero });
            try c.fails(E.rofs, T.mkdir, .{ d, name, mode, zero });
            try c.fails(E.rofs, T.symlink, .{ d, name, s_("f"), zero });
            try c.fails(E.rofs, T.mknod, .{ d, name, @as(u32, 0o010644), zero, zero, zero });
            try c.fails(E.rofs, T.link, .{ d, f2, name });
            try c.fails(E.rofs, T.unlinkat, .{ d, name, zero });
            try c.fails(E.rofs, T.rename, .{ @as(u32, 3), d, name });
        }
        try c.fails(E.rofs, T.unlinkat, .{ d, s_("d"), @as(u32, 0x200) });
        try c.fails(E.rofs, T.renameat, .{ d, s_("f"), d, s_("g") });
        for ([_]u32{ p9.setattr_mode, p9.setattr_uid, p9.setattr_gid, p9.setattr_size, p9.setattr_atime, p9.setattr_mtime, p9.setattr_ctime }) |valid| {
            try c.fails(E.rofs, T.setattr, .{ f2, valid, no_attrs });
        }
        try c.fails(E.rofs, T.setattr, .{ d, @as(u32, p9.setattr_mode), no_attrs });
        try c.fails(E.rofs, T.xattrcreate, .{ f2, s_("user.a"), @as(u64, 1), zero });
        // (Tremove takes the fid in any case.)
        try c.fails(E.rofs, T.remove, .{f2});
        try c.fails(E.badf, T.clunk, .{f2});
        try std.testing.expectEqual(ops, t.fake.ops);

        // Reading goes on.
        const data = try c.readAll(4, gpa, 100);
        defer gpa.free(data);
        try std.testing.expectEqualStrings("text", data);
        try walkIn(c, 5, dir, "l");
        var r = try c.ok(T.readlink, .{@as(u32, 5)});
        try std.testing.expectEqualStrings("f", try r.str());
        try c.open(1, 0);
        var names: std.ArrayList(u8) = .empty;
        defer names.deinit(gpa);
        try c.list(1, 4096, gpa, &names);
        try std.testing.expectEqualStrings(if (dir.len > 0) "./../d/f l " else "./../d/f l ro/", names.items);
        _ = try c.ok(T.fsync, .{ @as(u32, 4), zero });
    }

    // It becomes read-only while the guest writes: from then on nothing gets there, nor does an attribute
    // that was begun before.
    try std.testing.expect(t.server.share("", false));
    try walkIn(c, 6, "", "f");
    try walkIn(c, 7, "", "f");
    try c.open(6, 1);
    _ = try c.ok(T.write, .{ @as(u32, 6), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "T" } });
    _ = try c.ok(T.xattrcreate, .{ @as(u32, 7), s_("user.a"), @as(u64, 1), zero });
    _ = try c.ok(T.write, .{ @as(u32, 7), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "x" } });
    try std.testing.expect(t.server.share("", true));
    try c.fails(E.rofs, T.write, .{ @as(u32, 6), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "u" } });
    try c.fails(E.rofs, T.clunk, .{@as(u32, 7)});
    try c.fails(E.badf, T.clunk, .{@as(u32, 7)});
    _ = try c.ok(T.clunk, .{@as(u32, 6)});
    try std.testing.expectEqualStrings("Text", t.fake.get("f").?.data.items);
    try std.testing.expectEqual(0, t.fake.xattrs.count());
}

test "several shares: added and removed while files in them are open, nothing gets from one to another" {
    const gpa = std.testing.allocator;
    const snapshot = @import("../../vm/snapshot.zig");
    var t = try Setup.create(gpa);
    defer t.destroy(gpa);
    try t.fake.add("top", .file, "top");
    try t.mount(64 << 10);
    const c = &t.client;
    const root: u32 = 0;
    const mode: u32 = 0o755;
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00b" }) |bad| if (bad.len > 0) try std.testing.expect(!t.server.share(bad, false));

    // Two more, while the guest runs.
    for ([_][]const u8{ "a", "b" }) |name| {
        try t.fake.add(name, .dir, "");
        try std.testing.expect(t.server.share(name, false));
    }
    try t.fake.add("a/f", .file, "in a");
    try t.fake.add("a/d", .dir, "");
    try walkIn(c, 1, "a", "");
    try walkIn(c, 2, "b", "");
    try walkIn(c, 3, "a", "f");
    try walkIn(c, 4, "a", "d");
    try c.open(3, 2);
    var ops = t.fake.ops;
    // Between two shares, or one and the root's: as between file systems.
    try c.fails(E.xdev, T.renameat, .{ @as(u32, 1), s_("f"), @as(u32, 2), s_("f") });
    try c.fails(E.xdev, T.renameat, .{ @as(u32, 1), s_("f"), root, s_("f") });
    try c.fails(E.xdev, T.renameat, .{ root, s_("top"), @as(u32, 1), s_("top") });
    try c.fails(E.xdev, T.link, .{ @as(u32, 2), @as(u32, 3), s_("f") });
    // A share's own directory.
    try c.fails(E.busy, T.renameat, .{ root, s_("a"), root, s_("z") });
    try c.fails(E.busy, T.renameat, .{ root, s_("top"), root, s_("a") });
    try c.fails(E.busy, T.unlinkat, .{ root, s_("a"), @as(u32, 0x200) });
    try c.fails(E.exist, T.mkdir, .{ root, s_("a"), mode, zero });
    try c.fails(E.exist, T.symlink, .{ root, s_("a"), s_("top"), zero });
    try c.fails(E.exist, T.lcreate, .{ root, s_("a"), @as(u32, 0o202), mode, zero });
    try c.fails(E.isdir, T.lcreate, .{ root, s_("a"), @as(u32, 0o2), mode, zero });
    try c.fails(E.exist, T.link, .{ root, @as(u32, 3), s_("b") });
    try std.testing.expectEqual(ops, t.fake.ops);
    _ = try c.ok(T.renameat, .{ @as(u32, 1), s_("f"), @as(u32, 4), s_("g") });

    // One goes, with a file and directories of it in use: each answers with an error, the host hears of
    // nothing, and the fids can be let go.
    t.server.unshare("a");
    ops = t.fake.ops;
    try c.fails(E.noent, T.read, .{ @as(u32, 3), @as(u64, 0), @as(u32, 10) });
    try c.fails(E.noent, T.write, .{ @as(u32, 3), @as(u64, 0), @as(u32, 1), Raw{ .bytes = "x" } });
    try c.fails(E.noent, T.fsync, .{ @as(u32, 3), zero });
    for ([_]u32{ 1, 3, 4 }) |fid| try c.fails(E.noent, T.getattr, .{ fid, @as(u64, 0x7ff) });
    try c.fails(E.noent, T.walk, .{ @as(u32, 4), @as(u32, 5), @as([]const []const u8, &.{"g"}) });
    try c.fails(E.noent, T.mkdir, .{ @as(u32, 4), s_("new"), mode, zero });
    try c.fails(E.noent, T.readdir, .{ @as(u32, 1), @as(u64, 2), @as(u32, 4096) });
    try std.testing.expectEqual(ops, t.fake.ops);

    // Another folder by the same name: the old fids don't get into it, nor into the root's `a`.
    try std.testing.expect(t.server.share("a", true));
    try c.fails(E.noent, T.read, .{ @as(u32, 3), @as(u64, 0), @as(u32, 10) });
    try walkIn(c, 5, "a", "d");
    _ = try c.ok(T.getattr, .{ @as(u32, 5), @as(u64, 0x7ff) });
    try c.fails(E.rofs, T.mkdir, .{ @as(u32, 5), s_("new"), mode, zero });

    // A snapshot has no shares: the server that loads it keeps those the machine has now.
    const buf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(buf);
    var w: snapshot.Writer = .{ .buf = buf };
    try t.server.save(&w);
    t.server.init();
    try std.testing.expect(t.server.share("a", true));
    var r: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try t.server.load(&r);
    try r.done();
    try c.fails(E.rofs, T.mkdir, .{ @as(u32, 5), s_("new"), mode, zero });
    try c.fails(E.noent, T.read, .{ @as(u32, 3), @as(u64, 0), @as(u32, 10) });
    // (`b` isn't one here: its fid leads nowhere once the host says so.)
    t.server.unshare("b");
    try c.fails(E.noent, T.getattr, .{ @as(u32, 2), @as(u64, 0x7ff) });
    for ([_]u32{ 1, 2, 3, 4, 5 }) |fid| _ = try c.ok(T.clunk, .{fid});
    try std.testing.expectEqual(1, t.server.nodeCount());

    // As many as there may be.
    for (1..p9.max_shares) |i| try std.testing.expect(t.server.share(&.{ 'n', @intCast('a' + i) }, false));
    try std.testing.expect(!t.server.share("more", false));
    try std.testing.expect(t.server.share("a", false));
}
