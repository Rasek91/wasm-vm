// A chunked disk (built by `wasm-vm image`): fixed-size chunks named by their content hash, fetched
// lazily over HTTP and kept in memory, with the guest's writes in a copy-on-write overlay on top
// (`Overlay`: in OPFS, so they survive a reload, or in memory). Used by vCPU 0's worker, which owns
// the disk: it takes the virtio-blk requests from the engine (DiskHost), moves their data between
// guest RAM and the disk, and completes them.
//
// vm.json's `disk`: { size, chunk_size, compression: 'deflate-raw' | 'none', chunks: [hash | null] }.
// A null chunk is all zeros and isn't stored; the others are at `chunks/<hash>` next to vm.json,
// where <hash> is the start of the SHA-256 of the chunk's (uncompressed) bytes, checked on arrival.
// Or they come from `load(i)` (the page's OCI pull keeps its disks' chunks in OPFS: worker.js).
// A fetch that fails for a reason that can pass (the network gone, a server error) is tried again
// until it gets through (retry.js): the guest's request waits meanwhile, it doesn't get an I/O
// error. A 404, or a chunk whose hash isn't its name, is an I/O error at once.
//
// A discard or write zeroes (`zeroes`) makes its range read as zeros: the chunks it covers whole
// hold no data from then on (the overlay drops them, or marks them zero where the image's chunk
// isn't), the ones it covers in part get zeros written like a write's.
//
// Reads look at the overlay first, then the cache, then fetch. A write puts the whole chunk into the
// overlay first (fetching it unless the write covers it all), so the overlay holds whole chunks.
//
// The cache: the image's chunks fetched lately, in memory, up to `cacheBytes` (device.js scales it
// to the device: 16 to 256 MiB); beyond that the one used longest ago goes. The guest keeps what it
// reads in its own page cache anyway, and a chunk fetched again usually comes from the browser's
// HTTP cache (which the browser keeps within its own bounds). The overlay (the guest's writes) is
// never in the cache, so it's never evicted. A read or write waiting for chunks uses the bytes
// its fetches brought even if they were evicted meanwhile, so a cache smaller than what's in
// flight costs fetches, never progress. The direct loader runs its load again until every chunk
// it read is here, so the cache keeps everything while it runs (`hold`).
//
// The boot set: the disk notes the image's chunks the guest reads (and the ones its writes need),
// each the first time, in that order (`touched`, up to RECORD_MAX), which `bootSet` gives as the
// image's boot-chunks.json: { chunks: [[index, hash], ...] } (the site build records it from a boot
// to the prompt: build/site.sh). `warm(list)` fetches such a list's chunks ahead of the guest,
// WARM_PARALLEL at a time, through `chunk` like any read (so the guest's read of one on its way
// waits for that fetch, and one that arrived is in the cache), at most half the cache's bytes; an
// entry whose hash isn't the chunk's now (a list of an older image) is skipped, so a stale list
// costs at most its own download and a missing one nothing.
//
// Reading ahead (`readAhead`; not in check mode, nor from `load`): Linux asks for a file it reads in
// sequence 128 KiB at a time (some new kernels more: the demo's 6.18 up to 8 MiB), so it has one or
// two chunks on their way, whatever the line can carry. Once the guest's reads go on from one chunk to
// the next, the chunks after it are fetched too, through `chunk` as well: 2 the first time, 4 the
// second, then up to `aheadMax`, but none past one that is zeros or in the overlay. The last STREAMS
// such sequences are followed, so files read at the same time don't end each other's. A sequence the
// guest leaves gets no more than it had been given.
// What the guest itself waits for goes first: nothing is fetched ahead while `aheadMax` fetches of
// any kind are under way (the boot set's 8, say). A browser has 6 connections to a server over
// HTTP/1.1: AHEAD_HTTP1 leaves one free for the guest. HTTP/2 has no such limit, but only the
// service worker knows whether a chunk came over it; https:// almost always means it does, and on a
// server where it doesn't, the browser takes the guest's request before the waiting ones of low
// priority.

import { inflate } from './inflate.js';
import { errorCode } from './opfs.js';
import { fetchRetry } from './retry.js';

const SECTOR = 512;
const DEFAULT_CACHE_BYTES = 64 << 20;
const RECORD_MAX = 8192; // the chunks `touched` notes, at most (1 GiB of 128 KiB chunks)
const WARM_PARALLEL = 8; // `warm`'s fetches at a time
const AHEAD_MAX = 8; // the chunks fetched ahead of the guest's reads at a time (at most a quarter of the cache)
const AHEAD_HTTP1 = 5; // the same from an http:// server
const STREAMS = 8; // the sequences followed: the ones read last

// The chunk sizes `wasm-vm image` makes (--chunk-size): powers of two in this range.
const MIN_CHUNK = 4 << 10;
const MAX_CHUNK = 16 << 20;

// The disks of `spec`, a vm.json: its `disk`, then its `disks`. A vm.json may be anybody's (?image=
// takes any URL), so of each disk only the fields above are taken, checked: where the page keeps
// data (`pack`, `slots` and `offsets`, an OCI pull's; `id`, the overlay's) isn't an image's to
// say, nor another `base`. Throws with what's wrong.
export function imageDisks(spec) {
  if (typeof spec !== 'object' || spec === null || Array.isArray(spec)) throw new Error('not an image\'s vm.json');
  if (!Array.isArray(spec.disks ?? [])) throw new Error('its disks aren\'t a list');
  return [spec.disk, ...(spec.disks ?? [])].filter((d) => d).map((d, k) => {
    const { size, chunk_size: chunkSize, compression = 'none', chunks } = d;
    const bad = (what) => new Error(`its disk ${k} has ${what}`);
    if (!(Number.isInteger(chunkSize) && chunkSize >= MIN_CHUNK && chunkSize <= MAX_CHUNK && (chunkSize & (chunkSize - 1)) === 0)) throw bad('a bad chunk size');
    if (!['deflate-raw', 'none'].includes(compression)) throw bad('an unknown compression');
    if (!Array.isArray(chunks)) throw bad('no list of chunks');
    if (chunks.length === 0 || size !== chunks.length * chunkSize) throw bad('a size that isn\'t its chunks\'');
    // (An empty or short hash would fit any bytes.)
    if (!chunks.every((h) => h === null || (typeof h === 'string' && /^[0-9a-f]{32}$/.test(h)))) throw bad('a bad chunk hash');
    return { size, chunk_size: chunkSize, compression, chunks };
  });
}

