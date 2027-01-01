// The virtual machines: a record per VM, and where its data is. One image can have several VMs,
// each with its own disk writes, snapshots and settings; the image's chunks stay shared.
//
// OPFS layout (all under wasm-vm/):
//   vms/<id>/vm.json                  the record, <id> a UUID
//   vms/<id>/disks/<n>/index, data    disk n's overlay (disk.js Overlay)
//   vms/<id>/snapshots/<snapshot id>/ its snapshots (snapshot.js)
//   vms/<id>/copying                  while it's made as a clone (clone.js)
// but for an image's default VM, the one ?image= (or #oci=) opens, whose data is where it was
// before there were VMs:
//   disks/<content id>/index, data    its disks' overlays, by the disks' content (snapshot.js diskId)
//   snapshots/<snapshot id>/          its snapshots, those of the image (meta.json's imageId)
//   localStorage wasm-vm-settings     its settings, by the image's URL (settings.js; an #oci= VM's
//                                     are in the record)
// That's for the page's own images only: those by content are given to any image with the same
// disks, and one from another site may only claim them (the demo's vm.json is public) to read and
// change the visitor's machine with a kernel of its own. So what the URL has from another origin
// (trust.js ownerOf) gets a default VM of its own per origin, in vms/<id>/ like any other VM, with the
// origin in its id. What such an image left in disks/ and snapshots/ before can't be told from the
// site's own, so it stays there and isn't given to it.
//
// The migration of what an older page left is therefore only a new record (openDefault): no data
// moves, so it needs no room and nothing can be lost or doubled by a page that closes, crashes or
// runs out of storage in the middle of it. The default VM's id is made from its disks' content, so
// two tabs that open an image at once make the same VM, and without a record (it couldn't be
// written) the VM is the same one, only not listed. And a tab that still runs a version of the page
// from before VMs, or a site that goes back to one, has the same machine for ?image= in the same
// files: the same handles lock them, its #reset and its compaction see every snapshot they have to
// (moved ones would lose their chunks to it). It doesn't see the other VMs, so it can't harm them.
//
// The record: {
//   format           1, 2 for a VM without an image (a page that knows no such VM expects one), 3 for one
//                    that has no disk file either (it would take the site's image for its own).
//                    This page leaves the VM of a higher one than it knows alone, says so, and
//                    keeps the fields it doesn't know when it rewrites a record. (A change that an
//                    older page would do harm with needs a new format, a new field that it may
//                    ignore doesn't: a missing one means what this version does.)
//   id, name
//   default          true for an image's default VM
//   owner            a default VM's other origins (trust.js ownerOf), if it has any
//   image            { url (as ?image= has it, '' the site's own), id (the SHA-256 of its vm.json,
//                    snapshots' imageId; the last one seen), oci: the fragment's parameters that
//                    name an #oci= image, { oci, cmd, ... } }; null: a VM of a disk file, or of blank
//                    disks, whose system is installed from a CD image
//   disks            in the order of the guest's /dev/vda, vdb, ...: { store (its overlay's
//                    directory under wasm-vm/), base: what's under the overlay, size (bytes),
//                    chunkSize }. First the image's: base { image: k (the image's disk k), id (its
//                    content id), size (the image's disk's, once this one was enlarged) }, its
//                    size or more, the rest reading as zeros (not in
//                    disks/<content id>, where an older page would start that overlay over). The
//                    content id is the check that the image's disk is still the one the overlay
//                    was written over. Or a disk file of the visitor's (diskfile.js): base { file:
//                    what it is, id (a random one), size (of the disk in it) }. Then blank ones
//                    (vmdisks.js): base { blank: true, id (a random one) }, serial (its serial
//                    number; the others have fixed ones, vmDisks). `from`: the overlay's files are
//                    on their way from that store. Then CD and DVD images (cdDisk): `readOnly`, base
//                    { file, id, size } as a disk file's, `drive`: the CD drive it's in, 0 for the
//                    guest's /dev/sr0 (one from before there were any: `drivesOf`). They have no overlay
//                    (there's never anything in `store`) and no chunkSize. (Format 1 with these too: the pages from
//                    before them refuse to run such a VM, by the base, the size or the chunkSize,
//                    and list it.)
//   drives           how many CD drives it has, if there's no CD in the last ones; none: no more than
//                    its CDs need. (One that had a CD keeps its drive.)
//   mac              the network card's MAC address, a created VM's own; none: vm.js's default
//   shares           the shared folders besides the settings' one (shares.js), none: none. (An older
//                    page runs the VM without them.)
//   settings         the settings last applied (settings.js), null: none
//   autoSnapshots    { every, keep, since }: the automatic snapshots (autosnap.js), null or none: off
//   created, lastRun (epoch ms; null: never): a suspended VM's state is a snapshot newer than lastRun
//                    (`suspendedAs`), so a page that knows nothing of it ends it by running the VM
//   display          the display it had from its image (vm.json's) when it last ran, if it had one (`displayOf`)
//   at               the snapshot its present state comes from, the one that one came from, and so on: their ids
//                    (snaptree.js; one from before that has none)
//   source           where that state was imported from, if it was (snaptree.js sourceOf)
//   noShare          true: made of a machine's file (export.js) without the visitor's yes to their shared folder. A page
//                    whose URL names none gives it none (share.js defaultShare, settings.js settingsOf)
// }
// What's to come needs a page that knows it: `placeOf` refuses a `base` it doesn't. (A VM generation ID isn't
// kept: every boot and every resume gets a new one, worker.js.)
//
// Locks (Web Locks): 'wasm-vm vms' while a record is read, changed and written; 'wasm-vm vm <id>'
// held shared by every page that has the VM open (removeVm and a clone of its disk refuse then), and 'wasm-vm running <id>'
// by those where it's powered on (for the start page's list, `vmState`). Which of two tabs has the
// disks is decided by their files (opfs.js SyncFiles), so the second one keeps its writes in memory.
import { phone } from './device.js';
import { FILES, FILE_CHUNK, dropFile, fileIds, fileLock } from './diskfile.js';
import { errorCode, opfsDirectory, opfsRemove, usage } from './opfs.js';
import { pathFrom, pathOf, sourceOf } from './snaptree.js';
import { DISKS, SNAPSHOTS, hex, listSnapshots, removeSnapshot, sha256 } from './snapshot.js';

