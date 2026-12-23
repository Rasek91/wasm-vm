// Puts a file from the page (a File: dropped on it or picked with "Add files") into the shared
// directory, for sharefiles.js. A worker, so that an OPFS directory is written through a sync
// access handle, which every browser with OPFS has (Safari has no createWritable on older
// versions); a picked folder through a writable stream. The file is read piece by piece
// (File.stream), never whole: it can be larger than the memory.
//
// It's written under a hidden name next to its own (.<name>.part) and moved to its name when
// complete, so the guest doesn't see half a file (where the browser can't move a file, it's
// written under its name at once). A file already there by that name is replaced.
//
// Message: { root (a FileSystemDirectoryHandle) or opfs (an OPFS path), path (the folder's names
// under it), name, file }; answers { progress: bytes } as it goes, then { done: bytes } or
// { error, busy }.
import { guestDirectory } from './opfs.js';

const PROGRESS_MS = 250;

onmessage = async ({ data }) => {
  try {
    let dir = data.root ?? (await guestDirectory(data.opfs));
    for (const name of data.path) dir = await dir.getDirectoryHandle(name);
    let moved = false;
    if (typeof FileSystemHandle !== 'undefined' && typeof FileSystemHandle.prototype.move === 'function') {
      const temp = `.${data.name}.part`;
      const handle = await dir.getFileHandle(temp, { create: true });
      try {
        await write(handle, data.file);
        await replace(dir, data.name);
        await handle.move(data.name);
        moved = true;
      } catch (e) {
        await dir.removeEntry(temp).catch(() => {});
        // (A folder whose files the browser can't move: written under its name below.)
        if (e?.name !== 'NotSupportedError' && e?.name !== 'NotAllowedError') throw e;
      }
    }
    if (!moved) await write(await dir.getFileHandle(data.name, { create: true }), data.file);
    postMessage({ done: data.file.size });
  } catch (e) {
    // (A file with a handle open elsewhere, the guest's: NoModificationAllowedError or
    // InvalidModificationError.)
    const busy = e?.name === 'NoModificationAllowedError' || e?.name === 'InvalidModificationError';
    postMessage({ error: e?.message ?? String(e), name: e?.name, busy });
  }
};

// The file's bytes into `handle`, replacing what it held.
async function write(handle, file) {
  let last = performance.now();
  let at = 0;
  const progress = () => {
    const now = performance.now();
    if (now - last < PROGRESS_MS) return;
    last = now;
    postMessage({ progress: at });
  };
  const reader = file.stream().getReader();
  if (typeof handle.createSyncAccessHandle === 'function') {
    let access;
    try {
      access = await handle.createSyncAccessHandle();
    } catch (e) {
      // (Not OPFS: a picked folder's file has no sync access.)
      if (e?.name !== 'InvalidStateError' && e?.name !== 'NotSupportedError') throw e;
    }
    if (access) {
      try {
        access.truncate(0);
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          for (let off = 0; off < value.length; ) off += access.write(value.subarray(off), { at: at + off });
          at += value.length;
          progress();
        }
        access.flush();
      } finally {
        access.close();
      }
      return;
    }
  }
  const w = await handle.createWritable();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      await w.write(value);
      at += value.length;
      progress();
    }
    await w.close();
  } catch (e) {
    await w.abort().catch(() => {});
    throw e;
  }
}

// Removes the file `name` in `dir` if there is one (not a directory: that's an error).
async function replace(dir, name) {
  let old;
  try {
    old = await dir.getFileHandle(name);
  } catch (e) {
    if (e?.name === 'NotFoundError') return;
    if (e?.name === 'TypeMismatchError') throw new Error(`${name} is a directory in the shared folder`);
    throw e;
  }
  if (old) await dir.removeEntry(name);
}
