//! The FP and AdvSIMD instructions of ARMv8.0-A, of later versions the rounding doubling
//! multiply-accumulates (FEAT_RDM), the dot products (FEAT_DotProd), the half-precision
//! arithmetic (FEAT_FP16, FEAT_FHM), the complex numbers (FEAT_FCMA) and FJCVTZS (FEAT_JSCVT),
//! and the Cryptographic Extension's (AES, PMULL, SHA-1, SHA-256, SHA-512, SHA-3:
//! cpu/a64/crypto.zig): their decoding and their reference semantics on the vCPU state.
//!
//! The decoder (a64/lower_fp.zig) lowers each instruction to one IR `simd` op that names it by
//! its encoding, plus the general-purpose register reads and writes it needs, and loads and
//! stores. `classify` tells it whether an encoding exists and how it connects to the integer
//! side; `exec` performs it on `State.v`, FPCR and FPSR, and is what the interpreter runs and
//! the JIT calls (unless it inlines the instruction, jit/emit_simd.zig). Both walk the same
//! decode tree, so they can't disagree about which encodings exist.
//!
//! Data movement is little-endian: lane i of a vector is bits [i*esize, (i+1)*esize) of the
//! register. Instructions on 64-bit vectors (Q = 0) and scalars clear the rest of the
//! destination register. FP arithmetic is cpu/fp.zig; it raises FPSR's cumulative flags, and
//! saturating integer instructions raise QC.
//!
//! The load/store multiple and single structure instructions (LD1–LD4, ST1–ST4) are lowered as
//! loads and stores of the registers or of their elements; `exec` does their register part:
//! inserting a loaded element (`aux` = which register of the structure), extracting one to
//! store, or (de)interleaving between the registers and the scratch registers V32–V35 that the
//! loads and stores use.

const std = @import("std");
const state_mod = @import("../state.zig");
const State = state_mod.State;
const fp = @import("../fp.zig");
const crypto = @import("crypto.zig");

pub const Error = error{Undefined};

/// The first of the scratch registers that LD2–LD4 and ST2–ST4 go through.
pub const scratch = 32;

/// How an instruction connects to the general-purpose side.
pub const Io = struct {
    /// What the IR passes in as the operand: a general-purpose register (31 reads as zero), or
    /// NZCV.
    in: Gp = .none,
    /// Where the IR puts the result.
    out: Gp = .none,

    pub const Gp = union(enum) {
        none,
        x: u5,
        nzcv,
        /// Wn is the low half of the result, NZCV the high half.
        w_nzcv: u5,
    };
};

/// Whether `insn` is an FP/AdvSIMD data-processing instruction of the implemented set, and its
/// general-purpose operands.
pub fn classify(insn: u32) Error!Io {
    var c: Ctx = .{ .s = null, .insn = insn };
    try dispatch(&c);
    return c.io;
}

/// Executes the data-processing instruction `insn` (which `classify` accepted), or the register
/// part of a structure load or store (`aux`: the element of the structure), with `a` as the
/// general-purpose operand. Returns the general-purpose result.
pub fn exec(s: *State, insn: u32, aux: u8, a: u64) u64 {
    return execWith(s, insn, aux, a, false);
}

/// `exec` for JIT code: single and double precision arithmetic may use the host's floats
/// where they give the same results and flags (cpu/fp_fast.zig).
pub fn execFast(s: *State, insn: u32, aux: u8, a: u64) u64 {
    return execWith(s, insn, aux, a, true);
}

inline fn execWith(s: *State, insn: u32, aux: u8, a: u64, fast: bool) u64 {
    if (insn >> 22 == 0b1101010100) return statusRegister(s, insn, a);
    var c: Ctx = .{ .s = s, .insn = insn, .aux = aux, .a = a, .env = .{ .fpcr = s.get(.fpcr), .fast = fast } };
    if (isLoadStore(insn)) {
        structure(&c);
    } else {
        dispatch(&c) catch unreachable; // the decoder only lowers what `classify` accepts
    }
    if (c.env.flags != 0) s.set(.fpsr, s.get(.fpsr) | c.env.flags);
    return c.result;
}

/// MRS and MSR of FPCR and FPSR (a64/lower_sys.zig lowers them to `simd` ops).
fn statusRegister(s: *State, insn: u32, a: u64) u64 {
    const is_fpsr = insn >> 5 & 1 == 1;
    const reg: state_mod.Reg = if (is_fpsr) .fpsr else .fpcr;
    if (insn >> 21 & 1 == 1) return s.get(reg);
    s.set(reg, a & @as(u64, if (is_fpsr) fp.fpsr_mask else fp.fpcr_mask));
    return 0;
}

/// The SIMD&FP registers (a bit per register of `State.v`) that `exec` may write for `insn` and
/// `aux`: Vd for data processing, the structure's registers (or the scratch registers) for the
/// register part of a structure load or store, none for FPCR and FPSR. JIT code that keeps V
/// registers in locals reloads these after calling the helper.
pub fn writes(insn: u32, aux: u8) u64 {
    if (insn >> 22 == 0b1101010100) return 0;
    if (isLoadStore(insn)) {
        const st = Structure.of(insn) catch return all_registers;
        if (st.single) return if (st.load) @as(u64, 1) << @intCast((st.rt + aux) % 32) else 0;
        var m: u64 = 0;
        for (0..st.selem) |k| m |= @as(u64, 1) << @intCast(if (st.load) (st.rt + k) % 32 else scratch + k);
        return m;
    }
    return @as(u64, 1) << @intCast(insn & 0x1f);
}

/// Every register of `State.v`.
pub const all_registers: u64 = (1 << (32 + 4)) - 1;

/// The encodings of the FP/AdvSIMD data-processing space (op0 = x111).
pub fn isDataProcessing(insn: u32) bool {
    return insn >> 25 & 7 == 0b111;
}

pub fn isLoadStore(insn: u32) bool {
    return insn >> 25 & 5 == 0b100;
}

const Ctx = struct {
    /// Null while classifying: decode only.
    s: ?*State,
    insn: u32,
    aux: u8 = 0,
    a: u64 = 0,
    env: fp.Env = .{ .fpcr = 0 },
    io: Io = .{},
    result: u64 = 0,

    fn field(c: *const Ctx, comptime hi: u5, comptime lo: u5) u32 {
        return c.insn >> lo & ((@as(u32, 1) << (hi - lo + 1)) - 1);
    }

    fn bit(c: *const Ctx, comptime n: u5) bool {
        return c.insn >> n & 1 != 0;
    }

    fn rd(c: *const Ctx) u5 {
        return @truncate(c.insn);
    }

    fn rn(c: *const Ctx) u5 {
        return @truncate(c.insn >> 5);
    }

    fn rm(c: *const Ctx) u5 {
        return @truncate(c.insn >> 16);
    }

    fn qc(c: *Ctx) void {
        c.env.flags |= fp.qc;
    }
};

// Register and element access.

fn vget(s: *const State, n: u32) u128 {
    return s.v[n];
}

/// Writes the low `bits` bits of `x` to Vn and clears the rest.
fn vset(s: *State, n: u32, x: u128, bits: u32) void {
    s.v[n] = x & mask(bits);
}

fn mask(bits: u32) u128 {
    return if (bits >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(bits)) - 1;
}

fn mask64(bits: u32) u64 {
    return if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

/// Lane `i` of `esize` bits (64 at most), zero-extended. Lanes never straddle the halves, and
/// shifts of the 64-bit halves are wasm instructions, those of a u128 are calls.
fn elem(x: u128, esize: u32, i: u32) u64 {
    std.debug.assert(esize <= 64 and (i + 1) * esize <= 128);
    const bit = i * esize;
    const half: u64 = @truncate(if (bit >= 64) x >> 64 else x);
    return half >> @intCast(bit & 63) & mask64(esize);
}

/// Lane `i` as a signed or unsigned integer.
fn lane(x: u128, esize: u32, i: u32, is_signed: bool) i128 {
    const v = elem(x, esize, i);
    if (is_signed and esize < 128 and v >> @intCast(esize - 1) & 1 != 0) return @as(i128, v) - (@as(i128, 1) << @intCast(esize));
    return v;
}

fn put(x: *u128, esize: u32, i: u32, v: u64) void {
    std.debug.assert(esize <= 64 and (i + 1) * esize <= 128);
    const bit = i * esize;
    const sh: u6 = @intCast(bit & 63);
    const m = mask64(esize) << sh;
    var halves: [2]u64 = .{ @truncate(x.*), @truncate(x.* >> 64) };
    const h = &halves[bit / 64];
    h.* = (h.* & ~m) | (v << sh & m);
    x.* = @as(u128, halves[1]) << 64 | halves[0];
}

fn putInt(x: *u128, esize: u32, i: u32, v: i128) void {
    put(x, esize, i, @truncate(@as(u128, @bitCast(v))));
}

/// Saturates `v` to an `esize`-bit integer, raising QC if it doesn't fit.
fn sat(c: *Ctx, v: i128, esize: u32, is_signed: bool) i128 {
    const lo: i128 = if (is_signed) -(@as(i128, 1) << @intCast(esize - 1)) else 0;
    const hi: i128 = if (is_signed) (@as(i128, 1) << @intCast(esize - 1)) - 1 else (@as(i128, 1) << @intCast(esize)) - 1;
    if (v < lo) {
        c.qc();
        return lo;
    }
    if (v > hi) {
        c.qc();
        return hi;
    }
    return v;
}

/// `v` shifted left by `sh` (or right, rounding down, if negative), with left shifts of 64
/// and more saturating to a value beyond every element size.
fn shiftWide(v: i128, sh: i32) i128 {
    if (sh >= 0) {
        if (v == 0) return 0;
        if (sh >= 64) return if (v < 0) -(@as(i128, 1) << 120) else @as(i128, 1) << 120;
        return v << @intCast(sh);
    }
    return v >> @intCast(@min(-sh, 127));
}

fn esizeOf(size: u32) u32 {
    return @as(u32, 8) << @intCast(size);
}

/// FP lanes: the format of `esize` bits (16, 32 or 64).
fn FpType(comptime esize: u32) type {
    return std.meta.Int(.unsigned, esize);
}

fn undef() Error {
    return error.Undefined;
}

// The decode tree.

fn dispatch(c: *Ctx) Error!void {
    const insn = c.insn;
    if (!isDataProcessing(insn)) return undef();
    if (insn >> 28 & 1 == 1) {
        if (insn >> 30 & 1 == 0) return scalarFp(c);
        if (insn >> 31 == 0) return advsimdScalar(c);
        return undef();
    }
    if (insn >> 31 != 0) return cryptoWide(c); // SHA-512, SHA-3 (and SM3, SM4)
    return advsimdVector(c);
}

fn advsimdVector(c: *Ctx) Error!void {
    const insn = c.insn;
    if (c.bit(24)) {
        if (!c.bit(10)) return vectorIndexed(c, false);
        if (c.bit(23)) return undef();
        if (c.field(22, 19) == 0) return modifiedImmediate(c);
        return shiftImmediate(c, false);
    }
    if (!c.bit(21)) {
        if (c.bit(15)) return if (c.bit(10)) threeSameExtra(c, false) else undef();
        if (c.field(23, 21) == 0 and c.bit(10)) return copy(c);
        if (isThreeSameHalf(c)) return threeSameFp(c, false, true);
        if (c.bit(29)) {
            if (c.field(23, 22) == 0 and !c.bit(10)) return extract(c);
            return undef();
        }
        if (c.field(11, 10) == 0b00 and c.field(23, 22) == 0) return tableLookup(c);
        if (c.field(11, 10) == 0b10) return permute(c);
        return undef();
    }
    if (c.field(11, 10) == 0) return threeDifferent(c, false);
    if (c.bit(10)) return threeSame(c, false);
    if (c.field(11, 10) == 0b10) {
        switch (insn >> 17 & 0x1f) {
            0b10000 => return twoRegMisc(c, false),
            0b11000 => return acrossLanes(c),
            0b10100 => return aes(c),
            0b11100 => if (c.bit(22)) return twoRegMiscFp(c, false, true),
            else => {},
        }
    }
    return undef();
}

/// Whether an encoding with bits 21 and 15 clear is three same of half precision (FEAT_FP16).
fn isThreeSameHalf(c: *const Ctx) bool {
    return c.bit(22) and !c.bit(14) and c.bit(10);
}

fn advsimdScalar(c: *Ctx) Error!void {
    const insn = c.insn;
    if (c.bit(24)) {
        if (!c.bit(10)) return vectorIndexed(c, true);
        if (c.bit(23)) return undef();
        return shiftImmediate(c, true);
    }
    if (!c.bit(21)) {
        if (c.field(23, 21) == 0 and !c.bit(15) and c.bit(10)) return scalarCopy(c);
        if (c.field(23, 22) == 0 and !c.bit(15) and c.field(11, 10) == 0) return shaThree(c);
        if (c.bit(15) and c.bit(10)) return threeSameExtra(c, true);
        if (!c.bit(15) and isThreeSameHalf(c)) return threeSameFp(c, true, true);
        return undef();
    }
    if (c.field(11, 10) == 0) return threeDifferent(c, true);
    if (c.bit(10)) return threeSame(c, true);
    if (c.field(11, 10) == 0b10) {
        switch (insn >> 17 & 0x1f) {
            0b10000 => return twoRegMisc(c, true),
            0b11000 => return scalarPairwise(c),
            0b10100 => return shaTwo(c),
            0b11100 => if (c.bit(22)) return twoRegMiscFp(c, true, true),
            else => {},
        }
    }
    return undef();
}

// Scalar floating point: data processing, conversions, compares, moves.

fn scalarFp(c: *Ctx) Error!void {
    if (c.bit(29)) return undef(); // S
    if (c.bit(24)) return fpDp3(c);
    if (!c.bit(21)) return fpFixed(c);
    if (c.field(15, 10) == 0) return fpInt(c);
    if (c.field(14, 10) == 0b10000) return fpDp1(c);
    if (c.field(13, 10) == 0b1000) return fpCompare(c);
    if (c.field(12, 10) == 0b100) return fpImmediate(c);
    return switch (c.field(11, 10)) {
        0b01 => fpCondCompare(c),
        0b10 => fpDp2(c),
        0b11 => fpCondSelect(c),
        else => undef(),
    };
}

/// The scalar FP type field: 32, 64 or 16 bits (FEAT_FP16).
fn fpType(c: *const Ctx) Error!u32 {
    return switch (c.field(23, 22)) {
        0b00 => 32,
        0b01 => 64,
        0b11 => 16,
        else => undef(),
    };
}

fn fpSize(c: *const Ctx) Error!u32 {
    if (c.bit(31)) return undef(); // M
    return fpType(c);
}

fn fpDp2(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    const opcode = c.field(15, 12);
    if (opcode > 0b1000) return undef();
    const s = c.s orelse return;
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            const x: T = @truncate(vget(s, c.rn()));
            const y: T = @truncate(vget(s, c.rm()));
            const e = &c.env;
            const r: T = switch (opcode) {
                0b0000 => fp.mul(T, x, y, e),
                0b0001 => fp.div(T, x, y, e),
                0b0010 => fp.add(T, x, y, e),
                0b0011 => fp.sub(T, x, y, e),
                0b0100 => fp.max(T, x, y, e),
                0b0101 => fp.min(T, x, y, e),
                0b0110 => fp.maxNum(T, x, y, e),
                0b0111 => fp.minNum(T, x, y, e),
                0b1000 => fp.neg(T, fp.mul(T, x, y, e)),
                else => unreachable,
            };
            vset(s, c.rd(), r, n);
        },
        else => unreachable,
    }
}

