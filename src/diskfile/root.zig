//! The page's reader of disk image files that aren't raw: qcow2, VMDK, VDI, VHD and VHDX, as the raw
//! disk in them. web/diskfile-worker.js runs this module, diskfile.wasm, in a worker of its own, so
//! that a hostile image meets nothing else of the page; what it can make this module do is give wrong
//! bytes for its own disk, or trap.
//!
//! JS gives the file's bytes (`file_read`) and asks for the disk's (`read`). Nothing of an image is
//! trusted: every place in the file is checked (source.zig), tables are read through a cache of a fixed
//! size whatever size they claim, a compressed cluster or grain is inflated into a buffer of its size
//! and no further, and nothing follows a chain (no table leads to another one of its kind). Images
//! that need a second file, a key or a feature unknown here are refused, saying why.
//!
//! It also lays out the qcow2 images that the page exports disks as (web/export.js, in an instance of its
//! own: image/qcow2_writer.zig).

const std = @import("std");
const builtin = @import("builtin");
const image = @import("image");
pub const Source = image.source.Source;
const Tables = image.source.Tables;
const qcow2_writer = image.qcow2_writer;
const Qcow2 = image.qcow2.Qcow2;
const Vmdk = @import("vmdk.zig").Vmdk;
const Vdi = @import("vdi.zig").Vdi;
const Vhd = @import("vhd.zig").Vhd;
const Vhdx = @import("vhdx.zig").Vhdx;

/// Why an image is refused, to be read after the file's name ("disk.vmdk is ...").
pub const Report = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn fail(r: *Report, comptime fmt: []const u8, args: anytype) error{Refused} {
        var w: std.Io.Writer = .fixed(&r.buffer);
        w.print(fmt, args) catch {};
        r.len = w.end;
        return error.Refused;
    }

    pub fn text(r: *const Report) []const u8 {
        return r.buffer[0..r.len];
    }

    /// A name from the image, for a message: quoted, its printable ASCII only, the first 100.
    pub fn name(bytes: []const u8) std.fmt.Alt([]const u8, printName) {
        return .{ .data = bytes };
    }

    fn printName(bytes: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('"');
        for (bytes[0..@min(bytes.len, 100)]) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?');
        try w.writeAll(if (bytes.len > 100) "...\"" else "\"");
    }
};

