//! Reads files from XFS filesystems, for the direct loader (kernels, initrds and boot
//! configurations). Read-only, and only what finding and reading a file takes.
//!
//! - Version 5 (what mkfs.xfs makes: checksums, sparse inodes, reflink, bigtime, 64-bit extent
//!   counts) and version 4, any block, inode and directory block size.
//! - Files, directories and symlinks in the inode, as an extent list there, or as a B+tree of
//!   extents; holes and unwritten extents read as zeros. Files on a realtime device are refused.
//! - Directories in every form: in the inode, one block, or data blocks with a leaf or node
//!   index. The data blocks are scanned linearly, the index isn't used.
//! - Version 5's checksums of the superblock, inodes and metadata blocks are verified (XFS has
//!   none for file data).
//! - The log is ignored: a filesystem that wasn't unmounted is read as it is on disk, without the
//!   last changes, which may still be only in its log.
//!
//! Everything read is untrusted: every offset, length and count is checked against the block it
//! is in, tree levels have to go down one at a time, a filesystem may make the reader read at
//! most `max_reads` metadata blocks, and allocations are bounded by the block size and by what
//! a directory holds. A malformed filesystem fails with `error.Corrupt`.

const std = @import("std");
const disk = @import("disk.zig");
const Part = disk.Part;
const Error = disk.Error || error{Unsupported};

pub const magic = "XFSB";
/// A B+tree of extents has at most this many levels below its root in the inode
/// (XFS_BTREE_MAXLEVELS is 9).
const max_levels = 9;
/// A filesystem makes the reader read at most this many metadata blocks (a load reads a few
/// dozen), so that a malformed one can't keep it busy.
const max_reads = 1 << 16;
/// A symlink's target is at most this long (XFS_SYMLINK_MAXLEN).
const max_symlink = 1024;
/// Directories hold their entries below this offset; the index is after it.
const dir_data_end = 1 << 35;

// Incompatible features (version 5).
const incompat_ftype = 0x1;
const incompat_spinodes = 0x2;
const incompat_meta_uuid = 0x4;
const incompat_bigtime = 0x8;
const incompat_nrext64 = 0x20;
const incompat_exchrange = 0x40;
const incompat_parent = 0x80;
/// What is understood, or doesn't change how files are found and read. Not: a filesystem that
/// needs xfs_repair (0x10), a metadata directory (0x100) and zoned devices (0x200, 0x400).
const incompat_known = incompat_ftype | incompat_spinodes | incompat_meta_uuid | incompat_bigtime | incompat_nrext64 | incompat_exchrange | incompat_parent;

// Version 4's features: directories version 2 (all since 1999), more features in features2,
// and there the file type in directory entries.
const v4_dirv2 = 0x2000;
const v4_morebits = 0x8000;
const v4_features2_ftype = 0x200;

const diflag_realtime = 0x1;
const diflag2_nrext64 = 0x10;