export const ROOT = 'wasm-vm';
export const VMS = `${ROOT}/vms`;
const FORMAT = 3; // the highest this page knows
const RECORDS_LOCK = 'wasm-vm vms';
const LOCK_MS = 5000;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

// A record this version of the page has to leave alone.
class NewerError extends Error {}

export const vmLock = (id) => `wasm-vm vm ${id}`;
const runningLock = (id) => `wasm-vm running ${id}`;

// Runs `f` with the records to itself (every tab of the origin).
export function locked(f) {
  const locks = globalThis.navigator?.locks;
  return locks ? locks.request(RECORDS_LOCK, { signal: AbortSignal.timeout(LOCK_MS) }, f) : f();
}

// VM `id`'s record as it is, of any format; null if there's none (or only the empty file of one
// whose writing was interrupted). Throws if it's damaged.
export async function stored(id) {
  let text;
  try {
    const dir = await opfsDirectory(`${VMS}/${id}`, false);
    text = await (await (await dir.getFileHandle('vm.json')).getFile()).text();
  } catch (e) {
    if (errorCode(e) === 'ENOENT') return null;
    throw e;
  }
  if (text === '') return null;
  let r = null;
  try {
    r = JSON.parse(text);
  } catch {
    // (below)
  }
  if (r?.id !== id || !(r.format >= 1)) throw new Error(`the record of VM ${id} is damaged`);
  return r;
}

// VM `id`'s record, null if there's none. Throws if this page can't use it.
export async function readVm(id) {
  if (!UUID.test(id)) throw new Error(`${id} isn't the id of a VM`);
  const r = await stored(id);
  if (r && r.format > FORMAT) throw new NewerError(`VM "${r.name}" was saved by a newer version of this page: reload the page to get that version`);
  return r;
}

