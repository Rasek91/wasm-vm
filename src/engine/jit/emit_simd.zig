//! AdvSIMD instructions that the JIT emits as wasm SIMD (simd128) instead of calling the
//! engine's helper: the integer and bitwise vector instructions that map exactly onto a wasm
//! operation, on V registers in `state.v` (they never live in locals). Everything here leaves
//! FPSR alone (no saturation, no FP), and cpu/a64/simd.zig stays the reference: check mode
//! compares the two.
//!
//! A 64-bit vector (Q = 0) is computed on the whole register and then has its upper half
//! cleared, which is what the architecture does to the destination.

const std = @import("std");
const emit = @import("emit.zig");
const simd = @import("../cpu/a64/simd.zig");
const State = @import("../cpu/state.zig").State;

const Writer = emit.Writer;
const state_v = @offsetOf(State, "v");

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
    i8x16_extract_lane_u = 0x16,
    i16x8_extract_lane_u = 0x19,
    i32x4_extract_lane = 0x1b,
    i64x2_extract_lane = 0x1d,
    i8x16_eq = 0x23,
    i8x16_gt_s = 0x27,
    i8x16_gt_u = 0x28,
    i8x16_ge_s = 0x2b,
    i8x16_ge_u = 0x2c,
    i16x8_eq = 0x2d,
    i16x8_gt_s = 0x31,
    i16x8_gt_u = 0x32,
    i16x8_ge_s = 0x35,
    i16x8_ge_u = 0x36,
    i32x4_eq = 0x37,
    i32x4_gt_s = 0x3b,
    i32x4_gt_u = 0x3c,
    i32x4_ge_s = 0x3f,
    i32x4_ge_u = 0x40,
    v128_not = 0x4d,
    v128_and = 0x4e,
    v128_andnot = 0x4f,
    v128_or = 0x50,
    v128_xor = 0x51,
    v128_bitselect = 0x52,
    i8x16_abs = 0x60,
    i8x16_neg = 0x61,
    i8x16_popcnt = 0x62,
    i8x16_shl = 0x6b,
    i8x16_shr_s = 0x6c,
    i8x16_shr_u = 0x6d,
    i8x16_add = 0x6e,
    i8x16_sub = 0x71,
    i8x16_min_s = 0x76,
    i8x16_min_u = 0x77,
    i8x16_max_s = 0x78,
    i8x16_max_u = 0x79,
    i16x8_abs = 0x80,
    i16x8_neg = 0x81,
    i16x8_shl = 0x8b,
    i16x8_shr_s = 0x8c,
    i16x8_shr_u = 0x8d,
    i16x8_add = 0x8e,
    i16x8_sub = 0x91,
    i16x8_mul = 0x95,
    i16x8_min_s = 0x96,
    i16x8_min_u = 0x97,
    i16x8_max_s = 0x98,
    i16x8_max_u = 0x99,
    i32x4_abs = 0xa0,
    i32x4_neg = 0xa1,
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
    i64x2_abs = 0xc0,
    i64x2_neg = 0xc1,
    i64x2_shl = 0xcb,
    i64x2_shr_s = 0xcc,
    i64x2_shr_u = 0xcd,
    i64x2_add = 0xce,
    i64x2_sub = 0xd1,
    i64x2_eq = 0xd6,
    i64x2_gt_s = 0xd9,
    i64x2_ge_s = 0xdb,
    _,
};

/// By element size (8, 16, 32, 64 bits): null where wasm has no such operation.
const Sized = [4]?Op;

