//! Tests of the page's OCI pull (root.zig), driven as web/oci-worker.js drives it, against a fake
//! registry in memory: the token flow, indexes and platforms, digests, layers with whiteouts and
//! opaque directories (gzip, plain and zstd), and the disk, which has to be the one the host's
//! `wasm-vm image` code makes from the same image.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const image = @import("image");
const oci = image.oci;
const tar = image.tar;
const root = @import("root.zig");
const Pull = root.Pull;

test "references" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r = try root.Ref.parse(arena, "alpine");
    try testing.expectEqualStrings("https://registry-1.docker.io/v2/library/alpine/", r.base);
    try testing.expectEqualStrings("https://docker.io/library/alpine:latest", r.name);
    r = try root.Ref.parse(arena, "http://127.0.0.1:5000/test/app:v1");
    try testing.expectEqualStrings("http://127.0.0.1:5000/v2/test/app/", r.base);
    try testing.expectEqualStrings("http://127.0.0.1:5000/test/app:v1", r.name);
    try testing.expectEqualStrings("v1", r.ref.tag);
    r = try root.Ref.parse(arena, "HTTPS://ghcr.io/owner/name@sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824");
    try testing.expectEqualStrings("https", r.scheme);
    try testing.expectEqualStrings("https://ghcr.io/v2/owner/name/", r.base);
    try testing.expectEqualStrings("sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", r.ref.manifestRef());
    // A registry under a path: the repository's first segments become its prefix, one by one.
    r = try root.Ref.parse(arena, "https://owner.github.io/site/registry/alpine:3.24");
    try testing.expectEqualStrings("https://owner.github.io/v2/site/registry/alpine/", r.base);
    try testing.expect(try r.shorter(arena));
    try testing.expectEqualStrings("https://owner.github.io/site/v2/registry/alpine/", r.base);
    try testing.expect(try r.shorter(arena));
    try testing.expectEqualStrings("https://owner.github.io/site/registry/v2/alpine/", r.base);
    try testing.expectEqualStrings("/site/registry", r.prefix);
    try testing.expectEqualStrings("alpine", r.ref.repository);
    try testing.expect(!try r.shorter(arena));
    try testing.expectEqualStrings("https://owner.github.io/site/registry/alpine:3.24", r.name);
    r = try root.Ref.parse(arena, "library/alpine");
    try testing.expect(!try r.shorter(arena));
    try testing.expectError(error.BadReference, root.Ref.parse(arena, "http://"));
    try testing.expectError(error.BadReference, root.Ref.parse(arena, "Alpine"));
    try testing.expectError(error.BadReference, root.Ref.parse(arena, "ftp://x/y"));
}

