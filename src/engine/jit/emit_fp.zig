//! FP instructions that the JIT emits as wasm SIMD instead of calling the engine's helper:
//! scalar FP moves, and single and double precision arithmetic, compares and conversions, scalar
//! and vector. Scalars use lane 0 of a vector operation: one code path for both.
//!
//! Wasm floats round to nearest and raise no flags, so FP arithmetic is inline only on the fast
//! path of cpu/fp_fast.zig, and gives the same results and FPSR flags as cpu/fp.zig:
//! - A guard on FPCR (round to nearest, no flush to zero; `fp_fast.applies`) comes first.
//! - Then a lane check: every active lane must be in the range where the host's result is the
//!   architecture's and the inexactness test below is exact. NaN and infinite operands or results,
//!   overflow and underflow, division by zero and invalid operations fail it.
//! - Inexact (IXC) is detected as in cpu/fp_fast.zig: Fast2Sum for sums, products of single
//!   precision values in double precision, Dekker's exact product for double precision, TwoSum
//!   for the single precision multiply-add, and conversions back.
//! - If either fails, nothing has been written yet, and the instruction goes to the helper
//!   (which still has the fast path in software for the cases inside its ranges).
//! The interpreter (check mode's reference) keeps the software path, so check mode compares the
//! two.
//!
//! Integer and data movement instructions are jit/emit_simd.zig.

const std = @import("std");
const emit = @import("emit.zig");
const ir = @import("../ir/ir.zig");
const simd = @import("../cpu/a64/simd.zig");
const fp = @import("../cpu/fp.zig");
const es = @import("emit_simd.zig");
const Op = es.Op;
const Writer = emit.Writer;

/// FPCR bits that must be clear for the fast path: RMode and FZ (`fp_fast.applies`).
const fpcr_slow: u64 = fp.fpcr_fz | 3 << fp.fpcr_rmode_shift;

/// Emits `simd` op `k` inline if it is an FP instruction done here; returns false (having
/// emitted nothing) otherwise.
pub fn emitInline(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    if (insn >> 25 & 7 != 0b111) return false;
    if (insn >> 28 & 1 == 1) {
        if (insn >> 30 & 1 == 0) return scalarFp(f, k, o);
        return false; // AdvSIMD scalar FP: the helper
    }
    if (insn >> 31 != 0) return false;
    return vectorFp(f, k, o);
}

/// The active lanes of an operation: single or double precision, in the low `bits` bits
/// (32 or 64 for scalars, 64 or 128 for vectors).
const Lanes = struct {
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
        };
    }
};

// v128 scratch locals.
const X = 0;
const Y = 1;
const R = 2;
const C = 3;
// Dekker's product, and the multiply-add's halves.
const T0 = 4;
const T1 = 5;
const T2 = 6;
const T3 = 7;
const T4 = 8;
const T5 = 9;
const OK = 10;
const IX = 11;

// Emission helpers.

fn get(f: anytype, i: u32) void {
    f.w.local(.local_get, f.vlocal(i));
}

fn set(f: anytype, i: u32) void {
    f.w.local(.local_set, f.vlocal(i));
}

fn tee(f: anytype, i: u32) void {
    f.w.local(.local_tee, f.vlocal(i));
}

fn sop(f: anytype, o: Op) void {
    es.op(f.w, o);
}

fn fop(f: anytype, l: Lanes, x: FOp) void {
    es.op(f.w, l.op(x));
}

fn konst(f: anytype, c: u128) void {
    es.constant(f.w, c);
}

