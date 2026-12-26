// The page's side of the shared folder (web/sharefiles.js), and the panel it is in (web/ui.js
// dismissable): dropped folders (web/sharetree.js) against directories in memory with the File System
// Access API's handles, and the archives (web/sharetar.js) read by tar and Python's tarfile. Part of
// `zig build test`:
//   node test/node/sharefiles.mjs
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { ShareFiles, dragUrl } from '../../web/sharefiles.js';
import { META_NAME, Meta } from '../../web/sharemeta.js';
import { archiveName, listTree, pourTar, tarBlob, tarHeader } from '../../web/sharetar.js';
import { PART, addTree, droppedItems, gather, nameProblem } from '../../web/sharetree.js';
import { dismissable } from '../../web/ui.js';

const fail = (name) => Object.assign(new Error(name), { name });
const bytes = (text) => new TextEncoder().encode(text);

// A directory in memory. `disk`: { fold: names by lower case (a Mac's or Windows' disk), sync: OPFS
// (sync access handles, move), room: bytes left (null: no end), writes: called before each write }.
class FakeFile {
  constructor(disk, dir, name) {
    Object.assign(this, { kind: 'file', disk, dir, name, data: new Uint8Array(0), time: 1_700_000_000_000, open: false });
    // (As in a browser that hasn't got them, or for a picked folder.)
    if (disk.sync) this.createSyncAccessHandle = () => this.access();
  }

  async getFile() {
    return new File([this.data], this.name, { lastModified: this.time });
  }

  put(at, chunk, data = this.data) {
    this.disk.writes?.(this);
    const grow = Math.max(at + chunk.length - data.length, 0);
    if (this.disk.room !== null && this.disk.room !== undefined) {
      if (this.disk.room < grow) throw fail('QuotaExceededError');
      this.disk.room -= grow;
    }
    const out = new Uint8Array(data.length + grow);
    out.set(data);
    out.set(chunk, at);
    return out;
  }

  async access() {
    if (this.open) throw fail('NoModificationAllowedError');
    this.open = true;
    return {
      getSize: () => this.data.length,
      truncate: (n) => (this.data = this.data.slice(0, n)),
      write: (chunk, { at }) => ((this.data = this.put(at, chunk)), chunk.length),
      flush() {},
      close: () => (this.open = false),
    };
  }

  async createWritable() {
    let data = new Uint8Array(0);
    return {
      write: async (chunk) => (data = this.put(data.length, chunk, data)),
      close: async () => (this.data = data),
      abort: async () => {},
    };
  }

  async move(name) {
    if (!this.disk.sync) throw fail('NotSupportedError');
    const old = this.dir.children.get(name);
    if (old?.open) throw fail('NoModificationAllowedError');
    this.dir.children.delete(this.name);
    this.name = name;
    this.dir.children.set(name, this);
  }
}

class FakeDir {
  constructor(disk = {}, name = '') {
    Object.assign(this, { kind: 'directory', disk, name, children: new Map() });
  }

  key(name) {
    return this.disk.fold ? [...this.children.keys()].find((k) => k.toLowerCase() === name.toLowerCase()) ?? name : name;
  }

  get(name, kind, create) {
    if (name === '' || name === '.' || name === '..' || /[/\\]/.test(name)) throw fail('TypeError');
    const h = this.children.get(this.key(name));
    if (h) {
      if (h.kind !== kind) throw fail('TypeMismatchError');
      return h;
    }
    if (!create) throw fail('NotFoundError');
    const made = kind === 'file' ? new FakeFile(this.disk, this, name) : new FakeDir(this.disk, name);
    this.children.set(name, made);
    return made;
  }

  async getFileHandle(name, { create = false } = {}) {
    return this.get(name, 'file', create);
  }

  async getDirectoryHandle(name, { create = false } = {}) {
    return this.get(name, 'directory', create);
  }

  async removeEntry(name) {
    const h = this.children.get(this.key(name));
    if (!h) throw fail('NotFoundError');
    if (h.open) throw fail('NoModificationAllowedError');
    if (h.children?.size > 0) throw fail('InvalidModificationError');
    this.children.delete(h.name);
  }

  async *entries() {
    for (const [name, h] of [...this.children]) yield [name, h];
  }