// Writes a record: the browser puts the new file in the old one's place once it's whole.
export async function write(record) {
  const dir = await opfsDirectory(`${VMS}/${record.id}`);
  const w = await (await dir.getFileHandle('vm.json', { create: true })).createWritable();
  try {
    await w.write(new TextEncoder().encode(JSON.stringify(record)));
  } catch (e) {
    await w.abort().catch(() => {});
    throw e;
  }
  await w.close();
  return record;
}

// The records of every VM, of any format. One that can't be read is left out (`all`: that throws).
async function records({ all = false } = {}) {
  let dir;
  try {
    dir = await opfsDirectory(VMS, false);
  } catch (e) {
    if (all && errorCode(e) !== 'ENOENT') throw e;
    return [];
  }
  const out = [];
  for await (const [id, h] of dir.entries()) {
    if (h.kind !== 'directory' || !UUID.test(id)) continue;
    try {
      const r = await stored(id);
      if (r) out.push(r);
    } catch (e) {
      if (all) throw e;
      console.warn(`vms: ${e.message}`);
    }
  }
  return out;
}

// Every VM's record, for who removes what none has: null if a newer page's is among them (it may have it
// somewhere else), and it throws if one can't be read.
export async function allRecords() {
  const all = await records({ all: true });
  return all.some((r) => r.format > FORMAT) ? null : all;
}

// The VMs this page can use: their records, the one run last first.
export async function listVms() {
  const at = (r) => r.lastRun ?? r.created;
  return (await records()).filter((r) => r.format <= FORMAT).sort((a, b) => at(b) - at(a) || (a.id < b.id ? -1 : 1));
}

// Changes VM `id`'s record: `change(record)` gives the new one. Returns it, null if there's no
// such VM.
export function updateVm(id, change) {
  return locked(async () => {
    const r = await readVm(id);
    return r && write({ ...change(r), format: r.format, id });
  });
}

// VM `id`'s present state comes from snapshot `m` (its meta.json) from now on: that was taken, or it went back to it.
export const cameFrom = (id, m) => updateVm(id, (r) => ({ ...r, at: pathFrom(m), source: sourceOf(m) }));

// The path (snaptree.js) of the state VM `vm` is in, with snapshots `list`: a suspended one's is its snapshot.
export function pathOfVm(vm, list) {
  const state = suspendedAs(vm, list);
  return state ? pathFrom(state) : pathOf({ parents: vm.at });
}

// Whether the disks of VM `vm`, which is off, are as one of `list` has them: taken since its last start.
export const savedDisks = (vm, list) => list.some((m) => m.disksOnly && !m.imported && m.created >= (vm.lastRun ?? 0) && fitsDisks(vm, m));

// Whether VM `r`'s data is where it was before there were VMs, by content.
const byContent = (r) => !!r.default && !r.owner;

// A record's disks for an image's: `disks` are vm.json's, with their content ids (`id`), `store(k,
// id)` says where disk k's overlay is; or a disk file's (diskfile.js fileDisk), `of` what its `base` keeps
// of the file.
const disksOf = (disks, store) => disks.map((d, k) => ({ store: store(k, d.id), base: d.of ? { file: d.of, id: d.id, size: d.size } : { image: k, id: d.id }, size: d.size, chunkSize: d.chunk_size }));

// The id of the default VM of `owner`'s (trust.js ownerOf) image with these disks: a UUID (version 8) from
// their content ids, so an image whose kernel changed keeps its VM, as it kept its overlays; for an
// image without disks, from the image's own id.
export async function defaultId(imageId, disks, owner = '') {
  const b = await sha256(`wasm-vm default VM${owner && ` of ${owner}`}: ${disks.length > 0 ? `disks ${disks.map((d) => d.id).join(' ')}` : `image ${imageId}`}`);
  return uuidOf(b);
}

// A UUID (version 8) of a hash.
function uuidOf(b) {
  b[6] = (b[6] & 0x0f) | 0x80;
  b[8] = (b[8] & 0x3f) | 0x80;
  return hex(b.subarray(0, 16)).replace(/^(.{8})(.{4})(.{4})(.{4})/, '$1-$2-$3-$4-');
}

