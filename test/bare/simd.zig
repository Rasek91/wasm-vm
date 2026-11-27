//! Bare-metal FP and AdvSIMD self-test, built with FP and NEON (unlike the other programs).
//!
//! As in arith.zig, every input goes through a volatile load and the expected value is computed
//! by the Zig compiler at comptime (IEEE arithmetic, round to nearest). What comptime can't
//! give, the FPCR rounding modes, flush-to-zero and the FPSR flags, is checked against fixed
//! values. The program enables FP (CPACR_EL1.FPEN), prints `simd ok <checksum>` or
//! `simd FAIL <case>...` on the PL011, and spins on `b .`. The checksum comes from a vector
//! loop over a buffer, and from FP and AdvSIMD instructions run on edge-case operands with their
//! FPSR flags (`sweep`), so the same output in every mode also compares the JIT with the
//! interpreter. `fastPath` checks the JIT's inline FP (and its fallbacks) against fixed values.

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
    fastPath();
    var sum = checksum();
    // Often enough for the JIT to compile them (and run them in wasm SIMD where it can).
    for (0..40) |round| sum ^= instructions(round);
    for (0..sweep_rounds) |round| sum ^= sweep(round);
    setFpcr(0);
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

/// The registers an instruction of `run` reads: V1, V2, V0 (also the result), X0 and NZCV.
const In = extern struct { v1: u128, v2: u128, v0: u128, x0: u64, nzcv: u64 };
/// What it leaves: V0, FPSR (cleared before), NZCV and X0.
const Out = extern struct { v0: u128, fpsr: u64, nzcv: u64, x0: u64, pad: u64 = 0 };

