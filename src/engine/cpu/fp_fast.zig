//! The fast path of cpu/fp.zig: single and double precision arithmetic and conversions with the
//! host's floats, for the engine's helper that JIT code calls (`Env.fast`). The interpreter, the
//! reference of check mode, never takes it.
//!
//! It applies when FPCR selects round to nearest (ties to even) without flush to zero: then the
//! host's IEEE operations round exactly like the Arm ARM's FPRound, and denormal operands are
//! plain values. Each function gives the result and raises FPSR's flags exactly as fp.zig would,
//! or returns null and leaves both alone (fp.zig then does it in software):
//! - NaN and infinite operands or results, division by zero, invalid operations, overflow, and
//!   results too close to the denormal range (where tininess and UFC need fp.zig's rounding)
//!   fall back. So do operands outside the ranges where the exactness tests below are exact.
//! - Inexact (IXC) is detected exactly:
//!   - sums: with s = a + b rounded, s - a is exact when |a| >= |b| (Fast2Sum), so the sum is
//!     exact iff s - a == b and s - b == a;
//!   - single precision products, quotients and square roots: the product of two 24-bit
//!     mantissas is exact in double precision, so a * b, q * b == a and r * r == a are checked
//!     there;
//!   - double precision: Dekker's product (Veltkamp's split) gives a * b as p + e exactly, so
//!     q * b == a and r * r == a are p == a and e == 0;
//!   - single precision multiply-add: the exact product plus the addend, in double precision
//!     with its rounding error (TwoSum), rounded to single precision; a double rounding can only
//!     go wrong on a single precision tie, which falls back;
//!   - double precision multiply-add: the host's correctly rounded fma, exact iff the result
//!     minus the addend (exactly, TwoSum) is the exact product (Dekker);
//!   - conversions: back to the source format and compared.

const std = @import("std");
const fp = @import("fp.zig");

/// Whether the fast path may be used under `fpcr`: RMode = round to nearest, FZ = 0. (DN and
/// AHP don't matter: NaN results and half precision always fall back.)
pub fn applies(fpcr: u64) bool {
    return fpcr & (fp.fpcr_fz | 3 << fp.fpcr_rmode_shift) == 0;
}

fn Float(comptime T: type) type {
    return switch (T) {
        u32 => f32,
        u64 => f64,
        else => @compileError("single or double precision only"),
    };
}

fn toFloat(comptime T: type, x: T) Float(T) {
    return @bitCast(x);
}

fn toBits(comptime T: type, x: Float(T)) T {
    return @bitCast(x);
}

/// The smallest normal number of `F`.
fn minNormal(comptime F: type) F {
    return std.math.floatMin(F);
}

fn isFinite(x: anytype) bool {
    return @abs(x) <= std.math.floatMax(@TypeOf(x));
}

/// Whether a non-zero rounded result is beyond the tiny range: then the exact value wasn't tiny
/// before rounding either (rounding is monotonic and the smallest normal is representable).
fn notTiny(r: anytype) bool {
    return @abs(r) > minNormal(@TypeOf(r));
}

fn inexact(env: *fp.Env, is_inexact: bool) void {
    if (is_inexact) env.flags |= fp.ixc;
}

/// Dekker's exact product: a * b = p + e, if |a|, |b| <= 2^990 and |p| >= 2^-960 (or a or b is
/// zero).
const Product = struct { p: f64, e: f64 };

fn twoProduct(a: f64, b: f64) Product {
    const p = a * b;
    const ah, const al = split(a);
    const bh, const bl = split(b);
    const e = al * bl - (((p - ah * bh) - al * bh) - ah * bl);
    return .{ .p = p, .e = e };
}

/// Veltkamp's split: x = hi + lo with 26 significant bits each, exactly.
fn split(x: f64) struct { f64, f64 } {
    const c = 134217729.0 * x; // 2^27 + 1
    const hi = c - (c - x);
    return .{ hi, x - hi };
}

/// The range of operands and products where `twoProduct` is exact.
fn productOperand(x: f64) bool {
    return @abs(x) <= 0x1p990;
}

fn productResult(p: f64) bool {
    return @abs(p) >= 0x1p-960 and @abs(p) <= 0x1p1020;
}

