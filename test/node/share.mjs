// The shared directory's metadata (web/sharemeta.js Meta) and its host (web/share.js ShareHost)
// against an in-memory directory with the File System Access API's handles (a picked folder:
// no sync access handles): modes, owners, times, symbolic links and device nodes kept in the
// metadata file, which the guest doesn't see, across a reopen, renames and removals; check mode's
// times from the guest's clock. And which OPFS directories a guest never gets (web/opfs.js
// guestPath), whoever names them: a link, a snapshot, the settings remembered. Part of `zig build test`:
//   node test/node/share.mjs
import assert from 'node:assert/strict';
import { guestDirectory, guestPath, ownShare } from '../../web/opfs.js';
import { applyRemembered, problem, settingsOf, settingsUrl, usedBefore } from '../../web/settings.js';
import { ShareHost, openTree, shareOptions } from '../../web/share.js';
import { META_NAME, Meta, SET, hidden, pathHash } from '../../web/sharemeta.js';

// The API's errors are DOMExceptions with these names.
const fail = (name) => Object.assign(new Error(name), { name });

let clock = 1_700_000_000_000;
const tick = () => (clock += 1000);

class FakeFile {
  constructor(name, data = new Uint8Array(0)) {
    Object.assign(this, { kind: 'file', name, data, lastModified: tick() });
  }

  async getFile() {
    const { data, lastModified } = this;
    const blob = (bytes) => ({
      size: bytes.length,
      lastModified,
      text: async () => new TextDecoder().decode(bytes),
      arrayBuffer: async () => bytes.slice().buffer,
      slice: (a, b) => blob(bytes.slice(a, b)),
    });
    return blob(data);
  }

  // Like the browser's: the writes go to a copy, which replaces the file when the stream closes.
  async createWritable({ keepExistingData = false } = {}) {
    let copy = keepExistingData ? this.data.slice() : new Uint8Array(0);
    const put = (at, bytes) => {
      if (copy.length < at + bytes.length) {
        const grown = new Uint8Array(at + bytes.length);
        grown.set(copy);
        copy = grown;
      }
      copy.set(bytes, at);
    };
    let at = 0;
    return {
      write: async (chunk) => {
        if (typeof chunk === 'string') chunk = new TextEncoder().encode(chunk);
        if (chunk?.type === 'write') {
          put(chunk.position, chunk.data);
          return;
        }
        put(at, chunk);
        at += chunk.length;
      },
      truncate: async (n) => {
        const t = new Uint8Array(n);
        t.set(copy.subarray(0, n));
        copy = t;
      },
      close: async () => {
        this.data = copy;
        this.lastModified = tick();
      },
      abort: async () => {},
    };
  }

  async move(dir, name) {
    this.parent.children.delete(this.name);
    this.name = name;
    this.parent = dir;
    dir.children.set(name, this);
  }
}

class FakeDir {
  constructor(name) {
    Object.assign(this, { kind: 'directory', name, children: new Map() });
  }

  get(name, kind, create, make) {
    let h = this.children.get(name);
    if (!h) {
      if (!create) throw fail('NotFoundError');
      h = make();
      h.parent = this;
      this.children.set(name, h);
    }
    if (h.kind !== kind) throw fail('TypeMismatchError');
    return h;
  }

  async getFileHandle(name, { create = false } = {}) {
    return this.get(name, 'file', create, () => new FakeFile(name));
  }

  async getDirectoryHandle(name, { create = false } = {}) {
    return this.get(name, 'directory', create, () => new FakeDir(name));
  }

  async removeEntry(name, { recursive = false } = {}) {
    const h = this.children.get(name);
    if (!h) throw fail('NotFoundError');
    if (h.kind === 'directory' && h.children.size > 0 && !recursive) throw fail('InvalidModificationError');
    this.children.delete(name);
  }

  async *entries() {
    for (const e of [...this.children]) yield e;
  }
}

function fileAt(root, path) {
  let h = root;
  for (const name of path.split('/')) h = h.children.get(name);
  return h;
}

const text = (f) => new TextDecoder().decode(f.data);

// The engine's side of ShareHost: a ShareCall (main.zig) per operation in a memory of its own.
const CALL = 0;
const STRINGS = 4096;
const DATA = 65536;
const encoder = new TextEncoder();
const OPS = ['forget', 'stat', 'walk', 'read', 'write', 'readdir', 'create', 'mkdir', 'remove', 'rename', 'truncate',
  'fsync', 'close', 'statfs', 'setattr', 'symlink', 'readlink', 'mknod', 'link', 'xattrwalk', 'xattrcreate',
  'xattrread', 'xattrwrite', 'xattrclunk'];
const ERRNO = { 0: 0, 1: 'EPERM', 2: 'ENOENT', 9: 'EBADF', 13: 'EACCES', 16: 'EBUSY', 17: 'EEXIST', 18: 'EXDEV', 22: 'EINVAL', 28: 'ENOSPC', 30: 'EROFS', 61: 'ENODATA' };

// `share`: more of the page's options. `told`: what the engine heard of the shares.
function host(root, options, share = {}) {
  const memory = { buffer: new ArrayBuffer(1 << 20) };
  const told = [];
  const vm = { attachShare() {}, shareNext: () => 0, shareDone() {}, shareStats: () => ({}),
    share: (name, readOnly) => told.push(`${name}${readOnly ? ' ro' : ''}`), unshare: (name) => told.push(`-${name}`) };
  return ShareHost.open(vm, memory, { kind: 'pick', tag: 'share', handle: root, ...share }, options).then((h) => ({ h, memory, vm, told }));
}
const more = (name, handle, rest = {}) => ({ name, id: `pick:${name}`, kind: 'pick', handle, ...rest });

