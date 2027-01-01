// The start page (index.html): every setting of the machine before it starts, then "Start" opens
// the console (console.html) with the URL for them, which the page shows to copy, bookmark or share.
// Secrets never go in it: Start hands the Wisp token and the Tailscale auth key to the console in
// this tab's sessionStorage (settings.js keepSecrets), and this browser remembers the token.
//
// - The settings: the image (the demo, the desktop demo, another image's URL), RAM, CPUs, the
//   engine (?mem=32|64), the JIT (?jit=0), the display (#display=, &scale=), its 3D (&gpu=), keyboard
//   layout (&kbd=) and desktop at boot (&desktop=xfce or 0), the network (none, #net=fetch with a CORS
//   proxy, a Wisp server's URL and token and the ports that lead into the guest,
//   Tailscale with an auth key or its login, exit node and host name), the shared folder (#share=), Reset disk (#reset), how it starts (as the URL says:
//   the prebuilt boot snapshot where it applies; ?fresh=1; ?resume=<id>, from the image's snapshots
//   in this browser, listed with a Delete each), and running in the background
//   (?background=run), the boot's prefetch (?prefetch=0), the clock's catch-up (?catchup=0), check
//   mode (?check=1). settings.js builds the URL (as the console's Settings panel does) and
//   remembers them for the VM.
// - The VMs of this browser (vmlist.js), the one that ran last first: start, settings, rename,
//   clone, delete. Its settings are those remembered for it, else those it was last started with (from a
//   link: main.js remembers that URL, without one-shot options and secrets).
// - The machine's disks (disklist.js): a blank one more, one enlarged or removed, a CD image inserted or ejected.
// - New VM: presets (the terminal, the desktop, the desktop with OpenGL, XFCE, a build box on
//   engine64, check mode) and another image by its URL, each to start at once or to change first;
//   they keep the network chosen. An image's first VM is its default one, which ?image= opens, the
//   next ones are made beside it (vms.js createVm) once they start, or with "Create without starting";
//   so is one with a disk bigger than the image's or a blank one more, first or not. Check mode
//   writes nothing to a disk: it runs on the image's default VM.
// - A CD or DVD image of this computer (an installer's or a live system's .iso), chosen or dropped on the page:
//   a new VM without an image, with that in it and a blank disk (NO_IMAGE). The settings have what it starts from
//   (?from=disk once the system is installed).
// - A disk file of this computer (diskfile.js), chosen or dropped on the page: a new VM of it, which reads
//   the file or a copy of it in the browser's storage. It has no image and no link but ?vm=.
// - A machine's file (export.js), chosen or dropped likewise: the machine in it, once more.
// - Opened from the console (its brand or its Settings panel's link), the page shows that machine's
//   settings (the console hands its URL over in this tab's sessionStorage).
// - A server without the site's images (`wasm-vm serve --kernel` or `--bare`) goes straight to the
//   console, which boots what it has. Where the page isn't cross-origin isolated (GitHub Pages)
//   it starts the service worker (sw.js) at once, so the console needn't load twice.
// window.vmLanding for the tests: { read(), url(), show(settings), start(), openFile(file, handle), ready }.
import { IMAGES, MAX_CPUS, defaultCpus, desktopChoice, fileKey, forgetSettings, imageKey, imageOfVm, isFile, keepSecrets, load, ownRam, phone, problem, ramItems, ramNote,
  remember, settingsOf, settingsOfVm, settingsUrl, sharesSettings, shortImage, virglLikely, PORTS_NETS } from './settings.js';
import { EVERY } from './autosnap.js';
import { portsTable } from './forward.js';
import { askLocalNetwork, knownState, lnaHint, watchLocalNetwork } from './lna.js';
import { wispToken } from './net.js';
import { defaultRam, engineFor } from './device.js';
import { DiskFile, FILE_CHUNK, askFile, canKeep, copyIn, fileDisk, fileLock, keepHandle, newFileId } from './diskfile.js';
import { importVm, readVmFile } from './export.js';
import { pulledDisk } from './oci.js';
import { SNAPSHOT, VM, exportKind } from './pack.js';
import { LAYOUT_NAMES } from './keymap.js';
import { imageDisks } from './disk.js';
import { diskId, hex, listSnapshots, newId, removeSnapshot, saveDisks, sha256 } from './snapshot.js';
import { nextName, titleOf } from './snapinfo.js';
import { askBack, factsOf } from './snaplist.js';
import { known, sourceOf } from './snaptree.js';
import { nameText } from './text.js';
import { cameFrom, createVm, defaultId, defaultPlace, drivesOf, displayOf, fileOfVm, freeName, hasWrites, heldLocks, imageDisksOf, leftOffAs, listVms, openDefault, otherDisks, placeOf, readVm, removeLostFiles,
  sameImageDisks, savedDisks, snapshotsOf, storesOfVm, suspendedAs, vmDisks, vmLock, vmSnapshots, vmState } from './vms.js';
import { removeHalfCopies } from './clone.js';
import { diskList, gib, sizesAbove } from './disklist.js';
import { finishMove, finishMoves } from './vmdisks.js';
import { ask, fileText, vmList, vmName } from './vmlist.js';
import { shareList } from './sharelist.js';
import { forgetFolders, sharesOf } from './shares.js';
import { tailscaleKey } from './tailnet.js';
import { markOwn, ownerOf, shown } from './trust.js';
import { themeButton } from './ui.js';

const CONSOLE = new URL('console.html', location.href);
const SETUP_KEY = 'wasm-vm-setup';
const LAST_KEY = 'wasm-vm-last';
const form = document.getElementById('setup');
const $ = (name) => form.elements[name];
const byId = (id) => document.getElementById(id);
const showPorts = portsTable(byId('f-ports'));
const cores = navigator.hardwareConcurrency || 1;

const PRESETS = [
  { id: 'terminal', icon: 'terminal', title: 'Terminal', text: 'Alpine Linux on the console, root logged in. The fastest start: the site\'s prebuilt boot snapshot.',
    s: { image: '' } },
  { id: 'desktop', icon: 'screen', title: 'Desktop', text: 'Weston with a terminal on the screen, up by itself in about 20 s. Firefox fits on its disk.',
    s: { image: 'desktop/' } },
  { id: 'desktop-gl', icon: 'zap', title: 'Desktop with OpenGL', text: 'The desktop with 3D: Mesa\'s virgl on WebGL 2 (glmark2, kmscube, eglinfo).',
    s: { image: 'desktop/', gpu: 'virgl' } },
  { id: 'xfce', icon: 'screen', title: 'Full desktop (XFCE)', text: 'XFCE on Xorg: panel, Thunar, a terminal, Mousepad, Firefox, all installed. Up by itself in about a minute.',
    s: { image: 'desktop/', desktop: 'xfce' } },
  { id: 'build', icon: 'cpu', title: 'Build box', text: 'engine64, 4 CPUs and 2 GiB of RAM, running on while the tab is hidden.',
    s: { image: '', mem: '64', smp: '4', ram: '2048', background: 'run' } },
  { id: 'check', icon: 'check', title: 'Check mode', text: 'Deterministic: a reference interpreter in lockstep on one vCPU. Slow; the run replays. Makes no VM of its own.',
    s: { image: '', check: '1', smp: '1' }, once: true },
  { id: 'other', icon: 'globe', title: 'Another image', text: 'By its URL: a directory with a vm.json, from wasm-vm image.', s: {}, other: true },
  { id: 'iso', icon: 'folder', title: 'Install from an ISO', text: 'The installer or live system of an arm64 Linux: its .iso on this computer, and a blank disk. Choose it, or drop it on this page.', s: {}, file: true },
  { id: 'file', icon: 'folder', title: 'A disk file', text: 'A disk image of an arm64 Linux on this computer (raw, qcow2, VMDK, VDI, VHD, VHDX), or a machine exported here (.wasmvm): choose it, or drop it on this page.', s: {}, file: true },
];
// The `image` of a new VM that has none, only blank disks and CD images, and the size of its first disk.
const NO_IMAGE = fileKey('none');
const NEW_DISK_BYTES = 16 * 2 ** 30;
// The settings with nothing chosen: the console's defaults.
const defaults = (vm = null) => ({ ...settingsOf(new URL(CONSOLE.href), vm), net: 'none' });

