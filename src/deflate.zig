//! Deflate data from untrusted files, for all that unpack it (the direct loader, the disk image formats,
//! OCI layers).
//!
//! std's decoder (Zig 0.16) looks ahead, and where its input ends in the middle of a symbol it counts
//! below zero: a panic, or undefined behaviour in a build without safety checks. So it never gets to
//! the end here: a few zero bytes follow the data, and then a failure, which it handles.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;

/// The zero bytes after the data: more than the decoder looks ahead.
pub const slack = 8;

/// The input for a std decoder: what `in` gives, however it comes, with the zeros after its end.
/// Data that is cut off may still decode, with zeros for what is missing: ask `cutOff`.
pub const Input = struct {
    in: *Io.Reader,
    /// The zeros not given yet.
    zeros: usize = slack,
    reader: Io.Reader,

    /// `buffer`: 16 bytes at least.
    pub fn init(in: *Io.Reader, buffer: []u8) Input {
        std.debug.assert(buffer.len >= 16);
        return .{ .in = in, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const input: *Input = @alignCast(@fieldParentPtr("reader", r));
        if (input.zeros == slack) {
            return input.in.stream(w, limit) catch |err| if (err == error.EndOfStream) input.pad(w, limit) else err;
        }
        return input.pad(w, limit);
    }

    fn pad(input: *Input, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        if (input.zeros == 0) return error.ReadFailed;
        const n = try w.write(limit.sliceConst(@as(*const [slack]u8, &@splat(0))[0..input.zeros]));
        input.zeros -= n;
        return n;
    }

    /// Whether the decoder has taken all there was. (If it failed, that is why: it may have used bits
    /// of a byte that it hasn't taken yet.)
    pub fn ended(input: *const Input) bool {
        return input.zeros < slack and slack - input.zeros >= input.reader.bufferedLen();
    }

    /// Whether the decoder took more than there was.
    pub fn cutOff(input: *const Input) bool {
        return slack - input.zeros > input.reader.bufferedLen();
    }
};

/// Inflates `buffer[0..len]` into `out`, returns how many bytes that gave. error.Corrupt: it isn't
/// deflate data, or it's more than `out` holds (nothing goes on past that). `buffer` has `slack` more
/// bytes, which this overwrites.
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

test "Input: data of every kind that is cut off anywhere, read in pieces" {
    const gpa = std.testing.allocator;
    var noise: [600]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(368);
    prng.random().bytes(&noise);
    const window = try gpa.alloc(u8, 2 * flate.max_window_len);
    defer gpa.free(window);
    // A few bytes, text and noise, for a fixed, a dynamic and a stored block.
    for ([_][]const u8{ "", "wasm-vm, wasm-vm", sample.text ** 3, &noise }) |want| {
        for ([_]flate.Container{ .raw, .zlib, .gzip }) |container| {
            var stored: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
            defer stored.deinit();
            var c: flate.Compress = try .init(&stored.writer, window, container, .default);
            try c.writer.writeAll(want);
            try c.finish();
            const whole = stored.written().len;
            // (And with something after it, which the decoder leaves alone.)
            try stored.writer.writeAll("more");
            for (0..whole + 5) |n| for ([_]usize{ 1, 3, 4096 }) |piece| for ([_]usize{ 16, 100, 4096 }) |room| for ([_]bool{ false, true }) |direct| {
                var data_buffer: [32]u8 = undefined;
                var data: std.testing.Reader = .init(&data_buffer, &.{.{ .buffer = stored.written()[0..n] }});
                data.artificial_limit = .limited(piece);
                var buffer: [4096]u8 = undefined;
                var in: Input = .init(&data.interface, buffer[0..room]);
                var out: [2000]u8 = undefined;
                var w: Io.Writer = .fixed(&out);
                var d: flate.Decompress = .init(&in.reader, container, if (direct) &.{} else window);
                if (d.reader.streamRemaining(&w)) |got| {
                    try std.testing.expectEqual(n < whole, in.cutOff());
                    if (n >= whole) try std.testing.expectEqualStrings(want, out[0..got]);
                    if (n == whole + 4) try std.testing.expectEqualStrings("more", try in.reader.peek(4));
                } else |err| {
                    try std.testing.expectEqual(error.ReadFailed, err);
                    try std.testing.expect(n < whole and in.ended());
                }
            };
        }
    }
}

/// For the tests of what unpacks zstd (std can't make it): `text`, compressed by `zstd -19 --check`,
/// with Huffman-coded literals and sequences.
pub const sample = struct {
    pub const text = lines: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        for (0..30) |i| out = out ++ std.fmt.comptimePrint("{d} {x}\n", .{ i * i, i * 7919 });
        break :lines out;
    };
    pub const zstd = hex: {
        const h =
            "28b52ffd04683505002691280fb0b9016431492dc6ed95bb6576723a240021002500f7478710c987cd318ef3" ++
            "4a328bd15a084987aa294518df634c70169d63be2684ee171804c6503d00e70e55adbfdc98af55e59df89e99" ++
            "b8efde7017eed78b21d80dc02b101f59a1640c52be712d99a3fcbb1a42b00cc0f59472e5a3151953e52b6b3a" ++
            "079473544142e801b57f987fa35785e61ba2c1eccc59a2785766145811023087c20e445446119a42987200e2" ++
            "da9046";
        var bytes: [h.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, h) catch unreachable;
        break :hex bytes;
    };
};
