//! Bare-metal test of the instructions of ARMv8.1 to ARMv8.4 that the engine has (but for the LSE
//! atomics and CRC32: lse.zig), each on corner cases and random values against a software model,
//! often enough for the JIT:
//! - the rounding doubling multiply-accumulates (FEAT_RDM: SQRDMLAH, SQRDMLSH) and the dot products
//!   (FEAT_DotProd: SDOT, UDOT), as vectors, scalars and by element, with FPSR.QC;
//! - the flag instructions (FEAT_FlagM: CFINV, RMIF, SETF8, SETF16);
//! - the load-acquires and store-releases of FEAT_LRCPC and FEAT_LRCPC2 (LDAPR, LDAPUR, STLUR),
//!   in every size and extension; with more than one vCPU also as message passing;
//! - DC CVAP (FEAT_DPB);
//! - the ID registers name each of them.
//! It prints `armv84 ok` or `armv84 FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

/// The assembler's level (the compiler's own code stays at ARMv8.0 without FP).
const arch = ".arch armv8.4-a\n";
const iterations = 300;
/// Spins before a wait counts as failed.
const patience = 1 << 30;

var case: u32 = 0;
var failures: u32 = 0;
var stack: [16 << 10]u8 align(16) = undefined;

fn check(ok: bool) void {
    case += 1;
    if (ok) return;
    if (failures == 0) rt.print("armv84 FAIL");
    failures += 1;
    const buf: [3]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 10)), '0' + @as(u8, @intCast(case % 10)) };
    rt.print(&buf);
}

var seed: u64 = 0x9e37_79b9_7f4a_7c15;

fn random() u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

