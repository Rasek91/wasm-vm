// Clones of VMs (vms.js), for the start page: a machine of its own with a copy of what another one
// wrote to its disks, as they are now or as one of its snapshots has them, and with its snapshots if
// asked. The image under them stays shared, so a clone takes only the room of the writes.
//
// Of a disk's overlay (disk.js Overlay) only the slots in use are copied, one after the other, with a
// new index for them (and for the snapshots', whose tables point into the overlay) under a new
// instance. The copy has its own MAC address; the VM generation ID and the kernel's random numbers are
// new at every boot and resume anyway (worker.js). What the guest keeps on its disk is the same in both:
// its host name, its SSH host keys, /etc/machine-id.
//
// Nobody writes to the disks meanwhile: the VM must be open nowhere (its lock, and the overlays' index
// files, which a page from before there were VMs has open without one). Of a snapshot also while the VM
// runs: its slots stay as they are (compaction, which moves slots, waits: snapshot.js overlaysStay).
//
// The record is written last. Until then the clone's directory has a file `copying`, and its page
// holds the clone's lock: such a directory without the lock is what a closed or crashed page left, which
// `removeHalfCopies` removes.
import { INDEX_HEADER, ZERO, indexHeader, readIndexHeader } from './disk.js';
import { errorCode, opfsDirectory, opfsRemove } from './opfs.js';
import { fileOf, hex, overlaysStay, stableReader } from './snapshot.js';
import { pathFrom, sourceOf } from './snaptree.js';
import { ROOT, VMS, fitsDisks, leftOffAs, locked, newMac, readVm, snapshotsOf, storesOfVm, stored, suspendedAs, vmLock, vmSnapshots, write } from './vms.js';

export const COPYING = 'copying';
const PIECE = 4 << 20; // copied at a time
const SPARE = 4 << 20; // left free, for the record and what the browser itself needs

const bytesText = (n) => `${Math.ceil(n / 1e6).toLocaleString()} MB`;

// Throws if the browser hasn't `bytes` more for this site (`what` needs them).
export async function checkRoom(bytes, what) {
  const { quota, usage } = (await navigator.storage.estimate?.()) ?? {};
  if (quota - usage < bytes + SPARE) {
    throw new Error(`${what} needs ${bytesText(bytes)}, and the browser has ${bytesText(Math.max(0, quota - usage))} left for this site: delete a machine or a snapshot first`);
  }
}

// Runs `f` with lock `name`, if it's free now; else throws `why`.
export function withLock(name, mode, why, f) {
  const locks = globalThis.navigator?.locks;
  if (!locks) return f();
  return locks.request(name, { mode, ifAvailable: true }, (lock) => {
    if (!lock) throw new Error(why);
    return f();
  });
}

// Whether the file `path` is there.
export async function exists(path) {
  try {
    await fileOf(path);
    return true;
  } catch (e) {
    if (errorCode(e) === 'ENOENT') return false;
    throw e;
  }
}

// Removes what clones that were cut off left.
export async function removeHalfCopies() {
  let dir;
  try {
    dir = await opfsDirectory(VMS, false);
  } catch {
    return;
  }
  const ids = [];
  for await (const [id, h] of dir.entries()) if (h.kind === 'directory' && (await exists(`${VMS}/${id}/${COPYING}`))) ids.push(id);
  for (const id of ids) {
    await withLock(vmLock(id), 'exclusive', 'being copied', async () => {
      // (With a record it's whole.)
      await opfsRemove((await stored(id)) ? `${VMS}/${id}/${COPYING}` : `${VMS}/${id}`);
    }).catch(() => {});
  }
}

// Which snapshots of VM `vm` (`all`: its vmSnapshots) a clone can start from: those whose disk writes
// are in its overlays (an import's are once it was resumed, check mode's never), and which have the disks
// it has now.
export const cloneable = (vm, all) => all.filter((m) => !m.check && m.disks?.length > 0 && fitsDisks(vm, m) && m.disks.every((d) => !d.pending));

const table = async (path, nChunks) => {
  const bytes = new Uint8Array(await (await fileOf(path)).arrayBuffer());
  if (bytes.length !== 4 * nChunks) throw new Error(`${path} is damaged`);
  return new Uint32Array(bytes.buffer);
};

