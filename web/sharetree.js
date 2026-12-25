// Whole folders into the shared directory (sharefiles.js): what the visitor dropped, folders with
// everything in them and files, as one list, and the writing of it.
//
// - gather(dropped): the list, on the page. The names in a dropped folder are whatever they are on
//   the visitor's disk or in an archive somebody made: a name the guest can't have, and one that
//   would lead elsewhere (., .., a separator), is left out with a reason, and so is what's in a folder
//   by such a name. The browser gives no symbolic links in a dropped folder (Chrome leaves them out).
// - addTree(dir, items): writes it under the directory handle `dir`, in a worker
//   (sharefiles-worker.js). A folder that's there already is added to. Before anything is written
//   the caller is asked once about all the files that are there already, and it's refused if the
//   browser has no room for it.
//
// Each file is written piece by piece under a hidden name of its own (.wasm-vm-<random>.part) and
// moved to its name when complete, over a file there, so neither the guest nor a page closed
// meanwhile leaves half a file under a name of the visitor's. Where the browser can't move a file (it may
// not in a picked folder), it's written through a writable stream, which the browser puts in place when
// complete: a new file is there but empty until then, and goes again if it doesn't get complete.
//
// A picked folder may be on a disk that doesn't tell README from readme: a name that finds something
// its folder doesn't list by exactly that name is left out rather than written over the other one.
import { fold } from './opfs.js';
import { hidden } from './sharemeta.js';

const MAX_NAME = 255; // bytes (share.js)
const MAX_PATH = 3500; // bytes, under the shared directory (the guest's PATH_MAX is 4096)
const MAX_DEPTH = 200; // (a browser that follows links could go round in a loop)
const PROGRESS_MS = 250;
const LEFT_MS = 3600_000;

// A file being added, which nobody is shown.
export const PART = /^\.wasm-vm-[0-9a-f]{16}\.part$/;
const partName = () => `.wasm-vm-${Array.from(crypto.getRandomValues(new Uint8Array(8)), (b) => b.toString(16).padStart(2, '0')).join('')}.part`;

const bytesOf = (text) => new TextEncoder().encode(text).length;
const join = (dir, name) => (dir === '' ? name : `${dir}/${name}`);
const parentOf = (path) => path.slice(0, Math.max(path.lastIndexOf('/'), 0));
const nameOf = (path) => path.slice(path.lastIndexOf('/') + 1);

// Why the guest can't have a file or folder `name`, or null. `top`: right in the shared directory,
// where the page keeps a file of its own.
export function nameProblem(name, top = false) {
  if (name === '' || name === '.' || name === '..' || /[/\0]/.test(name) || /\p{Surrogate}/u.test(name)) return 'not a name the guest can have';
  if (bytesOf(name) > MAX_NAME) return `its name is longer than ${MAX_NAME} bytes`;
  if (top && (hidden(name) || hidden(fold(name)))) return 'the shared folder keeps its own file by that name';
  if (PART.test(name)) return 'the page uses such names for files it is adding';
  return null;
}

export class Cancelled extends Error {
  constructor() {
    super('cancelled');
    this.name = 'AbortError';
  }
}

const check = (signal) => {
  if (signal?.aborted) throw new Cancelled();
};

// What was dropped (a drop event's `dataTransfer`), as `gather` takes it: a FileSystemDirectoryEntry
// for each folder, a File for each file. It has to be asked for before the event is over. A browser
// without webkitGetAsEntry gives a folder as a File that can't be read.
export function droppedItems(dataTransfer) {
  const out = [];
  for (const item of dataTransfer?.items ?? []) {
    if (item.kind !== 'file') continue;
    const entry = item.webkitGetAsEntry?.();
    const got = entry?.isDirectory ? entry : item.getAsFile();
    if (got) out.push(got);
  }
  return out.length > 0 ? out : [...(dataTransfer?.files ?? [])];
}

// The dropped folders and files, to add in the folder `path` (names under the shared directory):
// { items: [{ path, file }], files, bytes, problems: [{ path, why }] }. `path` is relative to that
// folder, a folder's item has no `file` and comes before what's in it.
export async function gather(dropped, { path = [], signal, onprogress = () => {} } = {}) {
  const out = { items: [], files: 0, bytes: 0, problems: [] };
  const base = bytesOf(path.join('/'));
  const add = (at, name, file) => {
    const why = nameProblem(name, path.length === 0 && at === name) ??
      (base + 1 + bytesOf(at) > MAX_PATH || path.length + at.split('/').length > MAX_DEPTH ? 'too many folders deep' : null);
    if (why) {
      out.problems.push({ path: at, why });
      return false;
    }
    out.items.push(file ? { path: at, file } : { path: at });
    if (file) {
      out.files++;
      out.bytes += file.size;
    }
    return true;
  };
  const folders = [];
  for (const d of dropped) {
    if (!d.isDirectory) add(d.name, d.name, d);
    else if (add(d.name, d.name)) folders.push([d.name, d]);
  }
  while (folders.length > 0) {
    const [at, folder] = folders.pop();
    const reader = folder.createReader();
    try {
      for (;;) {
        check(signal);
        // (Some at a time: Chrome gives 100 at most.)
        const entries = await new Promise((resolve, reject) => reader.readEntries(resolve, reject));
        if (entries.length === 0) break;
        const files = await Promise.all(entries.map((e) => (e.isDirectory ? null : new Promise((resolve) => e.file(resolve, (error) => resolve({ error }))))));
        for (const [k, e] of entries.entries()) {
          const p = `${at}/${e.name}`;
          if (e.isDirectory) {
            if (add(p, e.name)) folders.push([p, e]);
          } else if (files[k].error) {
            out.problems.push({ path: p, why: `can't be read (${files[k].error.message})` });
          } else {
            add(p, e.name, files[k]);
          }
        }
        onprogress(out);
      }
    } catch (e) {
      if (e instanceof Cancelled) throw e;
      out.problems.push({ path: at, why: `not all of the folder can be read (${e.message})` });
    }
  }
  return out;
}

