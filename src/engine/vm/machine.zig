//! The guest machine ("wasm-vm virt", QEMU-virt-like): RAM, the MMIO bus with the GICv2 and the
//! PL011, and the run loop that ties decoder, block cache, interpreter and JIT together, with
//! the MMU, exceptions, interrupts and the generic timer in between.
//!
//! Sharing: a `Machine` is set up once; while vCPUs run, only its devices and the code map
//! change. Everything else a vCPU mutates is in its `Vcpu` (the timers are in its `State`).
//! Devices are responsible for their own synchronization (one vCPU so far: stage 5c adds a lock
//! to the GIC). The code map is machine-wide but only written by the single vCPU so far (stage
//! 5c makes it shared).
//!
//! Interrupts and time: before every dispatch step the vCPU's timers are brought up to date if
//! their deadline (an instruction count, dev/timer.zig) has passed, and a pending, unmasked
//! interrupt is taken. JIT regions run at most until that deadline, so a timer interrupt is
//! taken within one region's straight-line run of it. Devices raise their lines at the GIC,
//! which sets `State.irq`.
//!
//! Guest faults (translation, permission, alignment, undefined instructions, ...) become
//! exceptions to EL1. Only physical accesses that hit neither RAM nor a device stop the vCPU
//! (`Stop.bus_error`): on this board that is an engine or guest bug worth seeing right away.

const std = @import("std");
const ir = @import("../ir/ir.zig");
const interp = @import("../ir/interp.zig");
const block_cache = @import("../ir/block_cache.zig");
const BlockCache = block_cache.BlockCache;
const Jit = @import("../jit/module.zig").Jit;
const decode = @import("../cpu/a64/decode.zig");
const State = @import("../cpu/state.zig").State;
const FastTlb = @import("../cpu/state.zig").FastTlb;
const sysreg = @import("../cpu/sysreg.zig");
const exception = @import("../cpu/exception.zig");
const mmu = @import("../cpu/mmu.zig");
const Tlb = @import("../cpu/tlb.zig").Tlb;
const Pl011 = @import("../dev/pl011.zig").Pl011;
const gic = @import("../dev/gic.zig");
const Gic = gic.Gic;
const timer = @import("../dev/timer.zig");
const elf = @import("../boot/elf.zig");

/// Guest-physical memory map (QEMU-virt-like).
pub const gic_dist_base: u64 = 0x0800_0000;
pub const gic_cpu_base: u64 = 0x0801_0000;
pub const pl011_base: u64 = 0x0900_0000;
pub const ram_base: u64 = 0x4000_0000;
/// The PL011's interrupt: SPI 1.
pub const pl011_irq = gic.spi_base + 1;

/// A memory-mapped device. `offset` is relative to `base`; `cpu` is the index of the vCPU that
/// accesses it (for banked registers).
pub const Device = struct {
    base: u64,
    size: u64,
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size) u64,
    write: *const fn (ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size, value: u64) void,
};

