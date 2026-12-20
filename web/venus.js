// gpu=venus's renderer, in the display's worker (display-worker.js, imported only with gpu=venus):
// Vulkan for Mesa's venus driver in the guest, run with WebGPU. virgl.js's Renderer takes the
// device's ring (src/engine/dev/virtio/virgl.zig) and hands this what is venus's: the venus
// contexts, their blobs (memory this keeps, which the guest maps into the device's host-visible
// window) and their command streams (SUBMIT_3D).
//
// The venus protocol (venus-codec.js reads and writes it, by venus-schema.js): a context gets its
// first commands through SUBMIT_3D, among them vkCreateRingMESA, a ring in one of its blobs that
// the guest then writes most commands into: this polls it (VenusRing), runs what's new, and says
// how far it got (the ring's head). A command that wants a reply gets it written into the reply
// stream the guest set (vkSetReplyCommandStreamMESA), in another blob. The rings, the device's
// ring and the GPU's work wait for each other where the guest says so (vkWaitRingSeqnoMESA,
// vkWaitVirtqueueSeqnoMESA, fences on a ring), with Promises: an entry of the device's ring that
// waits holds the entries after it back (virgl.js), a ring that waits stops reading.
//
// Blobs: a blob's bytes are this side's (an ArrayBuffer) until the guest maps it; then they're
// copied into the window (the shared memory right after the guest's RAM, which the guest sees as
// memory) and kept there, and copied out when it's unmapped. VkDeviceMemory is such bytes too (a
// blob made from it shares them).
//
// The Vulkan device (Vulkan 1.1, no device extensions; what it reports: physicalDevice()):
// buffers are views of their memory, mirrored into a GPUBuffer per memory, uploaded (what changed)
// before the GPU reads them and read back after it wrote them, before the submission's fence is
// signalled. Images are GPUTextures (no memory of theirs is ever read: no linear images). Command
// buffers are lists of their commands, run at each submission (one WebGPU command encoder, split
// where a write must come in between). Shaders are SPIR-V translated to WGSL (spirv.js) when a
// pipeline is first used with a render pass. Vulkan's clip space has y down, WebGPU's y up: the
// vertex shaders negate gl_Position.y, and front faces swap.
//
// What WebGPU can't do, and what the guest gets instead: no geometry or tessellation shaders, no
// multisampling (1 sample only), no wide lines or large points, no logic ops, no depth bounds,
// no triangle fans, no sparse resources, no queries' results (zeros), no pipeline statistics,
// no blits between images (vkCmdBlitImage: no BLIT format features), no linear-tiled images.
//
// The guest is not trusted: every count, size, offset and id is checked (the codec checks the
// stream's layout), the memory and objects a context may have are capped, and a command that
// breaks a rule makes the context fatal (its rings say so: VK_RING_STATUS_FATAL_BIT_MESA; the
// guest's driver reports the device lost), as virglrenderer does.

import { COMMANDS, Decoder, Encoder, VenusError } from './venus-codec.js';
import { translate } from './spirv.js';

// The device's ring operations (virgl.zig Op) and capset.
const OP = { ctxCreate: 2, ctxDestroy: 3, ctxAttach: 4, ctxDetach: 5, resourceUnref: 7, createBlob: 15, mapBlob: 16,
  unmapBlob: 17, submit: 18 };
const CAPSET_VENUS = 4;

// Limits.
const MAX_CONTEXTS = 64;
const MAX_OBJECTS = 1 << 16; // per context
const MAX_RINGS = 16; // per context
const MAX_MEMORY = 2 ** 30; // what all contexts' memory may take (the heap Vulkan sees)
const MAX_ALLOCATION = 512 * 2 ** 20;
const MAX_RING_BUFFER = 1 << 24;
const MAX_IMAGE = 8192;
const MAX_LAYERS = 256;
const STATS_MS = 1000;
const POLL_MS = 1; // a busy ring is looked at this often
const MIN_IDLE_MS = 5; // a ring that had nothing for this long (at least) goes idle
const IDLE_LOOK_MS = [1, 2, 4, 8, 16, 32]; // an idle ring still looks at its tail after these, then every last one

const GENERATE_REPLY = 1; // VK_COMMAND_GENERATE_REPLY_BIT_EXT
const RING_IDLE = 1; // VK_RING_STATUS_IDLE_BIT_MESA
const RING_FATAL = 2;
const RING_ALIVE = 4;

const VK = { SUCCESS: 0, NOT_READY: 1, TIMEOUT: 2, EVENT_SET: 3, EVENT_RESET: 4, INCOMPLETE: 5, OUT_OF_HOST_MEMORY: -1,
  OUT_OF_DEVICE_MEMORY: -2, INITIALIZATION_FAILED: -3, DEVICE_LOST: -4, LAYER_NOT_PRESENT: -6, EXTENSION_NOT_PRESENT: -7,
  FEATURE_NOT_PRESENT: -8, FORMAT_NOT_SUPPORTED: -11 };
const version = (major, minor, patch) => ((major << 22) | (minor << 12) | patch) >>> 0;
const API_VERSION = version(1, 1, 0);

// Format feature bits (VkFormatFeatureFlagBits).
const F = { sampled: 0x1, vertex: 0x40, color: 0x80, blend: 0x100, depth: 0x200, filter: 0x1000, transferSrc: 0x4000,
  transferDst: 0x8000 };
const COLOR = F.sampled | F.filter | F.color | F.blend | F.transferSrc | F.transferDst;
const COLOR_NOFILTER = F.sampled | F.color | F.transferSrc | F.transferDst;
const SAMPLED = F.sampled | F.filter | F.transferSrc | F.transferDst;

// VkFormat -> { gpu: GPUTextureFormat, vertex: GPUVertexFormat, bytes: per texel, features }.
const FORMATS = new Map([
  [9, { gpu: 'r8unorm', bytes: 1, features: COLOR }],
  [10, { gpu: 'r8snorm', bytes: 1, features: SAMPLED }],
  [13, { gpu: 'r8uint', bytes: 1, features: COLOR_NOFILTER }],
  [14, { gpu: 'r8sint', bytes: 1, features: COLOR_NOFILTER }],
  [16, { gpu: 'rg8unorm', vertex: 'unorm8x2', bytes: 2, features: COLOR }],
  [17, { gpu: 'rg8snorm', vertex: 'snorm8x2', bytes: 2, features: SAMPLED }],
  [20, { gpu: 'rg8uint', vertex: 'uint8x2', bytes: 2, features: COLOR_NOFILTER }],
  [21, { gpu: 'rg8sint', vertex: 'sint8x2', bytes: 2, features: COLOR_NOFILTER }],
  [37, { gpu: 'rgba8unorm', vertex: 'unorm8x4', bytes: 4, features: COLOR }],
  [38, { gpu: 'rgba8snorm', vertex: 'snorm8x4', bytes: 4, features: SAMPLED }],
  [41, { gpu: 'rgba8uint', vertex: 'uint8x4', bytes: 4, features: COLOR_NOFILTER }],
  [42, { gpu: 'rgba8sint', vertex: 'sint8x4', bytes: 4, features: COLOR_NOFILTER }],
  [43, { gpu: 'rgba8unorm-srgb', bytes: 4, features: COLOR }],
  [44, { gpu: 'bgra8unorm', vertex: 'unorm8x4-bgra', bytes: 4, features: COLOR }],
  [50, { gpu: 'bgra8unorm-srgb', bytes: 4, features: COLOR }],
  [64, { gpu: 'rgb10a2unorm', vertex: 'unorm10-10-10-2', bytes: 4, features: COLOR }],
  [74, { gpu: 'r16uint', bytes: 2, features: COLOR_NOFILTER }],
  [75, { gpu: 'r16sint', bytes: 2, features: COLOR_NOFILTER }],
  [76, { gpu: 'r16float', bytes: 2, features: COLOR }],
  [77, { vertex: 'unorm16x2', bytes: 4, features: 0 }],
  [78, { vertex: 'snorm16x2', bytes: 4, features: 0 }],
  [81, { gpu: 'rg16uint', vertex: 'uint16x2', bytes: 4, features: COLOR_NOFILTER }],
  [82, { gpu: 'rg16sint', vertex: 'sint16x2', bytes: 4, features: COLOR_NOFILTER }],
  [83, { gpu: 'rg16float', vertex: 'float16x2', bytes: 4, features: COLOR }],
  [91, { vertex: 'unorm16x4', bytes: 8, features: 0 }],
  [92, { vertex: 'snorm16x4', bytes: 8, features: 0 }],
  [95, { gpu: 'rgba16uint', vertex: 'uint16x4', bytes: 8, features: COLOR_NOFILTER }],
  [96, { gpu: 'rgba16sint', vertex: 'sint16x4', bytes: 8, features: COLOR_NOFILTER }],
  [97, { gpu: 'rgba16float', vertex: 'float16x4', bytes: 8, features: COLOR }],
  [98, { gpu: 'r32uint', vertex: 'uint32', bytes: 4, features: COLOR_NOFILTER }],
  [99, { gpu: 'r32sint', vertex: 'sint32', bytes: 4, features: COLOR_NOFILTER }],
  [100, { gpu: 'r32float', vertex: 'float32', bytes: 4, features: COLOR_NOFILTER }],
  [101, { gpu: 'rg32uint', vertex: 'uint32x2', bytes: 8, features: COLOR_NOFILTER }],
  [102, { gpu: 'rg32sint', vertex: 'sint32x2', bytes: 8, features: COLOR_NOFILTER }],
  [103, { gpu: 'rg32float', vertex: 'float32x2', bytes: 8, features: COLOR_NOFILTER }],
  [104, { vertex: 'uint32x3', bytes: 12, features: 0 }],
  [105, { vertex: 'sint32x3', bytes: 12, features: 0 }],
  [106, { vertex: 'float32x3', bytes: 12, features: 0 }],
  [107, { gpu: 'rgba32uint', vertex: 'uint32x4', bytes: 16, features: COLOR_NOFILTER }],
  [108, { gpu: 'rgba32sint', vertex: 'sint32x4', bytes: 16, features: COLOR_NOFILTER }],
  [109, { gpu: 'rgba32float', vertex: 'float32x4', bytes: 16, features: COLOR_NOFILTER }],
  [122, { gpu: 'rg11b10ufloat', bytes: 4, features: SAMPLED }],
  [123, { gpu: 'rgb9e5ufloat', bytes: 4, features: SAMPLED }],
  [124, { gpu: 'depth16unorm', bytes: 2, features: F.depth | F.sampled | F.transferSrc | F.transferDst, aspects: 2 }],
  [125, { gpu: 'depth24plus', bytes: 4, features: F.depth | F.sampled, aspects: 2 }],
  [126, { gpu: 'depth32float', bytes: 4, features: F.depth | F.sampled | F.transferSrc | F.transferDst, aspects: 2 }],
  [127, { gpu: 'stencil8', bytes: 1, features: F.depth, aspects: 4 }],
  [129, { gpu: 'depth24plus-stencil8', bytes: 4, features: F.depth | F.sampled, aspects: 6 }],
]);
for (const f of FORMATS.values()) if (f.vertex) f.features |= F.vertex;

class Fatal extends Error {}
const fatal = (message) => {
  throw new Fatal(message);
};
const check = (ok, message) => {
  if (!ok) fatal(message);
};

// What to wait for without a timer that may not fire in a hidden page's worker (Atomics.waitAsync
// on a word nobody notifies times out on time).
const sleepWord = new Int32Array(new SharedArrayBuffer(4));
function sleep(ms) {
  const w = Atomics.waitAsync(sleepWord, 0, 0, ms);
  return w.async ? w.value : Promise.resolve();
}

// The bytes of a blob or a VkDeviceMemory: this side's until mapped, then the window's.
class Store {
  constructor(size) {
    this.size = size;
    this.own = null; // allocated when first needed
    this.mapped = null;
    this.refs = 0; // its blobs and its VkDeviceMemory
    this.charged = 0; // what it counts against MAX_MEMORY until the last reference goes
  }

  view() {
    if (this.mapped) return this.mapped;
    this.own ??= new Uint8Array(this.size);
    return this.own;
  }

  map(window) {
    if (this.own) window.set(this.own);
    else window.fill(0);
    this.mapped = window;
    this.own = null;
  }

  unmap() {
    if (!this.mapped) return;
    this.own = new Uint8Array(this.mapped);
    this.mapped = null;
  }
}

export class Venus {
  // memory: the shared memory; window, windowBytes: the host-visible window in it; renderer:
  // virgl.js's Renderer (take() takes the device's ring); post(message): to the page.
  static async create({ memory, window, windowBytes, renderer, post }) {
    let adapter = null;
    let device = null;
    try {
      adapter = await navigator.gpu?.requestAdapter();
      if (adapter) {
        const limits = {};
        for (const k of ['maxBufferSize', 'maxStorageBufferBindingSize', 'maxUniformBufferBindingSize', 'maxTextureDimension2D',
          'maxTextureArrayLayers', 'maxColorAttachments', 'maxVertexBuffers', 'maxVertexAttributes', 'maxSampledTexturesPerShaderStage',
          'maxSamplersPerShaderStage', 'maxUniformBuffersPerShaderStage', 'maxStorageBuffersPerShaderStage', 'maxBindingsPerBindGroup',
          'maxInterStageShaderVariables', 'maxColorAttachmentBytesPerSample']) {
          if (adapter.limits[k] !== undefined) limits[k] = adapter.limits[k];
        }
        device = await adapter.requestDevice({ requiredLimits: limits });
      }
    } catch (e) {
      console.warn(`venus: no WebGPU device (${e.message}): the guest's Vulkan draws nothing`);
      device = null;
    }
    return new Venus({ memory, window, windowBytes, renderer, post, adapter, device });
  }

  constructor({ memory, window, windowBytes, renderer, post, adapter = null, device = null }) {
    this.memory = memory;
    this.windowAt = window;
    this.windowBytes = windowBytes;
    this.renderer = renderer;
    this.post = post;
    this.adapter = adapter;
    this.gpu = device;
    this.contexts = new Map();
    this.resources = new Map(); // blobs by resource id
    this.memoryBytes = 0;
    this.stats = { contexts: 0, commands: 0, ringCommands: 0, submits: 0, queueSubmits: 0, draws: 0, uploads: 0, uploadBytes: 0,
      readbacks: 0, readbackBytes: 0, pipelines: 0, shaders: 0, shaderErrors: 0, fatal: 0, errors: 0, lastErrors: [],
      notifies: 0, idleFound: 0 };
    this.statsAt = 0;
    this.limits = deviceLimits(adapter?.limits ?? null);
    this.name = `wasm-vm WebGPU${adapter?.info?.description ? ` (${adapter.info.description})` : ''}`;
    if (device) {
      device.lost.then((info) => {
        this.error(`the WebGPU device was lost (${info.message})`);
        this.gpu = null;
      });
      device.onuncapturederror = (e) => this.error(`WebGPU: ${e.error.message}`);
    }
    this.timer = setInterval(() => this.tick(), STATS_MS / 4);
  }

  close() {
    clearInterval(this.timer);
    this.reset();
  }

  error(message, e) {
    this.stats.errors++;
    if (this.stats.lastErrors.length >= 16) this.stats.lastErrors.shift();
    this.stats.lastErrors.push(message);
    if (this.stats.errors <= 30) console.warn(`venus: ${message}`);
    if (e && !(e instanceof Fatal) && !(e instanceof VenusError) && this.stats.errors <= 5) console.warn(e);
  }