export fn main() void {
    const isar0 = rt.read("id_aa64isar0_el1");
    const isar1 = rt.read("id_aa64isar1_el1");
    check(isar0 >> 28 & 15 == 1 and isar0 >> 44 & 15 == 1 and isar0 >> 52 & 15 == 1); // RDM, DP, TS
    check(isar1 & 15 == 1 and isar1 >> 20 & 15 == 2); // DPB, LRCPC
    rt.write("cpacr_el1", 3 << 20);
    rt.isb();

    inline for (.{ "sqrdmlah", "sqrdmlsh" }, .{ false, true }) |name, sub| {
        vector(name ++ " v0.8h, v1.8h, v2.8h", .{ .kind = .{ .rdm = sub }, .bits = 16, .lanes = 8 });
        vector(name ++ " v0.4h, v1.4h, v2.4h", .{ .kind = .{ .rdm = sub }, .bits = 16, .lanes = 4 });
        vector(name ++ " v0.4s, v1.4s, v2.4s", .{ .kind = .{ .rdm = sub }, .bits = 32, .lanes = 4 });
        vector(name ++ " v0.2s, v1.2s, v2.2s", .{ .kind = .{ .rdm = sub }, .bits = 32, .lanes = 2 });
        vector(name ++ " h0, h1, h2", .{ .kind = .{ .rdm = sub }, .bits = 16, .lanes = 1 });
        vector(name ++ " s0, s1, s2", .{ .kind = .{ .rdm = sub }, .bits = 32, .lanes = 1 });
        vector(name ++ " v0.8h, v1.8h, v2.h[5]", .{ .kind = .{ .rdm = sub }, .bits = 16, .lanes = 8, .element = 5 });
        vector(name ++ " v0.4s, v1.4s, v2.s[2]", .{ .kind = .{ .rdm = sub }, .bits = 32, .lanes = 4, .element = 2 });
        vector(name ++ " h0, h1, v2.h[6]", .{ .kind = .{ .rdm = sub }, .bits = 16, .lanes = 1, .element = 6 });
        vector(name ++ " s0, s1, v2.s[1]", .{ .kind = .{ .rdm = sub }, .bits = 32, .lanes = 1, .element = 1 });
    }
    inline for (.{ "sdot", "udot" }, .{ true, false }) |name, signed| {
        vector(name ++ " v0.4s, v1.16b, v2.16b", .{ .kind = .{ .dot = signed }, .bits = 32, .lanes = 4 });
        vector(name ++ " v0.2s, v1.8b, v2.8b", .{ .kind = .{ .dot = signed }, .bits = 32, .lanes = 2 });
        inline for (0..4) |i| {
            const element: [1]u8 = .{'0' + i};
            vector(name ++ " v0.4s, v1.16b, v2.4b[" ++ element ++ "]", .{ .kind = .{ .dot = signed }, .bits = 32, .lanes = 4, .element = i });
        }
        vector(name ++ " v0.2s, v1.8b, v2.4b[1]", .{ .kind = .{ .dot = signed }, .bits = 32, .lanes = 2, .element = 1 });
    }

    flag("cfinv", .cfinv);
    flag("setf8 %[x:w]", .{ .setf = 8 });
    flag("setf16 %[x:w]", .{ .setf = 16 });
    flag("rmif %[x], #0, #15", .{ .rmif = .{ 0, 15 } });
    flag("rmif %[x], #28, #9", .{ .rmif = .{ 28, 9 } });
    flag("rmif %[x], #61, #6", .{ .rmif = .{ 61, 6 } });
    flag("rmif %[x], #63, #15", .{ .rmif = .{ 63, 15 } });

    acquire("ldapr %[v], [%[p]]", 0, 8, .none);
    acquire("ldapr %[v:w], [%[p]]", 0, 4, .none);
    acquire("ldaprh %[v:w], [%[p]]", 0, 2, .none);
    acquire("ldaprb %[v:w], [%[p]]", 0, 1, .none);
    acquire("ldapur %[v], [%[p], #-256]", -256, 8, .none);
    acquire("ldapur %[v:w], [%[p], #252]", 252, 4, .none);
    acquire("ldapurh %[v:w], [%[p], #-2]", -2, 2, .none);
    acquire("ldapurb %[v:w], [%[p], #255]", 255, 1, .none);
    acquire("ldapursb %[v], [%[p], #3]", 3, 1, .x);
    acquire("ldapursb %[v:w], [%[p], #-7]", -7, 1, .w);
    acquire("ldapursh %[v], [%[p], #6]", 6, 2, .x);
    acquire("ldapursh %[v:w], [%[p], #-256]", -256, 2, .w);
    acquire("ldapursw %[v], [%[p], #12]", 12, 4, .x);
    release("stlur %[v], [%[p], #-256]", -256, 8);
    release("stlur %[v:w], [%[p], #8]", 8, 4);
    release("stlurh %[v:w], [%[p], #254]", 254, 2);
    release("stlurb %[v:w], [%[p], #-1]", -1, 1);

    // A no-op that leaves memory and registers alone.
    const before = bytes;
    for (0..iterations) |_| asm volatile (arch ++ "dc cvap, %[p]"
        :
        : [p] "r" (&bytes[256]),
        : .{ .memory = true });
    check(std.mem.eql(u8, &before, &bytes));

    if (rt.cpuCount() > 1) messages();

    rt.print(if (failures == 0) "armv84 ok\n" else "\n");
    rt.halt();
}

// Vectors.

const Vector = struct {
    kind: union(enum) {
        /// The products subtracted?
        rdm: bool,
        /// Signed?
        dot: bool,
    },
    /// Of a result's lane, and how many (the rest of V0 is cleared).
    bits: u6,
    lanes: u32,
    /// The lane of V2 for every lane, else each its own.
    element: ?u32 = null,
};

const Q = extern union { d: [2]u64, s: [4]i32, h: [8]i16, b: [16]u8 };
const Operands = extern struct { v: [3]Q, out: Q, fpsr: u64 };