// The overlay: the disk's written chunks in a store of two files, 'index' and 'data'. The data file
// holds chunk-sized slots (slot k at k * chunkSize); the index is a 64-byte header and then, for
// every chunk of the disk, its slot + 1 (0: not written; ZERO: all zeros, in no slot; a Uint32 each,
// little-endian). An index from before ZERO existed has none: it opens as it is.
//   header: 'wvm-ovl1', version (u32), chunk size, chunks, slots (the data file's), frozen (every
//   slot a snapshot points to is below it), then 16 random bytes naming this overlay (a reset makes
//   a new one, which the snapshots of the old one don't fit).
// A slot is pinned while a snapshot points to it (its disk<k>, snapshot.js), or one being taken
// will: it's never written again. A write to a chunk whose slot isn't pinned goes there; any other
// write copies the chunk into a new slot first (copy on write). A new slot is the lowest free one
// (one that neither the live index nor a snapshot points to), else one more at the end.
//
// The index in the store is behind the one in memory: the pages of it that changed are written by
// `flush` (the guest's FLUSH, the page going away, a while after the last change: DiskHost), all at
// once instead of one by one while the guest waits. `flush` makes the data durable first, then the
// index, so no index in the store ever points to data that isn't. A crash loses what was written
// since the last flush, as on any disk with a write cache (the guest knows it has one:
// VIRTIO_BLK_F_FLUSH). Whatever else reads the index in the store, or may outlive this overlay, finds
// one that is flushed: a snapshot (`freeze`), an import (`seal`), a resume (`adopt`), the compaction,
// and who opens it once the machine is off.
//
// An index of fewer chunks than the disk has now is of before the disk was enlarged (vmdisks.js): it gets
// longer, first the entries (not written), then the header that counts them.
//
// Opened, the slots below `frozen` count as pinned (older pages took every slot below it to be a
// snapshot's, and write none of them) until `compact` hears which snapshots point where: it unpins
// the rest, moves the slots at the end of the data file into the free ones below, rewrites the
// indexes that point to the moved ones, and cuts the data file after the last slot in use. It is
// written so that the page closing or crashing at any point leaves every index pointing to slots
// that hold its chunks:
//   - a slot is written only while no index on disk points to it (a free one, or the copy's
//     destination), and an index points to it only once its data is there (flushed first);
//   - the store is flushed before a slot that an index on disk pointed to is given out again
//     (`refresh`), so the indexes on disk point to it no more;
//   - a moved slot's source stays until every index that pointed to it is rewritten and flushed:
//     an index part rewritten, part not, points to the same bytes either way;
//   - the data file is cut only after that, and only after the last slot any index points to.
//
// A write the store has no room for (the browser's storage is full) throws, and can be made again as
// it was: until it gets through, the index points to what the chunk held before. So does a flush that
// can't write the index: the next one writes all of it that changed.
//
// A chunk made zeros (`clear`) leaves its slot at once; the slot stays pinned until the next flush
// (the index on disk could point to it until then), then it's free like any other.
//
// A store: { read(file, at, dst) -> bytes read, write(file, at, src), size(file), truncate(file,
// size), flush(file), close(), persistent }. MemoryStore below; opfs.js SyncFiles for OPFS (worker.js
// opens it).
const INDEX_MAGIC = 'wvm-ovl1';
const INDEX_VERSION = 1;
export const INDEX_HEADER = 64;
export const ZERO = 0xffffffff; // an index entry: the chunk is all zeros, in no slot
const MOVE_MS = 4; // compact: copies in steps of about this long, each flushed (the guest waits
const MOVE_CHUNKS = 16; // meanwhile), and of at most this many chunks
const INDEX_PAGE = 4096; // the index is written in pages of this many bytes,
const INDEX_GAP = 16; // in one write with unchanged ones between them, up to so many

// An index's header as it's on disk, and back: { chunkSize, nChunks, nSlots, frozen, instance (hex) }.
// Null if it's no index of this version.
export function indexHeader({ chunkSize, nChunks, nSlots, frozen, instance }) {
  const header = new Uint8Array(INDEX_HEADER);
  const view = new DataView(header.buffer);
  header.set(new TextEncoder().encode(INDEX_MAGIC));
  [INDEX_VERSION, chunkSize, nChunks, nSlots, frozen].forEach((v, i) => view.setUint32(8 + 4 * i, v, true));
  header.set(instance.match(/../g).map((b) => parseInt(b, 16)), 28);
  return header;
}
export function readIndexHeader(header) {
  if (header.length < INDEX_HEADER || new TextDecoder().decode(header.subarray(0, 8)) !== INDEX_MAGIC) return null;
  const view = new DataView(header.buffer, header.byteOffset);
  const [version, chunkSize, nChunks, nSlots, frozen] = [0, 1, 2, 3, 4].map((i) => view.getUint32(8 + 4 * i, true));
  return version === INDEX_VERSION ? { chunkSize, nChunks, nSlots, frozen, instance: hex(header.subarray(28, 44)) } : null;
}

export class Overlay {
  constructor(store, chunkSize, nChunks) {
    Object.assign(this, { store, chunkSize, nChunks });
    this.index = new Uint8Array(INDEX_HEADER + 4 * nChunks); // the index file, as `writeIndex` writes it
    this.slots = new Uint32Array(this.index.buffer, INDEX_HEADER);
    this.dirty = new Uint8Array(Math.ceil(this.index.length / INDEX_PAGE)); // per page: the store's is older (1)
    this.late = false; // whether any is
    this.unsynced = false; // the store's index was written since its last flush
    this.header = { written: 0, durable: 0 }; // the slots the store's header counts (durable: at least; 0: not known)
    this.onLate = null; // called when the index changes (`first`: since it was last written)
    this.nSlots = 0;
    this.frozen = 0;
    this.instance = '';
    this.counters = { slotWrites: 0, copies: 0, flushes: 0, reused: 0, cleared: 0, indexWrites: 0 };
    this.released = []; // slots `clear` took chunks out of since the last flush (pinned until it)
    // Per slot: pinned (1), and the chunk the live index has in it (-1: none). Free: neither.
    this.pinned = new Uint8Array(0);
    this.owner = new Int32Array(0);
    this.next = 0; // no free slot below this one
    this.holds = new Set(); // the indexes of the snapshots being taken (freeze, until done)
    this.generation = 0; // counts the changes `refresh` must not miss (pins added, holds let go)
    this.compaction = { runs: 0, active: false, moved: 0, cut: 0, ms: 0, maxStepMs: 0, maxFlushMs: 0, steps: 0, busy: 0, error: null };
    this.compacting = null;
    const bytes = new Uint8Array(INDEX_HEADER);
    const header = store.read('index', 0, bytes) === INDEX_HEADER ? readIndexHeader(bytes) : null;
    if (header?.chunkSize === chunkSize && store.size('index') >= INDEX_HEADER + 4 * header.nChunks) {
      if (header.nChunks > nChunks) throw new Error('the disk overlay is a bigger disk\'s');
      this.nSlots = header.nSlots;
      this.frozen = Math.min(header.frozen, this.nSlots);
      this.instance = header.instance;
      store.read('index', INDEX_HEADER, this.index.subarray(INDEX_HEADER, INDEX_HEADER + 4 * header.nChunks));
      // The slots are written before the index points to them: a slot past nSlots can't be in it.
      if (this.slots.some((s) => s > this.nSlots && s !== ZERO)) throw new Error('the disk overlay\'s index is damaged (#reset discards it)');
      this.grow(this.nSlots);
      this.pinned.fill(1, 0, this.frozen);
      this.slots.forEach((s, i) => inSlot(s) && (this.owner[s - 1] = i));
      if (header.nChunks < nChunks) {
        store.write('index', INDEX_HEADER + 4 * header.nChunks, this.index.subarray(INDEX_HEADER + 4 * header.nChunks));
        store.flush('index');
        this.touchIndex();
        this.writeIndex();
      }
      this.reopened = true;
    } else {
      this.instance = hex(crypto.getRandomValues(new Uint8Array(16)));
      this.dirty.fill(1);
      this.writeIndex();
      this.reopened = false;
    }
  }

  // Room for `n` slots in the per-slot arrays.
  grow(n) {
    if (n <= this.pinned.length) return;
    const cap = Math.max(n, 2 * this.pinned.length, 1024);
    const pinned = new Uint8Array(cap);
    pinned.set(this.pinned);
    const owner = new Int32Array(cap).fill(-1);
    owner.set(this.owner);
    Object.assign(this, { pinned, owner });
  }

  // The header, and chunk `i`'s entry, changed: the next flush writes their pages.
  touchIndex(i = 0) {
    this.dirty[0] = 1;
    this.dirty[Math.floor((INDEX_HEADER + 4 * i) / INDEX_PAGE)] = 1;
    const first = !this.late;
    this.late = true;
    this.onLate?.(first);
  }