// Runs `op` with `fields` (path, path2, offset, count, flags, now, mode, uid, gid, valid, rdev, atime,
// mtime: [s, ns], fid, data: bytes) and returns { err, n, attrs, data }.
async function op({ h, memory }, kind, fields = {}) {
  const view = new DataView(memory.buffer);
  new Uint8Array(memory.buffer, 0, DATA + 8192).fill(0);
  let at = STRINGS;
  const str = (offset, s) => {
    const bytes = encoder.encode(s ?? '');
    new Uint8Array(memory.buffer).set(bytes, at);
    view.setUint32(offset, at, true);
    view.setUint32(offset + 4, bytes.length, true);
    at += bytes.length;
  };
  view.setUint32(0, OPS.indexOf(kind), true);
  view.setUint32(4, fields.flags ?? 0, true);
  str(8, fields.path);
  str(16, fields.path2);
  view.setFloat64(24, fields.offset ?? 0, true);
  view.setUint32(32, DATA, true);
  if (fields.data) new Uint8Array(memory.buffer).set(fields.data, DATA);
  view.setUint32(36, fields.count ?? fields.data?.length ?? 4096, true);
  view.setFloat64(64, fields.now ?? 0, true);
  view.setUint32(72, fields.mode ?? 0, true);
  view.setUint32(76, fields.uid ?? 0, true);
  view.setUint32(80, fields.gid ?? 0, true);
  view.setUint32(84, fields.valid ?? 0, true);
  view.setFloat64(88, fields.rdev ?? 0, true);
  view.setFloat64(96, fields.atime?.[0] ?? 0, true);
  view.setFloat64(104, fields.mtime?.[0] ?? 0, true);
  view.setUint32(112, fields.atime?.[1] ?? 0, true);
  view.setUint32(116, fields.mtime?.[1] ?? 0, true);
  view.setUint32(120, fields.fid ?? 0, true);
  await h.exec(CALL);
  const attrs = [];
  for (let i = 0; i < 16; i++) {
    const a = 128 + 80 * i;
    const time = (k) => [view.getFloat64(a + 32 + 8 * k, true), view.getUint32(a + 56 + 4 * k, true)];
    const ino = view.getUint32(a + 76, true).toString(16).padStart(8, '0') + view.getUint32(a + 72, true).toString(16).padStart(8, '0');
    attrs.push({ kind: view.getUint32(a, true), mode: view.getUint32(a + 4, true), uid: view.getUint32(a + 8, true),
      gid: view.getUint32(a + 12, true), size: view.getFloat64(a + 16, true), rdev: view.getFloat64(a + 24, true),
      atime: time(0), mtime: time(1), ctime: time(2), nlink: view.getUint32(a + 68, true), ino: ino === '0'.repeat(16) ? null : ino });
  }
  const n = view.getUint32(44, true);
  return { err: ERRNO[view.getUint32(40, true)] ?? view.getUint32(40, true), n, attrs, data: new Uint8Array(memory.buffer, DATA, 8192) };
}

// readdir's entries as "name:kind".
async function list(s, path) {
  const r = await op(s, 'readdir', { path, count: 4096 });
  const out = [];
  let at = 0;
  for (let i = 0; i < r.n; i++) {
    const len = r.data[at + 1];
    out.push(`${new TextDecoder().decode(r.data.slice(at + 2, at + 2 + len))}:${r.data[at]}`);
    at += 2 + len;
  }
  return out;
}

const sec = (ms) => [Math.floor(ms / 1000), (ms % 1000) * 1e6];

