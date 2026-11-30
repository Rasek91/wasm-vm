//! PL011 UART. Bytes written to UARTDR go to a host-provided writer at once, so the transmit
//! FIFO is always empty. Input from the host (`receive`, the terminal's keystrokes) goes into a
//! receive FIFO much deeper than the PL011's 32 entries, so pasted text doesn't get lost; UARTDR
//! reads take it out. The control registers just hold their values; the PrimeCell ID registers
//! let Linux's AMBA bus match the driver.
//!
//! The interrupts work like QEMU's: every transmitted byte raises the TX interrupt status, which
//! UARTICR clears; the receive and receive timeout statuses are raised while the receive FIFO
//! holds data (a trigger level of one byte, and a timeout that has always passed). The line (an
//! SPI at the GIC) is high while a raised status is unmasked in UARTIMSC.

const std = @import("std");
const Device = @import("../vm/machine.zig").Device;
const Size = @import("../ir/ir.zig").Size;
const Gic = @import("gic.zig").Gic;
const snapshot = @import("../vm/snapshot.zig");

pub const Pl011 = struct {
    /// Receives every transmitted byte. Write errors drop the byte.
    out: *std.Io.Writer,
    /// The interrupt line.
    gic: *Gic,
    irq: u32,
    regs: Regs = .{},
    /// The receive FIFO: `rx_len` bytes from `rx_head` on (wrapping).
    rx: [rx_capacity]u8 = undefined,
    rx_head: u32 = 0,
    rx_len: u32 = 0,

    pub const rx_capacity = 4096;

    const Regs = struct {
        ilpr: u32 = 0,
        ibrd: u32 = 0,
        fbrd: u32 = 0,
        lcr_h: u32 = 0,
        cr: u32 = 0x300, // TXE, RXE
        ifls: u32 = 0x12,
        imsc: u32 = 0,
        /// Raw interrupt status.
        ris: u32 = 0,
        dmacr: u32 = 0,
    };

    const dr = 0x000;
    const rsr = 0x004;
    const fr = 0x018;
    const ilpr = 0x020;
    const ibrd = 0x024;
    const fbrd = 0x028;
    const lcr_h = 0x02c;
    const cr = 0x030;
    const ifls = 0x034;
    const imsc = 0x038;
    const ris = 0x03c;
    const mis = 0x040;
    const icr = 0x044;
    const dmacr = 0x048;
    const fr_rxfe = 1 << 4;
    const fr_rxff = 1 << 6;
    const fr_txfe = 1 << 7;
    pub const int_rx = 1 << 4;
    pub const int_tx = 1 << 5;
    pub const int_rt = 1 << 6;
    const int_all = 0x7ff;
    /// UARTPeriphID0–3 and UARTPCellID0–3 at 0xfe0–0xffc: an ARM PL011 r1p5.
    const id = [8]u8{ 0x11, 0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1 };
    pub const size = 0x1000;

    pub fn device(u: *Pl011, base: u64) Device {
        return .{ .base = base, .size = size, .ctx = u, .read = read, .write = write };
    }

    pub fn reset(u: *Pl011) void {
        u.regs = .{};
        u.rx_head = 0;
        u.rx_len = 0;
        u.update();
    }

    /// Snapshots (vm/snapshot.zig): the registers and the receive FIFO.
    pub fn save(u: *const Pl011, w: *snapshot.Writer) snapshot.Error!void {
        try w.value(u.regs);
        try w.value(u.rx_len);
        for (0..u.rx_len) |i| try w.value(u.rx[(u.rx_head + i) % rx_capacity]);
    }

    pub fn load(u: *Pl011, r: *snapshot.Reader) snapshot.Error!void {
        u.regs = try r.value(Regs);
        const n = try r.value(u32);
        if (n > rx_capacity) return error.Corrupt;
        @memcpy(u.rx[0..n], try r.bytes(n));
        u.rx_head = 0;
        u.rx_len = n;
        u.update();
    }

    /// Queues received bytes (with the bus lock held); returns how many fit.
    pub fn receive(u: *Pl011, bytes: []const u8) usize {
        const n = @min(bytes.len, rx_capacity - u.rx_len);
        for (bytes[0..n]) |b| {
            u.rx[(u.rx_head + u.rx_len) % rx_capacity] = b;
            u.rx_len += 1;
        }
        u.update();
        return n;
    }

    fn update(u: *Pl011) void {
        if (u.rx_len > 0) u.regs.ris |= int_rx | int_rt else u.regs.ris &= ~@as(u32, int_rx | int_rt);
        u.gic.setLevel(0, u.irq, u.regs.ris & u.regs.imsc != 0);
    }

    fn read(ctx: *anyopaque, _: u32, offset: u64, _: Size) u64 {
        const u: *Pl011 = @ptrCast(@alignCast(ctx));
        const r = &u.regs;
        return switch (offset) {
            dr => {
                if (u.rx_len == 0) return 0;
                const b = u.rx[u.rx_head];
                u.rx_head = (u.rx_head + 1) % rx_capacity;
                u.rx_len -= 1;
                u.update();
                return b;
            },
            fr => @as(u32, if (u.rx_len == 0) fr_rxfe else 0) | @as(u32, if (u.rx_len == rx_capacity) fr_rxff else 0) | fr_txfe,
            ilpr => r.ilpr,
            ibrd => r.ibrd,
            fbrd => r.fbrd,
            lcr_h => r.lcr_h,
            cr => r.cr,
            ifls => r.ifls,
            imsc => r.imsc,
            ris => r.ris,
            mis => r.ris & r.imsc,
            dmacr => r.dmacr,
            0xfe0...0xffc => if (offset % 4 == 0) id[@intCast((offset - 0xfe0) / 4)] else 0,
            else => 0, // RSR (no errors), reserved
        };
    }

    fn write(ctx: *anyopaque, _: u32, offset: u64, _: Size, value: u64) void {
        const u: *Pl011 = @ptrCast(@alignCast(ctx));
        const r = &u.regs;
        const v: u32 = @truncate(value);
        switch (offset) {
            dr => {
                u.out.writeByte(@truncate(value)) catch {};
                r.ris |= int_tx;
            },
            ilpr => r.ilpr = v & 0xff,
            ibrd => r.ibrd = v & 0xffff,
            fbrd => r.fbrd = v & 0x3f,
            lcr_h => r.lcr_h = v & 0xff,
            cr => r.cr = v & 0xff87,
            ifls => r.ifls = v & 0x3f,
            imsc => r.imsc = v & int_all,
            icr => r.ris &= ~v,
            dmacr => r.dmacr = v & 7,
            else => {}, // RSR/ECR (no errors), read-only and reserved registers
        }
        u.update();
    }
};

