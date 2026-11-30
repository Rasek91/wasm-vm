//! The Wisp server behind `wasm-vm wisp`: WebSocket connections that each carry many TCP and UDP
//! streams to the internet.
//!
//! One connection:
//! 1. HTTP: `GET /healthz` answers 200; anything but a WebSocket upgrade on the configured path
//!    is refused (404/426/400), then the Origin allowlist (403) and the token (401) are checked
//!    before upgrading. Nothing is allocated for a connection before that.
//! 2. Wisp v2 when the client sent `Sec-WebSocket-Protocol` (INFO handshake: UDP and stream
//!    confirmation extensions), else v1; then the CONTINUE on stream 0 with the per-stream window.
//! 3. A reader task decodes packets. CONNECT starts a stream task: the egress policy, DNS,
//!    connect (with a timeout), then an uplink (client → destination, from the stream's buffer)
//!    and a downlink (destination → client) until either side closes.
//!
//! Memory stays bounded: each TCP stream buffers at most one CONTINUE window of packets (see
//! `wisp.ServerWindow`), all streams of a connection together at most `Config.session_buffer`
//! bytes (the reader stops reading the WebSocket until the uplinks catch up), and a slow client
//! blocks the downlinks on the WebSocket's send, which in turn stops reading from the
//! destinations (TCP backpressure), instead of buffering.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const websocket = @import("websocket");
const ws = websocket.server;
const wisp = @import("frame.zig");
const Policy = @import("policy.zig").Policy;
const log = std.log.scoped(.wisp);

pub const Config = struct {
    policy: Policy = .{},
    /// The shared secret clients must present; null accepts everyone (local development only).
    token: ?[]const u8,
    /// The WebSocket endpoint; Wisp clients expect a trailing slash.
    path: []const u8 = "/",
    /// Allowed `Origin` values; empty allows any. Requests without an Origin (non-browser
    /// clients) are allowed either way.
    origins: []const []const u8 = &.{},
    max_connections: u32 = 256,
    /// Streams open at once per connection.
    max_streams: u32 = 128,
    /// Bytes per second per connection and direction; 0 is unlimited.
    rate: u64 = 0,
    udp: bool = true,
    /// The per-stream CONTINUE window, in packets.
    window: u32 = 128,
    /// The largest WebSocket message (one Wisp packet) a client may send.
    max_message: u32 = 1 << 20,
    /// Bytes buffered towards destinations across a connection's streams.
    session_buffer: usize = 16 << 20,
    handshake_timeout: Io.Duration = .fromSeconds(10),
    connect_timeout: Io.Duration = .fromSeconds(10),
    /// A UDP stream with no datagrams either way for this long is closed (0x47).
    udp_idle_timeout: Io.Duration = .fromSeconds(120),
    ping_interval: Io.Duration = .fromSeconds(30),
    /// A connection that sends nothing (not even pongs) for this long is dropped.
    idle_timeout: Io.Duration = .fromSeconds(90),
};