  // The index's changed pages, to the store. The data they point to is durable (`flush`). The header,
  // in the first one, goes first, and is durable before a page with an entry past the slots it counted:
  // one that counts more slots than the entries use is fine, the other way round it's damaged.
  writeIndex() {
    const { dirty, header } = this;
    const write = (from, end) => {
      this.store.write('index', from * INDEX_PAGE, this.index.subarray(from * INDEX_PAGE, end * INDEX_PAGE));
      this.counters.indexWrites++;
    };
    this.index.set(indexHeader(this));
    this.unsynced = true;
    let p = 0;
    if (this.nSlots > header.durable && dirty.indexOf(1, 1) > 0) {
      write(0, 1);
      this.store.flush('index');
      header.durable = this.nSlots;
      p = 1;
    }
    for (p = dirty.indexOf(1, p); p >= 0;) {
      let end = p + 1;
      let next = dirty.indexOf(1, end);
      while (next >= 0 && next - end <= INDEX_GAP) {
        end = next + 1;
        next = dirty.indexOf(1, end);
      }
      write(p, end);
      p = next;
    }
    header.written = this.nSlots;
    header.durable = Math.min(header.durable, this.nSlots);
    dirty.fill(0);
    this.late = false;
  }

  has(i) {
    return this.slots[i] !== 0;
  }

  // Whether chunk `i` is here and its slot can be written in place.
  writable(i) {
    const s = this.slots[i];
    return inSlot(s) && this.pinned[s - 1] === 0;
  }

  // Whether chunk `i` is here as zeros (ZERO).
  zero(i) {
    return this.slots[i] === ZERO;
  }

  // Copies [at, at + dst.length) of chunk `i` (which is here) into `dst`.
  read(i, at, dst) {
    if (this.slots[i] === ZERO) return dst.fill(0);
    const n = this.store.read('data', (this.slots[i] - 1) * this.chunkSize + at, dst);
    // Past the end of the data file (a slot given out for a write that covers it): zeros.
    if (n < dst.length) dst.fill(0, n);
  }

  // Copies `src` into chunk `i` (writable) at `at`.
  write(i, at, src) {
    this.store.write('data', (this.slots[i] - 1) * this.chunkSize + at, src);
  }

  isFree(s) {
    return this.pinned[s] === 0 && this.owner[s] < 0;
  }

  // A slot to write: the lowest free one, else a new one at the end.
  take() {
    for (let s = this.next; s < this.nSlots; s++) {
      if (!this.isFree(s)) continue;
      this.next = s + 1;
      this.counters.reused++;
      return s;
    }
    this.grow(this.nSlots + 1);
    this.next = this.nSlots + 1;
    return this.nSlots++;
  }

  // Slot `s` may have become free.
  freed(s) {
    if (this.isFree(s) && s < this.next) this.next = s;
  }

  // Gives chunk `i` a new slot holding `bytes` (a whole chunk; null: the caller writes all of it
  // next), so it's writable.
  put(i, bytes) {
    const slot = this.reserve();
    try {
      if (bytes) this.fill(slot, 0, bytes);
    } catch (e) {
      this.cancel(slot);
      throw e;
    }
    this.commit(i, slot);
  }

  // A slot to `fill`, nobody else's until `commit` makes it chunk `i`'s, or `cancel` lets it go.
  reserve() {
    const slot = this.take();
    this.pinned[slot] = 1;
    return slot;
  }

  fill(slot, at, src) {
    this.store.write('data', slot * this.chunkSize + at, src);
  }

  cancel(slot) {
    this.pinned[slot] = 0;
    this.freed(slot);
  }

  commit(i, slot) {
    this.pinned[slot] = 0;
    const old = this.slots[i];
    if (inSlot(old)) {
      this.counters.copies++;
      this.owner[old - 1] = -1;
      this.freed(old - 1); // (pinned, so not free: that's why the chunk wasn't writable)
    }
    this.counters.slotWrites++;
    this.slots[i] = slot + 1;
    this.owner[slot] = i;
    this.touchIndex(i);
  }

  // Chunk `i` all zeros, in no slot: not here at all if the image's chunk is zeros too
  // (`imageZero`), else ZERO. Returns whether that took it out of a slot (which is free after the
  // next flush).
  clear(i, imageZero) {
    const old = this.slots[i];
    const now = imageZero ? 0 : ZERO;
    if (old === now) return false;
    this.slots[i] = now;
    if (inSlot(old)) {
      const s = old - 1;
      this.owner[s] = -1;
      if (this.pinned[s] === 0) {
        this.pinned[s] = 1;
        this.released.push(s);
      }
      this.counters.cleared++;
    }
    this.touchIndex(i);
    return inSlot(old);
  }

  // What was written so far made durable: the data, then the index that points to it.
  flush() {
    this.counters.flushes++;
    this.store.flush('data');
    if (this.late) this.writeIndex();
    if (this.unsynced) this.store.flush('index');
    this.unsynced = false;
    this.header.durable = this.header.written;
    // No index on disk points to the slots `clear` took chunks out of any more.
    for (const s of this.released.splice(0)) {
      if (this.owner[s] >= 0) continue;
      this.pinned[s] = 0;
      this.freed(s);
    }
  }

  // Pins the slots index `slots` points to.
  pin(slots) {
    for (const s of slots) {
      if (!inSlot(s)) continue;
      this.pinned[s - 1] = 1;
      if (s > this.frozen) this.frozen = s;
    }
    this.generation++;
  }

  // For a snapshot: the index as it is now (a copy), whose slots are pinned. `done(slots)` once the
  // snapshot is written (or failed): from then on `compact` finds it in OPFS (or not).
  freeze() {
    const slots = this.slots.slice();
    this.pin(slots);
    this.touchIndex();
    this.flush();
    this.holds.add(slots);
    return slots;
  }

  done(slots) {
    if (this.holds.delete(slots)) this.generation++;
  }

  // Importing a snapshot: a new slot holding `bytes` (a whole chunk) for no chunk yet, pinned;
  // returns it (+ 1, as in the index). `seal` once they're all in.
  append(bytes) {
    const slot = this.take();
    this.store.write('data', slot * this.chunkSize, bytes);
    this.counters.slotWrites++;
    this.pin([slot + 1]);
    return slot + 1;
  }

  // The appended slots durable (in the index's header too).
  seal() {
    this.touchIndex();
    this.flush();
  }

  // Resuming a snapshot: back to the index `freeze` gave it (its slots pinned), durable when this
  // returns: the page forgets then that it was to go back, and starts on this next time. The slots the live
  // index had stay pinned too, until `refresh` (which flushes first) frees them: given out now, the
  // index on disk could still point to them.
  adopt(slots) {
    if (!this.fits(slots)) throw new Error('the snapshot\'s disk index doesn\'t fit the disk overlay');
    const old = this.slots.slice();
    for (const s of old) if (inSlot(s)) this.owner[s - 1] = -1;
    this.slots.set(slots);
    this.slots.forEach((s, i) => {
      if (inSlot(s)) this.owner[s - 1] = i;
      if (s !== old[i]) this.touchIndex(i);
    });
    this.pin(old);
    this.pin(slots);
    this.touchIndex();
    this.flush();
  }

  // Pins exactly the slots that `refs` (indexes: Uint32Arrays) and the snapshots being taken point
  // to; the others not in the live index are free, once the store is flushed (so no index on disk
  // points to them any more).
  // Whether index `slots` fits this overlay.
  fits(slots) {
    return slots.length === this.nChunks && !slots.some((s) => s > this.nSlots && s !== ZERO);
  }

  unpin(refs) {
    const t = performance.now();
    const pinned = new Uint8Array(this.pinned.length);
    let frozen = 0;
    for (const slots of [...refs, ...this.holds]) {
      if (!this.fits(slots)) throw new Error('a snapshot\'s disk index doesn\'t fit the disk overlay');
      for (const s of slots) {
        if (!inSlot(s)) continue;
        pinned[s - 1] = 1;
        if (s > frozen) frozen = s;
      }
    }
    this.flush();
    this.released = [];
    this.pinned = pinned;
    this.frozen = frozen;
    this.touchIndex();
    this.writeIndex();
    this.next = 0;
    this.compaction.maxStepMs = Math.max(this.compaction.maxStepMs, performance.now() - t);
  }

