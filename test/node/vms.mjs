// The VMs' records and places (web/vms.js) on an origin private file system in memory: an image's
// default VM on the overlay, snapshots and settings a page from before VMs left (nothing moves, and
// that page goes on with them), its record's writing interrupted at every step, no room for it, two
// tabs at once, a record of a newer page or a damaged one; two VMs of one image with their own
// writes and snapshots (and a snapshot of one imported into the other), ?vm='s check of the image,
// the settings of each, images of other origins (which get nothing of the page's own), compaction,
// a VM's removal, which frees its files and nobody else's, clones (of the disks as they are or as a
// snapshot has them, with the snapshots or without, interrupted at every step, stopped, without room,
// of a VM that is open), the names and notes of snapshots, snapshots of a VM that is off (interrupted at
// every step too), which snapshot comes from which (branches, one deleted with another on the same chunks,
// interrupted at every step; what a file says of it: cycles, too deep a tree), VMs with a disk bigger than the image's or with blank ones (added, enlarged,
// removed: interrupted at every step), and what the start page's list says of each: its state (from
// the locks and the records), its size, its name. And VMs of a disk file (web/diskfile.js, its
// worker): read in place or copied, one that changed, what goes with them.
// Exports (web/export.js): a disk as a raw image, and a whole VM as a file that another browser makes one of
// again, in full, interrupted, damaged and made up by somebody.
// Part of `zig build test`:
//   node test/node/vms.mjs
import assert from 'node:assert/strict';
import { Disk, DiskHost, MemoryStore, Overlay } from '../../web/disk.js';
import { SyncFiles } from '../../web/opfs.js';
import { deflate } from '../../web/pack.js';
import { appendFileSync, mkdtempSync, openAsBlob, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// --- The browser's side: OPFS, Web Locks, localStorage. ---

const fail = (name) => new DOMException(name, name);
// Every change of the file system: `limit` of them go through, then they fail (a crash: as if the
// page were gone from there on) or, with `quota`, only the ones that need room.
// (`sync`: the workers' writes count too.)
const disk = { steps: 0, limit: Infinity, quota: false, sync: false };
const step = (needsRoom = false) => {
  if (disk.quota) {
    if (needsRoom) throw fail('QuotaExceededError');
    return;
  }
  if (disk.steps >= disk.limit) throw fail('AbortError');
  disk.steps++;
};

class FakeFile {
  constructor(name) {
    Object.assign(this, { kind: 'file', name, data: new Uint8Array(0), open: false, writers: 0 });
  }

  async getFile() {
    return new Blob([this.data]);
  }

  // The new contents go to a file of their own, which takes this one's place when the stream closes.
  async createWritable() {
    if (this.open) throw fail('NoModificationAllowedError');
    step();
    this.writers++;
    const parts = [];
    return {
      write: async (bytes) => {
        step(true);
        parts.push(bytes.slice());
      },
      close: async () => {
        step();
        this.writers--;
        this.data = new Uint8Array(await new Blob(parts).arrayBuffer());
      },
      abort: async () => this.writers--,
    };
  }

  async createSyncAccessHandle() {
    if (this.open || this.writers > 0) throw fail('NoModificationAllowedError');
    this.open = true;
    return {
      getSize: () => this.data.length,
      read: (dst, { at }) => {
        const src = this.data.subarray(at, at + dst.length);
        dst.set(src);
        return src.length;
      },
      write: (src, { at }) => {
        if (disk.sync) step();
        if (this.data.length < at + src.length) this.truncate(at + src.length);
        this.data.set(src, at);
        return src.length;
      },
      truncate: (n) => {
        if (disk.sync) step();
        this.truncate(n);
      },
      flush: () => {},
      close: () => (this.open = false),
    };
  }

  truncate(n) {
    const data = new Uint8Array(n);
    data.set(this.data.subarray(0, n));
    this.data = data;
  }
}

class FakeDir {
  constructor(name = '') {
    Object.assign(this, { kind: 'directory', name, children: new Map() });
  }

  get(name, kind, create, Kind) {
    let h = this.children.get(name);
    if (!h) {
      if (!create) throw fail('NotFoundError');
      step();
      this.children.set(name, (h = new Kind(name)));
    }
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
    const h = this.children.get(name);
    if (!h) throw fail('NotFoundError');
    const busy = (f) => (f.kind === 'file' ? f.open : [...f.children.values()].some(busy));
    if (busy(h)) throw fail('NoModificationAllowedError');
    step();
    this.children.delete(name);
  }

  async *entries() {
    yield* [...this.children];
  }

  async *values() {
    yield* [...this.children.values()];
  }
}

let root = new FakeDir();
let room = { quota: 1e9, usage: 0 };
const held = new Map(); // lock name -> { mode, count }
const waiting = [];
const free = (name, mode) => !held.has(name) || (mode === 'shared' && held.get(name).mode === 'shared');
const locks = {
  async request(name, options, f) {
    if (typeof options === 'function') [options, f] = [{}, options];
    const mode = options.mode ?? 'exclusive';
    if (!free(name, mode) && options.ifAvailable) return f(null);
    while (!free(name, mode)) await new Promise((resolve) => waiting.push(resolve));
    const h = held.get(name) ?? { mode, count: 0 };
    h.count++;
    held.set(name, h);
    try {
      return await f({ name, mode });
    } finally {
      if (--h.count === 0) held.delete(name);
      for (const w of waiting.splice(0)) w();
    }
  },
  query: async () => ({ held: [...held].map(([name, { mode }]) => ({ name, mode })), pending: [] }),
};
Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { locks, storage: { getDirectory: async () => root, estimate: async () => room } } });
const local = new Map();
globalThis.localStorage = { getItem: (k) => local.get(k) ?? null, setItem: (k, v) => local.set(k, v), removeItem: (k) => local.delete(k) };
globalThis.BroadcastChannel = undefined;
globalThis.location = new URL('http://page.test/console.html');
globalThis.history = { replaceState: (_, __, url) => (globalThis.location = new URL(url, globalThis.location)) };
console.warn = () => {};
// (pack-worker.js, as an export needs it.)
const PackWorker = class {
  postMessage({ id, bytes }) {
    deflate(bytes).then((packed) => this.onmessage({ data: { type: 'deflated', id, bytes: packed } }));
  }

  terminate() {}
};
globalThis.Worker = PackWorker;

const { checkMeta, compactOverlay, diskId, encodeOverlay, exportBlob, importSnapshot, labelSnapshot, listSnapshots, otherCds, readsMachine, removeAutomatic, removeSnapshot, resetPlace, restoreDisks, saveDisks, sha256, hex } =
  await import('../../web/snapshot.js');
const { MAX_NAME, nameText } = await import('../../web/text.js');
const { CdDrives } = await import('../../web/cddrive.js');
const { cameFrom, cdId, cdFor, cdsOf, createVm, drivesOf, fileOfVm, defaultId, defaultPlace, displayOf, fitsDisks, freeName, hasWrites, heldLocks, holdVm, listVms, openDefault, otherDisks, placeOf, placesOf, readVm, removeVm, showRunning,
  leftOffAs, pathOfVm, savedDisks, storesOf, suspendedAs, updateVm, usageOf, vmDisks, vmSnapshots, vmState } = await import('../../web/vms.js');
const { known, pathFrom, pathOf, sourceOf, treeOf } = await import('../../web/snaptree.js');
const { nextName, noteOf, titleOf } = await import('../../web/snapinfo.js');
const { cloneVm, cloneable, removeHalfCopies } = await import('../../web/clone.js');
const { addDisk, ejectCd, enlargeDisk, finishMove, finishMoves, insertCd, removeDisk, snapshotsWith } = await import('../../web/vmdisks.js');
const { ownerOf } = await import('../../web/trust.js');
const { applyRemembered, forgetSettings, problem, ramItems, remember, rememberFrom, rememberView, settingsOf, settingsOfVm, settingsUrl, sharesSettings, usedBefore } = await import('../../web/settings.js');

// Every file, { path: its contents }.
function files(dir = root, at = '', out = {}) {
  for (const [name, h] of dir.children) {
    if (h.kind === 'directory') files(h, `${at}${name}/`, out);
    else out[`${at}${name}`] = Buffer.from(h.data).toString('hex');
  }
  return out;
}
const under = (path) => Object.keys(files()).filter((f) => f.startsWith(path));

// --- An image with two disks, and a machine on it. ---

const CHUNK = 1024;
const spec = (chunks) => ({ size: chunks.length * CHUNK, chunk_size: CHUNK, compression: 'none', chunks });
const vda = spec(['aa', null, 'bb', 'cc']);
const vdb = spec([null, null]);
for (const d of [vda, vdb]) d.id = await diskId(d);
const disks = [vda, vdb];
const imageId = hex(await sha256('image {"disk":1}'));
const image = { url: '', id: imageId };
const of = { image, disks, name: 'Terminal' };
const legacy = { snapshots: 'wasm-vm/snapshots', disks: disks.map((d) => `wasm-vm/disks/${d.id}`) };

// Runs `f(disks)` on the machine whose overlays are at `place`, as worker.js opens them.
async function on(place, f, specs = disks) {
  const open = [];
  for (const [k, d] of specs.entries()) {
    const store = await SyncFiles.open(place.disks[k], ['index', 'data']);
    const disk = new Disk({ base: null, ...d }, { overlay: new Overlay(store, d.chunk_size, d.chunks.length), verify: false,
      load: d.base ? null : async (i) => new Uint8Array(CHUNK).fill(0xa0 + i).buffer });
    disk.id = d.id;
    open.push(disk);
  }
  try {
    return await f(open);
  } finally {
    for (const d of open) {
      d.flush();
      d.overlay.store.close();
    }
  }
}
const write = (place, k, i, byte) => on(place, (d) => d[k].write(i * CHUNK, [new Uint8Array(CHUNK).fill(byte)]));
const read = (place, k, i) => on(place, async (d) => {
  const out = new Uint8Array(CHUNK);
  await d[k].read(i * CHUNK, [out]);
  assert.ok(out.every((b) => b === out[0]));
  return out[0];
});
// A snapshot of the disks (snapshot.js saveSnapshot without the machine): its files as it writes them.
const snapshot = (place, id, extra = {}) => snapshotOf(place, id, disks, extra);
const snapshotOf = (place, id, specs, extra = {}) => on(place, async (d) => {
  const meta = { id, created: Date.now(), imageId, engine: 'e', mem: '32', bytes: 4, pack: { format: 'deflate-raw', blockBytes: 1 << 20, blocks: 0, tableOffset: 4 },
    disks: d.map((x) => ({ id: x.id, instance: x.overlay.instance })), ...extra };
  const f = await SyncFiles.open(`${place.snapshots}/${id}`, ['machine', 'disk0', 'disk1', 'meta.json']);
  f.write('machine', 0, new Uint8Array(4));
  for (const [k, x] of d.entries()) {
    const slots = x.overlay.freeze();
    f.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
    x.overlay.done(slots);
  }
  f.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(meta)));
  f.close();
  return meta;
}, specs);
// Changes the meta.json of snapshot `id`.
async function updateMeta(place, id, change) {
  const f = await SyncFiles.open(`${place.snapshots}/${id}`, ['meta.json']);
  const bytes = new Uint8Array(f.size('meta.json'));
  f.read('meta.json', 0, bytes);
  f.truncate('meta.json', 0);
  f.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(change(JSON.parse(new TextDecoder().decode(bytes))))));
  f.close();
}
// What disk 0's chunk `i` has in snapshot `id`.
const inSnapshot = (place, id, i) => on(place, async (d) => {
  const f = await SyncFiles.open(`${place.snapshots}/${id}`, ['disk0'], { create: false });
  const slots = new Uint32Array(vda.chunks.length);
  f.read('disk0', 0, new Uint8Array(slots.buffer));
  f.close();
  const out = new Uint8Array(1);
  d[0].overlay.store.read('data', (slots[i] - 1) * CHUNK, out);
  return out[0];
});

// What a page from before VMs left: disk writes, a snapshot with an older state, settings.
async function oldPage() {
  root = new FakeDir();
  Object.assign(disk, { steps: 0, limit: Infinity, quota: false });
  held.clear();
  local.clear();
  await write(legacy, 0, 1, 0x11);
  await write(legacy, 1, 0, 0x22);
  await snapshot(legacy, 'snap-old');
  await write(legacy, 0, 1, 0x33);
  local.set('wasm-vm-settings', JSON.stringify({ images: { '': { ram: '512', smp: '2' }, 'desktop/': { ram: '1024' } }, wisp: { url: 'ws://h/', token: 't' } }));
}
const oldData = async (place) => {
  assert.equal(await read(place, 0, 1), 0x33);
  assert.equal(await read(place, 1, 0), 0x22);
  assert.equal(await read(place, 0, 0), 0xa0); // (the image's)
  assert.deepEqual((await listSnapshots(imageId, place.snapshots)).map((m) => m.id), ['snap-old']);
  assert.equal(await inSnapshot(place, 'snap-old', 1), 0x11);
};

// --- The migration. ---

