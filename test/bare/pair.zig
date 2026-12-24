//! Bare-metal test of the instructions that access memory in several parts: LDP and STP of X, W,
//! S, D and Q registers, LDPSW, LD1 and ST1 of several registers, and DC ZVA. The JIT looks up
//! the TLB once for all parts, so it must notice an access that crosses into the next page, which
//! is somewhere else in physical memory. Accesses at every kind of distance from the end of a page
//! (also with the boundary between two parts and inside one), at EL1 and at EL0, in loops long
//! enough for the JIT to compile them. Then pairs whose second half is on an unmapped or read-only
//! page: FAR_EL1 is the first byte of that page, and the base register and the X registers of the
//! pair are as before. It prints `pair ok` or `pair FAIL <what>` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [8]rt.Table align(4096) = undefined;
/// The physical pages: `va` maps to `first` and `second`, `lone_va` and `fixed_va` to `first` and
/// then nothing, or `first` and `second` read-only.
var pages: extern struct {
    first: [4096]u8,
    /// Between them: what an access that goes on in physical memory reaches.
    between: [4096]u8,
    second: [4096]u8,
} align(4096) = undefined;
var user_stack: [4096]u8 align(4096) = undefined;
var failures: u32 = 0;
/// The aborts taken, and the last one's syndrome and address.
var aborts: u32 = 0;
var esr: u64 = 0;
var far: u64 = 0;

const va = 0x1_0000_1000; // the second page's VA, as below
const lone_va = 0x1_0000_4000;
const fixed_va = 0x1_0000_8000;
const rounds = 40;

/// `code` accesses `bytes` bytes from X9 on. A load leaves them in registers that `rest` stores to
/// X10 on, a store takes them from registers that `rest` loads from there.
const Op = struct { name: []const u8, bytes: u8, store: bool = false, code: []const u8, rest: []const u8 = "" };
const ops = [_]Op{
    .{ .name = "ldp x", .bytes = 16, .code = "ldp x11, x12, [x9]", .rest = "str x11, [x10]\nstr x12, [x10, #8]" },
    .{ .name = "ldp over its base", .bytes = 16, .code = "ldp x9, x12, [x9]", .rest = "str x9, [x10]\nstr x12, [x10, #8]" },
    .{ .name = "ldp w", .bytes = 8, .code = "ldp w11, w12, [x9], #8", .rest = "str w11, [x10]\nstr w12, [x10, #4]" },
    .{ .name = "ldpsw", .bytes = 8, .code = "ldpsw x11, x12, [x9]", .rest = "ror x12, x12, #32\norr x11, x11, x12\nstr x11, [x10]" },
    .{ .name = "ldp s", .bytes = 8, .code = "ldp s0, s1, [x9]", .rest = "str s0, [x10]\nstr s1, [x10, #4]" },
    .{ .name = "ldp d", .bytes = 16, .code = "sub x9, x9, #16\nldp d0, d1, [x9, #16]!", .rest = "str d0, [x10]\nstr d1, [x10, #8]" },
    .{ .name = "ldp q", .bytes = 32, .code = "ldp q0, q1, [x9]", .rest = "str q0, [x10]\nstr q1, [x10, #16]" },
    .{ .name = "ld1", .bytes = 64, .code = "ld1 {v0.16b-v3.16b}, [x9]", .rest = "str q0, [x10]\nstr q1, [x10, #16]\nstr q2, [x10, #32]\nstr q3, [x10, #48]" },
    .{ .name = "stp x", .bytes = 16, .store = true, .code = "stp x11, x12, [x9]", .rest = "ldr x11, [x10]\nldr x12, [x10, #8]" },
    .{ .name = "stp w", .bytes = 8, .store = true, .code = "stp w11, w12, [x9]", .rest = "ldr w11, [x10]\nldr w12, [x10, #4]" },
    .{ .name = "stp xzr", .bytes = 16, .store = true, .code = "stp xzr, xzr, [x9]" },
    .{ .name = "stp x, xzr", .bytes = 16, .store = true, .code = "stp x11, xzr, [x9]", .rest = "ldr x11, [x10]" },
    .{ .name = "stp s", .bytes = 8, .store = true, .code = "stp s0, s1, [x9]", .rest = "ldr s0, [x10]\nldr s1, [x10, #4]" },
    .{ .name = "stp d", .bytes = 16, .store = true, .code = "stp d0, d1, [x9]", .rest = "ldr d0, [x10]\nldr d1, [x10, #8]" },
    .{ .name = "stp q", .bytes = 32, .store = true, .code = "stp q0, q1, [x9]", .rest = "ldr q0, [x10]\nldr q1, [x10, #16]" },
    .{ .name = "st1", .bytes = 48, .store = true, .code = "st1 {v0.16b-v2.16b}, [x9]", .rest = "ldr q0, [x10]\nldr q1, [x10, #16]\nldr q2, [x10, #32]" },
    .{ .name = "dc zva", .bytes = 64, .store = true, .code = "dc zva, x9" },
};