/// A test image: three layers (gzip, plain tar with whiteouts and an opaque directory, zstd),
/// a config that runs as a user in a directory with an environment, a manifest, and an index
/// with an amd64 image too (or only that).
const TestImage = struct {
    blobs: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    index: []const u8 = "",
    manifest: []const u8 = "",
    config: []const u8 = "",
    layers: [3][]const u8 = undefined,
    diff_ids: [3]oci.DigestText = undefined,

    // A tar made by GNU tar and compressed by zstd -19, with z.txt ("zstd layer\n").
    const zst = hex: {
        const h = "28b52ffd6400274d020072430b10b0eb640dd408338946b330f255432005052cc1a3027a8bfd5acc2e3b6fae752849e3e1ba64d86ec974ff2e620a2060370ff1854f27280c0310fecf4cde0a020705b09d041c9fea8cfb";
        var b: [h.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&b, h) catch unreachable;
        break :hex b;
    };
    const zst_diff_id = "sha256:27fee734bb67b748e2fcbe552e5062f518a7ea9783122b0848b7d92145822446";

    fn build(arena: std.mem.Allocator, arm64: bool) !TestImage {
        var img: TestImage = .{};
        var l1: Io.Writer.Allocating = .init(arena);
        var w: tar.Writer = .{ .out = &l1.writer };
        try w.add(.{ .name = "etc/", .kind = .dir, .mode = 0o755, .mtime = 1700000000 }, "");
        try w.add(.{ .name = "etc/passwd", .mtime = 1700000000 }, "root:x:0:0:root:/root:/bin/sh\napp:x:1000:1000::/home/app:/bin/sh\n");
        try w.add(.{ .name = "etc/group", .mtime = 1700000000 }, "root:x:0:\nwheel:x:10:app\napp:x:1000:\n");
        try w.add(.{ .name = "etc/motd", .mtime = 1700000000 }, "welcome\n");
        try w.add(.{ .name = "bin/hello", .mode = 0o755, .mtime = 1700000000 }, "#!/bin/sh\necho hello\n");
        try w.add(.{ .name = "data/gone", .mtime = 1700000000 }, "x");
        try w.add(.{ .name = "data/keep", .mtime = 1700000000 }, "kept");
        try w.add(.{ .name = "opq/a", .mtime = 1700000000 }, "a");
        try w.add(.{ .name = "big", .mtime = 1700000000 }, "0123456789abcdef" ** 40000);
        try w.finish();
        var gz: Io.Writer.Allocating = try .initCapacity(arena, 4096);
        const window = try arena.alloc(u8, std.compress.flate.max_window_len);
        var compress: std.compress.flate.Compress = try .init(&gz.writer, window, .gzip, .default);
        try compress.writer.writeAll(l1.written());
        try compress.finish();
        var l2: Io.Writer.Allocating = .init(arena);
        w = .{ .out = &l2.writer };
        try w.add(.{ .name = "data/.wh.gone", .mtime = 1700000100 }, "");
        try w.add(.{ .name = "etc/.wh.motd", .mtime = 1700000100 }, "");
        try w.add(.{ .name = "opq/.wh..wh..opq", .mtime = 1700000100 }, "");
        try w.add(.{ .name = "opq/b", .uid = 1000, .gid = 1000, .mtime = 1700000100 }, "b");
        try w.finish();
        img.layers = .{ gz.written(), l2.written(), &zst };
        img.diff_ids = .{ oci.digestOf(l1.written()), oci.digestOf(l2.written()), zst_diff_id.* };

        img.config = try std.fmt.allocPrint(arena,
            \\{{"architecture":"arm64","os":"linux","config":{{"User":"app","Env":["PATH=/bin","GREETING=hi"],
            \\"Entrypoint":["/bin/hello"],"Cmd":["world"],"WorkingDir":"/work"}},
            \\"rootfs":{{"type":"layers","diff_ids":["{s}","{s}","{s}"]}}}}
        , .{ &img.diff_ids[0], &img.diff_ids[1], &img.diff_ids[2] });
        img.manifest = try std.fmt.allocPrint(arena,
            \\{{"schemaVersion":2,"mediaType":"{s}","config":{{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"{s}","size":{d}}},
            \\"layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"{s}","size":{d}}},
            \\{{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"{s}","size":{d}}},
            \\{{"mediaType":"application/vnd.oci.image.layer.v1.tar+zstd","digest":"{s}","size":{d}}}]}}
        , .{
            oci.media.oci_manifest,
            &oci.digestOf(img.config),
            img.config.len,
            &oci.digestOf(img.layers[0]),
            img.layers[0].len,
            &oci.digestOf(img.layers[1]),
            img.layers[1].len,
            &oci.digestOf(img.layers[2]),
            img.layers[2].len,
        });
        const amd64 = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
        img.index = if (arm64) try std.fmt.allocPrint(arena,
            \\{{"schemaVersion":2,"mediaType":"{s}","manifests":[
            \\{{"mediaType":"{s}","digest":"{s}","size":10,"platform":{{"architecture":"amd64","os":"linux"}}}},
            \\{{"mediaType":"{s}","digest":"{s}","size":{d},"platform":{{"architecture":"arm64","os":"linux","variant":"v8"}}}}]}}
        , .{ oci.media.oci_index, oci.media.oci_manifest, amd64, oci.media.oci_manifest, &oci.digestOf(img.manifest), img.manifest.len }) else try std.fmt.allocPrint(arena,
            \\{{"schemaVersion":2,"mediaType":"{s}","manifests":[
            \\{{"mediaType":"{s}","digest":"{s}","size":10,"platform":{{"architecture":"amd64","os":"linux"}}}},
            \\{{"mediaType":"{s}","digest":"{s}","size":10,"platform":{{"architecture":"arm","os":"linux","variant":"v7"}}}}]}}
        , .{ oci.media.oci_index, oci.media.oci_manifest, amd64, oci.media.oci_manifest, amd64 });
        for ([_][]const u8{ img.manifest, img.config, img.layers[0], img.layers[1], img.layers[2] }) |b| {
            try img.blobs.put(arena, try arena.dupe(u8, &oci.digestOf(b)), b);
        }
        return img;
    }
};

