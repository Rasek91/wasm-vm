//! Reads files from btrfs filesystems, for the direct loader (kernels, initrds and boot
//! configurations). Read-only, and only what finding and reading a file takes.
//!
//! - One device (the disk's partition): chunks of any profile that keeps a whole copy on it
//!   (single, DUP, RAID1/1C3/1C4, and RAID0/10 with one stripe); striped profiles across
//!   devices are refused.
//! - The superblock, the system chunk array and the chunk tree (logical to physical), the root
//!   tree (subvolumes, and the default subvolume), the subvolumes' trees: directory items,
//!   inodes, symlinks, and file extents: inline, regular and preallocated, holes, and zlib,
//!   lzo and zstd compressed extents.
//! - Paths start at the default subvolume (what Linux mounts without `subvol=`), then at the
//!   top level (where GRUB starts), then at an extra subvolume (`rootflags=subvol=`).
//!   Subvolumes inside a path are entered, as Linux does.
//! - Tree blocks' and the superblock's checksums (crc32c, xxhash64, sha256, blake2b) are
//!   verified; data checksums aren't. A log tree (fsyncs not yet committed) is ignored.
//!
//! Everything read is untrusted: every offset and size is checked against the block it is in,
//! tree levels have to go down one at a time and keys up, a filesystem may make the reader read
//! at most `max_node_reads` tree blocks, and allocations are bounded by the node size and the
//! 128 KiB of a compressed extent. A malformed filesystem fails with `error.Corrupt`.

const std = @import("std");
const deflate = @import("deflate");
const disk = @import("disk.zig");
const lzo = @import("lzo.zig");
const Part = disk.Part;
const Error = disk.Error || error{Unsupported};

pub const magic = "_BHRfS_M";
const super_offset = 0x10000;
const super_size = 4096;
const header_size = 101;
const item_size = 25;
const key_ptr_size = 33;
const max_levels = 8;
/// A compressed extent holds at most this much, compressed or not (BTRFS_MAX_COMPRESSED).
const max_compressed = 128 << 10;
/// A filesystem makes the reader read at most this many tree blocks (a load reads a few
/// hundred), so that a malformed tree can't keep it busy.
const max_node_reads = 1 << 16;

// Trees and objects.
const root_tree_objectid = 1;
const chunk_tree_objectid = 3;
pub const fs_tree_objectid = 5;
const root_tree_dir_objectid = 6;
const first_chunk_tree_objectid = 256;
const last_free_objectid = std.math.maxInt(u64) - 256;

// Item types.
const inode_item_key = 1;
const dir_item_key = 84;
const dir_index_key = 96;
const extent_data_key = 108;
const root_item_key = 132;
const chunk_item_key = 228;

// Incompatible features.
const incompat_metadata_uuid = 0x400;
const incompat_extent_tree_v2 = 0x2000;
const incompat_raid_stripe_tree = 0x4000;
/// What doesn't change how files are found and read: mixed backrefs, the default subvolume,
/// mixed block groups, lzo, zstd, big metadata, extended irefs, raid56 (refused per chunk),
/// skinny metadata, no holes, metadata_uuid, raid1c34, zoned, simple quotas.
const incompat_known = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x80 | 0x100 | 0x200 | incompat_metadata_uuid | 0x800 | 0x1000 | 0x10000;

// Chunk profiles.
const block_group_raid0 = 0x8;
const block_group_raid10 = 0x40;
const block_group_raid5 = 0x80;
const block_group_raid6 = 0x100;

pub const Key = struct {
    objectid: u64,
    type: u8,
    offset: u64,

    fn parse(b: []const u8) Key {
        return .{ .objectid = u64le(b, 0), .type = b[8], .offset = u64le(b, 9) };
    }

    fn order(a: Key, b: Key) std.math.Order {
        if (a.objectid != b.objectid) return std.math.order(a.objectid, b.objectid);
        if (a.type != b.type) return std.math.order(a.type, b.type);
        return std.math.order(a.offset, b.offset);
    }
};

fn u64le(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}