  // Every quarter second: the rings' monitors say this is alive, and every second the counters go
  // to the page.
  tick() {
    for (const ctx of this.contexts.values()) for (const ring of ctx.rings.values()) ring.alive();
    const now = performance.now();
    if (now - this.statsAt >= STATS_MS) {
      this.statsAt = now;
      this.post?.({ type: 'venus', stats: this.statsNow() });
    }
  }

  statsNow() {
    let rings = 0;
    let objects = 0;
    for (const c of this.contexts.values()) {
      rings += c.rings.size;
      objects += c.objects.size;
    }
    return { ...this.stats, lastErrors: [...this.stats.lastErrors], contexts: this.contexts.size, rings, objects,
      blobs: this.resources.size, memoryBytes: this.memoryBytes, webgpu: !!this.gpu, device: this.name };
  }

  // The rings, their replies and what waits (for a guest that seems stuck: Display.virglDump).
  dump() {
    return { stats: this.statsNow(), contexts: [...this.contexts.values()].map((c) => ({ id: c.id, fatal: c.fatal,
      ringWaiters: c.ringWaiters.map((w) => ({ ring: w.ring.id, seqno: w.seqno })), executing: !!c.executing,
      reply: c.reply && { offset: c.reply.offset, size: c.reply.size, pos: c.reply.pos },
      rings: [...c.rings.values()].map((r) => r.dump()) })) };
  }

  // The window's bytes [offset, offset + size).
  windowView(offset, size) {
    check(offset + size <= this.windowBytes, 'a blob mapped outside the window');
    return new Uint8Array(this.memory.buffer, this.windowAt + offset, size);
  }

  // Whether entry `op` of the device's ring is this one's.
  owns(op, p) {
    switch (op) {
      case OP.ctxCreate:
        return p[1] === CAPSET_VENUS;
      case OP.ctxDestroy:
      case OP.ctxAttach:
      case OP.ctxDetach:
        return this.contexts.has(p[0]);
      case OP.resourceUnref:
        return this.resources.has(p[0]);
      case OP.createBlob:
      case OP.mapBlob:
      case OP.unmapBlob:
      case OP.submit:
        return true;
      default:
        return false;
    }
  }

  // An entry of the device's ring: undefined when done, or a Promise of when it is.
  entry(op, p) {
    switch (op) {
      case OP.ctxCreate: {
        this.contexts.get(p[0])?.destroy();
        if (this.contexts.size >= MAX_CONTEXTS) throw new Error('too many venus contexts');
        this.contexts.set(p[0], new Context(this, p[0]));
        this.stats.contexts++;
        return undefined;
      }
      case OP.ctxDestroy:
        this.contexts.get(p[0])?.destroy();
        this.contexts.delete(p[0]);
        return undefined;
      case OP.ctxAttach:
      case OP.ctxDetach:
        return undefined;
      case OP.resourceUnref: {
        const blob = this.resources.get(p[0]);
        this.resources.delete(p[0]);
        if (blob) this.dropBlob(blob);
        return undefined;
      }
      case OP.createBlob:
        this.createBlob(p);
        return undefined;
      case OP.mapBlob: {
        const blob = this.resources.get(p[0]);
        if (!blob) throw new Error(`map: no blob ${p[0]}`);
        const offset = p[1] + p[2] * 2 ** 32;
        blob.store.map(this.windowView(offset, blob.size));
        return undefined;
      }
      case OP.unmapBlob:
        this.resources.get(p[0])?.store.unmap();
        return undefined;
      case OP.submit: {
        const ctx = this.contexts.get(p[0]);
        if (!ctx) throw new Error(`submit: no venus context ${p[0]}`);
        const bytes = p[1];
        if (bytes % 4 !== 0 || bytes / 4 > p.length - 3) throw new Error('bad command stream');
        // A copy: the device may reuse the ring's room once the entry is taken.
        const stream = new Uint8Array(p.buffer, p.byteOffset + 12, bytes).slice();
        this.stats.submits++;
        return ctx.submit(stream, p[2]);
      }
      default:
        throw new Error(`unknown ring operation ${op}`);
    }
  }

  // ctx, resource, blob_mem, blob_flags, blob_id low, high, size low, high.
  createBlob(p) {
    const ctx = this.contexts.get(p[0]);
    const id = p[1];
    const blobId = p[4] + p[5] * 2 ** 32;
    const size = p[6] + p[7] * 2 ** 32;
    const old = this.resources.get(id);
    if (old) {
      this.resources.delete(id);
      this.dropBlob(old);
    }
    if (!ctx) throw new Error(`blob ${id}: no venus context ${p[0]}`);
    let store;
    if (blobId === 0) {
      // Memory of its own (the guest's shmem: rings, replies, command streams).
      this.charge(size);
      store = new Store(size);
      store.charged = size;
    } else {
      // A VkDeviceMemory's (the guest maps it).
      const mem = ctx.objects.get(blobId);
      if (!mem || mem.type !== 'memory') {
        ctx.setFatal(`blob ${id}: no memory ${blobId}`);
        store = new Store(size);
      } else {
        if (size > mem.store.size) ctx.setFatal(`blob ${id}: larger than its memory`);
        store = mem.store;
      }
    }
    store.refs++;
    this.resources.set(id, { id, ctx: p[0], size: Math.min(size, store.size), store });
  }

  dropBlob(blob) {
    blob.store.unmap();
    this.release(blob.store);
  }

  release(store) {
    if (--store.refs === 0) this.memoryBytes -= store.charged;
  }

  charge(size) {
    if (size > MAX_ALLOCATION || this.memoryBytes + size > MAX_MEMORY) throw new Error('venus: out of memory');
    this.memoryBytes += size;
  }

  // The device was reset: every context and blob is gone.
  reset() {
    for (const c of this.contexts.values()) c.destroy();
    this.contexts.clear();
    for (const blob of this.resources.values()) this.dropBlob(blob);
    this.resources.clear();
  }

  blob(id) {
    return this.resources.get(id) ?? fatal(`no blob ${id}`);
  }
}

// A ring of a context (vkCreateRingMESA): the guest writes commands into its buffer and moves
// the tail; this runs them, moving the head.
class VenusRing {
  constructor(ctx, id, info) {
    this.ctx = ctx;
    this.id = id;
    this.blob = ctx.venus.blob(info.resourceId);
    const base = info.offset;
    const region = (at, size) => {
      check(at % 4 === 0 && at + size <= info.size && base + info.size <= this.blob.size, 'a ring outside its blob');
      return base + at;
    };
    this.head = region(info.headOffset, 4);
    this.tail = region(info.tailOffset, 4);
    this.status = region(info.statusOffset, 4);
    this.buffer = region(info.bufferOffset, info.bufferSize);
    this.extra = region(info.extraOffset, info.extraSize);
    this.extraSize = info.extraSize;
    this.size = info.bufferSize;
    check(this.size > 0 && this.size <= MAX_RING_BUFFER && (this.size & (this.size - 1)) === 0, 'a ring\'s size must be a power of two');
    const regions = [[this.head, 4], [this.tail, 4], [this.status, 4], [this.buffer, this.size], [this.extra, this.extraSize]];
    for (let i = 0; i < regions.length; i++) {
      for (let j = i + 1; j < regions.length; j++) {
        const [a, al] = regions[i];
        const [b, bl] = regions[j];
        check(al === 0 || bl === 0 || a + al <= b || b + bl <= a, 'a ring\'s regions overlap');
      }
    }
    this.cur = 0;
    Atomics.store(this.words(), this.head >> 2, 0);
    Atomics.store(this.words(), this.status >> 2, 0);
    this.idleMs = Math.min(50, Math.max(MIN_IDLE_MS, Number(info.idleTimeout) / 1e6));
    this.monitor = !!info.next?.find((n) => n.$ === 'VkRingMonitorInfoMESA');
    this.reply = null; // the reply stream
    this.running = true;
    this.wake = null; // resolves the idle wait (vkNotifyRingMESA)
    this.virtqueueSeqno = 0;
    this.waiters = [];
    this.alive();
    this.run();
  }

  words() {
    const v = this.blob.store.view();
    return new Int32Array(v.buffer, v.byteOffset, v.byteLength >> 2);
  }

  word(at) {
    return Atomics.load(this.words(), at >> 2) >>> 0;
  }

  setStatus(bits, on) {
    const w = this.words();
    if (on) Atomics.or(w, this.status >> 2, bits);
    else Atomics.and(w, this.status >> 2, ~bits);
  }

  alive() {
    if (this.monitor && this.running) this.setStatus(RING_ALIVE, true);
  }

  dump() {
    return { id: this.id, head: this.word(this.head), tail: this.word(this.tail), status: this.word(this.status), cur: this.cur,
      size: this.size, running: this.running, idle: this.wake !== null, executing: !!this.executing, busy: this.busy ?? null,
      virtqueueSeqno: this.virtqueueSeqno, waiters: this.waiters.map((w) => w.seqno),
      reply: this.reply && { offset: this.reply.offset, size: this.reply.size, pos: this.reply.pos } };
  }

  notify() {
    const wake = this.wake;
    this.wake = null;
    wake?.();
  }

  stop() {
    this.running = false;
    this.notify();
  }

  // Polls the tail; runs what's new; goes idle after a while without commands (the guest then
  // notifies through the device's ring).
  async run() {
    let last = performance.now();
    while (this.running && !this.ctx.fatal) {
      const tail = this.word(this.tail);
      const size = (tail - this.cur) >>> 0;
      if (size === 0) {
        if (performance.now() - last < this.idleMs) {
          await sleep(POLL_MS);
          continue;
        }
        // Idle. The guest notifies (vkNotifyRingMESA) when it writes into a ring that says it's
        // idle, but not again within 1 ms of its last notification by its own clock (Mesa's
        // vn_ring_submit_internal; virglrenderer's ring goes idle 1 ms after its last commands at
        // the earliest, so it always gets one). This goes idle after 5 ms of the host's clock,
        // and the guest's moves with the instructions it runs between its syncs with the host's:
        // on a loaded host the vCPU may run little for a while, and its 1 ms is many of this
        // side's. Then the guest wrote into this idle ring without a notification and waited for
        // its reply forever (#178). So an idle ring also looks at its tail now and then.
        this.setStatus(RING_IDLE, true);
        let look = 0;
        let notified = false;
        while (this.running && !this.ctx.fatal && this.word(this.tail) === this.cur) {
          const ms = IDLE_LOOK_MS[Math.min(look++, IDLE_LOOK_MS.length - 1)];
          notified = await new Promise((resolve) => {
            this.wake = () => resolve(true);
            sleep(ms).then(() => resolve(false));
          });
          this.wake = null;
          if (notified) break;
        }
        // Commands found by looking, before a notification came (late, or never: then the guest
        // would have waited forever).
        if (!notified && look > 0 && this.running && this.word(this.tail) !== this.cur) this.ctx.venus.stats.idleFound++;
        this.setStatus(RING_IDLE, false);
        last = performance.now();
        continue;
      }
      if (size > this.size) {
        this.ctx.setFatal(`ring ${this.id}: ${size} bytes of commands, more than it has`);
        break;
      }
      const bytes = new Uint8Array(size);
      const view = this.blob.store.view();
      const at = this.cur & (this.size - 1);
      const first = Math.min(size, this.size - at);
      bytes.set(view.subarray(this.buffer + at, this.buffer + at + first));
      if (first < size) bytes.set(view.subarray(this.buffer, this.buffer + size - first), first);
      // The device's entries before the guest wrote these come first (its blobs, for one).
      const renderer = this.ctx.venus.renderer;
      if (renderer.take?.().any) renderer.wakeVcpu?.();
      const head = this.cur;
      await this.ctx.execute(bytes, this, (consumed) => {
        this.cur = (head + consumed) >>> 0;
        Atomics.store(this.words(), this.head >> 2, this.cur | 0);
        this.ctx.ringMoved(this);
      });
      this.cur = (head + size) >>> 0;
      last = performance.now();
    }
    if (this.ctx.fatal) this.setStatus(RING_FATAL, true);
  }
}

// A venus context: its objects (by the ids the guest gives them), rings and the reply stream of
// its own command streams (SUBMIT_3D).
class Context {
  constructor(venus, id) {
    this.venus = venus;
    this.id = id;
    this.objects = new Map();
    this.rings = new Map();
    this.reply = null;
    this.fatal = false;
    this.ringWaiters = []; // { ring, seqno, resolve }
    this.queues = new Map(); // ring index -> queue
  }

  destroy() {
    for (const r of this.rings.values()) r.stop();
    this.rings.clear();
    for (const o of this.objects.values()) destroyObject(this, o);
    this.objects.clear();
    for (const w of this.ringWaiters) w.resolve();
    this.ringWaiters = [];
  }

  setFatal(why) {
    if (!this.fatal) {
      this.venus.stats.fatal++;
      this.venus.error(`context ${this.id}: ${why}`);
    }
    this.fatal = true;
    for (const r of this.rings.values()) r.setStatus(RING_FATAL, true);
    for (const w of this.ringWaiters) w.resolve();
    this.ringWaiters = [];
  }

  // SUBMIT_3D: the stream, then (a fence on ring r - 1) the GPU work on that ring.
  async submit(stream, ring) {
    if (this.fatal) return;
    await this.execute(stream, this, null);
    if (ring > 0) await this.queues.get(ring - 1)?.idle();
  }

  // Runs the commands in `bytes` for `d` (the context or a ring); `moved(consumed)` after each.
  async execute(bytes, d, moved) {
    const dec = new Decoder(bytes);
    while (dec.left() > 0 && !this.fatal) {
      let cmd;
      try {
        cmd = dec.command();
      } catch (e) {
        this.setFatal(e.message);
        return;
      }
      this.venus.stats.commands++;
      if (d !== this) this.venus.stats.ringCommands++;
      try {
        const r = dispatch(this, cmd, d);
        if (r instanceof Promise) {
          d.busy = cmd.name;
          await r;
          d.busy = null;
        }
        if (cmd.flags & GENERATE_REPLY) this.writeReply(d, cmd);
      } catch (e) {
        if (e instanceof Fatal || e instanceof VenusError) this.setFatal(`${cmd.name}: ${e.message}`);
        else {
          this.venus.error(`${cmd.name}: ${e.message}`, e);
          this.setFatal(`${cmd.name}: ${e.message}`);
        }
        return;
      }
      moved?.(dec.at);
    }
  }

  writeReply(d, cmd) {
    const r = d.reply ?? fatal('a reply without a reply stream');
    const view = r.blob.store.view();
    const start = r.offset + r.pos;
    check(start <= r.offset + r.size, 'the reply stream is full');
    const enc = new Encoder(view, start, r.offset + r.size);
    enc.reply(cmd);
    r.pos += enc.at - start;
  }

  // A ring moved on: the device's entries waiting for it may go on.
  ringMoved(ring) {
    if (this.ringWaiters.length === 0) return;
    this.ringWaiters = this.ringWaiters.filter((w) => {
      if (w.ring !== ring || ((ring.cur - w.seqno) | 0) < 0) return true;
      w.resolve();
      return false;
    });
  }

  waitRing(ring, seqno) {
    if (((ring.cur - seqno) | 0) >= 0) return undefined;
    ring.notify();
    return new Promise((resolve) => this.ringWaiters.push({ ring, seqno, resolve }));
  }

  ring(id) {
    return this.rings.get(id) ?? fatal(`no ring ${id}`);
  }

  // Objects.

  add(id, obj) {
    check(id !== 0, 'an object id of 0');
    check(this.objects.size < MAX_OBJECTS, 'too many objects');
    const old = this.objects.get(id);
    if (old) destroyObject(this, old);
    obj.id = id;
    this.objects.set(id, obj);
    return obj;
  }

