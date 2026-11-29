const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const serve = @import("serve.zig");
const image = @import("image.zig");

const usage =
    \\usage: wasm-vm --version
    \\       wasm-vm serve [--root <dir>] [--addr <ip>] [--port <port>] [--bare <file.elf>]
    \\                     [--kernel <file>] [--initrd <file>] [--image <dir>]
    \\       wasm-vm image --rootfs <dir|disk image> --kernel <file> --out <dir> [...]
    \\       wasm-vm image --oci <ref> --kernel <file> --modules <dir> --out <dir> [...]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var stderr_buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &stderr_buffer);

    const status: u8 = switch (try parse(args[1..], &stdout.interface, &stderr.interface)) {
        .exit => |status| status,
        .serve => |options| status: {
            try stderr.interface.flush();
            serve.run(init.io, options) catch |err| {
                try stderr.interface.print("wasm-vm serve: {t}\n", .{err});
                break :status 1;
            };
            break :status 0;
        },
        .image => |parsed| status: {
            var options = parsed;
            try options.fromEnvironment(init.arena.allocator(), init.environ_map);
            image.run(init.gpa, init.io, options, &stderr.interface) catch |err| {
                try stderr.interface.print("wasm-vm image: {t}\n", .{err});
                break :status 1;
            };
            break :status 0;
        },
    };
    try stdout.interface.flush();
    try stderr.interface.flush();
    return status;
}

const Command = union(enum) {
    /// Done: exit with this status.
    exit: u8,
    serve: serve.Options,
    image: image.Options,
};

fn parse(args: []const [:0]const u8, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!Command {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--version")) {
        try stdout.print("wasm-vm {f}\n", .{build_options.version});
        return .{ .exit = 0 };
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "serve")) {
        if (serve.parseArgs(args[1..])) |options| return .{ .serve = options } else |_| {
            try stderr.writeAll(serve.usage);
            return .{ .exit = 2 };
        }
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "image")) {
        if (image.parseArgs(args[1..])) |options| return .{ .image = options } else |_| {
            try stderr.writeAll(image.usage);
            return .{ .exit = 2 };
        }
    }
    try stderr.writeAll(usage);
    return .{ .exit = 2 };
}

test {
    _ = serve;
    _ = image;
}

test parse {
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;

    var out: Io.Writer = .fixed(&out_buffer);
    var err: Io.Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 0 }, try parse(&.{"--version"}, &out, &err));
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("wasm-vm {f}\n", .{build_options.version}),
        out.buffered(),
    );

    out = .fixed(&out_buffer);
    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(&.{"--bogus"}, &out, &err));
    try std.testing.expectEqualStrings(usage, err.buffered());

    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(&.{}, &out, &err));

    err = .fixed(&err_buffer);
    const command = try parse(&.{ "serve", "--bare", "hello.elf" }, &out, &err);
    try std.testing.expectEqualStrings("hello.elf", command.serve.bare.?);
    try std.testing.expectEqual(8080, command.serve.port);

    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(&.{ "serve", "--port", "x" }, &out, &err));
    try std.testing.expectEqualStrings(serve.usage, err.buffered());
}
