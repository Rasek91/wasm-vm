//! PL031 real-time clock: seconds since the epoch, so the guest's clock starts at the host's
//! time instead of 1970 (fsck, systemd and TLS care).
//!
//! The time is the host's epoch time when the system counter was zero (`epoch_ms`, set by the host
//! before boot, to the millisecond: so the seconds turn over when the host's do) plus the counter
//! of the vCPU that reads it, as of its last sync with the host's clock (`timer.base`): so it
//! follows the same clock as the generic timer, and in check mode both machines read the same
//! value (their counters sync at the same points). Writing RTCLR sets the time.
//!
//! The alarm: writing RTCMR (or RTCLR) arms it for when the time reaches the match value (as the
//! hardware's counter == match compare: a match value in the past never fires, one equal to the
//! time fires at once). Then the raw interrupt (RTCRIS) is set until the guest clears it (RTCICR),
//! and the line (SPI `irq`) is high while it is set and unmasked (RTCIMSC). The time only moves
//! when a vCPU's counter syncs, so the machine looks at the alarm then (vm/machine.zig
//! `updateTimers`, with vCPU 0's time), and an idle vCPU 0 sleeps no longer than until the alarm
//! (`alarmCount`). In check mode that is at the same points on both machines, so it replays.

const std = @import("std");
const Device = @import("../vm/machine.zig").Device;
const Size = @import("../ir/ir.zig").Size;
const timer = @import("timer.zig");
const Gic = @import("gic.zig").Gic;
const snapshot = @import("../vm/snapshot.zig");

