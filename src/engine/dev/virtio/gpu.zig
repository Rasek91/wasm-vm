//! virtio-gpu (virtio 1.x, 5.7) on the virtio-mmio transport, 2D (no blobs): one scanout, the
//! cursor and an EDID, what Linux's virtio_gpu DRM driver needs for fbcon and a Wayland
//! compositor; with `virgl` (#display=...&gpu=virgl) also 3D: virgl.zig has that side, and the
//! page renders.
//!
//! The guest draws into resources: images whose memory (the backing) is a list of guest RAM
//! ranges. TRANSFER_TO_HOST_2D copies a rectangle of a resource's backing into the host's copy of
//! it, RESOURCE_FLUSH says a rectangle of it is ready to be shown, SET_SCANOUT picks the resource
//! (and the part of it) the display shows. The host's copies live in a pool of engine memory
//! (`Host.pool`, handed out in `unit`s), always as RGBA bytes, whatever the guest's format, so the
//! page copies them to a canvas as they are. A flush of the scanout's resource adds its rectangle
//! to the display's damage (`Display`), which the page takes on its next animation frame.
//!
//! Commands are carried out as soon as the driver notifies (with the bus's device lock held): they
//! only read guest RAM and write the pool and the replies, so check mode's reference device does
//! the same with the same results, without a pool (`host` null): it keeps the same resource table
//! and pool allocation, so its replies match, but copies no pixels.
//!
//! The display mode is the host's (`resize`): GET_DISPLAY_INFO reports it and GET_EDID gives an
//! EDID with it as the preferred timing (`edid`). A compositor that doesn't change its mode when
//! the monitor's preferred one changes (Weston keeps its output as it is) follows a monitor that
//! is unplugged and plugged in again, so a resize while the guest shows a scanout does that: the
//! scanout reads as disconnected until the guest turns it off (SET_SCANOUT 0: its compositor
//! let go of the output), or the host says so (`reconnect`), then as connected with the new mode.
//!
//! Everything but the pool's contents is in `Gpu` (plain data): resources, the pool's allocation,
//! the scanout, the cursor and the display mode. The pool can be rebuilt from the backings.

const std = @import("std");
const Device = @import("../../vm/machine.zig").Device;
const Gic = @import("../gic.zig").Gic;
const queue = @import("queue.zig");
const mmio = @import("mmio.zig");
const snapshot = @import("../../vm/snapshot.zig");
const virgl = @import("virgl.zig");
const smp = @import("../../cpu/smp.zig");
const Queue = queue.Queue;

pub const device_id = 16;
pub const queue_max = 256;
pub const control_queue = 0;
pub const cursor_queue = 1;

pub const default_width = 1024;
pub const default_height = 768;
/// The display modes the host may set (`resize`); those above `mode_width` x `mode_height` need the
/// large pool (`Gpu.fits`).
pub const min_mode = 64;
pub const mode_width = 2560;
pub const mode_height = 1600;
pub const max_mode_width = 3840;
pub const max_mode_height = 2160;
pub const max_resources = 64;
/// A resource's width and height at most.
pub const max_size = 16384;
/// Backing entries per resource at most (as QEMU's).
pub const max_entries = 16384;
/// The pool's allocation unit, its size, and the size of the large one, for modes above `mode_width` x
/// `mode_height`: four buffers of the largest mode, and for the large one six (after a resize a compositor
/// may have its two new ones and the two old, beside the kernel console's).
pub const unit = 4096;
pub const base_units = (64 << 20) / unit;
pub const max_units = (192 << 20) / unit;
pub const cursor_size = 64;
/// Descriptors per chain: the command, its data (backing entries in pieces of a page), the reply.
const max_descs = 128;

/// Control and cursor commands (struct virtio_gpu_ctrl_hdr's type).
pub const Cmd = struct {
    pub const get_display_info = 0x0100;
    pub const resource_create_2d = 0x0101;
    pub const resource_unref = 0x0102;
    pub const set_scanout = 0x0103;
    pub const resource_flush = 0x0104;
    pub const transfer_to_host_2d = 0x0105;
    pub const resource_attach_backing = 0x0106;
    pub const resource_detach_backing = 0x0107;
    pub const get_edid = 0x010a;
    pub const update_cursor = 0x0300;
    pub const move_cursor = 0x0301;
};

pub const Resp = struct {
    pub const ok_nodata = 0x1100;
    pub const ok_display_info = 0x1101;
    pub const ok_edid = 0x1104;
    pub const err_unspec = 0x1200;
    pub const err_out_of_memory = 0x1201;
    pub const err_invalid_scanout_id = 0x1202;
    pub const err_invalid_resource_id = 0x1203;
    pub const err_invalid_parameter = 0x1205;
};

/// VIRTIO_GPU_F_EDID: the device answers GET_EDID.
pub const f_edid: u64 = 1 << 1;
/// VIRTIO_GPU_FLAG_FENCE: the reply carries the command's fence.
pub const flag_fence = 1;
/// VIRTIO_GPU_EVENT_DISPLAY: the display configuration changed (events_read).
pub const event_display = 1;
pub const hdr_len = 24;
/// The GET_DISPLAY_INFO reply: the header and 16 scanouts (rectangle, enabled, flags).
pub const display_info_len = hdr_len + 16 * 24;
/// The GET_EDID reply: the header, the EDID's size and padding, and room for 1024 bytes of it.
pub const edid_reply_len = hdr_len + 8 + 1024;
/// The EDID's size: the base block, no extensions.
pub const edid_len = 128;
/// Room for a reply's data after its header: the largest, a capset.
const capset_room = 2048;

comptime {
    std.debug.assert(@sizeOf(virgl.CapsV2) <= capset_room and edid_reply_len - hdr_len <= capset_room);
}

/// The 2D formats (enum virtio_gpu_formats), named by their bytes in memory: all 32 bits a pixel.
pub const Format = enum(u32) {
    b8g8r8a8 = 1,
    b8g8r8x8 = 2,
    a8r8g8b8 = 3,
    x8r8g8b8 = 4,
    r8g8b8a8 = 67,
    x8b8g8r8 = 68,
    a8b8g8r8 = 121,
    r8g8b8x8 = 134,

    fn of(v: u32) ?Format {
        inline for (comptime std.enums.values(Format)) |f| if (@intFromEnum(f) == v) return f;
        return null;
    }
};

/// A resource: its host copy in the pool and its backing in guest RAM.
pub const Resource = struct {
    /// 0: a free slot.
    id: u32 = 0,
    format: Format = .b8g8r8x8,
    width: u32 = 0,
    height: u32 = 0,
    /// The pixels (RGBA, a row `width` * 4 bytes): pool units [pixels, pixels + pixel_units).
    pixels: u32 = 0,
    pixel_units: u32 = 0,
    has_backing: bool = false,
    /// The backing: `n_entries` `Entry`s in pool units [entries, entries + entry_units),
    /// `backing_len` bytes in all.
    entries: u32 = 0,
    entry_units: u32 = 0,
    n_entries: u32 = 0,
    backing_len: u64 = 0,

    fn stride(r: *const Resource) u64 {
        return @as(u64, r.width) * 4;
    }
};

/// A piece of a backing: `len` bytes at RAM offset `offset`.
pub const Entry = extern struct {
    offset: u64,
    len: u32,
    _pad: u32 = 0,
};

pub const Rect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    fn read(b: []const u8) Rect {
        return .{ .x = le(b[0..4]), .y = le(b[4..8]), .w = le(b[8..12]), .h = le(b[12..16]) };
    }

    /// Inside a `width` x `height` image (and not empty).
    fn inside(r: Rect, width: u32, height: u32) bool {
        return r.w > 0 and r.h > 0 and @as(u64, r.x) + r.w <= width and @as(u64, r.y) + r.h <= height;
    }
};

