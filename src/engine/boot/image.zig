//! Booting an arm64 Linux kernel (Documentation/arch/arm64/booting.rst) without firmware: the
//! kernel file is unpacked into RAM, the device tree is generated (vm/dtb.zig) and the vCPU
//! starts at the kernel's first instruction at EL1h, with the MMU off, all of DAIF masked and
//! X0 holding the DTB's address.
//!
//! Kernel files: the raw `Image` (its 64-byte header has "ARM\x64" at 0x38), a gzip- or
//! zstd-compressed Image (`Image.gz`, `Image.zst`), or an EFI zboot image (`vmlinuz.efi`, a PE
//! file whose header says where its compressed Image payload is and how it is compressed: gzip,
//! as Alpine's `vmlinuz-virt`, or zstd, as Fedora's `vmlinuz`). The EFI stub is not run: the
//! payload is unpacked directly.
//!
//! RAM layout from its start: the DTB, the kernel at 2 MiB (+ text_offset), its image_size
//! (which includes the BSS), then the initrd at the next 2 MiB boundary. The host first copies
//! the kernel file to the top of RAM (`stageOffset`), from where it is unpacked.

const std = @import("std");
const deflate = @import("deflate");

/// "ARM\x64", little-endian, at offset 0x38 of the Image.
pub const magic = 0x644d_5241;
pub const header_size = 64;
/// Where the kernel goes (from the start of RAM): 2 MiB aligned, with the DTB below it.
pub const kernel_offset = 2 << 20;
/// The DTB at the start of RAM may take this much.
pub const dtb_max = 64 << 10;
/// Staged files and the initrd are placed at multiples of this (a wasm page: the host addresses
/// them by page).
pub const stage_align = 64 << 10;

pub const Error = error{
    /// Neither an Image, a gzip file nor an EFI zboot image.
    NotAKernel,
    /// A zboot image with a compression other than gzip and zstd.
    UnsupportedCompression,
    /// The compressed data is corrupt.
    BadCompression,
    /// The kernel doesn't fit into RAM.
    TooLarge,
};

pub const Header = struct {
    text_offset: u64,
    /// The memory the kernel needs from its start, including the BSS (0 for kernels older
    /// than 3.17: unknown).
    image_size: u64,
    flags: u64,
};

/// Parses the header of a raw Image.
pub fn header(image: []const u8) Error!Header {
    if (image.len < header_size or std.mem.readInt(u32, image[0x38..][0..4], .little) != magic) return error.NotAKernel;
    return .{
        .text_offset = std.mem.readInt(u64, image[8..16], .little),
        .image_size = std.mem.readInt(u64, image[16..24], .little),
        .flags = std.mem.readInt(u64, image[24..32], .little),
    };
}

pub const Format = enum { image, gzip, zstd, zboot };

/// A zstd frame's magic, little-endian.
const zstd_magic = 0xfd2f_b528;

pub fn format(file: []const u8) Error!Format {
    if (file.len >= 2 and file[0] == 0x1f and file[1] == 0x8b) return .gzip;
    if (file.len >= 4 and std.mem.readInt(u32, file[0..4], .little) == zstd_magic) return .zstd;
    if (file.len >= header_size and std.mem.eql(u8, file[0..2], "MZ") and std.mem.eql(u8, file[4..8], "zimg")) return .zboot;
    _ = try header(file);
    return .image;
}

/// Writes the raw Image that `file` holds to `dest` (which must not overlap `file`) and returns
/// its length.
pub fn unpack(file: []const u8, dest: []u8) Error!usize {
    switch (try format(file)) {
        .image => {
            if (file.len > dest.len) return error.TooLarge;
            @memcpy(dest[0..file.len], file);
            return file.len;
        },
        .gzip => return gunzip(file, dest),
        .zstd => return unzstd(file, dest),
        .zboot => {
            // The zboot header: payload offset and size at 8 and 12, the compression's name at
            // 24 (drivers/firmware/efi/libstub/zboot-header.S).
            const offset = std.mem.readInt(u32, file[8..12], .little);
            const size = std.mem.readInt(u32, file[12..16], .little);
            if (offset > file.len or file.len - offset < size) return error.NotAKernel;
            const compression = std.mem.sliceTo(file[24..32], 0);
            const payload = file[offset..][0..size];
            if (std.mem.eql(u8, compression, "gzip")) return gunzip(payload, dest);
            if (std.mem.eql(u8, compression, "zstd") or std.mem.eql(u8, compression, "zstd22")) return unzstd(payload, dest);
            return error.UnsupportedCompression;
        },
    }
}

