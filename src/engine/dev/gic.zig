//! GICv2 (as on QEMU's virt board): the distributor and the CPU interfaces, without the
//! security extensions (one group, everything signals IRQ), with `lines` interrupt IDs: 16 SGIs
//! and 16 PPIs banked per CPU, then the SPIs.
//!
//! Every interrupt has an enable, a pending latch, an active bit, an input level, a trigger
//! (edge or level, from GICD_ICFGR), a priority and (SPIs) a CPU target mask. A level-sensitive
//! interrupt is pending while its line is high, as well as when software set its latch; an
//! edge-triggered one latches the rising edge. An SGI is pending per source CPU.
//!
//! The CPU interface signals IRQ (`State.irq` bit 0 of that vCPU) when the distributor and the
//! interface are enabled and the highest-priority pending, enabled, inactive interrupt targeted
//! at it has a priority above both the priority mask (GICC_PMR) and the running priority (that
//! of the most recently acknowledged, not yet completed interrupt). Reading GICC_IAR acknowledges
//! it (pending -> active); writing GICC_EOIR completes it (priority drop and deactivation, or
//! only the priority drop with GICC_CTLR.EOImodeNS, and GICC_DIR deactivates). The output is
//! recomputed after every change, so it is always current.
//!
//! Devices drive their lines with `setLevel`. Not thread-safe by itself: the machine serializes
//! every access to it (vm/machine.zig, the bus's device lock), from whichever vCPU worker. When a
//! CPU's output rises, `wake` tells the machine, which makes that vCPU notice (an IPI, or an
//! interrupt for a vCPU that sleeps in WFI).

const std = @import("std");
const Size = @import("../ir/ir.zig").Size;
const snapshot = @import("../vm/snapshot.zig");

pub const max_cpus = 8;
/// Interrupt IDs: 0–15 SGIs, 16–31 PPIs, 32–127 SPIs.
pub const lines = 128;
pub const spurious = 1023;
/// The first SPI.
pub const spi_base = 32;

/// The MMIO size of the distributor and of the CPU interface (64 KiB each, as on QEMU).
pub const dist_size = 0x10000;
pub const cpu_size = 0x10000;

const words = lines / 32;

/// The CPU-banked part of a CPU's state (interrupts 0–31) and its CPU interface.
const Cpu = struct {
    enabled: u32 = 0xffff, // SGIs are always enabled on GIC-400 style implementations
    pending: u32 = 0,
    active: u32 = 0,
    level: u32 = 0,
    /// Edge-triggered (SGIs always; PPIs as configured).
    edge: u32 = 0xffff,
    priority: [32]u8 = @splat(0),
    /// Per SGI: the CPUs that sent it and haven't had it acknowledged yet.
    sgi_sources: [16]u8 = @splat(0),

    ctlr: u32 = 0,
    pmr: u32 = 0,
    bpr: u32 = 2,
    /// Acknowledged interrupts not yet completed (priority dropped), most recent last.
    running: [16]Ack = undefined,
    n_running: u8 = 0,
};

const Ack = struct { id: u16, priority: u8 };

const gicc_ctlr_enable = 1 << 0;
const gicc_ctlr_eoimode = 1 << 9;

