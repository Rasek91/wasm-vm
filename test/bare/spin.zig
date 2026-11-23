//! Bare-metal SMP stress test of the synchronization primitives, on every vCPU of the machine
//! (GICD_TYPER tells how many). Each of `rounds` rounds powers the other vCPUs on with PSCI
//! CPU_ON, lines all of them up at a barrier, and has each do `iterations` times:
//! - an LDXR/STXR increment of a 64-bit counter, an LDAXR/STLXR one, an LDXRH/STXRH one of a
//!   16-bit counter, and an LDXP/STXP increment of both halves of a 128-bit pair;
//! - a ticket lock (LDAXR/STXR to take a ticket, LDAR to wait for it, STLR to hand over), with a
//!   plain increment of a counter and a check that no other vCPU is inside;
//! then the others power themselves off (CPU_OFF), and vCPU 0 waits for that (AFFINITY_INFO)
//! and checks every counter. It prints `spin ok` or `spin FAIL <case> <round>` on the PL011
//! and spins on `b .`. On one vCPU it runs the same rounds alone. X0 at entry, if not 0, is the
//! number of rounds instead (the unit tests run fewer).

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

const default_rounds = 1000;
const iterations = 1000;
const max_cpus = 8;
const stack_size = 16 << 10;

/// Each shared variable on a cache line of its own.
fn Line(comptime T: type) type {
    return extern struct { v: T align(64), _pad: [64 - @sizeOf(T)]u8 = undefined };
}

var counter_x: Line(u64) = .{ .v = 0 };
var counter_a: Line(u64) = .{ .v = 0 };
var counter_h: Line(u16) = .{ .v = 0 };
var pair: extern struct { v: [2]u64 align(64) } = .{ .v = .{ 0, 0 } };
var ticket_next: Line(u32) = .{ .v = 0 };
var ticket_owner: Line(u32) = .{ .v = 0 };
/// Incremented by plain loads and stores inside the ticket lock only.
var counter_t: Line(u64) = .{ .v = 0 };
/// The vCPU inside the ticket lock (+1), 0 if none.
var inside: Line(u32) = .{ .v = 0 };
var arrived: Line(u32) = .{ .v = 0 };
var finished: Line(u32) = .{ .v = 0 };
/// Mutual exclusion violations seen.
var collisions: Line(u32) = .{ .v = 0 };
var n_cpus: u32 = 1;
var stacks: [max_cpus][stack_size]u8 align(16) = undefined;
var failures: u32 = 0;

