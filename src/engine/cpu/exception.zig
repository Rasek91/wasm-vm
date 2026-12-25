//! Exception entry and return. The guest has EL0 and EL1 only, in AArch64, so every exception
//! is taken to EL1 (PSCI's HVCs are handled by the engine before they get here).
//!
//! Entry saves PSTATE in SPSR_EL1 and the preferred return address in ELR_EL1, writes ESR_EL1
//! (and FAR_EL1 for aborts), switches to EL1h with D, A, I and F masked and continues at the
//! vector: VBAR_EL1 + 0x000 (from EL1 with SP_EL0), 0x200 (from EL1 with SP_EL1) or 0x400 (from
//! EL0), plus 0x80 per kind (synchronous, IRQ, FIQ, SError).
//!
//! Interrupts are level-triggered lines in `State.irq` that the interrupt controller
//! (dev/gic.zig) sets; the dispatcher calls `pendingInterrupt` between dispatch steps and
//! `takeInterrupt` if one is unmasked.

const std = @import("std");
const state = @import("state.zig");
const State = state.State;
const sysreg = @import("sysreg.zig");
const Fault = @import("mmu.zig").Fault;

/// Exception classes (ESR_ELx.EC).
pub const Class = enum(u6) {
    unknown = 0x00,
    /// An FP/AdvSIMD instruction trapped by CPACR_EL1.FPEN.
    fp_access = 0x07,
    illegal_state = 0x0e,
    svc = 0x15,
    hvc = 0x16,
    smc = 0x17,
    /// MSR, MRS or a system instruction trapped by an SCTLR_EL1 control.
    sys = 0x18,
    iabort_lower = 0x20,
    iabort = 0x21,
    pc_align = 0x22,
    dabort_lower = 0x24,
    dabort = 0x25,
    brk = 0x3c,
    _,
};

pub const Kind = enum(u2) { sync, irq, fiq, serror };

/// ESR_ELx: the class, IL = 1 (all instructions are 32-bit) and the syndrome.
pub fn syndrome(ec: Class, iss: u25) u32 {
    return @as(u32, @intFromEnum(ec)) << 26 | 1 << 25 | iss;
}

/// PSTATE in the SPSR format: NZCV, PAN, IL, DAIF and M (EL and SP; M[4] = 0 for AArch64).
pub fn pstate(s: *const State) u64 {
    return (s.get(.nzcv) & 0xf000_0000) | @as(u64, s.pan) << 22 | @as(u64, s.il) << 20 | (s.get(.daif) & state.daif_all) |
        @as(u64, s.el) << 2 | s.spsel;
}

/// Sets PSTATE.PAN. JIT code and the interpreter don't look at it: with PAN set, the fast TLB of EL1
/// has no page that EL0 may access, so an access to one gets to `mmu.translate`, which does.
pub fn setPan(s: *State, pan: u1) void {
    if (pan == 1 and s.pan == 0) s.fast_tlb.dropUser();
    s.pan = pan;
}

/// Switches PSTATE.EL and PSTATE.SP, banking the stack pointer: the current one lives in
/// `Reg.sp`, the other one in its bank.
pub fn selectSp(s: *State, el: u1, spsel: u1) void {
    const sp = if (el == 0) 0 else spsel;
    s.set(bank(s.el, s.spsel), s.get(.sp));
    s.set(.sp, s.get(bank(el, sp)));
    s.el = el;
    s.spsel = sp;
}

fn bank(el: u8, spsel: u8) state.Reg {
    return if (el == 0 or spsel == 0) .sp_el0 else .sp_el1;
}

/// Takes an exception of `kind` to EL1, returning to `return_pc` later. It sets PAN if
/// SCTLR_EL1.SPAN is 0 (else PAN stays as it is) and clears the exclusive monitor, as an
/// implementation may.
pub fn enter(s: *State, kind: Kind, return_pc: u64) void {
    const offset: u64 = if (s.el == 0) 0x400 else if (s.spsel == 1) 0x200 else 0;
    s.set(.spsr_el1, pstate(s));
    s.set(.elr_el1, return_pc);
    selectSp(s, 1, 1);
    s.set(.daif, state.daif_all);
    s.set(.excl_addr, state.excl_none);
    s.il = 0;
    if (s.get(.sctlr_el1) & sysreg.sctlr_span == 0) setPan(s, 1);
    s.pc = s.get(.vbar_el1) + offset + 0x80 * @as(u64, @intFromEnum(kind));
}

