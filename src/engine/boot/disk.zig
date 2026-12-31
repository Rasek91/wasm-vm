//! What the direct loader's readers (GPT, MBR, LVM, ext4, FAT, btrfs, XFS) read from: a disk whose
//! contents live with the host (web/disk.js), in chunks that arrive over the network.
//!
//! A read either finds all its bytes there or not. Metadata reads (`read`) need them now: a miss
//! fails with `error.Missing`, and the host fetches the missing chunks and runs the loader again
//! from the start (it is deterministic, so it gets further every time). File data reads
//! (`readData`) don't stop on a miss: they note it and go on, so that a whole kernel's missing
//! chunks are asked for in one round; the load then fails with `error.Missing` at its end.

const std = @import("std");

pub const sector_size = 512;

pub const Error = error{
    /// Some chunks aren't here yet; the host is fetching them.
    Missing,
    /// A read past the end of the disk or partition, or a structure that points outside it.
    OutOfRange,
    OutOfMemory,
    /// A filesystem structure is malformed.
    Corrupt,
};

/// A disk of `size` bytes.
pub const Disk = struct {
    ctx: *anyopaque,
    size: u64,
    /// Copies `len` bytes at `offset` to `dst` and returns true if they are all here; else
    /// returns false and the host fetches what is missing. A null `dst` only checks (and asks
    /// for what is missing).
    readFn: *const fn (ctx: *anyopaque, offset: u64, len: u64, dst: ?[*]u8) bool,
    /// Its letter in the guest: 'a' is /dev/vda.
    letter: u8 = 'a',
    /// A data read missed.
    missed: bool = false,

    pub fn read(d: *Disk, offset: u64, dst: []u8) Error!void {
        if (offset > d.size or d.size - offset < dst.len) return error.OutOfRange;
        if (!d.readFn(d.ctx, offset, dst.len, dst.ptr)) return error.Missing;
    }

    pub fn readData(d: *Disk, offset: u64, dst: []u8) Error!void {
        if (offset > d.size or d.size - offset < dst.len) return error.OutOfRange;
        if (!d.readFn(d.ctx, offset, dst.len, dst.ptr)) d.missed = true;
    }

    /// Asks for the bytes without copying them anywhere.
    pub fn prefetch(d: *Disk, offset: u64, len: u64) void {
        if (offset > d.size or d.size - offset < len) return;
        if (!d.readFn(d.ctx, offset, len, null)) d.missed = true;
    }
};

/// A piece of a part that isn't in one piece on its disk: `size` bytes from offset `at` in the
/// part are at `start` on the disk.
pub const Run = struct { at: u64, start: u64, size: u64 };

/// A part of a disk (a partition, the whole disk, or a logical volume): what a filesystem reader
/// reads.
pub const Part = struct {
    disk: *Disk,
    start: u64,
    size: u64,
    /// A logical volume's pieces, in order and without gaps from 0 to `size` (boot/lvm.zig);
    /// `start` doesn't count then. Empty: the part is in one piece.
    runs: []const Run = &.{},

    pub fn whole(d: *Disk) Part {
        return .{ .disk = d, .start = 0, .size = d.size };
    }

    fn check(p: Part, offset: u64, len: u64) Error!void {
        if (offset > p.size or p.size - offset < len) return error.OutOfRange;
    }

    /// Where `offset` (below `size`) is on the disk, and how many bytes are in one piece there.
    fn piece(p: Part, offset: u64) struct { u64, u64 } {
        if (p.runs.len == 0) return .{ p.start + offset, p.size - offset };
        var lo: usize = 0;
        var hi = p.runs.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (p.runs[mid].at <= offset) lo = mid else hi = mid;
        }
        const r = p.runs[lo];
        return .{ r.start + (offset - r.at), r.size - (offset - r.at) };
    }

    pub fn read(p: Part, offset: u64, dst: []u8) Error!void {
        try p.check(offset, dst.len);
        var done: usize = 0;
        while (done < dst.len) {
            const at, const left = p.piece(offset + done);
            const n: usize = @intCast(@min(left, dst.len - done));
            try p.disk.read(at, dst[done..][0..n]);
            done += n;
        }
    }

    /// File data (see `Disk.readData`); a null `dst` prefetches `len` bytes.
    pub fn readData(p: Part, offset: u64, dst: ?[]u8, len: u64) Error!void {
        try p.check(offset, len);
        var done: u64 = 0;
        while (done < len) {
            const at, const left = p.piece(offset + done);
            const n = @min(left, len - done);
            if (dst) |d| try p.disk.readData(at, d[@intCast(done)..][0..@intCast(n)]) else p.disk.prefetch(at, n);
            done += n;
        }
    }
};

test "a part in several pieces" {
    var bytes: [100]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    const slice: []const u8 = &bytes;
    var d = memory(&slice);
    const p: Part = .{ .disk = &d, .start = 0, .size = 30, .runs = &.{ .{ .at = 0, .start = 50, .size = 10 }, .{ .at = 10, .start = 20, .size = 5 }, .{ .at = 15, .start = 80, .size = 15 } } };
    var out: [30]u8 = undefined;
    const want = bytes[50..60].* ++ bytes[20..25].* ++ bytes[80..95].*;
    for (0..30) |from| for (from..31) |to| {
        try p.read(from, out[from..to]);
        try std.testing.expectEqualSlices(u8, want[from..to], out[from..to]);
        @memset(&out, 0);
        try p.readData(from, out[from..to], to - from);
        try std.testing.expectEqualSlices(u8, want[from..to], out[from..to]);
    };
    try std.testing.expectError(error.OutOfRange, p.read(25, out[0..6]));
}

