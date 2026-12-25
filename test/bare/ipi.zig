//! Bare-metal SMP test of what vCPUs do to each other, on every vCPU of the machine:
//! - PSCI: AFFINITY_INFO, CPU_ON of a vCPU that doesn't exist, that is on or about to be;
//! - SGIs (IPIs) from vCPU 0 to each other one, to all but itself, and back to vCPU 0, taken by
//!   the receivers while they spin in hot (JIT-compiled) loops or sleep in WFI;
//! - cross-vCPU code invalidation: vCPU 0 rewrites a function the others keep calling, once and
//!   then again and again, while they look for the new code's number, do an ISB and call it;
//! - TLB maintenance broadcast: vCPU 0 remaps a page the others keep reading, with TLBI VAE1IS.
//! It prints `ipi ok` or `ipi FAIL <case>...` on the PL011 and spins on `b .`. On one vCPU
//! there is nothing to test (and no PSCI: HVC is UNDEFINED there).

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

const max_cpus = 8;
const stack_size = 16 << 10;
/// Spins before a wait counts as failed.
const patience = 1 << 30;
/// How often vCPU 0 rewrites the function while the others call it after an ISB.
const rewrites = 150;

var stacks: [max_cpus][stack_size]u8 align(16) = undefined;
/// A function the other vCPUs call: `mov w0, #n; ret`.
export var code: [1024]u32 align(4096) = undefined;
var l1: rt.Table align(4096) = undefined;
var pool: [4]rt.Table align(4096) = undefined;
/// The page `data_va` maps: first A (11), then B (22).
var data: [2][4096]u8 align(4096) = undefined;
const data_va = 0x8000_0000;

