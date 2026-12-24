//! Pulls images from an OCI registry (the Distribution API, "/v2/"): image references, the
//! WWW-Authenticate challenge and the anonymous (or basic-auth) bearer token, the index and the
//! platform's manifest, and the blobs, each checked against its digest and kept in a cache
//! directory by digest, so a second pull downloads only what changed.
//!
//! Credentials ("user:password") are only ever sent: they aren't logged or put in errors. Where
//! they go: to the registry the reference names (its scheme, host and port), or to the token
//! endpoint the registry's own challenge names. That one is often on another host (Docker Hub's
//! is auth.docker.io), and the registry may choose it: it could ask for the credentials itself. A
//! host the registry only redirects to (a blob's CDN) may not: its challenge is answered without
//! them. What a challenge gave (a token, or the credentials for Basic) goes to the origin that
//! asked, and nowhere else.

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

/// The most an image's config may take.
const max_config = 4 << 20;

pub const Options = struct {
    /// The blob cache directory (blobs/sha256/<hex>).
    cache: []const u8,
    /// "user:password" for the registry (null: anonymous).
    auth: ?[]const u8 = null,
    /// http:// instead of https:// (a local test registry).
    plain_http: bool = false,
    platform: oci.Platform = .{},
    /// The most the image's blobs may take together, by the manifest.
    max_size: u64 = oci.max_unpacked,
};

/// Where a URL's request goes: its scheme, host and port. (From the parsed URL the request is
/// made with, so there is one reading of it.)
const Origin = struct {
    tls: bool,
    host: []const u8,
    port: u16,

    fn of(arena: std.mem.Allocator, uri: std.Uri) error{ BadUrl, OutOfMemory }!Origin {
        const tls = if (std.mem.eql(u8, uri.scheme, "https")) true else if (std.mem.eql(u8, uri.scheme, "http")) false else return error.BadUrl;
        const host = uri.getHostAlloc(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadUrl,
        };
        return .{ .tls = tls, .host = host.bytes, .port = uri.port orelse if (tls) 443 else 80 };
    }

    fn same(a: Origin, b: Origin) bool {
        return a.tls == b.tls and a.port == b.port and std.ascii.eqlIgnoreCase(a.host, b.host);
    }

    pub fn format(o: Origin, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}://{s}", .{ if (o.tls) "https" else "http", o.host });
        if (o.port != @as(u16, if (o.tls) 443 else 80)) try w.print(":{d}", .{o.port});
    }
};

