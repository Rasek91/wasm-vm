//! The FP instructions of ARMv8.2 and ARMv8.3 that the JIT emits as wasm SIMD, as jit/emit_fp.zig
//! does the older ones (whose guards, scratch locals and multiply-adds these use): half precision
//! arithmetic (FEAT_FP16), its long multiply-adds (FEAT_FHM), complex numbers of every precision
//! (FEAT_FCMA) and JavaScript's conversion to an integer (FEAT_JSCVT).
//!
//! Wasm has no half precision, so the lanes are computed in single precision, four at a time, and
//! rounded to half (`round`). That gives what rounding the exact result once would:
//! - A product of halves (22 bits) is exact in single precision's 24.
//! - Sums, quotients and square roots are rounded twice, but 24 >= 2 * 11 + 2 bits is enough for
//!   that to be the same (Figueroa, "When is double rounding innocuous?"). It's for normal
//!   results; tiny sums are exact, tiny quotients are further from the middles between halves
//!   than single precision's rounding goes, and roots are never tiny.
//! - A multiply-add isn't safe that way, so its sum is rounded to odd (Boldo and Melquiond, as in
//!   `emit_fp.mulAddDouble`): the last bit then says that something is missing below it.
//! - Integers that fit in a half convert to single precision exactly.
//! Infinities and NaNs as operands, and results that overflow, go to the helper. Denormals don't:
//! `round` does them, with UFC if they aren't exact. FZ16 is part of the guard on FPCR.
//!
//! The estimates and their steps, FMAXV and its like, FRECPX, the conversions to integers other
//! than toward zero and those of fixed point stay with the helper in half precision.

const std = @import("std");
const emit = @import("emit.zig");
const ir = @import("../ir/ir.zig");
const simd = @import("../cpu/a64/simd.zig");
const fp = @import("../cpu/fp.zig");
const es = @import("emit_simd.zig");
const ef = @import("emit_fp.zig");
const Writer = emit.Writer;

const get = ef.get;
const set = ef.set;
const tee = ef.tee;
const sop = ef.sop;
const konst = ef.konst;
const ld = ef.ld;
const begin = ef.begin;
const end = ef.end;
const bailIf = ef.bailIf;
const bailUnless = ef.bailUnless;
const store = ef.store;

// The scratch locals of jit/emit_fp.zig: the operands, and here also
const X = ef.X;
const Y = ef.Y;
const C = ef.C;
/// The rounded i32x4 of the lower and of the upper four lanes.
const R = ef.R;
const R1 = ef.T5;
/// The half (of the lanes) being computed: the operands in single precision, and its result.
const A = ef.T0;
const B = ef.T1;
const S = ef.T2;
const T = ef.T3;
const U = ef.T4;
/// Where the results are inexact, and where they are also tiny (masks of i32 lanes).
const IX = ef.IX;
const UF = ef.OK;

/// How many of the lanes of a half precision operation are active.
const Lanes = enum(u32) {
    scalar = 1,
    four = 4,
    eight = 8,

    fn of(scalar: bool, q: bool) Lanes {
        return if (scalar) .scalar else if (q) .eight else .four;
    }

    fn keep(l: Lanes) u128 {
        return es.lowBits(16 * @intFromEnum(l));
    }

    /// The groups of four lanes.
    fn groups(l: Lanes) u32 {
        return if (l == .eight) 2 else 1;
    }

    /// The active lanes of a group, 32 bits each.
    fn keepWide(l: Lanes) u128 {
        return if (l == .scalar) es.lowBits(32) else es.lowBits(128);
    }
};

/// `v` in every 16-bit lane.
fn h16(v: u16) u128 {
    return es.replicate(v, 16);
}

fn s32(v: u32) u128 {
    return es.replicate(v, 32);
}

fn f32x4(v: f32) u128 {
    return s32(@bitCast(v));
}

fn shift(f: anytype, o: es.Op, by: u32) void {
    f.w.i32Const(by);
    sop(f, o);
}

fn shuffle(f: anytype, lanes: [16]u8) void {
    sop(f, .i8x16_shuffle);
    f.w.bytes(&lanes);
}

/// Emits `simd` op `k` inline if it is an instruction done here; returns false (having emitted
/// nothing) otherwise.
pub fn emitInline(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const scalar = insn >> 28 & 1 == 1;
    if (scalar and insn >> 30 & 1 == 0) return scalarFp(f, k, o);
    if (insn >> 31 != 0) return false;
    const u = insn >> 29 & 1 == 1;
    const l: Lanes = .of(scalar, insn >> 30 & 1 == 1);
    if (insn >> 24 & 1 == 1) return insn >> 10 & 1 == 0 and indexed(f, k, o, l, u);
    const m: u5 = @truncate(insn >> 16);
    const size = insn >> 22 & 3;
    if (insn >> 21 & 1 == 0) {
        if (insn >> 10 & 1 == 0) return false;
        if (insn >> 15 & 1 == 0) return size & 1 == 1 and insn >> 14 & 1 == 0 and threeSame(f, k, o, l, u, m);
        // FCMLA, FCADD.
        const opcode = insn >> 11 & 0xf;
        if (scalar or !u or opcode & 0b1000 == 0) return false;
        if (opcode & 0b0100 == 0) {
            complexMulAdd(f, k, o, size, @truncate(opcode), m, null);
        } else complexAdd(f, k, o, size, if (opcode & 0b0010 == 0) 1 else 3, m);
        return true;
    }
    if (insn >> 10 & 1 == 1) {
        // FMLAL, FMLSL; FMLAL2, FMLSL2.
        const opcode = insn >> 11 & 0x1f;
        if (scalar or size & 1 == 1 or opcode != @as(u32, if (u) 0b11001 else 0b11101)) return false;
        mulAddLong(f, k, o, size >> 1 == 1, u, m, null);
        return true;
    }
    if (insn >> 10 & 3 != 0b10 or size & 1 == @intFromBool(insn >> 17 & 0x1f == 0b11000)) return false;
    return switch (insn >> 17 & 0x1f) {
        0b11100 => twoRegMisc(f, k, o, l, u),
        0b11000 => scalar and !u and scalarPairwise(f, k, o),
        else => false,
    };
}

// The parts of an operation on half precision lanes.

/// Leaves for the helper if an active lane of one of `operands` (locals, or X, Y and C) is
/// infinite or a NaN.
fn finite(f: anytype, l: Lanes, operands: []const u32) void {
    for (operands, 0..) |i, n| {
        get(f, i);
        shift(f, .i16x8_shl, 1); // without the sign
        if (n != 0) sop(f, .i16x8_max_u);
    }
    konst(f, h16(0xf7ff));
    sop(f, .i16x8_gt_u);
    if (l != .eight) {
        konst(f, l.keep());
        sop(f, .v128_and);
    }
    sop(f, .v128_any_true);
    bailIf(f);
}