const tests = {
  async 'a folder without metadata: defaults, and no file until something changes'() {
    const root = new FakeDir('root');
    root.children.set('a.txt', Object.assign(new FakeFile('a.txt', encoder.encode('abc')), { parent: root }));
    const s = await host(root);
    await op(s, 'forget');
    const a = (await op(s, 'stat', { path: 'a.txt' })).attrs[0];
    assert.deepEqual([a.kind, a.mode.toString(8), a.uid, a.gid, a.size], [1, '100644', 0, 0, 3]);
    assert.deepEqual(a.mtime, sec(root.children.get('a.txt').lastModified));
    const d = (await op(s, 'stat', { path: '' })).attrs[0];
    assert.deepEqual([d.kind, d.mode.toString(8)], [2, '40755']);
    assert.equal((await op(s, 'read', { path: 'a.txt', count: 10 })).n, 3);
    assert.equal((await op(s, 'write', { path: 'a.txt', offset: 3, data: encoder.encode('d') })).n, 1);
    await op(s, 'close', { path: 'a.txt' });
    await s.h.flush();
    assert.equal(root.children.has(META_NAME), false);
    // A plain file made by root: only the directory's new time is kept.
    assert.equal((await op(s, 'create', { path: 'b.txt', mode: 0o100644 })).err, 0);
    await s.h.flush();
    assert.deepEqual(Object.keys(JSON.parse(text(root.children.get(META_NAME))).files), ['']);
  },

  async 'modes, owners and times survive a reopen; the file is hidden'() {
    const root = new FakeDir('root');
    let s = await host(root);
    await op(s, 'forget');
    assert.equal((await op(s, 'create', { path: 'run.sh', mode: 0o100755, uid: 1000, gid: 100 })).attrs[0].mode, 0o100755);
    await op(s, 'write', { path: 'run.sh', data: encoder.encode('#!/bin/sh\n') });
    await op(s, 'mkdir', { path: 'priv', mode: 0o700 });
    await op(s, 'setattr', { path: 'run.sh', valid: SET.mtime | SET.mtimeSet | SET.atime | SET.atimeSet, mtime: [1_500_000_000, 42], atime: [1_400_000_000, 7] });
    await op(s, 'setattr', { path: 'priv', valid: SET.uid | SET.gid | SET.mtime | SET.mtimeSet, uid: 33, gid: 33, mtime: [1_234_567_890, 0] });
    await s.h.flush();
    const saved = JSON.parse(text(root.children.get(META_NAME)));
    assert.equal(saved.version, 1);
    assert.deepEqual(Object.keys(saved.files).sort(), ['', 'priv', 'run.sh']);

    // A new page (the metadata from the file).
    s = await host(root);
    await op(s, 'forget');
    const f = (await op(s, 'stat', { path: 'run.sh' })).attrs[0];
    assert.deepEqual([f.mode.toString(8), f.uid, f.gid, f.size], ['100755', 1000, 100, 10]);
    assert.deepEqual(f.mtime, [1_500_000_000, 42]);
    assert.deepEqual(f.atime, [1_400_000_000, 7]);
    assert.ok(f.ctime[0] > 1_600_000_000);
    const d = (await op(s, 'stat', { path: 'priv' })).attrs[0];
    assert.deepEqual([d.mode.toString(8), d.uid, d.gid, d.mtime[0]], ['40700', 33, 33, 1_234_567_890]);
    // The guest doesn't see the file, and can't make, remove or rename onto it.
    assert.deepEqual(await list(s, ''), ['priv:2', 'run.sh:1']);
    assert.equal((await op(s, 'walk', { path: '', path2: META_NAME })).err, 'ENOENT');
    assert.equal((await op(s, 'walk', { path: '', path2: `priv/../${META_NAME}` })).n, 2);
    assert.equal((await op(s, 'stat', { path: META_NAME })).err, 'ENOENT');
    assert.equal((await op(s, 'create', { path: META_NAME })).err, 'EACCES');
    assert.equal((await op(s, 'remove', { path: META_NAME })).err, 'ENOENT');
    assert.equal((await op(s, 'rename', { path: 'run.sh', path2: META_NAME })).err, 'EACCES');
    assert.equal(hidden(`${META_NAME}.crswap`), true);
    assert.equal(hidden(`sub/${META_NAME}`), false);
  },

  async "a guest's write, or a change made outside, ends the time it set"() {
    const root = new FakeDir('root');
    const s = await host(root);
    await op(s, 'forget');
    await op(s, 'create', { path: 'f' });
    await op(s, 'write', { path: 'f', data: encoder.encode('x') });
    const set = { valid: SET.mtime | SET.mtimeSet, mtime: [1_000_000_000, 0] };
    await op(s, 'setattr', { path: 'f', ...set });
    // Reads and stats keep it.
    await op(s, 'read', { path: 'f', count: 10 });
    assert.deepEqual((await op(s, 'stat', { path: 'f' })).attrs[0].mtime, [1_000_000_000, 0]);
    await op(s, 'write', { path: 'f', offset: 1, data: encoder.encode('y') });
    await op(s, 'close', { path: 'f' });
    const after = (await op(s, 'stat', { path: 'f' })).attrs[0].mtime;
    assert.deepEqual(after, sec(root.children.get('f').lastModified));
    assert.equal(s.h.meta.get('f')?.mt, undefined);
    // Set again, then changed outside.
    await op(s, 'setattr', { path: 'f', ...set });
    assert.deepEqual((await op(s, 'stat', { path: 'f' })).attrs[0].mtime, [1_000_000_000, 0]);
    root.children.get('f').lastModified = tick();
    assert.deepEqual((await op(s, 'stat', { path: 'f' })).attrs[0].mtime, sec(root.children.get('f').lastModified));
    // A truncation by setattr is a write too; "now" times are the host's now.
    await op(s, 'setattr', { path: 'f', ...set });
    await op(s, 'setattr', { path: 'f', valid: SET.size, offset: 1 });
    assert.equal((await op(s, 'stat', { path: 'f' })).attrs[0].size, 1);
    assert.notDeepEqual((await op(s, 'stat', { path: 'f' })).attrs[0].mtime, [1_000_000_000, 0]);
    const before = Date.now();
    await op(s, 'setattr', { path: 'f', valid: SET.mtime | SET.atime });
    assert.ok((await op(s, 'stat', { path: 'f' })).attrs[0].mtime[0] >= Math.floor(before / 1000));
  },

  async 'symbolic links: a file with the target, readlink, kinds in walks and listings'() {
    const root = new FakeDir('root');
    const s = await host(root);
    await op(s, 'forget');
    await op(s, 'mkdir', { path: 'd' });
    const r = await op(s, 'symlink', { path: 'd/l', path2: '../target/ü', uid: 5, gid: 6 });
    assert.equal(r.err, 0);
    assert.deepEqual([r.attrs[0].kind, r.attrs[0].mode.toString(8), r.attrs[0].size, r.attrs[0].uid], [3, '120777', 12, 5]);
    assert.equal(text(fileAt(root, 'd/l')), '../target/ü');
    const rl = await op(s, 'readlink', { path: 'd/l', count: 100 });
    assert.equal(new TextDecoder().decode(rl.data.slice(0, rl.n)), '../target/ü');
    assert.equal((await op(s, 'readlink', { path: 'd', count: 100 })).err, 'EINVAL');
    assert.equal((await op(s, 'symlink', { path: 'd/l', path2: 'x' })).err, 'EEXIST');
    const w = await op(s, 'walk', { path: '', path2: 'd/l' });
    assert.deepEqual([w.n, w.attrs[0].kind, w.attrs[1].kind], [2, 2, 3]);
    // Device nodes and FIFOs: empty files with their type.
    await op(s, 'mknod', { path: 'd/null', mode: 0o020666, rdev: 0x103 });
    await op(s, 'mknod', { path: 'd/fifo', mode: 0o010600 });
    const n = (await op(s, 'stat', { path: 'd/null' })).attrs[0];
    assert.deepEqual([n.kind, n.mode.toString(8), n.rdev], [4, '20666', 0x103]);
    assert.deepEqual(await list(s, 'd'), ['fifo:4', 'l:3', 'null:4']);
    // chmod on a device keeps its type.
    await op(s, 'setattr', { path: 'd/null', valid: SET.mode, mode: 0o600 });
    assert.equal((await op(s, 'stat', { path: 'd/null' })).attrs[0].mode.toString(8), '20600');
  },

  async 'renames and removals take the metadata along; listings drop what is gone'() {
    const root = new FakeDir('root');
    const s = await host(root);
    await op(s, 'forget');
    await op(s, 'mkdir', { path: 'a', mode: 0o750 });
    await op(s, 'mkdir', { path: 'a/b', mode: 0o755 });
    await op(s, 'create', { path: 'a/b/x', mode: 0o100600 });
    await op(s, 'symlink', { path: 'a/b/l', path2: 'x' });
    await op(s, 'create', { path: 'y', mode: 0o100700 });
    assert.equal((await op(s, 'rename', { path: 'a', path2: 'c' })).err, 0);
    assert.deepEqual([...s.h.meta.files.keys()].sort(), ['', 'c', 'c/b', 'c/b/l', 'c/b/x', 'y']);
    assert.equal((await op(s, 'stat', { path: 'c/b/x' })).attrs[0].mode.toString(8), '100600');
    // Onto a file with metadata: the moved one's stays, the replaced one's goes.
    await op(s, 'rename', { path: 'y', path2: 'c/b/x' });
    assert.equal((await op(s, 'stat', { path: 'c/b/x' })).attrs[0].mode.toString(8), '100700');
    assert.deepEqual([...s.h.meta.files.keys()].sort(), ['', 'c', 'c/b', 'c/b/l', 'c/b/x']);
    await op(s, 'remove', { path: 'c/b/l' });
    assert.equal(s.h.meta.get('c/b/l'), undefined);
    // Removed outside: the next listing drops it (and what was below it).
    await fileAt(root, 'c').removeEntry('b', { recursive: true });
    assert.deepEqual(await list(s, 'c'), []);
    assert.deepEqual([...s.h.meta.files.keys()].sort(), ['', 'c']);
    // A new file where an old one had metadata starts afresh.
    await op(s, 'create', { path: 'c/z', mode: 0o100755 });
    await op(s, 'remove', { path: 'c/z' });
    await op(s, 'create', { path: 'c/z', mode: 0o100644 });
    assert.equal((await op(s, 'stat', { path: 'c/z' })).attrs[0].mode.toString(8), '100644');
  },

  async "check mode: times from the guest's clock, the host's unused"() {
    const run = async () => {
      const root = new FakeDir('root');
      root.children.set('old', Object.assign(new FakeFile('old', encoder.encode('o')), { parent: root }));
      const s = await host(root, { check: true });
      await op(s, 'forget', { now: 1_767_225_600_000 });
      const out = [];
      out.push((await op(s, 'stat', { path: 'old', now: 1_767_225_601_000 })).attrs[0].mtime);
      await op(s, 'create', { path: 'new', now: 1_767_225_602_500 });
      out.push((await op(s, 'stat', { path: 'new', now: 1_767_225_603_000 })).attrs[0].mtime);
      await op(s, 'write', { path: 'old', data: encoder.encode('p'), now: 1_767_225_604_250 });
      out.push((await op(s, 'stat', { path: 'old' })).attrs[0].mtime);
      await op(s, 'setattr', { path: 'new', valid: SET.mtime | SET.mode, mode: 0o755, now: 1_767_225_605_000 });
      out.push((await op(s, 'stat', { path: 'new' })).attrs);
      out.push((await op(s, 'stat', { path: '' })).attrs[0]);
      tick();
      return out;
    };
    const a = await run();
    assert.deepEqual(a.slice(0, 3), [[1_767_225_600, 0], [1_767_225_602, 500_000_000], [1_767_225_604, 250_000_000]]);
    assert.deepEqual(a[3][0].mtime, [1_767_225_605, 0]);
    // The directory: when the guest last changed what is in it.
    assert.deepEqual(a[4].mtime, [1_767_225_602, 500_000_000]);
    // Another run, with the host's clock elsewhere: the same.
    clock += 3_600_000;
    assert.deepEqual(await run(), a);
  },

  async 'hard links: one file under several names; the data moves to the next name when its own goes'() {
    const root = new FakeDir('root');
    root.children.set('a', Object.assign(new FakeFile('a', encoder.encode('data')), { parent: root }));
    let s = await host(root);
    await op(s, 'forget');
    await op(s, 'mkdir', { path: 'd' });
    assert.equal((await op(s, 'link', { path: 'a', path2: 'd/b' })).err, 0);
    assert.equal(text(fileAt(root, 'd/b')), '');
    const ino = pathHash('a');
    for (const p of ['a', 'd/b']) {
      const a = (await op(s, 'stat', { path: p })).attrs[0];
      assert.deepEqual([a.kind, a.size, a.nlink, a.ino], [1, 4, 2, ino]);
    }
    assert.equal((await op(s, 'walk', { path: '', path2: 'd/b' })).attrs[1].ino, ino);
    assert.deepEqual(await list(s, 'd'), ['b:1']);
    // A write through one name, read through the other; a chmod of either is the file's.
    await op(s, 'write', { path: 'd/b', offset: 4, data: encoder.encode('more') });
    await op(s, 'close', { path: 'd/b' });
    const r = await op(s, 'read', { path: 'a', count: 100 });
    assert.equal(new TextDecoder().decode(r.data.slice(0, r.n)), 'datamore');
    await op(s, 'setattr', { path: 'd/b', valid: SET.mode, mode: 0o700 });
    assert.equal((await op(s, 'stat', { path: 'a' })).attrs[0].mode.toString(8), '100700');
    // Onto a name that is there; of a directory.
    assert.equal((await op(s, 'link', { path: 'a', path2: 'd/b' })).err, 'EEXIST');
    assert.equal((await op(s, 'link', { path: 'd', path2: 'e' })).err, 'EPERM');
    // A third name, a rename of the directory with the second: the names follow.
    await op(s, 'link', { path: 'd/b', path2: 'c' });
    await op(s, 'rename', { path: 'd', path2: 'e' });
    assert.deepEqual(s.h.meta.get('a').ln, ['e/b', 'c']);
    assert.equal((await op(s, 'stat', { path: 'e/b' })).attrs[0].nlink, 3);
    // The name holding the data goes: the data moves to the next name.
    await s.h.flush();
    s = await host(root);
    await op(s, 'forget');
    assert.equal((await op(s, 'remove', { path: 'a' })).err, 0);
    assert.equal(root.children.has('a'), false);
    assert.equal(text(fileAt(root, 'e/b')), 'datamore');
    const c = (await op(s, 'stat', { path: 'c' })).attrs[0];
    assert.deepEqual([c.size, c.nlink, c.ino, c.mode.toString(8)], [8, 2, ino, '100700']);
    assert.equal(s.h.meta.get('c').h, 'e/b');
    // A rename of one name onto the other does nothing; a removal of the last other name.
    assert.equal((await op(s, 'rename', { path: 'c', path2: 'e/b' })).err, 0);
    assert.equal(s.h.meta.get('c').h, 'e/b');
    await op(s, 'remove', { path: 'c' });
    const b = (await op(s, 'stat', { path: 'e/b' })).attrs[0];
    // (Its inode number stays.)
    assert.deepEqual([b.size, b.nlink, b.ino, b.mode.toString(8)], [8, 0, ino, '100700']);
    // A rename onto the name holding a linked file's data: the data moves to its other name.
    await op(s, 'link', { path: 'e/b', path2: 'f' });
    await op(s, 'create', { path: 'g' });
    await op(s, 'write', { path: 'g', data: encoder.encode('g') });
    await op(s, 'close', { path: 'g' });
    await op(s, 'rename', { path: 'g', path2: 'e/b' });
    assert.equal(text(fileAt(root, 'e/b')), 'g');
    assert.equal(text(fileAt(root, 'f')), 'datamore');
    assert.deepEqual([(await op(s, 'stat', { path: 'f' })).attrs[0].nlink, s.h.meta.get('f')?.h], [0, undefined]);
    // The data's name removed outside: the next listing drops it, the other name is a file.
    await op(s, 'link', { path: 'f', path2: 'h' });
    await root.removeEntry('f');
    await list(s, '');
    assert.equal(s.h.meta.get('h'), undefined);
  },

  async 'extended attributes: set, read, listed, through a hard link, after a reopen'() {
    const root = new FakeDir('root');
    let s = await host(root);
    await op(s, 'forget');
    await op(s, 'create', { path: 'f' });
    const set = async (path, name, bytes, flags = 0, fid = 7) => {
      const c = await op(s, 'xattrcreate', { path, path2: name, offset: bytes.length, flags, fid });
      if (c.err) return c.err;
      if (bytes.length > 0) assert.equal((await op(s, 'xattrwrite', { fid, data: bytes })).n, bytes.length);
      return (await op(s, 'xattrclunk', { path, fid })).err;
    };
    const get = async (path, name, fid = 8) => {
      const w = await op(s, 'xattrwalk', { path, path2: name, fid });
      if (w.err) return w.err;
      const r = await op(s, 'xattrread', { fid, count: 4096 });
      assert.equal(r.n, w.n);
      return r.data.slice(0, r.n);
    };
    assert.equal(await set('f', 'user.x', encoder.encode('1')), 0);
    assert.equal(await set('f', 'user.bin', new Uint8Array([0, 255, 10])), 0);
    assert.deepEqual(await get('f', 'user.x'), encoder.encode('1'));
    assert.deepEqual(await get('f', 'user.bin'), new Uint8Array([0, 255, 10]));
    assert.deepEqual(await get('f', ''), encoder.encode('user.x\0user.bin\0'));
    assert.equal(await get('f', 'user.none'), 'ENODATA');
    // XATTR_CREATE of one that is there, XATTR_REPLACE of one that isn't; too large; written in part.
    assert.equal(await set('f', 'user.x', encoder.encode('2'), 1), 'EEXIST');
    assert.equal(await set('f', 'user.y', encoder.encode('2'), 2), 'ENODATA');
    assert.equal((await op(s, 'xattrcreate', { path: 'f', path2: 'user.big', offset: 70_000, fid: 9 })).err, 'ENOSPC');
    await op(s, 'xattrcreate', { path: 'f', path2: 'user.y', offset: 4, fid: 9 });
    await op(s, 'xattrwrite', { fid: 9, data: encoder.encode('ab') });
    assert.equal((await op(s, 'xattrclunk', { path: 'f', fid: 9 })).err, 'EINVAL');
    assert.equal((await op(s, 'xattrread', { fid: 9, count: 10 })).err, 'EBADF');
    // Through another name; kept in the metadata file.
    await op(s, 'link', { path: 'f', path2: 'g' });
    assert.deepEqual(await get('g', 'user.x'), encoder.encode('1'));
    await s.h.flush();
    s = await host(root);
    await op(s, 'forget');
    assert.deepEqual(await get('f', 'user.bin'), new Uint8Array([0, 255, 10]));
    // An empty value removes it.
    assert.equal(await set('g', 'user.x', new Uint8Array(0), 2), 0);
    assert.equal(await get('f', 'user.x'), 'ENODATA');
    assert.deepEqual(await get('f', ''), encoder.encode('user.bin\0'));
  },

  async 'Meta: a damaged file is ignored, entries are checked, a failed save keeps the old file'() {
    const root = new FakeDir('root');
    root.children.set(META_NAME, Object.assign(new FakeFile(META_NAME, encoder.encode('{"version":1,"files":{"a":{"m":33261,"x":1,"mt":[1,2]},"b":{"m":"no"},".wasm-vm-meta.json":{"m":1}}}')), { parent: root }));
    let m = await Meta.open(root);
    assert.deepEqual([...m.files], [['a', { m: 33261, mt: [1, 2] }]]);
    root.children.get(META_NAME).data = encoder.encode('{"version":1,"files":{"a":');
    const warn = console.warn;
    const warnings = [];
    console.warn = (s) => warnings.push(s);
    try {
      m = await Meta.open(root);
    } finally {
      console.warn = warn;
    }
    assert.equal(m.size, 0);
    assert.match(warnings[0], /starting without/);
    // The writes reach the file only when the stream closes: a failed save leaves the old one.
    m.created('k', { mode: 0o100700 }, { now: 0 });
    const file = root.children.get(META_NAME);
    const close = file.createWritable;
    file.createWritable = async () => ({ write: async () => {}, close: async () => { throw fail('QuotaExceededError'); }, abort: async () => {} });
    console.warn = () => {};
    try {
      await m.flush();
    } finally {
      console.warn = warn;
      file.createWritable = close;
    }
    assert.equal(m.counters.saveErrors, 1);
    assert.equal(text(file), '{"version":1,"files":{"a":');
    await m.flush();
    assert.deepEqual(JSON.parse(text(file)).files, { k: { m: 0o100700 }, '': { mt: [0, 0] } });
    assert.equal(m.flush(), undefined);
  },

  async "the OPFS root and the site's own directories are no guest's"() {
    // (With a trailing dot or space, an invisible character, a long s or full width letters: the
    // same directory on some file systems.)
    const own = ['wasm-vm', './wasm-vm', 'wasm-vm/', 'wasm-vm/disks', '//wasm-vm//x', 'wasm-vm/snapshots/1', 'WASM-VM', 'Wasm-vm/oci',
      'wasm-vm ', ' wasm-vm', 'wasm-vm.', 'wasm-vm. .', 'wasm-\u200bvm', 'wa\u017fm-vm', '\uff57asm-vm', 'replay-logs', './Replay-Logs/x', 'shares', `shares/${'0'.repeat(64)}`, 'Shares'];
    for (const path of own) assert.throws(() => guestPath(path), /has this site's own data .* use another name/, path);
    for (const path of ['', '/', '.', './', '//', './/.']) assert.throws(() => guestPath(path), /needs a name/, path);
    for (const path of ['..', 'mydir/..', 'mydir/../wasm-vm', '../wasm-vm', '.. ', '...', ' ', 'mydir/ /x', 'mydir\\..\\wasm-vm']) {
      assert.throws(() => guestPath(path), /can't be/, path);
    }
    for (const [path, dir] of [['mydir', 'mydir'], ['a/b', 'a/b'], ['/a/./b//', 'a/b'], ['wasm-vm-files', 'wasm-vm-files'], ['share', 'share'],
      ['mydir/wasm-vm', 'mydir/wasm-vm'], ['.hidden', '.hidden'], ['Meine Dateien', 'Meine Dateien'], ['\u00fcber/v1.2', '\u00fcber/v1.2']]) {
      assert.equal(guestPath(path), dir);
    }

    // The link's, and (the fallback) a snapshot's, which may come from an imported file.
    for (const share of ['opfs:', 'opfs:/', 'opfs:wasm-vm', 'opfs:%2Fwasm-vm%2Fdisks', 'opfs:replay-logs', 'opfs:x/../wasm-vm']) {
      assert.throws(() => shareOptions(`#share=${share}`), / \(#share=opfs:.*\)$/, share);
      assert.throws(() => shareOptions('', decodeURIComponent(share)), / \(#share=opfs:.*\)$/, share);
    }
    assert.deepEqual(shareOptions('#share=opfs:/mydir/'), { kind: 'opfs', dir: 'mydir', tag: 'share', name: 'opfs:mydir' });
    assert.equal(shareOptions('#share=opfs').dir, 'share');
    assert.equal(shareOptions('', 'opfs:a/b').dir, 'a/b');
    assert.equal(shareOptions('#share=off', 'opfs'), null);
  },

  async "an image's own directory: another site's image gets it for opfs, a link can't name another's"() {
    const own = ownShare('0123456789abcdef'.repeat(4));
    const mine = { kind: 'opfs', dir: own, tag: 'share', name: `opfs:${own}` };
    for (const [hash, fallback] of [['', 'opfs'], ['', 'own'], ['#share=opfs', 'opfs'], ['#share=own', null]]) {
      assert.deepEqual(shareOptions(hash, fallback, { own, foreign: true }), mine, `${hash} ${fallback}`);
    }
    assert.deepEqual(shareOptions('#share=own&tag=x', 'opfs', { own }), { ...mine, tag: 'x' });
    assert.equal(shareOptions('', 'opfs', { own }).dir, 'share');
    // (Named by the visitor: asked about, trust.js, or picked in the settings.)
    assert.equal(shareOptions('#share=opfs:share', 'opfs', { own, foreign: true }).dir, 'share');
    assert.equal(shareOptions('#share=off', 'own', { own, foreign: true }), null);
    for (const share of [`opfs:${own}`, 'opfs:shares/x', 'opfs:shares']) assert.throws(() => shareOptions(`#share=${share}`, null, { own, foreign: true }), /this site's own data/, share);

    const root = new FakeDir('');
    const before = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { storage: { getDirectory: async () => root } } });
    try {
      assert.equal(await guestDirectory(own), fileAt(root, own));
      assert.equal((await openTree(mine)).root, fileAt(root, own));
      for (const dir of ['shares', 'shares/x', `${own}/..`, `/${own}`, `${own}\n`]) await assert.rejects(guestDirectory(dir), { code: 'EACCES' }, dir);
    } finally {
      Object.defineProperty(globalThis, 'navigator', before);
    }
  },

  async 'several folders: each a directory of the root, with files, metadata and inode numbers of its own'() {
    const [root, a, b] = ['root', 'a', 'b'].map((n) => new FakeDir(n));
    const s = await host(root, {}, { more: [more('one', a), more('two', b)] });
    assert.deepEqual([s.told, s.h.problems], [['one', 'two'], []]);
    await op(s, 'forget');
    for (const dir of ['', 'one/', 'two/']) {
      await op(s, 'create', { path: `${dir}f`, mode: 0o100600 });
      await op(s, 'write', { path: `${dir}f`, data: encoder.encode(`in ${dir}`) });
      await op(s, 'close', { path: `${dir}f` });
      await op(s, 'link', { path: `${dir}f`, path2: `${dir}g` });
    }
    await op(s, 'symlink', { path: 'one/l', path2: '../two/f' });
    assert.deepEqual([root, a, b].map((r) => text(r.children.get('f'))), ['in ', 'in one/', 'in two/']);
    // The root's list has them; the walk goes from one to another, and up.
    assert.deepEqual(await list(s, ''), ['f:1', 'g:1', 'one:2', 'two:2']);
    assert.deepEqual(await list(s, 'one'), ['f:1', 'g:1', 'l:3']);
    const w = await op(s, 'walk', { path: 'one', path2: '../two/./g/../../one/l' });
    assert.deepEqual([w.err, w.n, w.attrs.slice(0, 8).map((x) => x.kind)], [0, 8, [2, 2, 2, 1, 2, 2, 2, 3]]);
    assert.deepEqual([(await op(s, 'walk', { path: '', path2: 'one/none/x' })).n, (await op(s, 'walk', { path: '', path2: `one/${META_NAME}` })).err], [1, 'ENOENT']);
    // f and g are one file in each, and the three are different ones for the guest's tar.
    const inos = [];
    for (const dir of ['', 'one/', 'two/']) {
      const [f, g] = [(await op(s, 'stat', { path: `${dir}f` })).attrs[0], (await op(s, 'stat', { path: `${dir}g` })).attrs[0]];
      assert.deepEqual([f.ino, f.nlink, f.mode.toString(8)], [g.ino, 2, '100600']);
      assert.equal((await op(s, 'walk', { path: '', path2: `${dir}g` })).attrs[dir ? 1 : 0].ino, f.ino);
      inos.push(f.ino);
    }
    assert.equal(new Set(inos).size, 3);
    // An extended attribute's value stays with its fid.
    await op(s, 'xattrcreate', { path: 'two/f', path2: 'user.a', offset: 2, fid: 7 });
    await op(s, 'xattrwrite', { fid: 7, data: encoder.encode('hi') });
    assert.equal((await op(s, 'xattrclunk', { path: 'two/f', fid: 7 })).err, 0);
    assert.deepEqual([(await op(s, 'xattrwalk', { path: 'two/g', path2: 'user.a', fid: 8 })).n, (await op(s, 'xattrwalk', { path: 'one/g', path2: 'user.a', fid: 9 })).err], [2, 'ENODATA']);
    // Nothing from one to another, and their own directories stay.
    assert.equal((await op(s, 'rename', { path: 'one/f', path2: 'two/x' })).err, 'EXDEV');
    assert.equal((await op(s, 'link', { path: 'f', path2: 'two/x' })).err, 'EXDEV');
    for (const [kind, fields] of [['remove', { flags: 1 }], ['rename', { path2: 'x' }], ['mkdir', {}], ['create', {}]]) assert.equal((await op(s, kind, { path: 'one', ...fields })).err, 'EBUSY', kind);
    assert.equal((await op(s, 'rename', { path: 'one/f', path2: 'one/x' })).err, 0);
    // The folder's own directory has attributes.
    await op(s, 'setattr', { path: 'one', valid: SET.mode, mode: 0o700 });
    assert.equal((await op(s, 'stat', { path: 'one' })).attrs[0].mode.toString(8), '40700');
    await s.h.flush();
    assert.deepEqual([root, a, b].map((r) => Object.keys(JSON.parse(text(r.children.get(META_NAME))).files).sort()), [['', 'f', 'g'], ['', 'g', 'l', 'x'], ['', 'f', 'g']]);
  },

  async 'a read-only folder: nothing is written to it, its metadata file neither'() {
    const [root, ro] = [new FakeDir('root'), new FakeDir('ro')];
    const files = { version: 1, files: { gone: { m: 0o100600 }, f: { m: 0o100640 } } };
    for (const [name, data] of [['f', 'text'], [META_NAME, JSON.stringify(files)]]) (await ro.getFileHandle(name, { create: true })).data = encoder.encode(data);
    const before = [...ro.children].map(([n, f]) => [n, text(f), f.lastModified]);
    ro.getFileHandle = (name, { create } = {}) => (assert.ok(!create), FakeDir.prototype.getFileHandle.call(ro, name));
    const s = await host(root, {}, { more: [more('ro', ro, { readOnly: true })] });
    assert.deepEqual(s.told, ['ro ro']);
    await op(s, 'forget');
    for (const kind of ['write', 'create', 'mkdir', 'remove', 'rename', 'truncate', 'setattr', 'symlink', 'mknod', 'link', 'xattrcreate', 'xattrclunk']) {
      assert.equal((await op(s, kind, { path: 'ro/f', path2: 'ro/g', data: encoder.encode('x'), valid: SET.mode })).err, 'EROFS', kind);
    }
    assert.deepEqual(await list(s, 'ro'), ['f:1']); // (which drops the entry of what is gone)
    const r = await op(s, 'read', { path: 'ro/f', count: 10 });
    assert.equal(new TextDecoder().decode(r.data.slice(0, r.n)), 'text');
    assert.equal((await op(s, 'stat', { path: 'ro/f' })).attrs[0].mode.toString(8), '100640');
    for (const kind of ['fsync', 'close']) assert.equal((await op(s, kind, { path: 'ro/f' })).err, 0);
    await s.h.close();
    assert.deepEqual([...ro.children].map(([n, f]) => [n, text(f), f.lastModified]), before);
    // The first one, too (&ro=1).
    const first = await host(ro, {}, { readOnly: true });
    assert.deepEqual(first.told, [' ro']);
    assert.equal((await op(first, 'create', { path: 'x' })).err, 'EROFS');
    assert.equal(shareOptions('#share=opfs:x&ro=1').readOnly, true);
  },

  async 'folders come, go and are allowed again while the guest runs, between two operations'() {
    const [root, a] = [new FakeDir('root'), new FakeDir('a')];
    await root.getDirectoryHandle('taken', { create: true });
    const s = await host(root, {}, { more: [more('taken', a), more('locked', a, { locked: true, readOnly: true })] });
    // Not over a file or folder of the first one's.
    assert.deepEqual(s.h.problems, [{ name: 'taken', why: 'the first shared folder has a file or folder named taken' }]);
    // One without the browser's permission: there, and shut.
    assert.deepEqual(await list(s, ''), ['taken:2', 'locked:2']);
    assert.equal((await op(s, 'stat', { path: 'locked' })).attrs[0].kind, 2);
    for (const [kind, path] of [['readdir', 'locked'], ['stat', 'locked/f'], ['read', 'locked/f'], ['create', 'locked/f']]) assert.match((await op(s, kind, { path })).err, /EACCES|EROFS/, kind);
    assert.equal((await op(s, 'walk', { path: '', path2: 'locked/f' })).err, 'EACCES');
    await assert.rejects(s.h.add({ ...more('locked', a), id: 'pick:other' }), /there is a shared folder named locked/);
    await s.h.add(more('locked', a));
    assert.equal((await op(s, 'create', { path: 'locked/f' })).err, 0);

    // The guest's file is still being written: the folder goes once that operation is done.
    await op(s, 'write', { path: 'locked/f', data: encoder.encode('written') });
    let done;
    s.h.pending = new Promise((resolve) => (done = resolve)).then(() => {
      s.h.pending = null;
      for (const f of s.h.waiting.splice(0)) f();
    });
    s.told.length = 0;
    const gone = s.h.remove('locked');
    await null;
    assert.deepEqual([s.told, s.h.folders.has('locked')], [[], true]);
    done();
    await gone;
    assert.deepEqual([s.told, s.h.folders.has('locked')], [['-locked'], false]);
    assert.equal(text(a.children.get('f')), 'written');
    assert.equal((await op(s, 'stat', { path: 'locked/f' })).err, 'ENOENT');
    await s.h.remove('');
    assert.equal(s.h.folders.size, 1);
  },

  async 'a snapshot of other folders: what its guest had open is cut off, never put into another'() {
    const s = await host(new FakeDir('root'), {}, { more: ['same', 'other', 'new'].map((n) => more(n, new FakeDir(n), { readOnly: n === 'other' })) });
    s.told.length = 0;
    const changed = s.h.resumed([{ name: 'same', id: 'pick:same' }, { name: 'other', id: 'opfs:x' }, { name: 'gone', id: 'opfs:y' }, { name: '' }, { name: 'a/b' }, null, { name: 'x'.repeat(300) }]);
    assert.deepEqual(changed, [{ name: 'other', other: true }, { name: 'gone', other: false }]);
    assert.deepEqual(s.told, ['-other', 'other ro', '-gone', '-new', 'new']);
    // Imported: a directory of the storage by the same name may be another browser's.
    const was = [{ name: 'dir', id: 'opfs:dir' }, { name: 'same', id: 'pick:same' }];
    await s.h.add({ name: 'dir', id: 'opfs:dir', kind: 'pick', handle: new FakeDir('dir') });
    assert.deepEqual(s.h.resumed(was), []);
    assert.deepEqual(s.h.resumed(was, { imported: true }), [{ name: 'dir', other: true }]);
    for (const none of [undefined, 'x', {}]) assert.deepEqual(s.h.resumed(none), []);
  },

  async 'what opens the shared directory checks its name again, before it makes anything'() {
    const root = new FakeDir('');
    const before = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { storage: { getDirectory: async () => root } } });
    try {
      for (const dir of ['', '.', 'wasm-vm', 'wasm-vm/disks', 'new/../wasm-vm']) {
        await assert.rejects(openTree({ kind: 'opfs', dir }), { code: 'EACCES' }, dir);
        await assert.rejects(guestDirectory(dir), { code: 'EACCES' }, dir);
      }
      assert.equal(root.children.size, 0);
      assert.equal((await openTree({ kind: 'opfs', dir: 'a/b' })).root, fileAt(root, 'a/b'));
      assert.equal(await guestDirectory('a/b'), fileAt(root, 'a/b'));
    } finally {
      Object.defineProperty(globalThis, 'navigator', before);
    }
  },

  async "the settings refuse such a folder; one remembered before that is left out, with why"() {
    const s = settingsOf(new URL('http://localhost/console.html'));
    assert.equal(problem(s), '');
    assert.equal(problem({ ...s, shareDir: 'mydir' }), '');
    assert.match(problem({ ...s, shareDir: 'wasm-vm' }), /this site's own data/);
    assert.match(problem({ ...s, shareDir: '/' }), /needs a name/);
    assert.equal(problem({ ...s, share: 'none', shareDir: 'wasm-vm' }), '');

    const visit = (shareDir) => {
      let url = 'http://localhost/console.html';
      const images = { '': { ram: '512', smp: '2', display: '', net: 'none', share: 'opfs', shareDir } };
      globalThis.localStorage = { getItem: () => JSON.stringify({ images }) };
      globalThis.location = new URL(url);
      globalThis.history = { replaceState: (_, __, to) => (url = to) };
      try {
        return { applied: applyRemembered(), url: url.replace('http://localhost/console.html', '') };
      } finally {
        for (const name of ['localStorage', 'location', 'history']) delete globalThis[name];
      }
    };
    assert.deepEqual(visit('mydir'), { applied: { refused: '' }, url: '?ram=512&smp=2#share=opfs:mydir' });
    const old = visit('wasm-vm');
    assert.equal(old.url, '?ram=512&smp=2#share=off');
    assert.match(old.applied.refused, /this site's own data/);
  },

  async "the settings keep an image's own folder, and say what of theirs a link may use unasked"() {
    const from = new URL('http://localhost/console.html?image=image/#share=own');
    assert.equal(settingsOf(from).share, 'own');
    assert.equal(new URL(settingsUrl(settingsOf(from), from)).hash, '#share=own');
    // Read-only stays with a folder, and "without the others" with the link's own URL.
    const ro = new URL('http://localhost/console.html#share=opfs:work&ro=1&shares=off');
    assert.equal(settingsOf(ro).shareRo, '1');
    assert.equal(new URL(settingsUrl(settingsOf(ro), ro)).hash, '#shares=off&share=opfs:work&ro=1');
    assert.equal(new URL(settingsUrl({ ...settingsOf(ro), share: 'none' }, ro)).hash, '#shares=off&share=off');
    const stored = { wisp: { url: 'wss://a/' }, proxy: 'http://b/', images: { '': { share: 'opfs', shareDir: 'work', net: 'wisp', publish: '2222:22' }, 'x/': { share: 'pick', shareDir: 'work' }, 'y/': { share: 'opfs', shareDir: '', net: 'none', publish: '2222:22' } } };
    globalThis.localStorage = { getItem: () => JSON.stringify(stored) };
    try {
      assert.deepEqual(usedBefore(null), { servers: ['wss://a/', 'http://b/'], share: 'opfs:work', publish: '2222:22', publishNet: 'wisp' });
      assert.equal(usedBefore('image/').share, 'opfs:work');
      stored.images[''].shareRo = '1';
      assert.equal(usedBefore(null).readOnly, true);
      assert.equal(usedBefore('x/').share, 'pick');
      // Another image's ports aren't its own, and those of a machine without its network are closed.
      assert.deepEqual([usedBefore('x/').publish, usedBefore('y/').publish], ['', '']);
      assert.equal(usedBefore('y/').share, 'opfs');
      assert.equal(usedBefore('z/').share, undefined);
      globalThis.localStorage = { getItem: () => null };
      assert.deepEqual(usedBefore(null).servers, []);
    } finally {
      delete globalThis.localStorage;
    }
  },
};

let failed = 0;
for (const [name, test] of Object.entries(tests)) {
  try {
    await test();
    console.log(`ok   ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${name}\n${e.stack}`);
  }
}
console.log(`${Object.keys(tests).length - failed} of ${Object.keys(tests).length} passed`);
process.exit(failed > 0 ? 1 : 0);
