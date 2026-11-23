//! Check mode (`?check=1`): a reference interpreter runs in lockstep with the vCPU (JIT plus
//! interpreter fallback) on a copy of the machine, and the run stops at the first difference.
//!
//! After every dispatch step of the vCPU, the reference executes the same number of
//! instructions (whole blocks where they fit, then single instructions), and then these must
//! match: the registers (V0–V31 too), PC and instruction count, the PL011 output, and the RAM
//! pages the reference wrote. All of RAM is compared every `full_compare_insns` instructions
//! and at every stop, which catches stray JIT writes too.
//!
//! The reference machine has its own devices (GIC, PL011), which see the same accesses, and
//! its own copy of the vCPU's timers and counter, synced to the same host time; the counter is
//! a function of the instruction count between syncs (dev/timer.zig), so both sides see the
//! same time and take the same interrupts at the same instructions.

const std = @import("std");
const machine = @import("machine.zig");
const Machine = machine.Machine;
const State = @import("../cpu/state.zig").State;
const Reg = @import("../cpu/state.zig").Reg;
const BlockCache = @import("../ir/block_cache.zig").BlockCache;
const Tlb = @import("../cpu/tlb.zig").Tlb;
const Context = @import("../cpu/a64/decode.zig").Context;
const sysreg = @import("../cpu/sysreg.zig");
const interp = @import("../ir/interp.zig");

const full_compare_insns = 64 << 20;

pub const Check = struct {
    /// The reference machine: its own RAM, code map, block cache, TLB and PL011 output.
    machine: Machine,
    state: State,
    cache: BlockCache,
    tlb: Tlb,
    log: machine.PageLog,
    uart_buffer: [64 << 10]u8,
    uart_out: std.Io.Writer,
    /// The vCPU's PL011 output since the last drain.
    real_uart: *std.Io.Writer,
    next_full_compare: u64,
    report_buffer: [1024]u8,
    report: std.Io.Writer,

    /// Sets up the reference machine on `ram` (as large as the vCPU's) in place.
    pub fn init(c: *Check, ram: []u8, code_pages: []u8, real_uart: *std.Io.Writer) void {
        c.uart_out = .fixed(&c.uart_buffer);
        c.machine.init(ram, code_pages, &c.uart_out, 1);
        c.state = .{};
        c.machine.attach(&c.state);
        c.log = .{};
        c.machine.bus.log = &c.log;
        c.real_uart = real_uart;
        c.report = .fixed(&c.report_buffer);
    }

    /// Starts over from the vCPU's current state, RAM and devices.
    pub fn reset(c: *Check, m: *const Machine, s: *const State) void {
        @memcpy(c.machine.bus.ram, m.bus.ram);
        @memset(c.machine.code.pages, 0);
        c.machine.copyDevices(m);
        c.machine.psci = m.psci;
        c.state = s.*;
        c.cache.reset();
        c.tlb = .{};
        c.log.clear();
        c.uart_out.end = 0;
        c.report.end = 0;
        c.next_full_compare = s.insns + full_compare_insns;
    }

    /// The divergence found, if any.
    pub fn text(c: *const Check) []const u8 {
        return c.report.buffered();
    }

    /// Drops the reference's PL011 output (when the vCPU's was drained).
    pub fn takeUart(c: *Check) void {
        c.uart_out.end = 0;
    }

    /// Syncs the reference's counter to the host time, as the vCPU's.
    pub fn syncTime(c: *Check, now: u64) void {
        c.machine.syncTime(c.vcpu(), now);
    }

    fn vcpu(c: *Check) machine.Vcpu {
        return .{ .state = &c.state, .cache = &c.cache, .tlb = &c.tlb };
    }

    /// Runs like `Machine.run`, comparing after every step.
    pub fn run(c: *Check, m: *Machine, cpu: machine.Vcpu, budget: u64) machine.Stop {
        const end = cpu.state.insns +| budget;
        while (cpu.state.insns < end) {
            const s = cpu.state;
            const pc = s.pc;
            const jit = cpu.jit != null and
                if (cpu.cache.lookup(pc, @bitCast(Context.of(s)), sysreg.asid(s))) |e| e.region != 0 else false;
            const before = s.insns;
            const stop = m.step(cpu, end);
            c.follow(s.insns, s.pc);
            const full = stop != null or cpu.state.insns >= c.next_full_compare;
            if (full) c.next_full_compare = cpu.state.insns + full_compare_insns;
            if (!c.same(m, cpu.state, full)) {
                c.report.print(" (after the {s} at 0x{x}, {d} instructions)", .{
                    if (jit) "JIT region" else "interpreted block", pc, before,
                }) catch {};
                return .divergence;
            }
            if (stop) |x| return x;
        }
        return .budget;
    }

    /// Brings the reference to instruction count `target` at `pc`: whole blocks while they fit,
    /// then single instructions, which may also take exceptions without completing (the vCPU
    /// may have done that last).
    fn follow(c: *Check, target: u64, pc: u64) void {
        const s = &c.state;
        const cpu = c.vcpu();
        // The vCPU's step started with this too.
        c.machine.poll(cpu);
        var idle: u32 = 0;
        while (s.insns < target or (s.insns == target and s.pc != pc)) {
            const before = s.insns;
            const whole = if (s.insns < target) switch (c.machine.entryAt(cpu, s.pc)) {
                .entry => |e| if (e.block.insns > 0 and s.insns + e.block.insns <= target) e else null,
                else => null,
            } else null;
            if (whole) |e| {
                s.insns += e.block.insns;
                const stop = interp.exec(&e.block, &c.machine, cpu);
                const self_loop = e.block.isSelfLoop();
                if (c.machine.eventsPending(cpu)) _ = c.machine.handleEvents(cpu);
                if (stop != null or self_loop) return;
            } else if (c.machine.single(cpu) != null) return;
            // Exceptions that complete nothing (an exception loop) end it too.
            idle = if (s.insns == before) idle + 1 else 0;
            if (idle > 4) return;
        }
    }

    /// Compares the vCPU with the reference and describes the first difference in `report`.
    fn same(c: *Check, m: *const Machine, s: *const State, full: bool) bool {
        defer c.log.clear();
        const ref = &c.state;
        const w = &c.report;
        for (s.regs, ref.regs, 0..) |got, want, r| {
            if (got == want) continue;
            const reg: Reg = @enumFromInt(r);
            if (r < 31) {
                w.print("x{d}", .{r}) catch {};
            } else {
                w.writeAll(@tagName(reg)) catch {};
            }
            w.print(" = 0x{x}, the interpreter has 0x{x}", .{ got, want }) catch {};
            return false;
        }
        for (s.v[0..32], ref.v[0..32], 0..) |got, want, r| {
            if (got == want) continue;
            w.print("v{d} = 0x{x:0>32}, the interpreter has 0x{x:0>32}", .{ r, got, want }) catch {};
            return false;
        }
        if (s.pc != ref.pc or s.insns != ref.insns or s.el != ref.el or s.spsel != ref.spsel or s.il != ref.il) {
            w.print("pc 0x{x} at EL{d}{s} after {d} instructions, the interpreter is at 0x{x} at EL{d}{s} after {d}", .{
                s.pc, s.el, if (s.spsel == 1) "h" else "t", s.insns, ref.pc, ref.el, if (ref.spsel == 1) "h" else "t", ref.insns,
            }) catch {};
            return false;
        }
        if (!std.mem.eql(u8, c.real_uart.buffered(), c.uart_out.buffered())) {
            w.print("PL011 output \"{s}\", the interpreter printed \"{s}\"", .{
                c.real_uart.buffered(), c.uart_out.buffered(),
            }) catch {};
            return false;
        }
        const real = m.bus.ram;
        const reference = c.machine.bus.ram;
        if (full or c.log.overflow) return c.sameRam(real, reference, 0, real.len);
        for (c.log.pages[0..c.log.n]) |page| {
            const len = @min(machine.page_size, real.len - page);
            if (!c.sameRam(real, reference, @intCast(page), len)) return false;
        }
        return true;
    }

    fn sameRam(c: *Check, real: []const u8, reference: []const u8, start: usize, len: usize) bool {
        const i = std.mem.indexOfDiff(u8, real[start..][0..len], reference[start..][0..len]) orelse return true;
        const addr = machine.ram_base + start + i;
        c.report.print("RAM at 0x{x} is 0x{x:0>2}, the interpreter has 0x{x:0>2}", .{
            addr, real[start + i], reference[start + i],
        }) catch {};
        return false;
    }
};

