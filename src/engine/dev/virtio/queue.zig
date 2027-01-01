//! Split virtqueues (virtio 1.x, 2.7): the descriptor table, the driver's available ring and the
//! device's used ring, all in guest RAM. A request is a chain of descriptors, each a buffer the
//! device reads or writes; a descriptor with the INDIRECT flag points to a table of further
//! descriptors instead (VIRTIO_RING_F_INDIRECT_DESC).
//!
//! The device takes chains off the available ring (`pop`, `walk`) when the driver notifies it, and
//! hands them back on the used ring (`push`) when it is done, in any order. The driver notifies for
//! every batch, and the device interrupts for every completion unless the driver set
//! VIRTQ_AVAIL_F_NO_INTERRUPT.
//!
//! Event indexes (VIRTIO_RING_F_EVENT_IDX) aren't offered: they'd save nothing that can be measured.
//! The host completes requests between vCPU 0's slices, and the line stays high until the driver
//! acknowledges it, so all completions of one poll are one interrupt already (16 readers at a disk: 4.7
//! requests per interrupt). One request at a time (a disk read, 9P, a ping) takes its notification and
//! its interrupt with event indexes too. They do drop the notifications of a guest that floods the
//! network (80,000 datagrams: 3,700 instead of 80,000), but one is an MMIO write of under 1 us.
//!
//! The rings' indexes are read and written atomically: the driver on another vCPU reads the used
//! index while the device writes it.

const std = @import("std");

/// Guest RAM as a device sees it (DMA). Every write must be reported with `wrote`, after it
/// happened: the machine drops translated code of those pages and check mode compares them.
pub const Memory = struct {
    ram: []u8,
    /// The guest-physical address of `ram[0]`.
    base: u64,
    ctx: *anyopaque,
    note: *const fn (ctx: *anyopaque, offset: u64, len: u64) void,

    /// The RAM offset of the guest-physical range [addr, addr + len), if it lies in RAM.
    pub fn offset(m: *const Memory, addr: u64, len: u64) ?u64 {
        const off = addr -% m.base;
        if (off >= m.ram.len or m.ram.len - off < len) return null;
        return off;
    }

    pub fn bytes(m: *const Memory, addr: u64, len: u64) ?[]u8 {
        const off = m.offset(addr, len) orelse return null;
        return m.ram[@intCast(off)..][0..@intCast(len)];
    }

    pub fn read(m: *const Memory, comptime T: type, addr: u64) ?T {
        const p = m.bytes(addr, @sizeOf(T)) orelse return null;
        return std.mem.readInt(T, p[0..@sizeOf(T)], .little);
    }

    pub fn write(m: *const Memory, comptime T: type, addr: u64, value: T) bool {
        const off = m.offset(addr, @sizeOf(T)) orelse return false;
        std.mem.writeInt(T, m.ram[@intCast(off)..][0..@sizeOf(T)], value, .little);
        m.wrote(off, @sizeOf(T));
        return true;
    }

    /// An aligned atomic 16-bit access (the rings' indexes).
    fn index(m: *const Memory, addr: u64) ?*u16 {
        if (addr % 2 != 0) return null;
        const p = m.bytes(addr, 2) orelse return null;
        return @ptrCast(@alignCast(p.ptr));
    }

    pub fn wrote(m: *const Memory, off: u64, len: u64) void {
        if (len > 0) m.note(m.ctx, off, len);
    }
};

/// One buffer of a chain.
pub const Desc = struct {
    addr: u64,
    len: u32,
    /// Device-writable (else device-readable).
    write: bool,
};

const flag_next = 1;
const flag_write = 2;
const flag_indirect = 4;
/// VIRTQ_AVAIL_F_NO_INTERRUPT.
const avail_no_interrupt = 1;

pub const Error = error{
    /// An index outside the table, a ring or table outside RAM, a loop, nested indirection, or a
    /// readable buffer after a writable one.
    Malformed,
    /// More descriptors than the caller has room for.
    TooLong,
};

