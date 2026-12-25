// gpu=virgl's renderer, in the display's worker (display-worker.js): carries out what the device
// (src/engine/dev/virtio/virgl.zig) puts into the ring in the shared memory, in order, with the
// canvas's WebGL 2 context, which it shares with the 2D Screen (display.js).
//
// The ring has the guest's contexts (made, destroyed, which resources each may use), its 3D
// resources (made, their backings in guest RAM, transfers to and from them), the command streams
// of Mesa's virgl driver (SUBMIT_3D) and which resource the scanout shows (and when it's ready:
// flush, which puts it on the canvas). After each entry the renderer says how far it got
// (Ring.done) and wakes vCPU 0's worker, which hands the replies the device held back to the guest.
//
// A flush is the guest's page flip, and the canvas takes one per animation frame of the display
// (vsync(), from display-worker.js), like a monitor with a FIFO of one frame: a flush is queued
// for the next animation frame, and the renderer goes on (the guest may render its next frame);
// a flush that comes while one is still queued stops the renderer: it's done, and the entries
// after it are taken, only once the queued frame is on the canvas. The guest's fences after it wait
// for that, and a DRM client (kmscube) or a compositor waits for its rendering's fence before its
// next flip, so they run at the browser's refresh rate instead of drawing frames nobody sees. A
// page without animation frames (hidden) goes on after FLIP_WAIT_MS.
//
// Every context of every guest process renders with the one WebGL context: their objects
// (shaders, states, surfaces, ...) are theirs, the resources are shared (that's how a Wayland
// client's buffers reach the compositor). The GL state is set in full before each draw.
//
// Mapping: a resource's memory row 0 is its texture's row 0, and Gallium's window coordinates are
// GL's (a viewport with a negative height flips gl_Position.y in the vertex shader instead).
// B8G8R8A8/X8 resources are RGBA8 textures: their bytes are swapped on the way in and out, an X
// format's alpha reads as 1. Shaders come as TGSI text (tgsi.js makes GLSL of them).
//
// Nothing in the ring is trusted: every handle, length, offset and size in a command stream is
// checked, backings must lie in guest RAM, and what the resources take is capped. A command that
// fails is skipped (and counted); if the WebGL context is lost, the renderer still takes every
// entry and says it's done, so the guest goes on (without pictures).
//
// With gpu=venus the ring also has the venus contexts' entries (Vulkan: their blobs, command
// streams): this hands them to venus.js (`venus`), in order; one it isn't done with yet (it waits
// for the GPU) holds the entries after it back.

import { linkTgsi, parseTgsi } from './tgsi.js';

// The ring (virgl.zig Ring) as u32 indexes, and its operations (virgl.zig Op).
const R_WRITE = 0;
const R_READ = 1;
const R_DONE = 2;
const R_CAPACITY = 4;
const R_STATE = 5;
const RING_DATA = 64;
const OP = { pad: 0, reset: 1, ctxCreate: 2, ctxDestroy: 3, ctxAttach: 4, ctxDetach: 5, resourceCreate: 6,
  resourceUnref: 7, attachBacking: 8, detachBacking: 9, toHost: 10, fromHost: 11, submit: 12, scanout: 13, flush: 14 };
const CAPSET_VENUS = 4; // a ctxCreate's capset: the context is venus.js's

// Limits (the device has its own on top: virgl.zig).
const MAX_HOST_BYTES = 1536 * 2 ** 20; // what textures and buffers (with their copies here) take
const MAX_BUFFER = 256 * 2 ** 20;
const MAX_OBJECTS = 65536; // per sub-context
const MAX_SUB_CONTEXTS = 16;
const MAX_SHADER_BYTES = 1 << 20;
const MAX_PROGRAMS = 512;
const MAX_FRAMEBUFFERS = 128;
const MAX_STAGING = 64 * 2 ** 20;
const MAX_DRAW_COUNT = 1 << 26;
const SLICE_MS = 40; // then the worker's other work (frames, captures) gets a turn
const FLIP_WAIT_MS = 100; // a flush waits this long at most for an animation frame (a hidden page has none)
const ATTRIBS = 16;
const SAMPLERS = 16; // per stage: fragment units 0-15, vertex 16-31
const MAX_UBOS = 12; // uniform buffers 1-12 a stage (0 is the constants): bindings stage * 12 + index - 1
const SO_BUFFERS = 4; // transform feedback buffers
const SO_OUTPUTS = 64;
const MAX_SO_SETS = 64;
const SRGB_FORMATS = new Set([100, 101, 104, 230]);

// Commands of a stream (virgl_protocol.h virgl_context_cmd) and objects.
const C = { nop: 0, createObject: 1, bindObject: 2, destroyObject: 3, setViewport: 4, setFramebuffer: 5,
  setVertexBuffers: 6, clear: 7, drawVbo: 8, inlineWrite: 9, setSamplerViews: 10, setIndexBuffer: 11,
  setConstantBuffer: 12, setStencilRef: 13, setBlendColor: 14, setScissor: 15, blit: 16, copyRegion: 17,
  bindSamplerStates: 18, beginQuery: 19, endQuery: 20, getQueryResult: 21, setPolygonStipple: 22, setClipState: 23,
  setSampleMask: 24, setStreamoutTargets: 25, setRenderCondition: 26, setUniformBuffer: 27, setSubCtx: 28,
  createSubCtx: 29, destroySubCtx: 30, bindShader: 31, setTessState: 32, setMinSamples: 33, setShaderBuffers: 34,
  setShaderImages: 35, memoryBarrier: 36, launchGrid: 37, setFramebufferNoAttach: 38, textureBarrier: 39,
  setAtomicBuffers: 40, setDebugFlags: 41, getQueryResultQbo: 42, transfer3d: 43, endTransfers: 44,
  copyTransfer3d: 45, setTweaks: 46, clearTexture: 47, pipeResourceCreate: 48, pipeResourceSetType: 49,
  getMemoryInfo: 50, sendStringMarker: 51, linkShader: 52, clearSurface: 62 };
const O = { blend: 1, rasterizer: 2, dsa: 3, shader: 4, vertexElements: 5, samplerView: 6, samplerState: 7,
  surface: 8, query: 9, streamoutTarget: 10, msaaSurface: 11 };
const STAGES = 2; // vertex (0) and fragment (1): Mesa gets no others (virgl.zig's caps)

// Gallium texture targets.
const T = { buffer: 0, t1d: 1, t2d: 2, t3d: 3, cube: 4, rect: 5, t1dArray: 6, t2dArray: 7, cubeArray: 8 };

// The formats the caps offer (virgl.zig Formats): texture formats as GL has them. kind: what the
// shaders get (f floats, i ints, u uints); channels and bits: the guest's layout, for readbacks of
// the formats that aren't 8 bits a channel (read: how they come out of readPixels).
function textureFormats(gl) {
  const rgba = { internal: gl.RGBA8, format: gl.RGBA, type: gl.UNSIGNED_BYTE, bytes: 4, view: Uint8Array };
  const srgb = { ...rgba, internal: gl.SRGB8_ALPHA8 };
  const formats = new Map([
    [1, { ...rgba, bgra: true }], // B8G8R8A8_UNORM
    [2, { ...rgba, bgra: true, noAlpha: true }], // B8G8R8X8_UNORM
    [7, { internal: gl.RGB565, format: gl.RGB, type: gl.UNSIGNED_SHORT_5_6_5, bytes: 2, view: Uint16Array, rgb565: true }],
    [64, { internal: gl.R8, format: gl.RED, type: gl.UNSIGNED_BYTE, bytes: 1, view: Uint8Array, channels: 1 }],
    [65, { internal: gl.RG8, format: gl.RG, type: gl.UNSIGNED_BYTE, bytes: 2, view: Uint8Array, channels: 2 }],
    [67, rgba], // R8G8B8A8_UNORM
    [134, { ...rgba, noAlpha: true }], // R8G8B8X8_UNORM
    [100, { ...srgb, bgra: true }], // B8G8R8A8_SRGB
    [101, { ...srgb, bgra: true, noAlpha: true }], // B8G8R8X8_SRGB
    [104, srgb], // R8G8B8A8_SRGB
    [230, { ...srgb, noAlpha: true }], // R8G8B8X8_SRGB
    // R10G10B10A2_UNORM: readPixels gives the guest's layout.
    [8, { internal: gl.RGB10_A2, format: gl.RGBA, type: gl.UNSIGNED_INT_2_10_10_10_REV, bytes: 4, view: Uint32Array,
      read: 'packed' }],
    [253, { internal: gl.RGB10_A2UI, format: gl.RGBA_INTEGER, type: gl.UNSIGNED_INT_2_10_10_10_REV, bytes: 4,
      view: Uint32Array, kind: 'u', read: 'u', channels: 4, bits: [10, 10, 10, 2] }],
    [28, { internal: gl.R32F, format: gl.RED, type: gl.FLOAT, bytes: 4, view: Float32Array, read: 'f', channels: 1, bits: 32, float32: true }],
    [29, { internal: gl.RG32F, format: gl.RG, type: gl.FLOAT, bytes: 8, view: Float32Array, read: 'f', channels: 2, bits: 32, float32: true }],
    [31, { internal: gl.RGBA32F, format: gl.RGBA, type: gl.FLOAT, bytes: 16, view: Float32Array, read: 'f', channels: 4, bits: 32, float32: true }],
    [91, { internal: gl.R16F, format: gl.RED, type: gl.HALF_FLOAT, bytes: 2, view: Uint16Array, read: 'f', channels: 1, bits: 16 }],
    [92, { internal: gl.RG16F, format: gl.RG, type: gl.HALF_FLOAT, bytes: 4, view: Uint16Array, read: 'f', channels: 2, bits: 16 }],
    [94, { internal: gl.RGBA16F, format: gl.RGBA, type: gl.HALF_FLOAT, bytes: 8, view: Uint16Array, read: 'f', channels: 4, bits: 16 }],
    // Sampled only (the caps don't offer reading them back).
    [124, { internal: gl.R11F_G11F_B10F, format: gl.RGB, type: gl.UNSIGNED_INT_10F_11F_11F_REV, bytes: 4, view: Uint32Array }],
    [125, { internal: gl.RGB9_E5, format: gl.RGB, type: gl.UNSIGNED_INT_5_9_9_9_REV, bytes: 4, view: Uint32Array }],
    [74, { internal: gl.R8_SNORM, format: gl.RED, type: gl.BYTE, bytes: 1, view: Int8Array }],
    [75, { internal: gl.RG8_SNORM, format: gl.RG, type: gl.BYTE, bytes: 2, view: Int8Array }],
    [77, { internal: gl.RGBA8_SNORM, format: gl.RGBA, type: gl.BYTE, bytes: 4, view: Int8Array }],
    [16, { internal: gl.DEPTH_COMPONENT16, format: gl.DEPTH_COMPONENT, type: gl.UNSIGNED_SHORT, bytes: 2, view: Uint16Array, depth: true }],
    [18, { internal: gl.DEPTH_COMPONENT32F, format: gl.DEPTH_COMPONENT, type: gl.FLOAT, bytes: 4, view: Float32Array, depth: true }],
    [19, { internal: gl.DEPTH24_STENCIL8, format: gl.DEPTH_STENCIL, type: gl.UNSIGNED_INT_24_8, bytes: 4, view: Uint32Array, depth: true, stencil: true, z24: true }],
    [21, { internal: gl.DEPTH24_STENCIL8, format: gl.DEPTH_STENCIL, type: gl.UNSIGNED_INT_24_8, bytes: 4, view: Uint32Array, depth: true, z24: true }],
    // Z32_FLOAT_S8X24_UINT: WebGL takes no data for it (rendered to, cleared and sampled only).
    [126, { internal: gl.DEPTH32F_STENCIL8, format: gl.DEPTH_STENCIL, type: gl.FLOAT_32_UNSIGNED_INT_24_8_REV, bytes: 8,
      view: Uint32Array, depth: true, stencil: true, noUpload: true }],
  ]);
  // Integers: R, RG and RGBA of 8, 16 and 32 bits, unsigned (177-) and signed (181-, ...).
  const ints = [[177, 8, 'u', gl.UNSIGNED_BYTE, Uint8Array, ['R8UI', 'RG8UI', null, 'RGBA8UI']],
    [181, 8, 'i', gl.BYTE, Int8Array, ['R8I', 'RG8I', null, 'RGBA8I']],
    [185, 16, 'u', gl.UNSIGNED_SHORT, Uint16Array, ['R16UI', 'RG16UI', null, 'RGBA16UI']],
    [189, 16, 'i', gl.SHORT, Int16Array, ['R16I', 'RG16I', null, 'RGBA16I']],
    [193, 32, 'u', gl.UNSIGNED_INT, Uint32Array, ['R32UI', 'RG32UI', null, 'RGBA32UI']],
    [197, 32, 'i', gl.INT, Int32Array, ['R32I', 'RG32I', null, 'RGBA32I']]];
  for (const [first, bits, kind, type, view, names] of ints) {
    for (const n of [1, 2, 4]) {
      formats.set(first + n - 1, { internal: gl[names[n - 1]], format: [gl.RED_INTEGER, gl.RG_INTEGER, 0, gl.RGBA_INTEGER][n - 1],
        type, bytes: (n * bits) / 8, view, kind, read: kind, channels: n, bits });
    }
  }
  for (const f of formats.values()) f.kind ??= 'f';
  return formats;
}

// Vertex formats: Mesa's virgl takes every plain non-fixed one; WebGL has these.
const VERTEX_FORMATS = new Map();
for (const [first, bits, kind] of [[28, 32, 'float'], [32, 32, 'unorm'], [36, 32, 'uscaled'], [40, 32, 'snorm'],
  [44, 32, 'sscaled'], [48, 16, 'unorm'], [52, 16, 'uscaled'], [56, 16, 'snorm'], [60, 16, 'sscaled'], [64, 8, 'unorm'],
  [69, 8, 'uscaled'], [74, 8, 'snorm'], [82, 8, 'sscaled'], [91, 16, 'float'], [177, 8, 'uint'], [181, 8, 'sint'],
  [185, 16, 'uint'], [189, 16, 'sint'], [193, 32, 'uint'], [197, 32, 'sint']]) {
  for (let n = 1; n <= 4; n++) VERTEX_FORMATS.set(first + n - 1, { size: n, bits, kind });
}

