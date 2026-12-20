// gpu=venus's renderer (web/venus.js), its command stream codec (web/venus-codec.js) and shader
// translator (web/spirv.js), without a GPU: the codec's round trips; a venus context with its
// shared memory blob mapped into a window, its first commands on the device's ring, a ring the
// guest writes into and the replies; and guest-made garbage (random and mutated command streams on
// the device's ring and in a ring, random device entries, mutated shaders) that must be refused
// (VenusError, SpirvError, the context made fatal) without another exception, a hang or a write
// outside the window. Part of `zig build test`:
//   node test/node/venus.mjs
import assert from 'node:assert/strict';
import { Decoder, Encoder, VenusError, encodeCommand, COMMANDS } from '../../web/venus-codec.js';
import { C } from '../../web/venus-schema.js';
import { Venus } from '../../web/venus.js';
import { SpirvError, translate } from '../../web/spirv.js';

// vkcube's shaders (Vulkan-Tools' cube.vert and cube.frag, Apache-2.0), as glslang compiled them.
const CUBE_VERT = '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';
const CUBE_FRAG = 'AwIjBwAAAQALAAgAcwAAAAAAAAARAAIAAQAAAAsABgABAAAAR0xTTC5zdGQuNDUwAAAAAA4AAwAAAAAAAQAAAA8ACAAEAAAABAAAAG1haW4AAAAATgAAAGMAAABrAAAAEAADAAQAAAAHAAAAAwADAAIAAACQAQAABAAJAEdMX0FSQl9zZXBhcmF0ZV9zaGFkZXJfb2JqZWN0cwAABAAJAEdMX0FSQl9zaGFkaW5nX2xhbmd1YWdlXzQyMHBhY2sABQAEAAQAAABtYWluAAAAAAUABwAKAAAAbGluZWFyVG9TcmdiKGYxOwAAAAAFAAQACQAAAGxpbmVhcgAABQAHABAAAABsaW5lYXJUb1NyZ2IodmYzOwAAAAUABAAPAAAAbGluZWFyAAAFAAcAFgAAAGxpbmVhclRvU3JnYih2ZjQ7AAAABQAEABUAAABsaW5lYXIAAAUABAAsAAAAcGFyYW0AAAAFAAQAMgAAAHBhcmFtAAAABQAEADcAAABwYXJhbQAAAAUABAA/AAAAcGFyYW0AAAAFAAMATAAAAGRYAAAFAAUATgAAAGZyYWdfcG9zAAAAAAUAAwBRAAAAZFkAAAUABABUAAAAbm9ybWFsAAAFAAQAWQAAAGxpZ2h0AAAABQAFAGMAAAB1RnJhZ0NvbG9yAAAFAAMAaAAAAHRleAAFAAUAawAAAHRleGNvb3JkAAAAAAUABABxAAAAcGFyYW0AAABHAAQATgAAAB4AAAABAAAARwAEAGMAAAAeAAAAAAAAAEcABABoAAAAIQAAAAEAAABHAAQAaAAAACIAAAAAAAAARwAEAGsAAAAeAAAAAAAAABMAAgACAAAAIQADAAMAAAACAAAAFgADAAYAAAAgAAAAIAAEAAcAAAAHAAAABgAAACEABAAIAAAABgAAAAcAAAAXAAQADAAAAAYAAAADAAAAIAAEAA0AAAAHAAAADAAAACEABAAOAAAADAAAAA0AAAAXAAQAEgAAAAYAAAAEAAAAIAAEABMAAAAHAAAAEgAAACEABAAUAAAAEgAAABMAAAArAAQABgAAABkAAAAcLk07FAACABoAAAArAAQABgAAAB8AAABSuE5BKwAEAAYAAAAjAAAAPQqHPysABAAGAAAAJQAAAFVV1T4rAAQABgAAACgAAACuR2E9FQAEAC0AAAAgAAAAAAAAACsABAAtAAAALgAAAAAAAAArAAQALQAAADMAAAABAAAAKwAEAC0AAAA4AAAAAgAAACsABAAtAAAAQwAAAAMAAAAgAAQATQAAAAEAAAAMAAAAOwAEAE0AAABOAAAAAQAAACsABAAGAAAAWgAAAAAAAAArAAQABgAAAFsAAACHFtk+KwAEAAYAAABcAAAAYOUQPysABAAGAAAAXQAAAPT9ND8sAAYADAAAAF4AAABbAAAAXAAAAF0AAAAgAAQAYgAAAAMAAAASAAAAOwAEAGIAAABjAAAAAwAAABkACQBlAAAABgAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAABsAAwBmAAAAZQAAACAABABnAAAAAAAAAGYAAAA7AAQAZwAAAGgAAAAAAAAAIAAEAGoAAAABAAAAEgAAADsABABqAAAAawAAAAEAAAAXAAQAbAAAAAYAAAACAAAANgAFAAIAAAAEAAAAAAAAAAMAAAD4AAIABQAAADsABAANAAAATAAAAAcAAAA7AAQADQAAAFEAAAAHAAAAOwAEAA0AAABUAAAABwAAADsABAAHAAAAWQAAAAcAAAA7AAQAEwAAAHEAAAAHAAAAPQAEAAwAAABPAAAATgAAAM8ABAAMAAAAUAAAAE8AAAA+AAMATAAAAFAAAAA9AAQADAAAAFIAAABOAAAA0AAEAAwAAABTAAAAUgAAAD4AAwBRAAAAUwAAAD0ABAAMAAAAVQAAAEwAAAA9AAQADAAAAFYAAABRAAAADAAHAAwAAABXAAAAAQAAAEQAAABVAAAAVgAAAAwABgAMAAAAWAAAAAEAAABFAAAAVwAAAD4AAwBUAAAAWAAAAD0ABAAMAAAAXwAAAFQAAACUAAUABgAAAGAAAABeAAAAXwAAAAwABwAGAAAAYQAAAAEAAAAoAAAAWgAAAGAAAAA+AAMAWQAAAGEAAAA9AAQABgAAAGQAAABZAAAAPQAEAGYAAABpAAAAaAAAAD0ABAASAAAAbQAAAGsAAABPAAcAbAAAAG4AAABtAAAAbQAAAAAAAAABAAAAVwAFABIAAABvAAAAaQAAAG4AAACOAAUAEgAAAHAAAABvAAAAZAAAAD4AAwBxAAAAcAAAADkABQASAAAAcgAAABYAAABxAAAAPgADAGMAAAByAAAA/QABADgAAQA2AAUABgAAAAoAAAAAAAAACAAAADcAAwAHAAAACQAAAPgAAgALAAAAPQAEAAYAAAAYAAAACQAAALwABQAaAAAAGwAAABgAAAAZAAAA9wADAB0AAAAAAAAA+gAEABsAAAAcAAAAIgAAAPgAAgAcAAAAPQAEAAYAAAAeAAAACQAAAIUABQAGAAAAIAAAAB4AAAAfAAAA/gACACAAAAD4AAIAIgAAAD0ABAAGAAAAJAAAAAkAAAAMAAcABgAAACYAAAABAAAAGgAAACQAAAAlAAAAhQAFAAYAAAAnAAAAIwAAACYAAACDAAUABgAAACkAAAAnAAAAKAAAAP4AAgApAAAA+AACAB0AAAD/AAEAOAABADYABQAMAAAAEAAAAAAAAAAOAAAANwADAA0AAAAPAAAA+AACABEAAAA7AAQABwAAACwAAAAHAAAAOwAEAAcAAAAyAAAABwAAADsABAAHAAAANwAAAAcAAABBAAUABwAAAC8AAAAPAAAALgAAAD0ABAAGAAAAMAAAAC8AAAA+AAMALAAAADAAAAA5AAUABgAAADEAAAAKAAAALAAAAEEABQAHAAAANAAAAA8AAAAzAAAAPQAEAAYAAAA1AAAANAAAAD4AAwAyAAAANQAAADkABQAGAAAANgAAAAoAAAAyAAAAQQAFAAcAAAA5AAAADwAAADgAAAA9AAQABgAAADoAAAA5AAAAPgADADcAAAA6AAAAOQAFAAYAAAA7AAAACgAAADcAAABQAAYADAAAADwAAAAxAAAANgAAADsAAAD+AAIAPAAAADgAAQA2AAUAEgAAABYAAAAAAAAAFAAAADcAAwATAAAAFQAAAPgAAgAXAAAAOwAEAA0AAAA/AAAABwAAAD0ABAASAAAAQAAAABUAAABPAAgADAAAAEEAAABAAAAAQAAAAAAAAAABAAAAAgAAAD4AAwA/AAAAQQAAADkABQAMAAAAQgAAABAAAAA/AAAAQQAFAAcAAABEAAAAFQAAAEMAAAA9AAQABgAAAEUAAABEAAAAUQAFAAYAAABGAAAAQgAAAAAAAABRAAUABgAAAEcAAABCAAAAAQAAAFEABQAGAAAASAAAAEIAAAACAAAAUAAHABIAAABJAAAARgAAAEcAAABIAAAARQAAAP4AAgBJAAAAOAABAA==';