// The record of the default VM of an image, as it's made.
async function defaultVm({ image, disks, name, owner = '' }) {
  const id = await defaultId(image.id, disks, owner);
  return { format: 1, id, name, default: true, ...(owner ? { owner } : {}), image,
    disks: disksOf(disks, owner ? (k) => `vms/${id}/disks/${k}` : (k, d) => `disks/${d}`), settings: null, created: Date.now(), lastRun: null };
}

// Where the data of an image's default VM is (placeOf), whether it was opened yet or not.
export async function defaultPlace(of) {
  const vm = await defaultVm(of);
  return { snapshots: snapshotsOf(vm), disks: storesOfVm(vm) };
}

// The default VM of an image: its record, made the first time, with whatever overlays and
// snapshots of the image an older page left as its data (not another origin's: above). If it can't
// be written the VM works without (`unsaved`). `image`: { url, id, oci }, `disks`: as disksOf's,
// `owner`: trust.js ownerOf's.
export async function openDefault({ image, disks, name, owner = '' }) {
  const made = await defaultVm({ image, disks, name, owner });
  const { id } = made;
  const same = (r) => r.image.url === image.url && r.image.id === image.id && JSON.stringify(r.image.oci) === JSON.stringify(image.oci);
  let here = null;
  try {
    here = await readVm(id);
    if (here && same(here)) return here;
    return await locked(async () => {
      // (Where the image was found this time, for ?vm=: another copy of it, or a new kernel.)
      const r = await readVm(id);
      return write(r ? { ...r, ...(r.lastRun && !r.display && r.image.id !== image.id ? { display: FORMER_DISPLAY } : {}), image: { ...r.image, ...image } } : made);
    });
  } catch (e) {
    if (e instanceof NewerError) throw e;
    console.warn(`vms: the record of this VM isn't saved (its disks and snapshots are): ${e.message}`);
    return here ? { ...here, image: { ...here.image, ...image } } : { ...made, unsaved: true };
  }
}

// The display VM `vm` (null: a new one) has from its image: `own` is vm.json's "display", or null, `imageId`
// the image's id. An `auto` there is for new machines: one that ran keeps the display it had (`display`
// in its record), and before that was recorded the site's desktop image had 1, so an image that changed
// since counts as one with that. On a phone a new one gets 1024x768, shown whole: windows and panels
// don't fit into a desktop as narrow as the phone, and it would change size with every turn of it.
const FORMER_DISPLAY = '1';
export function displayOf(vm, own, imageId, onPhone = phone()) {
  if (own !== 'auto') return own;
  if (vm?.display) return vm.display;
  if (!vm?.lastRun) return onPhone ? '1' : own;
  return vm.image?.id === imageId ? own : FORMER_DISPLAY;
}

// A MAC address for a VM's network card: random, under QEMU's prefix, as the default one is.
export const newMac = () => `52:54:00${Array.from(crypto.getRandomValues(new Uint8Array(3)), (b) => `:${b.toString(16).padStart(2, '0')}`).join('')}`;

// A new VM of an image, with nothing written yet (`image`, `disks`: as openDefault's), or of a disk file
// (`image`: null, `disks`: fileDisk's), or of neither (`disks`: none). `size`: its first disk's, in bytes, if it's to be bigger than
// that one's; `blank`: the sizes of blank ones after them; `cds`: the CD images after those (cdDisk's).
export async function createVm({ image, disks, name, settings = null, size = null, blank = [], cds = [] }) {
  const id = crypto.randomUUID();
  const mine = disksOf(disks, (k) => `vms/${id}/disks/${k}`);
  if (size !== null) {
    if (!(size >= mine[0]?.size && size % mine[0].chunkSize === 0)) throw new Error(`the disk can't have ${size} bytes`);
    mine[0].size = size;
  }
  if (mine.length + blank.length + cds.length > MAX_DISKS) throw new Error(`a machine has at most ${MAX_DISKS} disks`);
  mine.push(...blank.map((n) => blankDisk(id, n)), ...cds.map((base, k) => cdDisk(id, base, k)));
  return locked(() => write({ format: image ? 1 : disks.length > 0 ? 2 : 3, id, name, image, disks: mine, mac: newMac(), settings, created: Date.now(), lastRun: null }));
}