// The VMs in this browser (their records, vms.js) as the list shows them, and the ids of those whose
// image has another disk now.
let vms = [];
let stale = new Set();
// The VM whose settings the form shows (its record), null: of a new one, which Start makes, for the
// image picked in the form. `byUrl`: ?image= opens the VM (it's its image's default one, and the
// image is the one it was made from).
let openVm = null;
let openView = ''; // (its console's View menu's: kept)
let byUrl = false;
// Whether the visitor typed the new VM's name.
let named = false;
// The image the form was last filled for (`show`): one whose URL is still being typed isn't fetched.
let picked = null;
// The disk file a new VM is to be made of: { id (its disk's), file, handle (null: the browser gave none), size
// (of the disk in it) }. Its `image` in the form's settings is fileKey(id).
let newFile = null;

// What an image is (its vm.json): its disks, the id its default VM has, its RAM, its own display and
// its prebuilt boot snapshot. Null if it can't be read.
const bases = new Map();
function imageBase(image) {
  if (isFile(image)) return fileBase(image);
  if (!bases.has(image)) {
    bases.set(image, (async () => {
      const dir = image || 'image/';
      const json = new URL(dir.endsWith('.json') ? dir : `${dir.replace(/\/?$/, '/')}vm.json`, location.href).href;
      const response = await fetch(json).catch(() => null);
      if (!response?.ok) return null;
      const text = await response.text();
      let spec;
      let disks;
      try {
        spec = JSON.parse(text);
        disks = await disksWithIds(spec);
      } catch {
        return null;
      }
      const base = new URL('./', json).href;
      const imageHex = hex(await sha256(`image ${text}`));
      const prebuilt = await fetch(new URL('boot-snapshot.json', base), { cache: 'no-store' }).then((r) => (r.ok ? r.json() : null)).catch(() => null);
      const owner = ownerOf([json]);
      return { json, spec, base, hex: imageHex, disks, owner, id: await defaultId(imageHex, disks, owner), ram: spec.ram ?? 256,
        display: typeof spec.display === 'string' ? spec.display : null, prebuilt };
    })());
  }
  return bases.get(image);
}
// The same of a disk file, the new one or a VM's, and of a VM of blank disks (it has no disk of an image).
async function fileBase(image) {
  const vm = vms.find((vm) => imageOfVm(vm) === image);
  const of = newFile && fileKey(newFile.id) === image ? newFile : vm && fileOfVm(vm) ? vm.disks[0].base : null;
  if (!of && !vm && image !== NO_IMAGE) return null;
  return { json: null, spec: {}, base: null, hex: hex(await sha256(`image ${of?.id ?? vm?.disks[0]?.base.id}`)), disks: of ? [{ id: of.id, size: of.size, chunk_size: FILE_CHUNK }] : [], owner: '', id: null,
    ram: ownRam(image), display: null, prebuilt: null };
}
// The same with what the form's VM has of it in this browser: its snapshots, and whether it has disk
// writes.
const images = new Map();
function imageInfo(image) {
  const vm = openVm;
  const key = `${vm?.id ?? ''} ${image}`;
  if (!images.has(key)) {
    images.set(key, (async () => {
      const base = await imageBase(image);
      if (!base) return null;
      const place = vm ? { snapshots: snapshotsOf(vm), disks: storesOfVm(vm) } : { snapshots: null, disks: [] };
      const info = { ...base, place, snapshots: [], writes: await hasWrites(place.disks).catch(() => false) };
      // (An #oci= image's snapshots are of it, not of the one it boots on.)
      if (vm?.image?.oci) info.hex = vm.image.id;
      if (vm) info.snapshots = await listSnapshots(info.hex, place.snapshots).catch(() => []);
      return info;
    })());
  }
  return images.get(key);
}
const refreshSnapshots = async (image) => {
  const info = await imageInfo(image);
  if (info && openVm) info.snapshots = await listSnapshots(info.hex, info.place.snapshots).catch(() => []);
};
// An image's disks with their ids (as main.js names them).
async function disksWithIds(spec) {
  const ids = [];
  const disks = imageDisks(spec);
  for (const d of disks) {
    const id = await diskId(d);
    ids.push(ids.includes(id) ? `${id}.${ids.length}` : id);
  }
  return disks.map((d, k) => ({ ...d, id: ids[k] }));
}

// (A RadioNodeList's value = '' checks nothing: by hand.)
const setRadio = (name, value) => {
  for (const r of form.querySelectorAll(`input[type="radio"][name="${name}"]`)) r.checked = r.value === value;
};
const fill = (select, items) => select.replaceChildren(...items.map(([value, label]) => new Option(label, value)));
const imageName = (image) => IMAGES.find((i) => i.value === image)?.label ?? image;

// The form's choices that depend on the image: its RAM default, its own display.
async function imageChoices(image, s) {
  const info = await imageInfo(image);
  const own = displayOf(openVm, info?.display ?? null, info?.hex);
  const items = [[own ? '0' : '', 'Off: the console only'], ['auto', 'On, the size of the page'], ['1', 'On, 1024x768']];
  if (own && !['1', 'auto'].includes(own)) items.push([own, `On, ${own}`]);
  let display = s.display;
  if (display === '' && own) display = own;
  else if (display === '0' && !own) display = '';
  if (display && !items.some(([v]) => v === display)) items.push([display, `On, ${display}`]);
  fill($('display'), items);
  $('display').value = display;
  const def = info ? defaultRam(info.ram) : null;
  fill($('ram'), [['', `${isFile(s.image) ? 'Default' : 'The image\'s default'}${def ? ` (${def} MiB)` : ''}`], ...ramItems(s.ram)]);
  $('ram').value = s.ram;
  const disk = info?.disks[0];
  fill($('disk'), [['', `The image's${disk ? ` (${gib(disk.size)})` : ''}`],
    ...(disk ? sizesAbove(disk.size, disk.chunk_size) : []).map((n) => [String(n), gib(n)])]);
  await showSnapshots(image, s.resume);
}

let selectedSnapshot = '';
async function showSnapshots(image, pick = selectedSnapshot) {
  const info = await imageInfo(image);
  const box = byId('snapshots');
  // (Those of the disk only can't resume: "Snapshots" on the machine's card has them too.)
  const list = (info?.snapshots ?? []).filter((m) => !m.disksOnly);
  snapshotsShown = list;
  const resume = form.querySelector('input[name="boot"][value="resume"]');
  byId('boot-resume-note').textContent = list.length ? `${list.length} snapshot${list.length === 1 ? '' : 's'} of this machine in this browser` :
    'This machine has no snapshots in this browser yet (the console\'s Snapshot button takes one)';
  resume.disabled = list.length === 0 && !pick;
  if (pick === '1' && list.length) pick = list.find((m) => !m.check)?.id ?? list[0].id;
  selectedSnapshot = list.some((m) => m.id === pick) ? pick : list[0]?.id ?? '';
  box.replaceChildren(...list.map((m) => {
    const row = document.createElement('label');
    row.className = 'snap';
    const radio = Object.assign(document.createElement('input'), { type: 'radio', name: 'snapshot', value: m.id, checked: m.id === selectedSnapshot });
    radio.onchange = () => {
      selectedSnapshot = m.id;
      setRadio('boot', 'resume');
      update();
    };
    const text = document.createElement('span');
    const b = document.createElement('b');
    b.textContent = titleOf(m);
    b.dir = 'auto';
    const small = document.createElement('small');
    const dev = m.devices ?? {};
    small.textContent = `${factsOf(m)}` +
      `${dev.net ? ', network' : ''}${dev.display ? `, display ${dev.display.width}x${dev.display.height}` : ''}${dev.share ? `, share ${dev.share}${dev.shares?.length ? ` and ${dev.shares.length} more` : ''}` : ', no share'}`;
    text.append(b, small);
    const del = document.createElement('button');
    del.type = 'button';
    del.className = 'btn ghost icon';
    del.dataset.icon = 'trash';
    del.title = 'Delete this snapshot';
    del.setAttribute('aria-label', `Delete snapshot ${titleOf(m)}`);
    del.onclick = async (e) => {
      e.preventDefault();
      if (!confirm(`Delete the snapshot "${titleOf(m)}"?`)) return;
      await removeSnapshot(m.id, (await imageInfo(image)).place.snapshots).catch((err) => alert(`Deleting ${m.id}: ${err.message}`));
      await refreshSnapshots(image);
      await showSnapshots(image);
      update();
    };
    row.append(radio, text, del);
    return row;
  }));
  if (list.length === 0) {
    const none = document.createElement('div');
    none.className = 'empty';
    none.textContent = 'No snapshots of this machine yet.';
    box.append(none);
  }
}

