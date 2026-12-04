//! The fetch network's Wisp end (root.zig) driven the way the engine and the page drive it:
//! Wisp packets in, packets and fetch() events out. TLS against a real client is in
//! test/node/fetch.mjs.

const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const frame = @import("wisp_client").frame;
const Net = root.Net;

const T = struct {
    net: Net,
    packets: std.ArrayList(frame.Packet) = .empty,
    copies: std.ArrayList([]u8) = .empty,
    events: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty,

    fn init() !*T {
        const t = try testing.allocator.create(T);
        t.* = .{ .net = .init(testing.allocator, @splat(5)) };
        try t.net.generateCa();
        try t.net.open();
        _ = try t.take();
        return t;
    }

    fn deinit(t: *T) void {
        t.clear();
        t.packets.deinit(testing.allocator);
        t.copies.deinit(testing.allocator);
        t.events.deinit(testing.allocator);
        t.net.deinit();
        testing.allocator.destroy(t);
    }

    fn clear(t: *T) void {
        for (t.copies.items) |c| testing.allocator.free(c);
        t.copies.clearRetainingCapacity();
        t.packets.clearRetainingCapacity();
        for (t.events.items) |e| e.deinit();
        t.events.clearRetainingCapacity();
    }

    /// What the net put out since the last call: packets (decoded) and events.
    fn take(t: *T) !void {
        t.clear();
        var at: usize = 0;
        const out = t.net.out.items;
        while (at < out.len) {
            const n = std.mem.readInt(u32, out[at..][0..4], .little);
            const copy = try testing.allocator.dupe(u8, out[at + 4 ..][0..n]);
            try t.copies.append(testing.allocator, copy);
            try t.packets.append(testing.allocator, try frame.decode(copy));
            at += 4 + n;
        }
        var lines = std.mem.tokenizeScalar(u8, t.net.events.items, '\n');
        while (lines.next()) |line| {
            try t.events.append(testing.allocator, try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{}));
        }
        t.net.out.clearRetainingCapacity();
        t.net.events.clearRetainingCapacity();
    }

    fn send(t: *T, p: frame.Packet) !void {
        var buf: [70000]u8 = undefined;
        try t.net.input(try p.encode(&buf));
        try t.take();
    }

    fn connect(t: *T, id: u32, kind: frame.StreamType, host: []const u8, port: u16) !void {
        try t.send(.{ .stream_id = id, .payload = .{ .connect = .{ .stream_type = kind, .port = port, .hostname = host } } });
    }

    fn data(t: *T, id: u32, bytes: []const u8) !void {
        try t.send(.{ .stream_id = id, .payload = .{ .data = bytes } });
    }

    /// The DATA payloads put out, concatenated.
    fn text(t: *T, buf: []u8) []u8 {
        var n: usize = 0;
        for (t.packets.items) |p| switch (p.payload) {
            .data => |d| {
                @memcpy(buf[n..][0..d.len], d);
                n += d.len;
            },
            else => {},
        };
        return buf[0..n];
    }

    fn closed(t: *T, id: u32) ?frame.CloseReason {
        for (t.packets.items) |p| if (p.stream_id == id and p.payload == .close) return p.payload.close;
        return null;
    }

    fn field(t: *T, i: usize, name: []const u8) std.json.Value {
        return t.events.items[i].value.object.get(name).?;
    }
};

test "the handshake: INFO with UDP and stream confirmation, then the window" {
    var net: Net = .init(testing.allocator, @splat(1));
    defer net.deinit();
    try net.open();
    const out = net.out.items;
    const info = try frame.decode(out[4..][0..std.mem.readInt(u32, out[0..4], .little)]);
    try testing.expectEqual(@as(u8, 2), info.payload.info.major);
    var it: frame.ExtensionIterator = .{ .bytes = info.payload.info.extensions };
    try testing.expectEqual(frame.ExtensionId.udp, (try it.next()).?.id);
    try testing.expectEqual(frame.ExtensionId.stream_confirmation, (try it.next()).?.id);
    const at = 4 + std.mem.readInt(u32, out[0..4], .little);
    const cont = try frame.decode(out[at + 4 ..]);
    try testing.expectEqual(@as(u32, 128), cont.payload.@"continue");
}