/// The vCPU index of the vCPU with this MPIDR_EL1 (Aff0; the other affinity levels are 0).
pub fn cpuIndexOf(s: *const State) u32 {
    return @truncate(s.get(.mpidr_el1) & 0xff);
}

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

    /// Reads `size` bytes (little-endian) for vCPU `cpu`, or null if nothing is mapped there.
    pub fn read(bus: *const Bus, addr: u64, size: ir.Size, cpu: u32) ?u64 {
        if (bus.ramBytes(addr, size.bytes())) |p| return switch (size) {
            .b8 => p[0],
            .b16 => std.mem.readInt(u16, p[0..2], .little),
            .b32 => std.mem.readInt(u32, p[0..4], .little),
            .b64 => std.mem.readInt(u64, p[0..8], .little),
        };
        const dev = bus.device(addr, size) orelse return null;
        return dev.read(dev.ctx, cpu, addr - dev.base, size);
    }

    /// Writes the low `size` bytes of `value` for vCPU `cpu`; false if nothing is mapped there.
    pub fn write(bus: *const Bus, addr: u64, size: ir.Size, value: u64, cpu: u32) bool {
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
        dev.write(dev.ctx, cpu, addr - dev.base, size, value);
        return true;
    }

    /// Reads a u64 from RAM only (translation table walks).
    pub fn readRam(bus: *const Bus, addr: u64) ?u64 {
        const p = bus.ramBytes(addr, 8) orelse return null;
        return std.mem.readInt(u64, p[0..8], .little);
    }

    /// The code from `pa` to the end of its page. Code runs from RAM only.
    pub fn codeAt(bus: *const Bus, pa: u64) ?[]const u8 {
        const len: usize = @intCast(page_size - pa % page_size);
        const p = bus.ramBytes(pa, 4) orelse return null;
        if (pa - ram_base + len > bus.ram.len) return null;
        return p[0..len];
    }

    pub fn isRam(bus: *const Bus, pa: u64) bool {
        return bus.ramBytes(pa, 1) != null;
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
    /// An instruction at this PC took an exception whose vector is this PC again (an unmapped
    /// or undefined vector, typically VBAR_EL1 not set up): it would loop forever.
    exception_loop: u64,
    /// A fetch or data access at `addr` (physical) hit neither RAM nor a device.
    bus_error: struct { pc: u64, addr: u64 },
    /// Check mode only: the JIT and the interpreter disagree (vm/check.zig has the details).
    divergence,
    /// The vCPU executed WFI with no interrupt pending: nothing to do until the next timer
    /// deadline (dev/timer.zig `ticksToNext`) or an interrupt from outside. The PC is past the
    /// WFI, so running again just continues.
    idle,
    /// PSCI SYSTEM_OFF (or CPU_OFF of the only vCPU).
    poweroff,
    /// PSCI SYSTEM_RESET.
    reset,
};

/// Everything one vCPU owns and mutates. Nothing in it is shared with other vCPUs.
/// `state.insns` counts completed guest instructions exactly; an instruction that takes an
/// exception (other than SVC, HVC, BRK and the system instructions, which complete) does not
/// count.
pub const Vcpu = struct {
    state: *State,
    cache: *BlockCache,
    tlb: *Tlb,
    /// Null runs everything on the interpreter.
    jit: ?*Jit = null,
};

/// The result of a data access.
pub const Access = union(enum) {
    ok: u64,
    /// The access takes a data abort (the caller takes it, at the instruction).
    fault: mmu.Fault,
    /// Nothing at this physical address.
    bus_error: u64,
};

/// The result of finding or translating the block at a PC.
pub const Lookup = union(enum) {
    entry: *BlockCache.Entry,
    pc_alignment,
    /// The instruction fetch faults.
    abort: mmu.Fault,
    bus_error: u64,
};

