//! virtio-console (virtio 1.x, 5.3) on the virtio-mmio transport, with several ports
//! (VIRTIO_CONSOLE_F_MULTIPORT): the page's extra terminals. Ports 0 and 1 are consoles, which
//! Linux makes hvc0 and hvc1 (a getty on each in the demo images: the page's "New terminal").
//! Port 2 is a plain port named org.wasm-vm.clipboard (VIRTIO_CONSOLE_PORT_NAME): Linux makes it
//! /dev/vportNp2 (with udev also /dev/virtio-ports/org.wasm-vm.clipboard), which the desktop
//! image's Weston module uses to share the clipboard with the page (build/wasmvm-clipboard.c).
//! Port 3 is another, named as the QEMU guest agent looks for it (org.qemu.guest_agent.0), so a
//! distribution's own package of the agent finds the page there (web/agent.js).
//! The PL011 stays the main console (ttyAMA0).
//!
//! Each port has a pair of queues: the receive queue, where the driver posts buffers for what the
//! host types, and the transmit queue, where it posts what the guest writes. Port 0's pair is
//! queues 0 and 1, the control pair queues 2 and 3, port p's from 2 + 2p on. Over the control
//! queues the driver says it's ready (DEVICE_READY), the device adds the ports (PORT_ADD), the
//! driver says each is set up (PORT_READY), and the device makes it a console (CONSOLE_PORT) and
//! says the host has it open (PORT_OPEN); a plain port gets its name (PORT_NAME) instead of
//! being made a console. The driver says when a program opens or closes a plain port (PORT_OPEN).
//!
//! Output: when the driver notifies a transmit queue, its chains are copied into the port's
//! output buffer at once and given back (Linux waits for that, spinning), as long as they fit;
//! the host takes the buffer (`take`) after every slice of vCPU 0, which also copies the chains
//! that waited for room. The chains go back without an interrupt (the driver spins for them). The
//! first bytes into an empty buffer wake vCPU 0 (`on_output`), so its
//! worker drains it while it would otherwise sleep. Input: the host hands bytes to `receive`;
//! what the driver has no buffers for yet waits in the port's input buffer until it posts some
//! (a notification of the receive queue). All with the bus's device lock held.
//!
//! The plain ports differ: Linux waits for an interrupt for its written chains (a program's
//! write() doesn't spin), so they go back with one, and Linux throws away what arrives while no
//! program has it open, so their input waits in the device until one has (`receive` takes nothing
//! before that; `isOpen` says whether one has).
//!
//! Not in check mode: the machine has no console there (main.zig `Vm.attachConsole`).

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const Queue = queue.Queue;

pub const device_id = 3;
pub const queue_max = 64;
/// The ports: hvc0 and hvc1 (consoles), then the plain ones: the clipboard's and the guest agent's.
pub const n_ports = 4;
/// The ports that are consoles: 0 up to this.
pub const n_consoles = 2;
/// The plain ports, and their names (PORT_NAME), the guest's /dev/virtio-ports/<name>.
pub const clipboard_port = 2;
pub const clipboard_name = "org.wasm-vm.clipboard";
pub const agent_port = 3;
pub const agent_name = "org.qemu.guest_agent.0";
/// The ports machines had before the guest agent's: a snapshot from then has these only.
const first_ports = 3;
pub const n_queues = 2 + 2 * n_ports;
/// What the guest wrote that the host hasn't taken yet, per port, at most.
pub const out_capacity = 64 << 10;
/// What the host typed that the driver has no buffers for yet, per port, at most.
pub const in_capacity = 4 << 10;
/// Control messages waiting for the driver's buffers, at most.
const ctrl_capacity = 4 * n_ports + 4;

/// Plain port `p`'s name.
fn nameOf(p: u32) []const u8 {
    return switch (p) {
        clipboard_port => clipboard_name,
        agent_port => agent_name,
        else => "",
    };
}

pub const f_multiport: u64 = 1 << 1;

