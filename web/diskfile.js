// Disks from a file of the visitor's computer ("Open a disk file" on the start page, landing.js): a VM
// (vms.js) whose disk's `base` is { file: { name, size, lastModified, copy }, id, size (of the disk in it) }.
// What the guest writes goes to the VM's overlay like any disk's, so nothing ever writes to the file. Two
// ways:
//
// - Use the file (`copy` missing): its chunks are read from it as the guest needs them. The browser keeps
//   the file's handle (IndexedDB, by the disk's `id`), which only Chromium browsers have, and may ask
//   again whether the page may read it. The overlay fits the file as it was: one of another size or
//   date is refused (`sameFile`), and the browser fails a read of one that changes while it's open.
// - Copy into the browser (`copy`: true): wasm-vm/files/<id>/ in OPFS has a copy, for browsers without
//   handles, or a file that is to be moved or deleted: `data`, the disk's chunks that aren't all zeros,
//   one after the other, and `index`, a Uint32 (little-endian) for each chunk of the disk: 0 for zeros,
//   else its place in `data`, from 1.
//
// CD and DVD images (vms.js cdDisk) are such files too, with nothing written at all. Their `id` is made from
// what the file is (vms.js cdId), so every machine that has one has the same handle and copy.
//
// Clones of a VM have the same `id`, so the same file or copy. What no VM has any more goes with
// vms.js removeLostFiles; a file that is being made into a VM is locked meanwhile (`fileLock`).
//
// The file is read in a worker of its own (diskfile-worker.js), which knows the formats and answers with
// the bytes of chunk i: a hostile file meets no other code of the page. `DiskFile` is its client, in the
// start page (which file is it, copying) and in vCPU 0's worker (the guest's reads).
import { errorCode, opfsDirectory, opfsRemove } from './opfs.js';

export const FILES = 'wasm-vm/files';
export const FILE_CHUNK = 128 << 10; // the disk's chunk size
export const FILE_RAM = 1024; // MiB, as `wasm-vm image --disk`'s
export const fileLock = (id) => `wasm-vm file ${id}`;
export const newFileId = () => `file-${crypto.randomUUID()}`;
const ID = /^file-[0-9a-f-]{36}$/;

// The worker that reads `file` (a File). `opened` resolves to { format, size, cd } (the disk's size, a
// multiple of FILE_CHUNK; whether it's a CD or DVD image), or rejects with why it can't be a disk.
export class DiskFile {
  constructor(file, { worker = new Worker(new URL('./diskfile-worker.js', import.meta.url), { type: 'module' }) } = {}) {
    this.worker = worker;
    this.calls = new Map(); // id -> { resolve, reject, say }
    this.last = 0;
    worker.onmessage = ({ data: { id, progress, result, error } }) => {
      const call = this.calls.get(id);
      if (!call) return;
      if (progress !== undefined) {
        call.say(progress);
        return;
      }
      this.calls.delete(id);
      if (error === undefined) call.resolve(result);
      else call.reject(Object.assign(new Error(error.message), { code: error.code }));
    };
    worker.onerror = (e) => this.fail(new Error(`the worker that reads ${file.name} failed: ${e.message ?? 'it didn\'t load'}`));
    this.opened = this.call({ type: 'open', file, name: file.name });
  }

  call(message, say = () => {}) {
    if (this.failed) return Promise.reject(this.failed);
    const id = ++this.last;
    return new Promise((resolve, reject) => {
      this.calls.set(id, { resolve, reject, say });
      this.worker.postMessage({ ...message, id });
    });
  }

  // Chunk `i` of the disk (a promise of an ArrayBuffer of FILE_CHUNK bytes).
  read(i) {
    return this.call({ type: 'read', i });
  }

  // Copies the disk into FILES/<id>/; `say(share)` hears how far it is (0 to 1).
  copy(id, say) {
    return this.call({ type: 'copy', dir: copyPath(id) }, say);
  }

  fail(e) {
    this.failed = e;
    for (const { reject } of this.calls.values()) reject(e);
    this.calls.clear();
  }

  close() {
    this.worker.terminate();
    this.fail(new Error('the file was closed'));
  }
}

