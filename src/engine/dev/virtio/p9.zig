//! virtio-9p (virtio 1.x, 5.11) on the virtio-mmio transport and a 9P2000.L server behind it:
//! the guest mounts a host directory with `mount -t 9p -o trans=virtio <tag> <dir>`.
//!
//! The directory lives outside the engine (web/share.js: an OPFS directory or a folder the user
//! picked), and its API is asynchronous, so the server works in two steps. `Server.handle` parses
//! a request, checks it against its fids and either answers at once or describes one operation on
//! the host's directory (`Op`: stat a path, read a file, ...) and returns it. The host carries it
//! out, writes the results into the `Op` and calls `Server.finish`, which turns them into the
//! reply. One request is in flight at a time: the device takes the next chain only after the
//! reply to the last one went back.
//!
//! The server knows files by their path (relative to the shared directory, '/'-separated). Each
//! fid points to a node of a name tree (`Node`: parent and name), which holds the nodes it walks
//! through; renaming a directory therefore moves the fids below it too. A qid's path is the hash
//! of the file's path when its node was made (or last renamed), so a file keeps its inode number
//! while the guest uses it and gets the same one when it comes back.
//!
//! Modes, owners, times, symbolic links and device nodes are the host's business: it reports them
//! in `Attr` (web/share.js keeps them in a metadata file of the directory) and the server passes
//! on what the guest sets (setattr, and the mode, owner and group of what it makes: the owner is
//! the user the fid was attached as). Hard links and extended attributes are the host's too: a link
//! is an operation on two paths (the host reports the names' count and a shared inode number in
//! `Attr`), and an extended attribute is read or written through a fid of its own (Txattrwalk,
//! Txattrcreate): the host keeps the value for that fid between the requests (`Op.fid`) and sets
//! it when the fid is clunked.
//!
//! There can be more shares than the one that is the mount's root: each is a directory of the root by
//! its name (`share`, `unshare`), which the host serves from another folder. So the guest needs no
//! further device or mount, and they come and go while it runs. A share can be read-only (the root's
//! too): the server refuses whatever would write to it (`permit`), before the host hears of it. Files
//! don't move or link from one share to another (EXDEV, as between file systems: mv copies then), and a
//! share's own directory stays what it is. The fids of a removed share answer ENOENT, also if one comes
//! back by its name.
//!
//! The device (`P9`): `take` gives the host the next request (copied out of the chain), `reply`
//! writes the answer into the chain's writable part and gives it back, both with the bus's device
//! lock held. A notification wakes the host (`on_kick`). Check mode's reference device (`mirror`)
//! takes the same chains and gets the same replies, but never wakes the host.

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");

pub const device_id = 9;
pub const queue_max = 128;
/// VIRTIO_9P_F_MOUNT_TAG.
pub const f_mount_tag: u64 = 1 << 0;
pub const max_tag = 64;
/// The largest message: Linux's virtio transport stays below 512 KiB (125 pages) anyway.
pub const max_msize = 512 << 10;
/// Names per walk (P9_MAXWELEM).
pub const max_walk = 16;
/// Paths the host gets at most (the guest's PATH_MAX is 4096, and the share is below its root).
pub const max_path = 8192;
pub const max_name = 255;
/// Nodes of the name tree at most: the guest holds a fid per dentry it uses (v9fs without a cache
/// drops unused dentries at once), so this is how many files it can use at the same time.
pub const node_max = 16384;
const fid_slots = 2 * node_max;
/// Shares besides the root's at most.
pub const max_shares = 16;

/// What the guest sees of a file the host reports no mode for.
const file_mode = 0o100644;
const dir_mode = 0o040755;
const symlink_mode = 0o120777;
const s_ifmt = 0o170000;
const block = 4096;

/// Message types (9P2000.L, and the 9P2000 ones it keeps).
pub const T = struct {
    pub const lerror = 6;
    pub const statfs = 8;
    pub const lopen = 12;
    pub const lcreate = 14;
    pub const symlink = 16;
    pub const mknod = 18;
    pub const rename = 20;
    pub const readlink = 22;
    pub const getattr = 24;
    pub const setattr = 26;
    pub const xattrwalk = 30;
    pub const xattrcreate = 32;
    pub const readdir = 40;
    pub const fsync = 50;
    pub const lock = 52;
    pub const getlock = 54;
    pub const link = 70;
    pub const mkdir = 72;
    pub const renameat = 74;
    pub const unlinkat = 76;
    pub const version = 100;
    pub const auth = 102;
    pub const attach = 104;
    pub const flush = 108;
    pub const walk = 110;
    pub const read = 116;
    pub const write = 118;
    pub const clunk = 120;
    pub const remove = 122;
};

/// Linux errno values (what Rlerror carries).
pub const E = struct {
    pub const perm = 1;
    pub const noent = 2;
    pub const io = 5;
    pub const badf = 9;
    pub const acces = 13;
    pub const busy = 16;
    pub const exist = 17;
    pub const xdev = 18;
    pub const notdir = 20;
    pub const isdir = 21;
    pub const inval = 22;
    pub const nfile = 23;
    pub const nospc = 28;
    pub const rofs = 30;
    pub const range = 34;
    pub const nametoolong = 36;
    pub const notempty = 39;
    pub const nodata = 61;
    pub const opnotsupp = 95;
};

// Open flags (Linux's, as 9P2000.L sends them), setattr's valid bits, unlinkat's flag.
const o_accmode = 3;
const o_excl = 0o200;
const o_trunc = 0o1000;
const o_directory = 0o200000;
pub const setattr_mode = 1 << 0;
pub const setattr_uid = 1 << 1;
pub const setattr_gid = 1 << 2;
pub const setattr_size = 1 << 3;
pub const setattr_atime = 1 << 4;
pub const setattr_mtime = 1 << 5;
pub const setattr_ctime = 1 << 6;
/// With atime/mtime: the time given (else the host's "now").
pub const setattr_atime_set = 1 << 7;
pub const setattr_mtime_set = 1 << 8;
const at_removedir = 0x200;
const getattr_basic = 0x7ff;
const dt_unknown = 0;
const dt_dir = 4;
const dt_reg = 8;
const dt_lnk = 10;
const qt_dir = 0x80;
const qt_symlink = 0x02;
/// Tattach's n_uname when the client sends none.
const no_uname = std.math.maxInt(u32);
const v9fs_magic = 0x01021997;
const header_len = 7;
/// size, type, tag and the count of an Rread or Rreaddir.
const io_header = header_len + 4;
/// The smallest message size a session gets.
const min_msize = io_header + 64;

/// What a path is: `special` is a FIFO, socket or device node (its mode says which).
pub const Kind = enum(u32) { none, file, dir, symlink, special };

/// A time: seconds since the epoch and nanoseconds.
pub const Time = struct {
    sec: u64 = 0,
    nsec: u32 = 0,
};

pub const Qid = struct {
    kind: Kind,
    path: u64,
};

/// A file's attributes as the host reports them.
pub const Attr = struct {
    kind: Kind = .none,
    /// st_mode with the file type; 0: the default for the kind (0644 files, 0755 directories).
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    rdev: u64 = 0,
    size: u64 = 0,
    atime: Time = .{},
    mtime: Time = .{},
    ctime: Time = .{},
    /// Names of the file (hard links); 0: 1 (2 for a directory).
    nlink: u32 = 0,
    /// The qid path shared by the names of a hard-linked file; 0: the path's own.
    ino: u64 = 0,
};

/// The longest extended attribute value (Linux's XATTR_SIZE_MAX), and the longest list of names.
pub const xattr_max = 64 << 10;

/// One operation on the host's directory. Paths are relative to it ("" is the directory itself),
/// '/'-separated, without a leading '/'.
pub const Op = struct {
    kind: OpKind,
    /// remove: `remove_dir`; create: `create_excl`, `create_trunc`; xattrcreate: Linux's
    /// XATTR_CREATE (1), XATTR_REPLACE (2).
    flags: u32 = 0,
    path: []const u8 = "",
    /// rename: the new path; walk: the names, '/'-separated ("." and ".." among them); symlink:
    /// the link's target; link: the new name's path; xattrwalk, xattrcreate: the attribute's name
    /// (xattrwalk: "" for the list of names).
    path2: []const u8 = "",
    /// read, write, xattrread, xattrwrite: where in the file (value); truncate, setattr: the
    /// size; readdir: the first entry's index; xattrcreate: the value's size.
    offset: u64 = 0,
    /// read: the bytes wanted, into `out`; write: the bytes, in `in`; readdir: the most 9P
    /// directory entry bytes (24 + the name's length each) the entries may take; readlink: the
    /// longest target that fits.
    count: u32 = 0,
    /// read: the file's bytes go here; readdir: the entries, each a kind byte (`Kind`), the name's
    /// length (a byte) and the name; readlink: the target.
    out: []u8 = &.{},
    in: []const u8 = "",
    /// create, mkdir, symlink, mknod: the new file's mode (mknod: with its type), owner and group;
    /// setattr: the ones `valid` says.
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    /// setattr: Linux's P9_ATTR_* bits (`setattr_*`).
    valid: u32 = 0,
    /// mknod: the device number (Linux's encoding: major << 8 | minor, larger ones spread).
    rdev: u64 = 0,
    /// setattr: the times, with `setattr_atime_set`, `setattr_mtime_set`.
    atime: Time = .{},
    mtime: Time = .{},
    /// xattrwalk, xattrcreate, xattrread, xattrwrite, xattrclunk: the fid the value belongs to.
    fid: u32 = 0,

    // What the host reports.
    /// 0, or a Linux errno.
    err: u32 = 0,
    /// read, write, xattrread, xattrwrite: bytes moved; walk: names found; readdir: entries
    /// written; xattrwalk: the value's size.
    n: u32 = 0,
    /// stat, create, mkdir, symlink, mknod: attrs[0]; walk: one per name found (the kinds).
    attrs: [max_walk]Attr = @splat(.{}),
    /// statfs: bytes in all, and free.
    total: u64 = 0,
    free: u64 = 0,

    pub const remove_dir = 1;
    pub const create_excl = 1;
    pub const create_trunc = 2;
};

