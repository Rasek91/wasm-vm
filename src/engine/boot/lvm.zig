//! Finds the logical volumes of LVM2 volume groups, for the direct loader: a partition (or the
//! whole disk) that is a physical volume carries a label, and its group's metadata as text.
//!
//! - Linear volumes, of any number of segments on any of the disk's physical volumes. Others
//!   (striped, mirrored, thin...), and those with a segment on another disk, are named with why
//!   they can't be read.
//! - The label's, the metadata area header's and the text's checksums are verified; of a group's
//!   copies of the metadata the newest one counts (its seqno). An area whose text wraps around
//!   its end (it is a circular buffer) is read as LVM2 does.
//!
//! Everything read is untrusted: sizes are checked before they are used, the text is parsed
//! without recursion and at most a fixed number of times over, and the numbers of volumes and
//! segments are bounded. Broken metadata fails with `error.Corrupt`.

const std = @import("std");
const disk = @import("disk.zig");
const Part = disk.Part;
const Run = disk.Run;
const Error = disk.Error || error{Unsupported};

const sector_size = disk.sector_size;
const label_magic = "LABELONE";
const label_type = "LVM2 001";
const area_magic = " LVM2 x[5A%r0N*>";
/// The label is in one of this many sectors.
const label_sectors = 4;
/// Metadata up to this size is read (a group's is a few KiB; areas are 1 MiB, for two copies).
const max_text = 512 << 10;
/// What a group may have.
const max_pvs = 64;
const max_lvs = 256;
const max_segments = 4096;