pub fn add(comptime T: type, a: T, b: T, env: *fp.Env) ?T {
    const x = toFloat(T, a);
    const y = toFloat(T, b);
    const s = x + y;
    // Infinite operands give infinite (or NaN) sums: those fall back too.
    if (!isFinite(s)) return null;
    // Tiny sums are exact: no UFC.
    inexact(env, s - x != y or s - y != x);
    return toBits(T, s);
}

pub fn mul(comptime T: type, a: T, b: T, env: *fp.Env) ?T {
    const x = toFloat(T, a);
    const y = toFloat(T, b);
    const r = x * y;
    if (!isFinite(r)) return null;
    if (x == 0 or y == 0) return toBits(T, r); // exact, with the sign of the product
    if (!notTiny(r)) return null;
    if (T == u32) {
        inexact(env, @as(f64, r) != @as(f64, x) * @as(f64, y));
    } else {
        if (!productOperand(x) or !productOperand(y) or !productResult(r)) return null;
        inexact(env, twoProduct(x, y).e != 0);
    }
    return toBits(T, r);
}

pub fn div(comptime T: type, a: T, b: T, env: *fp.Env) ?T {
    const x = toFloat(T, a);
    const y = toFloat(T, b);
    if (y == 0 or !isFinite(y) or !isFinite(x)) return null;
    const q = x / y;
    if (x == 0) return toBits(T, q); // ±0, exact
    if (!isFinite(q) or !notTiny(q)) return null;
    if (T == u32) {
        inexact(env, @as(f64, q) * @as(f64, y) != @as(f64, x));
    } else {
        if (!productOperand(q) or !productOperand(y) or !productResult(x)) return null;
        const pr = twoProduct(q, y);
        inexact(env, pr.p != x or pr.e != 0);
    }
    return toBits(T, q);
}

pub fn sqrt(comptime T: type, a: T, env: *fp.Env) ?T {
    const x = toFloat(T, a);
    if (x == 0) return a; // ±0
    if (!(x > 0) or !isFinite(x)) return null;
    const r = @sqrt(x);
    if (T == u32) {
        inexact(env, @as(f64, r) * @as(f64, r) != @as(f64, x));
    } else {
        if (!productResult(x)) return null;
        const pr = twoProduct(r, r);
        inexact(env, pr.p != x or pr.e != 0);
    }
    return toBits(T, r);
}

/// `addend + a * b`, rounded once.
pub fn mulAdd(comptime T: type, addend: T, a: T, b: T, env: *fp.Env) ?T {
    const z = toFloat(T, addend);
    const x = toFloat(T, a);
    const y = toFloat(T, b);
    if (!isFinite(x) or !isFinite(y) or !isFinite(z)) return null;
    if (T == u32) {
        const p = @as(f64, x) * @as(f64, y); // exact
        const s = p + @as(f64, z);
        const e = twoSumError(p, @as(f64, z), s);
        const r: f32 = @floatCast(s);
        if (!isFinite(r)) return null;
        if (r == 0 and (s != 0 or e != 0)) return null;
        if (r != 0 and !notTiny(r)) return null;
        // On a single precision tie, the double rounding may have gone the wrong way.
        if (e != 0 and @as(u64, @bitCast(s)) & 0x1fff_ffff == 0x1000_0000) return null;
        inexact(env, e != 0 or @as(f64, r) != s);
        return toBits(T, r);
    } else {
        if (!productOperand(x) or !productOperand(y)) return null;
        const exact_zero = x == 0 or y == 0;
        const p = x * y;
        if (!exact_zero and !productResult(p)) return null;
        const r = @mulAdd(f64, x, y, z);
        if (!isFinite(r)) return null;
        if (r == 0 or !notTiny(r)) {
            // Exact zeros (with IEEE's signs, which are Arm's): the product and addend cancel
            // or are both zero.
            if (r == 0 and exact_zero and z == 0) return toBits(T, r);
            return null;
        }
        if (exact_zero) return toBits(T, r); // r = z, exact
        // r - z exactly (d + de), against the exact product (pr.p + pr.e): both are pairs of
        // a rounded value and its error, so the values are equal iff the pairs are.
        const d = r - z;
        if (!isFinite(d)) return null;
        const de = twoSumError(r, -z, d);
        const pr = twoProduct(x, y);
        inexact(env, pr.p != d or pr.e != de);
        return toBits(T, r);
    }
}

