//! virtio-net (virtio 1.x, 5.1) on the virtio-mmio transport: one receive and one transmit
//! queue, a fixed MAC address, the link always up. The network behind it is the host's
//! (engine/net/nat.zig): the device only moves frames between the queues and the host.
//! - Transmit: when the driver notifies, the host is woken (`on_kick`); it takes the frames
//!   (`transmit`) on vCPU 0's worker, and each chain goes back to the driver at once.
//! - Receive: the host hands frames to `deliver` while the driver has buffers posted
//!   (`rxReady`); a notification of the receive queue (new buffers) wakes the host too.
//! Both with the bus's device lock held.
//!
//! Offloads: the guest may leave TCP/UDP checksums to the device (VIRTIO_NET_F_CSUM) and send
//! TCP segments of up to 64 KiB (HOST_TSO4/6), which costs nothing here since the host
//! terminates TCP and never checks those checksums. Frames to the guest have correct checksums
//! and say so (GUEST_CSUM, DATA_VALID), so the guest doesn't check them again. Receive buffers
//! aren't merged (no MRG_RXBUF): every frame fits one buffer of the size Linux posts.
//!
//! Check mode (vm/check.zig): the reference machine's device (`mirror`) takes and delivers the
//! same chains when the host does it on the vCPU's, with the same frames, but never wakes the
//! host.

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Queue = queue.Queue;
const Piece = queue.Piece;

pub const device_id = 1;
pub const queue_max = 256;
pub const rx_queue = 0;
pub const tx_queue = 1;
/// struct virtio_net_hdr_v1 (num_buffers is always there with VERSION_1).
pub const header_len = 12;
/// The largest frame the driver may send: a 64 KiB TSO segment and its headers.
pub const max_tx_frame = 65536 + 14 + 60 + 60;

pub const f_csum: u64 = 1 << 0;
pub const f_guest_csum: u64 = 1 << 1;
pub const f_mac: u64 = 1 << 5;
pub const f_host_tso4: u64 = 1 << 11;
pub const f_host_tso6: u64 = 1 << 12;
pub const f_status: u64 = 1 << 16;

const hdr_f_data_valid = 2;
const gso_none = 0;
const status_link_up = 1;

/// Called when the driver notified a queue.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

/// A frame the driver sent.
pub const Tx = struct {
    len: usize,
    /// A segmentation-offload frame (TSO).
    gso: bool,
};

