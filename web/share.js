// The shared directory: a virtio-9p device whose 9P2000.L server is in the engine
// (dev/virtio/p9.zig), and the directory it serves, an OPFS directory or a folder the user picked,
// on vCPU 0's worker (opfs.js Tree, with sharemeta.js Meta for the modes, owners, times and links
// the browser's file systems don't keep). The guest mounts it with
//   mount -t 9p -o trans=virtio share /mnt
//
// The page gets it from its URL's fragment:
//   #share=opfs[:<dir>]&tag=<tag>   the OPFS directory <dir> (default share), made if it isn't there
//   #share=pick[:new]&tag=<tag>     a folder the user picks: the page waits for a click on its button
//                                   (browsers only show the picker after one), then boots. The folder
//                                   is remembered (its handle in IndexedDB): the next time the page
//                                   boots with it at once if the browser still allows it, else it
//                                   offers it again (a click to allow it) next to the picker; :new
//                                   shows only the picker
// - tag: the mount tag (default share).
// Without #share= the guest has no shared directory.
//
// vCPU 0's worker (ShareHost): after every slice it asks the engine for the next operation on the
// directory (vm_p9_next: the server answers what it can itself) and carries it out. Operations on
// open files of an OPFS directory are synchronous (sync access handles) and done at once; the others
// are promises, and the next request waits until the operation is done (vm_p9_done).
import { Tree, FsError, errorCode, opfsDirectory } from './opfs.js';
import { Meta, SET, hidden } from './sharemeta.js';

const DEFAULT_TAG = 'share';
const DEFAULT_DIR = 'share';
const OPS = ['forget', 'stat', 'walk', 'read', 'write', 'readdir', 'create', 'mkdir', 'remove', 'rename', 'truncate',
  'fsync', 'close', 'statfs', 'setattr', 'symlink', 'readlink', 'mknod']; // p9.zig OpKind
const ERRNO = { EPERM: 1, ENOENT: 2, EIO: 5, EBADF: 9, EACCES: 13, EBUSY: 16, EEXIST: 17, ENOTDIR: 20, EISDIR: 21,
  EINVAL: 22, ENOSPC: 28, ENAMETOOLONG: 36, ENOTEMPTY: 39 };
const MAX_NAME = 255;
// main.zig ShareCall: its size and where its attributes start (each ATTR bytes).
const CALL_ATTRS = 120;
const ATTR = 72;
const CALL_SIZE = CALL_ATTRS + 16 * ATTR;

// The page's shared directory from its URL fragment, or null without #share=.
export function shareOptions(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const share = params.get('share');
  if (share === null) return null;
  const tag = params.get('tag') ?? DEFAULT_TAG;
  const bytes = new TextEncoder().encode(tag).length;
  if (bytes < 1 || bytes > 64) throw new Error(`&tag= must be 1 to 64 bytes, not ${JSON.stringify(tag)}`);
  if (share === 'pick' || share === 'pick:new') return { kind: 'pick', tag, name: 'a picked folder', fresh: share === 'pick:new' };
  const m = /^opfs(?::(.*))?$/.exec(share);
  if (!m) throw new Error(`#share= must be opfs, opfs:<dir>, pick or pick:new, not ${share}`);
  const dir = (m[1] ?? DEFAULT_DIR).replace(/^\/+|\/+$/g, '');
  return { kind: 'opfs', dir, tag, name: `opfs:${dir}` };
}

// The picked folder's handle, kept in IndexedDB across reloads.
const DB_NAME = 'wasm-vm-share';
const DB_STORE = 'folders';
const DB_KEY = 'picked';

function database() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(DB_STORE);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

