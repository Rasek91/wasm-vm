// The settings, as the page's own URL options (main.js's list): the console's "Settings" panel
// (the image, RAM, vCPUs, engine, JIT, display, GPU, keyboard layout, desktop, network and shared
// directory, as a form that builds ?image=, ?ram=, ?smp=, ?mem=, ?jit=, #display=, &gpu=, &kbd=,
// &desktop=, #net=, #wisp=, &publish=, #share=, &ro= and goes to that URL), and the start
// page's (landing.js: all of them, and ?check=, ?background=, ?prefetch=, ?catchup=, ?fresh=, ?resume=, #reset too).
// An image with a display of its own (vm.json's "display": the desktop demo) gets it by default,
// written into the URL; its "Off" is #display=0. The URL stays the configuration: it can
// be bookmarked or shared, and options in it win.
//
// Remembered (localStorage, this browser only): the settings last applied, per image (not check mode
// nor the one-shot ones: fresh, resume, reset), and the Wisp
// server's URL and token, the CORS proxy and the Tailscale host name and exit node. A visit to the
// page without any of these options (only ?image=, or nothing) gets that image's remembered ones
// put into its URL before it starts ("Reset to defaults" forgets them). They're those of the image's
// default VM (vms.js); another VM (?vm=<id>) has its own, in its record, for a visit with only ?vm=.
// Secrets are never in the URL. The Wisp token goes to the console in this tab's sessionStorage
// (net.js keepWispToken, for that server's URL), and is remembered with the settings; the console
// takes the tab's, else the remembered one, for the same server (net.js wispToken). A Tailscale
// auth key is never put into localStorage: it stays in this tab's sessionStorage, for its
// coordination server only (tailnet.js tailscaleKey).

import { MAX_RAM, defaultRam, engineFor, hasMemory64, ramWarning } from './device.js';
import { FILE_RAM } from './diskfile.js';
import { LAYOUT_NAMES, validKbd } from './keymap.js';
import { parseForwards, portsTable } from './forward.js';
import { askLocalNetwork, knownState, lnaHint, watchLocalNetwork } from './lna.js';
import { keepWispToken, wispToken } from './net.js';
import { guestPath } from './opfs.js';
import { controlUrlOf, keepTailscaleKey, tailscaleKey } from './tailnet.js';
import { acceptedList, forget, markOwn } from './trust.js';
import { displayOf, fileOfVm, readVm, updateVm } from './vms.js';

const STORE = 'wasm-vm-settings';
// The site's images (build/site.sh): the default is image/.
export const IMAGES = [
  { value: '', label: 'Demo: Alpine Linux, console (small)' },
  { value: 'desktop/', label: 'Desktop: Alpine with Weston or XFCE, OpenGL and Vulkan' },
];
// An image's short name, from its URL (as ?image= has it).
export const shortImage = (image) => (image === '' ? 'Terminal' : image === 'desktop/' ? 'Desktop' : image.replace(/\/?vm\.json$|\/$/, '').split('/').pop() || image);
const RAM_CHOICES = [128, 256, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192, 12288];
// Phones: more than this rarely fits (the browser's memory for a tab); the page says so if it doesn't.
const PHONE_RAM = 1024;

// The RAM select's options ([value, label]) after the image's default, with `value` among them.
export function ramItems(value) {
  const label = (r) => `${r} MiB${phone() && r > PHONE_RAM ? ' (may not fit on a phone)' : engineFor(r) === '64' ? ' (engine64)' : ''}`;
  const items = RAM_CHOICES.map((r) => [String(r), label(r)]);
  if (value && !RAM_CHOICES.includes(Number(value))) items.push([value, `${value} MiB`]);
  return items;
}

// What to say about that much RAM on this device, or ''.
export const ramNote = (ram) => (phone() && Number(ram) > PHONE_RAM ? `more than ${PHONE_RAM} MiB of RAM may not fit into a phone's browser` : ramWarning(ram));

export const MAX_CPUS = 8;
// The search options the panel sets, and the fragment's: everything else in the URL stays.
const SEARCH_KEYS = ['vm', 'image', 'ram', 'smp'];
const HASH_KEYS = ['display', 'scale', 'view', 'gpu', 'kbd', 'desktop', 'net', 'wisp', 'token', 'proxy', 'authkey', 'exitnode', 'hostname', 'share', 'ro', 'publish'];
// A network's own extra options: kept while the network stays the same kind.
const NET_EXTRAS = { fetch: ['ports', 'proxyhosts'], wisp: ['dns', 'ipv6'], tailscale: ['controlurl', 'dns', 'ipv6', 'tsverbose'] };
// The networks through which others can reach the guest (#publish=, forward.js).
export const PORTS_NETS = ['wisp', 'tailscale'];
// One-shot search options: not carried into another configuration.
const ONE_SHOT = ['resume', 'restore', 'import', 'replay'];
// Search options set only when the settings have them (the console's panel has the first two, the
// start page all): name -> the value that is the default (not written).
// (`from`: 'disk' if the machine doesn't start from a CD or DVD image in it.)
const EXTRA = { mem: '32', jit: '1', check: '0', background: '', prefetch: '1', catchup: '1', from: '', fresh: '0', resume: '' };

