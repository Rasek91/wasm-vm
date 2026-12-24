//! The fetch network (`#net=fetch`): the guest's network without a Wisp server. The engine's
//! network stack (engine/net/nat.zig) talks Wisp as it always does, and this module, in a worker
//! of the page (web/fetch-worker.js), is the Wisp server at the other end:
//! - DNS (UDP or TCP to port 53, wherever it goes): every name gets a made-up address
//!   (dns.zig), since the browser can't look names up.
//! - TCP to the HTTP ports (`ports`, default 80, 443, 8080, 8443): the connection ends here.
//!   It's TLS if the first byte says so (a handshake record; tls.zig, with a certificate from
//!   the page's CA, x509.zig), else plain HTTP; each HTTP/1.1 request on it (http.zig) becomes
//!   a fetch() of the page (an event for JS), and the response goes back as HTTP/1.1. Requests
//!   to http(s)://ca.wasm-vm.internal/ are answered here with the CA's certificate.
//! - A WebSocket upgrade request (GET with `Upgrade: websocket`) becomes the browser's
//!   WebSocket instead (fetch() can't upgrade): the 101 is made here once it opened, and the
//!   guest's frames become its messages and the other way round (`wsPump`, `wsMessage`). While
//!   the browser hasn't sent the guest's messages yet, JS pauses the stream (`wsPause`): the
//!   engine gets no new window, so the guest's upload waits.
//! - Any other TCP port is refused (the guest gets an RST) and any other UDP port too (an ICMP
//!   port unreachable from the engine).
//!
//! No I/O: the host feeds the engine's Wisp packets to `input`, the fetch() results to
//! `responseHead`/`responseBody`/`responseEnd`/`responseFail`, the WebSockets' to
//! `wsOpen`/`wsMessage`/`wsClosed`/`wsPause` (a WebSocket that didn't open: `responseFail`), and the
//! engine's acknowledgements of DATA bytes to `credit`; it sends `out` (records: little-endian
//! u32 length, packet) to the engine, the guest's WebSocket messages in `ws_out` (records:
//! little-endian u32 request, u8 opcode, little-endian u32 length, payload) to the WebSockets, and
//! handles `events` (JSON lines: requests to fetch, WebSockets to open, both to cancel). The wasm
//! exports at the bottom are that interface for JS.

const std = @import("std");
const builtin = @import("builtin");
const wisp = @import("wisp_client");
const frame = wisp.frame;
const wsf = @import("ws_frame");
pub const dns = @import("dns.zig");
pub const http = @import("http.zig");
pub const tls = @import("tls.zig");
pub const x509 = @import("x509.zig");

pub const ca_host = "ca.wasm-vm.internal";
/// DATA packets the engine may send on a stream before it needs a CONTINUE.
const window_packets = 128;
/// The largest DATA payload to the engine (its per-connection buffer is 256 KiB).
const max_data = 32 << 10;
pub const default_ports = [_]u16{ 80, 443, 8080, 8443 };
/// The largest WebSocket message from the guest (they go to the browser whole).
pub const max_ws_message = 64 << 20;

const Kind = enum { http, dns_tcp, dns_udp };

const Phase = enum {
    /// Reading a request's head.
    head,
    /// Reading its body.
    body,
    /// The request went to fetch(): waiting for the head of the response.
    waiting,
    /// Sending the response's body.
    streaming,
    /// A WebSocket (after the 101): frames both ways, to the end of the connection.
    websocket,
    /// Done with the connection: nothing more is read.
    closing,
};

const ResponseBody = enum { none, chunked, until_close };

/// A WebSocket upgrade request, and then the WebSocket.
const Ws = struct {
    /// The guest's Sec-WebSocket-Key.
    key: [24]u8,
    assembler: wsf.Assembler = .{ .max_message = max_ws_message },
    /// Close frames: one went to the guest; one came from it.
    close_sent: bool = false,
    close_received: bool = false,
};

const Stream = struct {
    id: u32,
    kind: Kind,
    /// The destination: the name its made-up address stands for, or the address.
    host: []u8,
    port: u16,
    window: frame.ServerWindow,
    tls: ?tls.Server = null,
    /// Decided by the first byte.
    sniffed: bool = false,
    /// From the guest, plain text not parsed yet (DNS over TCP: the raw bytes).
    in: std.ArrayList(u8) = .empty,
    /// For the guest, on the wire (encrypted with TLS), not sent yet.
    out: std.ArrayList(u8) = .empty,
    phase: Phase = .head,
    /// The request being read or answered.
    request: u32 = 0,
    method: [16]u8 = undefined,
    method_len: usize = 0,
    minor: u1 = 1,
    keep_alive: bool = true,
    body_framing: http.Framing = .none,
    chunked: http.Chunked = .{},
    body: std.ArrayList(u8) = .empty,
    /// The request's event, until its body is complete.
    event: std.ArrayList(u8) = .empty,
    /// A local answer (the CA's certificate): the URL's path.
    local: ?[]u8 = null,
    /// A WebSocket upgrade: the request goes to the browser's WebSocket(Stream), not fetch().
    ws: ?Ws = null,
    response: ResponseBody = .none,
    /// DATA payload bytes sent to the engine, and acknowledged by it.
    sent: u64 = 0,
    acked: u64 = 0,
    /// After the response that is going out: close (the guest asked, or the request was bad).
    close_after: bool = false,
    /// A request answered here with this status (bad target, a method fetch() refuses).
    reject: u16 = 0,
    reject_why: []const u8 = "",
    /// Close the stream once the current call is done (`Net.settle`), with this reason.
    close_now: ?frame.CloseReason = null,
    /// The browser's WebSocket has too much of the guest's data to send: the DATA packets taken
    /// meanwhile (`held`) don't count as drained, so the engine gets no new window.
    paused: bool = false,
    held: u32 = 0,

    fn deinit(s: *Stream, gpa: std.mem.Allocator) void {
        if (s.tls) |*t| t.deinit(gpa);
        s.in.deinit(gpa);
        s.out.deinit(gpa);
        s.body.deinit(gpa);
        s.event.deinit(gpa);
        if (s.local) |l| gpa.free(l);
        gpa.free(s.host);
    }

    fn scheme(s: *const Stream) []const u8 {
        return if (s.tls != null) "https" else "http";
    }

    fn methodName(s: *const Stream) []const u8 {
        return s.method[0..s.method_len];
    }
};

