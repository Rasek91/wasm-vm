//! Wisp packets (https://github.com/MercuryWorkshop/wisp-protocol, v1.2 and v2.1): many TCP/UDP
//! streams over one WebSocket, one packet per binary message. Pure encode/decode and the
//! CONTINUE flow-control accounting of both sides, no I/O and no allocation, shared by the
//! native server and the engine's client.
//!
//! Every packet is a type byte, a little-endian u32 stream id and a payload. Stream 0 is the
//! connection itself: the server's initial CONTINUE (and in v2 the INFO handshake before it).
//!
//! Seven v2 extensions of wasm-vm's own (ids 0xe0-0xe6, used only when both sides list them in
//! their INFO, so other servers and clients never see them):
//! - TCP half-close of the uplink (`ExtensionId.half_close`, no payload either way): the client
//!   may send SHUTDOWN (type 0xe0, no payload) on a TCP stream after its last DATA, for the FIN of
//!   its end: the server shuts down the writing side of the stream's socket (`shutdown(SHUT_WR)`)
//!   once everything buffered before it went out, and goes on relaying what the destination
//!   sends until it closes (CLOSE 0x02, as without the extension). SHUTDOWN takes nothing from
//!   the window; DATA after it is dropped; a server ignores it on other streams.
//! - TCP half-close of the downlink (`ExtensionId.downlink_half_close`, no payload either way):
//!   when the destination closes its sending side (its FIN: the end of the stream's data), the
//!   server sends SHUTDOWN (0xe0, no payload) after the stream's last DATA instead of CLOSE, and
//!   keeps the socket open for the client's DATA. The stream ends (CLOSE 0x02 from the server)
//!   once the client is done too: it sent SHUTDOWN (with the uplink half-close) and everything
//!   went out, or it closes the stream itself (CLOSE; the server sends what is buffered first). A
//!   failure on the socket after it (the destination resets the connection) ends the stream as
//!   usual (CLOSE 0x03).
//! - ICMP echo (`ExtensionId.icmp`): the server's payload is one byte saying which families it
//!   can ping (`icmp_ipv4`, `icmp_ipv6`), the client's is empty. A CONNECT of stream type 0xe1
//!   (`StreamType.icmp`; the port is ignored, 0) opens an ICMP stream to the host, which the
//!   egress policy judges like any address. Each DATA is one ICMP message: from the client an
//!   echo request (ICMP type 8 to an IPv4 host, ICMPv6 type 128 to an IPv6 one, code 0; its
//!   identifier and checksum don't matter, the server's socket sets its own), from the server an
//!   echo reply (type 0 or 129) to one of them, whose identifier and checksum the client sets
//!   for its own requester. No flow control (like UDP), no CONTINUE.
//! - ICMP errors (`ExtensionId.icmp_errors`, no payload either way), for UDP and ICMP streams:
//!   - The server reads the ICMP errors its sockets get (the error queue: destination
//!     unreachable, time exceeded, packet too big, ...) and passes each on as ICMP_ERROR (type
//!     0xe1, `IcmpError`): the ICMP type and code (ICMPv6 ones on an IPv6 stream), a u32 of
//!     extra information (the next-hop MTU of "fragmentation needed" or "packet too big", else
//!     0), the address of the host that sent it (4 or 16 bytes after a length byte; 0 bytes: the
//!     server itself found no way there, as a router without a route would), then the start of
//!     the client's message it is about, as far as it is known (ICMP streams: the echo request's
//!     first 8 bytes, with its sequence number; UDP: the start of the datagram's payload). The
//!     stream stays open.
//!   - The client may send HOP_LIMIT (type 0xe2, one byte) on such a stream: the TTL (IPv4) or
//!     hop limit (IPv6) of its next datagrams; 0 is the server's default again. For traceroute.
//! - Downlink flow control (`ExtensionId.downlink_credit`): Wisp's CONTINUE limits only what the
//!   client sends; this limits what the server sends on TCP streams, so a client that is slower
//!   than the destination doesn't have to buffer (or keep offering) what it can't take yet. The
//!   server's payload is empty; the client's is a little-endian u32, the window: how many bytes
//!   of DATA every TCP stream may send it before the client says it took them (at least
//!   `min_downlink_window`; a server ignores the extension with less). The client then sends
//!   CREDIT (type 0xe3, a little-endian u32) on the stream for the bytes it took since its last
//!   CREDIT, which the server adds to the stream's allowance. The server never sends more DATA
//!   bytes than the allowance (it stops reading the destination meanwhile, so TCP's own flow
//!   control holds the destination back); SHUTDOWN and CLOSE aren't counted. UDP and ICMP
//!   streams have no such flow control (CREDIT on them is ignored).
//! - ICMP errors and the TTL for TCP (`ExtensionId.tcp_icmp_errors`, no payload either way), for
//!   traceroute's TCP probes (`traceroute -T`, `tcptraceroute`):
//!   - The client may open a TCP stream with CONNECT_HOP_LIMIT (type 0xe4): one byte, the TTL
//!     (IPv4) or hop limit (IPv6) of the connection's packets (1-255), then a CONNECT's payload
//!     (stream type TCP, port, host). It is a CONNECT in everything else; the server's SYN goes
//!     out with that TTL, so a router on the way may answer it with a time exceeded instead of
//!     the destination with a SYN-ACK. The server may limit how many it takes (CLOSE 0x49).
//!   - The server reads the ICMP errors the connect of a TCP stream gets (opened either way; from
//!     a router on the way or the destination: time exceeded, unreachable, ...). If one ends the
//!     connect, the client gets it as ICMP_ERROR (as for UDP streams, with no `original`: the
//!     client knows its own SYN), then the CLOSE (0x42) as before. Once the stream is connected
//!     there are none: the server's TCP deals with them itself (path MTU, retries).
//! - Published ports (`ExtensionId.publish`, no payload either way; only a server that publishes
//!   some lists it), for connections from outside to the client's side:
//!   - LISTEN (type 0xe5, stream 0, a little-endian u16) asks the server to listen on that port. It
//!     does on the addresses its owner published the port on, and on no other port, for one client at
//!     a time, until the connection ends.
//!   - LISTENING (type 0xe6, stream 0, `Listening`) answers it: the port, a reason byte (0: it
//!     listens; blocked: not published; `port_taken`: another client has it; `listen_failed`: the
//!     system refused) and the addresses as text.
//!   - ACCEPT (type 0xe7, `Accept`), from the server for each connection that came in: on a new stream
//!     with an id the server picks from `inbound_bit` up (`max_accept_id` at most; the client's own
//!     streams stay below it), the port, how many DATA packets the client may send at first (as the
//!     CONTINUE on stream 0 says for its own streams) and who connected, as text. Such a stream has
//!     both half-closes and flow control both ways, whatever other extensions are on (client.zig,
//!     "Streams the other way"): the server sends at most `inbound_window` bytes of DATA ahead of the
//!     client's CREDITs. The client answers with a CONTINUE once its end took the connection, or a
//!     CLOSE with why it didn't.

