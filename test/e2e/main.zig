//! `zig build e2e`: the page end to end in headless Chrome.
//!
//! Starts `wasm-vm serve` (the page and an image) and `wasm-vm wisp` (a fresh token, the default
//! egress policy), launches Chrome (or Chromium) on a fresh profile, and drives it over the
//! DevTools protocol (cdp.zig, on src/websocket/client.zig) through these scenarios, in this order
//! (`--only` picks some; each runs alone too, on a page of its own when the one before isn't
//! what it needs; every page but prebuilt's boots, with ?fresh=1):
//!   prebuilt  first, on the fresh profile: the page with no options resumes the image's prebuilt
//!             boot snapshot (image/boot-snapshot.json, from `--boot-snapshot`), the guest's clock
//!             is the host's, and a second visit (after #reset) reads other random bytes from
//!             /dev/urandom than the first (the VM generation ID). Skipped where the image has none.
//!   boot      the page with `#wisp=`: the shell prompt, `uname -a`, http:// and https://example.com
//!             with `wget` in the guest
//!   ports     a port of the Wisp server (`--publish`, `&publish=`): an HTTP request to it from this
//!             machine is answered by a server in the guest, and reset once nothing listens there
//!   apk       the demo's apk database: `apk update`, every package of /etc/apk/world installed
//!             (`apk info -e`), `apk add less` installs only less, `apk audit --system` (also
//!             with `--check-permissions`, owners and modes, on the disk: /bin/bbsuid's 4111) and
//!             `apk fix` find nothing to do
//!   overlay   a file written and synced, the page reloaded (it asks first: beforeunload,
//!             answered "leave"): the file is still there (the disk overlay in OPFS)
//!             First the status line's disk light: it goes on as `dd` reads the disk, and off after it
//!   input     keys typed into the terminal while every vCPU is busy (`yes`): their echoes are back
//!             well before a run slice's 20 ms are over (web/worker.js inputSent)
//!   microphone  the guest records (`arecord`) from the browser's fake microphone, which beeps: silence, on
//!             time, and the browser isn't asked, until the header's "Mic" is clicked; then it isn't
//!             silent; another click stops the track and leaves nothing in the ring, and the guest has
//!             silence again. Skipped where the image has no arecord
//!   full      the browser's storage full (a file of ballast in OPFS, the origin's quota lowered over
//!             DevTools) while the guest writes: the machine pauses with the page's card, a Retry
//!             without room says so, and once the ballast is gone Retry goes on: the file is whole,
//!             also after a reload, and the guest's kernel saw no error
//!   reboot    a file written and synced, `reboot`: the machine starts again in the same tab
//!             (window.vmBoots), at a prompt with the file there, unsigned PC, the network up
//!             again; `poweroff`, then the "Power on" button: the same
//!   agent     the image's QEMU guest agent: the page shows the address the guest has (window.vmAgent,
//!             the bar), its "Guest" panel runs `uname -m` there and copies a file to the guest and back,
//!             and "Power off" while a command runs in the shell shuts the guest down through
//!             the agent alone; after "Power on" the agent answers again
//!   power     the "Power off" button while a command runs in the shell and no agent does: the power button
//!             alone shuts the guest down (no command from the page), and after "Power on" a file
//!             written just before, not synced, is there
//!   snapshot  a shell variable and a file, a snapshot (`window.vmSnapshot.take()`), a file written
//!             after it; `?resume=1`: the variable is back, the later file is gone, and a file written
//!             then is there after a reload; the guest's clock
//!             catches up with the time the snapshot sat (`date` is the host's again); the same
//!             as another engine build's; and as one's with another layout, which the page refuses,
//!             offering "Restore the disk only": a boot with the disk as it was. Then automatic
//!             snapshots, chosen in the Snapshots panel, taken every few seconds instead of every hour
//!             (window.vmAutoSnapshots): one once something changed, none while nothing does, the
//!             older one goes, but not once it has a name; and a reload boots, with no offer to resume one
//!   pause     "Pause": the vCPUs' instruction count stands still, also once the tab was hidden and shown
//!             again ("Power off" and "Reboot" say why they can't), "Resume": it grows. Then a shell
//!             variable and "Suspend": the machine is off, the page reloaded, with nothing in its URL
//!             about it, has the same shell, and the saved state is gone once it ran on. Force off while
//!             a snapshot is taken: that ends, and the machine takes another after "Power on". Off, it
//!             takes one of the disk only, which gets a name in the Snapshots panel; "Restore disk only"
//!             there brings a file back as it was, saving the state before that when asked; and back and
//!             forth between that one and another branch, each with its own files
//!   vms       a file in the image's default VM (the page's ?image=) and another in a second VM of
//!             the same image (window.vmVms.create, ?vm=<id>), which starts from the image's disk:
//!             after reloads each has its own only, both in OPFS; then the start page in another tab
//!             lists the first as running there and refuses to delete it, renames the second one and
//!             deletes it, and its files are gone
//!   file      a raw disk image of this machine (made from the image: a FAT partition with its
//!             kernel and initrd, and its disk), dropped on the start page, which makes a VM that
//!             reads the file: a file written there is there after a reload, and the image is as it
//!             was; one byte more in it, and the page refuses it. The same disk as a qcow2 image
//!             boots too. Picked with the file input, it is
//!             copied into the browser, and deleting the VM removes the copy
//!   disks     the start page adds a blank disk of 1 GiB to a VM that is off: in the guest it's
//!             /dev/vdb, with a serial number of its own, and a filesystem and a file on it are there
//!             after a reload; then the start page enlarges the VM's first disk, and resize2fs grows
//!             the filesystem on it. (mkfs.ext4 and resize2fs come with apk unless the image has them.)
//!   iso       a small ISO 9660 image with the image's system on it, dropped on the start page: it makes
//!             a new machine with a blank disk, or goes into a VM that is off, which starts from it:
//!             the guest mounts it, its files have the hashes they were written with, and nothing can be
//!             written to it.
//!             A snapshot with it goes on reading it. While the machine runs, the page doesn't eject it as
//!             long as it's mounted; the guest ejects it, the page inserts another one, and that mounts.
//!             Ejected, the snapshot's resume says which file it wants, and a boot has an empty drive. Inserted as a copy, which goes with the VM; after a
//!             reboot "Start from the disk" does that, with the CD still in it
//!   export    a file in a VM, exported on the start page: its disk as a qcow2 image, through a save
//!             dialog that gives a file of OPFS (headless Chrome has none), which has the file's text,
//!             and the whole VM as a download, which the service worker streams. The VM deleted, the
//!             downloaded file dropped on the start page: the machine it makes has the file, and
//!             no shared folder, though its address doesn't say so, and what it copies after a key on
//!             the display waits behind the Clipboard button
//!   share     `#share=opfs:<a fresh dir>`: the page adds a file to the shared folder (as "Files"
//!             and a drop do, web/sharefiles.js), the guest reads it where the demo mounts the share
//!             (9p, /root/share) and writes one, which the page then lists and reads. A folder dropped
//!             on the page is in the guest with the same hashes; dropped again the page asks about
//!             the files that are there; and its download, a tar, is unpacked by the guest's own tar,
//!             with the mode and the link the guest gave it. Two more folders, added in "Files" while
//!             the machine runs: one read-only, one removed while a file of it is open
//!   sound     the guest plays a sine of 4 s (`aplay`, a WAV file the page put into the shared folder) on
//!             its sound card (virtio-snd): that takes 4 s, the page plays it along, and what it plays
//!             is the sine, not silence; the header has the volume, and "Mute" mutes. Skipped where the
//!             image has no aplay
//!   display   `#display=1`: fbcon on virtio-gpu, the canvas shows text, keys typed on the canvas
//!             reach tty1's shell (a command there writes to the serial console) and redraw it.
//!             What the guest writes to the clipboard's port before anything is done on the display
//!             waits behind the Clipboard button, after those keys it's on the browser's clipboard.
//!             The "Keys" menu's Ctrl+Alt+F2 switches the guest to its second console and back.
//!             "Screenshot" copies a PNG of the mode's size that isn't blank, or the console's text, and
//!             the header has room for all of its buttons at any width. The "View" menu shows the
//!             screen twice as large, as it is (100 %) and gives it the window's size, and each time a
//!             click reaches the guest at the pixel it was on. Then the page at 3840x2160.
//!             On an image with a desktop (the desktop demo's /etc/init.d/desktop): the desktop
//!             comes up by itself instead (window.vmDesktop: Weston's clipboard module said so, or
//!             with `--desktop xfce` XFCE's wasmvm-x11-agent), its terminal (weston-terminal,
//!             xfce4-terminal) runs, its window is on the canvas, and keys typed on the canvas reach
//!             its shell (on XFCE the "Keys" menu's Alt+Tab also goes back from a second window to
//!             the first); then the page with `#desktop=0` alone (the image's own display, vm.json's
//!             "display"): no desktop, and tty1 as above
//!   link      a link that names another site's image and a folder of the visitor's: the page asks
//!             first, with Cancel focused, having asked that site for nothing, and Cancel starts
//!             nothing; a link with #reset asks too, and Cancel keeps the disk writes and snapshots;
//!             the site's own image doesn't ask, nor does the start page's Start. (The
//!             other scenarios' pages have window.vmLinkAllowed, web/main.js: nobody is there to
//!             answer about their Wisp server and folder.)
//!   smp8      the most vCPUs, 8 (?smp=8, whatever --smp says), on each engine (?mem=32, then
//!             ?mem=64): the prompt, `nproc` and the online CPUs, CPU 7 offline and back, then 8
//!             shell loops at once, one pinned to each CPU (a cgroup's cpuset): every loop ends on
//!             its CPU, every CPU's time in /proc/stat and every vCPU worker's instruction count grows
//!   bigram    6 GiB of RAM (?ram=6144, whatever --mem says: that takes engine64): 5 GiB of files in
//!             a tmpfs, no two pages at the same place in two of them alike, have the checksum they
//!             should; a snapshot, and with ?resume=1 they have it again. Without `--only` it runs
//!             with --mem 64 only, and where 12 GiB of memory are free
//! In all of them, whatever the page's Content-Security-Policy blocks in the page or a worker (a
//! securitypolicyviolation event) is a failure.
//! A failure exits 1, after the guest's output, the page's status line and the servers' and the
//! browser's logs.
//!
//! `--record <file>` runs no scenario: it boots the page without a network (with `#display=1`
//! too for `--record-display`, and `&desktop=<name>` for `--desktop <name>`) and writes the
//! image's boot set at the shell prompt (with a desktop that starts by itself: once it's up, with
//! its terminal) to <file>
//! (`window.vmBootChunks()`: the chunks the boot read, in order, as the page's prefetch wants
//! its boot-chunks.json; build/site.sh records the demos' with it). `--boot-snapshot <dir>` runs
//! none either: it boots the page (?fresh=1, ?smp= and ?mem= as given, no network) to the shell
//! prompt, takes a snapshot and writes its export to <dir>/boot-snapshot.snapshot, and
//! <dir>/boot-snapshot.json with what the page needs to resume it by default: its ?mem=, ?smp=,
//! ?ram=, engine build, size and the boot's last output (build/site.sh makes the demos' with it).
//!
//!   e2e --wasm-vm <file> [--root <dir>] [--image <dir>] [--url <url>] [--oci <ref>] [--only <list>]
//!       [--part <n>/<m>] [--record <file> [--record-display]] [--desktop weston|xfce] [--boot-snapshot <dir>]
//!       [--mem 32|64] [--smp <n>] [--chrome <file>] [--timeout <s>] [--keep]
//!       [--serve-port <n>] [--wisp-port <n>] [--devtools-port <n>]
//!   --root     the page's directory for `wasm-vm serve` (default zig-out/web)
//!   --image    an image for `wasm-vm serve --image` (default: none, the page boots the root's image/)
//!   --url      the page at this URL instead (e.g. a plain static server): no `wasm-vm serve`;
//!              the site's directory (or its index.html, the start page) is its console.html
//!   --oci      boot this OCI image (`#oci=<ref>`, e.g. the site's own static registry) instead,
//!              with no network: `uname -a` and /etc/os-release are checked (no other scenario)
//!   --only     the scenarios to run, comma-separated (default: all of them)
//!   --part     the n-th of m parts of them (1/2 and 2/2 are all), for CI's parallel jobs
//!   --desktop  the desktop the display scenario (and --record-display) asks an image with
//!              desktops for (`&desktop=`; default: the image's, the desktop demo's Weston)
//!   --mem, --smp   ?mem= and ?smp= (default 32, 1)
//!   --chrome   the browser (default: $CHROME, else google-chrome, chromium, ... on the PATH);
//!              more flags in $CHROME_FLAGS (e.g. --no-sandbox where it has no sandbox)
//!   --timeout  for the whole run (default 900 s)
//!   --keep     keep the temporary directory (profile, token, logs)
//!   --serve-port, --wisp-port, --devtools-port   the servers' and the browser's ports (default 0:
//!              a free one each, picked by the system)

const std = @import("std");
const Io = std.Io;
const images = @import("image");
const cdp_ = @import("cdp.zig");
const iso = @import("iso.zig");
const Cdp = cdp_.Cdp;
const getString = cdp_.getString;

const usage =
    \\usage: e2e --wasm-vm <file> [--root <dir>] [--image <dir>] [--url <url>] [--oci <ref>]
    \\           [--only prebuilt,boot,ports,apk,overlay,full,reboot,agent,power,snapshot,pause,vms,file,disks,iso,export,share,display,sound,bigram,smp8,link,input,microphone] [--part <n>/<m>]
    \\           [--record <file> [--record-display]]
    \\           [--desktop weston|xfce]
    \\           [--boot-snapshot <dir>]
    \\           [--mem 32|64] [--smp <n>]
    \\           [--chrome <file>] [--timeout <s>] [--keep]
    \\           [--serve-port <n>] [--wisp-port <n>] [--devtools-port <n>]
    \\
;

pub const Scenario = enum { prebuilt, boot, ports, apk, overlay, full, reboot, agent, power, snapshot, pause, vms, file, disks, iso, @"export", share, display, sound, bigram, smp8, link, input, microphone };

/// The desktop demo's desktops (its /etc/init.d/desktop), and their first terminal's program.
pub const Desktop = enum {
    weston,
    xfce,

    fn terminal(d: Desktop) []const u8 {
        return switch (d) {
            .weston => "weston-terminal",
            .xfce => "xfce4-terminal",
        };
    }

    /// What to show of the guest when it doesn't come up.
    fn logs(d: Desktop) []const u8 {
        return switch (d) {
            .weston => "pgrep -l weston; cat /tmp/desktop.log /tmp/weston-terminal.log; tail -20 /tmp/weston.log",
            .xfce => "pgrep -l 'Xorg|xfce|xfwm'; cat /tmp/desktop.log /tmp/wasmvm-x11-agent.log; tail -30 /tmp/xfce.log; grep -E '\\((EE|WW)\\)' /tmp/Xorg.log",
        };
    }
};

const Options = struct {
    wasm_vm: []const u8 = "",
    root: []const u8 = "zig-out/web",
    image: ?[]const u8 = null,
    url: ?[]const u8 = null,
    oci: ?[]const u8 = null,
    only: std.EnumSet(Scenario) = .initFull(),
    only_given: bool = false,
    /// This part, counted from 0, of so many.
    part: struct { u8, u8 } = .{ 0, 1 },
    record: ?[]const u8 = null,
    record_display: bool = false,
    /// The display's desktop (`&desktop=`): Weston, the default, or XFCE.
    desktop: Desktop = .weston,
    boot_snapshot: ?[]const u8 = null,
    mem: []const u8 = "32",
    smp: u8 = 1,
    chrome: ?[]const u8 = null,
    timeout_s: u32 = 900,
    keep: bool = false,
    serve_port: u16 = 0,
    wisp_port: u16 = 0,
    devtools_port: u16 = 0,
};

fn parseArgs(args: []const [:0]const u8) error{InvalidArgs}!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (std.mem.eql(u8, flag, "--keep")) {
            o.keep = true;
            continue;
        }
        if (std.mem.eql(u8, flag, "--record-display")) {
            o.record_display = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.InvalidArgs;
        const value = args[i];
        if (std.mem.eql(u8, flag, "--wasm-vm")) {
            o.wasm_vm = value;
        } else if (std.mem.eql(u8, flag, "--root")) {
            o.root = value;
        } else if (std.mem.eql(u8, flag, "--image")) {
            o.image = if (value.len == 0) null else value;
        } else if (std.mem.eql(u8, flag, "--url")) {
            o.url = value;
        } else if (std.mem.eql(u8, flag, "--oci")) {
            o.oci = value;
        } else if (std.mem.eql(u8, flag, "--record")) {
            o.record = value;
        } else if (std.mem.eql(u8, flag, "--desktop")) {
            o.desktop = std.meta.stringToEnum(Desktop, value) orelse return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--boot-snapshot")) {
            o.boot_snapshot = value;
        } else if (std.mem.eql(u8, flag, "--only")) {
            o.only = .initEmpty();
            o.only_given = true;
            var it = std.mem.tokenizeScalar(u8, value, ',');
            while (it.next()) |name| o.only.insert(std.meta.stringToEnum(Scenario, name) orelse return error.InvalidArgs);
            if (o.only.count() == 0) return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--part")) {
            const n, const m = std.mem.cutScalar(u8, value, '/') orelse return error.InvalidArgs;
            const part = std.fmt.parseInt(u8, n, 10) catch return error.InvalidArgs;
            const parts = std.fmt.parseInt(u8, m, 10) catch return error.InvalidArgs;
            if (part < 1 or part > parts) return error.InvalidArgs;
            o.part = .{ part - 1, parts };
        } else if (std.mem.eql(u8, flag, "--mem")) {
            if (!std.mem.eql(u8, value, "32") and !std.mem.eql(u8, value, "64")) return error.InvalidArgs;
            o.mem = value;
        } else if (std.mem.eql(u8, flag, "--smp")) {
            o.smp = std.fmt.parseInt(u8, value, 10) catch return error.InvalidArgs;
            if (o.smp < 1 or o.smp > 8) return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--chrome")) {
            o.chrome = value;
        } else if (std.mem.eql(u8, flag, "--timeout")) {
            o.timeout_s = std.fmt.parseInt(u32, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--serve-port")) {
            o.serve_port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--wisp-port")) {
            o.wisp_port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--devtools-port")) {
            o.devtools_port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else return error.InvalidArgs;
    }
    if (o.wasm_vm.len == 0) return error.InvalidArgs;
    // An OCI image has its own checks, and no network.
    if (o.oci != null and (o.only_given or o.part[1] > 1)) return error.InvalidArgs;
    // A recording runs no scenario (and needs no network).
    if (o.record != null or o.boot_snapshot != null) {
        if (o.oci != null or o.only_given or o.part[1] > 1 or (o.record != null and o.boot_snapshot != null)) return error.InvalidArgs;
        o.only = .initEmpty();
    }
    if (o.record_display and o.record == null) return error.InvalidArgs;
    // Each part takes every m-th scenario: long ones next to each other go to different parts.
    var k: usize = 0;
    var it = o.only.iterator();
    while (it.next()) |scenario| : (k += 1) {
        if (k % o.part[1] != o.part[0]) o.only.remove(scenario);
    }
    if (o.part[1] > 1 and o.only.count() == 0) return error.InvalidArgs;
    return o;
}

/// What the run started, for the cleanup and the watchdog.
const Run = struct {
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    options: Options,
    t0: Io.Timestamp,
    /// The temporary directory: profile/, token, *.log.
    dir: []const u8,
    profile: []const u8,
    serve: ?std.process.Child = null,
    wisp: ?std.process.Child = null,
    chrome: ?std.process.Child = null,
    chrome_pid: std.atomic.Value(i32) = .init(0),
    /// The guest's output so far, and the page's last status line.
    output: std.ArrayList(u8) = .empty,
    status: std.ArrayList(u8) = .empty,
    /// The page (the console, console.html; without ?), the Wisp server's port and token, the
    /// shared directory's name.
    page_url: []const u8 = "",
    wisp_port: u16 = 0,
    /// The port of this machine that is the guest's port 8000 (`--publish`).
    guest_port: u16 = 0,
    token: []const u8 = "",
    share_dir: []const u8 = "",

    fn seconds(r: *const Run) f64 {
        const ns = r.t0.untilNow(r.io, .awake).nanoseconds;
        return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
    }

    fn log(r: *const Run, comptime format: []const u8, args: anytype) void {
        std.debug.print("[{d:6.1} s] " ++ format ++ "\n", .{r.seconds()} ++ args);
    }

    fn path(r: *const Run, buffer: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ r.dir, name }) catch unreachable;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const options = parseArgs(args[1..]) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };

    // A fresh temporary directory: the browser profile, the token and the logs.
    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const tmp = init.environ_map.get("TMPDIR") orelse "/tmp";
    const dir = try std.fmt.allocPrint(arena, "{s}/wasm-vm-e2e-{x}", .{ tmp, &suffix });
    const profile = try std.fmt.allocPrint(arena, "{s}/profile", .{dir});
    try Io.Dir.cwd().createDirPath(io, profile);

    var run: Run = .{
        .io = io,
        .gpa = gpa,
        .env = init.environ_map,
        .options = options,
        .t0 = .now(io, .awake),
        .dir = dir,
        .profile = profile,
    };
    defer run.output.deinit(gpa);
    defer run.status.deinit(gpa);
    const watchdog = try std.Thread.spawn(.{}, watch, .{&run});
    watchdog.detach();

    const ok = if (e2e(&run)) true else |err| failed: {
        run.log("FAIL: {t}", .{err});
        break :failed false;
    };
    stopAll(&run);
    if (!ok) dumpLogs(&run);
    if (options.keep or !ok) {
        run.log("kept {s}", .{dir});
    } else {
        Io.Dir.cwd().deleteTree(io, dir) catch |err| run.log("removing {s}: {t}", .{ dir, err });
    }
    run.log("{s}", .{if (ok) "e2e passed" else "e2e FAILED"});
    return if (ok) 0 else 1;
}

/// Kills everything after `--timeout` seconds, and exits.
fn watch(run: *Run) void {
    run.io.sleep(.fromSeconds(run.options.timeout_s), .awake) catch return;
    run.log("FAIL: timeout after {d} s; the guest's output so far:\n{s}\nstatus: {s}", .{
        run.options.timeout_s, tail(run.output.items, 3000), run.status.items,
    });
    const pid = run.chrome_pid.load(.monotonic);
    if (pid != 0) std.posix.kill(pid, .KILL) catch {};
    inline for (.{ "serve", "wisp" }) |name| {
        if (@field(run, name)) |c| if (c.id) |id| std.posix.kill(id, .KILL) catch {};
    }
    dumpLogs(run);
    std.process.exit(1);
}

/// The console of the site at `url`: a directory's (its path ends in `/`) or index.html's (the start
/// page, which sends a URL with options there too) is its console.html; any other page is itself.
fn consoleUrl(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    const end = std.mem.findAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];
    const scheme = (std.mem.find(u8, path, "://") orelse return url) + 3;
    if (std.mem.findScalarPos(u8, path, scheme, '/') == null) return std.fmt.allocPrint(arena, "{s}/console.html{s}", .{ path, url[end..] });
    if (std.mem.endsWith(u8, path, "/")) return std.fmt.allocPrint(arena, "{s}console.html{s}", .{ path, url[end..] });
    if (std.mem.endsWith(u8, path, "/index.html")) return std.fmt.allocPrint(arena, "{s}console.html{s}", .{ path[0 .. path.len - "index.html".len], url[end..] });
    return url;
}

test consoleUrl {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "http://127.0.0.1:8940/", "http://127.0.0.1:8940/console.html" },
        .{ "http://127.0.0.1:8940", "http://127.0.0.1:8940/console.html" },
        .{ "http://127.0.0.1:8940/?image=desktop/", "http://127.0.0.1:8940/console.html?image=desktop/" },
        .{ "https://x.github.io/wasm-vm/index.html#wisp=ws://a/", "https://x.github.io/wasm-vm/console.html#wisp=ws://a/" },
        .{ "http://h/console.html?image=/image/", "http://h/console.html?image=/image/" },
        .{ "http://h/other.html", "http://h/other.html" },
    }) |case| try std.testing.expectEqualStrings(case[1], try consoleUrl(arena, case[0]));
}

/// A fresh random name: `<prefix>` and 16 hex digits.
fn randomName(run: *Run, arena: std.mem.Allocator, prefix: []const u8) ![]const u8 {
    var bytes: [8]u8 = undefined;
    run.io.random(&bytes);
    return std.fmt.allocPrint(arena, "{s}{x}", .{ prefix, &bytes });
}

fn e2e(run: *Run) !void {
    const io = run.io;
    const gpa = run.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [4096]u8 = undefined;

    // The token, for `wasm-vm wisp --token-file` and the page's #wisp=.
    var token_bytes: [24]u8 = undefined;
    io.random(&token_bytes);
    run.token = try std.fmt.allocPrint(arena, "{x}", .{&token_bytes});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = run.path(&buffer, "token"), .data = run.token });
    run.share_dir = try randomName(run, arena, "e2e-");

    if (run.options.url) |url| {
        run.page_url = try consoleUrl(arena, url);
    } else {
        const port = if (run.options.serve_port != 0) run.options.serve_port else try freePort(io);
        const port_text = try std.fmt.allocPrint(arena, "{d}", .{port});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ run.options.wasm_vm, "serve", "--root", run.options.root, "--port", port_text });
        if (run.options.image) |image| try argv.appendSlice(arena, &.{ "--image", image });
        run.serve = try spawnLogged(run, argv.items, "serve.log");
        try waitListening(run, port, "wasm-vm serve");
        run.page_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/console.html{s}", .{ port, if (run.options.image != null) "?image=/image/" else "" });
        run.log("wasm-vm serve: {s} on port {d}{s}{s}", .{ run.options.root, port, if (run.options.image != null) ", image " else "", run.options.image orelse "" });
    }
    // The network, for the scenarios on a page with #wisp= (not an OCI image: its /init
    // configures none).
    const only = run.options.only;
    if (run.options.oci == null and (only.contains(.boot) or only.contains(.ports) or only.contains(.apk) or only.contains(.overlay) or only.contains(.full) or only.contains(.reboot) or only.contains(.agent) or only.contains(.snapshot) or only.contains(.disks))) {
        run.wisp_port = if (run.options.wisp_port != 0) run.options.wisp_port else try freePort(io);
        const wisp_port_text = try std.fmt.allocPrint(arena, "{d}", .{run.wisp_port});
        run.guest_port = try freePort(io);
        const published = try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{run.guest_port});
        run.wisp = try spawnLogged(run, &.{ run.options.wasm_vm, "wisp", "--token-file", try arena.dupe(u8, run.path(&buffer, "token")), "--port", wisp_port_text, "--publish", published }, "wisp.log");
        try waitListening(run, run.wisp_port, "wasm-vm wisp");
        run.log("wasm-vm wisp: port {d}, a token, the default policy", .{run.wisp_port});
    }

    // The browser, on the fresh profile; it tells its DevTools port in DevToolsActivePort.
    const chrome = try findChrome(run, arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        chrome,                                                                                     "--headless=new",
        try std.fmt.allocPrint(arena, "--remote-debugging-port={d}", .{run.options.devtools_port}), try std.fmt.allocPrint(arena, "--user-data-dir={s}", .{run.profile}),
        "--no-first-run",                                                                           "--no-default-browser-check",
        "--disable-background-timer-throttling",                                                    "--disable-renderer-backgrounding",
        "--disable-backgrounding-occluded-windows",
        // A page from the internet (--url https://...) may connect to the Wisp server on
        // 127.0.0.1 without the local network access prompt, which nobody answers here.
                                                        "--disable-features=LocalNetworkAccessChecks",
        // WebGL without a GPU, drawn by the CPU: the display uses it, as it does for the visitors, and
        // Chrome doesn't fall back to it by itself any more.
        "--enable-unsafe-swiftshader",
        // A microphone that beeps, which the page may have without the browser's question.
                                                                     "--use-fake-device-for-media-stream",
        "--use-fake-ui-for-media-stream",
        // Room for the display's 1024x768 canvas above the terminal.
                                                                  "--window-size=1280,1200",
    });
    if (run.env.get("CHROME_FLAGS")) |flags| {
        var it = std.mem.tokenizeAny(u8, flags, " \t");
        while (it.next()) |flag| try argv.append(arena, flag);
    }
    try argv.append(arena, "about:blank");
    run.chrome = try spawnLogged(run, argv.items, "chrome.log");
    run.chrome_pid.store(run.chrome.?.id.?, .monotonic);
    const port, const ws_path = try devToolsPort(run, arena);

    var cdp: Cdp = undefined;
    try cdp.connect(gpa, io, port, ws_path);
    defer cdp.close();
    const version = try cdp.call(arena, null, "Browser.getVersion", .{});
    run.log("browser: {s} ({s})", .{ getString(version, "product") orelse "?", chrome });

    const target = try cdp.call(arena, null, "Target.createTarget", .{ .url = "about:blank" });
    const target_id = getString(target, "targetId") orelse return error.BadAnswer;
    const attached = try cdp.call(arena, null, "Target.attachToTarget", .{ .targetId = target_id, .flatten = true });
    const session = try gpa.dupe(u8, getString(attached, "sessionId") orelse return error.BadAnswer);
    defer gpa.free(session);
    // (The page asks before it is left while a machine runs: Cdp answers, and needs Page's events.)
    _ = try cdp.call(arena, session, "Page.enable", struct {}{});
    try cdp.watchPolicy(arena, session);

    var page: Page = .{ .run = run, .cdp = &cdp, .session = session };
    defer page.stop_reason.deinit(gpa);
    try page.allowLinks(arena, true);
    if (run.options.oci != null) {
        try ociBoot(&page, arena);
    } else if (run.options.record) |file| {
        try record(&page, arena, file);
    } else if (run.options.boot_snapshot) |dir_path| {
        try bootSnapshot(&page, arena, dir_path);
    } else {
        // Every scenario asked for, even after one failed (on a fresh page then).
        var failed: usize = 0;
        var passed: std.ArrayList(u8) = .empty;
        for (std.enums.values(Scenario)) |scenario| {
            if (!only.contains(scenario)) continue;
            const t0 = run.seconds();
            const wisp_from = logSize(run, "wisp.log");
            run.log("== {t}", .{scenario});
            const result: anyerror!void = switch (scenario) {
                .prebuilt => prebuilt(&page, arena),
                .boot => boot(&page, arena),
                .ports => ports(&page, arena),
                .apk => apk(&page, arena),
                .overlay => overlay(&page, arena),
                .input => busyInput(&page, arena),
                .full => storageFull(&page, arena),
                .reboot => reboot(&page, arena),
                .agent => agent(&page, arena),
                .power => power(&page, arena),
                .snapshot => snapshot(&page, arena),
                .pause => pauseSuspend(&page, arena),
                .vms => vms(&page, arena),
                .file => diskFile(&page, arena),
                .disks => disks(&page, arena),
                .iso => cdImage(&page, arena),
                .@"export" => exportImport(&page, arena),
                .share => share(&page, arena),
                .sound => sound(&page, arena),
                .microphone => microphone(&page, arena),
                .display => display(&page, arena),
                .link => link(&page, arena),
                .smp8 => smp8(&page, arena),
                .bigram => bigRam(&page, arena),
            };
            if (if (result) page.checkPolicy(arena) else |err| err) {
                run.log("ok: scenario {t} in {d:.1} s", .{ scenario, run.seconds() - t0 });
                try passed.print(arena, " {t}", .{scenario});
            } else |err| {
                run.log("FAIL: scenario {t}: {t}, after {d:.1} s; the guest's output (last 2000 bytes):\n{s}\nstatus: {s}", .{
                    scenario, err, run.seconds() - t0, tail(run.output.items, 2000), run.status.items,
                });
                // (Only the end of the whole log is printed after the run: other scenarios' by then.)
                printLog(run, "wisp.log", wisp_from, 8000);
                failed += 1;
                page.kind = null;
                if (err == error.Timeout and run.seconds() + 120 > @as(f64, @floatFromInt(run.options.timeout_s))) break;
            }
        }
        run.log("scenarios passed:{s}", .{if (passed.items.len > 0) passed.items else " none"});
        if (failed > 0) return error.ScenarioFailed;
    }
    try page.checkPolicy(arena);
    _ = cdp.call(arena, null, "Browser.close", .{}) catch {};
}

