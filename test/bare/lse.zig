//! Bare-metal test of the LSE atomics (built with +lse):
//! - every atomic memory operation (LDADD, LDCLR, LDEOR, LDSET, LDSMAX, LDSMIN, LDUMAX, LDUMIN,
//!   SWP) in every size and ordering, and CAS, on edge-case values against a software model:
//!   the old value returned, the new one stored, the bytes around untouched; the ST aliases;
//!   CASP of W and X pairs; the alignment fault of a misaligned one;
//! - hot loops of each, which the JIT compiles;
//! - on every vCPU at once (GICD_TYPER tells how many): LDADD in each size, STADD, a CAS loop,
//!   CASP loops on W and X pairs, LDSET/LDCLR of a bit each, LDEOR, LDUMAX, and a SWP spinlock
//!   around plain increments; vCPU 0 checks that every count is exact.
//! It prints `lse ok` or `lse FAIL <case>...` on the PL011 and spins on `b .`. X0 at entry, if
//! not 0, is the number of SMP rounds (the unit tests run fewer).

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var failures: u32 = 0;
var alignment_faults: u32 = 0;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures < 16) {
        if (failures == 0) rt.print("lse FAIL");
        rt.print(" ");
        rt.printHex(case);
    }
    failures += 1;
}

const values = [_]u64{
    0,                     1,                     0x7f,                  0x80,
    0xff,                  0x7fff,                0x8000,                0xffff,
    0x7fff_ffff,           0x8000_0000,           0xffff_ffff,           0x7fff_ffff_ffff_ffff,
    0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x0123_4567_89ab_cdef, 0xfedc_ba98_7654_3210,
};

const pattern: u64 = 0xa5a5_a5a5_a5a5_a5a5;
var mem: [4]u64 align(16) = undefined;

fn word(i: usize) u64 {
    return @as(*volatile u64, &mem[i]).*;
}

fn setWord(i: usize, v: u64) void {
    @as(*volatile u64, &mem[i]).* = v;
}

fn mask(bytes: u32) u64 {
    return if (bytes == 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(8 * bytes)) - 1;
}

fn signed(v: u64, bytes: u32) i64 {
    const sh: u6 = @intCast(64 - 8 * bytes);
    return @as(i64, @bitCast(v << sh)) >> sh;
}

const Op = enum { ldadd, ldclr, ldeor, ldset, ldsmax, ldsmin, ldumax, ldumin, swp };

/// The software model: the new memory value.
fn model(op: Op, old: u64, v: u64, bytes: u32) u64 {
    const m = mask(bytes);
    const o = old & m;
    const x = v & m;
    return m & switch (op) {
        .ldadd => o +% x,
        .ldclr => o & ~x,
        .ldeor => o ^ x,
        .ldset => o | x,
        .ldsmax => if (signed(o, bytes) >= signed(x, bytes)) o else x,
        .ldsmin => if (signed(o, bytes) <= signed(x, bytes)) o else x,
        .ldumax => @max(o, x),
        .ldumin => @min(o, x),
        .swp => x,
    };
}