fn vector(comptime insn: []const u8, comptime what: Vector) void {
    var ok = true;
    var o: Operands align(16) = undefined;
    for (0..iterations) |_| {
        for (&o.v) |*v| for (&v.d) |*x| {
            x.* = random();
        };
        // Half of the lanes are corner cases.
        for (&o.v) |*v| for (&v.h) |*x| {
            const r = random();
            if (r & 1 == 0) x.* = ([8]i16{ -0x8000, 0x7fff, 0, -1, 1, 0x4000, -0x4000, -0x8000 })[@intCast(r >> 1 & 7)];
        };
        asm volatile (arch ++ "ldp q0, q1, [%[o]]\nldr q2, [%[o], #32]\nmsr fpsr, xzr\n" ++ insn ++
                "\nstr q0, [%[o], #48]\nmrs x9, fpsr\nstr x9, [%[o], #64]"
            :
            : [o] "r" (&o),
            : .{ .v0 = true, .v1 = true, .v2 = true, .x9 = true, .fpsr = true, .memory = true });
        var want: Q = .{ .d = .{ 0, 0 } };
        var saturated = false;
        for (0..what.lanes) |i| {
            const j = what.element orelse i;
            switch (what.kind) {
                .dot => |signed| {
                    var sum: u32 = @bitCast(o.v[0].s[i]);
                    for (0..4) |k| {
                        const x = o.v[1].b[4 * i + k];
                        const y = o.v[2].b[4 * j + k];
                        sum +%= if (signed) @bitCast(@as(i32, @as(i8, @bitCast(x))) * @as(i8, @bitCast(y))) else @as(u32, x) * y;
                    }
                    want.s[i] = @bitCast(sum);
                },
                .rdm => |sub| if (what.bits == 16) {
                    want.h[i] = @truncate(rounded(o.v[0].h[i], o.v[1].h[i], o.v[2].h[j], 16, sub, &saturated));
                } else {
                    want.s[i] = @truncate(rounded(o.v[0].s[i], o.v[1].s[i], o.v[2].s[j], 32, sub, &saturated));
                },
            }
        }
        ok = ok and o.out.d[0] == want.d[0] and o.out.d[1] == want.d[1] and
            o.fpsr == @as(u64, @intFromBool(saturated)) << 27;
    }
    check(ok);
}

/// acc + (a * b) / 2^(bits - 1), rounded half up and then saturated.
fn rounded(acc: i64, a: i64, b: i64, comptime bits: u6, sub: bool, saturated: *bool) i64 {
    const unit = @as(i64, 1) << (bits - 1);
    const product = if (sub) -(a * b) else a * b;
    const v = acc * unit + product + unit / 2 >> (bits - 1);
    if (v >= unit or v < -unit) saturated.* = true;
    return @max(@min(v, unit - 1), -unit);
}

// Flags.

const Flag = union(enum) { cfinv, setf: u6, rmif: struct { u6, u4 } };

fn flag(comptime insn: []const u8, comptime what: Flag) void {
    var ok = true;
    for (0..iterations) |k| {
        // Few bits set often, for Z, and what lies around the 8 and 16 bits.
        const x = switch (k % 4) {
            0 => random(),
            1 => random() & 0x1_8180,
            2 => @as(u64, 1) << @intCast(random() & 63),
            else => random() & random() & random(),
        };
        const old: u4 = @truncate(random() >> 7);
        const got = asm volatile (arch ++ "msr nzcv, %[old]\n" ++ insn ++ "\nmrs %[got], nzcv"
            : [got] "=r" (-> u64),
            : [old] "r" (@as(u64, old) << 28),
              [x] "r" (x),
            : .{ .nzcv = true });
        const want: u4 = switch (what) {
            .cfinv => if (old & 2 != 0) old - 2 else old + 2,
            .setf => |bits| blk: {
                const top = x >> (bits - 1) & 1;
                const over = x >> bits & 1;
                var f: u4 = old & 2;
                if (top == 1) f |= 8;
                if (x % (@as(u64, 1) << bits) == 0) f |= 4;
                if (top != over) f |= 1;
                break :blk f;
            },
            .rmif => |r| blk: {
                var f: u4 = 0;
                for (0..4) |i| {
                    const bit: u3 = @intCast(i);
                    const from = if (r[1] >> @as(u2, @intCast(bit)) & 1 == 1) x >> @intCast((@as(u32, r[0]) + bit) % 64) else old >> @as(u2, @intCast(bit));
                    f |= @as(u4, @intCast(from & 1)) << @as(u2, @intCast(bit));
                }
                break :blk f;
            },
        };
        ok = ok and got == @as(u64, want) << 28;
    }
    check(ok);
}

// Loads and stores.

/// The accesses are aligned, around the middle.
var bytes: [512]u8 align(16) = @splat(0);

const Extend = enum { none, w, x };

