//! Builds an ext4 filesystem from a `Tree` (image/tree.zig), without mke2fs or root.
//!
//! The filesystem: 4 KiB blocks, 256-byte inodes, extents, file types in directory entries,
//! flex_bg (every group's bitmaps and inode table at the start of the disk), sparse_super,
//! large_file, dir_nlink, extra_isize and dir_index (the kernel may index directories that grow;
//! the ones written here are linear). No journal and no metadata checksums. Files whose 4 KiB
//! blocks are all zero get holes there.
//!
//! The layout is chosen for lazy loading: metadata first (superblock, group descriptors,
//! bitmaps, inode tables, the inodes numbered in tree order), then all directory blocks
//! together, then the files in tree order. So a boot that walks directories and reads a few
//! files touches few chunks, and free space stays zero (zero chunks aren't stored).
//!
//! `plan` computes the layout and the metadata in memory; `render` then produces any byte range
//! of the image, reading file contents from the tree's sources as needed, so the image is never
//! held in memory as a whole.

const std = @import("std");
const Io = std.Io;
const tree_mod = @import("tree.zig");
const Tree = tree_mod.Tree;
const Node = tree_mod.Node;

pub const block_size = 4096;
const blocks_per_group = 8 * block_size;
const inode_size = 256;
const inodes_per_block = block_size / inode_size;
const desc_size = 32;
const first_ino = 11;
const root_ino = 2;
const lost_found_ino = 11;
/// Extents hold at most this many blocks (initialized extents).
const max_extent_len = 32768;
const extents_per_block = (block_size - 12) / 12;

const compat_dir_index = 0x20;
const incompat_filetype = 0x2;
const incompat_extents = 0x40;
const incompat_flex_bg = 0x200;
const ro_compat_sparse_super = 0x1;
const ro_compat_large_file = 0x2;
const ro_compat_dir_nlink = 0x20;
const ro_compat_extra_isize = 0x40;

const flag_extents = 0x80000;

pub const Options = struct {
    /// The filesystem's size in blocks (null: `minBlocks` plus `free_bytes`).
    blocks: ?u64 = null,
    free_bytes: u64 = 256 << 20,
    /// The size (from `free_bytes`) is rounded up to a multiple of this many blocks.
    align_blocks: u64 = 1,
    /// Inodes at least (null: one per 16 KiB, and enough for the tree plus 4096).
    inodes: ?u32 = null,
    uuid: [16]u8 = @splat(0),
    label: []const u8 = "",
    /// The filesystem's times (creation, last write).
    time: i64 = 0,
};

pub const Error = error{ OutOfMemory, TooSmall, TooLarge, TooManyInodes } || tree_mod.Error || Io.File.OpenError || Io.File.ReadPositionalError;

/// A run of blocks: physical start and length.
const Run = struct { start: u64, len: u64 };

/// Something rendered at a block: metadata in memory, or a range of a file.
const Piece = struct {
    block: u64,
    /// Bytes (the last block may be partial: the rest is zero).
    len: u64,
    source: union(enum) {
        mem: []const u8,
        data: struct { node: *const Node, offset: u64 },
    },
};

pub const Image = struct {
    arena: std.heap.ArenaAllocator,
    blocks: u64,
    pieces: []Piece,
    /// Used inodes and blocks, for the report.
    used_inodes: u32,
    used_blocks: u64,
    files: u32,
    dirs: u32,

    pub fn deinit(img: *Image) void {
        img.arena.deinit();
    }

    pub fn size(img: *const Image) u64 {
        return img.blocks * block_size;
    }

    /// Fills `out` with the image's bytes from `offset` on.
    pub fn render(img: *const Image, io: Io, offset: u64, out: []u8) Error!void {
        @memset(out, 0);
        const end = offset + out.len;
        // The first piece that ends after `offset`.
        var i = std.sort.lowerBound(Piece, img.pieces, offset, struct {
            fn f(at: u64, p: Piece) std.math.Order {
                return std.math.order(at, p.block * block_size + p.len);
            }
        }.f);
        while (i < img.pieces.len) : (i += 1) {
            const p = img.pieces[i];
            const start = p.block * block_size;
            if (start >= end) break;
            const from = @max(start, offset);
            const to = @min(start + p.len, end);
            if (to <= from) continue;
            const dst = out[@intCast(from - offset)..@intCast(to - offset)];
            switch (p.source) {
                .mem => |bytes| @memcpy(dst, bytes[@intCast(from - start)..][0..dst.len]),
                .data => |d| try readData(io, d.node, d.offset + (from - start), dst),
            }
        }
    }
};

/// Writes the image to `file` as a sparse raw file (zero runs aren't written).
pub fn writeRaw(img: *const Image, io: Io, file: Io.File, buffer: []u8) !void {
    std.debug.assert(buffer.len % block_size == 0);
    var at: u64 = 0;
    while (at < img.size()) {
        const n: usize = @intCast(@min(buffer.len, img.size() - at));
        const b = buffer[0..n];
        try img.render(io, at, b);
        var k: usize = 0;
        while (k < n) : (k += block_size) {
            const blk = b[k..@min(k + block_size, n)];
            if (!std.mem.allEqual(u8, blk, 0)) try file.writePositionalAll(io, blk, at + k);
        }
        at += n;
    }
    try file.setLength(io, img.size());
}

fn readData(io: Io, n: *const Node, at: u64, dst: []u8) Error!void {
    switch (n.data) {
        .bytes => |b| @memcpy(dst, b[@intCast(at)..][0..dst.len]),
        .path, .range => {
            const path, const base = source(n);
            const got = try tree_mod.readAt(io, path, base + at, dst);
            // A file that shrank since it was read: zeros.
            @memset(dst[got..], 0);
        },
    }
}

/// The host file of a node's data and where in it the data starts.
fn source(n: *const Node) struct { []const u8, u64 } {
    return switch (n.data) {
        .path => |path| .{ path, 0 },
        .range => |r| .{ r.path, r.offset },
        .bytes => unreachable,
    };
}

