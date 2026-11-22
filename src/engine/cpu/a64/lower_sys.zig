//! The system instruction space: hints, barriers, PSTATE writes, MRS/MSR, SYS (TLBI, AT, IC,
//! DC), exception generation (SVC, HVC, BRK) and ERET.
//!
//! What can run inline is lowered to IR: hints and barriers (nothing, or the end of the block
//! for ISB), MRS/MSR of plain registers (`get`/`set`, cpu/sysreg.zig), MSR DAIFSet, cache
//! maintenance (nothing: guest RAM is coherent and the code map catches code writes) and DC ZVA
//! (stores). Everything else ends the block with `Exit.system`, which `execute` performs in the
//! engine with the full checks, including the EL0 traps of SCTLR_EL1 (EC 0x18).
//!
//! Barriers: one vCPU sees its own accesses in order, and TLB maintenance takes effect when the
//! TLBI executes, so DSB and DMB have nothing to wait for (stage 5c maps them to wasm fences for
//! SMP). ISB ends the block, so the next instruction is translated in the new context.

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
const machine = @import("../../vm/machine.zig");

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
                // HINT (NOP, YIELD, WFE, WFI, SEV, BTI, PAC hints, ...): no-ops for now; WFI
                // becomes a wait for the interrupt controller in stage 5b.
                2 => if (i.op1 != 3) return error.Undefined,
                3 => {
                    if (i.op1 != 3) return error.Undefined;
                    switch (i.op2) {
                        2, 4, 5 => {}, // CLREX (no exclusives yet), DSB, DMB
                        6 => b.exit = .{ .jump = pc + 4 }, // ISB
                        else => return error.Undefined,
                    }
                },
                4 => try pstateField(b, i, insn, pc, ctx),
                else => return error.Undefined,
            }
        },
        1 => if (i.l) return error.Undefined else try sys(b, i, insn, pc, ctx),
        2, 3 => try mrsMsr(b, i, insn, pc, ctx),
    }
}

/// MSR (immediate) to SPSel, DAIFSet and DAIFClr.
fn pstateField(b: *ir.Builder, i: Sys, insn: u32, pc: u64, ctx: Context) Error!void {
    switch (pstateOp(i) orelse return error.Undefined) {
        .spsel => if (ctx.el == 0) return error.Undefined else engine(b, insn, pc),
        // Masking more can't make an interrupt deliverable, so it stays inline.
        .daif_set => if (ctx.el == 0 and !ctx.uma) engine(b, insn, pc) else {
            b.set(.daif, b.bin(.@"or", b.get(.daif), b.imm(@as(u64, i.crm) << 6), .x));
        },
        .daif_clr => engine(b, insn, pc),
    }
}

const PstateOp = enum { spsel, daif_set, daif_clr };

