//! The JS bridge: wasm exports that let a worker set up the machine on the shared memory, load a
//! bare ELF or boot a Linux kernel, run vCPU 0 in budget slices on the host's clock and drain
//! the PL011 output, and the one import the JIT needs (`jit_compile`, web/jit.js).
//!
//! The interface is 32-bit on purpose (u32 page numbers, offsets and lengths), so the same JS
//! drives the wasm32 and the wasm64 build. Only the u64 counters (`vm_pc`, `vm_insns`,
//! `vm_stat`) are i64 results, which JS sees as a BigInt in both builds, and times are f64
//! milliseconds.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const machine = @import("vm/machine.zig");
const Check = @import("vm/check.zig").Check;
const state = @import("cpu/state.zig");
const elf = @import("boot/elf.zig");
const image = @import("boot/image.zig");
const dtb = @import("vm/dtb.zig");
const timer = @import("dev/timer.zig");
const BlockCache = @import("ir/block_cache.zig").BlockCache;
const Jit = @import("jit/module.zig").Jit;
const Tlb = @import("cpu/tlb.zig").Tlb;
const exception = @import("cpu/exception.zig");

const is_wasm = builtin.target.cpu.arch.isWasm();

/// The engine version as `major << 16 | minor << 8 | patch`, so JS reads it from one i32.
export fn version() u32 {
    return comptime pack(build_options.version);
}

fn pack(v: std.SemanticVersion) u32 {
    return @as(u32, @as(u8, @intCast(v.major))) << 16 |
        @as(u32, @as(u8, @intCast(v.minor))) << 8 |
        @as(u8, @intCast(v.patch));
}

/// Result codes of `vm_init`, `vm_check_init`, `vm_load_elf`, `vm_load_kernel`, `vm_set_initrd`
/// and `vm_boot` (mirrored in web/vm.js).
pub const Status = enum(u32) {
    ok,
    /// The guest RAM pages overlap the engine's own data or lie outside the memory.
    bad_ram,
    /// The ELF is longer than `vm_elf_capacity`.
    too_large,
    invalid_elf,
    not_aarch64,
    segment_outside_ram,
    /// Not an arm64 Image, Image.gz or EFI zboot image.
    not_a_kernel,
    unsupported_compression,
    bad_compression,
    /// `vm_boot` before a kernel was loaded.
    no_kernel,

    fn of(err: elf.Error) Status {
        return switch (err) {
            error.InvalidElf => .invalid_elf,
            error.NotAarch64 => .not_aarch64,
            error.SegmentOutsideRam => .segment_outside_ram,
        };
    }

    fn ofImage(err: image.Error) Status {
        return switch (err) {
            error.NotAKernel => .not_a_kernel,
            error.UnsupportedCompression => .unsupported_compression,
            error.BadCompression => .bad_compression,
            error.TooLarge => .too_large,
        };
    }
};