const OP = { ctxCreate: 2, ctxDestroy: 3, resourceUnref: 7, createBlob: 15, mapBlob: 16, unmapBlob: 17, submit: 18 };
const GENERATE_REPLY = 1;
const WINDOW_AT = 4096;
const WINDOW = 1 << 20;

let seed = 0x1234567;
function random() {
  seed ^= seed << 13;
  seed ^= seed >>> 17;
  seed ^= seed << 5;
  return (seed >>> 0) / 2 ** 32;
}
const randomInt = (n) => Math.floor(random() * n);
const randomBytes = (n) => Uint8Array.from({ length: n }, () => randomInt(256));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function concat(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

// A Venus over a memory whose bytes [WINDOW_AT, WINDOW_AT + WINDOW) are the window, the rest a
// guard that must stay as it is.
function setup() {
  const memory = { buffer: new SharedArrayBuffer(WINDOW_AT + WINDOW + 4096) };
  const bytes = new Uint8Array(memory.buffer);
  bytes.fill(0xa5, 0, WINDOW_AT);
  bytes.fill(0xa5, WINDOW_AT + WINDOW);
  const renderer = { taken: 0, take() {
    this.taken++;
    return { any: false };
  }, wakeVcpu() {} };
  const venus = new Venus({ memory, window: WINDOW_AT, windowBytes: WINDOW, renderer, post() {} });
  const entry = (op, words, stream) => {
    const w = new Uint32Array(words.length + (stream ? stream.length / 4 : 0));
    w.set(words);
    if (stream) new Uint8Array(w.buffer).set(stream, words.length * 4);
    return venus.entry(op, w);
  };
  const guard = () => {
    for (let i = 0; i < WINDOW_AT; i++) if (bytes[i] !== 0xa5) return false;
    for (let i = WINDOW_AT + WINDOW; i < bytes.length; i++) if (bytes[i] !== 0xa5) return false;
    return true;
  };
  return { venus, entry, bytes, guard, window: bytes.subarray(WINDOW_AT, WINDOW_AT + WINDOW), renderer };
}

const submit = (entry, ctx, stream, ring = 0) => entry(OP.submit, [ctx, stream.length, ring], stream);

// The shared memory: a ring at 0 (head 0, tail 4, status 8, buffer 64..4160, extra 4160..4224),
// the context's reply stream at 8192, the ring's at 12288.
const SHMEM = { id: 10, size: 65536, buffer: 64, bufferSize: 4096, ctxReply: 8192, ringReply: 12288 };
async function venusContext(t, ctx = 1) {
  t.entry(OP.ctxCreate, [ctx, 4]);
  t.entry(OP.createBlob, [ctx, SHMEM.id, 2, 1, 0, 0, SHMEM.size, 0]);
  t.entry(OP.mapBlob, [SHMEM.id, 0, 0]);
  const stream = concat([
    encodeCommand('vkSetReplyCommandStreamMESA', { pStream: { resourceId: SHMEM.id, offset: SHMEM.ctxReply, size: 4096 } }),
    encodeCommand('vkCreateRingMESA', { ring: 1, pCreateInfo: { flags: 0, resourceId: SHMEM.id, offset: 0, size: 8192,
      idleTimeout: 50e6, headOffset: 0, tailOffset: 4, statusOffset: 8, bufferOffset: SHMEM.buffer, bufferSize: SHMEM.bufferSize,
      extraOffset: 4160, extraSize: 64, next: [{ $: 'VkRingMonitorInfoMESA', maxReportingPeriodMicroseconds: 3000000 }] } }),
  ]);
  await submit(t.entry, ctx, stream);
}

// Writes commands into the ring and waits until the renderer's head gets there (or the ring is fatal).
async function ringWrite(t, state, bytes) {
  const w = new Int32Array(t.bytes.buffer, WINDOW_AT, 16);
  for (let i = 0; i < bytes.length; i++) t.window[SHMEM.buffer + ((state.tail + i) & (SHMEM.bufferSize - 1))] = bytes[i];
  state.tail = (state.tail + bytes.length) >>> 0;
  Atomics.store(w, 1, state.tail | 0);
  const notify = encodeCommand('vkNotifyRingMESA', { ring: 1, seqno: state.tail, flags: 0 });
  // Generous: the machine running the tests may be busy.
  const end = Date.now() + 30_000;
  while (Date.now() < end) {
    if ((Atomics.load(w, 0) >>> 0) === state.tail || Atomics.load(w, 2) & 2) return Atomics.load(w, 2);
    if (Atomics.load(w, 2) & 1) await submit(t.entry, 1, notify);
    await sleep(1);
  }
  throw new Error(`the ring stopped at ${Atomics.load(w, 0) >>> 0}, not ${state.tail}`);
}

function readU32(t, at) {
  return new DataView(t.bytes.buffer, WINDOW_AT).getUint32(at, true);
}

// The renderer's warnings about the guest's garbage are expected here.
console.warn = () => {};

const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test('codec: commands round trip through the encoder and the decoder', () => {
  const cases = [
    ['vkCreateInstance', { pCreateInfo: { flags: 0, pApplicationInfo: { pApplicationName: 'vkcube', applicationVersion: 1, pEngineName: null,
      engineVersion: 0, apiVersion: 4198400 }, enabledLayerCount: 0, ppEnabledLayerNames: null, enabledExtensionCount: 0,
    ppEnabledExtensionNames: null }, pAllocator: null, pInstance: 7 }],
    ['vkCmdSetBlendConstants', { commandBuffer: 3, blendConstants: [0.5, 0.25, 1, 0] }],
    ['vkCmdPushConstants', { commandBuffer: 3, layout: 4, stageFlags: 1, offset: 0, size: 8, pValues: Uint8Array.of(1, 2, 3, 4, 5, 6, 7, 8) }],
    ['vkCmdBeginRenderPass', { commandBuffer: 3, pRenderPassBegin: { renderPass: 5, framebuffer: 6, renderArea: { offset: { x: 0, y: 0 },
      extent: { width: 640, height: 480 } }, clearValueCount: 2, pClearValues: [{ color: { kind: 0, v: [0.2, 0.2, 0.2, 1] } },
      { depth: 1, stencil: 0 }] }, contents: 0 }],
    ['vkWaitRingSeqnoMESA', { ring: 1, seqno: 2 ** 33 + 5 }],
  ];
  for (const [name, args] of cases) {
    const bytes = encodeCommand(name, args, GENERATE_REPLY);
    const d = new Decoder(bytes);
    const cmd = d.command();
    assert.equal(cmd.name, name);
    assert.equal(cmd.flags, GENERATE_REPLY);
    assert.equal(d.left(), 0, name);
    assert.deepEqual(encodeCommand(name, cmd.args, GENERATE_REPLY), bytes, name);
  }
  const c = new Decoder(encodeCommand('vkCmdBeginRenderPass', cases[3][1])).command();
  assert.deepEqual(c.args.pRenderPassBegin.pClearValues[1], { depth: 1, stencil: 0 });
  assert.equal(c.args.pRenderPassBegin.renderArea.extent.width, 640);
  assert.equal(COMMANDS.size, Object.keys(C).length);
});

test('codec: replies are written by the schema and stay inside their room', () => {
  const cmd = new Decoder(encodeCommand('vkEnumeratePhysicalDevices', { instance: 7, pPhysicalDeviceCount: 0, pPhysicalDevices: null })).command();
  cmd.args.ret = 0;
  cmd.args.pPhysicalDeviceCount = 1;
  const room = new Uint8Array(64);
  const e = new Encoder(room, 8, 64);
  e.reply(cmd);
  const dv = new DataView(room.buffer);
  assert.equal(dv.getUint32(8, true), C.vkEnumeratePhysicalDevices.id);
  assert.equal(dv.getInt32(12, true), 0);
  assert.equal(dv.getUint32(16, true), 1); // pPhysicalDeviceCount present
  assert.equal(dv.getUint32(24, true), 1);
  assert.equal(dv.getUint32(32, true), 0); // no pPhysicalDevices
  assert.throws(() => new Encoder(new Uint8Array(16), 0, 16).reply(cmd), VenusError);
});

test('codec: random and mutated streams are refused with VenusError only', () => {
  const valid = [
    encodeCommand('vkCmdDraw', { commandBuffer: 1, vertexCount: 36, instanceCount: 1, firstVertex: 0, firstInstance: 0 }),
    encodeCommand('vkCreateRingMESA', { ring: 1, pCreateInfo: { resourceId: 1, size: 64, bufferSize: 16 } }),
    encodeCommand('vkUpdateDescriptorSets', { device: 1, descriptorWriteCount: 1, pDescriptorWrites: [{ dstSet: 2, dstBinding: 0,
      dstArrayElement: 0, descriptorCount: 1, descriptorType: 6, pImageInfo: null, pBufferInfo: [{ buffer: 3, offset: 0, range: 64 }],
      pTexelBufferView: null }], descriptorCopyCount: 0, pDescriptorCopies: null }),
  ];
  let refused = 0;
  for (let i = 0; i < 20000; i++) {
    let bytes;
    if (i % 2) bytes = randomBytes(4 * randomInt(64));
    else {
      bytes = valid[i % valid.length].slice();
      for (let k = randomInt(4) + 1; k > 0; k--) bytes[randomInt(bytes.length)] = randomInt(256);
      if (i % 3 === 0) bytes = bytes.subarray(0, randomInt(bytes.length) & ~3);
    }
    const d = new Decoder(bytes);
    try {
      while (d.left() > 0) d.command();
    } catch (e) {
      if (!(e instanceof VenusError)) throw e;
      refused++;
    }
  }
  assert.ok(refused > 10000, `${refused} refused`);
});

test('venus: a context, its shared memory mapped, a ring, replies on the context and in the ring', async () => {
  const t = setup();
  try {
    await venusContext(t);
    const ctx = t.venus.contexts.get(1);
    assert.equal(ctx.rings.size, 1);
    assert.ok(!ctx.fatal);
    // A command with a reply on the context's stream.
    await submit(t.entry, 1, encodeCommand('vkCreateInstance', { pCreateInfo: { pApplicationInfo: null }, pAllocator: null, pInstance: 100 }, GENERATE_REPLY));
    assert.equal(readU32(t, SHMEM.ctxReply), C.vkCreateInstance.id);
    assert.equal(readU32(t, SHMEM.ctxReply + 4), 0); // VK_SUCCESS
    assert.equal(readU32(t, SHMEM.ctxReply + 16), 100);
    // Commands in the ring, a reply on the ring's stream.
    const state = { tail: 0 };
    const status = await ringWrite(t, state, concat([
      encodeCommand('vkSetReplyCommandStreamMESA', { pStream: { resourceId: SHMEM.id, offset: SHMEM.ringReply, size: 4096 } }),
      encodeCommand('vkEnumeratePhysicalDevices', { instance: 100, pPhysicalDeviceCount: 1, pPhysicalDevices: [200] }, GENERATE_REPLY),
      encodeCommand('vkGetPhysicalDeviceProperties2', { physicalDevice: 200, pProperties: {} }, GENERATE_REPLY),
    ]));
    assert.equal(status & 2, 0, 'not fatal');
    assert.ok(t.renderer.taken > 0, 'the device\'s entries are taken before the ring\'s');
    const r = SHMEM.ringReply;
    assert.equal(readU32(t, r), C.vkEnumeratePhysicalDevices.id);
    assert.equal(readU32(t, r + 4), 0);
    assert.equal(readU32(t, r + 16), 1); // one device
    assert.equal(readU32(t, r + 28), 200);
    const p = r + 36; // the properties' reply
    assert.equal(readU32(t, p), C.vkGetPhysicalDeviceProperties2.id);
    assert.equal(readU32(t, p + 24), (1 << 22) | (1 << 12)); // Vulkan 1.1
    const name = new TextDecoder().decode(t.window.subarray(p + 52, p + 52 + 14));
    assert.equal(name, 'wasm-vm WebGPU');
    // The device's entry waits for the ring (vkWaitRingSeqnoMESA) until the ring gets there.
    const seek = encodeCommand('vkSeekReplyCommandStreamMESA', { position: 0 });
    let waited = false;
    const wait = submit(t.entry, 1, encodeCommand('vkWaitRingSeqnoMESA', { ring: 1, seqno: state.tail + seek.length }));
    assert.ok(wait instanceof Promise);
    wait.then(() => {
      waited = true;
    });
    await sleep(20);
    assert.ok(!waited);
    await ringWrite(t, state, seek);
    await wait;
    assert.ok(waited);
    assert.ok(t.guard());
  } finally {
    t.venus.close();
  }
});

test('venus: an idle ring runs what the guest wrote into it without a notification (#178)', async () => {
  // Mesa doesn't notify an idle ring again within 1 ms of its last notification (its clock): the
  // ring must still find the commands.
  const t = setup();
  try {
    await venusContext(t);
    const w = new Int32Array(t.bytes.buffer, WINDOW_AT, 16);
    const state = { tail: 0 };
    await ringWrite(t, state, encodeCommand('vkSetReplyCommandStreamMESA', { pStream: { resourceId: SHMEM.id, offset: SHMEM.ringReply, size: 4096 } }));
    for (let i = 0; i < 2; i++) {
      const end = Date.now() + 30_000;
      while (!(Atomics.load(w, 2) & 1) && Date.now() < end) await sleep(1);
      assert.ok(Atomics.load(w, 2) & 1, 'the ring went idle');
      const bytes = encodeCommand('vkCreateInstance', { pCreateInfo: { pApplicationInfo: null }, pAllocator: null, pInstance: 300 + i }, GENERATE_REPLY);
      for (let k = 0; k < bytes.length; k++) t.window[SHMEM.buffer + ((state.tail + k) & (SHMEM.bufferSize - 1))] = bytes[k];
      state.tail = (state.tail + bytes.length) >>> 0;
      Atomics.store(w, 1, state.tail | 0);
      // (A second time after the ring was idle a while: it still looks.)
      if (i === 1) await sleep(200);
      while ((Atomics.load(w, 0) >>> 0) !== state.tail && Date.now() < end) await sleep(1);
      assert.equal(Atomics.load(w, 0) >>> 0, state.tail, 'the ring ran the command');
      assert.equal(readU32(t, SHMEM.ringReply), C.vkCreateInstance.id);
      assert.equal(readU32(t, SHMEM.ringReply + 4), 0);
      assert.equal(t.venus.stats.idleFound, i + 1);
      await ringWrite(t, state, encodeCommand('vkSeekReplyCommandStreamMESA', { position: 0 }));
    }
    assert.equal(t.venus.stats.notifies > 0, true);
    assert.ok(t.guard());
  } finally {
    t.venus.close();
  }
});

test('venus: blobs are copied into the window on map and out on unmap; memory blobs share their memory', async () => {
  const t = setup();
  try {
    await venusContext(t);
    t.entry(OP.createBlob, [1, 11, 2, 1, 0, 0, 8192, 0]);
    t.entry(OP.mapBlob, [11, 65536, 0]);
    t.window.fill(7, 65536, 65536 + 8192);
    t.entry(OP.unmapBlob, [11]);
    t.window.fill(0, 65536, 65536 + 8192);
    t.entry(OP.mapBlob, [11, 131072, 0]);
    assert.equal(t.window[131072 + 100], 7);
    assert.throws(() => t.entry(OP.mapBlob, [11, WINDOW - 4096, 0]));
    t.entry(OP.resourceUnref, [11]);
    // A VkDeviceMemory, then a blob of it (blob_id = its id).
    const state = { tail: 0 };
    await ringWrite(t, state, concat([
      encodeCommand('vkCreateInstance', { pCreateInfo: {}, pAllocator: null, pInstance: 100 }),
      encodeCommand('vkCreateDevice', { physicalDevice: 200, pCreateInfo: { queueCreateInfoCount: 0, pQueueCreateInfos: null }, pAllocator: null, pDevice: 300 }),
      encodeCommand('vkAllocateMemory', { device: 300, pAllocateInfo: { allocationSize: 4096, memoryTypeIndex: 0 }, pAllocator: null, pMemory: 400 }),
    ]));
    t.entry(OP.createBlob, [1, 12, 2, 1, 400, 0, 4096, 0]);
    t.entry(OP.mapBlob, [12, 4096 * 64, 0]);
    t.window[4096 * 64] = 42;
    assert.equal(t.venus.contexts.get(1).objects.get(400).store.view()[0], 42);
    assert.ok(!t.venus.contexts.get(1).fatal);
    assert.ok(t.guard());
  } finally {
    t.venus.close();
  }
});

test('venus: random device entries and random streams are refused without a hang', async () => {
  const t = setup();
  try {
    await venusContext(t);
    for (let i = 0; i < 3000; i++) {
      const op = [OP.createBlob, OP.mapBlob, OP.unmapBlob, OP.resourceUnref, OP.submit, OP.ctxDestroy][randomInt(6)];
      const words = Array.from({ length: 8 }, () => (random() < 0.5 ? randomInt(16) : randomInt(2 ** 32)));
      if (op === OP.submit) {
        words[0] = 2;
        words[1] = 4 * randomInt(32);
        words[2] = randomInt(3);
      }
      if (op === OP.ctxDestroy && words[0] === 1) words[0] = 5;
      // The shared memory stays where the test reads it.
      if (op !== OP.submit && words[0] === SHMEM.id) words[0] = 99;
      if (op === OP.createBlob && words[1] === SHMEM.id) words[1] = 99;
      if (i % 50 === 0) t.entry(OP.ctxCreate, [2, 4]);
      let r;
      try {
        r = t.entry(op, words, op === OP.submit ? randomBytes(words[1]) : undefined);
      } catch (e) {
        assert.ok(e instanceof Error);
        continue;
      }
      if (r instanceof Promise) await Promise.race([r, sleep(200)]);
    }
    // Random streams on context 1's ring: it goes fatal, says so, and nothing outside the window moves.
    const state = { tail: 0 };
    let fatal = false;
    for (let i = 0; i < 50 && !fatal; i++) {
      const status = await ringWrite(t, state, randomBytes(4 * (1 + randomInt(200))));
      fatal = !!(status & 2);
    }
    assert.ok(fatal, 'the ring went fatal');
    assert.ok(t.venus.contexts.get(1).fatal);
    assert.ok(t.guard());
    assert.ok(t.venus.stats.fatal > 0);
  } finally {
    t.venus.close();
  }
});

test('venus: mutated command streams on a context make it fatal or succeed, never throw', async () => {
  const valid = concat([
    encodeCommand('vkCreateInstance', { pCreateInfo: {}, pAllocator: null, pInstance: 100 }, GENERATE_REPLY),
    encodeCommand('vkCreateDevice', { physicalDevice: 200, pCreateInfo: {}, pAllocator: null, pDevice: 300 }, GENERATE_REPLY),
    encodeCommand('vkCreateBuffer', { device: 300, pCreateInfo: { size: 256, usage: 0x10 }, pAllocator: null, pBuffer: 500 }, GENERATE_REPLY),
    encodeCommand('vkAllocateMemory', { device: 300, pAllocateInfo: { allocationSize: 4096 }, pAllocator: null, pMemory: 400 }, GENERATE_REPLY),
    encodeCommand('vkBindBufferMemory', { device: 300, buffer: 500, memory: 400, memoryOffset: 0 }, GENERATE_REPLY),
    encodeCommand('vkAllocateCommandBuffers', { device: 300, pAllocateInfo: { commandPool: 600, commandBufferCount: 1 }, pCommandBuffers: [700] }),
  ]);
  for (let i = 0; i < 300; i++) {
    const t = setup();
    try {
      await venusContext(t);
      await submit(t.entry, 1, encodeCommand('vkSetReplyCommandStreamMESA', { pStream: { resourceId: SHMEM.id, offset: SHMEM.ctxReply, size: 4096 } }));
      const bytes = valid.slice();
      for (let k = randomInt(6) + 1; k > 0; k--) bytes[randomInt(bytes.length)] = randomInt(256);
      await Promise.race([submit(t.entry, 1, bytes), sleep(500)]);
      assert.ok(t.guard());
    } finally {
      t.venus.close();
    }
  }
});

const words = (b64) => {
  const b = Buffer.from(b64, 'base64');
  return new Uint32Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.length));
};

