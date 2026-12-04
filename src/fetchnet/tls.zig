//! A TLS 1.3 server (RFC 8446) for the fetch network: the guest's TLS connections end in the
//! page, so the requests inside can go to fetch(). The certificate is a leaf for the name the
//! client asked for (SNI), issued by the page's CA (x509.zig), which the guest trusts.
//!
//! What it does: TLS 1.3 only (a TLS 1.2-only client gets a protocol_version alert);
//! TLS_CHACHA20_POLY1305_SHA256 and TLS_AES_128_GCM_SHA256, whichever the client lists first;
//! key exchange with x25519 or secp256r1, with a HelloRetryRequest when the client sent no share
//! for either but supports one; ecdsa_secp256r1_sha256 signatures; ALPN http/1.1; the
//! middlebox-compatibility ChangeCipherSpec; KeyUpdate both ways. Not: PSK and session tickets
//! (every connection is a full handshake), 0-RTT, client certificates, record padding.
//!
//! No I/O: `feed` takes what the client sent and appends what goes back to it (`wire`) and the
//! application data it sent (`plain`); `write` encrypts application data.

const std = @import("std");
const tls = std.crypto.tls;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const X25519 = std.crypto.dh.X25519;
const P256 = std.crypto.ecc.P256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const Suite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    chacha20_poly1305_sha256 = 0x1303,
};

const group_x25519 = 0x001d;
const group_secp256r1 = 0x0017;
const sig_ecdsa_secp256r1_sha256 = 0x0403;

const content_ccs = 20;
const content_alert = 21;
const content_handshake = 22;
const content_data = 23;

const hs_client_hello = 1;
const hs_server_hello = 2;
const hs_encrypted_extensions = 8;
const hs_certificate = 11;
const hs_certificate_verify = 15;
const hs_finished = 20;
const hs_key_update = 24;
const hs_message_hash = 254;

pub const max_plain = 1 << 14;
const max_record = max_plain + 256;

pub const Alert = enum(u8) {
    close_notify = 0,
    unexpected_message = 10,
    bad_record_mac = 20,
    record_overflow = 22,
    handshake_failure = 40,
    illegal_parameter = 47,
    decode_error = 50,
    decrypt_error = 51,
    protocol_version = 70,
    internal_error = 80,
};

/// What the server needs from its owner: the certificate for a name (DER) and its key.
pub const Identity = struct {
    ctx: *anyopaque,
    /// The leaf certificate for `host` (the SNI, or null if the client sent none).
    cert: *const fn (ctx: *anyopaque, host: ?[]const u8) anyerror![]const u8,
    key: Ecdsa.KeyPair,
};

/// A direction's traffic keys.
const Keys = struct {
    suite: Suite,
    secret: [32]u8,
    key: [32]u8,
    iv: [12]u8,
    seq: u64 = 0,

    fn init(suite: Suite, secret: [32]u8) Keys {
        var k: Keys = .{ .suite = suite, .secret = secret, .key = @splat(0), .iv = tls.hkdfExpandLabel(Hkdf, secret, "iv", "", 12) };
        switch (suite) {
            .aes_128_gcm_sha256 => k.key[0..16].* = tls.hkdfExpandLabel(Hkdf, secret, "key", "", 16),
            .chacha20_poly1305_sha256 => k.key = tls.hkdfExpandLabel(Hkdf, secret, "key", "", 32),
        }
        return k;
    }

    fn updated(k: *const Keys) Keys {
        return .init(k.suite, tls.hkdfExpandLabel(Hkdf, k.secret, "traffic upd", "", 32));
    }

    fn nonce(k: *Keys) [12]u8 {
        var n = k.iv;
        var seq: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq, k.seq, .big);
        for (n[4..], seq) |*a, b| a.* ^= b;
        k.seq += 1;
        return n;
    }

    /// Encrypts `m` into `c` (`m.len` bytes) and returns the tag.
    fn seal(k: *Keys, c: []u8, m: []const u8, ad: []const u8) [16]u8 {
        var tag: [16]u8 = undefined;
        const n = k.nonce();
        switch (k.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.encrypt(c, &tag, m, ad, n, k.key[0..16].*),
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.encrypt(c, &tag, m, ad, n, k.key),
        }
        return tag;
    }

    fn open(k: *Keys, m: []u8, c: []const u8, tag: [16]u8, ad: []const u8) !void {
        const n = k.nonce();
        switch (k.suite) {
            .aes_128_gcm_sha256 => try Aes128Gcm.decrypt(m, c, tag, ad, n, k.key[0..16].*),
            .chacha20_poly1305_sha256 => try ChaCha20Poly1305.decrypt(m, c, tag, ad, n, k.key),
        }
    }
};

