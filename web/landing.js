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
//   remembers them per image. (Opened from a console with ?vm=, they are that VM's: vms.js.)
// - Quick start: presets (the terminal, the desktop, the desktop with OpenGL, XFCE, a build box on
//   engine64, check mode), each to start at once or to change first; they keep the network chosen.
// - The last machine started in this browser (main.js remembers its URL, without one-shot options
//   and secrets): "Start it again" (with the secrets this browser remembers), or its settings.
// - Opened from the console (its brand or its Settings panel's link), the page shows that machine's
//   settings (the console hands its URL over in this tab's sessionStorage).
// - A server without the site's images (`wasm-vm serve --kernel` or `--bare`) goes straight to the
//   console, which boots what it has. Where the page isn't cross-origin isolated (GitHub Pages)
//   it starts the service worker (sw.js) at once, so the console needn't load twice.
// window.vmLanding for the tests: { read(), url(), show(settings), start() }.
import { IMAGES, MAX_CPUS, PHONE_RAM, RAM_CHOICES, defaultCpus, desktopChoice, forgetSettings, imageKey, keepSecrets, load, phone, problem,
  remember, settingsOf, settingsUrl, shortImage, virglLikely, PORTS_NETS } from './settings.js';
import { portsTable } from './forward.js';
import { askLocalNetwork, knownState, lnaHint, watchLocalNetwork } from './lna.js';
import { wispToken } from './net.js';
import { defaultRam } from './device.js';
import { LAYOUT_NAMES } from './keymap.js';
import { imageDisks } from './disk.js';
import { diskId, hex, listSnapshots, removeSnapshot, sha256 } from './snapshot.js';
import { defaultPlace, hasWrites, readVm, snapshotsOf, storesOfVm } from './vms.js';
import { tailscaleKey } from './tailnet.js';
import { markOwn, ownerOf } from './trust.js';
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
  { id: 'check', icon: 'check', title: 'Check mode', text: 'Deterministic: a reference interpreter in lockstep on one vCPU. Slow; the run replays.',
    s: { image: '', check: '1', smp: '1' } },
];
// The settings with nothing chosen: the console's defaults.
const defaults = () => ({ ...settingsOf(new URL(CONSOLE.href)), net: 'none' });

// The VM whose settings the form shows (its record, vms.js), when they came from a console with ?vm=
// or from the last machine; null: the image's default VM. Picking an image leaves it.
let openVm = null;

// What an image is (its vm.json): RAM, its own display, its prebuilt boot snapshot, its snapshots
// in this browser and whether it has disk writes here (the VM's, if the form shows one's settings).
// Null fields where it can't be known.
const images = new Map();
function imageInfo(image) {
  const key = `${openVm?.id ?? ''} ${image}`;
  const vm = openVm;
  if (!images.has(key)) {
    images.set(key, (async () => {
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
      const place = vm ? { snapshots: snapshotsOf(vm), disks: storesOfVm(vm) } :
        await defaultPlace({ image: { id: imageHex }, disks, owner: ownerOf([json]) });
      return { json, spec, base, hex: imageHex, ram: spec.ram ?? 256, display: typeof spec.display === 'string' ? spec.display : null, prebuilt, place,
        snapshots: await listSnapshots(imageHex, place.snapshots).catch(() => []), writes: await hasWrites(place.disks).catch(() => false) };
    })());
  }
  return images.get(key);
}
const refreshSnapshots = async (image) => {
  const info = await imageInfo(image);
  if (info) info.snapshots = await listSnapshots(info.hex, info.place.snapshots).catch(() => []);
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
  const own = info?.display ?? null;
  const items = [[own ? '0' : '', 'Off: the console only'], ['1', 'On, 1024x768'], ['auto', 'On, the size of the page']];
  if (own && !['1', 'auto'].includes(own)) items.push([own, `On, ${own}`]);
  let display = s.display;
  if (display === '' && own) display = own;
  else if (display === '0' && !own) display = '';
  if (display && !items.some(([v]) => v === display)) items.push([display, `On, ${display}`]);
  fill($('display'), items);
  $('display').value = display;
  const def = info ? defaultRam(info.ram) : null;
  const ram = [['', `The image's default${def ? ` (${def} MiB)` : ''}`]];
  for (const r of RAM_CHOICES) ram.push([String(r), `${r} MiB${phone() && r > PHONE_RAM ? ' (may not fit on a phone)' : ''}`]);
  if (s.ram && !RAM_CHOICES.includes(Number(s.ram))) ram.push([s.ram, `${s.ram} MiB`]);
  fill($('ram'), ram);
  $('ram').value = s.ram;
  await showSnapshots(image, s.resume);
}