fn fpDp3(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    const s = c.s orelse return;
    const o1 = c.bit(21);
    const o0 = c.bit(15);
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            var x: T = @truncate(vget(s, c.rn()));
            const y: T = @truncate(vget(s, c.rm()));
            var addend: T = @truncate(vget(s, c.field(14, 10)));
            if (o1) addend = fp.neg(T, addend);
            if (o0 != o1) x = fp.neg(T, x);
            vset(s, c.rd(), fp.mulAdd(T, addend, x, y, &c.env), n);
        },
        else => unreachable,
    }
}

fn fpDp1(c: *Ctx) Error!void {
    if (c.bit(31)) return undef();
    const opcode = c.field(20, 15);
    const ftype = c.field(23, 22);
    if (opcode >> 2 == 0b0001) {
        // FCVT between half, single and double.
        const opc = opcode & 3;
        if (ftype == 0b10 or opc == 0b10 or opc == ftype) return undef();
        const s = c.s orelse return;
        const x = vget(s, c.rn());
        const mode = c.env.mode();
        const r: u128 = switch (ftype << 2 | opc) {
            0b0001 => fp.convert(u64, u32, @truncate(x), &c.env, mode),
            0b0011 => fp.convert(u16, u32, @truncate(x), &c.env, mode),
            0b0100 => fp.convert(u32, u64, @truncate(x), &c.env, mode),
            0b0111 => fp.convert(u16, u64, @truncate(x), &c.env, mode),
            0b1100 => fp.convert(u32, u16, @truncate(x), &c.env, mode),
            0b1101 => fp.convert(u64, u16, @truncate(x), &c.env, mode),
            else => unreachable,
        };
        vset(s, c.rd(), r, 64);
        return;
    }
    const esize = try fpSize(c);
    switch (opcode) {
        0b000000...0b000011, 0b001000...0b001100, 0b001110, 0b001111 => {},
        else => return undef(),
    }
    const s = c.s orelse return;
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            const x: T = @truncate(vget(s, c.rn()));
            const e = &c.env;
            const r: T = switch (opcode) {
                0b000000 => x,
                0b000001 => fp.abs(T, x),
                0b000010 => fp.neg(T, x),
                0b000011 => fp.sqrt(T, x, e),
                0b001000 => fp.roundInt(T, x, e, .tie_even, false),
                0b001001 => fp.roundInt(T, x, e, .pos_inf, false),
                0b001010 => fp.roundInt(T, x, e, .neg_inf, false),
                0b001011 => fp.roundInt(T, x, e, .zero, false),
                0b001100 => fp.roundInt(T, x, e, .tie_away, false),
                0b001110 => fp.roundInt(T, x, e, e.mode(), true),
                0b001111 => fp.roundInt(T, x, e, e.mode(), false),
                else => unreachable,
            };
            vset(s, c.rd(), r, n);
        },
        else => unreachable,
    }
}

fn fpCompare(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    if (c.field(15, 14) != 0 or c.field(2, 0) != 0) return undef();
    c.io.out = .nzcv;
    const s = c.s orelse return;
    const with_zero = c.bit(3);
    const signal = c.bit(4);
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            const x: T = @truncate(vget(s, c.rn()));
            const y: T = if (with_zero) 0 else @truncate(vget(s, c.rm()));
            c.result = fp.nzcv(fp.compare(T, x, y, signal, &c.env));
        },
        else => unreachable,
    }
}

fn fpCondCompare(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    c.io = .{ .in = .nzcv, .out = .nzcv };
    const s = c.s orelse return;
    const cond: u4 = @truncate(c.field(15, 12));
    if (!holds(c.a, cond)) {
        c.result = @as(u64, c.field(3, 0)) << 28;
        return;
    }
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            c.result = fp.nzcv(fp.compare(T, @truncate(vget(s, c.rn())), @truncate(vget(s, c.rm())), c.bit(4), &c.env));
        },
        else => unreachable,
    }
}

fn fpCondSelect(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    c.io.in = .nzcv;
    const s = c.s orelse return;
    const cond: u4 = @truncate(c.field(15, 12));
    const src = if (holds(c.a, cond)) c.rn() else c.rm();
    vset(s, c.rd(), vget(s, src), esize);
}

/// ConditionHolds() (as ir/interp.zig `holds`).
fn holds(nzcv: u64, cond: u4) bool {
    const n = nzcv >> 31 & 1 != 0;
    const z = nzcv >> 30 & 1 != 0;
    const cf = nzcv >> 29 & 1 != 0;
    const v = nzcv >> 28 & 1 != 0;
    const r = switch (cond >> 1) {
        0 => z,
        1 => cf,
        2 => n,
        3 => v,
        4 => cf and !z,
        5 => n == v,
        6 => !z and n == v,
        7 => true,
        else => unreachable,
    };
    return if (cond & 1 == 1 and cond != 0xf) !r else r;
}

fn fpImmediate(c: *Ctx) Error!void {
    const esize = try fpSize(c);
    if (c.field(9, 5) != 0) return undef();
    const s = c.s orelse return;
    vset(s, c.rd(), fpExpandImm(c.field(20, 13), esize), esize);
}

/// VFPExpandImm: the FP value an 8-bit immediate stands for.
pub fn fpExpandImm(imm8: u32, esize: u32) u64 {
    const sign: u64 = imm8 >> 7;
    const b6: u64 = imm8 >> 6 & 1;
    const low: u64 = imm8 & 0x3f; // imm8<5:0>: exponent low bits and fraction
    return switch (esize) {
        16 => sign << 15 | (b6 ^ 1) << 14 | (if (b6 == 1) @as(u64, 0b11) else 0) << 12 | low << 6,
        32 => sign << 31 | (b6 ^ 1) << 30 | (if (b6 == 1) @as(u64, 0x1f) else 0) << 25 | low << 19,
        64 => sign << 63 | (b6 ^ 1) << 62 | (if (b6 == 1) @as(u64, 0xff) else 0) << 54 | low << 48,
        else => unreachable,
    };
}

/// FCVT{N,P,M,Z,A}{S,U}, SCVTF, UCVTF (scalar, integer), FMOV between general-purpose and FP
/// registers, and FJCVTZS (FEAT_JSCVT).
fn fpInt(c: *Ctx) Error!void {
    const sf = c.bit(31);
    const ftype = c.field(23, 22);
    const rmode = c.field(20, 19);
    const opcode = c.field(18, 16);
    const int_bits: u8 = if (sf) 64 else 32;
    switch (opcode) {
        0b110, 0b111 => {
            // FMOV: W <-> S, X <-> D, X <-> V.D[1], W or X <-> H.
            const kind: enum { h, s, d, top } = switch (@as(u32, @intFromBool(sf)) << 4 | ftype << 2 | rmode) {
                0b0_00_00 => .s,
                0b1_01_00 => .d,
                0b1_10_01 => .top,
                0b0_11_00, 0b1_11_00 => .h,
                0b0_01_11 => return if (opcode == 0b110) toInt32Js(c) else undef(),
                else => return undef(),
            };
            const to_gp = opcode == 0b110;
            if (to_gp) c.io.out = .{ .x = c.rd() } else c.io.in = .{ .x = c.rn() };
            const s = c.s orelse return;
            if (to_gp) {
                const v = vget(s, c.rn());
                c.result = switch (kind) {
                    .h => @as(u16, @truncate(v)),
                    .s => @as(u32, @truncate(v)),
                    .d => @truncate(v),
                    .top => @truncate(v >> 64),
                };
            } else switch (kind) {
                .h => vset(s, c.rd(), c.a, 16),
                .s => vset(s, c.rd(), c.a & 0xffff_ffff, 32),
                .d => vset(s, c.rd(), c.a, 64),
                .top => s.v[c.rd()] = s.v[c.rd()] & mask(64) | @as(u128, c.a) << 64,
            }
            return;
        },
        else => {},
    }
    const esize = try fpType(c);
    const to_int = opcode & 0b110 != 0b010;
    if (opcode >= 0b100 and rmode != 0) return undef(); // FCVTA*: rmode 00 only
    if ((opcode == 0b010 or opcode == 0b011) and rmode != 0) return undef();
    if (to_int) c.io.out = .{ .x = c.rd() } else c.io.in = .{ .x = c.rn() };
    const s = c.s orelse return;
    const unsigned = opcode & 1 == 1;
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            if (to_int) {
                const mode: fp.Rounding = if (opcode >= 0b100) .tie_away else @enumFromInt(rmode);
                c.result = fp.toFixed(T, @truncate(vget(s, c.rn())), 0, unsigned, int_bits, &c.env, mode);
            } else {
                vset(s, c.rd(), fp.fromFixed(T, c.a, !unsigned, int_bits, 0, &c.env, c.env.mode()), n);
            }
        },
        else => unreachable,
    }
}

