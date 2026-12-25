//! Hyper-V's VHDX images ([MS-VHDX]): at fixed places two headers (the one with the higher sequence
//! number counts) and two copies of the region table, which says where the block allocation table and
//! the metadata are. A block (1 to 256 MiB) has a table entry with its state and place; after every
//! 2^23 sectors' blocks the table has one more, for a differencing image's bitmap. Little-endian, and
//! CRC-32C over each structure.
//!
//! What was written last may be in the log only, if the machine that had the image wasn't shut down:
//! such an image is refused (what opens it for writing, Hyper-V or qemu-img check, replays it).

const std = @import("std");
const image = @import("image");
const Tables = image.source.Tables;
const blocks = @import("blocks.zig");
const Report = @import("root.zig").Report;
const crc32c = std.hash.crc.Crc32Iscsi.hash;

pub const file_signature = "vhdxfile";
const header_at = [_]u64{ 64 << 10, 128 << 10 };
const header_size = 4096;
const region_at = [_]u64{ 192 << 10, 256 << 10 };
const region_size = 64 << 10;
/// The most entries the region table and the metadata table may have.
const max_entries = 2047;

/// A GUID as it's stored: its first three parts are little-endian.
fn guid(comptime text: *const [36]u8) [16]u8 {
    var out: [16]u8 = undefined;
    var at: usize = 0;
    var hex: [32]u8 = undefined;
    for (text) |c| if (c != '-') {
        hex[at] = c;
        at += 1;
    };
    _ = std.fmt.hexToBytes(&out, &hex) catch unreachable;
    std.mem.reverse(u8, out[0..4]);
    std.mem.reverse(u8, out[4..6]);
    std.mem.reverse(u8, out[6..8]);
    return out;
}

const region_bat = guid("2dc27766-f623-4200-9d64-115e9bfd4a08");
const region_metadata = guid("8b7ca206-4790-4b9a-b8fe-575f050f886e");
const item_parameters = guid("caa16737-fa36-4d43-b3b6-33f0aa44e76b");
const item_size = guid("2fa54224-cd1b-4876-b211-5dbed83bf4b8");
const item_logical = guid("8141bf1d-a96f-4709-ba47-f233a8faab5f");
const item_physical = guid("cda348c7-445d-4471-9cc9-e9885251c556");
const item_page83 = guid("beca12ab-b2e6-4523-93ef-c309e000c746");
const item_parent = guid("a8d35f2d-b30b-454d-abf7-d3d84834ab0c");

const Region = struct { at: u64, len: u64 };

