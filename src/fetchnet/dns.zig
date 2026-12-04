//! The fetch network's DNS: the browser can't look names up, so every name the guest asks for
//! gets a made-up address of its own in 198.18.0.0/15 (reserved for benchmarks, never on the
//! internet), and connections to that address go to the name (root.zig). The HTTP layer goes by
//! the request's Host header or the TLS SNI anyway; the table is for the rest (and for PTR).
//!
//! Answers: A with the name's address (TTL 60 s; `localhost` is 127.0.0.1), AAAA and every other
//! type with no records (NOERROR, so the guest takes the A record), PTR for the made-up
//! addresses. A name the browser can't reach still resolves: the request then fails with a 502.

const std = @import("std");

pub const base: [4]u8 = .{ 198, 18, 0, 0 };
/// Addresses 198.18.0.1 to 198.19.255.254; after that, names start over from the first one.
pub const max_names = (2 << 16) - 2;
pub const ttl = 60;
pub const max_name = 253;

const type_a = 1;
const type_ptr = 12;
const type_aaaa = 28;
const class_in = 1;

const rcode_formerr: u16 = 1;
const rcode_nxdomain: u16 = 3;
const rcode_notimp: u16 = 4;

/// Names and their made-up addresses.
pub const Table = struct {
    names: std.ArrayList([]u8) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Where the next name goes once the table is full.
    next: u32 = 0,

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        for (t.names.items) |n| gpa.free(n);
        t.names.deinit(gpa);
        t.index.deinit(gpa);
    }

    /// The address of `name` (lower case, no trailing dot), given one if it has none yet.
    pub fn address(t: *Table, gpa: std.mem.Allocator, host: []const u8) ![4]u8 {
        if (t.index.get(host)) |i| return addressOf(i);
        const copy = try gpa.dupe(u8, host);
        errdefer gpa.free(copy);
        var i: u32 = undefined;
        if (t.names.items.len < max_names) {
            i = @intCast(t.names.items.len);
            try t.names.append(gpa, copy);
        } else {
            i = t.next;
            t.next = (t.next + 1) % max_names;
            _ = t.index.remove(t.names.items[i]);
            gpa.free(t.names.items[i]);
            t.names.items[i] = copy;
        }
        try t.index.put(gpa, copy, i);
        return addressOf(i);
    }

    /// The name a made-up address stands for.
    pub fn nameOf(t: *const Table, a: [4]u8) ?[]const u8 {
        const i = indexOf(a) orelse return null;
        return if (i < t.names.items.len) t.names.items[i] else null;
    }
};

fn addressOf(i: u32) [4]u8 {
    const n = std.mem.readInt(u32, &base, .big) + i + 1;
    var a: [4]u8 = undefined;
    std.mem.writeInt(u32, &a, n, .big);
    return a;
}

fn indexOf(a: [4]u8) ?u32 {
    const n = std.mem.readInt(u32, &a, .big);
    const b = std.mem.readInt(u32, &base, .big);
    if (n <= b or n > b + max_names) return null;
    return n - b - 1;
}

/// Reads the name at `at` of message `m` into `out` (lower case, dotted). Pointers aren't
/// followed: queries don't need them.
fn readName(m: []const u8, at: *usize, out: *[max_name]u8) ?[]u8 {
    var n: usize = 0;
    var i = at.*;
    while (true) {
        if (i >= m.len) return null;
        const l = m[i];
        i += 1;
        if (l == 0) break;
        if (l & 0xc0 != 0 or i + l > m.len) return null;
        if (n > 0) {
            if (n >= out.len) return null;
            out[n] = '.';
            n += 1;
        }
        if (n + l > out.len) return null;
        for (m[i..][0..l], out[n..][0..l]) |c, *o| o.* = std.ascii.toLower(c);
        n += l;
        i += l;
    }
    at.* = i;
    return out[0..n];
}

