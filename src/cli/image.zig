//! `wasm-vm image`: builds a bootable image directory for `?image=`: vm.json, the kernel, an
//! initramfs and the root disk as chunks (image/chunk.zig), the disk an ext4 filesystem made from a
//! directory or an OCI image (image/ext4_writer.zig, image/oci.zig), or a disk image given as it is.
//!
//! An OCI image has no kernel and no init system: it gets the kernel given here, and the
//! initramfs's /init (src/guest/init.zig) runs the image's command as a container would.

const std = @import("std");
const Io = std.Io;
const image = @import("image");

/// The guest's /init (src/guest/init.zig, built for aarch64 Linux).
const init_elf = @embedFile("init.elf");

/// What `--cidata` adds to the seed when it has no vendor-data of its own: cloud-init runs
/// fetch-ca.sh at every boot (bootcmd: before logins), so the guest trusts the page's fetch
/// network CA (#net=fetch) while it's on that network, and only then.
pub const vendor_data = blk: {
    @setEvalBranchQuota(200_000);
    var out: []const u8 =
        \\#cloud-config
        \\# From wasm-vm image --cidata (a vendor-data file in the seed directory replaces it): trust
        \\# the page's fetch network CA (#net=fetch) while the guest is on that network. User-data
        \\# with a bootcmd of its own replaces this one (add these lines to it, or turn this off
        \\# there with "vendor_data: {enabled: false}").
        \\bootcmd:
        \\  - |
        \\
    ;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, @embedFile("fetch-ca.sh"), "\n"), '\n');
    while (lines.next()) |line| out = out ++ (if (line.len > 0) "    " ++ line else "") ++ "\n";
    break :blk out;
};

pub const usage =
    \\usage: wasm-vm image --rootfs <dir|disk image> --kernel <file> --out <dir>
    \\                     [--modules <dir> | --initrd <file>] [--load <module,...>]
    \\                     [--append <cmdline>] [--size <MiB> | --free <MiB>] [--ram <MiB>]
    \\                     [--display 1|auto|<width>x<height>] [--chunk-size <KiB>] [--raw <file>]
    \\       wasm-vm image --disk <raw or qcow2 image> --out <dir> [--append <args>]
    \\                     [--allow-backing <file>]... [--cidata <dir>] [--ram <MiB>]
    \\                     [--chunk-size <KiB>] [--raw <file>]
    \\       wasm-vm image --oci <ref> | --oci-layout <dir> | --docker-archive <file.tar>
    \\                     --kernel <file> --modules <dir> --out <dir> [--tag <name>]
    \\                     [--platform <os/arch[/variant]>] [--cache <dir>] [--auth <user:password>]
    \\                     [--max-unpacked <MiB>] [--plain-http]
    \\                     [--shell | --entrypoint <command>] [--cmd <command>] [--hostname <name>]
    \\                     [... the options above but --rootfs and --initrd]
    \\  --rootfs      directory to put on an ext4 disk (files owned by root), or a disk image
    \\  --kernel      arm64 Linux kernel (Image, Image.gz or vmlinuz.efi)
    \\  --out         the image directory to write (vm.json, kernel, initrd, chunks/)
    \\  --modules     the kernel's /lib/modules/<version>: the initramfs gets the modules for
    \\                the disk (--load) and an /init that mounts it
    \\  --initrd      an initramfs to use instead
    \\  --load        modules for the initramfs (default: virtio_mmio,virtio_blk,ext4)
    \\  --append      kernel command line (default: console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw)
    \\  --size        the filesystem's size (default: what the files need plus --free)
    \\  --free        free space on the filesystem (default: 256)
    \\  --ram         guest RAM (default: 512, or 1024 with --disk)
    \\  --display     the page's display by default for this image (vm.json's "display", as
    \\                #display= has it; #display=0 turns it off): for an image with a desktop
    \\  --chunk-size  chunk size (default: 128)
    \\  --raw         also write the disk as a raw (sparse) file, for e2fsck
    \\ Full disks (the page's direct loader boots the kernel its boot config names, or
    \\ without one the newest):
    \\  --disk      a whole disk (GPT or MBR), raw or qcow2 (v2/v3, compressed clusters,
    \\              backing files), converted to chunks; all-zero clusters aren't stored
    \\  --allow-backing  a backing file the image may use though it isn't in the image's directory
    \\              (one deeper in the chain, too); repeatable. Others are refused: a downloaded
    \\              image can name any file of this computer
    \\  --append    with --disk: added to the boot entry's command line (default:
    \\              console=ttyAMA0 systemd.default_device_timeout_sec=600)
    \\  --cidata    a second disk: a FAT filesystem labelled CIDATA with the files of this
    \\              directory (user-data, meta-data, ...: a cloud-init NoCloud seed), and
    \\              vendor-data that trusts the fetch network's CA if it has none
    \\  --raw       with --disk: also write the converted disk as a raw (sparse) file
    \\ OCI images (the disk gets the image's files; the initramfs's /init runs its command):
    \\  --oci         an image in a registry: alpine, debian:trixie-slim, ghcr.io/owner/repo:tag,
    \\                name@sha256:<digest> (Docker Hub if no registry is named)
    \\  --oci-layout  an OCI image layout directory (index.json, blobs/)
    \\  --docker-archive  a `docker save` archive (uncompressed tar)
    \\  --tag         the image in a layout or archive with several (ref.name or RepoTags)
    \\  --platform    the image to pick from an index (default: linux/arm64/v8)
    \\  --cache       downloaded blobs and decompressed layers (default: $XDG_CACHE_HOME/wasm-vm
    \\                or ~/.cache/wasm-vm)
    \\  --auth        registry credentials (default: $WASM_VM_REGISTRY_AUTH; anonymous if unset)
    \\  --max-unpacked  what the layers may unpack to, all together (default: 65536, and for one
    \\                layer 100 times its compressed size plus 64: a zip bomb stops there)
    \\  --plain-http  talk to the registry over http (a local registry)
    \\  --shell       run /bin/sh instead of the image's command
    \\  --entrypoint  run this instead of the image's entrypoint and command
    \\  --cmd         run this instead of the image's command (after its entrypoint)
    \\                (commands: a JSON array of strings, or a string run by /bin/sh -c)
    \\  --hostname    the guest's hostname (default: wasm-vm)
    \\
;

