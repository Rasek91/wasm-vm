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
//
// Reads look at the overlay first, then the cache, then fetch. A write puts the whole chunk into the
// overlay first (fetching it unless the write covers it all), so the overlay holds whole chunks.

const SECTOR = 512;
const CACHE_BYTES = 1 << 30; // fetched chunks kept in memory (the oldest go first beyond this)

// The overlay: the disk's written chunks in a store of two files, 'index' and 'data'. The data file
// holds chunk-sized slots (slot k at k * chunkSize); the index is a 64-byte header and then, for
// every chunk of the disk, its slot + 1 (0: not written, a Uint32 each, little-endian).
//   header: 'wvm-ovl1', version (u32), chunk size, chunks, slots used, frozen (the slots below it
//   belong to snapshots: never written again), then 16 random bytes naming this overlay (a reset
//   makes a new one, which the snapshots of the old one don't fit).
// A write to a chunk whose slot isn't frozen goes there; any other write copies the chunk into a
// new slot first (copy on write). The index is written through as it changes; `flush` makes it all
// durable (the guest's FLUSH, and the page going away). Slots a resume or a deleted snapshot left
// behind aren't reused: the data file only grows (until the overlay is reset).
//
// A store: { read(file, at, dst) -> bytes read, write(file, at, src), size(file), flush(),
// close(), persistent }. MemoryStore below; opfs.js SyncFiles for OPFS (worker.js opens it).
const INDEX_MAGIC = 'wvm-ovl1';
const INDEX_VERSION = 1;
const INDEX_HEADER = 64;

export class Overlay {
  constructor(store, chunkSize, nChunks) {
    Object.assign(this, { store, chunkSize, nChunks });
    this.slots = new Uint32Array(nChunks);
    this.nSlots = 0;
    this.frozen = 0;
    this.instance = '';
    this.counters = { slotWrites: 0, copies: 0, flushes: 0 };
    const header = new Uint8Array(INDEX_HEADER);
    const view = new DataView(header.buffer);
    const fits = store.size('index') === INDEX_HEADER + 4 * nChunks && store.read('index', 0, header) === INDEX_HEADER &&
      new TextDecoder().decode(header.subarray(0, 8)) === INDEX_MAGIC && view.getUint32(8, true) === INDEX_VERSION &&
      view.getUint32(12, true) === chunkSize && view.getUint32(16, true) === nChunks;
    if (fits) {
      this.nSlots = view.getUint32(20, true);
      this.frozen = view.getUint32(24, true);
      this.instance = hex(header.subarray(28, 44));
      store.read('index', INDEX_HEADER, new Uint8Array(this.slots.buffer));
      // The slots are written before the index points to them: a slot past nSlots can't be in it.
      if (this.slots.some((s) => s > this.nSlots)) throw new Error('the disk overlay\'s index is damaged (#reset discards it)');
      this.reopened = true;
    } else {
      this.instance = hex(crypto.getRandomValues(new Uint8Array(16)));
      this.writeIndex();
      this.reopened = false;
    }
  }

  // Index entry `i` (or all of it) and the header, to the store.
  writeIndex(i = -1) {
    const header = new Uint8Array(INDEX_HEADER);
    const view = new DataView(header.buffer);
    header.set(new TextEncoder().encode(INDEX_MAGIC));
    view.setUint32(8, INDEX_VERSION, true);
    view.setUint32(12, this.chunkSize, true);
    view.setUint32(16, this.nChunks, true);
    view.setUint32(20, this.nSlots, true);
    view.setUint32(24, this.frozen, true);
    header.set(this.instance.match(/../g).map((b) => parseInt(b, 16)), 28);
    if (i < 0) {
      this.store.write('index', INDEX_HEADER, new Uint8Array(this.slots.buffer));
    } else {
      this.store.write('index', INDEX_HEADER + 4 * i, new Uint8Array(this.slots.buffer, 4 * i, 4));
    }
    this.store.write('index', 0, header);
  }

  has(i) {
    return this.slots[i] !== 0;
  }

  // Whether chunk `i` is here and its slot can be written in place.
  writable(i) {
    return this.slots[i] !== 0 && this.slots[i] - 1 >= this.frozen;
  }

  // Copies [at, at + dst.length) of chunk `i` (which is here) into `dst`.
  read(i, at, dst) {
    const n = this.store.read('data', (this.slots[i] - 1) * this.chunkSize + at, dst);
    // Past the end of the data file (a slot given out for a write that covers it): zeros.
    if (n < dst.length) dst.fill(0, n);
  }

