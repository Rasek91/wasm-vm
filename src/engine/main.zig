//! The JS bridge: wasm exports that let the vCPU workers set up the machine on the shared memory,
//! load a bare ELF or boot a Linux kernel, run their vCPU in budget slices on the host's clock
//! and drain the PL011 output, and the one import the JIT needs (`jit_compile`, web/jit.js).
//! JIT code imports `vm_simd` back.
//!
//! Every vCPU runs on a worker of its own, each with its own instance of this module on the one
//! shared memory. Statics are therefore shared by all instances: per-vCPU things are indexed by
//! the vCPU (`cpu`), which every per-vCPU export takes. Worker 0 sets the machine up
//! (`vm_init`, `vm_load_elf` or `vm_boot`); the other workers then move their shadow stack
//! (`vm_set_stack`) before anything else.
//!
//! The interface is 32-bit on purpose (u32 page numbers, offsets and lengths), so the same JS
//! drives the wasm32 and the wasm64 build. Only the u64 counters (`vm_pc`, `vm_insns`,
//! `vm_stat`, `vm_uart_at`) are i64 results, which JS sees as a BigInt in both builds, and
//! times are f64 milliseconds.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const machine = @import("vm/machine.zig");
const Check = @import("vm/check.zig").Check;
const state = @import("cpu/state.zig");
const smp = @import("cpu/smp.zig");
const elf = @import("boot/elf.zig");
const image = @import("boot/image.zig");
const dtb = @import("vm/dtb.zig");
const timer = @import("dev/timer.zig");
const BlockCache = @import("ir/block_cache.zig").BlockCache;
const Jit = @import("jit/module.zig").Jit;
const Tlb = @import("cpu/tlb.zig").Tlb;
const exception = @import("cpu/exception.zig");
const simd = @import("cpu/a64/simd.zig");
const Pl011 = @import("dev/pl011.zig").Pl011;
const blk = @import("dev/virtio/blk.zig");
const scsi = @import("dev/virtio/scsi.zig");
const virtio_net = @import("dev/virtio/net.zig");
const gpu = @import("dev/virtio/gpu.zig");
const virgl = @import("dev/virtio/virgl.zig");
const input = @import("dev/virtio/input.zig");
const console = @import("dev/virtio/console.zig");
const sound = @import("dev/virtio/sound.zig");
const p9 = @import("dev/virtio/p9.zig");
const nat = @import("net/nat.zig");
const loader = @import("boot/loader.zig");
const boot_disk = @import("boot/disk.zig");
const snap = @import("vm/snapshot.zig");
const InOrder = @import("vm/inorder.zig").InOrder;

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
    /// The guest RAM pages overlap the engine's own data, lie outside the memory, or leave too
    /// little room for the vCPUs below them.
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
    /// Check mode runs one vCPU only.
    check_smp,
    /// 1 to `smp.max_cpus` vCPUs.
    bad_cpus,
    /// `vm_load_disk`: chunks of the disk are missing; the host fetches them, then calls again.
    disk_pending,
    /// `vm_load_disk` found nothing to boot (`vm_loader_text` says why).
    disk_boot_failed,
    /// `vm_load_disk` without that disk.
    no_disk,
    /// `vm_net_attach`, `vm_p9_attach`, `vm_gpu_attach`, `vm_input_attach`: there is such a device
    /// already (or as many as there may be), or no virtio-mmio slot is left.
    no_slot,
    /// `vm_gpu_attach`, `vm_gpu_resize`: a display mode out of range; `vm_input_attach`: no such
    /// kind of input device.
    bad_device,
    /// `vm_snapshot_save` in check mode: the reference interpreter's registers or RAM differ from
    /// the vCPU's (`vm_snapshot_text` says where).
    snapshot_diverged,
    /// `vm_snapshot_save`: the shared directory's host is carrying out a request (save once it's
    /// done).
    snapshot_busy,
    /// `vm_snapshot_save`: the state doesn't fit the snapshot buffer.
    snapshot_too_large,
    /// `vm_snapshot_load`: not a snapshot, or a damaged one.
    snapshot_corrupt,
    /// `vm_snapshot_load`: a snapshot of another machine or image, or in another format or layout
    /// (`vm_snapshot_text` says what differs).
    snapshot_mismatch,
    /// `vm_snapshot_save`: the machine has a 3D display, whose renderer's state (in the page's
    /// WebGL context) a snapshot can't keep.
    snapshot_unsupported,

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

const uart_capacity = 64 << 10;
/// The disk number of the first CD drive's medium (web/vm.js FIRST_DRIVE).
pub const first_drive = 16;

comptime {
    std.debug.assert(first_drive >= machine.max_disks);
}

/// One vCPU and what only its worker touches: its state, block cache, TLB and JIT, and the
/// PL011 output it took last.
pub const Cpu = struct {
    slot: state.Slot align(state.stride),
    cache: BlockCache,
    tlb: Tlb,
    jit: Jit,
    jit_on: bool,
    uart: [uart_capacity]u8,
    /// Where `uart` starts in the whole PL011 output (vCPUs drain it in turns).
    uart_at: u64,

    pub fn vcpu(c: *Cpu) machine.Vcpu {
        return .{ .state = &c.slot.state, .cache = &c.cache, .tlb = &c.tlb, .jit = if (c.jit_on) &c.jit else null };
    }
};

