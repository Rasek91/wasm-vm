//! The guest machine: RAM, the MMIO bus and the run loop that ties decoder, block cache,
//! interpreter and JIT together.
//!
//! Sharing: a `Machine` is set up once and is read-only while vCPUs run, so all vCPUs can use
//! the same one. Everything a vCPU mutates is in its `Vcpu`. Devices are responsible for their
//! own synchronization (the PL011 is only used by a single vCPU so far). The code map is
//! machine-wide but only written by the single vCPU so far (stage 5c makes it shared).

const std = @import("std");
const ir = @import("../ir/ir.zig");
const interp = @import("../ir/interp.zig");
const block_cache = @import("../ir/block_cache.zig");
const BlockCache = block_cache.BlockCache;
const Jit = @import("../jit/module.zig").Jit;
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

pub const page_size = 1 << block_cache.page_shift;

/// Which RAM pages hold translated code, so that writes to them (self-modifying code, or a page
/// reused for new code) can drop the stale translations.
pub const CodeMap = struct {
    /// One byte per 4 KiB page of RAM: 1 if a block was translated from it. JIT code checks it
    /// before every store (jit/emit.zig), so only `0` and `1` are allowed.
    pages: []u8,
    /// Guest page numbers of code pages written since the last `invalidate`.
    dirty: [max_dirty]u64 = undefined,
    n_dirty: u32 = 0,
    /// More code pages were written than `dirty` holds: drop all translations.
    overflow: bool = false,

    const max_dirty = 8;

    /// The size of `pages` for `ram_len` bytes of RAM.
    pub fn len(ram_len: usize) usize {
        return std.math.divCeil(usize, ram_len, page_size) catch unreachable;
    }

    pub fn markCode(m: *CodeMap, ram_offset: u64) void {
        m.pages[@intCast(ram_offset >> block_cache.page_shift)] = 1;
    }

    /// Records a write of `n` bytes at `ram_offset`. A code page is unmarked right away and
    /// remembered until the vCPU drops its blocks after the current block.
    fn noteWrite(m: *CodeMap, ram_offset: u64, n: u8) void {
        const first = ram_offset >> block_cache.page_shift;
        const last = (ram_offset + n - 1) >> block_cache.page_shift;
        for (@intCast(first)..@intCast(last + 1)) |page| {
            if (m.pages[page] == 0) continue;
            m.pages[page] = 0;
            if (m.n_dirty == max_dirty) {
                m.overflow = true;
            } else {
                m.dirty[m.n_dirty] = (ram_base >> block_cache.page_shift) + page;
                m.n_dirty += 1;
            }
        }
    }
};

/// The RAM pages written through a bus, for check mode (vm/check.zig).
pub const PageLog = struct {
    /// RAM offsets of the pages, in order, without immediate repeats.
    pages: [256]u64 = undefined,
    n: u32 = 0,
    overflow: bool = false,

    fn note(log: *PageLog, ram_offset: u64, n: u8) void {
        for ([_]u64{ ram_offset, ram_offset + n - 1 }) |offset| {
            const page = offset >> block_cache.page_shift << block_cache.page_shift;
            if (log.n > 0 and log.pages[log.n - 1] == page) continue;
            if (log.n == log.pages.len) {
                log.overflow = true;
                continue;
            }
            log.pages[log.n] = page;
            log.n += 1;
        }
    }

    pub fn clear(log: *PageLog) void {
        log.n = 0;
        log.overflow = false;
    }
};

/// Flat guest-physical address space: RAM plus MMIO dispatch. RAM accesses may be unaligned.
pub const Bus = struct {
    /// Guest RAM at `ram_base`.
    ram: []u8,
    devices: []const Device,
    code: *CodeMap,
    /// Check mode records the reference interpreter's RAM writes here.
    log: ?*PageLog = null,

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
            bus.code.noteWrite(addr - ram_base, size.bytes());
            if (bus.log) |log| log.note(addr - ram_base, size.bytes());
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
    /// Check mode only: the JIT and the interpreter disagree (vm/check.zig has the details).
    divergence,
};

/// Everything one vCPU owns and mutates. Nothing in it is shared with other vCPUs.
/// `state.insns` counts executed guest instructions: per whole block for interpreted blocks
/// (also the block a stop happens in), exactly for JIT code.
pub const Vcpu = struct {
    state: *State,
    cache: *BlockCache,
    /// Null runs everything on the interpreter.
    jit: ?*Jit = null,
};

