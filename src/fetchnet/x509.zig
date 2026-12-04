//! The fetch network's certificate authority: a P-256 CA made once per browser profile (the page
//! keeps its key and certificate, root.zig), and the leaf certificates it issues for the hosts
//! the guest opens TLS connections to (one per name, cached). The guest trusts the CA (the
//! image's /init adds it to the CA bundle at boot, or by hand from http://ca.wasm-vm.internal/).
//!
//! Every certificate is valid from 2020-01-01 to 2049-12-31, so the guest accepts it whatever
//! its clock says (check mode starts at 2026-01-01; a resumed snapshot's clock lags).
//! Signatures are ECDSA P-256 with SHA-256; no third-party code, only std.crypto and a small DER
//! writer.

const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const KeyPair = Ecdsa.KeyPair;

const oid = struct {
    const ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    const prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
    const ecdsa_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
    const common_name = [_]u8{ 0x55, 0x04, 0x03 };
    const organization = [_]u8{ 0x55, 0x04, 0x0a };
    const basic_constraints = [_]u8{ 0x55, 0x1d, 0x13 };
    const key_usage = [_]u8{ 0x55, 0x1d, 0x0f };
    const ext_key_usage = [_]u8{ 0x55, 0x1d, 0x25 };
    const subject_alt_name = [_]u8{ 0x55, 0x1d, 0x11 };
    const subject_key_id = [_]u8{ 0x55, 0x1d, 0x0e };
    const authority_key_id = [_]u8{ 0x55, 0x1d, 0x23 };
    const server_auth = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
};

const tag = struct {
    const boolean = 0x01;
    const integer = 0x02;
    const bit_string = 0x03;
    const octet_string = 0x04;
    const oid = 0x06;
    const utf8_string = 0x0c;
    const utc_time = 0x17;
    const sequence = 0x30;
    const set = 0x31;
};

const not_before = "200101000000Z";
const not_after = "491231235959Z";

/// The largest certificate this writes (a leaf with a 253-character name is under 1 KiB).
pub const max_der = 2048;

/// A DER writer into a fixed buffer: content first, then `end` puts the tag and length in front.
const Der = struct {
    buf: *[max_der]u8,
    len: usize = 0,

    fn bytes(d: *Der, b: []const u8) void {
        @memcpy(d.buf[d.len..][0..b.len], b);
        d.len += b.len;
    }

    fn begin(d: *const Der) usize {
        return d.len;
    }

    /// Wraps what was written since `start` in a `t` element.
    fn end(d: *Der, start: usize, t: u8) void {
        const n = d.len - start;
        var h: [4]u8 = undefined;
        h[0] = t;
        const hl: usize = if (n < 0x80) 2 else if (n < 0x100) 3 else 4;
        switch (hl) {
            2 => h[1] = @intCast(n),
            3 => {
                h[1] = 0x81;
                h[2] = @intCast(n);
            },
            else => {
                h[1] = 0x82;
                std.mem.writeInt(u16, h[2..4], @intCast(n), .big);
            },
        }
        std.mem.copyBackwards(u8, d.buf[start + hl .. d.len + hl], d.buf[start..d.len]);
        @memcpy(d.buf[start..][0..hl], h[0..hl]);
        d.len += hl;
    }

    fn tlv(d: *Der, t: u8, content: []const u8) void {
        const s = d.begin();
        d.bytes(content);
        d.end(s, t);
    }

    /// A non-negative INTEGER from big-endian bytes.
    fn unsigned(d: *Der, be: []const u8) void {
        var b = be;
        while (b.len > 1 and b[0] == 0) b = b[1..];
        const s = d.begin();
        if (b[0] & 0x80 != 0) d.bytes(&.{0});
        d.bytes(b);
        d.end(s, tag.integer);
    }

    fn algorithm(d: *Der) void {
        const s = d.begin();
        d.tlv(tag.oid, &oid.ecdsa_sha256);
        d.end(s, tag.sequence);
    }

    /// Name: one RDN per attribute.
    fn name(d: *Der, org: ?[]const u8, cn: ?[]const u8) void {
        const s = d.begin();
        inline for (.{ .{ &oid.organization, org }, .{ &oid.common_name, cn } }) |a| {
            if (a[1]) |v| {
                const rdn = d.begin();
                const atv = d.begin();
                d.tlv(tag.oid, a[0]);
                d.tlv(tag.utf8_string, v);
                d.end(atv, tag.sequence);
                d.end(rdn, tag.set);
            }
        }
        d.end(s, tag.sequence);
    }

    fn validity(d: *Der) void {
        const s = d.begin();
        d.tlv(tag.utc_time, not_before);
        d.tlv(tag.utc_time, not_after);
        d.end(s, tag.sequence);
    }

    fn publicKey(d: *Der, key: Ecdsa.PublicKey) void {
        const s = d.begin();
        const alg = d.begin();
        d.tlv(tag.oid, &oid.ec_public_key);
        d.tlv(tag.oid, &oid.prime256v1);
        d.end(alg, tag.sequence);
        const bits = d.begin();
        d.bytes(&.{0});
        d.bytes(&key.toUncompressedSec1());
        d.end(bits, tag.bit_string);
        d.end(s, tag.sequence);
    }

    /// One extension; `value` is written by the caller between `beginExtension` and
    /// `endExtension`.
    fn beginExtension(d: *Der, id: []const u8, critical: bool) [2]usize {
        const s = d.begin();
        d.tlv(tag.oid, id);
        if (critical) d.tlv(tag.boolean, &.{0xff});
        return .{ s, d.begin() };
    }

    fn endExtension(d: *Der, at: [2]usize) void {
        d.end(at[1], tag.octet_string);
        d.end(at[0], tag.sequence);
    }
};

