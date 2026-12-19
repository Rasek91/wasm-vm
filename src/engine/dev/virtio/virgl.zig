//! virtio-gpu's 3D side (VIRTIO_GPU_F_VIRGL), the device's half: what Linux's virtio_gpu driver
//! and Mesa's virgl driver need to see a 3D-capable GPU, with the rendering done by the page.
//!
//! The device answers what it can by itself: the capsets (GET_CAPSET_INFO, GET_CAPSET: what the
//! renderer can do, `caps`), and it keeps the contexts and the 3D resources (their ids and sizes)
//! to check commands against. Everything that renders goes to the page in order, through a ring in
//! the shared memory (`Ring`): contexts made and destroyed, resources made, their backings (the
//! guest RAM ranges, checked to be inside RAM), transfers to and from them, the command streams
//! (SUBMIT_3D, copied into the ring) and which resource the scanout shows. The page's renderer
//! (web/virgl.js, in the display's worker) takes the entries in order, renders with WebGL 2 and
//! says how far it got (`Ring.done`); a transfer from the host writes the guest's backing then.
//!
//! A command with a fence (VIRTIO_GPU_FLAG_FENCE) is answered only once the renderer has carried
//! out everything up to it: Linux signals every fence up to the one in a reply, so all fenced
//! commands are held, in order (`held`), and handed back by `poll`. Commands without a fence are
//! answered at once. When the ring has no room, the device leaves the rest of the queue where it
//! is until `poll` sees the renderer took enough.
//!
//! The command streams are the guest's and not trusted: the renderer checks every handle, length
//! and offset in them. This side checks what it hands over: contexts and resources exist, sizes and
//! counts are capped (`max_contexts`, `max_resources`, `max_bytes`, `max_submit`), backings lie in
//! guest RAM.
//!
//! Two kinds of contexts, by the capset a context is made for (VIRTIO_GPU_F_CONTEXT_INIT): virgl
//! (OpenGL, web/virgl.js) and venus (Vulkan, gpu=venus: web/venus.js renders it with WebGPU). The
//! page picks which the device offers (`Kinds`). Venus needs blob resources
//! (VIRTIO_GPU_F_RESOURCE_BLOB): memory the renderer keeps (RESOURCE_CREATE_BLOB of HOST3D blobs)
//! that the guest maps (RESOURCE_MAP_BLOB) into the device's host-visible region, a window of
//! guest-physical memory right after the RAM (virtio's shared memory region 1). The window is in
//! the page's memory right after the RAM too (vm/machine.zig `Bus.window`): the guest reads and
//! writes it like RAM, and the renderer keeps a mapped blob's bytes there while it's mapped (it
//! copies them in when it maps it, which the reply waits for, and out when it's unmapped). Venus
//! sends its commands through rings in such blobs, which the renderer reads by itself, and through
//! SUBMIT_3D; a fence on one of a context's rings (VIRTIO_GPU_FLAG_INFO_RING_IDX) is signalled
//! once that ring's GPU work up to it is done.

const std = @import("std");
const smp = @import("../../cpu/smp.zig");

/// 3D commands (struct virtio_gpu_ctrl_hdr's type).
pub const Cmd = struct {
    pub const get_capset_info = 0x0108;
    pub const get_capset = 0x0109;
    pub const ctx_create = 0x0200;
    pub const ctx_destroy = 0x0201;
    pub const ctx_attach_resource = 0x0202;
    pub const ctx_detach_resource = 0x0203;
    pub const resource_create_3d = 0x0204;
    pub const transfer_to_host_3d = 0x0205;
    pub const transfer_from_host_3d = 0x0206;
    pub const submit_3d = 0x0207;
    pub const resource_create_blob = 0x010c;
    pub const resource_map_blob = 0x0208;
    pub const resource_unmap_blob = 0x0209;
};

pub const Resp = struct {
    pub const ok_capset_info = 0x1102;
    pub const ok_capset = 0x1103;
    pub const ok_map_info = 0x1106;
    pub const err_invalid_context_id = 0x1204;
};

/// VIRTIO_GPU_F_VIRGL (also needed for venus: Linux has no 3D at all without it),
/// VIRTIO_GPU_F_RESOURCE_BLOB and VIRTIO_GPU_F_CONTEXT_INIT.
pub const f_virgl: u64 = 1 << 0;
pub const f_resource_blob: u64 = 1 << 3;
pub const f_context_init: u64 = 1 << 4;

/// VIRTIO_GPU_FLAG_INFO_RING_IDX: the fence is on the context's ring `ring_idx`.
pub const flag_info_ring_idx = 2;
/// Rings a context may have (Linux's limit).
pub const max_rings = 64;

