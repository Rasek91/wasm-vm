// Exports of VMs (vms.js), for the start page: a disk as a raw or a qcow2 image, for QEMU and anything else that
// reads one, and a whole machine as one file, which `importVm` makes a machine of again, here or in another
// browser. Both go to a file as they're made (save.js), and nobody writes to the disks meanwhile: the VM must be
// off, or it's a snapshot's disk that is exported, whose slots stay as they are (clone.js does the same).
//
// A disk is what the guest sees: the image's chunks (fetched and checked as ever) or the disk file's, under what
// the VM wrote. A CD or DVD image isn't the VM's, only inserted: it isn't exported, and a machine's file leaves it
// out, so that the new machine starts without asking for it. The snapshots taken with one still say which file
// it was, and go on there once that's inserted (the id is by the file: vms.js cdId).
//
// A whole machine's file is an export of pack.js, kind VM, whose `meta` is {
//   vm         what of its record (vms.js) is worth something elsewhere: { name, image, disks: [{ base, size,
//              chunkSize, serial, slots (its written chunks in the file, null: nothing was ever written) }], mac, settings,
//              autoSnapshots ({ every, keep }: autosnap.js, null: off), at (the snapshots its state comes from: snaptree.js; every id is kept, so theirs in `parents` hold) }
//   snapshots  how many
//   suspended  whether one of them is the state that the machine was suspended in
// }. Its image (vm.json, kernel, chunks) isn't in it: a machine of another site's image needs that site as it did,
// one of an image of this site any site that has the same. A disk file is in it (with no image, there is no other
// place to get it from). The parts, in this order, only those there are:
//   index<k>      disk k's overlay: its table (disk.js Overlay), the slots numbered as in
//   data<k>       ... the slots' chunks, a chunks part (pack.js, layout 2) with each slot's number
//   base<k>       the disk file under disk k: the chunks that aren't all zeros, likewise
//   meta<j>       snapshot j's meta.json
//   machine<j>    ... its machine file, as it is
//   disk<j>.<k>   ... its table of disk k; or, of an import that wasn't resumed yet,
//   import<j>.<k> ... its chunks of it, as they are
//
// Such a file can be anybody's, so what is imported is made anew from fields that are checked (`checkedVm`,
// `checkedSnapshot`): ids and directories are this page's own, and it gets the visitor's network and shared
// folder only if the visitor says so. And it stays known as a file's (snaptree.js fromFile).
import { COPYING, checkRoom, exists, holdDisks, planDisk, removeHalfCopies, snapshotsAlong, withLock } from './clone.js';
import { Disk, INDEX_HEADER, ZERO, indexHeader } from './disk.js';
import { DiskFile, FILE_CHUNK, copyPath, dropFile, fileLoader, fileLock, newFileId } from './diskfile.js';
import { errorCode, opfsDirectory, opfsRemove, packLoader } from './opfs.js';
import { ChunkFeed, ExportWriter, RECORD_BYTES, VM, chunkHead, chunksHead, inflate, readExport, readMeta } from './pack.js';
import { fetchRetry } from './retry.js';
import { scheduleOf, scheduled } from './autosnap.js';
import { cleaned } from './snapinfo.js';
import { Deflaters, HEADER_IMAGE, checkMeta, fileOf, hex, inOrder, overlaysStay, sha256, unhex } from './snapshot.js';
import { lineText, nameText } from './text.js';
import { fromFile, known, pathOf } from './snaptree.js';
import { ownerOf } from './trust.js';
import { finishMove } from './vmdisks.js';
import { MAX_DISKS, VMS, freeName, listVms, locked, newMac, pathOfVm, readVm, sameDisk, snapshotsOf, vmLock, vmSnapshots, write } from './vms.js';

const CLUSTER = 64 << 10; // src/image/qcow2_writer.zig
const AHEAD = 8; // chunks read at once
const MOST = 256 * 2 ** 30; // the biggest disk of a machine's file (diskfile-worker.js)
const MAX_META = 1 << 20;

const zeros = (bytes) => {
  const words = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.length >> 2);
  for (let i = 0; i < words.length; i++) if (words[i] !== 0) return false;
  return true;
};

// Runs `f(vm)` while nobody writes to the disks of VM `id` (of `from`, a snapshot's: to its slots).
export async function quiet(id, from, f) {
  await finishMove(id);
  const run = async () => {
    const vm = await readVm(id);
    if (!vm) throw new Error('this machine was deleted in another tab');
    const holds = from ? [] : await holdDisks(vm);
    try {
      return await f(vm);
    } finally {
      for (const h of holds) await h.abort().catch(() => {});
    }
  };
  return withLock(vmLock(id), from ? 'shared' : 'exclusive', 'the machine is open in a tab: close it first', () => (from ? overlaysStay(run) : run()));
}