test Check {
    const gpa = std.testing.allocator;
    const t = try machine.TestMachine.create(gpa, 64 << 10);
    defer t.destroy(gpa);
    const c = try gpa.create(Check);
    defer gpa.destroy(c);
    const ram = try gpa.alloc(u8, t.ram.len);
    defer gpa.free(ram);
    const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
    defer gpa.free(code_pages);
    c.init(ram, code_pages, &t.out);

    // Without a JIT both sides agree, including the smc test's code writes.
    try t.load(@embedFile("smc.elf"));
    c.reset(&t.machine, &t.state);
    try std.testing.expectEqual(machine.Stop.self_loop, c.run(&t.machine, t.vcpu(), 10_000_000));
    try std.testing.expectEqualStrings("smc ok\n", t.out.buffered());
    try std.testing.expectEqualStrings("", c.text());

    // A register changed behind the reference's back is reported.
    try t.load(@embedFile("hello.elf"));
    c.reset(&t.machine, &t.state);
    t.state.regs[3] = 1;
    try std.testing.expectEqual(machine.Stop.divergence, c.run(&t.machine, t.vcpu(), 1000));
    try std.testing.expect(std.mem.startsWith(u8, c.text(), "x3 = 0x1, the interpreter has 0x0"));

    // So is a RAM write.
    try t.load(@embedFile("hello.elf"));
    c.reset(&t.machine, &t.state);
    t.ram[0x8000] = 1;
    try std.testing.expectEqual(machine.Stop.divergence, c.run(&t.machine, t.vcpu(), 1000));
    try std.testing.expect(std.mem.startsWith(u8, c.text(), "RAM at 0x40008000 is 0x01"));
}