const add: Sized = .{ .i8x16_add, .i16x8_add, .i32x4_add, .i64x2_add };
const sub: Sized = .{ .i8x16_sub, .i16x8_sub, .i32x4_sub, .i64x2_sub };
const mul: Sized = .{ null, .i16x8_mul, .i32x4_mul, null };
const eq: Sized = .{ .i8x16_eq, .i16x8_eq, .i32x4_eq, .i64x2_eq };
const gt_s: Sized = .{ .i8x16_gt_s, .i16x8_gt_s, .i32x4_gt_s, .i64x2_gt_s };
const gt_u: Sized = .{ .i8x16_gt_u, .i16x8_gt_u, .i32x4_gt_u, null };
const ge_s: Sized = .{ .i8x16_ge_s, .i16x8_ge_s, .i32x4_ge_s, .i64x2_ge_s };
const ge_u: Sized = .{ .i8x16_ge_u, .i16x8_ge_u, .i32x4_ge_u, null };
const max_s: Sized = .{ .i8x16_max_s, .i16x8_max_s, .i32x4_max_s, null };
const max_u: Sized = .{ .i8x16_max_u, .i16x8_max_u, .i32x4_max_u, null };
const min_s: Sized = .{ .i8x16_min_s, .i16x8_min_s, .i32x4_min_s, null };
const min_u: Sized = .{ .i8x16_min_u, .i16x8_min_u, .i32x4_min_u, null };
const abs: Sized = .{ .i8x16_abs, .i16x8_abs, .i32x4_abs, .i64x2_abs };
const neg: Sized = .{ .i8x16_neg, .i16x8_neg, .i32x4_neg, .i64x2_neg };
const shl: Sized = .{ .i8x16_shl, .i16x8_shl, .i32x4_shl, .i64x2_shl };
const shr_s: Sized = .{ .i8x16_shr_s, .i16x8_shr_s, .i32x4_shr_s, .i64x2_shr_s };
const shr_u: Sized = .{ .i8x16_shr_u, .i16x8_shr_u, .i32x4_shr_u, .i64x2_shr_u };
const splat: [4]Op = .{ .i8x16_splat, .i16x8_splat, .i32x4_splat, .i64x2_splat };
const extract: [4]Op = .{ .i8x16_extract_lane_u, .i16x8_extract_lane_u, .i32x4_extract_lane, .i64x2_extract_lane };

/// What an inlined instruction computes (into Vd).
const Plan = union(enum) {
    /// op(Vn, Vm)
    binary: struct { op: Op, n: u5, m: u5 },
    /// op(Vn, ~Vm) for ORN, as `binary` but with Vm inverted.
    or_not: struct { n: u5, m: u5 },
    /// bitselect(Va, Vb, Vc): Va where Vc has ones, Vb elsewhere.
    select: struct { a: u5, b: u5, c: u5 },
    /// op(Vn)
    unary: struct { op: Op, n: u5 },
    /// op(Vn, amount) for the shifts by immediate.
    shift: struct { op: Op, n: u5, amount: u32 },
    constant: u128,
    /// Vd | c (ORR immediate) or Vd & c (BIC immediate, c inverted).
    with_constant: struct { op: Op, c: u128 },
    /// Bytes of Vn:Vm (shuffle lane indices 0–31).
    shuffle: struct { n: u5, m: u5, lanes: [16]u8 },
    /// TBL with one table register.
    swizzle: struct { n: u5, m: u5 },
    /// DUP (element): lane `index` of Vn in every lane.
    dup: struct { n: u5, size: u2, index: u32 },
};

/// Emits `insn` as wasm SIMD on the V registers of the state in local `l_state`, if it is one
/// of the instructions done here; returns false (having emitted nothing) otherwise.
pub fn emitInline(w: *Writer, l_state: u32, insn: u32) bool {
    const plan = planOf(insn) orelse return false;
    const q = insn >> 30 & 1 == 1;
    const d: u5 = @truncate(insn);
    w.local(.local_get, l_state);
    switch (plan) {
        .binary => |b| {
            load(w, l_state, b.n);
            load(w, l_state, b.m);
            op(w, b.op);
        },
        .or_not => |b| {
            load(w, l_state, b.n);
            load(w, l_state, b.m);
            op(w, .v128_not);
            op(w, .v128_or);
        },
        .select => |s| {
            load(w, l_state, s.a);
            load(w, l_state, s.b);
            load(w, l_state, s.c);
            op(w, .v128_bitselect);
        },
        .unary => |u| {
            load(w, l_state, u.n);
            op(w, u.op);
        },
        .shift => |s| {
            load(w, l_state, s.n);
            w.i32Const(s.amount);
            op(w, s.op);
        },
        .constant => |c| constant(w, c),
        .with_constant => |c| {
            load(w, l_state, d);
            constant(w, c.c);
            op(w, c.op);
        },
        .shuffle => |s| {
            load(w, l_state, s.n);
            load(w, l_state, s.m);
            op(w, .i8x16_shuffle);
            w.bytes(&s.lanes);
        },
        .swizzle => |s| {
            load(w, l_state, s.n);
            load(w, l_state, s.m);
            op(w, .i8x16_swizzle);
        },
        .dup => |s| {
            load(w, l_state, s.n);
            op(w, extract[s.size]);
            w.byte(@intCast(s.index));
            op(w, splat[s.size]);
        },
    }
    if (!q) {
        constant(w, std.math.maxInt(u64));
        op(w, .v128_and);
    }
    op(w, .v128_store);
    w.byte(4);
    w.uleb(state_v + 16 * @as(u64, d));
    return true;
}

