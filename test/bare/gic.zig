//! Bare-metal GICv2 test: the distributor's ID registers and banked ITARGETSR, an SGI to the
//! own CPU, an SPI made pending by software, priorities (the highest first, a lower one can't
//! preempt an active higher one, the priority mask), IAR/EOIR/RPR/HPPIR and the spurious ID,
//! and the PL011's transmit interrupt (SPI 33) taken through the IRQ vector. It prints
//! `gic ok` or `gic FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var failures: u32 = 0;
/// What the IRQ handler acknowledged, in order.
var seen: [16]u32 = undefined;
var n_seen: u32 = 0;
/// The running priority the handler saw.
var running: u32 = 0;
var uart_irqs: u32 = 0;

const uart_imsc: *volatile u32 = @ptrFromInt(0x0900_0038);
const uart_mis: *volatile u32 = @ptrFromInt(0x0900_0040);
const uart_icr: *volatile u32 = @ptrFromInt(0x0900_0044);
const uart_tx = 1 << 5;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print(" FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

fn pend(id: u32) void {
    rt.gicd(rt.gicd_ispendr + id / 32 * 4).* = @as(u32, 1) << @intCast(id % 32);
}

export fn main() void {
    // ITLinesNumber 3 (128 lines), one CPU; the banked targets of the SGIs and PPIs are this CPU.
    check(0x01, rt.gicd(rt.gicd_typer).* & 0xff == 3);
    check(0x02, rt.gicd(rt.gicd_itargetsr).* == 0x0101_0101);
    check(0x03, rt.gicd(rt.gicd_itargetsr + 28).* == 0x0101_0101);
    rt.gicInit();
    check(0x04, rt.gicc(rt.gicc_iar).* == rt.spurious);
    check(0x05, rt.gicc(rt.gicc_rpr).* == 0xff);

    // The PL011's transmit interrupt, while printing the name of the test.
    rt.gicEnable(33, 0xa0);
    uart_icr.* = 0x7ff;
    uart_imsc.* = uart_tx;
    rt.enableIrqs();
    rt.print("gic");
    rt.disableIrqs();
    uart_imsc.* = 0;
    check(0x10, uart_irqs == 3);
    check(0x11, uart_mis.* == 0);

    // An SGI to this CPU (target list filter 0b10), with the source CPU in IAR[12:10].
    rt.gicEnable(1, 0x80);
    rt.gicd(rt.gicd_sgir).* = 2 << 24 | 1;
    rt.enableIrqs();
    asm volatile ("isb" ::: .{ .memory = true });
    rt.disableIrqs();
    check(0x20, n_seen == 1 and seen[0] == 1);
    check(0x21, running == 0x80);
    check(0x22, rt.gicc(rt.gicc_rpr).* == 0xff);

    // Often enough for the JIT to compile it: an SGI that came while IRQs were masked is taken
    // before the instruction after the unmask, with DAIFClr and with an MSR of DAIF, and only then.
    var late = false;
    var early = false;
    for (0..400) |round| {
        n_seen = 0;
        const before, const after = unmask(round % 4 < 2, round % 2 == 0);
        if (before != 0) early = true;
        if (after != @intFromBool(round % 2 == 0)) late = true;
    }
    check(0x23, !early);
    check(0x24, !late);

    // An SPI pended by software.
    n_seen = 0;
    rt.gicEnable(40, 0xa0);
    pend(40);
    check(0x30, rt.gicc(rt.gicc_hppir).* == 40);
    rt.enableIrqs();
    asm volatile ("isb" ::: .{ .memory = true });
    rt.disableIrqs();
    check(0x31, n_seen == 1 and seen[0] == 40);

    // Priorities, with the handler out of the picture (IRQs masked): the highest first, a
    // lower one can't preempt it, the end of interrupt lets it in.
    rt.gicEnable(41, 0x80);
    rt.gicEnable(42, 0x40);
    pend(41);
    pend(42);
    check(0x40, rt.gicc(rt.gicc_hppir).* == 42);
    check(0x41, rt.gicc(rt.gicc_iar).* == 42);
    check(0x42, rt.gicc(rt.gicc_rpr).* == 0x40);
    check(0x43, rt.gicc(rt.gicc_iar).* == rt.spurious);
    rt.gicc(rt.gicc_eoir).* = 42;
    check(0x44, rt.gicc(rt.gicc_rpr).* == 0xff);
    // The priority mask: 0x80 is not below 0x80.
    rt.gicc(rt.gicc_pmr).* = 0x80;
    check(0x45, rt.gicc(rt.gicc_iar).* == rt.spurious);
    rt.gicc(rt.gicc_pmr).* = 0xf0;
    check(0x46, rt.gicc(rt.gicc_iar).* == 41);
    // A higher priority preempts the active lower one.
    pend(42);
    check(0x47, rt.gicc(rt.gicc_iar).* == 42);
    rt.gicc(rt.gicc_eoir).* = 42;
    rt.gicc(rt.gicc_eoir).* = 41;
    check(0x48, rt.gicc(rt.gicc_rpr).* == 0xff);
    // Disabled interrupts stay pending but aren't signaled; ICPENDR clears them.
    rt.gicd(rt.gicd_icenabler + 4).* = 1 << 9;
    pend(41);
    check(0x49, rt.gicc(rt.gicc_iar).* == rt.spurious);
    check(0x4a, rt.gicd(rt.gicd_ispendr + 4).* & 1 << 9 != 0);
    rt.gicd(rt.gicd_icpendr + 4).* = 1 << 9;
    check(0x4b, rt.gicd(rt.gicd_ispendr + 4).* & 1 << 9 == 0);

    rt.print(if (failures == 0) " ok\n" else "\n");
}

/// Masks IRQs, sends this CPU an SGI if `send` (else to no CPU), and unmasks them: how many
/// interrupts were taken before that, and by the instruction after it.
noinline fn unmask(clear: bool, send: bool) struct { u32, u32 } {
    var before: u32 = undefined;
    var after: u32 = undefined;
    asm volatile (
        \\ msr daifset, #2
        \\ str %[sgi:w], [%[sgir]]
        \\ isb
        \\ ldr %[before:w], [%[n]]
        \\ cbz %[clear:w], 1f
        \\ msr daifclr, #2
        \\ ldr %[after:w], [%[n]]
        \\ b 2f
        \\1: msr daif, xzr
        \\ ldr %[after:w], [%[n]]
        \\2: msr daifset, #2
        : [before] "=&r" (before),
          [after] "=&r" (after),
        : [sgi] "r" (@as(u32, if (send) 2 << 24 | 1 else 1)),
          [sgir] "r" (rt.gicd(rt.gicd_sgir)),
          [n] "r" (&n_seen),
          [clear] "r" (@as(u32, @intFromBool(clear))),
        : .{ .memory = true });
    return .{ before, after };
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    _ = f;
    if (vector != rt.irq_el1) {
        rt.print(" FAIL unexpected exception\n");
        rt.halt();
    }
    const iar = rt.gicc(rt.gicc_iar).*;
    const id = iar & 0x3ff;
    if (id == 33) {
        uart_irqs += 1;
        uart_icr.* = uart_tx;
    } else if (n_seen < seen.len) {
        seen[n_seen] = iar;
        n_seen += 1;
        running = rt.gicc(rt.gicc_rpr).*;
    }
    rt.gicc(rt.gicc_eoir).* = iar;
}