pub const Machine = struct {
    bus: Bus,
    gic: Gic,
    uart: Pl011,
    devices: [3]Device,
    code: CodeMap,
    /// HVC #0 at EL1 calls PSCI (dev/psci.zig). Off for bare ELF programs, where HVC is
    /// UNDEFINED (no EL2), on for Linux.
    psci: bool,
    /// vCPUs on the board (MPIDR Aff0 0 to n_cpus - 1).
    n_cpus: u32,

    /// Sets up the machine in place (the bus and devices point into `m`, so it must not move
    /// afterwards). `code_pages` needs `CodeMap.len(ram.len)` bytes. vCPUs `attach` their
    /// interrupt input.
    pub fn init(m: *Machine, ram: []u8, code_pages: []u8, uart_out: *std.Io.Writer) void {
        std.debug.assert(code_pages.len >= CodeMap.len(ram.len));
        @memset(code_pages, 0);
        m.n_cpus = 1;
        m.gic = .{ .n_cpus = @intCast(m.n_cpus) };
        m.uart = .{ .out = uart_out, .gic = &m.gic, .irq = pl011_irq };
        m.devices = .{
            .{ .base = gic_dist_base, .size = gic.dist_size, .ctx = &m.gic, .read = distRead, .write = distWrite },
            .{ .base = gic_cpu_base, .size = gic.cpu_size, .ctx = &m.gic, .read = cpuRead, .write = cpuWrite },
            m.uart.device(pl011_base),
        };
        m.code = .{ .pages = code_pages };
        m.bus = .{ .ram = ram, .devices = &m.devices, .code = &m.code };
        m.psci = false;
    }

    /// Connects the vCPU with state `s` (by its MPIDR) to the GIC.
    pub fn attach(m: *Machine, s: *State) void {
        m.gic.attach(cpuIndexOf(s), &s.irq);
    }

    /// Puts the devices back into their reset state.
    pub fn resetDevices(m: *Machine) void {
        m.gic.reset();
        m.uart.reset();
    }

    /// Copies the state of `other`'s devices (check mode's reference machine), keeping this
    /// machine's own connections.
    pub fn copyDevices(m: *Machine, other: *const Machine) void {
        const outputs = m.gic.outputs;
        m.gic = other.gic;
        m.gic.outputs = outputs;
        m.uart.regs = other.uart.regs;
        m.gic.update();
    }

    /// The vCPU index of the CPU an MPIDR value (as PSCI takes it) names, if it exists.
    pub fn cpuIndex(m: *const Machine, mpidr: u64) ?u32 {
        if (mpidr & 0xff_00ff_ff00 != 0 or mpidr & 0xff >= m.n_cpus) return null;
        return @intCast(mpidr & 0xff);
    }

    fn distRead(ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size) u64 {
        const g: *Gic = @ptrCast(@alignCast(ctx));
        return g.distRead(cpu, offset, size);
    }

    fn distWrite(ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size, value: u64) void {
        const g: *Gic = @ptrCast(@alignCast(ctx));
        g.distWrite(cpu, offset, size, value);
    }

    fn cpuRead(ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size) u64 {
        const g: *Gic = @ptrCast(@alignCast(ctx));
        return g.cpuRead(cpu, offset, size);
    }

    fn cpuWrite(ctx: *anyopaque, cpu: u32, offset: u64, size: ir.Size, value: u64) void {
        const g: *Gic = @ptrCast(@alignCast(ctx));
        g.cpuWrite(cpu, offset, size, value);
    }

    /// Brings the vCPU's counter up to the host time `now` (in counter ticks) and its timers
    /// with it. Called before every run slice.
    pub fn syncTime(m: *Machine, cpu: Vcpu, now: u64) void {
        timer.sync(cpu.state, now);
        m.updateTimers(cpu);
    }

    /// Sets the vCPU's timer interrupt lines from the timers' state and computes the next
    /// deadline.
    pub fn updateTimers(m: *Machine, cpu: Vcpu) void {
        const s = cpu.state;
        const index = cpuIndexOf(s);
        m.gic.setLevel(index, timer.ppi_phys, timer.level(s, .phys));
        m.gic.setLevel(index, timer.ppi_virt, timer.level(s, .virt));
        s.timer.deadline = timer.deadline(s);
    }

    /// Updates the timers if their deadline has passed and takes a pending, unmasked interrupt.
    pub fn poll(m: *Machine, cpu: Vcpu) void {
        const s = cpu.state;
        if (s.insns >= s.timer.deadline) m.updateTimers(cpu);
        if (exception.pendingInterrupt(s)) |kind| exception.takeInterrupt(s, kind);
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

    /// One dispatch: timers and interrupts are polled first; then the JIT region that covers
    /// the block at the PC runs (until `end` instructions or the next timer deadline at most),
    /// or else the interpreted block.
    pub fn step(m: *Machine, cpu: Vcpu, end: u64) ?Stop {
        const s = cpu.state;
        m.poll(cpu);
        const pc = s.pc;
        const insns = s.insns;
        const stop = m.dispatch(cpu, @min(end, s.timer.deadline));
        if (stop == null and s.pc == pc and s.insns == insns) return .{ .exception_loop = pc };
        return stop;
    }

    fn dispatch(m: *Machine, cpu: Vcpu, end: u64) ?Stop {
        const s = cpu.state;
        const pc = s.pc;
        if (s.il != 0) {
            exception.takeSync(s, .illegal_state, 0, pc);
            return null;
        }
        const e = switch (m.entryAt(cpu, pc)) {
            .entry => |e| e,
            .pc_alignment => {
                exception.takePcAlignment(s, pc);
                return null;
            },
            .abort => |f| {
                exception.takeAbort(s, f, pc, .fetch, pc);
                return null;
            },
            .bus_error => |pa| return .{ .bus_error = .{ .pc = pc, .addr = pa } },
        };
        if (cpu.jit) |jit| {
            if (e.region != 0) return switch (jit.call(e.region - 1, e.region_entry, s, end)) {
                .next => null,
                // The instruction at the PC needs the interpreter: MMIO, a code page, outside
                // RAM, a TLB miss, or an instruction for the engine.
                .slow => m.single(cpu),
            };
        }

        s.insns += e.block.insns;
        const generation = cpu.cache.generation;
        const stop = interp.exec(&e.block, m, cpu);
        const self_loop = e.block.isSelfLoop();
        if (m.code.n_dirty != 0 or m.code.overflow) {
            m.invalidate(cpu.cache);
        } else if (cpu.jit) |jit| {
            // Not if the block dropped translations (TLBI): `e` may be gone.
            if (stop == null and !self_loop and generation == cpu.cache.generation) jit.hit(m, cpu, e);
        }
        if (stop) |x| return x;
        if (self_loop) return .self_loop;
        return null;
    }

    /// Interprets the single instruction at the PC.
    pub fn single(m: *Machine, cpu: Vcpu) ?Stop {
        const s = cpu.state;
        const pc = s.pc;
        if (s.il != 0) {
            exception.takeSync(s, .illegal_state, 0, pc);
            return null;
        }
        if (pc % 4 != 0) {
            exception.takePcAlignment(s, pc);
            return null;
        }
        const code = switch (m.fetch(cpu, pc)) {
            .code => |c| c,
            .abort => |f| {
                exception.takeAbort(s, f, pc, .fetch, pc);
                return null;
            },
            .bus_error => |pa| return .{ .bus_error = .{ .pc = pc, .addr = pa } },
        };
        var storage: [ir.max_insn_ops]ir.Op = undefined;
        var b: ir.Builder = .init(pc, &storage);
        decode.translateOne(&b, code.bytes, .of(s));
        const block = b.block();
        s.insns += block.insns;
        const stop = interp.exec(&block, m, cpu);
        m.invalidate(cpu.cache);
        if (stop) |x| return x;
        if (block.isSelfLoop()) return .self_loop;
        return null;
    }

    const Fetch = union(enum) {
        code: struct { bytes: []const u8, pa: u64, map: mmu.Mapping },
        abort: mmu.Fault,
        bus_error: u64,
    };

    /// Translates an instruction fetch at `pc` and finds the code from there to the end of its
    /// page.
    fn fetch(m: *Machine, cpu: Vcpu, pc: u64) Fetch {
        const s = cpu.state;
        const map = switch (mmu.translate(&m.bus, s, cpu.tlb, pc, .fetch, @intCast(s.el))) {
            .ok => |map| map,
            .fault => |f| return .{ .abort = f },
        };
        const pa = map.pa | pc % page_size;
        const bytes = m.bus.codeAt(pa) orelse return .{ .bus_error = pa };
        return .{ .code = .{ .bytes = bytes, .pa = pa, .map = map } };
    }

    /// The cached block at `pc` for the vCPU's current context, translating it on a miss.
    /// Translating takes no exception: the caller decides what a fault means.
    pub fn entryAt(m: *Machine, cpu: Vcpu, pc: u64) Lookup {
        if (pc % 4 != 0) return .pc_alignment;
        const s = cpu.state;
        const ctx: decode.Context = .of(s);
        const asid = sysreg.asid(s);
        if (cpu.cache.lookup(pc, @bitCast(ctx), asid)) |e| return .{ .entry = e };
        const code = switch (m.fetch(cpu, pc)) {
            .code => |c| c,
            .abort => |f| return .{ .abort = f },
            .bus_error => |pa| return .{ .bus_error = pa },
        };
        var b = cpu.cache.builder(pc);
        decode.translate(&b, code.bytes, ctx);
        m.code.markCode(code.pa - ram_base);
        return .{ .entry = cpu.cache.insert(&b, .{
            .ctx = @bitCast(ctx),
            .asid = asid,
            .global = !ctx.mmu or code.map.global,
            .translated = ctx.mmu,
            .shift = code.map.shift,
            .ppage = code.pa >> block_cache.page_shift,
        }) };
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

    /// Reads `size` bytes at `va` for the vCPU, with EL0's permissions if `unpriv`.
    pub fn load(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, unpriv: bool) Access {
        const s = cpu.state;
        const index = cpuIndexOf(s);
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) == 0) {
            return if (m.bus.read(va, size, index)) |v| .{ .ok = v } else .{ .bus_error = va };
        }
        const pa = switch (m.translateData(cpu, va, size, .read, unpriv)) {
            .ok => |pa| pa,
            .fault => |f| return .{ .fault = f },
            .split => |pages| {
                // An unaligned access across two pages: byte by byte, both pages translated.
                const first = page_size - va % page_size;
                var v: u64 = 0;
                for (0..size.bytes()) |k| {
                    const at = (if (k < first) pages[0] else pages[1]) | (va + k) % page_size;
                    const byte = m.bus.read(at, .b8, index) orelse return .{ .bus_error = at };
                    v |= byte << @intCast(8 * k);
                }
                return .{ .ok = v };
            },
        };
        return if (m.bus.read(pa, size, index)) |v| .{ .ok = v } else .{ .bus_error = pa };
    }

    /// Writes the low `size` bytes of `value` at `va` for the vCPU.
    pub fn store(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, value: u64, unpriv: bool) Access {
        const s = cpu.state;
        const index = cpuIndexOf(s);
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) == 0) {
            return if (m.bus.write(va, size, value, index)) .{ .ok = 0 } else .{ .bus_error = va };
        }
        const pa = switch (m.translateData(cpu, va, size, .write, unpriv)) {
            .ok => |pa| pa,
            .fault => |f| return .{ .fault = f },
            .split => |pages| {
                const first = page_size - va % page_size;
                for (0..size.bytes()) |k| {
                    const at = (if (k < first) pages[0] else pages[1]) | (va + k) % page_size;
                    if (!m.bus.write(at, .b8, value >> @intCast(8 * k), index)) return .{ .bus_error = at };
                }
                return .{ .ok = 0 };
            },
        };
        return if (m.bus.write(pa, size, value, index)) .{ .ok = 0 } else .{ .bus_error = pa };
    }

    const DataTranslation = union(enum) {
        ok: u64,
        fault: mmu.Fault,
        /// The access crosses into the next page: the PAs of both pages.
        split: [2]u64,
    };

    /// Translates a data access (MMU on, or alignment checks on) and fills the fast TLB.
    fn translateData(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, kind: mmu.Access, unpriv: bool) DataTranslation {
        const s = cpu.state;
        const sctlr = s.get(.sctlr_el1);
        const el: u1 = if (unpriv) 0 else @intCast(s.el);
        const n = size.bytes();
        const aligned = va % n == 0;
        if (sctlr & sysreg.sctlr_a != 0 and !aligned) return .{ .fault = .{ .kind = .alignment } };
        const map = switch (mmu.translate(&m.bus, s, cpu.tlb, va, kind, el)) {
            .ok => |map| map,
            .fault => |f| return .{ .fault = f },
        };
        if (map.device() and !aligned) return .{ .fault = .{ .kind = .alignment } };
        if (va % page_size + n > page_size) {
            const next = switch (mmu.translate(&m.bus, s, cpu.tlb, va + n - 1, kind, el)) {
                .ok => |next| next,
                .fault => |f| return .{ .fault = f },
            };
            return .{ .split = .{ map.pa, next.pa } };
        }
        // Plain RAM goes to the fast TLB, for the JIT.
        if (sctlr & (sysreg.sctlr_m | sysreg.sctlr_a) == sysreg.sctlr_m and !map.device() and m.bus.isRam(map.pa)) {
            const page = va & ~@as(u64, page_size - 1);
            s.fast_tlb.el[el][FastTlb.index(va)] = .{
                .read = if (map.readable) page else FastTlb.invalid,
                .write = if (map.writable) page else FastTlb.invalid,
                .addend = (map.pa - ram_base) -% page,
            };
        }
        return .{ .ok = map.pa | va % page_size };
    }
};