const isFull = (e) => e?.name === 'QuotaExceededError';
// A file with a handle open elsewhere, the guest's.
const isBusy = (e) => e?.name === 'NoModificationAllowedError' || e?.name === 'InvalidModificationError';

function reason(e) {
  if (isBusy(e)) return 'the guest has a file by that name open, try again once it\'s closed';
  if (e?.name === 'TypeError') return 'the browser takes no such name in the shared folder';
  return e?.message ?? String(e);
}

// Writes `items` (gather's) under the directory handle `dir`.
// - kept(path): why the file at `path` can't be replaced (a link of the guest's), or null.
// - ask({ count, files, names }): `count` of the `files` files are there already (some of their
//   `names`): 'replace', 'skip' or null (nothing is added).
// - room(): the bytes the browser still has for the page, or null (not known: a picked folder).
// - onprogress({ files, bytes }): done so far, a few times a second.
// - signal: ends it; what's complete stays.
// Resolves to { files, bytes, folders, skipped, problems, stopped }: what was added, how many files
// were left as they were, what couldn't be added and why; `stopped`: 'cancelled', 'full' (with the
// bytes it needs and there are, `need` and `free`, if nothing was begun because of that) or null.
export async function addTree(dir, items, { kept = () => null, ask = async () => 'replace', room = async () => null, onprogress = () => {}, signal } = {}) {
  const out = { files: 0, bytes: 0, folders: 0, skipped: 0, problems: [], stopped: null };
  const total = items.filter((i) => i.file).length;
  const folders = new Map(); // path -> { handle, names (name -> kind), mine (names added now) }
  const refused = new Set(); // what can't be added: nor can what's in such a folder
  const problem = (item, why) => {
    out.problems.push({ path: item.path, why });
    refused.add(item.path);
  };
  // (What's in a folder that was refused has been said with it.)
  const isRefused = (item) => {
    if (refused.has(parentOf(item.path))) refused.add(item.path);
    return refused.has(item.path);
  };

  const there = new Set(); // the files that are there already
  const need = { added: 0, replaced: 0 }; // bytes
  try {
    folders.set('', await open(dir));
    for (const item of items) {
      check(signal);
      if (isRefused(item)) continue;
      const parent = folders.get(parentOf(item.path));
      const kind = parent?.names.get(nameOf(item.path));
      if (!kind) {
        // New, or in a new folder.
        need.added += item.file?.size ?? 0;
        continue;
      }
      if (!item.file) {
        if (kind === 'directory') folders.set(item.path, await open(await parent.handle.getDirectoryHandle(nameOf(item.path))));
        else problem(item, 'there is a file (or a link) by that name');
        continue;
      }
      const why = kind === 'directory' ? 'there is a folder by that name' : kept(item.path);
      if (why) {
        problem(item, why);
        continue;
      }
      there.add(item.path);
      need.replaced += item.file.size - (await sizeOf(parent.handle, nameOf(item.path)));
    }
    const answer = there.size > 0 ? await ask({ count: there.size, files: total, names: [...there].slice(0, 5) }) : 'replace';
    check(signal);
    if (!answer) throw new Cancelled();
    const free = await room();
    const bytes = need.added + (answer === 'skip' ? 0 : Math.max(need.replaced, 0));
    if (free !== null && bytes > free) return { ...out, stopped: 'full', need: bytes, free };

    const writer = new Writer(signal);
    let last = performance.now();
    const say = (bytes) => {
      const now = performance.now();
      if (now - last < PROGRESS_MS) return;
      last = now;
      onprogress({ files: out.files, bytes: out.bytes + bytes });
    };
    for (const item of items) {
      check(signal);
      if (isRefused(item) || (!item.file && folders.has(item.path))) continue;
      if (there.has(item.path) && answer === 'skip') {
        out.skipped++;
        continue;
      }
      const parent = folders.get(parentOf(item.path));
      const name = nameOf(item.path);
      try {
        const why = await clash(parent, name);
        if (why) {
          problem(item, why);
          continue;
        }
        if (item.file) {
          await writer.put(parent.handle, name, item.file, say);
          out.files++;
          out.bytes += item.file.size;
          say(0);
        } else {
          folders.set(item.path, { handle: await parent.handle.getDirectoryHandle(name, { create: true }), names: new Map(), mine: new Set() });
          out.folders++;
        }
        parent.names.set(name, item.file ? 'file' : 'directory');
        parent.mine.add(name);
      } catch (e) {
        if (e instanceof Cancelled || isFull(e)) throw e;
        problem(item, reason(e));
      }
    }
  } catch (e) {
    if (e instanceof Cancelled) out.stopped = 'cancelled';
    else if (isFull(e)) out.stopped = 'full';
    else throw e;
  }
  return out;
}

