//! OCI and Docker images: their JSON documents (indexes, manifest lists, manifests, configs),
//! picking a platform's manifest, digests, the layers' blobs (uncompressed, gzip or zstd) and
//! merging the layers into one file tree (image/tree.zig) with whiteouts and opaque directories
//! applied, the way a container runtime stacks them.
//!
//! Images come from a registry (image/registry.zig), an OCI image layout directory, or an
//! archive from `docker save` (a layout in a tar, or the older manifest.json format). Blobs are
//! kept as host files: a layer's uncompressed tar is either the blob itself or a decompressed
//! copy in the cache, and its files' data stays there (`tree.Data.range`), so an image is never
//! held in memory.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const deflate = @import("deflate");
const Sha256 = std.crypto.hash.sha2.Sha256;
const tree_mod = @import("tree.zig");
const tar = @import("tar.zig");
const initramfs = @import("initramfs.zig");
const Tree = tree_mod.Tree;
const Node = tree_mod.Node;

pub const media = struct {
    pub const oci_index = "application/vnd.oci.image.index.v1+json";
    pub const oci_manifest = "application/vnd.oci.image.manifest.v1+json";
    pub const docker_list = "application/vnd.docker.distribution.manifest.list.v2+json";
    pub const docker_manifest = "application/vnd.docker.distribution.manifest.v2+json";
    pub const docker_v1 = "application/vnd.docker.distribution.manifest.v1+json";
    pub const docker_v1_signed = "application/vnd.docker.distribution.manifest.v1+prettyjws";
    /// What a registry may answer for a tag.
    pub const accept = oci_index ++ ", " ++ docker_list ++ ", " ++ oci_manifest ++ ", " ++ docker_manifest;
};

// Digests.

pub const DigestError = error{ BadDigest, UnsupportedDigest, DigestMismatch };

/// Checks that `digest` is "sha256:" and 64 lowercase hex digits (so it is safe in file names)
/// and returns the hex digits.
pub fn digestHex(digest: []const u8) DigestError![]const u8 {
    const colon = std.mem.indexOfScalar(u8, digest, ':') orelse return error.BadDigest;
    if (!std.mem.eql(u8, digest[0..colon], "sha256")) return error.UnsupportedDigest;
    const hex = digest[colon + 1 ..];
    if (hex.len != 64) return error.BadDigest;
    for (hex) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.BadDigest,
    };
    return hex;
}

pub const DigestText = [7 + 64]u8;

pub fn digestText(hash: [Sha256.digest_length]u8) DigestText {
    return ("sha256:" ++ std.fmt.bytesToHex(hash, .lower)).*;
}

pub fn digestOf(bytes: []const u8) DigestText {
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &hash, .{});
    return digestText(hash);
}

/// Checks that `bytes` have the digest `want`.
pub fn verify(bytes: []const u8, want: []const u8) DigestError!void {
    _ = try digestHex(want);
    if (!std.mem.eql(u8, &digestOf(bytes), want)) return error.DigestMismatch;
}

// Platforms.

pub const Platform = struct {
    os: []const u8 = "linux",
    architecture: []const u8 = "arm64",
    /// Empty: any.
    variant: []const u8 = "v8",

    /// "os/architecture[/variant]", for example "linux/arm64/v8".
    pub fn parse(text: []const u8) error{BadPlatform}!Platform {
        var it = std.mem.splitScalar(u8, text, '/');
        const os = it.next().?;
        const architecture = it.next() orelse return error.BadPlatform;
        const variant = it.next() orelse "";
        if (it.next() != null or os.len == 0 or architecture.len == 0) return error.BadPlatform;
        return .{ .os = os, .architecture = architecture, .variant = variant };
    }

    pub fn format(p: Platform, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}/{s}", .{ p.os, p.architecture });
        if (p.variant.len > 0) try w.print("/{s}", .{p.variant});
    }
};

pub const JsonPlatform = struct {
    architecture: []const u8 = "",
    os: []const u8 = "",
    variant: ?[]const u8 = null,
};

/// How well `got` matches `want`: null for not at all, higher is better. arm64 without a variant
/// is v8 (the only variant that matters to this machine).
fn platformScore(want: Platform, got: JsonPlatform) ?u8 {
    if (!std.mem.eql(u8, want.os, got.os) or !std.mem.eql(u8, want.architecture, got.architecture)) return null;
    const default: []const u8 = if (std.mem.eql(u8, got.architecture, "arm64")) "v8" else "";
    const variant = got.variant orelse default;
    if (want.variant.len == 0) return 1;
    if (std.mem.eql(u8, want.variant, variant)) return 2;
    return null;
}

// Documents.

pub const Descriptor = struct {
    mediaType: []const u8 = "",
    digest: []const u8,
    size: u64 = 0,
    platform: ?JsonPlatform = null,
    annotations: ?std.json.ArrayHashMap([]const u8) = null,
    urls: ?[]const []const u8 = null,

    pub fn annotation(d: Descriptor, key: []const u8) ?[]const u8 {
        const a = d.annotations orelse return null;
        return a.map.get(key);
    }
};

pub const Manifest = struct {
    config: Descriptor,
    layers: []const Descriptor,
};

/// An index (or manifest list) or a manifest.
pub const Document = union(enum) {
    index: []const Descriptor,
    manifest: Manifest,
};

pub const ParseError = error{ BadManifest, UnsupportedManifest, OutOfMemory };

/// Parses an index, manifest list or manifest (`content_type`: what the server said it is, if
/// it said; the document's own mediaType counts too).
pub fn parseDocument(arena: std.mem.Allocator, bytes: []const u8, content_type: ?[]const u8) ParseError!Document {
    const Json = struct {
        schemaVersion: u32 = 0,
        mediaType: ?[]const u8 = null,
        manifests: ?[]const Descriptor = null,
        config: ?Descriptor = null,
        layers: ?[]const Descriptor = null,
    };
    const doc = std.json.parseFromSliceLeaky(Json, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadManifest,
    };
    const kind = doc.mediaType orelse content_type orelse "";
    if (doc.schemaVersion == 1 or std.mem.startsWith(u8, kind, media.docker_v1)) return error.UnsupportedManifest;
    if (doc.schemaVersion != 2) return error.BadManifest;
    if (doc.manifests) |m| return .{ .index = m };
    const config = doc.config orelse return error.BadManifest;
    return .{ .manifest = .{ .config = config, .layers = doc.layers orelse return error.BadManifest } };
}

/// The manifest for `platform` in an index: the best match, skipping attestations.
pub fn selectPlatform(manifests: []const Descriptor, platform: Platform) error{NoMatchingPlatform}!Descriptor {
    var best: ?Descriptor = null;
    var best_score: u8 = 0;
    for (manifests) |m| {
        if (m.annotation("vnd.docker.reference.type") != null) continue; // attestation manifests
        const p = m.platform orelse continue;
        const score = platformScore(platform, p) orelse continue;
        if (score > best_score) {
            best = m;
            best_score = score;
        }
    }
    return best orelse error.NoMatchingPlatform;
}

/// "linux/amd64, linux/arm64/v8, ..." for an error message.
pub fn writePlatforms(w: *Io.Writer, manifests: []const Descriptor) Io.Writer.Error!void {
    var first = true;
    for (manifests) |m| {
        const p = m.platform orelse continue;
        if (std.mem.eql(u8, p.os, "unknown")) continue;
        try w.print("{s}{s}/{s}", .{ if (first) "" else ", ", p.os, p.architecture });
        if (p.variant) |v| try w.print("/{s}", .{v});
        first = false;
    }
}

/// The parts of an image's config that matter here.
pub const Config = struct {
    architecture: []const u8 = "",
    os: []const u8 = "",
    variant: ?[]const u8 = null,
    config: ?Container = null,
    rootfs: struct {
        type: []const u8 = "",
        diff_ids: []const []const u8 = &.{},
    } = .{},
};

/// How the image runs (the config's "config").
pub const Container = struct {
    User: ?[]const u8 = null,
    Env: ?[]const []const u8 = null,
    Entrypoint: ?[]const []const u8 = null,
    Cmd: ?[]const []const u8 = null,
    WorkingDir: ?[]const u8 = null,
};

