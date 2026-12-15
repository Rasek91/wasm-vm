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
//! and say so (GUEST_CSUM, DATA_VALID), so the guest doesn't check them again; or, for TCP, only
//! the pseudo-header's part of it (NEEDS_CSUM: the guest takes it as checked, and would finish
//! it if it forwarded the segment). The other way round the host may hand the guest TCP
//! segments of up to 64 KiB too (GUEST_TSO4/6, `RxMeta`): one frame, one interrupt and one pass
//! through the guest's stack for what would be ~45 frames of an MTU of 1500. With MRG_RXBUF such
//! a frame spreads over as many of the driver's receive buffers as it takes (Linux then posts
//! page-sized ones); without it, it must fit one chain (Linux posts 64 KiB chains then).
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
pub const f_guest_tso4: u64 = 1 << 7;
pub const f_guest_tso6: u64 = 1 << 8;
pub const f_host_tso4: u64 = 1 << 11;
pub const f_host_tso6: u64 = 1 << 12;
pub const f_mrg_rxbuf: u64 = 1 << 15;
pub const f_status: u64 = 1 << 16;

const hdr_f_needs_csum = 1;
const hdr_f_data_valid = 2;
pub const gso_none = 0;
pub const gso_tcpv4 = 1;
pub const gso_tcpv6 = 4;
const status_link_up = 1;

/// Called when the driver notified a queue.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

/// How a frame for the guest is made (its virtio_net_hdr): a segmentation-offload frame
/// (GUEST_TSO4/6), and the TCP checksum left to the guest.
pub const RxMeta = struct {
    /// `gso_none`, `gso_tcpv4` or `gso_tcpv6`.
    gso_type: u8 = gso_none,
    /// The MSS the guest's stack would cut the segment into.
    gso_size: u16 = 0,
    /// The Ethernet, IP and TCP headers' length.
    hdr_len: u16 = 0,
    /// The checksum holds just the pseudo-header's sum (NEEDS_CSUM): the bytes from
    /// `csum_start` on are left out, and it is at `csum_start + csum_offset`.
    partial: bool = false,
    csum_start: u16 = 0,
    csum_offset: u16 = 0,
};