/// A machine with its own RAM and one vCPU, for tests.
pub const TestMachine = struct {
    machine: Machine,
    state: State,
    cache: BlockCache,
    tlb: Tlb,
    jit: ?*Jit = null,
    ram: []u8,
    code_pages: []u8,
    out_buffer: [4096]u8,
    out: std.Io.Writer,
    /// The host time for `runTimed`, in counter ticks.
    now: u64,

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
        t.machine.attach(&t.state);
        t.now = 0;
        t.cache.reset();
        t.tlb = .{};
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
        t.machine.resetDevices();
        t.cache.reset();
        t.tlb = .{};
        @memset(t.code_pages, 0);
        t.out.end = 0;
    }

    pub fn vcpu(t: *TestMachine) Vcpu {
        return .{ .state = &t.state, .cache = &t.cache, .tlb = &t.tlb, .jit = t.jit };
    }

    pub fn run(t: *TestMachine, budget: u64) Stop {
        return t.machine.run(t.vcpu(), budget);
    }

    /// Runs like the host does: in slices of `slice` instructions, each 1 ms of host time
    /// later, sleeping through `idle` until the next timer deadline. Returns the first other
    /// stop, or `budget` after `max_insns`.
    pub fn runTimed(t: *TestMachine, slice: u64, max_insns: u64) struct { Stop, u32 } {
        var idles: u32 = 0;
        while (t.state.insns < max_insns) {
            t.machine.syncTime(t.vcpu(), t.now);
            const stop = t.run(slice);
            switch (stop) {
                .budget => t.now += timer.frequency / 1000,
                .idle => {
                    idles += 1;
                    t.now += @max(timer.ticksToNext(&t.state) orelse timer.frequency / 1000, 1);
                },
                else => return .{ stop, idles },
            }
        }
        return .{ .budget, idles };
    }
};

