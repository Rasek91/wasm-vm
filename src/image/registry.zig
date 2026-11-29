//! Pulls images from an OCI registry (the Distribution API, "/v2/"): image references, the
//! WWW-Authenticate challenge and the anonymous (or basic-auth) bearer token, the index and the
//! platform's manifest, and the blobs, each checked against its digest and kept in a cache
//! directory by digest, so a second pull downloads only what changed.
//!
//! Credentials ("user:password") are only ever sent: they aren't logged or put in errors.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const oci = @import("oci.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

// References.

pub const docker_hub = "docker.io";
/// Where Docker Hub's API is.
pub const docker_hub_api = "registry-1.docker.io";

/// A parsed image reference: "alpine", "alpine:3.20", "docker.io/library/debian:trixie-slim",
/// "ghcr.io/owner/repo@sha256:...", "localhost:5000/x:tag".
pub const Reference = struct {
    /// host[:port] as named ("docker.io" for Docker Hub).
    registry: []const u8,
    /// "library/alpine".
    repository: []const u8,
    tag: []const u8 = "latest",
    digest: ?[]const u8 = null,

    pub const Error = error{ BadReference, OutOfMemory };

    pub fn parse(arena: std.mem.Allocator, text: []const u8) Error!Reference {
        var rest = text;
        var r: Reference = .{ .registry = docker_hub, .repository = "" };
        if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
            r.digest = rest[at + 1 ..];
            _ = oci.digestHex(r.digest.?) catch return error.BadReference;
            rest = rest[0..at];
        }
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        if (slash) |s| {
            const first = rest[0..s];
            if (std.mem.indexOfAny(u8, first, ".:") != null or std.mem.eql(u8, first, "localhost")) {
                r.registry = first;
                rest = rest[s + 1 ..];
            }
        }
        // A tag: after the last colon that comes after the last slash.
        const last_slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse 0;
        if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| if (colon > last_slash) {
            r.tag = rest[colon + 1 ..];
            rest = rest[0..colon];
            if (r.tag.len == 0 or r.tag.len > 128) return error.BadReference;
            for (r.tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return error.BadReference;
        };
        if (std.mem.eql(u8, r.registry, "index.docker.io")) r.registry = docker_hub;
        if (rest.len == 0 or rest[0] == '/' or rest[rest.len - 1] == '/' or std.mem.indexOf(u8, rest, "//") != null) return error.BadReference;
        for (rest) |c| switch (c) {
            'a'...'z', '0'...'9', '.', '_', '-', '/' => {},
            else => return error.BadReference,
        };
        var it = std.mem.splitScalar(u8, rest, '/');
        while (it.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.BadReference;
        // Docker Hub's official images are under library/.
        r.repository = if (std.mem.eql(u8, r.registry, docker_hub) and std.mem.indexOfScalar(u8, rest, '/') == null)
            try std.fmt.allocPrint(arena, "library/{s}", .{rest})
        else
            rest;
        return r;
    }

    /// The API's host[:port].
    pub fn host(r: Reference) []const u8 {
        return if (std.mem.eql(u8, r.registry, docker_hub)) docker_hub_api else r.registry;
    }

    /// The manifest to ask for first: the digest if there is one, else the tag.
    pub fn manifestRef(r: Reference) []const u8 {
        return r.digest orelse r.tag;
    }

    pub fn format(r: Reference, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}/{s}", .{ r.registry, r.repository });
        if (r.digest) |d| try w.print("@{s}", .{d}) else try w.print(":{s}", .{r.tag});
    }
};

// Authentication.