fn u32le(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn u64le(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}

/// LVM2's checksum: CRC-32 with its own seed and without the final inversion.
pub fn checksum(parts: []const []const u8) u32 {
    // (The seed 0xf597a6cf, bit-reversed: the catalog's convention.)
    var c: std.hash.crc.Crc(u32, .{ .polynomial = 0x04c11db7, .initial = 0xf365e9af, .reflect_input = true, .reflect_output = true, .xor_output = 0 }) = .init();
    for (parts) |p| c.update(p);
    return c.final();
}

/// A physical volume on the disk.
pub const Pv = struct {
    part: Part,
    /// Its id, as in the label (without the dashes the text has).
    id: [32]u8,
    /// Its group's metadata, if it carries a copy (null: it has none, or is in no group).
    text: ?[]const u8,
};

/// The physical volume on `part`, or null if it isn't one.
pub fn probe(gpa: std.mem.Allocator, part: Part) Error!?Pv {
    var sectors: [label_sectors * sector_size]u8 = undefined;
    if (part.size < sectors.len) return null;
    try part.read(0, &sectors);
    for (0..label_sectors) |k| {
        const s = sectors[k * sector_size ..][0..sector_size];
        if (!std.mem.eql(u8, s[0..8], label_magic) or !std.mem.eql(u8, s[24..32], label_type) or u64le(s, 8) != k) continue;
        if (u32le(s, 16) != checksum(&.{s[20..]})) return error.Corrupt;
        // The header: the id, the size, the data areas and then the metadata areas (offset and
        // size each, up to a zero offset).
        const h = s[@min(u32le(s, 20), s.len)..];
        if (h.len < 40) return error.Corrupt;
        var pv: Pv = .{ .part = part, .id = h[0..32].*, .text = null };
        var at: usize = 40;
        while (at + 16 <= h.len and u64le(h, at) != 0) at += 16;
        at += 16;
        var failed: ?Error = null;
        while (at + 16 <= h.len and u64le(h, at) != 0) : (at += 16) {
            // The first good copy (there may be a second at the end of the partition).
            pv.text = metadata(gpa, part, u64le(h, at), u64le(h, at + 8)) catch |err| switch (err) {
                error.Corrupt, error.OutOfRange, error.Unsupported => {
                    failed = err;
                    continue;
                },
                else => return err,
            } orelse continue;
            return pv;
        }
        return failed orelse pv;
    }
    return null;
}

/// The text in the metadata area at `start`, or null if there is none.
fn metadata(gpa: std.mem.Allocator, part: Part, start: u64, size: u64) Error!?[]const u8 {
    var h: [sector_size]u8 = undefined;
    try part.read(start, &h);
    if (u32le(&h, 0) != checksum(&.{h[4..]}) or !std.mem.eql(u8, h[4..20], area_magic) or
        u64le(&h, 24) != start or u64le(&h, 32) != size or size <= h.len) return error.Corrupt;
    if (u32le(&h, 20) != 1) return error.Unsupported;
    // The committed text: offset, length, checksum, flags (1: this area isn't used).
    const offset = u64le(&h, 40);
    const len = u64le(&h, 48);
    if (offset == 0 or len == 0 or u32le(&h, 60) & 1 != 0) return null;
    if (offset < h.len or offset >= size or len > size - h.len) return error.Corrupt;
    if (len > max_text) return error.Unsupported;
    if (start > part.size or size > part.size - start) return error.Corrupt;
    const text = try gpa.alloc(u8, @intCast(len));
    // It goes on after the header if it doesn't fit before the area's end.
    const first: usize = @intCast(@min(len, size - offset));
    try part.read(start + offset, text[0..first]);
    try part.read(start + h.len, text[first..]);
    if (checksum(&.{text}) != u32le(&h, 56)) return error.Corrupt;
    return text;
}

/// A logical volume.
pub const Lv = struct {
    vg: []const u8,
    name: []const u8,
    /// Where it is, or why it can't be read.
    data: union(enum) { part: Part, unreadable: []const u8 },
};

/// The visible logical volumes of the groups the disk's physical volumes `pvs` are in.
pub fn volumes(gpa: std.mem.Allocator, pvs: []const Pv) Error![]Lv {
    var out: std.ArrayList(Lv) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (pvs) |pv| {
        const id = try group(pv.text orelse continue);
        for (seen.items) |s| {
            if (std.mem.eql(u8, s, id.id)) break;
        } else {
            try seen.append(gpa, id.id);
            // The newest of its copies.
            var best = id;
            for (pvs) |other| {
                const o = try group(other.text orelse continue);
                if (std.mem.eql(u8, o.id, id.id) and o.seqno > best.seqno) best = o;
            }
            try best.volumes(gpa, pvs, &out);
        }
    }
    return out.items;
}

const Group = struct {
    name: []const u8,
    id: []const u8,
    seqno: u64,
    body: []const u8,

    fn volumes(g: Group, gpa: std.mem.Allocator, pvs: []const Pv, out: *std.ArrayList(Lv)) Error!void {
        const extent_size = std.math.mul(u64, try number(g.body, "extent_size"), sector_size) catch return error.Corrupt;
        if (extent_size == 0) return error.Corrupt;
        var places: std.ArrayList(Place) = .empty;
        var it: Entries = .{ .text = try section(g.body, "physical_volumes") orelse return error.Corrupt };
        while (try it.next()) |e| {
            const body = e.body orelse continue;
            if (places.items.len == max_pvs) return error.Unsupported;
            const id = try string(body, "id");
            try places.append(gpa, .{
                .name = e.name,
                .part = for (pvs) |pv| {
                    if (sameId(&pv.id, id)) break pv.part;
                } else null,
                .start = std.math.mul(u64, try number(body, "pe_start"), sector_size) catch return error.Corrupt,
                .count = try number(body, "pe_count"),
            });
        }
        it = .{ .text = try section(g.body, "logical_volumes") orelse return };
        var count: usize = 0;
        while (try it.next()) |e| {
            const body = e.body orelse continue;
            if (count == max_lvs) return error.Unsupported;
            count += 1;
            // (The parts of a mirror, a thin pool's... aren't volumes to use.)
            if (!try listed(body, "status", "VISIBLE")) continue;
            if (!nameOk(e.name)) return error.Corrupt;
            try out.append(gpa, .{ .vg = g.name, .name = e.name, .data = try volume(gpa, body, extent_size, places.items) });
        }
    }

    /// Where the logical volume `body` describes is: its segments, each a run of extents of a
    /// physical volume.
    fn volume(gpa: std.mem.Allocator, body: []const u8, extent_size: u64, places: []const Place) Error!@FieldType(Lv, "data") {
        var runs: std.ArrayList(Run) = .empty;
        var it: Entries = .{ .text = body };
        while (try it.next()) |e| {
            const s = e.body orelse continue;
            if (!std.mem.startsWith(u8, e.name, "segment")) continue;
            const kind = try string(s, "type");
            if (!std.mem.eql(u8, kind, "striped") and !std.mem.eql(u8, kind, "linear")) {
                // (Flags of the type follow a +.)
                const plain = kind[0 .. std.mem.indexOfScalar(u8, kind, '+') orelse kind.len];
                return .{ .unreadable = if (nameOk(plain) and plain.len <= 32) try std.mem.concat(gpa, u8, &.{ plain, " LVM volume" }) else "unknown LVM volume" };
            }
            if (try number(s, "stripe_count") != 1) return .{ .unreadable = "striped LVM volume" };
            if (runs.items.len == max_segments) return error.Unsupported;
            const stripe = try firstStripe(s);
            const place = for (places) |p| {
                if (std.mem.eql(u8, p.name, stripe.pv)) break p;
            } else return error.Corrupt;
            const part = place.part orelse return .{ .unreadable = "LVM volume, partly on another disk" };
            const extents = try number(s, "extent_count");
            if (extents == 0 or stripe.extent > place.count or extents > place.count - stripe.extent) return error.Corrupt;
            const from = std.math.mul(u64, stripe.extent, extent_size) catch return error.Corrupt;
            const size = std.math.mul(u64, extents, extent_size) catch return error.Corrupt;
            const start = std.math.add(u64, place.start, from) catch return error.Corrupt;
            if (start > part.size or size > part.size - start) return error.Corrupt;
            try runs.append(gpa, .{
                .at = std.math.mul(u64, try number(s, "start_extent"), extent_size) catch return error.Corrupt,
                .start = part.start + start,
                .size = size,
            });
        }
        std.mem.sort(Run, runs.items, {}, struct {
            fn lt(_: void, a: Run, b: Run) bool {
                return a.at < b.at;
            }
        }.lt);
        var size: u64 = 0;
        for (runs.items) |r| {
            if (r.at != size) return error.Corrupt;
            size = std.math.add(u64, size, r.size) catch return error.Corrupt;
        }
        if (size == 0) return error.Corrupt;
        return .{ .part = .{ .disk = for (places) |p| {
            if (p.part) |part| break part.disk;
        } else unreachable, .start = 0, .size = size, .runs = runs.items } };
    }
};

/// A physical volume as the group's metadata has it: where its extents start and how many there
/// are; `part` is null if it isn't on this disk.
const Place = struct { name: []const u8, part: ?Part, start: u64, count: u64 };

/// The group a metadata text is of.
fn group(text: []const u8) Error!Group {
    var it: Entries = .{ .text = text };
    while (try it.next()) |e| {
        const body = e.body orelse continue;
        if (!nameOk(e.name)) return error.Corrupt;
        return .{ .name = e.name, .id = try string(body, "id"), .seqno = try number(body, "seqno"), .body = body };
    }
    return error.Corrupt;
}

/// Whether `text` ("1Qx2gR-QRjz-...") is `id` with dashes.
fn sameId(id: *const [32]u8, text: []const u8) bool {
    var n: usize = 0;
    for (text) |c| {
        if (c == '-') continue;
        if (n == id.len or id[n] != c) return false;
        n += 1;
    }
    return n == id.len;
}

/// What LVM2 allows in names (they go into the kernel's command line).
fn nameOk(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "+_.-", c) == null) return false;
    return name.len > 0 and name.len <= 128;
}

