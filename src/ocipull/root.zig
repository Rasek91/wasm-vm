//! The page's OCI pull (`#oci=<ref>`): an image straight from a registry that allows CORS,
//! made into the disk `wasm-vm image --oci` would make, in the browser (web/oci-worker.js runs
//! this module, ocipull.wasm, in a worker of its own).
//!
//! JS does the I/O (fetch() and OPFS: the build reads and writes OPFS files through `Files`, JS's
//! sync access handles) and this module the rest, with the image tools' own code
//! (src/image): the reference, the WWW-Authenticate challenge and the bearer token (anonymous,
//! or for credentials the page was given: those stay in JS, this module only knows there are some),
//! the index (picking linux/arm64) and the manifest, the config, every digest, the layers
//! (gzip or zstd) stacked with whiteouts and opaque directories, the container's runtime files
//! and what it runs, the ext4 filesystem, its chunks (as vm.json lists them), and the
//! initramfs's /container/ that the image's /init runs. The tree refers to the files' data where
//! it is (the blobs, the tars decompressed next to them), so the memory holds metadata only.
//!
//! The order of a pull (web/oci-worker.js):
//!   start(ref) -> the manifest's URL; GET it (a 401's challenge -> `challenge` -> the token's
//!   URL (GET it, with the credentials if any -> `token`, then again), or Basic: the credentials
//!   on every request from then on; a 404 -> `nextBase` -> the URL with the registry under
//!   a path prefix, while there is one); `document` -> the platform's manifest's URL (an index:
//!   GET that) or the layers and the config's URL; GET the config -> `config`; each layer
//!   downloaded with `hashBegin`/`hashUpdate`/`hashCheck`, then `layer` (all of them, base
//!   first, each from its blob in a file of JS, decompressed into another); `finish` -> the
//!   disk's chunks; `chunk` for each (compressed for the pack); `diskJson` and `runJson` to keep;
//!   `container` (any time later, with the kept run) -> the cpio for the initramfs.
//! Failures leave a message for the page (`Pull.message`).

const std = @import("std");
const builtin = @import("builtin");
const image = @import("image");
const oci = image.oci;
const registry = image.registry;
const ext4 = image.ext4;
const chunk = image.chunk;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The disk as `wasm-vm image` makes it by default.
pub const chunk_size = 128 << 10;
pub const free_bytes = 256 << 20;
pub const hostname = "wasm-vm";
/// The default limit on the layers (compressed and unpacked; `#oci=...&max=<MiB>`): what the
/// browser's storage for the page has to hold, about twice over while the disk is built (the
/// layers' tars, then the disk).
pub const default_max = 8192 << 20;
/// The pack's compression (deflate-raw, the chunks of `wasm-vm image`'s format): a fast level,
/// the build compresses every chunk of the disk.
pub const pack_level: std.compress.flate.Compress.Options = .level_1;

/// An image reference as the page takes it: one as `wasm-vm image --oci` takes it, after an
/// optional "http://" (a local registry) or "https://" (the default).
///
/// A registry may also live under a path rather than at its host's root (a static one on GitHub
/// Pages: https://owner.github.io/site/registry/v2/...): "host/site/registry/name:tag" is first
/// the repository "site/registry/name" at the root, as a registry reads it, and if that isn't
/// found (`shorter`), the repository "registry/name" under "/site", then "name" under
/// "/site/registry".
pub const Ref = struct {
    ref: registry.Reference,
    scheme: []const u8,
    /// The API's base URL: "https://host[/prefix]/v2/repository/".
    base: []const u8,
    /// The reference in full ("https://docker.io/library/alpine:latest"), the cache's key.
    name: []const u8,
    /// The path before "/v2/" ("" at the host's root, else "/site/registry").
    prefix: []const u8 = "",

    pub fn parse(arena: std.mem.Allocator, text: []const u8) registry.Reference.Error!Ref {
        var rest = std.mem.trim(u8, text, " ");
        var scheme: []const u8 = "https";
        for ([_][]const u8{ "http", "https" }) |s| {
            if (rest.len > s.len + 3 and std.ascii.startsWithIgnoreCase(rest, s) and std.mem.startsWith(u8, rest[s.len..], "://")) {
                scheme = s;
                rest = rest[s.len + 3 ..];
            }
        }
        const ref = try registry.Reference.parse(arena, rest);
        return .{
            .ref = ref,
            .scheme = scheme,
            .base = try std.fmt.allocPrint(arena, "{s}://{s}/v2/{s}/", .{ scheme, ref.host(), ref.repository }),
            .name = try std.fmt.allocPrint(arena, "{s}://{f}", .{ scheme, ref }),
        };
    }

    /// The repository's first path segment as part of the registry's path prefix instead:
    /// false if the repository has one segment only (or the registry is Docker Hub's).
    pub fn shorter(r: *Ref, arena: std.mem.Allocator) error{OutOfMemory}!bool {
        if (std.mem.eql(u8, r.ref.registry, registry.docker_hub)) return false;
        const slash = std.mem.indexOfScalar(u8, r.ref.repository, '/') orelse return false;
        r.prefix = try std.fmt.allocPrint(arena, "{s}/{s}", .{ r.prefix, r.ref.repository[0..slash] });
        r.ref.repository = r.ref.repository[slash + 1 ..];
        r.base = try std.fmt.allocPrint(arena, "{s}://{s}{s}/v2/{s}/", .{ r.scheme, r.ref.host(), r.prefix, r.ref.repository });
        return true;
    }
};

pub const Error = error{ Failed, OutOfMemory };

/// Whether credentials may go to `host` (with its port, if any) over `scheme`: over https, or to
/// this machine (a local registry).
pub fn secure(scheme: []const u8, host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return true;
    const name = if (std.mem.startsWith(u8, host, "[")) host[0 .. (std.mem.indexOfScalar(u8, host, ']') orelse host.len - 1) + 1] else host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];
    if (std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.eql(u8, name, "[::1]")) return true;
    // 127.0.0.0/8 as an address (not a name that starts so).
    if (!std.mem.startsWith(u8, name, "127.")) return false;
    for (name) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return false;
    return true;
}

/// The files of a pull: JS's OPFS files (sync access handles), by id (`Pull.file`).
pub const Files = struct {
    ctx: ?*anyopaque = null,
    /// Up to `dst.len` bytes at `at` (fewer: the file's end).
    read: *const fn (ctx: ?*anyopaque, id: u32, dst: []u8, at: u64) error{InputOutput}!usize,
    write: *const fn (ctx: ?*anyopaque, id: u32, src: []const u8, at: u64) error{InputOutput}!void,
};