/// A registry in memory: anonymous tokens (every other request needs one), the tag `v1` (the
/// index), manifests and blobs by digest. `corrupt` changes a byte of the large blobs it sends
/// (layers).
const FakeRegistry = struct {
    img: *const TestImage,
    corrupt: bool = false,
    private: bool = false,
    /// A static registry (files on GitHub Pages) under /site/registry: no tokens.
    static: bool = false,
    requests: u32 = 0,

    const base = "http://reg.test/v2/test/app/";
    const static_base = "http://reg.test/site/registry/v2/test/app/";
    const challenge = "Bearer realm=\"http://reg.test/token\",service=\"reg.test\"";
    const token = "secret-token.123";

    const Response = struct { status: u16, content_type: ?[]const u8 = null, www_authenticate: ?[]const u8 = null, body: []const u8 = "" };

    fn get(f: *FakeRegistry, arena: std.mem.Allocator, url: []const u8, authorization: ?[]const u8) !Response {
        f.requests += 1;
        if (std.mem.startsWith(u8, url, "http://reg.test/token?")) {
            try testing.expectEqualStrings("http://reg.test/token?service=reg.test&scope=repository%3Atest%2Fapp%3Apull", url);
            if (f.private) return .{ .status = 401 };
            return .{ .status = 200, .body = "{\"token\":\"" ++ token ++ "\",\"expires_in\":300}" };
        }
        if (!f.static and !std.mem.eql(u8, authorization orelse "", "Bearer " ++ token)) return .{ .status = 401, .www_authenticate = challenge };
        const at = if (f.static) static_base else base;
        if (!std.mem.startsWith(u8, url, at)) return .{ .status = 404 };
        const rest = url[at.len..];
        if (std.mem.eql(u8, rest, "manifests/v1")) return .{ .status = 200, .content_type = oci.media.oci_index, .body = f.img.index };
        const digest = if (std.mem.startsWith(u8, rest, "manifests/")) rest["manifests/".len..] else if (std.mem.startsWith(u8, rest, "blobs/")) rest["blobs/".len..] else return .{ .status = 404 };
        const body = f.img.blobs.get(digest) orelse return .{ .status = 404 };
        if (f.corrupt and std.mem.startsWith(u8, rest, "blobs/") and body.len >= 2048) {
            const bad = try arena.dupe(u8, body);
            bad[bad.len / 2] ^= 1;
            return .{ .status = 200, .body = bad };
        }
        return .{ .status = 200, .content_type = if (std.mem.startsWith(u8, rest, "manifests/")) oci.media.oci_manifest else null, .body = body };
    }
};