/// The volume's device node: /dev/mapper/<group>-<volume>, with the dashes in the names doubled.
pub fn mapperPath(gpa: std.mem.Allocator, vg: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "/dev/mapper/");
    for ([_][]const u8{ vg, name }, 0..) |part, k| {
        if (k > 0) try out.append(gpa, '-');
        for (part) |c| try out.appendNTimes(gpa, c, if (c == '-') 2 else 1);
    }
    return out.items;
}

// The text: `name = value` and `name { ... }`, values being numbers, strings and lists of them.

/// The entries at one level of a text.
const Entries = struct {
    text: []const u8,
    at: usize = 0,

    /// A section has a `body`, a setting a `value` (as written).
    const Entry = struct { name: []const u8, body: ?[]const u8 = null, value: []const u8 = "" };

    fn next(e: *Entries) Error!?Entry {
        const name = e.token() orelse return null;
        if (std.mem.indexOfScalar(u8, "{}[]=,\"", name[0]) != null) return error.Corrupt;
        const mark = e.token() orelse return error.Corrupt;
        if (mark[0] == '{') {
            const start = e.at;
            var depth: usize = 1;
            while (true) {
                const t = e.token() orelse return error.Corrupt;
                if (t[0] == '{') depth += 1;
                if (t[0] == '}') depth -= 1;
                if (depth == 0) return .{ .name = name, .body = e.text[start .. e.at - 1] };
            }
        }
        if (mark[0] != '=') return error.Corrupt;
        const first = e.token() orelse return error.Corrupt;
        const start = e.at - first.len;
        if (first[0] == '[') {
            while ((e.token() orelse return error.Corrupt)[0] != ']') {}
        } else if (std.mem.indexOfScalar(u8, "{}]=,", first[0]) != null) return error.Corrupt;
        return .{ .name = name, .value = e.text[start..e.at] };
    }

    /// The next token: a string with its quotes, one of { } [ ] = , or a word.
    fn token(e: *Entries) ?[]const u8 {
        const t = e.text;
        while (e.at < t.len) {
            const c = t[e.at];
            if (c == '#') {
                e.at = std.mem.indexOfScalarPos(u8, t, e.at, '\n') orelse t.len;
            } else if (c <= ' ') {
                e.at += 1;
            } else break;
        }
        if (e.at >= t.len) return null;
        const start = e.at;
        e.at += 1;
        switch (t[start]) {
            '{', '}', '[', ']', '=', ',' => {},
            '"' => {
                while (e.at < t.len and t[e.at] != '"') e.at += if (t[e.at] == '\\') 2 else 1;
                e.at = @min(e.at + 1, t.len);
            },
            else => while (e.at < t.len and t[e.at] > ' ' and std.mem.indexOfScalar(u8, "{}[]=,\"#", t[e.at]) == null) : (e.at += 1) {},
        }
        return t[start..e.at];
    }
};

