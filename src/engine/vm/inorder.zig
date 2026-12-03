//! Check mode (vm/check.zig): the host's replies reach the guest at fixed points, so a run with
//! the same image, seed and input replays exactly however long the host takes (a chunk fetched
//! over the network, an OPFS operation).
//!
//! The rules (main.zig `Vm`):
//! - The worker takes the devices' requests after every run slice, and the next slice doesn't
//!   start while the host owes the guest a reply to one of them (`Vm.run` returns `host`
//!   instead). The vCPU waits in wall time, not in guest time: its counter follows the
//!   instructions (dev/timer.zig `syncVirtual`), so the wait doesn't show.
//! - A disk's completions reach the guest in the order the host took the requests, whatever order
//!   the host finishes them in (`InOrder`).
//! So every reply lands between the same two slices, at the same instruction count, in every run.

const std = @import("std");

/// The requests of one device that the host took, oldest first, and the status of those it has
/// finished: `next` hands them out in the order they were taken.
pub fn InOrder(comptime capacity: u32) type {
    return struct {
        const Self = @This();
        const unfinished = 0xff;

        ids: [capacity]u32 = undefined,
        status: [capacity]u8 = undefined,
        head: u32 = 0,
        len: u32 = 0,

        pub const Done = struct { id: u32, status: u8 };

        /// The host took request `id`. False if there are `capacity` unfinished already (the
        /// caller then delivers that one when it's finished, out of order).
        pub fn took(q: *Self, id: u32) bool {
            if (q.len == capacity) return false;
            const at = (q.head + q.len) % capacity;
            q.ids[at] = id;
            q.status[at] = unfinished;
            q.len += 1;
            return true;
        }

        /// The host finished request `id` with `status`. False if it isn't one of `took`'s.
        pub fn finished(q: *Self, id: u32, status: u8) bool {
            std.debug.assert(status != unfinished);
            for (0..q.len) |i| {
                const at = (q.head + i) % capacity;
                if (q.ids[at] != id or q.status[at] != unfinished) continue;
                q.status[at] = status;
                return true;
            }
            return false;
        }

        /// The oldest request, now removed, if the host has finished it.
        pub fn next(q: *Self) ?Done {
            if (q.len == 0 or q.status[q.head] == unfinished) return null;
            const done: Done = .{ .id = q.ids[q.head], .status = q.status[q.head] };
            q.head = (q.head + 1) % capacity;
            q.len -= 1;
            return done;
        }

        /// Requests taken and not handed out yet.
        pub fn owed(q: *const Self) u32 {
            return q.len;
        }

        pub fn clear(q: *Self) void {
            q.head = 0;
            q.len = 0;
        }
    };
}

test InOrder {
    var q: InOrder(4) = .{};
    try std.testing.expectEqual(null, q.next());
    for ([_]u32{ 10, 11, 12 }) |id| try std.testing.expect(q.took(id));
    try std.testing.expectEqual(3, q.owed());

    // Finished last first: nothing goes out until the oldest is finished too.
    try std.testing.expect(q.finished(12, 0));
    try std.testing.expect(q.finished(11, 1));
    try std.testing.expectEqual(null, q.next());
    try std.testing.expect(!q.finished(99, 0));
    try std.testing.expect(!q.finished(12, 0)); // only once
    try std.testing.expect(q.finished(10, 0));
    try std.testing.expectEqual(InOrder(4).Done{ .id = 10, .status = 0 }, q.next().?);
    try std.testing.expectEqual(InOrder(4).Done{ .id = 11, .status = 1 }, q.next().?);
    try std.testing.expectEqual(InOrder(4).Done{ .id = 12, .status = 0 }, q.next().?);
    try std.testing.expectEqual(null, q.next());
    try std.testing.expectEqual(0, q.owed());

    // Around the ring, and full.
    for ([_]u32{ 1, 2, 3, 4 }) |id| try std.testing.expect(q.took(id));
    try std.testing.expect(!q.took(5));
    try std.testing.expect(q.finished(1, 0));
    try std.testing.expectEqual(1, q.next().?.id);
    try std.testing.expect(q.took(5));
    for ([_]u32{ 5, 3, 4, 2 }) |id| try std.testing.expect(q.finished(id, 0));
    for ([_]u32{ 2, 3, 4, 5 }) |id| try std.testing.expectEqual(id, q.next().?.id);
    q.clear();
    try std.testing.expectEqual(0, q.owed());
}