/// Leaves for the helper if an active lane of X or Y is a NaN.
fn notNaN(f: anytype, l: Lanes) void {
    get(f, X);
    shift(f, .i16x8_shl, 1);
    get(f, Y);
    shift(f, .i16x8_shl, 1);
    sop(f, .i16x8_max_u);
    konst(f, h16(0xf800));
    sop(f, .i16x8_gt_u);
    if (l != .eight) {
        konst(f, l.keep());
        sop(f, .v128_and);
    }
    sop(f, .v128_any_true);
    bailIf(f);
}

/// Pushes the lower or `upper` four lanes of local i in single precision (not infinities and
/// NaNs), exactly: the bits in the place of the single's, times 2^112.
fn widen(f: anytype, i: u32, upper: bool) void {
    get(f, i);
    sop(f, if (upper) .i32x4_extend_high_i16x8_s else .i32x4_extend_low_i16x8_s);
    shift(f, .i32x4_shl, 13);
    konst(f, s32(0x8fff_e000));
    sop(f, .v128_and);
    konst(f, f32x4(0x1p112));
    sop(f, .f32x4_mul);
}

/// What tells that S rounded to half precision is not the exact result.
const Exact = union(enum) {
    /// S itself is exact, or odd where it isn't.
    is,
    /// S = A + B, rounded.
    sum,
    /// S = A / B, rounded.
    quotient,
    /// S = sqrt(A), rounded.
    root,
    /// S has an exact half; nothing is raised.
    always,
};

/// Rounds S (single precision) to half precision: into R, or for the `upper` four lanes R1, in
/// i32 lanes. Leaves for the helper if an active lane overflows (or is a NaN), and adds to IX and
/// UF. Uses S, T and U.
fn round(f: anytype, l: Lanes, upper: bool, exact: Exact) void {
    get(f, S);
    sop(f, .f32x4_abs);
    set(f, T);
    if (exact != .always) {
        get(f, T);
        konst(f, f32x4(65520)); // rounds to 2^16
        sop(f, .f32x4_lt);
        bailUnless(f, l.keepWide());
    }
    // E: the exponent (and no fraction) of |S|, at least that of the smallest normal half. In
    // |S| + E * 2^13, the last place is that of a half with E's exponent.
    get(f, T);
    konst(f, s32(0x7f80_0000));
    sop(f, .v128_and);
    konst(f, f32x4(0x1p-14));
    sop(f, .i32x4_max_u);
    tee(f, U);
    // The half: E's exponent less one, plus the significand (which has the integer bit, if it
    // isn't a denormal's), which is what the sum has below its exponent.
    shift(f, .i32x4_shr_u, 13);
    get(f, U);
    konst(f, s32(13 << 23));
    sop(f, .i32x4_add);
    tee(f, U); // E * 2^13
    get(f, T);
    sop(f, .f32x4_add);
    if (exact != .always) {
        tee(f, T);
    }
    get(f, U);
    sop(f, .i32x4_sub);
    sop(f, .i32x4_add);
    konst(f, s32(113 << 10));
    sop(f, .i32x4_sub);
    get(f, S);
    shift(f, .i32x4_shr_u, 16);
    konst(f, s32(0x8000));
    sop(f, .v128_and);
    sop(f, .v128_or);
    set(f, if (upper) R1 else R);
    if (exact == .always) return;
    // The rounded magnitude in single precision again, and whether it's the exact one.
    get(f, T);
    get(f, U);
    sop(f, .f32x4_sub);
    switch (exact) {
        .is, .sum => {
            get(f, S);
            sop(f, .f32x4_abs);
            sop(f, .f32x4_ne);
        },
        .quotient => { // r * |b| == |a|, exact in single precision
            get(f, B);
            sop(f, .f32x4_abs);
            sop(f, .f32x4_mul);
            get(f, A);
            sop(f, .f32x4_abs);
            sop(f, .f32x4_ne);
        },
        .root => { // r * r == a
            tee(f, T);
            get(f, T);
            sop(f, .f32x4_mul);
            get(f, A);
            sop(f, .f32x4_ne);
        },
        .always => unreachable,
    }
    if (exact == .sum) {
        // Whatever a sum lost shows in one of the operands.
        get(f, S);
        get(f, A);
        sop(f, .f32x4_sub);
        get(f, B);
        sop(f, .f32x4_ne);
        sop(f, .v128_or);
        get(f, S);
        get(f, B);
        sop(f, .f32x4_sub);
        get(f, A);
        sop(f, .f32x4_ne);
        sop(f, .v128_or);
    }
    // Tiny before rounding: |S| < 2^-14.
    tee(f, T);
    get(f, S);
    sop(f, .f32x4_abs);
    konst(f, f32x4(0x1p-14));
    sop(f, .f32x4_lt);
    get(f, T);
    sop(f, .v128_and);
    if (upper) {
        get(f, UF);
        sop(f, .v128_or);
        set(f, UF);
        get(f, IX);
        sop(f, .v128_or);
        set(f, IX);
    } else {
        set(f, UF);
        set(f, IX);
    }
}

/// Vd = the rounded lanes (R, R1), and raises IXC and UFC as `round` found.
fn finish(f: anytype, l: Lanes, d: u5, exact: Exact) void {
    get(f, R);
    if (l == .eight) get(f, R1) else konst(f, 0);
    sop(f, .i16x8_narrow_i32x4_u);
    set(f, R);
    store(f, R, d, if (l == .scalar) l.keep() else es.lowBits(128));
    if (exact == .always) return;
    for ([_]u32{ IX, UF }, [_]emit.Flag{ .ixc, .ufc }) |i, flag| {
        get(f, i);
        if (l == .scalar) {
            konst(f, l.keepWide());
            sop(f, .v128_and);
        }
        f.raise(flag);
    }
}

// Arithmetic.

const Arith = enum { add, sub, abd, mul, nmul, div };

/// Vd = X op Y (set by the caller).
fn arith(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, kind: Arith, d: u5) void {
    begin(f, false, true);
    finite(f, l, &.{ X, Y });
    const exact: Exact = switch (kind) {
        .add, .sub, .abd => .sum,
        .mul, .nmul => .is,
        .div => .quotient,
    };
    for (0..l.groups()) |g| {
        const upper = g == 1;
        widen(f, X, upper);
        tee(f, A);
        widen(f, Y, upper);
        if (kind == .sub or kind == .abd) sop(f, .f32x4_neg);
        tee(f, B);
        sop(f, switch (kind) {
            .add, .sub, .abd => .f32x4_add,
            .mul, .nmul => .f32x4_mul,
            .div => .f32x4_div,
        });
        if (kind == .nmul) sop(f, .f32x4_neg);
        set(f, S);
        round(f, l, upper, exact);
    }
    if (kind == .abd) for (0..l.groups()) |g| {
        const i: u32 = if (g == 1) R1 else R;
        get(f, i);
        konst(f, s32(0x7fff));
        sop(f, .v128_and);
        set(f, i);
    };
    finish(f, l, d, exact);
    end(f, k, o, false);
}

