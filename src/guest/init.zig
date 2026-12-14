//! /init of the small initramfs that `wasm-vm image` builds (aarch64 Linux, static, no libc):
//! loads the kernel modules the root filesystem needs (listed in /modules/order, dependencies
//! first), mounts the root device from the kernel command line (root=, rootfstype=, rootflags=,
//! ro/rw; init= picks the program to start) and switches to it. On failure it says why and powers
//! the machine off.
//!
//! Images built from OCI images have no init system: their initramfs has /container/ (what the
//! image runs, see `Container`), and this init then stays PID 1 on the new root. It mounts /proc,
//! /sys, /dev/pts, /dev/shm and /tmp, sets the hostname, starts the command in a new session with
//! the console as its controlling terminal (user, groups, directory and environment as the image
//! says), reaps orphans, and powers the machine off when the command exits. Arguments after
//! `--` on the kernel command line replace the image's Cmd (as `docker run <image> <args>` does);
//! an explicit init= boots that program instead.
//!
//! The page's fetch network (#net=fetch) appends /wasm-vm/ca.pem to the initramfs: its CA, which
//! this init adds to the new root's CA bundle (between marker lines; nothing is written if it's
//! there already), so TLS clients trust the certificates the page makes. The bundle is the one of
//! the root's layout (`trust_stores`, as in src/cli/fetch-ca.sh): Debian, Ubuntu and Alpine's
//! /etc/ssl/certs/ca-certificates.crt, and the CA in /usr/local/share/ca-certificates (if the root
//! has it) too, so that update-ca-certificates keeps it; Fedora's, openSUSE's and Arch's extracted
//! bundles (until their update-ca-trust rewrites them; fetch-ca.sh, run at boot, adds the CA to
//! their anchors). An older CA (of another browser profile) is replaced, and a boot without the
//! CA (another network, or none) takes it out. A read-only root is left alone.

const std = @import("std");
const linux = std.os.linux;

const newroot = "/newroot";

pub fn main(init: std.process.Init.Minimal) void {
    run(init.environ.block.slice.ptr, init.args.vector) catch |err| {
        print("init: {t}\n", .{err});
        powerOff();
    };
}

fn powerOff() noreturn {
    _ = linux.sync();
    // Give the console time to drain, then power off.
    sleep(1000);
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) sleep(1000);
}

fn run(envp: [*:null]const ?[*:0]const u8, args: []const [*:0]const u8) !void {
    _ = linux.mkdir("/dev", 0o755);
    _ = linux.mkdir("/proc", 0o555);
    try check("mount /dev", linux.mount("devtmpfs", "/dev", "devtmpfs", linux.MS.NOSUID, @intFromPtr("mode=0755")));
    try check("mount /proc", linux.mount("proc", "/proc", "proc", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, 0));

    var cmdline_buffer: [4096]u8 = undefined;
    const cmdline = try readFile("/proc/cmdline", &cmdline_buffer);
    var root: []const u8 = "/dev/vda";
    var fstype: []const u8 = "ext4";
    var flags: []const u8 = "";
    var program: ?[]const u8 = null;
    var console: []const u8 = "console";
    var read_only = true;
    var it = std.mem.tokenizeAny(u8, cmdline, " \t\n");
    while (it.next()) |arg| {
        if (value(arg, "root=")) |v| root = v;
        if (value(arg, "rootfstype=")) |v| fstype = v;
        if (value(arg, "rootflags=")) |v| flags = v;
        if (value(arg, "init=")) |v| program = v;
        if (value(arg, "console=")) |v| console = v[0 .. std.mem.indexOfScalar(u8, v, ',') orelse v.len];
        if (std.mem.eql(u8, arg, "rw")) read_only = false;
        if (std.mem.eql(u8, arg, "ro")) read_only = true;
    }

    try loadModules();
    // What an OCI image runs, unless init= says otherwise.
    const run_container = program == null and try container.load();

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

    syncCa(read_only);

    // Hand /dev over, give back the initramfs's memory, and switch.
    _ = linux.mount("/dev", newroot ++ "/dev", null, linux.MS.MOVE, 0);
    _ = linux.umount("/proc");
    _ = linux.unlink("/init");
    try check("chdir", linux.chdir(newroot));
    try check("move the root", linux.mount(".", "/", null, linux.MS.MOVE, 0));
    try check("chroot", linux.chroot("."));
    try check("chdir", linux.chdir("/"));

    if (run_container) container.run(console, args[@min(args.len, 1)..]);

    var program_z: [256:0]u8 = undefined;
    const path = try z(&program_z, program orelse "/sbin/init");
    const argv = [_:null]?[*:0]const u8{path.ptr};
    const rc = linux.execve(path, &argv, envp);
    print("init: cannot run {s}\n", .{path});
    return checkError(rc);
}

