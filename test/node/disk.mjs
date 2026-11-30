// The disk overlay (web/disk.js Overlay, Disk) against a store in memory: reads, writes, flushes,
// copy on write after a snapshot's freeze, going back to a frozen index, and reopening the store.
// Part of `zig build test`:
//   node test/node/disk.mjs
import assert from 'node:assert/strict';
import { Disk, MemoryStore, Overlay } from '../../web/disk.js';

const CHUNK = 4096;
const N = 8;

// The image: chunk i is all (i + 1), chunk 5 is a null (zero) chunk; fetches are counted.
let fetches = 0;
globalThis.fetch = async (url) => {
  fetches++;
  const i = Number(/chunks\/c(\d+)$/.exec(url)[1]);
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