/// The thread stack size `wasm-vm wisp` runs the server with. Every stream holds two pool threads and
/// the pool never shrinks, so this keeps idle memory small: below 2 MiB, transparent huge pages
/// cannot back the stacks. The deepest path (connection handling, DNS) uses well under 256 KiB.
pub const stack_size = 1 << 20;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    connections: std.atomic.Value(u32) = .init(0),
    next_id: std.atomic.Value(u64) = .init(1),

    pub fn init(gpa: std.mem.Allocator, io: Io, config: Config) Server {
        return .{ .gpa = gpa, .io = io, .config = config };
    }

    /// Accepts connections until canceled. Each connection runs in a task of its own.
    pub fn serve(s: *Server, listener: *net.Server) Io.Cancelable!void {
        const io = s.io;
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall => continue,
                else => {
                    log.err("accept: {t}", .{err});
                    try io.sleep(.fromMilliseconds(100), .awake);
                    continue;
                },
            };
            group.concurrent(io, handleConnection, .{ s, stream }) catch {
                log.err("{f}: no thread for the connection", .{stream.socket.address});
                stream.close(io);
            };
        }
    }

    fn handleConnection(s: *Server, stream: net.Stream) Io.Cancelable!void {
        const io = s.io;
        defer stream.close(io);
        const peer = stream.socket.address;
        const id = s.next_id.fetchAdd(1, .monotonic);
        const full = s.connections.fetchAdd(1, .monotonic) >= s.config.max_connections;
        defer _ = s.connections.fetchSub(1, .monotonic);

        // On the heap, like every buffer here: thread stacks stay small, and the threads (which
        // the Io pool keeps) don't each hold on to the high-water mark of their stack.
        const recv_len = 16 << 10;
        const send_len = 64 << 10;
        const buffers = s.gpa.alloc(u8, recv_len + send_len) catch return;
        defer s.gpa.free(buffers);
        var reader = stream.reader(io, buffers[0..recv_len]);
        var writer = stream.writer(io, buffers[recv_len..]);
        if (full) {
            log.warn("conn {d} {f}: refused, {d} connections open", .{ id, peer, s.config.max_connections });
            writer.interface.writeAll("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            writer.interface.flush() catch {};
            return;
        }

        var watchdog: Watchdog = .{
            .stream = stream,
            .deadline = .init(now(io) + nanoseconds(s.config.handshake_timeout)),
            .ping_interval = nanoseconds(s.config.ping_interval),
            .idle_timeout = nanoseconds(s.config.idle_timeout),
        };
        var watch = io.concurrent(Watchdog.run, .{ &watchdog, io }) catch {
            log.err("conn {d} {f}: no thread for the watchdog", .{ id, peer });
            return;
        };
        defer watch.cancel(io) catch {};

        var http_server: http.Server = .init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch return;
        const accepted = (s.accept(&request, id, peer) catch return) orelse return;

        const message_buffer = s.gpa.alloc(u8, s.config.max_message) catch {
            log.err("conn {d} {f}: out of memory", .{ id, peer });
            return;
        };
        defer s.gpa.free(message_buffer);
        var session: Session = .{
            .server = s,
            .io = io,
            .gpa = s.gpa,
            .id = id,
            .peer = peer,
            .ws = .init(io, &reader.interface, &writer.interface, message_buffer),
            .udp = s.config.udp,
            .up_limit = .init(s.config.rate, now(io)),
            .down_limit = .init(s.config.rate, now(io)),
            .started = now(io),
        };
        watchdog.ws.store(&session.ws, .release);
        session.run(accepted.v2, &watchdog);
        // Unblocks writers stuck on a client that went away, then the session's streams end.
        shutdownSocket(io, stream);
        session.teardown();
    }

    const Accepted = struct { v2: bool };

    /// Checks the request and either answers it with an error (null) or upgrades it.
    fn accept(s: *Server, request: *http.Server.Request, id: u64, peer: net.IpAddress) !?Accepted {
        const target = request.head.target;
        const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
        if (request.head.method == .GET and std.mem.eql(u8, path, "/healthz")) {
            try request.respond("ok\n", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} });
            return null;
        }
        if (!std.mem.eql(u8, path, s.config.path)) return s.refuse(request, id, peer, .not_found, "unknown path", null);
        const upgrade = ws.Upgrade.parse(request) catch |err| {
            const version: ?http.Header = if (err == error.UnsupportedVersion) .{ .name = "sec-websocket-version", .value = "13" } else null;
            return s.refuse(request, id, peer, ws.status(err), @errorName(err), version);
        };
        if (!s.originAllowed(upgrade.origin)) return s.refuse(request, id, peer, .forbidden, "origin not allowed", null);
        if (!s.authorized(&upgrade)) return s.refuse(request, id, peer, .unauthorized, "missing or wrong token", null);

        // Echo a subprotocol the client offered (browsers require it), never the token one.
        var protocol: ?[]const u8 = null;
        var it = upgrade.protocolIterator();
        while (it.next()) |p| {
            if (std.mem.startsWith(u8, p, token_protocol_prefix)) continue;
            if (std.mem.eql(u8, p, "wisp-v2")) {
                protocol = p;
                break;
            }
            if (protocol == null) protocol = p;
        }
        const v2 = upgrade.protocols != null;
        const out = request.server.out;
        try ws.writeAccept(out, upgrade.key, protocol);
        try out.flush();
        return .{ .v2 = v2 };
    }

    fn refuse(
        s: *Server,
        request: *http.Server.Request,
        id: u64,
        peer: net.IpAddress,
        status: http.Status,
        why: []const u8,
        extra: ?http.Header,
    ) !?Accepted {
        _ = s;
        log.info("conn {d} {f}: {d} {s}", .{ id, peer, @intFromEnum(status), why });
        var text_buffer: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buffer, "{d} {s}\n", .{ @intFromEnum(status), status.phrase() orelse "" }) catch unreachable;
        var headers: [2]http.Header = .{ .{ .name = "content-type", .value = "text/plain" }, undefined };
        var n: usize = 1;
        if (extra) |h| {
            headers[1] = h;
            n = 2;
        }
        try request.respond(text, .{ .status = status, .keep_alive = false, .extra_headers = headers[0..n] });
        return null;
    }

    fn originAllowed(s: *const Server, origin: ?[]const u8) bool {
        if (s.config.origins.len == 0) return true;
        const o = origin orelse return true;
        for (s.config.origins) |allowed| if (std.ascii.eqlIgnoreCase(o, allowed)) return true;
        return false;
    }

    /// The token may come as `?token=`, `Authorization: Bearer`, or a `wisp-token.<token>`
    /// subprotocol (browsers can't set headers on a WebSocket, but can offer subprotocols).
    fn authorized(s: *const Server, upgrade: *const ws.Upgrade) bool {
        const token = s.config.token orelse return true;
        var ok = false;
        if (upgrade.queryParam("token")) |raw| {
            var buffer: [256]u8 = undefined;
            if (raw.len <= buffer.len) {
                @memcpy(buffer[0..raw.len], raw);
                ok = ok or tokenEql(token, std.Uri.percentDecodeInPlace(buffer[0..raw.len]));
            }
        }
        if (upgrade.authorization) |value| {
            const bearer = "Bearer ";
            if (value.len > bearer.len and std.ascii.eqlIgnoreCase(value[0..bearer.len], bearer))
                ok = ok or tokenEql(token, std.mem.trim(u8, value[bearer.len..], " "));
        }
        var it = upgrade.protocolIterator();
        while (it.next()) |p| {
            if (std.mem.startsWith(u8, p, token_protocol_prefix)) ok = ok or tokenEql(token, p[token_protocol_prefix.len..]);
        }
        return ok;
    }
};