  // The tree as { path: text, 'path/': null }.
  tree(at = '', out = {}) {
    for (const [name, h] of this.children) {
      if (h.kind === 'file') {
        out[at + name] = new TextDecoder().decode(h.data);
      } else {
        out[`${at}${name}/`] = null;
        h.tree(`${at}${name}/`, out);
      }
    }
    return out;
  }

  // Puts the files of `tree` in (as `tree()` gives them).
  async fill(tree) {
    for (const [path, text] of Object.entries(tree)) {
      const names = path.split('/').filter((n) => n !== '');
      let dir = this;
      for (const n of text === null ? names : names.slice(0, -1)) dir = await dir.getDirectoryHandle(n, { create: true });
      if (text !== null) (await dir.getFileHandle(names.at(-1), { create: true })).data = typeof text === 'string' ? bytes(text) : text;
    }
    return this;
  }
}
globalThis.FileSystemFileHandle = FakeFile;

// What a browser gives for a dropped folder: a FileSystemDirectoryEntry, some entries at a time.
// `tree`: { name: text, or bytes, or an Error (it can't be read), or an object (a folder) }.
const entry = (name, tree) => ({
  name,
  isDirectory: true,
  createReader() {
    const left = Object.entries(tree).map(([n, v]) => {
      if (!(v instanceof Uint8Array) && !(v instanceof Error) && typeof v === 'object') return entry(n, v);
      return { name: n, isDirectory: false, file: (ok, bad) => (v instanceof Error ? bad(v) : ok(new File([v], n))) };
    });
    return { readEntries: (ok) => ok(left.splice(0, 2)) };
  },
});

const add = async (dir, dropped, options = {}) => {
  const found = await gather(dropped, options);
  const r = await addTree(dir, found.items, options);
  return { ...r, problems: [...found.problems, ...r.problems] };
};
const parts = (tree) => Object.keys(tree).filter((p) => PART.test(p.split('/').at(-1)));

// An archive as one buffer, and what tar and Python's tarfile find in it.
const pour = async (entries, options) => {
  const out = [];
  const r = await pourTar(entries, async (b) => out.push(b), options);
  return { ...r, tar: Buffer.concat(out) };
};
const python = (tar) => {
  const script = `
import hashlib, io, json, sys, tarfile
t = tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()), mode='r:', errorlevel=2)
print(json.dumps([[m.name, m.type.decode(), oct(m.mode), m.uid, m.gid, int(m.mtime), m.size, m.linkname,
  hashlib.sha256(t.extractfile(m).read()).hexdigest() if m.isreg() else ''] for m in t.getmembers()]))`;
  const r = spawnSync('python3', ['-I', '-c', script], { input: tar, maxBuffer: 1 << 28 });
  assert.equal(r.status, 0, `${r.stderr}`);
  return Object.fromEntries(JSON.parse(r.stdout).map(([name, type, mode, uid, gid, mtime, size, link, hash]) => [name, { type, mode, uid, gid, mtime, size, link, hash }]));
};
const tarList = (tar) => {
  const r = spawnSync('tar', ['-tvf', '-'], { input: tar, maxBuffer: 1 << 28 });
  assert.equal(r.status, 0, `${r.stderr}`);
  assert.equal(`${r.stderr}`, '');
  return `${r.stdout}`.trimEnd().split('\n');
};
const sha = (data) => createHash('sha256').update(data).digest('hex');
const meta = async (root, files) => {
  if (files) (await root.getFileHandle(META_NAME, { create: true })).data = bytes(JSON.stringify({ version: 1, since: 1_600_000_000_000, files }));
  return Meta.open(root);
};