/// Everything JS drives: the machine, its vCPUs and the PL011 output not yet drained.
pub const Vm = struct {
    machine: machine.Machine,
    cpus: [smp.max_cpus]*Cpu,
    n_cpus: u32,
    /// Check mode's reference interpreter, if on (one vCPU only).
    check: ?*Check,
    uart_buffer: [uart_capacity]u8,
    uart_out: std.Io.Writer,
    /// PL011 bytes drained so far.
    uart_taken: u64,
    /// The kernel loaded by `loadKernel`, and the initrd (RAM offsets).
    kernel: ?image.Kernel,
    initrd: ?[2]usize,
    /// Whether the RAM is still as `init` got it, zeros: nothing unpacked, loaded, restored or
    /// run on it since (staged kernel files aside). `loadKernel` zeroes less then.
    ram_fresh: bool,
    dtb_builder: dtb.Builder,
    /// The network behind the network card, if it has one (`attachNet`).
    net: ?*NetHost,
    /// The 9P server behind the shared directory, if it has one (`attachShare`).
    share: ?*ShareHost,
    /// The display's pool and what the page reads of it, if it has one (`attachGpu`).
    gpu: ?*GpuHost,
    /// The display's 3D side, if it has one (`vm_gpu_virgl`).
    virgl: ?*VirglHost,
    /// Check mode: each disk's requests the host took, completed in that order (vm/inorder.zig).
    /// Twice the queue: requests of the driver from before a reset of the device can still be out.
    /// The CD drives' after the disks' (`orderOf`).
    disk_order: [machine.max_disks + scsi.max_drives]InOrder(2 * blk.queue_max),

    /// Sets up the machine on `ram` in place (`vm` must not move afterwards) with one vCPU per
    /// entry of `cpus`, with the JIT and check mode off. `ram` must be zeros (a new wasm memory
    /// is). `code_pages` needs `machine.CodeMap.len(ram.len)` bytes.
    pub fn init(vm: *Vm, ram: []u8, code_pages: []u8, cpus: []const *Cpu) void {
        vm.uart_out = .fixed(&vm.uart_buffer);
        vm.uart_taken = 0;
        vm.n_cpus = @intCast(cpus.len);
        vm.machine.init(ram, code_pages, &vm.uart_out, vm.n_cpus);
        for (cpus, 0..) |c, i| {
            vm.cpus[i] = c;
            c.jit_on = false;
            c.uart_at = 0;
            vm.machine.resetCpu(c.vcpu(), @intCast(i), 0, 0);
            vm.machine.attach(&c.slot.state);
        }
        vm.check = null;
        vm.kernel = null;
        vm.initrd = null;
        vm.ram_fresh = true;
        vm.net = null;
        vm.share = null;
        vm.gpu = null;
        vm.virgl = null;
        vm.disk_order = @splat(.{});
        vm.reset(machine.ram_base, 0);
    }

    /// Resets every vCPU, the code map, the devices and the counters; vCPU 0 starts at `pc`
    /// with X0 = `x0`, the others are off.
    fn reset(vm: *Vm, pc: u64, x0: u64) void {
        for (vm.cpus[0..vm.n_cpus], 0..) |c, i| {
            vm.machine.resetCpu(c.vcpu(), @intCast(i), if (i == 0) pc else 0, if (i == 0) x0 else 0);
            c.jit.stats = .{};
            c.cache.counters = .{};
        }
        vm.machine.resetCpus();
        vm.machine.resetDevices();
        for (&vm.disk_order) |*o| o.clear();
        @memset(vm.machine.code.pages, 0);
        if (vm.check) |c| c.reset(&vm.machine, &vm.cpus[0].slot.state);
    }

    /// Copies a bare ELF into RAM and resets vCPU 0 to its entry point. HVC is PSCI only with
    /// more than one vCPU (to start the others), else UNDEFINED.
    pub fn loadElf(vm: *Vm, file: []const u8) elf.Error!void {
        vm.machine.psci = vm.n_cpus > 1;
        vm.ram_fresh = false;
        vm.reset(try vm.machine.loadElf(file), 0);
    }

    /// Unpacks the kernel file the host staged at RAM offset `at` (`image.stageOffset`). On fresh
    /// RAM it zeroes only the kernel's BSS and the staging area, so the pages in between stay
    /// untouched (not resident) until the guest uses them; else all of it.
    pub fn loadKernel(vm: *Vm, at: usize, len: usize) image.Error!void {
        vm.kernel = null;
        vm.initrd = null;
        const fresh = vm.ram_fresh;
        vm.ram_fresh = false;
        vm.kernel = try image.load(vm.machine.bus.ram, at, len, fresh);
    }

    pub const LoadError = loader.Error || image.Error;

    /// The direct loader (boot/loader.zig): finds the boot entry `selector` picks on disk `d`,
    /// reads its kernel into RAM and unpacks it, and reads its initrds after it (one after the
    /// other, 4-byte aligned, as one initrd). On success `text` gets the entry's command line,
    /// a newline and what was found where; on a failure other than `error.Missing`, why.
    pub fn loadDisk(vm: *Vm, gpa: std.mem.Allocator, d: *boot_disk.Disk, selector: []const u8, text: *std.Io.Writer) LoadError!void {
        vm.kernel = null;
        vm.initrd = null;
        const p = try loader.plan(gpa, d, selector, text);
        const ram = vm.machine.bus.ram;
        const kernel_size: usize = @intCast(@min(p.kernel.size(), ram.len));
        const at = image.stageOffset(ram.len, kernel_size) orelse return error.TooLarge;
        try p.kernel.read(ram[at..][0..kernel_size]);
        // Ask for the initrds now too: one round of fetches for all of it. The kernel is unpacked
        // once everything is there, so only once, onto fresh RAM (`loadKernel`).
        for (p.initrds) |i| try i.read(null);
        if (d.missed) return error.Missing;
        try vm.loadKernel(at, kernel_size);
        const start = image.initrdOffset(vm.kernel.?);
        var end = start;
        for (p.initrds) |i| {
            end = std.mem.alignForward(usize, end, 4);
            const n: usize = @intCast(i.size());
            if (n > ram.len - end) return error.TooLarge;
            try i.read(ram[end..][0..n]);
            end += n;
        }
        if (d.missed) return error.Missing;
        if (p.initrds.len > 0) vm.initrd = .{ start, end };
        text.print("{s}\n{f}", .{ p.cmdline, p }) catch {};
    }

    /// Generates the device tree (with the fetch network's CA `fetch_ca`, PEM, if not empty) and
    /// resets vCPU 0 to the kernel's entry, with PSCI on.
    pub fn boot(vm: *Vm, cmdline: []const u8, seed: []const u8, fetch_ca: []const u8) (dtb.Error || error{NoKernel})!void {
        const kernel = vm.kernel orelse return error.NoKernel;
        const ram = vm.machine.bus.ram;
        const initrd: ?[2]u64 = if (vm.initrd) |r| .{ machine.ram_base + r[0], machine.ram_base + r[1] } else null;
        _ = try dtb.generate(&vm.dtb_builder, .{
            .ram_size = ram.len,
            .n_cpus = vm.machine.n_cpus,
            .bootargs = cmdline,
            .initrd = initrd,
            .seed = seed,
            .fetch_ca = fetch_ca,
            .virtio_slots = vm.machine.virtioSlots(),
        }, ram[0..image.dtb_max]);
        vm.machine.psci = true;
        vm.ram_fresh = false;
        // The VM generation ID from the seed: check mode's is the same every run.
        var id: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(seed, &id, .{});
        vm.machine.vmgenid.id = id[0..16].*;
        vm.reset(machine.ram_base + kernel.entry, machine.ram_base);
    }

    /// A new VM generation ID (dev/vmgenid.zig), after a resume: the guest's kernel reseeds its
    /// RNG from it, so machines resumed from one snapshot differ.
    pub fn renewGeneration(vm: *Vm, id: [16]u8) void {
        vm.machine.bus.lock.acquire();
        defer vm.machine.bus.lock.release();
        vm.machine.vmgenid.renew(id);
    }

    pub fn vcpu(vm: *Vm, cpu: u32) machine.Vcpu {
        return vm.cpus[cpu].vcpu();
    }

    pub fn cpuState(vm: *Vm, cpu: u32) *state.State {
        return &vm.cpus[cpu].slot.state;
    }

    /// Runs vCPU `cpu` for about `budget` instructions, with its counter synced to the host
    /// time `now` (in counter ticks) first. On its worker only. In check mode it doesn't start
    /// while the host owes the guest a reply (`host`, before the clock moves: vm/inorder.zig).
    pub fn run(vm: *Vm, cpu: u32, budget: u64, now: u64) machine.Stop {
        if (vm.check != null and vm.hostOwes()) return .host;
        const v = vm.vcpu(cpu);
        defer vm.machine.leave(v);
        if (vm.machine.enter(v, now)) |stop| return stop;
        if (vm.check) |c| {
            c.syncTime(now);
            return c.run(&vm.machine, v, budget);
        }
        return vm.machine.run(v, budget);
    }

    /// Queues terminal input for the PL011 (on both machines in check mode, so they stay in
    /// step); returns how many bytes it took.
    pub fn uartInput(vm: *Vm, bytes: []const u8) usize {
        const n = vm.machine.uartInput(bytes);
        if (vm.check) |c| std.debug.assert(c.machine.uartInput(bytes[0..n]) == n);
        return n;
    }

    /// Attaches another disk of `sectors` sectors (before `boot`; on both machines in check
    /// mode) and returns its index, or null if there are `machine.max_disks` already.
    pub fn attachDisk(vm: *Vm, sectors: u64, read_only: bool) ?u32 {
        const index = vm.machine.attachDisk(sectors, read_only) orelse return null;
        if (vm.check) |c| {
            std.debug.assert(c.machine.attachDisk(sectors, read_only) == index);
            c.machine.blks[index].mirror = true;
        }
        return index;
    }

    /// Gives disk `disk` its serial number (`Blk.setSerial`).
    pub fn setDiskSerial(vm: *Vm, disk: u32, serial: []const u8) void {
        vm.machine.blks[disk].setSerial(serial);
        if (vm.check) |c| c.machine.blks[disk].setSerial(serial);
    }

    /// Check mode: whether the host owes the guest a reply to a request from before this
    /// point: a disk request waiting to be taken or not completed yet, or a request to the shared
    /// directory waiting or being worked on. The worker takes them after every slice and
    /// answers them before the next one, so each reply lands at a fixed instruction count.
    pub fn hostOwes(vm: *Vm) bool {
        const m = &vm.machine;
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        for (m.blks[0..m.n_disks], vm.disk_order[0..m.n_disks]) |*b, *o| {
            if (b.waiting() > 0 or o.owed() > 0) return true;
        }
        if (m.has_scsi) for (vm.disk_order[machine.max_disks..][0..m.scsi.n_drives], 0..) |*o, i| {
            if (m.scsi.waiting(@intCast(i)) > 0 or o.owed() > 0) return true;
        };
        const h = vm.share orelse return false;
        return h.current != null or m.p9.waiting();
    }

    /// Whether there is a disk `disk`: virtio-blk's by their index, the CD drives' media from
    /// `first_drive` on.
    pub fn hasDisk(vm: *const Vm, disk: u32) bool {
        const m = &vm.machine;
        return disk < m.n_disks or (disk >= first_drive and m.has_scsi and disk - first_drive < m.scsi.n_drives);
    }

    /// The sectors of disk `disk`.
    pub fn diskSectors(vm: *const Vm, disk: u32) u64 {
        return if (disk < first_drive) vm.machine.blks[disk].sectors else vm.machine.scsi.drives[disk - first_drive].sectors;
    }

    fn orderOf(vm: *Vm, disk: u32) *InOrder(2 * blk.queue_max) {
        return &vm.disk_order[if (disk < first_drive) disk else machine.max_disks + (disk - first_drive)];
    }

    /// The oldest request of disk `disk` waiting for the host (now taken by it), or null.
    pub fn blkTake(vm: *Vm, disk: u32) ?*blk.Request {
        if (!vm.hasDisk(disk)) return null;
        const taken = take: {
            const m = &vm.machine;
            m.bus.lock.acquire();
            defer m.bus.lock.release();
            break :take if (disk < first_drive) m.blks[disk].take() else m.scsi.take(disk - first_drive);
        };
        if (vm.check) |c| if (disk >= first_drive) {
            c.machine.bus.lock.acquire();
            defer c.machine.bus.lock.release();
            c.machine.scsi.takeMirror(disk - first_drive, if (taken) |r| r.id else null);
        };
        const r = taken orelse return null;
        // Full (only with the driver's requests from before a reset still out): that one is
        // completed when the host is done with it.
        if (vm.check != null) _ = vm.orderOf(disk).took(r.id);
        return r;
    }

    /// Requests of disk `disk` waiting for the host.
    pub fn blkWaiting(vm: *Vm, disk: u32) u32 {
        if (!vm.hasDisk(disk)) return 0;
        const m = &vm.machine;
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        return if (disk < first_drive) m.blks[disk].waiting() else m.scsi.waiting(disk - first_drive);
    }

    /// Completes disk request `id` (the host has moved its data). In check mode on both
    /// machines, in the order the host took the requests (a request finished early waits for
    /// the older ones), and it ends a WFI without skipping time: the vCPU waited for the disk,
    /// not for the next timer (dev/timer.zig `syncVirtual`).
    pub fn blkComplete(vm: *Vm, disk: u32, id: u32, status: u8) void {
        if (!vm.hasDisk(disk)) return;
        if (vm.check == null) return vm.blkDeliver(disk, id, status);
        const o = vm.orderOf(disk);
        if (!o.finished(id, status)) return vm.blkDeliver(disk, id, status);
        while (o.next()) |done| vm.blkDeliver(disk, done.id, done.status);
    }

    fn blkDeliver(vm: *Vm, disk: u32, id: u32, status: u8) void {
        {
            const m = &vm.machine;
            m.bus.lock.acquire();
            defer m.bus.lock.release();
            if (disk < first_drive) m.blks[disk].complete(id, status) else m.scsi.complete(id, status);
        }
        const c = vm.check orelse return;
        c.machine.bus.lock.acquire();
        defer c.machine.bus.lock.release();
        const ram = vm.machine.bus.ram;
        if (disk < first_drive) c.machine.blks[disk].completeMirror(id, status, ram) else c.machine.scsi.completeMirror(id, status, ram);
        vm.cpus[0].slot.state.timer.idled = 0;
        c.state.timer.idled = 0;
    }

    /// Gives the machine `n` empty CD drives (before `boot`; on both machines in check mode). False if
    /// it has some already.
    pub fn attachDrives(vm: *Vm, n: u32) bool {
        if (!vm.machine.attachDrives(n)) return false;
        if (vm.check) |c| {
            std.debug.assert(c.machine.attachDrives(n));
            c.machine.scsi.mirror = true;
        }
        return true;
    }

    /// Another medium into CD drive `drive`, at any time, or none (`Scsi.change`, on both machines in
    /// check mode). False while the host works on one of its reads.
    pub fn changeMedium(vm: *Vm, drive: u32, sectors: u64) bool {
        if (!vm.hasDisk(first_drive +| drive)) return false;
        for ([_]?*machine.Machine{ &vm.machine, if (vm.check) |c| &c.machine else null }) |each| if (each) |m| {
            m.bus.lock.acquire();
            defer m.bus.lock.release();
            if (!m.scsi.change(drive, sectors)) return false;
        };
        return true;
    }

    /// Asks the guest to let go of the medium in CD drive `drive` (`Scsi.askEject`).
    pub fn askEject(vm: *Vm, drive: u32) void {
        if (!vm.hasDisk(first_drive +| drive)) return;
        for ([_]?*machine.Machine{ &vm.machine, if (vm.check) |c| &c.machine else null }) |each| if (each) |m| {
            m.bus.lock.acquire();
            defer m.bus.lock.release();
            m.scsi.askEject(drive);
        };
    }

    pub const DriveState = packed struct(u32) {
        /// The guest prevents the medium's removal: it uses it.
        locked: bool = false,
        /// The guest ejected the medium since the last look.
        ejected: bool = false,
        _: u30 = 0,
    };

    pub fn driveState(vm: *Vm, drive: u32) DriveState {
        if (!vm.hasDisk(first_drive +| drive)) return .{};
        const m = &vm.machine;
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        return .{ .locked = m.scsi.drives[drive].locked, .ejected = m.scsi.takeEjected(drive) };
    }

    /// Gives the machine its network card (before `boot`; on both machines in check mode), with
    /// `host` (set up by the caller) as the network behind it. False if it has one already.
    pub fn attachNet(vm: *Vm, host: *NetHost) bool {
        const mac = host.stack.cfg.guest_mac;
        if (!vm.machine.attachNet(mac)) return false;
        if (vm.check) |c| {
            std.debug.assert(c.machine.attachNet(mac));
            c.machine.net.mirror = true;
        }
        vm.net = host;
        return true;
    }

    /// Moves frames between the network card and the stack (at most a queue's worth each way)
    /// and runs the stack's timers, at host time `now` (milliseconds). On vCPU 0's worker. In
    /// check mode the reference's card takes and gets the same chains, the same frames; a frame
    /// that arrives ends a WFI without skipping time, as a disk completion does. The stack's
    /// clock is then the guest's (`now` is ignored), so its timers and TCP sequence numbers
    /// are the same in every run.
    pub fn netPoll(vm: *Vm, host_now: i64) void {
        const h = vm.net orelse return;
        const now = if (vm.check != null) vm.guestMs() else host_now;
        const m = &vm.machine;
        for (0..virtio_net.queue_max) |_| {
            const tx = locked(m, transmit, .{ &m.net, &h.tx }) orelse break;
            if (vm.check) |c| _ = locked(&c.machine, transmit, .{ &c.machine.net, &h.tx_mirror });
            h.stack.guestFrame(h.tx[0..tx.len], tx.gso);
        }
        h.stack.poll(now);
        for (0..virtio_net.queue_max) |_| {
            // A frame as large as the receive buffers posted now hold (segmentation offload),
            // and at least a full-sized one.
            const room = locked(m, virtio_net.Net.rxRoom, .{ &m.net, nat.max_frame, h.rx.len });
            if (room < nat.max_frame) break;
            const o = locked(m, virtio_net.Net.offloads, .{&m.net});
            const f = h.stack.nextFrameWith(h.rx[0..room], .{ .large4 = o.tso4, .large6 = o.tso6, .partial_csum = o.partial_csum }) orelse break;
            const meta: virtio_net.RxMeta = .{
                .gso_type = if (!f.large) virtio_net.gso_none else if (f.ipv6) virtio_net.gso_tcpv6 else virtio_net.gso_tcpv4,
                .gso_size = if (f.large) f.mss else 0,
                .hdr_len = f.headers,
                .partial = f.partial,
                .csum_start = f.l4_at,
                .csum_offset = if (f.partial) 16 else 0,
            };
            _ = locked(m, virtio_net.Net.deliver, .{ &m.net, f.bytes, meta });
            const c = vm.check orelse continue;
            _ = locked(&c.machine, virtio_net.Net.deliver, .{ &c.machine.net, f.bytes, meta });
            vm.cpus[0].slot.state.timer.idled = 0;
            c.state.timer.idled = 0;
        }
    }

    /// vCPU 0's counter in milliseconds.
    fn guestMs(vm: *Vm) i64 {
        return @intCast(timer.count(vm.cpuState(0)) / (timer.frequency / 1000));
    }

    fn transmit(n: *virtio_net.Net, out: *[virtio_net.max_tx_frame]u8) ?virtio_net.Tx {
        return n.transmit(out);
    }

    /// Gives the machine its shared directory with the mount tag `tag` (before `boot`; on both
    /// machines in check mode), with `host` (set up by the caller) as the 9P server behind it.
    /// False if it has one already.
    pub fn attachShare(vm: *Vm, host: *ShareHost, tag: []const u8) bool {
        if (!vm.machine.attachShare(tag)) return false;
        if (vm.check) |c| {
            std.debug.assert(c.machine.attachShare(tag));
            c.machine.p9.mirror = true;
        }
        vm.share = host;
        return true;
    }

    /// Answers the shared directory's requests until one needs the host (returned: the host
    /// carries it out, then calls `shareDone`) or none is left (null). On vCPU 0's worker. While
    /// the host works on one, the others wait in the queue. Check mode's reference device takes the
    /// same chains.
    pub fn shareNext(vm: *Vm) ?*p9.Op {
        const h = vm.share orelse return null;
        if (h.current != null) return null;
        const m = &vm.machine;
        while (true) {
            const r = locked(m, p9.P9.take, .{ &m.p9, &h.req }) orelse return null;
            h.current = r;
            if (vm.check) |c| {
                var none: [0]u8 = .{};
                h.mirror_current = locked(&c.machine, p9.P9.take, .{ &c.machine.p9, &none });
            }
            switch (h.server.handle(h.request(), &h.reply)) {
                .reply => |n| vm.shareReply(n),
                .host => |op| return op,
            }
        }
    }

    /// The host carried out the operation `shareNext` returned: answers its request.
    pub fn shareDone(vm: *Vm) void {
        const h = vm.share orelse return;
        if (h.current == null) return;
        vm.shareReply(h.server.finish(h.request(), &h.reply));
    }

    /// Gives the reply of `len` bytes to the driver (in check mode to the reference's too, where
    /// it ends a WFI without skipping time, as a disk completion does).
    fn shareReply(vm: *Vm, len: usize) void {
        const h = vm.share.?;
        const r = h.current.?;
        h.current = null;
        const m = &vm.machine;
        locked(m, p9.P9.reply, .{ &m.p9, r, h.reply[0..len] });
        const c = vm.check orelse return;
        if (h.mirror_current) |mr| locked(&c.machine, p9.P9.reply, .{ &c.machine.p9, mr, h.reply[0..len] });
        h.mirror_current = null;
        vm.cpus[0].slot.state.timer.idled = 0;
        c.state.timer.idled = 0;
    }

    /// Gives the machine its display with the mode `width` x `height` (before `boot`; on both
    /// machines in check mode, the reference without a pool), with `host` (set up by the caller)
    /// as its pool and the page's view of it. False if it has one already.
    pub fn attachGpu(vm: *Vm, host: *GpuHost, width: u32, height: u32) bool {
        const units: u32 = @intCast(host.pool.len / gpu.unit);
        if (!vm.machine.attachGpu(width, height, units, .{ .pool = host.pool, .display = &host.display })) return false;
        if (vm.check) |c| std.debug.assert(c.machine.attachGpu(width, height, units, null));
        vm.gpu = host;
        return true;
    }

    /// The page changes the display mode (on both machines in check mode). False if it's out of
    /// range (or larger than its pool is for) or there is no display.
    pub fn gpuResize(vm: *Vm, width: u32, height: u32) bool {
        if (!vm.machine.has_gpu or !gpu.Gpu.fits(width, height, vm.machine.gpu.units)) return false;
        _ = locked(&vm.machine, gpu.Gpu.resize, .{ &vm.machine.gpu, width, height });
        if (vm.check) |c| _ = locked(&c.machine, gpu.Gpu.resize, .{ &c.machine.gpu, width, height });
        return true;
    }

    /// The page plugs the display in again after a resize unplugged it (gpu.zig `reconnect`; on
    /// both machines in check mode). False if it wasn't unplugged or there is no display.
    pub fn gpuReconnect(vm: *Vm) bool {
        if (!vm.machine.has_gpu) return false;
        const done = locked(&vm.machine, gpu.Gpu.reconnect, .{&vm.machine.gpu});
        if (vm.check) |c| _ = locked(&c.machine, gpu.Gpu.reconnect, .{&c.machine.gpu});
        return done;
    }

    /// Gives the machine an input device of `kind` (before `boot`; on both machines in check mode).
    /// Returns its index, or null if there are as many as there may be.
    pub fn attachInput(vm: *Vm, kind: input.Kind) ?u32 {
        const index = vm.machine.attachInput(kind) orelse return null;
        if (vm.check) |c| std.debug.assert(c.machine.attachInput(kind) == index);
        return index;
    }

    /// Hands a batch of events to input device `index` (in check mode to the reference's too,
    /// where it ends a WFI without skipping time, as a disk completion does). False if it was
    /// dropped.
    pub fn inputSend(vm: *Vm, index: u32, events: []const input.Event) bool {
        if (index >= vm.machine.n_inputs) return false;
        const sent = locked(&vm.machine, input.Input.send, .{ &vm.machine.inputs[index], events });
        const c = vm.check orelse return sent;
        _ = locked(&c.machine, input.Input.send, .{ &c.machine.inputs[index], events });
        vm.cpus[0].slot.state.timer.idled = 0;
        c.state.timer.idled = 0;
        return sent;
    }

    /// Gives the machine its extra terminals (virtio-console, before `boot`). Never in check mode:
    /// false there, and if it has them already.
    pub fn attachConsole(vm: *Vm) bool {
        if (vm.check != null) return false;
        return vm.machine.attachConsole();
    }

    /// Gives the machine a sound card (virtio-snd, before `boot`). Never in check mode: false there,
    /// and if it has one already.
    pub fn attachSound(vm: *Vm) bool {
        if (vm.check != null) return false;
        return vm.machine.attachSound();
    }

    /// Goes on with what the guest plays and records, at the host's time `now` (milliseconds), on vCPU
    /// 0's worker. Returns how long until it's to be called again, null if it does neither.
    pub fn soundPoll(vm: *Vm, now: f64) ?f64 {
        const m = &vm.machine;
        // (Called after every slice: without the lock when there's nothing to do.)
        if (!m.has_sound or !m.sound.running()) return null;
        return locked(m, sound.Sound.poll, .{ &m.sound, now });
    }

    /// Takes what the guest wrote to terminal `port` into `out`; returns how many bytes.
    pub fn consoleTake(vm: *Vm, port: u32, out: []u8) usize {
        if (!vm.machine.has_console) return 0;
        return locked(&vm.machine, console.Console.take, .{ &vm.machine.console, port, out });
    }

    /// Hands what the host typed to terminal `port`; returns how many bytes it took.
    pub fn consoleInput(vm: *Vm, port: u32, bytes: []const u8) usize {
        if (!vm.machine.has_console) return 0;
        return locked(&vm.machine, console.Console.receive, .{ &vm.machine.console, port, bytes });
    }

    /// Whether a program in the guest has plain port `port` open (the clipboard's or the guest agent's).
    pub fn consoleOpen(vm: *Vm, port: u32) bool {
        return vm.machine.has_console and locked(&vm.machine, console.Console.isOpen, .{ &vm.machine.console, port });
    }

    pub const SnapshotError = snap.Error || error{ Diverged, Busy };

    /// Saves the machine into `buf` (vm/snapshot.zig `save`), with the image id `image` and the
    /// page's clock `now_ms`. No vCPU may run meanwhile. Not while the shared directory's host has
    /// a request, nor in check mode while the host owes the guest a reply (the run takes them at
    /// fixed points). In check mode the reference machine isn't saved: it must be the same as the
    /// vCPU's machine here (its registers and all of RAM are compared first: `why` says what differs
    /// otherwise), and a load makes it a copy again (`restored`).
    pub fn snapshot(vm: *Vm, image_id: [32]u8, now_ms: f64, buf: []u8, why: *std.Io.Writer) SnapshotError!snap.Saved {
        if (vm.share) |h| if (h.current != null) return error.Busy;
        if (vm.check) |c| {
            if (vm.hostOwes()) return error.Busy;
            if (!c.verify(&vm.machine, vm.cpuState(0))) {
                why.writeAll(c.text()) catch {};
                return error.Diverged;
            }
        }
        var states: [smp.max_cpus]*state.State = undefined;
        for (vm.cpus[0..vm.n_cpus], states[0..vm.n_cpus]) |c, *st| st.* = &c.slot.state;
        return snap.save(&vm.machine, vm.parts(&states), comptime pack(build_options.version), image_id, now_ms, buf);
    }

    /// Loads a snapshot's header and sections (`bytes`) into the machine, which is set up like the
    /// one it was taken of (its devices attached, nothing booted, no vCPU run). Returns the extents
    /// the snapshot's data goes to (in `out`); once it's there, `restored`.
    pub fn restore(vm: *Vm, image_id: [32]u8, bytes: []const u8, out: []u8, why: *std.Io.Writer) snap.LoadError![]const snap.Extent {
        vm.ram_fresh = false;
        var states: [smp.max_cpus]*state.State = undefined;
        for (vm.cpus[0..vm.n_cpus], states[0..vm.n_cpus]) |c, *st| st.* = &c.slot.state;
        return snap.load(&vm.machine, vm.parts(&states), image_id, bytes, out, why);
    }

    fn parts(vm: *Vm, states: *[smp.max_cpus]*state.State) snap.Parts {
        return .{ .cpus = states[0..vm.n_cpus], .server = if (vm.share) |h| &h.server else null };
    }

    /// After a snapshot's data is in place: no translations (block caches, TLBs, code map), the
    /// timers' lines and deadlines from their state, and every vCPU looks at its mailbox. In check
    /// mode the reference machine starts over as a copy of the vCPU's (as it was when the snapshot
    /// was taken: `snapshot` checked).
    pub fn restored(vm: *Vm) void {
        @memset(vm.machine.code.pages, 0);
        for (vm.cpus[0..vm.n_cpus]) |c| {
            c.cache.reset();
            c.tlb = .{};
            c.slot.state.fast_tlb.flush();
            vm.machine.updateTimers(c.vcpu());
        }
        {
            vm.machine.bus.lock.acquire();
            defer vm.machine.bus.lock.release();
            vm.machine.gic.update();
            if (vm.machine.has_gpu) vm.machine.gpu.loaded();
            if (vm.machine.has_sound) vm.machine.sound.loaded();
        }
        for (vm.machine.cpus[0..vm.n_cpus]) |*mb| mb.kick(smp.event_irq, true);
        if (vm.check) |c| c.reset(&vm.machine, vm.cpuState(0));
    }

    /// Takes the PL011 output since the last call (of any vCPU) into vCPU `cpu`'s buffer. Valid
    /// until its next call.
    pub fn takeUart(vm: *Vm, cpu: u32) []const u8 {
        const c = vm.cpus[cpu];
        vm.machine.bus.lock.acquire();
        defer vm.machine.bus.lock.release();
        const out = vm.uart_out.buffered();
        @memcpy(c.uart[0..out.len], out);
        c.uart_at = vm.uart_taken;
        vm.uart_taken += out.len;
        vm.uart_out.end = 0;
        if (vm.check) |ch| ch.takeUart();
        return c.uart[0..out.len];
    }
};

/// The network behind the guest's network card: the stack (net/nat.zig), and the frames and the
/// Wisp message on their way through it. On the engine heap (`vm_net_attach`), as it's large.
pub const NetHost = struct {
    stack: nat.Stack,
    tx: [virtio_net.max_tx_frame]u8,
    tx_mirror: [virtio_net.max_tx_frame]u8,
    rx: [nat.max_large_frame]u8,
    /// Where JS puts a Wisp message for `vm_net_input` (the server's messages are 1 MiB at most).
    input: [(1 << 20) + 64]u8,
};

/// `f(args)` with the device lock of machine `m` held.
fn locked(m: *machine.Machine, comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    m.bus.lock.acquire();
    defer m.bus.lock.release();
    return @call(.auto, f, args);
}

/// The 9P server behind the shared directory, the request it works on and its reply. On the
/// engine heap (`vm_p9_attach`), as it's large.
pub const ShareHost = struct {
    server: p9.Server,
    req: [p9.max_msize]u8,
    reply: [p9.max_msize]u8,
    /// The request being answered (and the reference device's copy of it, in check mode).
    current: ?p9.Request,
    mirror_current: ?p9.Request,
    /// The operation `vm_p9_next` hands to JS.
    call: ShareCall,

    fn request(h: *ShareHost) []const u8 {
        return h.req[0..@min(h.current.?.len, h.req.len)];
    }
};

/// An operation on the shared directory as JS sees it (web/share.js reads it by these offsets):
/// `p9.Op` with addresses instead of slices, 64-bit numbers as f64 and times as seconds (f64) and
/// nanoseconds.
pub const ShareCall = extern struct {
    kind: u32,
    flags: u32,
    path: u32,
    path_len: u32,
    path2: u32,
    path2_len: u32,
    offset: f64,
    /// read, readdir, readlink: where the bytes go; write: where they are.
    data: u32,
    count: u32,
    // What JS reports.
    err: u32,
    n: u32,
    total: f64,
    free: f64,
    // More of the operation.
    /// The guest's wall clock (its RTC), milliseconds since the epoch: check mode's "now".
    now: f64,
    mode: u32,
    uid: u32,
    gid: u32,
    valid: u32,
    rdev: f64,
    atime: f64,
    mtime: f64,
    atime_ns: u32,
    mtime_ns: u32,
    /// The extended attribute operations' fid.
    fid: u32,
    _pad: u32 = 0,
    attrs: [p9.max_walk]Attr,

    pub const Attr = extern struct {
        /// p9.Kind: 0 none, 1 file, 2 directory, 3 symbolic link, 4 FIFO, socket or device.
        kind: u32 = 0,
        /// st_mode (0: the kind's default), owner, group.
        mode: u32 = 0,
        uid: u32 = 0,
        gid: u32 = 0,
        size: f64 = 0,
        rdev: f64 = 0,
        /// Seconds since the epoch, and nanoseconds.
        atime: f64 = 0,
        mtime: f64 = 0,
        ctime: f64 = 0,
        atime_ns: u32 = 0,
        mtime_ns: u32 = 0,
        ctime_ns: u32 = 0,
        /// Names (hard links); 0: the default.
        nlink: u32 = 0,
        /// A hard-linked file's shared qid path, in two halves; 0: the path's own.
        ino_lo: u32 = 0,
        ino_hi: u32 = 0,
    };
};

