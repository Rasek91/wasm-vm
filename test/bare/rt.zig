//! Runtime of the bare programs that use exceptions, interrupts and the MMU (mmu.zig, faults.zig,
//! tlb.zig, excl.zig, gic.zig, timer.zig): startup, the exception vectors, the PL011, the
//! GICv2, system register access and page tables.
//!
//! `_start` passes X0-X3 on to `main` (boot.zig reads its boot arguments there). Other vCPUs
//! start at `secondary_entry` (PSCI CPU_ON, `cpuOn`) with their stack top as the context ID, and
//! call the root file's `pub fn secondary() void`.
//!
//! The vectors save the interrupted context in a `Frame` on the EL1 stack and call the root
//! file's `pub fn exception(f: *Frame, vector: u64) void` with the vector index (0–15: current
//! EL with SP_EL0, current EL with SP_ELx, lower EL; synchronous, IRQ, FIQ, SError each). The
//! handler may change the frame, including ELR and SPSR, before the vector returns with ERET.
//!
//! The address spaces have 39-bit VAs (T0SZ = T1SZ = 25, translation starts at level 1) with
//! 4 KiB pages. `kernelMap` maps the PL011 as Device memory and the first 2 MiB of RAM, the
//! image, one-to-one: its code and read-only data (below `data_start`) read-only and
//! executable at EL1 and EL0, the rest read-write for EL1 only.

const std = @import("std");
const root = @import("root");

pub const uart_dr: *volatile u32 = @ptrFromInt(0x0900_0000);
pub const ram_base = 0x4000_0000;