pub const Gic = struct {
    n_cpus: u8 = 1,
    /// GICD_CTLR.Enable.
    enabled: bool = false,
    /// SPI state; the bits and bytes of interrupts 0–31 are unused (they're in `cpus`).
    spi_enabled: [words]u32 = @splat(0),
    spi_pending: [words]u32 = @splat(0),
    spi_active: [words]u32 = @splat(0),
    spi_level: [words]u32 = @splat(0),
    spi_edge: [words]u32 = @splat(0),
    priority: [lines]u8 = @splat(0),
    target: [lines]u8 = @splat(0),
    cpus: [max_cpus]Cpu = @splat(.{}),
    /// Each CPU's interrupt lines (`State.irq`), if attached.
    outputs: [max_cpus]?*u32 = @splat(null),
    /// Called when a CPU's IRQ output rises.
    wake: ?Wake = null,

    pub const Wake = struct {
        ctx: *anyopaque,
        f: *const fn (ctx: *anyopaque, cpu: u32) void,
    };

    /// Back to the reset state; the outputs stay attached (and go low).
    pub fn reset(g: *Gic) void {
        const outputs = g.outputs;
        const n = g.n_cpus;
        const wake = g.wake;
        g.* = .{ .n_cpus = n, .outputs = outputs, .wake = wake };
        g.update();
    }

    /// Snapshots (vm/snapshot.zig): the distributor and the CPU interfaces, without the
    /// connections.
    pub fn save(g: *const Gic, w: *snapshot.Writer) snapshot.Error!void {
        var copy = g.*;
        copy.outputs = @splat(null);
        copy.wake = null;
        try w.value(copy);
    }

    /// Takes a snapshot's state, keeping the connections, and sets the outputs from it.
    pub fn load(g: *Gic, r: *snapshot.Reader) snapshot.Error!void {
        const saved = try r.value(Gic);
        if (saved.n_cpus != g.n_cpus) return error.Corrupt;
        for (&saved.cpus) |*c| if (c.n_running > c.running.len) return error.Corrupt;
        const outputs = g.outputs;
        const wake = g.wake;
        g.* = saved;
        g.outputs = outputs;
        g.wake = wake;
        g.update();
    }

    /// Connects CPU `cpu`'s IRQ input (bit 0 of `irq`).
    pub fn attach(g: *Gic, cpu: u32, irq: *u32) void {
        g.outputs[cpu] = irq;
        g.update();
    }

    /// Sets the input level of interrupt `id`: a PPI of `cpu`, or an SPI (`cpu` is ignored).
    pub fn setLevel(g: *Gic, cpu: u32, id: u32, high: bool) void {
        const bit = @as(u32, 1) << @intCast(id % 32);
        if (id < spi_base) {
            const c = &g.cpus[cpu];
            if (high and c.level & bit == 0 and c.edge & bit != 0) c.pending |= bit;
            c.level = if (high) c.level | bit else c.level & ~bit;
        } else {
            const w = id / 32;
            if (high and g.spi_level[w] & bit == 0 and g.spi_edge[w] & bit != 0) g.spi_pending[w] |= bit;
            g.spi_level[w] = if (high) g.spi_level[w] | bit else g.spi_level[w] & ~bit;
        }
        g.update();
    }

    // Per-interrupt state as seen by `cpu`.

    fn isEnabled(g: *const Gic, cpu: u32, id: u32) bool {
        const bit = @as(u32, 1) << @intCast(id % 32);
        return (if (id < spi_base) g.cpus[cpu].enabled else g.spi_enabled[id / 32]) & bit != 0;
    }

    fn isActive(g: *const Gic, cpu: u32, id: u32) bool {
        const bit = @as(u32, 1) << @intCast(id % 32);
        return (if (id < spi_base) g.cpus[cpu].active else g.spi_active[id / 32]) & bit != 0;
    }

    /// The pending bits of word `w` (interrupts 32w..32w+31) for `cpu`.
    fn pendingWord(g: *const Gic, cpu: u32, w: u32) u32 {
        if (w == 0) {
            const c = &g.cpus[cpu];
            var sgis: u32 = 0;
            for (c.sgi_sources, 0..) |sources, i| {
                if (sources != 0) sgis |= @as(u32, 1) << @intCast(i);
            }
            return sgis | ((c.pending | (c.level & ~c.edge)) & 0xffff_0000);
        }
        return g.spi_pending[w] | (g.spi_level[w] & ~g.spi_edge[w]);
    }

    fn priorityOf(g: *const Gic, cpu: u32, id: u32) u8 {
        return if (id < spi_base) g.cpus[cpu].priority[id] else g.priority[id];
    }

    /// The highest-priority pending, enabled, inactive interrupt for `cpu` (lowest ID first on
    /// ties), or null.
    fn highest(g: *const Gic, cpu: u32) ?Ack {
        var best: ?Ack = null;
        for (0..words) |w| {
            var bits = g.pendingWord(cpu, @intCast(w));
            if (w == 0) {
                bits &= g.cpus[cpu].enabled & ~g.cpus[cpu].active;
            } else {
                bits &= g.spi_enabled[w] & ~g.spi_active[w];
            }
            while (bits != 0) : (bits &= bits - 1) {
                const id: u32 = @intCast(32 * w + @ctz(bits));
                if (id >= spi_base and g.target[id] & (@as(u32, 1) << @intCast(cpu)) == 0) continue;
                const p = g.priorityOf(cpu, id);
                if (best == null or p < best.?.priority) best = .{ .id = @intCast(id), .priority = p };
            }
        }
        return best;
    }

    /// The running priority of `cpu` (0x100: idle).
    fn runningPriority(g: *const Gic, cpu: u32) u32 {
        const c = &g.cpus[cpu];
        return if (c.n_running == 0) 0x100 else c.running[c.n_running - 1].priority;
    }

    /// The interrupt `cpu` would acknowledge now, if any.
    fn signaled(g: *const Gic, cpu: u32) ?Ack {
        if (!g.enabled or g.cpus[cpu].ctlr & gicc_ctlr_enable == 0) return null;
        const h = g.highest(cpu) orelse return null;
        if (h.priority >= g.cpus[cpu].pmr or h.priority >= g.runningPriority(cpu)) return null;
        return h;
    }

    /// Recomputes every CPU's IRQ output.
    pub fn update(g: *Gic) void {
        for (g.outputs[0..g.n_cpus], 0..) |out, cpu| {
            const irq = out orelse continue;
            if (g.signaled(@intCast(cpu)) != null) {
                const old = @atomicRmw(u32, irq, .Or, 1, .seq_cst);
                if (old & 1 == 0) if (g.wake) |w| w.f(w.ctx, @intCast(cpu));
            } else {
                _ = @atomicRmw(u32, irq, .And, ~@as(u32, 1), .seq_cst);
            }
        }
    }

    /// GICC_IAR: acknowledges the signaled interrupt (SGIs: of its lowest source CPU).
    fn acknowledge(g: *Gic, cpu: u32) u32 {
        const a = g.signaled(cpu) orelse return spurious;
        const c = &g.cpus[cpu];
        const bit = @as(u32, 1) << @intCast(a.id % 32);
        var value: u32 = a.id;
        if (a.id < 16) {
            const source: u3 = @intCast(@ctz(c.sgi_sources[a.id]));
            c.sgi_sources[a.id] &= ~(@as(u8, 1) << source);
            c.active |= bit;
            value |= @as(u32, source) << 10;
        } else if (a.id < spi_base) {
            c.pending &= ~bit;
            c.active |= bit;
        } else {
            g.spi_pending[a.id / 32] &= ~bit;
            g.spi_active[a.id / 32] |= bit;
        }
        if (c.n_running < c.running.len) {
            c.running[c.n_running] = a;
            c.n_running += 1;
        }
        g.update();
        return value;
    }

    /// GICC_EOIR: drops the running priority of `id` and (unless EOImode) deactivates it.
    fn endOfInterrupt(g: *Gic, cpu: u32, value: u32) void {
        const id: u16 = @intCast(value & 0x3ff);
        if (id >= lines) return;
        const c = &g.cpus[cpu];
        var i = c.n_running;
        while (i > 0) {
            i -= 1;
            if (c.running[i].id != id) continue;
            std.mem.copyForwards(Ack, c.running[i .. c.n_running - 1], c.running[i + 1 .. c.n_running]);
            c.n_running -= 1;
            break;
        }
        if (c.ctlr & gicc_ctlr_eoimode == 0) g.deactivate(cpu, id);
        g.update();
    }

    fn deactivate(g: *Gic, cpu: u32, id: u32) void {
        const bit = @as(u32, 1) << @intCast(id % 32);
        if (id < spi_base) g.cpus[cpu].active &= ~bit else g.spi_active[id / 32] &= ~bit;
    }

    /// A bit per CPU there is (all 8 bits with 8 CPUs: wider than a u8 shift takes).
    fn cpuMask(g: *const Gic) u8 {
        return @truncate((@as(u16, 1) << @intCast(g.n_cpus)) - 1);
    }

    /// GICD_SGIR.
    fn sendSgi(g: *Gic, from: u32, value: u32) void {
        const id = value & 0xf;
        const targets: u32 = switch (value >> 24 & 3) {
            0 => value >> 16 & 0xff,
            1 => ~(@as(u32, 1) << @intCast(from)),
            2 => @as(u32, 1) << @intCast(from),
            else => 0,
        };
        for (0..g.n_cpus) |t| {
            if (targets >> @intCast(t) & 1 != 0) g.cpus[t].sgi_sources[id] |= @as(u8, 1) << @intCast(from);
        }
        g.update();
    }

    // The distributor's registers.

    pub fn distRead(g: *Gic, cpu: u32, offset: u64, size: Size) u64 {
        const o: u32 = @intCast(offset);
        // Byte-array registers can be read in any size.
        if (o >= 0x400 and o < 0xc00 or o >= 0xf10 and o < 0xf30) {
            var v: u64 = 0;
            for (0..size.bytes()) |k| v |= @as(u64, g.distByte(cpu, o + @as(u32, @intCast(k)))) << @intCast(8 * k);
            return v;
        }
        const word = g.distWord(cpu, o & ~@as(u32, 3));
        return word >> @intCast(8 * (o & 3)) & mask(size);
    }

    fn distWord(g: *const Gic, cpu: u32, o: u32) u32 {
        const n = (o & 0x7f) / 4; // the word index within a bit-register block
        return switch (o) {
            0x000 => @intFromBool(g.enabled),
            // ITLinesNumber, CPUNumber.
            0x004 => (lines / 32 - 1) | @as(u32, g.n_cpus - 1) << 5,
            0x008 => 0x0200_143b, // IIDR: ARM, GIC-400
            0x100...0x1fc => if (n >= words) 0 else if (n == 0) g.cpus[cpu].enabled else g.spi_enabled[n],
            0x200...0x2fc => if (n >= words) 0 else g.pendingWord(cpu, n),
            0x300...0x3fc => if (n >= words) 0 else if (n == 0) g.cpus[cpu].active else g.spi_active[n],
            0xc00...0xcfc => g.config((o - 0xc00) / 4, cpu),
            0xfe8 => 0x2b, // ICPIDR2: GICv2
            else => 0, // IGROUPR (one group), the other ID registers, reserved
        };
    }

    /// GICD_ICFGR word `n` (16 interrupts, 2 bits each; bit 1 = edge-triggered).
    fn config(g: *const Gic, n: u32, cpu: u32) u32 {
        if (n >= 2 * words) return 0;
        const edge = if (n < 2) g.cpus[cpu].edge else g.spi_edge[n / 2];
        var v: u32 = 0;
        for (0..16) |k| {
            if (edge >> @intCast(16 * (n % 2) + k) & 1 != 0) v |= @as(u32, 2) << @intCast(2 * k);
        }
        return v;
    }

    fn distByte(g: *const Gic, cpu: u32, o: u32) u8 {
        return switch (o) {
            0x400...0x7ff => if (o - 0x400 >= lines) 0 else g.priorityOf(cpu, o - 0x400),
            // ITARGETSR of SGIs and PPIs: the CPU itself.
            0x800...0xbff => if (o - 0x800 >= lines) 0 else if (o - 0x800 < spi_base) @as(u8, 1) << @intCast(cpu) else g.target[o - 0x800],
            // CPENDSGIR/SPENDSGIR: per SGI, the source CPUs.
            0xf10...0xf2f => g.cpus[cpu].sgi_sources[(o - 0xf10) % 16],
            else => 0,
        };
    }

    pub fn distWrite(g: *Gic, cpu: u32, offset: u64, size: Size, value: u64) void {
        const o: u32 = @intCast(offset);
        if (o >= 0x400 and o < 0xc00 or o >= 0xf10 and o < 0xf30) {
            for (0..size.bytes()) |k| g.writeDistByte(cpu, o + @as(u32, @intCast(k)), @truncate(value >> @intCast(8 * k)));
        } else {
            // Narrower writes to word registers only change their bytes.
            const shift: u5 = @intCast(8 * (o & 3));
            g.writeDistWord(cpu, o & ~@as(u32, 3), @as(u32, @truncate(value)) << shift, @as(u32, @truncate(mask(size))) << shift);
        }
        g.update();
    }

    fn writeDistWord(g: *Gic, cpu: u32, o: u32, v: u32, m: u32) void {
        const n = (o & 0x7f) / 4;
        const bits = v & m;
        const c = &g.cpus[cpu];
        switch (o) {
            0x000 => if (m & 1 != 0) {
                g.enabled = v & 1 != 0;
            },
            0x100...0x17c => if (n == 0) {
                c.enabled |= bits;
            } else if (n < words) {
                g.spi_enabled[n] |= bits;
            },
            0x180...0x1fc => if (n == 0) {
                c.enabled &= ~(bits & 0xffff_0000); // SGIs stay enabled
            } else if (n < words) {
                g.spi_enabled[n] &= ~bits;
            },
            0x200...0x27c => if (n == 0) {
                c.pending |= bits & 0xffff_0000; // SGIs are set through GICD_SPENDSGIR
            } else if (n < words) {
                g.spi_pending[n] |= bits;
            },
            0x280...0x2fc => if (n == 0) {
                c.pending &= ~(bits & 0xffff_0000);
                for (0..16) |i| {
                    if (bits >> @intCast(i) & 1 != 0) c.sgi_sources[i] = 0;
                }
            } else if (n < words) {
                g.spi_pending[n] &= ~bits;
            },
            0x300...0x37c => if (n == 0) {
                c.active |= bits;
            } else if (n < words) {
                g.spi_active[n] |= bits;
            },
            0x380...0x3fc => if (n == 0) {
                c.active &= ~bits;
            } else if (n < words) {
                g.spi_active[n] &= ~bits;
            },
            0xc00...0xcfc => g.writeConfig((o - 0xc00) / 4, cpu, v, m),
            0xf00 => g.sendSgi(cpu, v),
            else => {},
        }
    }

    fn writeConfig(g: *Gic, n: u32, cpu: u32, v: u32, m: u32) void {
        if (n == 0 or n >= 2 * words) return; // SGIs are always edge-triggered
        const edge = if (n < 2) &g.cpus[cpu].edge else &g.spi_edge[n / 2];
        for (0..16) |k| {
            if (m >> @intCast(2 * k + 1) & 1 == 0) continue;
            const bit = @as(u32, 1) << @intCast(16 * (n % 2) + k);
            edge.* = if (v >> @intCast(2 * k + 1) & 1 != 0) edge.* | bit else edge.* & ~bit;
        }
    }

    fn writeDistByte(g: *Gic, cpu: u32, o: u32, v: u8) void {
        switch (o) {
            0x400...0x7ff => {
                const id = o - 0x400;
                if (id < spi_base) g.cpus[cpu].priority[id] = v else if (id < lines) g.priority[id] = v;
            },
            0x800...0xbff => {
                const id = o - 0x800;
                if (id >= spi_base and id < lines) g.target[id] = v & g.cpuMask();
            },
            0xf10...0xf1f => g.cpus[cpu].sgi_sources[o - 0xf10] &= ~v,
            0xf20...0xf2f => g.cpus[cpu].sgi_sources[o - 0xf20] |= v,
            else => {},
        }
    }

    // The CPU interface's registers.

    pub fn cpuRead(g: *Gic, cpu: u32, offset: u64, size: Size) u64 {
        const c = &g.cpus[cpu];
        const word: u32 = switch (offset & ~@as(u64, 3)) {
            0x00 => c.ctlr,
            0x04 => c.pmr,
            0x08 => c.bpr,
            0x0c => g.acknowledge(cpu),
            0x14 => @min(g.runningPriority(cpu), 0xff),
            0x18 => if (g.highest(cpu)) |h| hppir(c, h) else spurious,
            0x20, 0x28 => spurious, // AIAR, AHPPIR: no group 1
            0xfc => 0x0202_143b, // IIDR: GICv2, ARM
            else => 0, // ABPR, APRn, NSAPRn
        };
        return word >> @intCast(8 * (offset & 3)) & mask(size);
    }

    fn hppir(c: *const Cpu, h: Ack) u32 {
        if (h.id >= 16) return h.id;
        return h.id | @as(u32, @ctz(c.sgi_sources[h.id])) << 10;
    }

    pub fn cpuWrite(g: *Gic, cpu: u32, offset: u64, _: Size, value: u64) void {
        const c = &g.cpus[cpu];
        const v: u32 = @truncate(value);
        switch (offset) {
            0x00 => c.ctlr = v & (gicc_ctlr_enable | gicc_ctlr_eoimode),
            0x04 => c.pmr = v & 0xff,
            0x08 => c.bpr = v & 7,
            0x10 => g.endOfInterrupt(cpu, v),
            0x1000 => g.deactivate(cpu, v & 0x3ff), // GICC_DIR
            else => {},
        }
        g.update();
    }
};