/// The shared memory region with the host-visible window (VIRTIO_GPU_SHM_ID_HOST_VISIBLE).
pub const shm_host_visible = 1;
/// VIRTIO_GPU_BLOB_MEM_HOST3D, VIRTIO_GPU_BLOB_FLAG_USE_MAPPABLE.
pub const blob_mem_host3d = 2;
pub const blob_flag_mappable = 1;
/// VIRTIO_GPU_MAP_CACHE_CACHED: the guest maps blobs as normal memory.
pub const map_cache_cached = 1;
/// A blob's size, and where it's mapped, in pages (the guest's mapping granule).
pub const blob_page = 4096;

/// Which contexts the device offers.
pub const Kinds = struct {
    /// virgl (OpenGL): capsets VIRGL and VIRGL2.
    gl: bool = true,
    /// venus (Vulkan): capset VENUS, blob resources and the host-visible window.
    venus: bool = false,
};

pub const max_contexts = 64;
pub const max_resources = 8192;
/// What the resources may take in all, estimated from their sizes (`estimate`): the renderer has
/// a cap of its own, from the bytes its textures and buffers really take.
pub const max_bytes: u64 = 2 << 30;
/// A command stream's size at most (Mesa's are at most 66560 words).
pub const max_submit = 1 << 20;
/// The ring's data, in bytes.
pub const ring_bytes = 8 << 20;
/// Room an entry may need at most: a command stream, or a backing of `gpu.max_entries` entries.
const max_entry_words = max_submit / 4 + 16;

/// The ring's operations (an entry's second word). An entry is its length in words (with this
/// header), the operation and its sequence number, then the operation's words.
pub const Op = enum(u32) {
    /// Fills the ring's end: the next entry is at its start.
    pad = 0,
    /// The device was reset: every context and resource is gone.
    reset = 1,
    /// ctx, capset (`capset_virgl2` or `capset_venus`).
    ctx_create = 2,
    ctx_destroy = 3,
    /// ctx, resource.
    ctx_attach = 4,
    ctx_detach = 5,
    /// resource, target, format, bind, width, height, depth, array_size, last_level, nr_samples,
    /// flags.
    resource_create = 6,
    /// resource.
    resource_unref = 7,
    /// resource, n, then n entries (RAM offset low, high, length).
    attach_backing = 8,
    detach_backing = 9,
    /// ctx, resource, level, stride, layer_stride, x, y, z, w, h, d, offset low, offset high.
    transfer_to_host = 10,
    transfer_from_host = 11,
    /// ctx, bytes, then the command stream's words.
    submit = 12,
    /// resource (0: the scanout shows a 2D resource, or nothing), x, y, w, h.
    scanout = 13,
    /// resource, x, y, w, h: the scanout's resource is ready to be shown.
    flush = 14,
    /// ctx, resource, blob_mem, blob_flags, blob_id low, high, size low, high (a venus context's
    /// HOST3D blob: blob_id 0 new memory, else the id of the context's VkDeviceMemory).
    resource_create_blob = 15,
    /// resource, offset low, high: the blob is mapped at that offset of the window.
    map_blob = 16,
    /// resource: no longer mapped.
    unmap_blob = 17,
    /// ctx, bytes, ring (0: done once carried out; r + 1: a fence on ring r, done once the GPU
    /// work on that ring is), then the command stream's words (a venus context's SUBMIT_3D).
    venus_submit = 18,
};

/// The ring in the shared memory, as web/virgl.js reads it (by these offsets). Positions count
/// bytes of `data` written and taken, modulo 2^32; entries never wrap (`Op.pad`).
pub const Ring = extern struct {
    /// Bytes written (the device; the renderer waits on it).
    write: u32 = 0,
    /// Bytes taken (the renderer).
    read: u32 = 0,
    /// The sequence number of the last entry the renderer carried out.
    done: u32 = 0,
    /// The sequence number of the last entry written.
    seq: u32 = 0,
    capacity: u32 = ring_bytes,
    /// Set by the renderer: 1 running, 2 lost (its WebGL context is gone; it still takes entries).
    state: u32 = 0,
    /// The device's resources and contexts (for the page's counters).
    resources: u32 = 0,
    contexts: u32 = 0,
    _pad: [8]u32 = @splat(0),
    data: [ring_bytes]u8 align(16) = undefined,
};

comptime {
    std.debug.assert(@offsetOf(Ring, "data") == 64);
}

/// A 3D resource as the device knows it.
pub const Resource = struct {
    /// 0: a free slot.
    id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    bytes: u64 = 0,
    has_backing: bool = false,
    /// A blob (venus): mappable, and mapped at `offset` of the window.
    blob: bool = false,
    mappable: bool = false,
    mapped: bool = false,
    offset: u64 = 0,
};

/// A command whose reply waits for the renderer (`seq`): the chain's head and the reply's length.
const Held = struct {
    head: u16,
    len: u32,
    seq: u32,
};