// The form's settings (settings.js's names).
function read() {
  const image = $('image').value === 'other' ? $('image-url').value.trim() : $('image').value === 'file' ? picked : $('image').value;
  const boot = $('boot').value;
  const s = {
    vm: openVm && !byUrl ? openVm.id : '', image, ram: $('ram').value, smp: $('smp').value, mem: $('mem').value === '64' ? '64' : '', jit: $('jit').checked ? '' : '0',
    display: $('display').value, scale: $('scale').value, view: openView, gpu: $('gpu').value || '2d', kbd: $('kbd').value, desktop: $('desktop').value,
    net: $('net').value || 'none', wisp: $('wisp').value.trim(), token: $('token').value.trim(), proxy: $('proxy').value.trim(),
    hostname: $('hostname').value.trim(), exitnode: $('exitnode').value.trim(), authkey: $('authkey').value.trim(), publish: $('publish').value,
    share: $('share').value, shareDir: $('share-dir').value.trim(), shareRo: $('share').value === 'none' ? '' : $('share-ro').value,
    background: $('background').checked ? 'run' : '', prefetch: $('prefetch').checked ? '' : '0', catchup: $('catchup').checked ? '' : '0', from: $('from').value,
    check: $('check').checked ? '1' : '', fresh: boot === 'fresh' ? '1' : '', resume: boot === 'resume' ? selectedSnapshot : '', reset: $('reset').checked,
  };
  if (s.check) s.smp = '1';
  if (s.resume) {
    // (A snapshot resumes with its own engine, vCPUs and RAM, and in check mode if it was taken in it.)
    Object.assign(s, { mem: '', smp: '', ram: '' });
    s.check = currentSnapshots().find((m) => m.id === s.resume)?.check ? '1' : '';
  }
  return s;
}
let snapshotsShown = [];
const currentSnapshots = () => snapshotsShown;

// (show's options for the new VM in the form, if it's one.)
const draft = () => (openVm ? {} : { create: true, name: $('vm-name').value, disk: $('disk').value, blank: disks.blank(), cds: disks.cds(), other: $('image').value === 'other' && read().image === '' });

// The default VM of an image, if this browser has it.
async function defaultOf(image) {
  const base = await imageBase(image);
  return vms.find((vm) => (base ? vm.id === base.id : vm.default && !vm.image.oci && imageOfVm(vm) === image)) ?? null;
}

// The VM a console's URL (settingsOf's, `hash` its fragment) opens, if this browser has it.
async function vmOfUrl(s, hash) {
  if (s.vm) return vms.find((vm) => vm.id === s.vm) ?? null;
  if (!hash.has('oci')) return defaultOf(s.image);
  return vms.find((vm) => vm.default && vm.image.oci && Object.entries(vm.image.oci).every(([k, v]) => hash.get(k) === v)) ?? null;
}

// Puts settings `s` into the form: those of a VM (`s.vm`, or the image's default one), else, or with
// `create`, of a new VM, called `name`, with a disk of `disk` bytes ('': the image's size) and `blank` ones, and `cds`. `other`: of
// an image whose URL isn't given yet.
async function show(s, { create = false, name = null, disk = '', blank = [], cds = [], other = false } = {}) {
  s = { ...defaults(), ...s };
  const vm = create ? null : s.vm ? vms.find((v) => v.id === s.vm) ?? null : await defaultOf(s.image);
  if (vm) s.image = imageOfVm(vm);
  picked = s.image;
  const base = await imageBase(s.image);
  openVm = vm;
  disks.reset(blank, cds);
  byUrl = !!vm?.default && !vm.image.oci && base?.id === vm.id;
  $('vm-name').value = name ?? (other ? '' : freeName(nameText(shortImage(s.image)), vms));
  named = false;
  $('image').disabled = $('image-url').disabled = !!vm;
  if (vm) for (const c of byId('presets').children) c.classList.remove('on');
  const known = !other && IMAGES.some((i) => i.value === s.image);
  const file = isFile(s.image);
  if (!newFile || s.image !== fileKey(newFile.id) || vm) newFile = null;
  $('image').querySelector('option[value="file"]')?.remove();
  if (file) $('image').append(new Option(fileWords(), 'file'));
  $('image').value = file ? 'file' : known ? s.image : 'other';
  $('image-url').value = known || file ? '' : s.image;
  $('smp').value = s.smp;
  setRadio('mem', s.mem === '64' ? '64' : '');
  $('jit').checked = s.jit !== '0';
  $('scale').value = ['1', '2', '3', '4'].includes(s.scale) ? s.scale : '';
  openView = s.view;
  setRadio('gpu', ['2d', 'virgl', 'venus', 'virgl,venus'].includes(s.gpu) ? s.gpu : s.gpu === 'venus,virgl' ? 'virgl,venus' : '2d');
  if (s.kbd && !LAYOUT_NAMES[s.kbd]) $('kbd').append(new Option(s.kbd, s.kbd));
  $('kbd').value = s.kbd;
  $('desktop').value = desktopChoice(s.desktop);
  setRadio('net', ['none', 'fetch', 'wisp', 'tailscale'].includes(s.net) ? s.net : 'none');
  for (const k of ['wisp', 'token', 'proxy', 'hostname', 'exitnode']) $(k).value = s[k];
  $('authkey').value = s.authkey || tailscaleKey(''); // (the form has no &controlurl=)
  showPorts(s.publish);
  $('share').value = s.share;
  $('share-dir').value = s.shareDir;
  $('share-ro').value = s.shareRo ?? '';
  $('background').checked = s.background === 'run';
  $('prefetch').checked = s.prefetch !== '0';
  $('catchup').checked = s.catchup !== '0';
  $('from').value = s.from === 'disk' ? 'disk' : '';
  $('check').checked = s.check === '1';
  $('reset').checked = !!s.reset;
  setRadio('boot', s.resume ? 'resume' : s.fresh === '1' ? 'fresh' : '');
  await imageChoices(s.image, s);
  if ([...$('disk').options].some((o) => o.value === disk)) $('disk').value = disk;
  if (s.resume && !snapshotsShown.length) setRadio('boot', '');
  update();
}

// The form's disk file in words, or that there is no image.
const fileWords = () => {
  const file = openVm && fileOfVm(openVm);
  return file ? fileText(file) : newFile ? `${shown(newFile.file.name)} (a disk file)` : 'None: its own disks';
};

// Empty network fields from what this browser remembers (settings.js).
function withRemembered(s) {
  const stored = load();
  if (!s.wisp && stored.wisp) s.wisp = stored.wisp.url ?? '';
  if (s.wisp && !s.token) s.token = wispToken(s.wisp);
  if (!s.proxy && stored.proxy) s.proxy = stored.proxy;
  if (!s.hostname && stored.tailscale?.hostname) s.hostname = stored.tailscale.hostname;
  if (!s.exitnode && stored.tailscale?.exitnode) s.exitnode = stored.tailscale.exitnode;
  return s;
}
// A new VM's settings to start from: those remembered for the image, unless they're another VM's, its
// default one's.
async function settingsForNew(image) {
  const mine = (await defaultOf(image)) ? null : load().images?.[image];
  return withRemembered({ ...defaults(), ...(mine ?? {}), image });
}
// VM `vm`'s: those remembered for it, else those it was last started with, if it's the last one that
// was (from a link).
function settingsFor(vm) {
  let last = {};
  try {
    const { vm: id, href } = JSON.parse(localStorage.getItem(LAST_KEY)) ?? {};
    if (id === vm.id) last = settingsOf(new URL(href), vm);
  } catch {
    // (None.)
  }
  const mine = settingsOfVm(vm) ?? (last.check ? {} : last);
  return withRemembered({ ...defaults(vm), ...mine, vm: vm.id, image: imageOfVm(vm), check: '', fresh: '', resume: '', reset: false });
}