test Pl011 {
    var buffer: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var irq: u32 = 0;
    var gic: Gic = .{};
    gic.attach(0, &irq);
    gic.distWrite(0, 0x000, .b32, 1);
    gic.distWrite(0, 0x104, .b32, 0b10); // SPI 33
    gic.distWrite(0, 0x821, .b8, 1);
    gic.cpuWrite(0, 0x00, .b32, 1);
    gic.cpuWrite(0, 0x04, .b32, 0xff);
    var uart: Pl011 = .{ .out = &out, .gic = &gic, .irq = 33 };
    const dev = uart.device(0x0900_0000);

    dev.write(dev.ctx, 0, Pl011.dr, .b32, 'h');
    dev.write(dev.ctx, 0, Pl011.dr, .b8, 'i');
    dev.write(dev.ctx, 0, Pl011.cr, .b32, 0x301);
    try std.testing.expectEqualStrings("hi", out.buffered());
    try std.testing.expectEqual(0x90, dev.read(dev.ctx, 0, Pl011.fr, .b32));
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, Pl011.dr, .b32));
    try std.testing.expectEqual(0x301, dev.read(dev.ctx, 0, Pl011.cr, .b32));
    try std.testing.expectEqual(0x11, dev.read(dev.ctx, 0, 0xfe0, .b32));
    try std.testing.expectEqual(0xb1, dev.read(dev.ctx, 0, 0xffc, .b32));

    // The TX interrupt: raised by the bytes sent, signaled once unmasked, cleared by UARTICR.
    try std.testing.expectEqual(Pl011.int_tx, dev.read(dev.ctx, 0, Pl011.ris, .b32));
    try std.testing.expectEqual(0, irq);
    dev.write(dev.ctx, 0, Pl011.imsc, .b32, Pl011.int_tx);
    try std.testing.expectEqual(Pl011.int_tx, dev.read(dev.ctx, 0, Pl011.mis, .b32));
    try std.testing.expectEqual(1, irq);
    dev.write(dev.ctx, 0, Pl011.icr, .b32, Pl011.int_tx);
    try std.testing.expectEqual(0, irq);
    dev.write(dev.ctx, 0, Pl011.dr, .b8, '!');
    try std.testing.expectEqual(1, irq);
    uart.reset();
    try std.testing.expectEqual(0, irq);

    // Receiving: the FIFO fills, UARTDR empties it, and the RX and RT statuses follow it.
    dev.write(dev.ctx, 0, Pl011.imsc, .b32, Pl011.int_rx | Pl011.int_rt);
    try std.testing.expectEqual(0x90, dev.read(dev.ctx, 0, Pl011.fr, .b32));
    try std.testing.expectEqual(2, uart.receive("ab"));
    try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual(0x80, dev.read(dev.ctx, 0, Pl011.fr, .b32));
    try std.testing.expectEqual(Pl011.int_rx | Pl011.int_rt, dev.read(dev.ctx, 0, Pl011.mis, .b32));
    try std.testing.expectEqual('a', dev.read(dev.ctx, 0, Pl011.dr, .b32));
    // UARTICR can't clear them while data is left.
    dev.write(dev.ctx, 0, Pl011.icr, .b32, Pl011.int_rx | Pl011.int_rt);
    try std.testing.expectEqual(1, irq);
    try std.testing.expectEqual('b', dev.read(dev.ctx, 0, Pl011.dr, .b32));
    try std.testing.expectEqual(0, irq);
    try std.testing.expectEqual(0x90, dev.read(dev.ctx, 0, Pl011.fr, .b32));
    // A full FIFO takes no more.
    const many: [Pl011.rx_capacity + 10]u8 = @splat('x');
    try std.testing.expectEqual(Pl011.rx_capacity, uart.receive(&many));
    try std.testing.expectEqual(0, uart.receive("y"));
    try std.testing.expectEqual(0xc0, dev.read(dev.ctx, 0, Pl011.fr, .b32));
}
