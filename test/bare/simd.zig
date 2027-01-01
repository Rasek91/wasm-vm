//! Bare-metal FP and AdvSIMD self-test, built with FP and NEON (unlike the other programs).
//!
//! As in arith.zig, every input goes through a volatile load and the expected value is computed
//! by the Zig compiler at comptime (IEEE arithmetic, round to nearest). What comptime can't
//! give, the FPCR rounding modes, flush-to-zero and the FPSR flags, is checked against fixed
//! values. The program enables FP (CPACR_EL1.FPEN), prints `simd ok <checksum>` or
//! `simd FAIL <case>...` on the PL011, and spins on `b .`. The checksum comes from a vector
//! loop over a buffer, and from FP and AdvSIMD instructions run on edge-case operands with their
//! FPSR flags (`sweep`), so the same output in every mode also compares the JIT with the
//! interpreter. `multiplyAdds` does so for the multiply-adds, which the JIT has two ways for.
//! `fastPath` checks the JIT's inline FP (and its fallbacks) against fixed values.
//! `cryptoSweep` checks the AES instructions and 64-bit PMULL (which the JIT inlines) against
//! their definitions, and sums the SHA instructions.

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
    for (0..sweep_rounds) |round| sum ^= fixedSweep(round);
    for (0..sweep_rounds) |round| sum ^= intSweep(round);
    for (0..estimate_rounds) |round| sum ^= estimates(round);
    for (0..half_rounds) |round| sum ^= halves(round);
    for (0..multiply_add_rounds) |round| sum ^= multiplyAdds(round);
    for (0..structure_rounds) |round| sum ^= structures(round);
    for (0..crypto_rounds) |round| sum ^= cryptoSweep(round);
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
    "fccmp s1, s2, #4, ne",         "fccmp d1, d2, #0, eq",         "fccmpe s1, s2, #15, ge",       "fccmpe d1, d2, #2, lt",
    "fccmp d1, d1, #8, hi",         "fccmp s2, s1, #1, al",         "frecpe v0.4s, v1.4s",          "frecpe v0.2s, v2.2s",
    "frecpe v0.2d, v1.2d",          "frecpe s0, s1",                "frecpe d0, d2",                "frsqrte v0.4s, v1.4s",
    "frsqrte v0.2s, v2.2s",         "frsqrte v0.2d, v1.2d",         "frsqrte s0, s2",               "frsqrte d0, d1",
    "frecps v0.4s, v1.4s, v2.4s",   "frecps v0.2s, v1.2s, v2.2s",   "frecps v0.2d, v1.2d, v2.2d",   "frecps s0, s1, s2",
    "frecps d0, d1, d2",            "frsqrts v0.4s, v1.4s, v2.4s",  "frsqrts v0.2s, v2.2s, v1.2s",  "frsqrts v0.2d, v1.2d, v2.2d",
    "frsqrts s0, s1, s2",           "frsqrts d0, d2, d1",           "frecps v0.4s, v1.4s, v1.4s",   "frsqrts v0.2d, v2.2d, v2.2d",
    "frecpx s0, s1",                "frecpx d0, d1",                "frecpx s0, s2",                "frecpx d0, d2",
    "fcvt h0, s1",                  "fcvt h0, d1",                  "fcvt s0, h1",                  "fcvt d0, h1",
    "fcvt s0, h2",                  "fcvt d0, h0",                  "fcvt h0, s2",                  "fcvt h0, d2",
    "fcvtl v0.4s, v1.4h",           "fcvtl2 v0.4s, v1.8h",          "fcvtl v0.4s, v2.4h",           "fcvtl2 v0.4s, v2.8h",
    "fcvtn v0.4h, v1.4s",           "fcvtn2 v0.8h, v1.4s",          "fcvtn v0.4h, v2.4s",           "fcvtn2 v0.8h, v2.4s",
    "fcvtxn v0.2s, v1.2d",          "fcvtxn2 v0.4s, v1.2d",         "fcvtxn s0, d1",                "fcvtxn s0, d2",
    "fmaxp v0.4s, v1.4s, v2.4s",    "fmaxp v0.2s, v1.2s, v2.2s",    "fmaxp v0.2d, v1.2d, v2.2d",    "fminp v0.4s, v1.4s, v2.4s",
    "fminp v0.2d, v1.2d, v2.2d",    "fmaxnmp v0.4s, v1.4s, v2.4s",  "fmaxnmp v0.2d, v1.2d, v2.2d",  "fminnmp v0.2s, v1.2s, v2.2s",
    "fminnmp v0.4s, v1.4s, v2.4s",  "fmaxp s0, v1.2s",              "fmaxp d0, v1.2d",              "fminp s0, v2.2s",
    "fminp d0, v2.2d",              "fmaxnmp s0, v1.2s",            "fmaxnmp d0, v2.2d",            "fminnmp s0, v2.2s",
    "fminnmp d0, v1.2d",            "fnmsub d0, d1, d2, d1",        "fmsub d0, d2, d2, d0",         "fnmadd d0, d1, d1, d0",
};