/// A rectangle by its corners, x1 == 0 when empty: what transfers changed in a resource.
const Area = struct {
    x0: u32 = 0,
    y0: u32 = 0,
    x1: u32 = 0,
    y1: u32 = 0,

    /// All of a resource.
    fn of(r: *const Resource) Area {
        return .{ .x1 = r.width, .y1 = r.height };
    }

    fn add(a: *Area, x0: u32, y0: u32, x1: u32, y1: u32) void {
        if (a.x1 == 0) {
            a.* = .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
            return;
        }
        a.* = .{ .x0 = @min(a.x0, x0), .y0 = @min(a.y0, y0), .x1 = @max(a.x1, x1), .y1 = @max(a.y1, y1) };
    }

    /// What of `r` it covers (empty: w == 0).
    fn clip(a: Area, r: Rect) Rect {
        const x0 = @max(a.x0, r.x);
        const y0 = @max(a.y0, r.y);
        const x1: u32 = @intCast(@min(a.x1, @as(u64, r.x) + r.w));
        const y1: u32 = @intCast(@min(a.y1, @as(u64, r.y) + r.h));
        if (a.x1 == 0 or x0 >= x1 or y0 >= y1) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// Whether it lies inside `r`.
    fn within(a: Area, r: Rect) bool {
        return a.x1 == 0 or (a.x0 >= r.x and a.y0 >= r.y and a.x1 <= @as(u64, r.x) + r.w and a.y1 <= @as(u64, r.y) + r.h);
    }
};

pub const Scanout = struct {
    /// 0: off.
    resource: u32 = 0,
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

/// Where a resize while the guest shows a scanout is (see the top): `unplugged` reads as
/// disconnected, `reported` once the driver has read that.
pub const Replug = enum(u8) { none, unplugged, reported };

pub const Cursor = struct {
    /// 0: hidden.
    resource: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    hot_x: u32 = 0,
    hot_y: u32 = 0,
};

/// What the page reads to show the scanout (web/display.js, by these offsets): with `lock` held
/// by whoever reads or writes the fields after it. `serial` goes up with every change.
pub const Display = extern struct {
    /// A spinlock: 0 free, 1 held (held for a few stores or loads only).
    lock: u32 = 0,
    serial: u32 = 0,
    /// The pool's address in the memory (set by the engine; `pixels` is relative to it).
    pool: u32 = 0,
    /// 1 if the scanout shows a resource.
    enabled: u32 = 0,
    /// The scanout's top-left pixel (a pool offset), its size and the stride of its rows.
    pixels: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    /// Damaged since the page took it: [x0, x1) x [y0, y1) in scanout pixels; x1 = 0 none.
    dirty_x0: u32 = 0,
    dirty_y0: u32 = 0,
    dirty_x1: u32 = 0,
    dirty_y1: u32 = 0,
    cursor_visible: u32 = 0,
    /// The cursor's position on the scanout (its image's top-left: Linux's driver sends its
    /// cursor plane's position) and its hotspot; `cursor` (the image, RGBA) changed when
    /// `cursor_serial` did.
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    hot_x: u32 = 0,
    hot_y: u32 = 0,
    cursor_serial: u32 = 0,
    /// The display mode GET_DISPLAY_INFO reports.
    mode_width: u32 = default_width,
    mode_height: u32 = default_height,
    /// Flushes of the scanout's resource.
    flushes: u32 = 0,
    /// 1 if the scanout shows a 3D resource: the renderer draws it (virgl.zig), not `pixels`.
    virgl: u32 = 0,
    _pad: [10]u32 = @splat(0),
    cursor: [cursor_size * cursor_size * 4]u8 = @splat(0),

    fn acquire(d: *Display) void {
        while (@cmpxchgWeak(u32, &d.lock, 0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(d: *Display) void {
        @atomicStore(u32, &d.lock, 0, .release);
    }

    /// Wakes the page's display, which waits on `serial` while nothing changes.
    fn changed(d: *Display) void {
        _ = @atomicRmw(u32, &d.serial, .Add, 1, .release);
        smp.notify(&d.serial);
    }
};

comptime {
    // web/display.js reads these.
    std.debug.assert(@offsetOf(Display, "dirty_x0") == 32);
    std.debug.assert(@offsetOf(Display, "cursor_visible") == 48);
    std.debug.assert(@offsetOf(Display, "mode_width") == 72);
    std.debug.assert(@offsetOf(Display, "virgl") == 84);
    std.debug.assert(@offsetOf(Display, "cursor") == 128);
}

/// The real device's host side: the pool for the resources' pixels and backing entries, and the
/// display the page reads.
pub const Host = struct {
    pool: []u8,
    display: *Display,
};

pub const Stats = struct {
    commands: u64 = 0,
    errors: u64 = 0,
    transfers: u64 = 0,
    transfer_bytes: u64 = 0,
    flushes: u64 = 0,
    cursor_updates: u64 = 0,
};

pub const Gpu = struct {
    transport: mmio.Transport,
    /// Null: check mode's reference device (no pixels).
    host: ?Host = null,
    /// The display mode (width, height) GET_DISPLAY_INFO reports.
    mode: [2]u32 = .{ default_width, default_height },
    /// events_read.
    events: u32 = 0,
    resources: [max_resources]Resource = @splat(.{}),
    /// The pool's units in use, and how many it has.
    used: [max_units / 64]u64 = @splat(0),
    units: u32 = 0,
    scanout: Scanout = .{},
    cursor: Cursor = .{},
    replug: Replug = .none,
    /// A display event came while the driver still had the last one to clear (Linux clears what
    /// it read when it's done, which would lose it): raised again after the clear.
    rearm: bool = false,
    stats: Stats = .{},
    /// What transfers changed in each resource's pixels (by slot) since a flush covered it: a
    /// flush damages only that, so a guest that flushes all of its screen for a blinking cursor
    /// costs the page a few pixels. Not in snapshots: all of each resource after a load.
    changed: [max_resources]Area = @splat(.{}),
    /// The 3D side, if the page renders it (`attachVirgl`; never in check mode).
    virgl: ?*virgl.Virgl = null,

    /// Sets the device up in place (the transport points back at it), without a pool.
    pub fn init(g: *Gpu, mem: queue.Memory, gic: *Gic, irq: u32) void {
        g.* = .{ .transport = .{ .backend = undefined, .mem = mem, .gic = gic, .irq = irq } };
        g.setBackend();
    }

    fn setBackend(g: *Gpu) void {
        var features = mmio.f_version_1 | mmio.f_indirect_desc | f_edid;
        var shm: ?mmio.Shm = null;
        if (g.virgl) |v| {
            features |= virgl.f_virgl;
            if (v.kinds.venus) {
                features |= virgl.f_resource_blob | virgl.f_context_init;
                shm = .{ .id = virgl.shm_host_visible, .base = v.window_base, .len = v.window_len };
            }
        }
        g.transport.backend = .{
            .ctx = g,
            .device_id = device_id,
            .shm = shm,
            .features = features,
            .n_queues = 2,
            .queue_max = queue_max,
            .config = config,
            .config_write = configWrite,
            .notify = notify,
            .reset = resetBackend,
        };
    }

    /// Gives the device its display mode and a pool of `units` units (at most `max_units`, more than
    /// `base_units` for a mode only that `fits`); the real device also gets `host` (its pool is `units` units), the reference none.
    pub fn attach(g: *Gpu, width: u32, height: u32, units: u32, host: ?Host) void {
        std.debug.assert(units <= max_units);
        if (host) |h| std.debug.assert(h.pool.len >= @as(usize, units) * unit);
        g.units = units;
        g.host = host;
        g.mode = .{ width, height };
        if (host) |h| {
            h.display.acquire();
            defer h.display.release();
            h.display.mode_width = width;
            h.display.mode_height = height;
            h.display.changed();
        }
    }

    /// Makes the device 3D-capable, with `v` (on its ring) as its 3D side: before the driver starts.
    pub fn attachVirgl(g: *Gpu, v: *virgl.Virgl) void {
        g.virgl = v;
        g.setBackend();
    }

    pub fn validMode(width: u32, height: u32) bool {
        return width >= min_mode and height >= min_mode and width <= max_mode_width and height <= max_mode_height;
    }

    /// Whether a pool of `units` units is enough for the mode.
    pub fn fits(width: u32, height: u32, units: u32) bool {
        return validMode(width, height) and (units > base_units or (width <= mode_width and height <= mode_height));
    }

    /// The pool's units a snapshot counts: `base_units` while the large pool has nothing above them
    /// and the mode fits a pool of that size (the snapshot is then as one of a machine with that pool, and
    /// loads into either), else all.
    pub fn savedUnits(g: *const Gpu) u32 {
        if (g.units <= base_units) return g.units;
        for (g.used[base_units / 64 ..]) |w| if (w != 0) return g.units;
        return if (fits(g.mode[0], g.mode[1], base_units)) base_units else g.units;
    }

    pub fn device(g: *Gpu, base: u64) Device {
        return g.transport.device(base);
    }

    pub fn reset(g: *Gpu) void {
        g.transport.reset();
    }

    /// Takes the state of `other` (check mode's reference copies the vCPU's device), keeping this
    /// device's own memory, GIC and host (none).
    pub fn copyFrom(g: *Gpu, other: *const Gpu) void {
        const host = g.host;
        const transport = g.transport;
        g.* = other.*;
        g.transport = transport;
        g.transport.regs = other.transport.regs;
        g.host = host;
        g.setBackend();
    }

    /// Snapshots (vm/snapshot.zig): everything but the pool's contents (the snapshot's data has
    /// the units in use, `poolRuns`), and the display the page reads. What of `used` is above
    /// `base_units` comes last, and only if the snapshot counts it (`savedUnits`).
    pub fn save(g: *const Gpu, w: *snapshot.Writer) snapshot.Error!void {
        const units = g.savedUnits();
        try g.transport.save(w);
        inline for (.{ "mode", "events", "resources" }) |f| try w.value(@field(g, f));
        try w.value(g.used[0 .. base_units / 64].*);
        try w.value(units);
        inline for (.{ "scanout", "cursor", "replug", "rearm", "stats" }) |f| try w.value(@field(g, f));
        if (g.host) |h| try w.value(h.display.*);
        if (units > base_units) try w.value(g.used[base_units / 64 ..].*);
    }

    /// Takes a snapshot's state, and rebuilds the page's display from it: the scanout all damaged,
    /// the cursor and the mode as they were. The pool's contents come after (the snapshot's data).
    pub fn load(g: *Gpu, r: *snapshot.Reader) snapshot.Error!void {
        try g.transport.load(r);
        inline for (.{ "mode", "events", "resources" }) |f| @field(g, f) = try r.value(@TypeOf(@field(g, f)));
        g.used = @splat(0);
        g.used[0 .. base_units / 64].* = try r.value([base_units / 64]u64);
        const units = try r.value(u32);
        inline for (.{ "scanout", "cursor", "replug", "rearm" }) |f| @field(g, f) = try r.value(@TypeOf(@field(g, f)));
        g.stats = try r.counters(Stats);
        const shown: ?Display = if (g.host != null) try r.value(Display) else null;
        // (The large pool also takes a snapshot of the other one's size.)
        if (units != g.units and !(units == base_units and g.units > base_units)) return error.Corrupt;
        if (units > base_units) g.used[base_units / 64 ..].* = try r.value([(max_units - base_units) / 64]u64);
        if (!g.sound()) return error.Corrupt;
        for (&g.resources, &g.changed) |*res, *changed| changed.* = Area.of(res);
        const h = g.host orelse return;
        const saved = shown.?;
        const d = h.display;
        d.acquire();
        d.* = .{
            .lock = 1,
            .pool = d.pool,
            .serial = d.serial,
            .cursor_visible = @intFromBool(saved.cursor_visible != 0),
            .cursor_x = saved.cursor_x,
            .cursor_y = saved.cursor_y,
            .hot_x = saved.hot_x,
            .hot_y = saved.hot_y,
            .cursor_serial = saved.cursor_serial,
            .mode_width = g.mode[0],
            .mode_height = g.mode[1],
            .flushes = saved.flushes,
            .cursor = saved.cursor,
        };
        d.release();
        g.setScanout(g.scanout);
    }

    /// Whether the state (a snapshot's) is one the commands make: the resources in the pool, each in
    /// units of its own, those the ones in use, and the scanout inside its resource.
    fn sound(g: *Gpu) bool {
        if (!fits(g.mode[0], g.mode[1], g.units)) return false;
        var used: @TypeOf(g.used) = @splat(0);
        for (&g.resources) |*r| {
            if (r.id == 0) continue;
            if (g.find(r.id) != r) return false;
            if (r.width == 0 or r.height == 0 or r.width > max_size or r.height > max_size) return false;
            if (!claim(&used, g.units, r.pixels, r.pixel_units, r.stride() * r.height)) return false;
            if (!r.has_backing) continue;
            if (r.n_entries == 0 or r.n_entries > max_entries) return false;
            if (!claim(&used, g.units, r.entries, r.entry_units, @as(u64, r.n_entries) * @sizeOf(Entry))) return false;
        }
        if (!std.mem.eql(u64, &used, &g.used)) return false;
        const s = g.scanout;
        if (s.resource == 0) return true;
        const r = g.find(s.resource) orelse return false;
        return s.rect.inside(r.width, r.height);
    }

    /// Marks the `n` units from `first` on, which must be what `bytes` take and free so far.
    fn claim(used: *[max_units / 64]u64, units: u32, first: u32, n: u32, bytes: u64) bool {
        if (n != std.math.divCeil(u64, bytes, unit) catch unreachable) return false;
        if (first > units or n > units - first) return false;
        for (first..first + n) |i| {
            const bit = @as(u64, 1) << @intCast(i % 64);
            if (used[i / 64] & bit != 0) return false;
            used[i / 64] |= bit;
        }
        return true;
    }

    /// After a snapshot's data is in the pool too, which has the backings' tables: a resource whose
    /// table points outside RAM (only a crafted snapshot has one) loses its backing, as if the guest
    /// had never attached it.
    pub fn loaded(g: *Gpu) void {
        const ram = g.transport.mem.ram.len;
        for (&g.resources) |*r| {
            if (r.id == 0 or !r.has_backing) continue;
            for (g.entries(r) orelse return) |e| {
                if (e.offset <= ram and e.len <= ram - e.offset) continue;
                g.dropBacking(r);
                break;
            }
        }
    }

    /// The runs of pool units in use: the pool's part of a snapshot's data.
    pub fn poolRuns(g: *const Gpu, out: []snapshot.Run) ?[]snapshot.Run {
        var n: usize = 0;
        var i: u32 = 0;
        while (i < g.units) : (i += 1) {
            if (!g.isUsed(i)) continue;
            if (n > 0 and out[n - 1].first + out[n - 1].n == i) {
                out[n - 1].n += 1;
                continue;
            }
            if (n == out.len) return null;
            out[n] = .{ .first = i, .n = 1 };
            n += 1;
        }
        return out[0..n];
    }

    /// The host changes the display mode: the driver is told (a configuration change) and reads
    /// it again. While the guest shows a scanout, the monitor is unplugged first (see the top).
    /// False if it's out of range, or too large for the pool.
    pub fn resize(g: *Gpu, width: u32, height: u32) bool {
        if (!fits(width, height, g.units)) return false;
        g.mode = .{ width, height };
        if (g.scanout.resource != 0 or g.replug != .none) g.replug = .unplugged;
        g.events |= event_display;
        if (g.host) |h| {
            h.display.acquire();
            defer h.display.release();
            h.display.mode_width = width;
            h.display.mode_height = height;
            h.display.changed();
        }
        g.transport.configChanged();
        return true;
    }

    /// Plugs the monitor in again after a resize unplugged it: the driver is told, and reads the
    /// new mode. False if it wasn't unplugged.
    pub fn reconnect(g: *Gpu) bool {
        if (g.replug == .none) return false;
        g.replug = .none;
        if (g.events & event_display != 0) {
            g.rearm = true;
            return true;
        }
        g.events |= event_display;
        g.transport.configChanged();
        return true;
    }

    fn slotOf(g: *const Gpu, r: *const Resource) usize {
        return (@intFromPtr(r) - @intFromPtr(&g.resources[0])) / @sizeOf(Resource);
    }

    pub fn find(g: *Gpu, id: u32) ?*Resource {
        if (id == 0) return null;
        for (&g.resources) |*r| if (r.id == id) return r;
        return null;
    }

    /// Resources in use.
    pub fn count(g: *const Gpu) u32 {
        var n: u32 = 0;
        for (g.resources) |r| n += @intFromBool(r.id != 0);
        return n;
    }

    /// Pool units in use.
    pub fn unitsUsed(g: *const Gpu) u32 {
        var n: u32 = 0;
        for (g.used) |w| n += @popCount(w);
        return n;
    }

    // The pool: first fit over the units.

    fn isUsed(g: *const Gpu, i: u32) bool {
        return g.used[i / 64] >> @intCast(i % 64) & 1 != 0;
    }

    fn mark(g: *Gpu, first: u32, n: u32, used: bool) void {
        for (first..first + n) |i| {
            const bit = @as(u64, 1) << @intCast(i % 64);
            if (used) g.used[i / 64] |= bit else g.used[i / 64] &= ~bit;
        }
    }

    fn alloc(g: *Gpu, bytes: u64) ?u32 {
        const n = std.math.divCeil(u64, bytes, unit) catch unreachable;
        if (n == 0 or n > g.units) return null;
        var run: u32 = 0;
        var i: u32 = 0;
        while (i < g.units) : (i += 1) {
            // Whole free words at once.
            if (i % 64 == 0 and i + 64 <= g.units and g.used[i / 64] == 0) {
                run += 64;
                i += 63;
            } else if (g.isUsed(i)) {
                run = 0;
                continue;
            } else run += 1;
            if (run >= n) {
                const first = i + 1 - run;
                g.mark(first, @intCast(n), true);
                return first;
            }
        }
        return null;
    }

    fn free(g: *Gpu, first: u32, n: u32) void {
        g.mark(first, n, false);
    }

    fn pool(g: *Gpu, first: u32, len: u64) ?[]u8 {
        const h = g.host orelse return null;
        return h.pool[@as(usize, first) * unit ..][0..@intCast(len)];
    }

    fn entries(g: *Gpu, r: *const Resource) ?[]Entry {
        const bytes = g.pool(r.entries, @as(u64, r.n_entries) * @sizeOf(Entry)) orelse return null;
        return @alignCast(std.mem.bytesAsSlice(Entry, bytes));
    }

    fn dropBacking(g: *Gpu, r: *Resource) void {
        if (!r.has_backing) return;
        g.free(r.entries, r.entry_units);
        r.has_backing = false;
        r.entries = 0;
        r.entry_units = 0;
        r.n_entries = 0;
        r.backing_len = 0;
    }

    fn drop(g: *Gpu, r: *Resource) void {
        g.dropBacking(r);
        g.free(r.pixels, r.pixel_units);
        if (g.scanout.resource == r.id) g.setScanout(.{});
        if (g.cursor.resource == r.id) g.cursor.resource = 0;
        r.* = .{};
    }

    // The queues.

    fn notify(ctx: *anyopaque, index: u32) void {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        g.process(index);
    }

    /// Carries out every command the driver made available on queue `index`. With the 3D side,
    /// the control queue waits while the ring has no room (`poll` goes on), and a fenced command's
    /// reply waits for the renderer (virgl.zig).
    pub fn process(g: *Gpu, index: u32) void {
        const t = &g.transport;
        if (!t.driverOk()) return;
        const q = t.queueOf(index) orelse return;
        while (true) {
            if (index == control_queue) if (g.virgl) |v| {
                v.stalled = !v.hasRoom() and q.available(&t.mem);
                // A driver that offers a chain again while it's held could have more out than the queue has room for.
                v.stalled = v.stalled or (v.heldFull() and q.available(&t.mem));
                if (v.stalled) {
                    v.stats.stalls += 1;
                    return;
                }
            };
            const head = q.pop(&t.mem) orelse break;
            var descs: [max_descs]queue.Desc = undefined;
            const chain = q.walk(&t.mem, head, &descs) catch {
                t.complete(q, head, 0);
                continue;
            };
            const req: Request = .{ .mem = &t.mem, .chain = chain };
            if (index == cursor_queue) {
                t.complete(q, head, g.cursorCommand(req));
                continue;
            }
            const r = g.command(req);
            if (r.held) if (g.virgl) |v| {
                v.hold(head, r.len);
                continue;
            };
            t.complete(q, head, r.len);
        }
    }

    /// With the 3D side: hands back the fenced commands the renderer is done with, and carries
    /// on with the control queue if it waited for room in the ring. The page calls this regularly
    /// (and when the renderer says it moved on).
    pub fn poll(g: *Gpu) void {
        const v = g.virgl orelse return;
        const t = &g.transport;
        const q = t.queueOf(control_queue) orelse return;
        var any = false;
        while (v.takeDone()) |h| {
            q.put(&t.mem, h.head, h.len);
            any = true;
        }
        if (any) t.publish(q);
        if (v.stalled and v.hasRoom() and !v.heldFull()) g.process(control_queue);
    }

    const Reply = struct { len: u32, held: bool };

    /// One control command: the bytes of the reply written, and whether the reply waits for the
    /// renderer (a fence, or a blob being mapped).
    fn command(g: *Gpu, req: Request) Reply {
        var hdr: [hdr_len]u8 = undefined;
        if (!req.read(0, &hdr)) return .{ .len = 0, .held = false };
        g.stats.commands += 1;
        var out: [hdr_len + capset_room]u8 = @splat(0);
        const kind = le(hdr[0..4]);
        const ctx = le(hdr[16..20]);
        const flags = le(hdr[4..8]);
        var reply_len: usize = hdr_len;
        var held = false;
        const resp: u32 = switch (kind) {
            Cmd.get_display_info => g.displayInfo(out[hdr_len..]),
            Cmd.get_edid => g.getEdid(req, out[hdr_len..]),
            Cmd.resource_create_2d => g.create2d(req),
            Cmd.resource_unref => g.unref(req),
            Cmd.set_scanout => g.setScanoutCmd(req),
            Cmd.resource_flush => g.flush(req),
            Cmd.transfer_to_host_2d => g.transferCmd(req),
            Cmd.resource_attach_backing => g.attachBacking(req),
            Cmd.resource_detach_backing => g.detachBacking(req),
            else => if (g.virgl) |v| switch (kind) {
                virgl.Cmd.get_capset_info => capsetInfo(v, req, out[hdr_len..]),
                virgl.Cmd.get_capset => getCapset(v, req, out[hdr_len..], &reply_len),
                virgl.Cmd.ctx_create => ctxCreate(v, req, ctx),
                virgl.Cmd.ctx_destroy => ctxDestroy(v, ctx),
                virgl.Cmd.ctx_attach_resource => ctxResource(g, v, req, ctx, .ctx_attach),
                virgl.Cmd.ctx_detach_resource => ctxResource(g, v, req, ctx, .ctx_detach),
                virgl.Cmd.resource_create_3d => g.create3d(v, req),
                virgl.Cmd.transfer_to_host_3d => transfer3d(v, req, ctx, .transfer_to_host),
                virgl.Cmd.transfer_from_host_3d => transfer3d(v, req, ctx, .transfer_from_host),
                virgl.Cmd.submit_3d => submit3d(v, req, ctx, flags, hdr[20]),
                virgl.Cmd.resource_create_blob => if (v.kinds.venus) createBlob(g, v, req, ctx) else Resp.err_unspec,
                virgl.Cmd.resource_map_blob => if (v.kinds.venus) mapBlob(v, req, out[hdr_len..], &held) else Resp.err_unspec,
                virgl.Cmd.resource_unmap_blob => if (v.kinds.venus) unmapBlob(v, req) else Resp.err_unspec,
                else => Resp.err_unspec,
            } else Resp.err_unspec,
        };
        if (resp >= Resp.err_unspec) g.stats.errors += 1;
        std.mem.writeInt(u32, out[0..4], resp, .little);
        const fenced = flags & flag_fence != 0;
        if (fenced) {
            // The fence (and its context and ring) go back as they came.
            std.mem.writeInt(u32, out[4..8], flag_fence, .little);
            @memcpy(out[8..21], hdr[8..21]);
        }
        const len: usize = switch (resp) {
            Resp.ok_display_info => display_info_len,
            Resp.ok_edid => edid_reply_len,
            virgl.Resp.ok_capset_info => hdr_len + 16,
            virgl.Resp.ok_capset => reply_len,
            virgl.Resp.ok_map_info => hdr_len + 8,
            else => hdr_len,
        };
        return .{ .len = req.reply(out[0..len]), .held = fenced or held };
    }

    fn displayInfo(g: *Gpu, out: []u8) u32 {
        // Scanout 0: the mode at (0, 0), enabled unless a resize unplugged it.
        std.mem.writeInt(u32, out[8..12], g.mode[0], .little);
        std.mem.writeInt(u32, out[12..16], g.mode[1], .little);
        std.mem.writeInt(u32, out[16..20], @intFromBool(g.replug == .none), .little);
        if (g.replug == .unplugged) g.replug = .reported;
        return Resp.ok_display_info;
    }

    fn getEdid(g: *const Gpu, req: Request, out: []u8) u32 {
        // struct virtio_gpu_cmd_get_edid: scanout, padding; the reply: size, padding, the EDID.
        const scanout = req.int(hdr_len) orelse return Resp.err_unspec;
        if (scanout != 0) return Resp.err_invalid_scanout_id;
        std.mem.writeInt(u32, out[0..4], edid_len, .little);
        out[8..][0..edid_len].* = edid(g.mode[0], g.mode[1]);
        return Resp.ok_edid;
    }

    fn create2d(g: *Gpu, req: Request) u32 {
        var b: [16]u8 = undefined;
        if (!req.read(hdr_len, &b)) return Resp.err_unspec;
        const id = le(b[0..4]);
        const width = le(b[8..12]);
        const height = le(b[12..16]);
        if (id == 0 or g.exists(id)) return Resp.err_invalid_resource_id;
        const format = Format.of(le(b[4..8])) orelse return Resp.err_invalid_parameter;
        if (width == 0 or height == 0 or width > max_size or height > max_size) return Resp.err_invalid_parameter;
        const slot = for (&g.resources) |*r| {
            if (r.id == 0) break r;
        } else return Resp.err_out_of_memory;
        const bytes = @as(u64, width) * height * 4;
        const first = g.alloc(bytes) orelse return Resp.err_out_of_memory;
        slot.* = .{
            .id = id,
            .format = format,
            .width = width,
            .height = height,
            .pixels = first,
            .pixel_units = @intCast(std.math.divCeil(u64, bytes, unit) catch unreachable),
        };
        if (g.pool(first, bytes)) |p| @memset(p, 0);
        g.changed[g.slotOf(slot)] = Area.of(slot);
        return Resp.ok_nodata;
    }

    fn create3d(g: *Gpu, v: *virgl.Virgl, req: Request) u32 {
        const f = create3dFields(req) orelse return Resp.err_unspec;
        const id = f[0];
        if (id == 0 or g.exists(id)) return Resp.err_invalid_resource_id;
        const bytes = virgl.estimate(f[1], f[4], f[5], f[6], f[7], f[8], f[9]) orelse return Resp.err_invalid_parameter;
        _ = v.addResource(id, f[4], f[5], bytes) orelse return Resp.err_out_of_memory;
        const p = v.reserve(11) orelse unreachable;
        p[0..11].* = f;
        v.commit(.resource_create, 11);
        return Resp.ok_nodata;
    }

    fn unref(g: *Gpu, req: Request) u32 {
        const id = req.int(hdr_len) orelse return Resp.err_unspec;
        if (g.find3d(id)) |r| {
            const v = g.virgl.?;
            if (g.scanout.resource == id) g.setScanout(.{});
            v.removeResource(r);
            const p = v.reserve(1) orelse unreachable;
            p[0] = id;
            v.commit(.resource_unref, 1);
            return Resp.ok_nodata;
        }
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        g.drop(r);
        return Resp.ok_nodata;
    }

    /// Whether resource `id` exists, 2D or 3D.
    fn exists(g: *Gpu, id: u32) bool {
        return g.find(id) != null or g.find3d(id) != null;
    }

    fn find3d(g: *Gpu, id: u32) ?*virgl.Resource {
        const v = g.virgl orelse return null;
        return v.find(id);
    }

    fn attachBacking(g: *Gpu, req: Request) u32 {
        const id = req.int(hdr_len) orelse return Resp.err_unspec;
        const n = req.int(hdr_len + 4) orelse return Resp.err_unspec;
        if (g.find3d(id)) |r| return attachBacking3d(g.virgl.?, r, req, n);
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        if (r.has_backing or n == 0 or n > max_entries) return Resp.err_unspec;
        const bytes = @as(u64, n) * @sizeOf(Entry);
        const first = g.alloc(bytes) orelse return Resp.err_out_of_memory;
        const units: u32 = @intCast(std.math.divCeil(u64, bytes, unit) catch unreachable);
        const table: ?[]Entry = if (g.pool(first, bytes)) |p| @alignCast(std.mem.bytesAsSlice(Entry, p)) else null;
        var total: u64 = 0;
        var i: u32 = 0;
        while (i < n) {
            // struct virtio_gpu_mem_entry: addr, length, padding; in pieces.
            var buf: [64 * 16]u8 = undefined;
            const k: u32 = @min(64, n - i);
            const ok = req.read(hdr_len + 8 + 16 * @as(u64, i), buf[0 .. 16 * k]);
            if (!ok) {
                g.free(first, units);
                return Resp.err_unspec;
            }
            for (0..k) |j| {
                const e = buf[16 * j ..][0..16];
                const addr = std.mem.readInt(u64, e[0..8], .little);
                const len = le(e[8..12]);
                const offset = req.mem.offset(addr, len) orelse {
                    g.free(first, units);
                    return Resp.err_unspec;
                };
                if (table) |t| t[i + j] = .{ .offset = offset, .len = len };
                total += len;
            }
            i += k;
        }
        r.has_backing = true;
        r.entries = first;
        r.entry_units = units;
        r.n_entries = n;
        r.backing_len = total;
        return Resp.ok_nodata;
    }

    fn detachBacking(g: *Gpu, req: Request) u32 {
        const id = req.int(hdr_len) orelse return Resp.err_unspec;
        if (g.find3d(id)) |r| {
            if (!r.has_backing) return Resp.err_unspec;
            r.has_backing = false;
            const v = g.virgl.?;
            const p = v.reserve(1) orelse unreachable;
            p[0] = id;
            v.commit(.detach_backing, 1);
            return Resp.ok_nodata;
        }
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        if (!r.has_backing) return Resp.err_unspec;
        g.dropBacking(r);
        return Resp.ok_nodata;
    }

    fn setScanoutCmd(g: *Gpu, req: Request) u32 {
        var b: [24]u8 = undefined;
        if (!req.read(hdr_len, &b)) return Resp.err_unspec;
        const rect = Rect.read(b[0..16]);
        const scanout = le(b[16..20]);
        const id = le(b[20..24]);
        if (scanout != 0) return Resp.err_invalid_scanout_id;
        if (id == 0) {
            g.setScanout(.{});
            // The guest let go of the unplugged monitor: plug it in again.
            if (g.replug == .reported) _ = g.reconnect();
            return Resp.ok_nodata;
        }
        if (g.find3d(id)) |r| {
            if (r.blob or !rect.inside(r.width, r.height)) return Resp.err_invalid_parameter;
            g.setScanout(.{ .resource = id, .rect = rect });
            return Resp.ok_nodata;
        }
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        if (!rect.inside(r.width, r.height)) return Resp.err_invalid_parameter;
        g.setScanout(.{ .resource = id, .rect = rect });
        return Resp.ok_nodata;
    }

    /// Shows `s` (all of it is damaged). A 3D resource is the renderer's to show: the ring says
    /// which.
    fn setScanout(g: *Gpu, s: Scanout) void {
        g.scanout = s;
        const r3 = g.find3d(s.resource);
        // A command has room for its entries (process()); a reset's scanout goes with the reset.
        if (g.virgl) |v| if (v.reserve(5)) |p| {
            p[0..5].* = .{ if (r3 != null) s.resource else 0, s.rect.x, s.rect.y, s.rect.w, s.rect.h };
            v.commit(.scanout, 5);
        };
        const h = g.host orelse return;
        const d = h.display;
        d.acquire();
        defer d.release();
        d.virgl = @intFromBool(r3 != null);
        if (r3 != null) {
            d.enabled = 1;
            d.pixels = 0;
            d.width = s.rect.w;
            d.height = s.rect.h;
            d.stride = 0;
            d.dirty_x1 = 0;
        } else if (g.find(s.resource)) |r| {
            d.enabled = 1;
            d.pixels = @intCast(@as(u64, r.pixels) * unit + s.rect.y * r.stride() + @as(u64, s.rect.x) * 4);
            d.width = s.rect.w;
            d.height = s.rect.h;
            d.stride = @intCast(r.stride());
            d.dirty_x0 = 0;
            d.dirty_y0 = 0;
            d.dirty_x1 = s.rect.w;
            d.dirty_y1 = s.rect.h;
        } else {
            d.enabled = 0;
            d.dirty_x1 = 0;
        }
        d.changed();
    }

    fn flush(g: *Gpu, req: Request) u32 {
        var b: [20]u8 = undefined;
        if (!req.read(hdr_len, &b)) return Resp.err_unspec;
        const rect = Rect.read(b[0..16]);
        const id = le(b[16..20]);
        if (g.find3d(id)) |r| {
            if (r.blob or !rect.inside(r.width, r.height)) return Resp.err_invalid_parameter;
            if (g.scanout.resource == id) g.flush3d(rect);
            return Resp.ok_nodata;
        }
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        if (!rect.inside(r.width, r.height)) return Resp.err_invalid_parameter;
        const changed = &g.changed[g.slotOf(r)];
        if (g.scanout.resource == id) g.damage(changed.clip(rect));
        if (changed.within(rect)) changed.* = .{};
        return Resp.ok_nodata;
    }

    /// The scanout's 3D resource is ready to be shown: the renderer shows it once it has carried
    /// out what came before.
    fn flush3d(g: *Gpu, rect: Rect) void {
        g.stats.flushes += 1;
        const v = g.virgl.?;
        const p = v.reserve(5) orelse unreachable;
        p[0..5].* = .{ g.scanout.resource, rect.x, rect.y, rect.w, rect.h };
        v.commit(.flush, 5);
        const h = g.host orelse return;
        h.display.acquire();
        defer h.display.release();
        h.display.flushes +%= 1;
        h.display.changed();
    }

    /// Adds `rect` (resource pixels) to the display's damage, as far as the scanout shows it.
    /// An empty `rect` (nothing changed) only counts the flush.
    fn damage(g: *Gpu, rect: Rect) void {
        g.stats.flushes += 1;
        const h = g.host orelse return;
        const s = g.scanout.rect;
        const x0 = @max(rect.x, s.x);
        const y0 = @max(rect.y, s.y);
        const x1 = @min(rect.x + rect.w, s.x + s.w);
        const y1 = @min(rect.y + rect.h, s.y + s.h);
        if (x0 >= x1 or y0 >= y1) return;
        const d = h.display;
        d.acquire();
        defer d.release();
        d.flushes +%= 1;
        if (d.dirty_x1 == 0) {
            d.dirty_x0 = x0 - s.x;
            d.dirty_y0 = y0 - s.y;
            d.dirty_x1 = x1 - s.x;
            d.dirty_y1 = y1 - s.y;
        } else {
            d.dirty_x0 = @min(d.dirty_x0, x0 - s.x);
            d.dirty_y0 = @min(d.dirty_y0, y0 - s.y);
            d.dirty_x1 = @max(d.dirty_x1, x1 - s.x);
            d.dirty_y1 = @max(d.dirty_y1, y1 - s.y);
        }
        d.changed();
    }

    fn transferCmd(g: *Gpu, req: Request) u32 {
        var b: [28]u8 = undefined;
        if (!req.read(hdr_len, &b)) return Resp.err_unspec;
        const rect = Rect.read(b[0..16]);
        const offset = std.mem.readInt(u64, b[16..24], .little);
        const id = le(b[24..28]);
        const r = g.find(id) orelse return Resp.err_invalid_resource_id;
        if (!r.has_backing) return Resp.err_unspec;
        if (!rect.inside(r.width, r.height)) return Resp.err_invalid_parameter;
        g.stats.transfers += 1;
        g.stats.transfer_bytes += @as(u64, rect.w) * rect.h * 4;
        g.transfer(r, rect, offset);
        return Resp.ok_nodata;
    }

    /// Copies `rect` of resource `r` from its backing into its pixels, converted to RGBA: row y of
    /// the rectangle starts at `offset` + y * stride of the backing (as Linux and QEMU count). What
    /// lies beyond the backing (for an offset near 2^64 too) stays as it was. Notes the pixels that
    /// changed (`changed`), a piece of a row at a time.
    pub fn transfer(g: *Gpu, r: *const Resource, rect: Rect, offset: u64) void {
        const table = g.entries(r) orelse return;
        const pixels = g.pool(r.pixels, r.stride() * r.height).?;
        var backing: Backing = .{ .entries = table, .ram = g.transport.mem.ram };
        const changed = &g.changed[g.slotOf(r)];
        const piece = 1024;
        var buf: [piece]u32 = undefined;
        for (0..rect.h) |y| {
            const row_at = (rect.y + y) * r.stride();
            var x: u32 = 0;
            while (x < rect.w) : (x += piece) {
                const wanted = buf[0..@min(piece, rect.w - x)];
                const n = backing.copy(offset +| (y * r.stride() + @as(u64, x) * 4), std.mem.sliceAsBytes(wanted)) / 4;
                const at: usize = @intCast(row_at + @as(u64, rect.x + x) * 4);
                const old: []u32 = @alignCast(std.mem.bytesAsSlice(u32, pixels[at..][0 .. n * 4]));
                const new = buf[0..n];
                convert(r.format, new);
                const first = std.mem.indexOfDiff(u32, old, new) orelse continue;
                var last = n;
                while (old[last - 1] == new[last - 1]) last -= 1;
                @memcpy(old[first..last], new[first..last]);
                const x0 = rect.x + x;
                changed.add(x0 + @as(u32, @intCast(first)), @intCast(rect.y + y), x0 + @as(u32, @intCast(last)), @intCast(rect.y + y + 1));
            }
        }
    }

    /// One cursor command (no reply).
    fn cursorCommand(g: *Gpu, req: Request) u32 {
        // struct virtio_gpu_update_cursor: the header, pos (scanout, x, y, padding), resource,
        // hotspot.
        var b: [hdr_len + 32]u8 = undefined;
        if (!req.read(0, &b)) return 0;
        const kind = le(b[0..4]);
        const x: i32 = @bitCast(le(b[28..32]));
        const y: i32 = @bitCast(le(b[32..36]));
        switch (kind) {
            Cmd.update_cursor => {
                g.stats.cursor_updates += 1;
                const id = le(b[40..44]);
                const r = g.find(id);
                g.cursor = .{ .resource = if (r != null) id else 0, .x = x, .y = y, .hot_x = le(b[44..48]), .hot_y = le(b[48..52]) };
                const h = g.host orelse return 0;
                const d = h.display;
                d.acquire();
                defer d.release();
                if (r) |res| {
                    // The top-left 64 x 64 pixels of the resource. Linux's cursors are ARGB in
                    // resources it makes XRGB (all its dumb buffers): from the backing (the guest
                    // transferred it just before), with the alpha the X format's pixels have.
                    @memset(&d.cursor, 0);
                    const w: usize = @min(res.width, cursor_size);
                    const stride: usize = @intCast(res.stride());
                    const table = g.entries(res);
                    var backing: Backing = .{ .entries = table orelse &.{}, .ram = g.transport.mem.ram };
                    for (0..@min(res.height, cursor_size)) |row| {
                        const out = d.cursor[row * cursor_size * 4 ..][0 .. w * 4];
                        if (table != null) {
                            _ = backing.copy(row * stride, out);
                            convert(withAlpha(res.format), @alignCast(std.mem.bytesAsSlice(u32, out)));
                        } else @memcpy(out, g.pool(res.pixels, res.stride() * res.height).?[row * stride ..][0 .. w * 4]);
                    }
                    d.cursor_serial +%= 1;
                }
                d.cursor_visible = @intFromBool(r != null);
                d.cursor_x = x;
                d.cursor_y = y;
                d.hot_x = g.cursor.hot_x;
                d.hot_y = g.cursor.hot_y;
                d.changed();
            },
            Cmd.move_cursor => {
                g.cursor.x = x;
                g.cursor.y = y;
                const h = g.host orelse return 0;
                const d = h.display;
                d.acquire();
                defer d.release();
                d.cursor_x = x;
                d.cursor_y = y;
                d.changed();
            },
            else => {},
        }
        return 0;
    }

    fn config(ctx: *anyopaque, offset: u32) u8 {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        // struct virtio_gpu_config: events_read, events_clear, num_scanouts, num_capsets.
        var c: [16]u8 = @splat(0);
        std.mem.writeInt(u32, c[0..4], g.events, .little);
        std.mem.writeInt(u32, c[8..12], 1, .little);
        // num_capsets: VIRGL and VIRGL2, VENUS (`virgl.Kinds`).
        if (g.virgl) |v| {
            var ids: [3]u32 = undefined;
            std.mem.writeInt(u32, c[12..16], @intCast(v.capsets(&ids).len), .little);
        }
        return if (offset < c.len) c[offset] else 0;
    }

    fn configWrite(ctx: *anyopaque, offset: u32, value: u8) void {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        // events_clear.
        if (offset >= 4 and offset < 8) g.events &= ~(@as(u32, value) << @intCast(8 * (offset - 4)));
        if (g.rearm and g.events & event_display == 0) {
            g.rearm = false;
            g.events |= event_display;
            g.transport.configChanged();
        }
    }

    fn resetBackend(ctx: *anyopaque) void {
        const g: *Gpu = @ptrCast(@alignCast(ctx));
        if (g.virgl) |v| v.reset();
        g.resources = @splat(.{});
        g.used = @splat(0);
        g.events = 0;
        g.cursor = .{};
        g.replug = .none;
        g.rearm = false;
        g.setScanout(.{});
        const h = g.host orelse return;
        h.display.acquire();
        defer h.display.release();
        h.display.cursor_visible = 0;
        h.display.changed();
    }
};

// The 3D commands (virgl.zig). Each checks what it can and hands the rest to the renderer.

/// struct virtio_gpu_get_capset_info: the capset's index; the reply: its id, its version (the
/// highest: VIRGL 1, VIRGL2 2, VENUS 0) and its size.
fn capsetInfo(v: *const virgl.Virgl, req: Request, out: []u8) u32 {
    const index = req.int(hdr_len) orelse return Resp.err_unspec;
    var ids: [3]u32 = undefined;
    const list = v.capsets(&ids);
    if (index >= list.len) return Resp.err_invalid_parameter;
    const id = list[index];
    std.mem.writeInt(u32, out[0..4], id, .little);
    std.mem.writeInt(u32, out[4..8], if (id == virgl.capset_venus) 0 else id, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(virgl.capset(id).?.len), .little);
    return virgl.Resp.ok_capset_info;
}

/// struct virtio_gpu_get_capset: id, version; the reply: the capset's bytes.
fn getCapset(v: *const virgl.Virgl, req: Request, out: []u8, len: *usize) u32 {
    const id = req.int(hdr_len) orelse return Resp.err_unspec;
    if (!v.offers(id)) return Resp.err_invalid_parameter;
    const bytes = virgl.capset(id) orelse return Resp.err_invalid_parameter;
    @memcpy(out[0..bytes.len], bytes);
    len.* = hdr_len + bytes.len;
    return virgl.Resp.ok_capset;
}

/// struct virtio_gpu_ctx_create: nlen, context_init (VIRTIO_GPU_F_CONTEXT_INIT: the capset in its
/// low byte, 0 for virgl), the debug name (not needed); the header has the context's id.
fn ctxCreate(v: *virgl.Virgl, req: Request, ctx: u32) u32 {
    const init = req.int(hdr_len + 4) orelse return Resp.err_unspec;
    const capset_id: u32 = switch (init & 0xff) {
        0, virgl.capset_virgl, virgl.capset_virgl2 => virgl.capset_virgl2,
        else => |c| c,
    };
    if (!v.offers(capset_id)) return Resp.err_invalid_parameter;
    if (!v.addContext(ctx, capset_id)) return if (ctx == 0 or v.hasContext(ctx)) virgl.Resp.err_invalid_context_id else Resp.err_out_of_memory;
    const p = v.reserve(2) orelse unreachable;
    p[0..2].* = .{ ctx, capset_id };
    v.commit(.ctx_create, 2);
    return Resp.ok_nodata;
}

fn ctxDestroy(v: *virgl.Virgl, ctx: u32) u32 {
    if (!v.removeContext(ctx)) return virgl.Resp.err_invalid_context_id;
    const p = v.reserve(1) orelse unreachable;
    p[0] = ctx;
    v.commit(.ctx_destroy, 1);
    return Resp.ok_nodata;
}

/// struct virtio_gpu_ctx_resource: the resource the context may use (or no longer).
/// Linux attaches every buffer a process opens, 2D ones (dumb buffers) too: those the renderer
/// doesn't know.
fn ctxResource(g: *Gpu, v: *virgl.Virgl, req: Request, ctx: u32, op: virgl.Op) u32 {
    const id = req.int(hdr_len) orelse return Resp.err_unspec;
    if (!v.hasContext(ctx)) return virgl.Resp.err_invalid_context_id;
    if (v.find(id) == null) return if (g.find(id) != null) Resp.ok_nodata else Resp.err_invalid_resource_id;
    const p = v.reserve(2) orelse unreachable;
    p[0..2].* = .{ ctx, id };
    v.commit(op, 2);
    return Resp.ok_nodata;
}

/// struct virtio_gpu_resource_create_3d: id, target, format, bind, width, height, depth,
/// array_size, last_level, nr_samples, flags.
fn create3dFields(req: Request) ?[11]u32 {
    var b: [44]u8 = undefined;
    if (!req.read(hdr_len, &b)) return null;
    var f: [11]u32 = undefined;
    for (&f, 0..) |*x, i| x.* = le(b[4 * i ..][0..4]);
    return f;
}

fn transfer3d(v: *virgl.Virgl, req: Request, ctx: u32, op: virgl.Op) u32 {
    // struct virtio_gpu_transfer_host_3d: box (x, y, z, w, h, d), offset (u64), resource, level,
    // stride, layer_stride.
    var b: [48]u8 = undefined;
    if (!req.read(hdr_len, &b)) return Resp.err_unspec;
    var box: [6]u32 = undefined;
    for (&box, 0..) |*x, i| x.* = le(b[4 * i ..][0..4]);
    const offset = std.mem.readInt(u64, b[24..32], .little);
    const id = le(b[32..36]);
    const r = v.find(id) orelse return Resp.err_invalid_resource_id;
    if (!r.has_backing) return Resp.err_unspec;
    v.stats.transfers += 1;
    const p = v.reserve(13) orelse unreachable;
    p[0..13].* = .{ ctx, id, le(b[36..40]), le(b[40..44]), le(b[44..48]), box[0], box[1], box[2], box[3], box[4], box[5], @truncate(offset), @truncate(offset >> 32) };
    v.commit(op, 13);
    return Resp.ok_nodata;
}

/// struct virtio_gpu_cmd_submit: the size, then the command stream. A venus context's says which
/// ring its fence is on (if it has one).
fn submit3d(v: *virgl.Virgl, req: Request, ctx: u32, flags: u32, ring_idx: u8) u32 {
    const size = req.int(hdr_len) orelse return Resp.err_unspec;
    if (!v.hasContext(ctx)) return virgl.Resp.err_invalid_context_id;
    if (size % 4 != 0 or size > virgl.max_submit) return Resp.err_invalid_parameter;
    const venus = v.capsetOf(ctx) == virgl.capset_venus;
    const on_ring = flags & flag_fence != 0 and flags & virgl.flag_info_ring_idx != 0;
    if (on_ring and ring_idx >= virgl.max_rings) return Resp.err_invalid_parameter;
    const head: u32 = if (venus) 3 else 2;
    const words = size / 4;
    const p = v.reserve(head + words) orelse unreachable;
    if (!req.read(hdr_len + 8, std.mem.sliceAsBytes(p[head..][0..words]))) return Resp.err_unspec;
    p[0..2].* = .{ ctx, size };
    if (venus) p[2] = if (on_ring) @as(u32, ring_idx) + 1 else 0;
    v.stats.submits += 1;
    v.stats.submit_bytes += size;
    v.commit(if (venus) .venus_submit else .submit, head + words);
    return Resp.ok_nodata;
}

/// struct virtio_gpu_resource_create_blob: resource_id, blob_mem, blob_flags, nr_entries, blob_id
/// (u64), size (u64), then the entries (none: only HOST3D blobs, of a venus context, the
/// renderer's memory).
fn createBlob(g: *Gpu, v: *virgl.Virgl, req: Request, ctx: u32) u32 {
    var b: [32]u8 = undefined;
    if (!req.read(hdr_len, &b)) return Resp.err_unspec;
    const id = le(b[0..4]);
    const mem = le(b[4..8]);
    const blob_flags = le(b[8..12]);
    const blob_id = std.mem.readInt(u64, b[16..24], .little);
    const size = std.mem.readInt(u64, b[24..32], .little);
    if (!v.hasContext(ctx) or v.capsetOf(ctx) != virgl.capset_venus) return virgl.Resp.err_invalid_context_id;
    if (mem != virgl.blob_mem_host3d or le(b[12..16]) != 0) return Resp.err_invalid_parameter;
    if (blob_flags & ~@as(u32, 7) != 0) return Resp.err_invalid_parameter;
    // A mappable blob must fit in the window.
    if (size == 0 or size % virgl.blob_page != 0 or size > v.window_len) return Resp.err_invalid_parameter;
    if (id == 0 or g.exists(id)) return Resp.err_invalid_resource_id;
    const r = v.addResource(id, 0, 0, size) orelse return Resp.err_out_of_memory;
    r.blob = true;
    r.mappable = blob_flags & virgl.blob_flag_mappable != 0;
    const p = v.reserve(8) orelse unreachable;
    p[0..8].* = .{ ctx, id, mem, blob_flags, @truncate(blob_id), @truncate(blob_id >> 32), @truncate(size), @truncate(size >> 32) };
    v.commit(.resource_create_blob, 8);
    return Resp.ok_nodata;
}

/// struct virtio_gpu_resource_map_blob: resource_id, padding, offset (u64, in the window); the
/// reply: map_info. It waits until the renderer has the blob's bytes in the window.
fn mapBlob(v: *virgl.Virgl, req: Request, out: []u8, held: *bool) u32 {
    var b: [16]u8 = undefined;
    if (!req.read(hdr_len, &b)) return Resp.err_unspec;
    const id = le(b[0..4]);
    const offset = std.mem.readInt(u64, b[8..16], .little);
    const r = v.find(id) orelse return Resp.err_invalid_resource_id;
    if (!r.blob or !r.mappable or r.mapped) return Resp.err_invalid_parameter;
    if (offset % virgl.blob_page != 0 or offset > v.window_len or v.window_len - offset < r.bytes) return Resp.err_invalid_parameter;
    if (!v.windowFree(offset, r.bytes)) return Resp.err_invalid_parameter;
    r.mapped = true;
    r.offset = offset;
    const p = v.reserve(3) orelse unreachable;
    p[0..3].* = .{ id, @truncate(offset), @truncate(offset >> 32) };
    v.commit(.map_blob, 3);
    std.mem.writeInt(u32, out[0..4], virgl.map_cache_cached, .little);
    held.* = true;
    return virgl.Resp.ok_map_info;
}

/// struct virtio_gpu_resource_unmap_blob: resource_id, padding.
fn unmapBlob(v: *virgl.Virgl, req: Request) u32 {
    const id = req.int(hdr_len) orelse return Resp.err_unspec;
    const r = v.find(id) orelse return Resp.err_invalid_resource_id;
    if (!r.mapped) return Resp.err_invalid_parameter;
    r.mapped = false;
    const p = v.reserve(1) orelse unreachable;
    p[0] = id;
    v.commit(.unmap_blob, 1);
    return Resp.ok_nodata;
}

/// RESOURCE_ATTACH_BACKING of a 3D resource: the entries go to the renderer, checked to lie in RAM.
fn attachBacking3d(v: *virgl.Virgl, r: *virgl.Resource, req: Request, n: u32) u32 {
    if (r.blob or r.has_backing or n == 0 or n > max_entries) return Resp.err_unspec;
    const p = v.reserve(2 + 3 * n) orelse unreachable;
    var i: u32 = 0;
    while (i < n) {
        var buf: [64 * 16]u8 = undefined;
        const k: u32 = @min(64, n - i);
        if (!req.read(hdr_len + 8 + 16 * @as(u64, i), buf[0 .. 16 * k])) return Resp.err_unspec;
        for (0..k) |j| {
            const e = buf[16 * j ..][0..16];
            const addr = std.mem.readInt(u64, e[0..8], .little);
            const len = le(e[8..12]);
            const offset = req.mem.offset(addr, len) orelse return Resp.err_unspec;
            p[2 + 3 * (i + j) ..][0..3].* = .{ @truncate(offset), @truncate(offset >> 32), len };
        }
        i += k;
    }
    p[0..2].* = .{ r.id, n };
    r.has_backing = true;
    v.commit(.attach_backing, 2 + 3 * n);
    return Resp.ok_nodata;
}

/// An EDID 1.4 base block for a monitor whose preferred (and native) mode is `width` x `height` at
/// 60 Hz: digital, sRGB, 96 dpi, the established 640x480, 800x600 and 1024x768 and a few standard
/// modes, range limits (so the guest may infer more modes, as it would without an EDID), the name
/// "wasm-vm". The timing's blanking is CVT reduced blanking's horizontal one with a vertical one of
/// at least 460 us.
pub fn edid(width: u32, height: u32) [edid_len]u8 {
    var e: [edid_len]u8 = @splat(0);
    e[0..8].* = .{ 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 };
    // Manufacturer "WVM" (5-bit letters), product 1, serial 0, made in 2026 (week unknown).
    const id: u16 = ('W' - '@') << 10 | ('V' - '@') << 5 | ('M' - '@');
    std.mem.writeInt(u16, e[8..10], id, .big);
    std.mem.writeInt(u16, e[10..12], 1, .little);
    e[17] = 2026 - 1990;
    e[18] = 1;
    e[19] = 4;
    // Digital, 8 bits a colour, DisplayPort; the size in cm; gamma 2.2; sRGB, the preferred
    // timing is native, continuous frequency (the range limits below).
    e[20] = 0xa5;
    const mm = [2]u32{ width * 254 / 960, height * 254 / 960 };
    e[21] = @intCast((mm[0] + 5) / 10);
    e[22] = @intCast((mm[1] + 5) / 10);
    e[23] = 120;
    e[24] = 0x07;
    // sRGB's chromaticity (red, green, blue, white x and y, in 1024ths).
    const c = [8]u32{ 655, 338, 307, 614, 154, 61, 320, 337 };
    e[25] = @intCast((c[0] & 3) << 6 | (c[1] & 3) << 4 | (c[2] & 3) << 2 | (c[3] & 3));
    e[26] = @intCast((c[4] & 3) << 6 | (c[5] & 3) << 4 | (c[6] & 3) << 2 | (c[7] & 3));
    for (c, 0..) |v, i| e[27 + i] = @intCast(v >> 2);
    // Established timings: 640x480, 800x600 and 1024x768 at 60 Hz.
    e[35] = 0x21;
    e[36] = 0x08;
    // Standard timings ((width / 8 - 31), aspect << 6 | (refresh - 60)): 1280x800, 1280x1024,
    // 1440x900, 1600x900, 1600x1200, 1680x1050, 1920x1080, 1920x1200, all at 60 Hz.
    const std_modes = [8][2]u8{ .{ 129, 0x00 }, .{ 129, 0x80 }, .{ 149, 0x00 }, .{ 169, 0xc0 }, .{ 169, 0x40 }, .{ 179, 0x00 }, .{ 209, 0xc0 }, .{ 209, 0x00 } };
    for (std_modes, 0..) |m, i| e[38 + 2 * i ..][0..2].* = m;
    // The preferred timing.
    const t = e[54..72];
    const hfront = 48;
    const hsync = 32;
    const hblank = 160;
    const vfront = 3;
    const vsync = 6;
    // vblank / (60 * (height + vblank)) s >= 460 us.
    const vblank = @max(vfront + vsync + 6, (height * 27_600 + 972_399) / 972_400);
    const clock = (@as(u64, width + hblank) * (height + vblank) * 60 + 5_000) / 10_000;
    std.mem.writeInt(u16, t[0..2], @intCast(clock), .little);
    t[2] = @truncate(width);
    t[3] = @truncate(hblank);
    t[4] = @intCast((width >> 8) << 4 | (hblank >> 8));
    t[5] = @truncate(height);
    t[6] = @truncate(vblank);
    t[7] = @intCast((height >> 8) << 4 | (vblank >> 8));
    t[8] = hfront;
    t[9] = hsync;
    t[10] = vfront << 4 | vsync;
    t[11] = 0;
    t[12] = @truncate(mm[0]);
    t[13] = @truncate(mm[1]);
    t[14] = @intCast((mm[0] >> 8) << 4 | (mm[1] >> 8));
    // Digital separate sync, +hsync, -vsync (as CVT reduced blanking).
    t[17] = 0x1a;
    // Range limits: 50-75 Hz, 30-150 kHz, 300 MHz at most (the preferred timing's, if that has more:
    // 3840x2160's is 533 MHz), no timing formula.
    const clock_max: u8 = @intCast(@max(30, (clock + 999) / 1000));
    e[72..90].* = .{ 0, 0, 0, 0xfd, 0, 50, 75, 30, 150, clock_max, 0x01, 0x0a, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20 };
    // The name.
    e[90..108].* = .{ 0, 0, 0, 0xfc, 0, 'w', 'a', 's', 'm', '-', 'v', 'm', 0x0a, 0x20, 0x20, 0x20, 0x20, 0x20 };
    // A dummy descriptor.
    e[111] = 0x10;
    var sum: u8 = 0;
    for (e[0..127]) |b| sum +%= b;
    e[127] = 0 -% sum;
    return e;
}

/// Reads a backing front to back (rows come in order, so the walk goes on from where it was).
const Backing = struct {
    entries: []const Entry,
    ram: []const u8,
    /// The entry the last copy ended in, and where it starts in the backing.
    i: usize = 0,
    start: u64 = 0,

    /// Copies the bytes from `from` on to `out`; how many there were (fewer at the backing's end).
    fn copy(b: *Backing, from: u64, out: []u8) usize {
        if (from < b.start) {
            b.i = 0;
            b.start = 0;
        }
        var at = from;
        var done: usize = 0;
        while (done < out.len and b.i < b.entries.len) {
            const e = b.entries[b.i];
            if (at >= b.start + e.len) {
                b.start += e.len;
                b.i += 1;
                continue;
            }
            const in = at - b.start;
            const n: usize = @intCast(@min(e.len - in, out.len - done));
            @memcpy(out[done..][0..n], b.ram[@intCast(e.offset + in)..][0..n]);
            done += n;
            at += n;
        }
        return done;
    }
};

/// Turns pixels of `format` into RGBA (alpha 255 for the X formats), in place.
pub fn convert(format: Format, px: []u32) void {
    switch (format) {
        inline else => |f| {
            const V = @Vector(8, u32);
            var i: usize = 0;
            while (i + 8 <= px.len) : (i += 8) px[i..][0..8].* = pixel(f, V, px[i..][0..8].*);
            while (i < px.len) : (i += 1) px[i] = pixel(f, u32, px[i]);
        },
    }
}

/// The format with alpha where `f` has an unused byte.
fn withAlpha(f: Format) Format {
    return switch (f) {
        .b8g8r8x8 => .b8g8r8a8,
        .x8r8g8b8 => .a8r8g8b8,
        .x8b8g8r8 => .a8b8g8r8,
        .r8g8b8x8 => .r8g8b8a8,
        else => f,
    };
}

/// A pixel (as a little-endian word: the first byte lowest) of format `f` as RGBA.
fn pixel(comptime f: Format, comptime T: type, v: T) T {
    const k = struct {
        fn c(x: u32) T {
            return if (T == u32) x else @splat(x);
        }
        fn shr(x: T, comptime n: u5) T {
            return if (T == u32) x >> n else x >> @as(@Vector(8, u5), @splat(n));
        }
        fn shl(x: T, comptime n: u5) T {
            return if (T == u32) x << n else x << @as(@Vector(8, u5), @splat(n));
        }
    };
    const c = k.c;
    const alpha = c(0xff00_0000);
    return switch (f) {
        // B G R A: swap the first and third bytes.
        .b8g8r8a8 => (v & c(0xff00_ff00)) | (k.shr(v, 16) & c(0xff)) | k.shl(v & c(0xff), 16),
        .b8g8r8x8 => (v & c(0x0000_ff00)) | (k.shr(v, 16) & c(0xff)) | k.shl(v & c(0xff), 16) | alpha,
        // A R G B: one byte down.
        .a8r8g8b8 => k.shr(v, 8) | k.shl(v, 24),
        .x8r8g8b8 => k.shr(v, 8) | alpha,
        // A B G R: all bytes reversed.
        .a8b8g8r8 => @byteSwap(v),
        .x8b8g8r8 => @byteSwap(v) | alpha,
        .r8g8b8a8 => v,
        .r8g8b8x8 => v | alpha,
    };
}

/// A chain: its readable part is the command, its writable part the reply.
const Request = struct {
    mem: *const queue.Memory,
    chain: []const queue.Desc,

    /// Copies the readable bytes [at, at + out.len) into `out`; false if the command is shorter.
    fn read(r: Request, at: u64, out: []u8) bool {
        var pieces: [max_descs]queue.Piece = undefined;
        const ps = Queue.slice(r.mem, r.chain, false, at, out.len, &pieces) orelse return false;
        var done: usize = 0;
        for (ps) |p| {
            @memcpy(out[done..][0..p.len], r.mem.ram[@intCast(p.offset)..][0..p.len]);
            done += p.len;
        }
        return true;
    }

    fn int(r: Request, at: u64) ?u32 {
        var b: [4]u8 = undefined;
        if (!r.read(at, &b)) return null;
        return le(&b);
    }

    /// Writes `bytes` (as much as fits) into the writable part; returns how many it wrote.
    fn reply(r: Request, bytes: []const u8) u32 {
        var done: usize = 0;
        for (r.chain) |d| {
            if (!d.write) continue;
            if (done == bytes.len) break;
            const n = @min(d.len, bytes.len - done);
            const off = r.mem.offset(d.addr, n) orelse break;
            @memcpy(r.mem.ram[@intCast(off)..][0..n], bytes[done..][0..n]);
            r.mem.wrote(off, n);
            done += n;
        }
        return @intCast(done);
    }
};

fn le(b: *const [4]u8) u32 {
    return std.mem.readInt(u32, b, .little);
}

/// The driver's side for the tests: the control queue and the cursor queue in a `TestRam`, one
/// chain at a time (command, optional data, reply).
const TestDriver = struct {
    ram: *queue.TestRam,
    gpu: *Gpu,
    out: [512]u8 = undefined,

    const base = 0x4000_0000;
    const cmd_at = base + 0x3000;
    const data_at = base + 0x3800;
    const reply_at = base + 0x4000;
    /// Where the tests put backings.
    const backing_at = base + 0x5000;

    fn init(ram: *queue.TestRam, g: *Gpu) TestDriver {
        const t = &g.transport;
        t.regs.status = mmio.status_driver_ok;
        t.regs.driver_features = mmio.f_version_1;
        t.regs.queues[control_queue] = .{ .num = 8, .ready = true, .desc = base + 0x1000, .driver = base + 0x1800, .device = base + 0x1c00 };
        t.regs.queues[cursor_queue] = .{ .num = 8, .ready = true, .desc = base + 0x2000, .driver = base + 0x2800, .device = base + 0x2c00 };
        return .{ .ram = ram, .gpu = g };
    }

    /// Sends a command on queue `qi`, with `data` as a second readable buffer; returns the reply.
    fn send(d: *TestDriver, qi: u32, command: []const u8, data: []const u8) []const u8 {
        const t = &d.gpu.transport;
        const q = &t.regs.queues[qi];
        const m = d.ram.memory();
        @memcpy(d.ram.bytes[cmd_at - base ..][0..command.len], command);
        @memcpy(d.ram.bytes[data_at - base ..][0..data.len], data);
        @memset(d.ram.bytes[reply_at - base ..][0..display_info_len], 0xee);
        const reply_len: u32 = if (qi == cursor_queue) 0 else display_info_len;
        var i: u16 = 0;
        d.ram.desc(q.desc, i, cmd_at, @intCast(command.len), if (data.len > 0 or reply_len > 0) queue.test_flags.next else 0, i + 1);
        i += 1;
        if (data.len > 0) {
            d.ram.desc(q.desc, i, data_at, @intCast(data.len), if (reply_len > 0) queue.test_flags.next else 0, i + 1);
            i += 1;
        }
        if (reply_len > 0) d.ram.desc(q.desc, i, reply_at, reply_len, queue.test_flags.write, 0);
        d.ram.offer(q, 0);
        const used = m.read(u16, q.device + 2).?;
        const dev = d.gpu.device(0x0a00_0000);
        dev.write(dev.ctx, 0, 0x050, .b32, qi);
        std.debug.assert(m.read(u16, q.device + 2).? == used +% 1);
        const len = m.read(u32, q.device + 4 + 8 * @as(u64, used % q.num) + 4).?;
        @memcpy(d.out[0..len], d.ram.bytes[reply_at - base ..][0..len]);
        return d.out[0..len];
    }

    /// A control command of `kind` with the u32 fields `body` after the header; returns the
    /// reply's type.
    fn cmd(d: *TestDriver, kind: u32, body: []const u32) u32 {
        return d.cmdData(kind, body, &.{});
    }

    fn cmdData(d: *TestDriver, kind: u32, body: []const u32, data: []const u8) u32 {
        var b: [hdr_len + 64]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], kind, .little);
        for (body, 0..) |v, i| std.mem.writeInt(u32, b[hdr_len + 4 * i ..][0..4], v, .little);
        const reply = d.send(control_queue, b[0 .. hdr_len + 4 * body.len], data);
        return std.mem.readInt(u32, reply[0..4], .little);
    }

    /// RESOURCE_ATTACH_BACKING with the (guest address, length) entries.
    fn attach(d: *TestDriver, id: u32, ents: []const [2]u64) u32 {
        var data: [16 * 8]u8 = @splat(0);
        for (ents, 0..) |e, i| {
            std.mem.writeInt(u64, data[16 * i ..][0..8], e[0], .little);
            std.mem.writeInt(u32, data[16 * i + 8 ..][0..4], @intCast(e[1]), .little);
        }
        return d.cmdData(Cmd.resource_attach_backing, &.{ id, @intCast(ents.len) }, data[0 .. 16 * ents.len]);
    }

    fn cursor(d: *TestDriver, kind: u32, x: u32, y: u32, id: u32, hot_x: u32, hot_y: u32) void {
        var b: [hdr_len + 32]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], kind, .little);
        for ([_]u32{ 0, x, y, 0, id, hot_x, hot_y, 0 }, 0..) |v, i| std.mem.writeInt(u32, b[hdr_len + 4 * i ..][0..4], v, .little);
        _ = d.send(cursor_queue, &b, &.{});
    }
};

/// A test pixel in the backing: B, G, R, X bytes.
fn testPixel(i: u8) [4]u8 {
    return .{ i, 0x10 + i, 0x20 + i, 0x77 };
}

fn setup(ram: *queue.TestRam, gic: *Gic, g: *Gpu, display: *Display, pool: []u8, units: u32) TestDriver {
    ram.* = .{};
    g.init(ram.memory(), gic, 48);
    display.* = .{};
    g.attach(default_width, default_height, units, if (pool.len > 0) .{ .pool = pool, .display = display } else null);
    return .init(ram, g);
}

test "Gpu: display info, resources, backing, transfers, scanout and damage" {
    const gpa = std.testing.allocator;
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    const words = try gpa.alloc(u32, 64 * unit / 4);
    defer gpa.free(words);
    const pool = std.mem.sliceAsBytes(words);
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var d = setup(ram, &gic, &g, &display, pool, 64);
    const B = TestDriver.backing_at;

    // GET_DISPLAY_INFO: scanout 0 is the mode, enabled; the others are off.
    var hdr: [hdr_len]u8 = @splat(0);
    std.mem.writeInt(u32, hdr[0..4], Cmd.get_display_info, .little);
    const info = d.send(control_queue, &hdr, &.{});
    try std.testing.expectEqual(display_info_len, info.len);
    try std.testing.expectEqual(Resp.ok_display_info, std.mem.readInt(u32, info[0..4], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0, 4, 0, 0, 0, 3, 0, 0, 1, 0, 0, 0 }, info[hdr_len + 8 ..][0..12]);
    try std.testing.expect(std.mem.allEqual(u8, info[hdr_len + 24 ..], 0));
    try std.testing.expectEqual(0, std.mem.readInt(u32, info[4..8], .little));
    // The configuration: no events, one scanout, no capsets.
    const dev = g.device(0x0a00_0000);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 0x100, .b32));
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, 0x108, .b32));
    try std.testing.expectEqual(device_id, dev.read(dev.ctx, 0, 0x008, .b32));

    // RESOURCE_CREATE_2D: id, format, width, height.
    const fmt = @intFromEnum(Format.b8g8r8x8);
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_create_2d, &.{ 1, fmt, 4, 3 }));
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.cmd(Cmd.resource_create_2d, &.{ 1, fmt, 4, 3 }));
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.cmd(Cmd.resource_create_2d, &.{ 0, fmt, 4, 3 }));
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.resource_create_2d, &.{ 2, 5, 4, 3 }));
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.resource_create_2d, &.{ 2, fmt, 0, 3 }));
    // 1000 x 1000 doesn't fit a pool of 64 units.
    try std.testing.expectEqual(Resp.err_out_of_memory, d.cmd(Cmd.resource_create_2d, &.{ 2, fmt, 1000, 1000 }));
    try std.testing.expectEqual(1, g.count());
    try std.testing.expectEqual(1, g.unitsUsed());

    // A transfer needs a backing.
    try std.testing.expectEqual(Resp.err_unspec, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    // The backing in two pieces: 20 bytes (5 pixels) and 28 bytes (7 pixels), so rows 0 and 1
    // cross from one to the other.
    for (0..12) |i| {
        const at: u64 = if (i < 5) B + 4 * i else B + 0x1000 + 4 * (i - 5);
        @memcpy(ram.bytes[at - TestDriver.base ..][0..4], &testPixel(@intCast(i)));
    }
    try std.testing.expectEqual(Resp.ok_nodata, d.attach(1, &.{ .{ B, 20 }, .{ B + 0x1000, 28 } }));
    try std.testing.expectEqual(Resp.err_unspec, d.attach(1, &.{.{ B, 20 }}));
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.attach(7, &.{.{ B, 20 }}));
    // An entry outside RAM.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_create_2d, &.{ 3, fmt, 2, 2 }));
    try std.testing.expectEqual(Resp.err_unspec, d.attach(3, &.{.{ 0x1000, 16 }}));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_unref, &.{3}));
    // A backing of 72 entries of a pixel each (read in pieces of 64), for a 9 x 8 resource.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_create_2d, &.{ 3, fmt, 9, 8 }));
    var many: [72][2]u64 = undefined;
    for (&many, 0..) |*e, i| e.* = .{ B + 0x2000 + 8 * i, 4 };
    var data: [72 * 16]u8 = @splat(0);
    for (many, 0..) |e, i| {
        std.mem.writeInt(u64, data[16 * i ..][0..8], e[0], .little);
        std.mem.writeInt(u32, data[16 * i + 8 ..][0..4], @intCast(e[1]), .little);
        @memcpy(ram.bytes[e[0] - TestDriver.base ..][0..4], &testPixel(@intCast(i)));
    }
    try std.testing.expectEqual(Resp.ok_nodata, d.cmdData(Cmd.resource_attach_backing, &.{ 3, 72 }, &data));
    try std.testing.expectEqual(72 * 4, g.find(3).?.backing_len);
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 9, 8, 0, 0, 3 }));
    const r3 = g.find(3).?;
    try std.testing.expectEqualSlices(u8, &.{ 0x20 + 71, 0x10 + 71, 71, 0xff }, pool[r3.pixels * unit + 71 * 4 ..][0..4]);
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_unref, &.{3}));

    // TRANSFER_TO_HOST_2D of everything: rect, offset (u64), resource. RGBA in the pool.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    const r = g.find(1).?;
    const px = pool[r.pixels * unit ..][0 .. 4 * 3 * 4];
    for (0..12) |i| {
        const b: u8 = @intCast(i);
        try std.testing.expectEqualSlices(u8, &.{ 0x20 + b, 0x10 + b, b, 0xff }, px[4 * i ..][0..4]);
    }
    // A rectangle: (1, 1) to (3, 3), at offset y * stride + x * 4, after the guest changed the
    // backing everywhere. Only those four pixels change.
    for (0..12) |i| {
        const at: u64 = if (i < 5) B + 4 * i else B + 0x1000 + 4 * (i - 5);
        @memcpy(ram.bytes[at - TestDriver.base ..][0..4], &testPixel(@intCast(0x40 + i)));
    }
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 1, 1, 2, 2, 16 + 4, 0, 1 }));
    for (0..12) |i| {
        const x = i % 4;
        const y = i / 4;
        const b: u8 = @intCast(if (x >= 1 and x < 3 and y >= 1) 0x40 + i else i);
        try std.testing.expectEqualSlices(u8, &.{ 0x20 + b, 0x10 + b, b, 0xff }, px[4 * i ..][0..4]);
    }
    try std.testing.expectEqual(3, g.stats.transfers);
    try std.testing.expectEqual((72 + 12 + 4) * 4, g.stats.transfer_bytes);
    // Rectangles outside the resource, a resource that isn't there.
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.transfer_to_host_2d, &.{ 3, 0, 2, 1, 0, 0, 1 }));
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 0, 1, 0, 0, 1 }));
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 1, 1, 0, 0, 9 }));

    // Offsets beyond the backing, up to the last ones: the pixels stay.
    var before: [4 * 3 * 4]u8 = undefined;
    @memcpy(&before, px);
    for ([_]u32{ 0xffff_ffff, 0xffff_fff0, 0xffff_f000 }) |low| {
        try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, low, 0xffff_ffff, 1 }));
        try std.testing.expectEqualSlices(u8, &before, px);
    }

    // SET_SCANOUT: rect, scanout, resource. The page sees all of it damaged.
    try std.testing.expectEqual(Resp.err_invalid_scanout_id, d.cmd(Cmd.set_scanout, &.{ 0, 0, 4, 3, 1, 1 }));
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.set_scanout, &.{ 0, 0, 5, 3, 0, 1 }));
    const serial = display.serial;
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.set_scanout, &.{ 0, 0, 4, 3, 0, 1 }));
    try std.testing.expect(display.serial != serial);
    try std.testing.expectEqual(1, display.enabled);
    try std.testing.expectEqual(r.pixels * unit, display.pixels);
    try std.testing.expectEqual(.{ 4, 3, 16 }, .{ display.width, display.height, display.stride });
    try std.testing.expectEqual(.{ 0, 0, 4, 3 }, .{ display.dirty_x0, display.dirty_y0, display.dirty_x1, display.dirty_y1 });
    // The page took the damage; flushes add theirs up (the bounding box).
    display.dirty_x1 = 0;
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 1, 1, 2, 1, 1 }));
    try std.testing.expectEqual(.{ 1, 1, 3, 2 }, .{ display.dirty_x0, display.dirty_y0, display.dirty_x1, display.dirty_y1 });
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 2, 1, 1, 1 }));
    try std.testing.expectEqual(.{ 0, 1, 3, 3 }, .{ display.dirty_x0, display.dirty_y0, display.dirty_x1, display.dirty_y1 });
    try std.testing.expectEqual(Resp.err_invalid_parameter, d.cmd(Cmd.resource_flush, &.{ 0, 0, 5, 1, 1 }));
    try std.testing.expectEqual(2, display.flushes);
    // A scanout of part of the resource: the damage is in its coordinates, clipped to it.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.set_scanout, &.{ 1, 1, 3, 2, 0, 1 }));
    try std.testing.expectEqual(r.pixels * unit + 16 + 4, display.pixels);
    display.dirty_x1 = 0;
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 0, 3, 2, 1 }));
    try std.testing.expectEqual(.{ 0, 0, 2, 1 }, .{ display.dirty_x0, display.dirty_y0, display.dirty_x1, display.dirty_y1 });
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.set_scanout, &.{ 0, 0, 4, 3, 0, 1 }));
    // A flush damages only what transfers changed since: a transfer of the same pixels none, one
    // pixel that pixel, however much the guest flushes.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 0, 4, 3, 1 }));
    display.dirty_x1 = 0;
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 0, 4, 3, 1 }));
    try std.testing.expectEqual(0, display.dirty_x1);
    @memcpy(ram.bytes[B + 0x1000 + 4 - TestDriver.base ..][0..4], &testPixel(0x7f));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 0, 4, 3, 1 }));
    try std.testing.expectEqual(.{ 2, 1, 3, 2 }, .{ display.dirty_x0, display.dirty_y0, display.dirty_x1, display.dirty_y1 });
    // A row wider than the transfer's pieces: only the pixel that changed is noted.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_create_2d, &.{ 4, fmt, 1100, 1 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.attach(4, &.{.{ B + 0x4000, 4400 }}));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 1100, 1, 0, 0, 4 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_flush, &.{ 0, 0, 1100, 1, 4 }));
    @memcpy(ram.bytes[B + 0x4000 + 1050 * 4 - TestDriver.base ..][0..4], &testPixel(9));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 1100, 1, 0, 0, 4 }));
    try std.testing.expectEqual(Area{ .x0 = 1050, .y0 = 0, .x1 = 1051, .y1 = 1 }, g.changed[g.slotOf(g.find(4).?)]);
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_unref, &.{4}));

    // A fence goes back with the reply.
    var fenced: [hdr_len + 20]u8 = @splat(0);
    std.mem.writeInt(u32, fenced[0..4], Cmd.resource_flush, .little);
    std.mem.writeInt(u32, fenced[4..8], flag_fence, .little);
    std.mem.writeInt(u64, fenced[8..16], 0xabcdef, .little);
    std.mem.writeInt(u32, fenced[hdr_len + 8 ..][0..4], 1, .little);
    std.mem.writeInt(u32, fenced[hdr_len + 12 ..][0..4], 1, .little);
    std.mem.writeInt(u32, fenced[hdr_len + 16 ..][0..4], 1, .little);
    const reply = d.send(control_queue, &fenced, &.{});
    try std.testing.expectEqual(hdr_len, reply.len);
    try std.testing.expectEqual(Resp.ok_nodata, std.mem.readInt(u32, reply[0..4], .little));
    try std.testing.expectEqual(flag_fence, std.mem.readInt(u32, reply[4..8], .little));
    try std.testing.expectEqual(0xabcdef, std.mem.readInt(u64, reply[8..16], .little));
    // Unknown commands.
    try std.testing.expectEqual(Resp.err_unspec, d.cmd(0x0200, &.{}));

    // DETACH_BACKING: no more transfers.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_detach_backing, &.{1}));
    try std.testing.expectEqual(Resp.err_unspec, d.cmd(Cmd.resource_detach_backing, &.{1}));
    try std.testing.expectEqual(Resp.err_unspec, d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 4, 3, 0, 0, 1 }));
    // RESOURCE_UNREF of the scanout's resource turns the display off and frees its units.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_unref, &.{1}));
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.cmd(Cmd.resource_unref, &.{1}));
    try std.testing.expectEqual(0, display.enabled);
    try std.testing.expectEqual(0, g.unitsUsed());
    // Now the pool has room for a resource of all of it.
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_create_2d, &.{ 2, fmt, 256, 256 }));
    try std.testing.expectEqual(64, g.unitsUsed());
    try std.testing.expectEqual(Resp.err_out_of_memory, d.cmd(Cmd.resource_create_2d, &.{ 3, fmt, 1, 1 }));
    try std.testing.expectEqual(Resp.ok_nodata, d.cmd(Cmd.resource_unref, &.{2}));
    try std.testing.expect(g.stats.errors > 10);
}

