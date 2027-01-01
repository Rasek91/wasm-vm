//! AdvSIMD instructions that the JIT emits as wasm SIMD (simd128) instead of calling the
//! engine's helper: the integer, bitwise and data movement instructions that map exactly onto a
//! few wasm operations. FP arithmetic is jit/emit_fp.zig. cpu/a64/simd.zig stays the reference:
//! check mode compares the two. V registers are read and written through the region's
//! `getV`/`storeV` (jit/emit.zig keeps the ones it reads in locals), and FPSR flags are raised
//! through its accumulators (`raise`).
//!
//! Each instruction becomes a `Program`: a short sequence of wasm stack operations that computes
//! the new value of Vd (stored with the bits the instruction clears cleared: the upper half for
//! 64-bit vectors, everything above the element for scalars), or the general-purpose result.
//! Saturating additions and subtractions also raise FPSR.QC if any lane saturated, which they
//! find by comparing with the wrapping result.

const std = @import("std");
const emit = @import("emit.zig");
const emit_fp = @import("emit_fp.zig");
const ir = @import("../ir/ir.zig");
const simd = @import("../cpu/a64/simd.zig");
const crypto = @import("../cpu/a64/crypto.zig");
const fp = @import("../cpu/fp.zig");
const state_mod = @import("../cpu/state.zig");
const State = state_mod.State;
const Reg = state_mod.Reg;

const Writer = emit.Writer;

/// Opcodes after the 0xfd prefix (validate.zig knows their types).
pub const Op = enum(u32) {
    v128_load = 0x00,
    v128_store = 0x0b,
    v128_const = 0x0c,
    i8x16_shuffle = 0x0d,
    i8x16_swizzle = 0x0e,
    i8x16_splat = 0x0f,
    i16x8_splat = 0x10,
    i32x4_splat = 0x11,
    i64x2_splat = 0x12,
    i8x16_extract_lane_s = 0x15,
    i8x16_extract_lane_u = 0x16,
    i8x16_replace_lane = 0x17,
    i16x8_extract_lane_s = 0x18,
    i16x8_extract_lane_u = 0x19,
    i16x8_replace_lane = 0x1a,
    i32x4_extract_lane = 0x1b,
    i32x4_replace_lane = 0x1c,
    i64x2_extract_lane = 0x1d,
    i64x2_replace_lane = 0x1e,
    i8x16_eq = 0x23,
    i8x16_ne = 0x24,
    i8x16_lt_s = 0x25,
    i8x16_lt_u = 0x26,
    i8x16_gt_s = 0x27,
    i8x16_gt_u = 0x28,
    i8x16_le_s = 0x29,
    i8x16_ge_s = 0x2b,
    i8x16_ge_u = 0x2c,
    i16x8_eq = 0x2d,
    i16x8_ne = 0x2e,
    i16x8_lt_s = 0x2f,
    i16x8_lt_u = 0x30,
    i16x8_gt_s = 0x31,
    i16x8_gt_u = 0x32,
    i16x8_le_s = 0x33,
    i16x8_ge_s = 0x35,
    i16x8_ge_u = 0x36,
    i32x4_eq = 0x37,
    i32x4_ne = 0x38,
    i32x4_lt_s = 0x39,
    i32x4_lt_u = 0x3a,
    i32x4_gt_s = 0x3b,
    i32x4_gt_u = 0x3c,
    i32x4_le_s = 0x3d,
    i32x4_ge_s = 0x3f,
    i32x4_ge_u = 0x40,
    f32x4_eq = 0x41,
    f32x4_ne = 0x42,
    f32x4_lt = 0x43,
    f32x4_gt = 0x44,
    f32x4_le = 0x45,
    f32x4_ge = 0x46,
    f64x2_eq = 0x47,
    f64x2_ne = 0x48,
    f64x2_lt = 0x49,
    f64x2_gt = 0x4a,
    f64x2_le = 0x4b,
    f64x2_ge = 0x4c,
    v128_not = 0x4d,
    v128_and = 0x4e,
    v128_andnot = 0x4f,
    v128_or = 0x50,
    v128_xor = 0x51,
    v128_bitselect = 0x52,
    v128_any_true = 0x53,
    f32x4_demote_f64x2_zero = 0x5e,
    f64x2_promote_low_f32x4 = 0x5f,
    i8x16_abs = 0x60,
    i8x16_neg = 0x61,
    i8x16_popcnt = 0x62,
    f32x4_ceil = 0x67,
    f32x4_floor = 0x68,
    f32x4_trunc = 0x69,
    f32x4_nearest = 0x6a,
    i8x16_shl = 0x6b,
    i8x16_shr_s = 0x6c,
    i8x16_shr_u = 0x6d,
    i8x16_add = 0x6e,
    i8x16_add_sat_s = 0x6f,
    i8x16_add_sat_u = 0x70,
    i8x16_sub = 0x71,
    i8x16_sub_sat_s = 0x72,
    i8x16_sub_sat_u = 0x73,
    i8x16_min_s = 0x76,
    i8x16_min_u = 0x77,
    i8x16_max_s = 0x78,
    i8x16_max_u = 0x79,
    f64x2_ceil = 0x74,
    f64x2_floor = 0x75,
    f64x2_trunc = 0x7a,
    i8x16_avgr_u = 0x7b,
    i16x8_extadd_pairwise_i8x16_s = 0x7c,
    i16x8_extadd_pairwise_i8x16_u = 0x7d,
    i32x4_extadd_pairwise_i16x8_s = 0x7e,
    i32x4_extadd_pairwise_i16x8_u = 0x7f,
    f64x2_nearest = 0x94,
    i16x8_abs = 0x80,
    i16x8_q15mulr_sat_s = 0x82,
    i16x8_neg = 0x81,
    i16x8_narrow_i32x4_s = 0x85,
    i16x8_narrow_i32x4_u = 0x86,
    i16x8_extend_low_i8x16_s = 0x87,
    i16x8_extend_high_i8x16_s = 0x88,
    i16x8_extend_low_i8x16_u = 0x89,
    i16x8_extend_high_i8x16_u = 0x8a,
    i16x8_shl = 0x8b,
    i16x8_shr_s = 0x8c,
    i16x8_shr_u = 0x8d,
    i16x8_add = 0x8e,
    i16x8_add_sat_s = 0x8f,
    i16x8_add_sat_u = 0x90,
    i16x8_sub = 0x91,
    i16x8_sub_sat_s = 0x92,
    i16x8_sub_sat_u = 0x93,
    i16x8_mul = 0x95,
    i16x8_min_s = 0x96,
    i16x8_min_u = 0x97,
    i16x8_max_s = 0x98,
    i16x8_max_u = 0x99,
    i16x8_avgr_u = 0x9b,
    i16x8_extmul_low_i8x16_s = 0x9c,
    i16x8_extmul_high_i8x16_s = 0x9d,
    i16x8_extmul_low_i8x16_u = 0x9e,
    i16x8_extmul_high_i8x16_u = 0x9f,
    i32x4_abs = 0xa0,
    i32x4_neg = 0xa1,
    i32x4_extend_low_i16x8_s = 0xa7,
    i32x4_extend_high_i16x8_s = 0xa8,
    i32x4_extend_low_i16x8_u = 0xa9,
    i32x4_extend_high_i16x8_u = 0xaa,
    i32x4_shl = 0xab,
    i32x4_shr_s = 0xac,
    i32x4_shr_u = 0xad,
    i32x4_add = 0xae,
    i32x4_sub = 0xb1,
    i32x4_mul = 0xb5,
    i32x4_min_s = 0xb6,
    i32x4_min_u = 0xb7,
    i32x4_max_s = 0xb8,
    i32x4_max_u = 0xb9,
    i32x4_extmul_low_i16x8_s = 0xbc,
    i32x4_extmul_high_i16x8_s = 0xbd,
    i32x4_extmul_low_i16x8_u = 0xbe,
    i32x4_extmul_high_i16x8_u = 0xbf,
    i64x2_abs = 0xc0,
    i64x2_neg = 0xc1,
    i64x2_extend_low_i32x4_s = 0xc7,
    i64x2_extend_high_i32x4_s = 0xc8,
    i64x2_extend_low_i32x4_u = 0xc9,
    i64x2_extend_high_i32x4_u = 0xca,
    i64x2_shl = 0xcb,
    i64x2_shr_s = 0xcc,
    i64x2_shr_u = 0xcd,
    i64x2_add = 0xce,
    i64x2_sub = 0xd1,
    i64x2_mul = 0xd5,
    i64x2_eq = 0xd6,
    i64x2_ne = 0xd7,
    i64x2_lt_s = 0xd8,
    i64x2_gt_s = 0xd9,
    i64x2_le_s = 0xda,
    i64x2_ge_s = 0xdb,
    i64x2_extmul_low_i32x4_s = 0xdc,
    i64x2_extmul_high_i32x4_s = 0xdd,
    i64x2_extmul_low_i32x4_u = 0xde,
    i64x2_extmul_high_i32x4_u = 0xdf,
    f32x4_abs = 0xe0,
    f32x4_neg = 0xe1,
    f32x4_sqrt = 0xe3,
    f32x4_add = 0xe4,
    f32x4_sub = 0xe5,
    f32x4_mul = 0xe6,
    f32x4_div = 0xe7,
    f32x4_min = 0xe8,
    f32x4_max = 0xe9,
    f64x2_abs = 0xec,
    f64x2_neg = 0xed,
    f64x2_sqrt = 0xef,
    f64x2_add = 0xf0,
    f64x2_sub = 0xf1,
    f64x2_mul = 0xf2,
    f64x2_div = 0xf3,
    f64x2_min = 0xf4,
    f64x2_max = 0xf5,
    i32x4_trunc_sat_f32x4_s = 0xf8,
    i32x4_trunc_sat_f32x4_u = 0xf9,
    f32x4_convert_i32x4_s = 0xfa,
    f32x4_convert_i32x4_u = 0xfb,
    i32x4_trunc_sat_f64x2_s_zero = 0xfc,
    i32x4_trunc_sat_f64x2_u_zero = 0xfd,
    f64x2_convert_low_i32x4_s = 0xfe,
    f64x2_convert_low_i32x4_u = 0xff,
    // Relaxed SIMD, only with `emit.Layout.fma`: a * b + c with one rounding.
    f32x4_relaxed_madd = 0x105,
    f64x2_relaxed_madd = 0x107,
    _,
};

/// By element size (8, 16, 32, 64 bits): null where wasm has no such operation.
const Sized = [4]?Op;

