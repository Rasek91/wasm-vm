//! MBR partition tables: the four primary entries of sector 0, and the logical partitions in an
//! extended partition's chain of EBRs (numbered from 5, as Linux does). A protective MBR (type
//! 0xee) means a GPT. A sector 0 that only looks like an MBR (a FAT boot sector: the whole disk
//! is a filesystem) is told apart by entries that make no sense.

const std = @import("std");
const disk = @import("disk.zig");
const Disk = disk.Disk;
const Partition = disk.Partition;
const Error = disk.Error;

pub const protective = 0xee;
/// Logical partitions read at most.
const max_logical = 64;

fn isExtended(t: u8) bool {
    return t == 0x05 or t == 0x0f or t == 0x85;
}

const Entry = struct { status: u8, type: u8, lba: u32, sectors: u32 };

fn entry(s: []const u8, i: usize) Entry {
    const e = s[446 + 16 * i ..][0..16];
    return .{
        .status = e[0],
        .type = e[4],
        .lba = std.mem.readInt(u32, e[8..12], .little),
        .sectors = std.mem.readInt(u32, e[12..16], .little),
    };
}

/// The partitions in the MBR (primary first, then logical), or null if sector 0 isn't an MBR
/// with partitions, or is a protective MBR.
pub fn read(gpa: std.mem.Allocator, d: *Disk) Error!?[]Partition {
    const sector = disk.sector_size;
    var s: [sector]u8 = undefined;
    try d.read(0, &s);
    if (s[510] != 0x55 or s[511] != 0xaa) return null;
    const sectors = d.size / sector;
    var any = false;
    for (0..4) |i| {
        const e = entry(&s, i);
        if (e.status != 0 and e.status != 0x80) return null;
        if (e.type == 0) continue;
        if (e.type == protective) return null;
        if (e.lba == 0 or e.sectors == 0 or @as(u64, e.lba) + e.sectors > sectors) return null;
        any = true;
    }
    if (!any) return null;

    var parts: std.ArrayList(Partition) = .empty;
    var extended: ?Entry = null;
    for (0..4) |i| {
        const e = entry(&s, i);
        if (e.type == 0) continue;
        if (isExtended(e.type)) {
            if (extended == null) extended = e;
            continue;
        }
        try parts.append(gpa, .{ .number = @intCast(i + 1), .start = @as(u64, e.lba) * sector, .size = @as(u64, e.sectors) * sector, .mbr_type = e.type });
    }
    // Each EBR: its first entry is a logical partition (relative to the EBR), its second the
    // next EBR (relative to the extended partition).
    if (extended) |ext| {
        var ebr: u64 = ext.lba;
        var number: u32 = 5;
        while (number < 5 + max_logical) : (number += 1) {
            if (ebr >= sectors) return error.Corrupt;
            try d.read(ebr * sector, &s);
            if (s[510] != 0x55 or s[511] != 0xaa) break;
            const l = entry(&s, 0);
            if (l.type != 0 and l.sectors > 0 and ebr + l.lba + l.sectors <= sectors) {
                try parts.append(gpa, .{ .number = number, .start = (ebr + l.lba) * sector, .size = @as(u64, l.sectors) * sector, .mbr_type = l.type });
            }
            const next = entry(&s, 1);
            if (next.type == 0 or next.lba == 0) break;
            ebr = @as(u64, ext.lba) + next.lba;
        }
    }
    return parts.items;
}

fn putEntry(s: []u8, i: usize, t: u8, lba: u32, sectors: u32) void {
    const e = s[446 + 16 * i ..][0..16];
    e[4] = t;
    std.mem.writeInt(u32, e[8..12], lba, .little);
    std.mem.writeInt(u32, e[12..16], sectors, .little);
}

test read {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try arena.alloc(u8, 4 << 20); // 8192 sectors
    @memset(bytes, 0);
    const slice: []const u8 = bytes;
    var d = disk.memory(&slice);
    try std.testing.expectEqual(null, try read(arena, &d));

    // A primary Linux partition, an extended one with two logical partitions.
    putEntry(bytes, 0, 0x83, 2048, 2048);
    bytes[446] = 0x80;
    putEntry(bytes, 1, 0x05, 4096, 4096);
    bytes[510] = 0x55;
    bytes[511] = 0xaa;
    const ebr1 = bytes[4096 * 512 ..];
    putEntry(ebr1, 0, 0x83, 1, 1000);
    putEntry(ebr1, 1, 0x05, 2000, 2000);
    ebr1[510] = 0x55;
    ebr1[511] = 0xaa;
    const ebr2 = bytes[6096 * 512 ..];
    putEntry(ebr2, 0, 0x0c, 8, 100);
    ebr2[510] = 0x55;
    ebr2[511] = 0xaa;
    const parts = (try read(arena, &d)).?;
    try std.testing.expectEqual(3, parts.len);
    try std.testing.expectEqual(1, parts[0].number);
    try std.testing.expectEqual(2048 * 512, parts[0].start);
    try std.testing.expectEqual(5, parts[1].number);
    try std.testing.expectEqual(4097 * 512, parts[1].start);
    try std.testing.expectEqual(1000 * 512, parts[1].size);
    try std.testing.expectEqual(6, parts[2].number);
    try std.testing.expectEqual(6104 * 512, parts[2].start);
    try std.testing.expectEqual(0x0c, parts[2].mbr_type);

    // A protective MBR: a GPT's.
    putEntry(bytes, 2, protective, 1, 8191);
    try std.testing.expectEqual(null, try read(arena, &d));
    putEntry(bytes, 2, 0, 0, 0);
    // A FAT boot sector: boot code where the entries would be.
    bytes[446] = 0x31;
    try std.testing.expectEqual(null, try read(arena, &d));
    bytes[446] = 0;
    // An entry past the disk's end.
    putEntry(bytes, 0, 0x83, 2048, 9000);
    try std.testing.expectEqual(null, try read(arena, &d));
}
