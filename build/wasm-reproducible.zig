//! Copies a wasm module without what depends on where and how it was built, for the engines:
//!   wasm-reproducible <in.wasm> <out.wasm>
//! - DWARF, the custom sections named `.debug_*`: it has the absolute paths of the source files
//!   (and it is most of an engine's size).
//! - the numbers in the names of anonymous and generic functions (`mem.eql__anon_5509` becomes
//!   `mem.eql__anon`): the compiler numbers them in the order its threads get to them, which
//!   changes with the machine's number of CPUs.
//! Everything else (the code, the data, the function names otherwise) stays byte for byte, so the
//! same commit and Zig version give the same engine in any checkout, on any machine.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: wasm-reproducible <in.wasm> <out.wasm>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const module = try cwd.readFileAlloc(io, args[1], arena, .limited(1 << 30));
    const out = rewrite(arena, module) catch |err| {
        std.debug.print("{s}: {t}\n", .{ args[1], err });
        return 1;
    };
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out });
    return 0;
}

const header = "\x00asm\x01\x00\x00\x00";

/// The words of the names that the compiler numbers: `<word>_<number>`.
const numbered = [_][]const u8{ "__anon", "__struct", "__enum", "__union", "__opaque" };

/// `module` without its `.debug_*` sections and its function names' numbers, owned by the caller.
pub fn rewrite(gpa: Allocator, module: []const u8) error{ NotWasm, Malformed, OutOfMemory }![]u8 {
    if (!std.mem.startsWith(u8, module, header)) return error.NotWasm;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, header);
    var pos: usize = header.len;
    while (pos < module.len) {
        const start = pos;
        const id = module[pos];
        pos += 1;
        const payload = try readBytes(module, &pos);
        if (id == 0) {
            var name_pos: usize = 0;
            const name = try readBytes(payload, &name_pos);
            if (std.mem.startsWith(u8, name, ".debug_")) continue;
            if (std.mem.eql(u8, name, "name")) {
                try appendNameSection(gpa, &out, payload, name_pos);
                continue;
            }
        }
        try out.appendSlice(gpa, module[start..pos]);
    }
    return out.toOwnedSlice(gpa);
}

/// Appends the `name` section `payload` (its subsections from `start` on) with the numbers
/// dropped from the function names (subsection 1), the other subsections as they are.
fn appendNameSection(gpa: Allocator, out: *std.ArrayList(u8), payload: []const u8, start: usize) !void {
    var section: std.ArrayList(u8) = .empty;
    defer section.deinit(gpa);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(gpa);
    try section.appendSlice(gpa, payload[0..start]);
    var pos = start;
    while (pos < payload.len) {
        const sub_start = pos;
        const id = payload[pos];
        pos += 1;
        const sub = try readBytes(payload, &pos);
        if (id != 1) {
            try section.appendSlice(gpa, payload[sub_start..pos]);
            continue;
        }
        // A vector of (function index, name).
        names.clearRetainingCapacity();
        var sub_pos: usize = 0;
        const count = try readUleb(sub, &sub_pos);
        try appendUleb(gpa, &names, count);
        for (0..count) |_| {
            try appendUleb(gpa, &names, try readUleb(sub, &sub_pos));
            name.clearRetainingCapacity();
            try dropNumbers(gpa, &name, try readBytes(sub, &sub_pos));
            try appendUleb(gpa, &names, name.items.len);
            try names.appendSlice(gpa, name.items);
        }
        if (sub_pos != sub.len) return error.Malformed;
        try section.append(gpa, 1);
        try appendUleb(gpa, &section, names.items.len);
        try section.appendSlice(gpa, names.items);
    }
    try out.append(gpa, 0);
    try appendUleb(gpa, out, section.items.len);
    try out.appendSlice(gpa, section.items);
}

/// Appends `name` without the numbers of the `numbered` words: `__anon_123` becomes `__anon`.
fn dropNumbers(gpa: Allocator, out: *std.ArrayList(u8), name: []const u8) !void {
    var i: usize = 0;
    next: while (i < name.len) {
        const rest = name[i..];
        for (numbered) |word| {
            if (rest.len > word.len + 1 and std.mem.startsWith(u8, rest, word) and rest[word.len] == '_' and
                std.ascii.isDigit(rest[word.len + 1]))
            {
                try out.appendSlice(gpa, word);
                i += word.len + 1;
                while (i < name.len and std.ascii.isDigit(name[i])) i += 1;
                continue :next;
            }
        }
        try out.append(gpa, name[i]);
        i += 1;
    }
}

/// A length-prefixed byte string (a section's payload, a name) at `pos`.
fn readBytes(bytes: []const u8, pos: *usize) error{Malformed}![]const u8 {
    const len = try readUleb(bytes, pos);
    if (len > bytes.len - pos.*) return error.Malformed;
    defer pos.* += len;
    return bytes[pos.*..][0..len];
}

fn readUleb(bytes: []const u8, pos: *usize) error{Malformed}!usize {
    var value: usize = 0;
    var shift: u6 = 0;
    while (true) {
        if (pos.* == bytes.len or shift > 28) return error.Malformed;
        const byte = bytes[pos.*];
        pos.* += 1;
        value |= @as(usize, byte & 0x7f) << shift;
        if (byte < 0x80) return value;
        shift += 7;
    }
}

fn appendUleb(gpa: Allocator, out: *std.ArrayList(u8), value: usize) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try out.append(gpa, @as(u8, @truncate(v)) | 0x80);
    try out.append(gpa, @intCast(v));
}

test rewrite {
    const gpa = std.testing.allocator;
    // A type section, `.debug_info`, `name` (the module's name, three function names, global
    // names) and `.debug_line`.
    const names = "\x03" ++ "\x00\x12mem.eql__anon_5509" ++ "\x01\x13a__struct_12.f_3456" ++ "\x81\x01\x09plain_123";
    const module = header ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x00\x0d\x0b.debug_info\xaa" ++
        "\x00\x47\x04name" ++ "\x00\x02\x01m" ++ "\x01\x36" ++ names ++ "\x07\x04\x01\x00\x01g" ++
        "\x00\x0d\x0b.debug_line\xcc";
    const out = try rewrite(gpa, module);
    defer gpa.free(out);
    const want_names = "\x03" ++ "\x00\x0dmem.eql__anon" ++ "\x01\x10a__struct.f_3456" ++ "\x81\x01\x09plain_123";
    try std.testing.expectEqualSlices(u8, header ++ "\x01\x04\x01\x60\x00\x00" ++
        "\x00\x3f\x04name" ++ "\x00\x02\x01m" ++ "\x01\x2e" ++ want_names ++ "\x07\x04\x01\x00\x01g", out);
    try std.testing.expectError(error.NotWasm, rewrite(gpa, "\x00asm\x02\x00\x00\x00"));
    try std.testing.expectError(error.Malformed, rewrite(gpa, header ++ "\x01\x09\x01"));
}
