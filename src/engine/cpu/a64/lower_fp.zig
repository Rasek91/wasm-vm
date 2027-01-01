//! Lowering of the FP and AdvSIMD instructions: their data processing (one `simd` op each,
//! performed by a64/simd.zig) and their loads and stores (`vload`/`vstore` of the SIMD&FP
//! registers, and for the structure forms element loads and stores around `simd` ops).
//!
//! With FP disabled by CPACR_EL1.FPEN at the block's EL, an instruction that exists ends the
//! block with `Exit.system`, and the engine takes the FP access trap (a64/lower_sys.zig
//! `execute`).

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const decode = @import("decode.zig");
const simd = @import("simd.zig");
const extended = @import("lower_int.zig").extended;
const plus = @import("lower_mem.zig").plus;
const Context = decode.Context;
const Error = decode.Error;
const getX = decode.getX;
const getXSp = decode.getXSp;
const setX = decode.setX;
const setXSp = decode.setXSp;

/// FP/AdvSIMD data processing (op0 = x111).
pub fn dataProcessing(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    const io = try simd.classify(insn);
    if (!ctx.fp) return trap(b, insn, pc);
    const a = switch (io.in) {
        .none => b.imm(0),
        .x => |n| getX(b, n),
        .nzcv => b.get(.nzcv),
        .w_nzcv => unreachable, // results only
    };
    const r = b.simd(insn, a, 0);
    switch (io.out) {
        .none => {},
        .x => |n| setX(b, n, r),
        .nzcv => b.set(.nzcv, r),
        .w_nzcv => |n| {
            setX(b, n, b.bin(.@"and", r, b.imm(0xffff_ffff), .x));
            b.set(.nzcv, b.bin(.lshr, r, b.imm(32), .x));
        },
    }
}

/// The instruction traps (it exists, but FP is disabled).
pub fn trap(b: *ir.Builder, insn: u32, pc: u64) void {
    b.exit = .{ .system = .{ .pc = pc, .insn = insn } };
}

/// Whether the engine's instruction `insn` is one that `trap` sent: an FP/AdvSIMD instruction,
/// or MRS/MSR of FPCR/FPSR.
pub fn isTrapped(insn: u32) bool {
    if (simd.isDataProcessing(insn)) return true;
    if (insn >> 25 & 5 == 0b100 and insn >> 26 & 1 == 1) return true;
    return isStatusRegister(insn);
}

/// MRS or MSR of FPCR (op0 3, op1 3, CRn 4, CRm 4, op2 0) or FPSR (op2 1).
pub fn isStatusRegister(insn: u32) bool {
    return insn & 0xffdf_ffc0 == 0xd51b_4400;
}

/// SIMD&FP loads and stores (op0 = x1x0 with bit 26 set).
pub fn loadStore(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    const mark = b.len;
    try loadStoreOps(b, insn, pc);
    if (!ctx.fp) {
        b.rewind(mark);
        trap(b, insn, pc);
    }
}

fn loadStoreOps(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    return switch (insn >> 27 & 7) {
        0b001 => structure(b, insn),
        0b011 => if (insn >> 24 & 3 == 0) literal(b, insn, pc) else error.Undefined,
        0b101 => pair(b, insn),
        0b111 => if (insn >> 24 & 1 == 1)
            single(b, insn, .unsigned_imm)
        else if (insn >> 21 & 1 == 0)
            single(b, insn, .imm9)
        else if (insn >> 10 & 3 == 0b10)
            single(b, insn, .reg_offset)
        else
            error.Undefined,
        else => error.Undefined,
    };
}

fn rt(insn: u32) u8 {
    return @truncate(insn & 0x1f);
}

fn rn(insn: u32) u5 {
    return @truncate(insn >> 5);
}

/// LDR (literal, SIMD&FP): S, D or Q.
fn literal(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    const opc = insn >> 30;
    if (opc == 3) return error.Undefined;
    const addr = b.pcRel(pc +% decode.offset(insn, 5, 19));
    b.vload(addr, rt(insn), @as(u8, 4) << @intCast(opc));
}