pub const Error = error{ TlsFailed, OutOfMemory };

pub const Server = struct {
    state: enum { client_hello, client_hello_retried, client_finished, app, closed } = .client_hello,
    suite: Suite = .aes_128_gcm_sha256,
    group: u16 = 0,
    transcript: Sha256 = .init(.{}),
    read: ?Keys = null,
    write: ?Keys = null,
    /// The client's application secret, in use once its Finished checks out.
    client_app: [32]u8 = undefined,
    client_verify: [32]u8 = undefined,
    /// Record bytes not processed yet, and handshake bytes not processed yet.
    in: std.ArrayList(u8) = .empty,
    hs: std.ArrayList(u8) = .empty,
    sent_ccs: bool = false,
    /// The name the client asked for (SNI).
    sni: ?[]u8 = null,
    /// The client sent close_notify.
    peer_closed: bool = false,
    /// What went wrong, for the counters.
    failure: ?Alert = null,

    pub fn deinit(s: *Server, gpa: std.mem.Allocator) void {
        s.in.deinit(gpa);
        s.hs.deinit(gpa);
        if (s.sni) |n| gpa.free(n);
    }

    pub fn established(s: *const Server) bool {
        return s.state == .app;
    }

    /// Takes bytes from the client: replies go to `wire`, its application data to `plain`. On
    /// error.TlsFailed an alert is in `wire` and the connection is over.
    pub fn feed(s: *Server, gpa: std.mem.Allocator, bytes: []const u8, wire: *std.ArrayList(u8), plain: *std.ArrayList(u8), id: Identity, rng: std.Random) Error!void {
        if (s.state == .closed) return;
        try s.in.appendSlice(gpa, bytes);
        var at: usize = 0;
        defer {
            const rest = s.in.items.len - at;
            std.mem.copyForwards(u8, s.in.items[0..rest], s.in.items[at..]);
            s.in.shrinkRetainingCapacity(rest);
        }
        while (s.in.items.len - at >= 5 and s.state != .closed and !s.peer_closed) {
            const h = s.in.items[at..][0..5];
            const len = std.mem.readInt(u16, h[3..5], .big);
            if (len > max_record) return s.fail(gpa, wire, .record_overflow);
            if (s.in.items.len - at < 5 + len) break;
            const rec = s.in.items[at..][0 .. 5 + len];
            at += 5 + len;
            s.handleRecord(gpa, rec, wire, plain, id, rng) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| return s.fail(gpa, wire, alertFor(e)),
            };
        }
    }

    const RecordError = error{ OutOfMemory, Unexpected, BadMac, Decode, Version, Handshake, Illegal, DecryptError, Internal, Overflow };

    fn alertFor(err: RecordError) Alert {
        return switch (err) {
            error.Unexpected => .unexpected_message,
            error.BadMac => .bad_record_mac,
            error.Decode => .decode_error,
            error.Version => .protocol_version,
            error.Handshake => .handshake_failure,
            error.Illegal => .illegal_parameter,
            error.DecryptError => .decrypt_error,
            error.Overflow => .record_overflow,
            error.Internal, error.OutOfMemory => .internal_error,
        };
    }

    fn fail(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), a: Alert) Error {
        s.failure = a;
        s.sendAlert(gpa, wire, a) catch {};
        s.state = .closed;
        return error.TlsFailed;
    }

    fn handleRecord(s: *Server, gpa: std.mem.Allocator, rec: []u8, wire: *std.ArrayList(u8), plain: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        const body = rec[5..];
        switch (rec[0]) {
            content_ccs => {
                // Middlebox compatibility: one byte, during the handshake only.
                if (body.len != 1 or body[0] != 1 or s.state == .app) return error.Unexpected;
            },
            content_alert => {
                if (s.read != null) return error.Unexpected;
                s.peerAlert(body);
            },
            content_handshake => {
                if (s.read != null) return error.Unexpected;
                try s.hs.appendSlice(gpa, body);
                try s.handshake(gpa, wire, id, rng);
            },
            content_data => {
                const k = &(s.read orelse return error.Unexpected);
                if (body.len < 17 or body.len > max_plain + 1 + 16 + 255) return error.Overflow;
                const inner = body[0 .. body.len - 16];
                k.open(inner, inner, body[body.len - 16 ..][0..16].*, rec[0..5]) catch return error.BadMac;
                var n = inner.len;
                while (n > 0 and inner[n - 1] == 0) n -= 1;
                if (n == 0) return error.Unexpected;
                const content = inner[0 .. n - 1];
                switch (inner[n - 1]) {
                    content_handshake => {
                        if (content.len == 0) return error.Unexpected;
                        try s.hs.appendSlice(gpa, content);
                        try s.handshake(gpa, wire, id, rng);
                    },
                    content_data => {
                        if (s.state != .app or s.hs.items.len > 0) return error.Unexpected;
                        try plain.appendSlice(gpa, content);
                    },
                    content_alert => s.peerAlert(content),
                    else => return error.Unexpected,
                }
            },
            else => return error.Unexpected,
        }
    }

    fn peerAlert(s: *Server, body: []const u8) void {
        if (body.len == 2 and body[1] == @intFromEnum(Alert.close_notify)) {
            s.peer_closed = true;
        } else {
            s.state = .closed;
        }
    }

    /// Handles the complete handshake messages in `hs`.
    fn handshake(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        var at: usize = 0;
        defer {
            const rest = s.hs.items.len - at;
            std.mem.copyForwards(u8, s.hs.items[0..rest], s.hs.items[at..]);
            s.hs.shrinkRetainingCapacity(rest);
        }
        while (s.hs.items.len - at >= 4) {
            const len = std.mem.readInt(u24, s.hs.items[at + 1 ..][0..3], .big);
            if (len > 1 << 16) return error.Decode;
            if (s.hs.items.len - at < 4 + len) break;
            const msg = s.hs.items[at..][0 .. 4 + len];
            at += 4 + len;
            switch (s.state) {
                .client_hello, .client_hello_retried => {
                    if (msg[0] != hs_client_hello) return error.Unexpected;
                    try s.clientHello(gpa, msg, wire, id, rng);
                    // The keys change after the ClientHello: nothing may follow it in the record.
                    if (at != s.hs.items.len and s.state == .client_finished) return error.Unexpected;
                },
                .client_finished => {
                    if (msg[0] != hs_finished) return error.Unexpected;
                    if (len != 32 or !std.crypto.timing_safe.eql([32]u8, msg[4..36].*, s.client_verify)) return error.DecryptError;
                    s.read = .init(s.suite, s.client_app);
                    s.state = .app;
                    if (at != s.hs.items.len) return error.Unexpected;
                },
                .app => {
                    if (msg[0] != hs_key_update or len != 1 or msg[4] > 1) return error.Unexpected;
                    s.read = s.read.?.updated();
                    if (msg[4] == 1) {
                        try s.encrypted(gpa, wire, content_handshake, &.{ hs_key_update, 0, 0, 1, 0 });
                        s.write = s.write.?.updated();
                    }
                },
                .closed => return,
            }
        }
    }

    const Hello = struct {
        session_id: []const u8 = "",
        suite: ?Suite = null,
        tls13: bool = false,
        ecdsa: bool = false,
        x25519: ?[]const u8 = null,
        secp256r1: ?[]const u8 = null,
        groups_x25519: bool = false,
        groups_secp256r1: bool = false,
        alpn_http11: bool = false,
        sni: ?[]const u8 = null,
    };

    fn parseHello(msg: []const u8) RecordError!Hello {
        var h: Hello = .{};
        var r: Reader = .{ .b = msg[4..] };
        _ = try r.take(2 + 32); // legacy_version, random
        h.session_id = try r.vec(1);
        if (h.session_id.len > 32) return error.Illegal;
        var suites: Reader = .{ .b = try r.vec(2) };
        while (suites.left() >= 2) {
            const v = try suites.int(u16);
            if (h.suite == null and (v == 0x1301 or v == 0x1303)) h.suite = @enumFromInt(v);
        }
        _ = try r.vec(1); // compression
        if (r.left() == 0) return h; // no extensions: not TLS 1.3
        var exts: Reader = .{ .b = try r.vec(2) };
        while (exts.left() > 0) {
            const t = try exts.int(u16);
            var e: Reader = .{ .b = try exts.vec(2) };
            switch (t) {
                0x0000 => { // server_name
                    var list: Reader = .{ .b = try e.vec(2) };
                    while (list.left() > 0) {
                        const kind = try list.int(u8);
                        const name = try list.vec(2);
                        if (kind == 0 and h.sni == null) h.sni = name;
                    }
                },
                0x000a => { // supported_groups
                    var l: Reader = .{ .b = try e.vec(2) };
                    while (l.left() >= 2) switch (try l.int(u16)) {
                        group_x25519 => h.groups_x25519 = true,
                        group_secp256r1 => h.groups_secp256r1 = true,
                        else => {},
                    };
                },
                0x000d => { // signature_algorithms
                    var l: Reader = .{ .b = try e.vec(2) };
                    while (l.left() >= 2) {
                        if (try l.int(u16) == sig_ecdsa_secp256r1_sha256) h.ecdsa = true;
                    }
                },
                0x0010 => { // application_layer_protocol_negotiation
                    var l: Reader = .{ .b = try e.vec(2) };
                    while (l.left() > 0) {
                        if (std.mem.eql(u8, try l.vec(1), "http/1.1")) h.alpn_http11 = true;
                    }
                },
                0x002b => { // supported_versions
                    var l: Reader = .{ .b = try e.vec(1) };
                    while (l.left() >= 2) {
                        if (try l.int(u16) == 0x0304) h.tls13 = true;
                    }
                },
                0x0033 => { // key_share
                    var l: Reader = .{ .b = try e.vec(2) };
                    while (l.left() > 0) {
                        const group = try l.int(u16);
                        const key = try l.vec(2);
                        if (group == group_x25519 and key.len == 32 and h.x25519 == null) h.x25519 = key;
                        if (group == group_secp256r1 and key.len == 65 and h.secp256r1 == null) h.secp256r1 = key;
                    }
                },
                else => {},
            }
        }
        return h;
    }

    fn clientHello(s: *Server, gpa: std.mem.Allocator, msg: []const u8, wire: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        const h = try parseHello(msg);
        if (!h.tls13) return error.Version;
        const suite = h.suite orelse return error.Handshake;
        if (!h.ecdsa) return error.Handshake;
        const retried = s.state == .client_hello_retried;
        if (retried and suite != s.suite) return error.Illegal;
        s.suite = suite;

        // The key share: x25519 first, then secp256r1; without one, a HelloRetryRequest.
        var group: u16 = 0;
        if (h.x25519 != null and (!retried or s.group == group_x25519)) {
            group = group_x25519;
        } else if (h.secp256r1 != null and (!retried or s.group == group_secp256r1)) {
            group = group_secp256r1;
        } else if (retried) {
            return error.Illegal;
        } else if (h.groups_x25519 or h.groups_secp256r1) {
            s.group = if (h.groups_x25519) group_x25519 else group_secp256r1;
            // The transcript starts over with the ClientHello's hash in its place.
            var ch1: [32]u8 = undefined;
            Sha256.hash(msg, &ch1, .{});
            s.transcript = .init(.{});
            s.transcript.update(&.{ hs_message_hash, 0, 0, 32 });
            s.transcript.update(&ch1);
            var hrr: [128]u8 = undefined;
            var w: Writer = .{ .b = &hrr };
            const m = w.begin(hs_server_hello);
            w.bytes(&.{ 3, 3 });
            w.bytes(&tls.hello_retry_request_sequence);
            w.vec1(h.session_id);
            w.int(u16, @intFromEnum(suite));
            w.bytes(&.{0});
            w.int(u16, 12);
            w.bytes(&.{ 0x00, 0x2b, 0x00, 0x02, 0x03, 0x04 });
            w.bytes(&.{ 0x00, 0x33, 0x00, 0x02 });
            w.int(u16, s.group);
            w.end3(m);
            s.transcript.update(w.done());
            try plainRecord(gpa, wire, content_handshake, w.done());
            try s.ccs(gpa, wire, h.session_id);
            s.state = .client_hello_retried;
            return;
        } else return error.Handshake;
        s.group = group;
        s.transcript.update(msg);

        // Our share and the shared secret.
        var seed: [32]u8 = undefined;
        rng.bytes(&seed);
        var share_buf: [65]u8 = undefined;
        var share: []const u8 = undefined;
        var shared: [32]u8 = undefined;
        if (group == group_x25519) {
            const kp = X25519.KeyPair.generateDeterministic(seed) catch return error.Internal;
            share_buf[0..32].* = kp.public_key;
            share = share_buf[0..32];
            shared = X25519.scalarmult(kp.secret_key, h.x25519.?[0..32].*) catch return error.Illegal;
        } else {
            const kp = Ecdsa.KeyPair.generateDeterministic(seed) catch return error.Internal;
            share_buf = kp.public_key.toUncompressedSec1();
            share = &share_buf;
            const peer = P256.fromSec1(h.secp256r1.?) catch return error.Illegal;
            const p = peer.mul(kp.secret_key.toBytes(), .big) catch return error.Illegal;
            shared = p.affineCoordinates().x.toBytes(.big);
        }

        // ServerHello, in the clear.
        var sh: [256]u8 = undefined;
        var w: Writer = .{ .b = &sh };
        const m = w.begin(hs_server_hello);
        w.bytes(&.{ 3, 3 });
        var random: [32]u8 = undefined;
        rng.bytes(&random);
        w.bytes(&random);
        w.vec1(h.session_id);
        w.int(u16, @intFromEnum(suite));
        w.bytes(&.{0});
        w.int(u16, @intCast(6 + 8 + share.len));
        w.bytes(&.{ 0x00, 0x2b, 0x00, 0x02, 0x03, 0x04 });
        w.bytes(&.{ 0x00, 0x33 });
        w.int(u16, @intCast(4 + share.len));
        w.int(u16, group);
        w.int(u16, @intCast(share.len));
        w.bytes(share);
        w.end3(m);
        s.transcript.update(w.done());
        try plainRecord(gpa, wire, content_handshake, w.done());
        try s.ccs(gpa, wire, h.session_id);

        // The handshake keys.
        const zeros: [32]u8 = @splat(0);
        const early = Hkdf.extract(&.{0}, &zeros);
        const empty = tls.emptyHash(Sha256);
        const hs_secret = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, early, "derived", &empty, 32), &shared);
        var th = s.transcriptHash();
        const client_hs = tls.hkdfExpandLabel(Hkdf, hs_secret, "c hs traffic", &th, 32);
        const server_hs = tls.hkdfExpandLabel(Hkdf, hs_secret, "s hs traffic", &th, 32);
        const master = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, hs_secret, "derived", &empty, 32), &zeros);
        s.write = .init(suite, server_hs);
        s.read = .init(suite, client_hs);

        // EncryptedExtensions, Certificate, CertificateVerify, Finished.
        if (h.sni) |n| {
            if (n.len > 0 and n.len <= 253) s.sni = try gpa.dupe(u8, n);
        }
        const cert = id.cert(id.ctx, s.sni) catch return error.Internal;
        var flight: std.ArrayList(u8) = .empty;
        defer flight.deinit(gpa);
        try flight.ensureTotalCapacity(gpa, cert.len + 512);
        var start = flight.items.len;
        if (h.alpn_http11) {
            flight.appendSliceAssumeCapacity(&.{ hs_encrypted_extensions, 0, 0, 2 + 4 + 2 + 9, 0, 4 + 2 + 9, 0x00, 0x10, 0, 2 + 9, 0, 9, 8 });
            flight.appendSliceAssumeCapacity("http/1.1");
        } else flight.appendSliceAssumeCapacity(&.{ hs_encrypted_extensions, 0, 0, 2, 0, 0 });
        s.transcript.update(flight.items[start..]);

        start = flight.items.len;
        var head: [13]u8 = undefined;
        head[0] = hs_certificate;
        std.mem.writeInt(u24, head[1..4], @intCast(1 + 3 + 3 + cert.len + 2), .big);
        head[4] = 0; // no context
        std.mem.writeInt(u24, head[5..8], @intCast(3 + cert.len + 2), .big);
        std.mem.writeInt(u24, head[8..11], @intCast(cert.len), .big);
        flight.appendSliceAssumeCapacity(head[0..11]);
        flight.appendSliceAssumeCapacity(cert);
        flight.appendSliceAssumeCapacity(&.{ 0, 0 }); // no extensions
        s.transcript.update(flight.items[start..]);

        th = s.transcriptHash();
        const context = "TLS 1.3, server CertificateVerify";
        var signed: [64 + context.len + 1 + 32]u8 = undefined;
        @memset(signed[0..64], 0x20);
        @memcpy(signed[64..][0..context.len], context);
        signed[64 + context.len] = 0;
        signed[64 + context.len + 1 ..].* = th;
        var noise: [32]u8 = undefined;
        rng.bytes(&noise);
        const sig = id.key.sign(&signed, noise) catch return error.Internal;
        var der: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const sig_der = sig.toDer(&der);
        start = flight.items.len;
        flight.appendSliceAssumeCapacity(&.{hs_certificate_verify});
        var l: [3]u8 = undefined;
        std.mem.writeInt(u24, &l, @intCast(4 + sig_der.len), .big);
        flight.appendSliceAssumeCapacity(&l);
        flight.appendSliceAssumeCapacity(&.{ 0x04, 0x03, 0, @intCast(sig_der.len) });
        flight.appendSliceAssumeCapacity(sig_der);
        s.transcript.update(flight.items[start..]);

        th = s.transcriptHash();
        const server_finished = tls.hmac(Hmac, &th, tls.hkdfExpandLabel(Hkdf, server_hs, "finished", "", 32));
        start = flight.items.len;
        flight.appendSliceAssumeCapacity(&.{ hs_finished, 0, 0, 32 });
        flight.appendSliceAssumeCapacity(&server_finished);
        s.transcript.update(flight.items[start..]);
        try s.encrypted(gpa, wire, content_handshake, flight.items);

        // The application keys, and what the client's Finished must say.
        th = s.transcriptHash();
        s.client_app = tls.hkdfExpandLabel(Hkdf, master, "c ap traffic", &th, 32);
        s.write = .init(suite, tls.hkdfExpandLabel(Hkdf, master, "s ap traffic", &th, 32));
        s.client_verify = tls.hmac(Hmac, &th, tls.hkdfExpandLabel(Hkdf, client_hs, "finished", "", 32));
        s.state = .client_finished;
    }

    fn transcriptHash(s: *const Server) [32]u8 {
        var t = s.transcript;
        return t.finalResult();
    }

    fn ccs(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), session_id: []const u8) !void {
        if (s.sent_ccs or session_id.len == 0) return;
        s.sent_ccs = true;
        try wire.appendSlice(gpa, &.{ content_ccs, 3, 3, 0, 1, 1 });
    }

    /// Encrypts `data` of content type `inner` into records.
    fn encrypted(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), inner: u8, data: []const u8) !void {
        const k = &s.write.?;
        var rest = data;
        while (true) {
            const n = @min(rest.len, max_plain);
            const len = n + 1 + 16;
            const at = wire.items.len;
            try wire.resize(gpa, at + 5 + len);
            const rec = wire.items[at..];
            rec[0..5].* = .{ content_data, 3, 3, @intCast(len >> 8), @intCast(len & 0xff) };
            const body = rec[5..];
            @memcpy(body[0..n], rest[0..n]);
            body[n] = inner;
            const tag = k.seal(body[0 .. n + 1], body[0 .. n + 1], rec[0..5]);
            body[n + 1 ..][0..16].* = tag;
            rest = rest[n..];
            if (rest.len == 0) break;
        }
    }

    /// Application data to the client (once established).
    pub fn writeData(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), data: []const u8) !void {
        std.debug.assert(s.state == .app);
        if (data.len > 0) try s.encrypted(gpa, wire, content_data, data);
    }

    /// The end of what goes to the client: close_notify.
    pub fn close(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8)) !void {
        if (s.state == .closed) return;
        try s.sendAlert(gpa, wire, .close_notify);
        s.state = .closed;
    }

    fn sendAlert(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), a: Alert) !void {
        const level: u8 = if (a == .close_notify) 1 else 2;
        if (s.write != null) {
            try s.encrypted(gpa, wire, content_alert, &.{ level, @intFromEnum(a) });
        } else {
            try plainRecord(gpa, wire, content_alert, &.{ level, @intFromEnum(a) });
        }
    }
};

