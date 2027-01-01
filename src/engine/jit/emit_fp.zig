//! FP instructions that the JIT emits as wasm SIMD instead of calling the engine's helper:
//! scalar FP moves, and single and double precision arithmetic, compares and conversions
//! (fixed point too, and to and from IEEE half precision), FCCMP, the reciprocal (square root)
//! estimates and steps, scalar and vector. Scalars use lane 0 of a vector operation: one code
//! path for both.
//!
//! Wasm floats round to nearest and raise no flags, so FP arithmetic is inline only on the fast
//! path of cpu/fp_fast.zig, and gives the same results and FPSR flags as cpu/fp.zig:
//! - A guard on FPCR (round to nearest, no flush to zero; `fp_fast.applies`; IEEE half
//!   precision) comes first.
//! - Then a lane check: every active lane must be in the range where the host's result is the
//!   architecture's and the inexactness test below is exact. NaN and infinite operands or results,
//!   overflow and underflow, division by zero and invalid operations fail it.
//! - Inexact (IXC) is detected as in cpu/fp_fast.zig: Fast2Sum for sums, products of single
//!   precision values in double precision, Dekker's exact product for double precision, TwoSum
//!   for the single precision multiply-add, and conversions back.
//! - If either fails, nothing has been written yet, and the instruction goes to the helper
//!   (which still has the fast path in software for the cases inside its ranges).
//!
//! The multiply-adds are the host's own where its relaxed SIMD has one that rounds once
//! (`mulAddFused`; web/jit.js finds out), else emulated. The results are the same bit by bit, so
//! nothing outside the regions depends on which it is.
//!
//! The interpreter (check mode's reference) keeps the software path, so check mode compares the
//! two.
//!
//! Half precision arithmetic, the complex numbers' instructions and FJCVTZS are
//! jit/emit_fp16.zig, integer and data movement instructions jit/emit_simd.zig.

const std = @import("std");
const emit = @import("emit.zig");
const ir = @import("../ir/ir.zig");
const simd = @import("../cpu/a64/simd.zig");
const fp = @import("../cpu/fp.zig");
const es = @import("emit_simd.zig");
const fp16 = @import("emit_fp16.zig");
const Op = es.Op;
const Writer = emit.Writer;

/// Emits `simd` op `k` inline if it is an FP instruction done here; returns false (having
/// emitted nothing) otherwise.
pub fn emitInline(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    if (insn >> 25 & 7 != 0b111) return false;
    if (fp16.emitInline(f, k, o)) return true;
    if (insn >> 28 & 1 == 1) {
        if (insn >> 30 & 1 == 0) return scalarFp(f, k, o);
        // AdvSIMD scalar FP: the vector forms on one element (the encodings are the vector ones
        // with Q set; `classify` only lets the scalar instructions through).
        if (insn >> 31 != 0) return false;
        return vectorFp(f, k, o, true);
    }
    if (insn >> 31 != 0) return false;
    return vectorFp(f, k, o, false);
}

/// The active lanes of an operation: single or double precision, in the low `bits` bits
/// (32 or 64 for scalars, 64 or 128 for vectors).
pub const Lanes = struct {
    double: bool,
    bits: u32,

    fn esize(l: Lanes) u32 {
        return if (l.double) 64 else 32;
    }

    fn keep(l: Lanes) u128 {
        return es.lowBits(l.bits);
    }

    fn op(l: Lanes, x: FOp) Op {
        return if (l.double) x.f64x2() else x.f32x4();
    }

    /// `x` in every lane.
    fn splat(l: Lanes, x: f64) u128 {
        const bits: u64 = if (l.double) @bitCast(x) else @as(u32, @bitCast(@as(f32, @floatCast(x))));
        return es.replicate(bits, l.esize());
    }

    fn splatBits(l: Lanes, v: u64) u128 {
        return es.replicate(v, l.esize());
    }
};

const FOp = enum {
    add,
    sub,
    mul,
    div,
    sqrt,
    abs,
    neg,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    min,
    max,
    trunc,
    nearest,
    floor,
    ceil,

    fn f32x4(x: FOp) Op {
        return switch (x) {
            .add => .f32x4_add,
            .sub => .f32x4_sub,
            .mul => .f32x4_mul,
            .div => .f32x4_div,
            .sqrt => .f32x4_sqrt,
            .abs => .f32x4_abs,
            .neg => .f32x4_neg,
            .eq => .f32x4_eq,
            .ne => .f32x4_ne,
            .lt => .f32x4_lt,
            .gt => .f32x4_gt,
            .le => .f32x4_le,
            .ge => .f32x4_ge,
            .min => .f32x4_min,
            .max => .f32x4_max,
            .trunc => .f32x4_trunc,
            .nearest => .f32x4_nearest,
            .floor => .f32x4_floor,
            .ceil => .f32x4_ceil,
        };
    }

    fn f64x2(x: FOp) Op {
        return switch (x) {
            .add => .f64x2_add,
            .sub => .f64x2_sub,
            .mul => .f64x2_mul,
            .div => .f64x2_div,
            .sqrt => .f64x2_sqrt,
            .abs => .f64x2_abs,
            .neg => .f64x2_neg,
            .eq => .f64x2_eq,
            .ne => .f64x2_ne,
            .lt => .f64x2_lt,
            .gt => .f64x2_gt,
            .le => .f64x2_le,
            .ge => .f64x2_ge,
            .min => .f64x2_min,
            .max => .f64x2_max,
            .trunc => .f64x2_trunc,
            .nearest => .f64x2_nearest,
            .floor => .f64x2_floor,
            .ceil => .f64x2_ceil,
        };
    }
};

// v128 scratch locals.
pub const X = 0;
pub const Y = 1;
pub const R = 2;
pub const C = 3;
// Dekker's product, and the multiply-add's halves.
pub const T0 = 4;
pub const T1 = 5;
pub const T2 = 6;
pub const T3 = 7;
pub const T4 = 8;
pub const T5 = 9;
pub const OK = 10;
pub const IX = 11;

// Emission helpers. Those called for every wasm operation are never inlined: that would make the
// engine 14 % larger, and regions aren't emitted faster with it.

pub noinline fn get(f: anytype, i: u32) void {
    f.w.local(.local_get, f.vlocal(i));
}

pub noinline fn set(f: anytype, i: u32) void {
    f.w.local(.local_set, f.vlocal(i));
}

pub noinline fn tee(f: anytype, i: u32) void {
    f.w.local(.local_tee, f.vlocal(i));
}

pub noinline fn sop(f: anytype, o: Op) void {
    es.op(f.w, o);
}

noinline fn fop(f: anytype, l: Lanes, x: FOp) void {
    es.op(f.w, l.op(x));
}

pub noinline fn konst(f: anytype, c: u128) void {
    es.constant(f.w, c);
}

pub fn ld(f: anytype, n: u5) void {
    f.getV(n);
}

/// Pushes |local i| < `x` (a lane mask; false for NaNs).
fn absBelow(f: anytype, l: Lanes, i: u32, x: f64) void {
    get(f, i);
    fop(f, l, .abs);
    konst(f, l.splat(x));
    fop(f, l, .lt);
}

/// Pushes `lo` <= |local i| <= `hi`.
fn absWithin(f: anytype, l: Lanes, i: u32, lo: f64, hi: f64) void {
    get(f, i);
    fop(f, l, .abs);
    konst(f, l.splat(lo));
    fop(f, l, .ge);
    get(f, i);
    fop(f, l, .abs);
    konst(f, l.splat(hi));
    fop(f, l, .le);
    sop(f, .v128_and);
}

/// Pushes local i == 0 (either sign).
fn isZero(f: anytype, l: Lanes, i: u32) void {
    get(f, i);
    konst(f, 0);
    fop(f, l, .eq);
}

/// Pushes local i is not a NaN.
fn notNaN(f: anytype, l: Lanes, i: u32) void {
    get(f, i);
    get(f, i);
    fop(f, l, .eq);
}

/// Opens the fallback structure: `block [i64] (block (guard) ...`. Inside, `bail*` leave for
/// the helper; `end` closes it.
pub fn begin(f: anytype, result: bool, fpcr_guard: bool) void {
    const w: *Writer = f.w;
    w.op(.block);
    w.byte(if (result) @intFromEnum(emit.ValType.i64) else emit.void_block);
    w.op(.block);
    w.byte(emit.void_block);
    if (fpcr_guard) {
        f.fpcrSlow();
        bailIf(f);
    }
}

/// Leaves for the helper if the i32 on the stack is non-zero.
pub fn bailIf(f: anytype) void {
    f.w.op(.br_if);
    f.w.uleb(0);
}

/// Leaves for the helper unless every lane in `keep` of the mask on the stack is set.
pub fn bailUnless(f: anytype, keep: u128) void {
    notAll(f, keep);
    bailIf(f);
}

/// As `bailUnless`, inside `levels` more blocks.
fn bailUnlessIn(f: anytype, keep: u128, levels: u32) void {
    notAll(f, keep);
    f.w.op(.br_if);
    f.w.uleb(levels);
}

/// Pushes non-zero unless every lane in `keep` of the mask on the stack is set.
fn notAll(f: anytype, keep: u128) void {
    sop(f, .v128_not);
    if (keep != std.math.maxInt(u128)) {
        konst(f, keep);
        sop(f, .v128_and);
    }
    sop(f, .v128_any_true);
}

/// Closes the structure: the fast path's end (with its result on the stack, if any), then the
/// helper call.
pub fn end(f: anytype, k: ir.Ref, o: ir.Simd, result: bool) void {
    const w: *Writer = f.w;
    w.op(.br);
    w.uleb(1);
    w.op(.end);
    f.helper(o);
    if (!result) w.op(.drop);
    w.op(.end);
    if (result) f.result(k) else f.noResult(k);
}

/// Raises IXC if any lane in `keep` of the mask on the stack is set.
pub fn inexact(f: anytype, keep: u128) void {
    if (keep != std.math.maxInt(u128)) {
        konst(f, keep);
        sop(f, .v128_and);
    }
    f.raise(.ixc);
}

/// Vd = local i (its bits outside `keep` cleared).
pub fn store(f: anytype, i: u32, d: u5, keep: u128) void {
    f.w.local(.local_get, emit.state_local);
    get(f, i);
    if (keep != std.math.maxInt(u128)) {
        konst(f, keep);
        sop(f, .v128_and);
    }
    f.storeV(d);
}

/// Pushes the f64x2 of the low (or `high`) two single precision lanes of local i.
fn promote(f: anytype, i: u32, high: bool) void {
    get(f, i);
    if (high) {
        get(f, i);
        es.op(f.w, .i8x16_shuffle);
        f.w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15 });
    }
    sop(f, .f64x2_promote_low_f32x4);
}

/// The lanes that count in a double precision mask computed from the promoted single precision
/// lanes of `l` (by `promotedCheck`, or both halves or'ed): only lane 0 for a scalar.
fn halvesKeep(l: Lanes) u128 {
    return if (l.bits == 32) es.lowBits(64) else std.math.maxInt(u128);
}

/// Pushes Dekker's error of local a * local b (whose rounded product is local p): the exact
/// product is p + error. Uses T0-T3.
fn dekkerError(f: anytype, a: u32, b: u32, p: u32) void {
    const l: Lanes = .{ .double = true, .bits = 128 };
    split(f, a, T0, T1);
    split(f, b, T2, T3);
    // al*bl - (((p - ah*bh) - al*bh) - ah*bl)
    get(f, T1);
    get(f, T3);
    fop(f, l, .mul);
    get(f, p);
    get(f, T0);
    get(f, T2);
    fop(f, l, .mul);
    fop(f, l, .sub);
    get(f, T1);
    get(f, T2);
    fop(f, l, .mul);
    fop(f, l, .sub);
    get(f, T0);
    get(f, T3);
    fop(f, l, .mul);
    fop(f, l, .sub);
    fop(f, l, .sub);
}

/// Veltkamp's split of local x into locals hi and lo.
fn split(f: anytype, x: u32, hi: u32, lo: u32) void {
    const l: Lanes = .{ .double = true, .bits = 128 };
    konst(f, l.splat(134217729.0));
    get(f, x);
    fop(f, l, .mul);
    tee(f, hi); // c
    get(f, hi);
    get(f, x);
    fop(f, l, .sub);
    fop(f, l, .sub);
    tee(f, hi); // c - (c - x)
    get(f, x);
    fop(f, l, .sub);
    sop(f, .f64x2_neg);
    set(f, lo); // x - hi
}

// The arithmetic.

const Arith = enum { add, sub, mul, div, nmul, abd };