// The most disks a machine has (the engine's max_disks), and the biggest one this page makes.
export const MAX_DISKS = 4;
export const MAX_DISK_BYTES = 64 * 2 ** 30;
const BLANK_CHUNK = 128 << 10;

// A blank disk of `size` bytes for VM `id`'s record. (A store and a serial number that no other disk of the
// VM had: a removed one's files may still be there, and the guest may know it by its number.)
export function blankDisk(id, size) {
  const name = crypto.randomUUID().replaceAll('-', '');
  return { store: `vms/${id}/disks/${name.slice(0, 8)}`, base: { blank: true, id: `blank-${name}` }, size, chunkSize: BLANK_CHUNK, serial: `wasm-vm-${name.slice(0, 8)}` };
}

// A CD or DVD image for VM `id`'s record: a disk file that the guest can only read, `base` { file, id (cdId),
// size }. They're the last ones, so the disk the machine boots from stays the first.
// `drive`: the CD drive it's in.
export const cdDisk = (id, base, drive) => ({ store: `vms/${id}/disks/${base.id}`, base, readOnly: true, drive, size: base.size, serial: `wasm-vm-cd-${base.id.slice(5, 13)}` });

// VM `vm`'s CD drives: { count, of (for each of its disks the drive that it's in, null for one that isn't a CD),
// free (the first empty one, or the next to come) }.
export function drivesOf(vm) {
  const taken = new Set(vm.disks.filter((d) => d.readOnly).map((d) => d.drive));
  const free = () => {
    let n = 0;
    while (taken.has(n)) n++;
    return n;
  };
  const of = vm.disks.map((d) => {
    if (!d.readOnly) return null;
    const drive = d.drive ?? free();
    taken.add(drive);
    return drive;
  });
  // (With as many hard disks as there can be there's no room for a drive, a virtio slot of its own.)
  const full = vm.disks.filter((d) => !d.readOnly).length >= MAX_DISKS;
  return { count: full ? 0 : Math.max(vm.drives ?? 0, ...of.map((n) => (n ?? -1) + 1)), of, free: free() };
}

// Record `r` with `disks`: the CDs last, in their drives' order. A machine keeps the CD drives it has.
export function withDisks(r, disks) {
  const { of } = drivesOf({ disks });
  const cds = disks.flatMap((d, k) => (d.readOnly ? [{ ...d, drive: of[k] }] : [])).sort((a, b) => a.drive - b.drive);
  const next = { ...r, disks: [...disks.filter((d) => !d.readOnly), ...cds] };
  const drives = Math.max(drivesOf(r).count, drivesOf(next).count);
  return drives > 0 ? { ...next, drives } : next;
}

// The id of a CD image: from what tells its file from others (diskfile.js sameFile), so the same one inserted
// again is the disk that the snapshots taken with it have. (Not random as a disk file's: a machine's
// writes are never to it.)
export async function cdId({ name, size, lastModified }) {
  return `file-${uuidOf(await sha256(`wasm-vm CD image: ${JSON.stringify([name, size, lastModified])}`))}`;
}

// A VM's disks that it was made from (its image's, or a disk file), without the blank ones and the CDs after them.
export const imageDisksOf = (vm) => vm.disks.filter((d) => !d.base?.blank && !d.readOnly);

// Whether `id`, a disk's in a snapshot (vmDisks), is of disk `d` of a VM, of whatever size.
export const sameDisk = (id, d) => !!d.base?.id && (id === d.base.id || `${id}`.startsWith(`${d.base.id}+`));

// Whether snapshot `m` of VM `vm` has the disks the VM has now.
export const fitsDisks = (vm, m) => m.disks?.length === vm.disks.length && m.disks.every((d, k) => sameDisk(d.id, vm.disks[k]));

// Where VM `vm`'s snapshots are.
export const snapshotsOf = (vm) => (byContent(vm) ? SNAPSHOTS : `${VMS}/${vm.id}/snapshots`);