fn check(case: u32, round: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("spin FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
    rt.print(" ");
    rt.printHex(round);
}

/// LDXR/STXR (or the acquire/release forms) add of `delta`.
fn addX(comptime ld: []const u8, comptime st: []const u8, p: *u64, delta: u64) void {
    var v: u64 = undefined;
    var status: u32 = undefined;
    asm volatile ("1: " ++ ld ++ " %[v], [%[p]]\n" ++
            "add %[v], %[v], %[d]\n" ++
            st ++ " %[s:w], %[v], [%[p]]\n" ++
            "cbnz %[s:w], 1b"
        : [v] "=&r" (v),
          [s] "=&r" (status),
        : [p] "r" (p),
          [d] "r" (delta),
        : .{ .memory = true });
}

fn addH(p: *u16) void {
    var v: u32 = undefined;
    var status: u32 = undefined;
    asm volatile (
        \\1: ldxrh %[v:w], [%[p]]
        \\   add %[v:w], %[v:w], #1
        \\   stxrh %[s:w], %[v:w], [%[p]]
        \\   cbnz %[s:w], 1b
        : [v] "=&r" (v),
          [s] "=&r" (status),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn addPair(p: *[2]u64) void {
    var lo: u64 = undefined;
    var hi: u64 = undefined;
    var status: u32 = undefined;
    asm volatile (
        \\1: ldxp %[lo], %[hi], [%[p]]
        \\   add %[lo], %[lo], #1
        \\   add %[hi], %[hi], #1
        \\   stxp %[s:w], %[lo], %[hi], [%[p]]
        \\   cbnz %[s:w], 1b
        : [lo] "=&r" (lo),
          [hi] "=&r" (hi),
          [s] "=&r" (status),
        : [p] "r" (p),
        : .{ .memory = true });
}

/// Fetch-and-increment with acquire (a ticket).
fn takeTicket(p: *u32) u32 {
    var old: u32 = undefined;
    var new: u32 = undefined;
    var status: u32 = undefined;
    asm volatile (
        \\1: ldaxr %[o:w], [%[p]]
        \\   add %[n:w], %[o:w], #1
        \\   stxr %[s:w], %[n:w], [%[p]]
        \\   cbnz %[s:w], 1b
        : [o] "=&r" (old),
          [n] "=&r" (new),
          [s] "=&r" (status),
        : [p] "r" (p),
        : .{ .memory = true });
    return old;
}

fn loadAcquire(p: *const u32) u32 {
    return asm volatile ("ldar %[v:w], [%[p]]"
        : [v] "=r" (-> u32),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn storeRelease(p: *u32, v: u32) void {
    asm volatile ("stlr %[v:w], [%[p]]"
        :
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

fn work(cpu: u32) void {
    // Everybody starts together.
    _ = takeTicket(&arrived.v);
    while (loadAcquire(&arrived.v) != n_cpus) {}
    for (0..iterations) |_| {
        addX("ldxr", "stxr", &counter_x.v, 1);
        addX("ldaxr", "stlxr", &counter_a.v, 1);
        addH(&counter_h.v);
        addPair(&pair.v);

        const ticket = takeTicket(&ticket_next.v);
        while (loadAcquire(&ticket_owner.v) != ticket) {}
        const in: *volatile u32 = &inside.v;
        if (in.* != 0) collisions.v += 1;
        in.* = cpu + 1;
        const t: *volatile u64 = &counter_t.v;
        t.* += 1;
        if (in.* != cpu + 1) collisions.v += 1;
        in.* = 0;
        storeRelease(&ticket_owner.v, ticket + 1);
    }
    _ = takeTicket(&finished.v);
}

export fn main(x0: u64) void {
    const rounds = if (x0 != 0) x0 else default_rounds;
    n_cpus = rt.cpuCount();
    const n: u64 = n_cpus;
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        counter_x.v = 0;
        counter_a.v = 0;
        counter_h.v = 0;
        pair.v = .{ 0, 0 };
        ticket_next.v = 0;
        ticket_owner.v = 0;
        counter_t.v = 0;
        arrived.v = 0;
        finished.v = 0;
        rt.dmb();
        for (1..n_cpus) |cpu| {
            check(0x01, round, rt.cpuOn(cpu, @intFromPtr(&stacks[cpu]) + stack_size) == rt.psci_success);
        }
        work(0);
        while (loadAcquire(&finished.v) != n_cpus) {}
        for (1..n_cpus) |cpu| {
            while (rt.psci(rt.psci_affinity_info, cpu, 0, 0) != rt.affinity_off) {}
        }
        check(0x10, round, counter_x.v == n * iterations);
        check(0x11, round, counter_a.v == n * iterations);
        check(0x12, round, counter_h.v == n * iterations);
        check(0x13, round, pair.v[0] == n * iterations and pair.v[1] == n * iterations);
        check(0x14, round, counter_t.v == n * iterations);
        check(0x15, round, ticket_owner.v == n * iterations);
        check(0x16, round, collisions.v == 0);
        if (failures != 0) break;
    }
    rt.print(if (failures == 0) "spin ok\n" else "\n");
}

pub fn secondary() void {
    work(rt.cpuIndex());
    _ = rt.psci(rt.psci_cpu_off, 0, 0, 0);
    rt.print("spin FAIL still on after CPU_OFF\n");
    rt.halt();
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    _ = vector;
    rt.print("spin FAIL unexpected exception ");
    rt.printHex(f.esr);
    rt.print(" on ");
    rt.printHex(rt.cpuIndex());
    rt.print("\n");
    rt.halt();
}
