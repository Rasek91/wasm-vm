//! The virtio-mmio transport, version 2 (virtio 1.x, 4.2): the registers through which the
//! driver finds the device, negotiates features, sets up the virtqueues and notifies them, and
//! the device's interrupt. What the device does is its backend's business (dev/virtio/blk.zig).
//!
//! The interrupt line (an SPI) is high while InterruptStatus has a bit set; the driver clears
//! them with InterruptACK. Like the other devices, a transport is only touched with the bus's
//! device lock held: the MMIO accesses, and the backend's completions (vm/machine.zig).

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Size = @import("../../ir/ir.zig").Size;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const Queue = queue.Queue;
const snapshot = @import("../../vm/snapshot.zig");

/// The MMIO size of one slot (as on QEMU's virt board).
pub const size = 0x200;
/// Queues in `Regs`, more than any device has but virtio-console (its first three ports and its
/// control pair: 8). Its other queues are in `Transport.more`: another size of `Regs`, which goes into
/// snapshots as it is, would leave every snapshot of the builds before with its disk only.
pub const max_queues = 8;
pub const max_more = 2;

/// Feature bits every device offers.
pub const f_version_1: u64 = 1 << 32;
pub const f_indirect_desc: u64 = 1 << 28;

// Device status bits.
pub const status_acknowledge = 1;
pub const status_driver = 2;
pub const status_driver_ok = 4;
pub const status_features_ok = 8;
pub const status_needs_reset = 64;
pub const status_failed = 128;

// InterruptStatus bits.
pub const int_used = 1;
pub const int_config = 2;

const magic = 0x7472_6976; // "virt"
const vendor = 0x6d73_6177; // "wasm"

// Register offsets.
const r_magic = 0x000;
const r_version = 0x004;
const r_device_id = 0x008;
const r_vendor_id = 0x00c;
const r_device_features = 0x010;
const r_device_features_sel = 0x014;
const r_driver_features = 0x020;
const r_driver_features_sel = 0x024;
const r_queue_sel = 0x030;
const r_queue_num_max = 0x034;
const r_queue_num = 0x038;
const r_queue_ready = 0x044;
const r_queue_notify = 0x050;
const r_interrupt_status = 0x060;
const r_interrupt_ack = 0x064;
const r_status = 0x070;
const r_queue_desc_low = 0x080;
const r_queue_desc_high = 0x084;
const r_queue_driver_low = 0x090;
const r_queue_driver_high = 0x094;
const r_queue_device_low = 0x0a0;
const r_queue_device_high = 0x0a4;
const r_shm_sel = 0x0ac;
const r_shm_len_low = 0x0b0;
const r_shm_len_high = 0x0b4;
const r_shm_base_low = 0x0b8;
const r_shm_base_high = 0x0bc;
const r_config_generation = 0x0fc;
const r_config = 0x100;

/// What a device type provides to the transport.
pub const Backend = struct {
    ctx: *anyopaque,
    device_id: u32,
    features: u64,
    n_queues: u32,
    queue_max: u16,
    /// The byte at `offset` of the device's configuration space.
    config: *const fn (ctx: *anyopaque, offset: u32) u8,
    /// The driver wrote `value` to the byte at `offset` of it (null: the space is read-only).
    config_write: ?*const fn (ctx: *anyopaque, offset: u32, value: u8) void = null,
    /// The driver notified queue `index` (with the bus lock held).
    notify: *const fn (ctx: *anyopaque, index: u32) void,
    /// The driver reset the device: forget everything in flight.
    reset: *const fn (ctx: *anyopaque) void,
    /// A shared memory region (guest-physical memory the device provides), if it has one.
    shm: ?Shm = null,
};

/// A shared memory region: its id (the device type's meaning) and where it is.
pub const Shm = struct {
    id: u32,
    base: u64,
    len: u64,
};