/// A disk image, open.
pub const Image = struct {
    format: Format,

    const Format = union(enum) { qcow2: Qcow2, vmdk: Vmdk, vdi: Vdi, vhd: Vhd, vhdx: Vhdx };

    /// Opens the image, whose format its first bytes (VHD: or its last ones) say. error.Refused:
    /// `report` has why.
    pub fn open(gpa: std.mem.Allocator, source: Source, report: *Report) error{ Refused, ReadFailed, OutOfMemory }!Image {
        return tryOpen(gpa, source, report) catch |err| switch (err) {
            error.Refused => error.Refused,
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.ReadFailed,
            else => report.fail("{s}", .{refusal(err)}),
        };
    }

    fn tryOpen(gpa: std.mem.Allocator, source: Source, report: *Report) anyerror!Image {
        var head_buffer: [512]u8 = undefined;
        const head = head_buffer[0..@intCast(@min(source.size, head_buffer.len))];
        try source.read(0, head);
        const tables: Tables = .{ .gpa = gpa, .source = source };
        if (std.mem.startsWith(u8, head, image.qcow2.magic)) return .{ .format = .{ .qcow2 = try openQcow2(gpa, source, head, report) } };
        if (std.mem.startsWith(u8, head, @import("vmdk.zig").magic)) return .{ .format = .{ .vmdk = try .init(tables, report) } };
        if (std.mem.startsWith(u8, head, @import("vmdk.zig").descriptor_magic)) try @import("vmdk.zig").refuseDescriptor(gpa, source, report);
        if (std.mem.startsWith(u8, head, @import("vhdx.zig").file_signature)) return .{ .format = .{ .vhdx = try .init(tables, report) } };
        const vdi = @import("vdi.zig");
        if (head.len >= vdi.signature_at + 4 and std.mem.readInt(u32, head[vdi.signature_at..][0..4], .little) == vdi.signature) {
            return .{ .format = .{ .vdi = try .init(tables, report) } };
        }
        const vhd = @import("vhd.zig");
        var tail: [vhd.cookie.len]u8 = @splat(0);
        if (source.size >= vhd.footer_size) try source.read(source.size - vhd.footer_size, &tail);
        if (std.mem.startsWith(u8, head, vhd.cookie) or std.mem.eql(u8, &tail, vhd.cookie)) {
            return .{ .format = .{ .vhd = try .init(tables, report) } };
        }
        return report.fail("isn't a disk image this page knows", .{});
    }

    fn openQcow2(gpa: std.mem.Allocator, source: Source, head: []const u8, report: *Report) !Qcow2 {
        var q: Qcow2 = try .init(gpa, source, head);
        errdefer q.deinit();
        if (q.header.backing_offset != 0 and q.header.backing_len > 0) {
            var buffer: [1023]u8 = undefined;
            const backing = buffer[0..q.header.backing_len];
            try source.read(q.header.backing_offset, backing);
            return report.fail("is a qcow2 image on top of another one, {f}, and this page opens one file. \"qemu-img convert -O qcow2\" makes one image of them", .{Report.name(backing)});
        }
        return q;
    }

    /// What a reader's error means.
    fn refusal(err: anyerror) []const u8 {
        return switch (err) {
            error.UnsupportedVersion => "is a qcow2 image of a version this page doesn't know (it reads 2 and 3)",
            error.Encrypted => "is an encrypted qcow2 image. Decrypt it first (qemu-img convert)",
            error.ExternalDataFile => "is a qcow2 image whose data is in another file. \"qemu-img convert -O qcow2\" makes one file of them",
            error.ExtendedL2 => "is a qcow2 image with subclusters (extended L2 entries), which this page doesn't read. \"qemu-img convert -O qcow2\" makes one without",
            error.MarkedCorrupt => "is a qcow2 image that is marked corrupt. \"qemu-img check -r all\" may repair it",
            error.UnknownFeature => "is a qcow2 image with a feature this page doesn't know",
            error.UnknownCompression => "is a qcow2 image with an unknown compression",
            else => "is a damaged disk image",
        };
    }

    pub fn close(im: *Image) void {
        switch (im.format) {
            inline else => |*f| f.deinit(),
        }
    }

    /// The disk's size in bytes, as the image has it.
    pub fn size(im: *const Image) u64 {
        return switch (im.format) {
            .qcow2 => |*q| q.header.size,
            inline else => |*f| f.size,
        };
    }

    /// Fills `out` with the disk's bytes at `offset`, zeros past its end; false if the image has no
    /// data there: they are all zeros.
    pub fn read(im: *Image, offset: u64, out: []u8) error{ ReadFailed, OutOfMemory, Corrupt }!bool {
        const any: anyerror!bool = switch (im.format) {
            inline else => |*f| f.read(offset, out),
        };
        return any catch |err| switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Corrupt,
        };
    }
};

// ---- The module's exports (web/diskfile-worker.js).

const is_wasm = builtin.cpu.arch.isWasm();
const gpa_wasm = if (is_wasm) std.heap.wasm_allocator else std.testing.allocator;

/// The most a `read` gives.
const max_read = 4 << 20;

var open_image: ?Image = null;
var report_wasm: Report = .{};
var buffer_wasm: []u8 = &.{};

const imports = struct {
    /// Reads `len` bytes at `at` of the file to `ptr`; false: it failed (JS knows why).
    extern "env" fn file_read(ptr: [*]u8, len: u32, at: f64) bool;
};

fn readFile(_: *anyopaque, offset: u64, out: []u8) anyerror!void {
    if (!imports.file_read(out.ptr, @intCast(out.len), @floatFromInt(offset))) return error.ReadFailed;
}