fn u32le(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn u16le(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

/// The hash of a directory entry's name: the key offset of its DIR_ITEM (crc32c seeded with
/// ~1, without the final inversion).
pub fn nameHash(name: []const u8) u64 {
    const Crc = std.hash.crc.Crc(u32, .{
        .polynomial = 0x1edc6f41,
        .initial = 0x7fff_ffff, // ~1, bit-reversed: the catalog's convention
        .reflect_input = true,
        .reflect_output = true,
        .xor_output = 0,
    });
    return Crc.hash(name);
}

/// A subvolume's tree.
pub const Root = struct {
    id: u64,
    bytenr: u64,
    level: u8,
    /// Its top directory's inode.
    dirid: u64,
};

pub const Kind = enum { file, dir, symlink, other };

pub const Inode = struct {
    root: Root,
    ino: u64,
    mode: u32,
    size: u64,

    pub fn kind(i: *const Inode) Kind {
        return switch (i.mode & 0xf000) {
            0x8000 => .file,
            0x4000 => .dir,
            0xa000 => .symlink,
            else => .other,
        };
    }
};

/// A chunk: `length` bytes of logical addresses from `logical` are at `physical` on the device.
const Chunk = struct { logical: u64, length: u64, physical: u64 };

const Csum = enum(u16) { crc32c = 0, xxhash = 1, sha256 = 2, blake2 = 3 };

pub const Fs = struct {
    part: Part,
    gpa: std.mem.Allocator,
    sectorsize: u32,
    nodesize: u32,
    csum: Csum,
    /// What tree blocks' headers carry: the fsid, or the metadata_uuid.
    node_fsid: [16]u8,
    fsid: [16]u8,
    label: []const u8,
    devid: u64,
    generation: u64,
    chunks: []Chunk,
    tree_root: Root,
    /// The default subvolume, the top level and an extra subvolume (`setSubvol`): where paths
    /// are looked up, in this order.
    default: Root,
    top: Root,
    extra: ?Root = null,
    /// The tree blocks of the path to the current item, one per level (`Cursor`).
    path: [max_levels][]u8,
    node_reads: u32 = 0,
    /// A compressed extent as stored, and decompressed.
    compressed: []u8,
    decompressed: []u8,

    /// The filesystem on `part`, or null if it isn't btrfs.
    pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Fs {
        if (part.size < super_offset + super_size) return null;
        var sb: [super_size]u8 = undefined;
        try part.read(super_offset, &sb);
        if (!std.mem.eql(u8, sb[0x40..0x48], magic)) return null;
        const csum = std.enums.fromInt(Csum, u16le(&sb, 0xc4)) orelse return error.Unsupported;
        if (!checksumOk(csum, &sb)) return error.Corrupt;
        if (u64le(&sb, 0x30) != super_offset) return error.Corrupt;
        const sectorsize = u32le(&sb, 0x90);
        const nodesize = u32le(&sb, 0x94);
        // (The bounds first: isPowerOfTwo takes no 0.)
        if (sectorsize < 4096 or sectorsize > 65536 or !std.math.isPowerOfTwo(sectorsize) or
            nodesize < sectorsize or nodesize > 65536 or !std.math.isPowerOfTwo(nodesize)) return error.Corrupt;
        const incompat = u64le(&sb, 0xbc);
        if (incompat & ~@as(u64, incompat_known) != 0) return error.Unsupported;
        if (u64le(&sb, 0x88) != 1) return error.Unsupported; // several devices
        const sys_size = u32le(&sb, 0xa0);
        const root_level = sb[0xc6];
        const chunk_level = sb[0xc7];
        if (sys_size > 2048 or root_level >= max_levels or chunk_level >= max_levels) return error.Corrupt;
        var fs: Fs = .{
            .part = part,
            .gpa = gpa,
            .sectorsize = sectorsize,
            .nodesize = nodesize,
            .csum = csum,
            .node_fsid = if (incompat & incompat_metadata_uuid != 0) sb[0x23b..0x24b].* else sb[0x20..0x30].*,
            .fsid = sb[0x20..0x30].*,
            .label = try gpa.dupe(u8, std.mem.sliceTo(sb[0x12b..0x22b], 0)),
            .devid = u64le(&sb, 0xc9),
            .generation = u64le(&sb, 0x48),
            .chunks = &.{},
            .tree_root = .{ .id = root_tree_objectid, .bytenr = u64le(&sb, 0x50), .level = root_level, .dirid = 0 },
            .default = undefined,
            .top = undefined,
            .path = undefined,
            .compressed = &.{},
            .decompressed = &.{},
        };
        for (&fs.path) |*p| p.* = try gpa.alloc(u8, nodesize);

        // The system chunks, then the chunk tree.
        var chunks: std.ArrayList(Chunk) = .empty;
        const sys = sb[0x32b..][0..sys_size];
        var at: usize = 0;
        while (at < sys.len) {
            if (sys.len - at < 17) return error.Corrupt;
            const key = Key.parse(sys[at..]);
            at += 17;
            if (key.type != chunk_item_key) return error.Corrupt;
            const n = try fs.chunkItem(sys[at..], key.offset, &chunks);
            at += n;
        }
        fs.chunks = try sortChunks(chunks.items);
        var cursor = try fs.search(.{ .id = chunk_tree_objectid, .bytenr = u64le(&sb, 0x58), .level = chunk_level, .dirid = 0 }, .{ .objectid = first_chunk_tree_objectid, .type = chunk_item_key, .offset = 0 });
        var tree_chunks: std.ArrayList(Chunk) = .empty;
        while (try cursor.item()) |item| : (try cursor.next()) {
            if (item.key.objectid != first_chunk_tree_objectid or item.key.type != chunk_item_key) break;
            _ = try fs.chunkItem(item.data, item.key.offset, &tree_chunks);
        }
        // The system chunks are in the tree too.
        if (tree_chunks.items.len > 0) fs.chunks = try sortChunks(tree_chunks.items);

        fs.top = try fs.rootById(fs_tree_objectid) orelse return error.Corrupt;
        fs.default = fs.top;
        // The default subvolume: "default" in the root tree's directory.
        if (try fs.dirItem(fs.tree_root, root_tree_dir_objectid, "default")) |e| {
            if (e.location.type == root_item_key and e.location.objectid != fs_tree_objectid)
                fs.default = try fs.rootById(e.location.objectid) orelse return error.Corrupt;
        }
        fs.compressed = try gpa.alloc(u8, max_compressed);
        // zstd wants room for a whole block (128 KiB) past what it has written.
        fs.decompressed = try gpa.alloc(u8, 2 * max_compressed);
        return fs;
    }

    /// Parses a chunk item at the start of `b` (logical address `logical`) into `out` if it has
    /// a copy on this device; returns its size.
    fn chunkItem(fs: *Fs, b: []const u8, logical: u64, out: *std.ArrayList(Chunk)) Error!usize {
        if (b.len < 48) return error.Corrupt;
        const length = u64le(b, 0);
        const profile = u64le(b, 24);
        const stripes = u16le(b, 44);
        const size = 48 + @as(usize, stripes) * 32;
        if (stripes == 0 or b.len < size or length == 0 or logical > std.math.maxInt(u64) - length) return error.Corrupt;
        // Striped: the data is spread across the stripes.
        const striped = profile & (block_group_raid0 | block_group_raid10 | block_group_raid5 | block_group_raid6) != 0;
        if (striped and stripes > 1) return error.Unsupported;
        for (0..stripes) |k| {
            const s = b[48 + 32 * k ..][0..32];
            if (u64le(s, 0) != fs.devid) continue;
            const physical = u64le(s, 8);
            if (physical > std.math.maxInt(u64) - length) return error.Corrupt;
            if (out.items.len >= 1 << 16) return error.Unsupported;
            try out.append(fs.gpa, .{ .logical = logical, .length = length, .physical = physical });
            break;
        }
        return size;
    }

    /// Sorts chunks by their logical address; they mustn't overlap.
    fn sortChunks(chunks: []Chunk) Error![]Chunk {
        std.mem.sort(Chunk, chunks, {}, struct {
            fn lt(_: void, a: Chunk, b: Chunk) bool {
                return a.logical < b.logical;
            }
        }.lt);
        for (chunks[0..chunks.len -| 1], chunks[@min(1, chunks.len)..]) |a, b| {
            if (b.logical - a.logical < a.length) return error.Corrupt;
        }
        return chunks;
    }

    /// Where logical address `logical` is on the partition, and how many bytes from there on
    /// are in the same chunk.
    fn map(fs: *const Fs, logical: u64) Error!struct { u64, u64 } {
        var lo: usize = 0;
        var hi = fs.chunks.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (fs.chunks[mid].logical <= logical) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return error.Corrupt;
        const c = fs.chunks[lo - 1];
        if (logical - c.logical >= c.length) return error.Corrupt;
        return .{ c.physical + (logical - c.logical), c.length - (logical - c.logical) };
    }

    /// Reads `dst.len` bytes at logical address `logical` (metadata reads, or with `data` file
    /// data reads: `disk.Disk.readData`; a null `dst` prefetches `len` bytes).
    fn readLogical(fs: *Fs, logical: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        var done: u64 = 0;
        while (done < len) {
            const physical, const left = try fs.map(logical + done);
            const n = @min(left, len - done);
            if (physical > fs.part.size) return error.Corrupt;
            if (data or dst == null) {
                try fs.part.readData(physical, if (dst) |d| d[@intCast(done)..] else null, n);
            } else {
                try fs.part.read(physical, dst.?[@intCast(done)..][0..@intCast(n)]);
            }
            done += n;
        }
    }

    /// Reads the tree block at `logical` into `buf` and checks it: its checksum, address,
    /// filesystem, level and size.
    fn readNode(fs: *Fs, logical: u64, level: u8, buf: []u8) Error!u32 {
        fs.node_reads += 1;
        if (fs.node_reads > max_node_reads) return error.Corrupt;
        if (logical > std.math.maxInt(u64) - @as(u64, fs.nodesize)) return error.Corrupt;
        try fs.readLogical(logical, buf, buf.len, false);
        if (!checksumOk(fs.csum, buf)) return error.Corrupt;
        if (u64le(buf, 0x30) != logical or !std.mem.eql(u8, buf[0x20..0x30], &fs.node_fsid) or buf[0x64] != level)
            return error.Corrupt;
        const n = u32le(buf, 0x60);
        const each: usize = if (level == 0) item_size else key_ptr_size;
        if (n > (buf.len - header_size) / each or (level > 0 and n == 0)) return error.Corrupt;
        return n;
    }

    pub const Item = struct { key: Key, data: []const u8 };

    /// A position in a tree: the blocks from its root down to a leaf (in `Fs.path`, so one
    /// cursor at a time) and the slot in each.
    const Cursor = struct {
        fs: *Fs,
        top: u8,
        slot: [max_levels]u32 = @splat(0),
        count: [max_levels]u32 = @splat(0),
        last: ?Key = null,
        done: bool = false,

        /// The item at the cursor, or null past the tree's last. Keys have to go up.
        fn item(c: *Cursor) Error!?Item {
            if (c.done) return null;
            const leaf = c.fs.path[0];
            const at = header_size + @as(usize, c.slot[0]) * item_size;
            const key = Key.parse(leaf[at..]);
            const offset = u32le(leaf, at + 17);
            const size = u32le(leaf, at + 21);
            if (offset > leaf.len - header_size or size > leaf.len - header_size - offset) return error.Corrupt;
            if (c.last) |last| if (key.order(last) != .gt) return error.Corrupt;
            return .{ .key = key, .data = leaf[header_size + offset ..][0..size] };
        }

        /// Moves to the next item.
        fn next(c: *Cursor) Error!void {
            if (c.done) return;
            if (try c.item()) |i| c.last = i.key;
            c.slot[0] += 1;
            try c.settle();
        }

        /// Moves on from a slot past its leaf's end to the next leaf with items.
        fn settle(c: *Cursor) Error!void {
            while (c.slot[0] >= c.count[0]) {
                var level: u8 = 1;
                while (level <= c.top and c.slot[level] + 1 >= c.count[level]) level += 1;
                if (level > c.top) {
                    c.done = true;
                    return;
                }
                c.slot[level] += 1;
                while (level > 0) : (level -= 1) try c.descend(level);
            }
        }

        /// Reads the child of the slot at `level` into level - 1, at its first slot.
        fn descend(c: *Cursor, level: u8) Error!void {
            const node = c.fs.path[level];
            const ptr = node[header_size + @as(usize, c.slot[level]) * key_ptr_size ..];
            c.count[level - 1] = try c.fs.readNode(u64le(ptr, 17), level - 1, c.fs.path[level - 1]);
            c.slot[level - 1] = 0;
        }
    };

    /// A cursor at the first item of `root`'s tree at or after `key`.
    fn search(fs: *Fs, root: Root, key: Key) Error!Cursor {
        var c: Cursor = .{ .fs = fs, .top = root.level };
        c.count[root.level] = try fs.readNode(root.bytenr, root.level, fs.path[root.level]);
        var level = root.level;
        while (level > 0) : (level -= 1) {
            // The last pointer whose key is at or before `key` (or the first).
            const node = fs.path[level];
            var lo: u32 = 0;
            var hi = c.count[level];
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (Key.parse(node[header_size + @as(usize, mid) * key_ptr_size ..]).order(key) != .gt) lo = mid + 1 else hi = mid;
            }
            c.slot[level] = lo -| 1;
            try c.descend(level);
        }
        // The first item at or after `key`.
        const leaf = fs.path[0];
        var lo: u32 = 0;
        var hi = c.count[0];
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (Key.parse(leaf[header_size + @as(usize, mid) * item_size ..]).order(key) == .lt) lo = mid + 1 else hi = mid;
        }
        c.slot[0] = lo;
        try c.settle();
        return c;
    }

    /// The item with exactly `key`, copied, or null.
    fn exact(fs: *Fs, root: Root, key: Key) Error!?[]const u8 {
        var c = try fs.search(root, key);
        const i = try c.item() orelse return null;
        if (i.key.order(key) != .eq) return null;
        return try fs.gpa.dupe(u8, i.data);
    }

    /// The tree of subvolume (or tree) `id`, or null if there is none.
    fn rootById(fs: *Fs, id: u64) Error!?Root {
        var c = try fs.search(fs.tree_root, .{ .objectid = id, .type = root_item_key, .offset = 0 });
        const i = try c.item() orelse return null;
        if (i.key.objectid != id or i.key.type != root_item_key) return null;
        if (i.data.len < 239) return error.Corrupt;
        const level = i.data[238];
        if (level >= max_levels) return error.Corrupt;
        return .{ .id = id, .bytenr = u64le(i.data, 176), .level = level, .dirid = u64le(i.data, 168) };
    }

    pub const Entry = struct { name: []const u8, location: Key, type: u8 };

    /// Parses the directory entry at the start of `b`; returns it and its size.
    fn dirEntry(b: []const u8) Error!struct { Entry, usize } {
        if (b.len < 30) return error.Corrupt;
        const data_len = u16le(b, 25);
        const name_len = u16le(b, 27);
        const size = 30 + @as(usize, name_len) + data_len;
        if (size > b.len) return error.Corrupt;
        return .{ .{ .name = b[30..][0..name_len], .location = Key.parse(b), .type = b[29] }, size };
    }

    /// The entry `name` of directory `dir` in `root`'s tree, or null.
    fn dirItem(fs: *Fs, root: Root, dir: u64, name: []const u8) Error!?Entry {
        const data = try fs.exact(root, .{ .objectid = dir, .type = dir_item_key, .offset = nameHash(name) }) orelse return null;
        // Names with the same hash share the item.
        var at: usize = 0;
        while (at < data.len) {
            const e, const size = try dirEntry(data[at..]);
            if (std.mem.eql(u8, e.name, name)) return e;
            at += size;
        }
        return null;
    }

    pub fn inode(fs: *Fs, root: Root, ino: u64) Error!?Inode {
        const data = try fs.exact(root, .{ .objectid = ino, .type = inode_item_key, .offset = 0 }) orelse return null;
        if (data.len < 160) return error.Corrupt;
        return .{ .root = root, .ino = ino, .mode = u32le(data, 52), .size = u64le(data, 16) };
    }

    /// The inode a directory entry points to: in the same tree, or a subvolume's top directory.
    fn follow(fs: *Fs, root: Root, e: Entry) Error!?Inode {
        switch (e.location.type) {
            inode_item_key => return fs.inode(root, e.location.objectid),
            root_item_key => {
                const sub = try fs.rootById(e.location.objectid) orelse return null;
                return fs.inode(sub, sub.dirid);
            },
            else => return error.Corrupt,
        }
    }

    pub fn labelText(fs: *const Fs) []const u8 {
        return fs.label;
    }

    /// The trees paths are looked up in, in order (no tree twice).
    fn roots(fs: *const Fs, out: *[3]Root) []const Root {
        var n: usize = 0;
        for ([_]?Root{ fs.default, fs.top, fs.extra }) |r| {
            const root = r orelse continue;
            for (out[0..n]) |seen| {
                if (seen.id == root.id) break;
            } else {
                out[n] = root;
                n += 1;
            }
        }
        return out[0..n];
    }

    /// The inode at `path` (absolute; symlinks followed): in the default subvolume, the top
    /// level or the extra subvolume, the first that has it. Null if none does.
    pub fn lookup(fs: *Fs, path: []const u8) Error!?Inode {
        var buf: [3]Root = undefined;
        for (fs.roots(&buf)) |root| if (try fs.lookupIn(root, path)) |i| return i;
        return null;
    }

    /// The inode at `path` from subvolume `root`'s top directory.
    pub fn lookupIn(fs: *Fs, root: Root, path: []const u8) Error!?Inode {
        const top = try fs.inode(root, root.dirid) orelse return error.Corrupt;
        var current = top;
        var rest: []const u8 = path;
        var links: u32 = 0;
        var stack: std.ArrayList(Inode) = .empty;
        var steps: u32 = 0;
        while (true) {
            steps += 1;
            if (steps > 4096) return null;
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
            const e = try fs.dirItem(current.root, current.ino, name) orelse return null;
            const next = try fs.follow(current.root, e) orelse return null;
            if (next.kind() == .symlink) {
                links += 1;
                if (links > 16) return null;
                const target = try fs.readAll(&next, 4096);
                if (target.len > 0 and target[0] == '/') {
                    current = top;
                    stack.clearRetainingCapacity();
                }
                rest = try std.mem.concat(fs.gpa, u8, &.{ target, "/", rest });
                continue;
            }
            if (stack.items.len >= 256) return null;
            try stack.append(fs.gpa, current);
            current = next;
        }
    }

    /// Makes `path` (a subvolume's path from the top level, as in `subvol=`) or `id` (as in
    /// `subvolid=`) the extra tree paths are looked up in. Not there: nothing changes.
    pub fn setSubvol(fs: *Fs, path: ?[]const u8, id: ?u64) Error!void {
        if (id) |n| {
            if (n == fs_tree_objectid or (n >= 256 and n <= last_free_objectid)) fs.extra = try fs.rootById(n);
            return;
        }
        const i = try fs.lookupIn(fs.top, path orelse return) orelse return;
        if (i.kind() == .dir and i.ino == i.root.dirid) fs.extra = i.root;
    }

    /// The entries of directory `dir` (but . and ..).
    pub fn list(fs: *Fs, dir: *const Inode) Error![]Entry {
        if (dir.kind() != .dir) return error.Corrupt;
        var out: std.ArrayList(Entry) = .empty;
        var c = try fs.search(dir.root, .{ .objectid = dir.ino, .type = dir_index_key, .offset = 0 });
        while (try c.item()) |item| : (try c.next()) {
            if (item.key.objectid != dir.ino or item.key.type != dir_index_key) break;
            const e, _ = try dirEntry(item.data);
            try out.append(fs.gpa, .{ .name = try fs.gpa.dupe(u8, e.name), .location = e.location, .type = e.type });
        }
        return out.items;
    }

    /// The whole file (metadata reads), at most `max` bytes of it.
    pub fn readAll(fs: *Fs, i: *const Inode, max: u64) Error![]u8 {
        if (i.size > max) return error.Unsupported;
        const out = try fs.gpa.alloc(u8, @intCast(i.size));
        try fs.read(i, 0, out, out.len, false);
        return out;
    }

    /// Reads `len` bytes of `i` from `offset` into `dst` (zeros past its end and in holes).
    /// Metadata reads, or with `data` file data reads (`disk.Disk.readData`); a null `dst`
    /// prefetches.
    pub fn read(fs: *Fs, i: *const Inode, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        if (dst) |d| @memset(d[0..@intCast(len)], 0);
        if (offset >= i.size or len == 0) return;
        const end = @min(offset + len, i.size);
        var c = try fs.search(i.root, .{ .objectid = i.ino, .type = extent_data_key, .offset = 0 });
        while (try c.item()) |item| : (try c.next()) {
            if (item.key.objectid != i.ino or item.key.type != extent_data_key) break;
            const start = item.key.offset;
            if (start >= end) break;
            const e = item.data;
            if (e.len < 21) return error.Corrupt;
            const ram_bytes = u64le(e, 8);
            const compression = e[16];
            if (e[17] != 0 or u16le(e, 18) != 0) return error.Unsupported; // encryption, other encodings
            const kind = e[20];
            // The extent's bytes in the file: [start, start + n), from `skip` bytes into what
            // it stores (decompressed).
            var n: u64 = undefined;
            var skip: u64 = 0;
            switch (kind) {
                0 => n = ram_bytes, // inline
                1, 2 => {
                    if (e.len < 53) return error.Corrupt;
                    skip = u64le(e, 37);
                    n = u64le(e, 45);
                },
                else => return error.Corrupt,
            }
            if (n > std.math.maxInt(u64) - start) return error.Corrupt;
            if (start + n <= offset) continue;
            // The part of [offset, end) this extent has.
            const from = @max(start, offset);
            const to = @min(start + n, end);
            const out: ?[]u8 = if (dst) |d| d[@intCast(from - offset)..@intCast(to - offset)] else null;
            const within = from - start + skip;
            if (kind == 2) continue; // preallocated: zeros
            if (kind == 0) {
                const stored = e[21..];
                const bytes = if (compression == 0) stored else try fs.decompress(compression, stored, ram_bytes);
                if (within > bytes.len or to - from > bytes.len - within) return error.Corrupt;
                if (out) |o| @memcpy(o, bytes[@intCast(within)..][0..o.len]);
                continue;
            }
            const disk_bytenr = u64le(e, 21);
            const disk_bytes = u64le(e, 29);
            if (disk_bytenr == 0) continue; // a hole
            if (compression == 0) {
                if (within > std.math.maxInt(u64) - disk_bytenr) return error.Corrupt;
                try fs.readLogical(disk_bytenr + within, out, to - from, data);
                continue;
            }
            // Compressed: the whole extent, decompressed.
            if (disk_bytes == 0 or disk_bytes > max_compressed or ram_bytes > max_compressed) return error.Corrupt;
            const stored = fs.compressed[0..@intCast(disk_bytes)];
            if (out == null) {
                try fs.readLogical(disk_bytenr, null, disk_bytes, true);
                continue;
            }
            if (data) {
                // A miss is noted and the load goes on (the bytes are garbage: no decompressing).
                const d = fs.part.disk;
                const missed = d.missed;
                d.missed = false;
                try fs.readLogical(disk_bytenr, stored, disk_bytes, true);
                const now = d.missed;
                d.missed = missed or now;
                if (now) continue;
            } else try fs.readLogical(disk_bytenr, stored, disk_bytes, false);
            const bytes = try fs.decompress(compression, stored, ram_bytes);
            if (within > bytes.len or to - from > bytes.len - within) return error.Corrupt;
            @memcpy(out.?, bytes[@intCast(within)..][0..out.?.len]);
        }
    }

    /// Decompresses an extent (`ram_bytes` long once decompressed) into `fs.decompressed`.
    fn decompress(fs: *Fs, compression: u8, stored: []const u8, ram_bytes: u64) Error![]const u8 {
        if (ram_bytes > max_compressed) return error.Corrupt;
        // As Linux, what decompresses to more than ram_bytes (an inline extent compressed with
        // the rest of its sector) is cut there, and what decompresses to less reads as zeros
        // after it.
        const all = fs.decompressed;
        const n = switch (compression) {
            1 => try inflate(stored, all[0..max_compressed]),
            2 => try unlzo(stored, all[0..max_compressed], fs.sectorsize),
            3 => try unzstd(stored, all),
            else => return error.Unsupported,
        };
        const out = all[0..@intCast(ram_bytes)];
        if (n < out.len) @memset(out[n..], 0);
        return out;
    }
};