let selectedSnapshot = '';
async function showSnapshots(image, pick = selectedSnapshot) {
  const info = await imageInfo(image);
  const box = byId('snapshots');
  const list = info?.snapshots ?? [];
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
    b.textContent = `${new Date(m.created).toLocaleString()}${m.auto ? ' · automatic' : ''}${m.imported ? ' · imported' : ''}${m.check ? ' · check mode' : ''}`;
    const small = document.createElement('small');
    const dev = m.devices ?? {};
    small.textContent = `${m.id} · ${(m.bytes / 1e6).toFixed(1)} MB · engine${m.mem}, ${m.smp} vCPU${m.smp === 1 ? '' : 's'}, ${m.ram} MiB` +
      `${dev.net ? ', network' : ''}${dev.display ? `, display ${dev.display.width}x${dev.display.height}` : ''}${dev.share ? `, share ${dev.share}` : ', no share'}`;
    text.append(b, small);
    const del = document.createElement('button');
    del.type = 'button';
    del.className = 'btn ghost icon';
    del.dataset.icon = 'trash';
    del.title = 'Delete this snapshot';
    del.setAttribute('aria-label', `Delete snapshot ${m.id}`);
    del.onclick = async (e) => {
      e.preventDefault();
      if (!confirm(`Delete snapshot ${m.id}?`)) return;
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
  const image = $('image').value === 'other' ? $('image-url').value.trim() : $('image').value;
  const boot = $('boot').value;
  const s = {
    vm: openVm?.id ?? '', image, ram: $('ram').value, smp: $('smp').value, mem: $('mem').value === '64' ? '64' : '', jit: $('jit').checked ? '' : '0',
    display: $('display').value, scale: $('scale').value, gpu: $('gpu').value || '2d', kbd: $('kbd').value, desktop: $('desktop').value,
    net: $('net').value || 'none', wisp: $('wisp').value.trim(), token: $('token').value.trim(), proxy: $('proxy').value.trim(),
    hostname: $('hostname').value.trim(), exitnode: $('exitnode').value.trim(), authkey: $('authkey').value.trim(), publish: $('publish').value,
    share: $('share').value, shareDir: $('share-dir').value.trim(),
    background: $('background').checked ? 'run' : '', prefetch: $('prefetch').checked ? '' : '0', catchup: $('catchup').checked ? '' : '0',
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

// Puts settings `s` into the form.
async function show(s) {
  s = { ...defaults(), ...s };
  openVm = s.vm ? await readVm(s.vm).catch(() => null) : null;
  if (openVm) s.image = imageKey(openVm.image.url);
  const known = IMAGES.some((i) => i.value === s.image);
  $('image').value = known ? s.image : 'other';
  $('image-url').value = known ? '' : s.image;
  $('smp').value = s.smp;
  setRadio('mem', s.mem === '64' ? '64' : '');
  $('jit').checked = s.jit !== '0';
  $('scale').value = ['1', '2', '3', '4'].includes(s.scale) ? s.scale : '';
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
  $('background').checked = s.background === 'run';
  $('prefetch').checked = s.prefetch !== '0';
  $('catchup').checked = s.catchup !== '0';
  $('check').checked = s.check === '1';
  $('reset').checked = !!s.reset;
  setRadio('boot', s.resume ? 'resume' : s.fresh === '1' ? 'fresh' : '');
  await imageChoices(s.image, s);
  if (s.resume && !snapshotsShown.length) setRadio('boot', '');
  update();
}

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
// An image's remembered settings, else its defaults.
function rememberedFor(image) {
  const mine = load().images?.[image];
  return withRemembered({ ...defaults(), ...(mine ?? {}), image });
}

// The settings of a console URL (the last machine's, the console's own).
const settingsOfUrl = (href) => withRemembered({ ...settingsOf(new URL(href)) });

// Whether a start with these settings resumes the image's prebuilt boot snapshot (main.js's
// conditions), and why not.
function prebuiltNote(s, url, info) {
  if (!info?.prebuilt) return null;
  const j = info.prebuilt;
  const u = new URL(url);
  const hash = new URLSearchParams(u.hash.slice(1));
  hash.delete('reset');
  const why = s.resume ? 'it resumes a snapshot' : s.fresh ? 'Boot fresh' : s.check ? 'check mode' :
    [...hash.keys()].length ? 'a device or a network (the URL\'s #...)' :
    ![...u.searchParams.keys()].every((k) => ['image', 'vm', 'cache', 'background', 'prefetch', 'mem', 'smp', 'ram'].includes(k)) ? 'an option (JIT, catch-up)' :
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
const short = (s) => [s.vm && openVm ? openVm.name : shortImage(s.image), `engine${s.mem || '32'}`, `${s.smp || defaultCpus()} vCPU${(s.smp || defaultCpus()) === '1' || (s.smp || defaultCpus()) === 1 ? '' : 's'}`,
  s.display && s.display !== '0' ? (s.desktop === 'xfce' ? 'XFCE' : 'display') : null, s.net !== 'none' ? netWords(s) : 'no network', s.check ? 'check mode' : null,
  s.resume ? 'resume' : null].filter((x) => x).join(' · ');

let lastUpdate = 0;
// The form's state: what applies, what's wrong, the URL, the summary and the notes.
async function update() {
  const n = ++lastUpdate;
  const s = read();
  byId('f-image-url').hidden = $('image').value !== 'other';
  const displayOn = !!s.display && s.display !== '0';
  for (const r of form.querySelectorAll('input[name="gpu"]')) r.disabled = !displayOn || (s.check && r.value !== '2d') || (!!s.resume && r.value !== '2d');
  $('kbd').disabled = !displayOn;
  $('desktop').disabled = !displayOn;
  byId('f-scale-box').hidden = s.display !== 'auto';
  for (const k of ['fetch', 'wisp', 'tailscale']) byId(`net-${k}`).hidden = s.net !== k;
  byId('net-ports').hidden = !PORTS_NETS.includes(s.net);
  for (const k of PORTS_NETS) byId(`net-ports-${k}`).hidden = s.net !== k;
  byId('f-share-dir-box').hidden = s.share !== 'opfs';
  $('smp').disabled = !!s.check || !!s.resume;
  $('ram').disabled = !!s.resume;
  for (const r of form.querySelectorAll('input[name="mem"]')) r.disabled = !!s.resume;
  $('check').disabled = !!s.resume;
  if (s.check) $('smp').value = '1';
  byId('snapshots').hidden = $('boot').value !== 'resume';
  const bad = problem(s) || (s.image === '' && $('image').value === 'other' ? 'the image needs a URL' : '') ||
    ($('boot').value === 'resume' && !s.resume ? 'pick the snapshot to resume' : '');
  const url = bad ? '' : settingsUrl(s, CONSOLE);
  byId('url').value = url;
  byId('problem').hidden = !bad;
  byId('problem').textContent = bad ? `Fix this first: ${bad}` : '';
  for (const id of ['start', 'start-top', 'start-dock']) byId(id).disabled = !!bad;
  // The summary.
  const info = await imageInfo(s.image);
  if (n !== lastUpdate) return;
  const ramDefault = info ? defaultRam(info.ram) : null;
  const snap = s.resume ? currentSnapshots().find((m) => m.id === s.resume) : null;
  const rows = [
    ...(openVm ? [['VM', openVm.name]] : []),
    ['Image', imageName(s.image) || '(its URL)'],
    ['Engine', snap ? `engine${snap.mem} (the snapshot's)` : `engine${s.mem || '32'}${s.mem === '64' ? ' (Memory64)' : ''}${s.jit === '0' ? ', no JIT' : ''}`],
    ['CPUs', snap ? `${snap.smp} (the snapshot's)` : s.smp ? s.smp : `${defaultCpus()} (this device's default)`],
    ['RAM', snap ? `${snap.ram} MiB (the snapshot's)` : s.ram ? `${s.ram} MiB` : `${ramDefault ?? '?'} MiB (the image's)`],
    ['Display', displayWords(s)],
    ['Network', netWords(s)],
    ['Shared folder', s.share === 'none' ? 'none' : s.share === 'own' || (s.share === 'opfs' && !s.shareDir && elsewhere(s.image)) ? 'the image\'s own, in the browser\'s storage' : s.share === 'pick' ? 'a folder on this device' : `the browser's storage (${s.shareDir || 'share'})`],
    ['Start', s.resume ? `resume ${s.resume}` : s.fresh ? 'boot fresh' : 'start'],
  ];
  const opts = [s.background ? 'runs while hidden' : null, s.prefetch === '0' ? 'no prefetch' : null, s.catchup === '0' ? 'no clock catch-up' : null,
    s.check ? 'check mode' : null, s.reset ? 'reset disk first' : null].filter((x) => x);
  if (opts.length) rows.push(['Options', opts.join(', ')]);
  byId('summary').replaceChildren(...rows.flatMap(([k, v]) => [Object.assign(document.createElement('dt'), { textContent: k }),
    Object.assign(document.createElement('dd'), { textContent: v })]));
  const notes = [];
  if (!info && s.image !== '') notes.push(['warn', 'This image\'s vm.json can\'t be read from here: the console says why when it starts']);
  if (url && info) {
    const p = prebuiltNote(s, url, info);
    if (p) notes.push(p);
  }
  if (phone() && Number(s.ram) > PHONE_RAM) notes.push(['warn', `more than ${PHONE_RAM} MiB of RAM may not fit into a phone's browser`]);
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

// Start: remembered for the image, the secrets into this tab (a Wisp token, a Tailscale key), then
// the console. A server on this device or the local network, from a page on the web: Chrome's
// prompt for it now (lna.js askLocalNetwork), while the user is here, and the console after the answer.
async function start(s = read()) {
  const bad = problem(s);
  if (bad || ($('boot').value === 'resume' && !s.resume)) {
    byId('problem').scrollIntoView({ behavior: 'smooth', block: 'center' });
    return;
  }
  if (s.reset && !confirm('Discard this machine\'s disk writes and snapshots in this browser, and start from its disk as it is?')) return;
  await remember(s);
  keepSecrets(s, settingsUrl(s, CONSOLE));
  const url = netUrl(s);
  if (url && knownState(url, lnaStates) === 'prompt') {
    byId('notes').prepend(Object.assign(document.createElement('li'), { className: 'warn',
      textContent: 'Chrome asks whether this page may reach the server: answer its prompt (Allow lets the console connect)' }));
    await askLocalNetwork(url, { timeoutMs: 60_000 });
  }
  const target = settingsUrl(s, CONSOLE);
  // (The visitor's own choice: the console doesn't ask about it as about a link, trust.js.)
  markOwn(target);
  location.assign(target);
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
    const settings = () => {
      const cur = read();
      // (The ports into the guest stay with the machine they were chosen for.)
      const net = { net: cur.net, wisp: cur.wisp, token: cur.token, proxy: cur.proxy, authkey: cur.authkey, exitnode: cur.exitnode, hostname: cur.hostname };
      return { ...defaults(), ...net, ...p.s };
    };
    const go = document.createElement('button');
    go.type = 'button';
    go.className = 'btn primary';
    go.dataset.icon = 'play';
    go.textContent = 'Start';
    go.onclick = async (e) => {
      e.stopPropagation();
      await show(settings());
      start();
    };
    const edit = document.createElement('button');
    edit.type = 'button';
    edit.className = 'btn';
    edit.textContent = 'Customize';
    const customize = async () => {
      for (const c of box.children) c.classList.toggle('on', c === card);
      await show(settings());
      form.scrollIntoView({ behavior: 'smooth', block: 'start' });
    };
    edit.onclick = (e) => {
      e.stopPropagation();
      customize();
    };
    card.onclick = customize;
    acts.append(go, edit);
    card.append(ico, title, text, acts);
    return card;
  }));
}

async function lastMachine() {
  let last = null;
  try {
    last = JSON.parse(localStorage.getItem(LAST_KEY));
  } catch {}
  if (!last?.href) return null;
  try {
    if (new URL(last.href).origin !== location.origin) return null;
  } catch {
    return null;
  }
  const s = settingsOfUrl(last.href);
  // (A VM deleted since can't start again.)
  if (s.vm && !(await readVm(s.vm).catch(() => null))) return null;
  const card = byId('last');
  card.hidden = false;
  byId('last-summary').textContent = last.summary ? `${last.vm ?? shortImage(s.image)}: ${last.summary}` : short(s);
  const ago = Math.max(0, Date.now() - last.at);
  byId('last-when').textContent = ago < 60_000 ? 'just now' : ago < 3600_000 ? `${Math.round(ago / 60_000)} min ago` :
    ago < 86400_000 ? `${Math.round(ago / 3600_000)} h ago` : new Date(last.at).toLocaleDateString();
  byId('last-url').textContent = last.href.replace(`${location.origin}`, '');
  byId('last-start').onclick = async () => {
    const again = withRemembered(settingsOfUrl(last.href));
    // (Settings a newer version of the page refuses: the form says why.)
    if (problem(again)) await show(again);
    start(again);
  };
  byId('last-edit').onclick = async () => {
    await show(s);
    form.scrollIntoView({ behavior: 'smooth', block: 'start' });
  };
  return s;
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
  // A server without the site's demo (wasm-vm serve --kernel, --bare): its console.
  const demo = await imageInfo('');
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
    if (option.value && option.value !== 'other') imageInfo(option.value).then((i) => (option.disabled = i === null));
  }
  if (!demo) $('image').querySelector('option[value=""]').disabled = true;
  // What to show first: the console's machine (handed over), the last one, the demo's remembered.
  let handed = null;
  try {
    handed = sessionStorage.getItem(SETUP_KEY);
    sessionStorage.removeItem(SETUP_KEY);
  } catch {}
  const last = await lastMachine();
  if (handed) await show({ ...settingsOfUrl(handed), fresh: '', resume: '', reset: false });
  else if (last) await show(last.vm ? last : rememberedFor(last.image));
  else await show(rememberedFor(demo ? '' : 'other'));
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
      if (image !== '' || name === 'image') await show(rememberedFor(image));
      else update();
      return;
    }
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
    await forgetSettings(s);
    await show(withRemembered({ ...defaults(), vm: s.vm, image: s.image }));
  };
  // Back from the console with the browser's Back (a page from the cache): its snapshots may be new.
  addEventListener('pageshow', async (e) => {
    if (!e.persisted) return;
    images.clear();
    await show(read());
  });
}

window.vmLanding = { read, url: () => byId('url').value, show, start, ready: main() };