pub const Stats = struct {
    submits: u64 = 0,
    submit_bytes: u64 = 0,
    transfers: u64 = 0,
    held: u64 = 0,
    stalls: u64 = 0,
};

pub const Virgl = struct {
    ring: *Ring,
    kinds: Kinds = .{},
    /// The host-visible window (venus): its guest-physical address and size (0: none).
    window_base: u64 = 0,
    window_len: u64 = 0,
    contexts: [max_contexts]u32 = @splat(0),
    /// Each context's capset.
    context_capsets: [max_contexts]u8 = @splat(0),
    resources: [max_resources]Resource = @splat(.{}),
    bytes: u64 = 0,
    held: [256]Held = undefined,
    held_first: u32 = 0,
    held_n: u32 = 0,
    /// The queue has commands the ring had no room for.
    stalled: bool = false,
    stats: Stats = .{},

    /// Field by field: `.{}` of the whole would put a copy of these megabytes in the engine's data.
    pub fn init(v: *Virgl, ring: *Ring, kinds: Kinds, window_base: u64, window_len: u64) void {
        v.ring = ring;
        v.kinds = kinds;
        v.window_base = window_base;
        v.window_len = window_len;
        @memset(&v.contexts, 0);
        @memset(&v.context_capsets, 0);
        @memset(&v.resources, .{});
        v.bytes = 0;
        v.held_first = 0;
        v.held_n = 0;
        v.stalled = false;
        v.stats = .{};
        const header: *[@offsetOf(Ring, "data")]u8 = @ptrCast(ring);
        @memset(header, 0);
        ring.capacity = ring_bytes;
    }

    /// The device was reset: nothing is held, and the renderer drops everything.
    pub fn reset(v: *Virgl) void {
        @memset(&v.contexts, 0);
        @memset(&v.context_capsets, 0);
        @memset(&v.resources, .{});
        v.bytes = 0;
        v.held_first = 0;
        v.held_n = 0;
        v.stalled = false;
        if (v.reserve(0)) |_| v.commit(.reset, 0);
        v.counts();
    }

    fn counts(v: *Virgl) void {
        var n: u32 = 0;
        for (v.resources) |r| n += @intFromBool(r.id != 0);
        v.ring.resources = n;
        n = 0;
        for (v.contexts) |c| n += @intFromBool(c != 0);
        v.ring.contexts = n;
    }

    // The ring.

    fn room(v: *const Virgl) u32 {
        const used = v.ring.write -% @atomicLoad(u32, &v.ring.read, .acquire);
        return v.ring.capacity -| used;
    }

    /// Whether an entry of any size fits (the queue goes on only then).
    pub fn hasRoom(v: *const Virgl) bool {
        return v.room() >= 2 * (max_entry_words + 3) * 4;
    }

    /// The payload of the next entry (`words` long), not yet visible to the renderer: `commit`
    /// makes it so. Null if it doesn't fit.
    pub fn reserve(v: *Virgl, words: u32) ?[]u32 {
        const r = v.ring;
        const len = (words + 3) * 4;
        const at = r.write % r.capacity;
        // Entries don't wrap: the rest of the ring is padding.
        const tail = r.capacity - at;
        const need = if (len > tail) len + tail else len;
        if (need > v.room()) return null;
        const start = if (len > tail) 0 else at;
        const all: []u32 = @alignCast(std.mem.bytesAsSlice(u32, r.data[start..][0..len]));
        return all[3..];
    }

    /// Writes the header of the entry `reserve` gave (`words` of payload) and hands it to the
    /// renderer; returns its sequence number.
    pub fn commit(v: *Virgl, op: Op, words: u32) void {
        const r = v.ring;
        const len = (words + 3) * 4;
        var at = r.write % r.capacity;
        var write = r.write;
        if (len > r.capacity - at) {
            const pad: []u32 = @alignCast(std.mem.bytesAsSlice(u32, r.data[at..][0..8]));
            pad[0] = (r.capacity - at) / 4;
            pad[1] = @intFromEnum(Op.pad);
            write +%= r.capacity - at;
            at = 0;
        }
        const hdr: []u32 = @alignCast(std.mem.bytesAsSlice(u32, r.data[at..][0..12]));
        r.seq +%= 1;
        hdr[0] = len / 4;
        hdr[1] = @intFromEnum(op);
        hdr[2] = r.seq;
        @atomicStore(u32, &r.write, write +% len, .release);
        smp.notify(&r.write);
    }

    /// The sequence number of the last entry written.
    pub fn lastSeq(v: *const Virgl) u32 {
        return v.ring.seq;
    }

    /// Holds a fenced command's reply until the renderer is done with everything written so far.
    pub fn heldFull(v: *const Virgl) bool {
        return v.held_n == v.held.len;
    }

    pub fn hold(v: *Virgl, head: u16, len: u32) void {
        std.debug.assert(v.held_n < v.held.len);
        v.held[(v.held_first + v.held_n) % @as(u32, v.held.len)] = .{ .head = head, .len = len, .seq = v.ring.seq };
        v.held_n += 1;
        v.stats.held += 1;
    }

    /// The next held command the renderer is done with, if any.
    pub fn takeDone(v: *Virgl) ?Held {
        if (v.held_n == 0) return null;
        const h = v.held[v.held_first];
        const done = @atomicLoad(u32, &v.ring.done, .acquire);
        // Sequence numbers wrap: h.seq is at or before done.
        if (@as(i32, @bitCast(done -% h.seq)) < 0) return null;
        v.held_first = (v.held_first + 1) % @as(u32, v.held.len);
        v.held_n -= 1;
        return h;
    }

    // Contexts and resources.

    pub fn hasContext(v: *const Virgl, id: u32) bool {
        if (id == 0) return false;
        return std.mem.indexOfScalar(u32, &v.contexts, id) != null;
    }

    /// The capset of context `id` (it exists).
    pub fn capsetOf(v: *const Virgl, id: u32) u32 {
        const slot = std.mem.indexOfScalar(u32, &v.contexts, id) orelse return 0;
        return v.context_capsets[slot];
    }

    /// False if it exists or there are as many as there may be.
    pub fn addContext(v: *Virgl, id: u32, capset_id: u32) bool {
        if (id == 0 or v.hasContext(id)) return false;
        const slot = std.mem.indexOfScalar(u32, &v.contexts, 0) orelse return false;
        v.contexts[slot] = id;
        v.context_capsets[slot] = @intCast(capset_id);
        v.counts();
        return true;
    }

    /// The capsets the device offers, in GET_CAPSET_INFO's order.
    pub fn capsets(v: *const Virgl, out: *[3]u32) []const u32 {
        var n: usize = 0;
        if (v.kinds.gl) {
            out[0..2].* = .{ capset_virgl, capset_virgl2 };
            n = 2;
        }
        if (v.kinds.venus) {
            out[n] = capset_venus;
            n += 1;
        }
        return out[0..n];
    }

    /// Whether the device offers capset `id` for contexts.
    pub fn offers(v: *const Virgl, id: u32) bool {
        return switch (id) {
            capset_virgl, capset_virgl2 => v.kinds.gl,
            capset_venus => v.kinds.venus,
            else => false,
        };
    }

    /// Whether `[offset, offset + len)` of the window is free of mapped blobs.
    pub fn windowFree(v: *const Virgl, offset: u64, len: u64) bool {
        for (v.resources) |r| {
            if (r.id == 0 or !r.mapped) continue;
            if (offset < r.offset + r.bytes and r.offset < offset + len) return false;
        }
        return true;
    }

    pub fn removeContext(v: *Virgl, id: u32) bool {
        if (id == 0) return false;
        const slot = std.mem.indexOfScalar(u32, &v.contexts, id) orelse return false;
        v.contexts[slot] = 0;
        v.counts();
        return true;
    }

    pub fn find(v: *Virgl, id: u32) ?*Resource {
        if (id == 0) return null;
        for (&v.resources) |*r| if (r.id == id) return r;
        return null;
    }

    /// A new resource of about `bytes`; null if there's no slot or the bytes are over the cap.
    pub fn addResource(v: *Virgl, id: u32, width: u32, height: u32, bytes: u64) ?*Resource {
        if (bytes > max_bytes - v.bytes) return null;
        for (&v.resources) |*r| {
            if (r.id != 0) continue;
            r.* = .{ .id = id, .width = width, .height = height, .bytes = bytes };
            v.bytes += bytes;
            v.counts();
            return r;
        }
        return null;
    }

    pub fn removeResource(v: *Virgl, r: *Resource) void {
        v.bytes -= r.bytes;
        r.* = .{};
        v.counts();
    }
};

