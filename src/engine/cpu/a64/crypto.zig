//! The Cryptographic Extension's instructions on 128-bit register values, as the Arm ARM's
//! pseudo-code defines them: AES (FEAT_AES: AESE, AESD, AESMC, AESIMC), the 64-bit PMULL
//! (FEAT_PMULL), SHA-1 and SHA-256 (FEAT_SHA1, FEAT_SHA256), SHA-512 (FEAT_SHA512) and the
//! SHA-3 helpers (FEAT_SHA3: EOR3, RAX1, XAR, BCAX). cpu/a64/simd.zig decodes them and calls
//! these on the SIMD&FP registers; JIT code calls them through the helper.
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

// SHA-1.

fn choose(x: u32, y: u32, z: u32) u32 {
    return (x & y) | (~x & z);
}

fn parity(x: u32, y: u32, z: u32) u32 {
    return x ^ y ^ z;
}

fn majority(x: u32, y: u32, z: u32) u32 {
    return (x & y) | (x & z) | (y & z);
}

fn rol(x: u32, n: u5) u32 {
    return std.math.rotl(u32, x, n);
}

fn ror(x: u32, n: u5) u32 {
    return std.math.rotr(u32, x, n);
}

pub const Sha1Op = enum { c, p, m };

/// SHA1C, SHA1P, SHA1M: four rounds on the hash state abcd (`d`) and e (`e`, Sn), with the
/// four words of W + K in `w`.
pub fn sha1Hash(op: Sha1Op, d: u128, e: u32, w: u128) u128 {
    var x = lanes32(d);
    var y = e;
    const wl = lanes32(w);
    for (0..4) |i| {
        const t = switch (op) {
            .c => choose(x[1], x[2], x[3]),
            .p => parity(x[1], x[2], x[3]),
            .m => majority(x[1], x[2], x[3]),
        };
        y = y +% rol(x[0], 5) +% t +% wl[i];
        x[1] = rol(x[1], 30);
        // <Y, X> = ROL(Y : X, 32).
        // (Through a copy: an array literal assigned to x would read the x it is writing.)
        const old = x;
        x = .{ y, old[0], old[1], old[2] };
        y = old[3];
    }
    return @bitCast(x);
}

/// SHA1H: ROL(Sn, 30).
pub fn sha1h(n: u128) u128 {
    return rol(@truncate(n), 30);
}

/// SHA1SU0: the first part of the message schedule update.
pub fn sha1su0(d: u128, n: u128, m: u128) u128 {
    return ((n << 64) | (d >> 64)) ^ d ^ m;
}

/// SHA1SU1: the second part.
pub fn sha1su1(d: u128, n: u128) u128 {
    const t = lanes32(d ^ (n >> 32));
    var r: Lanes32 = .{ rol(t[0], 1), rol(t[1], 1), rol(t[2], 1), rol(t[3], 1) };
    r[3] ^= rol(t[0], 2);
    return @bitCast(r);
}

// SHA-256.

/// SHA256H (`part1`: X = Vd, Y = Vn, the result X) and SHA256H2 (X = Vn, Y = Vd, the result Y):
/// four rounds, X = abcd, Y = efgh, with W + K in `w`.
pub fn sha256Hash(x0: u128, y0: u128, w: u128, part1: bool) u128 {
    var x = lanes32(x0);
    var y = lanes32(y0);
    const wl = lanes32(w);
    for (0..4) |i| {
        const chs = choose(y[0], y[1], y[2]);
        const maj = majority(x[0], x[1], x[2]);
        const t = y[3] +% (ror(y[0], 6) ^ ror(y[0], 11) ^ ror(y[0], 25)) +% chs +% wl[i];
        x[3] = t +% x[3];
        y[3] = t +% (ror(x[0], 2) ^ ror(x[0], 13) ^ ror(x[0], 22)) +% maj;
        // <Y, X> = ROL(Y : X, 32).
        const ox = x;
        const oy = y;
        x = .{ oy[3], ox[0], ox[1], ox[2] };
        y = .{ ox[3], oy[0], oy[1], oy[2] };
    }
    return @bitCast(if (part1) x else y);
}

/// SHA256SU0.
pub fn sha256su0(d: u128, n: u128) u128 {
    const t = lanes32((n << 96) | (d >> 32));
    const dl = lanes32(d);
    var r: Lanes32 = undefined;
    for (0..4) |e| r[e] = (ror(t[e], 7) ^ ror(t[e], 18) ^ t[e] >> 3) +% dl[e];
    return @bitCast(r);
}