pub const OpKind = enum(u32) {
    /// Drop every cached handle (a new session).
    forget,
    stat,
    walk,
    read,
    write,
    readdir,
    /// A file (opened if it is there unless `create_excl`; emptied with `create_trunc`).
    create,
    mkdir,
    remove,
    rename,
    truncate,
    fsync,
    /// The guest closed the file (its last open fid).
    close,
    statfs,
    /// The attributes `valid` says (the size: a truncation).
    setattr,
    /// A symbolic link at `path` to `path2`.
    symlink,
    /// The target of the symbolic link at `path`, into `out` (`n` bytes).
    readlink,
    /// A FIFO, socket or device node (`mode`, `rdev`) at `path`.
    mknod,
    /// Another name (`path2`) for the file at `path`.
    link,
    /// The value of extended attribute `path2` of `path` (the list of names if it's ""), kept for
    /// `fid`; its size in `n` (ENODATA if there is none).
    xattrwalk,
    /// Attribute `path2` of `path` will be set to `offset` bytes, written through `fid` (the flags
    /// are checked now: EEXIST, ENODATA).
    xattrcreate,
    /// `count` bytes of the value kept for `fid` from `offset`, into `out`.
    xattrread,
    /// `in` into the value being written through `fid`, at `offset`.
    xattrwrite,
    /// `fid` was clunked: the value written through it is set on `path` (removed if it's empty).
    xattrclunk,
};

pub const Outcome = union(enum) {
    /// The reply is ready: this many bytes.
    reply: usize,
    /// Carry out the server's `op`, then call `finish`.
    host: *Op,
};

pub const Error = error{
    Malformed,
    BadFid,
    NoEnt,
    NotDir,
    IsDir,
    Invalid,
    NameTooLong,
    TooMany,
    Busy,
    Perm,
    NotSupported,
    /// A name or value too long for an extended attribute.
    Range,
    ReadOnly,
    /// From one share to another.
    OtherShare,
    Exists,
    /// The host's operation failed: its errno is in `op.err`.
    Host,
};

