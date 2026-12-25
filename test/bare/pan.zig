//! Bare-metal test of PSTATE.PAN (FEAT_PAN, FEAT_PAN2): while it is set, EL1's loads and stores to
//! pages that EL0 may access take permission faults. In a loop, so that JIT code does it too:
//! - every kind of access (plain, pair, exclusive, atomic, SIMD, DC ZVA) to such a page, through
//!   both halves of the VA space: allowed with PAN clear, right after that a fault with it set,
//!   allowed again with it clear; LDTR and STTR, and what only EL1 may access, always work;
//! - an access from a page of EL1's into one of EL0's;
//! - AT S1E1RP and S1E1WP look at PAN, AT S1E1R doesn't;
//! - MSR PAN with an immediate and a register, MRS PAN;
//! - exceptions set PAN if SCTLR_EL1.SPAN is 0 and leave it alone if it is 1; SPSR_EL1 has the one
//!   from before, and ERET brings it back;
//! - at EL0, PAN changes nothing, and MSR and MRS of it are UNDEFINED.
//! It prints `pan ok` or `pan FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [4]rt.Table align(4096) = undefined;
/// Mapped next to each other at `pages_va`: a page of EL1's, then one that EL0 may read and write.
var own: [4096]u8 align(4096) = undefined;
var user: [4096]u8 align(4096) = undefined;

const pages_va = 0x8000_0000;
const user_va = pages_va + 0x1000;
/// The same tables serve both halves.
const upper = rt.kernel_base;

const span = 1 << 23;
const pan_bit = 1 << 22;
const permission = 0b001111;
const write = 1 << 6;

var failures: u32 = 0;
/// How many exceptions EL0 took.
var step: u32 = 0;
/// What the handler saw last, and how often it was called.
var seen: extern struct { count: u32, ec: u32, iss: u32, far: u64, pan: u64, spsr: u64 } = undefined;

extern const el0_code: u8;