/// `dst.len` bytes of file `id` at `at`, fewer only at its end.
fn readAll(files: Files, id: u32, dst: []u8, at: u64) error{InputOutput}!usize {
    var n: usize = 0;
    while (n < dst.len) {
        const got = try files.read(files.ctx, id, dst[n..], at + n);
        if (got == 0) break;
        n += got;
    }
    return n;
}

/// The first `size` bytes of a file as a reader; `discard` skips without reading.
const FileReader = struct {
    files: Files,
    id: u32,
    pos: u64 = 0,
    size: u64,
    /// A read failed (rather than the data being bad).
    failed: bool = false,
    interface: std.Io.Reader,

    fn init(files: Files, id: u32, size: u64, buffer: []u8) FileReader {
        return .{ .files = files, .id = id, .size = size, .interface = .{
            .vtable = &.{ .stream = stream, .discard = discard },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const f: *FileReader = @alignCast(@fieldParentPtr("interface", r));
        if (f.pos >= f.size) return error.EndOfStream;
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const want: usize = @intCast(@min(dest.len, f.size - f.pos));
        const n = f.files.read(f.files.ctx, f.id, dest[0..want], f.pos) catch {
            f.failed = true;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        f.pos += n;
        w.advance(n);
        return n;
    }

    fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        const f: *FileReader = @alignCast(@fieldParentPtr("interface", r));
        if (f.pos >= f.size) return error.EndOfStream;
        const n: usize = @intCast(@min(f.size - f.pos, limit.toInt() orelse std.math.maxInt(usize)));
        f.pos += n;
        return n;
    }
};

/// A file as a writer, from its start.
const FileWriter = struct {
    files: Files,
    id: u32,
    pos: u64 = 0,
    interface: std.Io.Writer,

    fn init(files: Files, id: u32, buffer: []u8) FileWriter {
        return .{ .files = files, .id = id, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn put(f: *FileWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        f.files.write(f.files.ctx, f.id, bytes, f.pos) catch return error.WriteFailed;
        f.pos += bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const f: *FileWriter = @alignCast(@fieldParentPtr("interface", w));
        try f.put(w.buffered());
        w.end = 0;
        if (data.len > 1) {
            try f.put(data[0]);
            return data[0].len;
        }
        for (0..splat) |_| try f.put(data[0]);
        return data[0].len * splat;
    }
};

pub const Pull = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    ref: Ref,
    platform: oci.Platform = .{},
    /// The most layer bytes, compressed and unpacked.
    max: u64,
    /// Whether the page has credentials for the registry (`#oci=...&auth=`): JS has them and
    /// sends them; this only changes what a challenge asks for and what the failures say.
    credentials: bool = false,
    /// Why the last call failed.
    message: std.ArrayList(u8) = .empty,
    /// The manifest being fetched: its digest if it is known (fetched by digest).
    want: ?[]const u8 = null,
    manifest_digest: ?[]const u8 = null,
    manifest: ?oci.Manifest = null,
    config: ?oci.Config = null,
    /// A download's digest, as it comes in.
    hash: Sha256 = .init(.{}),
    hashed: u64 = 0,
    /// The build's files (JS's, in OPFS): the layers' blobs and their uncompressed tars, by id
    /// (`file`), their names in `names`. The tree's file data stays in them (`tree.Data.range`,
    /// the path being the file's name), read through `tree.reader` when the disk is made.
    files: ?Files = null,
    names: std.ArrayList([]const u8) = .empty,
    /// The build: the layers stacked into `tree`.
    tree: ?image.tree.Tree = null,
    merge: ?oci.Merge = null,
    layers_added: usize = 0,
    unpacked: u64 = 0,
    run: ?oci.Run = null,
    fs: ?ext4.Image = null,
    /// The chunks: their hashes (null: zero) and where each unique one is in the pack (its slot).
    chunks: []?chunk.Hash = &.{},
    slots: []?u32 = &.{},
    seen: std.AutoHashMapUnmanaged(chunk.Hash, u32) = .empty,
    n_slots: u32 = 0,
    /// The chunk rendered last, and the same compressed (deflate-raw: the pack's).
    buffer: []u8 = &.{},
    packed_bytes: []u8 = &.{},
    packed_len: usize = 0,
    compress: ?*std.compress.flate.Compress = null,
    window: []u8 = &.{},
    /// Where each slot starts in the pack, and where the pack ends (after the last slot).
    offsets: std.ArrayList(u64) = .empty,

    pub fn init(gpa: std.mem.Allocator, text: []const u8, max: u64) Error!*Pull {
        const p = try gpa.create(Pull);
        p.* = .{ .gpa = gpa, .arena_state = .init(gpa), .ref = undefined, .max = max };
        // The reference's parts are slices of the text: keep it.
        const owned = p.arena().dupe(u8, text) catch {
            p.deinit();
            return error.OutOfMemory;
        };
        p.ref = Ref.parse(p.arena(), owned) catch |err| switch (err) {
            error.OutOfMemory => {
                p.deinit();
                return error.OutOfMemory;
            },
            error.BadReference => {
                p.fail("{s}: not an image reference (name[:tag] or name@sha256:<digest>, with a registry first if not Docker Hub, e.g. ghcr.io/owner/name:tag)", .{text}) catch |e| switch (e) {
                    error.Failed => {},
                    error.OutOfMemory => {
                        p.deinit();
                        return error.OutOfMemory;
                    },
                };
                return p;
            },
        };
        return p;
    }

    pub fn deinit(p: *Pull) void {
        const gpa = p.gpa;
        if (image.tree.reader) |r| if (r.ctx == @as(*anyopaque, p)) {
            image.tree.reader = null;
        };
        if (p.merge) |*m| m.deinit();
        if (p.fs) |*f| f.deinit();
        p.names.deinit(gpa);
        p.seen.deinit(gpa);
        gpa.free(p.chunks);
        gpa.free(p.slots);
        gpa.free(p.buffer);
        gpa.free(p.packed_bytes);
        gpa.free(p.window);
        if (p.compress) |c| gpa.destroy(c);
        p.offsets.deinit(gpa);
        p.message.deinit(gpa);
        p.arena_state.deinit();
        gpa.destroy(p);
    }

    fn arena(p: *Pull) std.mem.Allocator {
        return p.arena_state.allocator();
    }

    fn fail(p: *Pull, comptime fmt: []const u8, args: anytype) Error!void {
        p.message.clearRetainingCapacity();
        try p.message.print(p.gpa, fmt, args);
        return error.Failed;
    }

    /// Whether `init` failed (`message` says why).
    pub fn failed(p: *const Pull) bool {
        return p.message.items.len > 0;
    }

    pub fn manifestUrl(p: *Pull, reference: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(p.arena(), "{s}manifests/{s}", .{ p.ref.base, reference });
    }

    pub fn blobUrl(p: *Pull, digest: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(p.arena(), "{s}blobs/{s}", .{ p.ref.base, digest });
    }

    /// The first request: the tag's (or digest's) manifest or index, or the manifest or index
    /// `pin` (a digest the tag had before: a replay pulls what the recording did).
    pub fn first(p: *Pull, pin: ?[]const u8) Error![]const u8 {
        if (pin) |d| _ = oci.digestHex(d) catch try p.fail("{s}: a bad digest to pull ({s})", .{ p.ref.name, d });
        if (p.credentials) try p.checkCredentials();
        p.want = if (pin) |d| try p.arena().dupe(u8, d) else p.ref.ref.digest;
        return p.manifestUrl(p.want orelse p.ref.ref.tag);
    }

    /// Fails if the credentials can't go to the registry: not over https, nor to this machine.
    pub fn checkCredentials(p: *Pull) Error!void {
        if (!secure(p.ref.scheme, p.ref.ref.host()))
            try p.fail("{s}: &auth= isn't sent to a registry without TLS: only to https:// registries, or to one on this machine (localhost, 127.0.0.1, [::1])", .{p.ref.name});
    }

    /// The first request was a 404 (from a registry that wanted no token): the URL to try
    /// instead, with the registry under a longer path (`Ref.shorter`), or null if there is none.
    pub fn nextBase(p: *Pull) Error!?[]const u8 {
        if (!try p.ref.shorter(p.arena())) return null;
        return try p.manifestUrl(p.want orelse p.ref.ref.tag);
    }

    pub const Answer = union(enum) {
        /// GET the token endpoint at this URL (with the credentials as Basic, if there are any).
        token_url: []const u8,
        /// Send the credentials (Basic) with every request to the registry.
        basic,
    };

    /// A 401's WWW-Authenticate header: how to answer it.
    pub fn challenge(p: *Pull, header: []const u8) Error!Answer {
        const c = registry.Challenge.parse(p.arena(), header) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadChallenge => {
                try p.fail("{s}: the registry wants credentials, and its challenge can't be read ({s})", .{ p.ref.name, header });
                unreachable;
            },
        };
        switch (c.scheme) {
            .bearer => {},
            .basic => {
                if (p.credentials) return .basic;
                try p.fail("{s}: authentication required: the registry wants a user name and password (no anonymous pulls): give them with #oci=...&auth=<user>:<token> (or &auth=<user> to be asked), or use wasm-vm image --oci --auth on the host", .{p.ref.name});
            },
            .other => try p.fail("{s}: the registry wants an authentication the page doesn't do ({s})", .{ p.ref.name, header }),
        }
        const scope = try std.fmt.allocPrint(p.arena(), "repository:{s}:pull", .{p.ref.ref.repository});
        const url = try registry.tokenUrl(p.arena(), c, scope);
        if (std.mem.eql(u8, p.ref.scheme, "https") and !std.ascii.startsWithIgnoreCase(url, "https://"))
            try p.fail("{s}: the registry's token endpoint isn't https ({s})", .{ p.ref.name, url });
        if (p.credentials) {
            const after = (std.mem.indexOf(u8, url, "://") orelse 0) + 3;
            const stop = std.mem.indexOfAnyPos(u8, url, after, "/?#") orelse url.len;
            if (!secure(url[0 .. after - 3], url[after..stop]))
                try p.fail("{s}: &auth= isn't sent to a token endpoint without TLS ({s}): only over https, or to one on this machine", .{ p.ref.name, url[0..stop] });
        }
        return .{ .token_url = url };
    }

    /// The token endpoint's answer (`status`, the body): the Authorization header's value to
    /// send from now on.
    pub fn token(p: *Pull, http_status: u16, body: []const u8) Error![]const u8 {
        if ((http_status == 401 or http_status == 403) and p.credentials)
            try p.fail("{s}: authentication required: the registry's token endpoint refused the credentials of &auth= (HTTP {d}): a wrong user name or token, or no access to the image", .{ p.ref.name, http_status });
        if (http_status == 401 or http_status == 403)
            try p.fail("{s}: authentication required: the registry gives no anonymous token for it (a private image? give credentials with #oci=...&auth=<user>:<token>, or use wasm-vm image --oci --auth on the host)", .{p.ref.name});
        if (http_status != 200) try p.fail("{s}: the registry's token endpoint said HTTP {d}", .{ p.ref.name, http_status });
        const Token = struct { token: ?[]const u8 = null, access_token: ?[]const u8 = null };
        const t = std.json.parseFromSliceLeaky(Token, p.arena(), body, .{ .ignore_unknown_fields = true }) catch {
            try p.fail("{s}: the registry's token endpoint answered something that isn't a token", .{p.ref.name});
            unreachable;
        };
        const value = t.token orelse t.access_token orelse {
            try p.fail("{s}: the registry's token endpoint answered without a token", .{p.ref.name});
            unreachable;
        };
        for (value) |ch| if (ch < 0x21 or ch > 0x7e) try p.fail("{s}: the registry's token has characters a header can't carry", .{p.ref.name});
        return std.fmt.allocPrint(p.arena(), "Bearer {s}", .{value});
    }

    /// An HTTP status other than 200 (and 401, which `challenge` answers) for `what`.
    pub fn httpError(p: *Pull, what: []const u8, http_status: u16) Error!void {
        switch (http_status) {
            401, 403 => if (p.credentials)
                try p.fail("{s}: authentication required (HTTP {d} for {s}): the registry refused the credentials of &auth= (a wrong user name or token, or no access to the image)", .{ p.ref.name, http_status, what })
            else
                try p.fail("{s}: authentication required (HTTP {d} for {s}): a private image? give credentials with #oci=...&auth=<user>:<token>, or use wasm-vm image --oci --auth on the host", .{ p.ref.name, http_status, what }),
            404 => try p.fail("{s}: not found (HTTP 404 for {s})", .{ p.ref.name, what }),
            429 => try p.fail("{s}: the registry says too many requests (HTTP 429): try again later", .{p.ref.name}),
            else => try p.fail("{s}: HTTP {d} for {s}", .{ p.ref.name, http_status, what }),
        }
    }

    pub const Next = union(enum) {
        /// An index: the platform's manifest is next.
        manifest: []const u8,
        /// The manifest: the config is next, then the layers.
        config: []const u8,
    };

    /// A manifest or index as fetched (`content_type`: the response's, if any).
    pub fn document(p: *Pull, bytes: []const u8, content_type: ?[]const u8) Error!Next {
        const got = oci.digestOf(bytes);
        if (p.want) |w| if (!std.mem.eql(u8, w, &got))
            try p.fail("{s}: digest mismatch: the manifest {s} has the digest {s}", .{ p.ref.name, w, &got });
        const doc = oci.parseDocument(p.arena(), bytes, content_type) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedManifest => {
                try p.fail("{s}: a Docker schema 1 manifest, which isn't supported", .{p.ref.name});
                unreachable;
            },
            error.BadManifest => {
                try p.fail("{s}: not an image manifest or index", .{p.ref.name});
                unreachable;
            },
        };
        switch (doc) {
            .index => |list| {
                if (p.manifest_digest != null) try p.fail("{s}: indexes nest too deep", .{p.ref.name});
                const d = oci.selectPlatform(list, p.platform) catch {
                    var platforms: std.Io.Writer.Allocating = .init(p.arena());
                    oci.writePlatforms(&platforms.writer, list) catch return error.OutOfMemory;
                    try p.fail("{s} has no linux/arm64 image (the machine is arm64); it has: {s}", .{ p.ref.name, if (platforms.written().len > 0) platforms.written() else "none" });
                    unreachable;
                };
                _ = oci.digestHex(d.digest) catch try p.fail("{s}: a bad digest in the index ({s})", .{ p.ref.name, d.digest });
                p.want = d.digest;
                // Indexes nest once at most here (the platform's entry is a manifest).
                p.manifest_digest = d.digest;
                return .{ .manifest = try p.manifestUrl(d.digest) };
            },
            .manifest => |m| {
                p.manifest_digest = p.want orelse try p.arena().dupe(u8, &got);
                for (m.layers) |l| _ = oci.digestHex(l.digest) catch try p.fail("{s}: a bad layer digest ({s})", .{ p.ref.name, l.digest });
                _ = oci.digestHex(m.config.digest) catch try p.fail("{s}: a bad config digest ({s})", .{ p.ref.name, m.config.digest });
                var total: u64 = 0;
                // (Saturating: the sizes are whatever the registry says.)
                for (m.layers) |l| total +|= l.size;
                if (total > p.max) try p.tooLarge(total);
                for (m.layers) |l| if (std.mem.indexOf(u8, l.mediaType, "encrypted") != null)
                    try p.fail("{s}: an encrypted layer ({s})", .{ p.ref.name, l.mediaType });
                p.manifest = m;
                return .{ .config = try p.blobUrl(m.config.digest) };
            },
        }
    }

    /// The layers are over `max`: `compressed` bytes of them (null: they unpack to more).
    fn tooLarge(p: *Pull, compressed: ?u64) Error!void {
        const how = "(&max=<MiB> raises it); wasm-vm image --oci builds it on the host";
        if (compressed) |bytes|
            try p.fail("{s} is too large to build in the page: {d} MiB of layers (compressed), more than {d} MiB {s}", .{ p.ref.name, bytes >> 20, p.max >> 20, how })
        else
            try p.fail("{s} is too large to build in the page: its layers unpack to more than {d} MiB {s}", .{ p.ref.name, p.max >> 20, how });
    }

    /// The manifest as JSON for the page: its digest, the config's digest, the layers' digests,
    /// sizes and URLs, their total size, and their diff_ids (the config's, once it is set).
    pub fn manifestJson(p: *Pull, out: *std.ArrayList(u8)) Error!void {
        const m = p.manifest.?;
        var total: u64 = 0;
        for (m.layers) |l| total += l.size;
        try out.print(p.gpa, "{{\"digest\":\"{s}\",\"config\":\"{s}\",\"total\":{d},\"diff_ids\":[", .{ p.manifest_digest.?, m.config.digest, total });
        if (p.config) |c| for (c.rootfs.diff_ids, 0..) |d, i| {
            if (i > 0) try out.append(p.gpa, ',');
            try out.print(p.gpa, "{f}", .{std.json.fmt(d, .{})});
        };
        try out.appendSlice(p.gpa, "],\"layers\":[");
        for (m.layers, 0..) |l, i| {
            if (i > 0) try out.append(p.gpa, ',');
            try out.print(p.gpa, "{{\"digest\":\"{s}\",\"size\":{d},\"url\":{f},\"media_type\":{f}}}", .{
                l.digest, l.size, std.json.fmt(try p.blobUrl(l.digest), .{}), std.json.fmt(l.mediaType, .{}),
            });
        }
        try out.appendSlice(p.gpa, "]}");
    }

    /// The image's config blob.
    pub fn setConfig(p: *Pull, bytes: []const u8) Error!void {
        const m = p.manifest.?;
        oci.verify(bytes, m.config.digest) catch
            try p.fail("{s}: digest mismatch: the config {s} has the digest {s}", .{ p.ref.name, m.config.digest, &oci.digestOf(bytes) });
        const c = oci.parseConfig(p.arena(), bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig => {
                try p.fail("{s}: not an image config", .{p.ref.name});
                unreachable;
            },
        };
        oci.checkImage(c, m.layers.len, p.platform) catch |err| switch (err) {
            error.WrongPlatform => try p.fail("{s}: the image is for {s}/{s}, not linux/arm64", .{ p.ref.name, c.os, c.architecture }),
            error.LayerCountMismatch => try p.fail("{s}: the config lists {d} layers, the manifest {d}", .{ p.ref.name, c.rootfs.diff_ids.len, m.layers.len }),
        };
        p.config = c;
    }

    /// A download's digest: the bytes as they come, then `hashCheck` against the digest.
    pub fn hashBegin(p: *Pull) void {
        p.hash = .init(.{});
        p.hashed = 0;
    }

    pub fn hashUpdate(p: *Pull, bytes: []const u8) void {
        p.hash.update(bytes);
        p.hashed += bytes.len;
    }

    pub fn hashCheck(p: *Pull, digest: []const u8, size: u64) Error!void {
        const got = oci.digestText(p.hash.finalResult());
        if (!std.mem.eql(u8, &got, digest))
            try p.fail("{s}: digest mismatch: the blob {s} the registry sent ({d} bytes) has the digest {s}", .{ p.ref.name, digest, p.hashed, &got });
        if (size != 0 and p.hashed != size)
            try p.fail("{s}: the blob {s} has {d} bytes, the manifest says {d}", .{ p.ref.name, digest, p.hashed, size });
    }

    /// The files the build reads and writes (JS's, by id).
    pub fn setFiles(p: *Pull, files: Files) void {
        p.files = files;
        image.tree.reader = .{ .ctx = p, .read = readTreeFile };
    }

    /// The id of the file `name` (a blob, "blobs/<hex>", or a tar, "tars/<hex>"), the same for
    /// the same name.
    pub fn file(p: *Pull, name: []const u8) Error!u32 {
        for (p.names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        try p.names.append(p.gpa, try p.arena().dupe(u8, name));
        return @intCast(p.names.items.len - 1);
    }

    /// `tree.reader`: the tree's file data, in the build's files (a path is a name of `names`).
    fn readTreeFile(ctx: *anyopaque, path: []const u8, offset: u64, dst: []u8) error{InputOutput}!usize {
        const p: *Pull = @ptrCast(@alignCast(ctx));
        const id = for (p.names.items, 0..) |n, i| {
            if (n.ptr == path.ptr or std.mem.eql(u8, n, path)) break i;
        } else return error.InputOutput;
        return readAll(p.files.?, @intCast(id), dst, offset);
    }

    pub const Layer = struct {
        /// Its tar's size.
        size: u64,
        /// Whether its files' data is in its tar file (a compressed blob, decompressed there) or
        /// in its blob (an uncompressed one: the tar file isn't used).
        in_tar: bool,
    };

    /// Layer `i` (the next one, base first): its blob (file `blob`, as downloaded and checked
    /// against its digest) checked again, decompressed into the file `tar` (unless it is a tar
    /// already) and checked against the config's diff_id, and stacked on the layers before it, one
    /// tar entry at a time (the data isn't read: the tree refers to it where it is).
    pub fn layer(p: *Pull, i: usize, blob: u32, tar_file: u32) Error!Layer {
        const m = p.manifest.?;
        const c = p.config.?;
        const files = p.files.?;
        if (i != p.layers_added or i >= m.layers.len) try p.fail("layer {d} out of order", .{i});
        if (p.tree == null) {
            p.tree = image.tree.Tree.init(p.arena()) catch return error.OutOfMemory;
            p.merge = .init(p.gpa, &p.tree.?);
        }
        const d = m.layers[i];
        const diff_id = c.rootfs.diff_ids[i];
        _ = oci.digestHex(diff_id) catch try p.fail("{s}: a bad diff_id in the config ({s})", .{ p.ref.name, diff_id });
        const limit = p.max - p.unpacked;
        const gpa = p.gpa;
        var head: [4]u8 = @splat(0);
        _ = readAll(files, blob, head[0..@intCast(@min(4, d.size))], 0) catch try p.unreadable(i, d.digest);
        const compression = oci.sniff(&head);

        const in_buffer = try gpa.alloc(u8, 64 << 10);
        defer gpa.free(in_buffer);
        const hashed_buffer = try gpa.alloc(u8, 256 << 10);
        defer gpa.free(hashed_buffer);
        var in: FileReader = .init(files, blob, d.size, in_buffer);
        var compressed = in.interface.hashed(Sha256.init(.{}), hashed_buffer);
        var diff_hash = Sha256.init(.{});
        var size: u64 = 0;
        if (compression == .none) {
            if (d.size > limit) try p.tooLarge(null);
            // (Discarding through the hashed reader hashes what it skips.)
            size = compressed.reader.discardRemaining() catch try p.unreadable(i, d.digest);
        } else {
            const out_buffer = try gpa.alloc(u8, 256 << 10);
            defer gpa.free(out_buffer);
            var out: FileWriter = .init(files, tar_file, out_buffer);
            const window = try gpa.alloc(u8, oci.windowLen(compression));
            defer gpa.free(window);
            size = oci.decompress(&compressed.reader, compression, window, &out.interface, &diff_hash, limit) catch |err| switch (err) {
                error.LayerTooLarge => {
                    try p.tooLarge(null);
                    unreachable;
                },
                error.WriteFailed => {
                    try p.fail("{s}: layer {d} ({s}) can't be written to the browser's storage", .{ p.ref.name, i + 1, d.digest });
                    unreachable;
                },
                else => {
                    if (in.failed) try p.unreadable(i, d.digest);
                    try p.fail("{s}: layer {d} ({s}) can't be unpacked: {t}", .{ p.ref.name, i + 1, d.digest, err });
                    unreachable;
                },
            };
            out.interface.flush() catch try p.fail("{s}: layer {d} ({s}) can't be written to the browser's storage", .{ p.ref.name, i + 1, d.digest });
            // The rest of the blob (gzip padding, say) counts for its digest.
            _ = compressed.reader.discardRemaining() catch try p.unreadable(i, d.digest);
        }
        const got = oci.digestText(compressed.hasher.finalResult());
        if (!std.mem.eql(u8, &got, d.digest))
            try p.fail("{s}: digest mismatch: layer {d} ({s}) has the digest {s}", .{ p.ref.name, i + 1, d.digest, &got });
        const diff_got = if (compression == .none) got else oci.digestText(diff_hash.finalResult());
        if (!std.mem.eql(u8, &diff_got, diff_id))
            try p.fail("{s}: digest mismatch: layer {d} ({s}) unpacks to something other than the config's diff_id {s}", .{ p.ref.name, i + 1, d.digest, diff_id });
        p.unpacked += size;

        // Its entries, from the tar where it is (`discard` skips the data).
        const source = if (compression == .none) blob else tar_file;
        var tar_in: FileReader = .init(files, source, size, in_buffer);
        p.merge.?.addTar(&tar_in.interface, p.names.items[source], 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (tar_in.failed) try p.unreadable(i, d.digest);
                try p.fail("{s}: layer {d} ({s}) isn't a good tar archive: {t}", .{ p.ref.name, i + 1, d.digest, err });
            },
        };
        p.layers_added += 1;
        return .{ .size = size, .in_tar = compression != .none };
    }

    fn unreadable(p: *Pull, i: usize, digest: []const u8) Error!noreturn {
        try p.fail("{s}: layer {d} ({s}) can't be read from the browser's storage", .{ p.ref.name, i + 1, digest });
        unreachable;
    }

    /// After the last layer: the container's files and what it runs, and the ext4 filesystem.
    /// Returns the disk's chunk count.
    pub fn finish(p: *Pull) Error!usize {
        const m = p.manifest.?;
        if (p.layers_added != m.layers.len) try p.fail("{d} of {d} layers", .{ p.layers_added, m.layers.len });
        if (p.tree == null) {
            p.tree = image.tree.Tree.init(p.arena()) catch return error.OutOfMemory;
            p.merge = .init(p.gpa, &p.tree.?);
        }
        const t = &p.tree.?;
        const io = std.Io.failing;
        p.run = oci.finishTree(p.arena(), io, t, p.config.?, .{ .hostname = hostname, .require_command = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownUser => {
                try p.fail("{s}: the image's User ({s}) isn't in its /etc/passwd", .{ p.ref.name, (p.config.?.config orelse oci.Container{}).User orelse "" });
                unreachable;
            },
            error.UnknownGroup => {
                try p.fail("{s}: the image's User's group ({s}) isn't in its /etc/group", .{ p.ref.name, (p.config.?.config orelse oci.Container{}).User orelse "" });
                unreachable;
            },
            else => {
                try p.fail("{s}: {t}", .{ p.ref.name, err });
                unreachable;
            },
        };
        p.fs = ext4.planRoot(p.gpa, io, t, .{ .free_bytes = free_bytes, .chunk_size = chunk_size }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InputOutput => {
                try p.fail("{s}: the filesystem can't be made: a layer's file can't be read from the browser's storage", .{p.ref.name});
                unreachable;
            },
            else => {
                try p.fail("{s}: the filesystem can't be made: {t}", .{ p.ref.name, err });
                unreachable;
            },
        };
        const n: usize = @intCast(p.fs.?.size() / chunk_size);
        p.chunks = try p.gpa.alloc(?chunk.Hash, n);
        p.slots = try p.gpa.alloc(?u32, n);
        p.buffer = try p.gpa.alloc(u8, chunk_size);
        // Deflate can grow incompressible data a little (image/chunk.zig's room).
        p.packed_bytes = try p.gpa.alloc(u8, chunk_size + chunk_size / 8 + 1024);
        p.window = try p.gpa.alloc(u8, std.compress.flate.max_window_len);
        p.compress = try p.gpa.create(std.compress.flate.Compress);
        p.offsets.clearRetainingCapacity();
        try p.offsets.append(p.gpa, 0);
        return n;
    }

    pub const Chunk = union(enum) {
        zero,
        /// Its slot in the pack; `new`: the first chunk with these bytes (`buffer` has them, and
        /// `packed_bytes[0..packed_len]` compressed, to write at the pack's end, `offsets[slot]`).
        data: struct { slot: u32, new: bool },
    };

    /// Renders chunk `i` (in order) into `buffer` (and a new one compressed into `packed_bytes`).
    pub fn renderChunk(p: *Pull, i: usize) Error!Chunk {
        p.fs.?.render(std.Io.failing, @as(u64, i) * chunk_size, p.buffer) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InputOutput => {
                try p.fail("{s}: chunk {d} of the disk: a layer's file can't be read from the browser's storage", .{ p.ref.name, i });
                unreachable;
            },
            else => {
                try p.fail("chunk {d}: {t}", .{ i, err });
                unreachable;
            },
        };
        if (std.mem.allEqual(u8, p.buffer, 0)) {
            p.chunks[i] = null;
            p.slots[i] = null;
            return .zero;
        }
        const h = chunk.hashOf(p.buffer);
        p.chunks[i] = h;
        const entry = try p.seen.getOrPut(p.gpa, h);
        if (!entry.found_existing) {
            entry.value_ptr.* = p.n_slots;
            p.n_slots += 1;
            var out: std.Io.Writer = .fixed(p.packed_bytes);
            const c = p.compress.?;
            c.* = std.compress.flate.Compress.init(&out, p.window, .raw, pack_level) catch return error.OutOfMemory;
            c.writer.writeAll(p.buffer) catch return error.OutOfMemory;
            c.finish() catch return error.OutOfMemory;
            p.packed_len = out.buffered().len;
            try p.offsets.append(p.gpa, p.offsets.items[p.offsets.items.len - 1] + p.packed_len);
        }
        p.slots[i] = entry.value_ptr.*;
        return .{ .data = .{ .slot = entry.value_ptr.*, .new = !entry.found_existing } };
    }

    /// vm.json's `disk` (image/chunk.zig Index, the chunks compressed with deflate-raw), with
    /// `slots`: each chunk's slot in the pack (null for a zero chunk), and `offsets`: where each
    /// slot starts in the pack, and after the last one, where it ends.
    pub fn diskJson(p: *Pull, out: *std.ArrayList(u8)) Error!void {
        const index: chunk.Index = .{ .size = p.fs.?.size(), .chunk_size = chunk_size, .compression = .@"deflate-raw", .chunks = p.chunks };
        var w: std.Io.Writer.Allocating = .fromArrayList(p.gpa, out);
        defer out.* = w.toArrayList();
        const writer = &w.writer;
        index.writeJson(writer) catch return error.OutOfMemory;
        writer.undo(1); // the closing brace
        writer.writeAll(",\"slots\":[") catch return error.OutOfMemory;
        for (p.slots, 0..) |s, i| {
            if (i > 0) writer.writeByte(',') catch return error.OutOfMemory;
            if (s) |v| writer.print("{d}", .{v}) catch return error.OutOfMemory else writer.writeAll("null") catch return error.OutOfMemory;
        }
        writer.writeAll("],\"offsets\":[") catch return error.OutOfMemory;
        for (p.offsets.items, 0..) |o, i| {
            if (i > 0) writer.writeByte(',') catch return error.OutOfMemory;
            writer.print("{d}", .{o}) catch return error.OutOfMemory;
        }
        writer.writeAll("]}") catch return error.OutOfMemory;
    }

    /// What the container runs (oci.Run as JSON), for `container` later.
    pub fn runJson(p: *Pull, out: *std.ArrayList(u8)) Error!void {
        try out.print(p.gpa, "{f}", .{std.json.fmt(p.run.?, .{})});
    }
};

pub const Options = struct {
    /// Replace the image's Entrypoint and Cmd: a JSON array of strings, or text for /bin/sh -c.
    entrypoint: ?[]const u8 = null,
    cmd: ?[]const u8 = null,
    /// Run /bin/sh instead.
    shell: bool = false,
};

/// The cpio archive with /container/ (oci.containerFiles) for the initramfs: `run_json` (what
/// `runJson` kept) with `options`. Failures: a message in `message`.
pub fn container(gpa: std.mem.Allocator, run_json: []const u8, options: Options, message: *std.ArrayList(u8)) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const fail = struct {
        fn f(gpa_: std.mem.Allocator, msg: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Error {
            msg.clearRetainingCapacity();
            try msg.print(gpa_, fmt, args);
            return error.Failed;
        }
    }.f;
    var run = std.json.parseFromSliceLeaky(oci.Run, a, run_json, .{ .ignore_unknown_fields = true }) catch
        return fail(gpa, message, "the kept image's run.json is damaged", .{});
    if (options.shell and options.entrypoint != null) return fail(gpa, message, "&shell=1 and &entrypoint= exclude each other", .{});
    const entrypoint: ?[]const []const u8 = if (options.shell)
        &.{"/bin/sh"}
    else if (options.entrypoint) |e| oci.parseCommand(a, e) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadCommand => return fail(gpa, message, "&entrypoint=: not a JSON array of strings ({s})", .{e}),
    } else null;
    const cmd: ?[]const []const u8 = if (options.cmd) |c| oci.parseCommand(a, c) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadCommand => return fail(gpa, message, "&cmd=: not a JSON array of strings ({s})", .{c}),
    } else null;
    run.entrypoint, run.cmd = oci.selectCommand(run.entrypoint, run.cmd, .{ .entrypoint = entrypoint, .cmd = cmd }) catch
        return fail(gpa, message, "the image has no Entrypoint or Cmd: give &cmd=, &entrypoint= or &shell=1", .{});
    const files = oci.containerFiles(a, run, hostname) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(gpa, message, "a command or environment variable with a NUL byte", .{}),
    };
    var cpio: image.initramfs.Cpio = .{};
    try cpio.add(a, "container", .dir, 0o755, "", .{ 0, 0 });
    for (files) |f| try cpio.add(a, f.name, .file, f.mode, f.data, .{ 0, 0 });
    return gpa.dupe(u8, try cpio.finish(a));
}