test "Gpu: cursor, resize, reset, and a reference device without a pool" {
    const gpa = std.testing.allocator;
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    const words = try gpa.alloc(u32, 16 * unit / 4);
    defer gpa.free(words);
    var replies: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&replies) |*l| l.deinit(gpa);
    // The same commands on the real device and on a reference without a pool: the same replies.
    for (0..2) |side| {
        const ram = try gpa.create(queue.TestRam);
        defer gpa.destroy(ram);
        var g: Gpu = undefined;
        var display: Display = undefined;
        const real = side == 0;
        var d = setup(ram, &gic, &g, &display, if (real) std.mem.sliceAsBytes(words) else &.{}, 16);
        const B = TestDriver.backing_at;
        const fmt = @intFromEnum(Format.b8g8r8a8);
        // A 2 x 2 cursor image (ARGB8888: B, G, R, A bytes).
        for (0..4) |i| @memcpy(ram.bytes[B - TestDriver.base + 4 * i ..][0..4], &[_]u8{ @intCast(i), 0, 0xff, 0x80 });
        for ([_]u32{
            d.cmd(Cmd.resource_create_2d, &.{ 5, fmt, 2, 2 }),
            d.attach(5, &.{.{ B, 16 }}),
            d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 2, 2, 0, 0, 5 }),
            d.cmd(Cmd.resource_create_2d, &.{ 6, fmt, 64, 64 }),
            d.cmd(Cmd.resource_create_2d, &.{ 7, fmt, 64, 64 }),
            d.cmd(Cmd.resource_create_2d, &.{ 8, fmt, 64, 64 }),
            d.cmd(Cmd.resource_create_2d, &.{ 9, fmt, 64, 64 }),
            d.cmd(Cmd.resource_unref, &.{7}),
            d.cmd(Cmd.resource_create_2d, &.{ 10, fmt, 32, 32 }),
            d.cmd(Cmd.resource_create_2d, &.{ 11, fmt, 32, 64 }),
            d.cmd(Cmd.set_scanout, &.{ 0, 0, 2, 2, 0, 5 }),
        }) |resp| try replies[side].appendSlice(gpa, std.mem.asBytes(&resp));
        try std.testing.expectEqual(@as(u32, if (real) 1 else 0), display.enabled);

        // UPDATE_CURSOR (pos, resource, hotspot) and MOVE_CURSOR on the cursor queue.
        d.cursor(Cmd.update_cursor, 10, 20, 5, 1, 1);
        try std.testing.expectEqual(5, g.cursor.resource);
        if (real) {
            try std.testing.expectEqual(.{ 1, 10, 20, 1, 1 }, .{ display.cursor_visible, display.cursor_x, display.cursor_y, display.hot_x, display.hot_y });
            try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 0, 0x80, 0xff, 0, 1, 0x80 }, display.cursor[0..8]);
            try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 2, 0x80 }, display.cursor[cursor_size * 4 ..][0..4]);
            try std.testing.expectEqual(0, display.cursor[8]);
        }
        d.cursor(Cmd.move_cursor, @bitCast(@as(i32, -3)), 40, 0, 0, 0);
        try std.testing.expectEqual(-3, g.cursor.x);
        if (real) try std.testing.expectEqual(.{ -3, 40 }, .{ display.cursor_x, display.cursor_y });
        // A full 64 x 64 image (resource 6, still empty).
        d.cursor(Cmd.update_cursor, 1, 2, 6, 0, 0);
        if (real) try std.testing.expect(std.mem.allEqual(u8, &display.cursor, 0));
        d.cursor(Cmd.update_cursor, 0, 0, 0, 0, 0);
        if (real) try std.testing.expectEqual(0, display.cursor_visible);

        // The host resizes the display: a configuration interrupt, the event, the new mode;
        // the driver clears the event.
        try std.testing.expect(!g.resize(32, 32));
        try std.testing.expect(g.resize(800, 600));
        const dev = g.device(0x0a00_0000);
        try std.testing.expectEqual(event_display, dev.read(dev.ctx, 0, 0x100, .b32));
        try std.testing.expectEqual(mmio.int_config, dev.read(dev.ctx, 0, 0x060, .b32) & mmio.int_config);
        dev.write(dev.ctx, 0, 0x104, .b32, event_display);
        try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 0x100, .b32));
        var hdr: [hdr_len]u8 = @splat(0);
        std.mem.writeInt(u32, hdr[0..4], Cmd.get_display_info, .little);
        try replies[side].appendSlice(gpa, d.send(control_queue, &hdr, &.{}));
        if (real) try std.testing.expectEqual(.{ 800, 600 }, .{ display.mode_width, display.mode_height });

        // Reset: no resources, nothing shown.
        try std.testing.expect(g.unitsUsed() > 0);
        dev.write(dev.ctx, 0, 0x070, .b32, 0);
        try std.testing.expectEqual(0, g.unitsUsed());
        try std.testing.expectEqual(0, g.count());
        try std.testing.expectEqual(0, display.enabled);
        try std.testing.expectEqual(.{ 800, 600 }, g.mode);
    }
    try std.testing.expectEqualSlices(u8, replies[0].items, replies[1].items);
    // Units: 1 + 4 x 4 don't fit 16, so one of the 64 x 64 failed on both.
    try std.testing.expect(std.mem.indexOf(u8, replies[0].items, std.mem.asBytes(&@as(u32, Resp.err_out_of_memory))) != null);

    // copyFrom: the reference takes the state and keeps its own (no) pool.
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var d = setup(ram, &gic, &g, &display, std.mem.sliceAsBytes(words), 16);
    _ = d.cmd(Cmd.resource_create_2d, &.{ 1, 2, 8, 8 });
    var mirror: Gpu = undefined;
    mirror.init(ram.memory(), &gic, 49);
    mirror.copyFrom(&g);
    try std.testing.expectEqual(null, mirror.host);
    try std.testing.expectEqual(49, mirror.transport.irq);
    try std.testing.expectEqual(1, mirror.count());
    try std.testing.expectEqual(g.unitsUsed(), mirror.unitsUsed());
    try std.testing.expect(mirror.transport.backend.ctx == @as(*anyopaque, &mirror));
}