/// The addresses are the guest's, so what's added to them saturates: the last addresses are outside
/// RAM like any other that is.
pub const Queue = struct {
    /// Queue size (QueueNum): a power of 2 up to the device's maximum.
    num: u16 = 0,
    ready: bool = false,
    /// Guest-physical addresses of the descriptor table, the available ring (driver area) and
    /// the used ring (device area).
    desc: u64 = 0,
    driver: u64 = 0,
    device: u64 = 0,
    /// The next available ring entry to take.
    last_avail: u16 = 0,
    /// The used ring's index as the device last wrote it.
    used_idx: u16 = 0,

    /// The head of the next available chain, if the driver made one available.
    pub fn pop(q: *Queue, m: *const Memory) ?u16 {
        if (!q.ready or q.num == 0) return null;
        const idx = m.index(q.driver +| 2) orelse return null;
        if (@atomicLoad(u16, idx, .acquire) == q.last_avail) return null;
        const head = m.read(u16, q.driver +| 4 +| 2 * @as(u64, q.last_avail % q.num)) orelse return null;
        q.last_avail +%= 1;
        return head;
    }

    /// Whether the driver made a chain available that `pop` would take.
    pub fn available(q: *const Queue, m: *const Memory) bool {
        if (!q.ready or q.num == 0) return false;
        const idx = m.index(q.driver +| 2) orelse return false;
        return @atomicLoad(u16, idx, .acquire) != q.last_avail;
    }

    /// The buffers of the chain at `head` in order, indirect tables followed, into `out`.
    pub fn walk(q: *const Queue, m: *const Memory, head: u16, out: []Desc) Error![]Desc {
        var n: usize = 0;
        var table = q.desc;
        var size: u32 = q.num;
        var i: u32 = head;
        var steps: u32 = 0;
        var indirect = false;
        var writable = false;
        while (true) {
            if (i >= size or steps >= size) return error.Malformed;
            steps += 1;
            const at = table +| 16 * @as(u64, i);
            const raw = m.bytes(at, 16) orelse return error.Malformed;
            const addr = std.mem.readInt(u64, raw[0..8], .little);
            const len = std.mem.readInt(u32, raw[8..12], .little);
            const flags = std.mem.readInt(u16, raw[12..14], .little);
            const next = std.mem.readInt(u16, raw[14..16], .little);
            if (flags & flag_indirect != 0) {
                // Only as the chain's only descriptor of the main table, never nested (2.7.5.3.1).
                if (indirect or flags & flag_next != 0 or len % 16 != 0 or len == 0) return error.Malformed;
                if (m.offset(addr, len) == null) return error.Malformed;
                indirect = true;
                table = addr;
                size = len / 16;
                i = 0;
                steps = 0;
                continue;
            }
            const w = flags & flag_write != 0;
            if (writable and !w) return error.Malformed;
            writable = w;
            if (n == out.len) return error.TooLong;
            out[n] = .{ .addr = addr, .len = len, .write = w };
            n += 1;
            if (flags & flag_next == 0) return out[0..n];
            i = next;
        }
    }

    /// Returns the chain at `head` to the driver, with `len` bytes written into its buffers.
    pub fn push(q: *Queue, m: *const Memory, head: u16, len: u32) void {
        q.put(m, head, len);
        q.publish(m);
    }

    /// Writes the used ring's entry for `head` without the driver seeing it yet: `publish` shows
    /// every entry put so far at once (a frame in several buffers, which the driver must find
    /// all there).
    pub fn put(q: *Queue, m: *const Memory, head: u16, len: u32) void {
        if (q.num == 0) return;
        const entry = q.device +| 4 +| 8 * @as(u64, q.used_idx % q.num);
        _ = m.write(u32, entry, head);
        _ = m.write(u32, entry +| 4, len);
        q.used_idx +%= 1;
    }

    /// Makes the used entries put so far visible to the driver.
    pub fn publish(q: *Queue, m: *const Memory) void {
        if (q.num == 0) return;
        const idx = m.index(q.device +| 2) orelse return;
        // Before `wantsInterrupt` reads the flags, which the driver may be changing on another vCPU: it
        // allows interrupts and then looks at this index once more. Were the two the other way round here
        // (as ARM and x86 may have them after a release), both could miss each other.
        @atomicStore(u16, idx, q.used_idx, .seq_cst);
        m.wrote(q.device + 2 - m.base, 2);
    }

    /// How many chains the driver made available that `pop` hasn't taken yet.
    pub fn availableCount(q: *const Queue, m: *const Memory) u16 {
        if (!q.ready or q.num == 0) return 0;
        const idx = m.index(q.driver +| 2) orelse return 0;
        const avail = @atomicLoad(u16, idx, .acquire) -% q.last_avail;
        return if (avail > q.num) 0 else avail;
    }

    /// The head of the available chain `ahead` entries after the next one `pop` would take,
    /// without taking it; null if the driver hasn't made that many available.
    pub fn peek(q: *const Queue, m: *const Memory, ahead: u16) ?u16 {
        if (!q.ready or q.num == 0) return null;
        const idx = m.index(q.driver +| 2) orelse return null;
        const avail = @atomicLoad(u16, idx, .acquire) -% q.last_avail;
        if (ahead >= avail or avail > q.num) return null;
        return m.read(u16, q.driver +| 4 +| 2 * @as(u64, (q.last_avail +% ahead) % q.num));
    }

    /// Whether the driver wants an interrupt for used buffers (asked after `publish`).
    pub fn wantsInterrupt(q: *const Queue, m: *const Memory) bool {
        const flags = m.index(q.driver) orelse return true;
        return @atomicLoad(u16, flags, .seq_cst) & avail_no_interrupt == 0;
    }

    /// The byte range [from, from + len) of the readable (or writable) part of a chain as RAM
    /// pieces, into `out`; null if it runs past that part or outside RAM.
    pub fn slice(m: *const Memory, descs: []const Desc, writable: bool, from: u64, len: u64, out: []Piece) ?[]Piece {
        var n: usize = 0;
        var at: u64 = 0;
        var left = len;
        for (descs) |d| {
            if (d.write != writable) continue;
            if (left == 0) break;
            const end = at + d.len;
            defer at = end;
            if (end <= from) continue;
            const start = @max(at, from);
            const take = @min(end - start, left);
            const off = m.offset(d.addr +| (start - at), take) orelse return null;
            if (n == out.len) return null;
            out[n] = .{ .offset = off, .len = @intCast(take) };
            n += 1;
            left -= take;
        }
        if (left != 0) return null;
        return out[0..n];
    }
};

