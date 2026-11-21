//! Bare-metal integer self-test for the interpreter.
//!
//! Every input goes through a volatile load, so the compiler has to emit real instructions for the
//! operation, while the expected value is computed by the Zig compiler at comptime. The program
//! prints `arith ok` or `arith FAIL <case>...` on the PL011, leaves the number of failures in x0
//! and then spins on `b .`.

const std = @import("std");

const uart_dr: *volatile u32 = @ptrFromInt(0x0900_0000);

export fn _start() linksection(".text.boot") callconv(.naked) noreturn {
    asm volatile (
        \\ ldr x0, =stack_top
        \\ mov sp, x0
        \\ bl main
        \\ 1: b 1b
    );
}

pub const panic = std.debug.no_panic;

var case: u32 = 0;
var failures: u32 = 0;

export fn main() u32 {
    alu();
    flags();
    bits();
    memory();
    control();
    if (failures == 0) {
        print("arith ok\n");
    } else {
        print("\n");
    }
    return failures;
}

fn print(s: []const u8) void {
    for (s) |c| uart_dr.* = c;
}

fn printNumber(n: u32) void {
    var buf: [10]u8 = undefined;
    var i: usize = buf.len;
    var v = n;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + v % 10);
        v /= 10;
        if (v == 0) break;
    }
    print(buf[i..]);
}

fn check(got: anytype, want: @TypeOf(got)) void {
    case += 1;
    if (got != want) {
        if (failures == 0) print("arith FAIL");
        failures += 1;
        print(" ");
        printNumber(case);
    }
}

/// Hides a comptime value from the optimizer.
fn in(comptime T: type, comptime v: T) T {
    var x: T = v;
    return @as(*volatile T, &x).*;
}

/// Checks `op(x, y)` computed at runtime against the same expression at comptime.
fn bin(comptime T: type, comptime op: fn (T, T) T, comptime x: T, comptime y: T) void {
    check(op(in(T, x), in(T, y)), comptime op(x, y));
}

fn un(comptime T: type, comptime op: fn (T) T, comptime x: T) void {
    check(op(in(T, x)), comptime op(x));
}

fn Ops(comptime T: type) type {
    return struct {
        fn add(x: T, y: T) T {
            return x +% y;
        }
        fn sub(x: T, y: T) T {
            return x -% y;
        }
        fn mul(x: T, y: T) T {
            return x *% y;
        }
        fn bitAnd(x: T, y: T) T {
            return x & y;
        }
        fn bitOr(x: T, y: T) T {
            return x | y;
        }
        fn bitXor(x: T, y: T) T {
            return x ^ y;
        }
        fn andNot(x: T, y: T) T {
            return x & ~y;
        }
        fn orNot(x: T, y: T) T {
            return x | ~y;
        }
        fn xorNot(x: T, y: T) T {
            return x ^ ~y;
        }
        fn shl(x: T, y: T) T {
            return x << amount(y);
        }
        fn shr(x: T, y: T) T {
            return x >> amount(y);
        }
        fn amount(y: T) std.math.Log2Int(T) {
            const U = std.meta.Int(.unsigned, @bitSizeOf(T));
            return @intCast(@as(U, @bitCast(y)) % @bitSizeOf(T));
        }
        fn rotr(x: T, y: T) T {
            const U = std.meta.Int(.unsigned, @bitSizeOf(T));
            return @bitCast(std.math.rotr(U, @as(U, @bitCast(x)), @as(U, @bitCast(y)) % @bitSizeOf(T)));
        }
        fn div(x: T, y: T) T {
            return @divTrunc(x, y);
        }
        fn rem(x: T, y: T) T {
            return @rem(x, y);
        }
        fn min(x: T, y: T) T {
            return @min(x, y);
        }
        fn max(x: T, y: T) T {
            return @max(x, y);
        }
        fn mulHigh(x: T, y: T) T {
            const W = std.meta.Int(@typeInfo(T).int.signedness, 2 * @bitSizeOf(T));
            return @truncate(@as(W, x) * @as(W, y) >> @bitSizeOf(T));
        }
        fn clz(x: T) T {
            return @clz(x);
        }
        fn ctz(x: T) T {
            return @ctz(x);
        }
        fn popCount(x: T) T {
            return @popCount(x);
        }
        fn byteSwap(x: T) T {
            return @byteSwap(x);
        }
        fn bitReverse(x: T) T {
            return @bitReverse(x);
        }
        fn neg(x: T) T {
            return 0 -% x;
        }
        fn shl3(x: T) T {
            return x << 3;
        }
        fn shr5(x: T) T {
            return x >> 5;
        }
    };
}

