//! Bare-metal integer benchmark: loop-heavy kernels (sieve, sort, CRC-32, Collatz, matrix
//! multiply, a hash table) whose results are folded into one checksum. It prints
//! `bench ok <checksum>` or `bench FAIL <checksum>` on the PL011 and spins on `b .`.
//!
//! The kernels are in `work`, which has no hardware dependencies, so the expected checksum can
//! be recomputed on the host (see `expected`). benchmmu.zig runs them with the MMU on.

const std = @import("std");

const uart_dr: *volatile u32 = @ptrFromInt(0x0900_0000);

/// `work(seed)` as computed natively.
pub const expected: u64 = 0x5406_a8a8_6454_d045;
pub var seed: u64 = 0x2545_f491_4f6c_dd1d;

// The entry points only when this is the program, not a library for benchmmu.zig.
comptime {
    if (@import("root") == @This()) {
        @export(&_start, .{ .name = "_start", .section = ".text.boot" });
        @export(&main, .{ .name = "main" });
        @export(&memset, .{ .name = "memset" });
    }
}

fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ ldr x0, =stack_top
        \\ mov sp, x0
        \\ bl main
        \\ 1: b 1b
    );
}

pub const panic = std.debug.no_panic;

fn main() callconv(.c) void {
    report("bench", run());
}

/// `work(seed)`. A volatile load, so the compiler can't run the kernels at compile time.
pub fn run() u64 {
    return work(@as(*volatile u64, &seed).*);
}

/// Prints `<name> ok <checksum>` or `<name> FAIL <checksum>`.
pub fn report(name: []const u8, sum: u64) void {
    print(name);
    print(if (sum == expected) " ok " else " FAIL ");
    var buf: [16]u8 = undefined;
    for (&buf, 0..) |*c, i| c.* = "0123456789abcdef"[@intCast(sum >> @intCast(60 - 4 * i) & 0xf)];
    print(&buf);
    print("\n");
}

fn print(s: []const u8) void {
    for (s) |c| uart_dr.* = c;
}

/// LLVM turns fill loops into memset calls, and there is no libc. The volatile store keeps it
/// from turning this loop into a call to itself.
fn memset(dest: [*]u8, c: c_int, n: usize) callconv(.c) [*]u8 {
    for (0..n) |i| @as(*volatile u8, &dest[i]).* = @truncate(@as(c_uint, @bitCast(c)));
    return dest;
}

var sieve_buf: [100_000]u8 = undefined;
var array: [2048]u32 = undefined;
var mat: [3][40][40]u32 = undefined;
var table: [4096]u64 = undefined;

pub fn work(start: u64) u64 {
    var rng = start;
    var sum: u64 = 0;
    for (0..4) |_| sum = mix(sum, sieve(&sieve_buf));
    for (0..2) |_| {
        for (&array) |*x| x.* = @truncate(xorshift(&rng));
        sum = mix(sum, insertionSort(&array));
    }
    for (0..20) |_| sum = mix(sum, crc32(std.mem.sliceAsBytes(&array)));
    sum = mix(sum, collatz(60_000));
    for (0..3) |_| sum = mix(sum, matmul(&mat, &rng));
    sum = mix(sum, hashTable(&table, &rng));
    return sum;
}

fn mix(h: u64, x: u64) u64 {
    return (h ^ x) *% 0x100_0000_01b3 +% (h >> 29);
}

fn xorshift(s: *u64) u64 {
    s.* ^= s.* << 13;
    s.* ^= s.* >> 7;
    s.* ^= s.* << 17;
    return s.*;
}

/// The number of primes below `buf.len`, plus a weighted sum of them.
fn sieve(buf: []u8) u64 {
    @memset(buf, 1);
    buf[0] = 0;
    buf[1] = 0;
    var i: usize = 2;
    while (i * i < buf.len) : (i += 1) {
        if (buf[i] == 0) continue;
        var j = i * i;
        while (j < buf.len) : (j += i) buf[j] = 0;
    }
    var count: u64 = 0;
    var weighted: u64 = 0;
    for (buf, 0..) |p, n| {
        count += p;
        weighted +%= p * n * (count & 7);
    }
    return count << 32 ^ weighted;
}

fn insertionSort(a: []u32) u64 {
    var swaps: u64 = 0;
    for (1..a.len) |i| {
        const x = a[i];
        var j = i;
        while (j > 0 and a[j - 1] > x) : (j -= 1) {
            a[j] = a[j - 1];
            swaps += 1;
        }
        a[j] = x;
    }
    return swaps ^ a[0] ^ @as(u64, a[a.len / 2]) << 32;
}

fn crc32(bytes: []const u8) u64 {
    var crc: u32 = 0xffff_ffff;
    for (bytes) |b| {
        crc ^= b;
        for (0..8) |_| {
            const m = 0 -% (crc & 1);
            crc = (crc >> 1) ^ (0xedb8_8320 & m);
        }
    }
    return ~crc;
}

fn collatz(limit: u64) u64 {
    var total: u64 = 0;
    var longest: u64 = 0;
    for (1..limit) |start| {
        var n: u64 = start;
        var steps: u64 = 0;
        while (n != 1) : (steps += 1) {
            n = if (n & 1 == 0) n >> 1 else 3 * n + 1;
        }
        total += steps;
        longest = @max(longest, steps);
    }
    return total << 16 | longest;
}

fn matmul(m: *[3][40][40]u32, rng: *u64) u64 {
    for (&m[0]) |*row| for (row) |*x| {
        x.* = @truncate(xorshift(rng) & 0xffff);
    };
    for (&m[1]) |*row| for (row) |*x| {
        x.* = @truncate(xorshift(rng) & 0xffff);
    };
    var trace: u64 = 0;
    for (0..40) |i| for (0..40) |j| {
        var acc: u32 = 0;
        for (0..40) |k| acc +%= m[0][i][k] *% m[1][k][j];
        m[2][i][j] = acc;
        if (i == j) trace +%= acc;
    };
    return trace ^ m[2][7][31];
}

/// Open addressing with linear probing: inserts and looks up pseudo-random keys.
fn hashTable(t: *[4096]u64, rng: *u64) u64 {
    @memset(t, 0);
    var found: u64 = 0;
    for (0..3000) |_| {
        const key = xorshift(rng) | 1;
        var i = key *% 0x9e37_79b9_7f4a_7c15 >> 52;
        while (t[i] != 0) i = (i + 1) & 4095;
        t[i] = key;
    }
    var probe = rng.*;
    for (0..20_000) |_| {
        const key = xorshift(&probe) | 1;
        var i = key *% 0x9e37_79b9_7f4a_7c15 >> 52;
        while (t[i] != 0) : (i = (i + 1) & 4095) {
            if (t[i] == key) {
                found += 1;
                break;
            }
        }
    }
    var sum: u64 = found;
    for (t, 0..) |x, i| sum +%= x >> 7 ^ i;
    return sum;
}