pub const Client = struct {
    arena: std.mem.Allocator,
    io: Io,
    http: http.Client,
    options: Options,
    ref: Reference,
    log: *Io.Writer,
    /// The Authorization header's values: what each origin's challenge gave.
    authorizations: std.ArrayList(struct { origin: Origin, value: []const u8 }) = .empty,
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
        // The sizes are the manifest's word, and as much is downloaded: before that.
        var total: u64 = 0;
        for (manifest.layers) |d| total +|= d.size;
        if (total > c.options.max_size) {
            try c.log.print("{f}: {d:.1} MiB of layers, more than the {d:.0} MiB allowed\n", .{ c.ref, mib(total), mib(c.options.max_size) });
            return error.ImageTooLarge;
        }
        if (manifest.config.size > max_config) return error.BadManifest;
        const config_path = try c.blob(manifest.config);
        const config_bytes = try oci.readBlob(c.arena, c.io, config_path, max_config);
        const config = try oci.parseConfig(c.arena, config_bytes);
        try oci.checkImage(config, manifest.layers.len, platform);
        const layers = try c.arena.alloc(oci.Layer, manifest.layers.len);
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
        const response = try c.get(try c.url("manifests/{s}", .{reference}), oci.media.accept, &body.writer, 4 << 20, .registry);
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
            const size = if (c.get(try c.url("blobs/{s}", .{d.digest}), null, &hashed.writer, d.size, .registry)) |r| r.size else |err| {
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

    const Authorization = union(enum) {
        /// To the registry: what challenges gave before, and those of this request are answered.
        registry,
        /// To a token endpoint: the credentials' header value, if they may go there. It can't ask
        /// for a token itself.
        token: ?[]const u8,
    };

    /// GETs `target` into `out` (at most `limit` bytes): follows redirects (each origin gets only
    /// the authorization meant for it, and none may lead from https to http) and answers
    /// authentication challenges.
    fn get(c: *Client, target: []const u8, accept: ?[]const u8, out: *Io.Writer, limit: u64, auth: Authorization) !Response {
        var uri = std.Uri.parse(target) catch return error.BadUrl;
        const first: Origin = try .of(c.arena, uri);
        var origin = first;
        var redirects: u32 = 0;
        var challenges: u32 = 0;
        while (true) {
            var headers: [1]http.Header = undefined;
            var n_headers: usize = 0;
            if (accept) |a| {
                headers[0] = .{ .name = "accept", .value = a };
                n_headers = 1;
            }
            const authorization: ?[]const u8 = switch (auth) {
                .registry => for (c.authorizations.items) |a| {
                    if (a.origin.same(origin)) break a.value;
                } else null,
                .token => |credentials| if (origin.same(first)) credentials else null,
            };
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
                    if (auth == .token) return error.Unauthorized;
                    challenges += 1;
                    var it = response.head.iterateHeaders();
                    const value = while (it.next()) |h| {
                        if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) break try c.arena.dupe(u8, h.value);
                    } else return error.Unauthorized;
                    // (`first` is the registry.) The credentials are for its own challenge only.
                    const elsewhere = !origin.same(first);
                    const credentials = if (elsewhere) null else c.options.auth;
                    (if (challenges > 2) error.Unauthorized else c.authenticate(origin, value, credentials)) catch |err| {
                        if (elsewhere) switch (err) {
                            error.CredentialsNeeded, error.Unauthorized, error.Forbidden => try c.log.print(
                                "{f} redirects to {f}, which wants credentials: they only go to the registry in the image's name\n",
                                .{ first, origin },
                            ),
                            else => {},
                        };
                        return err;
                    };
                },
                .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                    redirects += 1;
                    if (redirects > 5) return error.TooManyRedirects;
                    const next = response.head.location orelse return error.BadRedirect;
                    uri = redirected(c.arena, uri, next) catch |err| {
                        if (err == error.InsecureRedirect) try c.log.print("{f} redirects to http: refused\n", .{origin});
                        return err;
                    };
                    origin = try .of(c.arena, uri);
                },
                .not_found => return error.NotFound,
                .too_many_requests => return error.TooManyRequests,
                .forbidden => return error.Forbidden,
                else => {
                    try c.log.print("{f}: HTTP {d}\n", .{ origin, @intFromEnum(status) });
                    return error.HttpError;
                },
            }
        }
    }

    /// Answers the challenge of `origin`, for its requests from now on.
    fn authenticate(c: *Client, origin: Origin, header: []const u8, auth: ?[]const u8) anyerror!void {
        const value = try c.answer(header, auth);
        for (c.authorizations.items) |*a| {
            if (a.origin.same(origin)) {
                a.value = value;
                return;
            }
        }
        try c.authorizations.append(c.arena, .{ .origin = origin, .value = value });
    }

    /// The Authorization header's value for a challenge: a bearer token from the realm
    /// (anonymous, or for `auth`, "user:password"), or `auth` as Basic.
    fn answer(c: *Client, header: []const u8, auth: ?[]const u8) anyerror![]const u8 {
        const challenge = try Challenge.parse(c.arena, header);
        const basic: ?[]const u8 = if (auth) |creds| basic: {
            const Base64 = std.base64.standard.Encoder;
            const value = try c.arena.alloc(u8, "Basic ".len + Base64.calcSize(creds.len));
            @memcpy(value[0..6], "Basic ");
            _ = Base64.encode(value[6..], creds);
            break :basic value;
        } else null;
        switch (challenge.scheme) {
            .basic => return basic orelse error.CredentialsNeeded,
            .other => return error.UnsupportedAuth,
            .bearer => {
                const scope = try std.fmt.allocPrint(c.arena, "repository:{s}:pull", .{c.ref.repository});
                const token_url = try tokenUrl(c.arena, challenge, scope);
                const realm: Origin = try .of(c.arena, std.Uri.parse(token_url) catch return error.BadUrl);
                if (!realm.tls and !c.options.plain_http) return error.InsecureTokenRealm;
                var body: Io.Writer.Allocating = .init(c.arena);
                _ = c.get(token_url, null, &body.writer, 1 << 20, .{ .token = basic }) catch |err| switch (err) {
                    error.Unauthorized, error.Forbidden => return if (basic != null) error.BadCredentials else err,
                    else => return err,
                };
                const Token = struct { token: ?[]const u8 = null, access_token: ?[]const u8 = null };
                const t = std.json.parseFromSliceLeaky(Token, c.arena, body.written(), .{ .ignore_unknown_fields = true }) catch return error.BadToken;
                const token = t.token orelse t.access_token orelse return error.BadToken;
                return std.fmt.allocPrint(c.arena, "Bearer {s}", .{token});
            },
        }
    }
};

