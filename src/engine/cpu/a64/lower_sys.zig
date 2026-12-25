//! The system instruction space: hints, barriers, PSTATE writes, MRS/MSR, SYS (TLBI, AT, IC,
//! DC), exception generation (SVC, HVC, BRK) and ERET.
//!
//! What can run inline is lowered to IR: hints and barriers (nothing, or the end of the block
//! for ISB), MRS/MSR of plain registers (`get`/`set`, cpu/sysreg.zig), MSR DAIFSet, MSR DAIF
//! and DAIFClr (which end the block, where JIT code leaves if an interrupt is pending, so the
//! dispatcher takes one they unmasked before the next instruction), cache maintenance (nothing:
//! guest RAM is coherent and the code map catches code writes) and DC ZVA (stores). Everything
//! else ends the block with `Exit.system`, which `execute` performs in the engine with the full checks,
//! including the EL0 traps of SCTLR_EL1 (EC 0x18) and CNTKCTL_EL1. The engine also performs
//! the store-exclusive pairs (cpu/exclusive.zig), HVC as a PSCI call when
//! the machine has PSCI (dev/psci.zig), writes of the timer registers (dev/timer.zig) and WFI,
//! which ends the run with `idle` when no interrupt is pending. WFE, SEV and SEVL are NOPs.
//!
//! Barriers: DSB and DMB are full fences between the vCPUs (wasm `atomic.fence`). TLB
//! maintenance is complete when the TLBI finishes: a TLBI ...IS waits until no other vCPU can
//! use what it removes (vm/machine.zig `flushAll`), so DSB has nothing more to wait for. A
//! write of TTBR0, TTBR1 or TCR that changes the ASID publishes it to the other vCPUs and does
//! the TLB maintenance they queued without waiting (`publishSpace`). ISB ends the
//! block, and JIT code leaves there if another vCPU kicked this one: the dispatcher drops its
//! blocks of code that another vCPU rewrote (and announced with a DSB). What changes the context
//! that blocks are translated for (SCTLR, CPACR, TTBR, TCR) goes through the engine anyway.

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const decode = @import("decode.zig");
const Context = decode.Context;
const Error = decode.Error;
const getX = decode.getX;
const setX = decode.setX;
const state = @import("../state.zig");
const State = state.State;
const sysreg = @import("../sysreg.zig");
const exception = @import("../exception.zig");
const mmu = @import("../mmu.zig");
const tlb = @import("../tlb.zig");
const block_cache = @import("../../ir/block_cache.zig");
const machine = @import("../../vm/machine.zig");
const timer = @import("../../dev/timer.zig");
const psci = @import("../../dev/psci.zig");
const exclusive = @import("../exclusive.zig");
const atomic = @import("../atomic.zig");
const lower_fp = @import("lower_fp.zig");

pub const eret = 0xd69f_03e0;

/// The fields of the system instruction class (insn[31:22] = 0b1101010100).
const Sys = packed struct(u32) { rt: u5, op2: u3, crm: u4, crn: u4, op1: u3, op0: u2, l: bool, fixed: u10 };

fn engine(b: *ir.Builder, insn: u32, pc: u64) void {
    b.exit = .{ .system = .{ .pc = pc, .insn = insn } };
}

/// SVC, HVC, SMC, BRK, HLT, DCPS (insn[31:24] = 0xd4).
pub fn exceptionGeneration(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    if (insn >> 2 & 7 != 0) return error.Undefined;
    switch (insn >> 21 & 7) {
        0 => switch (insn & 3) {
            1 => {}, // SVC
            2 => if (ctx.el == 0) return error.Undefined, // HVC
            else => return error.Undefined, // SMC: there is no EL3
        },
        1 => if (insn & 3 != 0) return error.Undefined, // BRK
        else => return error.Undefined, // HLT and DCPS: no halting debug
    }
    engine(b, insn, pc);
}

