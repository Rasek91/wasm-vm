// The shared directory's metadata (share.js): what OPFS and the File System Access API don't keep
// (modes, owners, times, symbolic links, device nodes, hard links, extended attributes), in one
// small JSON file at the top of the shared directory, `.wasm-vm-meta.json`, which the guest doesn't
// see:
//   { "version": 1, "since": <ms>, "files": { "<path>": { m, u, g, rd, l, mt, hm, at, ct, h, ln, i, x }, ... } }
// `since` is when the share was first opened with metadata: the time of directories the guest
// hasn't changed.
// Only what differs from a plain file is kept, by path (as opfs.js Tree's):
//   m   st_mode with the file type, when it isn't 0644 (0755 for a directory)
//   u g owner and group, when they aren't 0
//   l   a symbolic link's target: the link is a file holding the target, so a folder without this
//       file still has the target in it (as a regular file)
//   rd  a device node's number (Linux's encoding); FIFOs, sockets and devices are empty files whose
//       `m` has their type
//   mt  the modification time the guest set, [seconds, nanoseconds]; it counts while the host
//       file's last-modified time (ms) is still `hm`: a write by the guest drops it, and so does a
//       change made outside (the host's time is then the file's time again). Directories have no
//       time of their own in the API: theirs is `mt`, set when the guest makes one or changes
//       what is in it (one it hasn't touched has the time `since`)
//   at  the access time the guest set (else the modification time)
//   ct  the last change of the metadata (ctime is the later of it and the modification time)
//   h   this name is another name (a hard link) of the file at path `h`, which holds the data and
//       the attributes; on the host this name is an empty file
//   ln  the file's other names (their entries have `h`), and `i` the inode number they share (16
//       hex digits: the qid path of the name the file had when it got its second one; it stays
//       when the other names go). When the name holding the data goes, the data moves to the next
//       name (a rename on the host)
//   x   extended attributes: name -> value (base64)
// (Version 1 files without h, ln, i or x read as before; an older page drops these fields.)
// A path without an entry is root's, 0644 or 0755, with the host's time: a folder without the file
// works as before. Entries of files that are gone are dropped when their directory is listed.
//
// The file is rewritten whole (a writable stream, which the browser puts in place atomically when
// it is closed: a crash leaves the old one) at most every `delayMs` after a change, and on flush
// (the guest's fsync, the page being hidden or closed). Reads and writes of file data don't touch
// it (a write only looks up its path, to drop a time the guest set).
//
// Check mode (share.js `check`): times come from the guest's clock (`now`): what the guest makes
// or writes gets its time recorded here, and the host's times aren't used (a file without one is as
// old as the share's first request), so a run replays with the same times.

export const META_NAME = '.wasm-vm-meta.json';
const VERSION = 1;

export const S_IFMT = 0o170000;
export const S_IFREG = 0o100000;
export const S_IFDIR = 0o040000;
export const S_IFLNK = 0o120000;
const FILE_MODE = S_IFREG | 0o644;
const DIR_MODE = S_IFDIR | 0o755;
const LINK_MODE = S_IFLNK | 0o777;

// setattr's valid bits (p9.zig setattr_*).
export const SET = { mode: 1, uid: 2, gid: 4, size: 8, atime: 0x10, mtime: 0x20, ctime: 0x40, atimeSet: 0x80, mtimeSet: 0x100 };

// A path's kind as the engine numbers them (p9.zig Kind).
export const KIND = { file: 1, directory: 2, symlink: 3, special: 4 };

function parentOf(path) {
  const slash = path.lastIndexOf('/');
  return slash < 0 ? '' : path.slice(0, slash);
}

function nameOf(path) {
  return path.slice(path.lastIndexOf('/') + 1);
}

function join(dir, name) {
  return dir === '' ? name : `${dir}/${name}`;
}

function under(path, prefix) {
  return path === prefix || path.startsWith(`${prefix}/`);
}

