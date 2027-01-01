//! Bare-metal test of the FP instructions of ARMv8.2 and ARMv8.3, each on corner cases and random
//! values against a software model in integers, often enough for the JIT:
//! - half precision arithmetic (FEAT_FP16), as vectors, scalars and by element, with FPSR's flags,
//!   FPCR's rounding modes, FZ16 and DN;
//! - the long multiply-adds (FEAT_FHM: FMLAL, FMLSL, FMLAL2, FMLSL2);
//! - complex numbers (FEAT_FCMA: FCADD, FCMLA) in half, single and double precision;
//! - JavaScript's conversion to an integer (FEAT_JSCVT: FJCVTZS);
//! - the ID registers name each of them.
//! The model takes a value apart into sign * m * 2^e and rounds the exact result once. It prints
//! `fp16 ok` or `fp16 FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

/// The assembler's level (the compiler's own code stays at ARMv8.0 without FP).
const arch = ".arch armv8.4-a+fp16+fp16fml\n";
const iterations = 160;

var case: u32 = 0;
var failures: u32 = 0;

fn check(ok: bool) void {
    case += 1;
    if (ok) return;
    if (failures == 0) rt.print("fp16 FAIL");
    failures += 1;
    const buf: [4]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 100)), '0' + @as(u8, @intCast(case / 10 % 10)), '0' + @as(u8, @intCast(case % 10)) };
    rt.print(&buf);
}

var seed: u64 = 0x2545_f491_4f6c_dd1d;

fn random() u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