/// The layout under construction.
const Planner = struct {
    gpa: std.mem.Allocator,
    pieces: std.ArrayList(Piece) = .empty,
    /// Nodes by inode number - 1 (null: reserved or unused).
    inodes: std.ArrayList(?*Node) = .empty,
    /// The next block to allocate.
    next_block: u64 = 0,
    reserved: []const Run = &.{},
    /// Blocks skipped by `allocContiguous` (free).
    gaps: std.ArrayList(Run) = .empty,
    /// Parent directory by inode number - 1 (directories).
    parents: []u32 = &.{},
    dirs: u32 = 0,
    files: u32 = 0,

    /// Allocates `n` blocks from the cursor on, around the reserved runs (backup superblocks):
    /// appended to `runs`.
    fn alloc(p: *Planner, n: u64, runs: *std.ArrayList(Run)) Error!void {
        var left = n;
        while (left > 0) {
            p.skipReserved();
            var take = left;
            for (p.reserved) |r| {
                if (r.start >= p.next_block) {
                    take = @min(take, r.start - p.next_block);
                    break;
                }
            }
            try runs.append(p.gpa, .{ .start = p.next_block, .len = take });
            p.next_block += take;
            left -= take;
        }
    }

    /// `n` contiguous blocks.
    fn allocContiguous(p: *Planner, n: u64) u64 {
        while (true) {
            p.skipReserved();
            const start = p.next_block;
            const clash = for (p.reserved) |r| {
                if (r.start >= start and r.start < start + n) break true;
            } else false;
            if (!clash) {
                p.next_block += n;
                return start;
            }
            // Past the reserved run that is in the way; the blocks before it stay free.
            for (p.reserved) |r| {
                if (r.start >= start and r.start < start + n) {
                    if (r.start > start) p.gaps.append(p.gpa, .{ .start = start, .len = r.start - start }) catch {};
                    p.next_block = r.start + r.len;
                    break;
                }
            }
        }
    }

    const addPieces = addPiecesImpl;

    fn skipReserved(p: *Planner) void {
        for (p.reserved) |r| {
            if (p.next_block >= r.start and p.next_block < r.start + r.len) p.next_block = r.start + r.len;
        }
    }
};

/// Groups with a backup superblock and descriptors (sparse_super): 0, 1, and powers of 3, 5, 7.
fn hasSuper(group: u64) bool {
    if (group <= 1) return true;
    for ([_]u64{ 3, 5, 7 }) |b| {
        var x = b;
        while (x < group) x *= b;
        if (x == group) return true;
    }
    return false;
}

/// Blocks a directory's entries take (each block's entries end with one that fills it).
fn dirBlocks(n: *const Node) u64 {
    var blocks: u64 = 1;
    var used: u64 = 12 + 12; // . and ..
    for (n.children.items) |e| {
        const len = entryLen(e.name.len);
        if (used + len > block_size) {
            blocks += 1;
            used = 0;
        }
        used += len;
    }
    // lost+found gets room to reconnect files into without allocating (as mke2fs does).
    if (n.ino == lost_found_ino) blocks = @max(blocks, 4);
    return blocks;
}

fn entryLen(name_len: usize) u64 {
    return std.mem.alignForward(u64, 8 + name_len, 4);
}

fn fileType(n: *const Node) u8 {
    return switch (n.kind) {
        .file => 1,
        .dir => 2,
        .char => 3,
        .block => 4,
        .fifo => 5,
        .socket => 6,
        .symlink => 7,
    };
}

fn modeType(n: *const Node) u16 {
    return switch (n.kind) {
        .file => 0o100000,
        .dir => 0o040000,
        .char => 0o020000,
        .block => 0o060000,
        .fifo => 0o010000,
        .socket => 0o140000,
        .symlink => 0o120000,
    };
}

