//! Bare-metal generic timer test: CNTFRQ, a counter that moves forward, the TVAL/CVAL/CTL
//! registers and ISTATUS, the virtual timer's interrupt (PPI 27) while spinning, the physical
//! timer's (PPI 30) while waiting in WFI, a WFI with IRQs masked that still wakes up, and the
//! IMASK bit. It prints `timer ok` or `timer FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var failures: u32 = 0;
var virt_irqs: u32 = 0;
var phys_irqs: u32 = 0;

const frequency = 62_500_000;
const ms = frequency / 1000;
const ctl_enable = 1;
const ctl_imask = 2;
const ctl_istatus = 4;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("timer FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

fn count() u64 {
    rt.isb();
    return rt.read("cntvct_el0");
}

/// Spins until `flag` (a counter the handler bumps) reaches `n` or the counter reaches `until`.
fn spin(flag: *const volatile u32, n: u32, until: u64) bool {
    while (flag.* < n) {
        if (count() >= until) return false;
    }
    return true;
}

export fn main() void {
    check(0x01, rt.read("cntfrq_el0") == frequency);
    const t0 = count();
    var x: u64 = 0;
    for (0..10_000) |i| @as(*volatile u64, &x).* +%= i;
    const t1 = count();
    check(0x02, t1 > t0);
    check(0x03, rt.read("cntpct_el0") >= t1);

    // TVAL is CVAL minus the counter; ISTATUS once the counter has passed CVAL.
    rt.write("cntv_ctl_el0", ctl_enable | ctl_imask);
    rt.write("cntv_cval_el0", count() + 1000 * ms);
    const tval: u32 = @truncate(rt.read("cntv_tval_el0"));
    check(0x10, tval > 999 * ms and tval <= 1000 * ms);
    check(0x11, rt.read("cntv_ctl_el0") == ctl_enable | ctl_imask);
    rt.write("cntv_tval_el0", @bitCast(@as(i64, -5)));
    check(0x12, rt.read("cntv_ctl_el0") == ctl_enable | ctl_imask | ctl_istatus);
    check(0x13, @as(i32, @bitCast(@as(u32, @truncate(rt.read("cntv_tval_el0"))))) <= -5);
    // Masked: no interrupt even with IRQs unmasked.
    rt.gicInit();
    rt.gicEnable(27, 0xa0);
    rt.gicEnable(30, 0xa0);
    rt.enableIrqs();
    for (0..1000) |_| asm volatile ("" ::: .{ .memory = true });
    check(0x14, virt_irqs == 0);
    rt.write("cntv_ctl_el0", 0);
    check(0x15, rt.read("cntv_ctl_el0") == 0);

    // The virtual timer while spinning: 2 ms.
    rt.write("cntv_tval_el0", 2 * ms);
    rt.write("cntv_ctl_el0", ctl_enable);
    check(0x20, spin(&virt_irqs, 1, count() + 1000 * ms));

    // The physical timer while waiting in WFI.
    rt.write("cntp_tval_el0", 3 * ms);
    rt.write("cntp_ctl_el0", ctl_enable);
    const deadline = count() + 1000 * ms;
    while (phys_irqs == 0 and count() < deadline) rt.wfi();
    check(0x30, phys_irqs == 1);

    // WFI with IRQs masked wakes up when the interrupt is pending; it is taken once unmasked.
    rt.disableIrqs();
    const start = count();
    rt.write("cntv_tval_el0", 2 * ms);
    rt.write("cntv_ctl_el0", ctl_enable);
    while (rt.read("cntv_ctl_el0") & ctl_istatus == 0 and count() < start + 1000 * ms) rt.wfi();
    check(0x40, count() >= start + 2 * ms);
    check(0x41, virt_irqs == 1);
    rt.enableIrqs();
    rt.isb();
    check(0x42, virt_irqs == 2);

    rt.print(if (failures == 0) "timer ok\n" else "\n");
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    _ = f;
    if (vector != rt.irq_el1) {
        rt.print("timer FAIL unexpected exception\n");
        rt.halt();
    }
    const iar = rt.gicc(rt.gicc_iar).*;
    switch (iar & 0x3ff) {
        27 => {
            virt_irqs += 1;
            rt.write("cntv_ctl_el0", 0);
        },
        30 => {
            phys_irqs += 1;
            rt.write("cntp_ctl_el0", 0);
        },
        rt.spurious => return,
        else => {
            rt.print("timer FAIL unexpected interrupt\n");
            rt.halt();
        },
    }
    rt.gicc(rt.gicc_eoir).* = iar;
}