/// Runs one instruction on `in` (a function of its own per instruction, called in loops: the JIT
/// compiles it).
fn run(comptime text: []const u8, in_: *const In) Out {
    var out: Out align(16) = undefined;
    asm volatile (
        \\ ldp q1, q2, [%[in]]
        \\ ldr q0, [%[in], #32]
        \\ ldp x0, x9, [%[in], #48]
        \\ msr nzcv, x9
        \\ msr fpsr, xzr
        \\
    ++ text ++
        \\
        \\ str q0, [%[out]]
        \\ mrs x9, fpsr
        \\ str x9, [%[out], #16]
        \\ mrs x9, nzcv
        \\ stp x9, x0, [%[out], #24]
        :
        : [in] "r" (in_),
          [out] "r" (&out),
        : .{ .v0 = true, .v1 = true, .v2 = true, .x0 = true, .x9 = true, .nzcv = true, .fpsr = true, .memory = true });
    return out;
}

const f32_values = [_]u32{
    0x3f80_0000, 0x4040_0000, 0x3eaa_aaab, 0x0080_0000, 0x0000_0001, 0x007f_ffff, 0x7f7f_ffff, 0x7f80_0000,
    0x7fc0_1234, 0x7f80_0001, 0x8000_0000, 0x0000_0000, 0x3f80_0001, 0x3380_0000, 0x4b80_0000, 0x4b80_0001,
    0x3f00_0000, 0x5f00_0000, 0x4f80_0000, 0xcf00_0000, 0x3fc0_0000, 0xc020_0000, 0x2000_0000, 0x0c00_0000,
    0x7200_0000, 0x3380_0001, 0x3f7f_fffe, 0xbf80_0000, 0x1f80_0000, 0x4eff_ffff, 0x3dcc_cccd, 0xc2f6_e979,
};
const f64_values = [_]u64{
    0x3ff0_0000_0000_0000, 0x4008_0000_0000_0000, 0x3fd5_5555_5555_5555, 0x0010_0000_0000_0000,
    0x0000_0000_0000_0001, 0x000f_ffff_ffff_ffff, 0x7fef_ffff_ffff_ffff, 0x7ff0_0000_0000_0000,
    0x7ff8_0000_0000_1234, 0x7ff0_0000_0000_0001, 0x8000_0000_0000_0000, 0x0000_0000_0000_0000,
    0x3ff0_0000_0000_0001, 0x3ca0_0000_0000_0000, 0x4340_0000_0000_0000, 0x4340_0000_0000_0001,
    0x3fe0_0000_0000_0000, 0x43e0_0000_0000_0000, 0x43f0_0000_0000_0000, 0xc3e0_0000_0000_0000,
    0x3ff8_0000_0000_0000, 0xc004_0000_0000_0000, 0x3c00_0000_0000_0000, 0x1e00_0000_0000_0000,
    0x7e00_0000_0000_0000, 0x5fe0_0000_0000_0000, 0x2000_0000_0000_0000, 0xbff0_0000_0000_0000,
    0x4330_0000_0000_0000, 0x4320_0000_0000_0000, 0x3fb9_9999_9999_999a, 0x41df_ffff_ffc0_0000,
};
const int_values = [_]u64{
    0,                  1,                     0xffff_ffff_ffff_ffff, 0x20_0000_0000_0001,
    0x100_0001,         0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 123456789,
    0x7_ffff_ffff_ffff, 0xfff8_0000_0000_0000, 0x10_0000_0000_0000,   0xffff_ffff,
    0x8000_0000,        3,                     0x8_0000_0000_0001,    0xffff_ffff_8000_0000,
};

const sweep_rounds = 64;

/// The operands of round `r`: single precision values in the even rounds, double precision in
/// the odd ones, each lane a different edge case.
fn operands(r: usize) In {
    var in_: In = undefined;
    const k = r / 2;
    var regs: [3]u128 = .{ 0, 0, 0 };
    for (&regs, [_]usize{ 1, 3, 5 }, [_]usize{ 7, 5, 3 }, 0..) |*v, mul_, step, j| {
        if (r % 2 == 0) {
            for (0..4) |i| v.* |= @as(u128, f32_values[(k * mul_ + i * step + j) % f32_values.len]) << @intCast(32 * i);
        } else {
            for (0..2) |i| v.* |= @as(u128, f64_values[(k * mul_ + i * (step + 6) + j) % f64_values.len]) << @intCast(64 * i);
        }
    }
    in_.v1 = regs[0];
    in_.v2 = regs[1];
    in_.v0 = regs[2];
    in_.x0 = int_values[r % int_values.len];
    in_.nzcv = @as(u64, r % 16) << 28;
    return in_;
}

/// FPCR for round `r`: mostly the fast path's (round to nearest), sometimes not (the JIT's
/// guard must then take the helper).
fn fpcrOf(r: usize) u64 {
    return switch (r % 16) {
        3 => 3 << 22, // round towards zero
        7 => 1 << 25, // default NaN (the fast path still applies)
        11 => 1 << 22, // round towards plus infinity
        13 => 1 << 24, // flush to zero
        else => 0,
    };
}

/// FP and the further inlined AdvSIMD instructions, hashed with their FPSR flags, NZCV and X0.
const sweep_insns = [_][]const u8{
    "fadd s0, s1, s2",              "fadd d0, d1, d2",              "fsub s0, s1, s2",              "fsub d0, d1, d2",
    "fmul s0, s1, s2",              "fmul d0, d1, d2",              "fdiv s0, s1, s2",              "fdiv d0, d1, d2",
    "fnmul s0, s1, s2",             "fnmul d0, d1, d2",             "fsqrt s0, s1",                 "fsqrt d0, d1",
    "fmadd s0, s1, s2, s0",         "fmsub s0, s1, s2, s0",         "fnmadd s0, s1, s2, s0",        "fnmsub s0, s1, s2, s0",
    "fmadd d0, d1, d2, d0",         "fmax s0, s1, s2",              "fmin d0, d1, d2",              "fmaxnm d0, d1, d2",
    "fminnm s0, s1, s2",            "fcmp s1, s2",                  "fcmpe d1, d2",                 "fcmp d1, #0.0",
    "fcmpe s1, #0.0",               "fcsel d0, d1, d2, ne",         "fcsel s0, s1, s2, ge",         "fcvt d0, s1",
    "fcvt s0, d1",                  "scvtf s0, x0",                 "scvtf d0, x0",                 "ucvtf s0, x0",
    "ucvtf d0, x0",                 "scvtf d0, w0",                 "ucvtf s0, w0",                 "scvtf s0, w0",
    "ucvtf d0, w0",                 "fcvtzs x0, d1",                "fcvtzu x0, d1",                "fcvtzs w0, s1",
    "fcvtzu w0, s1",                "fcvtzs w0, d1",                "fcvtzu x0, s1",                "fcvtzs x0, s1",
    "fcvtzu w0, d1",                "fmov x0, d1",                  "fmov d0, x0",                  "fmov s0, w0",
    "fmov w0, s1",                  "fmov v0.d[1], x0",             "fmov x0, v1.d[1]",             "fmov d0, d1",
    "fmov s0, s1",                  "fabs s0, s1",                  "fabs d0, d1",                  "fneg s0, s1",
    "fneg d0, d1",                  "fmov s0, #1.5",                "fmov d0, #-0.125",             "fadd v0.4s, v1.4s, v2.4s",
    "fadd v0.2s, v1.2s, v2.2s",     "fadd v0.2d, v1.2d, v2.2d",     "fsub v0.4s, v1.4s, v2.4s",     "fsub v0.2d, v1.2d, v2.2d",
    "fmul v0.4s, v1.4s, v2.4s",     "fmul v0.2s, v1.2s, v2.2s",     "fmul v0.2d, v1.2d, v2.2d",     "fmulx v0.4s, v1.4s, v2.4s",
    "fdiv v0.4s, v1.4s, v2.4s",     "fdiv v0.2d, v1.2d, v2.2d",     "fsqrt v0.4s, v1.4s",           "fsqrt v0.2d, v1.2d",
    "fmla v0.4s, v1.4s, v2.4s",     "fmla v0.2s, v1.2s, v2.2s",     "fmls v0.4s, v1.4s, v2.4s",     "fmla v0.2d, v1.2d, v2.2d",
    "fmla v0.4s, v1.4s, v2.s[1]",   "fmls v0.2s, v1.2s, v2.s[3]",   "fmul v0.4s, v1.4s, v2.s[2]",   "fmul v0.2d, v1.2d, v2.d[1]",
    "scvtf v0.4s, v1.4s",           "ucvtf v0.4s, v1.4s",           "scvtf v0.2d, v1.2d",           "ucvtf v0.2d, v1.2d",
    "ucvtf v0.2s, v1.2s",           "fcvtzs v0.4s, v1.4s",          "fcvtzu v0.4s, v1.4s",          "fcvtzs v0.2d, v1.2d",
    "fcvtzu v0.2d, v1.2d",          "fabs v0.4s, v1.4s",            "fneg v0.2d, v1.2d",            "fneg v0.2s, v1.2s",
    "fcmeq v0.4s, v1.4s, v2.4s",    "fcmge v0.2d, v1.2d, v2.2d",    "fcmgt v0.4s, v1.4s, v2.4s",    "facge v0.4s, v1.4s, v2.4s",
    "facgt v0.2d, v1.2d, v2.2d",    "fcmeq v0.4s, v1.4s, #0.0",     "fcmge v0.2d, v1.2d, #0.0",     "fcmgt v0.4s, v1.4s, #0.0",
    "fcmle v0.2s, v1.2s, #0.0",     "fcmlt v0.2d, v1.2d, #0.0",     "faddp v0.4s, v1.4s, v2.4s",    "faddp v0.2d, v1.2d, v2.2d",
    "faddp v0.2s, v1.2s, v2.2s",    "fmax v0.4s, v1.4s, v2.4s",     "fmin v0.2d, v1.2d, v2.2d",     "fmaxnm v0.4s, v1.4s, v2.4s",
    "fminnm v0.2d, v1.2d, v2.2d",   "umull v0.2d, v1.2s, v2.2s",    "smull2 v0.4s, v1.8h, v2.8h",   "umull v0.8h, v1.8b, v2.8b",
    "smlal v0.2d, v1.2s, v2.2s",    "umlal2 v0.8h, v1.16b, v2.16b", "smlsl v0.4s, v1.4h, v2.4h",    "umlsl2 v0.2d, v1.4s, v2.4s",
    "uaddl v0.8h, v1.8b, v2.8b",    "saddl2 v0.4s, v1.8h, v2.8h",   "usubl v0.2d, v1.2s, v2.2s",    "ssubl2 v0.8h, v1.16b, v2.16b",
    "uaddw v0.4s, v1.4s, v2.4h",    "saddw2 v0.2d, v1.2d, v2.4s",   "usubw2 v0.8h, v1.8h, v2.16b",  "ssubw v0.4s, v1.4s, v2.4h",
    "xtn v0.8b, v1.8h",             "xtn2 v0.4s, v1.2d",            "xtn v0.4h, v1.4s",             "sxtl v0.8h, v1.8b",
    "uxtl2 v0.4s, v1.8h",           "sshll v0.2d, v1.2s, #5",       "ushll2 v0.8h, v1.16b, #7",     "mla v0.8h, v1.8h, v2.8h",
    "mls v0.4s, v1.4s, v2.4s",      "mla v0.2s, v1.2s, v2.2s",      "mla v0.16b, v1.16b, v2.16b",   "mul v0.8h, v1.8h, v2.h[5]",
    "mul v0.4s, v1.4s, v2.s[3]",    "mla v0.4h, v1.4h, v2.h[7]",    "mls v0.4s, v1.4s, v2.s[1]",    "uaba v0.16b, v1.16b, v2.16b",
    "saba v0.8h, v1.8h, v2.8h",     "uabd v0.4s, v1.4s, v2.4s",     "sabd v0.2s, v1.2s, v2.2s",     "usra v0.4s, v1.4s, #4",
    "ssra v0.16b, v1.16b, #8",      "usra v0.2d, v1.2d, #64",       "ssra v0.2d, v1.2d, #3",        "sli v0.8h, v1.8h, #13",
    "sli v0.2d, v1.2d, #0",         "sri v0.4s, v1.4s, #32",        "sri v0.16b, v1.16b, #3",       "shrn v0.8b, v1.8h, #4",
    "shrn2 v0.4s, v1.2d, #32",      "addv b0, v1.16b",              "addv h0, v1.8h",               "addv s0, v1.4s",
    "smaxv b0, v1.8b",              "umaxv h0, v1.4h",              "sminv s0, v1.4s",              "uminv b0, v1.16b",
    "addp v0.16b, v1.16b, v2.16b",  "addp v0.2d, v1.2d, v2.2d",     "addp v0.4h, v1.4h, v2.4h",     "smaxp v0.4s, v1.4s, v2.4s",
    "uminp v0.8b, v1.8b, v2.8b",    "uqadd v0.8h, v1.8h, v2.8h",    "sqadd v0.16b, v1.16b, v2.16b", "uqsub v0.8b, v1.8b, v2.8b",
    "sqsub v0.4h, v1.4h, v2.4h",    "sqadd v0.4s, v1.4s, v2.4s",    "cmeq v0.8h, v1.8h, #0",        "cmge v0.16b, v1.16b, #0",
    "cmgt v0.4s, v1.4s, #0",        "cmle v0.2d, v1.2d, #0",        "cmlt v0.8b, v1.8b, #0",        "rev16 v0.16b, v1.16b",
    "rev32 v0.8h, v1.8h",           "rev64 v0.4s, v1.4s",           "rev64 v0.8b, v1.8b",           "urhadd v0.16b, v1.16b, v2.16b",
    "urhadd v0.4h, v1.4h, v2.4h",   "uaddlp v0.8h, v1.16b",         "saddlp v0.2s, v1.4h",          "uadalp v0.4s, v1.8h",
    "sadalp v0.4h, v1.8b",          "dup v0.16b, w0",               "dup v0.2d, x0",                "dup v0.4h, w0",
    "umov w0, v1.b[5]",             "umov w0, v1.h[6]",             "mov w0, v1.s[3]",              "mov x0, v1.d[1]",
    "smov x0, v1.h[3]",             "smov w0, v1.b[9]",             "smov x0, v1.s[2]",             "mov v0.s[3], w0",
    "mov v0.b[7], w0",              "mov v0.d[1], x0",              "mov v0.d[1], v1.d[0]",         "mov v0.b[7], v1.b[13]",
    "mov v0.h[2], v1.h[6]",         "mov d0, v1.d[1]",              "mov s0, v1.s[2]",              "mov b0, v1.b[3]",
    "mov h0, v1.h[5]",              "uqsub h0, h1, h2",             "uqsub b0, b1, b2",             "uqadd s0, s1, s2",
    "uqadd d0, d1, d2",             "uqsub d0, d1, d2",             "sqadd h0, h1, h2",             "sqsub s0, s1, s2",
    "sqadd d0, d1, d2",             "sqsub d0, d1, d2",             "uqadd v0.4s, v1.4s, v2.4s",    "uqsub v0.2d, v1.2d, v2.2d",
    "uqadd v0.2d, v1.2d, v2.2d",    "sqsub v0.2s, v1.2s, v2.2s",    "sqadd v0.2d, v1.2d, v2.2d",    "sqsub v0.2d, v1.2d, v2.2d",
    "uqsub v0.4s, v1.4s, v2.4s",    "sqdmulh v0.8h, v1.8h, v2.8h",  "sqrdmulh v0.8h, v1.8h, v2.8h", "sqdmulh v0.4s, v1.4s, v2.4s",
    "sqrdmulh v0.2s, v1.2s, v2.2s", "sqdmulh h0, h1, h2",           "sqrdmulh s0, s1, s2",          "sqrdmulh v0.4h, v1.4h, v2.4h",
    "mul v0.16b, v1.16b, v2.16b",   "mul v0.8b, v1.8b, v2.8b",      "mla v0.16b, v1.16b, v2.16b",   "mls v0.8b, v1.8b, v2.8b",
    "fmsub d0, d1, d2, d0",         "fnmadd d0, d1, d2, d0",        "fnmsub d0, d2, d1, d0",        "fmls v0.2d, v1.2d, v2.2d",
    "fmla v0.2d, v1.2d, v2.d[1]",   "fmls v0.2d, v2.2d, v1.d[0]",   "frintm d0, d1",                "frinta s0, s1",
    "frintx d0, d1",                "frintn s0, s1",                "frintp d0, d1",                "frintz s0, s1",
    "frinti d0, d1",                "frintn v0.4s, v1.4s",          "frinta v0.2d, v1.2d",          "frintp v0.2s, v1.2s",
    "frintz v0.2d, v1.2d",          "frinti v0.4s, v1.4s",          "frintx v0.4s, v1.4s",          "frintm v0.2d, v1.2d",
    "frinta v0.4s, v1.4s",          "fcvtl v0.2d, v1.2s",           "fcvtl2 v0.2d, v1.4s",          "fcvtn v0.2s, v1.2d",
    "fcvtn2 v0.4s, v1.2d",          "fmaxv s0, v1.4s",              "fminv s0, v1.4s",              "fmaxnmv s0, v1.4s",
    "fminnmv s0, v1.4s",            "fabd v0.4s, v1.4s, v2.4s",     "fabd v0.2d, v1.2d, v2.2d",     "fabd d0, d1, d2",
    "fabd s0, s1, s2",              "faddp d0, v1.2d",              "faddp s0, v1.2s",              "fcmge d0, d1, d2",
    "facgt s0, s1, s2",             "fcmeq d0, d1, #0.0",           "fcmlt s0, s1, #0.0",           "scvtf d0, d1",
    "ucvtf s0, s1",                 "fcvtzs d0, d1",                "fcvtzu s0, s1",                "fmul d0, d1, v2.d[1]",
    "fmla s0, s1, v2.s[3]",         "fmls d0, d1, v2.d[0]",         "fmulx d0, d1, d2",             "fmulx s0, s1, v2.s[1]",
};

const sweep_inputs = blk: {
    @setEvalBranchQuota(100_000);
    var all: [sweep_rounds]In = undefined;
    for (&all, 0..) |*in_, r| in_.* = operands(r);
    break :blk all;
};

fn sweep(r: usize) u64 {
    const in_ = sweep_inputs[r];
    setFpcr(fpcrOf(r));
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (sweep_insns) |text| {
        const out = run(text, &in_);
        for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr, out.nzcv, out.x0 }) |v|
            h = (h ^ v) *% 0x100_0000_01b3;
    }
    return h;
}

/// Splats a single (or double) precision value to all lanes.
fn s4(v: u32) u128 {
    return @as(u128, v) * 0x0000_0001_0000_0001_0000_0001_0000_0001;
}

fn d2(v: u64) u128 {
    return @as(u128, v) << 64 | v;
}

fn bitsOf(x: anytype) std.meta.Int(.unsigned, @bitSizeOf(@TypeOf(x))) {
    return @bitCast(x);
}

/// Runs `text` often enough for the JIT to compile it (each call a new region run), then checks
/// V0's low `bits` bits (or X0) and FPSR of the last run.
fn expect(comptime text: []const u8, in_: In, comptime what: enum { v0, x0 }, comptime bits: u8, want: u128, want_fpsr: u64) void {
    var out: Out = undefined;
    for (0..64) |_| out = run(text, &in_);
    const mask: u128 = comptime if (bits == 128) std.math.maxInt(u128) else (@as(u128, 1) << bits) - 1;
    check(if (what == .v0) out.v0 & mask else @as(u128, out.x0), want);
    check(out.fpsr, want_fpsr);
}

const ixc = 0x10;
const qc = 0x800_0000;

/// The JIT's inline FP: exact and inexact results at the boundaries of what it does inline, and
/// what it leaves to the helper (overflow, underflow, NaNs, division by zero, another rounding
/// mode), with the FPSR flags.
fn fastPath() void {
    setFpcr(0);
    const one32: u32 = 0x3f80_0000;
    const z: In = .{ .v1 = 0, .v2 = 0, .v0 = 0, .x0 = 0, .nzcv = 0 };
    var in_ = z;
    // Ties: 1 + 2^-24 rounds to even (1), (1 + 2^-23) + 2^-24 rounds up; both inexact.
    in_.v1 = one32;
    in_.v2 = 0x3380_0000;
    expect("fadd s0, s1, s2", in_, .v0, 32, one32, ixc);
    in_.v1 = 0x3f80_0001;
    expect("fadd s0, s1, s2", in_, .v0, 32, 0x3f80_0002, ixc);
    // Exact sums and products raise nothing; 1/3 is inexact.
    in_.v1 = 0x3fc0_0000;
    in_.v2 = 0x4000_0000;
    expect("fmul s0, s1, s2", in_, .v0, 32, 0x4040_0000, 0);
    expect("fadd s0, s1, s2", in_, .v0, 32, 0x4060_0000, 0);
    in_.v1 = one32;
    in_.v2 = 0x4040_0000;
    expect("fdiv s0, s1, s2", in_, .v0, 32, 0x3eaa_aaab, ixc);
    in_.v1 = d2(0x3ff0_0000_0000_0000);
    in_.v2 = d2(0x4008_0000_0000_0000);
    expect("fdiv v0.2d, v1.2d, v2.2d", in_, .v0, 128, d2(bitsOf(@as(f64, 1.0 / 3.0))), ixc);
    expect("fdiv d0, d2, d1", in_, .v0, 64, 0x4008_0000_0000_0000, 0);
    // Double precision products: exact, and inexact by one bit (Dekker's error).
    in_.v1 = 0x3ff0_0000_0000_0001;
    in_.v2 = 0x3ff0_0000_0000_0001;
    expect("fmul d0, d1, d2", in_, .v0, 64, 0x3ff0_0000_0000_0002, ixc);
    in_.v2 = 0x4000_0000_0000_0000;
    expect("fmul d0, d1, d2", in_, .v0, 64, 0x4000_0000_0000_0001, 0);
    // Square roots: exact and not.
    in_.v1 = s4(0x4110_0000); // 9
    expect("fsqrt v0.4s, v1.4s", in_, .v0, 128, s4(0x4040_0000), 0);
    in_.v1 = 0x4000_0000_0000_0000; // 2
    expect("fsqrt d0, d1", in_, .v0, 64, bitsOf(@as(f64, std.math.sqrt2)), ixc);
    // Overflow and underflow (the helper).
    in_.v1 = s4(0x7100_0000); // 2^99
    in_.v2 = s4(0x7100_0000);
    expect("fmul v0.4s, v1.4s, v2.4s", in_, .v0, 128, s4(0x7f80_0000), 0x14);
    in_.v1 = 0x0e00_0000; // 2^-99
    in_.v2 = 0x0e00_0000;
    expect("fmul s0, s1, s2", in_, .v0, 32, 0, 0x18);
    // A denormal result that is exact raises nothing; one that isn't underflows.
    in_.v1 = 0x0080_0000; // the smallest normal
    in_.v2 = 0x3f00_0000; // 0.5
    expect("fmul s0, s1, s2", in_, .v0, 32, 0x0040_0000, 0);
    in_.v1 = 0x0080_0001;
    expect("fmul s0, s1, s2", in_, .v0, 32, 0x0040_0000, 0x18);
    // Rounded up to the smallest normal: tiny before rounding, so underflow (UFC) too.
    in_.v1 = 0x00ff_ffff;
    expect("fmul s0, s1, s2", in_, .v0, 32, 0x0080_0000, 0x18);
    // A NaN lane: the others are still computed, NaNs propagate; a signalling one is invalid.
    in_.v1 = 0x7fc0_1234_4000_0000_3f80_0000_3f80_0000;
    in_.v2 = s4(one32);
    expect("fadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x7fc0_1234_4040_0000_4000_0000_4000_0000, 0);
    in_.v1 = 0x7f80_0001_4000_0000_3f80_0000_3f80_0000;
    expect("fadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x7fc0_0001_4040_0000_4000_0000_4000_0000, 0x01);
    // A denormal lane in an exact sum.
    in_.v1 = 0x0000_0001_4000_0000_3f80_0000_0000_0003;
    in_.v2 = 0x0000_0001_0000_0000_0000_0000_0000_0001;
    expect("fadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x0000_0002_4000_0000_3f80_0000_0000_0004, 0);
    // Division by zero and invalid operations.
    in_.v1 = one32;
    in_.v2 = 0;
    expect("fdiv s0, s1, s2", in_, .v0, 32, 0x7f80_0000, 0x02);
    in_.v1 = 0xbf80_0000;
    expect("fsqrt s0, s1", in_, .v0, 32, 0x7fc0_0000, 0x01);
    // The single precision multiply-add near a tie (the double rounding case goes to the helper).
    in_ = z;
    in_.v1 = 0x3380_0001;
    in_.v2 = 0x3f7f_fffe;
    in_.v0 = one32;
    expect("fmadd s0, s1, s2, s0", in_, .v0, 32, bitsOf(@mulAdd(f32, @bitCast(@as(u32, 0x3380_0001)), @bitCast(@as(u32, 0x3f7f_fffe)), 1)), ixc);
    in_.v1 = s4(0x3fc0_0000);
    in_.v2 = s4(0x4000_0000);
    in_.v0 = s4(one32);
    expect("fmla v0.4s, v1.4s, v2.4s", in_, .v0, 128, s4(0x4080_0000), 0);
    // Conversions: inexact, exact, saturated.
    in_ = z;
    in_.v1 = 0xc020_0000; // -2.5
    expect("fcvtzs x0, s1", in_, .x0, 64, @as(u64, @bitCast(@as(i64, -2))), ixc);
    in_.v1 = 0x4340_0000_0000_0000; // 2^53
    expect("fcvtzu x0, d1", in_, .x0, 64, 1 << 53, 0);
    in_.v1 = 0x7e00_0000_0000_0000;
    expect("fcvtzs w0, d1", in_, .x0, 64, 0x7fff_ffff, 0x01);
    in_.x0 = 0x100_0001; // 2^24 + 1
    expect("scvtf s0, x0", in_, .v0, 32, 0x4b80_0000, ixc);
    expect("ucvtf d0, w0", in_, .v0, 64, bitsOf(@as(f64, 0x100_0001)), 0);
    in_.x0 = 0x20_0000_0000_0001; // 2^53 + 1 (beyond the inline conversion)
    expect("scvtf d0, x0", in_, .v0, 64, 0x4340_0000_0000_0000, ixc);
    in_.v1 = s4(0x0100_0001);
    expect("ucvtf v0.4s, v1.4s", in_, .v0, 128, s4(0x4b80_0000), ixc);
    in_.v1 = 0x4000_0000_0000_0000_3ff8_0000_0000_0000;
    expect("fcvt s0, d1", in_, .v0, 32, 0x3fc0_0000, 0);
    in_.v1 = 0x3fb9_9999_9999_999a;
    expect("fcvt s0, d1", in_, .v0, 32, 0x3dcc_cccd, ixc);
    // Compares: NZCV, and unordered.
    in_.v1 = 0x3ff0_0000_0000_0000;
    in_.v2 = 0x4000_0000_0000_0000;
    expect("fcmp d1, d2\n mrs x0, nzcv", in_, .x0, 64, 0x8000_0000, 0);
    in_.v2 = 0x7ff8_0000_0000_0000;
    expect("fcmpe d1, d2\n mrs x0, nzcv", in_, .x0, 64, 0x3000_0000, 0x01);
    // Another rounding mode: the helper, with its own result.
    setFpcr(1 << 22);
    in_ = z;
    in_.v1 = one32;
    in_.v2 = 0x3380_0000;
    expect("fadd s0, s1, s2", in_, .v0, 32, 0x3f80_0001, ixc);
    setFpcr(0);
    // FPSR is cumulative: an exact operation keeps the inexact flag.
    expect("fadd s0, s1, s2\n fadd s3, s2, s2", in_, .v0, 32, one32, ixc);
    // Saturation sets QC, and only then.
    in_.v1 = s4(0xffff_0001);
    in_.v2 = s4(0x0001_0001);
    expect("uqadd v0.8h, v1.8h, v2.8h", in_, .v0, 128, s4(0xffff_0002), qc);
    expect("sqadd v0.8h, v1.8h, v2.8h", in_, .v0, 128, s4(0x0000_0002), 0);
    in_.v1 = s4(0x7f7f_7f80);
    in_.v2 = s4(0x0101_7f80);
    expect("sqadd v0.8b, v1.8b, v2.8b", in_, .v0, 128, 0x7f7f_7f80_7f7f_7f80, qc);
    expect("uqsub v0.16b, v1.16b, v2.16b", in_, .v0, 128, s4(0x7e7e_0000), 0);
    expect("uqsub v0.16b, v2.16b, v1.16b", in_, .v0, 128, 0, qc);
    in_.v1 = s4(0x0001_0001);
    expect("uqsub v0.8h, v2.8h, v1.8h", in_, .v0, 128, s4(0x0100_7f7f), 0);
    // The destination one of the operands.
    expect("uqsub v1.16b, v1.16b, v2.16b\n mov v0.16b, v1.16b", in_, .v0, 128, 0, qc);
    expect("sqadd v2.8h, v1.8h, v2.8h\n mov v0.16b, v2.16b", in_, .v0, 128, s4(0x0102_7f81), 0);
    // 32 and 64-bit saturation, scalar and vector.
    in_.v1 = 0x7fff_ffff_0000_0001_ffff_ffff_8000_0000;
    in_.v2 = 0x0000_0001_0000_0001_0000_0002_ffff_ffff;
    expect("sqadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x7fff_ffff_0000_0002_0000_0001_8000_0000, qc);
    expect("uqadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x8000_0000_0000_0002_ffff_ffff_ffff_ffff, qc);
    expect("sqsub v0.2d, v1.2d, v2.2d", in_, .v0, 128, 0x7fff_fffe_0000_0000_ffff_fffc_8000_0001, 0);
    expect("uqsub v0.2d, v2.2d, v1.2d", in_, .v0, 128, 0, qc);
    expect("uqsub d0, d1, d2", in_, .v0, 128, 0xffff_fffc_8000_0001, 0);
    expect("sqadd s0, s1, s2", in_, .v0, 128, 0x8000_0000, qc);
    expect("uqadd s0, s1, s2", in_, .v0, 128, 0xffff_ffff, qc);
    in_.v1 = 0x8000_0000_0000_0000;
    in_.v2 = 1;
    expect("sqsub d0, d1, d2", in_, .v0, 128, 0x8000_0000_0000_0000, qc);
    expect("sqadd d0, d1, d2", in_, .v0, 128, 0x8000_0000_0000_0001, 0);
    in_.v2 = 0x8000_0000_0000_0000;
    expect("sqadd d0, d1, d2", in_, .v0, 128, 0x8000_0000_0000_0000, qc);
    in_.v1 = s4(0x0002_ff00);
    in_.v2 = s4(0x0003_0002);
    expect("uqsub h0, h1, h2", in_, .v0, 128, 0xfefe, 0);
    expect("uqsub h0, h2, h1", in_, .v0, 128, 0, qc);
    // The doubling multiplies: only the most negative value squared saturates.
    in_.v1 = s4(0x8000_8000);
    in_.v2 = s4(0x8000_4000);
    expect("sqdmulh v0.8h, v1.8h, v2.8h", in_, .v0, 128, s4(0x7fff_c000), qc);
    expect("sqrdmulh h0, h2, h2", in_, .v0, 128, 0x2000, 0);
    in_.v1 = 0x8000_0000_8000_0000_4000_0000_0000_0003;
    in_.v2 = 0x8000_0000_7fff_ffff_4000_0000_8000_0001;
    expect("sqdmulh v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x7fff_ffff_8000_0001_2000_0000_ffff_fffd, qc);
    expect("sqrdmulh v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x7fff_ffff_8000_0001_2000_0000_ffff_fffd, qc);
    expect("sqrdmulh s0, s1, s2", in_, .v0, 128, 0xffff_fffd, 0);
    // 8-bit multiplies keep the low byte of each product.
    in_.v1 = s4(0xff10_0302);
    in_.v2 = s4(0xff11_0507);
    expect("mul v0.16b, v1.16b, v2.16b", in_, .v0, 128, s4(0x0110_0f0e), 0);
    in_.v0 = s4(0x0101_0101);
    expect("mla v0.8b, v1.8b, v2.8b", in_, .v0, 128, 0x0211_100f_0211_100f, 0);
    // Rounding to integers: ties away from zero, the sign of a zero, FRINTX's inexact flag.
    in_ = z;
    in_.v1 = 0x8000_0000_bf00_0000_c020_0000_4020_0000; // -0, -0.5, -2.5, 2.5
    expect("frinta v0.4s, v1.4s", in_, .v0, 128, 0x8000_0000_bf80_0000_c040_0000_4040_0000, 0);
    expect("frintn v0.4s, v1.4s", in_, .v0, 128, 0x8000_0000_8000_0000_c000_0000_4000_0000, 0);
    expect("frintm v0.4s, v1.4s", in_, .v0, 128, 0x8000_0000_bf80_0000_c040_0000_4000_0000, 0);
    expect("frintx s0, s1", in_, .v0, 128, 0x4000_0000, ixc);
    in_.v1 = 0xbfd3_3333_3333_3333; // -0.3
    expect("frinta d0, d1", in_, .v0, 128, 0x8000_0000_0000_0000, 0);
    expect("frintp d0, d1", in_, .v0, 128, 0x8000_0000_0000_0000, 0);
    // Narrowing into the upper half keeps the lower one; an inexact lane raises IXC.
    in_.v0 = 0x1234_5678_9abc_def0;
    in_.v1 = 0x3fb9_9999_9999_999a_3ff8_0000_0000_0000; // 0.1, 1.5
    expect("fcvtn2 v0.4s, v1.2d", in_, .v0, 128, 0x3dcc_cccd_3fc0_0000_1234_5678_9abc_def0, ixc);
    in_.v0 = 0x3dcc_cccd_3fc0_0000_1234_5678_9abc_def0;
    expect("fcvtl2 v0.2d, v0.4s", in_, .v0, 128, 0x3fb9_9999_a000_0000_3ff8_0000_0000_0000, 0);
    // The double precision multiply-add: exact, a cancellation to a tie, inexact.
    in_ = z;
    in_.v1 = 0x3ff8_0000_0000_0000; // 1.5
    in_.v2 = 0x3ff8_0000_0000_0000;
    in_.v0 = 0xbff0_0000_0000_0000; // -1
    expect("fmadd d0, d1, d2, d0", in_, .v0, 128, 0x3ff4_0000_0000_0000, 0);
    in_.v1 = 0x3ff0_0000_0000_0001; // 1 + 2^-52
    in_.v2 = 0x3ff0_0000_0000_0001;
    expect("fmadd d0, d1, d2, d0", in_, .v0, 128, 0x3cc0_0000_0000_0000, ixc); // 2^-51 + 2^-104 ties to even
    in_.v0 = 0x3ff0_0000_0000_0000;
    expect("fmadd d0, d1, d2, d0", in_, .v0, 128, 0x4000_0000_0000_0001, ixc);

    // Chains through the helper: it reads what the inline code wrote and the inline code reads
    // what it wrote (PMUL is not inlined).
    in_ = z;
    in_.v1 = 0x3e80_0000_c040_0000_3fc0_0000_4000_0000; // 0.25, -3, 1.5, 2
    in_.v2 = 0x3d80_0000_40a0_0000_3f80_0000_4040_0000; // 1/16, 5, 1, 3
    expect("fadd v1.4s, v1.4s, v2.4s\n pmul v2.16b, v1.16b, v1.16b\n fadd v0.4s, v2.4s, v1.4s", in_, .v0, 128, 0x5400_0000_4000_0000_4020_0000_40a0_0000, ixc);
    expect("fadd v1.4s, v1.4s, v2.4s\n pmul v1.16b, v1.16b, v2.16b\n fadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x3d80_0000_40a0_0000_bf80_0000_4040_0000, ixc);
    // A rounding mode change between two additions takes effect at once, both ways.
    in_ = z;
    in_.v1 = one32;
    in_.v2 = 0x3380_0001; // 2^-24 (1 + 2^-23)
    in_.x0 = 3 << 22; // round towards zero
    expect("fadd s0, s1, s2\n msr fpcr, x0\n fadd s0, s0, s2\n msr fpcr, xzr", in_, .v0, 128, 0x3f80_0001, ixc);
    expect("msr fpcr, x0\n fadd s0, s1, s2\n msr fpcr, xzr\n fadd s0, s0, s2", in_, .v0, 128, 0x3f80_0001, ixc);
    // Flags raised before an FPSR access are in it; a write clears them.
    expect("fadd s0, s1, s2\n mrs x0, fpsr\n msr fpsr, xzr", in_, .x0, 64, ixc, 0);
    expect("fadd s0, s1, s2\n msr fpsr, xzr\n fadd s0, s1, s1", in_, .v0, 128, 0x4000_0000, 0);
    in_.v1 = 0x7fff_ffff;
    expect("sqadd s0, s1, s1\n mrs x0, fpsr\n msr fpsr, xzr", in_, .x0, 64, qc, 0);
    // A dependent chain around a loop and across a taken and a not taken branch.
    in_ = z;
    in_.v0 = 0x3ff0_0000_0000_0000_3ff0_0000_0000_0000; // 1
    in_.v1 = 0x3fb9_9999_9999_999a_3fb9_9999_9999_999a; // 0.1
    expect("mov x9, #3\n 1: fmla v0.2d, v1.2d, v1.2d\n subs x9, x9, #1\n b.ne 1b", in_, .v0, 128, 0x3ff0_7ae1_47ae_147b_3ff0_7ae1_47ae_147b, ixc);
    in_.x0 = 1;
    expect("fadd v0.2d, v0.2d, v0.2d\n cbz x0, 1f\n fadd v0.2d, v0.2d, v0.2d\n 1: fmul v0.2d, v0.2d, v0.2d", in_, .v0, 128, d2(0x4030_0000_0000_0000), 0);
    in_.x0 = 0;
    expect("fadd v0.2d, v0.2d, v0.2d\n cbz x0, 1f\n fadd v0.2d, v0.2d, v0.2d\n 1: fmul v0.2d, v0.2d, v0.2d", in_, .v0, 128, d2(0x4010_0000_0000_0000), 0);
}