/// Lays out the filesystem for `t` (which gains /lost+found if it has none, and inode numbers).
pub fn plan(gpa: std.mem.Allocator, io: Io, t: *Tree, options: Options) Error!Image {
    var img: Image = .{ .arena = .init(gpa), .blocks = 0, .pieces = &.{}, .used_inodes = 0, .used_blocks = 0, .files = 0, .dirs = 0 };
    errdefer img.arena.deinit();
    const arena = img.arena.allocator();
    var p: Planner = .{ .gpa = arena };

    if (t.root.find("lost+found") == null) {
        try t.put(t.root, "lost+found", try t.node(.{ .kind = .dir, .mode = 0o700, .mtime = options.time }));
    }
    // Inode numbers in tree order; reserved ones first.
    try p.inodes.appendNTimes(arena, null, first_ino - 1);
    resetInodes(t.root);
    t.root.ino = root_ino;
    p.inodes.items[root_ino - 1] = t.root;
    const lf = t.root.find("lost+found").?;
    if (lf.kind != .dir) return error.NotADirectory;
    lf.ino = lost_found_ino;
    try p.inodes.append(arena, lf);
    try number(&p, t.root, arena);
    t.root.links = 2;
    countLinks(t.root);
    p.parents = try arena.alloc(u32, p.inodes.items.len);
    @memset(p.parents, root_ino);
    recordParents(p.parents, t.root);

    // Holes of regular files (all-zero blocks), read now.
    const runs = try arena.alloc([]const Run, p.inodes.items.len);
    @memset(runs, &.{});
    var data_blocks: u64 = 0;
    var dir_blocks: u64 = 0;
    for (p.inodes.items, 0..) |maybe, i| {
        const n = maybe orelse continue;
        switch (n.kind) {
            .file => {
                runs[i] = try dataRuns(arena, io, n);
                for (runs[i]) |r| data_blocks += r.len + 1; // an extent block at most per run
                p.files += 1;
            },
            .dir => {
                dir_blocks += dirBlocks(n);
                p.dirs += 1;
            },
            .symlink => if (n.target.len >= 60) {
                data_blocks += 1;
            },
            else => {},
        }
    }

    // Sizes.
    const used_inodes: u32 = @intCast(p.inodes.items.len);
    const min_data = dir_blocks + data_blocks;
    const estimate = min_data + min_data / 64 + 1024;
    var want_blocks = options.blocks orelse std.mem.alignForward(
        u64,
        estimate + (std.math.divCeil(u64, options.free_bytes, block_size) catch unreachable),
        options.align_blocks,
    );
    // A last group too small for its metadata: make it bigger.
    while (options.blocks == null and want_blocks % blocks_per_group != 0 and want_blocks % blocks_per_group < 256) {
        want_blocks = std.mem.alignForward(u64, want_blocks + 256, options.align_blocks);
    }
    if (want_blocks > std.math.maxInt(u32)) return error.TooLarge;
    const groups = std.math.divCeil(u64, want_blocks, blocks_per_group) catch unreachable;
    const want_inodes: u64 = @max(options.inodes orelse 0, used_inodes + 4096, want_blocks * block_size / 16384);
    var ipg = std.mem.alignForward(u64, std.math.divCeil(u64, want_inodes, groups) catch unreachable, inodes_per_block);
    ipg = @max(ipg, inodes_per_block);
    if (ipg > blocks_per_group) {
        if (options.inodes != null) return error.TooManyInodes;
        ipg = blocks_per_group;
    }
    if (ipg * groups < used_inodes) return error.TooManyInodes;
    const itable_blocks = ipg / inodes_per_block;
    const gdt_blocks = std.math.divCeil(u64, groups * desc_size, block_size) catch unreachable;
    const total = want_blocks;
    // The last group must hold at least its own backup superblock, if it has one.
    if (total - (groups - 1) * blocks_per_group < 1 + gdt_blocks + 1) return error.TooSmall;

    // Backup superblocks and descriptors.
    var reserved: std.ArrayList(Run) = .empty;
    for (1..@intCast(groups)) |i| {
        const g: u64 = i;
        if (hasSuper(g)) try reserved.append(arena, .{ .start = g * blocks_per_group, .len = 1 + gdt_blocks });
    }
    p.reserved = reserved.items;
    p.next_block = 1 + gdt_blocks;

    // Metadata of all groups (flex_bg), then directories, symlinks and files.
    const block_bitmaps = p.allocContiguous(groups);
    const inode_bitmaps = p.allocContiguous(groups);
    const inode_tables = p.allocContiguous(groups * itable_blocks);
    const inode_bytes = try arena.alloc(u8, @as(usize, used_inodes) * inode_size);
    @memset(inode_bytes, 0);

    for (p.inodes.items) |maybe| {
        const n = maybe orelse continue;
        if (n.kind != .dir) continue;
        const nb = dirBlocks(n);
        var dr: std.ArrayList(Run) = .empty;
        try p.alloc(nb, &dr);
        const bytes = try arena.alloc(u8, @intCast(nb * block_size));
        writeDir(n, p.parents[n.ino - 1], bytes);
        try p.addPieces(dr.items, bytes);
        try writeExtentInode(&p, n, inode_bytes, &.{.{ .logical = 0, .run = dr.items }}, nb * block_size);
    }
    for (p.inodes.items) |maybe| {
        const n = maybe orelse continue;
        if (n.kind != .symlink) continue;
        if (n.target.len < 60) {
            writeInode(n, inode_bytes, n.target.len, 0, 0);
            const ib = inodeAt(inode_bytes, n.ino);
            @memcpy(ib[0x28..][0..n.target.len], n.target);
            continue;
        }
        var sr: std.ArrayList(Run) = .empty;
        try p.alloc(1, &sr);
        const bytes = try arena.alloc(u8, block_size);
        @memset(bytes, 0);
        @memcpy(bytes[0..n.target.len], n.target);
        try p.addPieces(sr.items, bytes);
        try writeExtentInode(&p, n, inode_bytes, &.{.{ .logical = 0, .run = sr.items }}, n.target.len);
    }
    for (p.inodes.items, 0..) |maybe, i| {
        const n = maybe orelse continue;
        switch (n.kind) {
            .file => {
                var mapped: std.ArrayList(Mapped) = .empty;
                for (runs[i]) |r| {
                    var phys: std.ArrayList(Run) = .empty;
                    try p.alloc(r.len, &phys);
                    try mapped.append(arena, .{ .logical = r.start, .run = phys.items });
                    // The file's bytes for these blocks.
                    var logical = r.start;
                    for (phys.items) |ph| {
                        const off = logical * block_size;
                        const len = @min(ph.len * block_size, n.size - off);
                        try p.pieces.append(arena, .{ .block = ph.start, .len = len, .source = .{ .data = .{ .node = n, .offset = off } } });
                        logical += ph.len;
                    }
                }
                try writeExtentInode(&p, n, inode_bytes, mapped.items, n.size);
            },
            .char, .block => {
                writeInode(n, inode_bytes, 0, 0, 0);
                const ib = inodeAt(inode_bytes, n.ino);
                const major = n.major;
                const minor = n.minor;
                if (major < 256 and minor < 256) {
                    std.mem.writeInt(u32, ib[0x28..0x2c], major << 8 | minor, .little);
                } else {
                    std.mem.writeInt(u32, ib[0x2c..0x30], (minor & 0xff) | major << 8 | (minor & ~@as(u32, 0xff)) << 12, .little);
                }
            },
            .fifo, .socket => writeInode(n, inode_bytes, 0, 0, 0),
            else => {},
        }
    }
    if (p.next_block > total) return error.TooSmall;

    // Bitmaps and group descriptors.
    const free_inodes_total = groups * ipg - used_inodes;
    const bitmaps = try arena.alloc(u8, @intCast(2 * groups * block_size));
    @memset(bitmaps, 0);
    const gdt = try arena.alloc(u8, @intCast(gdt_blocks * block_size));
    @memset(gdt, 0);
    // Used blocks: everything below the cursor except free gaps (none: allocation is dense up to
    // the cursor, the reserved runs are used too) and the reserved runs above it.
    var free_blocks_total: u64 = 0;
    for (0..@intCast(groups)) |gi| {
        const g: u64 = gi;
        const bb = bitmaps[@intCast(g * block_size)..][0..block_size];
        const ib = bitmaps[@intCast((groups + g) * block_size)..][0..block_size];
        const first = g * blocks_per_group;
        const count: usize = @intCast(@min(blocks_per_group, total - first));
        var free: u64 = 0;
        for (0..count) |k| {
            const b = first + k;
            const in_gap = for (p.gaps.items) |r| {
                if (b >= r.start and b < r.start + r.len) break true;
            } else false;
            const used = (b < p.next_block and !in_gap) or for (reserved.items) |r| {
                if (b >= r.start and b < r.start + r.len) break true;
            } else false;
            if (used) bb[k / 8] |= @as(u8, 1) << @intCast(k % 8) else free += 1;
        }
        // Padding past the end of the filesystem.
        for (count..blocks_per_group) |k| bb[k / 8] |= @as(u8, 1) << @intCast(k % 8);
        var free_inodes: u64 = 0;
        var used_dirs: u64 = 0;
        for (0..@intCast(ipg)) |k| {
            const ino = g * ipg + k + 1;
            if (ino <= used_inodes) {
                ib[k / 8] |= @as(u8, 1) << @intCast(k % 8);
                if (p.inodes.items[@intCast(ino - 1)]) |n| {
                    if (n.kind == .dir) used_dirs += 1;
                }
            } else free_inodes += 1;
        }
        for (@intCast(ipg)..block_size * 8) |k| ib[k / 8] |= @as(u8, 1) << @intCast(k % 8);
        free_blocks_total += free;
        const d = gdt[gi * desc_size ..][0..desc_size];
        std.mem.writeInt(u32, d[0x00..0x04], @intCast(block_bitmaps + g), .little);
        std.mem.writeInt(u32, d[0x04..0x08], @intCast(inode_bitmaps + g), .little);
        std.mem.writeInt(u32, d[0x08..0x0c], @intCast(inode_tables + g * itable_blocks), .little);
        std.mem.writeInt(u16, d[0x0c..0x0e], @intCast(free), .little);
        std.mem.writeInt(u16, d[0x0e..0x10], @intCast(free_inodes), .little);
        std.mem.writeInt(u16, d[0x10..0x12], @intCast(used_dirs), .little);
    }

    // Superblocks: the primary one and the backups (with their group number).
    const sb = try arena.alloc(u8, block_size);
    @memset(sb, 0);
    const s = sb[1024..][0..1024];
    std.mem.writeInt(u32, s[0x00..0x04], @intCast(groups * ipg), .little);
    std.mem.writeInt(u32, s[0x04..0x08], @intCast(total), .little);
    std.mem.writeInt(u32, s[0x0c..0x10], @intCast(free_blocks_total), .little);
    std.mem.writeInt(u32, s[0x10..0x14], @intCast(free_inodes_total), .little);
    std.mem.writeInt(u32, s[0x18..0x1c], 2, .little); // 1024 << 2
    std.mem.writeInt(u32, s[0x1c..0x20], 2, .little);
    std.mem.writeInt(u32, s[0x20..0x24], blocks_per_group, .little);
    std.mem.writeInt(u32, s[0x24..0x28], blocks_per_group, .little);
    std.mem.writeInt(u32, s[0x28..0x2c], @intCast(ipg), .little);
    std.mem.writeInt(u32, s[0x30..0x34], @truncate(@as(u64, @bitCast(options.time))), .little);
    std.mem.writeInt(u16, s[0x36..0x38], 0xffff, .little); // no mount count checks
    std.mem.writeInt(u16, s[0x38..0x3a], 0xef53, .little);
    std.mem.writeInt(u16, s[0x3a..0x3c], 1, .little); // clean
    std.mem.writeInt(u16, s[0x3c..0x3e], 1, .little); // errors: continue
    std.mem.writeInt(u32, s[0x40..0x44], @truncate(@as(u64, @bitCast(options.time))), .little);
    std.mem.writeInt(u32, s[0x4c..0x50], 1, .little); // dynamic revision
    std.mem.writeInt(u32, s[0x54..0x58], first_ino, .little);
    std.mem.writeInt(u16, s[0x58..0x5a], inode_size, .little);
    std.mem.writeInt(u32, s[0x5c..0x60], compat_dir_index, .little);
    std.mem.writeInt(u32, s[0x60..0x64], incompat_filetype | incompat_extents | incompat_flex_bg, .little);
    std.mem.writeInt(u32, s[0x64..0x68], ro_compat_sparse_super | ro_compat_large_file | ro_compat_dir_nlink | ro_compat_extra_isize, .little);
    @memcpy(s[0x68..0x78], &options.uuid);
    const label_len = @min(options.label.len, 16);
    @memcpy(s[0x78..][0..label_len], options.label[0..label_len]);
    // The directory hash seed: from the UUID.
    var seed: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(&options.uuid, &seed, .{});
    @memcpy(s[0xec..0xfc], &seed);
    s[0xfc] = 1; // half_md4
    std.mem.writeInt(u32, s[0x108..0x10c], @truncate(@as(u64, @bitCast(options.time))), .little);
    std.mem.writeInt(u16, s[0x15c..0x15e], 32, .little);
    std.mem.writeInt(u16, s[0x15e..0x160], 32, .little);
    std.mem.writeInt(u32, s[0x160..0x164], 1, .little); // signed directory hash
    s[0x174] = @intCast(std.math.log2_int_ceil(u64, @max(groups, 2)));

    try p.pieces.append(arena, .{ .block = 0, .len = block_size, .source = .{ .mem = sb } });
    try p.pieces.append(arena, .{ .block = 1, .len = gdt.len, .source = .{ .mem = gdt } });
    for (reserved.items) |r| {
        const backup = try arena.dupe(u8, sb[1024..2048]);
        std.mem.writeInt(u16, backup[0x5a..0x5c], @intCast(r.start / blocks_per_group), .little);
        try p.pieces.append(arena, .{ .block = r.start, .len = backup.len, .source = .{ .mem = backup } });
        try p.pieces.append(arena, .{ .block = r.start + 1, .len = gdt.len, .source = .{ .mem = gdt } });
    }
    try p.pieces.append(arena, .{ .block = block_bitmaps, .len = bitmaps.len, .source = .{ .mem = bitmaps } });
    try p.pieces.append(arena, .{ .block = inode_tables, .len = inode_bytes.len, .source = .{ .mem = inode_bytes } });
    std.mem.sort(Piece, p.pieces.items, {}, struct {
        fn f(_: void, a: Piece, b: Piece) bool {
            return a.block < b.block;
        }
    }.f);

    img.blocks = total;
    img.pieces = p.pieces.items;
    img.used_inodes = used_inodes;
    img.used_blocks = total - free_blocks_total;
    img.files = p.files;
    img.dirs = p.dirs;
    return img;
}