/// Control events (struct virtio_console_control).
pub const Event = struct {
    pub const device_ready = 0;
    pub const port_add = 1;
    pub const port_remove = 2;
    pub const port_ready = 3;
    pub const console_port = 4;
    pub const resize = 5;
    pub const port_open = 6;
    pub const port_name = 7;
};

/// struct virtio_console_control.
pub const Control = extern struct {
    id: u32,
    event: u16,
    value: u16,
};

/// The queue of port `p`'s receive (input: 0) or transmit (output: 1) side.
pub fn queueOf(p: u32, side: u32) u32 {
    return (if (p == 0) 0 else 2 + 2 * p) + side;
}

const ctrl_in = 2;
const ctrl_out = 3;

/// The port a data queue belongs to, and whether it's its transmit side; null for the control pair.
fn portOf(index: u32) ?struct { port: u32, out: bool } {
    if (index == ctrl_in or index == ctrl_out or index >= n_queues) return null;
    return .{ .port = if (index < 2) 0 else (index - 2) / 2, .out = index % 2 == 1 };
}

/// Called when output arrives in an empty buffer.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

pub const Port = struct {
    out: [out_capacity]u8 = undefined,
    out_head: u32 = 0,
    out_len: u32 = 0,
    in: [in_capacity]u8 = undefined,
    in_head: u32 = 0,
    in_len: u32 = 0,
    /// The driver set the port up (PORT_READY), and has it open (PORT_OPEN).
    ready: bool = false,
    open: bool = false,
};

pub const Stats = struct {
    /// Bytes from the guest, and to it.
    out_bytes: u64 = 0,
    in_bytes: u64 = 0,
    /// Transmit notifications, and chains that waited for room in the output buffer.
    kicks: u64 = 0,
    waited: u64 = 0,
};