/// Whether `block`'s checksum (its first bytes, of the rest) is right.
fn checksumOk(csum: Csum, block: []const u8) bool {
    const body = block[32..];
    switch (csum) {
        .crc32c => return std.hash.crc.Crc32Iscsi.hash(body) == u32le(block, 0),
        .xxhash => return std.hash.XxHash64.hash(0, body) == u64le(block, 0),
        .sha256 => {
            var out: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(body, &out, .{});
            return std.mem.eql(u8, &out, block[0..32]);
        },
        .blake2 => {
            var out: [32]u8 = undefined;
            std.crypto.hash.blake2.Blake2b256.hash(body, &out, .{});
            return std.mem.eql(u8, &out, block[0..32]);
        },
    }
}

// Static: the decompressors' tables are too large for the engine's stack.
var flate: std.compress.flate.Decompress = undefined;
var flate_in: [4096]u8 = undefined;
var zstd: std.compress.zstd.Decompress = undefined;

/// A zlib stream (one per extent).
fn inflate(stored: []const u8, out: []u8) Error!usize {
    var extent: std.Io.Reader = .fixed(stored);
    var in: deflate.Input = .init(&extent, &flate_in);
    var w: std.Io.Writer = .fixed(out);
    flate = .init(&in.reader, .zlib, &.{});
    const n = flate.reader.streamRemaining(&w) catch return error.Corrupt;
    return if (in.cutOff()) error.Corrupt else n;
}