pub const token_protocol_prefix = "wisp-token.";

/// Compares tokens in constant time (for any lengths) by comparing their SHA-256 digests.
pub fn tokenEql(expected: []const u8, given: []const u8) bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var a: [Sha256.digest_length]u8 = undefined;
    var b: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(expected, &a, .{});
    Sha256.hash(given, &b, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, a, b);
}

/// Per connection: drops it if the handshake takes too long or the client goes silent, and pings
/// it so idle connections survive proxies.
const Watchdog = struct {
    stream: net.Stream,
    /// The handshake must finish by then (awake ns); 0 once it did.
    deadline: std.atomic.Value(i64),
    ws: std.atomic.Value(?*ws.Conn) = .init(null),
    ping_interval: i64,
    idle_timeout: i64,

    fn run(w: *Watchdog, io: Io) Io.Cancelable!void {
        var last_ping = now(io);
        while (true) {
            try io.sleep(.fromMilliseconds(500), .awake);
            const t = now(io);
            const deadline = w.deadline.load(.monotonic);
            if (deadline != 0 and t > deadline) {
                log.debug("{f}: handshake timed out", .{w.stream.socket.address});
                return w.drop(io);
            }
            const conn = w.ws.load(.acquire) orelse continue;
            if (conn.idle() > w.idle_timeout) {
                log.info("{f}: no frames for {d}s, dropping", .{ w.stream.socket.address, @divTrunc(w.idle_timeout, std.time.ns_per_s) });
                return w.drop(io);
            }
            if (t - last_ping >= w.ping_interval) {
                last_ping = t;
                if (!conn.ping()) return;
            }
        }
    }

    /// Shuts the socket down: blocked reads and writes on it fail and the connection ends.
    fn drop(w: *Watchdog, io: Io) void {
        shutdownSocket(io, w.stream);
    }
};

/// A token bucket: `rate` bytes per second, bursts of up to one second's worth.
pub const Limiter = struct {
    rate: u64,
    mutex: Io.Mutex = .init,
    tokens: i64,
    last: i64,

    pub fn init(rate: u64, t: i64) Limiter {
        return .{ .rate = rate, .tokens = @intCast(@min(rate, std.math.maxInt(i32))), .last = t };
    }

    /// Takes `n` bytes' worth at time `t` (ns) and returns how long to wait before sending them.
    pub fn reserve(l: *Limiter, t: i64, n: usize) i64 {
        if (l.rate == 0) return 0;
        const rate: i64 = @intCast(@min(l.rate, std.math.maxInt(i32)));
        const refill = @divTrunc(@as(i128, t - l.last) * rate, std.time.ns_per_s);
        l.last = t;
        l.tokens = @intCast(@min(rate, l.tokens + refill));
        l.tokens -= @intCast(n);
        if (l.tokens >= 0) return 0;
        return @divTrunc(-l.tokens * std.time.ns_per_s, rate);
    }

    pub fn take(l: *Limiter, io: Io, n: usize) Io.Cancelable!void {
        if (l.rate == 0) return;
        l.mutex.lockUncancelable(io);
        const wait = l.reserve(now(io), n);
        l.mutex.unlock(io);
        if (wait > 0) try io.sleep(.fromNanoseconds(wait), .awake);
    }
};