/// The answer to the query `query`, written into `out` (512 bytes are enough: one question
/// and at most one record), or null if it isn't a query worth an answer.
pub fn answer(t: *Table, gpa: std.mem.Allocator, query: []const u8, out: []u8) !?[]u8 {
    if (query.len < 12) return null;
    const flags = std.mem.readInt(u16, query[2..4], .big);
    if (flags & 0x8000 != 0) return null; // a response
    const opcode: u4 = @truncate(flags >> 11);
    const qdcount = std.mem.readInt(u16, query[4..6], .big);
    var w: Writer = .{ .buf = out };
    w.u16_(std.mem.readInt(u16, query[0..2], .big));
    // QR, the opcode, RD as asked, RA.
    const reply_flags: u16 = 0x8000 | (@as(u16, opcode) << 11) | (flags & 0x0100) | 0x0080;
    if (opcode != 0 or qdcount != 1) {
        w.u16_(reply_flags | if (opcode != 0) rcode_notimp else rcode_formerr);
        w.bytes(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
        return w.done();
    }
    var at: usize = 12;
    var name_buf: [max_name]u8 = undefined;
    const qname = readName(query, &at, &name_buf) orelse {
        w.u16_(reply_flags | rcode_formerr);
        w.bytes(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
        return w.done();
    };
    if (at + 4 > query.len) return null;
    const qtype = std.mem.readInt(u16, query[at..][0..2], .big);
    const qclass = std.mem.readInt(u16, query[at + 2 ..][0..2], .big);
    const question = query[12 .. at + 4];
    if (12 + question.len + 16 + max_name + 2 > out.len) return null;

    var rcode: u16 = 0;
    var record: ?[]const u8 = null;
    var a: [4]u8 = undefined;
    var ptr_buf: [max_name + 2]u8 = undefined;
    if (qclass == class_in and qtype == type_a and qname.len > 0) {
        a = if (std.mem.eql(u8, qname, "localhost")) .{ 127, 0, 0, 1 } else try t.address(gpa, qname);
        record = &a;
    } else if (qclass == class_in and qtype == type_ptr) {
        if (ptrAddress(qname)) |pa| {
            if (t.nameOf(pa)) |n| {
                record = encodeName(&ptr_buf, n);
            } else rcode = rcode_nxdomain;
        } else rcode = rcode_nxdomain;
    }
    w.u16_(reply_flags | rcode);
    w.u16_(1); // QDCOUNT
    w.u16_(if (record != null) 1 else 0);
    w.u16_(0);
    w.u16_(0);
    w.bytes(question);
    if (record) |r| {
        w.u16_(0xc00c); // the question's name
        w.u16_(qtype);
        w.u16_(class_in);
        w.u32_(ttl);
        w.u16_(@intCast(r.len));
        w.bytes(r);
    }
    return w.done();
}

/// The address of an in-addr.arpa name.
fn ptrAddress(name: []const u8) ?[4]u8 {
    const suffix = ".in-addr.arpa";
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    var a: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, name[0 .. name.len - suffix.len], '.');
    var i: usize = 4;
    while (i > 0) {
        i -= 1;
        a[i] = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    }
    return if (it.next() == null) a else null;
}

/// A dotted name in wire format.
fn encodeName(out: *[max_name + 2]u8, name: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) continue;
        out[n] = @intCast(label.len);
        @memcpy(out[n + 1 ..][0..label.len], label);
        n += 1 + label.len;
    }
    out[n] = 0;
    return out[0 .. n + 1];
}

const Writer = struct {
    buf: []u8,
    len: usize = 0,

    fn bytes(w: *Writer, b: []const u8) void {
        @memcpy(w.buf[w.len..][0..b.len], b);
        w.len += b.len;
    }

    fn u16_(w: *Writer, v: u16) void {
        std.mem.writeInt(u16, w.buf[w.len..][0..2], v, .big);
        w.len += 2;
    }

    fn u32_(w: *Writer, v: u32) void {
        std.mem.writeInt(u32, w.buf[w.len..][0..4], v, .big);
        w.len += 4;
    }

    fn done(w: *Writer) []u8 {
        return w.buf[0..w.len];
    }
};

const testing = std.testing;

fn makeQuery(buf: []u8, id: u16, name: []const u8, qtype: u16) []u8 {
    var w: Writer = .{ .buf = buf };
    w.u16_(id);
    w.u16_(0x0100); // RD
    w.u16_(1);
    w.bytes(&.{ 0, 0, 0, 0, 0, 0 });
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |l| {
        w.bytes(&.{@intCast(l.len)});
        w.bytes(l);
    }
    w.bytes(&.{0});
    w.u16_(qtype);
    w.u16_(class_in);
    return w.done();
}

