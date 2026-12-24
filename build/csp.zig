//! Copies a page with its Content-Security-Policy's script hashes filled in:
//!   csp <in.html> <out.html>
//! The policy is a `<meta>` in the page, whose `<inline scripts>` stands for them: a
//! 'sha256-...' for each script of the page that has no src. The browser then runs those and no
//! other inline script, whatever gets into the page. (test/node/csp.mjs checks the pages made.)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: csp <in.html> <out.html>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const page = try cwd.readFileAlloc(io, args[1], arena, .limited(16 << 20));
    const out = fill(arena, page) catch |err| {
        std.debug.print("{s}: {s}\n", .{ args[1], switch (err) {
            error.NoPlace => "its policy (a <meta http-equiv=\"Content-Security-Policy\">) must have " ++ place ++ " once",
            error.CarriageReturn => "a CR (the browser hashes the scripts without it)",
            error.OpenTag => "a <script> without its end",
            error.OutOfMemory => "out of memory",
        } });
        return 1;
    };
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out });
    return 0;
}

const place = "<inline scripts>";

/// `page` with the hashes of its inline scripts for `place`, owned by the caller.
pub fn fill(gpa: Allocator, page: []const u8) error{ NoPlace, CarriageReturn, OpenTag, OutOfMemory }![]u8 {
    if (std.mem.count(u8, page, place) != 1) return error.NoPlace;
    if (std.mem.findScalar(u8, page, '\r') != null) return error.CarriageReturn;
    var hashes: std.ArrayList(u8) = .empty;
    defer hashes.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findPos(u8, page, at, "<script")) |tag| {
        const start = (std.mem.findScalarPos(u8, page, tag, '>') orelse return error.OpenTag) + 1;
        const end = std.mem.findPos(u8, page, start, "</script>") orelse return error.OpenTag;
        at = end;
        if (std.mem.find(u8, page[tag..start], " src=") != null) continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(page[start..end], &digest, .{});
        if (hashes.items.len > 0) try hashes.append(gpa, ' ');
        try hashes.print(gpa, "'sha256-{b64}'", .{&digest});
    }
    return std.mem.replaceOwned(u8, gpa, page, place, hashes.items);
}

test fill {
    const gpa = std.testing.allocator;
    const page = "<meta content=\"script-src 'self' <inline scripts>;\"><script>a()</script><script type=\"module\" src=\"b.js\"></script>\n<script>\n</script>";
    const out = try fill(gpa, page);
    defer gpa.free(out);
    // (printf 'a()' | openssl dgst -sha256 -binary | base64)
    try std.testing.expectEqualStrings("<meta content=\"script-src 'self' 'sha256-qVpDBgj7bpq5hMAcGp3AOc79J3Y1Z4HvySTwKrWDoy4=' 'sha256-AbpHGcgLb+kRsJGnwFEktk7uzpZOCcBY74+YBdrKVGs=';\"><script>a()</script><script type=\"module\" src=\"b.js\"></script>\n<script>\n</script>", out);
    try std.testing.expectError(error.NoPlace, fill(gpa, "<script>a()</script>"));
    try std.testing.expectError(error.CarriageReturn, fill(gpa, "<inline scripts>\r\n"));
    try std.testing.expectError(error.OpenTag, fill(gpa, "<inline scripts><script>a()"));
}