const add: Sized = .{ .i8x16_add, .i16x8_add, .i32x4_add, .i64x2_add };
const sub: Sized = .{ .i8x16_sub, .i16x8_sub, .i32x4_sub, .i64x2_sub };
const mul: Sized = .{ null, .i16x8_mul, .i32x4_mul, null };
const eq: Sized = .{ .i8x16_eq, .i16x8_eq, .i32x4_eq, .i64x2_eq };
const ne: Sized = .{ .i8x16_ne, .i16x8_ne, .i32x4_ne, .i64x2_ne };
const gt_s: Sized = .{ .i8x16_gt_s, .i16x8_gt_s, .i32x4_gt_s, .i64x2_gt_s };
const gt_u: Sized = .{ .i8x16_gt_u, .i16x8_gt_u, .i32x4_gt_u, null };
const ge_s: Sized = .{ .i8x16_ge_s, .i16x8_ge_s, .i32x4_ge_s, .i64x2_ge_s };
const ge_u: Sized = .{ .i8x16_ge_u, .i16x8_ge_u, .i32x4_ge_u, null };
const lt_s: Sized = .{ .i8x16_lt_s, .i16x8_lt_s, .i32x4_lt_s, .i64x2_lt_s };
const le_s: Sized = .{ .i8x16_le_s, .i16x8_le_s, .i32x4_le_s, .i64x2_le_s };
const max_s: Sized = .{ .i8x16_max_s, .i16x8_max_s, .i32x4_max_s, null };
const max_u: Sized = .{ .i8x16_max_u, .i16x8_max_u, .i32x4_max_u, null };
const min_s: Sized = .{ .i8x16_min_s, .i16x8_min_s, .i32x4_min_s, null };
const min_u: Sized = .{ .i8x16_min_u, .i16x8_min_u, .i32x4_min_u, null };
const abs: Sized = .{ .i8x16_abs, .i16x8_abs, .i32x4_abs, .i64x2_abs };
const neg: Sized = .{ .i8x16_neg, .i16x8_neg, .i32x4_neg, .i64x2_neg };
const shl: Sized = .{ .i8x16_shl, .i16x8_shl, .i32x4_shl, .i64x2_shl };
const shr_s: Sized = .{ .i8x16_shr_s, .i16x8_shr_s, .i32x4_shr_s, .i64x2_shr_s };
const shr_u: Sized = .{ .i8x16_shr_u, .i16x8_shr_u, .i32x4_shr_u, .i64x2_shr_u };
const lt_u: Sized = .{ .i8x16_lt_u, .i16x8_lt_u, .i32x4_lt_u, null };
const add_sat_s: Sized = .{ .i8x16_add_sat_s, .i16x8_add_sat_s, null, null };
const add_sat_u: Sized = .{ .i8x16_add_sat_u, .i16x8_add_sat_u, null, null };
const sub_sat_s: Sized = .{ .i8x16_sub_sat_s, .i16x8_sub_sat_s, null, null };
const sub_sat_u: Sized = .{ .i8x16_sub_sat_u, .i16x8_sub_sat_u, null, null };
const avgr_u: Sized = .{ .i8x16_avgr_u, .i16x8_avgr_u, null, null };
const splat: [4]Op = .{ .i8x16_splat, .i16x8_splat, .i32x4_splat, .i64x2_splat };
const extract_u: [4]Op = .{ .i8x16_extract_lane_u, .i16x8_extract_lane_u, .i32x4_extract_lane, .i64x2_extract_lane };
const replace: [4]Op = .{ .i8x16_replace_lane, .i16x8_replace_lane, .i32x4_replace_lane, .i64x2_replace_lane };
// Widening, by the narrow element size (8, 16, 32 bits).
const extend_low_s: [3]Op = .{ .i16x8_extend_low_i8x16_s, .i32x4_extend_low_i16x8_s, .i64x2_extend_low_i32x4_s };
const extend_high_s: [3]Op = .{ .i16x8_extend_high_i8x16_s, .i32x4_extend_high_i16x8_s, .i64x2_extend_high_i32x4_s };
const extend_low_u: [3]Op = .{ .i16x8_extend_low_i8x16_u, .i32x4_extend_low_i16x8_u, .i64x2_extend_low_i32x4_u };
const extend_high_u: [3]Op = .{ .i16x8_extend_high_i8x16_u, .i32x4_extend_high_i16x8_u, .i64x2_extend_high_i32x4_u };
const extmul_low_s: [3]Op = .{ .i16x8_extmul_low_i8x16_s, .i32x4_extmul_low_i16x8_s, .i64x2_extmul_low_i32x4_s };
const extmul_high_s: [3]Op = .{ .i16x8_extmul_high_i8x16_s, .i32x4_extmul_high_i16x8_s, .i64x2_extmul_high_i32x4_s };
const extmul_low_u: [3]Op = .{ .i16x8_extmul_low_i8x16_u, .i32x4_extmul_low_i16x8_u, .i64x2_extmul_low_i32x4_u };
const extmul_high_u: [3]Op = .{ .i16x8_extmul_high_i8x16_u, .i32x4_extmul_high_i16x8_u, .i64x2_extmul_high_i32x4_u };

/// The most bytes the inline code of one instruction takes (tested in jit/emit_fp.zig).
pub const max_inline_bytes = 2048;

const all: u128 = std.math.maxInt(u128);
const low64: u128 = std.math.maxInt(u64);

/// The low `bits` bits.
pub fn lowBits(bits: u32) u128 {
    return if (bits >= 128) all else (@as(u128, 1) << @intCast(bits)) - 1;
}

/// The bits of Vd that a vector instruction keeps: all, or the low half for Q = 0.
fn keepOf(q: bool) u128 {
    return if (q) all else low64;
}

/// `v` in every lane of `esize` bits.
pub fn replicate(v: u64, esize: u32) u128 {
    var r: u128 = 0;
    var i: u32 = 0;
    while (i < 128) : (i += esize) r |= @as(u128, v & @as(u64, @truncate(lowBits(esize)))) << @intCast(i);
    return r;
}

const Step = union(enum) {
    /// Pushes V register n.
    reg: u5,
    /// Pushes / sets (keeping it on the stack) v128 scratch local i.
    get: u8,
    tee: u8,
    op: Op,
    /// An extract or replace lane instruction and its lane.
    lane: struct { op: Op, index: u8 },
    /// i8x16.shuffle of the two vectors on the stack.
    shuffle: [16]u8,
    constant: u128,
    /// i32.const, i64.const.
    imm32: u32,
    imm64: u64,
    /// A plain wasm instruction.
    wasm: emit.Op,
    /// Pushes the general-purpose operand (an i64), as an i32 if `wrap`.
    gpr: bool,
};

const max_steps = 24;

const Program = struct {
    steps: [max_steps]Step = undefined,
    len: u8 = 0,
    out: Out,

    const Out = union(enum) {
        /// The result goes to Vd, its bits outside the mask cleared.
        v: u128,
        /// The result is the general-purpose value (an i64).
        gpr,
    };

    fn init(keep: u128) Program {
        return .{ .out = .{ .v = keep } };
    }

    fn step(p: *Program, s: Step) void {
        p.steps[p.len] = s;
        p.len += 1;
    }

    fn reg(p: *Program, n: u5) void {
        p.step(.{ .reg = n });
    }

    fn op(p: *Program, o: Op) void {
        p.step(.{ .op = o });
    }

    fn lane(p: *Program, o: Op, index: u32) void {
        p.step(.{ .lane = .{ .op = o, .index = @intCast(index) } });
    }

    fn shuffle(p: *Program, lanes: [16]u8) void {
        p.step(.{ .shuffle = lanes });
    }

    fn constant(p: *Program, c: u128) void {
        p.step(.{ .constant = c });
    }

    fn imm32(p: *Program, v: u32) void {
        p.step(.{ .imm32 = v });
    }

    fn imm64(p: *Program, v: u64) void {
        p.step(.{ .imm64 = v });
    }

    fn wasm(p: *Program, o: emit.Op) void {
        p.step(.{ .wasm = o });
    }

    fn gpr(p: *Program, wrap: bool) void {
        p.step(.{ .gpr = wrap });
    }
};

/// Emits `simd` op `k`: inline wasm where this file or jit/emit_fp.zig knows the instruction,
/// else a call of the engine's helper.
pub fn emitOp(f: anytype, k: ir.Ref, o: ir.Simd) void {
    if (f.fused == k) {
        // The AESMC or AESIMC that `aesRound` did with the AESE or AESD before it.
        f.fused = null;
        return f.noResult(k);
    }
    // Inline code is larger than a call (up to `max_inline_bytes` an instruction): only in the
    // first half of the module's buffer, so that a region of FP code still fits.
    if (f.w.len + max_inline_bytes < f.w.buf.len / 2) {
        if (simd.isDataProcessing(o.insn)) {
            if (emit_fp.emitInline(f, k, o)) return;
            if (cryptoInline(f, k, o.insn)) return;
            if (integer(f, k, o)) return;
            if (programOf(o.insn)) |p| return run(f, k, o, &p);
        } else if (simd.isLoadStore(o.insn)) {
            return structure(f, k, o);
        }
    }
    f.helper(o);
    f.result(k);
}

fn run(f: anytype, k: ir.Ref, o: ir.Simd, p: *const Program) void {
    const w: *Writer = f.w;
    switch (p.out) {
        .gpr => {
            steps(f, o, p);
            f.result(k);
        },
        .v => |keep| {
            const d: u5 = @truncate(o.insn);
            w.local(.local_get, emit.state_local);
            steps(f, o, p);
            if (keep != all) {
                constant(w, keep);
                op(w, .v128_and);
            }
            f.storeV(d);
            f.noResult(k);
        },
    }
}

fn steps(f: anytype, o: ir.Simd, p: *const Program) void {
    const w: *Writer = f.w;
    for (p.steps[0..p.len]) |s| switch (s) {
        .reg => |n| f.getV(n),
        .get => |i| w.local(.local_get, f.vlocal(i)),
        .tee => |i| w.local(.local_tee, f.vlocal(i)),
        .op => |x| op(w, x),
        .lane => |l| {
            op(w, l.op);
            w.byte(l.index);
        },
        .shuffle => |lanes| {
            op(w, .i8x16_shuffle);
            w.bytes(&lanes);
        },
        .constant => |c| constant(w, c),
        .imm32 => |v| w.i32Const(v),
        .imm64 => |v| w.i64Const(v),
        .wasm => |x| w.op(x),
        .gpr => |wrap| {
            f.push(o.a);
            if (wrap) w.op(.i32_wrap_i64);
        },
    };
}

pub fn op(w: *Writer, o: Op) void {
    w.op(.simd);
    w.uleb(@intFromEnum(o));
}

pub fn constant(w: *Writer, c: u128) void {
    op(w, .v128_const);
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, c, .little);
    w.bytes(&bytes);
}

// Integer instructions with more than a short program: saturation with QC, the doubling
// multiplies, 8-bit multiplies.

// v128 scratch locals.
const sx = 0;
const sy = 1;
const sw = 2;
const so = 3;

/// SQADD, UQADD, SQSUB, UQSUB (vector and scalar, every size), SQDMULH, SQRDMULH (vector and
/// scalar, 16 and 32 bits), MUL, MLA, MLS (8 bits). False (nothing emitted) for others.
fn integer(f: anytype, k: ir.Ref, o: ir.Simd) bool {
    const insn = o.insn;
    // PMULL, PMULL2 (8 bits): three different, opcode 1110.
    if (insn & 0xbf20_fc00 == 0x0e20_e000 and insn >> 22 & 3 == 0) {
        polyMulLong(f, k, insn);
        return true;
    }
    // Three same, vector (bit 28 clear) or scalar (bits 28 and 30 set).
    if (insn >> 31 != 0 or insn >> 24 & 0x1f != 0b01110 and insn >> 24 & 0x1f != 0b11110) return false;
    if (insn >> 21 & 1 != 1 or insn >> 10 & 1 != 1) return false;
    const scalar = insn >> 28 & 1 == 1;
    if (scalar and insn >> 30 & 1 != 1) return false;
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const size: u2 = @truncate(insn >> 22);
    const esize = @as(u32, 8) << size;
    const keep = if (scalar) lowBits(esize) else keepOf(q);
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    switch (insn >> 11 & 0x1f) {
        0b00001, 0b00101 => {
            if (!scalar and size == 3 and !q) return false;
            saturating(f, insn >> 11 & 0x1f == 0b00001, u, size, n, m);
        },
        0b10110 => {
            if (size == 0 or size == 3) return false;
            doublingMul(f, u, size, n, m);
        },
        0b01000 => {
            if (scalar and size != 3 or !scalar and size == 3 and !q) return false;
            shiftByRegister(f, k, u, size, if (scalar) 1 else (if (q) @as(u32, 16) else 8) >> size, keep, n, m, d);
            return true;
        },
        0b10011, 0b10010 => {
            if (scalar or size != 0) return false;
            const is_mul = insn >> 11 & 0x1f == 0b10011;
            if (is_mul and u) {
                polyMul(f, k, keep, n, m, d);
                return true;
            }
            const w: *Writer = f.w;
            w.local(.local_get, emit.state_local);
            if (!is_mul) f.getV(d);
            // The low bytes of the 16-bit products.
            f.getV(n);
            f.getV(m);
            op(w, .i16x8_extmul_low_i8x16_u);
            f.getV(n);
            f.getV(m);
            op(w, .i16x8_extmul_high_i8x16_u);
            op(w, .i8x16_shuffle);
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*l, i| l.* = @intCast(2 * i);
            w.bytes(&lanes);
            if (!is_mul) op(w, if (u) .i8x16_sub else .i8x16_add);
            if (keep != all) {
                constant(w, keep);
                op(w, .v128_and);
            }
            f.storeV(d);
            f.noResult(k);
            return true;
        },
        else => return false,
    }
    // The result is in `so`, the lanes that saturated in `sw`.
    const w: *Writer = f.w;
    w.local(.local_get, emit.state_local);
    w.local(.local_get, f.vlocal(so));
    if (keep != all) {
        constant(w, keep);
        op(w, .v128_and);
    }
    f.storeV(d);
    w.local(.local_get, f.vlocal(sw));
    if (keep != all) {
        constant(w, keep);
        op(w, .v128_and);
    }
    f.raise(.qc);
    f.noResult(k);
    return true;
}