/// A RAM range: offset and length.
pub const Piece = extern struct {
    offset: u64,
    len: u32,
    _pad: u32 = 0,
};

/// Guest RAM for the tests, at 0x4000_0000, with the writes it saw.
pub const TestRam = struct {
    bytes: [64 << 10]u8 = @splat(0),
    writes: u32 = 0,

    pub fn memory(t: *TestRam) Memory {
        return .{ .ram = &t.bytes, .base = 0x4000_0000, .ctx = t, .note = note };
    }

    fn note(ctx: *anyopaque, _: u64, _: u64) void {
        const t: *TestRam = @ptrCast(@alignCast(ctx));
        t.writes += 1;
    }

    /// Writes descriptor `i` of the table at `table`.
    pub fn desc(t: *TestRam, table: u64, i: u16, addr: u64, len: u32, flags: u16, next: u16) void {
        const m = t.memory();
        const at = table + 16 * @as(u64, i);
        _ = m.write(u64, at, addr);
        _ = m.write(u32, at + 8, len);
        _ = m.write(u16, at + 12, flags);
        _ = m.write(u16, at + 14, next);
    }

    /// Makes the chain at `head` available (the driver's side).
    pub fn offer(t: *TestRam, q: *const Queue, head: u16) void {
        const m = t.memory();
        const idx = m.read(u16, q.driver + 2).?;
        _ = m.write(u16, q.driver + 4 + 2 * @as(u64, idx % q.num), head);
        _ = m.write(u16, q.driver + 2, idx +% 1);
    }
};

pub const test_flags = struct {
    pub const next = flag_next;
    pub const write = flag_write;
    pub const indirect = flag_indirect;
};