/// Hints, barriers, PSTATE, SYS, MRS and MSR.
pub fn system(b: *ir.Builder, insn: u32, pc: u64, ctx: Context) Error!void {
    const i: Sys = @bitCast(insn);
    switch (i.op0) {
        0 => {
            if (i.l) return error.Undefined;
            switch (i.crn) {
                // HINT (NOP, YIELD, WFE, WFI, SEV, BTI, PAC hints, ...): no-ops, except WFI,
                // which waits for an interrupt in the engine. WFE is a no-op: a vCPU spinning
                // on it polls, and the timer's event stream isn't needed to wake it.
                2 => {
                    if (i.op1 != 3) return error.Undefined;
                    if (isWfi(insn)) engine(b, insn, pc);
                },
                3 => {
                    if (i.op1 != 3) return error.Undefined;
                    switch (i.op2) {
                        2 => b.set(.excl_addr, b.imm(state.excl_none)), // CLREX
                        4, 5 => b.fence(), // DSB, DMB
                        // ISB: ends the block with an indirect exit, where JIT code looks whether
                        // other vCPUs queued something (code they rewrote) before it goes on.
                        6 => b.exit = .{ .indirect = b.pcRel(pc +% 4) },
                        else => return error.Undefined,
                    }
                },
                4 => if (insn & 0xffff_f0ff == 0xd500_401f)
                    b.set(.nzcv, b.bin(.xor, b.get(.nzcv), b.imm(1 << 29), .x)) // CFINV (FEAT_FlagM)
                else
                    try pstateField(b, i, insn, pc, ctx),
                else => return error.Undefined,
            }
        },
        1 => if (i.l) return error.Undefined else try sys(b, i, insn, pc, ctx),
        2, 3 => try mrsMsr(b, i, insn, pc, ctx),
    }
}

/// MSR (immediate) to SPSel, PAN, DAIFSet and DAIFClr.
fn pstateField(b: *ir.Builder, i: Sys, insn: u32, pc: u64, ctx: Context) Error!void {
    switch (pstateOp(i) orelse return error.Undefined) {
        .spsel, .pan => if (ctx.el == 0) return error.Undefined else engine(b, insn, pc),
        // Masking more can't make an interrupt deliverable, so it stays inline.
        .daif_set => if (ctx.el == 0 and !ctx.uma) engine(b, insn, pc) else {
            b.set(.daif, b.bin(.@"or", b.get(.daif), b.imm(@as(u64, i.crm) << 6), .x));
        },
        .daif_clr => if (ctx.el == 0 and !ctx.uma) engine(b, insn, pc) else {
            writeDaif(b, b.bin(.@"and", b.get(.daif), b.imm(~(@as(u64, i.crm) << 6)), .x), pc);
        },
    }
}

/// Writes DAIF and ends the block with an indirect exit to the next instruction, where JIT code
/// leaves if an interrupt is pending: the dispatcher takes it if it is now unmasked.
fn writeDaif(b: *ir.Builder, v: ir.Ref, pc: u64) void {
    b.set(.daif, v);
    b.exit = .{ .indirect = b.pcRel(pc +% 4) };
}

const PstateOp = enum { spsel, pan, daif_set, daif_clr };

/// WFI (HINT #3; also accepts any Rt, which the encoding ignores).
fn isWfi(insn: u32) bool {
    return insn & 0xffff_ffe0 == 0xd503_2060;
}

fn pstateOp(i: Sys) ?PstateOp {
    if (i.rt != 31) return null;
    return switch (@as(u6, i.op1) << 3 | i.op2) {
        0o04 => .pan,
        0o05 => .spsel,
        0o36 => .daif_set,
        0o37 => .daif_clr,
        else => null, // UAO, SSBS, DIT, TCO: not there
    };
}

/// The SYS instructions of ARMv8.0 at EL0/EL1.
const SysOp = enum {
    tlbi_all,
    tlbi_va,
    tlbi_asid,
    tlbi_va_all_asids,
    at_s1e1r,
    at_s1e1w,
    at_s1e1rp,
    at_s1e1wp,
    at_s1e0r,
    at_s1e0w,
    /// IC IALLU(IS), DC IVAC/ISW/CSW/CISW: no-ops, EL1 only.
    maintenance_el1,
    /// IC IVAU, DC CVAC/CVAU/CVAP/CIVAC: no-ops, at EL0 only with SCTLR_EL1.UCI.
    maintenance_uci,
    dc_zva,
};