  // `refs()` (async): every snapshot's index that points into this overlay, [{ slots, save(slots)
  // (async: rewrites it, durable) }], from OPFS. Pins exactly those (`unpin`), unless a snapshot was
  // taken or finished while they were read (then again; null if that keeps happening).
  async refresh(refs) {
    for (let tries = 0; tries < 5; tries++) {
      const generation = this.generation;
      const list = await refs();
      if (generation !== this.generation) continue;
      this.unpin(list.map((r) => r.slots));
      return list;
    }
    return null;
  }

  // Compacts the overlay (above): unpins what no snapshot points to any more, then moves the slots
  // past the ones in use into the free ones below them and cuts the data file. In steps between
  // which the guest goes on (`pause()`: a promise that lets it). One at a time; returns the
  // compaction's counters.
  compact(refs, pause = () => new Promise((resolve) => setTimeout(resolve, 0))) {
    this.compacting ??= this.compactNow(refs, pause).finally(() => (this.compacting = null));
    return this.compacting;
  }

  async compactNow(refs, pause) {
    const c = this.compaction;
    const t0 = performance.now();
    c.runs++;
    c.active = true;
    c.error = null;
    const step = (f) => {
      const t = performance.now();
      const r = f();
      const ms = performance.now() - t;
      c.steps++;
      if (ms > c.maxStepMs) c.maxStepMs = ms;
      return r;
    };
    try {
      const list = await this.refresh(refs);
      if (!list) return c;
      // What to move: the slots in use past the first `used`, into the free ones below.
      const plan = step(() => this.plan());
      const live = plan.filter(([s]) => this.pinned[s] === 0);
      const pinned = plan.filter(([s]) => this.pinned[s] !== 0);
      // The destinations pinned meanwhile, so nothing else takes them.
      for (const [, h] of plan) this.pinned[h] = 1;
      // Live chunks only: copied, the data flushed, then the live index pointed at the copies; the
      // sources stay pinned until the index is flushed.
      for (let k = 0; k < live.length;) {
        k = step(() => {
          const batch = [];
          const t = performance.now();
          for (; k < live.length && batch.length < MOVE_CHUNKS && performance.now() - t < MOVE_MS; k++) {
            const [s, h] = live[k];
            if (this.pinned[s] !== 0 || this.owner[s] < 0) continue; // a snapshot took it meanwhile: stays
            this.copySlot(s, h);
            batch.push([s, h]);
          }
          if (batch.length > 0) this.timedFlush();
          for (const [s, h] of batch) {
            const i = this.owner[s];
            this.slots[i] = h + 1;
            this.owner[h] = i;
            this.owner[s] = -1;
            this.pinned[h] = 0;
            this.pinned[s] = 1;
            this.touchIndex(i);
            c.moved++;
          }
          return k;
        });
        if (k < live.length) await pause();
      }
      // A snapshot's: copied (pinned: they don't change) and flushed, then every index that points
      // to them rewritten (the snapshots' durably), the live one last.
      if (pinned.length > 0) {
        for (let k = 0; k < pinned.length;) {
          k = step(() => {
            const t = performance.now();
            for (let n = 0; k < pinned.length && n < MOVE_CHUNKS && performance.now() - t < MOVE_MS; k++, n++) this.copySlot(...pinned[k]);
            this.timedFlush();
            return k;
          });
          await pause();
        }
        const to = new Map(pinned);
        const moved = (slots) => {
          const out = slots.slice();
          let any = false;
          out.forEach((s, i) => {
            const h = inSlot(s) ? to.get(s - 1) : undefined;
            if (h === undefined) return;
            out[i] = h + 1;
            any = true;
          });
          return any ? out : null;
        };
        for (const r of list) {
          const slots = moved(r.slots);
          if (slots) await r.save(slots);
        }
        step(() => {
          for (const [s, h] of pinned) {
            const i = this.owner[s];
            if (i >= 0) {
              this.slots[i] = h + 1;
              this.owner[h] = i;
              this.owner[s] = -1;
              this.touchIndex(i);
            }
            c.moved++;
          }
        });
      }
      // Now what's pinned again from OPFS (the sources no more), and the data file cut after the
      // last slot in use.
      const again = await this.refresh(refs);
      if (!again) return c;
      step(() => this.cut());
      return c;
    } catch (e) {
      c.error = e.message;
      throw e;
    } finally {
      c.ms += performance.now() - t0;
      c.active = false;
    }
  }

  timedFlush() {
    const t = performance.now();
    this.store.flush('data');
    this.compaction.maxFlushMs = Math.max(this.compaction.maxFlushMs, performance.now() - t);
  }

  copySlot(s, h) {
    const bytes = (this.moveBuffer ??= new Uint8Array(this.chunkSize));
    const n = this.store.read('data', s * this.chunkSize, bytes);
    if (n < bytes.length) bytes.fill(0, n);
    this.store.write('data', h * this.chunkSize, bytes);
  }

  // The moves that would leave the slots in use at the start of the data file: [[from, to]].
  plan() {
    let used = 0;
    for (let s = 0; s < this.nSlots; s++) if (!this.isFree(s)) used++;
    const from = [];
    for (let s = used; s < this.nSlots; s++) if (!this.isFree(s)) from.push(s);
    const to = [];
    for (let s = 0; s < used && to.length < from.length; s++) if (this.isFree(s)) to.push(s);
    return from.map((s, k) => [s, to[k]]);
  }

  // The data file cut after the last slot in use (and after the last there is: a page that crashed left
  // the data of chunks there that no index ever pointed to).
  cut() {
    let end = this.nSlots;
    while (end > 0 && this.isFree(end - 1)) end--;
    if (this.store.size('data') > end * this.chunkSize) this.store.truncate('data', end * this.chunkSize);
    if (end === this.nSlots) return;
    this.compaction.cut += this.nSlots - end;
    this.nSlots = end;
    if (this.next > end) this.next = end;
    this.touchIndex();
    this.flush();
  }

  stats() {
    let chunks = 0;
    let zero = 0;
    for (const s of this.slots) {
      if (s === ZERO) zero++;
      else if (s !== 0) chunks++;
    }
    return { chunks, zero, slots: this.nSlots, frozen: this.frozen, persistent: this.store.persistent, ...this.counters, compaction: { ...this.compaction } };
  }

  // The slots: { live (the live index's), pinned (snapshots'), used (either), free }.
  usage() {
    const u = { live: 0, pinned: 0, used: 0, free: 0 };
    for (let s = 0; s < this.nSlots; s++) {
      if (this.owner[s] >= 0) u.live++;
      if (this.pinned[s] !== 0) u.pinned++;
      if (this.isFree(s)) u.free++;
      else u.used++;
    }
    return u;
  }
}

// `pieces` (Uint8Arrays) one after the other in `buffer`.
function joined(pieces, buffer) {
  let n = 0;
  for (const p of pieces) {
    buffer.set(p, n);
    n += p.length;
  }
  return buffer.subarray(0, n);
}

// Whether index entry `s` points to a slot.
export function inSlot(s) {
  return s !== 0 && s !== ZERO;
}

function hex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

// A store in memory (?overlay=0, no OPFS, and the tests): files of 64 KiB pages. `files`: another
// MemoryStore's (structured-cloned: the machine restarting in a new worker keeps its disks' writes).
const PAGE = 65536;

export class MemoryStore {
  constructor(files = new Map()) {
    this.files = files; // name -> { size, pages: Map<index, Uint8Array> }
    this.persistent = false;
    this.flushes = 0;
  }

  file(name) {
    let f = this.files.get(name);
    if (!f) this.files.set(name, (f = { size: 0, pages: new Map() }));
    return f;
  }

  size(name) {
    return this.files.get(name)?.size ?? 0;
  }