comptime {
    asm (
        \\ .section .text.boot, "ax"
        \\ .global _start
        \\ _start:
        \\   ldr x9, =stack_top
        \\   mov sp, x9
        \\   ldr x9, =vectors
        \\   msr vbar_el1, x9
        \\   bl main
        \\ 1: b 1b
        \\
        \\ .global secondary_entry
        \\ secondary_entry:
        \\   mov sp, x0
        \\   ldr x9, =vectors
        \\   msr vbar_el1, x9
        \\   bl rt_secondary
        \\ 2: b 2b
        \\
        \\ .section .text.vectors, "ax"
        \\ .balign 2048
        \\ vectors:
        \\ .irp i, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
        \\ .balign 128
        \\   sub sp, sp, #288
        \\   stp x0, x1, [sp]
        \\   mov x1, #\i
        \\   b exception_entry
        \\ .endr
        \\
        \\ exception_entry:
        \\   stp x2, x3, [sp, #16]
        \\   stp x4, x5, [sp, #32]
        \\   stp x6, x7, [sp, #48]
        \\   stp x8, x9, [sp, #64]
        \\   stp x10, x11, [sp, #80]
        \\   stp x12, x13, [sp, #96]
        \\   stp x14, x15, [sp, #112]
        \\   stp x16, x17, [sp, #128]
        \\   stp x18, x19, [sp, #144]
        \\   stp x20, x21, [sp, #160]
        \\   stp x22, x23, [sp, #176]
        \\   stp x24, x25, [sp, #192]
        \\   stp x26, x27, [sp, #208]
        \\   stp x28, x29, [sp, #224]
        \\   str x30, [sp, #240]
        \\   mrs x2, sp_el0
        \\   mrs x3, elr_el1
        \\   stp x2, x3, [sp, #248]
        \\   mrs x2, spsr_el1
        \\   mrs x3, esr_el1
        \\   stp x2, x3, [sp, #264]
        \\   mrs x2, far_el1
        \\   str x2, [sp, #280]
        \\   mov x0, sp
        \\   bl rt_exception
        \\   ldp x2, x3, [sp, #248]
        \\   msr sp_el0, x2
        \\   msr elr_el1, x3
        \\   ldr x2, [sp, #264]
        \\   msr spsr_el1, x2
        \\   ldp x0, x1, [sp]
        \\   ldp x2, x3, [sp, #16]
        \\   ldp x4, x5, [sp, #32]
        \\   ldp x6, x7, [sp, #48]
        \\   ldp x8, x9, [sp, #64]
        \\   ldp x10, x11, [sp, #80]
        \\   ldp x12, x13, [sp, #96]
        \\   ldp x14, x15, [sp, #112]
        \\   ldp x16, x17, [sp, #128]
        \\   ldp x18, x19, [sp, #144]
        \\   ldp x20, x21, [sp, #160]
        \\   ldp x22, x23, [sp, #176]
        \\   ldp x24, x25, [sp, #192]
        \\   ldp x26, x27, [sp, #208]
        \\   ldp x28, x29, [sp, #224]
        \\   ldr x30, [sp, #240]
        \\   add sp, sp, #288
        \\   eret
    );
}

pub const panic = std.debug.no_panic;

/// The interrupted context.
pub const Frame = extern struct {
    x: [31]u64,
    sp_el0: u64,
    elr: u64,
    spsr: u64,
    esr: u64,
    far: u64,

    /// ESR_EL1.EC.
    pub fn class(f: *const Frame) u6 {
        return @truncate(f.esr >> 26);
    }

    /// The fault status code of an abort (ESR_EL1.ISS.DFSC/IFSC).
    pub fn status(f: *const Frame) u6 {
        return @truncate(f.esr);
    }
};

comptime {
    std.debug.assert(@sizeOf(Frame) == 288);
}

export fn rt_exception(f: *Frame, vector: u64) callconv(.c) void {
    root.exception(f, vector);
}

export fn rt_secondary() callconv(.c) void {
    if (@hasDecl(root, "secondary")) root.secondary();
}

// Exception classes.
pub const ec_unknown = 0x00;
pub const ec_svc = 0x15;
pub const ec_sys = 0x18;
pub const ec_iabort_lower = 0x20;
pub const ec_iabort = 0x21;
pub const ec_pc_align = 0x22;
pub const ec_dabort_lower = 0x24;
pub const ec_dabort = 0x25;
pub const ec_brk = 0x3c;

// Vectors.
pub const sync_el1 = 4;
pub const irq_el1 = 5;
pub const sync_el0 = 8;

pub fn print(s: []const u8) void {
    for (s) |c| uart_dr.* = c;
}

pub fn printHex(v: u64) void {
    var buf: [18]u8 = undefined;
    buf[0] = '0';
    buf[1] = 'x';
    for (buf[2..], 0..) |*c, i| c.* = "0123456789abcdef"[@intCast(v >> @intCast(60 - 4 * i) & 0xf)];
    print(&buf);
}

/// Stops the machine: the engine ends the run at a branch to itself, as long as nothing can
/// interrupt it (IRQs masked, or no timer armed: vm/machine.zig `selfLoop`).
pub fn halt() noreturn {
    while (true) asm volatile ("b .");
}

/// LLVM turns fill and copy loops into calls, and there is no libc. The volatile accesses keep
/// it from turning these loops into calls to themselves.
export fn memset(dest: [*]u8, c: c_int, n: usize) [*]u8 {
    for (0..n) |i| @as(*volatile u8, &dest[i]).* = @truncate(@as(c_uint, @bitCast(c)));
    return dest;
}

export fn memcpy(noalias dest: [*]u8, noalias src: [*]const u8, n: usize) [*]u8 {
    for (0..n) |i| @as(*volatile u8, &dest[i]).* = src[i];
    return dest;
}

pub inline fn read(comptime reg: []const u8) u64 {
    return asm volatile ("mrs %[v], " ++ reg
        : [v] "=r" (-> u64),
    );
}

pub inline fn write(comptime reg: []const u8, v: u64) void {
    asm volatile ("msr " ++ reg ++ ", %[v]"
        :
        : [v] "r" (v),
        : .{ .memory = true });
}

pub inline fn isb() void {
    asm volatile ("isb" ::: .{ .memory = true });
}

pub inline fn dsb() void {
    asm volatile ("dsb ish" ::: .{ .memory = true });
}

/// TLBI with an address/ASID operand: `op` is e.g. "vae1".
pub inline fn tlbi(comptime op: []const u8, arg: u64) void {
    asm volatile ("dsb ishst\ntlbi " ++ op ++ ", %[a]\ndsb ish\nisb"
        :
        : [a] "r" (arg),
        : .{ .memory = true });
}

pub inline fn tlbiAll() void {
    asm volatile ("dsb ishst\ntlbi vmalle1\ndsb ish\nisb" ::: .{ .memory = true });
}

/// The operand of TLBI VAE1 and friends.
pub fn tlbiArg(va: u64, asid: u16) u64 {
    return @as(u64, asid) << 48 | (va >> 12 & 0xfff_ffff_ffff);
}

/// AT S1E0R / S1E1R / ..., then PAR_EL1.
pub inline fn at(comptime op: []const u8, va: u64) u64 {
    asm volatile ("at " ++ op ++ ", %[a]\nisb"
        :
        : [a] "r" (va),
        : .{ .memory = true });
    return read("par_el1");
}

pub inline fn enableIrqs() void {
    asm volatile ("msr daifclr, #2" ::: .{ .memory = true });
}

pub inline fn disableIrqs() void {
    asm volatile ("msr daifset, #2" ::: .{ .memory = true });
}

pub inline fn wfi() void {
    asm volatile ("wfi" ::: .{ .memory = true });
}

pub inline fn dmb() void {
    asm volatile ("dmb ish" ::: .{ .memory = true });
}

// SMP: PSCI over HVC (the engine has PSCI for bare programs when there is more than one vCPU).

pub const psci_cpu_off = 0x8400_0002;
pub const psci_cpu_on = 0xc400_0003;
pub const psci_affinity_info = 0xc400_0004;
pub const psci_system_off = 0x8400_0008;
pub const psci_success = 0;
pub const psci_invalid_parameters = -2;
pub const psci_already_on = -4;
pub const psci_on_pending = -5;
pub const affinity_on = 0;
pub const affinity_off = 1;

pub fn psci(function: u64, a1: u64, a2: u64, a3: u64) i64 {
    return asm volatile ("hvc #0"
        : [ret] "={x0}" (-> i64),
        : [f] "{x0}" (function),
          [a1] "{x1}" (a1),
          [a2] "{x2}" (a2),
          [a3] "{x3}" (a3),
        : .{ .memory = true });
}

extern fn secondary_entry() void;

/// Starts vCPU `cpu` at the root file's `secondary` on the stack that ends at `stack_top`.
pub fn cpuOn(cpu: u64, stack_top: u64) i64 {
    return psci(psci_cpu_on, cpu, @intFromPtr(&secondary_entry), stack_top);
}

/// This vCPU's number (MPIDR_EL1.Aff0).
pub fn cpuIndex() u32 {
    return @truncate(read("mpidr_el1") & 0xff);
}

/// The number of vCPUs (GICD_TYPER.CPUNumber + 1).
pub fn cpuCount() u32 {
    return (gicd(gicd_typer).* >> 5 & 7) + 1;
}

// The GICv2: distributor and CPU interface registers (32-bit, by byte offset).

pub const gicd_base = 0x0800_0000;
pub const gicc_base = 0x0801_0000;
pub const gicd_ctlr = 0x000;
pub const gicd_typer = 0x004;
pub const gicd_isenabler = 0x100;
pub const gicd_icenabler = 0x180;
pub const gicd_ispendr = 0x200;
pub const gicd_icpendr = 0x280;
pub const gicd_ipriorityr = 0x400;
pub const gicd_itargetsr = 0x800;
pub const gicd_icfgr = 0xc00;
pub const gicd_sgir = 0xf00;
pub const gicc_ctlr = 0x00;
pub const gicc_pmr = 0x04;
pub const gicc_iar = 0x0c;
pub const gicc_eoir = 0x10;
pub const gicc_rpr = 0x14;
pub const gicc_hppir = 0x18;
pub const spurious = 1023;

pub fn gicd(offset: u32) *volatile u32 {
    return @ptrFromInt(gicd_base + offset);
}

pub fn gicc(offset: u32) *volatile u32 {
    return @ptrFromInt(gicc_base + offset);
}

/// Enables both parts of the GIC with all priorities unmasked.
pub fn gicInit() void {
    gicd(gicd_ctlr).* = 1;
    gicc(gicc_pmr).* = 0xf0;
    gicc(gicc_ctlr).* = 1;
}

/// Enables interrupt `id` at `priority`, targeting CPU 0.
pub fn gicEnable(id: u32, priority: u8) void {
    @as(*volatile u8, @ptrFromInt(gicd_base + gicd_ipriorityr + id)).* = priority;
    if (id >= 32) @as(*volatile u8, @ptrFromInt(gicd_base + gicd_itargetsr + id)).* = 1;
    gicd(gicd_isenabler + id / 32 * 4).* = @as(u32, 1) << @intCast(id % 32);
}

/// Continues at EL0 at `pc` with stack `sp` and nothing masked. Exceptions come back at EL1.
pub fn enterEl0(pc: u64, sp: u64) noreturn {
    asm volatile (
        \\ msr elr_el1, %[pc]
        \\ msr sp_el0, %[sp]
        \\ msr spsr_el1, xzr
        \\ eret
        :
        : [pc] "r" (pc),
          [sp] "r" (sp),
    );
    unreachable;
}

// Page tables.

pub const Table = [512]u64;

pub const valid: u64 = 1;
pub const af: u64 = 1 << 10;
/// AP[1]: EL0 may access.
pub const el0: u64 = 1 << 6;
/// AP[2]: read-only.
pub const read_only: u64 = 1 << 7;
pub const not_global: u64 = 1 << 11;
pub const pxn: u64 = 1 << 53;
pub const uxn: u64 = 1 << 54;
pub const device: u64 = 0 << 2; // MAIR attribute 0
pub const normal: u64 = 1 << 2 | 3 << 8; // attribute 1, inner shareable

/// Attribute 0 Device-nGnRnE, attribute 1 Normal write-back.
pub const mair: u64 = 0xff00;
/// T0SZ = T1SZ = 25, 4 KiB granules (TG1 = 0b10), write-back walks, 36-bit IPS, 8-bit ASIDs.
pub const tcr: u64 = 25 | 0b01 << 8 | 0b01 << 10 | 0b11 << 12 | 25 << 16 | 0b01 << 24 | 0b01 << 26 | 0b11 << 28 | 0b10 << 30 | 1 << 32;
/// The kernel half: TTBR1 VAs start here (and map like TTBR0's from 0).
pub const kernel_base: u64 = 0xffff_ff80_0000_0000;

extern const data_start: u8;

pub fn dataStart() u64 {
    return @intFromPtr(&data_start);
}

/// An address space: a level 1 table and a pool of tables for the levels below.
pub const Space = struct {
    l1: *Table,
    pool: []Table,
    used: usize = 0,

    pub fn init(l1: *Table, pool: []Table) Space {
        @memset(l1, 0);
        return .{ .l1 = l1, .pool = pool };
    }

    /// Maps `va` to `pa` at `level` (1: 1 GiB, 2: 2 MiB, 3: 4 KiB) with the attributes and
    /// permissions in `flags` (`af` is added unless `flags` has `no_af`).
    pub fn map(s: *Space, va: u64, pa: u64, level: u2, flags: u64) void {
        s.entry(va, level).* = pa | (flags & ~no_af) | (if (flags & no_af != 0) 0 else af) | (if (level == 3) @as(u64, 3) else 1);
    }

    /// The descriptor that maps `va` at `level`, making the tables above it as needed (not
    /// below a block mapping).
    pub fn entry(s: *Space, va: u64, level: u2) *u64 {
        var t = s.l1;
        var l: u2 = 1;
        while (l < level) : (l += 1) {
            const d = &t[index(va, l)];
            if (d.* & 1 == 0) {
                const next = &s.pool[s.used];
                s.used += 1;
                @memset(next, 0);
                d.* = @intFromPtr(next) | 3;
            }
            t = @ptrFromInt(d.* & 0xffff_ffff_f000);
        }
        return &t[index(va, level)];
    }

    fn index(va: u64, level: u2) usize {
        return @intCast(va >> (12 + 9 * @as(u6, 3 - level)) & 511);
    }
};

/// A flag for `Space.map`: leave the access flag clear.
pub const no_af: u64 = 1 << 63;

/// The PL011 and the image (see the file comment).
pub fn kernelMap(s: *Space) void {
    s.map(0, 0, 1, device | uxn | pxn);
    var pa: u64 = ram_base;
    while (pa < ram_base + (2 << 20)) : (pa += 4096) {
        s.map(pa, pa, 3, if (pa < dataStart()) normal | read_only | el0 else normal | uxn | pxn);
    }
}

/// Turns the MMU on with `ttbr0` and `ttbr1`.
pub fn enableMmu(ttbr0: u64, ttbr1: u64) void {
    write("mair_el1", mair);
    write("tcr_el1", tcr);
    write("ttbr0_el1", ttbr0);
    write("ttbr1_el1", ttbr1);
    isb();
    // M, C and I.
    write("sctlr_el1", read("sctlr_el1") | 1 | 1 << 2 | 1 << 12);
    isb();
}