/// Vd = Vn op Vm (X, Y), or with Y already in its local if `y_set`.
pub fn arith(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, kind: Arith, n: u5, m: u5, d: u5, y_set: bool) void {
    begin(f, false, true);
    if (!y_set) {
        ld(f, m);
        set(f, Y);
    }
    ld(f, n);
    set(f, X);
    if (kind == .sub or kind == .abd) {
        get(f, Y);
        fop(f, l, .neg);
        set(f, Y);
    }
    get(f, X);
    get(f, Y);
    fop(f, l, switch (kind) {
        .add, .sub, .abd => .add,
        .mul, .nmul => .mul,
        .div => .div,
    });
    set(f, R);
    switch (kind) {
        .add, .sub, .abd => {
            // Finite sums (tiny ones are exact); inexact iff r - x != y or r - y != x. FABD
            // stores |r|.
            absBelow(f, l, R, std.math.inf(f64));
            bailUnless(f, l.keep());
            if (kind == .abd) {
                f.w.local(.local_get, emit.state_local);
                get(f, R);
                fop(f, l, .abs);
                konst(f, l.keep());
                sop(f, .v128_and);
                f.storeV(d);
            } else store(f, R, d, l.keep());
            get(f, R);
            get(f, X);
            fop(f, l, .sub);
            get(f, Y);
            fop(f, l, .ne);
            get(f, R);
            get(f, Y);
            fop(f, l, .sub);
            get(f, X);
            fop(f, l, .ne);
            sop(f, .v128_or);
            inexact(f, l.keep());
        },
        .mul, .nmul => {
            if (l.double) {
                // (|x|, |y| <= 2^990 and 2^-960 <= |r| <= 2^1020) or an exact zero.
                absBelow(f, l, X, 0x1p990);
                absBelow(f, l, Y, 0x1p990);
                sop(f, .v128_and);
                absWithin(f, l, R, 0x1p-960, 0x1p1020);
                sop(f, .v128_and);
                isZero(f, l, X);
                isZero(f, l, Y);
                sop(f, .v128_or);
                isZero(f, l, R);
                sop(f, .v128_and);
                sop(f, .v128_or);
                bailUnless(f, l.keep());
                storeMaybeNegated(f, l, d, kind == .nmul);
                dekkerError(f, X, Y, R);
                konst(f, 0);
                fop(f, l, .ne);
                isZero(f, l, R);
                sop(f, .v128_andnot);
                inexact(f, l.keep());
            } else {
                // Finite and beyond the tiny range, or zero from a zero operand (0 * inf is
                // NaN, not finite); the product in double precision is exact.
                absWithin(f, l, R, 0x1p-126, std.math.floatMax(f32));
                isZero(f, l, X);
                isZero(f, l, Y);
                sop(f, .v128_or);
                absBelow(f, l, R, std.math.inf(f64));
                sop(f, .v128_and);
                sop(f, .v128_or);
                bailUnless(f, l.keep());
                notSmallestNormal(f, l);
                storeMaybeNegated(f, l, d, kind == .nmul);
                promotedCheck(f, l, .mul);
                inexact(f, halvesKeep(l));
            }
        },
        .div => {
            if (l.double) {
                // (2^-960 <= |x| <= 2^1020, |y| <= 2^990, 2^-1000 <= |q| <= 2^990) or 0 / y with
                // 0 < |y| <= 2^990.
                absWithin(f, l, X, 0x1p-960, 0x1p1020);
                absBelow(f, l, Y, 0x1p990);
                sop(f, .v128_and);
                absWithin(f, l, R, 0x1p-1000, 0x1p990);
                sop(f, .v128_and);
                isZero(f, l, X);
                isZero(f, l, Y);
                sop(f, .v128_not);
                sop(f, .v128_and);
                absBelow(f, l, Y, 0x1p990);
                sop(f, .v128_and);
                sop(f, .v128_or);
                bailUnless(f, l.keep());
                store(f, R, d, l.keep());
                // q * y == x exactly: Dekker's product of q and y is (x, 0).
                dekkerError(f, R, Y, X);
                konst(f, 0);
                fop(f, l, .ne);
                get(f, R);
                get(f, Y);
                fop(f, l, .mul);
                get(f, X);
                fop(f, l, .ne);
                sop(f, .v128_or);
                inexact(f, l.keep());
            } else {
                // A finite quotient beyond the tiny range, or 0 / y with y finite non-zero.
                absWithin(f, l, R, 0x1p-126, std.math.floatMax(f32));
                isZero(f, l, X);
                isZero(f, l, Y);
                sop(f, .v128_not);
                sop(f, .v128_and);
                absBelow(f, l, Y, std.math.inf(f64));
                sop(f, .v128_and);
                sop(f, .v128_or);
                bailUnless(f, l.keep());
                notSmallestNormal(f, l);
                store(f, R, d, l.keep());
                promotedCheck(f, l, .div);
                inexact(f, halvesKeep(l));
            }
        },
    }
    end(f, k, o, false);
}

/// Leaves for the helper if a result lane is exactly the smallest normal number (R): it may be
/// a tiny value rounded up, which raises UFC.
fn notSmallestNormal(f: anytype, l: Lanes) void {
    get(f, R);
    fop(f, l, .abs);
    konst(f, l.splat(0x1p-126));
    fop(f, l, .ne);
    bailUnless(f, l.keep());
}

fn storeMaybeNegated(f: anytype, l: Lanes, d: u5, negate: bool) void {
    if (negate) {
        get(f, R);
        fop(f, l, .neg);
        set(f, R);
    }
    store(f, R, d, l.keep());
    if (negate) {
        get(f, R);
        fop(f, l, .neg);
        set(f, R);
    }
}

/// Pushes the double precision lane mask of the single precision results (R) that are inexact:
/// x * y != r or r * y != x (`div`) or r * r != x (`sqrt`), all exact in double precision.
fn promotedCheck(f: anytype, l: Lanes, kind: enum { mul, div, sqrt }) void {
    const d: Lanes = .{ .double = true, .bits = 128 };
    for ([_]bool{ false, true }) |high| {
        if (high and l.bits != 128) break;
        switch (kind) {
            .mul => {
                promote(f, X, high);
                promote(f, Y, high);
                fop(f, d, .mul);
                promote(f, R, high);
            },
            .div => {
                promote(f, R, high);
                promote(f, Y, high);
                fop(f, d, .mul);
                promote(f, X, high);
            },
            .sqrt => {
                promote(f, R, high);
                promote(f, R, high);
                fop(f, d, .mul);
                promote(f, X, high);
            },
        }
        fop(f, d, .ne);
        if (high) sop(f, .v128_or);
    }
}

fn sqrt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    tee(f, X);
    fop(f, l, .sqrt);
    set(f, R);
    if (l.double) {
        // 2^-960 <= x <= 2^1020, or ±0.
        get(f, X);
        konst(f, l.splat(0x1p-960));
        fop(f, l, .ge);
        get(f, X);
        konst(f, l.splat(0x1p1020));
        fop(f, l, .le);
        sop(f, .v128_and);
    } else {
        // 0 < x < infinity, or ±0.
        get(f, X);
        konst(f, 0);
        fop(f, l, .gt);
        absBelow(f, l, X, std.math.inf(f64));
        sop(f, .v128_and);
    }
    isZero(f, l, X);
    sop(f, .v128_or);
    bailUnless(f, l.keep());
    store(f, R, d, l.keep());
    if (l.double) {
        dekkerError(f, R, R, X);
        konst(f, 0);
        fop(f, l, .ne);
        get(f, R);
        get(f, R);
        fop(f, l, .mul);
        get(f, X);
        fop(f, l, .ne);
        sop(f, .v128_or);
        inexact(f, l.keep());
    } else {
        promotedCheck(f, l, .sqrt);
        inexact(f, halvesKeep(l));
    }
    end(f, k, o, false);
}

/// FMAX, FMIN, FMAXNM, FMINNM: without NaNs, wasm's min and max (which order -0 below +0) are
/// the architecture's, and raise nothing.
fn minMax(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, is_max: bool, n: u5, m: u5, d: u5) void {
    ld(f, n);
    set(f, X);
    ld(f, m);
    set(f, Y);
    minMaxSet(f, k, o, l, is_max, d);
}