const std = @import("std");

/// Type + stream id.
pub const header_len = 5;

pub const PacketType = enum(u8) {
    connect = 0x01,
    data = 0x02,
    @"continue" = 0x03,
    close = 0x04,
    /// v2 only: the handshake on stream 0.
    info = 0x05,
    /// The half-close extensions: the client (or, downlink, the destination) is done sending on
    /// the TCP stream.
    shutdown = 0xe0,
    /// The ICMP errors extensions, server to client: an ICMP error for a UDP or ICMP stream, or for
    /// a TCP stream's connect.
    icmp_error = 0xe1,
    /// The ICMP errors extension, client to server: the TTL / hop limit of the stream's datagrams.
    hop_limit = 0xe2,
    /// The downlink flow control extension, client to server: more bytes the stream may send.
    credit = 0xe3,
    /// The TCP ICMP errors extension, client to server: a CONNECT with the TTL / hop limit of the
    /// connection's packets.
    connect_hop_limit = 0xe4,
    /// The published ports extension: the client asks the server to listen on a port, the server's
    /// answer, and a connection that came in on it.
    listen = 0xe5,
    listening = 0xe6,
    accept = 0xe7,
    _,
};

pub const StreamType = enum(u8) {
    tcp = 0x01,
    udp = 0x02,
    /// The ICMP echo extension.
    icmp = 0xe1,
    _,
};

pub const CloseReason = enum(u8) {
    unknown = 0x01,
    /// A clean close, like a TCP FIN or a client that is done with the stream.
    voluntary = 0x02,
    network_error = 0x03,
    /// v2 handshake only.
    incompatible_extensions = 0x04,
    /// Server only: a malformed CONNECT (bad type, port 0, bad hostname) or an unsupported type.
    invalid_info = 0x41,
    /// Server only: the hostname doesn't resolve, or no route to it.
    unreachable_host = 0x42,
    connect_timeout = 0x43,
    connection_refused = 0x44,
    /// Server only: the stream was idle too long.
    data_timeout = 0x47,
    /// Server only: the egress policy forbids the destination.
    blocked = 0x48,
    /// Server only: a limit was hit (streams per connection, flow-control overrun).
    throttled = 0x49,
    /// Client only.
    client_error = 0x81,
    auth_invalid_password = 0xc0,
    auth_invalid_signature = 0xc1,
    auth_required = 0xc2,
    /// wasm-vm's, in a LISTENING: another client of the server has the port.
    port_taken = 0xe0,
    /// wasm-vm's, in a LISTENING: the server's system doesn't let it listen there (another program
    /// has the port, ...).
    listen_failed = 0xe1,
    _,
};

