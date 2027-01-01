// Snapshots of the running machine in OPFS, and the disk overlays they go with.
//
// OPFS layout (all under wasm-vm/), an image's default VM's; another VM's `disks` and `snapshots`
// are in a directory of its own (vms.js, whose `placeOf` gives both as a place: { snapshots, disks:
// [each disk's overlay] }):
//   disks/<disk id>/index, data       a disk's overlay (disk.js Overlay), the disk id being the
//                                     SHA-256 of its index in vm.json (a changed image's disk has
//                                     another id, so a fresh overlay)
//   snapshots/<id>/machine            the engine's snapshot (vm/snapshot.zig): its header and
//                                     sections, then from the header's data offset on the RAM pages
//                                     that aren't zeros and the display pool's units in use, as
//                                     they are (format 1) or compressed in blocks (format 2, pack.js)
//   snapshots/<id>/disk<k>            disk k's overlay index when it was taken (Overlay.freeze;
//                                     rewritten when the overlay's compaction moves its slots)
//   snapshots/<id>/import<k>          an imported snapshot's chunks of disk k (the export's
//                                     chunks part as it came, pack.js chunks layout 1 or 2), until
//                                     its first resume moves them into the disk's overlay (and
//                                     writes disk<k>); a check mode snapshot's chunks of a disk
//                                     whose overlay is in memory (layout 2), which every resume
//                                     puts into a fresh one
//   snapshots/<id>/meta.json          what it is of: written last, so a snapshot without one is
//                                     unfinished (left out of the list)
// meta.json: { id, created (epoch ms), imageId (hex), image (what the page ran), search (its
// ?query), engine (the SHA-256 of the engine's wasm), state: { version, format, layout } (how that
// build saves a machine, from the machine file's header; missing in older ones), mem, smp, ram (MiB),
// devices: { net, share, shares (moreshares.js about()), display }, mac (the network card's MAC address, if it isn't vm.js's default), disks: [{ id, instance }] (the overlay it belongs to; an import's: { id, pending:
// true, layout (of import<k>: 1 if missing) } until its chunks are in the overlay; check mode's
// in memory: { id, pending: true, layout: 2 }; a CD image's: { id, readOnly: true, file (its name), drive
// (vms.js; none if it was a read-only disk, as before there were CD drives) }, with no file of its own here), drives (how
// many CD drives the machine had, if any), nowMs (the page's clock then), clockOrigin (the host's time when the
// guest's clock was 0), check (taken in check mode), bytes (the machine file's size), rawBytes (what it would be uncompressed), dataBytes (the data uncompressed),
// pack: { format, blockBytes, blocks, tableOffset } (format 2 only), saveMs (the vCPUs paused for
// it), engineMs, copyMs, copiedBytes, packMs (compressed and written after), openMs, poolMs,
// workers, imported: { name, at, from } (an import; from: snaptree.js sourceOf), source, name, note, picture, text (snapinfo.js: what they are, for a
// person; none in older ones), parents (the ids of the snapshot the machine came from then, of the one that one came
// from, and so on: snaptree.js; none in older ones), periodic: true (taken every so often, autosnap.js), disksOnly: true (taken while the VM was off, `saveDisks`: there is no
// machine file, and mem, smp, ram and bytes are only there for a page that doesn't know of these: it finds
// that it can't resume it, and offers its disks) }.
//
// Compressing and decompressing the data is spread over a pool of workers (Pool, pack-worker.js)
// that read and write the shared memory themselves. Taking a snapshot, they first copy the data
// aside (up to copyBudget()), so the vCPUs go on while it's compressed and written.
//
// A snapshot of another engine build (after an update of the page) resumes if both save the machine
// the same way (`readsMachine`: format and layout). If not, its disks can still be restored
// (`restoreDisks`): they don't depend on the engine, and the guest boots as after a power cut.
//
// The engine checks the rest (vm/snapshot.zig Header): the image id, its own format and layout,
// the memory model, the vCPUs, the RAM and the devices in their slots.
import { INDEX_HEADER, ZERO, indexHeader, readIndexHeader } from './disk.js';
import { errorCode, opfsDirectory, opfsRemove, SyncFiles } from './opfs.js';
import { isAutomatic } from './autosnap.js';
import { cleaned } from './snapinfo.js';
import { pathOf } from './snaptree.js';

// pack.js, loaded the first time it's needed (the vCPUs' workers and a page that takes no
// snapshot don't).
let P = null;
const pack = async () => (P ??= await import('./pack.js'));

const ROOT = 'wasm-vm';
export const DISKS = `${ROOT}/disks`;
export const SNAPSHOTS = `${ROOT}/snapshots`;
const POOL_MAX = 8; // pool workers at most
const POOL_START_MS = 20_000;
const STALL_MS = 60_000; // a block taking this long: the pool is stuck
const HEADER = 64; // vm/snapshot.zig Header: the part read here
const HEADER_MAX = 512; // ... and its most
export const HEADER_IMAGE = 72; // ... and where its image id (32 bytes) is
const MAX_MS = 1e14; // the clocks in a meta.json: milliseconds, some 3000 years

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