fn op(w: *Writer, o: Op) void {
    w.op(.simd);
    w.uleb(@intFromEnum(o));
}

fn load(w: *Writer, l_state: u32, n: u5) void {
    w.local(.local_get, l_state);
    op(w, .v128_load);
    w.byte(4);
    w.uleb(state_v + 16 * @as(u64, n));
}

fn constant(w: *Writer, c: u128) void {
    op(w, .v128_const);
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, c, .little);
    w.bytes(&bytes);
}

/// How to emit `insn`, or null if it isn't inlined. Only encodings `simd.classify` accepts
/// reach here.
fn planOf(insn: u32) ?Plan {
    // Vector forms only: bit 31 = 0, bit 28 = 0, op0 = x111.
    if (insn >> 31 != 0 or insn >> 25 & 0xf != 0b0111) return null;
    const q = insn >> 30 & 1 == 1;
    const u = insn >> 29 & 1 == 1;
    const size: u2 = @truncate(insn >> 22);
    const n: u5 = @truncate(insn >> 5);
    const m: u5 = @truncate(insn >> 16);
    const d: u5 = @truncate(insn);
    if (insn >> 24 & 1 == 1) {
        if (insn >> 10 & 1 == 0 or insn >> 23 & 1 == 1) return null; // by element
        if (insn >> 19 & 0xf == 0) return modifiedImmediate(insn);
        return shiftImmediate(insn);
    }
    if (insn >> 21 & 1 == 0) {
        if (insn >> 15 & 1 == 1) return null;
        if (insn >> 21 & 7 == 0 and insn >> 10 & 1 == 1) {
            // DUP (element): op = 0, imm4 = 0000.
            if (u or insn >> 11 & 0xf != 0) return null;
            const imm5 = insn >> 16 & 0x1f;
            if (imm5 & 0xf == 0) return null;
            const es: u2 = @intCast(@ctz(imm5));
            return .{ .dup = .{ .n = n, .size = es, .index = imm5 >> (@as(u5, es) + 1) } };
        }
        if (u) {
            if (insn >> 22 & 3 != 0 or insn >> 10 & 1 != 0) return null;
            // EXT: bytes imm4.. of Vn:Vm (of the low halves if Q = 0).
            const imm4 = insn >> 11 & 0xf;
            var lanes: [16]u8 = undefined;
            for (&lanes, 0..) |*l, k| {
                const j: u32 = imm4 + @as(u32, @intCast(k));
                l.* = if (q) @intCast(j) else if (j < 8) @intCast(j) else @intCast(j - 8 + 16);
            }
            return .{ .shuffle = .{ .n = n, .m = m, .lanes = lanes } };
        }
        if (insn >> 10 & 3 == 0 and insn >> 22 & 3 == 0) {
            // TBL with one register (len = 0, op = 0).
            if (insn >> 12 & 0xf != 0) return null;
            return .{ .swizzle = .{ .n = n, .m = m } };
        }
        if (insn >> 10 & 3 == 0b10) return permute(insn, q, size, n, m);
        return null;
    }
    if (insn >> 10 & 1 == 1) {
        // Three same.
        const opcode = insn >> 11 & 0x1f;
        if (opcode == 0b00011) {
            return switch (@as(u3, @intFromBool(u)) << 2 | size) {
                0b000 => .{ .binary = .{ .op = .v128_and, .n = n, .m = m } },
                0b001 => .{ .binary = .{ .op = .v128_andnot, .n = n, .m = m } },
                0b010 => .{ .binary = .{ .op = .v128_or, .n = n, .m = m } },
                0b011 => .{ .or_not = .{ .n = n, .m = m } },
                0b100 => .{ .binary = .{ .op = .v128_xor, .n = n, .m = m } },
                0b101 => .{ .select = .{ .a = n, .b = m, .c = d } }, // BSL
                0b110 => .{ .select = .{ .a = n, .b = d, .c = m } }, // BIT
                0b111 => .{ .select = .{ .a = d, .b = n, .c = m } }, // BIF
            };
        }
        const table: Sized = switch (opcode) {
            0b10000 => if (u) sub else add,
            0b10001 => if (u) eq else return null, // CMEQ (CMTST isn't one wasm op)
            0b00110 => if (u) gt_u else gt_s,
            0b00111 => if (u) ge_u else ge_s,
            0b01100 => if (u) max_u else max_s,
            0b01101 => if (u) min_u else min_s,
            0b10011 => if (u) return null else mul,
            else => return null,
        };
        return .{ .binary = .{ .op = table[size] orelse return null, .n = n, .m = m } };
    }
    if (insn >> 10 & 3 == 0b10 and insn >> 17 & 0x1f == 0b10000) {
        // Two-register miscellaneous.
        const opcode = insn >> 12 & 0x1f;
        const o: Op = switch (@as(u32, @intFromBool(u)) << 5 | opcode) {
            0b0_00101 => if (size == 0) .i8x16_popcnt else return null, // CNT
            0b1_00101 => if (size == 0) .v128_not else return null, // NOT
            0b0_01011 => abs[size] orelse return null,
            0b1_01011 => neg[size] orelse return null,
            else => return null,
        };
        return .{ .unary = .{ .op = o, .n = n } };
    }
    return null;
}

