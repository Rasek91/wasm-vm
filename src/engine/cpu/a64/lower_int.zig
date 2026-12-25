//! Lowering of the A64 integer data-processing instructions (immediate and register forms).

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const decode = @import("decode.zig");
const Error = decode.Error;
const getX = decode.getX;
const getXSp = decode.getXSp;
const setX = decode.setX;
const setXSp = decode.setXSp;

// Instruction formats, least significant field first. `fixed` fields are matched by the caller.

const PcRel = packed struct(u32) { rd: u5, immhi: u19, fixed: u5, immlo: u2, page: bool };
const AddSubImm = packed struct(u32) { rd: u5, rn: u5, imm12: u12, sh: bool, fixed: u6, s: bool, sub: bool, sf: bool };
/// Logical immediate and bitfield.
const BitImm = packed struct(u32) { rd: u5, rn: u5, imms: u6, immr: u6, n: u1, fixed: u6, opc: u2, sf: bool };
const MoveWide = packed struct(u32) { rd: u5, imm16: u16, hw: u2, fixed: u6, opc: u2, sf: bool };
const Extract = packed struct(u32) { rd: u5, rn: u5, imms: u6, rm: u5, o0: u1, n: u1, fixed: u6, op21: u2, sf: bool };
const LogicalReg = packed struct(u32) { rd: u5, rn: u5, imm6: u6, rm: u5, invert: bool, shift: u2, fixed: u5, opc: u2, sf: bool };
const AddSubShifted = packed struct(u32) { rd: u5, rn: u5, imm6: u6, rm: u5, fixed1: u1, shift: u2, fixed: u5, s: bool, sub: bool, sf: bool };
const AddSubExtended = packed struct(u32) { rd: u5, rn: u5, imm3: u3, option: u3, rm: u5, fixed1: u1, opt: u2, fixed: u5, s: bool, sub: bool, sf: bool };
/// ADC/SBC, conditional select, and the 1- and 2-source groups (`opcode2` is Rm there).
const RegReg = packed struct(u32) { rd: u5, rn: u5, opcode: u6, rm: u5, fixed: u8, s: bool, op: bool, sf: bool };
const CondCompare = packed struct(u32) { nzcv: u4, o3: u1, rn: u5, o2: u1, imm: bool, cond: ir.Cond, rm: u5, fixed: u8, s: bool, sub: bool, sf: bool };
const DataProc3 = packed struct(u32) { rd: u5, rn: u5, ra: u5, o0: bool, rm: u5, op31: u3, fixed: u5, op54: u2, sf: bool };

fn widthOf(sf: bool) ir.Width {
    return if (sf) .x else .w;
}

/// Data processing — immediate.
pub fn dataImm(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    return switch (insn >> 23 & 7) {
        0, 1 => pcRel(b, @bitCast(insn), pc),
        2 => addSubImm(b, @bitCast(insn)),
        4 => logicalImm(b, @bitCast(insn)),
        5 => moveWide(b, @bitCast(insn)),
        6 => bitfield(b, @bitCast(insn)),
        7 => extract(b, @bitCast(insn)),
        else => error.Undefined, // add/sub immediate with tags (MTE)
    };
}

/// Data processing — register.
pub fn dataReg(b: *ir.Builder, insn: u32) Error!void {
    const op2 = insn >> 21 & 0xf;
    if (insn >> 28 & 1 == 0) {
        if (op2 & 0b1000 == 0) return logicalReg(b, @bitCast(insn));
        if (op2 & 1 == 0) return addSubShifted(b, @bitCast(insn));
        return addSubExtended(b, @bitCast(insn));
    }
    return switch (op2) {
        0b0000 => carry(b, @bitCast(insn)),
        0b0010 => condCompare(b, @bitCast(insn)),
        0b0100 => condSelect(b, @bitCast(insn)),
        0b0110 => if (insn >> 30 & 1 == 0) dataProc2(b, @bitCast(insn)) else dataProc1(b, @bitCast(insn)),
        0b1000...0b1111 => dataProc3(b, @bitCast(insn)),
        else => error.Undefined,
    };
}