pub fn parseConfig(arena: std.mem.Allocator, bytes: []const u8) error{ BadConfig, OutOfMemory }!Config {
    const c = std.json.parseFromSliceLeaky(Config, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadConfig,
    };
    if (!std.mem.eql(u8, c.rootfs.type, "layers")) return error.BadConfig;
    for (c.rootfs.diff_ids) |d| _ = digestHex(d) catch return error.BadConfig;
    return c;
}

// Resolved images.

/// A blob as a host file: `size` bytes at `offset` in `path`.
pub const Blob = struct {
    path: []const u8,
    offset: u64 = 0,
    size: u64,
};

pub const Layer = struct {
    blob: Blob,
    /// The blob's digest (null: not known, for the old `docker save` format) and its
    /// uncompressed digest (the config's diff_id).
    digest: ?[]const u8,
    diff_id: []const u8,
    media_type: []const u8,
};

/// An image ready to be unpacked: its config and its layers' blobs, base layer first.
pub const Image = struct {
    /// The manifest's digest (null for the old `docker save` format).
    digest: ?[]const u8,
    config: Config,
    layers: []const Layer,
    platform: Platform,
};

/// Checks that the config is for `platform` and matches the manifest's layers.
pub fn checkImage(config: Config, layers: usize, platform: Platform) error{ WrongPlatform, LayerCountMismatch }!void {
    if (platformScore(platform, .{ .os = config.os, .architecture = config.architecture, .variant = config.variant }) == null)
        return error.WrongPlatform;
    if (config.rootfs.diff_ids.len != layers) return error.LayerCountMismatch;
}

// Image layouts (a directory or a tar archive) and `docker save` archives.

/// Files of an OCI image layout or a `docker save` archive: in a directory, or members of a
/// tar archive (which then has to be uncompressed).
pub const Files = struct {
    path: []const u8,
    /// Archives: members by name (without "./"), where their data is.
    members: ?std.StringHashMapUnmanaged(Blob) = null,

    pub fn openDir(path: []const u8) Files {
        return .{ .path = path };
    }

    /// Indexes the members of the tar archive at `path`.
    pub fn openArchive(arena: std.mem.Allocator, io: Io, path: []const u8) !Files {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var buffer: [64 << 10]u8 = undefined;
        var reader = file.reader(io, &buffer);
        var r: tar.Reader = .init(arena, &reader.interface);
        defer r.deinit();
        var members: std.StringHashMapUnmanaged(Blob) = .empty;
        while (try r.next()) |e| {
            if (e.kind != .file) continue;
            var name = e.name;
            while (std.mem.startsWith(u8, name, "./")) name = name[2..];
            try members.put(arena, try arena.dupe(u8, name), .{ .path = path, .offset = e.offset, .size = e.size });
        }
        return .{ .path = path, .members = members };
    }

    pub fn find(f: Files, arena: std.mem.Allocator, io: Io, name: []const u8) !?Blob {
        if (f.members) |m| return m.get(name);
        const path = try std.fs.path.join(arena, &.{ f.path, name });
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (st.kind != .file) return null;
        return .{ .path = path, .size = st.size };
    }

    pub fn read(f: Files, arena: std.mem.Allocator, io: Io, name: []const u8, limit: usize) ![]u8 {
        const found = try f.find(arena, io, name) orelse return error.FileNotFound;
        return readBlob(arena, io, found, limit);
    }

    /// A blob of a layout by digest.
    pub fn blob(f: Files, arena: std.mem.Allocator, io: Io, digest: []const u8) !Blob {
        const hex = try digestHex(digest);
        const name = try std.fmt.allocPrint(arena, "blobs/sha256/{s}", .{hex});
        return try f.find(arena, io, name) orelse error.BlobNotFound;
    }
};

pub fn readBlob(arena: std.mem.Allocator, io: Io, blob: Blob, limit: usize) ![]u8 {
    if (blob.size > limit) return error.FileTooBig;
    const bytes = try arena.alloc(u8, @intCast(blob.size));
    if (try tree_mod.readAt(io, blob.path, blob.offset, bytes) != bytes.len) return error.EndOfStream;
    return bytes;
}

const max_document = 4 << 20;

/// Resolves the image for `platform` in an OCI image layout (`docker save` writes one too):
/// index.json's manifest whose ref.name annotation is `tag` (any if null), through nested indexes.
pub fn fromLayout(arena: std.mem.Allocator, io: Io, files: Files, tag: ?[]const u8, platform: Platform) !Image {
    const top = try parseDocument(arena, try files.read(arena, io, "index.json", max_document), null);
    const all = switch (top) {
        .index => |m| m,
        .manifest => return error.BadLayout,
    };
    var candidates: std.ArrayList(Descriptor) = .empty;
    for (all) |d| {
        if (tag) |t| {
            const name = d.annotation("org.opencontainers.image.ref.name") orelse d.annotation("io.containerd.image.name") orelse continue;
            if (!tagMatches(name, t)) continue;
        }
        try candidates.append(arena, d);
    }
    if (candidates.items.len == 0) return error.TagNotFound;
    var desc = candidates.items[0];
    for (candidates.items) |d| if (d.platform != null) {
        desc = try selectPlatform(candidates.items, platform);
        break;
    };
    var depth: u32 = 0;
    while (true) : (depth += 1) {
        if (depth > 4) return error.BadLayout;
        const bytes = try readBlob(arena, io, try files.blob(arena, io, desc.digest), max_document);
        try verify(bytes, desc.digest);
        switch (try parseDocument(arena, bytes, desc.mediaType)) {
            .index => |m| desc = try selectPlatform(m, platform),
            .manifest => |m| {
                const config_bytes = try readBlob(arena, io, try files.blob(arena, io, m.config.digest), max_document);
                try verify(config_bytes, m.config.digest);
                const config = try parseConfig(arena, config_bytes);
                try checkImage(config, m.layers.len, platform);
                const layers = try arena.alloc(Layer, m.layers.len);
                for (layers, m.layers, config.rootfs.diff_ids) |*l, d, diff_id| l.* = .{
                    .blob = try files.blob(arena, io, d.digest),
                    .digest = d.digest,
                    .diff_id = diff_id,
                    .media_type = d.mediaType,
                };
                return .{ .digest = desc.digest, .config = config, .layers = layers, .platform = platform };
            },
        }
    }
}

/// Whether an image name ("latest", "alpine:latest", "docker.io/library/alpine:latest") is
/// `want` or ends with ":<want>" or "/<want>".
fn tagMatches(name: []const u8, want: []const u8) bool {
    if (std.mem.eql(u8, name, want)) return true;
    if (!std.mem.endsWith(u8, name, want) or name.len == want.len) return false;
    const sep = name[name.len - want.len - 1];
    return sep == ':' or sep == '/';
}