pub const Stats = struct {
    /// Requests that went to fetch(), and those that failed (a 502 to the guest; WebSockets that
    /// didn't open too).
    requests: u64 = 0,
    failed: u64 = 0,
    /// WebSocket upgrades that went to the browser's WebSocket, and messages both ways.
    websockets: u64 = 0,
    ws_up: u64 = 0,
    ws_down: u64 = 0,
    /// Answered here: the CA certificate, and bad requests.
    local: u64 = 0,
    dns: u64 = 0,
    tls: u64 = 0,
    tls_failed: u64 = 0,
    /// Connections and flows refused (not DNS or an HTTP port).
    refused: u64 = 0,
    /// Payload bytes from the guest and to it.
    up: u64 = 0,
    down: u64 = 0,
    streams: u32 = 0,
    active: u32 = 0,
    last_error: []const u8 = "",
};

pub const Net = struct {
    gpa: std.mem.Allocator,
    rng: std.Random.DefaultCsprng,
    ports: []const u16 = &default_ports,
    ca: ?x509.Ca = null,
    ca_pem: []u8 = &.{},
    table: dns.Table = .{},
    streams: std.AutoHashMapUnmanaged(u32, *Stream) = .empty,
    /// Request id -> stream id.
    requests: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    next_request: u32 = 1,
    /// Records for the engine, events for JS, and the guest's WebSocket messages.
    out: std.ArrayList(u8) = .empty,
    events: std.ArrayList(u8) = .empty,
    ws_out: std.ArrayList(u8) = .empty,
    stats: Stats = .{},
    last_error: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, seed: [32]u8) Net {
        return .{ .gpa = gpa, .rng = .init(seed) };
    }

    pub fn deinit(n: *Net) void {
        n.reset();
        n.streams.deinit(n.gpa);
        n.requests.deinit(n.gpa);
        n.table.deinit(n.gpa);
        if (n.ca) |*c| c.deinit(n.gpa);
        n.gpa.free(n.ca_pem);
        n.out.deinit(n.gpa);
        n.events.deinit(n.gpa);
        n.ws_out.deinit(n.gpa);
        n.last_error.deinit(n.gpa);
    }

    fn random(n: *Net) std.Random {
        return n.rng.random();
    }

    /// Makes a new CA.
    pub fn generateCa(n: *Net) !void {
        var seed: [80]u8 = undefined;
        n.random().bytes(&seed);
        try n.setCa(try x509.Ca.generate(n.gpa, seed));
    }

    /// Takes a saved CA (`x509.Ca.save`'s).
    pub fn loadCa(n: *Net, saved: []const u8) !void {
        var seed: [32]u8 = undefined;
        n.random().bytes(&seed);
        try n.setCa(try x509.Ca.load(n.gpa, saved, seed));
    }

    fn setCa(n: *Net, ca: x509.Ca) !void {
        var c = ca;
        errdefer c.deinit(n.gpa);
        const p = try x509.pem(n.gpa, c.der);
        if (n.ca) |*old| old.deinit(n.gpa);
        n.gpa.free(n.ca_pem);
        n.ca = c;
        n.ca_pem = p;
    }

    /// The WebSocket is "open": streams start over, and the handshake goes out (v2: INFO with
    /// UDP and stream confirmation, then the window on stream 0).
    pub fn open(n: *Net) !void {
        n.reset();
        var exts: [10]u8 = undefined;
        var at = frame.putExtension(&exts, 0, .udp, "") catch unreachable;
        at = frame.putExtension(&exts, at, .stream_confirmation, "") catch unreachable;
        try n.packet(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..at] } } });
        try n.packet(.{ .stream_id = 0, .payload = .{ .@"continue" = window_packets } });
    }

    fn reset(n: *Net) void {
        var it = n.streams.valueIterator();
        while (it.next()) |s| {
            if (s.*.request != 0) n.cancel(s.*.request);
            s.*.deinit(n.gpa);
            n.gpa.destroy(s.*);
        }
        n.streams.clearRetainingCapacity();
        n.requests.clearRetainingCapacity();
        n.stats.active = 0;
    }

    fn packet(n: *Net, p: frame.Packet) !void {
        const len = p.len();
        try n.out.ensureUnusedCapacity(n.gpa, 4 + len);
        var l: [4]u8 = undefined;
        std.mem.writeInt(u32, &l, @intCast(len), .little);
        n.out.appendSliceAssumeCapacity(&l);
        const at = n.out.items.len;
        n.out.items.len += len;
        _ = p.encode(n.out.items[at..]) catch unreachable;
    }

    fn event(n: *Net, value: anytype) !void {
        try n.events.print(n.gpa, "{f}\n", .{std.json.fmt(value, .{})});
    }

    fn cancel(n: *Net, request: u32) void {
        _ = n.requests.remove(request);
        n.event(.{ .t = "cancel", .id = request }) catch {};
    }

    pub fn setError(n: *Net, comptime fmt: []const u8, args: anytype) void {
        n.last_error.clearRetainingCapacity();
        n.last_error.print(n.gpa, fmt, args) catch {};
        // (The page gets it as JSON, which has no raw bytes: a name of the guest's may.)
        if (!std.unicode.utf8ValidateSlice(n.last_error.items)) {
            for (n.last_error.items) |*c| if (c.* >= 0x80) {
                c.* = '?';
            };
        }
    }

    /// One packet from the engine.
    pub fn input(n: *Net, bytes: []const u8) !void {
        const p = frame.decode(bytes) catch return;
        switch (p.payload) {
            // SHUTDOWN, HOP_LIMIT, CREDIT, CONNECT_HOP_LIMIT and LISTEN only come with wasm-vm's
            // extensions, which this server doesn't offer.
            .info, .@"continue", .shutdown, .hop_limit, .icmp_error, .credit, .connect_hop_limit, .listen, .listening, .accept => {},
            .connect => |c| try n.connect(p.stream_id, c),
            .data => |d| {
                const s = n.streams.get(p.stream_id) orelse return;
                n.stats.up += d.len;
                if (s.kind != .dns_udp) {
                    s.window.receive() catch {
                        n.closeStream(s, .throttled);
                        return n.settle(s);
                    };
                }
                n.data(s, d) catch n.closeStream(s, .network_error);
                if (s.close_now == null and s.kind != .dns_udp) {
                    if (s.paused) {
                        s.held += 1;
                    } else if (s.window.drain()) |grant| {
                        try n.packet(.{ .stream_id = s.id, .payload = .{ .@"continue" = grant } });
                    }
                }
                try n.settle(s);
            },
            .close => {
                const s = n.streams.get(p.stream_id) orelse return;
                n.free(s);
            },
        }
    }

    fn connect(n: *Net, id: u32, c: frame.Connect) !void {
        if (id == 0 or n.streams.contains(id)) return;
        const kind: ?Kind = switch (c.stream_type) {
            .tcp => if (c.port == 53) .dns_tcp else if (std.mem.indexOfScalar(u16, n.ports, c.port) != null) .http else null,
            .udp => if (c.port == 53) .dns_udp else null,
            .icmp, _ => null,
        };
        if (kind == null) {
            n.stats.refused += 1;
            return n.packet(.{ .stream_id = id, .payload = .{ .close = .connection_refused } });
        }
        const s = try n.gpa.create(Stream);
        errdefer n.gpa.destroy(s);
        const host = if (x509.parseIp(c.hostname)) |a| n.table.nameOf(a) orelse c.hostname else c.hostname;
        s.* = .{ .id = id, .kind = kind.?, .host = try n.gpa.dupe(u8, host), .port = c.port, .window = .init(window_packets) };
        errdefer n.gpa.free(s.host);
        try n.streams.put(n.gpa, id, s);
        n.stats.streams += 1;
        n.stats.active += 1;
        // Stream confirmation: the engine answers the guest's SYN now.
        if (kind.? != .dns_udp) try n.packet(.{ .stream_id = id, .payload = .{ .@"continue" = s.window.grant() } });
    }

    /// Frees a stream (the engine closed it, or we did).
    fn free(n: *Net, s: *Stream) void {
        if (s.request != 0) n.cancel(s.request);
        _ = n.streams.remove(s.id);
        n.stats.active -= 1;
        s.deinit(n.gpa);
        n.gpa.destroy(s);
    }

    /// Closes a stream from our side, once the current call is done (`settle`).
    fn closeStream(n: *Net, s: *Stream, reason: frame.CloseReason) void {
        _ = n;
        if (s.close_now == null) s.close_now = reason;
        s.phase = .closing;
    }

    /// At the end of every call that touched `s`: what it has for the engine goes out, and a
    /// stream to close is closed (after its data).
    fn settle(n: *Net, s: *Stream) !void {
        const flushed = n.flush(s);
        if (s.close_now) |reason| {
            n.packet(.{ .stream_id = s.id, .payload = .{ .close = reason } }) catch {};
            n.free(s);
        }
        return flushed;
    }

    /// Sends what is in `s.out` as DATA packets.
    fn flush(n: *Net, s: *Stream) !void {
        var rest = s.out.items;
        while (rest.len > 0) {
            const part = rest[0..@min(rest.len, max_data)];
            try n.packet(.{ .stream_id = s.id, .payload = .{ .data = part } });
            s.sent += part.len;
            n.stats.down += part.len;
            rest = rest[part.len..];
        }
        s.out.clearRetainingCapacity();
    }

    fn data(n: *Net, s: *Stream, d: []const u8) error{OutOfMemory}!void {
        switch (s.kind) {
            .dns_udp => {
                var buf: [512]u8 = undefined;
                n.stats.dns += 1;
                if (try dns.answer(&n.table, n.gpa, d, &buf)) |r| try n.packet(.{ .stream_id = s.id, .payload = .{ .data = r } });
            },
            .dns_tcp => {
                try s.in.appendSlice(n.gpa, d);
                var at: usize = 0;
                while (s.in.items.len - at >= 2) {
                    const len = std.mem.readInt(u16, s.in.items[at..][0..2], .big);
                    if (s.in.items.len - at < 2 + len) break;
                    var buf: [2 + 512]u8 = undefined;
                    n.stats.dns += 1;
                    if (try dns.answer(&n.table, n.gpa, s.in.items[at + 2 ..][0..len], buf[2..])) |r| {
                        std.mem.writeInt(u16, buf[0..2], @intCast(r.len), .big);
                        try s.out.appendSlice(n.gpa, buf[0 .. 2 + r.len]);
                    }
                    at += 2 + len;
                }
                const rest = s.in.items.len - at;
                std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[at..]);
                s.in.shrinkRetainingCapacity(rest);
                try n.flush(s);
            },
            .http => {
                if (!s.sniffed and d.len > 0) {
                    s.sniffed = true;
                    // A TLS handshake record (TLS 1.0 to 1.3 record versions).
                    if (d[0] == 0x16) {
                        s.tls = .{};
                        n.stats.tls += 1;
                    }
                }
                if (s.phase == .closing) return;
                if (s.tls) |*t| {
                    var ctx: CertCtx = .{ .net = n, .stream = s };
                    const id: tls.Identity = .{ .ctx = &ctx, .cert = CertCtx.get, .key = n.ca.?.leaf_key };
                    t.feed(n.gpa, d, &s.out, &s.in, id, n.random()) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.TlsFailed => {
                            n.stats.tls_failed += 1;
                            n.setError("TLS with {s}: {t}", .{ s.host, t.failure.? });
                            return n.closeStream(s, .voluntary);
                        },
                    };
                    // The guest is done (close_notify): answer what it asked, then close.
                    if (t.peer_closed or t.state == .closed) {
                        s.close_after = true;
                        if (s.phase == .websocket) {
                            try n.pump(s);
                            return n.closeStream(s, .voluntary);
                        }
                        if (s.request == 0 and s.phase == .head) return n.closeStream(s, .voluntary);
                    }
                } else {
                    try s.in.appendSlice(n.gpa, d);
                }
                try n.pump(s);
            },
        }
    }

    const CertCtx = struct {
        net: *Net,
        stream: *Stream,

        fn get(ctx: *anyopaque, sni: ?[]const u8) anyerror![]const u8 {
            const c: *CertCtx = @ptrCast(@alignCast(ctx));
            var serial: [16]u8 = undefined;
            c.net.random().bytes(&serial);
            var lower: [256]u8 = undefined;
            const host = sni orelse c.stream.host;
            return c.net.ca.?.leaf(c.net.gpa, std.ascii.lowerString(lower[0..@min(host.len, lower.len)], host[0..@min(host.len, lower.len)]), serial);
        }
    };

    /// Plain text to the guest (through TLS on a TLS connection).
    fn send(n: *Net, s: *Stream, bytes: []const u8) !void {
        if (s.tls) |*t| {
            if (!t.established()) return;
            try t.writeData(n.gpa, &s.out, bytes);
        } else try s.out.appendSlice(n.gpa, bytes);
    }

    /// Parses the requests on a connection as far as it can.
    fn pump(n: *Net, s: *Stream) error{OutOfMemory}!void {
        while (true) switch (s.phase) {
            .head => {
                const h = http.parseHead(s.in.items) catch |err| {
                    const status: u16 = switch (err) {
                        error.BadRequest => 400,
                        error.HeadTooLarge => 431,
                        error.BodyTooLarge => 413,
                        error.UnsupportedVersion => 505,
                    };
                    n.stats.local += 1;
                    s.minor = 1;
                    s.method_len = 0;
                    var why: [80]u8 = undefined;
                    const text = std.fmt.bufPrint(&why, "wasm-vm fetch network: {s}\n", .{http.reason(status)}) catch unreachable;
                    return n.answer(s, status, "text/plain", text, true);
                } orelse return;
                try n.startRequest(s, &h);
                const len = h.len;
                const rest = s.in.items.len - len;
                std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[len..]);
                s.in.shrinkRetainingCapacity(rest);
                if (s.phase != .body) return;
            },
            .body => {
                switch (s.body_framing) {
                    .none => {},
                    .length => |*left| {
                        const take: usize = @intCast(@min(left.*, s.in.items.len));
                        try s.body.appendSlice(n.gpa, s.in.items[0..take]);
                        left.* -= take;
                        const rest = s.in.items.len - take;
                        std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[take..]);
                        s.in.shrinkRetainingCapacity(rest);
                        if (left.* > 0) return;
                    },
                    .chunked => {
                        const took = s.chunked.feed(n.gpa, s.in.items, &s.body) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {
                                n.stats.local += 1;
                                return n.answer(s, if (err == error.BodyTooLarge) 413 else 400, "text/plain", "bad chunked body", true);
                            },
                        };
                        const rest = s.in.items.len - took;
                        std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[took..]);
                        s.in.shrinkRetainingCapacity(rest);
                        if (!s.chunked.done()) return;
                    },
                }
                try n.dispatch(s);
                if (s.phase != .head or s.close_now != null) return;
            },
            .websocket => return n.wsPump(s),
            .waiting, .streaming, .closing => return,
        };
    }

    /// A request's head is in: prepares its fetch() event (sent once the body is in).
    fn startRequest(n: *Net, s: *Stream, h: *const http.Head) !void {
        s.minor = h.minor;
        s.keep_alive = h.keep_alive;
        s.method_len = @min(h.method.len, s.method.len);
        @memcpy(s.method[0..s.method_len], h.method[0..s.method_len]);
        s.body_framing = h.body;
        s.chunked = .{};
        s.body.clearRetainingCapacity();
        s.event.clearRetainingCapacity();
        if (s.local) |l| n.gpa.free(l);
        s.local = null;
        s.ws = null;
        s.reject = 0;
        s.reject_why = "";
        s.phase = .body;
        if (h.expect_continue) try n.send(s, "HTTP/1.1 100 Continue\r\n\r\n");

        // The URL: the Host header, else the TLS name, else the destination (and its port).
        var authority_buf: [300]u8 = undefined;
        const default_port: u16 = if (s.tls != null) 443 else 80;
        const authority = h.header("host") orelse blk: {
            const name = if (s.tls) |t| t.sni orelse s.host else s.host;
            break :blk if (s.port == default_port) name else std.fmt.bufPrint(&authority_buf, "{s}:{d}", .{ name, s.port }) catch name;
        };
        var url_buf: [16384]u8 = undefined;
        const url = http.url(&url_buf, s.scheme(), authority, h.target) catch {
            s.reject = 400;
            return;
        };
        if (http.forbiddenMethod(h.method)) {
            s.reject = 405;
            return;
        }
        // http(s)://ca.wasm-vm.internal/...: answered here.
        const after_scheme = url[std.mem.indexOf(u8, url, "://").? + 3 ..];
        const host_end = std.mem.indexOfAny(u8, after_scheme, ":/?") orelse after_scheme.len;
        if (std.ascii.eqlIgnoreCase(after_scheme[0..host_end], ca_host)) {
            const path_at = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
            s.local = try n.gpa.dupe(u8, if (path_at < after_scheme.len) after_scheme[path_at..] else "/");
            return;
        }
        const upgrade = http.webSocketUpgrade(h);
        if (upgrade == .bad) {
            s.reject = 400;
            s.reject_why = "wasm-vm fetch network: a WebSocket upgrade needs GET, no body, Sec-WebSocket-Version: 13 and a Sec-WebSocket-Key\n";
            return;
        }
        const request = n.next_request;
        n.next_request +%= 1;
        if (n.next_request == 0) n.next_request = 1;
        s.request = request;
        try n.requests.put(n.gpa, request, s.id);
        if (upgrade == .websocket) {
            // To `new WebSocket(url, protocols)`: the protocols the guest offers, nothing else.
            s.ws = .{ .key = h.header("sec-websocket-key").?[0..24].* };
            var protocols: std.ArrayList(http.ByteString) = .empty;
            defer protocols.deinit(n.gpa);
            for (h.all()) |x| {
                if (!std.ascii.eqlIgnoreCase(x.name, "sec-websocket-protocol")) continue;
                var it = std.mem.splitScalar(u8, x.value, ',');
                while (it.next()) |p| {
                    const name = std.mem.trim(u8, p, " \t");
                    if (name.len > 0) try protocols.append(n.gpa, .{ .bytes = name });
                }
            }
            try s.event.print(n.gpa, "{{\"t\":\"ws\",\"id\":{d},\"stream\":{d},\"url\":{f},\"protocols\":{f}", .{
                request,
                s.id,
                std.json.fmt(url, .{}),
                std.json.fmt(protocols.items, .{}),
            });
            return;
        }
        var headers: std.ArrayList(struct { []const u8, http.ByteString }) = .empty;
        defer headers.deinit(n.gpa);
        for (h.all()) |x| {
            if (!http.dropRequestHeader(x.name)) try headers.append(n.gpa, .{ x.name, .{ .bytes = x.value } });
        }
        // The event without its closing brace: bodyLength goes at the end once known.
        try s.event.print(n.gpa, "{{\"t\":\"fetch\",\"id\":{d},\"stream\":{d},\"method\":{f},\"url\":{f},\"headers\":{f}", .{
            request,
            s.id,
            std.json.fmt(h.method, .{}),
            std.json.fmt(url, .{}),
            std.json.fmt(headers.items, .{}),
        });
    }

    /// The request is complete: to fetch(), or answered here.
    fn dispatch(n: *Net, s: *Stream) !void {
        if (s.local) |path| {
            n.stats.local += 1;
            const ca = n.ca.?;
            if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/ca.pem") or std.mem.eql(u8, path, "/ca.crt")) {
                return n.answer(s, 200, "application/x-pem-file", n.ca_pem, false);
            } else if (std.mem.eql(u8, path, "/ca.der")) {
                return n.answer(s, 200, "application/pkix-cert", ca.der, false);
            }
            return n.answer(s, 404, "text/plain", "not found: try /ca.pem or /ca.der\n", false);
        }
        switch (s.reject) {
            0 => {},
            400 => {
                n.stats.local += 1;
                const why = if (s.reject_why.len > 0) s.reject_why else "wasm-vm fetch network: bad request target or Host\n";
                return n.answer(s, 400, "text/plain", why, true);
            },
            else => {
                n.stats.local += 1;
                return n.answer(s, 405, "text/plain", "wasm-vm fetch network: fetch() can't send this method\n", false);
            },
        }
        if (s.ws != null) {
            try n.events.appendSlice(n.gpa, s.event.items);
            try n.events.appendSlice(n.gpa, "}\n");
            s.event.clearRetainingCapacity();
            s.phase = .waiting;
            n.stats.websockets += 1;
            return;
        }
        try s.event.print(n.gpa, ",\"bodyLength\":{d}}}\n", .{s.body.items.len});
        try n.events.appendSlice(n.gpa, s.event.items);
        s.event.clearRetainingCapacity();
        s.phase = .waiting;
        n.stats.requests += 1;
    }

    /// A whole response made here; `close` ends the connection after it.
    fn answer(n: *Net, s: *Stream, status: u16, content_type: []const u8, body: []const u8, close: bool) !void {
        if (close) s.close_after = true;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(n.gpa);
        const keep = s.keep_alive and !s.close_after;
        try http.writeSimple(n.gpa, &out, status, content_type, body, http.hasBody(s.methodName(), status), keep);
        try n.send(s, out.items);
        s.body.clearRetainingCapacity();
        try n.finishResponse(s);
    }

    /// After a response: the next request, or the end of the connection.
    fn finishResponse(n: *Net, s: *Stream) !void {
        if (s.request != 0) _ = n.requests.remove(s.request);
        s.request = 0;
        s.response = .none;
        if (s.keep_alive and !s.close_after) {
            s.phase = .head;
            return;
        }
        s.in.clearRetainingCapacity();
        if (s.tls) |*t| try t.close(n.gpa, &s.out);
        n.closeStream(s, .voluntary);
    }

    pub fn requestStream(n: *Net, request: u32) ?*Stream {
        const id = n.requests.get(request) orelse return null;
        const s = n.streams.get(id) orelse return null;
        return if (s.request == request) s else null;
    }

    pub const Head = struct {
        status: u16,
        statusText: []const u8 = "",
        headers: []const [2][]const u8 = &.{},
    };

    /// The head of a fetch() response (JSON: `Head`). False if the request is gone.
    pub fn responseHead(n: *Net, request: u32, json: []const u8) !bool {
        const s = n.requestStream(request) orelse return false;
        if (s.phase != .waiting) return false;
        const parsed = std.json.parseFromSlice(Head, n.gpa, json, .{ .ignore_unknown_fields = true }) catch {
            try n.responseFail(request, "bad response head from the page");
            return false;
        };
        defer parsed.deinit();
        const h = parsed.value;
        s.body.clearAndFree(n.gpa);
        const with_body = http.hasBody(s.methodName(), h.status);
        s.response = if (!with_body) .none else if (s.minor == 1) .chunked else .until_close;
        // HTTP/1.0: the body ends with the connection.
        if (s.response == .until_close) s.close_after = true;
        var headers: std.ArrayList(http.Header) = .empty;
        defer headers.deinit(n.gpa);
        for (h.headers) |x| try headers.append(n.gpa, .{ .name = x[0], .value = x[1] });
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(n.gpa);
        const keep = s.keep_alive and !s.close_after;
        try http.writeHead(n.gpa, &out, h.status, h.statusText, headers.items, if (s.response == .chunked) .chunked else .none, keep);
        try n.send(s, out.items);
        s.phase = .streaming;
        try n.settle(s);
        return true;
    }

    /// A piece of the response's body. Returns the bytes on the stream the engine hasn't taken
    /// yet (the host waits for credit above a limit), or null if the request is gone.
    pub fn responseBody(n: *Net, request: u32, bytes: []const u8) !?u64 {
        const s = n.requestStream(request) orelse return null;
        if (s.phase != .streaming) return null;
        switch (s.response) {
            .none => {},
            .until_close => try n.send(s, bytes),
            .chunked => if (bytes.len > 0) {
                var head: [20]u8 = undefined;
                try n.send(s, std.fmt.bufPrint(&head, "{x}\r\n", .{bytes.len}) catch unreachable);
                try n.send(s, bytes);
                try n.send(s, "\r\n");
            },
        }
        try n.flush(s);
        return s.sent - s.acked;
    }

    /// The response is complete.
    pub fn responseEnd(n: *Net, request: u32) !void {
        const s = n.requestStream(request) orelse return;
        if (s.phase != .streaming) return;
        if (s.response == .chunked) try n.send(s, "0\r\n\r\n");
        try n.finishResponse(s);
        // The next request may be in already.
        try n.pump(s);
        try n.settle(s);
    }

    /// fetch() failed: a 502 with `message` if nothing was sent yet, else the connection is cut.
    pub fn responseFail(n: *Net, request: u32, message: []const u8) !void {
        const s = n.requestStream(request) orelse return;
        n.stats.failed += 1;
        n.setError("{s}", .{message});
        if (s.phase == .waiting) {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(n.gpa);
            try body.print(n.gpa, "wasm-vm fetch network: {s}\n", .{message});
            // A WebSocket that didn't open: the guest's client won't send another request.
            const ws = s.ws != null;
            s.ws = null;
            try n.answer(s, 502, "text/plain; charset=utf-8", body.items, ws);
            try n.pump(s);
            return n.settle(s);
        }
        s.request = 0;
        _ = n.requests.remove(request);
        n.closeStream(s, .network_error);
        try n.settle(s);
    }

    /// The WebSocket of a request opened with `protocol` (empty: none): the 101 goes out and
    /// the guest's frames flow. False if the request is gone.
    pub fn wsOpen(n: *Net, request: u32, protocol: []const u8) !bool {
        const s = n.requestStream(request) orelse return false;
        if (s.phase != .waiting) return false;
        const ws = &(s.ws orelse return false);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(n.gpa);
        try out.print(n.gpa, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n", .{&wsf.acceptKey(&ws.key)});
        if (protocol.len > 0 and http.isTokenText(protocol)) try out.print(n.gpa, "Sec-WebSocket-Protocol: {s}\r\n", .{protocol});
        try out.appendSlice(n.gpa, "\r\n");
        try n.send(s, out.items);
        s.phase = .websocket;
        s.body.clearRetainingCapacity();
        // Frames the guest sent before the 101.
        try n.wsPump(s);
        try n.settle(s);
        return true;
    }

    /// A message from the browser's WebSocket for the guest (opcode text or binary). Returns the
    /// bytes on the stream the engine hasn't taken yet, or null if the WebSocket is gone.
    pub fn wsMessage(n: *Net, request: u32, opcode: wsf.Opcode, bytes: []const u8) !?u64 {
        const s = n.requestStream(request) orelse return null;
        if (s.phase != .websocket) return null;
        if (!s.ws.?.close_sent) {
            n.stats.ws_down += 1;
            try n.wsSend(s, opcode, bytes);
        }
        try n.settle(s);
        return s.sent - s.acked;
    }

    /// The browser's WebSocket closed with `code` and `reason` (1006: without a close frame).
    pub fn wsClosed(n: *Net, request: u32, code: u16, reason: []const u8) !void {
        const s = n.requestStream(request) orelse return;
        if (s.phase != .websocket) return;
        const ws = &s.ws.?;
        // The browser's end is gone: nothing to cancel, and nothing waits to be sent.
        _ = n.requests.remove(request);
        s.request = 0;
        try n.wsResume(s);
        if (code == @intFromEnum(wsf.CloseCode.abnormal) and !ws.close_received) {
            // The server's connection broke: so does the guest's.
            n.closeStream(s, .network_error);
            return n.settle(s);
        }
        if (!ws.close_sent) {
            var buf: [wsf.max_control_len]u8 = undefined;
            const c: wsf.CloseCode = @enumFromInt(code);
            const reason_ok = std.unicode.utf8ValidateSlice(reason);
            const payload = if (c.isValid()) wsf.encodeClose(c, if (reason_ok) reason else "", &buf) else "";
            try n.wsSend(s, .close, payload);
            ws.close_sent = true;
        }
        // The guest closed first: that was the browser's answer, and the connection ends. Else
        // the guest answers the close frame first.
        if (ws.close_received) try n.wsEnd(s);
        try n.settle(s);
    }

    /// The browser's WebSocket of a request has more than enough of the guest's messages to send
    /// (`paused`), or not any more: then the DATA packets held meanwhile count as drained, and the
    /// engine gets its window.
    pub fn wsPause(n: *Net, request: u32, paused: bool) !void {
        const s = n.requestStream(request) orelse return;
        if (s.phase != .websocket) return;
        if (paused) {
            s.paused = true;
        } else {
            try n.wsResume(s);
        }
    }

    fn wsResume(n: *Net, s: *Stream) !void {
        s.paused = false;
        var due = false;
        while (s.held > 0) : (s.held -= 1) {
            if (s.window.drain() != null) due = true;
        }
        // A window from now (what was due while draining would be smaller).
        if (due and s.close_now == null) try n.packet(.{ .stream_id = s.id, .payload = .{ .@"continue" = s.window.grant() } });
    }

    /// A frame for the guest (unmasked: we're the server).
    fn wsSend(n: *Net, s: *Stream, opcode: wsf.Opcode, payload: []const u8) !void {
        var head: [wsf.max_header_len]u8 = undefined;
        try n.send(s, (wsf.Header{ .opcode = opcode, .len = payload.len }).encode(&head));
        try n.send(s, payload);
    }

    /// A message from the guest for the browser's WebSocket.
    fn wsQueue(n: *Net, s: *const Stream, opcode: wsf.Opcode, payload: []const u8) !void {
        try n.ws_out.ensureUnusedCapacity(n.gpa, 9 + payload.len);
        var head: [9]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], s.request, .little);
        head[4] = @intFromEnum(opcode);
        std.mem.writeInt(u32, head[5..9], @intCast(payload.len), .little);
        n.ws_out.appendSliceAssumeCapacity(&head);
        n.ws_out.appendSliceAssumeCapacity(payload);
    }

    /// The end of a WebSocket's connection (after the close frames, or a protocol error).
    fn wsEnd(n: *Net, s: *Stream) !void {
        if (s.request != 0) n.cancel(s.request);
        s.request = 0;
        s.in.clearRetainingCapacity();
        if (s.tls) |*t| try t.close(n.gpa, &s.out);
        n.closeStream(s, .voluntary);
    }

    /// The guest broke the protocol: a close frame with `code`, and the connection ends (the
    /// browser's WebSocket is closed with the cancel event).
    fn wsFail(n: *Net, s: *Stream, code: wsf.CloseCode, why: []const u8) !void {
        n.setError("WebSocket from the guest to {s}: {s}", .{ s.host, why });
        if (!s.ws.?.close_sent) {
            var buf: [wsf.max_control_len]u8 = undefined;
            try n.wsSend(s, .close, wsf.encodeClose(code, why, &buf));
            s.ws.?.close_sent = true;
        }
        try n.wsEnd(s);
    }

    /// The guest's frames, as far as they're complete: messages go to `ws_out`, pings are
    /// answered here, and a close frame goes to the browser's WebSocket.
    fn wsPump(n: *Net, s: *Stream) !void {
        var at: usize = 0;
        defer if (s.phase == .websocket) {
            const rest = s.in.items.len - at;
            std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[at..]);
            s.in.shrinkRetainingCapacity(rest);
        };
        while (s.phase == .websocket and s.close_now == null) {
            const ws = &s.ws.?;
            const bytes = s.in.items[at..];
            const h, const head_len = (wsf.decodeHeader(bytes) catch |err| return n.wsFail(s, .protocol_error, @errorName(err))) orelse return;
            const key = h.mask orelse return n.wsFail(s, .protocol_error, "an unmasked frame");
            if (h.len > max_ws_message) return n.wsFail(s, .message_too_big, "the message is too big");
            if (bytes.len - head_len < h.len) return;
            const payload = bytes[head_len..][0..@intCast(h.len)];
            at += head_len + payload.len;
            unmask(key, payload);
            if (ws.close_received) continue;
            switch (h.opcode) {
                .ping => if (!ws.close_sent) try n.wsSend(s, .pong, payload),
                .pong => {},
                .close => {
                    _ = wsf.decodeClose(payload) catch return n.wsFail(s, .protocol_error, "a bad close frame");
                    ws.close_received = true;
                    // Our close frame was first (the browser's WebSocket closed): done.
                    if (ws.close_sent) return n.wsEnd(s);
                    try n.wsQueue(s, .close, payload);
                },
                else => {
                    const f = ws.assembler.frame(h) catch |err| switch (err) {
                        error.MessageTooBig => return n.wsFail(s, .message_too_big, "the message is too big"),
                        else => return n.wsFail(s, .protocol_error, @errorName(err)),
                    };
                    // After our close frame, data is dropped.
                    if (ws.close_sent) continue;
                    const d = f.data;
                    const whole = d.last and d.offset == 0;
                    if (!whole) try s.body.appendSlice(n.gpa, payload);
                    if (!d.last) continue;
                    const message = if (whole) payload else s.body.items;
                    if (d.opcode == .text and !std.unicode.utf8ValidateSlice(message)) {
                        return n.wsFail(s, .invalid_payload, "a text message that isn't UTF-8");
                    }
                    n.stats.ws_up += 1;
                    try n.wsQueue(s, d.opcode, message);
                    s.body.clearRetainingCapacity();
                },
            }
        }
    }

    /// The engine took `bytes` more of the stream's DATA.
    pub fn credit(n: *Net, stream: u32, bytes: u64) void {
        const s = n.streams.get(stream) orelse return;
        s.acked = @min(s.acked + bytes, s.sent);
    }

    /// The bytes the engine hasn't taken yet on the request's stream (null: it is gone).
    pub fn inflight(n: *Net, request: u32) ?u64 {
        const s = n.requestStream(request) orelse return null;
        return s.sent - s.acked;
    }

    pub fn statsJson(n: *Net, out: *std.ArrayList(u8)) !void {
        var st = n.stats;
        st.last_error = n.last_error.items;
        try out.print(n.gpa, "{f}", .{std.json.fmt(st, .{})});
    }
};