fn sysOp(i: Sys) ?SysOp {
    const key = @as(u14, i.op1) << 11 | @as(u14, i.crn) << 7 | @as(u14, i.crm) << 3 | i.op2;
    const k = struct {
        fn f(op1: u3, crn: u4, crm: u4, op2: u3) u14 {
            return @as(u14, op1) << 11 | @as(u14, crn) << 7 | @as(u14, crm) << 3 | op2;
        }
    }.f;
    return switch (key) {
        k(0, 8, 3, 0), k(0, 8, 7, 0) => .tlbi_all, // VMALLE1IS, VMALLE1
        k(0, 8, 3, 1), k(0, 8, 7, 1), k(0, 8, 3, 5), k(0, 8, 7, 5) => .tlbi_va, // VAE1(IS), VALE1(IS)
        k(0, 8, 3, 2), k(0, 8, 7, 2) => .tlbi_asid, // ASIDE1(IS)
        k(0, 8, 3, 3), k(0, 8, 7, 3), k(0, 8, 3, 7), k(0, 8, 7, 7) => .tlbi_va_all_asids, // VAAE1(IS), VAALE1(IS)
        k(0, 7, 8, 0) => .at_s1e1r,
        k(0, 7, 8, 1) => .at_s1e1w,
        k(0, 7, 9, 0) => .at_s1e1rp,
        k(0, 7, 9, 1) => .at_s1e1wp,
        k(0, 7, 8, 2) => .at_s1e0r,
        k(0, 7, 8, 3) => .at_s1e0w,
        k(0, 7, 1, 0), k(0, 7, 5, 0), k(0, 7, 6, 1), k(0, 7, 6, 2), k(0, 7, 10, 2), k(0, 7, 14, 2) => .maintenance_el1,
        k(3, 7, 5, 1), k(3, 7, 10, 1), k(3, 7, 11, 1), k(3, 7, 12, 1), k(3, 7, 14, 1) => .maintenance_uci,
        k(3, 7, 4, 1) => .dc_zva,
        else => null,
    };
}

/// Whether EL0 may execute the SYS instruction: null if UNDEFINED there, false if trapped.
fn sysAllowedAtEl0(op: SysOp, sctlr: u64) ?bool {
    return switch (op) {
        .maintenance_uci => sctlr & sysreg.sctlr_uci != 0,
        .dc_zva => sctlr & sysreg.sctlr_dze != 0,
        else => null,
    };
}

fn sys(b: *ir.Builder, i: Sys, insn: u32, pc: u64, ctx: Context) Error!void {
    const op = sysOp(i) orelse return error.Undefined;
    if (ctx.el == 0) {
        const allowed = sysAllowedAtEl0(op, ctx.sctlr()) orelse return error.Undefined;
        if (!allowed) return engine(b, insn, pc);
    }
    switch (op) {
        .maintenance_el1, .maintenance_uci => {},
        .dc_zva => {
            // Zero the aligned 64-byte block: eight stores, the first of which faults if any
            // would (they are all on one page). 20 ops: it must fit `ir.max_insn_ops`.
            var addr = b.bin(.@"and", getX(b, i.rt), b.imm(~@as(u64, sysreg.dc_zva_bytes - 1)), .x);
            const zero = b.imm(0);
            const eight = b.imm(8);
            for (0..sysreg.dc_zva_bytes / 8) |k| {
                if (k != 0) addr = b.bin(.add, addr, eight, .x);
                b.store(addr, zero, .b64);
            }
        },
        else => engine(b, insn, pc),
    }
}