/// What a page was opened for: the network (#wisp=), a shared directory, a display, a resumed
/// snapshot, an OCI image, 8 vCPUs.
const Kind = enum { net, share, display, desktop_off, display_4k, resumed, oci, plain, smp8, bigram };

/// A command for the guest's shell and what its output must (and must not) have.
const Check = struct {
    command: []const u8,
    expect: []const []const u8 = &.{},
    reject: []const []const u8 = &.{},
    timeout_s: u32 = 60,
    /// Log the whole output, not its first line.
    show: bool = false,
};

/// The page under test, polled over DevTools.
const Page = struct {
    run: *Run,
    cdp: *Cdp,
    session: []const u8,
    /// The script that keeps the page from asking about its URL (allowLinks), "" for none.
    allowed: []const u8 = "",
    /// What the page in the tab was opened for (null: nothing usable).
    kind: ?Kind = null,
    /// The page's performance.timeOrigin: a new one means the page was loaded again. `stale` is
    /// the one before a navigation, which doesn't count as the new page.
    origin: f64 = 0,
    stale: f64 = 0,
    status_text: []const u8 = "",
    service_worker: bool = false,
    resumed: bool = false,
    /// Set when the run ended (window.vmResult): an error, or the guest stopped.
    stopped: bool = false,
    stop_reason: std.ArrayList(u8) = .empty,
    /// Commands typed so far: each one's marker has its number.
    commands: usize = 0,
    /// When the page last reached its shell prompt after loading (run.seconds()).
    prompt_at: f64 = 0,
    /// How much of the page's output (a JavaScript string: UTF-16 code units, not the bytes of
    /// `run.output`) has been read.
    read: usize = 0,

    const Until = enum { prompt, marker, resumed };

    /// The page's URL for `kind`, with `extra` (`&name=value...`) after mem= and smp=; it boots
    /// (fresh=1: not the prebuilt boot snapshot).
    fn url(p: *Page, arena: std.mem.Allocator, kind: Kind, extra: []const u8) ![]const u8 {
        const run = p.run;
        const sep: []const u8 = if (std.mem.findScalar(u8, run.page_url, '?') != null) "&" else "?";
        const hash = switch (kind) {
            .net, .resumed => try std.fmt.allocPrint(arena, "#wisp=ws://127.0.0.1:{d}/&publish={d}:8000&token={s}", .{ run.wisp_port, run.guest_port, run.token }),
            .share => try std.fmt.allocPrint(arena, "#share=opfs:{s}", .{run.share_dir}),
            .display => switch (run.options.desktop) {
                .weston => "#display=1",
                .xfce => "#display=1&desktop=xfce",
            },
            // (The image's own display, vm.json's "display", without its desktop.)
            .desktop_off => "#desktop=0",
            .display_4k => "#display=3840x2160&desktop=0",
            .oci => try std.fmt.allocPrint(arena, "#oci={s}", .{run.options.oci.?}),
            .plain, .smp8, .bigram => "",
        };
        return std.fmt.allocPrint(arena, "{s}{s}mem={s}&smp={d}&fresh=1{s}{s}", .{ run.page_url, sep, run.options.mem, run.options.smp, extra, hash });
    }

    /// Opens `target` in the tab; the output starts over.
    fn navigate(p: *Page, arena: std.mem.Allocator, target: []const u8) !void {
        const run = p.run;
        run.log("opening {s}", .{try std.mem.replaceOwned(u8, arena, target, run.token, "<token>")});
        p.kind = null;
        // Through about:blank: the page before is gone (its workers too) before the new one
        // loads, and a URL that differs only in its fragment is loaded anew too.
        _ = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = "about:blank" });
        for (0..300) |_| {
            const blank = p.cdp.evaluate(arena, p.session, "location.href === 'about:blank' ? String(performance.timeOrigin) : ''") catch "";
            if (blank.len > 0) {
                p.origin = std.fmt.parseFloat(f64, blank) catch return error.BadAnswer;
                break;
            }
            try run.io.sleep(.fromMilliseconds(100), .awake);
        } else return error.PageFailed;
        const navigated = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = target });
        if (getString(navigated, "errorText")) |e| {
            run.log("FAIL: opening the page: {s}", .{e});
            return error.PageFailed;
        }
        p.restart();
    }

    /// Whether the pages opened from now on start what their URL says without asking (web/main.js
    /// askAboutLink).
    fn allowLinks(p: *Page, arena: std.mem.Allocator, on: bool) !void {
        if (on == (p.allowed.len > 0)) return;
        if (on) {
            const added = try p.cdp.call(arena, p.session, "Page.addScriptToEvaluateOnNewDocument", .{ .source = "window.vmLinkAllowed = true;" });
            p.allowed = getString(added, "identifier") orelse return error.BadAnswer;
        } else {
            _ = try p.cdp.call(arena, p.session, "Page.removeScriptToEvaluateOnNewDocument", .{ .identifier = p.allowed });
            p.allowed = "";
        }
    }

    /// Loads the page again.
    fn reload(p: *Page, arena: std.mem.Allocator) !void {
        p.run.log("reloading the page", .{});
        p.kind = null;
        _ = try p.cdp.call(arena, p.session, "Page.reload", .{ .ignoreCache = false });
        p.restart();
    }

    fn restart(p: *Page) void {
        p.stale = p.origin;
        p.origin = 0;
        p.read = 0;
        p.resumed = false;
        p.stopped = false;
        p.stop_reason.clearRetainingCapacity();
        p.run.output.clearRetainingCapacity();
    }

    /// A page for `kind` at its shell prompt: the one in the tab, or a new one.
    fn open(p: *Page, arena: std.mem.Allocator, kind: Kind) !void {
        if (p.kind == kind) return;
        try p.navigate(arena, try p.url(arena, kind, ""));
        try p.prompt();
        p.kind = kind;
    }

    /// Waits for the shell prompt of a page that boots.
    fn prompt(p: *Page) !void {
        const prompt_s = try p.waitFor(.prompt, 0, 240);
        p.prompt_at = prompt_s;
        p.run.log("shell prompt after {d:.1} s, {s} (isolated{s})", .{
            prompt_s,
            p.status_text,
            if (p.service_worker) " by the service worker" else " by the server's headers",
        });
        // How long the guest waited for the disk, and what the boot set's prefetch did.
        var arena_state: std.heap.ArenaAllocator = .init(p.run.gpa);
        defer arena_state.deinit();
        const disk = p.cdp.evaluate(arena_state.allocator(), p.session,
            \\(() => { const d = window.vmLive?.disk; return d ? `the guest waited ${(d.waitMs / 1000).toFixed(2)} s for the disk (${d.waits} times), ` +
            \\  `${d.fetches} chunks fetched, ${d.touched} read; prefetch: ${d.warm ? JSON.stringify({ ...d.warm, ms: Math.round(d.warm.ms) }) : 'none'}` : 'no disk'; })()
        ) catch "?";
        p.run.log("disk: {s}", .{disk});
    }

    /// Polls the page until the guest's output after `from` shows a shell prompt (or, for
    /// `.marker`, the marker `command` waits for; for `.resumed`, until the page resumed a
    /// snapshot); returns the seconds since the run started.
    fn waitFor(p: *Page, until: Until, from: usize, timeout_s: u32) !f64 {
        return p.waitForMarker(until, from, "", timeout_s);
    }

    fn waitForMarker(p: *Page, until: Until, from: usize, marker: []const u8, timeout_s: u32) !f64 {
        const run = p.run;
        const deadline = run.seconds() + @as(f64, @floatFromInt(timeout_s));
        var arena_state: std.heap.ArenaAllocator = .init(run.gpa);
        defer arena_state.deinit();
        // The status line changes a few times a second while the guest runs: logged when it says
        // something else than "running", and every 10 s.
        var last_status: std.ArrayList(u8) = .empty;
        defer last_status.deinit(run.gpa);
        var last_log: f64 = 0;
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            try p.pollOnce(arena_state.allocator());
            const running = std.mem.find(u8, run.status.items, " · running · ") != null;
            if (!std.mem.eql(u8, last_status.items, run.status.items) and (!running or run.seconds() - last_log >= 10)) {
                run.log("status: {s}", .{run.status.items});
                last_log = run.seconds();
                last_status.clearRetainingCapacity();
                try last_status.appendSlice(run.gpa, run.status.items);
            }
            if (p.stopped) {
                run.log("FAIL: the page stopped: {s}", .{p.stop_reason.items});
                return error.PageStopped;
            }
            const out = run.output.items[@min(from, run.output.items.len)..];
            switch (until) {
                .prompt => if (atPrompt(out)) return run.seconds(),
                .marker => if (std.mem.find(u8, out, marker)) |at| {
                    if (atPrompt(out[at..])) return run.seconds();
                },
                .resumed => if (p.resumed) return run.seconds(),
            }
            if (run.seconds() > deadline) {
                run.log("FAIL: no {s} within {d} s", .{ switch (until) {
                    .prompt => "shell prompt",
                    .marker => marker,
                    .resumed => "resumed snapshot",
                }, timeout_s });
                return error.Timeout;
            }
            try run.io.sleep(.fromMilliseconds(200), .awake);
        }
    }

    /// `poll`, but a page that isn't there yet (mostly a navigation, as the service worker's
    /// reload, between two polls) is no error.
    fn pollOnce(p: *Page, arena: std.mem.Allocator) !void {
        p.poll(arena) catch |err| switch (err) {
            error.Exception, error.CommandFailed, error.BadAnswer => {},
            else => return err,
        };
    }

    /// Fails if the page's Content-Security-Policy blocked something up to now.
    fn checkPolicy(p: *Page, arena: std.mem.Allocator) !void {
        // (The browser's messages up to an answer are read with it.)
        _ = try p.cdp.call(arena, p.session, "Runtime.evaluate", .{ .expression = "0" });
        const n = p.cdp.violation_len;
        if (n == 0) return;
        p.run.log("FAIL: the page's Content-Security-Policy: {s}", .{p.cdp.violation[0..n]});
        p.cdp.violation_len = 0;
        return error.PolicyViolation;
    }

    /// One look at the page: the new output, the status line, how it is isolated, whether it stopped.
    fn poll(p: *Page, arena: std.mem.Allocator) !void {
        const run = p.run;
        try p.checkPolicy(arena);
        const expression = try std.fmt.allocPrint(arena,
            \\(() => {{ const l = window.vmLive, r = window.vmResult, o = l?.output ?? r?.output ?? '';
            \\  return JSON.stringify({{ origin: performance.timeOrigin, isolated: self.crossOriginIsolated,
            \\    sw: !!navigator.serviceWorker?.controller, status: document.getElementById('status')?.textContent ?? '',
            \\    resumed: !!window.vmResumed, stopped: r ? String(r.error ?? r.reason ?? 'stopped') : null,
            \\    out: o.slice({d}), length: o.length }}); }})()
        , .{p.read});
        const text = try p.cdp.evaluate(arena, p.session, expression);
        const State = struct { origin: f64, isolated: bool, sw: bool, status: []const u8, resumed: bool, stopped: ?[]const u8, out: []const u8, length: usize };
        const state = std.json.parseFromSliceLeaky(State, arena, text, .{}) catch return error.BadAnswer;
        // The page before a navigation: not the one to look at.
        if (state.origin == p.stale) return;
        if (state.origin != p.origin) {
            // A new page: its output starts over.
            if (p.origin != 0) run.log("the page loaded again (isolated: {})", .{state.isolated});
            p.origin = state.origin;
            p.read = 0;
            run.output.clearRetainingCapacity();
            return;
        }
        try run.output.appendSlice(run.gpa, state.out);
        p.read = state.length;
        run.status.clearRetainingCapacity();
        try run.status.appendSlice(run.gpa, state.status);
        p.status_text = run.status.items;
        p.service_worker = state.sw;
        p.resumed = state.resumed;
        if (state.stopped) |why| {
            p.stopped = true;
            p.stop_reason.clearRetainingCapacity();
            try p.stop_reason.appendSlice(run.gpa, why);
        }
    }

    /// Types `command`, then waits for it to finish: an `echo` after it prints a marker that the
    /// typed line itself doesn't contain. Returns what the command printed, and how long it took.
    fn command(p: *Page, arena: std.mem.Allocator, text: []const u8, timeout_s: u32) !struct { []const u8, f64 } {
        const run = p.run;
        const n = p.commands;
        p.commands += 1;
        const from = run.output.items.len;
        const t0 = run.seconds();
        _ = try p.cdp.evaluate(arena, p.session, "document.querySelector('.xterm-helper-textarea')?.focus(), ''");
        const line = try std.fmt.allocPrint(arena, "{s}; echo e2e-done-$((1000 + {d}))\n", .{ text, n });
        const marker = try std.fmt.allocPrint(arena, "e2e-done-{d}", .{1000 + n});
        try p.cdp.typeText(arena, p.session, line);
        const t1 = try p.waitForMarker(.marker, from, marker, timeout_s);
        // What came after the echo of the typed line (which may wrap), up to the marker.
        const out = run.output.items[from..];
        const end = std.mem.find(u8, out, marker).?;
        const typed = std.mem.find(u8, out[0..end], std.mem.trimEnd(u8, line[line.len - 12 ..], "\n")) orelse 0;
        const start = if (std.mem.findScalarPos(u8, out[0..end], typed, '\n')) |nl| nl + 1 else 0;
        return .{ try arena.dupe(u8, out[start..end]), t1 - t0 };
    }

    /// Runs a check: the command, then its output against what it must and must not have.
    fn check(p: *Page, arena: std.mem.Allocator, c: Check) ![]const u8 {
        const run = p.run;
        const text, const s = try p.command(arena, c.command, c.timeout_s);
        for (c.expect) |e| if (std.mem.find(u8, text, e) == null) {
            run.log("FAIL: `{s}` printed no \"{s}\":\n{s}", .{ c.command, e, text });
            return error.CheckFailed;
        };
        for (c.reject) |e| if (std.mem.find(u8, text, e) != null) {
            run.log("FAIL: `{s}` printed \"{s}\":\n{s}", .{ c.command, e, text });
            return error.CheckFailed;
        };
        if (c.show) {
            run.log("ok: `{s}` in {d:.1} s:\n{s}", .{ c.command, s, std.mem.trimEnd(u8, text, "\r\n") });
        } else {
            const first_line = std.mem.trim(u8, text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], " \r");
            run.log("ok: `{s}` in {d:.1} s, {d} bytes: {s}{s}", .{
                c.command, s, text.len, first_line[0..@min(first_line.len, 100)], if (first_line.len > 100) "..." else "",
            });
        }
        return text;
    }

    /// The value of `expression` in the page (a string, or a promise of one).
    fn evaluate(p: *Page, arena: std.mem.Allocator, expression: []const u8) ![]const u8 {
        return p.cdp.evaluate(arena, p.session, expression) catch |err| {
            if (err == error.Exception) p.run.log("the page threw: {s}", .{p.cdp.lastError()});
            return err;
        };
    }

    /// Evaluates `expression` every 250 ms until it gives a string that isn't empty (exceptions
    /// count as not yet); null after `timeout_s`.
    fn waitEvaluate(p: *Page, arena: std.mem.Allocator, expression: []const u8, timeout_s: u32) !?[]const u8 {
        const run = p.run;
        const deadline = run.seconds() + @as(f64, @floatFromInt(timeout_s));
        while (true) {
            try p.pollOnce(arena);
            if (p.stopped) return error.PageStopped;
            if (p.cdp.evaluate(arena, p.session, expression)) |value| {
                if (value.len > 0) return value;
            } else |err| switch (err) {
                error.Exception, error.CommandFailed, error.BadAnswer => {},
                else => return err,
            }
            if (run.seconds() > deadline) return null;
            try run.io.sleep(.fromMilliseconds(250), .awake);
        }
    }

    /// waitEvaluate for a page that runs no machine (the start page).
    fn soon(p: *Page, arena: std.mem.Allocator, expression: []const u8, timeout_s: u32) !?[]const u8 {
        const deadline = p.run.seconds() + @as(f64, @floatFromInt(timeout_s));
        while (p.run.seconds() < deadline) {
            if (p.cdp.evaluate(arena, p.session, expression)) |value| {
                if (value.len > 0) return value;
            } else |err| if (err != error.Exception and err != error.CommandFailed and err != error.BadAnswer) return err;
            try p.run.io.sleep(.fromMilliseconds(250), .awake);
        }
        return null;
    }

    /// Waits until the guest's output after `from` has `text`.
    fn waitOutput(p: *Page, arena: std.mem.Allocator, from: usize, text: []const u8, timeout_s: u32) !f64 {
        const run = p.run;
        const deadline = run.seconds() + @as(f64, @floatFromInt(timeout_s));
        while (true) {
            try p.pollOnce(arena);
            if (p.stopped) return error.PageStopped;
            if (std.mem.find(u8, run.output.items[@min(from, run.output.items.len)..], text) != null) return run.seconds();
            if (run.seconds() > deadline) {
                run.log("FAIL: no \"{s}\" from the guest within {d} s", .{ text, timeout_s });
                return error.Timeout;
            }
            try run.io.sleep(.fromMilliseconds(200), .awake);
        }
    }
};

// ---- The scenarios.

/// `#oci=`: an OCI image boots, with its own checks.
fn ociBoot(p: *Page, arena: std.mem.Allocator) !void {
    try p.open(arena, .oci);
    const pulled = try p.evaluate(arena, "JSON.stringify(window.vmOci ?? null)");
    p.run.log("oci: {s}", .{pulled});
    _ = try p.check(arena, .{ .command = "uname -a", .expect = &.{ "Linux wasm-vm", "aarch64" } });
    _ = try p.check(arena, .{ .command = "cat /etc/os-release", .expect = &.{"NAME="} });
}

/// `--record`: the boot set at the prompt (the page's default devices, no network), to `file`.
fn record(p: *Page, arena: std.mem.Allocator, file: []const u8) !void {
    const run = p.run;
    try p.open(arena, if (run.options.record_display) .display else .plain);
    // A desktop that starts by itself: what it reads too, up to its terminal.
    if (run.options.record_display and try hasDesktop(p, arena)) {
        _ = try desktopUp(p, arena);
        try run.io.sleep(.fromSeconds(5), .awake);
    }
    const set = try p.evaluate(arena, "window.vmBootChunks()");
    const Set = struct { chunks: []const struct { u32, []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(Set, arena, set, .{}) catch {
        run.log("FAIL: the page's boot set isn't one: {s}", .{set[0..@min(set.len, 200)]});
        return error.BadAnswer;
    };
    if (parsed.chunks.len == 0) {
        run.log("FAIL: the boot read no chunk of the disk", .{});
        return error.BadAnswer;
    }
    try Io.Dir.cwd().writeFile(run.io, .{ .sub_path = file, .data = try std.fmt.allocPrint(arena, "{s}\n", .{set}) });
    run.log("recorded the boot set: {d} chunks, to {s}", .{ parsed.chunks.len, file });
}

/// `--boot-snapshot`: the page booted to its shell prompt (no network), a snapshot of it exported
/// to `dir`/boot-snapshot.snapshot, and `dir`/boot-snapshot.json (the page's web/main.js
/// prebuiltSnapshot reads it).
fn bootSnapshot(p: *Page, arena: std.mem.Allocator, dir_path: []const u8) !void {
    const run = p.run;
    try p.open(arena, .plain);
    // (What the boot started settles first: the overlay's compaction, the services.)
    try run.io.sleep(.fromSeconds(5), .awake);
    // What the terminal showed last (from a line's start, without the shell's size queries, which
    // the page's terminal would answer into the guest's input): before the command below.
    const output = try p.evaluate(arena,
        \\(() => { let o = (window.vmLive?.output ?? '').slice(-2000); const nl = o.indexOf('\n'); if (nl >= 0) o = o.slice(nl + 1);
        \\  return o.replace(/\x1b\[[0-9;?]*[tnc]/g, ''); })()
    );
    // The page cache out of the RAM (the snapshot is smaller; what the guest reads again comes
    // from the disk, fetched as it reads it), and the command out of the shell's history.
    _ = try p.check(arena, .{ .command = "sync; echo 3 > /proc/sys/vm/drop_caches; free -m; dd if=/dev/zero of=/dev/null bs=$(awk '/MemFree/ { print int($2 / 1024) - 48 }' /proc/meminfo)M count=1; history -c; free -m", .show = true, .timeout_s = 120 });
    try run.io.sleep(.fromSeconds(1), .awake);
    const taken = try p.evaluate(arena,
        \\window.vmSnapshot.take({ name: 'After the boot' }).then((m) => JSON.stringify({ id: m.id, bytes: m.bytes, mem: String(m.mem), smp: m.smp, ram: m.ram, engine: m.engine, state: m.state }))
    );
    const Taken = struct { id: []const u8, bytes: u64, mem: []const u8, smp: u32, ram: u32, engine: []const u8, state: struct { version: []const u8, format: u32, layout: []const u8 } };
    const meta = std.json.parseFromSliceLeaky(Taken, arena, taken, .{ .ignore_unknown_fields = true }) catch {
        run.log("FAIL: the snapshot's meta isn't one: {s}", .{taken});
        return error.BadAnswer;
    };
    run.log("snapshot {s}: {d} bytes, mem={s} smp={d} ram={d}", .{ meta.id, meta.bytes, meta.mem, meta.smp, meta.ram });
    // The export, from the page in base64 pieces.
    const size_text = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\window.vmSnapshot.exportBlob('{s}').then((b) => {{ window.e2eExport = b; return String(b.size); }})
    , .{meta.id}));
    const size = std.fmt.parseInt(usize, size_text, 10) catch return error.BadAnswer;
    const bytes = try arena.alloc(u8, size);
    const piece = 4 << 20;
    var at: usize = 0;
    while (at < size) : (at += piece) {
        const b64 = try p.evaluate(arena, try std.fmt.allocPrint(arena,
            \\(async () => {{ const b = new Uint8Array(await window.e2eExport.slice({d}, {d}).arrayBuffer()); let s = '';
            \\  for (let i = 0; i < b.length; i += 32768) s += String.fromCharCode.apply(null, b.subarray(i, i + 32768)); return btoa(s); }})()
        , .{ at, at + piece }));
        const n = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.BadAnswer;
        if (n != @min(piece, size - at)) return error.BadAnswer;
        std.base64.standard.Decoder.decode(bytes[at..][0..n], b64) catch return error.BadAnswer;
    }
    const file = "boot-snapshot.snapshot";
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .file = file,
        .bytes = size,
        .mem = meta.mem,
        .smp = meta.smp,
        .ram = meta.ram,
        .engine = meta.engine,
        .state = meta.state,
        .output = output,
    }, .{});
    var buffer: [4096]u8 = undefined;
    const cwd = Io.Dir.cwd();
    try cwd.writeFile(run.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ dir_path, file }), .data = bytes });
    try cwd.writeFile(run.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "{s}/boot-snapshot.json", .{dir_path}), .data = try std.fmt.allocPrint(arena, "{s}\n", .{json}) });
    run.log("boot snapshot: {d} bytes, to {s}/{s} and boot-snapshot.json", .{ size, dir_path, file });
}

/// The page with no options on the fresh profile resumes the image's prebuilt boot snapshot (if it
/// has one), its clock is the host's, and a second visit's guest has other random numbers.
fn prebuilt(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    var urandom: [2][]const u8 = undefined;
    for (0..2) |visit| {
        const t0 = run.seconds();
        // The second visit: #reset discards the first's snapshot and disk writes, so it's a first visit again.
        try p.navigate(arena, if (visit == 0) run.page_url else try std.fmt.allocPrint(arena, "{s}#reset", .{run.page_url}));
        const state = try p.waitEvaluate(arena, "window.vmPrebuilt ? JSON.stringify({ ...window.vmPrebuilt, output: undefined }) : ''", 120) orelse {
            run.log("FAIL: the page didn't say whether it resumes a prebuilt boot snapshot", .{});
            return error.CheckFailed;
        };
        if (std.mem.find(u8, state, "\"state\":\"none\"") != null) {
            run.log("skipped: the image has no prebuilt boot snapshot ({s})", .{state});
            p.kind = null;
            return;
        }
        if (std.mem.find(u8, state, "\"state\":\"resumed\"") == null) {
            run.log("FAIL: the fresh profile didn't take the prebuilt boot snapshot: {s}", .{state});
            return error.CheckFailed;
        }
        const resumed_s = try p.waitFor(.resumed, 0, 120);
        p.kind = .plain;
        run.log("visit {d}: resumed the prebuilt boot snapshot {d:.1} s after the navigation: {s}; {s}", .{
            visit + 1, resumed_s - t0, state, try p.evaluate(arena, "JSON.stringify(window.vmResumed)"),
        });
        const text = try p.check(arena, .{ .command = "echo rnd=$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \\n')", .expect = &.{"rnd="} });
        const at = std.mem.find(u8, text, "rnd=").? + 4;
        urandom[visit] = std.mem.trim(u8, text[at..][0..@min(32, text.len - at)], " \r\n");
        run.log("ok: prompt {d:.1} s after the navigation; /dev/urandom: {s}", .{ run.seconds() - t0, urandom[visit] });
        try guestClock(p, arena);
        // The kernel saw the VM generation ID change once: the resume's interrupt.
        _ = try p.check(arena, .{ .command = "awk -v n=$(nproc) '/vmgenid/ { s = 0; for (i = 2; i <= n + 1; i++) s += $i; print \"vmgenid-irqs=\" s, $NF, $(NF - 1) }' /proc/interrupts", .expect = &.{"vmgenid-irqs=1 vmgenid Edge"} });
    }
    if (std.mem.eql(u8, urandom[0], urandom[1])) {
        run.log("FAIL: both visits read the same bytes from /dev/urandom: {s}", .{urandom[0]});
        return error.CheckFailed;
    }
    run.log("ok: the two visits' guests read different random bytes", .{});
    // The next scenarios start from no snapshots (their ?resume=1 is their own).
    _ = try p.evaluate(arena, "window.vmSnapshot.list().then((l) => Promise.all(l.map((m) => window.vmSnapshot.remove(m.id)))).then(() => '')");
}

/// The guest's `date` against the host's clock: within 3 s.
fn guestClock(p: *Page, arena: std.mem.Allocator) !void {
    const text = try p.check(arena, .{ .command = "echo guest-time=$(date +%s)", .expect = &.{"guest-time="} });
    const host = try std.fmt.parseFloat(f64, try p.evaluate(arena, "String(Date.now() / 1000)"));
    const at = std.mem.find(u8, text, "guest-time=").? + "guest-time=".len;
    var end = at;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    const guest: f64 = @floatFromInt(std.fmt.parseInt(u64, text[at..end], 10) catch 0);
    // (`date +%s` truncates: up to a second behind, and the command takes a moment.)
    if (@abs(guest - host) > 3) {
        p.run.log("FAIL: the guest's clock is {d:.1} s off the host's after the resume", .{guest - host});
        return error.CheckFailed;
    }
    p.run.log("ok: the guest's clock is {d:.1} s off the host's after the resume", .{guest - host});
}