pub const Options = struct {
    rootfs: []const u8 = "",
    kernel: []const u8 = "",
    out: []const u8 = "",
    modules: ?[]const u8 = null,
    initrd: ?[]const u8 = null,
    load: []const u8 = "virtio_mmio,virtio_blk,ext4",
    append: []const u8 = "console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw",
    size_mib: ?u64 = null,
    free_mib: u64 = 256,
    /// Default: 512, or 1024 with --disk (a distribution with systemd).
    ram_mib: ?u32 = null,
    /// The page's #display= by default (vm.json "display"): 1, auto or <width>x<height>.
    display: ?[]const u8 = null,
    chunk_kib: u32 = 128,
    raw: ?[]const u8 = null,
    oci: ?[]const u8 = null,
    oci_layout: ?[]const u8 = null,
    docker_archive: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    platform: []const u8 = "linux/arm64/v8",
    cache: ?[]const u8 = null,
    auth: ?[]const u8 = null,
    plain_http: bool = false,
    max_unpacked_mib: ?u64 = null,
    shell: bool = false,
    entrypoint: ?[]const u8 = null,
    cmd: ?[]const u8 = null,
    hostname: []const u8 = "wasm-vm",
    disk: ?[]const u8 = null,
    /// --allow-backing, as many as given: a chain has no more backing files than fit.
    allow_backing_buffer: [image.qcow2.max_backing_depth][]const u8 = undefined,
    allow_backing_len: usize = 0,
    cidata: ?[]const u8 = null,
    append_set: bool = false,

    fn allowBacking(o: *const Options) []const []const u8 {
        return o.allow_backing_buffer[0..o.allow_backing_len];
    }

    fn isOci(o: *const Options) bool {
        return o.oci != null or o.oci_layout != null or o.docker_archive != null;
    }

    /// Fills in the cache directory and the credentials from the environment.
    pub fn fromEnvironment(o: *Options, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
        if (o.auth == null) o.auth = env.get("WASM_VM_REGISTRY_AUTH");
        if (o.cache == null) {
            o.cache = if (env.get("XDG_CACHE_HOME")) |d|
                try std.fs.path.join(arena, &.{ d, "wasm-vm" })
            else if (env.get("HOME")) |h|
                try std.fs.path.join(arena, &.{ h, ".cache", "wasm-vm" })
            else
                ".wasm-vm-cache";
        }
    }
};