fn mrsMsr(b: *ir.Builder, i: Sys, insn: u32, pc: u64, ctx: Context) Error!void {
    const e = sysreg.encOf(insn);
    const info = sysreg.info(e) orelse return error.Undefined;
    sysreg.check(info, !i.l, ctx.el, ctx.sctlr()) catch |err| switch (err) {
        error.Undefined => return error.Undefined,
        error.Trap => return engine(b, insn, pc),
    };
    // EL0's access to the timer depends on CNTKCTL_EL1, which the context doesn't capture.
    if (ctx.el == 0 and info.el0 == .timer) return engine(b, insn, pc);
    // FPCR and FPSR: FP instructions (trapped by CPACR_EL1.FPEN), which access them where the
    // other FP instructions do (cpu/a64/simd.zig).
    if (lower_fp.isStatusRegister(insn)) {
        if (!ctx.fp) return lower_fp.trap(b, insn, pc);
        if (i.l) setX(b, i.rt, b.simd(insn, b.imm(0), 0)) else _ = b.simd(insn, getX(b, i.rt), 0);
        return;
    }
    if (i.l) { // MRS
        const v = switch (info.storage) {
            .reg => |r| b.get(r),
            .constant => |c| b.imm(c),
            .special => switch (e) {
                // At EL1 with SP_EL1 selected, the SP_EL0 bank holds SP_EL0.
                sysreg.enc(3, 0, 4, 1, 0) => if (ctx.spsel == 0) return error.Undefined else b.get(.sp_el0),
                sysreg.enc(3, 0, 4, 2, 0) => b.imm(ctx.spsel),
                sysreg.enc(3, 0, 4, 2, 2) => b.imm(@as(u64, ctx.el) << 2),
                else => return engine(b, insn, pc),
            },
        };
        setX(b, i.rt, v);
    } else { // MSR
        if (e == sysreg.enc(3, 3, 4, 2, 1)) return writeDaif(b, b.bin(.@"and", getX(b, i.rt), b.imm(state.daif_all), .x), pc);
        if (info.engine_write) return engine(b, insn, pc);
        switch (info.storage) {
            .reg => |r| {
                const v = getX(b, i.rt);
                b.set(r, if (info.mask == ~@as(u64, 0)) v else b.bin(.@"and", v, b.imm(info.mask), .x));
            },
            .constant => {},
            .special => switch (e) {
                sysreg.enc(3, 0, 4, 1, 0) => if (ctx.spsel == 0) return error.Undefined else b.set(.sp_el0, getX(b, i.rt)),
                else => return engine(b, insn, pc),
            },
        }
    }
}

// The engine side.

/// The ISS of an FP access trap from AArch64: CV = 1, COND = 0b1110.
const fp_access_iss = 0x1e0_0000;

fn xt(s: *const State, rt: u5) u64 {
    return if (rt == 31) 0 else s.regs[rt];
}

fn undefinedInstruction(s: *State) ?machine.Stop {
    exception.takeSync(s, .unknown, 0, s.pc);
    return null;
}

/// A trap of an MSR, MRS or system instruction to EL1 (EC 0x18).
fn trap(s: *State, i: Sys) ?machine.Stop {
    const iss = @as(u25, i.op0) << 20 | @as(u25, i.op2) << 17 | @as(u25, i.op1) << 14 |
        @as(u25, i.crn) << 10 | @as(u25, i.rt) << 5 | @as(u25, i.crm) << 1 | @intFromBool(i.l);
    exception.takeSync(s, .sys, iss, s.pc);
    return null;
}