/// A WWW-Authenticate challenge: `Bearer realm="...",service="...",scope="..."` or `Basic realm=...`.
pub const Challenge = struct {
    scheme: enum { bearer, basic, other },
    realm: []const u8 = "",
    service: ?[]const u8 = null,
    scope: ?[]const u8 = null,

    /// Parses the header's value (quoted strings unescaped into `arena`).
    pub fn parse(arena: std.mem.Allocator, value: []const u8) error{ BadChallenge, OutOfMemory }!Challenge {
        const v = std.mem.trim(u8, value, " \t");
        const space = std.mem.indexOfAny(u8, v, " \t") orelse v.len;
        const scheme = v[0..space];
        var c: Challenge = .{ .scheme = if (std.ascii.eqlIgnoreCase(scheme, "bearer"))
            .bearer
        else if (std.ascii.eqlIgnoreCase(scheme, "basic")) .basic else .other };
        var i = space;
        while (i < v.len) {
            while (i < v.len and (v[i] == ' ' or v[i] == '\t' or v[i] == ',')) i += 1;
            if (i == v.len) break;
            const eq = std.mem.indexOfScalarPos(u8, v, i, '=') orelse return error.BadChallenge;
            const key = std.mem.trim(u8, v[i..eq], " \t");
            i = eq + 1;
            var param: std.ArrayList(u8) = .empty;
            if (i < v.len and v[i] == '"') {
                i += 1;
                while (true) : (i += 1) {
                    if (i == v.len) return error.BadChallenge;
                    if (v[i] == '"') break;
                    if (v[i] == '\\') {
                        i += 1;
                        if (i == v.len) return error.BadChallenge;
                    }
                    try param.append(arena, v[i]);
                }
                i += 1;
            } else {
                const end = std.mem.indexOfScalarPos(u8, v, i, ',') orelse v.len;
                try param.appendSlice(arena, std.mem.trim(u8, v[i..end], " \t"));
                i = end;
            }
            if (std.ascii.eqlIgnoreCase(key, "realm")) c.realm = param.items;
            if (std.ascii.eqlIgnoreCase(key, "service")) c.service = param.items;
            if (std.ascii.eqlIgnoreCase(key, "scope")) c.scope = param.items;
        }
        if (c.scheme == .bearer and c.realm.len == 0) return error.BadChallenge;
        return c;
    }
};

/// Appends `s` percent-encoded for a query value.
fn percentEncode(list: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try list.append(arena, c);
        } else {
            try list.print(arena, "%{X:0>2}", .{c});
        }
    }
}

/// The token endpoint's URL for a bearer challenge.
pub fn tokenUrl(arena: std.mem.Allocator, c: Challenge, default_scope: []const u8) ![]const u8 {
    var url: std.ArrayList(u8) = .empty;
    try url.appendSlice(arena, c.realm);
    var sep: u8 = if (std.mem.indexOfScalar(u8, c.realm, '?') == null) '?' else '&';
    if (c.service) |s| {
        try url.print(arena, "{c}service=", .{sep});
        try percentEncode(&url, arena, s);
        sep = '&';
    }
    try url.print(arena, "{c}scope=", .{sep});
    try percentEncode(&url, arena, c.scope orelse default_scope);
    return url.items;
}

// The client.

pub const Options = struct {
    /// The blob cache directory (blobs/sha256/<hex>).
    cache: []const u8,
    /// "user:password" for the registry (null: anonymous).
    auth: ?[]const u8 = null,
    /// http:// instead of https:// (a local test registry).
    plain_http: bool = false,
    platform: oci.Platform = .{},
};