/// v2 protocol extension ids (in INFO packets).
pub const ExtensionId = enum(u8) {
    udp = 0x01,
    password_auth = 0x02,
    key_auth = 0x03,
    motd = 0x04,
    /// The server sends a CONTINUE on a stream once its socket is connected.
    stream_confirmation = 0x05,
    /// wasm-vm's: SHUTDOWN, the half-close of a TCP stream's uplink.
    half_close = 0xe0,
    /// wasm-vm's: ICMP echo streams; the server's payload is a byte of `icmp_ipv4 | icmp_ipv6`.
    icmp = 0xe1,
    /// wasm-vm's: SHUTDOWN from the server, the half-close of a TCP stream's downlink.
    downlink_half_close = 0xe2,
    /// wasm-vm's: ICMP_ERROR and HOP_LIMIT on UDP and ICMP streams.
    icmp_errors = 0xe3,
    /// wasm-vm's: CREDIT, flow control of the TCP streams' downlink; the client's payload is the
    /// window (a little-endian u32).
    downlink_credit = 0xe4,
    /// wasm-vm's: CONNECT_HOP_LIMIT, and ICMP_ERROR for the connects of TCP streams.
    tcp_icmp_errors = 0xe5,
    /// wasm-vm's: LISTEN, LISTENING and ACCEPT, connections from outside.
    publish = 0xe6,
    _,
};

/// Streams for connections from outside (ACCEPT, or web/inbound.js) have this bit in their ids, the
/// client's own never; a server's are at most `max_accept_id`, the page's own above that.
pub const inbound_bit = 0x8000_0000;
pub const max_accept_id = 0xbfff_ffff;
/// How many bytes of DATA on such a stream may be ahead of the client's CREDITs.
pub const inbound_window = 1 << 20;
/// How many of them the client has at once.
pub const max_inbound = 32;

/// The smallest window the downlink flow control extension takes (two of the server's reads).
pub const min_downlink_window = 64 << 10;

/// The families of the ICMP extension's payload.
pub const icmp_ipv4: u8 = 0x01;
pub const icmp_ipv6: u8 = 0x02;

pub const Connect = struct {
    stream_type: StreamType,
    port: u16,
    /// UTF-8, not NUL-terminated: a DNS name or an IP literal.
    hostname: []const u8,
};

/// A CONNECT with the TTL / hop limit of the connection's packets (the TCP ICMP errors extension).
pub const ConnectHopLimit = struct {
    hop_limit: u8,
    connect: Connect,
};

pub const Info = struct {
    major: u8,
    minor: u8,
    /// Extension records, see `ExtensionIterator`.
    extensions: []const u8,
};

/// An ICMP error for a UDP or ICMP stream (the ICMP errors extension), or a TCP stream's connect
/// (the TCP ICMP errors extension).
pub const IcmpError = struct {
    /// ICMP (IPv4 stream) or ICMPv6 (IPv6 stream) type and code.
    icmp_type: u8,
    code: u8,
    /// The next-hop MTU of "fragmentation needed" / "packet too big", the pointer of "parameter
    /// problem", else 0.
    info: u32 = 0,
    /// The host that sent the error: 4 or 16 bytes, or none (the server found no way there).
    from: []const u8,
    /// The start of the client's message the error is about (at most `max_original` bytes).
    original: []const u8 = "",

    /// The fixed fields: type, code, info, the address length.
    pub const fixed_len = 7;
    pub const max_original = 8;
};

/// The answer to a LISTEN for `port` (the published ports extension).
pub const Listening = struct {
    port: u16,
    /// `listens`, or why not.
    reason: CloseReason,
    /// The addresses it listens on, for people.
    text: []const u8 = "",

    pub const listens: CloseReason = @enumFromInt(0);
};

/// A connection that came in on the published `port` (the published ports extension).
pub const Accept = struct {
    port: u16,
    /// DATA packets the client may send on the stream at first.
    window: u32,
    /// Who connected, for people.
    from: []const u8,
};

pub const Payload = union(enum) {
    connect: Connect,
    data: []const u8,
    /// How many more DATA packets the server can buffer for the stream (TCP only).
    @"continue": u32,
    close: CloseReason,
    info: Info,
    shutdown,
    icmp_error: IcmpError,
    /// The TTL / hop limit of the stream's next datagrams, 0 for the server's default.
    hop_limit: u8,
    /// More bytes the TCP stream may send the client (downlink flow control).
    credit: u32,
    connect_hop_limit: ConnectHopLimit,
    /// The port to listen on.
    listen: u16,
    listening: Listening,
    accept: Accept,
};

