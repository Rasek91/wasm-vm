//! Bare-metal test of the physically keyed block cache (ir/block_cache.zig), from EL0 like a
//! Linux process: a driver task at EL0 calls generated functions at user VAs, in loops long
//! enough for the JIT to compile them, and asks the kernel (system calls) to switch between two
//! address spaces (ASIDs 1 and 2) and to remap pages, with TLBI by VA after each change.
//! - The same VA maps different code in each ASID.
//! - The same code page at several VAs, in one ASID and in both.
//! - A function across two VA pages, whose second page is another code page, or unmapped
//!   (an instruction abort), at another VA.
//! - A loop that remaps the page it branches to (a system call) on every iteration.
//! - A page made non-executable (UXN: an instruction abort), then executable again.
//! It prints `phys ok` or `phys FAIL <case>...` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: [2]rt.Table align(4096) = undefined;
var pool: [2][4]rt.Table align(4096) = undefined;
var spaces: [2]rt.Space = undefined;
/// Generated code (see `main`).
var code: [n_pages][4096]u8 align(4096) = undefined;
var user_stack: [4096]u8 align(4096) = undefined;
var failures: u32 = 0;
var case: u32 = 0;
/// Which page `flip` maps at `flip_va` now.
var flipped = false;

/// The user VAs: one 2 MiB block of level 3 tables in each space.
const user_va = 0x8000_0000;
fn va(page: u64) u64 {
    return user_va + page * 4096;
}

// The code pages.
const p_one = 0; // loop adding 1
const p_two = 1; // loop adding 2
const p_three = 2; // loop adding 3
const p_four = 3; // loop adding 4
const p_head = 4; // loop head adding 5, continues on the next VA page
const p_tail6 = 5; // loop tail adding 6, back to the head
const p_tail7 = 6; // loop tail adding 7, back to the head
const p_flip_head = 7; // loop head: the flip system call, then on to the next VA page
const p_flip1 = 8; // loop tail adding 1
const p_flip2 = 9; // loop tail adding 2
const n_pages = 10;

/// Loop iterations per call, and calls per case (enough for the JIT to compile the loops).
const iterations = 400;
const rounds = 40;
/// What a call returns after an instruction abort.
const aborted: u64 = 0xab0;

// System calls (X8), with X0-X2 as arguments.
const sys_check = 0;
const sys_use = 1;
const sys_map = 2;
const sys_unmap = 3;
const sys_flip = 4;
const sys_done = 5;
/// `sys_map` flags.
const executable = 0;
const not_executable = 1;
const global = 2;

const a = 0;
const b = 1;

export fn main() void {
    generate();
    spaces = .{ .init(&l1[a], &pool[a]), .init(&l1[b], &pool[b]) };
    rt.kernelMap(&spaces[a]);
    // B shares the kernel's tables (the PL011 block and the image), and so the driver's code
    // and stack.
    spaces[a].map(@intFromPtr(&user_stack), @intFromPtr(&user_stack), 3, rt.normal | rt.el0 | rt.uxn | rt.pxn);
    l1[b][0] = l1[a][0];
    l1[b][1] = l1[a][1];
    rt.enableMmu(ttbr(a), 0);
    rt.enterEl0(@intFromPtr(&driver), @intFromPtr(&user_stack) + user_stack.len);
}

