// The disk overlay (web/disk.js Overlay, Disk) against a store in memory: reads, writes, flushes,
// copy on write after a snapshot's freeze, going back to a frozen index, and reopening the store.
// Discard and write zeroes: chunks dropped or marked zero, their slots free after a flush.
// A network outage (retry.js): the reads wait it out, in check mode with the same completions as
// without it, a 404 or a wrong hash is an I/O error at once, the browser offline doesn't count.
// And DiskHost's check mode (`ordered`): completions in the order the requests were taken, each
// at the boundary it was taken at, the same whatever the fetches' timing. The compaction: free
// slots reused, slots moved with the snapshots' indexes, the guest writing and a snapshot taken
// meanwhile, a crash at every write it makes, 10 snapshot/resume/delete cycles of 50 MB. The index
// written at the flush instead of with every new chunk: how many writes that saves, who flushes it when
// the guest doesn't, and a crash or a power cut at every write of guests that write, discard, flush,
// take, resume and delete snapshots, and of the compaction meanwhile. The chunk
// cache: within its bound, the chunk used longest ago evicted first, requests bigger than it, the
// direct loader's hold, and the RAM and cache device.js scales to the device. The boot set: the
// chunks the guest needs noted in order, `warm` fetching a list of them ahead (a stale entry
// skipped, at most half the cache), the guest's reads then served from it, and the guest's wait.
// Reading ahead: the chunks after what is read in sequence, how many at a time, never before the
// guest's own, several sequences at once, not after random reads, zeros, or in check mode.
// The browser's storage full (a store without room, then with it): the requests held and carried out
// in order later, nothing lost meanwhile, and the warning before that (web/space.js).
// A disk that was enlarged: its overlay grows, its GPT's copy moves (web/gpt.js).
// And what a disk of somebody's vm.json may say: never where the page keeps its data.
// Part of `zig build test` (ONLY=<part of a test's name> runs those only):
//   node test/node/disk.mjs
import assert from 'node:assert/strict';
import { Disk, DiskHost, MemoryStore, Overlay, imageDisks } from '../../web/disk.js';
import { MAX_RAM, chunkCacheBytes, defaultRam, engineFor, ramWarning } from '../../web/device.js';
import { crc32, growGpt } from '../../web/gpt.js';
import { layout } from '../../web/vm.js';
import { packPath } from '../../web/opfs.js';
import { lowSpace, watchSpace } from '../../web/space.js';
import { BOOT_PATIENCE_MS, fetchRetry, networkBack, readProgress, retrying, timing, waitText, waiting, watch } from '../../web/retry.js';

// The pauses between tries of a failed fetch (retry.js), short here: 2 ms, doubling up to 10.
timing.firstMs = 2;
timing.maxMs = 10;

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
const RAM_BYTES = (1 << 20) - RAM;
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

  // Request `id`'s buffer in pieces of `lens` bytes instead of one (at most 14).
  cut(id, lens) {
    const view = new DataView(this.memory.buffer, 0x100 * id, 0x100);
    let at = Number(view.getBigUint64(24, true));
    view.setUint32(20, lens.length, true);
    for (const [k, len] of lens.entries()) {
      view.setBigUint64(24 + 16 * k, BigInt(at), true);
      view.setUint32(32 + 16 * k, len, true);
      at += len;
    }
  }

  takeDisk() {
    return this.queue.shift() ?? 0;
  }

  completeDisk(disk, id, status) {
    this.completed.push({ id, status, boundary: this.boundary, data: [...this.requests.get(id).subarray(0, 4)] });
  }
}

// A store without room for more than `room` bytes in all (writes past what a file has already); a
// write without room throws as the browser does, after it wrote some of it. `log`: its writes and
// flushes, in order.
class SmallStore extends MemoryStore {
  room = Infinity;
  failIndex = 0; // so many writes of the index fail
  log = [];

  write(name, at, src) {
    const more = Math.max(at + src.length - this.size(name), 0);
    if (more > this.room || (name === 'index' && this.failIndex > 0)) {
      if (name === 'index') this.failIndex--;
      else super.write(name, at, src.subarray(0, src.length >> 1));
      throw new DOMException('No space available for this operation', 'QuotaExceededError');
    }
    this.room -= more;
    this.log.push(name);
    return super.write(name, at, src);
  }

