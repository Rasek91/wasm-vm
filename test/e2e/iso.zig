//! Writes an ISO 9660 image for the e2e test: level 1 names (the guest's isofs shows them in lower
//! case, without the version), no extensions. The path table has the root directory only: neither the
//! guest nor the direct loader reads it.
const std = @import("std");

pub const File = struct {
    /// As on the disc: "NAME.EXT;1", in upper case, after its directories ("DIR/NAME.EXT;1"). The files
    /// are sorted by it.
    name: []const u8,
    data: []const u8,
};

const block = 2048;
const first_block = 16; // of the volume descriptors
const path_l = first_block + 2;
const path_m = path_l + 1;
const root = path_m + 1;

/// The image, which ends with the last file's data, padded to a block.
pub fn build(arena: std.mem.Allocator, files: []const File) ![]u8 {
    // Each directory has one block; its entries are in the files' order.
    var dirs: std.array_hash_map.String(void) = .empty;
    try dirs.put(arena, "", {});
    for (files) |f| {
        for (f.name, 0..) |c, end| if (c == '/') try dirs.put(arena, f.name[0..end], {});
    }
    var blocks: u32 = root + @as(u32, @intCast(dirs.count()));
    const first_data = blocks;
    for (files) |f| blocks += @intCast(try std.math.divCeil(usize, f.data.len, block));
    const out = try arena.alloc(u8, blocks * block);
    @memset(out, 0);

    const pvd = out[first_block * block ..][0..block];
    pvd[0..8].* = "\x01CD001\x01\x00".*;
    @memset(pvd[8..72], ' ');
    pvd[40..51].* = "WASM_VM_E2E".*;
    both(u32, pvd[80..88], blocks);
    both(u16, pvd[120..124], 1); // the volumes in the set, this one's number
    both(u16, pvd[124..128], 1);
    both(u16, pvd[128..132], block);
    both(u32, pvd[132..140], 10); // the path table's size
    std.mem.writeInt(u32, pvd[140..144], path_l, .little);
    std.mem.writeInt(u32, pvd[148..152], path_m, .big);
    _ = record(pvd[156..190], "\x00", root, block, true);
    @memset(pvd[190..813], ' ');
    for (0..4) |k| @memset(pvd[813 + 17 * k ..][0..16], '0'); // no dates
    pvd[881] = 1;
    out[(first_block + 1) * block ..][0..7].* = "\xffCD001\x01".*;

    // The path tables: the root only.
    out[path_l * block ..][0..10].* = .{ 1, 0, root, 0, 0, 0, 1, 0, 0, 0 };
    out[path_m * block ..][0..10].* = .{ 1, 0, 0, 0, 0, root, 0, 1, 0, 0 };

    const at = try arena.alloc(usize, dirs.count()); // where each directory ends so far
    for (dirs.keys(), at, 0..) |path, *end, k| {
        const own = blockOf(dirs, path);
        const dir = out[own * block ..][0..block];
        end.* = record(dir, "\x00", own, block, true);
        end.* += record(dir[end.*..], "\x01", blockOf(dirs, parentOf(path)), block, true);
        if (k == 0) continue;
        const parent = dirs.getIndex(parentOf(path)).?;
        at[parent] += record(out[(root + parent) * block ..][at[parent]..block], std.fs.path.basenamePosix(path), own, block, true);
    }
    var data: u32 = first_data;
    for (files) |f| {
        const parent = dirs.getIndex(parentOf(f.name)).?;
        at[parent] += record(out[(root + parent) * block ..][at[parent]..block], std.fs.path.basenamePosix(f.name), data, @intCast(f.data.len), false);
        @memcpy(out[data * block ..][0..f.data.len], f.data);
        data += @intCast(try std.math.divCeil(usize, f.data.len, block));
    }
    return out;
}

fn parentOf(path: []const u8) []const u8 {
    return std.fs.path.dirnamePosix(path) orelse "";
}

fn blockOf(dirs: std.array_hash_map.String(void), path: []const u8) u32 {
    return root + @as(u32, @intCast(dirs.getIndex(path).?));
}

/// A number in both byte orders, as most are on a disc.
fn both(comptime T: type, to: *[2 * @sizeOf(T)]u8, n: T) void {
    std.mem.writeInt(T, to[0..@sizeOf(T)], n, .little);
    std.mem.writeInt(T, to[@sizeOf(T)..], n, .big);
}

/// A directory record; returns its length.
fn record(to: []u8, name: []const u8, extent: u32, size: u32, directory: bool) usize {
    const len = std.mem.alignForward(usize, 33 + name.len, 2);
    to[0] = @intCast(len);
    both(u32, to[2..10], extent);
    both(u32, to[10..18], size);
    to[18..25].* = .{ 125, 1, 1, 0, 0, 0, 0 }; // 2025-01-01
    to[25] = if (directory) 2 else 0;
    both(u16, to[28..32], 1);
    to[32] = @intCast(name.len);
    @memcpy(to[33..][0..name.len], name);
    return len;
}