/// A decoded packet. Its slices point into the bytes it was decoded from.
pub const Packet = struct {
    stream_id: u32,
    payload: Payload,

    pub fn packetType(p: Packet) PacketType {
        return switch (p.payload) {
            .connect => .connect,
            .data => .data,
            .@"continue" => .@"continue",
            .close => .close,
            .info => .info,
            .shutdown => .shutdown,
            .icmp_error => .icmp_error,
            .hop_limit => .hop_limit,
            .credit => .credit,
            .connect_hop_limit => .connect_hop_limit,
            .listen => .listen,
            .listening => .listening,
            .accept => .accept,
        };
    }

    /// The encoded length of the packet.
    pub fn len(p: Packet) usize {
        return header_len + switch (p.payload) {
            .connect => |c| 3 + c.hostname.len,
            .data => |d| d.len,
            .@"continue" => 4,
            .close => 1,
            .info => |i| 2 + i.extensions.len,
            .shutdown => 0,
            .icmp_error => |e| IcmpError.fixed_len + e.from.len + e.original.len,
            .hop_limit => 1,
            .credit => 4,
            .connect_hop_limit => |c| 4 + c.connect.hostname.len,
            .listen => 2,
            .listening => |l| 3 + l.text.len,
            .accept => |a| 6 + a.from.len,
        };
    }

    /// Encodes the packet into the front of `buffer`.
    pub fn encode(p: Packet, buffer: []u8) error{NoSpaceLeft}![]u8 {
        const n = p.len();
        if (buffer.len < n) return error.NoSpaceLeft;
        buffer[0..header_len].* = header(p.packetType(), p.stream_id);
        const body = buffer[header_len..n];
        switch (p.payload) {
            .connect => |c| {
                body[0] = @intFromEnum(c.stream_type);
                std.mem.writeInt(u16, body[1..3], c.port, .little);
                @memcpy(body[3..], c.hostname);
            },
            .data => |d| @memcpy(body, d),
            .@"continue" => |remaining| std.mem.writeInt(u32, body[0..4], remaining, .little),
            .close => |reason| body[0] = @intFromEnum(reason),
            .info => |i| {
                body[0] = i.major;
                body[1] = i.minor;
                @memcpy(body[2..], i.extensions);
            },
            .shutdown => {},
            .icmp_error => |e| {
                body[0] = e.icmp_type;
                body[1] = e.code;
                std.mem.writeInt(u32, body[2..6], e.info, .little);
                body[6] = @intCast(e.from.len);
                @memcpy(body[7..][0..e.from.len], e.from);
                @memcpy(body[7 + e.from.len ..], e.original);
            },
            .hop_limit => |h| body[0] = h,
            .credit => |c| std.mem.writeInt(u32, body[0..4], c, .little),
            .connect_hop_limit => |c| {
                body[0] = c.hop_limit;
                body[1] = @intFromEnum(c.connect.stream_type);
                std.mem.writeInt(u16, body[2..4], c.connect.port, .little);
                @memcpy(body[4..], c.connect.hostname);
            },
            .listen => |port| std.mem.writeInt(u16, body[0..2], port, .little),
            .listening => |l| {
                std.mem.writeInt(u16, body[0..2], l.port, .little);
                body[2] = @intFromEnum(l.reason);
                @memcpy(body[3..], l.text);
            },
            .accept => |a| {
                std.mem.writeInt(u16, body[0..2], a.port, .little);
                std.mem.writeInt(u32, body[2..6], a.window, .little);
                @memcpy(body[6..], a.from);
            },
        }
        return buffer[0..n];
    }
};

/// The 5-byte header alone, so DATA payloads can be sent without copying them.
pub fn header(packet_type: PacketType, stream_id: u32) [header_len]u8 {
    var h: [header_len]u8 = undefined;
    h[0] = @intFromEnum(packet_type);
    std.mem.writeInt(u32, h[1..5], stream_id, .little);
    return h;
}

pub const DecodeError = error{
    /// Shorter than the header or than its type's fixed fields.
    Truncated,
    UnknownType,
};

