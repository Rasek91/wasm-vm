//! A TLS server (TLS 1.3, RFC 8446, and TLS 1.2, RFC 5246) for the fetch network: the guest's TLS
//! connections end in the page, so the requests inside can go to fetch(). The certificate is a
//! leaf for the name the client asked for (SNI), issued by the page's CA (x509.zig), which the
//! guest trusts.
//!
//! TLS 1.3 when the client offers it: TLS_CHACHA20_POLY1305_SHA256 and TLS_AES_128_GCM_SHA256,
//! whichever the client lists first; key exchange with x25519 or secp256r1, with a
//! HelloRetryRequest when the client sent no share for either but supports one;
//! ecdsa_secp256r1_sha256 signatures; ALPN http/1.1; the middlebox-compatibility
//! ChangeCipherSpec; KeyUpdate both ways.
//!
//! TLS 1.2 for clients that offer nothing newer (busybox's own TLS, older libraries), with the
//! downgrade sentinel in ServerHello.random: ECDHE (x25519 or secp256r1) with the same ECDSA
//! certificate, and AEAD suites only, the client's first of
//! TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, _AES_256_GCM_SHA384 and _CHACHA20_POLY1305_SHA256 (no
//! CBC, no RSA key exchange: handshake_failure); the extended master secret when the client offers
//! it (busybox's TLS doesn't, so it isn't required: with no resumption, no renegotiation and no
//! client certificates there's nothing for the triple handshake to attack); secure renegotiation
//! signalled (RFC 5746) and renegotiation refused (a no_renegotiation warning); TLS_FALLBACK_SCSV
//! gets inappropriate_fallback. Each handshake message in a record of its own (busybox reads a
//! record as one message).
//!
//! Not: PSK, session IDs and tickets (every connection is a full handshake), 0-RTT, client
//! certificates, record padding, TLS 1.1 and older (protocol_version).
//!
//! No I/O: `feed` takes what the client sent and appends what goes back to it (`wire`) and the
//! application data it sent (`plain`); `write` encrypts application data.

const std = @import("std");
const tls = std.crypto.tls;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Hmac384 = std.crypto.auth.hmac.sha2.HmacSha384;
const X25519 = std.crypto.dh.X25519;
const P256 = std.crypto.ecc.P256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const ChaCha20Poly1305 = std.crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const Version = enum { tls13, tls12 };

pub const Suite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    chacha20_poly1305_sha256 = 0x1303,
    // TLS 1.2
    ecdhe_ecdsa_aes_128_gcm_sha256 = 0xc02b,
    ecdhe_ecdsa_aes_256_gcm_sha384 = 0xc02c,
    ecdhe_ecdsa_chacha20_poly1305_sha256 = 0xcca9,

    fn aead(suite: Suite) Aead {
        return switch (suite) {
            .aes_128_gcm_sha256, .ecdhe_ecdsa_aes_128_gcm_sha256 => .aes_128_gcm,
            .ecdhe_ecdsa_aes_256_gcm_sha384 => .aes_256_gcm,
            .chacha20_poly1305_sha256, .ecdhe_ecdsa_chacha20_poly1305_sha256 => .chacha20_poly1305,
        };
    }
};

const Aead = enum { aes_128_gcm, aes_256_gcm, chacha20_poly1305 };

const group_x25519 = 0x001d;
const group_secp256r1 = 0x0017;
const sig_ecdsa_secp256r1_sha256 = 0x0403;
const scsv_renegotiation = 0x00ff;
const scsv_fallback = 0x5600;
/// The last 8 bytes of ServerHello.random when a TLS 1.3 server negotiates TLS 1.2 (RFC 8446 4.1.3).
const downgrade_tls12 = "DOWNGRD\x01";

const content_ccs = 20;
const content_alert = 21;
const content_handshake = 22;
const content_data = 23;