/// FJCVTZS: NZCV is Z if the conversion was exact, else no flag.
fn toInt32Js(c: *Ctx) Error!void {
    c.io.out = .{ .w_nzcv = c.rd() };
    const s = c.s orelse return;
    const value, const exact = fp.toInt32Js(@truncate(vget(s, c.rn())), &c.env);
    c.result = value | @as(u64, @intFromBool(exact)) << (32 + 30);
}

/// SCVTF, UCVTF, FCVTZS, FCVTZU (scalar, fixed-point).
fn fpFixed(c: *Ctx) Error!void {
    const sf = c.bit(31);
    const esize = try fpType(c);
    const scale = c.field(15, 10);
    if (!sf and scale < 32) return undef();
    const fbits: u8 = @intCast(64 - scale);
    const int_bits: u8 = if (sf) 64 else 32;
    const kind = c.field(20, 16);
    const to_int = switch (kind) {
        0b00010, 0b00011 => false,
        0b11000, 0b11001 => true,
        else => return undef(),
    };
    if (to_int) c.io.out = .{ .x = c.rd() } else c.io.in = .{ .x = c.rn() };
    const s = c.s orelse return;
    const unsigned = kind & 1 == 1;
    switch (esize) {
        inline 16, 32, 64 => |n| {
            const T = FpType(n);
            if (to_int) {
                c.result = fp.toFixed(T, @truncate(vget(s, c.rn())), fbits, unsigned, int_bits, &c.env, .zero);
            } else {
                vset(s, c.rd(), fp.fromFixed(T, c.a, !unsigned, int_bits, fbits, &c.env, c.env.mode()), n);
            }
        },
        else => unreachable,
    }
}

// AdvSIMD.

/// The vector size in bits: 64 or 128 by Q.
fn vsize(c: *const Ctx) u32 {
    return if (c.bit(30)) 128 else 64;
}

/// Integer three same (vector and scalar).
fn threeSame(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(15, 11);
    if (opcode >= 0b11000) return threeSameFp(c, scalar, false);
    const q = c.bit(30);
    const esize = esizeOf(size);
    if (scalar) {
        switch (opcode) {
            0b00001, 0b00101, 0b01001, 0b01011 => {}, // SQADD, SQSUB, SQSHL, SQRSHL (any size)
            0b00110, 0b00111, 0b01000, 0b01010, 0b10000, 0b10001 => if (size != 3) return undef(),
            0b10110 => if (size != 1 and size != 2) return undef(), // SQDMULH, SQRDMULH
            else => return undef(),
        }
    } else switch (opcode) {
        0b00011 => {}, // logical: size is part of the opcode
        0b00000, 0b00010, 0b00100, 0b01100, 0b01101, 0b01110, 0b01111, 0b10010, 0b10100, 0b10101 => if (size == 3) return undef(),
        0b10011 => if (if (u) size != 0 else size == 3) return undef(), // PMUL, MUL
        0b10110 => if (size != 1 and size != 2) return undef(),
        0b10111 => if (u or (size == 3 and !q)) return undef(), // ADDP
        else => if (size == 3 and !q) return undef(),
    }
    const s = c.s orelse return;
    const bits: u32 = if (scalar) esize else vsize(c);
    const x = vget(s, c.rn());
    const y = vget(s, c.rm());
    const d = vget(s, c.rd());
    if (opcode == 0b00011) {
        const r = switch (@as(u32, @intFromBool(u)) << 2 | size) {
            0b000 => x & y,
            0b001 => x & ~y,
            0b010 => x | y,
            0b011 => x | ~y,
            0b100 => x ^ y,
            0b101 => (d & x) | (~d & y), // BSL
            0b110 => (d & ~y) | (x & y), // BIT
            0b111 => (d & y) | (x & ~y), // BIF
            else => unreachable,
        };
        return vset(s, c.rd(), r, bits);
    }
    var r: u128 = 0;
    const n = bits / esize;
    if (opcode == 0b10100 or opcode == 0b10101 or opcode == 0b10111) {
        // Pairwise: the pairs of Vn, then those of Vm.
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            const src = if (i < n / 2) x else y;
            const j = 2 * (i % (n / 2));
            const p = lane(src, esize, j, !u);
            const q2 = lane(src, esize, j + 1, !u);
            const v: i128 = switch (opcode) {
                0b10100 => @max(p, q2),
                0b10101 => @min(p, q2),
                else => p + q2,
            };
            putInt(&r, esize, i, v);
        }
        return vset(s, c.rd(), r, bits);
    }
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const sgn = !u;
        const a = lane(x, esize, i, sgn);
        const b = lane(y, esize, i, sgn);
        const v: i128 = switch (opcode) {
            0b00000 => (a + b) >> 1,
            0b00001 => sat(c, a + b, esize, sgn),
            0b00010 => (a + b + 1) >> 1,
            0b00100 => (a - b) >> 1,
            0b00101 => sat(c, a - b, esize, sgn),
            0b00110 => if (a > b) -1 else 0,
            0b00111 => if (a >= b) -1 else 0,
            0b01000, 0b01001, 0b01010, 0b01011 => blk: {
                const sh: i32 = @as(i8, @bitCast(@as(u8, @truncate(elem(y, esize, i)))));
                const rounding = opcode & 2 != 0;
                const round_const: i128 = if (rounding and sh < 0) @as(i128, 1) << @intCast(@min(-sh - 1, 126)) else 0;
                const shifted = shiftWide(a + round_const, sh);
                break :blk if (opcode & 1 != 0) sat(c, shifted, esize, sgn) else shifted;
            },
            0b01100 => @max(a, b),
            0b01101 => @min(a, b),
            0b01110 => @intCast(@abs(a - b)),
            0b01111 => lane(d, esize, i, sgn) + @as(i128, @intCast(@abs(a - b))),
            0b10000 => if (u) a - b else a + b,
            0b10001 => if (u) (if (a == b) @as(i128, -1) else 0) else if (elem(x, esize, i) & elem(y, esize, i) != 0) @as(i128, -1) else 0,
            0b10010 => blk: {
                const acc = lane(d, esize, i, false);
                break :blk if (u) acc - a * b else acc + a * b;
            },
            0b10011 => if (u) polyMul(elem(x, 8, i), elem(y, 8, i)) & 0xff else a * b,
            0b10110 => blk: {
                // SQDMULH, SQRDMULH: signed lanes.
                const sa = lane(x, esize, i, true);
                const sb = lane(y, esize, i, true);
                const round_const: i128 = if (u) @as(i128, 1) << @intCast(esize - 1) else 0;
                break :blk sat(c, (2 * sa * sb + round_const) >> @intCast(esize), esize, true);
            },
            else => unreachable,
        };
        putInt(&r, esize, i, v);
    }
    vset(s, c.rd(), r, bits);
}

/// Three same extra: SQRDMLAH, SQRDMLSH (FEAT_RDM), SDOT, UDOT (FEAT_DotProd), FCMLA, FCADD
/// (FEAT_FCMA). (USDOT and the matrix products are not implemented.)
fn threeSameExtra(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(14, 11);
    switch (opcode) {
        0b0000, 0b0001 => if (!u or size == 0 or size == 3) return undef(),
        0b0010 => if (scalar or size != 2) return undef(),
        0b1000...0b1011, 0b1100, 0b1110 => {
            if (scalar or !u or size == 0 or (size == 3 and !c.bit(30))) return undef();
            return complex(c, esizeOf(size), c.rm(), null);
        },
        else => return undef(),
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const y = vget(s, c.rm());
    const d = vget(s, c.rd());
    const esize = esizeOf(size);
    const bits: u32 = if (scalar) esize else vsize(c);
    var r: u128 = 0;
    for (0..bits / esize) |k| {
        const i: u32 = @intCast(k);
        const v = if (opcode == 0b0010)
            dot(d, x, i, elem(y, 32, i), !u)
        else
            roundingMulAcc(c, lane(d, esize, i, true), lane(x, esize, i, true), lane(y, esize, i, true), esize, opcode == 0b0001);
        putInt(&r, esize, i, v);
    }
    vset(s, c.rd(), r, bits);
}

/// SQRDMLAH (SQRDMLSH with `sub`) of one lane: the high half of the accumulator above the
/// doubled product, rounded, and saturated once at the end.
fn roundingMulAcc(c: *Ctx, acc: i128, a: i128, b: i128, esize: u32, sub: bool) i128 {
    const product = 2 * a * b;
    const round_const = @as(i128, 1) << @intCast(esize - 1);
    const sum = (acc << @intCast(esize)) + (if (sub) -product else product) + round_const;
    return sat(c, sum >> @intCast(esize), esize, true);
}

/// SDOT, UDOT: the 32-bit lane `i` of the accumulator plus the products of the four bytes of
/// that lane of `x` with those of `group` (modulo 2^32).
fn dot(acc: u128, x: u128, i: u32, group: u64, is_signed: bool) i128 {
    var v = lane(acc, 32, i, false);
    for (0..4) |k| {
        const j: u32 = @intCast(k);
        v += lane(x, 8, 4 * i + j, is_signed) * lane(group, 8, j, is_signed);
    }
    return v;
}

/// FCMLA, with every pair of lanes of Vm or the pair `index` of Vrm for all, and FCADD: the
/// lanes are pairs of a real (even) and an imaginary part.
fn complex(c: *Ctx, esize: u32, rm: u32, index: ?u32) Error!void {
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const y = vget(s, rm);
    const d = vget(s, c.rd());
    const bits = vsize(c);
    const e = &c.env;
    var r: u128 = 0;
    switch (esize) {
        inline 16, 32, 64 => |w| {
            const T = FpType(w);
            for (0..bits / w / 2) |k| {
                const re: u32 = @intCast(2 * k);
                const im = re + 1;
                const j = 2 * (index orelse @as(u32, @intCast(k)));
                const y_re: T = @truncate(elem(y, w, j));
                const y_im: T = @truncate(elem(y, w, j + 1));
                if (index == null and c.bit(14) and c.bit(13)) {
                    // FCADD: Vn plus Vm rotated by 90 or (bit 12) 270 degrees.
                    const a = if (c.bit(12)) y_im else fp.neg(T, y_im);
                    const b = if (c.bit(12)) fp.neg(T, y_re) else y_re;
                    put(&r, w, re, fp.add(T, @truncate(elem(x, w, re)), a, e));
                    put(&r, w, im, fp.add(T, @truncate(elem(x, w, im)), b, e));
                    continue;
                }
                // FCMLA: the real or (rotated by 90 or 270 degrees) the imaginary part of Vn
                // times Vm, rotated.
                const rot = if (index == null) c.field(12, 11) else c.field(14, 13);
                const f: T = @truncate(elem(x, w, if (rot & 1 == 0) re else im));
                const a, const b = switch (@as(u2, @intCast(rot))) {
                    0 => .{ y_re, y_im },
                    1 => .{ fp.neg(T, y_im), y_re },
                    2 => .{ fp.neg(T, y_re), fp.neg(T, y_im) },
                    3 => .{ y_im, fp.neg(T, y_re) },
                };
                put(&r, w, re, fp.mulAdd(T, @truncate(elem(d, w, re)), f, a, e));
                put(&r, w, im, fp.mulAdd(T, @truncate(elem(d, w, im)), f, b, e));
            }
        },
        else => unreachable,
    }
    vset(s, c.rd(), r, bits);
}

/// FMLAL, FMLSL and (with `upper`) FMLAL2, FMLSL2 (FEAT_FHM): products of the lower or upper
/// halves' half precision lanes (or of the element `index` of Vrm) onto single precision ones.
fn mulAddLong(c: *Ctx, negate: bool, upper: bool, rm: u32, index: ?u32) Error!void {
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const y = vget(s, rm);
    const d = vget(s, c.rd());
    const n = vsize(c) / 32;
    var r: u128 = 0;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const j = if (upper) n + i else i;
        const a: u16 = @truncate(elem(x, 16, j));
        const b: u16 = @truncate(elem(y, 16, index orelse j));
        put(&r, 32, i, fp.mulAddLong(@truncate(elem(d, 32, i)), if (negate) fp.neg(u16, a) else a, b, &c.env));
    }
    vset(s, c.rd(), r, vsize(c));
}

/// Carry-less multiplication of two bytes (PMUL, PMULL).
fn polyMul(a: u64, b: u64) u64 {
    var r: u64 = 0;
    for (0..8) |k| {
        if (b >> @intCast(k) & 1 != 0) r ^= a << @intCast(k);
    }
    return r;
}