fn mask(size: Size) u64 {
    return if (size == .b64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(size.bits())) - 1;
}

test "SPIs: enable, priority mask, acknowledge and end of interrupt" {
    var irq: u32 = 0;
    var g: Gic = .{};
    g.attach(0, &irq);
    g.distWrite(0, 0x000, .b32, 1); // GICD_CTLR
    g.cpuWrite(0, 0x00, .b32, 1); // GICC_CTLR
    g.cpuWrite(0, 0x04, .b32, 0xf0); // GICC_PMR
    try std.testing.expectEqual(3 | 0 << 5, g.distRead(0, 0x004, .b32)); // 128 lines, 1 CPU

    // SPI 33, level-sensitive, priority 0xa0, targeted at CPU 0 (word writes like Linux).
    g.distWrite(0, 0x420, .b32, 0xa0a0_a0a0);
    g.distWrite(0, 0x820, .b32, 0x0101_0101);
    g.setLevel(0, 33, true);
    try std.testing.expectEqual(0, irq); // not enabled
    try std.testing.expectEqual(0b10, g.distRead(0, 0x204, .b32)); // but pending
    g.distWrite(0, 0x104, .b32, 0b10); // ISENABLER1
    try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual(33, g.cpuRead(0, 0x18, .b32)); // HPPIR

    // PMR at the interrupt's priority masks it.
    g.cpuWrite(0, 0x04, .b32, 0xa0);
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(spurious, g.cpuRead(0, 0x0c, .b32));
    g.cpuWrite(0, 0x04, .b32, 0xf0);

    // Acknowledge: active, the output drops, the running priority is its priority.
    try std.testing.expectEqual(33, g.cpuRead(0, 0x0c, .b32));
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(0xa0, g.cpuRead(0, 0x14, .b32));
    try std.testing.expectEqual(0b10, g.distRead(0, 0x304, .b32)); // ISACTIVER1
    // Still high at the end of the interrupt: pending again.
    g.cpuWrite(0, 0x10, .b32, 33);
    try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual(0xff, g.cpuRead(0, 0x14, .b32));
    _ = g.cpuRead(0, 0x0c, .b32);
    g.setLevel(0, 33, false);
    g.cpuWrite(0, 0x10, .b32, 33);
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(spurious, g.cpuRead(0, 0x0c, .b32));

    // Edge-triggered: the rising edge latches, software can set and clear the latch.
    g.distWrite(0, 0xc08, .b32, 0b1000); // ICFGR2: SPI 33 edge
    g.setLevel(0, 33, true);
    g.setLevel(0, 33, false);
    try std.testing.expectEqual(1, irq);
    g.distWrite(0, 0x284, .b32, 0b10); // ICPENDR1
    try std.testing.expectEqual(0, irq);
    g.distWrite(0, 0x204, .b32, 0b10); // ISPENDR1
    try std.testing.expectEqual(33, g.cpuRead(0, 0x0c, .b32));
    g.cpuWrite(0, 0x10, .b32, 33);
    try std.testing.expectEqual(0, irq);

    // Another target: not for CPU 0. The distributor off: nothing signaled.
    g.distWrite(0, 0x821, .b8, 0);
    g.distWrite(0, 0x204, .b32, 0b10);
    try std.testing.expectEqual(0, irq);
    g.distWrite(0, 0x821, .b8, 1);
    g.distWrite(0, 0x000, .b32, 0);
    try std.testing.expectEqual(0, irq);
    g.distWrite(0, 0x000, .b32, 1);
    try std.testing.expectEqual(1, irq);
    g.reset();
    try std.testing.expectEqual(0, irq);
}