const Session = struct {
    server: *Server,
    io: Io,
    gpa: std.mem.Allocator,
    id: u64,
    peer: net.IpAddress,
    ws: ws.Conn,
    /// Whether clients may open UDP streams (v2: if both sides announced the extension).
    udp: bool,
    /// v2 stream confirmation: a CONTINUE once a TCP stream's socket is connected.
    confirm: bool = false,
    /// Guards the stream table, the streams' buffers and states, and `buffered`.
    mutex: Io.Mutex = .init,
    streams: std.AutoHashMapUnmanaged(u32, *Stream) = .empty,
    /// Stream tasks alive (some may have left the table already).
    live: u32 = 0,
    /// Bytes waiting in the streams' buffers.
    buffered: usize = 0,
    /// Signaled whenever `buffered` shrinks.
    drained: Io.Condition = .init,
    group: Io.Group = .init,
    up_limit: Limiter,
    down_limit: Limiter,
    up_bytes: std.atomic.Value(u64) = .init(0),
    down_bytes: std.atomic.Value(u64) = .init(0),
    opened: std.atomic.Value(u32) = .init(0),
    started: i64,

    fn config(s: *const Session) *const Config {
        return &s.server.config;
    }

    fn run(s: *Session, v2: bool, watchdog: *Watchdog) void {
        log.info("conn {d} {f}: open, wisp v{d}", .{ s.id, s.peer, @as(u8, if (v2) 2 else 1) });
        if (v2 and !s.handshake()) return;
        s.sendPacket(.{ .stream_id = 0, .payload = .{ .@"continue" = s.config().window } }) catch return;
        watchdog.deadline.store(0, .monotonic);
        while (true) {
            const message = (s.ws.readMessage() catch return) orelse return;
            if (message.opcode != .binary) return s.ws.close(.unsupported_data, "binary messages only");
            s.handlePacket(message.data);
        }
    }

    /// The v2 handshake: INFO both ways. Returns false if the connection should end.
    fn handshake(s: *Session) bool {
        var extensions: [16]u8 = undefined;
        var n: usize = 0;
        if (s.udp) n = wisp.putExtension(&extensions, n, .udp, "") catch unreachable;
        n = wisp.putExtension(&extensions, n, .stream_confirmation, "") catch unreachable;
        s.sendPacket(.{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = extensions[0..n] } } }) catch return false;

        const message = (s.ws.readMessage() catch return false) orelse return false;
        const packet = wisp.decode(message.data) catch {
            s.ws.close(.protocol_error, "expected INFO");
            return false;
        };
        switch (packet.payload) {
            .info => |info| {
                var client_udp = false;
                var it: wisp.ExtensionIterator = .{ .bytes = info.extensions };
                while (it.next() catch {
                    s.ws.close(.protocol_error, "bad INFO");
                    return false;
                }) |ext| switch (ext.id) {
                    .udp => client_udp = true,
                    .stream_confirmation => s.confirm = true,
                    else => {},
                };
                s.udp = s.udp and client_udp;
                return true;
            },
            .close => |reason| {
                log.info("conn {d}: client refused the handshake ({s})", .{ s.id, reasonName(reason) });
                return false;
            },
            else => {
                s.ws.close(.protocol_error, "expected INFO");
                return false;
            },
        }
    }

    fn handlePacket(s: *Session, bytes: []const u8) void {
        const packet = wisp.decode(bytes) catch |err| return log.debug("conn {d}: bad packet: {t}", .{ s.id, err });
        switch (packet.payload) {
            .connect => |c| s.connect(packet.stream_id, c),
            .data => |d| s.data(packet.stream_id, d),
            .close => |reason| s.clientClose(packet.stream_id, reason),
            // Servers only send CONTINUE; INFO belongs to the handshake.
            .@"continue", .info => {},
        }
    }

    fn connect(s: *Session, id: u32, c: wisp.Connect) void {
        if (id == 0) return;
        const host = std.mem.trim(u8, c.hostname, " ");
        const kind: wisp.StreamType = switch (c.stream_type) {
            .tcp => .tcp,
            .udp => if (s.udp) .udp else return s.refuse(id, c, .invalid_info),
            _ => return s.refuse(id, c, .invalid_info),
        };
        if (c.port == 0 or host.len == 0 or host.len > 255) return s.refuse(id, c, .invalid_info);

        const st = s.gpa.create(Stream) catch return s.refuse(id, c, .throttled);
        const ring = s.gpa.alloc([]u8, 2 * s.config().window) catch {
            s.gpa.destroy(st);
            return s.refuse(id, c, .throttled);
        };
        st.* = .{
            .session = s,
            .id = id,
            .kind = kind,
            .port = c.port,
            .host_buffer = undefined,
            .host_len = @intCast(host.len),
            .window = .init(s.config().window),
            .ring = ring,
            .started = now(s.io),
            .last_active = .init(now(s.io)),
        };
        @memcpy(st.host_buffer[0..host.len], host);

        s.mutex.lockUncancelable(s.io);
        const refusal: ?wisp.CloseReason = if (s.streams.contains(id))
            .invalid_info
        else if (s.live >= s.config().max_streams)
            .throttled
        else if (s.streams.put(s.gpa, id, st)) |_| null else |_| .throttled;
        if (refusal == null) s.live += 1;
        s.mutex.unlock(s.io);
        if (refusal) |reason| {
            st.destroy();
            // A duplicate id belongs to a stream that is still open: leave it alone.
            if (reason == .invalid_info) return log.debug("conn {d}: duplicate stream {d}", .{ s.id, id });
            return s.refuse(id, c, reason);
        }
        s.group.concurrent(s.io, Stream.run, .{st}) catch {
            s.mutex.lockUncancelable(s.io);
            _ = s.streams.remove(id);
            s.live -= 1;
            s.mutex.unlock(s.io);
            st.destroy();
            return s.refuse(id, c, .throttled);
        };
    }

    /// Answers a CONNECT that never became a stream.
    fn refuse(s: *Session, id: u32, c: wisp.Connect, reason: wisp.CloseReason) void {
        log.info("conn {d} stream {d}: refused {s} {s}:{d}: {s}", .{
            s.id, id, streamTypeName(c.stream_type), printable(c.hostname), c.port, reasonName(reason),
        });
        s.sendPacket(.{ .stream_id = id, .payload = .{ .close = reason } }) catch {};
    }

    fn data(s: *Session, id: u32, payload: []const u8) void {
        const io = s.io;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        // The connection-wide budget: wait for the uplinks rather than buffer more.
        while (s.buffered > 0 and s.buffered + payload.len > s.config().session_buffer) {
            s.drained.wait(io, &s.mutex) catch return;
        }
        const st = s.streams.get(id) orelse return;
        if (st.state != .open) return;
        switch (st.kind) {
            .tcp => st.window.receive() catch {
                // The client ignores CONTINUE. Ends the stream after the lock is released.
                st.overrun = true;
                st.cond.broadcast(io);
                return;
            },
            // UDP has no flow control: drop datagrams that don't fit.
            else => if (st.count == st.ring.len or payload.len > max_datagram) return,
        }
        const copy = s.gpa.dupe(u8, payload) catch {
            st.overrun = true;
            st.cond.broadcast(io);
            return;
        };
        st.ring[(st.head + st.count) % st.ring.len] = copy;
        st.count += 1;
        s.buffered += copy.len;
        st.cond.signal(io);
    }

    /// The client closed a stream: the uplink sends what is buffered, then the socket closes.
    /// No CLOSE goes back.
    fn clientClose(s: *Session, id: u32, reason: wisp.CloseReason) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const st = (s.streams.fetchRemove(id) orelse return).value;
        if (st.state != .open) return;
        st.state = .client_closed;
        st.reason = reason;
        st.close_sent = true;
        st.cond.broadcast(s.io);
    }

    /// Sends a packet on the connection (not for stream DATA/CLOSE: see `Stream.send`).
    fn sendPacket(s: *Session, packet: wisp.Packet) ws.Conn.WriteError!void {
        var buffer: [64]u8 = undefined;
        const bytes = packet.encode(&buffer) catch unreachable;
        return s.ws.writeMessage(.binary, &.{bytes});
    }

    /// Ends every stream, waits for their tasks and logs the connection's totals.
    fn teardown(s: *Session) void {
        const io = s.io;
        s.mutex.lockUncancelable(io);
        var it = s.streams.valueIterator();
        while (it.next()) |st| st.*.endLocked(.network_error);
        s.mutex.unlock(io);
        s.group.cancel(io);
        s.streams.deinit(s.gpa);
        log.info("conn {d} {f}: close, {d} streams, up {d} B, down {d} B, {d}s", .{
            s.id,                          s.peer,                                            s.opened.load(.monotonic), s.up_bytes.load(.monotonic),
            s.down_bytes.load(.monotonic), @divTrunc(now(io) - s.started, std.time.ns_per_s),
        });
    }
};