// The wasm interface (web/oci-worker.js). One `Pull` at a time; byte arguments go through
// `scratch`, results come back through `result` (JSON, bytes, or the failure's message).

const is_wasm = builtin.cpu.arch.isWasm();
const gpa_wasm = if (is_wasm) std.heap.wasm_allocator else std.heap.page_allocator;
var pull: ?*Pull = null;
var scratch: std.ArrayList(u8) = .empty;
var result: std.ArrayList(u8) = .empty;

const failed_status: i32 = -1;

/// The status of a call: 0, or -1 with the message in `result`.
fn status(r: Error!void) i32 {
    r catch |err| {
        result.clearRetainingCapacity();
        switch (err) {
            error.Failed => result.appendSlice(gpa_wasm, pull.?.message.items) catch {},
            error.OutOfMemory => result.appendSlice(gpa_wasm, "out of memory: the image is too large to build in the page; wasm-vm image --oci builds it on the host") catch {},
        }
        return failed_status;
    };
    return 0;
}

fn setResult(bytes: []const u8) Error!void {
    result.clearRetainingCapacity();
    try result.appendSlice(gpa_wasm, bytes);
}

/// Room for `len` argument bytes; returns where to write them.
fn scratchPtr(len: u32) callconv(.c) ?[*]u8 {
    scratch.clearRetainingCapacity();
    scratch.resize(gpa_wasm, len) catch return null;
    return scratch.items.ptr;
}