/// Decodes one packet (one whole WebSocket message). Bytes after a fixed-size payload (CONTINUE,
/// CLOSE) are ignored, so later protocol versions can extend them.
pub fn decode(bytes: []const u8) DecodeError!Packet {
    if (bytes.len < header_len) return error.Truncated;
    const stream_id = std.mem.readInt(u32, bytes[1..5], .little);
    const body = bytes[header_len..];
    const payload: Payload = switch (@as(PacketType, @enumFromInt(bytes[0]))) {
        .connect => connect: {
            if (body.len < 3) return error.Truncated;
            break :connect .{ .connect = .{
                .stream_type = @enumFromInt(body[0]),
                .port = std.mem.readInt(u16, body[1..3], .little),
                .hostname = body[3..],
            } };
        },
        .data => .{ .data = body },
        .@"continue" => if (body.len < 4) return error.Truncated else .{
            .@"continue" = std.mem.readInt(u32, body[0..4], .little),
        },
        .close => if (body.len < 1) return error.Truncated else .{ .close = @enumFromInt(body[0]) },
        .info => if (body.len < 2) return error.Truncated else .{ .info = .{
            .major = body[0],
            .minor = body[1],
            .extensions = body[2..],
        } },
        .shutdown => .shutdown,
        .icmp_error => icmp_error: {
            if (body.len < IcmpError.fixed_len) return error.Truncated;
            const from_len = body[6];
            if ((from_len != 0 and from_len != 4 and from_len != 16) or body.len < IcmpError.fixed_len + from_len) return error.Truncated;
            const rest = body[IcmpError.fixed_len + from_len ..];
            break :icmp_error .{ .icmp_error = .{
                .icmp_type = body[0],
                .code = body[1],
                .info = std.mem.readInt(u32, body[2..6], .little),
                .from = body[IcmpError.fixed_len..][0..from_len],
                .original = rest[0..@min(rest.len, IcmpError.max_original)],
            } };
        },
        .hop_limit => if (body.len < 1) return error.Truncated else .{ .hop_limit = body[0] },
        .credit => if (body.len < 4) return error.Truncated else .{ .credit = std.mem.readInt(u32, body[0..4], .little) },
        .connect_hop_limit => if (body.len < 4) return error.Truncated else .{ .connect_hop_limit = .{
            .hop_limit = body[0],
            .connect = .{
                .stream_type = @enumFromInt(body[1]),
                .port = std.mem.readInt(u16, body[2..4], .little),
                .hostname = body[4..],
            },
        } },
        .listen => if (body.len < 2) return error.Truncated else .{ .listen = std.mem.readInt(u16, body[0..2], .little) },
        .listening => if (body.len < 3) return error.Truncated else .{ .listening = .{
            .port = std.mem.readInt(u16, body[0..2], .little),
            .reason = @enumFromInt(body[2]),
            .text = body[3..],
        } },
        .accept => if (body.len < 6) return error.Truncated else .{ .accept = .{
            .port = std.mem.readInt(u16, body[0..2], .little),
            .window = std.mem.readInt(u32, body[2..6], .little),
            .from = body[6..],
        } },
        _ => return error.UnknownType,
    };
    return .{ .stream_id = stream_id, .payload = payload };
}

pub const Extension = struct {
    id: ExtensionId,
    payload: []const u8,
};

/// Walks the extension records of an INFO packet: an id byte, a little-endian u32 length and
/// that many bytes of payload each.
pub const ExtensionIterator = struct {
    bytes: []const u8,

    pub fn next(it: *ExtensionIterator) error{Truncated}!?Extension {
        if (it.bytes.len == 0) return null;
        if (it.bytes.len < 5) return error.Truncated;
        const n = std.mem.readInt(u32, it.bytes[1..5], .little);
        if (n > it.bytes.len - 5) return error.Truncated;
        const ext: Extension = .{ .id = @enumFromInt(it.bytes[0]), .payload = it.bytes[5..][0..n] };
        it.bytes = it.bytes[5 + n ..];
        return ext;
    }
};

/// Appends one extension record to `buffer` at `at`; returns the new end.
pub fn putExtension(buffer: []u8, at: usize, id: ExtensionId, payload: []const u8) error{NoSpaceLeft}!usize {
    if (buffer.len - at < 5 + payload.len) return error.NoSpaceLeft;
    buffer[at] = @intFromEnum(id);
    std.mem.writeInt(u32, buffer[at + 1 ..][0..4], @intCast(payload.len), .little);
    @memcpy(buffer[at + 5 ..][0..payload.len], payload);
    return at + 5 + payload.len;
}

/// The server's side of a TCP stream's flow control: the client may send only as many DATA
/// packets as the last CONTINUE allowed, and the server buffers them until the destination takes
/// them.
///
/// A CONTINUE *replaces* the client's allowance, so a grant sent while packets of the previous
/// one are still in flight would let more arrive than the server has room for. The server
/// therefore grants a new window only once the previous one is used up (the spec's "must"), and
/// only once its buffer is at most half full, so windows stay large. `outstanding` counts the
/// packets the client may still send; it reaches zero only when the client's allowance did, so
/// a client that obeys the protocol never has more than `budget` packets buffered. The one
/// exception is the stream-confirmation CONTINUE, sent at connect time whatever the allowance:
/// packets in flight then can add up to another `budget`, so the hard limit is `2 * budget` and
/// only a client that ignores the protocol hits it.
pub const ServerWindow = struct {
    /// The window size, sent in the initial CONTINUE on stream 0.
    budget: u32,
    /// DATA packets received but not yet handed to the destination.
    queued: u32 = 0,
    /// DATA packets the client may still send under the current window.
    outstanding: u32,

    pub fn init(budget: u32) ServerWindow {
        std.debug.assert(budget > 0);
        return .{ .budget = budget, .outstanding = budget };
    }

    /// The hard limit on buffered packets; more is a protocol violation.
    pub fn limit(w: *const ServerWindow) u32 {
        return 2 * w.budget;
    }

    /// A DATA packet arrived. `error.Overrun` means the client sent far more than allowed.
    pub fn receive(w: *ServerWindow) error{Overrun}!void {
        if (w.queued >= w.limit()) return error.Overrun;
        w.queued += 1;
        w.outstanding -|= 1;
    }

    /// A buffered packet went to the destination. Returns the value of a CONTINUE to send now,
    /// if a new window is due.
    pub fn drain(w: *ServerWindow) ?u32 {
        std.debug.assert(w.queued > 0);
        w.queued -= 1;
        if (w.outstanding != 0 or w.queued > w.budget / 2) return null;
        return w.grant();
    }

    /// Opens a new window now (the stream-confirmation CONTINUE) and returns its size.
    pub fn grant(w: *ServerWindow) u32 {
        w.outstanding = w.budget -| w.queued;
        return w.outstanding;
    }
};

