//! Bare-metal exception test: with the MMU on, provokes synchronous exceptions at EL1 and at
//! EL0 (translation, also across a page boundary, permission, access flag and alignment
//! faults, instruction aborts, undefined and trapped instructions, BRK, HVC without a
//! hypervisor, a misaligned PC) and
//! checks the vector, ESR_EL1, ELR_EL1 and FAR_EL1 of each. The handler steps over the
//! faulting instruction, or fixes the cause and retries it. It prints `faults ok` or
//! `faults FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [4]rt.Table align(4096) = undefined;
var user_stack: [4096]u8 align(4096) = undefined;
/// Read-only at EL0, read-write at EL1.
var shared: [4096]u8 align(4096) = undefined;
/// Mapped at `lazy_va` without the access flag; the handler sets it.
var lazy: [4096]u8 align(4096) = undefined;
var secret: u64 = 0x5ec2e7;

/// The test's bookkeeping, on a page of its own that EL0 may write too.
var t: extern struct {
    /// What the handler saw last.
    seen: Seen,
    /// How the handler resumes: skip the instruction, retry it, or return to the caller (for
    /// jumps to bad addresses: X30 holds the return address).
    resume_mode: Resume,
    case: u32,
    failures: u32,
    /// The failed cases (EL0 can't print).
    failed: [32]u32,
} align(4096) = undefined;

const Seen = extern struct { vector: u64, esr: u64, elr: u64, far: u64, count: u32 };
const Resume = enum(u32) { skip, retry, ret };

const lazy_va = 0x8000_0000;
const unmapped = 0x1_0000_0000;
const uart_unaligned = 0x0900_0002;

// Fault status codes (level 3 unless stated).
const translation_l1 = 0b000101;
const translation_l3 = 0b000111;
const access_flag = 0b001011;
const permission = 0b001111;
const alignment = 0b100001;

var lazy_desc: *u64 = undefined;

export fn main() void {
    @memset(std.mem.asBytes(&t), 0);
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    space.map(@intFromPtr(&user_stack), @intFromPtr(&user_stack), 3, rt.normal | rt.el0 | rt.uxn | rt.pxn);
    space.map(@intFromPtr(&t), @intFromPtr(&t), 3, rt.normal | rt.el0 | rt.uxn | rt.pxn);
    space.map(@intFromPtr(&shared), @intFromPtr(&shared), 3, rt.normal | rt.el0 | rt.read_only | rt.uxn | rt.pxn);
    space.map(lazy_va, @intFromPtr(&lazy), 3, rt.normal | rt.uxn | rt.pxn | rt.no_af);
    lazy_desc = space.entry(lazy_va, 3);
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));
    el1();
    rt.enterEl0(@intFromPtr(&el0), @intFromPtr(&user_stack) + user_stack.len);
}

fn el1() void {
    const cur = rt.sync_el1;
    // Data aborts: an unmapped VA (level 1), a write to the read-only image, a load with EL0's
    // permissions (LDTR) from kernel data.
    expect(load(unmapped), cur, 0x25, translation_l1, unmapped);
    expect(store(@intFromPtr(&check), 1), cur, 0x25, permission | 1 << 6, @intFromPtr(&check));
    expect(loadUnprivileged(@intFromPtr(&secret)), cur, 0x25, permission, @intFromPtr(&secret));
    // Alignment: unaligned Device accesses fault; with SCTLR_EL1.A set, Normal ones too.
    expect(load(uart_unaligned), cur, 0x25, alignment, uart_unaligned);
    const odd = @intFromPtr(&shared) + 1;
    expectNone(load(odd));
    rt.write("sctlr_el1", rt.read("sctlr_el1") | 1 << 1);
    rt.isb();
    expect(load(odd), cur, 0x25, alignment, odd);
    rt.write("sctlr_el1", rt.read("sctlr_el1") & ~@as(u64, 1 << 1));
    rt.isb();
    expectNone(load(odd));

    // The access flag: the handler sets it and the load is retried.
    @as(*volatile u64, @ptrCast(&lazy)).* = 0x1a2b;
    t.resume_mode = .retry;
    const before = t.seen.count;
    const v = asm volatile ("ldr %[v], [%[a]]"
        : [v] "=r" (-> u64),
        : [a] "r" (lazy_va),
        : .{ .memory = true });
    t.resume_mode = .skip;
    expect(before, cur, 0x25, access_flag, lazy_va);
    check(v == 0x1a2b and lazy_desc.* & rt.af != 0);
    // A load that crosses into an unmapped page: FAR points into that page (the first byte
    // of it), so an OS maps the right page in.
    expect(load(lazy_va + 0xffe), cur, 0x25, translation_l3, lazy_va + 0x1000);

    // Instructions: UDF, BRK, HVC (no hypervisor: UNDEFINED), an MSR to an EL2 register.
    expect(insn(".word 0"), cur, 0x00, 0, null);
    expect(insn("brk #0x123"), cur, 0x3c, 0x123, null);
    expect(insn("hvc #0"), cur, 0x00, 0, null);
    expect(insn("msr vbar_el2, xzr"), cur, 0x00, 0, null);
    // SVC from EL1 to the current EL vector, returning after it.
    expect(insn("svc #7"), cur, 0x15, 7, null);

    // Instruction aborts: a branch to kernel data (PXN) and to an unmapped VA; a misaligned PC.
    t.resume_mode = .ret;
    expect(jump(@intFromPtr(&secret)), cur, 0x21, permission, @intFromPtr(&secret));
    expect(jump(unmapped), cur, 0x21, translation_l1, unmapped);
    expect(jump(@intFromPtr(&check) + 2), cur, 0x22, 0, @intFromPtr(&check) + 2);
    t.resume_mode = .skip;
}