/// Where a redirect from `from` to `location` (absolute, or relative to `from`) leads: never from
/// https to http.
fn redirected(arena: std.mem.Allocator, from: std.Uri, location: []const u8) error{ BadRedirect, InsecureRedirect, OutOfMemory }!std.Uri {
    // Resolved in place: the new URL, then room for its path merged with the old one.
    const old_path = switch (from.path) {
        inline else => |p| p,
    };
    var buffer = try arena.alloc(u8, 2 * location.len + old_path.len + 1);
    @memcpy(buffer[0..location.len], location);
    const to = from.resolveInPlace(location.len, &buffer) catch return error.BadRedirect;
    if (std.mem.eql(u8, to.scheme, "https")) return to;
    if (!std.mem.eql(u8, to.scheme, "http")) return error.BadRedirect;
    return if (std.mem.eql(u8, from.scheme, "https")) error.InsecureRedirect else to;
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
}

test Origin {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const of = struct {
        fn f(a: std.mem.Allocator, url: []const u8) !Origin {
            return .of(a, try std.Uri.parse(url));
        }
    }.f;
    const a = try of(arena, "https://user@example.com:5000/v2/?x");
    try testing.expectEqualStrings("example.com", a.host);
    try testing.expectEqual(5000, a.port);
    try testing.expect(a.same(try of(arena, "https://EXAMPLE.com:5000")));
    try testing.expect((try of(arena, "https://r.io/a")).same(try of(arena, "https://r.io:443/b")));
    for ([_][]const u8{ "http://example.com:5000", "https://example.com", "https://example.com:5000@evil.org:5000", "https://www.example.com:5000" }) |other| {
        try testing.expect(!a.same(try of(arena, other)));
    }
    try testing.expectError(error.BadUrl, of(arena, "ftp://example.com/"));
    try testing.expectEqualStrings("https://example.com:5000", try std.fmt.allocPrint(arena, "{f}", .{a}));
    try testing.expectEqualStrings("http://r.io", try std.fmt.allocPrint(arena, "{f}", .{try of(arena, "http://r.io:80/")}));
}