function vertexType(gl, f) {
  const signed = f.kind === 'snorm' || f.kind === 'sscaled' || f.kind === 'sint';
  if (f.kind === 'float') return f.bits === 32 ? gl.FLOAT : gl.HALF_FLOAT;
  if (f.bits === 8) return signed ? gl.BYTE : gl.UNSIGNED_BYTE;
  if (f.bits === 16) return signed ? gl.SHORT : gl.UNSIGNED_SHORT;
  return signed ? gl.INT : gl.UNSIGNED_INT;
}

class VirglError extends Error {}
const fail = (message) => {
  throw new VirglError(message);
};

const f64 = new Float64Array(1);
const f64words = new Uint32Array(f64.buffer);
const double = (lo, hi) => {
  f64words[0] = lo;
  f64words[1] = hi;
  return f64[0];
};

// A guest resource: a GL texture or (for buffers) a copy here that GL buffers are made from.
class Resource {
  constructor(id, f) {
    this.id = id;
    [this.target, this.format, this.bind, this.width, this.height, this.depth, this.arraySize, this.lastLevel,
      this.samples, this.flags] = f;
    this.backing = null;
    this.tex = null;
    this.glTarget = 0;
    this.fmt = null;
    this.data = null; // buffers: their bytes
    this.gl = {}; // buffers: GL buffers by use (vertex, index), each with its stale range
    this.hostBytes = 0;
    this.levels = 1;
    this.viewLevels = [0, 1000];
    this.dead = false;
  }

  levelSize(level) {
    const w = Math.max(1, this.width >> level);
    const h = this.target === T.t1d || this.target === T.t1dArray ? 1 : Math.max(1, this.height >> level);
    const d = this.target === T.t3d ? Math.max(1, this.depth >> level) : 1;
    return [w, h, d];
  }

  layers() {
    if (this.target === T.cube) return 6;
    if (this.target === T.t1dArray || this.target === T.t2dArray) return this.arraySize;
    return 1;
  }

  // A buffer's bytes [lo, hi) changed: every GL copy needs them again.
  stale(lo, hi) {
    for (const b of Object.values(this.gl)) {
      b.lo = Math.min(b.lo, lo);
      b.hi = Math.max(b.hi, hi);
    }
  }
}

// A backing: the guest RAM ranges ([RAM offset, length]) one after another.
class Backing {
  constructor(entries) {
    this.entries = entries;
    this.starts = [];
    let total = 0;
    for (const [, len] of entries) {
      this.starts.push(total);
      total += len;
    }
    this.total = total;
  }

  // Calls f(ramOffset, n, at) for the pieces of [off, off + n) (at: bytes before the piece).
  each(off, n, f) {
    if (off < 0 || n < 0 || off + n > this.total) fail('outside the backing');
    let lo = 0;
    let hi = this.entries.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (this.starts[mid] <= off) lo = mid;
      else hi = mid - 1;
    }
    let at = 0;
    for (let i = lo; at < n; i++) {
      const [ram, len] = this.entries[i];
      const rel = off + at - this.starts[i];
      const take = Math.min(len - rel, n - at);
      f(ram + rel, take, at);
      at += take;
    }
  }
}

class SubContext {
  constructor(id) {
    this.id = id;
    this.objects = new Map();
    this.blend = null;
    this.dsa = null;
    this.rasterizer = null;
    this.elements = null;
    this.shaders = [null, null];
    this.viewport = { sx: 1, sy: 1, sz: 0.5, tx: 1, ty: 1, tz: 0.5 };
    this.scissor = [0, 0, 0, 0];
    this.cbufs = [];
    this.zsurf = null;
    this.vbufs = [];
    this.ib = null;
    // Constant buffer 0 a stage: its words (SET_CONSTANT_BUFFER), or a buffer (SET_UNIFORM_BUFFER 0).
    this.consts = [new Uint32Array(0), new Uint32Array(0)];
    this.constBuffers = [null, null];
    // Uniform buffers 1-12 a stage: { res, offset, length }.
    this.ubos = [[], []];
    // Transform feedback: the targets bound (streamout target objects), queries counting.
    this.so = [];
    this.soSets = new Map(); // target handles -> the words written into each so far
    this.soFilled = null;
    this.queries = new Set();
    this.views = [[], []];
    this.samplers = [[], []];
    this.stencilRef = [0, 0];
    this.blendColor = [0, 0, 0, 0];
  }
}

// A guest context (a process's GL context, or more: its sub-contexts).
class Context {
  constructor(r, id) {
    this.r = r;
    this.id = id;
    this.attached = new Set();
    this.subs = new Map([[0, new SubContext(0)]]);
    this.sub = this.subs.get(0);
  }

  resource(handle) {
    if (!this.attached.has(handle)) fail(`resource ${handle} isn't the context's`);
    const res = this.r.resources.get(handle) ?? fail(`no resource ${handle}`);
    return res;
  }

  object(handle, type) {
    const o = this.sub.objects.get(handle);
    if (!o || o.type !== type) fail(`no object ${handle} of type ${type}`);
    return o;
  }

  destroy() {
    for (const sub of this.subs.values()) this.r.dropObjects(sub);
    this.subs.clear();
  }

  // One command stream: `words` (Uint32Array) and the same as floats.
  decode(words) {
    const floats = new Float32Array(words.buffer, words.byteOffset, words.length);
    let i = 0;
    while (i < words.length) {
      const h = words[i];
      const cmd = h & 0xff;
      const obj = (h >>> 8) & 0xff;
      const len = h >>> 16;
      if (i + 1 + len > words.length) {
        this.r.error(`command ${cmd} runs past the stream`);
        return;
      }
      try {
        this.r.commandCounts[((cmd & 63) << 4) | Math.min(obj, 15)]++;
        this.command(cmd, obj, len, words.subarray(i, i + 1 + len), floats.subarray(i, i + 1 + len));
      } catch (e) {
        this.r.error(`command ${cmd}: ${e.message}`, e);
      }
      i += 1 + len;
    }
  }

  command(cmd, obj, len, b, f) {
    const r = this.r;
    const sub = this.sub;
    const need = (n, exact = false) => {
      if (exact ? len !== n : len < n) fail(`length ${len}`);
    };
    switch (cmd) {
      case C.nop:
        return;
      case C.createObject:
        need(1);
        this.create(obj, len, b, f);
        return;
      case C.bindObject: {
        need(1);
        const handle = b[1];
        const o = handle ? this.object(handle, obj) : null;
        if (obj === O.blend) sub.blend = o;
        else if (obj === O.dsa) sub.dsa = o;
        else if (obj === O.rasterizer) sub.rasterizer = o;
        else if (obj === O.vertexElements) sub.elements = o;
        else fail(`can't bind object type ${obj}`);
        return;
      }
      case C.destroyObject: {
        need(1);
        const o = sub.objects.get(b[1]);
        if (!o) return;
        r.dropObject(o);
        sub.objects.delete(b[1]);
        if (sub.blend === o) sub.blend = null;
        if (sub.dsa === o) sub.dsa = null;
        if (sub.rasterizer === o) sub.rasterizer = null;
        if (sub.elements === o) sub.elements = null;
        for (let s = 0; s < STAGES; s++) {
          if (sub.shaders[s] === o) sub.shaders[s] = null;
          sub.views[s] = sub.views[s].map((v) => (v === o ? null : v));
          sub.samplers[s] = sub.samplers[s].map((v) => (v === o ? null : v));
        }
        sub.cbufs = sub.cbufs.map((v) => (v === o ? null : v));
        if (sub.zsurf === o) sub.zsurf = null;
        if (o.type === O.streamoutTarget) {
          sub.so = sub.so.map((v) => (v === o ? null : v));
          for (const key of sub.soSets.keys()) if (key.split(',').includes(String(b[1]))) sub.soSets.delete(key);
        }
        sub.queries.delete(o);
        return;
      }
      case C.setViewport:
        need(7);
        if (b[1] !== 0) return; // one viewport
        sub.viewport = { sx: f[2], sy: f[3], sz: f[4], tx: f[5], ty: f[6], tz: f[7] };
        return;
      case C.setFramebuffer: {
        need(2);
        const n = b[1];
        if (n > 8 || len !== n + 2) fail('bad framebuffer');
        sub.zsurf = b[2] ? this.object(b[2], O.surface) : null;
        sub.cbufs = [];
        for (let i = 0; i < n; i++) sub.cbufs.push(b[3 + i] ? this.object(b[3 + i], O.surface) : null);
        return;
      }
      case C.setFramebufferNoAttach:
        return;
      case C.setVertexBuffers: {
        if (len % 3 !== 0 || len / 3 > ATTRIBS) fail('bad vertex buffers');
        sub.vbufs = [];
        for (let i = 0; i < len / 3; i++) {
          const handle = b[3 + 3 * i];
          sub.vbufs.push(handle ? { stride: b[1 + 3 * i], offset: b[2 + 3 * i], res: this.resource(handle) } : null);
        }
        return;
      }
      case C.setIndexBuffer:
        if (len === 1 || (len === 3 && b[1] === 0)) {
          sub.ib = null;
          return;
        }
        need(3, true);
        if (![1, 2, 4].includes(b[2])) fail('bad index size');
        sub.ib = { res: this.resource(b[1]), size: b[2], offset: b[3] };
        return;
      case C.setConstantBuffer: {
        need(2);
        const stage = b[1];
        if (stage >= STAGES || b[2] !== 0) return;
        sub.consts[stage] = b.slice(3, 1 + len).subarray(0, 4096 * 4);
        sub.constBuffers[stage] = null;
        return;
      }
      case C.setUniformBuffer: {
        need(5);
        const [stage, index, offset, length, handle] = [b[1], b[2], b[3], b[4], b[5]];
        if (stage >= STAGES) return;
        if (index > MAX_UBOS) fail(`uniform buffer ${index}`);
        const res = handle ? this.resource(handle) : null;
        if (res && res.target !== T.buffer) fail(`resource ${handle} isn't a buffer`);
        const ubo = res ? { res, offset, length } : null;
        if (index === 0) sub.constBuffers[stage] = ubo;
        else sub.ubos[stage][index] = ubo;
        return;
      }
      case C.setStreamoutTargets: {
        need(1);
        const n = len - 1;
        if (n > SO_BUFFERS) fail('too many streamout targets');
        const targets = [];
        for (let i = 0; i < n; i++) targets.push(b[2 + i] ? this.object(b[2 + i], O.streamoutTarget) : null);
        sub.so = targets;
        sub.soFilled = null;
        if (!targets.some((t) => t)) return;
        // As virglrenderer does (Mesa's append bits are always 0): a set of targets bound again
        // goes on where it stopped (a pause and a resume), a new set starts at the targets' starts.
        const key = b.subarray(2, 2 + n).join(',');
        let filled = sub.soSets.get(key);
        if (!filled) {
          if (sub.soSets.size >= MAX_SO_SETS) sub.soSets.delete(sub.soSets.keys().next().value);
          filled = [0, 0, 0, 0];
          sub.soSets.set(key, filled);
        }
        sub.soFilled = filled;
        return;
      }
      case C.setSamplerViews:
      case C.bindSamplerStates: {
        need(2);
        const stage = b[1];
        const start = b[2];
        const n = len - 2;
        if (stage >= STAGES) return;
        if (start + n > SAMPLERS) fail('too many samplers');
        const list = cmd === C.setSamplerViews ? sub.views[stage] : sub.samplers[stage];
        const type = cmd === C.setSamplerViews ? O.samplerView : O.samplerState;
        for (let i = 0; i < n; i++) list[start + i] = b[3 + i] ? this.object(b[3 + i], type) : null;
        return;
      }
      case C.setStencilRef:
        need(1);
        sub.stencilRef = [b[1] & 0xff, (b[1] >>> 8) & 0xff];
        return;
      case C.setBlendColor:
        need(4);
        sub.blendColor = [f[1], f[2], f[3], f[4]];
        return;
      case C.setScissor:
        need(3);
        if (b[1] !== 0) return;
        sub.scissor = [b[2] & 0xffff, b[2] >>> 16, b[3] & 0xffff, b[3] >>> 16];
        return;
      case C.clear:
        need(8, true);
        r.clear(this, b[1], b.slice(2, 6), double(b[6], b[7]), b[8]);
        return;
      case C.clearSurface:
        need(10, true);
        r.clearSurface(this, b, f);
        return;
      case C.drawVbo:
        need(12);
        r.draw(this, { start: b[1], count: b[2], mode: b[3], indexed: b[4] !== 0, instances: b[5], indexBias: b[6] | 0,
          startInstance: b[7], restart: b[8] !== 0, restartIndex: b[9] });
        return;
      case C.inlineWrite:
        need(11);
        r.inlineWrite(this, b);
        return;
      case C.blit:
        need(21, true);
        r.blit(this, b);
        return;
      case C.copyRegion:
        need(13, true);
        r.copyRegion(this, b);
        return;
      case C.beginQuery: {
        need(1);
        const q = this.object(b[1], O.query);
        q.count = 0;
        q.overflow = false;
        q.begin = performance.now();
        sub.queries.add(q);
        return;
      }
      case C.endQuery:
      case C.getQueryResult: {
        need(1);
        const q = this.object(b[1], O.query);
        if (cmd === C.endQuery) {
          sub.queries.delete(q);
          q.end = performance.now();
        }
        r.queryDone(q);
        return;
      }
      case C.createSubCtx: {
        need(1);
        if (this.subs.has(b[1])) return;
        if (this.subs.size >= MAX_SUB_CONTEXTS) fail('too many sub-contexts');
        this.subs.set(b[1], new SubContext(b[1]));
        return;
      }
      case C.setSubCtx:
        need(1);
        this.sub = this.subs.get(b[1]) ?? fail(`no sub-context ${b[1]}`);
        return;
      case C.destroySubCtx: {
        need(1);
        const s = this.subs.get(b[1]);
        if (!s || b[1] === 0) return;
        r.dropObjects(s);
        this.subs.delete(b[1]);
        if (this.sub === s) this.sub = this.subs.get(0);
        return;
      }
      case C.bindShader: {
        need(2);
        const stage = b[2];
        if (stage >= STAGES) return;
        sub.shaders[stage] = b[1] ? this.object(b[1], O.shader) : null;
        return;
      }
      // State that doesn't apply here (or nothing to do).
      // Conditional rendering: occlusion queries always say something passed (queryDone), so draws
      // go on whatever the condition.
      case C.setRenderCondition:
      case C.setPolygonStipple:
      case C.setClipState:
      case C.setSampleMask:
      case C.setTessState:
      case C.setMinSamples:
      case C.memoryBarrier:
      case C.textureBarrier:
      case C.setDebugFlags:
      case C.endTransfers:
      case C.setTweaks:
      case C.sendStringMarker:
      case C.linkShader:
        return;
      default:
        fail(`unsupported command ${cmd}`);
    }
  }