/// Starts a pull of the reference in scratch (`len` bytes, then `pin_len` bytes of a digest to
/// pull instead of the tag's) with at most `max_mib` MiB of layers (0: the default), `credentials`
/// 1 if the page has some for the registry: into `result` the first manifest's URL, the reference
/// in full and the Accept header for manifests, a line each.
fn start(len: u32, pin_len: u32, max_mib: u32, credentials: u32) callconv(.c) i32 {
    if (pull) |p| p.deinit();
    pull = null;
    const max: u64 = if (max_mib == 0) default_max else @as(u64, max_mib) << 20;
    pull = Pull.init(gpa_wasm, scratch.items[0..len], max) catch {
        result.clearRetainingCapacity();
        result.appendSlice(gpa_wasm, "out of memory") catch {};
        return failed_status;
    };
    const p = pull.?;
    if (p.failed()) return status(error.Failed);
    p.credentials = credentials != 0;
    const pin: ?[]const u8 = if (pin_len > 0) scratch.items[len..][0..pin_len] else null;
    return status(struct {
        fn f(q: *Pull, d: ?[]const u8) Error!void {
            const url = try q.first(d);
            result.clearRetainingCapacity();
            try result.print(gpa_wasm, "{s}\n{s}\n{s}", .{ url, q.ref.name, oci.media.accept });
        }
    }.f(p, pin));
}

