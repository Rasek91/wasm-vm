// Snapshots of the running machine in OPFS, and the disk overlays they go with.
//
// OPFS layout (all under wasm-vm/):
//   disks/<disk id>/index, data       a disk's overlay (disk.js Overlay), the disk id being the
//                                     SHA-256 of its index in vm.json (a changed image's disk has
//                                     another id, so a fresh overlay)
//   snapshots/<id>/machine            the engine's snapshot (vm/snapshot.zig): its header and
//                                     sections, then from the header's data offset on the RAM pages
//                                     that aren't zeros and the display pool's units in use, as
//                                     they are (format 1) or compressed in blocks (format 2, pack.js)
//   snapshots/<id>/disk<k>            disk k's overlay index when it was taken (Overlay.freeze)
//   snapshots/<id>/import<k>          an imported snapshot's chunks of disk k (pack.js
//                                     encodeChunks), until its first resume moves them into the
//                                     disk's overlay (and writes disk<k>)
//   snapshots/<id>/meta.json          what it is of: written last, so a snapshot without one is
//                                     unfinished (left out of the list)
// meta.json: { id, created (epoch ms), imageId (hex), image (what the page ran), search (its
// ?query), engine (the SHA-256 of the engine's wasm), mem, smp, ram (MiB), devices: { net, share,
// display }, disks: [{ id, instance }] (the overlay it belongs to; an import's: { id, pending:
// true } until its chunks are in the overlay), nowMs (the page's clock then), bytes (the machine
// file's size), rawBytes (what it would be uncompressed), dataBytes (the data uncompressed),
// pack: { format, blockBytes, blocks, tableOffset } (format 2 only), saveMs (the vCPUs paused for it),
// engineMs, copyMs, copiedBytes, packMs (compressed and written after), openMs, poolMs, workers, imported:
// { name, at } (an import) }.
//
// Compressing and decompressing the data is spread over a pool of workers (Pool, pack-worker.js)
// that read and write the shared memory themselves. Taking a snapshot, they first copy the data
// aside (up to copyBudget()), so the vCPUs go on while it's compressed and written.
//
// The engine checks the rest (vm/snapshot.zig Header): the image id, its own version and layout,
// the memory model, the vCPUs, the RAM and the devices in their slots.
import { opfsDirectory, opfsRemove, SyncFiles } from './opfs.js';

// pack.js, loaded the first time it's needed (the vCPUs' workers and a page that takes no
// snapshot don't).
let P = null;
const pack = async () => (P ??= await import('./pack.js'));

const ROOT = 'wasm-vm';
export const DISKS = `${ROOT}/disks`;
const SNAPSHOTS = `${ROOT}/snapshots`;
const POOL_MAX = 8; // pool workers at most
const POOL_START_MS = 20_000;
const STALL_MS = 60_000; // a block taking this long: the pool is stuck
const INDEX_HEADER = 64; // disk.js Overlay's index header
const HEADER = 64; // vm/snapshot.zig Header: the part read here
const HEADER_MAX = 512; // ... and its most

export async function sha256(data) {
  const bytes = typeof data === 'string' ? new TextEncoder().encode(data) : data;
  return new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
}

export function hex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

export function unhex(text) {
  return Uint8Array.from(text.match(/../g), (b) => parseInt(b, 16));
}

// A disk's overlay id: the SHA-256 of its size, chunk size and chunks (32 hex digits).
export async function diskId({ size, chunk_size: chunkSize, chunks }) {
  return hex(await sha256(JSON.stringify({ size, chunk_size: chunkSize, chunks }))).slice(0, 32);
}

// A new snapshot's id: the time, then random digits (sorts by age).
export function newId() {
  const t = new Date().toISOString().replace(/[-:]/g, '').replace('T', '-').slice(0, 15);
  return `${t}-${hex(crypto.getRandomValues(new Uint8Array(3)))}`;
}