  read(name, at, dst) {
    const f = this.file(name);
    const n = Math.max(0, Math.min(dst.length, f.size - at));
    for (let done = 0; done < n;) {
      const p = Math.floor((at + done) / PAGE);
      const off = (at + done) % PAGE;
      const k = Math.min(n - done, PAGE - off);
      const page = f.pages.get(p);
      if (page) dst.set(page.subarray(off, off + k), done);
      else dst.fill(0, done, done + k);
      done += k;
    }
    return n;
  }

  write(name, at, src) {
    const f = this.file(name);
    for (let done = 0; done < src.length;) {
      const p = Math.floor((at + done) / PAGE);
      const off = (at + done) % PAGE;
      const k = Math.min(src.length - done, PAGE - off);
      let page = f.pages.get(p);
      if (!page) f.pages.set(p, (page = new Uint8Array(PAGE)));
      page.set(src.subarray(done, done + k), off);
      done += k;
    }
    f.size = Math.max(f.size, at + src.length);
    return src.length;
  }

  truncate(name, size) {
    const f = this.file(name);
    for (const p of f.pages.keys()) if (p * PAGE >= size) f.pages.delete(p);
    const last = f.pages.get(Math.floor(size / PAGE));
    if (last) last.fill(0, size % PAGE);
    f.size = size;
  }

  flush() {
    this.flushes++;
  }

  close() {}
}

export class Disk {
  // `base`: the URL of the image directory (ending in '/'); `overlay`: where the writes go (default:
  // in memory).
  // `load(i)`: chunk `i`'s stored bytes (a promise of an ArrayBuffer), instead of fetching them.
  // `cacheBytes`: the most the cache keeps. `readAhead`: fetch ahead of what is read in sequence.
  // `readOnly`: a CD image: nothing is written, and the guest sees its `bytes` (`size` is a multiple of
  // the chunk size), in whole sectors.
  constructor({ base, size, chunk_size: chunkSize, compression = 'none', chunks, readOnly = false, bytes = size },
    { verify = true, overlay = null, load = null, cacheBytes = DEFAULT_CACHE_BYTES, readAhead = false } = {}) {
    if (chunks.length * chunkSize !== size) throw new Error(`the disk index has ${chunks.length} chunks of ${chunkSize} bytes for ${size} bytes`);
    Object.assign(this, { base, size, chunkSize, compression, chunks, readOnly, bytes, verify, load, cacheBytes });
    this.cache = new Map(); // chunk index -> Uint8Array (insertion order: the one used longest ago first)
    this.cached = 0;
    this.holding = false;
    this.fetching = new Map(); // chunk index -> Promise<Uint8Array>
    this.overlay = overlay ?? new Overlay(new MemoryStore(), chunkSize, chunks.length);
    this.zero = new Uint8Array(chunkSize);
    this.counters = { fetches: 0, fetchedBytes: 0, chunkBytes: 0, reads: 0, readBytes: 0, writes: 0, writtenBytes: 0, fetchMs: 0, flushes: 0,
      retries: 0, evictions: 0, ahead: 0, aheadUsed: 0 };
    this.seen = new Uint8Array(chunks.length); // the image's chunks the guest needed (1), in `touched`
    this.touched = [];
    this.warming = null; // `warm`'s counters, once it started
    const most = /^https:/i.test(base) ? AHEAD_MAX : AHEAD_HTTP1;
    this.aheadMax = readAhead && !load ? Math.min(most, Math.floor(cacheBytes / 4 / chunkSize)) : 0;
    this.streams = []; // the sequences the guest reads, the one read last first: { last (chunk), window }
    this.unread = new Set(); // chunks fetched ahead that the guest didn't need yet
  }

  // Notes the image's chunks first...last that the guest needs (`skip(i)`: not those), the first
  // time each (the boot set).
  touch(first, last, skip = () => false) {
    for (let i = first; i <= last && this.touched.length < RECORD_MAX; i++) {
      if (this.seen[i] || this.chunks[i] === null || this.overlay.has(i) || skip(i)) continue;
      this.seen[i] = 1;
      this.touched.push(i);
    }
  }

  // The chunks the guest needed so far, in order, as boot-chunks.json has them.
  bootSet() {
    return { chunks: this.touched.map((i) => [i, this.chunks[i]]) };
  }

  // Fetches the chunks of `list` (boot-chunks.json's `chunks`: [index, hash] each) that aren't here,
  // WARM_PARALLEL at a time, in order, up to half the cache's bytes; resolves when they're in (a
  // failed one is the guest's read's business). Its counters: `warming`.
  async warm(list) {
    const w = (this.warming = { listed: list.length, stale: 0, here: 0, fetched: 0, failed: 0, ms: 0, done: false });
    const t0 = performance.now();
    const todo = [];
    for (const entry of list) {
      const [i, hash] = Array.isArray(entry) ? entry : [];
      if (!(Number.isInteger(i) && i >= 0 && i < this.chunks.length && this.chunks[i] === hash && hash !== null)) w.stale++;
      else if (this.here(i) || this.fetching.has(i)) w.here++;
      else todo.push(i);
    }
    const most = this.cacheBytes / 2;
    let next = 0;
    const lane = async () => {
      while (next < todo.length && w.fetched * this.chunkSize < most) {
        const i = todo[next++];
        if (this.here(i) || this.fetching.has(i)) {
          w.here++;
          continue;
        }
        try {
          await this.chunk(i);
          w.fetched++;
        } catch {
          w.failed++;
        }
      }
    };
    await Promise.all(Array.from({ length: WARM_PARALLEL }, lane));
    w.ms = performance.now() - t0;
    w.done = true;
    return w;
  }

  get sectors() {
    return Math.ceil(this.bytes / SECTOR);
  }

  // Whether chunk `i` is here (overlay, cache or zero).
  here(i) {
    return this.overlay.has(i) || this.chunks[i] === null || this.cache.has(i);
  }

  // The image's chunk `i` (not the overlay's) if it's here (cache or zero), else null. A cached
  // one becomes the one used last.
  peek(i) {
    if (this.chunks[i] === null) return this.zero;
    const c = this.cache.get(i);
    if (!c) return null;
    if (this.last !== i) {
      this.cache.delete(i);
      this.cache.set(i, c);
      this.last = i;
    }
    return c;
  }

  // While `on`, the cache keeps every chunk (the direct loader); after, it's back within its bound.
  hold(on) {
    this.holding = on;
    this.trim();
  }

  // Evicts the chunks used longest ago until the cache is within its bound.
  trim() {
    if (this.holding) return;
    for (const [k, v] of this.cache) {
      if (this.cached <= this.cacheBytes) break;
      this.cache.delete(k);
      this.cached -= v.length;
      this.counters.evictions++;
    }
  }

  // The image's chunk, fetched if needed.
  // `init`: for its fetch().
  chunk(i, init = undefined) {
    const here = this.peek(i);
    if (here) return Promise.resolve(here);
    let p = this.fetching.get(i);
    if (!p) {
      p = this.fetchChunk(i, init).finally(() => {
        this.fetching.delete(i);
        this.fetchAhead();
      });
      this.fetching.set(i, p);
    }
    return p;
  }

  // The guest reads chunks first...last: the sequence that goes on with them, or a new one.
  follow(first, last) {
    for (let i = first; i <= last && this.unread.size > 0; i++) if (this.unread.delete(i)) this.counters.aheadUsed++;
    const k = this.streams.findIndex((s) => first === s.last || first === s.last + 1);
    const s = k < 0 ? { last, window: 0 } : this.streams[k];
    if (k !== 0) {
      if (k > 0) this.streams.splice(k, 1);
      else if (this.streams.length === STREAMS) this.streams.pop();
      this.streams.unshift(s);
    }
    if (last <= s.last) return;
    s.last = last;
    s.window = Math.min(s.window > 0 ? 2 * s.window : 2, this.aheadMax);
    this.fetchAhead();
  }