test "other ports are refused; DNS answers made-up addresses over UDP and TCP" {
    const t = try T.init();
    defer t.deinit();
    try t.connect(1, .tcp, "1.2.3.4", 22);
    try testing.expectEqual(frame.CloseReason.connection_refused, t.closed(1).?);
    try t.connect(2, .udp, "1.2.3.4", 123);
    try testing.expectEqual(frame.CloseReason.connection_refused, t.closed(2).?);
    try testing.expectEqual(@as(u64, 2), t.net.stats.refused);

    try t.connect(3, .udp, "10.0.2.3", 53);
    try testing.expectEqual(@as(usize, 0), t.packets.items.len); // UDP: no confirmation
    const q = "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01";
    try t.data(3, q);
    var buf: [4096]u8 = undefined;
    const a = t.text(&buf);
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 1 }, a[a.len - 4 ..]);

    try t.connect(4, .tcp, "10.0.2.3", 53);
    try testing.expectEqual(@as(u32, 128), t.packets.items[0].payload.@"continue");
    // Two queries over TCP, the second split.
    const q2 = "\x00\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05other\x04test\x00\x00\x01\x00\x01";
    var tcp: [200]u8 = undefined;
    tcp[0..2].* = .{ 0, q.len };
    @memcpy(tcp[2..][0..q.len], q);
    tcp[2 + q.len ..][0..2].* = .{ 0, q2.len };
    @memcpy(tcp[4 + q.len ..][0..q2.len], q2);
    try t.data(4, tcp[0 .. 4 + q.len + 5]);
    const r1 = t.text(&buf);
    try testing.expectEqual(@as(usize, std.mem.readInt(u16, r1[0..2], .big)), r1.len - 2);
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 1 }, r1[r1.len - 4 ..]);
    try t.data(4, tcp[4 + q.len + 5 .. 4 + q.len + q2.len]);
    const r2 = t.text(&buf);
    try testing.expectEqualSlices(u8, &.{ 198, 18, 0, 2 }, r2[r2.len - 4 ..]);
    try testing.expectEqual(@as(u64, 3), t.net.stats.dns);
}

test "keep-alive GETs: events, responses chunked, the next request after the first" {
    const t = try T.init();
    defer t.deinit();
    _ = try t.net.table.address(testing.allocator, "example.com");
    try t.connect(5, .tcp, "198.18.0.1", 80);
    try testing.expectEqual(@as(u32, 128), t.packets.items[0].payload.@"continue");
    try t.data(5, "GET /x?y=1 HTTP/1.1\r\nHost: example.com\r\nUser-Agent: Wget\r\nAccept: */*\r\n\r\nGET /second HTTP/1.1\r\n");
    try testing.expectEqual(@as(usize, 1), t.events.items.len);
    try testing.expectEqualStrings("fetch", t.field(0, "t").string);
    try testing.expectEqual(@as(i64, 1), t.field(0, "id").integer);
    try testing.expectEqual(@as(i64, 5), t.field(0, "stream").integer);
    try testing.expectEqualStrings("GET", t.field(0, "method").string);
    try testing.expectEqualStrings("http://example.com/x?y=1", t.field(0, "url").string);
    const headers = t.field(0, "headers").array.items;
    try testing.expectEqual(@as(usize, 1), headers.len);
    try testing.expectEqualStrings("Accept", headers[0].array.items[0].string);
    try testing.expectEqual(@as(i64, 0), t.field(0, "bodyLength").integer);
    // The second request's head is complete once the rest arrives, but waits its turn.
    try t.data(5, "Host: example.com\r\n\r\n");
    try testing.expectEqual(@as(usize, 0), t.events.items.len);

    try testing.expect(try t.net.responseHead(1, "{\"status\":200,\"statusText\":\"OK\",\"headers\":[[\"content-type\",\"text/plain\"],[\"content-length\",\"3\"]]}"));
    try t.take();
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n", t.text(&buf));
    try testing.expectEqual(@as(?u64, 92 + 13), try t.net.responseBody(1, "abc"));
    try t.take();
    try testing.expectEqualStrings("3\r\nabc\r\n", t.text(&buf));
    // The engine took 100 bytes of the head (92) and chunk (13).
    t.net.credit(5, 100);
    try testing.expectEqual(@as(?u64, 5), t.net.inflight(1));
    try t.net.responseEnd(1);
    try t.take();
    try testing.expectEqualStrings("0\r\n\r\n", t.text(&buf));
    try testing.expectEqual(@as(usize, 1), t.events.items.len);
    try testing.expectEqualStrings("http://example.com/second", t.field(0, "url").string);
    try testing.expectEqual(@as(?u64, null), t.net.inflight(1));
    try testing.expectEqual(@as(?frame.CloseReason, null), t.closed(5));
}