// VM `vm`'s disks' overlays (directories).
export const storesOfVm = (vm) => vm.disks.map((d) => `${ROOT}/${d.store}`);

// Whether `disks` (an image's, with their ids) are the ones VM `vm` was made from.
export const sameImageDisks = (vm, disks) => {
  const mine = imageDisksOf(vm);
  return mine.length === disks.length && mine.every((d, k) => vm.disks[k] === d && (d.base.image === k || d.base.file) && d.base.id === disks[k].id);
};

// Where VM `vm`'s data is, { snapshots, disks: [an overlay's directory each] }, to run it with its
// image's disks as they are now (`disks`, as openDefault's). Throws if its overlays aren't of them.
export function placeOf(vm, disks) {
  for (const d of vm.disks) if (!(d.base?.image >= 0 || d.base?.file || d.base?.blank) || d.from) throw new Error(`VM "${vm.name}" has a disk this version of the page doesn't know: reload the page`);
  if (!sameImageDisks(vm, disks)) {
    throw new Error(`the image of VM "${vm.name}" (${vm.image.url || 'image/'}) isn't the one the VM was made from any more: what the VM wrote to its ` +
      'disk doesn\'t fit the new one. The VM\'s data stays in this browser');
  }
  if (imageDisksOf(vm).some((d, k) => d.chunkSize !== disks[k].chunk_size || d.size % d.chunkSize !== 0 || (d.store.startsWith('disks/') ? d.size !== disks[k].size : !(d.size >= disks[k].size)))) {
    throw new Error(`VM "${vm.name}" has a disk of a size that doesn't fit its image's`);
  }
  return { snapshots: snapshotsOf(vm), disks: storesOfVm(vm) };
}

// The disks to run VM `vm` with: its image's (`disks`, as openDefault's), a bigger one with zeros
// (null chunks) after the image's, and the blank ones. A bigger or a blank one has its size in its id,
// so a snapshot of a disk of one size isn't taken for one of another, and `resized`: its GPT may
// have to follow (gpt.js). `serial`: the first one's is what it always was. `cds`: its CD images (cdsOf), as
// fileDisk gives them (none, if only their ids are asked).
export const vmDisks = (vm, disks, cds = []) => vm.disks.map(({ base, size, chunkSize, serial, readOnly }, k) => {
  if (readOnly) return cdFor(vm.disks[k], drivesOf(vm).of[k], cds.find((d) => d.id === base.id));
  if (base.blank) {
    return { size, chunk_size: chunkSize, compression: 'none', chunks: new Array(size / chunkSize).fill(null), id: `${base.id}+${size}`, serial, resized: true };
  }
  const d = { ...disks[k], serial: k === 0 ? 'wasm-vm' : `wasm-vm-${k + 1}` };
  if (size === d.size) return d;
  const chunks = [...d.chunks, ...new Array((size - d.size) / d.chunk_size).fill(null)];
  return { ...d, size, chunks, id: `${d.id}+${size}`, resized: true };
});

// A CD of a VM (cdDisk) in drive `drive`, to run the VM with; `file`: fileDisk's of it.
export const cdFor = ({ base, serial }, drive, file) => ({ ...file, id: base.id, serial, readOnly: true, drive, name: base.file.name, bytes: base.file.size });

// VM `vm`'s CD images, as diskfile.js fileDisk wants them.
export const cdsOf = (vm) => vm.disks.filter((d) => d.readOnly).map(({ base }) => ({ base, chunkSize: FILE_CHUNK }));

// Whether VM `vm` has other disks than its image's (`disks`): a bigger one, or more.
export const otherDisks = (vm, disks) => vm.disks.length !== disks.length || vm.disks.some((d, k) => d.size > disks[k].size);

// Whether one of these overlays (directories) has disk writes.
export async function hasWrites(stores) {
  for (const store of stores) {
    try {
      const dir = await opfsDirectory(store, false);
      if ((await (await dir.getFileHandle('data')).getFile()).size > 0) return true;
    } catch (e) {
      // (None: fine.)
      if (errorCode(e) !== 'ENOENT') throw e;
    }
  }
  return false;
}

