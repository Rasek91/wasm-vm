// The shared directory: a virtio-9p device whose 9P2000.L server is in the engine
// (dev/virtio/p9.zig), and the directory it serves, an OPFS directory or a folder the user picked,
// on vCPU 0's worker (opfs.js Tree, with sharemeta.js Meta for the modes, owners, times and links
// the browser's file systems don't keep). The guest mounts it with
//   mount -t 9p -o trans=virtio share /mnt
//
// The page gets it from its URL's fragment:
//   #share=opfs[:<dir>]&tag=<tag>   the OPFS directory <dir> (default share), made if it isn't there
//                                   (not the OPFS root nor the site's own data, opfs.js guestPath)
//   #share=pick[:new]&tag=<tag>     a folder the user picks: the page waits for a click on its button
//                                   (browsers only show the picker after one), then boots. The folder
//                                   is remembered (its handle in IndexedDB): the next time the page
//                                   boots with it at once if the browser still allows it, else it
//                                   offers it again (a click to allow it) next to the picker; :new
//                                   shows only the picker
//   #share=own&tag=<tag>            an OPFS directory of the image's own (opfs.js ownShare): what an image
//                                   of another site gets by default
//   #share=off                      no shared directory
//   &ro=1                           the guest can only read it
// - tag: the mount tag (default share).
//
// The guest can have more shared folders (shares.js, which the machine's record keeps: no URL names one),
// OPFS directories or picked folders. They are on the same device, each a directory of the first one's root
// by its name, so the guest needs no other mount and they come and go while it runs (`add`, `remove`):
// /root/share/<name> in the demo images, /mnt/<name> after the mount above. An entry of the first folder
// by the name of another can't be seen meanwhile, so none is added over one. The server (p9.zig) knows them
// too: it refuses to write to a read-only one, and to move or link files between two. A picked folder that
// the browser wants permission for again is there but `locked`: everything in it is EACCES until then.
// Without #share= a page booting a Linux kernel shares the OPFS directory share, an image of another
// site gets its own (main.js: not in check mode, and resuming a snapshot only if it had one); the demo images mount it at /root/share
// (build/demo-image.sh) and the page puts files into it and downloads them (sharefiles.js).
//
// vCPU 0's worker (ShareHost): after every slice it asks the engine for the next operation on the
// directory (vm_p9_next: the server answers what it can itself) and carries it out. Operations on
// open files of an OPFS directory are synchronous (sync access handles) and done at once; the others
// are promises, and the next request waits until the operation is done (vm_p9_done).
//
// Hard links (sharemeta.js): a file's other names are empty files on the host, and the operations
// on its data and attributes go to the name holding them (Meta.resolve). Extended attributes are
// kept in the metadata too: a value being read or written lives here, by the guest's fid, between
// the requests (`values`).
import { Tree, FsError, errorCode, guestDirectory, guestPath } from './opfs.js';
import { KIND, Meta, SET, XATTR_TOTAL, hidden, pathHash } from './sharemeta.js';

const DEFAULT_TAG = 'share';
const DEFAULT_DIR = 'share';
const OPS = ['forget', 'stat', 'walk', 'read', 'write', 'readdir', 'create', 'mkdir', 'remove', 'rename', 'truncate',
  'fsync', 'close', 'statfs', 'setattr', 'symlink', 'readlink', 'mknod', 'link', 'xattrwalk', 'xattrcreate',
  'xattrread', 'xattrwrite', 'xattrclunk']; // p9.zig OpKind
const ERRNO = { EPERM: 1, ENOENT: 2, EIO: 5, EBADF: 9, EACCES: 13, EBUSY: 16, EEXIST: 17, EXDEV: 18, ENOTDIR: 20, EISDIR: 21,
  EINVAL: 22, ENOSPC: 28, EROFS: 30, ERANGE: 34, ENAMETOOLONG: 36, ENOTEMPTY: 39, ENODATA: 61 };