/// Unmasks (or masks) a WebSocket payload: XOR with the 4-byte key, 16 bytes at a time.
pub fn unmask(key: [4]u8, data: []u8) void {
    const V = @Vector(16, u8);
    var wide: [16]u8 = undefined;
    for (&wide, 0..) |*b, i| b.* = key[i & 3];
    const k: V = wide;
    var i: usize = 0;
    while (i + 16 <= data.len) : (i += 16) data[i..][0..16].* = @as(V, data[i..][0..16].*) ^ k;
    for (data[i..], i..) |*b, j| b.* ^= key[j & 3];
}

// The wasm interface (web/fetchnet.js). One `Net`; byte arguments go through `scratch`, results
// come back through `result`, and `out`/`events` collect until `drained`.

const is_wasm = builtin.cpu.arch.isWasm();
const gpa_wasm = if (is_wasm) std.heap.wasm_allocator else std.heap.page_allocator;
var net: Net = undefined;
var scratch: std.ArrayList(u8) = .empty;
var result: std.ArrayList(u8) = .empty;

const Status = enum(i32) { ok = 0, failed = -1, gone = -2 };

fn ok(r: anyerror!void) i32 {
    r catch return @intFromEnum(Status.failed);
    return @intFromEnum(Status.ok);
}

/// Room for `len` argument bytes; returns where to write them.
fn scratchPtr(len: u32) callconv(.c) ?[*]u8 {
    scratch.resize(gpa_wasm, len) catch return null;
    return scratch.items.ptr;
}

