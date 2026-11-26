//! Bare-metal test of JIT regions that go on to the next region without the dispatcher (links,
//! ir/block_cache.zig), with generated functions on code pages of their own, called through
//! function pointers (BLR and RET leave a region) from a loop on another page:
//! - a loop that calls two functions on other pages, and a loop across two pages far apart
//!   (direct branches);
//! - one of the called functions rewritten between runs (its region and the links to it go);
//! - the loop with no end on vCPU 1, which vCPU 0 makes leave with an SGI, after TLB
//!   maintenance broadcast and a rewrite of a function it calls (more than one vCPU only);
//! - the loop with no end, which the virtual timer's interrupt makes leave;
//! - at EL0 in two address spaces (ASIDs 1 and 2) where the same VA has other code: switching
//!   between them, a remapping with TLBI VAE1, and calls that remap or switch the address space
//!   on every iteration.
//! It prints `chain ok` or `chain FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

const max_cpus = 8;
const stack_size = 16 << 10;
/// Spins before a wait counts as failed.
const patience = 1 << 30;
const frequency = 62_500_000;
const ms = frequency / 1000;

var stacks: [max_cpus][stack_size]u8 align(16) = undefined;
/// Generated code (see `generate`).
var code: [n_pages][4096]u8 align(4096) = undefined;
var l1: [2]rt.Table align(4096) = undefined;
var pool: [2][4]rt.Table align(4096) = undefined;
var spaces: [2]rt.Space = undefined;
var user_stack: [4096]u8 align(4096) = undefined;

var failures: u32 = 0;
var case: u32 = 0;
/// Interrupts that ended a loop, by vCPU.
var stops: [max_cpus]u32 = @splat(0);
// vCPU 1.
var phase: u32 = 0;
var looping: u32 = 0;
var looped: u64 = 0;
var after: u64 = 0;
var finished: u32 = 0;
/// Where `sys_flip` maps `p_fb` or `p_f4` at VA 2 of A now, and which space is in use.
var flipped = false;
var current: u1 = a;

// The code pages.
const p_loop = 0; // X9 = LR; loop: BLR X2; BLR X3; X1 -= 1; until 0; RET X9
const p_f1 = 1; // X0 += 1
const p_fb = 2; // X0 += 2 (rewritten to 7 and back)
const p_f3 = 3; // X0 += 3
const p_f4 = 4; // X0 += 4
const p_flip = 5; // sys_flip, X0 += 1
const p_swap = 6; // sys_swap, X0 += 1
const p_head = 7; // loop head: X0 += 5, on to `p_tail`
const p_tail = 19; // X1 -= 1; back to `p_head` until 0
const n_pages = 20;

const iterations = 500;
const rounds = 40;

// System calls (X8), with X0-X2 as arguments.
const sys_check = 0;
const sys_use = 1;
const sys_map = 2;
const sys_flip = 3;
const sys_swap = 4;
const sys_done = 5;

const a = 0;
const b = 1;

/// The user VAs.
const user_va = 0x8000_0000;
fn va(at: u64) u64 {
    return user_va + at * 4096;
}

fn check(ok: bool) void {
    case += 1;
    if (ok) return;
    if (failures == 0) rt.print("chain FAIL");
    failures += 1;
    var buf: [3]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 10)), '0' + @as(u8, @intCast(case % 10)) };
    rt.print(&buf);
}

fn load(p: *const u32) u32 {
    return asm volatile ("ldar %[v:w], [%[p]]"
        : [v] "=r" (-> u32),
        : [p] "r" (p),
        : .{ .memory = true });
}

fn store(p: *u32, v: u32) void {
    asm volatile ("stlr %[v:w], [%[p]]"
        :
        : [v] "r" (v),
          [p] "r" (p),
        : .{ .memory = true });
}

fn waitFor(p: *const u32, v: u32) bool {
    var spins: u64 = 0;
    while (load(p) < v) : (spins += 1) {
        if (spins == patience) return false;
    }
    return true;
}