/// SSHL, USHL (vector, and scalar on D): each lane of Vn shifted by the signed low byte of
/// Vm's lane, left if positive, else right (arithmetic for SSHL); shifts of the element size
/// and more give 0 (all sign bits for SSHL right). Wasm has no shifts by lane, so lane by lane
/// in scalar code (i32 lanes for 8 to 32 bits, i64 for 64).
fn shiftByRegister(f: anytype, k: ir.Ref, unsigned: bool, size: u2, lanes: u32, keep: u128, n: u5, m: u5, d: u5) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    const wide = size == 3;
    const T: struct { shl: emit.Op, shr_s: emit.Op, shr_u: emit.Op, sub: emit.Op, lt_u: emit.Op, ge_s: emit.Op } = if (wide)
        .{ .shl = .i64_shl, .shr_s = .i64_shr_s, .shr_u = .i64_shr_u, .sub = .i64_sub, .lt_u = .i64_lt_u, .ge_s = .i64_ge_s }
    else
        .{ .shl = .i32_shl, .shr_s = .i32_shr_s, .shr_u = .i32_shr_u, .sub = .i32_sub, .lt_u = .i32_lt_u, .ge_s = .i32_ge_s };
    const bits: u32 = if (wide) 64 else 32;
    const eb = @as(u32, 1) << size;
    const extract: Op = if (unsigned) extract_u[size] else switch (size) {
        0 => .i8x16_extract_lane_s,
        1 => .i16x8_extract_lane_s,
        2 => .i32x4_extract_lane,
        3 => .i64x2_extract_lane,
    };
    f.getV(n);
    w.local(.local_set, x);
    f.getV(m);
    w.local(.local_set, y);
    w.local(.local_get, emit.state_local);
    w.local(.local_get, x);
    for (0..lanes) |i| {
        const lane_x = struct {
            fn push(wr: *Writer, l: u32, e: Op, j: usize) void {
                wr.local(.local_get, l);
                op(wr, e);
                wr.byte(@intCast(j));
            }
        };
        // The shift: the signed byte at the bottom of Vm's lane.
        const pushShift = struct {
            fn push(wr: *Writer, l: u32, at: u32, is_wide: bool) void {
                wr.local(.local_get, l);
                op(wr, .i8x16_extract_lane_s);
                wr.byte(@intCast(at));
                if (is_wide) wr.op(.i64_extend_i32_s);
            }
        };
        const at: u32 = @intCast(i * eb);
        // Left: x << sh, or 0 if sh >= the operation's width (and negative: chosen below).
        lane_x.push(w, x, extract, i);
        pushShift.push(w, y, at, wide);
        w.op(T.shl);
        if (wide) w.i64Const(0) else w.i32Const(0);
        pushShift.push(w, y, at, wide);
        if (wide) w.i64Const(bits) else w.i32Const(bits);
        w.op(T.lt_u);
        w.op(.select);
        // Right by r = -sh: x >> r, or for r >= the width 0 (USHL) or x >> (width - 1) (SSHL).
        lane_x.push(w, x, extract, i);
        if (unsigned) {
            if (wide) w.i64Const(0) else w.i32Const(0);
            pushShift.push(w, y, at, wide);
            w.op(T.sub);
            w.op(T.shr_u);
            if (wide) w.i64Const(0) else w.i32Const(0);
        } else {
            if (wide) w.i64Const(0) else w.i32Const(0);
            pushShift.push(w, y, at, wide);
            w.op(T.sub);
            if (wide) w.i64Const(bits - 1) else w.i32Const(bits - 1);
        }
        if (wide) w.i64Const(0) else w.i32Const(0);
        pushShift.push(w, y, at, wide);
        w.op(T.sub);
        if (wide) w.i64Const(bits) else w.i32Const(bits);
        w.op(T.lt_u);
        w.op(.select);
        if (!unsigned) w.op(T.shr_s);
        // Left if sh >= 0.
        pushShift.push(w, y, at, wide);
        if (wide) w.i64Const(0) else w.i32Const(0);
        w.op(T.ge_s);
        w.op(.select);
        op(w, replace[size]);
        w.byte(@intCast(i));
    }
    if (keep != all) {
        constant(w, keep);
        op(w, .v128_and);
    }
    f.storeV(d);
    f.noResult(k);
}

/// PMUL (8 bits): the carry-less products' low bytes, as the exclusive or of Vn << i over the
/// bits i set in Vm.
fn polyMul(f: anytype, k: ir.Ref, keep: u128, n: u5, m: u5, d: u5) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    f.getV(n);
    w.local(.local_set, x);
    f.getV(m);
    w.local(.local_set, y);
    w.local(.local_get, emit.state_local);
    for (0..8) |i| {
        // (x << i) & (all ones where bit i of y is set).
        w.local(.local_get, x);
        w.i32Const(@intCast(i));
        op(w, .i8x16_shl);
        w.local(.local_get, y);
        w.i32Const(@intCast(7 - i));
        op(w, .i8x16_shl);
        w.i32Const(7);
        op(w, .i8x16_shr_s);
        op(w, .v128_and);
        if (i != 0) op(w, .v128_xor);
    }
    if (keep != all) {
        constant(w, keep);
        op(w, .v128_and);
    }
    f.storeV(d);
    f.noResult(k);
}

/// PMULL, PMULL2 (8 bits): the 16-bit carry-less products of the lower (or upper) halves'
/// bytes.
fn polyMulLong(f: anytype, k: ir.Ref, insn: u32) void {
    const w: *Writer = f.w;
    const q = insn >> 30 & 1 == 1;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    const widen: Op = if (q) .i16x8_extend_high_i8x16_u else .i16x8_extend_low_i8x16_u;
    f.getV(@as(u5, @truncate(insn >> 5)));
    op(w, widen);
    w.local(.local_set, x);
    f.getV(@as(u5, @truncate(insn >> 16)));
    op(w, widen);
    w.local(.local_set, y);
    w.local(.local_get, emit.state_local);
    for (0..8) |i| {
        w.local(.local_get, x);
        w.i32Const(@intCast(i));
        op(w, .i16x8_shl);
        w.local(.local_get, y);
        w.i32Const(@intCast(15 - i));
        op(w, .i16x8_shl);
        w.i32Const(15);
        op(w, .i16x8_shr_s);
        op(w, .v128_and);
        if (i != 0) op(w, .v128_xor);
    }
    f.storeV(@as(u5, @truncate(insn)));
    f.noResult(k);
}

// The Cryptographic Extension's AES, 64-bit PMULL, SHA-1 and SHA-256 instructions (SHA-512
// and SHA-3 go to the helper).

/// AESE, AESD, AESMC, AESIMC, PMULL and PMULL2 of 64-bit elements, the SHA-1 and SHA-256
/// instructions. False (nothing emitted) for others.
fn cryptoInline(f: anytype, k: ir.Ref, insn: u32) bool {
    if (insn & 0xffe0_8c00 == 0x5e00_0000 or insn & 0xfffe_0c00 == 0x5e28_0800) return sha(f, k, insn);
    if (insn & 0xfffe_0c00 == 0x4e28_0800) {
        const opcode: u5 = @truncate(insn >> 12);
        if (opcode < 0b00100 or opcode > 0b00111) return false;
        if (opcode <= 0b00101) {
            if (mixAfter(f.opsOf(), k, insn)) |j| {
                aesRound(f, k, insn, opcode == 0b00101);
                f.fused = j;
                return true;
            }
        }
        aes(f, k, insn, opcode);
        return true;
    }
    if (insn & 0xbfe0_fc00 == 0x0ee0_e000) {
        polyMul64(f, k, insn);
        return true;
    }
    return false;
}

/// The op after AESE or AESD op `k` (`insn`, Vd) if it is AESMC or AESIMC (to match) of Vd into
/// Vd, as AES code pairs them; only `imm` ops may come between.
fn mixAfter(ops: []const ir.Op, k: ir.Ref, insn: u32) ?ir.Ref {
    var j: usize = k + 1;
    while (j < ops.len and ops[j] == .imm) j += 1;
    if (j >= ops.len or ops[j] != .simd) return null;
    const d = insn & 0x1f;
    // AESE pairs with AESMC (opcode 0b00110), AESD with AESIMC (0b00111).
    const want = (insn & 0xffff_fc00 | 0x2000) | d << 5 | d;
    return if (ops[j].simd.insn == want) @intCast(j) else null;
}

/// AESE then AESMC (AESD then AESIMC if `dec`) of Vd: a round of the T-table AES, sixteen
/// lookups in cpu/a64/crypto.zig's round tables of the bytes of Vd ^ Vn that ShiftRows
/// (InvShiftRows) brings to each row and column, XORed by columns.
fn aesRound(f: anytype, k: ir.Ref, insn: u32, dec: bool) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const d: u5 = @truncate(insn);
    w.local(.local_get, emit.state_local);
    f.getV(d);
    f.getV(@as(u5, @truncate(insn >> 5)));
    op(w, .v128_xor);
    w.local(.local_set, x);
    constant(w, 0);
    const round = f.layout.aes_tables + @offsetOf(crypto.Tables, "round") + 4096 * @as(u64, @intFromBool(dec));
    for (0..4) |c| {
        for (0..4) |r| {
            w.local(.local_get, x);
            op(w, .i8x16_extract_lane_u);
            w.byte(@intCast(crypto.shiftedFrom(@intCast(c), @intCast(r), dec)));
            w.i32Const(2);
            w.op(.i32_shl);
            if (f.layout.memory64) w.op(.i64_extend_i32_u);
            w.mem(.i32_load, 2, round + 1024 * @as(u64, @intCast(r)));
            if (r != 0) w.op(.i32_xor);
        }
        op(w, .i32x4_replace_lane);
        w.byte(@intCast(c));
    }
    f.storeV(d);
    f.noResult(k);
}

/// Byte i of a vector rotated within its 32-bit columns: byte i takes byte i + by of its column.
fn rotateColumns(by: u32) [16]u8 {
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*l, i| l.* = @intCast(i / 4 * 4 + (i + by) % 4);
    return lanes;
}

/// The AES state is column-major: byte 4c + r is row r of column c (as cpu/a64/crypto.zig).
fn aes(f: anytype, k: ir.Ref, insn: u32, opcode: u5) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    w.local(.local_get, emit.state_local);
    switch (opcode) {
        0b00100, 0b00101 => {
            // AESE: SubBytes(ShiftRows(Vd ^ Vn)); AESD: the inverses. The byte substitution
            // commutes with the row shift.
            const enc = opcode == 0b00100;
            f.getV(@as(u5, @truncate(insn)));
            f.getV(@as(u5, @truncate(insn >> 5)));
            op(w, .v128_xor);
            w.local(.local_tee, x);
            w.local(.local_get, x);
            op(w, .i8x16_shuffle);
            w.bytes(if (enc) &crypto.shift_rows else &crypto.inv_shift_rows);
            w.local(.local_set, x);
            subBytes(f, if (enc) 0 else 1);
        },
        0b00110 => {
            f.getV(@as(u5, @truncate(insn >> 5)));
            w.local(.local_set, x);
            mixColumns(f);
        },
        else => {
            // InvMixColumns is MixColumns after a_i ^= 4(a_i ^ a_(i+2)) in every column.
            const t = f.vlocal(sw);
            f.getV(@as(u5, @truncate(insn >> 5)));
            w.local(.local_tee, x);
            w.local(.local_get, x);
            w.local(.local_get, x);
            op(w, .i8x16_shuffle);
            w.bytes(&rotateColumns(2));
            op(w, .v128_xor);
            w.local(.local_set, t);
            xtime(f, t);
            w.local(.local_set, t);
            xtime(f, t);
            w.local(.local_get, x);
            op(w, .v128_xor);
            w.local(.local_set, x);
            mixColumns(f);
        },
    }
    f.storeV(@as(u5, @truncate(insn)));
    f.noResult(k);
}

