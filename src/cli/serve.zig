//! `wasm-vm serve`: a small HTTP/1.1 dev server for the page in zig-out/web.
//!
//! Every response carries COOP/COEP: they make the page cross-origin isolated, and only then
//! does the browser allow SharedArrayBuffer, so a shared WebAssembly.Memory for the vCPUs. And the
//! page's Content-Security-Policy, which keeps other sites from framing it.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const log = std.log.scoped(.serve);

pub const usage =
    \\usage: wasm-vm serve [--root <dir>] [--addr <ip>] [--port <port>] [--bare <file.elf>]
    \\                     [--kernel <file>] [--initrd <file>] [--image <dir>]
    \\  --root    directory to serve (default: zig-out/web)
    \\  --addr    address to listen on (default: 127.0.0.1)
    \\  --port    port to listen on (default: 8080)
    \\  --bare    bare aarch64 ELF to serve as /bare.elf
    \\  --kernel  arm64 Linux kernel (Image, Image.gz or vmlinuz.efi) to serve as /kernel
    \\  --initrd  initramfs to serve as /initrd
    \\  --image   image directory (from `wasm-vm image`) to serve as /image/ (?image=/image/)
    \\
;

pub const Options = struct {
    root: []const u8 = "zig-out/web",
    addr: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    bare: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    initrd: ?[]const u8 = null,
    image: ?[]const u8 = null,

    /// The files given on the command line, with the URL paths they are served at.
    fn extraFiles(o: *const Options) [3]Extra {
        return .{ .{ "bare.elf", o.bare }, .{ "kernel", o.kernel }, .{ "initrd", o.initrd } };
    }
};

/// A URL path and the file served there, if any.
const Extra = struct { []const u8, ?[]const u8 };

pub fn parseArgs(args: []const [:0]const u8) error{InvalidArgs}!Options {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (i + 1 == args.len) return error.InvalidArgs;
        const flag = args[i];
        const value = args[i + 1];
        if (std.mem.eql(u8, flag, "--root")) {
            options.root = value;
        } else if (std.mem.eql(u8, flag, "--addr")) {
            options.addr = value;
        } else if (std.mem.eql(u8, flag, "--port")) {
            options.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidArgs;
        } else if (std.mem.eql(u8, flag, "--bare")) {
            options.bare = value;
        } else if (std.mem.eql(u8, flag, "--kernel")) {
            options.kernel = value;
        } else if (std.mem.eql(u8, flag, "--initrd")) {
            options.initrd = value;
        } else if (std.mem.eql(u8, flag, "--image")) {
            options.image = value;
        } else return error.InvalidArgs;
    }
    return options;
}

/// Serves until the process is killed. Every connection gets its own thread, since the browser
/// fetches several files at once.
pub fn run(io: Io, options: Options) !void {
    const address = try Io.net.IpAddress.parse(options.addr, options.port);
    const cwd = Io.Dir.cwd();
    var root = cwd.openDir(io, options.root, .{}) catch |err| {
        log.err("--root {s}: {t}", .{ options.root, err });
        return err;
    };
    defer root.close(io);
    var image: ?Io.Dir = if (options.image) |path| cwd.openDir(io, path, .{}) catch |err| {
        log.err("--image {s}: {t}", .{ path, err });
        return err;
    } else null;
    defer if (image) |*d| d.close(io);
    for (options.extraFiles()) |extra| {
        const path = extra[1] orelse continue;
        _ = cwd.statFile(io, path, .{}) catch |err| {
            log.err("{s} {s}: {t}", .{ extra[0], path, err });
            return err;
        };
    }

    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    log.info("serving {s} at http://{f}/", .{ options.root, address });

    const context: Context = .{ .io = io, .root = root, .image = image, .extra = options.extraFiles() };
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => return err,
        };
        group.concurrent(io, serveConnection, .{ &context, stream }) catch |err| {
            log.err("dropping a connection: {t}", .{err});
            stream.close(io);
        };
    }
}

/// Where `--image` is served.
const image_prefix = "image/";