/// Performs the `Exit.system` instruction `insn` at `state.pc`: it continues at the next
/// instruction or takes an exception. It stops for a bus error (DC ZVA, STXR), a WFI with no
/// interrupt pending (`Stop.idle`: the vCPU continues after the WFI) and PSCI's power-offs.
pub fn execute(m: *machine.Machine, cpu: machine.Vcpu, insn: u32) ?machine.Stop {
    const s = cpu.state;
    const pc = s.pc;
    if (lower_fp.isTrapped(insn)) {
        // FP is disabled (CPACR_EL1.FPEN), unless that changed since the block was translated:
        // then the instruction is translated again.
        if (Context.of(s).fp) return null;
        exception.takeSync(s, .fp_access, fp_access_iss, pc);
        return null;
    }
    if (insn == eret) {
        if (s.el == 0) return undefinedInstruction(s);
        exception.eret(s);
        return null;
    }
    if (insn >> 24 == 0xd4) {
        const imm: u16 = @truncate(insn >> 5);
        switch (insn >> 21 & 7) {
            0 => switch (insn & 3) {
                1 => exception.takeSync(s, .svc, imm, pc +% 4),
                2 => {
                    // PSCI handles HVC when the machine has it (Linux boots); otherwise HVC is
                    // UNDEFINED, as it is without EL2.
                    if (!m.psci or s.el == 0) return undefinedInstruction(s);
                    s.pc = pc +% 4;
                    return psci.call(m, cpu, imm);
                },
                else => return undefinedInstruction(s),
            },
            1 => exception.takeSync(s, .brk, imm, pc),
            else => return undefinedInstruction(s),
        }
        return null;
    }
    if (exclusive.isStore(insn)) return exclusive.store(m, cpu, insn);
    if (atomic.isCasPair(insn)) return atomic.casPair(m, cpu, insn);
    if (insn >> 22 != 0b1101010100) return undefinedInstruction(s);
    const i: Sys = @bitCast(insn);
    const sctlr = s.get(.sctlr_el1);
    s.pc = pc +% 4;
    switch (i.op0) {
        0 => {
            if (isWfi(insn)) return wait(m, cpu);
            const op = pstateOp(i) orelse return undo(s, pc, undefinedInstruction);
            if (i.crn != 4 or i.l) return undo(s, pc, undefinedInstruction);
            const el1_only = op == .spsel or op == .pan;
            if (s.el == 0 and (el1_only or sctlr & sysreg.sctlr_uma == 0)) {
                s.pc = pc;
                return if (el1_only) undefinedInstruction(s) else trap(s, i);
            }
            const bits = @as(u64, i.crm) << 6;
            switch (op) {
                .spsel => exception.selectSp(s, @intCast(s.el), @intCast(i.crm & 1)),
                .pan => exception.setPan(s, @intCast(i.crm & 1)),
                .daif_set => s.set(.daif, s.get(.daif) | bits),
                .daif_clr => s.set(.daif, s.get(.daif) & ~bits),
            }
        },
        1 => {
            const op = (if (i.l) null else sysOp(i)) orelse return undo(s, pc, undefinedInstruction);
            if (s.el == 0) {
                const allowed = sysAllowedAtEl0(op, sctlr) orelse return undo(s, pc, undefinedInstruction);
                if (!allowed) {
                    s.pc = pc;
                    return trap(s, i);
                }
            }
            return sysOperation(m, cpu, op, xt(s, i.rt), pc, i.crm == 3);
        },
        2, 3 => {
            const e = sysreg.encOf(insn);
            const info = sysreg.info(e) orelse return undo(s, pc, undefinedInstruction);
            sysreg.check(info, !i.l, s.el, sctlr) catch |err| {
                s.pc = pc;
                return switch (err) {
                    error.Undefined => undefinedInstruction(s),
                    error.Trap => trap(s, i),
                };
            };
            if (s.el == 0 and info.el0 == .timer and !timer.el0Allowed(s, e)) {
                s.pc = pc;
                return trap(s, i);
            }
            if (i.l) {
                switch (e) {
                    timer.cntpct, timer.cntvct, timer.cntp_tval, timer.cntv_tval => m.readCounter(cpu),
                    else => {},
                }
                const v = sysreg.read(s, e, info) catch return undo(s, pc, undefinedInstruction);
                if (i.rt != 31) s.regs[i.rt] = v;
            } else {
                const effect = sysreg.write(s, e, info, xt(s, i.rt)) catch return undo(s, pc, undefinedInstruction);
                switch (effect) {
                    .none => {},
                    .regime => {
                        s.fast_tlb.flush();
                        m.publishSpace(cpu);
                    },
                    .user_regime => {
                        s.fast_tlb.flushLower();
                        m.publishSpace(cpu);
                    },
                    .timer => m.updateTimers(cpu),
                }
            }
        },
    }
    return null;
}

/// WFI: the vCPU waits until an interrupt is pending at its CPU interface, whether or not
/// PSTATE masks it. With none pending yet, the run returns `idle` (the PC is already past the
/// WFI), so the host can sleep until the next timer deadline or an interrupt from outside.
fn wait(m: *machine.Machine, cpu: machine.Vcpu) ?machine.Stop {
    m.updateTimers(cpu);
    if (@atomicLoad(u32, &cpu.state.irq, .monotonic) != 0) return null;
    timer.markIdle(cpu.state);
    return .idle;
}

/// Takes `exception` for the instruction at `pc` after all.
fn undo(s: *State, pc: u64, comptime take: fn (*State) ?machine.Stop) ?machine.Stop {
    s.pc = pc;
    return take(s);
}