/// UZP1/2, TRN1/2, ZIP1/2 as byte shuffles of Vn:Vm.
fn permute(insn: u32, q: bool, size: u2, n: u5, m: u5) ?Plan {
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
    return .{ .shuffle = .{ .n = n, .m = m, .lanes = lanes } };
}

/// MOVI, MVNI, ORR and BIC (vector, immediate), FMOV (vector, immediate).
fn modifiedImmediate(insn: u32) ?Plan {
    const op_bit = insn >> 29 & 1 == 1;
    const cmode = insn >> 12 & 0xf;
    if (insn >> 11 & 1 == 1) return null;
    const imm8 = (insn >> 16 & 7) << 5 | (insn >> 5 & 0x1f);
    const imm = simd.expandImm(op_bit, cmode, imm8);
    const c = @as(u128, imm) << 64 | imm;
    return switch (cmode) {
        0b0001, 0b0011, 0b0101, 0b0111, 0b1001, 0b1011 => if (op_bit)
            .{ .with_constant = .{ .op = .v128_and, .c = ~c } }
        else
            .{ .with_constant = .{ .op = .v128_or, .c = c } },
        else => .{ .constant = if (op_bit and cmode != 0b1110 and cmode != 0b1111) ~c else c },
    };
}

/// SHL, SSHR, USHR (vector).
fn shiftImmediate(insn: u32) ?Plan {
    const u = insn >> 29 & 1 == 1;
    const immh = insn >> 19 & 0xf;
    const immhb = insn >> 16 & 0x7f;
    const hb: u2 = @intCast(31 - @clz(immh));
    const esize = @as(u32, 8) << hb;
    const n: u5 = @truncate(insn >> 5);
    switch (insn >> 11 & 0x1f) {
        0b01010 => if (!u) return .{ .shift = .{ .op = shl[hb].?, .n = n, .amount = immhb - esize } },
        0b00000 => {
            const right = 2 * esize - immhb;
            if (u) {
                if (right == esize) return .{ .constant = 0 };
                return .{ .shift = .{ .op = shr_u[hb].?, .n = n, .amount = right } };
            }
            return .{ .shift = .{ .op = shr_s[hb].?, .n = n, .amount = @min(right, esize - 1) } };
        },
        else => {},
    }
    return null;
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
    }) |insn| {
        _ = try simd.classify(insn);
        try std.testing.expect(planOf(insn) != null);
    }
    // Not inlined: saturating, FP, and with general-purpose operands.
    for ([_]u32{
        0x6e22_2c20, // uqsub v0.16b, v1.16b, v2.16b
        0x4e22_d420, // fadd v0.4s, v1.4s, v2.4s
        0x4e04_0c20, // dup v0.4s, w1
        0x0e0b_3c20, // umov w0, v1.b[5]
    }) |insn| try std.testing.expect(planOf(insn) == null);
}