  get(id, type) {
    const o = this.objects.get(id);
    check(o && (!type || o.type === type), `no ${type ?? 'object'} ${id}`);
    return o;
  }

  maybe(id, type) {
    if (!id) return null;
    return this.get(id, type);
  }

  remove(id) {
    const o = this.objects.get(id);
    if (!o) return;
    destroyObject(this, o);
    this.objects.delete(id);
  }
}

function destroyObject(ctx, o) {
  switch (o.type) {
    case 'memory':
      ctx.venus.release(o.store);
      o.gpu?.destroy();
      break;
    case 'image':
      o.texture?.destroy();
      break;
    default:
  }
}

// The physical device's limits, from the adapter's (or WebGPU's defaults).
function deviceLimits(l) {
  const get = (k, d) => l?.[k] ?? d;
  return {
    maxTexture2D: Math.min(MAX_IMAGE, get('maxTextureDimension2D', 8192)),
    maxLayers: Math.min(MAX_LAYERS, get('maxTextureArrayLayers', 256)),
    maxBuffer: get('maxBufferSize', 256 * 2 ** 20),
    maxUniform: Math.min(65536, get('maxUniformBufferBindingSize', 65536)),
    maxStorage: get('maxStorageBufferBindingSize', 128 * 2 ** 20),
    maxColor: Math.min(8, get('maxColorAttachments', 8)),
    maxVertexBuffers: get('maxVertexBuffers', 8),
    maxVertexAttributes: get('maxVertexAttributes', 16),
    maxSampled: get('maxSampledTexturesPerShaderStage', 16),
    maxSamplers: get('maxSamplersPerShaderStage', 16),
    maxUniforms: get('maxUniformBuffersPerShaderStage', 12),
    maxStorages: get('maxStorageBuffersPerShaderStage', 8),
    maxInterStage: get('maxInterStageShaderVariables', 16),
  };
}

const bytesOf = (s, n) => {
  const b = new Uint8Array(n);
  b.set(new TextEncoder().encode(s).subarray(0, n - 1));
  return b;
};
const uuid = (seed) => Uint8Array.from({ length: 16 }, (_, i) => (seed * 31 + i * 17) & 0xff);

// Commands. Each takes (ctx, args, d) and fills args' out values (the codec encodes the reply);
// one returning a Promise is done when it settles.
const H = {};

// The venus transport.
H.vkSetReplyCommandStreamMESA = (ctx, a, d) => {
  const s = a.pStream;
  const blob = ctx.venus.blob(s.resourceId);
  check(s.offset + s.size <= blob.size, 'a reply stream outside its blob');
  d.reply = { blob, offset: s.offset, size: s.size, pos: 0 };
};
H.vkSeekReplyCommandStreamMESA = (ctx, a, d) => {
  const r = d.reply ?? fatal('no reply stream');
  check(a.position <= r.size, 'a reply position outside the stream');
  r.pos = a.position;
};
H.vkExecuteCommandStreamsMESA = async (ctx, a, d) => {
  check(a.streamCount > 0, 'no streams');
  check(!d.executing, 'nested command streams');
  d.executing = true;
  try {
    for (let i = 0; i < a.streamCount; i++) {
      const s = a.pStreams[i];
      if (a.pReplyPositions) H.vkSeekReplyCommandStreamMESA(ctx, { position: a.pReplyPositions[i] }, d);
      if (!s.size) continue;
      const blob = ctx.venus.blob(s.resourceId);
      check(s.offset + s.size <= blob.size, 'a command stream outside its blob');
      await ctx.execute(blob.store.view().slice(s.offset, s.offset + s.size), d, null);
    }
  } finally {
    d.executing = false;
  }
};
H.vkCreateRingMESA = (ctx, a) => {
  check(ctx.rings.size < MAX_RINGS, 'too many rings');
  check(!ctx.rings.has(a.ring), `ring ${a.ring} exists`);
  ctx.rings.set(a.ring, new VenusRing(ctx, a.ring, a.pCreateInfo));
};
H.vkDestroyRingMESA = (ctx, a) => {
  ctx.ring(a.ring).stop();
  ctx.rings.delete(a.ring);
};
H.vkNotifyRingMESA = (ctx, a) => {
  ctx.venus.stats.notifies++;
  ctx.ring(a.ring).notify();
};
H.vkWriteRingExtraMESA = (ctx, a) => {
  const r = ctx.ring(a.ring);
  check(a.offset % 4 === 0 && a.offset + 4 <= r.extraSize, 'outside the ring\'s extra');
  Atomics.store(r.words(), (r.extra + a.offset) >> 2, a.value | 0);
};
H.vkSubmitVirtqueueSeqnoMESA = (ctx, a) => {
  const r = ctx.ring(a.ring);
  r.virtqueueSeqno = a.seqno;
  r.notify();
  r.waiters = r.waiters.filter((w) => {
    if (w.seqno > a.seqno) return true;
    w.resolve();
    return false;
  });
};
H.vkWaitVirtqueueSeqnoMESA = (ctx, a, d) => {
  check(d instanceof VenusRing, 'vkWaitVirtqueueSeqnoMESA outside a ring');
  if (d.virtqueueSeqno >= a.seqno) return undefined;
  return new Promise((resolve) => d.waiters.push({ seqno: a.seqno, resolve }));
};
H.vkWaitRingSeqnoMESA = (ctx, a) => ctx.waitRing(ctx.ring(a.ring), a.seqno);
H.vkGetMemoryResourcePropertiesMESA = (ctx, a) => {
  a.ret = VK.SUCCESS;
  a.pMemoryResourceProperties.memoryTypeBits = 1;
};
H.vkResetFenceResourceMESA = (ctx, a) => {
  const f = ctx.maybe(a.fence, 'fence');
  if (f) f.signaled = false;
};
H.vkWaitSemaphoreResourceMESA = () => {};
H.vkImportSemaphoreResourceMESA = () => {};

// The instance and the physical device.
H.vkEnumerateInstanceVersion = (ctx, a) => {
  a.ret = VK.SUCCESS;
  a.pApiVersion = API_VERSION;
};
const noProperties = (ctx, a) => {
  a.ret = VK.SUCCESS;
  a.pPropertyCount = 0;
  a.pProperties = null;
};
H.vkEnumerateInstanceExtensionProperties = noProperties;
H.vkEnumerateInstanceLayerProperties = noProperties;
H.vkEnumerateDeviceExtensionProperties = noProperties;
H.vkEnumerateDeviceLayerProperties = noProperties;
H.vkCreateInstance = (ctx, a) => {
  const info = a.pCreateInfo;
  if (info.enabledExtensionCount || info.enabledLayerCount) {
    a.ret = info.enabledLayerCount ? VK.LAYER_NOT_PRESENT : VK.EXTENSION_NOT_PRESENT;
    return;
  }
  ctx.add(a.pInstance, { type: 'instance' });
  a.ret = VK.SUCCESS;
};
H.vkDestroyInstance = (ctx, a) => ctx.remove(a.instance);
H.vkEnumeratePhysicalDevices = (ctx, a) => {
  if (!a.pPhysicalDevices) {
    a.pPhysicalDeviceCount = 1;
  } else {
    if (a.pPhysicalDevices.length > 0) {
      const id = a.pPhysicalDevices[0];
      if (!ctx.objects.has(id)) ctx.add(id, { type: 'physicalDevice' });
      ctx.physicalDevice = id;
    }
    a.pPhysicalDeviceCount = Math.min(1, a.pPhysicalDevices.length);
    a.pPhysicalDevices = a.pPhysicalDevices.slice(0, 1);
  }
  a.ret = a.pPhysicalDevices && a.pPhysicalDevices.length === 0 ? VK.INCOMPLETE : VK.SUCCESS;
};
H.vkEnumeratePhysicalDeviceGroups = (ctx, a) => {
  if (!a.pPhysicalDeviceGroupProperties) {
    a.pPhysicalDeviceGroupCount = 1;
  } else {
    const g = a.pPhysicalDeviceGroupProperties[0];
    if (g) {
      g.physicalDeviceCount = 1;
      g.physicalDevices = Array.from({ length: 32 }, (_, i) => (i === 0 ? ctx.physicalDevice ?? 0 : 0));
      g.subsetAllocation = 0;
    }
    a.pPhysicalDeviceGroupProperties = a.pPhysicalDeviceGroupProperties.slice(0, 1);
    a.pPhysicalDeviceGroupCount = a.pPhysicalDeviceGroupProperties.length;
  }
  a.ret = VK.SUCCESS;
};

function fillProperties(ctx, p) {
  const l = ctx.venus.limits;
  Object.assign(p, {
    apiVersion: API_VERSION,
    driverVersion: version(0, 1, 0),
    vendorID: 0x10005, // VK_VENDOR_ID_MESA
    deviceID: 0x5767, // "Wg"
    deviceType: 3, // VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU
    deviceName: ctx.venus.name,
    pipelineCacheUUID: uuid(1),
    sparseProperties: {},
  });
  p.limits = {
    maxImageDimension1D: l.maxTexture2D, maxImageDimension2D: l.maxTexture2D, maxImageDimension3D: 2048,
    maxImageDimensionCube: l.maxTexture2D, maxImageArrayLayers: l.maxLayers, maxTexelBufferElements: 65536,
    maxUniformBufferRange: l.maxUniform, maxStorageBufferRange: Math.min(l.maxStorage, 2 ** 31), maxPushConstantsSize: 128,
    maxMemoryAllocationCount: 4096, maxSamplerAllocationCount: 4000, bufferImageGranularity: 1, sparseAddressSpaceSize: 0,
    maxBoundDescriptorSets: 4, maxPerStageDescriptorSamplers: l.maxSamplers, maxPerStageDescriptorUniformBuffers: Math.min(12, l.maxUniforms - 1),
    maxPerStageDescriptorStorageBuffers: Math.min(4, l.maxStorages), maxPerStageDescriptorSampledImages: l.maxSampled,
    maxPerStageDescriptorStorageImages: 4, maxPerStageDescriptorInputAttachments: 4, maxPerStageResources: 128,
    maxDescriptorSetSamplers: 96, maxDescriptorSetUniformBuffers: 72, maxDescriptorSetUniformBuffersDynamic: 8,
    maxDescriptorSetStorageBuffers: 24, maxDescriptorSetStorageBuffersDynamic: 4, maxDescriptorSetSampledImages: 96,
    maxDescriptorSetStorageImages: 24, maxDescriptorSetInputAttachments: 4, maxVertexInputAttributes: l.maxVertexAttributes,
    maxVertexInputBindings: l.maxVertexBuffers, maxVertexInputAttributeOffset: 2047, maxVertexInputBindingStride: 2048,
    maxVertexOutputComponents: 4 * l.maxInterStage, maxFragmentInputComponents: 4 * l.maxInterStage,
    maxFragmentOutputAttachments: l.maxColor, maxFragmentDualSrcAttachments: 0, maxFragmentCombinedOutputResources: l.maxColor + 4,
    maxComputeSharedMemorySize: 16384, maxComputeWorkGroupCount: [65535, 65535, 65535], maxComputeWorkGroupInvocations: 256,
    maxComputeWorkGroupSize: [256, 256, 64], subPixelPrecisionBits: 4, subTexelPrecisionBits: 4, mipmapPrecisionBits: 4,
    maxDrawIndexedIndexValue: 0xffffffff, maxDrawIndirectCount: 1, maxSamplerLodBias: 2, maxSamplerAnisotropy: 16,
    maxViewports: 1, maxViewportDimensions: [l.maxTexture2D, l.maxTexture2D], viewportBoundsRange: [-2 * l.maxTexture2D, 2 * l.maxTexture2D - 1],
    viewportSubPixelBits: 0, minMemoryMapAlignment: 64, minTexelBufferOffsetAlignment: 256, minUniformBufferOffsetAlignment: 256,
    minStorageBufferOffsetAlignment: 256, minTexelOffset: -8, maxTexelOffset: 7, minTexelGatherOffset: -8, maxTexelGatherOffset: 7,
    minInterpolationOffset: -0.5, maxInterpolationOffset: 0.4375, subPixelInterpolationOffsetBits: 4,
    maxFramebufferWidth: l.maxTexture2D, maxFramebufferHeight: l.maxTexture2D, maxFramebufferLayers: 1,
    framebufferColorSampleCounts: 1, framebufferDepthSampleCounts: 1, framebufferStencilSampleCounts: 1,
    framebufferNoAttachmentsSampleCounts: 1, maxColorAttachments: l.maxColor, sampledImageColorSampleCounts: 1,
    sampledImageIntegerSampleCounts: 1, sampledImageDepthSampleCounts: 1, sampledImageStencilSampleCounts: 1,
    storageImageSampleCounts: 1, maxSampleMaskWords: 1, timestampComputeAndGraphics: 0, timestampPeriod: 1,
    maxClipDistances: 0, maxCullDistances: 0, maxCombinedClipAndCullDistances: 0, discreteQueuePriorities: 2,
    pointSizeRange: [1, 1], lineWidthRange: [1, 1], pointSizeGranularity: 0, lineWidthGranularity: 0, strictLines: 0,
    standardSampleLocations: 1, optimalBufferCopyOffsetAlignment: 256, optimalBufferCopyRowPitchAlignment: 256,
    nonCoherentAtomSize: 64,
  };
}

// The pNext structs of a properties or features query, filled.
function fillNext(ctx, list) {
  for (const s of list ?? []) {
    switch (s.$) {
      case 'VkPhysicalDeviceIDProperties':
        Object.assign(s, { deviceUUID: uuid(2), driverUUID: uuid(3), deviceLUID: new Uint8Array(8), deviceNodeMask: 0, deviceLUIDValid: 0 });
        break;
      case 'VkPhysicalDeviceSubgroupProperties':
        Object.assign(s, { subgroupSize: 1, supportedStages: 0x20, supportedOperations: 1, quadOperationsInAllStages: 0 });
        break;
      case 'VkPhysicalDevicePointClippingProperties':
        s.pointClippingBehavior = 0;
        break;
      case 'VkPhysicalDeviceMultiviewProperties':
        Object.assign(s, { maxMultiviewViewCount: 1, maxMultiviewInstanceIndex: 0 });
        break;
      case 'VkPhysicalDeviceMaintenance3Properties':
        Object.assign(s, { maxPerSetDescriptors: 1024, maxMemoryAllocationSize: Math.min(MAX_ALLOCATION, ctx.venus.limits.maxBuffer) });
        break;
      case 'VkPhysicalDeviceProtectedMemoryProperties':
        s.protectedNoFault = 0;
        break;
      case 'VkPhysicalDeviceVulkan11Properties':
        Object.assign(s, { deviceUUID: uuid(2), driverUUID: uuid(3), deviceLUID: new Uint8Array(8), subgroupSize: 1,
          subgroupSupportedStages: 0x20, subgroupSupportedOperations: 1, pointClippingBehavior: 0, maxMultiviewViewCount: 1,
          maxPerSetDescriptors: 1024, maxMemoryAllocationSize: Math.min(MAX_ALLOCATION, ctx.venus.limits.maxBuffer) });
        break;
      case 'VkPhysicalDeviceSamplerYcbcrConversionFeatures':
      default:
        // Features and anything else: all off (zeros).
        break;
    }
  }
}

const FEATURES = {
  robustBufferAccess: 1, fullDrawIndexUint32: 1, imageCubeArray: 1, independentBlend: 1, depthBiasClamp: 1,
  samplerAnisotropy: 1, shaderSampledImageArrayDynamicIndexing: 0,
};