/// The rounding error of s = a + b (Knuth's TwoSum): a + b = s + error exactly.
fn twoSumError(a: f64, b: f64, s: f64) f64 {
    const bb = s - a;
    return (a - (s - bb)) + (b - bb);
}

/// FixedToFP of a 32- or 64-bit integer, with `fbits` fraction bits.
pub fn fromFixed(comptime T: type, v: u64, is_signed: bool, bits: u8, fbits: u8, env: *fp.Env) ?T {
    const F = Float(T);
    var r: F = undefined;
    var is_inexact = false;
    if (bits == 32) {
        const w: u32 = @truncate(v);
        // Exact in double precision; single precision rounds that once.
        const d: f64 = if (is_signed) @floatFromInt(@as(i32, @bitCast(w))) else @floatFromInt(w);
        r = @floatCast(d);
        is_inexact = @as(f64, r) != d;
    } else if (is_signed) {
        const i: i64 = @bitCast(v);
        r = @floatFromInt(i);
        // -2^63 converts exactly; 2^63 is out of range (the conversion rounded up).
        is_inexact = r == 0x1p63 or @as(i64, @intFromFloat(r)) != i;
    } else {
        r = @floatFromInt(v);
        is_inexact = r == 0x1p64 or @as(u64, @intFromFloat(r)) != v;
    }
    // Scaling by a power of two is exact here: no result gets near the denormal range.
    if (fbits != 0) r *= std.math.ldexp(@as(F, 1), -@as(i32, fbits));
    inexact(env, is_inexact);
    return toBits(T, r);
}

/// FPToFixed with rounding `mode` (anything but round to odd), into a `bits`-bit integer.
/// Values out of range (saturation, IOC) fall back.
pub fn toFixed(comptime T: type, x: T, fbits: u8, unsigned: bool, bits: u8, env: *fp.Env, mode: fp.Rounding) ?u64 {
    const v = @as(f64, toFloat(T, x)) * std.math.ldexp(@as(f64, 1), fbits);
    if (!isFinite(v)) return null;
    const t = roundTo(v, mode) orelse return null;
    // The range: [-2^(bits-1), 2^(bits-1)) signed, [0, 2^bits) unsigned (-0 included).
    const top = std.math.ldexp(@as(f64, 1), if (unsigned) bits else bits - 1);
    const bottom: f64 = if (unsigned) 0 else -top;
    if (!(t >= bottom and t < top)) return null;
    inexact(env, t != v);
    const r: u64 = if (unsigned) @intFromFloat(t) else @bitCast(@as(i64, @intFromFloat(t)));
    return if (bits == 64) r else r & 0xffff_ffff;
}

/// `v` rounded to an integral value by `mode`, exactly, or null for round to odd. (No
/// `@round`: wasm has no ties-away instruction, and the library call is slow.)
fn roundTo(v: f64, mode: fp.Rounding) ?f64 {
    switch (mode) {
        .zero => return @trunc(v),
        .neg_inf => return @floor(v),
        .pos_inf => return @ceil(v),
        .odd => return null,
        .tie_even, .tie_away => {
            const t = @trunc(v);
            const f = @abs(v - t); // exact
            const odd = @trunc(t * 0.5) * 2 != t;
            if (f > 0.5 or (f == 0.5 and (mode == .tie_away or odd))) return t + std.math.copysign(@as(f64, 1), v);
            return t;
        },
    }
}

/// FPConvert between single and double precision.
pub fn convert(comptime D: type, comptime S: type, x: S, env: *fp.Env) ?D {
    const v = toFloat(S, x);
    if (!isFinite(v)) return null;
    if (D == u64) return toBits(u64, @as(f64, v)); // exact, denormals included
    const r: f32 = @floatCast(v);
    if (!isFinite(r)) return null;
    if (r == 0) {
        if (v != 0) return null; // underflow
        return toBits(u32, r);
    }
    if (!notTiny(r)) return null;
    inexact(env, @as(f64, r) != v);
    return toBits(u32, r);
}

/// FPRoundInt with rounding `mode` (raising IXC if `exact` and the value changes).
pub fn roundInt(comptime T: type, x: T, env: *fp.Env, mode: fp.Rounding, exact: bool) ?T {
    const F = Float(T);
    const v = toFloat(T, x);
    if (!isFinite(v)) return null;
    // From 2^fbits on, every value is an integer.
    if (@abs(v) >= std.math.ldexp(@as(F, 1), std.math.floatMantissaBits(F))) return x;
    const r: F = @floatCast(roundTo(@as(f64, v), mode) orelse return null); // integers below 2^fbits: exact
    // The integral value keeps the sign of the operand, also when it is zero.
    const signed_r = std.math.copysign(r, v);
    if (exact) inexact(env, signed_r != v);
    return toBits(T, signed_r);
}

