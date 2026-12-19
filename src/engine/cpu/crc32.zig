//! CRC32 and CRC32C (FEAT_CRC32): the CRC32B/H/W/X and CRC32CB/H/W/X instructions, an IR op
//! each (`crc32`). They update a CRC with 1, 2, 4 or 8 bytes of data, bit-reflected and without
//! the inversions before and after that software adds (zlib's `crc32()` is ~CRC32(~crc, data)).
//! The polynomials are CRC-32's 0x04C11DB7 and CRC-32C's (Castagnoli) 0x1EDC6F41, reflected.
//!
//! Both the interpreter and JIT code (jit/emit.zig `crc32`) go through `tables`, four bytes at
//! a time (slicing by 4): table k of a polynomial is the CRC of a byte followed by k zero
//! bytes.

const std = @import("std");
const ir = @import("../ir/ir.zig");

pub const polynomial = 0xedb8_8320;
pub const polynomial_c = 0x82f6_3b78;

/// Tables 0 to 3 of CRC-32, then those of CRC-32C, each of 256 u32s.
pub const tables: [2][4][256]u32 align(64) = .{ make(polynomial), make(polynomial_c) };

/// The byte offset of table `k` of CRC-32C (if `c`) or CRC-32 in `tables`.
pub fn tableOffset(c: bool, k: u32) u32 {
    return (@as(u32, @intFromBool(c)) * 4 + k) * 1024;
}

fn make(comptime poly: u32) [4][256]u32 {
    @setEvalBranchQuota(20000);
    var t: [4][256]u32 = undefined;
    for (0..256) |i| {
        var crc: u32 = @intCast(i);
        for (0..8) |_| crc = if (crc & 1 != 0) crc >> 1 ^ poly else crc >> 1;
        t[0][i] = crc;
    }
    for (1..4) |k| {
        for (0..256) |i| t[k][i] = t[k - 1][i] >> 8 ^ t[0][t[k - 1][i] & 0xff];
    }
    return t;
}

/// The CRC `crc` updated with the low `size` bytes of `data`.
pub fn update(crc: u32, data: u64, size: ir.Size, c: bool) u32 {
    const t = &tables[@intFromBool(c)];
    return switch (size) {
        .b64 => chunk(t, chunk(t, crc, @truncate(data), 4), @truncate(data >> 32), 4),
        else => chunk(t, crc, @truncate(data), size.bytes()),
    };
}

/// `n` (1 to 4) bytes of `data`.
fn chunk(t: *const [4][256]u32, crc: u32, data: u32, n: u8) u32 {
    const x = crc ^ data;
    var r: u32 = if (n == 4) 0 else crc >> @intCast(8 * n);
    for (0..n) |j| r ^= t[n - 1 - j][x >> @intCast(8 * j) & 0xff];
    return r;
}

/// A byte at a time, bit by bit (the definition), for the tests.
fn reference(crc: u32, data: u64, n: u8, poly: u32) u32 {
    var r = crc;
    for (0..n) |j| {
        r ^= @as(u8, @truncate(data >> @intCast(8 * j)));
        for (0..8) |_| r = if (r & 1 != 0) r >> 1 ^ poly else r >> 1;
    }
    return r;
}

test update {
    const t = std.testing;
    // "123456789": CRC-32 0xcbf43926, CRC-32C 0xe3069283 (with the inversions around).
    const msg = "123456789";
    for ([_]bool{ false, true }, [_]u32{ 0xcbf4_3926, 0xe306_9283 }) |c, want| {
        var crc: u32 = 0xffff_ffff;
        crc = update(crc, std.mem.readInt(u64, msg[0..8], .little), .b64, c);
        crc = update(crc, msg[8], .b8, c);
        try t.expectEqual(want, ~crc);
        // Every size the same as a byte at a time.
        crc = 0xffff_ffff;
        crc = update(crc, std.mem.readInt(u32, msg[0..4], .little), .b32, c);
        crc = update(crc, std.mem.readInt(u16, msg[4..6], .little), .b16, c);
        crc = update(crc, msg[6], .b8, c);
        crc = update(crc, msg[7], .b8, c);
        crc = update(crc, msg[8], .b8, c);
        try t.expectEqual(want, ~crc);
    }
    // Against the bit-by-bit definition, with bits above the size that must not count.
    var prng = std.Random.DefaultPrng.init(173);
    const r = prng.random();
    for (0..1000) |_| {
        const crc = r.int(u32);
        const data = r.int(u64);
        for ([_]ir.Size{ .b8, .b16, .b32, .b64 }) |size| {
            try t.expectEqual(reference(crc, data, size.bytes(), polynomial), update(crc, data, size, false));
            try t.expectEqual(reference(crc, data, size.bytes(), polynomial_c), update(crc, data, size, true));
        }
    }
}
