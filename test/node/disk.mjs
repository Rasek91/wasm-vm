// The disk overlay (web/disk.js Overlay, Disk) against a store in memory: reads, writes, flushes,
// copy on write after a snapshot's freeze, going back to a frozen index, and reopening the store.
// And DiskHost's check mode (`ordered`): completions in the order the requests were taken, each
// at the boundary it was taken at, the same whatever the fetches' timing.
// Part of `zig build test`:
//   node test/node/disk.mjs
import assert from 'node:assert/strict';
import { Disk, DiskHost, MemoryStore, Overlay } from '../../web/disk.js';

const CHUNK = 4096;
const N = 8;

// The image: chunk i is all (i + 1), chunk 5 is a null (zero) chunk; fetches are counted, and
// each takes `delay(i)` ms.
let fetches = 0;
let delay = () => 0;
globalThis.fetch = async (url) => {
  fetches++;
  const i = Number(/chunks\/c(\d+)$/.exec(url)[1]);
  const ms = delay(i);
  if (ms > 0) await new Promise((resolve) => setTimeout(resolve, ms));
  return { ok: true, arrayBuffer: async () => new Uint8Array(CHUNK).fill(i + 1).buffer };
};
const spec = () => ({
  base: 'http://image/', size: CHUNK * N, chunk_size: CHUNK, chunks: Array.from({ length: N }, (_, i) => (i === 5 ? null : `c${i}`)),
});
const disk = (store) => new Disk(spec(), { verify: false, overlay: new Overlay(store, CHUNK, N) });

async function read(d, pos, len) {
  const out = new Uint8Array(len);
  await d.read(pos, [out]);
  return out;
}

async function write(d, pos, bytes) {
  await d.write(pos, [bytes]);
}

// The engine's side of a disk for DiskHost: requests (dev/virtio/blk.zig Request) in a memory of
// its own, taken in order; completions recorded with the boundary they came at and what the
// request's buffer held then.
const RAM = 0x10000;
class FakeEngine {
  constructor() {
    this.memory = { buffer: new ArrayBuffer(1 << 20) };
    this.queue = [];
    this.completed = [];
    this.boundary = 0;
    this.nextId = 1;
    this.requests = new Map();
  }

  attachDisk() {
    return 0;
  }

  // The guest makes a request: kind 0 read, 1 write, 4 flush; `data` for a write; one piece of
  // guest RAM at `ramOffset`.
  submit(kind, pos, len, ramOffset, data = null) {
    const id = this.nextId++;
    const addr = 0x100 * id;
    const view = new DataView(this.memory.buffer, addr, 64);
    view.setUint32(0, id, true);
    view.setUint32(4, kind, true);
    view.setBigUint64(8, BigInt(pos / 512), true);
    view.setUint32(16, len, true);
    view.setUint32(20, len > 0 ? 1 : 0, true);
    view.setBigUint64(24, BigInt(ramOffset), true);
    view.setUint32(32, len, true);
    const piece = new Uint8Array(this.memory.buffer, RAM + ramOffset, len);
    if (data) piece.set(data);
    else piece.fill(0xee);
    this.requests.set(id, piece);
    this.queue.push(addr);
    return id;
  }

  takeDisk() {
    return this.queue.shift() ?? 0;
  }

  completeDisk(disk, id, status) {
    this.completed.push({ id, status, boundary: this.boundary, data: [...this.requests.get(id).subarray(0, 4)] });
  }
}

// A seeded PRNG (mulberry32): fetch delays of 0-7 ms.
function jitter(seed) {
  let a = seed;
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (((t ^ (t >>> 14)) >>> 0) % 8);
  };
}

// The worker's loop in check mode: the guest makes the requests of `script[b]` in slice b, the
// host takes them after the slice and the next slice starts once it's no longer busy.
async function boundaries(host, engine, script) {
  for (let b = 0; b < script.length; b++) {
    engine.boundary = b;
    for (const r of script[b]) engine.submit(...r);
    host.poll();
    if (host.busy) await host.idle();
  }
  return engine.completed;
}

const SCRIPT = [
  [[0, 0, 1024, 0], [0, 3 * CHUNK, 512, 0x1000]],
  [],
  [[1, 2 * CHUNK - 512, 1024, 0x2000, new Uint8Array(1024).fill(9)], [0, 2 * CHUNK - 512, 512, 0x3000], [4, 0, 0, 0]],
  [[0, 6 * CHUNK, 2048, 0x4000], [0, 5 * CHUNK, 512, 0x5000], [0, 7 * CHUNK + 512, 512, 0x6000]],
  [[1, 4 * CHUNK, CHUNK, 0x8000, new Uint8Array(CHUNK).fill(3)], [0, 4 * CHUNK + 512, 512, 0x7000]],
];