test Queue {
    const t = try std.testing.allocator.create(TestRam);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    const m = t.memory();
    const base = 0x4000_0000;
    var q: Queue = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x2000, .device = base + 0x3000 };

    try std.testing.expectEqual(null, q.pop(&m));
    try std.testing.expect(!q.available(&m));
    // A chain of three: header (readable), data (writable), status (writable).
    t.desc(q.desc, 0, base + 0x8000, 16, flag_next, 5);
    t.desc(q.desc, 5, base + 0x9000, 4096, flag_next | flag_write, 2);
    t.desc(q.desc, 2, base + 0xa000, 1, flag_write, 0);
    t.offer(&q, 0);
    try std.testing.expect(q.available(&m));
    const head = q.pop(&m).?;
    try std.testing.expectEqual(0, head);
    try std.testing.expectEqual(null, q.pop(&m));
    var out: [8]Desc = undefined;
    const chain = try q.walk(&m, head, &out);
    try std.testing.expectEqual(3, chain.len);
    try std.testing.expectEqual(Desc{ .addr = base + 0x9000, .len = 4096, .write = true }, chain[1]);
    try std.testing.expect(chain[2].write and !chain[0].write);

    // Byte ranges across descriptors.
    var pieces: [4]Piece = undefined;
    const data = Queue.slice(&m, chain, true, 0, 4096, &pieces).?;
    try std.testing.expectEqual(1, data.len);
    try std.testing.expectEqual(0x9000, data[0].offset);
    const tail = Queue.slice(&m, chain, true, 4000, 97, &pieces).?;
    try std.testing.expectEqual(2, tail.len);
    try std.testing.expectEqual(96, tail[0].len);
    try std.testing.expectEqual(0xa000, tail[1].offset);
    try std.testing.expectEqual(null, Queue.slice(&m, chain, true, 4000, 98, &pieces));
    try std.testing.expectEqual(null, Queue.slice(&m, chain, false, 8, 16, &pieces));

    // The used ring: entry and index, and an interrupt unless the driver suppressed it.
    const writes = t.writes;
    q.push(&m, head, 4097);
    try std.testing.expectEqual(1, m.read(u16, q.device + 2));
    try std.testing.expectEqual(0, m.read(u32, q.device + 4));
    try std.testing.expectEqual(4097, m.read(u32, q.device + 8));
    try std.testing.expect(t.writes > writes);
    try std.testing.expect(q.wantsInterrupt(&m));
    _ = m.write(u16, q.driver, avail_no_interrupt);
    try std.testing.expect(!q.wantsInterrupt(&m));

    // An indirect table: one descriptor in the ring, the chain in the table.
    const table = base + 0x4000;
    t.desc(table, 0, base + 0x8000, 16, flag_next, 1);
    t.desc(table, 1, base + 0x9000, 512, flag_next, 2);
    t.desc(table, 2, base + 0xa000, 1, flag_write, 0);
    t.desc(q.desc, 3, table, 3 * 16, flag_indirect, 0);
    t.offer(&q, 3);
    const indirect = try q.walk(&m, q.pop(&m).?, &out);
    try std.testing.expectEqual(3, indirect.len);
    try std.testing.expectEqual(512, indirect[1].len);
    try std.testing.expectError(error.TooLong, q.walk(&m, 3, out[0..2]));

    // Malformed chains: a loop, an index outside the table, readable after writable, nested
    // indirection, a buffer outside RAM.
    t.desc(q.desc, 6, base + 0x8000, 16, flag_next, 7);
    t.desc(q.desc, 7, base + 0x8000, 16, flag_next, 6);
    try std.testing.expectError(error.Malformed, q.walk(&m, 6, &out));
    t.desc(q.desc, 7, base + 0x8000, 16, flag_next, 9);
    try std.testing.expectError(error.Malformed, q.walk(&m, 6, &out));
    t.desc(q.desc, 6, base + 0x8000, 16, flag_next | flag_write, 7);
    t.desc(q.desc, 7, base + 0x8000, 16, 0, 0);
    try std.testing.expectError(error.Malformed, q.walk(&m, 6, &out));
    t.desc(table, 0, table, 16, flag_indirect, 0);
    try std.testing.expectError(error.Malformed, q.walk(&m, 3, &out));
    t.desc(q.desc, 4, 0x1000, 32, flag_indirect, 0);
    try std.testing.expectError(error.Malformed, q.walk(&m, 4, &out));
    // Indexes wrap around the ring.
    q.last_avail = 0xffff;
    _ = m.write(u16, q.driver + 2, 0xffff);
    t.offer(&q, 6);
    try std.testing.expectEqual(6, q.pop(&m));
    try std.testing.expectEqual(0, q.last_avail);
}