var n_cpus: u32 = 1;
var failures: u32 = 0;
/// What vCPU 0 asks for next.
var phase: u32 = 0;
var ttbr0: u64 = 0;
// Per vCPU.
var ready: [max_cpus]u32 = @splat(0);
var sgi_direct: [max_cpus]u32 = @splat(0);
var sgi_broadcast: [max_cpus]u32 = @splat(0);
var bad_source: [max_cpus]u32 = @splat(0);
/// Calls of the function that returned the old code's 1.
var code_before: [max_cpus]u32 = @splat(0);
var code_after: [max_cpus]u32 = @splat(0);
/// The number of the code vCPU 0 wrote last, and what the others say of it: how often they called
/// it, and how often they got an older one's.
var written: u32 = 0;
var calls: [max_cpus]u32 = @splat(0);
var stale: [max_cpus]u32 = @splat(0);
var mapped: [max_cpus]u32 = @splat(0);
/// What the page held before vCPU 0 remapped it.
var data_before: [max_cpus]u64 = @splat(0);
var data_after: [max_cpus]u64 = @splat(0);
var done: [max_cpus]u32 = @splat(0);
/// On vCPU 0: SGI 3s by source vCPU.
var sgi_back: [max_cpus]u32 = @splat(0);

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("ipi FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

fn load(p: *const u32) u32 {
    return asm volatile ("ldar %[v:w], [%[p]]"
        : [v] "=r" (-> u32),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn store(p: *u32, v: u32) void {
    asm volatile ("stlr %[v:w], [%[p]]"
        :
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

/// Waits until `p.*` is at least `v`; false if that takes too long.
fn waitFor(p: *const u32, v: u32) bool {
    var spins: u64 = 0;
    while (load(p) < v) : (spins += 1) {
        if (spins == patience) return false;
    }
    return true;
}

fn setCode(n: u32) void {
    @as(*volatile u32, &code[0]).* = 0x5280_0000 | n << 5; // mov w0, #n
    @as(*volatile u32, &code[1]).* = 0xd65f_03c0; // ret
    asm volatile (
        \\ dc cvau, %[p]
        \\ dsb ish
        \\ ic ivau, %[p]
        \\ dsb ish
        :
        : [p] "r" (&code),
        : .{ .memory = true });
}

fn callCode() u32 {
    const f: *const fn () callconv(.c) u32 = @ptrCast(&code);
    return f();
}

/// Reads the number of the code written last, again and again, then does an ISB and calls the
/// code: the last number read, and the one that the code returned. There is no branch back
/// from the first read to the call, so JIT code only looks at the ISB whether to go on.
noinline fn readThenCall() struct { written: u32, called: u32 } {
    var number: u32 = undefined;
    var result: u32 = undefined;
    asm volatile ("ldar %[number:w], [%[p]]\n" ** 40 ++
            \\ isb
            \\ bl code
            \\ mov %[result:w], w0
        : [number] "=&r" (number),
          [result] "=r" (result),
        : [p] "r" (&written),
        : .{ .x0 = true, .lr = true, .memory = true });
    return .{ .written = number, .called = result };
}

fn sgi(id: u32, targets: u32) void {
    rt.gicd(rt.gicd_sgir).* = targets << 16 | id;
}

fn mapData(space: *rt.Space, page: usize) void {
    space.map(data_va, @intFromPtr(&data[page]), 3, rt.normal | rt.uxn | rt.pxn);
}

export fn main() void {
    n_cpus = rt.cpuCount();
    rt.gicInit();
    if (n_cpus > 1) smp();
    rt.print(if (failures == 0) "ipi ok\n" else "\n");
}

fn smp() void {
    check(0x01, rt.psci(rt.psci_cpu_on, n_cpus, 0, 0) == rt.psci_invalid_parameters);
    check(0x02, rt.psci(rt.psci_affinity_info, 0, 0, 0) == rt.affinity_on);
    check(0x03, rt.cpuOn(0, 0) == rt.psci_already_on);
    const others = ((@as(u32, 1) << @intCast(n_cpus)) - 1) & ~@as(u32, 1);
    setCode(1);
    for (1..n_cpus) |cpu| {
        check(0x10, rt.psci(rt.psci_affinity_info, cpu, 0, 0) == rt.affinity_off);
        check(0x11, rt.cpuOn(cpu, @intFromPtr(&stacks[cpu]) + stack_size) == rt.psci_success);
        const again = rt.cpuOn(cpu, @intFromPtr(&stacks[cpu]) + stack_size);
        check(0x12, again == rt.psci_already_on or again == rt.psci_on_pending);
    }
    for (1..n_cpus) |cpu| {
        check(0x13, waitFor(&ready[cpu], 1));
        check(0x14, rt.psci(rt.psci_affinity_info, cpu, 0, 0) == rt.affinity_on);
    }

    // SGIs to vCPUs that spin in a hot loop: one at a time to each, then to all but vCPU 0.
    for (1..n_cpus) |cpu| {
        for (1..11) |k| {
            sgi(1, @as(u32, 1) << @intCast(cpu));
            check(0x20, waitFor(&sgi_direct[cpu], @intCast(k)));
        }
    }
    rt.gicd(rt.gicd_sgir).* = 1 << 24 | 2; // all but self
    for (1..n_cpus) |cpu| check(0x21, waitFor(&sgi_broadcast[cpu], 1));
    check(0x22, load(&sgi_broadcast[0]) == 0);

    // New code for the function they keep calling.
    setCode(2);
    store(&phase, 1);
    for (1..n_cpus) |cpu| {
        check(0x30, waitFor(&done[cpu], 1));
        check(0x31, code_before[cpu] > 0);
        check(0x32, code_after[cpu] == 2);
    }
    // Then many times, each after the others have called it often enough to compile it.
    for (3..rewrites + 3) |n| {
        for (1..n_cpus) |cpu| check(0x33, waitFor(&calls[cpu], load(&calls[cpu]) + 300));
        setCode(@intCast(n));
        store(&written, @intCast(n));
    }
    store(&phase, 2);
    for (1..n_cpus) |cpu| {
        check(0x34, waitFor(&done[cpu], 2));
        check(0x35, stale[cpu] == 0);
    }

    // The MMU on, for all: they keep reading `data_va`, which vCPU 0 remaps.
    for (&data, [_]u64{ 11, 22 }) |*page, v| std.mem.writeInt(u64, page[0..8], v, .little);
    var space: rt.Space = .init(&l1, &pool);
    rt.kernelMap(&space);
    mapData(&space, 0);
    ttbr0 = @intFromPtr(&l1);
    rt.enableMmu(ttbr0, 0);
    store(&phase, 3);
    sgi(1, others); // they sleep in WFI
    for (1..n_cpus) |cpu| check(0x40, waitFor(&mapped[cpu], 1));
    mapData(&space, 1);
    rt.tlbi("vae1is", rt.tlbiArg(data_va, 0));
    store(&phase, 4);
    for (1..n_cpus) |cpu| {
        check(0x41, waitFor(&done[cpu], 3));
        check(0x42, data_before[cpu] == 11);
        check(0x43, data_after[cpu] == 22);
    }

    // SGIs back to vCPU 0, which sleeps in WFI.
    rt.enableIrqs();
    store(&phase, 5);
    for (1..n_cpus) |cpu| {
        while (load(&sgi_back[cpu]) == 0) rt.wfi();
    }
    rt.disableIrqs();

    for (1..n_cpus) |cpu| {
        check(0x50, waitFor(&done[cpu], 4));
        var spins: u64 = 0;
        while (rt.psci(rt.psci_affinity_info, cpu, 0, 0) != rt.affinity_off) : (spins += 1) {
            if (spins == patience) break;
        }
        check(0x51, rt.psci(rt.psci_affinity_info, cpu, 0, 0) == rt.affinity_off);
        check(0x52, bad_source[cpu] == 0);
    }
}

pub fn secondary() void {
    const cpu = rt.cpuIndex();
    rt.gicc(rt.gicc_pmr).* = 0xf0;
    rt.gicc(rt.gicc_ctlr).* = 1;
    rt.enableIrqs();
    store(&ready[cpu], 1);

    // Phase 0: call the function until it is rewritten, taking SGIs meanwhile.
    // (Once it is rewritten, a call may return the new code's 2 before the phase changes.)
    var ones: u32 = 0;
    while (load(&phase) == 0) ones += @intFromBool(callCode() == 1);
    code_before[cpu] = ones;
    rt.isb();
    code_after[cpu] = callCode();
    store(&done[cpu], 1);

    // Phase 1: the same with an ISB, while it is rewritten many times.
    while (load(&phase) < 2) {
        const result = readThenCall();
        if (result.called < result.written) stale[cpu] += 1;
        store(&calls[cpu], calls[cpu] + 1);
    }
    store(&done[cpu], 2);

    // Phase 3: sleep until woken, turn the MMU on and read the page until it is remapped.
    while (load(&phase) < 3) rt.wfi();
    rt.enableMmu(ttbr0, 0);
    const p: *const volatile u64 = @ptrFromInt(data_va);
    var v: u64 = 0;
    for (0..10_000) |_| v = p.*;
    data_before[cpu] = v;
    store(&mapped[cpu], 1);
    // (Once the page table changes, a read may see the new page before the TLBI.)
    while (load(&phase) == 3) v = p.*;
    data_after[cpu] = p.*;
    store(&done[cpu], 3);

    // Phase 5: an SGI to vCPU 0, then off.
    while (load(&phase) < 5) {}
    sgi(3, 1);
    store(&done[cpu], 4);
    _ = rt.psci(rt.psci_cpu_off, 0, 0, 0);
    rt.print("ipi FAIL still on after CPU_OFF\n");
    rt.halt();
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.irq_el1) {
        const iar = rt.gicc(rt.gicc_iar).*;
        const id = iar & 0x3ff;
        const source = iar >> 10 & 7;
        const cpu = rt.cpuIndex();
        switch (id) {
            1 => sgi_direct[cpu] += 1,
            2 => sgi_broadcast[cpu] += 1,
            3 => sgi_back[source] += 1,
            else => {},
        }
        if (id != 3 and source != 0) bad_source[cpu] += 1;
        if (id != rt.spurious) rt.gicc(rt.gicc_eoir).* = iar;
        return;
    }
    rt.print("ipi FAIL unexpected exception ");
    rt.printHex(f.esr);
    rt.print(" on ");
    rt.printHex(rt.cpuIndex());
    rt.print("\n");
    rt.halt();
}