/// The fixed point conversions at every number of fraction bits.
const fixed_insns = blk: {
    @setEvalBranchQuota(10_000_000);
    var all: []const []const u8 = &.{};
    for ([_][]const u8{ "scvtf", "ucvtf", "fcvtzs", "fcvtzu" }) |op| {
        for (1..33) |n| all = all ++ .{
            std.fmt.comptimePrint("{s} v0.4s, v1.4s, #{d}", .{ op, n }),
            std.fmt.comptimePrint("{s} s0, s1, #{d}", .{ op, n }),
        };
        for (1..65) |n| all = all ++ .{
            std.fmt.comptimePrint("{s} v0.2d, v1.2d, #{d}", .{ op, n }),
            std.fmt.comptimePrint("{s} d0, d1, #{d}", .{ op, n }),
        };
    }
    for (1..33) |n| all = all ++ .{
        std.fmt.comptimePrint("scvtf s0, w0, #{d}", .{n}),       std.fmt.comptimePrint("ucvtf d0, w0, #{d}", .{n}),
        std.fmt.comptimePrint("fcvtzs w0, s1, #{d}", .{n}),      std.fmt.comptimePrint("fcvtzu w0, d1, #{d}", .{n}),
        std.fmt.comptimePrint("ucvtf v0.2s, v1.2s, #{d}", .{n}), std.fmt.comptimePrint("fcvtzs v0.2s, v1.2s, #{d}", .{n}),
    };
    for (1..65) |n| all = all ++ .{
        std.fmt.comptimePrint("scvtf d0, x0, #{d}", .{n}),  std.fmt.comptimePrint("ucvtf s0, x0, #{d}", .{n}),
        std.fmt.comptimePrint("fcvtzs x0, d1, #{d}", .{n}), std.fmt.comptimePrint("fcvtzu x0, s1, #{d}", .{n}),
    };
    all = all ++ .{
        "fcvtn v0.4h, v1.4s", "fcvtn2 v0.8h, v1.4s", "fcvtl v0.4s, v1.4h", "fcvtl2 v0.4s, v1.8h", "fcvt h0, s1",
        "fcvt h0, d1",        "fcvt s0, h1",         "fcvt d0, h1",        "fcvtxn v0.2s, v1.2d", "fcvtxn2 v0.4s, v1.2d",
        "fcvtxn s0, d1",      "scvtf v0.4s, v1.4s",  "ucvtf v0.2d, v1.2d", "fcvtzs v0.2d, v1.2d", "fcvtzu v0.4s, v1.4s",
    };
    break :blk all;
};

/// Integer AdvSIMD instructions whose second operand is a shift (by register) or a multiplier.
const int_insns = [_][]const u8{
    "ushl v0.16b, v1.16b, v2.16b", "sshl v0.16b, v1.16b, v2.16b",  "ushl v0.8b, v1.8b, v2.8b",    "sshl v0.8b, v1.8b, v2.8b",
    "ushl v0.8h, v1.8h, v2.8h",    "sshl v0.8h, v1.8h, v2.8h",     "ushl v0.4h, v1.4h, v2.4h",    "sshl v0.4h, v1.4h, v2.4h",
    "ushl v0.4s, v1.4s, v2.4s",    "sshl v0.4s, v1.4s, v2.4s",     "ushl v0.2s, v1.2s, v2.2s",    "sshl v0.2s, v1.2s, v2.2s",
    "ushl v0.2d, v1.2d, v2.2d",    "sshl v0.2d, v1.2d, v2.2d",     "ushl d0, d1, d2",             "sshl d0, d1, d2",
    "ushl v0.16b, v2.16b, v1.16b", "sshl v0.4s, v2.4s, v1.4s",     "pmul v0.16b, v1.16b, v2.16b", "pmul v0.8b, v1.8b, v2.8b",
    "pmull v0.8h, v1.8b, v2.8b",   "pmull2 v0.8h, v1.16b, v2.16b", "pmul v0.16b, v1.16b, v1.16b", "pmull v0.8h, v2.8b, v2.8b",
    "smull v0.4s, v1.4h, v2.h[0]", "smull2 v0.4s, v1.8h, v2.h[7]", "umull v0.4s, v1.4h, v2.h[3]", "umull2 v0.4s, v1.8h, v2.h[4]",
    "smull v0.2d, v1.2s, v2.s[1]", "smull2 v0.2d, v1.4s, v2.s[3]", "umull v0.2d, v1.2s, v2.s[0]", "umull2 v0.2d, v1.4s, v2.s[2]",
    "smlal v0.4s, v1.4h, v2.h[5]", "smlal2 v0.4s, v1.8h, v2.h[1]", "umlal v0.4s, v1.4h, v2.h[6]", "umlal2 v0.4s, v1.8h, v2.h[2]",
    "smlal v0.2d, v1.2s, v2.s[2]", "smlal2 v0.2d, v1.4s, v2.s[0]", "umlal v0.2d, v1.2s, v2.s[3]", "umlal2 v0.2d, v1.4s, v2.s[1]",
    "smlsl v0.4s, v1.4h, v2.h[7]", "smlsl2 v0.4s, v1.8h, v2.h[0]", "umlsl v0.4s, v1.4h, v2.h[4]", "umlsl2 v0.4s, v1.8h, v2.h[3]",
    "smlsl v0.2d, v1.2s, v2.s[3]", "smlsl2 v0.2d, v1.4s, v2.s[1]", "umlsl v0.2d, v1.2s, v2.s[0]", "umlsl2 v0.2d, v1.4s, v2.s[2]",
    "umlal v0.4s, v2.4h, v1.h[1]", "smull v0.4s, v2.4h, v2.h[2]",  "sqshl v0.4s, v1.4s, v2.4s",   "uqshl v0.16b, v1.16b, v2.16b",
};

/// Shift amounts at and around the lane widths, both ways.
const shift_bytes = [_]u8{ 0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 0xff, 0xf9, 0xf8, 0xf7, 0xf0, 0xe1, 0xe0, 0xdf, 0xc1, 0xc0, 0xbf, 0x80, 0x81 };

/// The integer operands of round `r`: V1 and V0 pseudo-random (with lanes at the extremes in
/// some rounds), V2 shift amounts in the even rounds, pseudo-random in the odd ones.
fn intOperands(r: usize) In {
    var x: u64 = 0x9e37_79b9_7f4a_7c15 *% (r + 1);
    const next = struct {
        fn f(state: *u64) u128 {
            var v: u128 = 0;
            for (0..2) |_| {
                state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
                v = v << 64 | (state.* ^ state.* >> 29);
            }
            return v;
        }
    }.f;
    var in_: In = .{ .v1 = next(&x), .v2 = next(&x), .v0 = next(&x), .x0 = 0, .nzcv = 0 };
    if (r % 4 == 2) in_.v1 = 0x8000_0000_0000_0000_7fff_ffff_ffff_ffff;
    if (r % 8 == 3) in_.v1 = 0x8000_7fff_ffff_0001_8000_0000_ffff_ffff;
    if (r % 2 == 0) {
        var v: u128 = 0;
        for (0..16) |i| v |= @as(u128, shift_bytes[(r / 2 * 5 + i) % shift_bytes.len]) << @intCast(8 * i);
        in_.v2 = v;
    }
    return in_;
}

const int_inputs = blk: {
    @setEvalBranchQuota(100_000);
    var all: [sweep_rounds]In = undefined;
    for (&all, 0..) |*in_, r| in_.* = intOperands(r);
    break :blk all;
};