test Bus {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    const bus = &t.machine.bus;

    try std.testing.expect(bus.write(ram_base + 1, .b64, 0x1122_3344_5566_7788, 0));
    try std.testing.expectEqual(0x2233_4455_6677_8800, bus.read(ram_base, .b64, 0));
    try std.testing.expectEqual(0x88, bus.read(ram_base + 1, .b8, 0));
    try std.testing.expectEqual(0x7788, bus.read(ram_base + 1, .b16, 0));
    // The last bytes of RAM, and accesses that run past its end or start below it.
    try std.testing.expect(bus.write(ram_base + 4092, .b32, 0xdead_beef, 0));
    try std.testing.expectEqual(0xdead_beef, bus.read(ram_base + 4092, .b32, 0));
    try std.testing.expectEqual(null, bus.read(ram_base + 4093, .b32, 0));
    try std.testing.expectEqual(null, bus.read(ram_base - 1, .b16, 0));
    try std.testing.expect(!bus.write(0, .b8, 0, 0));
    // MMIO: the PL011, the GIC's two parts, and a hole.
    try std.testing.expect(bus.write(pl011_base, .b32, 'A', 0));
    try std.testing.expectEqualStrings("A", t.out.buffered());
    try std.testing.expectEqual(null, bus.read(pl011_base + Pl011.size - 2, .b32, 0));
    try std.testing.expectEqual(0x0200_143b, bus.read(gic_dist_base + 8, .b32, 0));
    try std.testing.expectEqual(0x0202_143b, bus.read(gic_cpu_base + 0xfc, .b32, 0));
    try std.testing.expectEqual(null, bus.read(0x0a00_0000, .b32, 0));
    try std.testing.expectEqual(null, bus.codeAt(pl011_base));
    try std.testing.expectEqual(4, bus.codeAt(ram_base + 4092).?.len);
    try std.testing.expectEqual(null, bus.readRam(pl011_base));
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

test "mmu.elf runs an EL0 task with the MMU on" {
    const t = try runBare(@embedFile("mmu.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("mmu on\nhello from el0\nel0 data\nmmu ok\n", t.out.buffered());
}

test "faults.elf takes the expected exceptions" {
    const t = try runBare(@embedFile("faults.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("faults ok\n", t.out.buffered());
}

test "tlb.elf sees its remappings after TLB maintenance" {
    const t = try runBare(@embedFile("tlb.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("tlb ok\n", t.out.buffered());
}

test "excl.elf passes" {
    const t = try runBare(@embedFile("excl.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("excl ok\n", t.out.buffered());
}

test "gic.elf passes" {
    const t = try runBare(@embedFile("gic.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("gic ok\n", t.out.buffered());
}

test "timer.elf gets its interrupts, also from WFI" {
    const t = try TestMachine.create(std.testing.allocator, 1 << 20);
    defer t.destroy(std.testing.allocator);
    try t.load(@embedFile("timer.elf"));
    const stop, const idles = t.runTimed(10_000, 100_000_000);
    try std.testing.expectEqual(Stop.self_loop, stop);
    try std.testing.expectEqualStrings("timer ok\n", t.out.buffered());
    try std.testing.expect(idles >= 2);
}

test "run stops at the budget, at bus errors and at exception loops" {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    // 0: add x0, x0, #1; b 0
    std.mem.writeInt(u32, t.ram[0..4], 0x91000400, .little);
    std.mem.writeInt(u32, t.ram[4..8], 0x17ffffff, .little);
    try std.testing.expectEqual(Stop.budget, t.run(10));
    try std.testing.expectEqual(5, t.state.regs[0]);
    try std.testing.expectEqual(10, t.state.insns);
    try std.testing.expectEqual(ram_base, t.state.pc);

    // add x0, x0, #1; udf #0: an Unknown reason exception to VBAR_EL1 (0) + 0x200, where there
    // is nothing to fetch.
    std.mem.writeInt(u32, t.ram[4..8], 0x00000000, .little);
    t.cache.reset();
    try std.testing.expectEqual(Stop{ .bus_error = .{ .pc = 0x200, .addr = 0x200 } }, t.run(10));
    try std.testing.expectEqual(6, t.state.regs[0]);
    try std.testing.expectEqual(ram_base + 4, t.state.get(.elr_el1));
    try std.testing.expectEqual(0x0200_0000, t.state.get(.esr_el1));
    try std.testing.expectEqual(11, t.state.insns);

    // With the vectors in RAM full of `udf #0`, the vector itself takes the exception again.
    t.state = .{ .pc = ram_base };
    t.state.set(.vbar_el1, ram_base + 0x800);
    try std.testing.expectEqual(Stop{ .exception_loop = ram_base + 0xa00 }, t.run(10));

    // Falling off the end of RAM.
    t.state.pc = ram_base + 4096;
    try std.testing.expectEqual(Stop{ .bus_error = .{ .pc = ram_base + 4096, .addr = ram_base + 4096 } }, t.run(10));
}
