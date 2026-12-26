// A machine's further shared folders, besides the one #share= names (share.js): each is an OPFS directory
// or a folder on the device, with a name in the guest (a directory of the first one, /root/share/<name>)
// and read-only or not. What the guest gets, and how, is in share.js.
//
// They are in the VM's record (vms.js `shares`), and only the visitor puts them there, in this machine's
// "Files" or on the start page: no link, image or snapshot names one, and a machine of another site's image
// has those the visitor gave to it, like any other. (A link that starts a machine with some and has
// something to ask about says which: trust.js. "Start without my files" is &shares=off.) The record:
//   { name, kind: 'opfs', dir, ro }              dir as #share=opfs: has it (opfs.js guestPath)
//   { name, kind: 'pick', folder, label, ro }    folder: the handle's id in IndexedDB (share.js), label:
//                                                the folder's own name; clones of the VM have the same id
// `ro`: read-only. An entry this version doesn't know stays in the record and isn't used.
//
// Two of a machine's folders can't be one inside the other, nor the same: what one lets the guest do the
// other may not, and each keeps its own metadata file (sharemeta.js), which the other would show.
import { fold, guestPath } from './opfs.js';
import { permissionOf, stored } from './share.js';
import { nameProblem } from './sharetree.js';
import { allRecords, locked, readVm, write } from './vms.js';

// (The engine takes 16.)
export const MAX_SHARES = 15;
const KEY = 'folder ';
const UUID = /^[0-9a-f-]{36}$/;

const known = (s) => {
  if (typeof s?.name !== 'string' || nameProblem(s.name, true)) return false;
  if (s.kind === 'pick') return UUID.test(s.folder);
  try {
    return s.kind === 'opfs' && guestPath(s.dir) !== '';
  } catch {
    return false;
  }
};

// The shares of VM `vm`'s record as the page has them: { name, id, kind, dir, folder, label, readOnly }. `id`
// says which folder it is, whatever its name.
export const sharesOf = (vm) => (Array.isArray(vm?.shares) ? vm.shares : []).filter(known).slice(0, MAX_SHARES).map((s) => (s.kind === 'pick' ?
  { name: s.name, id: `pick:${s.folder}`, kind: 'pick', folder: s.folder, label: String(s.label ?? s.name), readOnly: !!s.ro } :
  { name: s.name, id: `opfs:${guestPath(s.dir)}`, kind: 'opfs', dir: guestPath(s.dir), label: guestPath(s.dir), readOnly: !!s.ro }));

const recorded = (s) => ({ name: s.name, kind: s.kind, ...(s.kind === 'pick' ? { folder: s.folder, label: s.label } : { dir: s.dir }), ro: s.readOnly });

// Which folder it is, for a person.
export const whichFolder = (s) => (s.kind === 'pick' ? `the folder "${s.label}" on this device` : `the folder "${s.dir}" in this browser's storage`);

// Whether one of the folders `a` and `b` ({ kind, dir or handle }) is the other, or in it.
async function overlap(a, b) {
  if (a.kind !== b.kind) return false;
  if (a.kind === 'opfs') {
    const [x, y] = [a, b].map((s) => `${s.dir.split('/').map(fold).join('/')}/`);
    return x.startsWith(y) || y.startsWith(x);
  }
  if (!a.handle || !b.handle) return false;
  return (await a.handle.isSameEntry?.(b.handle)) || (await a.handle.resolve?.(b.handle) ?? null) !== null || (await b.handle.resolve?.(a.handle) ?? null) !== null;
}

// Why `share` can't be one more besides `others` (the first one among them), or ''.
export async function shareProblem(share, others) {
  const { name } = share;
  if (name.trim() !== name) return 'the name has spaces around it';
  const bad = nameProblem(name, true);
  if (bad) return `the name: ${bad}`;
  if (others.length > MAX_SHARES) return `a machine has at most ${MAX_SHARES} shared folders more`;
  if (share.kind === 'opfs') {
    try {
      guestPath(share.dir);
    } catch (e) {
      return e.message;
    }
  }
  if (others.some((s) => s.name !== undefined && !s.first && fold(s.name) === fold(name))) return `there is a shared folder named ${name}`;
  for (const other of others) {
    if (await overlap(share, other).catch(() => false)) {
      return `${whichFolder(share)} is, is in or has in it ${other.first ? 'the machine\'s first shared folder' : `the shared folder ${other.name}`}: one folder can't be shared twice`;
    }
  }
  return '';
}

// The shares of VM `vm` to start it with, next to the first one (`first`: shareOptions', with its handle):
// { shares, left }. A picked one has its `handle`, and is `locked` while the browser wants the
// visitor's permission for it (`lost`: it hasn't the folder any more). `left`: [{ name, why }], what can't
// be shared now.
export async function readyShares(vm, first) {
  const shares = [];
  const left = [];
  for (const s of sharesOf(vm)) {
    if (s.kind === 'pick') {
      s.handle = await stored('readonly', (store) => store.get(KEY + s.folder)).catch(() => null) ?? null;
      s.lost = !s.handle;
      s.locked = s.lost || (await permissionOf(s.handle, s.readOnly)) !== 'granted';
    }
    const why = await shareProblem(s, [{ ...first, first: true }, ...shares]);
    if (why) left.push({ name: s.name, why });
    else shares.push(s);
  }
  return { shares, left };
}

const change = async (id, f) => {
  const r = await readVm(id);
  if (!r) throw new Error('this machine was deleted in another tab');
  return write({ ...r, shares: f(Array.isArray(r.shares) ? r.shares : []) });
};

// Adds `share` (sharesOf's form, a picked one with its `handle`) to VM `id`'s record; returns the record.
export const addShare = (id, share) => locked(async () => {
  if (share.kind === 'pick') await stored('readwrite', (store) => store.put(share.handle, KEY + share.folder));
  return change(id, (list) => {
    if (list.some((s) => s?.name === share.name)) throw new Error(`there is a shared folder named ${share.name}`);
    return [...list, recorded(share)];
  });
});

// Takes the share `name` out of VM `id`'s record; returns the record. The folder and its files stay.
export async function removeShare(id, name) {
  const vm = await locked(() => change(id, (list) => list.filter((s) => s?.name !== name)));
  await forgetFolders().catch((e) => console.warn(`shares: ${e.message}`));
  return vm;
}

// Forgets the picked folders that no VM has any more (the handles alone: the files are the visitor's).
// None, if there is a record this page can't read.
export const forgetFolders = () => locked(async () => {
  const all = (await stored('readonly', (store) => store.getAllKeys())).filter((k) => `${k}`.startsWith(KEY));
  if (all.length === 0) return;
  const vms = await allRecords();
  if (!vms) return;
  const used = new Set(vms.flatMap((vm) => (Array.isArray(vm.shares) ? vm.shares : []).map((s) => KEY + s?.folder)));
  for (const k of all) if (!used.has(k)) await stored('readwrite', (store) => store.delete(k));
});