/// Performs a SYS instruction. `shareable`: a TLBI ...IS (CRm 3), for every vCPU.
fn sysOperation(m: *machine.Machine, cpu: machine.Vcpu, op: SysOp, arg: u64, pc: u64, shareable: bool) ?machine.Stop {
    const s = cpu.state;
    const as16 = s.get(.tcr_el1) & sysreg.tcr_as != 0;
    const asid: u16 = @truncate(if (as16) arg >> 48 else arg >> 48 & 0xff);
    // TLBI names the page by VA[55:12] in bits 43:0.
    const va = tlb.normalize((arg & ((1 << 44) - 1)) << 12);
    const what: block_cache.Translations = switch (op) {
        .tlbi_all => .all,
        .tlbi_va => .{ .va = .{ .va = va, .asid = asid } },
        .tlbi_asid => .{ .asid = asid },
        .tlbi_va_all_asids => .{ .va = .{ .va = va, .asid = null } },
        .at_s1e1r, .at_s1e1w, .at_s1e1rp, .at_s1e1wp, .at_s1e0r, .at_s1e0w => {
            const write = op == .at_s1e1w or op == .at_s1e1wp or op == .at_s1e0w;
            const as: mmu.As = switch (op) {
                .at_s1e0r, .at_s1e0w => .el0,
                .at_s1e1rp, .at_s1e1wp => .of(s),
                else => .el1,
            };
            s.set(.par_el1, m.translateAt(cpu, arg, write, as));
            return null;
        },
        .maintenance_el1, .maintenance_uci => return null,
        .dc_zva => {
            // Normally lowered inline (as stores); here for completeness.
            const base = arg & ~@as(u64, sysreg.dc_zva_bytes - 1);
            for (0..sysreg.dc_zva_bytes / 8) |k| {
                switch (m.store(cpu, base +% 8 * k, .b64, 0, false)) {
                    .ok => {},
                    .fault => |f| {
                        exception.takeAbort(s, f, base +% 8 * k, .write, pc);
                        return null;
                    },
                    .bus_error => |pa| {
                        s.pc = pc;
                        return .{ .bus_error = .{ .pc = pc, .addr = pa } };
                    },
                }
            }
            return null;
        },
    };
    if (shareable) m.flushAll(cpu, what) else m.flush(cpu, what);
    return null;
}

test sysOp {
    const Case = struct { u32, ?SysOp };
    for ([_]Case{
        .{ 0xd508_871f, .tlbi_all }, // tlbi vmalle1
        .{ 0xd508_8320, .tlbi_va }, // tlbi vae1is, x0
        .{ 0xd508_8740, .tlbi_asid }, // tlbi aside1, x0
        .{ 0xd508_87e0, .tlbi_va_all_asids }, // tlbi vaale1, x0
        .{ 0xd508_7860, .at_s1e0w }, // at s1e0w, x0
        .{ 0xd508_7900, .at_s1e1rp }, // at s1e1rp, x0 (FEAT_PAN2)
        .{ 0xd508_7920, .at_s1e1wp }, // at s1e1wp, x0
        .{ 0xd508_751f, .maintenance_el1 }, // ic iallu
        .{ 0xd508_7640, .maintenance_el1 }, // dc isw, x0
        .{ 0xd50b_7b20, .maintenance_uci }, // dc cvau, x0
        .{ 0xd50b_7520, .maintenance_uci }, // ic ivau, x0
        .{ 0xd50b_7c20, .maintenance_uci }, // dc cvap, x0 (FEAT_DPB)
        .{ 0xd50b_7d20, null }, // dc cvadp, x0 (FEAT_DPB2)
        .{ 0xd50b_7420, .dc_zva }, // dc zva, x0
        .{ 0xd50c_879f, null }, // tlbi alle1: EL2
    }) |c| {
        try std.testing.expectEqual(c[1], sysOp(@bitCast(c[0])));
    }
    // At EL0, cache maintenance by VA and DC ZVA depend on SCTLR_EL1.UCI and DZE; the rest is
    // UNDEFINED.
    try std.testing.expectEqual(false, sysAllowedAtEl0(.maintenance_uci, 0));
    try std.testing.expectEqual(true, sysAllowedAtEl0(.dc_zva, sysreg.sctlr_dze));
    try std.testing.expectEqual(null, sysAllowedAtEl0(.tlbi_all, ~@as(u64, 0)));
}

test "DC ZVA fits into one instruction's ops" {
    var storage: [ir.max_insn_ops]ir.Op = undefined;
    var b: ir.Builder = .init(0, &storage);
    const s: State = .{};
    var code: [4]u8 = undefined;
    std.mem.writeInt(u32, &code, 0xd50b_7420, .little); // dc zva, x0
    decode.translateOne(&b, &code, .of(&s));
    try std.testing.expectEqual(1, b.block().insns);
    var stores: u32 = 0;
    for (b.block().ops) |op| stores += @intFromBool(op == .store);
    try std.testing.expectEqual(8, stores);
}