// Those that write, and those that make, move or remove the entry they name.
const WRITES = new Set(['write', 'create', 'mkdir', 'remove', 'rename', 'truncate', 'setattr', 'symlink', 'mknod', 'link', 'xattrcreate', 'xattrclunk']);
const ENTRIES = new Set(['create', 'mkdir', 'remove', 'rename', 'symlink', 'mknod', 'link']);
const MAX_NAME = 255;
// Values of extended attributes being read kept at most (by fid; the server doesn't say when it's
// done with one).
const MAX_VALUES = 64;
// main.zig ShareCall: its size and where its attributes start (each ATTR bytes).
const CALL_ATTRS = 128;
const ATTR = 80;
const CALL_SIZE = CALL_ATTRS + 16 * ATTR;

// The #share= of a page that boots a Linux guest without one in its URL (null: none): the OPFS directory share, or
// resuming `snapshot` (its meta.json), one like it had. `own`, `foreign`: as shareOptions'. A VM (its record) that
// was opened from a file has none of the visitor's until they say so (vms.js `noShare`), whatever its snapshots had.
export function defaultShare({ vm = null, snapshot = null, own = null, foreign = false } = {}) {
  if (vm?.noShare) return null;
  const had = snapshot ? snapshot.devices?.share ?? null : 'opfs';
  return had === null ? null : foreign || had === `opfs:${own}` ? 'own' : had.startsWith('opfs') ? had : 'pick';
}

// The page's shared directory from its URL fragment, or null with #share=off. Without #share=:
// `fallback`'s (a #share= value), or null without one. `own`: the image's own directory (opfs.js
// ownShare), `foreign`: it's another site's image, whose `opfs` is its own.
export function shareOptions(hash, fallback = null, { own = null, foreign = false } = {}) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  let share = params.get('share') ?? fallback;
  if (foreign && share === 'opfs') share = 'own';
  if (share === null || share === 'off') return null;
  const tag = params.get('tag') ?? DEFAULT_TAG;
  const access = params.get('ro') === '1' ? { readOnly: true } : {};
  const bytes = new TextEncoder().encode(tag).length;
  if (bytes < 1 || bytes > 64) throw new Error(`&tag= must be 1 to 64 bytes, not ${JSON.stringify(tag)}`);
  if (share === 'pick' || share === 'pick:new') return { kind: 'pick', tag, name: 'a picked folder', fresh: share === 'pick:new', ...access };
  if (share === 'own' && own) return { kind: 'opfs', dir: own, tag, name: `opfs:${own}`, ...access };
  const m = /^opfs(?::(.*))?$/.exec(share);
  if (!m) throw new Error(`#share= must be opfs, opfs:<dir>, own, pick, pick:new or off, not ${share}`);
  let dir;
  try {
    dir = guestPath(m[1] ?? DEFAULT_DIR);
  } catch (e) {
    throw new Error(`${e.message} (#share=${share})`);
  }
  return { kind: 'opfs', dir, tag, name: `opfs:${dir}`, ...access };
}

// The picked folder's handle, kept in IndexedDB across reloads (and those of shares.js).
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

