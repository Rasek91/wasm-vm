//! `zig build e2e`: the page end to end in headless Chrome.
//!
//! Starts `wasm-vm serve` (the page and an image) and `wasm-vm wisp` (a fresh token, the default
//! egress policy), launches Chrome (or Chromium) on a fresh profile, and drives it over the
//! DevTools protocol (cdp.zig, on src/websocket/client.zig): it opens the page with `#wisp=`, waits
//! for the shell prompt, runs `uname -a` and fetches http:// and https://example.com with `wget`
//! in the guest, and checks what they print. A failure exits 1, after the guest's output, the page's
//! status line and the servers' and the browser's logs.
//!
//!   e2e --wasm-vm <file> [--root <dir>] [--image <dir>] [--url <url>] [--oci <ref>] [--mem 32|64]
//!       [--smp <n>] [--chrome <file>] [--timeout <s>] [--keep]
//!   --root     the page's directory for `wasm-vm serve` (default zig-out/web)
//!   --image    an image for `wasm-vm serve --image` (default: none, the page boots the root's image/)
//!   --url      the page at this URL instead (e.g. a plain static server): no `wasm-vm serve`
//!   --oci      boot this OCI image (`#oci=<ref>`, e.g. the site's own static registry) instead,
//!              with no network: `uname -a` and /etc/os-release are checked
//!   --mem, --smp   ?mem= and ?smp= (default 32, 1)
//!   --chrome   the browser (default: $CHROME, else google-chrome, chromium, ... on the PATH);
//!              more flags in $CHROME_FLAGS (e.g. --no-sandbox where it has no sandbox)
//!   --timeout  for the whole run (default 300 s)
//!   --keep     keep the temporary directory (profile, token, logs)

const std = @import("std");
const Io = std.Io;
const Cdp = @import("cdp.zig").Cdp;

const usage =
    \\usage: e2e --wasm-vm <file> [--root <dir>] [--image <dir>] [--url <url>] [--oci <ref>]
    \\           [--mem 32|64] [--smp <n>] [--chrome <file>] [--timeout <s>] [--keep]
    \\
;