const hs_client_hello = 1;
const hs_server_hello = 2;
const hs_encrypted_extensions = 8;
const hs_certificate = 11;
const hs_server_key_exchange = 12;
const hs_server_hello_done = 14;
const hs_certificate_verify = 15;
const hs_client_key_exchange = 16;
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
    inappropriate_fallback = 86,
    no_renegotiation = 100,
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
    aead: Aead,
    /// TLS 1.3: the traffic secret (for KeyUpdate).
    secret: [32]u8 = undefined,
    key: [32]u8 = @splat(0),
    /// The nonce is this with the sequence number xor-ed into its end. TLS 1.2 AES-GCM: 4 bytes
    /// of salt and zeros, so ours is salt + sequence number (what goes into a record explicitly).
    iv: [12]u8 = @splat(0),
    seq: u64 = 0,
    /// TLS 1.2 records: the header in the additional data, AES-GCM with an explicit nonce.
    tls12: bool = false,

    fn init(suite: Suite, secret: [32]u8) Keys {
        var k: Keys = .{ .aead = suite.aead(), .secret = secret, .iv = tls.hkdfExpandLabel(Hkdf, secret, "iv", "", 12) };
        switch (k.aead) {
            .aes_128_gcm => k.key[0..16].* = tls.hkdfExpandLabel(Hkdf, secret, "key", "", 16),
            .aes_256_gcm, .chacha20_poly1305 => k.key = tls.hkdfExpandLabel(Hkdf, secret, "key", "", 32),
        }
        return k;
    }

    fn init12(aead: Aead, key: []const u8, iv: []const u8) Keys {
        var k: Keys = .{ .aead = aead, .tls12 = true };
        @memcpy(k.key[0..key.len], key);
        @memcpy(k.iv[0..iv.len], iv);
        return k;
    }

    /// TLS 1.2: the bytes of the nonce in each record (AES-GCM).
    fn explicit(k: *const Keys) usize {
        return if (k.tls12 and k.aead != .chacha20_poly1305) 8 else 0;
    }

    fn updated(k: *const Keys) Keys {
        const suite: Suite = if (k.aead == .aes_128_gcm) .aes_128_gcm_sha256 else .chacha20_poly1305_sha256;
        return .init(suite, tls.hkdfExpandLabel(Hkdf, k.secret, "traffic upd", "", 32));
    }

    fn nonce(k: *Keys) [12]u8 {
        var n = k.iv;
        var seq: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq, k.seq, .big);
        for (n[4..], seq) |*a, b| a.* ^= b;
        k.seq += 1;
        return n;
    }

    /// Encrypts `m` into `c` (`m.len` bytes) with the next nonce and returns the tag.
    fn seal(k: *Keys, c: []u8, m: []const u8, ad: []const u8) [16]u8 {
        return k.sealWith(c, m, ad, k.nonce());
    }

    fn sealWith(k: *const Keys, c: []u8, m: []const u8, ad: []const u8, n: [12]u8) [16]u8 {
        var tag: [16]u8 = undefined;
        switch (k.aead) {
            .aes_128_gcm => Aes128Gcm.encrypt(c, &tag, m, ad, n, k.key[0..16].*),
            .aes_256_gcm => Aes256Gcm.encrypt(c, &tag, m, ad, n, k.key),
            .chacha20_poly1305 => ChaCha20Poly1305.encrypt(c, &tag, m, ad, n, k.key),
        }
        return tag;
    }

    fn open(k: *Keys, m: []u8, c: []const u8, tag: [16]u8, ad: []const u8) !void {
        return k.openWith(m, c, tag, ad, k.nonce());
    }

    fn openWith(k: *const Keys, m: []u8, c: []const u8, tag: [16]u8, ad: []const u8, n: [12]u8) !void {
        switch (k.aead) {
            .aes_128_gcm => try Aes128Gcm.decrypt(m, c, tag, ad, n, k.key[0..16].*),
            .aes_256_gcm => try Aes256Gcm.decrypt(m, c, tag, ad, n, k.key),
            .chacha20_poly1305 => try ChaCha20Poly1305.decrypt(m, c, tag, ad, n, k.key),
        }
    }
};

pub const Error = error{ TlsFailed, OutOfMemory };