pub const Vhdx = struct {
    tables: Tables,
    size: u64,
    block_size: u32,
    map: Region,
    /// Blocks per entry for a bitmap in the table.
    ratio: u64,

    pub fn init(tables: Tables, report: *Report) !Vhdx {
        var t = tables;
        errdefer t.deinit();
        const gpa = t.gpa;
        const buffer = try gpa.alloc(u8, region_size);
        defer gpa.free(buffer);

        var newest: ?u64 = null;
        var log = false;
        var version: u16 = 0;
        for (header_at) |at| {
            const h = buffer[0..header_size];
            t.source.read(at, h) catch |err| if (err == error.Corrupt) continue else return err;
            if (!sealed(h, "head")) continue;
            const sequence = std.mem.readInt(u64, h[8..16], .little);
            if (newest) |n| if (sequence <= n) continue;
            newest = sequence;
            log = !std.mem.allEqual(u8, h[48..64], 0);
            version = std.mem.readInt(u16, h[66..68], .little);
        }
        if (newest == null) return report.fail("is a damaged VHDX image: neither of its headers is whole", .{});
        if (version != 1) return report.fail("is a VHDX image of version {d}, and this page reads 1", .{version});
        if (log) return report.fail("is a VHDX image that wasn't closed: the last writes are in its log. Start and shut down its machine in Hyper-V, or run \"qemu-img check -r all\" on it", .{});

        for (region_at) |at| {
            t.source.read(at, buffer) catch |err| if (err == error.Corrupt) continue else return err;
            if (sealed(buffer, "regi")) break;
        } else return report.fail("is a damaged VHDX image: neither copy of its region table is whole", .{});
        var bat: ?Region = null;
        var metadata: ?Region = null;
        const count = std.mem.readInt(u32, buffer[8..12], .little);
        if (count > max_entries) return error.Corrupt;
        for (0..count) |k| {
            const e = buffer[16 + 32 * k ..][0..32];
            const region: Region = .{ .at = std.mem.readInt(u64, e[16..24], .little), .len = std.mem.readInt(u32, e[24..28], .little) };
            if (region.at > t.source.size or region.len > t.source.size - region.at) return error.Corrupt;
            if (std.mem.eql(u8, e[0..16], &region_bat)) {
                bat = region;
            } else if (std.mem.eql(u8, e[0..16], &region_metadata)) {
                metadata = region;
            } else if (std.mem.readInt(u32, e[28..32], .little) & 1 != 0) {
                return report.fail("is a VHDX image with a part this page doesn't know", .{});
            }
        }
        const map = bat orelse return error.Corrupt;
        const meta = metadata orelse return error.Corrupt;

        if (meta.len < region_size) return error.Corrupt;
        try t.source.read(meta.at, buffer);
        if (!std.mem.eql(u8, buffer[0..8], "metadata")) return error.Corrupt;
        const items = std.mem.readInt(u16, buffer[10..12], .little);
        if (items > max_entries) return error.Corrupt;
        var block_size: u32 = 0;
        var size: ?u64 = null;
        var sector: u32 = 0;
        for (0..items) |k| {
            const e = buffer[32 + 32 * k ..][0..32];
            const id = e[0..16];
            const at = std.mem.readInt(u32, e[16..20], .little);
            const len = std.mem.readInt(u32, e[20..24], .little);
            if (len > meta.len or at > meta.len - len) return error.Corrupt;
            const need: u32 = if (std.mem.eql(u8, id, &item_parameters) or std.mem.eql(u8, id, &item_size)) 8 else if (std.mem.eql(u8, id, &item_logical)) 4 else 0;
            if (len < need) return error.Corrupt;
            if (std.mem.eql(u8, id, &item_parameters)) {
                block_size = try t.int(u32, meta.at + at, .little);
                if (try t.int(u32, meta.at + at + 4, .little) & 2 != 0) {
                    return report.fail("is a differencing VHDX image (a checkpoint's): its other part is in another image. Merge it into that one first", .{});
                }
            } else if (std.mem.eql(u8, id, &item_size)) {
                size = try t.int(u64, meta.at + at, .little);
            } else if (std.mem.eql(u8, id, &item_logical)) {
                sector = try t.int(u32, meta.at + at, .little);
            } else if (!std.mem.eql(u8, id, &item_physical) and !std.mem.eql(u8, id, &item_page83) and !std.mem.eql(u8, id, &item_parent) and
                std.mem.readInt(u32, e[24..28], .little) & 4 != 0)
            {
                return report.fail("is a VHDX image with metadata this page doesn't know", .{});
            }
        }
        if (sector != 512) return report.fail("is a disk with sectors of {d} bytes, and this machine's disks have 512", .{sector});
        if (block_size < 1 << 20 or block_size > 256 << 20 or !std.math.isPowerOfTwo(block_size)) return error.Corrupt;
        const v: Vhdx = .{ .tables = t, .size = size orelse return error.Corrupt, .block_size = block_size, .map = map, .ratio = (@as(u64, sector) << 23) / block_size };
        // (The format's most: 64 TiB.)
        if (v.size > 64 << 40) return error.Corrupt;
        if (v.size > 0 and (v.entry((v.size - 1) / block_size) + 1) * 8 > map.len) return error.Corrupt;
        return v;
    }

    pub fn deinit(v: *Vhdx) void {
        v.tables.deinit();
    }

    /// The table entry of block `index`.
    fn entry(v: *const Vhdx, index: u64) u64 {
        return index + index / v.ratio;
    }

    pub fn place(v: *Vhdx, index: u64) !blocks.Place {
        const e = try v.tables.int(u64, v.map.at + 8 * v.entry(index), .little);
        return switch (e & 7) {
            // Not present, undefined, zeros, unmapped.
            0...3 => .zero,
            6 => .{ .at = e >> 20 << 20 },
            // 7: partly in the parent, and there is none.
            else => error.Corrupt,
        };
    }

    pub fn read(v: *Vhdx, offset: u64, out: []u8) !bool {
        return blocks.read(v, v.tables.source, v.block_size, offset, out);
    }

    /// Makes the checksums of `bytes` right again (the tests change images).
    pub fn seal(bytes: []u8) void {
        for (header_at) |at| if (bytes.len >= at + header_size) sealOne(bytes[@intCast(at)..][0..header_size]);
        for (region_at) |at| if (bytes.len >= at + region_size) sealOne(bytes[@intCast(at)..][0..region_size]);
    }

    fn sealOne(bytes: []u8) void {
        @memset(bytes[4..8], 0);
        std.mem.writeInt(u32, bytes[4..8], crc32c(bytes), .little);
    }
};

/// Whether `bytes` have the signature and their checksum (which this sets to zero in them).
fn sealed(bytes: []u8, signature: *const [4]u8) bool {
    if (!std.mem.eql(u8, bytes[0..4], signature)) return false;
    const want = std.mem.readInt(u32, bytes[4..8], .little);
    @memset(bytes[4..8], 0);
    return crc32c(bytes) == want;
}