const ca_begin = "# wasm-vm fetch network CA (added at boot by the image's /init)\n";
const ca_end = "# end of the wasm-vm fetch network CA\n";
var bundle_in: [4 << 20]u8 = undefined;
var bundle_out: [4 << 20]u8 = undefined;

/// A distribution's CA trust store, under /newroot.
const TrustStore = struct {
    /// The bundle TLS clients read: the file itself (other names link to it; /init never writes
    /// through a link, which would replace the link with a file of its own).
    bundle: [:0]const u8,
    /// The directory of local CAs that the distribution's tool (update-ca-certificates,
    /// update-ca-trust) puts into the bundles it writes.
    anchors: [:0]const u8,
    /// The CA's file there.
    anchor: [:0]const u8,
    /// Whether /init writes `anchor` (else fetch-ca.sh does, and runs the tool that rebuilds all
    /// of the store's formats; /init only reads it to find the CA of the last boot).
    writes_anchor: bool,

    fn of(comptime bundle: []const u8, comptime anchors: []const u8, comptime name: []const u8, writes_anchor: bool) TrustStore {
        return .{
            .bundle = newroot ++ bundle,
            .anchors = newroot ++ anchors,
            .anchor = newroot ++ anchors ++ "/" ++ name,
            .writes_anchor = writes_anchor,
        };
    }
};

/// The layouts fetch-ca.sh knows, in its order: the first whose anchor directory the root has,
/// else the last (Debian, Ubuntu, Alpine).
const trust_stores = [_]TrustStore{
    // Fedora, RHEL, CentOS: /etc/ssl/certs/ca-certificates.crt and /etc/pki/tls/certs/ca-bundle.crt
    // (where there is one) link to the bundle.
    .of("/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/pki/ca-trust/source/anchors", "wasm-vm-fetch-ca.pem", false),
    // openSUSE: /etc/ssl/ca-bundle.pem links to it.
    .of("/var/lib/ca-certificates/ca-bundle.pem", "/etc/pki/trust/anchors", "wasm-vm-fetch-ca.pem", false),
    // Arch: /etc/ssl/certs/ca-certificates.crt links to it.
    .of("/etc/ca-certificates/extracted/tls-ca-bundle.pem", "/etc/ca-certificates/trust-source/anchors", "wasm-vm-fetch-ca.pem", false),
    // Debian, Ubuntu, Alpine: the CA in /usr/local/share/ca-certificates too, so that
    // update-ca-certificates keeps it in the bundle it writes.
    .of("/etc/ssl/certs/ca-certificates.crt", "/usr/local/share/ca-certificates", "wasm-vm-fetch-ca.crt", true),
};

/// Makes the new root trust the fetch network's CA for this boot only: with /wasm-vm/ca.pem (the
/// page appends it under #net=fetch) the CA goes into the CA bundle of the root's layout (and
/// into /usr/local/share/ca-certificates on Debian and Alpine), and an older CA (of another
/// browser profile) out; without it (another network, or none) the CA is taken out. Failures are
/// reported, not fatal.
fn syncCa(read_only: bool) void {
    var pem_buffer: [16 << 10]u8 = undefined;
    const pem: ?[]const u8 = readFile("/wasm-vm/ca.pem", &pem_buffer) catch null;
    if (read_only) {
        if (pem != null) print("init: the root is read-only: the fetch network's CA isn't added to its CA bundle\n", .{});
        return;
    }
    inline for (trust_stores[0 .. trust_stores.len - 1]) |store| {
        if (exists(store.anchors)) return syncStore(store, pem);
    }
    syncStore(trust_stores[trust_stores.len - 1], pem);
}