test "edid: the mode as the preferred timing, at 60 Hz, a valid block" {
    for ([_][2]u32{ .{ 1024, 768 }, .{ 2560, 1600 }, .{ 3840, 2160 }, .{ 64, 64 }, .{ 1366, 768 }, .{ 64, 2160 } }) |m| {
        const e = edid(m[0], m[1]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0 }, e[0..8]);
        var sum: u8 = 0;
        for (e) |b| sum +%= b;
        try std.testing.expectEqual(0, sum);
        try std.testing.expectEqual(.{ 1, 4 }, .{ e[18], e[19] });
        const t = e[54..72];
        const w = @as(u32, t[2]) | @as(u32, t[4] >> 4) << 8;
        const hblank = @as(u32, t[3]) | @as(u32, t[4] & 15) << 8;
        const h = @as(u32, t[5]) | @as(u32, t[7] >> 4) << 8;
        const vblank = @as(u32, t[6]) | @as(u32, t[7] & 15) << 8;
        try std.testing.expectEqual(m, .{ w, h });
        const clock: f64 = @floatFromInt(@as(u32, std.mem.readInt(u16, t[0..2], .little)) * 10_000);
        const refresh = clock / @as(f64, @floatFromInt((w + hblank) * (h + vblank)));
        try std.testing.expect(@abs(refresh - 60) < 0.1);
        // At least 460 us of vertical blanking.
        try std.testing.expect(@as(f64, @floatFromInt(vblank)) / (60 * @as(f64, @floatFromInt(h + vblank))) >= 460e-6);
        try std.testing.expectEqualSlices(u8, "wasm-vm\n", e[95..103]);
        // Inside the range limits (vertical and horizontal frequency, pixel clock), which stay as they were
        // for the modes there were before 3840x2160.
        const khz = refresh * @as(f64, @floatFromInt(h + vblank)) / 1000;
        try std.testing.expect(e[77] < 60 and e[78] > 60 and khz < @as(f64, @floatFromInt(e[80])));
        try std.testing.expect(clock <= @as(f64, @floatFromInt(e[81])) * 10_000_000);
        try std.testing.expectEqual(@as(u8, if (w > mode_width) 54 else 30), e[81]);
        // The size: 96 dpi, in the block's cm and the timing's mm.
        const mm = @as(u32, t[12]) | @as(u32, t[14] >> 4) << 8;
        try std.testing.expectEqual(w * 254 / 960, mm);
        try std.testing.expectEqual((mm + 5) / 10, e[21]);
    }
}