fn ld(f: anytype, n: u5) void {
    es.loadV(f.w, n);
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
fn begin(f: anytype, result: bool, fpcr_guard: bool) void {
    const w: *Writer = f.w;
    w.op(.block);
    w.byte(if (result) @intFromEnum(emit.ValType.i64) else emit.void_block);
    w.op(.block);
    w.byte(emit.void_block);
    if (fpcr_guard) {
        w.local(.local_get, emit.state_local);
        w.mem(.i64_load, 3, es.state_fpcr);
        w.i64Const(fpcr_slow);
        w.op(.i64_and);
        w.op(.i32_wrap_i64);
        bailIf(f);
    }
}

/// Leaves for the helper if the i32 on the stack is non-zero.
fn bailIf(f: anytype) void {
    f.w.op(.br_if);
    f.w.uleb(0);
}

/// Leaves for the helper unless every lane in `keep` of the mask on the stack is set.
fn bailUnless(f: anytype, keep: u128) void {
    sop(f, .v128_not);
    konst(f, keep);
    sop(f, .v128_and);
    sop(f, .v128_any_true);
    bailIf(f);
}

/// Closes the structure: the fast path's end (with its result on the stack, if any), then the
/// helper call.
fn end(f: anytype, k: ir.Ref, o: ir.Simd, result: bool) void {
    const w: *Writer = f.w;
    w.op(.br);
    w.uleb(1);
    w.op(.end);
    f.helper(o);
    if (!result) w.op(.drop);
    w.op(.end);
    if (result) f.result(k) else f.noResult(k);
}

/// FPSR |= `bit` if any lane in `keep` of the mask pushed by `mask` is set: call `flagsBegin`,
/// push the mask, then `flagsEnd`.
fn flagsBegin(f: anytype) void {
    f.w.local(.local_get, emit.state_local);
    es.loadFpsr(f.w);
}

fn flagsEnd(f: anytype, keep: u128, bit: u32) void {
    const w: *Writer = f.w;
    if (keep != std.math.maxInt(u128)) {
        konst(f, keep);
        sop(f, .v128_and);
    }
    sop(f, .v128_any_true);
    w.op(.i64_extend_i32_u);
    w.i64Const(std.math.log2_int(u32, bit));
    w.op(.i64_shl);
    w.op(.i64_or);
    es.storeFpsr(w);
}

/// Vd = local i (its bits outside `keep` cleared).
fn store(f: anytype, i: u32, d: u5, keep: u128) void {
    f.w.local(.local_get, emit.state_local);
    get(f, i);
    if (keep != std.math.maxInt(u128)) {
        konst(f, keep);
        sop(f, .v128_and);
    }
    es.storeV(f.w, d);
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

const Arith = enum { add, sub, mul, div, nmul };

/// Vd = Vn op Vm (X, Y), or with Y already in its local if `y_set`.
fn arith(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, kind: Arith, n: u5, m: u5, d: u5, y_set: bool) void {
    begin(f, false, true);
    if (!y_set) {
        ld(f, m);
        set(f, Y);
    }
    ld(f, n);
    set(f, X);
    if (kind == .sub) {
        get(f, Y);
        fop(f, l, .neg);
        set(f, Y);
    }
    get(f, X);
    get(f, Y);
    fop(f, l, switch (kind) {
        .add, .sub => .add,
        .mul, .nmul => .mul,
        .div => .div,
    });
    set(f, R);
    switch (kind) {
        .add, .sub => {
            // Finite sums (tiny ones are exact); inexact iff r - x != y or r - y != x.
            absBelow(f, l, R, std.math.inf(f64));
            bailUnless(f, l.keep());
            store(f, R, d, l.keep());
            flagsBegin(f);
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
            flagsEnd(f, l.keep(), fp.ixc);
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
                flagsBegin(f);
                dekkerError(f, X, Y, R);
                konst(f, 0);
                fop(f, l, .ne);
                isZero(f, l, R);
                sop(f, .v128_andnot);
                flagsEnd(f, l.keep(), fp.ixc);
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
                flagsBegin(f);
                promotedCheck(f, l, .mul);
                flagsEnd(f, halvesKeep(l), fp.ixc);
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
                flagsBegin(f);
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
                flagsEnd(f, l.keep(), fp.ixc);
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
                flagsBegin(f);
                promotedCheck(f, l, .div);
                flagsEnd(f, halvesKeep(l), fp.ixc);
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
    flagsBegin(f);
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
        flagsEnd(f, l.keep(), fp.ixc);
    } else {
        promotedCheck(f, l, .sqrt);
        flagsEnd(f, halvesKeep(l), fp.ixc);
    }
    end(f, k, o, false);
}

/// FMAX, FMIN, FMAXNM, FMINNM: without NaNs, wasm's min and max (which order -0 below +0) are
/// the architecture's, and raise nothing.
fn minMax(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, is_max: bool, n: u5, m: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    set(f, X);
    ld(f, m);
    set(f, Y);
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

/// Vd = Va + Vn * Vm, single precision (FMLA, FMLS, FMADD, FMSUB, FNMADD, FNMSUB): `prepare`
/// has loaded X, Y and C (negated as the instruction says).
fn mulAdd(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, d: u5, prepare: anytype) void {
    begin(f, false, true);
    prepare.load(f);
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
    store(f, R, d, l.keep());
    flagsBegin(f);
    get(f, IX);
    flagsEnd(f, halvesKeep(l), fp.ixc);
    end(f, k, o, false);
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

    fn load(v: VectorFma, f: anytype) void {
        ld(f, v.n);
        if (v.negate) sop(f, .f32x4_neg);
        set(f, X);
        ld(f, v.m);
        if (v.element) |e| {
            ld(f, v.m);
            es.op(f.w, .i8x16_shuffle);
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*x, i| x.* = @intCast(4 * e + i % 4);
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

    fn load(v: ScalarFma, f: anytype) void {
        ld(f, v.n);
        if (v.negate_product) sop(f, .f32x4_neg);
        set(f, X);
        ld(f, v.m);
        set(f, Y);
        ld(f, v.a);
        if (v.negate_addend) sop(f, .f32x4_neg);
        set(f, C);
    }
};

// Conversions.

/// SCVTF, UCVTF (vector, single precision): wasm's conversion rounds to nearest; it was exact
/// iff converting back gives the integer (and the result isn't 2^31 or 2^32, which the
/// saturating conversion back can't tell from the largest integers).
fn intToF32(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
    tee(f, X);
    sop(f, if (unsigned) .f32x4_convert_i32x4_u else .f32x4_convert_i32x4_s);
    set(f, R);
    store(f, R, d, l.keep());
    flagsBegin(f);
    get(f, R);
    sop(f, if (unsigned) .i32x4_trunc_sat_f32x4_u else .i32x4_trunc_sat_f32x4_s);
    get(f, X);
    sop(f, .i32x4_ne);
    get(f, R);
    konst(f, l.splat(if (unsigned) 0x1p32 else 0x1p31));
    sop(f, .f32x4_eq);
    sop(f, .v128_or);
    flagsEnd(f, l.keep(), fp.ixc);
    end(f, k, o, false);
}

/// The magic constants of the exact conversions between 64-bit integers and doubles: an
/// integer i with |i| < 2^51 is the double 1.5 * 2^52 + i minus 1.5 * 2^52 (2^52 for unsigned
/// i < 2^52), whose low bits are i.
const magic_s: f64 = 0x1.8p52;
const magic_u: f64 = 0x1p52;

/// SCVTF, UCVTF (vector, double precision): exact for |i| < 2^51 (i < 2^52 unsigned), which
/// doesn't depend on FPCR; others go to the helper.
fn intToF64(f: anytype, k: ir.Ref, o: ir.Simd, unsigned: bool, n: u5, d: u5) void {
    const l: Lanes = .{ .double = true, .bits = 128 };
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
    es.storeV(f.w, d);
    end(f, k, o, false);
}

/// FCVTZS, FCVTZU (vector): in range, truncation; inexact iff the value had a fraction.
fn floatToInt(f: anytype, k: ir.Ref, o: ir.Simd, l: Lanes, unsigned: bool, n: u5, d: u5) void {
    begin(f, false, true);
    ld(f, n);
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
    es.storeV(f.w, d);
    flagsBegin(f);
    get(f, X);
    fop(f, l, .trunc);
    get(f, X);
    fop(f, l, .ne);
    flagsEnd(f, l.keep(), fp.ixc);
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

fn vectorFp(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    const sz = insn >> 22 & 1 == 1;
    const l: Lanes = .{ .double = sz, .bits = if (q) 128 else 64 };
    if (insn >> 24 & 1 == 1) {
        if (insn >> 10 & 1 != 0) return false;
        return indexedFp(f, k, o, q, u, n, d);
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
            0b0_0_11100 => compare(f, k, o, l, .eq, false, n, m, d),
            0b1_0_11100 => compare(f, k, o, l, .ge, false, n, m, d),
            0b1_1_11100 => compare(f, k, o, l, .gt, false, n, m, d),
            0b1_0_11101 => compare(f, k, o, l, .ge, true, n, m, d),
            0b1_1_11101 => compare(f, k, o, l, .gt, true, n, m, d),
            0b0_0_11001, 0b0_1_11001 => { // FMLA, FMLS
                if (sz) return false;
                mulAdd(f, k, o, l, d, VectorFma{ .n = n, .m = m, .d = d, .negate = key == 0b0_1_11001 });
            },
            else => return false,
        }
        return true;
    }
    if (insn >> 10 & 3 != 0b10 or insn >> 17 & 0x1f != 0b10000) return false;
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
            if (!q) {
                konst(f, l.keep());
                sop(f, .v128_and);
            }
            es.storeV(f.w, d);
            f.noResult(k);
        },
        0b1_1_11111 => sqrt(f, k, o, l, n, d),
        0b0_0_11101, 0b1_0_11101 => if (sz) intToF64(f, k, o, u, n, d) else intToF32(f, k, o, l, u, n, d),
        0b0_1_11011, 0b1_1_11011 => floatToInt(f, k, o, l, u, n, d),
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
    flagsBegin(f);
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
    flagsEnd(f, l.keep(), fp.ixc);
    end(f, k, o, false);
}

/// FMUL, FMLA, FMLS (by element).
fn indexedFp(f: anytype, k: ir.Ref, o: ir.Simd, q: bool, u: bool, n: u5, d: u5) bool {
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
    const l: Lanes = .{ .double = double, .bits = if (q) 128 else 64 };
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
            if (double) return false;
            mulAdd(f, k, o, l, d, VectorFma{ .n = n, .m = rm, .d = d, .negate = opcode == 0b0101, .element = index });
        },
        else => return false,
    }
    return true;
}

fn scalarFp(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    if (insn >> 29 & 1 == 1) return false; // S
    const ftype = insn >> 22 & 3;
    if (insn >> 21 & 1 == 0 and insn >> 24 & 1 == 0) return false; // fixed point
    if (insn >> 24 & 1 == 0 and insn >> 10 & 0x3f == 0) return fpInt(f, k, o);
    if (insn >> 31 != 0 or ftype >= 2) return false; // M, half precision
    const l: Lanes = .{ .double = ftype == 1, .bits = if (ftype == 1) 64 else 32 };
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    if (insn >> 24 & 1 == 1) {
        // FMADD, FMSUB, FNMADD, FNMSUB: single precision here, double through the helper.
        if (l.double) return false;
        const o1 = insn >> 21 & 1 == 1;
        const o0 = insn >> 15 & 1 == 1;
        mulAdd(f, k, o, l, d, ScalarFma{ .n = n, .m = m, .a = @truncate(insn >> 10), .negate_addend = o1, .negate_product = o0 != o1 });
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
    f.w.local(.local_get, emit.state_local);
    f.w.mem(if (l.double) .i64_load else .i64_load32_u, if (l.double) 3 else 2, es.state_v + 16 * @as(u64, n));
}

/// Vd = the i64 on the stack (the state local below it), the upper half cleared.
fn storeScalar(f: anytype, d: u5) void {
    const at = es.state_v + 16 * @as(u64, d);
    f.w.mem(.i64_store, 3, at);
    f.w.local(.local_get, emit.state_local);
    f.w.i64Const(0);
    f.w.mem(.i64_store, 3, at + 8);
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
        flagsBegin(f);
        get(f, T4);
        get(f, X);
        fop(f, dl, .ne);
        flagsEnd(f, dl.keep(), fp.ixc);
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
        const v = es.state_v + 16 * @as(u64, if (opcode == 0b110) n else d);
        if (opcode == 0b110) {
            // To a general-purpose register.
            w.local(.local_get, emit.state_local);
            switch (kind) {
                .s => w.mem(.i64_load32_u, 2, v),
                .d => w.mem(.i64_load, 3, v),
                .top => w.mem(.i64_load, 3, v + 8),
            }
            f.result(k);
        } else {
            w.local(.local_get, emit.state_local);
            f.push(o.a);
            if (kind == .s) {
                w.i64Const(0xffff_ffff);
                w.op(.i64_and);
            }
            w.mem(.i64_store, 3, if (kind == .top) v + 8 else v);
            if (kind != .top) {
                w.local(.local_get, emit.state_local);
                w.i64Const(0);
                w.mem(.i64_store, 3, v + 8);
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
            intToScalar(f, k, o, sf, double, opcode == 0b011, d);
        },
        0b000, 0b001 => {
            if (rmode != 0b11) return false; // FCVTZ* only
            scalarToInt(f, k, o, sf, double, opcode == 0b001, n);
        },
        else => return false,
    }
    return true;
}

/// SCVTF, UCVTF (scalar, from Wn or Xn).
fn intToScalar(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, double: bool, unsigned: bool, d: u5) void {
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
    if (double) {
        store(f, X, d, es.lowBits(64));
    } else {
        get(f, X);
        sop(f, .f32x4_demote_f64x2_zero);
        set(f, R);
        store(f, R, d, es.lowBits(32));
        flagsBegin(f);
        get(f, R);
        sop(f, .f64x2_promote_low_f32x4);
        get(f, X);
        fop(f, dl, .ne);
        flagsEnd(f, dl.keep(), fp.ixc);
    }
    end(f, k, o, false);
}

/// FCVTZS, FCVTZU (scalar, to Wd or Xd).
fn scalarToInt(f: anytype, k: ir.Ref, o: ir.Simd, sf: bool, double: bool, unsigned: bool, n: u5) void {
    const w: *Writer = f.w;
    const l: Lanes = .{ .double = double, .bits = if (double) 64 else 32 };
    const dl: Lanes = .{ .double = true, .bits = 64 };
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
        toIntRange(f, dl, unsigned, 52);
        bailUnless(f, dl.keep());
        flagsBegin(f);
        get(f, X);
        fop(f, dl, .trunc);
        get(f, X);
        fop(f, dl, .ne);
        flagsEnd(f, dl.keep(), fp.ixc);
        truncToInt64(f, unsigned);
        es.op(w, .i64x2_extract_lane);
        w.byte(0);
    } else {
        toIntRange(f, l, unsigned, 32);
        bailUnless(f, l.keep());
        flagsBegin(f);
        get(f, X);
        fop(f, l, .trunc);
        get(f, X);
        fop(f, l, .ne);
        flagsEnd(f, l.keep(), fp.ixc);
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
    };
    for (insns) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        _ = try simd.classify(insn);
        var buf: [16384]u8 = undefined;
        var w: Writer = .{ .buf = &buf };
        var t: Probe = .{ .w = &w };
        try std.testing.expect(emitInline(&t, 1, .{ .insn = insn, .a = 0 }));
        try std.testing.expect(!t.w.overflow);
        try std.testing.expect(w.len <= es.max_inline_bytes);
    }
}

/// A stand-in for jit/emit.zig's function state in the tests.
const Probe = struct {
    w: *Writer,

    pub fn push(t: *Probe, _: ir.Ref) void {
        t.w.i64Const(0);
    }

    pub fn result(t: *Probe, _: ir.Ref) void {
        t.w.op(.drop);
    }

    pub fn noResult(_: *Probe, _: ir.Ref) void {}

    pub fn helper(t: *Probe, _: ir.Simd) void {
        t.w.i64Const(0);
    }

    pub fn vlocal(_: *const Probe, i: u32) u32 {
        return 10 + i;
    }

    pub fn condition(t: *Probe, _: ir.Ref, _: ir.Cond) void {
        t.w.i64Const(1);
    }
};