fn boot(p: *Page, arena: std.mem.Allocator) !void {
    try p.open(arena, .net);
    _ = try p.check(arena, .{ .command = "uname -a", .expect = &.{ "Linux wasm-vm", "aarch64" } });
    _ = try p.check(arena, .{ .command = "wget -qO- http://example.com", .expect = &.{"Example Domain"}, .timeout_s = 90 });
    _ = try p.check(arena, .{ .command = "wget -qO- https://example.com", .expect = &.{"Example Domain"}, .timeout_s = 90 });
    // The page says so too: the bar's network state, and the connection in its event log.
    const said = "document.getElementById('net-state').textContent === 'net: wisp' && " ++
        "window.vmLog().some((e) => e.source === 'wisp' && /^connected to /.test(e.text)) ? 'yes' : ''";
    if (try p.waitEvaluate(arena, said, 30) == null) {
        p.run.log("FAIL: the bar or the event log doesn't show the Wisp connection: {s}", .{try p.evaluate(arena, "JSON.stringify({ bar: document.getElementById('net-state').textContent, log: window.vmLog?.() })")});
        return error.CheckFailed;
    }
}

/// A port of the Wisp server's machine (this one) is the guest's port 8000 (web/forward.js).
fn ports(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .net);
    const said = "(window.vmLog().find((e) => e.source === 'ports' && /leads to the guest/.test(e.text)) ?? {}).text ?? ''";
    const listening = try p.waitEvaluate(arena, said, 60) orelse {
        run.log("FAIL: the page doesn't have port {d}: {s}", .{ run.guest_port, try p.evaluate(arena, "JSON.stringify(window.vmLog())") });
        return error.CheckFailed;
    };
    run.log("ok: {s}", .{listening});
    _ = try p.check(arena, .{ .command = "(while [ ! -e /tmp/ports-over ]; do printf 'HTTP/1.0 200 OK\\r\\n\\r\\nfrom %s\\n' $((40 + 2)) | nc -l -p 8000 >> /tmp/request; done) > /dev/null 2>&1 & sleep 1; echo started-$((40 + 2))", .expect = &.{"started-42"} });
    const answer = try request(run, arena);
    if (std.mem.find(u8, answer, "from 42") == null) {
        run.log("FAIL: the answer from port {d}: '{s}'", .{ run.guest_port, answer });
        return error.CheckFailed;
    }
    // The last nc of the loop is waiting: it takes one more.
    _ = try p.check(arena, .{ .command = "cat /tmp/request; touch /tmp/ports-over; echo over-$((40 + 2))", .expect = &.{ "GET /hello", "over-42" } });
    _ = try request(run, arena);
    _ = try p.check(arena, .{ .command = "sleep 1; netstat -ltn; echo listed-$((40 + 2))", .expect = &.{"listed-42"}, .reject = &.{":8000 "} });
    if (request(run, arena)) |text| {
        run.log("FAIL: nothing listens in the guest, and yet: '{s}'", .{text});
        return error.CheckFailed;
    } else |err| if (err != error.ConnectionResetByPeer) return err;
    run.log("ok: port {d} is answered by the guest, and reset when nothing listens there: {s}", .{ run.guest_port, try p.evaluate(arena, "window.vmLog().filter((e) => e.source === 'ports').map((e) => e.text).join('; ')") });
}

/// An HTTP request to the port that leads into the guest, and all that comes back.
fn request(run: *Run, arena: std.mem.Allocator) ![]const u8 {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(run.guest_port) };
    const stream = try address.connect(run.io, .{ .mode = .stream });
    defer stream.close(run.io);
    var writer = stream.writer(run.io, &.{});
    try writer.interface.writeAll("GET /hello HTTP/1.0\r\n\r\n");
    var buffer: [1024]u8 = undefined;
    var reader = stream.reader(run.io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(64 << 10)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
}

/// The demo's apk database: what build/demo-image.sh installed is what apk sees installed.
fn apk(p: *Page, arena: std.mem.Allocator) !void {
    try p.open(arena, .net);
    _ = try p.check(arena, .{ .command = "apk update", .expect = &.{"OK:"}, .reject = &.{ "ERROR", "WARNING" }, .timeout_s = 240, .show = true });
    _ = try p.check(arena, .{
        .command = "n=$(apk info -e $(cat /etc/apk/world) | wc -l); echo \"world: $n of $(wc -l < /etc/apk/world) installed, $(apk info | wc -l) packages\"; [ $n = $(wc -l < /etc/apk/world) ] && echo world-ok",
        .expect = &.{"world-ok"},
        .show = true,
    });
    // less needs nothing that isn't installed (libncursesw): only less is installed, nothing
    // else is touched.
    _ = try p.check(arena, .{
        .command = "apk add less; echo apk-exit-$?",
        .expect = &.{ "Installing less", "apk-exit-0" },
        .reject = &.{ "Upgrading", "Downgrading", "Replacing", "Reinstalling", "Purging", "ERROR", "WARNING" },
        .timeout_s = 240,
        .show = true,
    });
    _ = try p.check(arena, .{ .command = "less --version | head -1", .expect = &.{"less "} });
    // Every installed file is as its package has it (configuration files aside: the demo's own).
    // apk looks through /proc too, and lists a process that ends meanwhile as an error
    // ("e proc/1403"): not counted, it is no package's file.
    _ = try p.check(arena, .{
        .command = "apk audit --system > /tmp/audit-s; echo apk-exit-$?; grep -v '^e proc/[0-9]' /tmp/audit-s > /tmp/audit-f; " ++
            "cat /tmp/audit-f; echo audit-files-$(($(wc -l < /tmp/audit-f) + 100))",
        .expect = &.{ "apk-exit-0", "audit-files-100" },
        .timeout_s = 240,
        .show = true,
    });
    // With its package's owner and mode too (busybox-suid's bbsuid, which its owner may not read,
    // is 4111): nothing on the disk. The filesystems mounted at boot have their own (proc/ and
    // sys/ 555, dev/shm/ 1777, /run's run/lock/ 775), as on any Alpine: listed, not counted.
    _ = try p.check(arena, .{
        .command = "apk audit --system --check-permissions > /tmp/audit-p; echo apk-exit-$?; cat /tmp/audit-p; " ++
            "root=$(stat -c %d /); n=0; while read -r s f; do [ \"$(stat -c %d \"/$f\")\" = \"$root\" ] && echo \"on the disk: $s $f\" && n=$((n + 1)); done < /tmp/audit-p; " ++
            "echo \"$(wc -l < /tmp/audit-p) listed, $n on the disk\"; echo audit-disk-$((n + 100))",
        .expect = &.{ "apk-exit-0", "audit-disk-100" },
        .timeout_s = 240,
        .show = true,
    });
    _ = try p.check(arena, .{ .command = "stat -c '%a %u:%g %n' /bin/bbsuid", .expect = &.{"4111 0:0 /bin/bbsuid"} });
    // Configuration files the demo changed (inittab, shadow, ...): listed, as apk sees them.
    _ = try p.check(arena, .{ .command = "apk audit; echo apk-exit-$?", .expect = &.{"apk-exit-0"}, .timeout_s = 240, .show = true });
    // The same with owners and modes: nothing more. (The markers are computed, so the echo of a
    // long command line, wrapped, never has them.)
    _ = try p.check(arena, .{
        .command = "apk audit > /tmp/audit; apk audit --check-permissions > /tmp/audit-p; cmp /tmp/audit /tmp/audit-p && echo audit-permissions-$((40 + 2))",
        .expect = &.{"audit-permissions-42"},
        .timeout_s = 240,
    });
    _ = try p.check(arena, .{ .command = "apk fix; echo apk-exit-$?", .expect = &.{ "OK:", "apk-exit-0" }, .reject = &.{ "ERROR", "WARNING", "Reinstalling", "Purging" }, .timeout_s = 240, .show = true });
}

/// The disk overlay in OPFS: a file survives a reload.
fn overlay(p: *Page, arena: std.mem.Allocator) !void {
    try p.open(arena, .net);
    const token = try randomName(p.run, arena, "overlay-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-overlay && sync && cat /root/e2e-overlay", .{token}), .expect = &.{token} });
    try overlayInOpfs(p, arena);
    try diskLight(p, arena);
    const leaves = p.cdp.leaves;
    try p.reload(arena);
    try p.prompt();
    p.kind = .net;
    if (p.cdp.leaves == leaves) {
        p.run.log("FAIL: the page didn't ask before the reload (beforeunload) while its machine ran", .{});
        return error.CheckFailed;
    }
    p.run.log("ok: the page asked before the reload (beforeunload), answered \"leave\"", .{});
    try overlayInOpfs(p, arena);
    _ = try p.check(arena, .{ .command = "cat /root/e2e-overlay", .expect = &.{token} });
}

/// The disk's light in the status line (web/activity.js).
fn diskLight(p: *Page, arena: std.mem.Allocator) !void {
    const dark = "document.querySelector('#activity [data-light=disk]').matches(':not(.lit, [hidden])') ? 'dark' : ''";
    const lit = "String(window.vmActivity.lit.disk)";
    if (try p.waitEvaluate(arena, dark, 60) == null) {
        p.run.log("FAIL: the disk's light is on (or missing) at the prompt", .{});
        return error.Timeout;
    }
    const before = try p.evaluate(arena, lit);
    _ = try p.check(arena, .{ .command = "echo 3 > /proc/sys/vm/drop_caches; dd if=/dev/vda of=/dev/null bs=1M skip=100 count=50 && echo read-$((40 + 2))", .expect = &.{"read-42"}, .timeout_s = 120 });
    const after = try p.evaluate(arena, lit);
    if (std.mem.eql(u8, before, after)) {
        p.run.log("FAIL: the disk's light stayed dark while dd read the disk", .{});
        return error.CheckFailed;
    }
    if (try p.waitEvaluate(arena, dark, 30) == null) {
        p.run.log("FAIL: the disk's light stayed on after dd", .{});
        return error.Timeout;
    }
    p.run.log("ok: the disk's light went on while dd read the disk, and off after it", .{});
}

fn overlayInOpfs(p: *Page, arena: std.mem.Allocator) !void {
    const overlay_state = try p.evaluate(arena, "JSON.stringify(window.vmLive?.disk?.overlay ?? null)");
    if (std.mem.find(u8, overlay_state, "\"persistent\":true") == null) {
        p.run.log("FAIL: the disk's overlay isn't in OPFS: {s}", .{overlay_state});
        return error.CheckFailed;
    }
    p.run.log("ok: the disk's overlay is in OPFS: {s}", .{overlay_state});
}

/// A key typed into the terminal while the guest is busy: its echo takes the guest a few ms, not the
/// 10 ms and more (half a run slice, and the echo) it takes when input waits for the slice's end. The
/// median of 30 keys, and the best of three tries: other programs of this machine only add to it.
fn busyInput(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .plain);
    const echo_js =
        \\(async () => {
        \\  const term = window.vmTerminal;
        \\  const ms = [];
        \\  for (let i = 0; i < 30; i++) {
        \\    await new Promise((resolve) => setTimeout(resolve, 50 + 40 * Math.random()));
        \\    const from = performance.now();
        \\    await new Promise((resolve) => {
        \\      const seen = term.onWriteParsed(() => (seen.dispose(), resolve()));
        \\      term.input('x', true);
        \\    });
        \\    ms.push(performance.now() - from);
        \\  }
        \\  term.input('\x15', true);
        \\  return ms.sort((a, b) => a - b)[15].toFixed(1);
        \\})()
    ;
    const idle = try p.evaluate(arena, echo_js);
    _ = try p.check(arena, .{ .command = "for i in $(seq $(nproc)); do (yes > /dev/null 2>&1 &); done; sleep 1" });
    const most_ms = 10;
    var best: f64 = std.math.inf(f64);
    for (0..3) |_| {
        best = @min(best, std.fmt.parseFloat(f64, try p.evaluate(arena, echo_js)) catch return error.BadAnswer);
        if (best < most_ms) break;
    }
    _ = try p.check(arena, .{ .command = "killall yes" });
    if (best >= most_ms) {
        run.log("FAIL: a key's echo takes {d} ms while the guest is busy (idle: {s} ms), not under {d}", .{ best, idle, most_ms });
        return error.CheckFailed;
    }
    run.log("ok: a key's echo takes {d} ms while the guest is busy (idle: {s} ms)", .{ best, idle });
}

/// The browser's storage full while the guest writes: the machine waits for room instead of getting
/// I/O errors.
fn storageFull(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .net);
    try overlayInOpfs(p, arena);
    _ = try p.check(arena, .{ .command = "dd if=/dev/urandom of=/dev/shm/e2e-full bs=1M count=32 && sync && echo made-$((40 + 2))", .expect = &.{"made-42"}, .timeout_s = 120 });
    // 64 MB of ballast, and room for 8 MB more: not for the guest's 32.
    const quota = try p.evaluate(arena,
        \\(async () => {
        \\  const w = await (await (await navigator.storage.getDirectory()).getFileHandle('e2e-ballast', { create: true })).createWritable();
        \\  await w.write(new Uint8Array(64e6));
        \\  await w.close();
        \\  return String(Math.ceil((await navigator.storage.estimate()).usage + 8e6));
        \\})()
    );
    const origin = try p.evaluate(arena, "location.origin");
    _ = try p.cdp.call(arena, p.session, "Storage.overrideQuotaForOrigin", .{ .origin = origin, .quotaSize = try std.fmt.parseInt(u64, quota, 10) });
    defer _ = p.cdp.call(arena, p.session, "Storage.overrideQuotaForOrigin", .{ .origin = origin }) catch {};
    const from = run.output.items.len;
    _ = try p.evaluate(arena, "document.querySelector('.xterm-helper-textarea')?.focus(), ''");
    try p.cdp.typeText(arena, p.session, "cp /dev/shm/e2e-full /root/e2e-full && sync && echo full-written-$((40 + 2))\n");
    const card = "document.getElementById('full')";
    if (try p.waitEvaluate(arena, card ++ ".open ? 'yes' : ''", 120) == null) {
        run.log("FAIL: the page didn't say within 120 s that the storage is full", .{});
        return error.Timeout;
    }
    run.log("ok: the machine is paused: {s}", .{try p.evaluate(arena, card ++ ".innerText.replace(/\\s+/g, ' ')")});
    // Without room: still full.
    _ = try p.evaluate(arena, card ++ ".querySelector('[name=retry]').click(), ''");
    if (try p.waitEvaluate(arena, card ++ ".querySelector('[data-full=note]').textContent", 60) == null) {
        run.log("FAIL: Retry without room didn't say so", .{});
        return error.Timeout;
    }
    _ = try p.evaluate(arena, "navigator.storage.getDirectory().then((d) => d.removeEntry('e2e-ballast')).then(() => '')");
    _ = try p.evaluate(arena, card ++ ".querySelector('[name=retry]').click(), ''");
    if (try p.waitEvaluate(arena, card ++ ".open ? '' : 'yes'", 60) == null) {
        run.log("FAIL: with room again, Retry didn't go on: {s}", .{try p.evaluate(arena, card ++ ".innerText")});
        return error.Timeout;
    }
    _ = try p.waitForMarker(.marker, from, "full-written-42", 240);
    run.log("ok: with room again, Retry went on, and the guest's write ended", .{});
    const sum, _ = try p.command(arena, "sha1sum < /dev/shm/e2e-full", 120);
    const whole: Check = .{
        .command = "echo 3 > /proc/sys/vm/drop_caches; sha1sum < /root/e2e-full; echo errors-$(cat /sys/fs/ext4/*/errors_count); dmesg | grep -i 'i/o'; grep ' / ' /proc/mounts",
        .expect = &.{ std.mem.trim(u8, sum, " -\r\n"), "errors-0", "ext4 rw" },
        .reject = &.{"I/O error"},
        .timeout_s = 120,
    };
    _ = try p.check(arena, whole);
    const live = try p.evaluate(arena, "JSON.stringify(window.vmLive.disk.error)");
    if (!std.mem.eql(u8, live, "null")) {
        run.log("FAIL: the guest got a disk error: {s}", .{live});
        return error.CheckFailed;
    }
    // From the disk again, its journal replayed or not.
    try p.reload(arena);
    try p.prompt();
    p.kind = .net;
    _ = try p.check(arena, whole);
    _ = try p.check(arena, .{ .command = "rm /root/e2e-full && sync; echo removed-$((40 + 2))", .expect = &.{"removed-42"} });
}

/// `reboot` in the guest: the page starts the machine again in the same tab, the file written
/// before is there, and the network works; then `poweroff`, and "Power on" boots it once more.
fn reboot(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .net);
    const token = try randomName(run, arena, "reboot-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-reboot && sync", .{token}) });
    const boots = try std.fmt.parseInt(u32, try p.evaluate(arena, "String(window.vmBoots)"), 10);
    try startAgain(p, arena, "reboot", boots + 1);
    // The stop went by with its PC unsigned (a kernel address: 0xffff...).
    const stopped = try p.evaluate(arena, "JSON.stringify(window.vmStopped)");
    if (std.mem.find(u8, stopped, "\"reason\":\"reset\"") == null or std.mem.find(u8, stopped, "\"pc\":\"0xffff") == null) {
        run.log("FAIL: the stop before the restart: {s}", .{stopped});
        return error.CheckFailed;
    }
    run.log("ok: rebooted in the same tab: {s}", .{stopped});
    _ = try p.check(arena, .{ .command = "cat /root/e2e-reboot", .expect = &.{token} });
    _ = try p.check(arena, .{ .command = "wget -qO- http://example.com", .expect = &.{"Example Domain"}, .timeout_s = 90 });
    try startAgain(p, arena, "poweroff", boots + 2);
    _ = try p.check(arena, .{ .command = "cat /root/e2e-reboot", .expect = &.{token} });
}

/// The image's QEMU guest agent: the page shows the guest's address, and its Power off asks the agent,
/// which shuts the guest down with the shell busy, without the power button and a shell.
fn agent(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .net);
    const shown =
        \\(() => {
        \\  const ip = window.vmAgent.info?.addresses[0];
        \\  return ip && document.getElementById('chips').textContent.includes(ip) ? ip : '';
        \\})()
    ;
    const address = try p.waitEvaluate(arena, shown, 120) orelse {
        run.log("FAIL: the page shows no address of the guest's agent: {s}", .{try p.evaluate(arena, "JSON.stringify([window.vmAgent.ready, window.vmAgent.info])")});
        return error.CheckFailed;
    };
    _ = try p.check(arena, .{ .command = "ip -4 addr show eth0", .expect = &.{try std.fmt.allocPrint(arena, "inet {s}/", .{address})} });
    run.log("ok: the page shows the guest's address, {s}: {s}", .{ address, try p.evaluate(arena, "JSON.stringify(window.vmAgent.info)") });

    // The "Guest" panel, as the visitor uses it: a command, and a file to the guest and back.
    _ = try p.evaluate(arena,
        \\document.getElementById('guest-button').click();
        \\document.querySelector('#guest [name=command]').value = 'uname -m; echo oops >&2; exit 3';
        \\document.querySelector('#guest [name=start]').click();
        \\''
    );
    const ran = try p.waitEvaluate(arena,
        \\(() => {
        \\  const note = document.querySelector('#guest [data-note=run]').textContent;
        \\  return note.includes('exit code') ? [note, ...[...document.querySelectorAll('#guest pre')].map((e) => e.textContent)].join('|') : '';
        \\})()
    , 60) orelse "no end";
    if (std.mem.find(u8, ran, "exit code 3 ") == null or std.mem.find(u8, ran, "|aarch64\n|oops\n") == null) {
        run.log("FAIL: a command from the Guest panel: {s}", .{ran});
        return error.CheckFailed;
    }
    run.log("ok: a command from the Guest panel: {s}", .{ran});
    const token = try randomName(run, arena, "agent-");
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(() => {{
        \\  const files = new DataTransfer();
        \\  files.items.add(new File(['{s}\n'.repeat(20000)], 'sent file'));
        \\  document.querySelector('#guest [name=path]').value = '/tmp/';
        \\  const picker = document.getElementById('guest-pick');
        \\  picker.files = files.files;
        \\  picker.dispatchEvent(new Event('change'));
        \\  return '';
        \\}})()
    , .{token}));
    const note = "document.querySelector('#guest [data-note=copy]').textContent";
    if (try p.waitEvaluate(arena, note ++ ".startsWith('sent ') ? 'yes' : ''", 60) == null) {
        run.log("FAIL: a file to the guest: {s}", .{try p.evaluate(arena, note)});
        return error.CheckFailed;
    }
    _ = try p.check(arena, .{ .command = "sort -u '/tmp/sent file'; wc -l < '/tmp/sent file'", .expect = &.{ token, "20000" } });
    const back = try p.evaluate(arena, try std.fmt.allocPrint(arena, "window.vmAgent.readFile('/tmp/sent file').then((b) => b.text()).then((t) => String(t === '{s}\\n'.repeat(20000)))", .{token}));
    if (!std.mem.eql(u8, back, "true")) {
        run.log("FAIL: the file from the guest isn't the one sent", .{});
        return error.CheckFailed;
    }
    run.log("ok: a file to the guest and back: {s}", .{try p.evaluate(arena, note)});
    const boots = try std.fmt.parseInt(u32, try p.evaluate(arena, "String(window.vmBoots)"), 10);
    const t0 = run.seconds();
    try startAgain(p, arena, "sleep 1000", boots + 1);
    const log = try p.evaluate(arena, "JSON.stringify(window.vmLog().filter((e) => e.source === 'power').map((e) => e.text))");
    if (std.mem.find(u8, log, "asked the guest's agent") == null or std.mem.find(u8, log, "power button") != null or std.mem.find(u8, log, "poweroff runs in the guest") != null) {
        run.log("FAIL: the agent alone didn't power the guest off: {s}", .{log});
        return error.CheckFailed;
    }
    run.log("ok: the agent shut the guest down, and it is back {d:.1} s after the press: {s}", .{ run.seconds() - t0, log });
    if (try p.waitEvaluate(arena, shown, 120) == null) {
        run.log("FAIL: no address after Power on", .{});
        return error.CheckFailed;
    }
}

/// The page's Power off with the shell busy and no agent: the machine's power button, which the image's
/// acpid listens to, shuts the guest down cleanly, without the page's fallback (its `poweroff` in a shell).
fn power(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .plain);
    const token = try randomName(run, arena, "power-");
    // (acpid starts with the shell: the button's driver is there, its reader maybe not yet.)
    _ = try p.check(arena, .{ .command = "until pidof acpid; do sleep 1; done; sleep 1; echo listening-$((40 + 2))", .expect = &.{"listening-42"} });
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-power", .{token}) });
    // (The agent's end: the page then sees its port closed.)
    _ = try p.check(arena, .{ .command = "killall qemu-ga; sleep 2; pidof qemu-ga || echo stopped-$((40 + 2))", .expect = &.{"stopped-42"} });
    const boots = try std.fmt.parseInt(u32, try p.evaluate(arena, "String(window.vmBoots)"), 10);
    const t0 = run.seconds();
    try startAgain(p, arena, "sleep 1000", boots + 1);
    const log = try p.evaluate(arena, "JSON.stringify(window.vmLog().filter((e) => e.source === 'power').map((e) => e.text))");
    if (std.mem.find(u8, log, "pressed the machine's power button") == null or std.mem.find(u8, log, "poweroff runs in the guest") != null) {
        run.log("FAIL: the power button alone didn't power the guest off: {s}", .{log});
        return error.CheckFailed;
    }
    run.log("ok: the power button shut the guest down, and it is back {d:.1} s after the press: {s}", .{ run.seconds() - t0, log });
    _ = try p.check(arena, .{ .command = "cat /root/e2e-power", .expect = &.{token} });
}

/// Types `command` (`reboot`, `poweroff`, or one that keeps the shell busy, after which the "Power
/// off" button is clicked) and clicks "Power on" once the machine is off, then waits for the
/// machine's start number `boots` (window.vmBoots) at its shell prompt, in the same page.
fn startAgain(p: *Page, arena: std.mem.Allocator, command: []const u8, boots: u32) !void {
    const run = p.run;
    _ = try p.evaluate(arena, "document.querySelector('.xterm-helper-textarea')?.focus(), ''");
    try p.cdp.typeText(arena, p.session, try std.fmt.allocPrint(arena, "{s}\n", .{command}));
    if (!std.mem.eql(u8, command, "reboot")) {
        if (!std.mem.eql(u8, command, "poweroff")) _ = try p.evaluate(arena, "document.getElementById('power-off').click(), ''");
        // Not polled meanwhile: the page's vmResult says the guest stopped, which `poll` takes
        // for the end of the run.
        const deadline = run.seconds() + 120;
        while (true) {
            const shown = p.cdp.evaluate(arena, p.session, "window.vmResult?.reason === 'poweroff' && !document.getElementById('power-on').hidden ? 'yes' : ''") catch "";
            if (shown.len > 0) break;
            if (run.seconds() > deadline) {
                run.log("FAIL: no \"Power on\" button within 120 s after `poweroff`", .{});
                return error.Timeout;
            }
            try run.io.sleep(.fromMilliseconds(250), .awake);
        }
        run.log("ok: powered off: {s}", .{try p.evaluate(arena, "document.getElementById('status').textContent")});
        _ = try p.evaluate(arena, "document.getElementById('power-on').click(), ''");
    }
    try startedAgain(p, arena, command, boots);
}

/// The machine's start number `boots` at its shell prompt, in the same page, after `command`.
fn startedAgain(p: *Page, arena: std.mem.Allocator, command: []const u8, boots: u32) !void {
    const run = p.run;
    const origin = p.origin;
    const started = try std.fmt.allocPrint(arena, "window.vmBoots === {d} ? 'yes' : ''", .{boots});
    if (try p.waitEvaluate(arena, started, 120) == null) {
        run.log("FAIL: the machine didn't start again within 120 s after `{s}`", .{command});
        return error.Timeout;
    }
    if (p.origin != origin) {
        run.log("FAIL: the page loaded again after `{s}`", .{command});
        return error.CheckFailed;
    }
    const prompt_s = try p.waitFor(.prompt, run.output.items.len, 240);
    run.log("shell prompt again {d:.1} s into the run, after `{s}`: {s}", .{ prompt_s, command, p.status_text });
}