/// The largest UDP payload.
const max_datagram = 65507;

const Remote = union(enum) {
    tcp: net.Stream,
    udp: struct { socket: net.Socket, dest: net.IpAddress },

    fn close(r: Remote, io: Io) void {
        switch (r) {
            .tcp => |stream| stream.close(io),
            .udp => |u| u.socket.close(io),
        }
    }

    /// Wakes the tasks blocked on the socket (TCP; UDP tasks poll).
    fn shutdown(r: Remote, io: Io) void {
        switch (r) {
            .tcp => |stream| shutdownSocket(io, stream),
            .udp => {},
        }
    }
};

const Stream = struct {
    session: *Session,
    id: u32,
    kind: wisp.StreamType,
    port: u16,
    host_buffer: [255]u8,
    host_len: u8,
    started: i64,
    /// Awake ns of the last datagram either way (UDP idle timeout).
    last_active: std.atomic.Value(i64),
    up: u64 = 0,
    down: u64 = 0,
    resolved: ?net.IpAddress = null,

    // Guarded by the session's mutex:
    window: wisp.ServerWindow,
    /// Packets from the client waiting for the destination, `count` of them from `head`.
    ring: [][]u8,
    head: usize = 0,
    count: usize = 0,
    state: enum {
        open,
        /// The client sent CLOSE: flush the buffer, then end.
        client_closed,
        /// Over: drop the buffer, stop both directions.
        ending,
    } = .open,
    reason: wisp.CloseReason = .voluntary,
    /// Set once a CLOSE for the stream was sent or received: nothing more goes to the client.
    close_sent: bool = false,
    /// The client broke flow control, or memory ran out.
    overrun: bool = false,
    /// Set while the socket is open and owned by the stream task.
    remote: ?Remote = null,
    cond: Io.Condition = .init,

    fn host(st: *const Stream) []const u8 {
        return st.host_buffer[0..st.host_len];
    }

    fn destroy(st: *Stream) void {
        const gpa = st.session.gpa;
        gpa.free(st.ring);
        gpa.destroy(st);
    }

    fn lock(st: *Stream) void {
        st.session.mutex.lockUncancelable(st.session.io);
    }

    fn unlock(st: *Stream) void {
        st.session.mutex.unlock(st.session.io);
    }

    fn run(st: *Stream) Io.Cancelable!void {
        const s = st.session;
        const io = s.io;
        defer st.finish();
        _ = s.opened.fetchAdd(1, .monotonic);

        const remote = st.openWithTimeout() catch |err| {
            if (err == error.Canceled) return error.Canceled;
            const reason = openReason(err);
            log.info("conn {d} stream {d}: refused {s} {s}:{d}: {s}", .{ s.id, st.id, streamTypeName(st.kind), st.host(), st.port, reasonName(reason) });
            st.end(reason);
            return;
        };
        st.lock();
        if (st.state != .open) {
            // The client closed the stream while it was connecting.
            st.unlock();
            remote.close(io);
            return;
        }
        st.remote = remote;
        st.unlock();
        log.info("conn {d} stream {d}: open {s} {s}:{d} via {f}", .{ s.id, st.id, streamTypeName(st.kind), st.host(), st.port, st.resolved.? });

        if (remote == .tcp and s.confirm) {
            st.lock();
            const grant = st.window.grant();
            st.unlock();
            st.send(.@"continue", &std.mem.toBytes(std.mem.nativeToLittle(u32, grant))) catch {};
        }
        var downlink = io.concurrent(downlinkLoop, .{ st, remote }) catch {
            st.end(.throttled);
            return;
        };
        st.uplinkLoop(remote) catch |err| {
            _ = downlink.cancel(io) catch {};
            return err;
        };
        // The uplink is done: stop the downlink too (without a CLOSE if it already went).
        st.end(.voluntary);
        downlink.await(io) catch {};
    }

    /// Removes the stream, closes its socket, frees it and logs its totals.
    fn finish(st: *Stream) void {
        const s = st.session;
        const io = s.io;
        st.lock();
        if (s.streams.get(st.id)) |current| {
            if (current == st) _ = s.streams.remove(st.id);
        }
        st.state = .ending;
        var dropped: usize = 0;
        while (st.count > 0) : (st.count -= 1) {
            const packet = st.ring[st.head];
            st.head = (st.head + 1) % st.ring.len;
            dropped += packet.len;
            s.gpa.free(packet);
        }
        s.buffered -= dropped;
        s.drained.broadcast(io);
        const remote = st.remote;
        st.remote = null;
        s.live -= 1;
        st.unlock();

        if (remote) |r| {
            r.close(io);
            log.info("conn {d} stream {d}: close {s} {s}:{d}: {s}, up {d} B, down {d} B, {d} ms", .{
                s.id,                  st.id, streamTypeName(st.kind), st.host(),                                           st.port,
                reasonName(st.reason), st.up, st.down,                 @divTrunc(now(io) - st.started, std.time.ns_per_ms),
            });
        }
        _ = s.up_bytes.fetchAdd(st.up, .monotonic);
        _ = s.down_bytes.fetchAdd(st.down, .monotonic);
        st.destroy();
    }

    /// Ends the stream for `reason` unless it already ended: drops the buffer, wakes both
    /// directions and sends CLOSE with the reason it ended for (once, and not if the client
    /// closed the stream itself).
    fn end(st: *Stream, reason: wisp.CloseReason) void {
        st.lock();
        st.endLocked(reason);
        const final = st.reason;
        st.unlock();
        st.sendClose(final);
    }

    fn endLocked(st: *Stream, reason: wisp.CloseReason) void {
        if (st.state == .ending) return;
        if (st.state == .open) st.reason = reason;
        st.state = .ending;
        if (st.remote) |r| r.shutdown(st.session.io);
        st.cond.broadcast(st.session.io);
    }

    const SendError = error{
        /// CLOSE went out (or came in) already.
        StreamClosed,
        /// The WebSocket is gone.
        SessionGone,
    };

    /// Sends a packet for this stream. Checking `close_sent` and writing happen under the
    /// WebSocket's write lock, so nothing follows a CLOSE.
    fn send(st: *Stream, packet_type: wisp.PacketType, payload: []const u8) SendError!void {
        const s = st.session;
        s.ws.lock();
        defer s.ws.unlock();
        st.lock();
        const closed = st.close_sent;
        if (packet_type == .close) st.close_sent = true;
        st.unlock();
        if (closed) return error.StreamClosed;
        const header = wisp.header(packet_type, st.id);
        s.ws.writeFrameLocked(.binary, &.{ &header, payload }) catch return error.SessionGone;
    }

    fn sendClose(st: *Stream, reason: wisp.CloseReason) void {
        st.send(.close, &[_]u8{@intFromEnum(reason)}) catch {};
    }

    /// The next packet for the destination; null when the stream is over (after the buffer is
    /// flushed if the client closed it).
    fn pop(st: *Stream) Io.Cancelable!?[]u8 {
        const s = st.session;
        st.lock();
        defer st.unlock();
        while (true) {
            // The caller ends the stream, and the CLOSE carries the reason.
            if (st.overrun) st.endLocked(.throttled);
            switch (st.state) {
                .ending => return null,
                .open, .client_closed => {},
            }
            if (st.count > 0) {
                const packet = st.ring[st.head];
                st.head = (st.head + 1) % st.ring.len;
                st.count -= 1;
                s.buffered -= packet.len;
                s.drained.broadcast(s.io);
                return packet;
            }
            if (st.state == .client_closed) return null;
            try st.cond.wait(s.io, &s.mutex);
        }
    }

    /// Client → destination, until the stream ends.
    fn uplinkLoop(st: *Stream, remote: Remote) Io.Cancelable!void {
        const s = st.session;
        const io = s.io;
        var writer = switch (remote) {
            .tcp => |stream| stream.writer(io, &.{}),
            .udp => undefined,
        };
        while (try st.pop()) |packet| {
            defer s.gpa.free(packet);
            try s.up_limit.take(io, packet.len);
            switch (remote) {
                .tcp => writer.interface.writeAll(packet) catch {
                    if (writer.err) |err| if (err == error.Canceled) return error.Canceled;
                    return st.end(.network_error);
                },
                .udp => |u| {
                    u.socket.send(io, &u.dest, packet) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        // ICMP errors, oversized datagrams: UDP is lossy anyway.
                        else => log.debug("conn {d} stream {d}: send: {t}", .{ s.id, st.id, err }),
                    };
                    st.last_active.store(now(io), .monotonic);
                },
            }
            st.up += packet.len;
            if (remote == .tcp) {
                st.lock();
                const grant = if (st.state == .open) st.window.drain() else null;
                st.unlock();
                if (grant) |g| st.send(.@"continue", &std.mem.toBytes(std.mem.nativeToLittle(u32, g))) catch {};
            }
        }
    }

    /// Destination → client, until the destination closes or the stream ends.
    fn downlinkLoop(st: *Stream, remote: Remote) Io.Cancelable!void {
        const s = st.session;
        const io = s.io;
        switch (remote) {
            .tcp => |stream| {
                const buffer = s.gpa.alloc(u8, 32 << 10) catch return st.end(.network_error);
                defer s.gpa.free(buffer);
                var reader = stream.reader(io, buffer);
                while (true) {
                    const bytes = reader.interface.peekGreedy(1) catch |err| switch (err) {
                        error.EndOfStream => return st.remoteDone(.voluntary),
                        error.ReadFailed => {
                            if (reader.err) |e| if (e == error.Canceled) return error.Canceled;
                            return st.remoteDone(.network_error);
                        },
                    };
                    try s.down_limit.take(io, bytes.len);
                    st.send(.data, bytes) catch |err| switch (err) {
                        error.StreamClosed => return,
                        error.SessionGone => return st.end(.network_error),
                    };
                    st.down += bytes.len;
                    reader.interface.tossBuffered();
                }
            },
            .udp => |u| {
                const buffer = s.gpa.alloc(u8, max_datagram + 1) catch return st.end(.network_error);
                defer s.gpa.free(buffer);
                const idle_timeout = nanoseconds(s.config().udp_idle_timeout);
                while (true) {
                    st.lock();
                    const over = st.state != .open;
                    st.unlock();
                    if (over) return;
                    const message = u.socket.receiveTimeout(io, buffer, .{ .duration = .{
                        .raw = .fromMilliseconds(500),
                        .clock = .awake,
                    } }) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        error.Timeout => {
                            if (now(io) - st.last_active.load(.monotonic) > idle_timeout) return st.end(.data_timeout);
                            continue;
                        },
                        else => return st.end(.network_error),
                    };
                    // Only the destination may answer (no full-cone NAT).
                    if (!sameEndpoint(message.from, u.dest)) continue;
                    try s.down_limit.take(io, message.data.len);
                    st.send(.data, message.data) catch |err| switch (err) {
                        error.StreamClosed => return,
                        error.SessionGone => return st.end(.network_error),
                    };
                    st.down += message.data.len;
                    st.last_active.store(now(io), .monotonic);
                }
            },
        }
    }

    /// The destination closed or failed: end the stream, unless the client closed it and the
    /// uplink is still flushing.
    fn remoteDone(st: *Stream, reason: wisp.CloseReason) void {
        st.lock();
        const flushing = st.state == .client_closed;
        st.unlock();
        if (!flushing) st.end(reason);
    }

    const OpenError = error{ Invalid, Blocked, Unreachable, Timeout, Refused, Network, Throttled } || Io.Cancelable;

    /// `open` in a task of its own, given up on after the connect timeout.
    fn openWithTimeout(st: *Stream) OpenError!Remote {
        const io = st.session.io;
        var done: Io.Event = .unset;
        var opener = io.concurrent(openAndSignal, .{ st, &done }) catch return error.Throttled;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = st.session.config().connect_timeout, .clock = .awake } };
        const deadline = timeout.toDeadline(io);
        while (true) {
            done.waitTimeout(io, deadline) catch |err| {
                // Timeouts may be spurious wakeups.
                if (err == error.Timeout and done.isSet()) break;
                if (err == error.Timeout and deadline.toDurationFromNow(io).?.raw.nanoseconds > 0) continue;
                // A connection that made it just in time is closed.
                if (opener.cancel(io)) |late| late.close(io) else |_| {}
                return err;
            };
            break;
        }
        return opener.await(io);
    }

    fn openAndSignal(st: *Stream, done: *Io.Event) OpenError!Remote {
        defer done.set(st.session.io);
        return st.open();
    }

    /// Checks the destination against the policy, resolves it and connects (TCP) or binds a
    /// socket (UDP).
    fn open(st: *Stream) OpenError!Remote {
        const s = st.session;
        const io = s.io;
        const policy = &s.config().policy;
        if (!policy.allowsPort(st.port)) return error.Blocked;

        var addresses: [16]net.IpAddress = undefined;
        var n: usize = 0;
        var named = false;
        if (parseLiteral(st.host(), st.port)) |address| {
            addresses[0] = address;
            n = 1;
        } else {
            const name = net.HostName.init(st.host()) catch return error.Invalid;
            if (!policy.allowsHost(st.host())) return error.Blocked;
            named = policy.hostAllowed(st.host());
            n = try resolve(io, name, st.port, &addresses);
        }
        // Every address must pass: one name may not lead into the private network.
        for (addresses[0..n]) |address| {
            if (!policy.allowsAddress(address, named)) {
                log.info("conn {d} stream {d}: {s} resolves to {f}, blocked", .{ s.id, st.id, st.host(), address });
                return error.Blocked;
            }
        }
        // IPv4 first: hosts without IPv6 connectivity are common, and failing over costs time.
        std.mem.sort(net.IpAddress, addresses[0..n], {}, struct {
            fn lessThan(_: void, a: net.IpAddress, b: net.IpAddress) bool {
                return a == .ip4 and b == .ip6;
            }
        }.lessThan);

        var last: OpenError = error.Unreachable;
        for (addresses[0..n]) |address| {
            st.resolved = address;
            switch (st.kind) {
                .tcp => {
                    const stream = address.connect(io, .{ .mode = .stream }) catch |err| {
                        last = switch (err) {
                            error.Canceled => return error.Canceled,
                            error.ConnectionRefused => error.Refused,
                            error.NetworkUnreachable, error.HostUnreachable, error.AddressFamilyUnsupported, error.NetworkDown => error.Unreachable,
                            error.Timeout => error.Timeout,
                            else => error.Network,
                        };
                        continue;
                    };
                    const one: c_int = 1;
                    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
                    return .{ .tcp = stream };
                },
                else => {
                    const local: net.IpAddress = switch (address) {
                        .ip4 => .{ .ip4 = .unspecified(0) },
                        .ip6 => .{ .ip6 = .unspecified(0) },
                    };
                    const socket = local.bind(io, .{ .mode = .dgram }) catch |err| {
                        last = switch (err) {
                            error.Canceled => return error.Canceled,
                            error.AddressFamilyUnsupported => error.Unreachable,
                            else => error.Network,
                        };
                        continue;
                    };
                    return .{ .udp = .{ .socket = socket, .dest = address } };
                },
            }
        }
        return last;
    }
};