// VM `id` is open in this page, for as long as the page lives: from when the promise resolves.
export function holdVm(id) {
  const locks = globalThis.navigator?.locks;
  if (!locks) return Promise.resolve();
  return new Promise((resolve) => {
    locks.request(vmLock(id), { mode: 'shared' }, () => {
      resolve();
      return new Promise(() => {});
    });
  });
}

// Says to the other tabs whether VM `id` runs in this page, open there anyway (holdVm): returns
// the function to call with true or false when that changes.
export function showRunning(id) {
  let end = null;
  return (on) => {
    if (on === (end !== null)) return;
    end?.();
    end = null;
    if (!on) return;
    const until = new Promise((resolve) => (end = resolve));
    globalThis.navigator?.locks?.request(runningLock(id), { mode: 'shared' }, () => until);
  };
}

// The names of the locks held now, by any tab, for `vmState`.
export async function heldLocks() {
  return new Set(((await globalThis.navigator?.locks?.query?.())?.held ?? []).map((l) => l.name));
}

// What VM `vm` is doing, from the locks held (heldLocks) and its snapshots (vmSnapshots):
//   running     in a tab
//   open        in a tab, powered off or stopped there
//   suspended   in no tab, and its state is in a snapshot (main.js suspend), which the next start resumes
//   off
export function vmState(vm, held, snapshots) {
  if (held.has(runningLock(vm.id))) return 'running';
  if (held.has(vmLock(vm.id))) return 'open';
  return suspendedAs(vm, snapshots) ? 'suspended' : 'off';
}

// The snapshot that is the state VM `vm` stopped in, if there is one: its newest, and it hasn't run since
// (`lastRun`). Its meta.json says what it is: `suspended`, the visitor suspended the machine, or `auto`,
// taken while its tab was hidden (main.js saveForDiscard), which then closed or crashed. Either goes
// once the machine ran on from it. (Imported ones and check mode's are of other runs, one taken
// while the VM was off has no machine, and it ran on after the ones taken every so often.)
const stateOf = (vm, snapshots) => {
  const m = snapshots.find((s) => !s.imported && !s.check && !s.disksOnly && !s.periodic);
  return m && m.created >= (vm.lastRun ?? 0) ? m : null;
};
export const suspendedAs = (vm, snapshots) => (stateOf(vm, snapshots)?.suspended ? stateOf(vm, snapshots) : null);
// (Its disks may have changed since: vmdisks.js. A suspended VM's can't.)
export const leftOffAs = (vm, snapshots) => {
  const m = stateOf(vm, snapshots);
  return m?.auto && fitsDisks(vm, m) ? m : null;
};

// The overlays of VM `vm` that no VM of `records` has too. (Two images' default VMs may share a
// disk: its overlay is by content.)
function ownStores(vm, records) {
  const others = new Set(records.filter((r) => r.id !== vm.id).flatMap((r) => (r.disks ?? []).flatMap((d) => [d.store, d.from])));
  return vm.disks.flatMap((d) => [d.store, d.from]).filter((s) => s && !others.has(s)).map((s) => `${ROOT}/${s}`);
}

// The copies of disk files that VM `vm` has and no VM of `records` has too (its clones do).
function ownCopies(vm, records) {
  const others = new Set(records.filter((r) => r.id !== vm.id).flatMap(filesOf));
  return vm.disks.filter((d) => d.base?.file?.copy && !others.has(d.base.id)).map((d) => `${FILES}/${d.base.id}`);
}

// The ids of the disk files a VM has.
const filesOf = (vm) => (Array.isArray(vm.disks) ? vm.disks : []).filter((d) => d.base?.file).map((d) => d.base.id);

// The disk file VM `vm` starts from (its record's `base.file`), null for an image's VM.
export const fileOfVm = (vm) => (vm.disks[0]?.readOnly ? null : vm.disks[0]?.base?.file ?? null);