test('spirv: vkcube\'s shaders translate to WGSL', () => {
  const v = translate(words(CUBE_VERT), { stage: 'vertex' });
  assert.deepEqual(v.bindings, [{ group: 0, binding: 0, vkBinding: 0, kind: 'buffer' }]);
  assert.equal(v.inputs.size, 0);
  assert.deepEqual([...v.outputs], [0, 1]);
  assert.match(v.wgsl, /@group\(0\) @binding\(0\) var<uniform> u17: S15;/);
  assert.match(v.wgsl, /o\.position\.y = -o\.position\.y;/);
  assert.match(v.wgsl, /@vertex fn main\(@builtin\(vertex_index\)/);
  const f = translate(words(CUBE_FRAG), { stage: 'fragment' });
  assert.deepEqual(f.bindings.map((b) => [b.group, b.binding, b.vkBinding, b.kind]), [[0, 2, 1, 'texture'], [0, 3, 1, 'sampler']]);
  assert.match(f.wgsl, /textureSample\(u104, u104s, t110\)/);
  assert.match(f.wgsl, /fn f10\(p9: ptr<function, f32>\) -> f32/);
  assert.match(f.wgsl, /pow\(t36, 0\.4166666567325592f\)/);
  assert.throws(() => translate(words(CUBE_FRAG), { stage: 'vertex' }), SpirvError);
  assert.throws(() => translate(words(CUBE_VERT), { stage: 'vertex', entry: 'other' }), SpirvError);
});

test('spirv: mutated and truncated shaders are refused with SpirvError only', () => {
  let refused = 0;
  for (const [b64, stage] of [[CUBE_VERT, 'vertex'], [CUBE_FRAG, 'fragment']]) {
    const good = words(b64);
    for (let i = 0; i < 4000; i++) {
      let w = good.slice();
      for (let k = randomInt(3) + 1; k > 0; k--) {
        const at = 5 + randomInt(w.length - 5);
        w[at] = random() < 0.5 ? randomInt(256) : random() < 0.5 ? (w[at] ^ (1 << randomInt(32))) : randomInt(2 ** 32);
      }
      if (i % 7 === 0) w = w.subarray(0, randomInt(w.length));
      try {
        const r = translate(w, { stage });
        assert.equal(typeof r.wgsl, 'string');
      } catch (e) {
        if (!(e instanceof SpirvError)) throw new Error(`${stage} mutation ${i}: ${e.stack}`);
        refused++;
      }
    }
  }
  assert.ok(refused > 1000, `${refused} refused`);
});

let failed = 0;
for (const [name, fn] of tests) {
  try {
    await fn();
    console.log(`ok - ${name}`);
  } catch (e) {
    failed++;
    console.log(`not ok - ${name}\n${e.stack}`);
  }
}
console.log(failed ? `${failed} of ${tests.length} failed` : `all ${tests.length} passed`);
process.exit(failed ? 1 : 0);