test "Gpu: GET_EDID, and a resize unplugs the monitor until the guest lets go of it" {
    const gpa = std.testing.allocator;
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    const words = try gpa.alloc(u32, 16 * unit / 4);
    defer gpa.free(words);
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var d = setup(ram, &gic, &g, &display, std.mem.sliceAsBytes(words), 16);
    try std.testing.expect(g.transport.backend.features & f_edid != 0);
    const dev = g.device(0x0a00_0000);
    const S = struct {
        fn edidOf(drv: *TestDriver, scanout: u32) []const u8 {
            var b: [hdr_len + 8]u8 = @splat(0);
            std.mem.writeInt(u32, b[0..4], Cmd.get_edid, .little);
            std.mem.writeInt(u32, b[hdr_len..][0..4], scanout, .little);
            return drv.send(control_queue, &b, &.{});
        }
        /// Scanout 0 of GET_DISPLAY_INFO: width, height, enabled.
        fn info(drv: *TestDriver) [3]u32 {
            var hdr: [hdr_len]u8 = @splat(0);
            std.mem.writeInt(u32, hdr[0..4], Cmd.get_display_info, .little);
            const r = drv.send(control_queue, &hdr, &.{});
            return .{ le(r[hdr_len + 8 ..][0..4]), le(r[hdr_len + 12 ..][0..4]), le(r[hdr_len + 16 ..][0..4]) };
        }
    };
    var r = S.edidOf(&d, 0);
    try std.testing.expectEqual(Resp.ok_edid, le(r[0..4]));
    try std.testing.expectEqual(edid_len, le(r[hdr_len..][0..4]));
    try std.testing.expectEqualSlices(u8, &edid(default_width, default_height), r[hdr_len + 8 ..][0..edid_len]);
    try std.testing.expectEqual(Resp.err_invalid_scanout_id, le(S.edidOf(&d, 1)[0..4]));

    // No scanout yet: a resize only changes the mode.
    try std.testing.expect(g.resize(800, 600));
    try std.testing.expectEqual(.{ 800, 600, 1 }, S.info(&d));
    r = S.edidOf(&d, 0);
    try std.testing.expectEqualSlices(u8, &edid(800, 600), r[hdr_len + 8 ..][0..edid_len]);
    try std.testing.expect(!g.reconnect());

    // A scanout: the monitor is unplugged until the driver has read that and turns the scanout off.
    _ = d.cmd(Cmd.resource_create_2d, &.{ 1, @intFromEnum(Format.b8g8r8x8), 64, 64 });
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 64, 64, 0, 1 });
    dev.write(dev.ctx, 0, 0x104, .b32, event_display);
    try std.testing.expect(g.resize(1280, 800));
    try std.testing.expectEqual(Replug.unplugged, g.replug);
    // Turned off before the driver read it: still unplugged.
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(Replug.unplugged, g.replug);
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 64, 64, 0, 1 });
    try std.testing.expectEqual(.{ 1280, 800, 0 }, S.info(&d));
    try std.testing.expectEqual(Replug.reported, g.replug);
    // As Linux does it: the scanout goes off while the driver handles the event, which it clears
    // after; the new event comes after that clear.
    dev.write(dev.ctx, 0, 0x064, .b32, mmio.int_config);
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(Replug.none, g.replug);
    try std.testing.expectEqual(0, dev.read(dev.ctx, 0, 0x060, .b32) & mmio.int_config);
    dev.write(dev.ctx, 0, 0x104, .b32, event_display);
    try std.testing.expectEqual(event_display, dev.read(dev.ctx, 0, 0x100, .b32));
    try std.testing.expectEqual(mmio.int_config, dev.read(dev.ctx, 0, 0x060, .b32) & mmio.int_config);
    try std.testing.expectEqual(.{ 1280, 800, 1 }, S.info(&d));
    // Or after the clear: at once.
    dev.write(dev.ctx, 0, 0x104, .b32, event_display);
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 64, 64, 0, 1 });
    try std.testing.expect(g.resize(1280, 720));
    try std.testing.expectEqual(.{ 1280, 720, 0 }, S.info(&d));
    dev.write(dev.ctx, 0, 0x104, .b32, event_display);
    dev.write(dev.ctx, 0, 0x064, .b32, mmio.int_config);
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(event_display, dev.read(dev.ctx, 0, 0x100, .b32));
    try std.testing.expectEqual(mmio.int_config, dev.read(dev.ctx, 0, 0x060, .b32) & mmio.int_config);
    try std.testing.expectEqual(.{ 1280, 720, 1 }, S.info(&d));

    // Or the host plugs it in again; a reset forgets the replug.
    _ = d.cmd(Cmd.set_scanout, &.{ 0, 0, 64, 64, 0, 1 });
    try std.testing.expect(g.resize(1024, 768));
    try std.testing.expect(g.reconnect());
    try std.testing.expectEqual(.{ 1024, 768, 1 }, S.info(&d));
    try std.testing.expect(g.resize(800, 600));
    dev.write(dev.ctx, 0, 0x070, .b32, 0);
    try std.testing.expectEqual(Replug.none, g.replug);
    try std.testing.expect(!g.rearm);
}