  // Starts what is to be fetched ahead now, the chunks nearest to what the guest reads first: after a
  // read, and when a fetch is done (it made room).
  fetchAhead() {
    let left = this.streams;
    for (let d = 1; left.length > 0; d++) {
      left = left.filter(({ last, window }) => d <= window && last + d < this.chunks.length && this.chunks[last + d] !== null && !this.overlay.has(last + d));
      for (const { last } of left) {
        if (this.fetching.size >= this.aheadMax) return;
        const i = last + d;
        // (One fetched ahead that the guest didn't read yet isn't fetched so again: it failed, or
        // the cache had no room for it.)
        if (this.cache.has(i) || this.fetching.has(i) || this.unread.has(i)) continue;
        this.counters.ahead++;
        this.unread.add(i);
        this.chunk(i, { priority: 'low' }).catch(() => {}); // (the guest's read finds out again)
      }
    }
  }

  async fetchChunk(i, init) {
    const hash = this.chunks[i];
    const t0 = performance.now();
    let raw;
    if (this.load) {
      raw = await this.load(i);
    } else {
      // A network outage waits (retry.js), a 404 fails at once; the hash below isn't tried again.
      raw = await fetchRetry(`${this.base}chunks/${hash}`, { what: `chunk ${i} (${hash})`, init, onRetry: () => this.counters.retries++ });
    }
    const bytes = this.compression === 'deflate-raw' ? await inflate(raw, this.chunkSize, `chunk ${i} (${hash})`) : new Uint8Array(raw);
    if (bytes.length !== this.chunkSize) throw new Error(`chunk ${i} (${hash}) has ${bytes.length} bytes, not ${this.chunkSize}`);
    if (this.verify) {
      const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
      const hex = Array.from(digest.subarray(0, hash.length / 2), (b) => b.toString(16).padStart(2, '0')).join('');
      if (hex !== hash) throw new Error(`chunk ${i}: its content hashes to ${hex}, not ${hash}`);
    }
    const c = this.counters;
    c.fetches++;
    c.fetchedBytes += raw.byteLength;
    c.chunkBytes += bytes.length;
    c.fetchMs += performance.now() - t0;
    // Written meanwhile? The overlay has it now.
    if (this.overlay.has(i)) return bytes;
    this.cache.set(i, bytes);
    this.last = i;
    this.cached += bytes.length;
    this.trim();
    return bytes;
  }

  // The direct loader's read: copies [pos, pos + len) to `dest` (a Uint8Array, or null to only
  // ask) and returns true if all of it is here; else starts fetching what isn't and returns
  // false (`settle` waits for those fetches).
  readNow(pos, len, dest) {
    if (len === 0) return true;
    if (pos < 0 || pos + len > this.size) return false;
    const { first, last } = this.span(pos, len);
    this.touch(first, last);
    let all = true;
    for (let i = first; i <= last; i++) {
      if (this.here(i)) continue;
      all = false;
      this.chunk(i).catch((e) => (this.loadError = e));
    }
    if (all && dest) this.copyOut(pos, [dest]);
    return all;
  }

  // Resolves when the fetches under way are done; throws if one of them failed.
  async settle() {
    await Promise.allSettled([...this.fetching.values()]);
    if (this.loadError) throw this.loadError;
  }

  // The chunks that [pos, pos + len) touches.
  span(pos, len) {
    const first = Math.floor(pos / this.chunkSize);
    const last = Math.floor((pos + len - 1) / this.chunkSize);
    return { first, last };
  }

  // Calls f(chunk, offset in it, start in the pieces' bytes, length) for [pos, pos + total).
  each(pos, total, f) {
    for (let done = 0; done < total;) {
      const i = Math.floor(pos / this.chunkSize);
      const at = pos - i * this.chunkSize;
      const n = Math.min(total - done, this.chunkSize - at);
      f(i, at, done, n);
      done += n;
      pos += n;
    }
  }

  // Copies [pos, pos + total) into `dests` (Uint8Arrays, in order). Returns null when done, or a
  // Promise that resolves when it is.
  read(pos, dests) {
    const total = dests.reduce((n, d) => n + d.length, 0);
    this.counters.reads++;
    this.counters.readBytes += total;
    if (total === 0) return null;
    const { first, last } = this.span(pos, total);
    this.touch(first, last);
    let some = false;
    for (let i = first; i <= last && !some; i++) some = !this.here(i);
    // (gather starts its fetches at once, before any ahead of them.)
    const gathered = some ? this.gather(first, last, () => false, new Map()).then((got) => this.copyOut(pos, dests, got)) : null;
    if (!some) this.copyOut(pos, dests);
    if (this.aheadMax > 0) this.follow(first, last);
    return gathered;
  }

  // Puts the image's chunks first...last that are neither in the overlay nor `skip(i)` into `got`
  // (chunk index -> bytes), those that aren't here fetched (one here at first but evicted while the
  // others came, then). Resolves to `got`, which keeps them however the cache changes meanwhile.
  async gather(first, last, skip, got) {
    for (;;) {
      const fetches = [];
      for (let i = first; i <= last; i++) {
        if (this.overlay.has(i) || skip(i) || got.has(i)) continue;
        const here = this.peek(i);
        if (here) got.set(i, here);
        else fetches.push(this.chunk(i).then((bytes) => got.set(i, bytes)));
      }
      if (fetches.length === 0) return got;
      await Promise.all(fetches);
    }
  }

  // `got`: chunks gathered for this copy (`gather`), which the cache may have evicted.
  copyOut(pos, dests, got = null) {
    for (const d of dests) {
      this.each(pos, d.length, (i, at, done, n) => {
        const out = d.subarray(done, done + n);
        if (this.overlay.has(i)) this.overlay.read(i, at, out);
        else out.set((got?.get(i) ?? this.peek(i)).subarray(at, at + n));
      });
      pos += d.length;
    }
  }

  // Copies `sources` (Uint8Arrays, in order) to [pos, ...). Returns null when done, or a Promise.
  write(pos, sources) {
    this.checkWritable();
    const total = sources.reduce((n, s) => n + s.length, 0);
    this.counters.writes++;
    this.counters.writtenBytes += total;
    if (total === 0) return null;
    const { first, last } = this.span(pos, total);
    const skip = (i) => this.covered(i, pos, total);
    this.touch(first, last, skip);
    let some = false;
    for (let i = first; i <= last && !some; i++) some = !this.overlay.has(i) && !skip(i) && !this.peek(i);
    if (!some) {
      this.copyIn(pos, sources, total, first, last, null);
      return null;
    }
    return this.gather(first, last, skip, new Map()).then((got) => this.copyIn(pos, sources, total, first, last, got));
  }

  // Starts fetching what a read (or a write: `write`) of [pos, pos + total) needs that isn't here;
  // returns those fetches (promises that never reject: `read`/`write` find out again).
  prefetch(pos, total, write) {
    if (total === 0 || pos < 0 || pos + total > this.size) return [];
    const { first, last } = this.span(pos, total);
    const fetches = [];
    for (let i = first; i <= last; i++) {
      const needed = write ? !this.overlay.has(i) && !this.covered(i, pos, total) && !this.peek(i) : !this.here(i);
      if (needed) fetches.push(this.chunk(i).catch(() => {}));
    }
    return fetches;
  }

  // Whether [pos, pos + total) covers chunk `i`.
  covered(i, pos, total) {
    const start = i * this.chunkSize;
    return pos <= start && pos + total >= start + this.chunkSize;
  }