export fn main() void {
    const pfr0 = rt.read("id_aa64pfr0_el1");
    check(pfr0 >> 16 & 15 == 1 and pfr0 >> 20 & 15 == 1); // FP, AdvSIMD
    check(rt.read("id_aa64isar0_el1") >> 48 & 15 == 1); // FHM
    check(rt.read("id_aa64isar1_el1") >> 12 & 0xff == 0x11); // JSCVT, FCMA
    rt.write("cpacr_el1", 3 << 20);
    rt.isb();

    inline for (.{
        .{ "fadd", .add },     .{ "fsub", .sub },     .{ "fmul", .mul }, .{ "fmulx", .mulx }, .{ "fdiv", .div },
        .{ "fabd", .abd },     .{ "fmax", .max },     .{ "fmin", .min }, .{ "fcmeq", .eq },   .{ "fcmge", .ge },
        .{ "fmaxnm", .maxnm }, .{ "fminnm", .minnm }, .{ "fcmgt", .gt }, .{ "facge", .age },  .{ "facgt", .agt },
        .{ "fmla", .mla },     .{ "fmls", .mls },
    }) |i| {
        lanes(i[0] ++ " v0.8h, v1.8h, v2.8h", .{ .kind = i[1], .lanes = 8 });
        lanes(i[0] ++ " v0.4h, v1.4h, v2.4h", .{ .kind = i[1], .lanes = 4 });
        if (i[1] != .mla and i[1] != .mls) lanes(i[0] ++ " h0, h1, h2", .{ .kind = i[1], .lanes = 1 });
    }
    lanes("fnmul h0, h1, h2", .{ .kind = .nmul, .lanes = 1 });
    lanes("fmul v0.8h, v1.8h, v2.h[5]", .{ .kind = .mul, .lanes = 8, .element = 5 });
    lanes("fmulx h0, h1, v2.h[2]", .{ .kind = .mulx, .lanes = 1, .element = 2 });
    lanes("fmla v0.8h, v1.8h, v2.h[3]", .{ .kind = .mla, .lanes = 8, .element = 3 });
    lanes("fmla v0.4h, v1.4h, v2.h[6]", .{ .kind = .mla, .lanes = 4, .element = 6 });
    lanes("fmls h0, h1, v2.h[7]", .{ .kind = .mls, .lanes = 1, .element = 7 });
    lanes("fmadd h0, h1, h2, h0", .{ .kind = .mla, .lanes = 1 });
    lanes("fmsub h0, h1, h2, h0", .{ .kind = .mls, .lanes = 1 });
    lanes("fnmadd h0, h1, h2, h0", .{ .kind = .nmla, .lanes = 1 });
    lanes("fnmsub h0, h1, h2, h0", .{ .kind = .nmls, .lanes = 1 });
    lanes("faddp v0.8h, v1.8h, v2.8h", .{ .kind = .add, .lanes = 8, .pairs = true });
    lanes("faddp v0.4h, v1.4h, v2.4h", .{ .kind = .add, .lanes = 4, .pairs = true });
    lanes("fmaxp v0.8h, v1.8h, v2.8h", .{ .kind = .max, .lanes = 8, .pairs = true });
    lanes("fminnmp v0.4h, v1.4h, v2.4h", .{ .kind = .minnm, .lanes = 4, .pairs = true });
    lanes("faddp h0, v1.2h", .{ .kind = .add, .lanes = 1, .pairs = true });
    lanes("fminp h0, v1.2h", .{ .kind = .min, .lanes = 1, .pairs = true });
    inline for (.{
        .{ "fsqrt", "", .sqrt },      .{ "fabs", "", .abs },        .{ "fneg", "", .neg },
        .{ "frintn", "", .rintn },    .{ "frintp", "", .rintp },    .{ "frintm", "", .rintm },
        .{ "frintz", "", .rintz },    .{ "frinta", "", .rinta },    .{ "frintx", "", .rintx },
        .{ "frinti", "", .rinti },    .{ "scvtf", "", .scvtf },     .{ "ucvtf", "", .ucvtf },
        .{ "fcvtzs", "", .cvtzs },    .{ "fcvtzu", "", .cvtzu },    .{ "fcmeq", ", #0.0", .eq0 },
        .{ "fcmge", ", #0.0", .ge0 }, .{ "fcmgt", ", #0.0", .gt0 }, .{ "fcmle", ", #0.0", .le0 },
        .{ "fcmlt", ", #0.0", .lt0 },
    }) |i| {
        lanes(i[0] ++ " v0.8h, v1.8h" ++ i[1], .{ .kind = i[2], .lanes = 8 });
        lanes(i[0] ++ " v0.4h, v1.4h" ++ i[1], .{ .kind = i[2], .lanes = 4 });
        lanes(i[0] ++ " h0, h1" ++ i[1], .{ .kind = i[2], .lanes = 1 });
    }
    lanes("fmov h0, h1", .{ .kind = .mov, .lanes = 1 });
    lanes("fmov v0.8h, #-1.75", .{ .kind = .constant, .lanes = 8 });
    lanes("fmov h0, #-1.75", .{ .kind = .constant, .lanes = 1 });

    inline for (.{ "", "2" }, .{ 0, 1 }) |two, part| {
        inline for (.{ "fmlal", "fmlsl" }, .{ .mla, .mls }) |name, kind| {
            lanes(name ++ two ++ " v0.4s, v1.4h, v2.4h", .{ .kind = kind, .lanes = 4, .to = single, .first = 4 * part });
            lanes(name ++ two ++ " v0.2s, v1.2h, v2.2h", .{ .kind = kind, .lanes = 2, .to = single, .first = 2 * part });
            lanes(name ++ two ++ " v0.4s, v1.4h, v2.h[6]", .{ .kind = kind, .lanes = 4, .to = single, .first = 4 * part, .element = 6 });
            lanes(name ++ two ++ " v0.2s, v1.2h, v2.h[0]", .{ .kind = kind, .lanes = 2, .to = single, .first = 2 * part, .element = 0 });
        }
    }

    inline for (.{ .{ "8h", half, 8 }, .{ "4h", half, 4 }, .{ "4s", single, 4 }, .{ "2s", single, 2 }, .{ "2d", double, 2 } }) |t| {
        const three = " v0." ++ t[0] ++ ", v1." ++ t[0] ++ ", v2." ++ t[0];
        inline for (.{ "0", "90", "180", "270" }, 0..) |angle, turns| {
            complex("fcmla" ++ three ++ ", #" ++ angle, t[1], t[2], turns, true, null);
            if (turns % 2 == 1) complex("fcadd" ++ three ++ ", #" ++ angle, t[1], t[2], turns, false, null);
        }
    }
    complex("fcmla v0.8h, v1.8h, v2.h[3], #90", half, 8, 1, true, 3);
    complex("fcmla v0.4h, v1.4h, v2.h[1], #180", half, 4, 2, true, 1);
    complex("fcmla v0.4s, v1.4s, v2.s[1], #270", single, 4, 3, true, 1);
    complex("fcmla v0.4s, v1.4s, v2.s[0], #0", single, 4, 0, true, 0);

    inline for ([_]struct { []const u8, Scalar }{
        .{ "fcvtzs w0, h1", .{ .to_int = .{ true, 32 } } },     .{ "fcvtzs x0, h1", .{ .to_int = .{ true, 64 } } },
        .{ "fcvtzu w0, h1", .{ .to_int = .{ false, 32 } } },    .{ "fcvtzu x0, h1", .{ .to_int = .{ false, 64 } } },
        .{ "scvtf h0, w1", .{ .from_int = .{ true, 32 } } },    .{ "scvtf h0, x1", .{ .from_int = .{ true, 64 } } },
        .{ "ucvtf h0, w1", .{ .from_int = .{ false, 32 } } },   .{ "ucvtf h0, x1", .{ .from_int = .{ false, 64 } } },
        .{ "fmov w0, h1", .move_out },                          .{ "fmov x0, h1", .move_out },
        .{ "fmov h0, w1", .move_in },                           .{ "fmov h0, x1", .move_in },
        .{ "fcmp h1, h2", .{ .compare = .{ false, false } } },  .{ "fcmpe h1, h2", .{ .compare = .{ true, false } } },
        .{ "fcmp h1, #0.0", .{ .compare = .{ false, true } } }, .{ "fccmp h1, h2, #9, ne", .{ .conditional = false } },
        .{ "fccmpe h1, h2, #9, ne", .{ .conditional = true } }, .{ "fcsel h0, h1, h2, ne", .select },
        .{ "fjcvtzs w0, d1", .js },
    }) |i| scalar(i[0], i[1]);

    rt.print(if (failures == 0) "fp16 ok\n" else "\n");
    rt.halt();
}

