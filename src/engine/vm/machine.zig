//! The guest machine ("wasm-vm virt", QEMU-virt-like): RAM, the MMIO bus with the GICv2 and the
//! PL011, and the run loop that ties decoder, block cache, interpreter and JIT together, with
//! the MMU, exceptions, interrupts and the generic timer in between.
//!
//! Sharing: a `Machine` is set up once and shared by all vCPUs, each run by its own worker
//! (thread) on the shared memory. Everything a vCPU mutates by itself is in its `Vcpu` (the
//! timers are in its `State`). What vCPUs share:
//! - RAM: plain accesses, single-copy atomic when aligned; store-exclusives are atomic
//!   compare-exchanges (cpu/exclusive.zig); DMB/DSB and acquire/release are fences.
//! - The devices: every MMIO access, and every change of an interrupt line, holds the bus's
//!   device lock.
//! - The code map: a write to a page with translated code queues the invalidation of that page
//!   for every vCPU (`Mailbox.postCode`); each drops its blocks before its next dispatch step.
//!   Blocks are keyed by the physical address of their code (ir/block_cache.zig), so this is
//!   what keeps them current; TLB maintenance only drops the VA → block lookups.
//! - Each vCPU's `Mailbox` (cpu/smp.zig): PSCI power state, TLB maintenance broadcast by
//!   TLBI ...IS, kicks and wakeups. A vCPU handles its mailbox before every dispatch step.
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
const daif_i = @import("../cpu/state.zig").daif_i;
const sysreg = @import("../cpu/sysreg.zig");
const exception = @import("../cpu/exception.zig");
const mmu = @import("../cpu/mmu.zig");
const tlb = @import("../cpu/tlb.zig");
const Tlb = tlb.Tlb;
const Pl011 = @import("../dev/pl011.zig").Pl011;
const gic = @import("../dev/gic.zig");
const Gic = gic.Gic;
const timer = @import("../dev/timer.zig");
const elf = @import("../boot/elf.zig");
const smp = @import("../cpu/smp.zig");
const psci = @import("../dev/psci.zig");
const Blk = @import("../dev/virtio/blk.zig").Blk;
const scsi = @import("../dev/virtio/scsi.zig");
const Scsi = scsi.Scsi;
const Net = @import("../dev/virtio/net.zig").Net;
const P9 = @import("../dev/virtio/p9.zig").P9;
const gpu = @import("../dev/virtio/gpu.zig");
const Gpu = gpu.Gpu;
const input = @import("../dev/virtio/input.zig");
const Input = input.Input;
const Console = @import("../dev/virtio/console.zig").Console;
const Sound = @import("../dev/virtio/sound.zig").Sound;
const Pl031 = @import("../dev/pl031.zig").Pl031;
const Vmgenid = @import("../dev/vmgenid.zig").Vmgenid;
const virtio_mmio = @import("../dev/virtio/mmio.zig");
const virtio_queue = @import("../dev/virtio/queue.zig");
const Trace = @import("trace.zig").Trace;

/// Guest-physical memory map (QEMU-virt-like).
pub const gic_dist_base: u64 = 0x0800_0000;
pub const gic_cpu_base: u64 = 0x0801_0000;
pub const pl011_base: u64 = 0x0900_0000;
pub const pl031_base: u64 = 0x0901_0000;
pub const vmgenid_base: u64 = 0x0902_0000;
/// The virtio-mmio slots, `virtio_mmio.size` apart; slot `i` interrupts with SPI 16 + i. Devices
/// take them in the order they are attached (`attachDisk`, `attachDrives`, `attachNet`, `attachShare`, `attachGpu`,
/// `attachInput`, `attachConsole`, `attachSound`).
pub const virtio_base: u64 = 0x0a00_0000;
pub const ram_base: u64 = 0x4000_0000;
/// The PL011's interrupt: SPI 1.
pub const pl011_irq = gic.spi_base + 1;
/// The PL031's interrupt (SPI 2, as on QEMU's virt board): its alarm.
pub const pl031_irq = gic.spi_base + 2;
/// The VM generation ID's interrupt (SPI 3, edge-triggered): it changed (a resume).
pub const vmgenid_irq = gic.spi_base + 3;
pub const virtio_irq = gic.spi_base + 16;
/// Disks at most (virtio-blk).
pub const max_disks = 4;
/// Input devices at most (virtio-input: keyboard, tablet, mouse).
pub const max_inputs = 3;
/// virtio-mmio slots in use at most.
pub const max_virtio = 12;
/// The devices that are always there: the GIC's two parts, the PL011, the PL031 and the VM
/// generation ID.
const fixed_devices = 5;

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
/// reused for new code) can drop the stale translations, on every vCPU.
pub const CodeMap = struct {
    /// One byte per 4 KiB page of RAM: 1 if a vCPU may have translated a block from it. JIT
    /// code checks it before every store (jit/emit.zig), so only `0` and `1` are allowed.
    pages: []u8,
    /// Who gets told about writes to code pages.
    cpus: []smp.Mailbox = &.{},

    /// The size of `pages` for `ram_len` bytes of RAM.
    pub fn len(ram_len: usize) usize {
        return std.math.divCeil(usize, ram_len, page_size) catch unreachable;
    }

    /// Marks the page before its code is read, so a write after the read is noticed.
    pub fn markCode(m: *CodeMap, ram_offset: u64) void {
        const p = &m.pages[@intCast(ram_offset >> block_cache.page_shift)];
        if (@atomicLoad(u8, p, .monotonic) == 0) @atomicStore(u8, p, 1, .seq_cst);
    }

    /// Records a write of `n` bytes at `ram_offset` (after it happened). A code page is
    /// unmarked and every vCPU is told to drop its blocks of it, the writer after the current
    /// block, the others before their next.
    fn noteWrite(m: *CodeMap, ram_offset: u64, n: u64) void {
        const first = ram_offset >> block_cache.page_shift;
        const last = (ram_offset + n - 1) >> block_cache.page_shift;
        for (@intCast(first)..@intCast(last + 1)) |page| {
            if (@atomicLoad(u8, &m.pages[page], .seq_cst) == 0) continue;
            // One writer wins and tells everybody.
            if (@cmpxchgStrong(u8, &m.pages[page], 1, 0, .seq_cst, .seq_cst) != null) continue;
            for (m.cpus) |*c| c.postCode((ram_base >> block_cache.page_shift) + page);
        }
    }
};

/// The RAM pages written through a bus, for check mode (vm/check.zig): each page once, in the
/// order of their first write since the last `clear`.
pub const PageLog = struct {
    /// Pages of RAM it can tell apart (8 GiB: two RAMs, the reference's too, fit into engine64's
    /// 16 GiB); writes above make it overflow.
    const max_pages = 2 << 20;
    /// RAM page numbers.
    pages: [16 << 10]u32 = undefined,
    n: u32 = 0,
    /// More pages were written than `pages` holds.
    overflow: bool = false,
    /// One bit per RAM page: whether it is in `pages` (or would be, after an overflow).
    seen: [max_pages / 64]u64 = @splat(0),

    fn note(log: *PageLog, ram_offset: u64, n: u64) void {
        const first = ram_offset >> block_cache.page_shift;
        const last = (ram_offset + n - 1) >> block_cache.page_shift;
        for (@intCast(first)..@intCast(last + 1)) |page| {
            if (page >= max_pages) {
                log.overflow = true;
                continue;
            }
            const bit = @as(u64, 1) << @intCast(page % 64);
            if (log.seen[page / 64] & bit != 0) continue;
            log.seen[page / 64] |= bit;
            if (log.n == log.pages.len) {
                log.overflow = true;
                continue;
            }
            log.pages[log.n] = @intCast(page);
            log.n += 1;
        }
    }

    /// The RAM offset of the `i`th page.
    pub fn offset(log: *const PageLog, i: usize) u64 {
        return @as(u64, log.pages[i]) << block_cache.page_shift;
    }

    pub fn clear(log: *PageLog) void {
        if (log.overflow) {
            @memset(&log.seen, 0);
        } else for (log.pages[0..log.n]) |page| {
            log.seen[page / 64] = 0;
        }
        log.n = 0;
        log.overflow = false;
    }
};

test PageLog {
    const gpa = std.testing.allocator;
    const log = try gpa.create(PageLog);
    defer gpa.destroy(log);
    log.* = .{};
    // The last page of a reference machine's largest RAM is one it can tell apart, one more isn't.
    log.note(100, 1);
    log.note((8 << 30) - 1, 1);
    log.note(200, 1);
    try std.testing.expect(!log.overflow);
    try std.testing.expectEqual(2, log.n);
    try std.testing.expectEqual((8 << 30) - 4096, log.offset(1));
    log.note(8 << 30, 1);
    try std.testing.expect(log.overflow);
}