fn plainRecord(gpa: std.mem.Allocator, wire: *std.ArrayList(u8), content: u8, data: []const u8) !void {
    try wire.appendSlice(gpa, &.{ content, 3, 3, @intCast(data.len >> 8), @intCast(data.len & 0xff) });
    try wire.appendSlice(gpa, data);
}

const Reader = struct {
    b: []const u8,

    fn left(r: *const Reader) usize {
        return r.b.len;
    }

    fn take(r: *Reader, n: usize) error{Decode}![]const u8 {
        if (r.b.len < n) return error.Decode;
        const out = r.b[0..n];
        r.b = r.b[n..];
        return out;
    }

    fn int(r: *Reader, comptime T: type) error{Decode}!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    /// A vector with a `len_bytes`-byte length.
    fn vec(r: *Reader, comptime len_bytes: usize) error{Decode}![]const u8 {
        const n = try r.int(std.meta.Int(.unsigned, 8 * len_bytes));
        return r.take(n);
    }
};

const Writer = struct {
    b: []u8,
    len: usize = 0,

    fn bytes(w: *Writer, x: []const u8) void {
        @memcpy(w.b[w.len..][0..x.len], x);
        w.len += x.len;
    }

    fn int(w: *Writer, comptime T: type, v: T) void {
        std.mem.writeInt(T, w.b[w.len..][0..@sizeOf(T)], v, .big);
        w.len += @sizeOf(T);
    }

    fn vec1(w: *Writer, x: []const u8) void {
        w.int(u8, @intCast(x.len));
        w.bytes(x);
    }

    /// A handshake message's type and room for its length.
    fn begin(w: *Writer, t: u8) usize {
        const at = w.len;
        w.bytes(&.{ t, 0, 0, 0 });
        return at;
    }

    fn end3(w: *Writer, at: usize) void {
        std.mem.writeInt(u24, w.b[at + 1 ..][0..3], @intCast(w.len - at - 4), .big);
    }

    fn done(w: *const Writer) []u8 {
        return w.b[0..w.len];
    }
};