/// `minMax` of X and Y, set by the caller.
fn minMaxSet(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, is_max: bool, d: u5) void {
    begin(f, false, true);
    notNaN(f, l, X);
    notNaN(f, l, Y);
    sop(f, .v128_and);
    bailUnless(f, l.keep());
    get(f, X);
    get(f, Y);
    fop(f, l, if (is_max) .max else .min);
    set(f, R);
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

const Compare = enum { eq, ge, gt, le, lt };

/// FCMEQ, FCMGE, FCMGT, FACGE, FACGT (and with zero): all-ones lanes where the comparison
/// holds. Without NaNs nothing is raised.
fn compare(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, c: Compare, absolute: bool, n: u5, m: ?u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    if (absolute) fop(f, l, .abs);
    set(f, X);
    if (m) |r| ld(f, r) else konst(f, 0);
    if (absolute) fop(f, l, .abs);
    set(f, Y);
    notNaN(f, l, X);
    notNaN(f, l, Y);
    sop(f, .v128_and);
    bailUnless(f, l.keep());
    get(f, X);
    get(f, Y);
    fop(f, l, switch (c) {
        .eq => .eq,
        .ge => .ge,
        .gt => .gt,
        .le => .le,
        .lt => .lt,
    });
    set(f, R);
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

/// Vd = C + X * Y (loaded by the caller, negated as the instruction says: FMLA, FMLS, FMADD,
/// FMSUB, FNMADD, FNMSUB), or (FRSQRTS) the half of that.
pub fn mulAdd(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5, halve: bool) void {
    if (f.layout.fma) return mulAddFused(f, k, o, l, d, halve);
    if (l.double) return mulAddDouble(f, k, o, l, d, halve);
    mulAddSingle(f, k, o, l, d, halve);
}

/// `mulAdd` in single precision: the sum of the exact product in double precision, rounded
/// again.
fn mulAddSingle(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5, halve: bool) void {
    begin(f, false, true);
    const dl: Lanes = .{ .double = true, .bits = 128 };
    const halves: u32 = if (l.bits == 128) 2 else 1;
    for (0..halves) |h| {
        const high = h == 1;
        promote(f, C, high);
        set(f, T0); // the addend
        promote(f, X, high);
        promote(f, Y, high);
        fop(f, dl, .mul);
        tee(f, T1); // P, exact
        get(f, T0);
        fop(f, dl, .add);
        set(f, T2); // S
        // E = (P - (S - bb)) + (A - bb), bb = S - P
        get(f, T2);
        get(f, T1);
        fop(f, dl, .sub);
        set(f, T3); // bb
        get(f, T1);
        get(f, T2);
        get(f, T3);
        fop(f, dl, .sub);
        fop(f, dl, .sub);
        get(f, T0);
        get(f, T3);
        fop(f, dl, .sub);
        fop(f, dl, .add);
        set(f, T3); // E
        get(f, T2);
        sop(f, .f32x4_demote_f64x2_zero);
        tee(f, if (high) T5 else R);
        sop(f, .f64x2_promote_low_f32x4);
        set(f, T4); // r in double precision
        // ok: r finite and beyond the tiny range, or S = E = 0 (an exact zero); and no inexact
        // single precision tie.
        absWithin(f, dl, T4, 0x1p-126, std.math.floatMax(f32));
        get(f, T4);
        fop(f, dl, .abs);
        konst(f, dl.splat(0x1p-126));
        fop(f, dl, .ne);
        sop(f, .v128_and);
        isZero(f, dl, T2);
        isZero(f, dl, T3);
        sop(f, .v128_and);
        sop(f, .v128_or);
        get(f, T2);
        konst(f, dl.splatBits(0x1fff_ffff));
        sop(f, .v128_and);
        konst(f, dl.splatBits(0x1000_0000));
        sop(f, .i64x2_eq);
        isZero(f, dl, T3);
        sop(f, .v128_andnot);
        sop(f, .v128_andnot);
        // inexact: E != 0 or r != S.
        get(f, T3);
        konst(f, 0);
        fop(f, dl, .ne);
        get(f, T4);
        get(f, T2);
        fop(f, dl, .ne);
        sop(f, .v128_or);
        if (high) {
            get(f, IX);
            sop(f, .v128_or);
            set(f, IX);
            get(f, OK);
            sop(f, .v128_and);
            set(f, OK);
        } else {
            set(f, IX);
            set(f, OK);
        }
    }
    get(f, OK);
    bailUnless(f, halvesKeep(l));
    if (halves == 2) {
        // The halves' results: R = lanes 0-1, T5 = lanes 2-3.
        get(f, R);
        get(f, T5);
        es.op(f.w, .i8x16_shuffle);
        f.w.bytes(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
        set(f, R);
    }
    if (halve) {
        // Exact unless the halved result is tiny (zeros stay zeros).
        absBelow(f, l, R, 0x1p-125);
        isZero(f, l, R);
        sop(f, .v128_andnot);
        sop(f, .v128_not);
        bailUnless(f, l.keep());
        get(f, R);
        konst(f, l.splat(0.5));
        fop(f, l, .mul);
        set(f, R);
    }
    store(f, R, d, l.keep());
    get(f, IX);
    inexact(f, halvesKeep(l));
    end(f, k, o, false);
}

/// `mulAdd` in double precision. Wasm has no multiply-add that is sure to round once, so it is
/// emulated (Boldo and Melquiond, "Emulation of FMA and correctly rounded sums: proved algorithms
/// using rounding to odd"): with the exact product uh + ul (Dekker), th + tl = C + uh (TwoSum)
/// and s + t = tl + ul (TwoSum), the result is th + RO(tl + ul) rounded to nearest, where RO
/// rounds to odd (s, or if t != 0 and s is even, its neighbour toward t). It is exact iff t == 0 and the last sum is (`mulAddModel` is the
/// same on one lane, tested against cpu/fp.zig). Operands, products and results are kept far
/// from overflow and from the denormal range (where the splits and the flags would differ);
/// NaNs, infinities and zero products fail those checks too.
fn mulAddDouble(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5, halve: bool) void {
    begin(f, false, true);
    get(f, X);
    get(f, Y);
    fop(f, l, .mul);
    set(f, R); // uh
    absBelow(f, l, X, 0x1p990);
    absBelow(f, l, Y, 0x1p990);
    sop(f, .v128_and);
    absBelow(f, l, C, 0x1p1000);
    sop(f, .v128_and);
    absWithin(f, l, R, 0x1p-900, 0x1p1000);
    sop(f, .v128_and);
    set(f, OK);
    dekkerError(f, X, Y, R);
    set(f, T4); // ul
    get(f, C);
    get(f, R);
    fop(f, l, .add);
    set(f, T5); // th
    twoSumError(f, l, C, R, T5);
    set(f, T1); // tl
    get(f, T1);
    get(f, T4);
    fop(f, l, .add);
    set(f, T2); // s
    twoSumError(f, l, T1, T4, T2);
    set(f, T0); // t
    // v = s, or s +/- 1 ulp (the bits + 1 toward t's sign, - 1 away from it) if t != 0 and s is
    // even.
    get(f, T2);
    get(f, T2);
    get(f, T0);
    sop(f, .v128_xor);
    f.w.i32Const(63);
    sop(f, .i64x2_shr_s);
    konst(f, l.splatBits(1));
    sop(f, .v128_or); // +1 or -1
    get(f, T0);
    konst(f, 0);
    fop(f, l, .ne);
    get(f, T2);
    konst(f, l.splatBits(1));
    sop(f, .v128_and);
    konst(f, 0);
    sop(f, .i64x2_eq);
    sop(f, .v128_and);
    sop(f, .v128_and);
    sop(f, .i64x2_add);
    set(f, T1); // v
    get(f, T5);
    get(f, T1);
    fop(f, l, .add);
    set(f, R); // z
    // IX: exact (t == 0 and z = th + v exactly).
    twoSumError(f, l, T5, T1, R);
    konst(f, 0);
    fop(f, l, .eq);
    get(f, T0);
    konst(f, 0);
    fop(f, l, .eq);
    sop(f, .v128_and);
    set(f, IX);
    // ok: the ranges, and z in range or an exact zero (+0: the product isn't zero there).
    get(f, OK);
    absWithin(f, l, R, 0x1p-900, 0x1p1000);
    isZero(f, l, R);
    get(f, IX);
    sop(f, .v128_and);
    sop(f, .v128_or);
    sop(f, .v128_and);
    // A zero product of finite operands: the addend (not a NaN) plus it, exactly, as wasm adds
    // (zero signs included).
    isZero(f, l, X);
    isZero(f, l, Y);
    sop(f, .v128_or);
    absBelow(f, l, X, std.math.inf(f64));
    sop(f, .v128_and);
    absBelow(f, l, Y, std.math.inf(f64));
    sop(f, .v128_and);
    notNaN(f, l, C);
    sop(f, .v128_and);
    tee(f, T2);
    sop(f, .v128_or);
    bailUnless(f, l.keep());
    get(f, C);
    get(f, X);
    get(f, Y);
    fop(f, l, .mul);
    fop(f, l, .add);
    get(f, R);
    get(f, T2);
    sop(f, .v128_bitselect);
    set(f, R);
    if (halve) {
        get(f, R);
        konst(f, l.splat(0.5));
        fop(f, l, .mul);
        set(f, R);
    }
    store(f, R, d, l.keep());
    get(f, IX);
    get(f, T2);
    sop(f, .v128_or);
    sop(f, .v128_not);
    inexact(f, l.keep());
    end(f, k, o, false);
}

/// `mulAdd` on a host whose relaxed multiply-add rounds once: that is the result. Whether it is
/// exact matters only while IXC is clear, and comes from its error then (Boldo and Muller, "Exact
/// and approximated error of the FMA"): with the exact product p + e, a + b = C + e and
/// g + h = p + a (TwoSums), the result's error is ((g - z) + h) + b, where only the last sum can
/// round, and never to zero. The results are kept from overflow and from the denormal range,
/// where there are other flags, and where the error is computed, the product too, as its error
/// must be a number of the format (`fusedModel` is the same on one lane, tested against
/// cpu/fp.zig).
fn mulAddFused(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5, halve: bool) void {
    const r: FusedRanges = if (l.double) .double else .single;
    const madd: Op = if (l.double) .f64x2_relaxed_madd else .f32x4_relaxed_madd;
    begin(f, false, true);
    get(f, X);
    get(f, Y);
    get(f, C);
    sop(f, madd);
    set(f, R); // z
    absWithin(f, l, R, r.min, r.max);
    tee(f, OK);
    notAll(f, l.keep());
    f.w.op(.@"if");
    f.w.byte(emit.void_block);
    // The other results that are right: the addend plus a zero product, exactly, and a sum that
    // cancels to zero (not one that is too small: the product's last bit isn't).
    get(f, OK);
    isZero(f, l, X);
    isZero(f, l, Y);
    sop(f, .v128_or);
    absBelow(f, l, R, std.math.inf(f64));
    sop(f, .v128_and);
    sop(f, .v128_or);
    isZero(f, l, R);
    get(f, C);
    fop(f, l, .abs);
    konst(f, l.splat(r.low));
    fop(f, l, .ge);
    sop(f, .v128_and);
    sop(f, .v128_or);
    bailUnlessIn(f, l.keep(), 1);
    f.w.op(.end);

    f.ifExact();
    get(f, X);
    get(f, Y);
    fop(f, l, .mul);
    set(f, T0); // p
    absWithin(f, l, T0, r.low, r.high);
    absBelow(f, l, C, r.high);
    sop(f, .v128_and);
    isZero(f, l, X);
    isZero(f, l, Y);
    sop(f, .v128_or); // z is C then, and every error below 0
    sop(f, .v128_or);
    bailUnlessIn(f, l.keep(), emit.exact_levels);
    get(f, X);
    get(f, Y);
    get(f, T0);
    fop(f, l, .neg);
    sop(f, madd);
    set(f, T1); // e
    get(f, C);
    get(f, T1);
    fop(f, l, .add);
    set(f, T2); // a
    twoSumError(f, l, C, T1, T2);
    set(f, T4); // b
    get(f, T0);
    get(f, T2);
    fop(f, l, .add);
    set(f, T5); // g
    get(f, T5);
    get(f, R);
    fop(f, l, .sub);
    twoSumError(f, l, T0, T2, T5); // h
    fop(f, l, .add);
    get(f, T4);
    fop(f, l, .add);
    konst(f, 0);
    fop(f, l, .ne);
    inexact(f, l.keep());
    f.ifEnd();

    if (halve) {
        get(f, R);
        konst(f, l.splat(0.5));
        fop(f, l, .mul);
        set(f, R);
    }
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

/// The magnitudes `mulAddFused` takes.
const FusedRanges = struct {
    /// Results (not tiny when halved, either).
    min: f64,
    max: f64,
    /// Products whose error is a number of the format (its last bit is twice the precision
    /// below), and addends and products whose sums don't overflow.
    low: f64,
    high: f64,

    const single: FusedRanges = .{ .min = 0x1p-125, .max = std.math.floatMax(f32), .low = 0x1p-100, .high = 0x1p125 };
    const double: FusedRanges = .{ .min = 0x1p-1021, .max = std.math.floatMax(f64), .low = 0x1p-900, .high = 0x1p1000 };
};

/// Pushes the error of local x + local y, whose rounded sum is local s (TwoSum; uses T3).
fn twoSumError(f: anytype, l: Lanes, x: u32, y: u32, s: u32) void {
    get(f, s);
    get(f, x);
    fop(f, l, .sub);
    set(f, T3); // bb
    get(f, x);
    get(f, s);
    get(f, T3);
    fop(f, l, .sub);
    fop(f, l, .sub);
    get(f, y);
    get(f, T3);
    fop(f, l, .sub);
    fop(f, l, .add);
}

/// The operands of a vector or indexed FMLA/FMLS: X = ±Vn, Y = Vm (or one of its elements
/// in every lane), C = Vd.
const VectorFma = struct {
    n: u5,
    m: u5,
    d: u5,
    negate: bool,
    /// The element of Vm for the indexed forms.
    element: ?u32 = null,
    double: bool = false,

    fn load(v: VectorFma, f: anytype) void {
        ld(f, v.n);
        if (v.negate) sop(f, if (v.double) .f64x2_neg else .f32x4_neg);
        set(f, X);
        ld(f, v.m);
        if (v.element) |e| {
            ld(f, v.m);
            es.op(f.w, .i8x16_shuffle);
            const eb: u32 = if (v.double) 8 else 4;
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*x, i| x.* = @intCast(eb * e + i % eb);
            f.w.bytes(&lanes);
        }
        set(f, Y);
        ld(f, v.d);
        set(f, C);
    }
};

/// The operands of FMADD, FMSUB, FNMADD, FNMSUB: C = ±Va, X = ±Vn, Y = Vm.
const ScalarFma = struct {
    n: u5,
    m: u5,
    a: u5,
    negate_addend: bool,
    negate_product: bool,
    double: bool,

    fn load(v: ScalarFma, f: anytype) void {
        const neg: Op = if (v.double) .f64x2_neg else .f32x4_neg;
        ld(f, v.n);
        if (v.negate_product) sop(f, neg);
        set(f, X);
        ld(f, v.m);
        set(f, Y);
        ld(f, v.a);
        if (v.negate_addend) sop(f, neg);
        set(f, C);
    }
};

// Conversions.

/// SCVTF, UCVTF (vector, single precision): wasm's conversion rounds to nearest; it was exact
/// iff converting back gives the integer (and the result isn't 2^31 or 2^32, which the
/// saturating conversion back can't tell from the largest integers).
fn intToF32(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5, fbits: u32) void {
    begin(f, false, true);
    ld(f, n);
    tee(f, X);
    sop(f, if (unsigned) .f32x4_convert_i32x4_u else .f32x4_convert_i32x4_s);
    set(f, R);
    if (fbits != 0) {
        // The fixed-point form: scaled after rounding, exactly (the result stays normal).
        get(f, R);
        konst(f, l.splat(std.math.ldexp(@as(f64, 1), -@as(i32, @intCast(fbits)))));
        fop(f, l, .mul);
        set(f, T0);
        store(f, T0, d, l.keep());
    } else store(f, R, d, l.keep());
    get(f, R);
    sop(f, if (unsigned) .i32x4_trunc_sat_f32x4_u else .i32x4_trunc_sat_f32x4_s);
    get(f, X);
    sop(f, .i32x4_ne);
    get(f, R);
    konst(f, l.splat(if (unsigned) 0x1p32 else 0x1p31));
    sop(f, .f32x4_eq);
    sop(f, .v128_or);
    inexact(f, l.keep());
    end(f, k, o, false);
}

/// The magic constants of the exact conversions between 64-bit integers and doubles: an
/// integer i with |i| < 2^51 is the double 1.5 * 2^52 + i minus 1.5 * 2^52 (2^52 for unsigned
/// i < 2^52), whose low bits are i.
const magic_s: f64 = 0x1.8p52;
const magic_u: f64 = 0x1p52;

/// SCVTF, UCVTF (vector, double precision): exact for |i| < 2^51 (i < 2^52 unsigned), which
/// doesn't depend on FPCR; others go to the helper.
fn intToF64(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5, fbits: u32) void {
    begin(f, false, false);
    ld(f, n);
    set(f, X);
    if (unsigned) {
        get(f, X);
        f.w.i32Const(52);
        sop(f, .i64x2_shr_u);
        konst(f, 0);
        sop(f, .i64x2_eq);
    } else {
        get(f, X);
        konst(f, l.splatBits(@bitCast(@as(i64, -(1 << 51)))));
        sop(f, .i64x2_ge_s);
        get(f, X);
        konst(f, l.splatBits(1 << 51));
        sop(f, .i64x2_lt_s);
        sop(f, .v128_and);
    }
    bailUnless(f, l.keep());
    f.w.local(.local_get, emit.state_local);
    get(f, X);
    if (unsigned) {
        konst(f, l.splatBits(@bitCast(magic_u)));
        sop(f, .v128_or);
        konst(f, l.splat(magic_u));
    } else {
        konst(f, l.splatBits(@bitCast(magic_s)));
        sop(f, .i64x2_add);
        konst(f, l.splat(magic_s));
    }
    fop(f, l, .sub);
    if (fbits != 0) {
        konst(f, l.splat(std.math.ldexp(@as(f64, 1), -@as(i32, @intCast(fbits)))));
        fop(f, l, .mul);
    }
    if (l.bits != 128) {
        konst(f, l.keep());
        sop(f, .v128_and);
    }
    f.storeV(d);
    end(f, k, o, false);
}

/// FCVTZS, FCVTZU (vector): in range, truncation; inexact iff the value had a fraction. The
/// fixed-point forms scale the operand by 2^fbits first (exact: it can only overflow, which
/// the range check catches).
fn floatToInt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5, fbits: u32) void {
    begin(f, false, true);
    ld(f, n);
    if (fbits != 0) {
        konst(f, l.splat(std.math.ldexp(@as(f64, 1), @intCast(fbits))));
        fop(f, l, .mul);
    }
    set(f, X);
    toIntRange(f, l, unsigned, if (l.double) 52 else 32);
    bailUnless(f, l.keep());
    f.w.local(.local_get, emit.state_local);
    if (l.double) {
        truncToInt64(f, unsigned);
    } else {
        get(f, X);
        sop(f, if (unsigned) .i32x4_trunc_sat_f32x4_u else .i32x4_trunc_sat_f32x4_s);
    }
    if (l.bits != 128) {
        konst(f, l.keep());
        sop(f, .v128_and);
    }
    f.storeV(d);
    get(f, X);
    fop(f, l, .trunc);
    get(f, X);
    fop(f, l, .ne);
    inexact(f, l.keep());
    end(f, k, o, false);
}

/// Pushes the lanes of X (in `l`'s format) that convert to an integer of `bits` bits without
/// saturating: [-2^(bits-1), 2^(bits-1)) signed, (-1, 2^bits) unsigned. Double precision to
/// 64 bits (`bits` = 52) only covers what the exact conversion of `truncToInt64` can do.
fn toIntRange(f: anytype, l: Lanes, unsigned: bool, bits: u6) void {
    const top = std.math.ldexp(@as(f64, 1), if (unsigned or bits == 52) bits else bits - 1);
    get(f, X);
    if (unsigned) {
        konst(f, l.splat(-1));
        fop(f, l, .gt);
    } else {
        konst(f, l.splat(if (bits == 52) -0x1p51 else -top));
        fop(f, l, .ge);
    }
    get(f, X);
    konst(f, l.splat(if (bits == 52 and !unsigned) 0x1p51 else top));
    fop(f, l, .lt);
    sop(f, .v128_and);
}

/// Pushes the i64x2 of trunc(X) (double precision, in the range of `toIntRange`).
fn truncToInt64(f: anytype, unsigned: bool) void {
    const l: Lanes = .{ .double = true, .bits = 128 };
    const magic = if (unsigned) magic_u else magic_s;
    get(f, X);
    fop(f, l, .trunc);
    konst(f, l.splat(magic));
    fop(f, l, .add);
    konst(f, l.splatBits(@bitCast(magic)));
    sop(f, .i64x2_sub);
}

// Instruction decoding.

/// The vector forms, or with `scalar` the AdvSIMD scalar ones (on element 0, the rest cleared).
fn vectorFp(f: anytype, k: ir.Ref, o: ir.Simd, scalar: bool) bool {
    const insn = o.insn;
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    const sz = insn >> 22 & 1 == 1;
    const l: Lanes = .{ .double = sz, .bits = if (scalar) (if (sz) 64 else 32) else if (q) 128 else 64 };
    if (insn >> 24 & 1 == 1) {
        if (insn >> 10 & 1 != 0) return fixedPoint(f, k, o, scalar);
        return indexedFp(f, k, o, scalar, q, u, n, d);
    }
    if (insn >> 21 & 1 == 0) return false;
    if (insn >> 10 & 1 == 1) {
        // Three same, FP: U, a (bit 23), opcode.
        const opcode = insn >> 11 & 0x1f;
        if (opcode < 0b11000) return false;
        const key = @as(u32, @intFromBool(u)) << 6 | (insn >> 23 & 1) << 5 | opcode;
        switch (key) {
            0b0_0_11010 => arith(f, k, o, l, .add, n, m, d, false),
            0b0_1_11010 => arith(f, k, o, l, .sub, n, m, d, false),
            0b1_0_11011, 0b0_0_11011 => arith(f, k, o, l, .mul, n, m, d, false), // FMUL, FMULX
            0b1_0_11111 => arith(f, k, o, l, .div, n, m, d, false),
            0b1_1_11010 => arith(f, k, o, l, .abd, n, m, d, false),
            0b1_0_11010 => { // FADDP: the first elements of the pairs plus the second ones.
                const evens, const odds = es.pairs(q, if (sz) 3 else 2);
                ld(f, n);
                ld(f, m);
                es.op(f.w, .i8x16_shuffle);
                f.w.bytes(&odds);
                set(f, Y);
                pairwiseArith(f, k, o, l, evens, n, m, d);
            },
            0b0_0_11110, 0b0_0_11000 => minMax(f, k, o, l, true, n, m, d), // FMAX, FMAXNM
            0b0_1_11110, 0b0_1_11000 => minMax(f, k, o, l, false, n, m, d), // FMIN, FMINNM
            // FMAXP, FMAXNMP, FMINP, FMINNMP: the first elements of the pairs against the
            // second ones.
            0b1_0_11110, 0b1_0_11000, 0b1_1_11110, 0b1_1_11000 => {
                const evens, const odds = es.pairs(q, if (sz) 3 else 2);
                for ([_]u32{ X, Y }, [_][16]u8{ evens, odds }) |i, lanes| {
                    ld(f, n);
                    ld(f, m);
                    es.op(f.w, .i8x16_shuffle);
                    f.w.bytes(&lanes);
                    set(f, i);
                }
                minMaxSet(f, k, o, l, insn >> 23 & 1 == 0, d);
            },
            0b0_0_11111, 0b0_1_11111 => { // FRECPS, FRSQRTS: 2 - Vn * Vm, (3 - Vn * Vm) / 2
                const step: StepFma = .{ .n = n, .m = m, .rsqrt = key == 0b0_1_11111, .double = sz };
                step.load(f);
                mulAdd(f, k, o, l, d, step.rsqrt);
            },
            0b0_0_11100 => compare(f, k, o, l, .eq, false, n, m, d),
            0b1_0_11100 => compare(f, k, o, l, .ge, false, n, m, d),
            0b1_1_11100 => compare(f, k, o, l, .gt, false, n, m, d),
            0b1_0_11101 => compare(f, k, o, l, .ge, true, n, m, d),
            0b1_1_11101 => compare(f, k, o, l, .gt, true, n, m, d),
            0b0_0_11001, 0b0_1_11001 => { // FMLA, FMLS
                if (sz and !q or scalar) return false;
                const fma: VectorFma = .{ .n = n, .m = m, .d = d, .negate = key == 0b0_1_11001, .double = sz };
                fma.load(f);
                mulAdd(f, k, o, l, d, false);
            },
            else => return false,
        }
        return true;
    }
    if (insn >> 10 & 3 != 0b10) return false;
    if (insn >> 17 & 0x1f == 0b11000) return if (scalar) scalarPairwise(f, k, o, l, n, d) else acrossLanes(f, k, o, n, d);
    if (insn >> 17 & 0x1f != 0b10000) return false;
    // Two-register miscellaneous, FP (as a64/simd.zig `twoRegMisc` routes them).
    const size = insn >> 22 & 3;
    const opcode = insn >> 12 & 0x1f;
    if (!(opcode >= 0b01100 and opcode != 0b10010 and opcode != 0b10011 and opcode != 0b10100 and (opcode >= 0b10110 or size >= 2))) return false;
    switch (@as(u32, @intFromBool(u)) << 6 | (size >> 1) << 5 | opcode) {
        0b0_1_01111, 0b1_1_01111 => { // FABS, FNEG: the sign bits only, never raise
            f.w.local(.local_get, emit.state_local);
            ld(f, n);
            konst(f, l.splatBits(@as(u64, 1) << @intCast(l.esize() - 1)));
            sop(f, if (u) .v128_xor else .v128_andnot);
            if (l.bits != 128) {
                konst(f, l.keep());
                sop(f, .v128_and);
            }
            f.storeV(d);
            f.noResult(k);
        },
        0b1_1_11111 => sqrt(f, k, o, l, n, d),
        0b0_0_11101, 0b1_0_11101 => if (sz) intToF64(f, k, o, l, u, n, d, 0) else intToF32(f, k, o, l, u, n, d, 0),
        0b0_0_11000 => roundInt(f, k, o, l, .nearest, n, d), // FRINTN
        0b0_0_11001 => roundInt(f, k, o, l, .floor, n, d), // FRINTM
        0b0_1_11000 => roundInt(f, k, o, l, .ceil, n, d), // FRINTP
        0b0_1_11001 => roundInt(f, k, o, l, .trunc, n, d), // FRINTZ
        0b1_0_11000 => roundInt(f, k, o, l, .away, n, d), // FRINTA
        0b1_0_11001 => roundInt(f, k, o, l, .exact, n, d), // FRINTX
        0b1_1_11001 => roundInt(f, k, o, l, .nearest, n, d), // FRINTI (round to nearest here)
        0b0_0_10111 => if (scalar) return false else if (sz) lengthen(f, k, o, q, n, d) else halfToSingle(f, k, o, q, n, d), // FCVTL
        0b0_0_10110 => if (scalar) return false else if (sz) narrow(f, k, o, q, n, d) else singleToHalf(f, k, o, q, n, d), // FCVTN
        0b1_0_10110 => if (sz) narrowOdd(f, k, o, scalar, q and !scalar, n, d) else return false, // FCVTXN
        0b0_1_11101 => estimate(f, k, o, l, false, n, d), // FRECPE
        0b1_1_11101 => estimate(f, k, o, l, true, n, d), // FRSQRTE
        0b0_1_11111 => if (scalar) recpx(f, k, o, l, n, d) else return false, // FRECPX
        0b0_1_11011, 0b1_1_11011 => floatToInt(f, k, o, l, u, n, d, 0),
        0b0_1_01100 => compare(f, k, o, l, .gt, false, n, null, d),
        0b0_1_01101 => compare(f, k, o, l, .eq, false, n, null, d),
        0b0_1_01110 => compare(f, k, o, l, .lt, false, n, null, d),
        0b1_1_01100 => compare(f, k, o, l, .ge, false, n, null, d),
        0b1_1_01101 => compare(f, k, o, l, .le, false, n, null, d),
        else => return false,
    }
    return true;
}

/// FADDP: the sums of the pairs, as `arith`'s, with X = the first elements (`evens` of Vn:Vm)
/// and Y (the second ones) set by the caller.
fn pairwiseArith(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, evens: [16]u8, n: u5, m: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    ld(f, m);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&evens);
    set(f, X);
    get(f, X);
    get(f, Y);
    fop(f, l, .add);
    set(f, R);
    absBelow(f, l, R, std.math.inf(f64));
    bailUnless(f, l.keep());
    store(f, R, d, l.keep());
    get(f, R);
    get(f, X);
    fop(f, l, .sub);
    get(f, Y);
    fop(f, l, .ne);
    get(f, R);
    get(f, Y);
    fop(f, l, .sub);
    get(f, X);
    fop(f, l, .ne);
    sop(f, .v128_or);
    inexact(f, l.keep());
    end(f, k, o, false);
}

/// FRINTN, FRINTM, FRINTP, FRINTZ, FRINTA, FRINTX, FRINTI: wasm's roundings (FRINTA: the
/// truncation, plus one away from zero if the fraction, exact, is at least a half). Only FRINTX
/// raises IXC (if the result isn't the operand). NaNs go to the helper.
fn roundInt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, mode: enum { nearest, floor, ceil, trunc, away, exact }, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    notNaN(f, l, X);
    bailUnless(f, l.keep());
    get(f, X);
    fop(f, l, switch (mode) {
        .nearest, .exact => .nearest,
        .floor => .floor,
        .ceil => .ceil,
        .trunc, .away => .trunc,
    });
    set(f, R);
    if (mode == .away) {
        // bitselect(t + ±1, t, |x - t| >= 0.5): t is kept as it is otherwise (its zero's sign).
        get(f, R);
        get(f, X);
        konst(f, l.splatBits(@as(u64, 1) << @intCast(l.esize() - 1)));
        sop(f, .v128_and);
        konst(f, l.splat(1));
        sop(f, .v128_or);
        fop(f, l, .add);
        get(f, R);
        get(f, X);
        get(f, R);
        fop(f, l, .sub);
        fop(f, l, .abs);
        konst(f, l.splat(0.5));
        fop(f, l, .ge);
        sop(f, .v128_bitselect);
        set(f, R);
    }
    store(f, R, d, l.keep());
    if (mode == .exact) {
        get(f, R);
        get(f, X);
        fop(f, l, .ne);
        inexact(f, l.keep());
    }
    end(f, k, o, false);
}

/// FCVTL, FCVTL2 (single to double precision): exact, NaNs aside.
fn lengthen(f: anytype, k: ir.Ref, o: ir.Simd, high: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    notNaN(f, .{ .double = false, .bits = 128 }, X);
    bailUnless(f, if (high) es.lowBits(128) & ~es.lowBits(64) else es.lowBits(64));
    promote(f, X, high);
    set(f, R);
    store(f, R, d, es.lowBits(128));
    end(f, k, o, false);
}

/// FCVTN, FCVTN2 (double to single precision): as `convertFloat`, per lane, into the lower half
/// (the upper one cleared) or the upper half (the lower one kept).
fn narrow(f: anytype, k: ir.Ref, o: ir.Simd, high: bool, n: u5, d: u5) void {
    const dl: Lanes = .{ .double = true, .bits = 128 };
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    get(f, X);
    sop(f, .f32x4_demote_f64x2_zero);
    tee(f, R);
    sop(f, .f64x2_promote_low_f32x4);
    set(f, T4);
    absWithin(f, dl, T4, 0x1p-126, std.math.floatMax(f32));
    get(f, T4);
    fop(f, dl, .abs);
    konst(f, dl.splat(0x1p-126));
    fop(f, dl, .ne);
    sop(f, .v128_and);
    isZero(f, dl, X);
    sop(f, .v128_or);
    bailUnless(f, dl.keep());
    if (high) {
        ld(f, d);
        get(f, R);
        es.op(f.w, .i8x16_shuffle);
        f.w.bytes(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
        set(f, R);
    }
    store(f, R, d, es.lowBits(128));
    get(f, T4);
    get(f, X);
    fop(f, dl, .ne);
    inexact(f, dl.keep());
    end(f, k, o, false);
}

/// FMAXV, FMINV, FMAXNMV, FMINNMV (single precision, 4 lanes): without NaNs, the halving
/// reduction with wasm's max and min, which raise nothing.
fn acrossLanes(f: anytype, k: ir.Ref, o: ir.Simd, n: u5, d: u5) bool {
    const insn = o.insn;
    const opcode = insn >> 12 & 0x1f;
    if (insn >> 29 & 1 == 0 or insn >> 30 & 1 == 0 or insn >> 22 & 1 == 1) return false;
    if (opcode != 0b01100 and opcode != 0b01111) return false;
    const l: Lanes = .{ .double = false, .bits = 128 };
    const x: FOp = if (insn >> 23 & 1 == 1) .min else .max;
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    notNaN(f, l, X);
    bailUnless(f, l.keep());
    get(f, X);
    get(f, X);
    get(f, X);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
    fop(f, l, x);
    set(f, R);
    get(f, R);
    get(f, R);
    get(f, R);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&.{ 4, 5, 6, 7, 0, 1, 2, 3, 8, 9, 10, 11, 12, 13, 14, 15 });
    fop(f, l, x);
    set(f, R);
    store(f, R, d, es.lowBits(32));
    end(f, k, o, false);
    return true;
}

/// FADDP, FMAXP, FMINP, FMAXNMP, FMINNMP (scalar): element 0 and element 1 of Vn, as `arith`'s
/// sum or `minMax`.
fn scalarPairwise(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, d: u5) bool {
    const insn = o.insn;
    const opcode = insn >> 12 & 0x1f;
    if (insn >> 29 & 1 == 0) return false;
    if (opcode != 0b01100 and opcode != 0b01111 and (opcode != 0b01101 or insn >> 23 & 1 == 1)) return false;
    const eb: u8 = if (l.double) 8 else 4;
    ld(f, n);
    ld(f, n);
    es.op(f.w, .i8x16_shuffle);
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*x, i| x.* = @intCast(eb + i % eb);
    f.w.bytes(&lanes);
    set(f, Y);
    if (opcode == 0b01101) {
        arith(f, k, o, l, .add, n, 0, d, true);
    } else {
        ld(f, n);
        set(f, X);
        minMaxSet(f, k, o, l, insn >> 23 & 1 == 0, d);
    }
    return true;
}

/// FMUL, FMLA, FMLS (by element).
fn indexedFp(f: anytype, k: ir.Ref, o: ir.Simd, scalar: bool, q: bool, u: bool, n: u5, d: u5) bool {
    const insn = o.insn;
    const opcode = insn >> 12 & 0xf;
    const size = insn >> 22 & 3;
    const h = insn >> 11 & 1;
    const lo = insn >> 21 & 1;
    const rm: u5 = @truncate(insn >> 16);
    var index: u32 = undefined;
    var double = false;
    switch (size) {
        0b10 => index = h << 1 | lo,
        0b11 => {
            index = h;
            double = true;
        },
        else => return false,
    }
    const l: Lanes = .{ .double = double, .bits = if (scalar) (if (double) 64 else 32) else if (q) 128 else 64 };
    const eb: u32 = if (double) 8 else 4;
    switch (@as(u32, @intFromBool(u)) << 4 | opcode) {
        0b0_1001 => {
            // FMUL: Y = the element in every lane.
            ld(f, rm);
            ld(f, rm);
            es.op(f.w, .i8x16_shuffle);
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*x, i| x.* = @intCast(eb * index + i % eb);
            f.w.bytes(&lanes);
            set(f, Y);
            arith(f, k, o, l, .mul, n, rm, d, true);
        },
        0b0_0001, 0b0_0101 => {
            if (double and !q and !scalar) return false;
            const fma: VectorFma = .{ .n = n, .m = rm, .d = d, .negate = opcode == 0b0101, .element = index, .double = double };
            fma.load(f);
            mulAdd(f, k, o, l, d, false);
        },
        else => return false,
    }
    return true;
}

fn scalarFp(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    if (insn >> 29 & 1 == 1) return false; // S
    const ftype = insn >> 22 & 3;
    if (insn >> 21 & 1 == 0 and insn >> 24 & 1 == 0) return scalarFixed(f, k, o);
    if (insn >> 24 & 1 == 0 and insn >> 10 & 0x3f == 0) return fpInt(f, k, o);
    if (insn >> 31 != 0) return false; // M
    // FCVT to and from half precision (one source, opcode 0001xx).
    half: {
        if (insn >> 24 & 1 != 0 or insn >> 10 & 0x1f != 0b10000 or insn >> 17 & 0xf != 0b0001) break :half;
        const n: u5 = @truncate(insn >> 5);
        const d: u5 = @truncate(insn);
        switch (ftype << 2 | (insn >> 15 & 3)) {
            0b0011 => scalarToHalf(f, k, o, false, n, d),
            0b0111 => scalarToHalf(f, k, o, true, n, d),
            0b1100 => halfToScalar(f, k, o, false, n, d),
            0b1101 => halfToScalar(f, k, o, true, n, d),
            else => break :half,
        }
        return true;
    }
    if (ftype >= 2) return false; // half precision arithmetic
    const l: Lanes = .{ .double = ftype == 1, .bits = if (ftype == 1) 64 else 32 };
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    if (insn >> 24 & 1 == 1) {
        // FMADD, FMSUB, FNMADD, FNMSUB.
        const o1 = insn >> 21 & 1 == 1;
        const o0 = insn >> 15 & 1 == 1;
        const fma: ScalarFma = .{ .n = n, .m = m, .a = @truncate(insn >> 10), .negate_addend = o1, .negate_product = o0 != o1, .double = l.double };
        fma.load(f);
        mulAdd(f, k, o, l, d, false);
        return true;
    }
    if (insn >> 10 & 0x1f == 0b10000) {
        // One source.
        const opcode = insn >> 15 & 0x3f;
        switch (opcode) {
            0b000000, 0b000001, 0b000010 => { // FMOV, FABS, FNEG: bits only
                f.w.local(.local_get, emit.state_local);
                loadScalar(f, l, n);
                switch (opcode) {
                    0b000001 => {
                        f.w.i64Const(~(@as(u64, 1) << @intCast(l.esize() - 1)));
                        f.w.op(.i64_and);
                    },
                    0b000010 => {
                        f.w.i64Const(@as(u64, 1) << @intCast(l.esize() - 1));
                        f.w.op(.i64_xor);
                        if (!l.double) {
                            f.w.i64Const(0xffff_ffff);
                            f.w.op(.i64_and);
                        }
                    },
                    else => {},
                }
                storeScalar(f, d);
                f.noResult(k);
            },
            0b000011 => sqrt(f, k, o, l, n, d),
            0b001000 => roundInt(f, k, o, l, .nearest, n, d), // FRINTN
            0b001001 => roundInt(f, k, o, l, .ceil, n, d), // FRINTP
            0b001010 => roundInt(f, k, o, l, .floor, n, d), // FRINTM
            0b001011 => roundInt(f, k, o, l, .trunc, n, d), // FRINTZ
            0b001100 => roundInt(f, k, o, l, .away, n, d), // FRINTA
            0b001110 => roundInt(f, k, o, l, .exact, n, d), // FRINTX
            0b001111 => roundInt(f, k, o, l, .nearest, n, d), // FRINTI (round to nearest here)
            0b000101 => if (!l.double) convertFloat(f, k, o, true, n, d) else return false, // FCVT Dd, Sn
            0b000100 => if (l.double) convertFloat(f, k, o, false, n, d) else return false, // FCVT Sd, Dn
            else => return false,
        }
        return true;
    }
    if (insn >> 10 & 0xf == 0b1000) {
        // FCMP, FCMPE.
        if (insn >> 14 & 3 != 0 or insn & 7 != 0) return false;
        fcmp(f, k, o, l, n, if (insn >> 3 & 1 == 1) null else m);
        return true;
    }
    if (insn >> 10 & 7 == 0b100) {
        // FMOV (immediate).
        if (insn >> 5 & 0x1f != 0) return false;
        f.w.local(.local_get, emit.state_local);
        f.w.i64Const(simd.fpExpandImm(insn >> 13 & 0xff, l.esize()));
        storeScalar(f, d);
        f.noResult(k);
        return true;
    }
    switch (insn >> 10 & 3) {
        0b01 => {
            // FCCMP, FCCMPE.
            fccmp(f, k, o, l, n, m);
            return true;
        },
        0b10 => {
            const opcode = insn >> 12 & 0xf;
            switch (opcode) {
                0b0000 => arith(f, k, o, l, .mul, n, m, d, false),
                0b0001 => arith(f, k, o, l, .div, n, m, d, false),
                0b0010 => arith(f, k, o, l, .add, n, m, d, false),
                0b0011 => arith(f, k, o, l, .sub, n, m, d, false),
                0b0100, 0b0110 => minMax(f, k, o, l, true, n, m, d),
                0b0101, 0b0111 => minMax(f, k, o, l, false, n, m, d),
                0b1000 => arith(f, k, o, l, .nmul, n, m, d, false),
                else => return false,
            }
            return true;
        },
        0b11 => {
            // FCSEL: Vd = cond ? Vn : Vm (low element, the rest cleared).
            f.w.local(.local_get, emit.state_local);
            loadScalar(f, l, n);
            loadScalar(f, l, m);
            f.condition(o.a, @enumFromInt(insn >> 12 & 0xf));
            f.w.i64Const(0);
            f.w.op(.i64_ne);
            f.w.op(.select);
            storeScalar(f, d);
            f.noResult(k);
            return true;
        },
        else => return false,
    }
}

/// Pushes the low 32 or 64 bits of Vn (an i64).
fn loadScalar(f: anytype, l: Lanes, n: u5) void {
    lane64(f, n, 0);
    if (!l.double) {
        f.w.i64Const(0xffff_ffff);
        f.w.op(.i64_and);
    }
}

/// Pushes 64-bit lane `i` of Vn.
fn lane64(f: anytype, n: u5, i: u8) void {
    ld(f, n);
    es.op(f.w, .i64x2_extract_lane);
    f.w.byte(i);
}

/// Vd = the i64 on the stack (the state local below it), the upper half cleared.
pub fn storeScalar(f: anytype, d: u5) void {
    sop(f, .i64x2_splat);
    konst(f, es.lowBits(64));
    sop(f, .v128_and);
    f.storeV(d);
}

/// FCMP, FCMPE: NZCV of Vn against Vm (or 0); unordered (NaNs, which may raise IOC) goes to the
/// helper.
fn fcmp(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, m: ?u5) void {
    const w: *Writer = f.w;
    begin(f, true, true);
    ld(f, n);
    set(f, X);
    if (m) |r| ld(f, r) else konst(f, 0);
    set(f, Y);
    notNaN(f, l, X);
    notNaN(f, l, Y);
    sop(f, .v128_and);
    lane0(f, l);
    w.op(.i64_eqz);
    bailIf(f);
    for ([_]struct { FOp, u64 }{ .{ .lt, 0x8000_0000 }, .{ .eq, 0x6000_0000 }, .{ .gt, 0x2000_0000 } }, 0..) |c, i| {
        get(f, X);
        get(f, Y);
        fop(f, l, c[0]);
        lane0(f, l);
        w.i64Const(c[1]);
        w.op(.i64_and);
        if (i != 0) w.op(.i64_or);
    }
    end(f, k, o, true);
}

/// Pushes lane 0 of the mask on the stack as an i64 (all ones in its low 32 or 64 bits if set).
fn lane0(f: anytype, l: Lanes) void {
    if (l.double) {
        es.op(f.w, .i64x2_extract_lane);
        f.w.byte(0);
    } else {
        es.op(f.w, .i32x4_extract_lane);
        f.w.byte(0);
        f.w.op(.i64_extend_i32_u);
    }
}

/// FCVT between single (`to_double`: from) and double precision.
fn convertFloat(f: anytype, k: ir.Ref, o: ir.Simd, to_double: bool, n: u5, d: u5) void {
    const dl: Lanes = .{ .double = true, .bits = 64 };
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    if (to_double) {
        // Exact (denormals included, FZ being off), NaNs aside.
        notNaN(f, .{ .double = false, .bits = 32 }, X);
        bailUnless(f, es.lowBits(32));
        get(f, X);
        sop(f, .f64x2_promote_low_f32x4);
        set(f, R);
        store(f, R, d, es.lowBits(64));
    } else {
        get(f, X);
        sop(f, .f32x4_demote_f64x2_zero);
        tee(f, R);
        sop(f, .f64x2_promote_low_f32x4);
        set(f, T4);
        // The result beyond the tiny range and finite, or a zero from a zero.
        absWithin(f, dl, T4, 0x1p-126, std.math.floatMax(f32));
        get(f, T4);
        fop(f, dl, .abs);
        konst(f, dl.splat(0x1p-126));
        fop(f, dl, .ne);
        sop(f, .v128_and);
        isZero(f, dl, X);
        sop(f, .v128_or);
        bailUnless(f, dl.keep());
        store(f, R, d, es.lowBits(32));
        get(f, T4);
        get(f, X);
        fop(f, dl, .ne);
        inexact(f, dl.keep());
    }
    end(f, k, o, false);
}

/// FMOV between general-purpose and FP registers, SCVTF, UCVTF (scalar, from a general-purpose
/// register), FCVTZS, FCVTZU (scalar, to one).
fn fpInt(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const w: *Writer = f.w;
    const sf = insn >> 31 == 1;
    const ftype = insn >> 22 & 3;
    const rmode = insn >> 19 & 3;
    const opcode = insn >> 16 & 7;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    if (opcode >= 0b110) {
        const Kind = enum { s, d, top };
        const kind: Kind = switch (@as(u32, @intFromBool(sf)) << 4 | ftype << 2 | rmode) {
            0b0_00_00 => .s,
            0b1_01_00 => .d,
            0b1_10_01 => .top,
            else => return false,
        };
        if (opcode == 0b110) {
            // To a general-purpose register.
            switch (kind) {
                .s => loadScalar(f, .{ .double = false, .bits = 32 }, n),
                .d => lane64(f, n, 0),
                .top => lane64(f, n, 1),
            }
            f.result(k);
        } else {
            w.local(.local_get, emit.state_local);
            if (kind == .top) {
                // The upper half; the lower one is kept.
                ld(f, d);
                f.push(o.a);
                es.op(w, .i64x2_replace_lane);
                w.byte(1);
                f.storeV(d);
            } else {
                f.push(o.a);
                if (kind == .s) {
                    w.i64Const(0xffff_ffff);
                    w.op(.i64_and);
                }
                storeScalar(f, d);
            }
            f.noResult(k);
        }
        return true;
    }
    if (ftype >= 2) return false;
    const double = ftype == 1;
    switch (opcode) {
        0b010, 0b011 => {
            if (rmode != 0) return false;
            intToScalar(f, k, o, sf, double, opcode == 0b011, d, 0);
        },
        0b000, 0b001 => {
            if (rmode != 0b11) return false; // FCVTZ* only
            scalarToInt(f, k, o, sf, double, opcode == 0b001, n, 0);
        },
        else => return false,
    }
    return true;
}

/// SCVTF, UCVTF (scalar, from Wn or Xn; the fixed-point forms scale the rounded result by
/// 2^-fbits, exactly).
fn intToScalar(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, double: bool, unsigned: bool, d: u5, fbits: u32) void {
    const w: *Writer = f.w;
    const dl: Lanes = .{ .double = true, .bits = 64 };
    // Exact conversions (32-bit integers, and 64-bit ones in the magic range, to double
    // precision) don't depend on FPCR; single precision rounds that double once.
    begin(f, false, !double);
    if (sf) {
        // In range for the exact conversion: (i + 2^51) < 2^52 unsigned, or i < 2^52.
        f.push(o.a);
        if (unsigned) {
            w.i64Const(52);
            w.op(.i64_shr_u);
            w.op(.i32_wrap_i64);
        } else {
            w.i64Const(1 << 51);
            w.op(.i64_add);
            w.i64Const(1 << 52);
            w.op(.i64_ge_u);
        }
        bailIf(f);
        f.push(o.a);
        const magic = if (unsigned) magic_u else magic_s;
        w.i64Const(@bitCast(magic));
        w.op(if (unsigned) .i64_or else .i64_add);
        sop(f, .i64x2_splat);
        konst(f, dl.splat(magic));
        fop(f, dl, .sub);
    } else {
        f.push(o.a);
        w.op(.i32_wrap_i64);
        sop(f, .i32x4_splat);
        sop(f, if (unsigned) .f64x2_convert_low_i32x4_u else .f64x2_convert_low_i32x4_s);
    }
    set(f, X); // the exact value in double precision
    const scale = std.math.ldexp(@as(f64, 1), -@as(i32, @intCast(fbits)));
    if (double) {
        if (fbits != 0) {
            get(f, X);
            konst(f, dl.splat(scale));
            fop(f, dl, .mul);
            set(f, R);
            store(f, R, d, es.lowBits(64));
        } else store(f, X, d, es.lowBits(64));
    } else {
        const sl: Lanes = .{ .double = false, .bits = 32 };
        get(f, X);
        sop(f, .f32x4_demote_f64x2_zero);
        set(f, R);
        if (fbits != 0) {
            get(f, R);
            konst(f, sl.splat(scale));
            fop(f, sl, .mul);
            set(f, T0);
            store(f, T0, d, es.lowBits(32));
        } else store(f, R, d, es.lowBits(32));
        get(f, R);
        sop(f, .f64x2_promote_low_f32x4);
        get(f, X);
        fop(f, dl, .ne);
        inexact(f, dl.keep());
    }
    end(f, k, o, false);
}

/// FCVTZS, FCVTZU (scalar, to Wd or Xd; the fixed-point forms scale the operand by 2^fbits
/// first, exactly).
fn scalarToInt(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, double: bool, unsigned: bool, n: u5, fbits: u32) void {
    const w: *Writer = f.w;
    const l: Lanes = .{ .double = double, .bits = if (double) 64 else 32 };
    const dl: Lanes = .{ .double = true, .bits = 64 };
    const scale = std.math.ldexp(@as(f64, 1), @intCast(fbits));
    begin(f, true, true);
    ld(f, n);
    set(f, X);
    // The inexact flag first (it only depends on X), then the range check and the value.
    if (sf) {
        // To 64 bits through double precision.
        if (!double) {
            get(f, X);
            sop(f, .f64x2_promote_low_f32x4);
            set(f, X);
        }
        if (fbits != 0) {
            get(f, X);
            konst(f, dl.splat(scale));
            fop(f, dl, .mul);
            set(f, X);
        }
        toIntRange(f, dl, unsigned, 52);
        bailUnless(f, dl.keep());
        get(f, X);
        fop(f, dl, .trunc);
        get(f, X);
        fop(f, dl, .ne);
        inexact(f, dl.keep());
        truncToInt64(f, unsigned);
        es.op(w, .i64x2_extract_lane);
        w.byte(0);
    } else {
        if (fbits != 0) {
            get(f, X);
            konst(f, l.splat(scale));
            fop(f, l, .mul);
            set(f, X);
        }
        toIntRange(f, l, unsigned, 32);
        bailUnless(f, l.keep());
        get(f, X);
        fop(f, l, .trunc);
        get(f, X);
        fop(f, l, .ne);
        inexact(f, l.keep());
        get(f, X);
        sop(f, if (double)
            (if (unsigned) .i32x4_trunc_sat_f64x2_u_zero else .i32x4_trunc_sat_f64x2_s_zero)
        else if (unsigned) .i32x4_trunc_sat_f32x4_u else .i32x4_trunc_sat_f32x4_s);
        es.op(w, .i32x4_extract_lane);
        w.byte(0);
        w.op(.i64_extend_i32_u);
    }
    end(f, k, o, true);
}

// Fixed point.

/// SCVTF, UCVTF, FCVTZS, FCVTZU (vector and AdvSIMD scalar, fixed-point): the integer
/// conversions with the result scaled by 2^-fbits (the operand by 2^fbits), which is exact
/// where they are inline.
fn fixedPoint(f: anytype, k: ir.Ref, o: ir.Simd, scalar: bool) bool {
    const insn = o.insn;
    if (insn >> 23 & 1 != 0) return false;
    const immh = insn >> 19 & 0xf;
    if (immh < 4) return false;
    const double = immh >= 8;
    const esize: u32 = if (double) 64 else 32;
    const fbits = 2 * esize - (insn >> 16 & 0x7f);
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    const l: Lanes = .{ .double = double, .bits = if (scalar) esize else if (q) 128 else 64 };
    switch (insn >> 11 & 0x1f) {
        0b11100 => if (double) intToF64(f, k, o, l, u, n, d, fbits) else intToF32(f, k, o, l, u, n, d, fbits),
        0b11111 => floatToInt(f, k, o, l, u, n, d, fbits),
        else => return false,
    }
    return true;
}

/// SCVTF, UCVTF (to S or D from Wn or Xn), FCVTZS, FCVTZU (to Wd or Xd), fixed-point.
fn scalarFixed(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const sf = insn >> 31 == 1;
    const ftype = insn >> 22 & 3;
    if (ftype >= 2) return false;
    const fbits = 64 - (insn >> 10 & 0x3f);
    const double = ftype == 1;
    const kind = insn >> 16 & 0x1f;
    switch (kind) {
        0b00010, 0b00011 => intToScalar(f, k, o, sf, double, kind & 1 == 1, @truncate(insn), fbits),
        0b11000, 0b11001 => scalarToInt(f, k, o, sf, double, kind & 1 == 1, @truncate(insn >> 5), fbits),
        else => return false,
    }
    return true;
}

// Estimates and steps.

/// The operands of FRECPS and FRSQRTS as a multiply-add: C = 2 (3), X = -Vn, Y = Vm. FRSQRTS
/// halves the result (`rsqrt`).
const StepFma = struct {
    n: u5,
    m: u5,
    rsqrt: bool,
    double: bool,

    fn load(v: StepFma, f: anytype) void {
        ld(f, v.n);
        sop(f, if (v.double) .f64x2_neg else .f32x4_neg);
        set(f, X);
        ld(f, v.m);
        set(f, Y);
        const l: Lanes = .{ .double = v.double, .bits = 128 };
        konst(f, l.splat(@as(f64, if (v.rsqrt) 3 else 2)));
        set(f, C);
    }
};

/// FRECPE, FRSQRTE (vector and scalar): the Arm ARM's 8-bit estimates (`fp.recipEstimate`,
/// `fp.rsqrtEstimate`), which raise nothing, for normal operands with normal results (positive
/// ones for FRSQRTE); zeros, infinities, NaNs and denormals go to the helper. The table value
/// for the top fraction bits is computed lane by lane with floats (`estimateCore`).
fn estimate(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, rsqrt: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    if (l.double) {
        // e = the biased exponent (with the sign above it for FRSQRTE: negative operands fail).
        get(f, X);
        f.w.i32Const(52);
        sop(f, .i64x2_shr_u);
        if (!rsqrt) {
            konst(f, l.splatBits(0x7ff));
            sop(f, .v128_and);
        }
        tee(f, Y);
        konst(f, 0);
        sop(f, .i64x2_gt_s);
        get(f, Y);
        konst(f, l.splatBits(if (rsqrt) 2047 else 2045));
        sop(f, .i64x2_lt_s);
        sop(f, .v128_and);
        bailUnless(f, l.keep());
        estimateIndex(f, l, rsqrt);
        // The index into i32 lanes 0 and 1, the estimate back into the 64-bit lanes.
        get(f, R);
        get(f, R);
        es.op(f.w, .i8x16_shuffle);
        f.w.bytes(&.{ 0, 1, 2, 3, 8, 9, 10, 11, 0, 1, 2, 3, 8, 9, 10, 11 });
        set(f, R);
        estimateCore(f, rsqrt);
        sop(f, .i64x2_extend_low_i32x4_u);
        konst(f, l.splatBits(0xff));
        sop(f, .v128_and);
        f.w.i32Const(44);
        sop(f, .i64x2_shl);
        // The exponent: 2045 - e (FRECPE, with the sign), (3068 - e) / 2 (FRSQRTE).
        konst(f, l.splatBits(if (rsqrt) 3068 else 2045));
        get(f, Y);
        sop(f, .i64x2_sub);
        if (rsqrt) {
            f.w.i32Const(1);
            sop(f, .i64x2_shr_u);
        }
        f.w.i32Const(52);
        sop(f, .i64x2_shl);
        sop(f, .v128_or);
        if (!rsqrt) {
            get(f, X);
            konst(f, l.splatBits(1 << 63));
            sop(f, .v128_and);
            sop(f, .v128_or);
        }
    } else {
        get(f, X);
        f.w.i32Const(23);
        sop(f, .i32x4_shr_u);
        if (!rsqrt) {
            konst(f, l.splatBits(0xff));
            sop(f, .v128_and);
        }
        tee(f, Y);
        konst(f, l.splatBits(1));
        sop(f, .i32x4_sub);
        konst(f, l.splatBits(if (rsqrt) 254 else 252));
        sop(f, .i32x4_lt_u);
        bailUnless(f, l.keep());
        estimateIndex(f, l, rsqrt);
        estimateCore(f, rsqrt);
        konst(f, l.splatBits(0xff));
        sop(f, .v128_and);
        f.w.i32Const(15);
        sop(f, .i32x4_shl);
        // The exponent: 253 - e (FRECPE, with the sign), (380 - e) / 2 (FRSQRTE).
        konst(f, l.splatBits(if (rsqrt) 380 else 253));
        get(f, Y);
        sop(f, .i32x4_sub);
        if (rsqrt) {
            f.w.i32Const(1);
            sop(f, .i32x4_shr_u);
        }
        f.w.i32Const(23);
        sop(f, .i32x4_shl);
        sop(f, .v128_or);
        if (!rsqrt) {
            get(f, X);
            konst(f, l.splatBits(1 << 31));
            sop(f, .v128_and);
            sop(f, .v128_or);
        }
    }
    set(f, R);
    store(f, R, d, l.keep());
    end(f, k, o, false);
}

/// R = the table index of X's lanes (Y: their biased exponents): for FRECPE 256 + the top 8
/// fraction bits (a), for FRSQRTE `fp.rsqrtTable`'s a' (from 256 + the top 8 bits for an even
/// exponent, 128 + the top 7 for an odd one): 2 * (a & ~1) + 2, or 2a + 1.
fn estimateIndex(f: anytype, l: Lanes, rsqrt: bool) void {
    const shr: Op = if (l.double) .i64x2_shr_u else .i32x4_shr_u;
    const top: u32 = if (l.double) 44 else 15; // the top 8 of the fraction bits
    if (!rsqrt) {
        get(f, X);
        f.w.i32Const(top);
        sop(f, shr);
        konst(f, l.splatBits(0xff));
        sop(f, .v128_and);
        konst(f, l.splatBits(0x100));
        sop(f, .v128_or);
        set(f, R);
        return;
    }
    // Even exponent: 0x202 | (fraction >> (top - 1)) & 0x1fc.
    get(f, X);
    f.w.i32Const(top - 1);
    sop(f, shr);
    konst(f, l.splatBits(0x1fc));
    sop(f, .v128_and);
    konst(f, l.splatBits(0x202));
    sop(f, .v128_or);
    // Odd exponent: 0x101 | (fraction >> top) & 0xfe.
    get(f, X);
    f.w.i32Const(top);
    sop(f, shr);
    konst(f, l.splatBits(0xfe));
    sop(f, .v128_and);
    konst(f, l.splatBits(0x101));
    sop(f, .v128_or);
    // Selected by the exponent's lowest bit.
    get(f, Y);
    konst(f, l.splatBits(1));
    sop(f, .v128_and);
    konst(f, 0);
    sop(f, if (l.double) .i64x2_eq else .i32x4_eq);
    sop(f, .v128_bitselect);
    set(f, R);
}

/// Pushes the 9-bit estimates (in [256, 512)) for the table indexes in R's i32 lanes (uses T0,
/// T1):
/// - FRECPE, `fp.recipTable`: (2^19 / (2a + 1) + 1) / 2. The float quotient (below 1024, so
///   rounded by less than 2^-14) truncates to the integer one: 2^19 is no multiple of the odd
///   2a + 1, so the exact quotient is at least 1/1023 from an integer.
/// - FRSQRTE, `fp.rsqrtTable`: c / 2 with c the least integer with a' * c^2 >= 2^28 (c is in
///   [513, 1023] for every a' in [257, 1022]): ceil(sqrt(2^28 / a')) in floats, which is off by
///   at most one, corrected with the integer products (below 2^31).
fn estimateCore(f: anytype, rsqrt: bool) void {
    const sl: Lanes = .{ .double = false, .bits = 128 };
    if (!rsqrt) {
        konst(f, sl.splat(0x1p19));
        get(f, R);
        f.w.i32Const(1);
        sop(f, .i32x4_shl);
        konst(f, sl.splatBits(1));
        sop(f, .i32x4_add);
        sop(f, .f32x4_convert_i32x4_s);
        sop(f, .f32x4_div);
        sop(f, .i32x4_trunc_sat_f32x4_s);
        konst(f, sl.splatBits(1));
        sop(f, .i32x4_add);
        f.w.i32Const(1);
        sop(f, .i32x4_shr_u);
        return;
    }
    konst(f, sl.splat(0x1p28));
    get(f, R);
    sop(f, .f32x4_convert_i32x4_s);
    sop(f, .f32x4_div);
    sop(f, .f32x4_sqrt);
    sop(f, .f32x4_ceil);
    sop(f, .i32x4_trunc_sat_f32x4_s);
    set(f, T0); // c0
    // c = c0 - [a' * (c0 - 1)^2 >= 2^28] + [a' * c0^2 < 2^28] (the masks are -1 where true).
    get(f, T0);
    get(f, R);
    get(f, T0);
    konst(f, sl.splatBits(1));
    sop(f, .i32x4_sub);
    tee(f, T1);
    get(f, T1);
    sop(f, .i32x4_mul);
    sop(f, .i32x4_mul);
    konst(f, sl.splatBits(1 << 28));
    sop(f, .i32x4_ge_s);
    sop(f, .i32x4_add);
    get(f, R);
    get(f, T0);
    get(f, T0);
    sop(f, .i32x4_mul);
    sop(f, .i32x4_mul);
    konst(f, sl.splatBits(1 << 28));
    sop(f, .i32x4_lt_s);
    sop(f, .i32x4_sub);
    f.w.i32Const(1);
    sop(f, .i32x4_shr_u);
}

/// FRECPX (scalar): the sign, the exponent inverted (zeros and denormals: the largest normal
/// exponent minus one), no fraction. Raises nothing; NaNs go to the helper.
fn recpx(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, d: u5) void {
    const w: *Writer = f.w;
    const fbits: u6 = if (l.double) 52 else 23;
    const emax: u64 = if (l.double) 0x7ff else 0xff;
    const sign: u64 = @as(u64, 1) << @intCast(l.esize() - 1);
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    // A NaN: the magnitude above infinity's.
    scalarOf(f, l, X);
    w.i64Const(sign - 1);
    w.op(.i64_and);
    w.i64Const(emax << fbits);
    w.op(.i64_gt_u);
    bailIf(f);
    w.local(.local_get, emit.state_local);
    scalarOf(f, l, X);
    w.i64Const(sign);
    w.op(.i64_and);
    w.i64Const(emax - 1);
    scalarOf(f, l, X);
    w.i64Const(fbits);
    w.op(.i64_shr_u);
    w.i64Const(emax);
    w.op(.i64_xor);
    w.i64Const(emax);
    w.op(.i64_and);
    scalarOf(f, l, X);
    w.i64Const(emax << fbits);
    w.op(.i64_and);
    w.op(.i64_eqz);
    w.op(.select);
    w.i64Const(fbits);
    w.op(.i64_shl);
    w.op(.i64_or);
    storeScalar(f, d);
    end(f, k, o, false);
}

/// Pushes the low 32 or 64 bits of local i (an i64).
fn scalarOf(f: anytype, l: Lanes, i: u32) void {
    get(f, i);
    es.op(f.w, .i64x2_extract_lane);
    f.w.byte(0);
    if (!l.double) {
        f.w.i64Const(0xffff_ffff);
        f.w.op(.i64_and);
    }
}

// More conversions.

/// FCVTXN, FCVTXN2 (double to single precision, rounding to odd): wasm's rounding to nearest,
/// moved to the truncation (one down in magnitude where it rounded up) and the lowest bit set
/// where inexact. Operands outside the normal single precision range go to the helper.
fn narrowOdd(f: anytype, k: ir.Ref, o: ir.Simd, scalar: bool, high: bool, n: u5, d: u5) void {
    const dl: Lanes = .{ .double = true, .bits = if (scalar) 64 else 128 };
    const to32 = [16]u8{ 0, 1, 2, 3, 8, 9, 10, 11, 0, 1, 2, 3, 8, 9, 10, 11 };
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    absWithin(f, dl, X, 0x1p-126, std.math.floatMax(f32));
    isZero(f, dl, X);
    sop(f, .v128_or);
    bailUnless(f, dl.keep());
    get(f, X);
    sop(f, .f32x4_demote_f64x2_zero);
    tee(f, R);
    sop(f, .f64x2_promote_low_f32x4);
    set(f, T4);
    // T0: inexact; T1: rounded up in magnitude (64-bit masks).
    get(f, T4);
    get(f, X);
    fop(f, dl, .ne);
    set(f, T0);
    get(f, T4);
    fop(f, dl, .abs);
    get(f, X);
    fop(f, dl, .abs);
    sop(f, .f64x2_gt);
    set(f, T1);
    // R + (-1 where rounded up), | 1 where inexact, in the 32-bit lanes.
    get(f, R);
    get(f, T1);
    get(f, T1);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&to32);
    sop(f, .i32x4_add);
    get(f, T0);
    get(f, T0);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&to32);
    konst(f, es.replicate(1, 32));
    sop(f, .v128_and);
    sop(f, .v128_or);
    set(f, R);
    if (high) {
        ld(f, d);
        get(f, R);
        es.op(f.w, .i8x16_shuffle);
        f.w.bytes(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
        set(f, R);
    }
    store(f, R, d, if (scalar) es.lowBits(32) else if (high) es.lowBits(128) else es.lowBits(64));
    get(f, T0);
    inexact(f, dl.keep());
    end(f, k, o, false);
}