/// A snapshot, and ?resume=1: the shell's state is back, the disk is as it was at the snapshot,
/// and the guest's clock has caught up with the time the snapshot sat (the default). Then as if the
/// page had been updated since: another engine build resumes it too, or restores its disk only.
fn snapshot(p: *Page, arena: std.mem.Allocator) !void {
    try p.open(arena, .net);
    const token = try randomName(p.run, arena, "snapshot-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "E2E_SNAP={s}; echo $E2E_SNAP > /root/e2e-snap-before; rm -f /root/e2e-snap-after; sync", .{token}) });
    const meta = try p.evaluate(arena, "window.vmSnapshot.take().then((m) => JSON.stringify({ id: m.id, bytes: m.bytes, ms: Math.round(m.ms), pauseMs: Math.round(m.pauseMs) }))");
    p.run.log("ok: snapshot {s}", .{meta});
    _ = try p.check(arena, .{ .command = "echo after > /root/e2e-snap-after; sync; cat /root/e2e-snap-after", .expect = &.{"after"} });
    const t0 = p.run.seconds();
    try p.navigate(arena, try p.url(arena, .resumed, "&resume=1"));
    const resumed_s = try p.waitFor(.resumed, 0, 120);
    p.run.log("resumed {d:.1} s after the navigation: {s}", .{ resumed_s - t0, try p.evaluate(arena, "JSON.stringify(window.vmResumed)") });
    p.kind = .resumed;
    _ = try p.check(arena, .{
        .command = "echo \"variable: $E2E_SNAP\"; cat /root/e2e-snap-before; test -e /root/e2e-snap-after || echo after-gone",
        .expect = &.{ try std.fmt.allocPrint(arena, "variable: {s}", .{token}), "after-gone" },
        .show = true,
    });
    const caught_up = try p.waitEvaluate(arena, "window.vmResumed?.catchUp && window.vmResumed.behindMs === 0 ? JSON.stringify(window.vmResumed) : ''", 60) orelse {
        p.run.log("FAIL: the guest's clock didn't catch up: {s}", .{try p.evaluate(arena, "JSON.stringify(window.vmResumed)")});
        return error.CheckFailed;
    };
    p.run.log("ok: the guest's clock caught up: {s}", .{caught_up});
    try guestClock(p, arena);

    // The same snapshot as another engine build's (another hash, and another version in the engine's
    // own header) that saves the machine the same way: it resumes.
    try editSnapshot(p, arena, "m.engine = '0'.repeat(64); m.state.version = '1.2.3'; machine = [12, 3, 2, 1, 0];");
    try p.navigate(arena, try p.url(arena, .resumed, "&resume=1"));
    _ = try p.waitFor(.resumed, 0, 120);
    p.kind = .resumed;
    _ = try p.check(arena, .{ .command = "echo \"variable: $E2E_SNAP\"; echo later > /root/e2e-snap-after; sync", .expect = &.{try std.fmt.allocPrint(arena, "variable: {s}", .{token})} });
    p.run.log("ok: another engine build's snapshot resumed", .{});

    // The URL named the snapshot for once: loaded again, the machine has what was written since.
    try p.reload(arena);
    try p.prompt();
    _ = try p.check(arena, .{
        .command = "echo \"variable: $E2E_SNAP.\"; cat /root/e2e-snap-before /root/e2e-snap-after",
        .expect = &.{ "variable: .", token, "later" },
    });
    p.run.log("ok: a reload after the resume keeps the writes since: {s}", .{try p.evaluate(arena, "location.search")});

    // Of a build that saves it another way: refused, but the page offers the disk, which goes back
    // to the snapshot under a fresh boot. Once: the URL loses the ?restore=.
    try editSnapshot(p, arena, "m.state.layout = '0'.repeat(16);");
    try p.navigate(arena, try p.url(arena, .net, "&resume=1"));
    // Not polled meanwhile: the page's vmResult has the refusal, which `poll` takes for the end of the run.
    const deadline = p.run.seconds() + 60;
    const old_page = while (true) {
        const clicked = p.cdp.evaluate(arena, p.session,
            \\(() => { const b = [...document.querySelectorAll('#snapshots button')].find((b) => b.textContent === 'Restore the disk only');
            \\  if (!b || !/another engine build/.test(window.vmResult?.error)) return ''; b.click(); return String(performance.timeOrigin); })()
        ) catch "";
        if (clicked.len > 0) break clicked;
        if (p.run.seconds() > deadline) {
            p.run.log("FAIL: the page didn't offer to restore the disk only: {s}", .{try p.evaluate(arena, "document.getElementById('status').textContent")});
            return error.CheckFailed;
        }
        try p.run.io.sleep(.fromMilliseconds(250), .awake);
    };
    p.origin = std.fmt.parseFloat(f64, old_page) catch return error.BadAnswer;
    p.restart();
    try p.prompt();
    p.kind = .net;
    _ = try p.check(arena, .{
        .command = "echo \"variable: $E2E_SNAP.\"; cat /root/e2e-snap-before; test -e /root/e2e-snap-after || echo after-gone",
        .expect = &.{ "variable: .", token, "after-gone" },
    });
    const search = try p.evaluate(arena, "location.search");
    if (std.mem.find(u8, search, "restore") != null or std.mem.find(u8, search, "resume") != null) {
        p.run.log("FAIL: a reload would restore the disk again: {s}", .{search});
        return error.CheckFailed;
    }
    p.run.log("ok: the disk of a snapshot this engine can't resume restored, and the machine booted", .{});
    try automaticSnapshots(p, arena);
}

/// Automatic snapshots, every hour and the last one kept, but looked at as if an hour were two seconds.
fn automaticSnapshots(p: *Page, arena: std.mem.Allocator) !void {
    _ = try p.evaluate(arena, "document.getElementById('snaps').click(), ''");
    _ = try p.soon(arena,
        \\(() => { const [every, keep] = document.querySelectorAll('#snapshots .snap-every select'); if (!every || every.value) return '';
        \\  every.value = 'hour'; keep.value = '1'; every.dispatchEvent(new Event('change')); document.getElementById('snaps').click();
        \\  return 'chosen'; })()
    , 30) orelse {
        p.run.log("FAIL: automatic snapshots can't be chosen, or aren't off by default", .{});
        return error.CheckFailed;
    };
    // (Once the machine's record has it.)
    _ = try p.soon(arena, "window.vmAutoSnapshots.look().then(({ why }) => (why === 'not due' ? why : ''))", 30) orelse {
        p.run.log("FAIL: automatic snapshots, just chosen: {s}", .{try p.evaluate(arena, "window.vmAutoSnapshots.look().then(JSON.stringify)")});
        return error.CheckFailed;
    };
    // `window.e2eAuto`: the ids of the automatic ones, and why there's no other now.
    _ = try p.evaluate(arena,
        \\window.e2eAuto = async () => ({ ids: (await window.vmSnapshot.list()).filter((m) => m.periodic).map((m) => m.id).join(), why: (await window.vmAutoSnapshots.look(2000)).why ?? '' }), ''
    );
    const write = "echo auto >> /root/e2e-auto && sync && echo written";
    const newer = "window.e2eAuto().then(({{ ids }}) => (ids && ids !== '{s}' && !ids.includes(',') ? ids : ''))";
    _ = try p.check(arena, .{ .command = write, .expect = &.{"written"} });
    const first = try p.soon(arena, std.fmt.comptimePrint(newer, .{""}), 120) orelse "";
    const idle = try p.soon(arena, "window.e2eAuto().then(({ why }) => (why.startsWith('nothing changed') ? why : ''))", 120) orelse "";
    _ = try p.check(arena, .{ .command = write, .expect = &.{"written"} });
    const second = try p.soon(arena, try std.fmt.allocPrint(arena, newer, .{first}), 120) orelse "";
    // Named, it's the visitor's, and stays beside the next one.
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena, "window.vmSnapshot.label('{s}', {{ name: 'e2e kept', note: '' }}).then(() => '')", .{second}));
    _ = try p.check(arena, .{ .command = write, .expect = &.{"written"} });
    const third = try p.soon(arena, try std.fmt.allocPrint(arena, newer, .{second}), 120) orelse "";
    const left = try p.evaluate(arena, "window.vmSnapshot.list().then((l) => l.slice(0, 2).map((m) => `${m.id}${m.name ? ` ${m.name}` : ''}`).join(', '))");
    if (first.len == 0 or idle.len == 0 or second.len == 0 or third.len == 0 or !std.mem.eql(u8, left, try std.fmt.allocPrint(arena, "{s}, {s} e2e kept", .{ third, second }))) {
        p.run.log("FAIL: automatic snapshots: {s}, then \"{s}\", {s}, {s}; there are {s}; {s}", .{ first, idle, second, third, left, try p.evaluate(arena, "window.e2eAuto().then(JSON.stringify)") });
        return error.CheckFailed;
    }
    p.run.log("ok: automatic snapshots: {s}, then {s}, and {s} after that got a name", .{ first, second, third });
    try p.reload(arena);
    try p.prompt();
    const offer = try p.evaluate(arena, "window.vmResumed ? 'resumed' : /Resume where/.test(document.body.textContent) ? 'offered' : 'booted'");
    if (!std.mem.eql(u8, offer, "booted")) {
        p.run.log("FAIL: an automatic snapshot after a reload: {s}", .{offer});
        return error.CheckFailed;
    }
}

/// Changes the image's snapshot in OPFS: `js` edits `m` (its meta.json) and `machine` ([offset,
/// bytes...] to write into its machine file).
fn editSnapshot(p: *Page, arena: std.mem.Allocator, js: []const u8) !void {
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(async () => {{ const {{ id }} = (await window.vmSnapshot.list())[0]; let dir = await navigator.storage.getDirectory();
        \\  for (const name of ['wasm-vm', 'snapshots', id]) dir = await dir.getDirectoryHandle(name);
        \\  const write = async (name, position, data, keepExistingData) => {{
        \\    const w = await (await dir.getFileHandle(name)).createWritable({{ keepExistingData }});
        \\    await w.write({{ type: 'write', position, data }}); await w.close(); }};
        \\  const m = JSON.parse(await (await (await dir.getFileHandle('meta.json')).getFile()).text()); let machine = null;
        \\  {s}
        \\  if (machine) await write('machine', machine[0], new Uint8Array(machine.slice(1)), true);
        \\  await write('meta.json', 0, JSON.stringify(m), false); return ''; }})()
    , .{js}));
}

/// Pause, with the tab hidden and shown again meanwhile; then Suspend, and the page loaded again.
fn pauseSuspend(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .plain);
    // The instruction count after a second, in which the last reports have come, and three more on.
    const counts =
        \\(async () => { const wait = (ms) => new Promise((r) => setTimeout(r, ms)); const count = () => window.vmLive.cpus.reduce((n, c) => n + (c.insns ?? 0), 0);
        \\  await wait(1000); const n = count(); await wait(3000); const { state } = window.vmPower;
        \\  const says = ['power-off', 'power-reboot'].map((id) => document.getElementById(id)).every((b) => [b.disabled, /Resume first/.test(b.title)].every((x) => x === (state === 'paused')));
        \\  return `${state} ${count() === n ? 'stands still' : 'goes on'}${says ? '' : ', but Power off and Reboot do not say so'}`; })()
    ;
    const see = "Object.defineProperty(document, 'visibilityState', {{ configurable: true, get: () => '{s}' }}), document.dispatchEvent(new Event('visibilitychange')), ''";
    const Step = struct { what: []const u8, do: []const u8, state: []const u8 };
    for ([_]Step{
        .{ .what = "Pause", .do = "document.getElementById('power-pause').click(), ''", .state = "paused stands still" },
        .{ .what = "paused, the tab hidden", .do = std.fmt.comptimePrint(see, .{"hidden"}), .state = "paused stands still" },
        .{ .what = "paused, the tab shown again", .do = std.fmt.comptimePrint(see, .{"visible"}), .state = "paused stands still" },
        .{ .what = "Resume", .do = "document.getElementById('paused-resume').click(), ''", .state = "on goes on" },
    }) |step| {
        _ = try p.evaluate(arena, step.do);
        const state = try p.evaluate(arena, counts);
        if (!std.mem.eql(u8, state, step.state)) {
            run.log("FAIL: {s}: {s}, not {s}", .{ step.what, state, step.state });
            return error.CheckFailed;
        }
        run.log("ok: {s}: {s}", .{ step.what, state });
    }

    const token = try randomName(run, arena, "suspend-");
    const shell, _ = try p.command(arena, try std.fmt.allocPrint(arena, "E2E_SUSPEND={s}; echo pid-$$-", .{token}), 60);
    const pid = shell[std.mem.find(u8, shell, "pid-") orelse return error.CheckFailed ..];
    // Not polled meanwhile: the machine is off then, which `poll` takes for the end of the run.
    _ = try p.evaluate(arena, "document.getElementById('power-suspend').click(), ''");
    const saved = try p.soon(arena, "window.vmPower.state === 'suspended' ? window.vmSnapshot.list().then((l) => l.filter((m) => m.suspended).map((m) => `${m.id}, ${m.bytes} bytes`).join()) : ''", 120) orelse {
        run.log("FAIL: Suspend: the page says {s}", .{try p.evaluate(arena, "document.getElementById('status').textContent")});
        return error.CheckFailed;
    };
    run.log("ok: suspended: {s}", .{saved});
    try p.reload(arena);
    _ = try p.waitFor(.resumed, 0, 120);
    p.kind = .resumed;
    _ = try p.check(arena, .{
        .command = "echo \"variable: $E2E_SUSPEND\"; echo pid-$$-",
        .expect = &.{ try std.fmt.allocPrint(arena, "variable: {s}", .{token}), pid[0 .. (std.mem.findScalarPos(u8, pid, 4, '-') orelse return error.CheckFailed) + 1] },
        .show = true,
    });
    if (try p.waitEvaluate(arena, "window.vmSnapshot.list().then((l) => (l.some((m) => m.suspended) ? '' : 'gone'))", 60) == null) {
        run.log("FAIL: the saved state is still there after the machine ran on from it", .{});
        return error.CheckFailed;
    }
    run.log("ok: the saved state is gone, the machine ran on from it", .{});

    // The machine stops while a snapshot is taken: that ends, finished or not, and the next one after
    // Power on isn't refused for it.
    _ = try p.check(arena, .{ .command = "echo before > /root/e2e-off && sync && cat /root/e2e-off", .expect = &.{"before"} });
    const take = "window.vmSnapshot.take().then((m) => `taken ${m.id}`, (e) => e.message)";
    const stopped = try p.evaluate(arena, "(() => { window.confirm = () => true; const t = " ++ take ++ "; window.vmPowerControls.forceOff(); " ++
        "return Promise.race([t, new Promise((r) => setTimeout(() => r('it hangs'), 60000))]); })()");
    const off = try p.soon(arena, "window.vmPower.state === 'off' ? 'off' : ''", 60);
    if (off == null or std.mem.eql(u8, stopped, "it hangs")) {
        run.log("FAIL: Force off while a snapshot is taken: {s}; the machine is {s}", .{ stopped, off orelse "still on" });
        return error.CheckFailed;
    }
    // Off, it's of the disk only, and has a default name until the panel gives it another.
    _ = try p.evaluate(arena, "document.getElementById('snap').click(), ''");
    const named = "window.vmSnapshot.list().then((l) => (l[0]?.disksOnly ? l[0].name : ''))";
    const default = try p.soon(arena, named, 60) orelse "";
    _ = try p.evaluate(arena,
        \\document.getElementById('snaps').click(), ''
    );
    const edit = try p.soon(arena,
        \\(() => { document.querySelector('#snapshots .snap-item .snap-edit')?.click(); const f = document.querySelector('#snapshots form');
        \\  if (!f) return ''; f.querySelector('input').value = 'e2e <b>off</b>'; f.requestSubmit(); return 'saved'; })()
    , 30);
    const name = try p.soon(arena, "(() => { const b = document.querySelector('#snapshots .snap-item b')?.textContent; return b === 'e2e <b>off</b>' ? b : ''; })()", 30);
    if (!std.mem.startsWith(u8, default, "Snapshot ") or edit == null or name == null) {
        run.log("FAIL: a snapshot while the machine is off: \"{s}\", then {s}", .{ default, try p.evaluate(arena, "document.getElementById('snapshots').textContent") });
        return error.CheckFailed;
    }
    run.log("ok: a snapshot while the machine is off: {s}, named {s}", .{ default, name.? });
    _ = try p.evaluate(arena, "document.getElementById('power-on').click(), ''");
    try startedAgain(p, arena, "Power on", 2);
    const taken = try p.evaluate(arena, take);
    if (!std.mem.startsWith(u8, taken, "taken ")) {
        run.log("FAIL: a snapshot after Power on: {s}", .{taken});
        return error.CheckFailed;
    }
    run.log("ok: Force off while a snapshot is taken: {s}; after Power on: {s}", .{ stopped, taken });

    _ = try p.check(arena, .{ .command = "echo after > /root/e2e-off && sync && cat /root/e2e-off", .expect = &.{"after"} });
    const newest = "window.vmSnapshot.list().then((l) => l[0].name)";
    try diskBackTo(p, arena, "e2e <b>off</b>");
    _ = try p.check(arena, .{ .command = "cat /root/e2e-off", .expect = &.{"before"}, .reject = &.{"after"} });
    run.log("ok: the disk of the snapshot taken while the machine was off", .{});

    // What it was before that is a branch now, and what it is becomes another.
    const branch = try p.evaluate(arena, newest);
    _ = try p.check(arena, .{ .command = "echo other > /root/e2e-other && sync && cat /root/e2e-other", .expect = &.{"other"} });
    try diskBackTo(p, arena, branch);
    _ = try p.check(arena, .{ .command = "cat /root/e2e-off; test -e /root/e2e-other || echo not-there", .expect = &.{ "after", "not-there" } });
    const other = try p.evaluate(arena, newest);
    try diskBackTo(p, arena, other);
    _ = try p.check(arena, .{ .command = "cat /root/e2e-off /root/e2e-other", .expect = &.{ "before", "other" }, .reject = &.{"after"} });
    // (In the list: the present state, its line, and the other one in the item where they parted.)
    _ = try p.evaluate(arena, "document.getElementById('snaps').click(), ''");
    const list = try p.soon(arena,
        \\(() => { const name = (li) => li.querySelector('b').textContent; const top = [...document.querySelectorAll('#snapshots > ul > li')].map(name);
        \\  const off = [...document.querySelectorAll('#snapshots li')].find((li) => name(li) === 'e2e <b>off</b>');
        \\  return top.length ? `${top.slice(0, 3).join(', ')}; ${[...off.querySelectorAll('li')].map(name).join(', ')}` : ''; })()
    , 30) orelse "";
    if (!std.mem.startsWith(u8, list, try std.fmt.allocPrint(arena, "Current state, {s}, e2e <b>off</b>; ", .{other})) or std.mem.find(u8, list, branch) == null) {
        run.log("FAIL: the snapshots' tree: {s}", .{list});
        return error.CheckFailed;
    }
    run.log("ok: back and forth between two branches, each with its own files: {s}", .{list});
}

/// "Restore disk only" of snapshot `name` in the Snapshots panel, the present state saved first when the page
/// asks, and the prompt after it.
fn diskBackTo(p: *Page, arena: std.mem.Allocator, name: []const u8) !void {
    const click = try std.fmt.allocPrint(arena,
        \\(() => {{ const item = [...document.querySelectorAll('#snapshots .snap-item')].find((i) => i.querySelector('b').textContent === '{s}');
        \\  const button = [...(item?.querySelectorAll('button') ?? [])].find((b) => b.textContent === 'Restore disk only');
        \\  if (!button) {{ document.getElementById('snaps').click(); return ''; }}
        \\  button.click(); return 'clicked'; }})()
    , .{name});
    _ = try p.soon(arena, click, 30) orelse return error.CheckFailed;
    // (The page is gone once it's saved: this answers first.)
    const old_page = try p.soon(arena,
        \\(() => { const save = document.querySelector('dialog[open] .btn.primary');
        \\  if (save?.textContent !== 'Save and go back' || document.activeElement !== save) return '';
        \\  save.click(); return String(performance.timeOrigin); })()
    , 30) orelse {
        p.run.log("FAIL: the page doesn't ask before going back to \"{s}\"", .{name});
        return error.CheckFailed;
    };
    p.origin = std.fmt.parseFloat(f64, old_page) catch return error.BadAnswer;
    p.kind = .plain;
    p.restart();
    try p.prompt();
}

/// Two VMs of one image: the default one (the page's URL as it is) and one made from the page.
/// Each keeps its own file over a reload, and removing the second frees its storage: on the start
/// page's list, in another tab, where the default one is shown as running.
fn vms(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .plain);
    const ours = try randomName(run, arena, "default-vm-");
    const theirs = try randomName(run, arena, "second-vm-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-vm && sync && cat /root/e2e-vm", .{ours}), .expect = &.{ours} });
    const id = try p.evaluate(arena, "window.vmVms.create('e2e').then((vm) => vm.id)");
    run.log("ok: a second VM of the image: {s}", .{id});
    const base = run.page_url[0 .. std.mem.findScalar(u8, run.page_url, '?') orelse run.page_url.len];
    try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}?vm={s}&mem={s}&smp={d}&fresh=1", .{ base, id, run.options.mem, run.options.smp }));
    try p.prompt();
    _ = try p.check(arena, .{ .command = "test -e /root/e2e-vm || echo not-there", .expect = &.{"not-there"} });
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-vm && sync && cat /root/e2e-vm", .{theirs}), .expect = &.{theirs} });
    try overlayInOpfs(p, arena);
    try p.reload(arena);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "cat /root/e2e-vm", .expect = &.{theirs}, .reject = &.{ours} });
    try p.open(arena, .plain);
    _ = try p.check(arena, .{ .command = "cat /root/e2e-vm", .expect = &.{ours}, .reject = &.{theirs} });
    try overlayInOpfs(p, arena);
    if (try vmList(p, arena, id)) |clone| {
        // The clone has its original's file; what each writes from then on is its own.
        const cloned = try randomName(run, arena, "clone-");
        const both = [_]struct { id: []const u8, reads: []const u8, writes: []const u8 }{
            .{ .id = clone, .reads = theirs, .writes = cloned },
            .{ .id = id, .reads = theirs, .writes = theirs },
            .{ .id = clone, .reads = cloned, .writes = cloned },
        };
        var seen: [both.len]Identity = undefined;
        for (both, &seen) |vm, *s| {
            try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}?vm={s}&mem={s}&smp={d}&fresh=1#net=fetch", .{ base, vm.id, run.options.mem, run.options.smp }));
            try p.prompt();
            _ = try p.check(arena, .{ .command = "cat /root/e2e-vm", .expect = &.{vm.reads} });
            _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-vm && sync && cat /root/e2e-vm", .{vm.writes}), .expect = &.{vm.writes} });
            s.* = try identity(p, arena);
        }
        if (std.mem.eql(u8, seen[0].mac, seen[1].mac) or !std.mem.eql(u8, seen[0].mac, seen[2].mac) or std.mem.eql(u8, seen[0].random, seen[1].random)) {
            run.log("FAIL: the clone and its original: MAC addresses {s} (again: {s}) and {s}, random bytes {s} and {s}", .{ seen[0].mac, seen[2].mac, seen[1].mac, seen[0].random, seen[1].random });
            return error.CheckFailed;
        }
        run.log("ok: the clone has a MAC address ({s}, the original {s}) and random numbers of its own", .{ seen[0].mac, seen[1].mac });
        try p.open(arena, .plain);
        try vmDelete(p, arena, id, clone);
    }
    const other = try p.evaluate(arena, "window.vmVms.create('e2e').then((vm) => vm.id)");
    const left = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(async () => {{ await window.vmVms.remove('{s}');
        \\  const vms = await (await (await navigator.storage.getDirectory()).getDirectoryHandle('wasm-vm')).getDirectoryHandle('vms');
        \\  const names = []; for await (const name of vms.keys()) names.push(name);
        \\  return JSON.stringify({{ gone: !names.includes('{s}'), listed: (await window.vmVms.list()).map((v) => v.id === window.vmVms.current.id) }}); }})()
    , .{ other, other }));
    if (!std.mem.eql(u8, left, "{\"gone\":true,\"listed\":[true]}")) {
        run.log("FAIL: after removing the second VM: {s}", .{left});
        return error.CheckFailed;
    }
    run.log("ok: the second VM is removed, the default one is listed", .{});
}

/// A VM of the image with a blank disk more, then with its first disk enlarged, both on the start
/// page: what the guest writes to them stays, and its filesystem grows into the room.
fn disks(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .plain);
    const id = try p.evaluate(arena, "window.vmVms.create('e2e disks').then((vm) => vm.id)");
    const settings = try std.fmt.allocPrint(arena, "button('{s}', 'Settings').click(), ''", .{id});
    const pick = "document.getElementById('ask-size').value = String({d}), document.getElementById('ask-ok').click(), ''";
    const listed = "!document.getElementById('ask').open && /{s}/.test(document.getElementById('disks').innerText) ? document.getElementById('disks').innerText : ''";
    _ = try listSteps(p, arena, &.{
        .{ .what = "a VM's disks in its settings", .do = settings, .until = "document.getElementById('disks').children.length === 1 && !document.getElementById('disk-add').disabled ? document.getElementById('disks').innerText : ''" },
        .{ .what = "Add disk asks for a size", .do = "document.getElementById('disk-add').click(), ''", .until = "document.getElementById('ask').open ? document.getElementById('ask-text').innerText : ''" },
        .{ .what = "added", .do = try std.fmt.allocPrint(arena, pick, .{1 << 30}), .until = try std.fmt.allocPrint(arena, listed, .{"1 GiB[^]*vdb, added"}) },
    }) orelse {
        run.log("skipped: the page has no start page", .{});
        return;
    };

    const base = run.page_url[0 .. std.mem.findScalar(u8, run.page_url, '?') orelse run.page_url.len];
    const net = try p.url(arena, .net, "");
    const url = try std.fmt.allocPrint(arena, "{s}?vm={s}&mem={s}&smp={d}&fresh=1{s}", .{ base, id, run.options.mem, run.options.smp, net[std.mem.findScalar(u8, net, '#') orelse net.len ..] });
    const file = try randomName(run, arena, "on-vdb-");
    try p.navigate(arena, url);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "echo $(cat /sys/block/vda/serial) $(cat /sys/block/vdb/serial) $(cat /sys/block/vdb/size)", .expect = &.{ "wasm-vm wasm-vm-", " 2097152" } });
    _ = try p.check(arena, .{ .command = "command -v mkfs.ext4 && command -v resize2fs || apk add e2fsprogs e2fsprogs-extra; mkfs.ext4 -V; resize2fs -V; echo", .expect = &.{ "mke2fs 1.", "resize2fs 1." }, .timeout_s = 240 });
    _ = try p.check(arena, .{
        .command = try std.fmt.allocPrint(arena, "mkfs.ext4 -q /dev/vdb && mount /dev/vdb /mnt && echo {s} > /mnt/e2e-disk && umount /mnt && sync && echo mkfs-$((40 + 2))", .{file}),
        .expect = &.{"mkfs-42"},
        .timeout_s = 120,
    });
    try p.reload(arena);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "mount /dev/vdb /mnt && cat /mnt/e2e-disk && df -m /mnt", .expect = &.{file} });
    const before = try p.check(arena, .{ .command = "echo vda=$(cat /sys/block/vda/size)=", .expect = &.{"vda="} });
    const sectors = try std.fmt.parseInt(u64, sectorsOf(before), 10);

    // Off (this tab has the default VM again): its first disk to 8 GiB.
    try p.open(arena, .plain);
    const bigger: u64 = 8 << 30;
    if (sectors * 512 >= bigger) return error.CheckFailed;
    _ = try listSteps(p, arena, &.{
        .{ .what = "both disks in its settings", .do = settings, .until = "document.getElementById('disks').children.length === 2 && !document.getElementById('disk-add').disabled ? document.getElementById('disks').innerText : ''" },
        .{ .what = "Enlarge asks for a size", .do = "document.querySelector('#disks button[aria-label=\"Enlarge disk 1\"]').click(), ''", .until = "document.getElementById('ask').open ? document.getElementById('ask-text').innerText : ''" },
        .{ .what = "enlarged", .do = try std.fmt.allocPrint(arena, pick, .{bigger}), .until = try std.fmt.allocPrint(arena, listed, .{"8 GiB[^]*vda[^]*vdb"}) },
    });
    try p.navigate(arena, url);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "echo vda=$(cat /sys/block/vda/size)=", .expect = &.{"vda=16777216="} });
    _ = try p.check(arena, .{
        .command = "resize2fs /dev/vda; [ $(df -m / | awk 'NR == 2 { print $2 }') -gt 7000 ] && echo grown-$((40 + 2)); df -h /",
        .expect = &.{"grown-42"},
        .timeout_s = 240,
        .show = true,
    });
    _ = try p.check(arena, .{ .command = "mount /dev/vdb /mnt && cat /mnt/e2e-disk", .expect = &.{file} });
    try p.open(arena, .plain);
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena, "window.vmVms.remove('{s}').then(() => '')", .{id}));
}

/// A VM's disk and the whole VM exported on the start page, the VM deleted and made again of its file.
fn exportImport(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const io = run.io;
    const site = run.page_url[0 .. std.mem.findAny(u8, run.page_url, "?#") orelse run.page_url.len];
    if (!std.mem.endsWith(u8, site, "console.html")) return run.log("skipped: the page has no start page", .{});
    const start_page = site[0 .. site.len - "console.html".len];
    try p.open(arena, .plain);
    const id = try p.evaluate(arena, "window.vmVms.create('e2e export').then((vm) => vm.id)");
    const console_url = "{s}?vm={s}&mem={s}&smp={d}&fresh=1";
    try p.navigate(arena, try std.fmt.allocPrint(arena, console_url, .{ site, id, run.options.mem, run.options.smp }));
    try p.prompt();
    const token = try randomName(run, arena, "exported-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-export && sync && cat /root/e2e-export", .{token}), .expect = &.{token} });

    var buffer: [4096]u8 = undefined;
    const downloads = try arena.dupe(u8, run.path(&buffer, "downloads"));
    try Io.Dir.cwd().createDirPath(io, downloads);
    _ = try p.cdp.call(arena, null, "Browser.setDownloadBehavior", .{ .behavior = "allow", .downloadPath = downloads });
    try p.navigate(arena, start_page);
    const asks: ListStep = .{ .what = "Export asks what", .do = try std.fmt.allocPrint(arena, "button('{s}', 'Export').click(), ''", .{id}), .until = "document.getElementById('ask').open ? document.getElementById('ask-what').innerText : ''" };
    const go = "document.getElementById('ask-what').onchange(), document.getElementById('ask-ok').click(), ''";
    _ = try startSteps(p, arena, &.{
        .{ .what = "the VM is off", .until = try std.fmt.allocPrint(arena, "card('{s}')?.dataset.state === 'off' ? card('{s}').innerText : ''", .{ id, id }) },
        asks,
        .{
            .what = "its disk as qcow2, where the save dialog says",
            .do = try std.fmt.allocPrint(arena,
                \\window.showSaveFilePicker = async (o) => (await navigator.storage.getDirectory()).getFileHandle(o.suggestedName, {{ create: true }}),
                \\  document.getElementById('ask-what').value = 'qcow2', {s}
            , .{go}),
            .until = try std.fmt.allocPrint(arena,
                \\document.getElementById('ask').open ? '' : (async () => {{
                \\  const root = await navigator.storage.getDirectory(); const file = await (await root.getFileHandle('e2e export.qcow2')).getFile();
                \\  let found = false;
                \\  for (let at = 0; at < file.size && !found; at += 1 << 24) found = new TextDecoder('latin1').decode(await file.slice(at, at + (1 << 24) + 100).arrayBuffer()).includes('{s}');
                \\  const magic = await file.slice(0, 3).text(); await root.removeEntry('e2e export.qcow2');
                \\  return found ? `${{magic}}, ${{file.size >> 20}} MiB, with the guest's file` : `without the guest's file: ${{magic}}, ${{file.size}}`; }})()
            , .{token}),
        },
        asks,
        .{
            .what = "the whole VM as a download",
            .do = "window.showSaveFilePicker = undefined, document.getElementById('ask-what').value = 'vm', " ++ go,
            .until = "document.getElementById('ask').open ? '' : 'done'",
        },
    });
    const file = try std.fmt.allocPrint(arena, "{s}/e2e export.wasmvm", .{downloads});
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (Io.Dir.cwd().statFile(io, file, .{})) |stat| {
            run.log("ok: downloaded: {d} KiB", .{stat.size >> 10});
            break;
        } else |err| if (err != error.FileNotFound) return err;
        if (waited == 300) {
            run.log("FAIL: no download in {s}", .{downloads});
            return error.Timeout;
        }
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    _ = try startSteps(p, arena, &.{
        .{ .what = "Delete", .do = try std.fmt.allocPrint(arena, "button('{s}', 'Delete').click(), ''", .{id}), .until = "document.getElementById('ask').open ? 'asks' : ''" },
        .{ .what = "deleted", .do = "document.getElementById('ask-ok').click(), ''", .until = try std.fmt.allocPrint(arena, "!document.getElementById('ask').open && !card('{s}') ? 'gone' : ''", .{id}) },
    });
    try dropFile(p, arena, file);
    const made = try startSteps(p, arena, &.{
        .{ .what = "its file, dropped", .until = "document.getElementById('ask').open && document.getElementById('ask-name').value === 'e2e export' ? document.getElementById('ask-text').innerText : ''" },
        .{ .what = "opened", .do = "document.getElementById('ask-ok').click(), ''", .until = "document.getElementById('ask').open ? '' : [...document.querySelectorAll('.vm')].find((c) => c.querySelector('h3').textContent === 'e2e export' && c.dataset.state === 'off')?.dataset.vm ?? ''" },
    });
    if (std.mem.eql(u8, made, id)) return error.CheckFailed;
    const given = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\import('./vms.js').then((m) => m.updateVm('{s}', (r) => ({{ ...r, shares: [{{ name: 'work', kind: 'opfs', dir: 'e2e-work', ro: false }}] }}))).then((r) => String(r.shares.length))
    , .{made}));
    if (!std.mem.eql(u8, given, "1")) return error.CheckFailed;
    try p.navigate(arena, try std.fmt.allocPrint(arena, console_url ++ "#display=1", .{ site, made, run.options.mem, run.options.smp }));
    try p.prompt();
    _ = try p.check(arena, .{ .command = "cat /root/e2e-export", .expect = &.{token} });
    // It's of the site's image, but the file could be anybody's: a key on the display isn't enough.
    _ = try p.evaluate(arena, "document.getElementById('screen').focus(), ''");
    try typeOnCanvas(p, arena, "\n");
    try guestCopies(p, arena, "opened", "false true");
    // (Nobody ticked the box, and this address names no folder: the visitor's isn't the page's default for it, and
    // a further one, given to it before the start, is a directory of that one.)
    const folder = try p.evaluate(arena, "window.vmShare === null && !window.vmLive.share && window.vmShares.list.length === 0 ? window.vmShares.off : ''");
    if (std.mem.indexOf(u8, folder, "there is none: this machine was opened from a file") == null) {
        run.log("FAIL: the machine made of the file has a shared folder, or doesn't say why not: {s}; {s}", .{ folder, try p.evaluate(arena, "document.getElementById('status').textContent") });
        return error.CheckFailed;
    }
    run.log("ok: the machine made of the file has no shared folder: {s}", .{folder});
    try p.open(arena, .plain);
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena, "window.vmVms.remove('{s}').then(() => '')", .{made}));
}

