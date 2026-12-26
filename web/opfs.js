// The origin private file system (OPFS) and the File System Access API: directories by path, and
// `Tree`, the files under a directory handle (an OPFS directory, or a folder the user picked with
// showDirectoryPicker) addressed by path with POSIX-like operations. The shared directory
// (share.js) runs on it; it doesn't know about 9P.
//
// Paths are relative to the tree's directory, '/'-separated, without a leading '/'; '' is the
// directory itself. Errors are FsErrors with a POSIX code (`errorCode` maps the API's
// DOMExceptions too).
//
// File contents, in a dedicated worker with an OPFS directory (`sync`): through sync access
// handles, kept open per file (at most `maxOpen`, the least recently used closed first) until
// `close`. Their reads, writes, truncations and sizes are synchronous: those calls return values
// rather than promises while the handle is open. A handle locks its file: other contexts can read
// it (getFile) but not write, move or remove it until it's closed.
// Otherwise (a picked folder: no sync access handles): reads through File slices (the File kept
// while the file is open and unchanged: a File that changed since says NotReadableError; small
// reads take READ_AHEAD bytes, the next reads come from those), writes through a writable stream
// per file (adjacent small writes joined up to WRITE_BEHIND bytes) that stays open until another
// kind of operation on the file, `close` or `flush` commits it (the browser writes a swap file and
// puts it in place then).
//
// Chrome has no move() for directories: renaming one copies it and removes the original.

export class FsError extends Error {
  constructor(code, message = code) {
    super(message);
    this.code = code;
  }
}

// The POSIX error code ('ENOENT', ...) for an error of this file or of the API.
export function errorCode(e) {
  if (e instanceof FsError) return e.code;
  switch (e?.name) {
    case 'NotFoundError':
      return 'ENOENT';
    case 'TypeMismatchError':
      return 'ENOTDIR';
    case 'InvalidModificationError':
      return 'ENOTEMPTY';
    case 'NoModificationAllowedError':
      return 'EBUSY';
    case 'NotAllowedError':
    case 'SecurityError':
      return 'EACCES';
    case 'QuotaExceededError':
      return 'ENOSPC';
    case 'TypeError':
      return 'EINVAL';
    default:
      return 'EIO';
  }
}

// { files, bytes } under a directory handle (null: none).
export async function usage(dir) {
  const out = { files: 0, bytes: 0 };
  if (!dir) return out;
  for await (const h of dir.values()) {
    if (h.kind === 'directory') {
      const u = await usage(h);
      out.files += u.files;
      out.bytes += u.bytes;
    } else {
      out.files++;
      out.bytes += (await h.getFile()).size;
    }
  }
  return out;
}

// The OPFS directory at `path` (made if it isn't there, with `create`).
export async function opfsDirectory(path = '', create = true) {
  let dir = await navigator.storage.getDirectory();
  for (const name of path.split('/').filter((n) => n !== '' && n !== '.')) {
    dir = await dir.getDirectoryHandle(name, { create });
  }
  return dir;
}

// The OPFS directories the site keeps its own data in: wasm-vm (disk overlays, snapshots, OCI
// images, the fetch network's CA with its secret key: snapshot.js, oci.js, fetch-worker.js),
// replay-logs (what was typed into recorded machines, replay.js) and shares (the shared folders of
// other sites' images, one each: ownShare). A new one goes in here too.
const SITE_DIRS = ['wasm-vm', 'replay-logs', 'shares'];

// `name` as a file system may take it: some don't tell the case, ignore invisible characters or
// drop spaces and dots at the end.
export const fold = (name) => name.normalize('NFKC').replace(/\p{Default_Ignorable_Code_Point}/gu, '').toLowerCase().trim().replace(/[\s.]+$/, '');

// The OPFS directory a guest may get as its shared directory: `path` (a link's #share=opfs:, a
// form's or a snapshot's) without its empty and '.' components. Throws for what no guest may read or
// write: the OPFS root and the site's own directories, with everything under them.
export function guestPath(path) {
  const names = path.split('/').filter((n) => n !== '' && n !== '.');
  if (names.length === 0) throw new FsError('EACCES', 'the shared folder needs a name: the browser\'s whole storage of this site isn\'t shared');
  if (names.some((n) => fold(n) === '' || n.includes('\\'))) throw new FsError('EACCES', `the shared folder can't be ${JSON.stringify(path)}`);
  if (SITE_DIRS.includes(fold(names[0]))) {
    throw new FsError('EACCES', `the folder ${JSON.stringify(names[0])} has this site's own data (disks, snapshots, keys, other images' folders) and isn't shared: use another name`);
  }
  return names.join('/');
}