/// An IP literal, `[v6]` included, with `port`.
fn parseLiteral(host: []const u8, port: u16) ?net.IpAddress {
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    return net.IpAddress.parse(bare, port) catch null;
}

/// Resolves `name` into `out` (deduplicated); `error.Unreachable` if nothing comes back.
fn resolve(io: Io, name: net.HostName, port: u16, out: []net.IpAddress) Stream.OpenError!usize {
    var results: [64]net.HostName.LookupResult = undefined;
    var queue: Io.Queue(net.HostName.LookupResult) = .init(&results);
    // With room for 16 results or more, the lookup doesn't block on the queue.
    name.lookup(io, &queue, .{ .port = port }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Unreachable,
    };
    var n: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| {
            if (n == out.len) continue;
            for (out[0..n]) |seen| {
                if (sameEndpoint(seen, address)) break;
            } else {
                out[n] = address;
                n += 1;
            }
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    if (n == 0) return error.Unreachable;
    return n;
}

fn sameEndpoint(a: net.IpAddress, b: net.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| b == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes) and x.port == b.ip4.port,
        .ip6 => |x| b == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes) and x.port == b.ip6.port,
    };
}

fn openReason(err: Stream.OpenError) wisp.CloseReason {
    return switch (err) {
        error.Invalid => .invalid_info,
        error.Blocked => .blocked,
        error.Unreachable => .unreachable_host,
        error.Timeout => .connect_timeout,
        error.Refused => .connection_refused,
        error.Throttled => .throttled,
        error.Network, error.Canceled => .network_error,
    };
}