pub const RootOptions = struct {
    /// The filesystem's size (null: what the files need plus `free_bytes`).
    size_bytes: ?u64 = null,
    free_bytes: u64 = 256 << 20,
    /// The disk's chunk size: the size is a multiple of it.
    chunk_size: u32 = 128 << 10,
};

/// `plan` for a root filesystem as `wasm-vm image` makes it (and the page's OCI pull): labelled
/// "root", its times and UUID from the newest file, so the same files give the same image.
pub fn planRoot(gpa: std.mem.Allocator, io: Io, t: *Tree, options: RootOptions) Error!Image {
    const time = newest(t.root);
    var uuid: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&time), &uuid, .{});
    return plan(gpa, io, t, .{
        .blocks = if (options.size_bytes) |s| s >> 12 else null,
        .free_bytes = options.free_bytes,
        .align_blocks = options.chunk_size / block_size,
        .uuid = uuid[0..16].*,
        .label = "root",
        .time = time,
    });
}

/// The newest modification time in the tree.
fn newest(n: *const Node) i64 {
    var t = n.mtime;
    if (n.kind == .dir) for (n.children.items) |e| {
        t = @max(t, newest(e.node));
    };
    return t;
}

fn resetInodes(n: *Node) void {
    n.ino = 0;
    n.links = 0;
    if (n.kind == .dir) for (n.children.items) |e| resetInodes(e.node);
}