comptime {
    // web/share.js reads these.
    std.debug.assert(@offsetOf(ShareCall, "offset") == 24);
    std.debug.assert(@offsetOf(ShareCall, "data") == 32);
    std.debug.assert(@offsetOf(ShareCall, "err") == 40);
    std.debug.assert(@offsetOf(ShareCall, "total") == 48);
    std.debug.assert(@offsetOf(ShareCall, "now") == 64);
    std.debug.assert(@offsetOf(ShareCall, "mode") == 72);
    std.debug.assert(@offsetOf(ShareCall, "valid") == 84);
    std.debug.assert(@offsetOf(ShareCall, "rdev") == 88);
    std.debug.assert(@offsetOf(ShareCall, "atime") == 96);
    std.debug.assert(@offsetOf(ShareCall, "atime_ns") == 112);
    std.debug.assert(@offsetOf(ShareCall, "fid") == 120);
    std.debug.assert(@offsetOf(ShareCall, "attrs") == 128);
    std.debug.assert(@sizeOf(ShareCall.Attr) == 80);
    std.debug.assert(@offsetOf(ShareCall.Attr, "nlink") == 68);
    std.debug.assert(@offsetOf(ShareCall.Attr, "size") == 16);
    std.debug.assert(@offsetOf(ShareCall.Attr, "atime") == 32);
    std.debug.assert(@offsetOf(ShareCall.Attr, "atime_ns") == 56);
}

/// What `vm_p9_attach` takes from the engine heap (web/vm.js `layout` reserves this much when the
/// page shares a directory).
pub const share_heap_bytes = 8 << 20;

comptime {
    std.debug.assert(@sizeOf(ShareHost) + 64 <= share_heap_bytes);
}

/// The display's pool and the page's view of it (gpu.zig `Display`). On the engine heap
/// (`vm_gpu_attach`), as it's large.
pub const GpuHost = struct {
    display: gpu.Display,
    /// `gpu.base_units` or `gpu.max_units` units.
    pool: []align(16) u8,
};

/// What `vm_gpu_attach` takes from the engine heap (web/vm.js `layout` reserves this much when the
/// page has a display), and how much more with the large pool.
pub const gpu_heap_bytes = gpu.base_units * gpu.unit + (64 << 10);
pub const gpu_large_bytes = (gpu.max_units - gpu.base_units) * gpu.unit;

comptime {
    std.debug.assert(@sizeOf(GpuHost) + 128 + gpu.base_units * gpu.unit <= gpu_heap_bytes);
}

/// What `vm_net_attach` takes from the engine heap (web/vm.js `layout` reserves this much when the
/// page has networking).
pub const net_heap_bytes = 24 << 20;

comptime {
    std.debug.assert(@sizeOf(NetHost) + 64 <= net_heap_bytes);
}

// The one VM. Like all engine statics it lives in the shared memory, so every vCPU worker's
// instance sees the same one.
var instance: Vm = undefined;
var check_instance: Check = undefined;
var elf_buffer: [1 << 20]u8 = undefined;
/// Where JS puts the kernel command line, the RNG seed and the fetch network's CA for `vm_boot`.
var boot_buffer: [4096]u8 = undefined;
/// The free memory between the engine's data and the guest RAM, handed out by `vm_init` and
/// `vm_check_init` (vCPUs, stacks, code maps).
var heap: []u8 = &.{};
/// The top of each vCPU worker's shadow stack (vCPU 0 keeps the one the linker made).
var stack_tops: [smp.max_cpus]usize = @splat(0);

const wasm_page = 64 << 10;
/// The shadow stack of each vCPU worker but the first (as large as the linker's default).
const stack_size = 1 << 20;
/// What `vm_init` takes from the engine heap per vCPU (web/vm.js `layout` reserves this much).
pub const cpu_heap_bytes = 32 << 20;

comptime {
    std.debug.assert(@sizeOf(Cpu) + stack_size + state.stride <= cpu_heap_bytes);
}

/// Imported from web/jit.js: compiles the wasm module at [ptr, ptr + len), whose element
/// segment places its function at `table_index`, and instantiates it. 1 on success.
extern "env" fn jit_compile(ptr: u32, len: u32, table_index: u32) u32;

fn install(bytes: []const u8, table_index: u32) bool {
    if (!is_wasm) return false;
    return jit_compile(@intCast(@intFromPtr(bytes.ptr)), @intCast(bytes.len), table_index) == 1;
}

/// Uses the wasm pages [ram_page, ram_page + ram_pages) as guest RAM for a machine with
/// `n_cpus` vCPUs and resets vCPU 0 to the start of RAM. The JIT and check mode start off.
/// Returns a `Status`.
export fn vm_init(ram_page: u32, ram_pages: u32, n_cpus: u32) u32 {
    if (n_cpus < 1 or n_cpus > smp.max_cpus) return @intFromEnum(Status.bad_cpus);
    if (!inMemory(ram_page, ram_pages)) return @intFromEnum(Status.bad_ram);
    heap = engineHeap(ram_page) orelse return @intFromEnum(Status.bad_ram);
    const ram = pages(ram_page, ram_pages);
    const code_pages = alloc(machine.CodeMap.len(ram.len), 16) orelse return @intFromEnum(Status.bad_ram);
    var cpus: [smp.max_cpus]*Cpu = undefined;
    for (0..n_cpus) |i| {
        const bytes = alloc(@sizeOf(Cpu), @alignOf(Cpu)) orelse return @intFromEnum(Status.bad_ram);
        cpus[i] = @ptrCast(@alignCast(bytes.ptr));
        if (i == 0) continue;
        const stack = alloc(stack_size, 16) orelse return @intFromEnum(Status.bad_ram);
        stack_tops[i] = @intFromPtr(stack.ptr) + stack.len;
    }
    instance.init(ram, code_pages, cpus[0..n_cpus]);
    return @intFromEnum(Status.ok);
}

/// Moves the calling instance's shadow stack to vCPU `cpu`'s own (after `vm_init`). Every
/// worker but vCPU 0's calls this first: instances share the memory, but each starts with the
/// same `__stack_pointer`. It must not have a stack frame itself.
export fn vm_set_stack(cpu: u32) void {
    if (!is_wasm) return;
    const top = stack_tops[cpu % smp.max_cpus];
    asm volatile (
        \\local.get %[top]
        \\global.set __stack_pointer
        :
        : [top] "r" (top),
    );
}

/// What vCPU 0's worker found out about the host (`vm_jit_init`). Not in snapshots: the results
/// are the same either way.
var host_fma = false;

/// Turns on the JIT of vCPU `cpu` (in its worker): regions go to the worker's funcref table
/// from slot `table_base` on, and a block is compiled after `threshold` interpreted runs.
/// `fma`: whether the host's relaxed multiply-adds round once (web/jit.js `fusedMadd`). What
/// vCPU 0 found holds for all of them, whose workers start after it.
export fn vm_jit_init(cpu: u32, table_base: u32, threshold: u32, fma: u32) void {
    const c = instance.cpus[cpu];
    if (cpu == 0) host_fma = fma != 0;
    c.jit.init(install, table_base, threshold, host_fma);
    c.jit_on = true;
}

/// Performs an FP/AdvSIMD instruction for JIT code (cpu/a64/simd.zig `execFast`): every region
/// module imports this as `e.s` (jit/module.zig).
export fn vm_simd(s: *state.State, insn: u32, aux: u32, a: u64) u64 {
    return simd.execFast(s, insn, @truncate(aux), a);
}

