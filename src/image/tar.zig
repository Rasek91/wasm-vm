//! A tar reader for image layers: ustar with the POSIX pax and GNU extensions (long names and
//! link names, base-256 numbers), every entry type a root filesystem has (files, hard links,
//! symlinks, device nodes, directories, FIFOs) and their owners, modes and times. The entries'
//! data isn't read: each entry says where its data is in the archive, so a caller can skip it
//! (a file reader seeks) and read it later from there.
//!
//! std.tar returns files, directories and symlinks only, without owners or device numbers.

const std = @import("std");
const Io = std.Io;

pub const block_size = 512;

pub const Kind = enum { file, hard_link, symlink, char, block, dir, fifo };

pub const Entry = struct {
    /// As in the archive (for example "./etc/passwd" or "usr/bin/"); valid until the next `next`.
    name: []const u8,
    /// Symlinks: the target. Hard links: the name of the entry it links to.
    link: []const u8,
    kind: Kind,
    /// Permission bits with setuid, setgid and sticky (07777).
    mode: u16,
    uid: u32,
    gid: u32,
    /// Seconds since the epoch.
    mtime: i64,
    /// Regular files: the data's size, at `offset` in the archive.
    size: u64,
    offset: u64,
    major: u32,
    minor: u32,
    /// Extended attributes the pax header carried (SCHILY.xattr.*), which aren't kept.
    xattrs: u32,
};

pub const Error = error{
    /// Not a tar archive, or a damaged one.
    BadTarHeader,
    BadTarNumber,
    BadPaxHeader,
    /// GNU sparse files and multi-volume archives.
    UnsupportedTarEntry,
    NameTooLong,
    EndOfStream,
    ReadFailed,
    OutOfMemory,
};

/// The name and link names the extensions can give: up to this long.
pub const max_name_len = 64 << 10;