  create(type, len, b, f) {
    const sub = this.sub;
    const handle = b[1];
    if (type === O.shader) {
      this.shaderChunk(len, b);
      return;
    }
    if (!handle) fail('object handle 0');
    if (sub.objects.has(handle)) fail(`object ${handle} exists`);
    if (sub.objects.size >= MAX_OBJECTS) fail('too many objects');
    let o;
    switch (type) {
      case O.blend:
        if (len < 3) fail('bad blend state');
        // Colour buffers' blend states: 0-7 with independent blending, else 0's for all.
        o = { s0: b[2], rt: Array.from({ length: 8 }, (_, i) => (b[2] & 1 ? b[4 + i] : b[4]) ?? 0) };
        break;
      case O.rasterizer:
        if (len < 9) fail('bad rasterizer state');
        o = { s0: b[2], pointSize: f[3], lineWidth: f[6], offsetUnits: f[7], offsetScale: f[8] };
        break;
      case O.dsa:
        if (len < 5) fail('bad depth-stencil-alpha state');
        o = { s0: b[2], s1: b[3], s2: b[4], alphaRef: f[5] ?? 0 };
        break;
      case O.vertexElements: {
        const n = (len - 1) / 4;
        if (!Number.isInteger(n) || n > ATTRIBS) fail('bad vertex elements');
        o = { elements: [] };
        for (let i = 0; i < n; i++) {
          const fmt = VERTEX_FORMATS.get(b[5 + 4 * i]) ?? null;
          o.elements.push({ offset: b[2 + 4 * i], divisor: b[3 + 4 * i], buffer: b[4 + 4 * i], fmt });
        }
        break;
      }
      case O.samplerView: {
        if (len < 6) fail('bad sampler view');
        const res = this.resource(b[2]);
        const swz = b[6];
        o = { res, format: b[3] & 0xffffff, layers: b[4], firstLevel: b[5] & 0xff, lastLevel: (b[5] >>> 8) & 0xff,
          swizzle: [swz & 7, (swz >>> 3) & 7, (swz >>> 6) & 7, (swz >>> 9) & 7] };
        break;
      }
      case O.samplerState:
        if (len < 5) fail('bad sampler state');
        o = { sampler: this.r.makeSampler(b[2], f[4], f[5]) };
        break;
      case O.surface:
      case O.msaaSurface: {
        if (len < 5) fail('bad surface');
        const res = this.resource(b[2]);
        o = { res, format: b[3], level: b[4], first: b[5] & 0xffff, last: b[5] >>> 16 };
        // The linear format's surface of an sRGB resource (GL_FRAMEBUFFER_SRGB off): written and
        // cleared without encoding.
        o.srgbRaw = SRGB_FORMATS.has(res.format) && !SRGB_FORMATS.has(o.format);
        break;
      }
      case O.query:
        if (len < 4) fail('bad query');
        o = { kind: b[2] & 0xffff, offset: b[3], res: this.resource(b[4]), count: 0, overflow: false, begin: 0, end: 0 };
        if (o.res.target !== T.buffer) fail('a query\'s resource must be a buffer');
        break;
      case O.streamoutTarget:
        if (len < 4) fail('bad streamout target');
        o = { res: this.resource(b[2]), offset: b[3], size: b[4] };
        if (o.res.target !== T.buffer) fail('a streamout target must be a buffer');
        break;
      default:
        fail(`unsupported object type ${type}`);
    }
    o.type = type;
    sub.objects.set(handle, o);
  }

  // A shader's text comes in chunks: the first has its length, the rest their offsets.
  shaderChunk(len, b) {
    if (len < 5) fail('bad shader');
    const sub = this.sub;
    const handle = b[1];
    const stage = b[2];
    const offlen = b[3];
    const soOutputs = b[5];
    if (!handle) fail('object handle 0');
    const cont = (offlen & 0x80000000) !== 0;
    if (!cont && soOutputs > SO_OUTPUTS) fail('too many stream outputs');
    const head = cont || !soOutputs ? 5 : 5 + 2 * soOutputs + 4;
    if (len < head) fail('bad shader');
    // Stream output (the vertex shader's transform feedback): strides (words), then a pair of words
    // an output (register, first component, components, buffer, offset in words; stream).
    let so = null;
    if (!cont && soOutputs && stage === 0) {
      so = { strides: Array.from(b.subarray(6, 10)), outputs: [] };
      for (let i = 0; i < soOutputs; i++) {
        const w = b[10 + 2 * i];
        const out = { register: w & 0xff, start: (w >>> 8) & 3, count: (w >>> 10) & 7, buffer: (w >>> 13) & 7,
          offset: w >>> 16 };
        if (out.count === 0 || out.start + out.count > 4 || out.buffer >= SO_BUFFERS) fail('bad stream output');
        so.outputs.push(out);
      }
    }
    const text = new Uint8Array(b.buffer, b.byteOffset + (head + 1) * 4, (len - head) * 4);
    let o;
    let at;
    if (!cont) {
      const total = offlen & 0x7fffffff;
      if (total > MAX_SHADER_BYTES) fail('shader too long');
      if (sub.objects.has(handle)) fail(`object ${handle} exists`);
      if (sub.objects.size >= MAX_OBJECTS) fail('too many objects');
      o = { type: O.shader, stage, text: new Uint8Array(total), filled: 0, parsed: null, error: null, so,
        serial: ++this.r.serial };
      sub.objects.set(handle, o);
      at = 0;
    } else {
      o = this.object(handle, O.shader);
      at = offlen & 0x7fffffff;
    }
    const n = Math.min(text.length, o.text.length - at);
    if (n < 0) fail('shader chunk outside the shader');
    o.text.set(text.subarray(0, n), at);
    o.filled = Math.max(o.filled, at + n);
  }
}

export class Renderer {
  // memory: the shared memory; ring, wake: the ring's and vCPU 0's wake word's addresses; ram,
  // ramBytes: guest RAM; screen: the display's Screen (its gl, null without WebGL 2); post(message):
  // to the page.
  constructor({ memory, ring, wake, ram, ramBytes, screen, post }) {
    this.u32 = new Uint32Array(memory.buffer, ring, RING_DATA / 4);
    this.i32 = new Int32Array(memory.buffer, ring, RING_DATA / 4);
    this.capacity = this.u32[R_CAPACITY];
    this.words = new Uint32Array(memory.buffer, ring + RING_DATA, this.capacity / 4);
    this.wake = new Int32Array(memory.buffer, wake, 1);
    // (Not a view of all of it: over a machine with gigabytes of RAM it may be longer than a browser's
    // typed arrays go.)
    this.buffer = memory.buffer;
    this.ram = ram;
    this.ramBytes = ramBytes;
    this.screen = screen;
    this.post = post;
    this.gl = screen?.gl ?? null;
    this.contexts = new Map();
    this.resources = new Map();
    this.hostBytes = 0;
    this.serial = 0;
    this.programs = new Map();
    this.framebuffers = new Map();
    this.commandCounts = new Uint32Array(64 * 16);
    this.scanout = null;
    this.queued = null; // the flush the next animation frame shows: flushed()
    this.flip = null; // the flush that waits for the queued one to be shown: { scanout, seq }
    this.flipTimer = 0;
    this.pending = null; // the Promise of the venus.js entry the ring waits for
    this.venus = null; // gpu=venus: venus.js's Venus, which takes its contexts' entries
    this.waiting = null; // the write position the loop waits to change (idle())
    this.queuedLoop = false; // a loop() is queued (again())
    this.staging = new ArrayBuffer(1 << 20);
    this.stats = { entries: 0, submits: 0, draws: 0, clears: 0, blits: 0, uploads: 0, readbacks: 0, presents: 0,
      programs: 0, shaderErrors: 0, errors: 0, lastErrors: [], skipped: 0 };
    this.lost = !this.gl;
    if (this.gl) this.initGl();
    Atomics.store(this.u32, R_STATE, this.lost ? 2 : 1);
    this.statsAt = 0;
  }

  initGl() {
    const gl = this.gl;
    this.formats = textureFormats(gl);
    this.vao = gl.createVertexArray();
    this.readFbo = gl.createFramebuffer();
    this.drawFbo = gl.createFramebuffer();
    this.scratchIndices = gl.createBuffer();
    this.enabledAttribs = new Set();
    this.maxTexture = gl.getParameter(gl.MAX_TEXTURE_SIZE);
    this.max3d = gl.getParameter(gl.MAX_3D_TEXTURE_SIZE);
    this.maxCube = gl.getParameter(gl.MAX_CUBE_MAP_TEXTURE_SIZE);
    this.maxLayers = gl.getParameter(gl.MAX_ARRAY_TEXTURE_LAYERS);
    this.maxDrawBuffers = gl.getParameter(gl.MAX_DRAW_BUFFERS);
    // Rendering to float formats, blending them (32 bits), filtering 32-bit floats, a blend state a
    // colour buffer: what WebGL 2 has only as extensions (without them: incomplete framebuffers,
    // no blending, nearest filtering, colour buffer 0's blend state for all).
    this.ext = {};
    for (const name of ['EXT_color_buffer_float', 'EXT_float_blend', 'OES_texture_float_linear', 'OES_draw_buffers_indexed']) {
      this.ext[name] = gl.getExtension(name);
    }
    this.tfo = gl.createTransformFeedback();
    this.scratchUbos = [];
    const canvas = gl.canvas;
    canvas.addEventListener?.('webglcontextlost', (e) => {
      e.preventDefault();
      this.loseContext('the WebGL context was lost');
    });
  }

  loseContext(why) {
    if (this.lost) return;
    this.lost = true;
    Atomics.store(this.u32, R_STATE, 2);
    console.warn(`virgl: ${why}; the guest goes on without pictures`);
  }

  error(message, e) {
    this.stats.errors++;
    if (this.stats.lastErrors.length >= 16) this.stats.lastErrors.shift();
    this.stats.lastErrors.push(message);
    if (this.stats.errors <= 20) console.warn(`virgl: ${message}`);
    if (e && !(e instanceof VirglError) && this.stats.errors <= 5) console.warn(e);
  }

  start() {
    this.loop();
  }

  // Takes the ring's entries until it's empty, a slice is up or a flush waits for the next
  // animation frame (vsync() goes on then), and else waits for more.
  loop() {
    if (this.flip || this.pending) return;
    const { any } = this.take();
    if (any) {
      if (this.screen && this.gl) this.screen.touched = true;
      this.wakeVcpu();
    }
    const now = performance.now();
    if (now - this.statsAt > 1000) {
      this.statsAt = now;
      this.post?.({ type: 'virgl', stats: this.statsNow() });
    }
    if (this.pending) return;
    if (this.flip) {
      this.flipTimer = setTimeout(() => this.vsync(), FLIP_WAIT_MS);
      return;
    }
    this.idle();
  }

  // What the loop does next: if the ring still has entries (the slice was up, or the device wrote
  // more meanwhile), it goes on after the worker's other work; else it waits for the device to
  // write more. Not by the write position take() saw: entries left behind when a slice was up
  // would wait for the device's next entry, which a guest waiting for one of their replies (a
  // mapped blob, a venus command stream) doesn't write. One wait at a time: the loop is entered
  // from several places (a venus entry done, vsync()).
  idle() {
    const write = Atomics.load(this.i32, R_WRITE);
    if (this.u32[R_READ] !== write >>> 0) {
      this.again();
      return;
    }
    // A wait already there wakes on the device's next write (or has: it waited on an older position).
    if (this.waiting !== null) return;
    const w = Atomics.waitAsync(this.i32, R_WRITE, write);
    if (!w.async) {
      this.again();
      return;
    }
    this.waiting = write;
    w.value.then(() => {
      this.waiting = null;
      this.loop();
    });
  }

  again() {
    if (this.queuedLoop) return;
    this.queuedLoop = true;
    setTimeout(() => {
      this.queuedLoop = false;
      this.loop();
    }, 0);
  }