// The handshake against a real TLS 1.3 client is tested in test/node/fetch.mjs (node's OpenSSL);
// these check what can be checked without one.

const testing = std.testing;

const TestId = struct {
    var cert: [8]u8 = .{ 0x30, 6, 1, 2, 3, 4, 5, 6 };
    var asked: ?[]const u8 = null;

    fn get(_: *anyopaque, host: ?[]const u8) anyerror![]const u8 {
        asked = host;
        return &cert;
    }
};

fn testIdentity() Identity {
    return .{ .ctx = undefined, .cert = TestId.get, .key = Ecdsa.KeyPair.generateDeterministic(@splat(9)) catch unreachable };
}

fn clientHello(buf: []u8, versions: []const u8, groups: []const u8, shares: []const u8) []u8 {
    var w: Writer = .{ .b = buf };
    w.bytes(&.{ content_handshake, 3, 1, 0, 0 });
    const m = w.begin(hs_client_hello);
    w.bytes(&.{ 3, 3 });
    w.bytes(&@as([32]u8, @splat(7)));
    w.vec1(&@as([32]u8, @splat(1)));
    w.bytes(&.{ 0, 4, 0x13, 0x02, 0x13, 0x03, 1, 0 });
    const exts = w.len;
    w.int(u16, 0);
    w.bytes(&.{ 0, 0 }); // server_name
    w.int(u16, 2 + 3 + 8);
    w.int(u16, 3 + 8);
    w.bytes(&.{0});
    w.int(u16, 8);
    w.bytes("a.test.x");
    w.bytes(&.{ 0x00, 0x2b });
    w.int(u16, @intCast(1 + versions.len));
    w.vec1(versions);
    w.bytes(&.{ 0x00, 0x0d, 0, 4, 0, 2, 0x04, 0x03 });
    w.bytes(&.{ 0x00, 0x0a });
    w.int(u16, @intCast(2 + groups.len));
    w.int(u16, @intCast(groups.len));
    w.bytes(groups);
    w.bytes(&.{ 0x00, 0x33 });
    w.int(u16, @intCast(2 + shares.len));
    w.int(u16, @intCast(shares.len));
    w.bytes(shares);
    std.mem.writeInt(u16, w.b[exts..][0..2], @intCast(w.len - exts - 2), .big);
    w.end3(m);
    std.mem.writeInt(u16, w.b[3..5], @intCast(w.len - 5), .big);
    return w.done();
}

