//! LZO1X decompression (what Linux's lzo1x_decompress_safe does, without its lzo-rle variant),
//! for btrfs's lzo-compressed extents. Every read and write is checked: corrupt input fails
//! with `error.Corrupt`, never reads or writes out of bounds, and ends (every step consumes
//! input or fails).

const std = @import("std");

pub const Error = error{
    /// The input is malformed, ends early, or decompresses to more than the output's room.
    Corrupt,
};

/// Decompresses `in` into `out` and returns the number of bytes written. The stream has to end
/// with its end marker, which has to be the input's last bytes.
pub fn decompress(in: []const u8, out: []u8) Error!usize {
    var ip: usize = 0;
    var op: usize = 0;
    // What the previous instruction left: 0 after a match without literals, 1 to 3 after a
    // match followed by that many literals, 4 after a literal run.
    var state: usize = 0;
    if (in.len < 3) return error.Corrupt;
    if (in[0] > 17) {
        // A first literal run of in[0] - 17 bytes; up to 3 count as a match's literals.
        const n = in[0] - 17;
        ip = 1;
        try literals(in, &ip, out, &op, n);
        state = if (n < 4) n else 4;
    }
    while (true) {
        // The match's distance (back from op) and length.
        var dist: usize = undefined;
        var len: usize = undefined;
        var t = try byte(in, &ip);
        if (t < 16) {
            if (state == 0) {
                // A literal run: 3 + t bytes, t == 0 extended by zero bytes.
                if (t == 0) t = 15 + try extended(in, &ip);
                try literals(in, &ip, out, &op, t + 3);
                state = 4;
                continue;
            }
            const b = try byte(in, &ip);
            if (state != 4) {
                // A 2-byte match within 1 KiB.
                dist = 1 + (t >> 2) + (b << 2);
                len = 2;
            } else {
                // A 3-byte match 2 to 3 KiB back.
                dist = 1 + 0x800 + (t >> 2) + (b << 2);
                len = 3;
            }
            state = t & 3;
        } else if (t >= 64) {
            // M2: 3 to 8 bytes within 2 KiB.
            const b = try byte(in, &ip);
            dist = 1 + ((t >> 2) & 7) + (b << 3);
            len = (t >> 5) + 1;
            state = t & 3;
        } else if (t >= 32) {
            // M3: within 16 KiB.
            len = (t & 31) + 2;
            if (len == 2) len = 2 + 31 + try extended(in, &ip);
            const next = try le16(in, &ip);
            dist = 1 + (next >> 2);
            state = next & 3;
        } else {
            // M4: 16 to 48 KiB back, or the end marker.
            len = (t & 7) + 2;
            if (len == 2) len = 2 + 7 + try extended(in, &ip);
            const next = try le16(in, &ip);
            const far = ((t & 8) << 11) + (next >> 2);
            if (far == 0) {
                // The end: 0x11 0x00 0x00, and nothing after it.
                if (len != 3 or ip != in.len) return error.Corrupt;
                return op;
            }
            dist = far + 0x4000;
            state = next & 3;
        }
        if (dist > op or len > out.len - op) return error.Corrupt;
        // Byte by byte: a match may overlap what it writes.
        for (0..len) |_| {
            out[op] = out[op - dist];
            op += 1;
        }
        try literals(in, &ip, out, &op, state);
    }
}

fn byte(in: []const u8, ip: *usize) Error!usize {
    if (ip.* >= in.len) return error.Corrupt;
    defer ip.* += 1;
    return in[ip.*];
}

fn le16(in: []const u8, ip: *usize) Error!usize {
    if (in.len - ip.* < 2) return error.Corrupt;
    defer ip.* += 2;
    return std.mem.readInt(u16, in[ip.*..][0..2], .little);
}

/// A length's extension: 255 for each zero byte, then the next byte.
fn extended(in: []const u8, ip: *usize) Error!usize {
    var zeros: usize = 0;
    while (true) {
        const b = try byte(in, ip);
        if (b != 0) return zeros * 255 + b;
        zeros += 1;
    }
}

fn literals(in: []const u8, ip: *usize, out: []u8, op: *usize, n: usize) Error!void {
    if (in.len - ip.* < n or out.len - op.* < n) return error.Corrupt;
    @memcpy(out[op.*..][0..n], in[ip.*..][0..n]);
    ip.* += n;
    op.* += n;
}

test decompress {
    // Streams made by hand from the format (real ones are in the btrfs fixtures).
    var out: [64]u8 = undefined;
    // First byte 17 + 5: five literals, then the end marker 0x11 0x00 0x00.
    const lit = [_]u8{ 22, 'h', 'e', 'l', 'l', 'o', 0x11, 0, 0 };
    try std.testing.expectEqualStrings("hello", out[0..try decompress(&lit, &out)]);
    // Literals "ab", then an M2 match of 3 bytes at distance 2 ("aba"), then the end:
    // M2: t = ((len - 1) << 5) | ((dist - 1) & 7) << 2 | state, then (dist - 1) >> 3.
    const m2 = [_]u8{ 19, 'a', 'b', (2 << 5) | (1 << 2), 0, 0x11, 0, 0 };
    try std.testing.expectEqualStrings("ababa", out[0..try decompress(&m2, &out)]);
    // A long overlapping M3 match: "x", then 40 more copies of it at distance 1.
    // M3: t = 32 | (len - 2) when len - 2 < 32, else 32 and an extension.
    const m3 = [_]u8{ 18, 'x', 32, 40 - 2 - 31, 0, 0, 0x11, 0, 0 };
    try std.testing.expectEqualStrings("x" ** 41, out[0..try decompress(&m3, &out)]);

    // Corrupt streams fail cleanly: a match before the start, too much output, no end marker,
    // bytes after it.
    try std.testing.expectError(error.Corrupt, decompress(&[_]u8{ 18, 'x', (2 << 5) | (3 << 2), 0, 0x11, 0, 0 }, &out));
    try std.testing.expectError(error.Corrupt, decompress(&m3, out[0..20]));
    try std.testing.expectError(error.Corrupt, decompress(lit[0..6], &out));
    try std.testing.expectError(error.Corrupt, decompress(&(lit ++ [_]u8{0}), &out));
    try std.testing.expectError(error.Corrupt, decompress(&[_]u8{ 0, 0 }, &out));
}

test "random input never reads or writes out of bounds" {
    var prng: std.Random.DefaultPrng = .init(117);
    const r = prng.random();
    var in: [512]u8 = undefined;
    var out: [4096]u8 = undefined;
    for (0..20000) |_| {
        const n = r.intRangeAtMost(usize, 0, in.len);
        r.bytes(in[0..n]);
        // Mostly small numbers, as real streams have.
        if (r.boolean()) for (in[0..n]) |*b| {
            b.* &= 0x3f;
        };
        _ = decompress(in[0..n], out[0..r.intRangeAtMost(usize, 0, out.len)]) catch {};
    }
}