export fn main() void {
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    const flags = rt.normal | rt.el0 | rt.uxn | rt.pxn;
    space.map(va - 4096, @intFromPtr(&pages.first), 3, flags);
    space.map(va, @intFromPtr(&pages.second), 3, flags);
    space.map(lone_va - 4096, @intFromPtr(&pages.first), 3, flags);
    space.map(fixed_va - 4096, @intFromPtr(&pages.first), 3, flags);
    space.map(fixed_va, @intFromPtr(&pages.second), 3, flags | rt.read_only);
    space.map(@intFromPtr(&user_stack), @intFromPtr(&user_stack), 3, flags);
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));
    // CPACR_EL1.FPEN, and SCTLR_EL1.DZE for DC ZVA at EL0.
    rt.write("cpacr_el1", 3 << 20);
    rt.write("sctlr_el1", rt.read("sctlr_el1") | 1 << 14);
    rt.isb();

    @memset(&pages.between, 0x5e);
    report("el1", run());
    faults();
    rt.enterEl0(@intFromPtr(&task), @intFromPtr(&user_stack) + user_stack.len);
}

/// At EL0, which can't write the program's variables.
fn task() callconv(.c) noreturn {
    asm volatile ("svc #0"
        :
        : [wrong] "{x0}" (run()),
    );
    unreachable;
}

/// The instructions that went wrong, a bit each.
fn run() u64 {
    var wrong: u64 = 0;
    inline for (ops, 0..) |op, i| if (!try_(op)) {
        wrong |= 1 << i;
    };
    return wrong;
}

/// The 128 bytes around the page boundary.
const half = 64;

noinline fn try_(comptime op: Op) bool {
    var ok = true;
    var buf: [64]u8 align(16) = undefined;
    const n: u64 = op.bytes;
    const zva = comptime std.mem.eql(u8, op.name, "dc zva");
    // How many of the bytes are on the first page.
    const befores = if (zva) [_]u64{ n, 0 } else [_]u64{ n, n / 2, n / 2 + 1, n - 1, 1, 0, 8 };
    for (0..rounds) |round| for (befores) |before| {
        const at = va - before;
        for (0..half) |i| {
            byte(va - half + i).* = pattern(round, i);
            byte(va + i).* = pattern(round, half + i);
        }
        for (&buf, 0..) |*b, i| b.* = @truncate(0xa5 ^ i *% 29 +% round);
        access(op, if (zva) at + 13 else at, &buf);
        const from = half - before;
        for (0..2 * half) |i| {
            const inside = i >= from and i < from + n;
            const zero = comptime op.store and (op.rest.len == 0);
            const half_zero = comptime std.mem.eql(u8, op.name, "stp x, xzr");
            const want = if (op.store and inside)
                (if (zero or half_zero and i >= from + 8) 0 else buf[i - from])
            else
                pattern(round, i);
            if (byte(va - half + i).* != want) ok = false;
        }
        if (!op.store) for (0..n) |i| {
            var want = pattern(round, from + i);
            // LDPSW, whose halves were OR'ed: the sign of each is in the other.
            if (comptime std.mem.eql(u8, op.name, "ldpsw")) {
                if (pattern(round, from + (if (i < 4) 7 else @as(u64, 3))) >= 0x80) want = 0xff;
            }
            if (buf[i] != want) ok = false;
        };
    };
    return ok;
}