const Context = struct {
    io: Io,
    root: Io.Dir,
    image: ?Io.Dir,
    extra: [3]Extra,

    fn open(c: *const Context, path: []const u8) !Io.File {
        for (c.extra) |extra| {
            const file = extra[1] orelse continue;
            if (std.mem.eql(u8, path, extra[0])) return Io.Dir.cwd().openFile(c.io, file, .{});
        }
        if (c.image) |image| {
            if (std.mem.startsWith(u8, path, image_prefix)) return image.openFile(c.io, path[image_prefix.len..], .{});
        }
        return c.root.openFile(c.io, path, .{});
    }
};

/// The most a request's head (request line and headers) may have: a page URL carries `?replay=`
/// input logs as data: URLs, often tens of KB.
pub const max_head = 256 << 10;

fn serveConnection(context: *const Context, stream: Io.net.Stream) void {
    const io = context.io;
    defer stream.close(io);
    const recv_buffer = std.heap.page_allocator.alloc(u8, max_head) catch return;
    defer std.heap.page_allocator.free(recv_buffer);
    var send_buffer: [64 << 10]u8 = undefined;
    var reader = stream.reader(io, recv_buffer);
    var writer = stream.writer(io, &send_buffer);
    var server: http.Server = .init(&reader.interface, &writer.interface);
    while (server.reader.state == .ready) {
        var request = server.receiveHead() catch |err| {
            if (err == error.HttpHeadersOversize) respondOversize(&writer.interface, reader.interface.buffered()) catch {};
            return;
        };
        // (Its body isn't read, so it must not be taken for the next request.)
        if (sentWithBody(&request.head)) request.head.keep_alive = false;
        // Mostly clients that went away mid-response.
        handle(context, &request) catch |err| return log.debug("connection: {t}", .{err});
    }
}

/// Whether a body comes after this head: a GET may have one too, by its headers.
pub fn sentWithBody(head: *const http.Server.Request.Head) bool {
    return head.method.requestHasBody() or head.transfer_encoding != .none or (head.content_length orelse 0) != 0;
}