const tests = {
  async 'reads come from the image until written'() {
    const d = disk(new MemoryStore());
    const r = await read(d, CHUNK - 2, 4);
    assert.deepEqual([...r], [1, 1, 2, 2]);
    assert.deepEqual([...(await read(d, 5 * CHUNK, 2))], [0, 0]);
    assert.equal(d.overlay.stats().chunks, 0);
  },

  async 'a partial write keeps the rest of the chunk, across chunks and pieces'() {
    const d = disk(new MemoryStore());
    await d.write(CHUNK - 1, [Uint8Array.of(9), Uint8Array.of(8, 7)]);
    assert.deepEqual([...(await read(d, CHUNK - 2, 5))], [1, 9, 8, 7, 2]);
    assert.equal(d.overlay.stats().chunks, 2);
    // The pieces read back split the other way.
    const a = new Uint8Array(2);
    const b = new Uint8Array(1);
    assert.equal(d.read(CHUNK - 1, [a, b]), null);
    assert.deepEqual([...a, ...b], [9, 8, 7]);
  },

  async 'a write that covers a chunk does not fetch it'() {
    const d = disk(new MemoryStore());
    fetches = 0;
    const full = new Uint8Array(CHUNK + 10).fill(0xab);
    await write(d, 2 * CHUNK, full);
    assert.equal(fetches, 1); // chunk 3 (partly written) only
    assert.deepEqual([...(await read(d, 3 * CHUNK + 8, 4))], [0xab, 0xab, 4, 4]);
  },

  async 'the guest FLUSH flushes the store'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 0, Uint8Array.of(1));
    d.flush();
    assert.equal(store.flushes, 1);
  },

  async 'the writes are there after reopening the store, a damaged index is refused'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 7 * CHUNK + 100, Uint8Array.of(42, 43));
    const instance = d.overlay.instance;
    const again = disk(store);
    assert.ok(again.overlay.reopened);
    assert.equal(again.overlay.instance, instance);
    assert.deepEqual([...(await read(again, 7 * CHUNK + 99, 4))], [8, 42, 43, 8]);
    // Another chunk size (another disk): a fresh overlay.
    const other = new Overlay(new MemoryStore(), CHUNK, N);
    assert.equal(other.reopened, false);
    const fresh = new Overlay(store, 2 * CHUNK, N / 2);
    assert.equal(fresh.reopened, false);
    assert.notEqual(fresh.instance, instance);
    // An index pointing past the slots.
    const bad = new MemoryStore();
    const o = new Overlay(bad, CHUNK, N);
    o.put(1, new Uint8Array(CHUNK));
    bad.write('index', 64 + 4 * 2, new Uint8Array(Uint32Array.of(7).buffer));
    assert.throws(() => new Overlay(bad, CHUNK, N), /damaged/);
  },

  async 'after a freeze writes copy the chunk, and adopt goes back to the frozen state'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 10, Uint8Array.of(1, 2, 3));
    const frozen = d.overlay.freeze();
    const slotsBefore = d.overlay.nSlots;
    await write(d, 11, Uint8Array.of(99));
    assert.equal(d.overlay.nSlots, slotsBefore + 1); // a copy, not in place
    assert.equal(d.overlay.counters.copies, 1);
    assert.deepEqual([...(await read(d, 10, 3))], [1, 99, 3]);
    await write(d, 12, Uint8Array.of(98)); // the copy is writable in place
    assert.equal(d.overlay.nSlots, slotsBefore + 1);
    await write(d, 3 * CHUNK, Uint8Array.of(5)); // a chunk written after the snapshot
    d.overlay.adopt(frozen);
    assert.deepEqual([...(await read(d, 10, 3))], [1, 2, 3]);
    assert.deepEqual([...(await read(d, 3 * CHUNK, 1))], [4]);
    // The frozen slots stay frozen: a write copies again.
    await write(d, 10, Uint8Array.of(7));
    assert.deepEqual([...(await read(d, 10, 3))], [7, 2, 3]);
    // Reopened, the overlay is the adopted one plus the write since.
    const again = disk(store);
    assert.deepEqual([...(await read(again, 10, 3))], [7, 2, 3]);
    assert.throws(() => d.overlay.adopt(new Uint32Array(N).fill(1000)), /fit/);
  },

  async 'ordered: a read after a write sees it, though the write\'s chunk arrives last'() {
    // The write needs chunks 1 and 2 (2 slow), the read only chunk 1 (all 2s).
    delay = (i) => (i === 2 ? 20 : 1);
    try {
      const run = async (ordered) => {
        const engine = new FakeEngine();
        const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, { ordered });
        return boundaries(host, engine, [[[1, 2 * CHUNK - 512, 1024, 0, new Uint8Array(1024).fill(9)], [0, 2 * CHUNK - 512, 512, 0x1000]]]);
      };
      // Unordered, the read comes first, with what was there before.
      assert.deepEqual((await run(false)).map((c) => [c.id, c.data]), [[2, [2, 2, 2, 2]], [1, [9, 9, 9, 9]]]);
      assert.deepEqual((await run(true)).map((c) => [c.id, c.data]), [[1, [9, 9, 9, 9]], [2, [9, 9, 9, 9]]]);
    } finally {
      delay = () => 0;
    }
  },

  async 'ordered: completions at the boundary they were taken at, in order, whatever the timing'() {
    const runs = [];
    try {
      for (const seed of [1, 2, 3, 4, 5]) {
        const rand = jitter(seed);
        delay = () => rand();
        const engine = new FakeEngine();
        const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, { ordered: true });
        runs.push(await boundaries(host, engine, SCRIPT));
        assert.equal(host.busy, false);
      }
    } finally {
      delay = () => 0;
    }
    const first = runs[0];
    // Every request in the slice after which it was taken, in the order made.
    assert.deepEqual(first.map((c) => [c.id, c.boundary, c.status]),
      [[1, 0, 0], [2, 0, 0], [3, 2, 0], [4, 2, 0], [5, 2, 0], [6, 3, 0], [7, 3, 0], [8, 3, 0], [9, 4, 0], [10, 4, 0]]);
    assert.deepEqual(first[3].data, [9, 9, 9, 9]); // the read behind the write sees it
    assert.deepEqual(first[9].data, [3, 3, 3, 3]);
    for (const r of runs.slice(1)) assert.deepEqual(r, first);
  },

  async 'ordered: chunks here complete at once, a failed fetch is an I/O error in its place'() {
    const engine = new FakeEngine();
    const d = disk(new MemoryStore());
    const host = new DiskHost(engine, d, engine.memory, RAM, { ordered: true });
    await d.read(0, [new Uint8Array(1)]);
    engine.submit(0, 0, 512, 0);
    host.poll();
    assert.equal(host.busy, false);
    assert.equal(engine.completed.length, 1);
    // Chunk 6 can't be fetched: the requests around it still complete in order.
    const real = globalThis.fetch;
    globalThis.fetch = async (url) => (/c6$/.test(url) ? { ok: false, status: 404, statusText: 'Not Found' } : real(url));
    const errors = console.error;
    console.error = () => {};
    try {
      engine.submit(0, 2 * CHUNK, 512, 0);
      engine.submit(0, 6 * CHUNK, 512, 0x1000);
      engine.submit(0, 7 * CHUNK, 512, 0x2000);
      host.poll();
      assert.equal(host.busy, true);
      await host.idle();
    } finally {
      globalThis.fetch = real;
      console.error = errors;
    }
    assert.deepEqual(engine.completed.slice(1).map((c) => [c.id, c.status]), [[2, 0], [3, 1], [4, 0]]);
    assert.match(host.error, /chunk 6/);
  },

  async 'the direct loader reads the overlay too'() {
    const d = disk(new MemoryStore());
    await write(d, 5 * CHUNK + 1, Uint8Array.of(6));
    const out = new Uint8Array(3);
    assert.equal(d.readNow(5 * CHUNK, 3, out), true);
    assert.deepEqual([...out], [0, 6, 0]);
    assert.equal(d.readNow(6 * CHUNK, 1, out), false);
    await d.settle();
    assert.equal(d.readNow(6 * CHUNK, 1, out), true);
    assert.equal(out[0], 7);
  },
};

let failed = 0;
for (const [name, test] of Object.entries(tests)) {
  try {
    await test();
    console.log(`ok   ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${name}\n${e.stack}`);
  }
}
console.log(`${Object.keys(tests).length - failed} of ${Object.keys(tests).length} passed`);
process.exit(failed > 0 ? 1 : 0);