test "priorities, preemption, SGIs and PPIs" {
    var irq: u32 = 0;
    var g: Gic = .{};
    g.attach(0, &irq);
    g.distWrite(0, 0x000, .b32, 1);
    g.cpuWrite(0, 0x00, .b32, 1);
    g.cpuWrite(0, 0x04, .b32, 0xff);
    // PPI 27 (level) at 0x80, SPI 40 at 0x40, SGI 3 at 0xc0; byte accesses.
    g.distWrite(0, 0x400 + 27, .b8, 0x80);
    g.distWrite(0, 0x400 + 40, .b8, 0x40);
    g.distWrite(0, 0x400 + 3, .b8, 0xc0);
    try std.testing.expectEqual(0x80, g.distRead(0, 0x400 + 27, .b8));
    try std.testing.expectEqual(0x0101_0101, g.distRead(0, 0x800, .b32)); // banked ITARGETSR
    g.distWrite(0, 0x828, .b8, 1);
    g.distWrite(0, 0x100, .b32, 1 << 27);
    g.distWrite(0, 0x104, .b32, 1 << 8);

    // An SGI to itself (target list filter 2), from CPU 0.
    g.distWrite(0, 0xf00, .b32, 2 << 24 | 3);
    g.setLevel(0, 27, true);
    try std.testing.expectEqual(27, g.cpuRead(0, 0x0c, .b32));
    // While 27 runs at 0x80, SPI 40 at 0x40 preempts it, but the SGI at 0xc0 can't.
    try std.testing.expectEqual(0, irq);
    g.distWrite(0, 0x204, .b32, 1 << 8);
    try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual(40, g.cpuRead(0, 0x0c, .b32));
    try std.testing.expectEqual(0x40, g.cpuRead(0, 0x14, .b32));
    g.cpuWrite(0, 0x10, .b32, 40);
    try std.testing.expectEqual(0x80, g.cpuRead(0, 0x14, .b32));
    g.setLevel(0, 27, false);
    g.cpuWrite(0, 0x10, .b32, 27);
    // Now the SGI, with its source CPU in bits 12:10.
    try std.testing.expectEqual(3, g.cpuRead(0, 0x18, .b32));
    try std.testing.expectEqual(3, g.cpuRead(0, 0x0c, .b32));
    g.cpuWrite(0, 0x10, .b32, 3);
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(spurious, g.cpuRead(0, 0x0c, .b32));

    // EOImode: EOIR only drops the priority, DIR deactivates.
    g.cpuWrite(0, 0x00, .b32, 1 | 1 << 9);
    g.distWrite(0, 0x204, .b32, 1 << 8);
    try std.testing.expectEqual(40, g.cpuRead(0, 0x0c, .b32));
    g.cpuWrite(0, 0x10, .b32, 40);
    try std.testing.expectEqual(1 << 8, g.distRead(0, 0x304, .b32));
    g.cpuWrite(0, 0x1000, .b32, 40);
    try std.testing.expectEqual(0, g.distRead(0, 0x304, .b32));
}