// The model.

const Format = struct { bits: u16, fbits: u16 };
const half: Format = .{ .bits = 16, .fbits = 10 };
const single: Format = .{ .bits = 32, .fbits = 23 };
const double: Format = .{ .bits = 64, .fbits = 52 };

const ioc = 1;
const dzc = 2;
const ofc = 4;
const ufc = 8;
const ixc = 16;

/// FPCR as the model needs it (FZ is never set), and the flags raised.
const Env = struct {
    /// RMode: to nearest, up, down, toward zero.
    mode: u2,
    fz16: bool,
    dn: bool,
    flags: u64 = 0,

    fn fpcr(e: Env) u64 {
        return @as(u64, @intFromBool(e.dn)) << 25 | @as(u64, e.mode) << 22 | @as(u64, @intFromBool(e.fz16)) << 19;
    }
};

/// sign * m * 2^e, if it's finite.
const Value = struct { x: u64, negative: bool, kind: enum { finite, infinite, quiet, signaling }, m: u64 = 0, e: i32 = 0 };

fn bias(f: Format) i32 {
    return (@as(i32, 1) << @intCast(f.bits - f.fbits - 2)) - 1;
}

fn signBit(f: Format) u64 {
    return @as(u64, 1) << @intCast(f.bits - 1);
}

fn infinity(f: Format) u64 {
    return signBit(f) - (@as(u64, 1) << @intCast(f.fbits));
}

fn quietBit(f: Format) u64 {
    return @as(u64, 1) << @intCast(f.fbits - 1);
}

/// An operand: a half's denormal is zero if FZ16.
fn take(f: Format, x: u64, env: *const Env) Value {
    const one = @as(u64, 1) << @intCast(f.fbits);
    const fraction = x & (one - 1);
    const e: i32 = @intCast((x & (signBit(f) - 1)) >> @intCast(f.fbits));
    const negative = x & signBit(f) != 0;
    if (x & infinity(f) == infinity(f)) {
        if (fraction == 0) return .{ .x = x, .negative = negative, .kind = .infinite };
        return .{ .x = x, .negative = negative, .kind = if (x & quietBit(f) != 0) .quiet else .signaling };
    }
    if (e == 0 and f.bits == 16 and env.fz16) return .{ .x = x & signBit(f), .negative = negative, .kind = .finite };
    return .{
        .x = x,
        .negative = negative,
        .kind = .finite,
        .m = if (e == 0) fraction else fraction | one,
        .e = @max(e, 1) - bias(f) - f.fbits,
    };
}

fn zero(f: Format, negative: bool) u64 {
    return if (negative) signBit(f) else 0;
}

/// m * 2^e, rounded.
fn round(f: Format, negative: bool, m: u128, e: i32, env: *Env) u64 {
    if (m == 0) return zero(f, negative);
    const top = 127 - @as(i32, @clz(m)) + e;
    const smallest = 1 - bias(f);
    if (top < smallest and f.bits == 16 and env.fz16) {
        env.flags |= ufc;
        return zero(f, negative);
    }
    // The last place, and how many bits are below it.
    const last = @max(top, smallest) - f.fbits;
    const below = last - e;
    var r: u64 = undefined;
    if (below <= 0) {
        r = @intCast(m << @intCast(-below));
    } else {
        const cut = @min(below, 127);
        r = @intCast(m >> @intCast(cut));
        const rest = m - (@as(u128, r) << @intCast(cut));
        if (rest != 0) {
            env.flags |= ixc;
            if (top < smallest) env.flags |= ufc;
            const middle = @as(u128, 1) << @intCast(cut - 1);
            if (switch (env.mode) {
                0 => rest > middle or (rest == middle and r % 2 == 1),
                1 => !negative,
                2 => negative,
                3 => false,
            }) r += 1;
        }
    }
    // (The significand's integer bit adds one to the exponent.)
    const code = r + (@as(u64, @intCast(last + f.fbits - smallest)) << @intCast(f.fbits));
    if (code >= infinity(f)) {
        env.flags |= ofc | ixc;
        const up = env.mode == 0 or (env.mode == 1 and !negative) or (env.mode == 2 and negative);
        return zero(f, negative) | (infinity(f) - @intFromBool(!up));
    }
    return zero(f, negative) | code;
}