pub const Client = struct {
    arena: std.mem.Allocator,
    io: Io,
    http: http.Client,
    options: Options,
    ref: Reference,
    log: *Io.Writer,
    /// The Authorization header's value, once there is one.
    authorization: ?[]const u8 = null,
    /// Fetching a token (whose endpoint can't ask for another).
    authenticating: bool = false,
    /// Bytes received (bodies), and how many blobs came from the cache.
    downloaded: u64 = 0,
    cached_blobs: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, ref: Reference, options: Options, log: *Io.Writer) Client {
        return .{
            .arena = arena,
            .io = io,
            .http = .{ .allocator = gpa, .io = io },
            .options = options,
            .ref = ref,
            .log = log,
        };
    }

    pub fn deinit(c: *Client) void {
        c.http.deinit();
    }

    fn url(c: *Client, comptime fmt: []const u8, args: anytype) ![]const u8 {
        const scheme = if (c.options.plain_http) "http" else "https";
        return std.fmt.allocPrint(c.arena, "{s}://{s}/v2/{s}/" ++ fmt, .{ scheme, c.ref.host(), c.ref.repository } ++ args);
    }

    /// Resolves the image: the platform's manifest and config, and the layers downloaded into
    /// the cache.
    pub fn pull(c: *Client) !oci.Image {
        const platform = c.options.platform;
        // The tag's (or digest's) manifest or index.
        var digest = c.ref.digest;
        var got = try c.getManifest(c.ref.manifestRef(), digest);
        var depth: u32 = 0;
        const manifest = while (true) : (depth += 1) {
            if (depth > 4) return error.BadManifest;
            switch (try oci.parseDocument(c.arena, got.bytes, got.content_type)) {
                .manifest => |m| break m,
                .index => |list| {
                    const d = oci.selectPlatform(list, platform) catch |err| {
                        try c.log.print("{f} has no {f} image; it has: ", .{ c.ref, platform });
                        try oci.writePlatforms(c.log, list);
                        try c.log.writeAll("\n");
                        return err;
                    };
                    digest = d.digest;
                    got = try c.getManifest(d.digest, d.digest);
                },
            }
        };
        const manifest_digest = digest orelse try c.arena.dupe(u8, &got.digest);
        const config_path = try c.blob(manifest.config);
        const config_bytes = try oci.readBlob(c.arena, c.io, config_path, 4 << 20);
        const config = try oci.parseConfig(c.arena, config_bytes);
        try oci.checkImage(config, manifest.layers.len, platform);
        const layers = try c.arena.alloc(oci.Layer, manifest.layers.len);
        var total: u64 = 0;
        for (manifest.layers) |d| total += d.size;
        try c.log.print("{f}: manifest {s}, {d} layers, {d:.1} MiB compressed\n", .{ c.ref, manifest_digest, layers.len, mib(total) });
        try c.log.flush();
        for (layers, manifest.layers, config.rootfs.diff_ids, 0..) |*l, d, diff_id, i| {
            const before = c.downloaded;
            l.* = .{ .blob = try c.blob(d), .digest = d.digest, .diff_id = diff_id, .media_type = d.mediaType };
            try c.log.print("  layer {d}/{d} {s} {d:.1} MiB {s}\n", .{ i + 1, layers.len, d.digest[7..19], mib(d.size), if (c.downloaded == before) "(cached)" else "downloaded" });
            try c.log.flush();
        }
        return .{ .digest = manifest_digest, .config = config, .layers = layers, .platform = platform };
    }

    const Got = struct {
        bytes: []const u8,
        content_type: ?[]const u8,
        digest: oci.DigestText,
    };

    /// A manifest by tag or digest (checked against `digest` if given).
    fn getManifest(c: *Client, reference: []const u8, digest: ?[]const u8) !Got {
        var body: Io.Writer.Allocating = .init(c.arena);
        const response = try c.get(try c.url("manifests/{s}", .{reference}), oci.media.accept, &body.writer, 4 << 20);
        const bytes = body.written();
        const got = oci.digestOf(bytes);
        if (digest) |d| if (!std.mem.eql(u8, d, &got)) return error.DigestMismatch;
        return .{ .bytes = bytes, .content_type = response.content_type, .digest = got };
    }

    /// The blob of `d` in the cache, downloaded (and checked) if it isn't there yet.
    pub fn blob(c: *Client, d: oci.Descriptor) !oci.Blob {
        const hex = try oci.digestHex(d.digest);
        const dir_path = try std.fmt.allocPrint(c.arena, "{s}/blobs/sha256", .{c.options.cache});
        const path = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir_path, hex });
        if (Io.Dir.cwd().statFile(c.io, path, .{})) |st| {
            if (st.size == d.size) {
                c.cached_blobs += 1;
                return .{ .path = path, .size = st.size };
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var dir = try Io.Dir.cwd().createDirPathOpen(c.io, dir_path, .{});
        defer dir.close(c.io);
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var atomic = try dir.createFileAtomic(c.io, hex, .{ .replace = true });
            defer atomic.deinit(c.io);
            var buffer: [64 << 10]u8 = undefined;
            var file_writer = atomic.file.writer(c.io, &buffer);
            var hash_buffer: [64 << 10]u8 = undefined;
            var hashed = file_writer.interface.hashed(Sha256.init(.{}), &hash_buffer);
            const size = if (c.get(try c.url("blobs/{s}", .{d.digest}), null, &hashed.writer, d.size)) |r| r.size else |err| {
                // Connections drop; try again a few times.
                if (attempt < 2 and (err == error.ReadFailed or err == error.ConnectionResetByPeer or err == error.EndOfStream)) {
                    try c.log.print("  retrying {s}: {t}\n", .{ d.digest[7..19], err });
                    continue;
                }
                return err;
            };
            try hashed.writer.flush();
            try file_writer.interface.flush();
            if (size != d.size) return error.BlobSizeMismatch;
            if (!std.mem.eql(u8, &oci.digestText(hashed.hasher.finalResult()), d.digest)) return error.DigestMismatch;
            try atomic.replace(c.io);
            return .{ .path = path, .size = size };
        }
    }

    const Response = struct {
        content_type: ?[]const u8,
        size: u64,
    };

    /// GETs `target` into `out` (at most `limit` bytes): follows redirects (without the
    /// credentials to another host) and answers authentication challenges.
    fn get(c: *Client, target: []const u8, accept: ?[]const u8, out: *Io.Writer, limit: u64) !Response {
        var location = target;
        var authorize = true;
        var redirects: u32 = 0;
        var challenges: u32 = 0;
        while (true) {
            const uri = std.Uri.parse(location) catch return error.BadUrl;
            var headers: [1]http.Header = undefined;
            var n_headers: usize = 0;
            if (accept) |a| {
                headers[0] = .{ .name = "accept", .value = a };
                n_headers = 1;
            }
            const authorization: ?[]const u8 = if (authorize) c.authorization else null;
            var req = try c.http.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (authorization) |a| .{ .override = a } else .omit,
                    .accept_encoding = .{ .override = "identity" },
                    .user_agent = .{ .override = "wasm-vm" },
                },
                .extra_headers = headers[0..n_headers],
            });
            defer req.deinit();
            try req.sendBodiless();
            var response = try req.receiveHead(&.{});
            const status = response.head.status;
            switch (status) {
                .ok => {
                    const content_type = if (response.head.content_type) |t| try c.arena.dupe(u8, t) else null;
                    if (response.head.content_length) |len| if (len > limit) return error.ResponseTooBig;
                    var transfer: [64]u8 = undefined;
                    const body = response.reader(&transfer);
                    var n: u64 = 0;
                    while (true) {
                        const got = body.stream(out, .limited64(limit + 1 - n)) catch |err| switch (err) {
                            error.EndOfStream => break,
                            error.ReadFailed => return response.bodyErr() orelse err,
                            error.WriteFailed => return err,
                        };
                        n += got;
                        c.downloaded += got;
                        if (n > limit) return error.ResponseTooBig;
                    }
                    return .{ .content_type = content_type, .size = n };
                },
                .unauthorized => {
                    challenges += 1;
                    if (challenges > 2 or c.authenticating) return error.Unauthorized;
                    var it = response.head.iterateHeaders();
                    const value = while (it.next()) |h| {
                        if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) break try c.arena.dupe(u8, h.value);
                    } else return error.Unauthorized;
                    try c.authenticate(value);
                    authorize = true;
                },
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    redirects += 1;
                    if (redirects > 5) return error.TooManyRedirects;
                    const next = response.head.location orelse return error.BadRedirect;
                    const old_host = hostOf(location);
                    location = if (std.mem.startsWith(u8, next, "/"))
                        try std.fmt.allocPrint(c.arena, "{s}{s}", .{ location[0 .. std.mem.indexOfScalarPos(u8, location, (std.mem.indexOf(u8, location, "://") orelse return error.BadUrl) + 3, '/') orelse location.len], next })
                    else if (std.mem.indexOf(u8, next, "://") != null)
                        try c.arena.dupe(u8, next)
                    else
                        return error.BadRedirect;
                    // Blobs are often served from a CDN: the token isn't for it.
                    authorize = authorize and std.ascii.eqlIgnoreCase(hostOf(location), old_host);
                },
                .not_found => return error.NotFound,
                .too_many_requests => return error.TooManyRequests,
                .forbidden => return error.Forbidden,
                else => {
                    try c.log.print("{s}: HTTP {d}\n", .{ hostOf(location), @intFromEnum(status) });
                    return error.HttpError;
                },
            }
        }
    }

    /// Answers a challenge: a bearer token from the realm (anonymous, or with the credentials),
    /// or basic auth with the credentials.
    fn authenticate(c: *Client, header: []const u8) anyerror!void {
        const challenge = try Challenge.parse(c.arena, header);
        const basic: ?[]const u8 = if (c.options.auth) |creds| basic: {
            const Base64 = std.base64.standard.Encoder;
            const value = try c.arena.alloc(u8, "Basic ".len + Base64.calcSize(creds.len));
            @memcpy(value[0..6], "Basic ");
            _ = Base64.encode(value[6..], creds);
            break :basic value;
        } else null;
        switch (challenge.scheme) {
            .basic => c.authorization = basic orelse return error.CredentialsNeeded,
            .other => return error.UnsupportedAuth,
            .bearer => {
                const scope = try std.fmt.allocPrint(c.arena, "repository:{s}:pull", .{c.ref.repository});
                const token_url = try tokenUrl(c.arena, challenge, scope);
                if (!std.mem.startsWith(u8, token_url, "https://") and !c.options.plain_http) return error.InsecureTokenRealm;
                var body: Io.Writer.Allocating = .init(c.arena);
                // The token request carries the credentials (if any), not the old token.
                c.authorization = basic;
                c.authenticating = true;
                defer c.authenticating = false;
                _ = c.get(token_url, null, &body.writer, 1 << 20) catch |err| switch (err) {
                    error.Unauthorized, error.Forbidden => return if (basic != null) error.BadCredentials else err,
                    else => return err,
                };
                const Token = struct { token: ?[]const u8 = null, access_token: ?[]const u8 = null };
                const t = std.json.parseFromSliceLeaky(Token, c.arena, body.written(), .{ .ignore_unknown_fields = true }) catch return error.BadToken;
                const token = t.token orelse t.access_token orelse return error.BadToken;
                c.authorization = try std.fmt.allocPrint(c.arena, "Bearer {s}", .{token});
            },
        }
    }
};