/// The files of a pull in memory (OPFS files in the page), read in small pieces.
const MemFiles = struct {
    data: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// Bytes per read at most.
    const piece = 7000;

    fn files(m: *MemFiles) root.Files {
        return .{ .ctx = m, .read = read, .write = write };
    }

    fn deinit(m: *MemFiles) void {
        for (m.data.items) |*d| d.deinit(testing.allocator);
        m.data.deinit(testing.allocator);
    }

    fn get(m: *MemFiles, id: u32) *std.ArrayList(u8) {
        while (m.data.items.len <= id) m.data.append(testing.allocator, .empty) catch @panic("out of memory");
        return &m.data.items[id];
    }

    fn read(ctx: ?*anyopaque, id: u32, dst: []u8, at: u64) error{InputOutput}!usize {
        const m: *MemFiles = @ptrCast(@alignCast(ctx.?));
        const b = m.get(id).items;
        if (at >= b.len) return 0;
        const n: usize = @intCast(@min(dst.len, b.len - at, piece));
        @memcpy(dst[0..n], b[@intCast(at)..][0..n]);
        return n;
    }

    fn write(ctx: ?*anyopaque, id: u32, src: []const u8, at: u64) error{InputOutput}!void {
        const m: *MemFiles = @ptrCast(@alignCast(ctx.?));
        const b = m.get(id);
        const end: usize = @intCast(at + src.len);
        if (b.items.len < end) b.appendNTimes(testing.allocator, 0, end - b.items.len) catch return error.InputOutput;
        @memcpy(b.items[@intCast(at)..end], src);
    }
};

/// What a pull gives: the disk's chunks and the run, or the failure's message.
const Pulled = struct {
    disk: []const u8 = "",
    run: []const u8 = "",
    chunks: []const ?image.chunk.Hash = &.{},
    unique: u32 = 0,
    message: []const u8 = "",
};

/// A pull as web/oci-worker.js makes one (GETs with the token flow, then the layers, the
/// filesystem, the chunks).
fn pullImage(arena: std.mem.Allocator, f: *FakeRegistry, text: []const u8, max: u64) !Pulled {
    var files: MemFiles = .{};
    defer files.deinit();
    const p = try Pull.init(testing.allocator, text, max);
    defer p.deinit();
    if (p.failed()) return .{ .message = try arena.dupe(u8, p.message.items) };
    p.setFiles(files.files());
    return pullSteps(arena, f, p, &files) catch |err| switch (err) {
        error.Failed => .{ .message = try arena.dupe(u8, p.message.items) },
        else => err,
    };
}