  // Takes the ring's entries until it's empty, a slice is up, a flush waits for the next animation
  // frame or an entry of venus.js's isn't done yet (it returned a Promise: the entries after it wait
  // for it). venus.js calls this too, before it reads its own rings: the device's entries before
  // what the guest put into those come first. Returns whether it took any, and the write position.
  take() {
    const t0 = performance.now();
    let any = false;
    let write;
    if (this.flip || this.pending) return { any, write: Atomics.load(this.i32, R_WRITE) };
    for (;;) {
      write = Atomics.load(this.i32, R_WRITE);
      let read = this.u32[R_READ];
      if (read === write >>> 0) break;
      const at = (read % this.capacity) >>> 2;
      const len = this.words[at];
      if (len < 3 || at + len > this.words.length) {
        // The device writes the ring: this can't happen. Take everything, render nothing more.
        this.loseContext('the ring is corrupt');
        Atomics.store(this.u32, R_DONE, Atomics.load(this.u32, 3));
        Atomics.store(this.u32, R_READ, write >>> 0);
        any = true;
        break;
      }
      const op = this.words[at + 1];
      const seq = this.words[at + 2];
      if (op === OP.flush && this.queued) {
        // Done once the queued frame is on the canvas.
        this.stats.entries++;
        this.flip = { scanout: this.flushed(this.words[at + 3]), seq };
      } else if (op === OP.flush) {
        this.stats.entries++;
        this.queued = this.flushed(this.words[at + 3]);
        Atomics.store(this.u32, R_DONE, seq);
      } else if (op !== OP.pad) {
        this.stats.entries++;
        let result;
        try {
          result = this.entry(op, this.words.subarray(at + 3, at + len));
        } catch (e) {
          this.error(`ring entry ${op}: ${e.message}`, e);
        }
        if (result instanceof Promise) this.waitFor(result, seq);
        else Atomics.store(this.u32, R_DONE, seq);
      }
      read = (read + len * 4) >>> 0;
      Atomics.store(this.u32, R_READ, read);
      any = true;
      if (this.flip || this.pending || performance.now() - t0 > SLICE_MS) break;
    }
    return { any, write };
  }

  // An entry (venus.js's) is done once `promise` settles: then the ring goes on.
  waitFor(promise, seq) {
    this.pending = promise.catch((e) => this.error(`venus: ${e.message}`, e)).then(() => {
      this.pending = null;
      Atomics.store(this.u32, R_DONE, seq);
      this.wakeVcpu();
      this.loop();
    });
  }

  // vCPU 0's worker hands the replies to the guest after its next slice: wakes it if it sleeps.
  wakeVcpu() {
    Atomics.store(this.wake, 0, 1);
    Atomics.notify(this.wake, 0);
  }

  // The display's animation frame: the queued flush puts its resource on the canvas, and the flush
  // that waited for it is queued and done (the guest's replies after it go back), and the ring is
  // taken again.
  vsync() {
    const queued = this.queued;
    this.queued = null;
    if (queued && !this.lost) {
      try {
        this.present(queued);
      } catch (e) {
        this.error(`flush: ${e.message}`, e);
      }
    }
    const flip = this.flip;
    if (!flip) return;
    this.flip = null;
    clearTimeout(this.flipTimer);
    this.queued = flip.scanout;
    Atomics.store(this.u32, R_DONE, flip.seq);
    this.wakeVcpu();
    this.loop();
  }

  // The last shaders that failed (for the page's counters: what to look at).
  failed(what) {
    this.failures ??= [];
    if (this.failures.length >= 4) this.failures.shift();
    const cut = (t) => (typeof t === 'string' ? t.slice(0, 6000) : t);
    this.failures.push({ error: what.error, tgsi: Array.isArray(what.tgsi) ? what.tgsi.map(cut) : cut(what.tgsi),
      glsl: what.glsl && { vs: cut(what.glsl.vs), fs: cut(what.glsl.fs) } });
  }

  // The last programs linked and the last failures (Display.virglDump).
  dump() {
    const d = this.lastDraw;
    const draw = d && { info: d.info, inputs: [...d.inputs], elements: (d.sub.elements?.elements ?? []).map((e) => e && { ...e, fmt: e.fmt && { ...e.fmt } }),
      vbufs: d.sub.vbufs.map((vb) => vb && { stride: vb.stride, offset: vb.offset, handle: vb.res.handle, bytes: vb.res.data?.length,
        floats: vb.res.data && [...new Float32Array(vb.res.data.buffer, vb.res.data.byteOffset, Math.min(64, vb.res.data.length >> 2))] }),
      consts: d.sub.consts?.map((c) => c && [...new Float32Array(c.buffer, c.byteOffset, Math.min(64, c.length))]) };
    // Commands seen (by command.object type), for what a program sends.
    const commands = {};
    this.commandCounts.forEach((n, i) => {
      if (n) commands[`${i >> 4}.${i & 15}`] = n;
    });
    return { recent: this.recent ?? [], failures: this.failures ?? [], draw, commands, stats: this.statsNow(), ring: this.ringState(),
      venus: this.venus?.dump() ?? null };
  }

  // Where the ring is (for a guest that seems stuck): the device's write position, how far this
  // took and finished it, and what holds it back.
  ringState() {
    return { write: Atomics.load(this.u32, R_WRITE), read: Atomics.load(this.u32, R_READ), done: Atomics.load(this.u32, R_DONE),
      seq: Atomics.load(this.u32, 3), pending: !!this.pending, flip: !!this.flip, queued: !!this.queued, waiting: this.waiting,
      wake: Atomics.load(this.wake, 0) };
  }

  statsNow() {
    return { ...this.stats, lastErrors: [...this.stats.lastErrors], lost: this.lost, contexts: this.contexts.size,
      resources: this.resources.size, hostBytes: this.hostBytes, programCache: this.programs.size,
      failures: this.failures ?? [] };
  }

  entry(op, p) {
    // venus.js's contexts, their blobs and command streams.
    if (op === OP.reset) this.venus?.reset();
    else if (this.venus?.owns(op, p)) return this.venus.entry(op, p);
    else if (op === OP.ctxCreate && p[1] === CAPSET_VENUS) fail('venus isn\'t running');
    if (this.lost && op !== OP.reset && op !== OP.ctxCreate && op !== OP.ctxDestroy && op !== OP.ctxAttach &&
      op !== OP.ctxDetach && op !== OP.resourceUnref && op !== OP.resourceCreate && op !== OP.attachBacking &&
      op !== OP.detachBacking) {
      this.stats.skipped++;
      return;
    }
    switch (op) {
      case OP.reset:
        for (const c of this.contexts.values()) c.destroy();
        this.contexts.clear();
        for (const res of this.resources.values()) this.dropResource(res);
        this.resources.clear();
        this.scanout = null;
        return;
      case OP.ctxCreate:
        this.contexts.get(p[0])?.destroy();
        this.contexts.set(p[0], new Context(this, p[0]));
        return;
      case OP.ctxDestroy:
        this.contexts.get(p[0])?.destroy();
        this.contexts.delete(p[0]);
        return;
      case OP.ctxAttach:
        this.contexts.get(p[0])?.attached.add(p[1]);
        return;
      case OP.ctxDetach:
        this.contexts.get(p[0])?.attached.delete(p[1]);
        return;
      case OP.resourceCreate: {
        const old = this.resources.get(p[0]);
        if (old) this.unref(old);
        const res = new Resource(p[0], Array.from(p.subarray(1, 11)));
        this.resources.set(p[0], res);
        if (!this.lost) this.makeResource(res);
        else if (res.target === T.buffer) this.makeBuffer(res);
        return;
      }
      case OP.resourceUnref: {
        const res = this.resources.get(p[0]);
        if (res) this.unref(res);
        return;
      }
      case OP.attachBacking: {
        const res = this.resources.get(p[0]) ?? fail(`no resource ${p[0]}`);
        const n = p[1];
        if (p.length < 2 + 3 * n) fail('bad backing');
        const entries = [];
        for (let i = 0; i < n; i++) {
          const off = p[2 + 3 * i] + p[3 + 3 * i] * 2 ** 32;
          const len = p[4 + 3 * i];
          if (off + len > this.ramBytes) fail('backing outside RAM');
          entries.push([this.ram + off, len]);
        }
        res.backing = new Backing(entries);
        return;
      }
      case OP.detachBacking: {
        const res = this.resources.get(p[0]);
        if (res) res.backing = null;
        return;
      }
      case OP.toHost:
      case OP.fromHost: {
        const ctx = this.contexts.get(p[0]) ?? fail(`no context ${p[0]}`);
        const res = ctx.resource(p[1]);
        const t = { level: p[2], stride: p[3], layerStride: p[4], x: p[5], y: p[6], z: p[7], w: p[8], h: p[9], d: p[10],
          offset: p[11] + p[12] * 2 ** 32 };
        if (!res.backing) fail(`resource ${res.id} has no backing`);
        if (op === OP.toHost) this.toHost(res, t, res.backing, null);
        else this.fromHost(res, t);
        return;
      }
      case OP.submit: {
        const ctx = this.contexts.get(p[0]) ?? fail(`no context ${p[0]}`);
        const bytes = p[1];
        if (bytes % 4 !== 0 || bytes / 4 > p.length - 2) fail('bad command stream');
        this.stats.submits++;
        if (this.lost) return;
        ctx.decode(p.subarray(2, 2 + bytes / 4));
        return;
      }
      case OP.scanout:
        this.scanout = p[0] ? { id: p[0], x: p[1], y: p[2], w: p[3], h: p[4] } : null;
        return;
      default:
        fail(`unknown ring operation ${op}`);
    }
  }

  // Resources.

  charge(bytes) {
    if (this.hostBytes + bytes > MAX_HOST_BYTES) fail('the resources take too much memory');
    this.hostBytes += bytes;
    return bytes;
  }

  makeBuffer(res) {
    if (res.width > MAX_BUFFER) fail('buffer too large');
    res.hostBytes = this.charge(res.width * 2);
    res.data = new Uint8Array(res.width);
  }