// Tests: the fast path against fp.zig (which is tested against the host FPU) on random and
// constructed operands: it must give the same result and the same flags, or fall back.

const testing = std.testing;

fn slowEnv() fp.Env {
    return .{ .fpcr = 0 };
}

const Stats = struct { fast: usize = 0, total: usize = 0 };

fn expectSame(comptime T: type, got: ?T, got_env: fp.Env, want: T, want_env: fp.Env, stats: *Stats, what: []const u8, operands: anytype) !void {
    stats.total += 1;
    const r = got orelse {
        try testing.expectEqual(0, got_env.flags);
        return;
    };
    stats.fast += 1;
    if (r != want or got_env.flags != want_env.flags) {
        std.debug.print("{s} {any}: fast 0x{x} flags 0x{x}, fp.zig 0x{x} flags 0x{x}\n", .{ what, operands, r, got_env.flags, want, want_env.flags });
        return error.TestUnexpectedResult;
    }
}

/// Operands around the interesting places: exact and inexact neighbours, ties, the tiny and
/// huge ends, zeros, infinities and NaNs.
fn operand(comptime T: type, rng: std.Random) T {
    const F = Float(T);
    const fbits = std.math.floatMantissaBits(F);
    const special = [_]F{ 0, -0.0, 1, -1, 0.5, 3, 0.1, 1.0 / 3.0, minNormal(F), std.math.floatTrueMin(F), std.math.floatMax(F), std.math.inf(F), -std.math.inf(F), std.math.nan(F), 0x1p-960, 0x1p990, std.math.ldexp(@as(F, 1), fbits), std.math.ldexp(@as(F, 1), fbits) + 0.5 };
    return switch (rng.uintLessThan(u8, 10)) {
        0 => toBits(T, special[rng.uintLessThan(usize, special.len)]),
        // Small integers and halves: exact sums and products, ties in conversions.
        1 => toBits(T, @as(F, @floatFromInt(rng.intRangeAtMost(i32, -1000, 1000))) / @as(F, if (rng.boolean()) 1 else 2)),
        // Few significant bits: exact products and quotients.
        2 => toBits(T, @as(F, @floatFromInt(rng.intRangeAtMost(i32, -4096, 4096))) * std.math.ldexp(@as(F, 1), rng.intRangeAtMost(i32, -140, 140))),
        // A neighbour of a special value.
        3 => toBits(T, special[rng.uintLessThan(usize, special.len)]) +% rng.intRangeAtMost(T, 0, 2) -% 1,
        else => randomBits(T, rng),
    };
}

fn randomBits(comptime T: type, rng: std.Random) T {
    const F = Float(T);
    const ebits = @bitSizeOf(T) - 1 - std.math.floatMantissaBits(F);
    const bias = (1 << (ebits - 1)) - 1;
    const sign: T = rng.int(u1);
    const exp: T = switch (rng.uintLessThan(u8, 4)) {
        0 => rng.uintLessThan(T, 1 << ebits),
        1 => rng.uintLessThan(T, 8),
        else => @intCast(bias + rng.intRangeAtMost(i32, -60, 60)),
    };
    var frac: T = rng.int(T) & ((1 << std.math.floatMantissaBits(F)) - 1);
    if (rng.boolean()) frac &= ~@as(T, 0) << @intCast(rng.uintLessThan(u8, std.math.floatMantissaBits(F)));
    return sign << (@bitSizeOf(T) - 1) | exp << std.math.floatMantissaBits(F) | frac;
}