fn pstateOp(i: Sys) ?PstateOp {
    if (i.rt != 31) return null;
    return switch (@as(u6, i.op1) << 3 | i.op2) {
        0o05 => .spsel,
        0o36 => .daif_set,
        0o37 => .daif_clr,
        else => null, // UAO, PAN, SSBS, DIT, TCO: not in ARMv8.0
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
    at_s1e0r,
    at_s1e0w,
    /// IC IALLU(IS), DC IVAC/ISW/CSW/CISW: no-ops, EL1 only.
    maintenance_el1,
    /// IC IVAU, DC CVAC/CVAU/CIVAC: no-ops, at EL0 only with SCTLR_EL1.UCI.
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
        k(0, 7, 8, 2) => .at_s1e0r,
        k(0, 7, 8, 3) => .at_s1e0w,
        k(0, 7, 1, 0), k(0, 7, 5, 0), k(0, 7, 6, 1), k(0, 7, 6, 2), k(0, 7, 10, 2), k(0, 7, 14, 2) => .maintenance_el1,
        k(3, 7, 5, 1), k(3, 7, 10, 1), k(3, 7, 11, 1), k(3, 7, 14, 1) => .maintenance_uci,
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
            // would (they are all on one page).
            const base = b.bin(.@"and", getX(b, i.rt), b.imm(~@as(u64, sysreg.dc_zva_bytes - 1)), .x);
            const zero = b.imm(0);
            for (0..sysreg.dc_zva_bytes / 8) |k| {
                const addr = if (k == 0) base else b.bin(.add, base, b.imm(8 * k), .x);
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

fn xt(s: *const State, rt: u5) u64 {
    return if (rt == 31) 0 else s.regs[rt];
}

fn undefinedInstruction(s: *State) void {
    exception.takeSync(s, .unknown, 0, s.pc);
}

/// A trap of an MSR, MRS or system instruction to EL1 (EC 0x18).
fn trap(s: *State, i: Sys) void {
    const iss = @as(u25, i.op0) << 20 | @as(u25, i.op2) << 17 | @as(u25, i.op1) << 14 |
        @as(u25, i.crn) << 10 | @as(u25, i.rt) << 5 | @as(u25, i.crm) << 1 | @intFromBool(i.l);
    exception.takeSync(s, .sys, iss, s.pc);
}

/// Performs the `Exit.system` instruction `insn` at `state.pc`: it continues at the next
/// instruction or takes an exception. Only a bus error (DC ZVA) stops.
pub fn execute(m: *machine.Machine, cpu: machine.Vcpu, insn: u32) ?machine.Stop {
    var addr: u64 = 0;
    run(m, cpu, insn, &addr) catch |err| switch (err) {
        error.BusError => return .{ .bus_error = .{ .pc = cpu.state.pc, .addr = addr } },
    };
    return null;
}

/// On `error.BusError`, `bus_addr` is the physical address.
fn run(m: *machine.Machine, cpu: machine.Vcpu, insn: u32, bus_addr: *u64) error{BusError}!void {
    const s = cpu.state;
    const pc = s.pc;
    if (insn == eret) {
        if (s.el == 0) return undefinedInstruction(s);
        return exception.eret(s);
    }
    if (insn >> 24 == 0xd4) {
        const imm: u16 = @truncate(insn >> 5);
        switch (insn >> 21 & 7) {
            0 => switch (insn & 3) {
                1 => exception.takeSync(s, .svc, imm, pc + 4),
                2 => {
                    // HVC goes to the engine's handler (PSCI, stage 5b); without one it is
                    // UNDEFINED, as it is without EL2.
                    const handler = m.hvc orelse return undefinedInstruction(s);
                    if (s.el == 0) return undefinedInstruction(s);
                    handler(m, s, imm);
                    s.pc = pc + 4;
                },
                else => undefinedInstruction(s),
            },
            1 => exception.takeSync(s, .brk, imm, pc),
            else => undefinedInstruction(s),
        }
        return;
    }
    if (insn >> 22 != 0b1101010100) return undefinedInstruction(s);
    const i: Sys = @bitCast(insn);
    const sctlr = s.get(.sctlr_el1);
    s.pc = pc + 4;
    switch (i.op0) {
        0 => {
            const op = pstateOp(i) orelse return undo(s, pc, undefinedInstruction);
            if (i.crn != 4 or i.l) return undo(s, pc, undefinedInstruction);
            if (s.el == 0 and (op == .spsel or sctlr & sysreg.sctlr_uma == 0)) {
                s.pc = pc;
                return if (op == .spsel) undefinedInstruction(s) else trap(s, i);
            }
            const bits = @as(u64, i.crm) << 6;
            switch (op) {
                .spsel => exception.selectSp(s, @intCast(s.el), @intCast(i.crm & 1)),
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
            try sysOperation(m, cpu, op, xt(s, i.rt), pc, bus_addr);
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
            if (i.l) {
                const v = sysreg.read(s, e, info) catch return undo(s, pc, undefinedInstruction);
                if (i.rt != 31) s.regs[i.rt] = v;
            } else {
                const effect = sysreg.write(s, e, info, xt(s, i.rt)) catch return undo(s, pc, undefinedInstruction);
                if (effect == .regime) s.fast_tlb.flush();
            }
        },
    }
}

/// Takes `exception` for the instruction at `pc` after all.
fn undo(s: *State, pc: u64, comptime take: fn (*State) void) void {
    s.pc = pc;
    take(s);
}

fn sysOperation(m: *machine.Machine, cpu: machine.Vcpu, op: SysOp, arg: u64, pc: u64, bus_addr: *u64) error{BusError}!void {
    const s = cpu.state;
    const as16 = s.get(.tcr_el1) & sysreg.tcr_as != 0;
    const asid: u16 = @truncate(if (as16) arg >> 48 else arg >> 48 & 0xff);
    // TLBI names the page by VA[55:12] in bits 43:0.
    const va = tlb.normalize((arg & ((1 << 44) - 1)) << 12);
    switch (op) {
        .tlbi_all => {
            cpu.tlb.flushAll();
            cpu.cache.invalidateTranslations(.all);
        },
        .tlbi_va => {
            cpu.tlb.flushVa(va, asid);
            cpu.cache.invalidateTranslations(.{ .va = .{ .va = va, .asid = asid } });
        },
        .tlbi_asid => {
            cpu.tlb.flushAsid(asid);
            cpu.cache.invalidateTranslations(.{ .asid = asid });
        },
        .tlbi_va_all_asids => {
            cpu.tlb.flushVa(va, null);
            cpu.cache.invalidateTranslations(.{ .va = .{ .va = va, .asid = null } });
        },
        .at_s1e1r, .at_s1e1w, .at_s1e0r, .at_s1e0w => {
            const write = op == .at_s1e1w or op == .at_s1e0w;
            const el: u1 = if (op == .at_s1e0r or op == .at_s1e0w) 0 else 1;
            s.set(.par_el1, mmu.at(&m.bus, s, cpu.tlb, arg, write, el));
            return;
        },
        .maintenance_el1, .maintenance_uci => return,
        .dc_zva => {
            // Normally lowered inline (as stores); here for completeness.
            const base = arg & ~@as(u64, sysreg.dc_zva_bytes - 1);
            for (0..sysreg.dc_zva_bytes / 8) |k| {
                switch (m.store(cpu, base + 8 * k, .b64, 0, false)) {
                    .ok => {},
                    .fault => |f| return exception.takeAbort(s, f, base + 8 * k, .write, pc),
                    .bus_error => |pa| {
                        s.pc = pc;
                        bus_addr.* = pa;
                        return error.BusError;
                    },
                }
            }
            return;
        },
    }
    // TLB maintenance: the fast TLB is not ASID-tagged, so it goes entirely.
    s.fast_tlb.flush();
}

test sysOp {
    const Case = struct { u32, ?SysOp };
    for ([_]Case{
        .{ 0xd508_871f, .tlbi_all }, // tlbi vmalle1
        .{ 0xd508_8320, .tlbi_va }, // tlbi vae1is, x0
        .{ 0xd508_8740, .tlbi_asid }, // tlbi aside1, x0
        .{ 0xd508_87e0, .tlbi_va_all_asids }, // tlbi vaale1, x0
        .{ 0xd508_7860, .at_s1e0w }, // at s1e0w, x0
        .{ 0xd508_751f, .maintenance_el1 }, // ic iallu
        .{ 0xd508_7640, .maintenance_el1 }, // dc isw, x0
        .{ 0xd50b_7b20, .maintenance_uci }, // dc cvau, x0
        .{ 0xd50b_7520, .maintenance_uci }, // ic ivau, x0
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
