// A chunked disk (built by `wasm-vm image`): fixed-size chunks named by their content hash, fetched
// lazily over HTTP and kept in memory, with the guest's writes in an overlay on top. Used by vCPU 0's
// worker, which owns the disk: it takes the virtio-blk requests from the engine (DiskHost), moves
// their data between guest RAM and the disk, and completes them.
//
// vm.json's `disk`: { size, chunk_size, compression: 'deflate-raw' | 'none', chunks: [hash | null] }.
// A null chunk is all zeros and isn't stored; the others are at `chunks/<hash>` next to vm.json,
// where <hash> is the start of the SHA-256 of the chunk's (uncompressed) bytes, checked on arrival.
//
// Reads look at the overlay first, then the cache, then fetch. A write copies the chunk into the
// overlay first (fetching it unless the write covers it all), so the overlay holds whole chunks:
// the OPFS overlay of a later stage can store them as they are.

const SECTOR = 512;
const CACHE_BYTES = 1 << 30; // fetched chunks kept in memory (the oldest go first beyond this)

export class Disk {
  // `base`: the URL of the image directory (ending in '/').
  constructor({ base, size, chunk_size: chunkSize, compression = 'none', chunks }, { verify = true } = {}) {
    if (chunks.length * chunkSize !== size) throw new Error(`the disk index has ${chunks.length} chunks of ${chunkSize} bytes for ${size} bytes`);
    Object.assign(this, { base, size, chunkSize, compression, chunks, verify });
    this.cache = new Map(); // chunk index -> Uint8Array (insertion order = age)
    this.cached = 0;
    this.fetching = new Map(); // chunk index -> Promise<Uint8Array>
    this.overlay = new Map(); // chunk index -> Uint8Array (written chunks)
    this.zero = new Uint8Array(chunkSize);
    this.counters = { fetches: 0, fetchedBytes: 0, chunkBytes: 0, reads: 0, readBytes: 0, writes: 0, writtenBytes: 0, fetchMs: 0 };
  }

  get sectors() {
    return this.size / SECTOR;
  }

  // The chunk if it is here (overlay, cache or zero), else null.
  peek(i) {
    const o = this.overlay.get(i);
    if (o) return o;
    if (this.chunks[i] === null) return this.zero;
    return this.cache.get(i) ?? null;
  }

  // The chunk, fetched if needed.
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
    const response = await fetch(`${this.base}chunks/${hash}`);
    if (!response.ok) throw new Error(`chunk ${i} (${hash}): ${response.status} ${response.statusText}`);
    const raw = await response.arrayBuffer();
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
    // Written meanwhile? The overlay wins.
    if (this.overlay.has(i)) return this.overlay.get(i);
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
      if (this.peek(i)) continue;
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

  // Copies [pos, pos + total) into `dests` (Uint8Arrays, in order). Returns null when done, or a
  // Promise that resolves when it is.
  read(pos, dests) {
    const total = dests.reduce((n, d) => n + d.length, 0);
    this.counters.reads++;
    this.counters.readBytes += total;
    if (total === 0) return null;
    const { first, last } = this.span(pos, total);
    const missing = [];
    for (let i = first; i <= last; i++) if (!this.peek(i)) missing.push(this.chunk(i));
    if (missing.length === 0) {
      this.copyOut(pos, dests);
      return null;
    }
    return Promise.all(missing).then(() => this.copyOut(pos, dests));
  }

  copyOut(pos, dests) {
    for (const d of dests) {
      let done = 0;
      while (done < d.length) {
        const i = Math.floor(pos / this.chunkSize);
        const at = pos - i * this.chunkSize;
        const n = Math.min(d.length - done, this.chunkSize - at);
        // A chunk evicted from the cache since it was fetched is fetched again, which can't
        // happen within one request: the cache holds far more than a request.
        d.set(this.peek(i).subarray(at, at + n), done);
        done += n;
        pos += n;
      }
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
      if (this.overlay.has(i)) continue;
      const start = i * this.chunkSize;
      const covered = pos <= start && pos + total >= start + this.chunkSize;
      if (covered) {
        this.overlay.set(i, new Uint8Array(this.chunkSize));
      } else if (!this.peek(i)) {
        missing.push(this.chunk(i));
      }
    }
    const apply = () => this.copyIn(pos, sources, first, last);
    if (missing.length === 0) {
      apply();
      return null;
    }
    return Promise.all(missing).then(apply);
  }

  copyIn(pos, sources, first, last) {
    for (let i = first; i <= last; i++) {
      if (this.overlay.has(i)) continue;
      this.overlay.set(i, this.peek(i).slice());
      const c = this.cache.get(i);
      if (c) {
        this.cache.delete(i);
        this.cached -= c.length;
      }
    }
    for (const s of sources) {
      let done = 0;
      while (done < s.length) {
        const i = Math.floor(pos / this.chunkSize);
        const at = pos - i * this.chunkSize;
        const n = Math.min(s.length - done, this.chunkSize - at);
        this.overlay.get(i).set(s.subarray(done, done + n), at);
        done += n;
        pos += n;
      }
    }
  }

  stats() {
    return { ...this.counters, cachedBytes: this.cached, overlayBytes: this.overlay.size * this.chunkSize, fetching: this.fetching.size };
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
export class DiskHost {
  // vm: vm.js's instance of vCPU 0; ramAddress: where guest RAM starts in the memory. The disk
  // goes into the next virtio-mmio slot.
  constructor(vm, disk, memory, ramAddress) {
    Object.assign(this, { vm, disk, memory, ramAddress });
    this.inFlight = 0;
    this.error = null;
    this.waiters = [];
    this.index = vm.attachDisk(disk.sectors);
  }

  get busy() {
    return this.inFlight > 0;
  }

  // Resolves at the next completion (check mode waits for the disk in WFI this way).
  settled() {
    if (!this.busy) return Promise.resolve();
    return new Promise((resolve) => this.waiters.push(resolve));
  }

  poll() {
    for (let addr; (addr = this.vm.takeDisk(this.index)) !== 0;) this.start(addr);
  }

  start(addr) {
    const view = new DataView(this.memory.buffer, addr, 24);
    const id = view.getUint32(0, true);
    const kind = view.getUint32(4, true);
    const pos = Number(view.getBigUint64(8, true)) * SECTOR;
    const n = view.getUint32(20, true);
    const pieces = [];
    const table = new DataView(this.memory.buffer, addr + 24, 16 * n);
    for (let i = 0; i < n; i++) {
      const offset = Number(table.getBigUint64(16 * i, true));
      const len = table.getUint32(16 * i + 8, true);
      pieces.push(new Uint8Array(this.memory.buffer, this.ramAddress + offset, len));
    }
    let pending = null;
    try {
      if (kind === T_IN) pending = this.disk.read(pos, pieces);
      else if (kind === T_OUT) pending = this.disk.write(pos, pieces);
      else if (kind !== T_FLUSH) throw new Error(`request type ${kind}`);
    } catch (e) {
      return this.fail(id, e);
    }
    if (!pending) return this.vm.completeDisk(this.index, id, S_OK);
    this.inFlight++;
    pending.then(() => this.done(id, S_OK), (e) => this.done(id, S_IOERR, e));
  }

  done(id, status, error) {
    this.inFlight--;
    if (error) this.fail(id, error);
    else this.vm.completeDisk(this.index, id, status);
    for (const w of this.waiters.splice(0)) w();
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