// The name of an image's own shared directory (#share=own, the default for an image of another site),
// from the SHA-256 (hex) of what names the image (trust.js `place`). Only the page makes these names:
// guestPath refuses them in a link or a snapshot.
export const ownShare = (hash) => `shares/${hash}`;

// The shared directory at `path` (a guestPath, or an ownShare), made if it isn't there. Everything
// that opens one goes through this, the workers too: they don't rely on the page having checked its name.
export async function guestDirectory(path) {
  return opfsDirectory(/^shares\/[0-9a-f]{64}$/.test(path) ? path : guestPath(path));
}

// The OPFS file `path` a disk's chunks may be read from (packLoader): the pack of an image
// the page pulled (oci-worker.js), nothing else. Throws for any other, whoever asks.
export function packPath(path) {
  if (typeof path !== 'string' || !/^wasm-vm\/oci\/images\/[0-9a-f]{64}\/chunks$/.test(path)) {
    throw new FsError('EACCES', `${JSON.stringify(path)} isn't a disk the page pulled`);
  }
  return path;
}

// A disk of the page's OCI pull (oci.js): its chunks in a file of OPFS, `pack`, chunk i in slot
// `slots[i]`, the slot at `offsets[slot]` up to the next one's (compressed: the disk's
// `compression` says how, and Disk decompresses), or (older builds) a chunk's size each, slot k
// at k * the chunk size.
export async function packLoader({ pack, slots, offsets = null, chunk_size: chunkSize }) {
  const names = packPath(pack).split('/');
  const name = names.pop();
  const file = await (await (await opfsDirectory(names.join('/'), false)).getFileHandle(name)).getFile();
  return async (i) => {
    const s = slots[i];
    const [at, end] = offsets ? [offsets[s], offsets[s + 1]] : [s * chunkSize, (s + 1) * chunkSize];
    return file.slice(at, end).arrayBuffer();
  };
}

// Whether this context can open sync access handles (a dedicated worker).
export function syncAccess() {
  return typeof FileSystemFileHandle !== 'undefined' && typeof FileSystemFileHandle.prototype.createSyncAccessHandle === 'function';
}