/// The page has credentials now (asked for when the registry wanted some): fails if they can't go
/// to the registry.
fn setCredentials() callconv(.c) i32 {
    const p = pull.?;
    p.credentials = true;
    return status(p.checkCredentials());
}

/// After a 404 for the first manifest: 1 with the next URL to try in `result` (the registry
/// under a path prefix, Ref.shorter), or 0 if there is none (the 404 stands).
fn nextBase() callconv(.c) i32 {
    const p = pull.?;
    const url = (p.nextBase() catch |err| return status(err)) orelse return 0;
    setResult(url) catch |err| return status(err);
    return 1;
}

/// A 401's WWW-Authenticate header in scratch: `result` is "token <url>" (GET the token there) or
/// "basic" (send the credentials to the registry).
fn challenge(len: u32) callconv(.c) i32 {
    const p = pull.?;
    return status(if (p.challenge(scratch.items[0..len])) |answer| switch (answer) {
        .token_url => |url| setResultPrefixed("token ", url),
        .basic => setResult("basic"),
    } else |err| err);
}

fn token(http_status: u32, len: u32) callconv(.c) i32 {
    const p = pull.?;
    return status(if (p.token(@intCast(http_status), scratch.items[0..len])) |v| setResult(v) else |err| err);
}

/// A response other than 200 and 401 for `what` (in scratch): always fails, with a message.
fn httpError(http_status: u32, len: u32) callconv(.c) i32 {
    const p = pull.?;
    return status(p.httpError(scratch.items[0..len], @intCast(http_status)));
}