/// Numbers the nodes below `dir` depth-first, in name order.
fn number(p: *Planner, dir: *Node, arena: std.mem.Allocator) Error!void {
    for (dir.children.items) |e| {
        const n = e.node;
        if (n.ino != 0) continue; // a hard link, or lost+found
        if (p.inodes.items.len >= std.math.maxInt(u32)) return error.TooManyInodes;
        try p.inodes.append(arena, n);
        n.ino = @intCast(p.inodes.items.len);
        if (n.kind == .dir) try number(p, n, arena);
    }
}

fn countLinks(dir: *Node) void {
    for (dir.children.items) |e| {
        const n = e.node;
        if (n.kind == .dir) {
            n.links = 2;
            dir.links += 1;
            countLinks(n);
        } else {
            n.links += 1;
        }
    }
}

/// The runs of logical blocks of `n` that aren't all zero (one run if there are too many).
fn dataRuns(arena: std.mem.Allocator, io: Io, n: *const Node) Error![]const Run {
    const nblocks = std.math.divCeil(u64, n.size, block_size) catch unreachable;
    if (nblocks == 0) return &.{};
    var runs: std.ArrayList(Run) = .empty;
    var buffer: [16 * block_size]u8 = undefined;
    // (Files of `tree_mod.reader`: read a piece at a time.)
    const file: ?Io.File = switch (n.data) {
        .path, .range => if (tree_mod.reader == null) try tree_mod.openFile(io, source(n)[0]) else null,
        .bytes => null,
    };
    defer if (file) |f| f.close(io);
    var b: u64 = 0;
    while (b < nblocks) {
        const chunk: u64 = @min(nblocks - b, buffer.len / block_size);
        const want: usize = @intCast(@min(chunk * block_size, n.size - b * block_size));
        const dst = buffer[0..want];
        switch (n.data) {
            .bytes => |bytes| @memcpy(dst, bytes[@intCast(b * block_size)..][0..want]),
            .path, .range => {
                const path, const base = source(n);
                const got = if (file) |f| try f.readPositionalAll(io, dst, base + b * block_size) else try tree_mod.readAt(io, path, base + b * block_size, dst);
                @memset(dst[got..], 0);
            },
        }
        for (0..@intCast(chunk)) |k| {
            const blk = dst[k * block_size .. @min((k + 1) * block_size, want)];
            if (std.mem.allEqual(u8, blk, 0)) continue;
            const logical = b + k;
            if (runs.items.len > 0) {
                const last = &runs.items[runs.items.len - 1];
                if (last.start + last.len == logical) {
                    last.len += 1;
                    continue;
                }
            }
            try runs.append(arena, .{ .start = logical, .len = 1 });
        }
        b += chunk;
    }
    // Extent trees here have one level: up to 4 leaves of 340 extents.
    if (runs.items.len > 1000) return arena.dupe(Run, &.{.{ .start = 0, .len = nblocks }});
    return runs.items;
}

fn inodeAt(inode_bytes: []u8, ino: u32) *[inode_size]u8 {
    return inode_bytes[(ino - 1) * inode_size ..][0..inode_size];
}

