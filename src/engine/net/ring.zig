//! A byte ring buffer: a TCP connection's bytes on their way between the guest and its Wisp
//! stream (engine/net/tcp.zig).

const std = @import("std");

pub const Ring = struct {
    buf: []u8,
    head: usize = 0,
    len: usize = 0,

    pub fn free(r: *const Ring) usize {
        return r.buf.len - r.len;
    }

    pub fn clear(r: *Ring) void {
        r.head = 0;
        r.len = 0;
    }

    /// Appends all of `bytes`, which must fit.
    pub fn write(r: *Ring, bytes: []const u8) void {
        std.debug.assert(bytes.len <= r.free());
        var tail = (r.head + r.len) % r.buf.len;
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, r.buf.len - tail);
            @memcpy(r.buf[tail..][0..n], rest[0..n]);
            rest = rest[n..];
            tail = (tail + n) % r.buf.len;
        }
        r.len += bytes.len;
    }

    /// The `n` bytes from `offset` on, as two slices (the second empty unless they wrap).
    pub fn slices(r: *const Ring, offset: usize, n: usize) [2][]const u8 {
        std.debug.assert(offset + n <= r.len);
        const start = (r.head + offset) % r.buf.len;
        const first = @min(n, r.buf.len - start);
        return .{ r.buf[start..][0..first], r.buf[0 .. n - first] };
    }

    /// Copies the bytes from `offset` on into all of `out`.
    pub fn copy(r: *const Ring, offset: usize, out: []u8) void {
        const parts = r.slices(offset, out.len);
        @memcpy(out[0..parts[0].len], parts[0]);
        @memcpy(out[parts[0].len..], parts[1]);
    }

    /// Drops the first `n` bytes.
    pub fn discard(r: *Ring, n: usize) void {
        std.debug.assert(n <= r.len);
        r.len -= n;
        r.head = if (r.len == 0) 0 else (r.head + n) % r.buf.len;
    }
};

test Ring {
    var buf: [8]u8 = undefined;
    var r: Ring = .{ .buf = &buf };
    r.write("abcde");
    try std.testing.expectEqual(3, r.free());
    r.discard(3);
    r.write("fghij");
    try std.testing.expectEqual(7, r.len);
    const parts = r.slices(1, 6);
    try std.testing.expectEqualStrings("efgh", parts[0]);
    try std.testing.expectEqualStrings("ij", parts[1]);
    var out: [7]u8 = undefined;
    r.copy(0, &out);
    try std.testing.expectEqualStrings("defghij", &out);
    r.discard(7);
    try std.testing.expectEqual(0, r.head);
}