// Runs `f(the store)`, an IndexedDB request; resolves to its result.
export async function stored(mode, f) {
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

// The permission a folder needs, and whether the browser gives it without asking: 'granted', 'prompt' or
// 'denied'.
export const accessMode = (readOnly) => ({ mode: readOnly ? 'read' : 'readwrite' });
export const permissionOf = async (handle, readOnly) => (handle.queryPermission ? handle.queryPermission(accessMode(readOnly)).catch(() => 'denied') : 'granted');

// Main thread: the folder to share (read and write permission, or read alone for `readOnly`): the remembered one if the browser
// still allows it (unless `fresh`), else the one the user picks with `button` or allows again with
// `again` (offered with the remembered folder's name). Resolves to { handle, remembered }.
export async function pickFolder(button, again, { fresh = false, readOnly = false, status = () => {} } = {}) {
  const saved = fresh ? null : await rememberedFolder();
  if (saved && (await permissionOf(saved, readOnly)) === 'granted') return { handle: saved, remembered: true };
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
        const handle = await showDirectoryPicker({ id: 'wasm-vm-share', ...accessMode(readOnly) });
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
        const permission = saved.requestPermission ? await saved.requestPermission(accessMode(readOnly)) : 'granted';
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
  // (A sync access handle would lock the files of a read-only one.)
  if (share.kind === 'opfs') return new Tree(await guestDirectory(share.dir), { sync: !share.readOnly });
  if ((await permissionOf(share.handle, share.readOnly)) !== 'granted') {
    throw new Error(`share: no permission to ${share.readOnly ? 'read' : 'write to'} ${share.handle.name}`);
  }
  return new Tree(share.handle);
}

// `f(v)`, at once if `v` isn't a promise.
function then(v, f) {
  return v instanceof Promise ? v.then(f) : f(v);
}

// The first name of `path`, and the rest.
function at(path) {
  const slash = path.indexOf('/');
  return slash < 0 ? [path, ''] : [path.slice(0, slash), path.slice(slash + 1)];
}

// The new file's mode, owner, group and device number.
function owner(view) {
  return { mode: view.getUint32(72, true), uid: view.getUint32(76, true), gid: view.getUint32(80, true), rdev: view.getFloat64(88, true) };
}

// vCPU 0's worker: one shared folder, a Tree and its Meta, and what the engine's operations do in it
// (paths relative to it). `name`: '' for the first one, whose directory is the root.
class Folder {
  constructor(host, name, tree, meta, { id = '', readOnly = false } = {}) {
    Object.assign(this, { host, name, tree, meta, id, readOnly });
    // The time of what has no time of its own (directories the guest hasn't changed; in check mode
    // files it hasn't written): when the share was first opened, kept in the metadata (check
    // mode: its first request).
    this.started = host.check ? null : (meta.since ??= Date.now());
  }

  // Lets go of the files, the last writes and the metadata written.
  async close() {
    await this.tree.forget();
    await this.meta.flush();
  }

  // The clock for what the guest does: the host's, in check mode the guest's (its RTC).
  clock(view) {
    const { check } = this.host;
    const now = check ? view.getFloat64(64, true) : Date.now();
    this.started ??= now;
    return { now, check };
  }

  // The inode number the names of a hard-linked file share (sharemeta.js `i`), as the guest sees it: it is
  // made from a path, and another folder has the same paths.
  inode(ino) {
    return ino && this.name ? pathHash(`${this.name}\0${ino}`) : ino;
  }

  // The guest's view of `path` from the tree's stat.
  attr(path, host) {
    const a = this.meta.attr(path, host, { started: this.started, check: this.host.check });
    return { ...a, ino: this.inode(a.ino) };
  }

  stat(path) {
    return then(this.tree.stat(this.meta.resolve(path)), (host) => this.attr(path, host));
  }

  // Starts the operation: a value or a promise of one. `path` and `to` (a rename's or link's) are in this
  // folder, `text` the operation's other text.
  run(view, op, path, to, text) {
    const t = this.tree;
    const offset = view.getFloat64(24, true);
    // The metadata file isn't the guest's.
    if (path.charCodeAt(0) === 46 && hidden(path)) {
      throw new FsError(op === 'stat' || op === 'remove' || op === 'readlink' ? 'ENOENT' : 'EACCES');
    }
    switch (op) {
      case 'stat':
        return this.stat(path);
      case 'read':
        return t.read(this.meta.resolve(path), offset, this.host.data(view));
      case 'write': {
        const data = this.meta.resolve(path);
        // Only Map lookups unless the guest set the file's time (or in check mode).
        if (this.host.check || this.meta.get(data)?.mt) this.meta.written(data, this.clock(view));
        return t.write(data, offset, this.host.data(view));
      }
      case 'readdir':
        return this.list(path);
      case 'create': {
        const flags = view.getUint32(4, true);
        const clock = this.clock(view);
        const linked = this.meta.get(path);
        if ((flags & 1) === 0 && (linked?.h !== undefined || linked?.ln)) {
          // An open of another name of a hard-linked file: its data and attributes stay.
          const data = this.meta.resolve(path);
          if (flags & 2) this.meta.written(data, clock);
          return t.create(data, { trunc: (flags & 2) !== 0 }).then((host) => this.attr(path, host));
        }
        return t.create(path, { excl: (flags & 1) !== 0, trunc: (flags & 2) !== 0 }).then((host) => {
          this.meta.created(path, owner(view), clock);
          return this.attr(path, host);
        });
      }
      case 'mkdir': {
        const clock = this.clock(view);
        return t.mkdir(path).then((host) => {
          this.meta.created(path, { ...owner(view), dir: true }, clock);
          return this.attr(path, host);
        });
      }
      case 'remove':
        return this.remove(path, (view.getUint32(4, true) & 1) !== 0, this.clock(view));
      case 'rename':
        if (hidden(to)) throw new FsError('EACCES');
        return this.rename(path, to, this.clock(view));
      case 'truncate': {
        const data = this.meta.resolve(path);
        this.meta.written(data, this.clock(view));
        return t.truncate(data, offset);
      }
      case 'fsync':
        return then(t.flush(this.meta.resolve(path)), () => this.meta.flush());
      case 'close':
        return t.close(this.meta.resolve(path));
      case 'setattr':
        return this.setattr(view, path, offset);
      case 'symlink':
        return this.symlink(view, path, text);
      case 'readlink':
        return this.readlink(view, path);
      case 'mknod':
        return this.mknod(view, path);
      case 'link':
        if (hidden(to)) throw new FsError('EACCES');
        return this.link(path, to, this.clock(view));
      case 'xattrwalk':
        return this.xattrwalk(view, path, text);
      case 'xattrcreate':
        return this.xattrcreate(view, path, text, offset);
      case 'xattrclunk':
        return this.xattrclunk(view, path);
      default:
        throw new Error(`share: unknown operation ${view.getUint32(0, true)}`);
    }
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
      return entries;
    });
  }

  // Removes a file, or (`dir`) an empty directory. A hard-linked file's data moves to its next
  // name if this name held it; another name is just removed.
  async remove(path, dir, clock) {
    const heir = dir ? null : this.meta.heir(path);
    if (heir !== null) {
      await this.tree.rename(path, heir);
      this.meta.promoted(path, heir, clock);
      return;
    }
    await this.tree.remove(path, dir);
    this.meta.removed(path, clock);
  }

  // Moves `from` to `to` (POSIX rename): nothing if both are names of one file; a hard-linked
  // file's data that was at `to` moves to its next name first.
  async rename(from, to, clock) {
    if (from !== to && this.meta.resolve(from) === this.meta.resolve(to) && (this.meta.get(from)?.h !== undefined || this.meta.get(to)?.h !== undefined)) return;
    const heir = this.meta.heir(to);
    if (heir !== null) {
      await this.tree.rename(to, heir);
      this.meta.promoted(to, heir, clock);
    }
    await this.tree.rename(from, to);
    await this.renamed(from, to, clock);
  }

  // `to` becomes another name of the file `from`: an empty file on the host.
  async link(from, to, clock) {
    const data = this.meta.resolve(from);
    const host = await this.tree.stat(data);
    if (host.kind === 'directory') throw new FsError('EPERM');
    await this.tree.create(to, { excl: true });
    this.meta.linked(data, to, clock);
  }

  // Extended attribute `name` of `path` ('' the list of names): kept for the fid, its size.
  xattrwalk(view, path, name) {
    return then(this.tree.stat(this.meta.resolve(path)), () => {
      const value = this.meta.xattr(path, name);
      if (value === undefined) throw new FsError('ENODATA');
      this.host.keep(view.getUint32(120, true), value);
      return value.length;
    });
  }

  // Attribute `name` of `path` is to be `size` bytes, written through the fid (flags: 1
  // XATTR_CREATE, 2 XATTR_REPLACE).
  xattrcreate(view, path, name, size) {
    const flags = view.getUint32(4, true);
    const there = this.meta.xattr(path, name) !== undefined;
    if (flags & 1 && there) throw new FsError('EEXIST');
    if (flags & 2 && !there) throw new FsError('ENODATA');
    if (size + name.length > XATTR_TOTAL) throw new FsError('ENOSPC');
    return then(this.tree.stat(this.meta.resolve(path)), () => {
      this.host.keep(view.getUint32(120, true), { name, bytes: new Uint8Array(size), end: 0 });
      return 0;
    });
  }

  // The fid written to was clunked: the value is set (an empty one removes the attribute).
  xattrclunk(view, path) {
    const fid = view.getUint32(120, true);
    const w = this.host.values.get(fid);
    this.host.values.delete(fid);
    if (!w || w instanceof Uint8Array) throw new FsError('EBADF');
    if (w.end !== w.bytes.length) throw new FsError('EINVAL');
    this.meta.setXattr(path, w.name, w.bytes.length > 0 ? w.bytes : null, this.clock(view));
    return 0;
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

  async setattr(view, name, size) {
    const t = this.tree;
    const path = this.meta.resolve(name);
    const valid = view.getUint32(84, true);
    const clock = this.clock(view);
    const host = await t.stat(path);
    if (valid & SET.size) {
      this.meta.written(path, clock);
      await t.truncate(path, size);
    }
    // A time the guest sets counts while the file stays as it is now: its writes are in first.
    let hm;
    if (valid & SET.mtime && host.kind === 'file' && !this.host.check) {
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
    const bytes = this.host.encoder.encode(target);
    if (bytes.length > 0) await t.write(path, 0, bytes);
    await t.close(path);
    this.meta.created(path, { ...owner(view), link: target }, clock);
    return this.attr(path, await t.stat(path));
  }

  readlink(view, path) {
    const e = this.meta.inode(path);
    if (e?.l === undefined) throw new FsError('EINVAL');
    const bytes = this.host.encoder.encode(e.l);
    const out = this.host.data(view);
    const n = Math.min(bytes.length, out.length);
    out.set(bytes.subarray(0, n));
    return n;
  }

  // A FIFO, socket or device node: an empty file with its type in the metadata.
  async mknod(view, path) {
    const clock = this.clock(view);
    const host = await this.tree.create(path, { excl: true });
    this.meta.created(path, owner(view), clock);
    return this.attr(path, host);
  }
}

// A picked folder the browser wants permission for again: its directory is there, and nothing in it can
// be had.
class LockedFolder {
  constructor(name, { id, readOnly }) {
    Object.assign(this, { name, id, readOnly, locked: true });
  }

  run(view, op, path) {
    if (op === 'stat' && path === '') return { kind: KIND.directory, mode: 0, mtime: [Math.floor(Date.now() / 1000), 0] };
    throw new FsError('EACCES');
  }
}

// vCPU 0's worker: carries out the engine's operations on the shared folders.
export class ShareHost {
  // The shared directory `share` (shareOptions', with `handle` for pick, and `more`: shares.js's ones of the
  // machine) as a ShareHost; `check`: check mode (times from the guest's clock). `problems`: what of
  // `more` can't be shared, [{ name, why }].
  static async open(vm, memory, share, { check = false } = {}) {
    const tree = await openTree(share);
    const { readOnly = false } = share;
    const host = new ShareHost(vm, memory, tree, share.tag, { meta: await Meta.open(tree.root, { readOnly }), check, readOnly });
    for (const m of share.more ?? []) await host.add(m).catch((e) => host.problems.push({ name: m.name, why: e.message }));
    return host;
  }

  constructor(vm, memory, tree, tag, { meta = new Meta(tree.root), check = false, readOnly = false } = {}) {
    Object.assign(this, { vm, memory, check });
    this.decoder = new TextDecoder();
    this.encoder = new TextEncoder();
    this.pending = null; // the operation in progress (a promise), if any
    this.waiting = []; // what `between` runs once it's done
    this.listing = null; // { path, entries }: the directory being read
    this.values = new Map(); // fid -> extended attribute value being read (bytes) or written
    this.counters = { ops: 0, asyncOps: 0, hostErrors: 0 };
    this.problems = [];
    this.main = new Folder(this, '', tree, meta, { readOnly });
    this.folders = new Map([['', this.main]]); // by name
    vm.attachShare(tag);
    if (readOnly) vm.share('', true);
  }

  get tree() {
    return this.main.tree;
  }

  get meta() {
    return this.main.meta;
  }

  // Runs `f` when no operation is in progress: the engine takes no change of the shares meanwhile.
  between(f) {
    if (!this.pending) return f();
    return new Promise((resolve, reject) => {
      this.waiting.push(() => {
        try {
          resolve(f());
        } catch (e) {
          reject(e);
        }
      });
    });
  }

  // Shares one more folder, { name, id, kind, dir or handle, readOnly, locked }; one of the same `id` that
  // was locked takes its place, and what the guest has open there goes on.
  async add(share) {
    const { name, id, readOnly = false } = share;
    if (await this.main.tree.exists(this.main.tree.root, name)) throw new Error(`the first shared folder has a file or folder named ${name}`);
    let folder;
    if (share.locked) {
      folder = new LockedFolder(name, share);
    } else {
      const tree = await openTree(share);
      folder = new Folder(this, name, tree, await Meta.open(tree.root, { readOnly }), { id, readOnly });
    }
    await this.between(() => {
      const old = this.folders.get(name);
      if (old && !(old.locked && old.id === id)) throw new Error(`there is a shared folder named ${name}`);
      this.vm.share(name, readOnly);
      this.folders.set(name, folder);
      this.main.tree.forgetUnder(name);
    });
  }

  // Takes the folder `name` away from the guest: what it has open there answers with errors, what it wrote is
  // in the files.
  async remove(name) {
    const folder = this.folders.get(name);
    if (!folder || folder === this.main) return;
    await this.between(() => {
      this.vm.unshare(name);
      this.folders.delete(name);
    });
    if (!folder.locked) await folder.close();
  }

  // The machine was resumed from a snapshot that had the shares `had` ([{ name, id }]) besides the first
  // one: what its guest had open in one that isn't there now, or whose name is another folder's now, answers
  // with errors (never with another folder's files). `imported`: from another browser maybe, whose
  // storage has other folders under the same names. Returns [{ name, other }] of those.
  resumed(had, { imported = false } = {}) {
    const same = (id) => (imported && `${id}`.startsWith('opfs:') ? null : id);
    const then = new Map((Array.isArray(had) ? had : []).filter((s) => typeof s?.name === 'string' && s.name && !s.name.includes('/')).map((s) => [s.name, same(s.id)]));
    const names = new Set([...then.keys(), ...this.folders.keys()]);
    const changed = [];
    for (const name of names) {
      const now = this.folders.get(name);
      if (now === this.main || (now && then.get(name) === now.id) || this.encoder.encode(name).length > MAX_NAME) continue;
      this.vm.unshare(name);
      if (now) this.vm.share(name, now.readOnly);
      if (then.has(name)) changed.push({ name, other: !!now });
    }
    return changed;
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
          for (const f of this.waiting.splice(0)) f();
          this.poll();
        });
        return;
      }
      this.vm.shareDone();
    }
  }

  // The folders that can be used.
  opened() {
    return [...this.folders.values()].filter((f) => !f.locked);
  }

  // Writes the metadata files that changed (the page is being hidden or closed).
  flush() {
    return Promise.all(this.opened().map((f) => f.meta.flush()));
  }

  // Lets go of every file (the machine is off).
  close() {
    return Promise.all(this.opened().map((f) => f.close()));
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

  // The folder that `path` is in, and the path there.
  place(path) {
    if (this.folders.size > 1) {
      const [name, rest] = at(path);
      const folder = this.folders.get(name);
      if (folder && folder !== this.main) return [folder, rest];
    }
    return [this.main, path];
  }

  // Starts the operation: a value or a promise of one.
  run(view, op) {
    const offset = view.getFloat64(24, true);
    switch (op) {
      case 'forget':
        this.listing = null;
        this.values.clear();
        return Promise.all(this.opened().map((f) => {
          f.clock(view);
          return f.tree.forget();
        }));
      case 'walk':
        return this.walk(this.string(view, 8), this.string(view, 16).split('/'));
      case 'statfs':
        return this.main.tree.space();
      case 'xattrread': {
        const value = this.values.get(view.getUint32(120, true));
        if (!(value instanceof Uint8Array)) throw new FsError('EBADF');
        const out = this.data(view);
        const bytes = value.subarray(Math.min(offset, value.length), Math.min(offset + out.length, value.length));
        out.set(bytes);
        return bytes.length;
      }
      case 'xattrwrite': {
        const w = this.values.get(view.getUint32(120, true));
        if (!w || w instanceof Uint8Array) throw new FsError('EBADF');
        const src = this.data(view);
        if (offset + src.length > w.bytes.length) throw new FsError('ENOSPC');
        w.bytes.set(src, offset);
        w.end = Math.max(w.end, offset + src.length);
        return src.length;
      }
    }
    const path = this.string(view, 8);
    const text = this.string(view, 16);
    // A new listing when the guest starts from the beginning (or another directory).
    if (op === 'readdir' && offset !== 0 && this.listing?.path === path) return this.listing;
    const [folder, inside] = this.place(path);
    let to = '';
    // (The server refuses these before: here so that no mistake of one of the two writes to a folder.)
    if (folder.readOnly && WRITES.has(op)) throw new FsError('EROFS');
    if (inside === '' && folder !== this.main && ENTRIES.has(op)) throw new FsError('EBUSY');
    if (op === 'rename' || op === 'link') {
      const [other, there] = this.place(text);
      if (other !== folder) throw new FsError('EXDEV');
      to = there;
    }
    const result = folder.run(view, op, inside, to, text);
    return op === 'readdir' ? result.then((entries) => (this.listing = { path, entries: path === '' ? this.withShares(entries) : entries })) : result;
  }

  // The root's entries and the shares that are directories of it.
  withShares(entries) {
    if (this.folders.size === 1) return entries;
    const shares = [...this.folders.keys()].filter((name) => name).map((name) => ({ name, kind: KIND.directory }));
    return [...entries.filter((e) => !this.folders.has(e.name)), ...shares];
  }

  // The kinds along the walk (a symbolic link's or a device's from the metadata); the metadata
  // file isn't there for the guest.
  async walk(path, names) {
    const kinds = [];
    const inos = [];
    const ends = (error) => ({ kinds, inos, error });
    let p = path;
    for (const name of names) {
      if (name === '..') p = p.includes('/') ? p.slice(0, p.lastIndexOf('/')) : '';
      else if (name !== '.') p = p === '' ? name : `${p}/${name}`;
      const [folder, inside] = this.place(p);
      if (inside === '') {
        kinds.push(KIND.directory);
        inos.push(undefined);
        continue;
      }
      if (folder.locked) return ends('EACCES');
      if (hidden(inside)) return ends('ENOENT');
      const r = await folder.tree.walk('', [inside]);
      if (r.error) return ends(r.error);
      kinds.push(folder.meta.kind(inside, r.kinds[0]));
      inos.push(folder.inode(folder.meta.ino(inside)));
    }
    return ends(null);
  }

  keep(fid, value) {
    this.values.delete(fid);
    this.values.set(fid, value);
    // The oldest values read go (one being written stays until its clunk).
    for (const [f, v] of this.values) {
      if (this.values.size <= MAX_VALUES) break;
      if (v instanceof Uint8Array) this.values.delete(f);
    }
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
      view.setUint32(at + 68, a.nlink ?? 0, true);
      view.setUint32(at + 72, a.ino ? parseInt(a.ino.slice(8), 16) : 0, true);
      view.setUint32(at + 76, a.ino ? parseInt(a.ino.slice(0, 8), 16) : 0, true);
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
        r.kinds.forEach((kind, i) => attr(i, { kind, ino: r.inos[i] }));
        view.setUint32(44, r.kinds.length, true);
        if (r.error) view.setUint32(40, ERRNO[r.error] ?? ERRNO.EIO, true);
        break;
      case 'read':
      case 'write':
      case 'readlink':
      case 'xattrwalk':
      case 'xattrread':
      case 'xattrwrite':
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
    const open = this.opened().reduce((n, f) => n + f.tree.open.size, 0);
    return { ...this.vm.shareStats(), ...this.counters, shares: this.folders.size, open, meta: this.meta.size, metaSaves: this.meta.counters.saves };
  }
}