// The finished snapshots in `root` (their meta.json), the newest first; only those of image
// `imageId` (hex) if given.
export async function listSnapshots(imageId = null, root = SNAPSHOTS) {
  const out = [];
  let dir;
  try {
    dir = await opfsDirectory(root, false);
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

// How engine build `module` (a WebAssembly.Module) saves a machine: { version, format, layout }, from the name
// of an export (main.zig).
export function engineState(module) {
  for (const { name } of WebAssembly.Module.exports(module)) {
    const m = /^snapshots:([^:]+):(\d+):([0-9a-f]{16})$/.exec(name);
    if (m) return { version: m[1], format: Number(m[2]), layout: m[3] };
  }
  return null;
}

// The same of a snapshot's machine file, from its header.
function savedState(view) {
  const v = view.getUint32(12, true);
  return { version: `${v >> 16}.${(v >> 8) & 0xff}.${v & 0xff}`, format: view.getUint32(8, true), layout: view.getBigUint64(16, true).toString(16).padStart(16, '0') };
}

// Whether an engine build ({ hash: its SHA-256, state: its engineState }) reads the machine of a
// snapshot `meta` (or of a boot-snapshot.json): its own always, another build's if both say that
// they save it the same way.
export const readsMachine = (engine, { engine: hash, state }) =>
  hash === engine.hash || (!!state && !!engine.state && state.format === engine.state.format && state.layout === engine.state.layout);

// Removes snapshot `id` of `root`, and says so to the pages' workers that have a disk overlay open (worker.js:
// they compact it, `compactOverlay`).
export async function removeSnapshot(id, root = SNAPSHOTS) {
  if (!/^[\w-]+$/.test(id)) throw new Error(`no snapshot ${id}`);
  await opfsRemove(`${root}/${id}`);
  if (typeof BroadcastChannel === 'function') {
    const channel = new BroadcastChannel(CHANNEL);
    channel.postMessage({ type: 'removed', id });
    channel.close();
  }
}

// Writes `data` as the whole of `file` (a FileSystemFileHandle): the browser puts it in the old contents' place
// once it's all there.
async function put(file, data) {
  const w = await file.createWritable();
  try {
    await w.write(data);
    await w.close();
  } catch (e) {
    await w.abort().catch(() => {});
    throw e;
  }
}

// Held while a snapshot gets a name, or one goes because it has none.
const NAMES_LOCK = 'wasm-vm snapshot names';
const naming = (f) => (globalThis.navigator?.locks ? navigator.locks.request(NAMES_LOCK, f) : f());

const metaFile = async (id, root) => (await opfsDirectory(`${root}/${id}`, false)).getFileHandle('meta.json');
const readMeta = async (file) => JSON.parse(await (await file.getFile()).text());

// Removes the automatic snapshot `id` of `root`, unless it isn't one any more: it got a name or a note.
export function removeAutomatic(id, root = SNAPSHOTS) {
  return naming(async () => {
    if (isAutomatic(await readMeta(await metaFile(id, root)))) await removeSnapshot(id, root);
  });
}

// Gives snapshot `id` of `root` another name and note (none if they're empty), and returns its meta.json. An
// automatic one (autosnap.js) that got one is the visitor's from then on.
export async function labelSnapshot(id, { name, note }, root = SNAPSHOTS) {
  if (!/^[\w-]+$/.test(id)) throw new Error(`no snapshot ${id}`);
  try {
    return await naming(async () => {
      const file = await metaFile(id, root);
      const { name: _, note: __, ...meta } = await readMeta(file);
      const labeled = { ...meta, ...cleaned({ name, note }) };
      if (labeled.name || labeled.note) delete labeled.periodic;
      await put(file, JSON.stringify(labeled));
      return labeled;
    });
  } catch (e) {
    const code = errorCode(e);
    throw code === 'ENOENT' ? new Error('this snapshot was deleted in another tab') : code === 'EBUSY' ? new Error('the snapshot is in use: try again in a moment') : e;
  }
}

// The disk overlays' compaction (disk.js Overlay.compact) moves and frees slots that an export may
// be reading, or a clone (clone.js): it takes this lock (Web Locks, every tab of the origin) or waits
// for the next time, and those hold it shared.
const OVERLAY_LOCK = 'wasm-vm disk overlays';
export const CHANNEL = 'wasm-vm snapshots';

export function overlaysStay(f) {
  const locks = globalThis.navigator?.locks;
  return locks ? locks.request(OVERLAY_LOCK, { mode: 'shared' }, f) : f();
}

// vCPU 0's worker: compacts disk `diskId`'s overlay `o` (in OPFS) unless an export is reading one
// (then false): with the indexes of every snapshot in `root` (any image's) that points into it.
export async function compactOverlay(diskId, o, root) {
  const locks = globalThis.navigator?.locks;
  const run = () => o.compact(() => overlayRefs(diskId, o, root));
  if (!locks) return run();
  return locks.request(OVERLAY_LOCK, { ifAvailable: true }, (lock) => {
    if (lock) return run();
    o.compaction.busy++;
    return false;
  });
}

// The snapshots in `root` that point into overlay `o` of disk `diskId`: [{ id, slots (their disk<k>),
// save(slots) (rewrites it, durably; nothing if the snapshot is gone meanwhile) }].
async function overlayRefs(diskId, o, root) {
  const out = [];
  for (const m of await listSnapshots(null, root)) {
    for (const [k, d] of (m.disks ?? []).entries()) {
      if (d.id !== diskId || d.pending || d.instance !== o.instance) continue;
      const dir = `${root}/${m.id}`;
      const name = `disk${k}`;
      let bytes;
      try {
        bytes = await (await fileOf(`${dir}/${name}`)).arrayBuffer();
      } catch (e) {
        if (e?.name === 'NotFoundError') continue; // deleted meanwhile
        throw e;
      }
      if (bytes.byteLength !== 4 * o.nChunks) throw new Error(`snapshot ${m.id}'s disk ${k} index is damaged`);
      const save = async (slots) => {
        let files;
        try {
          files = await SyncFiles.open(dir, [name], { create: false });
        } catch (e) {
          if (e?.code === 'ENOENT' || e?.name === 'NotFoundError') return;
          throw e;
        }
        try {
          files.write(name, 0, new Uint8Array(slots.buffer, slots.byteOffset, slots.byteLength));
          files.flush();
        } finally {
          files.close();
        }
      };
      out.push({ id: m.id, slots: new Uint32Array(bytes), save });
    }
  }
  return out;
}

// #reset: removes the overlays and the snapshots of `place` (those of image `imageId`, hex, where
// other images have theirs too).
export async function resetPlace(imageId, place) {
  for (const s of await listSnapshots(place.snapshots === SNAPSHOTS ? imageId : null, place.snapshots)) await removeSnapshot(s.id, place.snapshots);
  for (const dir of place.disks) await opfsRemove(dir);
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

// vCPU 0's worker, every vCPU paused between slices: saves the machine as snapshot `meta.id` (in
// `place`) with the disks' overlays (disk.js Disk) frozen, its data compressed by `pool()`'s workers
// (a promise of a Pool). The data is copied aside (up to copyBudget() bytes; the rest is compressed
// right away), then `saved()` says the vCPUs may go on while the copies are compressed and written.
// An overlay in memory (check mode) has its chunks saved with the snapshot after that, as an imported
// snapshot's are. Returns meta, with the sizes and times, once it's all written.
export async function saveSnapshot({ vm, memory, imageId, now, disks, place, meta, pool: getPool, saved: release = () => {} }) {
  const t0 = performance.now();
  await pack();
  const inMemory = disks.map((d) => !d.readOnly && !d.overlay.store.persistent);
  const names = ['machine', ...disks.flatMap((d, k) => (d.readOnly ? [] : [`disk${k}`])), ...disks.flatMap((_, k) => (inMemory[k] ? [`import${k}`] : [])), 'meta.json'];
  const files = await SyncFiles.open(`${place.snapshots}/${meta.id}`, names);
  let pool = null;
  let copies = false;
  const frozen = [];
  try {
    const tPool = performance.now();
    pool = await getPool();
    const t1 = performance.now();
    // From here until release() synchronous: nothing else runs in this worker (the pool's workers
    // copy and compress meanwhile, this one waits for them blocked).
    const nowMs = now();
    const state = vm.snapshotSave(imageId, nowMs);
    if (state.status !== 'ok') throw new Error(`the engine: ${state.status}${state.text ? ` (${state.text})` : ''}`);
    const head = new DataView(state.head.buffer, state.head.byteOffset, HEADER);
    const dataOffset = head.getFloat64(32, true);
    const saves = savedState(head);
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
    for (const [k, d] of disks.entries()) {
      if (d.readOnly) {
        frozen.push(null);
        continue;
      }
      const slots = d.overlay.freeze();
      frozen.push(slots);
      files.truncate(`disk${k}`, 0);
      if (!inMemory[k]) files.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
    }
    const diskMeta = disks.map((d, k) => (d.readOnly ? { id: d.id, readOnly: true, file: d.name, drive: d.drive } : inMemory[k] ? { id: d.id, pending: true, layout: 2 } : { id: d.id, instance: d.overlay.instance }));
    files.flush();
    const t2 = performance.now();
    release();
    // The vCPUs go on: the copies compressed and written as they come. Then an overlay in memory's
    // chunks (its frozen slots don't change any more).
    await pool.pack(aside.length, put);
    copies = false;
    for (const [k, d] of disks.entries()) {
      if (!inMemory[k]) continue;
      files.truncate(`import${k}`, 0);
      let to = 0;
      for (const part of await encodeOverlay(d.overlay, frozen[k])) {
        files.write(`import${k}`, to, part);
        to += part.length;
      }
    }
    const tableOffset = at;
    files.write('machine', at, P.encodeTable(table));
    at += table.length * P.TABLE_ENTRY;
    const dataBytes = state.extents.reduce((n, [, len]) => n + len, 0);
    files.flush();
    const done = { ...meta, state: saves, nowMs, disks: diskMeta, bytes: at, rawBytes: dataOffset + dataBytes, dataBytes,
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
    await removeSnapshot(meta.id, place.snapshots).catch(() => {});
    throw e;
  } finally {
    files.close();
    // Written (or removed): the overlays' compaction finds it in OPFS (or not).
    frozen.forEach((slots, k) => slots && disks[k].overlay.done(slots));
  }
}

// The page, while the VM is off (no worker has its overlays open): saves its disks as they are now as snapshot
// `meta` (its id, created, imageId, ...) in `place`. `disks`: { id (the one the workers know the disk by), size,
// chunk_size } each, or a CD image's { id, readOnly, name, drive }. It costs next to nothing: a table that points to the overlay's slots, which are
// pinned first, as Overlay.freeze does it. Returns its meta.json.
export function saveDisks({ disks, place, meta }) {
  const dir = `${place.snapshots}/${meta.id}`;
  const file = async (path, name) => (await opfsDirectory(path)).getFileHandle(name, { create: true });
  // The index files, open for writing: as long as they are, no worker can open the overlays.
  const holds = [];
  return overlaysStay(async () => {
    try {
      const tables = [];
      const saved = [];
      for (const [k, { id, size, chunk_size: chunkSize, readOnly, name, drive }] of disks.entries()) {
        if (readOnly) {
          saved.push({ id, readOnly, file: name, drive });
          continue;
        }
        const nChunks = size / chunkSize;
        const index = await file(place.disks[k], 'index');
        const w = await index.createWritable();
        holds.push(w);
        const bytes = new Uint8Array(await (await index.getFile()).arrayBuffer());
        let header = readIndexHeader(bytes);
        let slots;
        if (bytes.length === 0) {
          // (Nothing was ever written: an overlay without slots, for the VM's next start.)
          header = { chunkSize, nChunks, nSlots: 0, instance: hex(crypto.getRandomValues(new Uint8Array(16))) };
          slots = new Uint32Array(nChunks);
        } else {
          if (header?.chunkSize !== chunkSize || header.nChunks > nChunks || bytes.length < INDEX_HEADER + 4 * header.nChunks) throw new Error(`disk ${k + 1}'s overlay is damaged or of another disk`);
          // (Of fewer chunks: the disk was enlarged, and the machine didn't start since. Overlay reads it so too.)
          slots = new Uint32Array(nChunks);
          slots.set(new Uint32Array(bytes.buffer, INDEX_HEADER, header.nChunks));
        }
        await w.write(new Blob([indexHeader({ ...header, nChunks, frozen: header.nSlots }), slots]));
        tables.push([`disk${k}`, slots]);
        saved.push({ id, instance: header.instance });
      }
      // (A machine that starts from here on finds the slots pinned, and compacts none of them before the
      // snapshot is there: the lock.)
      while (holds.length > 0) {
        await holds.at(-1).close();
        holds.pop();
      }
      const done = { ...meta, disksOnly: true, mem: '32', smp: 1, ram: 256, engine: null, bytes: 0, disks: saved };
      const files = [...tables, ['meta.json', JSON.stringify(done)]];
      for (const [name, data] of files) await put(await file(dir, name), data);
      return done;
    } catch (e) {
      for (const w of holds) await w.abort().catch(() => {});
      await opfsRemove(dir).catch(() => {});
      throw errorCode(e) === 'EBUSY' ? new Error('the machine runs in another tab: take the snapshot there') : e;
    }
  });
}

// How much of a snapshot's data may be copied aside while it's compressed (the rest is compressed
// with the vCPUs paused): an eighth of the device's memory as the browser tells it (at most 8 GB),
// so 1 GiB at most.
export function copyBudget() {
  const gb = Number(globalThis.navigator?.deviceMemory) || 4;
  return Math.min(gb, 8) * (128 << 20);
}

// vCPU 0's worker, the machine set up (devices attached) but not booted: loads snapshot `meta` (of
// `place`) into it, the disks' overlays back to what they were then (an imported snapshot's chunks moved
// into them first; an overlay in memory gets the snapshot's chunks, every time). A compressed one
// is decompressed by `pool()`'s workers. The disks are durable then (Overlay.adopt): the page forgets that it was to go back.
// Throws (saying why) if it doesn't fit.
export async function resumeSnapshot({ vm, memory, imageId, disks, place, meta, pool: getPool }) {
  await pack();
  await checkMeta(meta);
  return goBack({ disks, place, meta, machine: (files, timing) => loadMachine({ vm, memory, imageId, meta, files, timing, pool: getPool }) });
}

// vCPU 0's worker, before the boot: only the disks' overlays back to what they were at snapshot
// `meta`, whatever engine it is of. They must be in OPFS: the page doesn't do this twice.
export async function restoreDisks({ disks, place, meta }) {
  if (disks.some((d) => !d.readOnly && !d.overlay.store.persistent)) throw new Error('the disk\'s writes are in memory only (another tab has it open, or ?overlay=0): it can\'t be restored now');
  return goBack({ disks, place, meta });
}

const MAX_DRIVES = 4; // engine/dev/virtio/scsi.zig max_drives

// The numbers of a snapshot's meta.json the page counts with, which come from a file if it was
// imported: throws if they make no sense.
export async function checkMeta({ pack: p, nowMs, clockOrigin, drives, disks }) {
  if (p) (await pack()).checkPack(p);
  for (const ms of [nowMs, clockOrigin]) {
    if (ms != null && !(Number.isFinite(ms) && Math.abs(ms) <= MAX_MS)) throw new Error('the snapshot is damaged (its clock)');
  }
  // (Each CD in a drive of its own, if there are any.)
  if (drives === undefined) return;
  const taken = disks.filter((d) => d?.readOnly).map((d) => d.drive);
  if (!Number.isInteger(drives) || !(drives > 0 && drives <= MAX_DRIVES) || new Set(taken).size < taken.length ||
    !taken.every((n) => Number.isInteger(n) && n >= 0 && n < drives)) throw new Error('the snapshot is damaged (its CD drives)');
}

// A file's name for a message (an import's is anyone's).
const plain = (name) => String(name).replace(/[\p{C}\p{Zl}\p{Zp}]/gu, '\ufffd').slice(0, 300);
// Why a snapshot can't be used with `disks` ({ id, readOnly, name } each) for the CD images (meta.disks'
// `readOnly`) it was taken with, and which file it is; '' if they're the same.
export function otherCds(meta, disks) {
  const missing = meta.disks.find((d) => d.readOnly && !disks.some((x) => x.id === d.id));
  if (missing) return `the snapshot was taken with the CD/DVD image ${plain(missing.file)} in the machine: insert it again in the machine's settings first`;
  const extra = disks.find((d) => d.readOnly && !meta.disks.some((x) => x.id === d.id));
  return extra ? `the snapshot was taken without the CD/DVD image ${plain(extra.name)}: eject it in the machine's settings first` : '';
}
const checkCds = (meta, disks) => {
  const why = otherCds(meta, disks);
  if (why) throw new Error(why);
};

async function goBack({ disks, place, meta, machine = null }) {
  const t0 = performance.now();
  await pack();
  const count = (n) => `${n} disk${n === 1 ? '' : 's'}`;
  checkCds(meta, disks);
  if (meta.disks.length !== disks.length) throw new Error(`the snapshot was taken with ${count(meta.disks.length)}, the machine has ${count(disks.length)} now`);
  const inMemory = disks.map((d) => !d.readOnly && !d.overlay.store.persistent);
  disks.forEach((d, k) => {
    if (meta.disks[k].id !== d.id || !!meta.disks[k].readOnly !== !!d.readOnly) throw new Error(`disk ${k} isn't the one the snapshot was taken with (the image changed, or the disk's size)`);
    if (d.readOnly) return;
    if (inMemory[k] && !meta.disks[k].pending) throw new Error(`disk ${k}'s overlay is in memory (?overlay=0, or OPFS is busy): it can't go back to the snapshot's`);
    if (!meta.disks[k].pending && meta.disks[k].instance !== d.overlay.instance) throw new Error(`disk ${k}'s overlay was reset since the snapshot was taken`);
  });
  const imports = meta.disks.flatMap((d, k) => (d.pending ? [`import${k}`] : []));
  const merging = meta.disks.some((d, k) => d.pending && !inMemory[k]);
  const names = [...(machine ? ['machine'] : []), ...disks.flatMap((d, k) => (d.readOnly ? [] : [`disk${k}`])), ...(merging ? ['meta.json'] : []), ...imports];
  const dir = `${place.snapshots}/${meta.id}`;
  const files = await SyncFiles.open(dir, names, { create: false });
  const timing = { openMs: 0, mergeMs: 0, poolMs: 0, dataMs: 0, workers: 0 };
  timing.openMs = performance.now() - t0;
  let merged = false;
  const loaded = new Set(); // disks whose overlay in memory got the snapshot's chunks
  try {
    for (const [k, d] of disks.entries()) {
      if (!inMemory[k] || !meta.disks[k].pending) continue;
      d.overlay.adopt(await overlayFrom(files, k, d.overlay, meta.disks[k].layout ?? 1));
      loaded.add(k);
    }
    if (merging) {
      const t = performance.now();
      meta = await mergeImport(files, disks, meta, inMemory);
      merged = true;
      timing.mergeMs = performance.now() - t;
    }
    const load = machine && (await machine(files, timing));
    disks.forEach((d, k) => {
      if (loaded.has(k) || d.readOnly) return;
      const slots = new Uint32Array(d.overlay.nChunks);
      if (files.read(`disk${k}`, 0, new Uint8Array(slots.buffer)) !== slots.byteLength) throw new Error(`the snapshot's disk ${k} is damaged`);
      d.overlay.adopt(slots);
    });
    load?.done();
    return { ms: performance.now() - t0, bytes: load?.bytes ?? 0, ...timing };
  } finally {
    files.close();
    if (merged) for (const [k, d] of meta.disks.entries()) if (!d.pending && !inMemory[k]) await opfsRemove(`${dir}/import${k}`).catch(() => {});
  }
}

// The machine of snapshot `meta` (its open `files`) into the engine: its state, then the memory's
// data. Returns { bytes, done() (the disks are in place too) }.
async function loadMachine({ vm, memory, imageId, meta, files, timing, pool: getPool }) {
  const header = new Uint8Array(HEADER);
  if (files.read('machine', 0, header) !== HEADER) throw new Error('the snapshot is damaged (too short)');
  const view = new DataView(header.buffer);
  const sectionsLen = view.getUint32(24, true);
  const dataOffset = view.getFloat64(32, true);
  const buffer = vm.snapshotBuffer();
  const len = Math.min(HEADER_MAX + sectionsLen, dataOffset, buffer.length);
  if (files.read('machine', 0, buffer.subarray(0, len)) !== len) throw new Error('the snapshot is damaged (too short)');
  const load = vm.snapshotLoad(imageId, len);
  if (load.status !== 'ok') throw Object.assign(new Error(`the snapshot doesn't fit: ${load.text || load.status}`), { disksFit: true });
  let at = dataOffset;
  if (meta.pack) {
    const fileBytes = files.size('machine');
    const blocks = P.blocksOf(load.extents, meta.pack.blockBytes);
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
    for (const [addr, n] of load.extents) {
      if (files.read('machine', at, new Uint8Array(memory.buffer, addr, n)) !== n) throw new Error('the snapshot is damaged (its data is short)');
      at += n;
    }
  }
  return { bytes: at, done: () => vm.snapshotLoaded() };
}

// The chunks in the snapshot's file import<k> (chunks `layout` 1 or 2) put into overlay `o`: its
// index for them.
function overlayFrom(files, k, o, layout) {
  const name = `import${k}`;
  const read = async (at, n) => {
    const bytes = new Uint8Array(n);
    return bytes.subarray(0, files.read(name, at, bytes));
  };
  return chunksInto(read, files.size(name), layout, o, `the snapshot's disk ${k}`);
}

// A chunks part (pack.js readChunks: `read`, `size`, `layout`) put into overlay `o` (new slots,
// frozen): the overlay's index for them (for Overlay.adopt).
export async function chunksInto(read, size, layout, o, what) {
  await pack();
  const slots = new Uint32Array(o.nChunks);
  for await (const { index, bytes } of P.readChunks(read, size, layout, o.chunkSize, o.nChunks, what)) {
    const chunk = await P.inflate(bytes, o.chunkSize, `${what} chunk ${index}`);
    // All zeros (a chunk the guest discarded, disk.js ZERO): in no slot.
    slots[index] = chunk.every((b) => b === 0) ? ZERO : o.append(chunk);
  }
  o.seal();
  return slots;
}

// The chunks of overlay `o` that index `slots` (frozen: Overlay.freeze) points to, compressed, as a
// chunks part (layout 2): its pieces.
export async function encodeOverlay(o, slots) {
  await pack();
  const pieces = [P.chunksHead(o.chunkSize)];
  for (const [index, slot] of slots.entries()) {
    if (slot === 0) continue;
    const bytes = new Uint8Array(o.chunkSize);
    if (slot !== ZERO) o.store.read('data', (slot - 1) * o.chunkSize, bytes);
    const packed = await P.deflate(bytes);
    pieces.push(P.chunkHead(index, packed.length), packed);
  }
  return pieces;
}

// An imported snapshot's first resume: its chunks go into the disks' overlays in OPFS (new slots,
// frozen), its disk<k> files get their index, and meta.json says it's done. Returns the new meta.
async function mergeImport(files, disks, meta, inMemory) {
  const merged = { ...meta, disks: [...meta.disks] };
  for (const [k, d] of disks.entries()) {
    if (!meta.disks[k].pending || inMemory[k]) continue;
    const o = d.overlay;
    const slots = await overlayFrom(files, k, o, meta.disks[k].layout ?? 1);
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

export async function fileOf(path) {
  const names = path.split('/');
  const name = names.pop();
  return (await (await opfsDirectory(names.join('/'), false)).getFileHandle(name)).getFile();
}

// Reads of the OPFS file at `path` that look at it again if it changed meanwhile (a running
// machine's overlay grows while they read: its frozen slots stay as they are).
export function stableReader(path) {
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

const sliceOf = (file) => async (at, n) => new Uint8Array(await file.slice(at, at + n).arrayBuffer());

// Workers (pack-worker.js) that compress byte arrays for an export, with results in the order
// they were asked for: deflate(bytes) gives a promise of them compressed (`bytes` handed over).
export class Deflaters {
  constructor(n = Math.max(1, Math.min(navigator.hardwareConcurrency || 4, POOL_MAX) - 1)) {
    this.next = 0;
    this.jobs = new Map();
    this.workers = Array.from({ length: n }, () => {
      const worker = new Worker(new URL('./pack-worker.js', import.meta.url), { type: 'module' });
      worker.onmessage = ({ data }) => {
        if (data.type !== 'deflated') return;
        const job = this.jobs.get(data.id);
        this.jobs.delete(data.id);
        if (data.error) job?.reject(new Error(`compressing for the export: ${data.error}`));
        else job?.resolve(data.bytes);
      };
      worker.onerror = (e) => {
        for (const job of this.jobs.values()) job.reject(new Error(`a snapshot worker: ${e.message}`));
        this.jobs.clear();
      };
      return worker;
    });
  }

  deflate(bytes) {
    const id = this.next++;
    return new Promise((resolve, reject) => {
      this.jobs.set(id, { resolve, reject });
      this.workers[id % this.workers.length].postMessage({ type: 'deflate-bytes', id, bytes }, [bytes.buffer]);
    });
  }

  terminate() {
    for (const w of this.workers) w.terminate();
    for (const job of this.jobs.values()) job.reject(new Error('the export stopped'));
    this.jobs.clear();
  }
}

// Gives the results of `jobs` (promises, made one at a time by make(k) for k < count) to `use` in
// order, at most `ahead` of them on their way at once.
export async function inOrder(count, make, use, ahead) {
  const queue = [];
  try {
    for (let k = 0; k < count; k++) {
      queue.push(make(k));
      if (queue.length >= ahead) await use(await queue.shift());
    }
    while (queue.length > 0) await use(await queue.shift());
  } finally {
    for (const p of queue) p.catch(() => {});
  }
}

// The page: writes snapshot `meta` of `place` as one export file (pack.js, version 2) to `sink` (an async
// function given each piece of the file in order) as it's made: its machine file (a format 1 one
// compressed on the way) and the chunks of the disks' overlays it points to, compressed. Returns
// the file's length.
export function exportSnapshot(meta, place, sink) {
  return overlaysStay(() => exportNow(meta, place, sink));
}

async function exportNow(meta, place, sink) {
  await pack();
  const dir = `${place.snapshots}/${meta.id}`;
  const machine = meta.disksOnly ? null : await fileOf(`${dir}/machine`);
  const deflaters = new Deflaters();
  const ahead = 2 * deflaters.workers.length;
  const out = new P.ExportWriter(sink);
  try {
    const { disks, ...rest } = meta;
    const exported = { ...rest, disks: disks.map(({ id, readOnly, file, drive }) => ({ id, readOnly, file, drive })) };
    let dataOffset = 0;
    if (machine && !meta.pack) {
      // Format 1: its data is compressed in blocks on the way (the importer finds the table at the end).
      const header = new DataView(await machine.slice(0, HEADER).arrayBuffer());
      if (header.byteLength !== HEADER) throw new Error('the snapshot is damaged (too short)');
      dataOffset = header.getFloat64(32, true);
      const dataBytes = machine.size - dataOffset;
      if (!(dataOffset >= HEADER && dataBytes >= 0)) throw new Error('the snapshot is damaged (its data offset)');
      Object.assign(exported, { rawBytes: machine.size, dataBytes, bytes: null,
        pack: { format: P.FORMAT, blockBytes: P.BLOCK_BYTES, blocks: Math.ceil(dataBytes / P.BLOCK_BYTES), tableOffset: null } });
    }
    await out.begin(exported, ['machine', ...meta.disks.map((_, k) => `chunks${k}`)]);
    await out.start('machine');
    if (!machine) {
      // (Only its disks: a byte in its place, as every part has some, and an older page takes the file then.)
      await out.write(new Uint8Array(1));
    } else if (meta.pack) {
      for (let at = 0; at < machine.size; at += P.RECORD_BYTES) await out.write(new Uint8Array(await machine.slice(at, at + P.RECORD_BYTES).arrayBuffer()));
    } else {
      await out.write(new Uint8Array(await machine.slice(0, dataOffset).arrayBuffer()));
      const { blocks } = exported.pack;
      const table = [];
      let at = dataOffset;
      await inOrder(blocks, async (b) => {
        const from = dataOffset + b * P.BLOCK_BYTES;
        const bytes = new Uint8Array(await machine.slice(from, Math.min(from + P.BLOCK_BYTES, machine.size)).arrayBuffer());
        return { length: bytes.length, packed: await deflaters.deflate(bytes) };
      }, async ({ length, packed }) => {
        table.push({ at, size: packed.length, length });
        at += packed.length;
        await out.write(packed);
      }, ahead);
      await out.write(P.encodeTable(table));
    }
    for (const [k, d] of meta.disks.entries()) {
      await out.start(`chunks${k}`);
      if (d.readOnly) {
        // (A CD image isn't in it, only which file it is.)
        await out.write(P.chunksHead(0));
        continue;
      }
      if (d.pending) {
        // An import not resumed yet: its chunks as they came.
        const file = await fileOf(`${dir}/import${k}`);
        const head = new DataView(await file.slice(0, 8).arrayBuffer());
        const at = (d.layout ?? 1) === 1 ? 4 : 0;
        const chunkSize = head.byteLength < at + 4 ? 0 : head.getUint32(at, true); // (4 bytes only: no chunks)
        await out.write(P.chunksHead(chunkSize));
        for await (const { index, bytes } of P.readChunks(sliceOf(file), file.size, d.layout ?? 1, chunkSize, 2 ** 32 - 1, `the snapshot's disk ${k}`)) {
          await out.write(P.chunkHead(index, bytes.length));
          await out.write(bytes);
        }
        continue;
      }
      const overlay = place.disks[k];
      const header = await stableReader(`${overlay}/index`)(0, INDEX_HEADER);
      if (hex(header.subarray(28, 44)) !== d.instance) throw new Error(`disk ${k}'s overlay was reset since the snapshot was taken`);
      const chunkSize = new DataView(header.buffer).getUint32(12, true);
      const slots = new Uint32Array(await (await fileOf(`${dir}/disk${k}`)).arrayBuffer());
      const read = stableReader(`${overlay}/data`);
      const used = [...slots.keys()].filter((index) => slots[index] !== 0);
      await out.write(P.chunksHead(chunkSize));
      await inOrder(used.length, async (j) => {
        const index = used[j];
        const bytes = slots[index] === ZERO ? new Uint8Array(chunkSize) : await read((slots[index] - 1) * chunkSize, chunkSize);
        return { index, packed: await deflaters.deflate(bytes) };
      }, async ({ index, packed }) => {
        await out.write(P.chunkHead(index, packed.length));
        await out.write(packed);
      }, ahead);
    }
    return await out.end();
  } finally {
    deflaters.terminate();
  }
}

// The page: snapshot `meta`'s (of `place`) export file as a Blob (made of pieces the browser keeps for the page,
// on disk if they're large).
export async function exportBlob(meta, place) {
  const pieces = [];
  await exportSnapshot(meta, place, async (bytes) => pieces.push(new Blob([bytes])));
  return new Blob(pieces, { type: 'application/octet-stream' });
}

// The page: imports an export file (a Blob, a Response or a ReadableStream of it), streamed part by
// part into `place`, as a snapshot of this page's image (`imageId`, hex) with `disks` (vm.json's disk
// specs, with their ids) and returns its meta.json (the original id, or a new one if that's taken
// here). One whose machine this page's engine doesn't read is imported too, for its disks. Throws
// with what's wrong: not an export, truncated, damaged, of another image (and leaves nothing behind).
export async function importSnapshot(source, { imageId, disks, place, name = '', from = 'file' }) {
  await pack();
  const stream = source instanceof Blob ? source.stream() : source.body ?? source;
  if (!stream) throw new Error('the snapshot file is empty');
  let id = null;
  let dir = null;
  let layout = 2;
  let disksOnly = false;
  const open = new Set(); // writables not closed yet
  let machineBytes = 0;
  const writable = async (file, count = () => {}) => {
    const w = await (await dir.getFileHandle(file, { create: true })).createWritable();
    open.add(w);
    return {
      write: async (bytes) => {
        count(bytes.length);
        await w.write(bytes);
      },
      close: async () => {
        open.delete(w);
        await w.close();
      },
    };
  };
  try {
    const { meta, version } = await P.readExport(stream, {
      size: source instanceof Blob ? source.size : null,
      manifest: async (m, v) => {
        if (m.imageId !== imageId) {
          throw new Error(`the snapshot is of another image (${m.image ?? '?'}${m.search ? `, page ${m.search}` : ''}): open that image's page to import it`);
        }
        checkCds(m, disks);
        if (m.disks.length !== disks.length || m.disks.some((d, k) => d.id !== disks[k].id)) throw new Error('the snapshot\'s disks aren\'t this image\'s');
        if (!['32', '64'].includes(String(m.mem))) throw new Error(`the snapshot is of an unknown engine (${JSON.stringify(m.mem)})`);
        await checkMeta(m);
        disksOnly = !!m.disksOnly;
        layout = v === 1 ? 1 : 2;
        const taken = new Set((await listSnapshots(null, place.snapshots)).map((x) => x.id));
        id = taken.has(m.id) ? newId() : m.id;
        dir = await opfsDirectory(`${place.snapshots}/${id}`);
      },
      open: async (part) => {
        if (part === 'machine' && !disksOnly) return writable('machine', (n) => (machineBytes += n));
        const k = Number(/^chunks(\d+)$/.exec(part)?.[1] ?? -1);
        if (!(k >= 0 && k < disks.length) || disks[k].readOnly) return null;
        const d = disks[k];
        const check = new P.ChunksCheck(layout, d.chunk_size, d.size / d.chunk_size, `the snapshot's disk ${k}`);
        const w = await writable(`import${k}`);
        return {
          write: async (bytes) => {
            check.push(bytes);
            await w.write(bytes);
          },
          close: async () => {
            check.end();
            await w.close();
          },
        };
      },
    });
    const write = async (file, data) => {
      const w = await writable(file);
      await w.write(data);
      await w.close();
    };
    // (What it says of itself is only for the visitor to read, and checked. The ones it came from may be here too.
    // An automatic one doesn't go by itself here.)
    const { periodic: _, ...about } = cleaned(meta);
    const imported = { ...about, id, parents: pathOf(meta), disks: disks.map(({ id: diskId, readOnly, name: file }) => (readOnly ? { id: diskId, readOnly, file, drive: meta.disks.find((d) => d.id === diskId)?.drive } : { id: diskId, pending: true, layout })), source: from, imported: { name, at: Date.now(), from } };
    if (disksOnly) {
      delete imported.pack;
    } else if (meta.pack) {
      // Where the block table is: at the end of the machine file (an export of a format 1 snapshot
      // only knows that once it's compressed).
      const tableOffset = machineBytes - meta.pack.blocks * P.TABLE_ENTRY;
      if (tableOffset < 0 || (meta.pack.tableOffset != null && meta.pack.tableOffset !== tableOffset)) throw new Error('the snapshot file is damaged (its machine\'s block table isn\'t at its end)');
      imported.pack = { ...meta.pack, tableOffset };
    }
    imported.bytes = machineBytes;
    for (const [k, d] of disks.entries()) if (!d.readOnly) await write(`disk${k}`, new Uint8Array(0));
    await write('meta.json', new TextEncoder().encode(JSON.stringify(imported)));
    return imported;
  } catch (e) {
    for (const w of open) await w.abort().catch(() => {});
    if (dir) await removeSnapshot(id, place.snapshots).catch(() => {});
    throw e;
  }
}