// [seconds, nanoseconds] of a time in milliseconds.
export function timeOf(ms) {
  const sec = Math.floor(ms / 1000);
  return [sec, Math.min(Math.round((ms - sec * 1000) * 1e6), 999_999_999)];
}

function later(a, b) {
  return a[0] > b[0] || (a[0] === b[0] && a[1] > b[1]) ? a : b;
}

function isTime(t) {
  return Array.isArray(t) && t.length === 2 && t.every((x) => Number.isFinite(x) && x >= 0);
}

// The engine's qid path of `path` (p9.zig pathHash: FNV-1a, 64 bits) as 16 hex digits.
export function pathHash(path) {
  let h = 0xcbf29ce484222325n;
  for (const b of new TextEncoder().encode(path)) h = ((h ^ BigInt(b)) * 0x100000001b3n) & 0xffffffffffffffffn;
  return h.toString(16).padStart(16, '0');
}

export function toBase64(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

export function fromBase64(text) {
  const s = atob(text);
  const bytes = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i);
  return bytes;
}

// The most bytes of extended attributes (names and values) a file keeps.
export const XATTR_TOTAL = 64 << 10;

// Whether `mode` is a FIFO, socket or device node.
function special(mode) {
  const type = (mode ?? 0) & S_IFMT;
  return type !== 0 && type !== S_IFREG && type !== S_IFDIR && type !== S_IFLNK;
}

// Whether the guest may not see or touch `path`: the metadata file (and the browser's swap file
// for it).
export function hidden(path) {
  return path.startsWith(META_NAME) && !path.includes('/');
}

// An entry as read from the file, with only the fields it may have.
function clean(e) {
  if (typeof e !== 'object' || e === null) return null;
  const out = {};
  for (const k of ['m', 'u', 'g', 'rd', 'hm']) if (Number.isInteger(e[k]) && e[k] >= 0) out[k] = e[k];
  if (typeof e.l === 'string') out.l = e.l;
  for (const k of ['mt', 'at', 'ct']) if (isTime(e[k])) out[k] = [e[k][0], e[k][1]];
  if (typeof e.h === 'string') out.h = e.h;
  if (Array.isArray(e.ln) && e.ln.every((n) => typeof n === 'string') && e.ln.length > 0) out.ln = [...e.ln];
  if (typeof e.i === 'string' && /^[0-9a-f]{16}$/.test(e.i)) out.i = e.i;
  if (typeof e.x === 'object' && e.x !== null && !Array.isArray(e.x)) {
    const x = Object.fromEntries(Object.entries(e.x).filter(([, v]) => typeof v === 'string' && /^[A-Za-z0-9+/]*={0,2}$/.test(v)));
    if (Object.keys(x).length > 0) out.x = x;
  }
  return Object.keys(out).length > 0 ? out : null;
}

export class Meta {
  // The metadata of the directory `root` (a FileSystemDirectoryHandle), from its file if it has
  // one.
  static async open(root, options) {
    const meta = new Meta(root, options);
    await meta.load();
    return meta;
  }

  // `readOnly`: nothing is ever written, whatever changes here.
  constructor(root, { delayMs = 1000, readOnly = false } = {}) {
    Object.assign(this, { root, delayMs, readOnly });
    this.files = new Map(); // path -> entry
    this.dirs = new Map(); // directory path -> names in it that have an entry
    this.exists = false; // the file is there
    this.since = null; // when the share was first opened (ms), from the file
    this.dirty = false;
    this.timer = null;
    this.saving = Promise.resolve();
    this.writing = 0; // saves on their way
    this.counters = { saves: 0, saveErrors: 0, bytes: 0 };
  }