test "the fast path matches fp.zig" {
    var prng: std.Random.DefaultPrng = .init(0xfa57);
    const rng = prng.random();
    inline for (.{ u32, u64 }) |T| {
        var stats: Stats = .{};
        for (0..200_000) |_| {
            const a = operand(T, rng);
            const b = operand(T, rng);
            const c = operand(T, rng);
            inline for (.{ "add", "sub", "mul", "div", "sqrt", "fma" }) |name| {
                var e1 = slowEnv();
                var e2 = slowEnv();
                const got: ?T, const want: T = if (comptime std.mem.eql(u8, name, "add"))
                    .{ add(T, a, b, &e1), fp.add(T, a, b, &e2) }
                else if (comptime std.mem.eql(u8, name, "sub"))
                    .{ add(T, a, fp.neg(T, b), &e1), fp.sub(T, a, b, &e2) }
                else if (comptime std.mem.eql(u8, name, "mul"))
                    .{ mul(T, a, b, &e1), fp.mul(T, a, b, &e2) }
                else if (comptime std.mem.eql(u8, name, "div"))
                    .{ div(T, a, b, &e1), fp.div(T, a, b, &e2) }
                else if (comptime std.mem.eql(u8, name, "sqrt"))
                    .{ sqrt(T, a, &e1), fp.sqrt(T, a, &e2) }
                else
                    .{ mulAdd(T, c, a, b, &e1), fp.mulAdd(T, c, a, b, &e2) };
                try expectSame(T, got, e1, want, e2, &stats, name, .{ a, b, c });
            }
            // Conversions.
            const v = rng.int(u64) >> @intCast(rng.uintLessThan(u8, 64));
            const iv = if (rng.boolean()) v else 0 -% v;
            const fbits: u8 = if (rng.uintLessThan(u8, 4) == 0) rng.uintLessThan(u8, 33) else 0;
            inline for (.{ 32, 64 }) |bits| {
                inline for (.{ true, false }) |is_signed| {
                    var e1 = slowEnv();
                    var e2 = slowEnv();
                    try expectSame(T, fromFixed(T, iv, is_signed, bits, fbits, &e1), e1, fp.fromFixed(T, iv, is_signed, bits, fbits, &e2, .tie_even), e2, &stats, "fromFixed", .{ iv, is_signed, bits, fbits });
                    for ([_]fp.Rounding{ .tie_even, .tie_away, .pos_inf, .neg_inf, .zero }) |mode| {
                        e1 = slowEnv();
                        e2 = slowEnv();
                        try expectSame(u64, toFixed(T, a, fbits, !is_signed, bits, &e1, mode), e1, fp.toFixed(T, a, fbits, !is_signed, bits, &e2, mode), e2, &stats, "toFixed", .{ a, fbits, is_signed, bits, mode });
                    }
                }
            }
            for ([_]fp.Rounding{ .tie_even, .tie_away, .pos_inf, .neg_inf, .zero }) |mode| {
                for ([_]bool{ false, true }) |exact| {
                    var e1 = slowEnv();
                    var e2 = slowEnv();
                    try expectSame(T, roundInt(T, a, &e1, mode, exact), e1, fp.roundInt(T, a, &e2, mode, exact), e2, &stats, "roundInt", .{ a, mode, exact });
                }
            }
            const O = if (T == u32) u64 else u32;
            var e1 = slowEnv();
            var e2 = slowEnv();
            try expectSame(O, convert(O, T, a, &e1), e1, fp.convert(O, T, a, &e2, .tie_even), e2, &stats, "convert", .{a});
        }
        // Most operations take the fast path.
        try testing.expect(stats.fast * 10 > stats.total * 6);
    }
}

