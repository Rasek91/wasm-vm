//! virtio-input (virtio 1.x, 5.8) on the virtio-mmio transport: a keyboard, an absolute pointer
//! (a tablet: the page's pointer position, no pointer lock needed) or a relative mouse (pointer
//! lock), each its own device. The driver learns what the device reports from the configuration
//! space (name, ids, event types and codes, axis ranges: `select`/`subsel` pick what it reads)
//! and posts 8-byte buffers on the event queue, one evdev event (struct virtio_input_event) each.
//!
//! The host hands events to `send` in batches that end with a SYN_REPORT (web/display.js maps DOM
//! events to evdev codes); they wait in the device's ring until the driver has buffers posted, and
//! a notification of the event queue (new buffers) delivers more. A batch that doesn't fit the
//! ring, or comes before the driver is ready, is dropped whole. The status queue (LEDs) is
//! consumed and ignored. The keyboard has a power key (KEY_POWER), the machine's power button: the
//! page's Power off presses it, no key of the display does (web/keymap.js has none), so a machine
//! without a display has a keyboard too. Both with the bus's device lock held. Check mode's reference device gets
//! the same batches at the same points, so it delivers the same events.

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Queue = queue.Queue;

pub const device_id = 18;
pub const queue_max = 64;
pub const event_queue = 0;
pub const status_queue = 1;
/// Events waiting for buffers at most.
pub const ring_capacity = 256;

pub const Kind = enum(u32) { keyboard, tablet, mouse };

/// Event types and codes (include/uapi/linux/input-event-codes.h).
pub const ev_syn = 0x00;
pub const ev_key = 0x01;
pub const ev_rel = 0x02;
pub const ev_abs = 0x03;
pub const ev_rep = 0x14;
pub const syn_report = 0;
pub const key_power = 116;
pub const key_f13 = 183;
pub const key_f24 = 194;
pub const btn_left = 0x110;
pub const btn_extra = 0x114;
pub const rel_x = 0x00;
pub const rel_y = 0x01;
pub const rel_hwheel = 0x06;
pub const rel_wheel = 0x08;
pub const abs_x = 0x00;
pub const abs_y = 0x01;
/// The tablet's axes go from 0 to this.
pub const abs_max = 32767;
const bus_virtual = 0x06;

/// Configuration selectors (enum virtio_input_config_select).
pub const Select = struct {
    pub const unset = 0x00;
    pub const id_name = 0x01;
    pub const id_serial = 0x02;
    pub const id_devids = 0x03;
    pub const prop_bits = 0x10;
    pub const ev_bits = 0x11;
    pub const abs_info = 0x12;
};

/// struct virtio_input_event.
pub const Event = extern struct {
    type: u16,
    code: u16,
    value: u32,
};

pub const Stats = struct {
    /// Events taken, delivered to the driver, dropped (in batches that didn't fit).
    events: u64 = 0,
    delivered: u64 = 0,
    dropped: u64 = 0,
    /// Status buffers (LEDs) the driver sent.
    status: u64 = 0,
};

