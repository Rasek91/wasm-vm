//! IEEE 754 arithmetic the way the Arm ARM defines it for AArch64 (the `FPRound`, `FPUnpack`,
//! `FPProcessNaNs`, ... pseudocode), in software: wasm floats only round to nearest, raise no
//! flags and don't keep NaN payloads.
//!
//! Values are bit patterns of their format: `u16` (half precision), `u32` (single), `u64`
//! (double). Every operation takes an `Env`: FPCR (rounding mode, FZ, DN, AHP) and the
//! cumulative exception flags it raises (FPSR's IOC, DZC, OFC, UFC, IXC, IDC). As in the Arm
//! ARM:
//! - Results are exact values rounded once (multiply-add is fused).
//! - Tininess is detected before rounding; an inexact tiny result raises UFC.
//! - FZ flushes single and double denormal inputs to zero (raising IDC) and tiny results to
//!   zero (raising UFC but not IXC). FZ16 does the same for half precision, but its inputs
//!   raise nothing. The conversions between formats never flush halves.
//! - NaNs: a signaling NaN operand raises IOC and wins over quiet ones, the first operand over
//!   later ones; the result is that NaN made quiet, or the default NaN if DN is set. Invalid
//!   operations give the default NaN.
//! - AHP makes conversions to and from half precision use the alternative format (no infinities
//!   or NaNs). Half precision arithmetic ignores it.
//! - Exception traps are not implemented (FPCR's trap enables are RAZ/WI).

const std = @import("std");
const fast = @import("fp_fast.zig");

// FPCR fields.
pub const fpcr_ahp = 1 << 26;
pub const fpcr_dn = 1 << 25;
pub const fpcr_fz = 1 << 24;
pub const fpcr_rmode_shift = 22;
pub const fpcr_fz16 = 1 << 19;
/// The writable bits of FPCR: AHP, DN, FZ, RMode and FZ16.
pub const fpcr_mask = 0x07c8_0000;

// FPSR cumulative flags.
pub const ioc: u32 = 1 << 0;
pub const dzc: u32 = 1 << 1;
pub const ofc: u32 = 1 << 2;
pub const ufc: u32 = 1 << 3;
pub const ixc: u32 = 1 << 4;
pub const idc: u32 = 1 << 7;
/// Saturation (AdvSIMD saturating integer instructions).
pub const qc: u32 = 1 << 27;
/// The writable bits of FPSR: N, Z, C, V (AArch32 only, but kept), QC and the cumulative flags.
pub const fpsr_mask = 0xf800_009f;

pub const Rounding = enum(u3) {
    tie_even,
    pos_inf,
    neg_inf,
    zero,
    tie_away,
    /// Round to odd (FCVTXN): truncate and set the lowest bit if inexact.
    odd,
};

/// The FP control and the flags an operation raises.
pub const Env = struct {
    fpcr: u64,
    /// FPSR bits raised (or-ed into FPSR by the caller).
    flags: u32 = 0,
    /// Single and double precision operations may use the host's floats where that gives the
    /// same results and flags (cpu/fp_fast.zig): JIT code's helper sets it, the interpreter
    /// (check mode's reference) doesn't.
    fast: bool = false,

    /// FPCR.RMode.
    pub fn mode(e: *const Env) Rounding {
        return @enumFromInt(@as(u2, @truncate(e.fpcr >> fpcr_rmode_shift)));
    }

    /// Whether denormals of format `T` are flushed to zero.
    fn fz(e: *const Env, comptime T: type) bool {
        return e.fpcr & (if (T == u16) fpcr_fz16 else fpcr_fz) != 0;
    }

    /// Whether `fp_fast.zig` may do an operation: a single or double precision one (inline, so
    /// that nothing of it is compiled for half precision).
    inline fn useFast(e: *const Env, comptime T: type) bool {
        return T != u16 and e.fast and fast.applies(e.fpcr);
    }
};

/// The parameters of a format.
fn Format(comptime T: type) type {
    return struct {
        const bits = @bitSizeOf(T);
        const ebits = switch (bits) {
            16 => 5,
            32 => 8,
            64 => 11,
            else => @compileError("not an FP format"),
        };
        const fbits = bits - 1 - ebits;
        const bias: i32 = (1 << (ebits - 1)) - 1;
        /// The exponent of the smallest normal number.
        const emin: i32 = 1 - bias;
        const emax_field: u32 = (1 << ebits) - 1;
        const sign_bit: T = 1 << (bits - 1);
        const frac_mask: T = (1 << fbits) - 1;
        const quiet_bit: T = 1 << (fbits - 1);
        const inf: T = @as(T, emax_field) << fbits;
        const default_nan: T = inf | quiet_bit;
        const max_normal: T = inf - 1;
    };
}

pub fn defaultNaN(comptime T: type) T {
    return Format(T).default_nan;
}

pub fn neg(comptime T: type, x: T) T {
    return x ^ Format(T).sign_bit;
}

pub fn abs(comptime T: type, x: T) T {
    return x & ~Format(T).sign_bit;
}

pub fn isNaN(comptime T: type, x: T) bool {
    const F = Format(T);
    return x & F.inf == F.inf and x & F.frac_mask != 0;
}

fn signed(comptime T: type, sign: u1, magnitude: T) T {
    return @as(T, sign) << (Format(T).bits - 1) | magnitude;
}

pub const Kind = enum { zero, normal, inf, qnan, snan };

/// An unpacked operand: zero, infinity, a NaN, or the finite non-zero value `mant * 2^exp`
/// (`normal`, denormals included).
const Num = struct {
    kind: Kind,
    sign: u1,
    exp: i32 = 0,
    mant: u64 = 0,

    fn isNaN(n: Num) bool {
        return n.kind == .qnan or n.kind == .snan;
    }
};

/// FPUnpack: flushes denormals to zero if FZ (raising IDC) or, half precision, FZ16.
fn unpack(comptime T: type, x: T, env: *Env) Num {
    return unpackAs(T, x, env, false);
}

/// FPUnpack, or with `cv` FPUnpackCV, for the conversions between formats: a half is never
/// flushed, and in the alternative format if AHP.
fn unpackAs(comptime T: type, x: T, env: *Env, comptime cv: bool) Num {
    const F = Format(T);
    const sign: u1 = @intCast(x >> (F.bits - 1));
    const e: u32 = @intCast((x >> F.fbits) & F.emax_field);
    const f: u64 = x & F.frac_mask;
    if (e == 0) {
        if (f == 0) return .{ .kind = .zero, .sign = sign };
        if (env.fz(T) and !(cv and T == u16)) {
            if (T != u16) env.flags |= idc;
            return .{ .kind = .zero, .sign = sign };
        }
        return .{ .kind = .normal, .sign = sign, .exp = F.emin - F.fbits, .mant = f };
    }
    if (e == F.emax_field and !(cv and T == u16 and env.fpcr & fpcr_ahp != 0)) {
        if (f == 0) return .{ .kind = .inf, .sign = sign };
        return .{ .kind = if (x & F.quiet_bit != 0) .qnan else .snan, .sign = sign };
    }
    return .{ .kind = .normal, .sign = sign, .exp = @as(i32, @intCast(e)) - F.bias - F.fbits, .mant = f | @as(u64, 1) << F.fbits };
}

/// The operand as it takes part in the operation: flushed denormals are zeros.
fn effective(comptime T: type, x: T, n: Num) T {
    return if (n.kind == .zero) signed(T, n.sign, 0) else x;
}

/// FPProcessNaN: quiets a signaling NaN (raising IOC); the default NaN if DN.
fn processNaN(comptime T: type, x: T, n: Num, env: *Env) T {
    var r = x;
    if (n.kind == .snan) {
        env.flags |= ioc;
        r |= Format(T).quiet_bit;
    }
    if (env.fpcr & fpcr_dn != 0) r = Format(T).default_nan;
    return r;
}

/// FPProcessNaNs: the NaN result of a two-operand operation, if an operand is a NaN.
fn processNaNs(comptime T: type, a: T, x: Num, b: T, y: Num, env: *Env) ?T {
    if (x.kind == .snan) return processNaN(T, a, x, env);
    if (y.kind == .snan) return processNaN(T, b, y, env);
    if (x.kind == .qnan) return processNaN(T, a, x, env);
    if (y.kind == .qnan) return processNaN(T, b, y, env);
    return null;
}

fn processNaNs3(comptime T: type, a: T, x: Num, b: T, y: Num, c: T, z: Num, env: *Env) ?T {
    if (x.kind == .snan) return processNaN(T, a, x, env);
    if (y.kind == .snan) return processNaN(T, b, y, env);
    if (z.kind == .snan) return processNaN(T, c, z, env);
    if (x.kind == .qnan) return processNaN(T, a, x, env);
    if (y.kind == .qnan) return processNaN(T, b, y, env);
    if (z.kind == .qnan) return processNaN(T, c, z, env);
    return null;
}

fn invalid(comptime T: type, env: *Env) T {
    env.flags |= ioc;
    return Format(T).default_nan;
}

fn zero(comptime T: type, sign: u1) T {
    return signed(T, sign, 0);
}

fn infinity(comptime T: type, sign: u1) T {
    return signed(T, sign, Format(T).inf);
}

/// The sign of an exact zero sum of non-zero values: -0 only when rounding toward -infinity.
fn zeroSum(comptime T: type, env: *const Env) T {
    return zero(T, @intFromBool(env.mode() == .neg_inf));
}

/// FPRound: rounds the non-zero value `mant * 2^exp` (plus something between 0 and 1 units of
/// `mant`'s last place if `sticky`) to `T`.
fn round(comptime T: type, sign: u1, exp_in: i32, mant_in: u128, sticky_in: bool, env: *Env, mode: Rounding) T {
    return roundAs(T, sign, exp_in, mant_in, sticky_in, env, mode, false);
}

