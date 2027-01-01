// Changes to the disks of a VM (vms.js) that is off: a blank one more, one removed, one enlarged.
//
// A disk is only an entry of the record and an overlay (disk.js Overlay), so what counts is one write of
// the record: a page that closes before it leaves the VM as it was. An overlay that isn't there yet is
// made, and one that is smaller than its disk gets longer, when the machine starts. Only the CDs also change while the
// machine is open, in the page that has it (`setCds`).
//
// Snapshots are of the disks the machine had. One from before a disk was added resumes again once that disk
// is removed, one with a CD in the machine once that CD is in it again; those of a disk that is enlarged or
// removed have nothing left to go back to, and go with it (`snapshotsWith`: the page asks first). Nothing changes while the VM is open or suspended: a
// suspended machine is a snapshot too.
//
// An image's default VM has its overlay by content (`disks/<content id>`), where a page from before there
// were VMs would start one of another size over, and lose what it holds. So enlarging moves the files into
// the VM's own directory. The record says so first (the disk's `from`), and `finishMove` does it, or goes
// on with it after a page that closed: whoever opens the VM next, and the start page, call it.
import { exists, withLock } from './clone.js';
import { letCdGo } from './diskfile.js';
import { errorCode, opfsDirectory, opfsRemove } from './opfs.js';
import { removeSnapshot } from './snapshot.js';
import { MAX_DISKS, MAX_DISK_BYTES, ROOT, blankDisk, cdDisk, drivesOf, listVms, locked, readVm, removeLostFiles, sameDisk, snapshotsOf, suspendedAs, updateVm, vmLock, vmSnapshots, withDisks, write } from './vms.js';

const FILES = ['data', 'index']; // moved in this order: an index is never without its data
const PIECE = 4 << 20; // copied at a time

// VM `id`'s disks changed: `f(vm)` gives the new list.
async function change(id, f) {
  return withLock(vmLock(id), 'exclusive', 'the machine is open in a tab: close it first', async () => {
    const vm = await finishMove(id);
    if (!vm) throw new Error('this machine was deleted in another tab');
    if (suspendedAs(vm, await vmSnapshots(vm))) throw new Error('the machine is suspended: resume it and shut it down first');
    const disks = await f(vm);
    await updateVm(id, (r) => withDisks(r, disks));
    return finishMove(id);
  });
}

const checkSize = (size, chunkSize) => {
  if (!(size > 0 && size % chunkSize === 0 && size <= MAX_DISK_BYTES)) throw new Error(`a disk can't have ${size} bytes`);
};

// The snapshots of VM `vm` that have its disk `k`.
export const snapshotsWith = async (vm, k) => (await vmSnapshots(vm)).filter((m) => (m.disks ?? []).some((d) => sameDisk(d.id, vm.disks[k])));

// A blank disk of `size` bytes more, the guest's last but for CDs. All of these return the VM's new record.
export const addDisk = (id, size) => change(id, (vm) => {
  if (vm.disks.length >= MAX_DISKS) throw new Error(`a machine has at most ${MAX_DISKS} disks`);
  const disk = blankDisk(id, size);
  checkSize(size, disk.chunkSize);
  return [...vm.disks, disk];
});

// A CD image more, in the first empty CD drive: `base` { file, id, size } as cdDisk's (its file is kept: diskfile.js
// keepCd).
export const insertCd = (id, base) => change(id, (vm) => {
  if (vm.disks.length >= MAX_DISKS) throw new Error(`a machine has at most ${MAX_DISKS} disks`);
  if (vm.disks.some((d) => d.base?.id === base.id)) throw new Error('it\'s in the machine already');
  return [...vm.disks, cdDisk(id, base, drivesOf(vm).free)];
});

// The CDs of VM `id`, which this page has open, are `cds` now ([{ base, drive }]), while it runs or is off (cddrive.js).
// Returns its new record. What isn't in any machine any more is let go of.
export async function setCds(id, cds) {
  const before = await readVm(id);
  const vm = await updateVm(id, (r) => withDisks(r, [...r.disks.filter((d) => !d.readOnly), ...cds.map(({ base, drive }) => cdDisk(id, base, drive))]));
  for (const { base } of before?.disks.filter((d) => d.readOnly) ?? []) if (!cds.some((c) => c.base.id === base.id)) await letCdGo(base.id);
  await removeLostFiles().catch((e) => console.warn(`vms: ${e.message}`));
  return vm;
}

// CD image `k` out of the machine.
export async function ejectCd(id, k) {
  let gone;
  const vm = await change(id, (vm) => {
    gone = vm.disks[k];
    if (!gone?.readOnly) throw new Error('only a CD/DVD image can be ejected');
    return vm.disks.toSpliced(k, 1);
  });
  await letCdGo(gone.base.id);
  await removeLostFiles().catch((e) => console.warn(`vms: ${e.message}`));
  return vm;
}