fn alu() void {
    inline for (.{ u64, u32, i64, i32 }) |T| {
        const O = Ops(T);
        const a: T = @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(0xfedc_ba98_7654_3210)));
        const b: T = @bitCast(@as(std.meta.Int(.unsigned, @bitSizeOf(T)), @truncate(0x0123_4567_89ab_cdef)));
        inline for (.{ O.add, O.sub, O.mul, O.bitAnd, O.bitOr, O.bitXor, O.andNot, O.orNot, O.xorNot, O.min, O.max, O.mulHigh }) |op| {
            bin(T, op, a, b);
            bin(T, op, b, a);
            bin(T, op, a, a);
        }
        inline for (.{ O.shl, O.shr, O.rotr }) |op| {
            inline for (.{ 0, 1, 7, @bitSizeOf(T) - 1 }) |s| bin(T, op, a, s);
        }
        inline for (.{ O.div, O.rem }) |op| {
            bin(T, op, a, b);
            bin(T, op, b, 7);
            bin(T, op, a, 1);
            bin(T, op, a, -%@as(T, 3));
        }
        inline for (.{ O.clz, O.ctz, O.popCount, O.byteSwap, O.bitReverse, O.neg, O.shl3, O.shr5 }) |op| {
            un(T, op, a);
            un(T, op, b);
            un(T, op, 0);
        }
    }
    // Widening multiplies (SMULL/UMULL) and sign/zero extension.
    check(@as(u64, in(u32, 0xffff_fff0)) * in(u32, 0x1234_5678), 0xffff_fff0 * 0x1234_5678);
    check(@as(i64, in(i32, -5)) * in(i32, 0x7fff_ffff), -5 * 0x7fff_ffff);
    check(@as(i64, @as(i8, @bitCast(in(u8, 0x80)))), -128);
    check(@as(i64, @as(i16, @bitCast(in(u16, 0x8001)))), -32767);
    check(@as(i64, @as(i32, @bitCast(in(u32, 0xffff_fffe)))), -2);
    check(@as(u64, in(u8, 0xff)) + in(u64, 1), 0x100);
}

fn Overflow(comptime T: type) type {
    return struct {
        fn add(x: T, y: T) T {
            const r = @addWithOverflow(x, y);
            return r[0] +% r[1];
        }
        fn sub(x: T, y: T) T {
            const r = @subWithOverflow(x, y);
            return r[0] +% r[1];
        }
        fn cmp(x: T, y: T) T {
            var r: T = 0;
            if (x < y) r |= 1;
            if (x <= y) r |= 2;
            if (x > y) r |= 4;
            if (x >= y) r |= 8;
            if (x == y) r |= 16;
            if (x != y) r |= 32;
            return r;
        }
        fn both(x: T, y: T) T {
            return @intFromBool(x > 5 and y < 3) | @as(T, @intFromBool(x == 1 or y == 2)) << 1;
        }
    };
}

fn flags() void {
    @setEvalBranchQuota(10_000);
    inline for (.{ u64, u32, i64, i32, u128 }) |T| {
        const O = Overflow(T);
        const max = std.math.maxInt(T);
        const min = std.math.minInt(T);
        const values = .{ 0, 1, 2, 3, 6, max, min, max - 1, min +% 1 };
        inline for (values) |x| inline for (values) |y| {
            inline for (.{ O.add, O.sub, O.cmp, O.both }) |op| bin(T, op, x, y);
        };
    }
}

const Packed = packed struct(u32) { a: u5, b: i7, c: u12, d: u8 };