/// FPRound, or with `cv` FPRoundCV, for the conversions between formats (see `unpackAs`).
fn roundAs(comptime T: type, sign: u1, exp_in: i32, mant_in: u128, sticky_in: bool, env: *Env, mode: Rounding, comptime cv: bool) T {
    const F = Format(T);
    std.debug.assert(mant_in != 0);
    var exp = exp_in;
    var mant = mant_in;
    if (sticky_in) {
        // Room below the rounding position, so the sticky part can't reach the round bit.
        const lz = @clz(mant);
        if (lz > 1) {
            mant <<= @intCast(lz - 1);
            exp -= @intCast(lz - 1);
        }
    }
    const top: i32 = 127 - @as(i32, @clz(mant));
    // The value is in [2^e, 2^(e+1)).
    const e = exp + top;
    if (env.fz(T) and !(cv and T == u16) and e < F.emin) {
        env.flags |= ufc;
        return zero(T, sign);
    }
    const tiny = e < F.emin;
    // The exponent of the result's last place.
    var q = @max(e, F.emin) - F.fbits;
    const shift = q - exp;
    var s: u64 = undefined;
    var round_bit = false;
    var sticky = sticky_in;
    if (shift <= 0) {
        s = @intCast(mant << @intCast(-shift));
    } else if (shift > 128) {
        s = 0;
        sticky = true;
    } else {
        const k: u8 = @intCast(shift);
        s = if (k == 128) 0 else @intCast(mant >> @intCast(k));
        round_bit = mant >> @intCast(k - 1) & 1 != 0;
        sticky = sticky or mant & ((@as(u128, 1) << @intCast(k - 1)) - 1) != 0;
    }
    const inexact = round_bit or sticky;
    const up = switch (mode) {
        .tie_even => round_bit and (sticky or s & 1 != 0),
        .tie_away => round_bit,
        .pos_inf => inexact and sign == 0,
        .neg_inf => inexact and sign == 1,
        .zero, .odd => false,
    };
    if (mode == .odd and inexact) s |= 1;
    if (up) s += 1;
    if (s >> (F.fbits + 1) != 0) {
        s >>= 1;
        q += 1;
    }
    const biased: i32 = if (s >> F.fbits != 0) q + F.fbits + F.bias else 0;
    if (cv and T == u16 and env.fpcr & fpcr_ahp != 0) {
        if (biased > F.emax_field) {
            env.flags |= ioc;
            return signed(T, sign, ~F.sign_bit);
        }
    } else if (biased >= F.emax_field) {
        env.flags |= ofc | ixc;
        const to_inf = switch (mode) {
            .tie_even, .tie_away => true,
            .pos_inf => sign == 0,
            .neg_inf => sign == 1,
            .zero, .odd => false,
        };
        return signed(T, sign, if (to_inf) F.inf else F.max_normal);
    }
    if (tiny and inexact) env.flags |= ufc;
    if (inexact) env.flags |= ixc;
    return signed(T, sign, @as(T, @intCast(biased)) << F.fbits | (@as(T, @truncate(s)) & F.frac_mask));
}

/// A finite value `mant * 2^exp`, plus less than one unit in `mant`'s last place if `sticky`.
const Exact = struct {
    sign: u1,
    exp: i32,
    mant: u128,
    sticky: bool = false,

    fn of(n: Num) Exact {
        return .{ .sign = n.sign, .exp = n.exp, .mant = if (n.kind == .zero) 0 else n.mant };
    }

    fn rounded(x: Exact, comptime T: type, env: *Env, mode: Rounding) T {
        if (x.mant == 0) return zeroSum(T, env);
        return round(T, x.sign, x.exp, x.mant, x.sticky, env, mode);
    }
};

/// The exact sum of two values with mantissas of at most 106 bits (a zero mantissa if it is
/// exactly zero).
fn addExact(x: Exact, y: Exact) Exact {
    if (x.mant == 0) return y;
    if (y.mant == 0) return x;
    const hi, const lo = if (x.exp >= y.exp) .{ x, y } else .{ y, x };
    const d = hi.exp - lo.exp;
    if (d > 140) {
        // `lo` is far below the last place of `hi`: it only decides the rounding direction.
        var m = hi.mant << 3;
        if (hi.sign != lo.sign) m -= 1;
        return .{ .sign = hi.sign, .exp = hi.exp - 3, .mant = m, .sticky = true };
    }
    const a = @as(u256, hi.mant) << @intCast(d);
    const b: u256 = lo.mant;
    var sum: u256 = undefined;
    var sign = hi.sign;
    if (hi.sign == lo.sign) {
        sum = a + b;
    } else if (a >= b) {
        sum = a - b;
    } else {
        sum = b - a;
        sign = lo.sign;
    }
    if (sum == 0) return .{ .sign = 0, .exp = 0, .mant = 0 };
    const top = 255 - @as(i32, @clz(sum));
    if (top < 127) return .{ .sign = sign, .exp = lo.exp, .mant = @intCast(sum) };
    const k: u8 = @intCast(top - 126);
    return .{
        .sign = sign,
        .exp = lo.exp + k,
        .mant = @intCast(sum >> @intCast(k)),
        .sticky = sum & ((@as(u256, 1) << @intCast(k)) - 1) != 0,
    };
}

pub fn add(comptime T: type, a: T, b: T, env: *Env) T {
    return addSub(T, a, b, false, env);
}

pub fn sub(comptime T: type, a: T, b: T, env: *Env) T {
    return addSub(T, a, b, true, env);
}

fn addSub(comptime T: type, a: T, b: T, negate: bool, env: *Env) T {
    if (env.useFast(T)) if (fast.add(T, a, if (negate) neg(T, b) else b, env)) |r| return r;
    const x = unpack(T, a, env);
    var y = unpack(T, b, env);
    if (processNaNs(T, a, x, b, y, env)) |r| return r;
    if (negate) y.sign ^= 1;
    if (x.kind == .inf and y.kind == .inf and x.sign != y.sign) return invalid(T, env);
    if (x.kind == .inf) return infinity(T, x.sign);
    if (y.kind == .inf) return infinity(T, y.sign);
    if (x.kind == .zero and y.kind == .zero and x.sign == y.sign) return zero(T, x.sign);
    return addExact(.of(x), .of(y)).rounded(T, env, env.mode());
}

pub fn mul(comptime T: type, a: T, b: T, env: *Env) T {
    return mulWith(T, a, b, false, env);
}

/// FMULX: like FMUL, but infinity times zero is 2 (with the sign of the product).
pub fn mulx(comptime T: type, a: T, b: T, env: *Env) T {
    return mulWith(T, a, b, true, env);
}

fn mulWith(comptime T: type, a: T, b: T, x_form: bool, env: *Env) T {
    // (FMULX only differs for infinity times zero, which falls back.)
    if (env.useFast(T)) if (fast.mul(T, a, b, env)) |r| return r;
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    if (processNaNs(T, a, x, b, y, env)) |r| return r;
    const sign = x.sign ^ y.sign;
    if ((x.kind == .inf and y.kind == .zero) or (x.kind == .zero and y.kind == .inf)) {
        if (x_form) return signed(T, sign, two(T));
        return invalid(T, env);
    }
    if (x.kind == .inf or y.kind == .inf) return infinity(T, sign);
    if (x.kind == .zero or y.kind == .zero) return zero(T, sign);
    return round(T, sign, x.exp + y.exp, @as(u128, x.mant) * y.mant, false, env, env.mode());
}

/// The bits of 2.0, 1.5 and 1.0.
fn two(comptime T: type) T {
    return @as(T, Format(T).bias + 1) << Format(T).fbits;
}

fn onePointFive(comptime T: type) T {
    const F = Format(T);
    return @as(T, F.bias) << F.fbits | F.quiet_bit;
}

pub fn div(comptime T: type, a: T, b: T, env: *Env) T {
    if (env.useFast(T)) if (fast.div(T, a, b, env)) |r| return r;
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    if (processNaNs(T, a, x, b, y, env)) |r| return r;
    const sign = x.sign ^ y.sign;
    if ((x.kind == .inf and y.kind == .inf) or (x.kind == .zero and y.kind == .zero)) return invalid(T, env);
    if (x.kind == .inf or y.kind == .zero) {
        if (x.kind != .inf) env.flags |= dzc;
        return infinity(T, sign);
    }
    if (x.kind == .zero or y.kind == .inf) return zero(T, sign);
    // Normalized to 64 bits each, the quotient has at least 64 bits.
    const xs: u6 = @intCast(@clz(x.mant));
    const ys: u6 = @intCast(@clz(y.mant));
    const n = @as(u128, x.mant << xs) << 64;
    const d: u128 = y.mant << ys;
    const quotient = n / d;
    const exp = (x.exp - xs) - (y.exp - ys) - 64;
    return round(T, sign, exp, quotient, n % d != 0, env, env.mode());
}

pub fn sqrt(comptime T: type, a: T, env: *Env) T {
    if (env.useFast(T)) if (fast.sqrt(T, a, env)) |r| return r;
    const x = unpack(T, a, env);
    if (x.isNaN()) return processNaN(T, a, x, env);
    if (x.kind == .zero) return zero(T, x.sign);
    if (x.sign == 1) return invalid(T, env);
    if (x.kind == .inf) return infinity(T, 0);
    // Shift the mantissa up to bit 125 or 126, leaving an even exponent.
    const top: i32 = 63 - @as(i32, @clz(x.mant));
    var s: i32 = 125 - top;
    if (@mod(x.exp - s, 2) != 0) s += 1;
    const m = @as(u128, x.mant) << @intCast(s);
    const r = isqrt(m);
    return round(T, 0, @divExact(x.exp - s, 2), r, r * r != m, env, env.mode());
}

/// floor(sqrt(m)) for m < 2^127: the host's f64 square root as the estimate (good to about
/// 2^-52), one Newton step, and a correction by one at most. A bit-by-bit square root of 128
/// bits is many times slower, and FSQRT shows up in vectorized code.
fn isqrt(m: u128) u128 {
    std.debug.assert(m >> 127 == 0);
    if (m == 0) return 0;
    var r: u128 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(m))));
    if (r != 0) r = (r + m / r) >> 1;
    while (r * r > m) r -= 1;
    while ((r + 1) * (r + 1) <= m) r += 1;
    return r;
}