/// Resolves the image in a `docker save` archive: an OCI layout if it has one (Docker 25 and
/// later), else its manifest.json (`tag`: a RepoTags entry, any if null).
pub fn fromDockerArchive(arena: std.mem.Allocator, io: Io, path: []const u8, tag: ?[]const u8, platform: Platform) !Image {
    const files = try Files.openArchive(arena, io, path);
    if (files.members.?.get("index.json") != null and files.members.?.get("oci-layout") != null)
        return fromLayout(arena, io, files, tag, platform);
    const Entry = struct {
        Config: []const u8,
        RepoTags: ?[]const []const u8 = null,
        Layers: []const []const u8,
    };
    const list = std.json.parseFromSliceLeaky([]const Entry, arena, try files.read(arena, io, "manifest.json", max_document), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return error.BadManifest;
    const entry = entry: for (list) |e| {
        const t = tag orelse break e;
        for (e.RepoTags orelse &.{}) |rt| {
            if (tagMatches(rt, t)) break :entry e;
        }
    } else return error.TagNotFound;
    const config_bytes = try files.read(arena, io, entry.Config, max_document);
    // The config's name is its digest's hex ("<hex>.json" or "blobs/sha256/<hex>").
    const base = std.fs.path.basename(entry.Config);
    const hex = base[0 .. std.mem.indexOfScalar(u8, base, '.') orelse base.len];
    try verify(config_bytes, try std.fmt.allocPrint(arena, "sha256:{s}", .{hex}));
    const config = try parseConfig(arena, config_bytes);
    try checkImage(config, entry.Layers.len, platform);
    const layers = try arena.alloc(Layer, entry.Layers.len);
    for (layers, entry.Layers, config.rootfs.diff_ids) |*l, name, diff_id| l.* = .{
        .blob = try files.find(arena, io, name) orelse return error.BlobNotFound,
        .digest = null,
        .diff_id = diff_id,
        .media_type = "",
    };
    return .{ .digest = null, .config = config, .layers = layers, .platform = platform };
}

// Layers.

pub const Compression = enum { none, gzip, zstd };

/// A layer's compression, from its first bytes (media types aren't always right: `docker save`
/// archives don't have them, and some tools label compressed layers as plain tar).
pub fn sniff(head: []const u8) Compression {
    if (std.mem.startsWith(u8, head, "\x1f\x8b")) return .gzip;
    if (std.mem.startsWith(u8, head, "\x28\xb5\x2f\xfd")) return .zstd;
    return .none;
}

/// The most an image's layers may unpack to, unless the user says otherwise.
pub const max_unpacked = 64 << 30;

/// The most a layer of `compressed` bytes may unpack to, unless the user says otherwise: 100 times
/// that (deflate can do 1032 times: a zip bomb), and 64 MiB more, as a tar with next to nothing in
/// it is mostly zeros.
pub fn layerLimit(compressed: u64) u64 {
    return compressed *| 100 +| (64 << 20);
}

pub const Unpacked = struct {
    /// The layer's uncompressed tar.
    blob: Blob,
    compression: Compression,
    /// Whether it was in the cache already.
    cached: bool,
};

/// Makes a layer's uncompressed tar available: the blob itself if it isn't compressed, else a
/// decompressed copy in `cache_path`/layers/sha256/<diff_id hex>. Checks the blob's digest (if
/// known) and the uncompressed digest (diff_id) on the way. A tar of more than `limit` bytes is
/// error.LayerTooLarge, and nothing of it stays in the cache.
pub fn unpackLayer(arena: std.mem.Allocator, io: Io, layer: Layer, cache_path: []const u8, limit: u64) !Unpacked {
    if (std.mem.indexOf(u8, layer.media_type, "encrypted") != null) return error.UnsupportedLayer;
    const diff_hex = try digestHex(layer.diff_id);
    const file = try Io.Dir.cwd().openFile(io, layer.blob.path, .{});
    defer file.close(io);
    var head: [4]u8 = @splat(0);
    _ = try file.readPositionalAll(io, head[0..@min(4, layer.blob.size)], layer.blob.offset);
    const compression = sniff(&head);

    const cached_path = try std.fmt.allocPrint(arena, "{s}/layers/sha256/{s}", .{ cache_path, diff_hex });
    if (compression != .none) {
        if (Io.Dir.cwd().statFile(io, cached_path, .{})) |st| {
            if (st.size > limit) return error.LayerTooLarge;
            return .{ .blob = .{ .path = cached_path, .size = st.size }, .compression = compression, .cached = true };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    var in_buffer: [64 << 10]u8 = undefined;
    var file_reader = file.reader(io, &in_buffer);
    try file_reader.seekTo(layer.blob.offset);
    var limited_buffer: [4096]u8 = undefined;
    var limited = file_reader.interface.limited(.limited64(layer.blob.size), &limited_buffer);
    var hashed_buffer: [256 << 10]u8 = undefined;
    var compressed = limited.interface.hashed(Sha256.init(.{}), &hashed_buffer);
    const in = &compressed.reader;

    var diff_hash = Sha256.init(.{});
    if (compression == .none) {
        if (layer.blob.size > limit) return error.LayerTooLarge;
        var buffer: [64 << 10]u8 = undefined;
        while (true) {
            const n = try in.readSliceShort(&buffer);
            if (n == 0) break;
            diff_hash.update(buffer[0..n]);
        }
        const got = digestText(compressed.hasher.finalResult());
        if (layer.digest) |d| if (!std.mem.eql(u8, d, &got)) return error.DigestMismatch;
        if (!std.mem.eql(u8, layer.diff_id, &digestText(diff_hash.finalResult()))) return error.DiffIdMismatch;
        return .{ .blob = layer.blob, .compression = .none, .cached = false };
    }

    var cache = try Io.Dir.cwd().createDirPathOpen(io, try std.fmt.allocPrint(arena, "{s}/layers/sha256", .{cache_path}), .{});
    defer cache.close(io);
    var atomic = try cache.createFileAtomic(io, diff_hex, .{ .replace = true });
    defer atomic.deinit(io);
    var out_buffer: [64 << 10]u8 = undefined;
    var out = atomic.file.writer(io, &out_buffer);
    const window = try arena.alloc(u8, windowLen(compression));
    const size = try decompress(in, compression, window, &out.interface, &diff_hash, limit);
    try out.interface.flush();
    // The rest of the blob (gzip padding, say) counts for its digest.
    _ = try in.discardRemaining();
    const got = digestText(compressed.hasher.finalResult());
    if (layer.digest) |d| if (!std.mem.eql(u8, d, &got)) return error.DigestMismatch;
    if (!std.mem.eql(u8, layer.diff_id, &digestText(diff_hash.finalResult()))) return error.DiffIdMismatch;
    try atomic.replace(io);
    return .{ .blob = .{ .path = cached_path, .size = size }, .compression = compression, .cached = false };
}

/// The window a decompressor of `compression` needs.
pub fn windowLen(compression: Compression) usize {
    return switch (compression) {
        .none => 0,
        .gzip => flate.max_window_len,
        .zstd => zstd.default_window_len + zstd.block_size_max,
    };
}

/// Decompresses a layer from `in` to `out` (at most `limit` bytes, else error.LayerTooLarge),
/// hashing what comes out; returns its size. Several gzip members one after the other are one
/// stream; one that is cut off is error.EndOfStream. `in` may have been read past the last member.
pub fn decompress(in: *Io.Reader, compression: Compression, window: []u8, out: *Io.Writer, diff_hash: *Sha256, limit: u64) !u64 {
    var size: u64 = 0;
    switch (compression) {
        .none => unreachable,
        .gzip => {
            var in_buffer: [4096]u8 = undefined;
            var padded: deflate.Input = .init(in, &in_buffer);
            while (true) {
                var d: flate.Decompress = .init(&padded.reader, .gzip, window);
                const got = copy(&d.reader, out, diff_hash, &d.err, limit - size) catch |err| switch (err) {
                    error.LayerTooLarge, error.WriteFailed => return err,
                    else => return if (padded.ended()) error.EndOfStream else err,
                };
                if (padded.cutOff()) return error.EndOfStream;
                size += got;
                // (The zeros after the end are no member.)
                if (!std.mem.eql(u8, try padded.reader.peek(2), "\x1f\x8b")) break;
            }
        },
        .zstd => {
            var d: zstd.Decompress = .init(in, window, .{});
            size += try copy(&d.reader, out, diff_hash, &d.err, limit);
        },
    }
    return size;
}

/// Copies a decompressor's output to `out`, hashing it (error.LayerTooLarge past `limit` bytes).
fn copy(r: *Io.Reader, out: *Io.Writer, hash: *Sha256, err: anytype, limit: u64) !u64 {
    var buffer: [64 << 10]u8 = undefined;
    var n: u64 = 0;
    while (true) {
        const got = r.readSliceShort(&buffer) catch |e| switch (e) {
            error.ReadFailed => return err.* orelse e,
        };
        if (got == 0) return n;
        if (got > limit - n) return error.LayerTooLarge;
        hash.update(buffer[0..got]);
        try out.writeAll(buffer[0..got]);
        n += got;
    }
}

/// Merges layers into a tree, the first layer at the bottom. A layer's entries replace what the
/// layers below have at their paths (directories merge), `.wh.<name>` removes `<name>` from
/// below and `.wh..wh..opq` empties its directory of what is below. Parent directories that are
/// symlinks are followed (within the tree), as a runtime extracting into the merged root does.
pub const Merge = struct {
    tree: *Tree,
    gpa: std.mem.Allocator,
    /// Nodes the current layer made or changed: its own whiteouts don't apply to them.
    touched: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    stats: Stats = .{},

    pub const Stats = struct {
        entries: u64 = 0,
        whiteouts: u64 = 0,
        opaque_dirs: u64 = 0,
        hard_links: u64 = 0,
        /// Entries left out: unsafe names (".."), names too long, hard links to nothing,
        /// symlinks with empty or too long targets, paths through a symlink loop.
        skipped: u64 = 0,
        xattrs: u64 = 0,
    };

    pub fn init(gpa: std.mem.Allocator, t: *Tree) Merge {
        return .{ .tree = t, .gpa = gpa };
    }

    pub fn deinit(m: *Merge) void {
        m.touched.deinit(m.gpa);
    }

    /// Adds the layer whose uncompressed tar is `blob`; its files' data stays there.
    pub fn addLayer(m: *Merge, io: Io, blob: Blob) !void {
        const file = try Io.Dir.cwd().openFile(io, blob.path, .{});
        defer file.close(io);
        var buffer: [64 << 10]u8 = undefined;
        var file_reader = file.reader(io, &buffer);
        try file_reader.seekTo(blob.offset);
        var limited_buffer: [4096]u8 = undefined;
        var limited = file_reader.interface.limited(.limited64(blob.size), &limited_buffer);
        try m.addTar(&limited.interface, blob.path, blob.offset);
    }

    /// Adds the layer whose uncompressed tar `in` reads: that tar is at `offset` in the file
    /// `path` (a host file, or one of `tree.reader`), where its files' data stays.
    pub fn addTar(m: *Merge, in: *Io.Reader, path: []const u8, offset: u64) !void {
        m.touched.clearRetainingCapacity();
        var r: tar.Reader = .init(m.gpa, in);
        defer r.deinit();
        while (try r.next()) |e| {
            const data: tree_mod.Data = if (e.kind == .file)
                .{ .range = .{ .path = path, .offset = offset + e.offset } }
            else
                .{ .bytes = "" };
            try m.add(e, data);
        }
    }

    /// Adds one tar entry of the current layer (`data`: where a regular file's bytes are).
    pub fn add(m: *Merge, e: tar.Entry, data: tree_mod.Data) !void {
        m.stats.entries += 1;
        m.stats.xattrs += e.xattrs;
        var parts_buffer: [256][]const u8 = undefined;
        const parts = split(e.name, &parts_buffer) orelse {
            m.stats.skipped += 1;
            return;
        };
        if (parts.len == 0) {
            // The root directory's own entry ("./").
            if (e.kind == .dir) setAttributes(m.tree.root, e);
            return;
        }
        const base = parts[parts.len - 1];
        const dir_parts = parts[0 .. parts.len - 1];
        if (std.mem.startsWith(u8, base, ".wh.")) {
            m.stats.whiteouts += 1;
            const dir = (m.resolve(dir_parts, false) catch null) orelse return;
            if (std.mem.eql(u8, base, ".wh..wh..opq")) {
                m.stats.opaque_dirs += 1;
                var i: usize = 0;
                while (i < dir.children.items.len) {
                    if (m.touched.contains(dir.children.items[i].node)) {
                        i += 1;
                    } else {
                        _ = dir.children.orderedRemove(i);
                    }
                }
            } else if (!std.mem.startsWith(u8, base, ".wh..wh.")) {
                const name = base[4..];
                if (dir.find(name)) |n| if (!m.touched.contains(n)) m.tree.remove(dir, name);
            }
            return;
        }
        // Symlink targets the kernel would refuse.
        if (e.kind == .symlink and (e.link.len == 0 or e.link.len >= 4096)) {
            m.stats.skipped += 1;
            return;
        }
        const dir = (m.resolve(dir_parts, true) catch {
            m.stats.skipped += 1;
            return;
        }).?;
        const node: *Node = switch (e.kind) {
            .dir => node: {
                if (dir.find(base)) |existing| if (existing.kind == .dir) {
                    setAttributes(existing, e);
                    try m.touched.put(m.gpa, existing, {});
                    return;
                };
                const n = try m.tree.node(.{ .kind = .dir, .mode = 0 });
                setAttributes(n, e);
                break :node n;
            },
            .hard_link => node: {
                var target_buffer: [256][]const u8 = undefined;
                const target = split(e.link, &target_buffer) orelse &.{};
                const found: ?*Node = if (target.len == 0) null else found: {
                    const tdir = (m.resolve(target[0 .. target.len - 1], false) catch null) orelse break :found null;
                    break :found tdir.find(target[target.len - 1]);
                };
                const n = found orelse {
                    m.stats.skipped += 1;
                    return;
                };
                if (n.kind == .dir) {
                    m.stats.skipped += 1;
                    return;
                }
                m.stats.hard_links += 1;
                break :node n;
            },
            else => node: {
                const n = try m.tree.node(.{ .kind = switch (e.kind) {
                    .file => .file,
                    .symlink => .symlink,
                    .char => .char,
                    .block => .block,
                    .fifo => .fifo,
                    .dir, .hard_link => unreachable,
                }, .mode = 0 });
                setAttributes(n, e);
                switch (e.kind) {
                    .file => {
                        n.size = e.size;
                        n.data = data;
                    },
                    .symlink => n.target = try m.tree.arena.dupe(u8, e.link),
                    .char, .block => {
                        n.major = e.major;
                        n.minor = e.minor;
                    },
                    else => {},
                }
                break :node n;
            },
        };
        m.tree.put(dir, base, node) catch |err| switch (err) {
            error.BadName => {
                m.stats.skipped += 1;
                return;
            },
            else => return err,
        };
        try m.touched.put(m.gpa, node, {});
    }

    /// The directory at `parts`, following symlinks within the tree. Missing directories (and
    /// non-directories in the way) are made if `create`, else it is null.
    fn resolve(m: *Merge, parts: []const []const u8, create: bool) !?*Node {
        // Components still to walk, the next one last.
        var todo: std.ArrayList([]const u8) = .empty;
        defer todo.deinit(m.gpa);
        var path: std.ArrayList(*Node) = .empty;
        defer path.deinit(m.gpa);
        try path.append(m.gpa, m.tree.root);
        var i = parts.len;
        while (i > 0) {
            i -= 1;
            try todo.append(m.gpa, parts[i]);
        }
        var hops: u32 = 0;
        while (todo.pop()) |name| {
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (path.items.len > 1) _ = path.pop();
                continue;
            }
            const cur = path.items[path.items.len - 1];
            if (cur.find(name)) |child| switch (child.kind) {
                .dir => {
                    try path.append(m.gpa, child);
                    continue;
                },
                .symlink => {
                    hops += 1;
                    if (hops > 40) return error.SymlinkLoop;
                    if (std.mem.startsWith(u8, child.target, "/")) path.shrinkRetainingCapacity(1);
                    // Cleaned lexically first ("x/../y" is "y", x need not exist).
                    var target: std.ArrayList([]const u8) = .empty;
                    defer target.deinit(m.gpa);
                    var it = std.mem.tokenizeScalar(u8, child.target, '/');
                    while (it.next()) |p| {
                        if (std.mem.eql(u8, p, ".")) continue;
                        if (std.mem.eql(u8, p, "..") and target.items.len > 0 and !std.mem.eql(u8, target.getLast(), "..")) {
                            _ = target.pop();
                            continue;
                        }
                        try target.append(m.gpa, p);
                    }
                    var k = target.items.len;
                    while (k > 0) {
                        k -= 1;
                        try todo.append(m.gpa, target.items[k]);
                    }
                    continue;
                },
                else => if (!create) return null,
            } else if (!create) return null;
            const d = try m.tree.node(.{ .kind = .dir, .mode = 0o755 });
            try m.tree.put(cur, name, d);
            try m.touched.put(m.gpa, d, {});
            try path.append(m.gpa, d);
        }
        return path.items[path.items.len - 1];
    }
};

fn setAttributes(n: *Node, e: tar.Entry) void {
    n.mode = e.mode;
    n.uid = e.uid;
    n.gid = e.gid;
    n.mtime = e.mtime;
}

/// A tar name's components ("./usr//bin/" -> "usr", "bin"); null if it has ".." or too many.
fn split(name: []const u8, buffer: [][]const u8) ?[]const []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, name, '/');
    while (it.next()) |p| {
        if (std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..") or n == buffer.len) return null;
        buffer[n] = p;
        n += 1;
    }
    return buffer[0..n];
}

// What the container runs.

/// The command, environment, directory and user an image runs with, resolved against its files
/// (user and group names from /etc/passwd and /etc/group).
pub const Run = struct {
    /// The command is the entrypoint followed by cmd (arguments at boot replace cmd).
    entrypoint: []const []const u8,
    cmd: []const []const u8,
    env: []const []const u8,
    cwd: []const u8,
    uid: u32,
    gid: u32,
    groups: []const u32,
};

pub const RunOptions = struct {
    /// Replace the image's Entrypoint and Cmd (null: keep).
    entrypoint: ?[]const []const u8 = null,
    cmd: ?[]const []const u8 = null,
    hostname: []const u8 = "wasm-vm",
    /// An image without Entrypoint and Cmd is error.NoCommand (false: it runs nothing yet, the
    /// command comes later, `selectCommand`).
    require_command: bool = true,
};

/// The entrypoint and command to run: `options`' if they say, else the image's. A new entrypoint
/// drops the image's Cmd (as `docker run --entrypoint` does).
pub fn selectCommand(entrypoint: ?[]const []const u8, cmd: ?[]const []const u8, options: RunOptions) error{NoCommand}!struct { []const []const u8, []const []const u8 } {
    const e = options.entrypoint orelse entrypoint orelse &.{};
    const c = options.cmd orelse if (options.entrypoint != null) &.{} else cmd orelse &.{};
    if (e.len + c.len == 0) return error.NoCommand;
    return .{ e, c };
}

/// A command given as text: a JSON array of strings as it is, or a string for /bin/sh -c.
pub fn parseCommand(arena: std.mem.Allocator, text: []const u8) error{ BadCommand, OutOfMemory }![]const []const u8 {
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, text, " "), "[")) {
        return std.json.parseFromSliceLeaky([]const []const u8, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadCommand,
        };
    }
    return arena.dupe([]const u8, &.{ "/bin/sh", "-c", text });
}