  makeResource(res) {
    const gl = this.gl;
    if (res.target === T.buffer) {
      this.makeBuffer(res);
      return;
    }
    const fmt = this.formats.get(res.format);
    if (!fmt) fail(`resource ${res.id}: format ${res.format} isn't offered`);
    if (res.samples > 1) fail('multisampled resources aren\'t offered');
    const { width: w, height: h, depth: d } = res;
    const layers = res.layers();
    let target;
    let ok;
    switch (res.target) {
      case T.t1d:
      case T.t2d:
      case T.rect:
        target = gl.TEXTURE_2D;
        ok = w <= this.maxTexture && h <= this.maxTexture;
        break;
      case T.cube:
        target = gl.TEXTURE_CUBE_MAP;
        ok = w === h && w <= this.maxCube && res.arraySize === 6;
        break;
      case T.t3d:
        target = gl.TEXTURE_3D;
        ok = w <= this.max3d && h <= this.max3d && d <= this.max3d;
        break;
      case T.t1dArray:
      case T.t2dArray:
        target = gl.TEXTURE_2D_ARRAY;
        ok = w <= this.maxTexture && h <= this.maxTexture && layers <= this.maxLayers;
        break;
      default:
        ok = false;
    }
    if (!ok) fail(`resource ${res.id}: target ${res.target} ${w}x${h}x${d}x${layers} isn't possible`);
    const levels = Math.min(res.lastLevel + 1, Math.floor(Math.log2(Math.max(w, h, res.target === T.t3d ? d : 1))) + 1);
    res.hostBytes = this.charge(Math.ceil(w * (res.target === T.t1dArray ? 1 : h) * (res.target === T.t3d ? d : 1) * layers *
      fmt.bytes * (levels > 1 ? 4 / 3 : 1)));
    res.fmt = fmt;
    res.levels = levels;
    res.glTarget = target;
    res.tex = gl.createTexture();
    gl.bindTexture(target, res.tex);
    if (target === gl.TEXTURE_2D || target === gl.TEXTURE_CUBE_MAP) {
      gl.texStorage2D(target, levels, fmt.internal, w, res.target === T.t1d ? 1 : h);
    } else {
      gl.texStorage3D(target, levels, fmt.internal, w, res.target === T.t1dArray ? 1 : h,
        res.target === T.t3d ? d : layers);
    }
    gl.texParameteri(target, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
    gl.texParameteri(target, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
    gl.texParameteri(target, gl.TEXTURE_MAX_LEVEL, levels - 1);
    res.viewLevels = [0, levels - 1];
    if (gl.getError() !== gl.NO_ERROR) {
      gl.deleteTexture(res.tex);
      res.tex = null;
      fail(`resource ${res.id}: WebGL couldn't make its texture`);
    }
  }

  unref(res) {
    this.dropResource(res);
    this.resources.delete(res.id);
    for (const c of this.contexts.values()) c.attached.delete(res.id);
    if (this.scanout?.id === res.id) this.scanout = null;
  }

  dropResource(res) {
    res.dead = true;
    this.hostBytes -= res.hostBytes;
    res.hostBytes = 0;
    if (!this.gl) return;
    if (res.tex) this.gl.deleteTexture(res.tex);
    for (const b of Object.values(res.gl)) this.gl.deleteBuffer(b.buffer);
    res.tex = null;
    res.gl = {};
    res.data = null;
    for (const [key, fb] of this.framebuffers) {
      if (fb.resources.includes(res)) {
        this.gl.deleteFramebuffer(fb.fbo);
        this.framebuffers.delete(key);
      }
    }
  }

  dropObject(o) {
    if (o.type === O.samplerState && o.sampler && this.gl) this.gl.deleteSampler(o.sampler);
  }

  dropObjects(sub) {
    for (const o of sub.objects.values()) this.dropObject(o);
    sub.objects.clear();
  }

  // A GL buffer of `res` for `use` (vertex, index), up to date.
  glBuffer(res, use) {
    const gl = this.gl;
    let b = res.gl[use];
    const target = use === 'index' ? gl.ELEMENT_ARRAY_BUFFER : gl.ARRAY_BUFFER;
    if (!b) {
      b = { buffer: gl.createBuffer(), lo: 0, hi: res.width };
      res.gl[use] = b;
      gl.bindBuffer(target, b.buffer);
      gl.bufferData(target, res.width, gl.DYNAMIC_DRAW);
    } else {
      gl.bindBuffer(target, b.buffer);
    }
    if (b.hi > b.lo) {
      gl.bufferSubData(target, b.lo, res.data, b.lo, b.hi - b.lo);
      b.lo = Infinity;
      b.hi = 0;
    }
    return b.buffer;
  }

  stagingBytes(n) {
    if (n > MAX_STAGING) fail('transfer too large');
    if (this.staging.byteLength < n) this.staging = new ArrayBuffer(Math.max(n, this.staging.byteLength * 2));
    return new Uint8Array(this.staging, 0, n);
  }

  // A transfer's box, checked against the resource: { lw, lh, ld, rowBytes, stride, layerStride, ... }.
  box(res, t) {
    const [lw, lh, ld] = res.levelSize(t.level);
    if (t.level >= res.levels) fail('level out of range');
    let { x, y, z, w, h, d } = t;
    // 1D arrays have their layers in y (Gallium).
    if (res.target === T.t1dArray) [y, z, h, d] = [0, y, 1, h];
    const zMax = res.target === T.t3d ? ld : res.layers();
    if (w === 0 || h === 0 || d === 0 || x + w > lw || y + h > lh || z + d > zMax) fail('box out of range');
    const rowBytes = w * res.fmt.bytes;
    const stride = t.stride || lw * res.fmt.bytes;
    const layerStride = t.layerStride || stride * lh;
    if (stride < rowBytes || (d > 1 && layerStride < stride * (h - 1) + rowBytes)) fail('bad stride');
    return { x, y, z, w, h, d, rowBytes, stride, layerStride };
  }

  // Into the resource: from its backing (`src` a Backing) or from a command stream (`src` null,
  // `data` the bytes).
  toHost(res, t, backing, data) {
    if (res.target === T.buffer) {
      if (!res.data) return;
      const n = t.w;
      if (t.x + n > res.width) fail('outside the buffer');
      if (backing) {
        backing.each(t.offset, n, (ram, k, at) => res.data.set(new Uint8Array(this.buffer, ram, k), t.x + at));
      } else {
        if (data.length < n) fail('too little data');
        res.data.set(data.subarray(0, n), t.x);
      }
      res.stale(t.x, t.x + n);
      return;
    }
    if (!res.tex) return;
    if (res.fmt.noUpload) fail(`format ${res.format} takes no uploads in WebGL`);
    const gl = this.gl;
    const b = this.box(res, t);
    const fmt = res.fmt;
    const out = this.stagingBytes(b.rowBytes * b.h * b.d);
    for (let layer = 0; layer < b.d; layer++) {
      for (let row = 0; row < b.h; row++) {
        const from = t.offset + layer * b.layerStride + row * b.stride;
        const to = (layer * b.h + row) * b.rowBytes;
        if (backing) {
          backing.each(from, b.rowBytes, (ram, k, at) => out.set(new Uint8Array(this.buffer, ram, k), to + at));
        } else {
          if (from + b.rowBytes > data.length) fail('too little data');
          out.set(data.subarray(from, from + b.rowBytes), to);
        }
      }
    }
    convertIn(fmt, out);
    const view = new fmt.view(this.staging, 0, out.length / fmt.view.BYTES_PER_ELEMENT);
    gl.bindTexture(res.glTarget, res.tex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.pixelStorei(gl.UNPACK_ROW_LENGTH, 0);
    gl.pixelStorei(gl.UNPACK_IMAGE_HEIGHT, 0);
    gl.bindBuffer(gl.PIXEL_UNPACK_BUFFER, null);
    if (res.glTarget === gl.TEXTURE_2D) {
      gl.texSubImage2D(gl.TEXTURE_2D, t.level, b.x, b.y, b.w, b.h, fmt.format, fmt.type, view);
    } else if (res.glTarget === gl.TEXTURE_CUBE_MAP) {
      const per = (b.rowBytes * b.h) / fmt.view.BYTES_PER_ELEMENT;
      for (let i = 0; i < b.d; i++) {
        gl.texSubImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + b.z + i, t.level, b.x, b.y, b.w, b.h, fmt.format, fmt.type,
          view.subarray(i * per, (i + 1) * per));
      }
    } else {
      gl.texSubImage3D(res.glTarget, t.level, b.x, b.y, b.z, b.w, b.h, b.d, fmt.format, fmt.type, view);
    }
    this.stats.uploads++;
  }

  // Out of the resource into its backing.
  fromHost(res, t) {
    const backing = res.backing;
    if (res.target === T.buffer) {
      if (!res.data) return;
      if (t.x + t.w > res.width) fail('outside the buffer');
      backing.each(t.offset, t.w, (ram, k, at) => new Uint8Array(this.buffer, ram, k).set(res.data.subarray(t.x + at, t.x + at + k)));
      return;
    }
    if (!res.tex || res.fmt.depth) return;
    const gl = this.gl;
    const b = this.box(res, t);
    const fmt = res.fmt;
    // readPixels' format and type for the resource's (WebGL reads 8-bit ones as RGBA bytes, integer
    // ones as 32-bit RGBA, float ones as 32-bit float RGBA, RGB10A2 as it is).
    const n = b.w * b.h;
    let read;
    if (fmt.read === 'u') read = { format: gl.RGBA_INTEGER, type: gl.UNSIGNED_INT, bytes: 16, view: Uint32Array };
    else if (fmt.read === 'i') read = { format: gl.RGBA_INTEGER, type: gl.INT, bytes: 16, view: Int32Array };
    else if (fmt.read === 'f') read = { format: gl.RGBA, type: gl.FLOAT, bytes: 16, view: Float32Array };
    else if (fmt.read === 'packed') read = { format: gl.RGBA, type: fmt.type, bytes: 4, view: Uint32Array };
    else if (fmt.bytes <= 4 && fmt.view === Uint8Array || fmt.rgb565) read = { format: gl.RGBA, type: gl.UNSIGNED_BYTE, bytes: 4, view: Uint8Array };
    else fail(`format ${res.format} can't be read back`);
    const all = this.stagingBytes(n * read.bytes + b.rowBytes * b.h);
    const pixels = new read.view(all.buffer, 0, (n * read.bytes) / read.view.BYTES_PER_ELEMENT);
    const packed = all.subarray(n * read.bytes, n * read.bytes + b.rowBytes * b.h);
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.readFbo);
    gl.bindBuffer(gl.PIXEL_PACK_BUFFER, null);
    gl.pixelStorei(gl.PACK_ALIGNMENT, 1);
    gl.pixelStorei(gl.PACK_ROW_LENGTH, 0);
    for (let layer = 0; layer < b.d; layer++) {
      this.attach(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, res, t.level, b.z + layer);
      if (gl.checkFramebufferStatus(gl.READ_FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) fail('can\'t read the resource');
      gl.readPixels(b.x, b.y, b.w, b.h, read.format, read.type, pixels);
      const out = fmt.read ? packChannels(fmt, pixels, packed) : convertOut(fmt, pixels, packed);
      for (let row = 0; row < b.h; row++) {
        const from = t.offset + layer * b.layerStride + row * b.stride;
        const src = out.subarray(row * b.rowBytes, (row + 1) * b.rowBytes);
        backing.each(from, b.rowBytes, (ram, k, at) => new Uint8Array(this.buffer, ram, k).set(src.subarray(at, at + k)));
      }
    }
    this.attach(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, null, 0, 0);
    this.stats.readbacks++;
  }

  // Attaches level `level`, layer `layer` of `res` (null: nothing) to `fbTarget`'s `point`.
  attach(fbTarget, point, res, level, layer) {
    const gl = this.gl;
    if (!res || !res.tex) {
      gl.framebufferTexture2D(fbTarget, point, gl.TEXTURE_2D, null, 0);
      return;
    }
    if (res.glTarget === gl.TEXTURE_2D) gl.framebufferTexture2D(fbTarget, point, gl.TEXTURE_2D, res.tex, level);
    else if (res.glTarget === gl.TEXTURE_CUBE_MAP) gl.framebufferTexture2D(fbTarget, point, gl.TEXTURE_CUBE_MAP_POSITIVE_X + Math.min(layer, 5), res.tex, level);
    else gl.framebufferTextureLayer(fbTarget, point, res.tex, level, layer);
  }

  inlineWrite(ctx, b) {
    const res = ctx.resource(b[1]);
    const t = { level: b[2], stride: b[4], layerStride: b[5], x: b[6], y: b[7], z: b[8], w: b[9], h: b[10], d: b[11],
      offset: 0 };
    const data = new Uint8Array(b.buffer, b.byteOffset + 12 * 4, (b.length - 12) * 4);
    this.toHost(res, t, null, data);
  }

  // A query's result into its resource (virgl_host_query_state: state 1 done, size, result).
  // Occlusion: something passed (WebGL has no counts it could wait for); times: the renderer's
  // clock (ns); primitives: counted by the draws (draw()).
  queryDone(q) {
    const res = q.res;
    if (!res.data || q.offset + 16 > res.width) return;
    const v = new DataView(new ArrayBuffer(16));
    v.setUint32(0, 1, true);
    v.setUint32(4, 8, true);
    const ns = (ms) => BigInt(Math.round(ms * 1e6));
    let value = 0n;
    switch (q.kind) {
      case 0: // occlusion counter
      case 1: // occlusion predicate
      case 11: // the same, conservative
      case 9: // GPU finished
        value = 1n;
        break;
      case 2: // timestamp
        value = ns(performance.timeOrigin + performance.now());
        break;
      case 4: // time elapsed
        value = ns(Math.max(0, (q.end || performance.now()) - q.begin));
        break;
      case 5: // primitives generated
      case 6: // primitives emitted
      case 7: // stream output statistics
        value = BigInt(q.count);
        break;
      case 8: // stream output overflow
      case 12:
        value = q.overflow ? 1n : 0n;
        break;
      default: // 3 timestamp disjoint, 10 pipeline statistics
        break;
    }
    v.setBigUint64(8, value, true);
    const bytes = new Uint8Array(v.buffer);
    res.data.set(bytes, q.offset);
    res.stale(q.offset, q.offset + 16);
    res.backing?.each(q.offset, 16, (ram, k, at) => new Uint8Array(this.buffer, ram, k).set(bytes.subarray(at, at + k)));
  }

  // Samplers and framebuffers.

  makeSampler(s0, minLod, maxLod) {
    const gl = this.gl;
    if (!gl) return null;
    const WRAP = [gl.REPEAT, gl.CLAMP_TO_EDGE, gl.CLAMP_TO_EDGE, gl.CLAMP_TO_EDGE, gl.MIRRORED_REPEAT, gl.MIRRORED_REPEAT,
      gl.MIRRORED_REPEAT, gl.MIRRORED_REPEAT];
    const s = gl.createSampler();
    gl.samplerParameteri(s, gl.TEXTURE_WRAP_S, WRAP[s0 & 7]);
    gl.samplerParameteri(s, gl.TEXTURE_WRAP_T, WRAP[(s0 >>> 3) & 7]);
    gl.samplerParameteri(s, gl.TEXTURE_WRAP_R, WRAP[(s0 >>> 6) & 7]);
    const linear = (s0 >>> 9) & 1;
    const mip = (s0 >>> 11) & 3;
    const MIN = [[gl.NEAREST_MIPMAP_NEAREST, gl.LINEAR_MIPMAP_NEAREST], [gl.NEAREST_MIPMAP_LINEAR, gl.LINEAR_MIPMAP_LINEAR],
      [gl.NEAREST, gl.LINEAR], [gl.NEAREST, gl.LINEAR]];
    gl.samplerParameteri(s, gl.TEXTURE_MIN_FILTER, MIN[mip][linear]);
    gl.samplerParameteri(s, gl.TEXTURE_MAG_FILTER, (s0 >>> 13) & 1 ? gl.LINEAR : gl.NEAREST);
    if ((s0 >>> 15) & 1) {
      gl.samplerParameteri(s, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE);
      gl.samplerParameteri(s, gl.TEXTURE_COMPARE_FUNC, gl.NEVER + ((s0 >>> 16) & 7));
    }
    if (Number.isFinite(minLod)) gl.samplerParameterf(s, gl.TEXTURE_MIN_LOD, minLod);
    if (Number.isFinite(maxLod)) gl.samplerParameterf(s, gl.TEXTURE_MAX_LOD, maxLod);
    return s;
  }

  // The framebuffer for the sub-context's surfaces (made once per set of attachments): { fbo,
  // width, height, cbufs (their formats), complete }, or null without attachments.
  framebuffer(sub) {
    const gl = this.gl;
    const surfaces = [...sub.cbufs, sub.zsurf];
    const live = (s) => s && s.res.tex && !s.res.dead;
    if (!surfaces.some(live)) return null;
    const key = surfaces.map((s) => (live(s) ? `${s.res.id}.${s.level}.${s.first}` : '-')).join('/');
    let fb = this.framebuffers.get(key);
    if (fb) {
      // Most recently used last.
      this.framebuffers.delete(key);
      this.framebuffers.set(key, fb);
      return fb;
    }
    if (this.framebuffers.size >= MAX_FRAMEBUFFERS) {
      const [oldKey, old] = this.framebuffers.entries().next().value;
      gl.deleteFramebuffer(old.fbo);
      this.framebuffers.delete(oldKey);
    }
    const fbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
    let width = Infinity;
    let height = Infinity;
    const drawBuffers = [];
    const resources = [];
    const formats = [];
    sub.cbufs.forEach((s, i) => {
      if (i >= this.maxDrawBuffers) return;
      if (live(s) && !s.res.fmt.depth) {
        this.attach(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0 + i, s.res, s.level, s.first);
        const [w, h] = s.res.levelSize(s.level);
        width = Math.min(width, w);
        height = Math.min(height, h);
        drawBuffers.push(gl.COLOR_ATTACHMENT0 + i);
        resources.push(s.res);
        formats.push(s.res.fmt);
      } else {
        drawBuffers.push(gl.NONE);
        formats.push(null);
      }
    });
    let depthStencil = false;
    if (live(sub.zsurf) && sub.zsurf.res.fmt.depth) {
      const s = sub.zsurf;
      depthStencil = !!s.res.fmt.stencil || s.res.fmt.z24;
      this.attach(gl.FRAMEBUFFER, depthStencil ? gl.DEPTH_STENCIL_ATTACHMENT : gl.DEPTH_ATTACHMENT, s.res, s.level, s.first);
      const [w, h] = s.res.levelSize(s.level);
      width = Math.min(width, w);
      height = Math.min(height, h);
      resources.push(s.res);
    }
    gl.drawBuffers(drawBuffers.length ? drawBuffers : [gl.NONE]);
    const complete = gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
    fb = { fbo, width, height, formats, resources, complete, depthStencil, stencil: !!sub.zsurf?.res.fmt?.stencil };
    this.framebuffers.set(key, fb);
    return fb;
  }

  // Draws.

  clear(ctx, buffers, colour, depth, stencil) {
    const gl = this.gl;
    const sub = ctx.sub;
    const fb = this.framebuffer(sub);
    if (!fb || !fb.complete) return;
    gl.bindFramebuffer(gl.FRAMEBUFFER, fb.fbo);
    gl.disable(gl.SCISSOR_TEST);
    gl.disable(gl.RASTERIZER_DISCARD);
    gl.colorMask(true, true, true, true);
    for (let i = 0; i < fb.formats.length; i++) {
      if (buffers & (4 << i) && fb.formats[i]) this.clearColour(i, fb.formats[i], colour, sub.cbufs[i]?.srgbRaw);
    }
    const d = buffers & 1;
    const s = buffers & 2 && fb.stencil;
    if (d) gl.depthMask(true);
    if (s) gl.stencilMask(0xff);
    if (d && s) gl.clearBufferfi(gl.DEPTH_STENCIL, 0, depth, stencil);
    else if (d) gl.clearBufferfv(gl.DEPTH, 0, [depth]);
    else if (s) gl.clearBufferiv(gl.STENCIL, 0, [stencil]);
    this.stats.clears++;
  }

  // Colour buffer `i` (of format `fmt`) to `words` (a pipe_color_union: floats, or ints).
  // raw: an sRGB buffer cleared to `words` as they are (WebGL encodes: decoded first).
  clearColour(i, fmt, words, raw) {
    const gl = this.gl;
    if (fmt.kind === 'u') gl.clearBufferuiv(gl.COLOR, i, new Uint32Array(words));
    else if (fmt.kind === 'i') gl.clearBufferiv(gl.COLOR, i, new Int32Array(words.buffer, words.byteOffset, 4));
    else {
      const c = Float32Array.from(new Float32Array(words.buffer, words.byteOffset, 4));
      if (raw) {
        for (let k = 0; k < 3; k++) {
          const x = Math.min(1, Math.max(0, c[k]));
          c[k] = x <= 0.04045 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4;
        }
      }
      gl.clearBufferfv(gl.COLOR, i, c);
    }
  }

  clearSurface(ctx, b, f) {
    const gl = this.gl;
    const surf = ctx.object(b[2], O.surface);
    const res = surf.res;
    if (!res.tex) return;
    const buffers = (b[1] >>> 1) & 7;
    const fbo = this.drawFbo;
    gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
    const point = res.fmt.depth ? (res.fmt.stencil || res.fmt.z24 ? gl.DEPTH_STENCIL_ATTACHMENT : gl.DEPTH_ATTACHMENT) : gl.COLOR_ATTACHMENT0;
    this.attach(gl.FRAMEBUFFER, point, res, surf.level, surf.first);
    gl.drawBuffers([res.fmt.depth ? gl.NONE : gl.COLOR_ATTACHMENT0]);
    if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE) {
      gl.enable(gl.SCISSOR_TEST);
      gl.scissor(b[7], b[8], b[9], b[10]);
      gl.disable(gl.RASTERIZER_DISCARD);
      gl.colorMask(true, true, true, true);
      gl.depthMask(true);
      gl.stencilMask(0xff);
      if (!res.fmt.depth) this.clearColour(0, res.fmt, b.slice(3, 7), surf.srgbRaw);
      else {
        const depth = double(b[3], b[4]);
        if (buffers & 1 && buffers & 2 && res.fmt.stencil) gl.clearBufferfi(gl.DEPTH_STENCIL, 0, depth, b[5]);
        else if (buffers & 1) gl.clearBufferfv(gl.DEPTH, 0, [depth]);
        else if (buffers & 2 && res.fmt.stencil) gl.clearBufferiv(gl.STENCIL, 0, [b[5]]);
      }
    }
    this.attach(gl.FRAMEBUFFER, point, null, 0, 0);
    this.stats.clears++;
  }

  // The linked program for the bound shaders and the draw's variant, or null.
  program(sub, fb) {
    const gl = this.gl;
    const [vs, fs] = sub.shaders;
    if (!vs || !fs) return null;
    for (const s of [vs, fs]) {
      if (s.parsed || s.error) continue;
      if (s.filled < s.text.length) return null;
      try {
        const end = s.text.indexOf(0);
        s.source = new TextDecoder().decode(end >= 0 ? s.text.subarray(0, end) : s.text);
        s.text = null;
        s.parsed = parseTgsi(s.source);
      } catch (e) {
        s.error = e.message;
        this.stats.shaderErrors++;
        this.error(`shader: ${e.message}`);
        this.failed({ error: e.message, tgsi: s.source });
      }
    }
    if (vs.error || fs.error) return null;
    const swizzles = [0, 1].map((stage) => (stage === 0 ? vs : fs).parsed.samplers.size === 0 ? [] :
      [...Array(SAMPLERS).keys()].map((i) => this.swizzle(sub.views[stage][i])));
    const alphaFunc = sub.dsa && (sub.dsa.s0 >>> 8) & 1 ? (sub.dsa.s0 >>> 9) & 7 : 7;
    const cbufs = fb ? fb.formats.length : 1;
    // What the colour buffers and the vertex inputs hold (WebGL wants the shader's types to match).
    const cbufTypes = fb ? fb.formats.map((f, i) => (sub.cbufs[i]?.srgbRaw ? 'r' : f?.kind ?? 'f')) : [];
    const elements = sub.elements?.elements ?? [];
    const attribTypes = [...vs.parsed.inputs.keys()].map((i) => {
      const kind = elements[i]?.fmt?.kind;
      return kind === 'uint' ? 'u' : kind === 'sint' ? 'i' : 'f';
    });
    const attribs = [];
    [...vs.parsed.inputs.keys()].forEach((i, n) => (attribs[i] = attribTypes[n]));
    const flatshade = (sub.rasterizer?.s0 ?? 0) & 1;
    const key = `${vs.serial}/${fs.serial}/${swizzles[0].join(',')}/${swizzles[1].join(',')}/${alphaFunc}/${cbufs}/` +
      `${cbufTypes.join('')}/${attribTypes.join('')}/${flatshade}`;
    let p = this.programs.get(key);
    if (p !== undefined) return p;
    if (this.programs.size >= MAX_PROGRAMS) {
      const [oldKey, old] = this.programs.entries().next().value;
      if (old) gl.deleteProgram(old.program);
      this.programs.delete(oldKey);
    }
    p = null;
    try {
      const glsl = linkTgsi(vs.parsed, fs.parsed, { swizzles: { vs: swizzles[0], fs: swizzles[1] }, alphaFunc, cbufs,
        cbufTypes, attribTypes: attribs, flatshade, so: vs.so });
      if (glsl.xfb?.error) this.error(`transform feedback: ${glsl.xfb.error}`);
      p = this.link(glsl);
      this.recent ??= [];
      if (this.recent.length >= 8) this.recent.shift();
      this.recent.push({ tgsi: [vs.source, fs.source], glsl });
    } catch (e) {
      this.stats.shaderErrors++;
      this.error(`program: ${e.message}`);
      this.failed({ error: e.message, tgsi: [vs.source, fs.source], glsl: this.lastGlsl ?? null });
      this.lastGlsl = null;
    }
    this.programs.set(key, p);
    return p;
  }

  link(glsl) {
    const gl = this.gl;
    const compile = (type, text) => {
      const s = gl.createShader(type);
      gl.shaderSource(s, text);
      gl.compileShader(s);
      return s;
    };
    const vs = compile(gl.VERTEX_SHADER, glsl.vs);
    const fs = compile(gl.FRAGMENT_SHADER, glsl.fs);
    const program = gl.createProgram();
    gl.attachShader(program, vs);
    gl.attachShader(program, fs);
    const xfb = glsl.xfb && !glsl.xfb.error ? glsl.xfb : null;
    if (xfb) {
      gl.transformFeedbackVaryings(program, xfb.varyings.map((v) => v.name),
        xfb.mode === 'separate' ? gl.SEPARATE_ATTRIBS : gl.INTERLEAVED_ATTRIBS);
    }
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
      const log = (gl.getShaderInfoLog(vs) || '') + (gl.getShaderInfoLog(fs) || '') + (gl.getProgramInfoLog(program) || '');
      gl.deleteProgram(program);
      gl.deleteShader(vs);
      gl.deleteShader(fs);
      this.lastGlsl = glsl;
      fail(`link: ${log.slice(0, 400)}`);
    }
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    gl.useProgram(program);
    const loc = (name) => gl.getUniformLocation(program, name);
    for (const i of glsl.samplers.fs) gl.uniform1i(loc(`fs_s${i}`), i);
    for (const i of glsl.samplers.vs) gl.uniform1i(loc(`vs_s${i}`), SAMPLERS + i);
    // Uniform buffers: stage * 12 + index - 1 (and the size each needs bound).
    const ubos = [[], []];
    ['vs', 'fs'].forEach((p, stage) => {
      for (const d of glsl.ubos[p]) {
        const block = gl.getUniformBlockIndex(program, `${p}_b${d}`);
        if (block === gl.INVALID_INDEX) continue;
        const binding = stage * MAX_UBOS + d - 1;
        gl.uniformBlockBinding(program, block, binding);
        ubos[stage].push({ index: d, binding, size: gl.getActiveUniformBlockParameter(program, block, gl.UNIFORM_BLOCK_DATA_SIZE) });
      }
    });
    this.stats.programs++;
    return { program, samplers: glsl.samplers, inputs: glsl.inputs, consts: [glsl.consts.vs, glsl.consts.fs],
      constLoc: [loc('vs_c'), loc('fs_c')], vsAdj: loc('vs_adj'), fsAdj: loc('fs_adj'), ubos,
      levelLoc: [glsl.levels.vs ? loc('vs_lv') : null, glsl.levels.fs ? loc('fs_lv') : null], xfb,
      attribTypes: glsl.attribTypes };
  }