/// Starts over with 32 bytes of seed (in scratch) and the HTTP ports (u16 little-endian, after
/// the seed).
fn netInit(len: u32) callconv(.c) i32 {
    if (len < 32 or (len - 32) % 2 != 0) return @intFromEnum(Status.failed);
    net = .init(gpa_wasm, scratch.items[0..32].*);
    const n_ports = (len - 32) / 2;
    if (n_ports > 0) {
        const ports = gpa_wasm.alloc(u16, n_ports) catch return @intFromEnum(Status.failed);
        for (ports, 0..) |*p, i| p.* = std.mem.readInt(u16, scratch.items[32 + 2 * i ..][0..2], .little);
        net.ports = ports;
    }
    return 0;
}

fn caGenerate() callconv(.c) i32 {
    return ok(net.generateCa());
}

fn caLoad(len: u32) callconv(.c) i32 {
    return ok(net.loadCa(scratch.items[0..len]));
}

/// The CA's saved form (into `result`).
fn caSaved() callconv(.c) i32 {
    const c = net.ca orelse return @intFromEnum(Status.failed);
    const saved = c.save(gpa_wasm) catch return @intFromEnum(Status.failed);
    defer gpa_wasm.free(saved);
    result.clearRetainingCapacity();
    return ok(result.appendSlice(gpa_wasm, saved));
}