pub fn runConfig(arena: std.mem.Allocator, io: Io, t: *const Tree, config: Config, options: RunOptions) !Run {
    const c = config.config orelse Container{};
    const entrypoint, const cmd = selectCommand(c.Entrypoint, c.Cmd, options) catch |err|
        if (options.require_command) return err else .{ &.{}, &.{} };

    // The user: "name" or "uid", with ":group" or ":gid".
    const user_spec = c.User orelse "";
    const colon = std.mem.indexOfScalar(u8, user_spec, ':');
    const user = if (colon) |i| user_spec[0..i] else user_spec;
    const group: ?[]const u8 = if (colon) |i| user_spec[i + 1 ..] else null;
    const passwd = try readTreeFile(arena, io, t, "etc/passwd");
    const groups_file = try readTreeFile(arena, io, t, "etc/group");
    // A name, or a number (which needn't be in /etc/passwd).
    const number: ?u32 = std.fmt.parseInt(u32, user, 10) catch null;
    const want_name = if (user.len == 0) "root" else user;
    var uid: u32 = number orelse 0;
    var gid: u32 = 0;
    var home: []const u8 = "/";
    var name: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const n = f.next().?;
        _ = f.next();
        const u = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        const g = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        _ = f.next();
        const h = f.next() orelse continue;
        if (if (number) |want| u == want else std.mem.eql(u8, n, want_name)) {
            uid = u;
            gid = g;
            home = h;
            name = n;
            break;
        }
    }
    if (name == null and number == null and user.len > 0) return error.UnknownUser;
    var groups: std.ArrayList(u32) = .empty;
    if (group) |g| {
        gid = std.fmt.parseInt(u32, g, 10) catch try groupId(groups_file, g) orelse return error.UnknownGroup;
    } else if (name) |n| {
        // Supplementary groups: those that list the user.
        var it = std.mem.tokenizeScalar(u8, groups_file, '\n');
        while (it.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            _ = f.next();
            _ = f.next();
            const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            var members = std.mem.tokenizeScalar(u8, f.next() orelse continue, ',');
            while (members.next()) |member| {
                if (std.mem.eql(u8, member, n) and id != gid) try groups.append(arena, id);
            }
        }
    }

    var env: std.ArrayList([]const u8) = .empty;
    const has = struct {
        fn f(list: []const []const u8, key: []const u8) bool {
            for (list) |v| if (std.mem.startsWith(u8, v, key) and v.len > key.len and v[key.len] == '=') return true;
            return false;
        }
    }.f;
    const image_env = c.Env orelse &.{};
    if (!has(image_env, "PATH")) try env.append(arena, "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    try env.append(arena, try std.fmt.allocPrint(arena, "HOSTNAME={s}", .{options.hostname}));
    try env.appendSlice(arena, image_env);
    if (!has(image_env, "HOME")) try env.append(arena, try std.fmt.allocPrint(arena, "HOME={s}", .{home}));
    if (!has(image_env, "TERM")) try env.append(arena, "TERM=xterm");
    const cwd = c.WorkingDir orelse "";
    return .{
        .entrypoint = entrypoint,
        .cmd = cmd,
        .env = env.items,
        .cwd = if (cwd.len == 0) "/" else cwd,
        .uid = uid,
        .gid = gid,
        .groups = groups.items,
    };
}