fn pcRel(b: *ir.Builder, i: PcRel, pc: u64) Error!void {
    const imm: u64 = @bitCast(@as(i64, @as(i21, @bitCast(@as(u21, i.immhi) << 2 | i.immlo))));
    const v = if (i.page) (pc & ~@as(u64, 0xfff)) +% (imm << 12) else pc +% imm;
    setX(b, i.rd, b.pcRel(v));
}

fn addSubImm(b: *ir.Builder, i: AddSubImm) Error!void {
    const y = b.imm(@as(u64, i.imm12) << if (i.sh) 12 else 0);
    const r = addSub(b, getXSp(b, i.rn), y, i.sub, i.s, widthOf(i.sf));
    if (i.s) setX(b, i.rd, r) else setXSp(b, i.rd, r);
}

fn logicalImm(b: *ir.Builder, i: BitImm) Error!void {
    if (!i.sf and i.n == 1) return error.Undefined;
    const width = widthOf(i.sf);
    const masks = decodeBitMasks(i.n, i.imms, i.immr, true, width) orelse return error.Undefined;
    const r = logical(b, i.opc, getX(b, i.rn), b.imm(masks.wmask), width);
    if (i.opc == 0b11) setX(b, i.rd, r) else setXSp(b, i.rd, r);
}

fn moveWide(b: *ir.Builder, i: MoveWide) Error!void {
    if (i.opc == 0b01 or (!i.sf and i.hw >= 2)) return error.Undefined;
    const shift = @as(u6, i.hw) * 16;
    const imm = @as(u64, i.imm16) << shift;
    const width = widthOf(i.sf);
    const r = switch (i.opc) {
        0b00 => b.imm(~imm & ones(width)), // MOVN
        0b10 => b.imm(imm), // MOVZ
        0b11 => b.bin(.@"or", b.bin(.@"and", getX(b, i.rd), b.imm(~(@as(u64, 0xffff) << shift)), width), b.imm(imm), width), // MOVK
        else => unreachable,
    };
    setX(b, i.rd, r);
}

/// SBFM, BFM, UBFM (and so LSL/LSR/ASR/SXT*/UXT*/SBFX/UBFX/BFI/BFXIL...), following the Arm ARM
/// pseudocode: rotate the source right by immr, then merge it with `wmask`/`tmask`.
fn bitfield(b: *ir.Builder, i: BitImm) Error!void {
    if (i.opc == 0b11 or i.n != @intFromBool(i.sf)) return error.Undefined;
    if (!i.sf and (i.immr >= 32 or i.imms >= 32)) return error.Undefined;
    const width = widthOf(i.sf);
    const m = decodeBitMasks(i.n, i.imms, i.immr, false, width) orelse return error.Undefined;
    const field = m.wmask & m.tmask; // the bits that come from the rotated source
    const src = getX(b, i.rn);
    const rot = if (i.immr == 0) src else b.bin(.ror, src, b.imm(i.immr), width);
    const bits = b.bin(.@"and", rot, b.imm(field), width);
    const r = switch (i.opc) {
        0b10 => bits, // UBFM: zeros elsewhere
        0b00 => blk: { // SBFM: bits above the field are copies of src[imms]
            const top = b.bin(.ashr, b.bin(.shl, src, b.imm(63 - @as(u64, i.imms)), .x), b.imm(63), .x);
            break :blk b.bin(.@"or", b.bin(.@"and", top, b.imm(~m.tmask), width), bits, width);
        },
        0b01 => blk: { // BFM: bits outside the field keep the destination's value
            const keep = b.bin(.@"and", getX(b, i.rd), b.imm(~field), width);
            break :blk b.bin(.@"or", keep, bits, width);
        },
        else => unreachable,
    };
    setX(b, i.rd, r);
}