H.vkGetPhysicalDeviceProperties = (ctx, a) => fillProperties(ctx, a.pProperties);
H.vkGetPhysicalDeviceProperties2 = (ctx, a) => {
  fillProperties(ctx, (a.pProperties.properties ??= {}));
  fillNext(ctx, a.pProperties.next);
};
H.vkGetPhysicalDeviceFeatures = (ctx, a) => Object.assign(a.pFeatures, FEATURES);
H.vkGetPhysicalDeviceFeatures2 = (ctx, a) => {
  a.pFeatures.features = { ...FEATURES };
  fillNext(ctx, a.pFeatures.next);
};
const QUEUE_FAMILY = { queueFlags: 0x7, queueCount: 1, timestampValidBits: 0, minImageTransferGranularity: { width: 1, height: 1, depth: 1 } };
H.vkGetPhysicalDeviceQueueFamilyProperties = (ctx, a) => {
  if (a.pQueueFamilyProperties) {
    a.pQueueFamilyProperties = a.pQueueFamilyProperties.slice(0, 1).map(() => ({ ...QUEUE_FAMILY }));
    a.pQueueFamilyPropertyCount = a.pQueueFamilyProperties.length;
  } else a.pQueueFamilyPropertyCount = 1;
};
H.vkGetPhysicalDeviceQueueFamilyProperties2 = (ctx, a) => {
  if (a.pQueueFamilyProperties) {
    a.pQueueFamilyProperties = a.pQueueFamilyProperties.slice(0, 1).map((q) => ({ ...q, queueFamilyProperties: { ...QUEUE_FAMILY } }));
    a.pQueueFamilyPropertyCount = a.pQueueFamilyProperties.length;
  } else a.pQueueFamilyPropertyCount = 1;
};
function fillMemoryProperties(p) {
  p.memoryTypeCount = 1;
  // DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT | HOST_CACHED.
  p.memoryTypes = Array.from({ length: 32 }, (_, i) => (i === 0 ? { propertyFlags: 0xf, heapIndex: 0 } : {}));
  p.memoryHeapCount = 1;
  p.memoryHeaps = Array.from({ length: 16 }, (_, i) => (i === 0 ? { size: MAX_MEMORY, flags: 1 } : {}));
}
H.vkGetPhysicalDeviceMemoryProperties = (ctx, a) => fillMemoryProperties(a.pMemoryProperties);
H.vkGetPhysicalDeviceMemoryProperties2 = (ctx, a) => {
  fillMemoryProperties((a.pMemoryProperties.memoryProperties ??= {}));
};
function formatProperties(format) {
  const f = FORMATS.get(format);
  return { linearTilingFeatures: 0, optimalTilingFeatures: f?.gpu ? f.features & ~F.vertex : 0,
    bufferFeatures: f?.vertex ? F.vertex : 0 };
}
H.vkGetPhysicalDeviceFormatProperties = (ctx, a) => Object.assign(a.pFormatProperties, formatProperties(a.format));
H.vkGetPhysicalDeviceFormatProperties2 = (ctx, a) => {
  a.pFormatProperties.formatProperties = formatProperties(a.format);
};
// Usage bits (VkImageUsageFlagBits) -> the format features each needs.
function imageFormatProperties(format, type, tiling, usage, flags) {
  const f = FORMATS.get(format);
  if (!f?.gpu || tiling !== 0 || type > 2) return null;
  const need = [[0x1, F.transferSrc], [0x2, F.transferDst], [0x4, F.sampled], [0x10, F.color], [0x20, F.depth], [0x80, F.color | F.depth]];
  for (const [bit, feature] of need) {
    if (usage & bit && !(f.features & feature)) return null;
  }
  if (usage & 0x8) return null; // storage images
  if (type === 2 && f.aspects) return null;
  const l = MAX_IMAGE;
  return {
    maxExtent: { width: type === 2 ? 2048 : l, height: type === 0 ? 1 : type === 2 ? 2048 : l, depth: type === 2 ? 2048 : 1 },
    maxMipLevels: type === 2 ? 12 : 14, maxArrayLayers: type === 2 ? 1 : MAX_LAYERS, sampleCounts: 1,
    maxResourceSize: MAX_ALLOCATION, flags,
  };
}
H.vkGetPhysicalDeviceImageFormatProperties = (ctx, a) => {
  const p = imageFormatProperties(a.format, a.type, a.tiling, a.usage, a.flags);
  if (!p) {
    a.ret = VK.FORMAT_NOT_SUPPORTED;
    return;
  }
  Object.assign(a.pImageFormatProperties, p);
  a.ret = VK.SUCCESS;
};
H.vkGetPhysicalDeviceImageFormatProperties2 = (ctx, a) => {
  const i = a.pImageFormatInfo;
  const external = i.next?.find((n) => n.$ === 'VkPhysicalDeviceExternalImageFormatInfo');
  const p = imageFormatProperties(i.format, i.type, i.tiling, i.usage, i.flags);
  if (!p || external?.handleType) {
    a.ret = VK.FORMAT_NOT_SUPPORTED;
    return;
  }
  a.pImageFormatProperties.imageFormatProperties = p;
  a.ret = VK.SUCCESS;
};
H.vkGetPhysicalDeviceSparseImageFormatProperties = (ctx, a) => {
  a.pPropertyCount = 0;
  a.pProperties = null;
};
H.vkGetPhysicalDeviceSparseImageFormatProperties2 = (ctx, a) => {
  a.pPropertyCount = 0;
  a.pProperties = null;
};
H.vkGetPhysicalDeviceExternalBufferProperties = (ctx, a) => {
  a.pExternalBufferProperties.externalMemoryProperties = {};
};
H.vkGetPhysicalDeviceExternalSemaphoreProperties = () => {};
H.vkGetPhysicalDeviceExternalFenceProperties = () => {};

// The device and its queue.
H.vkCreateDevice = (ctx, a) => {
  const info = a.pCreateInfo;
  if (info.enabledExtensionCount) {
    a.ret = VK.EXTENSION_NOT_PRESENT;
    return;
  }
  ctx.add(a.pDevice, { type: 'device' });
  a.ret = VK.SUCCESS;
};
H.vkDestroyDevice = (ctx, a) => {
  ctx.remove(a.device);
  for (const [id, o] of ctx.objects) {
    if (o.type !== 'instance' && o.type !== 'physicalDevice') {
      destroyObject(ctx, o);
      ctx.objects.delete(id);
    }
  }
  ctx.queues.clear();
};
function getQueue(ctx, id, ringIdx) {
  let q = ctx.objects.get(id);
  if (!q || q.type !== 'queue') q = ctx.add(id, new Queue(ctx));
  if (ringIdx !== undefined) {
    q.ringIdx = ringIdx;
    ctx.queues.set(ringIdx, q);
  }
  return q;
}
H.vkGetDeviceQueue = (ctx, a) => {
  check(a.queueFamilyIndex === 0 && a.queueIndex === 0, 'no such queue');
  getQueue(ctx, a.pQueue);
};
H.vkGetDeviceQueue2 = (ctx, a) => {
  const info = a.pQueueInfo;
  check(info.queueFamilyIndex === 0 && info.queueIndex === 0, 'no such queue');
  const timeline = info.next?.find((n) => n.$ === 'VkDeviceQueueTimelineInfoMESA');
  check(!timeline || timeline.ringIdx < 64, 'a ring index out of range');
  getQueue(ctx, a.pQueue, timeline?.ringIdx);
};
H.vkDeviceWaitIdle = (ctx, a) => {
  a.ret = VK.SUCCESS;
  return Promise.all([...ctx.objects.values()].filter((o) => o.type === 'queue').map((q) => q.idle()));
};
H.vkQueueWaitIdle = (ctx, a) => {
  a.ret = VK.SUCCESS;
  return ctx.get(a.queue, 'queue').idle();
};
H.vkQueueSubmit = (ctx, a) => {
  const q = ctx.get(a.queue, 'queue');
  const fence = ctx.maybe(a.fence, 'fence');
  const cbs = [];
  for (const s of a.pSubmits ?? []) for (const id of s.pCommandBuffers ?? []) cbs.push(ctx.get(id, 'commandBuffer'));
  ctx.venus.stats.queueSubmits++;
  q.submit(cbs, fence);
  a.ret = VK.SUCCESS;
};
H.vkQueueBindSparse = (ctx, a) => {
  a.ret = VK.FEATURE_NOT_PRESENT;
};

// Memory.
H.vkAllocateMemory = (ctx, a) => {
  const info = a.pAllocateInfo;
  const size = info.allocationSize;
  if (info.memoryTypeIndex !== 0 || size === 0) {
    a.ret = VK.OUT_OF_DEVICE_MEMORY;
    return;
  }
  if (size > MAX_ALLOCATION || ctx.venus.memoryBytes + size > MAX_MEMORY) {
    a.ret = VK.OUT_OF_DEVICE_MEMORY;
    return;
  }
  // Whole pages: the guest maps a page-aligned blob of it.
  const pages = align(size, 4096);
  ctx.venus.memoryBytes += pages;
  const store = new Store(pages);
  store.charged = pages;
  store.refs = 1;
  ctx.add(a.pMemory, { type: 'memory', store, size, gpu: null, shadow: null });
  a.ret = VK.SUCCESS;
};
H.vkFreeMemory = (ctx, a) => ctx.remove(a.memory);
H.vkGetDeviceMemoryCommitment = (ctx, a) => {
  a.pCommittedMemoryInBytes = ctx.get(a.memory, 'memory').size;
};
const align = (v, n) => Math.ceil(v / n) * n;
H.vkGetBufferMemoryRequirements = (ctx, a) => {
  const b = ctx.get(a.buffer, 'buffer');
  Object.assign(a.pMemoryRequirements, { size: align(b.size, 4), alignment: 256, memoryTypeBits: 1 });
};
H.vkGetBufferMemoryRequirements2 = (ctx, a) => {
  const b = ctx.get(a.pInfo.buffer, 'buffer');
  a.pMemoryRequirements.memoryRequirements = { size: align(b.size, 4), alignment: 256, memoryTypeBits: 1 };
  for (const n of a.pMemoryRequirements.next ?? []) Object.assign(n, { prefersDedicatedAllocation: 0, requiresDedicatedAllocation: 0 });
};
function imageBytes(img) {
  const f = FORMATS.get(img.format);
  let total = 0;
  for (let l = 0; l < img.mipLevels; l++) {
    total += Math.max(1, img.width >> l) * Math.max(1, img.height >> l) * Math.max(1, img.depth >> l) * f.bytes;
  }
  return align(total * img.layers, 4096);
}
H.vkGetImageMemoryRequirements = (ctx, a) => {
  Object.assign(a.pMemoryRequirements, { size: imageBytes(ctx.get(a.image, 'image')), alignment: 4096, memoryTypeBits: 1 });
};
H.vkGetImageMemoryRequirements2 = (ctx, a) => {
  a.pMemoryRequirements.memoryRequirements = { size: imageBytes(ctx.get(a.pInfo.image, 'image')), alignment: 4096, memoryTypeBits: 1 };
  for (const n of a.pMemoryRequirements.next ?? []) Object.assign(n, { prefersDedicatedAllocation: 0, requiresDedicatedAllocation: 0 });
};
H.vkGetImageSparseMemoryRequirements = (ctx, a) => {
  a.pSparseMemoryRequirementCount = 0;
  a.pSparseMemoryRequirements = null;
};
H.vkGetImageSparseMemoryRequirements2 = (ctx, a) => {
  a.pSparseMemoryRequirementCount = 0;
  a.pSparseMemoryRequirements = null;
};
function bindBuffer(ctx, id, memId, offset) {
  const b = ctx.get(id, 'buffer');
  const m = ctx.get(memId, 'memory');
  check(offset + b.size <= m.size, 'a buffer bound past its memory\'s end');
  b.memory = m;
  b.offset = offset;
}
H.vkBindBufferMemory = (ctx, a) => {
  bindBuffer(ctx, a.buffer, a.memory, a.memoryOffset);
  a.ret = VK.SUCCESS;
};
H.vkBindBufferMemory2 = (ctx, a) => {
  for (const i of a.pBindInfos) bindBuffer(ctx, i.buffer, i.memory, i.memoryOffset);
  a.ret = VK.SUCCESS;
};
H.vkBindImageMemory = (ctx, a) => {
  ctx.get(a.image, 'image').memory = ctx.get(a.memory, 'memory');
  a.ret = VK.SUCCESS;
};
H.vkBindImageMemory2 = (ctx, a) => {
  for (const i of a.pBindInfos) ctx.get(i.image, 'image').memory = ctx.get(i.memory, 'memory');
  a.ret = VK.SUCCESS;
};
H.vkGetDeviceGroupPeerMemoryFeatures = (ctx, a) => {
  a.pPeerMemoryFeatures = 0xf;
};
H.vkGetBufferDeviceAddress = (ctx, a) => {
  a.ret = 0;
};
H.vkGetDeviceMemoryOpaqueCaptureAddress = (ctx, a) => {
  a.ret = 0;
};

// Synchronization.
H.vkCreateFence = (ctx, a) => {
  ctx.add(a.pFence, { type: 'fence', signaled: !!(a.pCreateInfo.flags & 1), waiters: [] });
  a.ret = VK.SUCCESS;
};
H.vkDestroyFence = (ctx, a) => ctx.remove(a.fence);
H.vkResetFences = (ctx, a) => {
  for (const id of a.pFences ?? []) ctx.get(id, 'fence').signaled = false;
  a.ret = VK.SUCCESS;
};
H.vkGetFenceStatus = (ctx, a) => {
  a.ret = ctx.get(a.fence, 'fence').signaled ? VK.SUCCESS : VK.NOT_READY;
};
H.vkWaitForFences = async (ctx, a) => {
  const fences = (a.pFences ?? []).map((id) => ctx.get(id, 'fence'));
  const done = () => (a.waitAll ? fences.every((f) => f.signaled) : fences.some((f) => f.signaled));
  const deadline = performance.now() + Math.min(Number(a.timeout) / 1e6, 60_000);
  while (!done() && performance.now() < deadline && !ctx.fatal) await sleep(1);
  a.ret = done() ? VK.SUCCESS : VK.TIMEOUT;
};
H.vkCreateSemaphore = (ctx, a) => {
  const t = a.pCreateInfo.next?.find((n) => n.$ === 'VkSemaphoreTypeCreateInfo');
  ctx.add(a.pSemaphore, { type: 'semaphore', value: t?.initialValue ?? 0 });
  a.ret = VK.SUCCESS;
};
H.vkDestroySemaphore = (ctx, a) => ctx.remove(a.semaphore);
H.vkGetSemaphoreCounterValue = (ctx, a) => {
  a.pValue = ctx.get(a.semaphore, 'semaphore').value;
  a.ret = VK.SUCCESS;
};
H.vkSignalSemaphore = (ctx, a) => {
  ctx.get(a.pSignalInfo.semaphore, 'semaphore').value = a.pSignalInfo.value;
  a.ret = VK.SUCCESS;
};
H.vkWaitSemaphores = (ctx, a) => {
  a.ret = VK.SUCCESS;
};
H.vkCreateEvent = (ctx, a) => {
  ctx.add(a.pEvent, { type: 'event', set: false });
  a.ret = VK.SUCCESS;
};
H.vkDestroyEvent = (ctx, a) => ctx.remove(a.event);
H.vkGetEventStatus = (ctx, a) => {
  a.ret = ctx.get(a.event, 'event').set ? VK.EVENT_SET : VK.EVENT_RESET;
};
H.vkSetEvent = (ctx, a) => {
  ctx.get(a.event, 'event').set = true;
  a.ret = VK.SUCCESS;
};
H.vkResetEvent = (ctx, a) => {
  ctx.get(a.event, 'event').set = false;
  a.ret = VK.SUCCESS;
};
H.vkCreateQueryPool = (ctx, a) => {
  ctx.add(a.pQueryPool, { type: 'queryPool', info: a.pCreateInfo });
  a.ret = VK.SUCCESS;
};
H.vkDestroyQueryPool = (ctx, a) => ctx.remove(a.queryPool);
H.vkGetQueryPoolResults = (ctx, a) => {
  check(a.dataSize <= 1 << 20, 'too much query data');
  a.pData = new Uint8Array(a.dataSize);
  a.ret = VK.SUCCESS;
};
H.vkResetQueryPool = () => {};

