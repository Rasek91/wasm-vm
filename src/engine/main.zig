const std = @import("std");
const build_options = @import("build_options");
const machine = @import("vm/machine.zig");
const state = @import("cpu/state.zig");
const BlockCache = @import("ir/block_cache.zig").BlockCache;

/// The engine version as `major << 16 | minor << 8 | patch`, so JS reads it from one i32.
export fn version() u32 {
    return comptime pack(build_options.version);
}

fn pack(v: std.SemanticVersion) u32 {
    return @as(u32, @as(u8, @intCast(v.major))) << 16 |
        @as(u32, @as(u8, @intCast(v.minor))) << 8 |
        @as(u8, @intCast(v.patch));
}

// A single machine with a single vCPU, just enough to link the core into the wasm builds.
// The core itself takes all state as arguments; stage 3 designs the real JS API, and stage 5c
// gives every vCPU worker its own slot, block cache and stack.
var vm: machine.Machine = undefined;
var cpu0: state.Slot align(state.stride) = undefined;
var cache0: BlockCache = undefined;
var uart_buffer: [4096]u8 = undefined;
var uart_out: std.Io.Writer = .fixed(&uart_buffer);

const wasm_page = 64 << 10;

/// Uses the wasm pages [ram_page, ram_page + ram_pages) as guest RAM (ram_page > 0) and resets
/// vCPU 0 to the start of RAM. Page numbers keep the interface 32-bit for both memory models.
export fn vm_init(ram_page: u32, ram_pages: u32) void {
    const ram: [*]u8 = @ptrFromInt(@as(usize, ram_page) * wasm_page);
    vm.init(ram[0 .. @as(usize, ram_pages) * wasm_page], &uart_out);
    cpu0 = .{ .state = .{ .pc = machine.ram_base } };
    cache0.reset();
}

/// Runs vCPU 0 for about `budget` guest instructions and returns why it stopped
/// (the tag of `machine.Stop`).
export fn vm_run(budget: u32) u32 {
    const stop = vm.run(.{ .state = &cpu0.state, .cache = &cache0 }, budget);
    return @intFromEnum(std.meta.activeTag(stop));
}

test {
    _ = @import("boot/elf.zig");
    _ = @import("cpu/a64/decode.zig");
    _ = @import("cpu/a64/lower_int.zig");
    _ = @import("cpu/a64/lower_mem.zig");
    _ = @import("cpu/a64/tests.zig");
    _ = @import("dev/pl011.zig");
    _ = @import("ir/block_cache.zig");
    _ = @import("ir/interp.zig");
    _ = @import("ir/ir.zig");
    _ = machine;
}

test pack {
    try std.testing.expectEqual(0x010203, pack(.{ .major = 1, .minor = 2, .patch = 3 }));
}

test version {
    const v = version();
    try std.testing.expectEqual(build_options.version.major, v >> 16);
    try std.testing.expectEqual(build_options.version.minor, v >> 8 & 0xff);
    try std.testing.expectEqual(build_options.version.patch, v & 0xff);
}