/// Flat guest-physical address space: RAM plus MMIO dispatch. RAM accesses may be unaligned.
pub const Bus = struct {
    /// Guest RAM at `ram_base`.
    ram: []u8,
    /// Bytes right after the RAM (in the host's memory as in the guest's) that are memory too but
    /// not RAM to the guest: the 3D display's host-visible region (gpu=venus, gpu.zig). No code
    /// runs from them, and the code map covers them (`CodeMap.len` of both).
    window: usize = 0,
    devices: []const Device,
    code: *CodeMap,
    /// Check mode records the reference interpreter's RAM writes here.
    log: ?*PageLog = null,
    /// Held for every device access (and by everything else that changes device state).
    lock: smp.Lock = .{},
    /// Check mode's vCPU, while it interprets a block (`Machine.exact`): an access that isn't
    /// RAM is not made; it sets `deferred` and fails like a bus error instead, and the block
    /// stops before that instruction, which then runs on its own (ir/interp.zig).
    defer_devices: bool = false,
    deferred: bool = false,

    /// Reads `size` bytes (little-endian) for vCPU `cpu`, or null if nothing is mapped there.
    pub fn read(bus: *Bus, addr: u64, size: ir.Size, cpu: u32) ?u64 {
        if (bus.ramBytes(addr, size.bytes())) |p| return readBytes(p, size);
        if (bus.defer_devices) {
            bus.deferred = true;
            return null;
        }
        const dev = bus.device(addr, size) orelse return null;
        bus.lock.acquire();
        defer bus.lock.release();
        return dev.read(dev.ctx, cpu, addr - dev.base, size);
    }

    /// Writes the low `size` bytes of `value` for vCPU `cpu`; false if nothing is mapped there.
    pub fn write(bus: *Bus, addr: u64, size: ir.Size, value: u64, cpu: u32) bool {
        if (bus.ramBytes(addr, size.bytes())) |p| {
            writeBytes(p, size, value);
            bus.noteWrite(addr, size.bytes());
            return true;
        }
        if (bus.defer_devices) {
            bus.deferred = true;
            return false;
        }
        const dev = bus.device(addr, size) orelse return false;
        bus.lock.acquire();
        defer bus.lock.release();
        dev.write(dev.ctx, cpu, addr - dev.base, size, value);
        return true;
    }

    fn readBytes(p: [*]const u8, size: ir.Size) u64 {
        return switch (size) {
            .b8 => p[0],
            .b16 => std.mem.readInt(u16, p[0..2], .little),
            .b32 => std.mem.readInt(u32, p[0..4], .little),
            .b64 => std.mem.readInt(u64, p[0..8], .little),
        };
    }

    fn writeBytes(p: [*]u8, size: ir.Size, value: u64) void {
        switch (size) {
            .b8 => p[0] = @truncate(value),
            .b16 => std.mem.writeInt(u16, p[0..2], @truncate(value), .little),
            .b32 => std.mem.writeInt(u32, p[0..4], @truncate(value), .little),
            .b64 => std.mem.writeInt(u64, p[0..8], value, .little),
        }
    }

    fn noteWrite(bus: *const Bus, addr: u64, n: u8) void {
        bus.noteRam(addr - ram_base, n);
    }

    /// Records a write of `n` bytes at RAM offset `offset` by anything but an instruction (a
    /// device's DMA): translated code of those pages goes, and check mode compares them.
    pub fn noteRam(bus: *const Bus, offset: u64, n: u64) void {
        if (n == 0) return;
        bus.code.noteWrite(offset, n);
        if (bus.log) |log| log.note(offset, n);
    }

    /// Guest RAM for a device (`virtio_queue.Memory`).
    fn dma(bus: *Bus) virtio_queue.Memory {
        return .{ .ram = bus.ram, .base = ram_base, .ctx = bus, .note = noteDma };
    }

    fn noteDma(ctx: *anyopaque, offset: u64, n: u64) void {
        const bus: *const Bus = @ptrCast(@alignCast(ctx));
        bus.noteRam(offset, n);
    }

    /// Atomically replaces the `size` bytes at the aligned RAM address `addr` with `new` if they
    /// hold `expected`; whether it did. Null if `addr` is not RAM.
    pub fn compareExchange(bus: *Bus, addr: u64, size: ir.Size, expected: u64, new: u64) ?bool {
        const p = bus.ramBytes(addr, size.bytes()) orelse return null;
        const swapped = switch (size) {
            .b64 => smp.cmpxchg64(@ptrCast(@alignCast(p)), expected, new),
            inline else => |z| blk: {
                const T = std.meta.Int(.unsigned, z.bits());
                const ptr: *T = @ptrCast(@alignCast(p));
                break :blk @cmpxchgStrong(T, ptr, @truncate(expected), @truncate(new), .seq_cst, .seq_cst) == null;
            },
        };
        if (swapped) bus.noteWrite(addr, size.bytes());
        return swapped;
    }

    /// Atomically replaces the `size` bytes at the aligned RAM address `addr` with `new` if they
    /// hold `expected` (its low `size` bytes), and returns what they held (zero-extended). Null
    /// if `addr` is not RAM.
    pub fn exchangeIf(bus: *Bus, addr: u64, size: ir.Size, expected: u64, new: u64) ?u64 {
        const want = expected & ones(size);
        while (true) {
            if (bus.compareExchange(addr, size, want, new) orelse return null) return want;
            // It held something else just now: that is what it held at the compare.
            const now = bus.loadAtomicSized(addr, size).?;
            if (now != want) return now;
        }
    }

    /// An aligned atomic RAM load of `size` bytes, zero-extended (null if not RAM).
    pub fn loadAtomicSized(bus: *const Bus, addr: u64, size: ir.Size) ?u64 {
        const p = bus.ramBytes(addr, size.bytes()) orelse return null;
        return switch (size) {
            .b64 => smp.load64(@ptrCast(@alignCast(p))),
            inline else => |z| @atomicLoad(std.meta.Int(.unsigned, z.bits()), @as(*std.meta.Int(.unsigned, z.bits()), @ptrCast(@alignCast(p))), .seq_cst),
        };
    }

    fn ones(size: ir.Size) u64 {
        return if (size == .b64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(size.bits())) - 1;
    }

    /// An aligned atomic RAM load (null if not RAM) and store (false if not RAM).
    pub fn loadAtomic(bus: *const Bus, addr: u64) ?u64 {
        const p = bus.ramBytes(addr, 8) orelse return null;
        return smp.load64(@ptrCast(@alignCast(p)));
    }

    pub fn storeAtomic(bus: *Bus, addr: u64, value: u64) bool {
        const p = bus.ramBytes(addr, 8) orelse return false;
        smp.store64(@ptrCast(@alignCast(p)), value);
        bus.noteWrite(addr, 8);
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
        const end = bus.ram.len + bus.window;
        if (offset >= end or end - offset < len) return null;
        return bus.ram.ptr + @as(usize, @intCast(offset));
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
    /// The guest spins on `b .` with nothing that could ever end it: IRQs masked (PSTATE.I,
    /// a halted kernel), or no timer armed and no interrupt pending (a bare program that is
    /// done). With IRQs unmasked and a timer armed it's waiting, not done: `idle` (`selfLoop`).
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
    /// WFI, so running again just continues. Also a `b .` with IRQs unmasked and a timer armed
    /// (`selfLoop`): the PC stays at it, so running again spins once more (one instruction)
    /// unless the interrupt has come.
    idle,
    /// PSCI SYSTEM_OFF (or CPU_OFF of the only vCPU).
    poweroff,
    /// PSCI SYSTEM_RESET.
    reset,
    /// Check mode only: the slice didn't start, because the host still owes the guest a reply
    /// to a request it took (main.zig `Vm.hostOwes`, vm/inorder.zig). Run again once it's given.
    host,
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
    found: BlockCache.Found,
    pc_alignment,
    /// The instruction fetch faults.
    abort: mmu.Fault,
    bus_error: u64,
};

pub const Machine = struct {
    bus: Bus,
    gic: Gic,
    uart: Pl011,
    rtc: Pl031,
    vmgenid: Vmgenid,
    /// virtio-blk, as disks are attached (`attachDisk`): `n_disks` of them.
    blks: [max_disks]Blk,
    n_disks: u32,
    /// virtio-scsi with the CD drives, once attached (`attachDrives`).
    scsi: Scsi,
    has_scsi: bool,
    /// virtio-net, once attached (`attachNet`).
    net: Net,
    has_net: bool,
    /// virtio-9p, once attached (`attachShare`).
    p9: P9,
    has_p9: bool,
    /// virtio-gpu, once attached (`attachGpu`).
    gpu: Gpu,
    has_gpu: bool,
    /// virtio-input, as input devices are attached (`attachInput`): `n_inputs` of them.
    inputs: [max_inputs]Input,
    n_inputs: u32,
    /// virtio-console (the page's extra terminals), once attached (`attachConsole`).
    console: Console,
    has_console: bool,
    /// virtio-snd, once attached (`attachSound`).
    sound: Sound,
    has_sound: bool,
    /// virtio-mmio slots 0 to `n_slots` - 1 hold devices.
    n_slots: u32,
    devices: [fixed_devices + max_virtio]Device,
    code: CodeMap,
    /// HVC #0 at EL1 calls PSCI (dev/psci.zig). On for Linux; for bare ELF programs only with
    /// more than one vCPU (so they can start the others), else HVC is UNDEFINED (no EL2).
    psci: bool,
    /// vCPUs on the board (MPIDR Aff0 0 to n_cpus - 1).
    n_cpus: u32,
    /// What each vCPU is told by the others (cpu/smp.zig).
    cpus: [smp.max_cpus]smp.Mailbox,
    /// Nonzero once SYSTEM_OFF (1) or SYSTEM_RESET (2) stopped the whole machine.
    halted: u32,
    /// Serializes store-exclusive pairs of 64-bit registers (wasm has no 128-bit atomics).
    pair_lock: smp.Lock,
    /// Check mode: the counters ignore the host's clock and follow the instruction counts
    /// (dev/timer.zig `syncVirtual`), on both machines.
    virtual_time: bool,
    /// Check mode's vCPU: everything from outside the instruction stream reaches the guest at
    /// an instruction count that doesn't depend on the block cache, the JIT or its regions, so
    /// a run is the same with any of them (`run` and `dispatch` say how).
    exact: bool,
    /// With `exact`: the most instructions in any JIT region compiled so far (jit/module.zig),
    /// so the most JIT code runs between two looks at `State.limit` (`regionLimit`).
    region_insns: u64,
    /// The highest counter value any vCPU has read (`readCounter`), under its lock (wasm32
    /// has no 64-bit atomics in Zig).
    counter_floor: u64,
    counter_lock: smp.Lock,
    /// Where vCPUs wait for each other's TLB maintenance (`flushAll`).
    flush_bell: smp.Doorbell,
    /// Check mode: what this machine's vCPU did last (interrupts and interpreted accesses;
    /// vm/check.zig records the steps).
    trace: ?*Trace,

    /// Sets up the machine with `n_cpus` vCPUs in place (the bus and devices point into `m`, so
    /// it must not move afterwards). `code_pages` needs `CodeMap.len(ram.len)` bytes. vCPUs
    /// `attach` their state.
    pub fn init(m: *Machine, ram: []u8, code_pages: []u8, uart_out: *std.Io.Writer, n_cpus: u32) void {
        std.debug.assert(code_pages.len >= CodeMap.len(ram.len));
        std.debug.assert(n_cpus >= 1 and n_cpus <= smp.max_cpus);
        @memset(code_pages, 0);
        m.n_cpus = n_cpus;
        m.gic = .{ .n_cpus = @intCast(n_cpus), .wake = .{ .ctx = m, .f = wakeCpu } };
        m.uart = .{ .out = uart_out, .gic = &m.gic, .irq = pl011_irq };
        m.cpus = @splat(.{});
        m.code = .{ .pages = code_pages, .cpus = m.cpus[0..n_cpus] };
        m.bus = .{ .ram = ram, .devices = &.{}, .code = &m.code };
        m.rtc = .{ .counter = .{ .ctx = m, .f = rtcCounter }, .gic = &m.gic, .irq = pl031_irq };
        m.vmgenid = .{ .gic = &m.gic, .irq = vmgenid_irq };
        m.devices[0..fixed_devices].* = .{
            .{ .base = gic_dist_base, .size = gic.dist_size, .ctx = &m.gic, .read = distRead, .write = distWrite },
            .{ .base = gic_cpu_base, .size = gic.cpu_size, .ctx = &m.gic, .read = cpuRead, .write = cpuWrite },
            m.uart.device(pl011_base),
            m.rtc.device(pl031_base),
            m.vmgenid.device(vmgenid_base),
        };
        for (&m.blks) |*b| {
            b.init(m.bus.dma(), &m.gic, 0);
            b.on_request = .{ .ctx = m, .f = wakeIo };
        }
        m.n_disks = 0;
        m.scsi.init(m.bus.dma(), &m.gic, 0);
        m.scsi.on_request = .{ .ctx = m, .f = wakeIo };
        m.has_scsi = false;
        m.net.init(m.bus.dma(), &m.gic, 0);
        m.net.on_kick = .{ .ctx = m, .f = wakeIo };
        m.has_net = false;
        m.p9.init(m.bus.dma(), &m.gic, 0);
        m.p9.on_kick = .{ .ctx = m, .f = wakeIo };
        m.has_p9 = false;
        m.gpu.init(m.bus.dma(), &m.gic, 0);
        m.has_gpu = false;
        for (&m.inputs) |*i| i.init(m.bus.dma(), &m.gic, 0, .keyboard);
        m.n_inputs = 0;
        m.console.init(m.bus.dma(), &m.gic, 0);
        m.console.on_output = .{ .ctx = m, .f = wakeIo };
        m.has_console = false;
        m.sound.init(m.bus.dma(), &m.gic, 0);
        m.sound.on_play = .{ .ctx = m, .f = wakeIo };
        m.has_sound = false;
        m.n_slots = 0;
        m.bus.devices = m.devices[0..fixed_devices];
        m.psci = false;
        m.pair_lock = .{};
        m.virtual_time = false;
        m.exact = false;
        m.region_insns = 0;
        m.counter_floor = 0;
        m.counter_lock = .{};
        m.flush_bell = .{};
        m.trace = null;
        m.resetCpus();
    }

    /// Connects the vCPU with state `s` (by its MPIDR) to the GIC and its mailbox.
    pub fn attach(m: *Machine, s: *State) void {
        const index = cpuIndexOf(s);
        m.cpus[index].state = s;
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        m.gic.attach(index, &s.irq);
    }

    /// Puts the devices back into their reset state.
    pub fn resetDevices(m: *Machine) void {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        m.gic.reset();
        m.uart.reset();
        m.rtc.reset();
        for (m.blks[0..m.n_disks]) |*b| b.reset();
        if (m.has_scsi) m.scsi.reset();
        if (m.has_net) m.net.reset();
        if (m.has_p9) m.p9.reset();
        if (m.has_gpu) m.gpu.reset();
        for (m.inputs[0..m.n_inputs]) |*i| i.reset();
        if (m.has_console) m.console.reset();
        if (m.has_sound) m.sound.reset();
    }

    /// Gives the machine another disk of `sectors` 512-byte sectors: virtio-blk in the next
    /// virtio-mmio slot. Its contents are the host's (`Blk.take`, `Blk.complete`). Returns its
    /// index, or null if there are `max_disks` already (or no slot is left).
    pub fn attachDisk(m: *Machine, sectors: u64, read_only: bool) ?u32 {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.n_disks == max_disks or m.n_slots == max_virtio) return null;
        const index = m.n_disks;
        const b = &m.blks[index];
        b.attach(sectors, read_only);
        b.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(b.device(m.slotBase()));
        m.n_disks += 1;
        return index;
    }

    /// Gives the machine `n` CD drives, empty ones: virtio-scsi in the next virtio-mmio slot. The host
    /// puts media in (`Scsi.change`) and reads them (`Scsi.take`, `Scsi.complete`). False if it has
    /// drives already, or no slot is left.
    pub fn attachDrives(m: *Machine, n: u32) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_scsi or n == 0 or n > scsi.max_drives or m.n_slots == max_virtio) return false;
        m.scsi.attach(n);
        m.scsi.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.scsi.device(m.slotBase()));
        m.has_scsi = true;
        return true;
    }

    /// Gives the machine its network card with the MAC address `mac`: virtio-net in the next
    /// virtio-mmio slot. The network is the host's (`Net.transmit`, `Net.deliver`). False if it
    /// has one already, or no slot is left.
    pub fn attachNet(m: *Machine, mac: [6]u8) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_net or m.n_slots == max_virtio) return false;
        m.net.mac = mac;
        m.net.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.net.device(m.slotBase()));
        m.has_net = true;
        return true;
    }

    /// Gives the machine its shared directory with the mount tag `tag`: virtio-9p in the next
    /// virtio-mmio slot. The directory is the host's (`P9.take`, `P9.reply`). False if it has one
    /// already, or no slot is left.
    pub fn attachShare(m: *Machine, tag: []const u8) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_p9 or m.n_slots == max_virtio) return false;
        m.p9.setTag(tag);
        m.p9.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.p9.device(m.slotBase()));
        m.has_p9 = true;
        return true;
    }

    /// Gives the machine its display: virtio-gpu in the next virtio-mmio slot, with the display
    /// mode `width` x `height` and a pool of `units` (`gpu.Gpu.attach`; `host` null for check mode's
    /// reference). Its commands are carried out when the driver notifies; the page reads the
    /// display (`gpu.Display`). False if it has one already, or no slot is left.
    pub fn attachGpu(m: *Machine, width: u32, height: u32, units: u32, host: ?gpu.Host) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_gpu or m.n_slots == max_virtio) return false;
        m.gpu.attach(width, height, units, host);
        m.gpu.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.gpu.device(m.slotBase()));
        m.has_gpu = true;
        return true;
    }

    /// Gives the machine another input device of `kind`: virtio-input in the next virtio-mmio
    /// slot. Its events are the host's (`Input.send`). Returns its index, or null if there are
    /// `max_inputs` already (or no slot is left).
    pub fn attachInput(m: *Machine, kind: input.Kind) ?u32 {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.n_inputs == max_inputs or m.n_slots == max_virtio) return null;
        const index = m.n_inputs;
        const i = &m.inputs[index];
        i.kind = kind;
        i.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(i.device(m.slotBase()));
        m.n_inputs += 1;
        return index;
    }

    /// Gives the machine its extra terminals: virtio-console in the next virtio-mmio slot. What the
    /// guest writes to them, and the host types, goes through `Console.take` and `Console.receive`.
    /// False if it has one already, or no slot is left.
    pub fn attachConsole(m: *Machine) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_console or m.n_slots == max_virtio) return false;
        m.console.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.console.device(m.slotBase()));
        m.has_console = true;
        return true;
    }

    /// Gives the machine a sound card: virtio-snd in the next virtio-mmio slot. What the guest plays
    /// is in its ring (`Sound.ring`), at the pace of `Sound.poll`. False if it has one already, or
    /// no slot is left.
    pub fn attachSound(m: *Machine) bool {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        if (m.has_sound or m.n_slots == max_virtio) return false;
        m.sound.transport.irq = virtio_irq + m.n_slots;
        m.addSlot(m.sound.device(m.slotBase()));
        m.has_sound = true;
        return true;
    }

    fn slotBase(m: *const Machine) u64 {
        return virtio_base + virtio_mmio.size * @as(u64, m.n_slots);
    }

    fn addSlot(m: *Machine, d: Device) void {
        m.devices[fixed_devices + m.n_slots] = d;
        m.n_slots += 1;
        m.bus.devices = m.devices[0 .. fixed_devices + m.n_slots];
    }

    /// The virtio-mmio slots in use.
    pub fn virtioSlots(m: *const Machine) u32 {
        return m.n_slots;
    }

    /// The counter of vCPU `cpu` as of its last sync (dev/pl031.zig).
    fn rtcCounter(ctx: *anyopaque, cpu: u32) u64 {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        const s = m.cpus[cpu % m.n_cpus].state orelse return 0;
        return s.timer.base;
    }

    /// A disk or a CD drive has a request for the host, the network card frames, the shared directory a
    /// request, the extra terminals output, or the sound card something to play: vCPU 0's worker
    /// handles them, so wake it.
    fn wakeIo(ctx: *anyopaque) void {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        m.cpus[0].kick(smp.event_io, true);
    }

    /// vCPU 0 on, the others off, nothing queued, not halted.
    pub fn resetCpus(m: *Machine) void {
        for (&m.cpus, 0..) |*c, i| c.reset(if (i == 0) .on else .off);
        @atomicStore(u32, &m.halted, 0, .seq_cst);
    }

    /// Copies the state of `other`'s devices (check mode's reference machine), keeping this
    /// machine's own connections.
    pub fn copyDevices(m: *Machine, other: *const Machine) void {
        const outputs = m.gic.outputs;
        const wake = m.gic.wake;
        m.gic = other.gic;
        m.gic.outputs = outputs;
        m.gic.wake = wake;
        m.uart.regs = other.uart.regs;
        m.uart.rx = other.uart.rx;
        m.uart.rx_head = other.uart.rx_head;
        m.uart.rx_len = other.uart.rx_len;
        m.rtc.epoch_ms = other.rtc.epoch_ms;
        m.rtc.offset = other.rtc.offset;
        m.rtc.regs = other.rtc.regs;
        m.vmgenid.id = other.vmgenid.id;
        for (&m.blks, &other.blks) |*b, *o| b.copyFrom(o);
        m.n_disks = other.n_disks;
        m.scsi.copyFrom(&other.scsi);
        m.has_scsi = other.has_scsi;
        m.net.copyFrom(&other.net);
        m.has_net = other.has_net;
        m.p9.copyFrom(&other.p9);
        m.has_p9 = other.has_p9;
        m.gpu.copyFrom(&other.gpu);
        m.has_gpu = other.has_gpu;
        for (&m.inputs, &other.inputs) |*i, *o| i.copyFrom(o);
        m.n_inputs = other.n_inputs;
        m.n_slots = other.n_slots;
        m.bus.devices = m.devices[0..other.bus.devices.len];
        m.gic.update();
    }

    /// Queues input for the PL011; returns how many bytes fit into its receive FIFO.
    pub fn uartInput(m: *Machine, bytes: []const u8) usize {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        return m.uart.receive(bytes);
    }

    /// The vCPU index of the CPU an MPIDR value (as PSCI takes it) names, if it exists.
    pub fn cpuIndex(m: *const Machine, mpidr: u64) ?u32 {
        if (mpidr & 0xff_00ff_ff00 != 0 or mpidr & 0xff >= m.n_cpus) return null;
        return @intCast(mpidr & 0xff);
    }

    pub fn mailbox(m: *Machine, s: *const State) *smp.Mailbox {
        return &m.cpus[cpuIndexOf(s)];
    }

    fn wakeCpu(ctx: *anyopaque, cpu: u32) void {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        m.cpus[cpu].kick(smp.event_irq, true);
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

    /// Brings the vCPU's counter up to the host time `now` (in counter ticks; ignored with
    /// `virtual_time`) and its timers with it. Called before every run slice.
    pub fn syncTime(m: *Machine, cpu: Vcpu, now: u64) void {
        const s = cpu.state;
        if (m.virtual_time) {
            // An idle vCPU 0 skips ahead to the RTC's alarm too, if that comes first: the RTC's
            // time is the counter's base (`rtcCounter`), so to where the base reaches it.
            const alarm: ?u64 = if (cpuIndexOf(s) != 0) null else if (m.rtcAlarm()) |at| at -| s.timer.base else null;
            timer.syncVirtual(s, alarm);
        } else timer.sync(s, now);
        m.updateTimers(cpu);
    }

    /// The counter value at which the RTC's alarm fires (vCPU 0's time), if one is armed.
    fn rtcAlarm(m: *Machine) ?u64 {
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        const at = m.rtc.alarmCount(0) orelse return null;
        return if (at < timer.never) at else null;
    }

    /// After an `idle` stop: the counter ticks until the vCPU has something to do without an
    /// interrupt from outside: its next timer, and for vCPU 0 also the RTC's alarm (it looks at
    /// the alarm, `updateTimers`). Null if neither is armed.
    pub fn idleTicks(m: *Machine, cpu: Vcpu) ?u64 {
        const s = cpu.state;
        const next = timer.ticksToNext(s);
        if (cpuIndexOf(s) != 0) return next;
        const alarm = (m.rtcAlarm() orelse return next) -| timer.count(s);
        return if (next) |n| @min(n, alarm) else alarm;
    }

    /// Before an MRS of the counter (or of a TimerValue, which is relative to it): keeps the
    /// counter consistent across vCPUs. Each vCPU extrapolates its own counter between syncs
    /// (dev/timer.zig), so one can run a little ahead of another, and a thread that moves to
    /// the other would see time go backwards (Linux's vDSO turns that into a jump of years).
    /// So no vCPU reads a value lower than one any vCPU has read before: a vCPU that is behind
    /// moves its counter up to the highest value read so far. With one vCPU (check mode) the
    /// counter is never behind its own reads, so nothing changes.
    pub fn readCounter(m: *Machine, cpu: Vcpu) void {
        if (m.n_cpus == 1) return;
        const s = cpu.state;
        const now = timer.count(s);
        m.counter_lock.acquire();
        const floor = m.counter_floor;
        m.counter_floor = @max(floor, now);
        m.counter_lock.release();
        if (floor > now) {
            timer.advance(s, floor);
            m.updateTimers(cpu);
        }
    }

    /// Sets the vCPU's timer interrupt lines from the timers' state and computes the next
    /// deadline.
    pub fn updateTimers(m: *Machine, cpu: Vcpu) void {
        const s = cpu.state;
        const index = cpuIndexOf(s);
        m.bus.lock.acquire();
        m.gic.setLevel(index, timer.ppi_phys, timer.level(s, .phys));
        m.gic.setLevel(index, timer.ppi_virt, timer.level(s, .virt));
        // The RTC's time moves with vCPU 0's counter: its alarm may be due.
        if (index == 0) m.rtc.update(0);
        m.bus.lock.release();
        s.timer.deadline = timer.deadline(s);
    }

    /// Updates the timers if their deadline has passed and takes a pending, unmasked interrupt.
    pub fn poll(m: *Machine, cpu: Vcpu) void {
        const s = cpu.state;
        if (s.insns >= s.timer.deadline) m.updateTimers(cpu);
        if (exception.pendingInterrupt(s)) |kind| {
            if (m.trace) |t| t.step(.{ .kind = if (kind == .fiq) .fiq else .irq, .pc = s.pc, .insns = s.insns });
            exception.takeInterrupt(s, kind);
        }
    }

    /// What a `b .` that just ran (the PC is still at it) means. With IRQs masked (PSTATE.I),
    /// nothing can end it: `self_loop` (a halted kernel, a bare program that is done). With IRQs
    /// unmasked it waits for an interrupt, as WFI does (a user program's `for (;;);`, which the
    /// timer preempts): null if one is pending already (the next `step` takes it), else `idle`
    /// while a timer is armed, so the host sleeps until it fires (or an interrupt comes from
    /// outside) instead of spinning. With no timer armed (a bare program that is done with IRQs
    /// still on) it's `self_loop` as before; so is a timer that fired without raising an
    /// interrupt (its line off at the GIC), at the next look.
    /// Each look is the one instruction of the `b .`: a wait costs one instruction per wakeup,
    /// like a WFI, so the instruction counts (and check mode, where the reference decides the
    /// same at the same instruction, vm/check.zig `follow`) don't depend on how long the host
    /// slept.
    pub fn selfLoop(m: *Machine, cpu: Vcpu) ?Stop {
        const s = cpu.state;
        if (s.get(.daif) & daif_i != 0) return .self_loop;
        m.updateTimers(cpu);
        if (exception.pendingInterrupt(s) != null) return null;
        if (m.idleTicks(cpu) == null) return .self_loop;
        timer.markIdle(s);
        return .idle;
    }

    /// Copies a bare ELF image into RAM and returns its entry point.
    pub fn loadElf(m: *const Machine, image: []const u8) elf.Error!u64 {
        return elf.load(m.bus.ram, ram_base, image);
    }

    // The vCPU's side of SMP: run slices, its mailbox, PSCI.

    /// Starts a run slice of the vCPU at host time `now` (its worker is about to run it).
    /// Returns a stop instead if it can't run: the machine halted, or the vCPU is off (`idle`:
    /// its worker sleeps until CPU_ON). Call `leave` after the slice either way.
    pub fn enter(m: *Machine, cpu: Vcpu, now: u64) ?Stop {
        const mb = m.mailbox(cpu.state);
        @atomicStore(u32, &mb.wake, 0, .seq_cst);
        // (Its ASID may have changed meanwhile: a reset, a snapshot. `handleEvents` follows.)
        m.publishSpace(cpu);
        @atomicStore(u32, &mb.running, 1, .seq_cst);
        if (m.haltStop()) |stop| return stop;
        switch (@atomicLoad(smp.Power, &mb.power, .seq_cst)) {
            .off => return .idle,
            .pending => m.powerOn(cpu),
            .on => {},
        }
        // Catch up with what happened while the vCPU didn't run.
        if (m.handleEvents(cpu)) |stop| return stop;
        m.syncTime(cpu, now);
        return null;
    }

    /// Ends a run slice: the vCPU doesn't execute guest code until the next `enter`.
    pub fn leave(m: *Machine, cpu: Vcpu) void {
        @atomicStore(u32, &m.mailbox(cpu.state).running, 0, .seq_cst);
        // A TLB broadcast may wait for it.
        m.flush_bell.ring();
    }

    fn haltStop(m: *const Machine) ?Stop {
        return switch (@atomicLoad(u32, &m.halted, .seq_cst)) {
            0 => null,
            1 => .poweroff,
            else => .reset,
        };
    }

    /// Stops every vCPU with `stop` (`poweroff` or `reset`).
    pub fn halt(m: *Machine, stop: Stop) void {
        const code: u32 = if (stop == .poweroff) 1 else 2;
        _ = @cmpxchgStrong(u32, &m.halted, 0, code, .seq_cst, .seq_cst);
        for (m.cpus[0..m.n_cpus]) |*c| c.kick(smp.event_halt, true);
        // A TLB broadcast waits no more.
        m.flush_bell.ring();
    }

    /// Handles what other vCPUs asked of this one: invalidations, and the machine's halt.
    pub fn handleEvents(m: *Machine, cpu: Vcpu) ?Stop {
        const mb = m.mailbox(cpu.state);
        const events = @atomicRmw(u32, &mb.events, .Xchg, 0, .seq_cst);
        if (events & smp.event_halt != 0) if (m.haltStop()) |stop| return stop;
        m.catchUp(cpu);
        return null;
    }

    pub fn eventsPending(m: *Machine, cpu: Vcpu) bool {
        return @atomicLoad(u32, &m.mailbox(cpu.state).events, .seq_cst) != 0;
    }

    /// Does the queued invalidations: TLB maintenance broadcast by other vCPUs, and the blocks
    /// of code pages that were written (also by this vCPU).
    pub fn catchUp(m: *Machine, cpu: Vcpu) void {
        const mb = m.mailbox(cpu.state);
        const work = mb.take();
        if (work.empty()) return;
        if (work.flush_all) {
            m.flush(cpu, .all);
        } else for (work.flushes[0..work.n_flushes]) |what| m.flush(cpu, what);
        if (work.code_all) {
            cpu.cache.reset();
        } else for (work.code[0..work.n_code]) |page| cpu.cache.invalidatePage(page);
        mb.finish(work.ticket);
        // A TLB broadcast may wait for it.
        m.flush_bell.ring();
    }

    /// TLB maintenance on this vCPU: its TLB, its jump cache (VA → block, the blocks stay) and
    /// its fast TLB (not ASID-tagged: its lower half has the current ASID's pages, and global
    /// ones; its upper half global pages only).
    pub fn flush(m: *Machine, cpu: Vcpu, what: block_cache.Translations) void {
        const fast = &cpu.state.fast_tlb;
        switch (what) {
            .all => {
                cpu.tlb.flushAll();
                fast.flush();
            },
            .asid => |asid| {
                cpu.tlb.flushAsid(asid);
                // (Another ASID's pages aren't in it, and global ones stay.)
                if (asid == sysreg.asid(cpu.state)) fast.flushLower();
            },
            .va => |x| {
                cpu.tlb.flushVa(x.va, x.asid);
                fast.flushVa(x.va);
            },
        }
        cpu.cache.flushJumps(what);
        // No translation of a global page in the lower half is left (`translate`).
        if (what == .all) m.publishLowGlobal(cpu, false);
    }

    // TLB maintenance across vCPUs (TLBI ...IS).
    //
    // A TLBI ...IS completes once no vCPU can use a translation it removes. Every other vCPU
    // gets it queued (`Mailbox.postFlush`) and does it at its next dispatch step, and the
    // TLBI waits only for those that could use such a translation before then
    // (`Mailbox.mustWait`):
    // - A vCPU that doesn't run guest code (`running` 0) handles its mailbox in `enter`, after
    //   it set `running`.
    // - TLBI by ASID removes only non-global translations of the ASID. Translations are
    //   tagged with their ASID everywhere a vCPU keeps them (TLB, jump cache, EL0's links)
    //   or only held for the current ASID (the fast TLB's lower half, dropped at a switch), so
    //   a vCPU that runs another ASID can't use them until it switches to that ASID. Each
    //   vCPU publishes its ASID (`Mailbox.space`, `publishSpace`) at every switch, before it
    //   runs code in the new address space, and then does what is queued for it.
    // - TLBI by VA with an ASID also removes global translations of the VA. In the upper half
    //   those are the kernel's, any vCPU may have them: it waits. In the lower half a vCPU
    //   publishes that it may have one (`space_low_global`, set by `translate` before the
    //   translation is used, cleared when TLBI of everything drops them all); without, the
    //   rule is the one for TLBI by ASID. (Linux maps user pages non-global, so only its
    //   identity map makes them, at boot and around suspend.)
    // - TLBI of everything, and by VA for all ASIDs, wait for every running vCPU.
    //
    // Why the ASID check is enough (the classic Dekker pattern, with seq_cst atomics, which
    // are one total order): the sender sets the target's `event_flush` (a read-modify-write)
    // and then reads its `space`; a target that switches ASID stores its `space` and then
    // reads its `events`. If the sender read the old ASID, its read came before the target's
    // store, so the target's read of `events` after the store sees the bit (or the target had
    // already taken the queue), and it does the queued work before it runs a single
    // instruction under the new ASID. If the sender read the new ASID, it waits. The same
    // holds for `running` and `enter`.
    //
    // ASID reuse: a vCPU that runs ASID A has done every TLBI by A whose sender didn't wait
    // for it, so when the OS reuses an ASID (Linux: after a rollover, with a local flush on
    // each CPU first), no stale translation from its previous owner survives on any vCPU
    // that runs it. Doing queued work late only removes more, never less. There is no EL2
    // here (no VMIDs, no stage 2): the EL1&0 regime is the only one.

    /// TLB maintenance on every vCPU (TLBI ...IS): done here, queued for the others, and
    /// waits for those that `mustWait` says could still use a translation it removes.
    pub fn flushAll(m: *Machine, cpu: Vcpu, what: block_cache.Translations) void {
        m.flush(cpu, what);
        const self = cpuIndexOf(cpu.state);
        const mine = &m.cpus[self];
        mine.broadcasts +%= 1;
        if (m.n_cpus == 1) return;
        var tickets: [smp.max_cpus]u32 = undefined;
        var waiting: u32 = 0;
        for (m.cpus[0..m.n_cpus], 0..) |*c, i| {
            if (i == self) continue;
            const post = c.postFlush(what);
            tickets[i] = post.ticket;
            // (After the post: see above.)
            if (c.mustWait(what)) {
                waiting |= @as(u32, 1) << @intCast(i);
                mine.waited +%= 1;
                c.hurry();
            } else {
                mine.skipped +%= 1;
                if (post.urgent) c.hurry();
            }
        }
        // A target may sleep in a broadcast of its own.
        m.flush_bell.ring();
        if (waiting != 0) m.waitFlushes(cpu, waiting, &tickets);
    }

    const FlushWait = struct {
        m: *Machine,
        cpu: Vcpu,
        waiting: *u32,
        tickets: *const [smp.max_cpus]u32,

        /// Whether the wait is over (drops the vCPUs that have caught up; all if the machine
        /// halted, whose vCPUs may never answer), or the vCPU has work of its own to do.
        fn ready(w: FlushWait) bool {
            if (w.m.haltStop() != null) w.waiting.* = 0;
            const mine = w.m.mailbox(w.cpu.state);
            if (mine.flushPending()) return true;
            var rest = w.waiting.*;
            while (rest != 0) : (rest &= rest - 1) {
                const i = @ctz(rest);
                if (w.m.cpus[i].caughtUp(w.tickets[i])) w.waiting.* &= ~(@as(u32, 1) << @intCast(i));
            }
            return w.waiting.* == 0;
        }
    };

    /// Waits until the vCPUs in `waiting` (a bit each) did the TLB maintenance numbered
    /// `tickets`: spins a little, then sleeps on the doorbell. Meanwhile it does what others
    /// post to it (they may wait for it in turn).
    noinline fn waitFlushes(m: *Machine, cpu: Vcpu, waiting: u32, tickets: *const [smp.max_cpus]u32) void {
        var left = waiting;
        const w: FlushWait = .{ .m = m, .cpu = cpu, .waiting = &left, .tickets = tickets };
        const mine = m.mailbox(cpu.state);
        var spins: u32 = 0;
        while (true) : (spins += 1) {
            if (mine.flushPending()) m.catchUp(cpu);
            if (w.ready()) {
                if (left == 0) return;
                continue;
            }
            if (spins < 200) {
                std.atomic.spinLoopHint();
            } else {
                // (A timeout only in case a ring was missed: every way a wait ends rings.)
                m.flush_bell.sleep(w, FlushWait.ready, 1_000_000);
            }
        }
    }

    /// Publishes the vCPU's address space for TLB broadcasts (`Mailbox.space`), and does the
    /// TLB maintenance queued for it, which they may not have waited for: call it after its
    /// ASID changed, before it runs code under the new one.
    pub fn publishSpace(m: *Machine, cpu: Vcpu) void {
        if (m.n_cpus == 1) return;
        const mb = m.mailbox(cpu.state);
        const old = @atomicLoad(u32, &mb.space, .monotonic);
        const new = (old & ~@as(u32, 0xffff)) | sysreg.asid(cpu.state);
        if (new == old) return;
        @atomicStore(u32, &mb.space, new, .seq_cst);
        if (m.eventsPending(cpu)) m.catchUp(cpu);
    }

    /// Sets or clears the vCPU's `space_low_global`.
    fn publishLowGlobal(m: *Machine, cpu: Vcpu, on: bool) void {
        if (m.n_cpus == 1) return;
        const mb = m.mailbox(cpu.state);
        const old = @atomicLoad(u32, &mb.space, .monotonic);
        const new = if (on) old | smp.space_low_global else old & ~@as(u32, smp.space_low_global);
        if (new != old) @atomicStore(u32, &mb.space, new, .seq_cst);
    }

    /// Translates `va` for the vCPU (mmu.zig `translate`). Every translation the vCPU uses or
    /// caches comes from here (AT too: `translateAt`). Before a translation of a global page in the
    /// lower half is used, the vCPU notes that it may have one: for its own TLB maintenance by
    /// VA with an ASID, which then can't keep other ASIDs' links (`BlockCache.low_global`),
    /// and for the other vCPUs' (`flushAll`). It publishes that, and walks the tables again
    /// after: a TLBI ...IS that didn't see it published came before (the store and the
    /// sender's read of it are seq_cst, and the sender's DSB and the fence here order the
    /// descriptor's write and the walk), so the walk sees the tables as that TLBI left them.
    fn translate(m: *Machine, cpu: Vcpu, va: u64, kind: mmu.Access, as: mmu.As) mmu.Result {
        const s = cpu.state;
        const result = mmu.translate(&m.bus, s, cpu.tlb, va, kind, as);
        switch (result) {
            .ok => |map| if (map.global and va >> 55 & 1 == 0 and !cpu.cache.low_global) return m.lowGlobal(cpu, va, kind, as, result),
            .fault => {},
        }
        return result;
    }

    noinline fn lowGlobal(m: *Machine, cpu: Vcpu, va: u64, kind: mmu.Access, as: mmu.As, result: mmu.Result) mmu.Result {
        const s = cpu.state;
        // (With the MMU off nothing is cached that TLB maintenance reaches.)
        if (s.get(.sctlr_el1) & sysreg.sctlr_m == 0) return result;
        const published = m.n_cpus == 1 or
            @atomicLoad(u32, &m.mailbox(s).space, .monotonic) & smp.space_low_global != 0;
        cpu.cache.low_global = true;
        if (published) return result;
        m.publishLowGlobal(cpu, true);
        smp.fence();
        cpu.tlb.flushVa(tlb.normalize(va), null);
        return mmu.translate(&m.bus, s, cpu.tlb, va, kind, as);
    }

    /// AT S1E1R/W, S1E1RP/WP and S1E0R/W: the PAR_EL1 value for translating `va` (through
    /// `translate`).
    pub fn translateAt(m: *Machine, cpu: Vcpu, va: u64, write: bool, as: mmu.As) u64 {
        return mmu.par(m.translate(cpu, va, if (write) .write else .read, as));
    }

    /// Sets the instruction count at which JIT regions leave, unless that would hide a kick.
    fn setLimit(m: *Machine, cpu: Vcpu, limit: u64) void {
        const s = cpu.state;
        if (smp.load64(&s.limit) == limit) return;
        smp.store64(&s.limit, limit);
        if (m.eventsPending(cpu)) smp.store64(&s.limit, 0);
    }

    /// PSCI CPU_ON: starts vCPU `index` at `entry` with X0 = `context` (a PSCI return code).
    pub fn cpuOn(m: *Machine, index: u32, entry: u64, context: u64) i64 {
        const mb = &m.cpus[index];
        mb.lock.acquire();
        const power = @atomicLoad(smp.Power, &mb.power, .seq_cst);
        if (power == .off) {
            mb.entry = entry;
            mb.context = context;
            @atomicStore(smp.Power, &mb.power, .pending, .seq_cst);
        }
        mb.lock.release();
        return switch (power) {
            .on => psci.already_on,
            .pending => psci.on_pending,
            .off => blk: {
                mb.kick(smp.event_power, true);
                break :blk psci.success;
            },
        };
    }

    /// PSCI CPU_OFF of the vCPU: it stops (`idle`) until a CPU_ON. The last vCPU to go off
    /// powers the machine off.
    pub fn cpuOff(m: *Machine, cpu: Vcpu) Stop {
        @atomicStore(smp.Power, &m.mailbox(cpu.state).power, .off, .seq_cst);
        for (m.cpus[0..m.n_cpus]) |*c| {
            if (@atomicLoad(smp.Power, &c.power, .seq_cst) != .off) return .idle;
        }
        m.halt(.poweroff);
        return .poweroff;
    }

    /// PSCI AFFINITY_INFO of vCPU `index`.
    pub fn affinity(m: *const Machine, index: u32) smp.Power {
        return @atomicLoad(smp.Power, &m.cpus[index].power, .seq_cst);
    }

    /// Resets the vCPU to start at the entry point CPU_ON gave it: EL1h, MMU off, everything
    /// masked, nothing translated.
    fn powerOn(m: *Machine, cpu: Vcpu) void {
        const index = cpuIndexOf(cpu.state);
        const mb = &m.cpus[index];
        mb.lock.acquire();
        const entry = mb.entry;
        const context = mb.context;
        @atomicStore(smp.Power, &mb.power, .on, .seq_cst);
        mb.lock.release();
        // Whatever was queued is moot now.
        mb.finish(mb.take().ticket);
        m.flush_bell.ring();
        // The instruction counter keeps counting (for the host's statistics).
        const insns = cpu.state.insns;
        m.resetCpu(cpu, index, entry, context);
        cpu.state.insns = insns;
    }

    /// Puts vCPU `index` into its reset state at `pc` with X0 = `x0`.
    pub fn resetCpu(m: *Machine, cpu: Vcpu, index: u32, pc: u64, x0: u64) void {
        const s = cpu.state;
        s.* = .{ .pc = pc };
        s.regs[0] = x0;
        s.set(.mpidr_el1, s.get(.mpidr_el1) | index);
        cpu.cache.reset();
        cpu.tlb.* = .{};
        m.publishLowGlobal(cpu, false);
        m.publishSpace(cpu);
        // Its interrupt output was cleared with the state.
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        m.gic.update();
    }

    /// Runs `cpu` for about `budget` guest instructions (whole blocks, so it may overshoot by
    /// less than one block, or one JIT region). With `exact`, for exactly `budget` instructions
    /// unless it stops before.
    pub fn run(m: *Machine, cpu: Vcpu, budget: u64) Stop {
        const end = cpu.state.insns +| budget;
        while (cpu.state.insns < end) {
            if (m.step(cpu, end)) |stop| return stop;
        }
        return .budget;
    }

    /// One dispatch: the mailbox, timers and interrupts are looked at first; then the JIT
    /// region that covers the block at the PC runs (until `end` instructions or the next timer
    /// deadline at most, or a kick), or else the interpreted block, and the blocks after it
    /// while `step` would find nothing to do in between (`dispatch`).
    pub fn step(m: *Machine, cpu: Vcpu, end: u64) ?Stop {
        const s = cpu.state;
        if (m.eventsPending(cpu)) if (m.handleEvents(cpu)) |stop| return stop;
        m.poll(cpu);
        const pc = s.pc;
        const insns = s.insns;
        // (Two instances, so the usual one has no test of `exact` in it. With two, the compiler
        // no longer inlines what `dispatch` calls per block, so those calls say it themselves.)
        const stop = if (m.exact) m.dispatch(cpu, end, true) else m.dispatch(cpu, end, false);
        if (stop == null and s.pc == pc and s.insns == insns) return .{ .exception_loop = pc };
        return stop;
    }

    /// Where JIT regions leave for the instruction count `limit`. With `exact` so far before it
    /// that they can't run past it: a region runs each of its blocks at most once between two
    /// back edges (jit/emit.zig), and a link to the next region looks at the limit too, so JIT
    /// code runs at most `region_insns` instructions past a look. The interpreter runs the rest.
    fn regionLimit(m: *const Machine, comptime exact: bool, limit: u64) u64 {
        return if (exact) limit -| m.region_insns else limit;
    }

    /// With `exact`, a step ends exactly at `end` and at the next timer deadline: those are
    /// where things from outside reach the guest (the host's replies and inputs between
    /// slices, timer interrupts), so they must not depend on how far a JIT region or a block
    /// happened to run past them. JIT regions run only while they can't reach the limit
    /// (`regionLimit`), whole interpreted blocks only while they end at it or before, and single
    /// instructions do the rest. An interpreted block also stops before an access that isn't
    /// RAM, which runs on its own as with JIT code (a slow exit), so an interrupt that access
    /// raises is taken right after it either way.
    fn dispatch(m: *Machine, cpu: Vcpu, end: u64, comptime exact: bool) ?Stop {
        const s = cpu.state;
        m.setLimit(cpu, m.regionLimit(exact, @min(end, s.timer.deadline)));
        var pc = s.pc;
        if (s.il != 0) {
            exception.takeSync(s, .illegal_state, 0, pc);
            return null;
        }
        var found = switch (m.entryAt(cpu, pc)) {
            .found => |f| f,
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
        var chained = false;
        blocks: while (true) {
            const e = found.entry;
            const limit = @min(end, s.timer.deadline);
            if (exact and s.insns + e.block.insns > limit) return m.single(cpu);
            if (cpu.jit) |jit| if (!exact or s.insns < m.regionLimit(exact, limit)) {
                // (`step` set the limit for the first block.)
                if (chained and e.region != 0) m.setLimit(cpu, m.regionLimit(exact, limit));
                // (Most interpreted blocks have no region: no call to find that out.)
                if (if (e.region != 0) m.regionCall(cpu, pc, found) else null) |first| {
                    var call = first;
                    while (true) {
                        // JIT code goes on through the links itself (`Jit.call`) and returns here
                        // when one is missing.
                        switch (@call(.always_inline, Jit.call, .{ jit, call, cpu.cache, s })) {
                            .next => {},
                            // The instruction at the PC needs the interpreter: MMIO, a code page,
                            // outside RAM, a TLB miss, or an instruction for the engine.
                            .slow => return m.single(cpu),
                            _ => unreachable,
                        }
                        // On to the region of the next block while nothing else needs a look:
                        // only instructions that leave through the slow exit change the context
                        // or the ASID, the region stopped at the limit (the budget, the next
                        // timer deadline, or a kick), and no interrupt is deliverable (after
                        // a DAIF write regions leave if one is pending).
                        if (s.insns >= smp.load64(&s.limit) or m.eventsPending(cpu)) return null;
                        if (exception.pendingInterrupt(s) != null) return null;
                        const next = switch (m.entryAt(cpu, s.pc)) {
                            .found => |f| f,
                            else => return null,
                        };
                        call = (if (next.entry.region != 0) m.regionCall(cpu, s.pc, next) else null) orelse {
                            // No region runs it: it is interpreted here, as after a `step`
                            // (which would find nothing to do before it either).
                            found = next;
                            pc = s.pc;
                            chained = true;
                            continue :blocks;
                        };
                    }
                }
            };
            // The interpreted block, and then on to the next block without a new `step` while
            // `step` would find nothing to do before it: the block ended with a branch (no
            // exception, no instruction for the engine, so the context and the ASID are the
            // same), it dropped no blocks, no event is pending, the instruction count is below
            // `end` and the next timer deadline (`poll` wouldn't update the timers), and no
            // interrupt is deliverable.
            const after = s.insns + e.block.insns;
            const generation = cpu.cache.generation;
            if (m.interpret(cpu, e, pc, exact)) |stop| return stop;
            if (s.insns != after or generation != cpu.cache.generation) return null;
            if (e.block.exit == .system or e.block.exit == .undefined) return null;
            if (s.insns >= limit or m.eventsPending(cpu)) return null;
            if (exception.pendingInterrupt(s) != null) return null;
            found = @call(.always_inline, successor, .{ m, cpu, e, pc }) orelse return null;
            pc = s.pc;
            chained = true;
        }
    }

    /// The block at the PC after block `e` left through a branch, as `entryAt` finds it (null
    /// if the fetch faults: `step` takes the exception), but first in the jump cache slot where
    /// `e`'s successor was last time (that way, after a conditional branch), without working out
    /// the context (the block's own: a branch keeps it) and the slot. `pc` is where `e` ran. The
    /// jump cache ends up as a `step` would leave it.
    fn successor(m: *Machine, cpu: Vcpu, e: *BlockCache.Entry, pc: u64) ?BlockCache.Found {
        const s = cpu.state;
        const cache = cpu.cache;
        const way: u1 = switch (e.block.exit) {
            .branch => |br| @intFromBool(s.pc -% pc != br.nonzero -% e.block.pc),
            else => 0,
        };
        if (@call(.always_inline, BlockCache.findJumpIn, .{ cache, e.successor[way], s.pc, e.ctx, sysreg.asid(s) })) |f| return f;
        const generation = cache.generation;
        const found = switch (m.entryAt(cpu, s.pc)) {
            .found => |f| f,
            else => return null,
        };
        // (Unless translating it dropped blocks: `e` may be gone.)
        if (generation == cache.generation) e.successor[way] = cache.slotOf(found.jump);
        return found;
    }

    /// Interprets block `e` at `pc` (and counts it for the JIT).
    fn interpret(m: *Machine, cpu: Vcpu, e: *BlockCache.Entry, pc: u64, comptime exact: bool) ?Stop {
        const s = cpu.state;

        s.insns += e.block.insns;
        const generation = cpu.cache.generation;
        if (exact) m.bus.defer_devices = true;
        const stop = interp.exec(&e.block, m, cpu);
        if (exact) m.bus.defer_devices = false;
        if (exact and m.bus.deferred) {
            // (`exact`) It stopped before an access that isn't RAM: that instruction alone, as
            // after JIT code's slow exit.
            m.bus.deferred = false;
            if (m.eventsPending(cpu)) if (m.handleEvents(cpu)) |halt_stop| return halt_stop;
            return m.single(cpu);
        }
        const self_loop = e.block.isSelfLoop();
        // The block may have written code (its own blocks of it go now) or been kicked.
        if (m.eventsPending(cpu)) if (m.handleEvents(cpu)) |halt_stop| return halt_stop;
        if (cpu.jit) |jit| {
            // Not if blocks were dropped (code writes, TLBI): `e` may be gone.
            if (stop == null and !self_loop and generation == cpu.cache.generation) @call(.always_inline, Jit.hit, .{ jit, m, cpu, e, pc });
        }
        if (stop) |x| return x;
        if (self_loop) return m.selfLoop(cpu);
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
        if (m.eventsPending(cpu)) if (m.handleEvents(cpu)) |halt_stop| return halt_stop;
        if (stop) |x| return x;
        if (block.isSelfLoop()) return m.selfLoop(cpu);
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
        const map = switch (m.translate(cpu, pc, .fetch, .of(s))) {
            .ok => |map| map,
            .fault => |f| return .{ .abort = f },
        };
        const pa = map.pa | pc % page_size;
        const bytes = m.bus.codeAt(pa) orelse return .{ .bus_error = pa };
        return .{ .code = .{ .bytes = bytes, .pa = pa, .map = map } };
    }

    /// The block at `pc` for the vCPU's current context: through the jump cache, else the
    /// block of the physical address the fetch translates to, translated on a miss.
    /// Translating takes no exception: the caller decides what a fault means.
    pub fn entryAt(m: *Machine, cpu: Vcpu, pc: u64) Lookup {
        if (pc % 4 != 0) return .pc_alignment;
        const s = cpu.state;
        const ctx: decode.Context = .of(s);
        const asid = sysreg.asid(s);
        const cache = cpu.cache;
        if (cache.findJump(pc, @bitCast(ctx), asid)) |f| return .{ .found = f };
        cache.counters.jump_misses +%= 1;
        const code = switch (m.fetch(cpu, pc)) {
            .code => |c| c,
            .abort => |f| return .{ .abort = f },
            .bus_error => |pa| return .{ .bus_error = pa },
        };
        const e = cache.lookup(code.pa, @bitCast(ctx)) orelse blk: {
            m.code.markCode(code.pa - ram_base);
            var b = cache.builder(pc);
            decode.translate(&b, code.bytes, ctx);
            break :blk cache.insert(&b, code.pa, @bitCast(ctx));
        };
        return .{ .found = cache.fillJump(pc, @bitCast(ctx), asid, !ctx.mmu or code.map.global, code.map.shift, e) };
    }

    /// How to run the block `found` at `pc` in its JIT region, if it has one. The region runs its
    /// blocks at `pc` minus where the block is in the region's frame (`Call.delta`), and enters a
    /// block on another of its pages only if that page is mapped there too (`Call.mask`), as an
    /// executable page for the current EL. The jump cache entry keeps the answer until TLB
    /// maintenance drops it, or could change the mask (by VA in the entry's half of the VAs, or
    /// of everything: `BlockCache.mask_epochs`). So does the link to it, which JIT code takes to
    /// go on there without the dispatcher (ir/block_cache.zig).
    fn regionCall(m: *Machine, cpu: Vcpu, pc: u64, found: BlockCache.Found) ?Jit.Call {
        const cache = cpu.cache;
        const s = cpu.state;
        const e = found.entry;
        const id = cache.regionOf(e) orelse return null;
        const r = &cache.regions[id];
        const j = found.jump;
        if (j.region != e.region or j.region_serial != e.region_serial or (r.n_pages > 1 and !cache.maskCurrent(j))) {
            const k = r.pageOf(e.ppage()).?;
            const delta = ((pc >> block_cache.page_shift) -% r.vpages[k]) << block_cache.page_shift;
            var mask: u8 = @as(u8, 1) << @intCast(k);
            var global = j.global;
            for (r.pages[0..r.n_pages], r.vpages[0..r.n_pages], 0..) |ppage, vpage, i| {
                if (i == k) continue;
                const va = (vpage << block_cache.page_shift) +% delta;
                // (Regions don't span the VA halves: see jit/module.zig.)
                if ((va ^ pc) >> 55 & 1 != 0) continue;
                const map = switch (m.translate(cpu, va, .fetch, .of(s))) {
                    .ok => |map| map,
                    .fault => continue,
                };
                if (map.pa != ppage << block_cache.page_shift) continue;
                mask |= @as(u8, 1) << @intCast(i);
                global = global and map.global;
            }
            cache.setJumpRegion(j, e, delta, mask, global, sysreg.asid(s));
        }
        r.used = true;
        e.entered = true;
        cache.setLinkAsid(sysreg.asid(s));
        cache.fillLink(pc, j.ctx, j.global, e, id, e.region_entry, j.delta, j.mask);
        return .{ .region = id, .entry = e.region_entry, .delta = j.delta, .mask = j.mask };
    }

    /// Reads `size` bytes at `va` for the vCPU, with EL0's permissions if `unpriv`.
    pub fn load(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, unpriv: bool) Access {
        const s = cpu.state;
        const index = cpuIndexOf(s);
        const result = m.loadPa(cpu, va, size, unpriv, index);
        // (Not one that wasn't made: `Bus.defer_devices`.)
        if (m.trace) |t| if (result.pa) |pa| if (!m.bus.deferred) t.access(.{
            .kind = .load,
            .size = size.bytes(),
            .el = if (unpriv) 0 else s.el,
            .pc = va,
            .insns = s.insns,
            .to_pc = pa,
            .to_insns = if (result.access == .ok) result.access.ok else 0,
        });
        return result.access;
    }

    /// `load` without the calls, for the interpreter, when it is that simple: the fast TLB has
    /// the page (as JIT code finds it), it is RAM, and nothing is traced. Else null.
    pub inline fn loadFast(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, unpriv: bool) ?u64 {
        if (m.trace != null) return null;
        const pa = fastPa(cpu.state, va, size, unpriv, false) orelse return null;
        const p = m.bus.ramBytes(pa, size.bytes()) orelse return null;
        return Bus.readBytes(p, size);
    }

    /// `store` the same way (`loadFast`); false if it didn't.
    pub inline fn storeFast(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, value: u64, unpriv: bool) bool {
        if (m.trace != null) return false;
        const pa = fastPa(cpu.state, va, size, unpriv, true) orelse return false;
        const p = m.bus.ramBytes(pa, size.bytes()) orelse return false;
        Bus.writeBytes(p, size, value);
        m.bus.noteWrite(pa, size.bytes());
        return true;
    }

    /// A load and the PA it went to (the first byte's), if it got that far.
    const PaAccess = struct { access: Access, pa: ?u64 };

    fn loadPa(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, unpriv: bool, index: u32) PaAccess {
        const s = cpu.state;
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) == 0) {
            return .{ .access = if (m.bus.read(va, size, index)) |v| .{ .ok = v } else .{ .bus_error = va }, .pa = va };
        }
        if (fastPa(s, va, size, unpriv, false)) |pa| {
            return .{ .access = if (m.bus.read(pa, size, index)) |v| .{ .ok = v } else .{ .bus_error = pa }, .pa = pa };
        }
        const pa = switch (m.translateData(cpu, va, size, .read, unpriv)) {
            .ok => |pa| pa,
            .fault => |f| return .{ .access = .{ .fault = f }, .pa = null },
            .split => |pages| {
                // An unaligned access across two pages: byte by byte, both pages translated.
                const first = page_size - va % page_size;
                var v: u64 = 0;
                const pa = pages[0] | va % page_size;
                for (0..size.bytes()) |k| {
                    const at = (if (k < first) pages[0] else pages[1]) | (va +% k) % page_size;
                    const byte = m.bus.read(at, .b8, index) orelse return .{ .access = .{ .bus_error = at }, .pa = pa };
                    v |= byte << @intCast(8 * k);
                }
                return .{ .access = .{ .ok = v }, .pa = pa };
            },
        };
        return .{ .access = if (m.bus.read(pa, size, index)) |v| .{ .ok = v } else .{ .bus_error = pa }, .pa = pa };
    }

    /// Writes the low `size` bytes of `value` at `va` for the vCPU.
    pub fn store(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, value: u64, unpriv: bool) Access {
        const s = cpu.state;
        const result = m.storePa(cpu, va, size, value, unpriv, cpuIndexOf(s));
        // (Not one that wasn't made: `Bus.defer_devices`.)
        if (m.trace) |t| if (result.pa) |pa| if (!m.bus.deferred) t.access(.{
            .kind = .store,
            .size = size.bytes(),
            .el = if (unpriv) 0 else s.el,
            .pc = va,
            .insns = s.insns,
            .to_pc = pa,
            .to_insns = value,
        });
        return result.access;
    }

    fn storePa(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, value: u64, unpriv: bool, index: u32) PaAccess {
        const s = cpu.state;
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) == 0) {
            return .{ .access = if (m.bus.write(va, size, value, index)) .{ .ok = 0 } else .{ .bus_error = va }, .pa = va };
        }
        if (fastPa(s, va, size, unpriv, true)) |pa| {
            return .{ .access = if (m.bus.write(pa, size, value, index)) .{ .ok = 0 } else .{ .bus_error = pa }, .pa = pa };
        }
        const pa = switch (m.translateData(cpu, va, size, .write, unpriv)) {
            .ok => |pa| pa,
            .fault => |f| return .{ .access = .{ .fault = f }, .pa = null },
            .split => |pages| {
                const first = page_size - va % page_size;
                for (0..size.bytes()) |k| {
                    const at = (if (k < first) pages[0] else pages[1]) | (va +% k) % page_size;
                    if (!m.bus.write(at, .b8, value >> @intCast(8 * k), index)) return .{ .access = .{ .bus_error = at }, .pa = pages[0] | va % page_size };
                }
                return .{ .access = .{ .ok = 0 }, .pa = pages[0] | va % page_size };
            },
        };
        return .{ .access = if (m.bus.write(pa, size, value, index)) .{ .ok = 0 } else .{ .bus_error = pa }, .pa = pa };
    }

    /// The result of `storeExclusive`.
    pub const Exclusive = union(enum) {
        /// Whether memory still held the expected values, and so took the new ones.
        stored: bool,
        fault: mmu.Fault,
        /// Not RAM: the caller does it the slow way.
        not_ram,
    };

    /// The atomic part of a store-exclusive of `n` (1 or 2) elements of `size` at the aligned
    /// `va`: stores `values` if memory still holds `expected` (cpu/exclusive.zig).
    pub fn storeExclusive(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size, n: u2, expected: [2]u64, values: [2]u64) Exclusive {
        const s = cpu.state;
        const pa = switch (m.atomicPa(cpu, va, size)) {
            .ok => |pa| pa,
            .fault => |f| return .{ .fault = f },
            .split => unreachable,
        };
        if (!m.bus.isRam(pa)) return .not_ram;
        if (m.trace) |t| t.access(.{ .kind = .store, .size = size.bytes() * @as(u8, n), .el = s.el, .pc = va, .insns = s.insns, .to_pc = pa, .to_insns = values[0] });
        if (n == 1) return .{ .stored = m.bus.compareExchange(pa, size, expected[0], values[0]).? };
        if (size == .b32) {
            const old = expected[0] | expected[1] << 32;
            const new = values[0] & 0xffff_ffff | values[1] << 32;
            return .{ .stored = m.bus.compareExchange(pa, .b64, old, new).? };
        }
        // 128 bits: under a lock against the other pairs, each half atomic on its own.
        m.pair_lock.acquire();
        defer m.pair_lock.release();
        if (m.bus.loadAtomic(pa).? != expected[0] or m.bus.loadAtomic(pa + 8).? != expected[1]) return .{ .stored = false };
        _ = m.bus.storeAtomic(pa, values[0]);
        _ = m.bus.storeAtomic(pa + 8, values[1]);
        return .{ .stored = true };
    }

    /// The PA of an atomic access (a store-exclusive, cpu/atomic.zig) at the aligned `va`, which
    /// needs write permission. Through the fast TLB first, as JIT code does (jit/emit.zig
    /// `storeExcl`, `atomic`), so both find the same translation (`fastPa`).
    pub fn atomicPa(m: *Machine, cpu: Vcpu, va: u64, size: ir.Size) DataTranslation {
        const s = cpu.state;
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) == 0) return .{ .ok = va };
        if (fastPa(s, va, size, false, true)) |pa| return .{ .ok = pa };
        return switch (m.translateData(cpu, va, size, .write, false)) {
            .split => unreachable, // aligned
            else => |t| t,
        };
    }

    /// The PA of a data access that the fast TLB answers, looked up exactly as JIT code does
    /// (jit/emit.zig `tlbAddress`): an entry of the VA page's set, of the EL whose permissions
    /// apply, must carry the page of the access's last byte as its read (write) tag
    /// (`FastTlb.lookup`). So
    /// interpreted accesses use the fast TLB the way JIT code does, and fill it only on a miss
    /// (`translateData`): its contents then depend only on the accesses made, not on which of
    /// them JIT code made, and check mode's two machines keep the same fast TLB, stale entries
    /// included (vm/check.zig).
    fn fastPa(s: *State, va: u64, size: ir.Size, unpriv: bool, write: bool) ?u64 {
        if (s.get(.sctlr_el1) & (sysreg.sctlr_m | sysreg.sctlr_a) != sysreg.sctlr_m) return null;
        const el: u1 = if (unpriv) 0 else @intCast(s.el);
        const e = s.fast_tlb.lookup(el, va, va +% (size.bytes() - 1), write) orelse return null;
        return ram_base +% e.addend +% va;
    }

    pub const DataTranslation = union(enum) {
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
        const as: mmu.As = if (unpriv) .el0 else .of(s);
        const n = size.bytes();
        const aligned = va % n == 0;
        if (sctlr & sysreg.sctlr_a != 0 and !aligned) return .{ .fault = .{ .kind = .alignment } };
        const map = switch (m.translate(cpu, va, kind, as)) {
            .ok => |map| map,
            .fault => |f| return .{ .fault = f },
        };
        if (map.device() and !aligned) return .{ .fault = .{ .kind = .alignment } };
        if (va % page_size + n > page_size) {
            const next = switch (m.translate(cpu, va +% (n - 1), kind, as)) {
                .ok => |next| next,
                .fault => |f| return .{ .fault = .{ .kind = f.kind, .level = f.level, .next_page = true } },
            };
            return .{ .split = .{ map.pa, next.pa } };
        }
        // Plain RAM goes to the fast TLB, for the JIT (in the upper half, global pages only).
        const fast = sctlr & (sysreg.sctlr_m | sysreg.sctlr_a) == sysreg.sctlr_m and (map.global or va >> 55 & 1 == 0);
        if (fast and !map.device() and m.bus.isRam(map.pa)) {
            const page = va & ~@as(u64, page_size - 1);
            // (Not with PAN set, which would have been a fault.)
            if (el == 1 and map.user) s.fast_tlb.user[@intCast(va >> 55 & 1)] = true;
            s.fast_tlb.fill(el, va, .{
                .read = if (map.readable) page else FastTlb.invalid,
                .write = if (map.writable) page else FastTlb.invalid,
                .addend = (map.pa - ram_base) -% page,
                .span = ~((@as(u64, 1) << map.shift) - 1),
            });
        }
        return .{ .ok = map.pa | va % page_size };
    }
};