fn groupId(groups_file: []const u8, name: []const u8) !?u32 {
    var it = std.mem.tokenizeScalar(u8, groups_file, '\n');
    while (it.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        if (!std.mem.eql(u8, f.next().?, name)) continue;
        _ = f.next();
        return std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
    }
    return null;
}

/// A small regular file of the tree ("" if there is none).
fn readTreeFile(arena: std.mem.Allocator, io: Io, t: *const Tree, path: []const u8) ![]const u8 {
    const n = t.lookup(path) orelse return "";
    if (n.kind != .file or n.size > 4 << 20) return "";
    return switch (n.data) {
        .bytes => |b| b,
        .path => |p| readBlob(arena, io, .{ .path = p, .size = n.size }, 4 << 20),
        .range => |r| readBlob(arena, io, .{ .path = r.path, .offset = r.offset, .size = n.size }, 4 << 20),
    };
}

/// The tree's finishing touches for a container (`addRuntimeFiles`, the working directory) and
/// what it runs.
pub fn finishTree(arena: std.mem.Allocator, io: Io, t: *Tree, config: Config, options: RunOptions) !Run {
    try addRuntimeFiles(t, options.hostname);
    const run = try runConfig(arena, io, t, config, options);
    // The working directory exists (as a runtime makes it).
    if (t.lookup(run.cwd) == null) _ = try t.mkdirs(run.cwd);
    return run;
}

/// The initramfs's /container/ for src/guest/init.zig: what `r` runs.
pub fn containerFiles(arena: std.mem.Allocator, r: Run, hostname: []const u8) ![]const initramfs.File {
    const strings = struct {
        fn f(a: std.mem.Allocator, list: []const []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (list) |s| {
                if (std.mem.indexOfScalar(u8, s, 0) != null) return error.BadCommand;
                try out.appendSlice(a, s);
                try out.append(a, 0);
            }
            return out.items;
        }
    }.f;
    var ids: std.ArrayList(u8) = .empty;
    try ids.print(arena, "{d} {d}", .{ r.uid, r.gid });
    for (r.groups) |g| try ids.print(arena, " {d}", .{g});
    try ids.append(arena, '\n');
    return arena.dupe(initramfs.File, &.{
        .{ .name = "container/entrypoint", .data = try strings(arena, r.entrypoint) },
        .{ .name = "container/cmd", .data = try strings(arena, r.cmd) },
        .{ .name = "container/env", .data = try strings(arena, r.env) },
        .{ .name = "container/cwd", .data = r.cwd },
        .{ .name = "container/hostname", .data = hostname },
        .{ .name = "container/ids", .data = ids.items },
    });
}