/// A manifest or index in scratch, its content type after it (`type_len` bytes): `result` is
/// "manifest <url>" (an index: that manifest next) or "config <url>".
fn document(len: u32, type_len: u32) callconv(.c) i32 {
    const p = pull.?;
    const content_type: ?[]const u8 = if (type_len > 0) scratch.items[len..][0..type_len] else null;
    return status(if (p.document(scratch.items[0..len], content_type)) |next| switch (next) {
        .manifest => |url| setResultPrefixed("manifest ", url),
        .config => |url| setResultPrefixed("config ", url),
    } else |err| err);
}

fn setResultPrefixed(prefix: []const u8, text: []const u8) Error!void {
    result.clearRetainingCapacity();
    try result.appendSlice(gpa_wasm, prefix);
    try result.appendSlice(gpa_wasm, text);
}

/// The config in scratch: `result` is the manifest as JSON (Pull.manifestJson).
fn config(len: u32) callconv(.c) i32 {
    const p = pull.?;
    return status(struct {
        fn f(q: *Pull, bytes: []const u8) Error!void {
            try q.setConfig(bytes);
            result.clearRetainingCapacity();
            try q.manifestJson(&result);
        }
    }.f(p, scratch.items[0..len]));
}

fn hashBegin() callconv(.c) void {
    pull.?.hashBegin();
}