/// The bytes of a message, read in order.
pub const Reader = struct {
    buf: []const u8,
    at: usize = 0,

    pub fn int(r: *Reader, comptime I: type) Error!I {
        if (r.buf.len - r.at < @sizeOf(I)) return error.Malformed;
        defer r.at += @sizeOf(I);
        return std.mem.readInt(I, r.buf[r.at..][0..@sizeOf(I)], .little);
    }

    pub fn bytes(r: *Reader, n: usize) Error![]const u8 {
        if (r.buf.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return r.buf[r.at..][0..n];
    }

    /// A string: its length (u16) and its bytes.
    pub fn str(r: *Reader) Error![]const u8 {
        return r.bytes(try r.int(u16));
    }
};

/// A reply, written in order.
pub const Writer = struct {
    buf: []u8,
    at: usize = 0,

    pub fn int(w: *Writer, comptime I: type, v: I) Error!void {
        if (w.buf.len - w.at < @sizeOf(I)) return error.Malformed;
        std.mem.writeInt(I, w.buf[w.at..][0..@sizeOf(I)], v, .little);
        w.at += @sizeOf(I);
    }

    pub fn str(w: *Writer, s: []const u8) Error!void {
        if (w.buf.len - w.at < 2 + s.len) return error.Malformed;
        try w.int(u16, @intCast(s.len));
        @memcpy(w.buf[w.at..][0..s.len], s);
        w.at += s.len;
    }

    pub fn qid(w: *Writer, q: Qid) Error!void {
        try w.int(u8, switch (q.kind) {
            .dir => qt_dir,
            .symlink => qt_symlink,
            else => 0,
        });
        // Linux's v9fs caches nothing of a file whose version is 0, whatever the mount's cache=
        // says: a file's is 1 (the server doesn't follow changes; cache=loose doesn't either).
        try w.int(u32, @intFromBool(q.kind == .file));
        try w.int(u64, q.path);
    }
};

/// The qid path of the file at `path`.
pub fn pathHash(path: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(path);
}

const none = std.math.maxInt(u32);

/// A file or directory the guest has a fid for, or one of their ancestors.
pub const Node = struct {
    parent: u32,
    /// The next node in its hash bucket (or the free list).
    next: u32,
    /// Fids and child nodes pointing to it.
    refs: u32,
    /// Open fids.
    opens: u32,
    qid: u64,
    kind: Kind,
    state: enum(u8) { free, linked, detached },
    name_len: u8,
    name: [max_name]u8,

    fn nameOf(n: *const Node) []const u8 {
        return n.name[0..n.name_len];
    }
};

pub const Fid = struct {
    fid: u32 = 0,
    node: u32 = 0,
    /// The user it was attached as (its walks' fids too): the owner of what it makes.
    uid: u32 = 0,
    used: bool = false,
    open: bool = false,
    /// A fid of an extended attribute: its value is read (Txattrwalk) or written (Txattrcreate).
    xattr: enum(u8) { none, read, write } = .none,
};

/// A share that is a directory of the root.
const Share = struct {
    name: [max_name]u8 = undefined,
    len: u8,
    read_only: bool,

    fn nameOf(sh: *const Share) []const u8 {
        return sh.name[0..sh.len];
    }
};

pub const Stats = struct {
    requests: u64 = 0,
    host_ops: u64 = 0,
    errors: u64 = 0,
    read_bytes: u64 = 0,
    written_bytes: u64 = 0,
};

pub const Server = struct {
    msize: u32,
    phase: enum { start, finish },
    op: Op,
    nodes: [node_max]Node,
    buckets: [node_max]u32,
    free_nodes: u32,
    fids: [fid_slots]Fid,
    n_fids: u32,
    paths: [2][max_path]u8,
    /// readdir: the host's entries.
    scratch: [max_msize]u8,
    stats: Stats,
    /// The shares besides the root's: what the host serves now, so not part of a snapshot, and
    /// a new session or a loaded one has them too.
    shares: [max_shares]Share,
    n_shares: u32,
    /// Whether the root's own share is read-only.
    read_only: bool,

    /// Sets the server up in place, without fids or further shares.
    pub fn init(s: *Server) void {
        s.n_shares = 0;
        s.read_only = false;
        s.clear();
    }

    fn clear(s: *Server) void {
        s.msize = 8192;
        s.op = .{ .kind = .forget };
        s.stats = .{};
        @memset(&s.buckets, none);
        @memset(&s.fids, .{});
        s.n_fids = 0;
        s.free_nodes = none;
        var i: u32 = node_max;
        while (i > 1) {
            i -= 1;
            s.nodes[i].state = .free;
            s.nodes[i].next = s.free_nodes;
            s.free_nodes = i;
        }
        s.nodes[0] = .{ .parent = 0, .next = none, .refs = 1, .opens = 0, .qid = pathHash(""), .kind = .dir, .state = .linked, .name_len = 0, .name = undefined };
    }

    /// Snapshots (vm/snapshot.zig): the session (msize), the name tree and the fids, between
    /// requests. The host's handles aren't part of it: the host opens files by path when they are
    /// used, so the guest's fids go on working after a load (if the directory still has the files).
    pub fn save(s: *const Server, w: *snapshot.Writer) snapshot.Error!void {
        try w.value(s.msize);
        try w.value(s.stats);
        var n: u32 = 0;
        for (&s.nodes) |*node| n += @intFromBool(node.state != .free);
        try w.value(n);
        for (&s.nodes, 0..) |*node, i| {
            if (node.state == .free) continue;
            try w.value(@as(u32, @intCast(i)));
            inline for (.{ "parent", "refs", "opens", "qid", "kind", "state", "name_len" }) |f| {
                try w.value(@field(node, f));
            }
            try w.bytes(node.nameOf());
        }
        try w.value(s.n_fids);
        for (&s.fids) |*f| if (f.used) try w.value(f.*);
    }

    pub fn load(s: *Server, r: *snapshot.Reader) snapshot.Error!void {
        s.clear();
        s.msize = try r.value(u32);
        if (s.msize < min_msize or s.msize > max_msize) return error.Corrupt;
        s.stats = try r.counters(Stats);
        for (&s.nodes) |*node| node.state = .free;
        const n = try r.value(u32);
        if (n > node_max) return error.Corrupt;
        for (0..n) |_| {
            const i = try r.value(u32);
            if (i >= node_max or s.nodes[i].state != .free) return error.Corrupt;
            const node = &s.nodes[i];
            inline for (.{ "parent", "refs", "opens", "qid", "kind", "state", "name_len" }) |f| {
                @field(node, f) = try r.value(@TypeOf(@field(node, f)));
            }
            if (node.state == .free) return error.Corrupt;
            @memcpy(node.name[0..node.name_len], try r.bytes(node.name_len));
            const root = i == 0 and node.parent == 0 and node.name_len == 0 and node.kind == .dir and node.state == .linked;
            if (!root and (i == 0 or !validName(node.nameOf()))) return error.Corrupt;
        }
        if (!s.isTree()) return error.Corrupt;
        s.n_fids = try r.value(u32);
        if (s.n_fids > node_max) return error.Corrupt;
        for (0..s.n_fids) |_| {
            const f = try r.value(Fid);
            if (!f.used or f.node >= node_max or s.nodes[f.node].state == .free or s.findFid(f.fid) != null) return error.Corrupt;
            s.fids[s.freeSlot(f.fid)] = f;
        }
        if (!s.counted()) return error.Corrupt;
        // The hash buckets, and the free list, lowest first (as `init` makes it).
        s.free_nodes = none;
        var i: u32 = node_max;
        while (i > 0) {
            i -= 1;
            s.nodes[i].next = none;
            switch (s.nodes[i].state) {
                .linked => if (i != 0) s.hash(i),
                .detached => {},
                .free => {
                    s.nodes[i].next = s.free_nodes;
                    s.free_nodes = i;
                },
            }
        }
    }

    /// Whether every node (of a snapshot) is below the root: its parents are nodes too, and lead there.
    fn isTree(s: *const Server) bool {
        if (s.nodes[0].state == .free) return false;
        var below: std.StaticBitSet(node_max) = .initEmpty();
        below.set(0);
        for (&s.nodes, 0..) |*node, first| {
            if (node.state == .free) continue;
            // Up to a node known to be below the root (or in a loop, for as many steps as there are
            // nodes), then the same way again to mark it.
            var i = first;
            var steps: u32 = 0;
            while (!below.isSet(i)) : (steps += 1) {
                i = s.nodes[i].parent;
                if (steps == node_max or i >= node_max or s.nodes[i].state == .free) return false;
            }
            i = first;
            while (!below.isSet(i)) : (i = s.nodes[i].parent) below.set(i);
        }
        return true;
    }

    /// Whether every node (of a snapshot) counts the fids and the nodes that point to it (the root one
    /// more), and its open fids, as they are: `release` lets go of it by them. (It counts in `next`,
    /// before the nodes are in their buckets.)
    fn counted(s: *Server) bool {
        for (&s.nodes) |*n| n.next = 0;
        for (s.nodes[1..]) |*n| if (n.state != .free) {
            s.nodes[n.parent].next += 1;
        };
        for (&s.fids) |*f| if (f.used) {
            s.nodes[f.node].next += 1;
        };
        s.nodes[0].next += 1;
        for (&s.nodes) |*n| if (n.state != .free and n.refs != n.next) return false;
        for (&s.nodes) |*n| n.next = 0;
        for (&s.fids) |*f| if (f.used and f.open) {
            s.nodes[f.node].next += 1;
        };
        for (&s.nodes) |*n| if (n.state != .free and n.opens != n.next) return false;
        return true;
    }

    /// Clunks every fid (a new session, or the device was reset).
    pub fn reset(s: *Server) void {
        const stats = s.stats;
        s.clear();
        s.stats = stats;
    }

    /// Makes `name` a share of the root, or sets whether it's read-only ("": the root's own). False if it
    /// can't have that name or there are too many. What the guest had by that name is gone: it was
    /// another folder's. Between requests, like `unshare`.
    pub fn share(s: *Server, name: []const u8, read_only: bool) bool {
        if (name.len == 0) {
            s.read_only = read_only;
            return true;
        }
        if (s.shareAt(name)) |i| {
            s.shares[i].read_only = read_only;
            return true;
        }
        if (!validName(name) or name.len > max_name or s.n_shares == max_shares) return false;
        const sh = &s.shares[s.n_shares];
        sh.* = .{ .len = @intCast(name.len), .read_only = read_only };
        @memcpy(sh.name[0..name.len], name);
        s.n_shares += 1;
        if (s.lookup(0, name)) |c| s.detach(c);
        return true;
    }

    /// The root has no share `name` any more: the fids of its files answer ENOENT. (Also for one that a
    /// snapshot's guest had and the machine now hasn't.)
    pub fn unshare(s: *Server, name: []const u8) void {
        if (s.shareAt(name)) |i| {
            s.n_shares -= 1;
            s.shares[i] = s.shares[s.n_shares];
        }
        if (s.lookup(0, name)) |c| s.detach(c);
    }

    /// The share whose directory the first name of `path` is, or null: the root's own.
    fn shareAt(s: *const Server, path: []const u8) ?usize {
        const first = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
        for (s.shares[0..s.n_shares], 0..) |*sh, i| if (std.mem.eql(u8, sh.nameOf(), first)) return i;
        return null;
    }

    fn readOnly(s: *const Server, path: []const u8) bool {
        return if (s.shareAt(path)) |i| s.shares[i].read_only else s.read_only;
    }

    /// Whether the shares allow `op`: nothing writes to a read-only one, moves or links between two, or
    /// makes, moves or removes a share's own directory.
    fn permit(s: *const Server, op: Op) Error!void {
        const own = s.isShare(op.path);
        switch (op.kind) {
            .forget, .stat, .walk, .read, .readdir, .fsync, .close, .statfs, .readlink, .xattrwalk, .xattrread => return,
            // (Into the value kept for the fid; `xattrcreate` and `xattrclunk` have the file.)
            .xattrwrite => return,
            .write, .truncate, .setattr, .xattrcreate, .xattrclunk => {},
            .create => if (own) return if (op.flags & Op.create_excl != 0) error.Exists else error.IsDir,
            .mkdir, .symlink, .mknod => if (own) return error.Exists,
            .remove => if (own) return error.Busy,
            .rename, .link => {
                if (s.isShare(op.path2)) return if (op.kind == .link) error.Exists else error.Busy;
                if (own) return error.Busy;
                if (s.shareAt(op.path) != s.shareAt(op.path2)) return error.OtherShare;
            },
        }
        if (s.readOnly(op.path)) return error.ReadOnly;
    }

    /// Whether `path` is a share's own directory.
    fn isShare(s: *const Server, path: []const u8) bool {
        return std.mem.indexOfScalar(u8, path, '/') == null and s.shareAt(path) != null;
    }

    /// Takes a request (a whole message): returns the reply's length in `reply`, or an operation
    /// for the host. `req` must stay as it is until `finish`.
    pub fn handle(s: *Server, req: []const u8, reply: []u8) Outcome {
        s.phase = .start;
        s.stats.requests += 1;
        const out = s.dispatch(req, reply);
        if (out == .host) s.stats.host_ops += 1;
        return out;
    }

    /// The host carried out `op`: returns the reply's length in `reply`.
    pub fn finish(s: *Server, req: []const u8, reply: []u8) usize {
        s.phase = .finish;
        return switch (s.dispatch(req, reply)) {
            .reply => |n| n,
            .host => unreachable,
        };
    }

    const Step = union(enum) { host, reply: u8 };

    fn dispatch(s: *Server, req: []const u8, reply: []u8) Outcome {
        // Too short to say which request it is: nothing to answer.
        if (req.len < header_len or reply.len < io_header) return .{ .reply = 0 };
        const size = std.mem.readInt(u32, req[0..4], .little);
        const kind = req[4];
        const tag = std.mem.readInt(u16, req[5..7], .little);
        var w: Writer = .{ .buf = reply[0..@min(reply.len, s.msize)], .at = header_len };
        const step: Error!Step = if (size < header_len or size > req.len)
            error.Malformed
        else blk: {
            var r: Reader = .{ .buf = req[0..size], .at = header_len };
            break :blk s.message(kind, &r, &w);
        };
        const r_type: u8 = if (step) |st| switch (st) {
            .host => return .{ .host = &s.op },
            .reply => |t| t,
        } else |err| blk: {
            s.stats.errors += 1;
            w.at = header_len;
            w.int(u32, s.errnoOf(err)) catch unreachable;
            break :blk T.lerror + 1;
        };
        std.mem.writeInt(u32, reply[0..4], @intCast(w.at), .little);
        reply[4] = r_type;
        std.mem.writeInt(u16, reply[5..7], tag, .little);
        return .{ .reply = w.at };
    }

    fn errnoOf(s: *const Server, err: Error) u32 {
        return switch (err) {
            error.Malformed, error.Invalid => E.inval,
            error.Range => E.range,
            error.BadFid => E.badf,
            error.NoEnt => E.noent,
            error.NotDir => E.notdir,
            error.IsDir => E.isdir,
            error.NameTooLong => E.nametoolong,
            error.TooMany => E.nfile,
            error.Busy => E.busy,
            error.Perm => E.perm,
            error.NotSupported => E.opnotsupp,
            error.ReadOnly => E.rofs,
            error.OtherShare => E.xdev,
            error.Exists => E.exist,
            error.Host => if (s.op.err != 0) s.op.err else E.io,
        };
    }

    fn message(s: *Server, kind: u8, r: *Reader, w: *Writer) Error!Step {
        return switch (kind) {
            T.version => s.version(r, w),
            T.attach => s.attach(r, w),
            T.walk => s.walk(r, w),
            T.getattr => s.getattr(r, w),
            T.setattr => s.setattr(r),
            T.symlink => s.symlink(r, w),
            T.mknod => s.mknod(r, w),
            T.readlink => s.readlink(r, w),
            T.lopen => s.lopen(r, w),
            T.lcreate => s.lcreate(r, w),
            T.read => s.read(r, w),
            T.write => s.write(r, w),
            T.readdir => s.readdir(r, w),
            T.mkdir => s.mkdir(r, w),
            T.unlinkat => s.unlinkat(r),
            T.remove => s.remove(r),
            T.renameat => s.renameat(r),
            T.rename => s.rename(r),
            T.statfs => s.statfs(r, w),
            T.fsync => s.fsync(r),
            T.clunk => s.clunk(r),
            T.flush => .{ .reply = T.flush + 1 },
            T.lock => s.lock(r, w),
            T.getlock => s.getlock(r, w),
            T.link => s.hardLink(r),
            T.xattrwalk => s.xattrwalk(r, w),
            T.xattrcreate => s.xattrcreate(r),
            else => error.NotSupported,
        };
    }

    // The steps of a request: `start` describes the host's operation; `finish` (the same
    // request again, checked the same way) takes its results.

    fn call(s: *Server, op: Op) Error!Step {
        try s.permit(op);
        s.op = op;
        return .host;
    }

    fn hostResult(s: *const Server) Error!void {
        if (s.op.err != 0) return error.Host;
    }

    fn version(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const msize = try r.int(u32);
        const v = try r.str();
        const known = std.mem.eql(u8, v, "9P2000.L");
        if (s.phase == .start) {
            s.reset();
            if (known) return s.call(.{ .kind = .forget });
        }
        s.msize = std.math.clamp(msize, min_msize, max_msize);
        try w.int(u32, s.msize);
        try w.str(if (known) "9P2000.L" else "unknown");
        return .{ .reply = T.version + 1 };
    }

    fn attach(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const fid = try r.int(u32);
        _ = try r.int(u32); // afid
        _ = try r.str(); // uname
        _ = try r.str(); // aname
        const uid = try r.int(u32); // n_uname
        if (s.findFid(fid) != null) return error.BadFid;
        if (s.phase == .start) return s.call(.{ .kind = .stat });
        try s.hostResult();
        if (s.op.attrs[0].kind != .dir) return error.NotDir;
        _ = try s.putFid(fid, 0, if (uid == no_uname) 0 else uid);
        try w.qid(s.qidOf(0));
        return .{ .reply = T.attach + 1 };
    }

    fn walk(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const newfid = try r.int(u32);
        const n = try r.int(u16);
        if (n > max_walk) return error.Invalid;
        var names: [max_walk][]const u8 = undefined;
        for (names[0..n]) |*name| {
            name.* = try r.str();
            if (name.len == 0 or name.len > max_name or std.mem.indexOfAny(u8, name.*, "/\x00") != null) return error.Invalid;
        }
        if (newfid != f.fid and s.findFid(newfid) != null) return error.BadFid;
        const from = f.node;
        if (n == 0) {
            try s.setFid(f, newfid, from);
            try w.int(u16, 0);
            return .{ .reply = T.walk + 1 };
        }
        if (s.phase == .start) {
            const path = try s.pathOf(from, 0);
            var joined: Writer = .{ .buf = &s.paths[1] };
            for (names[0..n], 0..) |name, i| {
                if (i > 0) try s.append(&joined, "/");
                try s.append(&joined, name);
            }
            return s.call(.{ .kind = .walk, .path = path, .path2 = joined.buf[0..joined.at] });
        }
        const found = @min(s.op.n, n);
        if (found == 0) {
            if (s.op.err == 0) s.op.err = E.noent;
            return error.Host;
        }
        // The qids, from the paths on the way (paths[0] still holds the start).
        var path: Writer = .{ .buf = &s.paths[0], .at = s.op.path.len };
        try w.int(u16, @intCast(found));
        var node = from;
        // If the walk fails, the nodes made on the way go (they have no references yet).
        errdefer if (node != none) {
            s.retain(node);
            s.release(node);
        };
        for (names[0..found], 0..) |name, i| {
            const kind = s.op.attrs[i].kind;
            if (std.mem.eql(u8, name, "..")) {
                path.at = std.mem.lastIndexOfScalar(u8, path.buf[0..path.at], '/') orelse 0;
            } else if (!std.mem.eql(u8, name, ".")) {
                if (path.at > 0) try s.append(&path, "/");
                try s.append(&path, name);
            }
            const ino = s.op.attrs[i].ino;
            const qid = if (ino != 0) ino else pathHash(path.buf[0..path.at]);
            try w.qid(.{ .kind = kind, .path = qid });
            // Nodes only when the whole walk succeeded (newfid gets the last one).
            if (found < n or node == none) continue;
            node = s.walkStep(node, name, kind, qid, ino != 0);
        }
        if (found < n) return .{ .reply = T.walk + 1 };
        if (node == none) return error.TooMany; // (walkStep let go of the ones made on the way)
        try s.setFid(f, newfid, node);
        return .{ .reply = T.walk + 1 };
    }

    /// The node for `name` under `node` (made if needed, with this kind and qid path; an existing
    /// one takes the qid path if it's a hard link's, `shared`), or `none`.
    fn walkStep(s: *Server, node: u32, name: []const u8, kind: Kind, qid: u64, shared: bool) u32 {
        if (std.mem.eql(u8, name, ".")) return node;
        if (std.mem.eql(u8, name, "..")) {
            // `node` may be one this walk made: it goes if nothing else holds it, the parent stays
            // (without the reference, like every node of the walk until newfid has the last).
            const parent = s.nodes[node].parent;
            s.retain(parent);
            s.retain(node);
            s.release(node);
            s.nodes[parent].refs -= 1;
            return parent;
        }
        if (s.lookup(node, name)) |c| {
            s.nodes[c].kind = kind;
            if (shared) s.nodes[c].qid = qid;
            return c;
        }
        return s.insert(node, name, kind, qid) orelse {
            // Nodes made earlier in this walk have no references yet: drop them.
            s.retain(node);
            s.release(node);
            return none;
        };
    }

    fn getattr(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        _ = try r.int(u64); // request mask
        if (s.phase == .start) return s.call(.{ .kind = .stat, .path = try s.pathOf(f.node, 0) });
        try s.hostResult();
        const a = s.op.attrs[0];
        if (a.kind == .none) return error.NoEnt;
        const node = &s.nodes[f.node];
        node.kind = a.kind;
        if (a.ino != 0) node.qid = a.ino;
        const dir = a.kind == .dir;
        const size: u64 = if (dir) block else a.size;
        try w.int(u64, getattr_basic);
        try w.qid(s.qidOf(f.node));
        try w.int(u32, modeOf(a));
        try w.int(u32, a.uid);
        try w.int(u32, a.gid);
        try w.int(u64, if (a.nlink != 0) a.nlink else if (dir) 2 else 1);
        try w.int(u64, a.rdev);
        try w.int(u64, size);
        try w.int(u64, block); // blksize
        try w.int(u64, std.math.divCeil(u64, size, 512) catch unreachable);
        for ([_]Time{ a.atime, a.mtime, a.ctime }) |t| {
            try w.int(u64, t.sec);
            try w.int(u64, @min(t.nsec, 999_999_999));
        }
        for (0..4) |_| try w.int(u64, 0); // btime, gen, data_version
        return .{ .reply = T.getattr + 1 };
    }

    /// The mode the guest sees: the host's, with the file type of its kind.
    fn modeOf(a: Attr) u32 {
        const kind_mode: u32 = switch (a.kind) {
            .dir => dir_mode,
            .symlink => symlink_mode,
            else => file_mode,
        };
        if (a.mode == 0) return kind_mode;
        // A special file's type is its own; the others' follow the kind.
        const ifmt = if (a.kind == .special) a.mode & s_ifmt else kind_mode & s_ifmt;
        return ifmt | (a.mode & 0o7777);
    }

    fn setattr(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const valid = try r.int(u32);
        const mode = try r.int(u32);
        const uid = try r.int(u32);
        const gid = try r.int(u32);
        const size = try r.int(u64);
        const atime: Time = .{ .sec = try r.int(u64), .nsec = @truncate(try r.int(u64)) };
        const mtime: Time = .{ .sec = try r.int(u64), .nsec = @truncate(try r.int(u64)) };
        const known = setattr_mode | setattr_uid | setattr_gid | setattr_size | setattr_atime | setattr_mtime | setattr_ctime;
        if (valid & known == 0) return .{ .reply = T.setattr + 1 };
        if (valid & setattr_size != 0 and s.nodes[f.node].kind == .dir) return error.IsDir;
        if (s.phase == .start) return s.call(.{
            .kind = .setattr,
            .path = try s.pathOf(f.node, 0),
            .valid = valid,
            .mode = mode,
            .uid = uid,
            .gid = gid,
            .offset = size,
            .atime = atime,
            .mtime = mtime,
        });
        try s.hostResult();
        return .{ .reply = T.setattr + 1 };
    }

    fn symlink(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const target = try r.str();
        const gid = try r.int(u32);
        if (target.len == 0) return error.NoEnt;
        if (target.len > max_path / 2 or std.mem.indexOfScalar(u8, target, 0) != null) return error.NameTooLong;
        const path = try s.childPath(f.node, name, 0);
        if (s.phase == .start) return s.call(.{ .kind = .symlink, .path = path, .path2 = target, .uid = f.uid, .gid = gid, .mode = symlink_mode });
        try s.hostResult();
        try w.qid(.{ .kind = .symlink, .path = pathHash(path) });
        return .{ .reply = T.symlink + 1 };
    }

    fn mknod(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const mode = try r.int(u32);
        const major = try r.int(u32);
        const minor = try r.int(u32);
        const gid = try r.int(u32);
        const kind: Kind = switch (mode & s_ifmt) {
            0o100000 => .file,
            0o010000, 0o020000, 0o060000, 0o140000 => .special,
            else => return error.Invalid,
        };
        const path = try s.childPath(f.node, name, 0);
        // Linux's new_encode_dev.
        const rdev: u64 = (minor & 0xff) | (@as(u64, major & 0xfff) << 8) | (@as(u64, minor & ~@as(u32, 0xff)) << 12);
        if (s.phase == .start) return s.call(.{ .kind = .mknod, .path = path, .mode = mode, .rdev = rdev, .uid = f.uid, .gid = gid });
        try s.hostResult();
        try w.qid(.{ .kind = kind, .path = pathHash(path) });
        return .{ .reply = T.mknod + 1 };
    }

    fn readlink(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        if (s.nodes[f.node].kind != .symlink) return error.Invalid;
        const room = @min(w.buf.len - header_len - 2, max_path);
        const out = w.buf[header_len + 2 ..][0..room];
        if (s.phase == .start) return s.call(.{ .kind = .readlink, .path = try s.pathOf(f.node, 0), .count = @intCast(room), .out = out });
        try s.hostResult();
        const n = @min(s.op.n, room);
        try w.int(u16, @intCast(n));
        w.at += n;
        return .{ .reply = T.readlink + 1 };
    }

    fn lopen(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const flags = try r.int(u32);
        const node = &s.nodes[f.node];
        if (node.kind == .dir and flags & o_accmode != 0) return error.IsDir;
        if (node.kind == .file and flags & o_directory != 0) return error.NotDir;
        // (Here, as on any file system, and not at the first write.)
        if (s.phase == .start and node.kind == .file and flags & o_accmode != 0) {
            if (s.pathOf(f.node, 0)) |path| {
                if (s.readOnly(path)) return error.ReadOnly;
            } else |_| {}
        }
        if (node.kind == .file and flags & o_trunc != 0 and flags & o_accmode != 0) {
            if (s.phase == .start) return s.call(.{ .kind = .truncate, .path = try s.pathOf(f.node, 0) });
            try s.hostResult();
        }
        s.markOpen(f);
        try w.qid(s.qidOf(f.node));
        try w.int(u32, 0); // iounit: the client's msize
        return .{ .reply = T.lopen + 1 };
    }

    fn lcreate(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const flags = try r.int(u32);
        const mode = try r.int(u32);
        const gid = try r.int(u32);
        const dir = f.node;
        const path = try s.childPath(dir, name, 0);
        if (s.phase == .start) {
            var cf: u32 = 0;
            if (flags & o_excl != 0) cf |= Op.create_excl;
            if (flags & o_trunc != 0) cf |= Op.create_trunc;
            return s.call(.{ .kind = .create, .path = path, .flags = cf, .mode = mode, .uid = f.uid, .gid = gid });
        }
        try s.hostResult();
        const child = s.lookup(dir, name) orelse s.insert(dir, name, .file, pathHash(path)) orelse return error.TooMany;
        s.nodes[child].kind = .file;
        s.retain(child);
        if (f.open) s.nodes[dir].opens -= 1;
        f.node = child;
        f.open = false;
        s.release(dir);
        s.markOpen(f);
        try w.qid(s.qidOf(child));
        try w.int(u32, 0);
        return .{ .reply = T.lcreate + 1 };
    }

    fn read(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const offset = try r.int(u64);
        const count = try r.int(u32);
        const value = f.xattr == .read;
        if (f.xattr == .write) return error.BadFid;
        if (!value and s.nodes[f.node].kind == .dir) return error.IsDir;
        const n = @min(count, w.buf.len - io_header);
        const out = w.buf[io_header..][0..n];
        if (s.phase == .start) {
            if (value) return s.call(.{ .kind = .xattrread, .fid = f.fid, .offset = offset, .count = @intCast(n), .out = out });
            return s.call(.{ .kind = .read, .path = try s.pathOf(f.node, 0), .offset = offset, .count = @intCast(n), .out = out });
        }
        try s.hostResult();
        const got = @min(s.op.n, n);
        if (!value) s.stats.read_bytes += got;
        try w.int(u32, got);
        w.at += got;
        return .{ .reply = T.read + 1 };
    }

    fn write(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const offset = try r.int(u64);
        const count = try r.int(u32);
        const data = try r.bytes(count);
        const value = f.xattr == .write;
        if (f.xattr == .read) return error.BadFid;
        if (!value and s.nodes[f.node].kind == .dir) return error.IsDir;
        if (s.phase == .start) {
            if (value) return s.call(.{ .kind = .xattrwrite, .fid = f.fid, .offset = offset, .count = count, .in = data });
            return s.call(.{ .kind = .write, .path = try s.pathOf(f.node, 0), .offset = offset, .count = count, .in = data });
        }
        try s.hostResult();
        const n = @min(s.op.n, count);
        if (!value) s.stats.written_bytes += n;
        try w.int(u32, n);
        return .{ .reply = T.write + 1 };
    }

    fn readdir(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const offset = try r.int(u64);
        const count = try r.int(u32);
        if (s.nodes[f.node].kind != .dir) return error.NotDir;
        const budget = @min(count, w.buf.len - io_header);
        // Entry 0 is ".", 1 "..", then the host's from index 0; an entry's offset is the next one's.
        const dots = [_][]const u8{ ".", ".." };
        var dot_bytes: usize = 0;
        var n_dots: usize = 0;
        if (offset < 2) {
            for (dots[@intCast(offset)..]) |d| {
                if (dot_bytes + 24 + d.len > budget) break;
                dot_bytes += 24 + d.len;
                n_dots += 1;
            }
            if (n_dots == 0) return error.Invalid;
        }
        // Room for the host's entries only after both dots.
        const ask_host = offset + n_dots >= 2;
        const first = if (offset < 2) 0 else offset - 2;
        if (s.phase == .start and ask_host) {
            return s.call(.{ .kind = .readdir, .path = try s.pathOf(f.node, 0), .offset = first, .count = @intCast(budget - dot_bytes), .out = &s.scratch });
        }
        if (ask_host) try s.hostResult();
        const count_at = w.at;
        try w.int(u32, 0);
        for (dots[@intCast(@min(offset, 2))..][0..n_dots], @intCast(@min(offset, 2))..) |d, i| {
            const node = if (i == 0) f.node else s.nodes[f.node].parent;
            try s.dirent(w, s.qidOf(node), i + 1, d);
        }
        if (!ask_host) s.op.n = 0;
        var at: usize = 0;
        for (0..s.op.n) |i| {
            if (s.scratch.len - at < 2) break;
            const kind: Kind = switch (s.scratch[at]) {
                2 => .dir,
                3 => .symlink,
                4 => .special,
                else => .file,
            };
            const len = s.scratch[at + 1];
            if (s.scratch.len - at - 2 < len) break;
            const name = s.scratch[at + 2 ..][0..len];
            at += 2 + len;
            if (w.buf.len - w.at < 24 + len or w.at - count_at - 4 + 24 + len > budget) break;
            const child_path = s.childPath(f.node, name, 1) catch continue;
            try s.dirent(w, .{ .kind = kind, .path = pathHash(child_path) }, first + i + 3, name);
        }
        std.mem.writeInt(u32, w.buf[count_at..][0..4], @intCast(w.at - count_at - 4), .little);
        return .{ .reply = T.readdir + 1 };
    }

    fn dirent(_: *Server, w: *Writer, q: Qid, next: u64, name: []const u8) Error!void {
        try w.qid(q);
        try w.int(u64, next);
        try w.int(u8, switch (q.kind) {
            .dir => dt_dir,
            .symlink => dt_lnk,
            .special => dt_unknown,
            else => dt_reg,
        });
        try w.str(name);
    }

    fn mkdir(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const mode = try r.int(u32);
        const gid = try r.int(u32);
        const path = try s.childPath(f.node, name, 0);
        if (s.phase == .start) return s.call(.{ .kind = .mkdir, .path = path, .mode = mode, .uid = f.uid, .gid = gid });
        try s.hostResult();
        try w.qid(.{ .kind = .dir, .path = pathHash(path) });
        return .{ .reply = T.mkdir + 1 };
    }

    fn unlinkat(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const flags = try r.int(u32);
        const path = try s.childPath(f.node, name, 0);
        if (s.phase == .start) return s.call(.{ .kind = .remove, .path = path, .flags = if (flags & at_removedir != 0) Op.remove_dir else 0 });
        try s.hostResult();
        if (s.lookup(f.node, name)) |c| s.detach(c);
        return .{ .reply = T.unlinkat + 1 };
    }

    fn remove(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const node = f.node;
        // The fid goes in any case.
        const step_or_err: Error!Step = blk: {
            if (node == 0) break :blk error.Busy;
            const path = s.pathOf(node, 0) catch |err| break :blk err;
            if (s.phase == .start) {
                break :blk s.call(.{ .kind = .remove, .path = path, .flags = if (s.nodes[node].kind == .dir) Op.remove_dir else 0 });
            }
            s.hostResult() catch |err| break :blk err;
            s.detach(node);
            break :blk .{ .reply = T.remove + 1 };
        };
        if (step_or_err) |step| {
            if (step == .host) return step;
        } else |_| {}
        s.clunkFid(f);
        return step_or_err;
    }

    fn renameat(s: *Server, r: *Reader) Error!Step {
        const old_dir = (try s.fidOf(try r.int(u32))).node;
        const old_name = try r.str();
        const new_dir = (try s.fidOf(try r.int(u32))).node;
        const new_name = try r.str();
        return s.move(old_dir, old_name, new_dir, new_name, T.renameat + 1);
    }

    fn rename(s: *Server, r: *Reader) Error!Step {
        const node = (try s.fidOf(try r.int(u32))).node;
        const new_dir = (try s.fidOf(try r.int(u32))).node;
        const new_name = try r.str();
        if (node == 0 or s.nodes[node].state != .linked) return error.Busy;
        const n = &s.nodes[node];
        return s.move(n.parent, n.nameOf(), new_dir, new_name, T.rename + 1);
    }

    fn move(s: *Server, old_dir: u32, old_name: []const u8, new_dir: u32, new_name: []const u8, r_type: u8) Error!Step {
        // `old_name` may be a node's own name: copy it before the node changes.
        var name_buf: [max_name]u8 = undefined;
        const from = try s.childPath(old_dir, old_name, 0);
        const to = try s.childPath(new_dir, new_name, 1);
        if (std.mem.eql(u8, from, to)) return .{ .reply = r_type };
        if (to.len > from.len and std.mem.startsWith(u8, to, from) and to[from.len] == '/') return error.Invalid;
        if (s.phase == .start) return s.call(.{ .kind = .rename, .path = from, .path2 = to });
        try s.hostResult();
        @memcpy(name_buf[0..old_name.len], old_name);
        const old = name_buf[0..old_name.len];
        if (s.lookup(new_dir, new_name)) |c| s.detach(c);
        if (s.lookup(old_dir, old)) |c| {
            s.unhash(c);
            s.retain(new_dir);
            const n = &s.nodes[c];
            n.parent = new_dir;
            n.name_len = @intCast(new_name.len);
            @memcpy(n.name[0..new_name.len], new_name);
            n.qid = pathHash(to);
            s.hash(c);
            s.release(old_dir);
        }
        return .{ .reply = r_type };
    }

    fn statfs(s: *Server, r: *Reader, w: *Writer) Error!Step {
        _ = try s.fidOf(try r.int(u32));
        if (s.phase == .start) return s.call(.{ .kind = .statfs });
        try s.hostResult();
        try w.int(u32, v9fs_magic);
        try w.int(u32, block);
        try w.int(u64, s.op.total / block);
        try w.int(u64, s.op.free / block);
        try w.int(u64, s.op.free / block);
        try w.int(u64, 1 << 20); // files
        try w.int(u64, 1 << 20); // free files
        try w.int(u64, 0); // fsid
        try w.int(u32, max_name);
        return .{ .reply = T.statfs + 1 };
    }

    fn fsync(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        if (s.nodes[f.node].kind != .file) return .{ .reply = T.fsync + 1 };
        if (s.phase == .start) return s.call(.{ .kind = .fsync, .path = try s.pathOf(f.node, 0) });
        try s.hostResult();
        return .{ .reply = T.fsync + 1 };
    }

    fn clunk(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        if (f.xattr == .write) return s.setXattr(f);
        const n = &s.nodes[f.node];
        // The last open fid of a file: the host may let go of it.
        if (s.phase == .start and f.open and n.kind == .file and n.opens == 1 and n.state == .linked) {
            if (s.pathOf(f.node, 0)) |path| return s.call(.{ .kind = .close, .path = path }) else |_| {}
        }
        s.clunkFid(f);
        return .{ .reply = T.clunk + 1 };
    }

    fn lock(s: *Server, r: *Reader, w: *Writer) Error!Step {
        _ = try s.fidOf(try r.int(u32));
        _ = try r.bytes(1 + 4 + 8 + 8 + 4); // type, flags, start, length, proc_id
        _ = try r.str(); // client_id
        try w.int(u8, 0); // P9_LOCK_SUCCESS: locks are the guest's own business
        return .{ .reply = T.lock + 1 };
    }

    fn getlock(s: *Server, r: *Reader, w: *Writer) Error!Step {
        _ = try s.fidOf(try r.int(u32));
        _ = try r.int(u8);
        const start = try r.int(u64);
        const length = try r.int(u64);
        const proc_id = try r.int(u32);
        const client_id = try r.str();
        try w.int(u8, 2); // F_UNLCK: nobody else holds it
        try w.int(u64, start);
        try w.int(u64, length);
        try w.int(u32, proc_id);
        try w.str(client_id);
        return .{ .reply = T.getlock + 1 };
    }

    fn hardLink(s: *Server, r: *Reader) Error!Step {
        const dir = (try s.fidOf(try r.int(u32))).node;
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        // No hard links to directories (as on every Linux file system).
        if (s.nodes[f.node].kind == .dir) return error.Perm;
        const from = try s.pathOf(f.node, 0);
        const to = try s.childPath(dir, name, 1);
        if (s.phase == .start) return s.call(.{ .kind = .link, .path = from, .path2 = to });
        try s.hostResult();
        return .{ .reply = T.link + 1 };
    }

    /// The value of an extended attribute (or the list of names, for ""): newfid reads it.
    fn xattrwalk(s: *Server, r: *Reader, w: *Writer) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const newfid = try r.int(u32);
        const name = try r.str();
        if (name.len > max_name) return error.Range;
        if (newfid == f.fid or s.findFid(newfid) != null) return error.BadFid;
        if (s.phase == .start) return s.call(.{ .kind = .xattrwalk, .path = try s.pathOf(f.node, 0), .path2 = name, .fid = newfid });
        try s.hostResult();
        const nf = try s.putFid(newfid, f.node, f.uid);
        nf.xattr = .read;
        try w.int(u64, s.op.n);
        return .{ .reply = T.xattrwalk + 1 };
    }

    /// The fid becomes the attribute's: its writes are the value, set when it's clunked.
    fn xattrcreate(s: *Server, r: *Reader) Error!Step {
        const f = try s.fidOf(try r.int(u32));
        const name = try r.str();
        const size = try r.int(u64);
        const flags = try r.int(u32);
        if (name.len == 0 or name.len > max_name) return error.Range;
        if (size > xattr_max) return error.Range;
        if (f.open or f.xattr != .none) return error.BadFid;
        if (s.phase == .start) return s.call(.{ .kind = .xattrcreate, .path = try s.pathOf(f.node, 0), .path2 = name, .offset = size, .flags = flags, .fid = f.fid });
        try s.hostResult();
        f.xattr = .write;
        return .{ .reply = T.xattrcreate + 1 };
    }

    /// The clunk of an attribute's fid: the host sets what was written. The fid goes in any case.
    fn setXattr(s: *Server, f: *Fid) Error!Step {
        const step: Error!Step = blk: {
            if (s.phase == .start) {
                const path = s.pathOf(f.node, 0) catch |err| break :blk err;
                break :blk s.call(.{ .kind = .xattrclunk, .path = path, .fid = f.fid });
            }
            s.hostResult() catch |err| break :blk err;
            break :blk .{ .reply = T.clunk + 1 };
        };
        if (step) |st| {
            if (st == .host) return st;
        } else |_| {}
        s.clunkFid(f);
        return step;
    }

    // Fids.

    fn home(fid: u32) usize {
        return @as(u32, fid *% 0x9e37_79b1) >> (32 - @ctz(@as(u32, fid_slots)));
    }

    fn findFid(s: *Server, fid: u32) ?*Fid {
        var i = home(fid);
        while (s.fids[i].used) : (i = (i + 1) % fid_slots) {
            if (s.fids[i].fid == fid) return &s.fids[i];
        }
        return null;
    }

    fn fidOf(s: *Server, fid: u32) Error!*Fid {
        return s.findFid(fid) orelse error.BadFid;
    }

    /// Where a new fid `fid` goes (they are never more than half the slots).
    fn freeSlot(s: *const Server, fid: u32) usize {
        var i = home(fid);
        while (s.fids[i].used) i = (i + 1) % fid_slots;
        return i;
    }

    /// A new fid for `node` (which it retains), of user `uid`.
    fn putFid(s: *Server, fid: u32, node: u32, uid: u32) Error!*Fid {
        if (s.n_fids == node_max) return error.TooMany;
        const i = s.freeSlot(fid);
        s.fids[i] = .{ .fid = fid, .node = node, .uid = uid, .used = true };
        s.n_fids += 1;
        s.retain(node);
        return &s.fids[i];
    }

    /// Points `newfid` (`f` itself, or a new fid) at `node`.
    fn setFid(s: *Server, f: *Fid, newfid: u32, node: u32) Error!void {
        if (newfid != f.fid) {
            _ = try s.putFid(newfid, node, f.uid);
            return;
        }
        if (node == f.node) return;
        s.retain(node);
        if (f.open) s.nodes[f.node].opens -= 1;
        s.release(f.node);
        f.node = node;
        f.open = false;
    }

    fn markOpen(s: *Server, f: *Fid) void {
        if (f.open) return;
        f.open = true;
        s.nodes[f.node].opens += 1;
    }

    fn clunkFid(s: *Server, f: *Fid) void {
        if (f.open) s.nodes[f.node].opens -= 1;
        s.release(f.node);
        // Backward-shift deletion keeps the probe sequences whole.
        var i: usize = @intCast((@intFromPtr(f) - @intFromPtr(&s.fids)) / @sizeOf(Fid));
        s.fids[i].used = false;
        s.n_fids -= 1;
        var j = i;
        while (true) {
            j = (j + 1) % fid_slots;
            if (!s.fids[j].used) break;
            const k = home(s.fids[j].fid);
            const stays = if (i <= j) (k > i and k <= j) else (k > i or k <= j);
            if (stays) continue;
            s.fids[i] = s.fids[j];
            s.fids[j].used = false;
            i = j;
        }
    }

    pub fn fidCount(s: *const Server) u32 {
        return s.n_fids;
    }

    // The name tree.

    fn bucket(parent: u32, name: []const u8) usize {
        return @intCast((std.hash.Fnv1a_64.hash(name) ^ @as(u64, parent) *% 0x9e37_79b9_7f4a_7c15) % node_max);
    }

    fn lookup(s: *const Server, parent: u32, name: []const u8) ?u32 {
        var i = s.buckets[bucket(parent, name)];
        while (i != none) : (i = s.nodes[i].next) {
            const n = &s.nodes[i];
            if (n.parent == parent and std.mem.eql(u8, n.nameOf(), name)) return i;
        }
        return null;
    }

    /// A new node without references (its parent retained), or null if there is no room.
    fn insert(s: *Server, parent: u32, name: []const u8, kind: Kind, qid: u64) ?u32 {
        const i = s.free_nodes;
        if (i == none) return null;
        const n = &s.nodes[i];
        s.free_nodes = n.next;
        n.* = .{ .parent = parent, .next = none, .refs = 0, .opens = 0, .qid = qid, .kind = kind, .state = .linked, .name_len = @intCast(name.len), .name = undefined };
        @memcpy(n.name[0..name.len], name);
        s.hash(i);
        s.retain(parent);
        return i;
    }

    fn hash(s: *Server, i: u32) void {
        const n = &s.nodes[i];
        const b = bucket(n.parent, n.nameOf());
        n.next = s.buckets[b];
        s.buckets[b] = i;
    }

    fn unhash(s: *Server, i: u32) void {
        const n = &s.nodes[i];
        var link = &s.buckets[bucket(n.parent, n.nameOf())];
        while (link.* != i) link = &s.nodes[link.*].next;
        link.* = n.next;
        n.next = none;
    }

    /// The file is gone (removed, or replaced by a rename): fids to it stay, its path doesn't.
    fn detach(s: *Server, i: u32) void {
        if (s.nodes[i].state != .linked) return;
        s.unhash(i);
        s.nodes[i].state = .detached;
    }

    fn retain(s: *Server, i: u32) void {
        s.nodes[i].refs += 1;
    }

    fn release(s: *Server, node: u32) void {
        var i = node;
        while (i != 0) {
            const n = &s.nodes[i];
            n.refs -= 1;
            if (n.refs > 0) return;
            if (n.state == .linked) s.unhash(i);
            const parent = n.parent;
            n.state = .free;
            n.next = s.free_nodes;
            s.free_nodes = i;
            i = parent;
        }
        s.nodes[0].refs -= 1;
    }

    pub fn nodeCount(s: *const Server) u32 {
        var n: u32 = 0;
        for (&s.nodes) |*x| {
            if (x.state != .free) n += 1;
        }
        return n;
    }

    fn qidOf(s: *const Server, i: u32) Qid {
        return .{ .kind = s.nodes[i].kind, .path = s.nodes[i].qid };
    }

    fn append(_: *Server, w: *Writer, bytes: []const u8) Error!void {
        if (w.buf.len - w.at < bytes.len) return error.NameTooLong;
        @memcpy(w.buf[w.at..][0..bytes.len], bytes);
        w.at += bytes.len;
    }

    /// The path of node `i` in path buffer `slot`; NoEnt if it (or a directory above it) is gone.
    fn pathOf(s: *Server, i: u32, slot: u1) Error![]const u8 {
        const buf = &s.paths[slot];
        var end: usize = buf.len;
        var at = i;
        while (at != 0) {
            const n = &s.nodes[at];
            if (n.state != .linked) return error.NoEnt;
            const name = n.nameOf();
            if (end < name.len + 1) return error.NameTooLong;
            end -= name.len;
            @memcpy(buf[end..][0..name.len], name);
            end -= 1;
            buf[end] = '/';
            at = n.parent;
        }
        if (end == buf.len) return buf[0..0];
        // Without the leading '/', at the start of the buffer.
        const len = buf.len - end - 1;
        std.mem.copyForwards(u8, buf[0..len], buf[end + 1 ..]);
        return buf[0..len];
    }

    /// The path of `name` in directory node `dir`, in path buffer `slot`.
    fn childPath(s: *Server, dir: u32, name: []const u8, slot: u1) Error![]const u8 {
        if (!validName(name)) return error.Invalid;
        if (name.len > max_name) return error.NameTooLong;
        if (s.nodes[dir].kind != .dir) return error.NotDir;
        const base = try s.pathOf(dir, slot);
        var w: Writer = .{ .buf = &s.paths[slot], .at = base.len };
        if (base.len > 0) try s.append(&w, "/");
        try s.append(&w, name);
        return w.buf[0..w.at];
    }
};