pub const Reader = struct {
    in: *Io.Reader,
    gpa: std.mem.Allocator,
    /// The archive offset `in` is at.
    offset: u64 = 0,
    /// Data of the last entry not consumed yet (with its padding).
    skip: u64 = 0,
    name: std.ArrayList(u8) = .empty,
    link: std.ArrayList(u8) = .empty,
    done: bool = false,

    pub fn init(gpa: std.mem.Allocator, in: *Io.Reader) Reader {
        return .{ .in = in, .gpa = gpa };
    }

    pub fn deinit(r: *Reader) void {
        r.name.deinit(r.gpa);
        r.link.deinit(r.gpa);
    }

    fn discard(r: *Reader, n: u64) Error!void {
        try r.in.discardAll64(n);
        r.offset += n;
    }

    fn read(r: *Reader, buffer: []u8) Error!void {
        try r.in.readSliceAll(buffer);
        r.offset += buffer.len;
    }

    /// The next entry, or null at the end of the archive. The previous entry's data is skipped.
    pub fn next(r: *Reader) Error!?Entry {
        if (r.done) return null;
        try r.discard(r.skip);
        r.skip = 0;
        // What pax and GNU headers say about the next entry.
        var pax: Pax = .{};
        var long_name = false;
        var long_link = false;
        while (true) {
            var h: [block_size]u8 = undefined;
            r.read(&h) catch |err| switch (err) {
                // An archive that ends without its two zero blocks.
                error.EndOfStream => {
                    r.done = true;
                    return null;
                },
                else => return err,
            };
            if (std.mem.allEqual(u8, &h, 0)) {
                r.done = true;
                return null;
            }
            try checkSum(&h);
            const typeflag = h[156];
            const size = try number(u64, h[124..136]);
            const padded = try paddedSize(size);
            switch (typeflag) {
                'x' => {
                    if (size > 1 << 20) return error.BadPaxHeader;
                    const text = try r.gpa.alloc(u8, @intCast(size));
                    defer r.gpa.free(text);
                    try r.read(text);
                    try r.discard(padded - size);
                    try pax.parse(r, text);
                    continue;
                },
                // Global pax headers: nothing an image layer needs.
                'g' => {
                    try r.discard(padded);
                    continue;
                },
                'L', 'K' => {
                    if (size > max_name_len) return error.NameTooLong;
                    const list = if (typeflag == 'L') &r.name else &r.link;
                    list.clearRetainingCapacity();
                    try list.resize(r.gpa, @intCast(size));
                    try r.read(list.items);
                    try r.discard(padded - size);
                    // NUL-terminated.
                    list.shrinkRetainingCapacity(std.mem.indexOfScalar(u8, list.items, 0) orelse list.items.len);
                    if (typeflag == 'L') long_name = true else long_link = true;
                    continue;
                },
                'S', 'M' => return error.UnsupportedTarEntry,
                else => {},
            }
            if (pax.sparse) return error.UnsupportedTarEntry;

            var e: Entry = .{
                .name = "",
                .link = "",
                .kind = .file,
                .mode = @intCast(try number(u64, h[100..108]) & 0o7777),
                .uid = pax.uid orelse try number(u32, h[108..116]),
                .gid = pax.gid orelse try number(u32, h[116..124]),
                .mtime = pax.mtime orelse try number(i64, h[136..148]),
                .size = pax.size orelse size,
                .offset = r.offset,
                .major = 0,
                .minor = 0,
                .xattrs = pax.xattrs,
            };
            // Names: pax, then GNU, then the header (with the ustar prefix).
            if (!pax.path and !long_name) {
                r.name.clearRetainingCapacity();
                const posix = std.mem.eql(u8, h[257..263], "ustar\x00");
                const prefix = field(h[345..500]);
                if (posix and prefix.len > 0) {
                    try r.name.appendSlice(r.gpa, prefix);
                    try r.name.append(r.gpa, '/');
                }
                try r.name.appendSlice(r.gpa, field(h[0..100]));
            }
            if (!pax.linkpath and !long_link) {
                r.link.clearRetainingCapacity();
                try r.link.appendSlice(r.gpa, field(h[157..257]));
            }
            e.name = r.name.items;
            e.link = r.link.items;
            e.kind = switch (typeflag) {
                '1' => .hard_link,
                '2' => .symlink,
                '3' => .char,
                '4' => .block,
                '5' => .dir,
                '6' => .fifo,
                // Old archives mark directories with a trailing slash only.
                0, '0', '7' => if (std.mem.endsWith(u8, e.name, "/")) .dir else .file,
                // Unknown types are regular files (POSIX).
                else => .file,
            };
            if (e.kind == .char or e.kind == .block) {
                e.major = try number(u32, h[329..337]);
                e.minor = try number(u32, h[337..345]);
            }
            // Only regular files have data; the others' size field is skipped all the same.
            const data = try paddedSize(e.size);
            if (e.kind != .file) e.size = 0;
            r.skip = data;
            return e;
        }
    }
};