pub fn reasonName(reason: wisp.CloseReason) []const u8 {
    return switch (reason) {
        .unknown => "unknown (0x01)",
        .voluntary => "voluntary (0x02)",
        .network_error => "network error (0x03)",
        .incompatible_extensions => "incompatible extensions (0x04)",
        .invalid_info => "invalid (0x41)",
        .unreachable_host => "unreachable (0x42)",
        .connect_timeout => "connect timeout (0x43)",
        .connection_refused => "refused (0x44)",
        .data_timeout => "timed out (0x47)",
        .blocked => "blocked (0x48)",
        .throttled => "throttled (0x49)",
        .client_error => "client error (0x81)",
        .auth_invalid_password, .auth_invalid_signature, .auth_required => "auth (0xc*)",
        _ => "other",
    };
}

/// `host` for the log, unless it holds bytes that don't belong in one.
fn printable(host: []const u8) []const u8 {
    if (host.len > 255) return "<invalid hostname>";
    for (host) |c| if (c <= ' ' or c >= 0x7f) return "<invalid hostname>";
    return host;
}

fn streamTypeName(t: wisp.StreamType) []const u8 {
    return switch (t) {
        .tcp => "tcp",
        .udp => "udp",
        _ => "type?",
    };
}

/// Shuts both directions of a socket down, which wakes every task blocked on it. Protected from
/// cancelation: a canceled task tearing things down must still do it.
fn shutdownSocket(io: Io, stream: net.Stream) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    stream.shutdown(io, .both) catch {};
}

fn now(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).toNanoseconds());
}

fn nanoseconds(d: Io.Duration) i64 {
    return @intCast(d.toNanoseconds());
}

test {
    _ = @import("server_test.zig");
}

test Limiter {
    const s = std.time.ns_per_s;
    var l: Limiter = .init(1000, 0);
    // A second's worth goes at once, then the bucket is empty.
    try std.testing.expectEqual(0, l.reserve(0, 1000));
    try std.testing.expectEqual(s / 2, l.reserve(0, 500));
    // Refills at the rate, capped at one second's worth.
    try std.testing.expectEqual(0, l.reserve(10 * s, 1000));
    try std.testing.expectEqual(s, l.reserve(10 * s, 1000));
    var unlimited: Limiter = .init(0, 0);
    try std.testing.expectEqual(0, unlimited.reserve(0, 1 << 30));
}

test tokenEql {
    try std.testing.expect(tokenEql("s3cret", "s3cret"));
    try std.testing.expect(!tokenEql("s3cret", "s3cre"));
    try std.testing.expect(!tokenEql("s3cret", ""));
    try std.testing.expect(!tokenEql("s3cret", "S3cret"));
}