test "exactness at the boundaries" {
    var e: fp.Env = slowEnv();
    // 1 + 2^-24 is a tie in single precision (to even: 1), 1 + 3 * 2^-24 rounds up.
    try testing.expectEqual(0x3f80_0000, add(u32, 0x3f80_0000, 0x3380_0000, &e).?);
    try testing.expectEqual(fp.ixc, e.flags);
    e = slowEnv();
    try testing.expectEqual(0x3f80_0002, add(u32, 0x3f80_0000, 0x3440_0000, &e).?);
    try testing.expectEqual(fp.ixc, e.flags);
    // 1 + 2^-23 is exact.
    e = slowEnv();
    try testing.expectEqual(0x3f80_0001, add(u32, 0x3f80_0000, 0x3400_0000, &e).?);
    try testing.expectEqual(0, e.flags);
    // The same with the large operand second (Fast2Sum needs |a| >= |b| one way round).
    e = slowEnv();
    try testing.expectEqual(0x3f80_0000, add(u32, 0x3380_0000, 0x3f80_0000, &e).?);
    try testing.expectEqual(fp.ixc, e.flags);
    // 3 * (1/3) and the products of 53-bit mantissas.
    e = slowEnv();
    _ = mul(u64, @bitCast(@as(f64, 3)), @bitCast(@as(f64, 1.0 / 3.0)), &e).?;
    try testing.expectEqual(fp.ixc, e.flags);
    e = slowEnv();
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0x1.fffffffffffffp0 * 0.5))), mul(u64, @bitCast(@as(f64, 0x1.fffffffffffffp0)), @bitCast(@as(f64, 0.5)), &e).?);
    try testing.expectEqual(0, e.flags);
    // Exact and inexact quotients and roots.
    e = slowEnv();
    _ = div(u64, @bitCast(@as(f64, 1)), @bitCast(@as(f64, 3)), &e).?;
    try testing.expectEqual(fp.ixc, e.flags);
    e = slowEnv();
    _ = div(u64, @bitCast(@as(f64, 9)), @bitCast(@as(f64, 0.125)), &e).?;
    _ = sqrt(u64, @bitCast(@as(f64, 0x1.21p0)), &e).?;
    _ = sqrt(u32, @bitCast(@as(f32, 6.25)), &e).?;
    try testing.expectEqual(0, e.flags);
    _ = sqrt(u64, @bitCast(@as(f64, 2)), &e).?;
    try testing.expectEqual(fp.ixc, e.flags);
    // Overflow, underflow, division by zero, invalid and NaNs fall back.
    e = slowEnv();
    try testing.expectEqual(null, mul(u32, 0x7f00_0000, 0x7f00_0000, &e));
    try testing.expectEqual(null, mul(u32, 0x0080_0000, 0x3f00_0000, &e)); // a denormal result
    try testing.expectEqual(null, div(u32, 0x3f80_0000, 0, &e));
    try testing.expectEqual(null, sqrt(u32, 0xbf80_0000, &e));
    try testing.expectEqual(null, add(u32, 0x7fc0_0001, 0x3f80_0000, &e));
    try testing.expectEqual(0, e.flags);
    // A tiny sum is exact: it doesn't fall back.
    try testing.expectEqual(0x0000_0001, add(u32, 0x0080_0001, 0x8080_0000, &e).?);
    try testing.expectEqual(0, e.flags);
    // A single precision multiply-add whose double sum is a tie but not exact falls back:
    // 1 + 2^-24 * (1 + 2^-23) * (1 - 2^-23) = 1 + 2^-24 - 2^-70 rounds to the tie 1 + 2^-24 in
    // double precision.
    try testing.expectEqual(null, mulAdd(u32, 0x3f80_0000, 0x3380_0001, 0x3f7f_fffe, &e));
    try testing.expectEqual(0, e.flags);
    // The exact tie itself is fine: 1 + 2^-24 rounds to even.
    try testing.expectEqual(0x3f80_0000, mulAdd(u32, 0x3f80_0000, 0x3380_0000, 0x3f80_0000, &e).?);
    try testing.expectEqual(fp.ixc, e.flags);
    // Conversions: 2^63 - 1 isn't exact in double precision, -2^63 is.
    e = slowEnv();
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 0x1p63))), fromFixed(u64, std.math.maxInt(i64), true, 64, 0, &e).?);
    try testing.expectEqual(fp.ixc, e.flags);
    e = slowEnv();
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, -0x1p63))), fromFixed(u64, 1 << 63, true, 64, 0, &e).?);
    try testing.expectEqual(0, e.flags);
    // Ties to even and away for FCVTNS/FCVTAS, saturation falls back.
    try testing.expectEqual(2, toFixed(u64, @bitCast(@as(f64, 2.5)), 0, false, 64, &e, .tie_even).?);
    try testing.expectEqual(4, toFixed(u64, @bitCast(@as(f64, 3.5)), 0, false, 64, &e, .tie_even).?);
    try testing.expectEqual(3, toFixed(u64, @bitCast(@as(f64, 2.5)), 0, false, 64, &e, .tie_away).?);
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -3))), toFixed(u64, @bitCast(@as(f64, -2.5)), 0, false, 64, &e, .tie_away).?);
    try testing.expectEqual(null, toFixed(u64, @bitCast(@as(f64, 0x1p63)), 0, false, 64, &e, .zero));
    try testing.expectEqual(null, toFixed(u32, 0xbf80_0000, 0, true, 32, &e, .zero));
}