/// Whether a file or directory can have this name.
fn validName(name: []const u8) bool {
    return name.len != 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and std.mem.indexOfAny(u8, name, "/\x00") == null;
}

/// Called when the driver notified the queue.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

/// A request the device took: its chain and its length (`P9.take`).
pub const Request = struct {
    head: u16,
    /// The bytes the chain holds (more than were copied if it didn't fit).
    len: usize,
    generation: u32,
};

pub const P9 = struct {
    transport: mmio.Transport,
    tag: [max_tag]u8 = @splat(0),
    tag_len: u16 = 0,
    /// Check mode's reference device: chains are taken and answered, the host isn't woken.
    mirror: bool = false,
    on_kick: ?Hook = null,
    /// Bumped by every reset: replies to older requests are dropped.
    generation: u32 = 0,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(p: *P9, mem: queue.Memory, gic: *Gic, irq: u32) void {
        p.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq } };
        p.setBackend();
    }

    fn setBackend(p: *P9) void {
        p.transport.backend = .{
            .ctx = p,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc | f_mount_tag,
            .n_queues = 1,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    /// The mount tag (`mount -t 9p <tag>`), at most `max_tag` bytes.
    pub fn setTag(p: *P9, tag: []const u8) void {
        const n = @min(tag.len, max_tag);
        @memcpy(p.tag[0..n], tag[0..n]);
        p.tag_len = @intCast(n);
    }

    pub fn device(p: *P9, base: u64) Device {
        return p.transport.device(base);
    }

    pub fn reset(p: *P9) void {
        p.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping this
    /// device's own memory, GIC and hook; it becomes a mirror.
    pub fn copyFrom(p: *P9, other: *const P9) void {
        p.transport.regs = other.transport.regs;
        p.tag = other.tag;
        p.tag_len = other.tag_len;
        p.generation = other.generation;
        p.mirror = true;
        p.setBackend();
    }

    /// Snapshots (vm/snapshot.zig): the transport and the generation; the tag is the host's.
    pub fn save(p: *const P9, w: *snapshot.Writer) snapshot.Error!void {
        try p.transport.save(w);
        try w.value(p.generation);
    }

    pub fn load(p: *P9, r: *snapshot.Reader) snapshot.Error!void {
        try p.transport.load(r);
        p.generation = try r.value(u32);
    }

    /// Whether the driver has made a request available that `take` would take.
    pub fn waiting(p: *P9) bool {
        const t = &p.transport;
        if (!t.driverOk()) return false;
        const q = t.queueOf(0) orelse return false;
        return q.available(&t.mem);
    }

    /// Takes the next request: copies the chain's readable part into `out` (as much as fits); null
    /// if there is none. Malformed chains are given back and skipped.
    pub fn take(p: *P9, out: []u8) ?Request {
        const t = &p.transport;
        if (!t.driverOk()) return null;
        const q = t.queueOf(0) orelse return null;
        while (q.pop(&t.mem)) |head| {
            var descs: [2 * queue_max]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            var len: usize = 0;
            for (chain) |d| {
                if (d.write) continue;
                const n = @min(d.len, out.len -| len);
                if (n > 0) {
                    const bytes = t.mem.bytes(d.addr, n) orelse {
                        len = 0;
                        break;
                    };
                    @memcpy(out[len..][0..n], bytes);
                }
                len += d.len;
            }
            return .{ .head = head, .len = len, .generation = p.generation };
        }
        return null;
    }

    /// Writes `bytes` into the writable part of request `r`'s chain (what fits) and gives it back.
    pub fn reply(p: *P9, r: Request, bytes: []const u8) void {
        const t = &p.transport;
        if (r.generation != p.generation or !t.driverOk()) return;
        const q = t.queueOf(0) orelse return;
        var descs: [2 * queue_max]queue.Desc = undefined;
        var written: usize = 0;
        if (q.walk(&t.mem, r.head, &descs)) |chain| {
            for (chain) |d| {
                if (!d.write or written == bytes.len) continue;
                const n = @min(d.len, bytes.len - written);
                const off = t.mem.offset(d.addr, n) orelse break;
                @memcpy(t.mem.ram[@intCast(off)..][0..n], bytes[written..][0..n]);
                t.mem.wrote(off, n);
                written += n;
            }
        } else |_| {}
        t.complete(q, r.head, @intCast(written));
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const p: *P9 = @ptrCast(@alignCast(ctx));
        // struct virtio_9p_config: tag_len, tag.
        if (offset < 2) return @truncate(p.tag_len >> @intCast(8 * offset));
        return if (offset - 2 < p.tag_len) p.tag[offset - 2] else 0;
    }

    fn resetBackend(ctx: *anyopaque) void {
        const p: *P9 = @ptrCast(@alignCast(ctx));
        p.generation +%= 1;
    }

    fn notify(ctx: *anyopaque, _: u32) void {
        const p: *P9 = @ptrCast(@alignCast(ctx));
        if (p.mirror) return;
        if (p.on_kick) |h| h.f(h.ctx);
    }
};

test "Reader and Writer" {
    var buf: [32]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    try w.int(u32, 0x01020304);
    try w.str("abc");
    try w.qid(.{ .kind = .dir, .path = 7 });
    try std.testing.expectEqual(4 + 5 + 13, w.at);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1, 3, 0, 'a', 'b', 'c', qt_dir, 0, 0, 0, 0, 7 }, buf[0..15]);
    var r: Reader = .{ .buf = buf[0..w.at] };
    try std.testing.expectEqual(0x01020304, try r.int(u32));
    try std.testing.expectEqualStrings("abc", try r.str());
    try std.testing.expectEqual(qt_dir, try r.int(u8));
    _ = try r.bytes(12);
    try std.testing.expectError(error.Malformed, r.int(u8));
    // A string longer than what is left.
    var short: Reader = .{ .buf = &.{ 9, 0, 'x' } };
    try std.testing.expectError(error.Malformed, short.str());
    var full: Writer = .{ .buf = buf[0..3] };
    try std.testing.expectError(error.Malformed, full.int(u32, 1));
    try std.testing.expectError(error.Malformed, full.str("xy"));
}