/// Integers for the conversions to floating point: exact and not in single precision, at the
/// edges of what the JIT converts inline in double precision (2^51, 2^52), and beyond.
const fixed_ints32 = [_]u32{ 1, 0xffff_ffff, 0x7f_ffff, 0x100_0000, 0x100_0001, 0xff00_0000, 0x7fff_ffff, 0x8000_0000, 12345, 0xffff_cfc7, 0x10_0000, 3 };
const fixed_ints64 = [_]u64{ 1, 0x7_ffff_ffff_ffff, 0xf_ffff_ffff_ffff, 123456789, 0x3_1234_5678_9abc, 0xffff_ffff, 0x1_0000_0001, 0, 0xffff_ffff_ffff_ffff, 0xfff8_0000_0000_0000, 0x10_0000_0000_0000, 0x8000_0000_0000_0000 };
/// Values inside the ranges of half precision and of the fixed point conversions (the first
/// `fixed_in_range`), and around their edges.
const fixed_f32 = [_]u32{ 0x3fc0_0000, 0xc050_0000, 0x447a_0800, 0x38d1_b717, 0x477f_e000, 0x3880_0000, 0x3eaa_aaab, 0xbf00_0000, 0x4640_e6b7, 0x477f_efff, 0x4788_b800, 0x4980_0004, 0x387f_ffff, 0x477f_f000, 0x4f00_0000, 0xcf00_0000 };
const fixed_f64 = [_]u64{ 0x3ff8_0000_0000_0000, 0xc00a_0000_0000_0000, 0x408f_4100_0000_0000, 0x3f1a_36e2_eb1c_432d, 0x40ef_fc00_0000_0000, 0x3f10_0000_0000_0000, 0x3fd5_5555_5555_5555, 0xbfe0_0000_0000_0000, 0x40c8_1cd6_c8b4_3958, 0x40ef_fdff_ffff_ffff, 0x40f1_1700_0000_0000, 0x43df_ffff_ffff_ffff, 0x43e0_0000_0000_0000, 0xc3e0_0000_0000_0000, 0x41df_ffff_ffc0_0000, 0x3ff0_0000_0000_0001 };
const fixed_in_range = 10;

/// The fixed point and half precision sweep's operands, by round modulo 4: those of `sweep`,
/// moderate floating point values (single precision lanes in the even rounds of this kind,
/// double precision in the odd ones), 32-bit integers, 64-bit integers.
const fixed_inputs = blk: {
    @setEvalBranchQuota(100_000);
    var all: [sweep_rounds]In = sweep_inputs;
    for (&all, 0..) |*in_, r| {
        const k = r / 4;
        var v: u128 = 0;
        switch (r % 4) {
            0 => continue,
            // All lanes in range in every other round of this kind.
            1 => if (k % 2 == 0) {
                const n = if (k % 4 == 0) fixed_f32.len else fixed_in_range;
                for (0..4) |i| v |= @as(u128, fixed_f32[(k * 3 + i * 5) % n]) << @intCast(32 * i);
            } else {
                const n = if (k % 4 == 1) fixed_f64.len else fixed_in_range;
                for (0..2) |i| v |= @as(u128, fixed_f64[(k * 3 + i * 7) % n]) << @intCast(64 * i);
            },
            2 => for (0..4) |i| {
                v |= @as(u128, fixed_ints32[(k + i * 5) % fixed_ints32.len]) << @intCast(32 * i);
            },
            else => for (0..2) |i| {
                // The last third of the list beyond 2^51 in every other round only.
                const n = if (k % 2 == 0) fixed_ints64.len else 8;
                v |= @as(u128, fixed_ints64[(k + i * 5) % n]) << @intCast(64 * i);
            },
        }
        in_.v1 = v;
        in_.x0 = @truncate(v >> (64 * (k % 2)));
    }
    break :blk all;
};

fn fixedSweep(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    const in_ = fixed_inputs[r];
    setFpcr(fpcrOf(r));
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (fixed_insns) |text| {
        const out = run(text, &in_);
        for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr, out.x0 }) |v|
            h = (h ^ v) *% 0x100_0000_01b3;
    }
    return h;
}

fn intSweep(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    const in_ = int_inputs[r];
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (int_insns) |text| {
        const out = run(text, &in_);
        for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr }) |v|
            h = (h ^ v) *% 0x100_0000_01b3;
    }
    return h;
}

const estimate_rounds = 512 + 64;

/// The reciprocal (square root) estimates: in the first 512 rounds, each of their 512 table
/// indexes (the top fraction bits and the exponent's parity) at both signs, at exponents near
/// the ends of the range and in the middle, round to nearest; then at the ends of the range
/// (the helper's, mostly) in the FPCR modes of `fpcrOf`.
fn estimates(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    const edge = r >= 512;
    // Exponent >> 1.
    const exp32: []const u32 = if (edge) &.{ 0, 1, 2, 125, 126, 127 } else &.{ 1, 2, 30, 62, 63, 64, 100, 124, 125 };
    const exp64: []const u64 = if (edge) &.{ 0, 1, 2, 1021, 1022, 1023 } else &.{ 1, 2, 300, 510, 511, 512, 700, 1020, 1021 };
    var singles: [4]u32 = undefined;
    for (&singles, 0..) |*lane, i| {
        const j: u32 = @intCast((r * 4 + i) & 0x3ff); // the index and the sign
        const e = exp32[(r * 3 + i) % exp32.len];
        lane.* = (j >> 9) << 31 | e << 24 | (j & 0x1ff) << 15 | (@as(u32, @truncate(r *% 0x2f1b)) & 0x7fff);
    }
    var doubles: [2]u64 = undefined;
    for (&doubles, 0..) |*lane, i| {
        const j: u64 = (r * 2 + i) & 0x3ff; // the index and the sign
        const e = exp64[(r * 7 + i) % exp64.len];
        lane.* = (j >> 9) << 63 | e << 53 | (j & 0x1ff) << 44 | ((r *% 0x9e37_79b9_7f4a) & 0xfff_ffff_ffff);
    }
    const in_: In = .{ .v1 = @bitCast(singles), .v2 = @bitCast(doubles), .v0 = 0, .x0 = 0, .nzcv = 0 };
    setFpcr(if (edge) fpcrOf(r) else 0);
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (.{ "frecpe v0.4s, v1.4s", "frsqrte v0.4s, v1.4s", "frecpe v0.2d, v2.2d", "frsqrte v0.2d, v2.2d", "frecpe s0, s1", "frsqrte d0, d2", "frecpx s0, s1", "frecpx d0, d2" }) |text| {
        const out = run(text, &in_);
        for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr }) |v|
            h = (h ^ v) *% 0x100_0000_01b3;
    }
    return h;
}