pub const Input = struct {
    transport: mmio.Transport,
    kind: Kind = .keyboard,
    /// What the configuration space shows (the driver writes these).
    select: u8 = 0,
    subsel: u8 = 0,
    /// Events waiting for buffers: `len` of them from `head` on.
    ring: [ring_capacity]Event = undefined,
    head: u32 = 0,
    len: u32 = 0,
    stats: Stats = .{},

    /// Sets the device up in place (the transport points back at it).
    pub fn init(i: *Input, mem: queue.Memory, gic: *Gic, irq: u32, kind: Kind) void {
        i.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq }, .kind = kind };
        i.setBackend();
    }

    fn setBackend(i: *Input) void {
        i.transport.backend = .{
            .ctx = i,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc,
            .n_queues = 2,
            .queue_max = queue_max,
            .config = config,
            .config_write = configWrite,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    pub fn device(i: *Input, base: u64) Device {
        return i.transport.device(base);
    }

    pub fn reset(i: *Input) void {
        i.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping this
    /// device's own memory and GIC.
    pub fn copyFrom(i: *Input, other: *const Input) void {
        const transport = i.transport;
        i.* = other.*;
        i.transport = transport;
        i.transport.regs = other.transport.regs;
        i.setBackend();
    }

    /// Snapshots (vm/snapshot.zig): the transport, the configuration selection and the events
    /// waiting.
    pub fn save(i: *const Input, w: *snapshot.Writer) snapshot.Error!void {
        try i.transport.save(w);
        try w.value(i.kind);
        try w.value(i.select);
        try w.value(i.subsel);
        try w.value(i.stats);
        try w.value(i.len);
        for (0..i.len) |k| try w.value(i.ring[(i.head + k) % ring_capacity]);
    }

    pub fn load(i: *Input, r: *snapshot.Reader) snapshot.Error!void {
        try i.transport.load(r);
        if (try r.value(Kind) != i.kind) return error.Corrupt;
        i.select = try r.value(u8);
        i.subsel = try r.value(u8);
        i.stats = try r.counters(Stats);
        const n = try r.value(u32);
        if (n > ring_capacity) return error.Corrupt;
        for (i.ring[0..n]) |*e| e.* = try r.value(Event);
        i.head = 0;
        i.len = n;
    }

    /// Queues a batch of events and delivers what the driver has buffers for; false (the batch
    /// dropped) if the driver isn't ready or the ring has no room for all of it.
    pub fn send(i: *Input, events: []const Event) bool {
        if (!i.transport.driverOk() or events.len > ring_capacity - i.len) {
            i.stats.dropped += events.len;
            return false;
        }
        for (events) |e| {
            i.ring[(i.head + i.len) % ring_capacity] = e;
            i.len += 1;
        }
        i.stats.events += events.len;
        i.deliver();
        return true;
    }

    /// Events waiting for buffers.
    pub fn waiting(i: *const Input) u32 {
        return i.len;
    }

    /// Writes waiting events into the driver's buffers, one each.
    fn deliver(i: *Input) void {
        const t = &i.transport;
        if (!t.driverOk()) return;
        const q = t.queueOf(event_queue) orelse return;
        while (i.len > 0) {
            const head = q.pop(&t.mem) orelse return;
            var descs: [4]queue.Desc = undefined;
            var pieces: [4]queue.Piece = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            const ps = Queue.slice(&t.mem, chain, true, 0, @sizeOf(Event), &pieces) orelse {
                t.complete(q, head, 0);
                continue;
            };
            const e = i.ring[i.head];
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u16, bytes[0..2], e.type, .little);
            std.mem.writeInt(u16, bytes[2..4], e.code, .little);
            std.mem.writeInt(u32, bytes[4..8], e.value, .little);
            var at: usize = 0;
            for (ps) |p| {
                @memcpy(t.mem.ram[@intCast(p.offset)..][0..p.len], bytes[at..][0..p.len]);
                t.mem.wrote(p.offset, p.len);
                at += p.len;
            }
            i.head = (i.head + 1) % ring_capacity;
            i.len -= 1;
            i.stats.delivered += 1;
            t.complete(q, head, @sizeOf(Event));
        }
    }

    fn notify(ctx: *anyopaque, index: u32) void {
        const i: *Input = @ptrCast(@alignCast(ctx));
        const t = &i.transport;
        if (index == event_queue) return i.deliver();
        const q = t.queueOf(status_queue) orelse return;
        while (q.pop(&t.mem)) |head| {
            i.stats.status += 1;
            t.complete(q, head, 0);
        }
    }

    fn name(i: *const Input) []const u8 {
        return switch (i.kind) {
            .keyboard => "wasm-vm keyboard",
            .tablet => "wasm-vm tablet",
            .mouse => "wasm-vm mouse",
        };
    }

    /// The configuration's payload for the current select/subsel into `out`; returns its size.
    pub fn payload(i: *const Input, out: *[128]u8) u8 {
        @memset(out, 0);
        switch (i.select) {
            Select.id_name => {
                const n = i.name();
                @memcpy(out[0..n.len], n);
                return @intCast(n.len);
            },
            Select.id_serial => {
                out[0] = '0' + @as(u8, @intCast(@intFromEnum(i.kind)));
                return 1;
            },
            Select.id_devids => {
                // bustype, vendor, product, version.
                std.mem.writeInt(u16, out[0..2], bus_virtual, .little);
                std.mem.writeInt(u16, out[4..6], @intCast(@intFromEnum(i.kind) + 1), .little);
                std.mem.writeInt(u16, out[6..8], 1, .little);
                return 8;
            },
            Select.ev_bits => return i.bits(i.subsel, out),
            Select.abs_info => {
                if (i.kind != .tablet or (i.subsel != abs_x and i.subsel != abs_y)) return 0;
                // min, max, fuzz, flat, res.
                std.mem.writeInt(u32, out[4..8], abs_max, .little);
                return 20;
            },
            else => return 0,
        }
    }

    /// The codes of event type `ev` the device reports, as a bitmap.
    fn bits(i: *const Input, ev: u8, out: *[128]u8) u8 {
        var size: u8 = 0;
        const set = struct {
            fn f(o: *[128]u8, s: *u8, code: u16) void {
                o[code / 8] |= @as(u8, 1) << @intCast(code % 8);
                s.* = @max(s.*, @as(u8, @intCast(code / 8 + 1)));
            }
        }.f;
        switch (i.kind) {
            .keyboard => switch (ev) {
                ev_key => {
                    var c: u16 = 1;
                    while (c < 128) : (c += 1) set(out, &size, c);
                    c = key_f13;
                    while (c <= key_f24) : (c += 1) set(out, &size, c);
                },
                // Any size: the kernel repeats held keys itself.
                ev_rep => size = 1,
                else => {},
            },
            .tablet, .mouse => switch (ev) {
                ev_key => {
                    var c: u16 = btn_left;
                    while (c <= btn_extra) : (c += 1) set(out, &size, c);
                },
                ev_rel => {
                    if (i.kind == .mouse) {
                        set(out, &size, rel_x);
                        set(out, &size, rel_y);
                    }
                    set(out, &size, rel_hwheel);
                    set(out, &size, rel_wheel);
                },
                ev_abs => if (i.kind == .tablet) {
                    set(out, &size, abs_x);
                    set(out, &size, abs_y);
                },
                else => {},
            },
        }
        return size;
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const i: *Input = @ptrCast(@alignCast(ctx));
        // struct virtio_input_config: select, subsel, size, reserved[5], the payload.
        var p: [128]u8 = undefined;
        const size = i.payload(&p);
        return switch (offset) {
            0 => i.select,
            1 => i.subsel,
            2 => size,
            3...7 => 0,
            8...135 => p[offset - 8],
            else => 0,
        };
    }

    fn configWrite(ctx: *anyopaque, offset: u32, value: u8) void {
        const i: *Input = @ptrCast(@alignCast(ctx));
        switch (offset) {
            0 => i.select = value,
            1 => i.subsel = value,
            else => {},
        }
    }

    fn resetBackend(ctx: *anyopaque) void {
        const i: *Input = @ptrCast(@alignCast(ctx));
        i.head = 0;
        i.len = 0;
        i.select = 0;
        i.subsel = 0;
    }
};

test "Input: configuration space" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    var devs: [3]Input = undefined;
    for (&devs, std.enums.values(Kind)) |*d, k| d.init(ram.memory(), &gic, 48, k);
    const rd = struct {
        fn f(i: *Input, sel: u8, sub: u8) struct { size: u8, data: []const u8 } {
            const dev = i.device(0x0a00_0000);
            // The driver writes select and subsel, then reads size and the payload.
            dev.write(dev.ctx, 0, 0x100, .b8, sel);
            dev.write(dev.ctx, 0, 0x101, .b8, sub);
            const size: u8 = @intCast(dev.read(dev.ctx, 0, 0x102, .b8));
            const S = struct {
                var buf: [128]u8 = undefined;
            };
            for (0..size) |n| S.buf[n] = @intCast(dev.read(dev.ctx, 0, 0x108 + n, .b8));
            return .{ .size = size, .data = S.buf[0..size] };
        }
    }.f;
    const has = struct {
        fn f(bitmap: []const u8, code: u16) bool {
            return code / 8 < bitmap.len and bitmap[code / 8] >> @intCast(code % 8) & 1 != 0;
        }
    }.f;
    const kbd = &devs[0];
    try std.testing.expectEqual(device_id, kbd.device(0).read(kbd, 0, 0x008, .b32));
    try std.testing.expectEqualStrings("wasm-vm keyboard", rd(kbd, Select.id_name, 0).data);
    try std.testing.expectEqualStrings("wasm-vm tablet", rd(&devs[1], Select.id_name, 0).data);
    try std.testing.expectEqualSlices(u8, &.{ bus_virtual, 0, 0, 0, 1, 0, 1, 0 }, rd(kbd, Select.id_devids, 0).data);
    // Keys (KEY_A, KEY_LEFTSHIFT, KEY_F24), the power button, autorepeat, no other event types. (udev
    // takes a device with keys below 0x100 for a "power-switch", and systemd-logind then listens to
    // it if it has KEY_POWER; it is a keyboard to udev if it has all of 1 to 31.)
    const keys = rd(kbd, Select.ev_bits, ev_key).data;
    try std.testing.expectEqual(key_f24 / 8 + 1, keys.len);
    for ([_]u16{ 1, 30, 42, key_power, 127, key_f13, key_f24 }) |c| try std.testing.expect(has(keys, c));
    for ([_]u16{ 0, 128, btn_left }) |c| try std.testing.expect(!has(keys, c));
    try std.testing.expectEqual(1, rd(kbd, Select.ev_bits, ev_rep).size);
    try std.testing.expectEqual(0, rd(kbd, Select.ev_bits, ev_rel).size);
    try std.testing.expectEqual(0, rd(kbd, Select.ev_bits, ev_abs).size);
    try std.testing.expectEqual(0, rd(kbd, Select.abs_info, abs_x).size);
    try std.testing.expectEqual(0, rd(kbd, Select.unset, 0).size);
    // The tablet: buttons, the wheels, ABS_X and ABS_Y from 0 to 32767.
    const tab = &devs[1];
    const buttons = rd(tab, Select.ev_bits, ev_key).data;
    try std.testing.expect(has(buttons, btn_left) and has(buttons, btn_extra) and !has(buttons, 30));
    const tabrel = rd(tab, Select.ev_bits, ev_rel).data;
    try std.testing.expect(has(tabrel, rel_wheel) and !has(tabrel, rel_x));
    const abs = rd(tab, Select.ev_bits, ev_abs).data;
    try std.testing.expectEqualSlices(u8, &.{0b11}, abs);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0xff, 0x7f, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, rd(tab, Select.abs_info, abs_y).data);
    try std.testing.expectEqual(0, rd(tab, Select.abs_info, 2).size);
    try std.testing.expectEqual(0, rd(tab, Select.ev_bits, ev_rep).size);
    // The mouse: relative axes, no absolute ones.
    const mouse = &devs[2];
    const rel = rd(mouse, Select.ev_bits, ev_rel).data;
    try std.testing.expect(has(rel, rel_x) and has(rel, rel_y) and has(rel, rel_wheel));
    try std.testing.expectEqual(0, rd(mouse, Select.ev_bits, ev_abs).size);
    // Writes elsewhere change nothing; reset clears the selection.
    const dev = mouse.device(0x0a00_0000);
    dev.write(dev.ctx, 0, 0x104, .b32, 0xffff_ffff);
    try std.testing.expectEqual(Select.ev_bits, dev.read(dev.ctx, 0, 0x100, .b8));
    dev.write(dev.ctx, 0, 0x070, .b32, 0);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 0x100, .b16));
}