/// The result if an operand is a NaN: the first signaling one, else the first.
fn nan(f: Format, operands: []const Value, env: *Env) ?u64 {
    for (operands) |v| if (v.kind == .signaling) {
        env.flags |= ioc;
        return if (env.dn) infinity(f) | quietBit(f) else v.x | quietBit(f);
    };
    for (operands) |v| if (v.kind == .quiet) return if (env.dn) infinity(f) | quietBit(f) else v.x;
    return null;
}

fn invalid(f: Format, env: *Env) u64 {
    env.flags |= ioc;
    return infinity(f) | quietBit(f);
}

/// a.m * 2^a.e + m * 2^e, with signs, rounded.
fn sum(f: Format, a: Value, negative: bool, m: u128, e: i32, env: *Env) u64 {
    if (a.m == 0 and m == 0) return zero(f, if (a.negative == negative) negative else env.mode == 2);
    if (a.m == 0) return round(f, negative, m, e, env);
    if (m == 0) return round(f, a.negative, a.m, a.e, env);
    const low = @min(a.e, e);
    const x = @as(i128, a.m) << @intCast(a.e - low);
    const y = @as(i128, @intCast(m)) << @intCast(e - low);
    const s = (if (a.negative) -x else x) + (if (negative) -y else y);
    if (s == 0) return zero(f, env.mode == 2);
    return round(f, s < 0, @abs(s), low, env);
}

fn add(f: Format, x: u64, y: u64, env: *Env) u64 {
    const a = take(f, x, env);
    const b = take(f, y, env);
    if (nan(f, &.{ a, b }, env)) |r| return r;
    if (a.kind == .infinite and b.kind == .infinite and a.negative != b.negative) return invalid(f, env);
    if (a.kind == .infinite) return a.x;
    if (b.kind == .infinite) return b.x;
    return sum(f, a, b.negative, b.m, b.e, env);
}

/// d + x * y, the factors of format `g`.
fn mulAdd(f: Format, g: Format, d: u64, x: u64, y: u64, env: *Env) u64 {
    const a = take(f, d, env);
    var b = take(g, x, env);
    var c = take(g, y, env);
    const infinite_zero = (b.kind == .infinite and c.kind == .finite and c.m == 0) or (c.kind == .infinite and b.kind == .finite and b.m == 0);
    if (a.kind != .signaling and infinite_zero) return invalid(f, env);
    // The NaNs of a smaller format, widened.
    for ([_]*Value{ &b, &c }) |v| {
        if (g.bits != f.bits and (v.kind == .signaling or v.kind == .quiet)) {
            v.x = zero(f, v.negative) | infinity(f) | (v.x & (quietBit(g) * 2 - 1)) << @intCast(f.fbits - g.fbits);
        }
    }
    if (nan(f, &.{ a, b, c }, env)) |r| return r;
    const negative = b.negative != c.negative;
    if (b.kind == .infinite or c.kind == .infinite) {
        if (a.kind == .infinite and a.negative != negative) return invalid(f, env);
        return zero(f, negative) | infinity(f);
    }
    if (a.kind == .infinite) return a.x;
    return sum(f, a, negative, @as(u128, b.m) * c.m, b.e + c.e, env);
}

const Kind = enum {
    add,
    sub,
    abd,
    mul,
    mulx,
    nmul,
    div,
    max,
    min,
    maxnm,
    minnm,
    eq,
    ge,
    gt,
    age,
    agt,
    eq0,
    ge0,
    gt0,
    le0,
    lt0,
    mla,
    mls,
    nmla,
    nmls,
    sqrt,
    abs,
    neg,
    mov,
    constant,
    rintn,
    rintp,
    rintm,
    rintz,
    rinta,
    rintx,
    rinti,
    scvtf,
    ucvtf,
    cvtzs,
    cvtzu,
};

/// The order of the values: a signed integer, both zeros 0.
fn order(v: Value) i64 {
    const magnitude: i64 = @intCast(v.x & 0x7fff);
    return if (v.negative) -magnitude else magnitude;
}

/// One lane of an instruction on halves: `d` (the addend), `x` and `y`.
fn lane(kind: Kind, d: u16, x: u16, y: u16, env: *Env) u16 {
    return @truncate(laneOf(kind, d, x, y, env));
}

