//! Bare-metal Linux boot protocol test, built as an arm64 `Image` (boot.img) and booted like a
//! kernel: it checks the entry state (EL1, MMU off, DAIF masked, X0 = the DTB, X1-X3 = 0), finds
//! /chosen/bootargs in the DTB, makes PSCI calls over HVC, prints `boot ok <bootargs>` (or
//! `boot FAIL <case>...`) and powers off with PSCI SYSTEM_OFF.

const std = @import("std");
const rt = @import("rt.zig");

pub const panic = rt.panic;

comptime {
    // The Image header (Documentation/arch/arm64/booting.rst): a branch to the code, the
    // text_offset, the image_size, the flags (little-endian, 4 KiB pages, anywhere in RAM) and
    // the magic.
    asm (
        \\ .section .text.head, "ax"
        \\ .global _head
        \\ _head:
        \\   b _start
        \\   .long 0
        \\   .quad 0
        \\   .quad _end - 0x40200000
        \\   .quad 0xa
        \\   .quad 0, 0, 0
        \\   .ascii "ARM\x64"
        \\   .long 0
    );
}

var failures: u32 = 0;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("boot FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

fn psci(function: u64, a1: u64, a2: u64, a3: u64) i64 {
    return asm volatile ("hvc #0"
        : [ret] "={x0}" (-> i64),
        : [f] "{x0}" (function),
          [a1] "{x1}" (a1),
          [a2] "{x2}" (a2),
          [a3] "{x3}" (a3),
        : .{ .memory = true });
}

const psci_version = 0x8400_0000;
const psci_cpu_on = 0xc400_0003;
const psci_affinity_info = 0xc400_0004;
const psci_migrate_info_type = 0x8400_0006;
const psci_system_off = 0x8400_0008;
const psci_features = 0x8400_000a;
const not_supported = -1;
const invalid_parameters = -2;

fn be32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .big);
}

/// A NUL-terminated string (volatile: LLVM would make the loop a call to strlen).
fn cString(p: [*]const u8) []const u8 {
    var n: usize = 0;
    while (@as(*const volatile u8, &p[n]).* != 0) n += 1;
    return p[0..n];
}

/// The value of the first property called `name` in the flattened device tree at `fdt`.
fn property(fdt: [*]const u8, name: []const u8) ?[]const u8 {
    const structure = fdt + be32(fdt + 8);
    const strings = fdt + be32(fdt + 12);
    var at: usize = 0;
    while (true) {
        const token = be32(structure + at);
        at += 4;
        switch (token) {
            1 => { // FDT_BEGIN_NODE: the name, NUL-terminated, padded to 4 bytes
                var n: usize = 0;
                while (@as(*const volatile u8, &structure[at + n]).* != 0) n += 1;
                at += (n + 4) & ~@as(usize, 3);
            },
            2, 4 => {}, // FDT_END_NODE, FDT_NOP
            3 => { // FDT_PROP: length, name offset, value
                const len = be32(structure + at);
                const prop = cString(strings + be32(structure + at + 4));
                const value = structure[at + 8 ..][0..len];
                at += 8 + ((len + 3) & ~@as(usize, 3));
                if (std.mem.eql(u8, prop, name)) return value;
            },
            else => return null, // FDT_END
        }
    }
}

export fn main(x0: u64, x1: u64, x2: u64, x3: u64) void {
    check(0x01, x0 == rt.ram_base);
    check(0x02, x1 == 0 and x2 == 0 and x3 == 0);
    check(0x03, rt.read("CurrentEL") == 1 << 2);
    check(0x04, rt.read("sctlr_el1") & 1 == 0);
    check(0x05, rt.read("daif") == 0xf << 6);
    const fdt: [*]const u8 = @ptrFromInt(x0);
    check(0x06, be32(fdt) == 0xd00d_feed);
    const bootargs = property(fdt, "bootargs") orelse "";
    check(0x07, bootargs.len > 0);

    check(0x10, psci(psci_version, 0, 0, 0) == 0x1_0000);
    check(0x11, psci(psci_features, psci_cpu_on, 0, 0) == 0);
    check(0x12, psci(psci_features, 0x8400_00ff, 0, 0) == not_supported);
    check(0x13, psci(0x8400_00ff, 0, 0, 0) == not_supported);
    check(0x14, psci(psci_migrate_info_type, 0, 0, 0) == 2);
    check(0x15, psci(psci_affinity_info, 0, 0, 0) == 0);
    check(0x16, psci(psci_cpu_on, 1, rt.ram_base, 0) == invalid_parameters);

    if (failures == 0) {
        rt.print("boot ok ");
        rt.print(bootargs[0 .. bootargs.len - 1]);
    }
    rt.print("\n");
    _ = psci(psci_system_off, 0, 0, 0);
    rt.print("boot FAIL still running\n");
    rt.halt();
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    _ = vector;
    rt.print("boot FAIL unexpected exception ");
    rt.printHex(f.esr);
    rt.print("\n");
    rt.halt();
}