/// The number in "vda=<number>=".
fn sectorsOf(text: []const u8) []const u8 {
    var parts = std.mem.splitScalar(u8, text[std.mem.find(u8, text, "vda=").?..], '=');
    _ = parts.first();
    return parts.next() orelse "";
}

/// What tells a machine from its clone: its network card's MAC address and its random numbers.
const Identity = struct { mac: []const u8, random: []const u8 };

fn identity(p: *Page, arena: std.mem.Allocator) !Identity {
    const text = try p.check(arena, .{ .command = "echo \"id=$(cat /sys/class/net/eth0/address)=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \\n')=\"", .expect = &.{"id=52:54:00:"} });
    var parts = std.mem.splitScalar(u8, text[std.mem.find(u8, text, "id=").?..], '=');
    _ = parts.first();
    return .{ .mac = parts.next() orelse return error.BadAnswer, .random = parts.next() orelse return error.BadAnswer };
}

/// The start page's list of VMs in a second tab, while the page's tab runs the image's default VM:
/// it says so and doesn't start it again; VM `id` (off, with disk writes) is renamed and cloned
/// there. Returns the clone's id, null if the page has no start page.
fn vmList(p: *Page, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
    const default = try p.evaluate(arena, "window.vmVms.current.id");
    const steps = [_]ListStep{
        .{
            .what = "the default VM is shown as running in another tab, the second one as off",
            .until = try std.fmt.allocPrint(arena, "card('{s}')?.dataset.state === 'running' && button('{s}', 'Start').disabled && card('{s}')?.dataset.state === 'off' ? card('{s}').innerText : ''", .{ default, default, id, id }),
        },
        .{
            .what = "Delete of the running one is refused",
            .do = try std.fmt.allocPrint(arena, "button('{s}', 'Delete').click(), ''", .{default}),
            .until = "document.getElementById('ask').open && document.getElementById('ask-ok').hidden ? document.getElementById('ask-text').innerText : ''",
        },
        .{
            .what = "Rename",
            .do = try std.fmt.allocPrint(arena, "document.getElementById('ask').close(), button('{s}', 'Rename').click(), document.getElementById('ask-name').value = 'My <i>box</i>', document.getElementById('ask-ok').click(), ''", .{id}),
            .until = try std.fmt.allocPrint(arena, "!document.getElementById('ask').open && card('{s}').querySelector('h3').innerHTML === 'My &lt;i&gt;box&lt;/i&gt;' ? card('{s}').innerText : ''", .{ id, id }),
        },
        .{
            .what = "Clone asks for a name",
            .do = try std.fmt.allocPrint(arena, "button('{s}', 'Clone').click(), ''", .{id}),
            .until = "document.getElementById('ask').open && document.getElementById('ask-name').value === 'My <i>box</i> copy' ? document.getElementById('ask-text').innerText : ''",
        },
        .{
            .what = "cloned",
            .do = "document.getElementById('ask-ok').click(), ''",
            .until = "document.getElementById('ask').open ? '' : [...document.querySelectorAll('.vm')].find((c) => c.querySelector('h3').textContent === 'My <i>box</i> copy' && c.dataset.state === 'off')?.dataset.vm ?? ''",
        },
    };
    return listSteps(p, arena, &steps);
}

/// VMs `id` and `clone` deleted from the start page, one after the other.
fn vmDelete(p: *Page, arena: std.mem.Allocator, id: []const u8, clone: []const u8) !void {
    var steps: [4]ListStep = undefined;
    for ([_][]const u8{ id, clone }, 0..) |vm, k| {
        steps[2 * k] = .{
            .what = "Delete says what goes",
            .do = try std.fmt.allocPrint(arena, "button('{s}', 'Delete').click(), ''", .{vm}),
            .until = "document.getElementById('ask').open && /wrote to its disk \\(.* [KMG]B\\)/.test(document.getElementById('ask-text').innerText) ? document.getElementById('ask-text').innerText : ''",
        };
        steps[2 * k + 1] = .{
            .what = "deleted: its card and its files are gone, the others' stay",
            .do = "document.getElementById('ask-ok').click(), ''",
            .until = try std.fmt.allocPrint(arena,
                \\(async () => {{ const root = await (await navigator.storage.getDirectory()).getDirectoryHandle('wasm-vm'); const names = [];
                \\  for (const dir of ['vms', 'disks']) for await (const name of (await root.getDirectoryHandle(dir)).keys()) names.push(name);
                \\  return !document.getElementById('ask').open && !card('{s}') && !names.includes('{s}') && names.length > 1 ? names.join(' ') : ''; }})()
            , .{ vm, vm }),
        };
    }
    _ = try listSteps(p, arena, &steps);
}

/// `do` is evaluated, then the file `drop` dropped on the page, until `until` gives a text.
const ListStep = struct { what: []const u8, do: []const u8 = "''", drop: ?[]const u8 = null, until: []const u8 };

/// Carries out `steps` on the start page, in a tab of its own; returns what the last one gave, null
/// if the page has no start page.
fn listSteps(p: *Page, arena: std.mem.Allocator, steps: []const ListStep) !?[]const u8 {
    const run = p.run;
    const site = run.page_url[0 .. std.mem.findAny(u8, run.page_url, "?#") orelse run.page_url.len];
    if (!std.mem.endsWith(u8, site, "console.html")) return null;
    const target = try p.cdp.call(arena, null, "Target.createTarget", .{ .url = site[0 .. site.len - "console.html".len] });
    const target_id = getString(target, "targetId") orelse return error.BadAnswer;
    defer _ = p.cdp.call(arena, null, "Target.closeTarget", .{ .targetId = target_id }) catch {};
    const attached = try p.cdp.call(arena, null, "Target.attachToTarget", .{ .targetId = target_id, .flatten = true });
    var tab: Page = .{ .run = run, .cdp = p.cdp, .session = getString(attached, "sessionId") orelse return error.BadAnswer };
    return try startSteps(&tab, arena, steps);
}

/// The same in `tab`, which has the start page.
fn startSteps(tab: *Page, arena: std.mem.Allocator, steps: []const ListStep) ![]const u8 {
    const run = tab.run;
    // (`card(id)`, `button(id, text)` and what the dialog says, for the steps below.)
    const helpers =
        \\window.vmLanding.ready.then(() => { window.card = (id) => document.querySelector(`[data-vm="${id}"]`);
        \\  window.button = (id, text) => [...card(id).querySelectorAll('button')].find((b) => b.textContent === text); return 'ready'; })
    ;
    _ = try tab.soon(arena, helpers, 60) orelse return error.Timeout;
    var last: []const u8 = "";
    for (steps) |step| {
        _ = try tab.evaluate(arena, step.do);
        if (step.drop) |path| try dropFile(tab, arena, path);
        const got = try tab.soon(arena, step.until, 30) orelse {
            run.log("FAIL: the start page's list: {s}; the page: {s}", .{ step.what, try tab.evaluate(arena, "document.body.innerText.slice(0, 1500)") });
            return error.CheckFailed;
        };
        run.log("ok: the start page's list: {s}: {s}", .{ step.what, try std.mem.replaceOwned(u8, arena, got, "\n", " ") });
        last = got;
    }
    return last;
}

/// A CD image in a machine: inserted, read, in a snapshot, ejected.
fn cdImage(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    // Its last file ends in the middle of the page's last chunk of it.
    const big = try arena.alloc(u8, 3 * 1024 * 1024 + 12345);
    run.io.random(big);
    // The image's own system is on it too, started with one more word on its command line.
    const from = run.options.image orelse try std.fmt.allocPrint(arena, "{s}/image", .{run.options.root});
    const dir = Io.Dir.cwd().openDir(run.io, from, .{}) catch |err| {
        // (A deployed site is tested from a checkout without one.)
        if (err != error.FileNotFound or run.options.url == null) return err;
        return run.log("skipped: no image in {s} to make a CD image of", .{from});
    };
    defer dir.close(run.io);
    const Spec = struct { kernel: []const u8, initrd: []const u8, append: []const u8 };
    const spec = try std.json.parseFromSliceLeaky(Spec, arena, try dir.readFileAlloc(run.io, "vm.json", arena, .limited(64 << 20)), .{ .ignore_unknown_fields = true });
    const files = [_]iso.File{
        .{ .name = "BIG.BIN;1", .data = big },
        .{ .name = "BOOT/GRUB/GRUB.CFG;1", .data = try std.fmt.allocPrint(arena, "menuentry --hotkey=e 'e2e' {{\n  linux /boot/kernel {s} from=e2e-cd ---\n  initrd /boot/initrd\n}}\n", .{spec.append}) },
        .{ .name = "BOOT/INITRD.;1", .data = try dir.readFileAlloc(run.io, spec.initrd, arena, .limited(64 << 20)) },
        .{ .name = "BOOT/KERNEL.;1", .data = try dir.readFileAlloc(run.io, spec.kernel, arena, .limited(64 << 20)) },
        .{ .name = "HELLO.TXT;1", .data = "hello from a CD\n" },
    };
    var buffer: [4096]u8 = undefined;
    const path = try arena.dupe(u8, run.path(&buffer, "e2e.iso"));
    const image = try iso.build(arena, &files);
    try Io.Dir.cwd().writeFile(run.io, .{ .sub_path = path, .data = image });
    var sums: [2][]const u8 = undefined;
    for ([_]iso.File{ files[0], files[files.len - 1] }, &sums) |f, *sum| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(f.data, &digest, .{});
        sum.* = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    }

    try p.open(arena, .plain);
    const id = try p.evaluate(arena, "window.vmVms.create('e2e iso').then((vm) => vm.id)");
    const settings = try std.fmt.allocPrint(arena, "button('{s}', 'Settings').click(), ''", .{id});
    const ready = "document.getElementById('setup-what').textContent === 'Settings of e2e iso' && !document.getElementById('cd-add').disabled ? 'yes' : ''";
    const asked = "document.getElementById('ask').open ? document.getElementById('ask-title').innerText + ' ' + document.getElementById('ask-text').innerText : ''";
    const listed = "!document.getElementById('ask').open && /e2e\\.iso[^]*CD\\/DVD image/.test(document.getElementById('disks').innerText) ? document.getElementById('disks').innerText : ''";
    _ = try listSteps(p, arena, &.{
        .{ .what = "a VM's settings", .do = settings, .until = ready },
        .{ .what = "a CD image dropped there: asked first", .drop = path, .until = asked },
        .{ .what = "a new machine of it", .do = "document.getElementById('ask-ok').click(), ''", .until = "!document.getElementById('ask').open && document.getElementById('f-name').value === 'e2e' && /e2e\\.iso[^]*CD\\/DVD image/.test(document.getElementById('disks').innerText) ? document.getElementById('summary').innerText : ''" },
        .{ .what = "the VM's settings again", .do = settings, .until = ready },
        .{ .what = "the CD image dropped again", .drop = path, .until = asked },
        .{ .what = "inserted", .do = "document.getElementById('ask-into').value = 'this', document.getElementById('ask-ok').click(), ''", .until = listed },
    }) orelse return run.log("skipped: the page has no start page", .{});

    const base = run.page_url[0 .. std.mem.findScalar(u8, run.page_url, '?') orelse run.page_url.len];
    const url = try std.fmt.allocPrint(arena, "{s}?vm={s}&mem={s}&smp={d}", .{ base, id, run.options.mem, run.options.smp });
    const fresh = try std.fmt.allocPrint(arena, "{s}&fresh=1", .{url});
    try p.navigate(arena, fresh);
    try readAgain(p, arena, path);
    try p.prompt();
    const booted = "grep -c from=e2e-cd /proc/cmdline | sed s/^/cd=/";
    _ = try p.check(arena, .{ .command = booted, .expect = &.{"cd=1"} });
    const mount = "mount -t iso9660 -o ro /dev/sr0 /mnt && sha256sum /mnt/big.bin /mnt/hello.txt";
    // (First: Linux unlocks the drive after a refused write, whoever else uses it.)
    const size = try std.fmt.allocPrint(arena, "size={d}=", .{image.len / 512});
    _ = try p.check(arena, .{ .command = "echo size=$(cat /sys/block/sr0/size)=; dd if=/dev/zero of=/dev/sr0 bs=2048 count=1 conv=fsync || echo refused-$((40 + 2))", .expect = &.{ size, "refused-42" } });
    _ = try p.check(arena, .{ .command = mount, .expect = &sums });

    const meta = try p.evaluate(arena, "window.vmSnapshot.take().then((m) => m.id)");
    const resumed = try std.fmt.allocPrint(arena, "{s}&resume={s}", .{ url, meta });
    try p.navigate(arena, resumed);
    try readAgain(p, arena, path);
    _ = try p.waitFor(.resumed, 0, 120);
    p.kind = .resumed;
    _ = try p.check(arena, .{ .command = "echo 3 > /proc/sys/vm/drop_caches; sha256sum /mnt/big.bin", .expect = sums[0..1] });

    // Another one while the machine runs: not while it's mounted, unless the visitor says so.
    const second = try arena.dupe(u8, run.path(&buffer, "second.iso"));
    try Io.Dir.cwd().writeFile(run.io, .{ .sub_path = second, .data = try iso.build(arena, &.{.{ .name = "HELLO.TXT;1", .data = "hello from the second CD\n" }}) });
    const dialog = "document.getElementById('cd-dialog')";
    const press = "[...document.querySelectorAll('#cd-dialog .disks button')].find((b) => b.textContent === '{s}').click(), ''";
    _ = try p.evaluate(arena, "document.getElementById('cd-button').click(), ''");
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena, press, .{"Eject"}));
    const steps = [_]struct { what: []const u8, until: []const u8 }{
        .{ .what = "a mounted CD isn't ejected", .until = "/The guest uses e2e\\.iso/.test(" ++ dialog ++ ".innerText) && /Eject anyway/.test(" ++ dialog ++ ".innerText) ? " ++ dialog ++ ".innerText : ''" },
        .{ .what = "the guest ejected it", .until = "/Empty/.test(" ++ dialog ++ ".innerText) ? " ++ dialog ++ ".innerText : ''" },
        .{ .what = "another one", .until = "/second\\.iso/.test(" ++ dialog ++ ".querySelector('.disks').innerText) ? " ++ dialog ++ ".innerText : ''" },
    };
    for (steps, 0..) |step, k| {
        if (k == 1) {
            // (An open dialog has the keys.)
            _ = try p.evaluate(arena, dialog ++ ".close(), ''");
            _ = try p.check(arena, .{ .command = "umount /mnt && eject /dev/sr0 && echo out-$((40 + 2)); mount -t iso9660 /dev/sr0 /mnt || echo empty-$((40 + 2))", .expect = &.{ "out-42", "empty-42" } });
            _ = try p.evaluate(arena, "document.getElementById('cd-button').click(), ''");
        }
        if (k == 2) {
            // (With the file input, its dialog left out: that takes a person, and headless Chrome cancels it at
            // once, maybe before the file is there.)
            _ = try p.evaluate(arena, "delete window.showOpenFilePicker, " ++ dialog ++ ".querySelector('input[type=file]').click = () => {}, ''");
            _ = try p.evaluate(arena, try std.fmt.allocPrint(arena, press, .{"Insert"}));
            const input = try p.cdp.call(arena, p.session, "Runtime.evaluate", .{ .expression = dialog ++ ".querySelector('input[type=file]')" });
            const object = getString(input.object.get("result") orelse return error.BadAnswer, "objectId") orelse return error.BadAnswer;
            _ = try p.cdp.call(arena, p.session, "DOM.setFileInputFiles", .{ .files = [_][]const u8{second}, .objectId = object });
        }
        const got = try p.waitEvaluate(arena, step.until, 60) orelse {
            run.log("FAIL: {s}: {s}", .{ step.what, try p.evaluate(arena, dialog ++ ".innerText") });
            return error.CheckFailed;
        };
        run.log("ok: {s}: {s}", .{ step.what, try oneLine(arena, got) });
    }
    _ = try p.evaluate(arena, dialog ++ ".close(), ''");
    _ = try p.check(arena, .{ .command = "mount -t iso9660 /dev/sr0 /mnt && cat /mnt/hello.txt", .expect = &.{"hello from the second CD"} });

    // Ejected, the page itself elsewhere: the machine has to be off.
    _ = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = "about:blank" });
    _ = try listSteps(p, arena, &.{
        .{ .what = "its settings again", .do = settings, .until = ready },
        .{ .what = "Eject asks", .do = "document.querySelector('#disks button[aria-label=\"Eject second.iso\"]').click(), ''", .until = asked },
        .{ .what = "ejected", .do = "document.getElementById('ask-ok').click(), ''", .until = "!document.getElementById('ask').open && document.getElementById('disks').children.length === 1 ? 'yes' : ''" },
    });
    try p.navigate(arena, resumed);
    if (p.waitFor(.resumed, 0, 120)) |_| {
        run.log("FAIL: a snapshot with the CD resumed without it", .{});
        return error.CheckFailed;
    } else |err| if (err != error.PageStopped) return err;
    if (std.mem.find(u8, p.stop_reason.items, "taken with the CD/DVD image e2e.iso") == null) {
        run.log("FAIL: the page stopped: {s}", .{p.stop_reason.items});
        return error.CheckFailed;
    }
    run.log("ok: refused: {s}", .{p.stop_reason.items});
    try p.navigate(arena, fresh);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "mount -t iso9660 /dev/sr0 /mnt || echo empty-$((40 + 2))", .expect = &.{"empty-42"} });

    // Copied into the browser: the page asks for no file, and the copy goes with its machine.
    _ = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = "about:blank" });
    const copies = "(async () => { const names = []; for await (const name of (await (await (await navigator.storage.getDirectory()).getDirectoryHandle('wasm-vm')).getDirectoryHandle('files', { create: true })).keys()) names.push(name); return names; })()";
    _ = try listSteps(p, arena, &.{
        .{ .what = "its settings again", .do = settings, .until = ready },
        .{ .what = "the CD image again", .drop = path, .until = asked },
        .{ .what = "copied", .do = "document.getElementById('ask-into').value = 'this', document.getElementById('ask-how').value = 'copy', document.getElementById('ask-ok').click(), ''", .until = listed },
    });
    try Io.Dir.cwd().deleteFile(run.io, path);
    try p.navigate(arena, fresh);
    try p.prompt();
    _ = try p.check(arena, .{ .command = mount, .expect = &sums });
    // As after an installation: a reboot, and from then on the disk.
    _ = try p.evaluate(arena, "document.querySelector('.xterm-helper-textarea')?.focus(), ''");
    try p.cdp.typeText(arena, p.session, "reboot\n");
    const offered = "[...document.querySelectorAll('#toasts button')].find((b) => b.textContent === 'Start from the disk')";
    if (try p.waitEvaluate(arena, "window.vmBoots === 2 && " ++ offered ++ " ? 'yes' : ''", 120) == null) {
        run.log("FAIL: no \"Start from the disk\" after a reboot from the CD", .{});
        return error.CheckFailed;
    }
    _ = try p.evaluate(arena, offered ++ ".click(), ''");
    try startedAgain(p, arena, "Start from the disk", 3);
    _ = try p.check(arena, .{ .command = booted, .expect = &.{"cd=0"} });
    _ = try p.check(arena, .{ .command = "mount -t iso9660 /dev/sr0 /mnt && echo in-$((40 + 2))", .expect = &.{"in-42"} });
    // (The CD's system may be anybody's, and has had the disk: clipboard.js.)
    const source = try p.evaluate(arena, try std.fmt.allocPrint(arena, "import('./vms.js').then((m) => m.readVm('{s}')).then((vm) => String(vm.source))", .{id}));
    if (!std.mem.eql(u8, source, "file")) {
        run.log("FAIL: a machine that started from a CD counts as from \"{s}\", not as from a file", .{source});
        return error.CheckFailed;
    }
    _ = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = "about:blank" });
    _ = try listSteps(p, arena, &.{
        .{ .what = "Delete says what goes", .do = try std.fmt.allocPrint(arena, "button('{s}', 'Delete').click(), ''", .{id}), .until = "/the copy of e2e\\.iso/.test(document.getElementById('ask-text').innerText) ? document.getElementById('ask-text').innerText : ''" },
        .{ .what = "deleted, the copy too", .do = "document.getElementById('ask-ok').click(), ''", .until = "!document.getElementById('ask').open && " ++ copies ++ ".then((names) => (names.length === 0 ? 'gone' : ''))" },
    });
}

/// "A disk file" on the start page: the visitor's raw image read in place, then copied.
fn diskFile(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const io = run.io;
    const site = run.page_url[0 .. std.mem.findAny(u8, run.page_url, "?#") orelse run.page_url.len];
    if (!std.mem.endsWith(u8, site, "console.html")) return error.BadAnswer;
    const start_page = site[0 .. site.len - "console.html".len];
    var buffer: [4096]u8 = undefined;
    const raw = try arena.dupe(u8, run.path(&buffer, "disk.raw"));
    // (The image as files: --image's, else the root's.)
    const from = run.options.image orelse try std.fmt.allocPrint(arena, "{s}/image", .{run.options.root});
    const size = rawDisk(run, arena, from, raw) catch |err| {
        // (A deployed site is tested from a checkout without one.)
        if (err != error.FileNotFound or run.options.url == null) return err;
        return run.log("skipped: no image in {s} to make a disk of", .{from});
    };
    const before = try hashFile(io, arena, raw);

    try startFile(p, arena, start_page, raw);
    const token = try randomName(run, arena, "file-");
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo {s} > /root/e2e-file && sync && cat /root/e2e-file; grep ' / ' /proc/mounts", .{token}), .expect = &.{ token, "/dev/vda2 / ext4 rw" } });
    try overlayInOpfs(p, arena);
    try p.reload(arena);
    try readAgain(p, arena, raw);
    try p.prompt();
    _ = try p.check(arena, .{ .command = "cat /root/e2e-file", .expect = &.{token} });
    const url = try p.evaluate(arena, "location.href");
    if (try hashFile(io, arena, raw) != before) {
        run.log("FAIL: the disk image changed", .{});
        return error.CheckFailed;
    }
    run.log("ok: the disk image is as it was", .{});

    // Changed: refused, and the file as it was works again.
    _ = try p.cdp.call(arena, p.session, "Page.navigate", .{ .url = "about:blank" });
    {
        const file = try Io.Dir.cwd().openFile(io, raw, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, "x", size);
    }
    try p.navigate(arena, url);
    try readAgain(p, arena, raw);
    if (p.waitEvaluate(arena, "''", 60)) |_| {
        run.log("FAIL: a disk image that changed was opened", .{});
        return error.CheckFailed;
    } else |err| if (err != error.PageStopped) return err;
    if (std.mem.find(u8, p.stop_reason.items, "changed since this machine was made from it") == null) {
        run.log("FAIL: the page stopped: {s}", .{p.stop_reason.items});
        return error.CheckFailed;
    }
    run.log("ok: refused: {s}", .{p.stop_reason.items});

    // The same disk as a qcow2 image, whose reader is diskfile.wasm.
    const qcow2 = try arena.dupe(u8, run.path(&buffer, "disk.qcow2"));
    try writeQcow2(run, arena, raw, qcow2);
    try startFile(p, arena, start_page, qcow2);
    _ = try p.check(arena, .{ .command = "ls /root/e2e-file; grep ' / ' /proc/mounts; echo 3 > /proc/sys/vm/drop_caches; dd if=/dev/vda of=/dev/null bs=1M skip=100 count=100 && echo read-$((40 + 2)); dmesg | grep -i 'i/o'", .expect = &.{ "/dev/vda2 / ext4 rw", "No such file", "read-42" }, .reject = &.{"I/O error"}, .timeout_s = 120 });

    // Copied, without a machine that runs.
    try p.navigate(arena, start_page);
    _ = try p.soon(arena, "window.vmLanding.ready.then(() => 'ready')", 60) orelse return error.Timeout;
    const input = try p.cdp.call(arena, p.session, "Runtime.evaluate", .{ .expression = "document.getElementById('disk-file')" });
    const object = getString(input.object.get("result") orelse return error.BadAnswer, "objectId") orelse return error.BadAnswer;
    _ = try p.cdp.call(arena, p.session, "DOM.setFileInputFiles", .{ .files = [_][]const u8{raw}, .objectId = object });
    _ = try p.soon(arena, inForm, 30) orelse return error.Timeout;
    _ = try p.evaluate(arena, "document.getElementById('setup').elements['vm-name'].value = 'Copied', document.getElementById('create').click(), ''");
    const copies =
        \\(async () => { const out = []; const root = await (await navigator.storage.getDirectory()).getDirectoryHandle('wasm-vm');
        \\  for await (const d of (await root.getDirectoryHandle('files')).values()) out.push(Math.round((await (await d.getFileHandle('data')).getFile()).size / 1e6) + ' MB');
        \\  const card = [...document.querySelectorAll('.vm')].find((c) => c.querySelector('h3').textContent === 'Copied');
    ;
    const copied = try p.soon(arena, copies ++ "return !document.getElementById('ask').open && card && out.length === 1 ? `${out} for ${card.innerText}` : ''; })()", 240) orelse {
        run.log("FAIL: no copy within 240 s: {s}", .{try p.evaluate(arena, "document.getElementById('ask').innerText")});
        return error.Timeout;
    };
    run.log("ok: copied into the browser: {s}", .{try oneLine(arena, copied)});
    _ = try p.evaluate(arena, "[...document.querySelectorAll('.vm')].find((c) => c.querySelector('h3').textContent === 'Copied').querySelector('.danger').click(), ''");
    const asked = try p.soon(arena, "document.getElementById('ask').open && /the copy of disk.raw/.test(document.getElementById('ask-text').innerText) ? document.getElementById('ask-text').innerText : ''", 30) orelse return error.Timeout;
    _ = try p.evaluate(arena, "document.getElementById('ask-ok').click(), ''");
    _ = try p.soon(arena, copies ++ "return !document.getElementById('ask').open && !card && out.length === 0 ? 'gone' : ''; })()", 30) orelse return error.Timeout;
    run.log("ok: deleted, the copy too: {s}", .{try oneLine(arena, asked)});
    try Io.Dir.cwd().deleteFile(io, raw);
    try Io.Dir.cwd().deleteFile(io, qcow2);
}

/// The start page's summary once its form has a disk file (disk.raw, disk.qcow2).
const inForm = "((text) => (/disk\\.\\w+ \\(a disk file\\)/.test(text) ? text : ''))(document.getElementById('summary').innerText)";

/// The file dropped on the start page (the page gets a handle of it, as Chrome gives it for a drop by
/// hand), used in place by a new machine, which boots to its prompt.
fn startFile(p: *Page, arena: std.mem.Allocator, start_page: []const u8, path: []const u8) !void {
    const run = p.run;
    try p.navigate(arena, start_page);
    _ = try p.soon(arena, "window.vmLanding.ready.then(() => 'ready')", 60) orelse return error.Timeout;
    try dropFile(p, arena, path);
    const summary = try p.soon(arena, inForm, 30) orelse {
        run.log("FAIL: the start page didn't take the file: {s}", .{try p.evaluate(arena, "document.getElementById('ask').innerText")});
        return error.CheckFailed;
    };
    run.log("ok: the start page has the file: {s}", .{try oneLine(arena, summary)});
    _ = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(() => {{ const f = document.getElementById('setup').elements; if (f['file-mode'].value !== 'use') throw new Error('not in place');
        \\  f.smp.value = '{d}'; f.mem.value = '{s}'; document.getElementById('start').click(); return ''; }})()
    , .{ run.options.smp, if (std.mem.eql(u8, run.options.mem, "64")) "64" else "" }));
    try readAgain(p, arena, path);
    try p.prompt();
}