/// The CA's certificate as PEM (into `result`).
fn caPem() callconv(.c) i32 {
    result.clearRetainingCapacity();
    return ok(result.appendSlice(gpa_wasm, net.ca_pem));
}

fn netOpen() callconv(.c) i32 {
    return ok(net.open());
}

fn netInput(len: u32) callconv(.c) i32 {
    return ok(net.input(scratch.items[0..len]));
}

fn responseHead(request: u32, len: u32) callconv(.c) i32 {
    const r = net.responseHead(request, scratch.items[0..len]) catch return @intFromEnum(Status.failed);
    return if (r) 0 else @intFromEnum(Status.gone);
}

/// Returns the bytes in flight on the stream (capped), or `gone`.
fn responseBody(request: u32, len: u32) callconv(.c) i32 {
    const r = net.responseBody(request, scratch.items[0..len]) catch return @intFromEnum(Status.failed);
    return if (r) |v| @intCast(@min(v, std.math.maxInt(i32))) else @intFromEnum(Status.gone);
}

fn responseEnd(request: u32) callconv(.c) i32 {
    return ok(net.responseEnd(request));
}

fn responseFail(request: u32, len: u32) callconv(.c) i32 {
    return ok(net.responseFail(request, scratch.items[0..len]));
}

/// The body of a request (from its fetch event), into `result`.
fn requestBody(request: u32) callconv(.c) i32 {
    const s = net.requestStream(request) orelse return @intFromEnum(Status.gone);
    result.clearRetainingCapacity();
    return ok(result.appendSlice(gpa_wasm, s.body.items));
}

