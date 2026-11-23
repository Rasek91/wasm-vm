//! Bare-metal FP and AdvSIMD self-test, built with FP and NEON (unlike the other programs).
//!
//! As in arith.zig, every input goes through a volatile load and the expected value is computed
//! by the Zig compiler at comptime (IEEE arithmetic, round to nearest). What comptime can't
//! give, the FPCR rounding modes, flush-to-zero and the FPSR flags, is checked against fixed
//! values. The program enables FP (CPACR_EL1.FPEN), prints `simd ok <checksum>` or
//! `simd FAIL <case>...` on the PL011, and spins on `b .`. The checksum comes from a vector
//! loop over a buffer, so the same output in every mode also compares the JIT with the
//! interpreter.

const std = @import("std");

const uart_dr: *volatile u32 = @ptrFromInt(0x0900_0000);

export fn _start() linksection(".text.boot") callconv(.naked) noreturn {
    asm volatile (
        \\ ldr x0, =stack_top
        \\ mov sp, x0
        \\ mov x0, #(3 << 20)
        \\ msr cpacr_el1, x0
        \\ isb
        \\ bl main
        \\ 1: b 1b
    );
}

pub const panic = std.debug.no_panic;

var case: u32 = 0;
var failures: u32 = 0;

export fn main() u32 {
    scalar(f64);
    scalar(f32);
    conversions();
    rounding();
    status();
    vectors();
    var sum = checksum();
    // Often enough for the JIT to compile them (and run them in wasm SIMD where it can).
    for (0..40) |round| sum ^= instructions(round);
    if (failures == 0) {
        print("simd ok ");
        printHex(sum);
    }
    print("\n");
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

fn printHex(v: u64) void {
    for (0..16) |i| {
        const nibble: u4 = @truncate(v >> @intCast(60 - 4 * i));
        print(&.{"0123456789abcdef"[nibble]});
    }
}

fn fail() void {
    if (failures == 0) print("simd FAIL");
    failures += 1;
    print(" ");
    printNumber(case);
}

fn check(got: anytype, want: @TypeOf(got)) void {
    case += 1;
    if (got != want) fail();
}

/// Compares floats by their bits, any NaN with any NaN.
fn checkFloat(comptime T: type, got: T, want: T) void {
    case += 1;
    const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
    if (std.math.isNan(want)) {
        if (!std.math.isNan(got)) fail();
    } else if (@as(Bits, @bitCast(got)) != @as(Bits, @bitCast(want))) fail();
}

/// Hides a comptime value from the optimizer.
fn in(comptime T: type, comptime v: T) T {
    var x: T = v;
    return @as(*volatile T, &x).*;
}

fn values(comptime T: type) []const T {
    const tiny = std.math.floatTrueMin(T);
    return &[_]T{ 0, -0.0, 1, -1.5, 3, 1.0 / 3.0, 0.1, -2.5, 1e30, -1e-30, tiny, 3 * tiny, std.math.floatMin(T), std.math.floatMax(T), std.math.inf(T), -std.math.inf(T), std.math.nan(T), 1 << 24, 0x1.000002p24, 12345.678 };
}

fn scalar(comptime T: type) void {
    const vs = comptime values(T);
    @setEvalBranchQuota(100_000);
    inline for (vs) |x| {
        checkFloat(T, @sqrt(in(T, x)), comptime @sqrt(x));
        checkFloat(T, -in(T, x), comptime -x);
        checkFloat(T, @abs(in(T, x)), comptime @abs(x));
        inline for (vs[0..12]) |y| {
            checkFloat(T, in(T, x) + in(T, y), comptime x + y);
            checkFloat(T, in(T, x) - in(T, y), comptime x - y);
            checkFloat(T, in(T, x) * in(T, y), comptime x * y);
            checkFloat(T, in(T, x) / in(T, y), comptime x / y);
            checkFloat(T, @mulAdd(T, in(T, x), in(T, y), in(T, 0.75)), comptime @mulAdd(T, x, y, 0.75));
            check(in(T, x) < in(T, y), comptime x < y);
            check(in(T, x) == in(T, y), comptime x == y);
            check(in(T, x) >= in(T, y), comptime x >= y);
        }
    }
}

fn conversions() void {
    @setEvalBranchQuota(100_000);
    inline for ([_]f64{ 0, -0.0, 1.5, -1.5, 2.5, -2.5, 1e10, -7.75, 123456789.123, 0.49999999999999994 }) |x| {
        check(@as(i64, @intFromFloat(in(f64, x))), comptime @as(i64, @intFromFloat(x)));
        if (comptime @abs(x) < 2e9) check(@as(i32, @intFromFloat(in(f64, x))), comptime @as(i32, @intFromFloat(x)));
        checkFloat(f64, @round(in(f64, x)), comptime @round(x));
        checkFloat(f64, @floor(in(f64, x)), comptime @floor(x));
        checkFloat(f64, @ceil(in(f64, x)), comptime @ceil(x));
        checkFloat(f64, @trunc(in(f64, x)), comptime @trunc(x));
        checkFloat(f32, @floatCast(in(f64, x)), comptime @as(f32, @floatCast(x)));
        checkFloat(f16, @floatCast(in(f64, x)), comptime @as(f16, @floatCast(x)));
        checkFloat(f32, @floatCast(in(f16, @floatCast(x))), comptime @as(f32, @as(f16, @floatCast(x))));
    }
    inline for ([_]i64{ 0, 1, -1, 1 << 53, (1 << 53) + 1, std.math.maxInt(i64), std.math.minInt(i64), 123456789 }) |n| {
        checkFloat(f64, @floatFromInt(in(i64, n)), comptime @as(f64, @floatFromInt(n)));
        checkFloat(f32, @floatFromInt(in(i64, n)), comptime @as(f32, @floatFromInt(n)));
        checkFloat(f64, @floatFromInt(in(u64, @bitCast(n))), comptime @as(f64, @floatFromInt(@as(u64, @bitCast(n)))));
    }
    // Saturation of the conversions to integers, and NaN to 0.
    check(fcvtzs(in(f64, 1e30)), std.math.maxInt(i64));
    check(fcvtzs(in(f64, -1e30)), std.math.minInt(i64));
    check(fcvtzs(in(f64, std.math.nan(f64))), 0);
}

fn fcvtzs(x: f64) i64 {
    return asm ("fcvtzs %[r], %[x:d]"
        : [r] "=r" (-> i64),
        : [x] "w" (x),
    );
}

fn setFpcr(v: u64) void {
    asm volatile ("msr fpcr, %[v]"
        :
        : [v] "r" (v),
    );
}

fn getFpsr() u64 {
    return asm volatile ("mrs %[r], fpsr"
        : [r] "=r" (-> u64),
    );
}

fn setFpsr(v: u64) void {
    asm volatile ("msr fpsr, %[v]"
        :
        : [v] "r" (v),
    );
}

fn fadd32(x: f32, y: f32) u32 {
    return @bitCast(asm volatile ("fadd %[r:s], %[x:s], %[y:s]"
        : [r] "=w" (-> f32),
        : [x] "w" (x),
          [y] "w" (y),
    ));
}

fn frinti(x: f64) f64 {
    return asm volatile ("frinti %[r:d], %[x:d]"
        : [r] "=w" (-> f64),
        : [x] "w" (x),
    );
}

fn rounding() void {
    const tiny: f32 = 0x1p-30;
    const modes = [_]u64{ 0, 1 << 22, 2 << 22, 3 << 22 }; // RN, RP, RM, RZ
    const up = [_]u32{ 0x3f80_0000, 0x3f80_0001, 0x3f80_0000, 0x3f80_0000 }; // 1 + 2^-30
    const down = [_]u32{ 0xbf80_0000, 0xbf80_0000, 0xbf80_0001, 0xbf80_0000 }; // -1 - 2^-30
    const third = [_]f64{ 2, 3, 2, 2 }; // frinti 2.5
    for (modes, 0..) |m, i| {
        setFpcr(m);
        check(fadd32(in(f32, 1), in(f32, tiny)), up[i]);
        check(fadd32(in(f32, -1), in(f32, -tiny)), down[i]);
        check(frinti(in(f64, 2.5)), third[i]);
    }
    // Flush to zero: a denormal operand counts as zero, a denormal result becomes zero.
    setFpcr(1 << 24);
    check(fadd32(in(f32, std.math.floatTrueMin(f32)), in(f32, 0)), 0);
    check(fadd32(in(f32, std.math.floatMin(f32)), in(f32, -std.math.floatMin(f32) * 1.5)), 0x8000_0000);
    // Default NaN.
    setFpcr(1 << 25);
    check(fadd32(in(f32, @bitCast(@as(u32, 0x7fc0_1234))), in(f32, 1)), 0x7fc0_0000);
    setFpcr(0);
    check(fadd32(in(f32, @bitCast(@as(u32, 0x7fc0_1234))), in(f32, 1)), 0x7fc0_1234);
    check(fadd32(in(f32, @bitCast(@as(u32, 0x7f80_0001))), in(f32, 1)), 0x7fc0_0001);
}

fn status() void {
    const flags = [_]struct { f32, f32, u64 }{
        .{ 1, 3, 0x10 }, // inexact
        .{ 0, 0, 0x01 }, // invalid
        .{ 1, 0, 0x02 }, // divide by zero
        .{ 0x1p100, 0x1p-100, 0x14 }, // overflow, inexact
        .{ 0x1p-100, 0x1p100, 0x18 }, // underflow, inexact
        .{ 1, 4, 0 },
    };
    inline for (flags) |f| {
        setFpsr(0);
        const r = in(f32, f[0]) / in(f32, f[1]);
        std.mem.doNotOptimizeAway(r);
        check(getFpsr(), f[2]);
    }
    setFpsr(0);
}

fn vectors() void {
    @setEvalBranchQuota(100_000);
    const F4 = @Vector(4, f32);
    const a: F4 = .{ 1.5, -2.25, 1e20, 0.1 };
    const b: F4 = .{ 3, 0.5, -1e-20, 7 };
    const v = in(F4, a);
    const w = in(F4, b);
    inline for (0..4) |i| {
        checkFloat(f32, (v + w)[i], comptime (a + b)[i]);
        checkFloat(f32, (v * w)[i], comptime (a * b)[i]);
        checkFloat(f32, (v / w)[i], comptime (a / b)[i]);
        checkFloat(f32, @sqrt(@abs(v))[i], comptime @sqrt(@abs(a))[i]);
        checkFloat(f32, @mulAdd(F4, v, w, v)[i], comptime @mulAdd(F4, a, b, a)[i]);
        checkFloat(f32, @min(v, w)[i], comptime @min(a, b)[i]);
    }
    checkFloat(f32, @reduce(.Add, v * w), comptime @reduce(.Add, a * b));
    checkFloat(f32, @reduce(.Max, v), comptime @reduce(.Max, a));

    const B16 = @Vector(16, u8);
    const x: B16 = .{ 0, 1, 2, 3, 250, 251, 252, 253, 0x80, 0x7f, 0x55, 0xaa, 9, 8, 7, 6 };
    const y: B16 = .{ 255, 254, 3, 4, 10, 20, 30, 40, 0x80, 0x81, 0xaa, 0x55, 1, 2, 3, 4 };
    const p = in(B16, x);
    const q = in(B16, y);
    const pair = struct {
        fn of(r: B16) u128 {
            return @bitCast(r);
        }
    };
    check(pair.of(p +% q), comptime pair.of(x +% y));
    check(pair.of(p +| q), comptime pair.of(x +| y));
    check(pair.of(p -| q), comptime pair.of(x -| y));
    check(pair.of(@max(p, q)), comptime pair.of(@max(x, y)));
    check(pair.of(p *% q), comptime pair.of(x *% y));
    check(pair.of(@popCount(p)), comptime pair.of(@popCount(x)));
    check(pair.of(@clz(p)), comptime pair.of(@clz(x)));
    check(pair.of(p >> @splat(3)), comptime pair.of(x >> @splat(3)));
    check(pair.of(@select(u8, p > q, p, q)), comptime pair.of(@select(u8, x > y, x, y)));
    check(pair.of(@shuffle(u8, p, q, [16]i32{ 0, -1, 2, -3, 4, -5, 6, -7, 8, -9, 10, -11, 12, -13, 14, -16 })), comptime pair.of(@shuffle(u8, x, y, [16]i32{ 0, -1, 2, -3, 4, -5, 6, -7, 8, -9, 10, -11, 12, -13, 14, -16 })));
    check(@reduce(.Add, @as(@Vector(16, u16), p)), comptime @reduce(.Add, @as(@Vector(16, u16), x)));
    check(@reduce(.Max, p), comptime @reduce(.Max, x));
    const H8 = @Vector(8, i16);
    const h: H8 = .{ -32768, 32767, -1, 1, 1000, -1000, 12345, -12345 };
    const g: H8 = .{ 2, 2, -32768, 32767, 1000, 1000, 3, -3 };
    check(@as(u128, @bitCast(in(H8, h) *% in(H8, g))), comptime @as(u128, @bitCast(h *% g)));
    check(@as(u128, @bitCast(in(H8, h) +| in(H8, g))), comptime @as(u128, @bitCast(h +| g)));
    check(@as(u64, @bitCast(@as(@Vector(8, i8), @truncate(in(H8, h))))), comptime @as(u64, @bitCast(@as(@Vector(8, i8), @truncate(h)))));
    const D2 = @Vector(2, u64);
    const e: D2 = .{ 0xffff_ffff_ffff_ffff, 0x1234_5678_9abc_def0 };
    check(@as(u128, @bitCast(in(D2, e) +% in(D2, e))), comptime @as(u128, @bitCast(e +% e)));
    check(@as(u128, @bitCast(in(D2, e) << @splat(7))), comptime @as(u128, @bitCast(e << @splat(7))));
}

/// AdvSIMD instructions one by one on pseudo-random registers (V0 is also an input), hashed.
/// Their results aren't checked here: check mode compares the JIT's (wasm SIMD where it
/// inlines them) with the interpreter's after every instruction.
const vector_insns = [_][]const u8{
    "add v0.16b, v1.16b, v2.16b",  "add v0.8b, v1.8b, v2.8b",      "add v0.8h, v1.8h, v2.8h",      "add v0.4h, v1.4h, v2.4h",
    "add v0.4s, v1.4s, v2.4s",     "add v0.2s, v1.2s, v2.2s",      "add v0.2d, v1.2d, v2.2d",      "sub v0.16b, v1.16b, v2.16b",
    "sub v0.4s, v1.4s, v2.4s",     "sub v0.2d, v1.2d, v2.2d",      "and v0.16b, v1.16b, v2.16b",   "bic v0.8b, v1.8b, v2.8b",
    "orr v0.16b, v1.16b, v2.16b",  "orn v0.16b, v1.16b, v2.16b",   "eor v0.8b, v1.8b, v2.8b",      "bsl v0.16b, v1.16b, v2.16b",
    "bit v0.16b, v1.16b, v2.16b",  "bif v0.8b, v1.8b, v2.8b",      "cmeq v0.16b, v1.16b, v2.16b",  "cmeq v0.2d, v1.2d, v1.2d",
    "cmgt v0.8h, v1.8h, v2.8h",    "cmhi v0.4s, v1.4s, v2.4s",     "cmge v0.2d, v1.2d, v2.2d",     "cmhs v0.8b, v1.8b, v2.8b",
    "cmhi v0.2d, v1.2d, v2.2d",    "smax v0.16b, v1.16b, v2.16b",  "umax v0.8h, v1.8h, v2.8h",     "smin v0.4s, v1.4s, v2.4s",
    "umin v0.2s, v1.2s, v2.2s",    "mul v0.8h, v1.8h, v2.8h",      "mul v0.4s, v1.4s, v2.4s",      "mul v0.16b, v1.16b, v2.16b",
    "cnt v0.16b, v1.16b",          "cnt v0.8b, v1.8b",             "not v0.16b, v1.16b",           "abs v0.16b, v1.16b",
    "abs v0.4h, v1.4h",            "neg v0.4s, v1.4s",             "neg v0.2d, v1.2d",             "zip1 v0.16b, v1.16b, v2.16b",
    "zip2 v0.8b, v1.8b, v2.8b",    "uzp1 v0.8h, v1.8h, v2.8h",     "uzp2 v0.4h, v1.4h, v2.4h",     "trn1 v0.4s, v1.4s, v2.4s",
    "trn2 v0.2s, v1.2s, v2.2s",    "zip1 v0.2d, v1.2d, v2.2d",     "uzp2 v0.2d, v1.2d, v2.2d",     "ext v0.16b, v1.16b, v2.16b, #3",
    "ext v0.8b, v1.8b, v2.8b, #5", "tbl v0.16b, {v1.16b}, v2.16b", "tbl v0.8b, {v1.16b}, v2.8b",   "movi v0.2d, #0xff00ff00ff00ff00",
    "movi v0.8b, #0x5a",           "movi v0.4s, #0x3c, lsl #16",   "movi v0.4s, #0x7d, msl #8",    "mvni v0.8h, #0x12, lsl #8",
    "orr v0.4s, #0x81, lsl #24",   "bic v0.8h, #0xf0",             "fmov v0.4s, #-1.5",            "fmov v0.2d, #0.125",
    "shl v0.16b, v1.16b, #3",      "shl v0.2d, v1.2d, #63",        "ushr v0.8h, v1.8h, #15",       "ushr v0.4s, v1.4s, #32",
    "ushr v0.2d, v1.2d, #64",      "sshr v0.16b, v1.16b, #8",      "sshr v0.2s, v1.2s, #7",        "sshr v0.2d, v1.2d, #64",
    "dup v0.16b, v1.b[15]",        "dup v0.8h, v1.h[7]",           "dup v0.4s, v1.s[3]",           "dup v0.2d, v1.d[1]",
    "dup v0.8b, v1.b[0]",          "dup v0.2s, v1.s[1]",           "cmtst v0.16b, v1.16b, v2.16b", "uqadd v0.16b, v1.16b, v2.16b",
};

fn instructions(round: usize) u64 {
    var regs: [3]u128 align(16) = .{ @as(u128, 0x0123_4567_89ab_cdef_fedc_ba98_7654_3210) +% round, 0x8000_7fff_0001_ffff_8080_0f0f_1234_5678, 0xa5a5_5a5a_0000_ffff_dead_beef_cafe_f00d };
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (vector_insns) |text| {
        var out: u128 align(16) = undefined;
        asm volatile ("ldp q1, q2, [%[in]]\n ldr q0, [%[in], #32]\n " ++ text ++ "\n str q0, [%[out]]"
            :
            : [in] "r" (&regs),
              [out] "r" (&out),
            : .{ .v0 = true, .v1 = true, .v2 = true, .memory = true });
        h = (h ^ @as(u64, @truncate(out))) *% 0x100_0000_01b3;
        h = (h ^ @as(u64, @truncate(out >> 64))) *% 0x100_0000_01b3;
        regs[0] = regs[0] *% 0x9e37_79b9_7f4a_7c15_f39c_c060_5ced_c835 +% out;
        regs[1] ^= regs[0] >> 7;
    }
    return h;
}

var buffer: [4096]u8 align(16) = undefined;

/// A vector hash over a buffer, filled and summed with 16-byte loads and stores.
fn checksum() u64 {
    const V = @Vector(4, u32);
    var seed: V = .{ 0x9e37_79b9, 0x85eb_ca6b, 0xc2b2_ae35, 0x27d4_eb2f };
    const words: *[buffer.len / 16]V = @ptrCast(&buffer);
    for (words, 0..) |*word, i| {
        seed = (seed ^ (seed << @splat(13))) +% @as(V, @splat(@intCast(i)));
        seed ^= seed >> @splat(17);
        word.* = seed;
    }
    var acc: V = @splat(1);
    for (0..8) |_| {
        for (words) |word| acc = (acc *% @as(V, @splat(31))) +% (word ^ (acc >> @splat(5)));
    }
    var fsum: @Vector(2, f64) = @splat(0);
    for (words) |word| fsum += @as(@Vector(2, f64), @floatFromInt(@as(@Vector(2, u32), .{ word[0], word[3] }))) * @as(@Vector(2, f64), @splat(0.125));
    const h: u64 = @as(u64, acc[0]) << 32 | (acc[1] ^ acc[2] ^ acc[3]);
    return h ^ @as(u64, @bitCast(fsum[0] + fsum[1]));
}