/// The host[:port] of a URL.
fn hostOf(u: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, u, "://") orelse return "") + 3;
    const end = std.mem.indexOfAnyPos(u8, u, start, "/?#") orelse u.len;
    const host = u[start..end];
    return host[(std.mem.lastIndexOfScalar(u8, host, '@') orelse return host) + 1 ..];
}

fn mib(n: u64) f64 {
    return @as(f64, @floatFromInt(n)) / (1 << 20);
}

// Tests.

const testing = std.testing;

test Reference {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "alpine", "docker.io", "library/alpine", "latest" },
        .{ "alpine:3.20", "docker.io", "library/alpine", "3.20" },
        .{ "user/repo:v1", "docker.io", "user/repo", "v1" },
        .{ "docker.io/library/debian:trixie-slim", "docker.io", "library/debian", "trixie-slim" },
        .{ "docker.io/debian", "docker.io", "library/debian", "latest" },
        .{ "index.docker.io/library/ubuntu:24.04", "docker.io", "library/ubuntu", "24.04" },
        .{ "ghcr.io/owner/repo/sub:tag", "ghcr.io", "owner/repo/sub", "tag" },
        .{ "localhost:5000/x", "localhost:5000", "x", "latest" },
        .{ "localhost/x:y", "localhost", "x", "y" },
        .{ "127.0.0.1:5000/a/b:c", "127.0.0.1:5000", "a/b", "c" },
    };
    for (cases) |case| {
        const r = try Reference.parse(arena, case[0]);
        try testing.expectEqualStrings(case[1], r.registry);
        try testing.expectEqualStrings(case[2], r.repository);
        try testing.expectEqualStrings(case[3], r.tag);
    }
    const d = "sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    const r = try Reference.parse(arena, "alpine:3@" ++ d);
    try testing.expectEqualStrings(d, r.digest.?);
    try testing.expectEqualStrings(d, r.manifestRef());
    try testing.expectEqualStrings("registry-1.docker.io", r.host());
    try testing.expectEqualStrings("ghcr.io", (try Reference.parse(arena, "ghcr.io/a/b")).host());
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("docker.io/library/alpine:latest", try std.fmt.bufPrint(&buf, "{f}", .{try Reference.parse(arena, "alpine")}));
    for ([_][]const u8{ "", "Alpine", "a:", "a//b", "/a", "a/", "a@sha256:12", "a:b/c:", "a/../b", "a:" ++ "x" ** 129, "a b" }) |bad| {
        try testing.expectError(error.BadReference, Reference.parse(arena, bad));
    }
}