/// The driver, at EL0.
fn driver() callconv(.c) noreturn {
    const n = iterations;

    // The same VA, different code in each ASID; switching needs no TLBI.
    map(a, 0, p_one, executable);
    map(b, 0, p_two, executable);
    use(a);
    check(repeat(va(0)) == rounds * n * 1);
    use(b);
    check(repeat(va(0)) == rounds * n * 2);
    var sum: u64 = 0;
    for (0..rounds) |_| {
        use(a);
        sum += call(va(0));
        use(b);
        sum += call(va(0));
    }
    check(sum == rounds * n * 3);

    // One code page at two VAs of A and one of B (where A has other code).
    map(a, 1, p_three, executable);
    map(a, 2, p_three, executable);
    map(b, 3, p_three, executable);
    map(a, 3, p_four, executable);
    use(a);
    check(repeat(va(1)) == rounds * n * 3);
    check(repeat(va(2)) == rounds * n * 3);
    check(repeat(va(3)) == rounds * n * 4);
    use(b);
    check(repeat(va(3)) == rounds * n * 3);
    use(a);
    check(repeat(va(3)) == rounds * n * 4);

    // A loop across two VA pages: the head page at VA 4 in A with tail 6 after it, at VA 6 in
    // B with tail 7 after it, and at VA 9 in B with nothing after it.
    map(a, 4, p_head, executable);
    map(a, 5, p_tail6, executable);
    map(b, 6, p_head, executable);
    map(b, 7, p_tail7, executable);
    map(b, 9, p_head, executable);
    use(a);
    check(repeat(va(4)) == rounds * n * (5 + 6));
    use(b);
    check(repeat(va(6)) == rounds * n * (5 + 7));
    check(call(va(9)) == aborted);
    use(a);
    check(repeat(va(4)) == rounds * n * (5 + 6));
    // The same head page in A, global this time, at VA 10 with tail 7 after it.
    map(a, 10, p_head, global);
    map(a, 11, p_tail7, executable);
    check(repeat(va(10)) == rounds * n * (5 + 7));
    check(repeat(va(4)) == rounds * n * (5 + 6));

    // A loop that remaps the page it goes on to, every iteration (the tails add 1 and 2).
    map(a, 12, p_flip_head, executable);
    map(a, 13, p_flip1, executable);
    check(repeat(va(12)) == rounds * n / 2 * (1 + 2));

    // Not executable, then executable again.
    check(repeat(va(1)) == rounds * n * 3);
    map(a, 1, p_three, not_executable);
    check(call(va(1)) == aborted);
    check(repeat(va(2)) == rounds * n * 3);
    map(a, 1, p_three, executable);
    check(repeat(va(1)) == rounds * n * 3);
    // Unmapped: and the block at the VA stays unreachable after the jump cache had it.
    unmap(a, 0);
    check(call(va(0)) == aborted);
    use(b);
    check(repeat(va(0)) == rounds * n * 2);

    _ = syscall(sys_done, 0, 0, 0);
    unreachable;
}

fn repeat(at: u64) u64 {
    var sum: u64 = 0;
    for (0..rounds) |_| sum += call(at);
    return sum;
}

fn call(at: u64) u64 {
    const f: *const fn () callconv(.c) u64 = @ptrFromInt(at);
    return f();
}

fn use(space: u1) void {
    _ = syscall(sys_use, space, 0, 0);
}

fn map(space: u1, page: u64, code_page: u64, how: u64) void {
    _ = syscall(sys_map, @as(u64, space) | page << 1, code_page, how);
}

fn unmap(space: u1, page: u64) void {
    _ = syscall(sys_unmap, @as(u64, space) | page << 1, 0, 0);
}