/// SHA1C, SHA1P, SHA1M, SHA1SU0, SHA256H, SHA256H2, SHA256SU1 (three registers), SHA1H,
/// SHA1SU1, SHA256SU0 (two), as cpu/a64/crypto.zig. The hash rounds are scalar code on the
/// elements in i32 scratch locals; the rotation of the state that ends each round is a renaming
/// of the locals. The schedule updates are vector code.
fn sha(f: anytype, k: ir.Ref, insn: u32) bool {
    const w: *Writer = f.w;
    const d: u5 = @truncate(insn);
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const three = insn >> 24 == 0x5e and insn >> 21 & 1 == 0;
    const opcode: u5 = @truncate(insn >> 12);
    if (three and opcode & 7 == 7 or !three and opcode > 2) return false;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    if (three) switch (opcode & 7) {
        0b000, 0b001, 0b010 => sha1Hash(f, d, n, m, @truncate(opcode)),
        0b011 => {
            // SHA1SU0: Vn<63:0>:Vd<127:64> ^ Vd ^ Vm.
            w.local(.local_get, emit.state_local);
            f.getV(d);
            f.getV(n);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 });
            f.getV(d);
            op(w, .v128_xor);
            f.getV(m);
            op(w, .v128_xor);
        },
        0b100 => sha256Hash(f, d, n, m, true),
        0b101 => sha256Hash(f, n, d, m, false),
        else => {
            // SHA256SU1: d + (n1, n2, n3, m0) + sigma1 of (m2, m3), then of the first two
            // results.
            w.local(.local_get, emit.state_local);
            f.getV(d);
            f.getV(n);
            f.getV(m);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
            op(w, .i32x4_add);
            w.local(.local_tee, x);
            f.getV(m);
            f.getV(m);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15 });
            sigma(f, .{ 17, 19, 10 });
            op(w, .i32x4_add);
            w.local(.local_tee, y);
            w.local(.local_get, x);
            w.local(.local_get, y);
            w.local(.local_get, y);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 0, 1, 2, 3, 4, 5, 6, 7 });
            sigma(f, .{ 17, 19, 10 });
            op(w, .i32x4_add);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 0, 1, 2, 3, 4, 5, 6, 7, 24, 25, 26, 27, 28, 29, 30, 31 });
        },
    } else switch (opcode) {
        0b00000 => {
            // SHA1H: ROL(Vn<31:0>, 30), zero-extended.
            w.local(.local_get, emit.state_local);
            constant(w, 0);
            f.getV(n);
            op(w, .i32x4_extract_lane);
            w.byte(0);
            w.i32Const(2);
            w.op(.i32_rotr);
            op(w, .i32x4_replace_lane);
            w.byte(0);
        },
        0b00001 => {
            // SHA1SU1: T = Vd ^ (Vn >> 32); ROL(T_i, 1), and ROL(T_0, 2) into the top element.
            w.local(.local_get, emit.state_local);
            f.getV(d);
            f.getV(n);
            constant(w, 0);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
            op(w, .v128_xor);
            w.local(.local_set, x);
            rotl32(f, x, 1);
            rotl32(f, x, 2);
            constant(w, 0);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 0, 1, 2, 3 });
            op(w, .v128_xor);
        },
        else => {
            // SHA256SU0: d + sigma0 of (d1, d2, d3, n0).
            w.local(.local_get, emit.state_local);
            f.getV(d);
            f.getV(d);
            f.getV(n);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
            sigma(f, .{ 7, 18, 3 });
            op(w, .i32x4_add);
        },
    }
    f.storeV(d);
    f.noResult(k);
    return true;
}

/// Pushes v128 local `l` rotated left by `by` in every 32-bit element.
fn rotl32(f: anytype, l: u32, by: u5) void {
    const w: *Writer = f.w;
    w.local(.local_get, l);
    w.i32Const(by);
    op(w, .i32x4_shl);
    w.local(.local_get, l);
    w.i32Const(32 - @as(u32, by));
    op(w, .i32x4_shr_u);
    op(w, .v128_or);
}

/// Replaces the v128 on the stack with the SHA-256 schedule's sigma of every element:
/// ROR(x, r0) ^ ROR(x, r1) ^ (x >> s). Uses scratch `sw`.
fn sigma(f: anytype, r: [3]u5) void {
    const w: *Writer = f.w;
    const t = f.vlocal(sw);
    w.local(.local_set, t);
    for (0..2) |i| {
        w.local(.local_get, t);
        w.i32Const(r[i]);
        op(w, .i32x4_shr_u);
        w.local(.local_get, t);
        w.i32Const(32 - @as(u32, r[i]));
        op(w, .i32x4_shl);
        op(w, .v128_or);
        if (i == 1) op(w, .v128_xor);
    }
    w.local(.local_get, t);
    w.i32Const(r[2]);
    op(w, .i32x4_shr_u);
    op(w, .v128_xor);
}

/// Sets i32 scratch locals `to` to the elements of Vn.
fn elements(f: anytype, reg: u5, to: [4]u32) void {
    const w: *Writer = f.w;
    for (to, 0..) |l, i| {
        f.getV(reg);
        op(w, .i32x4_extract_lane);
        w.byte(@intCast(i));
        w.local(.local_set, f.ilocal(l));
    }
}

/// Pushes the state local and a vector of i32 scratch locals `from` (for `storeV`).
fn gather(f: anytype, from: [4]u32) void {
    const w: *Writer = f.w;
    w.local(.local_get, emit.state_local);
    constant(w, 0);
    for (from, 0..) |l, i| {
        w.local(.local_get, f.ilocal(l));
        op(w, .i32x4_replace_lane);
        w.byte(@intCast(i));
    }
}

/// Pushes i32 scratch local `l` rotated right by r0, r1 and r2, XORed (SHA-256's Sigma).
fn bigSigma(f: anytype, l: u32, r: [3]u5) void {
    const w: *Writer = f.w;
    for (r, 0..) |by, i| {
        w.local(.local_get, f.ilocal(l));
        w.i32Const(by);
        w.op(.i32_rotr);
        if (i != 0) w.op(.i32_xor);
    }
}

/// Pushes the choose (`choose`), parity or majority function of i32 scratch locals b, c, e.
fn sha1Function(f: anytype, which: u2, b: u32, c: u32, e: u32) void {
    const w: *Writer = f.w;
    const lb = f.ilocal(b);
    const lc = f.ilocal(c);
    const le = f.ilocal(e);
    switch (which) {
        0 => {
            // e ^ (b & (c ^ e))
            w.local(.local_get, le);
            w.local(.local_get, lb);
            w.local(.local_get, lc);
            w.local(.local_get, le);
            w.op(.i32_xor);
            w.op(.i32_and);
            w.op(.i32_xor);
        },
        1 => {
            w.local(.local_get, lb);
            w.local(.local_get, lc);
            w.op(.i32_xor);
            w.local(.local_get, le);
            w.op(.i32_xor);
        },
        else => {
            // (b & c) | (e & (b | c))
            w.local(.local_get, lb);
            w.local(.local_get, lc);
            w.op(.i32_and);
            w.local(.local_get, le);
            w.local(.local_get, lb);
            w.local(.local_get, lc);
            w.op(.i32_or);
            w.op(.i32_and);
            w.op(.i32_or);
        },
    }
}

/// SHA1C (choose), SHA1P (parity), SHA1M (majority): four rounds on X = Vd, Y = Vn<31:0>
/// with W = Vm.
fn sha1Hash(f: anytype, d: u5, n: u5, m: u5, which: u2) void {
    const w: *Writer = f.w;
    var xs: [4]u32 = .{ 0, 1, 2, 3 };
    var ye: u32 = 4;
    elements(f, d, xs);
    f.getV(n);
    op(w, .i32x4_extract_lane);
    w.byte(0);
    w.local(.local_set, f.ilocal(ye));
    for (0..4) |e| {
        // Y += ROL(X0, 5) + f(X1, X2, X3) + W[e]; X1 = ROL(X1, 30).
        w.local(.local_get, f.ilocal(ye));
        w.local(.local_get, f.ilocal(xs[0]));
        w.i32Const(27);
        w.op(.i32_rotr);
        w.op(.i32_add);
        sha1Function(f, which, xs[1], xs[2], xs[3]);
        w.op(.i32_add);
        f.getV(m);
        op(w, .i32x4_extract_lane);
        w.byte(@intCast(e));
        w.op(.i32_add);
        w.local(.local_set, f.ilocal(ye));
        w.local(.local_get, f.ilocal(xs[1]));
        w.i32Const(2);
        w.op(.i32_rotr);
        w.local(.local_set, f.ilocal(xs[1]));
        // (Y:X) rotated left by 32 bits: X = (Y, X0, X1, X2), Y = X3. (Through a copy: an
        // array literal assigned to xs would read the xs it is writing.)
        const ox = xs;
        xs = .{ ye, ox[0], ox[1], ox[2] };
        ye = ox[3];
    }
    gather(f, xs);
}

/// SHA256H (X = Vd, Y = Vn, the result X) and SHA256H2 (X = Vn, Y = Vd, the result Y): four
/// rounds with W = Vm.
fn sha256Hash(f: anytype, xr: u5, yr: u5, m: u5, part1: bool) void {
    const w: *Writer = f.w;
    var xs: [4]u32 = .{ 0, 1, 2, 3 };
    var ys: [4]u32 = .{ 4, 5, 6, 7 };
    const t = f.ilocal(8);
    elements(f, xr, xs);
    elements(f, yr, ys);
    for (0..4) |e| {
        // t = Y3 + Sigma1(Y0) + Ch(Y0, Y1, Y2) + W[e]
        w.local(.local_get, f.ilocal(ys[3]));
        bigSigma(f, ys[0], .{ 6, 11, 25 });
        w.op(.i32_add);
        sha1Function(f, 0, ys[0], ys[1], ys[2]);
        w.op(.i32_add);
        f.getV(m);
        op(w, .i32x4_extract_lane);
        w.byte(@intCast(e));
        w.op(.i32_add);
        w.local(.local_set, t);
        // X3 += t; Y3 = t + Sigma0(X0) + Maj(X0, X1, X2)
        w.local(.local_get, f.ilocal(xs[3]));
        w.local(.local_get, t);
        w.op(.i32_add);
        w.local(.local_set, f.ilocal(xs[3]));
        w.local(.local_get, t);
        bigSigma(f, xs[0], .{ 2, 13, 22 });
        w.op(.i32_add);
        sha1Function(f, 2, xs[0], xs[1], xs[2]);
        w.op(.i32_add);
        w.local(.local_set, f.ilocal(ys[3]));
        // (Y:X) rotated left by 32 bits (through copies, as in `sha1Hash`).
        const ox = xs;
        const oy = ys;
        xs = .{ oy[3], ox[0], ox[1], ox[2] };
        ys = .{ ox[3], oy[0], oy[1], oy[2] };
    }
    gather(f, if (part1) xs else ys);
}

/// Pushes the bytes of scratch `sx` looked up in S-box `which` (cpu/a64/crypto.zig `tables`):
/// sixteen scalar loads, put together a 32-bit lane at a time.
fn subBytes(f: anytype, which: u1) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const table = f.layout.aes_tables + 256 * @as(u64, which);
    constant(w, 0);
    for (0..4) |lane| {
        for (0..4) |j| {
            w.local(.local_get, x);
            op(w, .i8x16_extract_lane_u);
            w.byte(@intCast(4 * lane + j));
            if (f.layout.memory64) w.op(.i64_extend_i32_u);
            w.mem(.i32_load8_u, 0, table);
            if (j != 0) {
                w.i32Const(8 * @as(u32, @intCast(j)));
                w.op(.i32_shl);
                w.op(.i32_or);
            }
        }
        op(w, .i32x4_replace_lane);
        w.byte(@intCast(lane));
    }
}

/// Pushes 2t (in GF(2^8), every byte) of scratch local `t`.
fn xtime(f: anytype, t: u32) void {
    const w: *Writer = f.w;
    w.local(.local_get, t);
    w.local(.local_get, t);
    op(w, .i8x16_add);
    w.local(.local_get, t);
    constant(w, 0);
    op(w, .i8x16_lt_s);
    constant(w, replicate(0x1b, 8));
    op(w, .v128_and);
    op(w, .v128_xor);
}

/// Pushes MixColumns of scratch `sx` (scratch `sy` and `sw` are clobbered):
/// 2a_i + 3a_(i+1) + a_(i+2) + a_(i+3) = 2t_i + a_(i+1) + t_(i+2) with t_i = a_i + a_(i+1).
fn mixColumns(f: anytype) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const r = f.vlocal(sy);
    const t = f.vlocal(sw);
    w.local(.local_get, x);
    w.local(.local_get, x);
    w.local(.local_get, x);
    op(w, .i8x16_shuffle);
    w.bytes(&rotateColumns(1));
    w.local(.local_tee, r);
    op(w, .v128_xor);
    w.local(.local_set, t);
    xtime(f, t);
    w.local(.local_get, r);
    op(w, .v128_xor);
    w.local(.local_get, t);
    w.local(.local_get, t);
    op(w, .i8x16_shuffle);
    w.bytes(&rotateColumns(2));
    op(w, .v128_xor);
}