fn find(text: []const u8, name: []const u8) Error!?Entries.Entry {
    var it: Entries = .{ .text = text };
    while (try it.next()) |e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

fn section(text: []const u8, name: []const u8) Error!?[]const u8 {
    return (try find(text, name) orelse return null).body;
}

fn number(text: []const u8, name: []const u8) Error!u64 {
    const e = try find(text, name) orelse return error.Corrupt;
    return std.fmt.parseInt(u64, e.value, 10) catch error.Corrupt;
}

fn unquote(value: []const u8) Error![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return error.Corrupt;
    return value[1 .. value.len - 1];
}

fn string(text: []const u8, name: []const u8) Error![]const u8 {
    const e = try find(text, name) orelse return error.Corrupt;
    return unquote(e.value);
}

/// Whether the list `name` has the string `want`.
fn listed(text: []const u8, name: []const u8, want: []const u8) Error!bool {
    const e = try find(text, name) orelse return false;
    var it: Entries = .{ .text = e.value };
    while (it.token()) |t| if (t.len > 2 and std.mem.eql(u8, t[1 .. t.len - 1], want)) return true;
    return false;
}

/// The physical volume and extent a segment's `stripes = [ "pv0", 0 ]` starts with.
fn firstStripe(text: []const u8) Error!struct { pv: []const u8, extent: u64 } {
    const e = try find(text, "stripes") orelse return error.Corrupt;
    var it: Entries = .{ .text = e.value };
    if ((it.token() orelse return error.Corrupt)[0] != '[') return error.Corrupt;
    const pv = try unquote(it.token() orelse return error.Corrupt);
    if ((it.token() orelse return error.Corrupt)[0] != ',') return error.Corrupt;
    return .{ .pv = pv, .extent = std.fmt.parseInt(u64, it.token() orelse return error.Corrupt, 10) catch return error.Corrupt };
}

test Entries {
    const text =
        \\# a comment { "
        \\vg0 {
        \\  id = "a\"}b"   # another }
        \\  seqno=12
        \\  tags = ["x}", "y", 3]
        \\  empty { }
        \\  sub { deep { n = -1 } }
        \\}
        \\version = 1
    ;
    var it: Entries = .{ .text = text };
    const vg = (try it.next()).?;
    try std.testing.expectEqualStrings("vg0", vg.name);
    try std.testing.expectEqualStrings("a\\\"}b", try string(vg.body.?, "id"));
    try std.testing.expectEqual(12, try number(vg.body.?, "seqno"));
    try std.testing.expect(try listed(vg.body.?, "tags", "y"));
    try std.testing.expect(!try listed(vg.body.?, "tags", "z"));
    try std.testing.expectEqualStrings(" ", (try section(vg.body.?, "empty")).?);
    try std.testing.expectEqualStrings("-1", (try find((try section((try section(vg.body.?, "sub")).?, "deep")).?, "n")).?.value);
    try std.testing.expectEqualStrings("1", (try it.next()).?.value);
    try std.testing.expectEqual(null, try it.next());
    // Unbalanced and odd ones.
    for ([_][]const u8{ "a {", "}", "a", "a =", "a = }", "= 1", "a { \"", "a = [1", "a { b { }", "a b" }) |bad| {
        var b: Entries = .{ .text = bad };
        try std.testing.expectError(error.Corrupt, b.next());
    }
}

test mapperPath {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("/dev/mapper/vg--0-root", try mapperPath(arena_state.allocator(), "vg-0", "root"));
    try std.testing.expectEqualStrings("/dev/mapper/ubuntu--vg-ubuntu--lv", try mapperPath(arena_state.allocator(), "ubuntu-vg", "ubuntu-lv"));
}
