// The page's OCI pull: #oci=<ref> boots an image pulled straight from a registry that allows CORS,
// with the kernel and initramfs of the page's image (or ?kernel= and ?initrd=). The pull and the
// build run in oci-worker.js (ocipull.wasm); the disk they make (the one `wasm-vm image --oci`
// would make) is kept in OPFS and read from there by vCPU 0's worker, and the image's /init gets
// what to run as a cpio archive appended to the initramfs (/container/, as `wasm-vm image --oci`
// puts it into its initramfs).
//
// Fragment parameters: oci=<ref> (name[:tag] or name@sha256:<digest>, a registry first if not
// Docker Hub, http:// before it for a registry without TLS), cmd=<command>, entrypoint=<command>
// (JSON arrays of strings, or text for /bin/sh -c), shell=1 (/bin/sh instead), pull=1 (resolve
// the tag again, though it was before), max=<MiB> (the most layer data to build, compressed and
// unpacked; default 8192, the browser's storage for the page has to hold that and about as much
// again while the disk is built), auth=<user>:<token> (credentials for the registry; auth=<user> or a bare
// auth: the page asks for them when the registry wants some), proxy=<url prefix> and
// proxyhosts=<hosts> (as the fetch network's, fetchnet.js: the registry's and its token
// endpoint's URLs fetched as <prefix><url>, through a CORS proxy such as `wasm-vm cors-proxy
// --registry`, which follows the blobs' redirects itself; the reference still names the real
// registry, so what is kept in OPFS and the check-mode log are the same with or without it).
//
// The credentials: `takeAuth` takes them out of the URL before anything else reads it (the address
// bar, the history entry, a reload and the URLs the page makes from its own, ?resume= or a
// replay's, don't have them then), and they go to the pull's worker only, in memory, for that
// pull: never into OPFS, the check-mode input log, the console or a message.

import { isLocal, proxyOptions } from './fetchnet.js';
import { FILES } from './diskfile.js';
import { opfsDirectory, opfsRemove } from './opfs.js';
import { diskId } from './snapshot.js';
import { listVms, placesOf, storesOf } from './vms.js';

// The OCI options from the URL fragment's parameters, or null without #oci=.
export function ociOptions(params) {
  const ref = params.get('oci');
  if (ref === null) return null;
  if (!ref) throw new Error('#oci= needs an image reference, e.g. #oci=ghcr.io/owner/name:tag');
  const max = params.has('max') ? Number(params.get('max')) : 0;
  if (!(Number.isInteger(max) && max >= 0 && max < 65536)) throw new Error(`#max= must be MiB, under 65536, not ${params.get('max')}`);
  const shell = params.get('shell') === '1';
  if (shell && params.has('entrypoint')) throw new Error('#oci=...&shell=1 and &entrypoint= exclude each other');
  const proxy = proxyOptions(params);
  if (proxy && location.protocol === 'https:' && proxy.prefix.startsWith('http:') && !isLocal(new URL(proxy.prefix).hostname)) {
    throw new Error(`#proxy=${proxy.prefix}: a page on https:// can't fetch from an http:// proxy (mixed content), except on localhost`);
  }
  return {
    ref,
    max,
    refresh: params.get('pull') === '1',
    options: { cmd: params.get('cmd'), entrypoint: params.get('entrypoint'), shell },
    proxy,
  };
}

// The fragment's parameters that say which image to pull and what it runs, for a VM's record
// (vms.js): no credentials, and not pull=1.
export const ociNamed = (params) => Object.fromEntries(['oci', 'cmd', 'entrypoint', 'shell', 'max', 'proxy', 'proxyhosts'].filter((k) => params.has(k))
  .map((k) => [k, params.get(k)]));