/// Turns on check mode (one vCPU only), with the reference machine's RAM at [shadow_page,
/// shadow_page + the RAM's pages). Call after `vm_init`. Returns a `Status`.
export fn vm_check_init(shadow_page: u32) u32 {
    if (instance.n_cpus != 1) return @intFromEnum(Status.check_smp);
    const ram = instance.machine.bus.ram;
    const n: u32 = @intCast(ram.len / wasm_page);
    const ram_page: u32 = @intCast(@intFromPtr(ram.ptr) / wasm_page);
    if (!inMemory(shadow_page, n) or shadow_page < ram_page + n and ram_page < shadow_page + n)
        return @intFromEnum(Status.bad_ram);
    const code_pages = alloc(machine.CodeMap.len(ram.len), 16) orelse return @intFromEnum(Status.bad_ram);
    check_instance.init(&instance.machine, pages(shadow_page, n), code_pages, &instance.uart_out);
    instance.check = &check_instance;
    check_instance.reset(&instance.machine, instance.cpuState(0));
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

fn alloc(len: usize, alignment: usize) ?[]u8 {
    const skip = std.mem.alignForward(usize, @intFromPtr(heap.ptr), alignment) - @intFromPtr(heap.ptr);
    const n = std.mem.alignForward(usize, len, 16);
    if (skip + n > heap.len) return null;
    defer heap = heap[skip + n ..];
    return heap[skip..][0..len];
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

/// Where JS writes the command line, the RNG seed and the CA for `vm_boot`, and how much fits.
export fn vm_boot_buffer() u32 {
    return @intCast(@intFromPtr(&boot_buffer));
}

export fn vm_boot_capacity() u32 {
    return boot_buffer.len;
}

/// Boots the loaded kernel with the command line, the seed and the fetch network's CA (PEM, none
/// if `ca_len` is 0), one after the other in the boot buffer. Returns a `Status`.
export fn vm_boot(cmdline_len: u32, seed_len: u32, ca_len: u32) u32 {
    if (@as(u64, cmdline_len) + seed_len + ca_len > boot_buffer.len) return @intFromEnum(Status.too_large);
    const ca_at = cmdline_len + seed_len;
    instance.boot(boot_buffer[0..cmdline_len], boot_buffer[cmdline_len..][0..seed_len], boot_buffer[ca_at..][0..ca_len]) catch |err| return @intFromEnum(switch (err) {
        error.NoKernel => Status.no_kernel,
        error.NoSpace => Status.too_large,
    });
    return @intFromEnum(Status.ok);
}

/// The direct loader's memory (an arena, reset for every attempt), and what it reports.
var loader_heap: [4 << 20]u8 = undefined;
var loader_text: [4096]u8 = undefined;
var loader_text_len: usize = 0;

/// Imported from web/disk.js (vCPU 0's worker): copies the `len` bytes at `offset` of disk
/// `disk` to the memory at `dst` (0: nowhere, it only asks for them) and returns 1 if they are
/// all there; else returns 0 and fetches what is missing.
extern "env" fn disk_read(disk: u32, offset: f64, len: f64, dst: f64) u32;

fn hostRead(ctx: *anyopaque, offset: u64, len: u64, dst: ?[*]u8) bool {
    if (!is_wasm) return false;
    const k: *const u32 = @ptrCast(@alignCast(ctx));
    const to: f64 = if (dst) |d| @floatFromInt(@intFromPtr(d)) else 0;
    return disk_read(k.*, @floatFromInt(offset), @floatFromInt(len), to) == 1;
}

/// Boots disk `disk` with the direct loader: finds the boot entry the selector picks (the text of
/// `selector_len` bytes in the boot buffer: "" the default, an index, or a title), reads its
/// kernel and initrds into RAM and unpacks the kernel. Returns a `Status`: `disk_pending`
/// means chunks are on their way, call again once they are there. `vm_loader_text` has the
/// entry's command line and a description (ok), or why it failed. Then `vm_boot`.
export fn vm_load_disk(disk: u32, selector_len: u32) u32 {
    if (!instance.hasDisk(disk)) return @intFromEnum(Status.no_disk);
    if (selector_len > 256) return @intFromEnum(Status.too_large);
    var selector_buffer: [256]u8 = undefined;
    const selector = selector_buffer[0..selector_len];
    @memcpy(selector, boot_buffer[0..selector_len]);
    var fba: std.heap.FixedBufferAllocator = .init(&loader_heap);
    var text: std.Io.Writer = .fixed(&loader_text);
    var k = disk;
    var d: boot_disk.Disk = .{ .ctx = &k, .size = instance.diskSectors(disk) * blk.sector_size, .readFn = hostRead };
    defer loader_text_len = text.end;
    instance.loadDisk(fba.allocator(), &d, selector, &text) catch |err| {
        if (err == error.Missing) return @intFromEnum(Status.disk_pending);
        if (text.end == 0) text.print("{t}", .{err}) catch {};
        return @intFromEnum(switch (err) {
            error.NotAKernel => Status.not_a_kernel,
            error.UnsupportedCompression => Status.unsupported_compression,
            error.BadCompression => Status.bad_compression,
            error.TooLarge => Status.too_large,
            else => Status.disk_boot_failed,
        });
    };
    return @intFromEnum(Status.ok);
}

export fn vm_loader_text() u32 {
    return @intCast(@intFromPtr(&loader_text));
}

export fn vm_loader_text_len() u32 {
    return @intCast(loader_text_len);
}

/// Runs vCPU `cpu` (on its worker) for about `budget` guest instructions at host time `now_ms`
/// (milliseconds on a clock all workers share) and returns why it stopped: the tag of
/// `machine.Stop` (0 budget, 1 self_loop, 2 exception_loop, 3 bus_error, 4 divergence, 5 idle,
/// 6 poweroff, 7 reset, 8 host). After `idle` the worker sleeps on `vm_wake(cpu)` for
/// `vm_idle_ms(cpu)`; after `host` (check mode) it first gives the guest the replies it owes
/// (completes the disk requests it took, answers the shared directory: vm/inorder.zig).
export fn vm_run(cpu: u32, budget: u32, now_ms: f64) u32 {
    const now: u64 = @intFromFloat(@max(now_ms, 0) * (timer.frequency / 1000));
    return @intFromEnum(std.meta.activeTag(instance.run(cpu, budget, now)));
}

/// After an `idle` stop: the milliseconds until the vCPU's next timer fires (or the RTC's alarm,
/// for vCPU 0), or -1 if neither is armed or the vCPU is off (only a wakeup from outside can make it run). In check mode
/// the next run skips to the timer (virtual time), so there's nothing to wait for: 0.
export fn vm_idle_ms(cpu: u32) f64 {
    if (instance.machine.affinity(cpu) == .off) return -1;
    const ticks = instance.machine.idleTicks(instance.vcpu(cpu)) orelse return -1;
    if (instance.machine.virtual_time) return 0;
    return @as(f64, @floatFromInt(ticks)) / (timer.frequency / 1000);
}

/// The word the worker of vCPU `cpu` sleeps on (`Atomics.wait` while it is 0): set to 1 for
/// an interrupt, a CPU_ON or the machine's halt.
export fn vm_wake(cpu: u32) u32 {
    return @intCast(@intFromPtr(&instance.machine.cpus[cpu].wake));
}

/// The vCPU's PC: the next instruction, or the one that stopped the last `vm_run`.
export fn vm_pc(cpu: u32) u64 {
    return instance.cpuState(cpu).pc;
}

/// Guest instructions the vCPU executed since `vm_init`, `vm_load_elf` or `vm_boot`.
export fn vm_insns(cpu: u32) u64 {
    return instance.cpuState(cpu).insns;
}

/// The vCPU's exception state, for the page's status line when it stops: 0 PSTATE (in the SPSR
/// format), 1 ELR_EL1, 2 ESR_EL1, 3 FAR_EL1.
export fn vm_debug(cpu: u32, index: u32) u64 {
    const s = instance.cpuState(cpu);
    return switch (index) {
        0 => exception.pstate(s),
        1 => s.get(.elr_el1),
        2 => s.get(.esr_el1),
        3 => s.get(.far_el1),
        else => 0,
    };
}

/// The vCPU's counters since `vm_load_elf`, by index (mirrored in web/vm.js): 0 instructions
/// run by JIT code, 1 regions compiled, 2 blocks in them, 3 module bytes, 4 failed compiles,
/// 5 slow exits, 6 block cache resets, 7 invalidations by code writes, 8 TLB maintenance
/// (jump cache flushes), 9 blocks dropped, 10 evictions, 11 regions evicted, 12 jump cache
/// misses, 13 region calls, 14 region calls through a link (without the dispatcher), 15 TLBI
/// ...IS broadcast, 16 other vCPUs they waited for, 17 and didn't (cpu/smp.zig `mustWait`), 18
/// evicted blocks translated again that went straight back to their region.
export fn vm_stat(cpu: u32, index: u32) u64 {
    const c = instance.cpus[cpu];
    const s = c.jit.stats;
    const mb = &instance.machine.cpus[cpu];
    return switch (index) {
        0 => s.insns,
        1 => s.regions,
        2 => s.blocks,
        3 => s.bytes,
        4 => s.failed,
        5 => s.slow,
        6 => c.cache.counters.resets,
        7 => c.cache.counters.code_writes,
        8 => c.cache.counters.tlbi,
        9 => c.cache.counters.dropped,
        10 => c.cache.counters.evictions,
        11 => c.cache.counters.region_evictions,
        12 => c.cache.counters.jump_misses,
        13 => s.calls,
        14 => s.links,
        15 => mb.broadcasts,
        16 => mb.waited,
        17 => mb.skipped,
        18 => c.cache.counters.rehomed,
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

/// Attaches another disk of `sectors_hi << 32 | sectors_lo` 512-byte sectors (virtio-blk in the
/// next virtio-mmio slot), before `vm_boot`, and returns its index (0xffffffff if there are
/// `machine.max_disks` already). Its serial number is the `serial_len` bytes in the boot buffer.
/// Its contents are the host's: it takes the requests (`vm_blk_take`) and completes them
/// (`vm_blk_complete`), on vCPU 0's worker.
export fn vm_blk_attach(sectors_lo: u32, sectors_hi: u32, read_only: u32, serial_len: u32) u32 {
    const index = instance.attachDisk(@as(u64, sectors_hi) << 32 | sectors_lo, read_only != 0) orelse return std.math.maxInt(u32);
    instance.setDiskSerial(index, boot_buffer[0..@min(serial_len, blk.id_len)]);
    return index;
}

/// Gives the machine `n` empty CD drives (virtio-scsi in the next virtio-mmio slot), before `vm_boot`.
/// Drive `i`'s medium is disk `first_drive` + i for `vm_load_disk`, `disk_read` and `vm_blk_*`. Returns a `Status`.
export fn vm_cd_attach(n: u32) u32 {
    return @intFromEnum(if (instance.attachDrives(n)) Status.ok else Status.no_slot);
}

/// Another medium of `sectors_hi << 32 | sectors_lo` 512-byte sectors into CD drive `drive`, or none (0),
/// also while the guest runs, on vCPU 0's worker. Returns 0 while the host still has a request of the
/// drive (`vm_blk_take`): once that's completed. 1 when it's done.
export fn vm_cd_change(drive: u32, sectors_lo: u32, sectors_hi: u32) u32 {
    return @intFromBool(instance.changeMedium(drive, @as(u64, sectors_hi) << 32 | sectors_lo));
}

/// Asks the guest to let go of the medium in CD drive `drive`, as the drive's button does.
export fn vm_cd_ask_eject(drive: u32) void {
    instance.askEject(drive);
}

/// Bit 0: the guest uses the medium of CD drive `drive` (it prevents its removal); bit 1: it ejected
/// the medium since the last call.
export fn vm_cd_state(drive: u32) u32 {
    return @bitCast(instance.driveState(drive));
}

/// The address of the oldest request of disk `disk` waiting for the host (dev/virtio/blk.zig
/// `Request`), now taken by it, or 0.
export fn vm_blk_take(disk: u32) u32 {
    const r = instance.blkTake(disk) orelse return 0;
    return @intCast(@intFromPtr(r));
}

/// Requests of disk `disk` waiting to be taken.
export fn vm_blk_waiting(disk: u32) u32 {
    return instance.blkWaiting(disk);
}

/// Completes the request of disk `disk` with this id with a virtio-blk status (0 ok, 1 I/O
/// error); for a read the host has written the data into its pieces of guest RAM.
export fn vm_blk_complete(disk: u32, id: u32, status: u32) void {
    instance.blkComplete(disk, id, @truncate(status));
}

/// Gives the machine its network card: virtio-net in the next virtio-mmio slot (before `vm_boot`),
/// with the user-space network stack behind it on the engine heap (`net_heap_bytes`), whose DNS
/// requests go to `resolver` (an IPv4 address, big-endian: 0x01010101 is 1.1.1.1) port `port`;
/// `ipv6` 0 leaves the guest IPv4 only (no router advertisements; see net/nat.zig). The card's MAC
/// address is `mac_high` (its first two bytes, big-endian) and `mac_low` (the other four). Returns
/// a `Status`. The host then connects the stack to a Wisp server: `vm_net_open` when its
/// WebSocket is open, `vm_net_input` for every message, `vm_net_poll` regularly, and sends what
/// `vm_net_output` holds.
export fn vm_net_attach(resolver: u32, port: u32, ipv6: u32, mac_high: u32, mac_low: u32) u32 {
    if (instance.net != null) return @intFromEnum(Status.no_slot);
    const bytes = alloc(@sizeOf(NetHost), 64) orelse return @intFromEnum(Status.bad_ram);
    const h: *NetHost = @ptrCast(@alignCast(bytes.ptr));
    h.stack.init(.{
        .guest_mac = std.mem.toBytes(std.mem.nativeToBig(u16, @truncate(mac_high))) ++ std.mem.toBytes(std.mem.nativeToBig(u32, mac_low)),
        .resolver = std.mem.toBytes(std.mem.nativeToBig(u32, resolver)),
        .resolver_port = @truncate(port),
        .ipv6 = ipv6 != 0,
    });
    if (!instance.attachNet(h)) return @intFromEnum(Status.no_slot);
    return @intFromEnum(Status.ok);
}

/// Gives the machine its shared directory: virtio-9p in the next virtio-mmio slot (before
/// `vm_boot`), whose mount tag is the `tag_len` bytes at `vm_boot_buffer`, with the 9P server
/// behind it on the engine heap (`share_heap_bytes`). Returns a `Status`. The host then answers
/// it: `vm_p9_next` after every slice (and after each `vm_p9_done`) for operations on the
/// directory, `vm_p9_done` when one is carried out.
export fn vm_p9_attach(tag_len: u32) u32 {
    if (instance.share != null) return @intFromEnum(Status.no_slot);
    if (tag_len == 0 or tag_len > p9.max_tag) return @intFromEnum(Status.too_large);
    const bytes = alloc(@sizeOf(ShareHost), 64) orelse return @intFromEnum(Status.bad_ram);
    const h: *ShareHost = @ptrCast(@alignCast(bytes.ptr));
    h.server.init();
    h.current = null;
    h.mirror_current = null;
    if (!instance.attachShare(h, boot_buffer[0..tag_len])) return @intFromEnum(Status.no_slot);
    return @intFromEnum(Status.ok);
}

/// Makes the `len` bytes at `vm_boot_buffer` the name of one more share, a directory of the first one's
/// root (none: the first one itself), read-only if `read_only`; also while the guest runs, but not while
/// the host works on an operation (`snapshot_busy`). Returns a `Status`.
export fn vm_p9_share(len: u32, read_only: u32) u32 {
    const h = instance.share orelse return @intFromEnum(Status.no_slot);
    if (len > p9.max_name) return @intFromEnum(Status.too_large);
    if (h.current != null) return @intFromEnum(Status.snapshot_busy);
    return @intFromEnum(if (h.server.share(boot_buffer[0..len], read_only != 0)) Status.ok else Status.no_slot);
}

/// Takes the share of that name away: what the guest has open in it answers with an error.
export fn vm_p9_unshare(len: u32) u32 {
    const h = instance.share orelse return @intFromEnum(Status.no_slot);
    if (len > p9.max_name) return @intFromEnum(Status.too_large);
    if (h.current != null) return @intFromEnum(Status.snapshot_busy);
    h.server.unshare(boot_buffer[0..len]);
    return @intFromEnum(Status.ok);
}

/// The next operation on the shared directory for the host, as a `ShareCall` (its address), or 0
/// if there is none (or the host is still working on one). The host writes the results into it
/// and calls `vm_p9_done`.
export fn vm_p9_next() u32 {
    const h = instance.share orelse return 0;
    const op = instance.shareNext() orelse return 0;
    const data: []const u8 = if (op.kind == .write or op.kind == .xattrwrite) op.in else op.out;
    h.call = .{
        .kind = @intFromEnum(op.kind),
        .flags = op.flags,
        .path = address(op.path.ptr),
        .path_len = @intCast(op.path.len),
        .path2 = address(op.path2.ptr),
        .path2_len = @intCast(op.path2.len),
        .offset = @floatFromInt(op.offset),
        .data = if (data.len > 0) address(data.ptr) else 0,
        .count = op.count,
        .err = 0,
        .n = 0,
        .total = 0,
        .free = 0,
        .now = instance.machine.rtc.millis(0),
        .mode = op.mode,
        .uid = op.uid,
        .gid = op.gid,
        .valid = op.valid,
        .rdev = @floatFromInt(op.rdev),
        .atime = @floatFromInt(op.atime.sec),
        .mtime = @floatFromInt(op.mtime.sec),
        .atime_ns = op.atime.nsec,
        .mtime_ns = op.mtime.nsec,
        .fid = op.fid,
        .attrs = @splat(.{}),
    };
    return address(&h.call);
}

/// The host carried out the operation `vm_p9_next` returned: answers the guest.
export fn vm_p9_done() void {
    const h = instance.share orelse return;
    const c = &h.call;
    const op = &h.server.op;
    op.err = c.err;
    op.n = c.n;
    op.total = toU64(c.total);
    op.free = toU64(c.free);
    for (&op.attrs, &c.attrs) |*a, ca| {
        a.* = .{
            .kind = switch (ca.kind) {
                1 => .file,
                2 => .dir,
                3 => .symlink,
                4 => .special,
                else => .none,
            },
            .mode = ca.mode,
            .uid = ca.uid,
            .gid = ca.gid,
            .rdev = toU64(ca.rdev),
            .size = toU64(ca.size),
            .atime = .{ .sec = toU64(ca.atime), .nsec = ca.atime_ns },
            .mtime = .{ .sec = toU64(ca.mtime), .nsec = ca.mtime_ns },
            .ctime = .{ .sec = toU64(ca.ctime), .nsec = ca.ctime_ns },
            .nlink = ca.nlink,
            .ino = @as(u64, ca.ino_hi) << 32 | ca.ino_lo,
        };
    }
    instance.shareDone();
}

/// The shared directory's counters by index (mirrored in web/vm.js): 0 requests, 1 operations
/// on the host, 2 errors answered, 3 bytes read, 4 bytes written, 5 fids.
export fn vm_p9_stat(index: u32) u64 {
    const h = instance.share orelse return 0;
    const st = h.server.stats;
    return switch (index) {
        0 => st.requests,
        1 => st.host_ops,
        2 => st.errors,
        3 => st.read_bytes,
        4 => st.written_bytes,
        5 => h.server.fidCount(),
        else => 0,
    };
}

fn address(p: anytype) u32 {
    return @intCast(@intFromPtr(p));
}

fn toU64(x: f64) u64 {
    if (!(x >= 0)) return 0;
    if (x >= 0x1p64) return std.math.maxInt(u64);
    return @intFromFloat(x);
}

/// Gives the machine its display: virtio-gpu in the next virtio-mmio slot (before `vm_boot`), with
/// the display mode `width` x `height` and its pool on the engine heap (`gpu_heap_bytes`; with
/// `large`, for modes above 2560x1600, `gpu_large_bytes` more). Returns a `Status`. The page reads the
/// display at `vm_gpu_display`.
export fn vm_gpu_attach(width: u32, height: u32, large: u32) u32 {
    if (instance.gpu != null) return @intFromEnum(Status.no_slot);
    const units: u32 = if (large != 0) gpu.max_units else gpu.base_units;
    if (!gpu.Gpu.fits(width, height, units)) return @intFromEnum(Status.bad_device);
    const bytes = alloc(@sizeOf(GpuHost), 64) orelse return @intFromEnum(Status.bad_ram);
    const h: *GpuHost = @ptrCast(@alignCast(bytes.ptr));
    h.pool = @alignCast(alloc(units * gpu.unit, 64) orelse return @intFromEnum(Status.bad_ram));
    h.display = .{ .pool = address(h.pool.ptr) };
    if (!instance.attachGpu(h, width, height)) return @intFromEnum(Status.no_slot);
    return @intFromEnum(Status.ok);
}

/// What `vm_gpu_virgl` takes from the engine heap (web/vm.js `layout` reserves this much more when
/// the display is 3D).
pub const virgl_heap_bytes = 9 << 20;

/// The display's 3D side and its ring to the page's renderer (virgl.zig).
pub const VirglHost = struct {
    ring: virgl.Ring,
    state: virgl.Virgl,
};

comptime {
    std.debug.assert(@sizeOf(VirglHost) + 64 <= virgl_heap_bytes);
}

/// Makes the display 3D-capable (after `vm_gpu_attach`, before `vm_boot`; not in check mode, whose
/// reference device couldn't follow the renderer): `kinds` bit 0 OpenGL (virgl), bit 1 Vulkan
/// (venus), which also takes the `window_pages` wasm pages right after the RAM as the device's
/// host-visible window (virgl.zig). Returns a `Status`; the page's renderer reads the ring at
/// `vm_gpu_ring`.
export fn vm_gpu_virgl(kinds: u32, window_pages: u32) u32 {
    if (instance.gpu == null or instance.check != null or instance.virgl != null) return @intFromEnum(Status.bad_device);
    if (kinds == 0 or kinds > 3) return @intFromEnum(Status.bad_device);
    const venus = kinds & 2 != 0;
    if (venus != (window_pages != 0)) return @intFromEnum(Status.bad_device);
    const m = &instance.machine;
    const ram = m.bus.ram;
    var window_len: usize = 0;
    if (venus) {
        const ram_page: u32 = @intCast(@intFromPtr(ram.ptr) / wasm_page);
        const first = ram_page + @as(u32, @intCast(ram.len / wasm_page));
        if (!inMemory(first, window_pages)) return @intFromEnum(Status.bad_ram);
        window_len = @as(usize, window_pages) * wasm_page;
        // The code map covers the window too (vm/machine.zig `Bus.window`); nothing ran yet.
        const code_pages = alloc(machine.CodeMap.len(ram.len + window_len), 16) orelse return @intFromEnum(Status.bad_ram);
        @memset(code_pages, 0);
        m.code.pages = code_pages;
        m.bus.window = window_len;
    }
    const bytes = alloc(@sizeOf(VirglHost), 64) orelse return @intFromEnum(Status.bad_ram);
    const h: *VirglHost = @ptrCast(@alignCast(bytes.ptr));
    h.state.init(&h.ring, .{ .gl = kinds & 1 != 0, .venus = venus }, machine.ram_base + ram.len, window_len);
    instance.virgl = h;
    locked(&instance.machine, gpu.Gpu.attachVirgl, .{ &instance.machine.gpu, &h.state });
    return @intFromEnum(Status.ok);
}

/// The 3D side's ring (virgl.zig `Ring`, its address), or 0 without one.
export fn vm_gpu_ring() u32 {
    const h = instance.virgl orelse return 0;
    return address(&h.ring);
}

/// Hands back the 3D commands the renderer is done with, and goes on with the queue if it waited
/// for room in the ring (gpu.zig `poll`). vCPU 0's worker calls it after every slice.
export fn vm_gpu_poll() void {
    if (instance.virgl == null) return;
    locked(&instance.machine, gpu.Gpu.poll, .{&instance.machine.gpu});
}

/// The display as the page reads it (gpu.zig `Display`, its address), or 0 without one.
export fn vm_gpu_display() u32 {
    const h = instance.gpu orelse return 0;
    return address(&h.display);
}

/// Changes the display mode: the guest's driver is told and picks it up. Returns a `Status`.
export fn vm_gpu_resize(width: u32, height: u32) u32 {
    if (instance.gpu == null) return @intFromEnum(Status.no_slot);
    if (!instance.gpuResize(width, height)) return @intFromEnum(Status.bad_device);
    return @intFromEnum(Status.ok);
}

/// Plugs the display in again if a resize unplugged it (the guest didn't let go of it). Returns 1
/// if it did, else 0.
export fn vm_gpu_reconnect() u32 {
    if (instance.gpu == null) return 0;
    return @intFromBool(instance.gpuReconnect());
}

/// The display's counters by index (mirrored in web/vm.js): 0 commands, 1 errors answered,
/// 2 transfers, 3 bytes transferred, 4 flushes, 5 cursor updates, 6 resources, 7 pool units in use,
/// 8 where a resize's replug is (0 none, 1 unplugged, 2 the guest read that); with the 3D side
/// (virgl.zig): 9 command streams, 10 their bytes, 11 3D transfers, 12 replies held for the
/// renderer, 13 times the queue waited for room in the ring.
export fn vm_gpu_stat(index: u32) u64 {
    if (instance.gpu == null) return 0;
    const g = &instance.machine.gpu;
    const st = g.stats;
    return switch (index) {
        0 => st.commands,
        1 => st.errors,
        2 => st.transfers,
        3 => st.transfer_bytes,
        4 => st.flushes,
        5 => st.cursor_updates,
        6 => g.count(),
        7 => g.unitsUsed(),
        8 => @intFromEnum(g.replug),
        9 => if (g.virgl) |v| v.stats.submits else 0,
        10 => if (g.virgl) |v| v.stats.submit_bytes else 0,
        11 => if (g.virgl) |v| v.stats.transfers else 0,
        12 => if (g.virgl) |v| v.stats.held else 0,
        13 => if (g.virgl) |v| v.stats.stalls else 0,
        else => 0,
    };
}

/// Gives the machine an input device of `kind` (0 keyboard, 1 tablet, 2 mouse): virtio-input in the
/// next virtio-mmio slot (before `vm_boot`). Returns its index, or 0xffffffff if there are
/// `machine.max_inputs` already, no slot is left or there's no such kind.
export fn vm_input_attach(kind: u32) u32 {
    if (kind > @intFromEnum(input.Kind.mouse)) return std.math.maxInt(u32);
    return instance.attachInput(@enumFromInt(kind)) orelse std.math.maxInt(u32);
}

/// Where JS puts events for `vm_input_send` (struct virtio_input_event: u16 type, u16 code, u32
/// value), and how many fit.
var input_events: [input.ring_capacity]input.Event = undefined;

export fn vm_input_buffer() u32 {
    return address(&input_events);
}

export fn vm_input_capacity() u32 {
    return input_events.len;
}

/// Hands the first `n` events of the input buffer, a batch ending with a SYN_REPORT, to input
/// device `index`: 1 if it took them, 0 if they were dropped (the driver isn't ready, or its ring
/// is full).
export fn vm_input_send(index: u32, n: u32) u32 {
    return @intFromBool(instance.inputSend(index, input_events[0..@min(n, input_events.len)]));
}

/// Input device `index`'s counters (mirrored in web/vm.js): 0 events taken, 1 delivered,
/// 2 dropped, 3 waiting, 4 status buffers.
export fn vm_input_stat(index: u32, which: u32) u64 {
    if (index >= instance.machine.n_inputs) return 0;
    const i = &instance.machine.inputs[index];
    return switch (which) {
        0 => i.stats.events,
        1 => i.stats.delivered,
        2 => i.stats.dropped,
        3 => i.waiting(),
        4 => i.stats.status,
        else => 0,
    };
}

/// The WebSocket to the Wisp server is open (a new one: any earlier streams are gone).
export fn vm_net_open() void {
    if (instance.net) |h| h.stack.wispOpen();
}

/// The WebSocket closed: the guest's connections are reset.
export fn vm_net_close() void {
    if (instance.net) |h| h.stack.wispClosed();
}

/// Where JS copies a message from the Wisp server for `vm_net_input`, and how much fits.
export fn vm_net_input_buffer() u32 {
    const h = instance.net orelse return 0;
    return @intCast(@intFromPtr(&h.input));
}

export fn vm_net_input_capacity() u32 {
    const h = instance.net orelse return 0;
    return h.input.len;
}

/// Handles the message of `len` bytes in the input buffer: 0 taken, 1 held (a DATA packet its
/// connection has no room for: offer it again after a `vm_net_poll`, and the stream's later
/// DATA, SHUTDOWN and CLOSE packets only after it), 2 the server broke the protocol (close the
/// WebSocket).
export fn vm_net_input(len: u32) u32 {
    const h = instance.net orelse return @intFromEnum(nat.Feed.accepted);
    return @intFromEnum(h.stack.wispInput(h.input[0..@min(len, h.input.len)]));
}

/// Opens a TCP connection into the guest, to its port `port`, for the stream `id` the host picked
/// (its top bit set, not in use): the host's packets for it go through `vm_net_input`, the engine's
/// come with the outbox (wisp/client.zig says which). `window`: how many DATA packets the engine
/// may send on it at first. 0 taken, 1 the outbox is full (try again after a `vm_net_poll` and
/// `vm_net_output_done`), 2 a bad id or port.
export fn vm_net_connect(id: u32, port: u32, window: u32) u32 {
    const h = instance.net orelse return @intFromEnum(nat.Feed.accepted);
    return @intFromEnum(h.stack.connectGuest(id, std.math.cast(u16, port) orelse 0, window));
}

/// How many bytes of DATA the stream `id` takes now (a held packet is worth offering again only
/// once its connection has room for it); the most there is for anything but a TCP stream.
export fn vm_net_room(id: u32) u32 {
    const h = instance.net orelse return 0;
    return @intCast(@min(h.stack.roomFor(id), std.math.maxInt(u32)));
}

/// Moves frames between the network card and the stack and runs its timers at host time
/// `now_ms` (milliseconds on a monotonic clock), on vCPU 0's worker. Returns the bytes waiting
/// in the outbox (`vm_net_output`).
export fn vm_net_poll(now_ms: f64) u32 {
    const h = instance.net orelse return 0;
    instance.netPoll(@intFromFloat(@max(now_ms, 0)));
    return @intCast(h.stack.client.outbox().len);
}

/// The outbox: the Wisp messages to send, each a little-endian u32 length and that many bytes.
/// `vm_net_output_done` empties it once JS has sent them.
export fn vm_net_output() u32 {
    const h = instance.net orelse return 0;
    return @intCast(@intFromPtr(h.stack.client.outbox().ptr));
}

export fn vm_net_output_done() void {
    if (instance.net) |h| h.stack.client.drained();
}

/// The network's state and counters by index (mirrored in web/vm.js): 0 the Wisp state (0 no
/// connection, 1 handshake, 2 ready), 1 the Wisp version, 2 open streams, 3 TCP connections,
/// 4 UDP flows, 5 frames from the guest, 6 frames to it, 7 bytes from it, 8 bytes to it,
/// 9 frames dropped, 10 TCP connections opened, 11 UDP flows opened, 12 bytes to the remotes,
/// 13 bytes from them, 14 messages held, 15 ICMP echo flows, 16 ICMP flows opened, 17 the Wisp
/// extensions of wasm-vm's in use (1 half-close, 2 ICMP to IPv4, 4 ICMP to IPv6, 8 downlink
/// half-close, 16 ICMP errors, 32 downlink flow control, 64 TCP ICMP errors), 18 connections into
/// the guest that it took.
export fn vm_net_stat(index: u32) u64 {
    const h = instance.net orelse return 0;
    const s = &h.stack;
    const st = s.stats;
    return switch (index) {
        0 => @intFromEnum(s.client.state),
        1 => @intFromEnum(s.client.version),
        2 => s.client.live,
        3 => s.counts().tcp,
        4 => s.counts().udp,
        5 => st.frames_in,
        6 => st.frames_out,
        7 => st.bytes_in,
        8 => st.bytes_out,
        9 => st.dropped,
        10 => st.tcp_opened,
        11 => st.udp_opened,
        12 => st.up,
        13 => st.down,
        14 => st.held,
        15 => s.counts().icmp,
        16 => st.icmp_opened,
        17 => @as(u64, @intFromBool(s.client.half_close)) | @as(u64, s.client.icmp) << 1 |
            @as(u64, @intFromBool(s.client.downlink_half_close)) << 3 | @as(u64, @intFromBool(s.client.icmp_errors)) << 4 |
            @as(u64, @intFromBool(s.client.credit)) << 5 | @as(u64, @intFromBool(s.client.tcp_icmp_errors)) << 6,
        18 => st.tcp_inbound,
        else => 0,
    };
}

/// Where snapshots are built and loaded (vm/snapshot.zig): the header and the sections, then
/// scratch space and the extents.
var snapshot_buffer: [8 << 20]u8 align(16) = undefined;
var snapshot_len: usize = 0;
var snapshot_extents: []const snap.Extent = &.{};
var snapshot_text: [512]u8 = undefined;
var snapshot_text_len: usize = 0;

comptime {
    // Which snapshots this build loads, as an export's name: the page reads it off the compiled
    // module, without a memory for an instance (web/snapshot.js `engineState`).
    if (is_wasm) @export(&version, .{ .name = std.fmt.comptimePrint("snapshots:{f}:{d}:{x:0>16}", .{ build_options.version, snap.format_version, snap.layout }) });
}

export fn vm_snapshot_buffer() u32 {
    return address(&snapshot_buffer);
}

export fn vm_snapshot_capacity() u32 {
    return snapshot_buffer.len;
}

/// Saves the machine, between run slices of every vCPU, with the page's clock at `now_ms` and the
/// 32-byte image id at `vm_boot_buffer`. Returns a `Status`. On success the snapshot buffer holds
/// its first `vm_snapshot_len` bytes, and `vm_snapshot_extents` says where the rest is (the
/// snapshot's data, from the header's data offset on). In check mode `snapshot_diverged` comes with
/// the difference in `vm_snapshot_text`.
export fn vm_snapshot_save(now_ms: f64) u32 {
    snapshot_extents = &.{};
    var why: std.Io.Writer = .fixed(&snapshot_text);
    defer snapshot_text_len = why.end;
    if (instance.virgl != null) {
        why.writeAll("the 3D display's renderer (gpu=virgl) has state a snapshot can't keep") catch {};
        return @intFromEnum(Status.snapshot_unsupported);
    }
    const saved = instance.snapshot(boot_buffer[0..32].*, now_ms, &snapshot_buffer, &why) catch |err| return @intFromEnum(switch (err) {
        error.Diverged => Status.snapshot_diverged,
        error.Busy => Status.snapshot_busy,
        error.NoSpace, error.Corrupt => Status.snapshot_too_large,
    });
    snapshot_len = saved.len;
    snapshot_extents = saved.extents;
    return @intFromEnum(Status.ok);
}

export fn vm_snapshot_len() u32 {
    return @intCast(snapshot_len);
}

/// The extents (vm/snapshot.zig `Extent`: address and length as f64) of the last save or load, and
/// how many there are.
export fn vm_snapshot_extents() u32 {
    return address(snapshot_extents.ptr);
}

export fn vm_snapshot_n_extents() u32 {
    return @intCast(snapshot_extents.len);
}

/// Loads the snapshot whose first `len` bytes (its header and sections) are in the snapshot buffer,
/// with the 32-byte image id at `vm_boot_buffer`, into the machine set up for it (devices attached,
/// before `vm_boot` and before any vCPU ran). Returns a `Status` (`vm_snapshot_text` says why on
/// a mismatch). Then JS reads the snapshot's data into the extents, and calls `vm_snapshot_loaded`.
export fn vm_snapshot_load(len: u32) u32 {
    snapshot_extents = &.{};
    var why: std.Io.Writer = .fixed(&snapshot_text);
    defer snapshot_text_len = why.end;
    const n = @min(len, snapshot_buffer.len);
    const out = snapshot_buffer[std.mem.alignForward(usize, n, 16)..];
    snapshot_extents = instance.restore(boot_buffer[0..32].*, snapshot_buffer[0..n], out, &why) catch |err| return @intFromEnum(switch (err) {
        error.Mismatch => Status.snapshot_mismatch,
        error.NoSpace, error.Corrupt => Status.snapshot_corrupt,
    });
    return @intFromEnum(Status.ok);
}

/// The snapshot's data is in place: the machine can run.
export fn vm_snapshot_loaded() void {
    instance.restored();
}

/// After a resume (`vm_snapshot_loaded`): a new VM generation ID, the 16 bytes at `vm_boot_buffer`,
/// and its interrupt.
export fn vm_renew_generation() void {
    instance.renewGeneration(boot_buffer[0..16].*);
}

export fn vm_snapshot_text() u32 {
    return address(&snapshot_text);
}

export fn vm_snapshot_text_len() u32 {
    return @intCast(snapshot_text_len);
}

/// Sets the real-time clock (PL031): the host's time in seconds since the epoch (with a fraction,
/// to the millisecond) when the counter was zero (for the page, its time origin), on both machines
/// in check mode.
export fn vm_set_rtc(epoch_seconds: f64) void {
    const epoch_ms: u64 = @intFromFloat(@round(@max(epoch_seconds, 0) * 1000));
    instance.machine.rtc.epoch_ms = epoch_ms;
    if (instance.check) |c| c.machine.rtc.epoch_ms = epoch_ms;
}

/// Gives the machine its extra terminals: virtio-console in the next virtio-mmio slot (before
/// `vm_boot`; not in check mode). 0 on success, else `Status.no_slot`.
export fn vm_console_attach() u32 {
    return if (instance.attachConsole()) 0 else @intFromEnum(Status.no_slot);
}

/// The extra terminals' bytes on their way between JS and the engine (`vm_console_take`,
/// `vm_console_input`): vCPU 0's worker only.
var console_buffer: [console.out_capacity]u8 = undefined;

export fn vm_console_buffer() u32 {
    return address(&console_buffer);
}

export fn vm_console_capacity() u32 {
    return console_buffer.len;
}

/// Takes what the guest wrote to extra terminal `port` (up to the buffer's size) into the buffer;
/// returns how many bytes.
export fn vm_console_take(port: u32) u32 {
    return @intCast(instance.consoleTake(port, &console_buffer));
}

/// Hands the first `len` bytes of the buffer to extra terminal `port`; returns how many it took.
export fn vm_console_input(port: u32, len: u32) u32 {
    return @intCast(instance.consoleInput(port, console_buffer[0..@min(len, console_buffer.len)]));
}

/// Whether a program in the guest has port `port` open, one that isn't a terminal's (its input waits
/// until one does).
export fn vm_console_open(port: u32) u32 {
    return @intFromBool(instance.consoleOpen(port));
}

/// Gives the machine a sound card: virtio-snd in the next virtio-mmio slot (before `vm_boot`; not in
/// check mode). 0 on success, else `Status.no_slot`.
export fn vm_sound_attach() u32 {
    return if (instance.attachSound()) 0 else @intFromEnum(Status.no_slot);
}

/// Where what the guest plays is (`sound.Ring`), for the page's AudioWorklet.
export fn vm_sound_ring() u32 {
    return address(&instance.machine.sound.ring);
}

/// Where the page puts what the visitor's microphone hears (`sound.Mic`), for its other AudioWorklet; 0
/// for a machine whose card can't record (from a snapshot of before it could).
export fn vm_sound_mic() u32 {
    const s = &instance.machine.sound;
    return if (s.n_streams > sound.record_stream) address(&s.mic) else 0;
}

/// Goes on with what the guest plays and records, at host time `now_ms` (milliseconds on a monotonic
/// clock), on vCPU 0's worker. Returns how many milliseconds later it's to be called again, -1 if it
/// does neither.
export fn vm_sound_poll(now_ms: f64) f64 {
    return instance.soundPoll(now_ms) orelse -1;
}

/// Where JS puts terminal input for `vm_uart_input`.
var input_buffer: [Pl011.rx_capacity]u8 = undefined;

export fn vm_uart_input_buffer() u32 {
    return @intCast(@intFromPtr(&input_buffer));
}

/// Queues the first `len` bytes of the input buffer for the PL011's receive FIFO; returns how
/// many it took (the rest has to wait until the guest read some).
export fn vm_uart_input(len: u32) u32 {
    return @intCast(instance.uartInput(input_buffer[0..@min(len, input_buffer.len)]));
}

/// Takes the PL011 output since the last take (by any vCPU) into vCPU `cpu`'s buffer at
/// `vm_uart_buffer(cpu)` and returns its length; `vm_uart_at(cpu)` is where it starts in the
/// whole output. JS copies the bytes out before the vCPU's next `vm_run`.
export fn vm_uart_take(cpu: u32) u32 {
    return @intCast(instance.takeUart(cpu).len);
}

export fn vm_uart_buffer(cpu: u32) u32 {
    return @intCast(@intFromPtr(&instance.cpus[cpu].uart));
}

export fn vm_uart_at(cpu: u32) u64 {
    return instance.cpus[cpu].uart_at;
}

comptime {
    // web/vm.js names the stop reasons by these numbers.
    const tags = std.meta.tags(std.meta.Tag(machine.Stop));
    for (.{ "budget", "self_loop", "exception_loop", "bus_error", "divergence", "idle", "poweroff", "reset", "host" }, tags) |name, tag| {
        std.debug.assert(std.mem.eql(u8, name, @tagName(tag)));
    }
}

test {
    _ = @import("boot/elf.zig");
    _ = @import("boot/image.zig");
    _ = @import("boot/disk.zig");
    _ = @import("boot/gpt.zig");
    _ = @import("boot/mbr.zig");
    _ = @import("boot/bootcfg.zig");
    _ = @import("boot/loader.zig");
    _ = @import("boot/btrfs.zig");
    _ = @import("cpu/exclusive.zig");
    _ = @import("cpu/atomic.zig");
    _ = @import("cpu/crc32.zig");
    _ = @import("dev/gic.zig");
    _ = @import("dev/psci.zig");
    _ = @import("dev/timer.zig");
    _ = @import("vm/dtb.zig");
    _ = @import("cpu/a64/decode.zig");
    _ = @import("cpu/a64/lower_sys.zig");
    _ = @import("cpu/a64/lower_fp.zig");
    _ = @import("cpu/a64/simd.zig");
    _ = @import("cpu/fp_fast.zig");
    _ = @import("cpu/fp.zig");
    _ = @import("cpu/exception.zig");
    _ = @import("cpu/mmu.zig");
    _ = @import("cpu/sysreg.zig");
    _ = @import("cpu/tlb.zig");
    _ = @import("cpu/a64/lower_int.zig");
    _ = @import("cpu/a64/lower_mem.zig");
    _ = @import("cpu/a64/tests.zig");
    _ = @import("cpu/a64/tests_simd.zig");
    _ = @import("dev/pl011.zig");
    _ = @import("dev/pl031.zig");
    _ = @import("dev/vmgenid.zig");
    _ = @import("dev/virtio/queue.zig");
    _ = @import("dev/virtio/mmio.zig");
    _ = blk;
    _ = scsi;
    _ = virtio_net;
    _ = gpu;
    _ = @import("dev/virtio/virgl.zig");
    _ = input;
    _ = console;
    _ = sound;
    _ = @import("dev/virtio/p9.zig");
    _ = @import("dev/virtio/p9_test.zig");
    _ = @import("net/ring.zig");
    _ = @import("net/eth.zig");
    _ = @import("net/ipv4.zig");
    _ = @import("net/ipv6.zig");
    _ = @import("net/ndp.zig");
    _ = @import("net/arp.zig");
    _ = @import("net/udp.zig");
    _ = @import("net/dhcp.zig");
    _ = @import("net/tcp.zig");
    _ = nat;
    _ = @import("net/nat_test.zig");
    _ = @import("ir/block_cache.zig");
    _ = @import("ir/interp.zig");
    _ = @import("ir/ir.zig");
    _ = @import("jit/emit.zig");
    _ = @import("jit/emit_simd.zig");
    _ = @import("jit/module.zig");
    _ = @import("jit/validate.zig");
    _ = @import("vm/check.zig");
    _ = @import("vm/inorder.zig");
    _ = snap;
    _ = @import("vm/trace.zig");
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

/// A `Vm` with RAM and vCPUs from the test allocator.
const TestVm = struct {
    vm: *Vm,
    ram: []u8,
    code_pages: []u8,
    cpus: []*Cpu,

    fn create(gpa: std.mem.Allocator, ram_size: usize, n_cpus: u32) !TestVm {
        const vm = try gpa.create(Vm);
        errdefer gpa.destroy(vm);
        const ram = try createRam(gpa, ram_size);
        errdefer freeRam(gpa, ram);
        const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
        errdefer gpa.free(code_pages);
        const cpus = try gpa.alloc(*Cpu, n_cpus);
        errdefer gpa.free(cpus);
        for (cpus, 0..) |*c, i| {
            errdefer for (cpus[0..i]) |o| gpa.destroy(o);
            c.* = try gpa.create(Cpu);
        }
        vm.init(ram, code_pages, cpus);
        return .{ .vm = vm, .ram = ram, .code_pages = code_pages, .cpus = cpus };
    }

    /// Turns on check mode, with the reference machine's RAM from `gpa` (`destroyCheck` frees it).
    fn checkMode(t: TestVm, gpa: std.mem.Allocator) !*Check {
        const c = try gpa.create(Check);
        errdefer gpa.destroy(c);
        const ram = try gpa.alloc(u8, t.ram.len);
        errdefer gpa.free(ram);
        const code_pages = try gpa.alloc(u8, machine.CodeMap.len(ram.len));
        c.init(&t.vm.machine, ram, code_pages, &t.vm.uart_out);
        t.vm.check = c;
        c.reset(&t.vm.machine, t.vm.cpuState(0));
        return c;
    }

    fn destroyCheck(t: TestVm, gpa: std.mem.Allocator, c: *Check) void {
        t.vm.check = null;
        gpa.free(c.machine.code.pages);
        gpa.free(c.machine.bus.ram);
        gpa.destroy(c);
    }

    fn destroy(t: TestVm, gpa: std.mem.Allocator) void {
        for (t.cpus) |c| gpa.destroy(c);
        gpa.free(t.cpus);
        gpa.free(t.code_pages);
        freeRam(gpa, t.ram);
        gpa.destroy(t.vm);
    }

    /// Zeroed. Gigabytes come straight from the system: only the pages that a test touches cost
    /// memory (`Allocator.alloc` writes to all of them).
    fn createRam(gpa: std.mem.Allocator, len: usize) ![]u8 {
        if (len >= big) return (std.heap.page_allocator.rawAlloc(len, .fromByteUnits(std.heap.page_size_min), @returnAddress()) orelse return error.OutOfMemory)[0..len];
        const ram = try gpa.alloc(u8, len);
        @memset(ram, 0);
        return ram;
    }

    fn freeRam(gpa: std.mem.Allocator, ram: []u8) void {
        if (ram.len < big) return gpa.free(ram);
        std.heap.page_allocator.rawFree(ram, .fromByteUnits(std.heap.page_size_min), @returnAddress());
    }

    const big = 1 << 30;
};

test Vm {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;

    // The worker's loop: load from a buffer, run in small slices, drain the UART after each.
    try t.loadElf(@embedFile("hello.elf"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var slices: u32 = 0;
    const stop = while (true) : (slices += 1) {
        const stop = t.run(0, 10, 0);
        try out.appendSlice(gpa, t.takeUart(0));
        if (stop != .budget) break stop;
    };
    try std.testing.expectEqual(machine.Stop.self_loop, stop);
    try std.testing.expectEqualStrings("hello\n", out.items);
    try std.testing.expect(slices > 1);
    try std.testing.expect(t.cpuState(0).insns >= 10 * slices);
    try std.testing.expectEqualStrings("", t.takeUart(0));
    try std.testing.expectEqual(6, t.cpus[0].uart_at);

    // Loading again starts over.
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expectEqual(0, t.cpuState(0).insns);
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(0, 1000, 0));
    try std.testing.expectEqualStrings("hello\n", t.takeUart(0));

    try std.testing.expectError(error.InvalidElf, t.loadElf("not an elf"));
}

test "Vm boots boot.img like a Linux kernel" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 8 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const ram = tv.ram;

    // What the host does: stage the file at the top of RAM, unpack it, boot.
    const file = @embedFile("boot.img");
    const at = image.stageOffset(ram.len, file.len).?;
    @memcpy(ram[at..][0..file.len], file);
    try t.loadKernel(at, file.len);
    try t.boot("console=ttyAMA0 boot-test", "seed", "");
    try std.testing.expectEqual(machine.ram_base + image.kernel_offset, t.cpuState(0).pc);
    try std.testing.expectEqual(machine.Stop.poweroff, t.run(0, 1_000_000, 0));
    try std.testing.expectEqualStrings("boot ok console=ttyAMA0 boot-test\n", t.takeUart(0));

    // Loaded again on RAM that isn't fresh: the memory between the kernel and the staging area is
    // zeroed too, so the guest finds what it found the first time.
    const end = t.kernel.?.end;
    @memset(ram[end..at], 0xaa);
    @memcpy(ram[at..][0..file.len], file);
    try t.loadKernel(at, file.len);
    try std.testing.expect(std.mem.allEqual(u8, ram[end..], 0));

    // Bare ELFs on one vCPU get no PSCI: HVC is UNDEFINED again.
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expect(!t.machine.psci);
    try std.testing.expectError(error.NotAKernel, t.loadKernel(at, 100));
}

test "Vm with four vCPUs: the others start off, PSCI is on for bare ELFs" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 4);
    defer tv.destroy(gpa);
    const t = tv.vm;
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expect(t.machine.psci);
    try std.testing.expectEqual(machine.Stop.idle, t.run(3, 1000, 0));
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(0, 1000, 0));
    try std.testing.expectEqual(3, machine.cpuIndexOf(t.cpuState(3)));
    try std.testing.expectEqualStrings("hello\n", t.takeUart(2));
    try std.testing.expectEqual(0, t.cpus[2].uart_at);
}

test Status {
    try std.testing.expectEqual(Status.invalid_elf, Status.of(error.InvalidElf));
    try std.testing.expect(!inMemory(0, 1));
    try std.testing.expect(!inMemory(1, 0));
}

test "Vm with a shared directory: requests from the queue, operations for the host, replies" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const h = try gpa.create(ShareHost);
    defer gpa.destroy(h);
    h.server.init();
    h.current = null;
    h.mirror_current = null;
    try std.testing.expect(t.attachShare(h, "tag"));
    try std.testing.expect(!t.attachShare(h, "tag"));
    try std.testing.expectEqual(1, t.machine.virtioSlots());
    try std.testing.expectEqual(null, t.shareNext());

    // What the driver does: a queue, Tversion in one buffer, room for the reply in another.
    const ram = tv.ram;
    const base = machine.ram_base;
    const p = &t.machine.p9;
    p.transport.regs.status = 0xf;
    p.transport.regs.queues[0] = .{ .num = 4, .ready = true, .desc = base + 0x1000, .driver = base + 0x2000, .device = base + 0x3000 };
    const msg = "\x15\x00\x00\x00\x64\xff\xff\x00\x00\x02\x00\x08\x009P2000.L";
    @memcpy(ram[0x4000..][0..msg.len], msg);
    const desc = struct {
        fn f(r: []u8, i: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const at = 0x1000 + 16 * i;
            std.mem.writeInt(u64, r[at..][0..8], addr, .little);
            std.mem.writeInt(u32, r[at + 8 ..][0..4], len, .little);
            std.mem.writeInt(u16, r[at + 12 ..][0..2], flags, .little);
            std.mem.writeInt(u16, r[at + 14 ..][0..2], next, .little);
        }
    }.f;
    desc(ram, 0, base + 0x4000, msg.len, 1, 1);
    desc(ram, 1, base + 0x5000, 64, 2, 0);
    std.mem.writeInt(u16, ram[0x2004..][0..2], 0, .little);
    std.mem.writeInt(u16, ram[0x2002..][0..2], 1, .little);

    // Tversion asks the host to forget its handles, then the reply goes to the driver.
    const op = t.shareNext().?;
    try std.testing.expectEqual(p9.OpKind.forget, op.kind);
    try std.testing.expectEqual(null, t.shareNext());
    t.shareDone();
    try std.testing.expectEqual(1, std.mem.readInt(u16, ram[0x3002..][0..2], .little));
    try std.testing.expectEqual(msg.len, std.mem.readInt(u32, ram[0x3008..][0..4], .little));
    try std.testing.expectEqual(p9.T.version + 1, ram[0x5004]);
    try std.testing.expectEqual(128 << 10, std.mem.readInt(u32, ram[0x5007..][0..4], .little));
    try std.testing.expectEqualStrings("9P2000.L", ram[0x500d..][0..8]);
    try std.testing.expectEqual(null, t.shareNext());
}

test "Vm with a display and input devices: slots in order, commands from the queue, events" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const h = try gpa.create(GpuHost);
    defer gpa.destroy(h);
    h.* = .{ .display = .{}, .pool = try gpa.alignedAlloc(u8, .@"16", gpu.base_units * gpu.unit) };
    defer gpa.free(h.pool);
    try std.testing.expect(t.attachGpu(h, 800, 600));
    try std.testing.expect(!t.attachGpu(h, 800, 600));
    try std.testing.expectEqual(0, t.attachInput(.keyboard));
    try std.testing.expectEqual(1, t.attachInput(.tablet));
    try std.testing.expectEqual(2, t.attachInput(.mouse));
    try std.testing.expectEqual(null, t.attachInput(.mouse));
    try std.testing.expectEqual(4, t.machine.virtioSlots());
    try std.testing.expectEqual(machine.virtio_irq + 2, t.machine.inputs[1].transport.irq);
    try std.testing.expectEqual(input.Kind.tablet, t.machine.inputs[1].kind);
    try std.testing.expectEqual(.{ 800, 600 }, .{ h.display.mode_width, h.display.mode_height });

    // What the driver does: the control queue, a command and its data in readable buffers, the
    // reply in a writable one.
    const ram = tv.ram;
    @memset(ram[0..0x10000], 0);
    const base = machine.ram_base;
    const g = &t.machine.gpu;
    g.transport.regs.status = 0xf;
    g.transport.regs.queues[0] = .{ .num = 4, .ready = true, .desc = base + 0x1000, .driver = base + 0x2000, .device = base + 0x3000 };
    const desc = struct {
        fn f(r: []u8, i: usize, addr: u64, len: u32, flags: u16, next: u16) void {
            const at = 0x1000 + 16 * i;
            std.mem.writeInt(u64, r[at..][0..8], addr, .little);
            std.mem.writeInt(u32, r[at + 8 ..][0..4], len, .little);
            std.mem.writeInt(u16, r[at + 12 ..][0..2], flags, .little);
            std.mem.writeInt(u16, r[at + 14 ..][0..2], next, .little);
        }
    }.f;
    const send = struct {
        fn f(vm: *Vm, r: []u8, kind: u32, body: []const u32, data: []const u8) u32 {
            @memset(r[0x4000..0x4100], 0);
            std.mem.writeInt(u32, r[0x4000..][0..4], kind, .little);
            for (body, 0..) |v, i| std.mem.writeInt(u32, r[0x4000 + gpu.hdr_len + 4 * i ..][0..4], v, .little);
            @memcpy(r[0x4100..][0..data.len], data);
            const b = machine.ram_base;
            desc(r, 0, b + 0x4000, @intCast(gpu.hdr_len + 4 * body.len), 1, 1);
            if (data.len > 0) desc(r, 1, b + 0x4100, @intCast(data.len), 1, 2);
            desc(r, if (data.len > 0) 2 else 1, b + 0x5000, gpu.hdr_len, 2, 0);
            const idx = std.mem.readInt(u16, r[0x2002..][0..2], .little);
            std.mem.writeInt(u16, r[0x2004 + 2 * @as(usize, idx % 4) ..][0..2], 0, .little);
            std.mem.writeInt(u16, r[0x2002..][0..2], idx +% 1, .little);
            // The notification carries it out at once.
            _ = vm.machine.bus.write(machine.virtio_base + 0x050, .b32, 0, 0);
            return std.mem.readInt(u32, r[0x5000..][0..4], .little);
        }
    }.f;
    // Two pixels, B G R X, and a 2 x 1 resource with them as its backing.
    @memcpy(ram[0x6000..0x6008], &[_]u8{ 1, 2, 3, 0, 4, 5, 6, 0 });
    var entry: [16]u8 = @splat(0);
    std.mem.writeInt(u64, entry[0..8], base + 0x6000, .little);
    std.mem.writeInt(u32, entry[8..12], 8, .little);
    try std.testing.expectEqual(gpu.Resp.ok_nodata, send(t, ram, gpu.Cmd.resource_create_2d, &.{ 1, 2, 2, 1 }, &.{}));
    try std.testing.expectEqual(gpu.Resp.ok_nodata, send(t, ram, gpu.Cmd.resource_attach_backing, &.{ 1, 1 }, &entry));
    try std.testing.expectEqual(gpu.Resp.ok_nodata, send(t, ram, gpu.Cmd.transfer_to_host_2d, &.{ 0, 0, 2, 1, 0, 0, 1 }, &.{}));
    try std.testing.expectEqual(gpu.Resp.ok_nodata, send(t, ram, gpu.Cmd.set_scanout, &.{ 0, 0, 2, 1, 0, 1 }, &.{}));
    try std.testing.expectEqual(1, h.display.enabled);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0xff, 6, 5, 4, 0xff }, h.pool[h.display.pixels..][0..8]);
    try std.testing.expectEqual(4, g.stats.commands);

    // The page resizes the display.
    try std.testing.expect(t.gpuResize(1280, 720));
    try std.testing.expect(!t.gpuResize(1, 720));
    // (Above 2560x1600 only with the large pool.)
    try std.testing.expect(!t.gpuResize(3840, 2160));
    try std.testing.expectEqual(gpu.event_display, g.events);

    // Events for the tablet: dropped until its driver is ready, then into its buffer.
    const tablet = &t.machine.inputs[1];
    const move = [_]input.Event{ .{ .type = input.ev_abs, .code = input.abs_x, .value = 100 }, .{ .type = input.ev_syn, .code = 0, .value = 0 } };
    try std.testing.expect(!t.inputSend(1, &move));
    try std.testing.expect(!t.inputSend(3, &move));
    tablet.transport.regs.status = 0xf;
    tablet.transport.regs.queues[0] = .{ .num = 4, .ready = true, .desc = base + 0x7000, .driver = base + 0x7800, .device = base + 0x7c00 };
    try std.testing.expect(t.inputSend(1, &move));
    try std.testing.expectEqual(2, tablet.waiting());
}