// Static: the decompressor's tables are too large for the engine's stack.
var decompress: std.compress.flate.Decompress = undefined;
var in_buffer: [4096]u8 = undefined;

fn gunzip(data: []const u8, dest: []u8) Error!usize {
    var file: std.Io.Reader = .fixed(data);
    // (`data` is in the guest's RAM, so nothing is written after it.)
    var in: deflate.Input = .init(&file, &in_buffer);
    var out: std.Io.Writer = .fixed(dest);
    // No buffer: it writes straight to `out`, whose contents are the history window.
    decompress = .init(&in.reader, .gzip, &.{});
    const n = decompress.reader.streamRemaining(&out) catch |err| switch (err) {
        error.WriteFailed => return error.TooLarge,
        error.ReadFailed => return error.BadCompression,
    };
    return if (in.cutOff()) error.BadCompression else n;
}

var zstd: std.compress.zstd.Decompress = undefined;

fn unzstd(data: []const u8, dest: []u8) Error!usize {
    var in: std.Io.Reader = .fixed(data);
    var out: std.Io.Writer = .fixed(dest);
    // Straight to `out`, which holds the whole Image: any window size goes (zboot's are up to
    // 128 MiB, `zstd -22 --ultra`).
    zstd = .init(&in, &.{}, .{ .window_len = std.math.maxInt(u32) });
    return zstd.reader.streamRemaining(&out) catch |err| switch (err) {
        error.WriteFailed => error.TooLarge,
        error.ReadFailed => error.BadCompression,
    };
}

/// Where in RAM (an offset) the host stages a kernel file of `len` bytes: at the top, or null
/// if RAM is too small to unpack anything below it.
pub fn stageOffset(ram_len: usize, len: usize) ?usize {
    if (len > ram_len) return null;
    const at = std.mem.alignBackward(usize, ram_len - len, stage_align);
    return if (at > kernel_offset + header_size) at else null;
}

/// A kernel in RAM: offsets from the start of RAM.
pub const Kernel = struct {
    entry: usize,
    /// The end of the memory it needs (image_size or the Image's length, whichever is more).
    end: usize,
};

/// Unpacks the kernel file staged at `ram[file_offset..][0..len]` to its place, zeroes the
/// rest of its memory (the BSS) and the staging area, and returns where it is. `fresh`: RAM is
/// zeros apart from the staged file (a new wasm memory), so the memory between the kernel's end
/// and the staging area stays untouched (zeroing it would make all of RAM resident before the
/// guest runs); else that is zeroed too.
pub fn load(ram: []u8, file_offset: usize, len: usize, fresh: bool) Error!Kernel {
    const file = ram[file_offset..][0..len];
    const n = try unpack(file, ram[kernel_offset..file_offset]);
    const h = try header(ram[kernel_offset..][0..n]);
    if (h.text_offset % 4096 != 0 or h.text_offset > (2 << 20)) return error.NotAKernel;
    const entry = kernel_offset + @as(usize, @intCast(h.text_offset));
    const size = @max(n, std.math.cast(usize, h.image_size) orelse return error.TooLarge);
    if (entry + size > ram.len or n + @as(usize, @intCast(h.text_offset)) > file_offset - kernel_offset)
        return error.TooLarge;
    if (h.text_offset != 0) std.mem.copyBackwards(u8, ram[entry..][0..n], ram[kernel_offset..][0..n]);
    // The staging area may overlap the BSS (the Image itself ends below it: checked above).
    if (fresh) {
        @memset(ram[entry + n .. entry + size], 0);
        @memset(ram[@max(entry + size, file_offset)..@max(entry + size, file_offset + len)], 0);
    } else {
        @memset(ram[entry + n .. @max(entry + size, file_offset + len)], 0);
    }
    @memset(ram[kernel_offset..entry], 0);
    return .{ .entry = entry, .end = entry + size };
}

