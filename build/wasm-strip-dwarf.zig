//! Copies a wasm module without its DWARF: the custom sections named `.debug_*`.
//!   wasm-strip-dwarf <in.wasm> <out.wasm>
//! The engines keep everything else (code, data, the `name` section for function names in the
//! browser's stack traces). DWARF is most of an engine's size, and it has the absolute paths of
//! the source files: without it, the same commit gives the same engine in any checkout.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: wasm-strip-dwarf <in.wasm> <out.wasm>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const module = try cwd.readFileAlloc(io, args[1], arena, .limited(1 << 30));
    const out = try arena.alloc(u8, module.len);
    const len = strip(module, out) catch |err| {
        std.debug.print("{s}: {t}\n", .{ args[1], err });
        return 1;
    };
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out[0..len] });
    return 0;
}

const header = "\x00asm\x01\x00\x00\x00";

/// Writes `module` without its `.debug_*` custom sections to `out` (at least as long as `module`)
/// and returns the length written.
pub fn strip(module: []const u8, out: []u8) error{ NotWasm, Malformed }!usize {
    if (!std.mem.startsWith(u8, module, header)) return error.NotWasm;
    @memcpy(out[0..header.len], header);
    var len: usize = header.len;
    var pos: usize = header.len;
    while (pos < module.len) {
        const start = pos;
        const id = module[pos];
        pos += 1;
        const size = try readUleb(module, &pos);
        if (size > module.len - pos) return error.Malformed;
        const payload = module[pos..][0..size];
        pos += size;
        if (id == 0) {
            var name_pos: usize = 0;
            const name_len = try readUleb(payload, &name_pos);
            if (name_len > payload.len - name_pos) return error.Malformed;
            if (std.mem.startsWith(u8, payload[name_pos..][0..name_len], ".debug_")) continue;
        }
        @memcpy(out[len..][0 .. pos - start], module[start..pos]);
        len += pos - start;
    }
    return len;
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

test strip {
    // A type section, a `.debug_info`, a `name` and a `.debug_line` custom section.
    const module = header ++
        "\x01\x04\x01\x60\x00\x00" ++
        "\x00\x0d\x0b.debug_info\xaa" ++
        "\x00\x06\x04name\xbb" ++
        "\x00\x0d\x0b.debug_line\xcc";
    var out: [module.len]u8 = undefined;
    const len = try strip(module, &out);
    try std.testing.expectEqualSlices(u8, header ++ "\x01\x04\x01\x60\x00\x00" ++ "\x00\x06\x04name\xbb", out[0..len]);
    try std.testing.expectError(error.NotWasm, strip("\x00asm\x02\x00\x00\x00", &out));
    try std.testing.expectError(error.Malformed, strip(header ++ "\x01\x09\x01", &out));
}
