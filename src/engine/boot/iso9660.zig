//! Reads files from ISO 9660 filesystems (ECMA-119), for the direct loader: the installers' and
//! live systems' CD and DVD images. Read-only.
//!
//! - Names: Rock Ridge's (with symlinks and relocated directories) if there are any, else Joliet's,
//!   else the plain ones, in lower case and without their version (";1") as Linux shows them.
//!   A path that isn't there as written is found in other case too.
//! - A file is one extent: those of several (more than 4 GiB), interleaved ones and zisofs' compressed
//!   ones aren't read. No kernel is.
//! - El Torito's boot catalog isn't needed: the images for arm64 have the configuration of their
//!   boot loader as a file of this filesystem, and their EFI system partition in the partition table.

const std = @import("std");
const disk = @import("disk.zig");
const Part = disk.Part;
const Error = disk.Error || error{Unsupported};

/// The only size of a logical block (and sector) in use.
const block_size = 2048;
/// The volume descriptors start here.
const first_descriptor = 16;
/// Volume descriptors looked at.
const max_descriptors = 32;
/// The biggest directory read, and the most continuation areas of one record.
const max_directory = 4 << 20;
const max_continuations = 16;
/// A symlink's target, at most (Linux's PATH_MAX), and the symlinks followed in a path.
const max_target = 4096;
const max_links = 16;

pub const Kind = enum { file, dir, symlink, other };

pub const Node = struct {
    block: u32,
    size: u64,
    kind: Kind,
    /// A symlink's target.
    target: []const u8 = "",
    /// A directory that Rock Ridge moved (its record there doesn't have its size).
    moved: bool = false,
    /// Its data isn't in one plain piece.
    unreadable: bool = false,
};

const Names = enum { plain, joliet, rock_ridge };