// The finished snapshots (their meta.json), the newest first; only those of image `imageId` (hex)
// if given.
export async function listSnapshots(imageId = null) {
  const out = [];
  let dir;
  try {
    dir = await opfsDirectory(SNAPSHOTS, false);
  } catch {
    return out;
  }
  for await (const [name, handle] of dir.entries()) {
    if (handle.kind !== 'directory') continue;
    try {
      const meta = JSON.parse(await (await (await handle.getFileHandle('meta.json')).getFile()).text());
      if (meta.id === name && (imageId === null || meta.imageId === imageId)) out.push(meta);
    } catch {
      // Unfinished (or being written now).
    }
  }
  return out.sort((a, b) => b.created - a.created || (a.id < b.id ? 1 : -1));
}

export function removeSnapshot(id) {
  if (!/^[\w-]+$/.test(id)) throw new Error(`no snapshot ${id}`);
  return opfsRemove(`${SNAPSHOTS}/${id}`);
}

// #reset: removes the overlays of the disks `diskIds` and the snapshots of image `imageId` (hex).
export async function resetImage(imageId, diskIds) {
  for (const s of await listSnapshots(imageId)) await removeSnapshot(s.id);
  for (const id of diskIds) await opfsRemove(`${DISKS}/${id}`);
}

// Workers that compress and decompress snapshot blocks (pack.js) straight from and into the
// machine's memory, in parallel: as many as the host has cores (at most POOL_MAX).
export class Pool {
  static async start(memory, n = Math.max(1, Math.min(navigator.hardwareConcurrency || 4, POOL_MAX))) {
    await pack();
    const pool = new Pool();
    pool.signal = new Int32Array(new SharedArrayBuffer(4));
    try {
      await Promise.all(Array.from({ length: n }, () => {
        const worker = new Worker(new URL('./pack-worker.js', import.meta.url), { type: 'module' });
        const w = { worker, control: new Int32Array(new SharedArrayBuffer(8)), out: new Uint8Array(new SharedArrayBuffer(P.OUT_BYTES)), block: -1,
          inFlight: 0 };
        pool.workers.push(w);
        return new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error('the snapshot workers didn\'t start')), POOL_START_MS);
          worker.onmessage = ({ data }) => {
            if (data.type !== 'ready') return;
            clearTimeout(timer);
            resolve();
          };
          worker.onerror = (e) => {
            clearTimeout(timer);
            reject(new Error(`a snapshot worker: ${e.message ?? 'failed to start'}`));
          };
          worker.postMessage({ type: 'init', memory, control: w.control, signal: pool.signal, out: w.out });
        });
      }));
    } catch (e) {
      pool.terminate();
      throw e;
    }
    return pool;
  }

  constructor() {
    this.workers = [];
    this.signal = null;
  }

  terminate() {
    for (const w of this.workers) w.worker.terminate();
    this.workers = [];
  }

  // Compresses `blocks` (pack.js blocksOf), blocked until they're all done (nothing else runs in
  // this worker meanwhile): put(b, bytes) for each block as it's done, in any order, `bytes` a
  // view valid until put returns. A failure leaves the pool unusable (terminate it).
  deflateBlocking(blocks, put) {
    let next = 0;
    let done = 0;
    const give = (w) => {
      w.block = next++;
      Atomics.store(w.control, 0, P.BUSY);
      w.worker.postMessage({ type: 'deflate', pieces: blocks[w.block] });
    };
    for (const w of this.workers) if (next < blocks.length) give(w);
    let since = performance.now();
    while (done < blocks.length) {
      const seq = Atomics.load(this.signal, 0);
      let any = false;
      for (const w of this.workers) {
        const state = Atomics.load(w.control, 0);
        if (state !== P.DONE && state !== P.FAILED) continue;
        any = true;
        if (state === P.FAILED) throw new Error(`compressing block ${w.block} failed`);
        put(w.block, w.out.subarray(0, Atomics.load(w.control, 1)));
        Atomics.store(w.control, 0, P.IDLE);
        done++;
        if (next < blocks.length) give(w);
      }
      if (any) {
        since = performance.now();
      } else {
        Atomics.wait(this.signal, 0, seq, 1000);
        if (performance.now() - since > STALL_MS) throw new Error('compressing the snapshot stalled');
      }
    }
  }

  // Copies `blocks` (indexes into `all`, pack.js blocksOf) aside, spread over the workers, blocked
  // until they're all copied (the vCPUs are paused meanwhile). `pack` compresses them afterwards.
  copyBlocking(all, blocks) {
    const shares = this.workers.map(() => []);
    blocks.forEach((b, k) => shares[k % shares.length].push({ block: b, pieces: all[b] }));
    const busy = [];
    for (const [k, w] of this.workers.entries()) {
      if (shares[k].length === 0) continue;
      w.block = -1;
      Atomics.store(w.control, 0, P.BUSY);
      w.worker.postMessage({ type: 'copy', jobs: shares[k] });
      busy.push(w);
    }
    let since = performance.now();
    while (busy.length > 0) {
      const seq = Atomics.load(this.signal, 0);
      let any = false;
      for (let k = busy.length - 1; k >= 0; k--) {
        const state = Atomics.load(busy[k].control, 0);
        if (state !== P.DONE && state !== P.FAILED) continue;
        if (state === P.FAILED) throw new Error('copying the snapshot\'s data aside failed');
        Atomics.store(busy[k].control, 0, P.IDLE);
        busy.splice(k, 1);
        any = true;
      }
      if (any) {
        since = performance.now();
      } else if (busy.length > 0) {
        Atomics.wait(this.signal, 0, seq, 1000);
        if (performance.now() - since > STALL_MS) throw new Error('copying the snapshot stalled');
      }
    }
  }

  // Compresses the blocks `copyBlocking` copied aside (`count` of them), the vCPUs going on
  // meanwhile: put(b, bytes) for each block as it's done, in any order. A failure leaves the pool
  // unusable (terminate it).
  pack(count, put) {
    return new Promise((resolve, reject) => {
      let done = 0;
      let failed = false;
      let timer = null;
      const fail = (e) => {
        if (failed) return;
        failed = true;
        clearTimeout(timer);
        for (const w of this.workers) w.worker.postMessage({ type: 'drop' });
        reject(e);
      };
      const watch = () => {
        clearTimeout(timer);
        timer = setTimeout(() => fail(new Error('compressing the snapshot stalled')), STALL_MS);
      };
      if (count === 0) return resolve();
      for (const w of this.workers) {
        w.worker.onmessage = ({ data }) => {
          if (data.type !== 'packed' || failed) return;
          if (data.error) return fail(new Error(`compressing block ${data.block} failed: ${data.error}`));
          try {
            put(data.block, data.bytes);
          } catch (e) {
            return fail(e);
          }
          if (++done === count) {
            clearTimeout(timer);
            resolve();
          } else {
            watch();
          }
          return undefined;
        };
        w.worker.onerror = (e) => fail(new Error(`a snapshot worker: ${e.message}`));
        w.worker.postMessage({ type: 'pack' });
      }
      watch();
      return undefined;
    });
  }

  // Decompresses `count` blocks into the memory: job(b) gives block b's { pieces, data (its
  // compressed bytes, a Uint8Array of its own: handed over), what }. Two blocks in flight per worker.
  inflate(count, job) {
    return new Promise((resolve, reject) => {
      let next = 0;
      let done = 0;
      let failed = false;
      const fail = (e) => {
        failed = true;
        reject(e);
      };
      const give = (w) => {
        let j;
        try {
          j = job(next++);
        } catch (e) {
          return fail(e);
        }
        w.inFlight++;
        w.worker.postMessage({ type: 'inflate', id: next - 1, pieces: j.pieces, data: j.data, what: j.what }, [j.data.buffer]);
        return undefined;
      };
      if (count === 0) return resolve();
      for (const w of this.workers) {
        w.inFlight = 0;
        w.worker.onmessage = ({ data }) => {
          if (data.type !== 'inflated' || failed) return;
          w.inFlight--;
          if (data.error) return fail(new Error(data.error));
          if (++done === count) return resolve();
          if (next < count) give(w);
          return undefined;
        };
        w.worker.onerror = (e) => fail(new Error(`a snapshot worker: ${e.message}`));
      }
      for (let round = 0; round < 2; round++) for (const w of this.workers) if (next < count && !failed) give(w);
      return undefined;
    });
  }
}