/// Where the initrd goes: the next 2 MiB boundary after the kernel.
pub fn initrdOffset(kernel: Kernel) usize {
    return std.mem.alignForward(usize, kernel.end, 2 << 20);
}

/// A tiny Image for tests: a header (text_offset 0, the given image_size) and some code.
fn testImage(buf: []u8, image_size: u64) []u8 {
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[0..4], 0x1400_0010, .little); // b +64
    std.mem.writeInt(u64, buf[16..24], image_size, .little);
    std.mem.writeInt(u64, buf[24..32], 0xa, .little);
    std.mem.writeInt(u32, buf[0x38..][0..4], magic, .little);
    for (buf[header_size..], 0..) |*b, i| b.* = @truncate(i *% 7);
    return buf;
}

fn gzip(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    // Compress needs room in its output from the start.
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    errdefer out.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var c = try std.compress.flate.Compress.init(&out.writer, &window, .gzip, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return out.toOwnedSlice();
}

/// A zstd frame holding `data` (under 128 KiB) as one raw block: std has no zstd compressor.
fn zstdRaw(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, 4 + 1 + 4 + 3 + data.len);
    std.mem.writeInt(u32, out[0..4], zstd_magic, .little);
    out[4] = 0xa0; // a single segment, a 4-byte content size
    std.mem.writeInt(u32, out[5..9], @intCast(data.len), .little);
    std.mem.writeInt(u24, out[9..12], @intCast(data.len << 3 | 1), .little); // the last block, raw
    @memcpy(out[12..], data);
    return out;
}

test header {
    var buf: [256]u8 = undefined;
    const h = try header(testImage(&buf, 0x1000));
    try std.testing.expectEqual(Header{ .text_offset = 0, .image_size = 0x1000, .flags = 0xa }, h);
    buf[0x38] = 0;
    try std.testing.expectError(error.NotAKernel, header(&buf));
    try std.testing.expectError(error.NotAKernel, format("hello"));
}

test "raw, gzip and zboot kernels unpack to the same Image" {
    const gpa = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const image = testImage(&buf, 0x3000);
    const gz = try gzip(gpa, image);
    defer gpa.free(gz);
    try std.testing.expectEqual(Format.gzip, try format(gz));

    // A zboot wrapper: "MZ", "zimg", payload offset and size, "gzip", the PE magic.
    const zboot = try gpa.alloc(u8, 128 + gz.len);
    defer gpa.free(zboot);
    @memset(zboot, 0);
    @memcpy(zboot[0..2], "MZ");
    @memcpy(zboot[4..8], "zimg");
    std.mem.writeInt(u32, zboot[8..12], 128, .little);
    std.mem.writeInt(u32, zboot[12..16], @intCast(gz.len), .little);
    @memcpy(zboot[24..28], "gzip");
    @memcpy(zboot[128..], gz);
    try std.testing.expectEqual(Format.zboot, try format(zboot));

    var dest: [8192]u8 = undefined;
    for ([_][]const u8{ image, gz, zboot }) |file| {
        const n = try unpack(file, &dest);
        try std.testing.expectEqualSlices(u8, image, dest[0..n]);
    }
    try std.testing.expectError(error.TooLarge, unpack(gz, dest[0..1000]));
    try std.testing.expectError(error.TooLarge, unpack(image, dest[0..1000]));
    gz[gz.len / 2] ^= 0xff;
    try std.testing.expectError(error.BadCompression, unpack(gz, &dest));
    @memcpy(zboot[24..28], "lz4\x00");
    try std.testing.expectError(error.UnsupportedCompression, unpack(zboot, &dest));

    // zstd, and zstd in a zboot wrapper (Fedora's vmlinuz).
    const zst = try zstdRaw(gpa, image);
    defer gpa.free(zst);
    try std.testing.expectEqual(Format.zstd, try format(zst));
    const zzboot = try gpa.alloc(u8, 128 + zst.len);
    defer gpa.free(zzboot);
    @memcpy(zzboot[0..128], zboot[0..128]);
    std.mem.writeInt(u32, zzboot[12..16], @intCast(zst.len), .little);
    @memcpy(zzboot[24..28], "zstd");
    @memcpy(zzboot[128..], zst);
    for ([_][]const u8{ zst, zzboot }) |file| {
        const n = try unpack(file, &dest);
        try std.testing.expectEqualSlices(u8, image, dest[0..n]);
    }
    try std.testing.expectError(error.TooLarge, unpack(zst, dest[0..1000]));
    zst[4] = 0xff; // reserved bits
    try std.testing.expectError(error.BadCompression, unpack(zst, &dest));
}