fn sqrt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    finite(f, l, &.{X});
    for (0..l.groups()) |g| {
        widen(f, X, g == 1);
        tee(f, A);
        sop(f, .f32x4_sqrt); // (a NaN for what is negative, which `round` leaves for)
        set(f, S);
        round(f, l, g == 1, .root);
    }
    finish(f, l, d, .root);
    end(f, k, o, false);
}

/// Vd = C + X * Y (set by the caller, negated as the instruction says).
fn mulAdd(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5) void {
    begin(f, false, true);
    finite(f, l, &.{ X, Y, C });
    for (0..l.groups()) |g| {
        const upper = g == 1;
        widen(f, X, upper);
        widen(f, Y, upper);
        sop(f, .f32x4_mul);
        set(f, A); // the product, exact
        widen(f, C, upper);
        tee(f, B);
        get(f, A);
        sop(f, .f32x4_add);
        set(f, S);
        // The sum's error (TwoSum): (B - (S - v)) + (A - v), v = S - B.
        get(f, S);
        get(f, B);
        sop(f, .f32x4_sub);
        set(f, T);
        get(f, B);
        get(f, S);
        get(f, T);
        sop(f, .f32x4_sub);
        sop(f, .f32x4_sub);
        get(f, A);
        get(f, T);
        sop(f, .f32x4_sub);
        sop(f, .f32x4_add);
        set(f, T);
        // S rounded to odd: if there is an error and S is even, one up in magnitude (the bits
        // plus 1) if they have the same sign, else one down.
        get(f, S);
        get(f, S);
        get(f, T);
        sop(f, .v128_xor);
        shift(f, .i32x4_shr_s, 31);
        konst(f, s32(1));
        sop(f, .v128_or);
        get(f, T);
        konst(f, 0);
        sop(f, .f32x4_ne);
        sop(f, .v128_and);
        get(f, S);
        konst(f, s32(1));
        sop(f, .v128_and);
        konst(f, 0);
        sop(f, .i32x4_eq);
        sop(f, .v128_and);
        sop(f, .i32x4_add);
        set(f, S);
        round(f, l, upper, .is);
    }
    finish(f, l, d, .is);
    end(f, k, o, false);
}

/// Pushes local i with its magnitude's bits inverted where it's negative: signed integers in the
/// order of the values, -0 below +0. Twice, it's the value again.
fn ordered(f: anytype, i: u32) void {
    get(f, i);
    get(f, i);
    shift(f, .i16x8_shr_s, 15);
    konst(f, h16(0x7fff));
    sop(f, .v128_and);
    sop(f, .v128_xor);
}

/// FMAX, FMIN, FMAXNM, FMINNM of X and Y (set by the caller), without NaNs.
fn minMax(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, is_max: bool, d: u5) void {
    begin(f, false, true);
    notNaN(f, l);
    ordered(f, X);
    ordered(f, Y);
    sop(f, if (is_max) .i16x8_max_s else .i16x8_min_s);
    set(f, R);
    ordered(f, R);
    set(f, R);
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

/// Local i = the sign and magnitude in it as a signed integer (both zeros are 0).
fn comparable(f: anytype, i: u32) void {
    get(f, i);
    shift(f, .i16x8_shr_s, 15);
    set(f, T);
    get(f, i);
    konst(f, h16(0x7fff));
    sop(f, .v128_and);
    get(f, T);
    sop(f, .v128_xor);
    get(f, T);
    sop(f, .i16x8_sub);
    set(f, i);
}

const Compare = enum { eq, ge, gt, le, lt };

/// FCMEQ, FCMGE, FCMGT, FACGE, FACGT and those with zero (no `m`), without NaNs.
fn compare(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, c: Compare, absolute: bool, n: u5, m: ?u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    if (m) |r| ld(f, r) else konst(f, 0);
    set(f, Y);
    notNaN(f, l);
    for ([_]u32{ X, Y }) |i| {
        if (absolute) {
            get(f, i);
            konst(f, h16(0x7fff));
            sop(f, .v128_and);
            set(f, i);
        } else if (i == X or m != null) comparable(f, i);
    }
    get(f, X);
    get(f, Y);
    sop(f, switch (c) {
        .eq => .i16x8_eq,
        .ge => .i16x8_ge_s,
        .gt => .i16x8_gt_s,
        .le => .i16x8_le_s,
        .lt => .i16x8_lt_s,
    });
    set(f, R);
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

/// FCMP, FCMPE and (`conditional`) FCCMP, FCCMPE: NZCV of Hn against Hm or 0; NaNs go to the
/// helper.
fn compareFlags(f: anytype, k: ir.Ref, o: ir.Simd, n: u5, m: ?u5, conditional: bool) void {
    const w: *Writer = f.w;
    begin(f, true, true);
    ld(f, n);
    set(f, X);
    if (m) |r| ld(f, r) else konst(f, 0);
    set(f, Y);
    notNaN(f, .scalar);
    comparable(f, X);
    comparable(f, Y);
    for ([_]es.Op{ .i16x8_lt_s, .i16x8_eq, .i16x8_gt_s }, [_]u32{ 0x8000_0000, 0x6000_0000, 0x2000_0000 }, 0..) |c, nzcv, i| {
        get(f, X);
        get(f, Y);
        sop(f, c);
        sop(f, .i64x2_extract_lane);
        w.byte(0);
        shiftUp(w, 48); // lane 0's mask in the upper bits,
        w.i64Const(48);
        w.op(.i64_shr_s); // then everywhere
        w.i64Const(nzcv);
        w.op(.i64_and);
        if (i != 0) w.op(.i64_or);
    }
    if (conditional) {
        w.i64Const(@as(u64, o.insn & 0xf) << 28);
        f.condition(o.a, @enumFromInt(o.insn >> 12 & 0xf));
        w.i64Const(0);
        w.op(.i64_ne);
        w.op(.select);
    }
    end(f, k, o, true);
}

fn shiftUp(w: *Writer, by: u32) void {
    w.i64Const(by);
    w.op(.i64_shl);
}

// Conversions and roundings.

const Mode = enum { nearest, floor, ceil, trunc, away, exact };

/// FRINT*: in single precision, whose integers up to 2^16 are halves again if they were rounded
/// from one. Only FRINTX raises IXC.
fn roundInt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, mode: Mode, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    finite(f, l, &.{X});
    for (0..l.groups()) |g| {
        widen(f, X, g == 1);
        tee(f, A);
        sop(f, switch (mode) {
            .nearest, .exact => .f32x4_nearest,
            .floor => .f32x4_floor,
            .ceil => .f32x4_ceil,
            .trunc, .away => .f32x4_trunc,
        });
        set(f, S);
        if (mode == .away) {
            // One more, with the sign, where the fraction (exact) is a half or more.
            get(f, S);
            get(f, A);
            konst(f, s32(0x8000_0000));
            sop(f, .v128_and);
            konst(f, f32x4(1));
            sop(f, .v128_or);
            sop(f, .f32x4_add);
            get(f, S);
            get(f, A);
            get(f, S);
            sop(f, .f32x4_sub);
            sop(f, .f32x4_abs);
            konst(f, f32x4(0.5));
            sop(f, .f32x4_ge);
            sop(f, .v128_bitselect);
            set(f, S);
        }
        if (mode == .exact) {
            get(f, S);
            get(f, A);
            sop(f, .f32x4_ne);
            if (g == 1) {
                get(f, IX);
                sop(f, .v128_or);
            }
            set(f, IX);
        }
        round(f, l, g == 1, .always);
    }
    finish(f, l, d, .always);
    if (mode == .exact) {
        get(f, IX);
        ef.inexact(f, l.keepWide());
    }
    end(f, k, o, false);
}

/// SCVTF, UCVTF (vector, and AdvSIMD scalar) of 16-bit integers.
fn intToHalf(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    for (0..l.groups()) |g| {
        get(f, X);
        if (g == 1) {
            sop(f, if (unsigned) .i32x4_extend_high_i16x8_u else .i32x4_extend_high_i16x8_s);
        } else sop(f, if (unsigned) .i32x4_extend_low_i16x8_u else .i32x4_extend_low_i16x8_s);
        sop(f, .f32x4_convert_i32x4_s);
        set(f, S);
        round(f, l, g == 1, .is);
    }
    finish(f, l, d, .is);
    end(f, k, o, false);
}

/// SCVTF, UCVTF (to Hd from Wn or Xn): integers from ±2^16 on overflow, so the rest is a small
/// one.
fn scalarFromInt(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, unsigned: bool, d: u5) void {
    const w: *Writer = f.w;
    begin(f, false, true);
    for (0..2) |i| {
        f.push(o.a);
        if (!sf) {
            w.op(.i32_wrap_i64);
            w.op(if (unsigned) .i64_extend_i32_u else .i64_extend_i32_s);
        }
        if (i == 1) break;
        if (!unsigned) {
            w.i64Const(1 << 16);
            w.op(.i64_add);
        }
        w.i64Const(if (unsigned) 1 << 16 else 1 << 17);
        w.op(.i64_ge_u);
        bailIf(f);
    }
    w.op(.i32_wrap_i64);
    sop(f, .i32x4_splat);
    sop(f, .f32x4_convert_i32x4_s);
    set(f, S);
    round(f, .scalar, false, .is);
    finish(f, .scalar, d, .is);
    end(f, k, o, false);
}

/// Leaves for the helper unless the active lanes of A are in the range of a 16-bit integer, or
/// (`wide`) of a 32-bit one: signed, |a| < 2^15 (-2^15 too isn't worth a comparison) or any
/// half; unsigned, above -1 (all are below 2^16).
fn intRange(f: anytype, l: Lanes, unsigned: bool, wide: bool) void {
    if (!unsigned and wide) return;
    get(f, A);
    if (!unsigned) sop(f, .f32x4_abs);
    konst(f, f32x4(if (unsigned) -1 else 0x1p15));
    sop(f, if (unsigned) .f32x4_gt else .f32x4_lt);
    bailUnless(f, l.keepWide());
}

/// Pushes trunc(A) != A.
fn hasFraction(f: anytype) void {
    get(f, A);
    sop(f, .f32x4_trunc);
    get(f, A);
    sop(f, .f32x4_ne);
}

/// FCVTZS, FCVTZU (vector, and AdvSIMD scalar) to 16-bit integers.
fn halfToInt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    finite(f, l, &.{X});
    for (0..l.groups()) |g| {
        widen(f, X, g == 1);
        set(f, A);
        intRange(f, l, unsigned, false);
        get(f, A);
        sop(f, .i32x4_trunc_sat_f32x4_s);
        set(f, if (g == 1) R1 else R);
        hasFraction(f);
        if (g == 1) {
            get(f, IX);
            sop(f, .v128_or);
        }
        set(f, IX);
    }
    get(f, R);
    if (l == .eight) get(f, R1) else konst(f, 0);
    sop(f, if (unsigned) .i16x8_narrow_i32x4_u else .i16x8_narrow_i32x4_s);
    set(f, R);
    store(f, R, d, if (l == .scalar) l.keep() else es.lowBits(128));
    get(f, IX);
    ef.inexact(f, l.keepWide());
    end(f, k, o, false);
}