fn syncStore(comptime store: TrustStore, pem: ?[]const u8) void {
    const shown = store.bundle[newroot.len..];
    var old_buffer: [16 << 10]u8 = undefined;
    const old: ?[]const u8 = readFile(store.anchor, &old_buffer) catch null;
    var link: [1]u8 = undefined;
    if (linux.errno(linux.readlink(store.bundle, &link, link.len)) == .SUCCESS) {
        if (pem != null) print("init: {s} is a link: the fetch network's CA isn't added\n", .{shown});
        return;
    }
    const bundle: ?[]const u8 = readFile(store.bundle, &bundle_in) catch |err| switch (err) {
        error.NotFound => if (store.writes_anchor and exists(newroot ++ "/etc/ssl/certs")) "" else blk: {
            if (pem != null) print("init: no {s}: the fetch network's CA isn't added\n", .{shown});
            break :blk null;
        },
        else => blk: {
            print("init: reading the CA bundle: {t}\n", .{err});
            break :blk null;
        },
    };
    if (bundle) |b| if (syncBundle(b, pem, old, &bundle_out)) |merged| {
        if (writeFile(store.bundle, merged.bytes)) {
            if (merged.added) {
                print("init: added the fetch network's CA to {s}\n", .{shown});
            } else if (pem == null) {
                print("init: not on the fetch network: took its CA out of {s}\n", .{shown});
            }
        } else print("init: writing the CA bundle failed\n", .{});
    };
    if (!store.writes_anchor) return;
    if (pem) |p| {
        const same = if (old) |o| std.mem.eql(u8, o, p) else false;
        if (!same and exists(store.anchors) and !writeFile(store.anchor, p)) print("init: writing {s} failed\n", .{store.anchor[newroot.len..]});
    } else if (old != null) _ = linux.unlink(store.anchor);
}

const Synced = struct { bytes: []u8, added: bool };

/// `bundle` in step with this boot's CA `pem` (null: none) and the CA of the last boot that had
/// one, `old` (/usr/local/share/ca-certificates' copy, null if none), in `out`: the marked block
/// and `old` (if it isn't `pem`) taken out, and `pem` added between the markers at the end
/// unless the bundle has it already (update-ca-certificates put it in from the local copy).
/// Null if that's `bundle` as it is, or if it doesn't fit.
fn syncBundle(bundle: []const u8, pem: ?[]const u8, old: ?[]const u8, out: []u8) ?Synced {
    const stale: ?[]const u8 = if (old) |o| if (o.len == 0 or (pem != null and std.mem.eql(u8, o, pem.?))) null else o else null;
    var n: usize = 0;
    var i: usize = 0;
    // Line by line: the block and the certificates start at the start of a line.
    while (i < bundle.len) {
        const rest = bundle[i..];
        if (std.mem.startsWith(u8, rest, ca_begin)) {
            i = if (std.mem.indexOfPos(u8, bundle, i, ca_end)) |e| e + ca_end.len else bundle.len;
            continue;
        }
        if (stale) |o| if (std.mem.startsWith(u8, rest, o)) {
            i += o.len;
            continue;
        };
        const line = rest[0..if (std.mem.indexOfScalar(u8, rest, '\n')) |e| e + 1 else rest.len];
        if (line.len > out.len - n) return null;
        @memcpy(out[n..][0..line.len], line);
        n += line.len;
        i += line.len;
    }
    var added = false;
    if (pem) |p| if (std.mem.indexOf(u8, out[0..n], p) == null) {
        const nl: []const u8 = if (n > 0 and out[n - 1] != '\n') "\n" else "";
        const pem_nl: []const u8 = if (p.len > 0 and p[p.len - 1] != '\n') "\n" else "";
        if (nl.len + ca_begin.len + p.len + pem_nl.len + ca_end.len > out.len - n) return null;
        for ([_][]const u8{ nl, ca_begin, p, pem_nl, ca_end }) |part| {
            @memcpy(out[n..][0..part.len], part);
            n += part.len;
        }
        added = true;
    };
    if (std.mem.eql(u8, out[0..n], bundle)) return null;
    return .{ .bytes = out[0..n], .added = added };
}