fn u16be(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn u32be(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

fn u64be(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .big);
}

/// The checksum of `b`, whose own field for it (little-endian, unlike the rest) is at `at` and
/// counts as zero.
pub fn checksum(b: []const u8, at: usize) u32 {
    var c: std.hash.crc.Crc32Iscsi = .init();
    c.update(b[0..at]);
    c.update(&.{ 0, 0, 0, 0 });
    c.update(b[at + 4 ..]);
    return c.final();
}

fn checksumOk(b: []const u8, at: usize) bool {
    return checksum(b, at) == std.mem.readInt(u32, b[at..][0..4], .little);
}

fn sizeOk(size: u32, min: u32, max: u32) bool {
    return size >= min and size <= max and std.math.isPowerOfTwo(size);
}

pub const Kind = enum { file, dir, symlink, other };

pub const Inode = struct {
    ino: u64,
    mode: u16,
    size: u64,
    format: enum { local, extents, btree, other },
    /// Extents in the inode's list.
    extents: u64,
    realtime: bool,
    /// The data fork: the data, the extent list or the B+tree's root.
    fork: []const u8,

    pub fn kind(i: *const Inode) Kind {
        return switch (i.mode & 0xf000) {
            0x8000 => .file,
            0x4000 => .dir,
            0xa000 => .symlink,
            else => .other,
        };
    }
};

/// Where a run of blocks is: `block` (null: a hole, zeros) and how many.
const Mapping = struct { block: ?u64, len: u64 };

/// An extent, unpacked from its 128 bits.
const Extent = struct {
    start: u64,
    block: u64,
    len: u64,
    unwritten: bool,

    fn parse(b: []const u8) Extent {
        const hi = u64be(b, 0);
        const lo = u64be(b, 8);
        return .{
            .unwritten = hi >> 63 != 0,
            .start = hi >> 9 & ((1 << 54) - 1),
            .block = (hi & 0x1ff) << 43 | lo >> 21,
            .len = lo & ((1 << 21) - 1),
        };
    }
};

pub const Fs = struct {
    part: Part,
    gpa: std.mem.Allocator,
    v5: bool,
    /// Directory entries have the file's type.
    ftype: bool,
    block_size: u32,
    /// Allocation groups: their size in blocks, their number, and the bits a block's number in
    /// its group takes in a block address.
    ag_blocks: u32,
    ag_count: u32,
    ag_bits: u6,
    inode_size: u32,
    /// The bits an inode's number in its block takes in an inode number.
    inode_bits: u6,
    dir_block_size: u32,
    root_ino: u64,
    uuid: [16]u8,
    label: [12]u8,
    /// The B+tree blocks on the way to the extent read last, one per level.
    nodes: [max_levels]struct { block: ?u64 = null, bytes: []u8 = &.{} } = @splat(.{}),
    /// The directory block read last.
    dir_block: []u8 = &.{},
    reads: u32 = 0,

    /// The filesystem on `part`, or null if it isn't XFS.
    pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Fs {
        var sb: [512]u8 = undefined;
        if (part.size < sb.len) return null;
        try part.read(0, &sb);
        if (!std.mem.eql(u8, sb[0..4], magic)) return null;
        const version = u16be(&sb, 100);
        const v5 = version & 0xf == 5;
        if (!v5 and (version & 0xf != 4 or version & v4_dirv2 == 0)) return error.Unsupported;
        const block_size = u32be(&sb, 4);
        const sector_size = u16be(&sb, 102);
        const inode_size = u16be(&sb, 104);
        if (!sizeOk(block_size, 512, 65536) or !sizeOk(sector_size, 512, 32768) or !sizeOk(inode_size, 256, @min(block_size, 2048))) return error.Corrupt;
        if (v5) {
            // The checksum is the whole sector's.
            const sector = try gpa.alloc(u8, sector_size);
            defer gpa.free(sector);
            try part.read(0, sector);
            if (!checksumOk(sector, 224)) return error.Corrupt;
            if (u32be(&sb, 216) & ~@as(u32, incompat_known) != 0) return error.Unsupported;
        }
        const ag_blocks = u32be(&sb, 84);
        const ag_count = u32be(&sb, 88);
        const ag_bits = sb[124];
        const dir_bits = sb[192];
        if (ag_blocks == 0 or ag_count == 0 or ag_bits > 32 or ag_blocks > @as(u64, 1) << @intCast(ag_bits) or
            dir_bits > 7 or block_size << @intCast(dir_bits) > 65536) return error.Corrupt;
        // The last group starts on the partition (so addresses can't overflow).
        if (@as(u64, ag_count - 1) * ag_blocks > part.size / block_size) return error.Corrupt;
        return .{
            .part = part,
            .gpa = gpa,
            .v5 = v5,
            .ftype = if (v5) u32be(&sb, 216) & incompat_ftype != 0 else version & v4_morebits != 0 and u32be(&sb, 200) & v4_features2_ftype != 0,
            .block_size = block_size,
            .ag_blocks = ag_blocks,
            .ag_count = ag_count,
            .ag_bits = @intCast(ag_bits),
            .inode_size = inode_size,
            .inode_bits = @intCast(std.math.log2_int(u32, block_size / inode_size)),
            .dir_block_size = block_size << @intCast(dir_bits),
            .root_ino = u64be(&sb, 56),
            .uuid = sb[32..48].*,
            .label = sb[108..120].*,
        };
    }

    pub fn labelText(fs: *const Fs) []const u8 {
        return std.mem.sliceTo(&fs.label, 0);
    }

    /// Where the `len` blocks from address `block` (an allocation group's number, then the
    /// block's in it) are on the partition. An extent never crosses a group's end.
    fn address(fs: *const Fs, block: u64, len: u64) Error!u64 {
        const ag = block >> fs.ag_bits;
        const in_ag = block & ((@as(u64, 1) << fs.ag_bits) - 1);
        if (ag >= fs.ag_count or in_ag >= fs.ag_blocks or len > fs.ag_blocks - in_ag) return error.Corrupt;
        return (ag * fs.ag_blocks + in_ag) * fs.block_size;
    }

    fn countRead(fs: *Fs) Error!void {
        fs.reads += 1;
        if (fs.reads > max_reads) return error.Corrupt;
    }

    pub fn inode(fs: *Fs, ino: u64) Error!Inode {
        const block = ino >> fs.inode_bits;
        const in_block = ino & ((@as(u64, 1) << fs.inode_bits) - 1);
        const at = try fs.address(block, 1) + in_block * fs.inode_size;
        try fs.countRead();
        const raw = try fs.gpa.alloc(u8, fs.inode_size);
        try fs.part.read(at, raw);
        if (!std.mem.eql(u8, raw[0..2], "IN")) return error.Corrupt;
        // The core's size: 100 bytes, 176 with version 5's fields.
        const core: usize = switch (raw[4]) {
            1, 2 => 100,
            3 => 176,
            else => return error.Corrupt,
        };
        if ((core == 176) != fs.v5) return error.Corrupt;
        if (fs.v5 and (!checksumOk(raw, 100) or u64be(raw, 152) != ino)) return error.Corrupt;
        const size = u64be(raw, 56);
        if (size > std.math.maxInt(i64)) return error.Corrupt;
        // The attribute fork starts at this multiple of 8 bytes in what is left (0: none).
        const fork_offset = @as(usize, raw[82]) * 8;
        if (fork_offset > raw.len - core) return error.Corrupt;
        const many = fs.v5 and u64be(raw, 120) & diflag2_nrext64 != 0;
        return .{
            .ino = ino,
            .mode = u16be(raw, 2),
            .size = size,
            .format = switch (raw[5]) {
                1 => .local,
                2 => .extents,
                3 => .btree,
                else => .other,
            },
            .extents = if (many) u64be(raw, 24) else u32be(raw, 76),
            .realtime = u16be(raw, 90) & diflag_realtime != 0,
            .fork = if (fork_offset != 0) raw[core..][0..fork_offset] else raw[core..],
        };
    }

    /// The last of the `n` keys (a file block each, `stride` bytes apart; an extent's first
    /// block if `is_extent`) at or before `lblk`, and the one after it.
    fn search(keys: []const u8, n: usize, stride: usize, is_extent: bool, lblk: u64) struct { ?usize, ?u64 } {
        const key = struct {
            fn f(b: []const u8, at: usize, extent: bool) u64 {
                return if (extent) Extent.parse(b[at..]).start else u64be(b, at);
            }
        }.f;
        var lo: usize = 0;
        var hi = n;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (key(keys, mid * stride, is_extent) <= lblk) lo = mid + 1 else hi = mid;
        }
        return .{ if (lo == 0) null else lo - 1, if (lo < n) key(keys, lo * stride, is_extent) else null };
    }

    /// Where file block `lblk` of `i` is, and for how many blocks from there on.
    fn map(fs: *Fs, i: *const Inode, lblk: u64) Error!Mapping {
        if (i.realtime) return error.Unsupported;
        // The first block past what is being searched: the next extent's or subtree's start.
        var limit: u64 = std.math.maxInt(u64);
        switch (i.format) {
            .extents => {
                if (i.extents > i.fork.len / 16) return error.Corrupt;
                return fs.mapLeaf(i.fork, @intCast(i.extents), lblk, limit);
            },
            .btree => {},
            else => return error.Corrupt,
        }
        // The root in the inode: level, count, then the keys and, after room for as many as fit,
        // the pointers.
        const root = i.fork;
        if (root.len < 4) return error.Corrupt;
        var level = u16be(root, 0);
        var n: usize = u16be(root, 2);
        if (level == 0 or level > max_levels) return error.Corrupt;
        var keys = root[4..];
        while (true) {
            const room = keys.len / 16;
            if (n == 0 or n > room) return error.Corrupt;
            const found, const next = search(keys, n, 8, false, lblk);
            if (next) |k| limit = @min(limit, k);
            const at = found orelse return .{ .block = null, .len = limit - lblk };
            const block = u64be(keys, room * 8 + at * 8);
            level -= 1;
            const b = try fs.node(i.ino, block, level);
            const header: usize = if (fs.v5) 72 else 24;
            n = u16be(b, 6);
            keys = b[header..];
            if (level == 0) {
                if (n > keys.len / 16) return error.Corrupt;
                return fs.mapLeaf(keys, n, lblk, limit);
            }
        }
    }

    /// As `map`, in a list of `n` extents.
    fn mapLeaf(fs: *Fs, list_bytes: []const u8, n: usize, lblk: u64, limit: u64) Error!Mapping {
        const found, const next = search(list_bytes, n, 16, true, lblk);
        const end = @min(limit, next orelse limit);
        const hole: Mapping = .{ .block = null, .len = end - lblk };
        const e: Extent = .parse(list_bytes[(found orelse return hole) * 16 ..]);
        if (e.len == 0) return error.Corrupt;
        if (lblk - e.start >= e.len) return hole;
        _ = try fs.address(e.block, e.len);
        const skip = lblk - e.start;
        return .{ .block = if (e.unwritten) null else e.block + skip, .len = e.len - skip };
    }

    /// The B+tree block of inode `ino` at address `block`, checked.
    fn node(fs: *Fs, ino: u64, block: u64, level: u16) Error![]const u8 {
        const slot = &fs.nodes[level];
        if (slot.block == block) return slot.bytes;
        try fs.countRead();
        if (slot.bytes.len == 0) slot.bytes = try fs.gpa.alloc(u8, fs.block_size);
        slot.block = null;
        const b = slot.bytes;
        try fs.part.read(try fs.address(block, 1), b);
        if (!std.mem.eql(u8, b[0..4], if (fs.v5) "BMA3" else "BMAP") or u16be(b, 4) != level) return error.Corrupt;
        if (fs.v5 and (!checksumOk(b, 64) or u64be(b, 56) != ino)) return error.Corrupt;
        slot.block = block;
        return b;
    }

    /// Reads `len` bytes of `i` from `offset` into `dst` (zeros past its end). Metadata reads,
    /// or with `data` file data reads (`disk.Disk.readData`); a null `dst` prefetches.
    pub fn read(fs: *Fs, i: *const Inode, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        const bs = fs.block_size;
        var done: u64 = 0;
        while (done < len) {
            const pos = offset + done;
            if (pos >= i.size) {
                if (dst) |d| @memset(d[@intCast(done)..@intCast(len)], 0);
                return;
            }
            const in_block = pos % bs;
            const m = try fs.map(i, pos / bs);
            const n = @min(m.len *| bs - in_block, len - done, i.size - pos);
            if (m.block) |block| {
                const at = try fs.address(block, 1) + in_block;
                if (data or dst == null) {
                    try fs.part.readData(at, if (dst) |d| d[@intCast(done)..] else null, n);
                } else {
                    try fs.part.read(at, dst.?[@intCast(done)..][0..@intCast(n)]);
                }
            } else if (dst) |d| @memset(d[@intCast(done)..][0..@intCast(n)], 0);
            done += n;
        }
    }

    /// The whole file (metadata reads), at most `max` bytes of it.
    pub fn readAll(fs: *Fs, i: *const Inode, max: u64) Error![]u8 {
        if (i.size > max) return error.Unsupported;
        const out = try fs.gpa.alloc(u8, @intCast(i.size));
        try fs.read(i, 0, out, out.len, false);
        return out;
    }

    /// A symlink's target.
    fn target(fs: *Fs, i: *const Inode) Error![]const u8 {
        if (i.size == 0 or i.size > max_symlink) return error.Corrupt;
        const size: usize = @intCast(i.size);
        if (i.format == .local) return if (size <= i.fork.len) i.fork[0..size] else error.Corrupt;
        if (!fs.v5) return fs.readAll(i, max_symlink);
        // Version 5: each extent has a header (magic, offset, length, checksum...) of 56 bytes.
        const out = try fs.gpa.alloc(u8, size);
        var done: usize = 0;
        var lblk: u64 = 0;
        while (done < size) {
            const m = try fs.map(i, lblk);
            const block = m.block orelse return error.Corrupt;
            // As many blocks as the rest and its header take, all in this extent or not.
            const want = (size - done + 56 + fs.block_size - 1) / fs.block_size;
            const blocks: usize = @intCast(@min(m.len, want));
            try fs.countRead();
            const b = try fs.gpa.alloc(u8, blocks * fs.block_size);
            defer fs.gpa.free(b);
            try fs.part.read(try fs.address(block, blocks), b);
            if (!std.mem.eql(u8, b[0..4], "XSLM") or !checksumOk(b, 12) or u64be(b, 32) != i.ino or u32be(b, 4) != done) return error.Corrupt;
            const n = u32be(b, 8);
            if (n == 0 or n > b.len - 56 or n > size - done) return error.Corrupt;
            @memcpy(out[done..][0..n], b[56..][0..n]);
            done += n;
            lblk += blocks;
        }
        return out;
    }

    pub const Entry = struct { name: []const u8, ino: u64 };

    /// The entries of directory `dir` (but . and ..), or of the one whose name is `want`.
    pub fn list(fs: *Fs, dir: *const Inode, want: ?[]const u8) Error![]Entry {
        if (dir.kind() != .dir) return error.Corrupt;
        var out: std.ArrayList(Entry) = .empty;
        if (dir.format == .local) {
            try fs.shortEntries(dir, want, &out);
            return out.items;
        }
        if (fs.dir_block.len == 0) fs.dir_block = try fs.gpa.alloc(u8, fs.dir_block_size);
        const block = fs.dir_block;
        const each = fs.dir_block_size / fs.block_size;
        var pos: u64 = 0;
        while (pos < @min(dir.size, dir_data_end)) {
            const m = try fs.map(dir, pos / fs.block_size);
            if (m.block == null) {
                // A freed data block: a hole of whole directory blocks.
                if (m.len < each) return error.Corrupt;
                pos +|= (m.len / each) *| fs.dir_block_size;
                continue;
            }
            try fs.countRead();
            try fs.read(dir, pos, block, block.len, false);
            try fs.blockEntries(dir.ino, block, want, &out);
            if (want != null and out.items.len > 0) break;
            pos += fs.dir_block_size;
        }
        return out.items;
    }

    fn add(fs: *Fs, name: []const u8, ino: u64, want: ?[]const u8, out: *std.ArrayList(Entry)) Error!void {
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return;
        if (want) |w| if (!std.mem.eql(u8, w, name)) return;
        try out.append(fs.gpa, .{ .name = try fs.gpa.dupe(u8, name), .ino = ino });
    }

    /// The entries of a directory in its inode: a header (their count, and how many inode numbers
    /// need 8 bytes: if any, all have 8, else 4), the parent, then name length, offset, name, type
    /// and inode number each.
    fn shortEntries(fs: *Fs, dir: *const Inode, want: ?[]const u8, out: *std.ArrayList(Entry)) Error!void {
        const b = dir.fork;
        if (b.len < 6) return error.Corrupt;
        const ino_size: usize = if (b[1] != 0) 8 else 4;
        var at: usize = 2 + ino_size;
        for (0..b[0]) |_| {
            if (at >= b.len) return error.Corrupt;
            const name_len = b[at];
            const ino_at = at + 3 + @as(usize, name_len) + @intFromBool(fs.ftype);
            if (name_len == 0 or ino_at + ino_size > b.len) return error.Corrupt;
            const ino = if (ino_size == 8) u64be(b, ino_at) else u32be(b, ino_at);
            try fs.add(b[at + 3 ..][0..name_len], ino, want, out);
            at = ino_at + ino_size;
        }
    }

    /// The entries of a directory data block (or of a directory's only block, which has its index
    /// at the end).
    fn blockEntries(fs: *Fs, ino: u64, b: []const u8, want: ?[]const u8, out: *std.ArrayList(Entry)) Error!void {
        const single = std.mem.eql(u8, b[0..4], if (fs.v5) "XDB3" else "XD2B");
        if (!single and !std.mem.eql(u8, b[0..4], if (fs.v5) "XDD3" else "XD2D")) return error.Corrupt;
        if (fs.v5 and (!checksumOk(b, 4) or u64be(b, 40) != ino)) return error.Corrupt;
        var end = b.len;
        if (single) {
            end -= 8;
            const index = @as(u64, u32be(b, end)) * 8;
            if (index > end) return error.Corrupt;
            end -= @intCast(index);
        }
        var at: usize = if (fs.v5) 64 else 16;
        while (at < end) {
            if (end - at < 8) return error.Corrupt;
            // Unused space: 0xffff and its length.
            if (u16be(b, at) == 0xffff) {
                const n = u16be(b, at + 2);
                if (n == 0 or n % 8 != 0 or n > end - at) return error.Corrupt;
                at += n;
                continue;
            }
            // The inode number, the name's length, the name, its type, and the entry's own
            // offset at its (8-byte aligned) end.
            if (end - at < 16) return error.Corrupt;
            const name_len = b[at + 8];
            const size = std.mem.alignForward(usize, 9 + @as(usize, name_len) + @intFromBool(fs.ftype) + 2, 8);
            if (name_len == 0 or size > end - at) return error.Corrupt;
            try fs.add(b[at + 9 ..][0..name_len], u64be(b, at), want, out);
            if (want != null and out.items.len > 0) return;
            at += size;
        }
    }

    /// The inode at `path` (absolute; symlinks followed), or null if there is none.
    pub fn lookup(fs: *Fs, path: []const u8) Error!?Inode {
        const top = try fs.inode(fs.root_ino);
        if (top.kind() != .dir) return error.Corrupt;
        var current = top;
        // What is left to walk, rebuilt when a symlink is followed.
        var rest: []const u8 = path;
        var links: u32 = 0;
        // The directories walked so far (for ..).
        var stack: std.ArrayList(Inode) = .empty;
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
            if (current.kind() != .dir) return null;
            const found = try fs.list(&current, name);
            if (found.len == 0) return null;
            const next = try fs.inode(found[0].ino);
            if (next.kind() == .symlink) {
                links += 1;
                if (links > 16) return null;
                const to = try fs.target(&next);
                if (to[0] == '/') {
                    current = top;
                    stack.clearRetainingCapacity();
                }
                rest = try std.mem.concat(fs.gpa, u8, &.{ to, "/", rest });
                continue;
            }
            try stack.append(fs.gpa, current);
            current = next;
        }
    }
};

test Extent {
    // startoff 5, block 0x123456789, 7 blocks, unwritten.
    var b: [16]u8 = undefined;
    const v = @as(u128, 1) << 127 | @as(u128, 5) << 73 | @as(u128, 0x123456789) << 21 | 7;
    std.mem.writeInt(u128, &b, v, .big);
    try std.testing.expectEqual(Extent{ .start = 5, .block = 0x123456789, .len = 7, .unwritten = true }, Extent.parse(&b));
}