// The disk `spec` (vms.js vmDisks') under the overlay `plan` (clone.js planDisk; null: nothing written), in units of
// whole clusters and chunks: { size, unit (bytes), count, known(u): false if unit u is all zeros, true if there's
// data in it, null if only a look can say, read(u): its bytes, close() }. `signal` ends the fetches.
async function openDisk(spec, plan, signal) {
  const { size, chunk_size: chunkSize, chunks } = spec;
  const load = spec.pack ? await packLoader(spec) : spec.of ? await fileLoader(spec) : null;
  const image = new Disk(spec, { load, verify: !spec.of, cacheBytes: 0 });
  const slotOf = (i) => plan?.live[i] ?? 0;
  const known = (i) => {
    if (slotOf(i) !== 0) return slotOf(i) === ZERO ? false : null;
    return chunks[i] === null ? false : spec.of && !spec.of.copy ? null : true;
  };
  const read = async (i) => {
    const slot = slotOf(i);
    return slot !== 0 ? plan.read(plan.used[slot - 1] * chunkSize, chunkSize) : image.fetchChunk(i, { signal });
  };
  const unit = Math.max(CLUSTER, chunkSize);
  const per = unit / chunkSize;
  const of = (u) => Array.from({ length: Math.min(per, chunks.length - u * per) }, (_, k) => u * per + k);
  return {
    size, unit, count: Math.ceil(size / unit),
    known: (u) => {
      const all = of(u).map(known);
      return all.includes(true) ? true : all.includes(null) ? null : false;
    },
    read: async (u) => {
      if (per === 1) return read(u);
      const out = new Uint8Array(unit);
      await Promise.all(of(u).map(async (i, k) => known(i) !== false && out.set(await read(i), k * chunkSize)));
      return out;
    },
    close: () => load?.close?.(),
  };
}

// Gives the units of `disk` that may have data to `use(u, bytes)` in order, the others to `use(u, null)`; `needed(u)`:
// not those, though they may. `say(share)`, `signal`: as below.
async function eachUnit(disk, use, { needed = () => true, say, signal }) {
  await inOrder(disk.count, async (u) => [u, disk.known(u) === false || !needed(u) ? null : await disk.read(u)], async ([u, bytes]) => {
    signal?.throwIfAborted();
    await use(u, bytes);
    say((u + 1) / disk.count);
  }, AHEAD);
}

// Writes disk `disk` (openDisk) into `out` (save.js) as it is, its zeros skipped.
async function writeRaw(disk, out, { say, signal }) {
  await out.start(disk.size);
  let hole = 0;
  await eachUnit(disk, async (u, bytes) => {
    const n = Math.min(disk.unit, disk.size - u * disk.unit);
    if (!bytes || zeros(bytes)) {
      hole += n;
      return;
    }
    if (hole > 0) await out.skip(hole);
    hole = 0;
    await out.write(n < bytes.length ? bytes.slice(0, n) : bytes);
  }, { say, signal });
  if (hole > 0) await out.skip(hole);
}

// ... as a qcow2 image with its clusters of data only. They have to be known before the first byte is written, so
// that the file can be written in one go: what isn't sure to be data (a guest writes zeros too) is read once more
// before.
async function writeQcow2(disk, out, { say, signal, layout }) {
  const at = layout.export_map(disk.size);
  if (at === 0) throw new Error('this disk can\'t be a qcow2 image');
  const map = new Uint8Array(layout.memory.buffer, at, Math.ceil(disk.size / CLUSTER / 8));
  const per = disk.unit / CLUSTER;
  const total = Math.ceil(disk.size / CLUSTER);
  const mark = (c) => {
    if (c < total) map[c >> 3] |= 1 << (c & 7);
  };
  await eachUnit(disk, (u, bytes) => {
    for (let k = 0; k < per; k++) if (bytes ? !zeros(bytes.subarray(k * CLUSTER, (k + 1) * CLUSTER)) : disk.known(u)) mark(u * per + k);
  }, { needed: (u) => disk.known(u) === null, signal, say: (share) => say(share / 2) });

  const head = layout.export_layout();
  if (head === 0) throw new Error('there isn\'t enough memory for this');
  // (The memory may have grown, and moved.)
  const marks = new Uint8Array(layout.memory.buffer, at, Math.ceil(total / 8)).slice();
  const marked = (c) => c < total && (marks[c >> 3] & (1 << (c & 7))) !== 0;
  await out.start(layout.export_clusters() * CLUSTER);
  for (let i = 0; i < head; i++) await out.write(new Uint8Array(layout.memory.buffer, layout.export_metadata(i), CLUSTER).slice());
  const units = (u) => Array.from({ length: per }, (_, k) => k).filter((k) => marked(u * per + k));
  await eachUnit(disk, async (u, bytes) => {
    if (!bytes) return;
    const ks = units(u);
    if (ks.length === per) return out.write(bytes);
    for (const k of ks) await out.write(bytes.slice(k * CLUSTER, (k + 1) * CLUSTER));
  }, { needed: (u) => units(u).length > 0, signal, say: (share) => say(0.5 + share / 2) });
}