pub fn parseArgs(args: []const [:0]const u8) error{InvalidArgs}!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        const eql = struct {
            fn f(a: []const u8, comptime b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        // Flags without a value.
        if (eql(flag, "--shell")) {
            o.shell = true;
            continue;
        } else if (eql(flag, "--plain-http")) {
            o.plain_http = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.InvalidArgs;
        const value = args[i];
        if (eql(flag, "--rootfs")) {
            o.rootfs = value;
        } else if (eql(flag, "--kernel")) {
            o.kernel = value;
        } else if (eql(flag, "--out")) {
            o.out = value;
        } else if (eql(flag, "--modules")) {
            o.modules = value;
        } else if (eql(flag, "--initrd")) {
            o.initrd = value;
        } else if (eql(flag, "--load")) {
            o.load = value;
        } else if (eql(flag, "--append")) {
            o.append = value;
            o.append_set = true;
        } else if (eql(flag, "--disk")) {
            o.disk = value;
        } else if (eql(flag, "--allow-backing")) {
            if (o.allow_backing_len == o.allow_backing_buffer.len) return error.InvalidArgs;
            o.allow_backing_buffer[o.allow_backing_len] = value;
            o.allow_backing_len += 1;
        } else if (eql(flag, "--cidata")) {
            o.cidata = value;
        } else if (eql(flag, "--size")) {
            o.size_mib = try number(u64, value, 1);
        } else if (eql(flag, "--free")) {
            o.free_mib = try number(u64, value, 0);
        } else if (eql(flag, "--ram")) {
            o.ram_mib = try number(u32, value, 16);
        } else if (eql(flag, "--display")) {
            if (!validDisplay(value)) return error.InvalidArgs;
            o.display = value;
        } else if (eql(flag, "--chunk-size")) {
            o.chunk_kib = try number(u32, value, 4);
            if (!std.math.isPowerOfTwo(o.chunk_kib) or o.chunk_kib > 16 << 10) return error.InvalidArgs;
        } else if (eql(flag, "--raw")) {
            o.raw = value;
        } else if (eql(flag, "--oci")) {
            o.oci = value;
        } else if (eql(flag, "--oci-layout")) {
            o.oci_layout = value;
        } else if (eql(flag, "--docker-archive")) {
            o.docker_archive = value;
        } else if (eql(flag, "--tag")) {
            o.tag = value;
        } else if (eql(flag, "--platform")) {
            _ = image.oci.Platform.parse(value) catch return error.InvalidArgs;
            o.platform = value;
        } else if (eql(flag, "--cache")) {
            o.cache = value;
        } else if (eql(flag, "--auth")) {
            o.auth = value;
        } else if (eql(flag, "--max-unpacked")) {
            o.max_unpacked_mib = try number(u64, value, 1);
            if (o.max_unpacked_mib.? > std.math.maxInt(u64) >> 20) return error.InvalidArgs;
        } else if (eql(flag, "--entrypoint")) {
            o.entrypoint = value;
        } else if (eql(flag, "--cmd")) {
            o.cmd = value;
        } else if (eql(flag, "--hostname")) {
            if (value.len == 0 or value.len > 64) return error.InvalidArgs;
            o.hostname = value;
        } else return error.InvalidArgs;
    }
    const sources = @as(u8, @intFromBool(o.rootfs.len > 0)) + @intFromBool(o.oci != null) +
        @intFromBool(o.oci_layout != null) + @intFromBool(o.docker_archive != null) + @intFromBool(o.disk != null);
    if (sources != 1 or o.out.len == 0) return error.InvalidArgs;
    if (o.disk != null) {
        if (o.display != null) return error.InvalidArgs;
        // The kernel, initrd and command line come from the disk.
        if (o.kernel.len > 0 or o.modules != null or o.initrd != null or o.size_mib != null) return error.InvalidArgs;
        // Under emulation udev is slow: systemd's default 45 s for a device (the disk's
        // partitions by UUID, the serial console) can run out, and Fedora ends in emergency mode.
        if (!o.append_set) o.append = "console=ttyAMA0 systemd.default_device_timeout_sec=600";
    } else if (o.kernel.len == 0 or o.cidata != null or o.allow_backing_len > 0) return error.InvalidArgs;
    if (o.modules != null and o.initrd != null) return error.InvalidArgs;
    // An OCI image's initramfs carries what it runs; options for one only.
    if (o.isOci() and o.initrd != null) return error.InvalidArgs;
    if (!o.isOci() and (o.tag != null or o.shell or o.entrypoint != null or o.cmd != null or o.max_unpacked_mib != null)) return error.InvalidArgs;
    if (o.shell and o.entrypoint != null) return error.InvalidArgs;
    return o;
}

/// A display mode as the page's #display= takes it: 1, auto or <width>x<height> (digits).
fn validDisplay(text: []const u8) bool {
    if (std.mem.eql(u8, text, "1") or std.mem.eql(u8, text, "auto")) return true;
    const x = std.mem.findScalar(u8, text, 'x') orelse return false;
    _ = number(u16, text[0..x], 1) catch return false;
    _ = number(u16, text[x + 1 ..], 1) catch return false;
    return true;
}

fn number(comptime T: type, text: []const u8, min: T) error{InvalidArgs}!T {
    const n = std.fmt.parseInt(T, text, 10) catch return error.InvalidArgs;
    return if (n < min) error.InvalidArgs else n;
}

/// Builds the image directory, reporting on `log`.
pub fn run(gpa: std.mem.Allocator, io: Io, o: Options, log: *Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = Io.Dir.cwd();
    const chunk_size = o.chunk_kib << 10;

    try cwd.createDirPath(io, o.out);
    var out = try cwd.openDir(io, o.out, .{});
    defer out.close(io);
    if (o.disk != null) return runDisk(gpa, io, o, out, log);

    // The disk.
    var fs: ?image.ext4.Image = null;
    defer if (fs) |*f| f.deinit();
    var raw_file: ?Io.File = null;
    defer if (raw_file) |f| f.close(io);
    var raw_size: u64 = 0;
    var tree: ?image.tree.Tree = null;
    var container: ?image.oci.Run = null;
    if (o.isOci()) {
        tree = try image.tree.Tree.init(arena);
        container = try ociTree(gpa, arena, io, o, &tree.?, log);
    } else {
        const st = try cwd.statFile(io, o.rootfs, .{});
        if (st.kind == .directory) {
            tree = try image.tree.Tree.init(arena);
            try image.tree.fromDir(&tree.?, io, o.rootfs, .{});
        } else {
            raw_file = try cwd.openFile(io, o.rootfs, .{});
            raw_size = std.mem.alignForward(u64, st.size, chunk_size);
        }
    }
    const disk_start = Io.Clock.awake.now(io);
    if (tree) |*t| {
        fs = try image.ext4.planRoot(gpa, io, t, .{
            .size_bytes = if (o.size_mib) |m| m << 20 else null,
            .free_bytes = o.free_mib << 20,
            .chunk_size = chunk_size,
        });
        const f = &fs.?;
        try log.print("ext4: {d} MiB, {d} files, {d} directories, {d} inodes and {d} MiB used ({d:.1} s)\n", .{
            f.size() >> 20,
            f.files,
            f.dirs,
            f.used_inodes,
            f.used_blocks * image.ext4.block_size >> 20,
            seconds(io, disk_start),
        });
        try log.flush();
        if (o.raw) |path| {
            const file = try cwd.createFile(io, path, .{});
            defer file.close(io);
            const buffer = try gpa.alloc(u8, 1 << 20);
            defer gpa.free(buffer);
            try image.ext4.writeRaw(f, io, file, buffer);
        }
    }

    const source: image.chunk.Source = if (fs) |*f| .{ .ctx = f, .size = f.size(), .read = struct {
        fn read(ctx: *const anyopaque, io_: Io, offset: u64, buf: []u8) anyerror!void {
            const img: *const image.ext4.Image = @ptrCast(@alignCast(ctx));
            try img.render(io_, offset, buf);
        }
    }.read } else .{ .ctx = &raw_file.?, .size = raw_size, .read = struct {
        fn read(ctx: *const anyopaque, io_: Io, offset: u64, buf: []u8) anyerror!void {
            const file: *const Io.File = @ptrCast(@alignCast(ctx));
            const got = try file.readPositionalAll(io_, buf, offset);
            @memset(buf[got..], 0);
        }
    }.read };
    const chunk_start = Io.Clock.awake.now(io);
    var index = try image.chunk.write(gpa, io, source, out, .{ .chunk_size = chunk_size });
    defer index.deinit(gpa);
    var zero: usize = 0;
    for (index.chunks) |c| zero += @intFromBool(c == null);
    try log.print("disk: {d} chunks of {d} KiB, {d} all zero, {d} stored ({d:.1} MiB compressed, {d:.1} s)\n", .{
        index.chunks.len,
        o.chunk_kib,
        zero,
        index.stored,
        @as(f64, @floatFromInt(index.stored_bytes)) / (1 << 20),
        seconds(io, chunk_start),
    });

    // The kernel and the initramfs.
    const kernel = try cwd.readFileAlloc(io, o.kernel, arena, .limited(512 << 20));
    try out.writeFile(io, .{ .sub_path = "kernel", .data = kernel });
    const initrd: ?[]const u8 = if (o.initrd) |path|
        try cwd.readFileAlloc(io, path, arena, .limited(1 << 30))
    else if (o.modules != null or container != null) initrd: {
        const dir: ?Io.Dir = if (o.modules) |path| try cwd.openDir(io, path, .{}) else null;
        defer if (dir) |d| d.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, o.load, ',');
        while (it.next()) |name| try names.append(arena, name);
        const files = if (container) |c| try image.oci.containerFiles(arena, c, o.hostname) else &.{};
        break :initrd try image.initramfs.build(arena, io, init_elf, dir, if (dir != null) names.items else &.{}, files);
    } else null;
    if (initrd) |bytes| try out.writeFile(io, .{ .sub_path = "initrd", .data = bytes });
    try log.print("kernel: {d:.1} MiB, initrd: {d:.1} MiB\n", .{ mib(kernel.len), mib(if (initrd) |b| b.len else 0) });

    // vm.json.
    var json: Io.Writer.Allocating = try .initCapacity(gpa, 64 << 10);
    defer json.deinit();
    const w = &json.writer;
    // With their sizes: the page shows how much of them it has downloaded (a server may compress
    // them, and then its Content-Length isn't their size).
    try w.print("{{\"version\":1,\"kernel\":\"kernel\",\"kernel_size\":{d},", .{kernel.len});
    if (initrd) |bytes| try w.print("\"initrd\":\"initrd\",\"initrd_size\":{d},", .{bytes.len});
    try w.print("\"append\":{f},\"ram\":{d},", .{ std.json.fmt(o.append, .{}), o.ram_mib orelse 512 });
    if (o.display) |mode| try w.print("\"display\":{f},", .{std.json.fmt(mode, .{})});
    try w.writeAll("\"disk\":");
    try index.writeJson(w);
    try w.writeAll("}\n");
    try out.writeFile(io, .{ .sub_path = "vm.json", .data = json.written() });
    try log.print("wrote {s}/vm.json\n", .{o.out});
}