test isqrt {
    var x: u128 = 0x1234_5678_9abc_def0;
    for (0..2000) |i| {
        x = x *% 0x2545_f491_4f6c_dd1d_9e37_79b9_7f4a_7c15 +% i;
        const m = x >> @intCast(1 + i % 120);
        try std.testing.expectEqual(std.math.sqrt(m), isqrt(m));
    }
    for ([_]u128{ 0, 1, 2, 3, 4, (1 << 127) - 1, 1 << 126, (1 << 126) - 1, ((1 << 63) - 1) * ((1 << 63) - 1) }) |m|
        try std.testing.expectEqual(std.math.sqrt(m), isqrt(m));
}

/// FPMulAdd: `addend + a * b`, rounded once.
pub fn mulAdd(comptime T: type, addend: T, a: T, b: T, env: *Env) T {
    if (env.useFast(T)) if (fast.mulAdd(T, addend, a, b, env)) |r| return r;
    const z = unpack(T, addend, env);
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    const inf_times_zero = (x.kind == .inf and y.kind == .zero) or (x.kind == .zero and y.kind == .inf);
    const nan = processNaNs3(T, addend, z, a, x, b, y, env);
    // A quiet NaN addend doesn't hide the invalid product.
    if (z.kind == .qnan and inf_times_zero) return invalid(T, env);
    if (nan) |r| return r;
    const sign_p = x.sign ^ y.sign;
    const inf_p = x.kind == .inf or y.kind == .inf;
    const zero_p = x.kind == .zero or y.kind == .zero;
    if (inf_times_zero or (z.kind == .inf and inf_p and z.sign != sign_p)) return invalid(T, env);
    if (z.kind == .inf) return infinity(T, z.sign);
    if (inf_p) return infinity(T, sign_p);
    if (z.kind == .zero and zero_p and z.sign == sign_p) return zero(T, z.sign);
    const product: Exact = .{ .sign = sign_p, .exp = x.exp + y.exp, .mant = if (zero_p) 0 else @as(u128, x.mant) * y.mant };
    return addExact(.of(z), product).rounded(T, env, env.mode());
}

/// FPMulAddH (FMLAL, FMLSL): `addend + a * b` in single precision, rounded once, with half
/// precision factors: `mulAdd` of the factors in single precision, which holds every half
/// exactly. Only NaN factors need more: they are processed as halves, then widened.
pub fn mulAddLong(addend: u32, a: u16, b: u16, env: *Env) u32 {
    if (!isNaN(u16, a) and !isNaN(u16, b)) return mulAdd(u32, addend, widen(a, env), widen(b, env), env);
    const z = unpack(u32, addend, env);
    const x = unpack(u16, a, env);
    const y = unpack(u16, b, env);
    if (z.kind == .snan) return processNaN(u32, addend, z, env);
    const a_first = x.kind == .snan or (x.kind == .qnan and y.kind != .snan);
    if (z.kind == .qnan and x.kind != .snan and y.kind != .snan) return processNaN(u32, addend, z, env);
    const half = if (a_first) processNaN(u16, a, x, env) else processNaN(u16, b, y, env);
    return widen(half, env);
}

/// A half (no signaling NaN) as an operand of arithmetic, in single precision: exact, and
/// nothing is raised; a denormal is zero if FZ16.
fn widen(x: u16, env: *Env) u32 {
    var plain: Env = .{ .fpcr = 0 };
    return convert(u32, u16, effective(u16, x, unpack(u16, x, env)), &plain, .tie_even);
}

/// FRECPS: 2 - a * b, fused.
pub fn recipStep(comptime T: type, a: T, b: T, env: *Env) T {
    return step(T, neg(T, a), b, false, env);
}

/// FRSQRTS: (3 - a * b) / 2, fused.
pub fn rsqrtStep(comptime T: type, a: T, b: T, env: *Env) T {
    return step(T, neg(T, a), b, true, env);
}

fn step(comptime T: type, a: T, b: T, rsqrt: bool, env: *Env) T {
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    if (processNaNs(T, a, x, b, y, env)) |r| return r;
    if ((x.kind == .inf and y.kind == .zero) or (x.kind == .zero and y.kind == .inf)) {
        return if (rsqrt) onePointFive(T) else two(T);
    }
    if (x.kind == .inf or y.kind == .inf) return infinity(T, x.sign ^ y.sign);
    const product: Exact = .{
        .sign = x.sign ^ y.sign,
        .exp = x.exp + y.exp,
        .mant = if (x.kind == .zero or y.kind == .zero) 0 else @as(u128, x.mant) * y.mant,
    };
    // 2 + product, or (3 + product) / 2 (with a 53-bit mantissa, as addExact expects of a
    // normal operand).
    var sum = addExact(.{ .sign = 0, .exp = -51, .mant = @as(u128, if (rsqrt) 3 else 2) << 51 }, product);
    if (rsqrt) sum.exp -= 1;
    return sum.rounded(T, env, env.mode());
}

pub const Order = enum { less, equal, greater, unordered };

/// The order of two non-NaN operands (after flushing).
fn order(comptime T: type, a: T, x: Num, b: T, y: Num) Order {
    const F = Format(T);
    const ma = if (x.kind == .zero) 0 else a & ~F.sign_bit;
    const mb = if (y.kind == .zero) 0 else b & ~F.sign_bit;
    if (ma == 0 and mb == 0) return .equal;
    if (x.sign != y.sign) return if (x.sign == 1) .less else .greater;
    if (ma == mb) return .equal;
    return if ((ma < mb) != (x.sign == 1)) .less else .greater;
}

/// FPCompare: the order of `a` and `b`. NaNs compare unordered and raise IOC if signaling (or
/// always, with `signal_nans`: FCMPE).
pub fn compare(comptime T: type, a: T, b: T, signal_nans: bool, env: *Env) Order {
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    if (x.isNaN() or y.isNaN()) {
        if (signal_nans or x.kind == .snan or y.kind == .snan) env.flags |= ioc;
        return .unordered;
    }
    return order(T, a, x, b, y);
}

/// NZCV (in bits 31:28) for FCMP, FCMPE and FCCMP.
pub fn nzcv(o: Order) u64 {
    return @as(u64, switch (o) {
        .less => 0b1000,
        .equal => 0b0110,
        .greater => 0b0010,
        .unordered => 0b0011,
    }) << 28;
}

/// FPCompareEQ (FCMEQ: only signaling NaNs raise IOC), FPCompareGE and FPCompareGT (FCMGE,
/// FCMGT, FACGE, FACGT: every NaN raises IOC).
pub fn compareEq(comptime T: type, a: T, b: T, env: *Env) bool {
    return compare(T, a, b, false, env) == .equal;
}

pub fn compareGe(comptime T: type, a: T, b: T, env: *Env) bool {
    const o = compare(T, a, b, true, env);
    return o == .greater or o == .equal;
}

pub fn compareGt(comptime T: type, a: T, b: T, env: *Env) bool {
    return compare(T, a, b, true, env) == .greater;
}

pub fn max(comptime T: type, a: T, b: T, env: *Env) T {
    return minMax(T, a, b, true, env);
}

pub fn min(comptime T: type, a: T, b: T, env: *Env) T {
    return minMax(T, a, b, false, env);
}

fn minMax(comptime T: type, a: T, b: T, is_max: bool, env: *Env) T {
    const x = unpack(T, a, env);
    const y = unpack(T, b, env);
    if (processNaNs(T, a, x, b, y, env)) |r| return r;
    if (x.kind == .zero and y.kind == .zero) {
        return zero(T, if (is_max) x.sign & y.sign else x.sign | y.sign);
    }
    const o = order(T, a, x, b, y);
    const first = if (is_max) o == .greater else o == .less;
    return if (first) effective(T, a, x) else effective(T, b, y);
}

/// FMAXNM, FMINNM: a quiet NaN loses against a number.
pub fn maxNum(comptime T: type, a: T, b: T, env: *Env) T {
    const x, const y = numOperands(T, a, b, infinity(T, 1), env);
    return minMax(T, x, y, true, env);
}

pub fn minNum(comptime T: type, a: T, b: T, env: *Env) T {
    const x, const y = numOperands(T, a, b, infinity(T, 0), env);
    return minMax(T, x, y, false, env);
}

fn numOperands(comptime T: type, a: T, b: T, replacement: T, env: *Env) [2]T {
    const qa = unpack(T, a, env).kind == .qnan;
    const qb = unpack(T, b, env).kind == .qnan;
    if (qa and !qb) return .{ replacement, b };
    if (!qa and qb) return .{ a, replacement };
    return .{ a, b };
}

/// FPConvert from format `S` to `D` (FCVT, FCVTL, FCVTN, FCVTXN with `.odd`).
pub fn convert(comptime D: type, comptime S: type, x: S, env: *Env, mode: Rounding) D {
    if (D != u16 and S != u16 and mode == .tie_even and env.useFast(D)) if (fast.convert(D, S, x, env)) |r| return r;
    const FD = Format(D);
    const FS = Format(S);
    const n = unpackAs(S, x, env, true);
    const alt = D == u16 and env.fpcr & fpcr_ahp != 0;
    switch (n.kind) {
        .snan, .qnan => {
            if (n.kind == .snan or alt) env.flags |= ioc;
            if (alt) return zero(D, n.sign);
            if (env.fpcr & fpcr_dn != 0) return FD.default_nan;
            const frac = x & FS.frac_mask;
            const moved: D = if (FD.fbits >= FS.fbits)
                @intCast(@as(u64, frac) << (FD.fbits - FS.fbits))
            else
                @intCast(frac >> (FS.fbits - FD.fbits));
            return signed(D, n.sign, FD.inf | FD.quiet_bit | moved);
        },
        .inf => {
            if (alt) {
                env.flags |= ioc;
                return signed(D, n.sign, ~FD.sign_bit);
            }
            return infinity(D, n.sign);
        },
        .zero => return zero(D, n.sign),
        .normal => return roundAs(D, n.sign, n.exp, n.mant, false, env, mode, true),
    }
}