test redirected {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const from = try std.Uri.parse("https://r.io:5000/v2/a/blobs/x?q");
    for ([_][2][]const u8{
        .{ "https://cdn.io/b%2Fc?sig=a%2Bb", "https://cdn.io/b%2Fc?sig=a%2Bb" },
        .{ "/b?c", "https://r.io:5000/b?c" },
        .{ "y", "https://r.io:5000/v2/a/blobs/y" },
        // Another host, though it starts with a slash.
        .{ "//cdn.io/b", "https://cdn.io/b" },
    }) |case| {
        const to = try redirected(arena, from, case[0]);
        try testing.expectEqualStrings(case[1], try std.fmt.allocPrint(arena, "{f}", .{to.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })}));
    }
    try testing.expectError(error.InsecureRedirect, redirected(arena, from, "http://r.io:5000/v2/a/blobs/x"));
    try testing.expectError(error.InsecureRedirect, redirected(arena, from, "http://cdn.io/"));
    try testing.expectError(error.BadRedirect, redirected(arena, from, "ftp://cdn.io/"));
    const plain = try std.Uri.parse("http://localhost:5000/v2/");
    try testing.expectEqualStrings("http", (try redirected(arena, plain, "http://cdn.io/")).scheme);
    try testing.expectEqualStrings("https", (try redirected(arena, plain, "https://cdn.io/")).scheme);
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
    const unpacked = try oci.unpackLayer(arena, io, img.layers[0], cache, 1 << 20);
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

/// A registry on 127.0.0.1 whose token endpoint is on another host (a second port), and whose
/// manifests redirect to a third: what each of them gets as Authorization.
const RedirectingRegistry = struct {
    io: Io,
    gpa: std.mem.Allocator,
    servers: [3]Io.net.Server,
    ports: [3]u16 = undefined,
    /// The third host's challenge, the port of its realm in it as "PORT".
    challenge: []const u8 = "",
    /// The registry wants the credentials themselves, not a token.
    basic: bool = false,
    manifest: []const u8 = "{}",
    log: std.ArrayList(u8) = .empty,

    fn serve(f: *RedirectingRegistry, which: usize) void {
        while (true) {
            const stream = f.servers[which].accept(f.io) catch return;
            defer stream.close(f.io);
            var recv: [8 << 10]u8 = undefined;
            var send: [8 << 10]u8 = undefined;
            var reader = stream.reader(f.io, &recv);
            var writer = stream.writer(f.io, &send);
            var server: http.Server = .init(&reader.interface, &writer.interface);
            var request = server.receiveHead() catch continue;
            f.handle(which, &request) catch continue;
        }
    }

    fn handle(f: *RedirectingRegistry, which: usize, request: *http.Server.Request) !void {
        const path = request.head.target[0 .. std.mem.indexOfScalar(u8, request.head.target, '?') orelse request.head.target.len];
        var auth: []const u8 = "-";
        var it = request.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            auth = h.value;
        };
        try f.log.print(f.gpa, "{d}{s} {s}\n", .{ which, path, auth });
        var buffer: [256]u8 = undefined;
        if (std.mem.eql(u8, path, "/token")) {
            const token = try std.fmt.bufPrint(&buffer, "{{\"token\":\"{s}\"}}", .{if (auth.len > 1) "private" else "anonymous"});
            return request.respond(token, .{ .keep_alive = false });
        }
        if (which == 0 and std.mem.eql(u8, auth, if (f.basic) "Basic dXNlcjpwYXNz" else "Bearer private")) {
            const location = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/m", .{f.ports[2]});
            return request.respond("", .{ .keep_alive = false, .status = .found, .extra_headers = &.{.{ .name = "location", .value = location }} });
        }
        if (which == 2 and std.mem.eql(u8, auth, "Bearer anonymous")) return request.respond(f.manifest, .{ .keep_alive = false });
        const challenge = if (which == 0 and f.basic)
            "Basic realm=\"r\""
        else if (which == 0)
            try std.fmt.bufPrint(&buffer, "Bearer realm=\"http://127.0.0.1:{d}/token\"", .{f.ports[1]})
        else if (std.mem.eql(u8, f.challenge, "bearer"))
            try std.fmt.bufPrint(&buffer, "Bearer realm=\"http://127.0.0.1:{d}/token\"", .{f.ports[2]})
        else
            f.challenge;
        return request.respond("", .{ .keep_alive = false, .status = .unauthorized, .extra_headers = &.{.{ .name = "www-authenticate", .value = challenge }} });
    }
};

