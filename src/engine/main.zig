//! The JS bridge: wasm exports that let a worker set up the machine on the shared memory, load a
//! bare ELF, run vCPU 0 in budget slices and drain the PL011 output.
//!
//! The interface is 32-bit on purpose (u32 page numbers, offsets and lengths), so the same JS
//! drives the wasm32 and the wasm64 build. Only the u64 counters (`vm_pc`, `vm_insns`) are
//! i64 results, which JS sees as a BigInt in both builds.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const machine = @import("vm/machine.zig");
const state = @import("cpu/state.zig");
const elf = @import("boot/elf.zig");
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

/// Result codes of `vm_init` and `vm_load_elf` (mirrored in web/worker.js).
pub const Status = enum(u32) {
    ok,
    /// The guest RAM pages overlap the engine's own data or lie outside the memory.
    bad_ram,
    /// The ELF is longer than `vm_elf_capacity`.
    too_large,
    invalid_elf,
    not_aarch64,
    segment_outside_ram,

    fn of(err: elf.Error) Status {
        return switch (err) {
            error.InvalidElf => .invalid_elf,
            error.NotAarch64 => .not_aarch64,
            error.SegmentOutsideRam => .segment_outside_ram,
        };
    }
};

/// Everything JS drives: the machine, vCPU 0 and the PL011 output not yet drained.
/// Stage 5c gives every vCPU worker its own slot, block cache and stack.
pub const Vm = struct {
    machine: machine.Machine,
    cpu: state.Slot align(state.stride),
    cache: BlockCache,
    insns: u64,
    uart_buffer: [64 << 10]u8,
    uart_out: std.Io.Writer,

    /// Sets up the machine on `ram` in place (`vm` must not move afterwards).
    pub fn init(vm: *Vm, ram: []u8) void {
        vm.uart_out = .fixed(&vm.uart_buffer);
        vm.machine.init(ram, &vm.uart_out);
        vm.reset(machine.ram_base);
    }

    /// Clears vCPU 0, its block cache and the instruction count, and points the PC at `pc`.
    fn reset(vm: *Vm, pc: u64) void {
        vm.cpu = .{ .state = .{ .pc = pc } };
        vm.cache.reset();
        vm.insns = 0;
    }

    /// Copies a bare ELF into RAM and resets vCPU 0 to its entry point.
    pub fn loadElf(vm: *Vm, image: []const u8) elf.Error!void {
        vm.reset(try vm.machine.loadElf(image));
    }

    pub fn run(vm: *Vm, budget: u64) machine.Stop {
        return vm.machine.run(.{ .state = &vm.cpu.state, .cache = &vm.cache, .insns = &vm.insns }, budget);
    }

    /// The PL011 output since the last call. Valid until the next `run`.
    pub fn takeUart(vm: *Vm) []const u8 {
        const out = vm.uart_out.buffered();
        vm.uart_out.end = 0;
        return out;
    }
};

// The one VM, driven by the one worker. Like all engine statics it lives in the shared memory, so
// with more vCPU workers (stage 5c) every instance would see the same one.
var instance: Vm = undefined;
var elf_buffer: [1 << 20]u8 = undefined;

const wasm_page = 64 << 10;

/// Uses the wasm pages [ram_page, ram_page + ram_pages) as guest RAM and resets vCPU 0 to the
/// start of RAM. Returns a `Status`.
export fn vm_init(ram_page: u32, ram_pages: u32) u32 {
    if (!ramFits(ram_page, ram_pages)) return @intFromEnum(Status.bad_ram);
    const ram: [*]u8 = @ptrFromInt(@as(usize, ram_page) * wasm_page);
    instance.init(ram[0 .. @as(usize, ram_pages) * wasm_page]);
    return @intFromEnum(Status.ok);
}

/// Whether the pages are above the engine's own data and stack (`__heap_base`) and inside
/// the memory.
fn ramFits(first: usize, len: usize) bool {
    if (first == 0 or len == 0) return false;
    if (!builtin.target.cpu.arch.isWasm()) return true;
    const heap_base = @intFromPtr(@extern(*const u8, .{ .name = "__heap_base" }));
    return first * wasm_page >= heap_base and first + len <= @wasmMemorySize(0);
}

/// Where JS copies an ELF image before `vm_load_elf`, and how many bytes fit there.
export fn vm_elf_buffer() u32 {
    return @intCast(@intFromPtr(&elf_buffer));
}

export fn vm_elf_capacity() u32 {
    return elf_buffer.len;
}

/// Loads the first `len` bytes of the ELF buffer and resets vCPU 0 to its entry point.
/// Returns a `Status`.
export fn vm_load_elf(len: u32) u32 {
    if (len > elf_buffer.len) return @intFromEnum(Status.too_large);
    instance.loadElf(elf_buffer[0..len]) catch |err| return @intFromEnum(Status.of(err));
    return @intFromEnum(Status.ok);
}

/// Runs vCPU 0 for about `budget` guest instructions and returns why it stopped: the tag of
/// `machine.Stop` (0 budget, 1 self_loop, 2 undefined_instruction, 3 bus_error).
export fn vm_run(budget: u32) u32 {
    return @intFromEnum(std.meta.activeTag(instance.run(budget)));
}

/// vCPU 0's PC: the next instruction, or the one that stopped the last `vm_run`.
export fn vm_pc() u64 {
    return instance.cpu.state.pc;
}

/// Guest instructions executed since `vm_init` or `vm_load_elf`.
export fn vm_insns() u64 {
    return instance.insns;
}

/// Where the PL011 output is buffered.
export fn vm_uart_buffer() u32 {
    return @intCast(@intFromPtr(&instance.uart_buffer));
}

/// The number of PL011 bytes at `vm_uart_buffer` since the last call. JS copies them out
/// before the next `vm_run`.
export fn vm_uart_take() u32 {
    return @intCast(instance.takeUart().len);
}

comptime {
    // web/worker.js names the stop reasons by these numbers.
    const tags = std.meta.tags(std.meta.Tag(machine.Stop));
    for (.{ "budget", "self_loop", "undefined_instruction", "bus_error" }, tags) |name, tag| {
        std.debug.assert(std.mem.eql(u8, name, @tagName(tag)));
    }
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

test Vm {
    const gpa = std.testing.allocator;
    const t = try gpa.create(Vm);
    defer gpa.destroy(t);
    const ram = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(ram);
    t.init(ram);

    // The worker's loop: load from a buffer, run in small slices, drain the UART after each.
    try t.loadElf(@embedFile("hello.elf"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var slices: u32 = 0;
    const stop = while (true) : (slices += 1) {
        const stop = t.run(10);
        try out.appendSlice(gpa, t.takeUart());
        if (stop != .budget) break stop;
    };
    try std.testing.expectEqual(machine.Stop.self_loop, stop);
    try std.testing.expectEqualStrings("hello\n", out.items);
    try std.testing.expect(slices > 1);
    try std.testing.expect(t.insns >= 10 * slices);
    try std.testing.expectEqualStrings("", t.takeUart());

    // Loading again starts over.
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expectEqual(0, t.insns);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(1000));
    try std.testing.expectEqualStrings("hello\n", t.takeUart());

    try std.testing.expectError(error.InvalidElf, t.loadElf("not an elf"));
}

test Status {
    try std.testing.expectEqual(Status.invalid_elf, Status.of(error.InvalidElf));
    try std.testing.expect(!ramFits(0, 1));
    try std.testing.expect(!ramFits(1, 0));
}
