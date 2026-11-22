//! A64 decoder: splits guest code into basic blocks and lowers each instruction to IR.
//!
//! The top-level encoding groups are dispatched here (Arm ARM C4.1). Data processing is in
//! lower_int.zig, loads and stores in lower_mem.zig; branches and hints are here because they
//! decide where a block ends.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const Bus = @import("../../vm/machine.zig").Bus;
const lower_int = @import("lower_int.zig");
const lower_mem = @import("lower_mem.zig");

pub const Error = error{Undefined};

const page_size = 4096;

/// Lowers the block starting at `b.pc`. Fails only if not even its first instruction can be
/// fetched. Blocks don't cross 4 KiB pages, so a later MMU can map whole blocks.
pub fn translate(b: *ir.Builder, bus: *const Bus) error{FetchFault}!void {
    return translateUpTo(b, bus, ir.max_block_insns);
}

/// Lowers only the instruction at `b.pc`, as a block that continues after it.
pub fn translateOne(b: *ir.Builder, bus: *const Bus) error{FetchFault}!void {
    return translateUpTo(b, bus, 1);
}

fn translateUpTo(b: *ir.Builder, bus: *const Bus, max_insns: u32) error{FetchFault}!void {
    var pc = b.pc;
    while (true) {
        const insn = bus.fetch(pc) orelse {
            if (pc == b.pc) return error.FetchFault;
            b.exit = .{ .jump = pc };
            return;
        };
        const mark = b.len;
        lower(b, insn, pc) catch {
            b.len = mark;
            b.exit = .{ .undefined = pc };
            return;
        };
        b.insns += 1;
        pc += 4;
        if (b.exit != null) return;
        if (b.insns == max_insns or pc % page_size == 0 or !b.hasRoom()) {
            b.exit = .{ .jump = pc };
            return;
        }
    }
}

/// Lowers one instruction. Branches set `b.exit`.
pub fn lower(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    const op0: u4 = @truncate(insn >> 25);
    return switch (op0) {
        0b1000, 0b1001 => lower_int.dataImm(b, insn, pc),
        0b1010, 0b1011 => branchSys(b, insn, pc),
        0b0101, 0b1101 => lower_int.dataReg(b, insn),
        0b0100, 0b0110, 0b1100, 0b1110 => lower_mem.loadStore(b, insn, pc),
        else => error.Undefined, // reserved, SVE, SIMD/FP data processing
    };
}

fn branchSys(b: *ir.Builder, insn: u32, pc: u64) Error!void {
    if (insn >> 26 & 0x1f == 0b00101) { // B, BL
        if (insn >> 31 == 1) setX(b, 30, b.imm(pc + 4));
        b.exit = .{ .jump = pc +% offset(insn, 0, 26) };
    } else if (insn >> 24 == 0x54) { // B.cond
        if (insn & 0x10 != 0) return error.Undefined; // BC.cond (FEAT_HBC)
        const cond: ir.Cond = @enumFromInt(insn & 0xf);
        const target = pc +% offset(insn, 5, 19);
        if (cond == .al or cond == .nv) {
            b.exit = .{ .jump = target };
        } else {
            b.exit = .{ .branch = .{ .cond = b.cond(b.get(.nzcv), cond), .nonzero = target, .zero = pc + 4 } };
        }
    } else if (insn >> 25 & 0x3f == 0b011010) { // CBZ, CBNZ
        const x = getX(b, @truncate(insn));
        const v = if (insn >> 31 == 1) x else b.ext(.zext, x, .b32, .x);
        testBranch(b, insn, v, pc +% offset(insn, 5, 19), pc);
    } else if (insn >> 25 & 0x3f == 0b011011) { // TBZ, TBNZ
        const bit: u6 = @truncate((insn >> 31) << 5 | (insn >> 19 & 0x1f));
        const v = b.bin(.@"and", getX(b, @truncate(insn)), b.imm(@as(u64, 1) << bit), .x);
        testBranch(b, insn, v, pc +% offset(insn, 5, 14), pc);
    } else if (insn & 0xff9f_fc1f == 0xd61f_0000) { // BR, BLR, RET (without pointer auth)
        const opc = insn >> 21 & 3;
        if (opc == 3) return error.Undefined;
        const target = getX(b, @truncate(insn >> 5));
        if (opc == 1) setX(b, 30, b.imm(pc + 4)); // BLR
        b.exit = .{ .indirect = target };
    } else if (insn & 0xffff_f01f == 0xd503_201f) {
        // HINT space (NOP, YIELD, WFE, WFI, SEV, BTI, ...): all no-ops for now.
    } else if (insn & 0xffff_f09f == 0xd503_309f and insn >> 5 & 7 != 7) {
        // DSB, DMB (op2 = 10x) and ISB (op2 = 110): memory is coherent and sequential here, so
        // they are no-ops. ISB ends the block, so code written before it is translated afresh.
        if (insn >> 5 & 7 == 6) b.exit = .{ .jump = pc + 4 };
    } else {
        return error.Undefined; // exceptions, system instructions (later stages)
    }
}

/// CBZ/TBZ branch to `target` if `v` is zero, CBNZ/TBNZ (bit 24 set) if it is not.
fn testBranch(b: *ir.Builder, insn: u32, v: ir.Ref, target: u64, pc: u64) void {
    b.exit = if (insn >> 24 & 1 == 0)
        .{ .branch = .{ .cond = v, .nonzero = pc + 4, .zero = target } }
    else
        .{ .branch = .{ .cond = v, .nonzero = target, .zero = pc + 4 } };
}

/// The sign-extended `width`-bit field at `lo`, times 4 (branch and literal offsets).
pub fn offset(insn: u32, comptime lo: u5, comptime width: u6) u64 {
    const field: u64 = (insn >> lo) & ((1 << width) - 1);
    const shift: u6 = 64 - @as(u7, width);
    return @bitCast(@as(i64, @bitCast(field << shift)) >> (shift - 2));
}

// Register access with the per-encoding meaning of register number 31.

/// Xn, where 31 is XZR. W forms read Xn too: their ops only look at the low 32 bits.
pub fn getX(b: *ir.Builder, n: u5) ir.Ref {
    return if (n == 31) b.imm(0) else b.get(.x(n));
}

/// Xn, where 31 is SP.
pub fn getXSp(b: *ir.Builder, n: u5) ir.Ref {
    return b.get(if (n == 31) .sp else .x(n));
}

/// Writes Xn, where 31 is XZR (the write is dropped).
pub fn setX(b: *ir.Builder, n: u5, v: ir.Ref) void {
    if (n != 31) b.set(.x(n), v);
}

/// Writes Xn, where 31 is SP.
pub fn setXSp(b: *ir.Builder, n: u5, v: ir.Ref) void {
    b.set(if (n == 31) .sp else .x(n), v);
}

test offset {
    try std.testing.expectEqual(8, offset(0x14000002, 0, 26)); // b .+8
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -4))), offset(0x17ffffff, 0, 26)); // b .-4
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -0x100000))), offset(0x54800000, 5, 19)); // b.eq .-1MiB
}