fn count() u64 {
    rt.isb();
    return rt.read("cntvct_el0");
}

/// Runs the loop at `at` `n` times (0: until an interrupt handler ends it) with the functions at
/// `f` and `g`, adding to X0 from 0.
fn loop(at: u64, f: u64, g: u64, n: u64) u64 {
    const run: *const fn (u64, u64, u64, u64) callconv(.c) u64 = @ptrFromInt(at);
    return run(0, n, f, g);
}

fn repeat(at: u64, f: u64, g: u64) u64 {
    var sum: u64 = 0;
    for (0..rounds) |_| sum += loop(at, f, g, iterations);
    return sum;
}

fn page(p: usize) u64 {
    return @intFromPtr(&code[p]);
}

export fn main() void {
    generate();
    rt.gicInit();
    const n = iterations;

    // Calls between regions, and a direct branch to a page far away and back.
    check(repeat(page(p_loop), page(p_f1), page(p_fb)) == rounds * n * 3);
    check(repeat(page(p_loop), page(p_f3), page(p_fb)) == rounds * n * 5);
    check(repeat(page(p_head), 0, 0) == rounds * n * 5);

    // A called function rewritten after its region ran (and was linked to).
    setAdd(p_fb, 7);
    check(repeat(page(p_loop), page(p_f1), page(p_fb)) == rounds * n * 8);
    setAdd(p_fb, 2);
    check(repeat(page(p_loop), page(p_f1), page(p_fb)) == rounds * n * 3);

    if (rt.cpuCount() > 1) smp();

    // The virtual timer's interrupt ends a loop with no end.
    rt.gicEnable(27, 0);
    rt.write("cntv_tval_el0", 2 * ms);
    rt.write("cntv_ctl_el0", 1);
    rt.enableIrqs();
    const start = count();
    const sum = loop(page(p_loop), page(p_f1), page(p_fb), 0);
    rt.disableIrqs();
    check(stops[0] == 1 and sum % 3 == 0 and sum > 0 and count() - start < 10_000 * ms);

    el0();
}

/// vCPU 1 loops without end until an SGI; vCPU 0 broadcasts TLB maintenance and rewrites a
/// function it calls meanwhile.
fn smp() void {
    check(rt.cpuOn(1, @intFromPtr(&stacks[1]) + stack_size) == rt.psci_success);
    check(waitFor(&looping, 1));
    // Let it get hot (compiled and linked).
    const t0 = count();
    while (count() - t0 < 20 * ms) {}
    rt.tlbiAll();
    asm volatile ("dsb ishst\ntlbi vmalle1is\ndsb ish\nisb" ::: .{ .memory = true });
    setAdd(p_fb, 7);
    store(&phase, 1);
    const t1 = count();
    rt.gicd(rt.gicd_sgir).* = 1 << 17 | 1;
    check(waitFor(&finished, 1));
    // Kicked out of the chain right away (generous for slow hosts).
    check(count() - t1 < 2000 * ms);
    check(stops[1] == 1 and looped > 0);
    check(after == 100 * 8);
    setAdd(p_fb, 2);
    var spins: u64 = 0;
    while (rt.psci(rt.psci_affinity_info, 1, 0, 0) != rt.affinity_off) : (spins += 1) {
        if (spins == patience) break;
    }
}

pub fn secondary() void {
    rt.gicc(rt.gicc_pmr).* = 0xf0;
    rt.gicc(rt.gicc_ctlr).* = 1;
    rt.enableIrqs();
    store(&looping, 1);
    looped = loop(page(p_loop), page(p_f1), page(p_fb), 0);
    rt.disableIrqs();
    while (load(&phase) < 1) {}
    rt.isb();
    after = loop(page(p_loop), page(p_f1), page(p_fb), 100);
    store(&finished, 1);
    _ = rt.psci(rt.psci_cpu_off, 0, 0, 0);
    rt.print("chain FAIL still on after CPU_OFF\n");
    rt.halt();
}