test "Vm snapshot: a program waiting for input resumes on a new machine" {
    const gpa = std.testing.allocator;
    const a = try TestVm.create(gpa, 1 << 20, 1);
    defer a.destroy(gpa);
    try a.vm.loadElf(@embedFile("uart.elf"));
    // It asks for a line and waits for its interrupt in WFI.
    try std.testing.expectEqual(machine.Stop.idle, a.vm.run(0, 10_000_000, 0));
    try std.testing.expectEqualStrings("uart ready\n", a.vm.takeUart(0));
    const buf = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    defer gpa.free(buf);
    const id: [32]u8 = @splat(7);
    var why_buf: [256]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    const saved = try a.vm.snapshot(id, 5, buf, &why);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    for (saved.extents) |e| {
        const p: [*]const u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
        try data.appendSlice(gpa, p[0..@intFromFloat(e.len)]);
    }
    const bytes = try gpa.dupe(u8, buf[0..saved.len]);
    defer gpa.free(bytes);

    const b = try TestVm.create(gpa, 1 << 20, 1);
    defer b.destroy(gpa);
    // Another image's snapshot isn't taken.
    try std.testing.expectError(error.Mismatch, b.vm.restore(@splat(8), bytes, buf, &why));
    const extents = try b.vm.restore(id, bytes, buf, &why);
    var at: usize = 0;
    for (extents) |e| {
        const p: [*]u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
        const len: usize = @intFromFloat(e.len);
        @memcpy(p[0..len], data.items[at..][0..len]);
        at += len;
    }
    b.vm.restored();
    try std.testing.expectEqualSlices(u8, a.ram, b.ram);
    try std.testing.expectEqual(6, b.vm.uartInput("hello\n"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var now: u64 = 0;
    const stop = while (true) : (now += 1000) {
        const stop = b.vm.run(0, 100_000, now);
        try out.appendSlice(gpa, b.vm.takeUart(0));
        if (stop != .budget and stop != .idle) break stop;
    };
    try std.testing.expectEqual(machine.Stop.self_loop, stop);
    try std.testing.expectEqualStrings("uart got hello\nuart ok\n", out.items);
}

/// A split virtqueue in a test's RAM: the descriptor table at `table`, the available ring at
/// `table + 0x1000` and the used ring at `table + 0x2000` (RAM offsets).
const TestQueue = struct {
    ram: []u8,
    table: usize,

    fn setUp(q: TestQueue, regs: *@import("dev/virtio/queue.zig").Queue) void {
        @memset(q.ram[q.table..][0..0x3000], 0);
        const base = machine.ram_base;
        regs.* = .{ .num = 16, .ready = true, .desc = base + q.table, .driver = base + q.table + 0x1000, .device = base + q.table + 0x2000 };
    }

    fn desc(q: TestQueue, i: u16, offset: usize, len: u32, flags: u16, next: u16) void {
        const at = q.table + 16 * @as(usize, i);
        std.mem.writeInt(u64, q.ram[at..][0..8], machine.ram_base + offset, .little);
        std.mem.writeInt(u32, q.ram[at + 8 ..][0..4], len, .little);
        std.mem.writeInt(u16, q.ram[at + 12 ..][0..2], flags, .little);
        std.mem.writeInt(u16, q.ram[at + 14 ..][0..2], next, .little);
    }

    /// Makes the chain at `head` available.
    fn offer(q: TestQueue, head: u16) void {
        const avail = q.table + 0x1000;
        const idx = std.mem.readInt(u16, q.ram[avail + 2 ..][0..2], .little);
        std.mem.writeInt(u16, q.ram[avail + 4 + 2 * @as(usize, idx % 16) ..][0..2], head, .little);
        std.mem.writeInt(u16, q.ram[avail + 2 ..][0..2], idx +% 1, .little);
    }

    /// The used ring's index, and the head of its entry `i`.
    fn used(q: TestQueue) u16 {
        return std.mem.readInt(u16, q.ram[q.table + 0x2002 ..][0..2], .little);
    }

    fn usedHead(q: TestQueue, i: usize) u32 {
        return std.mem.readInt(u32, q.ram[q.table + 0x2004 + 8 * i ..][0..4], .little);
    }
};

test "check mode: a slice waits for the disk's completions, which arrive in the order taken" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const c = try tv.checkMode(gpa);
    defer tv.destroyCheck(gpa, c);
    try std.testing.expectEqual(0, t.attachDisk(2048, false));
    t.setDiskSerial(0, "wasm-vm-2");
    try std.testing.expectEqualSlices(u8, &t.machine.blks[0].serial, &c.machine.blks[0].serial);
    try t.loadElf(@embedFile("hello.elf"));

    // The driver: two reads of a sector each (header, data, status), made available and notified.
    const q: TestQueue = .{ .ram = tv.ram, .table = 0x80000 };
    const b = &t.machine.blks[0];
    q.setUp(&b.transport.regs.queues[0]);
    b.transport.regs.status = 0xf;
    for ([_]u16{ 0, 3 }, 0..) |head, i| {
        const header = 0x90000 + 0x1000 * i;
        std.mem.writeInt(u32, tv.ram[header..][0..4], blk.t_in, .little);
        std.mem.writeInt(u64, tv.ram[header + 8 ..][0..8], i, .little);
        q.desc(head, header, 16, 1, head + 1);
        q.desc(head + 1, header + 0x200, 512, 1 | 2, head + 2);
        q.desc(head + 2, header + 0x800, 1, 2, 0);
        q.offer(head);
    }
    try std.testing.expect(t.machine.bus.write(machine.virtio_base + 0x050, .b32, 0, 0));
    // The reference has the same RAM and device (what the guest's MMIO writes would have done).
    c.reset(&t.machine, t.cpuState(0));
    try std.testing.expectEqual(2, t.blkWaiting(0));

    // Not taken yet, then taken but not completed: no slice starts, and the clock doesn't move.
    try std.testing.expectEqual(machine.Stop.host, t.run(0, 1000, 0));
    const first = t.blkTake(0).?.id;
    const second = t.blkTake(0).?.id;
    try std.testing.expectEqual(machine.Stop.host, t.run(0, 1000, 0));
    try std.testing.expectEqual(0, t.cpuState(0).insns);

    // The second finishes first: it waits for the first.
    @memset(tv.ram[0x91200..][0..512], 0xb2);
    t.blkComplete(0, second, blk.s_ok);
    try std.testing.expectEqual(0, q.used());
    try std.testing.expectEqual(machine.Stop.host, t.run(0, 1000, 0));
    @memset(tv.ram[0x90200..][0..512], 0xa1);
    t.blkComplete(0, first, blk.s_ok);
    try std.testing.expectEqual(2, q.used());
    try std.testing.expectEqual(0, q.usedHead(0));
    try std.testing.expectEqual(3, q.usedHead(1));
    // The reference got the same, data included.
    try std.testing.expectEqualSlices(u8, tv.ram[0x80000..0xa0000], c.machine.bus.ram[0x80000..0xa0000]);

    // Nothing owed: the program runs, and the sides agree.
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(0, 100_000, 0));
    try std.testing.expectEqualStrings("hello\n", t.takeUart(0));
    try std.testing.expectEqualStrings("", c.text());
}