test "the CA goes into the bundle once, replaces an older one, and goes when there's none" {
    var out: [512]u8 = undefined;
    const S = struct {
        fn f(bundle: []const u8, pem: ?[]const u8, old: ?[]const u8, o: []u8) ?[]const u8 {
            return if (syncBundle(bundle, pem, old, o)) |r| r.bytes else null;
        }
    };
    const sync = S.f;
    const a = sync("CERT1\nCERT2", "PEM-A\n", null, &out).?;
    try std.testing.expectEqualStrings("CERT1\nCERT2\n" ++ ca_begin ++ "PEM-A\n" ++ ca_end, a);
    var copy: [512]u8 = undefined;
    @memcpy(copy[0..a.len], a);
    try std.testing.expect(syncBundle("CERT1\n", "PEM-A\n", null, &out).?.added);
    const marked = copy[0..a.len];
    try std.testing.expectEqual(null, sync(marked, "PEM-A\n", "PEM-A\n", &out));
    try std.testing.expectEqual(null, sync(marked, "PEM-A\n", null, &out));
    // Another browser profile: its CA replaces the old one.
    try std.testing.expectEqualStrings("CERT1\nCERT2\n" ++ ca_begin ++ "PEM-B\n" ++ ca_end, sync(marked, "PEM-B", "PEM-A\n", &out).?);
    try std.testing.expectEqualStrings(ca_begin ++ "P\n" ++ ca_end, sync("", "P\n", null, &out).?);
    // Certificates added after ours stay.
    try std.testing.expectEqualStrings("X\nY\n" ++ ca_begin ++ "Q\n" ++ ca_end, sync("X\n" ++ ca_begin ++ "P\n" ++ ca_end ++ "Y\n", "Q\n", "P\n", &out).?);
    // update-ca-certificates put the CA in from /usr/local/share/ca-certificates: it stays once,
    // unmarked; another profile's CA replaces it.
    try std.testing.expectEqual(null, sync("X\nPEM-A\nY\n", "PEM-A\n", "PEM-A\n", &out));
    try std.testing.expectEqualStrings("X\nPEM-A\n", sync("X\nPEM-A\n" ++ ca_begin ++ "PEM-A\n" ++ ca_end, "PEM-A\n", "PEM-A\n", &out).?);
    try std.testing.expectEqualStrings("X\nY\n" ++ ca_begin ++ "PEM-B\n" ++ ca_end, sync("X\nPEM-A\nY\n", "PEM-B\n", "PEM-A\n", &out).?);
    // Not on the fetch network: the CA goes, marked or not.
    try std.testing.expectEqualStrings("X\nY\n", sync("X\n" ++ ca_begin ++ "P\n" ++ ca_end ++ "Y\n", null, null, &out).?);
    try std.testing.expectEqualStrings("X\nY\n", sync("X\nPEM-A\nY\n", null, "PEM-A\n", &out).?);
    try std.testing.expectEqual(null, sync("X\nY\n", null, null, &out));
    try std.testing.expectEqual(null, sync("X\nY\n", null, "PEM-A\n", &out));
    try std.testing.expectEqual(null, sync("x" ** 600, "P", null, &out));
}

/// Writes `data` to `path` through a temporary file next to it (renamed over it).
fn writeFile(comptime path: [:0]const u8, data: []const u8) bool {
    const tmp = path ++ ".wasm-vm";
    const fd = linux.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(fd) != .SUCCESS) return false;
    var n: usize = 0;
    while (n < data.len) {
        const wrote = linux.write(@intCast(fd), data[n..].ptr, data.len - n);
        if (linux.errno(wrote) != .SUCCESS or wrote == 0) break;
        n += wrote;
    }
    _ = linux.fsync(@intCast(fd));
    _ = linux.close(@intCast(fd));
    if (n != data.len or linux.errno(linux.rename(tmp, path)) != .SUCCESS) {
        _ = linux.unlink(tmp);
        return false;
    }
    return true;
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

