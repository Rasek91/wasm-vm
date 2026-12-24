//! HTTP/1.1 for the fetch network: the guest's requests parsed off its connections (request line,
//! headers, a body by Content-Length or chunked), turned into what fetch() takes (an absolute
//! URL and the headers a page may send), and fetch()'s responses written back as HTTP/1.1.
//!
//! The body of a fetch() response is already decoded (gzip, br) and its Content-Length may be the
//! encoded one, which a cross-origin page can't even tell, so responses go to the guest chunked
//! (HTTP/1.1) or delimited by the end of the connection (HTTP/1.0), without Content-Length or
//! Content-Encoding.

const std = @import("std");
const wsf = @import("ws_frame");

pub const max_head = 64 << 10;
pub const max_headers = 128;
/// Request bodies are collected whole before fetch() gets them (it can't stream a request body
/// over HTTP/1.1).
pub const max_body = 64 << 20;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Framing = union(enum) {
    none,
    length: u64,
    chunked,
};

/// A request's line and headers (slices into the bytes they were parsed from).
pub const Head = struct {
    method: []const u8,
    target: []const u8,
    /// HTTP/1.<minor>.
    minor: u1,
    headers: [max_headers]Header,
    n_headers: usize,
    /// The head's length, with the empty line.
    len: usize,
    body: Framing,
    keep_alive: bool,
    expect_continue: bool,

    pub fn header(h: *const Head, name: []const u8) ?[]const u8 {
        for (h.headers[0..h.n_headers]) |x| {
            if (std.ascii.eqlIgnoreCase(x.name, name)) return x.value;
        }
        return null;
    }

    pub fn all(h: *const Head) []const Header {
        return h.headers[0..h.n_headers];
    }
};

pub const ParseError = error{ BadRequest, HeadTooLarge, BodyTooLarge, UnsupportedVersion };

fn isToken(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

pub fn isTokenText(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!isToken(c)) return false;
    return true;
}

/// Whether the comma-separated list `value` has `item` (case-insensitive).
pub fn hasToken(value: []const u8, item: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), item)) return true;
    }
    return false;
}

/// Parses the head at the start of `buf`: null while it's incomplete. Lines may end in CRLF or
/// LF; empty lines before the request line are skipped.
pub fn parseHead(buf: []const u8) ParseError!?Head {
    var start: usize = 0;
    while (start < buf.len and (buf[start] == '\r' or buf[start] == '\n')) start += 1;
    const end = blk: {
        var i = start;
        while (std.mem.indexOfScalarPos(u8, buf, i, '\n')) |nl| {
            if (nl + 1 < buf.len and buf[nl + 1] == '\n') break :blk nl + 2;
            if (nl + 2 < buf.len and buf[nl + 1] == '\r' and buf[nl + 2] == '\n') break :blk nl + 3;
            if (nl + 2 >= buf.len) break;
            i = nl + 1;
        }
        if (buf.len > max_head) return error.HeadTooLarge;
        return null;
    };
    if (end > max_head) return error.HeadTooLarge;
    var h: Head = undefined;
    h.len = end;
    h.n_headers = 0;
    var lines = std.mem.splitScalar(u8, buf[start..end], '\n');
    const request_line = std.mem.trimEnd(u8, lines.first(), "\r");
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    h.method = parts.next() orelse return error.BadRequest;
    h.target = parts.next() orelse return error.BadRequest;
    const version = parts.next() orelse return error.BadRequest;
    if (parts.next() != null or !isTokenText(h.method) or h.target.len == 0) return error.BadRequest;
    for (h.target) |c| if (c <= ' ' or c == 0x7f) return error.BadRequest;
    if (std.mem.eql(u8, version, "HTTP/1.1")) {
        h.minor = 1;
    } else if (std.mem.eql(u8, version, "HTTP/1.0")) {
        h.minor = 0;
    } else if (std.mem.startsWith(u8, version, "HTTP/")) {
        return error.UnsupportedVersion;
    } else return error.BadRequest;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') return error.BadRequest; // obsolete line folding
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = line[0..colon];
        if (!isTokenText(name)) return error.BadRequest;
        if (h.n_headers == max_headers) return error.HeadTooLarge;
        h.headers[h.n_headers] = .{ .name = name, .value = std.mem.trim(u8, line[colon + 1 ..], " \t") };
        h.n_headers += 1;
    }
    h.body = .none;
    if (h.header("transfer-encoding")) |te| {
        // Chunked must be the last coding; nothing else is supported.
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, te, " \t"), "chunked")) return error.BadRequest;
        h.body = .chunked;
    } else if (h.header("content-length")) |cl| {
        const n = std.fmt.parseInt(u64, cl, 10) catch return error.BadRequest;
        for (h.all()) |x| {
            if (std.ascii.eqlIgnoreCase(x.name, "content-length") and !std.mem.eql(u8, x.value, cl)) return error.BadRequest;
        }
        if (n > max_body) return error.BodyTooLarge;
        if (n > 0) h.body = .{ .length = n };
    }
    const connection = h.header("connection") orelse "";
    h.keep_alive = if (h.minor == 1) !hasToken(connection, "close") else hasToken(connection, "keep-alive");
    h.expect_continue = h.minor == 1 and h.body != .none and if (h.header("expect")) |e| std.ascii.eqlIgnoreCase(e, "100-continue") else false;
    return h;
}