  flush(name) {
    this.log.push(`flush ${name}`);
    super.flush();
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


// ---- compaction (Overlay.compact): whole chunks of a known content each, written as Disk.copyIn
// does (in place if writable, else into a new slot), and snapshots whose indexes are files of a
// store, as snapshot.js keeps them in OPFS (snapshots/<id>/disk<k>).
const pattern = (size, i, v) => {
  const b = new Uint8Array(size).fill((i * 7 + v * 13 + 1) & 0xff);
  const view = new DataView(b.buffer);
  view.setUint32(0, i, true);
  view.setUint32(4, v, true);
  return b;
};

class Model {
  constructor(o, files) {
    this.o = o;
    this.files = files; // the snapshots' indexes: file `snap-<id>`
    this.live = new Map(); // chunk -> version
    this.snaps = new Map(); // id -> Map(chunk -> version)
  }

  write(i, v) {
    const bytes = pattern(this.o.chunkSize, i, v);
    if (this.o.writable(i)) this.o.write(i, 0, bytes);
    else this.o.put(i, bytes);
    this.live.set(i, v);
  }

  take(id) {
    const slots = this.o.freeze();
    this.files.write(`snap-${id}`, 0, new Uint8Array(slots.buffer));
    this.snaps.set(id, new Map(this.live));
    this.o.done(slots);
  }

  slotsOf(id, files = this.files) {
    const slots = new Uint32Array(this.o.nChunks);
    files.read(`snap-${id}`, 0, new Uint8Array(slots.buffer));
    return slots;
  }

  resume(id) {
    this.o.adopt(this.slotsOf(id));
    this.live = new Map(this.snaps.get(id));
  }

  remove(id) {
    this.snaps.delete(id);
  }

  refs(files = this.files) {
    return async () => [...this.snaps.keys()].map((id) => ({
      id, slots: this.slotsOf(id, files), save: async (slots) => files.write(`snap-${id}`, 0, new Uint8Array(slots.buffer)),
    }));
  }

  // Every index (the live one of `o`, each snapshot's in `files`) reads what it should from `o`'s data.
  check(o = this.o, files = this.files) {
    const got = new Uint8Array(o.chunkSize);
    const verify = (slots, want, what) => {
      for (let i = 0; i < o.nChunks; i++) {
        assert.equal(slots[i] !== 0, want.has(i), `${what}: chunk ${i} ${want.has(i) ? 'missing' : 'there'}`);
        if (!want.has(i)) continue;
        const n = o.store.read('data', (slots[i] - 1) * o.chunkSize, got);
        assert.equal(n, o.chunkSize, `${what}: chunk ${i} past the data file`);
        assert.deepEqual(got, pattern(o.chunkSize, i, want.get(i)), `${what}: chunk ${i}`);
      }
    };
    verify(o.slots, this.live, 'live');
    for (const [id, want] of this.snaps) verify(this.slotsOf(id, files), want, `snapshot ${id}`);
  }

  // The slots the live index and the snapshots point to.
  used(o = this.o, files = this.files) {
    const all = new Set([...o.slots].filter((s) => s !== 0));
    for (const id of this.snaps.keys()) for (const s of this.slotsOf(id, files)) if (s !== 0) all.add(s);
    return all.size;
  }
}

// A store that crashes (throws, the store left as it was) at its `budget`-th write or truncation.
class CrashStore {
  constructor(inner) {
    Object.assign(this, { inner, budget: Infinity, ops: 0, persistent: true });
  }

  op() {
    if (this.ops >= this.budget) throw new Error('crash');
    this.ops++;
  }

  size(name) {
    return this.inner.size(name);
  }

  read(name, at, dst) {
    return this.inner.read(name, at, dst);
  }

  write(name, at, src) {
    this.op();
    return this.inner.write(name, at, src);
  }

  truncate(name, size) {
    this.op();
    this.inner.truncate(name, size);
  }

  flush() {
    this.inner.flush();
  }

  close() {}
}

// An overlay with the live chunks and the snapshots' scattered over the data file, free slots between
// them: of the snapshots A (resumed, then deleted), B (deleted) and F, F remains; the live index has
// chunks of F's and its own past them.
function fragmented(store, chunk = 512, n = 64) {
  const o = new Overlay(store, chunk, n);
  const m = new Model(o, store);
  for (let i = 0; i < 16; i++) m.write(i, 1);
  m.take('A');
  for (let i = 0; i < 8; i++) m.write(i, 2);
  for (let i = 16; i < 24; i++) m.write(i, 2);
  m.take('B');
  for (let i = 4; i < 12; i++) m.write(i, 3);
  for (let i = 40; i < 48; i++) m.write(i, 3);
  m.resume('A');
  for (let i = 30; i < 40; i++) m.write(i, 4);
  m.write(2, 4);
  m.remove('A');
  m.take('F');
  m.remove('B');
  for (let i = 50; i < 56; i++) m.write(i, 6);
  o.flush();
  return m;
}

// A store that dies at its `budget`-th write, truncation or flush. `left(random)`: the store the next page
// finds. After a crash of the page that's everything written, and a part of the write it died in.
// After a power cut (with `random`) it's what was flushed, and of the rest any 4 KiB blocks, whatever
// the order they were written in.
const BLOCK = 4096;
class DyingStore {
  constructor(budget = Infinity) {
    Object.assign(this, { budget, ops: 0, persistent: true, now: new MemoryStore(), durable: new MemoryStore(), pending: [], last: null });
  }

  op(change) {
    if (this.ops === this.budget) {
      this.last = change;
      throw new Error('crash');
    }
    this.ops++;
  }

  size(name) {
    return this.now.size(name);
  }

  read(name, at, dst) {
    return this.now.read(name, at, dst);
  }

  write(name, at, src) {
    const change = { name, at, bytes: src.slice() };
    this.op(change);
    this.pending.push(change);
    return this.now.write(name, at, src);
  }

  truncate(name, size) {
    const change = { name, size };
    this.op(change);
    this.pending.push(change);
    this.now.truncate(name, size);
  }

  flush(name) {
    this.op(null);
    for (const { at, bytes, size } of this.pending.filter((c) => c.name === name)) {
      if (bytes) this.durable.write(name, at, bytes);
      else this.durable.truncate(name, size);
    }
    this.pending = this.pending.filter((c) => c.name !== name);
  }

  left(random = null) {
    const from = random ? this.durable : this.now;
    const out = new MemoryStore(structuredClone(from.files));
    out.persistent = true;
    for (const { name, at, bytes, size } of [...(random ? this.pending : []), ...(this.last ? [this.last] : [])]) {
      if (!bytes) {
        if (random && random() < 0.5) out.truncate(name, size);
        continue;
      }
      for (let k = 0; k < bytes.length;) {
        const end = Math.min(bytes.length, k + BLOCK - ((at + k) % BLOCK));
        if (random ? random() < 0.5 : k < bytes.length >> 1) out.write(name, at + k, bytes.subarray(k, end));
        k = end;
      }
    }
    return out;
  }
}

const seeded = (a) => () => {
  a = (a + 0x6d2b79f5) | 0;
  let t = Math.imul(a ^ (a >>> 15), 1 | a);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32;
};

// A guest that writes, discards and flushes, on a machine whose snapshots are taken, resumed and deleted
// and whose overlay is compacted, all as `seed` says: what each sector may hold after a crash is what it
// held at the last completed flush, or anything written to it since. Chunks of four sectors, some of the
// image's zeros, near each other and in three pages of the index.
const GUEST_CHUNK = 2048;
const GUEST_CHUNKS = 2600;
const PLACES = [0, 1, 2, 3, 4, 5, 1005, 1006, 1007, 1008, 1009, 1010, 2590, 2591, 2592, 2593];
const imageByte = (i) => (i % 3 === 0 ? 0 : 200 + (i % 50));
const guestDisk = (store) => new Disk({ base: null, size: GUEST_CHUNK * GUEST_CHUNKS, chunk_size: GUEST_CHUNK, chunks: Array.from({ length: GUEST_CHUNKS }, (_, i) => (i % 3 === 0 ? null : 'c')) },
  { verify: false, overlay: new Overlay(store, GUEST_CHUNK, GUEST_CHUNKS), load: async (i) => new Uint8Array(GUEST_CHUNK).fill(imageByte(i)).buffer });

class Guest {
  constructor(store, seed) {
    Object.assign(this, { store, random: seeded(seed), v: 0, d: guestDisk(store), snaps: new Map(), taken: 0 });
    this.now = new Map(PLACES.flatMap((i) => [0, 1, 2, 3].map((k) => [4 * i + k, imageByte(i)]))); // sector -> its byte
    this.may = new Map([...this.now].map(([s, b]) => [s, new Set([b])]));
    this.d.flush();
  }

  pick(n) {
    return Math.floor(this.random() * n);
  }

  // Sectors to write (some past a chunk's end), only those of PLACES.
  range() {
    const at = 4 * PLACES[this.pick(PLACES.length)] + (this.pick(3) === 0 ? 0 : this.pick(4));
    let n = this.pick(3) === 0 ? 4 : 1 + this.pick(9);
    while (!this.now.has(at + n - 1)) n--;
    return [at, n];
  }

  async change(at, n, byte, f) {
    for (let s = at; s < at + n; s++) this.may.get(s).add(byte);
    await f();
    for (let s = at; s < at + n; s++) this.now.set(s, byte);
  }

  async write() {
    const [at, n] = this.range();
    this.v = (this.v % 190) + 1;
    const bytes = new Uint8Array(512 * n).fill(this.v);
    const cut = 512 * this.pick(n + 1);
    await this.change(at, n, this.v, () => this.d.write(512 * at, [bytes.subarray(0, cut), bytes.subarray(cut)]));
  }

  async discard() {
    const [at, n] = this.range();
    await this.change(at, n, 0, () => this.d.zeroes(512 * at, 512 * n));
  }

  durable() {
    for (const [s, b] of this.now) this.may.set(s, new Set([b]));
  }

  flush() {
    this.d.flush();
    this.durable();
  }

  file(id) {
    return `snap-${id}`;
  }

  take() {
    const id = ++this.taken;
    const slots = this.d.overlay.freeze();
    this.durable();
    this.store.write(this.file(id), 0, new Uint8Array(slots.buffer));
    this.store.flush(this.file(id));
    this.snaps.set(id, new Map(this.now));
    this.d.overlay.done(slots);
  }

  slotsOf(id, store = this.store) {
    const slots = new Uint32Array(GUEST_CHUNKS);
    store.read(this.file(id), 0, new Uint8Array(slots.buffer));
    return slots;
  }

  resume() {
    const ids = [...this.snaps.keys()];
    if (ids.length === 0) return;
    const id = ids[this.pick(ids.length)];
    const was = this.snaps.get(id);
    for (const [s, b] of was) this.may.get(s).add(b);
    this.d.overlay.adopt(this.slotsOf(id));
    this.now = new Map(was);
    this.durable();
  }

  remove() {
    const ids = [...this.snaps.keys()];
    if (ids.length > 0) this.snaps.delete(ids[this.pick(ids.length)]);
  }

  refs(store = this.store) {
    return async () => [...this.snaps.keys()].map((id) => ({ id, slots: this.slotsOf(id, store), save: async (slots) => {
      if (!this.snaps.has(id)) return;
      store.write(this.file(id), 0, new Uint8Array(slots.buffer));
      store.flush(this.file(id));
    } }));
  }

  // (Every step of it as short as can be, the guest going on between them.)
  async compact() {
    const real = performance.now;
    let t = 0;
    performance.now = () => (t += 1);
    try {
      await this.d.overlay.compact(this.refs(), async () => {
        for (let k = this.pick(4); k > 0; k--) await this.step(false);
      });
    } finally {
      performance.now = real;
    }
  }

  async step(alone = true) {
    const r = this.random();
    if (r < 0.55) await this.write();
    else if (r < 0.65) await this.discard();
    else if (r < 0.8) this.flush();
    else if (r < 0.86) this.take();
    else if (r < 0.9) this.remove();
    else if (alone && r < 0.94) this.resume();
    else if (alone) await this.compact();
  }

  // The next page on `store`, which this one left: each sector holds something it may, the snapshots
  // exactly what they were taken of, also once it compacted the overlay, which leaves nothing else in
  // the data file, and wrote on.
  async check(store, what) {
    const d = guestDisk(store);
    const sectors = async () => {
      const got = new Map();
      for (const i of PLACES) {
        const bytes = await read(d, i * GUEST_CHUNK, GUEST_CHUNK);
        for (let k = 0; k < 4; k++) {
          const sector = bytes.subarray(512 * k, 512 * (k + 1));
          assert.ok(sector.every((b) => b === sector[0]), `${what}: sector ${4 * i + k} is torn`);
          got.set(4 * i + k, sector[0]);
        }
      }
      return got;
    };
    const snapshots = async () => {
      const live = d.overlay.slots.slice();
      for (const [id, want] of this.snaps) {
        d.overlay.slots.set(this.slotsOf(id, store));
        assert.deepEqual(await sectors(), want, `${what}: snapshot ${id}`);
      }
      d.overlay.slots.set(live);
    };
    const found = await sectors();
    for (const [s, b] of found) assert.ok(this.may.get(s).has(b), `${what}: sector ${s} has ${b}, not one of ${[...this.may.get(s)]}`);
    await snapshots();
    await d.overlay.compact(this.refs(store));
    assert.deepEqual(await sectors(), found, `${what}: compacted`);
    await snapshots();
    const used = new Set([d.overlay.slots, ...[...this.snaps.keys()].map((id) => this.slotsOf(id, store))].flatMap((slots) => [...slots]).filter((s) => s !== 0 && s !== 0xffffffff));
    assert.equal(store.size('data'), used.size * GUEST_CHUNK, `${what}: the data file`);
    await write(d, PLACES[3] * GUEST_CHUNK, new Uint8Array(3 * GUEST_CHUNK).fill(199));
    d.flush();
    assert.equal((await read(guestDisk(store), PLACES[4] * GUEST_CHUNK, 1))[0], 199);
    await snapshots();
  }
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
    const store = new SmallStore();
    const d = disk(store);
    d.flush();
    store.log = [];
    await write(d, 0, Uint8Array.of(1));
    assert.deepEqual(store.log, ['data']);
    // The data is durable before the index points to it.
    d.flush();
    assert.deepEqual(store.log, ['data', 'flush data', 'index', 'flush index']);
    // No new chunk: nothing to say in the index.
    store.log = [];
    await write(d, 9, Uint8Array.of(1));
    d.flush();
    assert.deepEqual(store.log, ['data', 'flush data']);
  },

  async 'a store in memory goes on in another worker: its files structured-cloned (a reboot)'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 2 * CHUNK + 5, Uint8Array.of(77, 78));
    d.flush();
    const files = structuredClone(store.files, { transfer: [...store.files.values()].flatMap((f) => [...f.pages.values()].map((p) => p.buffer)) });
    const again = disk(new MemoryStore(files));
    assert.ok(again.overlay.reopened);
    assert.deepEqual([...(await read(again, 2 * CHUNK + 4, 4))], [3, 77, 78, 3]);
  },

  async 'the writes are there after reopening the store, a damaged index is refused'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 7 * CHUNK + 100, Uint8Array.of(42, 43));
    const instance = d.overlay.instance;
    // (Until the flush, the store has what was there before.)
    assert.deepEqual([...(await read(disk(store), 7 * CHUNK + 99, 4))], [8, 8, 8, 8]);
    d.flush();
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

  async 'the first write to a chunk is one write to the store, a flush writes the changed pages of the index'() {
    // 3000 chunks: 3 pages of the index, the entries of chunks 1008 to 2031 in the second.
    const store = new SmallStore();
    const n = 3000;
    const d = new Disk({ base: null, size: CHUNK * n, chunk_size: CHUNK, chunks: new Array(n).fill('c') }, { verify: false, overlay: new Overlay(store, CHUNK, n), load: async () => new Uint8Array(CHUNK).fill(7).buffer });
    d.flush();
    const wrote = [];
    const real = store.write;
    store.write = (name, at, src) => {
      wrote.push([name, at, src.length]);
      return real.call(store, name, at, src);
    };
    // Parts of a chunk, a whole one in pieces, whole ones in one piece, and parts of two around it.
    const piece = (len, v) => new Uint8Array(len).fill(v);
    await d.write(512, [piece(512, 1), piece(1024, 2)]);
    await d.write(10 * CHUNK, [piece(512, 3), piece(CHUNK - 512, 4)]);
    await d.write(20 * CHUNK, [piece(2 * CHUNK, 5)]);
    await d.write(31 * CHUNK - 512, [piece(CHUNK + 1024, 6)]);
    // (Of the last one's the whole chunk first, straight from the guest's memory.)
    assert.deepEqual(wrote, [0, 1, 2, 3, 5, 4, 6].map((slot) => ['data', slot * CHUNK, CHUNK]));
    assert.deepEqual([...(await read(d, 0, CHUNK))].filter((_, i) => i % 512 === 0), [7, 1, 2, 2, 7, 7, 7, 7]);
    assert.deepEqual([...(await read(d, 10 * CHUNK + 511, 2))], [3, 4]);
    assert.deepEqual([...(await read(d, 31 * CHUNK - 513, 2))], [7, 6]);
    assert.deepEqual([...(await read(d, 32 * CHUNK + 511, 2))], [6, 7]);
    // A chunk that has its slot: the guest's bytes alone.
    wrote.length = 0;
    await d.write(1024, [piece(512, 8)]);
    assert.deepEqual(wrote, [['data', 1024, 512]]);
    // All seven entries at once, and only their page.
    wrote.length = 0;
    d.flush();
    assert.deepEqual(wrote, [['index', 0, 4096]]);
    // The last page's: the header (more slots) durable first.
    wrote.length = 0;
    store.log = [];
    await d.write(2999 * CHUNK, [piece(CHUNK, 9)]);
    d.flush();
    assert.deepEqual(wrote.slice(1), [['index', 0, 4096], ['index', 8192, 64 + 4 * n - 8192]]);
    assert.deepEqual(store.log, ['data', 'flush data', 'index', 'flush index', 'index', 'flush index']);
    assert.deepEqual(new Overlay(store, CHUNK, n).slots, d.overlay.slots);
  },

  async 'the index of a guest that never flushes: flushed a while after its last change, not during a snapshot or a compaction'() {
    const store = Object.assign(new MemoryStore(), { persistent: true });
    const engine = new FakeEngine();
    const host = new DiskHost(engine, disk(store), engine.memory, RAM, RAM_BYTES, { indexMs: 40, indexMaxMs: 200 });
    const o = host.disk.overlay;
    const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    const until = async (f) => {
      for (const deadline = performance.now() + 5000; !f(); await sleep(5)) assert.ok(performance.now() < deadline, String(f));
    };
    const there = (i) => disk(store).overlay.has(i);
    const guestWrites = (i) => {
      engine.submit(1, i * CHUNK, CHUNK, 0, new Uint8Array(CHUNK).fill(i));
      host.poll();
    };
    guestWrites(1);
    assert.equal(there(1), false);
    await until(() => there(1));
    assert.equal(host.stats().lateFlushes, 1);
    // Flushed by the guest meanwhile: nothing left to do.
    guestWrites(2);
    engine.submit(4, 0, 0, 0);
    host.poll();
    assert.ok(there(2));
    await sleep(80);
    assert.equal(host.stats().lateFlushes, 1);
    // A guest that goes on: after the most at the latest.
    const from = performance.now();
    for (let k = 0; !there(3); k++) {
      o.clear(4, k % 2 === 0);
      o.clear(3, false);
      await sleep(5);
      assert.ok(performance.now() - from < 5000);
    }
    assert.ok(performance.now() - from > 150, 'not while it changes');
    // While a snapshot is written, and while the overlay is compacted: later.
    await until(() => !o.late);
    const slots = o.freeze();
    guestWrites(6);
    await sleep(120);
    assert.equal(there(6), false);
    o.done(slots);
    await until(() => there(6));
    o.compaction.active = true;
    guestWrites(7);
    await sleep(120);
    assert.equal(there(7), false);
    o.compaction.active = false;
    await until(() => there(7));
    // No room for it: tried again with the next change. The machine's end writes what is left, and
    // nothing comes after it.
    const { warn } = console;
    const real = store.write;
    const said = [];
    console.warn = (m) => said.push(m);
    store.write = () => {
      throw new DOMException('No space available for this operation', 'QuotaExceededError');
    };
    o.clear(1, false);
    await until(() => said.length > 0);
    store.write = real;
    console.warn = warn;
    guestWrites(0);
    await until(() => there(0) && disk(store).overlay.zero(1));
    guestWrites(5);
    let closed = 0;
    store.close = () => closed++;
    host.close();
    assert.ok(there(5));
    const { flushes } = store;
    await sleep(80);
    assert.deepEqual([store.flushes, closed], [flushes, 1]);
  },

  // A disk that was enlarged (web/vmdisks.js): the same overlay with more chunks, zeros past the old end.
  async 'an enlarged disk keeps its writes and reads zeros after them, whatever write the growing stopped at'() {
    const big = (store) => {
      const s = spec();
      return new Disk({ ...s, size: 3 * s.size, chunks: [...s.chunks, ...new Array(2 * N).fill(null)] }, { verify: false, overlay: new Overlay(store, CHUNK, 3 * N) });
    };
    let interrupted = 0;
    for (let k = 0; ; k++) {
      const store = new MemoryStore();
      const old = disk(store);
      const { instance } = old.overlay;
      await write(old, 7 * CHUNK + 100, Uint8Array.of(42, 43));
      old.zeroes(2 * CHUNK, CHUNK);
      old.flush();
      let left = k;
      const real = store.write;
      store.write = (...args) => {
        if (left-- === 0) throw new Error('crash');
        return real.apply(store, args);
      };
      let whole = true;
      try {
        big(store);
      } catch {
        whole = false;
      }
      store.write = real;
      const d = big(store);
      assert.ok(d.overlay.reopened);
      assert.equal(d.overlay.instance, instance);
      assert.deepEqual([...(await read(d, 7 * CHUNK + 99, 4))], [8, 42, 43, 8]);
      assert.deepEqual([(await read(d, 2 * CHUNK, 1))[0], (await read(d, 6 * CHUNK, 1))[0]], [0, 7]);
      assert.ok((await read(d, 8 * CHUNK, 16 * CHUNK)).every((b) => b === 0));
      await write(d, 23 * CHUNK, Uint8Array.of(9));
      d.flush();
      assert.equal((await read(big(store), 23 * CHUNK, 1))[0], 9);
      // Never the other way: the smaller disk doesn't start it over.
      assert.throws(() => disk(store), /bigger disk's/);
      if (whole) break;
      interrupted++;
    }
    assert.ok(interrupted >= 2); // (the entries, the header)
  },

  // A GPT after the disk grew (web/gpt.js).
  async 'the copy of a GPT moves to the end of a bigger disk, and an interrupted move leaves a valid one'() {
    const SECTORS = (N * CHUNK) / 512;
    const table = (last) => {
      const out = new Uint8Array((last + 1) * 512);
      const v = new DataView(out.buffer);
      out.set([0, 2, 0, 0xee, 255, 255, 255], 446 + 1);
      v.setUint32(446 + 8, 1, true);
      v.setUint32(446 + 12, last, true);
      out.set([0x55, 0xaa], 510);
      const entries = new Uint8Array(4 * 128);
      entries.fill(0x77, 0, 48);
      const header = (at, other, entriesAt) => {
        out.set(new TextEncoder().encode('EFI PART'), at);
        v.setUint32(at + 8, 0x10000, true);
        v.setUint32(at + 12, 92, true);
        for (const [o, n] of [[24, at / 512], [32, other], [40, 3], [48, last - 2], [72, entriesAt]]) v.setBigUint64(at + o, BigInt(n), true);
        out.fill(0xab, at + 56, at + 72);
        v.setUint32(at + 80, 4, true);
        v.setUint32(at + 84, 128, true);
        v.setUint32(at + 88, crc32(entries), true);
        v.setUint32(at + 16, crc32(out.subarray(at, at + 92)), true);
      };
      out.set(entries, 2 * 512);
      out.set(entries, (last - 1) * 512);
      header(512, last, 2);
      header(last * 512, 1, last - 1);
      return out;
    };
    assert.equal(crc32(new TextEncoder().encode('123456789')), 0xcbf43926);
    const grown = async (bytes) => {
      const d = new Disk({ base: null, size: 2 * N * CHUNK, chunk_size: CHUNK, chunks: new Array(2 * N).fill(null) }, { verify: false, overlay: new Overlay(new MemoryStore(), CHUNK, 2 * N) });
      await d.write(0, [bytes]);
      return d;
    };
    const last = 2 * SECTORS - 1;
    const want = table(last);
    const d = await grown(table(SECTORS - 1));
    assert.equal(await growGpt(d), true);
    const all = await read(d, 0, d.size);
    assert.deepEqual(all.subarray(0, 3 * 512), want.subarray(0, 3 * 512));
    assert.deepEqual(all.subarray((last - 1) * 512), want.subarray((last - 1) * 512));
    // Once is enough, and nothing is touched without a GPT, or with a damaged one.
    assert.equal(await growGpt(d), false);
    const bad = table(SECTORS - 1);
    bad[512 + 60] ^= 1;
    const entry = table(SECTORS - 1);
    entry[2 * 512] ^= 1;
    for (const bytes of [new Uint8Array(512), bad, entry]) {
      const x = await grown(bytes);
      const before = await read(x, 0, x.size);
      assert.equal(await growGpt(x), false);
      assert.deepEqual(await read(x, 0, x.size), before);
    }
    // Stopped before any of its writes: the first header is the old one or the new one, with its copy in place.
    for (let k = 0; k < 3; k++) {
      const x = await grown(table(SECTORS - 1));
      const real = x.write;
      let left = k;
      x.write = (...args) => {
        if (left-- === 0) throw new Error('crash');
        return real.apply(x, args);
      };
      await assert.rejects(growGpt(x), /crash/);
      const now = await read(x, 0, x.size);
      const copy = Number(new DataView(now.buffer).getBigUint64(512 + 32, true));
      assert.equal(copy, k < 2 ? SECTORS - 1 : last);
      const whole = table(copy);
      assert.deepEqual(now.subarray(copy * 512, copy * 512 + 512), whole.subarray(copy * 512));
      assert.deepEqual(now.subarray(512, 1024), whole.subarray(512, 1024));
      x.write = real;
      assert.equal(await growGpt(x), k < 2);
    }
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
    // Reopened, the overlay is the adopted one, plus the write since once it's flushed.
    assert.deepEqual([...(await read(disk(store), 10, 3))], [1, 2, 3]);
    d.flush();
    const again = disk(store);
    assert.deepEqual([...(await read(again, 10, 3))], [7, 2, 3]);
    assert.throws(() => d.overlay.adopt(new Uint32Array(N).fill(1000)), /fit/);
  },

  async 'discard: chunks covered whole hold no data, partly covered ones get zeros, a flush frees their slots'() {
    const store = new MemoryStore();
    const d = disk(store);
    const o = d.overlay;
    // Chunks 1-6 written (5 is a zero chunk in the image), then chunks 2-5 and parts of 1 and 6
    // made zeros.
    await write(d, CHUNK, new Uint8Array(6 * CHUNK).fill(0x77));
    assert.equal(o.stats().chunks, 6);
    const f = fetches;
    assert.equal(await d.zeroes(2 * CHUNK - 512, 4 * CHUNK + 1024), null);
    assert.equal(fetches, f, 'nothing fetched');
    assert.deepEqual([...(await read(d, 2 * CHUNK - 513, 2))], [0x77, 0]);
    assert.ok((await read(d, 2 * CHUNK, 4 * CHUNK)).every((b) => b === 0));
    assert.deepEqual([...(await read(d, 6 * CHUNK + 511, 2))], [0, 0x77]);
    // 2, 3, 4 marked zero over the image, 5 gone (the image has zeros there).
    assert.deepEqual([o.has(5), o.zero(2), o.zero(4), o.stats().zero, o.stats().chunks], [false, true, true, 3, 2]);
    assert.equal(o.counters.cleared, 4);
    // Their slots wait for the flush (the index on disk could still point to them), then the
    // next writes reuse them.
    const slots = o.nSlots;
    await write(d, 0, new Uint8Array(CHUNK).fill(1));
    assert.equal(o.nSlots, slots + 1);
    d.flush();
    assert.equal(o.usage().free, 4);
    await write(d, 7 * CHUNK, new Uint8Array(CHUNK).fill(2));
    assert.equal(o.nSlots, slots + 1);
    // A part of a zero chunk written: the rest stays zeros.
    await write(d, 3 * CHUNK + 10, Uint8Array.of(5));
    assert.deepEqual([...(await read(d, 3 * CHUNK + 9, 3))], [0, 5, 0]);
    // A partial discard of an image chunk not in the overlay: fetched, copied, zeroed in part.
    const d2 = disk(new MemoryStore());
    await d2.zeroes(512, 512);
    assert.deepEqual([...(await read(d2, 511, 3))], [1, 0, 0]);
    assert.deepEqual([...(await read(d2, 1023, 2))], [0, 1]);
    // Reopened: the same disk; compacted: the data file holds only the chunks in use.
    d.flush();
    const again = disk(store);
    assert.ok((await read(again, 4 * CHUNK, 2 * CHUNK - 512)).every((b) => b === 0));
    assert.deepEqual([...(await read(again, 3 * CHUNK + 9, 3))], [0, 5, 0]);
    assert.deepEqual([...(await read(again, 6 * CHUNK + 511, 2))], [0, 0x77]);
    await again.overlay.compact(async () => []);
    assert.equal(store.size('data'), 5 * CHUNK); // chunks 0, 1, 3, 6, 7
    assert.equal(again.overlay.usage().free, 0);
    assert.deepEqual([...(await read(again, 7 * CHUNK, 1))], [2]);
  },

  async 'discard after a freeze: the snapshot keeps its chunks, adopt brings them back'() {
    const store = new MemoryStore();
    const d = disk(store);
    await write(d, 0, new Uint8Array(2 * CHUNK).fill(9));
    const frozen = d.overlay.freeze();
    await d.zeroes(0, 2 * CHUNK);
    assert.ok((await read(d, 0, 2 * CHUNK)).every((b) => b === 0));
    d.flush();
    assert.equal(d.overlay.usage().free, 0, 'the snapshot\'s slots stay');
    const live = d.overlay.slots.slice();
    d.overlay.adopt(frozen);
    assert.ok((await read(d, 0, 2 * CHUNK)).every((b) => b === 9));
    d.overlay.adopt(live); // an index with ZERO entries fits
    assert.ok((await read(d, 0, 2 * CHUNK)).every((b) => b === 0));
    d.overlay.done(frozen);
    d.overlay.unpin([frozen, live]);
    assert.equal(d.overlay.usage().free, 0);
    d.overlay.unpin([live]);
    assert.equal(d.overlay.usage().free, 2);
  },

  async 'ordered: a discard and a write zeroes complete in order with the reads around them'() {
    const engine = new FakeEngine();
    const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, RAM_BYTES, { ordered: true });
    const c = await boundaries(host, engine, [[[1, 0, CHUNK, 0, new Uint8Array(CHUNK).fill(3)], [11, 0, CHUNK, 0x1000], [0, 0, 512, 0x2000],
      [13, 2 * CHUNK + 512, 512, 0x3000], [0, 2 * CHUNK + 512, 512, 0x4000], [0, 2 * CHUNK + 1024, 512, 0x5000]]]);
    assert.deepEqual(c.map((x) => [x.id, x.status]), [[1, 0], [2, 0], [3, 0], [4, 0], [5, 0], [6, 0]]);
    assert.deepEqual(c[2].data, [0, 0, 0, 0]);
    assert.deepEqual(c[4].data, [0, 0, 0, 0]);
    assert.deepEqual(c[5].data, [3, 3, 3, 3]);
  },

  async 'ordered: a read after a write sees it, though the write\'s chunk arrives last'() {
    // The write needs chunks 1 and 2 (2 slow), the read only chunk 1 (all 2s).
    delay = (i) => (i === 2 ? 20 : 1);
    try {
      const run = async (ordered) => {
        const engine = new FakeEngine();
        const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, RAM_BYTES, { ordered });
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
        const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, RAM_BYTES, { ordered: true });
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
    const host = new DiskHost(engine, d, engine.memory, RAM, RAM_BYTES, { ordered: true });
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

  async 'a request outside guest RAM is refused before the disk sees it'() {
    // (The engine refuses these itself, in a snapshot too: this is the second look.)
    for (const kind of [0, 1]) {
      for (const [offset, len] of [[RAM_BYTES, 512], [RAM_BYTES - 511, 512], [2 ** 32 - RAM, 512], [2 ** 60, 512], [0, RAM_BYTES + 1]]) {
        const engine = new FakeEngine();
        const d = { sectors: 1 << 20, read: () => assert.fail('read'), write: () => assert.fail('written') };
        const host = new DiskHost(engine, d, engine.memory, RAM, RAM_BYTES);
        engine.submit(kind, 0, 0, 0);
        const view = new DataView(engine.memory.buffer, 0x100);
        view.setUint32(16, len, true);
        view.setUint32(20, 1, true);
        view.setBigUint64(24, BigInt(offset), true);
        view.setUint32(32, len, true);
        assert.throws(() => host.poll(), /outside the guest's RAM/);
        assert.equal(engine.completed.length, 0);
      }
    }
    // Right up to the end is fine.
    const engine = new FakeEngine();
    const read = [];
    const host = new DiskHost(engine, { sectors: 1, read: (pos, pieces) => void read.push(...pieces) }, engine.memory, RAM, RAM_BYTES);
    engine.submit(0, 0, 512, RAM_BYTES - 512);
    host.poll();
    assert.deepEqual([read[0].byteOffset, read[0].length, engine.completed.length], [(1 << 20) - 512, 512, 1]);
  },

  async 'an outage: the reads wait for the network, no I/O error, and get the right data'() {
    const engine = new FakeEngine();
    const d = disk(new MemoryStore());
    const host = new DiskHost(engine, d, engine.memory, RAM, RAM_BYTES);
    // Every fetch fails for 60 ms (network errors, a proxy's 502 and 503s), then the network is back.
    const real = globalThis.fetch;
    const until = performance.now() + 60;
    let failures = 0;
    globalThis.fetch = async (url) => {
      if (performance.now() >= until) return real(url);
      failures++;
      if (failures % 3 === 0) return { ok: false, status: failures % 2 ? 502 : 503, statusText: 'Bad Gateway' };
      throw new TypeError('Failed to fetch');
    };
    const seen = [];
    const stop = watch((w) => seen.push(w && { what: w.what, count: w.count }));
    try {
      engine.submit(0, 0, 512, 0);
      engine.submit(0, 3 * CHUNK, 1024, 0x1000);
      engine.submit(1, 4 * CHUNK + 512, 512, 0x2000, new Uint8Array(512).fill(7));
      host.poll();
      assert.equal(host.busy, true);
      await new Promise((resolve) => setTimeout(resolve, 20));
      assert.equal(waiting().count, 3, 'three fetches wait');
      assert.match(waiting().error, /^chunk \d \(c\d\): /);
      // The status line: the time first, no hash (a chunk's real one is 32 hex digits).
      assert.equal(waitText({ ...waiting(), error: 'chunk 7 (0123456789abcdef0123456789abcdef): Failed to fetch', since: Date.now() - 25_000 }),
        'waiting for network · 25 s · chunk 7: Failed to fetch · 3 fetches, try ' + (waiting().tries + 1));
      await host.idle();
    } finally {
      globalThis.fetch = real;
      stop();
    }
    assert.deepEqual(engine.completed.map((c) => [c.id, c.status, c.data]).sort((a, b) => a[0] - b[0]),
      [[1, 0, [1, 1, 1, 1]], [2, 0, [4, 4, 4, 4]], [3, 0, [7, 7, 7, 7]]]);
    assert.equal(host.error, null);
    assert.ok(d.counters.retries >= 6, `${d.counters.retries} retries`);
    assert.equal(waiting(), null);
    assert.ok(seen.length > 3 && seen.at(-1) === null, 'the status line heard of the wait and its end');
    assert.deepEqual(await read(d, 4 * CHUNK + 512, 2), Uint8Array.of(7, 7));
  },

  async 'ordered: an outage only delays, the completions are those of a run without one'() {
    const real = globalThis.fetch;
    const runs = [];
    try {
      for (const outage of [0, 30, 50]) {
        const until = performance.now() + outage;
        globalThis.fetch = async (url) => {
          if (performance.now() < until) throw new TypeError('Failed to fetch');
          return real(url);
        };
        const engine = new FakeEngine();
        const host = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, RAM_BYTES, { ordered: true });
        runs.push(await boundaries(host, engine, SCRIPT));
        assert.equal(host.error, null);
      }
    } finally {
      globalThis.fetch = real;
    }
    assert.equal(runs[0].length, 10);
    assert.ok(runs[0].every((c) => c.status === 0));
    for (const r of runs.slice(1)) assert.deepEqual(r, runs[0]);
  },

  async 'a 404 or a chunk with the wrong hash fails at once, fetched once'() {
    const real = globalThis.fetch;
    let calls = 0;
    try {
      globalThis.fetch = async () => {
        calls++;
        return { ok: false, status: 404, statusText: 'Not Found' };
      };
      const t0 = performance.now();
      await assert.rejects(disk(new MemoryStore()).chunk(1), /chunk 1 \(c1\): 404 Not Found/);
      assert.equal(calls, 1);
      // The bytes don't hash to the chunk's name (verify: true): an error, not tried again.
      calls = 0;
      globalThis.fetch = async (url) => {
        calls++;
        return real(url);
      };
      const checked = new Disk(spec(), { verify: true });
      await assert.rejects(checked.chunk(2), /chunk 2: its content hashes to [0-9a-f]+, not c2/);
      assert.equal(calls, 1);
      assert.ok(performance.now() - t0 < 50, 'at once');
    } finally {
      globalThis.fetch = real;
    }
  },

  async 'the direct loader waits out an outage too'() {
    const real = globalThis.fetch;
    let failures = 0;
    globalThis.fetch = async (url) => {
      if (failures++ < 4) throw new TypeError('Failed to fetch');
      return real(url);
    };
    try {
      const d = disk(new MemoryStore());
      const out = new Uint8Array(2);
      assert.equal(d.readNow(CHUNK, 2, out), false);
      await d.settle();
      assert.equal(d.readNow(CHUNK, 2, out), true);
      assert.deepEqual([...out], [2, 2]);
    } finally {
      globalThis.fetch = real;
    }
  },

  async 'retry: offline it waits for the network as long as it takes, online it gives up after its patience'() {
    const navigator = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    let onLine = false;
    Object.defineProperty(globalThis, 'navigator', { get: () => ({ onLine }), configurable: true });
    try {
      // Offline for 100 ms, patience 20 ms: it still waits, and goes at once when the browser
      // says it's online (networkBack: the 'online' event).
      let tries = 0;
      const t0 = performance.now();
      const p = retrying('x', async () => {
        tries++;
        if (!onLine) throw new TypeError('Failed to fetch');
        return 'here';
      }, { patience: 20 });
      await new Promise((resolve) => setTimeout(resolve, 100));
      assert.equal(waiting().offline, true);
      onLine = true;
      networkBack();
      assert.equal(await p, 'here');
      assert.ok(performance.now() - t0 >= 95); // (a 100 ms timer can fire a fraction of a millisecond early)
      assert.ok(tries > 2);
      // Online, a server that stays down: the last error after the patience.
      tries = 0;
      await assert.rejects(retrying('y', async () => {
        tries++;
        throw new TypeError('Failed to fetch');
      }, { patience: 30 }), /Failed to fetch/);
      assert.ok(tries >= 3 && tries < 20, `${tries} tries`);
      // A 404 isn't tried again, a 503 is; anyStatus gives the 404 to `read`.
      let n = 0;
      const real = globalThis.fetch;
      globalThis.fetch = async (url) => {
        n++;
        if (url === '/gone') return { ok: false, status: 404, statusText: 'Not Found' };
        return n < 3 ? { ok: false, status: 503, statusText: 'Service Unavailable' } : { ok: true, status: 200, text: async () => 'ok' };
      };
      try {
        await assert.rejects(fetchRetry('/gone', { patience: BOOT_PATIENCE_MS }), /\/gone: 404 Not Found/);
        assert.equal(n, 1);
        assert.equal(await fetchRetry('/gone', { anyStatus: true, read: (r) => r.ok }), false);
        n = 0;
        assert.equal(await fetchRetry('/up', { read: (r) => r.text() }), 'ok');
        assert.equal(n, 3);
        // What `read` throws other than a network error (bad JSON) isn't tried again.
        n = 10;
        await assert.rejects(fetchRetry('/up', { read: () => JSON.parse('{') }), SyntaxError);
        assert.equal(n, 11);
      } finally {
        globalThis.fetch = real;
      }
    } finally {
      if (navigator) Object.defineProperty(globalThis, 'navigator', navigator);
      else delete globalThis.navigator;
    }
    assert.equal(waiting(), null);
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

  async 'free slots: a resume frees the writes since the snapshot, a deleted snapshot\'s slots are unpinned and reused'() {
    const store = new MemoryStore();
    const o = new Overlay(store, 512, 16);
    const m = new Model(o, store);
    for (let i = 0; i < 4; i++) m.write(i, 1);
    m.take('A');
    for (let i = 0; i < 4; i++) m.write(i, 2); // copies
    assert.equal(o.nSlots, 8);
    m.resume('A');
    assert.equal(o.usage().free, 0, 'the copies stay until the index on disk no longer points to them');
    await o.refresh(m.refs());
    assert.equal(o.usage().free, 4, 'the copies are free');
    m.write(9, 3);
    m.write(0, 3); // A's: copied, into a free slot
    assert.equal(o.nSlots, 8, 'into free slots, no new ones');
    assert.equal(o.counters.reused, 2);
    m.check();
    // A deleted: its slots are the live index's alone, written in place after the refresh.
    m.remove('A');
    assert.equal(o.writable(1), false);
    await o.refresh(m.refs());
    assert.equal(o.writable(1), true);
    assert.equal(o.frozen, 0);
    m.write(1, 4);
    assert.equal(o.nSlots, 8);
    m.check();
    // Reopened: the header's frozen (0 now) says nothing is pinned.
    const again = new Overlay(store, 512, 16);
    assert.equal(again.writable(1), true);
    // A snapshot finished while the snapshots were read: they're read again, its slots stay pinned.
    let calls = 0;
    const racing = async () => {
      const list = await m.refs()();
      if (++calls === 1) m.take('R');
      return list;
    };
    await o.refresh(racing);
    assert.equal(calls, 2);
    assert.equal(o.writable(1), false);
    m.write(1, 5);
    m.check();
  },

  async 'compaction: the slots in use move to the front, the snapshots\' indexes with them, the data file is cut'() {
    const store = new MemoryStore();
    const m = fragmented(store);
    const o = m.o;
    const before = store.size('data');
    m.check();
    const c = await o.compact(m.refs());
    assert.equal(c.error, null);
    m.check();
    assert.equal(o.nSlots, m.used(), 'no free slot left');
    assert.equal(store.size('data'), m.used() * 512);
    assert.ok(store.size('data') < before);
    assert.ok(c.moved > 0 && c.cut > 0);
    assert.equal(o.usage().free, 0);
    // Reopened (the header's frozen covers F's slots), compacted again: nothing to do.
    const again = new Overlay(store, 512, 64);
    m.check(again);
    const c2 = await again.compact(m.refs());
    assert.equal(c2.moved, 0);
    m.o = again;
    m.check();
    // The guest goes on: F's chunks still copy, the live index's own are written in place.
    assert.equal(again.writable(30), false);
    assert.equal(again.writable(50), true);
    m.write(30, 5);
    m.write(50, 5);
    m.check();
  },

  async 'compaction: the guest writing and a snapshot taken between its steps'() {
    const store = new MemoryStore();
    const m = fragmented(store, 512, 256);
    const o = m.o;
    // More to move than one step does.
    // C's slots (deleted) below the live ones that replaced them.
    for (let i = 100; i < 250; i++) m.write(i, 6);
    m.take('C');
    for (let i = 100; i < 250; i++) m.write(i, 7);
    m.remove('C');
    let pauses = 0;
    const pause = async () => {
      pauses++;
      m.write(100 + pauses, 8 + pauses); // in place, or a copy
      m.write(50 + pauses, 8); // a new chunk
      if (pauses === 2) m.take(`D${pauses}`);
      await new Promise((resolve) => setTimeout(resolve, 0));
    };
    const real = performance.now;
    let t = 0;
    performance.now = () => (t += 1); // every step as short as can be: many steps
    try {
      await o.compact(m.refs(), pause);
    } finally {
      performance.now = real;
    }
    assert.ok(pauses > 5);
    m.check();
    await o.compact(m.refs());
    m.check();
    assert.equal(o.nSlots, m.used());
  },

  async 'compaction: the page crashing at any write leaves the live disk and the snapshots whole'() {
    // How many writes a whole compaction makes.
    const counted = new CrashStore(new MemoryStore());
    const m0 = fragmented(counted);
    const start = counted.ops;
    await m0.o.compact(m0.refs());
    const total = counted.ops - start;
    assert.ok(total > 20);
    for (let budget = 0; budget <= total; budget++) {
      const inner = new MemoryStore();
      const store = new CrashStore(inner);
      const m = fragmented(store);
      store.budget = store.ops + budget;
      let crashed = false;
      try {
        await m.o.compact(m.refs());
      } catch (e) {
        assert.equal(e.message, 'crash');
        crashed = true;
      }
      assert.equal(crashed, budget < total, `budget ${budget}`);
      // The page again: the overlay as the store has it.
      const o = new Overlay(inner, 512, 64);
      m.o = o;
      m.files = inner;
      m.check();
      await o.compact(m.refs());
      m.check();
      assert.equal(inner.size('data'), m.used() * 512, `budget ${budget}`);
    }
  },

  async 'a guest at work: the page crashing or the power cut at any write or flush loses only what came after the last flush'() {
    let runs = 0;
    for (let seed = 1; seed <= 4; seed++) {
      const work = async (store) => {
        const guest = new Guest(store, seed);
        let crashed = false;
        try {
          for (let k = 0; k < 60; k++) await guest.step();
        } catch (e) {
          if (e.message !== 'crash') throw e;
          crashed = true;
        }
        return { guest, crashed };
      };
      const whole = new DyingStore();
      // (The overlay's first writes make it: a page that crashes there has no disk to lose.)
      const start = (() => {
        const store = new DyingStore();
        guestDisk(store).flush();
        return store.ops;
      })();
      const { guest } = await work(whole);
      const total = whole.ops;
      assert.ok(total > 100 && guest.d.overlay.compaction.runs > 0, `${total}`);
      for (let budget = start; budget <= total; budget++) {
        const store = new DyingStore(budget);
        const { guest, crashed } = await work(store);
        assert.equal(crashed, budget < total);
        await guest.check(store.left(), `seed ${seed}, budget ${budget}, crash`);
        for (let k = 0; k < 2; k++) await guest.check(store.left(seeded(1000 * seed + 2 * budget + k)), `seed ${seed}, budget ${budget}, power cut ${k}`);
        runs += 3;
      }
    }
    console.log(`     ${runs} crashes and power cuts`);
  },

  async '10 snapshot, write 50 MB, resume, delete cycles: the data file is the live data plus the remaining snapshot\'s'() {
    const CS = 128 << 10;
    const NC = 2048; // 256 MiB
    const per = (50e6 / CS) | 0;
    const run = async (compact) => {
      const store = new MemoryStore();
      const o = new Overlay(store, CS, NC);
      const m = new Model(o, store);
      let v = 0;
      const writes = (from) => {
        v++;
        for (let k = 0; k < per; k++) m.write((from + k) % NC, v);
      };
      writes(0);
      for (let cycle = 1; cycle <= 10; cycle++) {
        m.take(`S${cycle}`);
        writes(cycle * 150); // 50 MB after the snapshot
        m.resume(`S${cycle}`); // gone again
        if (cycle > 1) m.remove(`S${cycle - 1}`);
        writes(cycle * 150 + 200); // 50 MB the resumed guest keeps
        if (compact) await o.compact(m.refs());
      }
      m.check();
      return { size: store.size('data'), used: m.used() * CS };
    };
    const grown = await run(false);
    const compacted = await run(true);
    assert.equal(compacted.size, compacted.used);
    assert.ok(grown.size > 3 * compacted.size, 'without it, the data file only grows');
    console.log(`     data file after 10 cycles: ${(compacted.size / 1e6).toFixed(1)} MB (in use ${(compacted.used / 1e6).toFixed(1)} MB), without compaction ${(grown.size / 1e6).toFixed(1)} MB`);
  },

  'download progress (readProgress): the total from the size given, or an uncompressed Content-Length': async () => {
    const parts = [new Uint8Array(1000).fill(1), new Uint8Array(500).fill(2)];
    const response = (headers) => new Response(new ReadableStream({
      async pull(c) {
        await new Promise((r) => setTimeout(r, 110));
        const p = parts[c.n = (c.n ?? -1) + 1];
        p ? c.enqueue(p) : c.close();
      },
    }), { headers });
    const read = async (headers, size) => {
      const seen = [];
      const bytes = await readProgress((p) => seen.push(p), size)(response(headers));
      assert.equal(bytes.length, 1500);
      assert.deepEqual([bytes[0], bytes[1499]], [1, 2]);
      return seen;
    };
    // Each part reported (100 ms apart), then the end, whose total is what came.
    assert.deepEqual(await read({ 'content-length': '1500' }), [{ loaded: 1000, total: 1500 }, { loaded: 1500, total: 1500 }, { loaded: 1500, total: 1500 }]);
    // Compressed: Content-Length isn't the size; vm.json's size is.
    assert.deepEqual((await read({ 'content-length': '600', 'content-encoding': 'gzip' }))[0], { loaded: 1000, total: null });
    assert.deepEqual((await read({ 'content-length': '600', 'content-encoding': 'gzip' }, 1500))[0], { loaded: 1000, total: 1500 });
    // Encoding hidden (cross-origin): a Content-Length the body outgrows is dropped.
    assert.deepEqual((await read({ 'content-length': '600' }))[0], { loaded: 1000, total: null });
  },
};

Object.assign(tests, {
  async 'the cache stays within its bound and evicts the chunk used longest ago'() {
    const d = new Disk(spec(), { verify: false, cacheBytes: 2 * CHUNK });
    fetches = 0;
    await read(d, 0, 10); // chunk 0
    await read(d, CHUNK, 10); // 1
    await read(d, 0, 10); // 0 again: 1 is now the one used longest ago
    await read(d, 2 * CHUNK, 10); // 2: evicts 1
    assert.equal(fetches, 3);
    assert.ok(d.cached <= 2 * CHUNK);
    assert.equal(d.stats().evictions, 1);
    assert.deepEqual([...d.cache.keys()], [0, 2]);
    assert.equal((await read(d, 0, 1))[0], 1); // still here
    assert.equal(fetches, 3);
    assert.equal((await read(d, CHUNK + 5, 1))[0], 2); // fetched again
    assert.equal(fetches, 4);
  },

  async 'a request over more chunks than the cache holds reads and writes the right bytes'() {
    delay = (i) => (N - i) * 3; // the last chunks come first, evicting the first ones
    try {
      const d = new Disk(spec(), { verify: false, cacheBytes: 1 });
      const all = await read(d, 0, N * CHUNK);
      for (let i = 0; i < N; i++) assert.equal(all[i * CHUNK + 7], i === 5 ? 0 : i + 1, `chunk ${i}`);
      assert.equal(d.cached, 0);
      // A write over parts of chunks 1 to 3: their image bytes come along although none stays cached.
      await write(d, CHUNK + 100, new Uint8Array(2 * CHUNK).fill(0xee));
      // Many reads later (none of it cached), the writes are still there: the overlay isn't the cache.
      for (let k = 0; k < 3; k++) await read(d, 0, N * CHUNK);
      const back = await read(d, CHUNK, 3 * CHUNK);
      assert.equal(back[99], 2);
      assert.equal(back[100], 0xee);
      assert.equal(back[2 * CHUNK + 99], 0xee);
      assert.equal(back[2 * CHUNK + 100], 4);
    } finally {
      delay = () => 0;
    }
  },

  async 'the direct loader\'s hold keeps every chunk until it ends'() {
    const d = new Disk(spec(), { verify: false, cacheBytes: CHUNK });
    d.hold(true);
    const dest = new Uint8Array(4 * CHUNK);
    assert.equal(d.readNow(0, 4 * CHUNK, dest), false);
    await d.settle();
    assert.equal(d.readNow(0, 4 * CHUNK, dest), true);
    assert.equal(dest[3 * CHUNK], 4);
    d.hold(false);
    assert.ok(d.cached <= CHUNK);
  },

  async 'the boot set: the image chunks the guest needs, each once, in order (not zeros, written ones, covered writes)'() {
    const d = disk(new MemoryStore());
    await read(d, 3 * CHUNK, 10);
    await read(d, 0, 2 * CHUNK); // 0 and 1
    await read(d, 3 * CHUNK + 100, 10); // 3 again
    await read(d, 5 * CHUNK, 10); // the zero chunk
    await write(d, 6 * CHUNK, new Uint8Array(CHUNK)); // covers 6: not needed
    await write(d, 7 * CHUNK, new Uint8Array(10)); // 7 needed for the rest of it
    await read(d, 6 * CHUNK, 2 * CHUNK); // in the overlay now
    const dest = new Uint8Array(10);
    d.readNow(2 * CHUNK, 10, dest);
    await d.settle();
    assert.deepEqual(d.bootSet(), { chunks: [[3, 'c3'], [0, 'c0'], [1, 'c1'], [7, 'c7'], [2, 'c2']] });
    assert.equal(d.stats().touched, 5);
  },

  async 'warm: the list fetched ahead, at most 8 at a time, stale entries skipped, the reads then fetch nothing'() {
    const d = disk(new MemoryStore());
    fetches = 0;
    let inFlight = 0;
    let most = 0;
    const real = globalThis.fetch;
    globalThis.fetch = async (url) => {
      most = Math.max(most, ++inFlight);
      await new Promise((resolve) => setTimeout(resolve, 2));
      inFlight--;
      return real(url);
    };
    try {
      await read(d, 4 * CHUNK, 1);
      fetches = 0;
      // 4 is here, 5 is zero (stale: no hash), 2's hash is another one's, 9 isn't a chunk.
      const w = await d.warm([[0, 'c0'], [1, 'c1'], [2, 'cX'], [3, 'c3'], [4, 'c4'], [5, null], [6, 'c6'], [7, 'c7'], [9, 'c9'], 'x']);
      assert.deepEqual({ ...w, ms: 0 }, { listed: 10, stale: 4, here: 1, fetched: 5, failed: 0, ms: 0, done: true });
      assert.equal(fetches, 5);
      assert.ok(most <= 8);
      fetches = 0;
      assert.equal((await read(d, 0, 2 * CHUNK))[CHUNK], 2);
      await read(d, 6 * CHUNK, 2 * CHUNK);
      assert.equal(fetches, 0);
      await read(d, 2 * CHUNK, 1); // the stale entry's chunk: fetched by the read
      assert.equal(fetches, 1);
    } finally {
      globalThis.fetch = real;
    }
  },

  async 'warm: a read of a chunk on its way waits for that fetch; at most half the cache; a 404 is skipped'() {
    const d = new Disk(spec(), { verify: false, cacheBytes: 4 * CHUNK });
    fetches = 0;
    delay = () => 5;
    const real = globalThis.fetch;
    globalThis.fetch = async (url) => (/c1$/.test(url) ? { ok: false, status: 404, statusText: 'Not Found' } : real(url));
    try {
      const warming = d.warm([[0, 'c0'], [1, 'c1'], [2, 'c2'], [3, 'c3'], [4, 'c4'], [6, 'c6'], [7, 'c7']]);
      assert.equal((await read(d, 0, 1))[0], 1);
      const w = await warming;
      // Half of 4 chunks: it stops after 2 fetched (the 404 doesn't count, 8 lanes overshoot by
      // what was already on its way).
      assert.equal(w.failed, 1);
      assert.ok(w.fetched >= 2 && w.fetched + w.failed + w.here <= 7, JSON.stringify(w));
      assert.equal(d.stats().warm.done, true);
    } finally {
      globalThis.fetch = real;
      delay = () => 0;
    }
  },

  async 'the guest\'s disk wait: the time a request was in flight, not counting reads served at once'() {
    const engine = new FakeEngine();
    const d = disk(new MemoryStore());
    const host = new DiskHost(engine, d, engine.memory, RAM, RAM_BYTES);
    delay = () => 20;
    try {
      engine.submit(0, 0, 512, 0);
      engine.submit(0, CHUNK, 512, 0x1000);
      host.poll();
      await host.idle();
      engine.submit(0, 0, 512, 0); // here: no wait
      host.poll();
    } finally {
      delay = () => 0;
    }
    const s = host.stats();
    assert.equal(s.waits, 1);
    assert.ok(s.waitMs >= 15 && s.waitMs < 1000, String(s.waitMs));
  },

  async 'RAM and chunk cache scaled to the device'() {
    // [GB, the demo's 256 MiB, the desktop's 1024, the cache in MiB]
    for (const [gb, demo, desktop, cache] of [[0.25, 128, 128, 16], [0.5, 128, 128, 16], [1, 256, 256, 32], [2, 256, 512, 64],
      [4, 256, 1024, 128], [8, 256, 1024, 256], [32, 256, 1024, 256]]) {
      assert.deepEqual([defaultRam(256, gb), defaultRam(1024, gb), chunkCacheBytes(gb) >> 20], [demo, desktop, cache], `${gb} GB`);
    }
    assert.equal(defaultRam(64, 0.5), 64); // an image asking for less keeps it
    assert.equal(defaultRam(3072, 8), 2048);
    assert.equal(defaultRam(8192, 32), 3072); // a default never needs engine64
    // The warning: more than half of the device's memory.
    assert.equal(ramWarning('4096', 8, true), '');
    assert.match(ramWarning('6144', 8, true), /6144 MiB of RAM is more than half of this device's memory \(8 GB/);
    assert.match(ramWarning('6144', 8, false), /doesn't say how much memory/);
    assert.equal(ramWarning('', 0.25, true), '');
  },

  async 'the most RAM of each engine fits into its memory, the code maps into the engine\'s part'() {
    assert.deepEqual(MAX_RAM, { 32: 3072, 64: 15360 });
    assert.deepEqual(['', 256, '3072', 3073, '15360'].map(engineFor), ['32', '32', '32', '64', '64']);
    // Every device, 8 vCPUs: at most 65536 pages (4 GiB) in engine32, 262144 (16 GiB) in engine64.
    const most = (ram) => layout(ram * 16, false, 8, true, true, true, true, true, true);
    assert.ok(most(MAX_RAM[32]).pages <= 65536, String(most(MAX_RAM[32]).pages));
    assert.ok(most(MAX_RAM[64]).pages <= 262144, String(most(MAX_RAM[64]).pages));
    assert.ok(layout(7168 * 16, true, 1, true, true, true).pages <= 262144);
    // Past 3 GiB the engine's part grows by the code map: a byte per 4 KiB of RAM, twice in check mode
    // and with the 3D display's window.
    // The display's large pool, for modes above 2560x1600: 128 MiB, only where it's asked for.
    assert.equal(layout(256 * 16, false, 1, false, false, true, false, false, true).pages - layout(256 * 16, false, 1, false, false, true).pages, 2048);
    const engine = (ram, ...rest) => layout(ram * 16, ...rest).enginePages;
    assert.equal(engine(3072, false), engine(256, false));
    assert.equal(engine(12288, false) - engine(3072, false), (9 * 2 ** 30) / 4096 / 65536);
    assert.equal(engine(6144, true) - engine(3072, true), 2 * (3 * 2 ** 30) / 4096 / 65536);
    assert.equal(most(12288).enginePages - most(3072).enginePages, 2 * (9 * 2 ** 30) / 4096 / 65536);
  },

  async "a vm.json's disks: only what an image says of one, never a file of the page's"() {
    const hash = '1daea54566ccf7d93690c7001851470b';
    const disk = { size: 3 * CHUNK, chunk_size: CHUNK, compression: 'deflate-raw', chunks: [hash, null, hash] };
    const other = { size: 131072, chunk_size: 131072, compression: 'none', chunks: [null] };
    assert.deepEqual(imageDisks({ disk, disks: [other] }), [disk, other]);
    assert.deepEqual(imageDisks({ kernel: 'kernel' }), []);
    assert.deepEqual(imageDisks({ disk: null, disks: [other] }), [other]);
    const { compression, ...plain } = other;
    assert.deepEqual(imageDisks({ disk: plain }), [other]);

    // The page's own fields: gone.
    const pack = { pack: 'wasm-vm/fetch-ca.bin', slots: [0, 0, 0], offsets: [0, CHUNK] };
    assert.deepEqual(imageDisks({ disk: { ...disk, ...pack, id: '../..', base: 'https://b/', load: 1 }, disks: [{ ...other, ...pack }] }), [disk, other]);

    // An empty or short hash, which any bytes would match, and anything else that isn't one.
    for (const h of ['', 'ab', hash.toUpperCase(), `${hash}00`, `../${hash}`, `${hash}\n`, 0, undefined, {}, [hash]]) {
      assert.throws(() => imageDisks({ disk, disks: [{ ...disk, chunks: [hash, null, h] }] }), /^Error: its disk 1 has a bad chunk hash$/, JSON.stringify(h));
    }
    for (const chunk_size of [undefined, '4096', 0, -4096, 16, 512, 4096.5, 3 * 4096, 32 << 20, 2 ** 40, NaN]) {
      assert.throws(() => imageDisks({ disk: { ...disk, chunk_size } }), /a bad chunk size/, String(chunk_size));
    }
    for (const size of [undefined, String(disk.size), 0, disk.size + 1, 2 * CHUNK]) assert.throws(() => imageDisks({ disk: { ...disk, size } }), /a size that isn't/);
    assert.throws(() => imageDisks({ disk: { ...disk, size: 0, chunks: [] } }), /a size that isn't/);
    for (const chunks of [undefined, null, hash, { length: 3 }]) assert.throws(() => imageDisks({ disk: { ...disk, chunks } }), /no list of chunks/);
    for (const c of ['gzip', '', null, {}]) assert.throws(() => imageDisks({ disk: { ...disk, compression: c } }), /an unknown compression/);
    assert.throws(() => imageDisks({ disk: 'disk' }), /its disk 0 has/);
    assert.throws(() => imageDisks({ disk, disks: { length: 1 } }), /aren't a list/);
    for (const spec of [null, 'x', 1, []]) assert.throws(() => imageDisks(spec), /not an image's vm.json/);
  },

  async 'reading ahead: 100 chunks in sequence with one request at a time come several at a time'() {
    for (const [base, most] of [['http://image/', 5], ['https://image/', 8]]) {
      const { d, log, peak } = aheadDisk(200, { base });
      for (let i = 0; i < 100; i++) assert.equal((await read(d, i * CHUNK, CHUNK))[0], (i + 1) & 0xff);
      assert.equal(peak(), most);
      const s = d.stats();
      assert.equal(s.fetches + d.fetching.size, log.length);
      assert.equal(log.length, 100 + most); // (those after the last one)
      assert.equal(new Set(log).size, log.length); // each once
      assert.equal(s.ahead, log.length - 2);
      assert.equal(s.aheadUsed, 98);
      assert.equal(s.touched, 100); // the boot set has only what the guest needed
      // The guest reads no more: nothing more is fetched.
      await d.settle();
      await new Promise((resolve) => setTimeout(resolve, 20));
      assert.equal(log.length, 100 + most);
    }
  },

  async 'reading ahead: 2 chunks, then 4, then the most; the guest\'s own first, those ahead of low priority'() {
    const { d, log, low } = aheadDisk(100, { base: 'https://image/' });
    await read(d, 10 * CHUNK, 512);
    await read(d, 10 * CHUNK + 512, CHUNK - 512); // the same chunk: no sequence yet
    assert.deepEqual(log, [10]);
    const second = read(d, 11 * CHUNK, 512);
    assert.deepEqual(log, [10, 11, 12, 13]);
    await second;
    await d.settle();
    await read(d, 12 * CHUNK, 512);
    assert.deepEqual(log.slice(4), [14, 15, 16]);
    await d.settle();
    await read(d, 13 * CHUNK, 512);
    assert.deepEqual(log.slice(7), [17, 18, 19, 20, 21]);
    assert.deepEqual([...low], log.slice(2));
  },

  async 'reading ahead: a read elsewhere starts at once, with a connection to spare on HTTP/1.1'() {
    const { d, peak } = aheadDisk(400);
    let stop = false;
    const file = (async () => {
      for (let i = 0; !stop; i++) await read(d, i * CHUNK, CHUNK);
    })();
    for (let k = 0; k < 15; k++) {
      const p = read(d, (200 + 7 * k) * CHUNK, 512);
      assert.ok(d.fetching.has(200 + 7 * k) && d.fetching.size <= 6, `${d.fetching.size} fetches`);
      await p;
    }
    stop = true;
    await file;
    assert.equal(peak(), 6);
    // Nothing ahead while others (the boot set's) take all the room.
    const { d: w, log } = aheadDisk(100);
    const warm = w.warm(Array.from({ length: 16 }, (_, i) => [40 + i, w.chunks[40 + i]]));
    const p = Promise.all([read(w, 0, 512), read(w, CHUNK, 512)]);
    assert.deepEqual(log.filter((i) => i < 40), [0, 1]);
    await Promise.all([p, warm]);
  },

  async 'reading ahead: two files at once, each has its own'() {
    const { d, log } = aheadDisk(400);
    const file = async (at) => {
      for (let i = 0; i < 50; i++) await read(d, (at + i) * CHUNK, CHUNK);
    };
    // One after the other in turn, and both at the same time.
    for (let i = 0; i < 50; i++) for (const at of [0, 100]) await read(d, (at + i) * CHUNK, CHUNK);
    await Promise.all([file(200), file(300)]);
    await d.settle();
    assert.ok(d.counters.aheadUsed >= 190, `${d.counters.aheadUsed} of 200 read ahead`);
    assert.ok(log.length <= 200 + 4 * 8, `${log.length} fetches`);
  },

  async 'reading ahead: random reads fetch hardly more than they need'() {
    const { d, log } = aheadDisk(800);
    let a = 7;
    const random = () => (a = (Math.imul(a, 1103515245) + 12345) & 0x7fffffff) / 0x80000000;
    for (let k = 0; k < 300; k++) await read(d, Math.floor(random() * (800 * CHUNK - 1024) / 512) * 512, 1024);
    await d.settle();
    assert.ok(log.length <= 1.1 * d.touched.length, `${log.length} fetches for ${d.touched.length} chunks`);
  },

  async 'reading ahead: not past zeros or a written chunk, nor the end; at most a quarter of the cache; a 404 there waits for the guest'() {
    const at = async (n, chunk, options, prepare = () => {}) => {
      const { d, log } = aheadDisk(n, options);
      await prepare(d);
      for (const i of [chunk, chunk + 1, chunk + 2]) await read(d, i * CHUNK, 512);
      await d.settle();
      return log;
    };
    assert.deepEqual(await at(100, 10, { zeros: [14] }), [10, 11, 12, 13]);
    assert.deepEqual(await at(100, 10, {}, (d) => write(d, 14 * CHUNK, new Uint8Array(CHUNK))), [10, 11, 12, 13]);
    assert.deepEqual(await at(14, 10, {}), [10, 11, 12, 13]);
    assert.deepEqual(await at(100, 10, { cacheBytes: 8 * CHUNK }), [10, 11, 12, 13, 14]);
    assert.deepEqual(await at(100, 10, { cacheBytes: 3 * CHUNK }), [10, 11, 12]);
    // Off (check mode), or the chunks come from a file here.
    assert.deepEqual(await at(100, 10, { readAhead: false }), [10, 11, 12]);
    assert.deepEqual(await at(100, 10, { load: async (i) => new Uint8Array(CHUNK).fill(i + 1).buffer }), []);
    const { d, log } = aheadDisk(100, { missing: [13] });
    for (const i of [10, 11, 12]) await read(d, i * CHUNK, 512);
    await d.settle();
    assert.equal(log.filter((i) => i === 13).length, 1);
    await assert.rejects(read(d, 13 * CHUNK, 512), /404/);
    assert.equal((await read(d, 14 * CHUNK, 512))[0], 15);
  },

  async "a disk's chunks come from the pack of a pulled image, no other file of the page's"() {
    const image = `wasm-vm/oci/images/${'0a'.repeat(32)}`;
    assert.equal(packPath(`${image}/chunks`), `${image}/chunks`);
    for (const path of ['wasm-vm/fetch-ca.bin', 'wasm-vm/disks/x/data', `${image}/meta.json`, `${image}/../../../fetch-ca.bin`, `${image}/chunks/`,
      `/${image}/chunks`, `x/${image}/chunks`, `${image}/chunks\n`, 'wasm-vm/oci/images/../chunks', '', undefined, null, [`${image}/chunks`]]) {
      assert.throws(() => packPath(path), { code: 'EACCES' }, String(path));
    }
  },

  async 'the storage is full: requests wait for room, then complete in the order taken'() {
    const store = new SmallStore();
    const engine = new FakeEngine();
    const told = [];
    const host = new DiskHost(engine, disk(store), engine.memory, RAM, RAM_BYTES, { onFull: (m) => told.push(m), onError: (m) => told.push(`error: ${m}`) });
    const a = engine.submit(1, 0, CHUNK, 0, new Uint8Array(CHUNK).fill(0xa0));
    host.poll();
    assert.deepEqual(engine.completed.map((c) => c.id), [a]);
    // No room: a write that covers its chunk, a flush, a write into a chunk still to be fetched, a
    // read, a discard, and one more write that needs no room (it waits for its turn all the same).
    store.room = 0;
    const ids = [engine.submit(1, CHUNK, CHUNK, 0x2000, new Uint8Array(CHUNK).fill(0xb0)), engine.submit(4, 0, 0, 0),
      engine.submit(1, 2 * CHUNK + 512, 512, 0x4000, new Uint8Array(512).fill(0xc0)), engine.submit(0, CHUNK, 512, 0x5000)];
    host.poll();
    ids.push(engine.submit(11, 3 * CHUNK, CHUNK, 0x6000), engine.submit(1, 0, 512, 0x7000, new Uint8Array(512).fill(0xd0)));
    host.poll();
    await new Promise((resolve) => setTimeout(resolve, 10));
    assert.equal(engine.completed.length, 1);
    assert.deepEqual(told, ['No space available for this operation']);
    assert.equal(host.stats().held, 6);
    assert.ok(host.busy);
    // Still none; then for one chunk: up to the write that needs the second.
    assert.equal(await host.retry(), false);
    assert.equal(engine.completed.length, 1);
    store.room = CHUNK;
    const from = store.log.length;
    assert.equal(await host.retry(), false);
    assert.deepEqual(engine.completed.slice(1).map((c) => [c.id, c.status]), [[ids[0], 0], [ids[1], 0]]);
    assert.deepEqual(store.log.slice(from), ['data', 'flush data', 'index', 'flush index']);
    store.room = Infinity;
    assert.equal(await host.retry(), true);
    assert.deepEqual(engine.completed.slice(1).map((c) => [c.id, c.status]), ids.map((id) => [id, 0]));
    assert.equal(engine.completed[4].data[0], 0xb0);
    assert.ok(!host.busy);
    assert.equal(told.length, 1);
    assert.equal(host.stats().error, null);
    // What a page loaded again finds.
    host.disk.flush();
    const again = disk(new MemoryStore(store.files));
    assert.deepEqual([...await read(again, 0, 513)].slice(511), [0xd0, 0xa0]);
    assert.equal((await read(again, CHUNK, 1))[0], 0xb0);
    assert.deepEqual([...await read(again, 2 * CHUNK + 511, 2)], [3, 0xc0]);
    assert.equal((await read(again, 3 * CHUNK, 1))[0], 0);
    // Full again: said again.
    store.room = 0;
    engine.submit(1, 4 * CHUNK, CHUNK, 0, new Uint8Array(CHUNK).fill(1));
    host.poll();
    assert.equal(told.length, 2);
    store.room = Infinity;
    assert.equal(await host.retry(), true);
  },

  async 'the storage is full: a write under way when another is held keeps its place'() {
    const store = new SmallStore();
    const engine = new FakeEngine();
    const host = new DiskHost(engine, disk(store), engine.memory, RAM, RAM_BYTES);
    delay = () => 5;
    store.room = 0;
    const ids = [engine.submit(1, 512, 512, 0, new Uint8Array(512).fill(1)), engine.submit(1, CHUNK, CHUNK, 0x2000, new Uint8Array(CHUNK).fill(2))];
    host.poll();
    assert.equal(host.held.length, 1);
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.deepEqual(host.held.map((r) => r.id), ids);
    store.room = Infinity;
    assert.equal(await host.retry(), true);
    delay = () => 0;
    assert.deepEqual(engine.completed.map((c) => [c.id, c.status]), ids.map((id) => [id, 0]));
  },

  async 'the storage is full: going on with errors, other errors, and check mode'() {
    const store = new SmallStore();
    const engine = new FakeEngine();
    const told = [];
    const options = { onFull: () => told.push('full'), onError: (m) => told.push(m) };
    const host = new DiskHost(engine, disk(store), engine.memory, RAM, RAM_BYTES, options);
    store.room = 0;
    const ids = [engine.submit(1, CHUNK, CHUNK, 0, new Uint8Array(CHUNK).fill(1)), engine.submit(0, CHUNK, 512, 0x2000)];
    host.poll();
    assert.equal(await host.retry(true), true);
    // The write fails, the read doesn't, and finds what was there before the write.
    assert.deepEqual(engine.completed.map((c) => [c.id, c.status, c.data[0]]), [[ids[0], 1, 1], [ids[1], 0, 2]]);
    engine.submit(1, CHUNK, CHUNK, 0, new Uint8Array(CHUNK).fill(1));
    host.poll();
    assert.equal(engine.completed[2].status, 1);
    assert.deepEqual(told, ['full', 'No space available for this operation', 'No space available for this operation']);
    // Another error isn't held.
    const broken = new DiskHost(engine, disk(new MemoryStore()), engine.memory, RAM, RAM_BYTES, options);
    broken.disk.overlay.store.write = () => {
      throw new Error('broken');
    };
    engine.submit(1, 0, CHUNK, 0, new Uint8Array(CHUNK));
    broken.poll();
    assert.equal(engine.completed[3].status, 1);
    assert.equal(told.at(-1), 'broken');
    // Check mode: no waiting for the visitor.
    const checked = new DiskHost(engine, disk(Object.assign(new SmallStore(), { room: 1000 })), engine.memory, RAM, RAM_BYTES, { ...options, ordered: true });
    checked.disk.overlay.store.room = 0;
    engine.submit(1, 0, CHUNK, 0, new Uint8Array(CHUNK));
    checked.poll();
    await checked.idle();
    assert.equal(engine.completed[4].status, 1);
    assert.equal(told.filter((t) => t === 'full').length, 1);
  },

  async 'a request in many pieces: one write for each chunk that has its slot'() {
    const store = new SmallStore();
    const d = disk(store);
    // Chunk 1 in slot 0, chunk 2 in slot 1, chunk 5 in slot 2.
    for (const i of [1, 2, 5]) await write(d, i * CHUNK, new Uint8Array(CHUNK).fill(100 + i));
    let wrote = [];
    const real = store.write;
    store.write = (name, at, src) => {
      wrote.push([name, at, src.length]);
      return real.call(store, name, at, src);
    };
    let v = 0;
    // Pieces of `lens` bytes at `pos`: the writes they make, and the disk's bytes checked.
    const pieces = async (pos, lens) => {
      const before = await read(d, 0, CHUNK * N);
      const all = lens.map((n) => new Uint8Array(n).map(() => (v = (v + 1) % 251)));
      let at = pos;
      for (const p of all) {
        before.set(p, at);
        at += p.length;
      }
      wrote = [];
      await d.write(pos, all);
      assert.deepEqual(await read(d, 0, CHUNK * N), before);
      return wrote;
    };
    // Inside one chunk, the whole of one, and one piece.
    assert.deepEqual(await pieces(CHUNK + 512, [512, 1024, 512]), [['data', 512, 2048]]);
    assert.deepEqual(await pieces(2 * CHUNK, [1024, 1024, 2048]), [['data', CHUNK, CHUNK]]);
    assert.deepEqual(await pieces(2 * CHUNK + 512, [512]), [['data', CHUNK + 512, 512]]);
    // Across two chunks, whose slots follow one another: a write each, also with a piece in both.
    assert.deepEqual(await pieces(2 * CHUNK - 1024, [512, 512, 512, 1024]), [['data', CHUNK - 1024, 1024], ['data', CHUNK, 1536]]);
    assert.deepEqual(await pieces(2 * CHUNK - 1024, [512, 1024, 512]), [['data', CHUNK - 1024, 1024], ['data', CHUNK, 1024]]);
    // From a chunk that has its slot into new ones and back into one: the new ones' slots (3 and 4) in
    // one write each too, a whole one from one piece in its turn.
    assert.deepEqual(await pieces(3 * CHUNK - 1024, [512, 512, CHUNK, 512, 512, CHUNK - 1024, 512, 512]),
      [['data', 2 * CHUNK - 1024, 1024], ['data', 3 * CHUNK, CHUNK], ['data', 2 * CHUNK, 1024], ['data', 4 * CHUNK, CHUNK]]);
  },

  async 'a request in many pieces the store fails: the same answer and the same disk as in one piece'() {
    // Chunks 1 and 2 have their slots, chunk 3 none yet. Write `fail` of the request finds no room.
    const run = async (lens, pos, len, fail, giveUp) => {
      const store = new SmallStore();
      const d = disk(store);
      await write(d, CHUNK, new Uint8Array(2 * CHUNK).fill(100));
      await read(d, 3 * CHUNK, CHUNK);
      d.flush();
      const engine = new FakeEngine();
      const told = [];
      const host = new DiskHost(engine, d, engine.memory, RAM, RAM_BYTES, { onFull: () => told.push('full'), onError: () => told.push('error') });
      const real = store.write;
      let n = 0;
      store.write = (name, at, src) => {
        if (n++ === fail) store.room = -1;
        return real.call(store, name, at, src);
      };
      const id = engine.submit(1, pos, len, 0, Uint8Array.from({ length: len }, (_, k) => k % 249));
      if (lens) engine.cut(id, lens);
      host.poll();
      const files = () => structuredClone([store.files.get('data'), [...d.overlay.slots], d.overlay.nSlots]);
      const failed = [files(), host.held.length, engine.completed.length];
      store.write = real;
      if (!giveUp) store.room = Infinity;
      assert.equal(await host.retry(giveUp), true);
      const now = [files(), engine.completed.map((c) => [c.id, c.status]), await read(d, 0, CHUNK * N)];
      return { failed, now, told, writes: n };
    };
    for (const [pos, len, lens, writes] of [
      [CHUNK + 512, 2048, [512, 1024, 512], 1],
      [2 * CHUNK - 1024, 2048, [512, 512, 512, 512], 2],
      [3 * CHUNK - 1024, 2048, [512, 512, 512, 512], 2],
    ]) {
      for (let fail = 0; fail < writes; fail++) {
        for (const giveUp of [false, true]) {
          const one = await run(null, pos, len, fail, giveUp);
          assert.deepEqual([one.failed[1], one.failed[2], one.now[1], one.told], [1, 0, [[1, giveUp ? 1 : 0]], giveUp ? ['full', 'error'] : ['full']]);
          assert.deepEqual(await run(lens, pos, len, fail, giveUp), one, `${pos} write ${fail} ${giveUp}`);
        }
      }
      assert.equal((await run(lens, pos, len, -1, false)).writes, writes);
    }
  },

  async 'a write without room leaves the disk as it was, and its slot free'() {
    const store = new SmallStore();
    const d = disk(store);
    await write(d, 0, new Uint8Array(CHUNK).fill(1));
    const frozen = d.overlay.freeze();
    d.flush();
    store.room = 0;
    // Chunk 0 (in a snapshot: a new slot), whole or in part, and chunk 1, whole.
    for (const [pos, len] of [[0, CHUNK], [512, 512], [CHUNK, CHUNK], [0, 2 * CHUNK]]) {
      assert.throws(() => d.write(pos, [new Uint8Array(len).fill(9)]), { name: 'QuotaExceededError' }, `${pos}`);
      for (const x of [d, disk(new MemoryStore(structuredClone(store.files)))]) {
        assert.deepEqual([(await read(x, 0, CHUNK)).every((b) => b === 1), (await read(x, CHUNK, CHUNK)).every((b) => b === 2)], [true, true], `${pos}, ${len}`);
      }
    }
    d.overlay.done(frozen);
    // The slots they had taken are the next ones.
    store.room = Infinity;
    await write(d, 0, new Uint8Array(CHUNK).fill(9));
    await write(d, CHUNK, new Uint8Array(CHUNK).fill(8));
    assert.deepEqual([...d.overlay.slots.subarray(0, 2)], [2, 3]);
  },

  async 'the storage is full: a flush that can\'t write the index waits for room too'() {
    const store = new SmallStore();
    const engine = new FakeEngine();
    const told = [];
    const host = new DiskHost(engine, disk(store), engine.memory, RAM, RAM_BYTES, { onFull: (m) => told.push(m), onError: assert.fail });
    store.failIndex = 2;
    const ids = [engine.submit(1, CHUNK, CHUNK, 0, new Uint8Array(CHUNK).fill(5)), engine.submit(4, 0, 0, 0), engine.submit(1, 0, 512, 0x2000, new Uint8Array(512).fill(6))];
    host.poll();
    // The write is done, the flush isn't, and what comes after it waits.
    assert.deepEqual(engine.completed.map((c) => c.id), [ids[0]]);
    assert.equal(told.length, 1);
    assert.equal(await host.retry(), false);
    assert.equal((await read(disk(new MemoryStore(structuredClone(store.files))), CHUNK, 1))[0], 2);
    assert.equal(await host.retry(), true);
    assert.deepEqual(engine.completed.map((c) => [c.id, c.status]), ids.map((id) => [id, 0]));
    assert.equal((await read(disk(store), CHUNK, 1))[0], 5);
  },

  async 'an index entry that couldn\'t be written is with the next flush'() {
    for (const make of [(d) => d.write(0, [new Uint8Array(CHUNK).fill(9)]), (d) => d.zeroes(0, CHUNK)]) {
      const store = new SmallStore();
      const d = disk(store);
      make(d);
      store.failIndex = 1;
      assert.throws(() => d.flush(), { name: 'QuotaExceededError' });
      await write(d, 3 * CHUNK, new Uint8Array(CHUNK).fill(7)); // (another chunk's entry goes with it)
      d.flush();
      const again = disk(new MemoryStore(store.files));
      assert.deepEqual(await read(again, 0, CHUNK), await read(d, 0, CHUNK));
      assert.notEqual((await read(again, 0, 1))[0], 1);
    }
  },

  async 'the warning that the storage runs low: once each time, and again when asked'() {
    assert.equal(lowSpace({ usage: 1e9, quota: 10e9 }), null);
    assert.equal(lowSpace({ usage: 9.6e9, quota: 10e9 }), 4e8);
    assert.equal(lowSpace({ usage: 96e9, quota: 100e9 }), 4e9); // under 5 %
    assert.equal(lowSpace({ usage: 0, quota: 0 }), null);
    const real = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    const every = globalThis.setInterval;
    let tick;
    globalThis.setInterval = (f, ms) => (assert.equal(ms, 60_000), (tick = f));
    let used = 5e9;
    let uses = true;
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { storage: { estimate: async () => ({ usage: used, quota: 10e9 }) } } });
    try {
      const warned = [];
      const look = watchSpace(() => uses, (text) => warned.push(text));
      const count = async (f) => (await f(), warned.length);
      assert.equal(await count(tick), 0);
      used = 9.9e9;
      uses = false;
      assert.equal(await count(tick), 0);
      uses = true;
      assert.equal(await count(tick), 1);
      assert.match(warned[0], /^100 MB of the 10,000 MB/);
      assert.equal(await count(tick), 1);
      assert.equal(await count(look), 2);
      used = 5e9;
      assert.equal(await count(look), 2);
      used = 9.9e9;
      assert.equal(await count(tick), 3);
    } finally {
      globalThis.setInterval = every;
      Object.defineProperty(globalThis, 'navigator', real);
    }
  },
});

// A disk of `n` chunks that reads ahead, each fetch taking 2 ms: `log`, the chunks fetched, in order;
// `low`, those of low priority; `peak()`, the most at a time. `zeros`, `missing` (404): chunks.
function aheadDisk(n, { base = 'http://image/', zeros = [], missing = [], ...options } = {}) {
  const log = [];
  const low = new Set();
  let busy = 0;
  let peak = 0;
  globalThis.fetch = async (url, init) => {
    const i = Number(/chunks\/c(\d+)$/.exec(url)[1]);
    log.push(i);
    if (init?.priority === 'low') low.add(i);
    peak = Math.max(peak, ++busy);
    await new Promise((resolve) => setTimeout(resolve, 2));
    busy--;
    if (missing.includes(i)) return { ok: false, status: 404, statusText: 'Not Found' };
    return { ok: true, arrayBuffer: async () => new Uint8Array(CHUNK).fill(i + 1).buffer };
  };
  const chunks = Array.from({ length: n }, (_, i) => (zeros.includes(i) ? null : `c${i}`));
  const d = new Disk({ base, size: CHUNK * n, chunk_size: CHUNK, chunks }, { verify: false, readAhead: true, ...options });
  return { d, log, low, peak: () => peak };
}

const imageFetch = globalThis.fetch;
let failed = 0;
for (const [name, test] of Object.entries(tests).filter(([n]) => !process.env.ONLY || n.includes(process.env.ONLY))) {
  globalThis.fetch = imageFetch;
  try {
    await test();
    console.log(`ok   ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${name}\n${e.stack}`);
  }
}
const ran = Object.keys(tests).filter((n) => !process.env.ONLY || n.includes(process.env.ONLY)).length;
console.log(`${ran - failed} of ${ran} passed`);
process.exit(failed > 0 ? 1 : 0);