/// The pipe texture targets (enum pipe_texture_target).
pub const Target = struct {
    pub const buffer = 0;
    pub const cube = 4;
    pub const cube_array = 8;
    pub const max = 8;
};

/// A resource's bytes, roughly (16 bytes a texel, the most a format has; all levels), or null if
/// its size is out of range.
pub fn estimate(target: u32, width: u32, height: u32, depth: u32, array_size: u32, last_level: u32, nr_samples: u32) ?u64 {
    if (target > Target.max or width == 0 or height == 0 or depth == 0 or array_size == 0) return null;
    if (nr_samples > 1 or last_level > 15) return null;
    if (target == Target.buffer) {
        if (height != 1 or depth != 1 or array_size != 1 or last_level != 0) return null;
        return width;
    }
    if (width > 16384 or height > 16384 or depth > 2048 or array_size > 2048) return null;
    if (target == Target.cube and array_size != 6) return null;
    var total: u64 = 0;
    for (0..last_level + 1) |l| {
        const w = @max(1, width >> @intCast(l));
        const h = @max(1, height >> @intCast(l));
        const d = @max(1, depth >> @intCast(l));
        total += @as(u64, w) * h * d * array_size * 16;
    }
    return total;
}

// The capsets: what the renderer does (web/virgl.js), as Mesa's virgl driver reads it (struct
// virgl_caps_v2 of src/virtio/virtio-gpu/virgl_hw.h). OpenGL ES 3.0 level: GLSL 1.40 with native
// integers, 12 uniform buffers a stage besides the constants, 4 render targets, 4 transform feedback
// buffers, instancing, primitive restart; 2D, 3D, cube and array textures in the 8-bit, sRGB, 10-bit,
// half and full float, packed float and integer formats WebGL 2 has, and the depth formats; no
// multisampling (Mesa fakes it), no texture buffers, no geometry or tessellation shaders.