// diskfile.wasm, for its qcow2 layouts.
async function qcow2Layout() {
  const wasm = await fetchRetry(new URL('./diskfile.wasm', import.meta.url), { what: 'diskfile.wasm' });
  return (await WebAssembly.instantiate(wasm, { env: { file_read: () => 0 } })).instance.exports;
}

// Exports disk `k` of VM `vm` (in `quiet`) into `out` (save.js): `format` raw or qcow2. `disks`: what the VM would run
// with (vms.js vmDisks); `from`: the snapshot whose disk it is, null: as it is now. `say(share)` hears how far it is
// (0 to 1), `signal` (an AbortSignal) stops it.
export async function exportDisk(vm, k, { disks, from = null, ...how }) {
  if (vm.disks[k].readOnly) throw new Error('a CD/DVD image isn\'t exported');
  await writeDisk(disks[k], await planDisk(vm, k, from, []), how);
}

// The same of the disk `spec` under the overlay `plan` (openDisk). `layout`: diskfile.wasm's exports, for the tests.
export async function writeDisk(spec, plan, { format, out, say = () => {}, signal = null, layout = null }) {
  const disk = await openDisk(spec, plan, signal);
  try {
    if (format === 'raw') await writeRaw(disk, out, { say, signal });
    else await writeQcow2(disk, out, { say, signal, layout: layout ?? (await qcow2Layout()) });
    await out.end();
  } catch (e) {
    await out.abort(e);
    throw e;
  } finally {
    disk.close();
  }
}