async function stored(mode, f) {
  const db = await database();
  try {
    return await new Promise((resolve, reject) => {
      const tx = db.transaction(DB_STORE, mode);
      const req = f(tx.objectStore(DB_STORE));
      tx.oncomplete = () => resolve(req.result);
      tx.onerror = () => reject(tx.error);
      tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

// The folder picked last (a FileSystemDirectoryHandle), or null.
export async function rememberedFolder() {
  if (typeof indexedDB === 'undefined') return null;
  try {
    return (await stored('readonly', (s) => s.get(DB_KEY))) ?? null;
  } catch (e) {
    console.warn(`share: no remembered folder (${e?.message ?? e})`);
    return null;
  }
}

async function rememberFolder(handle) {
  try {
    await stored('readwrite', (s) => s.put(handle, DB_KEY));
  } catch (e) {
    console.warn(`share: the folder isn't remembered (${e?.message ?? e})`);
  }
}

// Main thread: the folder to share (read and write permission): the remembered one if the browser
// still allows it (unless `fresh`), else the one the user picks with `button` or allows again with
// `again` (offered with the remembered folder's name). Resolves to { handle, remembered }.
export async function pickFolder(button, again, { fresh = false, status = () => {} } = {}) {
  const saved = fresh ? null : await rememberedFolder();
  if (saved) {
    const permission = saved.queryPermission ? await saved.queryPermission({ mode: 'readwrite' }).catch(() => 'denied') : 'granted';
    if (permission === 'granted') return { handle: saved, remembered: true };
  }
  if (typeof showDirectoryPicker !== 'function') throw new Error('#share=pick: this browser has no showDirectoryPicker');
  status(saved ? `share ${saved.name} again, or pick another folder` : 'click the button to pick the folder to share');
  return new Promise((resolve) => {
    const done = (handle, remembered) => {
      button.hidden = true;
      again.hidden = true;
      resolve({ handle, remembered });
    };
    button.textContent = saved ? 'Pick another folder' : 'Pick the folder to share';
    button.hidden = false;
    button.onclick = async () => {
      try {
        const handle = await showDirectoryPicker({ id: 'wasm-vm-share', mode: 'readwrite' });
        await rememberFolder(handle);
        done(handle, false);
      } catch (e) {
        // Cancelled: the button stays for another try.
        console.warn(`share: no folder picked (${e.message})`);
      }
    };
    if (!saved) return;
    again.textContent = `Share ${saved.name} again`;
    again.hidden = false;
    again.onclick = async () => {
      try {
        const permission = saved.requestPermission ? await saved.requestPermission({ mode: 'readwrite' }) : 'granted';
        if (permission === 'granted') done(saved, true);
        else console.warn(`share: no permission for ${saved.name} (${permission})`);
      } catch (e) {
        console.warn(`share: ${saved.name}: ${e.message}`);
      }
    };
  });
}

// vCPU 0's worker: the directory as a Tree (`share` from shareOptions, with `handle` for pick).
export async function openTree(share) {
  if (share.kind === 'opfs') return new Tree(await opfsDirectory(share.dir), { sync: true });
  const permission = share.handle.queryPermission ? await share.handle.queryPermission({ mode: 'readwrite' }) : 'granted';
  if (permission !== 'granted') {
    throw new Error(`share: no permission to write to ${share.handle.name}`);
  }
  return new Tree(share.handle);
}

// `f(v)`, at once if `v` isn't a promise.
function then(v, f) {
  return v instanceof Promise ? v.then(f) : f(v);
}

// vCPU 0's worker: carries out the engine's operations on the directory.
export class ShareHost {
  // The shared directory `share` (shareOptions', with `handle` for pick) as a ShareHost; `check`:
  // check mode (times from the guest's clock).
  static async open(vm, memory, share, { check = false } = {}) {
    const tree = await openTree(share);
    return new ShareHost(vm, memory, tree, share.tag, { meta: await Meta.open(tree.root), check });
  }

  constructor(vm, memory, tree, tag, { meta = new Meta(tree.root), check = false } = {}) {
    Object.assign(this, { vm, memory, tree, meta, check });
    this.decoder = new TextDecoder();
    this.encoder = new TextEncoder();
    this.pending = null; // the operation in progress (a promise), if any
    this.listing = null; // { path, entries }: the directory being read
    this.counters = { ops: 0, asyncOps: 0, hostErrors: 0 };
    // The time of what has no time of its own (directories the guest hasn't changed; in check mode
    // files it hasn't written): when the share was first opened, kept in the metadata (check
    // mode: its first request).
    this.started = check ? null : (meta.since ??= Date.now());
    vm.attachShare(tag);
  }

  get busy() {
    return this.pending !== null;
  }

  // After every slice and every operation: the engine's next operations until one has to wait.
  poll() {
    while (!this.pending) {
      const call = this.vm.shareNext();
      if (call === 0) return;
      const done = this.exec(call);
      if (done instanceof Promise) {
        this.counters.asyncOps++;
        this.pending = done.then(() => {
          this.pending = null;
          this.vm.shareDone();
          this.poll();
        });
        return;
      }
      this.vm.shareDone();
    }
  }

  // Writes the metadata file if it changed (the page is being hidden or closed).
  flush() {
    return this.meta.flush();
  }

  // Carries out the operation at `call` (main.zig ShareCall), writing its results there; a
  // promise if it isn't done yet.
  exec(call) {
    const view = new DataView(this.memory.buffer, call, CALL_SIZE);
    const op = OPS[view.getUint32(0, true)];
    this.counters.ops++;
    const finish = (result) => {
      try {
        this.result(view, op, call, result);
      } catch (e) {
        this.fail(view, op, e);
      }
    };
    try {
      const result = this.run(view, op);
      if (result instanceof Promise) return result.then(finish, (e) => this.fail(view, op, e));
      finish(result);
    } catch (e) {
      this.fail(view, op, e);
    }
    return undefined;
  }

  string(view, at) {
    const len = view.getUint32(at + 4, true);
    if (len === 0) return '';
    return this.decoder.decode(new Uint8Array(this.memory.buffer, view.getUint32(at, true), len).slice());
  }

  data(view) {
    return new Uint8Array(this.memory.buffer, view.getUint32(32, true), view.getUint32(36, true));
  }

  // The clock for what the guest does: the host's, in check mode the guest's (its RTC).
  clock(view) {
    const now = this.check ? view.getFloat64(64, true) : Date.now();
    this.started ??= now;
    return { now, check: this.check };
  }

  // The guest's view of `path` from the tree's stat.
  attr(path, host) {
    return this.meta.attr(path, host, { started: this.started, check: this.check });
  }

  stat(path) {
    return then(this.tree.stat(path), (host) => this.attr(path, host));
  }

  // Starts the operation: a value or a promise of one.
  run(view, op) {
    const t = this.tree;
    const path = this.string(view, 8);
    const offset = view.getFloat64(24, true);
    // The metadata file isn't the guest's.
    if (path.charCodeAt(0) === 46 && hidden(path) && op !== 'forget' && op !== 'statfs') {
      throw new FsError(op === 'stat' || op === 'remove' || op === 'readlink' ? 'ENOENT' : 'EACCES');
    }
    switch (op) {
      case 'forget':
        this.listing = null;
        this.clock(view);
        return t.forget();
      case 'stat':
        return this.stat(path);
      case 'walk':
        return this.walk(path, this.string(view, 16).split('/'));
      case 'read':
        return t.read(path, offset, this.data(view));
      case 'write':
        // Only a Map lookup unless the guest set the file's time (or in check mode).
        if (this.check || this.meta.get(path)?.mt) this.meta.written(path, this.clock(view));
        return t.write(path, offset, this.data(view));
      case 'readdir':
        // A new listing when the guest starts from the beginning (or another directory).
        if (offset === 0 || this.listing?.path !== path) return this.list(path);
        return this.listing;
      case 'create': {
        const flags = view.getUint32(4, true);
        const clock = this.clock(view);
        return t.create(path, { excl: (flags & 1) !== 0, trunc: (flags & 2) !== 0 }).then((host) => {
          this.meta.created(path, this.owner(view), clock);
          return this.attr(path, host);
        });
      }
      case 'mkdir': {
        const clock = this.clock(view);
        return t.mkdir(path).then((host) => {
          this.meta.created(path, { ...this.owner(view), dir: true }, clock);
          return this.attr(path, host);
        });
      }
      case 'remove': {
        const clock = this.clock(view);
        return t.remove(path, (view.getUint32(4, true) & 1) !== 0).then(() => this.meta.removed(path, clock));
      }
      case 'rename': {
        const to = this.string(view, 16);
        if (hidden(to)) throw new FsError('EACCES');
        const clock = this.clock(view);
        return t.rename(path, to).then(() => this.renamed(path, to, clock));
      }
      case 'truncate':
        this.meta.written(path, this.clock(view));
        return t.truncate(path, offset);
      case 'fsync':
        return then(t.flush(path), () => this.meta.flush());
      case 'close':
        return t.close(path);
      case 'statfs':
        return t.space();
      case 'setattr':
        return this.setattr(view, path, offset);
      case 'symlink':
        return this.symlink(view, path, this.string(view, 16));
      case 'readlink':
        return this.readlink(view, path);
      case 'mknod':
        return this.mknod(view, path);
      default:
        throw new Error(`share: unknown operation ${view.getUint32(0, true)}`);
    }
  }

  // The new file's mode, owner, group and device number.
  owner(view) {
    return { mode: view.getUint32(72, true), uid: view.getUint32(76, true), gid: view.getUint32(80, true), rdev: view.getFloat64(88, true) };
  }

  // The kinds along the walk (a symbolic link's or a device's from the metadata); the metadata
  // file isn't there for the guest.
  walk(path, names) {
    const paths = [];
    let at = path;
    for (const name of names) {
      if (name === '..') at = at.includes('/') ? at.slice(0, at.lastIndexOf('/')) : '';
      else if (name !== '.') at = at === '' ? name : `${at}/${name}`;
      if (hidden(at)) break;
      paths.push(at);
    }
    return this.tree.walk(path, names.slice(0, paths.length)).then((r) => ({
      kinds: r.kinds.map((kind, i) => this.meta.kind(paths[i], kind)),
      error: r.error ?? (paths.length < names.length ? 'ENOENT' : null),
    }));
  }

  // The directory's entries with the engine's kinds (without the metadata file); the metadata of
  // entries that are gone is dropped.
  list(path) {
    return this.tree.list(path).then((all) => {
      const entries = [];
      const present = new Set();
      for (const e of all) {
        if (path === '' && hidden(e.name)) continue;
        present.add(e.name);
        entries.push({ name: e.name, kind: this.meta.kind(path === '' ? e.name : `${path}/${e.name}`, e.kind) });
      }
      this.meta.prune(path, present);
      return (this.listing = { path, entries });
    });
  }

  // The metadata follows a rename. A directory is renamed by a copy (opfs.js Tree): the times the
  // guest set on the files in it count for the copies.
  async renamed(from, to, clock) {
    this.meta.renamed(from, to, clock);
    for (const [suffix, e] of this.meta.collect(to)) {
      if (e.hm === undefined) continue;
      try {
        e.hm = (await this.tree.stat(to + suffix)).mtime;
      } catch {
        // Gone already: the next listing drops it.
      }
    }
  }

  async setattr(view, path, size) {
    const t = this.tree;
    const valid = view.getUint32(84, true);
    const clock = this.clock(view);
    const host = await t.stat(path);
    if (valid & SET.size) {
      this.meta.written(path, clock);
      await t.truncate(path, size);
    }
    // A time the guest sets counts while the file stays as it is now: its writes are in first.
    let hm;
    if (valid & SET.mtime && host.kind === 'file' && !this.check) {
      await t.close(path);
      hm = (await t.stat(path)).mtime;
    }
    this.meta.setattr(path, host.kind, {
      valid, mode: view.getUint32(72, true), uid: view.getUint32(76, true), gid: view.getUint32(80, true),
      atime: [view.getFloat64(96, true), view.getUint32(112, true)], mtime: [view.getFloat64(104, true), view.getUint32(116, true)],
    }, { ...clock, hm });
  }

  // A symbolic link: a file holding its target.
  async symlink(view, path, target) {
    const t = this.tree;
    const clock = this.clock(view);
    await t.create(path, { excl: true });
    const bytes = this.encoder.encode(target);
    if (bytes.length > 0) await t.write(path, 0, bytes);
    await t.close(path);
    this.meta.created(path, { ...this.owner(view), link: target }, clock);
    return this.attr(path, await t.stat(path));
  }

  readlink(view, path) {
    const e = this.meta.get(path);
    if (e?.l === undefined) throw new FsError('EINVAL');
    const bytes = this.encoder.encode(e.l);
    const out = this.data(view);
    const n = Math.min(bytes.length, out.length);
    out.set(bytes.subarray(0, n));
    return n;
  }

  // A FIFO, socket or device node: an empty file with its type in the metadata.
  async mknod(view, path) {
    const clock = this.clock(view);
    const host = await this.tree.create(path, { excl: true });
    this.meta.created(path, this.owner(view), clock);
    return this.attr(path, host);
  }

  result(view, op, call, r) {
    const attr = (i, a) => {
      const at = CALL_ATTRS + ATTR * i;
      view.setUint32(at, a.kind ?? 0, true);
      view.setUint32(at + 4, a.mode ?? 0, true);
      view.setUint32(at + 8, a.uid ?? 0, true);
      view.setUint32(at + 12, a.gid ?? 0, true);
      view.setFloat64(at + 16, a.size ?? 0, true);
      view.setFloat64(at + 24, a.rdev ?? 0, true);
      for (const [k, t] of [['atime', 0], ['mtime', 1], ['ctime', 2]]) {
        view.setFloat64(at + 32 + 8 * t, a[k]?.[0] ?? 0, true);
        view.setUint32(at + 56 + 4 * t, a[k]?.[1] ?? 0, true);
      }
    };
    switch (op) {
      case 'stat':
      case 'create':
      case 'mkdir':
      case 'symlink':
      case 'mknod':
        attr(0, r);
        break;
      case 'walk':
        r.kinds.forEach((kind, i) => attr(i, { kind }));
        view.setUint32(44, r.kinds.length, true);
        if (r.error) view.setUint32(40, ERRNO[r.error] ?? ERRNO.EIO, true);
        break;
      case 'read':
      case 'write':
      case 'readlink':
        view.setUint32(44, r, true);
        break;
      case 'readdir':
        view.setUint32(44, this.entries(view, r.entries), true);
        break;
      case 'statfs':
        view.setFloat64(48, r.total, true);
        view.setFloat64(56, r.free, true);
        break;
    }
  }

  // Writes the listing's entries from index `offset` as kind, name length, name, while their 9P
  // sizes (24 + the name's length) fit `count`; returns how many.
  entries(view, entries) {
    const out = this.data(view);
    let budget = view.getUint32(36, true);
    let at = 0;
    let n = 0;
    for (const e of entries.slice(view.getFloat64(24, true))) {
      const name = this.encoder.encode(e.name);
      if (name.length > MAX_NAME) continue;
      if (24 + name.length > budget) break;
      budget -= 24 + name.length;
      out[at] = e.kind;
      out[at + 1] = name.length;
      out.set(name, at + 2);
      at += 2 + name.length;
      n++;
    }
    return n;
  }

  fail(view, op, e) {
    const code = errorCode(e);
    this.counters.hostErrors++;
    // TypeMismatchError: a file where a directory was expected, or the other way round.
    const errno = op === 'create' && code === 'ENOTDIR' ? ERRNO.EISDIR : (ERRNO[code] ?? ERRNO.EIO);
    if (errno === ERRNO.EIO) console.warn(`share: ${op}: ${e?.message ?? e}`);
    view.setUint32(40, errno, true);
  }

  stats() {
    return { ...this.vm.shareStats(), ...this.counters, open: this.tree.open.size, meta: this.meta.size, metaSaves: this.meta.counters.saves };
  }
}