/// A vCPU of a `TestMachine` other than vCPU 0.
pub const TestCpu = struct {
    state: State,
    cache: BlockCache,
    tlb: Tlb,

    pub fn vcpu(c: *TestCpu) Vcpu {
        return .{ .state = &c.state, .cache = &c.cache, .tlb = &c.tlb };
    }
};

/// A machine with its own RAM and one vCPU (or more, `createSmp`), for tests.
pub const TestMachine = struct {
    machine: Machine,
    state: State,
    cache: BlockCache,
    tlb: Tlb,
    jit: ?*Jit = null,
    /// vCPUs 1 and up.
    others: []*TestCpu,
    ram: []u8,
    code_pages: []u8,
    out_buffer: [4096]u8,
    out: std.Io.Writer,
    /// The host time for `runTimed`, in counter ticks.
    now: u64,

    pub fn create(gpa: std.mem.Allocator, ram_size: usize) !*TestMachine {
        return createSmp(gpa, ram_size, 1);
    }

    pub fn createSmp(gpa: std.mem.Allocator, ram_size: usize, n_cpus: u32) !*TestMachine {
        const t = try gpa.create(TestMachine);
        errdefer gpa.destroy(t);
        t.ram = try gpa.alloc(u8, ram_size);
        errdefer gpa.free(t.ram);
        @memset(t.ram, 0);
        t.code_pages = try gpa.alloc(u8, CodeMap.len(ram_size));
        errdefer gpa.free(t.code_pages);
        t.others = try gpa.alloc(*TestCpu, n_cpus - 1);
        errdefer gpa.free(t.others);
        for (t.others, 0..) |*c, i| {
            errdefer for (t.others[0..i]) |o| gpa.destroy(o);
            c.* = try gpa.create(TestCpu);
        }
        t.out = .fixed(&t.out_buffer);
        t.machine.init(t.ram, t.code_pages, &t.out, n_cpus);
        t.state = .{ .pc = ram_base };
        t.machine.attach(&t.state);
        for (t.others, 1..) |c, i| {
            t.machine.resetCpu(c.vcpu(), @intCast(i), 0, 0);
            t.machine.attach(&c.state);
        }
        t.now = 0;
        t.cache.reset();
        t.tlb = .{};
        t.jit = null;
        return t;
    }

    pub fn destroy(t: *TestMachine, gpa: std.mem.Allocator) void {
        for (t.others) |c| gpa.destroy(c);
        gpa.free(t.others);
        gpa.free(t.code_pages);
        gpa.free(t.ram);
        gpa.destroy(t);
    }

    /// Loads a bare ELF and starts over at its entry point.
    pub fn load(t: *TestMachine, image: []const u8) !void {
        t.state = .{ .pc = try t.machine.loadElf(image) };
        t.machine.resetDevices();
        t.machine.resetCpus();
        t.machine.psci = t.machine.n_cpus > 1;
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

    /// Runs every vCPU on a thread of its own, the way the vCPU workers do (interpreter only),
    /// until vCPU 0 stops for another reason than `budget` or `idle` (then the machine halts),
    /// or has run `max_insns`. Returns vCPU 0's stop and the instructions of all vCPUs.
    pub fn runThreads(t: *TestMachine, max_insns: u64) !struct { Stop, u64 } {
        const Worker = struct {
            fn run(tm: *TestMachine, cpu: Vcpu, limit: u64, stop: *Stop) void {
                var now: u64 = 0;
                while (true) {
                    const s = tm.machine.enter(cpu, now) orelse tm.machine.run(cpu, 10_000);
                    tm.machine.leave(cpu);
                    now += timer.frequency / 10_000;
                    switch (s) {
                        .budget => {},
                        .idle => std.Thread.yield() catch {},
                        else => {
                            stop.* = s;
                            break;
                        },
                    }
                    if (cpuIndexOf(cpu.state) == 0 and cpu.state.insns >= limit) {
                        stop.* = .budget;
                        break;
                    }
                }
                if (cpuIndexOf(cpu.state) == 0) tm.machine.halt(.poweroff);
            }
        };
        var stops: [smp.max_cpus]Stop = @splat(.budget);
        var threads: [smp.max_cpus]std.Thread = undefined;
        const n = 1 + t.others.len;
        for (0..n) |i| {
            const cpu = if (i == 0) t.vcpu() else t.others[i - 1].vcpu();
            threads[i] = try std.Thread.spawn(.{}, Worker.run, .{ t, cpu, max_insns, &stops[i] });
        }
        for (threads[0..n]) |th| th.join();
        var insns = t.state.insns;
        for (t.others) |c| insns += c.state.insns;
        return .{ stops[0], insns };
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

test "simd.elf passes" {
    const t = try runBare(@embedFile("simd.elf"));
    defer t.destroy(std.testing.allocator);
    const out = t.out.buffered();
    if (!std.mem.startsWith(u8, out, "simd ok ")) std.debug.print("{s}", .{out});
    try std.testing.expect(std.mem.startsWith(u8, out, "simd ok "));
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

test "cross.elf: an access into the next page uses each page's translation" {
    const t = try runBare(@embedFile("cross.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("cross ok\n", t.out.buffered());
}

test "pan.elf: with PAN set, EL1 gets faults on EL0's pages" {
    const t = try runBare(@embedFile("pan.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("pan ok\n", t.out.buffered());
}

test "phys.elf runs the right code after ASID switches and remappings" {
    const t = try runBare(@embedFile("phys.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("phys ok\n", t.out.buffered());
}

test "chain.elf runs the right code across regions, rewrites, remappings and ASID switches" {
    const t = try TestMachine.create(std.testing.allocator, 1 << 20);
    defer t.destroy(std.testing.allocator);
    try t.load(@embedFile("chain.elf"));
    const stop, _ = t.runTimed(10_000, 100_000_000);
    try std.testing.expectEqual(Stop.self_loop, stop);
    try std.testing.expectEqualStrings("chain ok\n", t.out.buffered());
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

test "uart.elf receives a line through the PL011's RX interrupt" {
    const t = try TestMachine.create(std.testing.allocator, 1 << 20);
    defer t.destroy(std.testing.allocator);
    try t.load(@embedFile("uart.elf"));
    // It asks for the line and waits for it in WFI.
    try std.testing.expectEqual(Stop.idle, t.run(10_000_000));
    try std.testing.expectEqualStrings("uart ready\n", t.out.buffered());
    try std.testing.expectEqual(6, t.machine.uartInput("hello\n"));
    const stop, _ = t.runTimed(10_000, 100_000_000);
    try std.testing.expectEqual(Stop.self_loop, stop);
    try std.testing.expectEqualStrings("uart ready\nuart got hello\nuart ok\n", t.out.buffered());
}

/// Runs a bare SMP program on `n_cpus` vCPUs, one thread each, with X0 = `x0`.
fn runSmp(image: []const u8, n_cpus: u32, x0: u64) !*TestMachine {
    const t = try TestMachine.createSmp(std.testing.allocator, 1 << 20, n_cpus);
    errdefer t.destroy(std.testing.allocator);
    try t.load(image);
    t.state.regs[0] = x0;
    const stop, _ = try t.runThreads(2_000_000_000);
    try std.testing.expectEqual(Stop.self_loop, stop);
    return t;
}

test "spin.elf: atomics and a ticket lock on 1, 2 and 4 vCPUs" {
    for ([_]u32{ 1, 2, 4 }) |n| {
        const t = try runSmp(@embedFile("spin.elf"), n, 20);
        defer t.destroy(std.testing.allocator);
        try std.testing.expectEqualStrings("spin ok\n", t.out.buffered());
    }
}

test "lse.elf: the LSE atomics and CRC32, alone and on 1, 2 and 4 vCPUs" {
    for ([_]u32{ 1, 2, 4 }) |n| {
        const t = try runSmp(@embedFile("lse.elf"), n, 3);
        defer t.destroy(std.testing.allocator);
        try std.testing.expectEqualStrings("lse ok\n", t.out.buffered());
    }
}

test "wrap.elf: what follows the last instruction of the address space is address 0" {
    for ([_]u32{ 1, 2 }) |n| {
        const t = try runSmp(@embedFile("wrap.elf"), n, 0);
        defer t.destroy(std.testing.allocator);
        try std.testing.expectEqualStrings("wrap ok\n", t.out.buffered());
    }
}

test "armv84.elf: RDM, DotProd, FlagM, LRCPC2 and DC CVAP against a model, on 1 and 2 vCPUs" {
    for ([_]u32{ 1, 2 }) |n| {
        const t = try runSmp(@embedFile("armv84.elf"), n, 0);
        defer t.destroy(std.testing.allocator);
        try std.testing.expectEqualStrings("armv84 ok\n", t.out.buffered());
    }
}

test "fp16.elf: half precision, FMLAL, FCMLA and FJCVTZS against a model" {
    const t = try runBare(@embedFile("fp16.elf"));
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("fp16 ok\n", t.out.buffered());
}

test "ipi.elf: PSCI, SGIs, code and TLB invalidation across vCPUs" {
    for ([_]u32{ 1, 4 }) |n| {
        const t = try runSmp(@embedFile("ipi.elf"), n, 0);
        defer t.destroy(std.testing.allocator);
        try std.testing.expectEqualStrings("ipi ok\n", t.out.buffered());
    }
}

test "chain.elf: a loop on vCPU 1 leaves for an SGI" {
    const t = try runSmp(@embedFile("chain.elf"), 2, 0);
    defer t.destroy(std.testing.allocator);
    try std.testing.expectEqualStrings("chain ok\n", t.out.buffered());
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

/// Sets up `t` to spin on `b .` at the start of RAM with the IRQ vectors (VBAR_EL1 + 0x280,
/// current EL with SP_ELx) on a `b .` too, PSTATE.DAIF = `daif`, and the virtual timer's PPI
/// enabled at the GIC, armed to fire `ticks` ticks from now unless null.
pub fn setUpSpin(t: *TestMachine, daif: u64, ticks: ?u64) void {
    const b_self = 0x14000000;
    @memset(t.ram[0..0x1000], 0);
    std.mem.writeInt(u32, t.ram[0..4], b_self, .little);
    std.mem.writeInt(u32, t.ram[0xa80..][0..4], b_self, .little);
    t.state = .{ .pc = ram_base };
    t.state.set(.vbar_el1, ram_base + 0x800);
    t.state.set(.daif, daif);
    t.cache.reset();
    const g = &t.machine.gic;
    g.distWrite(0, 0x000, .b32, 1);
    g.distWrite(0, 0x100, .b32, 1 << timer.ppi_virt);
    g.cpuWrite(0, 0x00, .b32, 1);
    g.cpuWrite(0, 0x04, .b32, 0xff);
    if (ticks) |d| {
        t.state.timer.ctl[@intFromEnum(timer.Which.virt)] = timer.ctl_enable;
        t.state.timer.cval[@intFromEnum(timer.Which.virt)] = timer.count(&t.state) + d;
    }
    t.machine.updateTimers(t.vcpu());
}

test "check mode's counter doesn't skip to an RTC alarm near its end" {
    const t = try TestMachine.create(std.testing.allocator, 1 << 16);
    defer t.destroy(std.testing.allocator);
    t.machine.virtual_time = true;
    const d = t.machine.rtc.device(0);
    // The alarm 5 seconds ahead: before `never` the counter goes there, past it it stays.
    for ([_]u64{ timer.never - 6 * timer.frequency, timer.never - 4 * timer.frequency }, [_]bool{ true, false }) |start, skips| {
        t.state.timer.base = start;
        d.write(d.ctx, 0, 0x004, .b32, d.read(d.ctx, 0, 0x000, .b32) + 5);
        try std.testing.expectEqual(skips, t.machine.idleTicks(t.vcpu()) != null);
        timer.markIdle(&t.state);
        t.machine.syncTime(t.vcpu(), 0);
        const moved = timer.count(&t.state) - start;
        try std.testing.expect(if (skips) moved > 4 * timer.frequency and moved <= 5 * timer.frequency else moved == 0);
    }
}

test "b . with IRQs unmasked waits for the next interrupt like WFI; masked, or with nothing to wait for, it ends" {
    const t = try TestMachine.create(std.testing.allocator, 1 << 16);
    defer t.destroy(std.testing.allocator);

    // IRQs masked (a halted kernel): the end, timer or not.
    setUpSpin(t, daif_i, 1000);
    try std.testing.expectEqual(Stop.self_loop, t.run(1_000_000));
    try std.testing.expectEqual(1, t.state.insns);
    try std.testing.expectEqual(ram_base, t.state.pc);

    // IRQs unmasked, no timer armed (a bare program that is done): the end too.
    setUpSpin(t, 0, null);
    try std.testing.expectEqual(Stop.self_loop, t.run(1_000_000));
    try std.testing.expectEqual(1, t.state.insns);

    // IRQs unmasked with the timer armed (a user program's `for (;;);`): it waits, one
    // instruction per look, without the budget running out, and the timer's interrupt ends
    // the wait: the vCPU takes it at the `b .` (and stops on the vector's own, masked, `b .`).
    setUpSpin(t, 0, 1000);
    try std.testing.expectEqual(Stop.idle, t.run(1_000_000));
    try std.testing.expectEqual(1, t.state.insns);
    try std.testing.expectEqual(ram_base, t.state.pc);
    try std.testing.expectEqual(1, t.state.timer.idled);
    const stop, const idles = t.runTimed(10_000, 1_000_000);
    try std.testing.expectEqual(Stop.self_loop, stop);
    try std.testing.expect(idles >= 1);
    try std.testing.expectEqual(ram_base + 0xa80, t.state.pc);
    try std.testing.expectEqual(ram_base, t.state.get(.elr_el1));
    try std.testing.expect(t.state.insns <= 2 + idles);

    // An interrupt that is pending when the `b .` has run: no stop, the next step takes it.
    setUpSpin(t, 0, 1000);
    t.state.timer.cval[@intFromEnum(timer.Which.virt)] = 0;
    try std.testing.expectEqual(null, t.machine.selfLoop(t.vcpu()));
    try std.testing.expectEqual(Stop.self_loop, t.run(1_000_000));
    try std.testing.expectEqual(ram_base + 0xa80, t.state.pc);
    try std.testing.expectEqual(ram_base, t.state.get(.elr_el1));

    // With `exact` (check mode), the single instructions decide the same.
    t.machine.exact = true;
    setUpSpin(t, 0, 1000);
    try std.testing.expectEqual(Stop.idle, t.machine.single(t.vcpu()).?);
    setUpSpin(t, daif_i, 1000);
    try std.testing.expectEqual(Stop.self_loop, t.machine.single(t.vcpu()).?);
}

test "exact: runs stop exactly at the budget, and blocks before device accesses" {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    t.machine.exact = true;
    // 0: add x0, x0, #1; str w1, [x2]; add x3, x3, #1; b 0
    for ([_]u32{ 0x91000400, 0xb9000041, 0x91000463, 0x17fffffd }, 0..) |insn, i| {
        std.mem.writeInt(u32, t.ram[4 * i ..][0..4], insn, .little);
    }
    t.state.regs[1] = 'x';
    t.state.regs[2] = pl011_base;
    // The block stops before the store to the PL011, which runs on its own: the budget of 2 ends
    // right after it, not at the end of the block.
    try std.testing.expectEqual(Stop.budget, t.run(2));
    try std.testing.expectEqual(2, t.state.insns);
    try std.testing.expectEqual(ram_base + 8, t.state.pc);
    try std.testing.expectEqual(0, t.state.regs[3]);
    try std.testing.expectEqualStrings("x", t.out.buffered());
    // A budget that ends inside a block: exactly there.
    try std.testing.expectEqual(Stop.budget, t.run(7));
    try std.testing.expectEqual(9, t.state.insns);
    try std.testing.expectEqual(ram_base + 4, t.state.pc);
    try std.testing.expectEqual(3, t.state.regs[0]);
    try std.testing.expectEqualStrings("xx", t.out.buffered());

    // Without it, whole blocks.
    t.machine.exact = false;
    t.cache.reset();
    t.state = .{ .pc = ram_base };
    t.state.regs[2] = pl011_base;
    try std.testing.expectEqual(Stop.budget, t.run(2));
    try std.testing.expectEqual(4, t.state.insns);
}

test "interpreted blocks go on to their successors in the jump cache slots they had" {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    // 0: add x0, x0, #1; b 8; 8: add x1, x1, #1; b 0
    for ([_]u32{ 0x91000400, 0x14000001, 0x91000421, 0x17fffffd }, 0..) |insn, i| {
        std.mem.writeInt(u32, t.ram[4 * i ..][0..4], insn, .little);
    }
    t.cache.counters = .{};
    try std.testing.expectEqual(Stop.budget, t.run(1000));
    try std.testing.expectEqual(1000, t.state.insns);
    try std.testing.expectEqual(250, t.state.regs[0]);
    try std.testing.expectEqual(250, t.state.regs[1]);
    // Each block was looked up once; then each knows the other as its successor.
    try std.testing.expectEqual(2, t.cache.counters.jump_misses);
    const ctx: u16 = @bitCast(decode.Context.of(&t.state));
    const a = t.cache.lookup(ram_base, ctx).?;
    const b = t.cache.lookup(ram_base + 8, ctx).?;
    try std.testing.expectEqual(b, t.cache.findJumpIn(a.successor[0], ram_base + 8, ctx, 0).?.entry);
    try std.testing.expectEqual(a, t.cache.findJumpIn(b.successor[0], ram_base, ctx, 0).?.entry);

    // After TLB maintenance they are looked up again.
    t.machine.flush(t.vcpu(), .all);
    try std.testing.expectEqual(Stop.budget, t.run(1000));
    try std.testing.expectEqual(500, t.state.regs[0]);
    try std.testing.expectEqual(4, t.cache.counters.jump_misses);

    // A deliverable interrupt is taken before the next block (the vector, at VBAR_EL1 +
    // 0x280, is `b .`).
    std.mem.writeInt(u32, t.ram[0x680..][0..4], 0x14000000, .little);
    t.state.set(.vbar_el1, ram_base + 0x400);
    t.state.set(.daif, 0);
    @atomicStore(u32, &t.state.irq, 1, .monotonic);
    try std.testing.expectEqual(Stop.self_loop, t.run(1000));
    try std.testing.expectEqual(ram_base, t.state.get(.elr_el1));
    try std.testing.expectEqual(500, t.state.regs[0]);
    try std.testing.expectEqual(ram_base + 0x680, t.state.pc);
}

test "a conditional branch's successors have a slot each way" {
    const t = try TestMachine.create(std.testing.allocator, 4096);
    defer t.destroy(std.testing.allocator);
    // 0: add x0, x0, #1; tbz x0, #0, 12; 8: b 0; 12: b 0
    for ([_]u32{ 0x91000400, 0x36000040, 0x17fffffe, 0x17fffffd }, 0..) |insn, i| {
        std.mem.writeInt(u32, t.ram[4 * i ..][0..4], insn, .little);
    }
    try std.testing.expectEqual(Stop.budget, t.run(300));
    try std.testing.expectEqual(100, t.state.regs[0]);
    // The first block goes both ways, in turn, and finds each successor in its own slot.
    const ctx: u16 = @bitCast(decode.Context.of(&t.state));
    const a = t.cache.lookup(ram_base, ctx).?;
    const b = t.cache.lookup(ram_base + 8, ctx).?;
    const c = t.cache.lookup(ram_base + 12, ctx).?;
    const found = [2]?BlockCache.Found{
        t.cache.findJumpIn(a.successor[0], ram_base + 8, ctx, 0) orelse t.cache.findJumpIn(a.successor[0], ram_base + 12, ctx, 0),
        t.cache.findJumpIn(a.successor[1], ram_base + 8, ctx, 0) orelse t.cache.findJumpIn(a.successor[1], ram_base + 12, ctx, 0),
    };
    try std.testing.expect(found[0] != null and found[1] != null);
    try std.testing.expect(found[0].?.entry != found[1].?.entry);
    for (found) |f| try std.testing.expect(f.?.entry == b or f.?.entry == c);
}
test "no vCPU reads the counter lower than another has read it" {
    const gpa = std.testing.allocator;
    const t = try TestMachine.createSmp(gpa, 1 << 20, 2);
    defer t.destroy(gpa);
    const a = t.vcpu();
    const b = t.others[0].vcpu();
    timer.sync(a.state, 1000);
    timer.sync(b.state, 1000);
    // vCPU 0 runs ahead of its sync (extrapolated: 0.625 ticks per instruction at first).
    a.state.insns += 1600;
    t.machine.readCounter(a);
    try std.testing.expectEqual(2000, timer.count(a.state));
    try std.testing.expectEqual(1000, timer.count(b.state));
    // vCPU 1 reads after it: not lower, and its counter goes on from there.
    t.machine.readCounter(b);
    try std.testing.expectEqual(2000, timer.count(b.state));
    b.state.insns += 160;
    try std.testing.expectEqual(2100, timer.count(b.state));
    // vCPU 0 is behind now: it moves up too.
    t.machine.readCounter(b);
    t.machine.readCounter(a);
    try std.testing.expectEqual(2100, timer.count(a.state));
}

test "with SMP, the host holding workers up doesn't move the counter ahead of its clock" {
    // 4 vCPUs at 100 MIPS (0.625 ticks per instruction), at once, in slices of 100_000
    // instructions that read the counter halfway. The host holds each worker up for 16 ms every
    // 10th slice, each at another time. The events go in the order of the host's clock.
    const gpa = std.testing.allocator;
    const t = try TestMachine.createSmp(gpa, 1 << 20, 4);
    defer t.destroy(gpa);
    const cpus = [4]Vcpu{ t.vcpu(), t.others[0].vcpu(), t.others[1].vcpu(), t.others[2].vcpu() };
    var at: [4]u64 = .{ 0, 15_625, 31_250, 46_875 }; // host time of each vCPU's next event
    var halfway: [4]bool = @splat(false);
    var slices: [4]u64 = @splat(0);
    var last: u64 = 0;
    var now: u64 = 0;
    while (now < 10 * timer.frequency) {
        const i = std.mem.indexOfMin(u64, &at);
        now = at[i];
        const s = cpus[i].state;
        if (halfway[i]) {
            // No vCPU reads the counter lower than any read it before.
            t.machine.readCounter(cpus[i]);
            try std.testing.expect(timer.count(s) >= last);
            last = timer.count(s);
            slices[i] += 1;
            at[i] += if (slices[i] % 10 == i) 31_250 + 1_000_000 else 31_250;
        } else {
            t.machine.syncTime(cpus[i], now);
            at[i] += 31_250;
        }
        s.insns += 50_000;
        halfway[i] = !halfway[i];
    }
    // Within 0.1% of the host's clock (it would be far ahead if the stalls added up).
    try std.testing.expect(last <= now + now / 1000);
}

test "TLB broadcasts: a vCPU with a global lower half translation, from AT too, is waited for under any ASID" {
    const gpa = std.testing.allocator;
    const t = try TestMachine.createSmp(gpa, 1 << 20, 2);
    defer t.destroy(gpa);
    const b = t.others[0].vcpu();
    // Tables in RAM: VA 0x40_0000 (L0 0, L1 0, L2 2, L3 0) is a global page at PA `old`.
    const put = struct {
        fn f(tm: *TestMachine, pa: u64, desc: u64) void {
            std.mem.writeInt(u64, tm.ram[@intCast(pa - ram_base)..][0..8], desc, .little);
        }
    }.f;
    const l0 = ram_base + 0x1_0000;
    const l1 = l0 + 0x1000;
    const l2 = l0 + 0x2000;
    const l3 = l0 + 0x3000;
    const l3_new = l0 + 0x4000;
    const old = ram_base + 0x8_0000;
    const new = ram_base + 0x9_0000;
    const page = 3 | 1 << 10 | 1 << 2; // valid, page, AF, MAIR index 1; global
    put(t, l0, l1 | 3);
    put(t, l1, l2 | 3);
    put(t, l2 + 8 * 2, l3 | 3);
    put(t, l3, old | page);
    put(t, l3_new, new | page);
    const va: u64 = 0x40_0000;
    const s = b.state;
    s.set(.mair_el1, 0xff00);
    s.set(.tcr_el1, 16 | 16 << 16 | 2 << 30);
    s.set(.ttbr0_el1, l0 | 5 << 48);
    s.set(.sctlr_el1, sysreg.sctlr_res1 | sysreg.sctlr_m);
    const mb = &t.machine.cpus[1];
    @atomicStore(u32, &mb.running, 1, .seq_cst);
    t.machine.publishSpace(b);
    const other: block_cache.Translations = .{ .va = .{ .va = va, .asid = 7 } };
    try std.testing.expect(!mb.mustWait(other));

    // AT caches the translation, so vCPU 1 must be waited for by TLBI by VA with another ASID.
    try std.testing.expectEqual(old, t.machine.translateAt(b, va, false, .el1) & 0xffff_ffff_f000);
    try std.testing.expect(b.cache.low_global);
    try std.testing.expect(mb.mustWait(other));
    try std.testing.expect(!mb.mustWait(.{ .asid = 7 }));

    // The table moves (the old one stays in RAM, so the cached entry still matches it): after
    // the TLBI reaches vCPU 1, AT sees the new page.
    put(t, l2 + 8 * 2, l3_new | 3);
    try std.testing.expectEqual(old, t.machine.translateAt(b, va, false, .el1) & 0xffff_ffff_f000);
    _ = mb.postFlush(other);
    t.machine.catchUp(b);
    try std.testing.expectEqual(new, t.machine.translateAt(b, va, false, .el1) & 0xffff_ffff_f000);

    // TLBI of everything drops it all: not waited for again until it translates one again.
    t.machine.flush(b, .all);
    try std.testing.expect(!b.cache.low_global);
    try std.testing.expect(!mb.mustWait(other));
}