/// FCVTZS, FCVTZU (from Hn to Wd or Xd).
fn scalarToInt(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, unsigned: bool, n: u5) void {
    const w: *Writer = f.w;
    begin(f, true, true);
    ld(f, n);
    set(f, X);
    finite(f, .scalar, &.{X});
    widen(f, X, false);
    set(f, A);
    intRange(f, .scalar, unsigned, true);
    hasFraction(f);
    ef.inexact(f, es.lowBits(32));
    get(f, A);
    sop(f, .i32x4_trunc_sat_f32x4_s);
    sop(f, .i32x4_extract_lane);
    w.byte(0);
    w.op(if (sf) .i64_extend_i32_s else .i64_extend_i32_u);
    end(f, k, o, true);
}

/// FJCVTZS: for |x| < 2^31 the truncation; Z if converting it back gives the operand, bit for bit
/// (-0 doesn't). The others go to the helper.
fn toInt32Js(f: anytype, k: ir.Ref, o: ir.Simd) void {
    const w: *Writer = f.w;
    begin(f, true, true);
    ld(f, @truncate(o.insn >> 5));
    set(f, X);
    get(f, X);
    sop(f, .f64x2_abs);
    konst(f, es.replicate(@bitCast(@as(f64, 0x1p31)), 64));
    sop(f, .f64x2_lt);
    bailUnless(f, es.lowBits(64));
    get(f, X);
    sop(f, .i32x4_trunc_sat_f64x2_s_zero);
    tee(f, R);
    sop(f, .f64x2_convert_low_i32x4_s);
    tee(f, A);
    get(f, X);
    sop(f, .f64x2_ne);
    ef.inexact(f, es.lowBits(64));
    get(f, R);
    sop(f, .i32x4_extract_lane);
    w.byte(0);
    w.op(.i64_extend_i32_u);
    get(f, A);
    get(f, X);
    sop(f, .i64x2_eq);
    sop(f, .i64x2_extract_lane);
    w.byte(0);
    w.i64Const(1 << (32 + 30)); // NZCV is the upper half
    w.op(.i64_and);
    w.op(.i64_or);
    end(f, k, o, true);
}

// Long multiply-adds and complex numbers.