/// What a pax extended header says about the next entry.
const Pax = struct {
    path: bool = false,
    linkpath: bool = false,
    size: ?u64 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    mtime: ?i64 = null,
    xattrs: u32 = 0,
    sparse: bool = false,

    /// Records: "<length> <key>=<value>\n", the length counting the whole record.
    fn parse(p: *Pax, r: *Reader, text: []const u8) Error!void {
        var rest = text;
        while (rest.len > 0) {
            const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.BadPaxHeader;
            const len = std.fmt.parseInt(usize, rest[0..space], 10) catch return error.BadPaxHeader;
            if (len <= space + 1 or len > rest.len or rest[len - 1] != '\n') return error.BadPaxHeader;
            const record = rest[space + 1 .. len - 1];
            rest = rest[len..];
            const eq = std.mem.indexOfScalar(u8, record, '=') orelse return error.BadPaxHeader;
            const key = record[0..eq];
            const value = record[eq + 1 ..];
            const eql = std.mem.eql;
            if (eql(u8, key, "path")) {
                if (value.len > max_name_len) return error.NameTooLong;
                r.name.clearRetainingCapacity();
                try r.name.appendSlice(r.gpa, value);
                p.path = true;
            } else if (eql(u8, key, "linkpath")) {
                if (value.len > max_name_len) return error.NameTooLong;
                r.link.clearRetainingCapacity();
                try r.link.appendSlice(r.gpa, value);
                p.linkpath = true;
            } else if (eql(u8, key, "size")) {
                p.size = std.fmt.parseInt(u64, value, 10) catch return error.BadPaxHeader;
            } else if (eql(u8, key, "uid")) {
                p.uid = std.fmt.parseInt(u32, value, 10) catch return error.BadPaxHeader;
            } else if (eql(u8, key, "gid")) {
                p.gid = std.fmt.parseInt(u32, value, 10) catch return error.BadPaxHeader;
            } else if (eql(u8, key, "mtime")) {
                // Seconds, maybe with a fraction.
                const whole = value[0 .. std.mem.indexOfScalar(u8, value, '.') orelse value.len];
                p.mtime = std.fmt.parseInt(i64, whole, 10) catch return error.BadPaxHeader;
            } else if (std.mem.startsWith(u8, key, "SCHILY.xattr.") or std.mem.startsWith(u8, key, "LIBARCHIVE.xattr.")) {
                p.xattrs += 1;
            } else if (std.mem.startsWith(u8, key, "GNU.sparse.")) {
                p.sparse = true;
            }
        }
    }
};

/// What data of `size` bytes takes in the archive, up to the next block. Sizes no file has (2^63
/// and more, which an archive can claim) are refused: rounding one up could overflow.
fn paddedSize(size: u64) error{BadTarNumber}!u64 {
    if (size > std.math.maxInt(i64)) return error.BadTarNumber;
    return std.mem.alignForward(u64, size, block_size);
}

/// A header string field: up to its first NUL.
fn field(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
}

/// A numeric field: octal digits (between spaces or NULs), or base-256 (big-endian two's
/// complement, the first byte's top bit set) for values octal can't hold.
fn number(comptime T: type, bytes: []const u8) error{BadTarNumber}!T {
    if (bytes[0] & 0x80 != 0) {
        // The first byte's top bit is the marker; the next bit is the sign.
        var v: i128 = if (bytes[0] & 0x40 != 0) -1 else 0;
        v = (v << 6) | (bytes[0] & 0x3f);
        for (bytes[1..]) |b| {
            if (v > std.math.maxInt(i64) or v < std.math.minInt(i64)) return error.BadTarNumber;
            v = (v << 8) | b;
        }
        return std.math.cast(T, v) orelse error.BadTarNumber;
    }
    const digits = std.mem.trim(u8, bytes, " \x00");
    if (digits.len == 0) return 0;
    return std.fmt.parseInt(T, digits, 8) catch error.BadTarNumber;
}

/// The header checksum: the sum of its bytes, the checksum field counted as spaces (unsigned, or
/// signed as some old tars did).
fn checkSum(h: *const [block_size]u8) error{BadTarHeader}!void {
    const want = number(u64, h[148..156]) catch return error.BadTarHeader;
    var unsigned: u64 = 0;
    var signed: i64 = 0;
    for (h, 0..) |b, i| {
        const v: u8 = if (i >= 148 and i < 156) ' ' else b;
        unsigned += v;
        signed += @as(i8, @bitCast(v));
    }
    if (want != unsigned and @as(i64, @bitCast(want)) != signed) return error.BadTarHeader;
}