/// The client's side of a TCP stream's flow control: how many DATA packets it may still send.
pub const ClientWindow = struct {
    remaining: u32,

    /// A stream starts with the buffer size from the initial CONTINUE on stream 0.
    pub fn init(buffer_size: u32) ClientWindow {
        return .{ .remaining = buffer_size };
    }

    /// A CONTINUE arrived for the stream.
    pub fn update(w: *ClientWindow, buffer_remaining: u32) void {
        w.remaining = buffer_remaining;
    }

    /// Takes one packet's worth of allowance; false means wait for a CONTINUE.
    pub fn take(w: *ClientWindow) bool {
        if (w.remaining == 0) return false;
        w.remaining -= 1;
        return true;
    }
};

const testing = std.testing;

test "packets round-trip" {
    var exts: [32]u8 = undefined;
    var n = try putExtension(&exts, 0, .udp, "");
    n = try putExtension(&exts, n, .motd, "hi");
    const packets = [_]struct { Packet, []const u8 }{
        .{
            .{ .stream_id = 1, .payload = .{ .connect = .{ .stream_type = .tcp, .port = 80, .hostname = "example.com" } } },
            "\x01\x01\x00\x00\x00\x01\x50\x00example.com",
        },
        .{
            .{ .stream_id = 0x01020304, .payload = .{ .connect = .{ .stream_type = .udp, .port = 53, .hostname = "1.1.1.1" } } },
            "\x01\x04\x03\x02\x01\x02\x35\x001.1.1.1",
        },
        .{ .{ .stream_id = 7, .payload = .{ .data = "GET / HTTP/1.0\r\n\r\n" } }, "\x02\x07\x00\x00\x00GET / HTTP/1.0\r\n\r\n" },
        .{ .{ .stream_id = 7, .payload = .{ .data = "" } }, "\x02\x07\x00\x00\x00" },
        .{ .{ .stream_id = 0, .payload = .{ .@"continue" = 128 } }, "\x03\x00\x00\x00\x00\x80\x00\x00\x00" },
        .{ .{ .stream_id = 9, .payload = .{ .close = .blocked } }, "\x04\x09\x00\x00\x00\x48" },
        .{ .{ .stream_id = 9, .payload = .{ .close = @enumFromInt(0x99) } }, "\x04\x09\x00\x00\x00\x99" },
        .{
            .{ .stream_id = 0, .payload = .{ .info = .{ .major = 2, .minor = 0, .extensions = exts[0..n] } } },
            "\x05\x00\x00\x00\x00\x02\x00\x01\x00\x00\x00\x00\x04\x02\x00\x00\x00hi",
        },
        .{ .{ .stream_id = 7, .payload = .shutdown }, "\xe0\x07\x00\x00\x00" },
        .{
            .{ .stream_id = 8, .payload = .{ .icmp_error = .{ .icmp_type = 11, .code = 0, .from = "\x0a\x00\x00\x01", .original = "\x08\x00\x00\x00\x12\x34\x00\x05" } } },
            "\xe1\x08\x00\x00\x00\x0b\x00\x00\x00\x00\x00\x04\x0a\x00\x00\x01\x08\x00\x00\x00\x12\x34\x00\x05",
        },
        .{
            .{ .stream_id = 9, .payload = .{ .icmp_error = .{ .icmp_type = 3, .code = 4, .info = 1400, .from = "" } } },
            "\xe1\x09\x00\x00\x00\x03\x04\x78\x05\x00\x00\x00",
        },
        .{ .{ .stream_id = 8, .payload = .{ .hop_limit = 3 } }, "\xe2\x08\x00\x00\x00\x03" },
        .{ .{ .stream_id = 9, .payload = .{ .credit = 0x10000 } }, "\xe3\x09\x00\x00\x00\x00\x00\x01\x00" },
        .{
            .{ .stream_id = 8, .payload = .{ .connect = .{ .stream_type = .icmp, .port = 0, .hostname = "1.1.1.1" } } },
            "\x01\x08\x00\x00\x00\xe1\x00\x001.1.1.1",
        },
        .{
            .{ .stream_id = 10, .payload = .{ .connect_hop_limit = .{ .hop_limit = 5, .connect = .{ .stream_type = .tcp, .port = 443, .hostname = "2606:4700::1" } } } },
            "\xe4\x0a\x00\x00\x00\x05\x01\xbb\x012606:4700::1",
        },
        .{ .{ .stream_id = 0, .payload = .{ .listen = 2222 } }, "\xe5\x00\x00\x00\x00\xae\x08" },
        .{
            .{ .stream_id = 0, .payload = .{ .listening = .{ .port = 2222, .reason = Listening.listens, .text = "127.0.0.1:2222" } } },
            "\xe6\x00\x00\x00\x00\xae\x08\x00127.0.0.1:2222",
        },
        .{ .{ .stream_id = 0, .payload = .{ .listening = .{ .port = 80, .reason = .port_taken } } }, "\xe6\x00\x00\x00\x00\x50\x00\xe0" },
        .{
            .{ .stream_id = inbound_bit | 3, .payload = .{ .accept = .{ .port = 2222, .window = 16, .from = "10.1.2.3:50000" } } },
            "\xe7\x03\x00\x00\x80\xae\x08\x10\x00\x00\x0010.1.2.3:50000",
        },
    };
    var buffer: [64]u8 = undefined;
    for (packets) |case| {
        const bytes = try case[0].encode(&buffer);
        try testing.expectEqualSlices(u8, case[1], bytes);
        try testing.expectEqual(bytes.len, case[0].len());
        try testing.expectEqualDeep(case[0], try decode(bytes));
    }
    try testing.expectEqualSlices(u8, "\x02\x07\x00\x00\x00", &header(.data, 7));
    try testing.expectError(error.NoSpaceLeft, packets[0][0].encode(buffer[0..10]));
}