test "check mode: an eject while the host reads the CD ends the same on both sides" {
    const gpa = std.testing.allocator;
    // The reference is told of the read, or copies the device that has it already.
    for ([_]bool{ false, true }) |copied| {
        const tv = try TestVm.create(gpa, 1 << 20, 1);
        defer tv.destroy(gpa);
        const t = tv.vm;
        const c = try tv.checkMode(gpa);
        defer tv.destroyCheck(gpa, c);
        try std.testing.expect(t.attachDrives(1));
        try std.testing.expect(t.changeMedium(0, 4000));
        try t.loadElf(@embedFile("hello.elf"));

        const q: TestQueue = .{ .ram = tv.ram, .table = 0x80000 };
        const regs = &t.machine.scsi.transport.regs;
        q.setUp(&regs.queues[2]);
        regs.status = 0xf;
        c.reset(&t.machine, t.cpuState(0));

        // Two reads, of which the host takes the first, then the eject.
        for (0..3) |i| {
            const at = 0x90000 + 0x1000 * i;
            const head: u16 = @intCast(2 * i);
            const request = if (i < 2) scsi.testRead(0, @intCast(4 * i), 1) else scsi.testRequest(0, &.{ 0x1b, 0, 0, 0, 2, 0 });
            for ([_]*machine.Machine{ &t.machine, &c.machine }) |m| {
                const side: TestQueue = .{ .ram = m.bus.ram, .table = q.table };
                @memcpy(side.ram[at..][0..request.len], &request);
                side.desc(head, at, request.len, 1, head + 1);
                side.desc(head + 1, at + 0x200, 108 + 2048, 2, 0);
                side.offer(head);
            }
            if (i == 2) {
                try std.testing.expectEqual(0, t.blkTake(first_drive).?.id & 0xff);
                if (copied) c.reset(&t.machine, t.cpuState(0));
            }
            for ([_]*machine.Machine{ &t.machine, &c.machine }) |m| {
                try std.testing.expect(m.bus.write(machine.virtio_base + 0x050, .b32, 2, 0));
            }
        }
        // The eject, and the read that waited; the other one ends with the old medium's data.
        try std.testing.expectEqual(2, q.used());
        try std.testing.expectEqualSlices(u8, tv.ram, c.machine.bus.ram);
        @memset(tv.ram[0x90200 + 108 ..][0..2048], 0xc5);
        t.blkComplete(first_drive, t.machine.scsi.slots[0].r.id, blk.s_ok);
        try std.testing.expectEqual(3, q.used());
        for ([_]u32{ 4, 2, 0 }, 0..) |head, i| try std.testing.expectEqual(head, q.usedHead(i));
        try std.testing.expectEqualSlices(u8, tv.ram, c.machine.bus.ram);
    }
}