/// Capset ids.
pub const capset_virgl = 1;
pub const capset_virgl2 = 2;
pub const capset_venus = 4;

const FormatMask = extern struct {
    bitmask: [16]u32 = @splat(0),

    fn of(comptime formats: []const u32) FormatMask {
        var m: FormatMask = .{};
        for (formats) |f| m.bitmask[f / 32] |= @as(u32, 1) << @intCast(f % 32);
        return m;
    }
};

pub const CapsV1 = extern struct {
    max_version: u32,
    sampler: FormatMask,
    render: FormatMask,
    depthstencil: FormatMask,
    vertexbuffer: FormatMask,
    bset: u32,
    glsl_level: u32,
    max_texture_array_layers: u32,
    max_streamout_buffers: u32,
    max_dual_source_render_targets: u32,
    max_render_targets: u32,
    max_samples: u32,
    prim_mask: u32,
    max_tbo_size: u32,
    max_uniform_blocks: u32,
    max_viewports: u32,
    max_texture_gather_components: u32,
};

pub const CapsV2 = extern struct {
    v1: CapsV1,
    min_aliased_point_size: f32,
    max_aliased_point_size: f32,
    min_smooth_point_size: f32,
    max_smooth_point_size: f32,
    min_aliased_line_width: f32,
    max_aliased_line_width: f32,
    min_smooth_line_width: f32,
    max_smooth_line_width: f32,
    max_texture_lod_bias: f32,
    max_geom_output_vertices: u32,
    max_geom_total_output_components: u32,
    max_vertex_outputs: u32,
    max_vertex_attribs: u32,
    max_shader_patch_varyings: u32,
    min_texel_offset: i32,
    max_texel_offset: i32,
    min_texture_gather_offset: i32,
    max_texture_gather_offset: i32,
    texture_buffer_offset_alignment: u32,
    uniform_buffer_offset_alignment: u32,
    shader_buffer_offset_alignment: u32,
    capability_bits: u32,
    sample_locations: [8]u32,
    max_vertex_attrib_stride: u32,
    max_shader_buffer_frag_compute: u32,
    max_shader_buffer_other_stages: u32,
    max_shader_image_frag_compute: u32,
    max_shader_image_other_stages: u32,
    max_image_samples: u32,
    max_compute_work_group_invocations: u32,
    max_compute_shared_memory_size: u32,
    max_compute_grid_size: [3]u32,
    max_compute_block_size: [3]u32,
    max_texture_2d_size: u32,
    max_texture_3d_size: u32,
    max_texture_cube_size: u32,
    max_combined_shader_buffers: u32,
    max_atomic_counters: [6]u32,
    max_atomic_counter_buffers: [6]u32,
    max_combined_atomic_counters: u32,
    max_combined_atomic_counter_buffers: u32,
    host_feature_check_version: u32,
    supported_readback_formats: FormatMask,
    scanout: FormatMask,
    capability_bits_v2: u32,
    max_video_memory: u32,
    renderer: [64]u8,
    max_anisotropy: f32,
    max_texture_samplers: u32,
    supported_multisample_formats: FormatMask,
    max_const_buffer_size: [6]u32,
    num_video_caps: u32,
    video_caps: [32][4]u32,
    max_uniform_block_size: u32,
    max_tcs_outputs: u32,
    max_tes_outputs: u32,
    max_shader_storage_blocks: [6]u32,
};