  // `got`: as copyOut's. Everything it needs is here (or in `got`) when it's called.
  copyIn(pos, sources, total, first, last, got) {
    const o = this.overlay;
    const uncache = (i) => {
      const c = this.cache.get(i);
      if (!c) return;
      this.cache.delete(i);
      this.cached -= c.length;
    };
    // First a new slot for every chunk that isn't writable, and what the chunk holds now (a frozen
    // slot's, or the image's) unless the write covers it. Then the guest's bytes: into the copy in
    // memory, so that a new slot is written once, and is the chunk's once all of it is there (without
    // room for it the chunk keeps what it holds).
    const fresh = new Map(); // chunk index -> { slot, bytes (the whole chunk; null: written already, or none yet) }
    try {
      for (let i = first; i <= last; i++) {
        if (o.writable(i)) continue;
        const f = { slot: o.reserve(), bytes: null };
        fresh.set(i, f);
        if (this.covered(i, pos, total)) continue;
        if (o.has(i)) o.read(i, 0, (f.bytes = new Uint8Array(this.chunkSize)));
        else f.bytes = (got?.get(i) ?? this.peek(i)).slice();
      }
      // Into a chunk that is writable, the pieces of guest memory that follow one another in it go in
      // one write: put together in `joint`, which has room for a chunk.
      let run = null; // { i, at, n, pieces }
      const put = () => {
        if (run) o.write(run.i, run.at, run.pieces.length === 1 ? run.pieces[0] : joined(run.pieces, (this.joint ??= new Uint8Array(this.chunkSize))));
        run = null;
      };
      for (const s of sources) {
        this.each(pos, s.length, (i, at, done, n) => {
          const bytes = s.subarray(done, done + n);
          const f = fresh.get(i);
          if (f || run?.i !== i || at !== run.at + run.n) put();
          if (!f) {
            run ??= { i, at, n: 0, pieces: [] };
            run.pieces.push(bytes);
            run.n += n;
          } else if (n === this.chunkSize) o.fill(f.slot, 0, bytes);
          else (f.bytes ??= new Uint8Array(this.chunkSize)).set(bytes, at);
        });
        pos += s.length;
      }
      put();
      for (const [i, { slot, bytes }] of fresh) {
        if (bytes) o.fill(slot, 0, bytes);
        fresh.delete(i);
        o.commit(i, slot);
        uncache(i);
      }
    } finally {
      for (const { slot } of fresh.values()) o.cancel(slot);
    }
  }

  // (The engine doesn't pass a read-only disk's writes on.)
  checkWritable() {
    if (this.readOnly) throw new Error('the disk is read-only');
  }

  // The guest's DISCARD and WRITE ZEROES: [pos, pos + total) reads as zeros from now on. The chunks
  // it covers whole hold no data (Overlay.clear); zeros are written into the others where they
  // don't read as zeros yet. Returns null when done, or a Promise (a chunk had to be fetched).
  zeroes(pos, total) {
    this.checkWritable();
    const c = this.counters;
    c.zeroes = (c.zeroes ?? 0) + 1;
    c.zeroedBytes = (c.zeroedBytes ?? 0) + total;
    if (total === 0) return null;
    const { first, last } = this.span(pos, total);
    const writes = [];
    for (let i = first; i <= last; i++) {
      const start = i * this.chunkSize;
      if (this.covered(i, pos, total)) {
        if (this.overlay.clear(i, this.chunks[i] === null)) this.onClear?.();
        const cached = this.cache.get(i);
        if (cached && this.chunks[i] !== null) {
          this.cache.delete(i);
          this.cached -= cached.length;
        }
      } else if (!this.overlay.zero(i) && !(this.chunks[i] === null && !this.overlay.has(i))) {
        const from = Math.max(pos, start);
        const end = Math.min(pos + total, start + this.chunkSize);
        writes.push(this.write(from, [this.zero.subarray(0, end - from)]));
      }
    }
    const pending = writes.filter((w) => w);
    if (pending.length === 0) return null;
    // (All of them done before one's error counts: the request may be made again.)
    return Promise.allSettled(pending).then((done) => {
      for (const d of done) if (d.status === 'rejected') throw d.reason;
    });
  }

  // The guest's FLUSH: the writes so far made durable.
  flush() {
    this.counters.flushes++;
    this.overlay.flush();
  }

  stats() {
    return { ...this.counters, cachedBytes: this.cached, cacheBytes: this.cacheBytes, overlay: this.overlay.stats(), fetching: this.fetching.size,
      touched: this.touched.length, warm: this.warming && { ...this.warming } };
  }
}

// virtio-blk request types and statuses (dev/virtio/blk.zig).
const T_IN = 0;
const T_OUT = 1;
const T_FLUSH = 4;
const T_DISCARD = 11;
const T_WRITE_ZEROES = 13;
const S_OK = 0;
const S_IOERR = 1;
const FIRST_DRIVE = 16; // the disk number of the first CD drive's medium (engine/main.zig first_drive)
const INDEX_MS = 250;
const INDEX_MAX_MS = 5000;

// Connects a Disk to the engine on vCPU 0's worker: `poll` after every vm_run takes the requests
// the driver made and starts them; reads and writes the chunks have here complete at once, the
// others when their chunks arrive (in the worker's event loop, between vm_run calls).
//
// A request that fails because the browser's storage is full isn't completed: it's `held`, and so is
// every one after it, while the page pauses the machine and asks for room (`onFull`; worker.js).
// `retry` carries them out in the order they were taken. So the guest sees a slow disk rather than
// I/O errors, which can make ext4 read-only. Any other error completes the request with an I/O
// error, and so does this one in check mode or once the visitor chose to go on with errors (`giveUp`).
//
// The overlay's index, which the guest's flush writes, is also flushed INDEX_MS after its last change
// (INDEX_MAX_MS after the first one, for a guest that keeps writing and never flushes), so that a
// guest at rest has nothing left to lose. Not while a snapshot or a compaction is under way: later.
//
// `ordered` (check mode): the requests one poll takes are carried out one after the other, in the
// order taken, once every chunk any of them needs has arrived (fetched in parallel), and completed
// in that order. So what each request reads doesn't depend on which fetch came first, and the
// worker, which runs the vCPU again only when `idle` resolves, delivers every completion at the
// instruction count where the request was taken (engine/vm/inorder.zig).
export class DiskHost {
  // vm: vm.js's instance of vCPU 0; ramAddress, ramBytes: where guest RAM is in the memory. The
  // disk goes into the next virtio-mmio slot.
  // `drive`: the CD drive it goes into (vm.js attachDrives) instead of a slot of its own, at any time (no request
  // of the drive's last medium is out).
  // `onFull(message)`: the storage is full, the first request held; `onError(message)`: a request
  // completed with an I/O error.
  constructor(vm, disk, memory, ramAddress, ramBytes, { drive = null, ordered = false, onFull = () => {}, onError = () => {}, indexMs = INDEX_MS, indexMaxMs = INDEX_MAX_MS } = {}) {
    Object.assign(this, { vm, disk, drive, memory, ramAddress, ramBytes, ordered, onFull, onError, indexMs, indexMaxMs });
    this.held = []; // requests waiting for room, in the order taken
    this.fullError = null; // what the last try of one said
    this.taken = 0;
    this.giveUp = ordered;
    this.inFlight = 0;
    // How long the guest has had a request waiting for the disk (at least one in flight), in all,
    // and how many times it began to wait.
    this.waitMs = 0;
    this.waits = 0;
    this.since = 0;
    this.error = null;
    this.waiters = [];
    this.batches = Promise.resolve(); // ordered: the batches, one after the other
    this.leaving = false; // the guest's requests stay where they are
    if (drive === null) {
      this.index = vm.attachDisk(disk.sectors, disk.readOnly, disk.serial);
    } else {
      this.index = FIRST_DRIVE + drive;
      // (Whole blocks of a CD, 2048 bytes: what the file has less reads as zeros.)
      if (!vm.changeCd(drive, 4 * Math.ceil(disk.sectors / 4))) throw new Error(`CD drive ${drive + 1} isn't there, or still in use`);
    }
    this.timer = null; // the index's flush to come
    this.firstLate = 0; // when the index changed first since it was last written
    this.lastLate = 0; // ... and last
    this.lateFlushes = 0;
    if (disk.overlay?.store.persistent) disk.overlay.onLate = (first) => this.indexLate(first);
  }