// Resources.
H.vkCreateBuffer = (ctx, a) => {
  const i = a.pCreateInfo;
  if (i.size > ctx.venus.limits.maxBuffer) {
    a.ret = VK.OUT_OF_DEVICE_MEMORY;
    return;
  }
  ctx.add(a.pBuffer, { type: 'buffer', size: i.size, usage: i.usage, memory: null, offset: 0 });
  a.ret = VK.SUCCESS;
};
H.vkDestroyBuffer = (ctx, a) => ctx.remove(a.buffer);
H.vkCreateBufferView = (ctx, a) => {
  ctx.add(a.pView, { type: 'bufferView', info: a.pCreateInfo });
  a.ret = VK.SUCCESS;
};
H.vkDestroyBufferView = (ctx, a) => ctx.remove(a.bufferView);
H.vkCreateImage = (ctx, a) => {
  const i = a.pCreateInfo;
  const f = FORMATS.get(i.format);
  if (!f?.gpu || i.tiling !== 0 || i.samples !== 1 || !imageFormatProperties(i.format, i.imageType, i.tiling, i.usage, i.flags)) {
    a.ret = VK.FORMAT_NOT_SUPPORTED;
    return;
  }
  const e = i.extent;
  check(e.width > 0 && e.height > 0 && e.depth > 0 && e.width <= MAX_IMAGE && e.height <= MAX_IMAGE && e.depth <= 2048, 'an image too large');
  check(i.mipLevels >= 1 && i.mipLevels <= 15 && i.arrayLayers >= 1 && i.arrayLayers <= MAX_LAYERS, 'bad image levels or layers');
  ctx.add(a.pImage, { type: 'image', format: i.format, fmt: f, imageType: i.imageType, width: e.width, height: e.height, depth: e.depth,
    mipLevels: i.mipLevels, layers: i.arrayLayers, usage: i.usage, flags: i.flags, texture: null, memory: null });
  a.ret = VK.SUCCESS;
};
H.vkDestroyImage = (ctx, a) => ctx.remove(a.image);
H.vkGetImageSubresourceLayout = (ctx, a) => {
  Object.assign(a.pLayout, { offset: 0, size: 0, rowPitch: 0, arrayPitch: 0, depthPitch: 0 });
};
H.vkCreateImageView = (ctx, a) => {
  const i = a.pCreateInfo;
  const image = ctx.get(i.image, 'image');
  ctx.add(a.pView, { type: 'imageView', image, info: i, view: null });
  a.ret = VK.SUCCESS;
};
H.vkDestroyImageView = (ctx, a) => ctx.remove(a.imageView);
H.vkCreateSampler = (ctx, a) => {
  ctx.add(a.pSampler, { type: 'sampler', info: a.pCreateInfo, sampler: null });
  a.ret = VK.SUCCESS;
};
H.vkDestroySampler = (ctx, a) => ctx.remove(a.sampler);
H.vkCreateShaderModule = (ctx, a) => {
  const code = a.pCreateInfo.pCode;
  check(code && code.length > 5, 'an empty shader module');
  ctx.add(a.pShaderModule, { type: 'shaderModule', code: Uint32Array.from(code), translated: new Map() });
  a.ret = VK.SUCCESS;
};
H.vkDestroyShaderModule = (ctx, a) => ctx.remove(a.shaderModule);
H.vkCreatePipelineCache = (ctx, a) => {
  ctx.add(a.pPipelineCache, { type: 'pipelineCache' });
  a.ret = VK.SUCCESS;
};
H.vkDestroyPipelineCache = (ctx, a) => ctx.remove(a.pipelineCache);
H.vkGetPipelineCacheData = (ctx, a) => {
  // An empty cache: just the header Vulkan prescribes (VkPipelineCacheHeaderVersionOne).
  const header = new Uint8Array(32);
  const dv = new DataView(header.buffer);
  dv.setUint32(0, 32, true);
  dv.setUint32(4, 1, true);
  dv.setUint32(8, 0x10005, true);
  dv.setUint32(12, 0x5767, true);
  header.set(uuid(1), 16);
  if (!a.pData) {
    a.pDataSize = 32;
    a.ret = VK.SUCCESS;
  } else if (a.pData.size < 32) {
    a.pDataSize = 0;
    a.pData = null;
    a.ret = VK.INCOMPLETE;
  } else {
    a.pDataSize = 32;
    a.pData = header;
    a.ret = VK.SUCCESS;
  }
};
H.vkMergePipelineCaches = (ctx, a) => {
  a.ret = VK.SUCCESS;
};
// The shader modules a pipeline's stages use, held by it (the guest may destroy them right after).
const stageModules = (ctx, info) => (info.pStages ?? []).map((st) => ctx.get(st.module, 'shaderModule'));
H.vkCreateGraphicsPipelines = (ctx, a) => {
  check(a.pCreateInfos?.length === a.pPipelines?.length, 'pipelines and their create infos differ');
  a.pCreateInfos.forEach((info, i) => {
    ctx.add(a.pPipelines[i], { type: 'pipeline', graphics: true, info, layout: ctx.get(info.layout, 'pipelineLayout'),
      modules: stageModules(ctx, info), variants: new Map() });
  });
  a.ret = VK.SUCCESS;
};
H.vkCreateComputePipelines = (ctx, a) => {
  check(a.pCreateInfos?.length === a.pPipelines?.length, 'pipelines and their create infos differ');
  a.pCreateInfos.forEach((info, i) => {
    ctx.add(a.pPipelines[i], { type: 'pipeline', graphics: false, info, layout: ctx.get(info.layout, 'pipelineLayout'),
      modules: [ctx.get(info.stage.module, 'shaderModule')], variants: new Map() });
  });
  a.ret = VK.SUCCESS;
};
H.vkDestroyPipeline = (ctx, a) => ctx.remove(a.pipeline);
H.vkCreatePipelineLayout = (ctx, a) => {
  const i = a.pCreateInfo;
  check(i.setLayoutCount <= 4, 'too many descriptor sets');
  ctx.add(a.pPipelineLayout, { type: 'pipelineLayout', sets: (i.pSetLayouts ?? []).map((id) => ctx.maybe(id, 'descriptorSetLayout')),
    push: i.pPushConstantRanges ?? [] });
  a.ret = VK.SUCCESS;
};
H.vkDestroyPipelineLayout = (ctx, a) => ctx.remove(a.pipelineLayout);
H.vkCreateDescriptorSetLayout = (ctx, a) => {
  const bindings = new Map();
  for (const b of a.pCreateInfo.pBindings ?? []) {
    check(b.binding < 256 && b.descriptorCount <= 64, 'a descriptor binding out of range');
    bindings.set(b.binding, { type: b.descriptorType, count: b.descriptorCount,
      immutable: (b.pImmutableSamplers ?? []).map((id) => ctx.maybe(id, 'sampler')) });
  }
  ctx.add(a.pSetLayout, { type: 'descriptorSetLayout', bindings });
  a.ret = VK.SUCCESS;
};
H.vkDestroyDescriptorSetLayout = (ctx, a) => ctx.remove(a.descriptorSetLayout);
H.vkGetDescriptorSetLayoutSupport = (ctx, a) => {
  a.pSupport.supported = (a.pCreateInfo.pBindings ?? []).every((b) => b.binding < 256 && b.descriptorCount <= 64) ? 1 : 0;
};
H.vkCreateDescriptorPool = (ctx, a) => {
  ctx.add(a.pDescriptorPool, { type: 'descriptorPool', sets: new Set() });
  a.ret = VK.SUCCESS;
};
H.vkDestroyDescriptorPool = (ctx, a) => {
  const pool = ctx.objects.get(a.descriptorPool);
  for (const id of pool?.sets ?? []) ctx.objects.delete(id);
  ctx.remove(a.descriptorPool);
};
H.vkResetDescriptorPool = (ctx, a) => {
  const pool = ctx.get(a.descriptorPool, 'descriptorPool');
  for (const id of pool.sets) ctx.objects.delete(id);
  pool.sets.clear();
  a.ret = VK.SUCCESS;
};
H.vkAllocateDescriptorSets = (ctx, a) => {
  const info = a.pAllocateInfo;
  const pool = ctx.get(info.descriptorPool, 'descriptorPool');
  info.pSetLayouts.forEach((layoutId, i) => {
    const layout = ctx.get(layoutId, 'descriptorSetLayout');
    const id = a.pDescriptorSets[i];
    const bindings = new Map();
    for (const [n, b] of layout.bindings) {
      bindings.set(n, { type: b.type, items: Array.from({ length: b.count }, (_, k) => ({ sampler: b.immutable[k] ?? null })) });
    }
    ctx.add(id, { type: 'descriptorSet', layout, pool, bindings, version: 0 });
    pool.sets.add(id);
  });
  a.ret = VK.SUCCESS;
};
H.vkFreeDescriptorSets = (ctx, a) => {
  const pool = ctx.get(a.descriptorPool, 'descriptorPool');
  for (const id of a.pDescriptorSets ?? []) {
    pool.sets.delete(id);
    ctx.objects.delete(id);
  }
  a.ret = VK.SUCCESS;
};
// Descriptor types (VkDescriptorType).
const D = { sampler: 0, combined: 1, sampledImage: 2, storageImage: 3, uniformTexel: 4, storageTexel: 5, uniform: 6, storage: 7,
  uniformDynamic: 8, storageDynamic: 9, inputAttachment: 10 };
H.vkUpdateDescriptorSets = (ctx, a) => {
  for (const w of a.pDescriptorWrites ?? []) {
    const set = ctx.get(w.dstSet, 'descriptorSet');
    let binding = w.dstBinding;
    let element = w.dstArrayElement;
    for (let i = 0; i < w.descriptorCount; i++) {
      let b = set.bindings.get(binding);
      while (b && element >= b.items.length) {
        element -= b.items.length;
        binding++;
        b = set.bindings.get(binding);
      }
      check(b, 'a descriptor write past the set\'s bindings');
      const item = b.items[element];
      switch (w.descriptorType) {
        case D.sampler:
          item.sampler = ctx.maybe(w.pImageInfo[i].sampler, 'sampler') ?? item.sampler;
          break;
        case D.combined:
        case D.sampledImage:
        case D.storageImage:
        case D.inputAttachment: {
          const info = w.pImageInfo?.[i] ?? fatal('no image info');
          item.view = ctx.maybe(info.imageView, 'imageView');
          if (w.descriptorType === D.combined && !item.immutable) item.sampler = ctx.maybe(info.sampler, 'sampler');
          break;
        }
        case D.uniform:
        case D.storage:
        case D.uniformDynamic:
        case D.storageDynamic: {
          const info = w.pBufferInfo?.[i] ?? fatal('no buffer info');
          item.buffer = ctx.maybe(info.buffer, 'buffer');
          item.offset = info.offset;
          item.range = info.range;
          break;
        }
        default:
          item.texel = w.pTexelBufferView?.[i];
      }
      element++;
    }
    set.version++;
  }
  for (const c of a.pDescriptorCopies ?? []) {
    const src = ctx.get(c.srcSet, 'descriptorSet');
    const dst = ctx.get(c.dstSet, 'descriptorSet');
    for (let i = 0; i < c.descriptorCount; i++) {
      const s = src.bindings.get(c.srcBinding)?.items[c.srcArrayElement + i];
      const d = dst.bindings.get(c.dstBinding)?.items[c.dstArrayElement + i];
      check(s && d, 'a descriptor copy out of range');
      Object.assign(d, s);
    }
    dst.version++;
  }
};
H.vkCreateDescriptorUpdateTemplate = (ctx, a) => {
  ctx.add(a.pDescriptorUpdateTemplate, { type: 'descriptorUpdateTemplate' });
  a.ret = VK.SUCCESS;
};
H.vkDestroyDescriptorUpdateTemplate = (ctx, a) => ctx.remove(a.descriptorUpdateTemplate);
H.vkCreateFramebuffer = (ctx, a) => {
  const i = a.pCreateInfo;
  ctx.add(a.pFramebuffer, { type: 'framebuffer', views: (i.pAttachments ?? []).map((id) => ctx.get(id, 'imageView')),
    width: i.width, height: i.height, layers: i.layers });
  a.ret = VK.SUCCESS;
};
H.vkDestroyFramebuffer = (ctx, a) => ctx.remove(a.framebuffer);
H.vkCreateRenderPass = (ctx, a) => {
  const i = a.pCreateInfo;
  ctx.add(a.pRenderPass, { type: 'renderPass', attachments: i.pAttachments ?? [], subpasses: (i.pSubpasses ?? []).map((s) => ({
    colors: (s.pColorAttachments ?? []).map((r) => r.attachment),
    resolves: (s.pResolveAttachments ?? []).map((r) => r.attachment),
    depth: s.pDepthStencilAttachment ? s.pDepthStencilAttachment.attachment : 0xffffffff,
  })) });
  a.ret = VK.SUCCESS;
};
H.vkCreateRenderPass2 = (ctx, a) => {
  const i = a.pCreateInfo;
  ctx.add(a.pRenderPass, { type: 'renderPass', attachments: i.pAttachments ?? [], subpasses: (i.pSubpasses ?? []).map((s) => ({
    colors: (s.pColorAttachments ?? []).map((r) => r.attachment),
    resolves: (s.pResolveAttachments ?? []).map((r) => r.attachment),
    depth: s.pDepthStencilAttachment ? s.pDepthStencilAttachment.attachment : 0xffffffff,
  })) });
  a.ret = VK.SUCCESS;
};
H.vkDestroyRenderPass = (ctx, a) => ctx.remove(a.renderPass);
H.vkGetRenderAreaGranularity = (ctx, a) => {
  Object.assign(a.pGranularity, { width: 1, height: 1 });
};

// Command pools and buffers: a command buffer is the list of its commands.
H.vkCreateCommandPool = (ctx, a) => {
  ctx.add(a.pCommandPool, { type: 'commandPool', buffers: new Set() });
  a.ret = VK.SUCCESS;
};
H.vkDestroyCommandPool = (ctx, a) => {
  const pool = ctx.objects.get(a.commandPool);
  for (const id of pool?.buffers ?? []) ctx.objects.delete(id);
  ctx.remove(a.commandPool);
};
H.vkResetCommandPool = (ctx, a) => {
  const pool = ctx.get(a.commandPool, 'commandPool');
  for (const id of pool.buffers) {
    const cb = ctx.objects.get(id);
    if (cb) cb.cmds = [];
  }
  a.ret = VK.SUCCESS;
};
H.vkTrimCommandPool = () => {};
H.vkAllocateCommandBuffers = (ctx, a) => {
  const info = a.pAllocateInfo;
  const pool = ctx.get(info.commandPool, 'commandPool');
  for (const id of a.pCommandBuffers) {
    ctx.add(id, { type: 'commandBuffer', pool, cmds: [] });
    pool.buffers.add(id);
  }
  a.ret = VK.SUCCESS;
};
H.vkFreeCommandBuffers = (ctx, a) => {
  const pool = ctx.get(a.commandPool, 'commandPool');
  for (const id of a.pCommandBuffers ?? []) {
    pool.buffers.delete(id);
    ctx.objects.delete(id);
  }
};
H.vkBeginCommandBuffer = (ctx, a) => {
  ctx.get(a.commandBuffer, 'commandBuffer').cmds = [];
  a.ret = VK.SUCCESS;
};
H.vkEndCommandBuffer = (ctx, a) => {
  a.ret = VK.SUCCESS;
};
H.vkResetCommandBuffer = (ctx, a) => {
  ctx.get(a.commandBuffer, 'commandBuffer').cmds = [];
  a.ret = VK.SUCCESS;
};
const MAX_RECORDED = 1 << 18; // commands in a command buffer