test "a TLS 1.2-only client gets protocol_version" {
    var s: Server = .{};
    defer s.deinit(testing.allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    var buf: [512]u8 = undefined;
    const ch = clientHello(&buf, &.{ 3, 3 }, &.{ 0, 0x1d }, &.{});
    try testing.expectError(error.TlsFailed, s.feed(testing.allocator, ch, &wire, &plain, testIdentity(), prng.random()));
    try testing.expectEqualSlices(u8, &.{ content_alert, 3, 3, 0, 2, 2, 70 }, wire.items);
}

test "a ClientHello without a usable share gets a HelloRetryRequest; then the handshake" {
    var s: Server = .{};
    defer s.deinit(testing.allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    var buf: [512]u8 = undefined;
    // Byte by byte, to check the reassembly.
    const ch = clientHello(&buf, &.{ 3, 4 }, &.{ 0, 0x1d }, &.{});
    for (ch) |b| try s.feed(testing.allocator, &.{b}, &wire, &plain, testIdentity(), prng.random());
    try testing.expectEqual(.client_hello_retried, s.state);
    try testing.expectEqual(@as(u8, content_handshake), wire.items[0]);
    try testing.expectEqualSlices(u8, &tls.hello_retry_request_sequence, wire.items[5 + 6 ..][0..32]);
    try testing.expectEqualSlices(u8, &.{ content_ccs, 3, 3, 0, 1, 1 }, wire.items[wire.items.len - 6 ..]);
    wire.clearRetainingCapacity();
    // The second ClientHello with an x25519 share.
    const kp = try X25519.KeyPair.generateDeterministic(@splat(4));
    var share: [36]u8 = undefined;
    share[0..4].* = .{ 0, 0x1d, 0, 32 };
    share[4..].* = kp.public_key;
    const ch2 = clientHello(&buf, &.{ 3, 4 }, &.{ 0, 0x1d }, &share);
    try s.feed(testing.allocator, ch2, &wire, &plain, testIdentity(), prng.random());
    try testing.expectEqual(.client_finished, s.state);
    try testing.expectEqualStrings("a.test.x", TestId.asked.?);
    try testing.expectEqual(Suite.chacha20_poly1305_sha256, s.suite);
    // ServerHello in the clear, then encrypted records.
    try testing.expectEqual(@as(u8, content_handshake), wire.items[0]);
    const sh_len = std.mem.readInt(u16, wire.items[3..5], .big);
    try testing.expectEqual(@as(u8, content_data), wire.items[5 + sh_len]);
    // A wrong Finished is a decrypt_error.
    var fin: [4 + 32 + 1 + 16 + 5]u8 = undefined;
    fin[0..5].* = .{ content_data, 3, 3, 0, 4 + 32 + 1 + 16 };
    var k = s.read.?;
    var inner: [37]u8 = undefined;
    inner[0..4].* = .{ hs_finished, 0, 0, 32 };
    @memset(inner[4..36], 0);
    inner[36] = content_handshake;
    const tag = k.seal(fin[5..][0..37], &inner, fin[0..5]);
    fin[5 + 37 ..][0..16].* = tag;
    wire.clearRetainingCapacity();
    try testing.expectError(error.TlsFailed, s.feed(testing.allocator, &fin, &wire, &plain, testIdentity(), prng.random()));
    try testing.expectEqual(Alert.decrypt_error, s.failure.?);
}