test "Queue: a completion while the driver turns interrupts on is seen or interrupts" {
    // The driver (as Linux's virtqueue_enable_cb on another vCPU) allows interrupts, then looks at the
    // used index; the device completes a chain and then looks whether it may interrupt. Both at once,
    // over and over: one of them has to see the other, else nobody ever takes the chain.
    const Shared = struct {
        ram: TestRam = .{},
        q: Queue = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x2000, .device = base + 0x3000 },
        go: u32 = 0,
        done: u32 = 0,
        seen: bool = false,

        const base = 0x4000_0000;
        const rounds = 50_000;

        fn await(at: *const u32, round: u32) void {
            var spins: u32 = 0;
            while (@atomicLoad(u32, at, .acquire) != round) : (spins += 1) {
                if (spins < 1000) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
            }
        }

        fn driver(s: *@This()) void {
            const m = s.ram.memory();
            const flags = m.index(s.q.driver).?;
            const used = m.index(s.q.device + 2).?;
            for (1..rounds + 1) |round| {
                await(&s.go, @intCast(round));
                @atomicStore(u16, flags, 0, .monotonic);
                // (The driver's barrier: a full one.)
                _ = @atomicRmw(u32, &s.done, .Or, 0, .seq_cst);
                s.seen = @atomicLoad(u16, used, .monotonic) == @as(u16, @truncate(round));
                @atomicStore(u32, &s.done, @intCast(round), .release);
            }
        }
    };
    const s = try std.testing.allocator.create(Shared);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    const m = s.ram.memory();
    const thread = try std.Thread.spawn(.{}, Shared.driver, .{s});
    var lost: u32 = 0;
    for (1..Shared.rounds + 1) |round| {
        _ = m.write(u16, s.q.driver, avail_no_interrupt);
        @atomicStore(u32, &s.go, @intCast(round), .release);
        // (The other one needs a moment to notice: more or less of it from round to round.)
        for (0..round % 16) |_| std.atomic.spinLoopHint();
        s.q.push(&m, 0, 0);
        const interrupts = s.q.wantsInterrupt(&m);
        Shared.await(&s.done, @intCast(round));
        lost += @intFromBool(!interrupts and !s.seen);
    }
    thread.join();
    try std.testing.expectEqual(0, lost);
}

test "Queue: addresses at the end of the address space are outside RAM" {
    const t = try std.testing.allocator.create(TestRam);
    defer std.testing.allocator.destroy(t);
    t.* = .{};
    const m = t.memory();
    const base = 0x4000_0000;
    const good: Queue = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x2000, .device = base + 0x3000 };
    for ([_]u64{ 1, 2, 3, 4, 5, 6, 8, 16, 4096 }) |back| {
        const end = 0 -% back;
        var out: [8]Desc = undefined;
        var pieces: [4]Piece = undefined;
        // The rings.
        for (0..8) |i| {
            var q = good;
            q.driver = end;
            q.device = end;
            q.last_avail = @intCast(i);
            q.used_idx = @intCast(i);
            try std.testing.expectEqual(null, q.pop(&m));
            try std.testing.expectEqual(null, q.peek(&m, 1));
            try std.testing.expect(!q.available(&m));
            try std.testing.expectEqual(0, q.availableCount(&m));
            _ = q.wantsInterrupt(&m);
            q.push(&m, 1, 2);
            q.desc = end;
            try std.testing.expectError(error.Malformed, q.walk(&m, @intCast(i), &out));
        }
        try std.testing.expectEqual(0, t.writes);
        // An indirect table, and a buffer.
        const q = good;
        t.desc(q.desc, 0, end, 8 * 16, flag_indirect, 0);
        try std.testing.expectError(error.Malformed, q.walk(&m, 0, &out));
        t.desc(q.desc, 1, end, 8192, 0, 0);
        const chain = try q.walk(&m, 1, &out);
        for ([_]u64{ 0, 1, 4096, 8191 }) |from| try std.testing.expectEqual(null, Queue.slice(&m, chain, false, from, 1, &pieces));
        try std.testing.expectEqual(null, Queue.slice(&m, chain, false, 0, 8192, &pieces));
        t.writes = 0;
    }
}