fn amo(comptime insn: []const u8, comptime r: []const u8, p: *anyopaque, v: u64) u64 {
    return asm volatile (insn ++ " %[v:" ++ r ++ "], %[o:" ++ r ++ "], [%[p]]"
        : [o] "=&r" (-> u64),
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

fn store(comptime insn: []const u8, comptime r: []const u8, p: *anyopaque, v: u64) void {
    asm volatile (insn ++ " %[v:" ++ r ++ "], [%[p]]"
        :
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

fn cas(comptime insn: []const u8, comptime r: []const u8, p: *anyopaque, expected: u64, new: u64) u64 {
    return asm volatile ("mov %[o], %[e]\n" ++ insn ++ " %[o:" ++ r ++ "], %[n:" ++ r ++ "], [%[p]]"
        : [o] "=&r" (-> u64),
        : [e] "r" (expected),
          [n] "r" (new),
          [p] "r" (p),
        : .{ .memory = true });
}

/// CASP of X (or W) registers: (x4, x5) expected, (x6, x7) new; the old values.
fn casp(comptime insn: []const u8, comptime r: []const u8, p: *anyopaque, e0: u64, e1: u64, n0: u64, n1: u64) [2]u64 {
    var lo: u64 = undefined;
    var hi: u64 = undefined;
    asm volatile (
        \\mov x4, %[e0]
        \\mov x5, %[e1]
        \\mov x6, %[n0]
        \\mov x7, %[n1]
        \\
    ++ insn ++ " " ++ r ++ "4, " ++ r ++ "5, " ++ r ++ "6, " ++ r ++ "7, [%[p]]\n" ++
        \\mov %[lo], x4
        \\mov %[hi], x5
        : [lo] "=&r" (lo),
          [hi] "=&r" (hi),
        : [e0] "r" (e0),
          [e1] "r" (e1),
          [n0] "r" (n0),
          [n1] "r" (n1),
          [p] "r" (p),
        : .{ .x4 = true, .x5 = true, .x6 = true, .x7 = true, .memory = true });
    return .{ lo, hi };
}

const Size = struct { suffix: []const u8, r: []const u8, bytes: u32 };
const sizes = [_]Size{
    .{ .suffix = "b", .r = "w", .bytes = 1 },
    .{ .suffix = "h", .r = "w", .bytes = 2 },
    .{ .suffix = "", .r = "w", .bytes = 4 },
    .{ .suffix = "", .r = "x", .bytes = 8 },
};
const orders = [_][]const u8{ "", "a", "l", "al" };

/// Word 1 of `mem` (its low `bytes`) is the operand; the rest of `mem` must stay `pattern`.
fn aroundOk(bytes: u32) bool {
    return word(0) == pattern and word(2) == pattern and word(1) & ~mask(bytes) == pattern & ~mask(bytes);
}

fn memoryOps() void {
    inline for (@typeInfo(Op).@"enum".fields, 0..) |f, k| {
        const op: Op = @enumFromInt(f.value);
        inline for (orders, 0..) |order, o| {
            inline for (sizes, 0..) |size, z| {
                const insn = f.name ++ order ++ size.suffix;
                const case: u32 = 0x1000 + @as(u32, k) * 0x100 + @as(u32, o) * 0x10 + @as(u32, z) * 4;
                for (values) |a| {
                    for (values) |v| {
                        for (&mem) |*m| m.* = pattern;
                        setWord(1, (pattern & ~mask(size.bytes)) | (a & mask(size.bytes)));
                        const old = amo(insn, size.r, &mem[1], v);
                        check(case, old == a & mask(size.bytes));
                        check(case + 1, word(1) & mask(size.bytes) == model(op, a, v, size.bytes));
                        check(case + 2, aroundOk(size.bytes));
                    }
                }
            }
        }
    }
    // The ST aliases (Rt = XZR): only memory changes.
    inline for ([_][]const u8{ "stadd", "stclrl", "steorb", "stseth", "stsmax", "stsminl", "stumaxb", "stuminh" }, [_]Op{ .ldadd, .ldclr, .ldeor, .ldset, .ldsmax, .ldsmin, .ldumax, .ldumin }, [_]u32{ 4, 4, 1, 2, 4, 4, 1, 2 }, 0..) |insn, op, bytes, k| {
        for (values) |a| {
            for (values) |v| {
                for (&mem) |*m| m.* = pattern;
                setWord(1, (pattern & ~mask(bytes)) | (a & mask(bytes)));
                store(insn, "w", &mem[1], v);
                check(0x2000 + @as(u32, k), word(1) & mask(bytes) == model(op, a, v, bytes));
                check(0x2010 + @as(u32, k), aroundOk(bytes));
            }
        }
    }
}

fn compareAndSwap() void {
    inline for (orders, 0..) |order, o| {
        inline for (sizes, 0..) |size, z| {
            const insn = "cas" ++ order ++ size.suffix;
            const case: u32 = 0x3000 + @as(u32, o) * 0x10 + @as(u32, z) * 4;
            const m = mask(size.bytes);
            for (values) |a| {
                for (values) |n| {
                    // A match (the expected value's bits above the size don't count), then a
                    // mismatch.
                    for (&mem) |*w| w.* = pattern;
                    setWord(1, (pattern & ~m) | (a & m));
                    check(case, cas(insn, size.r, &mem[1], a | ~m, n) == a & m);
                    check(case + 1, word(1) & m == n & m and aroundOk(size.bytes));
                    setWord(1, (pattern & ~m) | (a & m));
                    check(case + 2, cas(insn, size.r, &mem[1], a ^ 1, n) == a & m);
                    check(case + 3, word(1) & m == a & m and aroundOk(size.bytes));
                }
            }
        }
    }
    // CASP: pairs of X registers (16 bytes) and of W registers (8 bytes).
    inline for (orders, 0..) |order, o| {
        const case: u32 = 0x3100 + @as(u32, o) * 0x10;
        for (values) |a| {
            for (&mem) |*w| w.* = pattern;
            setWord(0, a);
            setWord(1, ~a);
            var old = casp("casp" ++ order, "x", &mem[0], a, ~a, 5, 6);
            check(case, old[0] == a and old[1] == ~a and word(0) == 5 and word(1) == 6 and word(2) == pattern);
            old = casp("casp" ++ order, "x", &mem[0], 5, 7, 8, 9);
            check(case + 1, old[0] == 5 and old[1] == 6 and word(0) == 5 and word(1) == 6);
            setWord(0, a);
            old = casp("casp" ++ order, "w", &mem[0], a | 0xdead_0000_0000_0000, a >> 32, 0x1111_2222_3333_4444, 0x5555_6666_7777_8888);
            check(case + 2, old[0] == a & 0xffff_ffff and old[1] == a >> 32 and word(0) == 0x7777_8888_3333_4444 and word(1) == 6);
            old = casp("casp" ++ order, "w", &mem[0], 0x3333_4444, 0, 1, 2);
            check(case + 3, old[0] == 0x3333_4444 and old[1] == 0x7777_8888 and word(0) == 0x7777_8888_3333_4444);
        }
    }
}

fn misaligned() void {
    for (&mem) |*w| w.* = pattern;
    const base = @intFromPtr(&mem[0]);
    const before = alignment_faults;
    _ = amo("ldadd", "x", @ptrFromInt(base + 4), 1);
    _ = amo("swph", "w", @ptrFromInt(base + 1), 1);
    _ = amo("ldumaxal", "w", @ptrFromInt(base + 2), 1);
    _ = cas("casal", "x", @ptrFromInt(base + 4), 0, 1);
    _ = cas("cash", "w", @ptrFromInt(base + 3), 0, 1);
    _ = casp("casp", "x", @ptrFromInt(base + 8), 0, 0, 1, 1);
    _ = casp("caspal", "w", @ptrFromInt(base + 4), 0, 0, 1, 1);
    check(0x4000, alignment_faults - before == 7);
    check(0x4001, word(0) == pattern and word(1) == pattern and word(2) == pattern);
}

fn hotLoops() void {
    var counter: u64 align(8) = 0;
    for (0..20_000) |_| _ = amo("ldaddal", "x", &counter, 3);
    check(0x6000, counter == 60_000);
    var i: u64 = 0;
    while (i < 20_000) : (i += 1) {
        // A CAS loop increment, as compilers emit it for an atomic increment on LSE.
        var old = @as(*volatile u64, &counter).*;
        while (true) {
            const seen = cas("casal", "x", &counter, old, old + 1);
            if (seen == old) break;
            old = seen;
        }
    }
    check(0x6001, counter == 80_000);
    var max: u32 align(4) = 0;
    var bits: u16 align(2) = 0;
    var swapped: u8 = 0;
    for (0..20_000) |k| {
        _ = amo("ldumax", "w", &max, (k * 7919) % 100_000);
        _ = amo("ldeorh", "w", &bits, k);
        swapped +%= @truncate(amo("swpb", "w", &swapped, k));
    }
    var want_max: u64 = 0;
    var want_bits: u16 = 0;
    for (0..20_000) |k| {
        want_max = @max(want_max, (k * 7919) % 100_000);
        want_bits ^= @truncate(k);
    }
    check(0x6002, max == want_max and bits == want_bits);
    // Zig's own atomics on +lse are LSE instructions too.
    var z: u32 = 0;
    for (0..20_000) |_| _ = @atomicRmw(u32, &z, .Add, 1, .seq_cst);
    check(0x6003, z == 20_000);
}

// SMP.

const default_rounds = 100;
const iterations = 1000;
const max_cpus = 8;
const stack_size = 16 << 10;

fn Line(comptime T: type) type {
    return extern struct { v: T align(64), _pad: [64 - @sizeOf(T)]u8 = undefined };
}

var c64: Line(u64) = .{ .v = 0 };
var c32: Line(u32) = .{ .v = 0 };
var c16: Line(u16) = .{ .v = 0 };
var c8: Line(u8) = .{ .v = 0 };
var c_st: Line(u32) = .{ .v = 0 };
var c_cas: Line(u64) = .{ .v = 0 };
var pair_x: extern struct { v: [2]u64 align(64) } = .{ .v = .{ 0, 0 } };
var pair_w: Line(u64) = .{ .v = 0 };
var bitmap: Line(u64) = .{ .v = 0 };
var toggles: Line(u64) = .{ .v = 0 };
var umax: Line(u64) = .{ .v = 0 };
var lock: Line(u32) = .{ .v = 0 };
var in_lock: Line(u64) = .{ .v = 0 };
var inside: Line(u32) = .{ .v = 0 };
var collisions: Line(u32) = .{ .v = 0 };
/// Times a vCPU found its own bit already set (LDSET) or already clear (LDCLR).
var bit_errors: Line(u32) = .{ .v = 0 };
var arrived: Line(u32) = .{ .v = 0 };
var finished: Line(u32) = .{ .v = 0 };
var n_cpus: u32 = 1;
var stacks: [max_cpus][stack_size]u8 align(16) = undefined;

fn loadAcquire(p: *const u32) u32 {
    return asm volatile ("ldar %[v:w], [%[p]]"
        : [v] "=r" (-> u32),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn work(cpu: u32) void {
    _ = amo("ldaddal", "w", &arrived.v, 1);
    while (loadAcquire(&arrived.v) != n_cpus) {}
    const bit = @as(u64, 1) << @intCast(cpu);
    for (0..iterations) |i| {
        _ = amo("ldadd", "x", &c64.v, 1);
        _ = amo("ldadda", "w", &c32.v, 1);
        _ = amo("ldaddlh", "w", &c16.v, 1);
        _ = amo("ldaddalb", "w", &c8.v, 1);
        store("staddl", "w", &c_st.v, 2);
        // A CAS loop.
        var old = @as(*volatile u64, &c_cas.v).*;
        while (true) {
            const seen = cas("casal", "x", &c_cas.v, old, old + 1);
            if (seen == old) break;
            old = seen;
        }
        // CASP loops: both halves +1.
        var p = casp("caspal", "x", &pair_x.v, 0, 0, 0, 0);
        while (true) {
            const seen = casp("caspal", "x", &pair_x.v, p[0], p[1], p[0] + 1, p[1] + 1);
            if (seen[0] == p[0] and seen[1] == p[1]) break;
            p = seen;
        }
        var q = casp("casp", "w", &pair_w.v, 0, 0, 0, 0);
        while (true) {
            const seen = casp("caspa", "w", &pair_w.v, q[0], q[1], q[0] + 1, q[1] + 2);
            if (seen[0] == q[0] and seen[1] == q[1]) break;
            q = seen;
        }
        // My bit: set (it was clear), cleared (it was set).
        if (amo("ldsetal", "x", &bitmap.v, bit) & bit != 0) _ = amo("ldadd", "w", &bit_errors.v, 1);
        if (amo("ldclral", "x", &bitmap.v, bit) & bit == 0) _ = amo("ldadd", "w", &bit_errors.v, 1);
        _ = amo("ldeor", "x", &toggles.v, bit << 8);
        _ = amo("ldumaxl", "x", &umax.v, @as(u64, cpu) << 32 | i);
        // A SWP spinlock around plain increments.
        while (amo("swpa", "w", &lock.v, 1) != 0) {}
        const in: *volatile u32 = &inside.v;
        if (in.* != 0) collisions.v += 1;
        in.* = cpu + 1;
        const t: *volatile u64 = &in_lock.v;
        t.* += 1;
        if (in.* != cpu + 1) collisions.v += 1;
        in.* = 0;
        _ = amo("swpl", "w", &lock.v, 0);
    }
    _ = amo("ldaddal", "w", &finished.v, 1);
}

fn smp(rounds: u64) void {
    n_cpus = rt.cpuCount();
    const n: u64 = n_cpus;
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        inline for (.{ &c64, &c32, &c16, &c8, &c_st, &c_cas, &pair_w, &bitmap, &toggles, &umax, &lock, &in_lock, &inside, &collisions, &bit_errors, &arrived, &finished }) |v| v.v = 0;
        pair_x.v = .{ 0, 0 };
        rt.dmb();
        for (1..n_cpus) |cpu| {
            check(0x7001, rt.cpuOn(cpu, @intFromPtr(&stacks[cpu]) + stack_size) == rt.psci_success);
        }
        work(0);
        while (loadAcquire(&finished.v) != n_cpus) {}
        for (1..n_cpus) |cpu| {
            while (rt.psci(rt.psci_affinity_info, cpu, 0, 0) != rt.affinity_off) {}
        }
        const total = n * iterations;
        check(0x7010, c64.v == total);
        check(0x7011, c32.v == total);
        check(0x7012, c16.v == total);
        check(0x7013, c8.v == @as(u8, @truncate(total)));
        check(0x7014, c_st.v == 2 * total);
        check(0x7015, c_cas.v == total);
        check(0x7016, pair_x.v[0] == total and pair_x.v[1] == total);
        check(0x7017, pair_w.v == (2 * total) << 32 | total);
        check(0x7018, bitmap.v == 0 and bit_errors.v == 0);
        // Each vCPU toggles its bit `iterations` (even) times.
        check(0x7019, toggles.v == 0);
        check(0x701a, umax.v == (n - 1) << 32 | (iterations - 1));
        check(0x701b, in_lock.v == total and collisions.v == 0 and lock.v == 0);
        if (failures != 0) break;
    }
}

export fn main(x0: u64) void {
    memoryOps();
    compareAndSwap();
    misaligned();
    hotLoops();
    smp(if (x0 != 0) x0 else default_rounds);
    rt.print(if (failures == 0) "lse ok\n" else "\n");
}

pub fn secondary() void {
    work(rt.cpuIndex());
    _ = rt.psci(rt.psci_cpu_off, 0, 0, 0);
    rt.print("lse FAIL still on after CPU_OFF\n");
    rt.halt();
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el1 and f.class() == rt.ec_dabort and f.status() == 0b100001) {
        alignment_faults += 1;
        f.elr += 4;
        return;
    }
    rt.print("lse FAIL unexpected exception ");
    rt.printHex(f.esr);
    rt.print(" at ");
    rt.printHex(f.elr);
    rt.print("\n");
    rt.halt();
}