/// Takes a synchronous exception. `return_pc` is the preferred return address: the faulting
/// instruction, or the next one for SVC and HVC.
pub fn takeSync(s: *State, ec: Class, iss: u25, return_pc: u64) void {
    s.set(.esr_el1, syndrome(ec, iss));
    enter(s, .sync, return_pc);
}

/// What an abort was doing when it faulted.
pub const AbortKind = enum { read, write, fetch };

/// Takes an instruction or data abort on `va` for the instruction at `pc`.
pub fn takeAbort(s: *State, fault: Fault, va: u64, kind: AbortKind, pc: u64) void {
    const lower = s.el == 0;
    const ec: Class = switch (kind) {
        .fetch => if (lower) .iabort_lower else .iabort,
        .read, .write => if (lower) .dabort_lower else .dabort,
    };
    // ISV = 0: no instruction syndrome. WnR (bit 6) for writes.
    const iss: u25 = @as(u25, fault.status()) | @as(u25, @intFromBool(kind == .write)) << 6;
    s.set(.far_el1, if (fault.next_page) (va | 0xfff) +% 1 else va);
    takeSync(s, ec, iss, pc);
}

/// A misaligned PC: FAR holds it.
pub fn takePcAlignment(s: *State, pc: u64) void {
    s.set(.far_el1, pc);
    takeSync(s, .pc_align, 0, pc);
}

/// The unmasked interrupt with the highest priority, if one is pending.
pub fn pendingInterrupt(s: *const State) ?Kind {
    const lines = @atomicLoad(u32, &s.irq, .monotonic);
    if (lines == 0) return null;
    const daif = s.get(.daif);
    if (lines & 2 != 0 and daif & state.daif_f == 0) return .fiq;
    if (lines & 1 != 0 and daif & state.daif_i == 0) return .irq;
    return null;
}

/// Takes an interrupt between instructions: it returns to the PC.
pub fn takeInterrupt(s: *State, kind: Kind) void {
    enter(s, kind, s.pc);
}

/// ERET: restores PSTATE from SPSR_EL1 and continues at ELR_EL1. A return to AArch32, to an EL
/// above 1, or to EL0 with SP_ELx is illegal: it keeps EL and SP and sets PSTATE.IL, so the
/// next instruction takes an Illegal State exception.
pub fn eret(s: *State) void {
    const spsr = s.get(.spsr_el1);
    const m: u5 = @truncate(spsr);
    const el: u2 = @truncate(m >> 2);
    const illegal = m >> 4 != 0 or el > 1 or (el == 0 and m & 1 != 0) or m & 2 != 0;
    s.set(.nzcv, spsr & 0xf000_0000);
    s.set(.daif, spsr & state.daif_all);
    setPan(s, @truncate(spsr >> 22));
    // An exception return clears the exclusive monitor (cpu/exclusive.zig).
    s.set(.excl_addr, state.excl_none);
    if (illegal) {
        s.il = 1;
    } else {
        selectSp(s, @intCast(el), @intCast(m & 1));
        s.il = @intCast(spsr >> 20 & 1);
    }
    s.pc = s.get(.elr_el1);
}