  async load() {
    let text;
    try {
      text = await (await (await this.root.getFileHandle(META_NAME)).getFile()).text();
    } catch (e) {
      if (e?.name === 'NotFoundError') return;
      throw e;
    }
    this.exists = true;
    try {
      const json = JSON.parse(text);
      if (json?.version !== VERSION || typeof json.files !== 'object' || json.files === null) throw new Error(`not version ${VERSION}`);
      if (Number.isFinite(json.since)) this.since = json.since;
      for (const [path, e] of Object.entries(json.files)) {
        const entry = clean(e);
        if (entry && !hidden(path)) this.put(path, entry);
      }
      this.checkLinks();
    } catch (e) {
      // It is rewritten at the next change.
      console.warn(`share: ${META_NAME}: ${e.message}; starting without the modes, owners, times and links it had`);
    }
  }

  get size() {
    return this.files.size;
  }

  get(path) {
    return this.files.get(path);
  }

  // The path holding the data of the file named `path` (itself unless it's another name of a
  // hard-linked file).
  resolve(path) {
    return this.files.get(path)?.h ?? path;
  }

  // Where the file named by `names` (from the top) is, as the guest gets there: through symbolic
  // links, and at the data of a hard-linked one. { path (names) } or { why }: a link out of the share
  // is never followed, whatever the page could read there. `mount`: where the guest has the share (a
  // link may name it from the root).
  follow(names, mount) {
    const left = [...names];
    const at = [];
    for (let hops = 0; left.length > 0;) {
      const name = left.shift();
      if (name === '' || name === '.') continue;
      if (name === '..') {
        if (at.length === 0) return { why: 'the link leads out of the shared folder' };
        at.pop();
        continue;
      }
      at.push(name);
      const target = this.inode(at.join('/'))?.l;
      if (target === undefined) continue;
      if (++hops > 40) return { why: 'too many links' };
      at.pop();
      if (target.startsWith('/')) {
        if (!under(target, mount)) return { why: 'the link leads out of the shared folder' };
        at.length = 0;
      }
      left.unshift(...(target.startsWith('/') ? target.slice(mount.length) : target).split('/'));
    }
    const path = this.resolve(at.join('/'));
    if (hidden(path)) return { why: 'not found' };
    return { path: path === '' ? [] : path.split('/') };
  }

  // The entry with the attributes of the file named `path` (the data's name's).
  inode(path) {
    const e = this.files.get(path);
    return e?.h === undefined ? e : this.files.get(e.h);
  }

  // Hard links whose other end is missing (a damaged file): a name without its data's entry
  // becomes a file of its own, a name the data's entry doesn't list is dropped from it.
  checkLinks() {
    for (const [path, e] of this.files) {
      if (e.h !== undefined && !this.files.get(e.h)?.ln?.includes(path)) delete e.h;
    }
    for (const [path, e] of this.files) {
      if (!e.ln) continue;
      e.ln = e.ln.filter((n) => n !== path && this.files.get(n)?.h === path);
      if (e.ln.length === 0) delete e.ln;
    }
  }

  put(path, entry) {
    this.files.set(path, entry);
    // Linked into its directory's names, and that into its own, up to the top.
    for (let p = path; p !== '';) {
      const dir = parentOf(p);
      let names = this.dirs.get(dir);
      if (!names) this.dirs.set(dir, (names = new Set()));
      if (names.has(nameOf(p))) break;
      names.add(nameOf(p));
      p = dir;
    }
  }

  // Drops the entries of `path` and of everything under it, and the hard links to them from
  // elsewhere; whether there were any.
  drop(path) {
    const gone = this.collect(path);
    this.forget(path);
    for (const [suffix, e] of gone) this.unref(path + suffix, e);
    return gone.length > 0;
  }

  // The entry `e` of `path` is gone: the other names of its file no longer count it, and if it
  // held the data, they are files of their own (empty: the data went with it).
  unref(path, e) {
    if (e.h !== undefined) {
      const data = this.files.get(e.h);
      if (data?.ln) {
        data.ln = data.ln.filter((n) => n !== path);
        if (data.ln.length === 0) delete data.ln;
      }
    }
    for (const name of e.ln ?? []) {
      const other = this.files.get(name);
      if (other?.h !== path) continue;
      delete other.h;
      if (Object.keys(other).length === 0) this.forget(name);
    }
  }