// Whether a start with these settings resumes the image's prebuilt boot snapshot (main.js's
// conditions), and why not.
function prebuiltNote(s, url, info) {
  if (!info?.prebuilt || openVm?.image?.oci) return null;
  const j = info.prebuilt;
  const u = new URL(url);
  const hash = new URLSearchParams(u.hash.slice(1));
  hash.delete('reset');
  const why = s.resume ? 'it resumes a snapshot' : s.fresh ? 'Boot fresh' : s.check ? 'check mode' :
    (openVm ? otherDisks(openVm, info.disks) : $('disk').value || disks.blank().length || disks.cds().length) ? 'a bigger disk or one more' :
    openVm && drivesOf(openVm).count > 0 ? 'a CD drive' :
    [...hash.keys()].length ? 'a device or a network (the URL\'s #...)' :
    ![...u.searchParams.keys()].every((k) => ['image', 'vm', 'cache', 'background', 'prefetch', 'mem', 'smp', 'ram', 'from'].includes(k)) ? 'an option (JIT, catch-up)' :
    (s.mem || '32') !== String(j.mem) ? `engine${s.mem || '32'} (the snapshot is engine${j.mem}'s)` :
    (s.smp ? s.smp !== String(j.smp) : defaultCpus() < j.smp) ? `${s.smp || defaultCpus()} vCPUs (the snapshot has ${j.smp})` :
    (s.ram ? s.ram !== String(j.ram) : defaultRam(info.ram) < j.ram) ? `${s.ram || defaultRam(info.ram)} MiB (the snapshot has ${j.ram})` :
    info.snapshots.length && !s.reset ? 'this browser has snapshots of the image' :
    info.writes && !s.reset ? 'this browser has disk writes of the image (Reset disk starts over)' : null;
  return why ? ['', `Boots from the kernel: no prebuilt boot snapshot with ${why}`] :
    ['good', `Fast start: resumes the site's prebuilt boot snapshot (${((j.bytes ?? 0) / 1e6).toFixed(0)} MB) instead of booting`];
}

const netWords = (s) => (s.net === 'fetch' ? `web only${s.proxy ? ', CORS proxy' : ''}` : s.net === 'wisp' ? `Wisp ${s.wisp.replace(/^wss?:\/\//, '').replace(/\/.*$/, '') || '?'}${s.token ? ' (token)' : ''}` :
  s.net === 'tailscale' ? `Tailscale${s.authkey ? ' (auth key)' : ' (log in)'}${s.exitnode ? `, exit ${s.exitnode}` : ''}` : 'none');
const displayWords = (s) => {
  if (!s.display || s.display === '0') return 'off';
  const gpu = { virgl: ', OpenGL', venus: ', Vulkan', 'virgl,venus': ', OpenGL and Vulkan' }[s.gpu] ?? '';
  return `${s.display === '1' ? '1024x768' : s.display === 'auto' ? 'the page\'s size' : s.display}${gpu}`;
};
const formName = () => (openVm ? vmName(openVm) : nameText($('vm-name').value) || 'New VM');
const short = (s) => [formName(), `engine${s.mem || '32'}`, `${s.smp || defaultCpus()} vCPU${(s.smp || defaultCpus()) === '1' || (s.smp || defaultCpus()) === 1 ? '' : 's'}`,
  s.display && s.display !== '0' ? (s.desktop === 'xfce' ? 'XFCE' : 'display') : null, s.net !== 'none' ? netWords(s) : 'no network', s.check ? 'check mode' : null,
  s.resume ? 'resume' : null].filter((x) => x).join(' · ');

let lastUpdate = 0;
// The form's state: what applies, what's wrong, the URL, the summary and the notes.
async function update() {
  const n = ++lastUpdate;
  const s = read();
  byId('f-image-url').hidden = $('image').value !== 'other';
  byId('f-name-box').hidden = !!openVm;
  byId('f-file-box').hidden = !newFile;
  byId('create').hidden = !!openVm || !!s.check;
  byId('setup-what').textContent = openVm ? `Settings of ${vmName(openVm)}` : 'New VM: settings';
  const displayOn = !!s.display && s.display !== '0';
  for (const r of form.querySelectorAll('input[name="gpu"]')) r.disabled = !displayOn || (s.check && r.value !== '2d') || (!!s.resume && r.value !== '2d');
  $('kbd').disabled = !displayOn;
  $('desktop').disabled = !displayOn;
  byId('f-scale-box').hidden = s.display !== 'auto';
  for (const k of ['fetch', 'wisp', 'tailscale']) byId(`net-${k}`).hidden = s.net !== k;
  byId('net-ports').hidden = !PORTS_NETS.includes(s.net);
  for (const k of PORTS_NETS) byId(`net-ports-${k}`).hidden = s.net !== k;
  byId('f-share-dir-box').hidden = s.share !== 'opfs';
  $('share-ro').disabled = s.share === 'none';
  $('smp').disabled = !!s.check || !!s.resume;
  $('ram').disabled = !!s.resume;
  for (const r of form.querySelectorAll('input[name="mem"]')) r.disabled = !!s.resume;
  $('check').disabled = !!s.resume;
  if (s.check) $('smp').value = '1';
  byId('snapshots').hidden = $('boot').value !== 'resume';
  const bad = problem(s) || (s.image === '' && $('image').value === 'other' ? 'the image needs a URL' : '') ||
    ($('boot').value === 'resume' && !s.resume ? 'pick the snapshot to resume' : '') ||
    (openVm && stale.has(openVm.id) ? 'the site has another image now, which this machine\'s disk writes don\'t fit. Make a new VM' : '');
  const url = bad || (!openVm && isFile(s.image)) ? '' : settingsUrl(s, CONSOLE);
  byId('url').value = url;
  byId('problem').hidden = !bad;
  byId('problem').textContent = bad ? `Fix this first: ${bad}` : '';
  for (const id of ['start', 'start-top', 'start-dock', 'create']) byId(id).disabled = !!bad;
  // The summary.
  const typing = s.image !== picked;
  const info = typing ? null : await imageInfo(s.image);
  if (n !== lastUpdate) return;
  byId('f-disk-box').hidden = !!openVm || !info?.disks.length;
  disks.show({ vm: openVm, state: openVm ? list.state(openVm.id) ?? 'off' : 'off', images: info?.disks.length ?? 0,
    off: openVm && stale.has(openVm.id) ? 'The site has another image now: this machine can\'t start' : s.check && !openVm ? 'Check mode runs on the image\'s disks' : '' });
  shares.show({ vm: openVm, state: openVm ? list.state(openVm.id) ?? 'off' : 'off', off: s.check ? 'Check mode doesn\'t have them' : '',
    first: s.share === 'none' ? null : s.share !== 'opfs' ? { kind: s.share } : !s.shareDir && elsewhere(s.image) ? { kind: 'own' } : { kind: 'opfs', dir: s.shareDir || 'share' } });
  const more = s.check || s.share === 'none' ? [] : sharesOf(openVm);
  const inside = openVm ? openVm.disks.filter((d) => d.readOnly).map((d) => d.base) : disks.cds();
  byId('f-from-box').hidden = inside.length === 0;
  const ramDefault = info ? defaultRam(info.ram) : null;
  const snap = s.resume ? currentSnapshots().find((m) => m.id === s.resume) : null;
  const rows = [
    [openVm ? 'VM' : 'New VM', formName()],
    ['Image', isFile(s.image) ? fileWords() : openVm?.image.oci ? `OCI image ${shown(openVm.image.oci.oci)}` : imageName(s.image) || '(its URL)'],
    ['Engine', snap ? `engine${snap.mem} (the snapshot's)` : `engine${s.mem || '32'}${s.mem === '64' ? ' (Memory64)' : ''}${s.jit === '0' ? ', no JIT' : ''}`],
    ['CPUs', snap ? `${snap.smp} (the snapshot's)` : s.smp ? s.smp : `${defaultCpus()} (this device's default)`],
    ['RAM', snap ? `${snap.ram} MiB (the snapshot's)` : s.ram ? `${s.ram} MiB` : `${ramDefault ?? '?'} MiB (${isFile(s.image) ? 'the default' : 'the image\'s'})`],
    ...(openVm ? [['Disk', openVm.disks.filter((d) => !d.readOnly).map((d) => gib(d.size)).join(', ')], ['CD/DVD', inside.map((d) => shown(d.file.name)).join(', ')]] :
      info ? [['Disk', [...info.disks.map((d, k) => (k === 0 && Number($('disk').value)) || d.size), ...disks.blank()].map(gib).join(', ')], ['CD/DVD', inside.map((d) => shown(d.file.name)).join(', ')]] : [])
      .filter(([, sizes]) => sizes),
    ['Display', displayWords(s)],
    ['Network', netWords(s)],
    ['Shared folder', (s.share === 'none' ? 'none' : s.share === 'own' || (s.share === 'opfs' && !s.shareDir && elsewhere(s.image)) ? 'the image\'s own, in the browser\'s storage' : s.share === 'pick' ? 'a folder on this device' : `the browser's storage (${s.shareDir || 'share'})`) +
      (s.shareRo ? ', read-only' : '') + (more.length ? `, and ${more.length} more` : '')],
    ['Start', s.resume ? `resume ${s.resume}` : s.fresh ? 'boot fresh' : inside.length > 0 ? (s.from === 'disk' ? 'from the disk' : 'from the CD/DVD image') : 'start'],
  ];
  const opts = [s.background ? 'runs while hidden' : null, s.prefetch === '0' ? 'no prefetch' : null, s.catchup === '0' ? 'no clock catch-up' : null,
    s.check ? 'check mode' : null, s.reset ? 'reset disk first' : null].filter((x) => x);
  if (opts.length) rows.push(['Options', opts.join(', ')]);
  byId('summary').replaceChildren(...rows.flatMap(([k, v]) => [Object.assign(document.createElement('dt'), { textContent: k }),
    Object.assign(document.createElement('dd'), { textContent: v })]));
  const notes = [];
  if (openVm && ['running', 'open'].includes(list.state(openVm.id))) notes.push(['warn', 'It\'s open in another tab: here too, this one would keep its disk writes in memory only']);
  const bigger = !openVm && $('disk').value;
  const own = bigger || (!openVm && (disks.blank().length > 0 || disks.cds().length > 0));
  if (url && !openVm && (own || vms.some((vm) => vm.id === info?.id))) {
    notes.push(['', `Start makes a new machine with a disk of its own. The link opens ${own ? 'one with the image\'s disks as they are' : 'the first one of this image'}`]);
  }
  if (bigger) notes.push(['', 'The disk is bigger, not yet the filesystem on it: cloud images grow it at boot, in others resize2fs /dev/vda does it']);
  if (!openVm && isFile(s.image)) notes.push(['', 'A link can\'t have a file of your computer in it: this machine gets a link of its own once it\'s made, for this browser only']);
  if (typing) notes.push(['', 'Press Enter or leave the field to read the image']);
  else if (!info && s.image !== '') notes.push(['warn', 'This image\'s vm.json can\'t be read from here: the console says why when it starts']);
  if (url && info) {
    const p = prebuiltNote(s, url, info);
    if (p) notes.push(p);
  }
  if (ramNote(s.ram)) notes.push(['warn', ramNote(s.ram)]);
  if (s.net === 'tailscale') notes.push(['', s.authkey ? 'The auth key stays in this tab only: it isn\'t in the link nor stored' : 'Without an auth key the console shows Tailscale\'s login']);
  const lna = netHint(s);
  if (lna) notes.push([lna.level, lna.text]);
  if (s.net === 'wisp' && s.token) notes.push(['', 'The token isn\'t in the link: this browser keeps it (this tab, and the remembered settings), and it goes to the Wisp server only, in the WebSocket\'s handshake']);
  if (s.share === 'pick') notes.push(['', 'The console asks for the folder when it starts']);
  if (displayOn && s.gpu.includes('venus') && !navigator.gpu) notes.push(['warn', 'This browser has no WebGPU: no Vulkan']);
  if (displayOn && s.gpu.includes('virgl') && !virglLikely()) notes.push(['warn', 'This browser has no WebGL 2 in a worker: no OpenGL']);
  if (s.check) notes.push(['', 'Check mode runs one vCPU in lockstep with a reference interpreter: much slower, and the run replays exactly']);
  if (s.background) notes.push(['', 'The machine keeps using the CPU while the tab is hidden']);
  if (s.reset) notes.push(['warn', 'Reset disk: this machine\'s disk writes and snapshots in this browser are discarded first']);
  if (snap) {
    const d = snap.devices ?? {};
    const want = { net: s.net !== 'none', display: displayOn, share: s.share !== 'none' };
    const diff = [d.net !== want.net ? (d.net ? 'a network' : 'no network') : null, !!d.display !== want.display ? (d.display ? 'a display' : 'no display') : null,
      (d.share !== null && d.share !== undefined) !== want.share ? (d.share ? 'a shared folder' : 'no shared folder') : null].filter((x) => x);
    if (diff.length) notes.push(['warn', `The snapshot was taken with ${diff.join(', ')}: a resume needs the same devices`]);
  }
  byId('notes').replaceChildren(...notes.map(([cls, text]) => Object.assign(document.createElement('li'), { className: cls, textContent: text })));
  const what = short(s);
  byId('dock-what').textContent = what;
  byId('start-top-what').textContent = what;
}