fn extract(b: *ir.Builder, i: Extract) Error!void {
    if (i.op21 != 0 or i.o0 != 0 or i.n != @intFromBool(i.sf)) return error.Undefined;
    if (!i.sf and i.imms >= 32) return error.Undefined;
    const width = widthOf(i.sf);
    const lo = getX(b, i.rm);
    const r = if (i.imms == 0) (if (i.sf) lo else b.ext(.zext, lo, .b32, .x)) else blk: {
        const bits: u64 = if (i.sf) 64 else 32;
        const hi = b.bin(.shl, getX(b, i.rn), b.imm(bits - i.imms), width);
        break :blk b.bin(.@"or", hi, b.bin(.lshr, lo, b.imm(i.imms), width), width);
    };
    setX(b, i.rd, r);
}

fn logicalReg(b: *ir.Builder, i: LogicalReg) Error!void {
    if (!i.sf and i.imm6 >= 32) return error.Undefined;
    const width = widthOf(i.sf);
    var m = shifted(b, getX(b, i.rm), i.shift, i.imm6, width);
    if (i.invert) m = b.un(.not, m, width);
    setX(b, i.rd, logical(b, i.opc, getX(b, i.rn), m, width));
}

fn addSubShifted(b: *ir.Builder, i: AddSubShifted) Error!void {
    if (i.shift == 0b11 or (!i.sf and i.imm6 >= 32)) return error.Undefined;
    const width = widthOf(i.sf);
    const m = shifted(b, getX(b, i.rm), i.shift, i.imm6, width);
    setX(b, i.rd, addSub(b, getX(b, i.rn), m, i.sub, i.s, width));
}

fn addSubExtended(b: *ir.Builder, i: AddSubExtended) Error!void {
    if (i.opt != 0 or i.imm3 > 4) return error.Undefined;
    const m = extended(b, getX(b, i.rm), i.option, i.imm3);
    const r = addSub(b, getXSp(b, i.rn), m, i.sub, i.s, widthOf(i.sf));
    if (i.s) setX(b, i.rd, r) else setXSp(b, i.rd, r);
}

/// ADC, ADCS, SBC, SBCS, and FEAT_FlagM's RMIF, SETF8 and SETF16.
fn carry(b: *ir.Builder, i: RegReg) Error!void {
    if (i.opcode != 0) return flagM(b, i);
    const width = widthOf(i.sf);
    const n = getX(b, i.rn);
    const m = if (i.op) b.un(.not, getX(b, i.rm), .x) else getX(b, i.rm);
    const c = b.cond(b.get(.nzcv), .hs);
    if (i.s) b.set(.nzcv, b.tri(.nzcv_adc, n, m, c, width));
    setX(b, i.rd, b.tri(.adc, n, m, c, width));
}

/// RMIF, SETF8, SETF16 (FEAT_FlagM). The low bits of Rd are a mask of the flags.
fn flagM(b: *ir.Builder, i: RegReg) Error!void {
    if (i.op or !i.s or i.rd >> 4 != 0) return error.Undefined;
    const x = getX(b, i.rn);
    const old = b.get(.nzcv);
    if (i.sf and i.opcode & 0x1f == 0b00001) { // RMIF
        // The flags in the mask from bits 3:0 of Xn rotated right by imm6 (bits 20:15).
        const by = @as(u6, i.rm) << 1 | @as(u6, @intCast(i.opcode >> 5));
        const mask = @as(u64, i.rd) << 28;
        const new = b.bin(.@"and", b.bin(.ror, x, b.imm(by -% 28), .x), b.imm(mask), .x);
        b.set(.nzcv, b.bin(.@"or", b.bin(.@"and", old, b.imm(~mask), .x), new, .x));
    } else if (!i.sf and i.rm == 0 and i.opcode & 0b101111 == 0b000010 and i.rd == 0b01101) { // SETF8, SETF16
        // N and Z of the low byte (halfword), V if the bit above it differs from its sign (the
        // signed result doesn't fit); C stays.
        const bits: u64 = if (i.opcode & 0b010000 != 0) 16 else 8;
        const nz = b.un(.nzcv_logic, b.bin(.shl, x, b.imm(32 - bits), .w), .w);
        const differ = b.bin(.xor, x, b.bin(.lshr, x, b.imm(1), .x), .x);
        const v = b.bin(.@"and", b.bin(.shl, differ, b.imm(29 - bits), .x), b.imm(1 << 28), .x);
        const c = b.bin(.@"and", old, b.imm(1 << 29), .x);
        b.set(.nzcv, b.bin(.@"or", nz, b.bin(.@"or", v, c, .x), .x));
    } else return error.Undefined;
}

