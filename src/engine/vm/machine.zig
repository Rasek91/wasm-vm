//! The guest machine: RAM, the MMIO bus and the run loop that ties decoder, block cache and
//! interpreter together.
//!
//! Sharing: a `Machine` is set up once and is read-only while vCPUs run, so all vCPUs can use
//! the same one. Everything a vCPU mutates is in its `Vcpu`. Devices are responsible for their
//! own synchronization (the PL011 is only used by a single vCPU so far).

const std = @import("std");
const ir = @import("../ir/ir.zig");
const interp = @import("../ir/interp.zig");
const BlockCache = @import("../ir/block_cache.zig").BlockCache;
const decode = @import("../cpu/a64/decode.zig");
const State = @import("../cpu/state.zig").State;
const Pl011 = @import("../dev/pl011.zig").Pl011;
const elf = @import("../boot/elf.zig");

/// Guest-physical memory map (QEMU-virt-like).
pub const ram_base: u64 = 0x4000_0000;
pub const pl011_base: u64 = 0x0900_0000;

/// A memory-mapped device. `offset` is relative to `base`.
pub const Device = struct {
    base: u64,
    size: u64,
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, offset: u64, size: ir.Size) u64,
    write: *const fn (ctx: *anyopaque, offset: u64, size: ir.Size, value: u64) void,
};

/// Flat guest-physical address space: RAM plus MMIO dispatch. RAM accesses may be unaligned.
pub const Bus = struct {
    /// Guest RAM at `ram_base`.
    ram: []u8,
    devices: []const Device,

    /// Reads `size` bytes (little-endian), or null if nothing is mapped there.
    pub fn read(bus: *const Bus, addr: u64, size: ir.Size) ?u64 {
        if (bus.ramBytes(addr, size.bytes())) |p| return switch (size) {
            .b8 => p[0],
            .b16 => std.mem.readInt(u16, p[0..2], .little),
            .b32 => std.mem.readInt(u32, p[0..4], .little),
            .b64 => std.mem.readInt(u64, p[0..8], .little),
        };
        const dev = bus.device(addr, size) orelse return null;
        return dev.read(dev.ctx, addr - dev.base, size);
    }

    /// Writes the low `size` bytes of `value`; false if nothing is mapped there.
    pub fn write(bus: *const Bus, addr: u64, size: ir.Size, value: u64) bool {
        if (bus.ramBytes(addr, size.bytes())) |p| {
            switch (size) {
                .b8 => p[0] = @truncate(value),
                .b16 => std.mem.writeInt(u16, p[0..2], @truncate(value), .little),
                .b32 => std.mem.writeInt(u32, p[0..4], @truncate(value), .little),
                .b64 => std.mem.writeInt(u64, p[0..8], value, .little),
            }
            return true;
        }
        const dev = bus.device(addr, size) orelse return false;
        dev.write(dev.ctx, addr - dev.base, size, value);
        return true;
    }

    /// Fetches an instruction. Code runs from RAM only.
    pub fn fetch(bus: *const Bus, pc: u64) ?u32 {
        if (pc % 4 != 0) return null;
        const p = bus.ramBytes(pc, 4) orelse return null;
        return std.mem.readInt(u32, p[0..4], .little);
    }

    fn ramBytes(bus: *const Bus, addr: u64, len: u8) ?[*]u8 {
        const offset = addr -% ram_base;
        if (offset >= bus.ram.len or bus.ram.len - offset < len) return null;
        return bus.ram[@intCast(offset)..].ptr;
    }

    fn device(bus: *const Bus, addr: u64, size: ir.Size) ?*const Device {
        for (bus.devices) |*d| {
            if (addr -% d.base < d.size and d.size - (addr - d.base) >= size.bytes()) return d;
        }
        return null;
    }
};

/// Why `run` returned. The vCPU's PC always points at the next instruction to execute.
pub const Stop = union(enum) {
    /// The instruction budget is used up.
    budget,
    /// The guest spins on `b .` (finished, or waiting for an interrupt that can't come yet).
    self_loop,
    /// The instruction at this PC is unallocated or not supported yet.
    undefined_instruction: u64,
    /// A fetch or data access at `addr` hit neither RAM nor a device.
    bus_error: struct { pc: u64, addr: u64 },
};

/// Everything one vCPU owns and mutates. Nothing in it is shared with other vCPUs.
pub const Vcpu = struct {
    state: *State,
    cache: *BlockCache,
    /// Guest instructions executed so far, counted per whole block (also the block a stop
    /// happens in).
    insns: *u64,
};