/// FP three same (vector and scalar), of single and double or of `half` precision, whose
/// encodings are apart, with the same opcodes.
fn threeSameFp(c: *Ctx, scalar: bool, half: bool) Error!void {
    const u = c.bit(29);
    const a_bit = c.bit(23);
    const sz = c.bit(22) and !half;
    const opcode = c.field(13, 11) | 0b11000;
    const key = @as(u32, @intFromBool(u)) << 6 | @as(u32, @intFromBool(a_bit)) << 5 | opcode;
    if (!half and !scalar and !sz) switch (key) {
        0b0_0_11101, 0b0_1_11101, 0b1_0_11001, 0b1_1_11001 => return mulAddLong(c, a_bit, u, c.rm(), null),
        else => {},
    };
    const Op = enum { maxnm, fmla, add, mulx, cmeq, max, recps, minnm, fmls, sub, min, rsqrts, maxnmp, addp, mul, cmge, acge, maxp, div, minnmp, abd, cmgt, acgt, minp };
    const op: Op = switch (key) {
        0b0_0_11000 => .maxnm,
        0b0_0_11001 => .fmla,
        0b0_0_11010 => .add,
        0b0_0_11011 => .mulx,
        0b0_0_11100 => .cmeq,
        0b0_0_11110 => .max,
        0b0_0_11111 => .recps,
        0b0_1_11000 => .minnm,
        0b0_1_11001 => .fmls,
        0b0_1_11010 => .sub,
        0b0_1_11110 => .min,
        0b0_1_11111 => .rsqrts,
        0b1_0_11000 => .maxnmp,
        0b1_0_11010 => .addp,
        0b1_0_11011 => .mul,
        0b1_0_11100 => .cmge,
        0b1_0_11101 => .acge,
        0b1_0_11110 => .maxp,
        0b1_0_11111 => .div,
        0b1_1_11000 => .minnmp,
        0b1_1_11010 => .abd,
        0b1_1_11100 => .cmgt,
        0b1_1_11101 => .acgt,
        0b1_1_11110 => .minp,
        else => return undef(),
    };
    if (scalar) switch (op) {
        .mulx, .cmeq, .recps, .rsqrts, .cmge, .acge, .abd, .cmgt, .acgt => {},
        else => return undef(),
    } else if (sz and !c.bit(30)) return undef();
    const s = c.s orelse return;
    const esize: u32 = if (half) 16 else if (sz) 64 else 32;
    const bits: u32 = if (scalar) esize else vsize(c);
    const n = bits / esize;
    const x = vget(s, c.rn());
    const y = vget(s, c.rm());
    const d = vget(s, c.rd());
    var r: u128 = 0;
    switch (esize) {
        inline 16, 32, 64 => |w| {
            const T = FpType(w);
            const e = &c.env;
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                var a: T = @truncate(elem(x, w, i));
                var b: T = @truncate(elem(y, w, i));
                switch (op) {
                    .maxnmp, .addp, .maxp, .minnmp, .minp => {
                        const src = if (i < n / 2) x else y;
                        const j = 2 * (i % (n / 2));
                        a = @truncate(elem(src, w, j));
                        b = @truncate(elem(src, w, j + 1));
                    },
                    else => {},
                }
                const acc: T = @truncate(elem(d, w, i));
                const ones: T = std.math.maxInt(T);
                const v: T = switch (op) {
                    .maxnm, .maxnmp => fp.maxNum(T, a, b, e),
                    .minnm, .minnmp => fp.minNum(T, a, b, e),
                    .fmla => fp.mulAdd(T, acc, a, b, e),
                    .fmls => fp.mulAdd(T, acc, fp.neg(T, a), b, e),
                    .add, .addp => fp.add(T, a, b, e),
                    .sub => fp.sub(T, a, b, e),
                    .mulx => fp.mulx(T, a, b, e),
                    .mul => fp.mul(T, a, b, e),
                    .div => fp.div(T, a, b, e),
                    .max, .maxp => fp.max(T, a, b, e),
                    .min, .minp => fp.min(T, a, b, e),
                    .recps => fp.recipStep(T, a, b, e),
                    .rsqrts => fp.rsqrtStep(T, a, b, e),
                    .abd => fp.abs(T, fp.sub(T, a, b, e)),
                    .cmeq => if (fp.compareEq(T, a, b, e)) ones else 0,
                    .cmge => if (fp.compareGe(T, a, b, e)) ones else 0,
                    .cmgt => if (fp.compareGt(T, a, b, e)) ones else 0,
                    .acge => if (fp.compareGe(T, fp.abs(T, a), fp.abs(T, b), e)) ones else 0,
                    .acgt => if (fp.compareGt(T, fp.abs(T, a), fp.abs(T, b), e)) ones else 0,
                };
                put(&r, w, i, v);
            }
        },
        else => unreachable,
    }
    vset(s, c.rd(), r, bits);
}

/// Three different: long, wide and narrowing forms (vector), and the scalar SQDMULL family.
fn threeDifferent(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(15, 12);
    const q = c.bit(30);
    if (opcode == 0b1110) {
        // PMULL: 8 bits, and 64 bits (FEAT_PMULL).
        if (u or scalar or size == 1 or size == 2) return undef();
        if (size == 3) {
            const s = c.s orelse return;
            const part: u7 = if (q) 64 else 0;
            return vset(s, c.rd(), crypto.clmul64(@truncate(vget(s, c.rn()) >> part), @truncate(vget(s, c.rm()) >> part)), 128);
        }
    } else {
        if (size == 3) return undef();
        switch (opcode) {
            0b1001, 0b1011, 0b1101 => if (u or size == 0) return undef(), // SQDMLAL, SQDMLSL, SQDMULL
            0b1111 => return undef(),
            else => if (scalar) return undef(),
        }
    }
    const s = c.s orelse return;
    const esize = esizeOf(size);
    const x = vget(s, c.rn());
    const y = vget(s, c.rm());
    const d = vget(s, c.rd());
    // The "2" forms use the upper halves of the narrow operands (and write the upper half of
    // a narrow result).
    const part: u32 = if (q and !scalar) 1 else 0;
    const n: u32 = if (scalar) 1 else 64 / esize;
    const sgn = !u;
    const wide = 2 * esize;
    if (opcode == 0b0100 or opcode == 0b0110) {
        // ADDHN, RADDHN, SUBHN, RSUBHN: high halves of the wide sums into narrow lanes.
        var r: u128 = if (part == 1) d & mask(64) else 0;
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            const a = lane(x, wide, i, false);
            const b = lane(y, wide, i, false);
            var v = if (opcode == 0b0100) a + b else a - b;
            if (u) v += @as(i128, 1) << @intCast(esize - 1);
            putInt(&r, esize, part * n + i, v >> @intCast(esize));
        }
        return vset(s, c.rd(), r, 128);
    }
    var r: u128 = 0;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const wide_a = opcode == 0b0001 or opcode == 0b0011; // ADDW, SUBW: Vn is wide
        const a = if (wide_a) lane(x, wide, i, sgn) else lane(x, esize, part * n + i, sgn);
        const b = lane(y, esize, part * n + i, sgn);
        const acc = lane(d, wide, i, false);
        const v: i128 = switch (opcode) {
            0b0000, 0b0001 => a + b,
            0b0010, 0b0011 => a - b,
            0b0101 => acc + @as(i128, @intCast(@abs(a - b))),
            0b0111 => @intCast(@abs(a - b)),
            0b1000 => acc + a * b,
            0b1010 => acc - a * b,
            0b1100 => a * b,
            0b1001, 0b1011, 0b1101 => blk: {
                const product = sat(c, 2 * a * b, wide, true);
                const acc_s = lane(d, wide, i, true);
                break :blk switch (opcode) {
                    0b1001 => sat(c, acc_s + product, wide, true),
                    0b1011 => sat(c, acc_s - product, wide, true),
                    else => product,
                };
            },
            0b1110 => polyMul(elem(x, 8, part * n + i), elem(y, 8, part * n + i)),
            else => unreachable,
        };
        putInt(&r, wide, i, v);
    }
    vset(s, c.rd(), r, if (scalar) wide else 128);
}

// The Cryptographic Extension (cpu/a64/crypto.zig).

/// AESE, AESD, AESMC, AESIMC.
fn aes(c: *Ctx) Error!void {
    if (c.insn & 0xfffe_0c00 != 0x4e28_0800) return undef();
    const opcode = c.field(16, 12);
    if (opcode < 0b00100 or opcode > 0b00111) return undef();
    const s = c.s orelse return;
    const d = vget(s, c.rd());
    const n = vget(s, c.rn());
    vset(s, c.rd(), switch (opcode) {
        0b00100 => crypto.aese(d, n),
        0b00101 => crypto.aesd(d, n),
        0b00110 => crypto.aesmc(n),
        else => crypto.aesimc(n),
    }, 128);
}

/// SHA1C, SHA1P, SHA1M, SHA1SU0, SHA256H, SHA256H2, SHA256SU1 (three-register SHA).
fn shaThree(c: *Ctx) Error!void {
    if (c.insn >> 24 != 0x5e) return undef();
    const opcode = c.field(14, 12);
    if (opcode == 0b111) return undef();
    const s = c.s orelse return;
    const d = vget(s, c.rd());
    const n = vget(s, c.rn());
    const m = vget(s, c.rm());
    vset(s, c.rd(), switch (opcode) {
        0b000 => crypto.sha1Hash(.c, d, @truncate(n), m),
        0b001 => crypto.sha1Hash(.p, d, @truncate(n), m),
        0b010 => crypto.sha1Hash(.m, d, @truncate(n), m),
        0b011 => crypto.sha1su0(d, n, m),
        0b100 => crypto.sha256Hash(d, n, m, true),
        0b101 => crypto.sha256Hash(n, d, m, false),
        else => crypto.sha256su1(d, n, m),
    }, 128);
}

/// SHA1H, SHA1SU1, SHA256SU0 (two-register SHA).
fn shaTwo(c: *Ctx) Error!void {
    if (c.insn & 0xfffe_0c00 != 0x5e28_0800) return undef();
    const opcode = c.field(16, 12);
    if (opcode > 0b00010) return undef();
    const s = c.s orelse return;
    const d = vget(s, c.rd());
    const n = vget(s, c.rn());
    vset(s, c.rd(), switch (opcode) {
        0b00000 => crypto.sha1h(n),
        0b00001 => crypto.sha1su1(d, n),
        else => crypto.sha256su0(d, n),
    }, 128);
}

/// SHA512H, SHA512H2, SHA512SU0, SHA512SU1, EOR3, RAX1, XAR, BCAX (bits 31:24 = 0xce).
fn cryptoWide(c: *Ctx) Error!void {
    const insn = c.insn;
    if (insn >> 24 != 0xce) return undef();
    const Kind = enum { sha512h, sha512h2, sha512su1, rax1, sha512su0, eor3, bcax, xar };
    const kind: Kind = if (insn & 0xffe0_f000 == 0xce60_8000)
        @enumFromInt(c.field(11, 10)) // SHA512H, SHA512H2, SHA512SU1, RAX1
    else if (insn & 0xffff_fc00 == 0xcec0_8000)
        .sha512su0
    else if (insn & 0xffe0_8000 == 0xce00_0000)
        .eor3
    else if (insn & 0xffe0_8000 == 0xce20_0000)
        .bcax
    else if (insn & 0xffe0_0000 == 0xce80_0000)
        .xar
    else
        return undef();
    const s = c.s orelse return;
    const d = vget(s, c.rd());
    const n = vget(s, c.rn());
    const m = vget(s, c.rm());
    const a = vget(s, c.field(14, 10));
    vset(s, c.rd(), switch (kind) {
        .sha512h => crypto.sha512h(d, n, m),
        .sha512h2 => crypto.sha512h2(d, n, m),
        .sha512su1 => crypto.sha512su1(d, n, m),
        .rax1 => crypto.rax1(n, m),
        .sha512su0 => crypto.sha512su0(d, n),
        .eor3 => n ^ m ^ a,
        .bcax => n ^ (m & ~a),
        .xar => crypto.xar(n, m, @truncate(c.field(15, 10))),
    }, 128);
}