test Challenge {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c = try Challenge.parse(arena, "Bearer realm=\"https://auth.docker.io/token\",service=\"registry.docker.io\",scope=\"repository:library/alpine:pull\"");
    try testing.expectEqual(.bearer, c.scheme);
    try testing.expectEqualStrings("https://auth.docker.io/token", c.realm);
    try testing.expectEqualStrings("registry.docker.io", c.service.?);
    try testing.expectEqualStrings("repository:library/alpine:pull", c.scope.?);
    try testing.expectEqualStrings(
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository%3Alibrary%2Falpine%3Apull",
        try tokenUrl(arena, c, "unused"),
    );
    c = try Challenge.parse(arena, "bearer realm=\"https://ghcr.io/token?x=1\", service=ghcr.io , scope=\"a\\\"b\"");
    try testing.expectEqualStrings("ghcr.io", c.service.?);
    try testing.expectEqualStrings("a\"b", c.scope.?);
    try testing.expectEqualStrings("https://ghcr.io/token?x=1&service=ghcr.io&scope=a%22b", try tokenUrl(arena, c, "unused"));
    c = try Challenge.parse(arena, "Bearer realm=\"https://r/t\"");
    try testing.expectEqualStrings("https://r/t?scope=repository%3Ax%3Apull", try tokenUrl(arena, c, "repository:x:pull"));
    c = try Challenge.parse(arena, "Basic realm=\"Registry\"");
    try testing.expectEqual(.basic, c.scheme);
    try testing.expectError(error.BadChallenge, Challenge.parse(arena, "Bearer service=x"));
    try testing.expectError(error.BadChallenge, Challenge.parse(arena, "Bearer realm=\"unterminated"));
    try testing.expectError(error.BadChallenge, Challenge.parse(arena, "Bearer realm"));
    try testing.expectEqualStrings("example.com:5000", hostOf("https://user@example.com:5000/v2/?x"));
}

