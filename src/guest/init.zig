//! /init of the small initramfs that `wasm-vm image` builds (aarch64 Linux, static, no libc):
//! loads the kernel modules the root filesystem needs (listed in /modules/order, dependencies
//! first), mounts the root device from the kernel command line (root=, rootfstype=, rootflags=,
//! ro/rw; init= picks the program to start) and switches to it. On failure it says why and powers
//! the machine off.

const std = @import("std");
const linux = std.os.linux;

const newroot = "/newroot";

pub fn main(init: std.process.Init.Minimal) void {
    run(init.environ.block.slice.ptr) catch |err| {
        print("init: {t}\n", .{err});
        _ = linux.sync();
        // Give the console time to drain, then power off.
        sleep(1000);
        _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    };
}

fn run(envp: [*:null]const ?[*:0]const u8) !void {
    _ = linux.mkdir("/dev", 0o755);
    _ = linux.mkdir("/proc", 0o555);
    try check("mount /dev", linux.mount("devtmpfs", "/dev", "devtmpfs", linux.MS.NOSUID, @intFromPtr("mode=0755")));
    try check("mount /proc", linux.mount("proc", "/proc", "proc", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, 0));

    var cmdline_buffer: [4096]u8 = undefined;
    const cmdline = try readFile("/proc/cmdline", &cmdline_buffer);
    var root: []const u8 = "/dev/vda";
    var fstype: []const u8 = "ext4";
    var flags: []const u8 = "";
    var program: []const u8 = "/sbin/init";
    var read_only = true;
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\n");
    while (it.next()) |arg| {
        if (value(arg, "root=")) |v| root = v;
        if (value(arg, "rootfstype=")) |v| fstype = v;
        if (value(arg, "rootflags=")) |v| flags = v;
        if (value(arg, "init=")) |v| program = v;
        if (std.mem.eql(u8, arg, "rw")) read_only = false;
        if (std.mem.eql(u8, arg, "ro")) read_only = true;
    }

    try loadModules();

    // The device node appears once the driver has probed the disk.
    var root_z: [256:0]u8 = undefined;
    const root_path = try z(&root_z, root);
    var waited: u32 = 0;
    while (!exists(root_path)) : (waited += 10) {
        if (waited >= 30_000) {
            print("init: no {s} after 30 s\n", .{root});
            return error.NoRootDevice;
        }
        sleep(10);
    }

    var fstype_z: [64:0]u8 = undefined;
    var flags_z: [256:0]u8 = undefined;
    _ = linux.mkdir(newroot, 0o755);
    try check("mount the root filesystem", linux.mount(
        root_path,
        newroot,
        try z(&fstype_z, fstype),
        if (read_only) linux.MS.RDONLY else 0,
        @intFromPtr((try z(&flags_z, flags)).ptr),
    ));

    // Hand /dev over, give back the initramfs's memory, and switch.
    _ = linux.mount("/dev", newroot ++ "/dev", null, linux.MS.MOVE, 0);
    _ = linux.umount("/proc");
    _ = linux.unlink("/init");
    try check("chdir", linux.chdir(newroot));
    try check("move the root", linux.mount(".", "/", null, linux.MS.MOVE, 0));
    try check("chroot", linux.chroot("."));
    try check("chdir", linux.chdir("/"));

    var program_z: [256:0]u8 = undefined;
    const path = try z(&program_z, program);
    const argv = [_:null]?[*:0]const u8{path.ptr};
    const rc = linux.execve(path, &argv, envp);
    print("init: cannot run {s}\n", .{program});
    return checkError(rc);
}

/// Loads /modules/<name> for each name in /modules/order, then deletes them.
fn loadModules() !void {
    var order_buffer: [4096]u8 = undefined;
    const order = readFile("/modules/order", &order_buffer) catch |err| switch (err) {
        error.NotFound => return,
        else => return err,
    };
    var it = std.mem.tokenizeScalar(u8, order, '\n');
    while (it.next()) |name| {
        var path_z: [256:0]u8 = undefined;
        const path = try z(&path_z, try std.fmt.bufPrint(&path_z, "/modules/{s}", .{name}));
        const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) {
            print("init: cannot open {s}\n", .{path});
            return error.ModuleMissing;
        }
        const rc = linux.syscall3(.finit_module, fd, @intFromPtr(""), 0);
        _ = linux.close(@intCast(fd));
        switch (linux.errno(rc)) {
            .SUCCESS, .EXIST => {},
            else => |e| {
                print("init: loading {s}: {t}\n", .{ name, e });
                return error.ModuleLoadFailed;
            },
        }
        _ = linux.unlink(path);
    }
}

fn value(arg: []const u8, comptime key: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, arg, key)) arg[key.len..] else null;
}

/// `s` as a NUL-terminated string in `buffer` (which may already hold it).
fn z(buffer: [:0]u8, s: []const u8) ![:0]const u8 {
    if (s.len >= buffer.len) return error.NameTooLong;
    std.mem.copyForwards(u8, buffer[0..s.len], s);
    buffer[s.len] = 0;
    return buffer[0..s.len :0];
}

fn exists(path: [*:0]const u8) bool {
    return linux.errno(linux.faccessat(linux.AT.FDCWD, path, linux.F_OK, 0)) == .SUCCESS;
}

fn readFile(path: [*:0]const u8, buffer: []u8) ![]u8 {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    switch (linux.errno(fd)) {
        .SUCCESS => {},
        .NOENT => return error.NotFound,
        else => return error.OpenFailed,
    }
    defer _ = linux.close(@intCast(fd));
    var n: usize = 0;
    while (n < buffer.len) {
        const got = linux.read(@intCast(fd), buffer[n..].ptr, buffer.len - n);
        if (linux.errno(got) != .SUCCESS) return error.ReadFailed;
        if (got == 0) break;
        n += got;
    }
    return buffer[0..n];
}

fn check(what: []const u8, rc: usize) !void {
    checkError(rc) catch |err| {
        print("init: {s}: {t}\n", .{ what, linux.errno(rc) });
        return err;
    };
}

fn checkError(rc: usize) error{SyscallFailed}!void {
    if (linux.errno(rc) != .SUCCESS) return error.SyscallFailed;
}

fn sleep(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    _ = linux.write(2, s.ptr, s.len);
}