const half_rounds = 8192;

/// The half precision conversions inside the range the JIT converts inline: every half
/// precision value to single precision (8 a round), and single and double precision values of
/// every exponent of the half precision range with ties and their neighbours at the rounding
/// position (and at single precision's, for FCVTXN), to half precision.
fn halves(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    var hs: [8]u16 = undefined;
    for (&hs, 0..) |*h, i| h.* = @intCast(r * 8 + i);
    const low13 = [_]u32{ 0, 0x1000, 0x0fff, 0x1001, 0x1fff, 0x0001, 0x0800, 0x17a5 };
    var singles: [4]u32 = undefined;
    for (&singles, 0..) |*lane, i| {
        const j = r * 4 + i;
        const e: u32 = @intCast(113 + j % 30);
        const top: u32 = @intCast((j / 30 * 7 + i * 3) & 0x3ff);
        lane.* = @as(u32, @intCast(j >> 12 & 1)) << 31 | e << 23 | top << 13 | low13[(j / 7) % low13.len];
    }
    const low42 = [_]u64{ 0, 1 << 41, (1 << 41) - 1, (1 << 41) + 1, (1 << 42) - 1, 1 << 28, 3 << 28, 0x155_5555_5555 };
    var doubles: [2]u64 = undefined;
    for (&doubles, 0..) |*lane, i| {
        const j = r * 2 + i;
        const e: u64 = 1023 - 14 + j % 30;
        lane.* = @as(u64, j >> 11 & 1) << 63 | e << 52 | ((j * 0x2f) & 0x3ff) << 42 | (low42[(j / 5) % low42.len] ^ ((j *% 0x9e37_79b9) & 0xff_ffff));
    }
    const in_: In = .{ .v1 = @bitCast(hs), .v2 = @bitCast(singles), .v0 = @bitCast(doubles), .x0 = 0, .nzcv = 0 };
    setFpcr(0);
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (.{ "fcvtl v0.4s, v1.4h", "fcvtl2 v0.4s, v1.8h", "fcvt d0, h1", "fcvtn2 v0.8h, v2.4s", "fcvt h0, s2", "fcvt h0, d0", "fcvtxn2 v0.4s, v0.2d" }) |text| {
        const out = run(text, &in_);
        for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr }) |v|
            h = (h ^ v) *% 0x100_0000_01b3;
    }
    return h;
}

const structure_rounds = 16;

/// Structure loads and stores (one register's lane, replicated, interleaved), with their
/// post-indexed forms: V0-V3 and a 64-byte buffer (X1 points to it, X2 is 16) before and after.
const structure_insns = [_][]const u8{
    "ld1 {v0.b}[15], [x1]",                           "ld1 {v0.h}[3], [x1]",                    "ld1 {v0.s}[1], [x1]",                     "ld1 {v0.d}[1], [x1]",
    "ld1 {v1.s}[2], [x1], #4",                        "ld1 {v2.h}[0], [x1], x2",                "st1 {v0.b}[9], [x1]",                     "st1 {v0.h}[7], [x1]",
    "st1 {v0.s}[3], [x1]",                            "st1 {v0.d}[0], [x1]",                    "st1 {v3.d}[1], [x1], #8",                 "st1 {v1.s}[0], [x1], x2",
    "ld1r {v0.16b}, [x1]",                            "ld1r {v0.8b}, [x1]",                     "ld1r {v0.4h}, [x1]",                      "ld1r {v0.4s}, [x1]",
    "ld1r {v0.2s}, [x1]",                             "ld1r {v0.2d}, [x1]",                     "ld1r {v0.1d}, [x1]",                      "ld1r {v1.8h}, [x1], #2",
    "ld2r {v0.4s, v1.4s}, [x1]",                      "ld3r {v0.8b, v1.8b, v2.8b}, [x1]",       "ld4r {v0.2d, v1.2d, v2.2d, v3.2d}, [x1]", "ld2 {v0.s, v1.s}[1], [x1]",
    "ld3 {v1.h, v2.h, v3.h}[7], [x1]",                "ld4 {v0.b, v1.b, v2.b, v3.b}[11], [x1]", "st2 {v0.d, v1.d}[1], [x1]",               "st3 {v0.s, v1.s, v2.s}[2], [x1]",
    "st4 {v0.h, v1.h, v2.h, v3.h}[5], [x1]",          "ld1 {v0.16b}, [x1]",                     "ld1 {v0.8b}, [x1]",                       "ld1 {v0.4s, v1.4s}, [x1]",
    "ld1 {v0.2d, v1.2d, v2.2d, v3.2d}, [x1]",         "st1 {v0.8h}, [x1]",                      "st1 {v0.2s, v1.2s, v2.2s}, [x1]",         "ld1 {v0.4s}, [x1], #16",
    "st1 {v0.16b, v1.16b}, [x1], x2",                 "ld2 {v0.16b, v1.16b}, [x1]",             "ld2 {v0.8b, v1.8b}, [x1]",                "ld2 {v0.8h, v1.8h}, [x1]",
    "ld2 {v0.4h, v1.4h}, [x1]",                       "ld2 {v0.4s, v1.4s}, [x1]",               "ld2 {v0.2s, v1.2s}, [x1]",                "ld2 {v0.2d, v1.2d}, [x1]",
    "ld3 {v0.16b, v1.16b, v2.16b}, [x1]",             "ld3 {v0.8b, v1.8b, v2.8b}, [x1]",        "ld3 {v0.8h, v1.8h, v2.8h}, [x1]",         "ld3 {v0.4h, v1.4h, v2.4h}, [x1]",
    "ld3 {v0.4s, v1.4s, v2.4s}, [x1]",                "ld3 {v0.2s, v1.2s, v2.2s}, [x1]",        "ld3 {v0.2d, v1.2d, v2.2d}, [x1]",         "ld4 {v0.16b, v1.16b, v2.16b, v3.16b}, [x1]",
    "ld4 {v0.8b, v1.8b, v2.8b, v3.8b}, [x1]",         "ld4 {v0.8h, v1.8h, v2.8h, v3.8h}, [x1]", "ld4 {v0.4h, v1.4h, v2.4h, v3.4h}, [x1]",  "ld4 {v0.4s, v1.4s, v2.4s, v3.4s}, [x1]",
    "ld4 {v0.2s, v1.2s, v2.2s, v3.2s}, [x1]",         "ld4 {v0.2d, v1.2d, v2.2d, v3.2d}, [x1]", "st2 {v0.16b, v1.16b}, [x1]",              "st2 {v0.8b, v1.8b}, [x1]",
    "st2 {v0.8h, v1.8h}, [x1]",                       "st2 {v0.4h, v1.4h}, [x1]",               "st2 {v0.4s, v1.4s}, [x1]",                "st2 {v0.2s, v1.2s}, [x1]",
    "st2 {v0.2d, v1.2d}, [x1]",                       "st3 {v0.16b, v1.16b, v2.16b}, [x1]",     "st3 {v0.8b, v1.8b, v2.8b}, [x1]",         "st3 {v0.8h, v1.8h, v2.8h}, [x1]",
    "st3 {v0.4h, v1.4h, v2.4h}, [x1]",                "st3 {v0.4s, v1.4s, v2.4s}, [x1]",        "st3 {v0.2s, v1.2s, v2.2s}, [x1]",         "st3 {v0.2d, v1.2d, v2.2d}, [x1]",
    "st4 {v0.16b, v1.16b, v2.16b, v3.16b}, [x1]",     "st4 {v0.8b, v1.8b, v2.8b, v3.8b}, [x1]", "st4 {v0.8h, v1.8h, v2.8h, v3.8h}, [x1]",  "st4 {v0.4h, v1.4h, v2.4h, v3.4h}, [x1]",
    "st4 {v0.4s, v1.4s, v2.4s, v3.4s}, [x1]",         "st4 {v0.2s, v1.2s, v2.2s, v3.2s}, [x1]", "st4 {v0.2d, v1.2d, v2.2d, v3.2d}, [x1]",  "ld4 {v0.4s, v1.4s, v2.4s, v3.4s}, [x1], #64",
    "st4 {v0.16b, v1.16b, v2.16b, v3.16b}, [x1], x2", "ld2 {v2.8h, v3.8h}, [x1], #32",          "ld3 {v1.4s, v2.4s, v3.4s}, [x1], x2",     "st2 {v2.4s, v3.4s}, [x1], #32",
    "st3 {v1.8b, v2.8b, v3.8b}, [x1], #24",
};

