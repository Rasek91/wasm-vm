//! Reads files from FAT12, FAT16 and FAT32 filesystems (an EFI system partition, or any FAT
//! partition with a boot configuration), for the direct loader. Read-only.
//!
//! The type follows from the cluster count, as the spec says. Long (VFAT) names are matched
//! when their checksum fits the short entry, else the short name; both case-insensitively
//! (ASCII). Names with other characters match only as UTF-8 of their UCS-2.

const std = @import("std");
const disk = @import("disk.zig");
const Part = disk.Part;
const Error = disk.Error || error{Unsupported};

pub const Type = enum { fat12, fat16, fat32 };

const attr_volume_id = 0x08;
const attr_directory = 0x10;
const attr_lfn = 0x0f;

/// A file or directory: its first cluster (0: empty; the root directory of FAT12/16 has its own
/// region instead) and size.
pub const Node = struct {
    cluster: u32,
    size: u64,
    dir: bool,
    /// FAT12/16's root directory.
    root: bool = false,
};

pub const Fs = struct {
    part: Part,
    gpa: std.mem.Allocator,
    type: Type,
    sector_size: u32,
    cluster_size: u32,
    fat_start: u64,
    root_start: u64,
    root_bytes: u64,
    data_start: u64,
    clusters: u32,
    root_cluster: u32,
    serial: u32,
    label: [11]u8,
    /// The FAT sector read last.
    fat_sector: ?u64 = null,
    fat_buffer: []u8,

    /// The filesystem on `part`, or null if it isn't FAT.
    pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Fs {
        if (part.size < 4096) return null;
        var b: [512]u8 = undefined;
        try part.read(0, &b);
        if (b[0] != 0xeb and b[0] != 0xe9) return null;
        const r16 = struct {
            fn f(s: []const u8, at: usize) u16 {
                return std.mem.readInt(u16, s[at..][0..2], .little);
            }
        }.f;
        const r32 = struct {
            fn f(s: []const u8, at: usize) u32 {
                return std.mem.readInt(u32, s[at..][0..4], .little);
            }
        }.f;
        const bps = r16(&b, 11);
        const spc = b[13];
        const reserved = r16(&b, 14);
        const nfats = b[16];
        const root_entries = r16(&b, 17);
        const total: u32 = if (r16(&b, 19) != 0) r16(&b, 19) else r32(&b, 32);
        const fat_size: u32 = if (r16(&b, 22) != 0) r16(&b, 22) else r32(&b, 36);
        if (bps < 512 or bps > 4096 or !std.math.isPowerOfTwo(bps) or spc == 0 or !std.math.isPowerOfTwo(spc) or
            reserved == 0 or nfats == 0 or fat_size == 0 or total == 0) return null;
        const root_sectors = (@as(u32, root_entries) * 32 + bps - 1) / bps;
        const data_sector = @as(u64, reserved) + @as(u64, nfats) * fat_size + root_sectors;
        if (data_sector >= total or @as(u64, total) * bps > part.size) return null;
        const clusters: u32 = @intCast((total - data_sector) / spc);
        const t: Type = if (clusters < 4085) .fat12 else if (clusters < 65525) .fat16 else .fat32;
        const ext: usize = if (t == .fat32) 64 else 36;
        var fs: Fs = .{
            .part = part,
            .gpa = gpa,
            .type = t,
            .sector_size = bps,
            .cluster_size = @as(u32, bps) * spc,
            .fat_start = @as(u64, reserved) * bps,
            .root_start = (@as(u64, reserved) + @as(u64, nfats) * fat_size) * bps,
            .root_bytes = @as(u64, root_entries) * 32,
            .data_start = data_sector * bps,
            .clusters = clusters,
            .root_cluster = if (t == .fat32) r32(&b, 44) else 0,
            .serial = 0,
            .label = @splat(' '),
            .fat_buffer = try gpa.alloc(u8, bps),
        };
        if (b[ext + 2] == 0x29) {
            fs.serial = r32(&b, ext + 3);
            fs.label = b[ext + 7 ..][0..11].*;
        }
        if (t == .fat32 and (fs.root_cluster < 2 or fs.root_cluster >= clusters + 2)) return error.Corrupt;
        return fs;
    }

    /// The volume serial as Linux and GRUB show it ("8F3A-1C31").
    pub fn uuidText(fs: *const Fs, out: *[9]u8) []const u8 {
        return std.fmt.bufPrint(out, "{X:0>4}-{X:0>4}", .{ fs.serial >> 16, fs.serial & 0xffff }) catch unreachable;
    }

    pub fn labelText(fs: *const Fs) []const u8 {
        return std.mem.trimEnd(u8, &fs.label, " ");
    }

    pub fn rootNode(fs: *const Fs) Node {
        if (fs.type == .fat32) return .{ .cluster = fs.root_cluster, .size = std.math.maxInt(u64), .dir = true };
        return .{ .cluster = 0, .size = fs.root_bytes, .dir = true, .root = true };
    }

    /// The cluster after `c` in its chain, or null at the end.
    fn next(fs: *Fs, c: u32) Error!?u32 {
        const at: u64 = switch (fs.type) {
            .fat12 => c + c / 2,
            .fat16 => @as(u64, c) * 2,
            .fat32 => @as(u64, c) * 4,
        };
        var bytes: [4]u8 = undefined;
        const n: usize = if (fs.type == .fat32) 4 else 2;
        for (0..n) |k| bytes[k] = try fs.fatByte(at + k);
        const v: u32 = switch (fs.type) {
            .fat12 => blk: {
                const x = std.mem.readInt(u16, bytes[0..2], .little);
                break :blk if (c % 2 == 0) x & 0xfff else x >> 4;
            },
            .fat16 => std.mem.readInt(u16, bytes[0..2], .little),
            .fat32 => std.mem.readInt(u32, &bytes, .little) & 0x0fff_ffff,
        };
        const end: u32 = switch (fs.type) {
            .fat12 => 0xff8,
            .fat16 => 0xfff8,
            .fat32 => 0x0fff_fff8,
        };
        if (v >= end) return null;
        if (v < 2 or v >= fs.clusters + 2) return error.Corrupt;
        return v;
    }

    fn fatByte(fs: *Fs, at: u64) Error!u8 {
        const sector = at / fs.sector_size;
        if (fs.fat_sector != sector) {
            fs.fat_sector = null;
            try fs.part.read(fs.fat_start + sector * fs.sector_size, fs.fat_buffer);
            fs.fat_sector = sector;
        }
        return fs.fat_buffer[@intCast(at % fs.sector_size)];
    }

    fn clusterOffset(fs: *const Fs, c: u32) Error!u64 {
        if (c < 2 or c >= fs.clusters + 2) return error.Corrupt;
        return fs.data_start + @as(u64, c - 2) * fs.cluster_size;
    }

    /// Reads `len` bytes of `node` from `offset` into `dst` (zeros past its end). Metadata
    /// reads, or with `data` file data reads; a null `dst` prefetches.
    pub fn read(fs: *Fs, node: Node, offset: u64, dst: ?[]u8, len: u64, data: bool) Error!void {
        const avail = if (offset >= node.size) 0 else @min(len, node.size - offset);
        if (dst) |d| @memset(d[@intCast(avail)..@intCast(len)], 0);
        if (avail == 0) return;
        if (node.root) {
            if (data) return fs.part.readData(fs.root_start + offset, if (dst) |d| d[0..@intCast(avail)] else null, avail);
            return fs.part.read(fs.root_start + offset, dst.?[0..@intCast(avail)]);
        }
        const cs = fs.cluster_size;
        var c: ?u32 = if (node.cluster == 0) return error.Corrupt else node.cluster;
        var skip = offset / cs;
        var steps: u64 = 0;
        while (skip > 0) : (skip -= 1) {
            c = try fs.next(c orelse return error.Corrupt);
            steps += 1;
            if (steps > fs.clusters) return error.Corrupt;
        }
        var pos = offset;
        const end = offset + avail;
        while (pos < end) {
            const first = c orelse return error.Corrupt;
            // A run of contiguous clusters.
            var run: u32 = 1;
            c = try fs.next(first);
            while (c != null and c.? == first + run and (pos / cs + run) * cs < end) {
                run += 1;
                c = try fs.next(c.?);
                steps += 1;
                if (steps > fs.clusters) return error.Corrupt;
            }
            const in_cluster = pos % cs;
            const n = @min(@as(u64, run) * cs - in_cluster, end - pos);
            const at = try fs.clusterOffset(first) + in_cluster;
            const done: usize = @intCast(pos - offset);
            if (data) {
                try fs.part.readData(at, if (dst) |d| d[done..] else null, n);
            } else {
                try fs.part.read(at, dst.?[done..][0..@intCast(n)]);
            }
            pos += n;
        }
    }

    pub const Entry = struct { name: []const u8, node: Node };

    /// The directory's bytes (to the end of its chain).
    fn dirBytes(fs: *Fs, dir: Node) Error![]u8 {
        if (dir.root) {
            const out = try fs.gpa.alloc(u8, @intCast(dir.size));
            try fs.part.read(fs.root_start, out);
            return out;
        }
        var out: std.ArrayList(u8) = .empty;
        var c: ?u32 = dir.cluster;
        var n: u32 = 0;
        while (c) |cluster| : (n += 1) {
            if (n > fs.clusters or out.items.len >= 2 << 20) return error.Corrupt;
            const at = out.items.len;
            try out.resize(fs.gpa, at + fs.cluster_size);
            try fs.part.read(try fs.clusterOffset(cluster), out.items[at..]);
            c = try fs.next(cluster);
        }
        return out.items;
    }

    /// The directory's entries (but . and .. and the volume label), or the one named `want`.
    pub fn list(fs: *Fs, dir: Node, want: ?[]const u8) Error![]Entry {
        if (!dir.dir) return error.Corrupt;
        if (dir.cluster == 0 and !dir.root) return &.{};
        const bytes = try fs.dirBytes(dir);
        var out: std.ArrayList(Entry) = .empty;
        var long: [260]u8 = undefined;
        var long_len: usize = 0;
        var long_sum: ?u8 = null;
        var at: usize = 0;
        while (at + 32 <= bytes.len) : (at += 32) {
            const e = bytes[at..][0..32];
            if (e[0] == 0) break;
            if (e[0] == 0xe5) {
                long_sum = null;
                continue;
            }
            if (e[11] & 0x3f == attr_lfn) {
                const seq = e[0] & 0x1f;
                if (e[0] & 0x40 != 0) {
                    long_len = @as(usize, seq) * 13;
                    if (seq == 0 or long_len > 255) {
                        long_sum = null;
                        continue;
                    }
                    @memset(long[0..long_len], 0);
                    long_sum = e[13];
                } else if (long_sum != e[13]) {
                    long_sum = null;
                    continue;
                }
                if (seq == 0 or @as(usize, seq) * 13 > long_len) continue;
                const offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                for (offsets, 0..) |o, k| {
                    const ch = std.mem.readInt(u16, e[o..][0..2], .little);
                    long[(@as(usize, seq) - 1) * 13 + k] = if (ch == 0 or ch == 0xffff) 0 else if (ch < 0x80) @intCast(ch) else '?';
                }
                continue;
            }
            const attr = e[11];
            defer long_sum = null;
            if (attr & attr_volume_id != 0) continue;
            var sum: u8 = 0;
            for (e[0..11]) |ch| sum = (sum >> 1 | sum << 7) +% ch;
            const name = if (long_sum != null and long_sum.? == sum)
                try fs.gpa.dupe(u8, std.mem.sliceTo(long[0..long_len], 0))
            else
                try shortName(fs.gpa, e);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (want) |w| if (!std.ascii.eqlIgnoreCase(w, name)) continue;
            var cluster: u32 = std.mem.readInt(u16, e[26..28], .little);
            if (fs.type == .fat32) cluster |= @as(u32, std.mem.readInt(u16, e[20..22], .little)) << 16;
            const is_dir = attr & attr_directory != 0;
            try out.append(fs.gpa, .{ .name = name, .node = .{
                .cluster = cluster,
                .size = if (is_dir) std.math.maxInt(u64) else std.mem.readInt(u32, e[28..32], .little),
                .dir = is_dir,
            } });
            if (want != null) break;
        }
        return out.items;
    }

    /// The node at `path` (absolute), or null if there is none.
    pub fn lookup(fs: *Fs, path: []const u8) Error!?Node {
        var node = fs.rootNode();
        // The directories walked so far (for ..).
        var stack: std.ArrayList(Node) = .empty;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (stack.pop()) |parent| node = parent;
                continue;
            }
            if (!node.dir) return null;
            const found = try fs.list(node, name);
            if (found.len == 0) return null;
            try stack.append(fs.gpa, node);
            node = found[0].node;
        }
        return node;
    }
};

/// An 8.3 name as text: "NAME.EXT", lower case where the entry's flags (byte 12) say so.
fn shortName(gpa: std.mem.Allocator, e: *const [32]u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const base = std.mem.trimEnd(u8, e[0..8], " ");
    const ext = std.mem.trimEnd(u8, e[8..11], " ");
    for (base, 0..) |ch, k| {
        const c = if (k == 0 and ch == 0x05) 0xe5 else ch;
        try out.append(gpa, if (e[12] & 0x08 != 0) std.ascii.toLower(c) else c);
    }
    if (ext.len > 0) {
        try out.append(gpa, '.');
        for (ext) |ch| try out.append(gpa, if (e[12] & 0x10 != 0) std.ascii.toLower(ch) else ch);
    }
    return out.items;
}