/// PMULL, PMULL2 (64 bits): the carry-less product of two 64-bit elements from four of 32 by
/// 32 bits, two at a time in the i64 lanes. Each 32-bit product comes from integer products
/// of the operands' bits 4 apart (masks 0x1111_1111 << i): a bit of the product sums at most
/// 8 terms, so the sum's carries stay below the next bit of the same class, and the class's
/// bits hold the parity.
fn polyMul64(f: anytype, k: ir.Ref, insn: u32) void {
    const w: *Writer = f.w;
    const q = insn >> 30 & 1 == 1;
    const p = f.vlocal(0);
    const m = f.vlocal(1);
    const xm = 4;
    const ym = 8;
    w.local(.local_get, emit.state_local);
    // The element in the low 64 bits, then its four masked copies.
    for ([2]u5{ @truncate(insn >> 5), @truncate(insn >> 16) }, [2]u32{ xm, ym }) |reg, base| {
        f.getV(reg);
        if (q) {
            f.getV(reg);
            op(w, .i8x16_shuffle);
            w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15 });
        }
        w.local(.local_set, p);
        for (0..4) |i| {
            w.local(.local_get, p);
            constant(w, replicate(@as(u64, 0x1111_1111) << @intCast(i), 32));
            op(w, .v128_and);
            w.local(.local_set, f.vlocal(base + @as(u32, @intCast(i))));
        }
    }
    // [a0 b0, a1 b1] (the low and high 64 bits of the product), then [a0 b1, a1 b0].
    clmul32Pair(f, xm, ym);
    w.local(.local_set, p);
    for (0..4) |j| {
        const l = f.vlocal(ym + @as(u32, @intCast(j)));
        w.local(.local_get, l);
        w.local(.local_get, l);
        op(w, .i8x16_shuffle);
        w.bytes(&.{ 4, 5, 6, 7, 0, 1, 2, 3, 8, 9, 10, 11, 12, 13, 14, 15 });
        w.local(.local_set, l);
    }
    clmul32Pair(f, xm, ym);
    w.local(.local_tee, m);
    w.local(.local_get, m);
    w.local(.local_get, m);
    op(w, .i8x16_shuffle);
    w.bytes(&.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
    op(w, .v128_xor);
    // The middle product shifted up 32 bits.
    constant(w, 0);
    op(w, .i8x16_shuffle);
    w.bytes(&.{ 16, 17, 18, 19, 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19 });
    w.local(.local_get, p);
    op(w, .v128_xor);
    f.storeV(@as(u5, @truncate(insn)));
    f.noResult(k);
}

/// Pushes the carry-less products of the low two 32-bit lanes of x and y, in two i64 lanes,
/// from the masked copies in scratch xm..xm+3 and ym..ym+3.
fn clmul32Pair(f: anytype, xm: u32, ym: u32) void {
    const w: *Writer = f.w;
    for (0..4) |c| {
        for (0..4) |i| {
            w.local(.local_get, f.vlocal(xm + @as(u32, @intCast(i))));
            w.local(.local_get, f.vlocal(ym + @as(u32, @intCast((c + 4 - i) % 4))));
            op(w, .i64x2_extmul_low_i32x4_u);
            if (i != 0) op(w, .v128_xor);
        }
        constant(w, replicate(@as(u64, 0x1111_1111_1111_1111) << @intCast(c), 64));
        op(w, .v128_and);
        if (c != 0) op(w, .v128_xor);
    }
}

/// The register part of LD1–LD4 and ST1–ST4 (as a64/simd.zig `structure`): inserting a loaded
/// element (or replicating it), extracting one to store, or (de)interleaving the structures
/// between their registers and the scratch registers V32–V35 by byte shuffles.
fn structure(f: anytype, k: ir.Ref, o: ir.Simd) void {
    const w: *Writer = f.w;
    const st = simd.Structure.of(o.insn) catch unreachable;
    if (st.single) {
        const t: u5 = @intCast((st.rt + o.aux) % 32);
        const size: u2 = @intCast(std.math.log2_int(u32, st.ebytes));
        if (!st.load) {
            f.getV(t);
            op(w, extract_u[size]);
            w.byte(@intCast(st.index));
            if (size != 3) w.op(.i64_extend_i32_u);
            return f.result(k);
        }
        w.local(.local_get, emit.state_local);
        if (st.replicate) {
            f.push(o.a);
            if (size != 3) w.op(.i32_wrap_i64);
            op(w, splat[size]);
            if (st.bits == 64) {
                constant(w, low64);
                op(w, .v128_and);
            }
        } else {
            f.getV(t);
            f.push(o.a);
            if (size != 3) w.op(.i32_wrap_i64);
            op(w, replace[size]);
            w.byte(@intCast(st.index));
        }
        f.storeV(t);
        return f.noResult(k);
    }
    // Element e of register r is memory element e * selem + r, which the scratch registers
    // hold in order (`per` elements of `bits` each).
    const eb = st.ebytes;
    const per = st.bits / 8 / eb;
    var srcs: [4]u8 = undefined;
    var dsts: [4]u8 = undefined;
    for (0..st.selem) |j| {
        const reg: u8 = @intCast((st.rt + j) % 32);
        const scr: u8 = @intCast(simd.scratch + j);
        srcs[j] = if (st.load) scr else reg;
        dsts[j] = if (st.load) reg else scr;
    }
    // The local copies of the sources (all are read before any is written).
    for (0..st.selem) |j| {
        f.getV(srcs[j]);
        w.local(.local_set, f.vlocal(@intCast(j)));
    }
    for (0..st.selem) |r| {
        // For each byte of the destination: the source register and its byte.
        var from: [16]?struct { reg: u8, byte: u8 } = @splat(null);
        for (0..per) |e| for (0..eb) |b| {
            const out_byte = e * eb + b;
            if (st.load) {
                const mem = e * st.selem + r;
                from[out_byte] = .{ .reg = @intCast(mem / per), .byte = @intCast((mem % per) * eb + b) };
            }
        };
        if (!st.load) {
            // Scratch register r holds memory elements r * per ...: element j of register j %
            // selem, element j / selem.
            for (0..per) |e| for (0..eb) |b| {
                const mem = r * per + e;
                from[e * eb + b] = .{ .reg = @intCast(mem % st.selem), .byte = @intCast((mem / st.selem) * eb + b) };
            };
        }
        w.local(.local_get, emit.state_local);
        // Two sources per shuffle: (0, 1) then (2, 3), then one shuffle of the two results.
        var used: [2]bool = .{ false, false };
        for (from) |x| if (x) |v| {
            used[v.reg / 2] = true;
        };
        var pair_lanes: [2][16]u8 = @splat(@splat(0));
        for (from, 0..) |x, i| if (x) |v| {
            pair_lanes[v.reg / 2][i] = v.byte + if (v.reg % 2 == 1) @as(u8, 16) else 0;
        };
        var pushed: u32 = 0;
        for (0..2) |pair| {
            if (!used[pair]) continue;
            w.local(.local_get, f.vlocal(@intCast(2 * pair)));
            w.local(.local_get, f.vlocal(@intCast(if (2 * pair + 1 < st.selem) 2 * pair + 1 else 2 * pair)));
            op(w, .i8x16_shuffle);
            w.bytes(&pair_lanes[pair]);
            pushed += 1;
        }
        if (pushed == 2) {
            var lanes: [16]u8 = undefined;
            for (&lanes, from, 0..) |*l, x, i| l.* = @intCast(if (x != null and x.?.reg >= 2) 16 + i else i);
            op(w, .i8x16_shuffle);
            w.bytes(&lanes);
        }
        if (st.bits == 64) {
            constant(w, low64);
            op(w, .v128_and);
        }
        f.storeV(dsts[r]);
    }
    f.noResult(k);
}

/// so = Vn +/- Vm saturated, sw = the lanes that saturated.
fn saturating(f: anytype, is_add: bool, unsigned: bool, size: u2, n: u5, m: u5) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    const wrap = f.vlocal(sw);
    const out = f.vlocal(so);
    f.getV(n);
    w.local(.local_set, x);
    f.getV(m);
    w.local(.local_set, y);
    w.local(.local_get, x);
    w.local(.local_get, y);
    op(w, (if (is_add) add else sub)[size].?);
    w.local(.local_set, wrap);
    if (size < 2) {
        // Wasm's saturating operations; the lanes that saturated differ from the wrapping ones.
        w.local(.local_get, x);
        w.local(.local_get, y);
        op(w, (if (is_add) (if (unsigned) add_sat_u else add_sat_s) else if (unsigned) sub_sat_u else sub_sat_s)[size].?);
        w.local(.local_tee, out);
        w.local(.local_get, wrap);
        op(w, ne[size].?);
        w.local(.local_set, wrap);
        return;
    }
    const top = @as(u64, 1) << @intCast((@as(u32, 8) << size) - 1);
    if (unsigned) {
        // An addition overflowed iff the sum is below x (all ones then), a subtraction iff
        // x < y (zero then). The mask goes to y.
        if (is_add) ltUnsigned(f, size, wrap, x) else ltUnsigned(f, size, x, y);
        w.local(.local_set, y);
        w.local(.local_get, wrap);
        w.local(.local_get, y);
        op(w, if (is_add) .v128_or else .v128_andnot);
        w.local(.local_set, out);
        w.local(.local_get, y);
        w.local(.local_set, wrap);
        return;
    }
    // Signed: overflow iff the operands (for a subtraction, x and -y) have the same sign and the
    // result another; then the result is the limit of x's sign.
    const bits = @as(u32, 8) << size;
    w.local(.local_get, x);
    w.local(.local_get, wrap);
    op(w, .v128_xor);
    if (is_add) {
        w.local(.local_get, y);
        w.local(.local_get, wrap);
    } else {
        w.local(.local_get, x);
        w.local(.local_get, y);
    }
    op(w, .v128_xor);
    op(w, .v128_and);
    w.i32Const(bits - 1);
    op(w, shr_s[size].?);
    w.local(.local_set, y); // the mask
    w.local(.local_get, x);
    w.i32Const(bits - 1);
    op(w, shr_s[size].?);
    constant(w, replicate(top - 1, bits));
    op(w, .v128_xor);
    w.local(.local_get, wrap);
    w.local(.local_get, y);
    op(w, .v128_bitselect);
    w.local(.local_set, out);
    w.local(.local_get, y);
    w.local(.local_set, wrap);
}

/// Pushes the mask of local a < local b, unsigned (32 or 64-bit lanes).
fn ltUnsigned(f: anytype, size: u2, a: u32, b: u32) void {
    const w: *Writer = f.w;
    w.local(.local_get, a);
    if (size == 3) {
        // No unsigned 64-bit compare: with the sign bits flipped, a signed one.
        constant(w, replicate(1 << 63, 64));
        op(w, .v128_xor);
    }
    w.local(.local_get, b);
    if (size == 3) {
        constant(w, replicate(1 << 63, 64));
        op(w, .v128_xor);
    }
    op(w, if (size == 3) .i64x2_lt_s else .i32x4_lt_u);
}

/// SQDMULH, SQRDMULH (16 and 32 bits): so = the high half of 2 * x * y (rounded), sw = the
/// lanes that saturated (x = y = the most negative value: 2 * x * y overflows).
fn doublingMul(f: anytype, rounding: bool, size: u2, n: u5, m: u5) void {
    const w: *Writer = f.w;
    const x = f.vlocal(sx);
    const y = f.vlocal(sy);
    const sat = f.vlocal(sw);
    const out = f.vlocal(so);
    const bits = @as(u32, 8) << size;
    const min = replicate(@as(u64, 1) << @intCast(bits - 1), bits);
    f.getV(n);
    w.local(.local_tee, x);
    constant(w, min);
    op(w, eq[size].?);
    f.getV(m);
    w.local(.local_tee, y);
    constant(w, min);
    op(w, eq[size].?);
    op(w, .v128_and);
    w.local(.local_set, sat);
    if (size == 1 and rounding) {
        // (x * y + 2^14) >> 15, saturated: wasm's Q15 multiply.
        w.local(.local_get, x);
        w.local(.local_get, y);
        op(w, .i16x8_q15mulr_sat_s);
        w.local(.local_set, out);
        return;
    }
    // The products in the wide lanes, (x * y [+ 2^(bits-2)]) >> (bits - 1), halves interleaved
    // back; the saturated lanes (the only ones that overflow) are fixed up.
    const extmul_lo: Op = if (size == 1) .i32x4_extmul_low_i16x8_s else .i64x2_extmul_low_i32x4_s;
    const extmul_hi: Op = if (size == 1) .i32x4_extmul_high_i16x8_s else .i64x2_extmul_high_i32x4_s;
    for ([_]Op{ extmul_lo, extmul_hi }) |e| {
        w.local(.local_get, x);
        w.local(.local_get, y);
        op(w, e);
        if (rounding) {
            constant(w, replicate(@as(u64, 1) << @intCast(bits - 2), 2 * bits));
            op(w, add[@as(u3, size) + 1].?);
        }
        w.i32Const(bits - 1);
        op(w, shr_s[@as(u3, size) + 1].?);
    }
    // The low halves of the wide lanes.
    op(w, .i8x16_shuffle);
    var lanes: [16]u8 = undefined;
    const eb = bits / 8;
    for (&lanes, 0..) |*l, i| l.* = @intCast((i / eb) * 2 * eb + i % eb);
    w.bytes(&lanes);
    w.local(.local_set, out);
    constant(w, replicate((@as(u64, 1) << @intCast(bits - 1)) - 1, bits));
    w.local(.local_get, out);
    w.local(.local_get, sat);
    op(w, .v128_bitselect);
    w.local(.local_set, out);
}

