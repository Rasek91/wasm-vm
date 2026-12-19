//! The Cryptographic Extension's instructions on 128-bit register values, as the Arm ARM's
//! pseudo-code defines them: AES (FEAT_AES: AESE, AESD, AESMC, AESIMC) and the 64-bit PMULL
//! (FEAT_PMULL). cpu/a64/simd.zig decodes them and calls these on the SIMD&FP registers; the
//! JIT has them inline (jit/emit_simd.zig).
//!
//! Lanes are little-endian, as everywhere in simd.zig: lane i of 32 bits is bits [32i, 32i+32)
//! of the register, and the AES state's byte i is bits [8i, 8i+8) (column i / 4, row i % 4).

const std = @import("std");

const Lanes32 = [4]u32;
const Lanes64 = [2]u64;

fn lanes32(x: u128) Lanes32 {
    return @bitCast(x);
}

fn lanes64(x: u128) Lanes64 {
    return @bitCast(x);
}

fn bytes(x: u128) [16]u8 {
    return @bitCast(x);
}

// AES.

/// The tables the JIT looks bytes up in (jit/emit_simd.zig): the S-box and its inverse
/// (FIPS-197 5.1.1), and the round tables of AESE then AESMC (`round[0]`) and of AESD then
/// AESIMC (`round[1]`). Entry v of `round[e][r]` is the column that byte v in row r becomes
/// after (Inv)SubBytes and (Inv)MixColumns, as a little-endian u32 (row i in byte i).
pub const Tables = extern struct { sbox: [2][256]u8, round: [2][4][256]u32 };
pub const tables: Tables = blk: {
    @setEvalBranchQuota(200_000);
    var t: Tables = undefined;
    t.sbox[0] = makeSbox();
    for (0..256) |i| t.sbox[1][t.sbox[0][i]] = i;
    const coefficients = [2][4]u8{ .{ 2, 3, 1, 1 }, .{ 14, 11, 13, 9 } };
    for (0..2) |e| {
        for (0..4) |r| {
            for (0..256) |v| {
                var column: u32 = 0;
                // Row i of MixColumns' output takes coefficient (r - i) mod 4 of row r.
                for (0..4) |i| column |= @as(u32, gmul(coefficients[e][(r + 4 - i) % 4], t.sbox[e][v])) << @intCast(8 * i);
                t.round[e][r][v] = column;
            }
        }
    }
    break :blk t;
};
pub const sbox = &tables.sbox[0];
pub const inv_sbox = &tables.sbox[1];

/// The byte of the state that ShiftRows (InvShiftRows if `inv`) moves to row r of column c.
pub fn shiftedFrom(c: u32, r: u32, inv: bool) u32 {
    return 4 * ((if (inv) c + 4 - r else c + r) % 4) + r;
}

/// Multiplication in GF(2^8) (for the tables).
fn gmul(a: u8, b: u8) u8 {
    var r: u8 = 0;
    var x = a;
    var y = b;
    while (y != 0) : (y >>= 1) {
        if (y & 1 != 0) r ^= x;
        x = xtime(x);
    }
    return r;
}

fn makeSbox() [256]u8 {
    @setEvalBranchQuota(10_000);
    // Powers of the generator 3 and their logarithms, for the multiplicative inverses.
    var exp: [255]u8 = undefined;
    var log: [256]u8 = undefined;
    var x: u8 = 1;
    for (0..255) |i| {
        exp[i] = x;
        log[x] = i;
        x ^= xtime(x); // times 3
    }
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        // The inverse in GF(2^8) (0 for 0), then the affine transformation.
        const inv: u8 = if (i == 0) 0 else exp[(255 - @as(u32, log[i])) % 255];
        var s = inv;
        for (1..5) |k| s ^= std.math.rotl(u8, inv, k);
        t[i] = s ^ 0x63;
    }
    return t;
}

fn xtime(x: u8) u8 {
    return x << 1 ^ (if (x & 0x80 != 0) @as(u8, 0x1b) else 0);
}

