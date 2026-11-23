//! Check mode's flight recorder (vm/check.zig): the last dispatch steps, interrupts and
//! interpreted memory accesses of one side, kept in rings so a divergence report can show what
//! led up to it on the vCPU and on the reference interpreter.

const std = @import("std");

pub const Kind = enum(u8) {
    /// A JIT region ran (vCPU only), from `pc` and `insns` to `to_pc` and `to_insns`.
    jit,
    /// An interpreted block ran.
    block,
    /// A single interpreted instruction ran (or took an exception).
    single,
    /// An IRQ or FIQ was taken at `pc`.
    irq,
    fiq,
    /// An interpreted load or store at the VA `pc`: `to_pc` is the PA, `to_insns` the value.
    load,
    store,
};

pub const Event = struct {
    kind: Kind,
    /// Loads and stores: the size in bytes and the EL whose permissions applied.
    size: u8 = 0,
    el: u8 = 0,
    pc: u64,
    insns: u64,
    to_pc: u64 = 0,
    to_insns: u64 = 0,
};

/// The last `capacity` events of one kind of record.
pub fn Ring(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        events: [capacity]Event = undefined,
        /// Events recorded so far (the ring holds the last `capacity` of them).
        n: u64 = 0,

        pub fn add(r: *Self, e: Event) void {
            r.events[@intCast(r.n % capacity)] = e;
            r.n += 1;
        }

        /// The recorded events still in the ring, oldest first, by index into `events`.
        pub fn iterator(r: *const Self) Iterator {
            const len = @min(r.n, capacity);
            return .{ .ring = r, .i = r.n - len };
        }

        pub const Iterator = struct {
            ring: *const Self,
            i: u64,

            pub fn next(it: *Iterator) ?*const Event {
                if (it.i == it.ring.n) return null;
                defer it.i += 1;
                return &it.ring.events[@intCast(it.i % capacity)];
            }
        };

        pub fn clear(r: *Self) void {
            r.n = 0;
        }
    };
}

/// One machine's record: dispatch steps and interrupts, and interpreted memory accesses.
pub const Trace = struct {
    steps: Ring(24) = .{},
    accesses: Ring(24) = .{},

    pub fn clear(t: *Trace) void {
        t.steps.clear();
        t.accesses.clear();
    }

    pub fn step(t: *Trace, e: Event) void {
        t.steps.add(e);
    }

    pub fn access(t: *Trace, e: Event) void {
        t.accesses.add(e);
    }
};

/// Writes a step or interrupt like "jit 0x1000 @5 -> 0x1040 @21".
pub fn printStep(w: *std.Io.Writer, e: *const Event) std.Io.Writer.Error!void {
    switch (e.kind) {
        .irq, .fiq => try w.print("{s} at 0x{x} @{d}", .{ @tagName(e.kind), e.pc, e.insns }),
        else => try w.print("{s} 0x{x} @{d} -> 0x{x} @{d}", .{ @tagName(e.kind), e.pc, e.insns, e.to_pc, e.to_insns }),
    }
}

test Ring {
    var r: Ring(3) = .{};
    var it = r.iterator();
    try std.testing.expectEqual(null, it.next());
    for (0..5) |i| r.add(.{ .kind = .block, .pc = i, .insns = i });
    it = r.iterator();
    for (2..5) |i| try std.testing.expectEqual(i, it.next().?.pc);
    try std.testing.expectEqual(null, it.next());

    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try printStep(&w, &.{ .kind = .jit, .pc = 0x1000, .insns = 5, .to_pc = 0x1040, .to_insns = 21 });
    try std.testing.expectEqualStrings("jit 0x1000 @5 -> 0x1040 @21", w.buffered());
}
