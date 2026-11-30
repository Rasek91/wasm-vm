// Snapshots of the running machine in OPFS, and the disk overlays they go with.
//
// OPFS layout (all under wasm-vm/):
//   disks/<disk id>/index, data       a disk's overlay (disk.js Overlay), the disk id being the
//                                     SHA-256 of its index in vm.json (a changed image's disk has
//                                     another id, so a fresh overlay)
//   snapshots/<id>/machine            the engine's snapshot (vm/snapshot.zig): its header and
//                                     sections, then from the header's data offset on the RAM pages
//                                     that aren't zeros and the display pool's units in use
//   snapshots/<id>/disk<k>            disk k's overlay index when it was taken (Overlay.freeze)
//   snapshots/<id>/meta.json          what it is of: written last, so a snapshot without one is
//                                     unfinished (left out of the list)
// meta.json: { id, created (epoch ms), imageId (hex), image (what the page ran), engine (the
// SHA-256 of the engine's wasm), mem, smp, ram (MiB), devices: { net, share, display }, disks:
// [{ id, instance }] (the overlay it belongs to), nowMs (the page's clock then), bytes (the
// machine file's size), dataBytes, ms (how long the vCPUs were paused for it) }.
//
// The engine checks the rest (vm/snapshot.zig Header): the image id, its own version and layout,
// the memory model, the vCPUs, the RAM and the devices in their slots.
import { opfsDirectory, opfsRemove, SyncFiles } from './opfs.js';

const ROOT = 'wasm-vm';
export const DISKS = `${ROOT}/disks`;
const SNAPSHOTS = `${ROOT}/snapshots`;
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

// vCPU 0's worker, every vCPU paused between slices: saves the machine as snapshot `meta.id` with
// the disks' overlays (disk.js Disk, persistent ones) frozen. Returns meta, with the sizes and times.
export async function saveSnapshot({ vm, memory, imageId, now, disks, meta }) {
  const t0 = performance.now();
  const names = ['machine', ...disks.map((_, k) => `disk${k}`), 'meta.json'];
  const files = await SyncFiles.open(`${SNAPSHOTS}/${meta.id}`, names);
  try {
    const t1 = performance.now();
    // From here on synchronous: nothing else runs in this worker until it's all written.
    const nowMs = now();
    const saved = vm.snapshotSave(imageId, nowMs);
    if (saved.status !== 'ok') throw new Error(`the engine: ${saved.status}`);
    const head = new DataView(saved.head.buffer, saved.head.byteOffset, HEADER);
    const dataOffset = head.getFloat64(32, true);
    files.truncate('machine', 0);
    files.write('machine', 0, saved.head);
    let at = dataOffset;
    for (const [addr, len] of saved.extents) {
      files.write('machine', at, new Uint8Array(memory.buffer, addr, len));
      at += len;
    }
    const diskMeta = disks.map((d, k) => {
      const slots = d.overlay.freeze();
      files.truncate(`disk${k}`, 0);
      files.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
      d.flush();
      return { id: d.id, instance: d.overlay.instance };
    });
    files.flush();
    const done = { ...meta, nowMs, disks: diskMeta, bytes: at, dataBytes: at - dataOffset, saveMs: performance.now() - t1,
      openMs: t1 - t0 };
    files.truncate('meta.json', 0);
    files.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(done)));
    files.flush();
    return done;
  } catch (e) {
    files.close();
    await removeSnapshot(meta.id).catch(() => {});
    throw e;
  } finally {
    files.close();
  }
}

// vCPU 0's worker, the machine set up (devices attached) but not booted: loads snapshot `meta`
// into it, the disks' overlays back to what they were then. Throws (saying why) if it doesn't fit.
export async function resumeSnapshot({ vm, memory, imageId, disks, meta }) {
  const t0 = performance.now();
  if (meta.disks.length !== disks.length) throw new Error(`the snapshot has ${meta.disks.length} disks, the image ${disks.length}`);
  disks.forEach((d, k) => {
    if (meta.disks[k].id !== d.id) throw new Error(`disk ${k} isn't the one the snapshot was taken with (the image changed)`);
    if (!d.overlay.store.persistent) throw new Error(`disk ${k}'s overlay is in memory (?overlay=0, or OPFS is busy): it can't go back to the snapshot's`);
    if (meta.disks[k].instance !== d.overlay.instance) throw new Error(`disk ${k}'s overlay was reset since the snapshot was taken`);
  });
  const names = ['machine', ...disks.map((_, k) => `disk${k}`)];
  const files = await SyncFiles.open(`${SNAPSHOTS}/${meta.id}`, names, { create: false });
  try {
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
    for (const [addr, n] of loaded.extents) {
      if (files.read('machine', at, new Uint8Array(memory.buffer, addr, n)) !== n) throw new Error('the snapshot is damaged (its data is short)');
      at += n;
    }
    disks.forEach((d, k) => {
      const slots = new Uint32Array(d.overlay.nChunks);
      if (files.read(`disk${k}`, 0, new Uint8Array(slots.buffer)) !== slots.byteLength) throw new Error(`the snapshot's disk ${k} is damaged`);
      d.overlay.adopt(slots);
    });
    vm.snapshotLoaded();
    return { ms: performance.now() - t0, bytes: at };
  } finally {
    files.close();
  }
}