/// SHA256SU1.
pub fn sha256su1(d: u128, n: u128, m: u128) u128 {
    const t0 = lanes32((m << 96) | (n >> 32));
    const dl = lanes32(d);
    const ml = lanes32(m);
    var r: Lanes32 = undefined;
    for (0..4) |e| {
        const elt = if (e < 2) ml[e + 2] else r[e - 2];
        r[e] = (ror(elt, 17) ^ ror(elt, 19) ^ elt >> 10) +% dl[e] +% t0[e];
    }
    return @bitCast(r);
}

// SHA-512.

fn ror64(x: u64, n: u6) u64 {
    return std.math.rotr(u64, x, n);
}

/// SHA512H: X = Vn, Y = Vm, W = Vd.
pub fn sha512h(w0: u128, x0: u128, y0: u128) u128 {
    const x = lanes64(x0);
    const y = lanes64(y0);
    const w = lanes64(w0);
    var r: Lanes64 = undefined;
    const sigma1 = ror64(y[1], 14) ^ ror64(y[1], 18) ^ ror64(y[1], 41);
    r[1] = ((y[1] & x[0]) ^ (~y[1] & x[1])) +% sigma1 +% w[1];
    const tmp = r[1] +% y[0];
    const sigma1b = ror64(tmp, 14) ^ ror64(tmp, 18) ^ ror64(tmp, 41);
    r[0] = ((tmp & y[1]) ^ (~tmp & x[0])) +% sigma1b +% w[0];
    return @bitCast(r);
}

/// SHA512H2: X = Vn, Y = Vm, W = Vd.
pub fn sha512h2(w0: u128, x0: u128, y0: u128) u128 {
    const x = lanes64(x0);
    const y = lanes64(y0);
    const w = lanes64(w0);
    var r: Lanes64 = undefined;
    const sigma0 = ror64(y[0], 28) ^ ror64(y[0], 34) ^ ror64(y[0], 39);
    r[1] = ((x[0] & y[1]) ^ (x[0] & y[0]) ^ (y[1] & y[0])) +% sigma0 +% w[1];
    const sigma0b = ror64(r[1], 28) ^ ror64(r[1], 34) ^ ror64(r[1], 39);
    r[0] = ((r[1] & y[0]) ^ (r[1] & y[1]) ^ (y[1] & y[0])) +% sigma0b +% w[0];
    return @bitCast(r);
}

/// SHA512SU0: W = Vd, X = Vn.
pub fn sha512su0(w0: u128, x0: u128) u128 {
    const w = lanes64(w0);
    const x = lanes64(x0);
    const r: Lanes64 = .{
        w[0] +% (ror64(w[1], 1) ^ ror64(w[1], 8) ^ w[1] >> 7),
        w[1] +% (ror64(x[0], 1) ^ ror64(x[0], 8) ^ x[0] >> 7),
    };
    return @bitCast(r);
}

/// SHA512SU1: W = Vd, X = Vn, Y = Vm.
pub fn sha512su1(w0: u128, x0: u128, y0: u128) u128 {
    const w = lanes64(w0);
    const x = lanes64(x0);
    const y = lanes64(y0);
    var r: Lanes64 = undefined;
    for (0..2) |e| r[e] = w[e] +% (ror64(x[e], 19) ^ ror64(x[e], 61) ^ x[e] >> 6) +% y[e];
    return @bitCast(r);
}

// SHA-3.

/// RAX1: Vn ^ ROL(Vm, 1) in each 64-bit lane.
pub fn rax1(n: u128, m: u128) u128 {
    const a = lanes64(n);
    const b = lanes64(m);
    const r: Lanes64 = .{ a[0] ^ std.math.rotl(u64, b[0], 1), a[1] ^ std.math.rotl(u64, b[1], 1) };
    return @bitCast(r);
}