pub const Net = struct {
    transport: mmio.Transport,
    mac: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    /// Check mode's reference device: frames are moved, the host isn't woken.
    mirror: bool = false,
    on_kick: ?Hook = null,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(n: *Net, mem: queue.Memory, gic: *Gic, irq: u32) void {
        n.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq } };
        n.setBackend();
    }

    fn setBackend(n: *Net) void {
        n.transport.backend = .{
            .ctx = n,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc | f_csum | f_guest_csum | f_mac | f_host_tso4 | f_host_tso6 | f_status,
            .n_queues = 2,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    pub fn device(n: *Net, base: u64) Device {
        return n.transport.device(base);
    }

    pub fn reset(n: *Net) void {
        n.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping
    /// this device's own memory, GIC and hook; it becomes a mirror.
    pub fn copyFrom(n: *Net, other: *const Net) void {
        n.transport.regs = other.transport.regs;
        n.mac = other.mac;
        n.mirror = true;
        n.setBackend();
    }

    /// Snapshots (vm/snapshot.zig): the transport (the queues). Frames go through at once, so none
    /// are in flight; the MAC address is the host's.
    pub fn save(n: *const Net, w: *snapshot.Writer) snapshot.Error!void {
        try n.transport.save(w);
    }

    pub fn load(n: *Net, r: *snapshot.Reader) snapshot.Error!void {
        try n.transport.load(r);
    }

    fn negotiated(n: *const Net, feature: u64) bool {
        return n.transport.regs.driver_features & feature != 0;
    }

    /// Takes the next frame the driver sent into `out` (`max_tx_frame` bytes), without the
    /// virtio header, and gives its chain back; null if there is none. Malformed or oversized
    /// chains are given back and skipped.
    pub fn transmit(n: *Net, out: []u8) ?Tx {
        const t = &n.transport;
        if (!t.driverOk()) return null;
        const q = t.queueOf(tx_queue) orelse return null;
        while (q.pop(&t.mem)) |head| {
            defer t.complete(q, head, 0);
            var descs: [64]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch continue;
            var len: u64 = 0;
            for (chain) |d| {
                if (!d.write) len += d.len;
            }
            if (len < header_len or len - header_len > out.len) continue;
            var pieces: [64]Piece = undefined;
            const ps = Queue.slice(&t.mem, chain, false, 0, len, &pieces) orelse continue;
            var header: [header_len]u8 = undefined;
            var at: usize = 0;
            for (ps) |p| {
                var bytes = t.mem.ram[@intCast(p.offset)..][0..p.len];
                if (at < header_len) {
                    const h = @min(bytes.len, header_len - at);
                    @memcpy(header[at..][0..h], bytes[0..h]);
                    at += h;
                    bytes = bytes[h..];
                }
                @memcpy(out[at - header_len ..][0..bytes.len], bytes);
                at += bytes.len;
            }
            return .{ .len = @intCast(len - header_len), .gso = header[1] != gso_none };
        }
        return null;
    }

    /// Whether the driver has a receive buffer posted.
    pub fn rxReady(n: *Net) bool {
        const t = &n.transport;
        if (!t.driverOk()) return false;
        const q = t.queueOf(rx_queue) orelse return false;
        return q.available(&t.mem);
    }

    /// Writes `frame` into the next receive buffer and gives it to the driver; false if there
    /// is no buffer (or a malformed or too small one, which is given back empty).
    pub fn deliver(n: *Net, frame: []const u8) bool {
        const t = &n.transport;
        if (!t.driverOk()) return false;
        const q = t.queueOf(rx_queue) orelse return false;
        const head = q.pop(&t.mem) orelse return false;
        var descs: [64]queue.Desc = undefined;
        var pieces: [64]Piece = undefined;
        const chain = q.walk(&t.mem, head, &descs) catch {
            t.complete(q, head, 0);
            return false;
        };
        const total = header_len + frame.len;
        const ps = Queue.slice(&t.mem, chain, true, 0, total, &pieces) orelse {
            t.complete(q, head, 0);
            return false;
        };
        var header: [header_len]u8 = @splat(0);
        if (n.negotiated(f_guest_csum)) header[0] = hdr_f_data_valid;
        std.mem.writeInt(u16, header[10..12], 1, .little); // num_buffers
        var at: usize = 0;
        for (ps) |p| {
            var dst = t.mem.ram[@intCast(p.offset)..][0..p.len];
            if (at < header_len) {
                const h = @min(dst.len, header_len - at);
                @memcpy(dst[0..h], header[at..][0..h]);
                at += h;
                dst = dst[h..];
            }
            @memcpy(dst, frame[at - header_len ..][0..dst.len]);
            at += dst.len;
            t.mem.wrote(p.offset, p.len);
        }
        t.complete(q, head, @intCast(total));
        return true;
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const n: *Net = @ptrCast(@alignCast(ctx));
        // struct virtio_net_config: mac, status, max_virtqueue_pairs.
        var c: [10]u8 = @splat(0);
        c[0..6].* = n.mac;
        std.mem.writeInt(u16, c[6..8], status_link_up, .little);
        std.mem.writeInt(u16, c[8..10], 1, .little);
        return if (offset < c.len) c[offset] else 0;
    }

    fn resetBackend(_: *anyopaque) void {}

    fn notify(ctx: *anyopaque, _: u32) void {
        const n: *Net = @ptrCast(@alignCast(ctx));
        if (n.mirror) return;
        if (n.on_kick) |h| h.f(h.ctx);
    }
};

test "Net: frames out and in through the queues" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var n: Net = undefined;
    n.init(ram.memory(), &gic, 48);
    var kicks: u32 = 0;
    const Kick = struct {
        fn f(ctx: *anyopaque) void {
            const k: *u32 = @ptrCast(@alignCast(ctx));
            k.* += 1;
        }
    };
    n.on_kick = .{ .ctx = &kicks, .f = Kick.f };
    const base = 0x4000_0000;
    const t = &n.transport;
    t.regs.queues[rx_queue] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00 };
    t.regs.queues[tx_queue] = .{ .num = 8, .ready = true, .desc = base + 0x2000, .driver = base + 0x2800, .device = base + 0x2c00 };
    var out: [max_tx_frame]u8 = undefined;
    try std.testing.expectEqual(null, n.transmit(&out));
    t.regs.status = mmio.status_driver_ok;
    t.regs.driver_features = f_guest_csum | mmio.f_version_1;
    const dev = n.device(0x0a00_0000);
    try std.testing.expectEqual(0x5452, dev.read(dev.ctx, 0, 0x100, .b16));
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, 0x106, .b16)); // link up
    try std.testing.expectEqual(device_id, dev.read(dev.ctx, 0, 0x008, .b32));

    // A frame in two buffers: the header and the first bytes, then the rest.
    @memset(ram.bytes[0x8000..0x800c], 0);
    @memcpy(ram.bytes[0x800c..0x8010], "abcd");
    @memcpy(ram.bytes[0x9000..0x9004], "efgh");
    ram.desc(base + 0x2000, 0, base + 0x8000, 16, queue.test_flags.next, 1);
    ram.desc(base + 0x2000, 1, base + 0x9000, 4, 0, 0);
    ram.offer(&t.regs.queues[tx_queue], 0);
    dev.write(dev.ctx, 0, 0x050, .b32, tx_queue);
    try std.testing.expectEqual(1, kicks);
    const tx = n.transmit(&out).?;
    try std.testing.expectEqualStrings("abcdefgh", out[0..tx.len]);
    try std.testing.expect(!tx.gso);
    try std.testing.expectEqual(1, ram.memory().read(u16, base + 0x2c02));
    try std.testing.expectEqual(null, n.transmit(&out));

    // Receive: nothing posted, then a buffer of 64 bytes.
    try std.testing.expect(!n.rxReady());
    try std.testing.expect(!n.deliver("frame"));
    ram.desc(base + 0x1000, 0, base + 0xa000, 64, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[rx_queue], 0);
    try std.testing.expect(n.rxReady());
    try std.testing.expect(n.deliver("frame"));
    try std.testing.expectEqual(hdr_f_data_valid, ram.bytes[0xa000]);
    try std.testing.expectEqual(1, ram.bytes[0xa00a]); // num_buffers
    try std.testing.expectEqualStrings("frame", ram.bytes[0xa00c..0xa011]);
    try std.testing.expectEqual(header_len + 5, ram.memory().read(u32, base + 0x1c08));
    try std.testing.expect(!n.rxReady());
    // A buffer too small for the frame goes back empty.
    ram.desc(base + 0x1000, 1, base + 0xa000, 8, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[rx_queue], 1);
    try std.testing.expect(!n.deliver("frame"));
    try std.testing.expectEqual(0, ram.memory().read(u32, base + 0x1c10));
    // A mirror doesn't wake the host.
    n.mirror = true;
    dev.write(dev.ctx, 0, 0x050, .b32, tx_queue);
    try std.testing.expectEqual(1, kicks);
}