/// The formats (enum virgl_formats) the renderer has, by what they're for.
pub const Formats = struct {
    pub const b8g8r8a8_unorm = 1;
    pub const b8g8r8x8_unorm = 2;
    pub const b5g6r5_unorm = 7;
    pub const r10g10b10a2_unorm = 8;
    pub const z16_unorm = 16;
    pub const z32_float = 18;
    pub const z24_unorm_s8_uint = 19;
    pub const z24x8_unorm = 21;
    pub const r32_float = 28;
    pub const r32g32_float = 29;
    pub const r32g32b32a32_float = 31;
    pub const r8_unorm = 64;
    pub const r8g8_unorm = 65;
    pub const r8g8b8a8_unorm = 67;
    pub const r8_snorm = 74;
    pub const r8g8_snorm = 75;
    pub const r8g8b8a8_snorm = 77;
    pub const r16_float = 91;
    pub const r16g16_float = 92;
    pub const r16g16b16a16_float = 94;
    pub const b8g8r8a8_srgb = 100;
    pub const b8g8r8x8_srgb = 101;
    pub const r8g8b8a8_srgb = 104;
    pub const r11g11b10_float = 124;
    pub const r9g9b9e5_float = 125;
    pub const z32_float_s8x24_uint = 126;
    pub const r8g8b8x8_unorm = 134;
    pub const r8_uint = 177;
    pub const r8g8_uint = 178;
    pub const r8g8b8a8_uint = 180;
    pub const r8_sint = 181;
    pub const r8g8_sint = 182;
    pub const r8g8b8a8_sint = 184;
    pub const r16_uint = 185;
    pub const r16g16_uint = 186;
    pub const r16g16b16a16_uint = 188;
    pub const r16_sint = 189;
    pub const r16g16_sint = 190;
    pub const r16g16b16a16_sint = 192;
    pub const r32_uint = 193;
    pub const r32g32_uint = 194;
    pub const r32g32b32a32_uint = 196;
    pub const r32_sint = 197;
    pub const r32g32_sint = 198;
    pub const r32g32b32a32_sint = 200;
    pub const r8g8b8x8_srgb = 230;
    pub const r10g10b10a2_uint = 253;

    /// Colour formats WebGL 2 renders to (the float ones with EXT_color_buffer_float) and reads
    /// back.
    const colour = [_]u32{
        b8g8r8a8_unorm,     b8g8r8x8_unorm, b5g6r5_unorm,  r8_unorm,           r8g8_unorm,    r8g8b8a8_unorm,
        r8g8b8x8_unorm,     b8g8r8a8_srgb,  b8g8r8x8_srgb, r8g8b8a8_srgb,      r8g8b8x8_srgb, r10g10b10a2_unorm,
        r10g10b10a2_uint,   r32_float,      r32g32_float,  r32g32b32a32_float, r16_float,     r16g16_float,
        r16g16b16a16_float, r8_uint,        r8g8_uint,     r8g8b8a8_uint,      r8_sint,       r8g8_sint,
        r8g8b8a8_sint,      r16_uint,       r16g16_uint,   r16g16b16a16_uint,  r16_sint,      r16g16_sint,
        r16g16b16a16_sint,  r32_uint,       r32g32_uint,   r32g32b32a32_uint,  r32_sint,      r32g32_sint,
        r32g32b32a32_sint,
    };
    /// Rendered to, not read back.
    const packed_float = [_]u32{r11g11b10_float};
    /// Only sampled.
    const sampled = [_]u32{ r9g9b9e5_float, r8_snorm, r8g8_snorm, r8g8b8a8_snorm };
    const depth = [_]u32{ z16_unorm, z32_float, z24_unorm_s8_uint, z24x8_unorm, z32_float_s8x24_uint };
    const scanout = [_]u32{ b8g8r8a8_unorm, b8g8r8x8_unorm, r8g8b8a8_unorm, r8g8b8x8_unorm };
};

/// struct virgl_caps_bool_set1's bits.
const Bset = struct {
    const indep_blend_enable = 1 << 0;
    const indep_blend_func = 1 << 1;
    const conditional_render = 1 << 4;
    const primitive_restart = 1 << 6;
    const blend_eq_sep = 1 << 7;
    const vertex_element_instance_divisor = 1 << 9;
    const seamless_cube_map = 1 << 10;
    const occlusion_query = 1 << 11;
    const fragment_coord_conventions = 1 << 15;
    const ubo = 1 << 18;
};

/// VIRGL_CAP_* bits.
const Cap = struct {
    const tgsi_invariant = 1 << 0;
    const srgb_write_control = 1 << 15;
    const fbo_mixed_color_formats = 1 << 18;
};

/// The pipe primitives the renderer draws (points, lines, line loops and strips, triangles,
/// strips and fans): Mesa turns quads and polygons into these.
const prim_mask = 0x7f;