const Options = struct {
    wasm_vm: []const u8 = "",
    root: []const u8 = "zig-out/web",
    image: ?[]const u8 = null,
    url: ?[]const u8 = null,
    oci: ?[]const u8 = null,
    mem: []const u8 = "32",
    smp: u8 = 1,
    chrome: ?[]const u8 = null,
    timeout_s: u32 = 300,
    keep: bool = false,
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
        } else return error.InvalidArgs;
    }
    if (o.wasm_vm.len == 0) return error.InvalidArgs;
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
    const token = try std.fmt.allocPrint(arena, "{x}", .{&token_bytes});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = run.path(&buffer, "token"), .data = token });

    var page_url: []const u8 = undefined;
    if (run.options.url) |url| {
        page_url = url;
    } else {
        const port = try freePort(io);
        const port_text = try std.fmt.allocPrint(arena, "{d}", .{port});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ run.options.wasm_vm, "serve", "--root", run.options.root, "--port", port_text });
        if (run.options.image) |image| try argv.appendSlice(arena, &.{ "--image", image });
        run.serve = try spawnLogged(run, argv.items, "serve.log");
        try waitListening(run, port, "wasm-vm serve");
        page_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/{s}", .{ port, if (run.options.image != null) "?image=/image/" else "" });
        run.log("wasm-vm serve: {s} on port {d}{s}{s}", .{ run.options.root, port, if (run.options.image != null) ", image " else "", run.options.image orelse "" });
    }
    // The network (not for an OCI image: its /init configures none).
    const wisp_port = if (run.options.oci == null) try freePort(io) else 0;
    if (run.options.oci == null) {
        const wisp_port_text = try std.fmt.allocPrint(arena, "{d}", .{wisp_port});
        run.wisp = try spawnLogged(run, &.{ run.options.wasm_vm, "wisp", "--token-file", try arena.dupe(u8, run.path(&buffer, "token")), "--port", wisp_port_text }, "wisp.log");
        try waitListening(run, wisp_port, "wasm-vm wisp");
        run.log("wasm-vm wisp: port {d}, a token, the default policy", .{wisp_port});
    }

    // The browser, on the fresh profile; it tells its DevTools port in DevToolsActivePort.
    const chrome = try findChrome(run, arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        chrome,                                     "--headless=new",
        "--remote-debugging-port=0",                try std.fmt.allocPrint(arena, "--user-data-dir={s}", .{run.profile}),
        "--no-first-run",                           "--no-default-browser-check",
        "--disable-background-timer-throttling",    "--disable-renderer-backgrounding",
        "--disable-backgrounding-occluded-windows",
        // A page from the internet (--url https://...) may connect to the Wisp server on
        // 127.0.0.1 without the local network access prompt, which nobody answers here.
        "--disable-features=LocalNetworkAccessChecks",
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
    run.log("browser: {s} ({s})", .{ @import("cdp.zig").getString(version, "product") orelse "?", chrome });

    const target = try cdp.call(arena, null, "Target.createTarget", .{ .url = "about:blank" });
    const target_id = @import("cdp.zig").getString(target, "targetId") orelse return error.BadAnswer;
    const attached = try cdp.call(arena, null, "Target.attachToTarget", .{ .targetId = target_id, .flatten = true });
    const session = try gpa.dupe(u8, @import("cdp.zig").getString(attached, "sessionId") orelse return error.BadAnswer);
    defer gpa.free(session);

    const sep: []const u8 = if (std.mem.findScalar(u8, page_url, '?') != null) "&" else "?";
    const url = if (run.options.oci) |ref| try std.fmt.allocPrint(arena, "{s}{s}mem={s}&smp={d}#oci={s}", .{
        page_url, sep, run.options.mem, run.options.smp, ref,
    }) else try std.fmt.allocPrint(arena, "{s}{s}mem={s}&smp={d}#wisp=ws://127.0.0.1:{d}/&token={s}", .{
        page_url, sep, run.options.mem, run.options.smp, wisp_port, token,
    });
    run.log("opening {s}", .{try std.mem.replaceOwned(u8, arena, url, token, "<token>")});
    const navigated = try cdp.call(arena, session, "Page.navigate", .{ .url = url });
    if (@import("cdp.zig").getString(navigated, "errorText")) |e| {
        run.log("FAIL: opening the page: {s}", .{e});
        return error.PageFailed;
    }

    var page: Page = .{ .run = run, .cdp = &cdp, .session = session };
    defer page.stop_reason.deinit(gpa);
    // The shell: root is logged in on the console.
    const prompt_s = try page.waitFor(.prompt, 0, 240);
    run.log("shell prompt after {d:.1} s, {s} (isolated{s})", .{
        prompt_s,
        page.status_text,
        if (page.service_worker) " by the service worker" else " by the server's headers",
    });

    const Check = struct { command: []const u8, expect: []const []const u8, timeout_s: u32 };
    const checks: []const Check = if (run.options.oci != null) &.{
        .{ .command = "uname -a", .expect = &.{ "Linux wasm-vm", "aarch64" }, .timeout_s = 60 },
        .{ .command = "cat /etc/os-release", .expect = &.{"NAME="}, .timeout_s = 60 },
    } else &.{
        .{ .command = "uname -a", .expect = &.{ "Linux wasm-vm", "aarch64" }, .timeout_s = 60 },
        .{ .command = "wget -qO- http://example.com", .expect = &.{"Example Domain"}, .timeout_s = 90 },
        .{ .command = "wget -qO- https://example.com", .expect = &.{"Example Domain"}, .timeout_s = 90 },
    };
    if (run.options.oci != null) {
        const pulled = try cdp.evaluate(arena, session, "JSON.stringify(window.vmOci ?? null)");
        run.log("oci: {s}", .{pulled});
    }
    for (checks, 0..) |check, i| {
        const text, const s = try page.command(arena, check.command, i, check.timeout_s);
        for (check.expect) |e| {
            if (std.mem.find(u8, text, e) == null) {
                run.log("FAIL: `{s}` printed no \"{s}\":\n{s}", .{ check.command, e, text });
                return error.CheckFailed;
            }
        }
        const first_line = std.mem.trim(u8, text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], " \r");
        run.log("ok: `{s}` in {d:.1} s, {d} bytes: {s}{s}", .{
            check.command, s, text.len, first_line[0..@min(first_line.len, 100)], if (first_line.len > 100) "..." else "",
        });
    }
    _ = cdp.call(arena, null, "Browser.close", .{}) catch {};
}