/// Answers a request whose head is longer than `max_head` (`head`: what came of it) and closes:
/// 414 if its request line alone is, else 431, saying so.
pub fn respondOversize(out: *Io.Writer, head: []const u8) !void {
    const line_end = std.mem.findScalar(u8, head, '\n');
    const status: http.Status = if (line_end == null) .uri_too_long else .request_header_fields_too_large;
    const what = if (line_end == null) "request line" else "request head";
    const target = head[0..@min(head.len, line_end orelse head.len, 80)];
    log.info("{s}... {d}: the {s} is over {d} KiB", .{ target, @intFromEnum(status), what, max_head >> 10 });
    var text_buffer: [160]u8 = undefined;
    const hint = if (line_end == null) " (serve a long ?replay= log as a file, and give its URL)" else "";
    const text = try std.fmt.bufPrint(&text_buffer, "{d} {s}: the {s} is longer than {d} KiB{s}\n", .{
        @intFromEnum(status), status.phrase().?, what, max_head >> 10, hint,
    });
    try out.print("HTTP/1.1 {d} {s}\r\n", .{ @intFromEnum(status), status.phrase().? });
    for (common_headers) |h| try out.print("{s}: {s}\r\n", .{ h.name, h.value });
    try out.print("content-type: text/plain; charset=utf-8\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ text.len, text });
    try out.flush();
}

/// The page's Content-Security-Policy, the same as web/sw.js's `CSP` (which says why it has
/// 'unsafe-inline'; test/node/csp.mjs compares them).
const csp = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' 'unsafe-inline'; worker-src 'self' blob:; connect-src * data: blob:; img-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; manifest-src 'self' data:; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

/// Headers on every response.
const common_headers = [_]http.Header{
    .{ .name = "content-security-policy", .value = csp },
    .{ .name = "cross-origin-opener-policy", .value = "same-origin" },
    .{ .name = "cross-origin-embedder-policy", .value = "require-corp" },
    .{ .name = "cache-control", .value = "no-cache" },
};

fn handle(context: *const Context, request: *http.Server.Request) !void {
    const io = context.io;
    const method = request.head.method;
    if (method != .GET and method != .HEAD) {
        return respondText(request, .method_not_allowed, .{ .name = "allow", .value = "GET, HEAD" });
    }
    var path_buffer: [1024]u8 = undefined;
    const path = resolvePath(request.head.target, &path_buffer) catch
        return respondText(request, .bad_request, null);
    const file = context.open(path) catch return respondText(request, .not_found, null);
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return respondText(request, .not_found, null);

    var range_buffer: [64]u8 = undefined;
    const range = if (header(request, "range")) |value| parseRange(value, stat.size) catch {
        const content_range = try std.fmt.bufPrint(&range_buffer, "bytes */{d}", .{stat.size});
        return respondText(request, .range_not_satisfiable, .{ .name = "content-range", .value = content_range });
    } else null;
    const start, const len = if (range) |r| .{ r.start, r.len } else .{ 0, stat.size };
    const status: http.Status = if (range != null) .partial_content else .ok;

    var headers: [common_headers.len + 3]http.Header = undefined;
    headers[0..common_headers.len].* = common_headers;
    headers[common_headers.len..][0..2].* = .{
        .{ .name = "content-type", .value = contentType(path) },
        .{ .name = "accept-ranges", .value = "bytes" },
    };
    var n_headers: usize = common_headers.len + 2;
    if (range != null) {
        const value = try std.fmt.bufPrint(&range_buffer, "bytes {d}-{d}/{d}", .{ start, start + len - 1, stat.size });
        headers[n_headers] = .{ .name = "content-range", .value = value };
        n_headers += 1;
    }
    log.info("{t} {s} {d} {d} bytes", .{ request.head.method, shortTarget(request.head.target), @intFromEnum(status), len });

    var body_buffer: [16 << 10]u8 = undefined;
    var body = try request.respondStreaming(&body_buffer, .{
        .content_length = len,
        .respond_options = .{ .status = status, .extra_headers = headers[0..n_headers] },
    });
    // HEAD requests stream too: the body writer drops the bytes but counts them.
    var file_buffer: [16 << 10]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    try file_reader.seekTo(start);
    try file_reader.interface.streamExact64(&body.writer, len);
    try body.end();
}

fn respondText(request: *http.Server.Request, status: http.Status, extra: ?http.Header) !void {
    logRequest(request, status);
    var headers: [common_headers.len + 2]http.Header = undefined;
    headers[0..common_headers.len].* = common_headers;
    headers[common_headers.len] = .{ .name = "content-type", .value = "text/plain; charset=utf-8" };
    var n_headers: usize = common_headers.len + 1;
    if (extra) |h| {
        headers[n_headers] = h;
        n_headers += 1;
    }
    var text_buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buffer, "{d} {s}\n", .{ @intFromEnum(status), status.phrase().? });
    try request.respond(text, .{
        .status = status,
        .extra_headers = headers[0..n_headers],
        // Close instead of discarding a body: the std asserts that a POST without a length has none.
        .keep_alive = !request.head.method.requestHasBody(),
    });
}

fn logRequest(request: *const http.Server.Request, status: http.Status) void {
    log.info("{t} {s} {d}", .{ request.head.method, shortTarget(request.head.target), @intFromEnum(status) });
}

/// A request target for the log: a long one's start.
fn shortTarget(target: []const u8) []const u8 {
    return target[0..@min(target.len, 200)];
}