test "check mode: the shared directory's requests are owed until answered" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const c = try tv.checkMode(gpa);
    defer tv.destroyCheck(gpa, c);
    const h = try gpa.create(ShareHost);
    defer gpa.destroy(h);
    h.server.init();
    h.current = null;
    h.mirror_current = null;
    try std.testing.expect(t.attachShare(h, "tag"));
    try t.loadElf(@embedFile("hello.elf"));
    try std.testing.expect(!t.hostOwes());

    // Tversion in one buffer, room for the reply in another.
    const q: TestQueue = .{ .ram = tv.ram, .table = 0x80000 };
    const p = &t.machine.p9;
    q.setUp(&p.transport.regs.queues[0]);
    p.transport.regs.status = 0xf;
    const msg = "\x15\x00\x00\x00\x64\xff\xff\x00\x00\x02\x00\x08\x009P2000.L";
    @memcpy(tv.ram[0x90000..][0..msg.len], msg);
    q.desc(0, 0x90000, msg.len, 1, 1);
    q.desc(1, 0x91000, 64, 2, 0);
    q.offer(0);
    c.reset(&t.machine, t.cpuState(0));

    // Waiting, then being worked on by the host, then answered.
    try std.testing.expect(t.hostOwes());
    try std.testing.expectEqual(machine.Stop.host, t.run(0, 1000, 0));
    try std.testing.expectEqual(p9.OpKind.forget, t.shareNext().?.kind);
    try std.testing.expect(t.hostOwes());
    t.shareDone();
    try std.testing.expectEqual(1, q.used());
    try std.testing.expect(!t.hostOwes());
    try std.testing.expectEqual(machine.Stop.self_loop, t.run(0, 100_000, 0));
    try std.testing.expectEqualStrings("", c.text());
}

test "check mode: the network stack runs on the guest's clock" {
    const gpa = std.testing.allocator;
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const h = try gpa.create(NetHost);
    defer gpa.destroy(h);
    h.stack.init(.{});
    try std.testing.expect(t.attachNet(h));
    t.netPoll(123_456);
    try std.testing.expectEqual(123_456, h.stack.now);

    const c = try tv.checkMode(gpa);
    defer tv.destroyCheck(gpa, c);
    t.cpuState(0).timer.base = 42 * timer.frequency / 1000;
    t.netPoll(999_999);
    try std.testing.expectEqual(42, h.stack.now);
}

/// A snapshot of a test's machine: its header and sections, and its data.
const TestSnapshot = struct {
    head: []u8,
    data: []u8,

    fn take(gpa: std.mem.Allocator, vm: *Vm, buf: []u8, why: *std.Io.Writer) !TestSnapshot {
        const saved = try vm.snapshot(@splat(7), 0, buf, why);
        var data: std.ArrayList(u8) = .empty;
        errdefer data.deinit(gpa);
        for (saved.extents) |e| {
            const p: [*]const u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
            try data.appendSlice(gpa, p[0..@intFromFloat(e.len)]);
        }
        const head = try gpa.dupe(u8, buf[0..saved.len]);
        return .{ .head = head, .data = try data.toOwnedSlice(gpa) };
    }

    fn load(s: TestSnapshot, vm: *Vm, buf: []u8) !void {
        var why_buf: [256]u8 = undefined;
        var why: std.Io.Writer = .fixed(&why_buf);
        const extents = try vm.restore(@splat(7), s.head, buf, &why);
        var at: usize = 0;
        for (extents) |e| {
            const p: [*]u8 = @ptrFromInt(@as(usize, @intFromFloat(e.addr)));
            const len: usize = @intFromFloat(e.len);
            @memcpy(p[0..len], s.data[at..][0..len]);
            at += len;
        }
        vm.restored();
    }

    fn free(s: TestSnapshot, gpa: std.mem.Allocator) void {
        gpa.free(s.head);
        gpa.free(s.data);
    }
};

test "check mode snapshot: the run goes on in lockstep on a new machine, the same as it would have" {
    // The timer test (its interrupts from the virtual clock, WFIs) in slices, snapshotted after a
    // slice that ran out of budget and after one that waited for an interrupt: each resumed run
    // agrees with its reference and ends exactly as the original, at the same instruction.
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    defer gpa.free(buf);
    for ([_]std.meta.Tag(machine.Stop){ .budget, .idle }) |at| {
        const a = try TestVm.create(gpa, 1 << 20, 1);
        defer a.destroy(gpa);
        const ca = try a.checkMode(gpa);
        defer a.destroyCheck(gpa, ca);
        try a.vm.loadElf(@embedFile("timer.elf"));
        var why_buf: [512]u8 = undefined;
        var why: std.Io.Writer = .fixed(&why_buf);
        var snapshot: ?TestSnapshot = null;
        defer if (snapshot) |s| s.free(gpa);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var after: usize = 0; // where the output after the snapshot starts
        var slices: u32 = 0;
        const end = while (true) : (slices += 1) {
            const stop = a.vm.run(0, 5000, 0);
            try out.appendSlice(gpa, a.vm.takeUart(0));
            // With a timer armed, so that skipping ahead to it would show.
            const armed = timer.ticksToNext(a.vm.cpuState(0)) != null;
            if (snapshot == null and slices > 2 and armed and std.meta.activeTag(stop) == at) {
                snapshot = try TestSnapshot.take(gpa, a.vm, buf, &why);
                after = out.items.len;
            }
            if (stop != .budget and stop != .idle) break stop;
        };
        try std.testing.expectEqual(machine.Stop.self_loop, end);
        try std.testing.expect(snapshot != null);
        try std.testing.expectEqualStrings("", ca.text());
        try std.testing.expect(std.mem.endsWith(u8, out.items, "timer ok\n"));

        const b = try TestVm.create(gpa, 1 << 20, 1);
        defer b.destroy(gpa);
        const cb = try b.checkMode(gpa);
        defer b.destroyCheck(gpa, cb);
        try snapshot.?.load(b.vm, buf);
        var resumed: std.ArrayList(u8) = .empty;
        defer resumed.deinit(gpa);
        const stop = while (true) {
            const stop = b.vm.run(0, 5000, 0);
            try resumed.appendSlice(gpa, b.vm.takeUart(0));
            if (stop != .budget and stop != .idle) break stop;
        };
        try std.testing.expectEqual(machine.Stop.self_loop, stop);
        try std.testing.expectEqualStrings("", cb.text());
        try std.testing.expectEqualStrings(out.items[after..], resumed.items);
        try std.testing.expectEqual(a.vm.cpuState(0).insns, b.vm.cpuState(0).insns);
        try std.testing.expectEqual(timer.count(a.vm.cpuState(0)), timer.count(b.vm.cpuState(0)));
    }
}