// Forgets the disk files that no VM has: those of VMs that are gone, and what a page left that closed
// while it made one (one that still does holds `fileLock`). None, if a VM's record can't be read.
export async function removeLostFiles() {
  for (const id of await fileIds()) {
    const run = async () => {
      const vms = await records({ all: true });
      // (A newer page's record may have it somewhere else.)
      if (!vms.some((r) => r.format > FORMAT || filesOf(r).includes(id))) await dropFile(id);
    };
    const locks = globalThis.navigator?.locks;
    await (locks ? locks.request(fileLock(id), { ifAvailable: true }, (lock) => lock && run()) : run());
  }
}

// VM `vm`'s snapshots (their meta.json), the newest first: where it keeps them with other VMs, those
// of its image's disks, with whatever blank ones and CDs.
export async function vmSnapshots(vm) {
  const all = await listSnapshots(null, snapshotsOf(vm));
  if (!byContent(vm)) return all;
  const mine = imageDisksOf(vm);
  return all.filter((m) => {
    const theirs = (m.disks ?? []).filter((d) => !d.readOnly && !`${d.id}`.startsWith('blank-'));
    return mine.length > 0 ? theirs.length === mine.length && theirs.every((d, k) => sameDisk(d.id, mine[k])) : m.imageId === vm.image.id;
  });
}

// What VM `vm` keeps in the browser, which goes when it's removed: { writes (bytes of its disks'
// overlays), copies (bytes of the disk files copied for it alone), snapshots (vmSnapshots),
// snapshotBytes }. `vms`: every VM (listVms).
export async function usageOf(vm, vms) {
  const sum = async (paths) => {
    let bytes = 0;
    for (const path of paths) {
      try {
        bytes += (await usage(await opfsDirectory(path, false))).bytes;
      } catch (e) {
        // (None, or it went meanwhile.)
        if (errorCode(e) !== 'ENOENT') throw e;
      }
    }
    return bytes;
  };
  const snapshots = await vmSnapshots(vm);
  return { writes: await sum(ownStores(vm, vms)), copies: await sum(ownCopies(vm, vms)), snapshots, snapshotBytes: await sum(snapshots.map((m) => `${snapshotsOf(vm)}/${m.id}`)) };
}

// `name`, or with a number if a VM of `vms` has it: "Terminal 2".
export function freeName(name, vms) {
  const taken = new Set(vms.map((vm) => vm.name));
  let free = name;
  for (let n = 2; taken.has(free); n++) free = `${name} ${n}`;
  return free;
}

// Removes VM `id`: its disks' overlays, its snapshots, then its record, so one interrupted is
// still listed and can be removed again. Not while a page has it open. (The settings remembered
// for its image stay.)
export async function removeVm(id) {
  const run = async () => {
    const vm = await readVm(id);
    if (!vm) throw new Error(`no VM ${id} in this browser`);
    // (An overlay another VM has too stays with it.)
    for (const store of ownStores(vm, await records())) await opfsRemove(store);
    if (byContent(vm)) {
      for (const m of await vmSnapshots(vm)) await removeSnapshot(m.id);
    } else {
      await opfsRemove(snapshotsOf(vm));
    }
    await opfsRemove(`${VMS}/${id}/vm.json`);
    await opfsRemove(`${VMS}/${id}`);
    if (filesOf(vm).length > 0) await removeLostFiles();
  };
  const locks = globalThis.navigator?.locks;
  if (!locks) return run();
  return locks.request(vmLock(id), { ifAvailable: true }, (lock) => {
    if (!lock) throw new Error('the VM is open in a tab: close it first');
    return run();
  });
}

// The directories of the overlays that go on top of the disk with content id `disk`: the default
// VM's, with or without a record, and the other VMs' in `vms` (listVms).
export const storesOf = (disk, vms) => new Set([`${DISKS}/${disk}`,
  ...vms.flatMap((r) => r.disks.filter((d) => d.base?.id === disk).map((d) => `${ROOT}/${d.store}`))]);

// The directories with every VM's overlays and snapshots, for how much room they take.
export const placesOf = (vms) => {
  const own = vms.filter((r) => !byContent(r));
  return { overlays: [DISKS, ...vms.filter((r) => r.disks.some((d) => !d.store?.startsWith('disks/'))).map((r) => `${VMS}/${r.id}/disks`)], snapshots: [SNAPSHOTS, ...own.map(snapshotsOf)] };
};