pub const Fs = struct {
    part: Part,
    gpa: std.mem.Allocator,
    root: Node,
    names: Names,
    /// Where Rock Ridge's fields start in a record's system use area.
    skip: u8 = 0,
    label: [32]u8,
    /// The time the volume was made (or changed), "YYYYMMDDHHMMSSCC", which stands for its UUID.
    time: [16]u8,

    /// The filesystem on `part`, or null if it isn't ISO 9660.
    pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Fs {
        if (part.size < (first_descriptor + 1) * block_size) return null;
        var b: [block_size]u8 = undefined;
        var primary: ?Fs = null;
        var joliet: ?Node = null;
        for (first_descriptor..first_descriptor + max_descriptors) |n| {
            if ((n + 1) * block_size > part.size) break;
            try part.read(n * block_size, &b);
            if (!std.mem.eql(u8, b[1..6], "CD001")) break;
            switch (b[0]) {
                1 => if (primary == null) {
                    if (std.mem.readInt(u16, b[128..130], .little) != block_size) return error.Unsupported;
                    const made = b[813..829];
                    const changed = b[830..846];
                    primary = .{
                        .part = part,
                        .gpa = gpa,
                        .root = try rootOf(&b),
                        .names = .plain,
                        .label = b[40..72].*,
                        .time = if (isTime(changed)) changed.* else if (isTime(made)) made.* else @splat('0'),
                    };
                },
                2 => {
                    // (UCS-2 levels 1 to 3.)
                    const escape = b[88..91];
                    if (escape[0] == '%' and escape[1] == '/' and std.mem.indexOfScalar(u8, "@CE", escape[2]) != null) joliet = try rootOf(&b);
                },
                255 => break,
                else => {},
            }
        }
        var fs = primary orelse return null;
        if (try fs.rockRidge()) |skip| {
            fs.names = .rock_ridge;
            fs.skip = skip;
        } else if (joliet) |root| {
            fs.names = .joliet;
            fs.root = root;
        }
        return fs;
    }

    fn rootOf(descriptor: *const [block_size]u8) Error!Node {
        const r = try Record.parse(descriptor[156..190]);
        if (!r.isDir()) return error.Corrupt;
        return .{ .block = r.block, .size = r.size, .kind = .dir };
    }

    fn isTime(t: *const [16]u8) bool {
        for (t) |c| if (!std.ascii.isDigit(c)) return false;
        return !std.mem.allEqual(u8, t, '0');
    }

    /// Whether the names are Rock Ridge's, which the root directory's own record says: null, or where
    /// their fields start.
    fn rockRidge(fs: *Fs) Error!?u8 {
        var b: [block_size]u8 = undefined;
        if (fs.root.size < 34) return null;
        try fs.block(fs.root.block, &b);
        const r = try Record.parse(&b);
        const use = r.use;
        // (An SP entry goes first, after what CD-ROM XA has there.)
        const at: usize = for ([_]usize{ 0, 14 }) |at| {
            if (use.len >= at + 7 and std.mem.eql(u8, use[at..][0..2], "SP") and use[at + 4] == 0xbe and use[at + 5] == 0xef) break at;
        } else return null;
        const skip = use[at + 6];
        var fields: Fields = .{ .fs = fs, .area = use[at..] };
        while (try fields.next()) |f| {
            if (f.is("ER") or f.is("RR") or f.is("PX")) return skip;
        }
        return null;
    }

    /// The volume's UUID as Linux and GRUB show it ("2025-12-10-11-14-47-00").
    pub fn uuidText(fs: *const Fs, out: *[22]u8) []const u8 {
        const t = &fs.time;
        return std.fmt.bufPrint(out, "{s}-{s}-{s}-{s}-{s}-{s}-{s}", .{ t[0..4], t[4..6], t[6..8], t[8..10], t[10..12], t[12..14], t[14..16] }) catch unreachable;
    }

    pub fn labelText(fs: *const Fs) []const u8 {
        return std.mem.trimEnd(u8, std.mem.sliceTo(&fs.label, 0), " ");
    }

    fn block(fs: *const Fs, n: u64, out: *[block_size]u8) Error!void {
        try fs.part.read(n * block_size, out);
    }

    /// Reads `len` bytes of `node` from `offset` into `dst` (zeros past its end). Metadata
    /// reads, or with `data` file data reads; a null `dst` prefetches.
    pub fn read(fs: *Fs, node: Node, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        const avail = if (offset >= node.size) 0 else @min(len, node.size - offset);
        if (dst) |d| @memset(d[@intCast(avail)..@intCast(len)], 0);
        if (avail == 0) return;
        if (node.unreadable) return error.Unsupported;
        const at = @as(u64, node.block) * block_size + offset;
        const to = if (dst) |d| d[0..@intCast(avail)] else null;
        if (data) return fs.part.readData(at, to, avail);
        try fs.part.read(at, to.?);
    }

    pub const Entry = struct { name: []const u8, node: Node };

    /// The directory's entries, but . and .. .
    pub fn list(fs: *Fs, dir: Node) Error![]Entry {
        var out: std.ArrayList(Entry) = .empty;
        var it = try fs.entries(dir);
        while (try it.next()) |e| try out.append(fs.gpa, .{ .name = try fs.gpa.dupe(u8, e.name), .node = try fs.kept(e.node) });
        return out.items;
    }

    /// The entry of `dir` called `name`, or else in other case.
    fn find(fs: *Fs, dir: Node, name: []const u8) Error!?Node {
        var similar: ?Node = null;
        var it = try fs.entries(dir);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, name)) return try fs.kept(e.node);
            if (similar == null and std.ascii.eqlIgnoreCase(e.name, name)) similar = try fs.kept(e.node);
        }
        return similar;
    }

    /// A node of an iterator's, to keep.
    fn kept(fs: *Fs, node: Node) Error!Node {
        var n = node;
        n.target = try fs.gpa.dupe(u8, node.target);
        return n;
    }

    fn entries(fs: *Fs, dir: Node) Error!Iterator {
        if (dir.kind != .dir) return error.Corrupt;
        var size = dir.size;
        if (dir.moved) {
            var b: [block_size]u8 = undefined;
            try fs.block(dir.block, &b);
            size = (try Record.parse(&b)).size;
        }
        if (size > max_directory) return error.Unsupported;
        return .{ .fs = fs, .start = dir.block, .size = size };
    }

    /// The node at `path` (absolute; symlinks are followed), or null if there is none.
    pub fn lookup(fs: *Fs, path: []const u8) Error!?Node {
        var current = fs.root;
        // What is left to walk, rebuilt when a symlink is followed.
        var rest: []const u8 = path;
        var links: u32 = 0;
        // The directories walked so far (for ..).
        var stack: std.ArrayList(Node) = .empty;
        while (true) {
            rest = std.mem.trimStart(u8, rest, "/");
            if (rest.len == 0) return current;
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const name = rest[0..slash];
            rest = rest[slash..];
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (stack.pop()) |parent| current = parent;
                continue;
            }
            if (current.kind != .dir) return null;
            const next = try fs.find(current, name) orelse return null;
            if (next.kind == .symlink) {
                links += 1;
                if (links > max_links) return null;
                if (next.target.len > 0 and next.target[0] == '/') {
                    current = fs.root;
                    stack.clearRetainingCapacity();
                }
                rest = try std.mem.concat(fs.gpa, u8, &.{ next.target, "/", rest });
                continue;
            }
            try stack.append(fs.gpa, current);
            current = next;
        }
    }
};