/// The program that computes `insn`, or null if it isn't inlined. Only encodings
/// `simd.classify` accepts reach here.
fn programOf(insn: u32) ?Program {
    // AdvSIMD only: bit 31 = 0, op0 = x111; bit 28 set is the scalar forms (bit 30 set; scalar
    // FP otherwise, jit/emit_fp.zig).
    if (insn >> 31 != 0 or insn >> 25 & 7 != 0b111) return null;
    if (insn >> 28 & 1 == 1) {
        if (insn >> 30 & 1 == 0) return null;
        return scalarCopy(insn);
    }
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const size: u2 = @truncate(insn >> 22);
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    if (insn >> 24 & 1 == 1) {
        if (insn >> 10 & 1 == 0) return indexed(insn, q, u, size, n, d);
        if (insn >> 23 & 1 == 1) return null;
        if (insn >> 19 & 0xf == 0) return modifiedImmediate(insn);
        return shiftImmediate(insn);
    }
    if (insn >> 21 & 1 == 0) {
        if (insn >> 15 & 1 == 1) return if (insn >> 10 & 0x1f == 0b00101) dot(q, u, n, m, null, d) else null;
        if (insn >> 21 & 7 == 0 and insn >> 10 & 1 == 1) return copy(insn, q, n, d);
        var p: Program = .init(keepOf(q));
        if (u) {
            if (insn >> 22 & 3 != 0 or insn >> 10 & 1 != 0) return null;
            // EXT: bytes imm4.. of Vn:Vm (of the low halves if Q = 0).
            const imm4 = insn >> 11 & 0xf;
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*l, k| {
                const j: u32 = imm4 + @as(u32, @intCast(k));
                l.* = if (q) @intCast(j) else if (j < 8) @intCast(j) else @intCast(j - 8 + 16);
            }
            p.reg(n);
            p.reg(m);
            p.shuffle(lanes);
            return p;
        }
        if (insn >> 10 & 3 == 0 and insn >> 22 & 3 == 0) {
            // TBL with one register (len = 0, op = 0).
            if (insn >> 12 & 0xf != 0) return null;
            p.reg(n);
            p.reg(m);
            p.op(.i8x16_swizzle);
            return p;
        }
        if (insn >> 10 & 3 == 0b10) return permute(insn, q, size, n, m);
        return null;
    }
    if (insn >> 10 & 1 == 1) return threeSame(insn, q, u, size, n, m, d);
    if (insn >> 10 & 3 == 0) return threeDifferent(insn, q, u, size, n, m, d);
    if (insn >> 10 & 3 == 0b10 and insn >> 17 & 0x1f == 0b10000) return twoRegMisc(insn, q, u, size, n, d);
    if (insn >> 10 & 3 == 0b10 and insn >> 17 & 0x1f == 0b11000) return acrossLanes(insn, q, u, size, n);
    return null;
}

fn threeSame(insn: u32, q: bool, u: bool, size: u2, n: u5, m: u5, d: u5) ?Program {
    const opcode = insn >> 11 & 0x1f;
    var p: Program = .init(keepOf(q));
    switch (opcode) {
        0b00011 => {
            switch (@as(u3, @intFromBool(u)) << 2 | size) {
                0b000 => binary(&p, .v128_and, n, m),
                0b001 => binary(&p, .v128_andnot, n, m),
                0b010 => binary(&p, .v128_or, n, m),
                0b011 => { // ORN
                    p.reg(n);
                    p.reg(m);
                    p.op(.v128_not);
                    p.op(.v128_or);
                },
                0b100 => binary(&p, .v128_xor, n, m),
                0b101 => select(&p, n, m, d), // BSL
                0b110 => select(&p, n, d, m), // BIT
                0b111 => select(&p, d, n, m), // BIF
            }
            return p;
        },
        0b00010 => {
            if (!u) return null; // SRHADD
            binary(&p, avgr_u[size] orelse return null, n, m); // URHADD
            return p;
        },
        0b10001 => {
            if (u) {
                binary(&p, eq[size].?, n, m); // CMEQ
                return p;
            }
            // CMTST: (Vn & Vm) != 0.
            p.reg(n);
            p.reg(m);
            p.op(.v128_and);
            p.constant(0);
            p.op(eq[size].?);
            p.op(.v128_not);
            return p;
        },
        // SABD, UABD, SABA, UABA: max - min (plus Vd).
        0b01110, 0b01111 => {
            const max = (if (u) max_u else max_s)[size] orelse return null;
            const min = (if (u) min_u else min_s)[size] orelse return null;
            if (opcode == 0b01111) p.reg(d);
            binary(&p, max, n, m);
            binary(&p, min, n, m);
            p.op(sub[size].?);
            if (opcode == 0b01111) p.op(add[size].?);
            return p;
        },
        // MLA, MLS.
        0b10010 => {
            const mul_op = mul[size] orelse return null;
            p.reg(d);
            binary(&p, mul_op, n, m);
            p.op((if (u) sub else add)[size].?);
            return p;
        },
        // ADDP, SMAXP, UMAXP, SMINP, UMINP: the even elements of Vn:Vm against the odd ones.
        0b10111, 0b10100, 0b10101 => {
            const o: Op = switch (opcode) {
                0b10111 => if (u) return null else add[size].?,
                0b10100 => (if (u) max_u else max_s)[size] orelse return null,
                else => (if (u) min_u else min_s)[size] orelse return null,
            };
            const evens, const odds = pairs(q, size);
            p.reg(n);
            p.reg(m);
            p.shuffle(evens);
            p.reg(n);
            p.reg(m);
            p.shuffle(odds);
            p.op(o);
            return p;
        },
        else => {},
    }
    const table: Sized = switch (opcode) {
        0b10000 => if (u) sub else add,
        0b00110 => if (u) gt_u else gt_s,
        0b00111 => if (u) ge_u else ge_s,
        0b01100 => if (u) max_u else max_s,
        0b01101 => if (u) min_u else min_s,
        0b10011 => if (u) return null else mul,
        else => return null,
    };
    binary(&p, table[size] orelse return null, n, m);
    return p;
}

fn binary(p: *Program, o: Op, n: u5, m: u5) void {
    p.reg(n);
    p.reg(m);
    p.op(o);
}

/// bitselect(Va, Vb, Vc): Va where Vc has ones, Vb elsewhere.
fn select(p: *Program, a: u5, b: u5, c: u5) void {
    p.reg(a);
    p.reg(b);
    p.reg(c);
    p.op(.v128_bitselect);
}

/// The shuffles of Vn:Vm that give the first and the second elements of the pairs of a
/// pairwise operation: the pairs of Vn, then those of Vm (of the low halves for Q = 0).
pub fn pairs(q: bool, size: u2) struct { [16]u8, [16]u8 } {
    const eb = @as(u32, 1) << size;
    const count = (if (q) @as(u32, 16) else 8) / eb;
    var evens: [16]u8 = undefined;
    var odds: [16]u8 = undefined;
    for (0..16) |k| {
        const b: u32 = @intCast(k);
        const i = b / eb;
        if (i >= count) {
            evens[k] = 0;
            odds[k] = 0;
            continue;
        }
        const from_m: u32 = if (i < count / 2) 0 else 16;
        const j = 2 * (i % (count / 2));
        evens[k] = @intCast(from_m + j * eb + b % eb);
        odds[k] = @intCast(from_m + (j + 1) * eb + b % eb);
    }
    return .{ evens, odds };
}

/// Long, wide and multiply-long forms: SADDL, UADDL, SADDW, UADDW, SSUBL, USUBL, SSUBW, USUBW,
/// SMULL, UMULL, SMLAL, UMLAL, SMLSL, UMLSL (and their "2" forms on the upper halves).
fn threeDifferent(insn: u32, q: bool, u: bool, size: u2, n: u5, m: u5, d: u5) ?Program {
    if (size == 3) return null;
    const ext = if (q) (if (u) extend_high_u else extend_high_s) else if (u) extend_low_u else extend_low_s;
    const extmul = if (q) (if (u) extmul_high_u else extmul_high_s) else if (u) extmul_low_u else extmul_low_s;
    const wide = @as(u2, size) + 1;
    var p: Program = .init(all);
    switch (insn >> 12 & 0xf) {
        0b0000, 0b0010 => { // ADDL, SUBL
            p.reg(n);
            p.op(ext[size]);
            p.reg(m);
            p.op(ext[size]);
            p.op((if (insn >> 12 & 2 == 0) add else sub)[wide].?);
        },
        0b0001, 0b0011 => { // ADDW, SUBW
            p.reg(n);
            p.reg(m);
            p.op(ext[size]);
            p.op((if (insn >> 12 & 2 == 0) add else sub)[wide].?);
        },
        0b1100 => binary(&p, extmul[size], n, m), // MULL
        0b1000, 0b1010 => { // MLAL, MLSL
            p.reg(d);
            binary(&p, extmul[size], n, m);
            p.op((if (insn >> 12 & 2 == 0) add else sub)[wide].?);
        },
        else => return null,
    }
    return p;
}

fn twoRegMisc(insn: u32, q: bool, u: bool, size: u2, n: u5, d: u5) ?Program {
    const opcode = insn >> 12 & 0x1f;
    var p: Program = .init(keepOf(q));
    switch (@as(u32, @intFromBool(u)) << 5 | opcode) {
        0b0_00101 => if (size == 0) unary(&p, .i8x16_popcnt, n) else return null, // CNT
        0b1_00101 => if (size == 0) unary(&p, .v128_not, n) else return null, // NOT
        0b0_01011 => unary(&p, abs[size].?, n),
        0b1_01011 => unary(&p, neg[size].?, n),
        // REV64, REV16, REV32: the elements reversed within each container.
        0b0_00000, 0b0_00001, 0b1_00000 => {
            const container: u32 = switch (@as(u32, @intFromBool(u)) << 5 | opcode) {
                0b0_00000 => 8,
                0b0_00001 => 2,
                else => 4,
            };
            const eb = @as(u32, 1) << size;
            const per = container / eb;
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*l, k| {
                const b: u32 = @intCast(k);
                const e = b / eb;
                const base = e - e % per;
                l.* = @intCast((base + per - 1 - e % per) * eb + b % eb);
            }
            p.reg(n);
            p.reg(n);
            p.shuffle(lanes);
        },
        // Compares with zero: CMGT, CMGE, CMEQ, CMLE, CMLT.
        0b0_01000, 0b1_01000, 0b0_01001, 0b1_01001, 0b0_01010 => {
            const table: Sized = switch (@as(u32, @intFromBool(u)) << 5 | opcode) {
                0b0_01000 => gt_s,
                0b1_01000 => ge_s,
                0b0_01001 => eq,
                0b1_01001 => le_s,
                else => lt_s,
            };
            p.reg(n);
            p.constant(0);
            p.op(table[size].?);
        },
        // XTN, XTN2: the low halves of the wide elements, into the lower or upper half.
        0b0_10010 => {
            p.reg(n);
            p.reg(d);
            p.shuffle(narrowLanes(q, size));
        },
        // SADDLP, UADDLP, SADALP, UADALP (8 and 16 bits).
        0b0_00010, 0b1_00010, 0b0_00110, 0b1_00110 => {
            const pairwise: [2]Op = if (u)
                .{ .i16x8_extadd_pairwise_i8x16_u, .i32x4_extadd_pairwise_i16x8_u }
            else
                .{ .i16x8_extadd_pairwise_i8x16_s, .i32x4_extadd_pairwise_i16x8_s };
            if (size >= 2) return null;
            const accumulate = opcode == 0b00110;
            if (accumulate) p.reg(d);
            unary(&p, pairwise[size], n);
            if (accumulate) p.op(add[@as(u3, size) + 1].?);
        },
        else => return null,
    }
    return p;
}

fn unary(p: *Program, o: Op, n: u5) void {
    p.reg(n);
    p.op(o);
}

/// The shuffle of (Vn, Vd) for a narrowing instruction with `size` the narrow element size:
/// the low parts of Vn's wide elements into the lower half, or for the "2" forms (Q) into the
/// upper half with Vd's lower half kept.
pub fn narrowLanes(q: bool, size: u2) [16]u8 {
    const eb = @as(u32, 1) << size;
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*l, k| {
        const b: u32 = @intCast(k);
        if (q and b < 8) {
            l.* = @intCast(16 + b);
        } else {
            const i = (b % 8) / eb;
            l.* = @intCast(2 * eb * i + b % eb);
        }
    }
    return lanes;
}

/// ADDV, SMAXV, UMAXV, SMINV, UMINV: halving reductions of the lanes, the result in lane 0.
fn acrossLanes(insn: u32, q: bool, u: bool, size: u2, n: u5) ?Program {
    const o: Op = switch (insn >> 12 & 0x1f) {
        0b11011 => if (u) return null else add[size].?,
        0b01010 => (if (u) max_u else max_s)[size] orelse return null,
        0b11010 => (if (u) min_u else min_s)[size] orelse return null,
        else => return null,
    };
    const eb = @as(u32, 1) << size;
    var p: Program = .init(lowBits(8 * eb));
    p.reg(n);
    var half = (if (q) @as(u32, 16) else 8) / eb / 2;
    while (half >= 1) : (half /= 2) {
        var lanes: [16]u8 = undefined;
        for (&lanes, 0..) |*l, k| l.* = @intCast((k + half * eb) % 16);
        p.step(.{ .tee = 0 });
        p.step(.{ .get = 0 });
        p.step(.{ .get = 0 });
        p.shuffle(lanes);
        p.op(o);
    }
    return p;
}