/// Writes tar archives, for tests and fixtures: ustar headers, with pax or GNU headers for long
/// names when asked.
pub const Writer = struct {
    out: *Io.Writer,

    pub const Header = struct {
        name: []const u8,
        kind: Kind = .file,
        link: []const u8 = "",
        mode: u16 = 0o644,
        uid: u32 = 0,
        gid: u32 = 0,
        mtime: i64 = 0,
        major: u32 = 0,
        minor: u32 = 0,
        /// How to store a name longer than 100 bytes.
        long: enum { pax, gnu } = .pax,
        /// Pax records to add ("key=value").
        records: []const []const u8 = &.{},
    };

    pub fn add(w: Writer, header: Header, data: []const u8) Io.Writer.Error!void {
        var records: [8][]const u8 = undefined;
        var n: usize = 0;
        var pax_buffer: [2][300]u8 = undefined;
        for (header.records) |rec| {
            records[n] = rec;
            n += 1;
        }
        if (header.name.len > 100 or header.link.len > 100) switch (header.long) {
            .gnu => {
                if (header.name.len > 100) try w.gnu('L', header.name);
                if (header.link.len > 100) try w.gnu('K', header.link);
            },
            .pax => {
                if (header.name.len > 100) {
                    records[n] = std.fmt.bufPrint(&pax_buffer[0], "path={s}", .{header.name}) catch unreachable;
                    n += 1;
                }
                if (header.link.len > 100) {
                    records[n] = std.fmt.bufPrint(&pax_buffer[1], "linkpath={s}", .{header.link}) catch unreachable;
                    n += 1;
                }
            },
        };
        if (n > 0) {
            var text_buffer: [4096]u8 = undefined;
            var text: Io.Writer = .fixed(&text_buffer);
            for (records[0..n]) |rec| {
                // The length counts itself.
                var len = rec.len + 3;
                while (std.fmt.count("{d}", .{len}) + rec.len + 2 != len) len += 1;
                text.print("{d} {s}\n", .{ len, rec }) catch unreachable;
            }
            try w.block(.{ .name = "PaxHeaders/x", .mode = 0o644 }, 'x', text.buffered().len);
            try w.body(text.buffered());
        }
        const typeflag: u8 = switch (header.kind) {
            .file => '0',
            .hard_link => '1',
            .symlink => '2',
            .char => '3',
            .block => '4',
            .dir => '5',
            .fifo => '6',
        };
        try w.block(header, typeflag, data.len);
        try w.body(data);
    }

    fn gnu(w: Writer, typeflag: u8, name: []const u8) Io.Writer.Error!void {
        try w.block(.{ .name = "././@LongLink" }, typeflag, name.len + 1);
        try w.out.writeAll(name);
        try w.out.writeByte(0);
        try w.out.splatByteAll(0, std.mem.alignForward(usize, name.len + 1, block_size) - name.len - 1);
    }

    fn body(w: Writer, bytes: []const u8) Io.Writer.Error!void {
        try w.out.writeAll(bytes);
        try w.out.splatByteAll(0, std.mem.alignForward(usize, bytes.len, block_size) - bytes.len);
    }

    fn block(w: Writer, header: Header, typeflag: u8, size: u64) Io.Writer.Error!void {
        var h: [block_size]u8 = @splat(0);
        const copy = struct {
            fn f(dst: []u8, s: []const u8) void {
                @memcpy(dst[0..@min(dst.len, s.len)], s[0..@min(dst.len, s.len)]);
            }
        }.f;
        copy(h[0..100], header.name);
        _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{header.mode}) catch unreachable;
        _ = std.fmt.bufPrint(h[108..116], "{o:0>7}", .{header.uid}) catch unreachable;
        _ = std.fmt.bufPrint(h[116..124], "{o:0>7}", .{header.gid}) catch unreachable;
        if (size < 0o77777777777) {
            _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{size}) catch unreachable;
        } else {
            h[124] = 0x80;
            std.mem.writeInt(u64, h[128..136], size, .big);
        }
        _ = std.fmt.bufPrint(h[136..148], "{o:0>11}", .{@as(u64, @intCast(@max(header.mtime, 0)))}) catch unreachable;
        h[156] = typeflag;
        copy(h[157..257], header.link);
        @memcpy(h[257..265], "ustar\x0000");
        _ = std.fmt.bufPrint(h[329..337], "{o:0>7}", .{header.major}) catch unreachable;
        _ = std.fmt.bufPrint(h[337..345], "{o:0>7}", .{header.minor}) catch unreachable;
        @memset(h[148..156], ' ');
        var sum: u32 = 0;
        for (h) |b| sum += b;
        _ = std.fmt.bufPrint(h[148..156], "{o:0>6}\x00", .{sum}) catch unreachable;
        try w.out.writeAll(&h);
    }

    /// The two zero blocks that end an archive.
    pub fn finish(w: Writer) Io.Writer.Error!void {
        try w.out.splatByteAll(0, 2 * block_size);
    }
};