/// What an OCI image runs: /container/{entrypoint,cmd,env} (strings, each NUL-terminated),
/// /container/cwd, /container/hostname and /container/ids ("uid gid [supplementary gids...]").
const container = struct {
    var buffer: [256 << 10]u8 = undefined;
    var used: usize = 0;
    var entrypoint: []const [*:0]const u8 = &.{};
    var cmd: []const [*:0]const u8 = &.{};
    var env: []const [*:0]const u8 = &.{};
    var cwd: [:0]const u8 = "/";
    var hostname: []const u8 = "";
    var uid: u32 = 0;
    var gid: u32 = 0;
    var groups: [64]u32 = undefined;
    var n_groups: usize = 0;
    var lists: [3][1024]?[*:0]const u8 = undefined;
    var argv: [2048:null]?[*:0]const u8 = undefined;
    var envp: [1024:null]?[*:0]const u8 = undefined;

    /// Reads /container/ from the initramfs (false: there is none).
    fn load() !bool {
        const ids = take("/container/ids") catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        var it = std.mem.tokenizeAny(u8, ids, " \n");
        uid = try std.fmt.parseInt(u32, it.next() orelse return error.BadContainer, 10);
        gid = try std.fmt.parseInt(u32, it.next() orelse return error.BadContainer, 10);
        while (it.next()) |g| {
            if (n_groups == groups.len) break;
            groups[n_groups] = try std.fmt.parseInt(u32, g, 10);
            n_groups += 1;
        }
        entrypoint = try strings(try take("/container/entrypoint"), &lists[0]);
        cmd = try strings(try take("/container/cmd"), &lists[1]);
        env = try strings(try take("/container/env"), &lists[2]);
        const dir = try take("/container/cwd");
        used += 1; // its NUL
        if (used > buffer.len) return error.ContainerTooBig;
        buffer[used - 1] = 0;
        cwd = buffer[used - 1 - dir.len .. used - 1 :0];
        hostname = std.mem.trim(u8, try take("/container/hostname"), "\n");
        return true;
    }

    /// The next file, in `buffer`.
    fn take(path: [*:0]const u8) ![]u8 {
        const bytes = try readFile(path, buffer[used..]);
        if (used + bytes.len == buffer.len) return error.ContainerTooBig;
        used += bytes.len;
        return bytes;
    }

    fn strings(bytes: []u8, out: []?[*:0]const u8) ![]const [*:0]const u8 {
        var n: usize = 0;
        var start: usize = 0;
        for (bytes, 0..) |c, i| {
            if (c != 0) continue;
            if (n == out.len) return error.ContainerTooBig;
            out[n] = bytes[start..i :0];
            n += 1;
            start = i + 1;
        }
        return @ptrCast(out[0..n]);
    }

    /// Runs the command on the root that is now `/` and powers off when it exits.
    fn run(console: []const u8, args: []const [*:0]const u8) noreturn {
        setUp();
        var n: usize = 0;
        for (entrypoint) |a| append(&argv, &n, a);
        for (if (args.len > 0) args else cmd) |a| append(&argv, &n, a);
        argv[n] = null;
        if (n == 0) {
            print("init: nothing to run\n", .{});
            powerOff();
        }
        n = 0;
        for (env) |e| append(&envp, &n, e);
        envp[n] = null;

        var tty_z: [64:0]u8 = undefined;
        const tty = std.fmt.bufPrintZ(&tty_z, "/dev/{s}", .{console}) catch "/dev/console";
        const pid = linux.fork();
        switch (linux.errno(pid)) {
            .SUCCESS => {},
            else => |e| {
                print("init: fork: {t}\n", .{e});
                powerOff();
            },
        }
        if (pid == 0) child(tty);

        // Reap everything; stop when the command has exited.
        var status: u32 = 0;
        while (true) {
            const got = linux.wait4(-1, &status, 0, null);
            if (linux.errno(got) == .INTR) continue;
            if (linux.errno(got) != .SUCCESS) break;
            if (got == pid) break;
        }
        if (linux.W.IFEXITED(status)) {
            print("init: {s} exited with status {d}, powering off\n", .{ std.mem.span(argv[0].?), linux.W.EXITSTATUS(status) });
        } else {
            print("init: {s} was killed by signal {d}, powering off\n", .{ std.mem.span(argv[0].?), @intFromEnum(linux.W.TERMSIG(status)) });
        }
        // What is left gets SIGTERM, then two seconds, then SIGKILL.
        _ = linux.kill(-1, .TERM);
        var waited: u32 = 0;
        while (waited < 2000) : (waited += 50) {
            const got = linux.wait4(-1, &status, linux.W.NOHANG, null);
            if (linux.errno(got) == .CHILD) break;
            if (got == 0) sleep(50);
        }
        _ = linux.kill(-1, .KILL);
        while (linux.errno(linux.wait4(-1, &status, 0, null)) == .SUCCESS) {}
        powerOff();
    }

    fn append(list: anytype, n: *usize, s: [*:0]const u8) void {
        if (n.* < list.len) {
            list[n.*] = s;
            n.* += 1;
        }
    }

    /// The mounts and names a container expects. Failures are reported, not fatal.
    fn setUp() void {
        const MS = linux.MS;
        _ = linux.mkdir("/proc", 0o555);
        _ = linux.mkdir("/sys", 0o555);
        _ = linux.mkdir("/tmp", 0o1777);
        _ = linux.mkdir("/dev/pts", 0o755);
        _ = linux.mkdir("/dev/shm", 0o1777);
        mount("proc", "/proc", "proc", MS.NOSUID | MS.NODEV | MS.NOEXEC, "");
        mount("sysfs", "/sys", "sysfs", MS.NOSUID | MS.NODEV | MS.NOEXEC, "");
        mount("devpts", "/dev/pts", "devpts", MS.NOSUID | MS.NOEXEC, "gid=5,mode=620,ptmxmode=666");
        mount("tmpfs", "/dev/shm", "tmpfs", MS.NOSUID | MS.NODEV, "mode=1777");
        mount("tmpfs", "/tmp", "tmpfs", MS.NOSUID | MS.NODEV, "mode=1777");
        for ([_][2][*:0]const u8{
            .{ "/proc/self/fd", "/dev/fd" },
            .{ "/proc/self/fd/0", "/dev/stdin" },
            .{ "/proc/self/fd/1", "/dev/stdout" },
            .{ "/proc/self/fd/2", "/dev/stderr" },
        }) |link| _ = linux.symlink(link[0], link[1]);
        if (hostname.len > 0) _ = linux.syscall2(.sethostname, @intFromPtr(hostname.ptr), hostname.len);
    }

    fn mount(source: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u32, data: [*:0]const u8) void {
        const rc = linux.mount(source, target, fstype, flags, @intFromPtr(data));
        if (linux.errno(rc) != .SUCCESS) print("init: mount {s}: {t}\n", .{ target, linux.errno(rc) });
    }

    /// The command's process: a session on the console, its ids and directory, then exec.
    fn child(tty: [*:0]const u8) noreturn {
        _ = linux.setsid();
        const fd = linux.open(tty, .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(fd) == .SUCCESS) {
            const f: i32 = @intCast(fd);
            _ = linux.ioctl(f, linux.T.IOCSCTTY, 0);
            // The page's terminal is 80x24.
            var size: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
            _ = linux.ioctl(f, linux.T.IOCSWINSZ, @intFromPtr(&size));
            for (0..3) |i| _ = linux.dup2(f, @intCast(i));
            if (f > 2) _ = linux.close(f);
        } else print("init: open {s}: {t}\n", .{ tty, linux.errno(fd) });
        if (failed("setgroups", linux.setgroups(n_groups, &groups)) or
            failed("setgid", linux.setgid(gid)) or failed("setuid", linux.setuid(uid))) linux.exit(126);
        if (failed("chdir", linux.chdir(cwd))) linux.exit(126);
        const name = std.mem.span(argv[0].?);
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            const rc = linux.execve(argv[0].?, &argv, &envp);
            print("init: cannot run {s}: {t}\n", .{ name, linux.errno(rc) });
            linux.exit(if (linux.errno(rc) == .NOENT) 127 else 126);
        }
        // Look the command up in the PATH of its environment.
        var path: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
        for (env) |e| {
            const s = std.mem.span(e);
            if (std.mem.startsWith(u8, s, "PATH=")) path = s[5..];
        }
        var err: linux.E = .NOENT;
        var it = std.mem.tokenizeScalar(u8, path, ':');
        while (it.next()) |dir| {
            var full_z: [4096:0]u8 = undefined;
            const full = std.fmt.bufPrintZ(&full_z, "{s}/{s}", .{ dir, name }) catch continue;
            const rc = linux.execve(full, &argv, &envp);
            switch (linux.errno(rc)) {
                .NOENT, .NOTDIR => {},
                else => |e| err = e,
            }
        }
        print("init: cannot run {s}: {t}\n", .{ name, err });
        linux.exit(if (err == .NOENT) 127 else 126);
    }

    fn failed(what: []const u8, rc: usize) bool {
        if (linux.errno(rc) == .SUCCESS) return false;
        print("init: {s}: {t}\n", .{ what, linux.errno(rc) });
        return true;
    }
};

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
