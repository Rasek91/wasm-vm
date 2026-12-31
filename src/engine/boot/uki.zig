//! Unified kernel images: an EFI program (systemd's stub) with a kernel, its initrd and its
//! command line in PE sections (`.linux`, `.initrd`, `.cmdline`, and the kernel's version in
//! `.uname`), as `ukify`, dracut and mkinitcpio make them. The stub isn't run: the loader reads
//! the sections from the file. Signatures and the other sections are ignored; of an image with
//! several profiles the first of each section counts.
//!
//! The headers are untrusted: every offset and size is checked against the headers' bytes or the
//! file's size.

const std = @import("std");

/// The headers have to be in this many bytes from the file's start (a stub's are in the first
/// KiB: the PE header follows the 64 bytes of the DOS one, and a section takes 40).
pub const head_size = 4 << 10;

const section_size = 40;
const machine_arm64 = 0xaa64;

pub const Error = error{Corrupt};

/// Where a section's contents are in the file.
pub const Section = struct { offset: u64, size: u64 };

pub const Image = struct {
    /// Whether it is for arm64.
    arm64: bool,
    linux: Section,
    initrd: ?Section = null,
    cmdline: ?Section = null,
    uname: ?Section = null,
};

/// Whether a file of this name may be an EFI program.
pub fn isEfi(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".efi");
}

/// The unified kernel image that starts with `head` (`head_size` bytes, or the whole file) and
/// is `file_size` bytes long, or null if it is something else: not a PE file, or one without a
/// kernel in it (an arm64 kernel is a PE file itself).
pub fn parse(head: []const u8, file_size: u64) Error!?Image {
    if (head.len < 64 or !std.mem.eql(u8, head[0..2], "MZ")) return null;
    // (u64: nothing below overflows, on 32-bit engines too.)
    const pe: u64 = std.mem.readInt(u32, head[0x3c..0x40], .little);
    if (pe + 24 > head.len) return null;
    const h = head[@intCast(pe)..];
    if (!std.mem.eql(u8, h[0..4], "PE\x00\x00")) return null;
    const count = std.mem.readInt(u16, h[6..8], .little);
    const table = 24 + @as(u64, std.mem.readInt(u16, h[20..22], .little));
    if (table + @as(u64, count) * section_size > h.len) return error.Corrupt;
    var out: Image = .{ .arm64 = std.mem.readInt(u16, h[4..6], .little) == machine_arm64, .linux = undefined };
    var linux: ?Section = null;
    for (0..count) |i| {
        const s = h[@intCast(table + i * section_size)..][0..section_size];
        const name = std.mem.sliceTo(s[0..8], 0);
        const slot = if (std.mem.eql(u8, name, ".linux")) &linux else if (std.mem.eql(u8, name, ".initrd")) &out.initrd else if (std.mem.eql(u8, name, ".cmdline")) &out.cmdline else if (std.mem.eql(u8, name, ".uname")) &out.uname else continue;
        if (slot.* != null) continue;
        // In the file a section is padded to the alignment; its size in memory is the contents'.
        const size = @min(std.mem.readInt(u32, s[8..12], .little), std.mem.readInt(u32, s[16..20], .little));
        const offset = std.mem.readInt(u32, s[20..24], .little);
        if (@as(u64, offset) + size > file_size) return error.Corrupt;
        slot.* = .{ .offset = offset, .size = size };
    }
    out.linux = linux orelse return null;
    return out;
}

/// A `.cmdline` or `.uname` section's text on one line, in place: the end is cut at a NUL, and
/// line breaks and other control characters become spaces.
pub fn oneLine(bytes: []u8) []const u8 {
    const text = bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
    for (text) |*c| if (c.* < ' ' or c.* == 0x7f) {
        c.* = ' ';
    };
    return std.mem.trim(u8, text, " ");
}

pub const TestSection = struct { []const u8, []const u8 };

/// Builds an image for the tests: sections of `name` with `data`, padded to 512 bytes.
pub fn testImage(gpa: std.mem.Allocator, sections: []const TestSection) ![]u8 {
    const pe = 0x40;
    const optional = 240;
    var size: usize = std.mem.alignForward(usize, pe + 24 + optional + sections.len * section_size, 512);
    for (sections) |s| size += std.mem.alignForward(usize, s[1].len, 512);
    const out = try gpa.alloc(u8, size);
    @memset(out, 0);
    out[0..2].* = "MZ".*;
    out[0x3c] = pe;
    out[pe..][0..4].* = "PE\x00\x00".*;
    std.mem.writeInt(u16, out[pe + 4 ..][0..2], machine_arm64, .little);
    std.mem.writeInt(u16, out[pe + 6 ..][0..2], @intCast(sections.len), .little);
    std.mem.writeInt(u16, out[pe + 20 ..][0..2], optional, .little);
    var at = size;
    for (sections) |s| at -= std.mem.alignForward(usize, s[1].len, 512);
    for (sections, 0..) |s, i| {
        const h = out[pe + 24 + optional + i * section_size ..][0..section_size];
        @memcpy(h[0..s[0].len], s[0]);
        const padded = std.mem.alignForward(usize, s[1].len, 512);
        std.mem.writeInt(u32, h[8..12], @intCast(s[1].len), .little);
        std.mem.writeInt(u32, h[12..16], @intCast(0x10000 + at), .little);
        std.mem.writeInt(u32, h[16..20], @intCast(padded), .little);
        std.mem.writeInt(u32, h[20..24], @intCast(at), .little);
        @memcpy(out[at..][0..s[1].len], s[1]);
        at += padded;
    }
    return out;
}