  // A sampler view's swizzle (with an X format's alpha as 1) as tgsi.js's four digits.
  swizzle(view) {
    if (!view || !view.res.fmt) return '0123';
    const fmt = view.res.fmt;
    return view.swizzle.map((s) => (s === 3 && fmt.noAlpha ? 5 : s > 5 ? 4 : s)).join('');
  }

  draw(ctx, info) {
    const gl = this.gl;
    const sub = ctx.sub;
    if (info.mode > 6 || info.count === 0 || info.count > MAX_DRAW_COUNT) return;
    let fb = this.framebuffer(sub);
    // Without colour or depth buffers a draw still feeds transform feedback: on the canvas's
    // framebuffer (WebGL wants a complete one), with rasterization off.
    const noFb = !fb || !fb.complete;
    if (noFb) {
      if (!sub.so.some((t) => t)) return;
      fb = { fbo: null, width: 1, height: 1, formats: [], complete: true };
    }
    const p = this.program(sub, noFb ? null : fb);
    if (!p) return;
    gl.bindFramebuffer(gl.FRAMEBUFFER, fb.fbo);
    gl.useProgram(p.program);
    gl.bindVertexArray(this.vao);

    this.lastDraw = { sub, info, inputs: p.inputs };
    // Vertex attributes: element i feeds IN[i] (integer ones as integers: the shader has them so).
    const elements = sub.elements?.elements ?? [];
    const used = new Set();
    for (const i of p.inputs) {
      const e = elements[i];
      const vb = e && sub.vbufs[e.buffer];
      const type = p.attribTypes[i] ?? 'f';
      if (!e || !e.fmt || !vb || vb.res.dead || !vb.res.data || vb.stride > 255) {
        gl.disableVertexAttribArray(i);
        if (type === 'u') gl.vertexAttribI4ui(i, 0, 0, 0, 1);
        else if (type === 'i') gl.vertexAttribI4i(i, 0, 0, 0, 1);
        else gl.vertexAttrib4f(i, 0, 0, 0, 1);
        continue;
      }
      gl.bindBuffer(gl.ARRAY_BUFFER, this.glBuffer(vb.res, 'vertex'));
      if (type !== 'f') {
        gl.vertexAttribIPointer(i, e.fmt.size, vertexType(gl, e.fmt), vb.stride, vb.offset + e.offset);
      } else {
        const normalized = e.fmt.kind === 'unorm' || e.fmt.kind === 'snorm';
        gl.vertexAttribPointer(i, e.fmt.size, vertexType(gl, e.fmt), normalized, vb.stride, vb.offset + e.offset);
      }
      gl.vertexAttribDivisor(i, e.divisor);
      gl.enableVertexAttribArray(i);
      used.add(i);
    }
    for (const i of this.enabledAttribs) if (!used.has(i)) gl.disableVertexAttribArray(i);
    this.enabledAttribs = used;

    // Textures and samplers (and the views' levels, for TXQ).
    for (let stage = 0; stage < STAGES; stage++) {
      const levels = p.levelLoc[stage] ? new Int32Array(SAMPLERS) : null;
      for (const i of p.samplers[stage === 0 ? 'vs' : 'fs']) {
        const unit = (stage === 0 ? SAMPLERS : 0) + i;
        const view = sub.views[stage][i];
        const res = view?.res;
        gl.activeTexture(gl.TEXTURE0 + unit);
        if (res && res.tex && !res.dead) {
          gl.bindTexture(res.glTarget, res.tex);
          const base = Math.min(view.firstLevel, res.levels - 1);
          const max = Math.max(base, Math.min(view.lastLevel, res.levels - 1));
          if (res.viewLevels[0] !== base || res.viewLevels[1] !== max) {
            gl.texParameteri(res.glTarget, gl.TEXTURE_BASE_LEVEL, base);
            gl.texParameteri(res.glTarget, gl.TEXTURE_MAX_LEVEL, max);
            res.viewLevels = [base, max];
          }
          if (levels) levels[i] = max - base + 1;
        } else {
          gl.bindTexture(gl.TEXTURE_2D, null);
        }
        gl.bindSampler(unit, sub.samplers[stage][i]?.sampler ?? null);
      }
      if (levels) gl.uniform1iv(p.levelLoc[stage], levels);
    }
    gl.activeTexture(gl.TEXTURE0);

    // Constants (as words: the shaders take integers from them too) and uniform buffers.
    for (let stage = 0; stage < STAGES; stage++) {
      const n = p.consts[stage];
      if (n && p.constLoc[stage]) {
        let data = sub.consts[stage];
        const cb = sub.constBuffers[stage];
        if (cb) data = this.bufferWords(cb, n * 16);
        if (data.length < n * 4) {
          const padded = new Uint32Array(n * 4);
          padded.set(data);
          data = padded;
        }
        gl.uniform4uiv(p.constLoc[stage], data, 0, n * 4);
      }
      for (const u of p.ubos[stage]) this.bindUbo(sub.ubos[stage][u.index], u);
    }

    // Fixed-function state.
    const vp = sub.viewport;
    const rs = sub.rasterizer ?? { s0: (1 << 1) | (1 << 29), pointSize: 1, lineWidth: 1, offsetUnits: 0, offsetScale: 0 };
    const halfz = (rs.s0 >>> 2) & 1;
    const flip = vp.sy < 0 ? -1 : 1;
    gl.viewport(Math.round(vp.tx - Math.abs(vp.sx)), Math.round(vp.ty - Math.abs(vp.sy)), Math.round(2 * Math.abs(vp.sx)),
      Math.round(2 * Math.abs(vp.sy)));
    if (halfz) gl.depthRange(vp.tz, vp.tz + vp.sz);
    else gl.depthRange(vp.tz - vp.sz, vp.tz + vp.sz);
    gl.uniform4f(p.vsAdj, flip, halfz, rs.pointSize || 1, info.indexed ? info.indexBias : 0);
    // gl_FragCoord.y to the fragment shader's convention: see tgsi.js.
    const fsProps = sub.shaders[1].parsed.props;
    const lower = fsProps.FS_COORD_ORIGIN === 'LOWER_LEFT';
    const integer = fsProps.FS_COORD_PIXEL_CENTER === 'INTEGER';
    const fsA = lower ? -1 : 1;
    const fsB = (lower ? fb.height : 0) - (integer ? 0.5 : 0);
    gl.uniform4f(p.fsAdj, fsA, fsB, sub.dsa?.alphaRef ?? 0, 0);
    this.applyRasterizer(rs, sub);
    this.applyDsa(sub);
    this.applyBlend(sub, fb);
    if (noFb) gl.enable(gl.RASTERIZER_DISCARD);

    // The draw.
    const mode = info.mode; // PIPE_PRIM_* 0-6 are GL's
    const instances = Math.max(1, info.instances);
    let indices = null;
    if (info.indexed) {
      indices = this.indices(sub, info);
      if (!indices) return;
    }
    const xfb = this.beginXfb(sub, p, info, instances);
    const run = (first, count, n) => {
      if (indices) gl.drawElementsInstanced(mode, count, indices.type, indices.offset + first * indices.size, n);
      else gl.drawArraysInstanced(mode, info.start + first, count, n);
    };
    if (xfb) {
      run(0, xfb.count, xfb.instances);
      this.endXfb(sub, xfb);
      // What didn't fit into the buffers: drawn, not captured.
      if (xfb.count < info.count && xfb.instances === instances) run(xfb.count, info.count - xfb.count, instances);
      else if (xfb.instances < instances) run(0, info.count, instances - xfb.instances);
    } else {
      run(0, info.count, instances);
    }
    if (sub.queries.size) this.countPrimitives(sub, info, instances, xfb);
    gl.bindVertexArray(null);
    this.stats.draws++;
  }