// vCPU 0's worker, every vCPU paused between slices: saves the machine as snapshot `meta.id` with
// the disks' overlays (disk.js Disk, persistent ones) frozen, its data compressed by `pool()`'s
// workers (a promise of a Pool). The data is copied aside (up to copyBudget() bytes; the rest is
// compressed right away), then `saved()` says the vCPUs may go on while the copies are compressed
// and written. Returns meta, with the sizes and times, once it's all written.
export async function saveSnapshot({ vm, memory, imageId, now, disks, meta, pool: getPool, saved: release = () => {} }) {
  const t0 = performance.now();
  await pack();
  const names = ['machine', ...disks.map((_, k) => `disk${k}`), 'meta.json'];
  const files = await SyncFiles.open(`${SNAPSHOTS}/${meta.id}`, names);
  let pool = null;
  let copies = false;
  try {
    const tPool = performance.now();
    pool = await getPool();
    const t1 = performance.now();
    // From here until release() synchronous: nothing else runs in this worker (the pool's workers
    // copy and compress meanwhile, this one waits for them blocked).
    const nowMs = now();
    const state = vm.snapshotSave(imageId, nowMs);
    if (state.status !== 'ok') throw new Error(`the engine: ${state.status}`);
    const head = new DataView(state.head.buffer, state.head.byteOffset, HEADER);
    const dataOffset = head.getFloat64(32, true);
    const tEngine = performance.now();
    files.truncate('machine', 0);
    files.write('machine', 0, state.head);
    const blocks = P.blocksOf(state.extents);
    const table = new Array(blocks.length);
    let at = dataOffset;
    const put = (b, bytes) => {
      files.write('machine', at, bytes);
      table[b] = { at, size: bytes.length, length: P.piecesBytes(blocks[b]) };
      at += bytes.length;
    };
    // The first blocks up to the budget copied aside, the rest compressed now.
    const budget = Math.floor(copyBudget() / P.BLOCK_BYTES);
    const aside = [...blocks.keys()].slice(0, budget);
    copies = aside.length > 0;
    pool.copyBlocking(blocks, aside);
    const tCopy = performance.now();
    pool.deflateBlocking(blocks.slice(aside.length), (b, bytes) => put(aside.length + b, bytes));
    const diskMeta = disks.map((d, k) => {
      const slots = d.overlay.freeze();
      files.truncate(`disk${k}`, 0);
      files.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
      d.flush();
      return { id: d.id, instance: d.overlay.instance };
    });
    files.flush();
    const t2 = performance.now();
    release();
    // The vCPUs go on: the copies compressed and written as they come.
    await pool.pack(aside.length, put);
    copies = false;
    const tableOffset = at;
    files.write('machine', at, P.encodeTable(table));
    at += table.length * P.TABLE_ENTRY;
    const dataBytes = state.extents.reduce((n, [, len]) => n + len, 0);
    files.flush();
    const done = { ...meta, nowMs, disks: diskMeta, bytes: at, rawBytes: dataOffset + dataBytes, dataBytes,
      pack: { format: P.FORMAT, blockBytes: P.BLOCK_BYTES, blocks: blocks.length, tableOffset }, saveMs: t2 - t1, engineMs: tEngine - t1, copyMs: tCopy - tEngine,
      copiedBytes: aside.reduce((n, b) => n + P.piecesBytes(blocks[b]), 0), packMs: performance.now() - t2, openMs: tPool - t0, poolMs: t1 - tPool,
      workers: pool.workers.length };
    files.truncate('meta.json', 0);
    files.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(done)));
    files.flush();
    return done;
  } catch (e) {
    if (copies) for (const w of pool.workers) w.worker.postMessage({ type: 'drop' });
    files.close();
    await removeSnapshot(meta.id).catch(() => {});
    throw e;
  } finally {
    files.close();
  }
}

