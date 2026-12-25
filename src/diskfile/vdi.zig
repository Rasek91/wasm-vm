//! VirtualBox's VDI images (version 1.1; include/VBox/vd-*, VDICore.h): a header, a table with each
//! block's number in the file, and the blocks (1 MiB each, as VirtualBox makes them). Little-endian. The
//! types "dynamic" and "fixed"; a fixed one is a dynamic one whose blocks are all there.

const std = @import("std");
const image = @import("image");
const Tables = image.source.Tables;
const blocks = @import("blocks.zig");
const Report = @import("root.zig").Report;

pub const signature = 0xbeda107f;
pub const signature_at = 64;

const free = 0xffff_ffff;
const discarded = 0xffff_fffe;

pub const Vdi = struct {
    tables: Tables,
    size: u64,
    block_size: u32,
    map_at: u64,
    data_at: u64,

    pub fn init(tables: Tables, report: *Report) !Vdi {
        var t = tables;
        errdefer t.deinit();
        const version = try t.int(u32, 68, .little);
        if (version != 0x0001_0001) return report.fail("is a VDI image of version {d}.{d}, and this page reads 1.1", .{ version >> 16, version & 0xffff });
        switch (try t.int(u32, 76, .little)) {
            1, 2 => {},
            3, 4 => return report.fail("is a differencing VDI image (a snapshot's or a linked clone's): its other part is in another image. \"VBoxManage clonemedium\" makes one image of them", .{}),
            else => |x| return report.fail("is a VDI image of an unknown type ({d})", .{x}),
        }
        // (Images from before the first 1.1 have a shorter header, without these.)
        if (try t.int(u32, 72, .little) < 384) return error.Corrupt;
        const map_at = try t.int(u32, 340, .little);
        const data_at = try t.int(u32, 344, .little);
        const sector = try t.int(u32, 360, .little);
        const size = try t.int(u64, 368, .little);
        const block_size = try t.int(u32, 376, .little);
        const extra = try t.int(u32, 380, .little);
        const count = try t.int(u32, 384, .little);
        if (sector != 512) return report.fail("is a disk with sectors of {d} bytes, and this machine's disks have 512", .{sector});
        if (block_size < 4096 or block_size > 256 << 20 or !std.math.isPowerOfTwo(block_size)) return error.Corrupt;
        // Bytes before each block's data: no known image has any.
        if (extra != 0) return report.fail("is a VDI image with extra data in its blocks, which this page doesn't know", .{});
        if (size > @as(u64, count) * block_size) return error.Corrupt;
        return .{ .tables = t, .map_at = map_at, .data_at = data_at, .size = size, .block_size = block_size };
    }

    pub fn deinit(v: *Vdi) void {
        v.tables.deinit();
    }

    pub fn place(v: *Vdi, index: u64) !blocks.Place {
        return switch (try v.tables.int(u32, v.map_at + 4 * index, .little)) {
            free, discarded => .zero,
            else => |n| .{ .at = v.data_at + @as(u64, n) * v.block_size },
        };
    }

    pub fn read(v: *Vdi, offset: u64, out: []u8) !bool {
        return blocks.read(v, v.tables.source, v.block_size, offset, out);
    }
};
