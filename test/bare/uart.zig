//! Bare-metal PL011 receive test: with the RX and receive timeout interrupts unmasked (SPI 33),
//! waits in WFI for a line from the host (`uart ready` asks for it), ended by CR or LF. The IRQ
//! handler takes one byte per interrupt, so the interrupt must stay raised while the FIFO holds
//! more. Afterwards the FIFO is empty (UARTFR.RXFE) and no interrupt is left. It prints
//! `uart got <line>` and `uart ok`, or `uart FAIL <case>...`, on the PL011 and spins on `b .`.

const rt = @import("rt.zig");

pub const panic = rt.panic;

const uart_fr: *volatile u32 = @ptrFromInt(0x0900_0018);
const uart_imsc: *volatile u32 = @ptrFromInt(0x0900_0038);
const uart_ris: *volatile u32 = @ptrFromInt(0x0900_003c);
const uart_mis: *volatile u32 = @ptrFromInt(0x0900_0040);
const uart_icr: *volatile u32 = @ptrFromInt(0x0900_0044);
const fr_rxfe = 1 << 4;
const int_rx = 1 << 4;
const int_rt = 1 << 6;

var failures: u32 = 0;
var line: [64]u8 = undefined;
var len: u32 = 0;
var done: bool = false;
var irqs: u32 = 0;

fn check(case: u32, ok: bool) void {
    if (ok) return;
    if (failures == 0) rt.print("uart FAIL");
    failures += 1;
    rt.print(" ");
    rt.printHex(case);
}

export fn main() void {
    // Nothing received yet.
    check(0x01, uart_fr.* & fr_rxfe != 0);
    check(0x02, uart_ris.* & (int_rx | int_rt) == 0);
    rt.gicInit();
    rt.gicEnable(33, 0xa0);
    uart_icr.* = 0x7ff;
    uart_imsc.* = int_rx | int_rt;
    rt.print("uart ready\n");
    rt.enableIrqs();
    while (!@atomicLoad(bool, &done, .acquire)) asm volatile ("wfi" ::: .{ .memory = true });
    rt.disableIrqs();
    check(0x03, uart_fr.* & fr_rxfe != 0);
    check(0x04, uart_mis.* == 0);
    // One interrupt per byte (or more: the receive timeout raises it too).
    check(0x05, irqs >= len);
    if (failures == 0) {
        rt.print("uart got ");
        rt.print(line[0..len]);
        rt.print("\nuart ok\n");
    } else {
        rt.print("\n");
    }
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    _ = f;
    if (vector != rt.irq_el1) {
        rt.print("uart FAIL unexpected exception\n");
        rt.halt();
    }
    const iar = rt.gicc(rt.gicc_iar).*;
    if (iar & 0x3ff == 33) {
        irqs += 1;
        check(0x10, uart_mis.* & (int_rx | int_rt) != 0);
        // One byte only: the line stays high while more are waiting.
        const byte: u8 = @truncate(@as(*volatile u32, @ptrFromInt(0x0900_0000)).*);
        // A terminal's Enter sends CR (a Linux tty turns it into LF).
        if (byte == '\r' or byte == '\n') {
            @atomicStore(bool, &done, true, .release);
        } else if (len < line.len) {
            line[len] = byte;
            len += 1;
        }
    }
    rt.gicc(rt.gicc_eoir).* = iar;
}