pub const Machine = struct {
    bus: Bus,
    uart: Pl011,
    devices: [1]Device,

    /// Sets up the machine in place (the bus points into `m`, so it must not move afterwards).
    pub fn init(m: *Machine, ram: []u8, uart_out: *std.Io.Writer) void {
        m.uart = .{ .out = uart_out };
        m.devices = .{m.uart.device(pl011_base)};
        m.bus = .{ .ram = ram, .devices = &m.devices };
    }

    /// Copies a bare ELF image into RAM and returns its entry point.
    pub fn loadElf(m: *const Machine, image: []const u8) elf.Error!u64 {
        return elf.load(m.bus.ram, ram_base, image);
    }

    /// Runs `cpu` for about `budget` guest instructions (whole blocks, so it may overshoot by
    /// less than one block).
    pub fn run(m: *const Machine, cpu: Vcpu, budget: u64) Stop {
        const end = cpu.insns.* +| budget;
        while (cpu.insns.* < end) {
            const pc = cpu.state.pc;
            const block = m.blockAt(cpu.cache, pc) orelse
                return .{ .bus_error = .{ .pc = pc, .addr = pc } };
            cpu.insns.* += block.insns;
            if (interp.exec(block, cpu.state, &m.bus)) |stop| return stop;
            if (block.isSelfLoop()) return .self_loop;
        }
        return .budget;
    }

    /// The cached block at `pc`, translating it on a miss. Null if `pc` can't be fetched.
    fn blockAt(m: *const Machine, cache: *BlockCache, pc: u64) ?*const ir.Block {
        if (cache.lookup(pc)) |block| return block;
        var b = cache.builder(pc);
        decode.translate(&b, &m.bus) catch return null;
        return cache.insert(&b);
    }
};

/// A machine with its own RAM and one vCPU, for tests.
pub const TestMachine = struct {
    machine: Machine,
    state: State,
    cache: BlockCache,
    insns: u64,
    ram: []u8,
    out_buffer: [256]u8,
    out: std.Io.Writer,

    pub fn create(gpa: std.mem.Allocator, ram_size: usize) !*TestMachine {
        const t = try gpa.create(TestMachine);
        errdefer gpa.destroy(t);
        t.ram = try gpa.alloc(u8, ram_size);
        @memset(t.ram, 0);
        t.out = .fixed(&t.out_buffer);
        t.machine.init(t.ram, &t.out);
        t.state = .{ .pc = ram_base };
        t.cache.reset();
        t.insns = 0;
        return t;
    }

    pub fn destroy(t: *TestMachine, gpa: std.mem.Allocator) void {
        gpa.free(t.ram);
        gpa.destroy(t);
    }

    pub fn run(t: *TestMachine, budget: u64) Stop {
        return t.machine.run(.{ .state = &t.state, .cache = &t.cache, .insns = &t.insns }, budget);
    }
};

test Bus {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    const bus = &t.machine.bus;

    try std.testing.expect(bus.write(ram_base + 1, .b64, 0x1122_3344_5566_7788));
    try std.testing.expectEqual(0x2233_4455_6677_8800, bus.read(ram_base, .b64));
    try std.testing.expectEqual(0x88, bus.read(ram_base + 1, .b8));
    try std.testing.expectEqual(0x7788, bus.read(ram_base + 1, .b16));
    // The last bytes of RAM, and accesses that run past its end or start below it.
    try std.testing.expect(bus.write(ram_base + 4092, .b32, 0xdead_beef));
    try std.testing.expectEqual(0xdead_beef, bus.read(ram_base + 4092, .b32));
    try std.testing.expectEqual(null, bus.read(ram_base + 4093, .b32));
    try std.testing.expectEqual(null, bus.read(ram_base - 1, .b16));
    try std.testing.expect(!bus.write(0, .b8, 0));
    // MMIO.
    try std.testing.expect(bus.write(pl011_base, .b32, 'A'));
    try std.testing.expectEqualStrings("A", t.out.buffered());
    try std.testing.expectEqual(null, bus.read(pl011_base + Pl011.size - 2, .b32));
    try std.testing.expectEqual(null, bus.fetch(pl011_base));
    try std.testing.expectEqual(null, bus.fetch(ram_base + 2));
    try std.testing.expectEqual(0xdead_beef, bus.fetch(ram_base + 4092));
}

fn runBare(image: []const u8) !*TestMachine {
    const t = try TestMachine.create(std.testing.allocator, 1 << 20);
    errdefer t.destroy(std.testing.allocator);
    t.state.pc = try t.machine.loadElf(image);
    try std.testing.expectEqual(Stop.self_loop, t.run(100_000_000));
    return t;
}

test "hello.elf prints hello" {
    const t = try runBare(@embedFile("hello.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("hello\n", t.out.buffered());
}

test "arith.elf passes" {
    const t = try runBare(@embedFile("arith.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("arith ok\n", t.out.buffered());
    try std.testing.expectEqual(0, t.state.regs[0]);
}

test "run stops at the budget and at undefined instructions" {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    // 0: add x0, x0, #1; b 0
    std.mem.writeInt(u32, t.ram[0..4], 0x91000400, .little);
    std.mem.writeInt(u32, t.ram[4..8], 0x17ffffff, .little);
    try std.testing.expectEqual(Stop.budget, t.run(10));
    try std.testing.expectEqual(5, t.state.regs[0]);
    try std.testing.expectEqual(10, t.insns);
    try std.testing.expectEqual(ram_base, t.state.pc);

    // add x0, x0, #1; udf #0
    std.mem.writeInt(u32, t.ram[4..8], 0x00000000, .little);
    t.cache.reset();
    try std.testing.expectEqual(Stop{ .undefined_instruction = ram_base + 4 }, t.run(10));
    try std.testing.expectEqual(6, t.state.regs[0]);
    try std.testing.expectEqual(ram_base + 4, t.state.pc);

    // Falling off the end of RAM.
    t.state.pc = ram_base + 4096;
    try std.testing.expectEqual(Stop{ .bus_error = .{ .pc = ram_base + 4096, .addr = ram_base + 4096 } }, t.run(10));
}