/// FMLAL, FMLSL and (`upper`) FMLAL2, FMLSL2: `emit_fp.mulAdd` with the factors in single
/// precision.
fn mulAddLong(f: anytype, k: ir.Ref, o: ir.Simd, negate: bool, upper: bool, m: u5, element: ?u32) void {
    const q = o.insn >> 30 & 1 == 1;
    const d: u5 = @truncate(o.insn);
    // The bytes of the factors for the lower half of X and Y.
    const at: u32 = if (!upper) 0 else if (q) 8 else 4;
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*b, i| b.* = @intCast((at + i) % 16);
    for ([_]u5{ @truncate(o.insn >> 5), m }, [_]u32{ X, Y }) |r, i| {
        ld(f, r);
        if (i == Y) if (element) |e| for (&lanes, 0..) |*b, j| {
            b.* = @intCast(2 * e + j % 2);
        };
        if (lanes[0] != 0 or lanes[2] != 2) {
            ld(f, r);
            shuffle(f, lanes);
        }
        set(f, i);
        // Infinities and NaNs, which `widen` makes something from 2^16 on, get the exponent of
        // such in single precision, too: `emit_fp.mulAdd` leaves them to the helper.
        widen(f, i, false);
        tee(f, i);
        get(f, i);
        sop(f, .f32x4_abs);
        konst(f, f32x4(0x1p16));
        sop(f, .f32x4_ge);
        konst(f, s32(0x7f80_0000));
        sop(f, .v128_and);
        sop(f, .v128_or);
        if (negate and i == X) sop(f, .f32x4_neg);
        set(f, i);
    }
    ld(f, d);
    set(f, C);
    ef.mulAdd(f, k, o, .{ .double = false, .bits = if (q) 128 else 64 }, d, false);
}

/// Pushes Vm, or the pair `index` of its elements in every pair, times i^`turns` (rotated by as
/// many quarters): (re, im), (-im, re), (-re, -im), (im, -re). `size` is the lanes'.
fn rotated(f: anytype, size: u32, m: u5, turns: u2, index: ?u32) void {
    const eb: u32 = @as(u32, 1) << @intCast(size);
    const esize = 8 * eb;
    ld(f, m);
    if (index != null or turns & 1 == 1) {
        ld(f, m);
        var lanes: [16]u8 = undefined;
        for (&lanes, 0..) |*b, i| {
            const at = if (index) |x| 2 * eb * x + i % (2 * eb) else i;
            b.* = @intCast(if (turns & 1 == 1) at ^ eb else at);
        }
        shuffle(f, lanes);
    }
    const sign = es.replicate(@as(u64, 1) << @intCast(esize - 1), esize);
    // The real parts are the even lanes.
    const re = if (size == 3) es.lowBits(64) else es.replicate((@as(u64, 1) << @intCast(esize)) - 1, 2 * esize);
    const negated = switch (turns) {
        0 => return,
        1 => sign & re,
        2 => sign,
        3 => sign & ~re,
    };
    konst(f, negated);
    sop(f, .v128_xor);
}

/// FCMLA as a multiply-add: C = Vd, X = the real (or for an odd number of turns the imaginary)
/// parts of Vn in both lanes of the pairs, Y = Vm turned.
fn complexMulAdd(f: anytype, k: ir.Ref, o: ir.Simd, size: u32, turns: u2, m: u5, index: ?u32) void {
    const q = o.insn >> 30 & 1 == 1;
    const n: u5 = @truncate(o.insn >> 5);
    const d: u5 = @truncate(o.insn);
    const eb: u32 = @as(u32, 1) << @intCast(size);
    ld(f, n);
    ld(f, n);
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*b, i| b.* = @intCast(if (turns & 1 == 1) i | eb else i & ~eb);
    shuffle(f, lanes);
    set(f, X);
    rotated(f, size, m, turns, index);
    set(f, Y);
    ld(f, d);
    set(f, C);
    switch (size) {
        1 => mulAdd(f, k, o, .of(false, q), d),
        2 => ef.mulAdd(f, k, o, .{ .double = false, .bits = if (q) 128 else 64 }, d, false),
        else => ef.mulAdd(f, k, o, .{ .double = true, .bits = 128 }, d, false),
    }
}

/// FCADD: Vn + Vm turned.
fn complexAdd(f: anytype, k: ir.Ref, o: ir.Simd, size: u32, turns: u2, m: u5) void {
    const q = o.insn >> 30 & 1 == 1;
    const n: u5 = @truncate(o.insn >> 5);
    const d: u5 = @truncate(o.insn);
    rotated(f, size, m, turns, null);
    set(f, Y);
    if (size == 1) {
        ld(f, n);
        set(f, X);
        arith(f, k, o, .of(false, q), .add, d);
    } else ef.arith(f, k, o, .{ .double = size == 3, .bits = if (q) 128 else 64 }, .add, n, m, d, true);
}

// Instruction decoding: of the encodings that `simd.classify` lets through.

/// X = Vn, Y = Vm.
fn loadOperands(f: anytype, n: u5, m: u5) void {
    ld(f, n);
    set(f, X);
    ld(f, m);
    set(f, Y);
}

/// Three same, half precision: `a64/simd.zig threeSameFp`'s keys.
fn threeSame(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, u: bool, m: u5) bool {
    const insn = o.insn;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    const a = insn >> 23 & 1;
    const key = @as(u32, @intFromBool(u)) << 4 | a << 3 | (insn >> 11 & 7);
    switch (key) {
        0b0_0_010, 0b0_1_010, 0b1_1_010, 0b0_0_011, 0b1_0_011, 0b1_0_111 => {
            loadOperands(f, n, m);
            arith(f, k, o, l, switch (key) {
                0b0_0_010 => .add,
                0b0_1_010 => .sub,
                0b1_1_010 => .abd,
                0b0_0_011, 0b1_0_011 => .mul, // FMULX, FMUL
                else => .div,
            }, d);
        },
        0b0_0_001, 0b0_1_001 => { // FMLA, FMLS
            loadOperands(f, n, m);
            if (a == 1) flipSign(f, X);
            ld(f, d);
            set(f, C);
            mulAdd(f, k, o, l, d);
        },
        0b0_0_000, 0b0_0_110, 0b0_1_000, 0b0_1_110 => { // FMAXNM, FMAX, FMINNM, FMIN
            loadOperands(f, n, m);
            minMax(f, k, o, l, a == 0, d);
        },
        // FADDP, FMAXNMP, FMAXP, FMINNMP, FMINP.
        0b1_0_010, 0b1_0_000, 0b1_0_110, 0b1_1_000, 0b1_1_110 => {
            const evens, const odds = es.pairs(l == .eight, 1);
            for ([_]u32{ X, Y }, [_][16]u8{ evens, odds }) |i, lanes| {
                ld(f, n);
                ld(f, m);
                shuffle(f, lanes);
                set(f, i);
            }
            if (key == 0b1_0_010) arith(f, k, o, l, .add, d) else minMax(f, k, o, l, a == 0, d);
        },
        0b0_0_100 => compare(f, k, o, l, .eq, false, n, m, d),
        0b1_0_100 => compare(f, k, o, l, .ge, false, n, m, d),
        0b1_1_100 => compare(f, k, o, l, .gt, false, n, m, d),
        0b1_0_101 => compare(f, k, o, l, .ge, true, n, m, d),
        0b1_1_101 => compare(f, k, o, l, .gt, true, n, m, d),
        else => return false, // FRECPS, FRSQRTS
    }
    return true;
}