fn hashUpdate(len: u32) callconv(.c) void {
    pull.?.hashUpdate(scratch.items[0..len]);
}

/// The digest in scratch, the size expected (0: any).
fn hashCheck(len: u32, size: f64) callconv(.c) i32 {
    return status(pull.?.hashCheck(scratch.items[0..len], @intFromFloat(size)));
}

// The build's files: JS's (web/oci-worker.js), read and written synchronously.
extern "env" fn file_read(id: u32, ptr: [*]u8, len: u32, at: f64) i32;
extern "env" fn file_write(id: u32, ptr: [*]const u8, len: u32, at: f64) i32;

const wasm_files: Files = .{
    .read = struct {
        fn f(_: ?*anyopaque, id: u32, dst: []u8, at: u64) error{InputOutput}!usize {
            const n = file_read(id, dst.ptr, @intCast(dst.len), @floatFromInt(at));
            if (n < 0) return error.InputOutput;
            return @intCast(n);
        }
    }.f,
    .write = struct {
        fn f(_: ?*anyopaque, id: u32, src: []const u8, at: u64) error{InputOutput}!void {
            if (file_write(id, src.ptr, @intCast(src.len), @floatFromInt(at)) != @as(i32, @intCast(src.len))) return error.InputOutput;
        }
    }.f,
};