// Whether an image is another site's, which gets a shared folder of its own by default.
function elsewhere(image) {
  if (isFile(image)) return false;
  try {
    return ownerOf([image]) !== '';
  } catch {
    return false; // (a URL still being typed)
  }
}

// The Wisp server's or the CORS proxy's URL, if the network has one.
const netUrl = (s) => (s.net === 'wisp' ? s.wisp : s.net === 'fetch' ? s.proxy : '') || '';

// Chrome's Local Network Access permissions as known now (lna.js), the notes again when they change.
const lnaStates = watchLocalNetwork(() => update());

// A note about the server's URL from a page on the web: mixed content, Local Network Access.
function netHint(s) {
  const url = netUrl(s);
  return url ? lnaHint(s.net === 'wisp' ? 'the Wisp server' : 'the CORS proxy', url, knownState(url, lnaStates)) : null;
}

// Makes the new VM of the form, for `s.image`: the image's default one if this browser hasn't it yet
// and its disks are the image's, else another. Returns its record, null if there can't be one (the
// image's vm.json can't be read: the console says why; or nothing can be stored: its machine runs
// without).
async function makeVm(s) {
  if (newFile) return makeFileVm(newFile);
  if (s.image === NO_IMAGE) {
    return createVm({ image: null, disks: [], blank: disks.blank(), cds: disks.cds(), name: nameText($('vm-name').value) || freeName('Linux', await listVms()) });
  }
  const base = await imageBase(s.image);
  if (!base) return null;
  const of = { image: { url: s.image, id: base.hex }, disks: base.disks, owner: base.owner };
  const own = nameText(shortImage(s.image));
  // (What an older page left of the image is that default one's.)
  if (!(await defaultOf(s.image)) && (await leftOf(base))) await openDefault({ ...of, name: own });
  vms = await listVms();
  const name = nameText($('vm-name').value) || freeName(own, vms);
  const size = Number($('disk').value) || null;
  const blank = disks.blank();
  const cds = disks.cds();
  if (size || blank.length || cds.length || (await defaultOf(s.image))) return createVm({ ...of, name, size, blank, cds });
  const vm = await openDefault({ ...of, name });
  return vm.unsaved ? null : vm;
}

// The new VM of a disk file, with its handle kept or the file copied, as chosen. Null if the copy was stopped.
async function makeFileVm({ id, file, handle, size }) {
  const copy = !handle || $('file-mode').value === 'copy';
  const of = { name: file.name, size: file.size, lastModified: file.lastModified, ...(copy ? { copy } : {}) };
  const make = async () => createVm({ image: null, disks: [{ id, size, chunk_size: FILE_CHUNK, of }], size: Number($('disk').value) || null, blank: disks.blank(), cds: disks.cds(),
    name: nameText($('vm-name').value) || freeName(nameText(fileTitle(file)), await listVms()) });
  // (So that no tab takes the file for a lost one before there's a VM of it.)
  const locks = navigator.locks;
  const keeping = (f) => (locks ? locks.request(fileLock(id), f) : f());
  if (!copy) {
    return keeping(async () => {
      await keepHandle(id, handle);
      return make();
    });
  }
  let vm = null;
  const name = shown(file.name);
  await ask({ title: `Copying ${name}`, ok: 'Copy', now: true, stoppable: true, lines: [`It takes at most ${gib(size)} in the browser's storage; empty parts of the disk take nothing.`],
    act: (_, { say, signal }) => keeping(async () => {
      await copyIn(file, id, { signal, say: (share) => say(`Copying: ${Math.floor(100 * share)}%`) });
      vm = await make();
    }) });
  return vm;
}
const fileTitle = (file) => file.name.replace(/\.(iso|img|raw|image|bin|dd|qcow2?|vmdk|vdi|vhdx?|vpc)$/i, '') || file.name;

// Whether a page from before there were VMs left disk writes or snapshots of the image.
async function leftOf(base) {
  const place = await defaultPlace({ image: { id: base.hex }, disks: base.disks, owner: base.owner });
  return (await hasWrites(place.disks).catch(() => false)) || (await listSnapshots(base.hex, place.snapshots)).length > 0;
}