fn flipSign(f: anytype, i: u32) void {
    get(f, i);
    konst(f, h16(0x8000));
    sop(f, .v128_xor);
    set(f, i);
}

/// Two-register miscellaneous, half precision: `a64/simd.zig twoRegMiscFp`'s keys.
fn twoRegMisc(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, u: bool) bool {
    const insn = o.insn;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    switch (@as(u32, @intFromBool(u)) << 6 | (insn >> 23 & 1) << 5 | (insn >> 12 & 0x1f)) {
        0b0_1_01111, 0b1_1_01111 => { // FABS, FNEG
            f.w.local(.local_get, emit.state_local);
            ld(f, n);
            konst(f, h16(0x8000));
            sop(f, if (u) .v128_xor else .v128_andnot);
            if (l != .eight) {
                konst(f, l.keep());
                sop(f, .v128_and);
            }
            f.storeV(d);
            f.noResult(k);
        },
        0b1_1_11111 => sqrt(f, k, o, l, n, d),
        0b0_0_11101, 0b1_0_11101 => intToHalf(f, k, o, l, u, n, d),
        0b0_1_11011, 0b1_1_11011 => halfToInt(f, k, o, l, u, n, d),
        0b0_0_11000 => roundInt(f, k, o, l, .nearest, n, d), // FRINTN
        0b0_0_11001 => roundInt(f, k, o, l, .floor, n, d), // FRINTM
        0b0_1_11000 => roundInt(f, k, o, l, .ceil, n, d), // FRINTP
        0b0_1_11001 => roundInt(f, k, o, l, .trunc, n, d), // FRINTZ
        0b1_0_11000 => roundInt(f, k, o, l, .away, n, d), // FRINTA
        0b1_0_11001 => roundInt(f, k, o, l, .exact, n, d), // FRINTX
        0b1_1_11001 => roundInt(f, k, o, l, .nearest, n, d), // FRINTI (round to nearest here)
        0b0_1_01100 => compare(f, k, o, l, .gt, false, n, null, d),
        0b0_1_01101 => compare(f, k, o, l, .eq, false, n, null, d),
        0b0_1_01110 => compare(f, k, o, l, .lt, false, n, null, d),
        0b1_1_01100 => compare(f, k, o, l, .ge, false, n, null, d),
        0b1_1_01101 => compare(f, k, o, l, .le, false, n, null, d),
        else => return false,
    }
    return true;
}

/// FADDP, FMAXP, FMINP, FMAXNMP, FMINNMP (Hd, Vn.2H).
fn scalarPairwise(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    const opcode = insn >> 12 & 0x1f;
    if (opcode != 0b01100 and opcode != 0b01111 and opcode != 0b01101) return false;
    ld(f, n);
    tee(f, X);
    shift(f, .i32x4_shr_u, 16); // lane 1
    set(f, Y);
    if (opcode == 0b01101) arith(f, k, o, .scalar, .add, d) else minMax(f, k, o, .scalar, insn >> 23 & 1 == 0, d);
    return true;
}

/// FMUL, FMULX, FMLA, FMLS (half precision), FMLAL, FMLSL, FMLAL2, FMLSL2 and FCMLA by element.
fn indexed(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, u: bool) bool {
    const insn = o.insn;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    const size = insn >> 22 & 3;
    const opcode = insn >> 12 & 0xf;
    const h = insn >> 11 & 1;
    const lane = h << 2 | (insn >> 20 & 3); // H:L:M
    const m: u5 = @truncate(insn >> 16 & 0xf);
    switch (@as(u32, @intFromBool(u)) << 4 | opcode) {
        0b1_0001, 0b1_0011, 0b1_0101, 0b1_0111 => {
            if (l == .scalar) return false;
            const lo = insn >> 21 & 1;
            const index = if (size == 1) h << 1 | lo else h;
            complexMulAdd(f, k, o, size, @truncate(opcode >> 1), @truncate(insn >> 16), index);
        },
        0b0_0000, 0b0_0100, 0b1_1000, 0b1_1100 => {
            if (l == .scalar or size != 2) return false;
            mulAddLong(f, k, o, opcode & 0b0100 != 0, u, m, lane);
        },
        0b0_1001, 0b1_1001, 0b0_0001, 0b0_0101 => {
            if (size != 0) return false;
            ld(f, m);
            ld(f, m);
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*b, i| b.* = @intCast(2 * lane + i % 2);
            shuffle(f, lanes);
            set(f, Y);
            ld(f, n);
            set(f, X);
            if (opcode == 0b1001) {
                arith(f, k, o, l, .mul, d);
            } else {
                if (opcode == 0b0101) flipSign(f, X);
                ld(f, d);
                set(f, C);
                mulAdd(f, k, o, l, d);
            }
        },
        else => return false,
    }
    return true;
}

/// Pushes the low 16 bits of Vn (an i64).
fn loadScalar(f: anytype, n: u5) void {
    ld(f, n);
    sop(f, .i64x2_extract_lane);
    f.w.byte(0);
    f.w.i64Const(0xffff);
    f.w.op(.i64_and);
}