// The directory of copy `id`. Throws if it isn't an id: it comes from a record.
export function copyPath(id) {
  if (!ID.test(id)) throw new Error(`${JSON.stringify(id)} isn't the id of a disk file`);
  return `${FILES}/${id}`;
}

async function copyFile(id, name) {
  try {
    return await (await (await opfsDirectory(copyPath(id), false)).getFileHandle(name)).getFile();
  } catch (e) {
    throw errorCode(e) === 'ENOENT' ? new Error('the copy of the machine\'s disk file isn\'t in this browser any more') : e;
  }
}

// The index of copy `id`, for a disk of `chunks` chunks.
export async function copyIndex(id, chunks) {
  const index = new Uint32Array(await (await copyFile(id, 'index')).arrayBuffer());
  if (index.length !== chunks) throw new Error('the copy of the machine\'s disk file is damaged');
  return index;
}

// How the disk `d` (fileDisk) gets its chunks (disk.js `load`), in vCPU 0's worker or for an export (which ends
// it: `close`).
export async function fileLoader({ file, copy, fileSize }) {
  if (file) {
    const reader = new DiskFile(file);
    if ((await reader.opened).size !== fileSize) throw new Error(`${file.name} has another size than the machine's disk`);
    return Object.assign((i) => reader.read(i), { close: () => reader.close() });
  }
  const index = await copyIndex(copy, fileSize / FILE_CHUNK);
  const data = await copyFile(copy, 'data');
  return (i) => data.slice((index[i] - 1) * FILE_CHUNK, index[i] * FILE_CHUNK).arrayBuffer();
}

// The disk of a record (`vms.js`), whose `base` has a file, for the workers (as vm.json's disks are). `file`:
// the File itself, unless it's a copy.
export async function fileDisk({ base, chunkSize }, file = null) {
  const { id, size, file: of } = base;
  if (chunkSize !== FILE_CHUNK) throw new Error('this machine\'s disk was made by another version of the page: reload the page');
  const n = size / chunkSize;
  // (No hashes to check: '' is a chunk to read.)
  const chunks = of.copy ? Array.from(await copyIndex(id, n), (at) => (at === 0 ? null : '')) : new Array(n).fill('');
  return { id, size, fileSize: size, chunk_size: chunkSize, compression: 'none', chunks, of, ...(of.copy ? { copy: id } : { file }) };
}

// Why `file` isn't the one `was` (a record's) is of, or ''.
export function sameFile(was, file) {
  if (file.size !== was.size) return `it has ${file.size.toLocaleString()} bytes now, not ${was.size.toLocaleString()}`;
  if (file.lastModified !== was.lastModified) return `it was modified on ${new Date(file.lastModified).toLocaleString()}`;
  return '';
}

// The handles of the files used in place, by their disks' ids.
const DB_NAME = 'wasm-vm-files';
const DB_STORE = 'handles';