fn bits() void {
    // Bitfield insert/extract (BFI, UBFX, SBFX) through a packed struct.
    var p: Packed = @bitCast(in(u32, 0xdead_beef));
    check(p.a, 0xdead_beef & 0x1f);
    check(p.b, @as(i7, @bitCast(@as(u7, (0xdead_beef >> 5) & 0x7f))));
    check(p.c, (0xdead_beef >> 12) & 0xfff);
    p.c = in(u12, 0x5a5);
    p.b = in(i7, -3);
    check(@as(u32, @bitCast(p)), comptime blk: {
        var q: Packed = @bitCast(@as(u32, 0xdead_beef));
        q.c = 0x5a5;
        q.b = -3;
        break :blk @bitCast(q);
    });
    // Logical immediates and wide moves.
    check(in(u64, 0x1234_5678_9abc_def0) & 0x00ff_00ff_00ff_00ff, 0x0034_0078_00bc_00f0);
    check(in(u64, 0) | 0x5555_5555_5555_5555, 0x5555_5555_5555_5555);
    check(in(u32, 0x1234_5678) ^ 0xf0f0_f0f0, 0x1234_5678 ^ 0xf0f0_f0f0);
    check(in(u64, 7) +% 0xffff_0000_ffff_0000, 0xffff_0000_ffff_0007);
    // Funnel shift (EXTR).
    check(in(u64, 0x0123_4567_89ab_cdef) << 12 | in(u64, 0xfedc_ba98_7654_3210) >> 52, 0x3456_789a_bcde_ffed);
}

fn memory() void {
    var buf: [64]u8 align(16) = undefined;
    const p: [*]volatile u8 = &buf;
    for (0..buf.len) |i| p[i] = @intCast(0x80 + i);

    const v8: *volatile [64]i8 = @ptrCast(&buf);
    const v16: *volatile [32]i16 = @ptrCast(&buf);
    const v32: *volatile [16]i32 = @ptrCast(&buf);
    const v64: *volatile [8]u64 = @ptrCast(&buf);
    check(@as(i64, v8[in(usize, 1)]), -127);
    check(@as(i64, v16[in(usize, 3)]), @as(i16, @bitCast(@as(u16, 0x8786))));
    check(@as(i64, v32[in(usize, 2)]), @as(i32, @bitCast(@as(u32, 0x8b8a_8988))));
    check(v64[in(usize, 5)], 0xafae_adac_abaa_a9a8);

    // Unaligned access, register offsets and stores of each size.
    const unaligned: *align(1) volatile u64 = @ptrCast(&buf[in(usize, 3)]);
    check(unaligned.*, 0x8a89_8887_8685_8483);
    unaligned.* = 0x1122_3344_5566_7788;
    check(v64[0], 0x4455_6677_8882_8180);
    v16[in(usize, 9)] = -2;
    check(v32[4], @as(i32, @bitCast(@as(u32, 0xfffe_9190))));
    v8[in(usize, 33)] = 0x12;
    check(v32[8], @as(i32, @bitCast(@as(u32, 0xa3a2_12a0))));

    // Struct copies (LDP/STP) and a pointer-walking loop (post-index).
    const Pair = struct { x: u64, y: u64, z: u32, w: u32 };
    var src: Pair = .{ .x = in(u64, 1), .y = in(u64, 2), .z = in(u32, 3), .w = in(u32, 4) };
    var dst: Pair = undefined;
    @as(*volatile Pair, &dst).* = @as(*volatile Pair, &src).*;
    check(dst.x + dst.y + dst.z + dst.w, 10);

    var words: [16]u32 = undefined;
    for (&words, 0..) |*w, i| w.* = in(u32, 3) * @as(u32, @intCast(i));
    var sum: u64 = 0;
    for (@as(*volatile [16]u32, &words)) |w| sum += w;
    check(sum, 3 * 120);
}

fn classify(x: u32) u32 {
    return switch (x) {
        0 => 11,
        1 => 22,
        2 => 33,
        3 => 44,
        4 => 55,
        5 => 66,
        6 => 77,
        else => 88,
    };
}

noinline fn fib(n: u32) u32 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

fn control() void {
    // A jump table (ADR + LDR register offset + BR), recursion (BL/RET), and a counted loop.
    inline for (0..9) |i| check(classify(in(u32, @intCast(i))), comptime classify(@intCast(i)));
    check(fib(in(u32, 15)), 610);
    var n: u64 = 0;
    var i = in(u64, 1000);
    while (i != 0) : (i -= 1) n +%= i * i;
    check(n, 333_833_500);
}