fn wsOpen(request: u32, len: u32) callconv(.c) i32 {
    const r = net.wsOpen(request, scratch.items[0..len]) catch return @intFromEnum(Status.failed);
    return if (r) 0 else @intFromEnum(Status.gone);
}

/// A message for the guest (`binary` or text, in scratch): returns the bytes in flight on the
/// stream (capped), or `gone`.
fn wsMessage(request: u32, binary: u32, len: u32) callconv(.c) i32 {
    const r = net.wsMessage(request, if (binary != 0) .binary else .text, scratch.items[0..len]) catch return @intFromEnum(Status.failed);
    return if (r) |v| @intCast(@min(v, std.math.maxInt(i32))) else @intFromEnum(Status.gone);
}

fn wsClosed(request: u32, code: u32, len: u32) callconv(.c) i32 {
    return ok(net.wsClosed(request, @truncate(code), scratch.items[0..len]));
}

fn wsPause(request: u32, paused: u32) callconv(.c) i32 {
    return ok(net.wsPause(request, paused != 0));
}

fn wsOutPtr() callconv(.c) [*]u8 {
    return net.ws_out.items.ptr;
}

fn wsOutLen() callconv(.c) u32 {
    return @intCast(net.ws_out.items.len);
}

fn credit(stream: u32, bytes: u32) callconv(.c) void {
    net.credit(stream, bytes);
}