/// Scalar half precision, and FJCVTZS (`emit_fp.scalarFp` has the conversions between formats).
fn scalarFp(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const w: *Writer = f.w;
    if (insn >> 10 == 0x1e7e_0000 >> 10) {
        toInt32Js(f, k, o);
        return true;
    }
    if (insn >> 29 & 1 == 1 or insn >> 22 & 3 != 3) return false;
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    if (insn >> 24 & 1 == 1) {
        // FMADD, FMSUB, FNMADD, FNMSUB: C = ±Ha, X = ±Hn.
        const o1 = insn >> 21 & 1 == 1;
        const o0 = insn >> 15 & 1 == 1;
        loadOperands(f, n, m);
        if (o0 != o1) flipSign(f, X);
        ld(f, @truncate(insn >> 10));
        set(f, C);
        if (o1) flipSign(f, C);
        mulAdd(f, k, o, .scalar, d);
        return true;
    }
    if (insn >> 21 & 1 == 0) return false; // fixed-point
    if (insn >> 10 & 0x3f == 0) {
        const sf = insn >> 31 == 1;
        switch (insn >> 16 & 0x1f) { // rmode, opcode
            0b00_110 => { // FMOV Wd or Xd, Hn
                loadScalar(f, n);
                f.result(k);
            },
            0b00_111 => { // FMOV Hd, Wn or Xn
                w.local(.local_get, emit.state_local);
                f.push(o.a);
                w.i64Const(0xffff);
                w.op(.i64_and);
                ef.storeScalar(f, d);
                f.noResult(k);
            },
            0b00_010, 0b00_011 => scalarFromInt(f, k, o, sf, m & 1 == 1, d),
            0b11_000, 0b11_001 => scalarToInt(f, k, o, sf, m & 1 == 1, n),
            else => return false,
        }
        return true;
    }
    if (insn >> 10 & 0x1f == 0b10000) {
        switch (insn >> 15 & 0x3f) {
            0b000000, 0b000001, 0b000010 => |opcode| { // FMOV, FABS, FNEG
                w.local(.local_get, emit.state_local);
                loadScalar(f, n);
                if (opcode != 0) {
                    w.i64Const(if (opcode == 1) 0x7fff else 0x8000);
                    w.op(if (opcode == 1) .i64_and else .i64_xor);
                }
                ef.storeScalar(f, d);
                f.noResult(k);
            },
            0b000011 => sqrt(f, k, o, .scalar, n, d),
            0b001000 => roundInt(f, k, o, .scalar, .nearest, n, d), // FRINTN
            0b001001 => roundInt(f, k, o, .scalar, .ceil, n, d), // FRINTP
            0b001010 => roundInt(f, k, o, .scalar, .floor, n, d), // FRINTM
            0b001011 => roundInt(f, k, o, .scalar, .trunc, n, d), // FRINTZ
            0b001100 => roundInt(f, k, o, .scalar, .away, n, d), // FRINTA
            0b001110 => roundInt(f, k, o, .scalar, .exact, n, d), // FRINTX
            0b001111 => roundInt(f, k, o, .scalar, .nearest, n, d), // FRINTI (round to nearest here)
            else => return false,
        }
        return true;
    }
    if (insn >> 10 & 0xf == 0b1000) {
        // FCMP, FCMPE.
        compareFlags(f, k, o, n, if (insn >> 3 & 1 == 1) null else m, false);
        return true;
    }
    if (insn >> 10 & 7 == 0b100) {
        // FMOV (immediate).
        w.local(.local_get, emit.state_local);
        w.i64Const(simd.fpExpandImm(insn >> 13 & 0xff, 16));
        ef.storeScalar(f, d);
        f.noResult(k);
        return true;
    }
    switch (insn >> 10 & 3) {
        0b01 => compareFlags(f, k, o, n, m, true), // FCCMP, FCCMPE
        0b10 => {
            loadOperands(f, n, m);
            switch (insn >> 12 & 0xf) {
                0b0000 => arith(f, k, o, .scalar, .mul, d),
                0b0001 => arith(f, k, o, .scalar, .div, d),
                0b0010 => arith(f, k, o, .scalar, .add, d),
                0b0011 => arith(f, k, o, .scalar, .sub, d),
                0b0100, 0b0110 => minMax(f, k, o, .scalar, true, d),
                0b0101, 0b0111 => minMax(f, k, o, .scalar, false, d),
                0b1000 => arith(f, k, o, .scalar, .nmul, d),
                else => unreachable,
            }
        },
        0b11 => { // FCSEL
            w.local(.local_get, emit.state_local);
            loadScalar(f, n);
            loadScalar(f, m);
            f.condition(o.a, @enumFromInt(insn >> 12 & 0xf));
            w.i64Const(0);
            w.op(.i64_ne);
            w.op(.select);
            ef.storeScalar(f, d);
            f.noResult(k);
        },
        else => return false,
    }
    return true;
}