// The credentials of the URL fragment's `auth` (null: none), taken out of the URL (the fragment's
// other parameters stay as they were). { user, secret } (secret null: to be asked for).
export function takeAuth() {
  const parts = location.hash.slice(1).split('&');
  const at = parts.findIndex((p) => p === 'auth' || p.startsWith('auth='));
  if (at < 0) return null;
  // (Not URLSearchParams: a token's '+' would be a space.)
  let value = parts[at].slice(5);
  try {
    value = decodeURIComponent(value);
  } catch {}
  for (let i = parts.length - 1; i >= 0; i--) if (parts[i] === 'auth' || parts[i].startsWith('auth=')) parts.splice(i, 1);
  const rest = parts.filter((p) => p !== '').join('&');
  history.replaceState(history.state, '', `${location.pathname}${location.search}${rest ? `#${rest}` : ''}`);
  const colon = value.indexOf(':');
  return colon >= 0 ? { user: value.slice(0, colon), secret: value.slice(colon + 1) } : { user: value, secret: null };
}

// Asks for the user name and token for `name`'s registry (console.html's form): { user, secret },
// or null if cancelled.
export function askAuth(name, user = '') {
  const form = document.getElementById('auth');
  const userInput = document.getElementById('auth-user');
  const secretInput = document.getElementById('auth-secret');
  document.getElementById('auth-what').textContent = `${name} wants credentials (they stay in this page, for this pull):`;
  userInput.value = user;
  secretInput.value = '';
  form.hidden = false;
  (user ? secretInput : userInput).focus();
  return new Promise((resolve) => {
    const done = (answer) => {
      form.hidden = true;
      secretInput.value = '';
      form.onsubmit = null;
      document.getElementById('auth-cancel').onclick = null;
      resolve(answer);
    };
    form.onsubmit = (e) => {
      e.preventDefault();
      done({ user: userInput.value, secret: secretInput.value });
    };
    document.getElementById('auth-cancel').onclick = () => done(null);
  });
}

// Pulls (or finds in OPFS) the image and builds its disk: { name, digest, cached, disk (vm.json's
// disk, with the pack's path and slots), cpio (/container/), requests, downloaded, ... }.
// `pin`: the digest to pull instead of the tag's (a replay's). `auth`: takeAuth's credentials;
// `ask(name, user)`: asks for them (a promise of { user, secret } or null) if the registry wants
// some and `auth` has no secret.
export function pullOci({ ref, max, refresh, options, proxy = null }, { pin = null, onProgress = () => {}, auth = null, ask = null } = {}) {
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./oci-worker.js', import.meta.url), { type: 'module' });
    worker.onmessage = ({ data }) => {
      if (data.type === 'progress') return onProgress(data.text);
      if (data.type === 'credentials') {
        const asked = ask ? ask(data.name, auth?.user ?? '') : Promise.resolve(null);
        asked.then((answer) => worker.postMessage({ type: 'credentials', auth: answer }), () => worker.postMessage({ type: 'credentials', auth: null }));
        return;
      }
      worker.terminate();
      if (data.type === 'failed') {
        return reject(new Error(data.trap ? `${ref}: a bug in wasm-vm's image code (ocipull.wasm: ${data.message}) stopped the pull. ` +
          'It isn\'t the registry\'s fault: please report it, with the image\'s name' : data.message));
      }
      resolve({ ...data, disk: { ...data.disk, pack: data.pack } });
    };
    worker.onerror = (e) => {
      worker.terminate();
      reject(new Error(`the OCI pull's worker: ${e.message}`));
    };
    const known = auth?.secret !== null && auth?.secret !== undefined ? auth : null;
    worker.postMessage({ type: 'pull', ref, max, refresh, options, proxy, pin, auth: known, ask: !!auth && !known && !!ask });
  });
}

// --- What the pulls keep in OPFS (oci-worker.js's layout), listed and removed (the page's Storage
// list). A page that runs an image holds a shared Web Lock on it (holdImage): such an image isn't
// removed. Removals take the pulls' lock, so none is under way meanwhile.

const ROOT = 'wasm-vm/oci';
const IMAGE_LOCK = 'wasm-vm-oci-image-';

// Holds the image of manifest `hex` as in use while this page lives.
export function holdImage(hex) {
  navigator.locks?.request(`${IMAGE_LOCK}${hex}`, { mode: 'shared' }, () => new Promise(() => {}));
}

async function directory(path) {
  try {
    return await opfsDirectory(path, false);
  } catch {
    return null;
  }
}

async function json(dir, name) {
  try {
    return JSON.parse(await (await (await dir.getFileHandle(name)).getFile()).text());
  } catch {
    return null;
  }
}

