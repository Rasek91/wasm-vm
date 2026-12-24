//! Bare-metal test of unaligned accesses that cross from one page into the next where the VA
//! carries far up: at multiples of 2^33 and more, and from the last page of the address space
//! to page 0. The fast TLB's index folds such high bits in (cpu/state.zig `FastTlb.group`), and
//! an access must not take the entry of the page it ends on for the one it starts on: that
//! would read and write the physical page in front of the second one, here a kernel page that
//! EL0 can't access. Loads and stores of 2 to 16 bytes at EL1, with EL0's permissions
//! (LDTR, STTR) and at EL0, in loops long enough for the JIT to compile them. The interpreter
//! makes a 16-byte access in two halves, and here it crosses between them, so only JIT code can
//! get that one wrong. It prints `cross ok` or `cross FAIL <what>` on the PL011 and spins on
//! `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [32]rt.Table align(4096) = undefined;
/// The physical pages: every pair of VA pages maps to `first` and `second`.
var pages: extern struct {
    first: [4096]u8,
    /// Between them, for the kernel only: what a wrong translation reaches.
    secret: [4096]u8,
    second: [4096]u8,
} align(4096) = undefined;
var user_stack: [4096]u8 align(4096) = undefined;
var failures: u32 = 0;

const rounds = 100;
/// Where the second page of each pair starts. The last pair is the last page and page 0.
const boundaries = [_]u64{ 1 << 33, 1 << 34, 1 << 35, 1 << 36, 1 << 37, 1 << 38, 0 };
/// The accesses: their size, and how many of their bytes are on the first page.
const Shape = struct { size: u5, before: u4 };
const shapes = [_]Shape{ .{ .size = 2, .before = 1 }, .{ .size = 4, .before = 3 }, .{ .size = 8, .before = 4 }, .{ .size = 16, .before = 8 } };
/// The last 8 bytes of the first page and the first 8 of the second.
const window: u128 = 0x2726_2524_2322_2120_1f1e_1d1c_1b1a_1918;
const secret_byte = 0x5e;

const Mode = enum { el1, unpriv, el0 };

export fn main() void {
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    // The PL011's 2 MiB instead of the whole first GiB: page 0 is in a pair.
    l1[0] = 0;
    space.map(0x0900_0000, 0x0900_0000, 2, rt.device | rt.uxn | rt.pxn);
    const flags = rt.normal | rt.el0 | rt.uxn | rt.pxn;
    for (boundaries) |b| {
        space.map(b -% 4096, @intFromPtr(&pages.first), 3, flags);
        space.map(b, @intFromPtr(&pages.second), 3, flags);
    }
    space.map(@intFromPtr(&user_stack), @intFromPtr(&user_stack), 3, flags);
    // TTBR0 and TTBR1 share the tables: both halves have the pairs.
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));
    // CPACR_EL1.FPEN, for the 16-byte accesses.
    rt.write("cpacr_el1", 3 << 20);
    rt.isb();

    @memset(&pages.first, 0);
    @memset(&pages.secret, secret_byte);
    @memset(&pages.second, 0);
    std.mem.writeInt(u64, pages.first[4088..], @truncate(window), .little);
    std.mem.writeInt(u64, pages.second[0..8], @truncate(window >> 64), .little);

    report("el1", run(.el1));
    report("unpriv", run(.unpriv));
    rt.enterEl0(@intFromPtr(&task), @intFromPtr(&user_stack) + user_stack.len);
}

/// At EL0, which can't write the program's variables.
fn task() callconv(.c) noreturn {
    asm volatile ("svc #0"
        :
        : [wrong] "{x0}" (run(.el0)),
    );
    unreachable;
}

/// The accesses that went wrong: bit 2 * its shape for a load, the next for a store.
fn run(comptime mode: Mode) u64 {
    var wrong: u64 = 0;
    for (boundaries) |b| {
        for ([_]u64{ 0, rt.kernel_base }) |half| {
            // (Page 0 follows the last page, in the upper half.)
            if (b == 0 and half != 0) continue;
            inline for (shapes, 0..) |shape, i| {
                if (mode == .unpriv and shape.size == 16) continue; // no such instruction
                wrong |= @as(u64, loads(mode, shape, half + b)) << 2 * i;
                wrong |= @as(u64, stores(mode, shape, half + b)) << 2 * i + 1;
            }
        }
    }
    return wrong;
}