// The EL0 task.

fn el0() callconv(.c) noreturn {
    const low = rt.sync_el0;
    expect(load(@intFromPtr(&secret)), low, 0x24, permission, @intFromPtr(&secret));
    expectNone(load(@intFromPtr(&shared)));
    expect(store(@intFromPtr(&shared), 1), low, 0x24, permission | 1 << 6, @intFromPtr(&shared));
    expect(load(unmapped), low, 0x24, translation_l1, unmapped);
    // System registers: EL1's are UNDEFINED, CTR_EL0 and DC ZVA trap while SCTLR_EL1.UCT and
    // DZE are clear, TPIDR_EL0 is fine.
    expect(insn("mrs x0, sctlr_el1"), low, 0x00, 0, null);
    // The trap syndromes: Op0, Op2, Op1, CRn, Rt, CRm and the direction (1 = read).
    expect(insn("mrs x0, ctr_el0"), low, 0x18, 3 << 20 | 1 << 17 | 3 << 14 | 0 << 10 | 0 << 5 | 0 << 1 | 1, null);
    expect(insn("dc zva, x0"), low, 0x18, 1 << 20 | 1 << 17 | 3 << 14 | 7 << 10 | 0 << 5 | 4 << 1 | 0, null);
    expect(insn("msr daifset, #2"), low, 0x18, 0 << 20 | 6 << 17 | 3 << 14 | 4 << 10 | 31 << 5 | 2 << 1 | 0, null);
    expectNone(insn("msr tpidr_el0, xzr"));
    expect(insn("svc #1"), low, 0x15, 1, null);
    // Instruction aborts: the read-only shared page and kernel data are not executable at EL0.
    t.resume_mode = .ret;
    expect(jump(@intFromPtr(&shared)), low, 0x20, permission, @intFromPtr(&shared));
    expect(jump(@intFromPtr(&secret)), low, 0x20, permission, @intFromPtr(&secret));
    t.resume_mode = .skip;
    // Done: SVC #0 ends the test.
    asm volatile ("svc #0");
    unreachable;
}

// Probes. Each returns the handler's count of exceptions before it, so `expect` can tell
// whether exactly one was taken.

fn load(addr: u64) u32 {
    const before = t.seen.count;
    _ = asm volatile ("ldr %[v:w], [%[a]]"
        : [v] "=r" (-> u32),
        : [a] "r" (addr),
        : .{ .memory = true });
    return before;
}

fn loadUnprivileged(addr: u64) u32 {
    const before = t.seen.count;
    _ = asm volatile ("ldtr %[v], [%[a]]"
        : [v] "=r" (-> u64),
        : [a] "r" (addr),
        : .{ .memory = true });
    return before;
}

fn store(addr: u64, v: u8) u32 {
    const before = t.seen.count;
    asm volatile ("strb %[v:w], [%[a]]"
        :
        : [v] "r" (v),
          [a] "r" (addr),
        : .{ .memory = true });
    return before;
}

inline fn insn(comptime text: []const u8) u32 {
    const before = t.seen.count;
    asm volatile (text ::: .{ .memory = true, .x0 = true });
    return before;
}

/// Branches to `target`, which faults; the handler returns to X30.
fn jump(target: u64) u32 {
    const before = t.seen.count;
    asm volatile ("blr %[t]"
        :
        : [t] "r" (target),
        : .{ .memory = true, .x30 = true });
    return before;
}

/// Counts a case and notes it if it failed; the kernel prints the failures at the end.
fn check(ok: bool) void {
    t.case += 1;
    if (ok) return;
    if (t.failures < t.failed.len) t.failed[t.failures] = t.case;
    t.failures += 1;
}

fn report() void {
    if (t.failures == 0) return rt.print("faults ok\n");
    rt.print("faults FAIL");
    for (t.failed[0..@min(t.failures, t.failed.len)]) |c| {
        var buf: [4]u8 = .{ ' ', '0' + @as(u8, @intCast(c / 100)), '0' + @as(u8, @intCast(c / 10 % 10)), '0' + @as(u8, @intCast(c % 10)) };
        rt.print(&buf);
    }
    rt.print("\n");
}

/// One exception was taken since `before`, to `vector` with class `ec` and syndrome `iss`
/// (and FAR = `far` for aborts).
fn expect(before: u32, vector: u64, ec: u6, iss: u25, far: ?u64) void {
    const seen = &t.seen;
    check(seen.count == before + 1 and seen.vector == vector and seen.esr >> 26 == ec and
        seen.esr & (1 << 25) != 0 and seen.esr & 0x1ff_ffff == iss and (far == null or seen.far == far.?));
}

fn expectNone(before: u32) void {
    check(t.seen.count == before);
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el0 and f.class() == rt.ec_svc and f.esr & 0xffff == 0) {
        report();
        rt.halt();
    }
    const svc = f.class() == rt.ec_svc;
    t.seen = .{
        .vector = vector,
        .esr = f.esr,
        .elr = f.elr,
        // FAR is UNKNOWN for SVC: record the SVC's address instead.
        .far = if (svc) f.elr - 4 else f.far,
        .count = t.seen.count + 1,
    };
    // ELR is already past an SVC.
    if (svc) return;
    if (f.status() == access_flag and (f.class() == rt.ec_dabort or f.class() == rt.ec_dabort_lower)) {
        lazy_desc.* |= rt.af;
        rt.dsb();
    }
    switch (t.resume_mode) {
        .skip => f.elr += 4,
        .retry => {},
        .ret => f.elr = f.x[30],
    }
}