/// A zstd frame (the extent's sectors are zeros after it). The output holds it whole, so any
/// window size goes; it needs a block's room (128 KiB) more than what the frame decompresses to.
fn unzstd(stored: []const u8, out: []u8) Error!usize {
    var in: std.Io.Reader = .fixed(stored);
    var w: std.Io.Writer = .fixed(out);
    zstd = .init(&in, &.{}, .{ .window_len = std.math.maxInt(u32) });
    // A block at a time, until the frame's last (each takes input, or fails).
    var n: usize = 0;
    while (true) {
        n += zstd.reader.stream(&w, .unlimited) catch return error.Corrupt;
        if (zstd.state == .new_frame) return n;
    }
}

/// btrfs's lzo: the total length (4 bytes, little-endian), then segments of a length (4 bytes)
/// and LZO1X data for one sector each; a segment's length doesn't cross a sector boundary (it
/// moves to the next sector instead).
fn unlzo(stored: []const u8, out: []u8, sectorsize: u32) Error!usize {
    if (stored.len < 4) return error.Corrupt;
    const total = u32le(stored, 0);
    if (total < 4 or total > stored.len) return error.Corrupt;
    var at: usize = 4;
    var op: usize = 0;
    while (at < total and op < out.len) {
        const left_in_sector = sectorsize - at % sectorsize;
        if (left_in_sector < 4) {
            at += left_in_sector;
            if (at >= total) break;
        }
        if (total - at < 4) return error.Corrupt;
        const seg = u32le(stored, at);
        at += 4;
        if (seg > total - at) return error.Corrupt;
        op += lzo.decompress(stored[at..][0..seg], out[op..@min(out.len, op + sectorsize)]) catch return error.Corrupt;
        at += seg;
    }
    return op;
}

test nameHash {
    // From a real filesystem's root tree: (ROOT_TREE_DIR DIR_ITEM 2378154706) "default".
    try std.testing.expectEqual(2378154706, nameHash("default"));
}

test "a compressed extent that is cut off anywhere" {
    const text = deflate.sample.text ** 20;
    var zlib_buffer: [2 * text.len]u8 = undefined;
    var stored: std.Io.Writer = .fixed(&zlib_buffer);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var c: std.compress.flate.Compress = try .init(&stored, &window, .zlib, .default);
    try c.writer.writeAll(text);
    try c.finish();
    const zlib = stored.buffered();
    const out = try std.testing.allocator.alloc(u8, 2 * max_compressed);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(text, out[0..try inflate(zlib, out)]);
    for (0..zlib.len) |n| try std.testing.expectError(error.Corrupt, inflate(zlib[0..n], out));
    const zst = &deflate.sample.zstd;
    try std.testing.expectEqualStrings(deflate.sample.text, out[0..try unzstd(zst, out)]);
    for (0..zst.len) |n| try std.testing.expectError(error.Corrupt, unzstd(zst[0..n], out));
}

test {
    _ = lzo;
}