pub const Transport = struct {
    backend: Backend,
    mem: queue.Memory,
    gic: *Gic,
    irq: u32,
    regs: Regs = .{},
    /// The queues from `max_queues` on (virtio-console's fourth port: it saves and loads them itself,
    /// `saveMore`).
    more: [max_more]Queue = @splat(.{}),
    /// The shared memory region the driver selected (SHMSel; not in `Regs`: only the 3D display
    /// has a region, and it is never snapshotted).
    shm_sel: u32 = 0,

    /// Everything the driver set (copied as a whole by check mode).
    pub const Regs = struct {
        status: u32 = 0,
        device_features_sel: u32 = 0,
        driver_features_sel: u32 = 0,
        driver_features: u64 = 0,
        queue_sel: u32 = 0,
        interrupt_status: u32 = 0,
        queues: [max_queues]Queue = @splat(.{}),
    };

    pub fn device(t: *Transport, base: u64) Device {
        return .{ .base = base, .size = size, .ctx = t, .read = read, .write = write };
    }

    /// Back to the reset state (the driver writes 0 to Status, or the machine resets).
    pub fn reset(t: *Transport) void {
        t.regs = .{};
        t.more = @splat(.{});
        t.backend.reset(t.backend.ctx);
        t.update();
    }

    /// Queue `index`, if the driver may use it.
    pub fn queueOf(t: *Transport, index: u32) ?*Queue {
        if (index >= t.backend.n_queues) return null;
        return if (index < max_queues) &t.regs.queues[index] else &t.more[index - max_queues];
    }

    /// Hands a chain back to the driver and interrupts it unless it asked not to be.
    pub fn complete(t: *Transport, q: *Queue, head: u16, len: u32) void {
        q.push(&t.mem, head, len);
        if (q.wantsInterrupt(&t.mem)) {
            t.regs.interrupt_status |= int_used;
            t.update();
        }
    }

    /// Hands back the chains `put` on `q` since its last `publish` at once (`Queue.put`), and
    /// interrupts the driver unless it asked not to be.
    pub fn publish(t: *Transport, q: *Queue) void {
        q.publish(&t.mem);
        if (q.wantsInterrupt(&t.mem)) {
            t.regs.interrupt_status |= int_used;
            t.update();
        }
    }

    /// The configuration space changed: interrupts the driver (once it is ready) so it reads it again.
    pub fn configChanged(t: *Transport) void {
        if (!t.driverOk()) return;
        t.regs.interrupt_status |= int_config;
        t.update();
    }

    /// Snapshots (vm/snapshot.zig): what the driver set.
    pub fn save(t: *const Transport, w: *snapshot.Writer) snapshot.Error!void {
        try w.value(t.regs);
    }

    /// The registers of a snapshot, and the interrupt line as they make it.
    pub fn load(t: *Transport, r: *snapshot.Reader) snapshot.Error!void {
        t.regs = try r.value(Regs);
        for (&t.regs.queues) |*q| try t.checkQueue(q);
        t.more = @splat(.{});
        t.update();
    }

    fn checkQueue(t: *const Transport, q: *const Queue) snapshot.Error!void {
        if (q.num != 0 and (q.num > t.backend.queue_max or !std.math.isPowerOfTwo(q.num))) return error.Corrupt;
        if (q.ready and q.num == 0) return error.Corrupt;
    }

    /// The queues `Regs` has no room for, for a device that has them.
    pub fn saveMore(t: *const Transport, w: *snapshot.Writer) snapshot.Error!void {
        for (&t.more) |*q| inline for (@typeInfo(Queue).@"struct".fields) |f| try w.value(@field(q, f.name));
    }

    pub fn loadMore(t: *Transport, r: *snapshot.Reader) snapshot.Error!void {
        for (&t.more) |*q| {
            inline for (@typeInfo(Queue).@"struct".fields) |f| @field(q, f.name) = try r.value(f.type);
            try t.checkQueue(q);
        }
    }

    pub fn driverOk(t: *const Transport) bool {
        return t.regs.status & status_driver_ok != 0 and t.regs.status & status_needs_reset == 0;
    }

    fn update(t: *Transport) void {
        t.gic.setLevel(0, t.irq, t.regs.interrupt_status != 0);
    }

    fn shmSelected(t: *const Transport) ?Shm {
        const m = t.backend.shm orelse return null;
        return if (m.id == t.shm_sel) m else null;
    }

    fn selected(t: *Transport) ?*Queue {
        return t.queueOf(t.regs.queue_sel);
    }

    fn read(ctx: *anyopaque, _: u32, offset: u64, sz: Size) u64 {
        const t: *Transport = @ptrCast(@alignCast(ctx));
        if (offset >= r_config) {
            // Any width, little-endian.
            var v: u64 = 0;
            for (0..sz.bytes()) |i| v |= @as(u64, t.backend.config(t.backend.ctx, @intCast(offset - r_config + i))) << @intCast(8 * i);
            return v;
        }
        if (sz != .b32 or offset % 4 != 0) return 0;
        const r = &t.regs;
        return switch (offset) {
            r_magic => magic,
            r_version => 2,
            r_device_id => t.backend.device_id,
            r_vendor_id => vendor,
            r_device_features => switch (r.device_features_sel) {
                0 => @as(u32, @truncate(t.backend.features)),
                1 => @as(u32, @truncate(t.backend.features >> 32)),
                else => 0,
            },
            r_queue_num_max => if (t.selected() != null) t.backend.queue_max else 0,
            r_queue_ready => if (t.selected()) |q| @intFromBool(q.ready) else 0,
            r_interrupt_status => r.interrupt_status,
            r_status => r.status,
            // No shared memory regions: a length of -1.
            // No such region: a length of all ones.
            r_shm_len_low => if (t.shmSelected()) |m| @as(u32, @truncate(m.len)) else 0xffff_ffff,
            r_shm_len_high => if (t.shmSelected()) |m| @as(u32, @truncate(m.len >> 32)) else 0xffff_ffff,
            r_shm_base_low => if (t.shmSelected()) |m| @as(u32, @truncate(m.base)) else 0xffff_ffff,
            r_shm_base_high => if (t.shmSelected()) |m| @as(u32, @truncate(m.base >> 32)) else 0xffff_ffff,
            r_config_generation => 0,
            else => 0,
        };
    }

    fn write(ctx: *anyopaque, _: u32, offset: u64, sz: Size, value: u64) void {
        const t: *Transport = @ptrCast(@alignCast(ctx));
        if (offset >= r_config) {
            // Any width, little-endian, byte by byte (if the device takes writes at all).
            const f = t.backend.config_write orelse return;
            for (0..sz.bytes()) |i| f(t.backend.ctx, @intCast(offset - r_config + i), @truncate(value >> @intCast(8 * i)));
            return;
        }
        if (sz != .b32 or offset % 4 != 0) return;
        const v: u32 = @truncate(value);
        const r = &t.regs;
        switch (offset) {
            r_device_features_sel => r.device_features_sel = v,
            r_driver_features_sel => r.driver_features_sel = v,
            r_driver_features => switch (r.driver_features_sel) {
                0 => r.driver_features = r.driver_features & ~@as(u64, 0xffff_ffff) | v,
                1 => r.driver_features = r.driver_features & 0xffff_ffff | @as(u64, v) << 32,
                else => {},
            },
            r_queue_sel => r.queue_sel = v,
            r_shm_sel => t.shm_sel = v,
            r_queue_num => if (t.selected()) |q| {
                if (!q.ready and v != 0 and v <= t.backend.queue_max and std.math.isPowerOfTwo(v)) q.num = @intCast(v);
            },
            r_queue_ready => if (t.selected()) |q| {
                q.ready = v & 1 != 0 and q.num != 0;
                if (!q.ready) {
                    q.last_avail = 0;
                    q.used_idx = 0;
                }
            },
            r_queue_notify => if (t.driverOk() and (t.queueOf(v) orelse return).ready) t.backend.notify(t.backend.ctx, v),
            r_interrupt_ack => {
                r.interrupt_status &= ~v;
                t.update();
            },
            r_status => {
                if (v == 0) return t.reset();
                // FEATURES_OK only sticks if the driver took a subset of the device's features,
                // VIRTIO_F_VERSION_1 included (no legacy interface).
                var s = v;
                if (s & status_features_ok != 0 and r.status & status_features_ok == 0) {
                    const ok = r.driver_features & ~t.backend.features == 0 and r.driver_features & f_version_1 != 0;
                    if (!ok) s &= ~@as(u32, status_features_ok);
                }
                r.status = s;
            },
            r_queue_desc_low => if (t.selected()) |q| setLow(&q.desc, v),
            r_queue_desc_high => if (t.selected()) |q| setHigh(&q.desc, v),
            r_queue_driver_low => if (t.selected()) |q| setLow(&q.driver, v),
            r_queue_driver_high => if (t.selected()) |q| setHigh(&q.driver, v),
            r_queue_device_low => if (t.selected()) |q| setLow(&q.device, v),
            r_queue_device_high => if (t.selected()) |q| setHigh(&q.device, v),
            else => {},
        }
    }

    fn setLow(p: *u64, v: u32) void {
        p.* = p.* & ~@as(u64, 0xffff_ffff) | v;
    }

    fn setHigh(p: *u64, v: u32) void {
        p.* = p.* & 0xffff_ffff | @as(u64, v) << 32;
    }
};