/// Decodes a chunked body as it arrives.
pub const Chunked = struct {
    state: enum { size, ext, size_lf, data, data_cr, data_lf, trailer, done } = .size,
    size: u64 = 0,
    digits: u8 = 0,
    /// The current trailer line's length (0: the empty line that ends the body).
    line: usize = 0,

    pub fn done(c: *const Chunked) bool {
        return c.state == .done;
    }

    /// Takes bytes from `in`, appending the data to `body`; returns how many it took (all of
    /// them unless the body ended).
    pub fn feed(c: *Chunked, gpa: std.mem.Allocator, in: []const u8, body: *std.ArrayList(u8)) (ParseError || std.mem.Allocator.Error)!usize {
        var i: usize = 0;
        while (i < in.len and c.state != .done) {
            const b = in[i];
            switch (c.state) {
                .size => switch (b) {
                    '0'...'9', 'a'...'f', 'A'...'F' => {
                        if (c.digits == 15) return error.BodyTooLarge;
                        c.size = c.size * 16 + (std.fmt.charToDigit(b, 16) catch unreachable);
                        c.digits += 1;
                        i += 1;
                    },
                    ';', ' ', '\t' => {
                        c.state = .ext;
                        i += 1;
                    },
                    '\r' => {
                        c.state = .size_lf;
                        i += 1;
                    },
                    '\n' => c.state = .size_lf,
                    else => return error.BadRequest,
                },
                .ext => {
                    if (b == '\r') c.state = .size_lf else if (b == '\n') {
                        c.state = .size_lf;
                        continue;
                    }
                    i += 1;
                },
                .size_lf => {
                    if (b != '\n' or c.digits == 0) return error.BadRequest;
                    i += 1;
                    c.digits = 0;
                    if (c.size == 0) {
                        c.state = .trailer;
                        c.line = 0;
                    } else {
                        if (body.items.len + c.size > max_body) return error.BodyTooLarge;
                        c.state = .data;
                    }
                },
                .data => {
                    const n: usize = @intCast(@min(c.size, in.len - i));
                    try body.appendSlice(gpa, in[i..][0..n]);
                    i += n;
                    c.size -= n;
                    if (c.size == 0) c.state = .data_cr;
                },
                .data_cr => {
                    if (b == '\r') i += 1;
                    c.state = .data_lf;
                },
                .data_lf => {
                    if (b != '\n') return error.BadRequest;
                    i += 1;
                    c.state = .size;
                },
                .trailer => {
                    i += 1;
                    if (b == '\n') {
                        if (c.line == 0) c.state = .done else c.line = 0;
                    } else if (b != '\r') {
                        c.line += 1;
                        if (c.line > max_head) return error.HeadTooLarge;
                    }
                },
                .done => unreachable,
            }
        }
        return i;
    }
};