test "malformed packets" {
    const cases = [_]struct { []const u8, DecodeError }{
        .{ "", error.Truncated },
        .{ "\x02\x01\x00\x00", error.Truncated },
        .{ "\x01\x01\x00\x00\x00\x01\x50", error.Truncated },
        .{ "\x03\x01\x00\x00\x00\x01\x00\x00", error.Truncated },
        .{ "\x04\x01\x00\x00\x00", error.Truncated },
        .{ "\x05\x00\x00\x00\x00\x02", error.Truncated },
        .{ "\x00\x01\x00\x00\x00", error.UnknownType },
        .{ "\x06\x01\x00\x00\x00", error.UnknownType },
        .{ "\xe1\x01\x00\x00\x00\x03\x01\x00\x00\x00\x00", error.Truncated },
        .{ "\xe1\x01\x00\x00\x00\x03\x01\x00\x00\x00\x00\x05\x01\x02\x03\x04\x05", error.Truncated },
        .{ "\xe1\x01\x00\x00\x00\x03\x01\x00\x00\x00\x00\x04\x01\x02\x03", error.Truncated },
        .{ "\xe2\x01\x00\x00\x00", error.Truncated },
        .{ "\xe4\x01\x00\x00\x00\x05\x01\x50", error.Truncated },
        .{ "\xe5\x00\x00\x00\x00\xae", error.Truncated },
        .{ "\xe6\x00\x00\x00\x00\xae\x08", error.Truncated },
        .{ "\xe7\x03\x00\x00\x80\xae\x08\x10\x00\x00", error.Truncated },
    };
    for (cases) |case| try testing.expectError(case[1], decode(case[0]));
    // Trailing bytes after fixed-size payloads are ignored; an unknown stream type decodes (the
    // server answers it with CLOSE 0x41).
    try testing.expectEqual(@as(u32, 5), (try decode("\x03\x01\x00\x00\x00\x05\x00\x00\x00\xff")).payload.@"continue");
    try testing.expectEqual(@as(StreamType, @enumFromInt(3)), (try decode("\x01\x01\x00\x00\x00\x03\x50\x00x")).payload.connect.stream_type);
}

test "random and damaged packets: decoded within their bytes, and the same again when encoded" {
    var prng: std.Random.DefaultPrng = .init(270);
    const r = prng.random();
    var bytes: [64]u8 = undefined;
    var again: [80]u8 = undefined;
    var decoded: u32 = 0;
    for (0..200_000) |round| {
        const n = r.uintLessThan(usize, bytes.len + 1);
        r.bytes(bytes[0..n]);
        // Mostly the published ports extension's types, else any.
        if (n > 0 and round % 4 != 0) bytes[0] = r.intRangeAtMost(u8, 0xe5, 0xe7);
        const p = decode(bytes[0..n]) catch |err| {
            if (n >= header_len and bytes[0] == 0xe5) try testing.expect(err == error.Truncated and n < header_len + 2);
            continue;
        };
        decoded += 1;
        const out = try p.encode(&again);
        try testing.expect(out.len <= n); // (what follows a payload of fixed size is ignored)
        // (An ICMP error's `original` is cut, and its length isn't in the packet.)
        try testing.expectEqualSlices(u8, bytes[0..out.len], out);
        try testing.expectEqualDeep(p, try decode(out));
    }
    try testing.expect(decoded > 100_000);
}