fn byte(address: u64) *volatile u8 {
    return @ptrFromInt(address);
}

fn pattern(round: u64, i: u64) u8 {
    return @truncate(i *% 37 +% round *% 11 +% 3);
}

inline fn access(comptime op: Op, at: u64, buf: *align(16) [64]u8) void {
    asm volatile (".arch_extension simd\n" ++ (if (op.store) op.rest ++ "\n" ++ op.code else op.code ++ "\n" ++ op.rest)
        :
        : [at] "{x9}" (at),
          [buf] "{x10}" (buf),
        : .{ .x9 = true, .x11 = true, .x12 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .memory = true });
}

/// Pairs that cross into a page they can't access, now and then in a loop of ones that don't.
fn faults() void {
    const translation = 0b000111;
    const permission = 0b001111;
    const write_not_read = 1 << 6;
    const load = "ldp %[a], %[b], [%[at]], #16";
    const store = "stp %[a], %[b], [%[at], #-16]!";
    // With the boundary between the halves, and inside the second one.
    inline for (.{ 8, 12 }) |before| {
        fault("fault ldp", load, lone_va, lone_va - before, 16, translation);
        fault("fault stp", store, lone_va, lone_va - before + 16, -16, translation | write_not_read);
        fault("fault stp read-only", store, fixed_va, fixed_va - before + 16, -16, permission | write_not_read);
    }
}

noinline fn fault(what: []const u8, comptime code: []const u8, page: u64, base: u64, writeback: i64, status: u64) void {
    var ok = true;
    for (1..4 * rounds + 1) |round| {
        const crossing = round % rounds == 0;
        const start = if (crossing) base else base - 64;
        const before = @as(*volatile u32, &aborts).*;
        var a: u64 = 0x1111_2222_3333_4444;
        var b: u64 = 0x5555_6666_7777_8888;
        var at = start;
        asm volatile (code
            : [a] "+r" (a),
              [b] "+r" (b),
              [at] "+r" (at),
            :
            : .{ .memory = true });
        const took = @as(*volatile u32, &aborts).* - before;
        if (!crossing) {
            if (took != 0 or at != start +% @as(u64, @bitCast(writeback))) ok = false;
        } else if (took != 1 or far != page or esr & 0x7f != status or
            at != start or a != 0x1111_2222_3333_4444 or b != 0x5555_6666_7777_8888) ok = false;
    }
    if (!ok) report(what, 1);
}

fn report(what: []const u8, wrong: u64) void {
    // Nothing but the mapped pages may have changed.
    var damage = false;
    for (&pages.between) |*b| {
        if (@as(*volatile u8, b).* != 0x5e) damage = true;
        b.* = 0x5e;
    }
    if (wrong == 0 and !damage) return;
    rt.print(if (failures == 0) "pair FAIL " else ", ");
    failures += 1;
    rt.print(what);
    for (ops, 0..) |op, i| if (wrong >> @intCast(i) & 1 != 0 and what[0] == 'e') {
        rt.print(" ");
        rt.print(op.name);
    };
    if (damage) rt.print(" the page between written");
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el0 and f.class() == rt.ec_svc) {
        report("el0", f.x[0]);
        rt.print(if (failures == 0) "pair ok\n" else "\n");
        rt.halt();
    }
    if (vector == rt.sync_el1 and f.class() == rt.ec_dabort) {
        aborts += 1;
        esr = f.esr;
        far = f.far;
        f.elr += 4;
        return;
    }
    rt.print("pair FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
