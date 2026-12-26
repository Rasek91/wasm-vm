// A machine's further shared folders (web/shares.js) in its record, against an origin private file
// system and an IndexedDB in memory: which folders can be one, picked ones and the browser's permission
// for them after a reload, what two machines (a clone) have of them, records that don't fit; and the
// console's side (web/moreshares.js) with a worker's answers.
// Part of `zig build test`:
//   node test/node/shares.mjs
import assert from 'node:assert/strict';

const fail = (name) => new DOMException(name, name);

class FakeFile {
  constructor(name, parent) {
    Object.assign(this, { kind: 'file', name, parent, data: '' });
  }

  async getFile() {
    return new File([this.data], this.name);
  }

  async createWritable() {
    let text = '';
    return { write: async (data) => (text += typeof data === 'string' ? data : await new Blob([data]).text()), close: async () => (this.data = text), abort: async () => {} };
  }
}

class FakeDir {
  constructor(name = '', parent = null) {
    Object.assign(this, { kind: 'directory', name, parent, children: new Map(), permission: 'granted' });
  }

  get(name, kind, create, Kind) {
    if (!this.children.has(name)) {
      if (!create) throw fail('NotFoundError');
      this.children.set(name, new Kind(name, this));
    }
    const h = this.children.get(name);
    if (h.kind !== kind) throw fail('TypeMismatchError');
    return h;
  }

  async getFileHandle(name, { create = false } = {}) {
    return this.get(name, 'file', create, FakeFile);
  }

  async getDirectoryHandle(name, { create = false } = {}) {
    return this.get(name, 'directory', create, FakeDir);
  }

  async removeEntry(name) {
    if (!this.children.delete(name)) throw fail('NotFoundError');
  }

  async *entries() {
    yield* [...this.children];
  }

  async *keys() {
    yield* [...this.children.keys()];
  }

  async *values() {
    yield* [...this.children.values()];
  }

  async isSameEntry(other) {
    return this === other;
  }

  async resolve(other) {
    const path = [];
    for (let h = other; h; h = h.parent) {
      if (h === this) return path;
      path.unshift(h.name);
    }
    return null;
  }

  async queryPermission({ mode }) {
    return this.permission === mode ? 'granted' : this.permission === 'granted' ? 'granted' : 'prompt';
  }

  async requestPermission({ mode }) {
    if (this.permission !== 'denied') this.permission = mode === 'read' && this.permission !== 'granted' ? 'read' : 'granted';
    return this.permission === 'denied' ? 'denied' : 'granted';
  }
}

const opfs = new FakeDir();
const idb = new Map();
globalThis.indexedDB = { open: () => {
  const request = (result) => ({ result });
  const store = { get: (k) => request(idb.get(k)), put: (v, k) => request(void idb.set(k, v)), delete: (k) => request(void idb.delete(k)), getAllKeys: () => request([...idb.keys()]) };
  const db = { close() {}, transaction: () => {
    const tx = { objectStore: () => store };
    setTimeout(() => tx.oncomplete());
    return tx;
  } };
  const req = { result: db };
  setTimeout(() => req.onsuccess());
  return req;
} };
Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { storage: { getDirectory: async () => opfs, estimate: async () => ({ usage: 0, quota: 1e12 }) } } });
globalThis.localStorage = { getItem: () => null, setItem() {} };
globalThis.location = new URL('http://localhost/');

const { MAX_SHARES, addShare, forgetFolders, readyShares, removeShare, shareProblem, sharesOf } = await import('../../web/shares.js');
const { createVm, listVms, readVm, removeVm, updateVm } = await import('../../web/vms.js');
const { MoreShares } = await import('../../web/moreshares.js');
const { META_NAME } = await import('../../web/sharemeta.js');
const { ShareFiles } = await import('../../web/sharefiles.js');