/// A registry on 127.0.0.1 for the tests: anonymous bearer tokens, a manifest list, a manifest,
/// a config and a layer (served from another "host", a second port, through a redirect).
const FakeRegistry = struct {
    io: Io,
    /// The registry and the "CDN".
    servers: [2]Io.net.Server,
    ports: [2]u16 = .{ 0, 0 },
    index: []const u8,
    manifest: []const u8,
    config: []const u8,
    layer: []const u8,
    /// Requests seen, for the test to check.
    log: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    /// Serve the layer's blob with a wrong byte.
    corrupt: bool = false,

    fn serve(f: *FakeRegistry, which: usize) void {
        while (true) {
            const stream = f.servers[which].accept(f.io) catch return;
            defer stream.close(f.io);
            var recv: [8 << 10]u8 = undefined;
            var send: [8 << 10]u8 = undefined;
            var reader = stream.reader(f.io, &recv);
            var writer = stream.writer(f.io, &send);
            var server: http.Server = .init(&reader.interface, &writer.interface);
            while (server.reader.state == .ready) {
                var request = server.receiveHead() catch break;
                f.handle(&request) catch break;
            }
        }
    }

    fn handle(f: *FakeRegistry, request: *http.Server.Request) !void {
        const target = request.head.target;
        var auth: []const u8 = "";
        var it = request.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            auth = h.value;
        };
        try f.log.print(f.gpa, "{s} {s}\n", .{ target, if (auth.len > 0) auth[0..@min(auth.len, 6)] else "-" });
        if (std.mem.startsWith(u8, target, "/token?")) {
            if (!std.mem.eql(u8, target, "/token?service=fake&scope=repository%3Atest%2Fimg%3Apull")) return request.respond("", .{ .status = .bad_request, .keep_alive = false });
            return request.respond("{\"token\":\"t0k3n\"}", .{ .keep_alive = false });
        }
        if (std.mem.startsWith(u8, target, "/cdn/")) {
            // Another host serves blobs: no credentials expected.
            if (auth.len > 0) return request.respond("", .{ .status = .bad_request, .keep_alive = false });
            const bytes = try f.gpa.dupe(u8, f.layer);
            defer f.gpa.free(bytes);
            if (f.corrupt) bytes[bytes.len / 2] ^= 1;
            return request.respond(bytes, .{ .keep_alive = false });
        }
        if (!std.mem.eql(u8, auth, "Bearer t0k3n")) {
            var challenge_buffer: [128]u8 = undefined;
            const challenge = try std.fmt.bufPrint(&challenge_buffer, "Bearer realm=\"http://127.0.0.1:{d}/token\",service=\"fake\"", .{f.ports[0]});
            return request.respond("", .{ .keep_alive = false, .status = .unauthorized, .extra_headers = &.{.{ .name = "www-authenticate", .value = challenge }} });
        }
        const eql = std.mem.eql;
        if (eql(u8, target, "/v2/test/img/manifests/v1")) return request.respond(f.index, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = oci.media.oci_index }} });
        if (eql(u8, target, "/v2/test/img/manifests/" ++ "sha256:" ++ "0" ** 64)) return request.respond("", .{ .status = .not_found, .keep_alive = false });
        const prefix = "/v2/test/img/";
        if (std.mem.startsWith(u8, target, prefix)) {
            const rest = target[prefix.len..];
            if (std.mem.startsWith(u8, rest, "manifests/") and eql(u8, rest[10..], &oci.digestOf(f.manifest)))
                return request.respond(f.manifest, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = oci.media.oci_manifest }} });
            if (std.mem.startsWith(u8, rest, "blobs/") and eql(u8, rest[6..], &oci.digestOf(f.config)))
                return request.respond(f.config, .{ .keep_alive = false });
            if (std.mem.startsWith(u8, rest, "blobs/") and eql(u8, rest[6..], &oci.digestOf(f.layer))) {
                var location_buffer: [128]u8 = undefined;
                // An absolute URL on another host.
                const location = try std.fmt.bufPrint(&location_buffer, "http://127.0.0.1:{d}/cdn/layer?sig=x", .{f.ports[1]});
                return request.respond("", .{ .keep_alive = false, .status = .temporary_redirect, .extra_headers = &.{.{ .name = "location", .value = location }} });
            }
        }
        return request.respond("", .{ .status = .not_found, .keep_alive = false });
    }
};

