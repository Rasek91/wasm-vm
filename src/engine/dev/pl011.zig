//! PL011 UART, transmit side only: bytes written to UARTDR go to a host-provided writer, and the
//! flag register always reports an empty transmit FIFO.

const std = @import("std");
const Device = @import("../vm/machine.zig").Device;
const Size = @import("../ir/ir.zig").Size;

pub const Pl011 = struct {
    /// Receives every transmitted byte. Write errors drop the byte.
    out: *std.Io.Writer,

    const dr = 0x000;
    const fr = 0x018;
    const fr_rxfe = 1 << 4;
    const fr_txfe = 1 << 7;
    pub const size = 0x1000;

    pub fn device(u: *Pl011, base: u64) Device {
        return .{ .base = base, .size = size, .ctx = u, .read = read, .write = write };
    }

    fn read(_: *anyopaque, offset: u64, _: Size) u64 {
        return switch (offset) {
            fr => fr_rxfe | fr_txfe,
            else => 0,
        };
    }

    fn write(ctx: *anyopaque, offset: u64, _: Size, value: u64) void {
        const u: *Pl011 = @ptrCast(@alignCast(ctx));
        if (offset == dr) u.out.writeByte(@truncate(value)) catch {};
    }
};

test Pl011 {
    var buffer: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var uart: Pl011 = .{ .out = &out };
    const dev = uart.device(0x0900_0000);

    dev.write(dev.ctx, Pl011.dr, .b32, 'h');
    dev.write(dev.ctx, Pl011.dr, .b8, 'i');
    dev.write(dev.ctx, 0x30, .b32, 'x'); // UARTCR: ignored
    try std.testing.expectEqualStrings("hi", out.buffered());
    try std.testing.expectEqual(0x90, dev.read(dev.ctx, Pl011.fr, .b32));
    try std.testing.expectEqual(0, dev.read(dev.ctx, Pl011.dr, .b32));
}