  // Copies `src` into chunk `i` (writable) at `at`.
  write(i, at, src) {
    this.store.write('data', (this.slots[i] - 1) * this.chunkSize + at, src);
  }

  // Gives chunk `i` a new slot holding `bytes` (a whole chunk; null: the caller writes all of it
  // next), so it's writable.
  put(i, bytes) {
    const slot = this.nSlots++;
    if (bytes) this.store.write('data', slot * this.chunkSize, bytes);
    if (this.slots[i] !== 0) this.counters.copies++;
    this.counters.slotWrites++;
    this.slots[i] = slot + 1;
    this.writeIndex(i);
  }

  flush() {
    this.counters.flushes++;
    this.store.flush();
  }

  // For a snapshot: the index as it is now (a copy), whose slots are never written again.
  freeze() {
    this.frozen = this.nSlots;
    this.writeIndex();
    return this.slots.slice();
  }

  // Importing a snapshot: a new slot holding `bytes` (a whole chunk) for no chunk yet; returns it
  // (+ 1, as in the index). `seal` once they're all in.
  append(bytes) {
    const slot = this.nSlots++;
    this.store.write('data', slot * this.chunkSize, bytes);
    this.counters.slotWrites++;
    return slot + 1;
  }

  // The appended slots frozen (a snapshot's), and durable.
  seal() {
    this.frozen = this.nSlots;
    this.writeIndex();
    this.flush();
  }

  // Resuming a snapshot: back to the index `freeze` gave it.
  adopt(slots) {
    if (slots.length !== this.nChunks || slots.some((s) => s > this.nSlots)) throw new Error('the snapshot\'s disk index doesn\'t fit the disk overlay');
    this.slots.set(slots);
    this.frozen = this.nSlots;
    this.writeIndex();
  }

  stats() {
    let chunks = 0;
    for (const s of this.slots) if (s !== 0) chunks++;
    return { chunks, slots: this.nSlots, frozen: this.frozen, persistent: this.store.persistent, ...this.counters };
  }
}

function hex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

// A store in memory (?overlay=0, no OPFS, and the tests): files of 64 KiB pages.
const PAGE = 65536;

export class MemoryStore {
  constructor() {
    this.files = new Map(); // name -> { size, pages: Map<index, Uint8Array> }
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

  flush() {
    this.flushes++;
  }

  close() {}
}

export class Disk {
  // `base`: the URL of the image directory (ending in '/'); `overlay`: where the writes go (default:
  // in memory).
  // `load(i)`: chunk `i`'s stored bytes (a promise of an ArrayBuffer), instead of fetching them.
  constructor({ base, size, chunk_size: chunkSize, compression = 'none', chunks }, { verify = true, overlay = null, load = null } = {}) {
    if (chunks.length * chunkSize !== size) throw new Error(`the disk index has ${chunks.length} chunks of ${chunkSize} bytes for ${size} bytes`);
    Object.assign(this, { base, size, chunkSize, compression, chunks, verify, load });
    this.cache = new Map(); // chunk index -> Uint8Array (insertion order = age)
    this.cached = 0;
    this.fetching = new Map(); // chunk index -> Promise<Uint8Array>
    this.overlay = overlay ?? new Overlay(new MemoryStore(), chunkSize, chunks.length);
    this.zero = new Uint8Array(chunkSize);
    this.counters = { fetches: 0, fetchedBytes: 0, chunkBytes: 0, reads: 0, readBytes: 0, writes: 0, writtenBytes: 0, fetchMs: 0, flushes: 0 };
  }

  get sectors() {
    return this.size / SECTOR;
  }

  // Whether chunk `i` is here (overlay, cache or zero).
  here(i) {
    return this.overlay.has(i) || this.chunks[i] === null || this.cache.has(i);
  }

  // The image's chunk `i` (not the overlay's) if it's here (cache or zero), else null.
  peek(i) {
    if (this.chunks[i] === null) return this.zero;
    return this.cache.get(i) ?? null;
  }

  // The image's chunk, fetched if needed.
  chunk(i) {
    const here = this.peek(i);
    if (here) return Promise.resolve(here);
    let p = this.fetching.get(i);
    if (!p) {
      p = this.fetchChunk(i).finally(() => this.fetching.delete(i));
      this.fetching.set(i, p);
    }
    return p;
  }