/// Pushes the half precision values (in the low 16 bits of the i32 lanes) of the single
/// precision lanes of X, rounded to nearest; leaves for the helper unless every lane in `keep`
/// is a zero or rounds to a normal half precision number (2^-14 <= |x| < 65520), and raises IXC
/// for those that aren't exact. Uses T0, T1.
fn toHalf(f: anytype, keep: u128) void {
    const sl: Lanes = .{ .double = false, .bits = 128 };
    halfRange(f, sl);
    isZero(f, sl, X);
    set(f, T1);
    get(f, T1);
    sop(f, .v128_or);
    bailUnless(f, keep);
    // The magnitude rebiased (2^-14 is 0x0080_0000), rounded at bit 13 to even.
    get(f, X);
    konst(f, sl.splatBits(0x7fff_ffff));
    sop(f, .v128_and);
    tee(f, T0);
    konst(f, sl.splatBits(112 << 23));
    sop(f, .i32x4_sub);
    tee(f, T0); // r
    konst(f, sl.splatBits(0xfff));
    sop(f, .i32x4_add);
    get(f, T0);
    f.w.i32Const(13);
    sop(f, .i32x4_shr_u);
    konst(f, sl.splatBits(1));
    sop(f, .v128_and);
    sop(f, .i32x4_add);
    f.w.i32Const(13);
    sop(f, .i32x4_shr_u);
    get(f, T1);
    sop(f, .v128_andnot); // zeros: no magnitude
    get(f, X);
    f.w.i32Const(16);
    sop(f, .i32x4_shr_u);
    konst(f, sl.splatBits(0x8000));
    sop(f, .v128_and);
    sop(f, .v128_or);
    // Inexact: fraction bits below the half's (zeros have none).
    get(f, X);
    konst(f, sl.splatBits(0x1fff));
    sop(f, .v128_and);
    konst(f, 0);
    sop(f, .i32x4_ne);
    inexact(f, keep);
}