pub const Machine = struct {
    bus: Bus,
    uart: Pl011,
    devices: [1]Device,
    code: CodeMap,

    /// Sets up the machine in place (the bus points into `m`, so it must not move afterwards).
    /// `code_pages` needs `CodeMap.len(ram.len)` bytes.
    pub fn init(m: *Machine, ram: []u8, code_pages: []u8, uart_out: *std.Io.Writer) void {
        std.debug.assert(code_pages.len >= CodeMap.len(ram.len));
        @memset(code_pages, 0);
        m.uart = .{ .out = uart_out };
        m.devices = .{m.uart.device(pl011_base)};
        m.code = .{ .pages = code_pages };
        m.bus = .{ .ram = ram, .devices = &m.devices, .code = &m.code };
    }

    /// Copies a bare ELF image into RAM and returns its entry point.
    pub fn loadElf(m: *const Machine, image: []const u8) elf.Error!u64 {
        return elf.load(m.bus.ram, ram_base, image);
    }

    /// Runs `cpu` for about `budget` guest instructions (whole blocks, so it may overshoot by
    /// less than one block, or one JIT region).
    pub fn run(m: *Machine, cpu: Vcpu, budget: u64) Stop {
        const end = cpu.state.insns +| budget;
        while (cpu.state.insns < end) {
            if (m.step(cpu, end)) |stop| return stop;
        }
        return .budget;
    }

    /// One dispatch: the JIT region that covers the block at the PC (it runs until `end`
    /// instructions at most), or else the interpreted block.
    pub fn step(m: *Machine, cpu: Vcpu, end: u64) ?Stop {
        const s = cpu.state;
        const pc = s.pc;
        const e = m.entryAt(cpu.cache, pc) orelse return .{ .bus_error = .{ .pc = pc, .addr = pc } };
        if (cpu.jit) |jit| {
            if (e.region != 0) return switch (jit.call(e.region - 1, e.region_entry, s, end)) {
                .next => null,
                // The instruction at the PC needs the bus (MMIO, a code page, outside RAM).
                .slow => m.single(cpu),
            };
        }

        s.insns += e.block.insns;
        const stop = interp.exec(&e.block, s, &m.bus, &cpu.cache.values);
        const self_loop = e.block.isSelfLoop();
        if (m.code.n_dirty != 0 or m.code.overflow) {
            m.invalidate(cpu.cache);
        } else if (cpu.jit) |jit| {
            if (stop == null and !self_loop) jit.hit(m, cpu.cache, e);
        }
        if (stop) |x| return x;
        if (self_loop) return .self_loop;
        return null;
    }

    /// Interprets the single instruction at the PC.
    pub fn single(m: *Machine, cpu: Vcpu) ?Stop {
        const s = cpu.state;
        var storage: [ir.max_insn_ops]ir.Op = undefined;
        var b: ir.Builder = .init(s.pc, &storage);
        decode.translateOne(&b, &m.bus) catch return .{ .bus_error = .{ .pc = s.pc, .addr = s.pc } };
        const block = b.block();
        s.insns += block.insns;
        const stop = interp.exec(&block, s, &m.bus, &cpu.cache.values);
        m.invalidate(cpu.cache);
        if (stop) |x| return x;
        if (block.isSelfLoop()) return .self_loop;
        return null;
    }

    /// The cached block at `pc`, translating it on a miss. Null if `pc` can't be fetched.
    pub fn entryAt(m: *Machine, cache: *BlockCache, pc: u64) ?*BlockCache.Entry {
        if (cache.lookup(pc)) |e| return e;
        if (!m.translatable(pc)) return null;
        var b = cache.builder(pc);
        decode.translate(&b, &m.bus) catch return null;
        m.code.markCode(pc - ram_base);
        return cache.insert(&b);
    }

    fn translatable(m: *const Machine, pc: u64) bool {
        return m.bus.fetch(pc) != null;
    }

    /// Drops the translations of the code pages written since the last call.
    pub fn invalidate(m: *Machine, cache: *BlockCache) void {
        if (m.code.overflow) {
            cache.reset();
            @memset(m.code.pages, 0);
        } else {
            for (m.code.dirty[0..m.code.n_dirty]) |page| cache.invalidatePage(page);
        }
        m.code.n_dirty = 0;
        m.code.overflow = false;
    }
};

/// A machine with its own RAM and one vCPU, for tests.
pub const TestMachine = struct {
    machine: Machine,
    state: State,
    cache: BlockCache,
    jit: ?*Jit = null,
    ram: []u8,
    code_pages: []u8,
    out_buffer: [256]u8,
    out: std.Io.Writer,

    pub fn create(gpa: std.mem.Allocator, ram_size: usize) !*TestMachine {
        const t = try gpa.create(TestMachine);
        errdefer gpa.destroy(t);
        t.ram = try gpa.alloc(u8, ram_size);
        errdefer gpa.free(t.ram);
        @memset(t.ram, 0);
        t.code_pages = try gpa.alloc(u8, CodeMap.len(ram_size));
        t.out = .fixed(&t.out_buffer);
        t.machine.init(t.ram, t.code_pages, &t.out);
        t.state = .{ .pc = ram_base };
        t.cache.reset();
        t.jit = null;
        return t;
    }

    pub fn destroy(t: *TestMachine, gpa: std.mem.Allocator) void {
        gpa.free(t.code_pages);
        gpa.free(t.ram);
        gpa.destroy(t);
    }

    /// Loads a bare ELF and starts over at its entry point.
    pub fn load(t: *TestMachine, image: []const u8) !void {
        t.state = .{ .pc = try t.machine.loadElf(image) };
        t.cache.reset();
        @memset(t.code_pages, 0);
        t.out.end = 0;
    }

    pub fn vcpu(t: *TestMachine) Vcpu {
        return .{ .state = &t.state, .cache = &t.cache, .jit = t.jit };
    }

    pub fn run(t: *TestMachine, budget: u64) Stop {
        return t.machine.run(t.vcpu(), budget);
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
    try std.testing.expectEqual(10, t.state.insns);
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
