const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");
const serve = @import("serve.zig");
const image = @import("image.zig");
const wisp = @import("wisp.zig");
const cors_proxy = @import("cors_proxy.zig");

const usage =
    \\usage: wasm-vm --version
    \\       wasm-vm serve [--root <dir>] [--addr <ip>] [--port <port>] [--bare <file.elf>]
    \\                     [--kernel <file>] [--initrd <file>] [--image <dir>]
    \\       wasm-vm image --rootfs <dir|disk image> --kernel <file> --out <dir> [...]
    \\       wasm-vm image --oci <ref> --kernel <file> --modules <dir> --out <dir> [...]
    \\       wasm-vm wisp --token-file <file> | --token-env <name> [--addr <ip>] [--port <port>] [...]
    \\       wasm-vm cors-proxy [--registry] [--addr <ip>] [--port <port>] [--token-file <file>] [--allow <host>] [...]
    \\
;

pub const std_options: std.Options = .{
    // Every thread carries its signal stack in thread-local storage, which is zeroed when the
    // thread starts. The default (256 KiB) made each of the `wisp` server's pool threads cost
    // 256 KiB of memory; 64 KiB is still plenty for a crash's stack trace in a release build.
    .signal_stack_size = 64 << 10,
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var stderr_buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &stderr_buffer);

    const status: u8 = switch (try parse(init.arena.allocator(), args[1..], &stdout.interface, &stderr.interface)) {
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
        .wisp => |options| status: {
            try stderr.interface.flush();
            wisp.run(init.gpa, init.io, options, init.environ_map) catch |err| {
                try stderr.interface.print("wasm-vm wisp: {t}\n", .{err});
                break :status 1;
            };
            break :status 0;
        },
        .cors_proxy => |options| status: {
            try stderr.interface.flush();
            cors_proxy.run(init.gpa, init.io, options, init.environ_map) catch |err| {
                try stderr.interface.print("wasm-vm cors-proxy: {t}\n", .{err});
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
    wisp: wisp.Options,
    cors_proxy: cors_proxy.Options,
};

fn parse(arena: std.mem.Allocator, args: []const [:0]const u8, stdout: *Io.Writer, stderr: *Io.Writer) error{ WriteFailed, OutOfMemory }!Command {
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
    if (args.len >= 1 and std.mem.eql(u8, args[0], "wisp")) {
        if (wisp.parseArgs(arena, args[1..])) |options| return .{ .wisp = options } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try stderr.writeAll(wisp.usage);
            return .{ .exit = 2 };
        }
    }
    if (args.len >= 1 and std.mem.eql(u8, args[0], "cors-proxy")) {
        if (cors_proxy.parseArgs(arena, args[1..])) |options| return .{ .cors_proxy = options } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try stderr.writeAll(cors_proxy.usage);
            return .{ .exit = 2 };
        }
    }
    try stderr.writeAll(usage);
    return .{ .exit = 2 };
}

test {
    _ = serve;
    _ = image;
    _ = wisp;
    _ = cors_proxy;
}

test parse {
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;

    var out: Io.Writer = .fixed(&out_buffer);
    var err: Io.Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 0 }, try parse(std.testing.allocator, &.{"--version"}, &out, &err));
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("wasm-vm {f}\n", .{build_options.version}),
        out.buffered(),
    );

    out = .fixed(&out_buffer);
    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(std.testing.allocator, &.{"--bogus"}, &out, &err));
    try std.testing.expectEqualStrings(usage, err.buffered());

    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(std.testing.allocator, &.{}, &out, &err));

    err = .fixed(&err_buffer);
    const command = try parse(std.testing.allocator, &.{ "serve", "--bare", "hello.elf" }, &out, &err);
    try std.testing.expectEqualStrings("hello.elf", command.serve.bare.?);
    try std.testing.expectEqual(8080, command.serve.port);

    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(std.testing.allocator, &.{ "serve", "--port", "x" }, &out, &err));
    try std.testing.expectEqualStrings(serve.usage, err.buffered());

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(arena_state.allocator(), &.{"wisp"}, &out, &err));
    try std.testing.expectEqualStrings(wisp.usage, err.buffered());
    const wisp_command = try parse(arena_state.allocator(), &.{ "wisp", "--insecure-no-token", "--port", "9000" }, &out, &err);
    try std.testing.expect(wisp_command.wisp.insecure_no_token);
    try std.testing.expectEqual(9000, wisp_command.wisp.port);
    const proxy_command = try parse(arena_state.allocator(), &.{ "cors-proxy", "--port", "9001" }, &out, &err);
    try std.testing.expectEqual(9001, proxy_command.cors_proxy.port);
    err = .fixed(&err_buffer);
    try std.testing.expectEqual(Command{ .exit = 2 }, try parse(arena_state.allocator(), &.{ "cors-proxy", "--bogus" }, &out, &err));
    try std.testing.expectEqualStrings(cors_proxy.usage, err.buffered());
}