/// Two-register miscellaneous (vector and scalar).
fn twoRegMisc(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(16, 12);
    const q = c.bit(30);
    if (opcode >= 0b01100 and (opcode != 0b10010 and opcode != 0b10011 and opcode != 0b10100) and
        (opcode >= 0b10110 or size >= 2))
    {
        return twoRegMiscFp(c, scalar, false);
    }
    const Op = enum { rev64, rev16, rev32, addlp, adalp, suqadd, usqadd, cls, clz, cnt, not, rbit, sqabs, sqneg, cmgt0, cmeq0, cmlt0, cmge0, cmle0, abs, neg, xtn, sqxtn, uqxtn, sqxtun, shll };
    const op: Op = switch (@as(u32, @intFromBool(u)) << 5 | opcode) {
        0b0_00000 => .rev64,
        0b0_00001 => .rev16,
        0b1_00000 => .rev32,
        0b0_00010, 0b1_00010 => .addlp,
        0b0_00110, 0b1_00110 => .adalp,
        0b0_00011 => .suqadd,
        0b1_00011 => .usqadd,
        0b0_00100 => .cls,
        0b1_00100 => .clz,
        0b0_00101 => .cnt,
        0b1_00101 => if (size == 0) .not else .rbit,
        0b0_00111 => .sqabs,
        0b1_00111 => .sqneg,
        0b0_01000 => .cmgt0,
        0b0_01001 => .cmeq0,
        0b0_01010 => .cmlt0,
        0b1_01000 => .cmge0,
        0b1_01001 => .cmle0,
        0b0_01011 => .abs,
        0b1_01011 => .neg,
        0b0_10010 => .xtn,
        0b0_10100 => .sqxtn,
        0b1_10100 => .uqxtn,
        0b1_10010 => .sqxtun,
        0b1_10011 => .shll,
        else => return undef(),
    };
    if (scalar) switch (op) {
        .suqadd, .usqadd, .sqabs, .sqneg => {},
        .sqxtn, .uqxtn, .sqxtun => if (size == 3) return undef(),
        .cmgt0, .cmeq0, .cmlt0, .cmge0, .cmle0, .abs, .neg => if (size != 3) return undef(),
        else => return undef(),
    } else switch (op) {
        .rev64 => if (size == 3) return undef(),
        .rev16, .cnt => if (size != 0) return undef(),
        .rev32 => if (size >= 2) return undef(),
        .not, .rbit => if (size >= 2) return undef(),
        .cls, .clz, .addlp, .adalp => if (size == 3) return undef(),
        .xtn, .sqxtn, .uqxtn, .sqxtun, .shll => if (size == 3) return undef(),
        else => if (size == 3 and !q) return undef(),
    }
    const s = c.s orelse return;
    const esize = esizeOf(size);
    const bits: u32 = if (scalar) esize else vsize(c);
    const n = bits / esize;
    const x = vget(s, c.rn());
    const d = vget(s, c.rd());
    const sgn = !u;
    var r: u128 = 0;
    switch (op) {
        .rev64, .rev32, .rev16 => {
            const container: u32 = switch (op) {
                .rev64 => 64,
                .rev32 => 32,
                else => 16,
            };
            const per = container / esize;
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                const base = i - i % per;
                put(&r, esize, i, elem(x, esize, base + (per - 1 - i % per)));
            }
            return vset(s, c.rd(), r, bits);
        },
        .addlp, .adalp => {
            for (0..n / 2) |k| {
                const i: u32 = @intCast(k);
                var v = lane(x, esize, 2 * i, sgn) + lane(x, esize, 2 * i + 1, sgn);
                if (op == .adalp) v += lane(d, 2 * esize, i, false);
                putInt(&r, 2 * esize, i, v);
            }
            return vset(s, c.rd(), r, bits);
        },
        .not => return vset(s, c.rd(), ~x, bits),
        .xtn, .sqxtn, .uqxtn, .sqxtun => {
            // Narrow 2*esize lanes into the lower (or with Q, upper) half.
            const count: u32 = if (scalar) 1 else 64 / esize;
            const part: u32 = if (q and !scalar) 1 else 0;
            r = if (part == 1) d & mask(64) else 0;
            for (0..count) |k| {
                const i: u32 = @intCast(k);
                const v = lane(x, 2 * esize, i, op == .sqxtn or op == .sqxtun);
                const nv = switch (op) {
                    .xtn => v,
                    .sqxtn => sat(c, v, esize, true),
                    .uqxtn => sat(c, v, esize, false),
                    .sqxtun => sat(c, v, esize, false),
                    else => unreachable,
                };
                putInt(&r, esize, part * count + i, nv);
            }
            return vset(s, c.rd(), r, if (scalar) esize else 128);
        },
        .shll => {
            const part: u32 = if (q) 1 else 0;
            const count = 64 / esize;
            for (0..count) |k| {
                const i: u32 = @intCast(k);
                put(&r, 2 * esize, i, elem(x, esize, part * count + i) << @intCast(esize));
            }
            return vset(s, c.rd(), r, 128);
        },
        else => {},
    }
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const a = lane(x, esize, i, true);
        const ua = elem(x, esize, i);
        const v: i128 = switch (op) {
            .cls => @as(i128, @clz((ua ^ ua >> 1) & mask64(esize - 1))) + esize - 65,
            .clz => @clz(ua << @intCast(64 - esize)) - (if (ua == 0) @as(i128, 64 - esize) else 0),
            .cnt => @popCount(ua),
            .rbit => @bitReverse(@as(u8, @truncate(ua))),
            .sqabs => sat(c, @intCast(@abs(a)), esize, true),
            .sqneg => sat(c, -a, esize, true),
            .abs => @intCast(@abs(a)),
            .neg => -a,
            .cmgt0 => if (a > 0) -1 else 0,
            .cmeq0 => if (a == 0) -1 else 0,
            .cmlt0 => if (a < 0) -1 else 0,
            .cmge0 => if (a >= 0) -1 else 0,
            .cmle0 => if (a <= 0) -1 else 0,
            .suqadd => sat(c, lane(d, esize, i, true) + @as(i128, ua), esize, true),
            .usqadd => sat(c, @as(i128, elem(d, esize, i)) + a, esize, false),
            else => unreachable,
        };
        putInt(&r, esize, i, v);
    }
    vset(s, c.rd(), r, bits);
}

/// FP two-register miscellaneous (vector and scalar), of single and double or of `half`
/// precision, whose encodings are apart, with the same opcodes.
fn twoRegMiscFp(c: *Ctx, scalar: bool, half: bool) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const sz = size & 1 == 1 and !half;
    const opcode = c.field(16, 12);
    const q = c.bit(30);
    const Op = enum { cvtn, cvtl, cvtxn, rintn, rintm, rintp, rintz, rinta, rintx, rinti, cvtns, cvtms, cvtas, cvtps, cvtzs, cvtnu, cvtmu, cvtau, cvtpu, cvtzu, scvtf, ucvtf, cmgt0, cmeq0, cmlt0, cmge0, cmle0, fabs, fneg, urecpe, ursqrte, recpe, rsqrte, recpx, sqrt };
    const op: Op = switch (@as(u32, @intFromBool(u)) << 6 | (size >> 1) << 5 | opcode) {
        0b0_0_10110 => .cvtn,
        0b0_0_10111 => .cvtl,
        0b1_0_10110 => .cvtxn,
        0b0_0_11000 => .rintn,
        0b0_0_11001 => .rintm,
        0b0_0_11010 => .cvtns,
        0b0_0_11011 => .cvtms,
        0b0_0_11100 => .cvtas,
        0b0_0_11101 => .scvtf,
        0b0_1_01100 => .cmgt0,
        0b0_1_01101 => .cmeq0,
        0b0_1_01110 => .cmlt0,
        0b0_1_01111 => .fabs,
        0b0_1_11000 => .rintp,
        0b0_1_11001 => .rintz,
        0b0_1_11010 => .cvtps,
        0b0_1_11011 => .cvtzs,
        0b0_1_11100 => .urecpe,
        0b0_1_11101 => .recpe,
        0b0_1_11111 => .recpx,
        0b1_0_11000 => .rinta,
        0b1_0_11001 => .rintx,
        0b1_0_11010 => .cvtnu,
        0b1_0_11011 => .cvtmu,
        0b1_0_11100 => .cvtau,
        0b1_0_11101 => .ucvtf,
        0b1_1_01100 => .cmge0,
        0b1_1_01101 => .cmle0,
        0b1_1_01111 => .fneg,
        0b1_1_11001 => .rinti,
        0b1_1_11010 => .cvtpu,
        0b1_1_11011 => .cvtzu,
        0b1_1_11100 => .ursqrte,
        0b1_1_11101 => .rsqrte,
        0b1_1_11111 => .sqrt,
        else => return undef(),
    };
    if (half) switch (op) {
        .cvtn, .cvtl, .cvtxn, .urecpe, .ursqrte => return undef(),
        else => {},
    };
    if (scalar) switch (op) {
        .cvtn, .cvtl, .rintn, .rintm, .rintp, .rintz, .rinta, .rintx, .rinti, .fabs, .fneg, .urecpe, .ursqrte, .sqrt => return undef(),
        .cvtxn => if (!sz) return undef(),
        else => {},
    } else switch (op) {
        .recpx => return undef(),
        .cvtn, .cvtl => {},
        .cvtxn => if (!sz) return undef(),
        .urecpe, .ursqrte => if (sz) return undef(),
        else => if (sz and !q) return undef(),
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const d = vget(s, c.rd());
    const e = &c.env;
    switch (op) {
        .cvtn, .cvtxn => {
            // Narrow: double to single (sz) or single to half, into the lower or upper half.
            const part: u32 = if (q and !scalar) 1 else 0;
            const n: u32 = if (scalar) 1 else if (sz) 2 else 4;
            var r: u128 = if (part == 1) d & mask(64) else 0;
            const mode: fp.Rounding = if (op == .cvtxn) .odd else e.mode();
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                if (sz) {
                    put(&r, 32, part * n + i, fp.convert(u32, u64, @truncate(elem(x, 64, i)), e, mode));
                } else {
                    put(&r, 16, part * n + i, fp.convert(u16, u32, @truncate(elem(x, 32, i)), e, mode));
                }
            }
            return vset(s, c.rd(), r, if (scalar) 32 else 128);
        },
        .cvtl => {
            const part: u32 = if (q) 1 else 0;
            const n: u32 = if (sz) 2 else 4;
            var r: u128 = 0;
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                if (sz) {
                    put(&r, 64, i, fp.convert(u64, u32, @truncate(elem(x, 32, part * n + i)), e, e.mode()));
                } else {
                    put(&r, 32, i, fp.convert(u32, u16, @truncate(elem(x, 16, part * n + i)), e, e.mode()));
                }
            }
            return vset(s, c.rd(), r, 128);
        },
        .urecpe, .ursqrte => {
            var r: u128 = 0;
            const n = vsize(c) / 32;
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                const v: u32 = @truncate(elem(x, 32, i));
                put(&r, 32, i, if (op == .urecpe) fp.unsignedRecipEstimate(v) else fp.unsignedRsqrtEstimate(v));
            }
            return vset(s, c.rd(), r, vsize(c));
        },
        else => {},
    }
    const esize: u32 = if (half) 16 else if (sz) 64 else 32;
    const bits: u32 = if (scalar) esize else vsize(c);
    const n = bits / esize;
    var r: u128 = 0;
    switch (esize) {
        inline 16, 32, 64 => |w| {
            const T = FpType(w);
            const ones: T = std.math.maxInt(T);
            for (0..n) |k| {
                const i: u32 = @intCast(k);
                const a: T = @truncate(elem(x, w, i));
                const v: u64 = switch (op) {
                    .rintn => fp.roundInt(T, a, e, .tie_even, false),
                    .rintm => fp.roundInt(T, a, e, .neg_inf, false),
                    .rintp => fp.roundInt(T, a, e, .pos_inf, false),
                    .rintz => fp.roundInt(T, a, e, .zero, false),
                    .rinta => fp.roundInt(T, a, e, .tie_away, false),
                    .rintx => fp.roundInt(T, a, e, e.mode(), true),
                    .rinti => fp.roundInt(T, a, e, e.mode(), false),
                    .cvtns => fp.toFixed(T, a, 0, false, w, e, .tie_even),
                    .cvtms => fp.toFixed(T, a, 0, false, w, e, .neg_inf),
                    .cvtas => fp.toFixed(T, a, 0, false, w, e, .tie_away),
                    .cvtps => fp.toFixed(T, a, 0, false, w, e, .pos_inf),
                    .cvtzs => fp.toFixed(T, a, 0, false, w, e, .zero),
                    .cvtnu => fp.toFixed(T, a, 0, true, w, e, .tie_even),
                    .cvtmu => fp.toFixed(T, a, 0, true, w, e, .neg_inf),
                    .cvtau => fp.toFixed(T, a, 0, true, w, e, .tie_away),
                    .cvtpu => fp.toFixed(T, a, 0, true, w, e, .pos_inf),
                    .cvtzu => fp.toFixed(T, a, 0, true, w, e, .zero),
                    .scvtf => fp.fromFixed(T, a, true, w, 0, e, e.mode()),
                    .ucvtf => fp.fromFixed(T, a, false, w, 0, e, e.mode()),
                    .cmgt0 => if (fp.compareGt(T, a, 0, e)) ones else 0,
                    .cmeq0 => if (fp.compareEq(T, a, 0, e)) ones else 0,
                    .cmlt0 => if (fp.compareGt(T, 0, a, e)) ones else 0,
                    .cmge0 => if (fp.compareGe(T, a, 0, e)) ones else 0,
                    .cmle0 => if (fp.compareGe(T, 0, a, e)) ones else 0,
                    .fabs => fp.abs(T, a),
                    .fneg => fp.neg(T, a),
                    .recpe => fp.recipEstimate(T, a, e),
                    .rsqrte => fp.rsqrtEstimate(T, a, e),
                    .recpx => fp.recpx(T, a, e),
                    .sqrt => fp.sqrt(T, a, e),
                    else => unreachable,
                };
                put(&r, w, i, v);
            }
        },
        else => unreachable,
    }
    vset(s, c.rd(), r, bits);
}