  // The overlay's index changed (`first`: since it was last written).
  indexLate(first) {
    this.lastLate = performance.now();
    if (first) this.firstLate = this.lastLate;
    this.timer ??= setTimeout(() => this.flushLate(), this.indexMs);
  }

  flushLate() {
    this.timer = null;
    const o = this.disk.overlay;
    if (!o.late) return; // (the guest flushed)
    const left = Math.min(this.lastLate + this.indexMs, this.firstLate + this.indexMaxMs) - performance.now();
    if (left > 0 || o.compaction.active || o.holds.size > 0) {
      this.timer = setTimeout(() => this.flushLate(), left > 0 ? left : this.indexMs);
      return;
    }
    try {
      o.flush();
      this.lateFlushes++;
    } catch (e) {
      // (No room for it, say: the guest's own flush will tell.)
      console.warn(`flushing the disk overlay: ${e.message}`);
    }
  }

  // The machine is over: what it wrote made durable (or it throws), the overlay's files closed.
  close() {
    clearTimeout(this.timer);
    this.disk.overlay.onLate = null;
    try {
      this.disk.flush();
    } finally {
      this.disk.overlay.store.close();
    }
  }

  // Takes a CD out of its drive, once what the guest reads from it now is read.
  async takeOut() {
    this.leaving = true;
    await this.idle();
    this.vm.changeCd(this.drive, 0);
  }

  get busy() {
    return this.inFlight > 0;
  }

  // Resolves once every request taken so far is completed.
  idle() {
    if (!this.busy) return Promise.resolve();
    return new Promise((resolve) => this.waiters.push(resolve));
  }

  poll() {
    let batch = null;
    if (this.leaving) return;
    for (let addr; (addr = this.vm.takeDisk(this.index)) !== 0;) {
      if (!this.ordered) this.start(this.request(addr));
      else (batch ??= []).push(this.request(addr));
    }
    if (batch) this.runBatch(batch);
  }

  // The request at `addr` (dev/virtio/blk.zig Request): its id, kind, byte position, length and
  // the pieces of guest RAM its data goes to or comes from. The engine has checked them; what
  // else is in the memory is none of the guest's, so they're checked here once more.
  request(addr) {
    const view = new DataView(this.memory.buffer, addr, 24);
    const n = view.getUint32(20, true);
    const pieces = [];
    const table = new DataView(this.memory.buffer, addr + 24, 16 * n);
    for (let i = 0; i < n; i++) {
      const offset = Number(table.getBigUint64(16 * i, true));
      const len = table.getUint32(16 * i + 8, true);
      if (offset + len > this.ramBytes) throw new Error('a disk request outside the guest\'s RAM');
      pieces.push(new Uint8Array(this.memory.buffer, this.ramAddress + offset, len));
    }
    return { n: this.taken++, id: view.getUint32(0, true), kind: view.getUint32(4, true), pos: Number(view.getBigUint64(8, true)) * SECTOR,
      len: view.getUint32(16, true), pieces };
  }

  // Carries out request `r`: null when it's done, else a promise.
  exec({ kind, pos, len, pieces }) {
    if (kind === T_IN) return this.disk.read(pos, pieces);
    if (kind === T_OUT) return this.disk.write(pos, pieces);
    if (kind === T_FLUSH) return this.disk.flush();
    if (kind === T_DISCARD || kind === T_WRITE_ZEROES) return this.disk.zeroes(pos, len);
    throw new Error(`request type ${kind}`);
  }

  start(r) {
    if (this.held.length > 0) {
      this.more(1);
      this.hold(r);
      return;
    }
    let pending = null;
    try {
      pending = this.exec(r);
    } catch (e) {
      if (!this.full(e)) return this.fail(r.id, e);
      this.more(1);
      this.hold(r, e);
      return;
    }
    if (!pending) return this.vm.completeDisk(this.index, r.id, S_OK);
    this.more(1);
    pending.then(() => this.done(r.id, S_OK), (e) => (this.full(e) ? this.hold(r, e) : this.done(r.id, S_IOERR, e)));
  }

  // Whether error `e` holds its request: no room in the browser's storage.
  full(e) {
    return !this.giveUp && errorCode(e) === 'ENOSPC';
  }

  // Keeps request `r` (counted in flight) until `retry`, in its place among the others.
  hold(r, e = null) {
    const first = this.held.length === 0;
    this.held.push(r);
    this.held.sort((a, b) => a.n - b.n);
    if (e) this.fullError = e.message;
    if (first) this.onFull(e.message);
  }

  // Carries out the held requests in order, as far as there is room now; with `giveUp`, all of
  // them: what still finds none is an I/O error, from now on. Whether none is held any more.
  async retry(giveUp = false) {
    if (giveUp) this.giveUp = true;
    while (this.held.length > 0) {
      const r = this.held[0];
      let error = null;
      try {
        await this.exec(r);
      } catch (e) {
        if (this.full(e)) {
          this.fullError = e.message;
          return false;
        }
        error = e;
      }
      this.held.splice(this.held.indexOf(r), 1);
      this.done(r.id, error ? S_IOERR : S_OK, error);
    }
    return true;
  }

  // `n` more requests in flight.
  more(n) {
    if (this.inFlight === 0 && n > 0) {
      this.since = performance.now();
      this.waits++;
    }
    this.inFlight += n;
  }

  done(id, status, error) {
    this.inFlight--;
    if (error) this.fail(id, error);
    else this.vm.completeDisk(this.index, id, status);
    if (this.busy) return;
    this.waitMs += performance.now() - this.since;
    for (const w of this.waiters.splice(0)) w();
  }

  // Ordered: fetches what the batch needs, then carries its requests out and completes them in
  // order (at once if every chunk is here and no earlier batch is still out).
  runBatch(batch) {
    const fetches = batch.flatMap((r) => (r.kind === T_FLUSH ? [] : this.disk.prefetch(r.pos, r.len, r.kind !== T_IN)));
    const first = this.inFlight === 0 && fetches.length === 0;
    if (first) {
      // Every chunk here: it completes at once, no wait.
      this.since = performance.now();
      this.inFlight += batch.length;
    } else {
      this.more(batch.length);
    }
    if (first) {
      const p = this.execFrom(batch, 0);
      if (p) this.batches = p;
    } else {
      this.batches = this.batches.then(() => Promise.all(fetches)).then(() => this.execFrom(batch, 0));
    }
  }

  // Carries out batch[i...] in order, completing each; a promise if one has to wait (for a chunk
  // evicted from the cache meanwhile, or fetched again after a failure: a 404's I/O error comes in
  // its place, an outage only takes longer).
  execFrom(batch, i) {
    for (; i < batch.length; i++) {
      const r = batch[i];
      let pending;
      try {
        pending = this.exec(r);
      } catch (e) {
        this.done(r.id, S_IOERR, e);
        continue;
      }
      if (pending) {
        const next = i + 1;
        return pending.then(() => this.done(r.id, S_OK), (e) => this.done(r.id, S_IOERR, e)).then(() => this.execFrom(batch, next));
      }
      this.done(r.id, S_OK);
    }
    return undefined;
  }

  fail(id, e) {
    this.error = e.message;
    console.error(`disk: ${e.message}`);
    this.vm.completeDisk(this.index, id, S_IOERR);
    this.onError(e.message);
  }

  stats() {
    const waitMs = this.waitMs + (this.busy ? performance.now() - this.since : 0);
    return { ...this.disk.stats(), inFlight: this.inFlight, waitMs, waits: this.waits, held: this.held.length, lateFlushes: this.lateFlushes, error: this.error };
  }
}