pub const Pl031 = struct {
    /// The host's epoch time (milliseconds) when the counter was zero.
    epoch_ms: u64 = 0,
    /// Seconds added by RTCLR writes.
    offset: i64 = 0,
    regs: Regs = .{},
    /// The counter (ticks) of vCPU `cpu`, as of its last sync.
    counter: Counter,
    /// The interrupt's line (none: a test without a GIC).
    gic: ?*Gic = null,
    irq: u32 = 0,

    pub const Counter = struct {
        ctx: *anyopaque,
        f: *const fn (ctx: *anyopaque, cpu: u32) u64,
    };

    const Regs = struct {
        mr: u32 = 0,
        lr: u32 = 0,
        imsc: u32 = 0,
        /// RTCRIS: the alarm fired and the guest hasn't cleared it yet.
        ris: u32 = 0,
        /// 1 while the alarm waits for the time to reach `mr`.
        armed: u32 = 0,
    };

    const dr = 0x000;
    const mr = 0x004;
    const lr = 0x008;
    const cr = 0x00c;
    const imsc = 0x010;
    const ris = 0x014;
    const mis = 0x018;
    const icr = 0x01c;
    /// RTCPeriphID0–3 and RTCPCellID0–3 at 0xfe0–0xffc: an ARM PL031 r1.
    const id = [8]u8{ 0x31, 0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1 };
    pub const size = 0x1000;

    pub fn device(r: *Pl031, base: u64) Device {
        return .{ .base = base, .size = size, .ctx = r, .read = read, .write = write };
    }

    /// Back to the host's time (the epoch stays).
    pub fn reset(r: *Pl031) void {
        r.offset = 0;
        r.regs = .{};
    }

    /// Snapshots (vm/snapshot.zig): what the guest set. Not the epoch: the host sets that for the
    /// counter it runs now, so the clock reads the host's time after a load (plus what the guest
    /// added).
    pub fn save(r: *const Pl031, w: *snapshot.Writer) snapshot.Error!void {
        try w.value(r.offset);
        try w.value(r.regs);
    }

    pub fn load(r: *Pl031, from: *snapshot.Reader) snapshot.Error!void {
        r.offset = try from.value(i64);
        // At most what 32 bits of seconds are away from the host's time.
        if (r.offset > max_offset or r.offset < -max_offset) return error.Corrupt;
        r.regs = try from.value(Regs);
    }

    /// The time in milliseconds since the epoch (with the fraction), as `seconds` counts it.
    pub fn millis(r: *const Pl031, cpu: u32) f64 {
        const ticks = r.counter.f(r.counter.ctx, cpu);
        const whole: i64 = @intCast(r.epoch_ms + ticks / ticks_per_ms);
        const frac: f64 = @as(f64, @floatFromInt(ticks % ticks_per_ms)) / ticks_per_ms;
        return @max(0, @as(f64, @floatFromInt(whole + r.offset * 1000)) + frac);
    }

    pub fn seconds(r: *const Pl031, cpu: u32) u64 {
        const ms: i64 = @intCast(r.epoch_ms + r.counter.f(r.counter.ctx, cpu) / ticks_per_ms);
        return @intCast(@max(0, @divFloor(ms, 1000) + r.offset));
    }

    const max_offset = 1 << 33;
    const ticks_per_ms = timer.frequency / 1000;

    /// Fires the alarm if it is armed and vCPU `cpu`'s time has reached the match value (the
    /// caller holds the device lock).
    pub fn update(r: *Pl031, cpu: u32) void {
        if (r.regs.armed == 0) return;
        const now: u32 = @truncate(r.seconds(cpu));
        if (@as(i32, @bitCast(now -% r.regs.mr)) < 0) return;
        r.regs.armed = 0;
        r.regs.ris = 1;
        r.setLine();
    }

    /// The counter value (ticks) at which the armed alarm fires, as vCPU `cpu`'s time counts;
    /// null if none is armed.
    pub fn alarmCount(r: *const Pl031, cpu: u32) ?u64 {
        if (r.regs.armed == 0) return null;
        const now = r.seconds(cpu);
        const target: i128 = @as(i128, now) + (r.regs.mr -% @as(u32, @truncate(now)));
        const ms = (target - r.offset) * 1000 - r.epoch_ms;
        return std.math.cast(u64, @max(0, ms) * ticks_per_ms) orelse std.math.maxInt(u64);
    }

    /// Arms the alarm for the match value, if that isn't in the past (more than 2^31 seconds
    /// ahead counts as past, as a 32-bit counter sees it), and fires it if it is now.
    fn arm(r: *Pl031, cpu: u32) void {
        const now: u32 = @truncate(r.seconds(cpu));
        r.regs.armed = @intFromBool(@as(i32, @bitCast(r.regs.mr -% now)) >= 0);
        r.update(cpu);
    }

    fn setLine(r: *Pl031) void {
        if (r.gic) |g| g.setLevel(0, r.irq, r.regs.ris & r.regs.imsc != 0);
    }

    fn read(ctx: *anyopaque, cpu: u32, offset: u64, _: Size) u64 {
        const r: *Pl031 = @ptrCast(@alignCast(ctx));
        return switch (offset) {
            dr => @as(u32, @truncate(r.seconds(cpu))),
            mr => r.regs.mr,
            lr => r.regs.lr,
            cr => 1, // started
            imsc => r.regs.imsc,
            ris => r.regs.ris,
            mis => r.regs.ris & r.regs.imsc,
            0xfe0...0xffc => if (offset % 4 == 0) id[@intCast((offset - 0xfe0) / 4)] else 0,
            else => 0,
        };
    }

    fn write(ctx: *anyopaque, cpu: u32, offset: u64, _: Size, value: u64) void {
        const r: *Pl031 = @ptrCast(@alignCast(ctx));
        const v: u32 = @truncate(value);
        switch (offset) {
            mr => {
                r.regs.mr = v;
                r.arm(cpu);
            },
            lr => {
                r.regs.lr = v;
                r.offset = 0;
                r.offset = @as(i64, v) - @as(i64, @intCast(r.seconds(cpu)));
                r.arm(cpu);
            },
            imsc => {
                r.regs.imsc = v & 1;
                r.setLine();
            },
            icr => if (v & 1 != 0) {
                r.regs.ris = 0;
                r.setLine();
            },
            else => {}, // RTCCR (always started), read-only registers
        }
    }
};