fn acquire(comptime insn: []const u8, comptime offset: i32, comptime size: u32, comptime extend: Extend) void {
    var ok = true;
    for (0..iterations) |_| {
        const p: [*]u8 = bytes[256 - @as(usize, @intCast(@mod(offset, @as(i32, size)))) ..].ptr;
        const at = @intFromPtr(p) +% @as(usize, @bitCast(@as(i64, offset)));
        const value = random();
        for (0..size) |k| @as(*volatile u8, @ptrFromInt(at + k)).* = @truncate(value >> @intCast(8 * k));
        const got = asm volatile (arch ++ insn
            : [v] "=r" (-> u64),
            : [p] "r" (p),
            : .{ .memory = true });
        const shift: u6 = @intCast(64 - 8 * size);
        const want = switch (extend) {
            .none => value << shift >> shift,
            .x => @as(u64, @bitCast(@as(i64, @bitCast(value << shift)) >> shift)),
            .w => @as(u64, @bitCast(@as(i64, @bitCast(value << shift)) >> shift)) & 0xffff_ffff,
        };
        ok = ok and got == want;
    }
    check(ok);
}

fn release(comptime insn: []const u8, comptime offset: i32, comptime size: u32) void {
    var ok = true;
    for (0..iterations) |_| {
        const p: [*]u8 = bytes[256 - @as(usize, @intCast(@mod(offset, @as(i32, size)))) ..].ptr;
        const at = @intFromPtr(p) +% @as(usize, @bitCast(@as(i64, offset)));
        const value = random();
        // The bytes around stay.
        const low = at - 1;
        for (0..size + 2) |k| {
            if (low + k < @intFromPtr(&bytes) + bytes.len and low + k >= @intFromPtr(&bytes)) @as(*volatile u8, @ptrFromInt(low + k)).* = 0x5a;
        }
        asm volatile (arch ++ insn
            :
            : [v] "r" (value),
              [p] "r" (p),
            : .{ .memory = true });
        for (0..size + 2) |k| {
            if (low + k >= @intFromPtr(&bytes) + bytes.len or low + k < @intFromPtr(&bytes)) continue;
            const want: u8 = if (k == 0 or k == size + 1) 0x5a else @truncate(value >> @intCast(8 * (k - 1)));
            ok = ok and @as(*volatile u8, @ptrFromInt(low + k)).* == want;
        }
    }
    check(ok);
}

// Message passing between two vCPUs.

const rounds = 200_000;
/// On cache lines of their own.
var message: [32]u64 align(128) = @splat(0);
var wrong: u64 = 1;

/// vCPU 0 writes a number and then, with STLUR, that it is there; vCPU 1 reads the second with
/// LDAPR or LDAPUR and then the first, which must be as new.
fn messages() void {
    check(rt.cpuOn(1, @intFromPtr(&stack) + stack.len) == rt.psci_success);
    const data: *volatile u64 = &message[0];
    for (1..rounds + 1) |k| {
        data.* = k;
        asm volatile (arch ++ "stlur %[k], [%[p], #8]"
            :
            : [k] "r" (k),
              [p] "r" (&message[15]),
            : .{ .memory = true });
    }
    var spins: u64 = 0;
    while (rt.psci(rt.psci_affinity_info, 1, 0, 0) != rt.affinity_off) : (spins += 1) {
        if (spins == patience) break;
    }
    check(@as(*volatile u64, &wrong).* == 0);
}

pub fn secondary() void {
    const data: *volatile u64 = &message[0];
    var bad: u64 = 0;
    var spins: u64 = 0;
    while (spins < patience) : (spins += 1) {
        const seen = if (spins & 1 == 0) asm volatile (arch ++ "ldapr %[v], [%[p]]"
            : [v] "=r" (-> u64),
            : [p] "r" (&message[16]),
            : .{ .memory = true }) else asm volatile (arch ++ "ldapur %[v], [%[p], #-8]"
            : [v] "=r" (-> u64),
            : [p] "r" (&message[17]),
            : .{ .memory = true });
        if (data.* < seen) bad += 1;
        if (seen == rounds) break;
    } else bad += 1;
    @as(*volatile u64, &wrong).* = bad;
    rt.dsb();
    _ = rt.psci(rt.psci_cpu_off, 0, 0, 0);
    rt.halt();
}

pub fn exception(f: *rt.Frame, vector_: u64) void {
    rt.print("armv84 FAIL exception ");
    rt.printHex(vector_);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