/// The byte ShiftRows moves to byte i: row r = i % 4 of column c = i / 4 comes from column
/// (c + r) % 4. InvShiftRows takes it from column (c - r) % 4.
pub const shift_rows: [16]u8 = blk: {
    var t: [16]u8 = undefined;
    for (0..16) |i| t[i] = i % 4 + 4 * ((i / 4 + i % 4) % 4);
    break :blk t;
};
pub const inv_shift_rows: [16]u8 = blk: {
    var t: [16]u8 = undefined;
    for (0..16) |i| t[i] = i % 4 + 4 * ((i / 4 + 4 - i % 4) % 4);
    break :blk t;
};

/// AESE: SubBytes(ShiftRows(state ^ key)).
pub fn aese(state: u128, key: u128) u128 {
    const b = bytes(state ^ key);
    var r: [16]u8 = undefined;
    for (0..16) |i| r[i] = sbox[b[shift_rows[i]]];
    return @bitCast(r);
}

/// AESD: InvSubBytes(InvShiftRows(state ^ key)).
pub fn aesd(state: u128, key: u128) u128 {
    const b = bytes(state ^ key);
    var r: [16]u8 = undefined;
    for (0..16) |i| r[i] = inv_sbox[b[inv_shift_rows[i]]];
    return @bitCast(r);
}

/// AESMC: MixColumns.
pub fn aesmc(state: u128) u128 {
    const b = bytes(state);
    var r: [16]u8 = undefined;
    for (0..4) |c| {
        const a = b[4 * c ..][0..4];
        const all = a[0] ^ a[1] ^ a[2] ^ a[3];
        // 2a_i + 3a_(i+1) + a_(i+2) + a_(i+3) = a_i + all + 2(a_i + a_(i+1)).
        for (0..4) |i| r[4 * c + i] = a[i] ^ all ^ xtime(a[i] ^ a[(i + 1) % 4]);
    }
    return @bitCast(r);
}

/// AESIMC: InvMixColumns.
pub fn aesimc(state: u128) u128 {
    const b = bytes(state);
    var r: [16]u8 = undefined;
    for (0..4) |c| {
        const a = b[4 * c ..][0..4];
        // 14a_i + 11a_(i+1) + 13a_(i+2) + 9a_(i+3): first a_i += 4(a_i + a_(i+2)), then
        // MixColumns (the usual factoring).
        var t: [4]u8 = undefined;
        const u = xtime(xtime(a[0] ^ a[2]));
        const v = xtime(xtime(a[1] ^ a[3]));
        t[0] = a[0] ^ u;
        t[1] = a[1] ^ v;
        t[2] = a[2] ^ u;
        t[3] = a[3] ^ v;
        const all = t[0] ^ t[1] ^ t[2] ^ t[3];
        for (0..4) |i| r[4 * c + i] = t[i] ^ all ^ xtime(t[i] ^ t[(i + 1) % 4]);
    }
    return @bitCast(r);
}

// PMULL (64 bits).

/// The 128-bit carry-less product of `a` and `b`.
pub fn clmul64(a: u64, b: u64) u128 {
    // Four bits of b at a time, from a table of a times 0 to 15 (each 67 bits: the high 3
    // bits apart).
    var lo_t: [16]u64 = undefined;
    var hi_t: [16]u64 = undefined;
    lo_t[0] = 0;
    hi_t[0] = 0;
    for (1..16) |i| {
        const half = i >> 1;
        if (i & 1 == 0) {
            lo_t[i] = lo_t[half] << 1;
            hi_t[i] = hi_t[half] << 1 | lo_t[half] >> 63;
        } else {
            lo_t[i] = lo_t[i - 1] ^ a;
            hi_t[i] = hi_t[i - 1];
        }
    }
    var lo: u64 = 0;
    var hi: u64 = 0;
    var k: u32 = 64;
    while (k > 0) {
        k -= 4;
        // (hi:lo) <<= 4, then add the product of the nibble.
        hi = hi << 4 | lo >> 60;
        lo <<= 4;
        const n: u4 = @truncate(b >> @intCast(k));
        lo ^= lo_t[n];
        hi ^= hi_t[n];
    }
    return @as(u128, hi) << 64 | lo;
}

