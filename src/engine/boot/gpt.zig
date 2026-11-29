//! GUID partition tables (UEFI 2.10, 5.3): the header at LBA 1 (or its backup at the last LBA)
//! and its partition entries. 512-byte sectors only (virtio-blk's). The CRCs aren't checked: a
//! damaged table shows as nonsense entries, which the filesystem probes then don't recognize.

const std = @import("std");
const disk = @import("disk.zig");
const Disk = disk.Disk;
const Partition = disk.Partition;
const Error = disk.Error;

const signature = "EFI PART";
/// Entries read at most.
pub const max_entries = 256;

/// The partitions in the GPT, in entry order, or null if the disk has no GPT.
pub fn read(gpa: std.mem.Allocator, d: *Disk) Error!?[]Partition {
    const sector = disk.sector_size;
    var h: [sector]u8 = undefined;
    try d.read(sector, &h);
    if (!std.mem.eql(u8, h[0..8], signature)) {
        // The backup header, at the last LBA.
        if (d.size < 2 * sector) return null;
        try d.read(d.size / sector * sector - sector, &h);
        if (!std.mem.eql(u8, h[0..8], signature)) return null;
    }
    const entries_lba = std.mem.readInt(u64, h[72..80], .little);
    const count = @min(std.mem.readInt(u32, h[80..84], .little), max_entries);
    const entry_size = std.mem.readInt(u32, h[84..88], .little);
    if (entry_size < 128 or entry_size % 8 != 0 or entry_size > 4096) return error.Corrupt;
    const table = try gpa.alloc(u8, count * entry_size);
    if (entries_lba > d.size / sector) return error.Corrupt;
    try d.read(entries_lba * sector, table);
    var parts: std.ArrayList(Partition) = .empty;
    for (0..count) |i| {
        const e = table[i * entry_size ..][0..128];
        if (std.mem.allEqual(u8, e[0..16], 0)) continue;
        const first = std.mem.readInt(u64, e[32..40], .little);
        const last = std.mem.readInt(u64, e[40..48], .little);
        if (last < first or last >= d.size / sector) continue;
        try parts.append(gpa, .{
            .number = @intCast(i + 1),
            .start = first * sector,
            .size = (last - first + 1) * sector,
            .type_guid = e[0..16].*,
            .guid = e[16..32].*,
        });
    }
    return parts.items;
}

/// Builds a GPT for the tests: a protective MBR, the header at LBA 1 and the entries at LBA 2
/// (4 sectors of 128-byte entries), for partitions given as (first LBA, last LBA, entry index).
pub fn testTable(bytes: []u8, parts: []const struct { u64, u64, u32 }) void {
    const sector = disk.sector_size;
    @memset(bytes[0 .. 6 * sector], 0);
    bytes[446 + 4] = 0xee;
    std.mem.writeInt(u32, bytes[446 + 8 ..][0..4], 1, .little);
    std.mem.writeInt(u32, bytes[446 + 12 ..][0..4], @intCast(@min(bytes.len / sector - 1, 0xffff_ffff)), .little);
    bytes[510] = 0x55;
    bytes[511] = 0xaa;
    const h = bytes[sector..][0..sector];
    @memcpy(h[0..8], signature);
    std.mem.writeInt(u64, h[72..80], 2, .little);
    std.mem.writeInt(u32, h[80..84], 16, .little);
    std.mem.writeInt(u32, h[84..88], 128, .little);
    for (parts) |p| {
        const e = bytes[2 * sector + 128 * @as(usize, p[2]) ..][0..128];
        // A Linux filesystem partition (0fc63daf-8483-4772-8e79-3d69d8477de4).
        e[0..16].* = .{ 0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4 };
        @memset(e[16..32], @intCast(p[2] + 1));
        std.mem.writeInt(u64, e[32..40], p[0], .little);
        std.mem.writeInt(u64, e[40..48], p[1], .little);
    }
}

test read {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try arena.alloc(u8, 1 << 20);
    @memset(bytes, 0);
    // Entries 1 and 15, as on Debian's cloud images, and one past the disk's end.
    testTable(bytes, &.{ .{ 1024, 2047, 0 }, .{ 34, 1023, 14 }, .{ 2000, 4000, 3 } });
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    const parts = (try read(arena, &d)).?;
    try std.testing.expectEqual(2, parts.len);
    try std.testing.expectEqual(1, parts[0].number);
    try std.testing.expectEqual(1024 * 512, parts[0].start);
    try std.testing.expectEqual(1024 * 512, parts[0].size);
    try std.testing.expectEqual(15, parts[1].number);
    try std.testing.expectEqual(34 * 512, parts[1].start);
    try std.testing.expectEqual(15, parts[1].guid[0]);

    // Only the backup header (at the last LBA) left.
    @memcpy(bytes[bytes.len - 512 ..], bytes[512..1024]);
    @memset(bytes[512..1024], 0);
    try std.testing.expectEqual(2, (try read(arena, &d)).?.len);

    // No GPT.
    @memset(bytes, 0);
    try std.testing.expectEqual(null, try read(arena, &d));
}
