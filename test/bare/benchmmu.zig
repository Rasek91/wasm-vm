//! bench.zig with the MMU on: the image mapped one-to-one in 4 KiB pages (rt.zig), so every
//! load and store goes through the TLB. It prints `benchmmu ok <checksum>` or
//! `benchmmu FAIL <checksum>` on the PL011 and spins on `b .`.

const rt = @import("rt.zig");
const bench = @import("bench.zig");

pub const panic = rt.panic;

var l1: rt.Table align(4096) = undefined;
var pool: [2]rt.Table align(4096) = undefined;

export fn main() void {
    var space = rt.Space.init(&l1, &pool);
    rt.kernelMap(&space);
    rt.enableMmu(@intFromPtr(&l1), @intFromPtr(&l1));
    bench.report("benchmmu", bench.run());
}

pub fn exception(f: *rt.Frame, vector: u64) void {
    rt.print("benchmmu FAIL exception ");
    rt.printHex(vector);
    rt.printHex(f.esr);
    rt.printHex(f.elr);
    rt.printHex(f.far);
    rt.print("\n");
    rt.halt();
}