// Start: the VM made if it's a new one, the settings remembered for it (`keep`), the secrets into this tab (a Wisp token, a Tailscale key), then
// the console (`restore`: the id of a snapshot whose disk goes back first). A server on this device or the local network, from a page on the web: Chrome's
// prompt for it now (lna.js askLocalNetwork), while the user is here, and the console after the answer.
let starting = false;
async function start(s = read(), { keep = true, restore = null, asked = false } = {}) {
  if (starting) return;
  const bad = problem(s);
  if (bad || byId('start').disabled || ($('boot').value === 'resume' && !s.resume)) {
    byId('problem').scrollIntoView({ behavior: 'smooth', block: 'center' });
    return;
  }
  if (s.reset && !confirm('Discard this machine\'s disk writes and snapshots in this browser, and start from its disk as it is?')) return;
  starting = true;
  try {
    if (openVm && (restore || s.resume) && !asked && !(await mayGoBack(openVm, restore ?? s.resume))) return;
    await startNow(s, keep, restore);
  } catch (e) {
    byId('problem').hidden = false;
    byId('problem').textContent = `It can't start: ${e.message}`;
    byId('problem').scrollIntoView({ behavior: 'smooth', block: 'center' });
  } finally {
    starting = false;
  }
}
// VM `vm` going back to snapshot `id`: asks first if that loses what's on its disks now. Returns whether to go on.
async function mayGoBack({ id: vmId }, id) {
  const vm = await readVm(vmId);
  if (!vm) return true;
  const list = await vmSnapshots(vm);
  const m = list.find((x) => x.id === id);
  // (Suspended, it's in a snapshot; running in another tab, it stays there.)
  if (!m || vmState(vm, await heldLocks(), list) !== 'off' || leftOffAs(vm, list) === m || savedDisks(vm, list)) return true;
  if (!(await hasWrites(storesOfVm(vm)).catch(() => true))) return true;
  return askBack(m, () => takeOff(vmId, { name: nextName(list) }));
}

// A snapshot of the disks of VM `id`, which is off, named and noted as `about` says.
async function takeOff(id, about) {
  const save = async () => {
    const vm = await finishMove(id);
    if (!vm) throw new Error('This machine was deleted in another tab');
    const list = await vmSnapshots(vm);
    if (suspendedAs(vm, list)) throw new Error('The machine is suspended: resume it first');
    const disks = await imageDisksNow(vm);
    // (Without an image: as main.js names it, by the disk under its own.)
    const imageId = vm.image?.id ?? hex(await sha256(`image ${vm.disks[0]?.base.id}`));
    const m = await saveDisks({ disks: vmDisks(vm, disks), place: placeOf(vm, disks), meta: { id: newId(), created: Date.now(), imageId,
      image: vm.image?.oci?.oci ?? vm.image?.url ?? fileOfVm(vm)?.name ?? vm.name, parents: known(vm.at, list), source: sourceOf(vm, list), ...about, devices: { disks: vm.disks.length } } });
    await cameFrom(id, m);
    return m;
  };
  // (It isn't deleted meanwhile, nor do its disks change.)
  return navigator.locks ? navigator.locks.request(vmLock(id), { mode: 'shared' }, save) : save();
}

// The form's new VM made: settings `s` and the form are its from now on. Returns whether there is one.
async function madeVm(s) {
  const vm = await makeVm(s);
  if (!vm) return false;
  openVm = vm;
  newFile = null;
  byUrl = !!vm.default;
  s.vm = byUrl ? '' : vm.id;
  return true;
}

// "Create without starting": the new VM into the list, with its settings.
async function create() {
  if (starting) return;
  starting = true;
  try {
    const s = read();
    if (!(await madeVm(s))) {
      if (newFile) return; // (Stopped.)
      throw new Error('the image can\'t be read, or this browser stores nothing for this site');
    }
    await remember(s);
    await list.refresh();
    await show(settingsFor(openVm));
    const start = byId('vm-list').querySelector(`[data-vm="${openVm.id}"] button`);
    start?.focus({ preventScroll: true });
    start?.scrollIntoView({ behavior: 'smooth', block: 'center' });
  } catch (e) {
    byId('problem').hidden = false;
    byId('problem').textContent = `It can't be made: ${e.message}`;
  } finally {
    starting = false;
  }
}

async function startNow(s, keep, restore) {
  if (!openVm && !(await madeVm(s)) && isFile(s.image)) return; // (Stopped.)
  if (keep) await remember(s);
  keepSecrets(s, settingsUrl(s, CONSOLE));
  const url = netUrl(s);
  if (url && knownState(url, lnaStates) === 'prompt') {
    byId('notes').prepend(Object.assign(document.createElement('li'), { className: 'warn',
      textContent: 'Chrome asks whether this page may reach the server: answer its prompt (Allow lets the console connect)' }));
    await askLocalNetwork(url, { timeoutMs: 60_000 });
  }
  const target = settingsUrl(s, CONSOLE, { restore });
  // (The visitor's own choice: the console doesn't ask about it as about a link, trust.js.)
  markOwn(target);
  location.assign(target);
}

// The form's network, for a new VM. (The ports into the guest stay with the machine they were chosen for.)
function sameNet() {
  const { net, wisp, token, proxy, authkey, exitnode, hostname } = read();
  return { net, wisp, token, proxy, authkey, exitnode, hostname };
}

// The disk file `file` (a File) into the form, as a new VM, or, if it's a CD or DVD image, a new VM that starts
// from it. `handle`: its FileSystemFileHandle, if the browser gave one. `cd`: only a CD will do, for the form's
// machine (disklist.js).
async function openFile(file, handle = null, cd = false) {
  if (starting) return;
  const kind = cd ? null : await exportKind(file).catch(() => null);
  if (kind === VM) {
    await openVmFile(file);
    return;
  }
  if (kind === SNAPSHOT) {
    await ask({ title: 'A snapshot, not a disk', lines: [`${shown(file.name)} is a snapshot of a machine. Start the machine it is of, and drop the file on its console.`] });
    return;
  }
  const reader = new DiskFile(file);
  let size;
  let isCd;
  try {
    ({ size, cd: isCd } = await reader.opened);
  } catch (e) {
    await ask({ title: 'This file can\'t be opened', lines: [`${shown(e.message)}.`] });
    return;
  } finally {
    reader.close();
  }
  if (isCd) {
    await disks.insert(file, handle, size, cd ? null : async () => {
      await show({ ...defaults(), ...sameNet(), image: NO_IMAGE }, { create: true, name: freeName(nameText(fileTitle(file)), vms), blank: [NEW_DISK_BYTES] });
      showNew(true);
      for (const c of byId('presets').children) c.classList.toggle('on', c.dataset.preset === 'iso');
      showForm();
    });
    return;
  }
  if (cd) {
    await ask({ title: 'This isn\'t a CD or DVD image', lines: [`There's no ISO 9660 or UDF filesystem in ${shown(file.name)}. "A disk file" above opens a disk image.`] });
    return;
  }
  newFile = { id: newFileId(), file, handle, size };
  setRadio('file-mode', handle ? 'use' : 'copy');
  form.querySelector('input[name="file-mode"][value="use"]').disabled = !handle;
  byId('f-file-use').textContent = handle ? 'Read as the machine needs it; the browser may ask for it again. It can\'t be moved or changed' :
    'Not here: this browser doesn\'t let the page come back to a file (Chrome and Edge do)';
  await show({ ...defaults(), ...sameNet(), image: fileKey(newFile.id) }, { create: true, name: freeName(nameText(fileTitle(file)), vms) });
  showNew(true);
  for (const c of byId('presets').children) c.classList.toggle('on', c.dataset.preset === 'file');
  showForm();
}