/// CCMN, CCMP: flags = cond ? flags of (Rn + or - op) : the immediate nzcv.
fn condCompare(b: *ir.Builder, i: CondCompare) Error!void {
    if (!i.s or i.o2 != 0 or i.o3 != 0) return error.Undefined;
    const width = widthOf(i.sf);
    const m = if (i.imm) b.imm(i.rm) else getX(b, i.rm);
    const flags = addSubFlags(b, getX(b, i.rn), m, i.sub, width);
    const c = b.cond(b.get(.nzcv), i.cond);
    b.set(.nzcv, b.select(c, flags, b.imm(@as(u64, i.nzcv) << 28), .x));
}

/// CSEL, CSINC, CSINV, CSNEG. The opcode field holds cond (bits 15:12) and op2 (bits 11:10).
fn condSelect(b: *ir.Builder, i: RegReg) Error!void {
    const op2: u2 = @truncate(i.opcode);
    if (i.s or op2 > 1) return error.Undefined;
    const width = widthOf(i.sf);
    const cond: ir.Cond = @enumFromInt(i.opcode >> 2);
    const n = getX(b, i.rn);
    const m = getX(b, i.rm);
    const f = switch (@as(u2, @intFromBool(i.op)) << 1 | op2) {
        0b00 => m,
        0b01 => b.bin(.add, m, b.imm(1), width),
        0b10 => b.un(.not, m, width),
        0b11 => b.bin(.sub, b.imm(0), m, width),
    };
    setX(b, i.rd, b.select(b.cond(b.get(.nzcv), cond), n, f, width));
}

/// UDIV, SDIV, LSLV, LSRV, ASRV, RORV.
fn dataProc2(b: *ir.Builder, i: RegReg) Error!void {
    if (i.s) return error.Undefined;
    const width = widthOf(i.sf);
    const n = getX(b, i.rn);
    const m = getX(b, i.rm);
    const r = switch (i.opcode) {
        0b000010 => b.bin(.udiv, n, m, width),
        0b000011 => b.bin(.sdiv, n, m, width),
        0b001000 => b.bin(.shl, n, m, width),
        0b001001 => b.bin(.lshr, n, m, width),
        0b001010 => b.bin(.ashr, n, m, width),
        0b001011 => b.bin(.ror, n, m, width),
        // CRC32B/H/W/X, CRC32CB/H/W/X (C = bit 12): only the X form has sf set.
        0b010000...0b010111 => blk: {
            const size: ir.Size = @enumFromInt(i.opcode & 3);
            if ((size == .b64) != i.sf) return error.Undefined;
            break :blk b.crc32(n, m, size, i.opcode & 4 != 0);
        },
        else => return error.Undefined, // PAC, ...
    };
    setX(b, i.rd, r);
}

/// RBIT, REV16, REV32, REV, CLZ, CLS.
fn dataProc1(b: *ir.Builder, i: RegReg) Error!void {
    if (i.s or i.rm != 0) return error.Undefined;
    const width = widthOf(i.sf);
    const n = getX(b, i.rn);
    const r = switch (i.opcode) {
        0b000000 => b.un(.rbit, n, width),
        0b000001 => b.un(.rev16, n, width),
        0b000010 => if (i.sf) b.un(.rev32, n, .x) else b.un(.rev, n, .w),
        0b000011 => if (i.sf) b.un(.rev, n, .x) else return error.Undefined,
        0b000100 => b.un(.clz, n, width),
        0b000101 => b.un(.cls, n, width),
        else => return error.Undefined,
    };
    setX(b, i.rd, r);
}