/// DUP, SMOV, UMOV, INS (general and element).
fn copy(insn: u32, q: bool, n: u5, d: u5) ?Program {
    const imm5 = insn >> 16 & 0x1f;
    if (imm5 & 0xf == 0) return null;
    const size: u2 = @intCast(@ctz(imm5));
    const index = imm5 >> (@as(u5, size) + 1);
    const imm4 = insn >> 11 & 0xf;
    const eb = @as(u32, 1) << size;
    var p: Program = .init(keepOf(q));
    if (insn >> 29 & 1 == 1) {
        // INS (element): Vd[index] = Vn[imm4 >> size].
        const src = imm4 >> size;
        var lanes: [16]u8 = undefined;
        for (&lanes, 0..) |*l, k| {
            const b: u32 = @intCast(k);
            l.* = @intCast(if (b / eb == index) 16 + src * eb + b % eb else b);
        }
        p.reg(d);
        p.reg(n);
        p.shuffle(lanes);
        return p;
    }
    switch (imm4) {
        0b0000 => { // DUP (element)
            p.reg(n);
            p.lane(extract_u[size], index);
            p.op(splat[size]);
        },
        0b0001 => { // DUP (general)
            p.gpr(size != 3);
            p.op(splat[size]);
        },
        0b0011 => { // INS (general)
            p.reg(d);
            p.gpr(size != 3);
            p.lane(replace[size], index);
        },
        0b0111 => { // UMOV
            p.out = .gpr;
            p.reg(n);
            p.lane(extract_u[size], index);
            if (size != 3) p.wasm(.i64_extend_i32_u);
        },
        0b0101 => { // SMOV
            p.out = .gpr;
            p.reg(n);
            p.lane(switch (size) {
                0 => .i8x16_extract_lane_s,
                1 => .i16x8_extract_lane_s,
                else => .i32x4_extract_lane,
            }, index);
            p.wasm(.i64_extend_i32_s);
            if (!q) {
                p.imm64(0xffff_ffff);
                p.wasm(.i64_and);
            }
        },
        else => return null,
    }
    return p;
}

/// DUP (element, scalar): MOV Bd/Hd/Sd/Dd, Vn.T[i].
fn scalarCopy(insn: u32) ?Program {
    if (insn >> 24 & 1 != 0 or insn >> 21 & 7 != 0 or insn >> 15 & 1 != 0 or insn >> 10 & 1 != 1) return null;
    if (insn >> 29 & 1 != 0 or insn >> 11 & 0xf != 0) return null;
    const imm5 = insn >> 16 & 0x1f;
    if (imm5 & 0xf == 0) return null;
    const size: u2 = @intCast(@ctz(imm5));
    const index = imm5 >> (@as(u5, size) + 1);
    const eb = @as(u32, 1) << size;
    const n: u5 = @truncate(insn >> 5);
    var lanes: [16]u8 = @splat(0);
    for (lanes[0..eb], 0..) |*l, j| l.* = @intCast(index * eb + j);
    var p: Program = .init(lowBits(8 * eb));
    p.reg(n);
    p.reg(n);
    p.shuffle(lanes);
    return p;
}

/// MUL, MLA, MLS, SMULL, UMULL, SMLAL, UMLAL, SMLSL, UMLSL (by element; 16 and 32 bits, the
/// long forms on the lower or, for the "2" forms, the upper half of Vn), SDOT, UDOT.
fn indexed(insn: u32, q: bool, u: bool, size: u2, n: u5, d: u5) ?Program {
    const opcode = insn >> 12 & 0xf;
    if (opcode == 0b1110) return dot(q, u, n, @truncate(insn >> 16), (insn >> 10 & 2) | (insn >> 21 & 1), d);
    const kind: enum { mul, mla, mls, mull, mlal, mlsl } = switch (@as(u32, @intFromBool(u)) << 4 | opcode) {
        0b0_1000 => .mul,
        0b1_0000 => .mla,
        0b1_0100 => .mls,
        0b0_1010, 0b1_1010 => .mull,
        0b0_0010, 0b1_0010 => .mlal,
        0b0_0110, 0b1_0110 => .mlsl,
        else => return null,
    };
    const h = insn >> 11 & 1;
    const l = insn >> 21 & 1;
    const mbit = insn >> 20 & 1;
    var rm: u32 = insn >> 16 & 0xf;
    const index = switch (size) {
        1 => h << 2 | l << 1 | mbit,
        2 => blk: {
            rm |= mbit << 4;
            break :blk h << 1 | l;
        },
        else => return null,
    };
    const eb = @as(u32, 1) << size;
    var lanes: [16]u8 = undefined;
    for (&lanes, 0..) |*x, k| x.* = @intCast(index * eb + k % eb);
    const long = kind == .mull or kind == .mlal or kind == .mlsl;
    var p: Program = .init(if (long) all else keepOf(q));
    if (kind != .mul and kind != .mull) p.reg(d);
    p.reg(n);
    p.reg(@intCast(rm));
    p.reg(@intCast(rm));
    p.shuffle(lanes);
    if (long) {
        p.op((if (q) (if (u) extmul_high_u else extmul_high_s) else if (u) extmul_low_u else extmul_low_s)[size]);
    } else p.op(mul[size].?);
    switch (kind) {
        .mul, .mull => {},
        .mla => p.op(add[size].?),
        .mls => p.op(sub[size].?),
        .mlal => p.op(add[@as(u3, size) + 1].?),
        .mlsl => p.op(sub[@as(u3, size) + 1].?),
    }
    return p;
}

/// SDOT, UDOT, with the 32-bit element `element` of Vm for every lane if given (by element):
/// the products in 16-bit lanes, added up by pairs twice.
fn dot(q: bool, u: bool, n: u5, m: u5, element: ?u32, d: u5) Program {
    const lo = 0;
    const hi = 1;
    const y = 2;
    const pairwise: Op = if (u) .i32x4_extadd_pairwise_i16x8_u else .i32x4_extadd_pairwise_i16x8_s;
    var p: Program = .init(keepOf(q));
    p.reg(d);
    p.reg(n);
    p.reg(m);
    if (element) |index| {
        var lanes: [16]u8 = undefined;
        for (&lanes, 0..) |*x, k| x.* = @intCast(4 * index + k % 4);
        p.reg(m);
        p.shuffle(lanes);
        p.step(.{ .tee = y });
    }
    p.op((if (u) extmul_low_u else extmul_low_s)[0]);
    p.op(pairwise);
    p.step(.{ .tee = lo });
    p.reg(n);
    if (element == null) p.reg(m) else p.step(.{ .get = y });
    p.op((if (u) extmul_high_u else extmul_high_s)[0]);
    p.op(pairwise);
    p.step(.{ .tee = hi });
    const evens, const odds = pairs(true, 2);
    p.shuffle(evens);
    p.step(.{ .get = lo });
    p.step(.{ .get = hi });
    p.shuffle(odds);
    p.op(.i32x4_add);
    p.op(.i32x4_add);
    return p;
}

/// UZP1/2, TRN1/2, ZIP1/2 as byte shuffles of Vn:Vm.
fn permute(insn: u32, q: bool, size: u2, n: u5, m: u5) ?Program {
    const opcode = insn >> 12 & 7;
    if (opcode & 3 == 0) return null;
    const ebytes = @as(u32, 1) << size;
    const bits: u32 = if (q) 128 else 64;
    const count = bits / 8 / ebytes;
    const part = opcode >> 2;
    var lanes: [16]u8 = undefined;
    for (0..16) |k| {
        const byte: u32 = @intCast(k);
        const i = byte / ebytes;
        const within = byte % ebytes;
        if (i >= count) {
            lanes[k] = @intCast(byte); // cleared afterwards
            continue;
        }
        // Element `i` of the result is element `j` of Vn (`from_m` false) or Vm.
        var j: u32 = undefined;
        var from_m = false;
        switch (opcode & 3) {
            0b01 => { // UZP
                j = 2 * i + part;
                if (j >= count) {
                    j -= count;
                    from_m = true;
                }
            },
            0b10 => { // TRN
                j = 2 * (i / 2) + part;
                from_m = i % 2 == 1;
            },
            0b11 => { // ZIP
                j = part * count / 2 + i / 2;
                from_m = i % 2 == 1;
            },
            else => unreachable,
        }
        lanes[k] = @intCast(j * ebytes + within + if (from_m) @as(u32, 16) else 0);
    }
    var p: Program = .init(keepOf(q));
    p.reg(n);
    p.reg(m);
    p.shuffle(lanes);
    return p;
}

/// MOVI, MVNI, ORR and BIC (vector, immediate), FMOV (vector, immediate).
fn modifiedImmediate(insn: u32) ?Program {
    const op_bit = insn >> 29 & 1 == 1;
    const cmode = insn >> 12 & 0xf;
    const half = insn >> 11 & 1 == 1; // FMOV (half precision)
    const imm8 = (insn >> 16 & 7) << 5 | (insn >> 5 & 0x1f);
    const imm = if (half) simd.fpExpandImm(imm8, 16) * 0x0001_0001_0001_0001 else simd.expandImm(op_bit, cmode, imm8);
    const c = @as(u128, imm) << 64 | imm;
    var p: Program = .init(keepOf(insn >> 30 & 1 == 1));
    switch (cmode) {
        0b0001, 0b0011, 0b0101, 0b0111, 0b1001, 0b1011 => {
            p.reg(@truncate(insn));
            p.constant(if (op_bit) ~c else c);
            p.op(if (op_bit) .v128_and else .v128_or);
        },
        else => p.constant(if (op_bit and cmode != 0b1110 and cmode != 0b1111) ~c else c),
    }
    return p;
}

/// SHL, SSHR, USHR, SSRA, USRA, SLI, SRI, SSHLL, USHLL (SXTL, UXTL), SHRN.
fn shiftImmediate(insn: u32) ?Program {
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const immh = insn >> 19 & 0xf;
    const immhb = insn >> 16 & 0x7f;
    const hb: u2 = @intCast(31 - @clz(immh));
    const esize = @as(u32, 8) << hb;
    const n: u5 = @truncate(insn >> 5);
    const d: u5 = @truncate(insn);
    const right = 2 * esize -% immhb;
    const left = immhb -% esize;
    var p: Program = .init(keepOf(q));
    switch (insn >> 11 & 0x1f) {
        0b01010 => {
            if (u) {
                // SLI: Vn << left inserted into Vd (the bits below kept).
                p.reg(n);
                p.imm32(left);
                p.op(shl[hb].?);
                p.reg(d);
                p.constant(replicate(@truncate(lowBits(esize) << @intCast(left)), esize));
                p.op(.v128_bitselect);
                return p;
            }
            p.reg(n);
            p.imm32(left);
            p.op(shl[hb].?);
        },
        0b01000 => {
            if (!u) return null;
            // SRI: Vn >> right inserted into Vd (the bits above kept).
            p.reg(n);
            p.imm32(right % esize);
            p.op(shr_u[hb].?);
            p.reg(d);
            p.constant(if (right == esize) 0 else replicate(@truncate(lowBits(esize) >> @intCast(right)), esize));
            p.op(.v128_bitselect);
        },
        0b00000, 0b00010 => {
            const accumulate = insn >> 12 & 1 == 1;
            if (accumulate) p.reg(d);
            if (u and right == esize) {
                // A shift by the element size gives zero (wasm takes the amount modulo it).
                p.constant(0);
            } else {
                p.reg(n);
                p.imm32(if (u) right else @min(right, esize - 1));
                p.op((if (u) shr_u else shr_s)[hb].?);
            }
            if (accumulate) p.op(add[hb].?);
        },
        0b10100 => {
            // SSHLL, USHLL: widen the lower (or upper) half, then shift.
            if (hb == 3) return null;
            p.out = .{ .v = all };
            p.reg(n);
            p.op((if (q) (if (u) extend_high_u else extend_high_s) else if (u) extend_low_u else extend_low_s)[hb]);
            if (left != 0) {
                p.imm32(left);
                p.op(shl[@as(u3, hb) + 1].?);
            }
        },
        0b10000 => {
            // SHRN, SHRN2: the wide elements shifted right, narrowed.
            if (u or hb == 3) return null;
            p.out = .{ .v = keepOf(q) };
            p.reg(n);
            p.imm32(right);
            p.op(shr_u[@as(u3, hb) + 1].?);
            p.reg(d);
            p.shuffle(narrowLanes(q, hb));
        },
        else => return null,
    }
    return p;
}