/// The page under test, polled over DevTools.
const Page = struct {
    run: *Run,
    cdp: *Cdp,
    session: []const u8,
    /// The page's performance.timeOrigin: a new one means the page was loaded again.
    origin: f64 = 0,
    status_text: []const u8 = "",
    service_worker: bool = false,
    /// Set when the run ended (window.vmResult): an error, or the guest stopped.
    stopped: bool = false,
    stop_reason: std.ArrayList(u8) = .empty,

    const Until = enum { prompt, marker };

    /// Polls the page until the guest's output after `from` shows a shell prompt (or, for
    /// `.marker`, the marker `command` waits for); returns the seconds since the run started.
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
            p.poll(arena_state.allocator()) catch |err| switch (err) {
                // Mostly a navigation (the service worker's reload) between two polls.
                error.Exception, error.CommandFailed, error.BadAnswer => {},
                else => return err,
            };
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
            }
            if (run.seconds() > deadline) {
                run.log("FAIL: no {s} within {d} s", .{ if (until == .prompt) "shell prompt" else marker, timeout_s });
                return error.Timeout;
            }
            try run.io.sleep(.fromMilliseconds(200), .awake);
        }
    }

    /// One look at the page: the new output, the status line, how it is isolated, whether it stopped.
    fn poll(p: *Page, arena: std.mem.Allocator) !void {
        const run = p.run;
        const expression = try std.fmt.allocPrint(arena,
            \\(() => {{ const l = window.vmLive, r = window.vmResult, o = l?.output ?? r?.output ?? '';
            \\  return JSON.stringify({{ origin: performance.timeOrigin, isolated: self.crossOriginIsolated,
            \\    sw: !!navigator.serviceWorker?.controller, status: document.getElementById('status')?.textContent ?? '',
            \\    stopped: r ? String(r.error ?? r.reason ?? 'stopped') : null, out: o.slice({d}) }}); }})()
        , .{run.output.items.len});
        const text = try p.cdp.evaluate(arena, p.session, expression);
        const State = struct { origin: f64, isolated: bool, sw: bool, status: []const u8, stopped: ?[]const u8, out: []const u8 };
        const state = std.json.parseFromSliceLeaky(State, arena, text, .{}) catch return error.BadAnswer;
        if (state.origin != p.origin) {
            // A new page: its output starts over.
            if (p.origin != 0) run.log("the page loaded again (isolated: {})", .{state.isolated});
            p.origin = state.origin;
            run.output.clearRetainingCapacity();
            return;
        }
        try run.output.appendSlice(run.gpa, state.out);
        run.status.clearRetainingCapacity();
        try run.status.appendSlice(run.gpa, state.status);
        p.status_text = run.status.items;
        p.service_worker = state.sw;
        if (state.stopped) |why| {
            p.stopped = true;
            p.stop_reason.clearRetainingCapacity();
            try p.stop_reason.appendSlice(run.gpa, why);
        }
    }

    /// Types `command`, then waits for it to finish: an `echo` after it prints a marker that the
    /// typed line itself doesn't contain. Returns what the command printed, and how long it took.
    fn command(p: *Page, arena: std.mem.Allocator, text: []const u8, n: usize, timeout_s: u32) !struct { []const u8, f64 } {
        const run = p.run;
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
};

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

/// The DevTools port and WebSocket path Chrome writes to <profile>/DevToolsActivePort.
fn devToolsPort(run: *Run, arena: std.mem.Allocator) !struct { u16, []const u8 } {
    var buffer: [4096]u8 = undefined;
    const file = try std.fmt.bufPrint(&buffer, "{s}/DevToolsActivePort", .{run.profile});
    for (0..300) |_| {
        if (Io.Dir.cwd().readFileAlloc(run.io, file, arena, .limited(4096))) |text| {
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            const port_line = lines.next() orelse continue;
            const path = lines.next() orelse continue;
            const port = std.fmt.parseInt(u16, port_line, 10) catch continue;
            return .{ port, path };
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
    var buffer: [4096]u8 = undefined;
    std.debug.print("---- the guest's output (last 3000 bytes):\n{s}\n---- status: {s}\n", .{ tail(run.output.items, 3000), run.status.items });
    for ([_][]const u8{ "serve.log", "wisp.log", "chrome.log" }) |log| {
        const text = Io.Dir.cwd().readFileAlloc(run.io, run.path(&buffer, log), run.gpa, .limited(64 << 20)) catch continue;
        defer run.gpa.free(text);
        std.debug.print("---- {s} (last 2000 bytes):\n{s}\n", .{ log, tail(text, 2000) });
    }
}

test parseArgs {
    const o = try parseArgs(&.{ "--wasm-vm", "w", "--mem", "64", "--smp", "4", "--image", "", "--oci", "http://h/r/a:1", "--keep" });
    try std.testing.expectEqualStrings("w", o.wasm_vm);
    try std.testing.expectEqualStrings("64", o.mem);
    try std.testing.expectEqual(4, o.smp);
    try std.testing.expectEqual(null, o.image);
    try std.testing.expectEqualStrings("http://h/r/a:1", o.oci.?);
    try std.testing.expect(o.keep);
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--mem", "16" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--wasm-vm", "w", "--smp", "9" }));
}

test atPrompt {
    try std.testing.expect(atPrompt("motd\r\nwasm-vm:~# "));
    try std.testing.expect(atPrompt("wasm-vm:~# \x1b[6n"));
    try std.testing.expect(atPrompt("wasm-vm:~# \x1b[K\x1b[?2004h"));
    try std.testing.expect(!atPrompt("wasm-vm:~# ls"));
    try std.testing.expect(!atPrompt("login: "));
    try std.testing.expect(!atPrompt(""));
}