/// LDP, STP, LDNP, STNP (SIMD&FP).
fn pair(b: *ir.Builder, insn: u32) Error!void {
    const opc = insn >> 30;
    if (opc == 3) return error.Undefined;
    const bytes = @as(u8, 4) << @intCast(opc);
    const load = insn >> 22 & 1 == 1;
    const mode = insn >> 23 & 3; // no-allocate, post-index, offset, pre-index
    const imm7: i7 = @bitCast(@as(u7, @truncate(insn >> 15)));
    const offset: u64 = @bitCast(@as(i64, imm7) * bytes);
    const rt2: u8 = @truncate(insn >> 10 & 0x1f);
    const base = getXSp(b, rn(insn));
    const addr = if (mode == 1) base else plus(b, base, offset);
    const addr2 = plus(b, addr, bytes);
    if (load) {
        b.vload(addr, rt(insn), bytes);
        b.vload(addr2, rt2, bytes);
    } else {
        b.vstore(addr, rt(insn), bytes);
        b.vstore(addr2, rt2, bytes);
    }
    switch (mode) {
        1 => setXSp(b, rn(insn), plus(b, base, offset)),
        3 => setXSp(b, rn(insn), addr),
        else => {},
    }
}

const Form = enum { unsigned_imm, imm9, reg_offset };

/// LDR, STR, LDUR, STUR (SIMD&FP): B, H, S, D or Q, with every addressing mode.
fn single(b: *ir.Builder, insn: u32, form: Form) Error!void {
    const size = insn >> 30;
    const opc = insn >> 22 & 3;
    if (opc >= 2 and size != 0) return error.Undefined;
    const scale: u3 = @intCast((opc >> 1) << 2 | size);
    const bytes = @as(u8, 1) << scale;
    const load = opc & 1 == 1;
    const base = getXSp(b, rn(insn));
    var writeback: ?ir.Ref = null;
    const addr = switch (form) {
        .unsigned_imm => plus(b, base, @as(u64, insn >> 10 & 0xfff) << scale),
        .imm9 => blk: {
            const imm9: i9 = @bitCast(@as(u9, @truncate(insn >> 12)));
            const offset: u64 = @bitCast(@as(i64, imm9));
            switch (insn >> 10 & 3) {
                0b00 => break :blk plus(b, base, offset),
                0b01 => {
                    writeback = plus(b, base, offset);
                    break :blk base;
                },
                0b11 => {
                    writeback = plus(b, base, offset);
                    break :blk writeback.?;
                },
                else => return error.Undefined, // no unprivileged SIMD&FP forms
            }
        },
        .reg_offset => blk: {
            const option: u3 = @truncate(insn >> 13);
            if (option & 0b010 == 0) return error.Undefined;
            const s = insn >> 12 & 1 == 1;
            break :blk b.bin(.add, base, extended(b, getX(b, @truncate(insn >> 16)), option, if (s) scale else 0), .x);
        },
    };
    if (load) b.vload(addr, rt(insn), bytes) else b.vstore(addr, rt(insn), bytes);
    if (writeback) |v| setXSp(b, rn(insn), v);
}

/// LD1–LD4 and ST1–ST4, multiple and single structures, and LD1R–LD4R.
fn structure(b: *ir.Builder, insn: u32) Error!void {
    const st = try simd.Structure.of(insn);
    const base = getXSp(b, st.rn);
    var addr = base;
    if (!st.single) {
        const bytes: u8 = @intCast(st.bits / 8);
        const stride = b.imm(bytes);
        // ST2–ST4 interleave the registers into the scratch registers first.
        if (!st.load and st.selem > 1) _ = b.simd(insn, stride, 0);
        for (0..st.regs) |k| {
            if (k != 0) addr = b.bin(.add, addr, stride, .x);
            const reg: u8 = if (st.selem > 1) @intCast(simd.scratch + k) else @intCast((st.rt + k) % 32);
            if (st.load) b.vload(addr, reg, bytes) else b.vstore(addr, reg, bytes);
        }
        if (st.load and st.selem > 1) _ = b.simd(insn, stride, 0);
    } else {
        const size: ir.Size = @enumFromInt(std.math.log2_int(u32, st.ebytes));
        const stride = b.imm(st.ebytes);
        for (0..st.selem) |k| {
            if (k != 0) addr = b.bin(.add, addr, stride, .x);
            if (st.load) {
                _ = b.simd(insn, b.load(addr, size, false, .x), @intCast(k));
            } else {
                b.store(addr, b.simd(insn, stride, @intCast(k)), size);
            }
        }
    }
    if (st.post) |m| {
        const offset = if (m == 31) b.imm(st.bytes()) else b.get(.x(m));
        setXSp(b, st.rn, b.bin(.add, base, offset, .x));
    }
}