comptime {
    // On a page of its own: EL1 may not read it with PAN set.
    asm (
        \\ .section .data.el0, "aw"
        \\ .balign 4096
        \\ .global el0_code
        \\ el0_code:
        \\   ldr x1, [x0]
        \\   str x1, [x0, #8]
        \\   svc #1
        \\   .inst 0xd500419f // msr pan, #1
        \\   svc #2
        \\   mrs x2, S3_0_C4_C2_3
        \\   svc #3
        \\ .balign 4096
        \\ .previous
    );
}

/// An access to the address in x9, with other registers x10 to x12 and v0.
const Kind = struct { code: []const u8, iss: u32 };
const kinds = [_]Kind{
    .{ .code = "ldr x10, [x9]", .iss = permission },
    .{ .code = "ldrb w10, [x9]", .iss = permission },
    .{ .code = "str x10, [x9]", .iss = permission | write },
    .{ .code = "ldp x10, x11, [x9]", .iss = permission },
    .{ .code = "stp x10, x11, [x9]", .iss = permission | write },
    .{ .code = "ldar x10, [x9]", .iss = permission },
    .{ .code = "ldxr x10, [x9]", .iss = permission },
    .{ .code = ".arch_extension lse\nldadd x10, x11, [x9]", .iss = permission | write },
    .{ .code = ".arch_extension simd\nldr q0, [x9]", .iss = permission },
    .{ .code = ".arch_extension simd\nstr q0, [x9]", .iss = permission | write },
    .{ .code = "dc zva, x9", .iss = permission | write },
};

export fn main() void {
    seen = std.mem.zeroes(@TypeOf(seen));
    var space: rt.Space = .init(&l1, &pool);
    rt.kernelMap(&space);
    // The image for EL1 only: `kernelMap` lets EL0 read it, and so not EL1 with PAN set.
    var pa: u64 = rt.ram_base;
    while (pa < rt.dataStart()) : (pa += 4096) space.map(pa, pa, 3, rt.normal | rt.read_only | rt.uxn);
    const code = @intFromPtr(&el0_code);
    space.map(code, code, 3, rt.normal | rt.read_only | rt.el0 | rt.pxn);
    space.map(pages_va, @intFromPtr(&own), 3, rt.normal | rt.uxn | rt.pxn);
    space.map(user_va, @intFromPtr(&user), 3, rt.normal | rt.el0 | rt.uxn | rt.pxn);
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));

    rt.write("cpacr_el1", 3 << 20); // FP and AdvSIMD
    rt.isb();

    // Clear at reset, and nobody sets it: SCTLR_EL1.SPAN is set.
    check(0x01, rt.read("sctlr_el1") & span != 0);
    check(0x02, pan() == 0);
    trap();
    check(0x03, seen.pan == 0 and seen.spsr & pan_bit == 0 and pan() == 0);
    // Only bit 22 counts.
    rt.write("S3_0_C4_C2_3", ~@as(u64, 0));
    check(0x04, pan() == pan_bit);
    rt.write("S3_0_C4_C2_3", ~@as(u64, pan_bit));
    check(0x05, pan() == 0);
    set(true);
    check(0x06, pan() == pan_bit);
    trap();
    check(0x07, seen.pan == pan_bit and seen.spsr & pan_bit != 0 and pan() == pan_bit);
    set(false);

    for (0..200) |_| {
        for ([_]u64{ 0, upper }) |half| round(half);
        // Exceptions set PAN with SPAN = 0, and the return from them brings the old one back.
        rt.write("sctlr_el1", rt.read("sctlr_el1") & ~@as(u64, span));
        rt.isb();
        for ([_]bool{ false, true }) |on| {
            set(on);
            const before: u64 = if (on) pan_bit else 0;
            allowed(0x50, "ldr x10, [x9]", pages_va);
            if (!on) allowed(0x51, "ldr x10, [x9]", user_va);
            trap();
            check(0x52, seen.pan == pan_bit and seen.spsr & pan_bit == before);
            check(0x53, pan() == before);
            if (on) faults(0x54, "ldr x10, [x9]", user_va, permission) else allowed(0x55, "ldr x10, [x9]", user_va);
        }
        set(false);
        rt.write("sctlr_el1", rt.read("sctlr_el1") | span);
        rt.isb();
    }

    // At EL0 with PAN set (`exception` goes on from here).
    rt.write("sctlr_el1", rt.read("sctlr_el1") & ~@as(u64, span));
    rt.isb();
    @as(*volatile u64, @ptrCast(@alignCast(&user))).* = 0x1234;
    asm volatile (
        \\ msr elr_el1, %[pc]
        \\ msr spsr_el1, %[spsr]
        \\ mov x0, %[data]
        \\ eret
        :
        : [pc] "r" (code),
          [spsr] "r" (@as(u64, pan_bit)),
          [data] "r" (@as(u64, user_va)),
        : .{ .x0 = true, .memory = true });
    unreachable;
}

/// Every kind of access through one half of the VA space.
fn round(half: u64) void {
    const page = half + user_va;
    inline for (kinds, 0..) |k, i| {
        const case = 0x10 + 4 * @as(u32, i);
        // Clear: allowed, and the fast TLB then has the page. Set: a fault even so.
        allowed(case, k.code, page);
        set(true);
        faults(case + 1, k.code, page, k.iss);
        allowed(case + 2, k.code, half + pages_va);
        allowed(case + 3, "ldtr x10, [x9]\nsttr x10, [x9]", page);
        set(false);
    }
    // The first bytes on EL1's page, the others on EL0's.
    allowed(0x40, "ldr x10, [x9]", page - 4);
    allowed(0x41, "str x10, [x9]", page - 4);
    set(true);
    const before = seen.count;
    access("ldr x10, [x9]", page - 4);
    check(0x42, seen.count == before + 1 and seen.iss == permission and seen.far == page);
    access("str x10, [x9]", page - 4);
    check(0x43, seen.count == before + 2 and seen.iss == permission | write and seen.far == page);

    // AT: S1E1R without PAN, S1E1RP and S1E1WP with it.
    const fault = 1 << 11 | permission << 1 | 1;
    check(0x44, rt.at("s1e1r", page) & 1 == 0);
    check(0x45, at("c7, c9, #0", page) == fault);
    check(0x46, at("c7, c9, #1", page) == fault);
    check(0x47, at("c7, c9, #1", half + pages_va) & 1 == 0);
    check(0x48, rt.at("s1e0r", page) & 1 == 0);
    set(false);
    check(0x49, at("c7, c9, #0", page) & 1 == 0);
    check(0x4a, at("c7, c9, #1", page) & 1 == 0);
}