// Tests: the instructions as real code uses them (the Linux kernel's arm64 crypto/*-ce-core.S,
// OpenSSL's aesv8-armx and ghashv8-armx), against the FIPS and NIST vectors and Zig's own
// implementations (std.crypto) on random data.

const testing = std.testing;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var r: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&r, s) catch unreachable;
    return r;
}

fn load128(b: *const [16]u8) u128 {
    return std.mem.readInt(u128, b, .little);
}

/// The AES-128 key schedule (FIPS-197 5.2), 11 round keys as registers.
fn expandKey(key: [16]u8) [11]u128 {
    var w: [44]u32 = undefined;
    for (0..4) |i| w[i] = std.mem.readInt(u32, key[4 * i ..][0..4], .little);
    var rcon: u8 = 1;
    for (4..44) |i| {
        var t = w[i - 1];
        if (i % 4 == 0) {
            const b: [4]u8 = @bitCast(std.math.rotr(u32, t, 8));
            t = @bitCast([4]u8{ sbox[b[0]], sbox[b[1]], sbox[b[2]], sbox[b[3]] });
            t ^= rcon;
            rcon = xtime(rcon);
        }
        w[i] = w[i - 4] ^ t;
    }
    var rk: [11]u128 = undefined;
    for (0..11) |r| rk[r] = @as(u128, w[4 * r + 3]) << 96 | @as(u128, w[4 * r + 2]) << 64 | @as(u128, w[4 * r + 1]) << 32 | w[4 * r];
    return rk;
}

/// AES-128 encryption as aesv8-armx does it: AESE and AESMC for 9 rounds, AESE, EOR.
fn encrypt(rk: [11]u128, block: u128) u128 {
    var s = block;
    for (0..9) |r| s = aesmc(aese(s, rk[r]));
    return aese(s, rk[9]) ^ rk[10];
}

/// Decryption with the equivalent inverse cipher: AESD and AESIMC, the middle round keys
/// through AESIMC.
fn decrypt(rk: [11]u128, block: u128) u128 {
    var s = block;
    s = aesimc(aesd(s, rk[10]));
    var r: usize = 9;
    while (r > 1) : (r -= 1) s = aesimc(aesd(s, aesimc(rk[r])));
    return aesd(s, aesimc(rk[1])) ^ rk[0];
}

test "AES: FIPS-197 C.1, and against std.crypto" {
    const rk = expandKey(hex("000102030405060708090a0b0c0d0e0f"));
    const plain = load128(&hex("00112233445566778899aabbccddeeff"));
    const cipher = load128(&hex("69c4e0d86a7b0430d8cdb78070b4c55a"));
    try testing.expectEqual(cipher, encrypt(rk, plain));
    try testing.expectEqual(plain, decrypt(rk, cipher));
    // FIPS-197 C.1's round 1: the state after SubBytes, ShiftRows and MixColumns.
    try testing.expectEqual(load128(&hex("63cab7040953d051cd60e0e7ba70e18c")), sbox_state(load128(&hex("00102030405060708090a0b0c0d0e0f0"))));
    try testing.expectEqual(load128(&hex("5f72641557f5bc92f7be3b291db9f91a")), aesmc(aese(load128(&hex("00102030405060708090a0b0c0d0e0f0")), 0)));

    var prng = std.Random.DefaultPrng.init(173);
    const random = prng.random();
    for (0..200) |_| {
        var key: [16]u8 = undefined;
        var block: [16]u8 = undefined;
        random.bytes(&key);
        random.bytes(&block);
        const ctx = std.crypto.core.aes.Aes128.initEnc(key);
        var want: [16]u8 = undefined;
        ctx.encrypt(&want, &block);
        const k = expandKey(key);
        try testing.expectEqual(load128(&want), encrypt(k, load128(&block)));
        try testing.expectEqual(load128(&block), decrypt(k, load128(&want)));
        // AESIMC undoes AESMC.
        try testing.expectEqual(load128(&block), aesimc(aesmc(load128(&block))));
    }
}