test "inlining covers the common vector instructions" {
    // Encodings from llvm-mc.
    for ([_]u32{
        0x4e22_8420, // add v0.16b, v1.16b, v2.16b
        0x6ee2_8420, // sub v0.2d, v1.2d, v2.2d
        0x6e22_1c20, // eor v0.16b, v1.16b, v2.16b
        0x0ea1_1c20, // mov v0.8b, v1.8b (orr)
        0x6e62_1c20, // bsl v0.16b, v1.16b, v2.16b
        0x6e21_8c20, // cmeq v0.16b, v1.16b, v1.16b
        0x4e02_3820, // zip1 v0.16b, v1.16b, v2.16b
        0x6e02_1820, // ext v0.16b, v1.16b, v2.16b, #3
        0x4e02_0020, // tbl v0.16b, {v1.16b}, v2.16b
        0x6f05_e540, // movi v0.2d, #0xff00ff00ff00ff00
        0x6f3c_0420, // ushr v0.4s, v1.4s, #4
        0x4f48_5420, // shl v0.2d, v1.2d, #8
        0x4e20_5820, // cnt v0.16b, v1.16b
        0x4e0c_0420, // dup v0.4s, v1.s[1]
        0x6e22_2c20, // uqsub v0.16b, v1.16b, v2.16b
        0x4e04_0c20, // dup v0.4s, w1
        0x0e0b_3c20, // umov w0, v1.b[5]
        0x4e18_3c20, // mov x0, v1.d[1]
        0x4e0c_2c20, // smov x0, v1.s[1]
        0x4e1c_1c20, // mov v0.s[3], w1
        0x6e18_0420, // mov v0.d[1], v1.d[0]
        0x5e18_0420, // mov d0, v1.d[1]
        0x2ea2_c020, // umull v0.2d, v1.2s, v2.2s
        0x4e62_8020, // smlal2 v0.4s, v1.8h, v2.8h
        0x2e22_0020, // uaddl v0.8h, v1.8b, v2.8b
        0x0ea1_2820, // xtn v0.2s, v1.2d
        0x4e61_2820, // xtn2 v0.8h, v1.4s
        0x2f08_a420, // uxtl v0.8h, v1.8b
        0x4f20_a420, // sshll2 v0.2d, v1.4s, #0
        0x6f3c_1420, // usra v0.4s, v1.4s, #4
        0x6f1d_5420, // sli v0.8h, v1.8h, #13
        0x0f0c_8420, // shrn v0.8b, v1.8h, #4
        0x4ea2_9420, // mla v0.4s, v1.4s, v2.4s
        0x6e62_7c20, // uaba v0.8h, v1.8h, v2.8h
        0x4e22_bc20, // addp v0.16b, v1.16b, v2.16b
        0x4eb1_b820, // addv s0, v1.4s
        0x6e30_a820, // umaxv b0, v1.16b
        0x4e60_9820, // cmeq v0.8h, v1.8h, #0
        0x6e20_0820, // rev32 v0.16b, v1.16b
        0x4e22_8c20, // cmtst v0.16b, v1.16b, v2.16b
        0x4f82_8020, // mul v0.4s, v1.4s, v2.s[0]
        0x6e20_2820, // uaddlp v0.8h, v1.16b
        0x4ea2_2c20, // sqsub v0.4s, v1.4s, v2.4s
        0x7e62_2c20, // uqsub h0, h1, h2
        0x5ee2_0c20, // sqadd d0, d1, d2
        0x6ea2_b420, // sqrdmulh v0.4s, v1.4s, v2.4s
        0x4e22_9c20, // mul v0.16b, v1.16b, v2.16b
        0x4e22_9420, // mla v0.16b, v1.16b, v2.16b
        0x2f83_2135, // umlal v21.2d, v9.2s, v3.s[0]
        0x4f72_a820, // smull2 v0.4s, v1.8h, v2.h[7]
        0x2f6f_6020, // umlsl v0.4s, v1.4h, v15.h[2]
        0x4fbf_2820, // smlal2 v0.2d, v1.4s, v31.s[3]
        0x6ebd_47fd, // ushl v29.4s, v31.4s, v29.4s
        0x4e22_4420, // sshl v0.16b, v1.16b, v2.16b
        0x6e62_4420, // ushl v0.8h, v1.8h, v2.8h
        0x4ee2_4420, // sshl v0.2d, v1.2d, v2.2d
        0x7ee2_4420, // ushl d0, d1, d2
        0x0ea2_4420, // sshl v0.2s, v1.2s, v2.2s
        0x6e22_9c20, // pmul v0.16b, v1.16b, v2.16b
        0x0e22_e020, // pmull v0.8h, v1.8b, v2.8b
        0x4e22_e020, // pmull2 v0.8h, v1.16b, v2.16b
        0x4e82_9420, // sdot v0.4s, v1.16b, v2.16b
        0x2e82_9420, // udot v0.2s, v1.8b, v2.8b
        0x4fa2_e820, // sdot v0.4s, v1.16b, v2.4b[3]
        0x6f9f_e020, // udot v0.4s, v1.16b, v31.4b[0]
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        _ = try simd.classify(insn);
        try std.testing.expect(inlined(insn));
    }
    // The register part of structure loads and stores.
    for ([_]u32{
        0x0d40_903f, // ld1 { v31.s }[1], [x1]
        0x4d00_1400, // st1 { v0.b }[13], [x0]
        0x4d40_c800, // ld1r { v0.4s }, [x0]
        0x4c40_0800, // ld4 { v0.4s, v1.4s, v2.4s, v3.4s }, [x0]
        0x4c00_0800, // st4 { v0.4s, v1.4s, v2.4s, v3.4s }, [x0]
        0x0c40_8000, // ld2 { v0.8b, v1.8b }, [x0]
        0x4c00_4400, // st3 { v0.8h, v1.8h, v2.8h }, [x0]
        0x0cdf_4800, // ld3 { v0.2s, v1.2s, v2.2s }, [x0], #24
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        _ = try simd.Structure.of(insn);
        try std.testing.expect(inlined(insn));
    }
    // The AES, SHA-1 and SHA-256 instructions and 64-bit PMULL are inline too.
    for ([_]u32{
        0x4e28_4820, // aese v0.16b, v1.16b
        0x4e28_5820, // aesd v0.16b, v1.16b
        0x4e28_6820, // aesmc v0.16b, v1.16b
        0x4e28_7820, // aesimc v0.16b, v1.16b
        0x0ee2_e020, // pmull v0.1q, v1.1d, v2.1d
        0x4ee2_e020, // pmull2 v0.1q, v1.2d, v2.2d
        0x5e02_0020, // sha1c q0, s1, v2.4s
        0x5e02_1020, // sha1p q0, s1, v2.4s
        0x5e02_2020, // sha1m q0, s1, v2.4s
        0x5e02_3020, // sha1su0 v0.4s, v1.4s, v2.4s
        0x5e02_4020, // sha256h q0, q1, v2.4s
        0x5e02_5020, // sha256h2 q0, q1, v2.4s
        0x5e02_6020, // sha256su1 v0.4s, v1.4s, v2.4s
        0x5e28_0820, // sha1h s0, s1
        0x5e28_1820, // sha1su1 v0.4s, v1.4s
        0x5e28_2820, // sha256su0 v0.4s, v1.4s
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        _ = try simd.classify(insn);
        try std.testing.expect(inlined(insn));
    }
    // Not inlined: SQSHL (register), SQRDMLAH and SQRDMLSH, and the SHA-512 and SHA-3
    // instructions (the helper does them).
    for ([_]u32{
        0x4ea2_4c20, // sqshl v0.4s, v1.4s, v2.4s
        0x6e82_8420, // sqrdmlah v0.4s, v1.4s, v2.4s
        0x7f42_f020, // sqrdmlsh h0, h1, v2.h[0]
        0xce62_8020, // sha512h q0, q1, v2.2d
        0xcec0_8020, // sha512su0 v0.2d, v1.2d
        0xce02_0c20, // eor3 v0.16b, v1.16b, v2.16b, v3.16b
        0xce82_2820, // xar v0.2d, v1.2d, v2.2d, #10
    }) |insn| {
        errdefer std.debug.print("0x{x:0>8}\n", .{insn});
        _ = try simd.classify(insn);
        try std.testing.expect(!inlined(insn));
    }
}

/// Whether `emitOp` emits `insn` inline (within `max_inline_bytes`), as valid code.
fn inlined(insn: u32) bool {
    var buf: [4 * max_inline_bytes]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    var t: Probe = .{ .w = &w };
    emitOp(&t, 1, .{ .insn = insn, .a = 0 });
    if (t.helped or w.overflow or w.len > max_inline_bytes) return false;
    validateProbe(w.written()) catch |err| std.debug.panic("0x{x:0>8}: {t}", .{ insn, err });
    return true;
}

/// Validates the code `Probe` emitted for one instruction as the body of a region function
/// (wasm32), with the v128 locals it uses.
pub fn validateProbe(code: []const u8) !void {
    const validate = @import("validate.zig");
    // Locals 4-29: v128, 30-38: i32; then the code, i32.const 0 and end.
    const locals = "\x02\x1a\x7b\x09\x7f";
    var body_buf: [8 * max_inline_bytes]u8 = undefined;
    var w: Writer = .{ .buf = &body_buf };
    w.bytes(locals);
    w.bytes(code);
    w.i32Const(0);
    w.op(.end);
    var buf: [9 * max_inline_bytes]u8 = undefined;
    try validate.module(validate.testModule(&buf, w.written()), false);
}

test "pair, narrowing and replication tables" {
    const evens, const odds = pairs(true, 2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 8, 9, 10, 11, 16, 17, 18, 19, 24, 25, 26, 27 }, &evens);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6, 7, 12, 13, 14, 15, 20, 21, 22, 23, 28, 29, 30, 31 }, &odds);
    const e8, _ = pairs(false, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 4, 6, 16, 18, 20, 22 }, e8[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 4, 5, 8, 9, 12, 13 }, narrowLanes(false, 1)[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 16, 17, 18, 19, 20, 21, 22, 23, 0, 1, 4, 5, 8, 9, 12, 13 }, &narrowLanes(true, 1));
    try std.testing.expectEqual(0x00ff_00ff_00ff_00ff_00ff_00ff_00ff_00ff, replicate(0xff, 16));
}

/// A stand-in for jit/emit.zig's function state: emits inline code into a scratch buffer to
/// find the V registers it reads (`emit.VRegs`), and for the tests.
pub const Probe = struct {
    w: *Writer,
    /// No ops to fuse with (`cryptoInline`): an op on its own reads what the pair would.
    fused: ?ir.Ref = null,
    /// A wasm32 module's, no tables (for `subBytes`).
    layout: emit.Layout = .{ .memory64 = false, .ram = 0, .ram_len = 0, .ram_base = 0, .code_map = 0 },
    /// The V registers read (a bit each).
    reads: u64 = 0,
    /// Whether the helper was called.
    helped: bool = false,

    pub fn push(t: *Probe, _: ir.Ref) void {
        t.w.i64Const(0);
    }

    pub fn result(t: *Probe, _: ir.Ref) void {
        t.w.op(.drop);
    }

    pub fn noResult(_: *Probe, _: ir.Ref) void {}

    pub fn helper(t: *Probe, _: ir.Simd) void {
        t.helped = true;
        t.w.i64Const(0);
    }

    pub fn vlocal(_: *const Probe, i: u32) u32 {
        return 10 + i;
    }

    pub fn ilocal(_: *const Probe, i: u32) u32 {
        return 30 + i;
    }

    pub fn opsOf(_: *const Probe) []const ir.Op {
        return &.{};
    }

    pub fn condition(t: *Probe, _: ir.Ref, _: ir.Cond) void {
        t.w.i64Const(1);
    }

    pub fn getV(t: *Probe, n: u8) void {
        t.reads |= @as(u64, 1) << @intCast(n);
        t.w.local(.local_get, 9);
    }

    pub fn storeV(t: *Probe, _: u8) void {
        op(t.w, .v128_store);
        t.w.byte(4);
        t.w.uleb(0);
    }

    pub fn fpcrSlow(t: *Probe) void {
        t.w.i32Const(0);
    }

    pub fn raise(t: *Probe, _: emit.Flag) void {
        op(t.w, .v128_any_true);
        t.w.op(.drop);
    }

    pub fn ifExact(t: *Probe) void {
        for (0..emit.exact_levels) |_| {
            t.w.i32Const(1);
            t.w.op(.@"if");
            t.w.byte(emit.void_block);
        }
    }

    pub fn ifEnd(t: *Probe) void {
        for (0..emit.exact_levels) |_| t.w.op(.end);
    }
};
