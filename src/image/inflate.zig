//! Deflate data of a known, small size from untrusted files (a cluster of a qcow2 image, a grain of a
//! VMDK one), straight from one buffer into another.

const std = @import("std");
const flate = std.compress.flate;

/// The bytes a buffer needs after the stored ones: a decoder looks a few ahead.
pub const slack = 8;

/// Inflates `buffer[0..len]` into `out`, returns how many bytes that gave. error.Corrupt: it isn't
/// deflate data, or it's more than `out` holds (nothing goes on past that). `buffer` has `slack` more
/// bytes, which this overwrites.
///
/// (Past the slack the input fails, rather than ends: std's decoder (Zig 0.16) counts below zero, a
/// panic, where the input ends in the middle of a symbol.)
pub fn inflate(container: flate.Container, buffer: []u8, len: usize, out: []u8) error{Corrupt}!usize {
    @memset(buffer[len..][0..slack], 0);
    var in: std.Io.Reader = .{ .vtable = std.Io.Reader.failing.vtable, .buffer = buffer[0 .. len + slack], .seek = 0, .end = len + slack };
    var w: std.Io.Writer = .fixed(out);
    var d: flate.Decompress = .init(&in, container, &.{});
    return d.reader.streamRemaining(&w) catch error.Corrupt;
}

test "inflate: whole, cut short, too much, and noise" {
    const gpa = std.testing.allocator;
    var text: [3000]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate((i * i) >> 7);
    var stored: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer stored.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c: flate.Compress = try .init(&stored.writer, window, .raw, .default);
    try c.writer.writeAll(&text);
    try c.finish();
    const len = stored.written().len;

    var buffer: [4096]u8 = undefined;
    var out: [3001]u8 = undefined;
    // (Every length up to all of it: a cut anywhere, in a symbol too.)
    for (0..len + 1) |n| {
        @memcpy(buffer[0..n], stored.written()[0..n]);
        const got = inflate(.raw, &buffer, n, &out);
        // (Zeros may end the data early, and what's missing at its end may be zeros.)
        if (n < len - slack) try std.testing.expect((got catch 0) < text.len);
    }
    try std.testing.expectEqual(text.len, try inflate(.raw, &buffer, len, &out));
    try std.testing.expectEqualSlices(u8, &text, out[0..text.len]);
    try std.testing.expectError(error.Corrupt, inflate(.raw, &buffer, len, out[0 .. text.len - 1]));

    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (0..20_000) |round| {
        const n = random.uintLessThan(usize, 200);
        random.bytes(buffer[0..n]);
        // A dynamic block, a fixed one, or anything.
        if (n > 0) buffer[0] = (buffer[0] & 0xf8) | @as(u8, switch (round % 4) {
            0, 1 => 4,
            2 => 2,
            else => buffer[0] & 7,
        });
        _ = inflate(.raw, &buffer, n, &out) catch {};
    }
}