fn laneOf(kind: Kind, d: u16, x: u16, y: u16, env: *Env) u64 {
    const f = half;
    const a = take(f, x, env);
    const b = take(f, y, env);
    const negative = a.negative != b.negative;
    switch (kind) {
        .add => return add(f, x, y, env),
        .sub, .abd => {
            // (The sign of a NaN is not touched by the subtraction, only by FABD's FPAbs.)
            const r = nan(f, &.{ a, b }, env) orelse add(f, x, y ^ 0x8000, env);
            return if (kind == .abd) r & 0x7fff else r;
        },
        .mul, .mulx, .nmul => {
            const flip: u64 = if (kind == .nmul) 0x8000 else 0;
            if (nan(f, &.{ a, b }, env)) |r| return r ^ flip;
            if (a.kind == .infinite or b.kind == .infinite) {
                if (a.x & 0x7fff == 0 or b.x & 0x7fff == 0) {
                    return if (kind == .mulx) zero(f, negative) | 0x4000 else invalid(f, env) ^ flip;
                }
                return (zero(f, negative) | 0x7c00) ^ flip;
            }
            return round(f, negative, a.m * b.m, a.e + b.e, env) ^ flip;
        },
        .div => {
            if (nan(f, &.{ a, b }, env)) |r| return r;
            if (a.kind == .infinite) return if (b.kind == .infinite) invalid(f, env) else zero(f, negative) | 0x7c00;
            if (b.kind == .infinite) return zero(f, negative);
            if (b.m == 0) {
                if (a.m == 0) return invalid(f, env);
                env.flags |= dzc;
                return zero(f, negative) | 0x7c00;
            }
            // 40 more bits than needed, and one for whether there is a rest.
            const n = @as(u64, a.m) << 40;
            return round(f, negative, n / b.m << 1 | @intFromBool(n % b.m != 0), a.e - b.e - 41, env);
        },
        .sqrt => {
            if (nan(f, &.{a}, env)) |r| return r;
            if (a.kind == .finite and a.m == 0) return a.x;
            if (a.negative) return invalid(f, env);
            if (a.kind == .infinite) return a.x;
            const up: u5 = if (@mod(a.e, 2) == 0) 30 else 31;
            const n = a.m << up;
            const root = isqrt(n);
            return round(f, false, root << 1 | @intFromBool(root * root != n), @divExact(a.e - @as(i32, up), 2) - 1, env);
        },
        .max, .min, .maxnm, .minnm => {
            const largest = kind == .max or kind == .maxnm;
            if ((kind == .maxnm or kind == .minnm) and a.kind != .signaling and b.kind != .signaling) {
                if (a.kind == .quiet and b.kind != .quiet) return b.x;
                if (b.kind == .quiet and a.kind != .quiet) return a.x;
            }
            if (nan(f, &.{ a, b }, env)) |r| return r;
            if (order(a) == order(b)) return if (largest) a.x & b.x else a.x | b.x; // zeros
            return if ((order(a) > order(b)) == largest) a.x else b.x;
        },
        .eq, .ge, .gt, .age, .agt, .eq0, .ge0, .gt0, .le0, .lt0 => {
            const with_zero = switch (kind) {
                .eq0, .ge0, .gt0, .le0, .lt0 => true,
                else => false,
            };
            const other: Value = if (with_zero) .{ .x = 0, .negative = false, .kind = .finite } else b;
            var unordered = false;
            for ([_]Value{ a, other }) |v| {
                if (v.kind == .signaling or (v.kind == .quiet and kind != .eq and kind != .eq0)) env.flags |= ioc;
                if (v.kind == .signaling or v.kind == .quiet) unordered = true;
            }
            const p = order(a);
            const q = order(other);
            const holds = !unordered and switch (kind) {
                .eq, .eq0 => p == q,
                .ge, .ge0 => p >= q,
                .gt, .gt0 => p > q,
                .age => @abs(p) >= @abs(q),
                .agt => @abs(p) > @abs(q),
                .le0 => p <= q,
                else => p < q,
            };
            return if (holds) 0xffff else 0;
        },
        .mla => return mulAdd(f, f, d, x, y, env),
        .mls => return mulAdd(f, f, d, x ^ 0x8000, y, env),
        .nmla => return mulAdd(f, f, d ^ 0x8000, x ^ 0x8000, y, env),
        .nmls => return mulAdd(f, f, d ^ 0x8000, x, y, env),
        .abs => return x & 0x7fff,
        .neg => return x ^ 0x8000,
        .mov => return x,
        .constant => return 0xbf00,
        .rintn, .rintp, .rintm, .rintz, .rinta, .rintx, .rinti => {
            if (nan(f, &.{a}, env)) |r| return r;
            if (a.kind == .infinite or a.m == 0) return a.x;
            const how: Integer = switch (kind) {
                .rintn => .nearest,
                .rintp => .up,
                .rintm => .down,
                .rintz => .zero,
                .rinta => .away,
                else => ([4]Integer{ .nearest, .up, .down, .zero })[env.mode],
            };
            const n, const exact = integer(a, how);
            if (!exact and kind == .rintx) env.flags |= ixc;
            var ignored: Env = .{ .mode = 0, .fz16 = false, .dn = false };
            return round(f, a.negative, n, 0, &ignored);
        },
        .scvtf => {
            const v: i16 = @bitCast(x);
            return round(f, v < 0, @abs(v), 0, env);
        },
        .ucvtf => return round(f, false, x, 0, env),
        .cvtzs, .cvtzu => return toInteger(a, kind == .cvtzs, 16, env),
    }
}