/// ADDV, SADDLV, UADDLV, SMAXV, UMAXV, SMINV, UMINV, FMAXV, FMINV, FMAXNMV, FMINNMV.
fn acrossLanes(c: *Ctx) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(16, 12);
    const q = c.bit(30);
    if (opcode == 0b01100 or opcode == 0b01111) {
        if (size & 1 != 0 or (u and !q)) return undef(); // 4S only; U = 0: 4H, 8H (FP16)
        const s = c.s orelse return;
        const x = vget(s, c.rn());
        const is_min = size >> 1 == 1;
        if (u) reduceFp(32, c, x, opcode == 0b01100, is_min) else reduceFp(16, c, x, opcode == 0b01100, is_min);
        return;
    }
    switch (opcode) {
        0b00011, 0b01010, 0b11010 => {},
        0b11011 => if (u) return undef(),
        else => return undef(),
    }
    if (size == 3 or (size == 2 and !q)) return undef();
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const esize = esizeOf(size);
    const n = vsize(c) / esize;
    const sgn = !u;
    var acc = lane(x, esize, 0, sgn);
    for (1..n) |k| {
        const v = lane(x, esize, @intCast(k), sgn);
        acc = switch (opcode) {
            0b00011, 0b11011 => acc + v,
            0b01010 => @max(acc, v),
            0b11010 => @min(acc, v),
            else => unreachable,
        };
    }
    const out_bits: u32 = if (opcode == 0b00011) 2 * esize else esize;
    vset(s, c.rd(), @as(u128, @bitCast(acc)) & mask(out_bits), out_bits);
}

/// FMAXV, FMINV, FMAXNMV, FMINNMV (`nm`): the lanes pair by pair until one is left, as the Arm
/// ARM's Reduce().
fn reduceFp(comptime w: u32, c: *Ctx, x: u128, nm: bool, is_min: bool) void {
    const T = FpType(w);
    const e = &c.env;
    var v = x;
    var n = vsize(c) / w;
    while (n > 1) : (n /= 2) {
        for (0..n / 2) |k| {
            const i: u32 = @intCast(k);
            const a: T = @truncate(elem(v, w, 2 * i));
            const b: T = @truncate(elem(v, w, 2 * i + 1));
            put(&v, w, i, if (nm)
                (if (is_min) fp.minNum(T, a, b, e) else fp.maxNum(T, a, b, e))
            else if (is_min) fp.min(T, a, b, e) else fp.max(T, a, b, e));
        }
    }
    vset(c.s.?, c.rd(), v, w);
}