/// What a container's root needs besides the image's files: the mount points /dev, /proc,
/// /sys, /tmp and /run, /etc/hostname, and /etc/hosts if the image has none.
pub fn addRuntimeFiles(t: *Tree, hostname: []const u8) !void {
    for ([_][]const u8{ "dev", "proc", "sys", "run" }) |d| {
        if (t.lookup(d) == null) _ = try t.mkdirs(d);
    }
    if (t.lookup("tmp") == null) (try t.mkdirs("tmp")).mode = 0o1777;
    const etc = try t.mkdirs("etc");
    const hostname_line = try std.fmt.allocPrint(t.arena, "{s}\n", .{hostname});
    _ = try t.addFile("etc/hostname", hostname_line, 0o644);
    if (etc.find("hosts") == null) {
        const hosts = try std.fmt.allocPrint(t.arena, "127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n127.0.1.1\t{s}\n", .{hostname});
        _ = try t.addFile("etc/hosts", hosts, 0o644);
    }
}

// Tests.

const testing = std.testing;

test "digests" {
    const d = digestOf("hello");
    try testing.expectEqualStrings("sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &d);
    try verify("hello", &d);
    try testing.expectError(error.DigestMismatch, verify("hellO", &d));
    try testing.expectError(error.UnsupportedDigest, digestHex("sha512:abcd"));
    try testing.expectError(error.BadDigest, digestHex("sha256:../../etc/passwd"));
    try testing.expectError(error.BadDigest, digestHex("sha256:2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824"));
    try testing.expectError(error.BadDigest, digestHex("2cf24dba"));
}

test "platforms" {
    const p = try Platform.parse("linux/arm64/v8");
    try testing.expectEqualStrings("v8", p.variant);
    try testing.expectEqualStrings("", (try Platform.parse("linux/amd64")).variant);
    try testing.expectError(error.BadPlatform, Platform.parse("linux"));
    try testing.expectError(error.BadPlatform, Platform.parse("linux/arm64/v8/x"));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("linux/arm64/v8", try std.fmt.bufPrint(&buf, "{f}", .{p}));
}

test "manifest lists and platform selection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A Docker manifest list (no media type in the body) and an OCI index with attestations.
    const list =
        \\{"manifests":[
        \\ {"digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"amd64","os":"linux"},"size":528},
        \\ {"digest":"sha256:2222222222222222222222222222222222222222222222222222222222222222","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"arm","os":"linux","variant":"v7"},"size":528},
        \\ {"digest":"sha256:3333333333333333333333333333333333333333333333333333333333333333","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"arm64","os":"linux","variant":"v8"},"size":528}
        \\],"mediaType":"application/vnd.docker.distribution.manifest.list.v2+json","schemaVersion":2}
    ;
    const doc = try parseDocument(arena, list, media.docker_list);
    const d = try selectPlatform(doc.index, .{});
    try testing.expectEqualStrings("sha256:3333333333333333333333333333333333333333333333333333333333333333", d.digest);
    try testing.expectEqual(528, d.size);
    try testing.expectError(error.NoMatchingPlatform, selectPlatform(doc.index, .{ .architecture = "riscv64", .variant = "" }));
    try testing.expectEqualStrings("sha256:2222222222222222222222222222222222222222222222222222222222222222", (try selectPlatform(doc.index, .{ .architecture = "arm", .variant = "v7" })).digest);
    var w_buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&w_buf);
    try writePlatforms(&w, doc.index);
    try testing.expectEqualStrings("linux/amd64, linux/arm/v7, linux/arm64/v8", w.buffered());

    const index =
        \\{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[
        \\ {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":1,"platform":{"architecture":"unknown","os":"unknown"},
        \\  "annotations":{"vnd.docker.reference.digest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","vnd.docker.reference.type":"attestation-manifest"}},
        \\ {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","size":1,"platform":{"architecture":"arm64","os":"linux"}},
        \\ {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","size":1,"platform":{"architecture":"arm64","os":"linux","variant":"v9"}}
        \\]}
    ;
    const idx = try parseDocument(arena, index, null);
    // arm64 without a variant is v8.
    try testing.expectEqualStrings("sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", (try selectPlatform(idx.index, .{})).digest);
    try testing.expectEqualStrings("sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd", (try selectPlatform(idx.index, .{ .variant = "v9" })).digest);

    const manifest =
        \\{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json",
        \\ "config":{"mediaType":"application/vnd.docker.container.image.v1+json","size":1472,"digest":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"},
        \\ "layers":[{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":3,"digest":"sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"}]}
    ;
    const m = (try parseDocument(arena, manifest, null)).manifest;
    try testing.expectEqual(1472, m.config.size);
    try testing.expectEqual(1, m.layers.len);
    try testing.expectError(error.UnsupportedManifest, parseDocument(arena, "{\"schemaVersion\":1,\"fsLayers\":[]}", null));
    try testing.expectError(error.BadManifest, parseDocument(arena, "{\"schemaVersion\":2}", null));
    try testing.expectError(error.BadManifest, parseDocument(arena, "not json", null));

    const config =
        \\{"architecture":"arm64","os":"linux","variant":"v8","config":{"Env":["PATH=/bin"],"Cmd":["/bin/sh"],"WorkingDir":"/w"},
        \\ "rootfs":{"type":"layers","diff_ids":["sha256:0000000000000000000000000000000000000000000000000000000000000000"]}}
    ;
    const c = try parseConfig(arena, config);
    try testing.expectEqualStrings("/bin/sh", c.config.?.Cmd.?[0]);
    try checkImage(c, 1, .{});
    try testing.expectError(error.LayerCountMismatch, checkImage(c, 2, .{}));
    try testing.expectError(error.WrongPlatform, checkImage(c, 1, .{ .architecture = "amd64", .variant = "" }));
    try testing.expectError(error.BadConfig, parseConfig(arena, "{\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[\"sha256:x\"]}}"));
}

/// A tar archive built in memory, for the tests.
const TestTar = struct {
    out: Io.Writer.Allocating,

    fn init() TestTar {
        return .{ .out = .init(testing.allocator) };
    }

    fn add(t: *TestTar, header: tar.Writer.Header, data: []const u8) !void {
        try (tar.Writer{ .out = &t.out.writer }).add(header, data);
    }

    fn finish(t: *TestTar) ![]const u8 {
        try (tar.Writer{ .out = &t.out.writer }).finish();
        return t.out.written();
    }

    /// Adds the archive's entries to `m` as a layer (data as bytes in the archive).
    fn apply(t: *TestTar, m: *Merge) !void {
        const bytes = try t.finish();
        m.touched.clearRetainingCapacity();
        var in: Io.Reader = .fixed(bytes);
        var r: tar.Reader = .init(testing.allocator, &in);
        defer r.deinit();
        while (try r.next()) |e| {
            const data = try m.tree.arena.dupe(u8, bytes[@intCast(e.offset)..][0..@intCast(e.size)]);
            try m.add(e, .{ .bytes = data });
        }
    }
};

fn fileText(t: *const Tree, path: []const u8) ?[]const u8 {
    const n = t.lookup(path) orelse return null;
    return n.data.bytes;
}

test "layers: whiteouts, opaque directories, links, symlinked parents" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var t = try Tree.init(arena_state.allocator());
    var m: Merge = .init(testing.allocator, &t);
    defer m.deinit();

    var l1: TestTar = .init();
    defer l1.out.deinit();
    try l1.add(.{ .name = "./", .kind = .dir, .mode = 0o700 }, "");
    try l1.add(.{ .name = "./etc/", .kind = .dir, .mode = 0o755 }, "");
    try l1.add(.{ .name = "./etc/passwd", .uid = 0 }, "root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000::/home/app:/bin/sh\n");
    try l1.add(.{ .name = "./etc/group" }, "root:x:0:\nwheel:x:10:app\napp:x:1000:\n");
    try l1.add(.{ .name = "./etc/old", .mode = 0o600 }, "old");
    try l1.add(.{ .name = "./etc/hard", .kind = .hard_link, .link = "./etc/old" }, "");
    try l1.add(.{ .name = "./usr/lib/", .kind = .dir }, "");
    try l1.add(.{ .name = "./usr/lib/libc.so", .mode = 0o755 }, "libc");
    try l1.add(.{ .name = "./lib", .kind = .symlink, .link = "usr/lib" }, "");
    try l1.add(.{ .name = "./opq/", .kind = .dir }, "");
    try l1.add(.{ .name = "./opq/a" }, "a");
    try l1.add(.{ .name = "./opq/b" }, "b");
    try l1.add(.{ .name = "./gone/", .kind = .dir }, "");
    try l1.add(.{ .name = "./gone/x" }, "x");
    try l1.add(.{ .name = "./dev/null", .kind = .char, .major = 1, .minor = 3, .mode = 0o666 }, "");
    try l1.add(.{ .name = "../escape" }, "no");
    try l1.add(.{ .name = "./a/../../escape" }, "no");
    try l1.add(.{ .name = "./" ++ "n" ** 256 }, "too long");
    try l1.add(.{ .name = "./" ++ "d" ** 120 ++ "/long-name", .long = .gnu, .uid = 5 }, "long");
    try l1.apply(&m);
    try testing.expectEqual(0o700, t.root.mode);
    try testing.expectEqual(3, m.stats.skipped);
    try testing.expectEqual(1, m.stats.hard_links);
    try testing.expectEqual(t.lookup("etc/old").?, t.lookup("etc/hard").?);
    try testing.expectEqual(5, t.lookup("d" ** 120 ++ "/long-name").?.uid);
    try testing.expectEqual(3, t.lookup("dev/null").?.minor);
    try testing.expectEqual(null, t.lookup("escape"));

    var l2: TestTar = .init();
    defer l2.out.deinit();
    // A file under the symlinked lib lands in usr/lib.
    try l2.add(.{ .name = "lib/libm.so" }, "libm");
    // Whiteouts hide what is below, but not this layer's own files.
    try l2.add(.{ .name = "etc/new" }, "new");
    try l2.add(.{ .name = "etc/.wh.new" }, "");
    try l2.add(.{ .name = "etc/.wh.old" }, "");
    try l2.add(.{ .name = ".wh.gone" }, "");
    try l2.add(.{ .name = ".wh.nothing" }, "");
    try l2.add(.{ .name = "missing/.wh.x" }, "");
    try l2.add(.{ .name = "opq/c" }, "c");
    try l2.add(.{ .name = "opq/.wh..wh..opq" }, "");
    // A directory replaces a file, a file a directory, and an existing directory keeps its
    // files but takes the new attributes.
    try l2.add(.{ .name = "etc/passwd/", .kind = .dir }, "");
    try l2.add(.{ .name = "usr", .mode = 0o644 }, "file now");
    try l2.add(.{ .name = "etc/", .kind = .dir, .mode = 0o750, .uid = 7 }, "");
    // A hard link to a file of a lower layer.
    try l2.add(.{ .name = "hard2", .kind = .hard_link, .link = "etc/hard" }, "");
    try l2.add(.{ .name = "hard3", .kind = .hard_link, .link = "nope" }, "");
    try l2.apply(&m);
    try testing.expectEqual(null, t.lookup("usr/lib/libc.so"));
    try testing.expectEqualStrings("file now", fileText(&t, "usr").?);
    try testing.expectEqualStrings("new", fileText(&t, "etc/new").?);
    try testing.expectEqual(null, t.lookup("etc/old"));
    try testing.expectEqualStrings("old", fileText(&t, "etc/hard").?);
    try testing.expectEqual(t.lookup("etc/hard").?, t.lookup("hard2").?);
    try testing.expectEqual(null, t.lookup("gone"));
    try testing.expectEqual(null, t.lookup("missing"));
    try testing.expectEqual(null, t.lookup("opq/a"));
    try testing.expectEqualStrings("c", fileText(&t, "opq/c").?);
    try testing.expectEqual(1, t.lookup("opq").?.children.items.len);
    try testing.expectEqual(tree_mod.Kind.dir, t.lookup("etc/passwd").?.kind);
    try testing.expectEqual(0o750, t.lookup("etc").?.mode);
    try testing.expectEqual(7, t.lookup("etc").?.uid);
    try testing.expect(t.lookup("etc/group") != null);
    try testing.expectEqual(1, m.stats.opaque_dirs);
    try testing.expectEqual(6, m.stats.whiteouts);

    // Before l2 replaced usr, lib/libm.so went to usr/lib through the symlink: check that with
    // a fresh symlink chain, including an absolute one and a loop.
    var l3: TestTar = .init();
    defer l3.out.deinit();
    try l3.add(.{ .name = "real/", .kind = .dir }, "");
    try l3.add(.{ .name = "abs", .kind = .symlink, .link = "/real" }, "");
    try l3.add(.{ .name = "rel", .kind = .symlink, .link = "./x/../abs" }, "");
    try l3.add(.{ .name = "rel/f" }, "f");
    try l3.add(.{ .name = "loop", .kind = .symlink, .link = "loop" }, "");
    try l3.add(.{ .name = "loop/f" }, "f");
    try l3.add(.{ .name = "empty", .kind = .symlink, .link = "" }, "");
    try l3.apply(&m);
    try testing.expectEqualStrings("f", fileText(&t, "real/f").?);
    try testing.expectEqual(tree_mod.Kind.symlink, t.lookup("rel").?.kind);
    try testing.expectEqual(null, t.lookup("x"));
    try testing.expectEqual(null, t.lookup("empty"));
    try testing.expectEqual(6, m.stats.skipped);
}

test runConfig {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try Tree.init(arena);
    _ = try t.mkdirs("etc");
    _ = try t.addFile("etc/passwd", "root:x:0:0:root:/root:/bin/sh\napp:x:1000:1001::/home/app:/bin/sh\n", 0o644);
    _ = try t.addFile("etc/group", "root:x:0:\nwheel:x:10:root,app\napp:x:1001:\nstaff:x:50:\n", 0o644);
    const io = testing.io;
    var config: Config = .{ .config = .{ .Entrypoint = &.{"/entry"}, .Cmd = &.{ "a", "b" }, .Env = &.{ "PATH=/x", "A=1" }, .User = "app" } };
    var r = try runConfig(arena, io, &t, config, .{});
    try testing.expectEqualStrings("/entry", r.entrypoint[0]);
    try testing.expectEqualStrings("b", r.cmd[1]);
    try testing.expectEqual(1000, r.uid);
    try testing.expectEqual(1001, r.gid);
    try testing.expectEqualSlices(u32, &.{10}, r.groups);
    try testing.expectEqualStrings("/", r.cwd);
    try testing.expectEqualStrings("HOSTNAME=wasm-vm", r.env[0]);
    try testing.expectEqualStrings("PATH=/x", r.env[1]);
    try testing.expectEqualStrings("HOME=/home/app", r.env[3]);
    try testing.expectEqualStrings("TERM=xterm", r.env[4]);
    // Overrides: a new Cmd keeps the Entrypoint; a new Entrypoint drops the Cmd.
    r = try runConfig(arena, io, &t, config, .{ .cmd = &.{"c"} });
    try testing.expectEqualStrings("/entry", r.entrypoint[0]);
    try testing.expectEqualStrings("c", r.cmd[0]);
    r = try runConfig(arena, io, &t, config, .{ .entrypoint = &.{"/bin/sh"} });
    try testing.expectEqual(1, r.entrypoint.len);
    try testing.expectEqual(0, r.cmd.len);
    config.config.?.User = "1000:staff";
    r = try runConfig(arena, io, &t, config, .{});
    try testing.expectEqual(1000, r.uid);
    try testing.expectEqual(50, r.gid);
    config.config.?.User = "4242:4243";
    r = try runConfig(arena, io, &t, config, .{});
    try testing.expectEqual(4242, r.uid);
    try testing.expectEqual(4243, r.gid);
    try testing.expectEqualStrings("HOME=/", r.env[r.env.len - 2]);
    config.config.?.User = "nobody";
    try testing.expectError(error.UnknownUser, runConfig(arena, io, &t, config, .{}));
    config.config.?.User = null;
    r = try runConfig(arena, io, &t, config, .{});
    try testing.expectEqual(0, r.uid);
    try testing.expectEqualSlices(u32, &.{10}, r.groups);
    config.config.?.Entrypoint = null;
    config.config.?.Cmd = null;
    try testing.expectError(error.NoCommand, runConfig(arena, io, &t, config, .{}));
}

test unpackLayer {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache = try std.fmt.allocPrint(arena, "{s}/cache", .{base});

    // A tar made by GNU tar and compressed by zstd -19 (std has no zstd compressor).
    const zst = comptime hex: {
        const h = "28b52ffd6400274d020072430b10b0eb640dd408338946b330f255432005052cc1a3027a8bfd5acc2e3b6fae752849e3e1ba64d86ec974ff2e620a2060370ff1854f27280c0310fecf4cde0a020705b09d041c9fea8cfb";
        var b: [h.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&b, h) catch unreachable;
        break :hex b;
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "z", .data = &zst });
    const z_layer: Layer = .{
        .blob = .{ .path = try std.fmt.allocPrint(arena, "{s}/z", .{base}), .size = zst.len },
        .digest = "sha256:8a48852250558e434c67c7bec6c83588c85d03ac13a911b99919e18f4be4c255",
        .diff_id = "sha256:27fee734bb67b748e2fcbe552e5062f518a7ea9783122b0848b7d92145822446",
        .media_type = "application/vnd.oci.image.layer.v1.tar+zstd",
    };
    var u = try unpackLayer(arena, io, z_layer, cache, 1 << 20);
    try testing.expectEqual(.zstd, u.compression);
    try testing.expectEqual(10240, u.blob.size);
    var t = try Tree.init(arena);
    var m: Merge = .init(gpa, &t);
    defer m.deinit();
    try m.addLayer(io, u.blob);
    const z = t.lookup("z.txt").?;
    try testing.expectEqualStrings("zstd layer\n", try readBlob(arena, io, .{ .path = z.data.range.path, .offset = z.data.range.offset, .size = z.size }, 100));
    // Again: from the cache.
    u = try unpackLayer(arena, io, z_layer, cache, 1 << 20);
    try testing.expect(u.cached);

    // Two gzip members, inside a bigger file (as in a `docker save` archive), and the same
    // tar uncompressed.
    var layer: TestTar = .init();
    defer layer.out.deinit();
    try layer.add(.{ .name = "a" }, "x" ** 3000);
    try layer.add(.{ .name = "b" }, "y" ** 3000);
    const tar_bytes = try layer.finish();
    var file: Io.Writer.Allocating = try .initCapacity(arena, 4096);
    try file.writer.writeAll("prefix..");
    const window = try arena.alloc(u8, flate.max_window_len);
    var first_member: usize = 0;
    for ([_][]const u8{ tar_bytes[0..1000], tar_bytes[1000..] }) |part| {
        first_member = file.written().len - 8;
        var compress: flate.Compress = try .init(&file.writer, window, .gzip, .default);
        try compress.writer.writeAll(part);
        try compress.finish();
    }
    const gz = file.written()[8..];
    try file.writer.writeAll("suffix");
    try tmp.dir.writeFile(io, .{ .sub_path = "g", .data = file.written() });
    var g_layer: Layer = .{
        .blob = .{ .path = try std.fmt.allocPrint(arena, "{s}/g", .{base}), .offset = 8, .size = gz.len },
        .digest = try arena.dupe(u8, &digestOf(gz)),
        .diff_id = try arena.dupe(u8, &digestOf(tar_bytes)),
        .media_type = "",
    };
    u = try unpackLayer(arena, io, g_layer, cache, 1 << 20);
    try testing.expectEqual(.gzip, u.compression);
    try testing.expectEqualStrings(tar_bytes, try readBlob(arena, io, u.blob, 1 << 20));

    try tmp.dir.writeFile(io, .{ .sub_path = "t", .data = tar_bytes });
    const t_layer: Layer = .{
        .blob = .{ .path = try std.fmt.allocPrint(arena, "{s}/t", .{base}), .size = tar_bytes.len },
        .digest = null,
        .diff_id = g_layer.diff_id,
        .media_type = "",
    };
    u = try unpackLayer(arena, io, t_layer, cache, 1 << 20);
    try testing.expectEqual(.none, u.compression);
    try testing.expectEqualStrings(t_layer.blob.path, u.blob.path);

    // The limit: up to it, and past it from the cache, unpacked (with nothing left behind) and as
    // a plain tar.
    _ = try unpackLayer(arena, io, g_layer, cache, tar_bytes.len);
    try testing.expectError(error.LayerTooLarge, unpackLayer(arena, io, g_layer, cache, tar_bytes.len - 1));
    try tmp.dir.deleteTree(io, "cache");
    try testing.expectError(error.LayerTooLarge, unpackLayer(arena, io, g_layer, cache, tar_bytes.len - 1));
    try testing.expectError(error.LayerTooLarge, unpackLayer(arena, io, z_layer, cache, 10239));
    try testing.expectError(error.LayerTooLarge, unpackLayer(arena, io, t_layer, cache, tar_bytes.len - 1));
    var left = try tmp.dir.openDir(io, "cache/layers/sha256", .{ .iterate = true });
    defer left.close(io);
    var it = left.iterate();
    try testing.expectEqual(null, try it.next(io));
    try testing.expectEqual(64 << 20, layerLimit(0));
    try testing.expectEqual(std.math.maxInt(u64), layerLimit(std.math.maxInt(u64)));

    // Wrong digests: the blob's, then the uncompressed one (not cached either way).
    try tmp.dir.deleteTree(io, "cache");
    g_layer.digest = z_layer.digest;
    try testing.expectError(error.DigestMismatch, unpackLayer(arena, io, g_layer, cache, 1 << 20));
    g_layer.digest = null;
    g_layer.diff_id = z_layer.diff_id;
    try testing.expectError(error.DiffIdMismatch, unpackLayer(arena, io, g_layer, cache, 1 << 20));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/layers/sha256/27fee734bb67b748e2fcbe552e5062f518a7ea9783122b0848b7d92145822446", .{}));
    try testing.expectError(error.DiffIdMismatch, unpackLayer(arena, io, .{ .blob = t_layer.blob, .digest = null, .diff_id = z_layer.diff_id, .media_type = "" }, cache, 1 << 20));

    // Cut off, with a digest that says so: in a member, and between the two.
    g_layer.diff_id = t_layer.diff_id;
    for ([_]usize{ gz.len - 1, gz.len - 9, gz.len - 20, first_member, 40 }) |n| {
        g_layer.blob.size = n;
        g_layer.digest = try arena.dupe(u8, &digestOf(gz[0..n]));
        try testing.expectError(if (n == first_member) error.DiffIdMismatch else error.EndOfStream, unpackLayer(arena, io, g_layer, cache, 1 << 20));
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "cache/layers/sha256/{s}", .{g_layer.diff_id[7..]}), .{}));
}

test "a compressed layer that is cut off anywhere, read in pieces" {
    const gpa = testing.allocator;
    const text = deflate.sample.text ** 20;
    const window = try gpa.alloc(u8, windowLen(.zstd));
    defer gpa.free(window);
    // Two gzip members.
    var gz: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer gz.deinit();
    const first = 5000;
    var first_end: usize = 0;
    for ([_][]const u8{ text[0..first], text[first..] }) |part| {
        first_end = gz.written().len;
        var compress: flate.Compress = try .init(&gz.writer, window[0..flate.max_window_len], .gzip, .default);
        try compress.writer.writeAll(part);
        try compress.finish();
    }
    var out_buffer: [2 * text.len]u8 = undefined;
    for ([_]struct { Compression, []const u8, []const u8 }{
        .{ .gzip, gz.written(), text },
        .{ .zstd, &deflate.sample.zstd, deflate.sample.text },
    }) |case| {
        const compression, const stored, const want = case;
        for ([_]usize{ 1, 7, 64 << 10 }) |piece| {
            // (Less than its magic doesn't get here as zstd: `sniff`.)
            for (if (compression == .zstd) 4 else 0..stored.len + 1) |n| {
                var in_buffer: [256]u8 = undefined;
                var in: testing.Reader = .init(&in_buffer, &.{.{ .buffer = stored[0..n] }});
                in.artificial_limit = .limited(piece);
                var out: Io.Writer = .fixed(&out_buffer);
                var hash = Sha256.init(.{});
                const got = decompress(&in.interface, compression, window, &out, &hash, 1 << 20);
                // (After the first member, or with a byte of the second one, there is no telling:
                // what came out has another digest than the layer.)
                const whole = if (n == stored.len) want else if (compression == .gzip and (n == first_end or n == first_end + 1)) text[0..first] else {
                    try testing.expectError(error.EndOfStream, got);
                    continue;
                };
                try testing.expectEqual(whole.len, try got);
                try testing.expectEqualStrings(whole, out.buffered());
            }
        }
    }
}