// How much of a snapshot's data may be copied aside while it's compressed (the rest is compressed
// with the vCPUs paused): an eighth of the device's memory as the browser tells it (at most 8 GB),
// so 1 GiB at most.
export function copyBudget() {
  const gb = Number(globalThis.navigator?.deviceMemory) || 4;
  return Math.min(gb, 8) * (128 << 20);
}

// vCPU 0's worker, the machine set up (devices attached) but not booted: loads snapshot `meta`
// into it, the disks' overlays back to what they were then (an imported snapshot's chunks moved
// into them first). A compressed one is decompressed by `pool()`'s workers. Throws (saying why)
// if it doesn't fit.
export async function resumeSnapshot({ vm, memory, imageId, disks, meta, pool: getPool }) {
  const t0 = performance.now();
  await pack();
  if (meta.disks.length !== disks.length) throw new Error(`the snapshot has ${meta.disks.length} disks, the image ${disks.length}`);
  disks.forEach((d, k) => {
    if (meta.disks[k].id !== d.id) throw new Error(`disk ${k} isn't the one the snapshot was taken with (the image changed)`);
    if (!d.overlay.store.persistent) throw new Error(`disk ${k}'s overlay is in memory (?overlay=0, or OPFS is busy): it can't go back to the snapshot's`);
    if (!meta.disks[k].pending && meta.disks[k].instance !== d.overlay.instance) throw new Error(`disk ${k}'s overlay was reset since the snapshot was taken`);
  });
  const imports = meta.disks.flatMap((d, k) => (d.pending ? [`import${k}`] : []));
  const names = ['machine', ...disks.map((_, k) => `disk${k}`), ...(imports.length > 0 ? ['meta.json', ...imports] : [])];
  const dir = `${SNAPSHOTS}/${meta.id}`;
  const files = await SyncFiles.open(dir, names, { create: false });
  const timing = { openMs: 0, mergeMs: 0, poolMs: 0, dataMs: 0, workers: 0 };
  timing.openMs = performance.now() - t0;
  let merged = false;
  try {
    if (imports.length > 0) {
      const t = performance.now();
      meta = await mergeImport(files, disks, meta);
      merged = true;
      timing.mergeMs = performance.now() - t;
    }
    const header = new Uint8Array(HEADER);
    if (files.read('machine', 0, header) !== HEADER) throw new Error('the snapshot is damaged (too short)');
    const view = new DataView(header.buffer);
    const sectionsLen = view.getUint32(24, true);
    const dataOffset = view.getFloat64(32, true);
    const buffer = vm.snapshotBuffer();
    const len = Math.min(HEADER_MAX + sectionsLen, dataOffset, buffer.length);
    if (files.read('machine', 0, buffer.subarray(0, len)) !== len) throw new Error('the snapshot is damaged (too short)');
    const loaded = vm.snapshotLoad(imageId, len);
    if (loaded.status !== 'ok') throw new Error(`the snapshot doesn't fit: ${loaded.text || loaded.status}`);
    let at = dataOffset;
    if (meta.pack) {
      if (meta.pack.format !== P.FORMAT) throw new Error(`the snapshot is compressed with ${meta.pack.format}, which this page doesn't read`);
      const fileBytes = files.size('machine');
      const blocks = P.blocksOf(loaded.extents, meta.pack.blockBytes);
      const tableBytes = new Uint8Array(Math.max(0, fileBytes - meta.pack.tableOffset));
      files.read('machine', meta.pack.tableOffset, tableBytes);
      const table = P.decodeTable(tableBytes, { blocks, dataOffset, tableOffset: meta.pack.tableOffset, fileBytes });
      const tPool = performance.now();
      const pool = await getPool();
      timing.poolMs = performance.now() - tPool;
      timing.workers = pool.workers.length;
      const tData = performance.now();
      await pool.inflate(table.length, (b) => {
        const { at: from, size, pieces } = table[b];
        const data = new Uint8Array(size);
        if (files.read('machine', from, data) !== size) throw new Error('the snapshot is damaged (its data is short)');
        return { pieces, data, what: `the snapshot's block ${b}` };
      });
      timing.dataMs = performance.now() - tData;
      at = fileBytes;
    } else {
      for (const [addr, n] of loaded.extents) {
        if (files.read('machine', at, new Uint8Array(memory.buffer, addr, n)) !== n) throw new Error('the snapshot is damaged (its data is short)');
        at += n;
      }
    }
    disks.forEach((d, k) => {
      const slots = new Uint32Array(d.overlay.nChunks);
      if (files.read(`disk${k}`, 0, new Uint8Array(slots.buffer)) !== slots.byteLength) throw new Error(`the snapshot's disk ${k} is damaged`);
      d.overlay.adopt(slots);
    });
    vm.snapshotLoaded();
    return { ms: performance.now() - t0, bytes: at, ...timing };
  } finally {
    files.close();
    if (merged) for (const name of imports) await opfsRemove(`${dir}/${name}`).catch(() => {});
  }
}