  // Drops the entries of `path` and of everything under it as they are (no links followed);
  // whether there were any.
  forget(path) {
    const dropped = this.dropBelow(path);
    // Unlinked from the directories above that have nothing else.
    for (let p = path; p !== '' && !this.files.has(p) && !this.dirs.has(p);) {
      const dir = parentOf(p);
      const names = this.dirs.get(dir);
      if (!names) break;
      names.delete(nameOf(p));
      if (names.size > 0) break;
      this.dirs.delete(dir);
      p = dir;
    }
    return dropped;
  }

  dropBelow(path) {
    let dropped = this.files.delete(path);
    const names = this.dirs.get(path);
    if (names) {
      this.dirs.delete(path);
      for (const name of names) dropped = this.dropBelow(join(path, name)) || dropped;
    }
    return dropped;
  }

  // The entries of `path` and below, as [the path after `path`, entry].
  collect(path, suffix = '', out = []) {
    const e = this.files.get(path);
    if (e) out.push([suffix, e]);
    for (const name of this.dirs.get(path) ?? []) this.collect(join(path, name), `${suffix}/${name}`, out);
    return out;
  }

  // The engine's kind of `path`, which the host says is a 'file' or a 'directory'.
  kind(path, hostKind) {
    if (hostKind === 'directory') return KIND.directory;
    const e = this.inode(path);
    if (e?.l !== undefined) return KIND.symlink;
    return special(e?.m) ? KIND.special : KIND.file;
  }

  // What the guest sees of `path`: `host` is the Tree's stat ({ kind, size, mtime }) of the path
  // holding its data (`resolve`). `started`: the time (ms) of what has no time of its own; with
  // `check` the host's times aren't used.
  attr(path, host, { started, check = false }) {
    const e = this.inode(path);
    const dir = host.kind === 'directory';
    const kind = this.kind(path, host.kind);
    let mode;
    if (kind === KIND.symlink) mode = LINK_MODE;
    else mode = e?.m ?? (dir ? DIR_MODE : FILE_MODE);
    let mtime = timeOf(dir || check ? started : host.mtime);
    if (e?.mt && (dir || check || e.hm === host.mtime)) mtime = e.mt;
    const size = kind === KIND.symlink ? new TextEncoder().encode(e.l).length : host.size;
    return { kind, mode, uid: e?.u ?? 0, gid: e?.g ?? 0, rdev: e?.rd ?? 0, size, atime: e?.at ?? mtime, mtime,
      ctime: e?.ct ? later(e.ct, mtime) : mtime, nlink: e?.ln ? e.ln.length + 1 : 0, ino: e?.i };
  }

  // The inode number of the file `path` (16 hex digits) if it has had several names.
  ino(path) {
    return this.inode(path)?.i;
  }

  // The guest made `to` another name of the file `from`.
  linked(from, to, { now }) {
    const data = this.resolve(from);
    const e = this.files.get(data) ?? {};
    this.drop(to);
    e.ln = [...(e.ln ?? []), to];
    e.i ??= pathHash(data);
    e.ct = timeOf(now);
    this.put(data, e);
    this.put(to, { h: data });
    this.touched(parentOf(to), now);
    this.changed();
  }

  // The name of the file `path` that takes its data when `path` goes (the host renames the data
  // there), or null if it has no other name.
  heir(path) {
    const e = this.files.get(path);
    return e?.h === undefined && e?.ln ? e.ln[0] : null;
  }