/// The value of the first header called `name` (case-insensitive).
fn header(request: *const http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// Maps a request target to a path relative to the root: drops the query, percent-decodes, and
/// rejects anything that could leave the root (`..` segments, backslashes, NUL). Empty and `.`
/// segments are dropped, and a path ending in `/` gets `index.html`.
pub fn resolvePath(target: []const u8, buffer: []u8) error{BadPath}![]const u8 {
    const index = "index.html";
    const raw = target[0 .. std.mem.findAny(u8, target, "?#") orelse target.len];
    if (raw.len == 0 or raw[0] != '/' or raw.len + index.len > buffer.len) return error.BadPath;
    @memcpy(buffer[0..raw.len], raw);
    const decoded = std.Uri.percentDecodeInPlace(buffer[0..raw.len]);
    const is_dir = decoded[decoded.len - 1] == '/';

    // Compact the segments to the front of `buffer`; writing never overtakes reading.
    var len: usize = 0;
    var it = std.mem.splitScalar(u8, decoded, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..") or std.mem.findAny(u8, segment, "\\\x00") != null)
            return error.BadPath;
        if (len != 0) {
            buffer[len] = '/';
            len += 1;
        }
        std.mem.copyForwards(u8, buffer[len..], segment);
        len += segment.len;
    }
    if (is_dir or len == 0) {
        if (len != 0) {
            buffer[len] = '/';
            len += 1;
        }
        @memcpy(buffer[len..][0..index.len], index);
        len += index.len;
    }
    return buffer[0..len];
}

pub const Range = struct { start: u64, len: u64 };

/// Parses a `Range` header for a file of `size` bytes. Null means "send the whole file": other
/// units and multiple ranges are ignored, as RFC 9110 allows.
pub fn parseRange(value: []const u8, size: u64) error{InvalidRange}!?Range {
    const prefix = "bytes=";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const spec = value[prefix.len..];
    if (std.mem.findScalar(u8, spec, ',') != null) return null;
    const dash = std.mem.findScalar(u8, spec, '-') orelse return error.InvalidRange;
    const first = spec[0..dash];
    const last = spec[dash + 1 ..];

    if (first.len == 0) {
        // `bytes=-n`: the last n bytes.
        const n = try parseDigits(last);
        if (n == 0 or size == 0) return error.InvalidRange;
        const len = @min(n, size);
        return .{ .start = size - len, .len = len };
    }
    const start = try parseDigits(first);
    if (start >= size) return error.InvalidRange;
    const end = if (last.len == 0) size - 1 else @min(try parseDigits(last), size - 1);
    if (end < start) return error.InvalidRange;
    return .{ .start = start, .len = end - start + 1 };
}

fn parseDigits(text: []const u8) error{InvalidRange}!u64 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidRange;
    return std.fmt.parseInt(u64, text, 10) catch error.InvalidRange;
}

pub fn contentType(path: []const u8) []const u8 {
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".wasm", "application/wasm" },
        .{ ".json", "application/json" },
        .{ ".md", "text/markdown; charset=utf-8" },
        .{ ".webmanifest", "application/manifest+json" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
    };
    const ext = std.fs.path.extension(path);
    for (types) |t| if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    return "application/octet-stream";
}

test parseArgs {
    const defaults = try parseArgs(&.{});
    try std.testing.expectEqualStrings("zig-out/web", defaults.root);
    try std.testing.expectEqualStrings("127.0.0.1", defaults.addr);
    try std.testing.expectEqual(8080, defaults.port);
    try std.testing.expectEqual(null, defaults.bare);
    try std.testing.expectEqual(null, defaults.image);

    const o = try parseArgs(&.{ "--port", "9000", "--bare", "a.elf", "--root", "web", "--addr", "::1", "--kernel", "Image", "--initrd", "rd", "--image", "out" });
    try std.testing.expectEqual(9000, o.port);
    try std.testing.expectEqualStrings("a.elf", o.bare.?);
    try std.testing.expectEqualStrings("Image", o.kernel.?);
    try std.testing.expectEqualStrings("rd", o.initrd.?);
    try std.testing.expectEqualStrings("out", o.image.?);
    try std.testing.expectEqualStrings("web", o.root);
    try std.testing.expectEqualStrings("::1", o.addr);

    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{"--port"}));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--port", "65536" }));
    try std.testing.expectError(error.InvalidArgs, parseArgs(&.{ "--nope", "x" }));
}

test resolvePath {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "/", "index.html" },
        .{ "/?bare=/bare.elf&mem=64", "index.html" },
        .{ "/main.js", "main.js" },
        .{ "/vendor/xterm.css#x", "vendor/xterm.css" },
        .{ "//vendor/./xterm.css", "vendor/xterm.css" },
        .{ "/vendor/", "vendor/index.html" },
        .{ "/a%20b.js", "a b.js" },
        .{ "/.", "index.html" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try resolvePath(case[0], &buffer));
    }
    const rejected = [_][]const u8{
        "",               "main.js",        "/../etc/passwd", "/vendor/../../x",
        "/%2e%2e/secret", "/..%2fsecret",   "/a\\..\\b",      "/a%00.js",
        "/..",            "/" ++ "x" ** 60,
    };
    for (rejected) |target| {
        try std.testing.expectError(error.BadPath, resolvePath(target, &buffer));
    }
}