  // The words of a constant/uniform buffer binding ({ res, offset, length }), at most `max` bytes.
  bufferWords(cb, max) {
    const res = cb.res;
    if (res.dead || !res.data) return new Uint32Array(0);
    const lo = Math.min(cb.offset, res.width);
    const n = Math.min(cb.length || res.width, res.width - lo, max) & ~3;
    const out = new Uint32Array(n >> 2);
    new Uint8Array(out.buffer).set(res.data.subarray(lo, lo + n));
    return out;
  }

  // A uniform buffer for block `u` ({ binding, size }): the guest's buffer where it's aligned and
  // large enough for the block (WebGL insists), else a copy.
  bindUbo(ubo, u) {
    const gl = this.gl;
    const align = this.uboAlign ??= gl.getParameter(gl.UNIFORM_BUFFER_OFFSET_ALIGNMENT);
    if (ubo && !ubo.res.dead && ubo.res.data && ubo.offset % align === 0 && ubo.offset + u.size <= ubo.res.width) {
      const buffer = this.glBuffer(ubo.res, 'vertex');
      gl.bindBufferRange(gl.UNIFORM_BUFFER, u.binding, buffer, ubo.offset, Math.max(u.size, Math.min(ubo.length, ubo.res.width - ubo.offset)));
      return;
    }
    const words = ubo ? this.bufferWords(ubo, u.size) : new Uint32Array(0);
    const bytes = new Uint8Array(u.size);
    bytes.set(new Uint8Array(words.buffer));
    let scratch = this.scratchUbos[u.binding];
    if (!scratch) scratch = this.scratchUbos[u.binding] = gl.createBuffer();
    gl.bindBuffer(gl.UNIFORM_BUFFER, scratch);
    gl.bufferData(gl.UNIFORM_BUFFER, bytes, gl.STREAM_DRAW);
    gl.bindBufferRange(gl.UNIFORM_BUFFER, u.binding, scratch, 0, u.size);
  }