// The blobs an image uses (its meta.json's, or its manifest's, in blobs/).
async function imageBlobs(meta, blobs, hex) {
  if (meta?.blobs) return meta.blobs;
  const m = blobs && (await json(blobs, hex));
  return [`sha256:${hex}`, m?.config?.digest, ...(m?.layers ?? []).map((l) => l.digest)].filter((d) => d);
}

// The pulled images, the blobs, the rest: { usage, quota, images: [{ hex, digest, name, names
// (references that resolved to it), built, layers, compressed, unpacked, finished, inUse, disk
// (bytes of its pack and files), blobs (bytes of its layers' blobs that are kept), shared (of
// those, bytes other images use too), writes (bytes of its disk's overlays, every VM's) }], unused: { files,
// bytes } (blobs no finished image uses, downloads and builds that didn't end), overlays and
// snapshots: { files, bytes } (all of them, any image's) }.
export async function ociStorage() {
  const { usage: used = 0, quota = 0 } = await navigator.storage.estimate().catch(() => ({}));
  const held = new Set(((await navigator.locks?.query())?.held ?? []).map((l) => l.name));
  const blobs = await directory(`${ROOT}/blobs`);
  const blobSize = new Map();
  if (blobs) for await (const [name, h] of blobs.entries()) if (h.kind === 'file') blobSize.set(name, (await h.getFile()).size);
  const names = new Map();
  const refs = await directory(`${ROOT}/refs`);
  if (refs) {
    for await (const [name, h] of refs.entries()) {
      const r = await json(refs, name);
      if (h.kind === 'file' && r?.digest) names.set(r.digest, [...(names.get(r.digest) ?? []), r.name]);
    }
  }
  const vms = await listVms();
  const allOf = async (paths) => {
    const sum = { files: 0, bytes: 0 };
    for (const path of paths) {
      const u = await usage(await directory(path));
      sum.files += u.files;
      sum.bytes += u.bytes;
    }
    return sum;
  };
  const images = [];
  const imagesDir = await directory(`${ROOT}/images`);
  if (imagesDir) {
    for await (const [hex, h] of imagesDir.entries()) {
      if (h.kind !== 'directory') continue;
      const meta = await json(h, 'meta.json');
      const disk = await json(h, 'disk.json');
      const digest = `sha256:${hex}`;
      const used = (await imageBlobs(meta, blobs, hex)).map((d) => d.slice(7));
      let writes = 0;
      if (disk) writes = (await allOf(storesOf(await diskId(disk), vms))).bytes;
      images.push({ hex, digest, name: meta?.name ?? names.get(digest)?.[0] ?? digest, names: names.get(digest) ?? [], built: meta?.built ?? null,
        layers: meta?.layers ?? null, compressed: meta?.compressed ?? null, unpacked: meta?.unpacked ?? null, finished: !!disk,
        inUse: held.has(`${IMAGE_LOCK}${hex}`), disk: (await usage(h)).bytes, used, writes });
    }
  }
  // Blobs: each image's, and the bytes it shares with other finished images.
  const users = new Map();
  for (const i of images.filter((x) => x.finished)) for (const b of i.used) users.set(b, (users.get(b) ?? 0) + 1);
  for (const i of images) {
    // (Its layers': the manifest and the config are a few KB.)
    const layers = i.used.slice(2);
    i.blobs = layers.reduce((n, b) => n + (blobSize.get(b) ?? 0), 0);
    i.shared = layers.reduce((n, b) => n + ((users.get(b) ?? 0) > 1 ? (blobSize.get(b) ?? 0) : 0), 0);
    delete i.used;
  }
  const unused = { files: 0, bytes: 0 };
  for (const [name, size] of blobSize) {
    if (users.has(name)) continue;
    unused.files++;
    unused.bytes += size;
  }
  for (const i of images.filter((x) => !x.finished)) {
    unused.files++;
    unused.bytes += i.disk;
  }
  const tars = await usage(await directory(`${ROOT}/tars`));
  unused.files += tars.files;
  unused.bytes += tars.bytes;
  images.sort((a, b) => (b.built ?? 0) - (a.built ?? 0));
  const places = placesOf(vms);
  return { usage: used, quota, images: images.filter((x) => x.finished), unused,
    overlays: await allOf(places.overlays), files: await allOf([FILES]), snapshots: await allOf(places.snapshots) };
}