/// ADDP (scalar), FADDP, FMAXP, FMINP, FMAXNMP, FMINNMP (scalar).
fn scalarPairwise(c: *Ctx) Error!void {
    const u = c.bit(29);
    const size = c.field(23, 22);
    const opcode = c.field(16, 12);
    if (!u and opcode == 0b11011) { // ADDP
        if (size != 3) return undef();
        const s = c.s orelse return;
        const x = vget(s, c.rn());
        return vset(s, c.rd(), elem(x, 64, 0) +% elem(x, 64, 1), 64);
    }
    if (!u and size & 1 != 0) return undef(); // U = 0: half precision (FP16)
    switch (opcode) {
        0b01100, 0b01111 => {},
        0b01101 => if (size >> 1 != 0) return undef(),
        else => return undef(),
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const is_min = size >> 1 == 1;
    const e = &c.env;
    switch (@as(u32, if (!u) 16 else if (size & 1 == 1) 64 else 32)) {
        inline 16, 32, 64 => |w| {
            const T = FpType(w);
            const a: T = @truncate(elem(x, w, 0));
            const b: T = @truncate(elem(x, w, 1));
            const r: T = switch (opcode) {
                0b01101 => fp.add(T, a, b, e),
                0b01100 => if (is_min) fp.minNum(T, a, b, e) else fp.maxNum(T, a, b, e),
                0b01111 => if (is_min) fp.min(T, a, b, e) else fp.max(T, a, b, e),
                else => unreachable,
            };
            vset(s, c.rd(), r, w);
        },
        else => unreachable,
    }
}

/// The element size and index of a copy's imm5 (null if reserved).
fn copyElement(imm5: u32) ?struct { esize: u32, index: u32 } {
    if (imm5 & 0xf == 0) return null;
    const size: u5 = @intCast(@ctz(imm5));
    return .{ .esize = @as(u32, 8) << @intCast(size), .index = imm5 >> (size + 1) };
}

/// DUP, INS, SMOV, UMOV.
fn copy(c: *Ctx) Error!void {
    const q = c.bit(30);
    const op = c.bit(29);
    const imm4 = c.field(14, 11);
    const el = copyElement(c.field(20, 16)) orelse return undef();
    const Kind = enum { dup_element, dup_general, smov, umov, ins_general, ins_element };
    const kind: Kind = if (op) blk: {
        if (!q) return undef();
        break :blk .ins_element;
    } else switch (imm4) {
        0b0000 => .dup_element,
        0b0001 => .dup_general,
        0b0101 => .smov,
        0b0111 => .umov,
        0b0011 => if (q) .ins_general else return undef(),
        else => return undef(),
    };
    switch (kind) {
        .dup_element => if (el.esize == 64 and !q) return undef(),
        .dup_general => {
            if (el.esize == 64 and !q) return undef();
            c.io.in = .{ .x = c.rn() };
        },
        .smov => {
            if (el.esize == 64 or (el.esize == 32 and !q)) return undef();
            c.io.out = .{ .x = c.rd() };
        },
        .umov => {
            if ((el.esize == 64) != q) return undef();
            c.io.out = .{ .x = c.rd() };
        },
        .ins_general => c.io.in = .{ .x = c.rn() },
        .ins_element => {},
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const bits = vsize(c);
    switch (kind) {
        .dup_element, .dup_general => {
            const v = if (kind == .dup_general) c.a & mask64(el.esize) else elem(x, el.esize, el.index);
            var r: u128 = 0;
            for (0..bits / el.esize) |k| put(&r, el.esize, @intCast(k), v);
            vset(s, c.rd(), r, bits);
        },
        .smov => {
            const v: i128 = lane(x, el.esize, el.index, true);
            const r: u64 = @truncate(@as(u128, @bitCast(v)));
            c.result = if (q) r else r & 0xffff_ffff;
        },
        .umov => c.result = elem(x, el.esize, el.index),
        .ins_general => put(&s.v[c.rd()], el.esize, el.index, c.a),
        .ins_element => put(&s.v[c.rd()], el.esize, el.index, elem(x, el.esize, imm4 >> @intCast(@ctz(el.esize) - 3))),
    }
}

/// DUP (element, scalar): MOV Bd/Hd/Sd/Dd, Vn.T[i].
fn scalarCopy(c: *Ctx) Error!void {
    if (c.bit(29) or c.field(14, 11) != 0) return undef();
    const el = copyElement(c.field(20, 16)) orelse return undef();
    const s = c.s orelse return;
    vset(s, c.rd(), elem(vget(s, c.rn()), el.esize, el.index), el.esize);
}

/// TBL, TBX.
fn tableLookup(c: *Ctx) Error!void {
    const s = c.s orelse return;
    const len = c.field(14, 13) + 1;
    const tbx = c.bit(12);
    const bits = vsize(c);
    const indices = vget(s, c.rm());
    var table: [64]u8 = undefined;
    for (0..len) |k| {
        const v = vget(s, (c.rn() + @as(u32, @intCast(k))) % 32);
        for (0..16) |j| table[k * 16 + j] = @truncate(v >> @intCast(8 * j));
    }
    var r: u128 = if (tbx) vget(s, c.rd()) else 0;
    for (0..bits / 8) |k| {
        const i: u32 = @intCast(k);
        const index = elem(indices, 8, i);
        if (index < 16 * len) put(&r, 8, i, table[@intCast(index)]) else if (!tbx) put(&r, 8, i, 0);
    }
    vset(s, c.rd(), r, bits);
}

/// UZP1, UZP2, TRN1, TRN2, ZIP1, ZIP2.
fn permute(c: *Ctx) Error!void {
    const size = c.field(23, 22);
    const opcode = c.field(14, 12);
    if (size == 3 and !c.bit(30)) return undef();
    if (opcode & 3 == 0) return undef();
    const s = c.s orelse return;
    const esize = esizeOf(size);
    const bits = vsize(c);
    const n = bits / esize;
    const x = vget(s, c.rn());
    const y = vget(s, c.rm());
    const part: u32 = opcode >> 2;
    var r: u128 = 0;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const v = switch (opcode & 3) {
            0b01 => blk: { // UZP: the even (odd) lanes of Vn:Vm
                const j = 2 * i + part;
                break :blk if (j < n) elem(x, esize, j) else elem(y, esize, j - n);
            },
            0b10 => blk: { // TRN
                const pair = i / 2;
                break :blk if (i % 2 == 0) elem(x, esize, 2 * pair + part) else elem(y, esize, 2 * pair + part);
            },
            0b11 => blk: { // ZIP: interleave the lower (upper) halves
                const base = part * n / 2;
                break :blk if (i % 2 == 0) elem(x, esize, base + i / 2) else elem(y, esize, base + i / 2);
            },
            else => unreachable,
        };
        put(&r, esize, i, v);
    }
    vset(s, c.rd(), r, bits);
}

/// EXT.
fn extract(c: *Ctx) Error!void {
    const imm4 = c.field(14, 11);
    if (!c.bit(30) and imm4 >= 8) return undef();
    const s = c.s orelse return;
    const bits = vsize(c);
    const x = vget(s, c.rn()) & mask(bits);
    const y = vget(s, c.rm()) & mask(bits);
    // Bytes imm4.. of Vm:Vn.
    const lo_part = x >> @intCast(8 * imm4);
    const hi_part = if (imm4 == 0) 0 else y << @intCast(bits - 8 * imm4);
    vset(s, c.rd(), lo_part | hi_part, bits);
}

/// MOVI, MVNI, ORR, BIC (vector, immediate), FMOV (vector, immediate).
fn modifiedImmediate(c: *Ctx) Error!void {
    const q = c.bit(30);
    const op = c.bit(29);
    const cmode = c.field(15, 12);
    const o2 = c.bit(11);
    if (o2 and (cmode != 0b1111 or op)) return undef();
    if (cmode == 0b1111 and op and !q) return undef();
    const s = c.s orelse return;
    const imm8 = c.field(18, 16) << 5 | c.field(9, 5);
    const imm = if (o2) fpExpandImm(imm8, 16) * 0x0001_0001_0001_0001 else expandImm(op, cmode, imm8); // FMOV (half precision)
    const bits = vsize(c);
    const imm128 = @as(u128, imm) << 64 | imm;
    const d = vget(s, c.rd());
    const r = switch (cmode) {
        0b0001, 0b0011, 0b0101, 0b0111, 0b1001, 0b1011 => if (op) d & ~imm128 else d | imm128, // BIC, ORR
        else => if (op and cmode != 0b1110 and cmode != 0b1111) ~imm128 else imm128, // MVNI, MOVI
    };
    vset(s, c.rd(), r, bits);
}

/// AdvSIMDExpandImm, without the final inversion of MVNI.
pub fn expandImm(op: bool, cmode: u32, imm8_in: u32) u64 {
    const imm8: u64 = imm8_in;
    const rep32 = struct {
        fn f(x: u64) u64 {
            return x << 32 | x;
        }
    }.f;
    return switch (cmode >> 1) {
        0b000 => rep32(imm8),
        0b001 => rep32(imm8 << 8),
        0b010 => rep32(imm8 << 16),
        0b011 => rep32(imm8 << 24),
        0b100 => rep32((imm8 << 16 | imm8)),
        0b101 => rep32((imm8 << 24 | imm8 << 8)),
        0b110 => if (cmode & 1 == 0) rep32(imm8 << 8 | 0xff) else rep32(imm8 << 16 | 0xffff),
        0b111 => if (cmode & 1 == 0) blk: {
            if (!op) break :blk imm8 * 0x0101_0101_0101_0101;
            var r: u64 = 0;
            for (0..8) |k| {
                if (imm8 >> @intCast(k) & 1 != 0) r |= @as(u64, 0xff) << @intCast(8 * k);
            }
            break :blk r;
        } else if (!op) rep32(fpExpandImm(imm8_in, 32)) else fpExpandImm(imm8_in, 64),
        else => unreachable,
    };
}

/// Shift by immediate (vector and scalar), including the fixed-point conversions.
fn shiftImmediate(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const q = c.bit(30);
    const immh = c.field(22, 19);
    const immhb = c.field(22, 16);
    const opcode = c.field(15, 11);
    if (immh == 0) return undef();
    const hb: u5 = @intCast(31 - @clz(immh)); // 3: 64-bit lanes
    const esize = @as(u32, 8) << hb;
    const Op = enum { sshr, ssra, srshr, srsra, sri, shl, sli, sqshlu, sqshl, shrn, rshrn, sqshrun, sqrshrun, sqshrn, sqrshrn, shll, cvtf, fcvtz };
    const op: Op = switch (opcode) {
        0b00000 => .sshr,
        0b00010 => .ssra,
        0b00100 => .srshr,
        0b00110 => .srsra,
        0b01000 => if (u) .sri else return undef(),
        0b01010 => if (u) .sli else .shl,
        0b01100 => if (u) .sqshlu else return undef(),
        0b01110 => .sqshl,
        0b10000 => if (u) .sqshrun else .shrn,
        0b10001 => if (u) .sqrshrun else .rshrn,
        0b10010 => .sqshrn,
        0b10011 => .sqrshrn,
        0b10100 => .shll,
        0b11100 => .cvtf,
        0b11111 => .fcvtz,
        else => return undef(),
    };
    const narrow = switch (op) {
        .shrn, .rshrn, .sqshrun, .sqrshrun, .sqshrn, .sqrshrn => true,
        else => false,
    };
    switch (op) {
        .shrn, .rshrn, .shll => if (scalar or hb == 3) return undef(),
        .sqshrun, .sqrshrun, .sqshrn, .sqrshrn => if (hb == 3) return undef(),
        .cvtf, .fcvtz => if (hb < 1 or (!scalar and hb == 3 and !q)) return undef(),
        .sqshlu, .sqshl => if (!scalar and hb == 3 and !q) return undef(),
        else => if (if (scalar) hb != 3 else hb == 3 and !q) return undef(),
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const d = vget(s, c.rd());
    const sgn = !u;
    // Right shifts: 2*esize - immh:immb (1..esize); left shifts: immh:immb - esize.
    const right: u32 = 2 * esize - immhb;
    const left: u32 = immhb - esize;
    if (narrow) {
        const wide = 2 * esize;
        const part: u32 = if (q and !scalar) 1 else 0;
        const n: u32 = if (scalar) 1 else 64 / esize;
        const shift = right;
        var r: u128 = if (part == 1) d & mask(64) else 0;
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            const src_signed = switch (op) {
                .sqshrun, .sqrshrun, .sqshrn, .sqrshrn => !u or op == .sqshrun or op == .sqrshrun,
                else => false,
            };
            const v = lane(x, wide, i, src_signed);
            const rounding = op == .rshrn or op == .sqrshrun or op == .sqrshrn;
            const round_const: i128 = if (rounding) @as(i128, 1) << @intCast(shift - 1) else 0;
            const shifted = (v + round_const) >> @intCast(shift);
            const nv = switch (op) {
                .shrn, .rshrn => shifted,
                .sqshrun, .sqrshrun => sat(c, shifted, esize, false),
                else => sat(c, shifted, esize, !u),
            };
            putInt(&r, esize, part * n + i, nv);
        }
        return vset(s, c.rd(), r, if (scalar) esize else 128);
    }
    if (op == .shll) {
        // SSHLL, USHLL (SXTL, UXTL with a zero shift).
        const part: u32 = if (q) 1 else 0;
        const n = 64 / esize;
        var r: u128 = 0;
        for (0..n) |k| {
            const i: u32 = @intCast(k);
            putInt(&r, 2 * esize, i, lane(x, esize, part * n + i, sgn) << @intCast(left));
        }
        return vset(s, c.rd(), r, 128);
    }
    const bits: u32 = if (scalar) esize else vsize(c);
    const n = bits / esize;
    var r: u128 = 0;
    if (op == .cvtf or op == .fcvtz) {
        const fbits: u8 = @intCast(right);
        const e = &c.env;
        switch (esize) {
            inline 16, 32, 64 => |w| {
                const T = FpType(w);
                for (0..n) |k| {
                    const i: u32 = @intCast(k);
                    const a = elem(x, w, i);
                    const v: u64 = if (op == .cvtf)
                        fp.fromFixed(T, a, !u, w, fbits, e, e.mode())
                    else
                        fp.toFixed(T, @truncate(a), fbits, u, w, e, .zero);
                    put(&r, w, i, v);
                }
            },
            else => unreachable,
        }
        return vset(s, c.rd(), r, bits);
    }
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const a = lane(x, esize, i, sgn);
        const ua = elem(x, esize, i);
        const dv = elem(d, esize, i);
        const v: u64 = switch (op) {
            .sshr, .ssra, .srshr, .srsra => blk: {
                const rounding = op == .srshr or op == .srsra;
                const round_const: i128 = if (rounding) @as(i128, 1) << @intCast(right - 1) else 0;
                const shifted: u64 = @truncate(@as(u128, @bitCast((a + round_const) >> @intCast(right))));
                break :blk if (op == .ssra or op == .srsra) dv +% shifted else shifted;
            },
            .sri => blk: {
                const m = if (right >= esize) 0 else mask64(esize) >> @intCast(right);
                const shifted = if (right >= 64) 0 else ua >> @intCast(right);
                break :blk (dv & ~m) | (shifted & m);
            },
            .shl => ua << @intCast(left),
            .sli => blk: {
                const m = mask64(esize) << @intCast(left) & mask64(esize);
                break :blk (dv & ~m) | (ua << @intCast(left) & m);
            },
            .sqshlu => @truncate(@as(u128, @bitCast(sat(c, lane(x, esize, i, true) << @intCast(left), esize, false)))),
            .sqshl => @truncate(@as(u128, @bitCast(sat(c, a << @intCast(left), esize, sgn)))),
            else => unreachable,
        };
        put(&r, esize, i, v);
    }
    vset(s, c.rd(), r, bits);
}

/// Vector and scalar by element: MUL, MLA, MLS, SMULL, UMULL, SMLAL, UMLAL, SMLSL, UMLSL,
/// SQDMULL, SQDMLAL, SQDMLSL, SQDMULH, SQRDMULH, SQRDMLAH, SQRDMLSH, SDOT, UDOT, FMUL, FMLA,
/// FMLS, FMULX, FMLAL, FMLSL, FCMLA.
fn vectorIndexed(c: *Ctx, scalar: bool) Error!void {
    const u = c.bit(29);
    const q = c.bit(30);
    const size = c.field(23, 22);
    const opcode = c.field(15, 12);
    const Op = enum { mla, mls, mul, mlal, mlsl, mull, sqdmlal, sqdmlsl, sqdmull, sqdmulh, sqrdmulh, sqrdmlah, sqrdmlsh, dot, fmla, fmls, fmul, fmulx };
    const op: Op = switch (@as(u32, @intFromBool(u)) << 4 | opcode) {
        0b1_0000 => .mla,
        0b1_0100 => .mls,
        0b0_1000 => .mul,
        0b0_0010, 0b1_0010 => .mlal,
        0b0_0110, 0b1_0110 => .mlsl,
        0b0_1010, 0b1_1010 => .mull,
        0b0_0011 => .sqdmlal,
        0b0_0111 => .sqdmlsl,
        0b0_1011 => .sqdmull,
        0b0_1100 => .sqdmulh,
        0b0_1101 => .sqrdmulh,
        0b1_1101 => .sqrdmlah,
        0b1_1111 => .sqrdmlsh,
        0b0_1110, 0b1_1110 => .dot,
        0b0_0001 => .fmla,
        0b0_0101 => .fmls,
        0b0_1001 => .fmul,
        0b1_1001 => .fmulx,
        0b1_0001, 0b1_0011, 0b1_0101, 0b1_0111 => return complexIndexed(c, scalar),
        0b0_0000, 0b0_0100, 0b1_1000, 0b1_1100 => { // FMLAL, FMLSL, FMLAL2, FMLSL2
            if (scalar or size != 2) return undef();
            const index = c.field(11, 11) << 2 | c.field(21, 20);
            return mulAddLong(c, c.bit(14), u, c.field(19, 16), index);
        },
        else => return undef(),
    };
    const is_fp = switch (op) {
        .fmla, .fmls, .fmul, .fmulx => true,
        else => false,
    };
    const h = c.field(11, 11);
    const l = c.field(21, 21);
    const m = c.field(20, 20);
    var esize: u32 = undefined;
    var index: u32 = undefined;
    var rm: u32 = c.field(19, 16);
    if (is_fp) {
        switch (size) {
            0b00 => {
                esize = 16;
                index = h << 2 | l << 1 | m;
            },
            0b10 => {
                esize = 32;
                index = h << 1 | l;
                rm |= m << 4;
            },
            0b11 => {
                if (l == 1 or (!q and !scalar)) return undef();
                esize = 64;
                index = h;
                rm |= m << 4;
            },
            else => return undef(),
        }
    } else {
        switch (size) {
            0b01 => {
                esize = 16;
                index = h << 2 | l << 1 | m;
            },
            0b10 => {
                esize = 32;
                index = h << 1 | l;
                rm |= m << 4;
            },
            else => return undef(),
        }
        // An element of the dot products is a group of four bytes.
        if (op == .dot and esize != 32) return undef();
        if (scalar) switch (op) {
            .sqdmlal, .sqdmlsl, .sqdmull, .sqdmulh, .sqrdmulh, .sqrdmlah, .sqrdmlsh => {},
            else => return undef(),
        };
    }
    const s = c.s orelse return;
    const x = vget(s, c.rn());
    const d = vget(s, c.rd());
    const ev = elem(vget(s, rm), esize, index);
    if (is_fp) {
        const bits: u32 = if (scalar) esize else vsize(c);
        var r: u128 = 0;
        const e = &c.env;
        switch (esize) {
            inline 16, 32, 64 => |w| {
                const T = FpType(w);
                const b: T = @truncate(ev);
                for (0..bits / w) |k| {
                    const i: u32 = @intCast(k);
                    const a: T = @truncate(elem(x, w, i));
                    const acc: T = @truncate(elem(d, w, i));
                    const v: T = switch (op) {
                        .fmla => fp.mulAdd(T, acc, a, b, e),
                        .fmls => fp.mulAdd(T, acc, fp.neg(T, a), b, e),
                        .fmul => fp.mul(T, a, b, e),
                        .fmulx => fp.mulx(T, a, b, e),
                        else => unreachable,
                    };
                    put(&r, w, i, v);
                }
            },
            else => unreachable,
        }
        return vset(s, c.rd(), r, bits);
    }
    const sgn = !u;
    switch (op) {
        .mla, .mls, .mul, .sqdmulh, .sqrdmulh, .sqrdmlah, .sqrdmlsh, .dot => {
            const bits: u32 = if (scalar) esize else vsize(c);
            var r: u128 = 0;
            for (0..bits / esize) |k| {
                const i: u32 = @intCast(k);
                const v: i128 = switch (op) {
                    .mla => lane(d, esize, i, false) + lane(x, esize, i, false) * ev,
                    .mls => lane(d, esize, i, false) - lane(x, esize, i, false) * ev,
                    .mul => lane(x, esize, i, false) * ev,
                    .dot => dot(d, x, i, ev, sgn),
                    .sqrdmlah, .sqrdmlsh => roundingMulAcc(c, lane(d, esize, i, true), lane(x, esize, i, true), lane(@as(u128, ev), esize, 0, true), esize, op == .sqrdmlsh),
                    else => blk: {
                        const b = lane(@as(u128, ev), esize, 0, true);
                        const round_const: i128 = if (op == .sqrdmulh) @as(i128, 1) << @intCast(esize - 1) else 0;
                        break :blk sat(c, (2 * lane(x, esize, i, true) * b + round_const) >> @intCast(esize), esize, true);
                    },
                };
                putInt(&r, esize, i, v);
            }
            return vset(s, c.rd(), r, bits);
        },
        else => {},
    }
    // Long forms: products of the lower (upper with Q) half's lanes, 2*esize wide.
    const part: u32 = if (q and !scalar) 1 else 0;
    const n: u32 = if (scalar) 1 else 64 / esize;
    const wide = 2 * esize;
    const is_sq = op == .sqdmlal or op == .sqdmlsl or op == .sqdmull;
    const b = lane(@as(u128, ev), esize, 0, sgn or is_sq);
    var r: u128 = 0;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const a = lane(x, esize, part * n + i, sgn or is_sq);
        const v: i128 = switch (op) {
            .mlal => lane(d, wide, i, false) + a * b,
            .mlsl => lane(d, wide, i, false) - a * b,
            .mull => a * b,
            else => blk: {
                const product = sat(c, 2 * a * b, wide, true);
                const acc = lane(d, wide, i, true);
                break :blk switch (op) {
                    .sqdmlal => sat(c, acc + product, wide, true),
                    .sqdmlsl => sat(c, acc - product, wide, true),
                    else => product,
                };
            },
        };
        putInt(&r, wide, i, v);
    }
    vset(s, c.rd(), r, if (scalar) wide else 128);
}

