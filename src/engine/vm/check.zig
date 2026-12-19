//! Check mode (`?check=1`): a reference interpreter runs in lockstep with the vCPU (JIT plus
//! interpreter fallback) on a copy of the machine, and the run stops at the first difference.
//!
//! After every dispatch step of the vCPU (an interpreted block or instruction, or JIT regions
//! that go on from one to the next), the reference executes the same number of
//! instructions (whole blocks where they fit, then single instructions), and then these must
//! match: the registers (V0–V31 too), PC and instruction count, the PL011 output, and the RAM
//! pages the reference wrote. All of RAM is compared every `full_compare_insns` instructions
//! and at every stop, which catches stray JIT writes too.
//!
//! The reference machine has its own devices (GIC, PL011), which see the same accesses, and
//! its own copy of the vCPU's timers and counter. Both counters ignore the host's clock and
//! follow the instruction count (dev/timer.zig `syncVirtual`), so both sides see the same time
//! and take the same interrupts at the same instructions, and a check run replays exactly: the
//! same kernel, initrd, command line, seed and terminal input give the same run, divergence
//! included. The vCPU's machine is `exact` too (vm/machine.zig `dispatch`): its run slices end, and
//! its timer interrupts come, at exact instruction counts, not wherever a JIT region or a block
//! happened to end, so the run is the same whatever the block cache and the JIT do (another
//! `?threshold=`, `?jit=0`, another build).
//!
//! A divergence report ends with what led up to it on both sides (vm/trace.zig): the last
//! dispatch steps and interrupts, and the last interpreted memory accesses with the PA each
//! went to. JIT code's own accesses aren't recorded; for each of the reference's accesses the
//! report shows where the vCPU's fast TLB (which JIT code uses) maps that VA now.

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
const trace = @import("trace.zig");
const Trace = trace.Trace;
const FastTlb = @import("../cpu/state.zig").FastTlb;
const mmu = @import("../cpu/mmu.zig");
const tlb = @import("../cpu/tlb.zig");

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
    report_buffer: [16 << 10]u8,
    report: std.Io.Writer,
    /// What each side did last: the vCPU (`real`) and the reference.
    real_trace: Trace,
    trace: Trace,

    /// Sets up the reference machine on `ram` (as large as the vCPU's) in place, and puts the
    /// vCPU's machine `real` on the virtual clock too.
    pub fn init(c: *Check, real: *Machine, ram: []u8, code_pages: []u8, real_uart: *std.Io.Writer) void {
        c.uart_out = .fixed(&c.uart_buffer);
        c.machine.init(ram, code_pages, &c.uart_out, 1);
        c.machine.virtual_time = true;
        c.machine.trace = &c.trace;
        real.virtual_time = true;
        real.exact = true;
        real.trace = &c.real_trace;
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
        c.real_trace.clear();
        c.trace.clear();
        c.next_full_compare = s.insns + full_compare_insns;
    }

    /// Compares the vCPU with the reference in full (registers, PL011 output, all of RAM), between
    /// run slices: before a snapshot, which saves only the vCPU's machine. On a difference `text`
    /// says what it is.
    pub fn verify(c: *Check, m: *const Machine, s: *const State) bool {
        c.report.end = 0;
        return c.same(m, s, true);
    }

    /// The divergence found, if any.
    pub fn text(c: *const Check) []const u8 {
        return c.report.buffered();
    }

    /// Drops the reference's PL011 output (when the vCPU's was drained).
    pub fn takeUart(c: *Check) void {
        c.uart_out.end = 0;
    }

    /// Syncs the reference's counter like the vCPU's (`now` is ignored: virtual time).
    pub fn syncTime(c: *Check, now: u64) void {
        c.machine.syncTime(c.vcpu(), now);
    }

    fn vcpu(c: *Check) machine.Vcpu {
        return .{ .state = &c.state, .cache = &c.cache, .tlb = &c.tlb };
    }

    /// Runs like `Machine.run`, comparing after every step (which may run a chain of JIT
    /// regions).
    pub fn run(c: *Check, m: *Machine, cpu: machine.Vcpu, budget: u64) machine.Stop {
        const end = cpu.state.insns +| budget;
        while (cpu.state.insns < end) {
            const s = cpu.state;
            // What `step` starts with, so the step is recorded from where it really starts
            // (after an interrupt, at the vector): then `step` finds nothing more to do there.
            if (m.eventsPending(cpu)) if (m.handleEvents(cpu)) |stop| return stop;
            m.poll(cpu);
            const pc = s.pc;
            const jit = cpu.jit != null and
                if (cpu.cache.peek(pc, @bitCast(Context.of(s)), sysreg.asid(s))) |e| e.region != 0 else false;
            const before = s.insns;
            const stop = m.step(cpu, end);
            c.real_trace.step(.{
                .kind = if (jit) .jit else .block,
                .pc = pc,
                .insns = before,
                .to_pc = s.pc,
                .to_insns = s.insns,
            });
            c.follow(s.insns, s.pc);
            const full = stop != null or cpu.state.insns >= c.next_full_compare;
            if (full) c.next_full_compare = cpu.state.insns + full_compare_insns;
            if (!c.same(m, cpu.state, full)) {
                c.report.print(" (after the {s} at 0x{x}, {d} instructions)", .{
                    if (jit) "JIT regions" else "interpreted block", pc, before,
                }) catch {};
                c.history(m, cpu) catch {};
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
            const from = s.pc;
            const whole = if (s.insns < target) switch (c.machine.entryAt(cpu, s.pc)) {
                .found => |f| if (f.entry.block.insns > 0 and s.insns + f.entry.block.insns <= target) f.entry else null,
                else => null,
            } else null;
            if (whole) |e| {
                s.insns += e.block.insns;
                const stop = interp.exec(&e.block, &c.machine, cpu);
                const self_loop = e.block.isSelfLoop();
                if (c.machine.eventsPending(cpu)) _ = c.machine.handleEvents(cpu);
                // As the vCPU's `interpret` does: a wait marks the timer idle (the next sync skips
                // to the timer) and updates the interrupt lines.
                if (stop == null and self_loop) _ = c.machine.selfLoop(cpu);
                c.trace.step(.{ .kind = .block, .pc = from, .insns = before, .to_pc = s.pc, .to_insns = s.insns });
                if (stop != null or self_loop) return;
            } else {
                const stop = c.machine.single(cpu);
                c.trace.step(.{ .kind = .single, .pc = from, .insns = before, .to_pc = s.pc, .to_insns = s.insns });
                if (stop != null) return;
            }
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
        for (0..c.log.n) |i| {
            const page = c.log.offset(i);
            const len = @min(machine.page_size, real.len - page);
            if (!c.sameRam(real, reference, @intCast(page), len)) return false;
        }
        return true;
    }

    /// Appends what led to the divergence to the report: both sides' last steps, their last
    /// interpreted accesses next to where the vCPU's fast TLB maps those VAs, and how each
    /// side's TLB and tables translate the VAs of the last accesses and faults.
    fn history(c: *Check, m: *Machine, cpu: machine.Vcpu) std.Io.Writer.Error!void {
        const w = &c.report;
        const real = cpu.state;
        for ([_]struct { []const u8, *const Trace }{ .{ "vCPU", &c.real_trace }, .{ "interpreter", &c.trace } }) |side| {
            try w.print("\n{s}'s last steps:", .{side[0]});
            var it = side[1].steps.iterator();
            while (it.next()) |e| {
                try w.writeAll("\n  ");
                try trace.printStep(w, e);
            }
        }
        for ([_]struct { []const u8, *const Trace }{ .{ "vCPU", &c.real_trace }, .{ "interpreter", &c.trace } }) |side| {
            try w.print("\n{s}'s last interpreted accesses (VA -> PA, then the vCPU's fast TLB):", .{side[0]});
            var it = side[1].accesses.iterator();
            while (it.next()) |e| {
                try w.print("\n  {s}{d} 0x{x} -> 0x{x} = 0x{x} at EL{d} @{d}; fast TLB: ", .{
                    @tagName(e.kind), e.size, e.pc, e.to_pc, e.to_insns, e.el, e.insns,
                });
                const entry = &real.fast_tlb.el[e.el & 1][FastTlb.index(e.pc)];
                const page = e.pc & ~@as(u64, machine.page_size - 1);
                const tag = if (e.kind == .load) entry.read else entry.write;
                if (tag == page) {
                    try w.print("0x{x}", .{machine.ram_base +% entry.addend +% e.pc});
                } else {
                    try w.writeAll("-");
                }
            }
        }
        var vas: [4]u64 = undefined;
        var n: usize = 0;
        for ([_]?u64{
            lastAccess(&c.real_trace), lastAccess(&c.trace), real.get(.far_el1), c.state.get(.far_el1),
        }) |candidate| {
            const va = candidate orelse continue;
            for (vas[0..n]) |v| {
                if (v >> 12 == va >> 12) break;
            } else {
                vas[n] = va;
                n += 1;
            }
        }
        for (vas[0..n]) |va| {
            try w.print("\nVA 0x{x} (last accesses, FAR):", .{va});
            for ([_]struct { []const u8, *const Machine, *const State, *Tlb }{
                .{ "vCPU", m, real, cpu.tlb },
                .{ "interpreter", &c.machine, &c.state, &c.tlb },
            }) |side| {
                try w.print("\n  {s}: ", .{side[0]});
                const p = mmu.probe(&side[1].bus, side[2], side[3], va) orelse {
                    try w.writeAll("not translated");
                    continue;
                };
                try w.writeAll("TLB ");
                if (p.cached) |e| try printEntry(w, &e) else try w.writeAll("-");
                try w.writeAll(", tables ");
                switch (p.walked) {
                    .entry => |e| try printEntry(w, &e),
                    .fault => |f| try w.print("{s} fault at level {d}", .{ @tagName(f.kind), f.level }),
                }
            }
        }
    }

    fn lastAccess(t: *const Trace) ?u64 {
        if (t.accesses.n == 0) return null;
        var it = t.accesses.iterator();
        var last: ?u64 = null;
        while (it.next()) |e| last = e.pc;
        return last;
    }

    fn printEntry(w: *std.Io.Writer, e: *const tlb.Entry) std.Io.Writer.Error!void {
        try w.print("PA 0x{x} AP {d}{s}", .{ e.pa, e.ap, if (e.global) " global" else "" });
        if (!e.global) try w.print(" ASID {d}", .{e.asid});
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
    c.init(&t.machine, ram, code_pages, &t.out);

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
    // With what led up to it on both sides.
    try std.testing.expect(std.mem.indexOf(u8, c.text(), "\nvCPU's last steps:\n  block 0x40000000 @0 -> ") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.text(), "\ninterpreter's last steps:\n  block 0x40000000 @0 -> ") != null);

    // So is a RAM write.
    try t.load(@embedFile("hello.elf"));
    c.reset(&t.machine, &t.state);
    t.ram[0x8000] = 1;
    try std.testing.expectEqual(machine.Stop.divergence, c.run(&t.machine, t.vcpu(), 1000));
    try std.testing.expect(std.mem.startsWith(u8, c.text(), "RAM at 0x40008000 is 0x01"));
}

test "a b . waiting for the timer: both sides wait, and take the interrupt at the same instruction" {
    const gpa = std.testing.allocator;
    const t = try machine.TestMachine.create(gpa, 64 << 10);
    defer t.destroy(gpa);
    const c = try gpa.create(Check);
    defer gpa.destroy(c);
    const ram = try gpa.alloc(u8, t.ram.len);
    defer gpa.free(ram);
    const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
    defer gpa.free(code_pages);
    c.init(&t.machine, ram, code_pages, &t.out);

    // Twice: the same instruction count at the end both times (the host's clock plays no
    // part), and no divergence (the reference's timer skipped to the interrupt as the vCPU's).
    var insns: [2]u64 = undefined;
    for (&insns) |*n| {
        machine.setUpSpin(t, 0, 100_000);
        c.reset(&t.machine, &t.state);
        var idles: u32 = 0;
        const stop = while (idles < 100) : (idles += 1) {
            t.machine.syncTime(t.vcpu(), 0);
            c.syncTime(0);
            const x = c.run(&t.machine, t.vcpu(), 1_000_000);
            if (x != .idle) break x;
        } else machine.Stop.budget;
        try std.testing.expectEqualStrings("", c.text());
        try std.testing.expectEqual(machine.Stop.self_loop, stop);
        try std.testing.expectEqual(1, idles);
        try std.testing.expectEqual(machine.ram_base + 0xa80, t.state.pc);
        n.* = t.state.insns;
    }
    try std.testing.expectEqual(insns[0], insns[1]);
    // The `b .`, then (the counter skipped to the timer) the vector's `b .`.
    try std.testing.expectEqual(2, insns[0]);
}

test "TLBs holding different entries don't make the sides diverge" {
    // The guest write-protects a page it just read (as fork does) and writes it before any
    // TLBI. The vCPU's TLB has dropped the page's entry and the reference's has not (their
    // TLBs fill in different orders), which is legal: the TLB is consulted only while the
    // descriptor is unchanged, and the fast TLBs (identical on both sides) decide the rest.
    const gpa = std.testing.allocator;
    const t = try machine.TestMachine.create(gpa, 1 << 20);
    defer t.destroy(gpa);
    const c = try gpa.create(Check);
    defer gpa.destroy(c);
    const ram = try gpa.alloc(u8, t.ram.len);
    defer gpa.free(ram);
    const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
    defer gpa.free(code_pages);
    c.init(&t.machine, ram, code_pages, &t.out);

    const base = machine.ram_base;
    const page = 1 << 12;
    const desc = 3 | 1 << 10; // a page (table at level 1 and 2), AF; Normal (MAIR index 0), EL1 RW
    const read_only = 1 << 7;
    const data = base + 2 * page;
    const l1 = 3 * page;
    const l2 = 4 * page;
    const l3 = 5 * page;
    // When the msr switches to ASID 1 (the pages are global), it drops the fast TLBs, so the
    // write goes to the TLBs and faults; when it writes TTBR0's value again, a fast TLB entry
    // from the read, stale now, lets the write through.
    for ([_]u64{ 1 << 48, 0 }, [_]bool{ true, false }) |asid, faults| {
        @memset(t.ram, 0);
        const code = [_]u32{
            0xf9400001, // ldr x1, [x0]
            0xf9000062, // str x2, [x3]: write-protect the data page
            0xd5182004, // msr ttbr0_el1, x4
            0xf9000001, // str x1, [x0]
            0x14000000, // b .
        };
        for (code, 0..) |insn, i| std.mem.writeInt(u32, t.ram[4 * i ..][0..4], insn, .little);
        // The vectors (one page up): all `b .`.
        for (0..page / 4) |i| std.mem.writeInt(u32, t.ram[page + 4 * i ..][0..4], 0x14000000, .little);
        std.mem.writeInt(u64, t.ram[l1 + 8 ..][0..8], base + l2 | 3, .little);
        std.mem.writeInt(u64, t.ram[l2..][0..8], base + l3 | 3, .little);
        for (0..8) |i| std.mem.writeInt(u64, t.ram[l3 + 8 * i ..][0..8], base + page * i | desc, .little);
        t.state = .{ .pc = base };
        t.state.set(.vbar_el1, base + page);
        t.state.set(.mair_el1, 0xff);
        t.state.set(.tcr_el1, 25 | sysreg.tcr_epd1); // 39-bit VAs from TTBR0, walks from level 1
        t.state.set(.ttbr0_el1, base + l1);
        t.state.set(.sctlr_el1, sysreg.sctlr_res1 | sysreg.sctlr_m);
        t.state.regs[0] = data;
        t.state.regs[2] = data | desc | read_only;
        t.state.regs[3] = base + l3 + 8 * 2;
        t.state.regs[4] = base + l1 | asid;
        t.cache.reset();
        t.tlb = .{};
        @memset(t.code_pages, 0);
        c.reset(&t.machine, &t.state);

        try std.testing.expectEqual(machine.Stop.budget, c.run(&t.machine, t.vcpu(), 3));
        try std.testing.expectEqual(3, t.state.insns);
        t.tlb.flushAll();
        try std.testing.expectEqual(machine.Stop.self_loop, c.run(&t.machine, t.vcpu(), 100));
        try std.testing.expectEqualStrings("", c.text());
        if (faults) {
            // A permission fault at level 3, on a write, to the vector for the current EL.
            try std.testing.expectEqual(0x9600_004f, t.state.get(.esr_el1));
            try std.testing.expectEqual(base + page + 0x200, t.state.pc);
        } else {
            try std.testing.expectEqual(0, t.state.get(.esr_el1));
            try std.testing.expectEqual(base + 4 * 4, t.state.pc);
        }
    }
}