// Exports all of VM `vm` (in `quiet`, as it is now) into `out`, with its snapshots if wanted. `settings`: those it has
// (settings.js settingsOfVm); the rest as exportDisk's.
export async function exportVm(vm, { disks, out, settings = null, snapshots = true, say = () => {}, signal = null }) {
  const metas = snapshots ? await snapshotsAlong(vm, { cds: false }) : [];
  const at = known(pathOfVm(vm, await vmSnapshots(vm)), metas);
  const ks = [...vm.disks.keys()].filter((k) => !vm.disks[k].readOnly);
  if (!vm.image && ks.length === 0) throw new Error('the machine has no disk of its own, only a CD/DVD image, which isn\'t exported');
  const plans = [];
  for (const k of ks) plans.push(await planDisk(vm, k, null, metas));
  const base = (k) => vm.disks[k].base.file && { ...disks[k], size: vm.disks[k].base.size, chunks: disks[k].chunks.slice(0, vm.disks[k].base.size / FILE_CHUNK) };
  const names = [...ks.flatMap((k) => [...(plans[k] ? [`index${k}`, `data${k}`] : []), ...(base(k) ? [`base${k}`] : [])]),
    ...metas.flatMap((m, j) => [`meta${j}`, ...(m.disksOnly ? [] : [`machine${j}`]), ...ks.map((k) => `${m.disks[k].pending ? 'import' : 'disk'}${j}.${k}`)])];
  const files = await Promise.all(metas.map(async (m) => {
    const dir = `${snapshotsOf(vm)}/${m.id}`;
    return { machine: m.disksOnly ? null : await fileOf(`${dir}/machine`), imports: new Map(await Promise.all(ks.filter((k) => m.disks[k].pending).map(async (k) => [k, await fileOf(`${dir}/import${k}`)]))) };
  }));
  const all = plans.reduce((n, p) => n + (p ? p.used.length * p.chunkSize : 0), 0) + ks.reduce((n, k) => n + (base(k)?.size ?? 0), 0) +
    files.reduce((n, f) => n + (f.machine?.size ?? 0) + [...f.imports.values()].reduce((sum, b) => sum + b.size, 0), 0) || 1;
  let done = 0;
  const more = (n) => {
    signal?.throwIfAborted();
    done += n;
    say(done / all);
  };

  const to = new ExportWriter((bytes) => out.write(bytes));
  const deflaters = new Deflaters();
  const ahead = 2 * deflaters.workers.length;
  // Chunks compressed, as a chunks part: `read(i)` for i < count gives [its index, bytes], or null for none.
  const chunks = async (chunkSize, count, read) => {
    await to.write(chunksHead(chunkSize));
    await inOrder(count, async (i) => {
      const [index, bytes] = (await read(i)) ?? [];
      return bytes && { index, packed: await deflaters.deflate(bytes) };
    }, async (chunk) => {
      more(chunkSize);
      if (!chunk) return;
      await to.write(chunkHead(chunk.index, chunk.packed.length));
      await to.write(chunk.packed);
    }, ahead);
  };
  const file = async (blob) => {
    for (let at = 0; at < blob.size; at += RECORD_BYTES) {
      const bytes = new Uint8Array(await blob.slice(at, at + RECORD_BYTES).arrayBuffer());
      await to.write(bytes);
      more(bytes.length);
    }
  };
  try {
    await out.start(null);
    const auto = scheduleOf(vm);
    // (Its further shared folders are the visitor's, not the machine's: shares.js. They stay here.)
    await to.begin({ vm: { name: vm.name, image: vm.image, mac: vm.mac, at, autoSnapshots: auto && { every: auto.every, keep: auto.keep }, settings: settings || vm.noShare ? publicSettings(vm.noShare ? { share: 'none', ...settings } : settings) : null,
      disks: ks.map((k) => ({ base: vm.disks[k].base, size: vm.disks[k].size, chunkSize: vm.disks[k].chunkSize, serial: vm.disks[k].serial, slots: plans[k]?.used.length ?? null })) },
    snapshots: metas.length, suspended: metas.some((m) => m.suspended) }, names, VM);
    for (const k of ks) {
      const plan = plans[k];
      if (plan) {
        await to.start(`index${k}`);
        await to.write(new Uint8Array(plan.live.buffer));
        await to.start(`data${k}`);
        await chunks(plan.chunkSize, plan.used.length, async (s) => [s, await plan.read(plan.used[s] * plan.chunkSize, plan.chunkSize)]);
      }
      if (!base(k)) continue;
      await to.start(`base${k}`);
      const disk = await openDisk(base(k), null, signal);
      try {
        await chunks(FILE_CHUNK, disk.count, async (i) => {
          const bytes = disk.known(i) === false ? null : await disk.read(i);
          return bytes && !zeros(bytes) ? [i, bytes] : null;
        });
      } finally {
        disk.close();
      }
    }
    for (const [j, m] of metas.entries()) {
      await to.start(`meta${j}`);
      await to.write(new TextEncoder().encode(JSON.stringify(m)));
      if (files[j].machine) {
        await to.start(`machine${j}`);
        await file(files[j].machine);
      }
      for (const k of ks) {
        await to.start(`${m.disks[k].pending ? 'import' : 'disk'}${j}.${k}`);
        if (m.disks[k].pending) await file(files[j].imports.get(k));
        else await to.write(new Uint8Array(plans[k].tables.get(m.id).buffer));
      }
    }
    await to.end();
    await out.end();
  } catch (e) {
    await out.abort(e);
    throw e;
  } finally {
    deflaters.terminate();
  }
}

// The settings in a machine's file: what the machine is, and what it reaches (its network, the shared folder). No
// token and no key: `remember` keeps none in a VM's settings either.
const MACHINE = ['ram', 'smp', 'mem', 'jit', 'display', 'scale', 'gpu', 'kbd', 'desktop', 'background', 'prefetch', 'catchup', 'from'];
const REACH = ['net', 'share', 'shareDir', 'shareRo', 'publish'];
const publicSettings = (s) => Object.fromEntries([...MACHINE, ...REACH].filter((k) => typeof s[k] === 'string' && s[k].length <= 1000).map((k) => [k, s[k]]));

const bad = (what) => new Error(`the machine's file is damaged (${what})`);
const whole = (n, min, max) => Number.isSafeInteger(n) && n >= min && n <= max;
const textOf = (v, max) => typeof v === 'string' && v.length <= max;
const HEX64 = /^[0-9a-f]{64}$/;