/// A machine with every device in the middle of something, for the snapshot test below: the guest
/// (ipi.elf on two vCPUs), requests the host has taken and ones it hasn't seen yet in every queue, a
/// 9P session with files and directories open, a display with a scanout, a backing and a cursor.
const BusyVm = struct {
    tv: TestVm,
    share: *ShareHost,
    gpu: *GpuHost,
    /// Where in RAM the queues, their buffers and the backing are: `tables`, `buffers` and `backing`
    /// after this offset.
    base: usize,

    /// Queues of a device at most (virtio-console's).
    const queues = console.n_queues;
    const tables = 0x100000;
    const buffers = 0x230000;
    const backing = 0x3c0000;
    const size = 4 << 20;
    /// The machine's virtio-mmio slots, in order.
    const Slot = enum { blk, scsi, net, p9, gpu, keyboard, tablet, mouse, console, sound };

    comptime {
        const n = queues * std.enums.values(Slot).len;
        std.debug.assert(tables + 0x3000 * n <= buffers and buffers + 0x400 * 16 * n <= backing and backing + 0x5000 <= size);
    }

    fn create(gpa: std.mem.Allocator, base: usize) !BusyVm {
        const tv = try TestVm.create(gpa, base + size, 2);
        errdefer tv.destroy(gpa);
        const share = try gpa.create(ShareHost);
        errdefer gpa.destroy(share);
        share.server.init();
        share.current = null;
        const g = try gpa.create(GpuHost);
        errdefer gpa.destroy(g);
        g.* = .{ .display = .{ .pool = 0x1000 }, .pool = try gpa.alignedAlloc(u8, .@"16", gpu.base_units * gpu.unit) };
        errdefer gpa.free(g.pool);
        const vm = tv.vm;
        try std.testing.expectEqual(0, vm.attachDisk(2048, false));
        try std.testing.expect(vm.attachDrives(2));
        try std.testing.expect(vm.changeMedium(1, 4096));
        try std.testing.expect(vm.machine.attachNet(.{ 2, 0, 0, 0, 0, 1 }));
        try std.testing.expect(vm.attachShare(share, "share"));
        try std.testing.expect(vm.attachGpu(g, 640, 480));
        for (std.enums.values(input.Kind)) |k| _ = vm.attachInput(k).?;
        try std.testing.expect(vm.attachConsole());
        try std.testing.expect(vm.attachSound());
        return .{ .tv = tv, .share = share, .gpu = g, .base = base };
    }

    fn destroy(b: BusyVm, gpa: std.mem.Allocator) void {
        gpa.free(b.gpu.pool);
        gpa.destroy(b.gpu);
        gpa.destroy(b.share);
        b.tv.destroy(gpa);
    }

    fn transport(b: BusyVm, slot: Slot) *@import("dev/virtio/mmio.zig").Transport {
        const m = &b.tv.vm.machine;
        return switch (slot) {
            .blk => &m.blks[0].transport,
            .scsi => &m.scsi.transport,
            .net => &m.net.transport,
            .p9 => &m.p9.transport,
            .gpu => &m.gpu.transport,
            .keyboard, .tablet, .mouse => &m.inputs[@intFromEnum(slot) - @intFromEnum(Slot.keyboard)].transport,
            .console => &m.console.transport,
            .sound => &m.sound.transport,
        };
    }

    /// Queue `i` of a device, in guest RAM.
    fn queue(b: BusyVm, slot: Slot, i: u32) TestQueue {
        return .{ .ram = b.tv.ram, .table = b.base + tables + 0x3000 * (queues * @as(usize, @intFromEnum(slot)) + i) };
    }

    /// The 4 KiB of guest RAM for the data of descriptor `i` of a queue.
    fn buffer(b: BusyVm, slot: Slot, q: u32, i: u16) []u8 {
        return b.tv.ram[b.at(slot, q, i)..][0..0x400];
    }

    fn at(b: BusyVm, slot: Slot, q: u32, i: u16) usize {
        return b.base + buffers + 0x400 * (16 * (queues * @as(usize, @intFromEnum(slot)) + q) + i);
    }

    /// Makes a chain of the descriptors `head` and `head` + 1 available: `out` for the device to read
    /// (in the first), and room for `in` bytes from it.
    fn offer(b: BusyVm, slot: Slot, q: u32, head: u16, out: []const u8, in: u32) void {
        const t = b.queue(slot, q);
        const next = Queue.test_flags.next;
        const write = Queue.test_flags.write;
        @memcpy(b.buffer(slot, q, head)[0..out.len], out);
        if (out.len > 0) t.desc(head, b.at(slot, q, head), @intCast(out.len), if (in > 0) next else 0, head + 1);
        if (in > 0) t.desc(if (out.len > 0) head + 1 else head, b.at(slot, q, head + 1), in, write, 0);
        t.offer(head);
    }

    /// The driver's notification of queue `q`.
    fn notify(b: BusyVm, slot: Slot, q: u32) void {
        const m = &b.tv.vm.machine;
        const d = b.transport(slot).device(0);
        m.bus.lock.acquire();
        defer m.bus.lock.release();
        d.write(d.ctx, 0, 0x050, .b32, q);
    }

    const Queue = @import("dev/virtio/queue.zig");

    /// A 9P request in queue descriptors `head` and `head` + 1: its type and fields (integers and
    /// strings).
    fn ask(b: BusyVm, head: u16, kind: u8, fields: anytype) !void {
        var buf: [256]u8 = undefined;
        var w: p9.Writer = .{ .buf = &buf, .at = 4 };
        try w.int(u8, kind);
        try w.int(u16, head);
        inline for (fields) |f| {
            if (@typeInfo(@TypeOf(f)) == .pointer) try w.str(f) else try w.int(@TypeOf(f), f);
        }
        std.mem.writeInt(u32, buf[0..4], @intCast(w.at), .little);
        b.offer(.p9, 0, head, buf[0..w.at], 0x400);
    }

    /// The host's side of the shared directory: every request succeeds, every name is a directory but
    /// those that start with an "f".
    fn serveShare(b: BusyVm) !void {
        while (b.tv.vm.shareNext()) |op| {
            for ([_][]const u8{ op.path, if (op.kind == .rename or op.kind == .link) op.path2 else "" }) |path| {
                var names = std.mem.splitScalar(u8, path, '/');
                while (names.next()) |name| {
                    try std.testing.expect(path.len == 0 or name.len > 0);
                    try std.testing.expect(!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."));
                }
            }
            op.err = 0;
            op.n = 0;
            op.attrs[0] = .{ .kind = .dir };
            if (op.kind == .walk) {
                var names = std.mem.splitScalar(u8, op.path2, '/');
                while (names.next()) |name| : (op.n += 1) op.attrs[op.n].kind = if (name[0] == 'f') .file else .dir;
            }
            b.tv.vm.shareDone();
        }
    }

    /// A display command: its type and fields after the header.
    fn draw(b: BusyVm, q: u32, head: u16, kind: u32, fields: []const u32) void {
        var buf: [128]u8 = @splat(0);
        std.mem.writeInt(u32, buf[0..4], kind, .little);
        for (fields, 0..) |f, i| std.mem.writeInt(u32, buf[gpu.hdr_len + 4 * i ..][0..4], f, .little);
        b.offer(.gpu, q, head, buf[0 .. gpu.hdr_len + 4 * fields.len], if (q == 0) 0x400 else 0);
    }

    /// A request to the sound card; its answer's status.
    fn askSound(b: BusyVm, words: []const u32) u32 {
        b.offer(.sound, 0, 0, std.mem.sliceAsBytes(words), 0x100);
        b.notify(.sound, 0);
        return std.mem.readInt(u32, b.buffer(.sound, 0, 1)[0..4], .little);
    }

    fn fill(b: BusyVm) !void {
        const vm = b.tv.vm;
        try vm.loadElf(@embedFile("ipi.elf"));
        for (0..20) |_| for (0..2) |cpu| {
            _ = vm.run(@intCast(cpu), 5000, 0);
            _ = vm.takeUart(@intCast(cpu));
        };
        try std.testing.expect(vm.cpuState(1).insns > 1000);
        for (std.enums.values(Slot)) |slot| {
            const t = b.transport(slot);
            for (0..t.backend.n_queues) |q| b.queue(slot, @intCast(q)).setUp(t.queueOf(@intCast(q)).?);
            t.regs.status = 0xf;
            t.regs.driver_features = t.backend.features;
        }
        // The disk: a read taken, a write waiting, and a discard not seen yet.
        for ([_]u32{ blk.t_in, blk.t_out, blk.t_discard }, 0..) |kind, i| {
            const head: u16 = @intCast(2 * i);
            var req: [16 + 512]u8 = @splat(0);
            std.mem.writeInt(u32, req[0..4], kind, .little);
            std.mem.writeInt(u64, req[8..16], 8 * i, .little);
            if (kind == blk.t_discard) std.mem.writeInt(u32, req[24..28], 8, .little);
            b.offer(.blk, 0, head, req[0..switch (kind) {
                blk.t_in => 16,
                blk.t_out => 16 + 512,
                else => 32,
            }], if (kind == blk.t_in) 512 + 1 else 1);
            if (i < 2) b.notify(.blk, 0);
            if (i == 0) try std.testing.expect(vm.blkTake(0) != null);
        }
        // The second CD drive: a read taken, one waiting, and one not seen yet.
        for (0..3) |i| {
            // (A block and the response: as long as the buffers of three descriptors.)
            b.offer(.scsi, 2, @intCast(4 * i), &scsi.testRead(1, @intCast(4 * i), 1), 108 + 2048);
            if (i < 2) b.notify(.scsi, 2);
            if (i == 0) try std.testing.expect(vm.blkTake(first_drive + 1) != null);
        }
        // The network: room for frames, and a frame to send.
        for (0..4) |i| b.offer(.net, 0, @intCast(2 * i), "", 0x400);
        b.offer(.net, 1, 0, &@as([100]u8, @splat(0)), 0);
        // The shared directory: "d/f" open at fid 3, "g" at fid 4 removed, with "g/e" below it at fid 5.
        try b.ask(0, p9.T.attach, .{ @as(u32, 1), @as(u32, 0), "", "", @as(u32, 7) });
        try b.ask(2, p9.T.walk, .{ @as(u32, 1), @as(u32, 3), @as(u16, 2), "d", "f" });
        try b.ask(4, p9.T.lopen, .{ @as(u32, 3), @as(u32, 0) });
        try b.ask(6, p9.T.walk, .{ @as(u32, 1), @as(u32, 4), @as(u16, 1), "g" });
        try b.ask(8, p9.T.walk, .{ @as(u32, 4), @as(u32, 5), @as(u16, 1), "e" });
        try b.ask(10, p9.T.unlinkat, .{ @as(u32, 1), "g", @as(u32, 0x200) });
        try b.serveShare();
        try std.testing.expectEqual(4, b.share.server.fidCount());
        try b.ask(0, p9.T.walk, .{ @as(u32, 3), @as(u32, 6), @as(u16, 3), "..", "x", "f" });
        try b.ask(2, p9.T.renameat, .{ @as(u32, 1), "d", @as(u32, 1), "h" });
        try b.ask(4, p9.T.getattr, .{ @as(u32, 3), @as(u64, 0x7ff) });
        try b.ask(6, p9.T.remove, .{@as(u32, 3)});
        try b.ask(8, p9.T.clunk, .{@as(u32, 5)});
        try b.ask(10, p9.T.clunk, .{@as(u32, 4)});
        try b.ask(12, p9.T.readdir, .{ @as(u32, 1), @as(u64, 0), @as(u32, 0x300) });
        // The display: a 64 x 64 resource with its backing, shown, and a cursor.
        const Cmd = gpu.Cmd;
        const pixels = machine.ram_base + b.base + backing;
        const low: u32 = @truncate(pixels);
        const high: u32 = @intCast(pixels >> 32);
        b.draw(0, 0, Cmd.resource_create_2d, &.{ 1, 1, 64, 64 });
        b.draw(0, 2, Cmd.resource_attach_backing, &.{ 1, 2, low, high, 0x1000, 0, low + 0x2000, high, 0x3000, 0 });
        b.draw(0, 4, Cmd.set_scanout, &.{ 0, 0, 64, 64, 0, 1 });
        b.draw(0, 6, Cmd.resource_create_2d, &.{ 2, 2, 64, 64 });
        b.notify(.gpu, 0);
        b.draw(1, 0, Cmd.update_cursor, &.{ 0, 5, 6, 0, 1, 0, 0, 0 });
        b.notify(.gpu, 1);
        try std.testing.expectEqual(1, b.gpu.display.enabled);
        try std.testing.expectEqual(1, b.gpu.display.cursor_visible);
        try std.testing.expectEqual(0, vm.machine.gpu.stats.errors);
        b.draw(0, 0, Cmd.transfer_to_host_2d, &.{ 0, 0, 64, 64, 0, 0, 1, 0 });
        b.draw(0, 2, Cmd.resource_flush, &.{ 0, 0, 64, 64, 1, 0 });
        b.draw(0, 4, Cmd.resource_detach_backing, &.{ 1, 0 });
        b.draw(0, 6, Cmd.resource_unref, &.{ 2, 0 });
        b.draw(0, 8, Cmd.resource_create_2d, &.{ 3, 1, 640, 480 });
        b.draw(0, 10, Cmd.resource_unref, &.{ 1, 0 });
        b.draw(1, 2, Cmd.update_cursor, &.{ 0, 5, 6, 0, 1, 0, 0, 0 });
        // Events, keystrokes and output on their way.
        for ([_]Slot{ .keyboard, .tablet, .mouse }) |k| {
            b.offer(k, 0, 0, "", 8);
            b.offer(k, 0, 2, "", 8);
        }
        const key: input.Event = .{ .type = 1, .code = 30, .value = 1 };
        try std.testing.expect(vm.inputSend(0, &.{ key, key, key, key }));
        b.offer(.console, 1, 0, "output\n", 0);
        b.offer(.console, 3, 0, &.{ 0, 0, 0, 0, 0, 0, 1, 0 }, 0);
        b.notify(.console, 1);
        b.notify(.console, 3);
        _ = vm.consoleInput(0, "typed");
        for (0..3) |q| b.offer(.console, 2 * @as(u32, @intCast(q)), 2, "", 0x10);
        try std.testing.expectEqual(3, vm.uartInput("abc"));
        // The sound: a stream in its first buffer of two, with a third one not seen yet.
        const R = sound.R;
        try std.testing.expectEqual(sound.S.ok, b.askSound(&.{ R.pcm_set_params, 0, 1024, 512, 0, 0x070502 }));
        for ([_]u32{ R.pcm_prepare, R.pcm_start }) |code| try std.testing.expectEqual(sound.S.ok, b.askSound(&.{ code, 0 }));
        const samples = [_]u8{0} ** 4 ++ [_]u8{0x11} ** 512;
        for (0..2) |i| b.offer(.sound, 2, @intCast(2 * i), &samples, 8);
        b.notify(.sound, 2);
        _ = vm.soundPoll(0);
        _ = vm.soundPoll(1);
        b.offer(.sound, 2, 4, &samples, 8);
        // And one that records, in its first buffer of two, with a third one not seen yet.
        try std.testing.expectEqual(sound.S.ok, b.askSound(&.{ R.pcm_set_params, 1, 1024, 512, 0, 0x070502 }));
        for ([_]u32{ R.pcm_prepare, R.pcm_start }) |code| try std.testing.expectEqual(sound.S.ok, b.askSound(&.{ code, 1 }));
        for (0..3) |i| {
            b.offer(.sound, 3, @intCast(2 * i), &.{ 1, 0, 0, 0 }, 512 + 8);
            if (i == 1) b.notify(.sound, 3);
        }
        _ = vm.soundPoll(1);
        _ = vm.soundPoll(2);
        vm.machine.rtc.epoch_ms = 1_800_000_000_000;
        const rtc = vm.machine.rtc.device(0);
        rtc.write(rtc.ctx, 0, 0x004, .b32, 1_800_000_001); // RTCMR: the alarm
    }

    /// Goes on after a load: the vCPUs run, the guest's drivers notify every queue and look at every
    /// register, and the host does its part. Fails if the host is told to touch anything but the
    /// machine's own.
    fn goOn(b: BusyVm) !void {
        const vm = b.tv.vm;
        const m = &vm.machine;
        const frame: [600]u8 = @splat(0x5a);
        for (1..4) |round| {
            for (0..2) |cpu| {
                _ = vm.run(@intCast(cpu), 3000, round * 1_000_000);
                _ = vm.takeUart(@intCast(cpu));
                _ = m.idleTicks(vm.vcpu(@intCast(cpu)));
            }
            for (0..m.n_slots) |s| for (0..8) |q| b.notify(@enumFromInt(s), @intCast(q));
            while (vm.blkTake(0)) |r| {
                try std.testing.expect(r.sector <= 2048 or r.kind == blk.t_flush);
                var len: usize = 0;
                for (r.data()) |p| {
                    @memset(b.tv.ram[@intCast(p.offset)..][0..p.len], 0x77);
                    len += p.len;
                }
                if (r.data().len > 0) try std.testing.expectEqual(r.len, len);
                vm.blkComplete(0, r.id, blk.s_ok);
            }
            for (0..2) |drive| while (vm.blkTake(@intCast(first_drive + drive))) |r| {
                try std.testing.expect(r.sector + r.len / 512 <= 4096);
                for (r.data()) |p| @memset(b.tv.ram[@intCast(p.offset)..][0..p.len], 0x66);
                vm.blkComplete(@intCast(first_drive + drive), r.id, blk.s_ok);
            };
            try b.serveShare();
            {
                m.bus.lock.acquire();
                defer m.bus.lock.release();
                var out: [2048]u8 = undefined;
                while (m.net.transmit(&out)) |_| {}
                _ = m.net.rxRoom(100, 4096);
                _ = m.net.deliver(&frame, .{});
                for (m.devices[m.devices.len - machine.max_virtio ..][0..m.n_slots]) |d| for (0..0x60) |i| {
                    _ = d.read(d.ctx, 0, 4 * i, .b32);
                };
                const rtc = m.rtc.device(0);
                for (0..8) |i| _ = rtc.read(rtc.ctx, 0, 4 * i, .b32);
                for (0..2) |cpu| {
                    for (0..0x400) |i| _ = m.gic.distRead(@intCast(cpu), 4 * i, .b32);
                    const id = m.gic.cpuRead(@intCast(cpu), 0x0c, .b32);
                    m.gic.cpuWrite(@intCast(cpu), 0x10, .b32, id);
                }
            }
            try b.checkDisplay();
            const move: input.Event = .{ .type = 2, .code = 0, .value = 1 };
            for (0..3) |i| _ = vm.inputSend(@intCast(i), &.{ move, move });
            var out: [256]u8 = undefined;
            for (0..console.n_ports) |p| {
                _ = vm.consoleTake(@intCast(p), &out);
                _ = vm.consoleInput(@intCast(p), "more");
            }
            _ = vm.uartInput("more");
            const mic = &m.sound.mic;
            mic.on = 1;
            mic.write +%= 5000;
            @memset(&mic.frames, 0x2222_2222);
            for (0..3) |i| if (vm.soundPoll(@floatFromInt(1000 * round + 4 * i))) |ms| try std.testing.expect(ms >= 0 and ms <= 200);
            const ring = &m.sound.ring;
            try std.testing.expect(ring.limit -% ring.pos <= sound.lead + sound.max_buffer_frames);
            _ = vm.gpuResize(800, 600);
            _ = vm.gpuReconnect();
        }
    }

    /// What the page reads of the display is in the pool.
    fn checkDisplay(b: BusyVm) !void {
        const d = &b.gpu.display;
        try std.testing.expect(gpu.Gpu.validMode(d.mode_width, d.mode_height));
        if (d.enabled == 0) return;
        try std.testing.expect(d.width > 0 and d.height > 0 and @as(u64, d.width) * 4 <= d.stride);
        try std.testing.expect(d.pixels + @as(u64, d.stride) * (d.height - 1) + d.width * 4 <= b.gpu.pool.len);
        try std.testing.expect(d.dirty_x1 <= d.width and d.dirty_y1 <= d.height);
    }
};

test "more than 4 GiB of RAM: every device's queues, buffers and data past 4 GiB, and a snapshot of them" {
    if (@sizeOf(usize) < 8) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    defer gpa.free(buf);
    const base = 4 << 30;
    const a = try BusyVm.create(gpa, base);
    defer a.destroy(gpa);
    // The backing's pixels (its first page, and the rest a page further), and the same 4 GiB below,
    // where an address cut to 32 bits ends up.
    @memset(a.tv.ram[base + BusyVm.backing ..][0..0x5000], 0x33);
    @memset(a.tv.ram[BusyVm.backing..][0..0x5000], 0x44);
    try a.fill();
    var why_buf: [512]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    const saved = try TestSnapshot.take(gpa, a.tv.vm, buf, &why);
    defer saved.free(gpa);
    const b = try BusyVm.create(gpa, base);
    defer b.destroy(gpa);
    try saved.load(b.tv.vm, buf);
    try std.testing.expectEqualSlices(u8, a.tv.ram[base..], b.tv.ram[base..]);

    const low = try gpa.dupe(u8, b.tv.ram[BusyVm.tables..BusyVm.size]);
    defer gpa.free(low);
    try b.goOn();
    try std.testing.expectEqualSlices(u8, low, b.tv.ram[BusyVm.tables..BusyVm.size]);
    // The disk: all three requests, the read's sector where the driver wanted it.
    const m = &b.tv.vm.machine;
    try std.testing.expectEqual(3, b.queue(.blk, 0).used());
    try std.testing.expect(std.mem.allEqual(u8, b.buffer(.blk, 0, 1)[0..512], 0x77));
    // The CD drive: all three reads.
    try std.testing.expectEqual(3, b.queue(.scsi, 2).used());
    try std.testing.expectEqual(0, b.buffer(.scsi, 2, 9)[10]);
    try std.testing.expect(std.mem.allEqual(u8, b.buffer(.scsi, 2, 9)[108..], 0x66));
    // The network: a frame received, one sent.
    try std.testing.expect(b.queue(.net, 0).used() > 0);
    try std.testing.expectEqual(0x5a, b.buffer(.net, 0, 1)[virtio_net.header_len]);
    try std.testing.expectEqual(1, b.queue(.net, 1).used());
    // The shared directory: what was asked before the snapshot and after it.
    try std.testing.expectEqual(13, b.queue(.p9, 0).used());
    try std.testing.expectEqual(p9.T.readdir + 1, b.buffer(.p9, 0, 13)[4]);
    // The display: the backing's pixels in the resource, no command refused.
    try std.testing.expectEqual(0, m.gpu.stats.errors);
    try std.testing.expectEqual(10, b.queue(.gpu, 0).used());
    try std.testing.expect(std.mem.findScalar(u8, b.gpu.pool, 0x33) != null);
    try std.testing.expect(std.mem.findScalar(u8, b.gpu.pool, 0x44) == null);
    // The keyboard, the pointers, and the console's ports: what came in and what went out.
    for ([_]BusyVm.Slot{ .keyboard, .tablet, .mouse }) |k| try std.testing.expect(b.queue(k, 0).used() > 0);
    try std.testing.expectEqualStrings("typed", b.buffer(.console, 0, 3)[0..5]);
    try std.testing.expectEqual(1, b.queue(.console, 1).used());
    // The sound: the samples in the ring, and all three buffers back by now.
    try std.testing.expectEqual(0x1111_1111, m.sound.ring.frames[(m.sound.ring.pos -% 1) % sound.ring_frames]);
    try std.testing.expectEqual(3, b.queue(.sound, 2).used());
    try std.testing.expectEqual(sound.S.ok, std.mem.readInt(u32, b.buffer(.sound, 2, 1)[0..4], .little));
    // What it recorded, and its status after it.
    try std.testing.expectEqual(3, b.queue(.sound, 3).used());
    const recorded = b.buffer(.sound, 3, 5);
    try std.testing.expect(std.mem.allEqual(u8, recorded[0..512], 0x22));
    try std.testing.expectEqual(sound.S.ok, std.mem.readInt(u32, recorded[512..516], .little));
}

test "a snapshot with changed bytes is refused, or gives a machine that runs without a trap" {
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    defer gpa.free(buf);
    const a = try BusyVm.create(gpa, 0);
    defer a.destroy(gpa);
    try a.fill();
    var why_buf: [512]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);
    const good = try TestSnapshot.take(gpa, a.tv.vm, buf, &why);
    defer good.free(gpa);

    // As it is, it loads and goes on, and does something.
    const b = try BusyVm.create(gpa, 0);
    defer b.destroy(gpa);
    try good.load(b.tv.vm, buf);
    try std.testing.expectEqual(1, b.tv.vm.machine.gpu.stats.cursor_updates);
    try b.goOn();
    try std.testing.expectEqual(0, b.tv.vm.machine.gpu.stats.errors);

    // The sections: [start, end) in the snapshot, after their tag and length.
    var sections: std.ArrayList([2]usize) = .empty;
    defer sections.deinit(gpa);
    const header = std.mem.alignForward(usize, @sizeOf(snap.Header), 16);
    var next = header;
    while (next < good.head.len) {
        const len = std.mem.readInt(u32, good.head[next + 4 ..][0..4], .little);
        try sections.append(gpa, .{ next + 8, next + 8 + len });
        next += 8 + len;
    }
    const bad: TestSnapshot = .{ .head = try gpa.dupe(u8, good.head), .data = try gpa.dupe(u8, good.data) };
    defer bad.free(gpa);

    // The table of resource 1's backing is in the data, in the last unit before resource 2's pixels.
    // One that points outside RAM is dropped with the backing: the guest's transfer from it fails.
    const table = bad.data.len - 5 * gpu.unit;
    try std.testing.expectEqual(BusyVm.backing, std.mem.readInt(u64, bad.data[table..][0..8], .little));
    for ([_]u64{ 1 << 40, std.math.maxInt(u64) - 0xfff, (4 << 20) - 0xfff }) |offset| {
        std.mem.writeInt(u64, bad.data[table..][0..8], offset, .little);
        @memset(b.tv.ram, 0);
        try bad.load(b.tv.vm, buf);
        const g = &b.tv.vm.machine.gpu;
        try std.testing.expect(!g.find(1).?.has_backing);
        try std.testing.expectEqual(8, g.unitsUsed());
        b.notify(.gpu, 0);
        try std.testing.expectEqual(2, g.stats.errors); // the transfer, and its detach
    }
    var prng: std.Random.DefaultPrng = .init(fuzz_seed);
    const random = prng.random();
    var ran: u32 = 0;
    for (0..fuzz_rounds) |_| {
        @memcpy(bad.head, good.head);
        for (0..random.intRangeAtMost(u32, 1, 2)) |_| {
            // A number somewhere in a section (its list lengths too), or in the header.
            const s = random.uintLessThan(usize, sections.items.len + 1);
            const from, const to = if (s == sections.items.len) .{ 0, header } else sections.items[s];
            // (Not only in the display's section's long tables: half of them near an end.)
            var at = random.intRangeLessThan(usize, from, to);
            if (random.boolean() and to - from > 512) at = if (random.boolean()) from + (at - from) % 256 else to - 1 - (at - from) % 256;
            const n = @min(@as(usize, 1) << random.uintLessThan(u3, 4), to - at);
            const v: u64 = switch (random.uintLessThan(u32, 6)) {
                0 => random.int(u64),
                1 => std.math.maxInt(u64),
                2 => @as(u64, 1) << random.int(u6),
                3 => random.uintLessThan(u64, 300),
                4 => std.math.maxInt(u64) - random.uintLessThan(u64, 300),
                else => std.mem.readVarInt(u64, bad.head[at..][0..n], .little) +% random.uintLessThan(u64, 3) -% 1,
            };
            @memcpy(bad.head[at..][0..n], std.mem.asBytes(&v)[0..n]);
        }
        // The checksum as a crafted file has it.
        std.mem.writeInt(u32, bad.head[@offsetOf(snap.Header, "sections_crc")..][0..4], snap.crc(bad.head[header..]), .little);
        // The data too: what the backing's table and the pictures around it hold.
        @memcpy(bad.data, good.data);
        if (random.uintLessThan(u32, 8) == 0) for (0..4) |_| {
            const at = bad.data.len - random.intRangeAtMost(usize, 8, 6 * gpu.unit);
            std.mem.writeInt(u64, bad.data[at..][0..8], random.int(u64), .little);
        };
        @memset(b.tv.ram, 0);
        bad.load(b.tv.vm, buf) catch |err| {
            try std.testing.expect(err == error.Corrupt or err == error.Mismatch);
            continue;
        };
        ran += 1;
        try b.goOn();
        // What a machine got into, its own snapshot holds, and loads.
        if (ran % resave_every == 0) {
            const again = try TestSnapshot.take(gpa, b.tv.vm, buf, &why);
            defer again.free(gpa);
            try again.load(b.tv.vm, buf);
        }
        b.tv.vm.machine.resetDevices();
    }
    // Most changes are to what a guest could have set too.
    try std.testing.expect(ran > fuzz_rounds / 4);
}

const fuzz_seed = 237;
const fuzz_rounds = 1000;
const resave_every = 4;

test "check mode snapshot: refused while the reference differs, or the host owes a reply" {
    const gpa = std.testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .@"16", 8 << 20);
    defer gpa.free(buf);
    const tv = try TestVm.create(gpa, 1 << 20, 1);
    defer tv.destroy(gpa);
    const t = tv.vm;
    const c = try tv.checkMode(gpa);
    defer tv.destroyCheck(gpa, c);
    try std.testing.expectEqual(0, t.attachDisk(2048, false));
    try t.loadElf(@embedFile("uart.elf"));
    try std.testing.expectEqual(machine.Stop.idle, t.run(0, 10_000_000, 0));
    try std.testing.expectEqualStrings("uart ready\n", t.takeUart(0));
    var why_buf: [512]u8 = undefined;
    var why: std.Io.Writer = .fixed(&why_buf);

    // A byte of RAM the reference doesn't have: the snapshot says where.
    tv.ram[0x8000] ^= 1;
    try std.testing.expectError(error.Diverged, t.snapshot(@splat(7), 0, buf, &why));
    try std.testing.expect(std.mem.startsWith(u8, why.buffered(), "RAM at 0x40008000"));
    tv.ram[0x8000] ^= 1;
    why.end = 0;
    _ = try t.snapshot(@splat(7), 0, buf, &why);

    // A disk request the host hasn't answered.
    const q: TestQueue = .{ .ram = tv.ram, .table = 0x80000 };
    const b = &t.machine.blks[0];
    q.setUp(&b.transport.regs.queues[0]);
    b.transport.regs.status = 0xf;
    std.mem.writeInt(u32, tv.ram[0x90000..][0..4], blk.t_in, .little);
    std.mem.writeInt(u64, tv.ram[0x90008..][0..8], 0, .little);
    q.desc(0, 0x90000, 16, 1, 1);
    q.desc(1, 0x90200, 512, 1 | 2, 2);
    q.desc(2, 0x90800, 1, 2, 0);
    q.offer(0);
    try std.testing.expect(t.machine.bus.write(machine.virtio_base + 0x050, .b32, 0, 0));
    c.reset(&t.machine, t.cpuState(0));
    try std.testing.expectEqual(1, t.blkWaiting(0));
    try std.testing.expectError(error.Busy, t.snapshot(@splat(7), 0, buf, &why));
    const id = t.blkTake(0).?.id;
    try std.testing.expectError(error.Busy, t.snapshot(@splat(7), 0, buf, &why));
    t.blkComplete(0, id, blk.s_ok);
    _ = try t.snapshot(@splat(7), 0, buf, &why);
}