pub const Console = struct {
    transport: mmio.Transport,
    ports: [n_ports]Port,
    /// Control messages for the driver: `ctrl_len` of them from `ctrl_head` on.
    ctrl: [ctrl_capacity]Control = undefined,
    ctrl_head: u32 = 0,
    ctrl_len: u32 = 0,
    stats: Stats = .{},
    on_output: ?Hook = null,

    /// Sets the device up in place (the transport points back at it).
    pub fn init(c: *Console, mem: queue.Memory, gic: *Gic, irq: u32) void {
        c.transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq };
        c.ports = @splat(.{});
        c.ctrl_head = 0;
        c.ctrl_len = 0;
        c.stats = .{};
        c.on_output = null;
        c.transport.backend = .{
            .ctx = c,
            .device_id = device_id,
            .features = mmio.f_version_1 | mmio.f_indirect_desc | f_multiport,
            .n_queues = n_queues,
            .queue_max = queue_max,
            .config = config,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    pub fn device(c: *Console, base: u64) Device {
        return c.transport.device(base);
    }

    pub fn reset(c: *Console) void {
        c.transport.reset();
    }

    /// Snapshots (vm/snapshot.zig): the transport, the control messages waiting and each port's
    /// state and buffers, then the queues of the guest agent's port.
    pub fn save(c: *const Console, w: *snapshot.Writer) snapshot.Error!void {
        try c.transport.save(w);
        try w.value(c.stats);
        try w.value(c.ctrl_len);
        for (0..c.ctrl_len) |k| try w.value(c.ctrl[(c.ctrl_head + k) % ctrl_capacity]);
        for (&c.ports) |*p| {
            try w.value(p.ready);
            try w.value(p.open);
            try w.value(p.out_len);
            for (0..p.out_len) |k| try w.value(p.out[(p.out_head + k) % out_capacity]);
            try w.value(p.in_len);
            for (0..p.in_len) |k| try w.value(p.in[(p.in_head + k) % in_capacity]);
        }
        try c.transport.saveMore(w);
    }

    /// (A snapshot from before the guest agent's port ends after the others: that guest has no such
    /// port until its driver starts again, so it stays as after a reset.)
    pub fn load(c: *Console, r: *snapshot.Reader) snapshot.Error!void {
        try c.transport.load(r);
        c.stats = try r.counters(Stats);
        const n = try r.value(u32);
        if (n > ctrl_capacity) return error.Corrupt;
        for (c.ctrl[0..n]) |*m| m.* = try r.value(Control);
        c.ctrl_head = 0;
        c.ctrl_len = n;
        c.ports[agent_port] = .{};
        for (&c.ports, 0..) |*p, i| {
            if (i == first_ports and r.at == r.buf.len) return;
            p.ready = try r.value(bool);
            p.open = try r.value(bool);
            const out = try r.value(u32);
            if (out > out_capacity) return error.Corrupt;
            @memcpy(p.out[0..out], try r.bytes(out));
            p.out_head = 0;
            p.out_len = out;
            const in = try r.value(u32);
            if (in > in_capacity) return error.Corrupt;
            @memcpy(p.in[0..in], try r.bytes(in));
            p.in_head = 0;
            p.in_len = in;
        }
        try c.transport.loadMore(r);
    }

    /// Whether a program in the guest has plain port `port` open.
    pub fn isOpen(c: *const Console, port: u32) bool {
        return port >= n_consoles and port < n_ports and c.transport.driverOk() and c.ports[port].open;
    }

    /// Takes what the guest wrote to port `port` into `out` (as much as fits), then copies the
    /// chains that waited for room. Returns how many bytes it took.
    pub fn take(c: *Console, port: u32, out: []u8) usize {
        if (port >= n_ports) return 0;
        const p = &c.ports[port];
        const n = @min(out.len, p.out_len);
        for (0..n) |k| out[k] = p.out[(p.out_head + k) % out_capacity];
        p.out_head = @intCast((p.out_head + n) % out_capacity);
        p.out_len -= @intCast(n);
        if (n > 0) c.transmit(port);
        return n;
    }

    /// Bytes the guest wrote to port `port` that the host hasn't taken.
    pub fn pending(c: *const Console, port: u32) u32 {
        return if (port < n_ports) c.ports[port].out_len else 0;
    }

    /// Queues what the host typed for port `port` and delivers what the driver has buffers for.
    /// Returns how many bytes it took (the rest must wait until the guest read some; for a plain
    /// port, until a program has it open).
    pub fn receive(c: *Console, port: u32, bytes: []const u8) usize {
        if (port >= n_ports or !c.transport.driverOk()) return 0;
        const p = &c.ports[port];
        if (port >= n_consoles and !p.open) return 0;
        const n = @min(bytes.len, in_capacity - p.in_len);
        for (bytes[0..n]) |b| {
            p.in[(p.in_head + p.in_len) % in_capacity] = b;
            p.in_len += 1;
        }
        c.deliverInput(port);
        return n;
    }

    /// Copies the waiting input into the driver's receive buffers.
    fn deliverInput(c: *Console, port: u32) void {
        const t = &c.transport;
        const p = &c.ports[port];
        if (port >= n_consoles and !p.open) return;
        const q = t.queueOf(queueOf(port, 0)) orelse return;
        while (p.in_len > 0) {
            const head = q.pop(&t.mem) orelse return;
            var descs: [8]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            var written: u32 = 0;
            for (chain) |d| {
                if (!d.write or p.in_len == 0) continue;
                const off = t.mem.offset(d.addr, d.len) orelse break;
                var k: u32 = 0;
                while (k < d.len and p.in_len > 0) : (k += 1) {
                    t.mem.ram[@intCast(off + k)] = p.in[p.in_head];
                    p.in_head = (p.in_head + 1) % in_capacity;
                    p.in_len -= 1;
                }
                t.mem.wrote(off, k);
                written += k;
            }
            c.stats.in_bytes += written;
            t.complete(q, head, written);
        }
    }

    /// Copies the transmit queue's chains into the port's output buffer while they fit.
    fn transmit(c: *Console, port: u32) void {
        const t = &c.transport;
        const p = &c.ports[port];
        const q = t.queueOf(queueOf(port, 1)) orelse return;
        const was_empty = p.out_len == 0;
        var done = false;
        while (q.peek(&t.mem, 0)) |head| {
            var descs: [8]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                _ = q.pop(&t.mem);
                t.complete(q, head, 0);
                continue;
            };
            var len: u64 = 0;
            for (chain) |d| {
                if (!d.write) len += d.len;
            }
            // It waits for room; a chain larger than the whole buffer (never from Linux: 32 KiB at
            // most) is cut to it.
            if (len > out_capacity - p.out_len and (len <= out_capacity or p.out_len > 0)) {
                c.stats.waited += 1;
                break;
            }
            _ = q.pop(&t.mem);
            for (chain) |d| {
                if (d.write) continue;
                const bytes = t.mem.bytes(d.addr, d.len) orelse break;
                const n = @min(bytes.len, out_capacity - p.out_len);
                for (bytes[0..n]) |b| {
                    p.out[(p.out_head + p.out_len) % out_capacity] = b;
                    p.out_len += 1;
                }
                c.stats.out_bytes += n;
            }
            q.put(&t.mem, head, 0);
            done = true;
        }
        // No interrupt for a console: its output comes only from hvc's put_chars, which spins until
        // the chain is back (Linux's __send_to_port), and Linux refuses to open a console port as
        // a character device. Each interrupt cost the guest about as much as the write itself. A
        // plain port's writer waits for the interrupt.
        if (done) {
            if (port >= n_consoles) t.publish(q) else q.publish(&t.mem);
        }
        if (was_empty and p.out_len > 0) if (c.on_output) |h| h.f(h.ctx);
    }

    /// Queues a control message for the driver and delivers what it has buffers for.
    fn control(c: *Console, id: u32, event: u16, value: u16) void {
        if (c.ctrl_len == ctrl_capacity) return;
        c.ctrl[(c.ctrl_head + c.ctrl_len) % ctrl_capacity] = .{ .id = id, .event = event, .value = value };
        c.ctrl_len += 1;
        c.deliverControl();
    }

    fn deliverControl(c: *Console) void {
        const t = &c.transport;
        const q = t.queueOf(ctrl_in) orelse return;
        while (c.ctrl_len > 0) {
            const head = q.pop(&t.mem) orelse return;
            var descs: [4]queue.Desc = undefined;
            var pieces: [4]queue.Piece = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            const m = c.ctrl[c.ctrl_head];
            // PORT_NAME: the name follows the message (without a NUL).
            const name: []const u8 = if (m.event == Event.port_name) nameOf(m.id) else "";
            var bytes: [@sizeOf(Control) + @max(clipboard_name.len, agent_name.len)]u8 = undefined;
            std.mem.writeInt(u32, bytes[0..4], m.id, .little);
            std.mem.writeInt(u16, bytes[4..6], m.event, .little);
            std.mem.writeInt(u16, bytes[6..8], m.value, .little);
            @memcpy(bytes[@sizeOf(Control)..][0..name.len], name);
            const len: u32 = @intCast(@sizeOf(Control) + name.len);
            const ps = Queue.slice(&t.mem, chain, true, 0, len, &pieces) orelse {
                t.complete(q, head, 0);
                continue;
            };
            var at: usize = 0;
            for (ps) |piece| {
                @memcpy(t.mem.ram[@intCast(piece.offset)..][0..piece.len], bytes[at..][0..piece.len]);
                t.mem.wrote(piece.offset, piece.len);
                at += piece.len;
            }
            c.ctrl_head = (c.ctrl_head + 1) % ctrl_capacity;
            c.ctrl_len -= 1;
            t.complete(q, head, len);
        }
    }

    /// The driver's control messages.
    fn handleControl(c: *Console) void {
        const t = &c.transport;
        const q = t.queueOf(ctrl_out) orelse return;
        while (q.pop(&t.mem)) |head| {
            defer t.complete(q, head, 0);
            var descs: [4]queue.Desc = undefined;
            var pieces: [4]queue.Piece = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch continue;
            const ps = Queue.slice(&t.mem, chain, false, 0, @sizeOf(Control), &pieces) orelse continue;
            var bytes: [@sizeOf(Control)]u8 = undefined;
            var at: usize = 0;
            for (ps) |piece| {
                @memcpy(bytes[at..][0..piece.len], t.mem.ram[@intCast(piece.offset)..][0..piece.len]);
                at += piece.len;
            }
            const id = std.mem.readInt(u32, bytes[0..4], .little);
            const event = std.mem.readInt(u16, bytes[4..6], .little);
            const value = std.mem.readInt(u16, bytes[6..8], .little);
            switch (event) {
                Event.device_ready => if (value == 1) {
                    for (0..n_ports) |p| c.control(@intCast(p), Event.port_add, 1);
                },
                Event.port_ready => if (id < n_ports and value == 1) {
                    c.ports[id].ready = true;
                    c.control(id, if (id < n_consoles) Event.console_port else Event.port_name, 1);
                    c.control(id, Event.port_open, 1);
                },
                Event.port_open => if (id < n_ports) {
                    const p = &c.ports[id];
                    p.open = value == 1;
                    // What waited for a program to open a plain port goes now; what's left when
                    // it closes is dropped (Linux drops it too), so the next one starts afresh.
                    if (id >= n_consoles) {
                        if (p.open) c.deliverInput(id) else {
                            p.in_head = 0;
                            p.in_len = 0;
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn notify(ctx: *anyopaque, index: u32) void {
        const c: *Console = @ptrCast(@alignCast(ctx));
        switch (index) {
            ctrl_in => c.deliverControl(),
            ctrl_out => c.handleControl(),
            else => {
                const p = portOf(index) orelse return;
                if (p.out) {
                    c.stats.kicks += 1;
                    c.transmit(p.port);
                } else c.deliverInput(p.port);
            },
        }
    }

    fn config(_: *anyopaque, offset: u32) u8 {
        // struct virtio_console_config: cols, rows (no VIRTIO_CONSOLE_F_SIZE: unused), max_nr_ports,
        // emerg_wr.
        return switch (offset) {
            4 => n_ports,
            else => 0,
        };
    }

    fn resetBackend(ctx: *anyopaque) void {
        const c: *Console = @ptrCast(@alignCast(ctx));
        c.ports = @splat(.{});
        c.ctrl_head = 0;
        c.ctrl_len = 0;
    }
};

test "Console: queues of the ports" {
    try std.testing.expectEqual(0, queueOf(0, 0));
    try std.testing.expectEqual(1, queueOf(0, 1));
    try std.testing.expectEqual(4, queueOf(1, 0));
    try std.testing.expectEqual(5, queueOf(1, 1));
    try std.testing.expectEqual(null, portOf(2));
    try std.testing.expectEqual(null, portOf(3));
    try std.testing.expectEqual(1, portOf(5).?.port);
    try std.testing.expectEqual(2, portOf(7).?.port);
    try std.testing.expectEqual(6, queueOf(clipboard_port, 0));
    try std.testing.expect(portOf(5).?.out);
    try std.testing.expect(!portOf(0).?.out);
    try std.testing.expectEqual(agent_port, portOf(9).?.port);
    try std.testing.expect(n_queues <= mmio.max_queues + mmio.max_more);
}

test "Console: the control handshake, output, input" {
    const ram = try std.testing.allocator.create(queue.TestRam);
    defer std.testing.allocator.destroy(ram);
    ram.* = .{};
    var gic: Gic = .{};
    const c = try std.testing.allocator.create(Console);
    defer std.testing.allocator.destroy(c);
    c.init(ram.memory(), &gic, 48);
    var woken: u32 = 0;
    const Wake = struct {
        fn f(ctx: *anyopaque) void {
            const w: *u32 = @ptrCast(@alignCast(ctx));
            w.* += 1;
        }
    };
    c.on_output = .{ .ctx = &woken, .f = Wake.f };
    const base = 0x4000_0000;
    const t = &c.transport;
    for (0..n_queues) |i| {
        const at = base + 0x1000 * @as(u64, i + 1);
        t.queueOf(@intCast(i)).?.* = .{ .num = 8, .ready = true, .desc = at, .driver = at + 0x400, .device = at + 0x800 };
    }
    t.regs.status = mmio.status_driver_ok;
    const dev = c.device(0x0a00_0000);
    try std.testing.expectEqual(device_id, dev.read(dev.ctx, 0, 0x008, .b32));
    try std.testing.expectEqual(n_ports, dev.read(dev.ctx, 0, 0x104, .b32));
    const m = ram.memory();
    // The driver posts 8 control buffers, then says it's ready: the four ports are added.
    for (0..8) |k| {
        const n: u16 = @intCast(k);
        ram.desc(t.regs.queues[ctrl_in].desc, n, base + 0x8000 + 64 * @as(u64, n), 64, queue.test_flags.write, 0);
        ram.offer(&t.regs.queues[ctrl_in], n);
    }
    const send = struct {
        fn f(r: *queue.TestRam, d: Device, q: *const Queue, n: u16, msg: Control) void {
            const at = 0x9000 + 8 * @as(usize, n);
            std.mem.writeInt(u32, r.bytes[at..][0..4], msg.id, .little);
            std.mem.writeInt(u16, r.bytes[at + 4 ..][0..2], msg.event, .little);
            std.mem.writeInt(u16, r.bytes[at + 6 ..][0..2], msg.value, .little);
            r.desc(q.desc, n, base + at, 8, 0, 0);
            r.offer(q, n);
            d.write(d.ctx, 0, 0x050, .b32, ctrl_out);
        }
    }.f;
    send(ram, dev, &t.regs.queues[ctrl_out], 0, .{ .id = 0xffff_ffff, .event = Event.device_ready, .value = 1 });
    try std.testing.expectEqual(4, m.read(u16, t.regs.queues[ctrl_in].device + 2));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, Event.port_add, 0, 1, 0 }, ram.bytes[0x8040..0x8048]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, Event.port_add, 0, 1, 0 }, ram.bytes[0x8080..0x8088]);
    // Port 1 ready: it's made a console and opened.
    send(ram, dev, &t.regs.queues[ctrl_out], 1, .{ .id = 1, .event = Event.port_ready, .value = 1 });
    try std.testing.expect(c.ports[1].ready);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, Event.console_port, 0, 1, 0 }, ram.bytes[0x8100..0x8108]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, Event.port_open, 0, 1, 0 }, ram.bytes[0x8140..0x8148]);
    // Port 2 ready: it gets its name (after the message, the length says how long), and is opened.
    send(ram, dev, &t.regs.queues[ctrl_out], 2, .{ .id = 2, .event = Event.port_ready, .value = 1 });
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, Event.port_name, 0, 1, 0 }, ram.bytes[0x8180..0x8188]);
    try std.testing.expectEqualStrings(clipboard_name, ram.bytes[0x8188..][0..clipboard_name.len]);
    try std.testing.expectEqual(@as(?u32, 8 + clipboard_name.len), m.read(u32, t.regs.queues[ctrl_in].device + 4 + 8 * 6 + 4));
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, Event.port_open, 0, 1, 0 }, ram.bytes[0x81c0..0x81c8]);
    // Port 3 ready: the guest agent's name.
    const again = struct {
        fn f(r: *queue.TestRam, d: Device, q: *Queue) void {
            r.desc(q.desc, 0, base + 0x8000, 64, queue.test_flags.write, 0);
            r.offer(q, 0);
            d.write(d.ctx, 0, 0x050, .b32, ctrl_in);
        }
    }.f;
    again(ram, dev, &t.regs.queues[ctrl_in]);
    send(ram, dev, &t.regs.queues[ctrl_out], 6, .{ .id = agent_port, .event = Event.port_ready, .value = 1 });
    try std.testing.expectEqualSlices(u8, &.{ 3, 0, 0, 0, Event.port_name, 0, 1, 0 }, ram.bytes[0x8000..0x8008]);
    try std.testing.expectEqualStrings(agent_name, ram.bytes[0x8008..][0..agent_name.len]);
    again(ram, dev, &t.regs.queues[ctrl_in]);
    try std.testing.expectEqualSlices(u8, &.{ 3, 0, 0, 0, Event.port_open, 0, 1, 0 }, ram.bytes[0x8000..0x8008]);
    // Port 0 ready: the 2nd message waits for a buffer.
    again(ram, dev, &t.regs.queues[ctrl_in]);
    send(ram, dev, &t.regs.queues[ctrl_out], 3, .{ .id = 0, .event = Event.port_ready, .value = 1 });
    try std.testing.expectEqual(1, c.ctrl_len);
    ram.desc(t.regs.queues[ctrl_in].desc, 0, base + 0x8000, 64, queue.test_flags.write, 0);
    ram.offer(&t.regs.queues[ctrl_in], 0);
    dev.write(dev.ctx, 0, 0x050, .b32, ctrl_in);
    try std.testing.expectEqual(0, c.ctrl_len);

    // A plain port: no input before a program opens it, then it's delivered with an interrupt.
    const crx = &t.regs.queues[queueOf(clipboard_port, 0)];
    ram.desc(crx.desc, 0, base + 0xc000, 16, queue.test_flags.write, 0);
    ram.offer(crx, 0);
    try std.testing.expectEqual(0, c.receive(clipboard_port, "S aGk=\n"));
    try std.testing.expect(!c.isOpen(clipboard_port));
    send(ram, dev, &t.regs.queues[ctrl_out], 4, .{ .id = clipboard_port, .event = Event.port_open, .value = 1 });
    try std.testing.expect(c.isOpen(clipboard_port) and !c.isOpen(agent_port) and !c.isOpen(0));
    t.regs.interrupt_status = 0;
    try std.testing.expectEqual(7, c.receive(clipboard_port, "S aGk=\n"));
    try std.testing.expectEqualStrings("S aGk=\n", ram.bytes[0xc000..0xc007]);
    try std.testing.expect(t.regs.interrupt_status != 0);
    // Its output goes back with an interrupt (a console's without).
    const ctx_ = &t.regs.queues[queueOf(clipboard_port, 1)];
    @memcpy(ram.bytes[0xc100..][0..2], "R\n");
    ram.desc(ctx_.desc, 0, base + 0xc100, 2, 0, 0);
    ram.offer(ctx_, 0);
    t.regs.interrupt_status = 0;
    dev.write(dev.ctx, 0, 0x050, .b32, queueOf(clipboard_port, 1));
    try std.testing.expect(t.regs.interrupt_status != 0);
    var line: [4]u8 = undefined;
    try std.testing.expectEqual(2, c.take(clipboard_port, &line));
    try std.testing.expectEqualStrings("R\n", line[0..2]);
    // Closed: what waited is dropped, and nothing more is taken.
    c.ports[clipboard_port].in_len = 3;
    send(ram, dev, &t.regs.queues[ctrl_out], 5, .{ .id = clipboard_port, .event = Event.port_open, .value = 0 });
    try std.testing.expectEqual(0, c.ports[clipboard_port].in_len);
    try std.testing.expectEqual(0, c.receive(clipboard_port, "x"));
    try std.testing.expectEqual(1, woken);
    woken = 0;
    c.stats = .{};

    // Output on port 1: copied at once, the chain given back, vCPU 0 woken once.
    const tx = &t.regs.queues[queueOf(1, 1)];
    @memcpy(ram.bytes[0xa000..][0..6], "hello\n");
    ram.desc(tx.desc, 0, base + 0xa000, 6, 0, 0);
    ram.offer(tx, 0);
    dev.write(dev.ctx, 0, 0x050, .b32, queueOf(1, 1));
    try std.testing.expectEqual(1, m.read(u16, tx.device + 2));
    try std.testing.expectEqual(6, c.pending(1));
    try std.testing.expectEqual(0, c.pending(0));
    try std.testing.expectEqual(1, woken);
    var out: [16]u8 = undefined;
    try std.testing.expectEqual(4, c.take(1, out[0..4]));
    try std.testing.expectEqualStrings("hell", out[0..4]);
    try std.testing.expectEqual(2, c.take(1, &out));
    try std.testing.expectEqualStrings("o\n", out[0..2]);

    // A chain that doesn't fit waits until the host took enough.
    c.ports[1].out_len = out_capacity - 2;
    ram.desc(tx.desc, 1, base + 0xa000, 6, 0, 0);
    ram.offer(tx, 1);
    dev.write(dev.ctx, 0, 0x050, .b32, queueOf(1, 1));
    try std.testing.expectEqual(1, m.read(u16, tx.device + 2));
    try std.testing.expectEqual(1, c.stats.waited);
    try std.testing.expectEqual(8, c.take(1, out[0..8]));
    try std.testing.expectEqual(2, m.read(u16, tx.device + 2));
    try std.testing.expectEqual(out_capacity - 10 + 6, c.pending(1));

    // Input on port 0: into the driver's buffer, the rest waits for the next one.
    const rx = &t.regs.queues[queueOf(0, 0)];
    ram.desc(rx.desc, 0, base + 0xb000, 3, queue.test_flags.write, 0);
    ram.offer(rx, 0);
    try std.testing.expectEqual(5, c.receive(0, "ls -l"));
    try std.testing.expectEqualStrings("ls ", ram.bytes[0xb000..0xb003]);
    try std.testing.expectEqual(3, m.read(u32, rx.device + 8));
    try std.testing.expectEqual(2, c.ports[0].in_len);
    ram.desc(rx.desc, 1, base + 0xb010, 16, queue.test_flags.write, 0);
    ram.offer(rx, 1);
    dev.write(dev.ctx, 0, 0x050, .b32, queueOf(0, 0));
    try std.testing.expectEqualStrings("-l", ram.bytes[0xb010..0xb012]);
    try std.testing.expectEqual(5, c.stats.in_bytes);

    // The guest agent's port, whose queues are the transport's `more`: a program opens it, reads what
    // the page sends and writes its answer.
    send(ram, dev, &t.regs.queues[ctrl_out], 7, .{ .id = agent_port, .event = Event.port_open, .value = 1 });
    const arx = t.queueOf(queueOf(agent_port, 0)).?;
    ram.desc(arx.desc, 0, base + 0xc200, 16, queue.test_flags.write, 0);
    ram.offer(arx, 0);
    try std.testing.expectEqual(3, c.receive(agent_port, "{}\n"));
    try std.testing.expectEqualStrings("{}\n", ram.bytes[0xc200..0xc203]);
    const atx = t.queueOf(queueOf(agent_port, 1)).?;
    ram.desc(atx.desc, 0, base + 0xc200, 3, 0, 0);
    ram.offer(atx, 0);
    dev.write(dev.ctx, 0, 0x050, .b32, queueOf(agent_port, 1));
    try std.testing.expectEqual(3, c.pending(agent_port));

    // A snapshot has them; one from before the port was there ends after the clipboard's port.
    const buf = try std.testing.allocator.alloc(u8, 256 << 10);
    defer std.testing.allocator.free(buf);
    var w: snapshot.Writer = .{ .buf = buf };
    try c.save(&w);
    const d = try std.testing.allocator.create(Console);
    defer std.testing.allocator.destroy(d);
    d.init(ram.memory(), &gic, 49);
    var r: snapshot.Reader = .{ .buf = buf[0..w.end] };
    try d.load(&r);
    try r.done();
    try std.testing.expect(d.isOpen(agent_port));
    try std.testing.expectEqual(3, d.pending(agent_port));
    try std.testing.expectEqual(c.transport.more, d.transport.more);
    const agents = 1 + 1 + 4 + 3 + 4 + mmio.max_more * (2 + 1 + 3 * 8 + 2 * 2);
    r = .{ .buf = buf[0 .. w.end - agents] };
    try d.load(&r);
    try r.done();
    try std.testing.expect(d.isOpen(clipboard_port) == c.isOpen(clipboard_port) and !d.isOpen(agent_port));
    try std.testing.expectEqual(@as([mmio.max_more]Queue, @splat(.{})), d.transport.more);
    try std.testing.expectEqual(0, d.receive(agent_port, "{}\n"));
    r = .{ .buf = buf[0 .. w.end - 1] };
    try std.testing.expectError(error.Corrupt, d.load(&r));

    // A reset forgets everything.
    c.reset();
    try std.testing.expect(!t.more[0].ready);
    try std.testing.expectEqual(0, c.pending(1));
    try std.testing.expect(!c.ports[1].ready);
}