test "v1: the server's first packet is a CONTINUE on stream 0" {
    var buffer: [16]u8 = undefined;
    const bytes = try (Packet{ .stream_id = 0, .payload = .{ .@"continue" = 64 } }).encode(&buffer);
    const p = try decode(bytes);
    try testing.expectEqual(PacketType.@"continue", p.packetType());
    try testing.expectEqual(0, p.stream_id);
}

test ExtensionIterator {
    var buffer: [32]u8 = undefined;
    var n = try putExtension(&buffer, 0, .udp, "");
    n = try putExtension(&buffer, n, .password_auth, "\x01");
    n = try putExtension(&buffer, n, @enumFromInt(0xee), "abc");
    var it: ExtensionIterator = .{ .bytes = buffer[0..n] };
    try testing.expectEqualDeep(Extension{ .id = .udp, .payload = "" }, (try it.next()).?);
    try testing.expectEqualDeep(Extension{ .id = .password_auth, .payload = "\x01" }, (try it.next()).?);
    try testing.expectEqualDeep(Extension{ .id = @enumFromInt(0xee), .payload = "abc" }, (try it.next()).?);
    try testing.expectEqual(null, try it.next());

    var short: ExtensionIterator = .{ .bytes = buffer[0 .. n - 1] };
    _ = try short.next();
    _ = try short.next();
    try testing.expectError(error.Truncated, short.next());
    var stub: ExtensionIterator = .{ .bytes = "\x01\x00\x00" };
    try testing.expectError(error.Truncated, stub.next());
    try testing.expectError(error.NoSpaceLeft, putExtension(&buffer, 30, .motd, "x"));
}

test "flow control: a client that obeys CONTINUE" {
    var server: ServerWindow = .init(8);
    var client: ClientWindow = .init(8);
    // The client sends its whole window before the server drains anything.
    while (client.take()) try server.receive();
    try testing.expectEqual(8, server.queued);
    try testing.expectEqual(0, server.outstanding);
    // No new window while the buffer is more than half full...
    for (0..3) |_| try testing.expectEqual(null, server.drain());
    // ...then one as big as the free space.
    const grant = server.drain().?;
    try testing.expectEqual(4, server.queued);
    try testing.expectEqual(4, grant);
    client.update(grant);
    try testing.expectEqual(4, server.outstanding);
    // A partly used window gets no new CONTINUE: the old one is still in flight.
    try testing.expect(client.take());
    try server.receive();
    for (0..5) |_| try testing.expectEqual(null, server.drain());
    try testing.expectEqual(0, server.queued);
    // Using it up gets a window as big as the free space on the next drain.
    while (client.take()) try server.receive();
    try testing.expectEqual(0, server.outstanding);
    try testing.expectEqual(3, server.queued);
    try testing.expectEqual(6, server.drain().?);
}

test "flow control: a slow destination bounds the buffer" {
    // The destination takes one packet for every four the client wants to send: the buffer never
    // exceeds the budget and the client waits for CONTINUE instead.
    var server: ServerWindow = .init(16);
    var client: ClientWindow = .init(16);
    var in_flight: ?u32 = null;
    var max_queued: u32 = 0;
    for (0..10_000) |round| {
        for (0..4) |_| if (client.take()) try server.receive();
        max_queued = @max(max_queued, server.queued);
        if (in_flight) |grant| {
            client.update(grant);
            in_flight = null;
        }
        if (round % 4 == 0 and server.queued > 0) {
            if (server.drain()) |grant| in_flight = grant;
        }
    }
    try testing.expect(max_queued <= 16);
}

test "flow control: the stream-confirmation CONTINUE races packets in flight" {
    var server: ServerWindow = .init(8);
    var client: ClientWindow = .init(8);
    // The client sends 5 packets before the confirmation arrives; 2 of them reach the server
    // before it confirms.
    for (0..5) |_| try testing.expect(client.take());
    try server.receive();
    try server.receive();
    const confirm = server.grant();
    try testing.expectEqual(6, confirm);
    client.update(confirm);
    // The other 3 arrive, then the client's new window of 6: 11 buffered, under the hard limit.
    for (0..3) |_| try server.receive();
    while (client.take()) try server.receive();
    try testing.expectEqual(11, server.queued);
    try testing.expect(server.queued <= server.limit());
    // Draining hands out a fresh window once the buffer is half empty.
    var grant: ?u32 = null;
    while (grant == null) grant = server.drain();
    try testing.expectEqual(4, server.queued);
    try testing.expectEqual(4, grant.?);
}

test "flow control: a client that ignores CONTINUE is cut off" {
    var server: ServerWindow = .init(4);
    for (0..8) |_| try server.receive();
    try testing.expectError(error.Overrun, server.receive());
}