async function stored(mode, f) {
  const db = await new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(DB_STORE);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  try {
    return await new Promise((resolve, reject) => {
      const tx = db.transaction(DB_STORE, mode);
      const req = f(tx.objectStore(DB_STORE));
      tx.oncomplete = () => resolve(req.result);
      tx.onerror = tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

export const keepHandle = (id, handle) => stored('readwrite', (s) => s.put(handle, id));

// The ids of the files and copies here, of whatever VMs.
export async function fileIds() {
  const ids = new Set();
  if (typeof indexedDB !== 'undefined') for (const id of await stored('readonly', (s) => s.getAllKeys())) ids.add(id);
  try {
    for await (const [name] of (await opfsDirectory(FILES, false)).entries()) ids.add(name);
  } catch (e) {
    if (errorCode(e) !== 'ENOENT') throw e;
  }
  return ids;
}

// Forgets file `id`: its handle, its copy.
export async function dropFile(id) {
  if (typeof indexedDB !== 'undefined') await stored('readwrite', (s) => s.delete(id));
  await opfsRemove(`${FILES}/${id}`);
}

// Copies the raw disk in `file` (a File) into the browser as `id`, unless it's there. `say(share)` hears how
// far it is, `signal` (an AbortSignal) stops it. Leaves nothing of it if it fails.
export async function copyIn(file, id, { say = () => {}, signal }) {
  if (await copyIndex(id, Math.ceil(file.size / FILE_CHUNK)).catch(() => null)) return;
  const reader = new DiskFile(file);
  signal.addEventListener('abort', () => reader.close());
  try {
    await reader.opened;
    await reader.copy(id, say);
    signal.throwIfAborted();
  } catch (e) {
    await opfsRemove(copyPath(id)).catch(() => {});
    throw e;
  } finally {
    reader.close();
  }
}

// The file of a CD image is here from now on, as `id` (vms.js cdId): its `handle` kept, or, without one,
// the file copied (`say`, `signal`: copyIn's). While the page lives no tab takes it for a lost one, though
// no machine's record may have it yet, until `letCdGo`.
const holding = new Map(); // id -> ends it
export async function keepCd(file, id, handle, { say, signal }) {
  const locks = globalThis.navigator?.locks;
  if (locks && !holding.has(id)) {
    await new Promise((resolve) => {
      let end;
      const ended = locks.request(fileLock(id), { mode: 'shared' }, () => {
        resolve();
        return new Promise((r) => (end = r));
      });
      holding.set(id, () => (end(), ended));
    });
  }
  if (handle) return keepHandle(id, handle);
  // (Two tabs may copy the same one at once.)
  const copy = () => copyIn(file, id, { say, signal });
  return locks ? locks.request(`${fileLock(id)} copy`, copy) : copy();
}

export async function letCdGo(id) {
  await holding.get(id)?.();
  holding.delete(id);
}

// Whether the visitor can pick a file that the browser keeps a handle of.
export const canKeep = () => typeof showOpenFilePicker === 'function';

// The console page: the File a record's disk `base` is of, as it was. Asks with the buttons `again` (may the
// page read it again) and `pick` (it isn't where it was) if it has to, `status(text)` saying so. Throws
// if it changed. `cd`: it's a CD image.
export async function askFile({ file: was, id }, { pick, again, status = () => {}, cd = false }) {
  const is = cd ? `the CD/DVD image in this machine is the file ${was.name}` : `this machine's disk is the file ${was.name}`;
  const eject = cd ? '. Or eject it in the machine\'s settings on the start page' : '';
  let handle = await stored('readonly', (s) => s.get(id));
  // (One click on `button`: `f` runs in it, as the browser wants for its questions. Null: not done.)
  const clicked = (button, text, f) => new Promise((resolve) => {
    button.textContent = text;
    button.hidden = false;
    button.onclick = async () => {
      const r = await f().catch((e) => {
        console.warn(`disk file: ${e.message}`);
        return null;
      });
      if (!r) return;
      button.hidden = true;
      button.onclick = null;
      resolve(r);
    };
  });
  for (;;) {
    if (handle && (await handle.queryPermission?.({ mode: 'read' }) ?? 'granted') !== 'granted') {
      status(`${is}: may the page read it again?`);
      await clicked(again, `Read ${was.name}`, async () => (await handle.requestPermission({ mode: 'read' })) === 'granted');
    }
    const file = handle && (await handle.getFile().catch((e) => {
      if (errorCode(e) === 'ENOENT') return null;
      throw new Error(`${was.name} can't be read: ${e.message}`);
    }));
    if (file) {
      const why = sameFile(was, file);
      if (!why) return file;
      if (cd) throw new Error(`${was.name} changed since it was inserted into this machine: ${why}. Eject it in the machine's settings on the start page and insert it again, or put the old one back`);
      throw new Error(`${was.name} changed since this machine was made from it: ${why}. What the machine wrote to its disk doesn't fit it any more. ` +
        'Open the file again on the start page for a new machine, or put the old one back');
    }
    if (!canKeep()) throw new Error(`${was.name} isn't where it was, and this browser can't open it again${eject}`);
    status(`${is}, which isn't where it was: where is it now?${eject && ` (${eject.slice(2)})`}`);
    handle = await clicked(pick, `Find ${was.name}`, async () => {
      const [h] = await showOpenFilePicker({ id: 'wasm-vm-disk' });
      const why = sameFile(was, await h.getFile());
      if (why) {
        status(`${h.name} isn't the file ${cd ? 'that was inserted' : 'this machine was made from'}: ${why}`, true);
        return null;
      }
      await keepHandle(id, h);
      return h;
    });
  }
}