/// Pushes 2^-14 <= |X| < 65520: what rounds to a normal half precision number.
fn halfRange(f: anytype, l: Lanes) void {
    get(f, X);
    fop(f, l, .abs);
    konst(f, l.splat(0x1p-14));
    fop(f, l, .ge);
    get(f, X);
    fop(f, l, .abs);
    konst(f, l.splat(65520));
    fop(f, l, .lt);
    sop(f, .v128_and);
}

/// Pushes the single precision values of the half precision ones in the low 16 bits of X's
/// i32 lanes (exact; the half's magnitude in the single's low bits, times 2^112, denormals
/// included); leaves for the helper if a lane in `keep` is a NaN.
fn fromHalf(f: anytype, keep: u128) void {
    const sl: Lanes = .{ .double = false, .bits = 128 };
    get(f, X);
    konst(f, sl.splatBits(0x7fff));
    sop(f, .v128_and);
    tee(f, T0);
    konst(f, sl.splatBits(0x7c00));
    sop(f, .i32x4_gt_u);
    sop(f, .v128_not);
    bailUnless(f, keep);
    konst(f, sl.splatBits(0x7f80_0000));
    get(f, T0);
    f.w.i32Const(13);
    sop(f, .i32x4_shl);
    konst(f, sl.splat(0x1p112));
    fop(f, sl, .mul);
    get(f, T0);
    konst(f, sl.splatBits(0x7c00));
    sop(f, .i32x4_eq);
    sop(f, .v128_bitselect);
    get(f, X);
    konst(f, sl.splatBits(0x8000));
    sop(f, .v128_and);
    f.w.i32Const(16);
    sop(f, .i32x4_shl);
    sop(f, .v128_or);
}