/// A control command for the 3D tests: `words` after the header (with a fence if `fence` isn't 0,
/// and context `ctx`), `data` as a second buffer, a reply of up to `reply_len` bytes. Returns
/// whether the device answered (a fenced command may wait) and the reply's type.
fn send3d(d: *TestDriver, kind: u32, ctx: u32, fence: u64, words: []const u32, data: []const u8, reply_len: u32) Sent3d {
    return send3dRing(d, kind, ctx, fence, null, words, data, reply_len);
}

const Sent3d = struct { done: bool, resp: u32 };

/// `send3d` with the fence on ring `ring` (VIRTIO_GPU_FLAG_INFO_RING_IDX) if it isn't null.
fn send3dRing(d: *TestDriver, kind: u32, ctx: u32, fence: u64, ring: ?u8, words: []const u32, data: []const u8, reply_len: u32) Sent3d {
    const t = &d.gpu.transport;
    const q = &t.regs.queues[control_queue];
    const m = d.ram.memory();
    const B = TestDriver.base;
    var b: [hdr_len + 64]u8 = @splat(0);
    std.mem.writeInt(u32, b[0..4], kind, .little);
    if (fence != 0) {
        std.mem.writeInt(u32, b[4..8], flag_fence | if (ring != null) @as(u32, virgl.flag_info_ring_idx) else 0, .little);
        std.mem.writeInt(u64, b[8..16], fence, .little);
        b[20] = ring orelse 0;
    }
    std.mem.writeInt(u32, b[16..20], ctx, .little);
    for (words, 0..) |v, i| std.mem.writeInt(u32, b[hdr_len + 4 * i ..][0..4], v, .little);
    const len = hdr_len + 4 * words.len;
    @memcpy(d.ram.bytes[TestDriver.cmd_at - B ..][0..len], b[0..len]);
    @memcpy(d.ram.bytes[TestDriver.data_at - B ..][0..data.len], data);
    @memset(d.ram.bytes[TestDriver.reply_at - B ..][0..reply_len], 0xee);
    // Each command its own descriptors (a fenced one may still be out).
    const first: u16 = @intCast(m.read(u16, q.driver + 2).? % 2 * 3);
    var n = first;
    d.ram.desc(q.desc, n, TestDriver.cmd_at, @intCast(len), queue.test_flags.next, n + 1);
    n += 1;
    if (data.len > 0) {
        d.ram.desc(q.desc, n, TestDriver.data_at, @intCast(data.len), queue.test_flags.next, n + 1);
        n += 1;
    }
    d.ram.desc(q.desc, n, TestDriver.reply_at, reply_len, queue.test_flags.write, 0);
    d.ram.offer(q, first);
    const used = m.read(u16, q.device + 2).?;
    const dev = d.gpu.device(0x0a00_0000);
    dev.write(dev.ctx, 0, 0x050, .b32, control_queue);
    const now = m.read(u16, q.device + 2).?;
    return .{ .done = now != used, .resp = std.mem.readInt(u32, d.ram.bytes[TestDriver.reply_at - B ..][0..4], .little) };
}