// What to copy of disk `k` of `vm`: null if nothing was written, else { read (the data file's bytes),
// chunkSize, used (the slots, in order), live (the clone's table), index (its index file, with that), tables
// (snapshot id -> its table, for the clone), instance (the clone's) }.
export async function planDisk(vm, k, from, snapshots) {
  const store = storesOfVm(vm)[k];
  const { size, chunkSize } = vm.disks[k];
  const nChunks = size / chunkSize;
  if (!(await exists(`${store}/index`))) {
    if (from) throw new Error('the snapshot\'s disk isn\'t there any more');
    return null;
  }
  const readIndex = stableReader(`${store}/index`);
  const header = readIndexHeader(await readIndex(0, INDEX_HEADER));
  // (An index that doesn't fit is an empty file, or damaged: the VM would start it over.)
  // (A smaller one is of before the disk was enlarged: the VM didn't run since.)
  if (header?.chunkSize !== chunkSize || header.nChunks > nChunks) {
    if (from) throw new Error('the snapshot\'s disk isn\'t there any more');
    return null;
  }
  const tableOf = async (m) => {
    if (m.disks[k].instance !== header.instance) throw new Error(`the disk was reset since snapshot ${m.id} was taken`);
    return table(`${snapshotsOf(vm)}/${m.id}/disk${k}`, nChunks);
  };
  const live = from ? await tableOf(from) : new Uint32Array(nChunks);
  if (!from) live.set(new Uint32Array((await readIndex(INDEX_HEADER, 4 * header.nChunks)).buffer));
  const tables = new Map();
  for (const m of snapshots) if (!m.disks[k].pending) tables.set(m.id, await tableOf(m));
  // The slots any of them points to, numbered anew: the snapshots' first (the index's `frozen`), each
  // group in the data file's order (so they're read in long runs).
  const places = new Uint32Array(header.nSlots + 1);
  const used = [];
  const take = (slots) => {
    if (slots.some((s) => s > header.nSlots && s !== ZERO)) throw new Error('the disk overlay\'s index is damaged');
    for (const s of slots.filter((s) => s !== 0 && s !== ZERO).sort()) if (places[s] === 0) places[s] = used.push(s - 1);
  };
  for (const slots of tables.values()) take(slots);
  const frozen = used.length;
  take(live);
  for (const slots of [...tables.values(), live]) for (const [i, s] of slots.entries()) if (s !== ZERO) slots[i] = places[s];
  const instance = hex(crypto.getRandomValues(new Uint8Array(16)));
  const index = new Blob([indexHeader({ chunkSize, nChunks, nSlots: used.length, frozen, instance }), live]);
  return { read: stableReader(`${store}/data`), chunkSize, used, live, index, tables, instance };
}

// The index files of VM `vm`'s overlays, open so that no worker opens them, until each is aborted.
export async function holdDisks(vm) {
  const holds = [];
  try {
    for (const store of storesOfVm(vm)) {
      if (!(await exists(`${store}/index`))) continue;
      const handle = await (await opfsDirectory(store, false)).getFileHandle('index');
      holds.push(await handle.createWritable());
    }
  } catch (e) {
    for (const h of holds) await h.abort().catch(() => {});
    throw errorCode(e) === 'EBUSY' ? new Error('another tab still uses its disk: close that tab first') : e;
  }
  return holds;
}

// The snapshots that go along with VM `vm`'s disks as they are now. (Those of a disk that was reset since, or
// of other disks, can't be resumed: they stay behind.) `cds`: whether the CD images in it go along too; without
// them, a snapshot fits with whatever CDs it had, and a state that the machine stopped in with one is only a
// snapshot: it goes on once that file is inserted.
export async function snapshotsAlong(vm, { cds = true } = {}) {
  const instances = await Promise.all(storesOfVm(vm).map(async (store) => ((await exists(`${store}/index`)) ?
    readIndexHeader(await stableReader(`${store}/index`)(0, INDEX_HEADER))?.instance : null)));
  const all = await vmSnapshots(vm);
  const state = suspendedAs(vm, all) ?? leftOffAs(vm, all);
  // (The copy hasn't run yet, so nothing would say that a state from before the VM ran on isn't its state.)
  const own = ({ disks }) => ({ disks: (disks ?? []).filter((d) => !d.readOnly) });
  return all.filter((m) => (cds ? fitsDisks(vm, m) : fitsDisks(own(vm), own(m))) && m.disks.every((d, k) => d.pending || d.readOnly || d.instance === instances[k]))
    .map((m) => (m === state && (cds || !m.disks.some((d) => d.readOnly)) ? m : { ...m, suspended: undefined, auto: undefined }));
}