/// Writes the raw image `raw` as a qcow2 one (version 3, clusters of 64 KiB, those that are all zeros
/// left out): the header, the L1 table and the L2 tables, then the data.
fn writeQcow2(run: *Run, arena: std.mem.Allocator, raw: []const u8, path: []const u8) !void {
    const io = run.io;
    const from = try Io.Dir.cwd().openFile(io, raw, .{});
    defer from.close(io);
    const to = try Io.Dir.cwd().createFile(io, path, .{});
    defer to.close(io);
    const cluster_size = 64 << 10;
    const size = (try from.stat(io)).size & ~@as(u64, 511);
    const clusters: usize = @intCast(std.math.divCeil(u64, size, cluster_size) catch unreachable);
    const tables = std.math.divCeil(usize, clusters, cluster_size / 8) catch unreachable;
    // The header's and the L1 table's cluster, then the L2 tables.
    const head = try arena.alloc(u8, (2 + tables) * cluster_size);
    @memset(head, 0);
    @memcpy(head[0..4], "QFI\xfb");
    std.mem.writeInt(u32, head[4..8], 3, .big);
    std.mem.writeInt(u32, head[20..24], 16, .big);
    std.mem.writeInt(u64, head[24..32], size, .big);
    std.mem.writeInt(u32, head[36..40], @intCast(tables), .big);
    std.mem.writeInt(u64, head[40..48], cluster_size, .big);
    std.mem.writeInt(u32, head[100..104], 104, .big);
    for (0..tables) |k| std.mem.writeInt(u64, head[cluster_size + 8 * k ..][0..8], (2 + k) * cluster_size, .big);
    const cluster = try arena.alloc(u8, cluster_size);
    var end: u64 = head.len;
    for (0..clusters) |k| {
        const n = try from.readPositionalAll(io, cluster, k * cluster_size);
        @memset(cluster[n..], 0);
        if (std.mem.allEqual(u8, cluster, 0)) continue;
        try to.writePositionalAll(io, cluster, end);
        std.mem.writeInt(u64, head[2 * cluster_size + 8 * k ..][0..8], end, .big);
        end += cluster_size;
    }
    try to.writePositionalAll(io, head, 0);
    run.log("the same as a qcow2 image of {d} MiB: {s}", .{ end >> 20, path });
}

/// Drops the file on the page.
/// (The drop comes on another element than the events before it, as on a page that scrolls.)
fn dropFile(p: *Page, arena: std.mem.Allocator, path: []const u8) !void {
    for ([_][]const u8{ "dragEnter", "dragOver", "drop" }, [_]u32{ 400, 400, 200 }) |event, y| {
        _ = try p.cdp.call(arena, p.session, "Input.dispatchDragEvent", .{ .type = event, .x = 400, .y = y, .data = .{ .items = [0]i32{}, .files = [_][]const u8{path}, .dragOperationsMask = 1 } });
    }
}

/// A page loaded again asks whether it may read the disk's file (Chrome forgets the answer with the
/// last page that has the file): yes. (Headless Chrome shows nobody its question. A drop of the file
/// answers it before it is asked.)
fn readAgain(p: *Page, arena: std.mem.Allocator, path: []const u8) !void {
    const button = p.waitEvaluate(arena, "document.getElementById('pick-again').hidden ? window.vmLive ? 'no' : '' : document.getElementById('pick-again').textContent", 60) catch |err| switch (err) {
        error.PageStopped => return,
        else => return err,
    } orelse {
        p.run.log("FAIL: the page neither started nor asked whether it may read the file", .{});
        return error.Timeout;
    };
    if (std.mem.eql(u8, button, "no")) return p.run.log("(the page may still read the file)", .{});
    _ = try p.evaluate(arena,
        \\['dragenter', 'dragover'].forEach((t) => addEventListener(t, (e) => e.preventDefault())), addEventListener('drop', async (e) => {
        \\  e.preventDefault(); e.stopImmediatePropagation(); window.e2eDropped = await e.dataTransfer.items[0].getAsFileSystemHandle();
        \\}, true), ''
    );
    try dropFile(p, arena, path);
    _ = try p.waitEvaluate(arena, "window.e2eDropped ? 'yes' : ''", 30) orelse return error.Timeout;
    _ = try p.evaluate(arena, "document.getElementById('pick-again').click(), ''");
    p.run.log("ok: the page asked before it read the file again: \"{s}\"", .{button});
}

fn oneLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "\n", " ");
}

fn hashFile(io: Io, arena: std.mem.Allocator, path: []const u8) !u64 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const piece = try arena.alloc(u8, 4 << 20);
    var hash: std.hash.XxHash64 = .init(0);
    var at: u64 = 0;
    while (true) {
        const n = try file.readPositionalAll(io, piece, at);
        hash.update(piece[0..n]);
        at += n;
        if (n < piece.len) return hash.final();
    }
}

/// Writes a raw disk image to `path` that starts by itself what the image in the directory `from` does:
/// an MBR, a FAT partition with the kernel, the initrd and an extlinux.conf, and the image's disk.
/// Returns its size.
fn rawDisk(run: *Run, arena: std.mem.Allocator, from: []const u8, path: []const u8) !u64 {
    const io = run.io;
    const dir = try Io.Dir.cwd().openDir(io, from, .{});
    defer dir.close(io);
    const Spec = struct { kernel: []const u8, initrd: []const u8, append: []const u8, disk: struct { size: u64, chunk_size: u32, compression: []const u8, chunks: []const ?[]const u8 } };
    const spec = try std.json.parseFromSliceLeaky(Spec, arena, try dir.readFileAlloc(io, "vm.json", arena, .limited(64 << 20)), .{ .ignore_unknown_fields = true });
    const append = try std.mem.replaceOwned(u8, arena, spec.append, "root=/dev/vda ", "root=/dev/vda2 ");
    const boot_size = 64 << 20;
    const boot_part = try images.fat.build(arena, &.{
        .{ .name = "kernel", .data = try dir.readFileAlloc(io, spec.kernel, arena, .limited(boot_size)) },
        .{ .name = "initrd", .data = try dir.readFileAlloc(io, spec.initrd, arena, .limited(boot_size)) },
        .{ .name = "extlinux/extlinux.conf", .data = try std.fmt.allocPrint(arena, "LABEL e2e\n  LINUX /kernel\n  INITRD /initrd\n  APPEND {s}\n", .{append}) },
    }, .{ .size = boot_size, .type = .fat16 });
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    // The partitions' type, first sector and sectors, from 1 MiB on.
    const parts = [_]struct { u8, u32, u32 }{ .{ 0x0e, 2048, boot_size / 512 }, .{ 0x83, 2048 + boot_size / 512, @intCast(spec.disk.size / 512) } };
    var mbr: [512]u8 = @splat(0);
    for (parts, 0..) |part, k| {
        const entry = mbr[446 + 16 * k ..][0..16];
        entry[4] = part[0];
        std.mem.writeInt(u32, entry[8..12], part[1], .little);
        std.mem.writeInt(u32, entry[12..16], part[2], .little);
    }
    mbr[510..512].* = .{ 0x55, 0xaa };
    try file.writePositionalAll(io, &mbr, 0);
    try file.writePositionalAll(io, boot_part, @as(u64, parts[0][1]) * 512);
    const root = @as(u64, parts[1][1]) * 512;
    try file.setLength(io, root + spec.disk.size);
    const chunk = try arena.alloc(u8, spec.disk.chunk_size);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    for (spec.disk.chunks, 0..) |hash, k| {
        const stored = try dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "chunks/{s}", .{hash orelse continue}), run.gpa, .limited(64 << 20));
        defer run.gpa.free(stored);
        const at = root + k * @as(u64, spec.disk.chunk_size);
        if (std.mem.eql(u8, spec.disk.compression, "none")) {
            try file.writePositionalAll(io, stored, at);
            continue;
        }
        var in: Io.Reader = .fixed(stored);
        var inflate: std.compress.flate.Decompress = .init(&in, .raw, window);
        try inflate.reader.readSliceAll(chunk);
        try file.writePositionalAll(io, chunk, at);
    }
    run.log("a raw disk image of {d} MiB: {s}", .{ (root + spec.disk.size) >> 20, path });
    return root + spec.disk.size;
}

/// `#share=opfs:<dir>`: a file from the page in the guest, and one from the guest in the page. An
/// image without the demo's mount (`--e2e-image=`) gets it mounted by hand at the same place.
fn share(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .share);
    const from_page = try randomName(run, arena, "from-the-page-");
    const from_guest = try randomName(run, arena, "from-the-guest-");
    const put = try std.fmt.allocPrint(arena,
        \\(async () => {{ for (let k = 0; !window.vmShare && k < 300; k++) await new Promise((r) => setTimeout(r, 100));
        \\  return String(await window.vmShare.add([new File(['{s}\n'], 'page.txt')])); }})()
    , .{from_page});
    const added = try p.evaluate(arena, put);
    if (!std.mem.eql(u8, added, "1")) {
        run.log("FAIL: the page added {s} files to the share, not 1", .{added});
        return error.CheckFailed;
    }
    run.log("ok: the page added page.txt to OPFS {s}/", .{run.share_dir});
    _ = try p.check(arena, .{
        .command = "(mountpoint -q /root/share || (mkdir -p /root/share && mount -t 9p -o trans=virtio share /root/share)) && cat /root/share/page.txt",
        .expect = &.{from_page},
        .timeout_s = 120,
    });
    _ = try p.check(arena, .{
        .command = try std.fmt.allocPrint(arena, "echo {s} > /root/share/guest.txt && sync && ls /root/share", .{from_guest}),
        .expect = &.{ "guest.txt", "page.txt" },
    });
    const get = try std.fmt.allocPrint(arena,
        \\(async () => {{ const e = (await window.vmShare.list([])).find((e) => e.name === 'guest.txt');
        \\  return e ? (await e.handle.getFile()).text() : ''; }})()
    , .{});
    const got = try p.waitEvaluate(arena, get, 30) orelse "";
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, got, "\n"), from_guest)) {
        run.log("FAIL: guest.txt in OPFS has \"{s}\", not {s}", .{ got, from_guest });
        return error.CheckFailed;
    }
    run.log("ok: the page listed and read guest.txt from OPFS: {s}", .{std.mem.trimEnd(u8, got, "\n")});

    // The panel stays open while the visitor picks files ("Add files" clicks an input outside it), and
    // closes with a click elsewhere.
    const added_open = try p.waitEvaluate(arena,
        \\(() => { const panel = document.getElementById('files'); if (panel.hidden) document.getElementById('files-button').click();
        \\  const add = [...panel.querySelectorAll('button')].find((b) => b.textContent === 'Add files'); if (!add) return '';
        \\  add.click(); return panel.hidden ? 'closed' : 'open'; })()
    , 30) orelse "no button";
    if (!std.mem.eql(u8, added_open, "open")) {
        run.log("FAIL: \"Add files\" in the panel: {s}", .{added_open});
        return error.CheckFailed;
    }
    for ([_][]const u8{ "mousePressed", "mouseReleased" }) |event| {
        _ = try p.cdp.call(arena, p.session, "Input.dispatchMouseEvent", .{ .type = event, .x = 100, .y = 700, .button = "left", .clickCount = 1 });
    }
    _ = try p.waitEvaluate(arena, "document.getElementById('files').hidden ? 'closed' : ''", 10) orelse {
        run.log("FAIL: a click elsewhere didn't close the Files panel", .{});
        return error.CheckFailed;
    };
    run.log("ok: the Files panel stays open for \"Add files\", and closes with a click elsewhere", .{});
    try shareFolder(p, arena);
    try moreShares(p, arena);
}

/// What a guest plays reaches the page, on time (web/sound.js).
fn sound(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .share);
    const have, _ = try p.command(arena, "command -v aplay || echo none", 30);
    if (std.mem.find(u8, have, "none") != null) {
        run.log("skipped: the image has no aplay", .{});
        return;
    }
    const added = try p.evaluate(arena,
        \\(async () => { const rate = 48000, n = 4 * rate, b = new DataView(new ArrayBuffer(44 + 4 * n));
        \\  const text = (at, s) => [...s].forEach((c, i) => b.setUint8(at + i, c.charCodeAt(0)));
        \\  text(0, 'RIFF'); b.setUint32(4, 36 + 4 * n, true); text(8, 'WAVEfmt '); b.setUint32(16, 16, true); b.setUint16(20, 1, true); b.setUint16(22, 2, true);
        \\  b.setUint32(24, rate, true); b.setUint32(28, 4 * rate, true); b.setUint16(32, 4, true); b.setUint16(34, 16, true); text(36, 'data'); b.setUint32(40, 4 * n, true);
        \\  for (let i = 0; i < n; i++) for (const c of [0, 1]) b.setInt16(44 + 4 * i + 2 * c, Math.round(16000 * Math.sin(2 * Math.PI * 440 * i / rate)), true);
        \\  for (let k = 0; !window.vmShare && k < 300; k++) await new Promise((r) => setTimeout(r, 100));
        \\  return String(await window.vmShare.add([new File([b.buffer], 'sine.wav')])); })()
    );
    if (!std.mem.eql(u8, added, "1")) {
        run.log("FAIL: the page added {s} files to the share, not 1", .{added});
        return error.CheckFailed;
    }
    // While it plays: how fast its frames go by, the loudest sample, and how often the page was playing.
    _ = try p.evaluate(arena,
        \\(() => { const e2e = window.e2eSound = { first: null, last: null, peak: 0, playing: 0, looks: 0 };
        \\  setInterval(() => { const s = window.vmSound.stats(); if (s?.state !== 2) return;
        \\    const now = [performance.now(), s.frames]; e2e.first ??= now; e2e.last = now; e2e.looks++; e2e.playing += s.playing; e2e.peak = Math.max(e2e.peak, s.peak); }, 20); return ''; })()
    );
    // (From the disk, so that it's there in time.)
    const text = try p.check(arena, .{
        .command = "(mountpoint -q /root/share || (mkdir -p /root/share && mount -t 9p -o trans=virtio share /root/share)) && cp /root/share/sine.wav /tmp/ && " ++
            "cat /proc/asound/cards && TIMEFORMAT='took %R s' && time aplay -q /tmp/sine.wav; echo \"aplay: $?\"",
        .expect = &.{ "virtio-snd", "aplay: 0" },
        .timeout_s = 120,
    });
    const after = std.mem.find(u8, text, "took ") orelse return error.CheckFailed;
    const seconds = try std.fmt.parseFloat(f64, std.mem.sliceTo(text[after + 5 ..], ' '));
    const heard = try p.evaluate(arena,
        \\(() => { const e = window.e2eSound, s = window.vmSound.stats(); return JSON.stringify({ seconds: (e.last[1] - e.first[1]) / 48000, rate: Math.round((e.last[1] - e.first[1]) * 1000 / (e.last[0] - e.first[0])),
        \\  peak: e.peak, playing: e.playing / e.looks, context: s.context, underruns: s.underruns, skips: s.skips, button: !document.getElementById('sound-button').hidden }); })()
    );
    const Heard = struct { seconds: f64, rate: f64, peak: u32, playing: f64, context: []const u8, button: bool };
    const h = try std.json.parseFromSliceLeaky(Heard, arena, heard, .{ .ignore_unknown_fields = true });
    // (Longer on a busy machine: the program's start, and a guest that was too late with a buffer.)
    if (seconds < 3.9 or seconds > 12 or h.seconds < 3 or h.seconds > 4.2 or h.rate < 30_000 or h.rate > 49_500 or h.peak < 15_900 or h.peak > 16_000 or
        !std.mem.eql(u8, h.context, "running") or h.playing < 0.5 or !h.button)
    {
        run.log("FAIL: 4 s of a sine took aplay {d} s; the page: {s}", .{ seconds, heard });
        return error.CheckFailed;
    }
    run.log("ok: 4 s of a sine took aplay {d} s; the page: {s}", .{ seconds, heard });
    const muted = try p.evaluate(arena,
        \\(() => { const click = (id) => document.getElementById(id).click(); click('sound-button'); const shown = !document.getElementById('sound-menu').hidden;
        \\  click('sound-mute'); return new Promise((done) => setTimeout(() => { const g = window.vmSound.gain.gain.value; click('sound-mute'); click('sound-button');
        \\    done(shown && g < 0.001 && document.getElementById('sound-menu').hidden ? 'muted' : `menu ${shown}, gain ${g}`); }, 500)); })()
    );
    if (!std.mem.eql(u8, muted, "muted")) {
        run.log("FAIL: \"Mute\" in the header's sound menu: {s}", .{muted});
        return error.CheckFailed;
    }
    run.log("ok: \"Mute\" mutes it", .{});
}

/// The visitor's microphone (web/mic.js): the browser's fake one, which beeps.
fn microphone(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .share);
    const have, _ = try p.command(arena, "command -v arecord || echo none", 30);
    if (std.mem.find(u8, have, "none") != null) {
        run.log("skipped: the image has no arecord", .{});
        return;
    }
    _ = try p.evaluate(arena,
        \\(() => { const m = navigator.mediaDevices, get = m.getUserMedia.bind(m); window.e2eAsked = 0;
        \\  m.getUserMedia = (c) => { window.e2eAsked++; return get(c); }; return ''; })()
    );
    // 3 s, and how many of its bytes aren't 0.
    const command = "TIMEFORMAT='took %R s' && time arecord -q -f dat -t raw -d 3 /tmp/heard; echo \"arecord: $?\"; " ++
        "echo \"bytes: $(wc -c < /tmp/heard)\"; echo \"loud: $(tr -d '\\000' < /tmp/heard | wc -c)\"";
    const state =
        \\(async () => { for (let k = 0; window.vmMic.asking && k < 300; k++) await new Promise((r) => setTimeout(r, 100));
        \\  const s = window.vmMic.stats(), b = document.getElementById('mic-button');
        \\  return `asked ${window.e2eAsked}, on ${s.on}, track ${s.track}, button ${b.hidden ? 'hidden' : b.textContent}, in the ring ${s.on ? '-' : s.loud}`; })()
    ;
    const click = "document.getElementById('mic-button').click(); " ++ state;
    for ([_]struct { bool, []const u8, []const u8 }{
        .{ false, state, "asked 0, on false, track null, button Mic, in the ring 0" },
        .{ true, click, "asked 1, on true, track live, button Mic on, in the ring -" },
        .{ false, click, "asked 1, on false, track null, button Mic, in the ring 0" },
    }, 0..) |step, i| {
        const on, const script, const want = step;
        // (The first time the guest records, then the page is looked at: that alone asks for nothing.)
        if (i > 0) try micIs(p, arena, script, want);
        const text = try p.check(arena, .{ .command = command, .expect = &.{ "arecord: 0", "bytes: 576000" }, .timeout_s = 120 });
        const seconds = try numberAfter(f64, text, "took ");
        const loud = try numberAfter(u32, text, "loud: ");
        if (seconds < 2.9 or seconds > 12 or if (on) loud < 1000 else loud != 0) {
            run.log("FAIL: with the microphone {s} 3 s of arecord took {d} s, and {d} of its bytes aren't 0", .{ if (on) "on" else "off", seconds, loud });
            return error.CheckFailed;
        }
        run.log("ok: with the microphone {s} 3 s of arecord took {d} s, and {d} of its bytes aren't 0", .{ if (on) "on" else "off", seconds, loud });
        if (i == 0) try micIs(p, arena, script, want);
    }
}

fn micIs(p: *Page, arena: std.mem.Allocator, script: []const u8, want: []const u8) !void {
    const is = try p.evaluate(arena, script);
    if (std.mem.eql(u8, is, want)) return p.run.log("ok: the microphone: {s}", .{is});
    p.run.log("FAIL: the microphone: {s}, not {s}", .{ is, want });
    return error.CheckFailed;
}

/// The number that follows `name` in `text`, up to the end of its word.
fn numberAfter(comptime T: type, text: []const u8, name: []const u8) !T {
    const at = std.mem.find(u8, text, name) orelse return error.CheckFailed;
    const word = text[at + name.len ..];
    const end = std.mem.findAny(u8, word, " \r\n") orelse word.len;
    return if (T == f64) std.fmt.parseFloat(T, word[0..end]) else std.fmt.parseInt(T, word[0..end], 10);
}

/// Two more shared folders, while the guest runs (web/shares.js): directories of the first one.
fn moreShares(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    // (The guest has looked for it before.)
    _ = try p.check(arena, .{ .command = "ls /root/share/work", .expect = &.{"No such file"} });
    for ([_][]const u8{ "work", "keep" }) |name| {
        const add = try std.fmt.allocPrint(arena,
            \\(async () => {{ const root = await navigator.storage.getDirectory(); const dir = await root.getDirectoryHandle('{s}-{s}', {{ create: true }});
            \\  const out = await (await dir.getFileHandle('host.txt', {{ create: true }})).createWritable(); await out.write('of {s}\n'); await out.close();
            \\  if (document.getElementById('files').hidden) document.getElementById('files-button').click();
            \\  [...document.querySelectorAll('#files button')].find((b) => b.textContent === 'Add folder').click();
            \\  document.getElementById('share-name').value = '{s}'; document.getElementById('share-folder').value = dir.name;
            \\  document.getElementById('share-ro').checked = {}; document.querySelector('.share-dialog [type=submit]').click(); return ''; }})()
        , .{ run.share_dir, name, name, name, std.mem.eql(u8, name, "keep") });
        _ = try p.evaluate(arena, add);
        const added = try p.waitEvaluate(arena, "document.querySelector('.share-dialog') ? document.querySelector('.share-problem').textContent : 'added'", 60) orelse "nothing";
        if (!std.mem.eql(u8, added, "added")) {
            run.log("FAIL: the shared folder {s}: {s}", .{ name, added });
            return error.CheckFailed;
        }
    }
    run.log("ok: \"Files\" added two shared folders while the machine runs", .{});
    _ = try p.check(arena, .{
        .command = "cd /root/share; cat work/host.txt keep/host.txt; echo guest > work/guest.txt && ln -s host.txt work/l && cat work/l work/guest.txt; echo x > keep/new; echo x >> keep/host.txt; rm keep/host.txt; ln work/guest.txt second; ls; cat keep/host.txt; cd",
        .expect = &.{ "of work", "guest", "keep/new: Read-only file system", "keep/host.txt: Read-only file system", "'keep/host.txt': Read-only file system", "Cross-device link", "of keep" },
        .show = true,
    });
    _ = try p.check(arena, .{ .command = "exec 5<> /root/share/work/guest.txt && echo open-$((1 + 1))", .expect = &.{"open-2"} });
    _ = try p.evaluate(arena,
        \\(async () => { const select = document.querySelector('#files select'); select.value = [...select.options].find((o) => o.textContent === '/root/share/work').value; select.dispatchEvent(new Event('change'));
        \\  [...document.querySelectorAll('#files button')].find((b) => b.textContent === 'Remove folder').click(); return ''; })()
    );
    _ = try p.waitEvaluate(arena, "window.vmShares.list.length === 1 && /is gone from the guest/.test(document.getElementById('status').textContent) ? 'gone' : ''", 30) orelse {
        run.log("FAIL: \"Remove folder\" didn't", .{});
        return error.CheckFailed;
    };
    _ = try p.check(arena, .{
        .command = "cat <&5; echo more >&5; exec 5>&-; ls /root/share/work; cat /root/share/keep/host.txt /root/share/page.txt",
        .expect = &.{ "No such file", "of keep" },
        .reject = &.{"guest\r"},
        .show = true,
    });
    const stays = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(async () => {{ const dir = await (await navigator.storage.getDirectory()).getDirectoryHandle('{s}-work'); return (await (await dir.getFileHandle('guest.txt')).getFile()).text(); }})()
    , .{run.share_dir}));
    if (!std.mem.eql(u8, stays, "guest\n")) {
        run.log("FAIL: guest.txt of the folder that was removed has \"{s}\"", .{stays});
        return error.CheckFailed;
    }
    run.log("ok: \"Remove folder\" took it away from the guest, and its files stay", .{});
}

/// A folder dropped on the page, and the same folder downloaded.
fn shareFolder(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const io = run.io;
    var buffer: [4096]u8 = undefined;
    const root = try arena.dupe(u8, run.path(&buffer, "proj"));
    var dir = try Io.Dir.cwd().createDirPathOpen(io, root, .{});
    defer dir.close(io);
    for ([_][]const u8{ "empty", "src/deep er" }) |name| try dir.createDirPath(io, name);
    // Read in more than one piece; nothing; and names with a space and a dot.
    const big = try arena.alloc(u8, 3 << 20);
    io.random(big);
    const files = [_]struct { []const u8, []const u8 }{ .{ "big.bin", big }, .{ "zero", "" }, .{ ".hidden", "a dot\n" }, .{ "src/run.sh", "#!/bin/sh\necho it-runs\n" }, .{ "src/deep er/a file", "deep\n" } };
    var hashes: [files.len][]const u8 = undefined;
    for (files, &hashes) |file, *hash| {
        try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file[1], &digest, .{});
        hash.* = try std.fmt.allocPrint(arena, "{x}  ./{s}", .{ &digest, file[0] });
    }

    const said = "((s) => (/share: (?!adding|downloading \\S+:)/.test(s) ? s : ''))(document.getElementById('status').textContent)";
    _ = try p.evaluate(arena, "document.getElementById('status').textContent = '', ''");
    try dropFile(p, arena, root);
    const added = try p.waitEvaluate(arena, said, 60) orelse "nothing";
    if (std.mem.find(u8, added, "added proj (5 files, 3.15 MB); in the guest: /root/share") == null) {
        run.log("FAIL: a dropped folder: {s}", .{added});
        return error.CheckFailed;
    }
    run.log("ok: dropped a folder: {s}", .{added});
    _ = try p.check(arena, .{
        .command = "cd /root/share/proj && find . -type f -exec sha256sum {} + && find . -type d -empty && ls -A .. src; cd",
        .expect = &(hashes ++ [_][]const u8{"./empty"}),
        .reject = &.{".part"},
        .show = true,
    });

    // Again: asked once, and with "Keep them" what the guest changed stays.
    _ = try p.check(arena, .{ .command = "cd /root/share/proj && echo mine > zero && rm .hidden && chmod 750 src/run.sh && ln -s src/run.sh link && readlink link; cd", .expect = &.{"src/run.sh"} });
    try dropFile(p, arena, root);
    const question = try p.waitEvaluate(arena, "document.getElementById('files-ask').open ? document.getElementById('files-ask').innerText : ''", 60) orelse "none";
    if (std.mem.find(u8, question, "4 of the 5 files are in /root/share already") == null) {
        run.log("FAIL: the question about a folder that is there: {s}", .{question});
        return error.CheckFailed;
    }
    _ = try p.evaluate(arena, "document.getElementById('status').textContent = '', document.querySelector('#files-ask [value=skip]').click(), ''");
    const again = try p.waitEvaluate(arena, said, 60) orelse "nothing";
    if (std.mem.find(u8, again, "added 1 of 5 files (6 B), 4 left as they were") == null) {
        run.log("FAIL: the folder dropped again: {s}", .{again});
        return error.CheckFailed;
    }
    run.log("ok: dropped again, the page asked: {s}", .{again});

    // Its download, into a file of the shared folder (nobody picks one here), for the guest's tar. (The
    // guest's modes and links are written a second after a change.)
    _ = try p.check(arena, .{ .command = "sleep 3; cat /root/share/proj/zero /root/share/proj/.hidden", .expect = &.{ "mine", "a dot" } });
    const save =
        \\(async () => { document.getElementById('status').textContent = '';
        \\  const to = await (await window.vmShare.root()).getFileHandle('proj.tar', { create: true });
        \\  window.showSaveFilePicker = async () => to;
        \\  const row = [...document.querySelectorAll('#files tr')].find((r) => r.querySelector('.name')?.textContent === 'proj/');
        \\  [...row.querySelectorAll('button')].find((b) => b.textContent === 'Download').click(); return ''; })()
    ;
    _ = try p.evaluate(arena, save);
    const saved = try p.waitEvaluate(arena, said, 60) orelse "nothing";
    if (std.mem.find(u8, saved, "downloaded proj.tar (6 files, 3.") == null) {
        run.log("FAIL: the folder's download: {s}", .{saved});
        return error.CheckFailed;
    }
    run.log("ok: downloaded the folder: {s}", .{saved});
    _ = try p.check(arena, .{
        .command = "rm -rf /tmp/t && mkdir /tmp/t && tar -xf /root/share/proj.tar -C /tmp/t && diff -r /root/share/proj /tmp/t/proj && echo the-$((1 + 1))-are-the-same; stat -c '%a %n' /tmp/t/proj/src/run.sh; readlink /tmp/t/proj/link; /tmp/t/proj/link; ls -d /tmp/t/proj/empty",
        .expect = &.{ "the-2-are-the-same", "750 /tmp/t/proj/src/run.sh", "src/run.sh", "it-runs", "/tmp/t/proj/empty" },
        .show = true,
    });

    // Single files: a link's is what it leads to (on the host the link holds its target), a hard link's
    // other name has the data, and nothing comes from outside the share.
    _ = try p.check(arena, .{ .command = "cd /root/share/proj && ln zero second && ln -s /etc/passwd out && sleep 3 && echo links-$((1 + 1)); cd", .expect = &.{"links-2"} });
    const single =
        \\(async () => { const list = await window.vmShare.list(['proj']); const out = [];
        \\  for (const name of ['link', 'second', 'out']) { const e = list.find((e) => e.name === name);
        \\    out.push(await window.vmShare.file(e).then((f) => f.text(), (e) => e.message)); }
        \\  return out.map((t) => t.trim().split('\n').at(-1)).join('; '); })()
    ;
    const singles = try p.waitEvaluate(arena, single, 60) orelse "nothing";
    if (!std.mem.eql(u8, singles, "echo it-runs; mine; the link leads out of the shared folder")) {
        run.log("FAIL: downloads of links: {s}", .{singles});
        return error.CheckFailed;
    }
    run.log("ok: downloads of links: {s}", .{singles});
}