fn inflight(request: u32) callconv(.c) i32 {
    const v = net.inflight(request) orelse return @intFromEnum(Status.gone);
    return @intCast(@min(v, std.math.maxInt(i32)));
}

fn statsJson() callconv(.c) i32 {
    result.clearRetainingCapacity();
    return ok(net.statsJson(&result));
}

fn resultPtr() callconv(.c) [*]u8 {
    return result.items.ptr;
}

fn resultLen() callconv(.c) u32 {
    return @intCast(result.items.len);
}

fn outPtr() callconv(.c) [*]u8 {
    return net.out.items.ptr;
}

fn outLen() callconv(.c) u32 {
    return @intCast(net.out.items.len);
}

fn eventsPtr() callconv(.c) [*]u8 {
    return net.events.items.ptr;
}

fn eventsLen() callconv(.c) u32 {
    return @intCast(net.events.items.len);
}

/// JS has taken `out` and `events`.
fn drained() callconv(.c) void {
    net.out.clearRetainingCapacity();
    net.events.clearRetainingCapacity();
    net.ws_out.clearRetainingCapacity();
    // Don't hold on to a large burst's memory.
    if (net.out.capacity > 4 << 20) net.out.clearAndFree(gpa_wasm);
    if (net.ws_out.capacity > 4 << 20) net.ws_out.clearAndFree(gpa_wasm);
}