// Makes a clone of VM `id` named `name`, with `settings` (settings.js), and returns its record. `from`: one of
// its snapshots (`cloneable`), whose disks it gets, instead of what they are now; `snapshots`: with its
// snapshots too. `say(share)` hears how far it is (0 to 1), `signal` (an AbortSignal) stops it. Throws,
// and leaves nothing behind, if the VM is open (but for `from`), the room doesn't suffice, or it's stopped.
export async function cloneVm(id, { name, settings = null, from = null, snapshots = false, say = () => {}, signal = null }) {
  await removeHalfCopies();
  const vm = await readVm(id);
  if (!vm) throw new Error('this machine was deleted in another tab');
  if (vm.disks.some((d) => d.from)) throw new Error('its disk is being enlarged: reload the page'); // (vmdisks.js)
  const cloneId = crypto.randomUUID();
  const { default: _, ...rest } = vm;
  const record = { ...rest, id: cloneId, name, disks: vm.disks.map((d, k) => ({ ...d, store: `vms/${cloneId}/disks/${k}` })), mac: newMac(), settings,
    created: Date.now(), lastRun: null, source: sourceOf(from ?? vm, await vmSnapshots(vm)), ...(from ? { at: pathFrom(from) } : {}) };
  const run = () => withLock(vmLock(cloneId), 'exclusive', 'being copied', () => copy(vm, record, { from, snapshots: snapshots && !from, say, signal }));
  return withLock(vmLock(id), from ? 'shared' : 'exclusive', 'the machine is open in a tab: close it first', () => (from ? overlaysStay(run) : run()));
}

async function copy(vm, record, { from, snapshots, say, signal }) {
  const home = `${VMS}/${record.id}`;
  let holds = [];
  let out = null; // the file being written
  try {
    if (!from) holds = await holdDisks(vm);
    const metas = snapshots ? await snapshotsAlong(vm) : [];
    const disks = [];
    for (const k of vm.disks.keys()) disks.push(vm.disks[k].readOnly ? null : await planDisk(vm, k, from, metas));
    // Every file to write: [path, bytes, how to read them].
    const files = [];
    const blob = (path, b) => files.push([path, b.size, async (at, n) => new Uint8Array(await b.slice(at, at + n).arrayBuffer())]);
    for (const [k, d] of disks.entries()) {
      if (!d) continue;
      // (Runs of slots that follow each other at once.)
      const { chunkSize, used, read } = d;
      files.push([`disks/${k}/data`, used.length * chunkSize, async (at, n) => {
        const first = Math.floor(at / chunkSize);
        let run = 1;
        while (run * chunkSize < n && used[first + run] === used[first] + run) run++;
        const skip = at % chunkSize;
        return read(used[first] * chunkSize + skip, Math.min(n, run * chunkSize - skip));
      }]);
      blob(`disks/${k}/index`, d.index);
    }
    for (const m of metas) {
      const dir = `snapshots/${m.id}`;
      if (!m.disksOnly) blob(`${dir}/machine`, await fileOf(`${snapshotsOf(vm)}/${m.id}/machine`));
      for (const [k, d] of m.disks.entries()) {
        if (d.readOnly) continue; // (A CD image: the clone has the same file.)
        blob(`${dir}/disk${k}`, new Blob(d.pending ? [] : [disks[k].tables.get(m.id)]));
        if (d.pending) blob(`${dir}/import${k}`, await fileOf(`${snapshotsOf(vm)}/${m.id}/import${k}`));
      }
      blob(`${dir}/meta.json`, new Blob([JSON.stringify({ ...m, disks: m.disks.map((d, k) => (d.pending || d.readOnly ? d : { ...d, instance: disks[k].instance })) })]));
    }
    const total = files.reduce((sum, [, size]) => sum + size, 0);
    await checkRoom(total, 'the copy');

    await (await opfsDirectory(home)).getFileHandle(COPYING, { create: true });
    let done = 0;
    for (const [path, size, read] of files) {
      const names = path.split('/');
      const file = names.pop();
      out = await (await (await opfsDirectory(`${home}/${names.join('/')}`)).getFileHandle(file, { create: true })).createWritable();
      for (let at = 0; at < size;) {
        signal?.throwIfAborted();
        const bytes = await read(at, Math.min(PIECE, size - at));
        if (bytes.length === 0) throw new Error(`${path} got shorter while it was copied`);
        await out.write(bytes);
        at += bytes.length;
        done += bytes.length;
        say(done / total);
      }
      await out.close();
      out = null;
    }
    signal?.throwIfAborted();
    await locked(() => write(record));
    await opfsRemove(`${home}/${COPYING}`).catch(() => {});
    return record;
  } catch (e) {
    await out?.abort().catch(() => {});
    await opfsRemove(home).catch(() => {});
    throw errorCode(e) === 'ENOSPC' ? new Error('the browser\'s storage is full: nothing was copied') : e;
  } finally {
    for (const h of holds) await h.abort().catch(() => {});
  }
}
