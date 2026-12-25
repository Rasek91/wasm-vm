//! VHD images ("Virtual Hard Disk Image Format Specification", Microsoft 2006; .vhd, .vpc): a footer of
//! 512 bytes at the file's end. A fixed one is the raw disk before it. A dynamic one has a copy of
//! the footer at its start, a header, a table with each block's sector, and the blocks (2 MiB), each
//! after a bitmap of its sectors that were written (the others are zeros in the file, too).
//! Big-endian.

const std = @import("std");
const image = @import("image");
const Tables = image.source.Tables;
const blocks = @import("blocks.zig");
const Report = @import("root.zig").Report;

pub const cookie = "conectix";
pub const footer_size = 512;
const header_cookie = "cxsparse";
const unused = 0xffff_ffff;

/// The ones' complement of the sum of `bytes`, but for the four at `at` where it is kept.
fn checksum(bytes: []const u8, at: usize) u32 {
    var sum: u32 = 0;
    for (bytes, 0..) |b, i| {
        if (i < at or i >= at + 4) sum +%= b;
    }
    return ~sum;
}

pub const Vhd = struct {
    tables: Tables,
    size: u64,
    fixed: bool,
    map_at: u64 = 0,
    block_size: u32 = 0,
    /// A block's bitmap, whole sectors.
    bitmap_size: u32 = 0,

    pub fn init(tables: Tables, report: *Report) !Vhd {
        var t = tables;
        errdefer t.deinit();
        const file_size = t.source.size;
        if (file_size < footer_size) return error.Corrupt;
        // The footer, or if it's damaged its copy.
        var footer: [footer_size]u8 = undefined;
        for ([_]u64{ file_size - footer_size, 0 }) |at| {
            try t.source.read(at, &footer);
            if (std.mem.eql(u8, footer[0..8], cookie) and checksum(&footer, 64) == std.mem.readInt(u32, footer[64..68], .big)) break;
        } else return report.fail("is a damaged VHD image: its footer's checksum is wrong", .{});
        const size = std.mem.readInt(u64, footer[48..56], .big);
        switch (std.mem.readInt(u32, footer[60..64], .big)) {
            2 => {
                if (size > file_size - footer_size) return report.fail("is cut off: it's a VHD image of a disk of {d} bytes, and has {d}", .{ size, file_size - footer_size });
                return .{ .tables = t, .size = size, .fixed = true };
            },
            3 => {},
            4 => return report.fail("is a differencing VHD image (a snapshot's): its other part is in another image. Merge it into that one first", .{}),
            else => |x| return report.fail("is a VHD image of an unknown type ({d})", .{x}),
        }
        const header_at = std.mem.readInt(u64, footer[16..24], .big);
        var header: [1024]u8 = undefined;
        try t.source.read(header_at, &header);
        if (!std.mem.eql(u8, header[0..8], header_cookie) or checksum(&header, 36) != std.mem.readInt(u32, header[36..40], .big)) return error.Corrupt;
        const block_size = std.mem.readInt(u32, header[32..36], .big);
        if (block_size < 4096 or block_size > 256 << 20 or !std.math.isPowerOfTwo(block_size)) return error.Corrupt;
        const count = std.mem.readInt(u32, header[28..32], .big);
        if (size > @as(u64, count) * block_size) return error.Corrupt;
        const map_at = std.mem.readInt(u64, header[16..24], .big);
        if (map_at > file_size) return error.Corrupt;
        return .{ .tables = t, .size = size, .fixed = false, .map_at = map_at, .block_size = block_size, .bitmap_size = std.mem.alignForward(u32, block_size / 512 / 8, 512) };
    }

    pub fn deinit(v: *Vhd) void {
        v.tables.deinit();
    }

    pub fn place(v: *Vhd, index: u64) !blocks.Place {
        if (v.fixed) return .{ .at = 0 };
        return switch (try v.tables.int(u32, v.map_at + 4 * index, .big)) {
            unused => .zero,
            else => |sector| .{ .at = @as(u64, sector) * 512 + v.bitmap_size },
        };
    }

    pub fn read(v: *Vhd, offset: u64, out: []u8) !bool {
        // (A fixed one is one block.)
        return blocks.read(v, v.tables.source, if (v.fixed) std.math.maxInt(u64) else v.block_size, offset, out);
    }

    /// Makes the checksums of `bytes` right again, where there are any (the tests change images).
    pub fn seal(bytes: []u8) void {
        if (bytes.len < 2048) return;
        for ([_]usize{ 0, bytes.len - footer_size }) |at| {
            const footer = bytes[at..][0..footer_size];
            if (std.mem.eql(u8, footer[0..8], cookie)) std.mem.writeInt(u32, footer[64..68], checksum(footer, 64), .big);
        }
        const header = bytes[512..][0..1024];
        if (std.mem.eql(u8, header[0..8], header_cookie)) std.mem.writeInt(u32, header[36..40], checksum(header, 36), .big);
    }
};
