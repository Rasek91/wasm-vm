//! The VM generation ID (Linux drivers/virt/vmgenid.c, device tree `microsoft,vmgenid`): 16 bytes
//! that change whenever the machine goes on from a copy of itself, here a resumed snapshot. The
//! kernel reads them at boot (as device randomness) and again when the device interrupts (SPI `irq`,
//! edge-triggered); if they changed it reseeds its RNG at once (`add_vmfork_randomness`), so two
//! machines resumed from one snapshot draw different random numbers from then on.
//!
//! The bytes are read-only to the guest. The host sets them before boot (from the RNG seed, so
//! check mode's are the same every run) and `renew`s them after a resume, which pulses the line.
//! They aren't in the snapshot: the guest only reads them at those two points.

const std = @import("std");
const Device = @import("../vm/machine.zig").Device;
const Size = @import("../ir/ir.zig").Size;
const Gic = @import("gic.zig").Gic;

pub const Vmgenid = struct {
    id: [16]u8 = @splat(0),
    /// The interrupt's line (none: a test without a GIC).
    gic: ?*Gic = null,
    irq: u32 = 0,

    pub const size = 0x1000;

    pub fn device(v: *Vmgenid, base: u64) Device {
        return .{ .base = base, .size = size, .ctx = v, .read = read, .write = write };
    }

    /// A new generation ID, and the interrupt that tells the guest (the caller holds the device
    /// lock). The line goes up and down again: an edge, which the GIC latches.
    pub fn renew(v: *Vmgenid, id: [16]u8) void {
        v.id = id;
        if (v.gic) |g| {
            g.setLevel(0, v.irq, true);
            g.setLevel(0, v.irq, false);
        }
    }

    fn read(ctx: *anyopaque, _: u32, offset: u64, s: Size) u64 {
        const v: *Vmgenid = @ptrCast(@alignCast(ctx));
        var out: u64 = 0;
        for (0..s.bytes()) |i| {
            const at = offset + i;
            if (at < v.id.len) out |= @as(u64, v.id[@intCast(at)]) << @intCast(8 * i);
        }
        return out;
    }

    fn write(_: *anyopaque, _: u32, _: u64, _: Size, _: u64) void {}
};

test Vmgenid {
    var v: Vmgenid = .{};
    const dev = v.device(0x0902_0000);
    v.renew(.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
    try std.testing.expectEqual(0x0807060504030201, dev.read(dev.ctx, 0, 0, .b64));
    try std.testing.expectEqual(0x100f0e0d0c0b0a09, dev.read(dev.ctx, 0, 8, .b64));
    try std.testing.expectEqual(0x0c0b, dev.read(dev.ctx, 0, 10, .b16));
    try std.testing.expectEqual(0x10, dev.read(dev.ctx, 0, 15, .b32));
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 16, .b64));
    dev.write(dev.ctx, 0, 0, .b64, 0);
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, 0, .b8));
}