// The VM in a machine's file (`meta`), field by field, for a new record: what isn't here isn't taken, whatever the
// file has (`shares` above all: only the visitor gives a machine a folder of theirs).
function checkedVm(meta) {
  const { vm, snapshots } = meta;
  if (typeof vm !== 'object' || vm === null || !Array.isArray(vm.disks) || vm.disks.length > MAX_DISKS) throw bad('its machine');
  if (!whole(snapshots, 0, 10_000)) throw bad('its snapshots');
  let image = null;
  if (vm.image !== null) {
    const { url, id, oci } = vm.image ?? {};
    if (!textOf(url, 4000) || !textOf(id, 64) || !HEX64.test(id)) throw bad('its image');
    image = { url, id };
    if (oci !== undefined) {
      const named = ['oci', 'cmd', 'entrypoint', 'shell', 'max', 'proxy', 'proxyhosts'].filter((k) => oci?.[k] !== undefined);
      if (!textOf(oci?.oci, 1000) || !named.every((k) => textOf(oci[k], 10_000))) throw bad('its image');
      image.oci = Object.fromEntries(named.map((k) => [k, oci[k]]));
    }
  }
  let blank = false;
  const disks = vm.disks.map((d, k) => {
    const { base, size, chunkSize, serial, slots } = d ?? {};
    const chunk = whole(chunkSize, 4 << 10, 16 << 20) && Number.isInteger(Math.log2(chunkSize));
    const bytes = (n) => whole(n, chunkSize, MOST) && n % chunkSize === 0;
    if (!chunk || !bytes(size) || !(slots === null || whole(slots, 0, 2 ** 31))) throw bad(`disk ${k + 1}`);
    if (serial !== undefined && !/^wasm-vm-[0-9a-f]{8}$/.test(serial)) throw bad(`disk ${k + 1}'s serial number`);
    const out = { size, chunkSize, serial, slots };
    if (base?.blank) {
      if (!/^blank-[0-9a-f]{32}$/.test(base.id)) throw bad(`disk ${k + 1}`);
      blank = true;
      return { ...out, base: { blank: true, id: base.id } };
    }
    if (blank || (base?.size !== undefined && !(bytes(base.size) && base.size <= size))) throw bad(`disk ${k + 1}`);
    if (base?.file && image === null && k === 0) {
      const { name, size: fileSize, lastModified } = base.file;
      if (chunkSize !== FILE_CHUNK || base.size === undefined || !textOf(base.id, 100) || !textOf(name, 1000) || !whole(fileSize, 0, Number.MAX_SAFE_INTEGER) || !whole(lastModified, -1e14, 1e14)) throw bad(`disk ${k + 1}'s file`);
      return { ...out, base: { file: { name: lineText(name), size: fileSize, lastModified, copy: true }, id: base.id, size: base.size } };
    }
    if (image === null || base?.image !== k || !/^[0-9a-f]{32}(\.\d)?$/.test(base.id)) throw bad(`disk ${k + 1}`);
    return { ...out, base: { image: k, id: base.id, ...(base.size === undefined ? {} : { size: base.size }) } };
  });
  if (image === null && disks.length === 0) throw bad('it has neither an image nor a disk');
  const auto = typeof vm.autoSnapshots?.every === 'string' ? scheduleOf(vm) : null;
  return { name: nameText(String(vm.name ?? '')) || 'Imported machine', image, disks, mac: /^52:54:00(:[0-9a-f]{2}){3}$/.test(vm.mac) ? vm.mac : null,
    settings: typeof vm.settings === 'object' && vm.settings !== null ? publicSettings(vm.settings) : null, at: pathOf({ parents: vm.at }),
    autoSnapshots: auto && { every: auto.every, keep: auto.keep }, snapshots, suspended: meta.suspended === true };
}

// What machine is in `file` (a Blob), before it's imported: { name, image, disks, settings, autoSnapshots,
// snapshots (how many), suspended }. Only what the file says of itself, and checked; the rest is while it's imported.
export const readVmFile = async (file) => checkedVm(await readMeta(file, VM));