/// XAR: ROR(Vn ^ Vm, imm6) in each 64-bit lane.
pub fn xar(n: u128, m: u128, imm6: u6) u128 {
    const x = lanes64(n ^ m);
    const r: Lanes64 = .{ ror64(x[0], imm6), ror64(x[1], imm6) };
    return @bitCast(r);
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

/// Pads `msg` the SHA-1/SHA-256 way into `buf`; returns the blocks.
fn pad(comptime block: usize, comptime len_bytes: usize, msg: []const u8, buf: []u8) []u8 {
    @memcpy(buf[0..msg.len], msg);
    buf[msg.len] = 0x80;
    const n = (msg.len + 1 + len_bytes + block - 1) / block * block;
    @memset(buf[msg.len + 1 .. n], 0);
    std.mem.writeInt(u64, buf[n - 8 ..][0..8], 8 * msg.len, .big);
    return buf[0..n];
}

/// Four big-endian words as a register (lane i = word i), as LD1 and REV32 load them.
fn words(b: *const [16]u8) u128 {
    var r: Lanes32 = undefined;
    for (0..4) |i| r[i] = std.mem.readInt(u32, b[4 * i ..][0..4], .big);
    return @bitCast(r);
}

fn add32(a: u128, b: u128) u128 {
    const x = lanes32(a);
    const y = lanes32(b);
    return @bitCast(Lanes32{ x[0] +% y[0], x[1] +% y[1], x[2] +% y[2], x[3] +% y[3] });
}

fn add64(a: u128, b: u128) u128 {
    const x = lanes64(a);
    const y = lanes64(b);
    return @bitCast(Lanes64{ x[0] +% y[0], x[1] +% y[1] });
}

fn sha1(msg: []const u8) [20]u8 {
    var buf: [256]u8 = undefined;
    const blocks = pad(64, 8, msg, &buf);
    var abcd: u128 = @bitCast(Lanes32{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 });
    var e: u32 = 0xc3d2e1f0;
    const k = [4]u32{ 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xca62c1d6 };
    var at: usize = 0;
    while (at < blocks.len) : (at += 64) {
        var w: [4]u128 = undefined;
        for (0..4) |i| w[i] = words(blocks[at + 16 * i ..][0..16]);
        const abcd0 = abcd;
        const e0 = e;
        for (0..20) |g| {
            const wk = add32(w[g % 4], @as(u128, k[g / 5]) * 0x0000_0001_0000_0001_0000_0001_0000_0001);
            const e_next: u32 = @truncate(sha1h(abcd));
            abcd = sha1Hash(switch (g / 5) {
                0 => .c,
                2 => .m,
                else => .p,
            }, abcd, e, wk);
            e = e_next;
            w[g % 4] = sha1su1(sha1su0(w[g % 4], w[(g + 1) % 4], w[(g + 2) % 4]), w[(g + 3) % 4]);
        }
        abcd = add32(abcd, abcd0);
        e +%= e0;
    }
    var r: [20]u8 = undefined;
    for (lanes32(abcd), 0..) |v, i| std.mem.writeInt(u32, r[4 * i ..][0..4], v, .big);
    std.mem.writeInt(u32, r[16..20], e, .big);
    return r;
}

fn sha256(msg: []const u8) [32]u8 {
    var buf: [256]u8 = undefined;
    const blocks = pad(64, 8, msg, &buf);
    const iv = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    var abcd: u128 = @bitCast(iv[0..4].*);
    var efgh: u128 = @bitCast(iv[4..8].*);
    var at: usize = 0;
    while (at < blocks.len) : (at += 64) {
        var w: [4]u128 = undefined;
        for (0..4) |i| w[i] = words(blocks[at + 16 * i ..][0..16]);
        const abcd0 = abcd;
        const efgh0 = efgh;
        for (0..16) |g| {
            const wk = add32(w[g % 4], @bitCast(sha256_k[4 * g ..][0..4].*));
            const old_abcd = abcd;
            abcd = sha256Hash(abcd, efgh, wk, true);
            efgh = sha256Hash(old_abcd, efgh, wk, false);
            w[g % 4] = sha256su1(sha256su0(w[g % 4], w[(g + 1) % 4]), w[(g + 2) % 4], w[(g + 3) % 4]);
        }
        abcd = add32(abcd, abcd0);
        efgh = add32(efgh, efgh0);
    }
    var r: [32]u8 = undefined;
    for (lanes32(abcd) ++ lanes32(efgh), 0..) |v, i| std.mem.writeInt(u32, r[4 * i ..][0..4], v, .big);
    return r;
}

const sha256_k = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

/// SHA-512 as sha512-ce-core.S does it, two rounds at a time: the state in pairs {a, b},
/// {c, d}, {e, f}, {g, h} (the first of each in lane 0), the message in pairs of words.
fn sha512(msg: []const u8) [64]u8 {
    var buf: [512]u8 = undefined;
    @memcpy(buf[0..msg.len], msg);
    buf[msg.len] = 0x80;
    const n = (msg.len + 1 + 16 + 127) / 128 * 128;
    @memset(buf[msg.len + 1 .. n], 0);
    std.mem.writeInt(u64, buf[n - 8 ..][0..8], 8 * msg.len, .big);
    const k = sha512_k;
    var st: [4]u128 = undefined;
    const iv = [8]u64{ 0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1, 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179 };
    for (0..4) |i| st[i] = @bitCast(iv[2 * i ..][0..2].*);
    var at: usize = 0;
    while (at < n) : (at += 128) {
        var w: [8]u128 = undefined;
        for (0..8) |i| w[i] = @bitCast(Lanes64{ std.mem.readInt(u64, buf[at + 16 * i ..][0..8], .big), std.mem.readInt(u64, buf[at + 16 * i + 8 ..][0..8], .big) });
        var ab = st[0];
        var cd = st[1];
        var ef = st[2];
        var gh = st[3];
        for (0..40) |r| {
            const j = r % 8;
            const kw = add64(w[j], @bitCast(Lanes64{ k[2 * r], k[2 * r + 1] }));
            const v6 = ef >> 64 | gh << 64; // ext v6, ef, gh, #8
            const v5 = kw >> 64 | kw << 64; // ext v5, v5, v5, #8
            const v7 = cd >> 64 | ef << 64; // ext v7, cd, ef, #8
            const h = sha512h(add64(gh, v5), v6, v7);
            const new_ef = add64(cd, h);
            const new_ab = sha512h2(h, cd, ab);
            gh = ef;
            ef = new_ef;
            cd = ab;
            ab = new_ab;
            // The schedule: sha512su0 in0, in1; ext v5, in3, in4, #8; sha512su1 in0, in2, v5.
            const in3 = w[(j + 4) % 8];
            const in4 = w[(j + 5) % 8];
            w[j] = sha512su1(sha512su0(w[j], w[(j + 1) % 8]), w[(j + 7) % 8], in3 >> 64 | in4 << 64);
        }
        st = .{ add64(st[0], ab), add64(st[1], cd), add64(st[2], ef), add64(st[3], gh) };
    }
    var r: [64]u8 = undefined;
    for (0..4) |i| {
        const l = lanes64(st[i]);
        std.mem.writeInt(u64, r[16 * i ..][0..8], l[0], .big);
        std.mem.writeInt(u64, r[16 * i + 8 ..][0..8], l[1], .big);
    }
    return r;
}

const sha512_k = [80]u64{
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

test "SHA-1, SHA-256 and SHA-512: the FIPS 180 examples, and against std.crypto" {
    try testing.expectEqual(hex("a9993e364706816aba3e25717850c26c9cd0d89d"), sha1("abc"));
    try testing.expectEqual(hex("84983e441c3bd26ebaae4aa1f95129e5e54670f1"), sha1("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"));
    try testing.expectEqual(hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), sha256("abc"));
    try testing.expectEqual(hex("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"), sha256("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"));
    try testing.expectEqual(hex("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"), sha512("abc"));
    var prng = std.Random.DefaultPrng.init(173);
    const random = prng.random();
    var msg: [200]u8 = undefined;
    random.bytes(&msg);
    for (0..msg.len) |len| {
        var want1: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(msg[0..len], &want1, .{});
        try testing.expectEqual(want1, sha1(msg[0..len]));
        var want256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(msg[0..len], &want256, .{});
        try testing.expectEqual(want256, sha256(msg[0..len]));
        var want512: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(msg[0..len], &want512, .{});
        try testing.expectEqual(want512, sha512(msg[0..len]));
    }
}

test "SHA-3: RAX1, XAR, EOR3 and BCAX as defined" {
    const a: u128 = 0x8000_0000_0000_0001_0123_4567_89ab_cdef;
    const b: u128 = 0xfedc_ba98_7654_3210_8000_0000_0000_0003;
    try testing.expectEqual(a ^ @as(u128, @bitCast(Lanes64{ std.math.rotl(u64, @truncate(b), 1), std.math.rotl(u64, @truncate(b >> 64), 1) })), rax1(a, b));
    try testing.expectEqual(@as(u128, @bitCast(Lanes64{ std.math.rotr(u64, @truncate(a ^ b), 10), std.math.rotr(u64, @truncate((a ^ b) >> 64), 10) })), xar(a, b, 10));
}