/// FCVTN, FCVTN2 (single to half precision): into the lower half (the upper one cleared) or the
/// upper half (the lower one kept).
fn singleToHalf(f: anytype, k: ir.Ref, o: ir.Simd, high: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    toHalf(f, es.lowBits(128));
    ld(f, d);
    es.op(f.w, .i8x16_shuffle);
    f.w.bytes(&es.narrowLanes(high, 1));
    set(f, R);
    store(f, R, d, if (high) es.lowBits(128) else es.lowBits(64));
    end(f, k, o, false);
}

/// FCVTL, FCVTL2 (half to single precision) of the lower (upper) half.
fn halfToSingle(f: anytype, k: ir.Ref, o: ir.Simd, high: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    sop(f, if (high) .i32x4_extend_high_i16x8_u else .i32x4_extend_low_i16x8_u);
    set(f, X);
    fromHalf(f, es.lowBits(128));
    set(f, R);
    store(f, R, d, es.lowBits(128));
    end(f, k, o, false);
}

/// FCVT Hd, Sn and FCVT Hd, Dn.
fn scalarToHalf(f: anytype, k: ir.Ref, o: ir.Simd, from_double: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    if (!from_double) {
        toHalf(f, es.lowBits(32));
    } else {
        // In the 64-bit lanes, rounded at bit 42.
        const dl: Lanes = .{ .double = true, .bits = 64 };
        halfRange(f, dl);
        isZero(f, dl, X);
        set(f, T1);
        get(f, T1);
        sop(f, .v128_or);
        bailUnless(f, dl.keep());
        get(f, X);
        konst(f, dl.splatBits(std.math.maxInt(u63)));
        sop(f, .v128_and);
        konst(f, dl.splatBits((1023 - 15) << 52));
        sop(f, .i64x2_sub);
        tee(f, T0);
        konst(f, dl.splatBits((1 << 41) - 1));
        sop(f, .i64x2_add);
        get(f, T0);
        f.w.i32Const(42);
        sop(f, .i64x2_shr_u);
        konst(f, dl.splatBits(1));
        sop(f, .v128_and);
        sop(f, .i64x2_add);
        f.w.i32Const(42);
        sop(f, .i64x2_shr_u);
        get(f, T1);
        sop(f, .v128_andnot);
        get(f, X);
        f.w.i32Const(48);
        sop(f, .i64x2_shr_u);
        konst(f, dl.splatBits(0x8000));
        sop(f, .v128_and);
        sop(f, .v128_or);
        get(f, X);
        konst(f, dl.splatBits((1 << 42) - 1));
        sop(f, .v128_and);
        konst(f, 0);
        sop(f, .i64x2_ne);
        inexact(f, dl.keep());
    }
    set(f, R);
    store(f, R, d, es.lowBits(16));
    end(f, k, o, false);
}