pub const Upgrade = enum { none, websocket, bad };

/// Whether a request asks for a WebSocket (`Connection: Upgrade`, `Upgrade: websocket`), and if
/// it does, whether it's a valid one (RFC 6455 4.1: an HTTP/1.1 GET without a body, version 13, a
/// key of 16 bytes in base64).
pub fn webSocketUpgrade(h: *const Head) Upgrade {
    const upgrade = h.header("upgrade") orelse return .none;
    if (!hasToken(upgrade, "websocket") or !hasToken(h.header("connection") orelse "", "upgrade")) return .none;
    if (h.minor != 1 or !std.mem.eql(u8, h.method, "GET") or h.body != .none) return .bad;
    const version = h.header("sec-websocket-version") orelse return .bad;
    if (!std.mem.eql(u8, version, "13")) return .bad;
    if (!wsf.validKey(h.header("sec-websocket-key") orelse return .bad)) return .bad;
    return .websocket;
}

/// Request headers that don't go to fetch(): hop-by-hop ones, the ones the browser sets itself
/// (it ignores them, or refuses the request), and User-Agent (it would make most cross-origin
/// requests need a CORS preflight; the browser sends its own).
pub fn dropRequestHeader(name: []const u8) bool {
    const dropped = [_][]const u8{
        "host",                           "connection",                    "keep-alive",
        "proxy-connection",               "transfer-encoding",             "te",
        "trailer",                        "upgrade",                       "content-length",
        "expect",                         "accept-encoding",               "accept-charset",
        "access-control-request-headers", "access-control-request-method", "cookie",
        "cookie2",                        "date",                          "dnt",
        "origin",                         "referer",                       "set-cookie",
        "via",                            "user-agent",                    "access-control-request-private-network",
        "permissions-policy",
    };
    for (dropped) |d| if (std.ascii.eqlIgnoreCase(name, d)) return true;
    return std.ascii.startsWithIgnoreCase(name, "proxy-") or std.ascii.startsWithIgnoreCase(name, "sec-");
}

/// Response headers that don't go to the guest: hop-by-hop ones and the ones that describe the
/// body as it was on the wire (fetch() has decoded it).
pub fn dropResponseHeader(name: []const u8) bool {
    const dropped = [_][]const u8{
        "connection", "keep-alive", "proxy-connection", "transfer-encoding", "te",
        "trailer",    "upgrade",    "content-length",   "content-encoding",
    };
    for (dropped) |d| if (std.ascii.eqlIgnoreCase(name, d)) return true;
    return false;
}

/// Methods fetch() refuses.
pub fn forbiddenMethod(method: []const u8) bool {
    for ([_][]const u8{ "CONNECT", "TRACE", "TRACK" }) |m| if (std.ascii.eqlIgnoreCase(method, m)) return true;
    return false;
}

/// Methods whose requests have no body for fetch().
pub fn bodyless(method: []const u8) bool {
    return std.ascii.eqlIgnoreCase(method, "GET") or std.ascii.eqlIgnoreCase(method, "HEAD");
}

fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 260) return false;
    for (host) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_', ':', '[', ']' => {},
        else => return false,
    };
    return true;
}

pub const UrlError = error{ BadRequest, NoSpaceLeft };