/// FPToFixed: `x * 2^fbits` rounded to an integer of `bits` bits (signed or not), saturated.
/// NaNs give 0; out-of-range values and NaNs raise IOC, other inexact results IXC.
pub fn toFixed(comptime T: type, x: T, fbits: u8, unsigned: bool, bits: u8, env: *Env, mode: Rounding) u64 {
    if (env.useFast(T)) if (fast.toFixed(T, x, fbits, unsigned, bits, env, mode)) |r| return r;
    const n = unpack(T, x, env);
    const max_mag: u128 = if (unsigned) (@as(u128, 1) << @intCast(bits)) - 1 else @as(u128, 1) << @intCast(bits - 1);
    switch (n.kind) {
        .snan, .qnan => {
            env.flags |= ioc;
            return 0;
        },
        .zero => return 0,
        .inf => return saturate(n.sign, unsigned, bits, env),
        .normal => {},
    }
    const e = n.exp + fbits;
    var ip: u128 = 0;
    var round_bit = false;
    var sticky = false;
    if (e >= 0) {
        if (e > 75) return saturate(n.sign, unsigned, bits, env);
        ip = @as(u128, n.mant) << @intCast(e);
    } else if (e >= -64) {
        const k: u7 = @intCast(-e);
        const m: u128 = n.mant;
        ip = m >> k;
        round_bit = m >> (k - 1) & 1 != 0;
        sticky = m & ((@as(u128, 1) << (k - 1)) - 1) != 0;
    } else {
        sticky = true;
    }
    const inexact = round_bit or sticky;
    if (roundUp(mode, n.sign, round_bit, sticky, ip & 1 != 0)) ip += 1;
    // The magnitude limit: up to 2^(bits-1) for negative signed results.
    const limit = if (n.sign == 1) (if (unsigned) 0 else max_mag) else if (unsigned) max_mag else max_mag - 1;
    if (ip > limit) return saturate(n.sign, unsigned, bits, env);
    if (inexact) env.flags |= ixc;
    const v: u64 = @truncate(ip);
    const r = if (n.sign == 1) 0 -% v else v;
    return r & ones(bits);
}

/// `bits` ones.
fn ones(bits: u8) u64 {
    return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits);
}

/// FPToFixedJS (FJCVTZS): a double truncated to an integer and that modulo 2^32, as JavaScript's
/// ToInt32, and whether that's the operand's exact value: no NaN, -0, fraction, flushed denormal
/// or value beyond a signed 32-bit integer.
pub fn toInt32Js(x: u64, env: *Env) struct { u32, bool } {
    const n = unpack(u64, x, env);
    switch (n.kind) {
        .snan, .qnan, .inf => {
            env.flags |= ioc;
            return .{ 0, false };
        },
        .zero => return .{ 0, x == 0 },
        .normal => {},
    }
    // The magnitude's integer part modulo 2^64, and whether anything was cut off.
    const mag: u64, const inexact: bool = if (n.exp >= 0)
        .{ if (n.exp >= 32) 0 else n.mant << @intCast(n.exp), false }
    else if (n.exp > -64)
        .{ n.mant >> @intCast(-n.exp), n.mant & ones(@intCast(-n.exp)) != 0 }
    else
        .{ 0, true };
    const result: u32 = @truncate(if (n.sign == 1) 0 -% mag else mag);
    if (n.exp >= 0 or mag > @as(u64, 1 << 31) - 1 + n.sign) { // (n.mant has 53 bits if n.exp >= 0)
        env.flags |= ioc;
        return .{ result, false };
    }
    if (inexact) env.flags |= ixc;
    return .{ result, !inexact };
}

fn roundUp(mode: Rounding, sign: u1, round_bit: bool, sticky: bool, odd: bool) bool {
    return switch (mode) {
        .tie_even => round_bit and (sticky or odd),
        .tie_away => round_bit,
        .pos_inf => (round_bit or sticky) and sign == 0,
        .neg_inf => (round_bit or sticky) and sign == 1,
        .zero, .odd => false,
    };
}

fn saturate(sign: u1, unsigned: bool, bits: u8, env: *Env) u64 {
    env.flags |= ioc;
    const all = ones(bits);
    if (unsigned) return if (sign == 1) 0 else all;
    const max_s = all >> 1;
    return if (sign == 1) ~max_s & all else max_s;
}

/// FixedToFP: the integer `v` (the low `bits` bits; signed or not) divided by 2^fbits.
pub fn fromFixed(comptime T: type, v: u64, is_signed: bool, bits: u8, fbits: u8, env: *Env, mode: Rounding) T {
    if (mode == .tie_even and env.useFast(T)) if (fast.fromFixed(T, v, is_signed, bits, fbits, env)) |r| return r;
    const raw = v & ones(bits);
    var sign: u1 = 0;
    var mag = raw;
    if (is_signed and raw >> @intCast(bits - 1) & 1 != 0) {
        sign = 1;
        mag = (0 -% raw) & ones(bits);
    }
    if (mag == 0) return zero(T, 0);
    return round(T, sign, -@as(i32, fbits), mag, false, env, mode);
}

/// FPRoundInt (FRINTN, FRINTP, FRINTM, FRINTZ, FRINTA, FRINTI, and FRINTX with `exact`, which
/// raises IXC when the value changes).
pub fn roundInt(comptime T: type, x: T, env: *Env, mode: Rounding, exact: bool) T {
    if (env.useFast(T)) if (fast.roundInt(T, x, env, mode, exact)) |r| return r;
    const n = unpack(T, x, env);
    switch (n.kind) {
        .snan, .qnan => return processNaN(T, x, n, env),
        .inf => return infinity(T, n.sign),
        .zero => return zero(T, n.sign),
        .normal => {},
    }
    if (n.exp >= 0) return x;
    var ip: u64 = 0;
    var round_bit = false;
    var sticky = false;
    if (n.exp >= -63) {
        const k: u6 = @intCast(-n.exp);
        ip = n.mant >> k;
        round_bit = n.mant >> (k - 1) & 1 != 0;
        sticky = n.mant & ((@as(u64, 1) << (k - 1)) - 1) != 0;
    } else {
        sticky = true;
    }
    if (roundUp(mode, n.sign, round_bit, sticky, ip & 1 != 0)) ip += 1;
    if (exact and (round_bit or sticky)) env.flags |= ixc;
    if (ip == 0) return zero(T, n.sign);
    var scratch: Env = .{ .fpcr = 0 };
    return round(T, n.sign, 0, ip, false, &scratch, .zero);
}

/// The 8-bit reciprocal estimate of a/512 (256 <= a < 512), in [256, 512).
fn recipTable(a: u64) u64 {
    const b = (1 << 19) / (a * 2 + 1);
    return (b + 1) / 2;
}

/// The 8-bit reciprocal square root estimate of a/512 (128 <= a < 512), in [256, 512).
fn rsqrtTable(a_in: u64) u64 {
    var a = a_in;
    if (a < 256) {
        a = a * 2 + 1;
    } else {
        a = (a >> 1) << 1;
        a = (a + 1) * 2;
    }
    var b: u64 = 512;
    while (a * (b + 1) * (b + 1) < 1 << 28) b += 1;
    return (b + 1) / 2;
}

/// FRECPE.
pub fn recipEstimate(comptime T: type, x: T, env: *Env) T {
    const F = Format(T);
    const n = unpack(T, x, env);
    switch (n.kind) {
        .snan, .qnan => return processNaN(T, x, n, env),
        .inf => return zero(T, n.sign),
        .zero => {
            env.flags |= dzc;
            return infinity(T, n.sign);
        },
        .normal => {},
    }
    const mag = x & ~F.sign_bit;
    // Below 2^-(bias+1) (2^-128 for single): the reciprocal overflows.
    if (mag < (@as(T, 1) << (F.fbits - 2))) {
        env.flags |= ofc | ixc;
        const to_inf = switch (env.mode()) {
            .tie_even => true,
            .pos_inf => n.sign == 0,
            .neg_inf => n.sign == 1,
            else => false,
        };
        return signed(T, n.sign, if (to_inf) F.inf else F.max_normal);
    }
    // 2^(bias-1) (2^126 for single) and above: the reciprocal is tiny, flushed if FZ.
    if (env.fz(T) and mag >= @as(T, F.emax_field - 2) << F.fbits) {
        env.flags |= ufc;
        return zero(T, n.sign);
    }
    var frac: u64 = @as(u64, x & F.frac_mask) << (52 - F.fbits);
    var exp: i64 = @intCast((x >> F.fbits) & F.emax_field);
    if (exp == 0) {
        if (frac >> 51 & 1 == 0) {
            exp = -1;
            frac = (frac << 2) & ((1 << 52) - 1);
        } else {
            frac = (frac << 1) & ((1 << 52) - 1);
        }
    }
    const scaled = 0x100 | frac >> 44;
    var result_exp: i64 = 2 * @as(i64, F.bias) - 1 - exp;
    const estimate = recipTable(scaled);
    var rfrac: u64 = (estimate & 0xff) << 44;
    if (result_exp == 0) {
        rfrac = 1 << 51 | rfrac >> 1;
    } else if (result_exp == -1) {
        rfrac = 1 << 50 | rfrac >> 2;
        result_exp = 0;
    }
    return signed(T, n.sign, @as(T, @intCast(result_exp)) << F.fbits | @as(T, @intCast(rfrac >> (52 - F.fbits))));
}

/// FRSQRTE.
pub fn rsqrtEstimate(comptime T: type, x: T, env: *Env) T {
    const F = Format(T);
    const n = unpack(T, x, env);
    switch (n.kind) {
        .snan, .qnan => return processNaN(T, x, n, env),
        .zero => {
            env.flags |= dzc;
            return infinity(T, n.sign);
        },
        else => {},
    }
    if (n.sign == 1) return invalid(T, env);
    if (n.kind == .inf) return zero(T, 0);
    var frac: u64 = @as(u64, x & F.frac_mask) << (52 - F.fbits);
    var exp: i64 = @intCast((x >> F.fbits) & F.emax_field);
    if (exp == 0) {
        while (frac >> 51 & 1 == 0) {
            frac = (frac << 1) & ((1 << 52) - 1);
            exp -= 1;
        }
        frac = (frac << 1) & ((1 << 52) - 1);
    }
    const scaled = if (exp & 1 == 0) 0x100 | frac >> 44 else 0x80 | frac >> 45;
    const result_exp = @divFloor(3 * @as(i64, F.bias) - 1 - exp, 2);
    const estimate = rsqrtTable(scaled);
    return @as(T, @intCast(result_exp)) << F.fbits | @as(T, @intCast((estimate & 0xff) << (F.fbits - 8)));
}