test "POST with Expect and a chunked body; a failed fetch is a 502; Connection: close" {
    const t = try T.init();
    defer t.deinit();
    try t.connect(6, .tcp, "203.0.113.9", 8080);
    try t.data(6, "POST /up HTTP/1.1\r\nHost: h.test:8080\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", t.text(&buf));
    try t.data(6, "4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n");
    try testing.expectEqualStrings("http://h.test:8080/up", t.field(0, "url").string);
    try testing.expectEqual(@as(i64, 7), t.field(0, "bodyLength").integer);
    const id: u32 = @intCast(t.field(0, "id").integer);
    const s = t.net.requestStream(id).?;
    try testing.expectEqualStrings("{\"a\":1}", s.body.items);
    try t.net.responseFail(id, "fetch(http://h.test:8080/up) failed: TypeError: Failed to fetch (CORS?)");
    try t.take();
    const r = t.text(&buf);
    try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 502 Bad Gateway\r\n"));
    try testing.expect(std.mem.indexOf(u8, r, "Connection: close\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, r, "wasm-vm fetch network: fetch(http://h.test:8080/up) failed: TypeError: Failed to fetch (CORS?)\n"));
    try testing.expectEqual(frame.CloseReason.voluntary, t.closed(6).?);
    try testing.expectEqual(@as(u64, 1), t.net.stats.failed);
    try testing.expectEqual(@as(u32, 0), t.net.stats.active);
}

test "HEAD and 304 have no body; HTTP/1.0 ends with the connection; the guest going away cancels" {
    const t = try T.init();
    defer t.deinit();
    var buf: [4096]u8 = undefined;
    try t.connect(7, .tcp, "198.51.100.1", 80);
    try t.data(7, "HEAD / HTTP/1.1\r\nHost: a.test\r\n\r\n");
    try testing.expect(try t.net.responseHead(1, "{\"status\":200,\"headers\":[]}"));
    try t.take();
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nConnection: keep-alive\r\n\r\n", t.text(&buf));
    _ = try t.net.responseBody(1, "ignored");
    try t.net.responseEnd(1);
    try t.take();
    try testing.expectEqualStrings("", t.text(&buf));

    try t.connect(8, .tcp, "198.51.100.1", 80);
    try t.data(8, "GET /old HTTP/1.0\r\n\r\n");
    try testing.expectEqualStrings("http://198.51.100.1/old", t.field(0, "url").string);
    try testing.expect(try t.net.responseHead(2, "{\"status\":200,\"headers\":[]}"));
    try t.take();
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", t.text(&buf));
    _ = try t.net.responseBody(2, "raw body");
    try t.take();
    try testing.expectEqualStrings("raw body", t.text(&buf));
    try t.net.responseEnd(2);
    try t.take();
    try testing.expectEqual(frame.CloseReason.voluntary, t.closed(8).?);

    try t.connect(9, .tcp, "198.51.100.1", 443 + 0);
    try t.data(9, "GET /slow HTTP/1.1\r\nHost: a.test\r\n\r\n");
    try t.send(.{ .stream_id = 9, .payload = .{ .close = .voluntary } });
    try testing.expectEqualStrings("cancel", t.field(0, "t").string);
    try testing.expectEqual(@as(i64, 3), t.field(0, "id").integer);
    try testing.expect(!try t.net.responseHead(3, "{\"status\":200}"));
    try testing.expectEqual(@as(?u64, null), try t.net.responseBody(3, "x"));
}

test "the CA's certificate from ca.wasm-vm.internal; bad requests" {
    const t = try T.init();
    defer t.deinit();
    var buf: [8192]u8 = undefined;
    try t.connect(10, .tcp, "198.18.0.9", 80);
    try t.data(10, "GET /ca.pem HTTP/1.1\r\nHost: ca.wasm-vm.internal\r\n\r\nGET /nope HTTP/1.1\r\nHost: CA.wasm-vm.internal\r\n\r\n");
    const r = t.text(&buf);
    try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 200 OK\r\nContent-Type: application/x-pem-file\r\n"));
    try testing.expect(std.mem.indexOf(u8, r, t.net.ca_pem) != null);
    try testing.expect(std.mem.indexOf(u8, r, "HTTP/1.1 404 Not Found\r\n") != null);
    try testing.expectEqual(@as(usize, 0), t.events.items.len);

    try t.connect(11, .tcp, "198.18.0.9", 80);
    try t.data(11, "BROKEN\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, t.text(&buf), "HTTP/1.1 400 Bad Request\r\n"));
    try testing.expectEqual(frame.CloseReason.voluntary, t.closed(11).?);

    try t.connect(12, .tcp, "198.18.0.9", 80);
    try t.data(12, "TRACE / HTTP/1.1\r\nHost: x.test\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, t.text(&buf), "HTTP/1.1 405 Method Not Allowed\r\n"));
    try testing.expectEqual(@as(?frame.CloseReason, null), t.closed(12));
}

test "the engine's DATA is flow-controlled with CONTINUE" {
    const t = try T.init();
    defer t.deinit();
    try t.connect(13, .tcp, "198.18.0.9", 80);
    // A big upload: 127 packets get no CONTINUE, the 128th renews the window.
    try t.data(13, "PUT /x HTTP/1.1\r\nHost: a.test\r\nContent-Length: 1050000\r\n\r\n");
    var chunk: [8000]u8 = @splat('z');
    for (0..126) |_| {
        try t.data(13, &chunk);
        try testing.expectEqual(@as(usize, 0), t.packets.items.len);
    }
    try t.data(13, &chunk);
    try testing.expectEqual(@as(u32, 128), t.packets.items[0].payload.@"continue");
    try testing.expectEqual(@as(usize, 0), t.events.items.len);
    var rest: [1050000 - 127 * 8000]u8 = @splat('z');
    try t.data(13, &rest);
    try testing.expectEqual(@as(i64, 1050000), t.field(0, "bodyLength").integer);
}
