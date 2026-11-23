//! PSCI 1.0 (the Arm Power State Coordination Interface) over the HVC conduit, emulated in the
//! engine: there is no firmware and no EL2, so an HVC #0 from EL1 lands here (with the machine's
//! `psci` on) instead of being UNDEFINED. Function ID in W0, arguments in X1–X3, result in X0,
//! as SMCCC says; the other registers are preserved.
//!
//! One vCPU so far: CPU_ON names a CPU that is already on or doesn't exist (stage 5c powers
//! the others on), CPU_OFF of the only CPU halts the machine, and CPU_SUSPEND is a standby that
//! returns at once (Linux doesn't use it without idle states in the DT).

const std = @import("std");
const machine = @import("../vm/machine.zig");

pub const version = 0x84000000;
pub const cpu_suspend32 = 0x84000001;
pub const cpu_suspend64 = 0xc4000001;
pub const cpu_off = 0x84000002;
pub const cpu_on32 = 0x84000003;
pub const cpu_on64 = 0xc4000003;
pub const affinity_info32 = 0x84000004;
pub const affinity_info64 = 0xc4000004;
pub const migrate32 = 0x84000005;
pub const migrate64 = 0xc4000005;
pub const migrate_info_type = 0x84000006;
pub const system_off = 0x84000008;
pub const system_reset = 0x84000009;
pub const features = 0x8400000a;

/// Return codes.
pub const success = 0;
pub const not_supported = -1;
pub const invalid_parameters = -2;
pub const denied = -3;
pub const already_on = -4;

/// PSCI 1.0.
const psci_version = 0x0001_0000;
/// MIGRATE_INFO_TYPE: no Trusted OS that would need migrating.
const no_trusted_os = 2;

/// Handles HVC #`imm` at EL1 (the PC is already past it). Stops the machine for SYSTEM_OFF,
/// SYSTEM_RESET and CPU_OFF.
pub fn call(m: *machine.Machine, cpu: machine.Vcpu, imm: u16) ?machine.Stop {
    const s = cpu.state;
    const result: i64 = if (imm != 0) not_supported else switch (@as(u32, @truncate(s.regs[0]))) {
        version => psci_version,
        cpu_suspend32, cpu_suspend64 => success,
        cpu_off => return .poweroff,
        cpu_on32, cpu_on64 => if (m.cpuIndex(s.regs[1])) |i|
            (if (i == machine.cpuIndexOf(s)) already_on else invalid_parameters)
        else
            invalid_parameters,
        affinity_info32, affinity_info64 => if (s.regs[2] == 0 and m.cpuIndex(s.regs[1]) != null) 0 else invalid_parameters,
        migrate_info_type => no_trusted_os,
        system_off => return .poweroff,
        system_reset => return .reset,
        features => if (supported(@truncate(s.regs[1]))) success else not_supported,
        else => not_supported,
    };
    s.regs[0] = @bitCast(result);
    return null;
}

fn supported(function: u32) bool {
    return switch (function) {
        version, cpu_suspend32, cpu_suspend64, cpu_off, cpu_on32, cpu_on64, affinity_info32, affinity_info64 => true,
        migrate_info_type, system_off, system_reset, features => true,
        else => false,
    };
}

test call {
    const t = try machine.TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    const s = &t.state;
    const Case = struct { x0: u64, x1: u64 = 0, x2: u64 = 0, result: i64 };
    for ([_]Case{
        .{ .x0 = version, .result = psci_version },
        .{ .x0 = features, .x1 = cpu_on64, .result = success },
        .{ .x0 = features, .x1 = migrate64, .result = not_supported },
        .{ .x0 = features, .x1 = 0x80000000, .result = not_supported }, // SMCCC_VERSION
        .{ .x0 = cpu_on64, .x1 = 1 << 31, .result = already_on }, // MPIDR of CPU 0 (U bit ignored)
        .{ .x0 = cpu_on64, .x1 = 1, .result = invalid_parameters },
        .{ .x0 = affinity_info64, .x1 = 0, .result = 0 },
        .{ .x0 = affinity_info64, .x1 = 0, .x2 = 1, .result = invalid_parameters },
        .{ .x0 = migrate_info_type, .result = no_trusted_os },
        .{ .x0 = 0xffff_ffff_8400_0000, .result = psci_version }, // W0 only
        .{ .x0 = 0xc400_0012, .result = not_supported },
    }) |c| {
        s.regs[0] = c.x0;
        s.regs[1] = c.x1;
        s.regs[2] = c.x2;
        try std.testing.expectEqual(null, call(&t.machine, t.vcpu(), 0));
        try std.testing.expectEqual(c.result, @as(i64, @bitCast(s.regs[0])));
    }
    s.regs[0] = version;
    _ = call(&t.machine, t.vcpu(), 1);
    try std.testing.expectEqual(not_supported, @as(i64, @bitCast(s.regs[0])));
    s.regs[0] = system_off;
    try std.testing.expectEqual(machine.Stop.poweroff, call(&t.machine, t.vcpu(), 0));
    s.regs[0] = system_reset;
    try std.testing.expectEqual(machine.Stop.reset, call(&t.machine, t.vcpu(), 0));
}
