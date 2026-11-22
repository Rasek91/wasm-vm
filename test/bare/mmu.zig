//! Bare-metal MMU test: builds page tables, turns the MMU on, checks the kernel half (TTBR1)
//! and drops to an EL0 task, whose system calls the EL1 exception handler serves. The kernel
//! copies the task's buffers with LDTRB after checking them with AT S1E0R. It prints
//! `mmu ok` or `mmu FAIL <what>` on the PL011 and spins on `b .`.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [4]rt.Table align(4096) = undefined;
/// The task's stack and data: the only pages it may write.
var user_stack: [4096]u8 align(4096) = undefined;
var user_data: [4096]u8 align(4096) = undefined;
/// Kernel data the task must not see.
var secret: u64 = 0x5ec2e7;
var failures: u32 = 0;
var syscalls: u32 = 0;

const sys_write = 1;
const sys_exit = 2;
const efault: u64 = @bitCast(@as(i64, -14));
const asid = 1;

export fn main() void {
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    for ([_]u64{ @intFromPtr(&user_stack), @intFromPtr(&user_data) }) |page| {
        space.map(page, page, 3, rt.normal | rt.el0 | rt.not_global | rt.uxn | rt.pxn);
    }
    // TTBR0 and TTBR1 share the tables: the kernel half aliases the low addresses.
    rt.enableMmu(@intFromPtr(&l1) | asid << 48, @intFromPtr(&l1));
    check(rt.read("sctlr_el1") & 1 == 1, "sctlr");

    // A write through the kernel half shows up at the low address, and code runs there too.
    const alias: *volatile u64 = @ptrFromInt(rt.kernel_base + @intFromPtr(&secret));
    alias.* += 1;
    check(@as(*volatile u64, &secret).* == 0x5ec2e8, "ttbr1 data");
    const high: *const fn () callconv(.c) u64 = @ptrFromInt(rt.kernel_base + @intFromPtr(&whereAmI));
    check(high() >= rt.kernel_base, "ttbr1 code");
    check(whereAmI() < rt.kernel_base, "ttbr0 code");

    // AT: the image is mapped, the task's data is EL0-writable, nothing else is mapped.
    check(rt.at("s1e1r", @intFromPtr(&secret)) & 1 == 0, "at kernel");
    check(rt.at("s1e0r", @intFromPtr(&secret)) & 1 == 1, "at el0 kernel");
    check(rt.at("s1e0w", @intFromPtr(&user_data)) & 0xffff_ffff_f001 == @intFromPtr(&user_data), "at el0 data");
    check(rt.at("s1e1r", 0x8000_0000) & 1 == 1, "at unmapped");

    rt.print("mmu on\n");
    rt.enterEl0(@intFromPtr(&task), @intFromPtr(&user_stack) + user_stack.len);
}

fn whereAmI() callconv(.c) u64 {
    return asm volatile ("adr %[pc], ."
        : [pc] "=r" (-> u64),
    );
}

fn check(ok: bool, what: []const u8) void {
    if (ok) return;
    if (failures == 0) rt.print("mmu FAIL");
    failures += 1;
    rt.print(" ");
    rt.print(what);
}

// The EL0 task: it only touches its stack, its data page and the read-only image.

fn task() callconv(.c) noreturn {
    _ = syscall(sys_write, @intFromPtr("hello from el0\n"), 15);
    const buf: [*]volatile u8 = &user_data;
    for ("el0 data\n", 0..) |c, i| buf[i] = c;
    const n = syscall(sys_write, @intFromPtr(&user_data), 9);
    // The kernel refuses to copy from its own data.
    const refused = syscall(sys_write, @intFromPtr(&secret), 8);
    _ = syscall(sys_exit, @intFromBool(n == 9 and refused == efault), 0);
    unreachable;
}

fn syscall(n: u64, a0: u64, a1: u64) u64 {
    return asm volatile ("svc #0"
        : [ret] "={x0}" (-> u64),
        : [n] "{x8}" (n),
          [a0] "{x0}" (a0),
          [a1] "{x1}" (a1),
        : .{ .memory = true });
}

// The kernel's side.

pub fn exception(f: *rt.Frame, vector: u64) void {
    if (vector != rt.sync_el0 or f.class() != rt.ec_svc) {
        check(false, "exception");
        rt.printHex(f.esr);
        rt.printHex(f.elr);
        rt.printHex(f.far);
        rt.print("\n");
        rt.halt();
    }
    syscalls += 1;
    // Returns to the instruction after the SVC (ELR) at EL0 (SPSR).
    check(f.elr > @intFromPtr(&task) and f.spsr & 0xf == 0, "svc frame");
    switch (f.x[8]) {
        sys_write => f.x[0] = write(f.x[0], f.x[1]),
        sys_exit => {
            check(f.x[0] == 1, "task");
            check(syscalls == 4, "syscalls");
            rt.print(if (failures == 0) "mmu ok\n" else "\n");
            rt.halt();
        },
        else => check(false, "syscall"),
    }
}

/// Prints the task's buffer if the task may read all of it.
fn write(buf: u64, len: u64) u64 {
    for (0..len) |i| {
        if (rt.at("s1e0r", buf + i) & 1 != 0) return efault;
    }
    for (0..len) |i| {
        rt.uart_dr.* = asm volatile ("ldtrb %[c:w], [%[a]]"
            : [c] "=r" (-> u32),
            : [a] "r" (buf + i),
        );
    }
    return len;
}