/// The integer square root (the operand is below 2^42).
fn isqrt(n: u64) u64 {
    var r: u64 = 0;
    var bit: u64 = 1 << 20;
    while (bit != 0) : (bit >>= 1) {
        if ((r + bit) * (r + bit) <= n) r += bit;
    }
    return r;
}

const Integer = enum { nearest, up, down, zero, away };

/// The magnitude of the integer that `v` rounds to, and whether it's `v`.
fn integer(v: Value, how: Integer) struct { u64, bool } {
    if (v.e >= 0) return .{ v.m << @intCast(v.e), true };
    const cut: u6 = @intCast(-v.e);
    const n = v.m >> cut;
    const rest = v.m - (n << cut);
    if (rest == 0) return .{ n, true };
    const twice = rest << 1;
    const one = @as(u64, 1) << cut;
    const up = switch (how) {
        .nearest => twice > one or (twice == one and n % 2 == 1),
        .up => !v.negative,
        .down => v.negative,
        .zero => false,
        .away => twice >= one,
    };
    return .{ n + @intFromBool(up), false };
}

/// Toward zero, saturating; the low `bits` bits.
fn toInteger(v: Value, signed: bool, bits: u8, env: *Env) u64 {
    const all = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits);
    if (v.kind == .quiet or v.kind == .signaling) {
        env.flags |= ioc;
        return 0;
    }
    const most: u64 = if (!signed) (if (v.negative) 0 else all) else (all >> 1) + @intFromBool(v.negative);
    const n, const exact = if (v.kind == .infinite) .{ 1 << 40, true } else integer(v, .zero);
    if (v.kind == .infinite or n > most) {
        env.flags |= ioc;
        return if (v.negative) (0 -% most) & all else most;
    }
    if (!exact) env.flags |= ixc;
    return if (v.negative) (0 -% n) & all else n;
}

// The compiler's library isn't linked in: its shifts of 128 bits, by 64-bit halves.

export fn __ashlti3(x: u128, by: i32) callconv(.c) u128 {
    const h: [2]u64 = @bitCast(x);
    if (by == 0) return x;
    if (by >= 64) return @bitCast([2]u64{ 0, h[0] << @intCast(by - 64) });
    return @bitCast([2]u64{ h[0] << @intCast(by), h[1] << @intCast(by) | h[0] >> @intCast(64 - by) });
}

export fn __lshrti3(x: u128, by: i32) callconv(.c) u128 {
    const h: [2]u64 = @bitCast(x);
    if (by == 0) return x;
    if (by >= 64) return @bitCast([2]u64{ h[1] >> @intCast(by - 64), 0 });
    return @bitCast([2]u64{ h[0] >> @intCast(by) | h[1] << @intCast(64 - by), h[1] >> @intCast(by) });
}

// The instructions.

const Q = extern union { d: [2]u64, s: [4]u32, h: [8]u16 };

/// What an instruction (on V0, V1, V2, X0 and X1) gets and gives.
const State = extern struct { v: [3]Q, out: Q, x: [2]u64, x_out: u64, fpcr: u64, fpsr: u64, nzcv: u64 };

var state: State align(16) = undefined;