/// FCMLA by element: a pair of half or single precision lanes.
fn complexIndexed(c: *Ctx, scalar: bool) Error!void {
    if (scalar) return undef();
    const h = c.field(11, 11);
    const l = c.field(21, 21);
    switch (c.field(23, 22)) {
        0b01 => {
            if (h == 1 and !c.bit(30)) return undef();
            return complex(c, 16, c.rm(), h << 1 | l);
        },
        0b10 => {
            if (l == 1 or !c.bit(30)) return undef();
            return complex(c, 32, c.rm(), h);
        },
        else => return undef(),
    }
}

// The register part of the structure loads and stores (lowered by a64/lower_fp.zig).

/// The fields of LD1–LD4/ST1–ST4: multiple structures (`single` false) or one element, or
/// replicated.
pub const Structure = struct {
    load: bool,
    single: bool,
    replicate: bool,
    /// Registers (structure elements) per structure.
    selem: u32,
    /// Registers (LD1/ST1 multiple: 1–4; otherwise `selem`).
    regs: u32,
    /// Element size in bytes.
    ebytes: u32,
    index: u32,
    /// 64 or 128 (multiple and replicate).
    bits: u32,
    rt: u5,
    rn: u5,
    /// Post-index: the register (31: the immediate, the bytes transferred).
    post: ?u5,

    /// Decodes an AdvSIMD load/store multiple or single structure instruction.
    pub fn of(insn: u32) Error!Structure {
        if (insn >> 31 != 0 or insn >> 25 & 0x1f != 0b00110) return undef();
        const q = insn >> 30 & 1 == 1;
        var st: Structure = .{
            .load = insn >> 22 & 1 == 1,
            .single = insn >> 24 & 1 == 1,
            .replicate = false,
            .selem = 1,
            .regs = 1,
            .ebytes = 1,
            .index = 0,
            .bits = if (q) 128 else 64,
            .rt = @truncate(insn),
            .rn = @truncate(insn >> 5),
            .post = if (insn >> 23 & 1 == 1) @as(u5, @truncate(insn >> 16)) else null,
        };
        if (st.post == null and insn >> 16 & 0x1f != 0) return undef();
        const size = insn >> 10 & 3;
        if (!st.single) {
            if (insn >> 21 & 1 != 0) return undef();
            const opcode = insn >> 12 & 0xf;
            st.ebytes = @as(u32, 1) << @intCast(size);
            switch (opcode) {
                0b0000 => st.selem = 4,
                0b0010 => st.regs = 4,
                0b0100 => st.selem = 3,
                0b0110 => st.regs = 3,
                0b0111 => st.regs = 1,
                0b1000 => st.selem = 2,
                0b1010 => st.regs = 2,
                else => return undef(),
            }
            if (st.selem > 1) {
                st.regs = st.selem;
                if (size == 3 and !q) return undef();
            }
            return st;
        }
        // Single structure: opcode<2:1> is the scale, opcode<0>:R + 1 the registers.
        const opcode = insn >> 13 & 7;
        const r = insn >> 21 & 1;
        const s_bit = insn >> 12 & 1;
        st.selem = ((opcode & 1) << 1 | r) + 1;
        st.regs = st.selem;
        const qn: u32 = @intFromBool(q);
        switch (opcode >> 1) {
            0 => {
                st.ebytes = 1;
                st.index = qn << 3 | s_bit << 2 | size;
            },
            1 => {
                if (size & 1 != 0) return undef();
                st.ebytes = 2;
                st.index = qn << 2 | s_bit << 1 | size >> 1;
            },
            2 => {
                if (size & 2 != 0) return undef();
                if (size == 0) {
                    st.ebytes = 4;
                    st.index = qn << 1 | s_bit;
                } else {
                    if (s_bit != 0) return undef();
                    st.ebytes = 8;
                    st.index = qn;
                }
            },
            3 => {
                if (!st.load or s_bit != 0) return undef();
                st.replicate = true;
                st.ebytes = @as(u32, 1) << @intCast(size);
            },
            else => unreachable,
        }
        if (!st.replicate) st.bits = 128;
        return st;
    }

    /// Bytes transferred (the post-index immediate).
    pub fn bytes(st: Structure) u32 {
        if (st.single) return st.selem * st.ebytes;
        return st.regs * st.bits / 8;
    }
};

/// The register part of a structure load or store (`exec`).
fn structure(c: *Ctx) void {
    const s = c.s.?;
    const st = Structure.of(c.insn) catch unreachable;
    if (st.single) {
        const t = (st.rt + c.aux) % 32;
        const esize = 8 * st.ebytes;
        if (st.replicate) {
            var r: u128 = 0;
            for (0..st.bits / esize) |k| put(&r, esize, @intCast(k), c.a);
            vset(s, t, r, st.bits);
        } else if (st.load) {
            put(&s.v[t], esize, st.index, c.a);
        } else {
            c.result = elem(vget(s, t), esize, st.index);
        }
        return;
    }
    // LD2–LD4: from the scratch registers (each loaded with `bits` consecutive bytes) into the
    // structure's registers; ST2–ST4 the other way round.
    const esize = 8 * st.ebytes;
    const per = st.bits / esize;
    var src: [4]u128 = undefined;
    var dst: [4]u128 = @splat(0);
    for (0..st.selem) |k| src[k] = vget(s, if (st.load) scratch + @as(u32, @intCast(k)) else (st.rt + @as(u32, @intCast(k))) % 32);
    // Element e of register r sits at memory element e * selem + r.
    for (0..per) |e| {
        for (0..st.selem) |r| {
            const mem_index: u32 = @intCast(e * st.selem + r);
            if (st.load) {
                put(&dst[r], esize, @intCast(e), elem(src[mem_index / per], esize, mem_index % per));
            } else {
                put(&dst[mem_index / per], esize, mem_index % per, elem(src[r], esize, @intCast(e)));
            }
        }
    }
    for (0..st.selem) |k| {
        const reg = if (st.load) (st.rt + @as(u32, @intCast(k))) % 32 else scratch + @as(u32, @intCast(k));
        vset(s, reg, dst[k], st.bits);
    }
}

test "classify finds the general-purpose operands" {
    const t = std.testing;
    // fmov w0, s1 / fmov d2, x3 / fmov x4, v5.d[1] / fcmp s0, s1 / fcsel d0, d1, d2, eq
    try t.expectEqual(Io{ .out = .{ .x = 0 } }, try classify(0x1e26_0020));
    try t.expectEqual(Io{ .in = .{ .x = 3 } }, try classify(0x9e67_0062));
    try t.expectEqual(Io{ .out = .{ .x = 4 } }, try classify(0x9eae_00a4));
    try t.expectEqual(Io{ .out = .nzcv }, try classify(0x1e21_2000));
    try t.expectEqual(Io{ .in = .nzcv }, try classify(0x1e62_0c20));
    // umov w0, v1.b[3] / dup v0.4s, w1 / add v0.4s, v1.4s, v2.4s
    try t.expectEqual(Io{ .out = .{ .x = 0 } }, try classify(0x0e07_3c20));
    try t.expectEqual(Io{ .in = .{ .x = 1 } }, try classify(0x4e04_0c20));
    try t.expectEqual(Io{}, try classify(0x4ea2_8420));
    // fjcvtzs w3, d1 / fmov x0, h1 / fmov h0, w1
    try t.expectEqual(Io{ .out = .{ .w_nzcv = 3 } }, try classify(0x1e7e_0023));
    try t.expectEqual(Io{ .out = .{ .x = 0 } }, try classify(0x9ee6_0020));
    try t.expectEqual(Io{ .in = .{ .x = 1 } }, try classify(0x1ee7_0020));
    // sm4e v0.4s, v1.4s (SM4) / usdot (I8MM) / sdot with 16-bit groups
    try t.expectError(error.Undefined, classify(0xcec0_8420));
    try t.expectError(error.Undefined, classify(0x4e82_9c20));
    try t.expectError(error.Undefined, classify(0x4e42_9420));
}

test "writes covers what exec writes" {
    // Random encodings of the data-processing space that exist, on random registers: exec must
    // leave every register outside `writes` alone.
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    var s: State = .{};
    var tried: u32 = 0;
    while (tried < 20000) {
        const insn = r.int(u32) & ~@as(u32, 7 << 25) | 0b111 << 25;
        _ = classify(insn) catch continue;
        tried += 1;
        for (&s.v) |*v| v.* = r.int(u128);
        s.set(.fpcr, if (r.boolean()) 0 else r.int(u64) & fp.fpcr_mask);
        const before = s.v;
        _ = exec(&s, insn, 0, r.int(u64));
        const m = writes(insn, 0);
        for (before, s.v, 0..) |b, a, i| {
            if (m >> @intCast(i) & 1 == 0 and a != b) {
                std.debug.print("0x{x:0>8} wrote V{d}\n", .{ insn, i });
                return error.TestUnexpectedResult;
            }
        }
    }
    // The structure forms: ld4 {v30.4s-v1.4s} writes V30, V31, V0, V1; st3 the scratch registers.
    try std.testing.expectEqual(@as(u64, 0xc000_0003), writes(0x4c40_0bde, 0));
    try std.testing.expectEqual(@as(u64, 7) << scratch, writes(0x4c00_4800, 0));
    try std.testing.expectEqual(@as(u64, 1) << 7, writes(0x0d40_a025, 2)); // ld3 {v5.s-v7.s}[0], [x1]
}