/// What the driver lets the host do with the frames it hands it.
pub const Offloads = struct {
    /// TCP segments larger than the MTU, over IPv4 and IPv6.
    tso4: bool = false,
    tso6: bool = false,
    /// TCP checksums of the pseudo-header only (NEEDS_CSUM).
    partial_csum: bool = false,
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
    /// With MRG_RXBUF, the receive buffers counted ahead (`rxRoom`), so each is walked once: the
    /// writable bytes of the next `rx_seen` available chains (from the queue's `last_avail` on,
    /// by available ring position), `rx_bytes` in all.
    rx_sizes: [queue_max]u32 = undefined,
    rx_seen: u16 = 0,
    rx_bytes: usize = 0,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(n: *Net, mem: queue.Memory, gic: *Gic, irq: u32) void {
        n.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq } };
        n.setBackend();
    }

    fn setBackend(n: *Net) void {
        n.transport.backend = .{
            .ctx = n,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc | f_csum | f_guest_csum | f_mac | f_guest_tso4 | f_guest_tso6 |
                f_host_tso4 | f_host_tso6 | f_mrg_rxbuf | f_status,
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
        n.forgetRx();
        n.setBackend();
    }

    /// Snapshots (vm/snapshot.zig): the transport (the queues). Frames go through at once, so none
    /// are in flight; the MAC address is the host's.
    pub fn save(n: *const Net, w: *snapshot.Writer) snapshot.Error!void {
        try n.transport.save(w);
    }

    pub fn load(n: *Net, r: *snapshot.Reader) snapshot.Error!void {
        n.forgetRx();
        try n.transport.load(r);
    }

    fn negotiated(n: *const Net, feature: u64) bool {
        return n.transport.regs.driver_features & feature != 0;
    }

    /// The offloads the driver took (GUEST_TSO4/6 need GUEST_CSUM, as the spec says).
    pub fn offloads(n: *const Net) Offloads {
        const csum = n.negotiated(f_guest_csum);
        return .{ .tso4 = csum and n.negotiated(f_guest_tso4), .tso6 = csum and n.negotiated(f_guest_tso6), .partial_csum = csum };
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

    /// How large a frame `deliver` can take now, at most `max` bytes: what the next receive
    /// chain holds after the header, or with MRG_RXBUF what all the posted buffers hold together;
    /// 0 if there is none. Without MRG_RXBUF it is at least `min` while there is a chain (one too
    /// small for a frame goes back empty, as `deliver` says).
    pub fn rxRoom(n: *Net, min: usize, max: usize) usize {
        const t = &n.transport;
        if (!t.driverOk()) {
            n.forgetRx();
            return 0;
        }
        const q = t.queueOf(rx_queue) orelse return 0;
        if (!n.negotiated(f_mrg_rxbuf)) {
            const head = q.peek(&t.mem, 0) orelse return 0;
            return @min(@max(chainRoom(t, q, head) -| header_len, min), max);
        }
        n.countRx(q, header_len + max);
        return @min(n.rx_bytes -| header_len, max);
    }

    /// The bytes the device may write into the chain at `head` (0 for a malformed one).
    fn chainRoom(t: *mmio.Transport, q: *Queue, head: u16) usize {
        var descs: [64]queue.Desc = undefined;
        const chain = q.walk(&t.mem, head, &descs) catch return 0;
        var len: usize = 0;
        for (chain) |d| {
            if (d.write) len += d.len;
        }
        return len;
    }

    /// Writes `frame` (made as `meta` says) into the next receive buffer, or with MRG_RXBUF the
    /// next ones it takes, and gives them to the driver; false if they aren't there (or the one
    /// chain without MRG_RXBUF is malformed or too small: it is given back empty).
    pub fn deliver(n: *Net, frame: []const u8, meta: RxMeta) bool {
        const t = &n.transport;
        if (!t.driverOk()) return false;
        const q = t.queueOf(rx_queue) orelse return false;
        const total = header_len + frame.len;
        // The buffers it takes: one, or with MRG_RXBUF as many as it fills.
        var count: u16 = 1;
        const mrg = n.negotiated(f_mrg_rxbuf);
        if (mrg) {
            n.countRx(q, total);
            if (n.rx_bytes < total) return false;
            var room: usize = 0;
            count = 0;
            while (room < total) : (count += 1) room += n.rx_sizes[(q.last_avail +% count) % queue_max];
        } else if (!q.available(&t.mem)) return false;
        var header: [header_len]u8 = @splat(0);
        header[0] = if (meta.partial) hdr_f_needs_csum else if (n.negotiated(f_guest_csum)) hdr_f_data_valid else 0;
        header[1] = meta.gso_type;
        std.mem.writeInt(u16, header[2..4], meta.hdr_len, .little);
        std.mem.writeInt(u16, header[4..6], meta.gso_size, .little);
        std.mem.writeInt(u16, header[6..8], meta.csum_start, .little);
        std.mem.writeInt(u16, header[8..10], meta.csum_offset, .little);
        std.mem.writeInt(u16, header[10..12], count, .little); // num_buffers
        // The header and the frame as one stream of bytes over the buffers.
        var at: usize = 0;
        for (0..count) |_| {
            if (mrg) {
                n.rx_bytes -= n.rx_sizes[q.last_avail % queue_max];
                n.rx_seen -= 1;
            }
            const head = q.pop(&t.mem).?;
            var descs: [64]queue.Desc = undefined;
            var pieces: [64]Piece = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                q.put(&t.mem, head, 0);
                continue;
            };
            var room: u64 = 0;
            for (chain) |d| {
                if (d.write) room += d.len;
            }
            const take = @min(room, total - at);
            if (count == 1 and take < total) {
                // Without MRG_RXBUF the frame must fit.
                q.put(&t.mem, head, 0);
                t.publish(q);
                return false;
            }
            const ps = Queue.slice(&t.mem, chain, true, 0, take, &pieces) orelse {
                q.put(&t.mem, head, 0);
                continue;
            };
            const start = at;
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
            q.put(&t.mem, head, @intCast(at - start));
        }
        t.publish(q);
        return at == total;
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

    fn resetBackend(ctx: *anyopaque) void {
        const n: *Net = @ptrCast(@alignCast(ctx));
        n.forgetRx();
    }

    fn forgetRx(n: *Net) void {
        n.rx_seen = 0;
        n.rx_bytes = 0;
    }

    /// Counts the posted receive buffers ahead (MRG_RXBUF) until they hold `want` bytes, or
    /// there are no more.
    fn countRx(n: *Net, q: *Queue, want: usize) void {
        const t = &n.transport;
        const avail = q.availableCount(&t.mem);
        if (n.rx_seen > avail) n.forgetRx();
        while (n.rx_bytes < want and n.rx_seen < avail) : (n.rx_seen += 1) {
            const head = q.peek(&t.mem, n.rx_seen) orelse break;
            const size: u32 = @intCast(@min(chainRoom(t, q, head), std.math.maxInt(u32)));
            n.rx_sizes[(q.last_avail +% n.rx_seen) % queue_max] = size;
            n.rx_bytes += size;
        }
    }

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
    try std.testing.expect(!n.deliver("frame", .{}));
    ram.desc(base + 0x1000, 0, base + 0xa000, 64, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[rx_queue], 0);
    try std.testing.expect(n.rxReady());
    try std.testing.expect(n.deliver("frame", .{}));
    try std.testing.expectEqual(hdr_f_data_valid, ram.bytes[0xa000]);
    try std.testing.expectEqual(1, ram.bytes[0xa00a]); // num_buffers
    try std.testing.expectEqualStrings("frame", ram.bytes[0xa00c..0xa011]);
    try std.testing.expectEqual(header_len + 5, ram.memory().read(u32, base + 0x1c08));
    try std.testing.expect(!n.rxReady());
    // A buffer too small for the frame goes back empty.
    ram.desc(base + 0x1000, 1, base + 0xa000, 8, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[rx_queue], 1);
    try std.testing.expect(!n.deliver("frame", .{}));
    try std.testing.expectEqual(0, ram.memory().read(u32, base + 0x1c10));
    // A mirror doesn't wake the host.
    n.mirror = true;
    dev.write(dev.ctx, 0, 0x050, .b32, tx_queue);
    try std.testing.expectEqual(1, kicks);
}

test "Net: a large frame over merged receive buffers (MRG_RXBUF), with its offload header" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var n: Net = undefined;
    n.init(ram.memory(), &gic, 48);
    const base = 0x4000_0000;
    const t = &n.transport;
    t.regs.queues[rx_queue] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00 };
    t.regs.status = mmio.status_driver_ok;
    t.regs.driver_features = f_guest_csum | f_guest_tso4 | f_mrg_rxbuf | mmio.f_version_1;
    try std.testing.expectEqual(Offloads{ .tso4 = true, .tso6 = false, .partial_csum = true }, n.offloads());
    try std.testing.expectEqual(0, n.rxRoom(0, 1000));
    // Three buffers of 32 bytes: 96 - the header for a frame.
    for (0..3) |i| {
        ram.desc(base + 0x1000, @intCast(i), base + 0xa000 + 0x100 * i, 32, queue.test_flags.write, 0);
        ram.offer(&t.regs.queues[rx_queue], @intCast(i));
    }
    try std.testing.expectEqual(96 - header_len, n.rxRoom(0, 1000));
    try std.testing.expectEqual(40, n.rxRoom(0, 40));
    var frame: [50]u8 = undefined;
    for (&frame, 0..) |*b, i| b.* = @intCast(i);
    const meta: RxMeta = .{ .gso_type = gso_tcpv4, .gso_size = 1460, .hdr_len = 54, .partial = true, .csum_start = 34, .csum_offset = 16 };
    try std.testing.expect(n.deliver(&frame, meta));
    // The header: NEEDS_CSUM, TCPv4, its lengths, two buffers.
    try std.testing.expectEqualSlices(u8, &.{ hdr_f_needs_csum, gso_tcpv4, 54, 0, 0xb4, 0x05, 34, 0, 16, 0, 2, 0 }, ram.bytes[0xa000..0xa00c]);
    try std.testing.expectEqualSlices(u8, frame[0..20], ram.bytes[0xa00c..0xa020]);
    try std.testing.expectEqualSlices(u8, frame[20..50], ram.bytes[0xa100..0xa11e]);
    // Both used entries appear together, with their lengths.
    try std.testing.expectEqual(2, ram.memory().read(u16, base + 0x1c02));
    try std.testing.expectEqual(32, ram.memory().read(u32, base + 0x1c08));
    try std.testing.expectEqual(30, ram.memory().read(u32, base + 0x1c10));
    // The third buffer can't take another such frame: nothing is taken.
    try std.testing.expect(!n.deliver(&frame, meta));
    try std.testing.expectEqual(2, ram.memory().read(u16, base + 0x1c02));
    try std.testing.expect(n.deliver(frame[0..20], .{}));
    try std.testing.expectEqual(hdr_f_data_valid, ram.bytes[0xa200]);
    try std.testing.expectEqual(1, ram.bytes[0xa20a]);
}