// A snapshot's meta.json from a machine's file, for the VM with these `disks` (checkedVm's), whose disk file is
// `newFile` here. `images`: the image id (snapshot.js) of a VM of that disk file there, and here.
async function checkedSnapshot(m, disks, { taken, newFile, images }) {
  if (typeof m !== 'object' || m === null || !/^[\w-]{1,64}$/.test(m.id) || taken.has(m.id) || !textOf(m.imageId, 64) || !HEX64.test(m.imageId) ||
    !whole(m.created, 0, 1e14) || !['32', '64'].includes(String(m.mem)) || !Array.isArray(m.disks)) throw bad('a snapshot');
  await checkMeta(m);
  const own = m.disks.filter((d) => !d?.readOnly);
  const cds = m.disks.slice(own.length);
  if (own.length !== disks.length || !own.every((d, k) => m.disks[k] === d && sameDisk(d?.id, disks[k])) ||
    cds.length > MAX_DISKS || !cds.every((d) => /^file-[0-9a-f-]{36}$/.test(d.id) && textOf(d.file, 1000))) throw bad(`the disks of snapshot ${m.id}`);
  const { imported, parents, devices, ...rest } = cleaned(m);
  // The names of the further shared folders its guest had, not which ones they were: a folder of the visitor's that has
  // the same place in this browser isn't that one, and what the guest has open there mustn't go on in it (share.js `resumed`).
  const had = devices?.shares;
  const shares = Array.isArray(had) ? had.slice(0, 100).filter((s) => textOf(s?.name, 255)).map(({ name }) => ({ name })) : had === null ? null : undefined;
  const idOf = (id, k) => (disks[k].base.file ? `${newFile}${id.slice(disks[k].base.id.length)}` : id);
  // (A CD or DVD image that was in the machine isn't in the file, only which one it was.)
  return { ...rest, ...(typeof devices === 'object' && devices !== null ? { devices: { ...devices, shares } } : {}), imageId: m.imageId === images?.[0] ? images[1] : m.imageId,
    disks: m.disks.map(({ id, readOnly, file, drive, pending, layout }, k) => (readOnly ? { id, readOnly: true, file: lineText(file), ...(m.drives ? { drive } : {}) } :
      pending ? { id: idOf(id, k), pending: true, layout: layout === 1 ? 1 : 2 } : { id: idOf(id, k) })),
    ...(parents ? { parents: pathOf({ parents }) } : {}), ...(cds.length > 0 ? { suspended: undefined, auto: undefined } : {}),
    ...(imported ? { imported: { name: lineText(String(imported.name ?? '')), at: Number(imported.at) || 0 } } : {}) };
}

// Collects a part of at most `max` bytes, for `then(bytes)`.
function collect(max, what, then) {
  const pieces = [];
  let n = 0;
  return {
    write: async (bytes) => {
      n += bytes.length;
      if (n > max) throw bad(`${what} is too long`);
      pieces.push(bytes.slice());
    },
    close: async () => then(new Uint8Array(await new Blob(pieces).arrayBuffer())),
  };
}

// The table of a disk of `nChunks` chunks whose overlay has `nSlots` slots.
function tableOf(bytes, nChunks, nSlots, what) {
  if (bytes.length !== 4 * nChunks) throw bad(`${what} has ${bytes.length} bytes`);
  const table = new Uint32Array(bytes.buffer);
  const seen = new Uint8Array(nSlots + 1);
  for (const s of table) {
    if (s === 0 || s === ZERO) continue;
    if (s > nSlots || seen[s]) throw bad(`${what} points to no chunk of its own`);
    seen[s] = 1;
  }
  return table;
}

// Makes a new VM of `file` (a Blob: a machine's file) and returns its record. `name`: its name; `reach`: with the
// network, the ports and the visitor's shared folder that the file says, else it has none. `say(share)` and `signal` as
// exportDisk's. Throws, and leaves nothing behind, if the file is damaged, the room doesn't suffice or it's stopped.
export async function importVm(file, { name, reach = false, say = () => {}, signal = null }) {
  await removeHalfCopies();
  const id = crypto.randomUUID();
  const newFile = newFileId();
  return withLock(vmLock(id), 'exclusive', 'being imported', () => withLock(fileLock(newFile), 'exclusive', 'being imported', () => take(file, { id, newFile, name, reach, say, signal })));
}

