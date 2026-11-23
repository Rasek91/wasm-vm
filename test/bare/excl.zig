//! Bare-metal exclusives test: LDXR/STXR in every size, the acquire/release and pair forms,
//! LDAR/STLR, the cases where a store-exclusive fails (no load-exclusive before it, CLREX, a
//! changed value, an exception or an exception return in between, another address), the
//! alignment fault of a misaligned store-exclusive, and hot atomic loops that run as JIT
//! regions. It prints `excl ok` or `excl FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var mem: [4]u64 align(16) = undefined;
var counter: u64 = 0;
var failures: u32 = 0;
/// Exceptions taken: SVCs, and alignment faults (the handler steps over the instruction).
var svcs: u32 = 0;
var alignment_faults: u32 = 0;

const pattern: u64 = 0xffee_ddcc_bbaa_9988;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("excl FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

fn ldx(comptime op: []const u8, comptime r: []const u8, p: *const anyopaque) u64 {
    return asm volatile (op ++ " %[v:" ++ r ++ "], [%[p]]"
        : [v] "=r" (-> u64),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn stx(comptime op: []const u8, comptime r: []const u8, p: *anyopaque, v: u64) u64 {
    return asm volatile (op ++ " %[s:w], %[v:" ++ r ++ "], [%[p]]"
        : [s] "=&r" (-> u64),
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

fn ldxp(comptime op: []const u8, comptime r: []const u8, p: *const anyopaque) [2]u64 {
    var lo: u64 = undefined;
    var hi: u64 = undefined;
    asm volatile (op ++ " %[lo:" ++ r ++ "], %[hi:" ++ r ++ "], [%[p]]"
        : [lo] "=&r" (lo),
          [hi] "=&r" (hi),
        : [p] "r" (p),
        : .{ .memory = true });
    return .{ lo, hi };
}

fn stxp(comptime op: []const u8, comptime r: []const u8, p: *anyopaque, lo: u64, hi: u64) u64 {
    return asm volatile (op ++ " %[s:w], %[lo:" ++ r ++ "], %[hi:" ++ r ++ "], [%[p]]"
        : [s] "=&r" (-> u64),
        : [lo] "r" (lo),
          [hi] "r" (hi),
          [p] "r" (p),
        : .{ .memory = true });
}

fn reset() void {
    for (&mem) |*m| @as(*volatile u64, m).* = pattern;
}

fn word(i: usize) u64 {
    return @as(*volatile u64, &mem[i]).*;
}

/// A load-exclusive and store-exclusive pair of one size: the loaded value, success, the
/// stored bytes and nothing else, and a second store-exclusive that fails.
fn single(case: u32, comptime ld: []const u8, comptime st: []const u8, comptime r: []const u8, bytes: u6) void {
    reset();
    const mask: u64 = if (bytes == 8) ~@as(u64, 0) else (@as(u64, 1) << (bytes * 8)) - 1;
    check(case, ldx(ld, r, &mem[0]) == pattern & mask);
    check(case + 1, stx(st, r, &mem[0], 0x0102_0304_0506_0708) == 0);
    check(case + 2, word(0) == (pattern & ~mask) | (0x0102_0304_0506_0708 & mask));
    check(case + 3, stx(st, r, &mem[0], 0) == 1);
    check(case + 4, word(0) == (pattern & ~mask) | (0x0102_0304_0506_0708 & mask));
}

export fn main() void {
    single(0x10, "ldxrb", "stxrb", "w", 1);
    single(0x20, "ldxrh", "stxrh", "w", 2);
    single(0x30, "ldxr", "stxr", "w", 4);
    single(0x40, "ldxr", "stxr", "x", 8);
    single(0x50, "ldaxrb", "stlxrb", "w", 1);
    single(0x60, "ldaxrh", "stlxrh", "w", 2);
    single(0x70, "ldaxr", "stlxr", "w", 4);
    single(0x80, "ldaxr", "stlxr", "x", 8);

    // Pairs.
    reset();
    @as(*volatile u64, &mem[1]).* = 0x1111_2222_3333_4444;
    const p = ldxp("ldxp", "x", &mem[0]);
    check(0x90, p[0] == pattern and p[1] == 0x1111_2222_3333_4444);
    check(0x91, stxp("stxp", "x", &mem[0], 5, 6) == 0);
    check(0x92, word(0) == 5 and word(1) == 6);
    check(0x93, stxp("stxp", "x", &mem[0], 7, 8) == 1);
    reset();
    const q = ldxp("ldaxp", "w", &mem[0]);
    check(0x94, q[0] == pattern & 0xffff_ffff and q[1] == pattern >> 32);
    check(0x95, stxp("stlxp", "w", &mem[0], 0xaaaa_aaaa, 0xbbbb_bbbb) == 0);
    check(0x96, word(0) == 0xbbbb_bbbb_aaaa_aaaa and word(1) == pattern);

    // Failures: no load-exclusive at all, CLREX, a changed value (whether a plain store of
    // the same vCPU clears the monitor is IMPLEMENTATION DEFINED: here it does if it changes
    // the value), another address, an SVC (exception entry and return) in between.
    reset();
    check(0xa0, stx("stxr", "x", &mem[0], 1) == 1);
    _ = ldx("ldxr", "x", &mem[0]);
    asm volatile ("clrex" ::: .{ .memory = true });
    check(0xa1, stx("stxr", "x", &mem[0], 1) == 1);
    _ = ldx("ldxr", "x", &mem[0]);
    @as(*volatile u64, &mem[0]).* = 42;
    check(0xa2, stx("stxr", "x", &mem[0], 1) == 1);
    check(0xa3, word(0) == 42);
    _ = ldx("ldxr", "x", &mem[0]);
    check(0xa4, stx("stxr", "x", &mem[1], 1) == 1);
    check(0xa5, word(1) == pattern);
    _ = ldx("ldxr", "x", &mem[0]);
    asm volatile ("svc #0" ::: .{ .memory = true });
    check(0xa6, svcs == 1);
    check(0xa7, stx("stxr", "x", &mem[0], 1) == 1);
    check(0xa8, word(0) == 42);

    // A misaligned store-exclusive faults (the handler skips it, the status register keeps
    // what it had: 7).
    _ = ldx("ldxr", "x", &mem[0]);
    const misaligned: *anyopaque = @ptrFromInt(@intFromPtr(&mem[0]) + 4);
    const status = asm volatile ("mov %[s:w], #7\nstxr %[s:w], %[v], [%[p]]"
        : [s] "=&r" (-> u64),
        : [v] "r" (@as(u64, 0)),
          [p] "r" (misaligned),
        : .{ .memory = true });
    check(0xb0, alignment_faults == 1 and status == 7);

    // LDAR and STLR are plain accesses.
    reset();
    asm volatile ("stlrb %[v:w], [%[p]]"
        :
        : [v] "r" (@as(u64, 0x55)),
          [p] "r" (&mem[0]),
        : .{ .memory = true });
    check(0xc0, ldx("ldarh", "w", &mem[0]) == 0x9955);
    asm volatile ("stlr %[v], [%[p]]"
        :
        : [v] "r" (@as(u64, 0x1234)),
          [p] "r" (&mem[1]),
        : .{ .memory = true });
    check(0xc1, ldx("ldar", "x", &mem[1]) == 0x1234);
    check(0xc2, ldx("ldar", "w", &mem[0]) == 0xbbaa_9955);

    // Hot loops (LDXR/STXR increments and LDAXR/STLXR compare-exchanges): the JIT compiles
    // them into regions.
    for (0..50_000) |_| _ = @atomicRmw(u64, &counter, .Add, 3, .monotonic);
    check(0xd0, counter == 150_000);
    var i: u64 = 0;
    while (i < 50_000) : (i += 1) {
        while (@cmpxchgWeak(u64, &counter, 150_000 + i, 150_000 + i + 1, .acq_rel, .acquire) != null) {}
    }
    check(0xd1, counter == 200_000);

    rt.print(if (failures == 0) "excl ok\n" else "\n");
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el1 and f.class() == rt.ec_svc) {
        svcs += 1;
        return;
    }
    if (vector == rt.sync_el1 and f.class() == rt.ec_dabort and f.status() == 0b100001) {
        alignment_faults += 1;
        f.elr += 4;
        return;
    }
    rt.print("excl FAIL unexpected exception ");
    rt.printHex(f.esr);
    rt.halt();
}
