//! A tiny Chrome DevTools Protocol client: one WebSocket (src/websocket/client.zig) to the
//! browser's endpoint, commands sent one at a time and answered in order, pages driven through
//! flattened target sessions. Events are skipped, but for the page's question before it is left
//! (beforeunload, while a machine runs), which is answered "leave" (with Page.enable on), and, with
//! `watchPolicy`, what the page's Content-Security-Policy blocked.

const std = @import("std");
const Io = std.Io;
const websocket = @import("websocket");

pub const Cdp = struct {
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    ws: websocket.client.Client,
    prng: std.Random.DefaultPrng,
    next_id: u32 = 1,
    /// The beforeunload questions answered "leave".
    leaves: u32 = 0,
    /// The browser's account (JSON) of the first thing a Content-Security-Policy blocked (watchPolicy).
    violation: [1024]u8 = undefined,
    violation_len: usize = 0,
    /// The `error.message` of the last command that failed.
    last_error: [256]u8 = undefined,
    last_error_len: usize = 0,
    recv_buffer: [64 << 10]u8 = undefined,
    send_buffer: [64 << 10]u8 = undefined,

    /// Connects to the browser's DevTools WebSocket, `ws://127.0.0.1:<port><path>`.
    pub fn connect(c: *Cdp, gpa: std.mem.Allocator, io: Io, port: u16, path: []const u8) !void {
        c.* = .{ .io = io, .stream = undefined, .reader = undefined, .writer = undefined, .ws = undefined, .prng = undefined };
        var seed: [8]u8 = undefined;
        io.random(&seed);
        c.prng = .init(std.mem.readInt(u64, &seed, .little));
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        c.stream = try address.connect(io, .{ .mode = .stream });
        errdefer c.stream.close(io);
        c.reader = c.stream.reader(io, &c.recv_buffer);
        c.writer = c.stream.writer(io, &c.send_buffer);
        var host_buffer: [32]u8 = undefined;
        var nonce: [16]u8 = undefined;
        c.prng.random().bytes(&nonce);
        var status: u16 = 0;
        _ = websocket.client.handshake(&c.reader.interface, &c.writer.interface, .{
            .host = try std.fmt.bufPrint(&host_buffer, "127.0.0.1:{d}", .{port}),
            .path = path,
            .nonce = nonce,
        }, &status) catch |err| {
            std.log.err("DevTools WebSocket handshake: {t} (HTTP {d})", .{ err, status });
            return err;
        };
        // Screenshots and long outputs come as one message.
        c.ws = .init(gpa, &c.reader.interface, &c.writer.interface, c.prng.random(), 64 << 20);
    }

    pub fn close(c: *Cdp) void {
        c.ws.deinit();
        c.stream.close(c.io);
    }

    /// Sends `method` with `params` (a struct, encoded as a JSON object) to the browser or, with a
    /// `session`, to a page, and returns the command's `result`, allocated in `arena`.
    pub fn call(c: *Cdp, arena: std.mem.Allocator, session: ?[]const u8, method: []const u8, params: anytype) !std.json.Value {
        const id = c.next_id;
        c.next_id += 1;
        const request = try std.json.Stringify.valueAlloc(arena, .{
            .id = id,
            .method = method,
            .params = params,
            .sessionId = session,
        }, .{ .emit_null_optional_fields = false });
        try c.ws.write(.text, request);
        while (true) {
            const message = try c.ws.read();
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, message.data, .{});
            if (value != .object) return error.BadAnswer;
            const answer_id = value.object.get("id") orelse {
                try c.event(arena, value);
                continue;
            };
            if (answer_id != .integer or answer_id.integer != id) continue;
            if (value.object.get("error")) |e| {
                const text = if (e == .object) if (e.object.get("message")) |m| (if (m == .string) m.string else "?") else "?" else "?";
                c.last_error_len = @min(text.len, c.last_error.len);
                @memcpy(c.last_error[0..c.last_error_len], text[0..c.last_error_len]);
                return error.CommandFailed;
            }
            return value.object.get("result") orelse .null;
        }
    }

    /// Keeps what a Content-Security-Policy blocks in a page and in its workers, and theirs, in
    /// `violation`. The browser tells of each one where it fires its securitypolicyviolation event, a
    /// worker's too, which the page never hears of.
    pub fn watchPolicy(c: *Cdp, arena: std.mem.Allocator, session: []const u8) !void {
        try c.post(arena, session, "Audits.enable", struct {}{});
        try c.post(arena, session, "Target.setAutoAttach", .{ .autoAttach = true, .waitForDebuggerOnStart = false, .flatten = true });
    }

    /// Answers a page's beforeunload question with "leave": navigations and reloads wait for it.
    /// Watches a new worker's policy too, and takes the violations.
    fn event(c: *Cdp, arena: std.mem.Allocator, value: std.json.Value) !void {
        const method = getString(value, "method") orelse return;
        const params = value.object.get("params") orelse return;
        if (std.mem.eql(u8, method, "Page.javascriptDialogOpening")) {
            const kind = getString(params, "type") orelse return;
            if (!std.mem.eql(u8, kind, "beforeunload")) return;
            try c.post(arena, getString(value, "sessionId"), "Page.handleJavaScriptDialog", .{ .accept = true });
            c.leaves += 1;
        } else if (std.mem.eql(u8, method, "Target.attachedToTarget")) {
            // (Only the page's own: the page itself is attached to without a session.)
            if (getString(value, "sessionId") != null) try c.watchPolicy(arena, getString(params, "sessionId") orelse return);
        } else if (std.mem.eql(u8, method, "Audits.issueAdded")) {
            const issue = params.object.get("issue") orelse return;
            if (c.violation_len > 0 or !std.mem.eql(u8, getString(issue, "code") orelse "", "ContentSecurityPolicyIssue")) return;
            const text = try std.json.Stringify.valueAlloc(arena, issue.object.get("details") orelse return, .{});
            c.violation_len = @min(text.len, c.violation.len);
            @memcpy(c.violation[0..c.violation_len], text[0..c.violation_len]);
        }
    }

    /// Sends a command without waiting for its answer, which is skipped like an event.
    fn post(c: *Cdp, arena: std.mem.Allocator, session: ?[]const u8, method: []const u8, params: anytype) !void {
        const id = c.next_id;
        c.next_id += 1;
        try c.ws.write(.text, try std.json.Stringify.valueAlloc(arena, .{
            .id = id,
            .method = method,
            .params = params,
            .sessionId = session,
        }, .{ .emit_null_optional_fields = false }));
    }

    pub fn lastError(c: *const Cdp) []const u8 {
        return c.last_error[0..c.last_error_len];
    }

    /// Runtime.evaluate in the page: the value of `expression` (awaited if it is a promise), which
    /// must be a string. A thrown exception is `error.Exception`.
    pub fn evaluate(c: *Cdp, arena: std.mem.Allocator, session: []const u8, expression: []const u8) ![]const u8 {
        const result = try c.call(arena, session, "Runtime.evaluate", .{
            .expression = expression,
            .returnByValue = true,
            .awaitPromise = true,
        });
        if (result != .object) return error.BadAnswer;
        if (result.object.get("exceptionDetails")) |details| {
            const text = if (details == .object) if (details.object.get("text")) |t| (if (t == .string) t.string else "?") else "?" else "?";
            c.last_error_len = @min(text.len, c.last_error.len);
            @memcpy(c.last_error[0..c.last_error_len], text[0..c.last_error_len]);
            return error.Exception;
        }
        const remote = result.object.get("result") orelse return error.BadAnswer;
        if (remote != .object) return error.BadAnswer;
        const value = remote.object.get("value") orelse return error.BadAnswer;
        if (value != .string) return error.BadAnswer;
        return value.string;
    }

    /// Types `text` into the focused element, a key at a time (`\n` is Enter).
    pub fn typeText(c: *Cdp, arena: std.mem.Allocator, session: []const u8, text: []const u8) !void {
        for (0..text.len) |i| {
            if (text[i] == '\n') {
                inline for (.{ "keyDown", "keyUp" }) |kind| {
                    _ = try c.call(arena, session, "Input.dispatchKeyEvent", .{
                        .type = kind,
                        .key = "Enter",
                        .code = "Enter",
                        .windowsVirtualKeyCode = 13,
                        .text = if (std.mem.eql(u8, kind, "keyDown")) @as(?[]const u8, "\r") else null,
                    });
                }
            } else {
                const ch = text[i..][0..1];
                _ = try c.call(arena, session, "Input.dispatchKeyEvent", .{ .type = "keyDown", .key = ch, .text = ch });
                _ = try c.call(arena, session, "Input.dispatchKeyEvent", .{ .type = "keyUp", .key = ch });
            }
        }
    }
};

/// A string field of a JSON object, or null.
pub fn getString(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}