// The machine in `file` (a File, export.js), after a look at what it is: a file can be anybody's.
async function openVmFile(file) {
  let vm;
  try {
    vm = await readVmFile(file);
  } catch (e) {
    await ask({ title: 'This machine can\'t be opened', lines: [`${shown(file.name)}: ${e.message}.`] });
    return;
  }
  const url = vm.image && imageKey(vm.image.url);
  const other = vm.image ? ownerOf([url]) : '';
  const oci = vm.image?.oci?.oci;
  // (Another site isn't asked for anything until the machine starts.)
  const here = vm.image && !oci && !other ? await imageBase(url) : null;
  const fits = !vm.image || oci || other || (here && vm.disks.filter((d) => !d.base.blank).every((d, k) => here.disks[k]?.id === d.base.id));
  const bytes = vm.disks.reduce((n, d) => n + d.size, 0);
  const lines = [
    oci ? `Runs the OCI image ${shown(oci)}${other ? `, started by an image from ${shown(other)}, not this site` : ''}.` : other ? `Runs an image from ${shown(other)}, not this site: ${shown(url)}.` :
      vm.image ? `Runs ${IMAGES.some((i) => i.value === url) ? `this site's image "${imageName(url)}"` : `the image ${shown(url)}`}.` : vm.disks[0].base.file ? `Its disk is a copy of ${shown(vm.disks[0].base.file.name)}, which is in the file.` : 'It has only its own disks, no image.',
    `${vm.disks.length} disk${vm.disks.length === 1 ? '' : 's'}${bytes ? ` (${gib(bytes)})` : ''}${vm.snapshots ? `, ${vm.snapshots} snapshot${vm.snapshots === 1 ? '' : 's'}` : ''}${vm.suspended ? '. It\'s suspended, and goes on from there' : ''}.`,
    ...(vm.autoSnapshots ? [`Takes snapshots by itself: ${EVERY[vm.autoSnapshots.every].text.toLowerCase()}, the last ${vm.autoSnapshots.keep === 1 ? 'one' : vm.autoSnapshots.keep} kept.`] : []),
    ...(fits ? [] : [here ? 'This site has another image now, or never had the machine\'s: it can\'t start here.' : 'This site doesn\'t have that image: it can\'t start here.']),
  ];
  // What the machine reached where it's from: the visitor's own here.
  const { net = 'none', share = other ? 'own' : 'opfs', shareRo = '', publish = '' } = vm.settings ?? {};
  const nets = { fetch: 'the web', wisp: 'your Wisp server', tailscale: 'your tailnet' };
  const reached = [nets[net], share === 'opfs' ? `your shared folder${shareRo ? ' (read-only)' : ''}` : share === 'pick' ? 'a folder on this device' : null, publish && nets[net] ? 'ports into it' : null].filter((t) => t);
  const reach = document.createElement('input');
  Object.assign(reach, { type: 'checkbox', id: 'ask-reach' });
  const box = document.createElement('label');
  box.className = 'ask-check';
  const text = document.createElement('span');
  text.textContent = `Let it reach what it did: ${reached.join(', ')}${vm.suspended ? '. Without them it can only boot, not go on from where it was' : ''}`;
  box.append(reach, text);
  let made = null;
  await ask({ title: 'Open a machine', name: freeName(vm.name, vms), ok: 'Open', stoppable: true, lines, more: reached.length ? [box] : [], act: async (typed, { say, signal }) => {
    const name = nameText(typed);
    if (!name) throw new Error('A machine needs a name.');
    made = await importVm(file, { name, reach: reach.checked, signal, say: (share) => say(`Reading: ${Math.floor(100 * share)}%`) });
    await list.refresh();
  } });
  if (!made) return;
  const start = byId('vm-list').querySelector(`[data-vm="${made.id}"] button`);
  start?.focus({ preventScroll: true });
  start?.scrollIntoView({ behavior: 'smooth', block: 'center' });
}

async function chooseFile(cd = false) {
  if (!canKeep()) {
    byId(cd ? 'cd-file' : 'disk-file').click();
    return;
  }
  const [handle] = await showOpenFilePicker({ id: 'wasm-vm-disk' }).catch((e) => {
    if (e.name !== 'AbortError') throw e;
    return [];
  });
  if (handle) await openFile(await handle.getFile(), handle, cd);
}

// Files dropped anywhere on the page.
function dropFiles() {
  const box = byId('drop');
  const files = (e) => e.dataTransfer?.types.includes('Files');
  // (Every element that gets under the files takes them, too: a drop goes only to what took the last of these events,
  // and the page may be scrolling.)
  addEventListener('dragenter', (e) => {
    if (files(e)) e.preventDefault();
  });
  addEventListener('dragover', (e) => {
    if (!files(e)) return;
    e.preventDefault();
    box.hidden = byId('ask').open;
  });
  addEventListener('dragleave', (e) => {
    if (!e.relatedTarget) box.hidden = true;
  });
  addEventListener('drop', async (e) => {
    box.hidden = true;
    if (!files(e)) return;
    e.preventDefault();
    if (byId('ask').open) return;
    // (Both have to be asked for before the event is over.)
    const items = [...e.dataTransfer.items].filter((i) => i.kind === 'file');
    const file = items[0]?.getAsFile();
    const handle = await items[0]?.getAsFileSystemHandle?.()?.catch(() => null);
    if (items.length !== 1 || !file || handle?.kind === 'directory') {
      await ask({ title: 'One disk file at a time', lines: ['Drop a single disk image or exported machine to make a machine of it, or a CD/DVD image (.iso) to start one from it.'] });
      return;
    }
    await openFile(file, handle ?? null);
  });
}

function presets() {
  const box = byId('presets');
  box.replaceChildren(...PRESETS.map((p) => {
    const card = document.createElement('div');
    card.className = 'preset';
    card.dataset.preset = p.id;
    const ico = document.createElement('span');
    ico.className = 'ico';
    ico.dataset.icon = p.icon;
    const title = document.createElement('b');
    title.textContent = p.title;
    const text = document.createElement('small');
    text.textContent = p.text;
    const acts = document.createElement('div');
    acts.className = 'acts';
    const settings = () => ({ ...defaults(), ...sameNet(), ...p.s });
    const go = document.createElement('button');
    go.type = 'button';
    go.className = 'btn primary';
    go.dataset.icon = 'play';
    go.textContent = 'Start';
    go.onclick = async (e) => {
      e.stopPropagation();
      if (starting) return;
      await show(settings(), p.once ? {} : { create: true, name: freeName(p.title, vms) });
      start(read(), { keep: !p.once });
    };
    const edit = document.createElement('button');
    edit.type = 'button';
    edit.className = 'btn';
    edit.textContent = p.other || p.file ? 'Choose' : 'Customize';
    for (const b of [go, edit]) b.setAttribute('aria-label', `${b.textContent}: ${p.title}`);
    const customize = async () => {
      if (p.file) {
        await chooseFile();
        return;
      }
      await show(settings(), p.once ? {} : { create: true, name: p.other ? null : freeName(p.title, vms), other: !!p.other });
      for (const c of box.children) c.classList.toggle('on', c === card);
      showForm();
      if (p.other) $('image-url').focus({ preventScroll: true });
    };
    edit.onclick = (e) => {
      e.stopPropagation();
      customize();
    };
    card.onclick = customize;
    acts.append(...(p.other || p.file ? [edit] : [go, edit]));
    card.append(ico, title, text, acts);
    return card;
  }));
}

const showForm = () => form.scrollIntoView({ behavior: 'smooth', block: 'start' });

// "New VM" is open while there is no VM, and after its button.
let newOpen = false;
function showNew(open) {
  newOpen = open;
  byId('new').hidden = vms.length > 0 && !open;
  byId('new-button').setAttribute('aria-expanded', String(!byId('new').hidden));
}

const list = vmList(byId('vm-list'), {
  imageName: (url) => (imageKey(url) === '' || IMAGES.some((i) => i.value === url) ? imageName(imageKey(url)) : shown(url)),
  stale: (vm) => stale.has(vm.id),
  start: async (vm, snapshot) => {
    if (starting) return;
    await show({ ...settingsFor(vm), resume: snapshot?.id ?? '' });
    // (Its snapshot is of an image from before an update: its disk is as it was then.)
    if (snapshot && read().resume !== snapshot.id) {
      setRadio('boot', '');
      await update();
    }
    start();
  },
  resume: async (vm, snapshot) => {
    if (starting) return;
    await show({ ...settingsFor(vm), resume: snapshot.id });
    if (read().resume !== snapshot.id) throw new Error('It can\'t resume: it was taken with the image from before an update of the site');
    if (!(await mayGoBack(vm, snapshot.id))) return;
    byId('snaps').close();
    await start(read(), { asked: true });
  },
  restore: async (vm, snapshot) => {
    if (starting) return;
    await show(settingsFor(vm));
    if (!(await mayGoBack(vm, snapshot.id))) return;
    byId('snaps').close();
    await start(read(), { restore: snapshot.id, asked: true });
  },
  take: ({ id }, about) => takeOff(id, about),
  disksOf: async (vm, asking) => {
    let specs;
    if (fileOfVm(vm)) {
      const d = vm.disks[0];
      specs = [await fileDisk(d, d.base.file.copy ? null : await askFile(d.base, asking))];
    } else if (!vm.image) {
      specs = [];
    } else if (vm.image.oci) {
      specs = [await pulledDisk(vm.disks[0].base.id)];
      if (!specs[0]) throw new Error('Its OCI image isn\'t in this browser now: start the machine once, which pulls it again');
    } else {
      const base = await imageBase(imageKey(vm.image.url));
      if (!base) throw new Error('Its image can\'t be read now: try again once its site can be reached');
      specs = base.disks.map((d) => ({ ...d, base: base.base }));
    }
    placeOf(vm, specs);
    return vmDisks(vm, specs);
  },
  settings: async (vm) => {
    await show(settingsFor(vm));
    showForm();
    form.querySelector('select:enabled').focus({ preventScroll: true });
  },
  changed: (now) => {
    vms = now;
    byId('vms').hidden = vms.length === 0;
    showNew(newOpen);
    if (openVm) openVm = vms.find((vm) => vm.id === openVm.id) ?? openVm;
    images.clear();
    if (shownOnce) update();
    checkImages();
  },
  removed: async (vm, left) => {
    // (An image's default VM's are remembered by the image, not in the record that is gone.)
    if (vm.default && !vm.image.oci && !sharesSettings(vm, left)) await forgetSettings({ vm: '', image: imageOfVm(vm) });
    try {
      if (JSON.parse(localStorage.getItem(LAST_KEY))?.vm === vm.id) localStorage.removeItem(LAST_KEY);
    } catch {
      // (Storage off.)
    }
    vms = left;
    if (openVm?.id === vm.id) await showFirst();
  },
});