/// `--disk`: the whole disk as chunks, and the cloud-init seed as a second disk. The kernel, the
/// initrd and the command line stay on the disk: the page's direct loader finds them.
fn runDisk(gpa: std.mem.Allocator, io: Io, o: Options, out: Io.Dir, log: *Io.Writer) !void {
    const cwd = Io.Dir.cwd();
    const chunk_size = o.chunk_kib << 10;
    const start = Io.Clock.awake.now(io);
    var backing: image.backing.Backing = .init(gpa, o.disk.?, o.allowBacking());
    defer backing.deinit();
    var disk = image.qcow2.Disk.open(gpa, io, cwd, o.disk.?, &backing) catch |err| {
        try log.print("--disk {s}: ", .{o.disk.?});
        if (backing.last) |file| try log.print("its backing file {f}: ", .{printable(file)});
        try log.writeAll(diskError(err));
        if (err == error.BackingOutside) try log.print("; to put its content on the disk: --allow-backing {f}", .{printable(backing.last.?)});
        try log.writeAll("\n");
        return err;
    };
    defer disk.close();
    // The page's disk is whole chunks: a size that isn't gets zeros at the end.
    const size = std.mem.alignForward(u64, disk.size, chunk_size);
    try log.print("disk: {s}, {d:.1} MiB", .{ disk.formatName(), mib(disk.size) });
    if (size != disk.size) try log.print(" (padded to {d:.1} MiB)", .{mib(size)});
    // All of the chain: their content ends up on the disk.
    var link: ?*const image.qcow2.Disk = &disk;
    while (link) |d| link = switch (d.format) {
        .qcow2 => |q| next: {
            if (q.backing_name) |name| try log.print(", backing file {f}", .{printable(name)});
            break :next q.backing;
        },
        .raw => null,
    };
    try log.writeAll("\n");
    try log.flush();

    const raw_file: ?Io.File = if (o.raw) |path| try cwd.createFile(io, path, .{}) else null;
    defer if (raw_file) |f| f.close(io);
    const source: image.chunk.Source = .{ .ctx = &disk, .size = size, .read = struct {
        fn read(ctx: *const anyopaque, _: Io, offset: u64, buf: []u8) anyerror!void {
            const d: *image.qcow2.Disk = @ptrCast(@alignCast(@constCast(ctx)));
            try d.read(offset, buf);
        }
    }.read };
    var index = image.chunk.write(gpa, io, source, out, .{ .chunk_size = chunk_size, .raw = raw_file }) catch |err| {
        try log.print("--disk {s}: {s}\n", .{ o.disk.?, diskError(err) });
        return err;
    };
    defer index.deinit(gpa);
    try logChunks(log, &index, o.chunk_kib, seconds(io, start));
    switch (disk.format) {
        .qcow2 => |q| try log.print("qcow2 clusters: {d} data, {d} compressed, {d} zero, {d} unallocated\n", .{
            q.stats.data, q.stats.compressed, q.stats.zero, q.stats.unallocated,
        }),
        .raw => {},
    }

    var seed: ?image.chunk.Index = null;
    defer if (seed) |*s| s.deinit(gpa);
    if (o.cidata) |dir| {
        var vendor = false;
        const fat = try cidataDisk(gpa, io, dir, chunk_size, &vendor);
        defer gpa.free(fat);
        const fat_slice: []const u8 = fat;
        seed = try image.chunk.write(gpa, io, image.chunk.memorySource(&fat_slice), out, .{ .chunk_size = chunk_size });
        try log.print("cidata: a {d} KiB FAT disk labelled CIDATA with the files of {s}{s}\n", .{
            fat.len >> 10, dir, if (vendor) " and vendor-data that trusts the fetch network's CA (#net=fetch)" else "",
        });
    }

    var json: Io.Writer.Allocating = try .initCapacity(gpa, 64 << 10);
    defer json.deinit();
    const w = &json.writer;
    try w.print("{{\"version\":1,\"boot\":\"disk\",\"extra\":{f},\"ram\":{d},\"disk\":", .{ std.json.fmt(o.append, .{}), o.ram_mib orelse 1024 });
    try index.writeJson(w);
    if (seed) |*s| {
        try w.writeAll(",\"disks\":[");
        try s.writeJson(w);
        try w.writeAll("]");
    }
    try w.writeAll("}\n");
    try out.writeFile(io, .{ .sub_path = "vm.json", .data = json.written() });
    try log.print("wrote {s}/vm.json\n", .{o.out});
}

fn logChunks(log: *Io.Writer, index: *const image.chunk.Index, chunk_kib: u32, secs: f64) !void {
    var zero: usize = 0;
    for (index.chunks) |c| zero += @intFromBool(c == null);
    try log.print("disk: {d} chunks of {d} KiB, {d} all zero, {d} stored ({d:.1} MiB compressed, {d:.1} s)\n", .{
        index.chunks.len, chunk_kib, zero, index.stored, mib(index.stored_bytes), secs,
    });
}

/// Why a disk image can't be converted, in words.
fn diskError(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedVersion => "a qcow2 version other than 2 or 3",
        error.Encrypted => "an encrypted qcow2 image (decrypt it first: qemu-img convert)",
        // qemu-img reads whatever file the image names, so no plain "convert it first" here.
        error.ExternalDataFile => "a qcow2 image with an external data file (qemu-img convert puts that file's content in the image: see its name in qemu-img info first)",
        error.ExtendedL2 => "a qcow2 image with subclusters (extended L2 entries; qemu-img convert it first)",
        error.MarkedCorrupt => "the qcow2 image is marked corrupt (qemu-img check -r all)",
        error.UnknownFeature => "the qcow2 image needs a feature this converter doesn't know",
        error.UnknownCompression => "an unknown qcow2 compression type",
        error.Corrupt => "the qcow2 image is corrupt (a table or cluster outside the file)",
        error.NotQcow2 => "a broken qcow2 header",
        error.BackingTooDeep => "the backing files nest too deep (or loop)",
        error.BackingOutside => "not in the image's directory",
        error.BackingNotRegular => "not a regular file",
        error.BackingNotFile => "not a plain file name",
        error.FileNotFound => "not found",
        else => @errorName(err),
    };
}

/// A file name out of an image, for the terminal: control characters (escape sequences could
/// hide or change the text around them) as \x...
fn printable(name: []const u8) std.fmt.Alt([]const u8, writePrintable) {
    return .{ .data = name };
}