test "exception entry from EL0 and return" {
    var s: State = .{};
    s.set(.vbar_el1, 0x4000_0800);
    s.set(.sp, 0x1000); // SP_EL1
    // Drop to EL0 with ERET.
    s.set(.spsr_el1, 0x2000_0000); // EL0t, C set, nothing masked
    s.set(.elr_el1, 0x40_0000);
    s.set(.sp_el0, 0x7000);
    eret(&s);
    try std.testing.expectEqual(0, s.el);
    try std.testing.expectEqual(0x40_0000, s.pc);
    try std.testing.expectEqual(0x7000, s.get(.sp));
    try std.testing.expectEqual(0x2000_0000, s.get(.nzcv));
    try std.testing.expectEqual(0, s.get(.daif));

    // SVC #5 at 0x40_0010.
    s.pc = 0x40_0010;
    takeSync(&s, .svc, 5, s.pc + 4);
    try std.testing.expectEqual(1, s.el);
    try std.testing.expectEqual(1, s.spsel);
    try std.testing.expectEqual(0x4000_0800 + 0x400, s.pc);
    try std.testing.expectEqual(0x1000, s.get(.sp));
    try std.testing.expectEqual(0x7000, s.get(.sp_el0));
    try std.testing.expectEqual(0x40_0014, s.get(.elr_el1));
    try std.testing.expectEqual(0x2000_0000, s.get(.spsr_el1));
    try std.testing.expectEqual(0x5600_0005, s.get(.esr_el1));
    try std.testing.expectEqual(state.daif_all, s.get(.daif));

    // And back.
    eret(&s);
    try std.testing.expectEqual(0x40_0014, s.pc);
    try std.testing.expectEqual(0, s.el);
    try std.testing.expectEqual(0x7000, s.get(.sp));
    try std.testing.expectEqual(0x1000, s.get(.sp_el1));
}

test "PAN: exceptions set it unless SCTLR_EL1.SPAN is set, and ERET restores it" {
    var s: State = .{};
    s.el = 0;
    s.spsel = 0;
    // SPAN is set at reset: PAN stays as it is.
    takeSync(&s, .svc, 0, 0x100);
    try std.testing.expectEqual(0, s.pan);
    eret(&s);
    s.set(.sctlr_el1, s.get(.sctlr_el1) & ~@as(u64, sysreg.sctlr_span));
    takeSync(&s, .svc, 0, 0x100);
    try std.testing.expectEqual(1, s.pan);
    try std.testing.expectEqual(0, s.get(.spsr_el1) >> 22 & 1);
    // An interrupt while the kernel has it off (or on): back to that after it.
    for ([_]u1{ 0, 1 }) |pan| {
        setPan(&s, pan);
        takeInterrupt(&s, .irq);
        try std.testing.expectEqual(1, s.pan);
        try std.testing.expectEqual(pan, s.get(.spsr_el1) >> 22 & 1);
        eret(&s);
        try std.testing.expectEqual(pan, s.pan);
    }
    // An illegal return restores it too.
    s.set(.spsr_el1, 0b01001);
    eret(&s);
    try std.testing.expectEqual(.{ 1, 0 }, .{ s.il, s.pan });
}

test "exceptions from EL1 use the current-EL vectors" {
    var s: State = .{};
    s.set(.vbar_el1, 0x8000);
    takeSync(&s, .brk, 0, 0x100); // EL1h
    try std.testing.expectEqual(0x8200, s.pc);
    try std.testing.expectEqual(0x3c5, s.get(.spsr_el1)); // DAIF masked, EL1h
    selectSp(&s, 1, 0); // EL1t
    takeInterrupt(&s, .irq);
    try std.testing.expectEqual(0x8080, s.pc);
    try std.testing.expectEqual(0x3c4, s.get(.spsr_el1));
}

test "interrupts are taken only when unmasked" {
    var s: State = .{};
    s.irq = 1;
    try std.testing.expectEqual(null, pendingInterrupt(&s));
    s.set(.daif, state.daif_f);
    try std.testing.expectEqual(Kind.irq, pendingInterrupt(&s));
    s.irq = 3;
    try std.testing.expectEqual(Kind.irq, pendingInterrupt(&s));
    s.set(.daif, 0);
    try std.testing.expectEqual(Kind.fiq, pendingInterrupt(&s));
}

test "illegal exception returns set PSTATE.IL" {
    var s: State = .{};
    s.set(.spsr_el1, 0b01001); // EL2h: not implemented
    s.set(.elr_el1, 0x1234);
    eret(&s);
    try std.testing.expectEqual(1, s.il);
    try std.testing.expectEqual(1, s.el);
    try std.testing.expectEqual(0x1234, s.pc);
    takeSync(&s, .illegal_state, 0, s.pc);
    try std.testing.expectEqual(0, s.il);
    try std.testing.expectEqual(1, s.get(.spsr_el1) >> 20 & 1);
}