// A phone: a screen under 600 CSS px on its short side (as main.js).
export const phone = () => Math.min(window.screen.width, window.screen.height) < 600;

// The default vCPU count: the host's cores, at most 4 (2 on a phone), for a kernel's boot.
export function defaultCpus() {
  const cores = navigator.hardwareConcurrency || 1;
  return Math.max(1, Math.min(cores, phone() ? 2 : 4));
}

export function load() {
  try {
    return JSON.parse(localStorage.getItem(STORE)) ?? {};
  } catch {
    return {};
  }
}

function save(stored) {
  try {
    localStorage.setItem(STORE, JSON.stringify(stored));
  } catch {
    // (storage off: nothing remembered)
  }
}

// The desktop at boot (&desktop=): '' Weston (the default; also 1 and weston), xfce, 0 none.
export const desktopChoice = (value) => (value === 'xfce' || value === '0' ? value : '');

// What names VM `vm`'s image, as settings have it (`image`): its URL's imageKey, or for a VM without one (of a
// disk file, or of blank disks: vms.js) a name that is no URL a page could fetch. `isFile`: whether it's such
// a one.
const FILE_KEY = 'file:';
export const fileKey = (id) => `${FILE_KEY}${id}`;
export const isFile = (image) => image.startsWith(FILE_KEY);
// Such a one's default RAM in MiB: a disk file's, or what the installers and live systems of big distributions
// need (Ubuntu's and Fedora's; Alpine's and Debian's do with less).
export const ownRam = (image) => (image.startsWith(fileKey('file-')) ? FILE_RAM : 2048);
export const imageOfVm = (vm) => (vm.image ? imageKey(vm.image.url) : fileKey(vm.disks[0]?.base.id));

export const imageKey = (image) => (image === null || image === 'image/' || image === 'image' ? '' : image);

// The settings in a URL (a Location or URL), VM `vm`'s (its record) if it's that one's.
export function settingsOf(url, vm = null) {
  const search = new URLSearchParams(url.search);
  const hash = new URLSearchParams(url.hash.slice(1));
  const net = hash.get('net') ?? (hash.has('wisp') ? 'wisp' : 'none');
  const share = hash.get('share');
  const s = {
    // (?vm=: the VM's id; its image is in its record, not in the URL.)
    vm: search.get('vm') ?? '',
    image: imageKey(search.get('image')),
    ram: search.get('ram') ?? '',
    smp: search.get('smp') ?? '',
    display: hash.has('display') ? hash.get('display') || '1' : '',
    scale: hash.get('scale') ?? '',
    view: hash.get('view') ?? '',
    gpu: hash.get('gpu') ?? '2d',
    kbd: hash.get('kbd') ?? '',
    desktop: desktopChoice(hash.get('desktop')),
    net,
    wisp: hash.get('wisp') ?? '',
    token: hash.get('token') ?? '',
    proxy: hash.get('proxy') ?? '',
    hostname: hash.get('hostname') ?? '',
    exitnode: hash.get('exitnode') ?? '',
    authkey: hash.get('authkey') ?? '',
    publish: hash.get('publish') ?? '',
    // (Without #share= the page shares OPFS's share, another site's image its own: main.js; #share=off
    // is none, and a VM with `noShare` has none.)
    share: share === 'off' || (share === null && vm?.noShare) ? 'none' : share === 'own' ? 'own' : share?.startsWith('pick') ? 'pick' : 'opfs',
    shareDir: share?.startsWith('opfs:') ? share.slice(5) : '',
    shareRo: share !== 'off' && hash.get('ro') === '1' ? '1' : '',
    // (The extra search options as their URL has them, '' for the default.)
    ...Object.fromEntries(Object.entries(EXTRA).map(([k, def]) => [k, search.has(k) && search.get(k) !== def ? search.get(k) : ''])),
    reset: hash.has('reset'),
  };
  // (As the console picks it: main.js.)
  if (!search.has('mem') && !s.resume && engineFor(s.ram) === '64') s.mem = '64';
  return s;
}