  // The data of `path` moved to its other name `heir` (`heir`'s): `path` is gone.
  promoted(path, heir, { now }) {
    const e = { ...this.files.get(path), ct: timeOf(now) };
    const rest = e.ln.filter((n) => n !== heir);
    this.forget(path);
    this.forget(heir);
    if (rest.length > 0) e.ln = rest;
    else delete e.ln;
    this.put(heir, e);
    for (const name of rest) {
      const other = this.files.get(name);
      if (other) other.h = heir;
    }
    this.touched(parentOf(path), now);
    this.changed();
  }

  // The extended attribute `name` of `path` (bytes), or undefined; '' lists the names (each
  // followed by a 0 byte).
  xattr(path, name) {
    const x = this.inode(path)?.x;
    if (name === '') return new TextEncoder().encode(Object.keys(x ?? {}).map((n) => `${n}\0`).join(''));
    const v = x?.[name];
    return v === undefined ? undefined : fromBase64(v);
  }

  // Sets the extended attribute `name` of `path` to `bytes` (removes it if null). Throws ENOSPC
  // past XATTR_TOTAL bytes for the file.
  setXattr(path, name, bytes, { now }) {
    const data = this.resolve(path);
    const e = { ...this.files.get(data) };
    const x = { ...e.x };
    if (bytes === null) delete x[name];
    else x[name] = toBase64(bytes);
    let total = 0;
    for (const [n, v] of Object.entries(x)) total += n.length + Math.floor((v.length * 3) / 4);
    if (total > XATTR_TOTAL) throw Object.assign(new Error('ENOSPC'), { code: 'ENOSPC' });
    if (Object.keys(x).length > 0) e.x = x;
    else delete e.x;
    e.ct = timeOf(now);
    this.put(data, e);
    this.changed();
  }

  // The guest made `path`: a file or directory (`mode` with or without its type), a symbolic link
  // (`link`), a FIFO, socket or device (`mode` with its type, `rdev`). Replaces what was there.
  created(path, { mode = 0, uid = 0, gid = 0, rdev = 0, link, dir = false }, { now, check = false }) {
    this.drop(path);
    const e = {};
    const perm = mode & 0o7777;
    if (link !== undefined) {
      e.l = link;
    } else if (dir) {
      if ((S_IFDIR | perm) !== DIR_MODE) e.m = S_IFDIR | perm;
    } else if (special(mode)) {
      e.m = (mode & S_IFMT) | perm;
      if (rdev) e.rd = rdev;
    } else if ((S_IFREG | perm) !== FILE_MODE) {
      e.m = S_IFREG | perm;
    }
    if (uid) e.u = uid;
    if (gid) e.g = gid;
    // A directory's time is kept (the API has none); a file's is the host's.
    if (check || dir) e.mt = timeOf(now);
    if (Object.keys(e).length > 0) this.put(path, e);
    this.touched(parentOf(path), now);
    this.changed();
  }

  // The guest wrote to (or truncated) the file `path`.
  written(path, { now, check = false }) {
    const e = this.files.get(path);
    if (check) {
      if (e) e.mt = timeOf(now);
      else this.put(path, { mt: timeOf(now) });
      this.changed();
    } else if (e?.mt) {
      delete e.mt;
      delete e.hm;
      if (Object.keys(e).length === 0) this.drop(path);
      this.changed();
    }
  }

