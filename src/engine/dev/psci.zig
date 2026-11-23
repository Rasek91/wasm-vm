//! PSCI 1.0 (the Arm Power State Coordination Interface) over the HVC conduit, emulated in the
//! engine: there is no firmware and no EL2, so an HVC #0 from EL1 lands here (with the machine's
//! `psci` on) instead of being UNDEFINED. Function ID in W0, arguments in X1–X3, result in X0,
//! as SMCCC says; the other registers are preserved.
//!
//! CPU_ON powers another vCPU on (its worker wakes up and starts it at the entry point, see
//! vm/machine.zig `cpuOn`), CPU_OFF stops the calling vCPU until the next CPU_ON (the last one
//! to go off powers the machine off), AFFINITY_INFO reports a vCPU's power state, and
//! SYSTEM_OFF and SYSTEM_RESET stop every vCPU. CPU_SUSPEND is a standby that returns at once
//! (Linux doesn't use it without idle states in the DT).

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
pub const on_pending = -5;

/// PSCI 1.0.
const psci_version = 0x0001_0000;
/// MIGRATE_INFO_TYPE: no Trusted OS that would need migrating.
const no_trusted_os = 2;

/// Handles HVC #`imm` at EL1 (the PC is already past it). Stops the vCPU for CPU_OFF and the
/// machine for SYSTEM_OFF and SYSTEM_RESET.
pub fn call(m: *machine.Machine, cpu: machine.Vcpu, imm: u16) ?machine.Stop {
    const s = cpu.state;
    const function: u32 = @truncate(s.regs[0]);
    // The 32-bit calling convention passes W registers.
    const arg = [3]u64{ s.regs[1], s.regs[2], s.regs[3] };
    const narrow = function >> 30 & 1 == 0;
    const x1 = if (narrow) arg[0] & 0xffff_ffff else arg[0];
    const result: i64 = if (imm != 0) not_supported else switch (function) {
        version => psci_version,
        cpu_suspend32, cpu_suspend64 => success,
        cpu_off => return m.cpuOff(cpu),
        cpu_on32, cpu_on64 => if (m.cpuIndex(x1)) |i|
            m.cpuOn(i, if (narrow) arg[1] & 0xffff_ffff else arg[1], if (narrow) arg[2] & 0xffff_ffff else arg[2])
        else
            invalid_parameters,
        affinity_info32, affinity_info64 => if (arg[1] == 0 and m.cpuIndex(x1) != null)
            @intFromEnum(m.affinity(m.cpuIndex(x1).?))
        else
            invalid_parameters,
        migrate_info_type => no_trusted_os,
        system_off => {
            m.halt(.poweroff);
            return .poweroff;
        },
        system_reset => {
            m.halt(.reset);
            return .reset;
        },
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
    try std.testing.expectEqual(machine.Stop.poweroff, t.machine.enter(t.vcpu(), 0));
    t.machine.resetCpus();
    s.regs[0] = system_reset;
    try std.testing.expectEqual(machine.Stop.reset, call(&t.machine, t.vcpu(), 0));
    t.machine.resetCpus();
    // CPU_OFF of the only vCPU powers the machine off.
    s.regs[0] = cpu_off;
    try std.testing.expectEqual(machine.Stop.poweroff, call(&t.machine, t.vcpu(), 0));
}

test "CPU_ON, AFFINITY_INFO and CPU_OFF with two vCPUs" {
    const t = try machine.TestMachine.createSmp(std.testing.allocator, 4096, 2);
    defer t.destroy(std.testing.allocator);
    const s = &t.state;
    const second = t.others[0];
    const Case = struct { x0: u64, x1: u64 = 0, x2: u64 = 0, x3: u64 = 0, result: i64 };
    for ([_]Case{
        .{ .x0 = affinity_info64, .x1 = 1, .result = 1 }, // off
        .{ .x0 = cpu_on64, .x1 = 2, .result = invalid_parameters },
        .{ .x0 = cpu_on64, .x1 = 1, .x2 = machine.ram_base + 0x100, .x3 = 0x1234, .result = success },
        .{ .x0 = affinity_info64, .x1 = 1, .result = 2 }, // pending
        .{ .x0 = cpu_on64, .x1 = 1, .result = on_pending },
        .{ .x0 = affinity_info64, .x1 = 0, .result = 0 },
    }) |c| {
        s.regs[0] = c.x0;
        s.regs[1] = c.x1;
        s.regs[2] = c.x2;
        s.regs[3] = c.x3;
        try std.testing.expectEqual(null, call(&t.machine, t.vcpu(), 0));
        try std.testing.expectEqual(c.result, @as(i64, @bitCast(s.regs[0])));
    }
    // The second vCPU's worker picks it up: reset to the entry with X0 = the context ID.
    try std.testing.expectEqual(1, t.machine.cpus[1].wake);
    try std.testing.expectEqual(null, t.machine.enter(second.vcpu(), 0));
    t.machine.leave(second.vcpu());
    try std.testing.expectEqual(machine.ram_base + 0x100, second.state.pc);
    try std.testing.expectEqual(0x1234, second.state.regs[0]);
    try std.testing.expectEqual((1 << 31) | 1, second.state.get(.mpidr_el1));
    s.regs[0] = affinity_info64;
    s.regs[1] = 1;
    _ = call(&t.machine, t.vcpu(), 0);
    try std.testing.expectEqual(0, s.regs[0]);
    s.regs[0] = cpu_on32;
    _ = call(&t.machine, t.vcpu(), 0);
    try std.testing.expectEqual(already_on, @as(i64, @bitCast(s.regs[0])));

    // CPU_OFF: the vCPU stops (`idle` until a CPU_ON); the last one powers the machine off.
    second.state.regs[0] = cpu_off;
    try std.testing.expectEqual(machine.Stop.idle, call(&t.machine, second.vcpu(), 0));
    try std.testing.expectEqual(machine.Stop.idle, t.machine.enter(second.vcpu(), 0));
    s.regs[0] = cpu_off;
    try std.testing.expectEqual(machine.Stop.poweroff, call(&t.machine, t.vcpu(), 0));
    try std.testing.expectEqual(machine.Stop.poweroff, t.machine.enter(second.vcpu(), 0));
}