/// A disk over bytes in memory, all of them there (tests).
pub fn memory(bytes: *const []const u8) Disk {
    return .{ .ctx = @ptrCast(@constCast(bytes)), .size = bytes.len, .readFn = struct {
        fn f(ctx: *anyopaque, offset: u64, len: u64, dst: ?[*]u8) bool {
            const b: *const []const u8 = @ptrCast(@alignCast(ctx));
            if (dst) |d| @memcpy(d[0..@intCast(len)], b.*[@intCast(offset)..][0..@intCast(len)]);
            return true;
        }
    }.f };
}

/// Runs `f(disk, args...)` against `bytes` the way the page does: every chunk starts missing,
/// and after each `error.Missing` the chunks the attempt asked for arrive and it starts over.
/// Returns the result and the number of rounds.
pub fn withFetches(gpa: std.mem.Allocator, bytes: []const u8, chunk_size: u64, comptime f: anytype, args: anytype) !struct { @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload, u32 } {
    const n: usize = @intCast((bytes.len + chunk_size - 1) / chunk_size);
    const present = try gpa.alloc(bool, n);
    defer gpa.free(present);
    @memset(present, false);
    const State = struct {
        bytes: []const u8,
        chunk_size: u64,
        present: []bool,
        wanted: []bool,

        fn readFn(ctx: *anyopaque, offset: u64, len: u64, dst: ?[*]u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (len == 0) return true;
            var all = true;
            var i = offset / s.chunk_size;
            while (i <= (offset + len - 1) / s.chunk_size) : (i += 1) {
                if (!s.present[@intCast(i)]) {
                    all = false;
                    s.wanted[@intCast(i)] = true;
                }
            }
            if (!all) return false;
            if (dst) |d| @memcpy(d[0..@intCast(len)], s.bytes[@intCast(offset)..][0..@intCast(len)]);
            return true;
        }
    };
    const wanted = try gpa.alloc(bool, n);
    defer gpa.free(wanted);
    @memset(wanted, false);
    var state: State = .{ .bytes = bytes, .chunk_size = chunk_size, .present = present, .wanted = wanted };
    var rounds: u32 = 0;
    while (true) : (rounds += 1) {
        var d: Disk = .{ .ctx = &state, .size = bytes.len, .readFn = State.readFn };
        if (@call(.auto, f, .{&d} ++ args)) |result| {
            if (!d.missed) return .{ result, rounds };
        } else |err| if (err != error.Missing) return err;
        var any = false;
        for (wanted, present) |*w, *p| {
            if (w.*) {
                p.* = true;
                any = true;
            }
            w.* = false;
        }
        if (!any) return error.TestUnexpectedResult; // missed without asking for anything
    }
}

test withFetches {
    const gpa = std.testing.allocator;
    var bytes: [4096]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    const f = struct {
        // Two dependent metadata reads, then data.
        fn f(d: *Disk, out: []u8) Error!u8 {
            var b: [1]u8 = undefined;
            try d.read(10, &b);
            try d.read(@as(u64, b[0]) * 16, &b);
            try d.readData(3000, out);
            return b[0];
        }
    }.f;
    var out: [100]u8 = undefined;
    const result, const rounds = try withFetches(gpa, &bytes, 512, f, .{@as([]u8, &out)});
    try std.testing.expectEqual(160 % 256, result);
    // Chunk 0 (both metadata reads), then chunk 5 (the data).
    try std.testing.expectEqual(2, rounds);
    try std.testing.expectEqualSlices(u8, bytes[3000..3100], &out);
}

/// A partition (GPT or MBR), in bytes.
pub const Partition = struct {
    /// GPT: the entry's index + 1; MBR: 1 to 4 for primary partitions, 5 on for logical ones.
    number: u32,
    start: u64,
    size: u64,
    /// GPT: the type GUID and the partition's own GUID (as stored: mixed-endian).
    type_guid: [16]u8 = @splat(0),
    guid: [16]u8 = @splat(0),
    /// MBR: the partition type.
    mbr_type: u8 = 0,

    /// Whether a GPT partition has this type.
    pub fn isType(p: Partition, guid: *const [36]u8) bool {
        var text: [36]u8 = undefined;
        return std.mem.eql(u8, formatGuid(p.type_guid, &text), guid);
    }

    pub fn part(p: Partition, d: *Disk) Part {
        return .{ .disk = d, .start = p.start, .size = p.size };
    }
};

/// A GUID as stored (the first three fields little-endian) in its usual text form.
pub fn formatGuid(g: [16]u8, out: *[36]u8) []const u8 {
    const order = [16]u8{ 3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15 };
    var at: usize = 0;
    for (order, 0..) |i, k| {
        if (k == 4 or k == 6 or k == 8 or k == 10) {
            out[at] = '-';
            at += 1;
        }
        _ = std.fmt.bufPrint(out[at..][0..2], "{x:0>2}", .{g[i]}) catch unreachable;
        at += 2;
    }
    return out;
}

test formatGuid {
    // The EFI system partition's type.
    const esp = [16]u8{ 0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b };
    var buf: [36]u8 = undefined;
    try std.testing.expectEqualStrings("c12a7328-f81f-11d2-ba4b-00a0c93ec93b", formatGuid(esp, &buf));
}