// Why no guest gets the OPFS directory `dir` (the form's: '' is the default one), or ''.
function shareProblem(dir) {
  try {
    if (dir !== '') guestPath(dir);
    return '';
  } catch (e) {
    return e.message;
  }
}

// What's wrong with these settings (in the page's own limits), or ''. (memory64: device.js.)
export function problem(s, memory64 = hasMemory64()) {
  if (s.ram !== '' && !(/^\d+$/.test(s.ram) && Number(s.ram) >= 16 && Number(s.ram) <= MAX_RAM[64])) return `RAM must be 16 to ${MAX_RAM[64]} MiB`;
  if (s.smp !== '' && !(/^\d+$/.test(s.smp) && Number(s.smp) >= 1 && Number(s.smp) <= MAX_CPUS)) return `CPUs must be 1 to ${MAX_CPUS}`;
  if (s.kbd && !validKbd(s.kbd)) return 'the keyboard layout: an xkb layout name (us, de, hu, de-nodeadkeys, ...)';
  if (s.image !== '' && /^\s|\s$/.test(s.image)) return 'the image URL has spaces around it';
  if (s.net === 'wisp' && !/^wss?:\/\/[^\s/]+/.test(s.wisp)) return 'the Wisp server needs a ws:// or wss:// URL';
  if (s.net === 'fetch' && s.proxy && !/^https?:\/\/\S+$/.test(s.proxy)) return 'the CORS proxy must be an http:// or https:// URL';
  if (s.net === 'tailscale') {
    if (/[\s#&]/.test(s.authkey)) return 'the auth key must be a Tailscale auth key (tskey-...)';
    if (s.hostname && !/^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/.test(s.hostname)) return 'the host name: letters, digits and -, up to 63';
    if (/\s/.test(s.exitnode)) return 'the exit node: a name, a Tailscale IP or auto';
  }
  if (PORTS_NETS.includes(s.net)) {
    try {
      parseForwards(s.publish);
    } catch (e) {
      return e.message;
    }
  }
  if (s.share === 'opfs' && /[#&]/.test(s.shareDir)) return 'the folder name has # or &';
  if (s.share === 'opfs' && shareProblem(s.shareDir)) return shareProblem(s.shareDir);
  if (s.mem && !['32', '64'].includes(s.mem)) return 'the engine is engine32 or engine64';
  if (s.mem === '64' && !memory64) return `this browser can't run engine64 (it has no Memory64): pick engine32${Number(s.ram) > MAX_RAM[32] ? ` and at most ${MAX_RAM[32]} MiB of RAM` : ''}`;
  if (s.mem !== '64' && Number(s.ram) > MAX_RAM[32]) return `more than ${MAX_RAM[32]} MiB of RAM needs engine64`;
  const gpu3d = !!s.display && s.display !== '0' && s.gpu && s.gpu !== '2d';
  if (s.check === '1') {
    if (s.smp && s.smp !== '1') return 'check mode runs one vCPU: CPUs must be 1';
    if (gpu3d) return 'check mode has no 3D renderer (the host\'s GPU isn\'t deterministic): 3D must be none';
  }
  if (s.resume && gpu3d) return 'a snapshot resumes without the 3D renderer: 3D must be none';
  return '';
}

// URLSearchParams as text for a URL. (They encode ':' and '/' too: the page reads them either way, but a
// URL to read and share is nicer without.)
export const tidyUrl = (p) => p.toString().replace(/%3A/gi, ':').replace(/%2F/gi, '/').replace(/%2C/gi, ',').replace(/(^|&)reset=(?=&|$)/, '$1reset');

// The URL for these settings, from `from` (the page's URL): the options the panel doesn't set stay.
// No secret goes into it (keepSecrets keeps them for the console), and an old one in `from` goes.
// `restore`: a snapshot's id, to boot with its disk.
export function settingsUrl(s, from = location, { restore = null } = {}) {
  const search = new URLSearchParams(from.search);
  const hash = new URLSearchParams(from.hash.slice(1));
  const oldNet = hash.get('net') ?? (hash.has('wisp') ? 'wisp' : 'none');
  for (const k of [...SEARCH_KEYS, ...ONE_SHOT]) search.delete(k);
  for (const k of [...HASH_KEYS, 'reset']) hash.delete(k);
  if (oldNet !== s.net) for (const k of NET_EXTRAS[oldNet] ?? []) hash.delete(k);
  if (s.share === 'none') hash.delete('tag');
  if (s.vm) search.set('vm', s.vm);
  else if (s.image) search.set('image', s.image);
  if (s.ram) search.set('ram', s.ram);
  if (s.smp) search.set('smp', s.smp);
  if (s.display === '0') {
    hash.set('display', '0');
    hash.delete('render');
  } else if (s.display) {
    hash.set('display', s.display);
    if (s.display === 'auto' && s.scale) hash.set('scale', s.scale);
    if (s.display !== 'auto' && s.view === '100') hash.set('view', s.view);
    if (s.gpu && s.gpu !== '2d') hash.set('gpu', s.gpu);
    if (s.kbd) hash.set('kbd', s.kbd);
    if (desktopChoice(s.desktop)) hash.set('desktop', desktopChoice(s.desktop));
  } else {
    hash.delete('render');
  }
  if (s.net === 'fetch') {
    hash.set('net', 'fetch');
    if (s.proxy) hash.set('proxy', s.proxy);
  } else if (s.net === 'wisp') {
    hash.set('wisp', s.wisp);
  } else if (s.net === 'tailscale') {
    hash.set('net', 'tailscale');
    if (s.hostname) hash.set('hostname', s.hostname);
    if (s.exitnode) hash.set('exitnode', s.exitnode);
  }
  if (PORTS_NETS.includes(s.net) && s.publish) hash.set('publish', s.publish);
  if (s.share === 'none') hash.set('share', 'off');
  else if (s.share === 'opfs' && s.shareDir) hash.set('share', `opfs:${s.shareDir}`);
  else if (s.share === 'pick' || s.share === 'own') hash.set('share', s.share);
  if (s.share !== 'none' && s.shareRo) hash.set('ro', '1');
  for (const [k, def] of Object.entries(EXTRA)) {
    if (!(k in s)) continue;
    search.delete(k);
    if (s[k] && s[k] !== def) search.set(k, s[k]);
  }
  if (restore) search.set('restore', restore);
  if (s.reset) hash.set('reset', '');
  const q = tidyUrl(search);
  const h = tidyUrl(hash);
  return `${from.origin}${from.pathname}${q ? `?${q}` : ''}${h ? `#${h}` : ''}`;
}

// Whether VM `vm`'s settings are the ones remembered for its image: the default VM's, as before
// there were VMs (an #oci= image's never were: they're in the record, like the other VMs').
const byImage = (vm) => !!vm.default && !vm.image?.oci;

// The settings remembered for VM `vm` (its record), or undefined.
export const settingsOfVm = (vm) => (byImage(vm) ? load().images?.[imageOfVm(vm)] : vm.settings) ?? undefined;

// Whether another of `vms` has the settings of VM `vm`: one image's default VMs do, the one from
// before the image changed and the one after.
export const sharesSettings = (vm, vms) => byImage(vm) && vms.some((v) => v.id !== vm.id && byImage(v) && imageOfVm(v) === imageOfVm(vm));

// Before main.js reads its URL: a visit without any of the panel's options gets the remembered
// settings of the image, or of the VM of ?vm= (`vm`: its record), into its URL
// (history.replaceState: no reload). Returns null if it didn't, else { refused }: '', or why the
// machine starts without the remembered shared folder (one remembered before the page refused its
// name: the other settings still count).
export function applyRemembered(vm = null) {
  const search = new URLSearchParams(location.search);
  if ([...search.keys()].some((k) => k !== (vm ? 'vm' : 'image')) || location.hash.length > 1) return null;
  const stored = load();
  const image = vm ? imageOfVm(vm) : imageKey(search.get('image'));
  const remembered = vm ? settingsOfVm(vm) : stored.images?.[image];
  if (!remembered) return null;
  const s = { ...settingsOf(location, vm), ...remembered, vm: vm?.id ?? '', image, check: '', fresh: '', resume: '', reset: false };
  if (s.net === 'wisp') s.wisp = stored.wisp?.url ?? '';
  if (s.net === 'fetch') s.proxy = stored.proxy ?? '';
  if (s.net === 'tailscale') Object.assign(s, { hostname: stored.tailscale?.hostname ?? '', exitnode: stored.tailscale?.exitnode ?? '' });
  const refused = s.share === 'opfs' ? shareProblem(s.shareDir) : '';
  if (refused) s.share = 'none';
  if (problem(s)) return null;
  const url = settingsUrl(s);
  if (url === location.href) return null;
  history.replaceState(null, '', url);
  return { refused };
}

// What the visitor's settings have used, which a link may use without a question (trust.js): the
// servers, and the shared folder of `image`, or of the VM `vm` (its record), as #share= has it, read-only or not, and its ports
// into the guest as #publish= does, with the network they are of.
export function usedBefore(image, vm = null) {
  const stored = load();
  const { net, share, shareDir, shareRo, publish } = (vm ? settingsOfVm(vm) : stored.images?.[imageKey(image)]) ?? {};
  return { servers: [stored.wisp?.url, stored.proxy].filter((s) => s), share: share === 'opfs' && shareDir ? `opfs:${shareDir}` : share, ...(shareRo ? { readOnly: true } : {}),
    publish: PORTS_NETS.includes(net) ? publish ?? '' : '', publishNet: net ?? '' };
}

// The settings of `s` that are the machine's own, and those of EXTRA that are remembered with them.
const KEPT = ['mem', 'jit', 'background', 'prefetch', 'catchup', 'from'];
const own = ({ ram, smp, display, scale, view = '', gpu, kbd, desktop, net, share, shareDir, shareRo = '', publish }) => ({ ram, smp, display, scale, view, gpu, kbd, desktop, net, share, shareDir, shareRo, publish });

// Remembers for VM `vm` what it starts from (`from`), with the settings it has, or else runs with.
export async function rememberFrom(vm, from) {
  const now = settingsOf(location);
  const mine = { ...(settingsOfVm(vm) ?? { ...own(now), ...Object.fromEntries(KEPT.map((k) => [k, now[k]])) }), from };
  if (!byImage(vm)) {
    await updateVm(vm.id, (r) => ({ ...r, settings: mine })).catch((e) => console.warn(`settings: not remembered: ${e.message}`));
    return;
  }
  const stored = load();
  save({ ...stored, images: { ...stored.images, [imageOfVm(vm)]: mine } });
}

// Remembers settings `s` for the image, or for the VM `s.vm`.
export async function remember(s) {
  const vm = s.vm ? await readVm(s.vm).catch(() => null) : null;
  const image = vm ? imageOfVm(vm) : s.image;
  const mine = own(s);
  // (Those of the start page only are kept when the console's panel doesn't set them; check mode and the
  // one-shot ones aren't remembered.)
  const old = (vm ? settingsOfVm(vm) : load().images?.[image]) ?? {};
  for (const k of KEPT) mine[k] = k in s ? s[k] : old[k] ?? '';
  // (The visitor gave the machine the page's default folder, which no URL names: it's its default too from now on.)
  const mayShare = mine.share === 'opfs' && !mine.shareDir;
  if (vm && !byImage(vm)) await updateVm(vm.id, ({ noShare, ...r }) => ({ ...r, ...(noShare && !mayShare ? { noShare } : {}), settings: mine })).catch((e) => console.warn(`settings: not remembered: ${e.message}`));
  const stored = load();
  if (vm ? byImage(vm) : !s.vm) stored.images = { ...stored.images, [image]: mine };
  if (s.net === 'wisp') stored.wisp = { url: s.wisp, token: s.token };
  if (s.net === 'fetch') stored.proxy = s.proxy;
  if (s.net === 'tailscale') stored.tailscale = { hostname: s.hostname, exitnode: s.exitnode };
  save(stored);
}

// Remembers what the console's View menu chose for VM `vm` (its record): `chosen` is { display, view },
// the other settings stay. Not for a machine whose display is from its URL alone: neither its settings have
// one nor its image (`own`).
export async function rememberView(vm, chosen, own) {
  const { display } = settingsOfVm(vm) ?? {};
  if (!own && (!display || display === '0')) return;
  if (!byImage(vm)) return updateVm(vm.id, (r) => ({ ...r, settings: { ...r.settings, ...chosen } }));
  const stored = load();
  const image = imageOfVm(vm);
  save({ ...stored, images: { ...stored.images, [image]: { ...stored.images?.[image], ...chosen } } });
}

// Forgets the settings remembered for the image, or for the VM `s.vm`.
export async function forgetSettings(s) {
  const vm = s.vm ? await readVm(s.vm).catch(() => null) : null;
  if (vm && !byImage(vm)) {
    await updateVm(vm.id, (r) => ({ ...r, settings: null })).catch((e) => console.warn(`settings: not forgotten: ${e.message}`));
    return;
  }
  if (s.vm && !vm) return;
  const stored = load();
  if (stored.images) delete stored.images[vm ? imageOfVm(vm) : s.image];
  save(stored);
}

// The secrets of settings `s`, for the console they start at `url` (this tab's sessionStorage, as
// net.js and tailnet.js read them): the Wisp token and the Tailscale auth key, each for its server.
export function keepSecrets(s, url) {
  try {
    if (s.net === 'wisp') keepWispToken(s.wisp, s.token);
    keepTailscaleKey(controlUrlOf(new URL(url)), s.net === 'tailscale' ? s.authkey : '');
  } catch {
    // (storage off: the console goes without them)
  }
}

// Goes to `url`, the visitor's own settings (trust.js: not a link to ask about): a reload when only
// the fragment changes (assigning that only scrolls).
function go(url) {
  markOwn(url);
  const next = new URL(url);
  if (next.pathname === location.pathname && next.search === location.search) {
    history.pushState(null, '', url);
    location.reload();
  } else {
    location.assign(url);
  }
}

export const virglLikely = () => {
  try {
    return typeof OffscreenCanvas !== 'undefined' && !!new OffscreenCanvas(1, 1).getContext('webgl2');
  } catch {
    return false;
  }
};

// The panel: `dialog` is console.html's #settings, opened by `button`. `current` gives what the
// running page resolved ({ ram, smp, display (its image's) } or null), `onClose` runs when it closes. `vm`: the record of
// the page's ?vm=, whose settings these are then (its image stays).
export function settingsPanel(dialog, button, { current = () => null, onClose = () => {}, vm = null } = {}) {
  const form = dialog.querySelector('form');
  const $ = (name) => form.elements[name];
  const out = dialog.querySelector('#settings-url');
  const why = dialog.querySelector('#settings-problem');
  const note = dialog.querySelector('#settings-note');
  const cores = navigator.hardwareConcurrency || 1;
  const imageDefaults = new Map();
  const showPorts = portsTable(dialog.querySelector('#settings-ports-table'));
  // The Wisp server's or the CORS proxy's URL, and Chrome's Local Network Access permissions as
  // known now (lna.js): the hints again when they change.
  const netUrl = (s) => (s.net === 'wisp' ? s.wisp : s.net === 'fetch' ? s.proxy : '') || '';
  const lnaStates = watchLocalNetwork(() => dialog.open && update());

  const fill = (select, items) => {
    select.replaceChildren(...items.map(([value, label]) => new Option(label, value)));
  };
  let view = ''; // (the View menu's, as it is)
  const read = () => ({
    vm: vm?.id ?? '',
    image: vm ? imageOfVm(vm) : $('image').value === 'other' ? $('image-url').value.trim() : $('image').value,
    ram: $('ram').value,
    smp: $('smp').value,
    mem: $('mem').value,
    jit: $('jit').value,
    display: $('display').value,
    scale: $('scale').value,
    view,
    gpu: $('gpu').value,
    kbd: $('kbd').value,
    desktop: $('desktop').value,
    net: $('net').value,
    wisp: $('wisp').value.trim(),
    token: $('token').value.trim(),
    proxy: $('proxy').value.trim(),
    hostname: $('hostname').value.trim(),
    exitnode: $('exitnode').value.trim(),
    authkey: $('authkey').value.trim(),
    publish: $('publish').value,
    share: $('share').value,
    shareDir: $('share-dir').value.trim(),
    shareRo: $('share').value === 'none' ? '' : $('share-ro').value,
  });

  // The image's own RAM size, for "the image's default", and its display (its vm.json): null if
  // it isn't there.
  const imageSpec = async (image) => {
    if (isFile(image)) return { ram: defaultRam(ownRam(image)), display: null };
    if (!imageDefaults.has(image)) {
      const dir = image || 'image/';
      const json = dir.endsWith('.json') ? dir : `${dir.replace(/\/?$/, '/')}vm.json`;
      imageDefaults.set(image, fetch(new URL(json, location.href)).then((r) => (r.ok ? r.json() : null))
        .then((j) => j && { ram: defaultRam(j.ram ?? 256), display: typeof j.display === 'string' ? j.display : null }).catch(() => null));
    }
    return imageDefaults.get(image);
  };
  const ramDefault = async (image) => (await imageSpec(image))?.ram ?? null;

  const update = () => {
    const s = read();
    dialog.querySelector('#settings-image-url').hidden = $('image').value !== 'other';
    const on = !!s.display && s.display !== '0';
    $('gpu').disabled = !on;
    $('kbd').disabled = !on;
    $('desktop').disabled = !on;
    dialog.querySelector('#settings-scale').hidden = s.display !== 'auto';
    for (const [name, on] of [['wisp', s.net === 'wisp'], ['fetch', s.net === 'fetch'], ['tailscale', s.net === 'tailscale'], ['opfs', s.share === 'opfs'], ['ports', PORTS_NETS.includes(s.net)],
      ...PORTS_NETS.map((net) => [`ports-${net}`, s.net === net])]) {
      dialog.querySelector(`#settings-${name}`).hidden = !on;
    }
    const bad = problem(s);
    why.textContent = bad;
    form.elements.apply.disabled = !!bad;
    out.value = bad ? '' : settingsUrl(s);
    const hints = [];
    if (ramNote(s.ram)) hints.push(ramNote(s.ram));
    if (s.net === 'tailscale' && s.authkey) hints.push(`the auth key stays in this tab only, for ${controlUrlOf(location) || 'Tailscale\'s own server'}: it isn't in the URL above nor stored`);
    const url = netUrl(s);
    const lna = url && lnaHint(s.net === 'wisp' ? 'the Wisp server' : 'the CORS proxy', url, knownState(url, lnaStates), { button: 'Apply' });
    if (lna) hints.push(lna.text.replace(/^(The|This|An) /, (w) => w.toLowerCase()));
    if (s.net === 'wisp' && s.token) hints.push('the token is kept in this browser (this tab, and the remembered settings), never in the URL above');
    if (s.net === 'tailscale' && !s.authkey) hints.push('without an auth key the bar shows a "Log in to Tailscale" link');
    $('share-ro').disabled = s.share === 'none';
    if (s.share === 'pick') hints.push('the page asks for the folder when it starts');
    if (s.gpu !== '2d' && s.display && s.gpu.includes('venus') && !navigator.gpu) hints.push('this browser has no WebGPU: no Vulkan');
    if (s.gpu !== '2d' && s.display && s.gpu.includes('virgl') && !virglLikely()) hints.push('this browser has no WebGL 2 in a worker: no OpenGL');
    note.textContent = hints.join('; ');
  };

  // The display's choices: an image with a display of its own has it on by default (in the URL),
  // and its Off is 0.
  const displayChoices = (own, value) => {
    const items = [[own ? '0' : '', 'Off: the terminal only'], ['auto', 'On, the size of the page'], ['1', 'On, 1024x768']];
    if (own && !['1', 'auto'].includes(own)) items.push([own, `On, ${own}`]);
    if (value === '' && own) value = own;
    else if (value === '0' && !own) value = '';
    if (value && !items.some(([v]) => v === value)) items.push([value, `On, ${value}`]);
    fill($('display'), items);
    $('display').value = value;
  };

  // The image's RAM choices: its default first; and its display's.
  const ramChoices = async (image, value, display = $('display').value) => {
    const spec = await imageSpec(image);
    // (This page's machine: what it has from the image, main.js's ownDisplay.)
    const here = vm || image === settingsOf(location).image ? current()?.display : null;
    displayChoices(spec?.display ? here ?? displayOf(null, spec.display) : null, display);
    const def = spec?.ram ?? null;
    fill($('ram'), [['', `${isFile(image) ? 'Default' : 'The image\'s default'}${def ? ` (${def} MiB)` : ''}`], ...ramItems(value)]);
    $('ram').value = value;
    update();
  };

  const show = (s) => {
    const known = IMAGES.some((i) => i.value === s.image);
    const file = vm && fileOfVm(vm);
    const ownDisks = vm && !vm.image;
    if (ownDisks) $('image').replaceChildren(new Option(file?.name ?? 'None: its own disks', 'file'));
    $('image').value = ownDisks ? 'file' : known ? s.image : 'other';
    $('image-url').value = known || ownDisks ? '' : s.image;
    $('image').disabled = $('image-url').disabled = !!vm;
    const smpItems = [['', `Default (${defaultCpus()}: this device has ${cores} core${cores === 1 ? '' : 's'})`]];
    for (let n = 1; n <= MAX_CPUS; n++) smpItems.push([String(n), String(n)]);
    fill($('smp'), smpItems);
    $('smp').value = s.smp;
    view = s.view;
    $('mem').value = s.mem === '64' ? '64' : '';
    $('jit').value = s.jit === '0' ? '0' : '';
    displayChoices(null, s.display);
    $('scale').value = ['1', '2', '3', '4'].includes(s.scale) ? s.scale : '';
    $('gpu').value = ['2d', 'virgl', 'venus', 'virgl,venus'].includes(s.gpu) ? s.gpu : s.gpu === 'venus,virgl' ? 'virgl,venus' : '2d';
    const kbdItems = [['', 'Automatic (this computer\'s, else US)'], ...Object.entries(LAYOUT_NAMES).map(([k, name]) => [k, `${name} (${k})`])];
    if (s.kbd && !LAYOUT_NAMES[s.kbd]) kbdItems.push([s.kbd, s.kbd]);
    fill($('kbd'), kbdItems);
    $('kbd').value = s.kbd;
    $('desktop').value = desktopChoice(s.desktop);
    $('net').value = s.net;
    $('wisp').value = s.wisp;
    $('token').value = s.token;
    $('proxy').value = s.proxy;
    $('hostname').value = s.hostname;
    $('exitnode').value = s.exitnode;
    $('authkey').value = s.authkey || tailscaleKey(controlUrlOf(location));
    showPorts(s.publish);
    $('share').value = s.share;
    $('share-dir').value = s.shareDir;
    $('share-ro').value = s.shareRo ?? '';
    ramChoices(s.image, s.ram, s.display);
  };

  // Empty fields of the network from what's remembered.
  const withRemembered = (s) => {
    const stored = load();
    if (!s.wisp && stored.wisp) s.wisp = stored.wisp.url ?? '';
    if (s.wisp && !s.token) s.token = wispToken(s.wisp);
    if (!s.proxy && stored.proxy) s.proxy = stored.proxy;
    if (!s.hostname && stored.tailscale?.hostname) s.hostname = stored.tailscale.hostname;
    if (!s.exitnode && stored.tailscale?.exitnode) s.exitnode = stored.tailscale.exitnode;
    return s;
  };

  if (!window.showDirectoryPicker) $('share').querySelector('option[value="pick"]').disabled = true;
  fill($('image'), [...IMAGES.map((i) => [i.value, i.label]), ['other', 'Another image (its URL)']]);
  // The site's desktop image may not be there (wasm-vm serve --image serves one image).
  const probeImages = () => {
    for (const option of $('image').options) {
      if (!option.value || option.value === 'other') continue;
      ramDefault(option.value).then((ram) => {
        option.disabled = ram === null && option.value !== $('image').value;
      });
    }
  };

  form.addEventListener('input', update);
  form.addEventListener('change', (e) => {
    // More RAM than engine32 takes: engine64.
    if (e.target.name === 'ram' && engineFor(e.target.value) === '64') {
      $('mem').value = '64';
      update();
    }
    // Another image: its remembered settings, if any.
    if (e.target.name !== 'image' && e.target.name !== 'image-url') return;
    const image = read().image;
    const mine = load().images?.[image];
    if (mine) show(withRemembered({ ...read(), ...mine, image }));
    else ramChoices(image, '', '');
  });
  form.elements.copy.onclick = async () => {
    out.select();
    try {
      await navigator.clipboard.writeText(out.value);
      form.elements.copy.textContent = 'Copied';
    } catch {
      document.execCommand?.('copy');
    }
    setTimeout(() => (form.elements.copy.textContent = 'Copy'), 1500);
  };
  form.elements.cancel.onclick = () => dialog.close();
  form.elements.defaults.onclick = async () => {
    await forgetSettings(read());
    show(withRemembered({ ...settingsOf(new URL(location.origin + location.pathname), vm), image: read().image, net: 'none' }));
  };
  form.onsubmit = async (e) => {
    e.preventDefault();
    const s = read();
    if (problem(s)) return;
    await remember(s);
    keepSecrets(s, settingsUrl(s));
    // (A server on this device or the local network: Chrome's prompt for it now, lna.js.)
    const url = netUrl(s);
    if (url && knownState(url, lnaStates) === 'prompt') {
      note.textContent = 'Chrome asks whether this page may reach the server: answer its prompt';
      await askLocalNetwork(url, { timeoutMs: 60_000 });
    }
    dialog.close();
    go(settingsUrl(s));
  };
  dialog.addEventListener('close', onClose);

  // What the visitor accepted from links (trust.js), to take back.
  const showAccepted = () => {
    const box = dialog.querySelector('#settings-accepted');
    const list = acceptedList();
    box.hidden = list.length === 0;
    box.querySelector('summary').textContent = `Accepted from links (${list.length})`;
    box.querySelector('ul').replaceChildren(...list.map(({ text, ids }) => {
      const row = document.createElement('li');
      const what = document.createElement('span');
      what.textContent = text;
      const remove = document.createElement('button');
      remove.type = 'button';
      remove.className = 'btn';
      remove.textContent = 'Remove';
      remove.setAttribute('aria-label', `Remove ${text}`);
      remove.onclick = () => {
        forget(ids);
        showAccepted();
        // (The button is gone: the focus stays in the list, or goes back to the form.)
        (box.querySelector('li button') ?? form.elements.cancel).focus();
      };
      row.append(what, remove);
      return row;
    }));
  };

  button.onclick = () => {
    const s = withRemembered(settingsOf(location, vm));
    if (vm) s.image = imageOfVm(vm);
    show(s);
    showAccepted();
    probeImages();
    const resolved = current();
    const running = dialog.querySelector('#settings-running');
    running.textContent = resolved ? `Running now: ${resolved.smp} CPU${resolved.smp === 1 ? '' : 's'}, ${resolved.ram} MiB of RAM.` : '';
    dialog.showModal();
  };
}