test parseRange {
    const cases = [_]struct { []const u8, ?Range }{
        .{ "bytes=0-99", .{ .start = 0, .len = 100 } },
        .{ "bytes=10-", .{ .start = 10, .len = 990 } },
        .{ "bytes=990-5000", .{ .start = 990, .len = 10 } },
        .{ "bytes=-100", .{ .start = 900, .len = 100 } },
        .{ "bytes=-5000", .{ .start = 0, .len = 1000 } },
        .{ "bytes=999-999", .{ .start = 999, .len = 1 } },
        .{ "items=0-1", null },
        .{ "bytes=0-1,5-6", null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], try parseRange(case[0], 1000));
    }
    const invalid = [_][]const u8{ "bytes=1000-", "bytes=5-2", "bytes=-0", "bytes=x-1", "bytes=+1-2", "bytes=", "bytes=-" };
    for (invalid) |value| {
        try std.testing.expectError(error.InvalidRange, parseRange(value, 1000));
    }
    try std.testing.expectError(error.InvalidRange, parseRange("bytes=0-", 0));
}

test contentType {
    try std.testing.expectEqualStrings("application/wasm", contentType("engine32.wasm"));
    try std.testing.expectEqualStrings("text/html; charset=utf-8", contentType("index.html"));
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", contentType("vendor/xterm.mjs"));
    try std.testing.expectEqualStrings("text/css; charset=utf-8", contentType("vendor/xterm.css"));
    try std.testing.expectEqualStrings("application/json", contentType("vm.json"));
    try std.testing.expectEqualStrings("application/manifest+json", contentType("manifest.webmanifest"));
    try std.testing.expectEqualStrings("image/svg+xml", contentType("icon.svg"));
    try std.testing.expectEqualStrings("image/png", contentType("icon-192.png"));
    try std.testing.expectEqualStrings("application/octet-stream", contentType("bare.elf"));
    try std.testing.expectEqualStrings("application/octet-stream", contentType("README"));
}

test "a long request line is served, a longer one answered with 414, a long head with 431" {
    const allocator = std.testing.allocator;
    // A page with a ?replay=data: log of 60 KB.
    const long = try std.fmt.allocPrint(allocator, "GET /web/index.html?replay=data:{s} HTTP/1.1\r\nhost: x\r\n\r\n", .{"A" ** 60_000});
    defer allocator.free(long);
    comptime std.debug.assert(max_head >= 64 << 10);
    var in: Io.Reader = .fixed(long);
    var send: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&send);
    var server: http.Server = .init(&in, &out);
    const request = try server.receiveHead();
    try std.testing.expectEqual(60_000 + "/web/index.html?replay=data:".len, request.head.target.len);

    var answer: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&answer);
    try respondOversize(&w, "GET /?replay=data:AAAAAAAA");
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "HTTP/1.1 414 URI Too Long\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "414 URI Too Long: the request line is longer than 256 KiB (serve a long ?replay= log as a file, and give its URL)\n"));
    w = .fixed(&answer);
    try respondOversize(&w, "GET / HTTP/1.1\r\ncookie: xxxxxxxx");
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "HTTP/1.1 431 Request Header Fields Too Large\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "the request head is longer than 256 KiB\n"));
}

test sentWithBody {
    for (
        [_][]const u8{ "GET / HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\ncontent-length: 0\r\n\r\n", "GET / HTTP/1.1\r\ncontent-length: 3\r\n\r\n", "HEAD / HTTP/1.1\r\ntransfer-encoding: chunked\r\n\r\n", "POST / HTTP/1.1\r\n\r\n" },
        [_]bool{ false, false, true, true, true },
    ) |text, expected| {
        const head: http.Server.Request.Head = try .parse(text);
        try std.testing.expectEqual(expected, sentWithBody(&head));
    }
}