pub const Server = struct {
    state: enum { client_hello, client_hello_retried, client_key_exchange, client_ccs, client_finished, app, closed } = .client_hello,
    version: Version = .tls13,
    suite: Suite = .aes_128_gcm_sha256,
    group: u16 = 0,
    transcript: Sha256 = .init(.{}),
    read: ?Keys = null,
    write: ?Keys = null,
    /// TLS 1.3: the client's application secret, in use once its Finished checks out.
    client_app: [32]u8 = undefined,
    client_verify: [32]u8 = undefined,
    /// TLS 1.2: the handshake's state between ServerHelloDone and the Finished messages.
    tls12: *Tls12 = undefined,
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

    const Tls12 = struct {
        /// The transcript for AES-256-GCM-SHA384 (`transcript` for the others).
        transcript384: Sha384 = .init(.{}),
        sha384: bool,
        ems: bool,
        client_random: [32]u8,
        server_random: [32]u8,
        /// Our key share's seed.
        seed: [32]u8,
        master: [48]u8 = undefined,
        /// The keys after the ChangeCipherSpecs.
        client_keys: Keys = undefined,
        server_keys: Keys = undefined,
    };

    pub fn deinit(s: *Server, gpa: std.mem.Allocator) void {
        s.in.deinit(gpa);
        s.hs.deinit(gpa);
        if (s.sni) |n| gpa.free(n);
        if (s.version == .tls12) gpa.destroy(s.tls12);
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

    const RecordError = error{ OutOfMemory, Unexpected, BadMac, Decode, Version, Handshake, Illegal, DecryptError, Internal, Overflow, Fallback };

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
            error.Fallback => .inappropriate_fallback,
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
        if (s.version == .tls12 and s.read != null) return s.handleRecord12(gpa, rec, wire, plain, id, rng);
        switch (rec[0]) {
            content_ccs => {
                if (body.len != 1 or body[0] != 1) return error.Unexpected;
                if (s.version == .tls12) {
                    // The client's keys from here on; its Finished must come next.
                    if (s.state != .client_ccs or s.hs.items.len > 0) return error.Unexpected;
                    s.read = s.tls12.client_keys;
                    s.state = .client_finished;
                } else {
                    // Middlebox compatibility: during the handshake only.
                    if (s.state == .app) return error.Unexpected;
                }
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

    /// A TLS 1.2 record after the client's ChangeCipherSpec: encrypted, its type in the header.
    fn handleRecord12(s: *Server, gpa: std.mem.Allocator, rec: []u8, wire: *std.ArrayList(u8), plain: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        const k = &s.read.?;
        const body = rec[5..];
        const explicit = k.explicit();
        if (body.len < explicit + 16) return error.BadMac;
        const len = body.len - explicit - 16;
        if (len > max_plain) return error.Overflow;
        var ad: [13]u8 = undefined;
        std.mem.writeInt(u64, ad[0..8], k.seq, .big);
        ad[8..11].* = rec[0..3].*;
        std.mem.writeInt(u16, ad[11..13], @intCast(len), .big);
        var n = k.nonce();
        if (explicit > 0) n[4..12].* = body[0..8].*;
        const content = body[explicit..][0..len];
        k.openWith(content, content, body[explicit + len ..][0..16].*, &ad, n) catch return error.BadMac;
        switch (rec[0]) {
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
                    // The keys change after the ClientHello (TLS 1.3), or the client waits for
                    // ours (TLS 1.2): nothing may follow it in the record.
                    if (at != s.hs.items.len and s.state != .client_hello_retried) return error.Unexpected;
                },
                .client_key_exchange => {
                    if (msg[0] != hs_client_key_exchange) return error.Unexpected;
                    try s.clientKeyExchange(msg);
                    // A ChangeCipherSpec comes next.
                    if (at != s.hs.items.len) return error.Unexpected;
                },
                .client_ccs => return error.Unexpected,
                .client_finished => {
                    if (msg[0] != hs_finished) return error.Unexpected;
                    if (s.version == .tls12) {
                        try s.clientFinished12(gpa, msg, wire);
                    } else {
                        if (len != 32 or !std.crypto.timing_safe.eql([32]u8, msg[4..36].*, s.client_verify)) return error.DecryptError;
                        s.read = .init(s.suite, s.client_app);
                    }
                    s.state = .app;
                    if (at != s.hs.items.len) return error.Unexpected;
                },
                .app => if (s.version == .tls12) {
                    // No renegotiation: a warning, and the connection goes on as it was.
                    if (msg[0] != hs_client_hello) return error.Unexpected;
                    try s.sendAlert(gpa, wire, .no_renegotiation);
                } else {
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
        legacy_version: u16 = 0,
        random: [32]u8 = undefined,
        session_id: []const u8 = "",
        suite: ?Suite = null,
        suite12: ?Suite = null,
        versions: bool = false,
        tls13: bool = false,
        tls12: bool = false,
        ecdsa: bool = false,
        x25519: ?[]const u8 = null,
        secp256r1: ?[]const u8 = null,
        groups: bool = false,
        groups_x25519: bool = false,
        groups_secp256r1: bool = false,
        point_formats: ?bool = null,
        alpn_http11: bool = false,
        sni: ?[]const u8 = null,
        ems: bool = false,
        renegotiation: bool = false,
        renegotiation_info: ?[]const u8 = null,
        fallback: bool = false,
    };

    fn parseHello(msg: []const u8) RecordError!Hello {
        var h: Hello = .{};
        var r: Reader = .{ .b = msg[4..] };
        h.legacy_version = try r.int(u16);
        h.random = (try r.take(32))[0..32].*;
        h.session_id = try r.vec(1);
        if (h.session_id.len > 32) return error.Illegal;
        var suites: Reader = .{ .b = try r.vec(2) };
        while (suites.left() >= 2) switch (try suites.int(u16)) {
            0x1301, 0x1303 => |v| if (h.suite == null) {
                h.suite = @enumFromInt(v);
            },
            0xc02b, 0xc02c, 0xcca9 => |v| if (h.suite12 == null) {
                h.suite12 = @enumFromInt(v);
            },
            scsv_renegotiation => h.renegotiation = true,
            scsv_fallback => h.fallback = true,
            else => {},
        };
        _ = try r.vec(1); // compression
        if (r.left() == 0) return h; // no extensions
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
                    h.groups = true;
                    var l: Reader = .{ .b = try e.vec(2) };
                    while (l.left() >= 2) switch (try l.int(u16)) {
                        group_x25519 => h.groups_x25519 = true,
                        group_secp256r1 => h.groups_secp256r1 = true,
                        else => {},
                    };
                },
                0x000b => { // ec_point_formats
                    h.point_formats = std.mem.indexOfScalar(u8, try e.vec(1), 0) != null;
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
                0x0017 => { // extended_master_secret
                    if (e.left() != 0) return error.Decode;
                    h.ems = true;
                },
                0x002b => { // supported_versions
                    h.versions = true;
                    var l: Reader = .{ .b = try e.vec(1) };
                    while (l.left() >= 2) switch (try l.int(u16)) {
                        0x0304 => h.tls13 = true,
                        0x0303 => h.tls12 = true,
                        else => {},
                    };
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
                0xff01 => { // renegotiation_info
                    h.renegotiation_info = e.b;
                },
                else => {},
            }
        }
        return h;
    }

    fn clientHello(s: *Server, gpa: std.mem.Allocator, msg: []const u8, wire: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        const h = try parseHello(msg);
        if (h.tls13) return s.clientHello13(gpa, msg, &h, wire, id, rng);
        // After a HelloRetryRequest the client is doing TLS 1.3.
        if (s.state == .client_hello_retried) return error.Illegal;
        // TLS 1.2: in supported_versions, or (without that) the legacy version.
        if (!(if (h.versions) h.tls12 else h.legacy_version >= 0x0303)) return error.Version;
        return s.clientHello12(gpa, msg, &h, wire, id, rng);
    }

    fn clientHello13(s: *Server, gpa: std.mem.Allocator, msg: []const u8, h: *const Hello, wire: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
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
        const share = try keyShare(group, seed, &share_buf);
        const shared = try sharedSecret(group, seed, if (group == group_x25519) h.x25519.? else h.secp256r1.?);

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
        const cert = try s.certificate(gpa, h, id);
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
        var der: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const sig_der = try sign(id, &signed, rng, &der);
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

    /// TLS 1.2: ServerHello, Certificate, ServerKeyExchange and ServerHelloDone, each in a record.
    fn clientHello12(s: *Server, gpa: std.mem.Allocator, msg: []const u8, h: *const Hello, wire: *std.ArrayList(u8), id: Identity, rng: std.Random) RecordError!void {
        // The client could do better than TLS 1.2 and retried with less: something in between
        // got in the way of the first try (RFC 7507).
        if (h.fallback) return error.Fallback;
        const suite = h.suite12 orelse return error.Handshake;
        if (!h.ecdsa) return error.Handshake;
        if (h.point_formats == false) return error.Illegal;
        // The certificate's key is on secp256r1, so the client must take that (RFC 8422 5.1;
        // no supported_groups: any group will do); the key exchange x25519 if it can.
        if (h.groups and !h.groups_secp256r1) return error.Handshake;
        const group: u16 = if (h.groups_x25519) group_x25519 else group_secp256r1;
        // A first handshake's renegotiation_info is empty (RFC 5746 3.6).
        if (h.renegotiation_info) |r| if (!std.mem.eql(u8, r, &.{0})) return error.Handshake;

        const t = try gpa.create(Tls12);
        s.version = .tls12;
        s.tls12 = t;
        s.suite = suite;
        s.group = group;
        t.* = .{ .sha384 = suite == .ecdhe_ecdsa_aes_256_gcm_sha384, .ems = h.ems, .client_random = h.random, .server_random = undefined, .seed = undefined };
        rng.bytes(t.server_random[0..24]);
        t.server_random[24..].* = downgrade_tls12.*;
        rng.bytes(&t.seed);
        s.hash(msg);

        // ServerHello: no session ID (nothing to resume), and the extensions the client asked for.
        var buf: [256]u8 = undefined;
        var w: Writer = .{ .b = &buf };
        var m = w.begin(hs_server_hello);
        w.bytes(&.{ 3, 3 });
        w.bytes(&t.server_random);
        w.vec1("");
        w.int(u16, @intFromEnum(suite));
        w.bytes(&.{0});
        const exts = w.len;
        w.int(u16, 0);
        if (h.renegotiation or h.renegotiation_info != null) w.bytes(&.{ 0xff, 0x01, 0, 1, 0 });
        if (h.ems) w.bytes(&.{ 0x00, 0x17, 0, 0 });
        if (h.point_formats != null) w.bytes(&.{ 0x00, 0x0b, 0, 2, 1, 0 });
        if (h.alpn_http11) {
            w.bytes(&.{ 0x00, 0x10, 0, 2 + 9, 0, 9, 8 });
            w.bytes("http/1.1");
        }
        if (w.len == exts + 2) {
            w.len = exts;
        } else std.mem.writeInt(u16, buf[exts..][0..2], @intCast(w.len - exts - 2), .big);
        w.end3(m);
        try s.handshakeRecord(gpa, wire, w.done());

        // Certificate.
        const cert = try s.certificate(gpa, h, id);
        const cm = try gpa.alloc(u8, 4 + 3 + 3 + cert.len);
        defer gpa.free(cm);
        cm[0] = hs_certificate;
        std.mem.writeInt(u24, cm[1..4], @intCast(3 + 3 + cert.len), .big);
        std.mem.writeInt(u24, cm[4..7], @intCast(3 + cert.len), .big);
        std.mem.writeInt(u24, cm[7..10], @intCast(cert.len), .big);
        @memcpy(cm[10..], cert);
        try s.handshakeRecord(gpa, wire, cm);

        // ServerKeyExchange: our share, signed with the randoms.
        var share_buf: [65]u8 = undefined;
        const share = try keyShare(group, t.seed, &share_buf);
        w = .{ .b = &buf };
        m = w.begin(hs_server_key_exchange);
        const params = w.len;
        w.bytes(&.{3}); // named_curve
        w.int(u16, group);
        w.vec1(share);
        var signed: [64 + 4 + 65]u8 = undefined;
        signed[0..32].* = t.client_random;
        signed[32..64].* = t.server_random;
        @memcpy(signed[64..][0 .. w.len - params], buf[params..w.len]);
        var der: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const sig_der = try sign(id, signed[0 .. 64 + w.len - params], rng, &der);
        w.int(u16, sig_ecdsa_secp256r1_sha256);
        w.int(u16, @intCast(sig_der.len));
        w.bytes(sig_der);
        w.end3(m);
        try s.handshakeRecord(gpa, wire, w.done());

        try s.handshakeRecord(gpa, wire, &.{ hs_server_hello_done, 0, 0, 0 });
        s.state = .client_key_exchange;
    }

    /// TLS 1.2: the client's share; the master secret and the keys.
    fn clientKeyExchange(s: *Server, msg: []const u8) RecordError!void {
        const t = s.tls12;
        var r: Reader = .{ .b = msg[4..] };
        const point = try r.vec(1);
        if (r.left() != 0) return error.Decode;
        const shared = try sharedSecret(s.group, t.seed, point);
        s.hash(msg);
        if (t.ems) {
            var th: [48]u8 = undefined;
            t.master = s.prf(&shared, &.{ "extended master secret", s.hash12(&th) }, 48);
        } else {
            t.master = s.prf(&shared, &.{ "master secret", &t.client_random, &t.server_random }, 48);
        }
        // The key block: client and server write keys, then their IVs (no MAC keys with AEAD).
        const block = s.prf(&t.master, &.{ "key expansion", &t.server_random, &t.client_random }, 2 * 32 + 2 * 12);
        const aead = s.suite.aead();
        const key_len: usize = if (aead == .aes_128_gcm) 16 else 32;
        const iv_len: usize = if (aead == .chacha20_poly1305) 12 else 4;
        t.client_keys = .init12(aead, block[0..key_len], block[2 * key_len ..][0..iv_len]);
        t.server_keys = .init12(aead, block[key_len..][0..key_len], block[2 * key_len + iv_len ..][0..iv_len]);
        s.state = .client_ccs;
    }

    /// TLS 1.2: the client's Finished checked; our ChangeCipherSpec and Finished.
    fn clientFinished12(s: *Server, gpa: std.mem.Allocator, msg: []const u8, wire: *std.ArrayList(u8)) RecordError!void {
        const t = s.tls12;
        var th: [48]u8 = undefined;
        const expected = s.prf(&t.master, &.{ "client finished", s.hash12(&th) }, 12);
        if (msg.len != 4 + 12 or !std.crypto.timing_safe.eql([12]u8, msg[4..16].*, expected)) return error.DecryptError;
        s.hash(msg);
        var fin: [4 + 12]u8 = undefined;
        fin[0..4].* = .{ hs_finished, 0, 0, 12 };
        fin[4..].* = s.prf(&t.master, &.{ "server finished", s.hash12(&th) }, 12);
        try wire.appendSlice(gpa, &.{ content_ccs, 3, 3, 0, 1, 1 });
        s.write = t.server_keys;
        try s.encrypted(gpa, wire, content_handshake, &fin);
    }

    /// TLS 1.2: a handshake message into the transcript and a record of its own.
    fn handshakeRecord(s: *Server, gpa: std.mem.Allocator, wire: *std.ArrayList(u8), msg: []const u8) !void {
        s.hash(msg);
        try plainRecord(gpa, wire, content_handshake, msg);
    }

    /// TLS 1.2: a handshake message into the transcript.
    fn hash(s: *Server, msg: []const u8) void {
        if (s.tls12.sha384) s.tls12.transcript384.update(msg) else s.transcript.update(msg);
    }

    /// TLS 1.2: the transcript's hash so far (into `buf`).
    fn hash12(s: *const Server, buf: *[48]u8) []const u8 {
        if (s.tls12.sha384) {
            var t = s.tls12.transcript384;
            t.final(buf);
            return buf;
        }
        var t = s.transcript;
        t.final(buf[0..32]);
        return buf[0..32];
    }

    /// TLS 1.2's PRF with the suite's hash.
    fn prf(s: *const Server, secret: []const u8, label_then_seed: []const []const u8, comptime len: usize) [len]u8 {
        if (s.tls12.sha384) return tls.hmacExpandLabel(Hmac384, secret, label_then_seed, len);
        return tls.hmacExpandLabel(Hmac, secret, label_then_seed, len);
    }

    /// The leaf certificate for the name the client asked for.
    fn certificate(s: *Server, gpa: std.mem.Allocator, h: *const Hello, id: Identity) RecordError![]const u8 {
        if (h.sni) |n| {
            if (n.len > 0 and n.len <= 253) s.sni = try gpa.dupe(u8, n);
        }
        const cert = id.cert(id.ctx, s.sni) catch return error.Internal;
        if (cert.len > max_plain - 10) return error.Internal;
        return cert;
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
            const at = wire.items.len;
            if (k.tls12) {
                // The type in the header, the header (with the sequence number) in the
                // additional data, AES-GCM's explicit nonce first.
                const explicit = k.explicit();
                const len = explicit + n + 16;
                try wire.resize(gpa, at + 5 + len);
                const rec = wire.items[at..];
                rec[0..5].* = .{ inner, 3, 3, @intCast(len >> 8), @intCast(len & 0xff) };
                var ad: [13]u8 = undefined;
                std.mem.writeInt(u64, ad[0..8], k.seq, .big);
                ad[8..11].* = rec[0..3].*;
                std.mem.writeInt(u16, ad[11..13], @intCast(n), .big);
                const body = rec[5..];
                @memcpy(body[0..explicit], ad[0..explicit]);
                body[explicit + n ..][0..16].* = k.seal(body[explicit..][0..n], rest[0..n], &ad);
            } else {
                const len = n + 1 + 16;
                try wire.resize(gpa, at + 5 + len);
                const rec = wire.items[at..];
                rec[0..5].* = .{ content_data, 3, 3, @intCast(len >> 8), @intCast(len & 0xff) };
                const body = rec[5..];
                @memcpy(body[0..n], rest[0..n]);
                body[n] = inner;
                const tag = k.seal(body[0 .. n + 1], body[0 .. n + 1], rec[0..5]);
                body[n + 1 ..][0..16].* = tag;
            }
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
        const level: u8 = if (a == .close_notify or a == .no_renegotiation) 1 else 2;
        if (s.write != null) {
            try s.encrypted(gpa, wire, content_alert, &.{ level, @intFromEnum(a) });
        } else {
            try plainRecord(gpa, wire, content_alert, &.{ level, @intFromEnum(a) });
        }
    }
};

/// Our ECDHE share for `group` from `seed`.
fn keyShare(group: u16, seed: [32]u8, buf: *[65]u8) error{Internal}![]const u8 {
    if (group == group_x25519) {
        const kp = X25519.KeyPair.generateDeterministic(seed) catch return error.Internal;
        buf[0..32].* = kp.public_key;
        return buf[0..32];
    }
    const kp = Ecdsa.KeyPair.generateDeterministic(seed) catch return error.Internal;
    buf.* = kp.public_key.toUncompressedSec1();
    return buf;
}

/// The ECDHE shared secret of our share from `seed` and the client's.
fn sharedSecret(group: u16, seed: [32]u8, peer: []const u8) error{ Internal, Illegal }![32]u8 {
    if (group == group_x25519) {
        if (peer.len != 32) return error.Illegal;
        const kp = X25519.KeyPair.generateDeterministic(seed) catch return error.Internal;
        return X25519.scalarmult(kp.secret_key, peer[0..32].*) catch return error.Illegal;
    }
    if (peer.len != 65) return error.Illegal;
    const kp = Ecdsa.KeyPair.generateDeterministic(seed) catch return error.Internal;
    const point = P256.fromSec1(peer) catch return error.Illegal;
    const p = point.mul(kp.secret_key.toBytes(), .big) catch return error.Illegal;
    return p.affineCoordinates().x.toBytes(.big);
}

/// An ECDSA-SHA256 signature of `msg` with the certificate's key, DER-encoded into `buf`.
fn sign(id: Identity, msg: []const u8, rng: std.Random, buf: *[Ecdsa.Signature.der_encoded_length_max]u8) error{Internal}![]const u8 {
    var noise: [32]u8 = undefined;
    rng.bytes(&noise);
    const sig = id.key.sign(msg, noise) catch return error.Internal;
    return sig.toDer(buf);
}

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

const HelloOptions = struct {
    legacy: [2]u8 = .{ 3, 3 },
    /// supported_versions (none if null).
    versions: ?[]const u8 = &.{ 3, 4 },
    suites: []const u8 = &.{ 0x13, 0x02, 0x13, 0x03 },
    groups: []const u8 = &.{ 0, 0x1d },
    shares: []const u8 = &.{},
    ems: bool = false,
};

fn clientHello(buf: []u8, o: HelloOptions) []u8 {
    var w: Writer = .{ .b = buf };
    w.bytes(&.{ content_handshake, 3, 1, 0, 0 });
    const m = w.begin(hs_client_hello);
    w.bytes(&o.legacy);
    w.bytes(&@as([32]u8, @splat(7)));
    w.vec1(&@as([32]u8, @splat(1)));
    w.int(u16, @intCast(o.suites.len));
    w.bytes(o.suites);
    w.bytes(&.{ 1, 0 });
    const exts = w.len;
    w.int(u16, 0);
    w.bytes(&.{ 0, 0 }); // server_name
    w.int(u16, 2 + 3 + 8);
    w.int(u16, 3 + 8);
    w.bytes(&.{0});
    w.int(u16, 8);
    w.bytes("a.test.x");
    if (o.versions) |v| {
        w.bytes(&.{ 0x00, 0x2b });
        w.int(u16, @intCast(1 + v.len));
        w.vec1(v);
    }
    w.bytes(&.{ 0x00, 0x0d, 0, 4, 0, 2, 0x04, 0x03 });
    w.bytes(&.{ 0x00, 0x0a });
    w.int(u16, @intCast(2 + o.groups.len));
    w.int(u16, @intCast(o.groups.len));
    w.bytes(o.groups);
    w.bytes(&.{ 0x00, 0x33 });
    w.int(u16, @intCast(2 + o.shares.len));
    w.int(u16, @intCast(o.shares.len));
    w.bytes(o.shares);
    if (o.ems) w.bytes(&.{ 0x00, 0x17, 0, 0 });
    std.mem.writeInt(u16, w.b[exts..][0..2], @intCast(w.len - exts - 2), .big);
    w.end3(m);
    std.mem.writeInt(u16, w.b[3..5], @intCast(w.len - 5), .big);
    return w.done();
}

const TestConn = struct {
    s: Server = .{},
    wire: std.ArrayList(u8) = .empty,
    plain: std.ArrayList(u8) = .empty,
    prng: std.Random.DefaultPrng = .init(1),

    fn deinit(c: *TestConn) void {
        c.s.deinit(testing.allocator);
        c.wire.deinit(testing.allocator);
        c.plain.deinit(testing.allocator);
    }

    fn feed(c: *TestConn, bytes: []const u8) Error!void {
        return c.s.feed(testing.allocator, bytes, &c.wire, &c.plain, testIdentity(), c.prng.random());
    }

    /// The alert the server sent last (and failed with).
    fn alert(c: *TestConn, bytes: []const u8) !Alert {
        try testing.expectError(error.TlsFailed, c.feed(bytes));
        try testing.expectEqualSlices(u8, &.{ content_alert, 3, 3, 0, 2, 2 }, c.wire.items[c.wire.items.len - 7 ..][0..6]);
        return @enumFromInt(c.wire.items[c.wire.items.len - 1]);
    }
};

test "TLS 1.1 and older get protocol_version; TLS 1.2 without a suite of ours handshake_failure" {
    var buf: [512]u8 = undefined;
    const cases = [_]struct { HelloOptions, Alert }{
        .{ .{ .versions = &.{ 3, 2, 3, 1 }, .suites = &.{ 0xc0, 0x2b } }, .protocol_version },
        .{ .{ .legacy = .{ 3, 2 }, .versions = null, .suites = &.{ 0xc0, 0x2b } }, .protocol_version },
        // CBC only, RSA key exchange only, TLS 1.3 suites only.
        .{ .{ .versions = null, .suites = &.{ 0xc0, 0x09, 0xc0, 0x23, 0xc0, 0x13 } }, .handshake_failure },
        .{ .{ .versions = null, .suites = &.{ 0x00, 0x9c, 0x00, 0x2f, 0x00, 0x3d } }, .handshake_failure },
        .{ .{ .versions = &.{ 3, 3 } }, .handshake_failure },
        // TLS_FALLBACK_SCSV: the client can do TLS 1.3, so we can.
        .{ .{ .versions = null, .suites = &.{ 0xc0, 0x2b, 0x56, 0x00 } }, .inappropriate_fallback },
        // No group of ours, or not the certificate's.
        .{ .{ .versions = null, .suites = &.{ 0xc0, 0x2b }, .groups = &.{ 0, 0x18 } }, .handshake_failure },
        .{ .{ .versions = null, .suites = &.{ 0xc0, 0x2b }, .groups = &.{ 0, 0x1d } }, .handshake_failure },
    };
    for (cases) |c| {
        var t: TestConn = .{};
        defer t.deinit();
        try testing.expectEqual(c[1], try t.alert(clientHello(&buf, c[0])));
        try testing.expectEqual(c[1], t.s.failure.?);
    }
}

test "TLS 1.2 after a HelloRetryRequest is illegal_parameter" {
    var buf: [512]u8 = undefined;
    var t: TestConn = .{};
    defer t.deinit();
    try t.feed(clientHello(&buf, .{}));
    try testing.expectEqual(.client_hello_retried, t.s.state);
    try testing.expectEqual(Alert.illegal_parameter, try t.alert(clientHello(&buf, .{ .versions = null, .suites = &.{ 0xc0, 0x2b } })));
}

/// The records in `wire`: type and body.
fn records(wire: []const u8, out: [][]const u8) ![]const []const u8 {
    var n: usize = 0;
    var at: usize = 0;
    while (at < wire.len) : (n += 1) {
        const len = std.mem.readInt(u16, wire[at + 3 ..][0..2], .big);
        try testing.expectEqualSlices(u8, &.{ 3, 3 }, wire[at + 1 ..][0..2]);
        out[n] = wire[at..][0 .. 5 + len];
        at += 5 + len;
    }
    return out[0..n];
}

test "TLS 1.2: each message in a record, the downgrade sentinel, the signature; then the handshake" {
    inline for (.{ .{ 0xc0, 0x2b, true }, .{ 0xcc, 0xa9, false }, .{ 0xc0, 0x2c, true } }) |v| {
        var buf: [512]u8 = undefined;
        var t: TestConn = .{};
        defer t.deinit();
        const ch = clientHello(&buf, .{ .versions = null, .suites = &.{ 0xc0, 0x09, v[0], v[1] }, .groups = &.{ 0, 0x17, 0, 0x1d }, .ems = v[2] });
        const ch_msg = try testing.allocator.dupe(u8, ch[5..]);
        defer testing.allocator.free(ch_msg);
        try t.feed(ch);
        try testing.expectEqual(.client_key_exchange, t.s.state);
        var recs: [8][]const u8 = undefined;
        const r = try records(t.wire.items, &recs);
        try testing.expectEqual(4, r.len);
        for (r, [_]u8{ hs_server_hello, hs_certificate, hs_server_key_exchange, hs_server_hello_done }) |rec, ty| {
            try testing.expectEqual(content_handshake, rec[0]);
            try testing.expectEqual(ty, rec[5]);
            try testing.expectEqual(rec.len - 9, std.mem.readInt(u24, rec[6..9], .big));
        }
        const sh = r[0][5..];
        const server_random = sh[6..38];
        try testing.expectEqualStrings("DOWNGRD\x01", server_random[24..]);
        try testing.expectEqual(0, sh[38]); // no session ID
        try testing.expectEqual(@as(u16, v[0]) << 8 | v[1], std.mem.readInt(u16, sh[39..41], .big));
        try testing.expectEqual(v[2], std.mem.indexOf(u8, sh[42..], &.{ 0x00, 0x17, 0, 0 }) != null);
        // The ServerKeyExchange: x25519, signed by the certificate's key over the randoms.
        const ske = r[2][9..];
        try testing.expectEqualSlices(u8, &.{ 3, 0, 0x1d, 32 }, ske[0..4]);
        const server_share = ske[4..36];
        try testing.expectEqual(sig_ecdsa_secp256r1_sha256, std.mem.readInt(u16, ske[36..38], .big));
        const sig = try Ecdsa.Signature.fromDer(ske[40..][0..std.mem.readInt(u16, ske[38..40], .big)]);
        var signed: [64 + 36]u8 = undefined;
        signed[0..32].* = @splat(7);
        signed[32..64].* = server_random[0..32].*;
        signed[64..].* = ske[0..36].*;
        try sig.verify(&signed, testIdentity().key.public_key);

        // The client's side: ClientKeyExchange, ChangeCipherSpec, Finished.
        const sha384 = v[1] == 0x2c;
        var transcript384: Sha384 = .init(.{});
        var transcript: Sha256 = .init(.{});
        const H = struct {
            fn add(a: *Sha256, b: *Sha384, big: bool, m: []const u8) void {
                if (big) b.update(m) else a.update(m);
            }
            fn get(a: Sha256, b: Sha384, big: bool, out: *[48]u8) []const u8 {
                var x = a;
                var y = b;
                if (big) {
                    y.final(out);
                    return out;
                }
                x.final(out[0..32]);
                return out[0..32];
            }
            fn prf(big: bool, secret: []const u8, parts: []const []const u8, comptime len: usize) [len]u8 {
                if (big) return tls.hmacExpandLabel(Hmac384, secret, parts, len);
                return tls.hmacExpandLabel(Hmac, secret, parts, len);
            }
        };
        H.add(&transcript, &transcript384, sha384, ch_msg);
        for (r) |rec| H.add(&transcript, &transcript384, sha384, rec[5..]);
        const kp = try X25519.KeyPair.generateDeterministic(@splat(5));
        var cke: [5 + 4 + 33]u8 = undefined;
        cke[0..9].* = .{ content_handshake, 3, 3, 0, 4 + 33, hs_client_key_exchange, 0, 0, 33 };
        cke[9] = 32;
        cke[10..].* = kp.public_key;
        H.add(&transcript, &transcript384, sha384, cke[5..]);
        const shared = try X25519.scalarmult(kp.secret_key, server_share[0..32].*);
        var th: [48]u8 = undefined;
        const client_random: [32]u8 = @splat(7);
        const master = if (v[2])
            H.prf(sha384, &shared, &.{ "extended master secret", H.get(transcript, transcript384, sha384, &th) }, 48)
        else
            H.prf(sha384, &shared, &.{ "master secret", &client_random, server_random }, 48);
        const block = H.prf(sha384, &master, &.{ "key expansion", server_random, &client_random }, 88);
        const aead: Aead = if (v[0] == 0xcc) .chacha20_poly1305 else if (sha384) .aes_256_gcm else .aes_128_gcm;
        const kl: usize = if (aead == .aes_128_gcm) 16 else 32;
        const il: usize = if (aead == .chacha20_poly1305) 12 else 4;
        const ck: Keys = .init12(aead, block[0..kl], block[2 * kl ..][0..il]);
        var sk: Keys = .init12(aead, block[kl..][0..kl], block[2 * kl + il ..][0..il]);
        var fin: [16]u8 = undefined;
        fin[0..4].* = .{ hs_finished, 0, 0, 12 };
        fin[4..].* = H.prf(sha384, &master, &.{ "client finished", H.get(transcript, transcript384, sha384, &th) }, 12);
        H.add(&transcript, &transcript384, sha384, &fin);
        t.wire.clearRetainingCapacity();
        try t.feed(&cke);
        try t.feed(&.{ content_ccs, 3, 3, 0, 1, 1 });
        try testing.expectEqual(.client_finished, t.s.state);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var c: Server = .{ .version = .tls12, .write = ck, .state = .app };
        try c.encrypted(testing.allocator, &out, content_handshake, &fin);
        try t.feed(out.items);
        try testing.expectEqual(.app, t.s.state);
        // The server's ChangeCipherSpec and Finished.
        const sr = try records(t.wire.items, &recs);
        try testing.expectEqual(2, sr.len);
        try testing.expectEqualSlices(u8, &.{ content_ccs, 3, 3, 0, 1, 1 }, sr[0]);
        var cs: Server = .{ .version = .tls12, .read = sk, .state = .app };
        defer cs.in.deinit(testing.allocator);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        // Its Finished comes as a handshake message: read it as a server in .app would, by hand.
        const body = sr[1][5..];
        const ex = sk.explicit();
        var plain_fin: [16]u8 = undefined;
        var ad: [13]u8 = undefined;
        std.mem.writeInt(u64, ad[0..8], 0, .big);
        ad[8..11].* = sr[1][0..3].*;
        std.mem.writeInt(u16, ad[11..13], 16, .big);
        var n = sk.nonce();
        if (ex > 0) n[4..12].* = body[0..8].*;
        try sk.openWith(&plain_fin, body[ex..][0..16], body[ex + 16 ..][0..16].*, &ad, n);
        const want = H.prf(sha384, &master, &.{ "server finished", H.get(transcript, transcript384, sha384, &th) }, 12);
        try testing.expectEqualSlices(u8, &want, plain_fin[4..]);

        // Application data both ways.
        out.clearRetainingCapacity();
        try c.encrypted(testing.allocator, &out, content_data, "GET / HTTP/1.1\r\n\r\n");
        try t.feed(out.items);
        try testing.expectEqualStrings("GET / HTTP/1.1\r\n\r\n", t.plain.items);
        t.wire.clearRetainingCapacity();
        try t.s.writeData(testing.allocator, &t.wire, "hello");
        cs.read.?.seq = 1;
        try cs.feed(testing.allocator, t.wire.items, &out, &got, testIdentity(), t.prng.random());
        try testing.expectEqualStrings("hello", got.items);
        // Renegotiation: a warning, and the connection goes on.
        out.clearRetainingCapacity();
        t.wire.clearRetainingCapacity();
        try c.encrypted(testing.allocator, &out, content_handshake, ch_msg);
        try t.feed(out.items);
        try testing.expectEqual(.app, t.s.state);
        got.clearRetainingCapacity();
        try cs.feed(testing.allocator, t.wire.items, &out, &got, testIdentity(), t.prng.random());
        try testing.expectEqual(content_alert, t.wire.items[0]);
        try testing.expectEqual(.closed, cs.state); // (a warning closes our test reader: it's not the server)
    }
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
    const ch = clientHello(&buf, .{});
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
    const ch2 = clientHello(&buf, .{ .shares = &share });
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