/// URECPE on one 32-bit element.
pub fn unsignedRecipEstimate(x: u32) u32 {
    if (x >> 31 == 0) return std.math.maxInt(u32);
    return @intCast(recipTable(x >> 23) << 23);
}

/// URSQRTE on one 32-bit element.
pub fn unsignedRsqrtEstimate(x: u32) u32 {
    if (x >> 30 == 0) return std.math.maxInt(u32);
    return @intCast(rsqrtTable(x >> 23) << 23);
}

/// FRECPX.
pub fn recpx(comptime T: type, x: T, env: *Env) T {
    const F = Format(T);
    const n = unpack(T, x, env);
    if (n.isNaN()) return processNaN(T, x, n, env);
    const sign = x & F.sign_bit;
    if (x & F.inf == 0) return sign | @as(T, F.emax_field - 1) << F.fbits;
    return sign | (~x & F.inf);
}

// Tests: against the host's FPU for normal operands (x86-64 SSE with MXCSR for the rounding
// modes, FMA3 and F16C), and the Arm-specific parts (NaNs, FZ, flags) by hand.

const testing = std.testing;
const builtin = @import("builtin");
// The x86 inline assembly needs the LLVM backend.
const x86 = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;
const has_fma = x86 and std.Target.x86.featureSetHas(builtin.cpu.features, .fma);
const has_f16c = x86 and std.Target.x86.featureSetHas(builtin.cpu.features, .f16c);
const has_sse41 = x86 and std.Target.x86.featureSetHas(builtin.cpu.features, .sse4_1);

/// MXCSR with everything masked and the rounding mode of `mode`.
fn mxcsr(mode: Rounding) u32 {
    const rc: u32 = switch (mode) {
        .tie_even => 0,
        .neg_inf => 1,
        .pos_inf => 2,
        .zero => 3,
        else => unreachable,
    };
    return 0x1f80 | rc << 13;
}

/// x86 MXCSR flags as FPSR flags (IE, ZE, OE, UE, PE).
fn x86Flags(csr: u32) u32 {
    var f: u32 = 0;
    if (csr & 1 != 0) f |= ioc;
    if (csr & 4 != 0) f |= dzc;
    if (csr & 8 != 0) f |= ofc;
    if (csr & 16 != 0) f |= ufc;
    if (csr & 32 != 0) f |= ixc;
    return f;
}

const HostOp = enum { add, sub, mul, div, sqrt, fma };

fn hostOp(comptime T: type, comptime op: HostOp, a: T, b: T, c: T, mode: Rounding) struct { T, u32 } {
    const F = if (T == u32) f32 else f64;
    const s = if (T == u32) "s" else "d";
    var x: F = @bitCast(a);
    const y: F = @bitCast(b);
    var z: F = @bitCast(c);
    var csr: u32 = mxcsr(mode);
    switch (op) {
        .fma => asm volatile ("ldmxcsr (%[csr])\n vfmadd231s" ++ s ++ " %[y], %[x], %[z]\n stmxcsr (%[csr])"
            : [z] "+x" (z),
            : [x] "x" (x),
              [y] "x" (y),
              [csr] "r" (&csr),
            : .{ .memory = true }),
        .sqrt => asm volatile ("ldmxcsr (%[csr])\n sqrts" ++ s ++ " %[x], %[x]\n stmxcsr (%[csr])"
            : [x] "+x" (x),
            : [csr] "r" (&csr),
            : .{ .memory = true }),
        inline else => |o| asm volatile ("ldmxcsr (%[csr])\n " ++ @tagName(o) ++ "s" ++ s ++ " %[y], %[x]\n stmxcsr (%[csr])"
            : [x] "+x" (x),
            : [y] "x" (y),
              [csr] "r" (&csr),
            : .{ .memory = true }),
    }
    const r: T = @bitCast(if (op == .fma) z else x);
    return .{ r, x86Flags(csr) };
}

/// Random operands that stress the edges: tiny and huge exponents, mantissas with long runs.
fn randomOperand(comptime T: type, rng: std.Random) T {
    const F = Format(T);
    const sign: T = rng.int(u1);
    const exp: T = switch (rng.uintLessThan(u8, 8)) {
        0 => 0,
        1 => rng.uintLessThan(T, 4),
        2 => F.emax_field - 1 - rng.uintLessThan(T, 4),
        3 => @as(T, F.bias) + rng.uintLessThan(T, 4) -% 2,
        else => rng.uintLessThan(T, F.emax_field),
    };
    var frac: T = rng.int(T) & F.frac_mask;
    switch (rng.uintLessThan(u8, 4)) {
        0 => frac &= ~@as(T, 0) << @intCast(rng.uintLessThan(u8, F.fbits)),
        1 => frac |= (@as(T, 1) << @intCast(rng.uintLessThan(u8, F.fbits))) - 1,
        else => {},
    }
    return sign << (F.bits - 1) | exp << F.fbits | frac;
}

fn isTiny(comptime T: type, x: T) bool {
    const F = Format(T);
    return x & ~F.sign_bit <= @as(T, 1) << F.fbits; // denormal, zero or the smallest normal
}