/// Links and the question before what they start (web/trust.js). The other site's name is one no
/// server ever has (RFC 2606's .invalid).
fn link(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const image = "https://other-site.invalid/image/";
    const site = run.page_url[0 .. std.mem.findAny(u8, run.page_url, "?#") orelse run.page_url.len];
    try p.allowLinks(arena, false);
    defer p.allowLinks(arena, true) catch {};
    defer p.kind = null;

    // What the page has fetched of the image (resource timing has the failed fetches too).
    const fetched = "performance.getEntriesByType('resource').some((e) => e.name.includes('other-site.invalid'))";
    const state = "document.getElementById('link')?.open ? JSON.stringify([document.activeElement.textContent, document.getElementById('link-what').innerText, " ++ fetched ++ "]) : ''";
    try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}?image={s}#share=pick", .{ site, image }));
    const asked = try p.waitEvaluate(arena, state, 60) orelse {
        run.log("FAIL: the page didn't ask about a link to {s}", .{image});
        return error.CheckFailed;
    };
    for ([_][]const u8{ "[\"Cancel\"", image, "the folder on this device you picked last", ",false]" }) |part| if (std.mem.find(u8, asked, part) == null) {
        run.log("FAIL: the question about a link doesn't have {s}: {s}", .{ part, asked });
        return error.CheckFailed;
    };
    run.log("ok: the page asks before another site's image, and has asked that site for nothing: {s}", .{asked});
    try p.cdp.typeText(arena, p.session, "\n");
    if (p.waitEvaluate(arena, "''", 30)) |_| {
        run.log("FAIL: Enter (Cancel) didn't end it", .{});
        return error.CheckFailed;
    } else |err| if (err != error.PageStopped) return err;
    if (std.mem.find(u8, p.stop_reason.items, "cancelled") == null or std.mem.eql(u8, try p.evaluate(arena, "String(" ++ fetched ++ ")"), "true")) {
        run.log("FAIL: after Cancel: {s}", .{p.stop_reason.items});
        return error.CheckFailed;
    }
    run.log("ok: Cancel starts nothing: {s}", .{p.stop_reason.items});

    // #reset of the page's own machine: what it has in OPFS stays until the answer, and after a Cancel.
    const stored =
        \\(async () => { const root = await navigator.storage.getDirectory(); const out = [];
        \\  const walk = async (dir, path) => { for await (const [n, h] of dir.entries()) { if (h.kind === 'directory') await walk(h, path + n + '/'); else out.push(path + n); } };
        \\  await walk(root, ''); return out.sort().join('\n'); })()
    ;
    const before = try p.evaluate(arena, stored);
    try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}#reset", .{run.page_url}));
    const reset = try p.waitEvaluate(arena, state, 60) orelse "";
    if (std.mem.find(u8, reset, "wrote to its disk in this browser and all its snapshots are deleted") == null or std.mem.find(u8, reset, "[\"Cancel\"") == null) {
        run.log("FAIL: the question about a link with #reset: {s}", .{reset});
        return error.CheckFailed;
    }
    try p.cdp.typeText(arena, p.session, "\n");
    if (p.waitEvaluate(arena, "''", 30)) |_| {
        run.log("FAIL: Enter (Cancel) didn't end it", .{});
        return error.CheckFailed;
    } else |err| if (err != error.PageStopped) return err;
    const after = try p.evaluate(arena, stored);
    if (!std.mem.eql(u8, before, after)) {
        run.log("FAIL: the machine's files before #reset and after Cancel:\n{s}\n{s}", .{ before, after });
        return error.CheckFailed;
    }
    run.log("ok: a link with #reset asks, and Cancel keeps the browser's {d} files", .{std.mem.countScalar(u8, after, '\n') + @intFromBool(after.len > 0)});

    // The page's own image: its vm.json is fetched, no question.
    const started = "document.getElementById('link')?.open ? 'asked' : performance.getEntriesByType('resource').some((e) => e.name.endsWith('vm.json')) ? 'started' : ''";
    try p.navigate(arena, try p.url(arena, .plain, ""));
    const own = try p.waitEvaluate(arena, started, 60) orelse "nothing";
    if (!std.mem.eql(u8, own, "started")) {
        run.log("FAIL: a link to the site's own image: {s}", .{own});
        return error.CheckFailed;
    }
    run.log("ok: the site's own image starts without a question", .{});

    // The start page, with the other site's image typed into its form.
    const start_page = if (std.mem.endsWith(u8, site, "console.html")) site[0 .. site.len - "console.html".len] else return;
    try p.navigate(arena, start_page);
    _ = try p.waitEvaluate(arena, "document.getElementById('summary')?.childElementCount && window.vmLanding ? 'ready' : ''", 60) orelse return error.Timeout;
    _ = try p.evaluate(arena, "window.vmLanding.ready.then(() => window.vmLanding.show({ ...window.vmLanding.read(), image: '" ++ image ++ "' })).then(() => { window.vmLanding.start(); return ''; })");
    const picked = try p.waitEvaluate(arena, "!location.pathname.endsWith('console.html') ? '' : document.getElementById('link').open ? 'asked' : " ++ fetched ++ " ? 'started' : ''", 60) orelse "nothing";
    if (!std.mem.eql(u8, picked, "started")) {
        run.log("FAIL: the start page's Start: {s}", .{picked});
        return error.CheckFailed;
    }
    run.log("ok: the start page's Start isn't asked about", .{});
}

/// The canvas (as the page reads it back, web/display.js `capture`): its size, the pixels that
/// aren't (nearly) black, the percentage of those in its top 40 rows, and a hash; "" without a
/// display or while it's off.
const canvas_js =
    \\(async () => { if (!window.vmDisplay) return ''; const img = await window.vmDisplay.capture(); if (!img) return '';
    \\  const d = img.data, band = 40 * img.width * 4; let lit = 0, top = 0, hash = 0;
    \\  for (let i = 0; i < d.length; i += 4) { if (d[i] + d[i + 1] + d[i + 2] > 60) { lit++; if (i < band) top++; }
    \\    hash = (Math.imul(hash, 31) + (d[i] << 16 | d[i + 1] << 8 | d[i + 2])) | 0; }
    \\  return JSON.stringify({ width: img.width, height: img.height, lit, top: Math.round(100 * top / (band / 4)), hash }); })()
;
const Canvas = struct { width: u32, height: u32, lit: u32, top: u32, hash: i32 };

fn canvasNow(p: *Page, arena: std.mem.Allocator) !?Canvas {
    const text = try p.evaluate(arena, canvas_js);
    if (text.len == 0) return null;
    return std.json.parseFromSliceLeaky(Canvas, arena, text, .{}) catch error.BadAnswer;
}

/// Waits until the canvas shows something (`lit` pixels at least), or something else than
/// `other`.
fn waitCanvas(p: *Page, arena: std.mem.Allocator, lit: u32, other: ?i32, timeout_s: u32) !Canvas {
    const run = p.run;
    const deadline = run.seconds() + @as(f64, @floatFromInt(timeout_s));
    var last: ?Canvas = null;
    while (true) {
        try p.pollOnce(arena);
        if (p.stopped) return error.PageStopped;
        last = try canvasNow(p, arena);
        if (last) |c| if (c.lit >= lit and (other == null or c.hash != other.?)) return c;
        if (run.seconds() > deadline) {
            run.log("FAIL: the canvas didn't {s} within {d} s: {d} pixels lit, hash {d}", .{
                if (other == null) "show anything" else "change", timeout_s, if (last) |c| c.lit else 0, if (last) |c| c.hash else 0,
            });
            return error.Timeout;
        }
        try run.io.sleep(.fromMilliseconds(250), .awake);
    }
}

/// `#display=1`: fbcon on the canvas, and the keyboard into tty1; on an image with a desktop, the
/// desktop by itself, then `#desktop=0`: tty1 as before.
fn display(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .display);
    _ = try p.check(arena, .{ .command = "cat /sys/class/graphics/fb0/name /sys/class/graphics/fb0/virtual_size", .expect = &.{ "virtio_gpu", "1024,768" } });
    const shown = try waitCanvas(p, arena, 1000, null, 60);
    run.log("ok: the canvas shows something: {d}x{d}, {d} pixels lit", .{ shown.width, shown.height, shown.lit });
    if (!try hasDesktop(p, arena)) {
        try displayConsole(p, arena);
        return display4k(p, arena);
    }

    const before = try desktopUp(p, arena);
    const from = run.output.items.len;
    const t0 = run.seconds();
    _ = try p.evaluate(arena, "document.getElementById('screen').focus(), ''");
    // Typed again (after a Ctrl+U that drops what a first try left on the line) if it didn't come
    // back: output that comes late still counts.
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        if (tries > 0) {
            run.log("no wt-42 yet, {d:.1} s after the first key: typing it again", .{run.seconds() - t0});
            try ctrlOnCanvas(p, arena, 'u');
        }
        try typeOnCanvas(p, arena, "echo wt-$((6*7)) > /dev/ttyAMA0\n");
        if (try outputWithin(p, arena, from, "wt-42", 20)) break;
        if (tries == 2) {
            run.log("FAIL: no \"wt-42\" from the guest, typed 3 times in {d:.1} s", .{run.seconds() - t0});
            _ = p.check(arena, .{ .command = run.options.desktop.logs(), .show = true }) catch {};
            return error.Timeout;
        }
    }
    run.log("ok: keys typed on the canvas reached {s}'s shell: wt-42 on the serial console {d:.1} s after the first key", .{ run.options.desktop.terminal(), run.seconds() - t0 });
    // The typed command and the next prompt add to the terminal's text (more than the panel's
    // clock changes it); a slow display shows it a while later.
    const deadline = run.seconds() + 30;
    var after = before;
    while (after.lit < before.lit + 300) {
        if (run.seconds() > deadline) {
            run.log("FAIL: the terminal's text didn't add to the canvas within 30 s: {d} -> {d} pixels lit", .{ before.lit, after.lit });
            return error.CheckFailed;
        }
        try run.io.sleep(.fromMilliseconds(500), .awake);
        after = (try canvasNow(p, arena)) orelse return error.BadAnswer;
    }
    run.log("ok: the desktop redrew: {d} -> {d} pixels lit", .{ before.lit, after.lit });
    // (Weston's switcher isn't on Alt+Tab.)
    if (run.options.desktop == .xfce) try altTab(p, arena);

    // #desktop=0: the image's display still, without the desktop.
    // (In the mode the page gave it: the desktop demo's is the size of the page.)
    try p.open(arena, .desktop_off);
    const mode = try p.evaluate(arena, "window.vmDisplay.stats().mode.join()");
    _ = try p.check(arena, .{ .command = "cat /sys/class/graphics/fb0/name /sys/class/graphics/fb0/virtual_size", .expect = &.{ "virtio_gpu", mode } });
    _ = try p.check(arena, .{ .command = "grep -o 'wasmvm.desktop=0' /proc/cmdline; pgrep -x 'weston|Xorg' || echo no-desktop", .expect = &.{ "wasmvm.desktop=0", "no-desktop" } });
    if (!std.mem.eql(u8, try p.evaluate(arena, "String(!!window.vmDesktop?.up)"), "false")) {
        run.log("FAIL: #desktop=0: the page says the desktop is up", .{});
        return error.CheckFailed;
    }
    const console = try waitCanvas(p, arena, 1000, null, 60);
    run.log("ok: #desktop=0: no desktop, the canvas shows the console: {d}x{d}, {d} pixels lit", .{ console.width, console.height, console.lit });
    try displayConsole(p, arena);
    try display4k(p, arena);
}

/// The largest mode: the guest's console in it, and all of it on the canvas.
fn display4k(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    try p.open(arena, .display_4k);
    _ = try p.check(arena, .{ .command = "cat /sys/class/graphics/fb0/virtual_size; head -1 /sys/class/drm/card0-Virtual-1/modes", .expect = &.{ "3840,2160", "3840x2160" } });
    const shown = try waitCanvas(p, arena, 1000, null, 60);
    if (shown.width != 3840 or shown.height != 2160) {
        run.log("FAIL: the canvas is {d}x{d}", .{ shown.width, shown.height });
        return error.CheckFailed;
    }
    run.log("ok: 3840x2160: {d} pixels lit; {s}", .{ shown.lit, try p.evaluate(arena, "JSON.stringify((({ mode, scale }) => ({ mode, scale }))(window.vmDisplay.stats()))") });
    try clickLands(p, arena, "3840x2160 in the window", 3001, 1777);
}

/// The "View" menu on the console's display: a click lands on the guest's pixel it was on with the
/// screen larger than it is, as it is, and as large as the window.
fn viewMenu(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const steps = [_]struct { view: []const u8, width: u32, height: u32, expect: []const u8, what: []const u8, x: u32, y: u32 }{
        .{ .view = "fit", .width = 1700, .height = 2000, .expect = "fit 2 true", .what = "Fit to window, twice as large", .x = 777, .y = 333 },
        .{ .view = "100", .width = 1700, .height = 2000, .expect = "100 1 false", .what = "100 %", .x = 400, .y = 501 },
        .{ .view = "auto", .width = 1000, .height = 900, .expect = "auto 1 false", .what = "Auto size", .x = 700, .y = 100 },
    };
    // (A mode of its own, whatever the image's display is, and no larger than what it booted with.)
    _ = try p.evaluate(arena, "window.vmDisplay.setView('fit'), window.vmDisplay.resize(800, 600), ''");
    if (try p.waitEvaluate(arena, "(({ width, height }) => (width === 800 && height === 600 ? 'yes' : ''))(window.vmDisplay.stats())", 30) == null) {
        run.log("FAIL: the guest's screen doesn't become 800x600", .{});
        return error.CheckFailed;
    }
    for (steps) |step| {
        _ = try p.cdp.call(arena, p.session, "Emulation.setDeviceMetricsOverride", .{ .width = step.width, .height = step.height, .deviceScaleFactor = 1, .mobile = false });
        const focused = try p.evaluate(arena, try std.fmt.allocPrint(arena, "document.getElementById('view-button').click(), document.querySelector('#view-menu [data-view=\"{s}\"]').click(), document.activeElement.id", .{step.view}));
        if (!std.mem.eql(u8, focused, "screen")) {
            run.log("FAIL: after a choice in the View menu the focus is on \"{s}\", not on the screen", .{focused});
            return error.CheckFailed;
        }
        // (auto: once the guest's screen has the size of the area, here smaller than the mode it booted
        // with: the kernel's console can't get larger than that.)
        const got = try p.waitEvaluate(arena, try std.fmt.allocPrint(arena,
            \\(() => {{ const s = window.vmDisplay.stats(), a = document.getElementById('display').getBoundingClientRect();
            \\  if (s.view === 'auto' && (s.width !== s.mode[0] || s.width !== (a.width & ~7) || s.height !== Math.floor(a.height))) return '';
            \\  const now = `${{s.view}} ${{s.scale}} ${{s.pixelated}}`; return now === '{s}' ? `${{now}} ${{s.width}}x${{s.height}} ${{location.hash}}` : ''; }})()
        , .{step.expect}), 30) orelse {
            run.log("FAIL: View, {s}: {s}", .{ step.what, try p.evaluate(arena, "JSON.stringify([window.vmDisplay.stats(), window.vmDisplay.area.getBoundingClientRect()])") });
            return error.CheckFailed;
        };
        run.log("ok: View, {s}: {s}", .{ step.what, got });
        try clickLands(p, arena, step.what, step.x, step.y);
    }
    _ = try p.cdp.call(arena, p.session, "Emulation.clearDeviceMetricsOverride", .{});
}

/// A click in the middle of the guest's pixel (`x`, `y`) on the canvas, as the browser sends it, is at that
/// pixel for the guest's tablet (/dev/input/event*).
fn clickLands(p: *Page, arena: std.mem.Allocator, what: []const u8, x: u32, y: u32) !void {
    const run = p.run;
    // The five events of it: ABS_X, ABS_Y, SYN, then BTN_LEFT, SYN (the same position isn't told twice).
    _ = try p.command(arena, "ev=$(grep -l tablet /sys/class/input/event*/device/name | cut -d/ -f5); rm -f /tmp/ev; (dd if=/dev/input/$ev of=/tmp/ev bs=24 count=5 2>/dev/null &)", 30);
    const at = try p.evaluate(arena, try std.fmt.allocPrint(arena,
        \\(() => {{ const r = document.getElementById('screen').getBoundingClientRect(), {{ width, height }} = window.vmDisplay.stats();
        \\  return [r.left + (({d} + 0.5) * r.width) / width, r.top + (({d} + 0.5) * r.height) / height, width, height].join(' '); }})()
    , .{ x, y }));
    var it = std.mem.splitScalar(u8, at, ' ');
    const px = try std.fmt.parseFloat(f64, it.next().?);
    const py = try std.fmt.parseFloat(f64, it.next().?);
    const width = it.next().?;
    const height = it.next().?;
    // (Where the page shows a notice of what it did before, it gets the click: they go by themselves.)
    const top = try std.fmt.allocPrint(arena, "(document.elementFromPoint({d}, {d})?.closest('[id]') ?? document.body).id", .{ px, py });
    if (try p.waitEvaluate(arena, try std.fmt.allocPrint(arena, "{s} === 'screen' ? 'yes' : ''", .{top}), 20) == null) {
        run.log("FAIL: {s}: \"{s}\" is over pixel {d},{d}", .{ what, try p.evaluate(arena, top), x, y });
        return error.CheckFailed;
    }
    for ([_][]const u8{ "mouseMoved", "mousePressed", "mouseReleased" }) |event| {
        _ = try p.cdp.call(arena, p.session, "Input.dispatchMouseEvent", .{ .type = event, .x = px, .y = py, .button = if (event[5] == 'M') "none" else "left", .clickCount = @as(u32, if (event[5] == 'M') 0 else 1) });
        // (The move goes with the page's next frame.)
        try run.io.sleep(.fromMilliseconds(200), .awake);
    }
    const read = try std.fmt.allocPrint(arena, "for i in $(seq 20); do [ $(stat -c %s /tmp/ev) = 120 ] && break; sleep 0.5; done; od -A n -v -t u2 -w24 /tmp/ev | " ++
        "awk '$9 == 3 {{ at[$10] = $11 }} $9 == 1 {{ b = $10 }} END {{ print \"pixel \" int(at[0] * {s} / 32768) \",\" int(at[1] * {s} / 32768) \" button \" b }}'", .{ width, height });
    _ = try p.check(arena, .{ .command = read, .expect = &.{try std.fmt.allocPrint(arena, "pixel {d},{d} button 272", .{ x, y })} });
    run.log("ok: {s}: a click on pixel {d},{d} is there for the guest", .{ what, x, y });
}

/// XFCE: a second terminal opens over the first and has the keyboard, and the "Keys" menu's Alt+Tab
/// gives it back to the first one's window.
fn altTab(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    _ = try p.check(arena, .{ .command = "active() { xprop -root _NET_ACTIVE_WINDOW | sed 's/.*# //; s/,.*//'; }; first=$(active); echo \"first: $first\"", .expect = &.{"first: 0x"} });
    _ = try p.command(arena, "(xfce4-terminal --disable-server > /tmp/second.log 2>&1 &)", 30);
    const steps = [_]struct { op: []const u8, what: []const u8, timeout_s: u32 }{
        .{ .op = "!=", .what = "a second window has the keyboard", .timeout_s = 120 },
        .{ .op = "=", .what = "Alt+Tab from the Keys menu went back to the first window", .timeout_s = 60 },
    };
    for (steps, 0..) |step, i| {
        if (i == 1) _ = try p.evaluate(arena, "document.getElementById('keys-button').click(), document.querySelector('#keys-menu [data-keys=\"alt+Tab\"]').click(), ''");
        const active = try std.fmt.allocPrint(arena, "now=$(active); [ \"${{now%0x0}}\" ] && [ \"$now\" {s} \"$first\" ] && echo active-$((6*7))", .{step.op});
        const deadline = run.seconds() + @as(f64, @floatFromInt(step.timeout_s));
        while (true) {
            const text, _ = try p.command(arena, active, 30);
            if (std.mem.find(u8, text, "active-42") != null) break;
            if (run.seconds() > deadline) {
                run.log("FAIL: not within {d} s: {s}", .{ step.timeout_s, step.what });
                _ = p.check(arena, .{ .command = "active; xprop -root _NET_CLIENT_LIST_STACKING; cat /tmp/second.log", .show = true }) catch {};
                return error.Timeout;
            }
            try run.io.sleep(.fromMilliseconds(500), .awake);
        }
        run.log("ok: {s}", .{step.what});
    }
}

/// Whether the image has a desktop that starts by itself (the desktop demo's service).
fn hasDesktop(p: *Page, arena: std.mem.Allocator) !bool {
    const text, _ = try p.command(arena, "[ -e /etc/init.d/desktop ] && echo desktop-$((6*7))", 60);
    const has = std.mem.find(u8, text, "desktop-42") != null;
    p.run.log("the image has {s}desktop that starts by itself", .{if (has) "a " else "no "});
    return has;
}

/// Waits for the desktop that starts by itself: the page says it's up (its clipboard module, or
/// XFCE's agent, said so) and which, and its terminal's window is on it. Returns the canvas then.
fn desktopUp(p: *Page, arena: std.mem.Allocator) !Canvas {
    const run = p.run;
    const ms = try p.waitEvaluate(arena, "window.vmDesktop?.up ? String(window.vmDesktop.ms) : ''", 300) orelse {
        run.log("FAIL: the desktop didn't come up within 300 s (window.vmDesktop: {s})", .{try p.evaluate(arena, "JSON.stringify(window.vmDesktop ?? null)")});
        _ = p.check(arena, .{ .command = run.options.desktop.logs(), .show = true }) catch {};
        return error.Timeout;
    };
    const name = try p.evaluate(arena, "window.vmDesktop.name ?? ''");
    run.log("ok: the desktop ({s}) came up by itself, {s} ms after the machine started", .{ name, ms });
    const want: []const u8 = switch (run.options.desktop) {
        .weston => "Weston",
        .xfce => "XFCE",
    };
    if (!std.mem.eql(u8, name, want)) {
        run.log("FAIL: the page says the desktop is {s}, not {s}", .{ name, want });
        return error.CheckFailed;
    }
    // Weston is up before its terminal's window is (XFCE's agent says so once the window manager
    // has the terminal's window, which may not be drawn yet): the keys go to that window once it's
    // mapped (it has the keyboard then), so wait for the terminal's shell and for its maximized
    // window on the canvas, twice in a row: the panel and the window's title bar light the top rows
    // (the console's text lights a third of them at most), and the rest is mostly the terminal's
    // black (the desktop's background alone lights all of it).
    const terminal = run.options.desktop.terminal();
    const shell_check = try std.fmt.allocPrint(arena, "t=$(pgrep -x {s}) && pgrep -P $t >/dev/null && echo terminal-$((6*7))", .{terminal});
    const deadline = run.seconds() + 120;
    var dark: u32 = 0;
    var shell = false;
    while (true) {
        if (!shell) {
            const text, _ = try p.command(arena, shell_check, 30);
            shell = std.mem.find(u8, text, "terminal-42") != null;
        }
        const now = (try canvasNow(p, arena)) orelse return error.BadAnswer;
        dark = if (shell and now.top >= 90 and now.lit * 2 < now.width * now.height) dark + 1 else 0;
        if (dark == 2) {
            run.log("ok: {s}'s window is on the desktop ({d} pixels lit, {d}% of the top rows), {d:.1} s after the shell prompt", .{ terminal, now.lit, now.top, run.seconds() - p.prompt_at });
            return now;
        }
        if (run.seconds() > deadline) {
            run.log("FAIL: no {s} window within 120 s of the desktop (its shell: {}, {d} pixels lit, {d}% of the top rows)", .{ terminal, shell, now.lit, now.top });
            _ = p.check(arena, .{ .command = run.options.desktop.logs(), .show = true }) catch {};
            return error.Timeout;
        }
        try run.io.sleep(.fromSeconds(1), .awake);
    }
}

/// Whether `text` is in the guest's output from `from` on within `timeout_s` seconds.
fn outputWithin(p: *Page, arena: std.mem.Allocator, from: usize, text: []const u8, timeout_s: u32) !bool {
    const run = p.run;
    const deadline = run.seconds() + @as(f64, @floatFromInt(timeout_s));
    while (true) {
        try p.pollOnce(arena);
        if (p.stopped) return error.PageStopped;
        if (std.mem.find(u8, run.output.items[@min(from, run.output.items.len)..], text) != null) return true;
        if (run.seconds() > deadline) return false;
        try run.io.sleep(.fromMilliseconds(200), .awake);
    }
}

/// The console on the display: tty1's shell takes keys typed on the canvas.
fn displayConsole(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    // tty1's shell (root is logged in there too) at its prompt, before anything is typed.
    const deadline = run.seconds() + 90;
    while (true) {
        const text, _ = try p.command(arena, "tr -s ' ' < /dev/vcs1 | grep -o 'wasm-vm:~#' | head -1", 30);
        if (std.mem.find(u8, text, "wasm-vm:~#") != null) break;
        if (run.seconds() > deadline) {
            run.log("FAIL: no shell prompt on tty1 within 90 s: {s}", .{text});
            return error.Timeout;
        }
        try run.io.sleep(.fromMilliseconds(500), .awake);
    }
    // The guest's text before anybody used the display: it waits (web/clipboard.js CopyRules).
    try guestCopies(p, arena, "before", "false true");
    try keysMenu(p, arena);
    const before = (try canvasNow(p, arena)) orelse return error.BadAnswer;
    const from = run.output.items.len;
    const t0 = run.seconds();
    _ = try p.evaluate(arena, "document.getElementById('screen').focus(), ''");
    try typeOnCanvas(p, arena, "echo kbd-$((6*7)) > /dev/ttyAMA0\n");
    _ = try p.waitOutput(arena, from, "kbd-42", 60);
    run.log("ok: keys typed on the canvas reached tty1's shell: kbd-42 on the serial console {d:.1} s after the first key", .{run.seconds() - t0});
    try guestCopies(p, arena, "after", "true false");
    // (Once for what was typed.)
    try guestCopies(p, arena, "again", "false true");
    const after = try waitCanvas(p, arena, 0, before.hash, 30);
    const picture = try p.evaluate(arena, "window.vmSnapshot.take().then((m) => `${m.picture ?? m.text ?? 'none'}`.slice(0, 23))");
    if (!std.mem.eql(u8, picture, "data:image/webp;base64,")) {
        run.log("FAIL: a snapshot has no picture of the display: {s}", .{picture});
        return error.CheckFailed;
    }
    run.log("ok: a snapshot has a picture of the display", .{});
    run.log("ok: the canvas redrew: {d} -> {d} pixels lit; display {s}", .{
        before.lit, after.lit, try p.evaluate(arena, "JSON.stringify((({ frames, fps, flushes, width, height }) => ({ frames, fps, flushes, width, height }))(window.vmDisplay.stats()))"),
    });
    try screenshot(p, arena);
    try viewMenu(p, arena);
    try barFits(p, arena);
}

/// The "Screenshot" button: the screen as a PNG of the guest's mode on the clipboard, and with the
/// screen closed the console's text. A 3D frame (gpu=virgl's, which the renderer puts on the canvas and
/// which has to be drawn again to be read) needs Mesa in the guest: here the page draws one itself.
fn screenshot(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    _ = try p.cdp.call(arena, null, "Browser.grantPermissions", .{ .permissions = &[_][]const u8{ "clipboardReadWrite", "clipboardSanitizedWrite" } });
    _ = try p.cdp.call(arena, p.session, "Emulation.setFocusEmulationEnabled", .{ .enabled = true });
    const checks = [_]struct { what: []const u8, js: []const u8, expect: []const u8 }{
        .{ .what = "the screen, copied", .expect = "image/png the mode's size lit copied", .js =
        \\(async () => { window.vmScreenshot = null; document.getElementById('screenshot').click();
        \\  while (!window.vmScreenshot && !document.querySelector('.toast.warn')) await new Promise((r) => setTimeout(r, 50));
        \\  if (!window.vmScreenshot) return document.querySelector('.toast.warn').textContent;
        \\  const [item] = await navigator.clipboard.read(), blob = await item.getType('image/png'), img = await createImageBitmap(blob);
        \\  const ctx = new OffscreenCanvas(img.width, img.height).getContext('2d'); ctx.drawImage(img, 0, 0);
        \\  const d = ctx.getImageData(0, 0, img.width, img.height).data; let lit = 0;
        \\  for (let i = 0; i < d.length; i += 4) if (d[i] + d[i + 1] + d[i + 2] > 60) lit++;
        \\  const size = `${img.width}x${img.height}`; return `${blob.type} ${size === window.vmDisplay.stats().mode.join('x') ? 'the mode\'s size' : size} ${lit > 1000 ? 'lit' : 'blank'} ${window.vmScreenshot.copied ? 'copied' : 'saved'}`; })()
        },
        .{ .what = "a 3D frame", .expect = "64x48 255,0,0 0,0,255", .js =
        \\(async () => { const { Screen } = await import('./display.js'), { screenPng } = await import('./screenshot.js');
        \\  const screen = new Screen({ memory: { buffer: new SharedArrayBuffer(4096) }, address: 0, canvas: new OffscreenCanvas(1, 1), render: 'webgl', counts: [0, 0] });
        \\  const gl = screen.gl, texture = gl.createTexture(), rows = new Uint8Array(64 * 48 * 4);
        \\  for (let i = 0; i < 64 * 48; i++) rows.set(i < 64 * 24 ? [255, 0, 0, 0] : [0, 0, 255, 0], i * 4);
        \\  gl.bindTexture(gl.TEXTURE_2D, texture); gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 64, 48);
        \\  gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, 64, 48, gl.RGBA, gl.UNSIGNED_BYTE, rows);
        \\  Object.assign(screen, { enabled: true, virgl: true }); screen.present(texture, 0, 0, 64, 48);
        \\  const capture = () => new Promise((r) => screen.captureNext((c) => r(c && new ImageData(c.data, c.width, c.height))));
        \\  const img = await createImageBitmap(await screenPng({ capture })), ctx = new OffscreenCanvas(64, 48).getContext('2d'); ctx.drawImage(img, 0, 0);
        \\  const at = (y) => [...ctx.getImageData(5, y, 1, 1).data.subarray(0, 3)].join();
        \\  return `${img.width}x${img.height} ${at(0)} ${at(47)}`; })()
        },
        .{ .what = "the console's text, copied", .expect = "text/plain, a prompt, copied", .js =
        \\(async () => { window.vmScreenshot = null; window.vmTerminals.closeScreen(); document.getElementById('screenshot').click();
        \\  while (!window.vmScreenshot) await new Promise((r) => setTimeout(r, 50));
        \\  window.vmTerminals.openScreen(); const text = await navigator.clipboard.readText();
        \\  return `${window.vmScreenshot.blob.type}, ${/^wasm-vm:~#/m.test(text) ? 'a prompt' : 'no prompt'}, ${window.vmScreenshot.copied ? 'copied' : 'saved'}`; })()
        },
    };
    for (checks) |c| {
        const got = try p.evaluate(arena, c.js);
        if (!std.mem.eql(u8, got, c.expect)) {
            run.log("FAIL: Screenshot, {s}: {s}, not {s}", .{ c.what, got, c.expect });
            return error.CheckFailed;
        }
        run.log("ok: Screenshot, {s}: {s}", .{ c.what, got });
    }
}