/// Everything JS drives: the machine, vCPU 0, its JIT and the PL011 output not yet drained.
/// Stage 5c gives every vCPU worker its own slot, block cache, TLB, JIT and stack.
pub const Vm = struct {
    machine: machine.Machine,
    cpu: state.Slot align(state.stride),
    cache: BlockCache,
    tlb: Tlb,
    jit: Jit,
    jit_on: bool,
    /// Check mode's reference interpreter, if on.
    check: ?*Check,
    uart_buffer: [64 << 10]u8,
    uart_out: std.Io.Writer,
    /// The kernel loaded by `loadKernel`, and the initrd (RAM offsets).
    kernel: ?image.Kernel,
    initrd: ?[2]usize,
    dtb_builder: dtb.Builder,

    /// Sets up the machine on `ram` in place (`vm` must not move afterwards), with the JIT and
    /// check mode off. `code_pages` needs `machine.CodeMap.len(ram.len)` bytes.
    pub fn init(vm: *Vm, ram: []u8, code_pages: []u8) void {
        vm.uart_out = .fixed(&vm.uart_buffer);
        vm.machine.init(ram, code_pages, &vm.uart_out);
        vm.jit_on = false;
        vm.check = null;
        vm.kernel = null;
        vm.initrd = null;
        vm.reset(machine.ram_base, 0);
    }

    /// Clears vCPU 0 (with X0 = `x0`), its block cache, the code map, the devices and the
    /// counters, and points the PC at `pc`.
    fn reset(vm: *Vm, pc: u64, x0: u64) void {
        vm.cpu = .{ .state = .{ .pc = pc } };
        vm.cpu.state.regs[0] = x0;
        vm.machine.attach(&vm.cpu.state);
        vm.machine.resetDevices();
        vm.cache.reset();
        vm.tlb = .{};
        @memset(vm.machine.code.pages, 0);
        vm.jit.stats = .{};
        vm.cache.counters = .{};
        if (vm.check) |c| c.reset(&vm.machine, &vm.cpu.state);
    }

    /// Copies a bare ELF into RAM and resets vCPU 0 to its entry point. HVC stays UNDEFINED.
    pub fn loadElf(vm: *Vm, file: []const u8) elf.Error!void {
        vm.machine.psci = false;
        vm.reset(try vm.machine.loadElf(file), 0);
    }

    /// Unpacks the kernel file the host staged at RAM offset `at` (`image.stageOffset`).
    pub fn loadKernel(vm: *Vm, at: usize, len: usize) image.Error!void {
        vm.kernel = null;
        vm.initrd = null;
        vm.kernel = try image.load(vm.machine.bus.ram, at, len);
    }

    /// Generates the device tree and resets vCPU 0 to the kernel's entry, with PSCI on.
    pub fn boot(vm: *Vm, cmdline: []const u8, seed: []const u8) (dtb.Error || error{NoKernel})!void {
        const kernel = vm.kernel orelse return error.NoKernel;
        const ram = vm.machine.bus.ram;
        const initrd: ?[2]u64 = if (vm.initrd) |r| .{ machine.ram_base + r[0], machine.ram_base + r[1] } else null;
        _ = try dtb.generate(&vm.dtb_builder, .{
            .ram_size = ram.len,
            .n_cpus = vm.machine.n_cpus,
            .bootargs = cmdline,
            .initrd = initrd,
            .seed = seed,
        }, ram[0..image.dtb_max]);
        vm.machine.psci = true;
        vm.reset(machine.ram_base + kernel.entry, machine.ram_base);
    }

    pub fn vcpu(vm: *Vm) machine.Vcpu {
        return .{ .state = &vm.cpu.state, .cache = &vm.cache, .tlb = &vm.tlb, .jit = if (vm.jit_on) &vm.jit else null };
    }

    /// Runs about `budget` instructions, with the counter synced to the host time `now` (in
    /// counter ticks) first.
    pub fn run(vm: *Vm, budget: u64, now: u64) machine.Stop {
        vm.machine.syncTime(vm.vcpu(), now);
        if (vm.check) |c| {
            c.syncTime(now);
            return c.run(&vm.machine, vm.vcpu(), budget);
        }
        return vm.machine.run(vm.vcpu(), budget);
    }

    /// The PL011 output since the last call. Valid until the next `run`.
    pub fn takeUart(vm: *Vm) []const u8 {
        const out = vm.uart_out.buffered();
        vm.uart_out.end = 0;
        if (vm.check) |c| c.takeUart();
        return out;
    }
};

// The one VM, driven by the one worker. Like all engine statics it lives in the shared memory, so
// with more vCPU workers (stage 5c) every instance would see the same one.
var instance: Vm = undefined;
var check_instance: Check = undefined;
var elf_buffer: [1 << 20]u8 = undefined;
/// Where JS puts the kernel command line and the RNG seed for `vm_boot`.
var boot_buffer: [4096]u8 = undefined;
/// The free memory between the engine's data and the guest RAM, handed out by `vm_init` and
/// `vm_check_init` (code maps).
var heap: []u8 = &.{};

const wasm_page = 64 << 10;

/// Imported from web/jit.js: compiles the wasm module at [ptr, ptr + len), whose element
/// segment places its function at `table_index`, and instantiates it. 1 on success.
extern "env" fn jit_compile(ptr: u32, len: u32, table_index: u32) u32;

fn install(bytes: []const u8, table_index: u32) bool {
    if (!is_wasm) return false;
    return jit_compile(@intCast(@intFromPtr(bytes.ptr)), @intCast(bytes.len), table_index) == 1;
}