// Runs a decoded command: its handler, or (vkCmd*) records it; a command without a handler
// answers success with nothing filled in (zeros).
function dispatch(ctx, cmd, d) {
  const h = H[cmd.name];
  if (h) return h(ctx, cmd.args, d);
  if (cmd.name.startsWith('vkCmd')) {
    const cb = ctx.get(cmd.args.commandBuffer, 'commandBuffer');
    check(cb.cmds.length < MAX_RECORDED, 'too many commands in a command buffer');
    cb.cmds.push(record(ctx, cmd));
    return undefined;
  }
  if (cmd.schema.r?.[0]?.[1] === 'ret') cmd.args.ret = VK.SUCCESS;
  return undefined;
}

// A recorded command: its name and arguments, the objects it names looked up now (the guest may
// destroy them later only after the command buffer is done with them).
function record(ctx, cmd) {
  const a = cmd.args;
  const c = { name: cmd.name, a };
  switch (cmd.name) {
    case 'vkCmdBindPipeline':
      c.pipeline = ctx.get(a.pipeline, 'pipeline');
      break;
    case 'vkCmdBindDescriptorSets':
      c.sets = (a.pDescriptorSets ?? []).map((id) => ctx.maybe(id, 'descriptorSet'));
      c.layout = ctx.get(a.layout, 'pipelineLayout');
      break;
    case 'vkCmdBindVertexBuffers':
      c.buffers = (a.pBuffers ?? []).map((id) => ctx.maybe(id, 'buffer'));
      break;
    case 'vkCmdBindIndexBuffer':
    case 'vkCmdFillBuffer':
    case 'vkCmdUpdateBuffer':
      c.buffer = ctx.get(a.buffer ?? a.dstBuffer, 'buffer');
      break;
    case 'vkCmdDrawIndirect':
    case 'vkCmdDrawIndexedIndirect':
      c.buffer = ctx.get(a.buffer, 'buffer');
      break;
    case 'vkCmdCopyBuffer':
      c.src = ctx.get(a.srcBuffer, 'buffer');
      c.dst = ctx.get(a.dstBuffer, 'buffer');
      break;
    case 'vkCmdCopyBufferToImage':
      c.src = ctx.get(a.srcBuffer, 'buffer');
      c.dst = ctx.get(a.dstImage, 'image');
      break;
    case 'vkCmdCopyImageToBuffer':
      c.src = ctx.get(a.srcImage, 'image');
      c.dst = ctx.get(a.dstBuffer, 'buffer');
      break;
    case 'vkCmdCopyImage':
    case 'vkCmdBlitImage':
    case 'vkCmdResolveImage':
      c.src = ctx.get(a.srcImage, 'image');
      c.dst = ctx.get(a.dstImage, 'image');
      break;
    case 'vkCmdClearColorImage':
    case 'vkCmdClearDepthStencilImage':
      c.image = ctx.get(a.image, 'image');
      break;
    case 'vkCmdBeginRenderPass':
    case 'vkCmdBeginRenderPass2':
      c.pass = ctx.get(a.pRenderPassBegin.renderPass, 'renderPass');
      c.framebuffer = ctx.get(a.pRenderPassBegin.framebuffer, 'framebuffer');
      break;
    case 'vkCmdExecuteCommands':
      c.buffers = (a.pCommandBuffers ?? []).map((id) => ctx.get(id, 'commandBuffer'));
      break;
    case 'vkCmdSetEvent':
    case 'vkCmdResetEvent':
      c.event = ctx.get(a.event, 'event');
      break;
    default:
  }
  return c;
}

// The queue: submissions run one after the other (each one's GPU work, then its readbacks, then
// its fence).
class Queue {
  constructor(ctx) {
    this.type = 'queue';
    this.ctx = ctx;
    this.chain = Promise.resolve();
    this.ringIdx = undefined;
  }

  submit(cbs, fence) {
    const ctx = this.ctx;
    // The commands as they are now (a command buffer may be recorded again once this is done, but
    // the guest waits for that).
    const cmds = [];
    const flatten = (list, depth) => {
      for (const c of list) {
        if (c.name === 'vkCmdExecuteCommands' && depth === 0) for (const b of c.buffers) flatten(b.cmds, 1);
        else cmds.push(c);
      }
    };
    for (const cb of cbs) flatten(cb.cmds, 0);
    this.chain = this.chain.then(async () => {
      if (ctx.fatal) return;
      try {
        await new Execution(ctx).run(cmds);
      } catch (e) {
        ctx.venus.error(`a submission failed: ${e.message}`, e);
      }
      if (fence) fence.signaled = true;
    });
  }

  idle() {
    return this.chain;
  }
}

// Vulkan -> WebGPU enums.
const COMPARE = ['never', 'less', 'equal', 'less-equal', 'greater', 'not-equal', 'greater-equal', 'always'];
const STENCIL_OP = ['keep', 'zero', 'replace', 'increment-clamp', 'decrement-clamp', 'invert', 'increment-wrap', 'decrement-wrap'];
const BLEND_FACTOR = ['zero', 'one', 'src', 'one-minus-src', 'dst', 'one-minus-dst', 'src-alpha', 'one-minus-src-alpha', 'dst-alpha',
  'one-minus-dst-alpha', 'constant', 'one-minus-constant', 'constant', 'one-minus-constant', 'src-alpha-saturated'];
const BLEND_OP = ['add', 'subtract', 'reverse-subtract', 'min', 'max'];
const TOPOLOGY = ['point-list', 'line-list', 'line-strip', 'triangle-list', 'triangle-strip'];
const ADDRESS = ['repeat', 'mirror-repeat', 'clamp-to-edge', 'clamp-to-edge', 'clamp-to-edge'];
const VIEW_DIMENSION = ['1d', '2d', '3d', 'cube', '2d-array', '2d-array', 'cube-array'];
const TEXTURE_DIMENSION = ['1d', '2d', '3d'];

function texture(ctx, img) {
  const gpu = ctx.venus.gpu;
  if (img.texture || !gpu) return img.texture;
  const f = img.fmt;
  let usage = GPUTextureUsage.TEXTURE_BINDING;
  if (f.features & (F.color | F.depth) && img.imageType === 1) usage |= GPUTextureUsage.RENDER_ATTACHMENT;
  if (f.features & F.transferSrc) usage |= GPUTextureUsage.COPY_SRC;
  if (f.features & F.transferDst) usage |= GPUTextureUsage.COPY_DST;
  img.texture = gpu.createTexture({
    size: { width: img.width, height: img.height, depthOrArrayLayers: img.imageType === 2 ? img.depth : img.layers },
    format: f.gpu, dimension: TEXTURE_DIMENSION[img.imageType], mipLevelCount: img.mipLevels, usage,
  });
  return img.texture;
}

function textureView(ctx, v) {
  if (v.view) return v.view;
  const t = texture(ctx, v.image);
  if (!t) return null;
  const r = v.info.subresourceRange;
  const img = v.image;
  const aspect = r.aspectMask === 2 && img.fmt.aspects === 6 ? 'depth-only' : r.aspectMask === 4 && img.fmt.aspects === 6 ? 'stencil-only' : 'all';
  v.view = t.createView({
    dimension: img.imageType === 2 ? '3d' : VIEW_DIMENSION[v.info.viewType] ?? '2d',
    baseMipLevel: r.baseMipLevel, mipLevelCount: r.levelCount === 0xffffffff ? img.mipLevels - r.baseMipLevel : r.levelCount,
    baseArrayLayer: r.baseArrayLayer, arrayLayerCount: r.layerCount === 0xffffffff ? img.layers - r.baseArrayLayer : r.layerCount,
    aspect,
  });
  return v.view;
}

function sampler(ctx, s) {
  if (s.sampler) return s.sampler;
  const i = s.info;
  s.sampler = ctx.venus.gpu.createSampler({
    magFilter: i.magFilter ? 'linear' : 'nearest', minFilter: i.minFilter ? 'linear' : 'nearest',
    mipmapFilter: i.mipmapMode ? 'linear' : 'nearest', addressModeU: ADDRESS[i.addressModeU] ?? 'repeat',
    addressModeV: ADDRESS[i.addressModeV] ?? 'repeat', addressModeW: ADDRESS[i.addressModeW] ?? 'repeat',
    lodMinClamp: Math.max(0, i.minLod), lodMaxClamp: Math.max(Math.max(0, i.minLod), Math.min(i.maxLod, 32)),
    compare: i.compareEnable ? COMPARE[i.compareOp] : undefined,
    maxAnisotropy: i.anisotropyEnable && i.magFilter && i.minFilter && i.mipmapMode ? Math.max(1, Math.min(16, Math.floor(i.maxAnisotropy))) : 1,
  });
  return s.sampler;
}

// A memory's GPUBuffer (all of it), and the copy of what's in it (to upload only what changed).
function memoryBuffer(ctx, m) {
  if (m.gpu) return m.gpu;
  const size = align(m.size, 4);
  check(size <= ctx.venus.limits.maxBuffer, 'a memory too large for the GPU');
  m.gpu = ctx.venus.gpu.createBuffer({ size, usage: GPUBufferUsage.VERTEX | GPUBufferUsage.INDEX | GPUBufferUsage.UNIFORM |
    GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST | GPUBufferUsage.INDIRECT });
  m.shadow = new Uint8Array(size);
  return m.gpu;
}

// One submission's commands on the GPU.
class Execution {
  constructor(ctx) {
    this.ctx = ctx;
    this.venus = ctx.venus;
    this.gpu = ctx.venus.gpu;
    this.encoder = null;
    this.pass = null;
    this.uploaded = new Set(); // "memory id:offset:size" uploaded in this submission
    this.dirty = []; // [memory, offset, size]: GPU-written, to read back
    this.scatters = []; // image -> buffer copies: { staging, apply }
    this.state = { pipeline: null, sets: [], dynamic: [], vertex: [], index: null, viewport: null, scissor: null,
      blend: null, stencilRef: 0, push: new Uint8Array(128) };
  }

  enc() {
    this.encoder ??= this.gpu.createCommandEncoder();
    return this.encoder;
  }

  // Everything encoded so far goes to the queue (before a queue write that must come after it).
  flush() {
    this.endPass();
    if (this.encoder) {
      this.gpu.queue.submit([this.encoder.finish()]);
      this.encoder = null;
    }
  }

  // Uploads what changed of [offset, offset + size) of buffer `b`'s memory before the GPU reads it.
  upload(b, offset = 0, size = b.size - offset) {
    const m = b.memory ?? fatal('a buffer without memory');
    const start = b.offset + offset;
    const end = Math.min(m.size, start + Math.min(size, b.size - offset));
    if (end <= start) return;
    const key = `${m.id}:${start}:${end}`;
    if (this.uploaded.has(key)) return;
    this.uploaded.add(key);
    const gpu = memoryBuffer(this.ctx, m);
    const src = m.store.view();
    const shadow = m.shadow;
    // The changed span, in 4-byte steps.
    let lo = start & ~3;
    let hi = Math.min(align(end, 4), m.size);
    while (lo < hi && src[lo] === shadow[lo] && src[lo + 1] === shadow[lo + 1] && src[lo + 2] === shadow[lo + 2] && src[lo + 3] === shadow[lo + 3]) lo += 4;
    while (hi > lo && src[hi - 1] === shadow[hi - 1] && src[hi - 2] === shadow[hi - 2] && src[hi - 3] === shadow[hi - 3] && src[hi - 4] === shadow[hi - 4]) hi -= 4;
    if (hi <= lo) return;
    hi = Math.min(align(hi, 4), m.size);
    const bytes = src.slice(lo, hi);
    shadow.set(bytes, lo);
    // Before what's encoded so far runs, unless in a render pass (prepare() did its uploads).
    if (this.pass) this.venus.stats.lateUploads = (this.venus.stats.lateUploads ?? 0) + 1;
    else this.flush();
    const padded = bytes.length % 4 ? (() => {
      const p = new Uint8Array(align(bytes.length, 4));
      p.set(bytes);
      return p;
    })() : bytes;
    this.gpu.queue.writeBuffer(gpu, lo, padded);
    this.venus.stats.uploads++;
    this.venus.stats.uploadBytes += padded.length;
  }

  wrote(b, offset, size) {
    this.dirty.push([b.memory, b.offset + offset, size]);
    // What the GPU has there is newer than the guest's: no upload until the readback.
    for (const key of [...this.uploaded]) if (key.startsWith(`${b.memory.id}:`)) this.uploaded.delete(key);
  }

  async run(cmds) {
    if (!this.gpu) {
      this.venus.stats.skipped = (this.venus.stats.skipped ?? 0) + 1;
      return;
    }
    for (const [i, c] of cmds.entries()) {
      try {
        // A render pass's uploads come before it (WebGPU writes buffers between passes).
        if (c.name === 'vkCmdBeginRenderPass' || c.name === 'vkCmdBeginRenderPass2') this.prepare(cmds, i);
        this.command(c);
      } catch (e) {
        if (e instanceof Fatal) this.venus.error(`${c.name}: ${e.message}`);
        else this.venus.error(`${c.name}: ${e.message}`, e);
      }
    }
    this.flush();
    await this.readBack();
  }