test Pl031 {
    const Clock = struct {
        ticks: u64 = 0,
        fn f(ctx: *anyopaque, _: u32) u64 {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            return c.ticks;
        }
    };
    var clock: Clock = .{};
    var rtc: Pl031 = .{ .epoch_ms = 1_800_000_000_000, .counter = .{ .ctx = &clock, .f = Clock.f } };
    const dev = rtc.device(0x0901_0000);
    try std.testing.expectEqual(1_800_000_000, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    clock.ticks = 3 * timer.frequency + 5;
    try std.testing.expectEqual(1_800_000_003, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    // Setting the time moves it, and it goes on from there.
    dev.write(dev.ctx, 0, Pl031.lr, .b32, 1_000);
    try std.testing.expectEqual(1_000, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    try std.testing.expectEqual(1_000, dev.read(dev.ctx, 0, Pl031.lr, .b32));
    clock.ticks += 10 * timer.frequency;
    try std.testing.expectEqual(1_010, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, Pl031.cr, .b32));
    try std.testing.expectEqual(0x31, dev.read(dev.ctx, 0, 0xfe0, .b32));
    try std.testing.expectEqual(0xb1, dev.read(dev.ctx, 0, 0xffc, .b32));
    rtc.reset();
    try std.testing.expectEqual(1_800_000_013, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    // The epoch to the millisecond: the seconds turn over when the host's do.
    rtc.epoch_ms = 1_800_000_000_400;
    clock.ticks = 599 * Pl031.ticks_per_ms;
    try std.testing.expectEqual(1_800_000_000, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    clock.ticks += Pl031.ticks_per_ms;
    try std.testing.expectEqual(1_800_000_001, dev.read(dev.ctx, 0, Pl031.dr, .b32));
    try std.testing.expectEqual(1_800_000_001_000, rtc.millis(0));
}

test "Pl031 alarm" {
    const Clock = struct {
        ticks: u64 = 0,
        fn f(ctx: *anyopaque, _: u32) u64 {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            return c.ticks;
        }
    };
    var clock: Clock = .{};
    var irq: u32 = 0;
    var gic: Gic = .{};
    gic.attach(0, &irq);
    gic.distWrite(0, 0x000, .b32, 1);
    gic.distWrite(0, 0x104, .b32, 0b100); // SPI 34
    gic.distWrite(0, 0x822, .b8, 1);
    gic.cpuWrite(0, 0x00, .b32, 1);
    gic.cpuWrite(0, 0x04, .b32, 0xff);
    var rtc: Pl031 = .{ .epoch_ms = 1_000_000_000_500, .counter = .{ .ctx = &clock, .f = Clock.f }, .gic = &gic, .irq = 34 };
    const dev = rtc.device(0x0901_0000);
    const ticks_per_s = timer.frequency;
    // Nothing armed: nothing to wait for.
    try std.testing.expectEqual(null, rtc.alarmCount(0));
    // An alarm 5 seconds ahead, enabled.
    dev.write(dev.ctx, 0, Pl031.mr, .b32, 1_000_000_005);
    dev.write(dev.ctx, 0, Pl031.icr, .b32, 1);
    dev.write(dev.ctx, 0, Pl031.imsc, .b32, 1);
    // It fires when the seconds turn over to the match value (the epoch is at .500).
    try std.testing.expectEqual(4_500 * Pl031.ticks_per_ms, rtc.alarmCount(0));
    clock.ticks = 4_500 * Pl031.ticks_per_ms - 1;
    rtc.update(0);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    try std.testing.expectEqual(0, irq);
    clock.ticks += 1;
    rtc.update(0);
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, Pl031.mis, .b32));
    try std.testing.expect(irq != 0);
    try std.testing.expectEqual(null, rtc.alarmCount(0));
    // Cleared, it stays clear: it fired once.
    dev.write(dev.ctx, 0, Pl031.icr, .b32, 1);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    try std.testing.expectEqual(0, irq);
    clock.ticks += 10 * ticks_per_s;
    rtc.update(0);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    // A match value in the past never fires; one at the time now fires at once.
    dev.write(dev.ctx, 0, Pl031.mr, .b32, 1_000_000_001);
    try std.testing.expectEqual(null, rtc.alarmCount(0));
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    dev.write(dev.ctx, 0, Pl031.mr, .b32, 1_000_000_015);
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, Pl031.ris, .b32));
    try std.testing.expect(irq != 0);
    // Masked, the raw interrupt is set but the line stays low.
    dev.write(dev.ctx, 0, Pl031.imsc, .b32, 0);
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl031.mis, .b32));
    dev.write(dev.ctx, 0, Pl031.icr, .b32, 1);
    // Setting the time back before the match value arms it again, and it counts in the new time.
    dev.write(dev.ctx, 0, Pl031.lr, .b32, 1_000_000_010);
    try std.testing.expectEqual(clock.ticks + 5 * ticks_per_s, rtc.alarmCount(0));
    rtc.reset();
    try std.testing.expectEqual(null, rtc.alarmCount(0));
}