/// The ring's entries from `from` (bytes), as (op, payload) pairs, up to `out.len`.
fn ringEntries(r: *const virgl.Ring, from: u32, out: [][2][]const u32) usize {
    var at = from;
    var n: usize = 0;
    while (at != r.write and n < out.len) {
        const off = at % r.capacity;
        const words: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, r.data[off..][0..8]));
        const len = words[0] * 4;
        if (words[1] != @intFromEnum(virgl.Op.pad)) {
            const all: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, r.data[off..][0..len]));
            out[n] = .{ all[1..2], all[3..] };
            n += 1;
        }
        at +%= len;
    }
    return n;
}

test "Gpu: virgl capsets, contexts, 3D resources, the ring and fences held for the renderer" {
    const gpa = std.testing.allocator;
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    const ring = try gpa.create(virgl.Ring);
    defer gpa.destroy(ring);
    const v = try gpa.create(virgl.Virgl);
    defer gpa.destroy(v);
    v.init(ring, .{}, 0, 0);
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var pool: [4 * unit]u8 = undefined;
    var d = setup(ram, &gic, &g, &display, &pool, 4);
    g.attachVirgl(v);
    const dev = g.device(0x0a00_0000);
    // VIRTIO_GPU_F_VIRGL, and two capsets in the configuration.
    dev.write(dev.ctx, 0, 0x014, .b32, 0);
    try std.testing.expect(dev.read(dev.ctx, 0, 0x010, .b32) & 1 != 0);
    try std.testing.expectEqual(2, dev.read(dev.ctx, 0, 0x10c, .b32));

    // GET_CAPSET_INFO: VIRGL (v1) and VIRGL2 (v2); GET_CAPSET: the caps.
    var r = send3d(&d, virgl.Cmd.get_capset_info, 0, 0, &.{ 1, 0 }, &.{}, 64);
    try std.testing.expectEqual(virgl.Resp.ok_capset_info, r.resp);
    const info = d.ram.bytes[TestDriver.reply_at - TestDriver.base + hdr_len ..][0..12];
    try std.testing.expectEqualSlices(u32, &.{ 2, 2, @sizeOf(virgl.CapsV2) }, &.{ le(info[0..4]), le(info[4..8]), le(info[8..12]) });
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.get_capset_info, 0, 0, &.{ 2, 0 }, &.{}, 64).resp);
    r = send3d(&d, virgl.Cmd.get_capset, 0, 0, &.{ 2, 2 }, &.{}, hdr_len + @sizeOf(virgl.CapsV2));
    try std.testing.expectEqual(virgl.Resp.ok_capset, r.resp);
    const got = d.ram.bytes[TestDriver.reply_at - TestDriver.base + hdr_len ..][0..@sizeOf(virgl.CapsV2)];
    try std.testing.expectEqualSlices(u8, virgl.capset(2).?, got);

    // Contexts: made once, destroyed once.
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.ctx_create, 5, 0, &.{ 4, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(virgl.Resp.err_invalid_context_id, send3d(&d, virgl.Cmd.ctx_create, 5, 0, &.{ 4, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(virgl.Resp.err_invalid_context_id, send3d(&d, virgl.Cmd.ctx_create, 0, 0, &.{ 4, 0 }, &.{}, 64).resp);
    // A 3D resource (2D texture, B8G8R8X8, 64 x 32): its id is taken for 2D ones too.
    const create = [_]u32{ 7, 2, 2, 0x2, 64, 32, 1, 1, 0, 0, 0, 0 };
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.resource_create_3d, 0, 0, &create, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_resource_id, send3d(&d, virgl.Cmd.resource_create_3d, 0, 0, &create, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_resource_id, d.cmd(Cmd.resource_create_2d, &.{ 7, 2, 4, 4 }));
    // Out of range: too big, a buffer with a height, a target that doesn't exist.
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_3d, 0, 0, &.{ 8, 2, 2, 0, 65536, 32, 1, 1, 0, 0, 0, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_3d, 0, 0, &.{ 8, 0, 64, 0, 100, 2, 1, 1, 0, 0, 0, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_3d, 0, 0, &.{ 8, 12, 2, 0, 16, 16, 1, 1, 0, 0, 0, 0 }, &.{}, 64).resp);
    // Attached to the context; a context or resource that doesn't exist.
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.ctx_attach_resource, 5, 0, &.{ 7, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(virgl.Resp.err_invalid_context_id, send3d(&d, virgl.Cmd.ctx_attach_resource, 6, 0, &.{ 7, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_resource_id, send3d(&d, virgl.Cmd.ctx_attach_resource, 5, 0, &.{ 9, 0 }, &.{}, 64).resp);
    // A backing in RAM, and one that isn't.
    var ents: [32]u8 = @splat(0);
    std.mem.writeInt(u64, ents[0..8], TestDriver.backing_at, .little);
    std.mem.writeInt(u32, ents[8..12], 4096, .little);
    std.mem.writeInt(u64, ents[16..24], TestDriver.backing_at + 0x2000, .little);
    std.mem.writeInt(u32, ents[24..28], 4096, .little);
    try std.testing.expectEqual(Resp.err_invalid_resource_id, send3d(&d, Cmd.resource_attach_backing, 0, 0, &.{ 9, 2 }, &ents, 64).resp);
    var bad = ents;
    std.mem.writeInt(u64, bad[16..24], 0x1000, .little);
    try std.testing.expectEqual(Resp.err_unspec, send3d(&d, Cmd.resource_attach_backing, 0, 0, &.{ 7, 2 }, &bad, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, Cmd.resource_attach_backing, 0, 0, &.{ 7, 2 }, &ents, 64).resp);
    try std.testing.expectEqual(Resp.err_unspec, send3d(&d, Cmd.resource_attach_backing, 0, 0, &.{ 7, 2 }, &ents, 64).resp);

    // The ring so far: create, attach, the backing (as RAM offsets).
    var entries: [16][2][]const u32 = undefined;
    var n = ringEntries(ring, 0, &entries);
    try std.testing.expectEqual(4, n);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.ctx_create), entries[0][0][0]);
    try std.testing.expectEqualSlices(u32, &.{ 5, virgl.capset_virgl2 }, entries[0][1]);
    try std.testing.expectEqualSlices(u32, create[0..11], entries[1][1]);
    try std.testing.expectEqualSlices(u32, &.{ 5, 7 }, entries[2][1]);
    try std.testing.expectEqualSlices(u32, &.{ 7, 2, 0x5000, 0, 4096, 0x7000, 0, 4096 }, entries[3][1]);
    const after_attach = ring.write;

    // A fenced transfer and a command stream: held until the renderer is done with them.
    var t = send3d(&d, virgl.Cmd.transfer_to_host_3d, 5, 41, &.{ 0, 0, 0, 64, 32, 1, 0, 0, 7, 0, 256, 0 }, &.{}, 64);
    try std.testing.expect(!t.done);
    const stream = [_]u8{ 1, 0, 0, 0, 2, 0, 0, 0 };
    t = send3d(&d, virgl.Cmd.submit_3d, 5, 42, &.{ 8, 0 }, &stream, 64);
    try std.testing.expect(!t.done);
    // Not fenced: answered at once.
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.submit_3d, 5, 0, &.{ 6, 0 }, &stream, 64).resp);
    try std.testing.expectEqual(virgl.Resp.err_invalid_context_id, send3d(&d, virgl.Cmd.submit_3d, 6, 0, &.{ 8, 0 }, &stream, 64).resp);
    n = ringEntries(ring, after_attach, &entries);
    try std.testing.expectEqual(2, n);
    try std.testing.expectEqualSlices(u32, &.{ 5, 7, 0, 256, 0, 0, 0, 0, 64, 32, 1, 0, 0 }, entries[0][1]);
    try std.testing.expectEqualSlices(u32, &.{ 5, 8, 1, 2 }, entries[1][1]);
    try std.testing.expectEqual(2, v.held_n);
    // The renderer did the transfer: its reply (with its fence) goes back, the stream's waits.
    const q = &g.transport.regs.queues[control_queue];
    const m = d.ram.memory();
    const used = m.read(u16, q.device + 2).?;
    ring.done = ring.seq - 1;
    g.poll();
    try std.testing.expectEqual(used +% 1, m.read(u16, q.device + 2).?);
    try std.testing.expectEqual(1, v.held_n);
    ring.done = ring.seq;
    g.poll();
    try std.testing.expectEqual(used +% 2, m.read(u16, q.device + 2).?);
    try std.testing.expectEqual(0, v.held_n);

    // Scanout: the 3D resource is the renderer's to show; a flush goes to the ring.
    const mark = ring.write;
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, Cmd.set_scanout, 0, 0, &.{ 0, 0, 64, 32, 0, 7 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, Cmd.set_scanout, 0, 0, &.{ 0, 0, 65, 32, 0, 7 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, Cmd.resource_flush, 0, 0, &.{ 0, 0, 64, 32, 7 }, &.{}, 64).resp);
    try std.testing.expectEqual(.{ 1, 1, 64, 32 }, .{ display.enabled, display.virgl, display.width, display.height });
    n = ringEntries(ring, mark, &entries);
    try std.testing.expectEqual(2, n);
    try std.testing.expectEqualSlices(u32, &.{ 7, 0, 0, 64, 32 }, entries[0][1]);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.flush), entries[1][0][0]);
    // Gone with its resource.
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, Cmd.resource_unref, 0, 0, &.{ 7, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(.{ 0, 0 }, .{ display.enabled, display.virgl });
    try std.testing.expectEqual(0, ring.resources);

    // A full ring: the queue waits (the command stays the driver's) until the renderer took entries.
    const big = try gpa.alloc(u8, virgl.max_submit);
    defer gpa.free(big);
    @memset(big, 0);
    var sent: u32 = 0;
    while (v.hasRoom()) : (sent += 1) {
        ring.done = ring.seq;
        // The data in RAM is too small for the whole stream: the size is what counts.
        _ = send3d(&d, virgl.Cmd.submit_3d, 5, 0, &.{ 1000, 0 }, big[0..1000], 64);
        if (sent > 100_000) return error.NoStall;
        // Grow the ring's use without the renderer taking anything.
        if (v.reserve(virgl.max_submit / 4)) |_| v.commit(.submit, virgl.max_submit / 4) else break;
    }
    try std.testing.expect(!v.hasRoom());
    t = send3d(&d, virgl.Cmd.submit_3d, 5, 0, &.{ 8, 0 }, &stream, 64);
    try std.testing.expect(!t.done);
    try std.testing.expect(v.stalled);
    ring.read = ring.write;
    g.poll();
    try std.testing.expect(!v.stalled);
    try std.testing.expectEqual(Resp.ok_nodata, std.mem.readInt(u32, d.ram.bytes[TestDriver.reply_at - TestDriver.base ..][0..4], .little));

    // A reset: the renderer is told, nothing is left.
    const before = ring.write;
    g.reset();
    n = ringEntries(ring, before, &entries);
    try std.testing.expectEqual(2, n);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.reset), entries[0][0][0]);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, 0 }, entries[1][1]);
    try std.testing.expectEqual(.{ 0, 0 }, .{ ring.contexts, ring.resources });
}