const image = { image: { url: '', id: 'a'.repeat(64) }, disks: [{ id: 'b'.repeat(64), size: 1 << 20, chunkSize: 1 << 16 }] };
const first = { kind: 'opfs', dir: 'share' };
const inOpfs = (name, dir = name, readOnly = false) => ({ name, id: `opfs:${dir}`, kind: 'opfs', dir, label: dir, readOnly });
const picked = (name, handle, readOnly = false) => {
  const folder = crypto.randomUUID();
  return { name, id: `pick:${folder}`, kind: 'pick', folder, handle, label: handle.name, readOnly };
};
const problemOf = (share, ...others) => shareProblem(share, [{ ...first, first: true }, ...others]);

const tests = {
  async 'what can be one more: a name for the guest, and a folder that is no part of another'() {
    assert.equal(await problemOf(inOpfs('work')), '');
    for (const [name, why] of [['', /not a name/], ['..', /not a name/], ['a/b', /not a name/], ['a\0', /not a name/], [' a', /spaces/], ['x'.repeat(256), /longer/], [META_NAME, /own file/]]) {
      assert.match(await problemOf(inOpfs(name, 'work')), why, JSON.stringify(name));
    }
    for (const dir of ['', '..', 'wasm-vm', 'wasm-vm/vms', 'shares/x', 'Shares']) assert.notEqual(await problemOf(inOpfs('n', dir)), '', dir);
    for (const [dir, other] of [['share', /first shared folder/], ['share/x', /first shared folder/], ['SHARE', /first shared folder/], ['work/a', /shared folder w/], ['work', /shared folder w/]]) {
      assert.match(await problemOf(inOpfs('n', dir), inOpfs('w', 'work')), other, dir);
    }
    assert.equal(await problemOf(inOpfs('n', 'shared'), inOpfs('w', 'work')), '');
    assert.equal(await problemOf(inOpfs('n', 'workshop'), inOpfs('w', 'work')), '');
    assert.match(await problemOf(inOpfs('W', 'n'), inOpfs('w', 'work')), /there is a shared folder named W/);
    const home = new FakeDir('home');
    const docs = await home.getDirectoryHandle('docs', { create: true });
    const music = await home.getDirectoryHandle('music', { create: true });
    assert.equal(await problemOf(picked('m', music), picked('d', docs)), '');
    for (const h of [docs, home]) assert.match(await problemOf(picked('n', h), picked('d', docs)), /can't be shared twice/);
    assert.match(await problemOf(picked('n', docs), picked('h', home)), /can't be shared twice/);
    assert.match(await shareProblem(picked('n', docs), [{ kind: 'pick', handle: home, first: true }]), /first shared folder/);
    assert.match(await problemOf(inOpfs('n'), ...Array.from({ length: MAX_SHARES }, (_, i) => inOpfs(`d${i}`))), /at most/);
  },

  async 'in the record: added, removed, the same for a clone; a picked one\'s handle goes with the last machine that has it'() {
    const vm = await createVm({ ...image, name: 'one' });
    assert.deepEqual(sharesOf(vm), []);
    const docs = new FakeDir('docs');
    const p = picked('d', docs, true);
    await addShare(vm.id, inOpfs('work'));
    const after = await addShare(vm.id, p);
    await assert.rejects(addShare(vm.id, inOpfs('work', 'other')), /named work/);
    const { handle, ...rest } = p;
    assert.deepEqual(sharesOf(after), [inOpfs('work'), rest]);
    assert.deepEqual(sharesOf(await readVm(vm.id)), sharesOf(after));
    assert.equal((await readyShares(after, first)).shares[1].handle, docs);
    // Another machine has none of them, and one with the same record's has the same folders.
    const other = await createVm({ ...image, name: 'two' });
    assert.deepEqual(sharesOf(other), []);
    await updateVm(other.id, (r) => ({ ...r, shares: after.shares }));
    await removeShare(vm.id, 'd');
    assert.deepEqual(sharesOf(await readVm(vm.id)).map((s) => s.name), ['work']);
    assert.equal(idb.size, 1);
    assert.equal((await readyShares(await readVm(other.id), first)).shares.length, 2);
    // (Not while there is a record that this page can't read.)
    const file = async (id) => (await (await (await (await opfs.getDirectoryHandle('wasm-vm')).getDirectoryHandle('vms')).getDirectoryHandle(id)).getFileHandle('vm.json'));
    const record = await file(vm.id);
    const good = record.data;
    await removeVm(other.id);
    record.data = JSON.stringify({ ...JSON.parse(good), format: 1000 });
    await forgetFolders();
    assert.equal(idb.size, 1);
    record.data = good;
    idb.set('picked', docs); // (the first one's, share.js)
    await forgetFolders();
    assert.deepEqual([...idb.keys()], ['picked']);
    await assert.rejects(addShare(crypto.randomUUID(), inOpfs('x')), /deleted/);
    for (const v of await listVms()) await removeVm(v.id);
  },

  async 'a record from somewhere else: what isn\'t a folder of the visitor\'s is left out'() {
    const uuid = crypto.randomUUID();
    const shares = [{ name: '../x', kind: 'opfs', dir: 'a' }, { name: 'a', kind: 'opfs', dir: 'wasm-vm' }, { name: 'b', kind: 'opfs', dir: 'shares/evil' }, { name: 'c', kind: 'opfs' }, { name: 'd', kind: 'pick', folder: 'picked' },
      { name: 'e', kind: 'new' }, null, 7, { name: 'f', kind: 'opfs', dir: './f//g/', ro: true }, { name: 'g', kind: 'pick', folder: uuid }];
    assert.deepEqual(sharesOf({ shares }), [inOpfs('f', 'f/g', true), { name: 'g', id: `pick:${uuid}`, kind: 'pick', folder: uuid, label: 'g', readOnly: false }]);
    for (const none of [undefined, 'x', {}]) assert.deepEqual(sharesOf({ shares: none }), []);
    // Two that overlap, or one that is now the first one: said, and not shared.
    const { shares: ready, left } = await readyShares({ shares: [{ name: 'a', kind: 'opfs', dir: 'work' }, { name: 'b', kind: 'opfs', dir: 'work/in' }, { name: 'c', kind: 'opfs', dir: 'share' }] }, first);
    assert.deepEqual([ready.map((s) => s.name), left.map((l) => l.name)], [['a'], ['b', 'c']]);
  },

  async 'after a reload: a picked folder waits for the permission it needs, or is lost'() {
    const vm = await createVm({ ...image, name: 'one' });
    const [rw, ro] = [new FakeDir('rw'), new FakeDir('ro')];
    await addShare(vm.id, picked('rw', rw));
    const now = await addShare(vm.id, picked('ro', ro, true));
    const locked = async () => (await readyShares(now, first)).shares.map((s) => [s.name, s.locked, s.lost]);
    assert.deepEqual(await locked(), [['rw', false, false], ['ro', false, false]]);
    // (To read alone is enough for the read-only one.)
    rw.permission = ro.permission = 'read';
    assert.deepEqual(await locked(), [['rw', true, false], ['ro', false, false]]);
    rw.permission = ro.permission = 'prompt';
    assert.deepEqual(await locked(), [['rw', true, false], ['ro', true, false]]);
    idb.clear();
    assert.deepEqual(await locked(), [['rw', true, true], ['ro', true, true]]);
    await removeVm(vm.id);
  },

  async 'in the console: a change reaches the guest and the record, or neither'() {
    let vm = await createVm({ ...image, name: 'one' });
    const docs = new FakeDir('docs');
    vm = await addShare(vm.id, picked('docs', docs, true));
    docs.permission = 'prompt';
    const said = [];
    let running = true;
    let busy = '';
    let answer = () => ({});
    const make = async (off = '') => {
      const main = new ShareFiles(first, { status() {} });
      const more = new MoreShares({ vm, main, off, running: () => running, busy: () => busy, status() {}, ask: null, log: (level, text) => said.push(text),
        post: (message) => (said.push([message.add?.name ?? `-${message.remove}`, message.add?.locked, message.add?.readOnly]), queueMicrotask(() => answer && more.done({ id: message.id, ...answer() }))) });
      await more.load();
      return more;
    };
    const more = await make();
    assert.match(said.pop(), /permission again .*"docs"/);
    assert.deepEqual(more.forWorker().map((s) => [s.name, s.locked, s.readOnly]), [['docs', true, true]]);
    assert.deepEqual(more.about().map(({ name, ro }) => [name, ro]), [['docs', true]]);
    // Allowed again: the worker gets it open. The page can't write there, as the browser lets it read only.
    await more.allow(more.list[0]);
    assert.deepEqual([said.shift(), more.list[0].share.locked, docs.permission], [['docs', false, true], false, 'read']);
    assert.match(more.list[0].readOnly, /read-only/);
    // One more; names of others and of what is in the first one aren't free.
    said.length = 0;
    await more.addNow(inOpfs('work', 'work', true));
    assert.deepEqual([said[0], sharesOf(await readVm(vm.id)).map((s) => s.name), more.list[1].guestPath, more.list[1].readOnly], [['work', false, true], ['docs', 'work'], '/root/share/work', false]);
    await (await opfs.getDirectoryHandle('share', { create: true })).getDirectoryHandle('taken', { create: true });
    await assert.rejects(more.addNow(inOpfs('taken')), /has a file or folder named taken/);
    await assert.rejects(more.addNow(inOpfs('work', 'x')), /named work/);
    // The first one's side of it: nothing dropped there gets that name.
    let told = '';
    more.main.status = (text) => (told = text);
    assert.equal(await more.main.add([new File(['x'], 'work')]), 0);
    assert.match(told, /\/root\/share\/work is another shared folder/);
    // The worker says no: the record is as before.
    answer = () => ({ error: 'no room' });
    await assert.rejects(more.addNow(inOpfs('bad')), /no room/);
    assert.deepEqual([sharesOf(await readVm(vm.id)).map((s) => s.name), more.list.length], [['docs', 'work'], 2]);
    // The machine stops before it answers: the next start has it.
    answer = null;
    const added = more.addNow(inOpfs('late'));
    while (more.waiting.size === 0) await new Promise((r) => setTimeout(r));
    assert.deepEqual(more.forWorker().map((s) => s.name), ['docs', 'work', 'late']);
    more.halted();
    await added;
    answer = () => ({});
    busy = 'a snapshot is being taken';
    await assert.rejects(more.remove(more.list[1]), /a snapshot/);
    busy = '';
    running = false;
    said.length = 0;
    await more.remove(more.list[1]);
    assert.deepEqual([said.length, more.list.map((f) => f.share.name), sharesOf(await readVm(vm.id)).map((s) => s.name)], [1, ['docs', 'late'], ['docs', 'late']]);
    more.failed([{ name: 'late', why: 'gone' }]);
    assert.equal(more.list.length, 1);
    said.length = 0;
    more.resumed([]);
    more.resumed([{ name: 'a', other: true }, { name: 'b', other: false }]);
    assert.match(said.join(), /"a" is another folder now, "b" isn't shared any more/);
    // A start without them says which, and changes nothing of the machine.
    vm = await readVm(vm.id);
    said.length = 0;
    const none = await make('check mode has the first one only');
    assert.match(said[0], /"docs", "late": check mode/);
    assert.deepEqual([none.forWorker(), none.about()], [[], null]);
    await assert.rejects(none.change(() => assert.fail()), /check mode/);
    await removeVm(vm.id);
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
process.exit(failed === 0 ? 0 : 1);