test "P9: requests in, replies out, the mount tag" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var p: P9 = undefined;
    p.init(ram.memory(), &gic, 48);
    p.setTag("share");
    var kicks: u32 = 0;
    const Kick = struct {
        fn f(ctx: *anyopaque) void {
            const k: *u32 = @ptrCast(@alignCast(ctx));
            k.* += 1;
        }
    };
    p.on_kick = .{ .ctx = &kicks, .f = Kick.f };
    const dev = p.device(0x0a00_0000);
    try std.testing.expectEqual(device_id, dev.read(dev.ctx, 0, 0x008, .b32));
    try std.testing.expectEqual(5, dev.read(dev.ctx, 0, 0x100, .b16));
    try std.testing.expectEqual('s', dev.read(dev.ctx, 0, 0x102, .b8));
    try std.testing.expectEqual('e', dev.read(dev.ctx, 0, 0x106, .b8));
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 0x107, .b8));

    const base = 0x4000_0000;
    const t = &p.transport;
    t.regs.queues[0] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00 };
    var out: [64]u8 = undefined;
    try std.testing.expectEqual(null, p.take(&out));
    t.regs.status = mmio.status_driver_ok;
    // A request in two buffers, the reply buffer in two.
    @memcpy(ram.bytes[0x8000..0x8004], "head");
    @memcpy(ram.bytes[0x9000..0x9003], "end");
    ram.desc(base + 0x1000, 0, base + 0x8000, 4, queue.test_flags.next, 1);
    ram.desc(base + 0x1000, 1, base + 0x9000, 3, queue.test_flags.next, 2);
    ram.desc(base + 0x1000, 2, base + 0xa000, 2, queue.test_flags.next | queue.test_flags.write, 3);
    ram.desc(base + 0x1000, 3, base + 0xb000, 16, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[0], 0);
    dev.write(dev.ctx, 0, 0x050, .b32, 0);
    try std.testing.expectEqual(1, kicks);
    const r = p.take(&out).?;
    try std.testing.expectEqual(7, r.len);
    try std.testing.expectEqualStrings("headend", out[0..7]);
    try std.testing.expectEqual(null, p.take(&out));
    p.reply(r, "reply");
    try std.testing.expectEqualStrings("re", ram.bytes[0xa000..0xa002]);
    try std.testing.expectEqualStrings("ply", ram.bytes[0xb000..0xb003]);
    try std.testing.expectEqual(5, ram.memory().read(u32, base + 0x1c08));
    try std.testing.expectEqual(1, ram.memory().read(u16, base + 0x1c02));

    // A request longer than the buffer: what fits is copied, the length says how long it is.
    ram.offer(&t.regs.queues[0], 0);
    const long = p.take(out[0..5]).?;
    try std.testing.expectEqual(7, long.len);
    try std.testing.expectEqualStrings("heade", out[0..5]);
    // A reply after a reset is dropped.
    p.reset();
    t.regs.status = mmio.status_driver_ok;
    t.regs.queues[0] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00, .last_avail = 2, .used_idx = 1 };
    p.reply(long, "late");
    try std.testing.expectEqual(1, ram.memory().read(u16, base + 0x1c02));
    // A mirror doesn't wake the host.
    p.mirror = true;
    dev.write(dev.ctx, 0, 0x050, .b32, 0);
    try std.testing.expectEqual(1, kicks);
}