fn writePrintable(name: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    for (name, 0..) |c, i| {
        // U+0080 to U+009F are controls as well: 0xc2 and this byte.
        const c1 = c >= 0x80 and c < 0xa0 and i > 0 and name[i - 1] == 0xc2;
        if (std.ascii.isControl(c) or c1) try w.print("\\x{x:0>2}", .{c}) else try w.writeByte(c);
    }
}

/// The cloud-init NoCloud seed: a FAT disk labelled CIDATA with the regular files of `path`
/// (user-data, meta-data, network-config, vendor-data), and `vendor_data` if it has no
/// vendor-data (`vendor` says so).
fn cidataDisk(gpa: std.mem.Allocator, io: Io, path: []const u8, chunk_size: u32, vendor: *bool) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList(image.fat.File) = .empty;
    var bytes: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        const data = try dir.readFileAlloc(io, e.name, arena, .limited(64 << 20));
        try files.append(arena, .{ .name = try arena.dupe(u8, e.name), .data = data });
        bytes += data.len;
    }
    vendor.* = for (files.items) |f| {
        if (std.mem.eql(u8, f.name, "vendor-data")) break false;
    } else true;
    if (vendor.*) {
        try files.append(arena, .{ .name = "vendor-data", .data = vendor_data });
        bytes += vendor_data.len;
    }
    std.mem.sortUnstable(image.fat.File, files.items, {}, struct {
        fn lt(_: void, a: image.fat.File, b: image.fat.File) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    const size = std.mem.alignForward(u64, @max(1 << 20, bytes + bytes / 4 + (256 << 10)), chunk_size);
    for ([_]image.fat.Type{ .fat12, .fat16, .fat32 }) |t| {
        return image.fat.build(gpa, files.items, .{ .size = size, .type = t, .label = "CIDATA" }) catch |err| switch (err) {
            error.BadSize => continue,
            else => return err,
        };
    }
    return error.SeedTooLarge;
}

/// Fills `t` with the OCI image's files (from a registry, a layout or a `docker save` archive)
/// and returns what it runs.
fn ociTree(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, o: Options, t: *image.tree.Tree, log: *Io.Writer) !image.oci.Run {
    const oci = image.oci;
    const start = Io.Clock.awake.now(io);
    const platform = try oci.Platform.parse(o.platform);
    const cache = o.cache orelse ".wasm-vm-cache";
    const max = if (o.max_unpacked_mib) |m| m << 20 else oci.max_unpacked;
    const img = if (o.oci) |text| img: {
        const ref = image.registry.Reference.parse(arena, text) catch |err| {
            try log.print("--oci {s}: not an image reference\n", .{text});
            return err;
        };
        var client: image.registry.Client = .init(gpa, arena, io, ref, .{
            .cache = cache,
            .auth = o.auth,
            .plain_http = o.plain_http,
            .platform = platform,
            .max_size = max,
        }, log);
        defer client.deinit();
        const img = try client.pull();
        try log.print("pulled in {d:.1} s: {d:.1} MiB downloaded, {d} blobs from the cache ({s})\n", .{
            seconds(io, start), mib(client.downloaded), client.cached_blobs, cache,
        });
        break :img img;
    } else if (o.oci_layout) |dir|
        try oci.fromLayout(arena, io, .openDir(dir), o.tag, platform)
    else
        try oci.fromDockerArchive(arena, io, o.docker_archive.?, o.tag, platform);

    // The layers, bottom first.
    const unpack_start = Io.Clock.awake.now(io);
    var merge: oci.Merge = .init(gpa, t);
    defer merge.deinit();
    var bytes: u64 = 0;
    for (img.layers, 0..) |layer, i| {
        // A limit the user gave is the only one.
        const limit = @min(max - bytes, if (o.max_unpacked_mib == null) oci.layerLimit(layer.blob.size) else max);
        const unpacked = oci.unpackLayer(arena, io, layer, cache, limit) catch |err| {
            if (err == error.LayerTooLarge) try log.print("layer {d}/{d} ({d:.1} MiB) unpacks to more than the {d:.0} MiB left for it: if you trust the image, allow more with --max-unpacked <MiB>\n", .{
                i + 1, img.layers.len, mib(layer.blob.size), mib(limit),
            });
            return err;
        };
        try merge.addLayer(io, unpacked.blob);
        bytes += unpacked.blob.size;
        try log.print("  layer {d}/{d}: {d:.1} MiB tar ({t}{s})\n", .{
            i + 1, img.layers.len, mib(unpacked.blob.size), unpacked.compression, if (unpacked.cached) ", cached" else "",
        });
        try log.flush();
    }
    const s = merge.stats;
    try log.print("layers: {d:.1} MiB of tar, {d} entries, {d} whiteouts, {d} opaque directories, {d} hard links, {d} skipped ({d:.1} s)\n", .{
        mib(bytes), s.entries, s.whiteouts, s.opaque_dirs, s.hard_links, s.skipped, seconds(io, unpack_start),
    });
    if (s.xattrs > 0) try log.print("note: {d} extended attributes (file capabilities, ...) are not kept\n", .{s.xattrs});

    const entrypoint: ?[]const []const u8 = if (o.shell) &.{"/bin/sh"} else if (o.entrypoint) |e| try image.oci.parseCommand(arena, e) else null;
    const cmd: ?[]const []const u8 = if (o.cmd) |c| try image.oci.parseCommand(arena, c) else null;
    const run_config = oci.finishTree(arena, io, t, img.config, .{ .entrypoint = entrypoint, .cmd = cmd, .hostname = o.hostname }) catch |err| {
        if (err == error.NoCommand) try log.writeAll("the image has no Entrypoint or Cmd: give --cmd, --entrypoint or --shell\n");
        return err;
    };
    try log.print("runs: ", .{});
    for (run_config.entrypoint) |a| try log.print("{f} ", .{std.json.fmt(a, .{})});
    for (run_config.cmd) |a| try log.print("{f} ", .{std.json.fmt(a, .{})});
    try log.print("as {d}:{d} in {s}\n", .{ run_config.uid, run_config.gid, run_config.cwd });
    try log.flush();
    return run_config;
}

fn seconds(io: Io, start: Io.Timestamp) f64 {
    const ns = start.durationTo(Io.Clock.awake.now(io)).nanoseconds;
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn mib(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / (1 << 20);
}

test parseArgs {
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k" }));
    const o = try parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--modules", "m", "--size", "300", "--chunk-size", "64" });
    try std.testing.expectEqualStrings("m", o.modules.?);
    try std.testing.expectEqual(300, o.size_mib.?);
    try std.testing.expectEqual(64, o.chunk_kib);
    try std.testing.expectEqual(null, o.ram_mib);
    try std.testing.expectEqual(null, o.display);
    const d = try parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--display", "1280x800" });
    try std.testing.expectEqualStrings("1280x800", d.display.?);
    try std.testing.expectEqualStrings("auto", (try parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--display", "auto" })).display.?);
    for ([_][:0]const u8{ "0", "x", "1280x", "on", "1280x800x2" }) |bad| {
        try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--display", bad }));
    }
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--disk", "d", "--out", "o", "--display", "1" }));
    const b = try parseArgs(&.{ "--disk", "d", "--out", "o", "--allow-backing", "x", "--allow-backing", "y" });
    try std.testing.expectEqual(2, b.allowBacking().len);
    try std.testing.expectEqualStrings("x", b.allowBacking()[0]);
    try std.testing.expectEqualStrings("y", b.allowBacking()[1]);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--allow-backing", "x" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(.{ "--disk", "d", "--out", "o" } ++ .{ "--allow-backing", "x" } ** 9)));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--chunk-size", "96" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--rootfs", "r", "--kernel", "k", "--out", "o", "--modules", "m", "--initrd", "i" }));
}

test run {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(base);
    try tmp.dir.createDirPath(io, "root/etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/etc/hostname", .data = "vm\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Image", .data = "kernel" });
    const path = struct {
        fn f(b: []const u8, name: []const u8) ![:0]u8 {
            return std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ b, name }, 0);
        }
    }.f;
    const root = try path(base, "root");
    defer gpa.free(root);
    const kernel = try path(base, "Image");
    defer gpa.free(kernel);
    const out = try path(base, "out");
    defer gpa.free(out);
    const o = try parseArgs(&.{ "--rootfs", root, "--kernel", kernel, "--out", out, "--free", "4", "--ram", "256", "--display", "1" });
    var log_buffer: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);
    try run(gpa, io, o, &log);

    const json = try tmp.dir.readFileAlloc(io, "out/vm.json", gpa, .unlimited);
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(struct {
        version: u32,
        kernel: []const u8,
        kernel_size: u64,
        append: []const u8,
        ram: u32,
        display: []const u8,
        disk: struct { size: u64, chunk_size: u32, compression: []const u8, chunks: []const ?[]const u8 },
    }, gpa, json, .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqual(256, v.ram);
    try std.testing.expectEqualStrings("1", v.display);
    try std.testing.expectEqual("kernel".len, v.kernel_size);
    try std.testing.expectEqualStrings("console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw", v.append);
    try std.testing.expectEqual(v.disk.size, v.disk.chunks.len * v.disk.chunk_size);
    try std.testing.expect(v.disk.size >= 4 << 20);
    // The superblock's chunk is stored, most of the empty filesystem isn't.
    try std.testing.expect(v.disk.chunks[0] != null);
    var zero: usize = 0;
    for (v.disk.chunks) |c| zero += @intFromBool(c == null);
    try std.testing.expect(zero > v.disk.chunks.len / 2);
    const stored = try std.fmt.allocPrint(gpa, "out/chunks/{s}", .{v.disk.chunks[0].?});
    defer gpa.free(stored);
    try tmp.dir.access(io, stored, .{});
    const k = try tmp.dir.readFileAlloc(io, "out/kernel", gpa, .unlimited);
    defer gpa.free(k);
    try std.testing.expectEqualStrings("kernel", k);
}

test "run: --disk with a backing file outside the image's directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "img");
    try tmp.dir.writeFile(io, .{ .sub_path = "key", .data = "a secret" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const key = try tmp.dir.realPathFileAlloc(io, "key", arena);
    const disk = try std.fmt.allocPrintSentinel(arena, "{s}/img/top.qcow2", .{base}, 0);
    const out = try std.fmt.allocPrintSentinel(arena, "{s}/out", .{base}, 0);
    const raw = try std.fmt.allocPrintSentinel(arena, "{s}/raw", .{base}, 0);
    const log_buffer = try arena.alloc(u8, 16 << 10);

    var b: image.qcow2.TestBuilder = .{ .gpa = arena, .size = 4096, .backing = "../key" };
    try tmp.dir.writeFile(io, .{ .sub_path = "img/top.qcow2", .data = try b.build() });
    var log: Io.Writer = .fixed(log_buffer);
    try std.testing.expectError(error.BackingOutside, run(gpa, io, try parseArgs(&.{ "--disk", disk, "--out", out }), &log));
    // The file and the flag.
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(
        arena,
        "--disk {s}: its backing file {s}: not in the image's directory; to put its content on the disk: --allow-backing {s}\n",
        .{ disk, key, key },
    ), log.buffered());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "out/vm.json", .{}));

    log = .fixed(log_buffer);
    try run(gpa, io, try parseArgs(&.{ "--disk", disk, "--out", out, "--raw", raw, "--allow-backing", key }), &log);
    try std.testing.expect(std.mem.find(u8, log.buffered(), ", backing file ../key\n") != null);
    const bytes = try tmp.dir.readFileAlloc(io, "raw", arena, .unlimited);
    try std.testing.expectEqualStrings("a secret", std.mem.sliceTo(bytes, 0));

    // A name can't write to the terminal.
    b.backing = "no\r\x1b[2Kfile\u{9b}\u{e9}";
    try tmp.dir.writeFile(io, .{ .sub_path = "img/top.qcow2", .data = try b.build() });
    log = .fixed(log_buffer);
    try std.testing.expectError(error.FileNotFound, run(gpa, io, try parseArgs(&.{ "--disk", disk, "--out", out }), &log));
    try std.testing.expect(std.mem.endsWith(u8, log.buffered(), "/img/no\\x0d\\x1b[2Kfile\xc2\\x9b\u{e9}: not found\n"));
}