/// AT S1E1RP and S1E1WP, which the assembler only knows with ARMv8.2.
inline fn at(comptime op: []const u8, va: u64) u64 {
    asm volatile ("sys #0, " ++ op ++ ", %[a]\nisb"
        :
        : [a] "r" (va),
        : .{ .memory = true });
    return rt.read("par_el1");
}

inline fn pan() u64 {
    return rt.read("S3_0_C4_C2_3");
}

/// MSR PAN, #imm.
inline fn set(on: bool) void {
    if (on) asm volatile (".inst 0xd500419f" ::: .{ .memory = true }) else asm volatile (".inst 0xd500409f" ::: .{ .memory = true });
}

inline fn trap() void {
    asm volatile ("svc #7" ::: .{ .memory = true });
}

noinline fn access(comptime code: []const u8, va: u64) void {
    asm volatile (code
        :
        : [a] "{x9}" (va),
        : .{ .memory = true, .x10 = true, .x11 = true, .x12 = true, .v0 = true });
}

fn allowed(case: u32, comptime code: []const u8, va: u64) void {
    const before = seen.count;
    access(code, va);
    check(case, seen.count == before);
}

fn faults(case: u32, comptime code: []const u8, va: u64, iss: u32) void {
    const before = seen.count;
    access(code, va);
    check(case, seen.count == before + 1 and seen.ec == rt.ec_dabort and seen.iss == iss and seen.far == va);
}

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("pan FAIL");
    failures += 1;
    if (failures > 16) return;
    rt.print(" ");
    rt.printHex(case);
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    seen = .{
        .count = seen.count + 1,
        .ec = f.class(),
        .iss = @truncate(f.esr & 0x1ff_ffff),
        .far = f.far,
        .pan = pan(),
        .spsr = f.spsr,
    };
    if (vector != rt.sync_el0) {
        // ELR is already past an SVC.
        if (f.class() != rt.ec_svc) f.elr += 4;
        return;
    }
    // EL0's exceptions, in this order: PAN is set in each, and was at EL0.
    const steps = [_]struct { ec: u32, elr: u64 }{
        .{ .ec = rt.ec_svc, .elr = 12 }, // after its load and store
        .{ .ec = rt.ec_unknown, .elr = 12 }, // MSR PAN
        .{ .ec = rt.ec_svc, .elr = 20 },
        .{ .ec = rt.ec_unknown, .elr = 20 }, // MRS PAN
        .{ .ec = rt.ec_svc, .elr = 28 },
    };
    const want = steps[step];
    check(0x60 + step, seen.pan == pan_bit and f.spsr & pan_bit != 0 and seen.ec == want.ec and
        f.elr == @intFromPtr(&el0_code) + want.elr);
    step += 1;
    if (step < steps.len and failures == 0) {
        if (f.class() != rt.ec_svc) f.elr += 4;
        return;
    }
    set(false);
    check(0x68, @as(*const volatile [2]u64, @ptrCast(@alignCast(&user)))[1] == 0x1234);
    rt.print(if (failures == 0) "pan ok\n" else "\n");
    rt.halt();
}