fn check(ok: bool) void {
    _ = syscall(sys_check, @intFromBool(ok), 0, 0);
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

// The kernel.

fn asid(space: u1) u16 {
    return @as(u16, space) + 1;
}

fn ttbr(space: u1) u64 {
    return @intFromPtr(&l1[space]) | @as(u64, asid(space)) << 48;
}

/// Maps (or unmaps, `code_page` null) user VA page `page` of `space` and drops the old
/// translation with TLBI VAE1.
fn remap(space: u1, page: u64, code_page: ?u64, how: u64) void {
    const d = spaces[space].entry(va(page), 3);
    d.* = 0;
    if (code_page) |p| {
        const flags = rt.normal | rt.el0 | rt.read_only | rt.pxn |
            (if (how == global) 0 else rt.not_global) | (if (how == not_executable) rt.uxn else 0);
        spaces[space].map(va(page), @intFromPtr(&code[p]), 3, flags);
    }
    rt.dsb();
    rt.tlbi("vae1", rt.tlbiArg(va(page), asid(space)));
    rt.dsb();
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector == rt.sync_el0 and f.class() == rt.ec_svc) {
        const x = f.x;
        switch (x[8]) {
            sys_check => {
                case += 1;
                if (x[0] == 0) {
                    if (failures == 0) rt.print("phys FAIL");
                    failures += 1;
                    var buf: [3]u8 = .{ ' ', '0' + @as(u8, @intCast(case / 10)), '0' + @as(u8, @intCast(case % 10)) };
                    rt.print(&buf);
                }
            },
            sys_use => rt.write("ttbr0_el1", ttbr(@intCast(x[0]))),
            sys_map => remap(@intCast(x[0] & 1), x[0] >> 1, x[1], x[2]),
            sys_unmap => remap(@intCast(x[0] & 1), x[0] >> 1, null, 0),
            sys_flip => {
                flipped = !flipped;
                remap(a, 13, if (flipped) p_flip2 else p_flip1, executable);
            },
            sys_done => {
                rt.print(if (failures == 0) "phys ok\n" else "\n");
                rt.halt();
            },
            else => {},
        }
        return;
    }
    // An instruction abort at EL0 in a generated function: it returns `aborted`.
    if (vector == rt.sync_el0 and f.class() == rt.ec_iabort_lower and f.far >= user_va and f.far < va(16)) {
        f.x[0] = aborted;
        f.elr = f.x[30];
        return;
    }
    rt.print("phys FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}

// The code.

fn movz(rd: u5, imm: u16) u32 {
    return 0xd280_0000 | @as(u32, imm) << 5 | rd;
}

/// add x0, x0, #imm
fn addX0(imm: u12) u32 {
    return 0x9100_0000 | @as(u32, imm) << 10;
}

const subs_x1 = 0xf100_0421; // subs x1, x1, #1
const ret = 0xd65f_03c0;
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

fn put(page: usize, insns: []const u32) void {
    for (insns, 0..) |insn, i| std.mem.writeInt(u32, code[page][4 * i ..][0..4], insn, .little);
}

/// Writes the functions (each starts at offset 0 of its page; VA pages hold the tails of
/// two-page loops right after their heads).
fn generate() void {
    const n = iterations;
    // x0 = 0; x1 = n; loop: x0 += k; x1 -= 1; b.ne loop; ret
    for ([_]usize{ p_one, p_two, p_three, p_four }, [_]u12{ 1, 2, 3, 4 }) |page, k| {
        put(page, &.{ movz(0, 0), movz(1, n), addX0(k), subs_x1, bne(16, 8), ret });
    }
    // Head: x0 = 0; x1 = n; loop: x0 += 5; b next page. Tail: x0 += k; x1 -= 1; b.ne loop; ret
    put(p_head, &.{ movz(0, 0), movz(1, n), addX0(5), branch(12, 4096) });
    for ([_]usize{ p_tail6, p_tail7 }, [_]u12{ 6, 7 }) |page, k| {
        put(page, &.{ addX0(k), subs_x1, bne(4096 + 8, 8), ret });
    }
    // Head: x0 = 0; x1 = n; loop: flip; b next page. Tails as above.
    put(p_flip_head, &.{ movz(0, 0), movz(1, n), movz(8, sys_flip), svc0, branch(16, 4096) });
    for ([_]usize{ p_flip1, p_flip2 }, [_]u12{ 1, 2 }) |page, k| {
        put(page, &.{ addX0(k), subs_x1, bne(4096 + 8, 8), ret });
    }
    asm volatile (
        \\ dsb ish
        \\ ic iallu
        \\ dsb ish
        \\ isb
        ::: .{ .memory = true });
}