/// The inode's common fields: type and mode, owner, size, times, links, 512-byte sectors, flags.
fn writeInode(n: *const Node, inode_bytes: []u8, size: u64, sectors: u64, flags: u32) void {
    const b = inodeAt(inode_bytes, n.ino);
    const time: u32 = @intCast(std.math.clamp(n.mtime, 0, std.math.maxInt(u32)));
    std.mem.writeInt(u16, b[0x00..0x02], modeType(n) | (n.mode & 0o7777), .little);
    std.mem.writeInt(u16, b[0x02..0x04], @truncate(n.uid), .little);
    std.mem.writeInt(u32, b[0x04..0x08], @truncate(size), .little);
    std.mem.writeInt(u32, b[0x08..0x0c], time, .little);
    std.mem.writeInt(u32, b[0x0c..0x10], time, .little);
    std.mem.writeInt(u32, b[0x10..0x14], time, .little);
    std.mem.writeInt(u16, b[0x18..0x1a], @truncate(n.gid), .little);
    std.mem.writeInt(u16, b[0x1a..0x1c], if (n.links > 65000) 1 else @intCast(n.links), .little);
    std.mem.writeInt(u32, b[0x1c..0x20], @intCast(sectors), .little);
    std.mem.writeInt(u32, b[0x20..0x24], flags, .little);
    std.mem.writeInt(u32, b[0x6c..0x70], @intCast(size >> 32), .little);
    std.mem.writeInt(u16, b[0x78..0x7a], @intCast(n.uid >> 16), .little);
    std.mem.writeInt(u16, b[0x7a..0x7c], @intCast(n.gid >> 16), .little);
    std.mem.writeInt(u16, b[0x80..0x82], 32, .little); // i_extra_isize
}

/// Logical block `logical` of a node maps to the physical runs `run`, in order.
const Mapped = struct { logical: u64, run: []const Run };

/// Writes an inode whose data the mapped runs hold: extents in the inode, or in leaf blocks
/// (allocated here) below an index in the inode.
fn writeExtentInode(p: *Planner, n: *const Node, inode_bytes: []u8, mapped: []const Mapped, size: u64) Error!void {
    var extents: std.ArrayList([3]u64) = .empty; // logical, start, len
    var data_blocks: u64 = 0;
    for (mapped) |m| {
        var logical = m.logical;
        for (m.run) |r| {
            var start = r.start;
            var left = r.len;
            data_blocks += r.len;
            while (left > 0) {
                const len = @min(left, max_extent_len);
                try extents.append(p.gpa, .{ logical, start, len });
                logical += len;
                start += len;
                left -= len;
            }
        }
    }
    const b = inodeAt(inode_bytes, n.ino);
    const root = b[0x28..][0..60];
    var tree_blocks: u64 = 0;
    if (extents.items.len <= 4) {
        writeExtentHeader(root, extents.items.len, 4, 0);
        for (extents.items, 0..) |e, i| writeExtent(root[12 + 12 * i ..][0..12], e);
    } else {
        const leaves = std.math.divCeil(usize, extents.items.len, extents_per_block) catch unreachable;
        if (leaves > 4) return error.TooLarge;
        writeExtentHeader(root, leaves, 4, 1);
        for (0..leaves) |l| {
            const part = extents.items[l * extents_per_block .. @min((l + 1) * extents_per_block, extents.items.len)];
            const leaf = p.allocContiguous(1);
            const bytes = try p.gpa.alloc(u8, block_size);
            @memset(bytes, 0);
            writeExtentHeader(bytes, part.len, extents_per_block, 0);
            for (part, 0..) |e, i| writeExtent(bytes[12 + 12 * i ..][0..12], e);
            try p.pieces.append(p.gpa, .{ .block = leaf, .len = block_size, .source = .{ .mem = bytes } });
            const idx = root[12 + 12 * l ..][0..12];
            std.mem.writeInt(u32, idx[0..4], @intCast(part[0][0]), .little);
            std.mem.writeInt(u32, idx[4..8], @truncate(leaf), .little);
            std.mem.writeInt(u16, idx[8..10], @intCast(leaf >> 32), .little);
            tree_blocks += 1;
        }
    }
    // writeInode clears nothing in i_block: write the common fields around it.
    var saved: [60]u8 = undefined;
    @memcpy(&saved, root);
    writeInode(n, inode_bytes, size, (data_blocks + tree_blocks) * (block_size / 512), flag_extents);
    @memcpy(b[0x28..][0..60], &saved);
}

fn writeExtentHeader(b: []u8, entries: usize, max: usize, depth: u16) void {
    std.mem.writeInt(u16, b[0..2], 0xf30a, .little);
    std.mem.writeInt(u16, b[2..4], @intCast(entries), .little);
    std.mem.writeInt(u16, b[4..6], @intCast(max), .little);
    std.mem.writeInt(u16, b[6..8], depth, .little);
}

fn writeExtent(b: *[12]u8, e: [3]u64) void {
    std.mem.writeInt(u32, b[0..4], @intCast(e[0]), .little);
    std.mem.writeInt(u16, b[4..6], @intCast(e[2]), .little);
    std.mem.writeInt(u16, b[6..8], @intCast(e[1] >> 32), .little);
    std.mem.writeInt(u32, b[8..12], @truncate(e[1]), .little);
}

/// A directory's blocks: ".", "..", then the entries; each block's last entry fills it.
fn writeDir(n: *const Node, parent: u32, out: []u8) void {
    @memset(out, 0);
    var w: DirWriter = .{ .out = out };
    w.put(n.ino, ".", 2);
    w.put(parent, "..", 2);
    for (n.children.items) |e| w.put(e.node.ino, e.name, fileType(e.node));
    w.close();
    // Blocks past the entries (lost+found's spare room): one empty entry each.
    var blk = std.mem.alignForward(usize, w.at, block_size);
    while (blk < out.len) : (blk += block_size) {
        std.mem.writeInt(u16, out[blk + 4 ..][0..2], block_size, .little);
    }
}

const DirWriter = struct {
    out: []u8,
    at: usize = 0,
    last: ?usize = null,

    fn put(w: *DirWriter, ino: u32, name: []const u8, ftype: u8) void {
        const len: usize = @intCast(entryLen(name.len));
        if (w.at % block_size + len > block_size) {
            w.close();
            w.at = std.mem.alignForward(usize, w.at, block_size);
        }
        const e = w.out[w.at..];
        std.mem.writeInt(u32, e[0..4], ino, .little);
        std.mem.writeInt(u16, e[4..6], @intCast(len), .little);
        e[6] = @intCast(name.len);
        e[7] = ftype;
        @memcpy(e[8..][0..name.len], name);
        w.last = w.at;
        w.at += len;
    }

    /// The block's last entry takes the rest of it.
    fn close(w: *DirWriter) void {
        const l = w.last.?;
        std.mem.writeInt(u16, w.out[l + 4 ..][0..2], @intCast(block_size - l % block_size), .little);
    }
};