test "Input: events into the driver's buffers, waiting for them, dropped batches, status" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    var i: Input = undefined;
    i.init(ram.memory(), &gic, 48, .keyboard);
    const base = 0x4000_0000;
    const t = &i.transport;
    t.regs.queues[event_queue] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00 };
    t.regs.queues[status_queue] = .{ .num = 8, .ready = true, .desc = base + 0x2000, .driver = base + 0x2800, .device = base + 0x2c00 };
    const press = [_]Event{ .{ .type = ev_key, .code = 30, .value = 1 }, .{ .type = ev_syn, .code = syn_report, .value = 0 } };
    // Before the driver is ready: dropped.
    try std.testing.expect(!i.send(&press));
    try std.testing.expectEqual(2, i.stats.dropped);
    t.regs.status = mmio.status_driver_ok;
    const m = ram.memory();
    const post = struct {
        fn f(r: *queue.TestRam, q: *const queue.Queue, n: u16) void {
            r.desc(q.desc, n, base + 0x8000 + 8 * @as(u64, n), 8, queue.test_flags.write, 0);
            r.offer(q, n);
        }
    }.f;
    // Two buffers for a batch of two, then a third event waits for a buffer.
    post(ram, &t.regs.queues[event_queue], 0);
    post(ram, &t.regs.queues[event_queue], 1);
    try std.testing.expect(i.send(&press));
    try std.testing.expectEqual(2, m.read(u16, base + 0x1c02));
    try std.testing.expectEqual(mmio.int_used, t.regs.interrupt_status);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 30, 0, 1, 0, 0, 0 }, ram.bytes[0x8000..0x8008]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, ram.bytes[0x8008..0x8010]);
    try std.testing.expectEqual(8, m.read(u32, base + 0x1c08));
    const release = [_]Event{ .{ .type = ev_key, .code = 30, .value = 0 }, .{ .type = ev_syn, .code = syn_report, .value = 0 } };
    try std.testing.expect(i.send(&release));
    try std.testing.expectEqual(2, i.waiting());
    // New buffers: the notification delivers the rest.
    post(ram, &t.regs.queues[event_queue], 2);
    post(ram, &t.regs.queues[event_queue], 3);
    const dev = i.device(0x0a00_0000);
    dev.write(dev.ctx, 0, 0x050, .b32, event_queue);
    try std.testing.expectEqual(0, i.waiting());
    try std.testing.expectEqual(4, i.stats.delivered);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 30, 0, 0, 0, 0, 0 }, ram.bytes[0x8010..0x8018]);
    // A batch larger than the ring's room is dropped whole.
    var many: [ring_capacity]Event = @splat(press[0]);
    try std.testing.expect(i.send(many[0 .. ring_capacity - 1]));
    try std.testing.expect(!i.send(&press));
    try std.testing.expectEqual(ring_capacity - 1, i.waiting());
    try std.testing.expectEqual(4 + ring_capacity - 1, i.stats.events);
    // The reference copy has the same events waiting.
    var mirror: Input = undefined;
    mirror.init(ram.memory(), &gic, 49, .tablet);
    mirror.copyFrom(&i);
    try std.testing.expectEqual(Kind.keyboard, mirror.kind);
    try std.testing.expectEqual(ring_capacity - 1, mirror.waiting());
    try std.testing.expectEqual(49, mirror.transport.irq);
    // Status buffers (LEDs) are taken and given back.
    ram.desc(base + 0x2000, 0, base + 0x9000, 8, 0, 0);
    ram.offer(&t.regs.queues[status_queue], 0);
    dev.write(dev.ctx, 0, 0x050, .b32, status_queue);
    try std.testing.expectEqual(1, m.read(u16, base + 0x2c02));
    try std.testing.expectEqual(1, i.stats.status);
    // A reset forgets the events.
    i.reset();
    try std.testing.expectEqual(0, i.waiting());
}