// Removes the OPFS entry at `path` and everything under it (nothing if it isn't there). A file
// with a sync access handle open somewhere can't be removed: that's retried for `waitMs` (a
// reloaded page's old worker may still be closing its handles), then it's an EBUSY.
export async function opfsRemove(path, { waitMs = 3000 } = {}) {
  const names = path.split('/').filter((n) => n !== '');
  const name = names.pop();
  let dir;
  try {
    dir = await opfsDirectory(names.join('/'), false);
  } catch (e) {
    if (errorCode(e) === 'ENOENT') return;
    throw e;
  }
  for (const deadline = performance.now() + waitMs; ;) {
    try {
      await dir.removeEntry(name, { recursive: true });
      return;
    } catch (e) {
      const code = errorCode(e);
      if (code === 'ENOENT') return;
      if (code !== 'EBUSY' || performance.now() > deadline) throw new FsError(code, `${path}: ${e.message}`);
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }
}

// Files of an OPFS directory through sync access handles (a dedicated worker), by name: the disk
// overlays (disk.js Overlay's store) and the snapshots (snapshot.js). Reads and writes are
// synchronous and go straight between the file and the memory (shared memory too, bounced through
// a buffer of its own where the browser doesn't take that).
export class SyncFiles {
  // Opens (with `create`: makes) the files `names` in the OPFS directory `path`. A file another
  // context has open is retried for `waitMs`, then it's an EBUSY.
  static async open(path, names, { create = true, waitMs = 3000 } = {}) {
    const dir = await opfsDirectory(path, create);
    const files = new SyncFiles(path);
    try {
      for (const name of names) {
        const handle = await dir.getFileHandle(name, { create });
        for (const deadline = performance.now() + waitMs; ;) {
          try {
            files.handles.set(name, await handle.createSyncAccessHandle());
            break;
          } catch (e) {
            if (errorCode(e) !== 'EBUSY' || performance.now() > deadline) throw new FsError(errorCode(e), `${path}/${name}: ${e.message}`);
            await new Promise((resolve) => setTimeout(resolve, 50));
          }
        }
      }
    } catch (e) {
      files.close();
      throw e;
    }
    return files;
  }

  constructor(path) {
    this.path = path;
    this.handles = new Map(); // name -> FileSystemSyncAccessHandle
    this.persistent = true;
    this.direct = true; // the handles take views of shared memory
    this.bounce = null;
  }

  handle(name) {
    const h = this.handles.get(name);
    if (!h) throw new FsError('ENOENT', `${this.path}/${name}: not open`);
    return h;
  }

  size(name) {
    return this.handle(name).getSize();
  }

  // Bytes read (fewer than dst.length past the end of the file).
  read(name, at, dst) {
    return this.io(name, at, dst, false);
  }

  write(name, at, src) {
    const n = this.io(name, at, src, true);
    if (n !== src.length) throw new FsError('ENOSPC', `${this.path}/${name}: wrote ${n} of ${src.length} bytes`);
    return n;
  }

  io(name, at, view, write) {
    const h = this.handle(name);
    const shared = typeof SharedArrayBuffer !== 'undefined' && view.buffer instanceof SharedArrayBuffer;
    if (!shared || this.direct) {
      try {
        return write ? h.write(view, { at }) : h.read(view, { at });
      } catch (e) {
        if (!shared || !(e instanceof TypeError)) throw e;
        this.direct = false;
      }
    }
    this.bounce ??= new Uint8Array(4 << 20);
    let done = 0;
    while (done < view.length) {
      const n = Math.min(view.length - done, this.bounce.length);
      const b = this.bounce.subarray(0, n);
      if (write) {
        b.set(view.subarray(done, done + n));
        const k = h.write(b, { at: at + done });
        done += k;
        if (k < n) break;
      } else {
        const k = h.read(b, { at: at + done });
        view.set(b.subarray(0, k), done);
        done += k;
        if (k < n) break;
      }
    }
    return done;
  }

  truncate(name, size) {
    this.handle(name).truncate(size);
  }

  // File `name` durable (all of them without one).
  flush(name = null) {
    for (const h of name === null ? this.handles.values() : [this.handle(name)]) h.flush();
  }

  close() {
    for (const h of this.handles.values()) {
      try {
        h.close();
      } catch {
        // Closed already.
      }
    }
    this.handles.clear();
  }
}

const MAX_HANDLES = 4096; // cached handles by path, beyond which the cache starts over
const READ_AHEAD = 256 << 10; // a picked folder's file is read at least this much at a time
const WRITE_BEHIND = 1 << 20; // and written: adjacent writes are held back up to this much

function parentOf(path) {
  const slash = path.lastIndexOf('/');
  return slash < 0 ? '' : path.slice(0, slash);
}

function nameOf(path) {
  return path.slice(path.lastIndexOf('/') + 1);
}

function under(path, prefix) {
  return prefix === '' || path === prefix || path.startsWith(`${prefix}/`);
}

export class Tree {
  // `root`: a FileSystemDirectoryHandle with write permission.
  constructor(root, { sync = false, maxOpen = 64 } = {}) {
    Object.assign(this, { root, maxOpen });
    this.sync = sync && syncAccess();
    this.handles = new Map([['', root]]); // path -> FileSystemHandle
    this.open = new Map(); // path -> { access } or { writable, size, held }, with mtime; least recently used first
    this.snapshots = new Map(); // path -> the File a picked folder's file is read through
    // Directories have no time of their own in the API.
    this.started = Date.now();
  }

  // { kind: 'file' | 'directory', size, mtime (ms) }.
  stat(path) {
    const o = this.open.get(path);
    if (o?.access) return { kind: 'file', size: o.access.getSize(), mtime: o.mtime };
    return this.again(path, async () => {
      await this.commit(path);
      const h = await this.handle(path);
      if (h.kind === 'directory') return { kind: 'directory', size: 0, mtime: this.started };
      const f = await h.getFile();
      return { kind: 'file', size: f.size, mtime: f.lastModified };
    });
  }

  // From `path`, the kinds of what each name leads to ('..' goes up, '.' stays), until one isn't
  // there: { kinds, error } (error: the code for the name after the last kind, or null).
  async walk(path, names) {
    const kinds = [];
    let at = path;
    for (const name of names) {
      if (name === '..') at = parentOf(at);
      else if (name !== '.') at = at === '' ? name : `${at}/${name}`;
      try {
        kinds.push((await this.again(at, () => this.handle(at))).kind);
      } catch (e) {
        return { kinds, error: errorCode(e) };
      }
    }
    return { kinds, error: null };
  }

  // The directory's entries, sorted by name: [{ name, kind }].
  list(path) {
    return this.again(path, async () => {
      const dir = await this.directory(path);
      const entries = [];
      for await (const [name, h] of dir.entries()) {
        this.remember(path === '' ? name : `${path}/${name}`, h);
        entries.push({ name, kind: h.kind });
      }
      return entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    });
  }

  // Reads into `dst` (a Uint8Array, shared memory too) from `offset`; returns the bytes read.
  read(path, offset, dst) {
    const o = this.used(path);
    if (o?.access) return o.access.read(dst, { at: offset });
    return this.again(path, async () => {
      if (this.sync) return (await this.access(path)).access.read(dst, { at: offset });
      await this.commit(path);
      let bytes;
      try {
        bytes = await this.slice(path, offset, dst.length);
      } catch (e) {
        // Changed outside since the File was taken: a new one.
        if (e?.name !== 'NotReadableError' || !this.snapshots.delete(path)) throw e;
        bytes = await this.slice(path, offset, dst.length);
      }
      dst.set(bytes);
      return bytes.length;
    });
  }

  // Writes `src` (a Uint8Array, shared memory too) at `offset`; returns the bytes written.
  write(path, offset, src) {
    const o = this.used(path);
    if (o?.access) return this.syncWrite(o, offset, src);
    return this.again(path, async () => {
      if (this.sync) return this.syncWrite(await this.access(path), offset, src);
      const w = await this.writable(path);
      this.snapshots.delete(path);
      // Streams don't take views of shared memory. A write right after the ones held back joins
      // them; a write is about as costly small or large.
      const b = w.held;
      if (b && offset === b.at + b.length && b.length + src.length <= WRITE_BEHIND) {
        b.parts.push(src.slice());
        b.length += src.length;
      } else {
        await this.release(w);
        if (src.length < WRITE_BEHIND) w.held = { at: offset, parts: [src.slice()], length: src.length };
        else await w.writable.write({ type: 'write', position: offset, data: src.slice() });
      }
      w.size = Math.max(w.size, offset + src.length);
      w.mtime = Date.now();
      return src.length;
    });
  }

  // `length` bytes of the file from `offset`, through its kept File. Small reads take READ_AHEAD
  // bytes at once and the next ones come from those (a File read costs about the same small or
  // large: a 4 KiB read at a time would be a few MB/s).
  async slice(path, offset, length) {
    let s = this.snapshots.get(path);
    if (!s) {
      s = { file: await (await this.file(path)).getFile(), at: 0, bytes: null };
      this.snapshots.set(path, s);
      if (this.snapshots.size > this.maxOpen) this.snapshots.delete(this.snapshots.keys().next().value);
    }
    const end = Math.min(offset + length, s.file.size);
    if (s.bytes && offset >= s.at && end <= s.at + s.bytes.length) return s.bytes.subarray(offset - s.at, end - s.at);
    if (length >= READ_AHEAD) return new Uint8Array(await s.file.slice(offset, offset + length).arrayBuffer());
    s.bytes = new Uint8Array(await s.file.slice(offset, offset + READ_AHEAD).arrayBuffer());
    s.at = offset;
    return s.bytes.subarray(0, Math.min(length, s.bytes.length));
  }

  syncWrite(o, offset, src) {
    const n = o.access.write(src, { at: offset });
    o.mtime = Date.now();
    return n;
  }

  truncate(path, size) {
    const o = this.used(path);
    if (o?.access) return this.syncTruncate(o, size);
    return this.again(path, async () => {
      if (this.sync) return this.syncTruncate(await this.access(path), size);
      const w = await this.writable(path);
      this.snapshots.delete(path);
      await this.release(w);
      await w.writable.truncate(size);
      w.size = size;
      w.mtime = Date.now();
    });
  }

  syncTruncate(o, size) {
    o.access.truncate(size);
    o.mtime = Date.now();
  }

  // A file: opened if it's there (EEXIST with `excl`), emptied with `trunc`. Returns its stat.
  create(path, { excl = false, trunc = false } = {}) {
    return this.again(path, async () => {
      const dir = await this.directory(parentOf(path));
      if (excl && (await this.exists(dir, nameOf(path)))) throw new FsError('EEXIST');
      let h;
      try {
        h = await dir.getFileHandle(nameOf(path), { create: true });
      } catch (e) {
        throw e?.name === 'TypeMismatchError' ? new FsError('EISDIR') : e;
      }
      this.remember(path, h);
      if (trunc) await this.truncate(path, 0);
      return this.stat(path);
    });
  }

  mkdir(path) {
    return this.again(path, async () => {
      const dir = await this.directory(parentOf(path));
      if (await this.exists(dir, nameOf(path))) throw new FsError('EEXIST');
      this.remember(path, await dir.getDirectoryHandle(nameOf(path), { create: true }));
      return { kind: 'directory', size: 0, mtime: Date.now() };
    });
  }

  // Removes a file, or (`dir`) an empty directory.
  remove(path, dir = false) {
    if (path === '') return Promise.reject(new FsError('EBUSY'));
    return this.again(path, async () => {
      const h = await this.handle(path);
      if (dir && h.kind !== 'directory') throw new FsError('ENOTDIR');
      if (!dir && h.kind === 'directory') throw new FsError('EISDIR');
      await this.closeUnder(path);
      await (await this.directory(parentOf(path))).removeEntry(nameOf(path));
      this.forgetUnder(path);
    });
  }

  // Moves `from` to `to`, replacing a file or an empty directory there (POSIX rename).
  rename(from, to) {
    if (from === to) return Promise.resolve();
    if (from === '' || to === '' || under(to, from)) return Promise.reject(new FsError('EINVAL'));
    return this.again(from, async () => {
      const src = await this.handle(from);
      const dstDir = await this.directory(parentOf(to));
      const there = await this.exists(dstDir, nameOf(to));
      if (there) {
        if (there.kind === 'directory' && src.kind !== 'directory') throw new FsError('EISDIR');
        if (there.kind !== 'directory' && src.kind === 'directory') throw new FsError('ENOTDIR');
        await this.closeUnder(to);
        await dstDir.removeEntry(nameOf(to));
      }
      await this.closeUnder(from);
      this.forgetUnder(to);
      if (typeof src.move === 'function') {
        await src.move(dstDir, nameOf(to));
      } else {
        await this.copy(src, dstDir, nameOf(to));
        await (await this.directory(parentOf(from))).removeEntry(nameOf(from), { recursive: true });
      }
      this.forgetUnder(from);
    });
  }

  // Writes what the file's handle holds to disk (a writable stream is committed).
  flush(path) {
    const o = this.open.get(path);
    if (o?.access) return o.access.flush();
    return this.commit(path);
  }

  // The guest is done with the file for now: its handle is closed.
  close(path) {
    this.snapshots.delete(path);
    return this.closeUnder(path, true);
  }

  // Closes every handle and forgets the cached ones.
  async forget() {
    this.snapshots.clear();
    await this.closeUnder('');
    this.handles = new Map([['', this.root]]);
  }

  // { total, free } bytes: the origin's storage quota (for a picked folder too: the browser says
  // nothing about the disk).
  async space() {
    const { quota = 0, usage = 0 } = await navigator.storage.estimate();
    return { total: quota, free: Math.max(quota - usage, 0) };
  }

  // Runs `f` (a promise), and once more after forgetting the cached handles on the way to `path`
  // if it didn't find something: a cached handle may be stale (moved or removed by another
  // context).
  async again(path, f) {
    try {
      return await f();
    } catch (e) {
      if (e?.name !== 'NotFoundError') throw e;
      let stale = false;
      for (let p = path; p !== ''; p = parentOf(p)) stale = this.handles.delete(p) || stale;
      if (!stale) throw e;
      return f();
    }
  }

  remember(path, h) {
    if (this.handles.size >= MAX_HANDLES) this.handles = new Map([['', this.root]]);
    this.handles.set(path, h);
  }

  forgetUnder(path) {
    for (const p of this.snapshots.keys()) if (under(p, path)) this.snapshots.delete(p);
    for (const p of this.handles.keys()) if (p !== '' && under(p, path)) this.handles.delete(p);
  }

  async handle(path) {
    const hit = this.handles.get(path);
    if (hit) return hit;
    const dir = await this.directory(parentOf(path));
    let h;
    try {
      h = await dir.getFileHandle(nameOf(path));
    } catch (e) {
      if (e?.name !== 'TypeMismatchError') throw e;
      h = await dir.getDirectoryHandle(nameOf(path));
    }
    this.remember(path, h);
    return h;
  }

  async directory(path) {
    const h = await this.handle(path);
    if (h.kind !== 'directory') throw new FsError('ENOTDIR');
    return h;
  }

  async file(path) {
    const h = await this.handle(path);
    if (h.kind !== 'file') throw new FsError('EISDIR');
    return h;
  }

  // The handle of `name` in `dir` if there is something by that name, else null.
  async exists(dir, name) {
    for (const get of ['getFileHandle', 'getDirectoryHandle']) {
      try {
        return await dir[get](name);
      } catch (e) {
        if (e?.name === 'NotFoundError') return null;
        if (e?.name !== 'TypeMismatchError') throw e;
      }
    }
    return null;
  }

  // The open file's entry, now the most recently used.
  used(path) {
    const o = this.open.get(path);
    if (o) {
      this.open.delete(path);
      this.open.set(path, o);
    }
    return o;
  }

  async access(path) {
    const o = this.used(path);
    if (o) return o;
    const h = await this.file(path);
    const mtime = (await h.getFile()).lastModified;
    const entry = { access: await h.createSyncAccessHandle(), mtime };
    await this.opened(path, entry);
    return entry;
  }

  async writable(path) {
    const o = this.used(path);
    if (o) return o;
    const h = await this.file(path);
    const size = (await h.getFile()).size;
    const entry = { writable: await h.createWritable({ keepExistingData: true }), size, mtime: Date.now() };
    await this.opened(path, entry);
    return entry;
  }

  // Writes what a writable stream's entry holds back.
  async release(w) {
    const b = w.held;
    if (!b) return;
    w.held = null;
    const data = b.parts.length === 1 ? b.parts[0] : new Uint8Array(b.length);
    if (b.parts.length > 1) {
      let at = 0;
      for (const part of b.parts) {
        data.set(part, at);
        at += part.length;
      }
    }
    await w.writable.write({ type: 'write', position: b.at, data });
  }

  async opened(path, entry) {
    this.open.set(path, entry);
    while (this.open.size > this.maxOpen) await this.closeUnder(this.open.keys().next().value, true);
  }

  // Commits the file's writable stream, if it has one.
  async commit(path) {
    if (this.open.get(path)?.writable) await this.closeUnder(path, true);
  }

  // Closes the handles of `path` (`only`) or of everything under it.
  async closeUnder(path, only = false) {
    for (const [p, o] of [...this.open]) {
      if (only ? p !== path : !under(p, path)) continue;
      this.open.delete(p);
      if (o.access) o.access.close();
      else {
        try {
          await this.release(o);
        } finally {
          await o.writable.close();
        }
      }
    }
  }

  // Copies `src` (a file or a directory, recursively) into `dir` as `name`.
  async copy(src, dir, name) {
    if (src.kind === 'file') {
      const out = await (await dir.getFileHandle(name, { create: true })).createWritable();
      await out.write(await src.getFile());
      await out.close();
      return;
    }
    const sub = await dir.getDirectoryHandle(name, { create: true });
    for await (const [n, h] of src.entries()) await this.copy(h, sub, n);
  }
}