fn pullSteps(arena: std.mem.Allocator, f: *FakeRegistry, p: *Pull, files: *MemFiles) !Pulled {
    var authorization: ?[]const u8 = null;
    const get = struct {
        /// `first`: a 404 tries the registry under a path prefix (`nextBase`), changing `url`,
        /// unless the registry wanted a token (it said what it has).
        fn f_(a: std.mem.Allocator, reg: *FakeRegistry, q: *Pull, auth: *?[]const u8, url: *[]const u8, first: bool) !FakeRegistry.Response {
            var tries: u32 = 0;
            while (true) {
                const r = try reg.get(a, url.*, auth.*);
                if (r.status == 200) return r;
                if (r.status == 401 and tries == 0) {
                    tries += 1;
                    const token_url = (try q.challenge(r.www_authenticate.?)).token_url;
                    const t = try reg.get(a, token_url, null);
                    auth.* = try a.dupe(u8, try q.token(t.status, t.body));
                    continue;
                }
                if (r.status == 404 and first and auth.* == null) if (try q.nextBase()) |next| {
                    url.* = next;
                    tries = 0;
                    continue;
                };
                try q.httpError(url.*, r.status);
                unreachable;
            }
        }
    }.f_;
    var url = try p.first(null);
    var depth: u32 = 0;
    const config_url = while (true) : (depth += 1) {
        const r = try get(arena, f, p, &authorization, &url, depth == 0);
        switch (try p.document(r.body, r.content_type)) {
            .manifest => |u| url = u,
            .config => |u| break u,
        }
    };
    var config_at = config_url;
    const c = try get(arena, f, p, &authorization, &config_at, false);
    try p.setConfig(c.body);
    var manifest: std.ArrayList(u8) = .empty;
    defer manifest.deinit(testing.allocator);
    try p.manifestJson(&manifest);
    const Layers = struct { digest: []const u8, total: u64, layers: []const struct { digest: []const u8, size: u64, url: []const u8 } };
    const m = try std.json.parseFromSliceLeaky(Layers, arena, manifest.items, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(p.manifest_digest.?, m.digest);
    for (m.layers, 0..) |l, i| {
        var layer_url = l.url;
        const r = try get(arena, f, p, &authorization, &layer_url, false);
        p.hashBegin();
        // In pieces, as a download comes.
        var at: usize = 0;
        while (at < r.body.len) : (at += 1000) p.hashUpdate(r.body[at..@min(at + 1000, r.body.len)]);
        try p.hashCheck(l.digest, l.size);
        const blob = try p.file(try std.fmt.allocPrint(arena, "blobs/{s}", .{l.digest[7..]}));
        try MemFiles.write(files, blob, r.body, 0);
        const tar_file = try p.file(try std.fmt.allocPrint(arena, "tars/{s}", .{p.config.?.rootfs.diff_ids[i][7..]}));
        const got = try p.layer(i, blob, tar_file);
        // A compressed layer's tar is in its file; an uncompressed one is its blob.
        try testing.expectEqual(got.in_tar, files.get(tar_file).items.len > 0);
        if (got.in_tar) try testing.expectEqual(got.size, files.get(tar_file).items.len);
    }
    const n = try p.finish();
    var unique: u32 = 0;
    var pack: std.ArrayList(u8) = .empty;
    defer pack.deinit(testing.allocator);
    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    for (0..n) |i| switch (try p.renderChunk(i)) {
        .zero => {},
        .data => |d| if (d.new) {
            unique += 1;
            // The pack's bytes: the chunk, compressed (deflate-raw), at its offset.
            try testing.expectEqual(pack.items.len, p.offsets.items[d.slot]);
            try pack.appendSlice(testing.allocator, p.packed_bytes[0..p.packed_len]);
            var in: Io.Reader = .fixed(p.packed_bytes[0..p.packed_len]);
            var decompress: std.compress.flate.Decompress = .init(&in, .raw, window);
            var back: [root.chunk_size]u8 = undefined;
            try decompress.reader.readSliceAll(&back);
            try testing.expectEqualSlices(u8, p.buffer, &back);
        },
    };
    try testing.expectEqual(pack.items.len, p.offsets.items[p.offsets.items.len - 1]);
    var disk: std.ArrayList(u8) = .empty;
    defer disk.deinit(testing.allocator);
    try p.diskJson(&disk);
    var run: std.ArrayList(u8) = .empty;
    defer run.deinit(testing.allocator);
    try p.runJson(&run);
    return .{
        .disk = try arena.dupe(u8, disk.items),
        .run = try arena.dupe(u8, run.items),
        .chunks = try arena.dupe(?image.chunk.Hash, p.chunks),
        .unique = unique,
    };
}

test "a pull: token flow, index, layers, the disk the host tools make" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const img = try TestImage.build(arena, true);
    var reg: FakeRegistry = .{ .img = &img };
    const got = try pullImage(arena, &reg, "http://reg.test/test/app:v1", root.default_max);
    if (got.message.len > 0) {
        std.debug.print("{s}\n", .{got.message});
        return error.TestUnexpectedResult;
    }
    // index (401, token, again), manifest, config, three layers.
    try testing.expectEqual(8, reg.requests);

    // The disk's JSON: vm.json's disk, the pack compressed, with the slots and their offsets.
    const Disk = struct { size: u64, chunk_size: u32, compression: []const u8, chunks: []const ?[]const u8, slots: []const ?u32, offsets: []const u64 };
    const disk = try std.json.parseFromSliceLeaky(Disk, arena, got.disk, .{});
    try testing.expectEqualStrings("deflate-raw", disk.compression);
    try testing.expectEqual(disk.size, disk.chunks.len * disk.chunk_size);
    try testing.expectEqual(disk.chunks.len, disk.slots.len);
    var max_slot: u32 = 0;
    for (disk.chunks, disk.slots) |c, s| {
        try testing.expectEqual(c == null, s == null);
        if (s) |v| max_slot = @max(max_slot, v);
    }
    try testing.expectEqual(got.unique, max_slot + 1);
    try testing.expectEqual(got.unique + 1, disk.offsets.len);

    // The same image through the host's code (an OCI layout, files, the cache): the same chunks.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.createDirPath(io, "layout/blobs/sha256");
    for (img.blobs.keys(), img.blobs.values()) |d, b| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "layout/blobs/sha256/{s}", .{d[7..]}), .data = b });
    try tmp.dir.writeFile(io, .{ .sub_path = "layout/index.json", .data = try std.fmt.allocPrint(arena,
        \\{{"schemaVersion":2,"manifests":[{{"mediaType":"{s}","digest":"{s}","size":{d}}}]}}
    , .{ oci.media.oci_manifest, &oci.digestOf(img.manifest), img.manifest.len }) });
    const resolved = try oci.fromLayout(arena, io, .openDir(try std.fmt.allocPrint(arena, "{s}/layout", .{dir})), null, .{});
    var t = try image.tree.Tree.init(arena);
    var merge: oci.Merge = .init(gpa, &t);
    defer merge.deinit();
    for (resolved.layers) |l| try merge.addLayer(io, (try oci.unpackLayer(arena, io, l, try std.fmt.allocPrint(arena, "{s}/cache", .{dir}), 1 << 30)).blob);
    const run = try oci.finishTree(arena, io, &t, resolved.config, .{});
    var fs = try image.ext4.planRoot(gpa, io, &t, .{});
    defer fs.deinit();
    try testing.expectEqual(disk.size, fs.size());
    const buffer = try gpa.alloc(u8, root.chunk_size);
    defer gpa.free(buffer);
    for (got.chunks, 0..) |c, i| {
        try fs.render(io, @as(u64, i) * root.chunk_size, buffer);
        if (std.mem.allEqual(u8, buffer, 0)) {
            try testing.expectEqual(null, c);
        } else {
            try testing.expectEqualStrings(&image.chunk.hashOf(buffer), &c.?);
        }
    }
    // The layers stacked: whiteouts, the opaque directory, the zstd layer, the working directory.
    try testing.expectEqual(null, t.lookup("data/gone"));
    try testing.expect(t.lookup("data/keep") != null);
    try testing.expectEqual(null, t.lookup("etc/motd"));
    try testing.expectEqual(1, t.lookup("opq").?.children.items.len);
    try testing.expect(t.lookup("opq/b") != null);
    try testing.expect(t.lookup("z.txt") != null);
    try testing.expect(t.lookup("work") != null);

    // What it runs: the same as the host's, and with the page's options.
    const kept = try std.json.parseFromSliceLeaky(oci.Run, arena, got.run, .{});
    try testing.expectEqualDeep(run, kept);
    try testing.expectEqual(1000, kept.uid);
    try testing.expectEqualSlices(u32, &.{10}, kept.groups);
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(gpa);
    const cpio = try root.container(gpa, got.run, .{}, &message);
    defer gpa.free(cpio);
    for ([_][]const u8{ "container/entrypoint", "/bin/hello\x00", "container/cmd", "world\x00", "GREETING=hi\x00", "HOME=/home/app\x00", "/work", "1000 1000 10\n", "wasm-vm", "TRAILER!!!" }) |want| {
        if (std.mem.indexOf(u8, cpio, want) == null) {
            std.debug.print("not in the cpio: {s}\n", .{want});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(std.mem.startsWith(u8, cpio, "070701"));
    const cmd = try root.container(gpa, got.run, .{ .cmd = "echo $GREETING" }, &message);
    defer gpa.free(cmd);
    try testing.expect(std.mem.indexOf(u8, cmd, "/bin/hello\x00") != null);
    try testing.expect(std.mem.indexOf(u8, cmd, "/bin/sh\x00-c\x00echo $GREETING\x00") != null);
    const shell = try root.container(gpa, got.run, .{ .shell = true }, &message);
    defer gpa.free(shell);
    try testing.expect(std.mem.indexOf(u8, shell, "/bin/sh\x00") != null);
    try testing.expect(std.mem.indexOf(u8, shell, "world\x00") == null);
    try testing.expectError(error.Failed, root.container(gpa, got.run, .{ .entrypoint = "[1]" }, &message));
    try testing.expectError(error.Failed, root.container(gpa, "{\"entrypoint\":[],\"cmd\":[],\"env\":[],\"cwd\":\"/\",\"uid\":0,\"gid\":0,\"groups\":[]}", .{}, &message));
    try testing.expect(std.mem.indexOf(u8, message.items, "no Entrypoint or Cmd") != null);
}

test "a pull: a static registry under a path (GitHub Pages)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const img = try TestImage.build(arena, true);
    var reg: FakeRegistry = .{ .img = &img };
    const want = try pullImage(arena, &reg, "http://reg.test/test/app:v1", root.default_max);
    reg = .{ .img = &img, .static = true };
    const got = try pullImage(arena, &reg, "http://reg.test/site/registry/test/app:v1", root.default_max);
    if (got.message.len > 0) {
        std.debug.print("{s}\n", .{got.message});
        return error.TestUnexpectedResult;
    }
    // The tag at /v2/site/registry/test/app/, /site/v2/registry/test/app/ (404s), then
    // /site/registry/v2/test/app/; the manifest, the config, three layers.
    try testing.expectEqual(8, reg.requests);
    try testing.expectEqualStrings(want.disk, got.disk);
    // Not there at all: the 404 of the first try is what it says.
    reg = .{ .img = &img, .static = true };
    const missing = try pullImage(arena, &reg, "http://reg.test/site/registry/test/nothing:v1", root.default_max);
    try testing.expect(std.mem.indexOf(u8, missing.message, "http://reg.test/site/registry/test/nothing:v1: not found (HTTP 404") != null);
    try testing.expectEqual(4, reg.requests);
}