/// A directory record.
const Record = struct {
    block: u32,
    size: u32,
    flags: u8,
    interleaved: bool,
    name: []const u8,
    /// The system use area.
    use: []const u8,
    len: usize,

    /// The record at the start of `b`.
    fn parse(b: []const u8) Error!Record {
        if (b.len < 34) return error.Corrupt;
        const len: usize = b[0];
        const name_len: usize = b[32];
        if (len < 34 or len > b.len or 33 + name_len > len) return error.Corrupt;
        const use = 33 + name_len + (name_len + 1) % 2;
        // (An extended attribute record goes before the data.)
        const start = std.math.add(u32, std.mem.readInt(u32, b[2..6], .little), b[1]) catch return error.Corrupt;
        return .{
            .block = start,
            .size = std.mem.readInt(u32, b[10..14], .little),
            .flags = b[25],
            .interleaved = b[26] != 0 or b[27] != 0,
            .name = b[33..][0..name_len],
            .use = if (use < len) b[use..len] else &.{},
            .len = len,
        };
    }

    fn isDir(r: Record) bool {
        return r.flags & 2 != 0;
    }
};

/// The fields in a record's system use area (SUSP), on to its continuation areas.
const Fields = struct {
    fs: *const Fs,
    area: []const u8,
    /// Where the next continuation area is: { block, offset, length }.
    more: ?[3]u32 = null,
    continued: u32 = 0,
    buffer: [block_size]u8 = undefined,

    const Field = struct {
        bytes: []const u8,

        fn is(f: Field, signature: *const [2]u8) bool {
            return std.mem.eql(u8, f.bytes[0..2], signature);
        }
        fn data(f: Field) []const u8 {
            return f.bytes[4..];
        }
        /// The little-endian half of the number at `at` in its data.
        fn number(f: Field, at: usize) Error!u32 {
            if (f.data().len < at + 4) return error.Corrupt;
            return std.mem.readInt(u32, f.data()[at..][0..4], .little);
        }
    };

    fn next(it: *Fields) Error!?Field {
        while (true) {
            // (What is left of an area may be padding.)
            if (it.area.len >= 4 and it.area[2] >= 4 and it.area[2] <= it.area.len and !std.mem.eql(u8, it.area[0..2], "ST")) {
                const f: Field = .{ .bytes = it.area[0..it.area[2]] };
                it.area = it.area[f.bytes.len..];
                if (!f.is("CE")) return f;
                it.more = .{ try f.number(0), try f.number(8), try f.number(16) };
                continue;
            }
            const block, const offset, const len = it.more orelse return null;
            it.more = null;
            it.continued += 1;
            if (it.continued > max_continuations or offset > block_size or len > block_size - offset) return error.Corrupt;
            try it.fs.block(block, &it.buffer);
            it.area = it.buffer[offset..][0..len];
        }
    }
};