// EL0: the same VAs in both spaces map the loop and the functions, but VA 2 has other code in
// each, and the functions at VA 5 and 6 remap VA 2 or switch the space on every call.

fn el0() noreturn {
    spaces = .{ .init(&l1[a], &pool[a]), .init(&l1[b], &pool[b]) };
    rt.kernelMap(&spaces[a]);
    spaces[a].map(@intFromPtr(&user_stack), @intFromPtr(&user_stack), 3, rt.normal | rt.el0 | rt.uxn | rt.pxn);
    l1[b][0] = l1[a][0];
    l1[b][1] = l1[a][1];
    for ([_]u1{ a, b }) |space| {
        for ([_]u64{ p_loop, p_f1, p_flip, p_swap }) |p| remap(space, p, p);
    }
    remap(a, 2, p_fb);
    remap(b, 2, p_f3);
    rt.enableMmu(ttbr(a), 0);
    rt.enterEl0(@intFromPtr(&driver), @intFromPtr(&user_stack) + user_stack.len);
}

fn driver() callconv(.c) noreturn {
    const n = iterations;
    use(a);
    ucheck(repeat(va(p_loop), va(p_f1), va(2)) == rounds * n * 3);
    use(b);
    ucheck(repeat(va(p_loop), va(p_f1), va(2)) == rounds * n * 4);
    var sum: u64 = 0;
    for (0..rounds) |_| {
        use(a);
        sum += loop(va(p_loop), va(p_f1), va(2), n);
        use(b);
        sum += loop(va(p_loop), va(p_f1), va(2), n);
    }
    ucheck(sum == rounds * n * 7);
    // VA 2 of A remapped.
    use(a);
    map(a, 2, p_f4);
    ucheck(repeat(va(p_loop), va(p_f1), va(2)) == rounds * n * 5);
    map(a, 2, p_fb);
    ucheck(repeat(va(p_loop), va(p_f1), va(2)) == rounds * n * 3);
    // Remapped on every iteration (to `p_f4`, then back to `p_fb`, ...).
    ucheck(repeat(va(p_loop), va(p_flip), va(2)) == rounds * (n * 1 + n / 2 * 4 + n / 2 * 2));
    // The space switched on every iteration (to B, then back to A, ...).
    ucheck(repeat(va(p_loop), va(p_swap), va(2)) == rounds * (n * 1 + n / 2 * 3 + n / 2 * 2));
    _ = syscall(sys_done, 0, 0, 0);
    unreachable;
}

fn ucheck(ok: bool) void {
    _ = syscall(sys_check, @intFromBool(ok), 0, 0);
}

fn use(space: u1) void {
    _ = syscall(sys_use, space, 0, 0);
}

fn map(space: u1, at: u64, code_page: u64) void {
    _ = syscall(sys_map, @as(u64, space) | at << 1, code_page, 0);
}

fn syscall(nr: u64, x0: u64, x1: u64, x2: u64) u64 {
    return asm volatile ("svc #0"
        : [ret] "={x0}" (-> u64),
        : [nr] "{x8}" (nr),
          [x0] "{x0}" (x0),
          [x1] "{x1}" (x1),
          [x2] "{x2}" (x2),
        : .{ .memory = true });
}

fn ttbr(space: u1) u64 {
    return @intFromPtr(&l1[space]) | (@as(u64, space) + 1) << 48;
}