test Transport {
    const TestBackend = struct {
        notified: u32 = 0,
        resets: u32 = 0,
        fn config(_: *anyopaque, offset: u32) u8 {
            return @truncate(offset + 1);
        }
        fn notify(ctx: *anyopaque, index: u32) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.notified |= @as(u32, 1) << @intCast(index);
        }
        fn reset(ctx: *anyopaque) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.resets += 1;
        }
    };
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var tb: TestBackend = .{};
    var irq: u32 = 0;
    var gic: Gic = .{};
    gic.attach(0, &irq);
    gic.distWrite(0, 0x000, .b32, 1);
    gic.distWrite(0, 0x104, .b32, 1 << 16); // SPI 48
    gic.distWrite(0, 0x830, .b8, 1);
    gic.cpuWrite(0, 0x00, .b32, 1);
    gic.cpuWrite(0, 0x04, .b32, 0xff);
    var t: Transport = .{
        .backend = .{
            .ctx = &tb,
            .device_id = 2,
            .features = f_version_1 | f_indirect_desc | 1 << 9,
            .n_queues = 1,
            .queue_max = 128,
            .config = TestBackend.config,
            .notify = TestBackend.notify,
            .reset = TestBackend.reset,
        },
        .mem = ram.memory(),
        .gic = &gic,
        .irq = 48,
    };
    const dev = t.device(0x0a00_0000);
    const rd = struct {
        fn f(d: Device, off: u64) u64 {
            return d.read(d.ctx, 0, off, .b32);
        }
    }.f;
    const wr = struct {
        fn f(d: Device, off: u64, v: u64) void {
            d.write(d.ctx, 0, off, .b32, v);
        }
    }.f;
    try std.testing.expectEqual(magic, rd(dev, r_magic));
    try std.testing.expectEqual(2, rd(dev, r_version));
    try std.testing.expectEqual(2, rd(dev, r_device_id));
    try std.testing.expectEqual(1 << 28 | 1 << 9, rd(dev, r_device_features));
    wr(dev, r_device_features_sel, 1);
    try std.testing.expectEqual(1, rd(dev, r_device_features));
    // The config space, at any width.
    try std.testing.expectEqual(0x04030201, rd(dev, r_config));
    try std.testing.expectEqual(0x0403, dev.read(dev.ctx, 0, r_config + 2, .b16));
    try std.testing.expectEqual(0x0807060504030201, dev.read(dev.ctx, 0, r_config, .b64));

    // Feature negotiation: a feature the device lacks, or no VERSION_1, fails FEATURES_OK.
    wr(dev, r_status, status_acknowledge | status_driver);
    wr(dev, r_driver_features_sel, 0);
    wr(dev, r_driver_features, 1 << 9 | 1 << 3);
    wr(dev, r_driver_features_sel, 1);
    wr(dev, r_driver_features, 1);
    wr(dev, r_status, status_acknowledge | status_driver | status_features_ok);
    try std.testing.expectEqual(status_acknowledge | status_driver, rd(dev, r_status));
    wr(dev, r_driver_features_sel, 0);
    wr(dev, r_driver_features, 1 << 9);
    wr(dev, r_status, status_acknowledge | status_driver | status_features_ok);
    try std.testing.expectEqual(status_acknowledge | status_driver | status_features_ok, rd(dev, r_status));

    // Queue setup: only queue 0 exists; sizes are powers of 2 up to the maximum.
    wr(dev, r_queue_sel, 1);
    try std.testing.expectEqual(0, rd(dev, r_queue_num_max));
    wr(dev, r_queue_sel, 0);
    try std.testing.expectEqual(128, rd(dev, r_queue_num_max));
    wr(dev, r_queue_num, 100);
    try std.testing.expectEqual(0, t.regs.queues[0].num);
    wr(dev, r_queue_num, 64);
    wr(dev, r_queue_desc_low, 0x4000_1000);
    wr(dev, r_queue_desc_high, 0);
    wr(dev, r_queue_driver_low, 0x4000_2000);
    wr(dev, r_queue_device_low, 0x4000_3000);
    wr(dev, r_queue_device_high, 1);
    try std.testing.expectEqual(0x1_4000_3000, t.regs.queues[0].device);
    wr(dev, r_queue_device_high, 0);
    wr(dev, r_queue_ready, 1);
    try std.testing.expectEqual(1, rd(dev, r_queue_ready));

    // Notifications reach the backend only once the driver is ready.
    wr(dev, r_queue_notify, 0);
    try std.testing.expectEqual(0, tb.notified);
    wr(dev, r_status, status_acknowledge | status_driver | status_features_ok | status_driver_ok);
    wr(dev, r_queue_notify, 0);
    try std.testing.expectEqual(1, tb.notified);

    // A completion raises the line until the driver acknowledges it.
    t.complete(&t.regs.queues[0], 7, 513);
    try std.testing.expectEqual(int_used, rd(dev, r_interrupt_status));
    try std.testing.expectEqual(1, irq & 1);
    try std.testing.expectEqual(7, ram.memory().read(u32, 0x4000_3004));
    wr(dev, r_interrupt_ack, int_used);
    try std.testing.expectEqual(0, irq & 1);

    // Writing 0 to Status resets the device.
    wr(dev, r_status, 0);
    try std.testing.expectEqual(1, tb.resets);
    try std.testing.expectEqual(0, rd(dev, r_queue_ready));
    try std.testing.expectEqual(0, t.regs.queues[0].num);
}