test "inlining covers the common half precision and complex instructions" {
    // Encodings from llvm-mc.
    for ([_]u32{
        0x4e42_1420, // fadd v0.8h, v1.8h, v2.8h
        0x0ec2_1420, // fsub v0.4h, v1.4h, v2.4h
        0x6ec2_1420, // fabd v0.8h, v1.8h, v2.8h
        0x6e42_1c20, // fmul v0.8h, v1.8h, v2.8h
        0x5e42_1c20, // fmulx h0, h1, h2
        0x6e42_3c20, // fdiv v0.8h, v1.8h, v2.8h
        0x6e42_1420, // faddp v0.8h, v1.8h, v2.8h
        0x2e42_0420, // fmaxnmp v0.4h, v1.4h, v2.4h
        0x4e42_0c20, // fmla v0.8h, v1.8h, v2.8h
        0x0ec2_0c20, // fmls v0.4h, v1.4h, v2.4h
        0x4f32_1820, // fmla v0.8h, v1.8h, v2.h[7]
        0x5f32_5020, // fmls h0, h1, v2.h[3]
        0x0f02_9020, // fmul v0.4h, v1.4h, v2.h[0]
        0x7f12_9820, // fmulx h0, h1, v2.h[5]
        0x4e42_0420, // fmaxnm v0.8h, v1.8h, v2.8h
        0x4ec2_3420, // fmin v0.8h, v1.8h, v2.8h
        0x4e42_2420, // fcmeq v0.8h, v1.8h, v2.8h
        0x7e42_2420, // fcmge h0, h1, h2
        0x6ec2_2c20, // facgt v0.8h, v1.8h, v2.8h
        0x6ef8_d820, // fcmle v0.8h, v1.8h, #0.0
        0x5ef8_e820, // fcmlt h0, h1, #0.0
        0x4ef8_f820, // fabs v0.8h, v1.8h
        0x2ef8_f820, // fneg v0.4h, v1.4h
        0x6ef9_f820, // fsqrt v0.8h, v1.8h
        0x4e79_d820, // scvtf v0.8h, v1.8h
        0x7e79_d820, // ucvtf h0, h1
        0x4ef9_b820, // fcvtzs v0.8h, v1.8h
        0x7ef9_b820, // fcvtzu h0, h1
        0x6e79_8820, // frinta v0.8h, v1.8h
        0x2e79_9820, // frintx v0.4h, v1.4h
        0x4f03_ff00, // fmov v0.8h, #1.5
        0x5e30_d820, // faddp h0, v1.2h
        0x5eb0_c820, // fminnmp h0, v1.2h
        0x1ee2_2820, // fadd h0, h1, h2
        0x1ee2_8820, // fnmul h0, h1, h2
        0x1ee2_1820, // fdiv h0, h1, h2
        0x1ee2_7820, // fminnm h0, h1, h2
        0x1ee1_c020, // fsqrt h0, h1
        0x1ee0_c020, // fabs h0, h1
        0x1ee1_4020, // fneg h0, h1
        0x1ee0_4020, // fmov h0, h1
        0x1ef0_1000, // fmov h0, #-2.0
        0x1ee4_4020, // frintn h0, h1
        0x1ee5_c020, // frintz h0, h1
        0x1fc2_0c20, // fmadd h0, h1, h2, h3
        0x1fe2_8c20, // fnmsub h0, h1, h2, h3
        0x1ee2_2020, // fcmp h1, h2
        0x1ee0_2038, // fcmpe h1, #0.0
        0x1ee2_1424, // fccmp h1, h2, #4, ne
        0x1ee2_4c20, // fcsel h0, h1, h2, mi
        0x1ee7_0020, // fmov h0, w1
        0x9ee6_0020, // fmov x0, h1
        0x1ee2_0020, // scvtf h0, w1
        0x9ee3_0020, // ucvtf h0, x1
        0x9ef8_0020, // fcvtzs x0, h1
        0x1ef9_0020, // fcvtzu w0, h1
        0x4e22_ec20, // fmlal v0.4s, v1.4h, v2.4h
        0x6ea2_cc20, // fmlsl2 v0.4s, v1.4h, v2.4h
        0x2fb2_8820, // fmlal2 v0.2s, v1.2h, v2.h[7]
        0x4f82_4020, // fmlsl v0.4s, v1.4h, v2.h[0]
        0x6e42_e420, // fcadd v0.8h, v1.8h, v2.8h, #90
        0x6e82_f420, // fcadd v0.4s, v1.4s, v2.4s, #270
        0x6ec2_e420, // fcadd v0.2d, v1.2d, v2.2d, #90
        0x2e42_c420, // fcmla v0.4h, v1.4h, v2.4h, #0
        0x6e82_cc20, // fcmla v0.4s, v1.4s, v2.4s, #90
        0x6ec2_dc20, // fcmla v0.2d, v1.2d, v2.2d, #270
        0x6f62_3820, // fcmla v0.8h, v1.8h, v2.h[3], #90
        0x6f82_5820, // fcmla v0.4s, v1.4s, v2.s[1], #180
        0x1e7e_0020, // fjcvtzs w0, d1
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        try std.testing.expect(try inlined(insn));
    }
    // Rare, so the helper does them.
    for ([_]u32{
        0x4ef9_d820, // frecpe v0.8h, v1.8h
        0x5ec2_3c20, // frsqrts h0, h1, h2
        0x5ef9_f820, // frecpx h0, h1
        0x4e30_f820, // fmaxv h0, v1.8h
        0x6e79_a820, // fcvtnu v0.8h, v1.8h
        0x1ee8_0020, // fcvtps w0, h1
        0x4f1d_e420, // scvtf v0.8h, v1.8h, #3
        0x1ed8_f020, // fcvtzs w0, h1, #4
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        try std.testing.expect(!try inlined(insn));
    }
}

test "every form is valid code" {
    var prng: std.Random.DefaultPrng = .init(0x1f16);
    const r = prng.random();
    var seen: u32 = 0;
    for (0..400_000) |_| {
        const insn = r.int(u32) & 0xffff_fc00 | 0x0e00_0020;
        if (insn >> 25 & 7 != 0b111) continue;
        _ = simd.classify(insn) catch continue;
        var buf: [4 * es.max_inline_bytes]u8 = undefined;
        var w: Writer = .{ .buf = &buf };
        var t: es.Probe = .{ .w = &w };
        t.layout.fma = r.boolean(); // FMLAL's and FCMLA's
        if (!emitInline(&t, 1, .{ .insn = insn, .a = 0 })) continue;
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        try std.testing.expect(!w.overflow and w.len <= es.max_inline_bytes);
        try es.validateProbe(w.written());
        seen += 1;
    }
    try std.testing.expect(seen > 5000);
}

/// Whether `emit_simd.emitOp` emits `insn` inline, as valid code of at most
/// `es.max_inline_bytes`.
fn inlined(insn: u32) !bool {
    _ = try simd.classify(insn);
    var buf: [4 * es.max_inline_bytes]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    var t: es.Probe = .{ .w = &w };
    if (!ef.emitInline(&t, 1, .{ .insn = insn, .a = 0 })) {
        try std.testing.expectEqual(0, w.len);
        es.emitOp(&t, 1, .{ .insn = insn, .a = 0 });
        if (t.helped) return false;
    }
    try std.testing.expect(!w.overflow and w.len <= es.max_inline_bytes);
    try es.validateProbe(w.written());
    return true;
}

/// `round` on one lane (`.is`): the half and the flags, or null where the inline code takes the
/// helper.
fn roundModel(s: f32) ?struct { u16, u32 } {
    const a = @abs(s);
    if (!(a < 65520)) return null;
    const e = @max(@as(u32, @bitCast(a)) & 0x7f80_0000, @as(u32, @bitCast(@as(f32, 0x1p-14))));
    const big: f32 = @bitCast(e + (13 << 23));
    const t = a + big;
    const h = (e >> 13) + (@as(u32, @bitCast(t)) - @as(u32, @bitCast(big))) - (113 << 10);
    const flags: u32 = if (t - big == a) 0 else if (a < 0x1p-14) fp.ixc | fp.ufc else fp.ixc;
    return .{ @intCast(h | (@as(u32, @bitCast(s)) >> 16 & 0x8000)), flags };
}

test "rounding to half precision is the Arm ARM's" {
    // Every half, the singles around it and those around the middle to the next one.
    for (0..0x7c00) |h| for ([_]u32{ 0, 1, 2, 0xfff, 0x1000, 0x1001, 0x1ffe, 0x1fff }) |delta| for ([_]u32{ 0, 1 << 31 }) |sign| {
        var env: fp.Env = .{ .fpcr = 0 };
        // (Denormals are denser in single precision: any single between them will do.)
        const x = fp.convert(u32, u16, @intCast(h), &env, .tie_even) + delta | sign;
        const want = fp.convert(u16, u32, x, &env, .tie_even);
        const got = roundModel(@bitCast(x)) orelse {
            try std.testing.expectEqual(0x7c00, want & 0x7fff);
            continue;
        };
        try std.testing.expectEqual(.{ want, env.flags }, got);
    };
}

/// `mulAdd` on one lane.
fn mulAddModel(addend: f32, x: f32, y: f32) ?struct { u16, u32 } {
    const p = x * y;
    const s = addend + p;
    const v = s - addend;
    const err = (addend - (s - v)) + (p - v);
    var bits: u32 = @bitCast(s);
    if (err != 0 and bits & 1 == 0) bits +%= if (std.math.signbit(s) == std.math.signbit(err)) 1 else std.math.maxInt(u32);
    return roundModel(@bitCast(bits));
}

test "the half precision multiply-add rounds once" {
    var prng: std.Random.DefaultPrng = .init(0xf3a);
    const r = prng.random();
    var twice: u32 = 0;
    for (0..2_000_000) |i| {
        var o: [3]u16 = undefined;
        var wide: [3]f32 = undefined;
        for (&o, &wide) |*x, *v| {
            x.* = r.int(u16) & 0xfbff;
            // Often of few bits, for sums near the middle between halves.
            if (i % 2 == 0) x.* &= ~@as(u16, 0x3f) | @as(u16, 1) << r.int(u3);
            var env: fp.Env = .{ .fpcr = 0 };
            v.* = @bitCast(fp.convert(u32, u16, x.*, &env, .tie_even));
        }
        var env: fp.Env = .{ .fpcr = 0 };
        const want = fp.mulAdd(u16, o[0], o[1], o[2], &env);
        const got = mulAddModel(wide[0], wide[1], wide[2]) orelse {
            try std.testing.expectEqual(0x7c00, want & 0x7fff);
            continue;
        };
        errdefer std.debug.print("{any} {any} {any}\n", .{ o, got, want });
        try std.testing.expectEqual(.{ want, env.flags }, got);
        if ((roundModel(wide[0] + wide[1] * wide[2]) orelse continue)[0] != want) twice += 1;
    }
    try std.testing.expect(twice > 0); // what the rounding to odd is for
}