comptime {
    if (is_wasm) {
        @export(&scratchPtr, .{ .name = "scratch" });
        @export(&netInit, .{ .name = "init" });
        @export(&caGenerate, .{ .name = "ca_generate" });
        @export(&caLoad, .{ .name = "ca_load" });
        @export(&caSaved, .{ .name = "ca_saved" });
        @export(&caPem, .{ .name = "ca_pem" });
        @export(&netOpen, .{ .name = "open" });
        @export(&netInput, .{ .name = "input" });
        @export(&responseHead, .{ .name = "response_head" });
        @export(&responseBody, .{ .name = "response_body" });
        @export(&responseEnd, .{ .name = "response_end" });
        @export(&responseFail, .{ .name = "response_fail" });
        @export(&requestBody, .{ .name = "request_body" });
        @export(&wsOpen, .{ .name = "ws_open" });
        @export(&wsMessage, .{ .name = "ws_message" });
        @export(&wsClosed, .{ .name = "ws_closed" });
        @export(&wsPause, .{ .name = "ws_pause" });
        @export(&wsOutPtr, .{ .name = "ws_ptr" });
        @export(&wsOutLen, .{ .name = "ws_len" });
        @export(&credit, .{ .name = "credit" });
        @export(&inflight, .{ .name = "inflight" });
        @export(&statsJson, .{ .name = "stats" });
        @export(&resultPtr, .{ .name = "result_ptr" });
        @export(&resultLen, .{ .name = "result_len" });
        @export(&outPtr, .{ .name = "out_ptr" });
        @export(&outLen, .{ .name = "out_len" });
        @export(&eventsPtr, .{ .name = "events_ptr" });
        @export(&eventsLen, .{ .name = "events_len" });
        @export(&drained, .{ .name = "drained" });
    }
}

test {
    _ = dns;
    _ = http;
    _ = tls;
    _ = x509;
    _ = @import("root_test.zig");
}