test "parseArgs: OCI images" {
    const base = [_][:0]const u8{ "--kernel", "k", "--out", "o" };
    var o = try parseArgs(&(base ++ .{ "--oci", "alpine", "--shell", "--plain-http", "--platform", "linux/arm64" }));
    try std.testing.expectEqualStrings("alpine", o.oci.?);
    try std.testing.expect(o.shell and o.plain_http);
    try std.testing.expectEqualStrings("linux/arm64", o.platform);
    o = try parseArgs(&(base ++ .{ "--docker-archive", "a.tar", "--tag", "x:1", "--cmd", "echo hi" }));
    try std.testing.expectEqualStrings("x:1", o.tag.?);
    // One source; options that only make sense for one kind.
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--rootfs", "r" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--oci-layout", "l" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--initrd", "i" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--rootfs", "r", "--shell" })));
    try std.testing.expectEqual(100, (try parseArgs(&(base ++ .{ "--oci", "a", "--max-unpacked", "100" }))).max_unpacked_mib.?);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--rootfs", "r", "--max-unpacked", "100" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--max-unpacked", "0" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--shell", "--entrypoint", "x" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--platform", "arm64" })));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&(base ++ .{ "--oci", "a", "--cmd" })));

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = try image.oci.parseCommand(arena, " [\"/bin/echo\", \"a b\"]");
    try std.testing.expectEqualStrings("a b", json[1]);
    const shell = try image.oci.parseCommand(arena, "echo $HOME");
    try std.testing.expectEqualStrings("-c", shell[1]);
    try std.testing.expectEqualStrings("echo $HOME", shell[2]);
    try std.testing.expectError(error.BadCommand, image.oci.parseCommand(arena, "[1]"));
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try env.put("WASM_VM_REGISTRY_AUTH", "u:p");
    o.cache = null;
    try o.fromEnvironment(arena, &env);
    try std.testing.expectEqualStrings("/home/u/.cache/wasm-vm", o.cache.?);
    try std.testing.expectEqualStrings("u:p", o.auth.?);
}