/// Uses the wasm pages [ram_page, ram_page + ram_pages) as guest RAM and resets vCPU 0 to the
/// start of RAM. The JIT and check mode start off. Returns a `Status`.
export fn vm_init(ram_page: u32, ram_pages: u32) u32 {
    if (!inMemory(ram_page, ram_pages)) return @intFromEnum(Status.bad_ram);
    heap = engineHeap(ram_page) orelse return @intFromEnum(Status.bad_ram);
    const ram = pages(ram_page, ram_pages);
    const code_pages = alloc(machine.CodeMap.len(ram.len)) orelse return @intFromEnum(Status.bad_ram);
    instance.init(ram, code_pages);
    return @intFromEnum(Status.ok);
}

/// Turns on the JIT: regions go to the funcref table from slot `table_base` on, and a block is
/// compiled after `threshold` interpreted runs.
export fn vm_jit_init(table_base: u32, threshold: u32) void {
    instance.jit.init(install, table_base, threshold);
    instance.jit_on = true;
}

/// Turns on check mode, with the reference machine's RAM at [shadow_page, shadow_page + the
/// RAM's pages). Call after `vm_init`. Returns a `Status`.
export fn vm_check_init(shadow_page: u32) u32 {
    const ram = instance.machine.bus.ram;
    const n: u32 = @intCast(ram.len / wasm_page);
    const ram_page: u32 = @intCast(@intFromPtr(ram.ptr) / wasm_page);
    if (!inMemory(shadow_page, n) or shadow_page < ram_page + n and ram_page < shadow_page + n)
        return @intFromEnum(Status.bad_ram);
    const code_pages = alloc(machine.CodeMap.len(ram.len)) orelse return @intFromEnum(Status.bad_ram);
    check_instance.init(pages(shadow_page, n), code_pages, &instance.uart_out);
    instance.check = &check_instance;
    check_instance.reset(&instance.machine, &instance.cpu.state);
    return @intFromEnum(Status.ok);
}

fn pages(first: u32, n: u32) []u8 {
    const p: [*]u8 = @ptrFromInt(@as(usize, first) * wasm_page);
    return p[0 .. @as(usize, n) * wasm_page];
}

/// Whether the pages lie inside the memory and above the engine's own data and stack
/// (`__heap_base`).
fn inMemory(first: usize, len: usize) bool {
    if (first == 0 or len == 0) return false;
    if (!is_wasm) return true;
    return first * wasm_page >= heapBase() and first + len <= @wasmMemorySize(0);
}

fn heapBase() usize {
    return @intFromPtr(@extern(*const u8, .{ .name = "__heap_base" }));
}

/// The memory from `__heap_base` to the RAM.
fn engineHeap(ram_page: u32) ?[]u8 {
    if (!is_wasm) return null;
    const start = std.mem.alignForward(usize, heapBase(), 16);
    const end = @as(usize, ram_page) * wasm_page;
    if (end < start) return null;
    const p: [*]u8 = @ptrFromInt(start);
    return p[0 .. end - start];
}