test Reader {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w: Writer = .{ .out = &out.writer };
    const long_dir = "d" ** 120;
    try w.add(.{ .name = "./etc/", .kind = .dir, .mode = 0o755, .mtime = 1700000000 }, "");
    try w.add(.{ .name = "./etc/passwd", .uid = 1000, .gid = 50, .mode = 0o4755 }, "root:x:0:0\n");
    try w.add(.{ .name = long_dir ++ "/pax-name", .long = .pax }, "pax");
    try w.add(.{ .name = long_dir ++ "/gnu-name", .long = .gnu }, "gnu");
    try w.add(.{ .name = "link", .kind = .symlink, .link = "/" ++ long_dir, .long = .gnu }, "");
    try w.add(.{ .name = "hard", .kind = .hard_link, .link = "./etc/passwd" }, "");
    try w.add(.{ .name = "dev/null", .kind = .char, .major = 1, .minor = 3, .mode = 0o666 }, "");
    try w.add(.{ .name = "dev/sda", .kind = .block, .major = 8, .minor = 0 }, "");
    try w.add(.{ .name = "fifo", .kind = .fifo }, "");
    try w.add(.{ .name = "big-ids", .records = &.{ "uid=3000000000", "gid=70000", "mtime=1700000001.5", "SCHILY.xattr.security.capability=x" } }, "");
    try w.finish();

    var in: Io.Reader = .fixed(out.written());
    var r: Reader = .init(gpa, &in);
    defer r.deinit();
    var e = (try r.next()).?;
    try std.testing.expectEqualStrings("./etc/", e.name);
    try std.testing.expectEqual(Kind.dir, e.kind);
    try std.testing.expectEqual(1700000000, e.mtime);
    e = (try r.next()).?;
    try std.testing.expectEqualStrings("./etc/passwd", e.name);
    try std.testing.expectEqual(0o4755, e.mode);
    try std.testing.expectEqual(1000, e.uid);
    try std.testing.expectEqual(50, e.gid);
    try std.testing.expectEqual(11, e.size);
    try std.testing.expectEqualStrings("root:x:0:0\n", out.written()[@intCast(e.offset)..][0..11]);
    e = (try r.next()).?;
    try std.testing.expectEqualStrings(long_dir ++ "/pax-name", e.name);
    try std.testing.expectEqualStrings("pax", out.written()[@intCast(e.offset)..][0..3]);
    e = (try r.next()).?;
    try std.testing.expectEqualStrings(long_dir ++ "/gnu-name", e.name);
    try std.testing.expectEqualStrings("gnu", out.written()[@intCast(e.offset)..][0..3]);
    e = (try r.next()).?;
    try std.testing.expectEqual(Kind.symlink, e.kind);
    try std.testing.expectEqualStrings("link", e.name);
    try std.testing.expectEqualStrings("/" ++ long_dir, e.link);
    e = (try r.next()).?;
    try std.testing.expectEqual(Kind.hard_link, e.kind);
    try std.testing.expectEqualStrings("./etc/passwd", e.link);
    e = (try r.next()).?;
    try std.testing.expectEqual(Kind.char, e.kind);
    try std.testing.expectEqual(1, e.major);
    try std.testing.expectEqual(3, e.minor);
    e = (try r.next()).?;
    try std.testing.expectEqual(Kind.block, e.kind);
    try std.testing.expectEqual(8, e.major);
    e = (try r.next()).?;
    try std.testing.expectEqual(Kind.fifo, e.kind);
    e = (try r.next()).?;
    try std.testing.expectEqualStrings("big-ids", e.name);
    try std.testing.expectEqual(3000000000, e.uid);
    try std.testing.expectEqual(70000, e.gid);
    try std.testing.expectEqual(1700000001, e.mtime);
    try std.testing.expectEqual(1, e.xattrs);
    try std.testing.expectEqual(null, try r.next());
    try std.testing.expectEqual(null, try r.next());
}