test "a pull: failures say why" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expectMessage = struct {
        fn f(got: Pulled, want: []const u8) !void {
            if (std.mem.indexOf(u8, got.message, want) == null) {
                std.debug.print("message: \"{s}\", wanted \"{s}\"\n", .{ got.message, want });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    const img = try TestImage.build(arena, true);

    // A blob that isn't what its digest says.
    var reg: FakeRegistry = .{ .img = &img, .corrupt = true };
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/test/app:v1", root.default_max), "digest mismatch: the blob sha256:");
    // No arm64 image.
    const other = try TestImage.build(arena, false);
    reg = .{ .img = &other };
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/test/app:v1", root.default_max), "has no linux/arm64 image (the machine is arm64); it has: linux/amd64, linux/arm/v7");
    // No anonymous token.
    reg = .{ .img = &img, .private = true };
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/test/app:v1", root.default_max), "authentication required");
    // Too large: compressed, before any layer is fetched, and unpacked.
    reg = .{ .img = &img };
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/test/app:v1", 1000), "too large to build in the page");
    try testing.expectEqual(4, reg.requests);
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/test/app:v1", 300 << 10), "its layers unpack to more than 0 MiB");
    // A manifest fetched by digest that isn't.
    reg = .{ .img = &img };
    const wrong = "http://reg.test/test/app@sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    try expectMessage(try pullImage(arena, &reg, wrong, root.default_max), "not found (HTTP 404");
    // Not a reference.
    try expectMessage(try pullImage(arena, &reg, "http://reg.test/Test", root.default_max), "not an image reference");

    // The challenges the page can't answer.
    const p = try Pull.init(gpa, "ghcr.io/o/n", root.default_max);
    defer p.deinit();
    try testing.expectError(error.Failed, p.challenge("Basic realm=\"x\""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "user name and password") != null);
    try testing.expectError(error.Failed, p.challenge("Bearer realm=\"http://ghcr.io/token\""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "isn't https") != null);
    try testing.expectEqualStrings("https://ghcr.io/token?service=ghcr.io&scope=repository%3Ao%2Fn%3Apull", (try p.challenge("Bearer realm=\"https://ghcr.io/token\",service=\"ghcr.io\"")).token_url);
    try testing.expectEqualStrings("Bearer abc", try p.token(200, "{\"access_token\":\"abc\"}"));
    try testing.expectError(error.Failed, p.token(200, "{\"token\":\"a b\"}"));
    try testing.expectError(error.Failed, p.token(200, "<html>"));
    try testing.expectError(error.Failed, p.token(403, ""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "authentication required") != null);
    // A schema 1 manifest.
    try testing.expectError(error.Failed, p.document("{\"schemaVersion\":1,\"fsLayers\":[]}", null));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "schema 1") != null);
    // Layers whose sizes together don't fit 64 bits are too large, not small again.
    const hex = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    const huge = "{\"digest\":\"sha256:" ++ hex ++ "\",\"size\":18446744073709551615}";
    try testing.expectError(error.Failed, p.document("{\"schemaVersion\":2,\"config\":{\"digest\":\"sha256:" ++ hex ++ "\",\"size\":2}," ++
        "\"layers\":[" ++ huge ++ "," ++ huge ++ "]}", oci.media.oci_manifest));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "too large to build in the page") != null);
}