/// Maps user VA page `at` of `space` to code page `p` (not global), dropping the old translation
/// with TLBI VAE1.
fn remap(space: u1, at: u64, p: u64) void {
    const d = spaces[space].entry(va(at), 3);
    d.* = 0;
    spaces[space].map(va(at), page(p), 3, rt.normal | rt.el0 | rt.read_only | rt.pxn | rt.not_global);
    rt.tlbi("vae1", rt.tlbiArg(va(at), @as(u16, space) + 1));
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.irq_el1) {
        const iar = rt.gicc(rt.gicc_iar).*;
        switch (iar & 0x3ff) {
            rt.spurious => return,
            27 => rt.write("cntv_ctl_el0", 0),
            else => {},
        }
        // Ends the loop (this interrupt comes once per loop).
        f.x[1] = 1;
        stops[rt.cpuIndex()] += 1;
        rt.gicc(rt.gicc_eoir).* = iar;
        return;
    }
    if (vector == rt.sync_el0 and f.class() == rt.ec_svc) {
        const x = f.x;
        switch (x[8]) {
            sys_check => check(x[0] != 0),
            sys_use => {
                current = @intCast(x[0]);
                rt.write("ttbr0_el1", ttbr(current));
            },
            sys_map => remap(@intCast(x[0] & 1), x[0] >> 1, x[1]),
            sys_flip => {
                flipped = !flipped;
                remap(a, 2, if (flipped) p_f4 else p_fb);
            },
            sys_swap => {
                current = ~current;
                rt.write("ttbr0_el1", ttbr(current));
                rt.isb();
            },
            sys_done => {
                rt.print(if (failures == 0) "chain ok\n" else "\n");
                rt.halt();
            },
            else => {},
        }
        return;
    }
    rt.print("chain FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}

// The code.

/// add x0, x0, #imm
fn addX0(imm: u12) u32 {
    return 0x9100_0000 | @as(u32, imm) << 10;
}

fn movz(rd: u5, imm: u16) u32 {
    return 0xd280_0000 | @as(u32, imm) << 5 | rd;
}

const mov_x9_lr = 0xaa1e_03e9; // mov x9, x30
const blr_x2 = 0xd63f_0040;
const blr_x3 = 0xd63f_0060;
const subs_x1 = 0xf100_0421; // subs x1, x1, #1
const ret = 0xd65f_03c0;
const ret_x9 = 0xd65f_0120;
const svc0 = 0xd400_0001;

/// b.ne from `from` to `to` (byte offsets, possibly on other pages).
fn bne(from: i64, to: i64) u32 {
    const imm: u19 = @truncate(@as(u64, @bitCast(@divExact(to - from, 4))));
    return 0x5400_0001 | @as(u32, imm) << 5;
}

/// b from `from` to `to`.
fn branch(from: i64, to: i64) u32 {
    const imm: u26 = @truncate(@as(u64, @bitCast(@divExact(to - from, 4))));
    return 0x1400_0000 | @as(u32, imm);
}

fn put(p: usize, insns: []const u32) void {
    for (insns, 0..) |insn, i| @as(*volatile u32, @ptrCast(@alignCast(&code[p][4 * i]))).* = insn;
}

fn syncCode() void {
    asm volatile (
        \\ dsb ish
        \\ ic iallu
        \\ dsb ish
        \\ isb
        ::: .{ .memory = true });
}

/// Rewrites the function on page `p` to add `k`.
fn setAdd(p: usize, k: u12) void {
    put(p, &.{ addX0(k), ret });
    syncCode();
}

fn generate() void {
    put(p_loop, &.{ mov_x9_lr, blr_x2, blr_x3, subs_x1, bne(16, 4), ret_x9 });
    for ([_]usize{ p_f1, p_fb, p_f3, p_f4 }, [_]u12{ 1, 2, 3, 4 }) |p, k| put(p, &.{ addX0(k), ret });
    put(p_flip, &.{ movz(8, sys_flip), svc0, addX0(1), ret });
    put(p_swap, &.{ movz(8, sys_swap), svc0, addX0(1), ret });
    const far = (p_tail - p_head) * 4096;
    put(p_head, &.{ addX0(5), branch(4, far) });
    put(p_tail, &.{ subs_x1, bne(far + 4, 0), ret });
    syncCode();
}