test "credentials: to the registry's token endpoint, not to a host it redirects to" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var fake: RedirectingRegistry = .{ .io = io, .gpa = gpa, .servers = undefined };
    for (&fake.servers, &fake.ports) |*s, *port| {
        s.* = try address.listen(io, .{ .reuse_address = true });
        port.* = s.socket.address.getPort();
    }
    defer fake.log.deinit(gpa);
    var tasks: [3]Io.Future(void) = undefined;
    for (0..3) |i| tasks[i] = try io.concurrent(RedirectingRegistry.serve, .{ &fake, i });
    defer for (0..3) |i| {
        tasks[i].cancel(io);
        fake.servers[i].deinit(io);
    };
    const ref = try Reference.parse(arena, try std.fmt.allocPrint(arena, "127.0.0.1:{d}/a", .{fake.ports[0]}));
    var log_buffer: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);

    const basic = "Basic dXNlcjpwYXNz"; // user:pass
    const registry = "0/v2/a/manifests/latest -\n1/token " ++ basic ++ "\n0/v2/a/manifests/latest Bearer private\n2/m -\n";
    // Another host that wants a token gets one without the credentials, for itself only.
    fake.challenge = "bearer";
    var client: Client = .init(gpa, arena, io, ref, .{ .cache = "", .plain_http = true, .auth = "user:pass" }, &log);
    defer client.deinit();
    try testing.expectEqualStrings("{}", (try client.getManifest("latest", null)).bytes);
    try testing.expectEqualStrings(registry ++ "2/token -\n2/m Bearer anonymous\n", fake.log.items);
    fake.log.clearRetainingCapacity();
    _ = try client.getManifest("latest", null);
    try testing.expectEqualStrings("0/v2/a/manifests/latest Bearer private\n2/m Bearer anonymous\n", fake.log.items);
    // One that wants the credentials themselves doesn't get them.
    fake.log.clearRetainingCapacity();
    fake.challenge = "Basic realm=\"x\"";
    var other: Client = .init(gpa, arena, io, ref, .{ .cache = "", .plain_http = true, .auth = "user:pass" }, &log);
    defer other.deinit();
    try testing.expectError(error.CredentialsNeeded, other.getManifest("latest", null));
    try testing.expectEqualStrings(registry, fake.log.items);
    // (The log says why.)
    try testing.expectEqualStrings(try std.fmt.allocPrint(
        arena,
        "http://127.0.0.1:{d} redirects to http://127.0.0.1:{d}, which wants credentials: they only go to the registry in the image's name\n",
        .{ fake.ports[0], fake.ports[2] },
    ), log.buffered());

    // A registry that wants them itself gets them, and the host it redirects to doesn't.
    fake.log.clearRetainingCapacity();
    fake.challenge = "bearer";
    fake.basic = true;
    var private: Client = .init(gpa, arena, io, ref, .{ .cache = "", .plain_http = true, .auth = "user:pass" }, &log);
    defer private.deinit();
    _ = try private.getManifest("latest", null);
    try testing.expectEqualStrings("0/v2/a/manifests/latest -\n0/v2/a/manifests/latest " ++ basic ++ "\n2/m -\n2/token -\n2/m Bearer anonymous\n", fake.log.items);
    fake.basic = false;

    // More than the image may take, by its manifest: nothing of it is downloaded.
    fake.log.clearRetainingCapacity();
    fake.manifest = "{\"schemaVersion\":2,\"mediaType\":\"" ++ oci.media.oci_manifest ++ "\",\"config\":{\"digest\":\"sha256:" ++ "0" ** 64 ++ "\",\"size\":2}," ++
        "\"layers\":[{\"digest\":\"sha256:" ++ "1" ** 64 ++ "\",\"size\":18446744073709551615},{\"digest\":\"sha256:" ++ "2" ** 64 ++ "\",\"size\":2}]}";
    try testing.expectError(error.ImageTooLarge, client.pull());
    try testing.expectEqualStrings("0/v2/a/manifests/latest Bearer private\n2/m Bearer anonymous\n", fake.log.items);
}
