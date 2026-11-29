//! Reads files from ext2, ext3 and ext4 filesystems, for the direct loader (kernels, initrds
//! and boot configurations). Read-only, and only what finding and reading a file takes.
//!
//! - Block sizes 1 to 64 KiB, 32- and 64-byte group descriptors (64bit), meta_bg.
//! - Files mapped by extent trees (any depth; uninitialized extents read as zeros) or by
//!   ext2/3 block maps (direct, indirect, double and triple indirect blocks); holes read as zeros.
//! - Inline data (files and directories in the inode and its system.data attribute).
//! - Directories are scanned linearly: an htree (dir_index) directory is a valid linear one too,
//!   its index blocks look like empty entries. So largedir and casefold don't matter.
//! - Symlinks (fast and slow) in paths.
//! - Checksums (metadata_csum) aren't verified. The journal is ignored: a filesystem that needs
//!   recovery is read as it is on disk (`needs_recovery` says so), which for files the kernel's
//!   installer wrote long ago is what the kernel would find too.

const std = @import("std");
const disk = @import("disk.zig");
const Part = disk.Part;
const Error = disk.Error || error{Unsupported};

pub const magic = 0xef53;
pub const root_ino = 2;

const incompat_compression = 0x1;
const incompat_recover = 0x4;
const incompat_journal_dev = 0x8;
const incompat_meta_bg = 0x10;
const incompat_64bit = 0x80;
/// Every incompatible feature up to casefold (0x20000) but compression is fine for reading.
const incompat_known = 0x3ffff;
const ro_compat_sparse_super = 0x1;

const flag_extents = 0x80000;
const flag_inline_data = 0x1000_0000;

const extent_magic = 0xf30a;
/// Directory entry types (with the filetype feature).
pub const Kind = enum { file, dir, symlink, other };

pub const Inode = struct {
    ino: u32,
    mode: u16,
    size: u64,
    flags: u32,
    block: [60]u8,
    /// The inode's bytes past the first 128 (extended attributes in the inode), up to 1 KiB.
    extra: []const u8,

    pub fn kind(i: *const Inode) Kind {
        return switch (i.mode & 0xf000) {
            0x8000 => .file,
            0x4000 => .dir,
            0xa000 => .symlink,
            else => .other,
        };
    }
};

/// How a run of logical blocks is stored: from `phys` on (null: a hole), for `len` blocks.
const Mapping = struct { phys: ?u64, len: u64 };