/// The id of the file whose name is in scratch (JS opens it for that id).
fn file(len: u32) callconv(.c) i32 {
    const p = pull.?;
    if (p.files == null) p.setFiles(wasm_files);
    return @intCast(p.file(scratch.items[0..len]) catch |err| return status(err));
}

/// Layer `i` from the file `blob` (into the file `tar` if it is compressed): returns its tar's
/// size (or -1), `result` "tar" if its data is in `tar`, "blob" if in `blob` (`tar` unused).
fn layer(i: u32, blob: u32, tar_file: u32) callconv(.c) f64 {
    const p = pull.?;
    if (p.files == null) p.setFiles(wasm_files);
    const l = p.layer(i, blob, tar_file) catch |err| return @floatFromInt(status(err));
    setResult(if (l.in_tar) "tar" else "blob") catch |err| return @floatFromInt(status(err));
    return @floatFromInt(l.size);
}

/// Returns the disk's chunk count.
fn finish() callconv(.c) i32 {
    const p = pull.?;
    const n = p.finish() catch |err| return status(err);
    return @intCast(n);
}

/// Renders chunk `i`: -2 zero, -1 failed, else slot * 2 + 1 if the chunk's bytes are new (at
/// `chunkPtr`, and compressed for the pack's end at `packedPtr`, `packedLen` bytes), slot * 2 if
/// they are in the pack already.
fn renderChunk(i: u32) callconv(.c) i32 {
    const c = pull.?.renderChunk(i) catch |err| return status(err);
    return switch (c) {
        .zero => -2,
        .data => |d| @intCast(d.slot * 2 + @intFromBool(d.new)),
    };
}

fn chunkPtr() callconv(.c) [*]u8 {
    return pull.?.buffer.ptr;
}

fn packedPtr() callconv(.c) [*]u8 {
    return pull.?.packed_bytes.ptr;
}

fn packedLen() callconv(.c) u32 {
    return @intCast(pull.?.packed_len);
}

fn diskJson() callconv(.c) i32 {
    const p = pull.?;
    result.clearRetainingCapacity();
    return status(p.diskJson(&result));
}

fn runJson() callconv(.c) i32 {
    const p = pull.?;
    result.clearRetainingCapacity();
    return status(p.runJson(&result));
}

/// The run.json in scratch (`run_len` bytes), then the options as JSON (Options): the cpio for
/// the initramfs into `result`.
fn containerCpio(run_len: u32, options_len: u32) callconv(.c) i32 {
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa_wasm);
    const options = std.json.parseFromSliceLeaky(Options, gpa_wasm, scratch.items[run_len..][0..options_len], .{ .ignore_unknown_fields = true }) catch {
        result.clearRetainingCapacity();
        result.appendSlice(gpa_wasm, "bad options") catch {};
        return failed_status;
    };
    const cpio = container(gpa_wasm, scratch.items[0..run_len], options, &message) catch |err| {
        result.clearRetainingCapacity();
        result.appendSlice(gpa_wasm, if (err == error.Failed) message.items else "out of memory") catch {};
        return failed_status;
    };
    defer gpa_wasm.free(cpio);
    setResult(cpio) catch return failed_status;
    return 0;
}

/// Lets go of the pull (its tree).
fn end() callconv(.c) void {
    if (pull) |p| p.deinit();
    pull = null;
}

fn resultPtr() callconv(.c) [*]u8 {
    return result.items.ptr;
}

fn resultLen() callconv(.c) u32 {
    return @intCast(result.items.len);
}

comptime {
    if (is_wasm) {
        @export(&scratchPtr, .{ .name = "scratch" });
        @export(&start, .{ .name = "start" });
        @export(&nextBase, .{ .name = "next_base" });
        @export(&challenge, .{ .name = "challenge" });
        @export(&setCredentials, .{ .name = "credentials" });
        @export(&token, .{ .name = "token" });
        @export(&httpError, .{ .name = "http_error" });
        @export(&document, .{ .name = "document" });
        @export(&config, .{ .name = "config" });
        @export(&hashBegin, .{ .name = "hash_begin" });
        @export(&hashUpdate, .{ .name = "hash_update" });
        @export(&hashCheck, .{ .name = "hash_check" });
        @export(&file, .{ .name = "file" });
        @export(&layer, .{ .name = "layer" });
        @export(&finish, .{ .name = "finish" });
        @export(&renderChunk, .{ .name = "chunk" });
        @export(&chunkPtr, .{ .name = "chunk_ptr" });
        @export(&packedPtr, .{ .name = "packed_ptr" });
        @export(&packedLen, .{ .name = "packed_len" });
        @export(&diskJson, .{ .name = "disk_json" });
        @export(&runJson, .{ .name = "run_json" });
        @export(&containerCpio, .{ .name = "container" });
        @export(&end, .{ .name = "end" });
        @export(&resultPtr, .{ .name = "result_ptr" });
        @export(&resultLen, .{ .name = "result_len" });
    }
}

test {
    _ = @import("root_test.zig");
}