// The disk with content id `id` of an image that was pulled into this browser (as pullOci's `disk`), null if
// there's none.
export async function pulledDisk(id) {
  const imagesDir = await directory(`${ROOT}/images`);
  if (!imagesDir) return null;
  for await (const [hex, h] of imagesDir.entries()) {
    const disk = h.kind === 'directory' && (await json(h, 'disk.json'));
    if (disk && (await diskId(disk)) === id) return { ...disk, id, pack: `${ROOT}/images/${hex}/chunks` };
  }
  return null;
}

// Runs `f` with the pulls' lock (none under way).
async function locked(f) {
  if (!navigator.locks) return f();
  return navigator.locks.request('wasm-vm-oci', { ifAvailable: true }, (lock) => {
    if (!lock) throw new Error('a page is pulling an image now: try again when it\'s done');
    return f();
  });
}

// Removes the image of manifest `hex`: its disk (the pack), the references that resolved to it and
// the blobs no other image uses (`layersOnly`: only its layers' blobs; the disk stays and boots).
// The disk's writes (its overlay) and snapshots stay: the next visit pulls and builds the same disk
// again, and they go with it. Returns the bytes removed.
export function removeOciImage(hex, { layersOnly = false } = {}) {
  if (!/^[0-9a-f]{64}$/.test(hex)) return Promise.reject(new Error(`no image ${hex}`));
  return locked(async () => {
    const held = new Set(((await navigator.locks?.query())?.held ?? []).map((l) => l.name));
    if (!layersOnly && held.has(`${IMAGE_LOCK}${hex}`)) throw new Error('a page runs this image: close it (or open the page without #oci=) first');
    const blobs = await directory(`${ROOT}/blobs`);
    const imagesDir = await directory(`${ROOT}/images`);
    const dir = imagesDir && (await imagesDir.getDirectoryHandle(hex).catch(() => null));
    if (!dir) throw new Error(`no image ${hex}`);
    const meta = await json(dir, 'meta.json');
    const mine = await imageBlobs(meta, blobs, hex);
    // What the other images use.
    const others = new Set();
    for await (const [name, h] of imagesDir.entries()) {
      if (name === hex || h.kind !== 'directory') continue;
      for (const d of await imageBlobs(await json(h, 'meta.json'), blobs, name)) others.add(d);
    }
    let bytes = 0;
    const removeBlob = async (name) => {
      try {
        bytes += (await (await blobs.getFileHandle(name)).getFile()).size;
      } catch {
        return;
      }
      await opfsRemove(`${ROOT}/blobs/${name}`);
    };
    // Layers only: the manifest and the config stay (a few KB, and the image stays a whole one).
    for (const d of layersOnly ? mine.slice(2) : mine) if (!others.has(d) && blobs) await removeBlob(d.slice(7));
    if (!layersOnly) {
      bytes += (await usage(dir)).bytes;
      await opfsRemove(`${ROOT}/images/${hex}`);
      const refs = await directory(`${ROOT}/refs`);
      const gone = [];
      if (refs) for await (const name of refs.keys()) if ((await json(refs, name))?.digest === `sha256:${hex}`) gone.push(name);
      for (const name of gone) await opfsRemove(`${ROOT}/refs/${name}`);
    }
    return bytes;
  });
}

// Removes what no finished image uses: blobs (layers of images since removed, downloads that
// didn't end), images whose build didn't end, a build's tars. Returns the bytes removed.
export function removeOciUnused() {
  return locked(async () => {
    const before = await ociStorage();
    const blobs = await directory(`${ROOT}/blobs`);
    const imagesDir = await directory(`${ROOT}/images`);
    const keep = new Set();
    if (imagesDir) {
      for await (const [name, h] of imagesDir.entries()) {
        if (h.kind !== 'directory') continue;
        if (!(await json(h, 'disk.json'))) {
          await opfsRemove(`${ROOT}/images/${name}`);
          continue;
        }
        for (const d of await imageBlobs(await json(h, 'meta.json'), blobs, name)) keep.add(d.slice(7));
      }
    }
    if (blobs) {
      const names = [];
      for await (const name of blobs.keys()) if (!keep.has(name)) names.push(name);
      for (const name of names) await opfsRemove(`${ROOT}/blobs/${name}`);
    }
    await opfsRemove(`${ROOT}/tars`);
    return before.unused.bytes;
  });
}