  async fetchChunk(i) {
    const hash = this.chunks[i];
    const t0 = performance.now();
    let raw;
    if (this.load) {
      raw = await this.load(i);
    } else {
      const response = await fetch(`${this.base}chunks/${hash}`);
      if (!response.ok) throw new Error(`chunk ${i} (${hash}): ${response.status} ${response.statusText}`);
      raw = await response.arrayBuffer();
    }
    let bytes = new Uint8Array(raw);
    if (this.compression === 'deflate-raw') {
      const stream = new Blob([raw]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
      bytes = new Uint8Array(await new Response(stream).arrayBuffer());
    }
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
    this.cached += bytes.length;
    for (const [k, v] of this.cache) {
      if (this.cached <= CACHE_BYTES) break;
      this.cache.delete(k);
      this.cached -= v.length;
    }
    return bytes;
  }

  // The direct loader's read: copies [pos, pos + len) to `dest` (a Uint8Array, or null to only
  // ask) and returns true if all of it is here; else starts fetching what isn't and returns
  // false (`settle` waits for those fetches).
  readNow(pos, len, dest) {
    if (len === 0) return true;
    if (pos < 0 || pos + len > this.size) return false;
    const { first, last } = this.span(pos, len);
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
    const missing = [];
    for (let i = first; i <= last; i++) if (!this.here(i)) missing.push(this.chunk(i));
    if (missing.length === 0) {
      this.copyOut(pos, dests);
      return null;
    }
    // A chunk evicted from the cache before the copy is fetched again (only with far more in flight
    // than the cache holds).
    const copy = () => {
      const { first: f, last: l } = this.span(pos, total);
      const again = [];
      for (let i = f; i <= l; i++) if (!this.here(i)) again.push(this.chunk(i));
      if (again.length > 0) return Promise.all(again).then(copy);
      this.copyOut(pos, dests);
      return undefined;
    };
    return Promise.all(missing).then(copy);
  }

  copyOut(pos, dests) {
    for (const d of dests) {
      this.each(pos, d.length, (i, at, done, n) => {
        const out = d.subarray(done, done + n);
        if (this.overlay.has(i)) this.overlay.read(i, at, out);
        else out.set(this.peek(i).subarray(at, at + n));
      });
      pos += d.length;
    }
  }

  // Copies `sources` (Uint8Arrays, in order) to [pos, ...). Returns null when done, or a Promise.
  write(pos, sources) {
    const total = sources.reduce((n, s) => n + s.length, 0);
    this.counters.writes++;
    this.counters.writtenBytes += total;
    if (total === 0) return null;
    const { first, last } = this.span(pos, total);
    const missing = [];
    for (let i = first; i <= last; i++) {
      if (this.overlay.has(i) || this.covered(i, pos, total)) continue;
      if (!this.peek(i)) missing.push(this.chunk(i));
    }
    const apply = () => this.copyIn(pos, sources, total, first, last);
    if (missing.length === 0) {
      apply();
      return null;
    }
    return Promise.all(missing).then(apply);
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

  copyIn(pos, sources, total, first, last) {
    // First every chunk writable: a new slot for one the write covers, else a copy of what the
    // chunk holds now (a frozen slot's, or the image's).
    for (let i = first; i <= last; i++) {
      if (this.overlay.writable(i)) continue;
      if (this.covered(i, pos, total)) {
        this.overlay.put(i, null);
      } else if (this.overlay.has(i)) {
        const bytes = new Uint8Array(this.chunkSize);
        this.overlay.read(i, 0, bytes);
        this.overlay.put(i, bytes);
      } else {
        const base = this.peek(i);
        // Evicted from the cache since it arrived: fetch it again, then start over.
        if (!base) return this.chunk(i).then(() => this.copyIn(pos, sources, total, first, last));
        this.overlay.put(i, base);
      }
      const c = this.cache.get(i);
      if (c) {
        this.cache.delete(i);
        this.cached -= c.length;
      }
    }
    for (const s of sources) {
      this.each(pos, s.length, (i, at, done, n) => this.overlay.write(i, at, s.subarray(done, done + n)));
      pos += s.length;
    }
    return undefined;
  }

  // The guest's FLUSH: the writes so far made durable.
  flush() {
    this.counters.flushes++;
    this.overlay.flush();
  }

  stats() {
    return { ...this.counters, cachedBytes: this.cached, overlay: this.overlay.stats(), fetching: this.fetching.size };
  }
}

// virtio-blk request types and statuses (dev/virtio/blk.zig).
const T_IN = 0;
const T_OUT = 1;
const T_FLUSH = 4;
const S_OK = 0;
const S_IOERR = 1;

// Connects a Disk to the engine on vCPU 0's worker: `poll` after every vm_run takes the requests
// the driver made and starts them; reads and writes the chunks have here complete at once, the
// others when their chunks arrive (in the worker's event loop, between vm_run calls).
//
// `ordered` (check mode): the requests one poll takes are carried out one after the other, in the
// order taken, once every chunk any of them needs has arrived (fetched in parallel), and completed
// in that order. So what each request reads doesn't depend on which fetch came first, and the
// worker, which runs the vCPU again only when `idle` resolves, delivers every completion at the
// instruction count where the request was taken (engine/vm/inorder.zig).
export class DiskHost {
  // vm: vm.js's instance of vCPU 0; ramAddress: where guest RAM starts in the memory. The disk
  // goes into the next virtio-mmio slot.
  constructor(vm, disk, memory, ramAddress, { ordered = false } = {}) {
    Object.assign(this, { vm, disk, memory, ramAddress, ordered });
    this.inFlight = 0;
    this.error = null;
    this.waiters = [];
    this.batches = Promise.resolve(); // ordered: the batches, one after the other
    this.index = vm.attachDisk(disk.sectors);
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
    for (let addr; (addr = this.vm.takeDisk(this.index)) !== 0;) {
      if (!this.ordered) this.start(this.request(addr));
      else (batch ??= []).push(this.request(addr));
    }
    if (batch) this.runBatch(batch);
  }

  // The request at `addr` (dev/virtio/blk.zig Request): its id, kind, byte position, length and
  // the pieces of guest RAM its data goes to or comes from.
  request(addr) {
    const view = new DataView(this.memory.buffer, addr, 24);
    const n = view.getUint32(20, true);
    const pieces = [];
    const table = new DataView(this.memory.buffer, addr + 24, 16 * n);
    for (let i = 0; i < n; i++) {
      const offset = Number(table.getBigUint64(16 * i, true));
      const len = table.getUint32(16 * i + 8, true);
      pieces.push(new Uint8Array(this.memory.buffer, this.ramAddress + offset, len));
    }
    return { id: view.getUint32(0, true), kind: view.getUint32(4, true), pos: Number(view.getBigUint64(8, true)) * SECTOR,
      len: view.getUint32(16, true), pieces };
  }

  // Carries out request `r`: null when it's done, else a promise.
  exec({ kind, pos, pieces }) {
    if (kind === T_IN) return this.disk.read(pos, pieces);
    if (kind === T_OUT) return this.disk.write(pos, pieces);
    if (kind === T_FLUSH) return this.disk.flush();
    throw new Error(`request type ${kind}`);
  }

  start(r) {
    let pending = null;
    try {
      pending = this.exec(r);
    } catch (e) {
      return this.fail(r.id, e);
    }
    if (!pending) return this.vm.completeDisk(this.index, r.id, S_OK);
    this.inFlight++;
    pending.then(() => this.done(r.id, S_OK), (e) => this.done(r.id, S_IOERR, e));
  }

  done(id, status, error) {
    this.inFlight--;
    if (error) this.fail(id, error);
    else this.vm.completeDisk(this.index, id, status);
    if (!this.busy) for (const w of this.waiters.splice(0)) w();
  }

  // Ordered: fetches what the batch needs, then carries its requests out and completes them in
  // order (at once if every chunk is here and no earlier batch is still out).
  runBatch(batch) {
    const fetches = batch.flatMap((r) => (r.kind === T_IN || r.kind === T_OUT ? this.disk.prefetch(r.pos, r.len, r.kind === T_OUT) : []));
    const first = this.inFlight === 0 && fetches.length === 0;
    this.inFlight += batch.length;
    if (first) {
      const p = this.execFrom(batch, 0);
      if (p) this.batches = p;
    } else {
      this.batches = this.batches.then(() => Promise.all(fetches)).then(() => this.execFrom(batch, 0));
    }
  }

  // Carries out batch[i...] in order, completing each; a promise if one has to wait (for a chunk
  // evicted from the cache meanwhile, or fetched again after a failure).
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
  }

  stats() {
    return { ...this.disk.stats(), inFlight: this.inFlight, error: this.error };
  }
}