/// MADD, MSUB, SMADDL, SMSUBL, UMADDL, UMSUBL, SMULH, UMULH.
fn dataProc3(b: *ir.Builder, i: DataProc3) Error!void {
    if (i.op54 != 0 or (!i.sf and i.op31 != 0)) return error.Undefined;
    const width = widthOf(i.sf);
    const n = getX(b, i.rn);
    const m = getX(b, i.rm);
    const product = switch (i.op31) {
        0b000 => b.bin(.mul, n, m, width),
        0b001 => b.bin(.mul, b.ext(.sext, n, .b32, .x), b.ext(.sext, m, .b32, .x), .x),
        0b101 => b.bin(.mul, b.ext(.zext, n, .b32, .x), b.ext(.zext, m, .b32, .x), .x),
        0b010, 0b110 => {
            if (i.o0) return error.Undefined;
            setX(b, i.rd, if (i.op31 == 0b010) b.bin(.smulh, n, m, .x) else b.bin(.umulh, n, m, .x));
            return;
        },
        else => return error.Undefined,
    };
    const a = getX(b, i.ra);
    setX(b, i.rd, if (i.o0) b.bin(.sub, a, product, width) else b.bin(.add, a, product, width));
}

// Shared helpers.

fn ones(width: ir.Width) u64 {
    return if (width == .x) std.math.maxInt(u64) else std.math.maxInt(u32);
}

/// x + y or x - y; with `flags` also sets NZCV (ADDS/SUBS, CMP, CMN).
fn addSub(b: *ir.Builder, x: ir.Ref, y: ir.Ref, sub: bool, flags: bool, width: ir.Width) ir.Ref {
    if (!flags) return if (sub) b.bin(.sub, x, y, width) else b.bin(.add, x, y, width);
    // x - y = x + ~y + 1, which gives the A64 carry (= no borrow).
    const y2 = if (sub) b.un(.not, y, .x) else y;
    const c = b.imm(@intFromBool(sub));
    b.set(.nzcv, b.tri(.nzcv_adc, x, y2, c, width));
    return b.tri(.adc, x, y2, c, width);
}

/// The NZCV that `addSub` with `flags` would set.
fn addSubFlags(b: *ir.Builder, x: ir.Ref, y: ir.Ref, sub: bool, width: ir.Width) ir.Ref {
    const y2 = if (sub) b.un(.not, y, .x) else y;
    return b.tri(.nzcv_adc, x, y2, b.imm(@intFromBool(sub)), width);
}

/// AND, ORR, EOR, ANDS by opc; ANDS also sets NZCV.
fn logical(b: *ir.Builder, opc: u2, x: ir.Ref, y: ir.Ref, width: ir.Width) ir.Ref {
    const r = switch (opc) {
        0b00, 0b11 => b.bin(.@"and", x, y, width),
        0b01 => b.bin(.@"or", x, y, width),
        0b10 => b.bin(.xor, x, y, width),
    };
    if (opc == 0b11) b.set(.nzcv, b.un(.nzcv_logic, r, width));
    return r;
}

/// A register operand shifted by an immediate: LSL, LSR, ASR, ROR by `kind`.
fn shifted(b: *ir.Builder, v: ir.Ref, kind: u2, amount: u6, width: ir.Width) ir.Ref {
    if (amount == 0) return v;
    const a = b.imm(amount);
    return switch (kind) {
        0 => b.bin(.shl, v, a, width),
        1 => b.bin(.lshr, v, a, width),
        2 => b.bin(.ashr, v, a, width),
        3 => b.bin(.ror, v, a, width),
    };
}

