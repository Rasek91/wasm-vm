//! A64 decoder: splits guest code into basic blocks and lowers each instruction to IR.
//!
//! The top-level encoding groups are dispatched here (Arm ARM C4.1). Data processing is in
//! lower_int.zig, loads and stores in lower_mem.zig, FP and AdvSIMD (their data processing,
//! loads and stores) in lower_fp.zig, the system instruction space (hints, barriers, MRS/MSR,
//! SYS, exception generation, ERET) in lower_sys.zig; branches are here
//! because they decide where a block ends.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const State = @import("../state.zig").State;
const sysreg = @import("../sysreg.zig");
const lower_int = @import("lower_int.zig");
const lower_mem = @import("lower_mem.zig");
const lower_sys = @import("lower_sys.zig");
const lower_fp = @import("lower_fp.zig");

pub const Error = error{Undefined};

pub const page_size = 4096;

/// What the lowering of a block depends on besides its bytes. It is part of the block cache key,
/// so a block only runs in the context it was translated for.
pub const Context = packed struct(u16) {
    /// PSTATE.EL and PSTATE.SP.
    el: u1 = 1,
    spsel: u1 = 1,
    /// SCTLR_EL1.M and .A: how JIT code accesses memory.
    mmu: bool = false,
    align_check: bool = false,
    /// SCTLR_EL1's EL0 trap controls.
    uct: bool = false,
    uci: bool = false,
    dze: bool = false,
    uma: bool = false,
    /// CPACR_EL1.FPEN lets the EL use FP and AdvSIMD; otherwise their instructions trap.
    fp: bool = false,
    _: u7 = 0,

    pub fn of(s: *const State) Context {
        const v = s.get(.sctlr_el1);
        const fpen = s.get(.cpacr_el1) >> 20 & 3;
        return .{
            .el = @intCast(s.el),
            .spsel = @intCast(s.spsel),
            .mmu = v & sysreg.sctlr_m != 0,
            .align_check = v & sysreg.sctlr_a != 0,
            .uct = v & sysreg.sctlr_uct != 0,
            .uci = v & sysreg.sctlr_uci != 0,
            .dze = v & sysreg.sctlr_dze != 0,
            .uma = v & sysreg.sctlr_uma != 0,
            .fp = fpen == 3 or (fpen == 1 and s.el == 1),
        };
    }

    /// The SCTLR_EL1 EL0 trap controls as SCTLR_EL1 bits.
    pub fn sctlr(c: Context) u64 {
        var v: u64 = 0;
        if (c.uct) v |= sysreg.sctlr_uct;
        if (c.uci) v |= sysreg.sctlr_uci;
        if (c.dze) v |= sysreg.sctlr_dze;
        if (c.uma) v |= sysreg.sctlr_uma;
        return v;
    }
};

/// Lowers the block starting at `b.pc`, whose instructions are `code` (the rest of its page,
/// so blocks never cross a page: a page is the unit of translation and invalidation).
pub fn translate(b: *ir.Builder, code: []const u8, ctx: Context) void {
    translateUpTo(b, code, ctx, ir.max_block_insns);
}

/// Lowers only the instruction at `b.pc`, as a block that continues after it.
pub fn translateOne(b: *ir.Builder, code: []const u8, ctx: Context) void {
    translateUpTo(b, code, ctx, 1);
}

fn translateUpTo(b: *ir.Builder, code: []const u8, ctx: Context, max_insns: u32) void {
    std.debug.assert(code.len >= 4 and code.len <= page_size - b.pc % page_size);
    var pc = b.pc;
    var at: usize = 0;
    while (true) {
        const insn = std.mem.readInt(u32, code[at..][0..4], .little);
        const mark = b.len;
        lower(b, insn, pc, ctx) catch {
            b.rewind(mark);
            b.exit = .{ .undefined = pc };
            return;
        };
        b.insns += 1;
        pc +%= 4;
        at += 4;
        if (b.exit != null) return;
        if (b.insns == max_insns or at + 4 > code.len or !b.hasRoom()) {
            b.exit = .{ .jump = pc };
            return;
        }
    }
}

/// Lowers one instruction. Branches and instructions that need the engine set `b.exit`.
pub fn lower(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    const op0: u4 = @truncate(insn >> 25);
    return switch (op0) {
        0b1000, 0b1001 => lower_int.dataImm(b, insn, pc),
        0b1010, 0b1011 => branchSys(b, insn, pc, ctx),
        0b0101, 0b1101 => lower_int.dataReg(b, insn),
        0b0100, 0b0110, 0b1100, 0b1110 => if (insn >> 26 & 1 == 1)
            lower_fp.loadStore(b, insn, pc, ctx)
        else
            lower_mem.loadStore(b, insn, pc),
        0b0111, 0b1111 => lower_fp.dataProcessing(b, insn, pc, ctx),
        else => error.Undefined, // reserved, SVE
    };
}

fn branchSys(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    if (insn >> 26 & 0x1f == 0b00101) { // B, BL
        if (insn >> 31 == 1) setX(b, 30, b.pcRel(pc +% 4));
        b.exit = .{ .jump = pc +% offset(insn, 0, 26) };
    } else if (insn >> 24 == 0x54) { // B.cond
        if (insn & 0x10 != 0) return error.Undefined; // BC.cond (FEAT_HBC)
        const cond: ir.Cond = @enumFromInt(insn & 0xf);
        const target = pc +% offset(insn, 5, 19);
        if (cond == .al or cond == .nv) {
            b.exit = .{ .jump = target };
        } else {
            b.exit = .{ .branch = .{ .cond = b.cond(b.get(.nzcv), cond), .nonzero = target, .zero = pc +% 4 } };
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
        if (opc == 1) setX(b, 30, b.pcRel(pc +% 4)); // BLR
        b.exit = .{ .indirect = target };
    } else if (insn == lower_sys.eret) {
        if (ctx.el == 0) return error.Undefined;
        b.exit = .{ .system = .{ .pc = pc, .insn = insn } };
    } else if (insn >> 24 == 0xd4) {
        try lower_sys.exceptionGeneration(b, insn, pc, ctx);
    } else if (insn >> 22 == 0b1101010100) {
        try lower_sys.system(b, insn, pc, ctx);
    } else {
        return error.Undefined;
    }
}

/// CBZ/TBZ branch to `target` if `v` is zero, CBNZ/TBNZ (bit 24 set) if it is not.
fn testBranch(b: *ir.Builder, insn: u32, v: ir.Ref, target: u64, pc: u64) void {
    b.exit = if (insn >> 24 & 1 == 0)
        .{ .branch = .{ .cond = v, .nonzero = pc +% 4, .zero = target } }
    else
        .{ .branch = .{ .cond = v, .nonzero = target, .zero = pc +% 4 } };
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