/// The absolute URL of a request with target `target` on a connection to `scheme`://`authority`
/// (from its Host header, or the TLS name and port). An absolute-form target is taken as it is.
/// The target's bytes that aren't ASCII come out as %XX, whatever they encode: JS gets text, and a
/// browser does the same with a raw one.
pub fn url(out: []u8, scheme: []const u8, authority: []const u8, target: []const u8) UrlError![]u8 {
    var w: std.Io.Writer = .fixed(out);
    if (!std.ascii.startsWithIgnoreCase(target, "http://") and !std.ascii.startsWithIgnoreCase(target, "https://")) {
        if (target[0] != '/' or !validHost(authority)) return error.BadRequest;
        w.print("{s}://{s}", .{ scheme, authority }) catch return error.NoSpaceLeft;
    }
    for (target) |c| {
        (if (c < 0x80) w.writeByte(c) else w.print("%{X:0>2}", .{c})) catch return error.NoSpaceLeft;
    }
    return w.buffered();
}

/// A header's value as JSON for the page: a character a byte, as fetch()'s Headers want it (a
/// ByteString), since the bytes needn't be UTF-8.
pub const ByteString = struct {
    bytes: []const u8,

    pub fn jsonStringify(b: ByteString, json: *std.json.Stringify) !void {
        try json.beginWriteRaw();
        const w = json.writer;
        try w.writeByte('"');
        for (b.bytes) |*c| {
            if (c.* < 0x80) try std.json.Stringify.encodeJsonStringChars(c[0..1], .{}, w) else try w.print("\\u{x:0>4}", .{c.*});
        }
        try w.writeByte('"');
        json.endWriteRaw();
    }
};

/// The standard reason phrase of a status (HTTP/2 responses have none of their own).
pub fn reason(status: u16) []const u8 {
    return switch (status) {
        100 => "Continue",
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Content Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        421 => "Misdirected Request",
        422 => "Unprocessable Content",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        else => "Unknown",
    };
}

/// Whether a response to `method` with `status` has a body.
pub fn hasBody(method: []const u8, status: u16) bool {
    return !(std.ascii.eqlIgnoreCase(method, "HEAD") or status < 200 or status == 204 or status == 304);
}

/// How a response's body goes to the guest: chunked for HTTP/1.1, else until the connection ends.
pub fn responseFraming(minor: u1, with_body: bool) Framing {
    if (!with_body) return .none;
    return if (minor == 1) .chunked else .none;
}

/// Writes a response head: the status line, `headers` minus the dropped ones, the framing and
/// the connection's fate.
pub fn writeHead(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    status: u16,
    phrase: []const u8,
    headers: []const Header,
    framing: Framing,
    keep_alive: bool,
) !void {
    const w = out;
    try w.print(gpa, "HTTP/1.1 {d} {s}\r\n", .{ status, if (phrase.len > 0) phrase else reason(status) });
    for (headers) |x| {
        if (dropResponseHeader(x.name)) continue;
        // Header values from JS can't hold CR or LF; make sure.
        if (std.mem.indexOfAny(u8, x.value, "\r\n") != null or !isTokenText(x.name)) continue;
        try w.print(gpa, "{s}: {s}\r\n", .{ x.name, x.value });
    }
    switch (framing) {
        .none => {},
        .length => |n| try w.print(gpa, "Content-Length: {d}\r\n", .{n}),
        .chunked => try w.appendSlice(gpa, "Transfer-Encoding: chunked\r\n"),
    }
    try w.appendSlice(gpa, if (keep_alive) "Connection: keep-alive\r\n\r\n" else "Connection: close\r\n\r\n");
}

/// One chunk of a chunked body (empty: the last one).
pub fn writeChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    if (data.len == 0) return out.appendSlice(gpa, "0\r\n\r\n");
    try out.print(gpa, "{x}\r\n", .{data.len});
    try out.appendSlice(gpa, data);
    try out.appendSlice(gpa, "\r\n");
}