pub fn caps() CapsV2 {
    var c = std.mem.zeroes(CapsV2);
    c.v1 = .{
        .max_version = 2,
        .sampler = .of(&(Formats.colour ++ Formats.packed_float ++ Formats.sampled ++ Formats.depth)),
        .render = .of(&(Formats.colour ++ Formats.packed_float)),
        .depthstencil = .of(&Formats.depth),
        .vertexbuffer = .{},
        // Conditional rendering always draws: the occlusion queries' answer is always "passed".
        .bset = Bset.indep_blend_enable | Bset.indep_blend_func | Bset.conditional_render | Bset.primitive_restart |
            Bset.blend_eq_sep | Bset.vertex_element_instance_divisor | Bset.seamless_cube_map | Bset.occlusion_query |
            Bset.fragment_coord_conventions | Bset.ubo,
        .glsl_level = 140,
        .max_texture_array_layers = 256,
        .max_streamout_buffers = 4,
        .max_dual_source_render_targets = 0,
        .max_render_targets = 4,
        .max_samples = 1,
        .prim_mask = prim_mask,
        .max_tbo_size = 0,
        // Constant buffer 0 (the uniforms) and 12 uniform buffers: WebGL 2 has 12 blocks a stage.
        .max_uniform_blocks = 13,
        .max_viewports = 1,
        .max_texture_gather_components = 0,
    };
    c.min_aliased_point_size = 1;
    c.max_aliased_point_size = 64;
    c.min_smooth_point_size = 1;
    c.max_smooth_point_size = 64;
    c.min_aliased_line_width = 1;
    c.max_aliased_line_width = 1;
    c.min_smooth_line_width = 1;
    c.max_smooth_line_width = 1;
    c.max_texture_lod_bias = 2;
    c.max_vertex_outputs = 16;
    c.max_vertex_attribs = 16;
    c.min_texel_offset = -8;
    c.max_texel_offset = 7;
    c.uniform_buffer_offset_alignment = 256;
    // Colour buffers of different formats in one framebuffer (WebGL 2 has them); sRGB buffers
    // written without encoding (GL_FRAMEBUFFER_SRGB off: the renderer decodes what WebGL encodes).
    c.capability_bits = Cap.tgsi_invariant | Cap.srgb_write_control | Cap.fbo_mixed_color_formats;
    c.max_vertex_attrib_stride = 255; // WebGL's limit
    c.max_texture_2d_size = 8192;
    c.max_texture_3d_size = 256;
    c.max_texture_cube_size = 4096;
    // 22: the renderer string (>= 5), LINK_SHADER hints (>= 7), TEXCOORD semantics (>= 10), the
    // constant buffers' sizes below (>= 12, 13), CLEAR_SURFACE (>= 21).
    c.host_feature_check_version = 22;
    c.supported_readback_formats = .of(&Formats.colour);
    c.scanout = .of(&Formats.scanout);
    const name = "wasm-vm WebGL 2";
    @memcpy(c.renderer[0..name.len], name);
    c.max_anisotropy = 1;
    c.max_texture_samplers = 16;
    // Vertex and fragment shaders' constant buffer 0 (the uniforms): in vec4s that WebGL 2 has room
    // for (at least 256 and 224), less what the renderer adds.
    c.max_const_buffer_size = .{ 240 * 16, 208 * 16, 0, 0, 0, 0 };
    // A uniform buffer: WebGL 2's least MAX_UNIFORM_BLOCK_SIZE.
    c.max_uniform_block_size = 16384;
    return c;
}

/// The bytes GET_CAPSET answers for capset `id` (v1 for VIRGL, v2 for VIRGL2), or null.
pub fn capset(id: u32) ?[]const u8 {
    const all = comptime std.mem.toBytes(caps());
    const venus = comptime std.mem.toBytes(venusCaps());
    return switch (id) {
        capset_virgl => all[0..@sizeOf(CapsV1)],
        capset_virgl2 => &all,
        capset_venus => &venus,
        else => null,
    };
}

/// The venus capset (struct virgl_renderer_capset_venus of Mesa's venus_hw.h): what the venus
/// renderer (web/venus.js) speaks.
pub const CapsVenus = extern struct {
    wire_format_version: u32,
    /// The Vulkan headers' version the protocol is encoded with: Mesa sends no structs of later
    /// versions (web/venus-schema.js has those of 1.0 to 1.2).
    vk_xml_version: u32,
    vk_ext_command_serialization_spec_version: u32,
    vk_mesa_venus_protocol_spec_version: u32,
    supports_blob_id_0: u32,
    /// Bit N: Vulkan extension number N is known to the renderer (bit 0: the mask is valid).
    vk_extension_mask1: [32]u32,
    allow_vk_wait_syncs: u32,
    supports_multiple_timelines: u32,
    use_guest_vram: u32,
};

/// VK_EXT_command_serialization and VK_MESA_venus_protocol, the protocol's own extensions: the
/// renderer knows no other (Mesa then leaves every other extension's structs out).
const ext_command_serialization = 384;
const ext_mesa_venus_protocol = 385;