/// Opens the image in the file, of `file_size` bytes: 0, or -1 (the message says why).
fn openWasm(file_size: f64) callconv(.c) i32 {
    var none: u8 = 0;
    buffer_wasm = gpa_wasm.alloc(u8, max_read) catch return fail(error.OutOfMemory);
    open_image = Image.open(gpa_wasm, .{ .ctx = &none, .size = @intFromFloat(file_size), .readFn = readFile }, &report_wasm) catch |err| return fail(err);
    return 0;
}

fn fail(err: anyerror) i32 {
    switch (err) {
        error.Refused => {},
        error.OutOfMemory => report_wasm.fail("needs more memory than its reader may have", .{}) catch {},
        error.ReadFailed => report_wasm.fail("can't be read", .{}) catch {},
        else => report_wasm.fail("is damaged or cut off: a part of its disk can't be read", .{}) catch {},
    }
    return -1;
}

fn formatWasm() callconv(.c) u32 {
    return @intFromEnum(open_image.?.format);
}

fn sizeWasm() callconv(.c) f64 {
    return @floatFromInt(open_image.?.size());
}

/// The disk's `len` bytes at `at` into the buffer: 1, 0 if they are all zeros, or -1 (the message).
fn readWasm(at: f64, len: u32) callconv(.c) i32 {
    const any = open_image.?.read(@intFromFloat(at), buffer_wasm[0..len]) catch |err| return fail(err);
    return @intFromBool(any);
}

fn bufferWasm() callconv(.c) [*]const u8 {
    return buffer_wasm.ptr;
}

fn messagePtr() callconv(.c) [*]const u8 {
    return &report_wasm.buffer;
}

fn messageLen() callconv(.c) u32 {
    return @intCast(report_wasm.len);
}

// Writing one: `export_map` for the disk's size, whose bits JS sets, then `export_layout`, then the file's first
// clusters from `export_metadata`. The data's, in the disk's order, come after them.

var export_size: u64 = 0;
var export_map: []u8 = &.{};
var export_layout: ?qcow2_writer.Layout = null;
var export_cluster: [qcow2_writer.cluster_size]u8 = undefined;

/// The map (qcow2_writer.zig `Layout.map`, all zeros) for a disk of `size` bytes; null: it can't be one's
/// size, or there's no memory.
fn exportMap(size: f64) callconv(.c) ?[*]u8 {
    export_size = @intFromFloat(size);
    export_map = gpa_wasm.alloc(u8, qcow2_writer.Layout.mapLen(export_size) catch return null) catch return null;
    @memset(export_map, 0);
    return export_map.ptr;
}

/// How many clusters of metadata the file has, 0 if there's no memory.
fn exportLayout() callconv(.c) u32 {
    export_layout = qcow2_writer.Layout.init(gpa_wasm, export_size, export_map) catch return 0;
    return @intCast(export_layout.?.metadataClusters());
}

/// How many it has in all.
fn exportClusters() callconv(.c) u32 {
    return @intCast(export_layout.?.fileClusters());
}

fn exportMetadata(index: u32) callconv(.c) [*]const u8 {
    export_layout.?.metadata(index, &export_cluster);
    return &export_cluster;
}

comptime {
    if (is_wasm) {
        @export(&openWasm, .{ .name = "open" });
        @export(&formatWasm, .{ .name = "format" });
        @export(&sizeWasm, .{ .name = "size" });
        @export(&readWasm, .{ .name = "read" });
        @export(&bufferWasm, .{ .name = "buffer" });
        @export(&messagePtr, .{ .name = "message_ptr" });
        @export(&messageLen, .{ .name = "message_len" });
        @export(&exportMap, .{ .name = "export_map" });
        @export(&exportLayout, .{ .name = "export_layout" });
        @export(&exportClusters, .{ .name = "export_clusters" });
        @export(&exportMetadata, .{ .name = "export_metadata" });
    }
}

test {
    _ = @import("root_test.zig");
}