/// An OCI image for the tests: two layers (gzip, then plain tar with whiteouts), a config with
/// a user, an environment and a working directory, as files of an OCI layout.
const TestImage = struct {
    files: std.ArrayList(struct { []const u8, []const u8 }) = .empty,
    layers: [2][]const u8 = undefined,
    config: []const u8 = "",

    /// With a file of `zeros` zeros in the compressed layer.
    fn build(arena: std.mem.Allocator, zeros: usize) !TestImage {
        const tar = image.tar;
        const oci = image.oci;
        var img: TestImage = .{};
        var l1: Io.Writer.Allocating = .init(arena);
        var w: tar.Writer = .{ .out = &l1.writer };
        try w.add(.{ .name = "etc/", .kind = .dir, .mode = 0o755 }, "");
        try w.add(.{ .name = "etc/passwd" }, "root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000::/home/app:/bin/sh\n");
        try w.add(.{ .name = "etc/group" }, "root:x:0:\napp:x:1000:\n");
        try w.add(.{ .name = "bin/hello", .mode = 0o755 }, "#!/bin/sh\necho hello\n");
        try w.add(.{ .name = "gone/x" }, "x");
        try w.add(.{ .name = "opq/a" }, "a");
        if (zeros > 0) {
            const bytes = try arena.alloc(u8, zeros);
            @memset(bytes, 0);
            try w.add(.{ .name = "zeros" }, bytes);
        }
        try w.finish();
        var gz: Io.Writer.Allocating = try .initCapacity(arena, 4096);
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var compress: std.compress.flate.Compress = try .init(&gz.writer, window, .gzip, .default);
        try compress.writer.writeAll(l1.written());
        try compress.finish();
        var l2: Io.Writer.Allocating = .init(arena);
        w = .{ .out = &l2.writer };
        try w.add(.{ .name = ".wh.gone" }, "");
        try w.add(.{ .name = "opq/.wh..wh..opq" }, "");
        try w.add(.{ .name = "opq/b", .uid = 1000, .gid = 1000 }, "b");
        try w.finish();
        img.layers = .{ l1.written(), l2.written() };

        img.config = try std.fmt.allocPrint(arena,
            \\{{"architecture":"arm64","os":"linux","config":{{"User":"app","Env":["PATH=/bin","GREETING=hi"],
            \\"Entrypoint":["/bin/hello"],"Cmd":["world"],"WorkingDir":"/work"}},
            \\"rootfs":{{"type":"layers","diff_ids":["{s}","{s}"]}}}}
        , .{ &oci.digestOf(l1.written()), &oci.digestOf(l2.written()) });
        const manifest = try std.fmt.allocPrint(arena,
            \\{{"schemaVersion":2,"mediaType":"{s}","config":{{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"{s}","size":{d}}},
            \\"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"{s}","size":{d}}},
            \\{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"{s}","size":{d}}}]}}
        , .{
            oci.media.oci_manifest,      &oci.digestOf(img.config), img.config.len,
            &oci.digestOf(gz.written()), gz.written().len,          &oci.digestOf(l2.written()),
            l2.written().len,
        });
        const index = try std.fmt.allocPrint(arena,
            \\{{"schemaVersion":2,"manifests":[{{"mediaType":"{s}","digest":"{s}","size":{d},
            \\"annotations":{{"org.opencontainers.image.ref.name":"v1"}}}}]}}
        , .{ oci.media.oci_manifest, &oci.digestOf(manifest), manifest.len });
        try img.files.append(arena, .{ "oci-layout", "{\"imageLayoutVersion\":\"1.0.0\"}" });
        try img.files.append(arena, .{ "index.json", index });
        for ([_][]const u8{ manifest, img.config, gz.written(), l2.written() }) |blob| {
            const name = try std.fmt.allocPrint(arena, "blobs/sha256/{s}", .{(&oci.digestOf(blob))[7..]});
            try img.files.append(arena, .{ name, blob });
        }
        return img;
    }

    /// The layout as a directory.
    fn writeDir(img: *const TestImage, io: Io, dir: Io.Dir) !void {
        try dir.createDirPath(io, "blobs/sha256");
        for (img.files.items) |f| try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }

    /// The layout as a tar (`docker save` since Docker 25), or the older format (manifest.json,
    /// <id>/layer.tar).
    fn archive(img: *const TestImage, arena: std.mem.Allocator, legacy: bool) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        const w: image.tar.Writer = .{ .out = &out.writer };
        if (legacy) {
            const config_name = try std.fmt.allocPrint(arena, "{s}.json", .{(&image.oci.digestOf(img.config))[7..]});
            try w.add(.{ .name = config_name }, img.config);
            try w.add(.{ .name = "l1/layer.tar" }, img.layers[0]);
            try w.add(.{ .name = "l2/layer.tar" }, img.layers[1]);
            try w.add(.{ .name = "manifest.json" }, try std.fmt.allocPrint(arena,
                \\[{{"Config":"other.json","RepoTags":["other:1"],"Layers":[]}},
                \\{{"Config":"{s}","RepoTags":["test:v1"],"Layers":["l1/layer.tar","l2/layer.tar"]}}]
            , .{config_name}));
        } else {
            for (img.files.items) |f| try w.add(.{ .name = try std.fmt.allocPrint(arena, "./{s}", .{f[0]}) }, f[1]);
        }
        try w.finish();
        return out.written();
    }
};