test load {
    const gpa = std.testing.allocator;
    const ram = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(ram);
    var buf: [4096]u8 = undefined;
    const gz = try gzip(gpa, testImage(&buf, 0x10_0000));
    defer gpa.free(gz);
    const at = stageOffset(ram.len, gz.len).?;
    try std.testing.expectEqual(0, at % stage_align);
    for ([_]bool{ true, false }) |fresh| {
        @memset(ram, 0xaa);
        @memcpy(ram[at..][0..gz.len], gz);
        const k = try load(ram, at, gz.len, fresh);
        try std.testing.expectEqual(Kernel{ .entry = kernel_offset, .end = kernel_offset + 0x10_0000 }, k);
        try std.testing.expectEqualSlices(u8, testImage(&buf, 0x10_0000), ram[kernel_offset..][0..4096]);
        // BSS and the staging area are zero; what is between them only if RAM wasn't fresh (a
        // fresh RAM's 0xaa here stands for the zeros it already has).
        try std.testing.expect(std.mem.allEqual(u8, ram[kernel_offset + 4096 .. k.end], 0));
        try std.testing.expect(std.mem.allEqual(u8, ram[at..][0..gz.len], 0));
        try std.testing.expect(std.mem.allEqual(u8, ram[k.end..at], if (fresh) 0xaa else 0));
        try std.testing.expectEqual(0xaa, ram[kernel_offset - 1]);
        try std.testing.expectEqual(4 << 20, initrdOffset(k));
    }

    // The BSS ending inside the staging area, and past it.
    for ([_]u64{ at + 16 - kernel_offset, at + stage_align / 2 - kernel_offset }) |image_size| {
        @memset(ram, 0xaa);
        const gz2 = try gzip(gpa, testImage(&buf, image_size));
        defer gpa.free(gz2);
        @memcpy(ram[at..][0..gz2.len], gz2);
        const k = try load(ram, at, gz2.len, true);
        try std.testing.expect(std.mem.allEqual(u8, ram[kernel_offset + 4096 .. @max(k.end, at + gz2.len)], 0));
        try std.testing.expect(std.mem.allEqual(u8, ram[@max(k.end, at + gz2.len)..], 0xaa));
    }

    // An image_size beyond RAM.
    const big = try gzip(gpa, testImage(&buf, 64 << 20));
    defer gpa.free(big);
    @memcpy(ram[at..][0..big.len], big);
    try std.testing.expectError(error.TooLarge, load(ram, at, big.len, true));
    try std.testing.expectEqual(null, stageOffset(ram.len, 7 << 20));
}

test "a compressed kernel that is cut off anywhere" {
    const gpa = std.testing.allocator;
    const text = deflate.sample.text ** 20;
    const gz = try gzip(gpa, text);
    defer gpa.free(gz);
    var dest: [2 * text.len]u8 = undefined;
    try std.testing.expectEqualStrings(text, dest[0..try unpack(gz, &dest)]);
    for (4..gz.len) |n| try std.testing.expectError(error.BadCompression, unpack(gz[0..n], &dest));
    const zst = &deflate.sample.zstd;
    try std.testing.expectEqualStrings(deflate.sample.text, dest[0..try unpack(zst, &dest)]);
    for (4..zst.len) |n| try std.testing.expectError(error.BadCompression, unpack(zst[0..n], &dest));
}