// An imported snapshot's first resume: its chunks go into the disks' overlays (new slots, frozen),
// its disk<k> files get their index, and meta.json says it's done. Returns the new meta.
async function mergeImport(files, disks, meta) {
  const merged = { ...meta, disks: [...meta.disks] };
  for (const [k, d] of disks.entries()) {
    if (!meta.disks[k].pending) continue;
    const o = d.overlay;
    const raw = new Uint8Array(files.size(`import${k}`));
    files.read(`import${k}`, 0, raw);
    const slots = new Uint32Array(o.nChunks);
    for (const { index, bytes } of P.decodeChunks(raw, o.chunkSize, o.nChunks, `the snapshot's disk ${k}`)) {
      slots[index] = o.append(await P.inflate(bytes, o.chunkSize, `the snapshot's disk ${k} chunk ${index}`));
    }
    o.seal();
    files.truncate(`disk${k}`, 0);
    files.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
    merged.disks[k] = { id: d.id, instance: o.instance };
  }
  files.flush();
  files.truncate('meta.json', 0);
  files.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(merged)));
  files.flush();
  return merged;
}

async function fileOf(path) {
  const names = path.split('/');
  const name = names.pop();
  return (await (await opfsDirectory(names.join('/'), false)).getFileHandle(name)).getFile();
}