test Client {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The image: one gzipped layer.
    const tar_mod = @import("tar.zig");
    var layer_tar: Io.Writer.Allocating = .init(arena);
    const tw: tar_mod.Writer = .{ .out = &layer_tar.writer };
    try tw.add(.{ .name = "hello" }, "hi\n");
    try tw.finish();
    var gz: Io.Writer.Allocating = try .initCapacity(arena, 4096);
    {
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var compress: std.compress.flate.Compress = try .init(&gz.writer, window, .gzip, .default);
        try compress.writer.writeAll(layer_tar.written());
        try compress.finish();
    }
    const config = try std.fmt.allocPrint(arena, "{{\"architecture\":\"arm64\",\"os\":\"linux\",\"config\":{{\"Cmd\":[\"/hello\"]}},\"rootfs\":{{\"type\":\"layers\",\"diff_ids\":[\"{s}\"]}}}}", .{&oci.digestOf(layer_tar.written())});
    const manifest = try std.fmt.allocPrint(arena, "{{\"schemaVersion\":2,\"mediaType\":\"{s}\",\"config\":{{\"digest\":\"{s}\",\"size\":{d}}},\"layers\":[{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"{s}\",\"size\":{d}}}]}}", .{
        oci.media.oci_manifest, &oci.digestOf(config), config.len, &oci.digestOf(gz.written()), gz.written().len,
    });
    const index = try std.fmt.allocPrint(arena, "{{\"schemaVersion\":2,\"manifests\":[{{\"digest\":\"sha256:{s}\",\"size\":1,\"platform\":{{\"os\":\"linux\",\"architecture\":\"amd64\"}}}},{{\"digest\":\"{s}\",\"size\":{d},\"platform\":{{\"os\":\"linux\",\"architecture\":\"arm64\",\"variant\":\"v8\"}}}}]}}", .{
        "0" ** 64, &oci.digestOf(manifest), manifest.len,
    });

    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var fake: FakeRegistry = .{
        .io = io,
        .servers = .{ try address.listen(io, .{ .reuse_address = true }), try address.listen(io, .{ .reuse_address = true }) },
        .index = index,
        .manifest = manifest,
        .config = config,
        .layer = gz.written(),
        .gpa = gpa,
    };
    defer fake.log.deinit(gpa);
    var tasks: [2]Io.Future(void) = undefined;
    for (0..2) |i| {
        fake.ports[i] = fake.servers[i].socket.address.getPort();
        tasks[i] = try io.concurrent(FakeRegistry.serve, .{ &fake, i });
    }
    defer for (0..2) |i| {
        tasks[i].cancel(io);
        fake.servers[i].deinit(io);
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/cache", .{tmp.sub_path});
    const ref = try Reference.parse(arena, try std.fmt.allocPrint(arena, "127.0.0.1:{d}/test/img:v1", .{fake.ports[0]}));
    var log_buffer: [4096]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);

    var client: Client = .init(gpa, arena, io, ref, .{ .cache = cache, .plain_http = true }, &log);
    defer client.deinit();
    const img = try client.pull();
    try testing.expectEqualStrings(&oci.digestOf(manifest), img.digest.?);
    try testing.expectEqualStrings("/hello", img.config.config.?.Cmd.?[0]);
    try testing.expectEqual(1, img.layers.len);
    try testing.expectEqual(gz.written().len, img.layers[0].blob.size);
    try testing.expect(client.downloaded >= gz.written().len + manifest.len + index.len + config.len);
    // The token was fetched once, and the CDN got no credentials (it answers 400 otherwise).
    try testing.expectEqual(1, std.mem.count(u8, fake.log.items, "/token?"));
    try testing.expect(std.mem.indexOf(u8, fake.log.items, "/cdn/layer?sig=x -\n") != null);
    // The layer unpacks to the tar it was made from.
    const unpacked = try oci.unpackLayer(arena, io, img.layers[0], cache);
    try testing.expectEqual(.gzip, unpacked.compression);
    try testing.expectEqualStrings(layer_tar.written(), try oci.readBlob(arena, io, unpacked.blob, 1 << 20));

    // A second pull downloads no blobs.
    var again: Client = .init(gpa, arena, io, ref, .{ .cache = cache, .plain_http = true }, &log);
    defer again.deinit();
    _ = try again.pull();
    try testing.expectEqual(2, again.cached_blobs);
    try testing.expectEqual(1, std.mem.count(u8, fake.log.items, "/cdn/"));

    // A corrupted blob is refused and not cached.
    try tmp.dir.deleteTree(io, "cache");
    fake.corrupt = true;
    var bad: Client = .init(gpa, arena, io, ref, .{ .cache = cache, .plain_http = true }, &log);
    defer bad.deinit();
    try testing.expectError(error.DigestMismatch, bad.pull());
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "cache/blobs/sha256/{s}", .{(try oci.digestHex(img.layers[0].digest.?))}), .{}));

    // No such platform, no such manifest.
    var other: Client = .init(gpa, arena, io, ref, .{ .cache = cache, .plain_http = true, .platform = .{ .architecture = "riscv64", .variant = "" } }, &log);
    defer other.deinit();
    try testing.expectError(error.NoMatchingPlatform, other.pull());
    try testing.expect(std.mem.indexOf(u8, log.buffered(), "it has: linux/amd64, linux/arm64/v8") != null);
    const missing = try Reference.parse(arena, try std.fmt.allocPrint(arena, "127.0.0.1:{d}/test/img@sha256:{s}", .{ fake.ports[0], "0" ** 64 }));
    var none: Client = .init(gpa, arena, io, missing, .{ .cache = cache, .plain_http = true }, &log);
    defer none.deinit();
    try testing.expectError(error.NotFound, none.pull());
}