// An image's data from before becomes its default VM: only a record is added.
{
  await oldPage();
  const before = files();
  const vm = await openDefault(of);
  assert.deepEqual(Object.keys(files()).filter((f) => !(f in before)), [`wasm-vm/vms/${vm.id}/vm.json`]);
  for (const [f, data] of Object.entries(before)) assert.equal(files()[f], data, f);
  const place = placeOf(vm, disks);
  assert.deepEqual(place, legacy);
  await oldData(place);
  assert.equal(settingsOfVm(vm).ram, '512');
  assert.deepEqual([vm.format, vm.default, vm.name, vm.disks[0].base, vm.disks[0].size], [1, true, 'Terminal', { image: 0, id: vda.id }, vda.size]);
  assert.match(vm.id, /^[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  // The next visit: the same record. The page from before VMs writes on, and both see it.
  assert.deepEqual(await openDefault(of), vm);
  await write(legacy, 0, 3, 0x44);
  assert.equal(await read(placeOf(await readVm(vm.id), disks), 0, 3), 0x44);
  // A new kernel in the image: the same disks, so the same VM (as the overlays were the same).
  const id2 = hex(await sha256('image {"disk":1,"kernel":2}'));
  const next = await openDefault({ ...of, image: { url: 'copy/', id: id2 } });
  assert.deepEqual([next.id, next.image, next.created], [vm.id, { url: 'copy/', id: id2 }, vm.created]);
  assert.equal((await listVms()).length, 1);
  // Another content: another VM, and the old one's data stays.
  const other = [{ ...vda, chunks: ['dd', null, 'bb', 'cc'] }, vdb];
  other[0] = { ...other[0], id: await diskId(other[0]) };
  assert.notEqual((await openDefault({ ...of, disks: other })).id, vm.id);
  assert.throws(() => placeOf(vm, other), /isn't the one the VM was made from/);
  await oldData(legacy);
  assert.equal((await listVms()).length, 2);
}

// The display of an image's vm.json: an "auto" there is a new machine's; one that ran keeps what it had.
{
  await oldPage();
  assert.deepEqual(['1', '800x600', '0', null].map((own) => displayOf(null, own, 'x', true)), ['1', '800x600', '0', null]);
  assert.deepEqual([displayOf(null, 'auto', 'x', false), displayOf(null, 'auto', 'x', true)], ['auto', '1']);
  const vm = await openDefault(of);
  assert.equal(displayOf(vm, 'auto', vm.image.id, false), 'auto');
  // It ran, with this same image: that had auto then too. (On a phone as well.)
  const ran = await updateVm(vm.id, (r) => ({ ...r, lastRun: 5 }));
  assert.equal(displayOf(ran, 'auto', vm.image.id, true), 'auto');
  // The image changed since: before auto was the desktop image's it had 1. Told by the record of ?vm=, and
  // kept by the default VM's, whose image is brought up to date.
  const id2 = hex(await sha256('image {"disk":1,"display":"auto"}'));
  assert.equal(displayOf(ran, 'auto', id2, false), '1');
  const next = await openDefault({ ...of, image: { url: 'desktop/', id: id2 } });
  assert.deepEqual([next.image.id, next.display, displayOf(next, 'auto', id2, false)], [id2, '1', '1']);
  // What it had when it last ran counts; an image's own size is as the image has it now.
  assert.equal(displayOf({ ...next, display: 'auto' }, 'auto', 'another', false), 'auto');
  assert.equal(displayOf({ ...next, display: 'auto' }, '800x600', 'another', false), '800x600');
}

// The View menu's choice goes to the machine's settings, beside the others; not if its display is from
// its URL alone.
{
  await oldPage();
  const vm = await openDefault({ ...of, image: { ...of.image, url: 'desktop/' } });
  await rememberView(vm, { display: '1', view: '100' }, false);
  assert.equal(settingsOfVm(vm).display, undefined);
  await rememberView(vm, { display: '1', view: '100' }, true);
  assert.deepEqual(settingsOfVm(vm), { ram: '1024', display: '1', view: '100' });
  await rememberView(vm, { display: 'auto', view: '' }, false);
  assert.deepEqual(settingsOfVm(vm), { ram: '1024', display: 'auto', view: '' });
  assert.equal(JSON.parse(local.get('wasm-vm-settings')).wisp.url, 'ws://h/');
  const own = await createVm({ ...of, name: 'Own', settings: { ram: '512', display: '1' } });
  await rememberView(own, { display: '1432x816', view: '' }, false);
  assert.deepEqual((await readVm(own.id)).settings, { ram: '512', display: '1432x816', view: '' });
  // In the URL and back; not beside auto.
  const url = (s) => new URL(settingsUrl({ ...settingsOf(new URL('https://x.test/console.html')), ...s }, new URL('https://x.test/console.html')));
  assert.equal(url({ display: '800x600', view: '100' }).hash, '#display=800x600&view=100');
  assert.equal(settingsOf(url({ display: '800x600', view: '100' })).view, '100');
  assert.equal(url({ display: 'auto', view: '100' }).hash, '#display=auto');
}

// Interrupted at every step of it, or out of room: the old data is there, for this page (which runs
// the VM without a record), for the page from before, and for the next visit, which makes the record.
{
  let interrupted = 0;
  for (let k = 0; ; k++) {
    await oldPage();
    Object.assign(disk, { steps: 0, limit: k });
    const vm = await openDefault(of);
    const whole = !vm.unsaved;
    disk.limit = Infinity;
    await oldData(placeOf(vm, disks));
    await oldData(legacy);
    // (A record is there or isn't, never half of one.)
    assert.equal((await listVms()).length, whole ? 1 : 0);
    const again = await openDefault(of);
    assert.equal(again.id, vm.id);
    assert.ok(!again.unsaved);
    assert.equal((await listVms()).length, 1);
    await oldData(placeOf(again, disks));
    if (whole) break;
    interrupted++;
  }
  assert.ok(interrupted >= 5, `${interrupted} steps interrupted`); // vms/, <id>/, vm.json, its stream, its bytes, in place
  await oldPage();
  disk.quota = true;
  const vm = await openDefault(of);
  assert.ok(vm.unsaved);
  await oldData(placeOf(vm, disks));
  disk.quota = false;
  assert.ok(!(await openDefault(of)).unsaved);
}

// Two tabs at once: one VM. The second has its disks busy (it keeps its writes in memory: worker.js).
{
  await oldPage();
  const [a, b] = await Promise.all([openDefault(of), openDefault(of)]);
  assert.deepEqual(a, b);
  assert.equal((await listVms()).length, 1);
  const place = placeOf(a, disks);
  await on(place, async () => {
    await assert.rejects(SyncFiles.open(placeOf(b, disks).disks[0], ['index'], { waitMs: 0 }), { code: 'EBUSY' });
    await assert.rejects(SyncFiles.open(legacy.disks[0], ['index'], { waitMs: 0 }), { code: 'EBUSY' });
  });
}

// A record of a newer page: left alone. A damaged one: the default VM runs, and it isn't overwritten.
{
  await oldPage();
  const vm = await openDefault(of);
  const file = root.children.get('wasm-vm').children.get('vms').children.get(vm.id).children.get('vm.json');
  file.data = new TextEncoder().encode(JSON.stringify({ ...vm, format: 4, disks: 'elsewhere' }));
  await assert.rejects(openDefault(of), /newer version of this page/);
  await assert.rejects(readVm(vm.id), /newer version of this page/);
  await assert.rejects(updateVm(vm.id, (r) => r), /newer version of this page/);
  assert.deepEqual(await listVms(), []);
  file.data = new TextEncoder().encode('{"format":1,');
  await assert.rejects(readVm(vm.id), /damaged/);
  const run = await openDefault(of);
  assert.ok(run.unsaved);
  await oldData(placeOf(run, disks));
  assert.equal(new TextDecoder().decode(file.data), '{"format":1,');
  // What this page doesn't know: kept in the record, and not run if it's a disk.
  file.data = new TextEncoder().encode(JSON.stringify({ ...vm, mac: 'x' }));
  assert.equal((await updateVm(vm.id, (r) => ({ ...r, name: 'New name' }))).mac, 'x');
  assert.deepEqual([(await readVm(vm.id)).name, (await readVm(vm.id)).mac], ['New name', 'x']);
  assert.throws(() => placeOf({ ...vm, disks: [...vm.disks, { store: 's', size: 1 }] }, disks), /a disk this version of the page doesn't know/);
  assert.throws(() => placeOf({ ...vm, disks: [{ ...vm.disks[0], size: 2 * vda.size }, vm.disks[1]] }, disks), /a size that doesn't fit/);
}

// Whose a machine is, in the ways a URL can look like the page's own (trust.mjs has the rest).
{
  const page = new URL('https://site.test/wasm-vm/console.html?image=x');
  for (const evil of ['https://EVIL.test:443/img/vm.json', '//evil.test/img/', 'https:/\\evil.test/img/', 'https://site.test@evil.test/']) assert.equal(ownerOf([evil], page), 'https://evil.test', evil);
  for (const near of ['http://site.test/', 'https://site.test:8443/', 'https://x.site.test/']) assert.notEqual(ownerOf([near], page), '', near);
}

// An image of another origin with the same vm.json: a VM of its own, which gets nothing of what is
// kept for the page's own image, or was before; one per origin.
{
  for (const visited of [false, true]) {
    await oldPage();
    if (visited) await openDefault(of);
    const before = files();
    const foreign = { ...of, image: { url: 'https://evil.test/img/', id: imageId }, owner: 'https://evil.test' };
    const evil = await openDefault(foreign);
    const place = placeOf(evil, disks);
    assert.equal(evil.owner, 'https://evil.test');
    assert.deepEqual(place, { snapshots: `wasm-vm/vms/${evil.id}/snapshots`, disks: [0, 1].map((k) => `wasm-vm/vms/${evil.id}/disks/${k}`) });
    assert.deepEqual(await defaultPlace(foreign), place);
    assert.deepEqual(await defaultPlace(of), legacy);
    assert.deepEqual([await hasWrites(place.disks), await hasWrites(legacy.disks)], [false, true]);
    assert.equal(await read(place, 0, 1), 0); // (the image's: a chunk of zeros)
    assert.deepEqual(await listSnapshots(imageId, place.snapshots), []);
    // What it writes, takes, compacts, resets and removes is its own.
    await write(place, 0, 1, 0x66);
    await snapshot(place, 'snap-evil');
    await on(place, ([d]) => compactOverlay(d.id, d.overlay, place.snapshots));
    const mine = await openDefault(of);
    assert.notEqual(mine.id, evil.id);
    assert.equal(mine.image.url, '');
    await oldData(placeOf(mine, disks));
    assert.deepEqual(await openDefault(foreign), evil);
    const third = await openDefault({ ...foreign, owner: 'https://third.test' });
    assert.notEqual(third.id, evil.id);
    assert.equal(await read(placeOf(third, disks), 0, 1), 0);
    assert.ok(placesOf(await listVms()).overlays.includes(`wasm-vm/vms/${evil.id}/disks`));
    await resetPlace(imageId, place);
    await oldData(legacy);
    assert.equal(await hasWrites(place.disks), false);
    await write(place, 0, 1, 0x67);
    await removeVm(evil.id);
    assert.deepEqual(under(`wasm-vm/vms/${evil.id}`), []);
    for (const [f, data] of Object.entries(before)) assert.equal(files()[f], data, f);
    // Nor does the page's own get away with a foreign one's: removing it leaves that.
    await write(placeOf(third, disks), 0, 1, 0x68);
    await removeVm(mine.id);
    assert.equal(await read(placeOf(third, disks), 0, 1), 0x68);
  }
  // Without disks too (its snapshots), and if no record can be written.
  await oldPage();
  disk.quota = true;
  const evil = await openDefault({ image: { url: 'https://evil.test/', id: imageId }, disks: [], name: 'initrd', owner: 'https://evil.test' });
  assert.ok(evil.unsaved);
  assert.deepEqual(placeOf(evil, []), { snapshots: `wasm-vm/vms/${evil.id}/snapshots`, disks: [] });
  disk.quota = false;
}

// An image without disks (a kernel and an initrd only): by the image, its snapshots too.
{
  await oldPage();
  const vm = await openDefault({ image, disks: [], name: 'initrd' });
  assert.deepEqual(placeOf(vm, []), { snapshots: 'wasm-vm/snapshots', disks: [] });
  assert.notEqual(vm.id, await defaultId('other', []));
}

// --- Two VMs of one image. ---
{
  await oldPage();
  const a = await openDefault(of);
  const b = await createVm({ ...of, name: 'Test box' });
  const [pa, pb] = [placeOf(a, disks), placeOf(b, disks)];
  assert.deepEqual(pb, { snapshots: `wasm-vm/vms/${b.id}/snapshots`, disks: [0, 1].map((k) => `wasm-vm/vms/${b.id}/disks/${k}`) });
  // The new one starts from the image; each has its own writes and snapshots.
  assert.equal(await read(pb, 0, 1), 0);
  await write(pb, 0, 1, 0x55);
  const m = await snapshot(pb, 'snap-b');
  await write(pb, 0, 1, 0x66);
  assert.deepEqual([await read(pa, 0, 1), await read(pb, 0, 1)], [0x33, 0x66]);
  await oldData(pa);
  assert.deepEqual((await listSnapshots(imageId, pb.snapshots)).map((x) => x.id), ['snap-b']);
  // Compaction keeps what the VM's own snapshot points to, in its own overlay.
  await on(pb, async ([d]) => {
    d.overlay.unpin([]); // (as if nothing pinned it yet)
    await compactOverlay(d.id, d.overlay, pb.snapshots);
    assert.equal(d.overlay.usage().pinned, 1);
  });
  assert.equal(await inSnapshot(pb, 'snap-b', 1), 0x55);
  // Back to its snapshot (?restore=): its disks only.
  await on(pb, (d) => {
    for (const x of d) x.overlay.store.persistent = true; // (worker.js, of what is in OPFS)
    return restoreDisks({ disks: d, place: pb, meta: m });
  });
  assert.equal(await read(pb, 0, 1), 0x55);
  await assert.rejects(on(pa, (d) => {
    for (const x of d) x.overlay.store.persistent = true;
    return restoreDisks({ disks: d, place: pa, meta: m });
  }));
  await oldData(pa);
  await write(pb, 0, 1, 0x66);
  // A snapshot of one exported and imported into the other (Node has no page workers: chunks as
  // check mode's snapshots have them).
  await on(pb, async (d) => {
    const parts = await Promise.all(d.map(async (x) => new Blob(await encodeOverlay(x.overlay, x.overlay.slots.slice()))));
    const pending = { ...m, id: 'snap-c', disks: disks.map((x) => ({ id: x.id, pending: true, layout: 2 })) };
    const f = await SyncFiles.open(`${pb.snapshots}/snap-c`, ['machine', 'disk0', 'disk1', 'import0', 'import1', 'meta.json']);
    f.write('machine', 0, new Uint8Array(4));
    for (const [k, p] of parts.entries()) f.write(`import${k}`, 0, new Uint8Array(await p.arrayBuffer()));
    f.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(pending)));
    f.close();
  });
  const file = await exportBlob((await listSnapshots(imageId, pb.snapshots)).find((x) => x.id === 'snap-c'), pb);
  const imported = await importSnapshot(file, { imageId, disks, place: pa });
  assert.deepEqual((await listSnapshots(imageId, pa.snapshots)).map((x) => x.id).sort(), ['snap-c', 'snap-old']);
  assert.equal(imported.disks[0].pending, true);
  await removeSnapshot('snap-c', pa.snapshots);
  assert.equal((await listSnapshots(imageId, pb.snapshots)).length, 2);
  // Storage counts every VM's: the image's default overlay and the others'.
  assert.deepEqual([...storesOf(vda.id, await listVms())].sort(), [pa.disks[0], pb.disks[0]].sort());
  assert.deepEqual(placesOf(await listVms()), { overlays: ['wasm-vm/disks', `wasm-vm/vms/${b.id}/disks`], snapshots: ['wasm-vm/snapshots', pb.snapshots] });

  // Settings: the default VM's are the image's (as an older page has them), the other's its own.
  await remember({ ...settingsOf(new URL('http://page.test/console.html?vm=x')), vm: b.id, ram: '768', smp: '1' });
  assert.equal(JSON.parse(local.get('wasm-vm-settings')).images[''].ram, '512');
  // The ports into the guest: each VM's own, and what a link may use unasked is that VM's.
  await remember({ ...settingsOf(new URL(`http://page.test/console.html?vm=${b.id}#wisp=ws://h/&publish=2222:22`)), ram: '768', smp: '1' });
  assert.deepEqual([usedBefore('image/', await readVm(b.id)).publish, usedBefore('image/').publish], ['2222:22', '']);
  await remember({ ...settingsOf(new URL(`http://page.test/console.html?vm=${b.id}`)), ram: '768', smp: '1' });
  assert.equal(usedBefore('image/', await readVm(b.id)).publish, '');
  location = new URL('http://page.test/console.html');
  assert.ok(applyRemembered());
  assert.equal(location.search, '?ram=512&smp=2');
  location = new URL(`http://page.test/console.html?vm=${b.id}`);
  assert.ok(applyRemembered(await readVm(b.id)));
  assert.equal(location.search, `?vm=${b.id}&ram=768&smp=1`);
  // (The URL's own options win; the panel's URL keeps the VM.)
  assert.equal(applyRemembered(await readVm(b.id)), null);
  assert.equal(new URL(settingsUrl({ ...settingsOf(location), ram: '256' })).search, `?vm=${b.id}&ram=256&smp=1`);
  location = new URL(`http://page.test/console.html?vm=${a.id}`);
  assert.ok(applyRemembered(await readVm(a.id)));
  assert.equal(location.search, `?vm=${a.id}&ram=512&smp=2`);
  await remember({ ...settingsOf(location), ram: '640' });
  assert.equal(JSON.parse(local.get('wasm-vm-settings')).images[''].ram, '640');
  await forgetSettings({ vm: b.id, image: '' });
  assert.equal((await readVm(b.id)).settings, null);
  // (A VM that's gone doesn't write over the image's.)
  await remember({ ...settingsOf(location), vm: 'gone', ram: '64' });
  await forgetSettings({ vm: 'gone', image: '' });
  assert.equal(JSON.parse(local.get('wasm-vm-settings')).images[''].ram, '640');

  // RAM: up to 3072 MiB with engine32, 15360 with engine64, which a URL with more RAM and no engine
  // of its own gets.
  const page = (query) => settingsOf(new URL(`http://page.test/console.html${query}`));
  assert.deepEqual([page('?ram=3072').mem, page('?ram=6144').mem, page('?ram=6144&mem=32').mem], ['', '64', '']);
  assert.equal(new URL(settingsUrl({ ...page(''), ram: '6144', mem: '64' }, new URL('http://page.test/console.html'))).search, '?ram=6144&mem=64');
  assert.deepEqual(['?ram=3072&mem=32', '?ram=3073', '?ram=15360'].map((q) => problem(page(q), true)), ['', '', '']);
  assert.match(problem(page('?ram=3073&mem=32'), true), /more than 3072 MiB of RAM needs engine64/);
  assert.match(problem({ ...page(''), ram: '4096' }, true), /needs engine64/);
  for (const q of ['?ram=15361', '?ram=15', '?ram=6g']) assert.match(problem(page(q), true), /RAM must be 16 to 15360 MiB/);
  // Without Memory64 (this browser: node here) engine64 can't run.
  assert.match(problem(page('?ram=6144'), false), /no Memory64.*at most 3072 MiB of RAM/);
  assert.match(problem(page('?mem=64'), false), /no Memory64/);
  assert.equal(problem(page('?ram=3072'), false), '');
  globalThis.window = { screen: { width: 1920, height: 1080 } }; // (not a phone)
  assert.deepEqual(ramItems('5000').filter(([v]) => Number(v) > 2048),
    [['3072', '3072 MiB'], ...['4096', '6144', '8192', '12288'].map((v) => [v, `${v} MiB (engine64)`]), ['5000', '5000 MiB']]);

  // #reset of one leaves the other. (The default VM's: only its image's snapshots, as before.)
  await snapshot(legacy, 'snap-of-another-image', { imageId: 'ff' });
  await resetPlace(imageId, pb);
  assert.deepEqual(under(`wasm-vm/vms/${b.id}/`), [`wasm-vm/vms/${b.id}/vm.json`]);
  await oldData(pa);
  await write(pb, 0, 2, 0x77);
  await resetPlace(imageId, pa);
  assert.deepEqual(under('wasm-vm/disks/'), []);
  assert.deepEqual((await listSnapshots()).map((x) => x.id), ['snap-of-another-image']);
  assert.equal(await read(pb, 0, 2), 0x77);
}

// Removing VMs frees their files, not while a page has one open, and goes on where it stopped.
{
  await oldPage();
  await snapshot(legacy, 'other-image', { imageId: 'ff', disks: [{ id: 'other', instance: 'x' }] });
  const a = await openDefault(of);
  const b = await createVm({ ...of, name: 'b' });
  const pb = placeOf(b, disks);
  await write(pb, 0, 1, 0x55);
  await snapshot(pb, 'snap-b');
  holdVm(b.id);
  await assert.rejects(removeVm(b.id), /open in a tab/);
  held.clear();
  // An older page's tab holds no lock, but the disks: nothing goes.
  const all = files();
  await on(placeOf(a, disks), async () => {
    const now = performance.now;
    performance.now = () => (performance.t = (performance.t ?? 0) + 5000); // (no waiting for it)
    await assert.rejects(removeVm(a.id), { code: 'EBUSY' });
    performance.now = now;
  });
  assert.deepEqual(Object.keys(files()), Object.keys(all));
  for (let k = 0; ; k++) {
    Object.assign(disk, { steps: 0, limit: k });
    const done = await removeVm(b.id).then(() => true, () => false);
    disk.limit = Infinity;
    await oldData(legacy);
    if (done) break;
    assert.ok((await listVms()).some((r) => r.id === b.id) || under(`wasm-vm/vms/${b.id}/`).length === 0);
    if (!(await readVm(b.id))) break;
  }
  assert.deepEqual(under(`wasm-vm/vms/${b.id}`), []);
  await removeVm(a.id);
  assert.deepEqual((await listSnapshots()).map((x) => x.id), ['other-image']);
  assert.deepEqual([under('wasm-vm/disks'), under('wasm-vm/vms')], [[], []]);
  assert.deepEqual(await listVms(), []);
  await assert.rejects(removeVm(a.id), /no VM/);
  await assert.rejects(readVm('../disks'), /isn't the id of a VM/);
  // Two images' default VMs with a disk in common: it stays with the other.
  const one = await openDefault({ image: { url: 'one/', id: 'aa' }, disks: [vda], name: 'one' });
  await openDefault(of);
  await write(legacy, 0, 1, 0x99);
  await removeVm(one.id);
  assert.equal(await read(legacy, 0, 1), 0x99);
}

// --- Clones. ---

// A clone has a copy of the disk writes, and from then on neither sees the other's.
{
  for (const owner of ['', 'https://evil.test']) {
    await oldPage();
    let a = await openDefault({ ...of, owner });
    const pa = placeOf(a, disks);
    if (owner) {
      await write(pa, 0, 1, 0x11);
      await write(pa, 1, 0, 0x22);
      await snapshot(pa, 'snap-old');
      await write(pa, 0, 1, 0x33);
    }
    // (A chunk of zeros over the image's, and what a page this one doesn't know put in the record.)
    await on(pa, (d) => d[0].zeroes(3 * CHUNK, CHUNK));
    a = await updateVm(a.id, (r) => ({ ...r, later: 'x', lastRun: 5 }));
    const before = files();
    const steps = [];
    const b = await cloneVm(a.id, { name: 'copy', settings: { ram: '512' }, say: (share) => steps.push(share) });
    assert.deepEqual(await readVm(b.id), b);
    assert.deepEqual([b.default, b.owner, b.name, b.image, b.settings, b.lastRun, b.later], [undefined, a.owner, 'copy', a.image, { ram: '512' }, null, 'x']);
    assert.match(b.mac, /^52:54:00(:[0-9a-f]{2}){3}$/);
    assert.equal(steps.at(-1), 1);
    assert.deepEqual(files(), { ...files(), ...before });
    const pb = placeOf(b, disks);
    assert.deepEqual(under(`wasm-vm/vms/${b.id}/`), [0, 1].flatMap((k) => [`${pb.disks[k]}/data`, `${pb.disks[k]}/index`]).concat(`wasm-vm/vms/${b.id}/vm.json`));
    // Only what's in use: the snapshot's old chunk isn't.
    assert.equal(files()[`${pb.disks[0]}/data`].length / 2, CHUNK);
    for (const [k, i, byte] of [[0, 1, 0x33], [0, 3, 0], [0, 0, 0xa0], [1, 0, 0x22]]) {
      assert.deepEqual([await read(pa, k, i), await read(pb, k, i)], [byte, byte]);
    }
    await write(pb, 0, 1, 0x44);
    await write(pb, 0, 2, 0x45);
    await write(pa, 1, 0, 0x46);
    assert.deepEqual([await read(pa, 0, 1), await read(pb, 0, 1), await read(pa, 0, 2), await read(pb, 1, 0)], [0x33, 0x44, 0xa2, 0x22]);
    assert.deepEqual(await listSnapshots(null, pb.snapshots), []);
    // A clone of the clone, with another address, which outlives it.
    const c = await cloneVm(b.id, { name: 'copy 2' });
    assert.notEqual(c.mac, b.mac);
    await removeVm(b.id);
    assert.equal(await read(placeOf(c, disks), 0, 1), 0x44);
    assert.equal(await inSnapshot(pa, 'snap-old', 1), 0x11);
  }
}

// From a snapshot (while the VM runs too), and with all of them.
{
  await oldPage();
  const a = await openDefault(of);
  const old = (await vmSnapshots(a))[0];
  let close;
  locks.request(`wasm-vm vm ${a.id}`, { mode: 'shared' }, () => new Promise((resolve) => (close = resolve)));
  await assert.rejects(cloneVm(a.id, { name: 'c' }), /open in a tab/);
  const c = await on(legacy, () => cloneVm(a.id, { name: 'c', from: old }));
  assert.deepEqual([await read(placeOf(c, disks), 0, 1), await read(placeOf(c, disks), 1, 0)], [0x11, 0x22]);
  close();
  // (An older page's tab holds only the files.)
  await on(legacy, () => assert.rejects(cloneVm(a.id, { name: 'c' }), /another tab still uses its disk/));
  await new Promise((resolve) => setTimeout(resolve));

  await write(legacy, 0, 2, 0x55);
  await snapshot(legacy, 'snap-new', { created: old.created + 1, auto: true, mac: '52:54:00:00:00:01' });
  await write(legacy, 0, 2, 0x66);
  // An import that wasn't resumed yet has its chunks beside it; the snapshots of other images stay.
  const pending = await SyncFiles.open('wasm-vm/snapshots/snap-in', ['machine', 'disk0', 'disk1', 'import0', 'import1', 'meta.json']);
  pending.write('import1', 0, new Uint8Array([1, 2, 3]));
  pending.write('meta.json', 0, new TextEncoder().encode(JSON.stringify({ ...old, id: 'snap-in', created: 1, disks: disks.map((d) => ({ id: d.id, pending: true, layout: 2 })) })));
  pending.close();
  await snapshot(legacy, 'snap-of-another-image', { imageId: 'ff', disks: [{ id: 'other', instance: 'x' }] });
  assert.deepEqual(cloneable(a, await vmSnapshots(a)).map((m) => m.id), ['snap-new', 'snap-old']);
  const d = await cloneVm(a.id, { name: 'd', snapshots: true });
  const pd = placeOf(d, disks);
  const metas = await vmSnapshots(d);
  assert.deepEqual(metas.map((m) => m.id), ['snap-new', 'snap-old', 'snap-in']);
  assert.equal(metas[0].mac, '52:54:00:00:00:01');
  assert.equal(leftOffAs(d, metas).id, 'snap-new');
  assert.equal(files()[`${pd.snapshots}/snap-in/import1`], '010203');
  assert.deepEqual([await read(pd, 0, 1), await read(pd, 0, 2)], [0x33, 0x66]);
  assert.deepEqual([await inSnapshot(pd, 'snap-old', 1), await inSnapshot(pd, 'snap-new', 1), await inSnapshot(pd, 'snap-new', 2)], [0x11, 0x33, 0x55]);
  // Its writes leave its snapshots' chunks alone, and so does compaction; back to one of them.
  await write(pd, 0, 1, 0x77);
  await on(pd, ([x]) => compactOverlay(x.id, x.overlay, pd.snapshots));
  assert.deepEqual([await read(pd, 0, 1), await inSnapshot(pd, 'snap-old', 1), await inSnapshot(pd, 'snap-new', 1)], [0x77, 0x11, 0x33]);
  await on(pd, (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return restoreDisks({ disks: all, place: pd, meta: metas[1] });
  });
  assert.equal(await read(pd, 0, 1), 0x11);
  assert.equal(await read(legacy, 0, 1), 0x33);
}

// --- Snapshots' names and notes, and snapshots of a VM that is off. ---

// A name and a note go into a snapshot's meta.json, which keeps the rest; an older page's has none.
{
  await oldPage();
  const [old] = await listSnapshots();
  assert.deepEqual([old.name, titleOf(old), noteOf(old), nextName([old])], [undefined, `Snapshot of ${new Date(old.created).toLocaleString()}`, '', 'Snapshot 1']);
  await updateMeta(legacy, 'snap-old', (m) => ({ ...m, later: 'x' }));
  await labelSnapshot('snap-old', { name: ' Snapshot  7\u202e', note: 'one\r\n  <b>two</b>\u0000 \n' });
  const [m] = await listSnapshots();
  assert.deepEqual(m, { ...old, later: 'x', name: 'Snapshot 7', note: 'one\n  <b>two</b>' });
  assert.equal(nextName([m, old]), 'Snapshot 8');
  await labelSnapshot('snap-old', { name: '', note: ' ' });
  assert.deepEqual(await listSnapshots(), [{ ...old, later: 'x' }]);
  await assert.rejects(labelSnapshot('snap-gone', { name: 'a', note: '' }), /deleted in another tab/);
  assert.deepEqual(under('wasm-vm/snapshots/snap-gone'), []);
  await assert.rejects(labelSnapshot('../disks', { name: 'a', note: '' }), /no snapshot/);
  // Without room it stays as it was.
  const before = files();
  disk.quota = true;
  await assert.rejects(labelSnapshot('snap-old', { name: 'a', note: '' }));
  disk.quota = false;
  assert.deepEqual(files(), before);
  await oldData(legacy);
}

// An automatic snapshot (autosnap.js) goes by itself, until it has a name or a note: then it's like any other. It
// isn't the state its VM stopped in, nor does it hide the snapshot that is.
{
  await oldPage();
  await updateMeta(legacy, 'snap-old', (m) => ({ ...m, periodic: true }));
  await labelSnapshot('snap-old', { name: '', note: '' });
  assert.equal((await listSnapshots())[0].periodic, true);
  await labelSnapshot('snap-old', { name: '', note: 'mine' });
  assert.equal('periodic' in (await listSnapshots())[0], false);
  await labelSnapshot('snap-old', { name: '', note: '' });
  await removeAutomatic('snap-old');
  assert.equal((await listSnapshots()).length, 1);
  await updateMeta(legacy, 'snap-old', (m) => ({ ...m, periodic: true }));
  // Named and about to go, at once: whichever is first.
  const [named, gone] = await Promise.allSettled([labelSnapshot('snap-old', { name: 'a', note: '' }), removeAutomatic('snap-old')]);
  assert.deepEqual([named.status, gone.status, (await listSnapshots())[0].name], ['fulfilled', 'fulfilled', 'a']);
  await updateMeta(legacy, 'snap-old', ({ name: _, ...m }) => ({ ...m, periodic: true }));
  const file = await exportBlob((await listSnapshots())[0], legacy);
  await removeAutomatic('snap-old');
  assert.deepEqual(await listSnapshots(), []);
  // From a file it's one the visitor wants.
  const vm = await openDefault(of);
  assert.equal('periodic' in (await importSnapshot(file, { imageId, disks, place: placeOf(vm, disks), name: 'f' })), false);

  await updateVm(vm.id, (r) => ({ ...r, lastRun: 5 }));
  const stopped = async (...list) => {
    const r = await readVm(vm.id);
    const metas = list.map((m) => ({ bytes: 1, disks: vm.disks.map((d) => ({ id: d.base.id ?? d.id })), ...m }));
    return [suspendedAs(r, metas)?.id, leftOffAs(r, metas)?.id, savedDisks(r, metas)];
  };
  const p = { id: 'p', created: 9, periodic: true };
  assert.deepEqual(await stopped(p), [undefined, undefined, false]);
  assert.deepEqual(await stopped(p, { id: 's', created: 8, suspended: true }), ['s', undefined, false]);
}

// The disks of a VM that is off: later writes and compaction leave what the snapshot has alone, a restore
// brings it back, and it's no state the VM could go on from.
{
  await oldPage();
  let a = await openDefault(of);
  const place = placeOf(a, disks);
  const save = (id, extra = {}) => saveDisks({ disks: vmDisks(a, disks), place, meta: { id, created: Date.now(), imageId, name: 'off', ...extra } });
  const m = await save('snap-off');
  assert.deepEqual([m.disksOnly, m.name, m.disks.map((d) => d.id)], [true, 'off', disks.map((d) => d.id)]);
  assert.deepEqual(under('wasm-vm/snapshots/snap-off/').sort(), ['disk0', 'disk1', 'meta.json'].map((f) => `wasm-vm/snapshots/snap-off/${f}`));
  assert.equal(readsMachine({ hash: 'e', state: { format: 1, layout: 'l' } }, m), false);
  await write(place, 0, 1, 0x44);
  await write(place, 0, 2, 0x45);
  await write(place, 1, 0, 0x46);
  assert.deepEqual([await inSnapshot(place, 'snap-off', 1), await inSnapshot(place, 'snap-old', 1), await read(place, 0, 1)], [0x33, 0x11, 0x44]);
  await on(place, ([x]) => compactOverlay(x.id, x.overlay, place.snapshots));
  assert.deepEqual([await inSnapshot(place, 'snap-off', 1), await inSnapshot(place, 'snap-old', 1), await read(place, 0, 1)], [0x33, 0x11, 0x44]);
  const back = (meta) => on(place, (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return restoreDisks({ disks: all, place, meta });
  });
  await back(m);
  assert.deepEqual([await read(place, 0, 1), await read(place, 0, 2), await read(place, 1, 0)], [0x33, 0xa2, 0x22]);

  // Newer than the state the VM was suspended in, it doesn't hide it.
  await snapshot(place, 'snap-suspended', { suspended: true, created: Date.now() });
  await save('snap-later', { created: Date.now() + 1 });
  assert.equal(suspendedAs(a, await vmSnapshots(a)).id, 'snap-suspended');

  // Its export has no machine; imported, it's one of the disks only, whose name and picture are checked.
  const file = await exportBlob({ ...m, name: 'a\u202eb', picture: 'data:image/svg+xml;base64,PHN2Zy8+', text: 7 }, place);
  const b = await createVm({ ...of, name: 'b' });
  const pb = placeOf(b, disks);
  const got = await importSnapshot(file, { imageId, disks, place: pb, name: 'file.snapshot' });
  assert.deepEqual([got.disksOnly, got.name, got.picture, got.text, got.bytes], [true, 'ab', undefined, undefined, 0]);
  assert.ok(!under(pb.snapshots).some((f) => f.endsWith('/machine')));
  await on(pb, (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return restoreDisks({ disks: all, place: pb, meta: got });
  });
  assert.deepEqual([await read(pb, 0, 1), await read(pb, 0, 2), await read(pb, 1, 0)], [0x33, 0xa2, 0x22]);

  // A clone from it, and one with it.
  const c = await cloneVm(a.id, { name: 'c', from: m });
  assert.equal(await read(placeOf(c, disks), 0, 1), 0x33);
  const d = await cloneVm(a.id, { name: 'd', snapshots: true });
  assert.equal(await inSnapshot(placeOf(d, disks), 'snap-off', 1), 0x33);

  // While the machine runs, or once the disk is another one: refused, and nothing is left.
  const before = files();
  await on(place, () => assert.rejects(save('snap-no'), /runs in another tab/));
  await assert.rejects(saveDisks({ disks: [{ ...vda, size: vda.size - CHUNK }, vdb], place, meta: { id: 'snap-no' } }), /of another disk/);
  assert.deepEqual(files(), before);

  // Interrupted at every step: there is a whole snapshot or none, and the disk is as it was.
  for (let k = 0; ; k++) {
    Object.assign(disk, { steps: 0, limit: k });
    const done = await save('snap-cut').catch(() => null);
    disk.limit = Infinity;
    const listed = (await listSnapshots()).some((x) => x.id === 'snap-cut');
    assert.equal(listed, done !== null);
    assert.deepEqual([await read(place, 0, 1), await read(place, 1, 0), await inSnapshot(place, 'snap-old', 1)], [0x33, 0x22, 0x11]);
    if (done) break;
  }
  await write(place, 0, 1, 0x47);
  assert.equal(await inSnapshot(place, 'snap-cut', 1), 0x33);
}

// --- Which snapshot comes from which. ---

// A tree in short: each line from its newest back, a snapshot's branches in brackets after it.
const lineOf = (lines) => lines.map((e) => `${e.m.id}${e.branches.length ? `(${lineOf(e.branches)})` : ''}`).join(' ');
const treeText = (list, at) => lineOf(treeOf(list, at).lines);
{
  const s = (id, created, ...parents) => ({ id, created, parents });
  // a - b - d - e, with c after b too; z is from before they had parents.
  const list = [s('a', 1), s('b', 2, 'a'), s('c', 3, 'b', 'a'), s('d', 4, 'b', 'a'), s('e', 5, 'd', 'b', 'a'), { id: 'z', created: 9 }];
  assert.equal(treeText(list), 'z e d b(c) a');
  assert.equal(treeText(list, ['c', 'b', 'a']), 'c b(e d) a z');
  assert.equal(treeText(list, ['b', 'a']), 'b(e d c) a z');
  assert.deepEqual([treeOf(list, ['gone', 'd']).current.id, treeOf(list, ['gone']).current, treeOf([], ['a']).lines], ['d', null, []]);
  // Automatic ones that nothing comes from are beside the line, after the others, however new; not those something
  // comes from, nor the one the machine is at.
  const p = (...of) => ({ ...s(...of), periodic: true });
  const auto = [s('a', 1), p('p', 8, 'a'), p('q', 9, 'a'), s('b', 2, 'a'), s('c', 3, 'a')];
  assert.equal(treeText(auto), 'c a(b q p)');
  assert.equal(treeText(auto, ['a']), 'a(c b q p)');
  assert.equal(treeText(auto, ['p', 'a']), 'p a(c b q)');
  assert.equal(treeText([...auto, s('d', 10, 'q', 'a')], ['b', 'a']), 'b a(d q c p)');
  assert.equal(treeText([p('p', 1), p('q', 2)]), 'q p');
  // Without the one in the middle, those after it come from the one before it.
  assert.equal(treeText(list.filter((m) => m.id !== 'b'), ['b', 'a']), 'a(e d c) z');
  assert.deepEqual([pathFrom(list[4]), known(['x', 'b', 'a'], list)], [['e', 'd', 'b', 'a'], ['b', 'a']]);

  // Whatever a file says: every one is there once, and the branches aren't nested without end.
  const wild = [s('a', 1, 'b'), s('b', 2, 'c'), s('c', 3, 'a'), s('d', 4, 'a'), s('x', 1, 'x', '../y', 7, null), { id: 'y', created: 'now', parents: 'a' }, { id: 'w', created: NaN, parents: { length: 1e9 } }];
  for (const at of [[], ['a'], ['d', 'x']]) assert.equal(treeText(wild, at).match(/\w/g).sort().join(''), 'abcdwxy');
  assert.deepEqual([pathOf(wild[4]), pathOf(wild[5]), pathOf({ parents: Array(1e5).fill('a') }).length], [['x'], [], 100]);
  const N = 20_000;
  const chain = Array.from({ length: N }, (_, i) => s(`n${i}`, i, `n${i - 1}`));
  assert.equal(treeOf(chain, ['n7']).lines.length, 8);
  const loop = chain.map((m, i) => s(m.id, i, `n${(i + 1) % N}`));
  assert.equal(treeOf(loop).lines.length, N);
  // Each a branch of the one before it.
  const deep = Array.from({ length: N }, (_, i) => [s(`a${i}`, N - i, `a${i - 1}`), s(`b${i}`, 2 * N + i, `a${i}`)]).flat();
  let count = 0;
  const depth = (lines) => lines.reduce((most, e) => (count++, Math.max(most, 1 + depth(e.branches))), 0);
  assert.ok(depth(treeOf(deep, ['a0']).lines) <= 4);
  assert.equal(count, 2 * N);
  const comb = Array.from({ length: 50 }, (_, i) => [s(`a${i}`, 100 - i, ...(i ? [`b${i - 1}`] : [])), s(`b${i}`, 0, `a${i}`), s(`c${i}`, 1000, `a${i}`)]).flat();
  count = 0;
  assert.ok(depth(treeOf(comb).lines) <= 4);
  assert.equal(count, 150);
}

// Two branches on one disk, as the page makes them: they share the chunks from before they parted, and one
// deleted, interrupted at any step, takes only its own along. Then an import of it, and clones.
{
  await oldPage();
  const { id } = await openDefault(of);
  const place = placeOf(await readVm(id), disks);
  const list = () => listSnapshots(imageId, place.snapshots);
  let time = Date.now() + 1000;
  const take = async (name) => {
    const vm = await readVm(id);
    const m = await saveDisks({ disks: vmDisks(vm, disks), place, meta: { id: name, created: time++, imageId, parents: known(vm.at, await list()) } });
    await cameFrom(id, m);
    return m;
  };
  const back = async (m) => {
    await on(place, (all) => {
      for (const x of all) x.overlay.store.persistent = true;
      return restoreDisks({ disks: all, place, meta: m });
    });
    await cameFrom(id, m);
  };
  const tree = async () => treeText(await list(), pathOfVm(await readVm(id), await list()));
  assert.equal(await tree(), 'snap-old');
  await write(place, 0, 0, 0x50);
  await take('first');
  await write(place, 0, 1, 0x51);
  const one = await take('one');
  assert.equal(savedDisks(await readVm(id), await list()), true);
  await updateVm(id, (vm) => ({ ...vm, lastRun: time++ }));
  assert.equal(savedDisks(await readVm(id), await list()), false);
  await write(place, 0, 2, 0x52);
  await write(place, 0, 3, 0x53);
  const left = await take('left');
  await back(one);
  assert.equal(await read(place, 0, 2), 0xa2);
  await write(place, 0, 2, 0x62);
  await take('right');
  assert.equal(await tree(), 'right one(left) first snap-old');
  // (0, 2) and (0, 3) go back and forth.
  await back(left);
  assert.equal(await tree(), 'left one(right) first snap-old');
  assert.deepEqual([await read(place, 0, 1), await read(place, 0, 2), await read(place, 0, 3)], [0x51, 0x52, 0x53]);
  await back((await list()).find((m) => m.id === 'right'));
  assert.deepEqual([await read(place, 0, 1), await read(place, 0, 2), await read(place, 0, 3)], [0x51, 0x62, 0xa3]);
  await updateMeta(place, 'left', (m) => ({ ...m, parents: ['../one', ...m.parents, 5] }));
  const file = await exportBlob((await list()).find((m) => m.id === 'left'), place);

  const data = async () => (await SyncFiles.open(place.disks[0], ['data'])).close() ?? files()[`${place.disks[0]}/data`].length / 2 / CHUNK;
  // The slots something refers to.
  const used = async () => {
    const tables = [await on(place, ([x]) => x.overlay.slots.slice())];
    for (const m of await list()) tables.push(new Uint32Array(Uint8Array.from(Buffer.from(files()[`${place.snapshots}/${m.id}/disk0`], 'hex')).buffer));
    return new Set(tables.flatMap((slots) => [...slots]).filter((s) => s > 0)).size;
  };
  const compact = () => on(place, ([x]) => compactOverlay(x.id, x.overlay, place.snapshots));
  await compact();
  // Chunk 0 once for the three that have it, chunk 1 as snap-old, first and one do, and each branch's own.
  assert.equal(await data(), 7);
  const kept = root;
  const copyOf = (dir) => {
    const to = new FakeDir(dir.name);
    for (const [name, h] of dir.children) to.children.set(name, h.kind === 'directory' ? copyOf(h) : Object.assign(new FakeFile(name), { data: h.data.slice() }));
    return to;
  };
  let cut = 0;
  for (let k = 0; ; k++) {
    root = copyOf(kept);
    Object.assign(disk, { steps: 0, limit: k, sync: true });
    const done = await removeSnapshot('left', place.snapshots).then(compact).then(() => true, () => false);
    // (The page is gone, its files with it, and another one goes on.)
    const closed = (dir) => dir.children.forEach((h) => (h.kind === 'directory' ? closed(h) : Object.assign(h, { open: false, writers: 0 })));
    closed(root);
    Object.assign(disk, { limit: Infinity, sync: false });
    const ids = (await list()).map((m) => m.id);
    assert.deepEqual(ids, k === 0 ? ['right', 'left', 'one', 'first', 'snap-old'] : ['right', 'one', 'first', 'snap-old'], `step ${k}`);
    const whole = async () => {
      assert.deepEqual([await read(place, 0, 0), await read(place, 0, 1), await read(place, 0, 2), await read(place, 0, 3)], [0x50, 0x51, 0x62, 0xa3], `step ${k}`);
      for (const [name, ...chunks] of [['snap-old', [1, 0x11]], ['first', [0, 0x50], [1, 0x33]], ['one', [0, 0x50], [1, 0x51]], ['right', [0, 0x50], [1, 0x51], [2, 0x62]]]) {
        for (const [i, byte] of chunks) assert.equal(await inSnapshot(place, name, i), byte, `step ${k}, ${name}`);
      }
      if (k === 0) assert.equal(await inSnapshot(place, 'left', 2), 0x52);
    };
    await whole();
    await compact();
    await whole();
    // (Cut between the snapshots' tables and the live one, a chunk both have is there twice. More is never left.)
    assert.equal(await data(), await used(), `step ${k}`);
    assert.ok((await data()) <= (k === 0 ? 7 : 6), `step ${k}`);
    if (done) {
      assert.equal(await data(), 5);
      break;
    }
    cut++;
  }
  assert.ok(cut >= 5, `${cut} steps interrupted`);
  assert.equal(await tree(), 'right one first snap-old');

  // Imported again, it's where it was; into a VM without the others, it's on its own.
  const again = await importSnapshot(file, { imageId, disks, place, name: 'f' });
  assert.deepEqual(again.parents, ['one', 'first']);
  assert.equal(await tree(), 'right one(left) first snap-old');
  // The one in the middle deleted: both come from the one before.
  await removeSnapshot('one', place.snapshots);
  assert.equal(await tree(), 'right first(left) snap-old');
  // A clone has the tree of the ones it gets, or comes from the one it was made of.
  const c = await cloneVm(id, { name: 'c', snapshots: true });
  assert.equal(treeText(await vmSnapshots(c), pathOfVm(c, await vmSnapshots(c))), 'right first(left) snap-old');
  const d = await cloneVm(id, { name: 'd', from: (await list()).find((m) => m.id === 'right') });
  assert.deepEqual([d.at, await vmSnapshots(d)], [['right', 'one', 'first'], []]);
  // What an import brought stays in the record, and in a clone's, until the machine goes back to one of its own.
  const sources = [d.source];
  await cameFrom(d.id, again);
  sources.push((await readVm(d.id)).source, (await cloneVm(d.id, { name: 'e' })).source);
  await cameFrom(d.id, (await list()).find((m) => m.id === 'right'));
  await updateMeta(place, 'right', (m) => ({ ...m, source: 'file' }));
  sources.push((await readVm(d.id)).source, (await cloneVm(id, { name: 'f', from: (await list()).find((m) => m.id === 'right') })).source);
  assert.deepEqual(sources, ['', 'file', 'file', '', 'file']);
  // A suspended VM's state is the snapshot of it, until it ran on.
  await snapshot(place, 'state', { created: time++, suspended: true, parents: ['right', 'first'] });
  assert.equal(await tree(), 'state right first(left) snap-old');
  await updateVm(id, (vm) => ({ ...vm, lastRun: time++ }));
  await removeSnapshot('state', place.snapshots);
  assert.equal(await tree(), 'right first(left) snap-old');
}

// A VM that never ran, with a disk bigger than the image's: its first start finds the snapshot's overlay.
{
  await oldPage();
  const a = await createVm({ ...of, name: 'big', size: 8 * CHUNK });
  const place = placeOf(a, disks);
  const specs = vmDisks(a, disks);
  const m = await saveDisks({ disks: specs, place, meta: { id: 'snap-new', created: 1, imageId } });
  assert.equal(await hasWrites(place.disks), false);
  await on(place, (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return all[0].write(6 * CHUNK, [new Uint8Array(CHUNK).fill(0x12)]);
  }, specs);
  await on(place, (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return restoreDisks({ disks: all, place, meta: m });
  }, specs);
  const out = new Uint8Array(CHUNK).fill(1);
  await on(place, (all) => all[0].read(6 * CHUNK, [out]), specs);
  assert.ok(out.every((x) => x === 0));
}

// Interrupted at every step, or stopped, or without room: nothing is listed, the original is as it was, and
// what's left goes at the next visit.
{
  let interrupted = 0;
  for (let k = 0; ; k++) {
    await oldPage();
    const a = await openDefault(of);
    const before = files();
    Object.assign(disk, { steps: 0, limit: k });
    const b = await cloneVm(a.id, { name: 'copy', snapshots: true }).catch(() => null);
    disk.limit = Infinity;
    const listed = (await listVms()).filter((r) => r.id !== a.id);
    // (All of it is there once the record is.)
    if (listed.length > 0) assert.equal(await inSnapshot(placeOf(listed[0], disks), 'snap-old', 1), 0x11);
    await removeHalfCopies();
    assert.deepEqual((await listVms()).length, listed.length + 1);
    if (listed.length === 0) assert.deepEqual(files(), before);
    else assert.ok(!Object.keys(files()).some((f) => f.endsWith('/copying')));
    await oldData(legacy);
    if (b) break;
    interrupted++;
  }
  assert.ok(interrupted > 20, `${interrupted} steps interrupted`);

  await oldPage();
  const a = await openDefault(of);
  const before = files();
  const stop = new AbortController();
  await assert.rejects(cloneVm(a.id, { name: 'c', signal: stop.signal, say: () => stop.abort() }), { name: 'AbortError' });
  assert.deepEqual(files(), before);
  room = { quota: 1e9, usage: 1e9 - 4096 };
  await assert.rejects(cloneVm(a.id, { name: 'c' }), /needs 1 MB, and the browser has 1 MB left/);
  room = { quota: 1e9, usage: 0 };
  disk.quota = true;
  await assert.rejects(cloneVm(a.id, { name: 'c' }), /storage is full/);
  disk.quota = false;
  assert.deepEqual(files(), before);
  await assert.rejects(cloneVm(crypto.randomUUID(), { name: 'c' }), /deleted/);
  // One being made in another tab isn't taken for one that was cut off.
  const other = crypto.randomUUID();
  await SyncFiles.open(`wasm-vm/vms/${other}`, ['copying']).then((f) => f.close());
  await locks.request(`wasm-vm vm ${other}`, {}, removeHalfCopies);
  assert.equal(under(`wasm-vm/vms/${other}`).length, 1);
  await removeHalfCopies();
  assert.equal(under(`wasm-vm/vms/${other}`).length, 0);
}

// --- A disk bigger than the image's. ---
{
  await oldPage();
  await openDefault(of);
  const small = await createVm({ ...of, name: 'small' });
  const vm = await createVm({ ...of, name: 'big', size: 6 * CHUNK });
  assert.deepEqual([otherDisks(small, disks), otherDisks(vm, disks), vm.disks[0].size, vm.disks[1].size], [false, true, 6 * CHUNK, vdb.size]);
  assert.notEqual(small.mac, vm.mac);
  const place = placeOf(vm, disks);
  const big = vmDisks(vm, disks);
  // (Each with a serial number, the first one's as before there were several.)
  const [sda, sdb] = [{ ...vda, serial: 'wasm-vm' }, { ...vdb, serial: 'wasm-vm-2' }];
  assert.deepEqual([big[0].chunks, big[1]], [[...vda.chunks, null, null], sdb]);
  assert.deepEqual(vmDisks(small, disks), [sda, sdb]);
  // Zeros after the image's, written like the rest.
  const at = (i) => on(place, async (d) => {
    const out = new Uint8Array(CHUNK).fill(1);
    await d[0].read(i * CHUNK, [out]);
    return out[0];
  }, big);
  assert.deepEqual([await at(0), await at(4), await at(5)], [0xa0, 0, 0]);
  await on(place, (d) => d[0].write(5 * CHUNK, [new Uint8Array(CHUNK).fill(0x99)]), big);
  assert.deepEqual([await at(5), await at(4)], [0x99, 0]);
  // Its snapshots are of its size, and so are its clones.
  const c = await cloneVm(vm.id, { name: 'c' });
  assert.equal(c.disks[0].size, 6 * CHUNK);
  assert.notEqual(big[0].id, vda.id);
  await assert.rejects(createVm({ ...of, name: 'x', size: CHUNK }), /can't have/);
  await assert.rejects(createVm({ ...of, name: 'x', size: 6 * CHUNK + 512 }), /can't have/);
}

// --- Blank disks, and enlarging and removing disks (web/vmdisks.js). ---

const BLANK = 128 << 10; // a blank disk's chunks
const byteAt = (vm, k, pos) => on(placeOf(vm, disks), async (d) => {
  const out = new Uint8Array(1);
  await d[k].read(pos, [out]);
  return out[0];
}, vmDisks(vm, disks));
const setByte = (vm, k, pos, byte) => on(placeOf(vm, disks), (d) => d[k].write(pos, [Uint8Array.of(byte)]), vmDisks(vm, disks));

// Added, written to, enlarged, removed; what the snapshots have to do with it.
{
  await oldPage();
  let a = await openDefault(of);
  a = await addDisk(a.id, 2 * BLANK);
  a = await addDisk(a.id, 2 * BLANK);
  assert.deepEqual(await readVm(a.id), a);
  assert.ok(otherDisks(a, disks));
  const [, , c, d] = vmDisks(a, disks);
  assert.deepEqual([c.size, c.chunks, c.chunk_size], [2 * BLANK, [null, null], BLANK]);
  // Two alike are two disks, each with a serial number of its own.
  assert.equal(new Set(vmDisks(a, disks).flatMap((x) => [x.id, x.serial])).size, 8);
  for (const x of [c, d]) assert.match(x.serial, /^wasm-vm-[0-9a-f]{8}$/);
  await assert.rejects(addDisk(a.id, BLANK), /at most 4 disks/);
  for (const size of [0, BLANK + 512, 2 ** 40, NaN]) await assert.rejects(enlargeDisk(a.id, 2, size), /can't have/);
  assert.deepEqual([await byteAt(a, 0, CHUNK), await byteAt(a, 1, 0), await byteAt(a, 2, BLANK)], [0x33, 0x22, 0]);
  await setByte(a, 2, BLANK, 0x71);
  await setByte(a, 3, 0, 0x72);
  // The snapshot from before stays the VM's (it resumes once the disks are gone), and isn't cloned.
  assert.deepEqual((await vmSnapshots(a)).map((m) => m.id), ['snap-old']);
  assert.deepEqual(cloneable(a, await vmSnapshots(a)), []);
  assert.deepEqual([(await snapshotsWith(a, 0)).length, (await snapshotsWith(a, 2)).length], [1, 0]);
  await on(placeOf(a, disks), async (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    const [old] = await vmSnapshots(a);
    await assert.rejects(restoreDisks({ disks: all, place: placeOf(a, disks), meta: old }), /taken with 2 disks, the machine has 4 disks now/);
  }, vmDisks(a, disks));
  // Its clone has them, with what's on them.
  const b = await cloneVm(a.id, { name: 'b', snapshots: true });
  assert.deepEqual([await byteAt(b, 2, BLANK), await byteAt(b, 3, 0), await byteAt(b, 0, CHUNK)], [0x71, 0x72, 0x33]);
  assert.deepEqual(await vmSnapshots(b), []);
  // Enlarged: zeros after what was there, also in a clone made before it ran again.
  a = await enlargeDisk(a.id, 2, 4 * BLANK);
  const e = await cloneVm(a.id, { name: 'e' });
  assert.deepEqual([await byteAt(e, 2, BLANK), await byteAt(e, 2, 3 * BLANK)], [0x71, 0]);
  assert.deepEqual([await byteAt(a, 2, BLANK), await byteAt(a, 2, 3 * BLANK), vmDisks(a, disks)[2].serial], [0x71, 0, c.serial]);
  await assert.rejects(enlargeDisk(a.id, 2, 4 * BLANK), /only get bigger/);
  // Removed: its files go, the other one keeps its data and its serial number.
  const gone = a.disks[2].store;
  assert.ok(under(`wasm-vm/${gone}/`).length > 0);
  await assert.rejects(removeDisk(a.id, 1), /only a disk that was added/);
  a = await removeDisk(a.id, 2);
  assert.equal(under(`wasm-vm/${gone}/`).length, 0);
  assert.deepEqual([a.disks.length, await byteAt(a, 2, 0), vmDisks(a, disks)[2].serial], [3, 0x72, d.serial]);
  a = await removeDisk(a.id, 2);
  await oldData(placeOf(a, disks));
  assert.ok(!otherDisks(a, disks));
  assert.equal(cloneable(a, await vmSnapshots(a)).length, 1);
  // A new VM with blank ones, and nothing of them left once it's deleted.
  const f = await createVm({ ...of, name: 'f', size: 6 * CHUNK, blank: [BLANK, BLANK] });
  assert.deepEqual(f.disks.map((x) => x.size), [6 * CHUNK, vdb.size, BLANK, BLANK]);
  await setByte(f, 3, 0, 1);
  await removeVm(f.id);
  assert.equal(under(`wasm-vm/vms/${f.id}/`).length, 0);
  await assert.rejects(createVm({ ...of, name: 'g', blank: [BLANK, BLANK, BLANK] }), /at most 4 disks/);
}

// A snapshot of a VM that is off: a blank disk has no overlay before the machine starts, and that of a disk
// just enlarged is still of the size it had: the snapshot has both as they're to be.
{
  await oldPage();
  let a = await openDefault(of);
  a = await addDisk(a.id, 2 * BLANK);
  const save = (id) => saveDisks({ disks: vmDisks(a, disks), place: placeOf(a, disks), meta: { id, created: Date.now(), imageId } });
  const back = (m) => on(placeOf(a, disks), (all) => {
    for (const x of all) x.overlay.store.persistent = true;
    return restoreDisks({ disks: all, place: placeOf(a, disks), meta: m });
  }, vmDisks(a, disks));
  const index = (k) => Object.keys(files()).includes(`${placeOf(a, disks).disks[k]}/index`);
  assert.equal(index(2), false);
  let m = await save('snap-blank');
  assert.deepEqual([m.disks.map((d) => d.id), index(2)], [vmDisks(a, disks).map((d) => d.id), true]);
  assert.ok(fitsDisks(a, m) && cloneable(a, await vmSnapshots(a)).some((x) => x.id === 'snap-blank'));
  await setByte(a, 2, BLANK, 0x81);
  await setByte(a, 0, CHUNK, 0x82);
  await back(m);
  assert.deepEqual([await byteAt(a, 2, BLANK), await byteAt(a, 0, CHUNK), await byteAt(a, 1, 0)], [0, 0x33, 0x22]);
  // Both enlarged, the image's too (its overlay moves), with something on them.
  await setByte(a, 2, BLANK, 0x83);
  a = await enlargeDisk(a.id, 2, 4 * BLANK);
  a = await enlargeDisk(a.id, 0, 8 * CHUNK);
  assert.deepEqual([a.disks[0].base, a.disks[2].base.size], [{ image: 0, id: vda.id, size: vda.size }, undefined]);
  assert.deepEqual((await vmSnapshots(a)).map((x) => x.id), []);
  const before = files();
  await assert.rejects(saveDisks({ disks: vmDisks({ ...a, disks: a.disks.with(2, { ...a.disks[2], size: BLANK }) }, disks), place: placeOf(a, disks), meta: { id: 'snap-no' } }), /of another disk/);
  assert.deepEqual(files(), before);
  // (Interrupted at every step: a whole snapshot or none, and the disks as they were.)
  for (let k = 0; ; k++) {
    Object.assign(disk, { steps: 0, limit: k });
    m = await save('snap-big').catch(() => null);
    disk.limit = Infinity;
    assert.equal((await vmSnapshots(a)).length, m ? 1 : 0);
    if (m) break;
  }
  assert.deepEqual([await byteAt(a, 0, CHUNK), await byteAt(a, 0, 7 * CHUNK), await byteAt(a, 2, BLANK), await byteAt(a, 2, 3 * BLANK)], [0x33, 0, 0x83, 0]);
  await setByte(a, 0, 7 * CHUNK, 0x84);
  await setByte(a, 2, 3 * BLANK, 0x85);
  await setByte(a, 2, BLANK, 0x86);
  await on(placeOf(a, disks), async (all) => {
    for (const x of all) await compactOverlay(x.id, x.overlay, placeOf(a, disks).snapshots);
  }, vmDisks(a, disks));
  await back(m);
  assert.deepEqual([await byteAt(a, 0, CHUNK), await byteAt(a, 0, 7 * CHUNK), await byteAt(a, 2, BLANK), await byteAt(a, 2, 3 * BLANK)], [0x33, 0, 0x83, 0]);
}

// Not while it's open or suspended, or deleted.
{
  await oldPage();
  const a = await openDefault(of);
  const same = () => Object.entries(files()).filter(([f]) => !f.endsWith('/index')); // (opening an overlay writes its header)
  const before = same();
  let close;
  locks.request(`wasm-vm vm ${a.id}`, { mode: 'shared' }, () => new Promise((resolve) => (close = resolve)));
  for (const f of [() => addDisk(a.id, BLANK), () => enlargeDisk(a.id, 0, 8 * CHUNK)]) await assert.rejects(f(), /open in a tab/);
  close();
  await new Promise((resolve) => setTimeout(resolve));
  // (An older page's tab holds only the files.)
  await on(legacy, () => assert.rejects(enlargeDisk(a.id, 0, 8 * CHUNK), /another tab still uses its disk/));
  assert.deepEqual(same(), before);
  await snapshot(legacy, 'snap-auto', { suspended: true, created: Date.now() + 1 });
  await assert.rejects(addDisk(a.id, BLANK), /suspended/);
  await removeSnapshot('snap-auto');
  // One whose tab closed while it was hidden isn't suspended, but doesn't go on from there with another disk.
  await snapshot(legacy, 'snap-auto', { auto: true, created: Date.now() + 1 });
  assert.equal(leftOffAs(a, await vmSnapshots(a)).id, 'snap-auto');
  const more = await addDisk(a.id, BLANK);
  assert.equal(leftOffAs(more, await vmSnapshots(more)), null);
  const less = await removeDisk(a.id, 2);
  assert.equal(leftOffAs(less, await vmSnapshots(less)).id, 'snap-auto');
  await removeSnapshot('snap-auto');
  await assert.rejects(addDisk(crypto.randomUUID(), BLANK), /deleted/);
  assert.deepEqual(same().map(([f]) => f), before.map(([f]) => f));
}

// A VM of a disk file (web/diskfile.js) has the same: the file is never written to, nor is its record's size of it.
{
  const file = [{ id: 'file-1', size: 4 * BLANK, chunk_size: BLANK, chunks: ['', '', '', ''], of: { name: 'a.img', size: 4 * BLANK } }];
  let vm = await createVm({ image: null, disks: file, name: 'file', blank: [BLANK] });
  vm = await enlargeDisk(vm.id, 0, 6 * BLANK);
  assert.deepEqual([vm.format, vm.disks[0].base.size, vm.disks[0].size, vm.disks.length], [2, 4 * BLANK, 6 * BLANK, 2]);
  assert.deepEqual(vmDisks(vm, file).map((d) => [d.id, d.chunks.length, d.serial.slice(0, 8), d.of?.name]), [[`file-1+${6 * BLANK}`, 6, 'wasm-vm', 'a.img'], [`${vm.disks[1].base.id}+${BLANK}`, 1, 'wasm-vm-', undefined]]);
  assert.equal(placeOf(vm, file).disks.length, 2);
  await assert.rejects(removeDisk(vm.id, 0), /only a disk that was added/);
  assert.equal((await removeDisk(vm.id, 1)).disks.length, 1);
}

// The default VM's image disk enlarged, interrupted at every step: before the record changed it's as it was,
// after that the move goes on at the next visit. Where files can be moved, where not (they're copied),
// and where another image's default VM has the disk too (it keeps it). An older page's place never holds
// an overlay of another size.
for (const mode of ['move', 'copy', 'shared']) {
  if (mode !== 'copy') {
    FakeFile.prototype.move = async function (to, name) {
      if (this.open || this.writers > 0) throw fail('NoModificationAllowedError');
      step();
      const from = [...root.children.get('wasm-vm').children.get('disks').children.values()].find((d) => d.children.get(this.name) === this);
      from.children.delete(this.name);
      this.name = name;
      to.children.set(name, this);
    };
  }
  let interrupted = 0;
  let moving = 0;
  for (let k = 0; ; k++) {
    await oldPage();
    const a = await openDefault(of);
    const other = mode === 'shared' ? await openDefault({ image: { url: 'one/', id: 'aa' }, disks: [vda], name: 'one' }) : null;
    Object.assign(disk, { steps: 0, limit: k });
    const done = await enlargeDisk(a.id, 0, 6 * CHUNK).catch(() => null);
    disk.limit = Infinity;
    const half = await readVm(a.id);
    if (half.disks[0].size === vda.size) {
      assert.deepEqual(placeOf(half, disks), legacy);
      assert.equal(await read(legacy, 0, 1), 0x33);
    } else if (half.disks[0].from) {
      moving++;
      assert.throws(() => placeOf(half, disks), /reload the page/);
      await assert.rejects(cloneVm(a.id, { name: 'c' }), /being enlarged/);
    }
    if (k % 2) await finishMoves();
    const vm = await finishMove(a.id);
    assert.deepEqual(await readVm(a.id), vm);
    if (half.disks[0].size > vda.size) {
      assert.deepEqual(vm.disks[0], { ...a.disks[0], store: `vms/${a.id}/disks/0`, size: 6 * CHUNK, base: { ...a.disks[0].base, size: vda.size } });
      assert.equal(under(`${legacy.disks[0]}/`).length, other ? 2 : 0);
      assert.deepEqual([await byteAt(vm, 0, CHUNK), await byteAt(vm, 0, 0), await byteAt(vm, 0, 5 * CHUNK), await byteAt(vm, 1, 0)], [0x33, 0xa0, 0, 0x22]);
      // (Its snapshot was of the disk before.)
      assert.deepEqual(await vmSnapshots(vm), []);
      if (other) assert.equal(await on({ disks: [legacy.disks[0]] }, async ([d]) => {
        const out = new Uint8Array(1);
        await d.read(CHUNK, [out]);
        return out[0];
      }, [vda]), 0x33);
      // It's still the image's default VM.
      assert.equal((await openDefault(of)).disks[0].size, 6 * CHUNK);
    }
    if (done) {
      // Snapshots of the bigger disk are its own; compaction and going back to one work as ever.
      const big = vmDisks(vm, disks);
      const at = placeOf(vm, disks);
      assert.ok((await placesOf([vm])).overlays.includes(`wasm-vm/vms/${vm.id}/disks`));
      await setByte(vm, 0, 5 * CHUNK, 0x51);
      const meta = await snapshotOf(at, 'snap-big', big);
      await setByte(vm, 0, 5 * CHUNK, 0x52);
      await on(at, async (d) => {
        for (const x of d) x.overlay.store.persistent = true;
        await compactOverlay(d[0].id, d[0].overlay, at.snapshots);
        await restoreDisks({ disks: d, place: at, meta });
      }, big);
      assert.equal(await byteAt(vm, 0, 5 * CHUNK), 0x51);
      assert.deepEqual((await vmSnapshots(vm)).map((m) => m.id), ['snap-big']);
      const clone = await cloneVm(vm.id, { name: 'c', snapshots: true });
      assert.deepEqual([(await vmSnapshots(clone)).length, await byteAt(clone, 0, 5 * CHUNK)], [1, 0x51]);
      // Once more, now in place.
      const more = await enlargeDisk(vm.id, 0, 7 * CHUNK);
      assert.deepEqual([more.disks[0].store, await byteAt(more, 0, 5 * CHUNK), await byteAt(more, 0, 6 * CHUNK)], [vm.disks[0].store, 0x51, 0]);
      assert.deepEqual(await vmSnapshots(more), []);
      break;
    }
    interrupted++;
  }
  assert.ok(interrupted > 5 && moving > 2, `${mode}: ${interrupted} steps interrupted, ${moving} of them of the move`);
}
delete FakeFile.prototype.move;

// --- The start page's list. ---

// A VM's state: what its tab says with its locks, then its own snapshots and record.
{
  await oldPage();
  const a = await openDefault(of);
  const b = await createVm({ ...of, name: 'b' });
  const state = async (id) => {
    const vm = await readVm(id);
    return vmState(vm, await heldLocks(), await vmSnapshots(vm));
  };
  assert.deepEqual([await state(a.id), await state(b.id)], ['off', 'off']);
  let close;
  // (holdVm's lock is held as long as the page lives: one that can go.)
  locks.request(`wasm-vm vm ${b.id}`, { mode: 'shared' }, () => new Promise((resolve) => (close = resolve)));
  const runs = showRunning(b.id);
  assert.equal(await state(b.id), 'open');
  runs(true);
  runs(true);
  assert.deepEqual([await state(a.id), await state(b.id)], ['off', 'running']);
  // Another tab of the same VM (its disk writes in memory) stays when the first one stops.
  const second = showRunning(b.id);
  second(true);
  runs(false);
  assert.equal(await state(b.id), 'running');
  second(false);
  await null;
  assert.equal(await state(b.id), 'open');
  runs(true);
  assert.equal(await state(b.id), 'running');
  runs(false);
  close();
  await new Promise((resolve) => setTimeout(resolve));
  assert.equal(await state(b.id), 'off');
  // Its tab closed while it was hidden: the automatic snapshot is offered, until it runs again.
  const pb = placeOf(b, disks);
  const at = Date.now();
  await updateVm(b.id, (r) => ({ ...r, lastRun: at - 1000 }));
  await snapshot(pb, 'snap-auto', { auto: true, created: at });
  const offered = async () => leftOffAs(await readVm(b.id), await vmSnapshots(b))?.id;
  assert.deepEqual([await state(b.id), await offered()], ['off', 'snap-auto']);
  await updateVm(b.id, (r) => ({ ...r, lastRun: at + 1000 }));
  assert.deepEqual([await state(b.id), await offered()], ['off', undefined]);
  // (Nor with a newer snapshot: it went on from there.)
  await updateVm(b.id, (r) => ({ ...r, lastRun: at - 1000 }));
  await snapshot(pb, 'snap-taken', { created: at + 1 });
  assert.equal(await offered(), undefined);
  // Suspended, until it runs again; what was imported since or taken in check mode doesn't end it.
  await snapshot(pb, 'snap-suspended', { suspended: true, created: at + 3 });
  const suspended = async () => suspendedAs(await readVm(b.id), await vmSnapshots(b))?.id;
  assert.deepEqual([await state(b.id), await suspended(), await offered()], ['suspended', 'snap-suspended', undefined]);
  await snapshot(pb, 'snap-imported', { suspended: true, imported: true, created: at + 4 });
  await snapshot(pb, 'snap-check', { check: true, created: at + 5 });
  assert.deepEqual([await state(b.id), await suspended()], ['suspended', 'snap-suspended']);
  // Its clone with the snapshots is suspended too; one of a VM that ran on since isn't.
  const twin = await cloneVm(b.id, { name: 'twin', snapshots: true });
  assert.equal(await state(twin.id), 'suspended');
  await updateVm(b.id, (r) => ({ ...r, lastRun: at + 1000 }));
  assert.equal(await state(b.id), 'off');
  const later = await cloneVm(b.id, { name: 'later', snapshots: true });
  assert.equal(await state(later.id), 'off');
  assert.equal((await vmSnapshots(later)).length, (await vmSnapshots(b)).length);
  assert.equal(await state(a.id), 'off');
}

// What a VM keeps is what its removal frees; the default VMs' snapshots are in one directory.
{
  await oldPage();
  await snapshot(legacy, 'snap-of-another-image', { imageId: 'ff', disks: [{ id: 'other', instance: 'x' }] });
  const a = await openDefault(of);
  const b = await createVm({ ...of, name: 'b' });
  const total = (paths) => Object.entries(files()).filter(([f]) => paths.some((p) => f.startsWith(p))).reduce((n, [, data]) => n + data.length / 2, 0);
  const none = await usageOf(b, await listVms());
  assert.deepEqual(none, { writes: 0, copies: 0, snapshots: [], snapshotBytes: 0 });
  await write(placeOf(b, disks), 0, 1, 0x55);
  assert.equal((await usageOf(b, await listVms())).writes, total([`wasm-vm/vms/${b.id}/disks/`]));
  const before = total(['wasm-vm/']) - total([`wasm-vm/vms/${a.id}/`]);
  const used = await usageOf(a, await listVms());
  assert.ok(used.writes >= 2 * CHUNK);
  assert.deepEqual(used.snapshots.map((m) => m.id), ['snap-old']);
  await removeVm(a.id);
  assert.equal(before - total(['wasm-vm/']), used.writes + used.snapshotBytes);
  // A disk that another image's default VM has too isn't counted: it stays.
  const one = await openDefault({ image: { url: 'one/', id: 'aa' }, disks: [vda], name: 'one' });
  await openDefault(of);
  await write(legacy, 0, 1, 0x99);
  assert.equal((await usageOf(one, await listVms())).writes, 0);
}

// Names, and whose the remembered settings are.
{
  assert.equal(nameText('  my \n  "box"\u202e\u200b '), 'my "box"');
  assert.equal(nameText('<b>é 🖥️</b>'), '<b>é 🖥️</b>');
  assert.equal([...nameText('🖥'.repeat(99))].length, MAX_NAME);
  assert.equal(nameText('\u0000\u2067 '), '');
  assert.deepEqual([freeName('a', []), freeName('a', [{ name: 'a' }]), freeName('a', [{ name: 'a' }, { name: 'a 2' }])], ['a', 'a 2', 'a 3']);
  const vm = (id, url, more = {}) => ({ id, default: true, image: { url }, ...more });
  const old = vm('1', '');
  assert.ok(sharesSettings(old, [old, vm('2', 'image/')]));
  assert.ok(!sharesSettings(old, [old, vm('2', 'desktop/'), vm('3', '', { default: undefined }), { ...vm('4', ''), image: { url: '', oci: { oci: 'x' } } }]));
}

// --- VMs of a disk file. ---

// The page's side of IndexedDB that diskfile.js uses: one store.
const handles = new Map();
globalThis.indexedDB = {
  open: () => {
    const later = (o, f) => queueMicrotask(() => o[f]?.());
    const db = { close: () => {}, transaction: () => {
      const tx = { objectStore: () => {
        const did = (result) => (later(tx, 'oncomplete'), { result });
        return { get: (k) => did(handles.get(k)), put: (v, k) => did(handles.set(k, v) && undefined), delete: (k) => did(handles.delete(k)), getAllKeys: () => did([...handles.keys()]) };
      } };
      return tx;
    } };
    const req = { result: db };
    later(req, 'onsuccess');
    return req;
  },
};
// The worker, in this thread: the one started last (they're used one after the other here).
let page = null;
globalThis.postMessage = (data) => page.onmessage({ data: structuredClone(data) });
globalThis.onmessage = null;
await import('../../web/diskfile-worker.js');
const inWorker = globalThis.onmessage;
const InThread = class {
  postMessage(data) {
    page = this;
    queueMicrotask(() => page === this && inWorker({ data }));
  }

  terminate() {
    if (page === this) page = { onmessage: () => {} };
  }
};
globalThis.Worker = InThread;
const { DiskFile, FILE_CHUNK, askFile, copyIn, dropFile, fileDisk, fileLoader, keepCd, keepHandle, newFileId } = await import('../../web/diskfile.js');
const { removeLostFiles } = await import('../../web/vms.js');
const { imageOfVm, isFile } = await import('../../web/settings.js');
const dir = mkdtempSync(join(tmpdir(), 'wasm-vm-'));
process.on('exit', () => rmSync(dir, { recursive: true, force: true }));
// A file of the visitor's, as a File (Node's Blob of a file fails a read once it changed, like the browser's).
const fileAt = async (name, bytes = null) => {
  if (bytes) writeFileSync(join(dir, name), bytes);
  const blob = await openAsBlob(join(dir, name));
  return Object.assign(blob, { name, lastModified: 1 });
};
// 40 chunks, so more than one piece of a copy, the last one cut short; most are zeros.
const content = new Uint8Array(39.5 * FILE_CHUNK);
for (const [k, byte] of [[0, 1], [1, 2], [3, 3], [31, 4], [32, 5], [33, 6], [39, 7]]) content.fill(byte, k * FILE_CHUNK, (k + 1) * FILE_CHUNK);
content[35 * FILE_CHUNK + 777] = 8; // (a chunk of zeros but for this one)
const expected = new Uint8Array(40 * FILE_CHUNK);
expected.set(content);
const recordOf = ({ name, size, lastModified }, more = {}) => ({ name, size, lastModified, ...more });
const fileVm = (file, id, more = {}, size = null) => createVm({ image: null, name: file.name, size,
  disks: [{ id, size: expected.length, chunk_size: FILE_CHUNK, of: recordOf(file, more) }] });
// The disk of VM `vm` as worker.js opens it, the overlay with it.
async function onFile(vm, file, f) {
  const d = await fileDisk(vm.disks[0], file);
  const place = placeOf(vm, [d]);
  const [mine] = vmDisks(vm, [d]);
  const store = await SyncFiles.open(place.disks[0], ['index', 'data']);
  const disk = new Disk({ base: null, ...mine }, { overlay: new Overlay(store, mine.chunk_size, mine.chunks.length), load: await fileLoader(mine), verify: !mine.of });
  try {
    return await f(disk);
  } finally {
    disk.flush();
    store.close();
  }
}
const all = async (d, n = d.size) => {
  const out = new Uint8Array(n);
  await d.read(0, [out]);
  return out;
};

// Read in place: chunk by chunk, zeros after its end; what is written stays in the VM's overlay.
{
  root = new FakeDir();
  const file = await fileAt('a.raw', content);
  const reader = new DiskFile(file);
  assert.deepEqual(await reader.opened, { format: 'raw', size: expected.length, cd: false });
  assert.deepEqual(new Uint8Array(await reader.read(39)), expected.subarray(39 * FILE_CHUNK));
  await assert.rejects(reader.read(40), /no chunk 40/);
  reader.close();
  await assert.rejects(reader.read(0), /closed/);
  const id = newFileId();
  await keepHandle(id, { getFile: async () => file });
  const vm = await fileVm(file, id);
  assert.deepEqual([vm.format, vm.image, vm.disks[0].base.size], [2, null, expected.length]);
  assert.ok(isFile(imageOfVm(vm)) && settingsOfVm(vm) === undefined);
  assert.equal(settingsUrl({ ...settingsOf(new URL('http://page.test/console.html')), vm: vm.id, image: imageOfVm(vm) }, new URL('http://page.test/console.html')), `http://page.test/console.html?vm=${vm.id}`);
  await onFile(vm, file, async (d) => {
    assert.deepEqual(await all(d), expected);
    await d.write(FILE_CHUNK, [new Uint8Array(512).fill(9)]);
    assert.equal(d.counters.fetches, 40);
  });
  const now = expected.slice();
  now.fill(9, FILE_CHUNK, FILE_CHUNK + 512);
  await onFile(vm, await fileAt('a.raw'), async (d) => assert.deepEqual(await all(d), now));
  assert.deepEqual(new Uint8Array(await (await fileAt('a.raw')).arrayBuffer()), content);
  assert.equal((await usageOf(vm, await listVms())).copies, 0);
  // A bigger disk: zeros after the file's.
  const big = await fileVm(file, id, {}, 80 * FILE_CHUNK);
  await onFile(big, file, async (d) => assert.deepEqual((await all(d)).subarray(expected.length), new Uint8Array(expected.length)));
  // Its handle goes with the last VM of it.
  await removeVm(vm.id);
  assert.ok(handles.has(id));
  await removeVm(big.id);
  assert.equal(handles.size, 0);
}

// A snapshot of one that is off, of its disk's size and of a bigger one: as an image's VM (above).
for (const size of [null, 80 * FILE_CHUNK]) {
  const file = await fileAt('a.raw', content);
  const id = newFileId();
  await keepHandle(id, { getFile: async () => file });
  const vm = await fileVm(file, id, {}, size);
  // (As the start page has them, without the file.)
  const specs = [{ id, size: vm.disks[0].base.size, chunk_size: FILE_CHUNK, chunks: [] }];
  const persistent = (f) => onFile(vm, file, (d) => ((d.overlay.store.persistent = true), (d.id = vmDisks(vm, specs)[0].id), f(d)));
  const write = (byte) => persistent((d) => d.write(FILE_CHUNK, [new Uint8Array(512).fill(byte)]));
  await write(9);
  const place = placeOf(vm, specs);
  const imageId = hex(await sha256(`image ${id}`));
  const m = await saveDisks({ disks: vmDisks(vm, specs), place, meta: { id: 'snap-file', created: 1, imageId } });
  await write(10);
  assert.deepEqual((await vmSnapshots(vm)).map((x) => [x.id, x.disksOnly]), [['snap-file', true]]);
  await persistent((d) => restoreDisks({ disks: [d], place, meta: m }));
  const then = new Uint8Array(size ?? expected.length);
  then.set(expected);
  then.fill(9, FILE_CHUNK, FILE_CHUNK + 512);
  await persistent(async (d) => assert.deepEqual(await all(d), then));
  await removeVm(vm.id);
}

// One that changed is refused, before the start and while it's read.
{
  const file = await fileAt('b.raw', content);
  const id = newFileId();
  const vm = await fileVm(file, id);
  let given = file;
  await keepHandle(id, { getFile: async () => given });
  const ask = () => askFile(vm.disks[0].base, { pick: null, again: null });
  assert.equal(await ask(), file);
  given = Object.assign(new Blob([content]), { name: 'b.raw', lastModified: 2 });
  await assert.rejects(ask(), /b\.raw changed since this machine was made from it: it was modified on .*doesn't fit it any more/);
  given = Object.assign(new Blob([content, 'x']), { name: 'b.raw', lastModified: 1 });
  await assert.rejects(ask(), /b\.raw changed .*it has 5,177,345 bytes now, not 5,177,344/);
  given = null;
  await keepHandle(id, { getFile: async () => {
    throw fail('NotFoundError');
  } });
  await assert.rejects(ask(), /isn't where it was/);
  await onFile(vm, file, async (d) => {
    await d.read(0, [new Uint8Array(512)]);
    appendFileSync(join(dir, 'b.raw'), 'more');
    await assert.rejects(d.read(FILE_CHUNK, [new Uint8Array(512)]), /b\.raw can't be read any more: it was changed, moved or deleted/);
  });
  // The page may have to ask again: one click, and one that says no.
  let state = 'prompt';
  const answers = ['denied', 'granted'];
  await keepHandle(id, { queryPermission: async () => state, requestPermission: async () => (state = answers.shift()), getFile: async () => file });
  const again = {};
  const said = [];
  const asked = askFile(vm.disks[0].base, { pick: null, again, status: (text) => said.push(text) });
  while (!again.onclick) await new Promise((resolve) => setTimeout(resolve));
  assert.deepEqual([again.textContent, again.hidden], ['Read b.raw', false]);
  assert.match(said[0], /may the page read it again/);
  await again.onclick();
  assert.equal(again.hidden, false);
  await again.onclick();
  assert.equal(await asked, file);
  assert.equal(again.hidden, true);
  await removeVm(vm.id);
}

// Copied: only what isn't zeros, read back the same without the file; shared by a clone.
{
  root = new FakeDir();
  const file = await fileAt('c.raw', content);
  const id = newFileId();
  const reader = new DiskFile(file);
  await reader.opened;
  const shares = [];
  assert.deepEqual(await reader.copy(id, (share) => shares.push(share)), { bytes: 8 * FILE_CHUNK });
  reader.close();
  assert.ok(shares.length > 0 && shares.at(-1) <= 1);
  const stored = files();
  assert.equal(stored[`wasm-vm/files/${id}/data`].length / 2, 8 * FILE_CHUNK);
  const vm = await fileVm(file, id, { copy: true });
  await removeLostFiles();
  rmSync(join(dir, 'c.raw'));
  await onFile(vm, null, async (d) => {
    assert.deepEqual(await all(d), expected);
    assert.equal(d.counters.fetches, 8);
  });
  const clone = await cloneVm(vm.id, { name: 'clone' });
  assert.equal((await usageOf(vm, await listVms())).copies, 0);
  await removeVm(vm.id);
  await onFile(clone, null, async (d) => assert.deepEqual(await all(d), expected));
  assert.equal((await usageOf(clone, await listVms())).copies, 8 * FILE_CHUNK + 160);
  // One that is being made is left alone, one a closed page left goes; none while a record can't be read.
  const other = newFileId();
  root.children.get('wasm-vm').children.get('files').children.set(other, new FakeDir(other));
  await locks.request(`wasm-vm file ${other}`, removeLostFiles);
  assert.equal(root.children.get('wasm-vm').children.get('files').children.size, 2);
  const record = root.children.get('wasm-vm').children.get('vms').children.get(clone.id).children.get('vm.json');
  const good = record.data;
  record.data = new TextEncoder().encode('{');
  await assert.rejects(removeLostFiles(), /damaged/);
  record.data = new TextEncoder().encode(JSON.stringify({ ...clone, format: 4, disks: {} }));
  await removeLostFiles();
  assert.equal(root.children.get('wasm-vm').children.get('files').children.size, 2);
  record.data = good;
  await removeLostFiles();
  assert.deepEqual([...root.children.get('wasm-vm').children.get('files').children.keys()], [id]);
  await removeVm(clone.id);
  assert.deepEqual(under('wasm-vm/files/'), []);
}

// What isn't a disk image says what it is. (The formats that diskfile.wasm reads: diskfile.mjs.)
{
  const head = (at, ...bytes) => {
    const b = new Uint8Array(1024);
    b.set(bytes.flatMap((x) => (typeof x === 'string' ? [...x].map((c) => c.charCodeAt(0)) : [x])), at);
    return b;
  };
  for (const [name, bytes, why] of [['x', head(0, 0xfd, '7zXZ', 0), /x is compressed \(xz\): unpack it first/], ['z', head(0, 0x1f, 0x8b), /gzip/], ['e', new Uint8Array(0), /e is empty/]]) {
    const reader = new DiskFile(Object.assign(new Blob([bytes]), { name }));
    await assert.rejects(reader.opened, why);
    reader.close();
  }
  const huge = new DiskFile({ name: 'huge', size: 2 ** 40, slice: () => new Blob([new Uint8Array(512)]) });
  await assert.rejects(huge.opened, /1024 GiB, and this page takes at most 256/);
}

// --- CD and DVD images (vms.js cdDisk). ---

// An ISO 9660 image as far as the page looks into it, its end in the middle of a chunk, and of a sector.
const iso = new Uint8Array(2.5 * FILE_CHUNK + 700);
iso.fill(0x31, FILE_CHUNK);
iso.set(new TextEncoder().encode('\x01CD001\x01'), 16 * 2048);
const cdBase = async (file, more = {}) => ({ file: recordOf(file, more), id: await cdId(file), size: 3 * FILE_CHUNK });
// `f(disks)` on the machine of VM `vm` as worker.js opens its disks, `file` the one of its CD.
async function withCds(vm, file, f) {
  const cds = await Promise.all(cdsOf(vm).map((d) => fileDisk(d, d.base.file.copy ? null : file)));
  const specs = vmDisks(vm, disks, cds);
  const place = placeOf(vm, disks);
  const mine = specs.filter((d) => !d.readOnly);
  return on(place, async (open) => {
    const all = [...open];
    for (const d of specs.slice(mine.length)) {
      all.push(Object.assign(new Disk({ base: null, ...d }, { overlay: new Overlay(new MemoryStore(), d.chunk_size, d.chunks.length), load: await fileLoader(d), verify: false }), { id: d.id, name: d.name, drive: d.drive }));
    }
    for (const x of open) x.overlay.store.persistent = true;
    return f(all, place);
  }, mine);
}

// Inserted: the last disk, read to its end, never written; the snapshots with and without it; ejected.
{
  await oldPage();
  handles.clear();
  const file = await fileAt('a.iso', iso);
  const reader = new DiskFile(file);
  assert.deepEqual(await reader.opened, { format: 'raw', size: 3 * FILE_CHUNK, cd: true });
  reader.close();
  const udf = new DiskFile(Object.assign(new Blob([new Uint8Array(32769), 'BEA01', new Uint8Array(3000)]), { name: 'u' }));
  assert.equal((await udf.opened).cd, true);
  udf.close();
  const base = await cdBase(file);
  // (The same file inserted again is the same disk; it's also one a handle or a copy can have.)
  assert.equal(base.id, await cdId({ name: 'a.iso', size: iso.length, lastModified: 1 }));
  assert.notEqual(base.id, await cdId({ name: 'a.iso', size: iso.length, lastModified: 2 }));
  let a = await openDefault(of);
  await keepHandle(base.id, { getFile: async () => file });
  a = await insertCd(a.id, base);
  await assert.rejects(insertCd(a.id, base), /in the machine already/);
  // What a page from before CDs does: its fileDisk doesn't take one without a chunk size, and the image has fewer disks.
  await assert.rejects(fileDisk(a.disks[2], file), /another version of the page: reload/);
  assert.equal(fileOfVm(a), null);
  assert.equal(imageOfVm(a), '');
  assert.ok(otherDisks(a, disks));
  await assert.rejects(enlargeDisk(a.id, 2, 4 * FILE_CHUNK), /can't be enlarged/);
  await assert.rejects(removeDisk(a.id, 2), /only a disk that was added/);
  await assert.rejects(ejectCd(a.id, 0), /only a CD/);
  a = await addDisk(a.id, BLANK);
  assert.deepEqual(a.disks.map((d) => [!!d.base.blank, !!d.readOnly]), [[false, false], [false, false], [true, false], [false, true]]);
  await assert.rejects(insertCd(a.id, { ...base, id: newFileId() }), /at most 4 disks/);
  a = await removeDisk(a.id, 2);
  const withCd = await withCds(a, file, async (d, place) => {
    const cd = d[2];
    assert.deepEqual([cd.sectors, cd.name, vmDisks(a, disks)[2].serial], [Math.ceil(iso.length / 512), 'a.iso', `wasm-vm-cd-${base.id.slice(5, 13)}`]);
    const end = new Uint8Array(4096);
    const at = cd.sectors * 512 - end.length;
    await cd.read(at, [end]);
    const want = new Uint8Array(4096);
    want.set(iso.subarray(at));
    assert.deepEqual(end, want);
    assert.throws(() => cd.write(0, [new Uint8Array(512)]), /read-only/);
    assert.throws(() => cd.zeroes(0, 512), /read-only/);
    // (In the machine of a snapshot from before CD drives a CD is a read-only disk.)
    const attached = [];
    const vm = { attachDisk: (sectors, readOnly) => attached.push([sectors, readOnly]) - 1, changeCd: (...args) => attached.push(args) > 0, takeDisk: () => 0 };
    for (const x of d) new DiskHost(vm, x);
    assert.deepEqual(attached.splice(0), [[8, false], [4, false], [cd.sectors, true]]);
    // In a drive, whole blocks of it; taken out, none, and no request of the guest is looked at any more.
    const host = new DiskHost(vm, cd, null, 0, 0, { drive: 1 });
    assert.deepEqual([host.index, attached.splice(0)], [17, [[1, 4 * Math.ceil(iso.length / 2048)]]]);
    await host.takeOut();
    vm.takeDisk = () => assert.fail();
    host.poll();
    assert.deepEqual(attached, [[1, 0]]);
    // The older snapshot is still the VM's, but resumes only without the CD.
    const [old] = await vmSnapshots(a);
    assert.equal(old.id, 'snap-old');
    assert.equal(otherCds(old, []), '');
    await assert.rejects(restoreDisks({ disks: d, place, meta: old }), /taken without the CD\/DVD image a\.iso: eject it/);
    // One with it (as saveSnapshot writes it).
    const meta = { ...old, id: 'snap-cd', disks: [...d.slice(0, 2).map((x) => ({ id: x.id, instance: x.overlay.instance })), { id: cd.id, readOnly: true, file: cd.name, drive: cd.drive }] };
    const f = await SyncFiles.open(`${place.snapshots}/snap-cd`, ['machine', 'disk0', 'disk1', 'meta.json']);
    f.write('machine', 0, new Uint8Array(4));
    for (const k of [0, 1]) {
      const slots = d[k].overlay.freeze();
      f.write(`disk${k}`, 0, new Uint8Array(slots.buffer));
      d[k].overlay.done(slots);
    }
    f.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(meta)));
    f.close();
    return meta;
  });
  await write(legacy, 0, 1, 0x55);
  await withCds(a, file, (d, place) => restoreDisks({ disks: d, place, meta: withCd }));
  assert.equal(await read(legacy, 0, 1), 0x33);
  assert.deepEqual((await vmSnapshots(a)).map((m) => m.id).sort(), ['snap-cd', 'snap-old']);
  assert.deepEqual(cloneable(a, await vmSnapshots(a)).map((m) => m.id), ['snap-cd']);
  // A clone, of the machine as it is with its snapshots, or of the snapshot, has the CD too, the same file.
  for (const how of [{ snapshots: true }, { from: withCd }]) {
    const b = await cloneVm(a.id, { name: 'b', ...how });
    assert.deepEqual([b.disks[2].base, b.disks[2].readOnly], [base, true]);
    assert.deepEqual((await vmSnapshots(b)).map((m) => m.id), how.snapshots ? ['snap-cd'] : []);
    await withCds(b, file, async (d, place) => {
      assert.equal((await all(d[2], 3 * FILE_CHUNK))[2.5 * FILE_CHUNK + 699], 0x31);
      for (const m of await vmSnapshots(b)) await restoreDisks({ disks: d, place, meta: m });
    });
    await removeVm(b.id);
    assert.ok(handles.has(base.id));
  }
  // Of the disks only, the machine off: nothing of the CD but which file it is, in it, in a clone and in an import.
  const off = await saveDisks({ disks: vmDisks(a, disks), place: legacy, meta: { id: 'snap-off', created: Date.now(), imageId } });
  assert.deepEqual(off.disks[2], { id: base.id, readOnly: true, file: 'a.iso', drive: 0 });
  assert.deepEqual(under('wasm-vm/snapshots/snap-off/').sort(), ['disk0', 'disk1', 'meta.json'].map((f) => `wasm-vm/snapshots/snap-off/${f}`));
  assert.deepEqual(under(`wasm-vm/${a.disks[2].store}/`), []);
  await write(legacy, 0, 1, 0x66);
  await withCds(a, file, (d, place) => restoreDisks({ disks: d, place, meta: off }));
  assert.equal(await read(legacy, 0, 1), 0x33);
  assert.deepEqual(cloneable(a, await vmSnapshots(a)).map((m) => m.id).sort(), ['snap-cd', 'snap-off']);
  const copy = await cloneVm(a.id, { name: 'copy', snapshots: true });
  assert.deepEqual((await vmSnapshots(copy)).find((m) => m.id === 'snap-off').disks[2], off.disks[2]);
  const more = await createVm({ ...of, name: 'more', cds: [base] });
  globalThis.Worker = PackWorker;
  const offFile = await exportBlob(off, legacy);
  globalThis.Worker = InThread;
  await importSnapshot(offFile, { imageId, disks: vmDisks(more, disks), place: placeOf(more, disks) });
  assert.deepEqual(under(`wasm-vm/vms/${more.id}/snapshots/`).map((f) => f.split('/').at(-1)).sort(), ['disk0', 'disk1', 'import0', 'import1', 'meta.json']);
  const [got] = await vmSnapshots(more);
  assert.deepEqual([got.disksOnly, got.disks[2]], [true, off.disks[2]]);
  for (const vm of [copy, more]) {
    await withCds(vm, file, async (d, place) => {
      await restoreDisks({ disks: d, place, meta: (await vmSnapshots(vm)).find((m) => m.id === 'snap-off') });
      const out = new Uint8Array(1);
      await d[0].read(CHUNK, [out]);
      assert.equal(out[0], 0x33);
    });
    await removeVm(vm.id);
  }
  await removeSnapshot('snap-off');
  // Exported, it says which file it was; imported where that CD is in the machine, and not elsewhere.
  globalThis.Worker = PackWorker;
  const pending = { ...withCd, id: 'snap-out', disks: withCd.disks.map((d) => (d.readOnly ? d : { id: d.id, pending: true, layout: 2 })) };
  await on(legacy, async (d) => {
    const f = await SyncFiles.open(`${legacy.snapshots}/snap-out`, ['machine', 'import0', 'import1', 'meta.json']);
    f.write('machine', 0, new Uint8Array(4));
    for (const [k, x] of d.entries()) f.write(`import${k}`, 0, new Uint8Array(await new Blob(await encodeOverlay(x.overlay, x.overlay.slots.slice())).arrayBuffer()));
    f.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(pending)));
    f.close();
  });
  const exported = await exportBlob(pending, legacy);
  globalThis.Worker = InThread;
  await removeSnapshot('snap-out');
  await assert.rejects(importSnapshot(exported, { imageId, disks, place: legacy }), /taken with the CD\/DVD image a\.iso in the machine: insert it again/);
  const imported = await importSnapshot(exported, { imageId, disks: vmDisks(a, disks), place: legacy });
  assert.deepEqual(imported.disks[2], { id: base.id, readOnly: true, file: 'a.iso', drive: 0 });
  assert.ok((await vmSnapshots(a)).some((m) => m.id === 'snap-out'));
  await removeSnapshot('snap-out');
  // What a file says of the drives is one CD each.
  const cdIn = (drive) => ({ readOnly: true, drive });
  for (const [drives, cds] of [[0, []], [5, []], ['1', []], [1, [cdIn(1)]], [2, [cdIn(0), cdIn(0)]], [2, [cdIn(undefined)]], [2, [cdIn(0.5)]]]) {
    await assert.rejects(checkMeta({ drives, disks: [{ id: 'x' }, ...cds] }), /damaged \(its CD drives\)/);
  }
  await checkMeta({ drives: 2, disks: [{ id: 'x' }, cdIn(1), cdIn(0)] });
  // Ejected: the snapshot stays, and says which file it wants; the handle goes with the last machine that has it.
  a = await ejectCd(a.id, 2);
  assert.equal(a.disks.length, 2);
  assert.equal(handles.has(base.id), false);
  assert.equal((await vmSnapshots(a)).length, 2);
  await withCds(a, null, (d, place) => assert.rejects(restoreDisks({ disks: d, place, meta: withCd }), /taken with the CD\/DVD image a\.iso in the machine: insert it again/));
  a = await insertCd(a.id, await cdBase(file));
  await withCds(a, file, (d, place) => restoreDisks({ disks: d, place, meta: withCd }));
  // A new machine with one, after its blank disks.
  const c = await createVm({ ...of, name: 'c', blank: [BLANK], cds: [base] });
  assert.deepEqual(c.disks.map((d) => !!d.readOnly), [false, false, false, true]);
  await assert.rejects(createVm({ ...of, name: 'd', blank: [BLANK, BLANK], cds: [base] }), /at most 4 disks/);
}

// CD drives: which CD is in which one, and a machine keeps those it has. As the console changes them (cddrive.js), with
// the machine running or off.
{
  root = new FakeDir();
  handles.clear();
  const isos = [];
  for (const name of ['a.iso', 'b.iso', 'c.iso']) {
    const file = await fileAt(name, iso);
    const base = await cdBase(file);
    await keepHandle(base.id, { getFile: async () => file });
    isos.push({ file, base });
  }
  const [a, b, c] = isos;
  let vm = await createVm({ ...of, name: 'drives', cds: [a.base, b.base] });
  const now = (v) => v.disks.filter((d) => d.readOnly).map((d) => [d.base.file.name, d.drive]);
  assert.deepEqual([now(vm), drivesOf(vm)], [[['a.iso', 0], ['b.iso', 1]], { count: 2, of: [null, null, 0, 1], free: 2 }]);
  // (A record of before has no numbers.)
  assert.deepEqual(drivesOf({ disks: vm.disks.map(({ drive, ...d }) => d) }), { count: 2, of: [null, null, 0, 1], free: 2 });
  vm = await ejectCd(vm.id, 2);
  assert.deepEqual([now(vm), drivesOf(vm)], [[['b.iso', 1]], { count: 2, of: [null, null, 1], free: 0 }]);
  vm = await insertCd(vm.id, c.base);
  assert.deepEqual([now(vm), vmDisks(vm, disks).slice(2).map((d) => [d.name, d.drive])], [[['c.iso', 0], ['b.iso', 1]], [['c.iso', 0], ['b.iso', 1]]]);
  vm = await ejectCd(await ejectCd(vm.id, 3).then((v) => v.id), 2);
  assert.deepEqual([now(vm), vm.drives, handles.size], [[], 2, 0]);
  assert.equal(drivesOf({ ...vm, disks: [...vm.disks, {}] }).count, 2);
  assert.equal(drivesOf({ ...vm, disks: [...vm.disks, {}, {}] }).count, 0);

  for (const { base, file } of isos) await keepHandle(base.id, { getFile: async () => file });
  const image = { disks: vmDisks(vm, disks), drives: 2 };
  const said = [];
  let answer = { result: 'done' };
  let runs = true;
  let busy = '';
  let changes = 0;
  const cds = new CdDrives({ image, vm, from: '', running: () => runs, busy: () => busy, log: () => {}, changed: () => changes++,
    post: ({ id, drive, insert, force }) => (said.push([drive, insert?.name ?? null, force]), queueMicrotask(() => cds.done({ id, ...answer }))) });
  const spec = async ({ base, file }, drive) => cdFor({ base, serial: 's' }, drive, await fileDisk({ base, chunkSize: FILE_CHUNK }, file));
  const has = async () => [image.disks.slice(2).map((d) => [d.name, d.drive]), now(await readVm(vm.id))];
  cds.started(2);
  await cds.change(1, await spec(a, 1));
  await cds.change(0, await spec(b, 0));
  assert.deepEqual([said.splice(0), await has(), changes], [[[1, 'a.iso', false], [0, 'b.iso', false]], [[['b.iso', 0], ['a.iso', 1]], [['b.iso', 0], ['a.iso', 1]]], 2]);
  await assert.rejects(spec(b, 1).then((d) => cds.change(1, d)), /in the machine already/);
  await assert.rejects(spec(c, 2).then((d) => cds.change(2, d)), /at most 4 disks/);
  // The guest still uses it; by force it goes, and the one after it where it was.
  answer = { result: 'locked' };
  await assert.rejects(spec(c, 1).then((d) => cds.change(1, d)), /the guest uses a\.iso/);
  assert.deepEqual((await has())[1], [['b.iso', 0], ['a.iso', 1]]);
  answer = { result: 'done' };
  await cds.change(1, await spec(c, 1), true);
  assert.deepEqual([said.splice(0), await has(), handles.has(a.base.id)], [[[1, 'c.iso', false], [1, 'c.iso', true]], [[['b.iso', 0], ['c.iso', 1]], [['b.iso', 0], ['c.iso', 1]]], false]);
  // It can't be read: all stays.
  answer = { error: 'gone' };
  await assert.rejects(cds.change(1, null), /gone/);
  busy = 'a snapshot is being taken';
  await assert.rejects(cds.change(1, null), /a snapshot is being taken/);
  busy = '';
  assert.deepEqual((await has())[0], [['b.iso', 0], ['c.iso', 1]]);
  // The guest ejects one; and with the machine off nobody is asked.
  cds.ejected(b.base.id);
  await cds.changing;
  assert.deepEqual([said.splice(0).length, await has()], [1, [[['c.iso', 1]], [['c.iso', 1]]]]);
  runs = false;
  cds.halted();
  await cds.change(1, null);
  assert.deepEqual([said, await has(), (await readVm(vm.id)).drives, handles.size], [[], [[], []], 2, 0]);
}

// Its file moved or changed: the page says which one it is.
{
  const file = await fileAt('a.iso', iso);
  const base = await cdBase(file);
  const ask = () => askFile(base, { pick: null, again: null, cd: true });
  await keepHandle(base.id, { getFile: async () => Object.assign(new Blob([iso]), { name: 'a.iso', lastModified: 2 }) });
  await assert.rejects(ask(), /a\.iso changed since it was inserted .*Eject it in the machine's settings/);
  await dropFile(base.id);
  await assert.rejects(ask(), /a\.iso isn't where it was.*Or eject it in the machine's settings/);
}

// Copied into the browser, once for the machines that have it, whichever way the others have it; a copy that is
// stopped leaves nothing, and keeps another machine's handle.
{
  root = new FakeDir();
  const file = await fileAt('a.iso', iso);
  const base = await cdBase(file, { copy: true });
  await keepHandle(base.id, { getFile: async () => file });
  const stop = new AbortController();
  await assert.rejects(copyIn(file, base.id, { signal: stop.signal, say: () => stop.abort() }), /closed|abort/i);
  assert.deepEqual(under('wasm-vm/files/'), []);
  assert.ok(handles.has(base.id));
  const { signal } = new AbortController();
  await keepCd(file, base.id, null, { signal });
  // (No machine has it yet, but the page that will make one lives.)
  await removeLostFiles();
  assert.equal(under('wasm-vm/files/').length, 2);
  let started = 0;
  globalThis.Worker = class extends InThread {
    constructor() {
      super();
      started++;
    }
  };
  await keepCd(file, base.id, null, { signal });
  assert.equal(started, 0);
  let a = await createVm({ ...of, name: 'a', cds: [base] });
  await withCds(a, null, async (d) => assert.deepEqual((await all(d[2])).subarray(0, iso.length), iso));
  assert.equal((await usageOf(a, await listVms())).copies, 2 * FILE_CHUNK + 3 * 4 + FILE_CHUNK);
  // Ejected in the page that inserted it: gone at once.
  a = await ejectCd(a.id, 2);
  assert.deepEqual(under('wasm-vm/files/'), []);
}

// --- Exports. ---

const { exportDisk, exportVm, importVm, quiet, readVmFile } = await import('../../web/export.js');
const { ExportWriter, exportKind, readExport, SNAPSHOT, VM } = await import('../../web/pack.js');
const FileWorker = globalThis.Worker;
globalThis.Worker = class {
  constructor(url, options) {
    if (!/pack-worker/.test(url)) return new FileWorker(url, options);
    return { postMessage(m) {
      deflate(m.bytes).then((bytes) => this.onmessage({ data: { type: 'deflated', id: m.id, bytes } }));
    }, terminate() {} };
  }
};
// A file as save.js writes it: { bytes, holes (how many bytes were skipped), size (what it was said to have), state }.
const target = () => {
  const pieces = [];
  return {
    holes: 0, size: undefined, state: 'new',
    async start(size) {
      assert.equal(this.state, 'new');
      Object.assign(this, { size, state: 'open' });
    },
    async write(bytes) {
      assert.equal(this.state, 'open');
      pieces.push(Buffer.from(bytes));
    },
    async skip(n) {
      this.holes += n;
      await this.write(new Uint8Array(n));
    },
    async end() {
      this.state = 'whole';
    },
    async abort() {
      this.state = 'aborted';
    },
    get bytes() {
      return new Uint8Array(Buffer.concat(pieces));
    },
  };
};

// An image of 4 KiB chunks (smaller than the exports' units) and one of 128 KiB, fetched and checked.
const served = new Map();
const imageDisk = async (chunkSize, bytes) => {
  const chunks = [];
  for (const byte of bytes) {
    const chunk = byte === null ? null : new Uint8Array(chunkSize).fill(byte);
    const name = chunk && hex(await sha256(chunk)).slice(0, 32);
    if (chunk) served.set(name, chunk);
    chunks.push(name);
  }
  const d = { base: 'http://page.test/image/', size: chunkSize * bytes.length, chunk_size: chunkSize, compression: 'none', chunks };
  return { ...d, id: await diskId(d) };
};
const small = await imageDisk(4096, Array.from({ length: 40 }, (_, i) => (i < 3 ? i + 1 : i === 21 ? 9 : null)));
const big = await imageDisk(128 << 10, [1, null, 2, 3]);
globalThis.fetch = async (url) => {
  const chunk = served.get(String(url).split('/').pop());
  return new Response(chunk ?? null, { status: chunk ? 200 : 404 });
};
const imageOf = { image, disks: [small, big], name: 'Exported' };
// (As `on`, with this image's disks.)
const running = async (vm, f) => {
  const specs = vmDisks(vm, imageOf.disks);
  return on(placeOf(vm, imageOf.disks), f, specs);
};
const same = (a, b, what) => assert.ok(Buffer.compare(Buffer.from(a), Buffer.from(b)) === 0, what);
const exported = async (vm, k, more = {}, specs = vmDisks(vm, imageOf.disks)) => {
  const out = target();
  await quiet(vm.id, more.from ?? null, (now) => exportDisk(now, k, { disks: specs, format: 'raw', out, ...more }));
  assert.equal(out.state, 'whole');
  return out;
};

// A disk is what the guest sees: the image under the VM's writes, zeros where it cleared or never wrote, whatever
// size it has; as it is now, or as a snapshot has it (while the VM runs too). Empty parts are skipped.
{
  root = new FakeDir();
  held.clear();
  const vm = await createVm({ ...imageOf, disks: imageOf.disks, size: 60 * 4096, blank: [3 * (128 << 10)] });
  const want = [new Uint8Array(60 * 4096), new Uint8Array(4 * (128 << 10)), new Uint8Array(3 * (128 << 10))];
  for (const [d, spec] of [[want[0], small], [want[1], big]]) spec.chunks.forEach((h, i) => h && d.set(served.get(h), i * spec.chunk_size));
  const check = async (from = null, now = want) => {
    for (const k of now.keys()) {
      const out = await exported(vm, k, { from });
      same(out.bytes, now[k], `disk ${k}`);
      assert.equal(out.size, now[k].length);
      let holes = 0;
      for (let at = 0; at < now[k].length; at += k === 0 ? 64 << 10 : 128 << 10) {
        const part = now[k].subarray(at, at + (k === 0 ? 64 << 10 : 128 << 10));
        if (part.every((b) => b === 0)) holes += part.length;
      }
      assert.equal(out.holes, holes, `disk ${k}'s holes`);
    }
  };
  await check();
  const put = async (k, at, byte, n) => {
    want[k].fill(byte, at, at + n);
    await running(vm, (d) => d[k].write(at, [new Uint8Array(n).fill(byte)]));
  };
  await put(0, 5000, 0x51, 9000);
  await put(0, 59 * 4096 + 100, 0x52, 50);
  await put(1, 128 << 10, 0x53, 4096);
  await put(1, 256 << 10, 0, 128 << 10); // (zeros written, over the image's)
  await put(2, 300_000, 0x54, 1000);
  await running(vm, (d) => d[1].zeroes(3 * (128 << 10), 128 << 10));
  want[1].fill(0, 3 * (128 << 10));
  await check();
  const then = want.map((w) => w.slice());
  const specs = vmDisks(vm, imageOf.disks);
  const m = await saveDisks({ disks: specs, place: placeOf(vm, imageOf.disks), meta: { id: 'before', created: 1, imageId } });
  await put(0, 5000, 0x61, 9000);
  await put(2, 0, 0x62, 128 << 10);
  await check();
  await check(m, then);
  // While it runs, only the snapshot's. (Its lock, and an older page's, which holds only the files.)
  await running(vm, async () => {
    await assert.rejects(exported(vm, 0), /another tab still uses its disk/);
    await locks.request(`wasm-vm vm ${vm.id}`, { mode: 'shared' }, async () => {
      await assert.rejects(exported(vm, 0), /open in a tab/);
      await check(m, then);
    });
  });
  // Stopped, or with a chunk that isn't the image's: no file, and the disk is free again.
  const out = target();
  const stop = new AbortController();
  await assert.rejects(quiet(vm.id, null, (now) => exportDisk(now, 1, { disks: specs, format: 'raw', out, signal: stop.signal, say: () => stop.abort() })), { name: 'AbortError' });
  assert.equal(out.state, 'aborted');
  const real = served.get(big.chunks[0]);
  served.set(big.chunks[0], new Uint8Array(128 << 10).fill(0xee));
  await assert.rejects(exported(vm, 1), /content hashes to/);
  served.set(big.chunks[0], real);
  await check();
  // (A CD image is only inserted: it's nobody's disk.)
  await assert.rejects(exportDisk({ ...vm, disks: [...vm.disks, { readOnly: true }] }, 3, { disks: specs, format: 'raw', out: target() }), /CD\/DVD/);
}

// What a machine is, wherever it is: its disks' bytes now and in each snapshot, and what its snapshots say.
const stateOf = async (vm, specs, open = running) => {
  const disks = [];
  for (const k of vm.disks.keys()) disks.push((await exported(vm, k, {}, specs)).bytes);
  const snaps = [];
  for (const m of await vmSnapshots(vm)) {
    const bytes = m.disks.some((d) => d.pending) ? null : await Promise.all(vm.disks.map(async (_, k) => (await exported(vm, k, { from: m }, specs)).bytes));
    snaps.push({ id: m.id, created: m.created, name: m.name, suspended: m.suspended, disksOnly: m.disksOnly, imageId: m.imageId, bytes });
  }
  return { disks, snaps };
};
const equalStates = (a, b) => {
  a.disks.forEach((d, k) => same(d, b.disks[k], `disk ${k}`));
  assert.deepEqual(b.snaps.map(({ bytes: _, ...m }) => m), a.snaps.map(({ bytes: _, ...m }) => m));
  a.snaps.forEach((m, j) => m.bytes?.forEach((d, k) => same(d, b.snaps[j].bytes[k], `disk ${k} of ${m.id}`)));
};
const machineFile = async (vm, specs, more = {}) => {
  const out = target();
  await quiet(vm.id, null, (now) => exportVm(now, { disks: specs, out, ...more }));
  assert.deepEqual([out.state, out.size], ['whole', null]);
  return new Blob([out.bytes]);
};
// A machine's file as somebody could make it: `change(meta, parts)` on what's in `file`, its hashes made anew.
const forged = async (file, change) => {
  const parts = new Map();
  const { meta } = await readExport(file.stream(), { kind: VM, open: async (name) => {
    parts.set(name, []);
    return { write: async (b) => parts.get(name).push(Buffer.from(b)), close: async () => parts.set(name, Buffer.concat(parts.get(name))) };
  } });
  change(meta, parts);
  const pieces = [];
  const w = new ExportWriter(async (b) => pieces.push(Buffer.from(b)));
  await w.begin(meta, [...parts.keys()], VM);
  for (const [name, bytes] of parts) {
    await w.start(name);
    await w.write(bytes);
  }
  await w.end();
  return new Blob(pieces);
};
const nothingNew = async (before) => assert.deepEqual(files(), before);

// A whole VM, in another browser: the same disks and snapshots, its state suspended as it was, a record of its own.
{
  root = new FakeDir();
  held.clear();
  const settings = { ram: '512', smp: '2', net: 'wisp', share: 'opfs', shareDir: '', publish: '2222:22', token: 'secret', wisp: 'wss://x/' };
  const vm = await createVm({ ...imageOf, size: 60 * 4096, blank: [3 * (128 << 10)], settings });
  const specs = vmDisks(vm, imageOf.disks);
  const place = placeOf(vm, imageOf.disks);
  await running(vm, async (d) => {
    await d[0].write(0, [new Uint8Array(20_000).fill(0x11)]);
    await d[1].zeroes(0, 128 << 10);
  });
  await saveDisks({ disks: specs, place, meta: { id: 'first', created: 1000, name: 'First', imageId } });
  await running(vm, async (d) => {
    await d[0].write(0, [new Uint8Array(8192).fill(0x12)]);
    await d[2].write(140_000, [new Uint8Array(100).fill(0x13)]);
  });
  await saveDisks({ disks: specs, place, meta: { id: 'second', created: 2000, imageId } });
  // (With a machine: one it was suspended in.)
  const put = async (path, data) => {
    const f = await SyncFiles.open(path.replace(/\/[^/]*$/, ''), [path.split('/').pop()]);
    f.truncate(path.split('/').pop(), 0);
    f.write(path.split('/').pop(), 0, data);
    f.close();
  };
  const machine = crypto.getRandomValues(new Uint8Array(5000));
  await put(`${place.snapshots}/second/machine`, machine);
  await updateMeta(place, 'second', (m) => ({ ...m, disksOnly: undefined, suspended: true, mem: '32', name: 'A\u202e', picture: 'javascript:x' }));
  // (And an import that no page resumed yet: its chunks beside it.)
  const imported = `${place.snapshots}/import`;
  for (const k of [0, 1, 2]) {
    await put(`${imported}/disk${k}`, new Uint8Array(0));
    await put(`${imported}/import${k}`, new Uint8Array([0, k === 0 ? 16 : 0, k === 0 ? 0 : 2, 0]));
  }
  await put(`${imported}/meta.json`, new TextEncoder().encode(JSON.stringify({ id: 'import', created: 500, imageId, mem: '32', disksOnly: true, bytes: 0, imported: { name: 'x.snapshot', at: 3 },
    disks: specs.map((d) => ({ id: d.id, pending: true, layout: 2 })) })));

  const before = await stateOf(vm, specs);
  const shares = [];
  const file = await machineFile(vm, specs, { settings, say: (share) => shares.push(share) });
  assert.equal(shares.at(-1), 1);
  equalStates(before, await stateOf(vm, specs));
  assert.ok(!Buffer.from(await file.arrayBuffer()).includes('secret'));
  assert.deepEqual([await exportKind(file), await exportKind(new Blob(['x'])), await exportKind(new Blob([new Uint8Array(100)]))], [VM, null, null]);
  const info = await readVmFile(file);
  assert.deepEqual([info.name, info.image, info.snapshots, info.suspended, info.settings.net, info.settings.token], ['Exported', image, 3, true, 'wisp', undefined]);
  // (Not a snapshot's file, and the other way round.)
  await assert.rejects(importSnapshot(file, { imageId, disks: specs, place }), /a whole machine, not a snapshot/);
  const one = await exportBlob((await vmSnapshots(vm)).find((m) => m.id === 'first'), place);
  assert.equal(await exportKind(one), SNAPSHOT);
  await assert.rejects(readVmFile(one), /a snapshot, not a whole machine/);

  const here = { root, ids: new Set((await listVms()).map((v) => v.id)) };
  root = new FakeDir();
  const copy = await importVm(file, { name: 'Moved' });
  assert.deepEqual([copy.format, copy.name, copy.image, copy.mac, copy.lastRun, copy.default], [1, 'Moved', image, vm.mac, null, undefined]);
  assert.ok(!here.ids.has(copy.id));
  // (Without a yes no network, no ports and no shared folder.)
  assert.deepEqual(copy.settings, { ram: '512', smp: '2', net: 'none', share: 'none', shareDir: '', shareRo: '', publish: '' });
  assert.deepEqual(copy.disks.map((d) => d.store), [0, 1, 2].map((k) => `vms/${copy.id}/disks/${k}`));
  equalStates({ ...before, snaps: before.snaps.map((m) => ({ ...m, name: m.id === 'second' ? 'A' : m.name })) }, await stateOf(copy, specs));
  const moved = placeOf(copy, imageOf.disks);
  assert.equal(files()[`${moved.snapshots}/second/machine`], Buffer.from(machine).toString('hex'));
  const snaps = await vmSnapshots(copy);
  assert.deepEqual([snaps[0].picture, snaps[0].bytes, suspendedAs(copy, snaps)?.id, snaps[2].imported.name], [undefined, 5000, 'second', 'x.snapshot']);
  assert.deepEqual(under('wasm-vm/').filter((f) => /copying/.test(f)), []);
  // It runs, on overlays of its own: what's written leaves the snapshots alone, and their compaction keeps them.
  await running(copy, (d) => d[0].write(0, [new Uint8Array(20_000).fill(0x77)]));
  await running(copy, (d) => compactOverlay(d[0].id, d[0].overlay, moved.snapshots));
  const later = await stateOf(copy, specs);
  assert.equal(later.disks[0][0], 0x77);
  equalStates({ disks: [], snaps: later.snaps }, { disks: [], snaps: (await stateOf(copy, specs)).snaps });
  same(later.snaps.find((m) => m.id === 'first').bytes[0], before.snaps.find((m) => m.id === 'first').bytes[0]);
  await removeVm(copy.id);
  assert.deepEqual(under('wasm-vm/vms/'), []);

  // With a yes, what it reached; in the browser it's from another address; without its snapshots, if so.
  root = here.root;
  const again = await importVm(file, { reach: true });
  assert.deepEqual([again.settings.net, again.settings.publish, again.name], ['wisp', '2222:22', 'Exported 2']);
  assert.notEqual(again.mac, vm.mac);
  assert.match(again.mac, /^52:54:00(:[0-9a-f]{2}){3}$/);
  equalStates(await stateOf(vm, specs), before);
  const bare = await importVm(await machineFile(vm, specs, { snapshots: false }), {});
  assert.deepEqual([await vmSnapshots(bare), bare.settings], [[], { net: 'none', share: 'none', shareDir: '', shareRo: '', publish: '' }]);
  same((await stateOf(bare, specs)).disks[0], before.disks[0]);

  // Interrupted at every step, stopped or without room: nothing of it is there (or what the next page removes).
  root = new FakeDir();
  Object.assign(disk, { steps: 0, limit: Infinity });
  await importVm(file, {});
  const steps = disk.steps;
  assert.ok(steps > 30, `${steps} steps`);
  for (let limit = 0; limit < steps; limit++) {
    root = new FakeDir();
    Object.assign(disk, { steps: 0, limit });
    const whole = await importVm(file, {}).catch(() => null);
    disk.limit = Infinity;
    await removeHalfCopies();
    // (All there but for the removal of its mark.)
    if (whole) assert.ok(limit >= steps - 1);
    assert.equal((await listVms()).length, whole ? 1 : 0, `step ${limit}`);
    if (!whole) assert.deepEqual(under('wasm-vm/vms/'), [], `step ${limit}`);
  }
  root = new FakeDir();
  const empty = files();
  const stop = new AbortController();
  await assert.rejects(importVm(file, { signal: stop.signal, say: () => stop.abort() }), { name: 'AbortError' });
  await nothingNew(empty);
  room = { quota: 1e7, usage: 1e7 };
  await assert.rejects(importVm(file, {}), /this machine needs 1 MB/);
  room = { quota: 1e9, usage: 0 };
  disk.quota = true;
  await assert.rejects(importVm(file, {}), /storage is full: nothing was imported/);
  disk.quota = false;
  await nothingNew(empty);

  // Damaged anywhere, or cut off anywhere: refused.
  const bytes = new Uint8Array(await file.arrayBuffer());
  for (let at = 0; at < bytes.length; at += Math.ceil(bytes.length / 150)) {
    const broken = bytes.slice();
    broken[at] ^= 0x10;
    await assert.rejects(importVm(new Blob([broken]), {}), `byte ${at}`);
    await assert.rejects(importVm(new Blob([bytes.subarray(0, at)]), {}), /truncated|empty|its magic is wrong/, `${at} bytes`);
  }
  await nothingNew(empty);

  // Made up by somebody, with hashes that fit.
  const text = (x) => Buffer.from(JSON.stringify(x));
  const meta = (j, change) => (m, parts) => parts.set(`meta${j}`, text({ ...JSON.parse(parts.get(`meta${j}`)), ...change }));
  const patch = (name, at, value) => (m, parts) => parts.get(name).writeUInt32LE(value, at);
  for (const [what, change, why] of [
    ['its machine', (m) => (m.vm = null), /its machine/],
    ['five disks', (m) => m.vm.disks.push(...m.vm.disks), /its machine/],
    ['a disk of another kind', (m) => (m.vm.disks[0].base = { url: 'https://evil.test/' }), /disk 1/],
    ['a disk of no whole chunks', (m) => (m.vm.disks[0].size += 512), /disk 1/],
    ['a huge disk', (m) => (m.vm.disks[2].size = 2 ** 50), /disk 3/],
    ['tiny chunks', (m) => (m.vm.disks[2].chunkSize = 1), /disk 3/],
    ['a serial number', (m) => (m.vm.disks[2].serial = 'x'.repeat(100)), /serial/],
    ['an image without a hash', (m) => (m.vm.image.id = '../..'), /its image/],
    ['neither image nor disk', (m) => (m.vm.image = null), /disk 1/],
    ['more slots than chunks', (m) => m.vm.disks[0].slots++, /disk 1 is too short/],
    ['fewer', (m) => m.vm.disks[0].slots--, /disk 1's/],
    ['no table', (m, parts) => parts.delete('index0'), /its parts/],
    ['a part more', (m, parts) => parts.set('data3', Buffer.from('x')), /its parts/],
    ['a part of a directory', (m, parts) => parts.set('../x', Buffer.from('x')), /its parts/],
    ['a snapshot less', (m) => m.snapshots--, /its parts/],
    ['snapshots without end', (m) => (m.snapshots = 1e9), /its snapshots/],
    ['a slot past the end', patch('index0', 0, 1000), /points to no chunk/],
    ['a slot twice', (m, parts) => parts.get('index0').copy(parts.get('index0'), 4, 0, 4), /points to no chunk/],
    ['a snapshot\'s slot past the end', patch('disk0.0', 0, 1000), /points to no chunk/],
    ['chunks out of order', patch('data0', 4, 1), /disk 1's chunks/],
    ['chunks of another size', patch('data0', 0, 1 << 20), /chunks of 1048576 bytes/],
    ['a chunk without end', patch('data0', 8, 0x7fffffff), /has 2147483647 bytes/],
    ['a snapshot elsewhere', meta(0, { id: '../../vms' }), /a snapshot/],
    ['a snapshot twice', meta(1, { id: 'second' }), /a snapshot/],
    ['a snapshot of other disks', meta(0, { disks: [] }), /the disks of snapshot second/],
    ['a snapshot that is no JSON', (m, parts) => parts.set('meta0', Buffer.from('{')), /a snapshot/],
    ['a snapshot of no time', meta(0, { created: 'now' }), /a snapshot/],
    ['a snapshot without its machine', (m, parts) => parts.delete('machine0'), /has no machine/],
    ['a clock without end', meta(0, { nowMs: 1e300 }), /its clock/],
  ]) {
    const bad = await forged(file, change);
    await assert.rejects(importVm(bad, {}), why, what);
    await nothingNew(empty);
  }
  // What it may say is cut to size, and only what this page knows is taken.
  const odd = await importVm(await forged(file, (m) => {
    Object.assign(m.vm, { name: 'a\u202e\n'.repeat(100), id: 'x', owner: 'https://bank.test', default: true, mac: 'ff:ff:ff:ff:ff:ff' });
    m.vm.settings = { ram: 5, smp: '3', append: 'init=/bin/sh', net: 'fetch' };
    m.vm.disks[0].store = 'disks/x';
  }), {});
  assert.ok(odd.name.length <= MAX_NAME && !/[\n\u202e]/.test(odd.name));
  assert.deepEqual([odd.owner, odd.default, odd.settings], [undefined, undefined, { smp: '3', net: 'none', share: 'none', shareDir: '', shareRo: '', publish: '' }]);
  assert.match(odd.mac, /^52:54:00/);
  assert.equal(odd.disks[0].store, `vms/${odd.id}/disks/0`);

  // Whose it is (snaptree.js sourceOf) is not for the file to say: neither the machine, nor a snapshot in it, nor
  // a clone is the site's own then, with a yes to its network or not, with its snapshots or not.
  root = here.root;
  const claims = [{ source: '' }, { source: '', imported: { name: 'prebuilt boot snapshot', at: 1, from: '' } }, { source: 'https://site.test', imported: { name: 'x', at: 1, from: 'https://site.test' } }];
  const claimed = await forged(file, (m, parts) => {
    m.vm.source = '';
    claims.forEach((c, j) => meta(j, c)(m, parts));
  });
  for (const [from, more, count] of [[claimed, {}, 3], [claimed, { reach: true }, 3], [file, {}, 3], [await machineFile(vm, specs, { snapshots: false }), {}, 0]]) {
    const theirs = await importVm(from, more);
    assert.equal(theirs.source, 'file');
    const list = await vmSnapshots(theirs);
    assert.deepEqual([...new Set(list.map((m) => `${sourceOf(m)} ${m.source} ${m.imported?.from ?? 'file'}`))], count ? ['file file file'] : []);
    assert.deepEqual([list.length, (await cloneVm(theirs.id, { name: 'c', snapshots: true })).source], [count, 'file']);
    if (!count) continue;
    const first = list.find((m) => m.id === 'first');
    assert.equal((await cloneVm(theirs.id, { name: 'd', from: first })).source, 'file');
    // Back to one of its snapshots, too.
    await cameFrom(theirs.id, first);
    assert.equal((await readVm(theirs.id)).source, 'file');
  }
}

// A machine with a CD image, and snapshots that branch: the new one has no CD and starts, the tree and what its state
// comes from are the same, and what was taken with the CD goes on there once the file is inserted.
{
  root = new FakeDir();
  handles.clear();
  const { pathOfVm, snapshotsOf, vmState } = await import('../../web/vms.js');
  const { treeOf } = await import('../../web/snaptree.js');
  const treeOfVm = async (vm) => {
    const list = await vmSnapshots(vm);
    const { current, lines } = treeOf(list, pathOfVm(vm, list));
    const text = (line) => line.map((e) => [e.m.id, e.parent?.id ?? null, text(e.branches)]);
    return [current?.id, text(lines)];
  };
  const file = await fileAt('a.iso', iso);
  const base = await cdBase(file);
  await keepHandle(base.id, { getFile: async () => file });
  let vm = await createVm(imageOf);
  const put = async (byte) => on(placeOf(vm, imageOf.disks), (d) => d[0].write(0, [new Uint8Array(4096).fill(byte)]), vmDisks(vm, imageOf.disks).filter((d) => !d.readOnly));
  let created = 1000;
  const take = async (id, parents, more = {}) => {
    await put(created / 1000);
    const m = await saveDisks({ disks: vmDisks(vm, imageOf.disks), place: placeOf(vm, imageOf.disks), meta: { id, created: (created += 1000), imageId, parents } });
    if (more.suspended) {
      const f = await SyncFiles.open(`${snapshotsOf(vm)}/${id}`, ['machine']);
      f.write('machine', 0, new Uint8Array(100).fill(1));
      f.close();
      await updateMeta({ snapshots: snapshotsOf(vm) }, id, (x) => ({ ...x, disksOnly: undefined, ...more }));
    }
    return m;
  };
  await take('one', []);
  await take('two', ['one']);
  await take('three', ['two', 'one']);
  await take('branch', ['gone', 'one']); // (one deleted since)
  vm = await updateVm(vm.id, (v) => ({ ...v, at: ['two', 'one'], lastRun: 100 }));
  const plain = await importVm(await machineFile(vm, vmDisks(vm, imageOf.disks)), {});
  assert.deepEqual(plain.at, ['two', 'one']);
  assert.deepEqual(await treeOfVm(plain), await treeOfVm(vm));
  assert.deepEqual((await vmSnapshots(plain)).find((m) => m.id === 'branch').parents, ['gone', 'one']);
  assert.equal((await importVm(await machineFile(vm, vmDisks(vm, imageOf.disks), { snapshots: false }), {})).at, undefined);

  // With the CD, suspended: the state is a snapshot there, and the machine boots.
  vm = await insertCd(vm.id, base);
  await take('off', ['two', 'one']);
  await take('state', ['off', 'two', 'one'], { suspended: true, mem: '32' });
  const specs = vmDisks(vm, imageOf.disks);
  assert.equal(vmState(vm, new Set(), await vmSnapshots(vm)), 'suspended');
  const out = await machineFile(vm, specs);
  assert.deepEqual([(await readVmFile(out)).suspended, (await readVmFile(out)).snapshots, (await readVmFile(out)).disks.length], [false, 6, 2]);
  let copy = await importVm(out, {});
  assert.deepEqual([copy.disks.length, copy.disks.some((d) => d.readOnly), copy.at], [2, false, ['state', 'off', 'two', 'one']]);
  const list = await vmSnapshots(copy);
  assert.equal(vmState(copy, new Set(), list), 'off');
  assert.deepEqual(await treeOfVm(copy), await treeOfVm(vm));
  assert.deepEqual(list.find((m) => m.id === 'state').disks[2], { id: base.id, readOnly: true, file: 'a.iso' });
  assert.deepEqual(cloneable(copy, list).map((m) => m.id).sort(), ['branch', 'one', 'three', 'two']);
  same((await exported(copy, 0, {}, vmDisks(copy, imageOf.disks))).bytes, (await exported(vm, 0, {}, specs)).bytes);
  // (The same file again: its snapshots are of the machine's disks, and of its writes.)
  copy = await insertCd(copy.id, await cdBase(file));
  const state = (await vmSnapshots(copy)).find((m) => m.id === 'state');
  assert.ok(fitsDisks(copy, state));
  assert.equal(otherCds(state, vmDisks(copy, imageOf.disks)), '');
  const off = list.find((m) => m.id === 'off');
  same((await exported(copy, 0, { from: off }, vmDisks(copy, imageOf.disks))).bytes, (await exported(vm, 0, { from: (await vmSnapshots(vm)).find((m) => m.id === 'off') }, specs)).bytes);
  // Suspended without one, it still is.
  await updateVm(vm.id, (v) => ({ ...v, lastRun: created + 1 }));
  vm = await ejectCd(vm.id, 2);
  await take('later', ['off'], { suspended: true, mem: '32' });
  copy = await importVm(await machineFile(vm, vmDisks(vm, imageOf.disks)), {});
  assert.equal(vmState(copy, new Set(), await vmSnapshots(copy)), 'suspended');
  assert.deepEqual(await treeOfVm(copy), await treeOfVm(vm));

  // Made up: a CD that is none, one before the disks, paths that aren't.
  const metaOf = (parts, id) => {
    const [name] = [...parts].find(([n, b]) => /^meta/.test(n) && JSON.parse(b).id === id);
    return { name, m: JSON.parse(parts.get(name)) };
  };
  const change = (id, f) => forged(out, (meta, parts) => {
    const { name, m } = metaOf(parts, id);
    f(m, meta);
    parts.set(name, Buffer.from(JSON.stringify(m)));
  });
  for (const f of [(m) => (m.disks[2].id = '../x'), (m) => (m.disks[2].file = {}), (m) => m.disks.unshift(m.disks.pop()), (m) => (m.disks = [...m.disks, ...Array(9).fill(m.disks[2])])]) {
    await assert.rejects(importVm(await change('off', f), {}), /the disks of snapshot off/);
  }
  const odd = await importVm(await change('state', (m, meta) => {
    Object.assign(m, { parents: ['../x', 5, 'two'], suspended: true });
    meta.vm.at = { length: 3 };
  }), {});
  assert.deepEqual([odd.at, (await vmSnapshots(odd)).find((m) => m.id === 'state').parents, vmState(odd, new Set(), await vmSnapshots(odd))], [undefined, ['two'], 'off']);
}

// Without a yes the new machine has nothing of the visitor's, whichever way its page is opened, until they say so.
{
  const { defaultShare, shareOptions } = await import('../../web/share.js');
  root = new FakeDir();
  const at = (id, rest = '') => (location = new URL(`http://page.test/console.html?vm=${id}${rest}`));
  // What a page at `rest` of VM `id` gives it by itself, as main.js: [its #net=, its shared folder].
  const gets = async (id, rest, snapshot = null) => {
    at(id, rest);
    const vm = await readVm(id);
    applyRemembered(vm);
    const share = shareOptions(location.hash, defaultShare({ vm, snapshot, own: 'shares/own' }), { own: 'shares/own' });
    return [settingsOf(location, vm).net, share?.dir ?? null];
  };
  const settings = { ram: '512', net: 'fetch', share: 'opfs', shareDir: '', publish: '' };
  const vm = await createVm({ ...imageOf, settings });
  const specs = vmDisks(vm, imageOf.disks);
  const had = { devices: { share: 'opfs:share' } };
  const ways = ['', '&ram=256', '&resume=x', '&fresh=1', '#display=1'];
  for (const [given, more] of [[settings, {}], [null, {}], [{ ...settings, share: 'none', net: 'none' }, {}], [{ ...settings, share: 'none' }, { reach: true }]]) {
    const out = await machineFile(vm, specs, { settings: given });
    const copy = await importVm(out, more);
    assert.equal(copy.noShare, true);
    for (const rest of ways) {
      const net = more.reach && rest === '' ? 'fetch' : 'none'; // (its own setting, which came with the yes)
      assert.deepEqual(await gets(copy.id, rest), [net, null], rest);
      assert.deepEqual(await gets(copy.id, rest, had), [net, null], `${rest}, a snapshot that had one`);
      assert.equal(settingsOf(at(copy.id, rest), copy).share, 'none');
    }
    // "Reset to defaults" doesn't give it one, a clone and an export have what it has.
    await forgetSettings({ vm: copy.id, image: '' });
    for (const rest of ways) assert.deepEqual(await gets(copy.id, rest), ['none', null]);
    const clone = await cloneVm(copy.id, { name: 'clone' });
    assert.deepEqual(await gets(clone.id, '&ram=256'), ['none', null]);
    assert.equal((await readVmFile(await machineFile(copy, specs, { settings: null }))).settings.share, 'none');
    // (A further folder that they add before that doesn't change it: main.js has none of those without a first one.)
    await updateVm(copy.id, (v) => ({ ...v, shares: [{ name: 'work', kind: 'opfs', dir: 'mine', ro: false }] }));
    for (const rest of ways) assert.deepEqual(await gets(copy.id, rest), ['none', null]);
    // The visitor's own say: the address, then Settings: a folder with a name is in the URL, the default isn't.
    assert.deepEqual(await gets(copy.id, '#share=opfs'), ['none', 'share']);
    await remember({ ...settingsOf(at(copy.id), await readVm(copy.id)), vm: copy.id, share: 'opfs', shareDir: 'mine' });
    assert.deepEqual([await gets(copy.id, ''), await gets(copy.id, '&ram=256')], [['none', 'mine'], ['none', null]]);
    await remember({ ...settingsOf(at(copy.id), await readVm(copy.id)), vm: copy.id, share: 'opfs', shareDir: '' });
    assert.equal((await readVm(copy.id)).noShare, undefined);
    for (const rest of ways) assert.deepEqual(await gets(copy.id, rest), ['none', 'share']);
  }
  // With a yes, and as ever for the others.
  const yes = await importVm(await machineFile(vm, specs, { settings }), { reach: true });
  assert.equal(yes.noShare, undefined);
  assert.deepEqual([await gets(yes.id, ''), await gets(yes.id, '&ram=256'), await gets(vm.id, '&ram=256', { devices: {} })], [['fetch', 'share'], ['none', 'share'], ['none', null]]);
  // (Another site's image keeps the folder of its own.)
  const theirs = await importVm(await forged(await machineFile(vm, specs), (m) => (m.vm.image.url = 'https://other.test/image/')), {});
  assert.deepEqual([theirs.settings.share, theirs.noShare, await gets(theirs.id, '')], ['own', true, ['none', 'shares/own']]);
}

// Only the fields the page knows, and checked: no further shared folder (shares.js) comes with a file, whatever it holds,
// and a schedule of automatic snapshots (autosnap.js) is one of the page's or none.
{
  const { sharesOf } = await import('../../web/shares.js');
  const { scheduleOf } = await import('../../web/autosnap.js');
  const { ShareHost } = await import('../../web/share.js');
  root = new FakeDir();
  const folders = [{ name: 'work', kind: 'opfs', dir: 'mine', ro: false }, { name: 'docs', kind: 'pick', folder: crypto.randomUUID(), label: 'Secret', ro: true }];
  let vm = await createVm(imageOf);
  vm = await updateVm(vm.id, (v) => ({ ...v, shares: folders, autoSnapshots: { every: 'hour', keep: 5, since: 7 }, more: 'x' }));
  const specs = vmDisks(vm, imageOf.disks);
  await saveDisks({ disks: specs, place: placeOf(vm, imageOf.disks), meta: { id: 'one', created: 1000, imageId, devices: { share: 'opfs:share', disks: 1,
    shares: [{ name: 'work', id: 'opfs:mine', ro: false }, { name: 'docs', id: `pick:${folders[1].folder}`, ro: true }] } } });
  const settings = { ram: '512', net: 'none', share: 'opfs', shareDir: '', shareRo: '1', publish: '' };
  const file = await machineFile(vm, specs, { settings });
  // (What it says of the further ones is at most their names, in a snapshot.)
  await forged(file, (meta) => assert.deepEqual([meta.vm.shares, meta.vm.more, meta.vm.autoSnapshots, JSON.stringify(meta).includes('mine')], [undefined, undefined, { every: 'hour', keep: 5 }, false]));
  const before = Date.now();
  const KNOWN = ['format', 'id', 'name', 'image', 'disks', 'mac', 'settings', 'created', 'lastRun', 'noShare', 'autoSnapshots', 'at', 'source'];
  const taken = async (f, more = {}) => {
    const copy = await readVm((await importVm(f, more)).id);
    assert.deepEqual(Object.keys(copy).filter((k) => !KNOWN.includes(k)), []);
    assert.deepEqual([sharesOf(copy), copy.source], [[], 'file']);
    return copy;
  };
  const copy = await taken(file, { reach: true });
  assert.deepEqual([scheduleOf(copy).every, scheduleOf(copy).keep, copy.autoSnapshots.since >= before, copy.settings.shareRo], ['hour', 5, true, '1']);
  assert.equal((await taken(file)).settings.shareRo, '');
  for (const reach of [false, true]) {
    await taken(await forged(file, (meta) => Object.assign(meta.vm, { shares: folders, default: true, owner: '', source: '', more: 'x' })), { reach });
    await taken(await forged(file, (meta) => Object.assign(meta.vm.settings, { shares: folders })), { reach }).then((c) => assert.equal(c.settings.shares, undefined));
  }
  for (const [auto, want] of [[{ every: 'hour', keep: 1e9, since: 1e15, x: 1 }, ['hour', 3]], [{ every: 'day', keep: '2' }, ['day', 3]], [{ every: '1s', keep: 3 }, null],
    [{ every: 'toString', keep: 3 }, null], [{ every: ['hour'], keep: 2 }, null], ['hour', null], [7, null], [null, null], [undefined, null]]) {
    const { autoSnapshots } = await taken(await forged(file, (meta) => (meta.vm.autoSnapshots = auto)));
    if (!want) assert.equal(autoSnapshots, undefined, JSON.stringify(auto));
    else assert.ok(JSON.stringify([autoSnapshots.every, autoSnapshots.keep]) === JSON.stringify(want) && autoSnapshots.since >= before && autoSnapshots.since <= Date.now() && Object.keys(autoSnapshots).length === 3, JSON.stringify(auto));
  }
  // A folder that the visitor gives the new machine, of the same name and place, isn't the one the snapshot's guest had
  // files open in: the engine is told to end those.
  const [m] = await vmSnapshots(copy);
  assert.deepEqual(m.devices, { share: 'opfs:share', disks: 1, shares: [{ name: 'work' }, { name: 'docs' }] });
  const calls = [];
  const host = { main: {}, encoder: new TextEncoder(), folders: new Map([['work', { id: 'opfs:mine', readOnly: false }]]), vm: { unshare: (n) => calls.push(`-${n}`), share: (n) => calls.push(`+${n}`) } };
  assert.deepEqual(ShareHost.prototype.resumed.call(host, m.devices.shares, { imported: !!m.imported }), [{ name: 'work', other: true }, { name: 'docs', other: false }]);
  assert.deepEqual(calls, ['-work', '+work', '-docs']);
  // (None at all, or no word of them, stays what it was: main.js goes by it.)
  for (const [had, want] of [[null, null], [undefined, undefined], ['x', undefined], [[{ name: 5, id: 'opfs:mine' }, null, { name: 'a'.repeat(300) }], []]]) {
    const odd = await forged(file, (meta, parts) => {
      const [name, bytes] = [...parts].find(([n]) => /^meta/.test(n));
      const x = JSON.parse(bytes);
      x.devices.shares = had;
      parts.set(name, Buffer.from(JSON.stringify(x)));
    });
    assert.deepEqual((await vmSnapshots(await taken(odd)))[0].devices.shares, want);
  }
}

// A VM of a disk file: the file is in it, and the copy that is made of it has an id of its own, which its snapshots
// follow.
{
  for (const copied of [false, true]) {
    root = new FakeDir();
    handles.clear();
    const file = await fileAt(`e${copied}.img`, content);
    const id = newFileId();
    if (copied) {
      const reader = new DiskFile(file);
      await reader.opened;
      await reader.copy(id, () => {});
      reader.close();
    }
    const vm = await fileVm(file, id, copied ? { copy: true } : {}, 45 * FILE_CHUNK);
    await onFile(vm, copied ? null : file, (d) => d.write(FILE_CHUNK, [new Uint8Array(100).fill(0x99)]));
    const specs = vmDisks(vm, [await fileDisk(vm.disks[0], copied ? null : file)]);
    const imageOfFile = hex(await sha256(`image ${id}`));
    await saveDisks({ disks: specs, place: placeOf(vm, specs.map((d) => ({ ...d, id, size: expected.length }))), meta: { id: 'snap', created: 5, imageId: imageOfFile } });
    const machine = new Uint8Array(200).fill(7);
    machine.set(Buffer.from(imageOfFile, 'hex'), 72);
    const f = await SyncFiles.open(`wasm-vm/vms/${vm.id}/snapshots/snap`, ['machine']);
    f.write('machine', 0, machine);
    f.close();
    await updateMeta({ snapshots: `wasm-vm/vms/${vm.id}/snapshots` }, 'snap', (x) => ({ ...x, disksOnly: undefined }));
    const want = new Uint8Array(45 * FILE_CHUNK);
    want.set(expected);
    want.fill(0x99, FILE_CHUNK, FILE_CHUNK + 100);
    same((await exported(vm, 0, {}, specs)).bytes, want);
    const out = await machineFile(vm, specs, {});
    assert.ok(out.size < 100_000, `${out.size} bytes`); // (its zeros aren't in it, the rest compresses)
    const info = await readVmFile(out);
    assert.deepEqual([info.image, info.disks[0].base.file], [null, { name: file.name, size: content.length, lastModified: 1, copy: true }]);

    root = new FakeDir();
    handles.clear();
    const copy = await importVm(out, {});
    const mine = copy.disks[0].base.id;
    assert.deepEqual([copy.format, copy.image, mine === id, copy.disks[0].size, copy.source], [2, null, false, 45 * FILE_CHUNK, 'file']);
    await removeLostFiles();
    const theirs = vmDisks(copy, [await fileDisk(copy.disks[0])]);
    same((await exported(copy, 0, {}, theirs)).bytes, want);
    const [snap] = await vmSnapshots(copy);
    assert.ok(fitsDisks(copy, snap) && snap.disks[0].id === `${mine}+${45 * FILE_CHUNK}` && snap.disks[0].id === theirs[0].id);
    assert.equal(snap.imageId, hex(await sha256(`image ${mine}`)));
    same((await exported(copy, 0, { from: snap }, theirs)).bytes, want);
    machine.set(Buffer.from(snap.imageId, 'hex'), 72);
    assert.equal(files()[`wasm-vm/vms/${copy.id}/snapshots/snap/machine`], Buffer.from(machine).toString('hex'));
    // Nothing of a file that fails at its end, the copy neither.
    root = new FakeDir();
    await assert.rejects(importVm(out.slice(0, out.size - 1), {}), /truncated/);
    assert.deepEqual(files(), {});
    // The copy's chunks are in order, within the disk.
    for (const index of [40, 1]) await assert.rejects(importVm(await forged(out, (_, parts) => parts.get('base0').writeUInt32LE(index, 4)), {}), /disk 1's file/);
  }
}

// A machine without an image, to install a system on: blank disks and a CD; started from its disk once that's done.
{
  await oldPage();
  handles.clear();
  local.clear();
  const base = await cdBase(await fileAt('a.iso', iso));
  let vm = await createVm({ image: null, disks: [], blank: [BLANK], cds: [base], name: 'new' });
  assert.deepEqual([vm.format, vm.image, vm.disks.map((d) => [!!d.base.blank, !!d.readOnly])], [3, null, [[true, false], [false, true]]]);
  assert.equal(fileOfVm(vm), null);
  assert.deepEqual([vmDisks(vm, []).length, vmDisks(vm, [])[0].size], [2, BLANK]);
  const own = imageOfVm(vm);
  vm = await ejectCd(vm.id, 1);
  assert.equal(imageOfVm(vm), own);
  assert.ok(isFile(own));
  location = new URL(`http://page.test/console.html?vm=${vm.id}&ram=1024`);
  assert.equal(settingsOf(location).from, '');
  await rememberFrom(vm, 'disk');
  vm = await readVm(vm.id);
  assert.deepEqual([vm.settings.from, vm.settings.ram], ['disk', '1024']);
  location = new URL(`http://page.test/console.html?vm=${vm.id}`);
  applyRemembered(vm);
  assert.equal(location.searchParams.get('from'), 'disk');
  // Exported without the CD, and imported again: the same machine, its snapshot's image too.
  vm = await insertCd(vm.id, base);
  await assert.rejects(machineFile(await createVm({ image: null, disks: [], cds: [base], name: 'live' }), []), /no disk of its own/);
  const exported = await machineFile(vm, vmDisks(vm, []), { settings: settingsOfVm(vm) });
  assert.deepEqual((await readVmFile(exported)).disks.map((d) => d.base), [vm.disks[0].base]);
  const copy = await readVm((await importVm(exported, { reach: true })).id);
  assert.deepEqual([copy.format, copy.image, copy.disks.map((d) => d.base), imageOfVm(copy), copy.settings.from], [3, null, [vm.disks[0].base], own, 'disk']);
  await rememberFrom(vm, '');
  assert.deepEqual([(await readVm(vm.id)).settings.from ?? '', (await readVm(vm.id)).settings.ram], ['', '1024']);
}

console.log('ok: the VMs\' records, places, settings and states');