async function take(file, { id, newFile, name, reach, say, signal }) {
  const home = `${VMS}/${id}`;
  const open = new Set(); // the files being written
  const create = async (path) => {
    const names = path.split('/');
    const last = names.pop();
    const w = await (await (await opfsDirectory(names.join('/'))).getFileHandle(last, { create: true })).createWritable();
    open.add(w);
    return {
      write: (bytes) => w.write(bytes),
      close: async () => {
        await w.close();
        open.delete(w);
      },
    };
  };
  const put = async (path, ...pieces) => {
    const w = await create(path);
    for (const bytes of pieces) await w.write(bytes);
    await w.close();
  };
  // The chunks of a chunks part into file `path`, one after the other: each one's index to `take(index)`, which
  // throws for one that isn't to be there; then `then()`.
  const chunksTo = async (path, chunkSize, what, next, then) => {
    const feed = new ChunkFeed(chunkSize, what);
    const w = await create(path);
    // (So many at once: small ones can be made of next to nothing.)
    const some = Math.max(1, Math.min(16, Math.floor((8 << 20) / chunkSize)));
    return {
      write: async (bytes) => {
        const got = feed.push(bytes);
        for (let at = 0; at < got.length; at += some) {
          signal?.throwIfAborted();
          const piece = got.slice(at, at + some);
          for (const c of piece) next(c.index);
          for (const chunk of await Promise.all(piece.map((c) => inflate(c.bytes, chunkSize, `${what} chunk ${c.index}`)))) await w.write(chunk);
        }
      },
      close: async () => {
        feed.end();
        await w.close();
        await then();
      },
    };
  };

  let vm = null;
  let images = null;
  const overlays = []; // per disk: { live, instance, whole }
  const bases = []; // per disk: its copy's index
  const metas = [];
  const sinkOf = async (part) => {
    signal?.throwIfAborted();
    const [, what, a, , b] = /^(index|data|base|meta|machine|disk|import)(\d{1,5})(\.(\d))?$/.exec(part) ?? [];
    const n = Number(a);
    if (['index', 'data', 'base'].includes(what)) {
      const d = vm.disks[n];
      const nChunks = d.size / d.chunkSize;
      if (what === 'index') return collect(4 * nChunks, `disk ${n + 1}'s table`, (bytes) => (overlays[n].live = tableOf(bytes, nChunks, d.slots, `disk ${n + 1}'s table`)));
      let last = -1;
      if (what === 'data') {
        return chunksTo(`${home}/disks/${n}/data`, d.chunkSize, `disk ${n + 1}`, (index) => {
          if (index !== ++last || index >= d.slots) throw bad(`disk ${n + 1}'s chunks`);
        }, () => {
          if (last !== d.slots - 1) throw bad(`disk ${n + 1} is too short`);
        });
      }
      const index = new Uint32Array(d.base.size / FILE_CHUNK);
      let used = 0;
      return chunksTo(`${copyPath(newFile)}/data`, FILE_CHUNK, `disk ${n + 1}'s file`, (i) => {
        if (i <= last || i >= index.length) throw bad(`disk ${n + 1}'s file`);
        index[last = i] = ++used;
      }, () => (bases[n] = index));
    }
    if (what === 'meta') {
      return collect(MAX_META, 'a snapshot', async (bytes) => {
        let m = null;
        try {
          m = JSON.parse(new TextDecoder().decode(bytes));
        } catch {
          // (below)
        }
        metas[n] = await checkedSnapshot(m, vm.disks, { taken: new Set(metas.map((x) => x.id)), newFile, images });
      });
    }
    const m = metas[n];
    if (!m) throw bad(`it has no snapshot ${n}`);
    const dir = `${home}/snapshots/${m.id}`;
    if (what === 'machine') {
      if (m.disksOnly) throw bad(`snapshot ${m.id} has a machine`);
      const w = await create(`${dir}/machine`);
      m.bytes = 0;
      return {
        write: async (bytes) => {
          // (Its header has the image id too: the disk file has another one here.)
          if (images && m.bytes === 0 && bytes.length >= HEADER_IMAGE + 32 && hex(bytes.subarray(HEADER_IMAGE, HEADER_IMAGE + 32)) === images[0]) {
            bytes.set(unhex(images[1]), HEADER_IMAGE);
          }
          m.bytes += bytes.length;
          await w.write(bytes);
        },
        close: () => w.close(),
      };
    }
    const k = Number(b);
    const d = vm.disks[k];
    if (what === 'import') {
      const w = await create(`${dir}/import${k}`);
      return { write: (bytes) => w.write(bytes), close: () => w.close() };
    }
    return collect(4 * d.size / d.chunkSize, 'a snapshot\'s table', (bytes) => {
      const slots = tableOf(bytes, d.size / d.chunkSize, d.slots ?? 0, 'a snapshot\'s table');
      m.disks[k].instance = overlays[k].instance;
      return put(`${dir}/disk${k}`, new Uint8Array(slots.buffer));
    });
  };

  try {
    let read = 0;
    const stream = file.stream().pipeThrough(new TransformStream({
      transform(bytes, to) {
        read += bytes.length;
        say(read / file.size);
        to.enqueue(bytes);
      },
    }));
    await readExport(stream, {
      kind: VM,
      size: file.size,
      manifest: async (meta, _, names) => {
        vm = checkedVm(meta);
        if (!vm.image) images = await Promise.all([vm.disks[0].base.id, vm.disks[0].base.file ? newFile : vm.disks[0].base.id].map(async (f) => hex(await sha256(`image ${f}`))));
        const want = [];
        for (const [k, d] of vm.disks.entries()) {
          overlays[k] = d.slots === null ? null : { live: null, instance: hex(crypto.getRandomValues(new Uint8Array(16))) };
          if (d.slots !== null) want.push(`index${k}`, `data${k}`);
          if (d.base.file) want.push(`base${k}`);
        }
        const rest = names.slice(want.length);
        if (names.slice(0, want.length).join() !== want.join()) throw bad('its parts');
        // (Of each snapshot: its meta, its machine if it has one, and each disk one way or the other.)
        for (let j = 0; j < vm.snapshots; j++) {
          if (rest.shift() !== `meta${j}`) throw bad('its snapshots');
          if (rest[0] === `machine${j}`) rest.shift();
          for (const [k, d] of vm.disks.entries()) {
            const name = rest.shift();
            if (name !== `import${j}.${k}` && !(name === `disk${j}.${k}` && d.slots !== null)) throw bad('its snapshots');
          }
        }
        if (rest.length > 0) throw bad('its parts');
        await checkRoom(Math.max(file.size, vm.disks.reduce((n, d) => n + (d.slots ?? 0) * d.chunkSize, 0)), 'this machine');
        await (await opfsDirectory(home)).getFileHandle(COPYING, { create: true });
      },
      open: sinkOf,
    });
    if (vm.disks[0]?.base.file) vm.disks[0].base = { ...vm.disks[0].base, id: newFile };
    // What makes the parts whole: the overlays' indexes, the copy's, the snapshots' meta.json.
    for (const [k, o] of overlays.entries()) {
      const { size, chunkSize, slots } = vm.disks[k];
      // (Every slot counts as a snapshot's until the overlay's compaction says which are: disk.js.)
      if (o) await put(`${home}/disks/${k}/index`, indexHeader({ chunkSize, nChunks: size / chunkSize, nSlots: slots, frozen: vm.snapshots > 0 ? slots : 0, instance: o.instance }), new Uint8Array(o.live.buffer));
      if (bases[k]) await put(`${copyPath(newFile)}/index`, new Uint8Array(bases[k].buffer));
    }
    for (const m of metas) {
      const dir = `${home}/snapshots/${m.id}`;
      if (!m.disksOnly && !(await exists(`${dir}/machine`))) throw bad(`snapshot ${m.id} has no machine`);
      for (const [k, d] of m.disks.entries()) {
        if (d.readOnly) continue;
        if (!(await exists(`${dir}/${d.pending ? 'import' : 'disk'}${k}`))) throw bad(`snapshot ${m.id} has no disk ${k + 1}`);
        if (d.pending) await put(`${dir}/disk${k}`, new Uint8Array(0));
      }
      await put(`${dir}/meta.json`, new TextEncoder().encode(JSON.stringify(fromFile(m))));
    }
    signal?.throwIfAborted();
    const vms = await listVms();
    // (No settings at all are the page's defaults, with the shared folder; another site's image has one of its own,
    // which is nothing of the visitor's.)
    const share = vm.settings?.share ?? (vm.image && ownerOf([vm.image.url]) !== '' ? 'own' : 'opfs');
    const settings = reach ? vm.settings : { ...vm.settings, net: 'none', share: share === 'own' ? 'own' : 'none', shareDir: '', shareRo: '', publish: '' };
    const record = fromFile({ format: vm.image ? 1 : vm.disks[0].base.file ? 2 : 3, id, name: name ?? freeName(vm.name, vms), image: vm.image,
      disks: vm.disks.map(({ base, size, chunkSize, serial }, k) => ({ store: `vms/${id}/disks/${k}`, base, size, chunkSize, serial })),
      // (Its own, as its network and its guest know it, unless a machine here has it.)
      mac: vm.mac && !vms.some((v) => v.mac === vm.mac) ? vm.mac : newMac(), settings, created: Date.now(), lastRun: null,
      ...(reach && share === 'opfs' ? {} : { noShare: true }),
      ...(vm.autoSnapshots ? { autoSnapshots: scheduled(vm.autoSnapshots.every, vm.autoSnapshots.keep) } : {}), ...(vm.at.length > 0 ? { at: vm.at } : {}) });
    await locked(() => write(record));
    await opfsRemove(`${home}/${COPYING}`).catch(() => {});
    return record;
  } catch (e) {
    for (const w of open) await w.abort?.().catch(() => {});
    await opfsRemove(home).catch(() => {});
    await dropFile(newFile).catch(() => {});
    throw errorCode(e) === 'ENOSPC' ? new Error('the browser\'s storage is full: nothing was imported') : e;
  }
}