test "A queries get made-up addresses, one per name, case-insensitive" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    var q: [300]u8 = undefined;
    var out: [512]u8 = undefined;
    const r = (try answer(&t, testing.allocator, makeQuery(&q, 0x1234, "Example.COM", type_a), &out)).?;
    try testing.expectEqual(@as(u16, 0x1234), std.mem.readInt(u16, r[0..2], .big));
    try testing.expectEqual(@as(u16, 0x8180), std.mem.readInt(u16, r[2..4], .big));
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, r[6..8], .big)); // ANCOUNT
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 1 }, r[r.len - 4 ..]);
    try testing.expectEqual(@as(u32, ttl), std.mem.readInt(u32, r[r.len - 10 ..][0..4], .big));
    const r2 = (try answer(&t, testing.allocator, makeQuery(&q, 1, "other.example", type_a), &out)).?;
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 2 }, r2[r2.len - 4 ..]);
    const r3 = (try answer(&t, testing.allocator, makeQuery(&q, 1, "example.com", type_a), &out)).?;
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 1 }, r3[r3.len - 4 ..]);
    try testing.expectEqualStrings("example.com", t.nameOf(.{ 198, 18, 0, 1 }).?);
    try testing.expectEqual(@as(?[]const u8, null), t.nameOf(.{ 198, 18, 0, 3 }));
    try testing.expectEqual(@as(?[]const u8, null), t.nameOf(.{ 10, 0, 2, 15 }));
}

test "AAAA has no records; PTR names the made-up addresses; bad queries" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    var q: [300]u8 = undefined;
    var out: [512]u8 = undefined;
    const r = (try answer(&t, testing.allocator, makeQuery(&q, 7, "example.com", type_aaaa), &out)).?;
    try testing.expectEqual(@as(u16, 0x8180), std.mem.readInt(u16, r[2..4], .big));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, r[6..8], .big));
    _ = try t.address(testing.allocator, "a.test");
    const p = (try answer(&t, testing.allocator, makeQuery(&q, 8, "1.0.18.198.in-addr.arpa", type_ptr), &out)).?;
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, p[6..8], .big));
    try testing.expectEqualSlices(u8, "\x01a\x04test\x00", p[p.len - 8 ..]);
    const nx = (try answer(&t, testing.allocator, makeQuery(&q, 9, "4.3.2.1.in-addr.arpa", type_ptr), &out)).?;
    try testing.expectEqual(@as(u16, 0x8183), std.mem.readInt(u16, nx[2..4], .big));
    const lo = (try answer(&t, testing.allocator, makeQuery(&q, 9, "localhost", type_a), &out)).?;
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, lo[lo.len - 4 ..]);
    // A response, a truncated query, an unknown opcode.
    var bad = makeQuery(&q, 9, "x.test", type_a);
    bad[2] |= 0x80;
    try testing.expectEqual(@as(?[]u8, null), try answer(&t, testing.allocator, bad, &out));
    try testing.expectEqual(@as(?[]u8, null), try answer(&t, testing.allocator, q[0..5], &out));
    bad[2] = 0x28; // opcode 5 (UPDATE)
    const ni = (try answer(&t, testing.allocator, bad, &out)).?;
    try testing.expectEqual(@as(u16, rcode_notimp), std.mem.readInt(u16, ni[2..4], .big) & 0xf);
}

test "a full table starts over" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    var name: [16]u8 = undefined;
    for (0..max_names) |i| _ = try t.address(testing.allocator, try std.fmt.bufPrint(&name, "n{d}", .{i}));
    try testing.expectEqualSlices(u8, &.{ 198, 19, 255, 254 }, &(try t.address(testing.allocator, "n131069")));
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 1 }, &(try t.address(testing.allocator, "late")));
    try testing.expectEqualStrings("late", t.nameOf(.{ 198, 18, 0, 1 }).?);
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 2 }, &(try t.address(testing.allocator, "n0")));
}