// Reads of the OPFS file at `path` that look at it again if it changed meanwhile (a running
// machine's overlay grows while they read: its frozen slots stay as they are).
function stableReader(path) {
  let file = null;
  // Bytes [at, at + n), zeros past the end (disk.js Overlay.read).
  return async (at, n) => {
    for (let tries = 0; ; tries++) {
      try {
        file ??= await fileOf(path);
        const bytes = new Uint8Array(await file.slice(at, at + n).arrayBuffer());
        if (bytes.length === n) return bytes;
        const padded = new Uint8Array(n);
        padded.set(bytes);
        return padded;
      } catch (e) {
        if (e?.name !== 'NotReadableError' || tries >= 20) throw e;
        file = null;
      }
    }
  };
}

// The page: snapshot `meta` as one export file (pack.js), a Blob: its machine file and the chunks
// of the disks' overlays it points to, compressed.
export async function exportSnapshot(meta) {
  await pack();
  const dir = `${SNAPSHOTS}/${meta.id}`;
  const parts = [{ name: 'machine', data: [await fileOf(`${dir}/machine`)] }];
  for (const [k, d] of meta.disks.entries()) {
    if (d.pending) {
      parts.push({ name: `chunks${k}`, data: [await fileOf(`${dir}/import${k}`)] });
      continue;
    }
    const overlay = `${DISKS}/${d.id}`;
    const header = await stableReader(`${overlay}/index`)(0, INDEX_HEADER);
    if (hex(header.subarray(28, 44)) !== d.instance) throw new Error(`disk ${k}'s overlay was reset since the snapshot was taken`);
    const chunkSize = new DataView(header.buffer).getUint32(12, true);
    const slots = new Uint32Array(await (await fileOf(`${dir}/disk${k}`)).arrayBuffer());
    const read = stableReader(`${overlay}/data`);
    const chunks = [];
    for (const [index, slot] of slots.entries()) {
      if (slot === 0) continue;
      chunks.push({ index, bytes: await P.deflate(await read((slot - 1) * chunkSize, chunkSize)) });
    }
    parts.push({ name: `chunks${k}`, data: P.encodeChunks(chunks, chunkSize) });
  }
  const { disks, ...rest } = meta;
  return P.encodeExport({ ...rest, disks: disks.map(({ id }) => ({ id })) }, parts);
}