pub const Fs = struct {
    part: Part,
    gpa: std.mem.Allocator,
    block_size: u32,
    inodes_per_group: u32,
    blocks_per_group: u32,
    first_data_block: u32,
    inode_size: u32,
    desc_size: u32,
    groups: u64,
    incompat: u32,
    ro_compat: u32,
    first_meta_bg: u32,
    uuid: [16]u8,
    label: [16]u8,
    needs_recovery: bool,
    /// For walking extent trees and block maps (one node per level at a time).
    node: []u8,
    indirect: [3][]u8,

    /// The filesystem on `part`, or null if it isn't ext2/3/4.
    pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Fs {
        if (part.size < 2048) return null;
        var sb: [1024]u8 = undefined;
        try part.read(1024, &sb);
        if (std.mem.readInt(u16, sb[0x38..0x3a], .little) != magic) return null;
        const r = struct {
            fn u32_(b: []const u8, at: usize) u32 {
                return std.mem.readInt(u32, b[at..][0..4], .little);
            }
            fn u16_(b: []const u8, at: usize) u16 {
                return std.mem.readInt(u16, b[at..][0..2], .little);
            }
        };
        const log_block = r.u32_(&sb, 0x18);
        if (log_block > 6) return error.Corrupt;
        const incompat = r.u32_(&sb, 0x60);
        if (incompat & incompat_journal_dev != 0) return null;
        if (incompat & incompat_compression != 0 or incompat & ~@as(u32, incompat_known) != 0) return error.Unsupported;
        const block_size = @as(u32, 1024) << @intCast(log_block);
        const rev = r.u32_(&sb, 0x4c);
        const inode_size: u32 = if (rev == 0) 128 else r.u16_(&sb, 0x58);
        const desc_size: u32 = if (incompat & incompat_64bit != 0) @max(32, r.u16_(&sb, 0xfe)) else 32;
        const blocks_per_group = r.u32_(&sb, 0x20);
        const inodes_per_group = r.u32_(&sb, 0x28);
        const first_data_block = r.u32_(&sb, 0x14);
        var blocks: u64 = r.u32_(&sb, 0x4);
        if (incompat & incompat_64bit != 0) blocks |= @as(u64, r.u32_(&sb, 0x150)) << 32;
        if (inode_size < 128 or inode_size > block_size or !std.math.isPowerOfTwo(inode_size) or desc_size > 1024 or
            blocks_per_group == 0 or inodes_per_group == 0 or blocks <= first_data_block) return error.Corrupt;
        var fs: Fs = .{
            .part = part,
            .gpa = gpa,
            .block_size = block_size,
            .inodes_per_group = inodes_per_group,
            .blocks_per_group = blocks_per_group,
            .first_data_block = first_data_block,
            .inode_size = inode_size,
            .desc_size = desc_size,
            .groups = (blocks - first_data_block + blocks_per_group - 1) / blocks_per_group,
            .incompat = incompat,
            .ro_compat = r.u32_(&sb, 0x64),
            .first_meta_bg = r.u32_(&sb, 0x104),
            .uuid = sb[0x68..0x78].*,
            .label = sb[0x78..0x88].*,
            .needs_recovery = incompat & incompat_recover != 0,
            .node = try gpa.alloc(u8, block_size),
            .indirect = undefined,
        };
        for (&fs.indirect) |*b| b.* = try gpa.alloc(u8, block_size);
        return fs;
    }

    pub fn labelText(fs: *const Fs) []const u8 {
        return std.mem.sliceTo(&fs.label, 0);
    }

    fn hasSuper(fs: *const Fs, group: u64) bool {
        if (fs.ro_compat & ro_compat_sparse_super == 0 or group <= 1) return true;
        for ([_]u64{ 3, 5, 7 }) |base| {
            var p = base;
            while (p < group) p *= base;
            if (p == group) return true;
        }
        return false;
    }

    /// The block that holds group `group`'s descriptor.
    fn descBlock(fs: *const Fs, group: u64) u64 {
        const per_block = fs.block_size / fs.desc_size;
        const bg = group / per_block;
        if (fs.incompat & incompat_meta_bg != 0 and bg >= fs.first_meta_bg) {
            const first = bg * per_block;
            return fs.first_data_block + first * fs.blocks_per_group + @intFromBool(fs.hasSuper(first));
        }
        return fs.first_data_block + 1 + bg;
    }

    fn readBlocks(fs: *const Fs, block: u64, offset: u64, dst: []u8) Error!void {
        if (block > fs.part.size / fs.block_size) return error.Corrupt;
        return fs.part.read(block * fs.block_size + offset, dst);
    }

    pub fn inode(fs: *const Fs, ino: u32) Error!Inode {
        if (ino == 0) return error.Corrupt;
        const group = (ino - 1) / fs.inodes_per_group;
        const index = (ino - 1) % fs.inodes_per_group;
        if (group >= fs.groups) return error.Corrupt;
        const per_block = fs.block_size / fs.desc_size;
        var desc: [64]u8 = @splat(0);
        try fs.readBlocks(fs.descBlock(group), (group % per_block) * fs.desc_size, desc[0..@min(fs.desc_size, 64)]);
        var table: u64 = std.mem.readInt(u32, desc[0x8..0xc], .little);
        if (fs.desc_size >= 64) table |= @as(u64, std.mem.readInt(u32, desc[0x28..0x2c], .little)) << 32;
        const raw = try fs.gpa.alloc(u8, @min(fs.inode_size, 1024));
        try fs.readBlocks(table, @as(u64, index) * fs.inode_size, raw);
        var size: u64 = std.mem.readInt(u32, raw[0x4..0x8], .little);
        size |= @as(u64, std.mem.readInt(u32, raw[0x6c..0x70], .little)) << 32;
        return .{
            .ino = ino,
            .mode = std.mem.readInt(u16, raw[0..2], .little),
            .size = size,
            .flags = std.mem.readInt(u32, raw[0x20..0x24], .little),
            .block = raw[0x28..0x64].*,
            .extra = raw[128..],
        };
    }

    /// Where logical block `lblk` of `i` is, and for how many blocks from there on.
    fn map(fs: *Fs, i: *const Inode, lblk: u64) Error!Mapping {
        if (i.flags & flag_extents != 0) return fs.mapExtents(i, lblk);
        return fs.mapIndirect(i, lblk);
    }

    fn mapExtents(fs: *Fs, i: *const Inode, lblk: u64) Error!Mapping {
        var node: []const u8 = &i.block;
        // The first block past the subtree being searched (the next sibling's start).
        var limit: u64 = std.math.maxInt(u32) + 1;
        var depth_left: u32 = 8;
        while (true) {
            if (node.len < 12 or std.mem.readInt(u16, node[0..2], .little) != extent_magic) return error.Corrupt;
            const n = std.mem.readInt(u16, node[2..4], .little);
            const depth = std.mem.readInt(u16, node[6..8], .little);
            if (12 + @as(usize, n) * 12 > node.len) return error.Corrupt;
            // The last entry that starts at or before lblk.
            var found: ?usize = null;
            for (0..n) |k| {
                const start = std.mem.readInt(u32, node[12 + 12 * k ..][0..4], .little);
                if (start > lblk) {
                    limit = @min(limit, start);
                    break;
                }
                found = k;
            }
            const k = found orelse return .{ .phys = null, .len = limit - lblk };
            const e = node[12 + 12 * k ..][0..12];
            const start = std.mem.readInt(u32, e[0..4], .little);
            if (depth == 0) {
                var len: u64 = std.mem.readInt(u16, e[4..6], .little);
                const uninit = len > 32768;
                if (uninit) len -= 32768;
                if (lblk >= start + len) return .{ .phys = null, .len = limit - lblk };
                const phys = @as(u64, std.mem.readInt(u16, e[6..8], .little)) << 32 | std.mem.readInt(u32, e[8..12], .little);
                const left = start + len - lblk;
                return .{ .phys = if (uninit) null else phys + (lblk - start), .len = left };
            }
            depth_left -= 1;
            if (depth_left == 0) return error.Corrupt;
            const child = @as(u64, std.mem.readInt(u16, e[8..10], .little)) << 32 | std.mem.readInt(u32, e[4..8], .little);
            try fs.readBlocks(child, 0, fs.node);
            node = fs.node;
        }
    }

    fn mapIndirect(fs: *Fs, i: *const Inode, lblk: u64) Error!Mapping {
        const first = try fs.indirectBlock(i, lblk);
        if (first == 0) return .{ .phys = null, .len = 1 };
        // Coalesce what follows contiguously (a few hundred blocks at a time).
        var len: u64 = 1;
        while (len < 256 and try fs.indirectBlock(i, lblk + len) == first + len) len += 1;
        return .{ .phys = first, .len = len };
    }

    /// The physical block of logical block `lblk` in an ext2/3 block map (0: a hole).
    fn indirectBlock(fs: *Fs, i: *const Inode, lblk: u64) Error!u64 {
        const per: u64 = fs.block_size / 4;
        const ptr = struct {
            fn f(b: []const u8, k: u64) u32 {
                return std.mem.readInt(u32, b[@intCast(4 * k)..][0..4], .little);
            }
        }.f;
        if (lblk < 12) return ptr(&i.block, lblk);
        var rest = lblk - 12;
        var levels: usize = 1;
        var span = per;
        while (rest >= span) : (levels += 1) {
            if (levels == 3) return 0;
            rest -= span;
            span *= per;
        }
        var block: u64 = ptr(&i.block, 11 + levels);
        var level: usize = 0;
        while (level < levels) : (level += 1) {
            if (block == 0) return 0;
            span /= per;
            try fs.readBlocks(block, 0, fs.indirect[level]);
            block = ptr(fs.indirect[level], rest / span);
            rest %= span;
        }
        return block;
    }

    /// An inline-data inode's bytes: i_block, then the system.data attribute.
    fn inlineData(fs: *Fs, i: *const Inode) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(fs.gpa, &i.block);
        if (i.extra.len >= 4) {
            const extra_isize = std.mem.readInt(u16, i.extra[0..2], .little);
            if (extra_isize + 4 <= i.extra.len and std.mem.readInt(u32, i.extra[extra_isize..][0..4], .little) == 0xea02_0000) {
                const base = extra_isize + 4;
                var at: usize = base;
                while (at + 16 <= i.extra.len) {
                    const name_len = i.extra[at];
                    const index = i.extra[at + 1];
                    if (name_len == 0 and index == 0) break;
                    const value_offs = std.mem.readInt(u16, i.extra[at + 2 ..][0..2], .little);
                    const value_size = std.mem.readInt(u32, i.extra[at + 8 ..][0..4], .little);
                    if (at + 16 + name_len > i.extra.len) break;
                    const name = i.extra[at + 16 ..][0..name_len];
                    if (index == 7 and std.mem.eql(u8, name, "data")) {
                        if (base + value_offs + value_size > i.extra.len) return error.Corrupt;
                        try out.appendSlice(fs.gpa, i.extra[base + value_offs ..][0..value_size]);
                        break;
                    }
                    at += std.mem.alignForward(usize, 16 + name_len, 4);
                }
            }
        }
        return out.items;
    }

    /// Reads `len` bytes of `i` from `offset` into `dst` (zeros past its end). Metadata reads,
    /// or with `data` file data reads (`disk.Disk.readData`); a null `dst` prefetches.
    pub fn read(fs: *Fs, i: *const Inode, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        const fast_symlink = i.kind() == .symlink and i.size < 60 and i.flags & (flag_extents | flag_inline_data) == 0;
        if (fast_symlink or i.flags & flag_inline_data != 0) {
            const bytes = if (fast_symlink) &i.block else try fs.inlineData(i);
            const d = dst orelse return;
            for (d[0..@intCast(len)], 0..) |*b, k| b.* = if (offset + k < @min(bytes.len, i.size)) bytes[@intCast(offset + k)] else 0;
            return;
        }
        const bs = fs.block_size;
        var pos = offset;
        const end = offset + len;
        while (pos < end) {
            const done: usize = @intCast(pos - offset);
            if (pos >= i.size) {
                if (dst) |d| @memset(d[done..@intCast(len)], 0);
                return;
            }
            const lblk = pos / bs;
            const in_block = pos % bs;
            const m = try fs.map(i, lblk);
            const n = @min(m.len * bs - in_block, end - pos, i.size - pos);
            if (m.phys) |phys| {
                if (phys + m.len > fs.part.size / bs) return error.Corrupt;
                const at = phys * bs + in_block;
                if (data) {
                    try fs.part.readData(at, if (dst) |d| d[done..] else null, n);
                } else {
                    try fs.part.read(at, dst.?[done..][0..@intCast(n)]);
                }
            } else if (dst) |d| @memset(d[done..][0..@intCast(n)], 0);
            pos += n;
        }
    }

    /// The whole file (metadata reads), at most `max` bytes of it.
    pub fn readAll(fs: *Fs, i: *const Inode, max: u64) Error![]u8 {
        if (i.size > max) return error.Unsupported;
        const out = try fs.gpa.alloc(u8, @intCast(i.size));
        try fs.read(i, 0, out, out.len, false);
        return out;
    }

    pub const Entry = struct { name: []const u8, ino: u32 };

    /// The entries of directory `dir` (but . and ..), or of the one whose name is `want`.
    pub fn list(fs: *Fs, dir: *const Inode, want: ?[]const u8) Error![]Entry {
        if (dir.kind() != .dir) return error.Corrupt;
        var out: std.ArrayList(Entry) = .empty;
        if (dir.flags & flag_inline_data != 0) {
            const bytes = try fs.inlineData(dir);
            try fs.entries(bytes[4..@min(bytes.len, @max(4, dir.size))], want, &out);
            return out.items;
        }
        const block = try fs.gpa.alloc(u8, fs.block_size);
        var pos: u64 = 0;
        while (pos < dir.size) : (pos += fs.block_size) {
            try fs.read(dir, pos, block, fs.block_size, false);
            try fs.entries(block, want, &out);
            if (want != null and out.items.len > 0) break;
        }
        return out.items;
    }

    fn entries(fs: *Fs, bytes: []const u8, want: ?[]const u8, out: *std.ArrayList(Entry)) Error!void {
        var at: usize = 0;
        while (at + 8 <= bytes.len) {
            const ino = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const rec_len = std.mem.readInt(u16, bytes[at + 4 ..][0..2], .little);
            const name_len = bytes[at + 6];
            if (rec_len < 8 or at + rec_len > bytes.len or 8 + @as(usize, name_len) > rec_len) return;
            const name = bytes[at + 8 ..][0..name_len];
            at += rec_len;
            if (ino == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (want) |w| if (!std.mem.eql(u8, w, name)) continue;
            try out.append(fs.gpa, .{ .name = try fs.gpa.dupe(u8, name), .ino = ino });
            if (want != null) return;
        }
    }

    /// The inode at `path` (absolute; symlinks followed), or null if there is none.
    pub fn lookup(fs: *Fs, path: []const u8) Error!?Inode {
        var current = try fs.inode(root_ino);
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
                const target = try fs.readAll(&next, 4096);
                if (target.len > 0 and target[0] == '/') {
                    current = try fs.inode(root_ino);
                    stack.clearRetainingCapacity();
                }
                rest = try std.mem.concat(fs.gpa, u8, &.{ target, "/", rest });
                continue;
            }
            try stack.append(fs.gpa, current);
            current = next;
        }
    }
};