/// FCVT Sd, Hn and FCVT Dd, Hn.
fn halfToScalar(f: anytype, k: ir.Ref, o: ir.Simd, to_double: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    fromHalf(f, es.lowBits(32));
    if (to_double) sop(f, .f64x2_promote_low_f32x4);
    set(f, R);
    store(f, R, d, es.lowBits(if (to_double) 64 else 32));
    end(f, k, o, false);
}

/// FCCMP, FCCMPE: NZCV of Vn against Vm if the condition holds, else the immediate's. NaN
/// operands go to the helper.
fn fccmp(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, n: u5, m: u5) void {
    const w: *Writer = f.w;
    const insn = o.insn;
    begin(f, true, true);
    ld(f, n);
    set(f, X);
    ld(f, m);
    set(f, Y);
    notNaN(f, l, X);
    notNaN(f, l, Y);
    sop(f, .v128_and);
    lane0(f, l);
    w.op(.i64_eqz);
    bailIf(f);
    for ([_]struct { FOp, u64 }{ .{ .lt, 0x8000_0000 }, .{ .eq, 0x6000_0000 }, .{ .gt, 0x2000_0000 } }, 0..) |c, i| {
        get(f, X);
        get(f, Y);
        fop(f, l, c[0]);
        lane0(f, l);
        w.i64Const(c[1]);
        w.op(.i64_and);
        if (i != 0) w.op(.i64_or);
    }
    w.i64Const(@as(u64, insn & 0xf) << 28);
    f.condition(o.a, @enumFromInt(insn >> 12 & 0xf));
    w.i64Const(0);
    w.op(.i64_ne);
    w.op(.select);
    end(f, k, o, true);
}

test "inlining covers the common FP instructions" {
    // Each must be one `emitInline` takes; checked by emitting into a scratch function.
    const insns = [_]u32{
        0x1e62_2820, // fadd d0, d1, d2
        0x1e22_3820, // fsub s0, s1, s2
        0x1e62_0820, // fmul d0, d1, d2
        0x1e22_1820, // fdiv s0, s1, s2
        0x1e61_c020, // fsqrt d0, d1
        0x1e62_2020, // fcmp d1, d2
        0x1e20_2038, // fcmpe s1, #0.0
        0x9e67_0020, // fmov d0, x1
        0x9e66_0020, // fmov x0, d1
        0x1e60_4020, // fmov d0, d1
        0x1e6e_1000, // fmov d0, #1.0
        0x1e62_0020, // scvtf d0, w1
        0x9e23_0020, // ucvtf s0, x1
        0x9e78_0020, // fcvtzs x0, d1
        0x1e39_0020, // fcvtzu w0, s1
        0x1e22_c020, // fcvt d0, s1
        0x1e62_4020, // fcvt s0, d1
        0x1f02_0c20, // fmadd s0, s1, s2, s3
        0x1e62_4c20, // fcsel d0, d1, d2, mi
        0x1f42_0c20, // fmadd d0, d1, d2, d3
        0x1f62_8c20, // fnmsub d0, d1, d2, d3
        0x4e62_cc20, // fmla v0.2d, v1.2d, v2.2d
        0x4fc2_5820, // fmls v0.2d, v1.2d, v2.d[1]
        0x1e65_4020, // frintm d0, d1
        0x1e26_4020, // frinta s0, s1
        0x1e67_4020, // frintx d0, d1
        0x4e21_8820, // frintn v0.4s, v1.4s
        0x6e61_8820, // frinta v0.2d, v1.2d
        0x0ea1_8820, // frintp v0.2s, v1.2s
        0x4ee1_9820, // frintz v0.2d, v1.2d
        0x6ea1_9820, // frinti v0.4s, v1.4s
        0x6e21_9820, // frintx v0.4s, v1.4s
        0x0e61_7820, // fcvtl v0.2d, v1.2s
        0x4e61_7820, // fcvtl2 v0.2d, v1.4s
        0x0e61_6820, // fcvtn v0.2s, v1.2d
        0x4e61_6820, // fcvtn2 v0.4s, v1.2d
        0x6e30_f820, // fmaxv s0, v1.4s
        0x6eb0_c820, // fminnmv s0, v1.4s
        0x6ea2_d420, // fabd v0.4s, v1.4s, v2.4s
        0x7ee2_d420, // fabd d0, d1, d2
        0x7e70_d820, // faddp d0, v1.2d
        0x7e30_d820, // faddp s0, v1.2s
        0x7e62_e420, // fcmge d0, d1, d2
        0x7ea2_ec20, // facgt s0, s1, s2
        0x5ee0_d820, // fcmeq d0, d1, #0.0
        0x5e61_d820, // scvtf d0, d1
        0x7e21_d820, // ucvtf s0, s1
        0x5ee1_b820, // fcvtzs d0, d1
        0x5fc2_9820, // fmul d0, d1, v2.d[1]
        0x5fa2_1820, // fmla s0, s1, v2.s[3]
        0x5e62_dc20, // fmulx d0, d1, d2
        0x4e22_d420, // fadd v0.4s, v1.4s, v2.4s
        0x6e62_dc20, // fmul v0.2d, v1.2d, v2.2d
        0x6e62_fc20, // fdiv v0.2d, v1.2d, v2.2d
        0x4e22_cc20, // fmla v0.4s, v1.4s, v2.4s
        0x6e21_d820, // ucvtf v0.4s, v1.4s
        0x4e61_d820, // scvtf v0.2d, v1.2d
        0x4ea1_b820, // fcvtzs v0.4s, v1.4s
        0x6ea1_f820, // fsqrt v0.4s, v1.4s
        0x4ea0_f820, // fabs v0.4s, v1.4s
        0x6e22_e420, // fcmge v0.4s, v1.4s, v2.4s
        0x4ea0_d820, // fcmeq v0.4s, v1.4s, #0.0
        0x6e22_d420, // faddp v0.4s, v1.4s, v2.4s
        0x4e22_f420, // fmax v0.4s, v1.4s, v2.4s
        0x4f82_1020, // fmla v0.4s, v1.4s, v2.s[0]
        0x4fc2_9820, // fmul v0.2d, v1.2d, v2.d[1]
        0x1e27_0020, // fmov s0, w1
        0x1e26_0020, // fmov w0, s1
        0x9eaf_0020, // fmov v0.d[1], x1
        0x9eae_0020, // fmov x0, v1.d[1]
        0x1e61_4020, // fneg d0, d1
        0x1e22_8820, // fnmul s0, s1, s2
        0x1e62_6820, // fmaxnm d0, d1, d2
        0x1e7f_1404, // fccmp d0, d31, #4, ne
        0x1e22_a430, // fccmpe s1, s2, #0, ge
        0x4ea1_d820, // frecpe v0.4s, v1.4s
        0x4ee1_d820, // frecpe v0.2d, v1.2d
        0x5ea1_d820, // frecpe s0, s1
        0x5ee1_d820, // frecpe d0, d1
        0x6ea1_d820, // frsqrte v0.4s, v1.4s
        0x2ea1_d820, // frsqrte v0.2s, v1.2s
        0x6ee1_d820, // frsqrte v0.2d, v1.2d
        0x7ee1_d820, // frsqrte d0, d1
        0x4e22_fc20, // frecps v0.4s, v1.4s, v2.4s
        0x5e62_fc20, // frecps d0, d1, d2
        0x4ee2_fc20, // frsqrts v0.2d, v1.2d, v2.2d
        0x5ea2_fc20, // frsqrts s0, s1, s2
        0x5ea1_f820, // frecpx s0, s1
        0x5ee1_f820, // frecpx d0, d1
        0x4f30_e420, // scvtf v0.4s, v1.4s, #16
        0x6f40_e420, // ucvtf v0.2d, v1.2d, #64
        0x4f3f_fc20, // fcvtzs v0.4s, v1.4s, #1
        0x6f60_fc20, // fcvtzu v0.2d, v1.2d, #32
        0x5f20_e420, // scvtf s0, s1, #32
        0x5f79_fc20, // fcvtzs d0, d1, #7
        0x1e42_c000, // scvtf d0, w0, #16
        0x9e03_0000, // ucvtf s0, x0, #64
        0x1e18_e020, // fcvtzs w0, s1, #8
        0x9e59_0420, // fcvtzu x0, d1, #63
        0x1e23_c020, // fcvt h0, s1
        0x1e63_c020, // fcvt h0, d1
        0x1ee2_4020, // fcvt s0, h1
        0x1ee2_c020, // fcvt d0, h1
        0x0e21_7820, // fcvtl v0.4s, v1.4h
        0x4e21_7820, // fcvtl2 v0.4s, v1.8h
        0x0e21_6820, // fcvtn v0.4h, v1.4s
        0x4e21_6820, // fcvtn2 v0.8h, v1.4s
        0x2e61_6820, // fcvtxn v0.2s, v1.2d
        0x6e61_6820, // fcvtxn2 v0.4s, v1.2d
        0x7e61_6820, // fcvtxn s0, d1
        0x7e30_f820, // fmaxp s0, v1.2s
        0x7ef0_c820, // fminnmp d0, v1.2d
        0x6e22_f420, // fmaxp v0.4s, v1.4s, v2.4s
        0x6ee2_f420, // fminp v0.2d, v1.2d, v2.2d
        0x2e22_c420, // fmaxnmp v0.2s, v1.2s, v2.2s
    };
    for (insns) |insn| for ([_]bool{ false, true }) |fma| {
        errdefer std.debug.print("0x{x:0>8}, fma {}\n", .{ insn, fma });
        _ = try simd.classify(insn);
        var buf: [16384]u8 = undefined;
        var w: Writer = .{ .buf = &buf };
        var t: es.Probe = .{ .w = &w };
        t.layout.fma = fma;
        try std.testing.expect(emitInline(&t, 1, .{ .insn = insn, .a = 0 }));
        try std.testing.expect(!t.w.overflow);
        try std.testing.expect(w.len <= es.max_inline_bytes);
        try es.validateProbe(w.written());
    };
}