// The page: imports an export file (a Blob) as a snapshot of this page's image (`imageId`, hex)
// with `disks` (vm.json's disk specs, with their ids) and returns its meta.json (the original id,
// or a new one if that's taken here). `engineOf(mem)`: the SHA-256 (hex) of that engine build.
// Throws with what's wrong: not an export, truncated, damaged, of another image or engine.
export async function importSnapshot(blob, { imageId, disks, engineOf, name = '' }) {
  await pack();
  const { meta, parts } = await P.decodeExport(blob);
  if (meta.imageId !== imageId) {
    throw new Error(`the snapshot is of another image (${meta.image ?? '?'}${meta.search ? `, page ${meta.search}` : ''}): open that image's page to import it`);
  }
  if (meta.disks.length !== disks.length || meta.disks.some((d, k) => d.id !== disks[k].id)) throw new Error('the snapshot\'s disks aren\'t this image\'s');
  const engine = await engineOf(meta.mem);
  if (meta.engine !== engine) throw new Error(`the snapshot was made by another engine build (engine${meta.mem} ${String(meta.engine).slice(0, 12)}, this page's ${engine.slice(0, 12)})`);
  disks.forEach((d, k) => P.decodeChunks(parts.get(`chunks${k}`), d.chunk_size, d.size / d.chunk_size, `the snapshot's disk ${k}`));
  const taken = new Set((await listSnapshots()).map((m) => m.id));
  const id = taken.has(meta.id) ? newId() : meta.id;
  const dir = await opfsDirectory(`${SNAPSHOTS}/${id}`);
  const write = async (file, data) => {
    const w = await (await dir.getFileHandle(file, { create: true })).createWritable();
    await w.write(data);
    await w.close();
  };
  const imported = { ...meta, id, disks: meta.disks.map(({ id: diskId }) => ({ id: diskId, pending: true })), imported: { name, at: Date.now() } };
  try {
    await write('machine', parts.get('machine'));
    for (const k of disks.keys()) {
      await write(`disk${k}`, new Uint8Array(0));
      await write(`import${k}`, parts.get(`chunks${k}`));
    }
    await write('meta.json', new TextEncoder().encode(JSON.stringify(imported)));
  } catch (e) {
    await removeSnapshot(id).catch(() => {});
    throw e;
  }
  return imported;
}