fn recordParents(parents: []u32, dir: *const Node) void {
    for (dir.children.items) |e| {
        if (e.node.kind != .dir) continue;
        parents[e.node.ino - 1] = dir.ino;
        recordParents(parents, e.node);
    }
}

fn addPiecesImpl(p: *Planner, runs: []const Run, bytes: []const u8) Error!void {
    var at: usize = 0;
    for (runs) |r| {
        const len: usize = @intCast(r.len * block_size);
        try p.pieces.append(p.gpa, .{ .block = r.start, .len = len, .source = .{ .mem = bytes[at..][0..len] } });
        at += len;
    }
}

/// A minimal ext4 reader for the tests: just what the writer produces.
const TestReader = struct {
    img: *const Image,
    io: Io,
    gpa: std.mem.Allocator,
    ipg: u32,
    gdt: [block_size]u8 = undefined,

    fn init(img: *const Image, gpa: std.mem.Allocator) !TestReader {
        var r: TestReader = .{ .img = img, .io = std.testing.io, .gpa = gpa, .ipg = 0 };
        var sb: [block_size]u8 = undefined;
        try img.render(r.io, 0, &sb);
        const s = sb[1024..];
        try std.testing.expectEqual(0xef53, std.mem.readInt(u16, s[0x38..0x3a], .little));
        try std.testing.expectEqual(img.blocks, std.mem.readInt(u32, s[0x04..0x08], .little));
        r.ipg = std.mem.readInt(u32, s[0x28..0x2c], .little);
        try img.render(r.io, block_size, &r.gdt);
        return r;
    }

    fn block(r: *TestReader, n: u64) ![block_size]u8 {
        var b: [block_size]u8 = undefined;
        try r.img.render(r.io, n * block_size, &b);
        return b;
    }

    fn inode(r: *TestReader, ino: u32) ![inode_size]u8 {
        const g = (ino - 1) / r.ipg;
        const table = std.mem.readInt(u32, r.gdt[g * desc_size + 8 ..][0..4], .little);
        const index = (ino - 1) % r.ipg;
        var b: [inode_size]u8 = undefined;
        try r.img.render(r.io, table * block_size + index * inode_size, &b);
        return b;
    }

    /// The physical block of logical block `l` (0: a hole).
    fn map(r: *TestReader, in: *const [inode_size]u8, l: u64) !u64 {
        var node: []const u8 = in[0x28..][0..60];
        var leaf: [block_size]u8 = undefined;
        while (true) {
            try std.testing.expectEqual(0xf30a, std.mem.readInt(u16, node[0..2], .little));
            const entries = std.mem.readInt(u16, node[2..4], .little);
            const depth = std.mem.readInt(u16, node[6..8], .little);
            if (depth == 0) {
                for (0..entries) |i| {
                    const e = node[12 + 12 * i ..][0..12];
                    const first = std.mem.readInt(u32, e[0..4], .little);
                    const len = std.mem.readInt(u16, e[4..6], .little);
                    const start = @as(u64, std.mem.readInt(u16, e[6..8], .little)) << 32 | std.mem.readInt(u32, e[8..12], .little);
                    if (l >= first and l < first + len) return start + (l - first);
                }
                return 0;
            }
            var child: ?u64 = null;
            for (0..entries) |i| {
                const e = node[12 + 12 * i ..][0..12];
                if (std.mem.readInt(u32, e[0..4], .little) <= l) child = std.mem.readInt(u32, e[4..8], .little);
            }
            leaf = try r.block(child orelse return 0);
            node = &leaf;
        }
    }

    fn contents(r: *TestReader, ino: u32) ![]u8 {
        const in = try r.inode(ino);
        const size = @as(u64, std.mem.readInt(u32, in[0x6c..0x70], .little)) << 32 | std.mem.readInt(u32, in[4..8], .little);
        const out = try r.gpa.alloc(u8, @intCast(size));
        var l: u64 = 0;
        while (l * block_size < size) : (l += 1) {
            const phys = try r.map(&in, l);
            const dst = out[@intCast(l * block_size)..@intCast(@min((l + 1) * block_size, size))];
            if (phys == 0) @memset(dst, 0) else {
                const b = try r.block(phys);
                @memcpy(dst, b[0..dst.len]);
            }
        }
        return out;
    }

    fn lookup(r: *TestReader, path: []const u8) !u32 {
        var ino: u32 = root_ino;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        next: while (it.next()) |name| {
            const dir = try r.contents(ino);
            defer r.gpa.free(dir);
            var at: usize = 0;
            while (at < dir.len) {
                const e = dir[at..];
                const len = std.mem.readInt(u16, e[4..6], .little);
                const child = std.mem.readInt(u32, e[0..4], .little);
                if (child != 0 and std.mem.eql(u8, e[8..][0..e[6]], name)) {
                    ino = child;
                    continue :next;
                }
                try std.testing.expect(len >= 8 and at % block_size + len <= block_size);
                at += len;
            }
            return error.FileNotFound;
        }
        return ino;
    }
};