const tests = {
  "the visitor's click elsewhere closes a panel, one the page makes itself doesn't"() {
    let listener;
    globalThis.document = { addEventListener: (type, f) => (listener = type === 'click' ? f : listener) };
    try {
      const panel = { hidden: false, isConnected: true };
      const toggle = {};
      dismissable(panel, [toggle]);
      const click = (path, isTrusted) => {
        panel.hidden = false;
        listener({ isTrusted, composedPath: () => path });
        return panel.hidden;
      };
      const input = {}; // "Add files" clicks the file input, which is outside the panel
      assert.equal(click([input], false), false);
      assert.equal(click([input], true), true);
      assert.equal(click([{}, panel], true), false);
      assert.equal(click([toggle], true), false);
      assert.equal(click([{}, { localName: 'dialog' }], true), false); // "Add folder"
    } finally {
      delete globalThis.document;
    }
  },

  'names the guest can have, and those that lead elsewhere or are the page\'s own'() {
    for (const ok of ['a', ' a ', '...', '-rf', 'a\\b', 'a:b', 'con', 'a\nb', '\u{1f600}', 'é'.repeat(127), 'x'.repeat(255), `x${META_NAME}`]) assert.equal(nameProblem(ok, true), null, ok);
    for (const bad of ['', '.', '..', 'a/b', '/etc', '../x', 'a\0b', '\ud800', 'x'.repeat(256), 'é'.repeat(128), '.wasm-vm-0123456789abcdef.part']) assert.ok(nameProblem(bad), JSON.stringify(bad));
    for (const own of [META_NAME, `${META_NAME}.crswap`, META_NAME.toUpperCase(), `${META_NAME.slice(0, 5)}\u200b${META_NAME.slice(5)}`]) {
      assert.ok(nameProblem(own, true), own);
      assert.equal(nameProblem(own), null, own);
    }
  },

  async 'a drop: folders as entries, files as files, without the API what there is'() {
    const file = new File(['x'], 'x');
    const item = (e) => ({ kind: 'file', webkitGetAsEntry: () => e, getAsFile: () => file });
    const folder = entry('f', {});
    assert.deepEqual(droppedItems({ items: [{ kind: 'string' }, item(folder), item({ isDirectory: false }), item(null)] }), [folder, file, file]);
    assert.deepEqual(droppedItems({ items: [{ kind: 'file', getAsFile: () => file }] }), [file]);
    assert.deepEqual(droppedItems({ files: [file] }), [file]);
    assert.deepEqual(droppedItems(null), []);
  },

  async 'a folder goes in with its empty folders; what has no name for the guest is told and left out'() {
    for (const disk of [{ sync: true }, {}]) {
      const root = new FakeDir(disk);
      const deep = {};
      let d = deep;
      for (let k = 0; k < 300; k++) d = d.d = {};
      d.end = 'x';
      const r = await add(root, [entry('p', {
        'a.txt': 'A', 'b.txt': 'B', 'c.txt': 'C', empty: {}, sub: { 'ü.txt': 'U', deeper: { zero: '' } }, [META_NAME]: 'a file like any other here',
        '..': { evil: 'x' }, 'x/../../evil': 'x', 'n\0l': 'x', ['l'.repeat(256)]: 'x', 'b\\s': 'x', gone: new Error('it went'), deep,
      }), new File(['F'], 'f.txt'), new File(['{}'], META_NAME)]);
      const tree = root.tree();
      const kept = Object.fromEntries(Object.entries(tree).filter(([p]) => !p.startsWith('p/deep/')));
      assert.deepEqual(kept, { 'p/': null, 'p/a.txt': 'A', 'p/b.txt': 'B', 'p/c.txt': 'C', 'p/empty/': null, 'p/sub/': null, 'p/sub/ü.txt': 'U',
        'p/sub/deeper/': null, 'p/sub/deeper/zero': '', [`p/${META_NAME}`]: 'a file like any other here', 'f.txt': 'F' });
      assert.equal(r.files, 7);
      assert.equal(r.stopped, null);
      assert.deepEqual(r.problems.map((p) => p.path.slice(0, 20)).sort(), [META_NAME.slice(0, 20), 'p/..', 'p/b\\s', `p/deep${'/d'.repeat(7)}`.slice(0, 20), 'p/gone', `p/${'l'.repeat(18)}`, 'p/n\0l', 'p/x/../../evil'].sort());
      // (Only the folder that is too deep is told, not what's in it.)
      assert.equal(r.problems.filter((p) => p.why.includes('deep')).length, 1);
      assert.equal(r.bytes, 6 + 'a file like any other here'.length - 1);
    }
  },

  async 'files that are there: asked once for all, then replaced, kept or nothing done'() {
    const old = { 'p/a': 'old a', 'p/s/b': 'old b', 'p/s/mine': 'mine', 'p/file': 'a file', 'p/link': 'target' };
    const drop = [entry('p', { a: 'new a', s: { b: 'new b', c: 'new c' }, file: { x: 'x', y: { z: 'z' } }, link: 'new', mine: { m: 'm' }, new: 'n' })];
    for (const disk of [{ sync: true }, {}]) {
      for (const answer of ['replace', 'skip', null]) {
        const root = await new FakeDir(disk).fill(old);
        const asked = [];
        const r = await add(root, drop, { kept: (p) => (p === 'p/link' ? 'a link' : null), ask: async (q) => (asked.push(q), answer) });
        assert.deepEqual(asked, [{ count: 2, files: 8, names: ['p/a', 'p/s/b'] }]);
        const now = { ...old, 'p/': null, 'p/s/': null };
        if (answer) Object.assign(now, { 'p/s/c': 'new c', 'p/mine/': null, 'p/mine/m': 'm', 'p/new': 'n' });
        if (answer === 'replace') Object.assign(now, { 'p/a': 'new a', 'p/s/b': 'new b' });
        assert.deepEqual(root.tree(), now);
        assert.deepEqual(r.problems.map((p) => p.path), ['p/file', 'p/link']);
        assert.deepEqual([r.files, r.skipped, r.stopped], answer === 'replace' ? [5, 0, null] : answer === 'skip' ? [3, 2, null] : [0, 0, 'cancelled']);
      }
    }
  },

  async "a disk that doesn't tell upper and lower case: neither what's there nor what was just added is written over"() {
    for (const sync of [true, false]) {
      const root = await new FakeDir({ sync, fold: true }).fill({ 'p/README': 'theirs', 'p/Src/x': 'x' });
      const r = await add(root, [entry('p', { readme: 'mine', Makefile: '1', makefile: '2', src: { y: 'y' }, README: 'newer' })]);
      assert.deepEqual(root.tree(), { 'p/': null, 'p/README': 'newer', 'p/Src/': null, 'p/Src/x': 'x', 'p/Makefile': '1' });
      assert.deepEqual(r.problems.map((p) => p.path), ['p/readme', 'p/makefile', 'p/src']);
    }
    // Two files by one name (a phone's picker).
    const root = new FakeDir({ sync: true });
    const r = await add(root, [new File(['1'], 'image.jpg'), new File(['2'], 'image.jpg')]);
    assert.deepEqual(root.tree(), { 'image.jpg': '1' });
    assert.equal(r.problems.length, 1);
  },

  async 'no room, cancelled, or a file that fails: what is complete stays, and nothing half done'() {
    const big = new Uint8Array(200_000).fill(65);
    for (const sync of [true, false]) {
      const tree = async (disk, options) => {
        const root = await new FakeDir({ sync, ...disk }).fill({ 'p/b': 'old' });
        const r = await add(root, [entry('p', { a: 'A', b: big, c: 'C' })], options);
        return [root.tree(), r];
      };
      // Told before anything is written.
      let [t, r] = await tree({}, { room: async () => 1000 });
      assert.deepEqual([t, r.stopped, r.need, r.free], [{ 'p/': null, 'p/b': 'old' }, 'full', 200_002 - 3, 1000]);
      // The room goes while it writes.
      [t, r] = await tree({ room: 1000 });
      assert.deepEqual([t, r.stopped, r.files], [{ 'p/': null, 'p/b': 'old', 'p/a': 'A' }, 'full', 1]);
      // Cancelled at the second piece of a file.
      const stop = new AbortController();
      let writes = 0;
      [t, r] = await tree({ writes: (f) => f.name !== 'a' && ++writes === 2 && stop.abort() }, { signal: stop.signal });
      assert.deepEqual([t, r.stopped, r.files], [{ 'p/': null, 'p/b': 'old', 'p/a': 'A' }, 'cancelled', 1]);
      // A new file (nothing was there) goes as well.
      const root = new FakeDir({ sync, room: 1000 });
      r = await add(root, [new File([big], 'new')]);
      assert.deepEqual([root.tree(), r.stopped], [{}, 'full']);
    }
    // A file the guest has open.
    const root = await new FakeDir({ sync: true }).fill({ 'p/open': 'old', 'p/x': 'old' });
    root.children.get('p').children.get('open').open = true;
    const r = await add(root, [entry('p', { open: 'new', x: 'new' })]);
    assert.deepEqual(root.tree(), { 'p/': null, 'p/open': 'old', 'p/x': 'new' });
    assert.match(r.problems[0].why, /has a file by that name open/);
  },

  async "a closed page's parts go, not those being written"() {
    const [stale, fresh] = ['.wasm-vm-0000000000000000.part', '.wasm-vm-1111111111111111.part'];
    const root = await new FakeDir({ sync: true }).fill({ [stale]: 'x', [fresh]: 'x' });
    root.children.get(fresh).time = Date.now();
    await add(root, [new File(['a'], 'a')]);
    assert.deepEqual(parts(root.tree()), [fresh]);
  },

  async 'a folder as a tar: modes, times, links, long names, as tar and Python read it'() {
    const long = `${'long-'.repeat(30)}é`;
    const big = new Uint8Array(3_000_000).map((_, k) => k * 7);
    const root = await new FakeDir({ sync: true }).fill({
      'proj/run.sh': '#!/bin/sh\n', 'proj/empty/': null, 'proj/zero': '', 'proj/big': big, [`proj/${long}/${long}`]: 'long', 'proj/ln': 'run.sh', 'proj/out': '/etc/passwd',
      'proj/hard1': '', 'proj/.wasm-vm-0123456789abcdef.part': 'half', 'proj/fifo': '', 'proj/sub/hard2': 'data', other: 'not asked for', 'proj/block': 'b'.repeat(512),
    });
    const m = await meta(root, {
      proj: { m: 0o040750, mt: [1_500_000_000, 0] }, 'proj/run.sh': { m: 0o104755, u: 1000, g: 3_000_000, mt: [1_400_000_000, 5], hm: 1_700_000_000_000 }, 'proj/ln': { l: 'run.sh' },
      'proj/out': { l: `../${long}` }, 'proj/fifo': { m: 0o010644 }, 'proj/hard1': { h: 'proj/sub/hard2' }, 'proj/sub/hard2': { ln: ['proj/hard1'], i: '0123456789abcdef', m: 0o100600 },
    });
    const { entries, special, problems } = await listTree(root, [], ['proj'], m, { top: 'proj' });
    assert.deepEqual([special, problems], [1, []]);
    const { tar, bytes: length, files, problems: late } = await pour(entries);
    assert.deepEqual([length, files, late], [tar.length, 9, []]);
    assert.equal(tar.length % 512, 0);

    const got = python(tar);
    const about = (name) => [got[name].type, got[name].mode, got[name].uid, got[name].gid, got[name].mtime, got[name].link];
    assert.deepEqual(Object.keys(got).sort(), ['proj', 'proj/run.sh', 'proj/empty', 'proj/zero', 'proj/big', `proj/${long}`, `proj/${long}/${long}`, 'proj/ln', 'proj/out', 'proj/hard1', 'proj/sub', 'proj/sub/hard2', 'proj/block'].sort());
    assert.deepEqual(about('proj'), ['5', '0o750', 0, 0, 1_500_000_000, '']);
    assert.deepEqual(about('proj/run.sh'), ['0', '0o755', 1000, 3_000_000, 1_400_000_000, '']); // without its set-user-ID bit
    assert.deepEqual(about('proj/empty'), ['5', '0o755', 0, 0, 1_600_000_000, '']);
    assert.deepEqual(about('proj/ln'), ['2', '0o777', 0, 0, 1_700_000_000, 'run.sh']);
    assert.equal(got['proj/out'].link, `../${long}`);
    // The data once, under the name that came first.
    assert.deepEqual([got['proj/hard1'].hash, got['proj/hard1'].mode, got['proj/sub/hard2'].type, got['proj/sub/hard2'].link], [sha('data'), '0o600', '1', 'proj/hard1']);
    assert.deepEqual([got['proj/big'].hash, got['proj/zero'].hash, got[`proj/${long}/${long}`].hash, got['proj/block'].hash], [sha(big), sha(''), sha('long'), sha('b'.repeat(512))]);
    // Links come last.
    assert.deepEqual(Object.keys(got).slice(-2), ['proj/ln', 'proj/out']);
    const listed = tarList(tar);
    assert.equal(listed.length, 13);
    assert.match(listed[0], /^drwxr-x--- 0\/0 .* proj\/$/);
    assert.match(listed.at(-2), /^lrwxrwxrwx .* proj\/ln -> run\.sh$/);
    // The same as a Blob.
    const { blob } = await tarBlob(entries);
    assert.equal(sha(Buffer.from(await blob.arrayBuffer())), sha(tar));

    // GNU tar unpacks it (the links that lead out left out: the test has nothing to do with them).
    const dir = mkdtempSync(join(tmpdir(), 'wasm-vm-tar-'));
    try {
      writeFileSync(join(dir, 'a.tar'), tar);
      const r = spawnSync('tar', ['-xf', 'a.tar', '--no-same-owner', '--exclude=proj/out'], { cwd: dir });
      assert.equal(r.status, 0, `${r.stderr}`);
      const say = spawnSync('sh', ['-c', `cat proj/ln proj/hard1; stat -c '%a %h' proj/run.sh proj/sub/hard2; cat proj/long*/long*`], { cwd: dir });
      assert.equal(`${say.stdout}`, '#!/bin/sh\ndata755 1\n600 2\nlong');
    } finally {
      rmSync(dir, { recursive: true });
    }
  },

  async 'several selected ones, in one folder of the archive; names that would lead elsewhere'() {
    const root = await new FakeDir().fill({ 'd/a': 'A', 'd/b/c': 'C', 'd/x': 'X', [META_NAME]: '{"version":1,"files":{}}', top: 'T' });
    // (Names Chrome's directories don't take, but another browser's may.)
    const d = root.children.get('d');
    for (const [name, text] of [['..\\..\\evil', '1'], ['.._.._evil', '2'], ['..', '3'], ['C:evil', '4']]) {
      const f = new FakeFile({}, d, name);
      f.data = bytes(text);
      d.children.set(name, f);
    }
    const m = await meta(root);
    const some = await listTree(root, ['d'], ['a', 'b', 'gone'], m, { top: 'd' });
    assert.deepEqual(Object.keys(python((await pour(some.entries)).tar)), ['d', 'd/a', 'd/b', 'd/b/c']);
    const all = await listTree(root, [], ['d'], m, { top: archiveName('..') });
    const names = python((await pour(all.entries)).tar);
    assert.deepEqual(Object.keys(names).sort(), ['share', 'share/a', 'share/b', 'share/b/c', 'share/x', 'share/.._.._evil', 'share/.._.._evil_2', 'share/C:evil'].sort());
    assert.deepEqual(all.problems.map((p) => p.path), ['d/..']);
    // The whole share, without the page's own file.
    const top = await listTree(root, [], ['d', 'top', META_NAME], m, { top: 'share' });
    assert.ok(!top.entries.some((e) => e.at.includes(META_NAME)));
    for (const [name, plain] of [['a b.c', 'a b.c'], ['../../x', '_.._x'], ['C:\\x', 'C__x'], ['a\u202egnp.exe', 'a_gnp.exe'], ['', 'share'], ['x'.repeat(300), 'x'.repeat(80)]]) assert.equal(archiveName(name), plain);
    assert.equal(dragUrl('a:https://other-site.invalid/x', 'blob:u'), 'application/octet-stream:a_https___other-site.invalid_x:blob:u');
  },

  async "a guest's links in the panel: what they lead to in the share is downloaded, never anything outside it"() {
    const root = await new FakeDir().fill({
      'd/real': 'data', 'd/two': '', 'd/ln': 'real', 'd/up': '../top', 'd/abs': '/root/share/top', 'd/etc': '/etc/passwd', 'd/like': '/root/shared/top', 'd/out': '../../x',
      'd/sneak': 'sub/../../../../x', 'd/loop': 'loop', 'd/dead': 'gone', 'd/own': `../${META_NAME}`, 'd/dir': 'sub/', 'd/via': 'dir/f', 'd/home': '..', 'd/fifo': '', 'd/hop': 'ln',
      'd/sub/f': 'in sub', top: 'T',
    });
    const l = (target) => ({ l: target });
    await meta(root, {
      'd/real': { ln: ['d/two'], i: '0123456789abcdef' }, 'd/two': { h: 'd/real' }, 'd/fifo': { m: 0o010644 },
      ...Object.fromEntries(['ln', 'up', 'abs', 'etc', 'like', 'out', 'sneak', 'loop', 'dead', 'own', 'dir', 'via', 'home', 'hop'].map((n) => [`d/${n}`, l(new TextDecoder().decode(root.children.get('d').children.get(n).data))])),
    });
    const files = new ShareFiles({ handle: root }, { status: () => {} });
    const saved = {};
    files.offer = (file, name) => (saved[name] = file.text());
    const listed = Object.fromEntries((await files.list(['d'])).map((e) => [e.name, e]));
    const good = { real: 'data', two: 'data', ln: 'data', hop: 'data', up: 'T', abs: 'T', via: 'in sub' };
    for (const [name, text] of Object.entries(good)) {
      const e = listed[name];
      assert.deepEqual([e.kind, e.why, e.size, await e.file.text()], ['file', undefined, text.length, text], name);
      assert.equal(await files.download(e), text.length);
      assert.equal(await saved[name], text);
    }
    assert.deepEqual([listed.ln.link, listed.two.link, listed.real.link], ['real', undefined, undefined]);
    for (const [name, why] of [['etc', /out of the shared/], ['like', /out of the shared/], ['out', /out of the shared/], ['sneak', /out of the shared/], ['loop', /too many/], ['dead', /not there/],
      ['own', /not found/], ['fifo', /a device/]]) {
      assert.match(listed[name].why, why, name);
      assert.equal(listed[name].file, null, name);
      await assert.rejects(files.download(listed[name]), why);
    }
    assert.deepEqual([listed.dir.kind, listed.dir.at, listed.home.kind, listed.home.at], ['directory', ['d', 'sub'], 'directory', []]);
    assert.equal(Object.keys(saved).length, Object.keys(good).length);
    // One into another shared folder of the machine is that one's, whatever is there here.
    files.others = () => ['top', 'd2'];
    assert.match((await files.list(['d'])).find((e) => e.name === 'up').why, /another shared folder/);
    files.others = () => [];
    // The guest has made it another one since it was listed.
    await meta(root, { 'd/ln': l('/etc/passwd') });
    await assert.rejects(files.download(listed.ln), /out of the shared/);
  },

  async 'files that change while they are read: the archive stays whole, and it ends'() {
    const root = await new FakeDir().fill({ 'p/gone': 'x', 'p/short': new Uint8Array(3 << 20).fill(1), 'p/long': new Uint8Array(3 << 20).fill(1), 'p/never': 'never', 'p/fine': 'fine' });
    const p = root.children.get('p').children;
    const { entries } = await listTree(root, [], ['p'], await meta(root), { top: 'p' });
    p.get('gone').getFile = async () => {
      throw fail('NotFoundError');
    };
    // Shorter, longer after the first read; the File from before can't be read any more (Chrome).
    for (const [name, data] of [['short', new Uint8Array(1000).fill(2)], ['long', new Uint8Array(9 << 20).fill(2)]]) {
      const f = p.get(name);
      const before = await f.getFile();
      let slices = 0;
      const slice = before.slice.bind(before);
      before.slice = (a, b) => (slices++ === 0 ? slice(a, b) : { arrayBuffer: async () => Promise.reject(fail('NotReadableError')) });
      let gets = 0;
      f.getFile = async () => (gets++ === 0 ? before : new File([data], name, { lastModified: 1 }));
    }
    // One that is never the same twice.
    p.get('never').getFile = async () => Object.assign(new File(['never'], 'never'), { slice: () => ({ arrayBuffer: async () => Promise.reject(fail('NotReadableError')) }) });
    const { tar, files, problems } = await pour(entries);
    assert.equal(files, 4);
    const got = python(tar);
    assert.deepEqual(problems.map((x) => x.path).sort(), ['p/gone', 'p/long', 'p/never', 'p/short']);
    assert.equal(got['p/gone'], undefined);
    const mixed = (rest, n) => sha(Buffer.concat([Buffer.alloc(1 << 20, 1), Buffer.alloc(n, rest)]));
    assert.equal(got['p/short'].hash, mixed(0, 2 << 20));
    assert.equal(got['p/long'].hash, mixed(2, 2 << 20));
    assert.equal(got['p/never'].hash, sha(Buffer.alloc(5)));
    assert.equal(got['p/fine'].hash, sha('fine'));

    const stop = new AbortController();
    stop.abort();
    await assert.rejects(pour(entries, { signal: stop.signal }), { name: 'AbortError' });
    await assert.rejects(listTree(root, [], ['p'], await meta(root), { top: 'p', signal: stop.signal }), { name: 'AbortError' });
  },

  'headers of 8 GiB and more, and of times before 1970'() {
    const header = tarHeader({ at: 'huge', type: 'file', mode: 0o644, size: 9 * 2 ** 30, mtime: -5 });
    const read = spawnSync('python3', ['-I', '-c', `
import io, sys, tarfile
with tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()), mode='r|') as t:
    m = t.next()
    print(m.name, m.size, int(m.mtime))`], { input: header });
    assert.equal(`${read.stdout}`.trim(), `huge ${9 * 2 ** 30} -5`, `${read.stderr}`);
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