fn checkAgainstHost(comptime T: type, comptime op: HostOp, rng: std.Random, n: usize) !void {
    for (0..n) |i| {
        const a = randomOperand(T, rng);
        const b = randomOperand(T, rng);
        const c = randomOperand(T, rng);
        if (isNaN(T, a) or isNaN(T, b) or isNaN(T, c)) continue;
        for ([_]Rounding{ .tie_even, .pos_inf, .neg_inf, .zero }) |mode| {
            const want, const want_flags = hostOp(T, op, a, b, c, mode);
            var env: Env = .{ .fpcr = @as(u64, @intFromEnum(mode)) << fpcr_rmode_shift };
            const got = switch (op) {
                .add => add(T, a, b, &env),
                .sub => sub(T, a, b, &env),
                .mul => mul(T, a, b, &env),
                .div => div(T, a, b, &env),
                .sqrt => sqrt(T, a, &env),
                .fma => mulAdd(T, c, a, b, &env),
            };
            // x86 returns its negative default NaN; x86 detects tininess after rounding.
            const want_bits = if (isNaN(T, want)) Format(T).default_nan else want;
            var mask: u32 = ioc | dzc | ofc | ixc | ufc;
            if (isTiny(T, got)) mask &= ~ufc;
            if (got != want_bits or env.flags & mask != want_flags & mask) {
                std.debug.print("case {d} {t} {t}: 0x{x} 0x{x} 0x{x} gave 0x{x} flags 0x{x}, host 0x{x} flags 0x{x}\n", .{
                    i, op, mode, a, b, c, got, env.flags, want_bits, want_flags,
                });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "arithmetic matches the host FPU in all rounding modes" {
    if (!x86) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rng = prng.random();
    inline for (.{ u32, u64 }) |T| {
        inline for (.{ HostOp.add, .sub, .mul, .div, .sqrt }) |op| try checkAgainstHost(T, op, rng, 20000);
        if (has_fma) try checkAgainstHost(T, .fma, rng, 20000);
    }
}

test "conversions match the host" {
    if (!x86) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(0xc0de);
    const rng = prng.random();
    for (0..20000) |_| {
        const d = randomOperand(u64, rng);
        const s = randomOperand(u32, rng);
        for ([_]Rounding{ .tie_even, .pos_inf, .neg_inf, .zero }) |mode| {
            var env: Env = .{ .fpcr = @as(u64, @intFromEnum(mode)) << fpcr_rmode_shift };
            // double to single
            var csr = mxcsr(mode);
            var x: f64 = @bitCast(d);
            var y: f32 = undefined;
            asm volatile ("ldmxcsr (%[csr])\n cvtsd2ss %[x], %[y]\n stmxcsr (%[csr])"
                : [y] "=x" (y),
                : [x] "x" (x),
                  [csr] "r" (&csr),
                : .{ .memory = true });
            if (!isNaN(u64, d)) {
                const got = convert(u32, u64, d, &env, mode);
                var mask: u32 = ioc | ofc | ixc | ufc;
                if (isTiny(u32, got)) mask &= ~ufc;
                try testing.expectEqual(@as(u32, @bitCast(y)), got);
                try testing.expectEqual(x86Flags(csr) & mask, env.flags & mask);
            }
            // single to double: exact
            env.flags = 0;
            if (!isNaN(u32, s)) {
                try testing.expectEqual(@as(u64, @bitCast(@as(f64, @as(f32, @bitCast(s))))), convert(u64, u32, s, &env, mode));
                try testing.expectEqual(0, env.flags);
            }
            // int64 to double and single
            const v = rng.int(u64) >> @intCast(rng.uintLessThan(u8, 64));
            const iv: i64 = @bitCast(if (rng.boolean()) v else 0 -% v);
            csr = mxcsr(mode);
            asm volatile ("ldmxcsr (%[csr])\n cvtsi2sdq %[v], %[x]\n stmxcsr (%[csr])"
                : [x] "=x" (x),
                : [v] "r" (iv),
                  [csr] "r" (&csr),
                : .{ .memory = true });
            env.flags = 0;
            try testing.expectEqual(@as(u64, @bitCast(x)), fromFixed(u64, @bitCast(iv), true, 64, 0, &env, mode));
            try testing.expectEqual(x86Flags(csr) & ixc, env.flags);
            csr = mxcsr(mode);
            asm volatile ("ldmxcsr (%[csr])\n cvtsi2ssq %[v], %[y]\n stmxcsr (%[csr])"
                : [y] "=x" (y),
                : [v] "r" (iv),
                  [csr] "r" (&csr),
                : .{ .memory = true });
            env.flags = 0;
            try testing.expectEqual(@as(u32, @bitCast(y)), fromFixed(u32, @bitCast(iv), true, 64, 0, &env, mode));
            // double to int64 where it fits (x86 has no saturation)
            x = @bitCast(d);
            if (!std.math.isNan(x) and @abs(x) < 9.2e18) {
                var r: i64 = undefined;
                csr = mxcsr(mode);
                asm volatile ("ldmxcsr (%[csr])\n cvtsd2si %[x], %[r]\n stmxcsr (%[csr])"
                    : [r] "=r" (r),
                    : [x] "x" (x),
                      [csr] "r" (&csr),
                    : .{ .memory = true });
                env.flags = 0;
                try testing.expectEqual(@as(u64, @bitCast(r)), toFixed(u64, d, 0, false, 64, &env, mode));
                try testing.expectEqual(x86Flags(csr) & ixc, env.flags);
            }
            // round to integral
            if (has_sse41 and !std.math.isNan(x)) {
                const imm: u8 = switch (mode) {
                    .tie_even => 0,
                    .neg_inf => 1,
                    .pos_inf => 2,
                    else => 3,
                };
                var r: f64 = x;
                csr = mxcsr(.tie_even);
                switch (imm) {
                    inline 0, 1, 2, 3 => |k| asm volatile ("ldmxcsr (%[csr])\n roundsd %[k], %[r], %[r]\n stmxcsr (%[csr])"
                        : [r] "+x" (r),
                        : [k] "i" (k),
                          [csr] "r" (&csr),
                        : .{ .memory = true }),
                    else => unreachable,
                }
                env.flags = 0;
                try testing.expectEqual(@as(u64, @bitCast(r)), roundInt(u64, d, &env, mode, true));
                try testing.expectEqual(x86Flags(csr) & ixc, env.flags);
            }
        }
        // single to half and back (round to nearest)
        if (has_f16c and !isNaN(u32, s)) {
            var h: u32 = undefined;
            const y: f32 = @bitCast(s);
            asm volatile ("vcvtps2ph $0, %[y], %[h]"
                : [h] "=x" (h),
                : [y] "x" (y),
            );
            var env: Env = .{ .fpcr = 0 };
            const got = convert(u16, u32, s, &env, .tie_even);
            try testing.expectEqual(@as(u16, @truncate(h)), got);
            var back: f32 = undefined;
            asm volatile ("vcvtph2ps %[h], %[b]"
                : [b] "=x" (back),
                : [h] "x" (@as(u32, got)),
            );
            try testing.expectEqual(@as(u32, @bitCast(back)), convert(u32, u16, got, &env, .tie_even));
        }
    }
}

test "NaN propagation and the default NaN" {
    var env: Env = .{ .fpcr = 0 };
    const qnan1: u32 = 0x7fc0_0001;
    const qnan2: u32 = 0xffc0_0002;
    const snan2: u32 = 0x7f80_0002;
    const one: u32 = 0x3f80_0000;
    // The first quiet NaN wins over the second; a signaling NaN over both, made quiet.
    try testing.expectEqual(qnan1, add(u32, qnan1, qnan2, &env));
    try testing.expectEqual(0, env.flags);
    try testing.expectEqual(0x7fc0_0002, add(u32, qnan1, snan2, &env));
    try testing.expectEqual(ioc, env.flags);
    try testing.expectEqual(qnan2, mul(u32, one, qnan2, &env));
    // Subtracting doesn't change a NaN's sign; FNMUL negates the result after the fact.
    try testing.expectEqual(qnan1, sub(u32, one, qnan1, &env));
    // Invalid operations give the (positive) default NaN.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fc0_0000, sub(u32, 0x7f80_0000, 0x7f80_0000, &env));
    try testing.expectEqual(ioc, env.flags);
    try testing.expectEqual(0x7ff8_0000_0000_0000, mul(u64, 0, 0xfff0_0000_0000_0000, &env));
    try testing.expectEqual(0x7ff8_0000_0000_0000, sqrt(u64, 0xbff0_0000_0000_0000, &env));
    // DN: every NaN result is the default NaN.
    env = .{ .fpcr = fpcr_dn };
    try testing.expectEqual(0x7fc0_0000, add(u32, qnan2, one, &env));
    // Fused multiply-add: addend first, and a quiet NaN addend doesn't hide inf * 0.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fc0_0002, mulAdd(u32, qnan1, snan2, one, &env));
    try testing.expectEqual(0x7fc0_0002, mulAdd(u32, one, qnan2, snan2, &env));
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fc0_0000, mulAdd(u32, qnan1, 0x7f80_0000, 0, &env));
    try testing.expectEqual(ioc, env.flags);
    // FRECPS negates its first operand before looking at NaNs.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0xffc0_0001, recipStep(u32, qnan1, one, &env));
    try testing.expectEqual(two(u32), recipStep(u32, 0x7f80_0000, 0, &env));
    // A product far below the last place of 2 (or 3) only makes them inexact, one close to it
    // counts.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(two(u32), recipStep(u32, 0x0c00_0000, 0x2000_0000, &env));
    try testing.expectEqual(ixc, env.flags);
    try testing.expectEqual(0x3ff8_0000_0000_0000, rsqrtStep(u64, 0x0000_0000_0000_0001, 0x3ff0_0000_0000_0000, &env));
    env = .{ .fpcr = 3 << fpcr_rmode_shift };
    try testing.expectEqual(0x3fff_ffff, recipStep(u32, 0x0c00_0000, 0x2000_0000, &env));
    try testing.expectEqual(0x3fbf_ffff, rsqrtStep(u32, 0x0000_0001, 0x3f80_0000, &env));
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x3ff7_ffff_ffff_fa72, rsqrtStep(u64, 0x3eaa_aaab_4eff_ffff, 0x3eaa_aaab_4eff_ffff, &env));
    // NaN to double keeps the payload.
    try testing.expectEqual(0x7ff8_0000_2000_0000, convert(u64, u32, qnan1, &env, .tie_even));
    try testing.expectEqual(0x7fc0_0001, convert(u32, u64, 0x7ff8_0000_2000_0000, &env, .tie_even));
}

test "FZ, minimum and maximum, comparisons" {
    const denormal: u32 = 0x0000_0001;
    const min_normal: u32 = 0x0080_0000;
    var env: Env = .{ .fpcr = fpcr_fz };
    // Denormal inputs are zeros (IDC); tiny results are zeros (UFC, not IXC).
    try testing.expectEqual(min_normal, add(u32, denormal, min_normal, &env));
    try testing.expectEqual(idc, env.flags);
    env.flags = 0;
    try testing.expectEqual(0x8000_0000, mul(u32, 0x8080_0000, 0x3f00_0000, &env)); // -min * 0.5
    try testing.expectEqual(ufc, env.flags);
    // Without FZ the same is an exact denormal.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x8040_0000, mul(u32, 0x8080_0000, 0x3f00_0000, &env));
    try testing.expectEqual(0, env.flags);
    // Signed zeros: max(+0, -0) = +0, min = -0; FMAXNM ignores a quiet NaN.
    try testing.expectEqual(0, max(u32, 0x8000_0000, 0, &env));
    try testing.expectEqual(0x8000_0000, min(u32, 0, 0x8000_0000, &env));
    try testing.expectEqual(0x3f80_0000, maxNum(u32, 0x7fc0_0000, 0x3f80_0000, &env));
    try testing.expectEqual(0x7fc0_0000, max(u32, 0x7fc0_0000, 0x3f80_0000, &env));
    try testing.expectEqual(0, env.flags);
    // x - x is -0 only when rounding toward minus infinity.
    try testing.expectEqual(0, sub(u64, 0x4000_0000_0000_0000, 0x4000_0000_0000_0000, &env));
    env.fpcr = @as(u64, @intFromEnum(Rounding.neg_inf)) << fpcr_rmode_shift;
    try testing.expectEqual(0x8000_0000_0000_0000, sub(u64, 0x4000_0000_0000_0000, 0x4000_0000_0000_0000, &env));
    // FCMP and FCMPE.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x6000_0000, nzcv(compare(u32, 0, 0x8000_0000, false, &env)));
    try testing.expectEqual(0x8000_0000, nzcv(compare(u32, 0xbf80_0000, 0, false, &env)));
    try testing.expectEqual(0x3000_0000, nzcv(compare(u32, 0x7fc0_0000, 0, false, &env)));
    try testing.expectEqual(0, env.flags);
    _ = compare(u32, 0x7fc0_0000, 0, true, &env);
    try testing.expectEqual(ioc, env.flags);
}

test "integer conversions saturate" {
    var env: Env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fff_ffff, toFixed(u64, 0x41f0_0000_0000_0000, 0, false, 32, &env, .zero)); // 2^32
    try testing.expectEqual(ioc, env.flags);
    env.flags = 0;
    try testing.expectEqual(0x8000_0000, toFixed(u64, 0xc1e0_0000_0000_0000, 0, false, 32, &env, .zero)); // -2^31
    try testing.expectEqual(0, env.flags);
    try testing.expectEqual(0, toFixed(u32, 0xbf80_0000, 0, true, 32, &env, .zero)); // -1 unsigned
    try testing.expectEqual(ioc, env.flags);
    env.flags = 0;
    try testing.expectEqual(0, toFixed(u32, 0xbe80_0000, 0, true, 32, &env, .zero)); // -0.25 unsigned
    try testing.expectEqual(ixc, env.flags);
    try testing.expectEqual(0, toFixed(u32, 0x7fc0_0000, 0, false, 64, &env, .zero));
    try testing.expectEqual(std.math.maxInt(u64), toFixed(u32, 0x7f80_0000, 0, true, 64, &env, .zero));
    // Fixed point: 1.5 with 4 fraction bits is 24; 24 with 4 fraction bits back is 1.5.
    env.flags = 0;
    try testing.expectEqual(24, toFixed(u32, 0x3fc0_0000, 4, false, 32, &env, .zero));
    try testing.expectEqual(0x3fc0_0000, fromFixed(u32, 24, true, 32, 4, &env, .tie_even));
    try testing.expectEqual(0xbfc0_0000, fromFixed(u32, 0xffff_ffe8, true, 32, 4, &env, .tie_even));
    try testing.expectEqual(0x4f80_0000, fromFixed(u32, 0xffff_ffff, false, 32, 0, &env, .tie_even));
    // Ties: away from zero for FCVTAS/FRINTA.
    try testing.expectEqual(3, toFixed(u64, 0x4004_0000_0000_0000, 0, false, 64, &env, .tie_away)); // 2.5
    try testing.expectEqual(2, toFixed(u64, 0x4004_0000_0000_0000, 0, false, 64, &env, .tie_even));
    try testing.expectEqual(0xc008_0000_0000_0000, roundInt(u64, 0xc004_0000_0000_0000, &env, .tie_away, false)); // -2.5 → -3
    try testing.expectEqual(0x8000_0000_0000_0000, roundInt(u64, 0xbfd0_0000_0000_0000, &env, .tie_even, false)); // -0.25 → -0
}

test "estimates" {
    var env: Env = .{ .fpcr = 0 };
    // FRECPE(2.0) = 0.4990234375, FRSQRTE(4.0) = 0.4990234375, FRECPE(1.0) = 0.998046875
    try testing.expectEqual(0x3eff_8000, recipEstimate(u32, 0x4000_0000, &env));
    try testing.expectEqual(0x3eff_8000, rsqrtEstimate(u32, 0x4080_0000, &env));
    try testing.expectEqual(0x3f7f_8000, recipEstimate(u32, 0x3f80_0000, &env));
    try testing.expectEqual(0x7f80_0000, recipEstimate(u32, 0, &env));
    try testing.expectEqual(dzc, env.flags);
    try testing.expectEqual(0x3fef_f000_0000_0000, recipEstimate(u64, 0x3ff0_0000_0000_0000, &env));
    try testing.expectEqual(0x7f00_0000, recpx(u32, 0x0080_0000, &env));
    try testing.expectEqual(0x7f00_0000 | 0x8000_0000, recpx(u32, 0x8000_0001, &env));
    try testing.expectEqual(0xffff_ffff, unsignedRecipEstimate(0x7fff_ffff));
    try testing.expectEqual(0xff80_0000, unsignedRecipEstimate(0x8000_0000));
}

// Half precision against a reference of its own: with 2^16 values, the one that a result rounds
// to is found by comparing the exact result, a quotient of integers (or its square root), with
// the halves around it and with the middle between them.

/// The magnitude of the half `m` (without its sign) in units of 2^-24. Infinity's code is 2^16,
/// the next step after the largest finite one.
fn halfUnits(m: u16) u64 {
    return if (m < 0x400) m else @as(u64, 0x400 | (m & 0x3ff)) << @intCast((m >> 10) - 1);
}

/// `x` (not a NaN or infinity) in units of 2^-24.
fn halfInt(x: u16) i128 {
    const v: i128 = halfUnits(x & 0x7fff);
    return if (x >> 15 != 0) -v else v;
}

/// The value num / den (`root`: its square root), not 0, in units of 2^-25, where the middles
/// between halves are integers.
const Ratio = struct {
    num: i128,
    den: i128 = 1,
    root: bool = false,

    fn order(x: Ratio, t: u64) std.math.Order {
        const p = @as(i128, t) * (if (x.root) t else 1) * @as(i128, @intCast(@abs(x.den)));
        return std.math.order(@as(i128, @intCast(@abs(x.num))), p);
    }

    fn half(x: Ratio, mode: Rounding, fz16: bool) struct { u16, u32 } {
        const negative = (x.num < 0) != (x.den < 0);
        const sign: u16 = if (negative) 0x8000 else 0;
        const tiny = x.order(2 * halfUnits(0x400)) == .lt;
        if (tiny and fz16) return .{ sign, ufc };
        // The largest half that isn't above it.
        var below: u16 = 0;
        var above: u16 = 0x7c00;
        while (above - below > 1) {
            const m = (below + above) / 2;
            if (x.order(2 * halfUnits(m)) == .lt) above = m else below = m;
        }
        const huge = x.order(2 * halfUnits(0x7c00)) != .lt;
        if (!huge and x.order(2 * halfUnits(below)) == .eq) return .{ sign | below, 0 };
        const middle = if (huge) .gt else x.order(halfUnits(below) + halfUnits(above));
        const up = switch (mode) {
            .tie_even => middle == .gt or (middle == .eq and below & 1 == 1),
            .tie_away => middle != .lt,
            .pos_inf => !negative,
            .neg_inf => negative,
            .zero => false,
            .odd => unreachable,
        };
        var flags = ixc;
        if (tiny) flags |= ufc;
        if (huge or (up and above == 0x7c00)) flags |= ofc;
        return .{ sign | (if (up) above else below), flags };
    }
};

/// What is not finite, around the ends of the ranges, few and many bits, and ties.
const half_operands = [_]u16{
    0x0000, 0x0001, 0x0002, 0x0003, 0x01ff, 0x0200, 0x0201, 0x03ff, 0x0400, 0x0401, 0x07ff, 0x0800, 0x0c00, 0x0fff,
    0x1000, 0x1400, 0x2e66, 0x3400, 0x3555, 0x3800, 0x3801, 0x3bff, 0x3c00, 0x3c01, 0x3e00, 0x3fff, 0x4000, 0x4200,
    0x4248, 0x4a00, 0x5140, 0x5bff, 0x63ff, 0x6400, 0x6800, 0x7000, 0x7800, 0x7bfe, 0x7bff, 0x7c00, 0x7e00, 0x7d55,
};

fn expectHalf(what: []const u8, operands: anytype, env: Env, got: u16, want: struct { u16, u32 }) !void {
    if (got == want[0] and env.flags == want[1]) return;
    std.debug.print("{s} {any} fpcr 0x{x}: 0x{x} flags 0x{x}, reference 0x{x} flags 0x{x}\n", .{ what, operands, env.fpcr, got, env.flags, want[0], want[1] });
    return error.TestUnexpectedResult;
}

const half_modes = [_]Rounding{ .tie_even, .pos_inf, .neg_inf, .zero };

fn halfEnv(mode: Rounding, fz16: bool) Env {
    return .{ .fpcr = @as(u64, @intFromEnum(mode)) << fpcr_rmode_shift | (if (fz16) @as(u64, fpcr_fz16) else 0) | fpcr_fz | fpcr_ahp };
}

test "half precision arithmetic against exact quotients" {
    var prng: std.Random.DefaultPrng = .init(0xf16);
    const rng = prng.random();
    const n = half_operands.len;
    for (0..4 * n * n + 60_000) |i| {
        var o: [3]u16 = undefined;
        for (&o) |*x| x.* = rng.int(u16);
        if (i < 4 * n * n) {
            o[0] = half_operands[i / 4 % n] ^ @as(u16, @intCast(i % 2)) << 15;
            o[1] = half_operands[i / 4 / n] ^ @as(u16, @intCast(i / 2 % 2)) << 15;
            if (rng.boolean()) o[2] = half_operands[rng.uintLessThan(usize, n)];
        } else if (rng.boolean()) {
            // Near what cancels the product.
            var env: Env = .{ .fpcr = 0 };
            o[2] = neg(u16, mul(u16, o[0], o[1], &env)) +% rng.uintLessThan(u16, 3) -% 1;
        }
        var finite = true;
        for (o) |x| finite = finite and x & 0x7c00 != 0x7c00;
        if (!finite) continue; // the generic code of every format
        for (half_modes) |mode| for ([_]bool{ false, true }) |fz16| {
            var v: [3]i128 = undefined;
            for (&v, o) |*r, x| r.* = if (fz16 and x & 0x7c00 == 0) 0 else halfInt(x);
            const zero_sum: struct { u16, u32 } = .{ if (mode == .neg_inf) 0x8000 else 0, 0 };
            var env = halfEnv(mode, fz16);
            const signs = o[0] ^ o[1];
            const sum = v[0] + v[1];
            var got = add(u16, o[0], o[1], &env);
            try expectHalf("add", o, env, got, if (sum != 0) (Ratio{ .num = 2 * sum }).half(mode, fz16) else if (v[0] == 0 and signs >> 15 == 0) .{ o[0] & 0x8000, 0 } else zero_sum);
            env.flags = 0;
            const difference = v[0] - v[1];
            got = sub(u16, o[0], o[1], &env);
            try expectHalf("sub", o, env, got, if (difference != 0) (Ratio{ .num = 2 * difference }).half(mode, fz16) else if (v[0] == 0 and signs >> 15 == 1) .{ o[0] & 0x8000, 0 } else zero_sum);
            env.flags = 0;
            const product = v[0] * v[1];
            got = mul(u16, o[0], o[1], &env);
            try expectHalf("mul", o, env, got, if (product != 0) (Ratio{ .num = product, .den = 1 << 23 }).half(mode, fz16) else .{ signs & 0x8000, 0 });
            env.flags = 0;
            got = div(u16, o[0], o[1], &env);
            if (v[1] != 0) try expectHalf("div", o, env, got, if (v[0] != 0) (Ratio{ .num = v[0] << 25, .den = v[1] }).half(mode, fz16) else .{ signs & 0x8000, 0 });
            env.flags = 0;
            const fused = product + (v[2] << 24);
            got = mulAdd(u16, o[2], o[0], o[1], &env);
            try expectHalf("mulAdd", o, env, got, if (fused != 0) (Ratio{ .num = fused, .den = 1 << 23 }).half(mode, fz16) else if (product == 0 and (o[2] ^ signs) >> 15 == 0) .{ o[2] & 0x8000, 0 } else zero_sum);
            env.flags = 0;
            const step2 = (2 << 48) - product;
            got = recipStep(u16, o[0], o[1], &env);
            try expectHalf("recipStep", o, env, got, if (step2 != 0) (Ratio{ .num = step2, .den = 1 << 23 }).half(mode, fz16) else zero_sum);
            env.flags = 0;
            const step3 = (3 << 48) - product;
            got = rsqrtStep(u16, o[0], o[1], &env);
            try expectHalf("rsqrtStep", o, env, got, if (step3 != 0) (Ratio{ .num = step3, .den = 1 << 24 }).half(mode, fz16) else zero_sum);
            // The factors of the long multiply-add in single precision.
            env.flags = 0;
            const addend = randomOperand(u32, rng);
            const single = mulAddLong(addend, o[0], o[1], &env);
            var exact = halfEnv(mode, false);
            var plain: Env = .{ .fpcr = 0 };
            const x = if (v[0] == 0) @as(u32, o[0] >> 15) << 31 else convert(u32, u16, o[0], &plain, .tie_even);
            const y = if (v[1] == 0) @as(u32, o[1] >> 15) << 31 else convert(u32, u16, o[1], &plain, .tie_even);
            try testing.expectEqual(mulAdd(u32, addend, x, y, &exact), single);
            try testing.expectEqual(exact.flags, env.flags);
        };
    }
}

test "every half: roots, roundings, conversions, estimates" {
    for (0..1 << 16) |i| {
        const x: u16 = @intCast(i);
        if (x & 0x7c00 == 0x7c00) continue;
        const negative = x >> 15 == 1;
        for (half_modes ++ .{Rounding.tie_away}) |mode| for ([_]bool{ false, true }) |fz16| {
            var env = halfEnv(if (mode == .tie_away) .tie_even else mode, fz16);
            const v = if (fz16 and x & 0x7c00 == 0) 0 else halfInt(x);
            if (mode != .tie_away) {
                const got = sqrt(u16, x, &env);
                try expectHalf("sqrt", x, env, got, if (v == 0) .{ x & 0x8000, 0 } else if (negative) .{ 0x7e00, ioc } else (Ratio{ .num = v << 26, .root = true }).half(mode, fz16));
            }
            // As an integer with `fbits` fraction bits: the quotient by 2^(24 - fbits).
            for ([_]u8{ 0, 1, 5, 16 }) |fbits| {
                const unit = @as(i128, 1) << @intCast(24 - fbits);
                const down = @divFloor(v, unit);
                const twice = 2 * @mod(v, unit);
                const up = switch (mode) {
                    .tie_even => twice > unit or (twice == unit and @mod(down, 2) == 1),
                    .tie_away => if (negative) twice > unit else twice >= unit,
                    .pos_inf => twice != 0,
                    .neg_inf => false,
                    .zero => twice != 0 and negative,
                    .odd => unreachable,
                };
                const r = if (up) down + 1 else down;
                for ([_]u8{ 16, 32, 64 }) |bits| for ([_]bool{ false, true }) |unsigned| {
                    env.flags = 0;
                    const top = @as(i128, 1) << @intCast(if (unsigned) bits else bits - 1);
                    const clamped = std.math.clamp(r, if (unsigned) 0 else -top, top - 1);
                    const want: u64 = @truncate(@as(u128, @bitCast(clamped)) & (@as(u128, 1) << @intCast(bits)) - 1);
                    try testing.expectEqual(want, toFixed(u16, x, fbits, unsigned, bits, &env, mode));
                    try testing.expectEqual(if (clamped != r) ioc else if (twice != 0) ixc else 0, env.flags);
                };
                if (fbits == 0) for ([_]bool{ false, true }) |exact| {
                    env.flags = 0;
                    const got = roundInt(u16, x, &env, mode, exact);
                    const want = if (r == 0) x & 0x8000 else (Ratio{ .num = r << 25 }).half(.zero, false)[0];
                    try expectHalf("roundInt", x, env, got, .{ want, if (exact and twice != 0) ixc else 0 });
                };
            }
            // The integer of the same bits, with fraction bits.
            if (mode != .tie_away) for ([_]u8{ 0, 1, 9, 16, 40 }) |fbits| for ([_]bool{ false, true }) |is_signed| {
                env.flags = 0;
                const n: i128 = if (is_signed) @as(i16, @bitCast(x)) else x;
                const got = fromFixed(u16, x, is_signed, 16, fbits, &env, mode);
                try expectHalf("fromFixed", .{ x, fbits, is_signed }, env, got, if (n == 0) .{ 0, 0 } else (Ratio{ .num = n << 25, .den = @as(i128, 1) << @intCast(fbits) }).half(mode, fz16));
            };
        };
        // The estimates have 8 bits: those in single precision fit, unless they overflow.
        var env = halfEnv(.tie_even, false);
        var plain: Env = .{ .fpcr = 0 };
        const wide = convert(u32, u16, x, &plain, .tie_even);
        const recip = recipEstimate(u16, x, &env);
        const wide_recip = recipEstimate(u32, wide, &plain);
        if (x & 0x7fff >= 0x100) {
            try testing.expectEqual(wide_recip, convert(u32, u16, recip, &plain, .tie_even));
            try testing.expectEqual(0, env.flags);
        } else {
            try testing.expectEqual(x & 0x8000 | 0x7c00, recip);
            try testing.expectEqual(if (x & 0x7fff == 0) dzc else ofc | ixc, env.flags);
        }
        if (!negative) {
            const root = rsqrtEstimate(u16, x, &env);
            try testing.expectEqual(rsqrtEstimate(u32, wide, &plain), convert(u32, u16, root, &plain, .tie_even));
        }
        const e = x >> 10 & 31;
        try testing.expectEqual(x & 0x8000 | (if (e == 0) 30 else 31 - e) << 10, recpx(u16, x, &env));
    }
}

test "FZ16, AHP and NaNs in half precision" {
    // FZ16 flushes operands without a flag, and tiny results with UFC; FZ does nothing.
    var env: Env = .{ .fpcr = fpcr_fz16 };
    try testing.expectEqual(0x0400, add(u16, 0x0001, 0x0400, &env));
    try testing.expectEqual(0, env.flags);
    try testing.expectEqual(0x8000, mul(u16, 0x8400, 0x3800, &env)); // -2^-14 * 0.5
    try testing.expectEqual(ufc, env.flags);
    env = .{ .fpcr = fpcr_fz };
    try testing.expectEqual(0x0401, add(u16, 0x0001, 0x0400, &env));
    try testing.expectEqual(0, env.flags);
    // The conversions between formats keep denormals.
    env = .{ .fpcr = fpcr_fz16 };
    try testing.expectEqual(0x3380_0000, convert(u32, u16, 0x0001, &env, .tie_even));
    try testing.expectEqual(0x0001, convert(u16, u32, 0x3380_0000, &env, .tie_even));
    try testing.expectEqual(0, env.flags);
    // AHP is for the conversions only: 0x7c00 is infinity to the arithmetic.
    env = .{ .fpcr = fpcr_ahp };
    try testing.expectEqual(0x7c00, add(u16, 0x7c00, 0x3c00, &env));
    try testing.expectEqual(0x7c00, mul(u16, 0x7bff, 0x4000, &env));
    try testing.expectEqual(0x4780_0000, convert(u32, u16, 0x7c00, &env, .tie_even)); // 65536
    // The long multiply-add: the addend's NaN before the factors', which are widened.
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fc0_0001, mulAddLong(0x7fc0_0001, 0x7e02, 0x7e03, &env));
    try testing.expectEqual(0xffc0_4000, mulAddLong(0x3f80_0000, 0xfe02, 0x7e03, &env));
    try testing.expectEqual(0, env.flags);
    try testing.expectEqual(0x7fc0_6000, mulAddLong(0x7fc0_0001, 0x7e02, 0x7c03, &env));
    try testing.expectEqual(ioc, env.flags);
    env = .{ .fpcr = fpcr_dn };
    try testing.expectEqual(0x7fc0_0000, mulAddLong(0x3f80_0000, 0xfe02, 0x7e03, &env));
    env = .{ .fpcr = 0 };
    try testing.expectEqual(0x7fc0_0000, mulAddLong(0x7fc0_0001, 0x7c00, 0x8000, &env)); // infinity * 0
    try testing.expectEqual(ioc, env.flags);
}