// Disk `k` (a blank one: the image's stay) and what's on it removed.
export async function removeDisk(id, k) {
  let gone;
  const vm = await change(id, async (vm) => {
    gone = vm.disks[k];
    if (!gone?.base?.blank) throw new Error('only a disk that was added can be removed');
    for (const m of await snapshotsWith(vm, k)) await removeSnapshot(m.id, snapshotsOf(vm));
    return vm.disks.toSpliced(k, 1);
  });
  await opfsRemove(`${ROOT}/${gone.store}`);
  return vm;
}

// Disk `k` enlarged to `size` bytes: the rest reads as zeros.
export const enlargeDisk = (id, k, size) => change(id, async (vm) => {
  const d = vm.disks[k];
  if (!d) throw new Error('there is no such disk');
  if (d.readOnly) throw new Error('a CD/DVD image can\'t be enlarged');
  checkSize(size, d.chunkSize);
  if (size <= d.size) throw new Error('a disk can only get bigger');
  // (What's under the overlay keeps its size: the start page can't ask a pulled image for it.)
  const next = { ...d, size, ...(d.base.blank ? {} : { base: { ...d.base, size: d.base.size ?? d.size } }) };
  if (d.store.startsWith('disks/')) {
    Object.assign(next, { store: `vms/${id}/disks/${k}`, from: d.store });
    await movable(d.store, await sharedStore(id, d.store));
  }
  for (const m of await snapshotsWith(vm, k)) await removeSnapshot(m.id, snapshotsOf(vm));
  return vm.disks.with(k, next);
});

// Whether another VM has the overlay `store` too (two images' default VMs may have a disk in common).
const sharedStore = async (id, store) => (await listVms()).some((r) => r.id !== id && r.disks.some((d) => d.store === store || d.from === store));

// The files of overlay `store` that are there (their handles).
async function filesOf(store) {
  const out = [];
  for (const name of FILES) {
    if (await exists(`${ROOT}/${store}/${name}`)) out.push(await (await opfsDirectory(`${ROOT}/${store}`, false)).getFileHandle(name));
  }
  return out;
}

// Keeps file `h` from being opened for writing until the stream it gives is aborted.
const hold = (h) => h.createWritable().catch((e) => {
  throw errorCode(e) === 'EBUSY' ? new Error('another tab still uses its disk: close that tab first') : e;
});

// Throws if the files of overlay `store` can't be moved: another tab has them open (a page from before there
// were VMs holds no lock), or they have to be copied and the room doesn't suffice.
async function movable(store, shared) {
  let bytes = 0;
  for (const h of await filesOf(store)) {
    await (await hold(h)).abort();
    if (shared || !h.move) bytes += (await h.getFile()).size;
  }
  const { quota, usage } = (await navigator.storage.estimate?.()) ?? {};
  if (bytes > 0 && quota - usage < bytes) throw new Error(`enlarging this disk needs ${Math.ceil(bytes / 1e6)} MB more in this browser's storage: delete a machine or a snapshot first`);
}

// Moves the overlays of VM `id` whose record says they're still elsewhere (above). Returns the record,
// null if there's no such VM.
export async function finishMove(id) {
  const now = await readVm(id);
  if (!now?.disks.some((d) => d.from)) return now;
  return locked(async () => {
    const vm = await readVm(id);
    if (!vm) return null;
    for (const d of vm.disks) {
      if (!d.from) continue;
      const from = await filesOf(d.from);
      const to = await opfsDirectory(`${ROOT}/${d.store}`);
      const shared = await sharedStore(id, d.from);
      // (Copies are made all over again after a page that closed: what they're of may have changed.)
      if (shared || from.some((h) => !h.move)) await copyFiles(from, to);
      else for (const h of from) await h.move(to, h.name);
      if (!shared) await opfsRemove(`${ROOT}/${d.from}`);
    }
    return write({ ...vm, disks: vm.disks.map(({ from: _, ...d }) => d) });
  });
}

// Copies the files `from` into directory `to`, while no tab writes to them.
async function copyFiles(from, to) {
  const holds = [];
  try {
    for (const h of from) holds.push(await hold(h));
    for (const h of from) {
      const file = await h.getFile();
      const out = await (await to.getFileHandle(h.name, { create: true })).createWritable();
      try {
        for (let at = 0; at < file.size; at += PIECE) await out.write(new Uint8Array(await file.slice(at, at + PIECE).arrayBuffer()));
        await out.close();
      } catch (e) {
        await out.abort().catch(() => {});
        throw e;
      }
    }
  } finally {
    for (const w of holds) await w.abort().catch(() => {});
  }
}

// The same for every VM: what a page that closed left.
export async function finishMoves() {
  for (const vm of await listVms()) if (vm.disks.some((d) => d.from)) await finishMove(vm.id).catch((e) => console.warn(`vms: moving the disk of ${vm.id}: ${e.message}`));
}