const Iterator = struct {
    fs: *Fs,
    start: u32,
    size: u64,
    /// The offset of the next record in the directory, and which block `buffer` is.
    at: u64 = 0,
    loaded: ?u64 = null,
    buffer: [block_size]u8 = undefined,
    /// In the records of a file of several extents.
    several: bool = false,
    /// The last entry's name and symlink target.
    name: [1024]u8 = undefined,
    target: [max_target]u8 = undefined,

    /// The next entry: its name and target are valid until the call after.
    fn next(it: *Iterator) Error!?Fs.Entry {
        while (it.at < it.size) {
            const n = it.at / block_size;
            if (it.loaded != n) {
                try it.fs.block(it.start + n, &it.buffer);
                it.loaded = n;
            }
            const in: usize = @intCast(it.at % block_size);
            // No record crosses a block's end: zeros say that the rest is in the next one.
            if (it.buffer[in] == 0) {
                it.at = (n + 1) * block_size;
                continue;
            }
            const r = try Record.parse(it.buffer[in..]);
            it.at += r.len;
            // (An associated file is something of the file after it.)
            if (r.flags & 4 != 0) continue;
            if (r.name.len == 1 and r.name[0] <= 1) continue;
            const more = r.flags & 0x80 != 0;
            const several = it.several or more;
            it.several = more;
            if (more) continue;
            var node: Node = .{ .block = r.block, .size = r.size, .kind = if (r.isDir()) .dir else .file, .unreadable = several or r.interleaved };
            const name = switch (it.fs.names) {
                .rock_ridge => try it.rockRidge(r, &node) orelse continue,
                .joliet => it.joliet(r.name),
                .plain => it.plain(r.name),
            };
            return .{ .name = name, .node = node };
        }
        return null;
    }

    fn put(it: *Iterator, len: *usize, bytes: []const u8) void {
        const n = @min(bytes.len, it.name.len - len.*);
        @memcpy(it.name[len.*..][0..n], bytes[0..n]);
        len.* += n;
    }

    /// "README.TXT;1" is readme.txt, "BOOT.;1" is boot.
    fn plain(it: *Iterator, raw: []const u8) []const u8 {
        const end = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        const name = std.mem.trimEnd(u8, raw[0..end], ".");
        return std.ascii.lowerString(&it.name, name);
    }

    /// Big-endian UCS-2 as UTF-8.
    fn joliet(it: *Iterator, raw: []const u8) []const u8 {
        var len: usize = 0;
        var k: usize = 0;
        while (k + 2 <= raw.len) : (k += 2) {
            const c = std.mem.readInt(u16, raw[k..][0..2], .big);
            if (c == ';') break;
            var utf8: [3]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &utf8) catch blk: {
                utf8[0] = '?';
                break :blk 1;
            };
            it.put(&len, utf8[0..n]);
        }
        return it.name[0..len];
    }

    /// The record's Rock Ridge name, and what else its fields say into `node`. Null: an entry to skip.
    fn rockRidge(it: *Iterator, r: Record, node: *Node) Error!?[]const u8 {
        var fields: Fields = .{ .fs = it.fs, .area = r.use[@min(it.fs.skip, r.use.len)..] };
        var len: usize = 0;
        var target_len: usize = 0;
        // Whether the next component of the target goes on with the last one.
        var joined = true;
        var moved: ?u32 = null;
        while (try fields.next()) |f| {
            const d = f.data();
            if (f.is("NM")) {
                if (d.len < 1) return error.Corrupt;
                it.put(&len, d[1..]);
            } else if (f.is("PX")) {
                node.kind = switch (try f.number(0) & 0xf000) {
                    0x4000 => if (r.isDir()) .dir else .other,
                    0x8000 => if (r.isDir()) .dir else .file,
                    0xa000 => .symlink,
                    else => .other,
                };
            } else if (f.is("SL")) {
                node.kind = .symlink;
                if (d.len < 1) return error.Corrupt;
                var parts = d[1..];
                while (parts.len >= 2) {
                    const flags = parts[0];
                    const n: usize = parts[1];
                    if (n > parts.len - 2) return error.Corrupt;
                    const root = flags & 8 != 0;
                    const text = if (flags & 2 != 0) "." else if (flags & 4 != 0) ".." else if (root) "/" else parts[2..][0..n];
                    for ([_][]const u8{ if (joined) "" else "/", text }) |s| {
                        if (s.len > it.target.len - target_len) return error.Corrupt;
                        @memcpy(it.target[target_len..][0..s.len], s);
                        target_len += s.len;
                    }
                    joined = root or flags & 1 != 0;
                    parts = parts[2 + n ..];
                }
            } else if (f.is("CL")) {
                moved = try f.number(0);
            } else if (f.is("RE")) {
                // (Where moved directories really are: they are found where they belong.)
                return null;
            } else if (f.is("ZF")) {
                node.unreadable = true;
            }
        }
        node.target = it.target[0..target_len];
        if (moved) |to| node.* = .{ .block = to, .size = 0, .kind = .dir, .moved = true };
        return if (len > 0) it.name[0..len] else it.plain(r.name);
    }
};