  // The index buffer for an indexed draw: { type, size, offset } with it bound, or null. WebGL
  // always restarts primitives at the type's largest index, and has no base vertex: indexes that
  // need either other than so are rewritten (as 32-bit ones, which have no restart below 2^32 - 1).
  indices(sub, info) {
    const gl = this.gl;
    const ib = sub.ib;
    if (!ib || ib.res.dead || !ib.res.data) return null;
    const offset = ib.offset + info.start * ib.size;
    if (offset + info.count * ib.size > ib.res.width || offset % ib.size !== 0) return null;
    const max = ib.size === 1 ? 0xff : ib.size === 2 ? 0xffff : 0xffffffff;
    const data = ib.res.data;
    const Array_ = ib.size === 1 ? Uint8Array : ib.size === 2 ? Uint16Array : Uint32Array;
    const src = new Array_(data.buffer, data.byteOffset + offset, info.count);
    const remap = info.restart && info.restartIndex !== max;
    const widen = !info.restart && ib.size < 4 && src.includes(max);
    if (info.indexBias === 0 && !remap && !widen) {
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.glBuffer(ib.res, 'index'));
      return { type: ib.size === 1 ? gl.UNSIGNED_BYTE : ib.size === 2 ? gl.UNSIGNED_SHORT : gl.UNSIGNED_INT, size: ib.size, offset };
    }
    const out = new Uint32Array(info.count);
    for (let i = 0; i < info.count; i++) {
      const v = src[i];
      out[i] = info.restart && v === info.restartIndex ? 0xffffffff : Math.min(0xfffffffe, Math.max(0, v + info.indexBias));
    }
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.scratchIndices);
    gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, out, gl.STREAM_DRAW);
    return { type: gl.UNSIGNED_INT, size: 4, offset: 0 };
  }

  // Transform feedback for the draw, begun: { count, instances, prims, bindings } (what's
  // captured), or null. WebGL captures points, lines and triangles of draws without indexes only
  // (as OpenGL ES 3.0, so Mesa sends no others while it's on); as much as the targets hold.
  beginXfb(sub, p, info, instances) {
    const gl = this.gl;
    if (!p.xfb || !sub.soFilled) return null;
    const per = { 0: 1, 1: 2, 4: 3 }[info.mode];
    if (!per || info.indexed) {
      this.error(`transform feedback: primitive ${info.mode}${info.indexed ? ' (indexed)' : ''} isn't captured`);
      return null;
    }
    const bindings = [];
    let fit = Infinity;
    for (const [j, buffer] of p.xfb.buffers.entries()) {
      const t = sub.so[buffer];
      if (!t || t.res.dead || !t.res.data) return null;
      const stride = p.xfb.strides[j];
      const start = t.offset + sub.soFilled[buffer];
      const end = Math.min(t.offset + t.size, t.res.width);
      if (start % 4 !== 0) return null;
      const room = Math.max(0, end - start);
      fit = Math.min(fit, Math.floor(room / stride));
      bindings.push({ t, buffer, start, room, stride });
    }
    const verts = info.count - (info.count % per);
    let count = verts;
    let n = instances;
    if (verts * instances > fit) {
      if (instances === 1) count = fit - (fit % per);
      else n = Math.floor(fit / Math.max(1, verts));
    }
    if (count === 0 || n === 0) {
      for (const q of sub.queries) if (q.kind === 8 || q.kind === 12) q.overflow = true;
      return null;
    }
    gl.bindTransformFeedback(gl.TRANSFORM_FEEDBACK, this.tfo);
    for (const [j, b] of bindings.entries()) {
      gl.bindBufferRange(gl.TRANSFORM_FEEDBACK_BUFFER, j, this.glBuffer(b.t.res, 'xfb'), b.start, b.room & ~3);
    }
    // (WebGL: a buffer that's captured into must have no other binding.)
    gl.bindBuffer(gl.ARRAY_BUFFER, null);
    gl.beginTransformFeedback(per === 1 ? gl.POINTS : per === 2 ? gl.LINES : gl.TRIANGLES);
    return { count, instances: n, per, bindings, written: (count / per) * n, overflow: count * n < verts * instances };
  }

  // Transform feedback ended: what it wrote back into the buffers' copies here (and so to the guest,
  // whose transfers read those).
  endXfb(sub, xfb) {
    const gl = this.gl;
    gl.endTransformFeedback();
    for (let j = 0; j < xfb.bindings.length; j++) gl.bindBufferBase(gl.TRANSFORM_FEEDBACK_BUFFER, j, null);
    gl.bindTransformFeedback(gl.TRANSFORM_FEEDBACK, null);
    const verts = xfb.written * xfb.per;
    for (const b of xfb.bindings) {
      const res = b.t.res;
      const bytes = Math.min(verts * b.stride, b.room);
      const glb = res.gl.xfb;
      gl.bindBuffer(gl.COPY_READ_BUFFER, glb.buffer);
      gl.getBufferSubData(gl.COPY_READ_BUFFER, b.start, res.data, b.start, bytes);
      gl.bindBuffer(gl.COPY_READ_BUFFER, null);
      res.stale(b.start, b.start + bytes);
      glb.lo = Infinity;
      glb.hi = 0;
      sub.soFilled[b.buffer] += bytes;
    }
    if (xfb.overflow) for (const q of sub.queries) if (q.kind === 8 || q.kind === 12) q.overflow = true;
    this.stats.xfb = (this.stats.xfb ?? 0) + 1;
  }

  // Primitives generated and written (transform feedback) for the queries counting them.
  countPrimitives(sub, info, instances, xfb) {
    const n = info.count;
    const prims = [n, n >> 1, n, Math.max(0, n - 1), n - (n % 3), Math.max(0, n - 2), Math.max(0, n - 2)][info.mode] ?? 0;
    const generated = (info.mode === 4 ? prims / 3 : prims) * instances;
    for (const q of sub.queries) {
      if (q.kind === 5) q.count += generated;
      else if (q.kind === 6 || q.kind === 7) q.count += xfb ? xfb.written : 0;
    }
  }

  applyRasterizer(rs, sub) {
    const gl = this.gl;
    const s0 = rs.s0;
    const cull = (s0 >>> 8) & 3;
    if (cull) {
      gl.enable(gl.CULL_FACE);
      gl.cullFace([0, gl.FRONT, gl.BACK, gl.FRONT_AND_BACK][cull]);
    } else {
      gl.disable(gl.CULL_FACE);
    }
    // Gallium's front_ccw counts with y down (window row 0 the top): with GL's rows (row r = memory row r)
    // that turns around, as in virglrenderer for its textures (not y_0_top).
    gl.frontFace((s0 >>> 15) & 1 ? gl.CW : gl.CCW);
    if ((s0 >>> 14) & 1) {
      const [x0, y0, x1, y1] = sub.scissor;
      gl.enable(gl.SCISSOR_TEST);
      gl.scissor(x0, y0, Math.max(0, x1 - x0), Math.max(0, y1 - y0));
    } else {
      gl.disable(gl.SCISSOR_TEST);
    }
    if ((s0 >>> 3) & 1) gl.enable(gl.RASTERIZER_DISCARD);
    else gl.disable(gl.RASTERIZER_DISCARD);
    if ((s0 >>> 20) & 1) {
      gl.enable(gl.POLYGON_OFFSET_FILL);
      gl.polygonOffset(rs.offsetScale, rs.offsetUnits);
    } else {
      gl.disable(gl.POLYGON_OFFSET_FILL);
    }
    if (rs.lineWidth > 0) gl.lineWidth(rs.lineWidth);
  }

  applyDsa(sub) {
    const gl = this.gl;
    const d = sub.dsa;
    if (!d) {
      gl.disable(gl.DEPTH_TEST);
      gl.disable(gl.STENCIL_TEST);
      gl.depthMask(false);
      return;
    }
    if (d.s0 & 1) {
      gl.enable(gl.DEPTH_TEST);
      gl.depthFunc(gl.NEVER + ((d.s0 >>> 2) & 7));
    } else {
      gl.disable(gl.DEPTH_TEST);
    }
    gl.depthMask(((d.s0 >>> 1) & 1) === 1);
    if (d.s1 & 1) {
      gl.enable(gl.STENCIL_TEST);
      const OPS = [gl.KEEP, gl.ZERO, gl.REPLACE, gl.INCR, gl.DECR, gl.INCR_WRAP, gl.DECR_WRAP, gl.INVERT];
      const side = (face, s, ref) => {
        gl.stencilFuncSeparate(face, gl.NEVER + ((s >>> 1) & 7), ref, (s >>> 13) & 0xff);
        gl.stencilOpSeparate(face, OPS[(s >>> 4) & 7], OPS[(s >>> 10) & 7], OPS[(s >>> 7) & 7]);
        gl.stencilMaskSeparate(face, (s >>> 21) & 0xff);
      };
      side(gl.FRONT, d.s1, sub.stencilRef[0]);
      if (d.s2 & 1) side(gl.BACK, d.s2, sub.stencilRef[1]);
      else side(gl.BACK, d.s1, sub.stencilRef[0]);
    } else {
      gl.disable(gl.STENCIL_TEST);
    }
  }

  applyBlend(sub, fb) {
    const gl = this.gl;
    const b = sub.blend;
    if (b && (b.s0 >>> 3) & 1) gl.enable(gl.SAMPLE_ALPHA_TO_COVERAGE);
    else gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE);
    const rts = b ? b.rt : [0xf << 27];
    const indexed = this.ext.OES_draw_buffers_indexed;
    const n = indexed ? Math.max(1, fb.formats.length) : 1;
    const c = sub.blendColor;
    gl.blendColor(c[0], c[1], c[2], c[3]);
    for (let i = 0; i < n; i++) {
      const rt = rts[i] ?? rts[0];
      const fmt = fb.formats[i];
      const mask = (rt >>> 27) & 0xf;
      const colourMask = [!!(mask & 1), !!(mask & 2), !!(mask & 4), !!(mask & 8)];
      // Integer buffers don't blend; 32-bit float ones only with EXT_float_blend.
      const on = (rt & 1) && !(fmt && fmt.kind !== 'f') && !(fmt?.float32 && !this.ext.EXT_float_blend);
      // An X format's alpha is 1.
      const noAlpha = fmt?.noAlpha;
      const factor = (f) => {
        if (noAlpha) {
          if (f === 0x04) return gl.ONE;
          if (f === 0x14) return gl.ZERO;
        }
        return BLEND_FACTORS(gl)[f] ?? gl.ONE;
      };
      const FUNCS = [gl.FUNC_ADD, gl.FUNC_SUBTRACT, gl.FUNC_REVERSE_SUBTRACT, gl.MIN, gl.MAX];
      const eq = [FUNCS[(rt >>> 1) & 7] ?? gl.FUNC_ADD, FUNCS[(rt >>> 14) & 7] ?? gl.FUNC_ADD];
      const fn = [factor((rt >>> 4) & 0x1f), factor((rt >>> 9) & 0x1f), factor((rt >>> 17) & 0x1f), factor((rt >>> 22) & 0x1f)];
      if (indexed) {
        indexed.colorMaskiOES(i, ...colourMask);
        if (on) {
          indexed.enableiOES(gl.BLEND, i);
          indexed.blendEquationSeparateiOES(i, ...eq);
          indexed.blendFuncSeparateiOES(i, ...fn);
        } else {
          indexed.disableiOES(gl.BLEND, i);
        }
      } else {
        gl.colorMask(...colourMask);
        if (on) {
          gl.enable(gl.BLEND);
          gl.blendEquationSeparate(...eq);
          gl.blendFuncSeparate(...fn);
        } else {
          gl.disable(gl.BLEND);
        }
      }
    }
  }

  // Copies.

  blit(ctx, b) {
    const gl = this.gl;
    const mask = b[1] & 0xff;
    const linear = ((b[1] >>> 8) & 3) === 1;
    const scissor = (b[1] >>> 10) & 1;
    const dst = ctx.resource(b[4]);
    const src = ctx.resource(b[13]);
    if (!dst.tex || !src.tex) return;
    const [dx, dy, dz, dw, dh, dd] = [b[7] | 0, b[8] | 0, b[9] | 0, b[10] | 0, b[11] | 0, b[12] | 0];
    const [sx, sy, sz, sw, sh, sd] = [b[16] | 0, b[17] | 0, b[18] | 0, b[19] | 0, b[20] | 0, b[21] | 0];
    if (b[5] >= dst.levels || b[14] >= src.levels) fail('level out of range');
    const colour = (mask & 0xf) !== 0 && !dst.fmt.depth && !src.fmt.depth;
    const depth = (mask & 0x10) !== 0 && dst.fmt.depth && src.fmt.depth;
    const stencil = (mask & 0x20) !== 0 && dst.fmt.stencil && src.fmt.stencil;
    if (!colour && !depth && !stencil) return;
    const bits = (colour ? gl.COLOR_BUFFER_BIT : 0) | (depth ? gl.DEPTH_BUFFER_BIT : 0) | (stencil ? gl.STENCIL_BUFFER_BIT : 0);
    const point = (res) => (colour ? gl.COLOR_ATTACHMENT0 : res.fmt.stencil || res.fmt.z24 ? gl.DEPTH_STENCIL_ATTACHMENT : gl.DEPTH_ATTACHMENT);
    gl.disable(gl.RASTERIZER_DISCARD);
    if (scissor) {
      gl.enable(gl.SCISSOR_TEST);
      gl.scissor(b[2] & 0xffff, b[2] >>> 16, (b[3] & 0xffff) - (b[2] & 0xffff), (b[3] >>> 16) - (b[2] >>> 16));
    } else {
      gl.disable(gl.SCISSOR_TEST);
    }
    gl.colorMask(true, true, true, true);
    gl.depthMask(true);
    gl.stencilMask(0xff);
    const layers = Math.max(1, Math.min(Math.abs(dd), Math.abs(sd)));
    for (let i = 0; i < layers; i++) {
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, this.readFbo);
      this.attach(gl.READ_FRAMEBUFFER, point(src), src, b[14], sz + i);
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, this.drawFbo);
      this.attach(gl.DRAW_FRAMEBUFFER, point(dst), dst, b[5], dz + i);
      gl.drawBuffers([colour ? gl.COLOR_ATTACHMENT0 : gl.NONE]);
      if (gl.checkFramebufferStatus(gl.READ_FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE &&
        gl.checkFramebufferStatus(gl.DRAW_FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE) {
        gl.blitFramebuffer(sx, sy, sx + sw, sy + sh, dx, dy, dx + dw, dy + dh, bits,
          linear && colour && src.fmt.kind === 'f' ? gl.LINEAR : gl.NEAREST);
      }
      this.attach(gl.READ_FRAMEBUFFER, point(src), null, 0, 0);
      this.attach(gl.DRAW_FRAMEBUFFER, point(dst), null, 0, 0);
    }
    this.stats.blits++;
  }

  copyRegion(ctx, b) {
    const dst = ctx.resource(b[1]);
    const src = ctx.resource(b[6]);
    const [dx, dy, dz] = [b[3], b[4], b[5]];
    const [sx, sy, sz, w, h, d] = [b[8], b[9], b[10], b[11], b[12], b[13]];
    if (dst.target === T.buffer && src.target === T.buffer) {
      if (!dst.data || !src.data) return;
      if (sx + w > src.width || dx + w > dst.width) fail('outside the buffer');
      dst.data.set(src.data.subarray(sx, sx + w), dx);
      dst.stale(dx, dx + w);
      return;
    }
    if (dst.target === T.buffer || src.target === T.buffer) fail('copies between buffers and textures aren\'t offered');
    // A blit of the same size.
    const s0 = (src.fmt?.depth ? 0x30 : 0xf);
    const words = new Uint32Array(22);
    words.set([0, s0, 0, 0, b[1], b[2], dst.format, dx, dy, dz, w, h, d, b[6], b[7], src.format, sx, sy, sz, w, h, d]);
    this.blit(ctx, words);
  }

  // What a flush of resource `id` shows: the scanout as it is now (the guest may show another
  // resource before the frame is on the canvas), or nothing (id 0).
  flushed(id) {
    const s = this.scanout;
    return s && s.id === id ? { ...s } : { id: 0, x: 0, y: 0, w: 0, h: 0 };
  }

  // A scanout (flushed()) on the canvas.
  present(s) {
    if (!s.id || !this.screen?.gl) return;
    const id = s.id;
    const res = this.resources.get(id);
    if (!res || !res.tex || res.glTarget !== this.gl.TEXTURE_2D) return;
    const [w, h] = res.levelSize(0);
    if (s.x + s.w > w || s.y + s.h > h || s.w === 0 || s.h === 0) return;
    this.screen.present(res.tex, s.x, s.y, s.w, s.h);
    this.stats.presents++;
  }
}

let blendFactors = null;
function BLEND_FACTORS(gl) {
  if (blendFactors) return blendFactors;
  blendFactors = [];
  Object.assign(blendFactors, {
    0x01: gl.ONE, 0x02: gl.SRC_COLOR, 0x03: gl.SRC_ALPHA, 0x04: gl.DST_ALPHA, 0x05: gl.DST_COLOR,
    0x06: gl.SRC_ALPHA_SATURATE, 0x07: gl.CONSTANT_COLOR, 0x08: gl.CONSTANT_ALPHA, 0x11: gl.ZERO,
    0x12: gl.ONE_MINUS_SRC_COLOR, 0x13: gl.ONE_MINUS_SRC_ALPHA, 0x14: gl.ONE_MINUS_DST_ALPHA,
    0x15: gl.ONE_MINUS_DST_COLOR, 0x17: gl.ONE_MINUS_CONSTANT_COLOR, 0x18: gl.ONE_MINUS_CONSTANT_ALPHA,
  });
  return blendFactors;
}

// Guest bytes to what GL takes, in place: B8G8R8A8 to RGBA, Z24S8 (Gallium: stencil on top) to
// GL's (depth on top).
function convertIn(fmt, bytes) {
  if (fmt.bgra) {
    for (let i = 0; i + 3 < bytes.length; i += 4) {
      const t = bytes[i];
      bytes[i] = bytes[i + 2];
      bytes[i + 2] = t;
    }
  } else if (fmt.z24) {
    const u = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.length >> 2);
    for (let i = 0; i < u.length; i++) u[i] = ((u[i] & 0xffffff) << 8) | (fmt.stencil ? u[i] >>> 24 : 0);
  }
}

// RGBA bytes (readPixels) to the resource's format: into `out`, which it returns.
function convertOut(fmt, rgba, out) {
  const n = rgba.length >> 2;
  if (fmt.bgra) {
    for (let i = 0; i < n; i++) {
      out[i * 4] = rgba[i * 4 + 2];
      out[i * 4 + 1] = rgba[i * 4 + 1];
      out[i * 4 + 2] = rgba[i * 4];
      out[i * 4 + 3] = rgba[i * 4 + 3];
    }
  } else if (fmt.rgb565) {
    for (let i = 0; i < n; i++) {
      const v = ((rgba[i * 4] >> 3) << 11) | ((rgba[i * 4 + 1] >> 2) << 5) | (rgba[i * 4 + 2] >> 3);
      out[i * 2] = v & 0xff;
      out[i * 2 + 1] = v >> 8;
    }
  } else if (fmt.channels) {
    for (let i = 0; i < n; i++) for (let c = 0; c < fmt.channels; c++) out[i * fmt.channels + c] = rgba[i * 4 + c];
  } else {
    out.set(rgba);
  }
  return out;
}

// readPixels' 32-bit RGBA (ints or floats; or RGB10A2 as it is) to the resource's layout: into
// `out` (bytes), which it returns.
const f32 = new Float32Array(1);
const f32bits = new Uint32Array(f32.buffer);
function half(v) {
  f32[0] = v;
  const x = f32bits[0];
  const sign = (x >>> 16) & 0x8000;
  const e = ((x >>> 23) & 0xff) - 127 + 15;
  const m = x & 0x7fffff;
  if (((x >>> 23) & 0xff) === 0xff) return sign | 0x7c00 | (m ? 0x200 : 0);
  if (e >= 31) return sign | 0x7c00;
  if (e <= 0) return e < -10 ? sign : sign | ((m | 0x800000) >> (14 - e));
  return sign | (e << 10) | (m >> 13);
}

function packChannels(fmt, pixels, out) {
  if (fmt.read === 'packed') {
    out.set(new Uint8Array(pixels.buffer, pixels.byteOffset, out.length));
    return out;
  }
  const n = out.length / fmt.bytes;
  const dv = new DataView(out.buffer, out.byteOffset, out.length);
  if (Array.isArray(fmt.bits)) {
    // R10G10B10A2_UINT.
    for (let i = 0; i < n; i++) {
      const p = pixels.subarray(i * 4, i * 4 + 4);
      dv.setUint32(i * 4, ((p[0] & 0x3ff) | ((p[1] & 0x3ff) << 10) | ((p[2] & 0x3ff) << 20) | ((p[3] & 3) << 30)) >>> 0, true);
    }
    return out;
  }
  const c = fmt.channels;
  const size = fmt.bits / 8;
  for (let i = 0; i < n; i++) {
    for (let k = 0; k < c; k++) {
      const v = pixels[i * 4 + k];
      const at = (i * c + k) * size;
      if (fmt.read === 'f') {
        if (size === 4) dv.setFloat32(at, v, true);
        else dv.setUint16(at, half(v), true);
      } else if (size === 1) {
        dv.setUint8(at, v & 0xff);
      } else if (size === 2) {
        dv.setUint16(at, v & 0xffff, true);
      } else {
        dv.setUint32(at, v >>> 0, true);
      }
    }
  }
  return out;
}

export { VirglError };