fn execute(comptime insn: []const u8) void {
    asm volatile (arch ++
            \\ ldp q0, q1, [%[s]]
            \\ ldr q2, [%[s], #32]
            \\ ldp x0, x1, [%[s], #64]
            \\ ldr x9, [%[s], #88]
            \\ msr fpcr, x9
            \\ ldr x9, [%[s], #104]
            \\ msr nzcv, x9
            \\ msr fpsr, xzr
            \\
        ++ insn ++
            \\
            \\ str q0, [%[s], #48]
            \\ mrs x9, fpsr
            \\ mrs x10, nzcv
            \\ str x0, [%[s], #80]
            \\ stp x9, x10, [%[s], #96]
            \\ msr fpcr, xzr
        :
        : [s] "r" (&state),
        : .{ .v0 = true, .v1 = true, .v2 = true, .x0 = true, .x1 = true, .x9 = true, .x10 = true, .fpsr = true, .nzcv = true, .memory = true });
}

/// A half: most of a medium size, or if `any`, often something special.
fn someHalf(any: bool) u16 {
    const r = random();
    const x: u16 = @truncate(r >> 16);
    if (any) switch (r % 4) {
        0 => return x,
        1 => return ([16]u16{ 0, 0x8000, 0x7c00, 0xfc00, 0x7e01, 0xfc02, 0x7bff, 0x0001, 0x83ff, 0x0400, 0x3c00, 0xbc00, 0x3800, 0x7800, 0xfbff, 0x4248 })[r >> 8 & 15],
        else => {},
    };
    return switch (r >> 4 & 7) {
        0 => x & 0x87ff, // around the smallest normal numbers
        1 => x & 0xfc00 & ~@as(u16, 0x4000), // powers of two
        2 => x & 0x8000,
        else => (x & 0x9fff) + 0x2c00, // from 2^-4 to 2^4 or so
    };
}

/// For the next instruction: FPCR (as the last one's, mostly 0) and random registers.
fn prepare(k: usize) Env {
    const r = random();
    const env: Env = if (k % 4 != 3) .{ .mode = 0, .fz16 = false, .dn = false } else .{
        .mode = @truncate(r),
        .fz16 = r & 4 != 0,
        .dn = r & 8 != 0,
    };
    for (&state.v) |*v| for (&v.h) |*x| {
        x.* = someHalf(k % 4 == 1);
    };
    for (&state.x) |*x| x.* = random();
    state.fpcr = env.fpcr();
    state.nzcv = random() & 0xf000_0000;
    return env;
}

const Lanes = struct {
    kind: Kind,
    lanes: u32,
    /// The lane of V2 for every lane, else each its own.
    element: ?u32 = null,
    /// The operands are pairs in V1 and then V2.
    pairs: bool = false,
    /// FMLAL: the addends and results in single precision, from the halves at `first`.
    to: Format = half,
    first: u32 = 0,
};

fn lanes(comptime insn: []const u8, what: Lanes) void {
    var ok = true;
    for (0..iterations) |k| {
        var env = prepare(k);
        const v = &state.v;
        if (what.to.bits == 32) for (&v[0].s) |*x| {
            // Addends of the products' size.
            x.* = (@as(u32, @truncate(random())) & 0x87ff_ffff) + 0x3a00_0000;
            if (k % 4 == 1) x.* = ([8]u32{ x.*, x.*, 0, 0x8000_0000, 0x7fc0_1234, 0xff80_0001, 0x7f80_0000, 0xff80_0000 })[@intCast(random() >> 9 & 7)];
        };
        execute(insn);
        var want: Q = .{ .d = .{ 0, 0 } };
        for (0..what.lanes) |i| {
            if (what.to.bits == 32) {
                const x = v[1].h[what.first + i] ^ @as(u16, if (what.kind == .mls) 0x8000 else 0);
                const y = v[2].h[what.element orelse what.first + i];
                want.s[i] = @truncate(mulAdd(single, half, v[0].s[i], x, y, &env));
            } else if (what.pairs) {
                const from = 2 * i;
                const n = @max(what.lanes, 2);
                const r = if (from < n) &v[1].h else &v[2].h;
                want.h[i] = lane(what.kind, 0, r[from % n], r[from % n + 1], &env);
            } else want.h[i] = lane(what.kind, v[0].h[i], v[1].h[i], v[2].h[what.element orelse i], &env);
        }
        const out = &state.out;
        ok = ok and out.d[0] == want.d[0] and out.d[1] == want.d[1] and state.fpsr == env.flags;
    }
    check(ok);
}

fn get(f: Format, v: *const Q, i: usize) u64 {
    return switch (f.bits) {
        16 => v.h[i],
        32 => v.s[i],
        else => v.d[i],
    };
}

/// FCMLA (`mul`) and FCADD, with Vm turned by `turns` quarters.
fn complex(comptime insn: []const u8, f: Format, n: u32, turns: u2, mul: bool, element: ?u32) void {
    var ok = true;
    for (0..iterations) |k| {
        var env = prepare(k);
        const v = &state.v;
        if (f.bits != 16) {
            // Numbers from 1/16 to 16 and some zeros; the halves are tried at their limits.
            for (v) |*r| for (0..128 / f.bits) |i| {
                var x = random() & (signBit(f) | ((@as(u64, 1) << @intCast(f.fbits)) - 1));
                if (f.bits == 64) x &= ~@as(u64, 0xffff_ffff); // (the model's 128 bits have to do)
                x |= @as(u64, @intCast(bias(f) - 4 + @as(i32, @intCast(random() % 8)))) << @intCast(f.fbits);
                if (random() % 16 == 0) x &= signBit(f);
                if (f.bits == 32) r.s[i] = @truncate(x) else r.d[i] = x;
            };
        }
        execute(insn);
        for (0..n) |i| {
            const pair = i & ~@as(usize, 1);
            const imaginary = i & 1 == 1;
            // (re, im) times i^turns.
            const other = 2 * (element orelse pair / 2) + (@intFromBool(imaginary) ^ @as(usize, turns & 1));
            const negate = turns == 2 or (turns == 1 and !imaginary) or (turns == 3 and imaginary);
            const y = get(f, &v[2], other) ^ (if (negate) signBit(f) else 0);
            const want = if (mul)
                mulAdd(f, f, get(f, &v[0], i), get(f, &v[1], pair + (turns & 1)), y, &env)
            else
                add(f, get(f, &v[1], i), y, &env);
            ok = ok and get(f, &state.out, i) == want;
        }
        if (n * f.bits == 64) ok = ok and state.out.d[1] == 0;
        ok = ok and state.fpsr == env.flags;
    }
    check(ok);
}

const Scalar = union(enum) {
    /// Signed? Of how many bits?
    to_int: struct { bool, u8 },
    from_int: struct { bool, u8 },
    move_out,
    move_in,
    /// FCMPE? With zero?
    compare: struct { bool, bool },
    /// FCCMPE?
    conditional: bool,
    select,
    js,
};

/// NZCV of a comparison.
fn flagsOf(a: Value, b: Value, signals: bool, env: *Env) u64 {
    for ([_]Value{ a, b }) |v| {
        if (v.kind == .signaling or (v.kind == .quiet and signals)) env.flags |= ioc;
    }
    for ([_]Value{ a, b }) |v| if (v.kind == .signaling or v.kind == .quiet) return 0b0011 << 28;
    if (order(a) == order(b)) return 0b0110 << 28;
    return if (order(a) < order(b)) 0b1000 << 28 else 0b0010 << 28;
}

fn scalar(comptime insn: []const u8, what: Scalar) void {
    var ok = true;
    for (0..iterations) |k| {
        var env = prepare(k);
        const v = &state.v;
        // Often small integers, and equal operands.
        if (k % 2 == 0) state.x[1] = @bitCast(@as(i64, @bitCast(state.x[1])) >> @intCast(44 + k % 20));
        if (k % 8 == 0) v[2].h[0] = v[1].h[0];
        if (what == .js) v[1].d[0] = someDouble(k);
        const x = v[1].h[0];
        const y = v[2].h[0];
        var out: ?u64 = null; // else V0 stays
        var x_out = state.x[0];
        var nzcv = state.nzcv;
        const equal = nzcv >> 30 & 1 == 1;
        execute(insn); // (puts the flags it gives in the place of those it got)
        switch (what) {
            .to_int => |t| x_out = toInteger(take(half, x, &env), t[0], t[1], &env),
            .from_int => |t| {
                const all = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - t[1]);
                const n = state.x[1] & all;
                const negative = t[0] and n > all >> 1;
                out = round(half, negative, if (negative) (0 -% n) & all else n, 0, &env);
            },
            .move_out => x_out = x,
            .move_in => out = state.x[1] & 0xffff,
            .compare => |t| nzcv = flagsOf(take(half, x, &env), take(half, if (t[1]) 0 else y, &env), t[0], &env),
            .conditional => |signals| nzcv = if (equal) 9 << 28 else flagsOf(take(half, x, &env), take(half, y, &env), signals, &env),
            .select => out = if (equal) y else x,
            .js => {
                const a = take(double, v[1].d[0], &env);
                x_out = 0;
                nzcv = 0;
                if (a.kind != .finite) {
                    env.flags |= ioc;
                } else {
                    // The low 64 bits of the magnitude's integer part, and whether there is more.
                    const n = if (@abs(a.e) >= 64) 0 else if (a.e >= 0) a.m << @intCast(a.e) else a.m >> @intCast(-a.e);
                    const far = a.e >= 11;
                    const rest = a.e < 0 and (if (a.e <= -64) a.m != 0 else n << @intCast(-a.e) != a.m);
                    x_out = @as(u32, @truncate(if (a.negative) 0 -% n else n));
                    if ((far and a.m != 0) or n > @as(u64, 0x7fff_ffff) + @intFromBool(a.negative)) {
                        env.flags |= ioc;
                    } else if (rest) {
                        env.flags |= ixc;
                    } else if (a.m != 0 or !a.negative) nzcv = 0b0100 << 28;
                }
            },
        }
        const d: [2]u64 = if (out) |r| .{ r, 0 } else v[0].d;
        ok = ok and state.out.d[0] == d[0] and state.out.d[1] == d[1] and state.x_out == x_out and state.nzcv == nzcv and state.fpsr == env.flags;
    }
    check(ok);
}

/// Doubles for FJCVTZS: integers, with a fraction, around 2^31 and 2^32, and any.
fn someDouble(k: usize) u64 {
    const r = random();
    const sign = r & 1 << 63;
    const top: u64 = switch (k % 5) {
        0 => r >> 12 & 31, // below 2^32, with a fraction
        1 => 30 + (r >> 12 & 3),
        2 => 52 + (r >> 12 & 63),
        3 => return ([8]u64{ 0, 1 << 63, 1, 0x7ff0_0000_0000_0000, 0x7ff8_0000_0000_0000, 0x41df_ffff_ffc0_0000, 0xc1e0_0000_0000_0000, 0x41e0_0000_0000_0000 })[r >> 8 & 7],
        else => r >> 12 & 31,
    };
    var fraction = random() >> 12;
    if (k % 5 == 4) fraction &= ~((@as(u64, 1) << @intCast(52 - top)) - 1); // an integer
    return sign | (1023 + top) << 52 | fraction;
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    rt.print("fp16 FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
