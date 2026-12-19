//! A tiny Chrome DevTools Protocol client: one WebSocket (src/websocket/client.zig) to the
//! browser's endpoint, commands sent one at a time and answered in order, pages driven through
//! flattened target sessions. Events are skipped, but for the page's question before it is left
//! (beforeunload, while a machine runs), which is answered "leave" (with Page.enable on).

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

    /// Answers a page's beforeunload question with "leave": navigations and reloads wait for it
    /// (the answer's own reply is skipped like an event's).
    fn event(c: *Cdp, arena: std.mem.Allocator, value: std.json.Value) !void {
        const method = getString(value, "method") orelse return;
        if (!std.mem.eql(u8, method, "Page.javascriptDialogOpening")) return;
        const params = value.object.get("params") orelse return;
        const kind = getString(params, "type") orelse return;
        if (!std.mem.eql(u8, kind, "beforeunload")) return;
        const id = c.next_id;
        c.next_id += 1;
        try c.ws.write(.text, try std.json.Stringify.valueAlloc(arena, .{
            .id = id,
            .method = "Page.handleJavaScriptDialog",
            .params = .{ .accept = true },
            .sessionId = getString(value, "sessionId"),
        }, .{ .emit_null_optional_fields = false }));
        c.leaves += 1;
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