fn sbox_state(x: u128) u128 {
    const b = bytes(x);
    var r: [16]u8 = undefined;
    for (0..16) |i| r[i] = sbox[b[i]];
    return @bitCast(r);
}

/// Carry-less multiplication bit by bit (the definition).
fn clmulReference(a: u64, b: u64) u128 {
    var r: u128 = 0;
    for (0..64) |i| {
        if (b >> @intCast(i) & 1 != 0) r ^= @as(u128, a) << @intCast(i);
    }
    return r;
}

/// GHASH's multiplication in GF(2^128) with PMULL, as ghashv8-armx does it on the bit-reversed
/// representation (Karatsuba, then the reduction by 0xc2 << 56): x and h are byte-reflected
/// GHASH values (the block read as a big-endian number), h already shifted left by one.
fn ghashMul(x: u128, h: u128) u128 {
    const x0: u64 = @truncate(x);
    const x1: u64 = @truncate(x >> 64);
    const h0: u64 = @truncate(h);
    const h1: u64 = @truncate(h >> 64);
    const lo = clmul64(x0, h0);
    const hi = clmul64(x1, h1);
    const mid = clmul64(x0 ^ x1, h0 ^ h1) ^ lo ^ hi;
    var r_lo = lo ^ (mid << 64);
    const r_hi = hi ^ (mid >> 64);
    // Reduce the 256-bit product modulo x^128 + x^7 + x^2 + x + 1 (reflected): twice by the
    // low 64 bits times 0xc2 << 56.
    const poly: u64 = 0xc2 << 56;
    for (0..2) |_| {
        const t = clmul64(@truncate(r_lo), poly);
        r_lo = (r_lo >> 64 | r_lo << 64) ^ t;
    }
    return r_lo ^ r_hi;
}

test "AES: the round tables are AESE then AESMC, and AESD then AESIMC" {
    var prng: std.Random.DefaultPrng = .init(0x5eed_ae5);
    const random = prng.random();
    for (0..200) |_| {
        const state = random.int(u128);
        const key = random.int(u128);
        const b = bytes(state ^ key);
        for ([2]bool{ false, true }) |dec| {
            var columns: [4]u32 = undefined;
            for (0..4) |c| {
                var column: u32 = 0;
                for (0..4) |r| column ^= tables.round[@intFromBool(dec)][r][b[shiftedFrom(@intCast(c), @intCast(r), dec)]];
                columns[c] = column;
            }
            const want = if (dec) aesimc(aesd(state, key)) else aesmc(aese(state, key));
            try testing.expectEqual(want, @as(u128, @bitCast(columns)));
        }
    }
}

test "PMULL: the bit-by-bit definition, and GHASH against std.crypto" {
    var prng = std.Random.DefaultPrng.init(173);
    const random = prng.random();
    try testing.expectEqual(@as(u128, 0x8000_0000_0000_0000) << 63, clmul64(1 << 63, 1 << 63));
    try testing.expectEqual(0x5, clmul64(3, 3));
    for (0..1000) |_| {
        const a = random.int(u64);
        const b = random.int(u64);
        try testing.expectEqual(clmulReference(a, b), clmul64(a, b));
    }
    // GHASH of random blocks with a random key, the PMULL way, against std.crypto's.
    for (0..20) |_| {
        var key: [16]u8 = undefined;
        random.bytes(&key);
        var msg: [64]u8 = undefined;
        random.bytes(&msg);
        var want: [16]u8 = undefined;
        std.crypto.onetimeauth.Ghash.create(&want, &msg, &key);
        // H as a big-endian number, times x (the "shifted H" of ghashv8-armx's init).
        const hb = std.mem.readInt(u128, &key, .big);
        var h = hb << 1 | hb >> 127;
        if (hb >> 127 != 0) h ^= @as(u128, 0xc2) << 120;
        var x: u128 = 0;
        for (0..4) |i| x = ghashMul(x ^ std.mem.readInt(u128, msg[16 * i ..][0..16], .big), h);
        var got: [16]u8 = undefined;
        std.mem.writeInt(u128, &got, x, .big);
        try testing.expectEqualSlices(u8, &want, &got);
    }
}