  // The guest set attributes of `path` (a 'file' or 'directory' to the host): `set` has p9.zig's
  // valid bits (SET) and the values ({ valid, mode, uid, gid, atime, mtime }: times as
  // [seconds, nanoseconds]). `hm`: the host file's last-modified time once its writes are in.
  setattr(path, hostKind, set, { now, hm, check = false }) {
    const { valid } = set;
    if ((valid & (SET.mode | SET.uid | SET.gid | SET.atime | SET.mtime | SET.ctime)) === 0) return;
    const e = { ...this.files.get(path) };
    const dir = hostKind === 'directory';
    const t = timeOf(now);
    if (valid & SET.mode && e.l === undefined) {
      const type = dir ? S_IFDIR : special(e.m) ? e.m & S_IFMT : S_IFREG;
      e.m = type | (set.mode & 0o7777);
      if (e.m === (dir ? DIR_MODE : FILE_MODE)) delete e.m;
    }
    if (valid & SET.uid) e.u = set.uid;
    if (valid & SET.gid) e.g = set.gid;
    if (valid & SET.mtime) {
      e.mt = valid & SET.mtimeSet ? set.mtime : t;
      if (!dir && !check && hm !== undefined) e.hm = hm;
    }
    if (valid & SET.atime) e.at = valid & SET.atimeSet ? set.atime : t;
    e.ct = t;
    if (!e.u) delete e.u;
    if (!e.g) delete e.g;
    this.put(path, e);
    this.changed();
  }

  // `path` is gone.
  removed(path, { now }) {
    this.drop(path);
    this.touched(parentOf(path), now);
    this.changed();
  }

  // `from` is now `to` (and what was there is gone).
  renamed(from, to, { now }) {
    this.drop(to);
    this.move(from, to);
    this.touched(parentOf(from), now);
    this.touched(parentOf(to), now);
    this.changed();
  }

  // The entries of `from` and below move to `to`, and the hard links between them and with
  // others follow.
  move(from, to) {
    const moved = this.collect(from);
    this.forget(from);
    const map = (p) => (under(p, from) ? to + p.slice(from.length) : p);
    for (const [suffix, e] of moved) this.put(to + suffix, e);
    for (const [suffix, e] of moved) {
      const path = to + suffix;
      if (e.h !== undefined) {
        e.h = map(e.h);
        const data = this.files.get(e.h);
        if (data?.ln) data.ln = data.ln.map((n) => (n === from + suffix ? path : n));
      }
      if (e.ln) {
        e.ln = e.ln.map(map);
        for (const name of e.ln) {
          const other = this.files.get(name);
          if (other) other.h = path;
        }
      }
    }
  }

  // A directory's entries changed: its time is now.
  touched(dir, now) {
    const e = this.files.get(dir);
    if (e) e.mt = timeOf(now);
    else this.put(dir, { mt: timeOf(now) });
  }

  // The directory `dir` has the names `present` (a Set): drops the entries of the others.
  prune(dir, present) {
    const names = this.dirs.get(dir);
    if (!names) return;
    let dropped = false;
    for (const name of [...names]) if (!present.has(name)) dropped = this.drop(join(dir, name)) || dropped;
    if (dropped) this.changed();
  }

  changed() {
    if (this.readOnly) return;
    this.dirty = true;
    this.timer ??= setTimeout(() => this.flush(), this.delayMs);
  }

  // Writes the file if anything changed (once the save before is done): a promise that resolves
  // when it is out, or undefined if there is nothing to wait for.
  flush() {
    if (this.timer !== null) clearTimeout(this.timer);
    this.timer = null;
    if (!this.dirty) return this.writing > 0 ? this.saving : undefined;
    this.dirty = false;
    const text = this.serialize();
    this.writing++;
    this.saving = this.saving.then(() => this.write(text)).catch((e) => {
      this.counters.saveErrors++;
      this.dirty = true;
      console.warn(`share: ${META_NAME} not saved: ${e?.message ?? e}`);
    }).finally(() => this.writing--);
    return this.saving;
  }

  serialize() {
    return JSON.stringify({ version: VERSION, since: this.since ?? undefined, files: Object.fromEntries(this.files) });
  }

  async write(text) {
    // A folder that never needed one gets no file.
    if (!this.exists && this.files.size === 0) return;
    const w = await (await this.root.getFileHandle(META_NAME, { create: true })).createWritable();
    try {
      await w.write(text);
      await w.close();
    } catch (e) {
      await w.abort().catch(() => {});
      throw e;
    }
    this.exists = true;
    this.counters.saves++;
    this.counters.bytes = text.length;
  }
}