test "tar sizes no file has are refused" {
    const gpa = std.testing.allocator;
    const max = std.math.maxInt(u64);
    // In the header (base-256), of a file and of the extended headers; and in a pax header.
    for ([_]u64{ 1 << 63, max - 511, max - 510, max }) |size| {
        for ([_]u8{ '0', '5', 'x', 'g', 'L', 'K' }) |typeflag| {
            var out: Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            const w: Writer = .{ .out = &out.writer };
            try w.block(.{ .name = "big" }, typeflag, size);
            var in: Io.Reader = .fixed(out.written());
            var r: Reader = .init(gpa, &in);
            defer r.deinit();
            try std.testing.expectError(error.BadTarNumber, r.next());
        }
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w: Writer = .{ .out = &out.writer };
        var record: [40]u8 = undefined;
        try w.add(.{ .name = "big", .records = &.{try std.fmt.bufPrint(&record, "size={d}", .{size})} }, "");
        var in: Io.Reader = .fixed(out.written());
        var r: Reader = .init(gpa, &in);
        defer r.deinit();
        try std.testing.expectError(error.BadTarNumber, r.next());
    }
    // The largest one that is taken isn't there: the archive is cut short.
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w: Writer = .{ .out = &out.writer };
    try w.block(.{ .name = "big" }, '0', std.math.maxInt(i64));
    var in: Io.Reader = .fixed(out.written());
    var r: Reader = .init(gpa, &in);
    defer r.deinit();
    try std.testing.expectEqual(std.math.maxInt(i64), (try r.next()).?.size);
    try std.testing.expectError(error.EndOfStream, r.next());
}

test "tar edge cases" {
    // Base-256 numbers, plain octal with spaces.
    try std.testing.expectEqual(0o755, try number(u32, "0000755\x00"));
    try std.testing.expectEqual(0o755, try number(u32, "   755 \x00"));
    try std.testing.expectEqual(0, try number(u32, "\x00\x00\x00\x00"));
    try std.testing.expectEqual(1 << 40, try number(u64, &[_]u8{ 0x80, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0 }));
    try std.testing.expectEqual(-1, try number(i64, &[_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }));
    try std.testing.expectError(error.BadTarNumber, number(u32, "0000899\x00"));
    try std.testing.expectError(error.BadTarNumber, number(u32, &[_]u8{ 0x80, 0, 0, 1, 0, 0, 0, 0 }));

    const gpa = std.testing.allocator;
    // A damaged checksum, a GNU sparse entry, a truncated archive, no end blocks.
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w: Writer = .{ .out = &out.writer };
    try w.add(.{ .name = "a" }, "x");
    const one = out.written().len;
    {
        const bytes = try gpa.dupe(u8, out.written());
        defer gpa.free(bytes);
        bytes[0] = 'b';
        var in: Io.Reader = .fixed(bytes);
        var r: Reader = .init(gpa, &in);
        defer r.deinit();
        try std.testing.expectError(error.BadTarHeader, r.next());
    }
    {
        var in: Io.Reader = .fixed(out.written());
        var r: Reader = .init(gpa, &in);
        defer r.deinit();
        try std.testing.expectEqualStrings("a", (try r.next()).?.name);
        try std.testing.expectEqual(null, try r.next());
    }
    {
        var in: Io.Reader = .fixed(out.written()[0 .. one - 100]);
        var r: Reader = .init(gpa, &in);
        defer r.deinit();
        _ = (try r.next()).?;
        // The data is cut short: skipping it fails.
        try std.testing.expectError(error.EndOfStream, r.next());
    }
    try w.add(.{ .name = "s", .records = &.{"GNU.sparse.major=1"} }, "");
    {
        var in: Io.Reader = .fixed(out.written());
        var r: Reader = .init(gpa, &in);
        defer r.deinit();
        _ = (try r.next()).?;
        try std.testing.expectError(error.UnsupportedTarEntry, r.next());
    }
}