fn alloc(len: usize) ?[]u8 {
    const n = std.mem.alignForward(usize, len, 16);
    if (n > heap.len) return null;
    defer heap = heap[n..];
    return heap[0..len];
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

/// The wasm page where JS copies a kernel file of `len` bytes (at the top of guest RAM), or 0
/// if it doesn't fit.
export fn vm_kernel_buffer(len: u32) u32 {
    const at = image.stageOffset(instance.machine.bus.ram.len, len) orelse return 0;
    return ramPage(at);
}

fn ramPage(offset: usize) u32 {
    return @intCast((@intFromPtr(instance.machine.bus.ram.ptr) + offset) / wasm_page);
}

/// Unpacks the kernel file of `len` bytes at `vm_kernel_buffer(len)`. Returns a `Status`.
export fn vm_load_kernel(len: u32) u32 {
    const at = image.stageOffset(instance.machine.bus.ram.len, len) orelse return @intFromEnum(Status.too_large);
    instance.loadKernel(at, len) catch |err| return @intFromEnum(Status.ofImage(err));
    return @intFromEnum(Status.ok);
}

/// The wasm page where JS copies an initrd of `len` bytes (after the kernel), or 0 if there is
/// no kernel or no room.
export fn vm_initrd_buffer(len: u32) u32 {
    const kernel = instance.kernel orelse return 0;
    const at = image.initrdOffset(kernel);
    if (at + len > instance.machine.bus.ram.len) return 0;
    return ramPage(at);
}

/// Declares the `len` bytes at `vm_initrd_buffer(len)` the initrd. Returns a `Status`.
export fn vm_set_initrd(len: u32) u32 {
    if (vm_initrd_buffer(len) == 0) return @intFromEnum(Status.too_large);
    const at = image.initrdOffset(instance.kernel.?);
    instance.initrd = .{ at, at + len };
    return @intFromEnum(Status.ok);
}

/// Where JS writes the command line and then the RNG seed for `vm_boot`, and how much fits.
export fn vm_boot_buffer() u32 {
    return @intCast(@intFromPtr(&boot_buffer));
}

export fn vm_boot_capacity() u32 {
    return boot_buffer.len;
}

/// Boots the loaded kernel with the command line and seed in the boot buffer. Returns a
/// `Status`.
export fn vm_boot(cmdline_len: u32, seed_len: u32) u32 {
    if (@as(u64, cmdline_len) + seed_len > boot_buffer.len) return @intFromEnum(Status.too_large);
    instance.boot(boot_buffer[0..cmdline_len], boot_buffer[cmdline_len..][0..seed_len]) catch |err| return @intFromEnum(switch (err) {
        error.NoKernel => Status.no_kernel,
        error.NoSpace => Status.too_large,
    });
    return @intFromEnum(Status.ok);
}

/// Runs vCPU 0 for about `budget` guest instructions at host time `now_ms` (any monotonic
/// clock in milliseconds) and returns why it stopped: the tag of `machine.Stop` (0 budget,
/// 1 self_loop, 2 exception_loop, 3 bus_error, 4 divergence, 5 idle, 6 poweroff, 7 reset).
export fn vm_run(budget: u32, now_ms: f64) u32 {
    const now: u64 = @intFromFloat(@max(now_ms, 0) * (timer.frequency / 1000));
    return @intFromEnum(std.meta.activeTag(instance.run(budget, now)));
}

/// After an `idle` stop: the milliseconds until the next timer fires, or -1 if no timer is
/// armed (only an interrupt from outside can wake the vCPU).
export fn vm_idle_ms() f64 {
    const ticks = timer.ticksToNext(&instance.cpu.state) orelse return -1;
    return @as(f64, @floatFromInt(ticks)) / (timer.frequency / 1000);
}

/// vCPU 0's PC: the next instruction, or the one that stopped the last `vm_run`.
export fn vm_pc() u64 {
    return instance.cpu.state.pc;
}

/// Guest instructions executed since `vm_init` or `vm_load_elf`.
export fn vm_insns() u64 {
    return instance.cpu.state.insns;
}

/// vCPU 0's exception state, for the page's status line when it stops: 0 PSTATE (in the SPSR
/// format), 1 ELR_EL1, 2 ESR_EL1, 3 FAR_EL1.
export fn vm_debug(index: u32) u64 {
    const s = &instance.cpu.state;
    return switch (index) {
        0 => exception.pstate(s),
        1 => s.get(.elr_el1),
        2 => s.get(.esr_el1),
        3 => s.get(.far_el1),
        else => 0,
    };
}

/// Counters since `vm_load_elf`, by index (mirrored in web/vm.js): 0 instructions run by JIT
/// code, 1 regions compiled, 2 blocks in them, 3 module bytes, 4 failed compiles, 5 slow exits.
export fn vm_stat(index: u32) u64 {
    const s = instance.jit.stats;
    return switch (index) {
        0 => s.insns,
        1 => s.regions,
        2 => s.blocks,
        3 => s.bytes,
        4 => s.failed,
        5 => s.slow,
        6 => instance.cache.counters.resets,
        7 => instance.cache.counters.code_writes,
        8 => instance.cache.counters.tlbi,
        9 => instance.cache.counters.dropped,
        else => 0,
    };
}

/// Check mode: where the text of a divergence is, and its length (0 if there is none).
export fn vm_check_report() u32 {
    return @intCast(@intFromPtr(&check_instance.report_buffer));
}

export fn vm_check_report_len() u32 {
    const c = instance.check orelse return 0;
    return @intCast(c.text().len);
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
    // web/vm.js names the stop reasons by these numbers.
    const tags = std.meta.tags(std.meta.Tag(machine.Stop));
    for (.{ "budget", "self_loop", "exception_loop", "bus_error", "divergence", "idle", "poweroff", "reset" }, tags) |name, tag| {
        std.debug.assert(std.mem.eql(u8, name, @tagName(tag)));
    }
}

test {
    _ = @import("boot/elf.zig");
    _ = @import("boot/image.zig");
    _ = @import("cpu/exclusive.zig");
    _ = @import("dev/gic.zig");
    _ = @import("dev/psci.zig");
    _ = @import("dev/timer.zig");
    _ = @import("vm/dtb.zig");
    _ = @import("cpu/a64/decode.zig");
    _ = @import("cpu/a64/lower_sys.zig");
    _ = @import("cpu/exception.zig");
    _ = @import("cpu/mmu.zig");
    _ = @import("cpu/sysreg.zig");
    _ = @import("cpu/tlb.zig");
    _ = @import("cpu/a64/lower_int.zig");
    _ = @import("cpu/a64/lower_mem.zig");
    _ = @import("cpu/a64/tests.zig");
    _ = @import("dev/pl011.zig");
    _ = @import("ir/block_cache.zig");
    _ = @import("ir/interp.zig");
    _ = @import("ir/ir.zig");
    _ = @import("jit/emit.zig");
    _ = @import("jit/module.zig");
    _ = @import("jit/validate.zig");
    _ = @import("vm/check.zig");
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
    const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
    defer gpa.free(code_pages);
    t.init(ram, code_pages);

    // The worker's loop: load from a buffer, run in small slices, drain the UART after each.
    try t.loadElf(@embedFile("hello.elf"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var slices: u32 = 0;
    const stop = while (true) : (slices += 1) {
        const stop = t.run(10, 0);
        try out.appendSlice(gpa, t.takeUart());
        if (stop != .budget) break stop;
    };
    try std.testing.expectEqual(machine.Stop.self_loop, stop);
    try std.testing.expectEqualStrings("hello\n", out.items);
    try std.testing.expect(slices > 1);
    try std.testing.expect(t.cpu.state.insns >= 10 * slices);
    try std.testing.expectEqualStrings("", t.takeUart());

    // Loading again starts over.
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expectEqual(0, t.cpu.state.insns);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(1000, 0));
    try std.testing.expectEqualStrings("hello\n", t.takeUart());

    try std.testing.expectError(error.InvalidElf, t.loadElf("not an elf"));
}

test "Vm boots boot.img like a Linux kernel" {
    const gpa = std.testing.allocator;
    const t = try gpa.create(Vm);
    defer gpa.destroy(t);
    const ram = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(ram);
    const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
    defer gpa.free(code_pages);
    t.init(ram, code_pages);

    // What the host does: stage the file at the top of RAM, unpack it, boot.
    const file = @embedFile("boot.img");
    const at = image.stageOffset(ram.len, file.len).?;
    @memcpy(ram[at..][0..file.len], file);
    try t.loadKernel(at, file.len);
    try t.boot("console=ttyAMA0 boot-test", "seed");
    try std.testing.expectEqual(machine.ram_base + image.kernel_offset, t.cpu.state.pc);
    try std.testing.expectEqual(machine.Stop.poweroff, t.run(1_000_000, 0));
    try std.testing.expectEqualStrings("boot ok console=ttyAMA0 boot-test\n", t.takeUart());

    // Bare ELFs get no PSCI: HVC is UNDEFINED again.
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expect(!t.machine.psci);
    try std.testing.expectError(error.NotAKernel, t.loadKernel(at, 100));
}

test Status {
    try std.testing.expectEqual(Status.invalid_elf, Status.of(error.InvalidElf));
    try std.testing.expect(!inMemory(0, 1));
    try std.testing.expect(!inMemory(1, 0));
}