/// An extended register operand (UXTB ... SXTX by `option`), shifted left by `shift`.
pub fn extended(b: *ir.Builder, v: ir.Ref, option: u3, shift: u3) ir.Ref {
    const from: ir.Size = @enumFromInt(option & 3);
    var r = v;
    if (from != .b64) r = if (option & 4 != 0) b.ext(.sext, v, from, .x) else b.ext(.zext, v, from, .x);
    if (shift != 0) r = b.bin(.shl, r, b.imm(shift), .x);
    return r;
}

pub const BitMasks = struct { wmask: u64, tmask: u64 };

/// DecodeBitMasks() from the Arm ARM. Null for reserved encodings.
pub fn decodeBitMasks(n: u1, imms: u6, immr: u6, immediate: bool, width: ir.Width) ?BitMasks {
    const combined = @as(u7, n) << 6 | ~imms;
    if (combined <= 1) return null; // element size < 2
    const len: u3 = @intCast(6 - @clz(combined));
    const esize = @as(u7, 1) << len;
    if (width == .w and esize > 32) return null;
    const levels: u6 = @intCast(esize - 1);
    if (immediate and imms & levels == levels) return null;
    const s = imms & levels;
    const r = immr & levels;
    const d = (s -% r) & levels;
    const welem = rotateElement(lowOnes(@as(u7, s) + 1), r, esize);
    const telem = lowOnes(@as(u7, d) + 1);
    return .{
        .wmask = replicate(welem, esize) & ones(width),
        .tmask = replicate(telem, esize) & ones(width),
    };
}

fn lowOnes(count: u7) u64 {
    return if (count >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(count)) - 1;
}

fn rotateElement(x: u64, r: u6, esize: u7) u64 {
    if (r == 0) return x;
    return (x >> r | x << @intCast(esize - r)) & lowOnes(esize);
}

fn replicate(x: u64, esize: u7) u64 {
    var v = x;
    var size: u8 = esize;
    while (size < 64) : (size *= 2) v |= v << @intCast(size);
    return v;
}

test decodeBitMasks {
    const t = std.testing;
    const imm = struct {
        fn f(n: u1, immr: u6, imms: u6, width: ir.Width) ?u64 {
            return if (decodeBitMasks(n, imms, immr, true, width)) |m| m.wmask else null;
        }
    }.f;
    // Values cross-checked with llvm-mc (and #imm, encoding fields N:immr:imms).
    try t.expectEqual(0x00ff_00ff_00ff_00ff, imm(0, 0, 0b100111, .x));
    try t.expectEqual(0x5555_5555_5555_5555, imm(0, 0, 0b111100, .x));
    try t.expectEqual(0xaaaa_aaaa_aaaa_aaaa, imm(0, 1, 0b111100, .x));
    try t.expectEqual(0xffff_ffff_0000_0000, imm(1, 32, 31, .x));
    try t.expectEqual(0x7fff_ffff_ffff_ffff, imm(1, 0, 62, .x));
    try t.expectEqual(0x8000_0000_0000_0000, imm(1, 1, 0, .x));
    try t.expectEqual(0xffff_fffe, imm(0, 31, 30, .w));
    try t.expectEqual(0x0f0f_0f0f, imm(0, 0, 0b110011, .w));
    try t.expectEqual(null, imm(1, 0, 63, .x)); // all ones: reserved
    try t.expectEqual(null, imm(0, 0, 0b111111, .x)); // element size 1
    try t.expectEqual(null, imm(1, 0, 0, .w)); // 64-bit element in a W form
    // Bitfield masks: UBFX x, #8, #4 = UBFM immr=8, imms=11.
    const ubfx = decodeBitMasks(1, 11, 8, false, .x).?;
    try t.expectEqual(0x0f, ubfx.wmask & ubfx.tmask);
    // LSL x, #4 = UBFM immr=60, imms=59.
    const lsl = decodeBitMasks(1, 59, 60, false, .x).?;
    try t.expectEqual(0xffff_ffff_ffff_fff0, lsl.wmask & lsl.tmask);
}