test "OCI layouts and docker archives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = struct {
        fn f(a: std.mem.Allocator, b: []const u8, name: []const u8) ![:0]u8 {
            return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ b, name }, 0);
        }
    }.f;
    const img = try TestImage.build(arena, 0);
    const bomb = try TestImage.build(arena, 2 << 20);
    try tmp.dir.createDirPath(io, "bomb");
    var bomb_dir = try tmp.dir.openDir(io, "bomb", .{});
    try bomb.writeDir(io, bomb_dir);
    bomb_dir.close(io);
    try tmp.dir.createDirPath(io, "layout");
    var layout = try tmp.dir.openDir(io, "layout", .{});
    try img.writeDir(io, layout);
    layout.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "oci.tar", .data = try img.archive(arena, false) });
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy.tar", .data = try img.archive(arena, true) });
    try tmp.dir.writeFile(io, .{ .sub_path = "Image", .data = "kernel" });
    var log_buffer: [8192]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);

    // The same files from each source.
    for ([_][]const []const u8{
        &.{ "--oci-layout", "layout", "--tag", "v1" },
        &.{ "--docker-archive", "oci.tar" },
        &.{ "--docker-archive", "legacy.tar", "--tag", "test:v1" },
    }) |source| {
        var args: std.ArrayList([:0]const u8) = .empty;
        try args.appendSlice(arena, &.{ try arena.dupeZ(u8, source[0]), try path(arena, base, source[1]) });
        for (source[2..]) |a| try args.append(arena, try arena.dupeZ(u8, a));
        try args.appendSlice(arena, &.{ "--kernel", try path(arena, base, "Image"), "--out", try path(arena, base, "out") });
        var o = try parseArgs(args.items);
        o.cache = try path(arena, base, "cache");
        log = .fixed(&log_buffer);
        var t = try image.tree.Tree.init(arena);
        const r = try ociTree(gpa, arena, io, o, &t, &log);
        try std.testing.expectEqualStrings("/bin/hello", r.entrypoint[0]);
        try std.testing.expectEqualStrings("world", r.cmd[0]);
        try std.testing.expectEqual(1000, r.uid);
        try std.testing.expectEqualStrings("/work", r.cwd);
        try std.testing.expect(t.lookup("work") != null);
        try std.testing.expect(t.lookup("bin/hello") != null);
        try std.testing.expectEqual(null, t.lookup("gone"));
        try std.testing.expectEqual(1, t.lookup("opq").?.children.items.len);
        try std.testing.expectEqual(1000, t.lookup("opq/b").?.uid);
        try std.testing.expectEqual(0o1777, t.lookup("tmp").?.mode);
        try std.testing.expectEqualStrings("wasm-vm\n", t.lookup("etc/hostname").?.data.bytes);
    }
    try std.testing.expectError(error.TagNotFound, image.oci.fromLayout(arena, io, .openDir(try path(arena, base, "layout")), "v2", .{}));
    try std.testing.expectError(error.WrongPlatform, image.oci.fromLayout(arena, io, .openDir(try path(arena, base, "layout")), null, .{ .architecture = "amd64", .variant = "" }));

    // A layer that unpacks to more than it may (its 2 MiB of zeros are 2 KB compressed), and as
    // much as the user allows.
    for ([_][:0]const u8{ "1", "3" }) |max| {
        try tmp.dir.deleteTree(io, "cache");
        var o = try parseArgs(&.{ "--oci-layout", try path(arena, base, "bomb"), "--kernel", "k", "--out", "o", "--max-unpacked", max });
        o.cache = try path(arena, base, "cache");
        log = .fixed(&log_buffer);
        var t = try image.tree.Tree.init(arena);
        if (max[0] == '3') {
            _ = try ociTree(gpa, arena, io, o, &t, &log);
            break;
        }
        try std.testing.expectError(error.LayerTooLarge, ociTree(gpa, arena, io, o, &t, &log));
        try std.testing.expectEqualStrings("layer 1/2 (0.0 MiB) unpacks to more than the 1 MiB left for it: if you trust the image, allow more with --max-unpacked <MiB>\n", log.buffered());
    }

    // The whole image: vm.json and the initramfs's /container/.
    const o = try parseArgs(&.{ "--oci-layout", try path(arena, base, "layout"), "--kernel", try path(arena, base, "Image"), "--out", try path(arena, base, "out"), "--cache", try path(arena, base, "cache"), "--cmd", "[\"x\",\"y\"]" });
    log = .fixed(&log_buffer);
    try run(gpa, io, o, &log);
    const json = try tmp.dir.readFileAlloc(io, "out/vm.json", arena, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"initrd\":\"initrd\"") != null);
    const gz = try tmp.dir.readFileAlloc(io, "out/initrd", arena, .unlimited);
    var in: Io.Reader = .fixed(gz);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&in, .gzip, window);
    const cpio = try decompress.reader.allocRemaining(arena, .unlimited);
    for ([_][]const u8{ "container/entrypoint", "/bin/hello\x00", "container/cmd", "x\x00y\x00", "GREETING=hi\x00", "PATH=/bin\x00", "HOME=/home/app\x00", "container/cwd", "/work", "1000 1000\n" }) |want| {
        if (std.mem.indexOf(u8, cpio, want) == null) {
            std.debug.print("not in the initramfs: {s}\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
}

test "cidata: wasm-vm's vendor-data, unless the seed has its own" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect(std.mem.startsWith(u8, vendor_data, "#cloud-config\n"));
    try std.testing.expect(std.mem.indexOf(u8, vendor_data, "\nbootcmd:\n  - |\n    #!/bin/sh\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, vendor_data, "\n    ca=/sys/firmware/devicetree/base/chosen/wasm-vm,fetch-ca\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, vendor_data, "\n    exit 0\n"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = "user-data", .data = "#cloud-config\n" });
    var vendor = false;
    const with = try cidataDisk(gpa, io, base, 128 << 10, &vendor);
    defer gpa.free(with);
    try std.testing.expect(vendor);
    try std.testing.expect(std.mem.indexOf(u8, with, vendor_data) != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor-data", .data = "#cloud-config\n{}\n" });
    const own = try cidataDisk(gpa, io, base, 128 << 10, &vendor);
    defer gpa.free(own);
    try std.testing.expect(!vendor);
    try std.testing.expect(std.mem.indexOf(u8, own, "wasm-vm,fetch-ca") == null);
}