/// The key identifier of a public key: the first 20 bytes of its SHA-256.
fn keyId(key: Ecdsa.PublicKey) [20]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(&key.toUncompressedSec1(), &h, .{});
    return h[0..20].*;
}

pub const Subject = union(enum) {
    /// The CA itself: its organisation and common name.
    ca: struct { org: []const u8, cn: []const u8 },
    /// A server: a DNS name or an IPv4 address.
    dns: []const u8,
    ip: [4]u8,
};

pub const IssueError = error{ NameTooLong, SigningFailed };

/// Writes a certificate for `key` (`subject`), signed by `issuer` (`issuer_name` the issuer's
/// common name and organisation, for its Name), with serial number `serial`. Returns its DER.
pub fn issue(
    out: *[max_der]u8,
    subject: Subject,
    key: Ecdsa.PublicKey,
    issuer: KeyPair,
    issuer_org: []const u8,
    issuer_cn: []const u8,
    serial: [16]u8,
) IssueError![]u8 {
    if (subject == .dns and subject.dns.len > 253) return error.NameTooLong;
    var tbs_buf: [max_der]u8 = undefined;
    var d: Der = .{ .buf = &tbs_buf };
    const tbs = d.begin();
    {
        const v = d.begin();
        d.tlv(tag.integer, &.{2}); // v3
        d.end(v, 0xa0);
    }
    var sn = serial;
    sn[0] &= 0x7f;
    sn[0] |= 0x40; // positive, and 16 bytes long
    d.unsigned(&sn);
    d.algorithm();
    d.name(issuer_org, issuer_cn);
    d.validity();
    switch (subject) {
        .ca => |c| d.name(c.org, c.cn),
        // The name goes into subjectAltName, which is what clients check; the CN is just for
        // people (at most 64 characters).
        .dns => |n| d.name(null, if (n.len <= 64) n else "wasm-vm"),
        .ip => |a| {
            var text: [15]u8 = undefined;
            d.name(null, std.fmt.bufPrint(&text, "{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }) catch unreachable);
        },
    }
    d.publicKey(key);
    {
        const exts_outer = d.begin();
        const exts = d.begin();
        const is_ca = subject == .ca;
        var e = d.beginExtension(&oid.basic_constraints, true);
        {
            const bc = d.begin();
            if (is_ca) {
                d.tlv(tag.boolean, &.{0xff});
                d.tlv(tag.integer, &.{0}); // pathLenConstraint 0: it issues leaves only
            }
            d.end(bc, tag.sequence);
        }
        d.endExtension(e);
        e = d.beginExtension(&oid.key_usage, true);
        // digitalSignature (bit 0), and keyCertSign + cRLSign (bits 5, 6) for the CA.
        d.tlv(tag.bit_string, if (is_ca) &.{ 1, 0x86 } else &.{ 7, 0x80 });
        d.endExtension(e);
        e = d.beginExtension(&oid.subject_key_id, false);
        d.tlv(tag.octet_string, &keyId(key));
        d.endExtension(e);
        if (!is_ca) {
            e = d.beginExtension(&oid.authority_key_id, false);
            {
                const aki = d.begin();
                d.tlv(0x80, &keyId(issuer.public_key));
                d.end(aki, tag.sequence);
            }
            d.endExtension(e);
            e = d.beginExtension(&oid.ext_key_usage, false);
            {
                const eku = d.begin();
                d.tlv(tag.oid, &oid.server_auth);
                d.end(eku, tag.sequence);
            }
            d.endExtension(e);
            e = d.beginExtension(&oid.subject_alt_name, false);
            {
                const san = d.begin();
                switch (subject) {
                    .dns => |n| d.tlv(0x82, n),
                    .ip => |a| d.tlv(0x87, &a),
                    .ca => unreachable,
                }
                d.end(san, tag.sequence);
            }
            d.endExtension(e);
        }
        d.end(exts, tag.sequence);
        d.end(exts_outer, 0xa3);
    }
    d.end(tbs, tag.sequence);

    const sig = issuer.sign(d.buf[0..d.len], null) catch return error.SigningFailed;
    var sig_der: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_bytes = sig.toDer(&sig_der);

    var c: Der = .{ .buf = out };
    const cert = c.begin();
    c.bytes(d.buf[0..d.len]);
    c.algorithm();
    const bits = c.begin();
    c.bytes(&.{0});
    c.bytes(sig_bytes);
    c.end(bits, tag.bit_string);
    c.end(cert, tag.sequence);
    return out[0..c.len];
}

/// The PEM form of a certificate.
pub fn pem(gpa: std.mem.Allocator, der: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    try text.appendSlice(gpa, "-----BEGIN CERTIFICATE-----\n");
    var i: usize = 0;
    while (i < der.len) : (i += 48) {
        const part = der[i..@min(der.len, i + 48)];
        const at = text.items.len;
        try text.resize(gpa, at + enc.calcSize(part.len));
        _ = enc.encode(text.items[at..], part);
        try text.append(gpa, '\n');
    }
    try text.appendSlice(gpa, "-----END CERTIFICATE-----\n");
    return text.toOwnedSlice(gpa);
}

/// The CA: its key, its certificate, and the leaves it issued (one key pair for all of them).
pub const Ca = struct {
    key: KeyPair,
    der: []u8,
    org: []const u8 = "wasm-vm",
    cn: []u8,
    leaf_key: KeyPair,
    leaves: std.StringHashMapUnmanaged([]u8) = .empty,

    /// A new CA from 32 + 32 + 16 bytes of randomness (key seed, leaf key seed, serial).
    pub fn generate(gpa: std.mem.Allocator, seed: [80]u8) !Ca {
        const key = KeyPair.generateDeterministic(seed[0..32].*) catch return error.BadKey;
        const id = keyId(key.public_key);
        const cn = try std.fmt.allocPrint(gpa, "wasm-vm fetch network CA {x}", .{id[0..4]});
        errdefer gpa.free(cn);
        var buf: [max_der]u8 = undefined;
        const der = try issue(&buf, .{ .ca = .{ .org = "wasm-vm", .cn = cn } }, key.public_key, key, "wasm-vm", cn, seed[64..80].*);
        return .{
            .key = key,
            .der = try gpa.dupe(u8, der),
            .cn = cn,
            .leaf_key = KeyPair.generateDeterministic(seed[32..64].*) catch return error.BadKey,
        };
    }

    /// The saved form: the 32-byte secret key, then the certificate's DER.
    pub fn save(ca: *const Ca, gpa: std.mem.Allocator) ![]u8 {
        const out = try gpa.alloc(u8, 32 + ca.der.len);
        out[0..32].* = ca.key.secret_key.toBytes();
        @memcpy(out[32..], ca.der);
        return out;
    }

    /// A saved CA (`save`'s), with a new leaf key from `leaf_seed`. Fails if the certificate
    /// isn't the key's.
    pub fn load(gpa: std.mem.Allocator, saved: []const u8, leaf_seed: [32]u8) !Ca {
        if (saved.len < 32 + 64 or saved.len > 32 + max_der) return error.BadCa;
        const sk = Ecdsa.SecretKey.fromBytes(saved[0..32].*) catch return error.BadCa;
        const key = KeyPair.fromSecretKey(sk) catch return error.BadCa;
        const der = saved[32..];
        if (std.mem.indexOf(u8, der, &key.public_key.toUncompressedSec1()) == null) return error.BadCa;
        // The common name, for the leaves' issuer: "wasm-vm fetch network CA " and 8 hex digits.
        const prefix = "wasm-vm fetch network CA ";
        const at = std.mem.indexOf(u8, der, prefix) orelse return error.BadCa;
        if (at + prefix.len + 8 > der.len) return error.BadCa;
        const cn = try gpa.dupe(u8, der[at..][0 .. prefix.len + 8]);
        errdefer gpa.free(cn);
        return .{
            .key = key,
            .der = try gpa.dupe(u8, der),
            .cn = cn,
            .leaf_key = KeyPair.generateDeterministic(leaf_seed) catch return error.BadKey,
        };
    }

    pub fn deinit(ca: *Ca, gpa: std.mem.Allocator) void {
        var it = ca.leaves.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        ca.leaves.deinit(gpa);
        gpa.free(ca.der);
        gpa.free(ca.cn);
    }

    /// The leaf certificate for `host` (a DNS name or a dotted IPv4 address), issued on first use.
    pub fn leaf(ca: *Ca, gpa: std.mem.Allocator, host: []const u8, serial: [16]u8) ![]const u8 {
        if (ca.leaves.get(host)) |der| return der;
        var buf: [max_der]u8 = undefined;
        const subject: Subject = if (parseIp(host)) |a| .{ .ip = a } else .{ .dns = host };
        const der = try gpa.dupe(u8, try issue(&buf, subject, ca.leaf_key.public_key, ca.key, ca.org, ca.cn, serial));
        errdefer gpa.free(der);
        const name = try gpa.dupe(u8, host);
        errdefer gpa.free(name);
        try ca.leaves.put(gpa, name, der);
        return der;
    }
};

/// A dotted-quad IPv4 address.
pub fn parseIp(text: []const u8) ?[4]u8 {
    var a: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    for (&a) |*o| {
        const part = it.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        o.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (it.next() == null) a else null;
}

const testing = std.testing;
const Certificate = std.crypto.Certificate;

fn testCa() !Ca {
    var seed: [80]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 7 + 1);
    return Ca.generate(testing.allocator, seed);
}

test "the CA certificate parses, is self-signed and is a CA" {
    var ca = try testCa();
    defer ca.deinit(testing.allocator);
    const cert: Certificate = .{ .buffer = ca.der, .index = 0 };
    const parsed = try cert.parse();
    try testing.expectEqualStrings(ca.cn, parsed.commonName());
    try testing.expect(parsed.issuer().len > 0 and std.mem.eql(u8, parsed.issuer(), parsed.subject()));
    try testing.expectEqual(Certificate.Parsed.PubKeyAlgo{ .X9_62_id_ecPublicKey = .X9_62_prime256v1 }, parsed.pub_key_algo);
    try parsed.verify(parsed, 1_800_000_000);
    try testing.expectEqual(@as(u64, 1577836800), parsed.validity.not_before);
    try testing.expectEqual(@as(u64, 2524607999), parsed.validity.not_after);
}

test "leaves are issued by the CA, per name, and cached" {
    var ca = try testCa();
    defer ca.deinit(testing.allocator);
    const ca_parsed = try (Certificate{ .buffer = ca.der, .index = 0 }).parse();
    const serial: [16]u8 = @splat(0xab);
    const der = try ca.leaf(testing.allocator, "example.com", serial);
    const parsed = try (Certificate{ .buffer = der, .index = 0 }).parse();
    try parsed.verify(ca_parsed, 1_767_225_600);
    try parsed.verifyHostName("example.com");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("example.org"));
    try testing.expectEqual(der.ptr, (try ca.leaf(testing.allocator, "example.com", serial)).ptr);
    // An address gets an iPAddress name (std's verifyHostName knows only DNS names).
    const ip = try ca.leaf(testing.allocator, "198.18.0.7", serial);
    try (try (Certificate{ .buffer = ip, .index = 0 }).parse()).verify(ca_parsed, 1_767_225_600);
    try testing.expect(std.mem.indexOf(u8, ip, &.{ 0x87, 4, 198, 18, 0, 7 }) != null);
    // A long name is in subjectAltName only.
    const long = "a" ** 63 ++ "." ++ "b" ** 63 ++ ".example";
    const p = try (Certificate{ .buffer = try ca.leaf(testing.allocator, long, serial), .index = 0 }).parse();
    try p.verifyHostName(long);
}

test "a saved CA loads back, and a damaged one doesn't" {
    var ca = try testCa();
    defer ca.deinit(testing.allocator);
    const saved = try ca.save(testing.allocator);
    defer testing.allocator.free(saved);
    var back = try Ca.load(testing.allocator, saved, @splat(3));
    defer back.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, ca.der, back.der);
    try testing.expectEqualStrings(ca.cn, back.cn);
    const leaf = try back.leaf(testing.allocator, "x.test", @splat(1));
    try (try (Certificate{ .buffer = leaf, .index = 0 }).parse()).verify(try (Certificate{ .buffer = ca.der, .index = 0 }).parse(), 1_767_225_600);
    saved[5] ^= 1;
    try testing.expectError(error.BadCa, Ca.load(testing.allocator, saved, @splat(3)));
}

test "PEM" {
    const text = try pem(testing.allocator, "0123456789" ** 6);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "-----BEGIN CERTIFICATE-----\n" ++
            "MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3\n" ++
            "ODkwMTIzNDU2Nzg5\n-----END CERTIFICATE-----\n",
        text,
    );
}