fn testTree(t: *Tree, big_path: []const u8) !void {
    const arena = t.arena;
    _ = try t.mkdirs("etc");
    const many = try t.mkdirs("usr/bin");
    _ = try t.addFile("etc/hostname", "wasm-vm\n", 0o644);
    const motd = try t.addFile("etc/motd", "hello\n", 0o644);
    motd.uid = 1000;
    motd.gid = 100000;
    try t.put(t.lookup("etc").?, "motd.link", motd);
    // Directories over several blocks.
    for (0..400) |i| {
        const name = try std.fmt.allocPrint(arena, "program-with-a-long-name-{d}", .{i});
        const f = try t.node(.{ .kind = .file, .mode = 0o755, .size = name.len, .data = .{ .bytes = name } });
        try t.put(many, name, f);
    }
    // Fast and slow symlinks.
    try t.put(many, "sh", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = "/bin/busybox" }));
    const long: []u8 = try arena.alloc(u8, 200);
    @memset(long, 'x');
    try t.put(many, "long", try t.node(.{ .kind = .symlink, .mode = 0o777, .target = long }));
    // Devices, a FIFO, setuid.
    const dev = try t.mkdirs("dev");
    try t.put(dev, "console", try t.node(.{ .kind = .char, .mode = 0o600, .major = 5, .minor = 1 }));
    try t.put(dev, "vda", try t.node(.{ .kind = .block, .mode = 0o660, .major = 254, .minor = 300 }));
    try t.put(dev, "fifo", try t.node(.{ .kind = .fifo, .mode = 0o644 }));
    _ = try t.addFile("usr/bin/su", "#!", 0o4755);
    // A file with holes, in memory.
    const holes = try arena.alloc(u8, 10 * block_size + 100);
    @memset(holes, 0);
    holes[0] = 1;
    @memset(holes[5 * block_size ..][0..block_size], 7);
    holes[holes.len - 1] = 9;
    _ = try t.addFile("holes", holes, 0o644);
    // A big host file: many extents (an extent tree), across a backup superblock.
    _ = try t.addFile("big", "", 0o644);
    const big = t.lookup("big").?;
    big.data = .{ .path = big_path };
    big.size = 140 << 20;
}

test "ext4 writer: read back" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/big", .{tmp.sub_path});
    defer gpa.free(big_path);
    {
        const f = try tmp.dir.createFile(io, "big", .{});
        defer f.close(io);
        var b: [block_size]u8 = undefined;
        for (0..600) |i| {
            @memset(&b, @intCast(i % 251 + 1));
            try f.writePositionalAll(io, &b, 2 * i * block_size);
        }
        // Dense from block 1200 to past the first backup superblock (block 32768).
        const dense = try gpa.alloc(u8, (34000 - 1200) * block_size);
        defer gpa.free(dense);
        for (dense, 0..) |*x, i| x.* = @truncate(i / block_size);
        try f.writePositionalAll(io, dense, 1200 * block_size);
        @memset(&b, 0xaa);
        try f.writePositionalAll(io, &b, (140 << 20) - block_size);
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var t = try Tree.init(arena_state.allocator());
    try testTree(&t, big_path);
    var img = try plan(gpa, io, &t, .{ .blocks = 3 * blocks_per_group + 1000, .uuid = @splat(0x42), .label = "root", .time = 1700000000 });
    defer img.deinit();
    try std.testing.expect(img.blocks > 3 * blocks_per_group);

    var r = try TestReader.init(&img, gpa);
    const hostname = try r.contents(try r.lookup("etc/hostname"));
    defer gpa.free(hostname);
    try std.testing.expectEqualStrings("wasm-vm\n", hostname);
    try std.testing.expectEqual(try r.lookup("etc/motd"), try r.lookup("etc/motd.link"));
    const motd = try r.inode(try r.lookup("etc/motd"));
    try std.testing.expectEqual(2, std.mem.readInt(u16, motd[0x1a..0x1c], .little));
    try std.testing.expectEqual(1000, std.mem.readInt(u16, motd[0x02..0x04], .little));
    try std.testing.expectEqual(1, std.mem.readInt(u16, motd[0x7a..0x7c], .little)); // gid >> 16
    const p399 = try r.contents(try r.lookup("usr/bin/program-with-a-long-name-399"));
    defer gpa.free(p399);
    try std.testing.expectEqualStrings("program-with-a-long-name-399", p399);
    const sh = try r.inode(try r.lookup("usr/bin/sh"));
    try std.testing.expectEqualStrings("/bin/busybox", sh[0x28..][0..12]);
    const long = try r.contents(try r.lookup("usr/bin/long"));
    defer gpa.free(long);
    try std.testing.expectEqual(200, long.len);
    const vda = try r.inode(try r.lookup("dev/vda"));
    try std.testing.expectEqual(0o060660, std.mem.readInt(u16, vda[0..2], .little));
    try std.testing.expectEqual((300 & 0xff) | 254 << 8 | (300 & ~@as(u32, 0xff)) << 12, std.mem.readInt(u32, vda[0x2c..0x30], .little));
    const su = try r.inode(try r.lookup("usr/bin/su"));
    try std.testing.expectEqual(0o104755, std.mem.readInt(u16, su[0..2], .little));
    const holes_ino = try r.lookup("holes");
    const holes = try r.contents(holes_ino);
    defer gpa.free(holes);
    try std.testing.expectEqualSlices(u8, t.lookup("holes").?.data.bytes, holes);
    const holes_inode = try r.inode(holes_ino);
    try std.testing.expectEqual(0, try r.map(&holes_inode, 3));
    try std.testing.expectEqual(3 * 8, std.mem.readInt(u32, holes_inode[0x1c..0x20], .little));
    const big = try r.contents(try r.lookup("big"));
    defer gpa.free(big);
    const host_big = try tmp.dir.readFileAlloc(io, "big", gpa, .unlimited);
    defer gpa.free(host_big);
    try std.testing.expect(std.mem.eql(u8, host_big, big));

    // e2fsck agrees, if the host has it.
    const e2fsck = "/usr/sbin/e2fsck";
    Io.Dir.cwd().access(io, e2fsck, .{}) catch return;
    const raw_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/fs.ext4", .{tmp.sub_path});
    defer gpa.free(raw_path);
    {
        const f = try tmp.dir.createFile(io, "fs.ext4", .{});
        defer f.close(io);
        const buffer = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(buffer);
        try writeRaw(&img, io, f, buffer);
    }
    const result = try std.process.run(gpa, io, .{ .argv = &.{ e2fsck, "-fn", raw_path } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("e2fsck:\n{s}{s}\n", .{ result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
}