/// A whole response made here (an error, or the CA certificate): a text body with Content-Length.
pub fn writeSimple(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    status: u16,
    content_type: []const u8,
    body: []const u8,
    with_body: bool,
    keep_alive: bool,
) !void {
    const headers = [_]Header{
        .{ .name = "Content-Type", .value = content_type },
        .{ .name = "Cache-Control", .value = "no-store" },
        .{ .name = "Server", .value = "wasm-vm fetch network" },
    };
    try writeHead(gpa, out, status, "", &headers, .{ .length = body.len }, keep_alive);
    if (with_body) try out.appendSlice(gpa, body);
}

const testing = std.testing;

test "a GET head with keep-alive" {
    const req = "GET /a/b?c=d HTTP/1.1\r\nHost: example.com\r\nUser-Agent: curl/8\r\nAccept: */*\r\n\r\nGET / HTTP/1.1\r\n";
    const h = (try parseHead(req)).?;
    try testing.expectEqualStrings("GET", h.method);
    try testing.expectEqualStrings("/a/b?c=d", h.target);
    try testing.expectEqual(@as(u1, 1), h.minor);
    try testing.expectEqual(@as(usize, 3), h.n_headers);
    try testing.expectEqualStrings("example.com", h.header("HOST").?);
    try testing.expectEqual(Framing.none, h.body);
    try testing.expect(h.keep_alive and !h.expect_continue);
    try testing.expectEqualStrings("GET / HTTP/1.1\r\n", req[h.len..]);
    // Incomplete heads, bare LFs, HTTP/1.0.
    try testing.expectEqual(@as(?Head, null), try parseHead("GET / HTTP/1.1\r\nHost: x\r\n"));
    try testing.expectEqual(@as(?Head, null), try parseHead("GET / HTTP/1.1\r\nHost: x\r\n\r"));
    const lf = (try parseHead("\r\nHEAD /x HTTP/1.0\nConnection: Keep-Alive\n\n")).?;
    try testing.expectEqualStrings("HEAD", lf.method);
    try testing.expect(lf.minor == 0 and lf.keep_alive);
    try testing.expect(!(try parseHead("GET / HTTP/1.0\r\n\r\n")).?.keep_alive);
    try testing.expect(!(try parseHead("GET / HTTP/1.1\r\nConnection: Close\r\n\r\n")).?.keep_alive);
}

test "bodies: Content-Length, chunked, Expect" {
    const p = (try parseHead("POST /up HTTP/1.1\r\nHost: h\r\nContent-Length: 11\r\nExpect: 100-continue\r\n\r\n")).?;
    try testing.expectEqual(Framing{ .length = 11 }, p.body);
    try testing.expect(p.expect_continue);
    const c = (try parseHead("PUT /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")).?;
    try testing.expectEqual(Framing.chunked, c.body);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var d: Chunked = .{};
    const wire = "5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: 1\r\n\r\nNEXT";
    // Fed a byte at a time and all at once.
    for (wire[0 .. wire.len - 4]) |b| try testing.expectEqual(@as(usize, 1), try d.feed(testing.allocator, &.{b}, &body));
    try testing.expect(d.done());
    try testing.expectEqualStrings("hello world", body.items);
    body.clearRetainingCapacity();
    var d2: Chunked = .{};
    try testing.expectEqual(wire.len - 4, try d2.feed(testing.allocator, wire, &body));
    try testing.expectEqualStrings("hello world", body.items);
    var d3: Chunked = .{};
    try testing.expectError(error.BadRequest, d3.feed(testing.allocator, "zz\r\n", &body));
}

