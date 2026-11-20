const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");

const usage =
    \\usage: wasm-vm --version
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &stdout_buffer);
    var stderr_buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writer(init.io, &stderr_buffer);

    const status = try run(args[1..], &stdout.interface, &stderr.interface);
    try stdout.interface.flush();
    try stderr.interface.flush();
    return status;
}

fn run(args: []const [:0]const u8, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!u8 {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--version")) {
        try stdout.print("wasm-vm {f}\n", .{build_options.version});
        return 0;
    }
    try stderr.writeAll(usage);
    return 2;
}

test run {
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [64]u8 = undefined;

    var out: Io.Writer = .fixed(&out_buffer);
    var err: Io.Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(0, try run(&.{"--version"}, &out, &err));
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("wasm-vm {f}\n", .{build_options.version}),
        out.buffered(),
    );

    out = .fixed(&out_buffer);
    err = .fixed(&err_buffer);
    try std.testing.expectEqual(2, try run(&.{"--bogus"}, &out, &err));
    try std.testing.expectEqualStrings(usage, err.buffered());

    err = .fixed(&err_buffer);
    try std.testing.expectEqual(2, try run(&.{}, &out, &err));
}