test "credentials: where they may go, what the challenges and failures say" {
    const gpa = testing.allocator;
    try testing.expect(root.secure("https", "ghcr.io"));
    try testing.expect(root.secure("http", "127.0.0.1:5000"));
    try testing.expect(root.secure("http", "localhost"));
    try testing.expect(root.secure("http", "[::1]:5000"));
    try testing.expect(!root.secure("http", "reg.test"));
    try testing.expect(!root.secure("http", "10.0.0.1:5000"));
    try testing.expect(!root.secure("http", "127.example.com"));

    // Credentials for a registry without TLS that isn't this machine: refused before any request.
    var p = try Pull.init(gpa, "http://reg.test/test/app:v1", root.default_max);
    p.credentials = true;
    try testing.expectError(error.Failed, p.first(null));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "&auth= isn't sent to a registry without TLS") != null);
    p.deinit();

    // A Basic challenge: the credentials go to the registry itself (without them, a failure that
    // says how to give them).
    p = try Pull.init(gpa, "ghcr.io/o/n", root.default_max);
    defer p.deinit();
    try testing.expectError(error.Failed, p.challenge("Basic realm=\"r\""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "authentication required: the registry wants a user name and password") != null);
    try testing.expect(std.mem.indexOf(u8, p.message.items, "&auth=<user>:<token>") != null);
    p.credentials = true;
    try testing.expectEqual(.basic, try p.challenge("Basic realm=\"r\""));
    // A token endpoint over http (but on this machine) is fine for an http registry there.
    var local = try Pull.init(gpa, "http://127.0.0.1:5000/test/app", root.default_max);
    defer local.deinit();
    local.credentials = true;
    _ = try local.first(null);
    try testing.expectEqualStrings("http://127.0.0.1:5000/token?scope=repository%3Atest%2Fapp%3Apull", (try local.challenge("Bearer realm=\"http://127.0.0.1:5000/token\"")).token_url);
    try testing.expectError(error.Failed, local.challenge("Bearer realm=\"http://auth.example.com/token\""));
    try testing.expect(std.mem.indexOf(u8, local.message.items, "isn't sent to a token endpoint without TLS (http://auth.example.com)") != null);
    // Refused credentials.
    try testing.expectError(error.Failed, p.token(401, ""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "authentication required: the registry's token endpoint refused the credentials") != null);
    try testing.expectError(error.Failed, p.httpError("the tag", 401));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "authentication required (HTTP 401 for the tag): the registry refused the credentials") != null);
    p.credentials = false;
    try testing.expectError(error.Failed, p.token(401, ""));
    try testing.expect(std.mem.indexOf(u8, p.message.items, "authentication required: the registry gives no anonymous token") != null);
}