test "Gpu: venus: its capset, context init, blobs mapped into the window, fences on rings" {
    const gpa = std.testing.allocator;
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    const ring = try gpa.create(virgl.Ring);
    defer gpa.destroy(ring);
    const v = try gpa.create(virgl.Virgl);
    defer gpa.destroy(v);
    const window_base = 0x1_0000_0000;
    v.init(ring, .{ .gl = false, .venus = true }, window_base, 1 << 20);
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var pool: [4 * unit]u8 = undefined;
    var d = setup(ram, &gic, &g, &display, &pool, 4);
    g.attachVirgl(v);
    const dev = g.device(0x0a00_0000);
    // VIRGL, EDID, RESOURCE_BLOB, CONTEXT_INIT; one capset; shared memory region 1 is the window.
    dev.write(dev.ctx, 0, 0x014, .b32, 0);
    try std.testing.expectEqual(1 | 1 << 1 | 1 << 3 | 1 << 4, dev.read(dev.ctx, 0, 0x010, .b32) & 0x1b);
    try std.testing.expectEqual(1, dev.read(dev.ctx, 0, 0x10c, .b32));
    try std.testing.expectEqual(0xffff_ffff, dev.read(dev.ctx, 0, 0x0b0, .b32));
    dev.write(dev.ctx, 0, 0x0ac, .b32, virgl.shm_host_visible);
    try std.testing.expectEqual(.{ 1 << 20, 0, 0, 1 }, .{ dev.read(dev.ctx, 0, 0x0b0, .b32), dev.read(dev.ctx, 0, 0x0b4, .b32), dev.read(dev.ctx, 0, 0x0b8, .b32), dev.read(dev.ctx, 0, 0x0bc, .b32) });

    // The capset: VENUS, version 0, Mesa's struct; virgl's aren't offered.
    var r = send3d(&d, virgl.Cmd.get_capset_info, 0, 0, &.{ 0, 0 }, &.{}, 64);
    try std.testing.expectEqual(virgl.Resp.ok_capset_info, r.resp);
    const info = d.ram.bytes[TestDriver.reply_at - TestDriver.base + hdr_len ..][0..12];
    try std.testing.expectEqualSlices(u32, &.{ virgl.capset_venus, 0, 160 }, &.{ le(info[0..4]), le(info[4..8]), le(info[8..12]) });
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.get_capset_info, 0, 0, &.{ 1, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.get_capset, 0, 0, &.{ 2, 2 }, &.{}, 64).resp);
    r = send3d(&d, virgl.Cmd.get_capset, 0, 0, &.{ 4, 0 }, &.{}, hdr_len + 160);
    try std.testing.expectEqual(virgl.Resp.ok_capset, r.resp);

    // Contexts: venus by context_init; a virgl one isn't offered.
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.ctx_create, 3, 0, &.{ 0, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.ctx_create, 3, 0, &.{ 0, virgl.capset_venus }, &.{}, 64).resp);
    try std.testing.expectEqual(virgl.capset_venus, v.capsetOf(3));

    // Blobs: HOST3D of a venus context, page-sized, fitting the window, ids not taken.
    const blob = [_]u32{ 9, virgl.blob_mem_host3d, virgl.blob_flag_mappable, 0, 0, 0, 0x2000, 0 };
    try std.testing.expectEqual(virgl.Resp.err_invalid_context_id, send3d(&d, virgl.Cmd.resource_create_blob, 4, 0, &blob, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &.{ 9, 1, 1, 0, 0, 0, 0x2000, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &.{ 9, 2, 1, 0, 0, 0, 0x2001, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &.{ 9, 2, 1, 0, 0, 0, 0, 1 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &blob, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_resource_id, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &blob, &.{}, 64).resp);
    // Memory 0x55 of the context, not mappable.
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.resource_create_blob, 3, 0, &.{ 10, 2, 0, 0, 0x55, 0, 0x1000, 0 }, &.{}, 64).resp);
    // Not a 3D resource to show, nor one with a backing.
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, Cmd.set_scanout, 0, 0, &.{ 0, 0, 0, 0, 0, 9 }, &.{}, 64).resp);

    // Mapped in the window: page-aligned, inside it, not over another; the reply (CACHED) waits
    // for the renderer.
    const q = &g.transport.regs.queues[control_queue];
    const m = d.ram.memory();
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_map_blob, 0, 0, &.{ 9, 0, 0x800, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_map_blob, 0, 0, &.{ 9, 0, 0xff000, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_map_blob, 0, 0, &.{ 10, 0, 0, 0 }, &.{}, 64).resp);
    const mark = ring.write;
    r = send3d(&d, virgl.Cmd.resource_map_blob, 0, 0, &.{ 9, 0, 0x4000, 0 }, &.{}, 64);
    try std.testing.expect(!r.done);
    const used = m.read(u16, q.device + 2).?;
    ring.done = ring.seq;
    g.poll();
    try std.testing.expectEqual(used +% 1, m.read(u16, q.device + 2).?);
    const reply = d.ram.bytes[TestDriver.reply_at - TestDriver.base ..];
    try std.testing.expectEqual(.{ virgl.Resp.ok_map_info, virgl.map_cache_cached }, .{ le(reply[0..4]), le(reply[hdr_len..][0..4]) });
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_map_blob, 0, 0, &.{ 9, 0, 0, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.resource_unmap_blob, 0, 0, &.{ 9, 0 }, &.{}, 64).resp);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3d(&d, virgl.Cmd.resource_unmap_blob, 0, 0, &.{ 9, 0 }, &.{}, 64).resp);

    // A command stream with a fence on ring 2, and one without.
    const stream = [_]u8{ 1, 0, 0, 0, 2, 0, 0, 0 };
    r = send3dRing(&d, virgl.Cmd.submit_3d, 3, 7, 2, &.{ 8, 0 }, &stream, 64);
    try std.testing.expect(!r.done);
    try std.testing.expectEqual(Resp.err_invalid_parameter, send3dRing(&d, virgl.Cmd.submit_3d, 3, 8, 64, &.{ 8, 0 }, &stream, 64).resp);
    try std.testing.expectEqual(Resp.ok_nodata, send3d(&d, virgl.Cmd.submit_3d, 3, 0, &.{ 0, 0 }, &.{}, 64).resp);

    var entries: [8][2][]const u32 = undefined;
    const n = ringEntries(ring, mark, &entries);
    try std.testing.expectEqual(4, n);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.map_blob), entries[0][0][0]);
    try std.testing.expectEqualSlices(u32, &.{ 9, 0x4000, 0 }, entries[0][1]);
    try std.testing.expectEqualSlices(u32, &.{9}, entries[1][1]);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.venus_submit), entries[2][0][0]);
    try std.testing.expectEqualSlices(u32, &.{ 3, 8, 3, 1, 2 }, entries[2][1]);
    try std.testing.expectEqualSlices(u32, &.{ 3, 0, 0 }, entries[3][1]);
    try std.testing.expectEqual(@intFromEnum(virgl.Op.unmap_blob), entries[1][0][0]);
    // The blob's creation went before (from the ring's start).
    const all = ringEntries(ring, 0, &entries);
    try std.testing.expect(all >= 3);
    try std.testing.expectEqualSlices(u32, &.{ 3, virgl.capset_venus }, entries[0][1]);
    try std.testing.expectEqualSlices(u32, &.{ 3, 9, 2, 1, 0, 0, 0x2000, 0 }, entries[1][1]);
}

test "Gpu: a cursor in an XRGB resource keeps its alpha" {
    const gpa = std.testing.allocator;
    var gic: Gic = .{};
    var irq: u32 = 0;
    gic.attach(0, &irq);
    const words = try gpa.alloc(u32, 16 * unit / 4);
    defer gpa.free(words);
    const ram = try gpa.create(queue.TestRam);
    defer gpa.destroy(ram);
    var g: Gpu = undefined;
    var display: Display = undefined;
    var d = setup(ram, &gic, &g, &display, std.mem.sliceAsBytes(words), 16);
    const B = TestDriver.backing_at;
    // 2 x 2, B G R A bytes: an opaque red pixel, the others transparent.
    @memset(ram.bytes[B - TestDriver.base ..][0..16], 0);
    @memcpy(ram.bytes[B - TestDriver.base ..][0..4], &[_]u8{ 0, 0, 0xff, 0xff });
    _ = d.cmd(Cmd.resource_create_2d, &.{ 3, @intFromEnum(Format.b8g8r8x8), 2, 2 });
    _ = d.attach(3, &.{.{ B, 16 }});
    _ = d.cmd(Cmd.transfer_to_host_2d, &.{ 0, 0, 2, 2, 0, 0, 3 });
    d.cursor(Cmd.update_cursor, 5, 6, 3, 1, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 0, 0xff, 0, 0, 0, 0 }, display.cursor[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, display.cursor[cursor_size * 4 ..][0..4]);
    // The canvas's copy (the pool's) is opaque.
    const pixels = std.mem.sliceAsBytes(words)[@as(usize, g.find(3).?.pixels) * unit ..];
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0xff }, pixels[4..8]);
}

test "convert: every format to RGBA" {
    // The bytes 1, 2, 3, 4 in each format.
    const cases = .{
        .{ Format.b8g8r8a8, [4]u8{ 3, 2, 1, 4 } },
        .{ Format.b8g8r8x8, [4]u8{ 3, 2, 1, 0xff } },
        .{ Format.a8r8g8b8, [4]u8{ 2, 3, 4, 1 } },
        .{ Format.x8r8g8b8, [4]u8{ 2, 3, 4, 0xff } },
        .{ Format.a8b8g8r8, [4]u8{ 4, 3, 2, 1 } },
        .{ Format.x8b8g8r8, [4]u8{ 4, 3, 2, 0xff } },
        .{ Format.r8g8b8a8, [4]u8{ 1, 2, 3, 4 } },
        .{ Format.r8g8b8x8, [4]u8{ 1, 2, 3, 0xff } },
    };
    inline for (cases) |c| {
        // 11 pixels: the vector loop and the rest.
        var px: [11]u32 = @splat(std.mem.readInt(u32, &[_]u8{ 1, 2, 3, 4 }, .little));
        convert(c[0], &px);
        const want: [4]u8 = c[1];
        for (px) |p| try std.testing.expectEqualSlices(u8, &want, std.mem.asBytes(&p));
    }
    try std.testing.expectEqual(null, Format.of(5));
    try std.testing.expectEqual(Format.r8g8b8x8, Format.of(134));
}