noinline fn loads(comptime mode: Mode, comptime shape: Shape, b: u64) u1 {
    const want = window >> 8 * (8 - @as(u7, shape.before)) & ones(shape.size);
    var wrong = false;
    for (0..rounds) |_| {
        // The second page's translation is the last one used.
        _ = load(mode, 8, b);
        if (load(mode, shape.size, b -% shape.before) != want) wrong = true;
    }
    return @intFromBool(wrong);
}

noinline fn stores(comptime mode: Mode, comptime shape: Shape, b: u64) u1 {
    const shift = 8 * (8 - @as(u7, shape.before));
    const v: u128 = 0xf0e1_d2c3_b4a5_9687_7869_5a4b_3c2d_1e0f & ones(shape.size);
    const want = window & ~(ones(shape.size) << shift) | v << shift;
    var wrong = false;
    for (0..rounds) |_| {
        store(mode, 8, b, window >> 64);
        store(mode, shape.size, b -% shape.before, v);
        if (load(mode, 8, b -% 8) | load(mode, 8, b) << 64 != want) wrong = true;
        store(mode, 8, b -% 8, window & ones(8));
        store(mode, 8, b, window >> 64);
    }
    return @intFromBool(wrong);
}

fn ones(comptime bytes: u5) u128 {
    return if (bytes == 16) ~@as(u128, 0) else (@as(u128, 1) << 8 * @as(u7, bytes)) - 1;
}

inline fn load(comptime mode: Mode, comptime size: u5, va: u64) u128 {
    if (size == 16) {
        var lo: u64 = undefined;
        var hi: u64 = undefined;
        asm volatile (
            \\ .arch_extension simd
            \\ ldr q0, [%[va]]
            \\ mov %[lo], v0.d[0]
            \\ mov %[hi], v0.d[1]
            : [lo] "=r" (lo),
              [hi] "=r" (hi),
            : [va] "r" (va),
            : .{ .memory = true });
        return @as(u128, hi) << 64 | lo;
    }
    return asm volatile ((if (mode == .unpriv) "ldtr" else "ldr") ++ suffix(size) ++ ", [%[va]]"
        : [v] "=r" (-> u64),
        : [va] "r" (va),
        : .{ .memory = true });
}

inline fn store(comptime mode: Mode, comptime size: u5, va: u64, v: u128) void {
    if (size == 16) return asm volatile (
        \\ .arch_extension simd
        \\ mov v0.d[0], %[lo]
        \\ mov v0.d[1], %[hi]
        \\ str q0, [%[va]]
        :
        : [lo] "r" (@as(u64, @truncate(v))),
          [hi] "r" (@as(u64, @truncate(v >> 64))),
          [va] "r" (va),
        : .{ .memory = true });
    asm volatile ((if (mode == .unpriv) "sttr" else "str") ++ suffix(size) ++ ", [%[va]]"
        :
        : [v] "r" (@as(u64, @truncate(v))),
          [va] "r" (va),
        : .{ .memory = true });
}

fn suffix(comptime size: u5) []const u8 {
    return switch (size) {
        2 => "h %[v:w]",
        4 => " %[v:w]",
        8 => " %[v]",
        else => unreachable,
    };
}

fn report(mode: []const u8, wrong: u64) void {
    // Nothing but the pairs' own pages may have changed.
    var damage = false;
    for (&pages.secret) |*byte| {
        if (@as(*volatile u8, byte).* != secret_byte) damage = true;
        byte.* = secret_byte;
    }
    if (wrong == 0 and !damage) return;
    if (failures == 0) rt.print("cross FAIL");
    failures += 1;
    rt.print(" ");
    rt.print(mode);
    rt.print(" ");
    rt.printHex(wrong);
    if (damage) rt.print(" kernel page written");
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el0 and f.class() == rt.ec_svc) {
        report("el0", f.x[0]);
        rt.print(if (failures == 0) "cross ok\n" else "\n");
        rt.halt();
    }
    rt.print("cross FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
