//! VMware's VMDK images ("Virtual Disk Format 5.0"), those of one file: monolithicSparse, and
//! streamOptimized (an OVA's), whose grains are compressed. The disk is cut into grains (64 KiB); a
//! directory points to the tables of 512 grains' sectors. Little-endian. A text in the file, the
//! descriptor, says what kind of image it is, and names the files of an image of several.

const std = @import("std");
const image = @import("image");
const Source = image.source.Source;
const Tables = image.source.Tables;
const inflate = image.inflate;
const blocks = @import("blocks.zig");
const Report = @import("root.zig").Report;

pub const magic = "KDMV";
pub const descriptor_magic = "# Disk DescriptorFile";

const sector = 512;
const max_descriptor = 64 << 10;
const entries_per_table = 512;
const flag_zero_grains = 1 << 2;
const flag_compressed = 1 << 16;
const flag_markers = 1 << 17;
/// The directory's place is in a second header, at the file's end (a stream is written once).
const at_end = std.math.maxInt(u64);
const no_parent = "ffffffff";

const Header = struct {
    version: u32,
    flags: u32,
    /// The disk's size, in sectors, as everything here.
    capacity: u64,
    grain: u64,
    descriptor_at: u64,
    descriptor_len: u64,
    per_table: u32,
    directory_at: u64,
    compression: u16,

    fn parse(h: *const [sector]u8) !Header {
        if (!std.mem.eql(u8, h[0..4], magic)) return error.Corrupt;
        return .{
            .version = std.mem.readInt(u32, h[4..8], .little),
            .flags = std.mem.readInt(u32, h[8..12], .little),
            .capacity = std.mem.readInt(u64, h[12..20], .little),
            .grain = std.mem.readInt(u64, h[20..28], .little),
            .descriptor_at = std.mem.readInt(u64, h[28..36], .little),
            .descriptor_len = std.mem.readInt(u64, h[36..44], .little),
            .per_table = std.mem.readInt(u32, h[44..48], .little),
            .directory_at = std.mem.readInt(u64, h[56..64], .little),
            .compression = std.mem.readInt(u16, h[77..79], .little),
        };
    }
};

/// What a descriptor says.
const Descriptor = struct {
    kind: []const u8 = "",
    parent: []const u8 = no_parent,
    extents: usize = 0,
    /// The first extent's type and file.
    extent_type: []const u8 = "",
    extent_file: []const u8 = "",

    fn parse(text: []const u8) Descriptor {
        var d: Descriptor = .{};
        var lines = std.mem.tokenizeAny(u8, std.mem.sliceTo(text, 0), "\r\n");
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t");
            if (std.mem.startsWith(u8, line, "#")) continue;
            for ([_][]const u8{ "RW ", "RDONLY ", "NOACCESS " }) |access| {
                if (!std.mem.startsWith(u8, line, access)) continue;
                d.extents += 1;
                if (d.extents > 1) break;
                // RW <sectors> <type> "<file>" [<offset>]
                var words = std.mem.tokenizeScalar(u8, line[access.len..], ' ');
                _ = words.next();
                d.extent_type = words.next() orelse "";
                const from = (std.mem.indexOfScalar(u8, line, '"') orelse break) + 1;
                d.extent_file = std.mem.sliceTo(line[from..], '"');
                break;
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
            if (std.ascii.eqlIgnoreCase(key, "createType")) d.kind = value;
            if (std.ascii.eqlIgnoreCase(key, "parentCID")) d.parent = value;
        }
        return d;
    }
};

fn refuseParent(d: Descriptor, report: *Report) error{Refused}!void {
    if (std.ascii.eqlIgnoreCase(d.parent, no_parent) or d.parent.len == 0) return;
    return report.fail("is a differencing VMDK image (a snapshot's or a linked clone's): its other part is in another image. Clone the machine in full, or consolidate its snapshots, first", .{});
}

/// Why a file that is a descriptor alone can't be opened.
pub fn refuseDescriptor(gpa: std.mem.Allocator, source: Source, report: *Report) !noreturn {
    const text = try gpa.alloc(u8, @intCast(@min(source.size, max_descriptor)));
    defer gpa.free(text);
    try source.read(0, text);
    const d: Descriptor = .parse(text);
    try refuseParent(d, report);
    if (d.extents == 1 and std.mem.eql(u8, d.extent_type, "FLAT")) {
        return report.fail("is only the description of a VMDK image. Its disk is in the file {f} next to it: open that one", .{Report.name(d.extent_file)});
    }
    return report.fail("is only the description of a VMDK image ({f}). Its disk is in {d} other files. \"qemu-img convert -O qcow2\" makes one file of them", .{ Report.name(d.kind), d.extents });
}