// The disks of VM `vm`'s image as they are now (vms.js openDefault's), without the blank ones after them. (A
// pulled OCI image isn't here to ask, but its record says it all, as a disk file's does.)
async function imageDisksNow(vm) {
  if (!vm.image || vm.image.oci) return imageDisksOf(vm).map((d) => ({ id: d.base.id, size: d.base.size ?? d.size, chunk_size: d.chunkSize, chunks: [] }));
  const base = await imageBase(imageKey(vm.image.url));
  if (!base) throw new Error('Its image can\'t be read now: try again once its site can be reached');
  return base.disks;
}

// Which VMs' images have another disk now (the site was updated): only the site's own are asked, no
// other site hears of this visit.
async function checkImages() {
  const now = new Set();
  for (const vm of vms) {
    if (!vm.image) continue;
    const url = imageOfVm(vm);
    if (vm.owner || vm.image.oci || ownerOf([url]) !== '') continue;
    const base = await imageBase(url);
    if (base && !sameImageDisks(vm, base.disks)) now.add(vm.id);
  }
  if ([...now].sort().join() === [...stale].sort().join()) return;
  stale = now;
  await list.refresh();
}

// The disks of the form's machine, or of the new one.
const disks = diskList({ update: () => update(), changed: () => list.refresh(), choose: () => chooseFile(true) });
// Its shared folders besides the first one.
const shares = shareList({ list: byId('shares'), add: byId('share-add'), why: byId('shares-why'), ask, changed: () => list.refresh() });

// What the form shows by itself: the VM that ran last, else a new one of the site's image.
let shownOnce = false;
async function showFirst() {
  const first = vms.find((vm) => !stale.has(vm.id)) ?? vms[0];
  if (first) await show(settingsFor(first));
  else if (await imageBase('')) await show(await settingsForNew(''), { create: true });
  else await show(withRemembered(defaults()), { create: true, other: true });
}

// An image of the site that an older page left disk writes or snapshots of, from before there were
// VMs: its default VM, as if it had been opened (vms.js: only a record is written).
async function adopt(image) {
  const base = await imageBase(image);
  if (!base || (await defaultOf(image)) || !(await leftOf(base))) return;
  await openDefault({ image: { url: image, id: base.hex }, disks: base.disks, owner: base.owner, name: nameText(shortImage(image)) });
  await list.refresh();
}

async function main() {
  themeButton(byId('theme'));
  // Isolation for the console, ahead of it (as main.js would, with a reload).
  if (!crossOriginIsolated && isSecureContext && navigator.serviceWorker && !navigator.serviceWorker.controller) {
    navigator.serviceWorker.register('sw.js').catch((e) => console.info(`sw: ${e.message}`));
  }
  // The form's fixed choices.
  fill($('image'), [...IMAGES.map((i) => [i.value, i.label]), ['other', 'Another image (its URL)']]);
  const smp = [['', `Default (${defaultCpus()}: this device has ${cores} core${cores === 1 ? '' : 's'})`]];
  for (let c = 1; c <= MAX_CPUS; c++) smp.push([String(c), String(c)]);
  fill($('smp'), smp);
  fill($('kbd'), [['', 'Automatic (this computer\'s, else US)'], ...Object.entries(LAYOUT_NAMES).map(([k, name]) => [k, `${name} (${k})`])]);
  if (!window.showDirectoryPicker) $('share').querySelector('option[value="pick"]').disabled = true;
  presets();
  for (const clean of [removeHalfCopies, removeLostFiles, finishMoves, forgetFolders]) clean().catch((e) => console.warn(`vms: ${e.message}`));
  dropFiles();
  for (const cd of [false, true]) {
    byId(cd ? 'cd-file' : 'disk-file').onchange = (e) => {
      const [file] = e.target.files;
      e.target.value = '';
      if (file) openFile(file, null, cd);
    };
  }
  // A server without the site's demo (wasm-vm serve --kernel, --bare): its console.
  await list.refresh();
  const demo = await imageBase('');
  if (!demo) {
    const has = async (url) => (await fetch(url, { method: 'HEAD' }).catch(() => null))?.ok;
    if ((await has('kernel')) || (await has('bare.elf'))) {
      location.replace(CONSOLE.href);
      return;
    }
    byId('serve-note').hidden = false;
    byId('serve-note').textContent = 'This server has no image/ (its vm.json): pick "Another image" and give its URL.';
  }
  for (const option of $('image').options) {
    if (option.value && option.value !== 'other') imageBase(option.value).then((i) => (option.disabled = i === null));
  }
  if (!demo) $('image').querySelector('option[value=""]').disabled = true;
  await adopt('').catch((e) => console.warn(`vms: ${e.message}`));
  // What to show first: the console's machine (handed over), else the one that ran last.
  let handed = null;
  try {
    handed = sessionStorage.getItem(SETUP_KEY);
    sessionStorage.removeItem(SETUP_KEY);
  } catch {}
  if (handed) {
    const url = new URL(handed);
    const vm = await vmOfUrl(settingsOf(url), new URLSearchParams(url.hash.slice(1)));
    const s = withRemembered({ ...settingsOf(url, vm), fresh: '', resume: '', reset: false });
    await show({ ...s, vm: vm?.id ?? '' }, vm ? {} : { create: true });
  } else {
    await showFirst();
  }
  shownOnce = true;
  for (const { value } of IMAGES) if (value) adopt(value).catch((e) => console.warn(`vms: ${e.message}`));
  form.addEventListener('input', () => update());
  form.addEventListener('change', async (e) => {
    const name = e.target.name;
    if (name === 'image' && e.target.value === 'other') {
      // (Its URL first.)
      byId('f-image-url').hidden = false;
      $('image-url').focus();
      update();
      return;
    }
    if (name === 'image' || name === 'image-url') {
      const image = read().image;
      const typed = named ? $('vm-name').value : null;
      if (image !== '' || name === 'image') await show(await settingsForNew(image), { create: true, name: typed, blank: disks.blank(), cds: disks.cds() });
      else update();
      named = typed !== null;
      return;
    }
    if (name === 'vm-name') named = e.target.value.trim() !== '';
    // More RAM than engine32 takes: engine64.
    if (name === 'ram' && engineFor(e.target.value) === '64') setRadio('mem', '64');
    if (name === 'check' && e.target.checked) {
      $('smp').value = '1';
      setRadio('gpu', '2d');
    }
    if (name === 'boot' && e.target.value === 'resume') await showSnapshots(read().image);
    update();
  });
  form.addEventListener('submit', (e) => {
    e.preventDefault();
    start();
  });
  for (const id of ['start', 'start-top', 'start-dock']) byId(id).onclick = () => start();
  byId('create').onclick = create;
  byId('copy').onclick = async () => {
    const b = byId('copy');
    try {
      await navigator.clipboard.writeText(byId('url').value);
    } catch {
      byId('url').select();
      document.execCommand?.('copy');
    }
    b.textContent = 'Copied';
    setTimeout(() => (b.textContent = 'Copy link'), 1500);
  };
  byId('defaults').onclick = async () => {
    const s = read();
    if (openVm) await forgetSettings(s);
    await show(withRemembered({ ...defaults(openVm), vm: s.vm, image: s.image }), draft());
  };
  byId('new-button').onclick = () => {
    const open = byId('new').hidden;
    showNew(open);
    if (!open) return;
    byId('new').scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    byId('presets').querySelector('button').focus({ preventScroll: true });
  };
  // Back from the console with the browser's Back (a page from the cache): its snapshots may be new.
  addEventListener('pageshow', async (e) => {
    if (!e.persisted) return;
    images.clear();
    await list.refresh();
    await show(read(), draft());
  });
}

window.vmLanding = { read, url: () => byId('url').value, show, start, openFile, ready: main() };