fn structures(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    var x: u64 = 0x2545_f491_4f6c_dd1d +% r;
    var regs: [4]u128 align(16) = undefined;
    var mem: [64]u8 align(16) = undefined;
    for (&regs) |*v| {
        x = x *% 6364136223846793005 +% 1442695040888963407;
        v.* = @as(u128, x) << 64 | (x *% 0x9e37_79b9);
    }
    for (&mem, 0..) |*b, i| b.* = @truncate((i * 37 + r * 11) ^ (x >> @intCast(i % 56)));
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (structure_insns) |text| {
        var m = mem;
        var out: [4]u128 align(16) = undefined;
        var end: u64 = undefined;
        asm volatile (
            \\ ldp q0, q1, [%[regs]]
            \\ ldp q2, q3, [%[regs], #32]
            \\ mov x1, %[mem]
            \\ mov x2, #16
            \\
        ++ text ++
            \\
            \\ stp q0, q1, [%[out]]
            \\ stp q2, q3, [%[out], #32]
            \\ sub %[end], x1, %[mem]
            : [end] "=r" (end),
            : [regs] "r" (&regs),
              [mem] "r" (&m),
              [out] "r" (&out),
            : .{ .v0 = true, .v1 = true, .v2 = true, .v3 = true, .x1 = true, .x2 = true, .memory = true });
        for (out) |v| {
            h = (h ^ @as(u64, @truncate(v))) *% 0x100_0000_01b3;
            h = (h ^ @as(u64, @truncate(v >> 64))) *% 0x100_0000_01b3;
        }
        for (std.mem.bytesAsSlice(u64, &m)) |v| h = (h ^ v) *% 0x100_0000_01b3;
        h = (h ^ end) *% 0x100_0000_01b3;
    }
    return h;
}

const multiply_add_rounds = 1536;

/// The multiply-adds where one rounding differs from two, and at the ends of the ranges that the
/// JIT does inline, with IXC clear before and set: then it doesn't ask whether the result is
/// exact (jit/emit_fp.zig `mulAddFused`).
fn multiplyAdds(r: usize) u64 {
    @setEvalBranchQuota(100_000);
    var in_: In = undefined;
    in_.nzcv = 0;
    in_.v1 = factors(f64, r, 1);
    in_.v2 = factors(f64, r, 2);
    in_.v0 = addends(f64, r, in_.v1, in_.v2);
    setFpcr(0);
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    const forms64 = .{ "fmadd d0, d1, d2, d0", "fnmsub d0, d1, d2, d0", "fmla v0.2d, v1.2d, v2.2d", "fmls v0.2d, v1.2d, v2.2d", "frsqrts v0.2d, v1.2d, v2.2d", "frecps d0, d1, d2" };
    const forms32 = .{ "fmadd s0, s1, s2, s0", "fnmsub s0, s1, s2, s0", "fmla v0.4s, v1.4s, v2.4s", "fmls v0.2s, v1.2s, v2.2s", "frsqrts s0, s1, s2", "frecps v0.4s, v1.4s, v2.4s" };
    inline for (.{ forms64, forms32 }, 0..) |forms, single| {
        if (single == 1) {
            in_.v1 = factors(f32, r, 1);
            in_.v2 = factors(f32, r, 2);
            in_.v0 = addends(f32, r, in_.v1, in_.v2);
        }
        inline for (forms) |text| for ([_]u64{ 0, ixc }) |fpsr| {
            in_.x0 = fpsr;
            const out = run("msr fpsr, x0\n" ++ text, &in_);
            for ([_]u64{ @truncate(out.v0), @truncate(out.v0 >> 64), out.fpsr }) |v|
                h = (h ^ v) *% 0x100_0000_01b3;
        };
    }
    return h;
}

/// The lanes of factor `which` (1 or 2) for round `r` of `multiplyAdds`: of random bits, near 1,
/// small integers, near a power of two whose products are where the JIT's ranges end, or zeros.
fn factors(comptime T: type, r: usize, which: u64) u128 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const fraction = std.math.floatMantissaBits(T);
    const bias = std.math.floatExponentMax(T);
    const ends = if (T == f64) [_]i32{ -511, -450, 500, 511, -537, -400 } else [_]i32{ -62, -50, 62, 63, -74, -40 };
    var lanes: [128 / @bitSizeOf(T)]T = undefined;
    for (&lanes, 0..) |*lane, i| {
        const x = mix(r * 8 + i * 2 + which);
        const sign = @as(U, @truncate(x >> 57 & 1)) << @bitSizeOf(T) - 1;
        const bits = @as(U, @truncate(x)) & (1 << fraction) - 1;
        const exponent: i32 = switch (r % 8) {
            6 => ends[r / 8 % ends.len],
            else => @as(i32, @intCast(x >> 58 & 7)) - 4,
        };
        lane.* = @bitCast(sign | @as(U, @intCast(exponent + bias)) << fraction | bits);
        if (r % 8 == 5) lane.* = @floatFromInt(@as(i32, @intCast(x >> 54)) - 512);
        if (r % 8 == 7 and (r / 8 + i + which) % 3 == 0) lane.* = if (x >> 63 == 0) 0.0 else -0.0;
    }
    return @bitCast(lanes);
}

/// The addends: the rounded product negated (which leaves its error), that and a few ulps, one
/// far smaller than the product or far larger, a small integer, or one of any exponent.
fn addends(comptime T: type, r: usize, v1: u128, v2: u128) u128 {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const n = 128 / @bitSizeOf(T);
    const a: [n]T = @bitCast(v1);
    const b: [n]T = @bitCast(v2);
    var lanes: [n]T = undefined;
    for (&lanes, a, b, 0..) |*lane, x, y, i| {
        const m = mix(r * 8 + i * 2);
        const product = -(x * y);
        lane.* = switch (r % 8) {
            0, 6 => product,
            1 => @bitCast(@as(U, @bitCast(product)) +% @as(U, @truncate(m >> 61))),
            2 => product * (if (T == f64) 0x1p-60 else 0x1p-30),
            3 => product * (if (T == f64) 0x1.8p52 else 0x1.8p23),
            4 => @bitCast(@as(U, @truncate(m))),
            5 => @floatFromInt(@as(i32, @intCast(m >> 48)) - 32768),
            else => if (m >> 62 == 0) 0 else if (m >> 62 == 1) @bitCast(@as(U, @truncate(m >> 40))) else 1.5,
        };
    }
    return @bitCast(lanes);
}

/// Random bits for `i`.
fn mix(i: u64) u64 {
    var x = (i +% 1) *% 0x9e37_79b9_7f4a_7c15;
    x = (x ^ x >> 30) *% 0xbf58_476d_1ce4_e5b9;
    x = (x ^ x >> 27) *% 0x94d0_49bb_1331_11eb;
    return x ^ x >> 31;
}

const sweep_inputs = blk: {
    @setEvalBranchQuota(100_000);
    var all: [sweep_rounds]In = undefined;
    for (&all, 0..) |*in_, r| in_.* = operands(r);
    break :blk all;
};

fn sweep(r: usize) u64 {
    @setEvalBranchQuota(100_000);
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

    // The estimates (the Arm ARM's tables) and their Newton-Raphson steps.
    in_ = z;
    in_.v1 = 0x4080_0000_c040_0000_4000_0000_3f80_0000; // 4, -3, 2, 1
    expect("frecpe v0.4s, v1.4s", in_, .v0, 128, 0x3e7f_8000_beaa_8000_3eff_8000_3f7f_8000, 0);
    in_.v1 = 0x4080_0000_4040_0000_4000_0000_3f80_0000; // 4, 3, 2, 1
    expect("frsqrte v0.4s, v1.4s", in_, .v0, 128, 0x3eff_8000_3f13_8000_3f34_8000_3f7f_8000, 0);
    in_.v1 = d2(0x4000_0000_0000_0000); // 2
    expect("frecpe d0, d1", in_, .v0, 64, 0x3fdf_f000_0000_0000, 0);
    expect("frsqrte v0.2d, v1.2d", in_, .v0, 128, d2(0x3fe6_9000_0000_0000), 0);
    in_.v1 = s4(0x3fc0_0000); // 1.5
    in_.v2 = s4(0x3f00_0000); // 0.5
    expect("frecps v0.4s, v1.4s, v2.4s", in_, .v0, 128, s4(0x3fa0_0000), 0); // 2 - 0.75
    expect("frsqrts s0, s1, s2", in_, .v0, 32, 0x3f90_0000, 0); // (3 - 0.75) / 2
    in_.v1 = d2(0x7ff0_0000_0000_0000); // infinity * 0: 2 (and 1.5), exactly
    in_.v2 = 0;
    expect("frecps v0.2d, v1.2d, v2.2d", in_, .v0, 128, d2(0x4000_0000_0000_0000), 0);
    expect("frsqrts d0, d1, d2", in_, .v0, 64, 0x3ff8_0000_0000_0000, 0);
    in_.v1 = 0x4123_4567; // 10.2: 2^-2 (the exponent inverted)
    expect("frecpx s0, s1", in_, .v0, 32, 0x3e80_0000, 0);
    // Half precision: 1/3 is inexact, 1 and 65504 (the largest) are not.
    in_.v1 = 0x477f_e000_3f80_0000_3eaa_aaab; // 65504, 1, 1/3
    expect("fcvtn v0.4h, v1.4s", in_, .v0, 64, 0x0000_7bff_3c00_3555, ixc);
    in_.v1 = 0x7bff_3c00_3555;
    expect("fcvtl v0.4s, v1.4h", in_, .v0, 128, 0x0000_0000_477f_e000_3f80_0000_3eaa_a000, 0);
    expect("fcvt d0, h1", in_, .v0, 64, 0x3fd5_5400_0000_0000, 0);
    // To odd: 1/3 in single precision ends in 1 (round to nearest would end in 1011).
    in_.v1 = 0x3fd5_5555_5555_5555;
    expect("fcvtxn s0, d1", in_, .v0, 32, 0x3eaa_aaab, ixc);
    in_.v1 = 0x3fd5_5555_4000_0000; // exact in single precision
    expect("fcvtxn s0, d1", in_, .v0, 32, 0x3eaa_aaaa, 0);
    // Fixed point: 1.5 at 16 fraction bits; 0x18000 back.
    in_.v1 = s4(0x3fc0_0000);
    expect("fcvtzs v0.4s, v1.4s, #16", in_, .v0, 128, s4(0x0001_8000), 0);
    in_.x0 = 0x18000;
    expect("ucvtf d0, x0, #16", in_, .v0, 64, 0x3ff8_0000_0000_0000, 0);
    // FCCMP: the comparison if the condition holds, else the immediate; infinity compares.
    in_ = z;
    in_.v1 = 0x3ff0_0000_0000_0000;
    in_.v2 = 0x7ff0_0000_0000_0000;
    {
        var o: Out = undefined;
        for (0..64) |_| o = run("fccmp d1, d2, #3, eq", &.{ .v1 = in_.v1, .v2 = in_.v2, .v0 = 0, .x0 = 0, .nzcv = 0x4000_0000 });
        check(o.nzcv, 0x8000_0000); // less than
        for (0..64) |_| o = run("fccmp d1, d2, #3, eq", &.{ .v1 = in_.v1, .v2 = in_.v2, .v0 = 0, .x0 = 0, .nzcv = 0 });
        check(o.nzcv, 0x3000_0000);
        for (0..64) |_| o = run("fccmp d2, d2, #0, al", &.{ .v1 = in_.v1, .v2 = in_.v2, .v0 = 0, .x0 = 0, .nzcv = 0 });
        check(o.nzcv, 0x6000_0000); // equal
    }
    // The double precision multiply-add with an exact zero result or a zero product.
    in_ = z;
    in_.v1 = 0x3fe8_0000_0000_0000; // 0.75
    in_.v2 = 0x3fe0_0000_0000_0000; // 0.5
    in_.v0 = 0x3fd8_0000_0000_0000; // 0.375
    expect("fnmsub d0, d1, d2, d0", in_, .v0, 128, 0, 0);
    expect("fmsub d0, d1, d2, d0", in_, .v0, 128, 0, 0);
    in_.v0 = 0xbfd8_0000_0000_0000;
    expect("fnmadd d0, d1, d2, d0", in_, .v0, 128, 0, 0);
    in_.v1 = 0x8000_0000_0000_0000; // -0 * 0.5 + -0.375, and + -0
    expect("fmadd d0, d1, d2, d0", in_, .v0, 128, 0xbfd8_0000_0000_0000, 0);
    in_.v0 = 0x8000_0000_0000_0000;
    expect("fmadd d0, d1, d2, d0", in_, .v0, 128, 0x8000_0000_0000_0000, 0);
    expect("fmsub d0, d1, d2, d0", in_, .v0, 128, 0, 0);

    // Chains through the helper: it reads what the inline code wrote and the inline code reads
    // what it wrote (SQSHL is not inlined).
    in_ = z;
    in_.v1 = 0x3e80_0000_c040_0000_3fc0_0000_4000_0000; // 0.25, -3, 1.5, 2
    in_.v2 = 0x3d80_0000_40a0_0000_3f80_0000_4040_0000; // 1/16, 5, 1, 3
    expect("fadd v1.4s, v1.4s, v2.4s\n sqshl v2.4s, v1.4s, v1.4s\n fadd v0.4s, v2.4s, v1.4s", in_, .v0, 128, 0x3f20_0000_4080_0000_40a0_0000_4120_0000, 0);
    expect("fadd v1.4s, v1.4s, v2.4s\n sqshl v1.4s, v1.4s, v2.4s\n fadd v0.4s, v1.4s, v2.4s", in_, .v0, 128, 0x3ec0_0000_40e0_0000_4060_0000_4100_0000, 0);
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

// The Cryptographic Extension. AES and 64-bit PMULL, which the JIT inlines, against the
// definitions (FIPS 197, the multiplications done bit by bit); the SHA and SHA-3 instructions
// only go into the checksum (their known answers are in the engine's unit tests).

const crypto_rounds = 64;

/// GF(2^8) multiplication modulo x^8 + x^4 + x^3 + x + 1.
fn gmul(a: u8, b: u8) u8 {
    var r: u8 = 0;
    var x = a;
    var y = b;
    while (y != 0) : (y >>= 1) {
        if (y & 1 != 0) r ^= x;
        x = x << 1 ^ (if (x & 0x80 != 0) @as(u8, 0x1b) else 0);
    }
    return r;
}

const aes_sbox: [256]u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [256]u8 = undefined;
    for (0..256) |x| {
        // The inverse by search, then the affine transform.
        var inv: u8 = 0;
        for (1..256) |y| {
            if (gmul(x, y) == 1) inv = y;
        }
        var b: u8 = inv;
        var r: u8 = 0x63;
        for (0..5) |_| {
            r ^= b;
            b = std.math.rotl(u8, b, 1);
        }
        t[x] = r;
    }
    break :blk t;
};

const aes_inv_sbox: [256]u8 = blk: {
    var t: [256]u8 = undefined;
    for (0..256) |x| t[aes_sbox[x]] = x;
    break :blk t;
};

fn aesBytes(x: u128) [16]u8 {
    return @bitCast(x);
}

/// AESE, AESD (byte 4c + r of the state is row r, column c).
fn refAes(state: u128, key: u128, comptime dec: bool) u128 {
    const b = aesBytes(state ^ key);
    var r: [16]u8 = undefined;
    for (0..4) |c| {
        for (0..4) |row| {
            const from = if (dec) (c + 4 - row) % 4 else (c + row) % 4;
            const v = b[4 * from + row];
            r[4 * c + row] = if (dec) aes_inv_sbox[v] else aes_sbox[v];
        }
    }
    return @bitCast(r);
}

/// AESMC, AESIMC: every column times the (inverse) MixColumns matrix.
fn refMix(state: u128, comptime m: [4]u8) u128 {
    const b = aesBytes(state);
    var r: [16]u8 = undefined;
    for (0..4) |c| {
        for (0..4) |i| {
            var v: u8 = 0;
            for (0..4) |j| v ^= gmul(m[j], b[4 * c + (i + j) % 4]);
            r[4 * c + i] = v;
        }
    }
    return @bitCast(r);
}

fn refClmul(a: u64, b: u64) u128 {
    // a shifted left by i, in two halves (no 128-bit shifts: the program has no compiler-rt).
    var lo: u64 = 0;
    var hi: u64 = 0;
    for (0..64) |i| {
        if (b >> @intCast(i) & 1 == 0) continue;
        lo ^= a << @intCast(i);
        if (i != 0) hi ^= a >> @intCast(64 - i);
    }
    return @as(u128, hi) << 64 | lo;
}

const crypto_insns = [_][]const u8{
    "sha1c q0, s1, v2.4s",                 "sha1p q0, s1, v2.4s",
    "sha1m q0, s1, v2.4s",                 "sha1su0 v0.4s, v1.4s, v2.4s",
    "sha1h s0, s1",                        "sha1su1 v0.4s, v1.4s",
    "sha256h q0, q1, v2.4s",               "sha256h2 q0, q1, v2.4s",
    "sha256su0 v0.4s, v1.4s",              "sha256su1 v0.4s, v1.4s, v2.4s",
    "sha512h q0, q1, v2.2d",               "sha512h2 q0, q1, v2.2d",
    "sha512su0 v0.2d, v1.2d",              "sha512su1 v0.2d, v1.2d, v2.2d",
    "eor3 v0.16b, v1.16b, v2.16b, v0.16b", "bcax v0.16b, v1.16b, v2.16b, v0.16b",
    "rax1 v0.2d, v1.2d, v2.2d",            "xar v0.2d, v1.2d, v2.2d, #10",
    // The same register twice.
    "sha256h q0, q1, v0.4s",               "sha256h2 q0, q0, v2.4s",
    "sha256su0 v0.4s, v0.4s",              "sha256su1 v0.4s, v0.4s, v0.4s",
    "sha1c q0, s0, v0.4s",                 "sha1su1 v0.4s, v0.4s",
    "sha1su0 v0.4s, v0.4s, v0.4s",         "sha1h s0, s0",
};

fn cryptoSweep(r: usize) u64 {
    var seed: u64 = 0x9e37_79b9_7f4a_7c15 *% (r + 1);
    var vals: [3]u128 = undefined;
    for (&vals) |*v| {
        for (0..2) |_| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            v.* = v.* << 64 | seed;
        }
    }
    // Edge cases first: zeros, ones, and only the top bits.
    switch (r) {
        0 => vals = .{ 0, 0, 0 },
        1 => vals = .{ ~@as(u128, 0), ~@as(u128, 0), ~@as(u128, 0) },
        2 => vals = .{ 0x8000_0000_0000_0000_8000_0000_0000_0000, 0x8000_0000_0000_0001_8000_0000_0000_0001, 0x8080_8080_8080_8080_8080_8080_8080_8080 },
        else => {},
    }
    const in_: In = .{ .v0 = vals[0], .v1 = vals[1], .v2 = vals[2], .x0 = 0, .nzcv = 0 };
    const v0 = in_.v0;
    const v1 = in_.v1;
    const v2 = in_.v2;
    const mc = [4]u8{ 2, 3, 1, 1 };
    const imc = [4]u8{ 14, 11, 13, 9 };
    check(run("aese v0.16b, v1.16b", &in_).v0, refAes(v0, v1, false));
    check(run("aesd v0.16b, v1.16b", &in_).v0, refAes(v0, v1, true));
    check(run("aesmc v0.16b, v1.16b", &in_).v0, refMix(v1, mc));
    check(run("aesimc v0.16b, v1.16b", &in_).v0, refMix(v1, imc));
    check(run("aese v0.16b, v0.16b", &in_).v0, refAes(v0, v0, false));
    check(run("aesmc v0.16b, v0.16b", &in_).v0, refMix(v0, mc));
    check(run("aesimc v0.16b, v0.16b", &in_).v0, refMix(v0, imc));
    // AESE then AESMC of the same register, and AESD then AESIMC: the JIT does each pair as one
    // table-driven round; not when the second one takes another register.
    check(run("aese v0.16b, v1.16b\n aesmc v0.16b, v0.16b", &in_).v0, refMix(refAes(v0, v1, false), mc));
    check(run("aesd v0.16b, v1.16b\n aesimc v0.16b, v0.16b", &in_).v0, refMix(refAes(v0, v1, true), imc));
    check(run("aese v0.16b, v1.16b\n aesmc v0.16b, v2.16b", &in_).v0, refMix(v2, mc));
    check(run("aesd v0.16b, v0.16b\n aesimc v0.16b, v0.16b", &in_).v0, refMix(refAes(v0, v0, true), imc));
    check(run("aese v0.16b, v1.16b\n aesmc v0.16b, v0.16b\n aese v0.16b, v2.16b\n aesmc v0.16b, v0.16b\n aese v0.16b, v1.16b", &in_).v0, refAes(refMix(refAes(refMix(refAes(v0, v1, false), mc), v2, false), mc), v1, false));
    check(run("pmull v0.1q, v1.1d, v2.1d", &in_).v0, refClmul(@truncate(v1), @truncate(v2)));
    check(run("pmull2 v0.1q, v1.2d, v2.2d", &in_).v0, refClmul(@truncate(v1 >> 64), @truncate(v2 >> 64)));
    check(run("pmull v0.1q, v0.1d, v0.1d", &in_).v0, refClmul(@truncate(v0), @truncate(v0)));
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    inline for (crypto_insns) |text| {
        const out = run(text, &in_).v0;
        h = (h ^ @as(u64, @truncate(out))) *% 0x100_0000_01b3;
        h = (h ^ @as(u64, @truncate(out >> 64))) *% 0x100_0000_01b3;
    }
    return h;
}