pub fn venusCaps() CapsVenus {
    var c = std.mem.zeroes(CapsVenus);
    c.wire_format_version = 1;
    c.vk_xml_version = (1 << 22) | (2 << 12); // 1.2.0
    c.vk_ext_command_serialization_spec_version = 1;
    // 1: without VkRingPriorityInfoMESA.
    c.vk_mesa_venus_protocol_spec_version = 1;
    c.supports_blob_id_0 = 1;
    c.vk_extension_mask1[0] = 1;
    for ([_]u32{ ext_command_serialization, ext_mesa_venus_protocol }) |e| c.vk_extension_mask1[e / 32] |= @as(u32, 1) << @intCast(e % 32);
    c.allow_vk_wait_syncs = 1;
    c.supports_multiple_timelines = 1;
    return c;
}

test "caps: the layout Mesa reads, and the capsets" {
    // Mesa 26's struct virgl_caps_v1 and v2.
    try std.testing.expectEqual(308, @sizeOf(CapsV1));
    try std.testing.expectEqual(1408, @sizeOf(CapsV2));
    try std.testing.expectEqual(696, @offsetOf(CapsV2, "renderer"));
    try std.testing.expectEqual(860, @offsetOf(CapsV2, "video_caps"));
    try std.testing.expectEqual(1380, @offsetOf(CapsV2, "max_tes_outputs"));
    const c = caps();
    try std.testing.expectEqual(22, c.host_feature_check_version);
    try std.testing.expect(c.v1.sampler.bitmask[0] & (1 << Formats.b8g8r8x8_unorm) != 0);
    try std.testing.expect(c.v1.render.bitmask[2] & (1 << (Formats.r8g8b8a8_unorm - 64)) != 0);
    // GLSL 1.40 (native integers), uniform buffers, transform feedback, sRGB, integer and float formats.
    try std.testing.expectEqual(140, c.v1.glsl_level);
    try std.testing.expectEqual(13, c.v1.max_uniform_blocks);
    try std.testing.expectEqual(4, c.v1.max_streamout_buffers);
    try std.testing.expect(c.v1.render.bitmask[Formats.r8g8b8a8_srgb / 32] & (1 << (Formats.r8g8b8a8_srgb % 32)) != 0);
    try std.testing.expect(c.v1.render.bitmask[Formats.r32g32b32a32_uint / 32] & (1 << (Formats.r32g32b32a32_uint % 32)) != 0);
    try std.testing.expect(c.v1.sampler.bitmask[Formats.r9g9b9e5_float / 32] & (1 << (Formats.r9g9b9e5_float % 32)) != 0);
    try std.testing.expect(c.v1.render.bitmask[Formats.r9g9b9e5_float / 32] & (1 << (Formats.r9g9b9e5_float % 32)) == 0);
    try std.testing.expect(c.v1.depthstencil.bitmask[Formats.z32_float_s8x24_uint / 32] & (1 << (Formats.z32_float_s8x24_uint % 32)) != 0);
    try std.testing.expect(c.supported_readback_formats.bitmask[Formats.r11g11b10_float / 32] & (1 << (Formats.r11g11b10_float % 32)) == 0);
    try std.testing.expectEqual(@sizeOf(CapsV1), capset(capset_virgl).?.len);
    try std.testing.expectEqual(@sizeOf(CapsV2), capset(capset_virgl2).?.len);
    try std.testing.expectEqual(null, capset(3));
    // Mesa 26's struct virgl_renderer_capset_venus.
    try std.testing.expectEqual(160, capset(capset_venus).?.len);
    const venus = venusCaps();
    try std.testing.expect(venus.vk_extension_mask1[12] & (1 << 0) != 0 and venus.vk_extension_mask1[12] & (1 << 1) != 0);
}

test "estimate: sizes in range, mipmaps, buffers" {
    try std.testing.expectEqual(4096, estimate(Target.buffer, 4096, 1, 1, 1, 0, 0));
    try std.testing.expectEqual(null, estimate(Target.buffer, 4096, 2, 1, 1, 0, 0));
    try std.testing.expectEqual(16 * 16 * 16 + 8 * 8 * 16 + 4 * 4 * 16 + 2 * 2 * 16 + 16, estimate(2, 16, 16, 1, 1, 4, 0));
    try std.testing.expectEqual(null, estimate(2, 0, 16, 1, 1, 0, 0));
    try std.testing.expectEqual(null, estimate(2, 32768, 16, 1, 1, 0, 0));
    try std.testing.expectEqual(null, estimate(9, 16, 16, 1, 1, 0, 0));
    try std.testing.expectEqual(null, estimate(Target.cube, 16, 16, 1, 1, 0, 0));
    try std.testing.expectEqual(null, estimate(2, 16, 16, 1, 1, 0, 4));
}