/// Every button of the header is in sight at every width, with all of them there (the page isn't
/// used after this).
fn barFits(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    p.kind = null;
    _ = try p.evaluate(arena,
        \\(() => { for (const e of document.querySelectorAll('#bar [hidden]:not(.menu, input, .count)')) e.hidden = false;
        \\  document.getElementById('net-state').textContent = 'Wisp connected'; return ''; })()
    );
    const widths = [_]u32{ 2000, 1700, 1500, 1300, 1200, 1100, 1041, 1040, 900, 761, 600, 412, 360, 320 };
    for (widths) |width| {
        _ = try p.cdp.call(arena, p.session, "Emulation.setDeviceMetricsOverride", .{ .width = width, .height = 800, .deviceScaleFactor = 1, .mobile = false });
        const out = try p.evaluate(arena,
            \\(async () => { for (let i = 0; i < 4; i++) await new Promise((r) => requestAnimationFrame(r));
            \\  const bar = document.getElementById('bar').getBoundingClientRect();
            \\  return [...document.querySelectorAll('#bar :is(button, a, select, .pill)')].filter((e) => {
            \\    const r = e.getBoundingClientRect(); return r.width > 0 && (r.width < 26 || r.left < 0 || r.right > innerWidth || r.bottom > bar.bottom); }).map((e) => e.id).join(); })()
        );
        if (out.len > 0) {
            run.log("FAIL: {d} px wide, the header has no room for {s}", .{ width, out });
            return error.CheckFailed;
        }
    }
    _ = try p.cdp.call(arena, p.session, "Emulation.clearDeviceMetricsOverride", .{});
    run.log("ok: the header has room for all its buttons at {d} widths, {d} to {d} px", .{ widths.len, widths[widths.len - 1], widths[0] });
}

/// The "Keys" menu: Ctrl+Alt+F2 shows the guest's second console, and Alt held there for the next
/// key, F1 pressed on the canvas, the first one again (where the keys typed next show that no
/// modifier stayed pressed).
fn keysMenu(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    // (A console that nothing opened yet isn't there to switch to.)
    _ = try p.check(arena, .{ .command = "echo second > /dev/tty2; cat /sys/class/tty/tty0/active", .expect = &.{"tty1"} });
    const choose = "document.getElementById('keys-button').click(), document.querySelector('#keys-menu [{s}]').click(), document.activeElement.id";
    const focused = try p.evaluate(arena, std.fmt.comptimePrint(choose, .{"data-keys=\"ctrl+alt+F2\""}));
    if (!std.mem.eql(u8, focused, "screen")) {
        run.log("FAIL: after a choice in the Keys menu the focus is on \"{s}\", not on the screen", .{focused});
        return error.CheckFailed;
    }
    try consoleShown(p, arena, "tty2");
    _ = try p.evaluate(arena, std.fmt.comptimePrint(choose, .{"data-mod=\"alt\""}));
    _ = try p.evaluate(arena, "document.getElementById('keys-button').click(), ''");
    for ([_][]const u8{ "rawKeyDown", "keyUp" }) |event| {
        _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = event, .key = "F1", .code = "F1", .windowsVirtualKeyCode = 112 });
        try run.io.sleep(.fromMilliseconds(20), .awake);
    }
    try consoleShown(p, arena, "tty1");
    run.log("ok: the Keys menu: Ctrl+Alt+F2 showed the guest's second console, Alt held for F1 the first", .{});
}

/// Waits until the guest's display shows the console `want` (tty<n>).
fn consoleShown(p: *Page, arena: std.mem.Allocator, want: []const u8) !void {
    const deadline = p.run.seconds() + 30;
    while (true) {
        const text, _ = try p.command(arena, "cat /sys/class/tty/tty0/active", 30);
        if (std.mem.find(u8, text, want) != null) return;
        if (p.run.seconds() > deadline) {
            p.run.log("FAIL: the display doesn't show {s}: {s}", .{ want, text });
            return error.Timeout;
        }
    }
}

/// The guest copies `text` as a desktop's clipboard module does; `want`: whether it's on the browser's
/// clipboard then, and whether the Clipboard button is lit.
fn guestCopies(p: *Page, arena: std.mem.Allocator, text: []const u8, want: []const u8) !void {
    _ = try p.check(arena, .{ .command = try std.fmt.allocPrint(arena, "echo \"S $(printf {s} | base64)\" > /dev/vport*p2 && echo copied-$((6*7))", .{text}), .expect = &.{"copied-42"} });
    const state = "`${window.vmClipboard.copied} ${document.getElementById('clipboard-button').classList.contains('new')}`";
    const got = try p.waitEvaluate(arena, try std.fmt.allocPrint(arena, "window.vmClipboard.guest === '{s}' && {s} === '{s}' ? 'yes' : ''", .{ text, state, want }), 20);
    if (got == null) {
        p.run.log("FAIL: the guest copied \"{s}\": on the clipboard, button lit: {s}, not {s}", .{ text, try p.evaluate(arena, state), want });
        return error.CheckFailed;
    }
    p.run.log("ok: the guest copied \"{s}\": on the clipboard, button lit: {s}", .{ text, want });
}

/// The most vCPUs (`smp.max_cpus`) on each engine: an SMP workload on all of them.
fn smp8(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    const sep: []const u8 = if (std.mem.findScalar(u8, run.page_url, '?') != null) "&" else "?";
    for ([_][]const u8{ "32", "64" }) |mem| {
        try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}{s}mem={s}&smp=8&fresh=1", .{ run.page_url, sep, mem }));
        try p.prompt();
        p.kind = .smp8;
        if (std.mem.find(u8, p.status_text, "smp=8") == null) {
            run.log("FAIL: the status line doesn't say smp=8: {s}", .{p.status_text});
            return error.CheckFailed;
        }
        _ = try p.check(arena, .{ .command = "echo cpus=$(nproc) online=$(cat /sys/devices/system/cpu/online)", .expect = &.{"cpus=8 online=0-7"} });
        const before = try p.evaluate(arena, "JSON.stringify(window.vmLive.cpus.map((c) => c?.insns ?? 0))");
        // A CPU taken offline and back (PSCI CPU_OFF and CPU_ON).
        _ = try p.check(arena, .{
            .command = "echo 0 > /sys/devices/system/cpu/cpu7/online; echo off=$(cat /sys/devices/system/cpu/online); echo 1 > /sys/devices/system/cpu/cpu7/online; echo on=$(cat /sys/devices/system/cpu/online)",
            .expect = &.{ "off=0-6", "on=0-7" },
        });
        // A loop pinned to each CPU (a cgroup's cpuset: busybox has no taskset), all at once, each
        // telling the CPU it ended on; each CPU's user + system ticks before and after.
        _ = try p.check(arena, .{
            .command = "mkdir -p /tmp/cg && (mountpoint -q /tmp/cg || mount -t cgroup2 none /tmp/cg) && echo +cpuset > /tmp/cg/cgroup.subtree_control && " ++
                "for k in 0 1 2 3 4 5 6 7; do mkdir -p /tmp/cg/p$k && echo $k > /tmp/cg/p$k/cpuset.cpus; done; grep '^cpu[0-9]' /proc/stat > /tmp/s0; " ++
                "(for k in 0 1 2 3 4 5 6 7; do sh -c 'echo $$ > /tmp/cg/p$1/cgroup.procs; i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done; echo loop-$1-$i-cpu$(cut -d\" \" -f39 /proc/self/stat)' sh $k & done; wait); " ++
                "grep '^cpu[0-9]' /proc/stat | awk 'NR==FNR {t[$1]=$2+$4; next} $2+$4>t[$1] {n++} END {print \"busy=\" n}' /tmp/s0 -",
            .expect = &.{ "loop-0-20000-cpu0", "loop-1-20000-cpu1", "loop-2-20000-cpu2", "loop-3-20000-cpu3", "loop-4-20000-cpu4", "loop-5-20000-cpu5", "loop-6-20000-cpu6", "loop-7-20000-cpu7", "busy=8" },
            .timeout_s = 300,
            .show = true,
        });
        const after = try p.evaluate(arena, "JSON.stringify(window.vmLive.cpus.map((c) => c?.insns ?? 0))");
        const a = std.json.parseFromSliceLeaky([]const u64, arena, before, .{}) catch return error.BadAnswer;
        const b = std.json.parseFromSliceLeaky([]const u64, arena, after, .{}) catch return error.BadAnswer;
        if (a.len != 8 or b.len != 8) {
            run.log("FAIL: the page has {d} vCPUs, not 8", .{b.len});
            return error.CheckFailed;
        }
        for (a, b, 0..) |x, y, k| if (y <= x) {
            run.log("FAIL: vCPU {d} ran no instructions during the loops ({d} before, {d} after)", .{ k, x, y });
            return error.CheckFailed;
        };
        run.log("ok: engine{s} with 8 vCPUs, instructions per vCPU during the loops: {s} -> {s}", .{ mem, before, after });
    }
}

/// More RAM than a 32-bit address reaches, nearly all of it used, and a snapshot of it.
fn bigRam(p: *Page, arena: std.mem.Allocator) !void {
    const run = p.run;
    if (!run.options.only_given) {
        if (!std.mem.eql(u8, run.options.mem, "64")) return run.log("skipped: it runs with --mem 64", .{});
        const free = try availableMemory(run, arena);
        if (free < 12 << 30) return run.log("skipped: it needs 12 GiB of free memory, this machine has {d} MiB", .{free >> 20});
    }
    const sep: []const u8 = if (std.mem.findScalar(u8, run.page_url, '?') != null) "&" else "?";
    try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}{s}ram=6144&smp=4&fresh=1", .{ run.page_url, sep }));
    try p.prompt();
    p.kind = .bigram;
    if (std.mem.find(u8, p.status_text, "engine64") == null) {
        run.log("FAIL: the status line doesn't say engine64: {s}", .{p.status_text});
        return error.CheckFailed;
    }
    // 8 MiB of numbers, and 640 files that each have them from another page on: 4 GiB apart are
    // two that differ in every page.
    _ = try p.check(arena, .{
        .command = "mkdir -p /tmp/big && mount -t tmpfs -o size=5300m none /tmp/big && seq 1 1210000 | head -c 8388608 > /tmp/big/base && awk '/MemTotal/ { print ($2 > 5 * 1024 * 1024) ? \"over-5-GiB\" : $0 }' /proc/meminfo",
        .expect = &.{"over-5-GiB"},
    });
    _ = try p.check(arena, .{
        .command = "cd /tmp/big; (for j in 0 1 2 3; do for k in $(seq $j 4 639); do { dd if=base bs=1M iflag=skip_bytes skip=$((k*4096)) 2>/dev/null; head -c $((k*4096)) base; } > f$k || break; done & done; wait); ls f* | wc -l; du -m .",
        .expect = &.{ "640", "5128" },
        .timeout_s = 900,
    });
    // (The checksum of the files' checksums, worked out without a guest.)
    const sums: Check = .{ .command = "md5sum f* | sort | md5sum", .expect = &.{"175cfe46d3c4e273b43a4667e0b4c051"}, .timeout_s = 900 };
    _ = try p.check(arena, sums);
    const meta = try p.evaluate(arena, "window.vmSnapshot.take().then((m) => JSON.stringify({ id: m.id, bytes: m.bytes, ms: Math.round(m.ms), pauseMs: Math.round(m.pauseMs) }))");
    run.log("ok: snapshot {s}", .{meta});
    _ = try p.check(arena, .{ .command = "echo later > later; ls later", .expect = &.{"later"} });

    const t0 = run.seconds();
    try p.navigate(arena, try std.fmt.allocPrint(arena, "{s}{s}resume=1", .{ run.page_url, sep }));
    const resumed_s = try p.waitFor(.resumed, 0, 400);
    run.log("resumed {d:.1} s after the navigation: {s}", .{ resumed_s - t0, try p.evaluate(arena, "JSON.stringify(window.vmResumed)") });
    p.kind = .bigram;
    _ = try p.check(arena, .{ .command = "test -e later || echo later-gone", .expect = &.{"later-gone"} });
    _ = try p.check(arena, sums);
}

/// The memory this machine has free (0 if it doesn't say: only Linux does).
fn availableMemory(run: *Run, arena: std.mem.Allocator) !u64 {
    // (Read to its end: its size says 0, and readFileAlloc believes that.)
    const file = Io.Dir.cwd().openFile(run.io, "/proc/meminfo", .{}) catch return 0;
    defer file.close(run.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(run.io, &buffer);
    const text = reader.interface.allocRemaining(arena, .limited(64 << 10)) catch return 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, "MemAvailable:")) |rest| {
        return (std.fmt.parseInt(u64, std.mem.trim(u8, rest, " kB"), 10) catch return 0) << 10;
    };
    return 0;
}

/// Types `text` on the display's canvas, a key at a time as a US keyboard has them (with Shift
/// where needed): what display.js turns into the virtio keyboard's events. 20 ms between the
/// events, as a fast typist's: Weston loses keys that come all at once (a burst of hundreds of
/// events within a few milliseconds, which no keyboard sends), tty1 doesn't.
fn typeOnCanvas(p: *Page, arena: std.mem.Allocator, text: []const u8) !void {
    for (text, 0..) |ch, i| {
        const key = usKey(ch) orelse return error.NoSuchKey;
        const code = switch (key.code) {
            .letter => try std.fmt.allocPrint(arena, "Key{c}", .{std.ascii.toUpper(ch)}),
            .digit => |d| try std.fmt.allocPrint(arena, "Digit{c}", .{d}),
            .named => |name| name,
        };
        const name: []const u8 = if (ch == '\n') "Enter" else text[i..][0..1];
        const modifiers: u32 = if (key.shift) 8 else 0;
        if (key.shift) _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "rawKeyDown", .key = "Shift", .code = "ShiftLeft", .windowsVirtualKeyCode = 16, .modifiers = 8 });
        _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "rawKeyDown", .key = name, .code = code, .modifiers = modifiers });
        try p.run.io.sleep(.fromMilliseconds(20), .awake);
        _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "keyUp", .key = name, .code = code, .modifiers = modifiers });
        try p.run.io.sleep(.fromMilliseconds(20), .awake);
        if (key.shift) _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "keyUp", .key = "Shift", .code = "ShiftLeft", .windowsVirtualKeyCode = 16 });
    }
}

/// Ctrl + a letter, typed on the canvas like typeOnCanvas's keys.
fn ctrlOnCanvas(p: *Page, arena: std.mem.Allocator, letter: u8) !void {
    const code = try std.fmt.allocPrint(arena, "Key{c}", .{std.ascii.toUpper(letter)});
    _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "rawKeyDown", .key = "Control", .code = "ControlLeft", .windowsVirtualKeyCode = 17, .modifiers = 2 });
    try p.run.io.sleep(.fromMilliseconds(20), .awake);
    _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "rawKeyDown", .key = @as([]const u8, &[_]u8{letter}), .code = code, .modifiers = 2 });
    try p.run.io.sleep(.fromMilliseconds(20), .awake);
    _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "keyUp", .key = @as([]const u8, &[_]u8{letter}), .code = code, .modifiers = 2 });
    try p.run.io.sleep(.fromMilliseconds(20), .awake);
    _ = try p.cdp.call(arena, p.session, "Input.dispatchKeyEvent", .{ .type = "keyUp", .key = "Control", .code = "ControlLeft", .windowsVirtualKeyCode = 17 });
    try p.run.io.sleep(.fromMilliseconds(20), .awake);
}

const Key = struct {
    code: union(enum) { letter, digit: u8, named: []const u8 },
    shift: bool = false,
};

/// The key (KeyboardEvent.code) for a character on a US keyboard.
fn usKey(ch: u8) ?Key {
    if (std.ascii.isLower(ch)) return .{ .code = .letter };
    if (std.ascii.isUpper(ch)) return .{ .code = .letter, .shift = true };
    if (std.ascii.isDigit(ch)) return .{ .code = .{ .digit = ch } };
    const plain = "\n -=[]\\;',./`";
    const plain_names = [_][]const u8{ "Enter", "Space", "Minus", "Equal", "BracketLeft", "BracketRight", "Backslash", "Semicolon", "Quote", "Comma", "Period", "Slash", "Backquote" };
    if (std.mem.findScalar(u8, plain, ch)) |i| return .{ .code = .{ .named = plain_names[i] } };
    const shifted = "_+{}|:\"<>?~";
    const shifted_names = [_][]const u8{ "Minus", "Equal", "BracketLeft", "BracketRight", "Backslash", "Semicolon", "Quote", "Comma", "Period", "Slash", "Backquote" };
    if (std.mem.findScalar(u8, shifted, ch)) |i| return .{ .code = .{ .named = shifted_names[i] }, .shift = true };
    // Shift and a digit: !@#$%^&*()
    if (std.mem.findScalar(u8, ")!@#$%^&*(", ch)) |i| return .{ .code = .{ .digit = '0' + @as(u8, @intCast(i)) }, .shift = true };
    return null;
}

/// Whether the terminal output ends at a root shell prompt (`... # `), terminal control
/// sequences after it aside.
fn atPrompt(out: []const u8) bool {
    var end = out.len;
    // Drop trailing CSI sequences: ESC [ parameters final-byte.
    while (end > 0) {
        const esc = std.mem.findScalarLast(u8, out[0..end], 0x1b) orelse break;
        const seq = out[esc..end];
        if (seq.len < 3 or seq[1] != '[' or !std.ascii.isAlphabetic(seq[seq.len - 1])) break;
        for (seq[2 .. seq.len - 1]) |c| if (!(std.ascii.isDigit(c) or c == ';' or c == '?')) return false;
        end = esc;
    }
    return std.mem.endsWith(u8, out[0..end], "# ");
}

/// The last `n` bytes of `text`.
fn tail(text: []const u8, n: usize) []const u8 {
    return text[text.len - @min(n, text.len) ..];
}

/// A port nothing listens on now: the kernel's pick for a socket bound to port 0.
fn freePort(io: Io) !u16 {
    const any: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

/// Waits until something accepts TCP connections on 127.0.0.1:`port`.
fn waitListening(run: *Run, port: u16, what: []const u8) !void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    for (0..200) |_| {
        if (address.connect(run.io, .{ .mode = .stream })) |stream| {
            stream.close(run.io);
            return;
        } else |_| {}
        try run.io.sleep(.fromMilliseconds(100), .awake);
    }
    run.log("FAIL: {s} doesn't listen on port {d}", .{ what, port });
    return error.NotListening;
}

/// Starts `argv` with its stdout and stderr in `<dir>/<log>`.
fn spawnLogged(run: *Run, argv: []const []const u8, log: []const u8) !std.process.Child {
    var buffer: [4096]u8 = undefined;
    const file = try Io.Dir.cwd().createFile(run.io, run.path(&buffer, log), .{});
    defer file.close(run.io);
    return std.process.spawn(run.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
    }) catch |err| {
        run.log("FAIL: starting {s}: {t}", .{ argv[0], err });
        return err;
    };
}

/// --chrome, $CHROME, or the first of the usual names on the PATH.
fn findChrome(run: *Run, arena: std.mem.Allocator) ![]const u8 {
    if (run.options.chrome) |c| return c;
    if (run.env.get("CHROME")) |c| return c;
    const names = [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "chrome" };
    const path = run.env.get("PATH") orelse "/usr/bin:/bin";
    for (names) |name| {
        var it = std.mem.tokenizeScalar(u8, path, ':');
        while (it.next()) |dir| {
            const full = try std.fs.path.join(arena, &.{ dir, name });
            Io.Dir.cwd().access(run.io, full, .{ .execute = true }) catch continue;
            return full;
        }
    }
    run.log("FAIL: no Chrome or Chromium: pass --chrome or set $CHROME", .{});
    return error.NoChrome;
}

/// The DevTools port and WebSocket path Chrome writes to <profile>/DevToolsActivePort (with
/// --remote-debugging-port=0), or else says on stderr ("DevTools listening on ws://...").
fn devToolsPort(run: *Run, arena: std.mem.Allocator) !struct { u16, []const u8 } {
    var buffer: [4096]u8 = undefined;
    const file = try std.fmt.bufPrint(&buffer, "{s}/DevToolsActivePort", .{run.profile});
    var log_buffer: [4096]u8 = undefined;
    const log = run.path(&log_buffer, "chrome.log");
    // (Its first start on a CI runner with a cold disk took more than 30 s once.)
    for (0..1200) |_| {
        if (Io.Dir.cwd().readFileAlloc(run.io, file, arena, .limited(4096))) |text| {
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            const port_line = lines.next() orelse continue;
            const path = lines.next() orelse continue;
            const port = std.fmt.parseInt(u16, port_line, 10) catch continue;
            return .{ port, path };
        } else |_| {}
        if (Io.Dir.cwd().readFileAlloc(run.io, log, arena, .limited(1 << 20))) |text| {
            const prefix = "DevTools listening on ws://127.0.0.1:";
            if (std.mem.find(u8, text, prefix)) |at| {
                const rest = text[at + prefix.len ..];
                const slash = std.mem.findScalar(u8, rest, '/') orelse continue;
                const end = std.mem.findAny(u8, rest, "\r\n") orelse continue;
                const port = std.fmt.parseInt(u16, rest[0..slash], 10) catch continue;
                return .{ port, rest[slash..end] };
            }
        } else |_| {}
        try run.io.sleep(.fromMilliseconds(100), .awake);
    }
    run.log("FAIL: the browser didn't open its DevTools port", .{});
    return error.NoDevTools;
}

/// Stops the browser (and waits until no process of its profile is left), then the servers.
fn stopAll(run: *Run) void {
    const io = run.io;
    if (run.chrome) |*chrome| {
        // Browser.close was sent on success; else, or if it lingers, SIGTERM.
        for (0..50) |_| {
            if (!alive(io, chrome.id.?)) break;
            io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        chrome.kill(io);
        run.chrome = null;
        run.chrome_pid.store(0, .monotonic);
        for (0..200) |_| {
            if (profileProcesses(run) == 0) break;
            io.sleep(.fromMilliseconds(100), .awake) catch {};
        } else run.log("warning: processes of the profile are still running", .{});
    }
    inline for (.{ "serve", "wisp" }) |name| {
        if (@field(run, name)) |*child| {
            child.kill(io);
            @field(run, name) = null;
        }
    }
}

/// Whether process `pid` (a child) still runs: not gone and not a zombie.
fn alive(io: Io, pid: std.posix.pid_t) bool {
    var path_buffer: [64]u8 = undefined;
    var buffer: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{pid}) catch return false;
    const stat = Io.Dir.cwd().readFile(io, path, &buffer) catch return false;
    // "pid (comm) S ...": the state follows the last ')'.
    const paren = std.mem.findScalarLast(u8, stat, ')') orelse return false;
    return stat.len > paren + 2 and stat[paren + 2] != 'Z';
}

/// How many processes run with this run's profile on their command line.
fn profileProcesses(run: *Run) usize {
    const io = run.io;
    var proc = Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return 0;
    defer proc.close(io);
    var needle_buffer: [4096]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buffer, "--user-data-dir={s}", .{run.profile}) catch return 0;
    var n: usize = 0;
    var it = proc.iterate();
    while (it.next(io) catch null) |entry| {
        _ = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var path_buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "{s}/cmdline", .{entry.name}) catch continue;
        var buffer: [16 << 10]u8 = undefined;
        const cmdline = proc.readFile(io, path, &buffer) catch continue;
        if (std.mem.find(u8, cmdline, needle) != null) n += 1;
    }
    return n;
}

/// The last lines of each log, and the guest's output.
fn dumpLogs(run: *Run) void {
    std.debug.print("---- the guest's output (last 3000 bytes):\n{s}\n---- status: {s}\n", .{ tail(run.output.items, 3000), run.status.items });
    for ([_][]const u8{ "serve.log", "wisp.log", "chrome.log" }) |log| printLog(run, log, 0, 2000);
}

/// The last `n` bytes of a log, of what came after its first `from` bytes.
fn printLog(run: *Run, log: []const u8, from: usize, n: usize) void {
    var buffer: [4096]u8 = undefined;
    const text = Io.Dir.cwd().readFileAlloc(run.io, run.path(&buffer, log), run.gpa, .limited(64 << 20)) catch return;
    defer run.gpa.free(text);
    std.debug.print("---- {s} (last {d} bytes):\n{s}\n", .{ log, n, tail(text[@min(from, text.len)..], n) });
}

/// How long a log is by now (0: there's none).
fn logSize(run: *Run, log: []const u8) usize {
    var buffer: [4096]u8 = undefined;
    const stat = Io.Dir.cwd().statFile(run.io, run.path(&buffer, log), .{}) catch return 0;
    return @intCast(stat.size);
}

test parseArgs {
    const o = try parseArgs(&.{ "--wasm-vm", "w", "--mem", "64", "--smp", "4", "--image", "", "--oci", "http://h/r/a:1", "--keep", "--wisp-port", "8999" });
    try std.testing.expectEqualStrings("w", o.wasm_vm);
    try std.testing.expectEqualStrings("64", o.mem);
    try std.testing.expectEqual(4, o.smp);
    try std.testing.expectEqual(null, o.image);
    try std.testing.expectEqualStrings("http://h/r/a:1", o.oci.?);
    try std.testing.expect(o.keep);
    try std.testing.expectEqual(8999, o.wisp_port);
    try std.testing.expectEqual(0, o.serve_port);
    try std.testing.expectEqual(std.enums.values(Scenario).len, o.only.count());
    const some = try parseArgs(&.{ "--wasm-vm", "w", "--only", "display,boot" });
    try std.testing.expect(some.only.contains(.boot) and some.only.contains(.display) and !some.only.contains(.apk));
    // The parts have every scenario once.
    var all: std.EnumSet(Scenario) = .initEmpty();
    for ([_][:0]const u8{ "1/3", "2/3", "3/3" }) |part| {
        const third = (try parseArgs(&.{ "--wasm-vm", "w", "--part", part })).only;
        try std.testing.expect(third.count() >= std.enums.values(Scenario).len / 3 and third.intersectWith(all).count() == 0);
        all.setUnion(third);
    }
    try std.testing.expectEqual(std.enums.values(Scenario).len, all.count());
    for ([_][:0]const u8{ "0/2", "3/2", "1", "1/0", "a/b" }) |part| try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--part", part }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--only", "boot", "--part", "2/2" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--record", "f", "--part", "1/2" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--mem", "16" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--smp", "9" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--only", "boot,nope" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--only", "" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--oci", "a", "--only", "boot" }));
    const rec = try parseArgs(&.{ "--wasm-vm", "w", "--record", "f.json", "--record-display" });
    try std.testing.expectEqualStrings("f.json", rec.record.?);
    try std.testing.expect(rec.record_display and rec.only.count() == 0);
    try std.testing.expectEqual(Desktop.weston, rec.desktop);
    const xfce = try parseArgs(&.{ "--wasm-vm", "w", "--record", "f.json", "--record-display", "--desktop", "xfce" });
    try std.testing.expectEqual(Desktop.xfce, xfce.desktop);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--desktop", "lxqt" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--record", "f", "--only", "boot" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--record-display" }));
    const snap = try parseArgs(&.{ "--wasm-vm", "w", "--boot-snapshot", "d", "--smp", "2" });
    try std.testing.expectEqualStrings("d", snap.boot_snapshot.?);
    try std.testing.expect(snap.smp == 2 and snap.only.count() == 0);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--boot-snapshot", "d", "--only", "boot" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--boot-snapshot", "d", "--record", "f" }));
}

test usKey {
    try std.testing.expectEqual(Key{ .code = .letter }, usKey('e').?);
    try std.testing.expectEqual(Key{ .code = .{ .digit = '4' }, .shift = true }, usKey('$').?);
    try std.testing.expectEqual(Key{ .code = .{ .digit = '0' }, .shift = true }, usKey(')').?);
    try std.testing.expectEqualStrings("Period", usKey('>').?.code.named);
    try std.testing.expect(usKey('>').?.shift);
    try std.testing.expectEqualStrings("Slash", usKey('/').?.code.named);
    try std.testing.expect(!usKey('/').?.shift);
    try std.testing.expectEqualStrings("Enter", usKey('\n').?.code.named);
    try std.testing.expectEqual(null, usKey(0x7f));
}

test atPrompt {
    try std.testing.expect(atPrompt("motd\r\nwasm-vm:~# "));
    try std.testing.expect(atPrompt("wasm-vm:~# \x1b[6n"));
    try std.testing.expect(atPrompt("wasm-vm:~# \x1b[K\x1b[?2004h"));
    try std.testing.expect(!atPrompt("wasm-vm:~# ls"));
    try std.testing.expect(!atPrompt("login: "));
    try std.testing.expect(!atPrompt(""));
}