/// The double precision multiply-add of `mulAddDouble` on one lane, for the tests: the result
/// and whether it is inexact, or null where the inline code takes the helper.
fn mulAddModel(addend: f64, a: f64, b: f64) ?struct { f64, bool } {
    if (!(@abs(a) <= 0x1p990) or !(@abs(b) <= 0x1p990) or !(@abs(addend) <= 0x1p1000)) return null;
    const uh = a * b;
    if (!(@abs(uh) >= 0x1p-900 and @abs(uh) <= 0x1p1000)) return null;
    const ah, const al = splitModel(a);
    const bh, const bl = splitModel(b);
    const ul = al * bl - (((uh - ah * bh) - al * bh) - ah * bl);
    const th, const tl = twoSumModel(addend, uh);
    const s, const t = twoSumModel(tl, ul);
    // Round to odd: an inexact s with an even significand moves to its odd neighbour toward t.
    var bits: u64 = @bitCast(s);
    if (t != 0 and bits & 1 == 0) bits +%= if ((bits ^ @as(u64, @bitCast(t))) >> 63 == 0) 1 else std.math.maxInt(u64);
    const v: f64 = @bitCast(bits);
    const z, const e = twoSumModel(th, v);
    if (!(@abs(z) >= 0x1p-900 and @abs(z) <= 0x1p1000)) return null;
    return .{ z, t != 0 or e != 0 };
}

fn splitModel(x: f64) struct { f64, f64 } {
    const c = 134217729.0 * x;
    const hi = c - (c - x);
    return .{ hi, x - hi };
}

/// x + y rounded, and its error.
fn twoSumModel(x: f64, y: f64) struct { f64, f64 } {
    const s = x + y;
    const bb = s - x;
    return .{ s, (x - (s - bb)) + (y - bb) };
}

test "the emulated double precision multiply-add is the architecture's" {
    var prng: std.Random.DefaultPrng = .init(0xfa57);
    const r = prng.random();
    const edges = [_]f64{ 1, -1, 0x1p-900, 0x1p990, 0x1.0000000000001p0, 0x1.fffffffffffffp-1, 3, 1.0 / 3.0, 0x1p-1074, 0x1p-1022, 0x1p1000, -0x1p-500, 0x1p52, 0x1p53 + 2, 0.1 };
    var checked: u32 = 0;
    var inexact_seen: u32 = 0;
    for (0..400_000) |i| {
        // Random operands near each other's scale, products near the addend (cancellation),
        // and edge cases.
        var a: f64 = @bitCast(r.int(u64) & ~@as(u64, 0x7ff << 52) | @as(u64, r.intRangeAtMost(u64, 900, 1150)) << 52);
        var b: f64 = @bitCast(r.int(u64) & ~@as(u64, 0x7ff << 52) | @as(u64, r.intRangeAtMost(u64, 900, 1150)) << 52);
        var c: f64 = switch (i % 4) {
            0 => -(a * b),
            1 => -(a * b) * (1 + @as(f64, @floatFromInt(r.int(u8))) * 0x1p-52),
            2 => @bitCast(r.int(u64)),
            else => edges[r.uintLessThan(usize, edges.len)],
        };
        if (i % 7 == 0) a = edges[r.uintLessThan(usize, edges.len)];
        if (i % 11 == 0) b = edges[r.uintLessThan(usize, edges.len)];
        if (i % 13 == 0) c = @bitCast(@as(u64, @bitCast(c)) ^ 1);
        const got = mulAddModel(c, a, b) orelse continue;
        var env: fp.Env = .{ .fpcr = 0 };
        const want = fp.mulAdd(u64, @bitCast(c), @bitCast(a), @bitCast(b), &env);
        errdefer std.debug.print("{x} {x} {x}: {x} {}, want {x} {x}\n", .{ @as(u64, @bitCast(a)), @as(u64, @bitCast(b)), @as(u64, @bitCast(c)), @as(u64, @bitCast(got[0])), got[1], want, env.flags });
        try std.testing.expectEqual(want, @as(u64, @bitCast(got[0])));
        try std.testing.expectEqual(@as(u32, if (got[1]) fp.ixc else 0), env.flags);
        checked += 1;
        if (got[1]) inexact_seen += 1;
    }
    try std.testing.expect(checked > 200_000 and inexact_seen > 100_000 and checked - inexact_seen > 1000);
}

/// `mulAddFused` on one lane, for the tests: the result, or null where the inline code takes the
/// helper, if IXC is set already ...
fn fusedModel(comptime T: type, addend: T, x: T, y: T) ?T {
    const r: FusedRanges = if (T == f64) .double else .single;
    const z = @mulAdd(T, x, y, addend);
    if (@abs(z) >= @as(T, @floatCast(r.min)) and @abs(z) <= @as(T, @floatCast(r.max))) return z;
    if ((x == 0 or y == 0) and @abs(z) < std.math.inf(T)) return z;
    if (z == 0 and @abs(addend) >= @as(T, @floatCast(r.low))) return z;
    return null;
}

/// ... and if it is clear: whether the result `z` is inexact.
fn fusedInexact(comptime T: type, addend: T, x: T, y: T, z: T) ?bool {
    const r: FusedRanges = if (T == f64) .double else .single;
    const p = x * y;
    const low: T = @floatCast(r.low);
    const high: T = @floatCast(r.high);
    if (!(@abs(p) >= low and @abs(p) <= high and @abs(addend) < high) and x != 0 and y != 0) return null;
    const a, const b = twoSum(T, addend, @mulAdd(T, x, y, -p));
    const g, const h = twoSum(T, p, a);
    return ((g - z) + h) + b != 0;
}

fn twoSum(comptime T: type, x: T, y: T) struct { T, T } {
    const s = x + y;
    const bb = s - x;
    return .{ s, (x - (s - bb)) + (y - bb) };
}

test "the host's multiply-add is the architecture's, and its error says whether it is exact" {
    var prng: std.Random.DefaultPrng = .init(0xf3a);
    const r = prng.random();
    inline for (.{ f32, f64 }) |T| {
        const U = std.meta.Int(.unsigned, @bitSizeOf(T));
        const fraction = std.math.floatMantissaBits(T);
        const bias = std.math.floatExponentMax(T);
        const ranges: FusedRanges = if (T == f64) .double else .single;
        // The ends of the ranges and of the format, as exponents.
        const ends = [_]i32{ 0, 1 - bias, 2 - bias, 3 - bias, -fraction, fraction, bias, bias - 1, std.math.ilogb(ranges.low), std.math.ilogb(ranges.high) };
        var results: u32 = 0;
        var inexact_seen: u32 = 0;
        var exact_seen: u32 = 0;
        for (0..1_000_000) |i| {
            var v: [3]T = undefined;
            for (&v) |*x| {
                x.* = @bitCast(r.int(U)); // NaNs, infinities and denormals too
                if (i % 16 != 0) x.* = std.math.ldexp(@as(T, if (i % 3 == 0) @floatFromInt(r.int(i8)) else @bitCast(r.int(U) >> 1 & (1 << fraction) - 1 | bias << fraction)), r.intRangeAtMost(i32, -4, 4));
            }
            var x, const y, var c = v;
            if (i % 2 == 0) {
                // The product's exponent at one of the ends, or the addend's or the result's.
                x = std.math.ldexp(x, ends[r.uintLessThan(usize, ends.len)] + r.intRangeAtMost(i32, -2, 2));
                c = std.math.ldexp(c, ends[r.uintLessThan(usize, ends.len)] + r.intRangeAtMost(i32, -2, 2));
            }
            switch (r.uintLessThan(u32, 8)) {
                0 => c = -(x * y),
                1 => c = @bitCast(@as(U, @bitCast(-(x * y))) +% r.int(u3)),
                2 => c = x * y * std.math.ldexp(@as(T, 1), r.intRangeAtMost(i32, -2 * fraction - 4, 2 * fraction + 4)),
                3 => c = 0,
                4 => if (r.uintLessThan(u32, 8) == 0) {
                    x = -0.0;
                },
                else => {},
            }
            const z = fusedModel(T, c, x, y) orelse continue;
            var env: fp.Env = .{ .fpcr = 0 };
            const want = fp.mulAdd(U, @bitCast(c), @bitCast(x), @bitCast(y), &env);
            errdefer std.debug.print("{x} + {x} * {x}: {x}, want {x}, flags {x}\n", .{ c, x, y, z, @as(T, @bitCast(want)), env.flags });
            try std.testing.expectEqual(want, @as(U, @bitCast(z)));
            try std.testing.expectEqual(0, env.flags & ~fp.ixc); // no overflow, no underflow
            results += 1;
            const inexact_ = fusedInexact(T, c, x, y, z) orelse continue;
            try std.testing.expectEqual(@as(u32, if (inexact_) fp.ixc else 0), env.flags);
            if (inexact_) inexact_seen += 1 else exact_seen += 1;
        }
        try std.testing.expect(results > 500_000 and inexact_seen > 200_000 and exact_seen > 50_000);
    }
}

/// The estimates of `estimate` on one lane, as the inline code computes them (f32 arithmetic
/// on the index), or null where it takes the helper.
fn estimateModel(comptime T: type, x: T, rsqrt: bool) ?T {
    const double = T == u64;
    const fbits: u6 = if (double) 52 else 23;
    const e: u64 = if (rsqrt) x >> fbits else x >> fbits & (if (double) 0x7ff else 0xff);
    const limit: u64 = if (double) (if (rsqrt) 2046 else 2044) else if (rsqrt) 254 else 252;
    if (e < 1 or e > limit) return null;
    const top: u6 = fbits - 8;
    const a: u32 = if (!rsqrt)
        @intCast(0x100 | (x >> top & 0xff))
    else if (e & 1 == 0)
        @intCast(0x202 | (x >> (top - 1) & 0x1fc))
    else
        @intCast(0x101 | (x >> top & 0xfe));
    var est: u32 = undefined;
    if (!rsqrt) {
        const q: f32 = 0x1p19 / @as(f32, @floatFromInt(2 * a + 1));
        est = (@as(u32, @intFromFloat(q)) + 1) >> 1;
    } else {
        const c0: i32 = @intFromFloat(@ceil(@sqrt(@as(f32, 0x1p28) / @as(f32, @floatFromInt(a)))));
        const ai: i32 = @intCast(a);
        var c = c0;
        if (ai * (c0 - 1) * (c0 - 1) >= 1 << 28) c -= 1;
        if (ai * c0 * c0 < 1 << 28) c += 1;
        est = @intCast(c >> 1);
    }
    const bias: u64 = if (double) 1023 else 127;
    const exp: u64 = if (rsqrt) (3 * bias - 1 - e) >> 1 else 2 * bias - 1 - e;
    const sign: T = if (rsqrt) 0 else x & @as(T, 1) << (@bitSizeOf(T) - 1);
    return sign | @as(T, @intCast(exp)) << fbits | @as(T, est & 0xff) << top;
}

test "the inline estimates are the Arm ARM's" {
    var prng: std.Random.DefaultPrng = .init(0xe57);
    const r = prng.random();
    inline for (.{ u32, u64 }) |T| {
        const fbits = if (T == u64) 52 else 23;
        const emax = if (T == u64) 0x7ff else 0xff;
        for ([_]bool{ false, true }) |rsqrt| {
            var inline_cases: u32 = 0;
            // Every 9-bit table index (the top fraction bits with the exponent's parity), at
            // every exponent (and random ones in double precision), both signs, random low bits.
            for (0..512) |top9| {
                for (0..emax + 1) |e_in| {
                    const e: T = if (T == u64 and e_in > 40 and e_in < emax - 40) r.intRangeAtMost(T, 1, emax - 1) else @intCast(e_in);
                    if (T == u64 and e_in > 80 and e_in < emax - 40) continue;
                    const frac: T = @as(T, @intCast(top9 & 0xff)) << (fbits - 8) | (r.int(T) & ((@as(T, 1) << (fbits - 8)) - 1));
                    const x: T = @as(T, r.int(u1)) << (@bitSizeOf(T) - 1) | (e & ~@as(T, 1) | @as(T, @intCast(top9 >> 8))) << fbits | frac;
                    var env: fp.Env = .{ .fpcr = 0 };
                    const want = if (rsqrt) fp.rsqrtEstimate(T, x, &env) else fp.recipEstimate(T, x, &env);
                    if (estimateModel(T, x, rsqrt)) |got| {
                        errdefer std.debug.print("{x} rsqrt={}: {x}, want {x}\n", .{ x, rsqrt, got, want });
                        try std.testing.expectEqual(want, got);
                        try std.testing.expectEqual(@as(u32, 0), env.flags);
                        inline_cases += 1;
                    }
                }
            }
            try std.testing.expect(inline_cases > 20_000);
        }
    }
}

/// `toHalf` and `fromHalf` on one lane, or null where the inline code takes the helper.
fn toHalfModel(x: u32) ?struct { u16, bool } {
    const v: f32 = @bitCast(x);
    if (v != 0 and !(@abs(v) >= 0x1p-14 and @abs(v) < 65520)) return null;
    if (v == 0) return .{ @intCast(x >> 16 & 0x8000), false };
    const r = (x & 0x7fff_ffff) -% (112 << 23);
    const h = (r +% 0xfff +% (r >> 13 & 1)) >> 13;
    return .{ @intCast(h | (x >> 16 & 0x8000)), x & 0x1fff != 0 };
}

fn fromHalfModel(h: u16) ?u32 {
    const mag: u32 = h & 0x7fff;
    if (mag > 0x7c00) return null;
    const v: u32 = if (mag == 0x7c00) 0x7f80_0000 else @bitCast(@as(f32, @bitCast(mag << 13)) * 0x1p112);
    return v | @as(u32, h & 0x8000) << 16;
}

test "the inline half precision conversions are the Arm ARM's" {
    for (0..1 << 16) |i| {
        const h: u16 = @intCast(i);
        var env: fp.Env = .{ .fpcr = 0 };
        const want = fp.convert(u32, u16, h, &env, .tie_even);
        const got = fromHalfModel(h) orelse continue;
        try std.testing.expectEqual(want, got);
        try std.testing.expectEqual(@as(u32, 0), env.flags);
    }
    // Every half precision value and the singles around it and halfway to the next one.
    var checked: u32 = 0;
    for (0..1 << 16) |i| {
        const h: u16 = @intCast(i);
        var env0: fp.Env = .{ .fpcr = 0 };
        const base = fp.convert(u32, u16, h, &env0, .tie_even);
        for ([_]u32{ 0, 1, 0xfff, 0x1000, 0x1001, 0x1fff, 0x2000 }) |delta| for ([_]bool{ false, true }) |down| {
            const x = if (down) base -% delta else base +% delta;
            var env: fp.Env = .{ .fpcr = 0 };
            const want = fp.convert(u16, u32, x, &env, .tie_even);
            const got = toHalfModel(x) orelse continue;
            errdefer std.debug.print("{x}: {x} {}, want {x} {x}\n", .{ x, got[0], got[1], want, env.flags });
            try std.testing.expectEqual(want, got[0]);
            try std.testing.expectEqual(@as(u32, if (got[1]) fp.ixc else 0), env.flags);
            checked += 1;
        };
    }
    try std.testing.expect(checked > 500_000);
}