// A directory's handle with the names in it. What a page that was closed while it added a file left
// there goes (nobody has written to it for an hour).
async function open(handle) {
  const names = new Map();
  const left = [];
  for await (const [name, h] of handle.entries()) {
    if (PART.test(name)) left.push(h);
    else names.set(name, h.kind);
  }
  for (const h of left) {
    try {
      if ((await h.getFile()).lastModified < Date.now() - LEFT_MS) await handle.removeEntry(h.name);
    } catch {
      // Still in use, or gone.
    }
  }
  return { handle, names, mine: new Set() };
}

async function sizeOf(dir, name) {
  try {
    return (await (await dir.getFileHandle(name)).getFile()).size;
  } catch {
    return 0;
  }
}

// Why `name` can't be added to `folder`, or null: something of this drop has the name already, or the
// disk finds something by it that isn't listed by it (another spelling of the name).
async function clash(folder, name) {
  if (folder.mine.has(name)) return 'something else by that name was just added';
  if (folder.names.has(name)) return null;
  for (const get of ['getFileHandle', 'getDirectoryHandle']) {
    try {
      await folder.handle[get](name);
      return 'the shared folder has something by nearly the same name (its disk doesn\'t tell upper and lower case, or the guest just made it)';
    } catch (e) {
      if (e?.name === 'NotFoundError') return null;
      if (e?.name !== 'TypeMismatchError') throw e;
    }
  }
  return null;
}

// Writes files, each complete under its name or not at all.
class Writer {
  constructor(signal) {
    this.signal = signal;
    this.moves = typeof FileSystemFileHandle !== 'undefined' && typeof FileSystemFileHandle.prototype.move === 'function';
    this.sync = true; // sync access handles (an OPFS directory's)
  }

  // `file` as `name` in `dir`, over a file of that name; `say(bytes)` as it goes.
  async put(dir, name, file, say) {
    if (this.moves) {
      const temp = partName();
      try {
        const handle = await dir.getFileHandle(temp, { create: true });
        await this.write(handle, file, say);
        await this.move(dir, handle, name);
        return;
      } catch (e) {
        await dir.removeEntry(temp).catch(() => {});
        // (A folder whose files the browser can't move: written under its name below, as are the next.)
        if (e?.name !== 'NotSupportedError' && e?.name !== 'NotAllowedError') throw e;
        this.moves = false;
      }
    }
    let made = false;
    try {
      await dir.getFileHandle(name);
    } catch (e) {
      if (e?.name !== 'NotFoundError') throw e;
      made = true;
    }
    try {
      await this.write(await dir.getFileHandle(name, { create: true }), file, say);
    } catch (e) {
      if (made) await dir.removeEntry(name).catch(() => {});
      throw e;
    }
  }

  async move(dir, handle, name) {
    try {
      await handle.move(name);
    } catch (e) {
      // (A browser that doesn't move over a file. One the guest has open can't be removed either.)
      if (!isBusy(e)) throw e;
      await dir.getFileHandle(name); // (not a folder made since)
      await dir.removeEntry(name);
      await handle.move(name);
    }
  }

  // The file's bytes into `handle`, replacing what it held. Read piece by piece (File.stream), never
  // whole: it can be larger than the memory. Through a sync access handle in OPFS, which every browser
  // with OPFS has (Safari had no createWritable for long); a picked folder's file has none.
  async write(handle, file, say) {
    let access = null;
    if (this.sync && typeof handle.createSyncAccessHandle === 'function') {
      try {
        access = await handle.createSyncAccessHandle();
      } catch (e) {
        if (e?.name !== 'InvalidStateError' && e?.name !== 'NotSupportedError') throw e;
        this.sync = false;
      }
    }
    const w = access ? null : await handle.createWritable();
    const reader = file.stream().getReader();
    let at = 0;
    try {
      if (access?.getSize() > 0) access.truncate(0);
      for (;;) {
        check(this.signal);
        const { done, value } = await reader.read();
        if (done) break;
        if (w) await w.write(value);
        for (let off = 0; access && off < value.length;) {
          const n = access.write(value.subarray(off), { at: at + off });
          if (!(n > 0)) throw Object.assign(new Error('no room'), { name: 'QuotaExceededError' });
          off += n;
        }
        at += value.length;
        say(at);
      }
      if (at < file.size) throw new Error('it changed while it was read');
      access?.flush();
      await w?.close();
    } catch (e) {
      reader.cancel().catch(() => {});
      await w?.abort().catch(() => {});
      throw e;
    } finally {
      access?.close();
    }
  }
}