const testing = std.testing;

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try testImage(arena, &.{
        .{ ".text", "code" ** 200 },
        .{ ".uname", "6.12.1" },
        .{ ".cmdline", "root=/dev/vda2\nrw\x00\x00" },
        .{ ".linux", "kernel" ** 100 },
        .{ ".initrd", "cpio" ** 300 },
        // Another profile's.
        .{ ".profile", "ID=factory-reset" },
        .{ ".cmdline", "wrong" },
    });
    const u = (try parse(bytes, bytes.len)).?;
    try testing.expect(u.arm64);
    const slice = struct {
        fn f(b: []u8, s: Section) []u8 {
            return b[@intCast(s.offset)..][0..@intCast(s.size)];
        }
    }.f;
    try testing.expectEqualStrings("kernel" ** 100, slice(bytes, u.linux));
    try testing.expectEqualStrings("cpio" ** 300, slice(bytes, u.initrd.?));
    try testing.expectEqualStrings("root=/dev/vda2 rw", oneLine(slice(bytes, u.cmdline.?)));
    try testing.expectEqualStrings("6.12.1", oneLine(slice(bytes, u.uname.?)));

    // Other programs, and other files.
    const stub = try testImage(arena, &.{.{ ".text", "code" }});
    try testing.expectEqual(null, try parse(stub, stub.len));
    try testing.expectEqual(null, try parse("MZ", 2));
    try testing.expectEqual(null, try parse("#!/bin/sh\n" ** 10, 100));
    // A PE header outside, at the very end of what an offset can say too.
    for ([_]u32{ @intCast(bytes.len - 23), 0x7fff_ffff, 0xffff_fff0, 0xffff_ffff }) |at| {
        const saved = bytes[0x3c..0x40].*;
        std.mem.writeInt(u32, bytes[0x3c..0x40], at, .little);
        try testing.expectEqual(null, try parse(bytes, bytes.len));
        bytes[0x3c..0x40].* = saved;
    }
    // Sections past the headers, past the file.
    const count = bytes[0x46..0x48];
    count.* = @splat(0xff);
    try testing.expectError(error.Corrupt, parse(bytes, bytes.len));
    count.* = .{ 7, 0 };
    const linux = bytes[0x40 + 24 + 240 + 3 * section_size ..][0..section_size];
    std.mem.writeInt(u32, linux[20..24], 0xffff_ffff, .little);
    try testing.expectError(error.Corrupt, parse(bytes, bytes.len));
    std.mem.writeInt(u32, linux[20..24], @intCast(bytes.len - 599), .little);
    try testing.expectError(error.Corrupt, parse(bytes, bytes.len));
    std.mem.writeInt(u32, linux[20..24], @intCast(bytes.len - 600), .little);
    try testing.expect(try parse(bytes, bytes.len) != null);
}

test "random changes: what is found is in the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try testImage(arena, &.{ .{ ".uname", "6.12.1" }, .{ ".cmdline", "a=b" }, .{ ".linux", "kernel" ** 100 }, .{ ".initrd", "cpio" ** 300 } });
    const bytes = try arena.dupe(u8, good);
    var prng: std.Random.DefaultPrng = .init(264);
    const r = prng.random();
    var found: u32 = 0;
    for (0..50000) |_| {
        const len = if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, bytes.len + 1) else bytes.len;
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            // (The headers end at 0x40 + 24 + 240 + 160.)
            const where = if (r.boolean()) r.uintLessThan(usize, 0x60) else r.uintLessThan(usize, 0x1d0);
            switch (r.uintLessThan(u8, 3)) {
                0 => bytes[where] = r.int(u8),
                1 => bytes[where] ^= @as(u8, 1) << r.int(u3),
                else => std.mem.writeInt(u32, bytes[where..][0..4], r.int(u32) >> r.int(u5), .little),
            }
        }
        // The file may be longer than what is given of it.
        const size = if (r.boolean()) len else len + r.uintLessThan(usize, 10000);
        if (parse(bytes[0..@min(len, head_size)], size) catch null) |u| {
            found += 1;
            for ([_]?Section{ u.linux, u.initrd, u.cmdline, u.uname }) |s| if (s) |x| try testing.expect(x.size <= size and x.offset <= size - x.size);
        }
        @memcpy(bytes, good);
    }
    try testing.expect(found > 1000);
}