test "bad requests" {
    try testing.expectError(error.BadRequest, parseHead("GET /\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("GET / x HTTP/1.1\r\n\r\n"));
    try testing.expectError(error.UnsupportedVersion, parseHead("GET / HTTP/2.0\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("GET / HTTP/1.1\r\nNo colon\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("GET / HTTP/1.1\r\nA: b\r\n folded\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("POST / HTTP/1.1\r\nContent-Length: x\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n"));
    try testing.expectError(error.BadRequest, parseHead("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n"));
    try testing.expectError(error.BodyTooLarge, parseHead("POST / HTTP/1.1\r\nContent-Length: 999999999999\r\n\r\n"));
    const big = "GET / HTTP/1.1\r\nA: " ++ "x" ** max_head;
    try testing.expectError(error.HeadTooLarge, parseHead(big));
}

test "URLs and headers for fetch()" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("https://example.com:8443/x?y", try url(&buf, "https", "example.com:8443", "/x?y"));
    try testing.expectEqualStrings("http://a.test/p", try url(&buf, "https", "a.test", "http://a.test/p"));
    try testing.expectError(error.BadRequest, url(&buf, "http", "a.test", "*"));
    try testing.expectError(error.BadRequest, url(&buf, "http", "a b", "/"));
    // Latin-1 and UTF-8 alike.
    try testing.expectEqualStrings("http://a.test/caf%E9?%C3%A9=%FF", try url(&buf, "http", "a.test", "/caf\xe9?é=\xff"));
    try testing.expectEqualStrings("http://b.test/%80", try url(&buf, "http", "a.test", "http://b.test/\x80"));
    try testing.expectError(error.NoSpaceLeft, url(buf[0..20], "http", "a.test", "/123\xe9\xe9"));
    try testing.expectEqual(20, (try url(buf[0..20], "http", "a.test", "/123\xe9")).len);
    const header = try std.fmt.allocPrint(testing.allocator, "{f}", .{std.json.fmt(ByteString{ .bytes = "a\"\xe9\xc3\xa9\t" }, .{})});
    defer testing.allocator.free(header);
    try testing.expectEqualStrings("\"a\\\"\\u00e9\\u00c3\\u00a9\\t\"", header);
    try testing.expect(dropRequestHeader("Host") and dropRequestHeader("sec-fetch-mode") and dropRequestHeader("Proxy-Authorization"));
    try testing.expect(dropRequestHeader("User-Agent") and !dropRequestHeader("Accept") and !dropRequestHeader("Authorization"));
    try testing.expect(forbiddenMethod("connect") and !forbiddenMethod("PATCH"));
}

test "WebSocket upgrades" {
    const ok = "GET /chat HTTP/1.1\r\nHost: a.test\r\nUpgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    try testing.expectEqual(Upgrade.websocket, webSocketUpgrade(&(try parseHead(ok)).?));
    try testing.expectEqual(Upgrade.none, webSocketUpgrade(&(try parseHead("GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n")).?));
    try testing.expectEqual(Upgrade.none, webSocketUpgrade(&(try parseHead("GET / HTTP/1.1\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n")).?));
    const bad = [_][]const u8{
        "POST /chat HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /chat HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n",
        "GET /chat HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: short\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET /chat HTTP/1.0\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    };
    for (bad) |b| try testing.expectEqual(Upgrade.bad, webSocketUpgrade(&(try parseHead(b)).?));
}

test "response heads and chunks" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const hs = [_]Header{
        .{ .name = "content-type", .value = "text/plain" },
        .{ .name = "content-length", .value = "5" },
        .{ .name = "content-encoding", .value = "gzip" },
        .{ .name = "x-bad", .value = "a\r\nInjected: 1" },
    };
    try writeHead(testing.allocator, &out, 200, "", &hs, .chunked, true);
    try writeChunk(testing.allocator, &out, "hello");
    try writeChunk(testing.allocator, &out, "");
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nTransfer-Encoding: chunked\r\n" ++
        "Connection: keep-alive\r\n\r\n5\r\nhello\r\n0\r\n\r\n", out.items);
    out.clearRetainingCapacity();
    try writeSimple(testing.allocator, &out, 502, "text/plain", "no", true, false);
    try testing.expectEqualStrings("HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n" ++
        "Server: wasm-vm fetch network\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno", out.items);
    try testing.expect(!hasBody("HEAD", 200) and !hasBody("GET", 304) and hasBody("GET", 404));
}