test "8 CPUs: SPI targets and SGIs reach every CPU" {
    var irqs: [max_cpus]u32 = @splat(0);
    var g: Gic = .{ .n_cpus = max_cpus };
    for (0..max_cpus) |c| {
        g.attach(@intCast(c), &irqs[c]);
        g.cpuWrite(@intCast(c), 0x00, .b32, 1);
        g.cpuWrite(@intCast(c), 0x04, .b32, 0xf0);
    }
    g.distWrite(0, 0x000, .b32, 1);
    try std.testing.expectEqual(3 | 7 << 5, g.distRead(0, 0x004, .b32)); // 128 lines, 8 CPUs

    // SPI 40 at CPU 7 (a byte write as Linux's irq affinity does), then at all 8.
    g.distWrite(0, 0x828, .b8, 0x80);
    try std.testing.expectEqual(0x80, g.distRead(0, 0x828, .b8));
    g.distWrite(0, 0x104, .b32, 1 << 8);
    g.distWrite(0, 0x204, .b32, 1 << 8);
    try std.testing.expectEqual(1, irqs[7]);
    try std.testing.expectEqual(0, irqs[0]);
    g.distWrite(0, 0x828, .b8, 0xff);
    try std.testing.expectEqual(0xff, g.distRead(0, 0x828, .b8));
    for (irqs) |irq| try std.testing.expectEqual(1, irq);
    g.distWrite(0, 0x284, .b32, 1 << 8);

    // An SGI from CPU 7 to all the others (target list filter 1).
    g.distWrite(7, 0xf00, .b32, 1 << 24 | 5);
    for (irqs[0..7]) |irq| try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual(0, irqs[7]);
    try std.testing.expectEqual(5 | 7 << 10, g.cpuRead(3, 0x0c, .b32));
}