pub const Vmdk = struct {
    tables: Tables,
    header: Header,
    size: u64,
    /// The last compressed grain, inflated.
    grain: []u8 = &.{},
    grain_index: ?u64 = null,
    /// A compressed grain as stored.
    stored: []u8 = &.{},

    pub fn init(tables: Tables, report: *Report) !Vmdk {
        var t = tables;
        errdefer t.deinit();
        const gpa = t.gpa;
        const source = t.source;
        var bytes: [sector]u8 = undefined;
        try source.read(0, &bytes);
        const first: Header = try .parse(&bytes);
        try refuseKind(gpa, source, first, report);
        var h = first;
        if (h.directory_at == at_end) {
            // Its end: a marker, the footer (this header again) and the end's marker, a sector each.
            const cut = "is cut off: the end of the VMDK image is missing. Download or copy it again";
            if (source.size < 4 * sector) return report.fail(cut, .{});
            try source.read(source.size - 2 * sector, &bytes);
            h = Header.parse(&bytes) catch return report.fail(cut, .{});
        }
        if (h.version == 0 or h.version > 3) return report.fail("is a VMDK image of version {d}, and this page reads 1 to 3", .{h.version});
        const grain_ok = h.grain >= 8 and h.grain <= 8192 and std.math.isPowerOfTwo(h.grain);
        if (!grain_ok or h.per_table != entries_per_table or h.capacity > 1 << 47) return error.Corrupt;
        const directory_len = 4 * (std.math.divCeil(u64, h.capacity, h.grain * entries_per_table) catch unreachable);
        const directory_at = std.math.mul(u64, h.directory_at, sector) catch return error.Corrupt;
        if (directory_at > source.size or directory_len > source.size - directory_at) return error.Corrupt;
        var v: Vmdk = .{ .tables = t, .header = h, .size = h.capacity * sector };
        if (h.flags & flag_compressed != 0) {
            if (h.compression != 1) return report.fail("is a VMDK image with an unknown compression ({d})", .{h.compression});
            const n: usize = @intCast(h.grain * sector);
            v.grain = try gpa.alloc(u8, n);
            errdefer gpa.free(v.grain);
            // (What doesn't compress gets a little longer.)
            v.stored = try gpa.alloc(u8, n + n / 8 + 1024 + inflate.slack);
        }
        return v;
    }

    /// Refuses the kinds of image whose disk isn't in this one file, by the descriptor in it.
    fn refuseKind(gpa: std.mem.Allocator, source: Source, h: Header, report: *Report) !void {
        const part = "is one part of a VMDK image of several files. \"qemu-img convert -O qcow2\", with the image's .vmdk without a number, makes one file of them";
        if (h.descriptor_at == 0 or h.descriptor_len == 0) return report.fail(part, .{});
        const at = std.math.mul(u64, h.descriptor_at, sector) catch return error.Corrupt;
        if (at > source.size) return error.Corrupt;
        const text = try gpa.alloc(u8, @intCast(@min(h.descriptor_len *| sector, max_descriptor, source.size - at)));
        defer gpa.free(text);
        try source.read(at, text);
        const d: Descriptor = .parse(text);
        try refuseParent(d, report);
        if (d.extents > 1) return report.fail(part, .{});
        for ([_][]const u8{ "monolithicSparse", "streamOptimized" }) |known| {
            if (std.ascii.eqlIgnoreCase(d.kind, known)) return;
        }
        return report.fail("is a VMDK image of a kind this page doesn't read ({f}): \"qemu-img convert -O qcow2\" makes one of it that it does", .{Report.name(d.kind)});
    }

    pub fn deinit(v: *Vmdk) void {
        v.tables.gpa.free(v.grain);
        v.tables.gpa.free(v.stored);
        v.tables.deinit();
    }

    pub fn place(v: *Vmdk, index: u64) !blocks.Place {
        const table = try v.tables.int(u32, v.header.directory_at * sector + 4 * (index / entries_per_table), .little);
        if (table == 0) return .zero;
        const at = try v.tables.int(u32, @as(u64, table) * sector + 4 * (index % entries_per_table), .little);
        // (1: a grain of zeros, where the flag says so. Else there's no grain in the file's first sectors.)
        if (at == 0 or (at == 1 and v.header.flags & flag_zero_grains != 0)) return .zero;
        if (v.header.flags & flag_compressed == 0) return .{ .at = @as(u64, at) * sector };
        try v.unpack(index, @as(u64, at) * sector);
        return .{ .bytes = v.grain };
    }

    /// Inflates grain `index`, stored at `at`, into `v.grain`, and no more than that, whatever it
    /// inflates to.
    fn unpack(v: *Vmdk, index: u64, at: u64) !void {
        if (v.grain_index == index) return;
        v.grain_index = null;
        const source = v.tables.source;
        var from = at;
        var len: usize = v.stored.len - inflate.slack;
        if (v.header.flags & flag_markers != 0) {
            // Before the grain: its first sector on the disk (8 bytes) and its length.
            var marker: [12]u8 = undefined;
            try source.read(at, &marker);
            len = std.mem.readInt(u32, marker[8..12], .little);
            if (len > v.stored.len - inflate.slack) return error.Corrupt;
            from += marker.len;
        }
        if (from > source.size) return error.Corrupt;
        const stored = v.stored[0..@intCast(@min(len, source.size - from))];
        try source.read(from, stored);
        const got = try inflate.inflate(.zlib, v.stored, stored.len, v.grain);
        // Only the disk's last one may be short.
        const start = index * v.grain.len;
        if (got < @min(v.grain.len, v.size - start)) return error.Corrupt;
        @memset(v.grain[got..], 0);
        v.grain_index = index;
    }

    pub fn read(v: *Vmdk, offset: u64, out: []u8) !bool {
        return blocks.read(v, v.tables.source, v.header.grain * sector, offset, out);
    }
};