test toInt32Js {
    const Case = struct { f64, u32, bool, u32 };
    for ([_]Case{
        .{ 0, 0, true, 0 },
        .{ -0.0, 0, false, 0 },
        .{ 1, 1, true, 0 },
        .{ -1, 0xffff_ffff, true, 0 },
        .{ 1.5, 1, false, ixc },
        .{ -1.5, 0xffff_ffff, false, ixc },
        .{ 0x1p-1074, 0, false, ixc },
        .{ 0x7fff_ffff, 0x7fff_ffff, true, 0 },
        .{ 2147483647.5, 0x7fff_ffff, false, ixc },
        .{ 0x1p31, 0x8000_0000, false, ioc },
        .{ -0x1p31, 0x8000_0000, true, 0 },
        .{ -2147483648.5, 0x8000_0000, false, ixc },
        .{ -2147483649, 0x7fff_ffff, false, ioc },
        .{ 0x1p32 + 5.75, 5, false, ioc },
        .{ -0x1p32 - 5, 0xffff_fffb, false, ioc },
        .{ 0x1.0000000000001p52, 1, false, ioc },
        .{ 0x1.0000000000001p83, 0x8000_0000, false, ioc },
        .{ 0x1.0000000000001p84, 0, false, ioc },
        .{ 0x1.fffffffffffffp1023, 0, false, ioc },
        .{ std.math.inf(f64), 0, false, ioc },
        .{ std.math.nan(f64), 0, false, ioc },
    }) |c| {
        var env: Env = .{ .fpcr = 0 };
        errdefer std.debug.print("{x}\n", .{c[0]});
        try testing.expectEqual(.{ c[1], c[2] }, toInt32Js(@bitCast(c[0]), &env));
        try testing.expectEqual(c[3], env.flags);
    }
    // A flushed denormal isn't exact.
    var env: Env = .{ .fpcr = fpcr_fz };
    try testing.expectEqual(.{ 0, false }, toInt32Js(1, &env));
    try testing.expectEqual(idc, env.flags);
}