  // The GPU-written memory into the guest's (and the shadows), and the image copies.
  async readBack() {
    const copies = [];
    if (this.dirty.length) {
      const enc = this.gpu.createCommandEncoder();
      for (const [m, offset, size] of this.dirty) {
        const lo = offset & ~3;
        const hi = Math.min(align(offset + size, 4), align(m.size, 4));
        if (hi <= lo) continue;
        const staging = this.gpu.createBuffer({ size: hi - lo, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
        enc.copyBufferToBuffer(m.gpu, lo, staging, 0, hi - lo);
        copies.push({ m, lo, hi, staging });
      }
      this.gpu.queue.submit([enc.finish()]);
    }
    await this.gpu.queue.onSubmittedWorkDone();
    await Promise.all([...copies.map((c) => c.staging.mapAsync(GPUMapMode.READ)), ...this.scatters.map((s) => s.staging.mapAsync(GPUMapMode.READ))]);
    for (const c of copies) {
      const bytes = new Uint8Array(c.staging.getMappedRange());
      const end = Math.min(c.hi, c.m.size);
      c.m.store.view().set(bytes.subarray(0, end - c.lo), c.lo);
      c.m.shadow.set(bytes.subarray(0, end - c.lo), c.lo);
      c.staging.destroy();
      this.venus.stats.readbacks++;
      this.venus.stats.readbackBytes += end - c.lo;
    }
    for (const s of this.scatters) {
      s.apply(new Uint8Array(s.staging.getMappedRange()));
      s.staging.destroy();
      this.venus.stats.readbacks++;
    }
  }

  endPass() {
    if (this.pass) {
      this.pass.end();
      this.pass = null;
    }
  }

  command(c) {
    const a = c.a;
    const s = this.state;
    switch (c.name) {
      case 'vkCmdBindPipeline':
        if (a.pipelineBindPoint === 0) s.pipeline = c.pipeline;
        return;
      case 'vkCmdBindDescriptorSets': {
        if (a.pipelineBindPoint !== 0) return;
        let dyn = 0;
        c.sets.forEach((set, i) => {
          const n = a.firstSet + i;
          check(n < 4, 'a descriptor set past 3');
          s.sets[n] = set;
          // The dynamic offsets of this set's dynamic buffers, in binding order.
          const offsets = [];
          if (set) {
            for (const [, b] of [...set.bindings].sort((x, y) => x[0] - y[0])) {
              if (b.type === D.uniformDynamic || b.type === D.storageDynamic) {
                for (let k = 0; k < b.items.length; k++) offsets.push(a.pDynamicOffsets?.[dyn++] ?? 0);
              }
            }
          }
          s.dynamic[n] = offsets;
        });
        return;
      }
      case 'vkCmdBindVertexBuffers':
        c.buffers.forEach((b, i) => {
          s.vertex[a.firstBinding + i] = b && { buffer: b, offset: a.pOffsets[i] };
        });
        return;
      case 'vkCmdBindIndexBuffer':
        s.index = { buffer: c.buffer, offset: a.offset, format: a.indexType === 1 ? 'uint32' : 'uint16' };
        return;
      case 'vkCmdSetViewport':
        if (a.firstViewport === 0 && a.pViewports?.length) s.viewport = a.pViewports[0];
        this.pass && this.applyViewport();
        return;
      case 'vkCmdSetScissor':
        if (a.firstScissor === 0 && a.pScissors?.length) s.scissor = a.pScissors[0];
        this.pass && this.applyScissor();
        return;
      case 'vkCmdSetBlendConstants':
        s.blend = a.blendConstants;
        this.pass?.setBlendConstant({ r: s.blend[0], g: s.blend[1], b: s.blend[2], a: s.blend[3] });
        return;
      case 'vkCmdSetStencilReference':
        s.stencilRef = a.reference;
        this.pass?.setStencilReference(a.reference);
        return;
      case 'vkCmdPushConstants':
        check(a.offset + a.size <= 128, 'push constants past 128 bytes');
        s.push.set(a.pValues, a.offset);
        return;
      case 'vkCmdBeginRenderPass':
      case 'vkCmdBeginRenderPass2':
        this.beginPass(c, 0);
        return;
      case 'vkCmdNextSubpass':
      case 'vkCmdNextSubpass2':
        if (s.render) this.beginPass(s.render.cmd, s.render.subpass + 1);
        return;
      case 'vkCmdEndRenderPass':
      case 'vkCmdEndRenderPass2':
        this.endPass();
        s.render = null;
        return;
      case 'vkCmdDraw':
        this.draw(c, () => this.pass.draw(a.vertexCount, a.instanceCount, a.firstVertex, a.firstInstance));
        return;
      case 'vkCmdDrawIndexed':
        this.draw(c, () => this.pass.drawIndexed(a.indexCount, a.instanceCount, a.firstIndex, a.vertexOffset, a.firstInstance), true);
        return;
      case 'vkCmdDrawIndirect':
      case 'vkCmdDrawIndexedIndirect': {
        const indexed = c.name === 'vkCmdDrawIndexedIndirect';
        this.upload(c.buffer, a.offset, a.drawCount * Math.max(a.stride, indexed ? 20 : 16));
        const gpu = memoryBuffer(this.ctx, c.buffer.memory);
        for (let i = 0; i < a.drawCount; i++) {
          const at = c.buffer.offset + a.offset + i * a.stride;
          this.draw(c, () => (indexed ? this.pass.drawIndexedIndirect(gpu, at) : this.pass.drawIndirect(gpu, at)), indexed);
        }
        return;
      }
      case 'vkCmdCopyBuffer':
        this.endPass();
        for (const r of a.pRegions) {
          check(r.srcOffset + r.size <= c.src.size && r.dstOffset + r.size <= c.dst.size, 'a copy outside its buffers');
          this.upload(c.src, r.srcOffset, r.size);
          const from = c.src.offset + r.srcOffset;
          const to = c.dst.offset + r.dstOffset;
          if (from % 4 || to % 4 || r.size % 4) {
            // WebGPU copies 4 bytes at a time: through the guest's memory.
            this.flush();
            const bytes = c.src.memory.store.view().slice(from, from + r.size);
            c.dst.memory.store.view().set(bytes, to);
            continue;
          }
          this.enc().copyBufferToBuffer(memoryBuffer(this.ctx, c.src.memory), from, memoryBuffer(this.ctx, c.dst.memory), to, r.size);
          this.wrote(c.dst, r.dstOffset, r.size);
        }
        return;
      case 'vkCmdFillBuffer': {
        const size = a.size >= 2 ** 64 - 1 || a.size === 2 ** 64 ? (c.buffer.size - a.dstOffset) & ~3 : a.size;
        check(a.dstOffset + size <= c.buffer.size && a.dstOffset % 4 === 0, 'a fill outside its buffer');
        const words = new Uint32Array(size / 4).fill(a.data);
        this.flush();
        this.gpu.queue.writeBuffer(memoryBuffer(this.ctx, c.buffer.memory), c.buffer.offset + a.dstOffset, words);
        this.wrote(c.buffer, a.dstOffset, size);
        return;
      }
      case 'vkCmdUpdateBuffer': {
        check(a.dstOffset + a.dataSize <= c.buffer.size && a.dataSize % 4 === 0 && a.dstOffset % 4 === 0, 'an update outside its buffer');
        this.flush();
        this.gpu.queue.writeBuffer(memoryBuffer(this.ctx, c.buffer.memory), c.buffer.offset + a.dstOffset, a.pData);
        this.wrote(c.buffer, a.dstOffset, a.dataSize);
        return;
      }
      case 'vkCmdCopyBufferToImage':
        this.endPass();
        for (const r of a.pRegions) this.bufferToImage(c.src, c.dst, r);
        return;
      case 'vkCmdCopyImageToBuffer':
        this.endPass();
        for (const r of a.pRegions) this.imageToBuffer(c.src, c.dst, r);
        return;
      case 'vkCmdCopyImage':
        this.endPass();
        for (const r of a.pRegions) {
          const layers = c.src.imageType === 2 ? r.extent.depth : r.srcSubresource.layerCount;
          this.enc().copyTextureToTexture(
            { texture: texture(this.ctx, c.src), mipLevel: r.srcSubresource.mipLevel,
              origin: { x: r.srcOffset.x, y: r.srcOffset.y, z: c.src.imageType === 2 ? r.srcOffset.z : r.srcSubresource.baseArrayLayer } },
            { texture: texture(this.ctx, c.dst), mipLevel: r.dstSubresource.mipLevel,
              origin: { x: r.dstOffset.x, y: r.dstOffset.y, z: c.dst.imageType === 2 ? r.dstOffset.z : r.dstSubresource.baseArrayLayer } },
            { width: r.extent.width, height: r.extent.height, depthOrArrayLayers: layers });
        }
        return;
      case 'vkCmdClearColorImage':
      case 'vkCmdClearDepthStencilImage':
        this.endPass();
        this.clearImage(c);
        return;
      case 'vkCmdSetEvent':
        c.event.set = true;
        return;
      case 'vkCmdResetEvent':
        c.event.set = false;
        return;
      case 'vkCmdPipelineBarrier':
      case 'vkCmdWaitEvents':
      case 'vkCmdSetLineWidth':
      case 'vkCmdSetDepthBias':
      case 'vkCmdSetDepthBounds':
      case 'vkCmdSetStencilCompareMask':
      case 'vkCmdSetStencilWriteMask':
      case 'vkCmdBeginQuery':
      case 'vkCmdEndQuery':
      case 'vkCmdResetQueryPool':
      case 'vkCmdWriteTimestamp':
      case 'vkCmdCopyQueryPoolResults':
      case 'vkCmdSetDeviceMask':
        // Ordering is WebGPU's (everything in order); the rest isn't supported.
        return;
      default:
        fatal(`${c.name} isn't supported`);
    }
  }

  bufferToImage(buf, img, r) {
    const f = img.fmt;
    const w = r.imageExtent.width;
    const h = r.imageExtent.height;
    const layers = img.imageType === 2 ? r.imageExtent.depth : r.imageSubresource.layerCount;
    const rowLength = r.bufferRowLength || w;
    const imageHeight = r.bufferImageHeight || h;
    const bytesPerRow = rowLength * f.bytes;
    const total = bytesPerRow * imageHeight * (layers - 1) + bytesPerRow * (h - 1) + w * f.bytes;
    check(r.bufferOffset + total <= buf.size, 'a copy outside its buffer');
    // From the guest's memory (writeTexture takes any row pitch), after what came before.
    const m = buf.memory ?? fatal('a buffer without memory');
    this.flush();
    const start = buf.offset + r.bufferOffset;
    const data = m.store.view().subarray(start, start + total);
    this.gpu.queue.writeTexture(
      { texture: texture(this.ctx, img), mipLevel: r.imageSubresource.mipLevel, aspect: f.aspects ? (r.imageSubresource.aspectMask === 4 ? 'stencil-only' : 'depth-only') : 'all',
        origin: { x: r.imageOffset.x, y: r.imageOffset.y, z: img.imageType === 2 ? r.imageOffset.z : r.imageSubresource.baseArrayLayer } },
      data, { offset: 0, bytesPerRow, rowsPerImage: imageHeight }, { width: w, height: h, depthOrArrayLayers: layers });
    this.venus.stats.uploads++;
    this.venus.stats.uploadBytes += total;
  }

  imageToBuffer(img, buf, r) {
    const f = img.fmt;
    const w = r.imageExtent.width;
    const h = r.imageExtent.height;
    const layers = img.imageType === 2 ? r.imageExtent.depth : r.imageSubresource.layerCount;
    const rowLength = r.bufferRowLength || w;
    const imageHeight = r.bufferImageHeight || h;
    const pitch = rowLength * f.bytes;
    const total = pitch * imageHeight * (layers - 1) + pitch * (h - 1) + w * f.bytes;
    check(r.bufferOffset + total <= buf.size, 'a copy outside its buffer');
    const m = buf.memory ?? fatal('a buffer without memory');
    // Through a staging buffer with WebGPU's row pitch (256), into the guest's memory after the GPU
    // is done (the memory's GPUBuffer isn't written: its next upload takes it from the guest's).
    const rowBytes = w * f.bytes;
    const stagingPitch = align(rowBytes, 256);
    const staging = this.gpu.createBuffer({ size: stagingPitch * h * layers, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    this.enc().copyTextureToBuffer(
      { texture: texture(this.ctx, img), mipLevel: r.imageSubresource.mipLevel, aspect: f.aspects ? 'depth-only' : 'all',
        origin: { x: r.imageOffset.x, y: r.imageOffset.y, z: img.imageType === 2 ? r.imageOffset.z : r.imageSubresource.baseArrayLayer } },
      { buffer: staging, bytesPerRow: stagingPitch, rowsPerImage: h }, { width: w, height: h, depthOrArrayLayers: layers });
    const start = buf.offset + r.bufferOffset;
    this.scatters.push({ staging, apply: (bytes) => {
      const dst = m.store.view();
      for (let l = 0; l < layers; l++) {
        for (let y = 0; y < h; y++) {
          const from = (l * h + y) * stagingPitch;
          dst.set(bytes.subarray(from, from + rowBytes), start + l * pitch * imageHeight + y * pitch);
        }
      }
      this.venus.stats.readbackBytes += rowBytes * h * layers;
    } });
  }

  clearImage(c) {
    const img = c.image;
    const t = texture(this.ctx, img);
    if (!t || !(t.usage & GPUTextureUsage.RENDER_ATTACHMENT)) return;
    for (const r of c.a.pRanges) {
      const levels = r.levelCount === 0xffffffff ? img.mipLevels - r.baseMipLevel : r.levelCount;
      const layers = r.layerCount === 0xffffffff ? img.layers - r.baseArrayLayer : r.layerCount;
      for (let l = r.baseMipLevel; l < r.baseMipLevel + levels; l++) {
        for (let z = r.baseArrayLayer; z < r.baseArrayLayer + layers; z++) {
          const view = t.createView({ dimension: '2d', baseMipLevel: l, mipLevelCount: 1, baseArrayLayer: z, arrayLayerCount: 1 });
          const desc = img.fmt.aspects
            ? { colorAttachments: [], depthStencilAttachment: { view,
              ...(img.fmt.aspects & 2 ? { depthLoadOp: 'clear', depthStoreOp: 'store', depthClearValue: Math.min(1, Math.max(0, c.a.pDepthStencil?.depth ?? 0)) } : {}),
              ...(img.fmt.aspects & 4 ? { stencilLoadOp: 'clear', stencilStoreOp: 'store', stencilClearValue: c.a.pDepthStencil?.stencil ?? 0 } : {}) } }
            : { colorAttachments: [{ view, loadOp: 'clear', storeOp: 'store', clearValue: clearColor(c.a.pColor, img.format) }] };
          this.enc().beginRenderPass(desc).end();
        }
      }
    }
  }

  // Uploads what the draws of the render pass starting at cmds[at] read, as they will read it.
  prepare(cmds, at) {
    const saved = this.state;
    const s = { ...saved, sets: [...saved.sets], dynamic: [...saved.dynamic], vertex: [...saved.vertex], push: saved.push.slice() };
    this.state = s;
    try {
      s.render = renderInfo(cmds[at], 0);
      for (let k = at + 1; k < cmds.length && s.render; k++) {
        const c = cmds[k];
        const a = c.a;
        switch (c.name) {
          case 'vkCmdEndRenderPass': case 'vkCmdEndRenderPass2':
            return;
          case 'vkCmdNextSubpass': case 'vkCmdNextSubpass2':
            s.render = renderInfo(s.render.cmd, s.render.subpass + 1);
            break;
          case 'vkCmdDraw': case 'vkCmdDrawIndexed': case 'vkCmdDrawIndirect': case 'vkCmdDrawIndexedIndirect': {
            const indexed = c.name === 'vkCmdDrawIndexed' || c.name === 'vkCmdDrawIndexedIndirect';
            if (c.name.endsWith('Indirect')) this.upload(c.buffer, a.offset, a.drawCount * Math.max(a.stride, indexed ? 20 : 16));
            this.uploads(indexed);
            break;
          }
          case 'vkCmdBindPipeline': case 'vkCmdBindDescriptorSets': case 'vkCmdBindVertexBuffers': case 'vkCmdBindIndexBuffer':
          case 'vkCmdPushConstants':
            this.command(c);
            break;
          default:
        }
      }
    } catch (e) {
      // The draw itself says what's wrong.
    } finally {
      this.state = saved;
    }
  }

  // The uploads of a draw with the current state.
  uploads(indexed) {
    const s = this.state;
    if (!s.pipeline || !s.render) return;
    const p = renderPipeline(this.ctx, s.pipeline, s.render);
    if (!p) return;
    for (const [, entries] of p.groups) for (const e of entries) if (!e.push && e.kind === 'buffer') this.resource(e, s);
    for (const vb of p.vertexBuffers) {
      const v = s.vertex[vb.binding];
      if (v) this.upload(v.buffer, v.offset);
    }
    if (indexed && s.index) this.upload(s.index.buffer, s.index.offset);
  }

  beginPass(cmd, subpass) {
    this.endPass();
    const pass = cmd.pass;
    const fb = cmd.framebuffer;
    const sp = pass.subpasses[subpass];
    if (!sp) return;
    const begin = cmd.a.pRenderPassBegin;
    const clear = begin.pClearValues ?? [];
    const first = (i) => pass.subpasses.findIndex((p) => p.colors.includes(i) || p.depth === i) === subpass;
    const colorAttachments = sp.colors.map((i) => {
      if (i === 0xffffffff) return null;
      const att = pass.attachments[i];
      const view = textureView(this.ctx, fb.views[i] ?? fatal('a framebuffer without its attachment'));
      const load = first(i) ? att.loadOp : 0;
      return { view, loadOp: load === 1 || load === 2 ? 'clear' : 'load', storeOp: 'store', clearValue: clearColor(clear[i]?.color, att.format) };
    });
    let depthStencilAttachment;
    if (sp.depth !== 0xffffffff) {
      const att = pass.attachments[sp.depth];
      const fmt = FORMATS.get(att.format);
      const view = textureView(this.ctx, fb.views[sp.depth]);
      const load = first(sp.depth) ? att.loadOp : 0;
      const sload = first(sp.depth) ? att.stencilLoadOp : 0;
      depthStencilAttachment = { view };
      if (fmt.aspects & 2) Object.assign(depthStencilAttachment, { depthLoadOp: load === 1 || load === 2 ? 'clear' : 'load', depthStoreOp: 'store', depthClearValue: clearDepth(clear[sp.depth]).depth });
      if (fmt.aspects & 4) Object.assign(depthStencilAttachment, { stencilLoadOp: sload === 1 || sload === 2 ? 'clear' : 'load', stencilStoreOp: 'store', stencilClearValue: clearDepth(clear[sp.depth]).stencil });
    }
    this.pass = this.enc().beginRenderPass({ colorAttachments, depthStencilAttachment });
    this.state.render = renderInfo(cmd, subpass);
    this.applyViewport();
    this.applyScissor();
    if (this.state.blend) this.pass.setBlendConstant({ r: this.state.blend[0], g: this.state.blend[1], b: this.state.blend[2], a: this.state.blend[3] });
    this.pass.setStencilReference(this.state.stencilRef);
  }

  applyViewport() {
    const r = this.state.render;
    const v = this.state.viewport;
    if (!r || !v) return;
    // WebGPU's viewport must lie inside the attachments.
    let { x, y, width, height } = v;
    if (height < 0) {
      y += height;
      height = -height;
    }
    const x0 = Math.max(0, x);
    const y0 = Math.max(0, y);
    const x1 = Math.min(r.width, x + width);
    const y1 = Math.min(r.height, y + height);
    if (x1 <= x0 || y1 <= y0) return;
    this.pass.setViewport(x0, y0, x1 - x0, y1 - y0, Math.max(0, Math.min(1, v.minDepth)), Math.max(0, Math.min(1, v.maxDepth)));
  }

  applyScissor() {
    const r = this.state.render;
    const sc = this.state.scissor ?? r?.area;
    if (!r || !sc) return;
    const x0 = Math.max(0, Math.min(r.width, sc.offset.x));
    const y0 = Math.max(0, Math.min(r.height, sc.offset.y));
    const x1 = Math.max(x0, Math.min(r.width, sc.offset.x + sc.extent.width));
    const y1 = Math.max(y0, Math.min(r.height, sc.offset.y + sc.extent.height));
    this.pass.setScissorRect(x0, y0, x1 - x0, y1 - y0);
  }

  // A draw: the pipeline for this render pass, its bind groups, vertex and index buffers.
  draw(c, call, indexed = false) {
    const s = this.state;
    if (!this.pass || !s.pipeline) return;
    const p = renderPipeline(this.ctx, s.pipeline, s.render);
    if (!p) return;
    this.pass.setPipeline(p.gpu);
    // Bind groups: what the shaders use of each set (an empty one for a set they skip).
    const used = new Set(p.groups.map(([g]) => g));
    for (let g = 0; g < Math.max(0, ...used); g++) {
      if (!used.has(g)) this.pass.setBindGroup(g, this.gpu.createBindGroup({ layout: p.gpu.getBindGroupLayout(g), entries: [] }));
    }
    for (const [group, entries] of p.groups) {
      const list = [];
      for (const e of entries) {
        const r = this.resource(e, s, p);
        if (!r) return;
        list.push({ binding: e.binding, resource: r });
      }
      this.pass.setBindGroup(group, this.gpu.createBindGroup({ layout: p.gpu.getBindGroupLayout(group), entries: list }));
    }
    for (const vb of p.vertexBuffers) {
      const v = s.vertex[vb.binding] ?? fatal(`no vertex buffer ${vb.binding}`);
      this.upload(v.buffer, v.offset);
      this.pass.setVertexBuffer(vb.slot, memoryBuffer(this.ctx, v.buffer.memory), v.buffer.offset + v.offset, v.buffer.size - v.offset);
    }
    if (indexed) {
      const ix = s.index ?? fatal('no index buffer');
      this.upload(ix.buffer, ix.offset);
      this.pass.setIndexBuffer(memoryBuffer(this.ctx, ix.buffer.memory), ix.format, ix.buffer.offset + ix.offset, ix.buffer.size - ix.offset);
    }
    call();
    this.venus.stats.draws++;
  }

  // The GPUBindingResource of a binding the shaders use (spirv.js: kind 'buffer', 'texture' or
  // 'sampler'; group, Vulkan binding; push constants are a buffer of their own).
  resource(e, s) {
    if (e.push) {
      const buf = this.gpu.createBuffer({ size: 128, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
      this.gpu.queue.writeBuffer(buf, 0, s.push);
      return { buffer: buf };
    }
    const set = s.sets[e.group] ?? fatal(`descriptor set ${e.group} isn't bound`);
    const b = set.bindings.get(e.vkBinding) ?? fatal(`no binding ${e.vkBinding} in set ${e.group}`);
    const item = b.items[0];
    if (e.kind === 'sampler') return sampler(this.ctx, item.sampler ?? fatal('no sampler'));
    if (e.kind === 'texture') return textureView(this.ctx, item.view ?? fatal('no image view'));
    const buf = item.buffer ?? fatal('no buffer');
    let offset = item.offset;
    if (b.type === D.uniformDynamic || b.type === D.storageDynamic) {
      // The set's dynamic offsets come in binding order.
      let k = 0;
      for (const [n, bb] of [...set.bindings].sort((x, y) => x[0] - y[0])) {
        if (n === e.vkBinding) break;
        if (bb.type === D.uniformDynamic || bb.type === D.storageDynamic) k += bb.items.length;
      }
      offset += s.dynamic[e.group]?.[k] ?? 0;
    }
    let size = item.range >= 2 ** 64 - 1 || item.range === 2 ** 64 ? buf.size - offset : item.range;
    size = Math.min(size, buf.size - offset);
    check(size > 0, 'an empty buffer binding');
    this.upload(buf, offset, size);
    return { buffer: memoryBuffer(this.ctx, buf.memory), offset: buf.offset + offset, size: align(size, 4) };
  }
}

// What a draw in subpass `subpass` of render pass begin `cmd` renders to.
function renderInfo(cmd, subpass) {
  const pass = cmd.pass;
  const fb = cmd.framebuffer;
  const sp = pass.subpasses[subpass];
  if (!sp) return null;
  const format = (i) => FORMATS.get(pass.attachments[i]?.format ?? -1)?.gpu ?? fatal('an attachment of a format WebGPU lacks');
  return { cmd, subpass, width: fb.width, height: fb.height, area: cmd.a.pRenderPassBegin.renderArea,
    formats: sp.colors.map((i) => (i === 0xffffffff ? null : format(i))),
    depthFormat: sp.depth === 0xffffffff ? undefined : format(sp.depth) };
}

// A VkClearColorValue's 32-bit words: Mesa sends any of them as uint32 (the union's bits), so
// what they mean is the attachment's format's.
function clearWords(c) {
  const w = new Uint32Array(4);
  const v = c?.v ?? [];
  for (let i = 0; i < 4; i++) {
    const x = v[i] ?? 0;
    if (c.kind === 0) w[i] = new Uint32Array(Float32Array.of(x).buffer)[0];
    else w[i] = x >>> 0;
  }
  return w;
}

function clearColor(c, vkFormat) {
  const w = clearWords(c);
  const gpu = FORMATS.get(vkFormat)?.gpu ?? '';
  const v = gpu.endsWith('uint') ? [...w] : gpu.endsWith('sint') ? [...new Int32Array(w.buffer)] : [...new Float32Array(w.buffer)];
  return { r: v[0], g: v[1], b: v[2], a: v[3] };
}

// A VkClearValue for a depth/stencil attachment: Mesa sends it as a color too (tag 0).
function clearDepth(c) {
  if (!c) return { depth: 1, stencil: 0 };
  if (c.depth !== undefined) return { depth: Math.min(1, Math.max(0, c.depth)), stencil: c.stencil >>> 0 };
  const w = clearWords(c.color);
  const depth = new Float32Array(w.buffer)[0];
  return { depth: Number.isFinite(depth) ? Math.min(1, Math.max(0, depth)) : 1, stencil: w[1] & 0xff };
}

// The WebGPU render pipeline of a Vulkan pipeline for a render pass's formats (made once per
// combination): its shaders translated from SPIR-V, its bind groups (which bindings the shaders
// use) and vertex buffers.
function renderPipeline(ctx, pipe, render) {
  const key = `${render.formats.join(',')}|${render.depthFormat ?? ''}`;
  let v = pipe.variants.get(key);
  if (v !== undefined) return v;
  v = null;
  try {
    v = makePipeline(ctx, pipe, render);
    ctx.venus.stats.pipelines++;
  } catch (e) {
    ctx.venus.error(`a pipeline didn't translate: ${e.message}`, e);
    ctx.venus.stats.shaderErrors++;
  }
  pipe.variants.set(key, v);
  return v;
}

function makePipeline(ctx, pipe, render) {
  const info = pipe.info;
  const gpu = ctx.venus.gpu;
  const stages = {};
  for (const [k, st] of (info.pStages ?? []).entries()) {
    const mod = pipe.modules[k];
    const stage = st.stage === 1 ? 'vertex' : st.stage === 16 ? 'fragment' : fatal(`shader stage ${st.stage} isn't supported`);
    const spec = specialization(st.pSpecializationInfo);
    const key = `${stage}:${st.pName}:${[...spec].join(',')}`;
    let t = mod.translated.get(key);
    if (!t) {
      t = translate(mod.code, { stage, entry: st.pName ?? 'main', spec });
      mod.translated.set(key, t);
      ctx.venus.stats.shaders++;
    }
    stages[stage] = t;
  }
  check(stages.vertex, 'a pipeline without a vertex shader');
  // Vertex input.
  const vi = info.pVertexInputState ?? {};
  const bindings = new Map((vi.pVertexBindingDescriptions ?? []).map((b) => [b.binding, b]));
  const byBinding = new Map();
  for (const at of vi.pVertexAttributeDescriptions ?? []) {
    if (!stages.vertex.inputs.has(at.location)) continue;
    const f = FORMATS.get(at.format);
    check(f?.vertex, `vertex format ${at.format} isn't supported`);
    if (!byBinding.has(at.binding)) byBinding.set(at.binding, []);
    byBinding.get(at.binding).push({ shaderLocation: at.location, offset: at.offset, format: f.vertex });
  }
  const vertexBuffers = [];
  const buffers = [];
  for (const [binding, attributes] of byBinding) {
    const b = bindings.get(binding) ?? fatal(`no vertex binding ${binding}`);
    vertexBuffers.push({ binding, slot: buffers.length });
    buffers.push({ arrayStride: align(b.stride, 4), stepMode: b.inputRate ? 'instance' : 'vertex', attributes });
  }
  const ia = info.pInputAssemblyState ?? { topology: 3 };
  const topology = TOPOLOGY[ia.topology] ?? fatal(`topology ${ia.topology} isn't supported`);
  const rs = info.pRasterizationState ?? {};
  const ds = info.pDepthStencilState;
  const cb = info.pColorBlendState;
  const targets = render.formats.map((format, i) => {
    if (!format) return null;
    const att = cb?.pAttachments?.[i] ?? { colorWriteMask: 0xf };
    const blend = att.blendEnable ? {
      color: { srcFactor: BLEND_FACTOR[att.srcColorBlendFactor], dstFactor: BLEND_FACTOR[att.dstColorBlendFactor], operation: BLEND_OP[att.colorBlendOp] },
      alpha: { srcFactor: BLEND_FACTOR[att.srcAlphaBlendFactor], dstFactor: BLEND_FACTOR[att.dstAlphaBlendFactor], operation: BLEND_OP[att.alphaBlendOp] },
    } : undefined;
    return { format, blend, writeMask: att.colorWriteMask & 0xf };
  });
  const stencil = (s) => ({ compare: COMPARE[s.compareOp], failOp: STENCIL_OP[s.failOp], depthFailOp: STENCIL_OP[s.depthFailOp], passOp: STENCIL_OP[s.passOp] });
  const depthFmt = render.depthFormat;
  const depthStencil = depthFmt ? {
    format: depthFmt,
    depthWriteEnabled: !!(ds?.depthTestEnable && ds?.depthWriteEnable),
    depthCompare: ds?.depthTestEnable ? COMPARE[ds.depthCompareOp] : 'always',
    ...(ds?.stencilTestEnable && depthFmt.includes('stencil') ? { stencilFront: stencil(ds.front), stencilBack: stencil(ds.back),
      stencilReadMask: ds.front.compareMask, stencilWriteMask: ds.front.writeMask } : {}),
    ...(rs.depthBiasEnable ? { depthBias: Math.round(rs.depthBiasConstantFactor), depthBiasSlopeScale: rs.depthBiasSlopeFactor, depthBiasClamp: rs.depthBiasClamp } : {}),
  } : undefined;
  const cull = ['none', 'front', 'back'][rs.cullMode & 3] ?? 'none';
  const vsModule = gpu.createShaderModule({ code: stages.vertex.wgsl });
  const fsModule = stages.fragment && gpu.createShaderModule({ code: stages.fragment.wgsl });
  const strip = topology.endsWith('strip');
  const gpuPipeline = gpu.createRenderPipeline({
    layout: 'auto',
    vertex: { module: vsModule, entryPoint: stages.vertex.entry, buffers },
    fragment: fsModule && !rs.rasterizerDiscardEnable ? { module: fsModule, entryPoint: stages.fragment.entry, targets: targets.map((t) => t ?? null) } : undefined,
    // The vertex shader flips y (spirv.js): what was counter-clockwise is clockwise.
    primitive: { topology, cullMode: cull, frontFace: rs.frontFace ? 'cw' : 'ccw', stripIndexFormat: strip && ia.primitiveRestartEnable ? 'uint32' : undefined },
    depthStencil,
  });
  // The bindings the shaders use, by group.
  const groups = new Map();
  for (const t of [stages.vertex, stages.fragment]) {
    if (!t) continue;
    for (const b of t.bindings) {
      if (!groups.has(b.group)) groups.set(b.group, new Map());
      groups.get(b.group).set(b.binding, b);
    }
  }
  return { gpu: gpuPipeline, vertexBuffers, groups: [...groups].map(([g, m]) => [g, [...m.values()]]) };
}

// A stage's specialization constants: constant id -> its 4 bytes (as a u32).
function specialization(s) {
  const out = new Map();
  if (!s?.pMapEntries || !s.pData) return out;
  const dv = new DataView(s.pData.buffer, s.pData.byteOffset, s.pData.byteLength);
  for (const e of s.pMapEntries) {
    if (e.offset + 4 <= s.pData.byteLength) out.set(e.constantID, dv.getUint32(e.offset, true));
    else if (e.offset < s.pData.byteLength) out.set(e.constantID, s.pData[e.offset]);
  }
  return out;
}

export { COMMANDS };
