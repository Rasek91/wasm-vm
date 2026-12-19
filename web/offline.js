// Offline use, the page's side (sw.js is the service worker's): starting the service worker and
// switching to a new version of the site, and images made available offline.
//
// updatePage: on every load the page asks for the site's service worker again; a new version
// downloads all its files first (sw.js), then the page switches to it and reloads, if it's the
// only tab of the site (otherwise it runs the old version's files until the others close).
//
// makeOffline: the whole image into Cache Storage (wasm-vm-image <base> <tag>): every chunk of
// its disks (a chunk the page already has, read before or kept for another version of the image,
// is copied, not downloaded; an all-zero chunk isn't stored at all), then its kernel, initrd and
// vm.json (the one the page booted), and a note (<base>.wasm-vm-offline.json: when, how big). An
// interrupted download goes on where it stopped the next time. Once it's complete, older versions
// of the image and what wasm-vm-seen held of it are removed. The service worker then serves it
// whenever the network fails.

export const BYPASS = 'x-wasm-vm-offline';
const BYTES = 'x-wasm-vm-bytes';
const PREFIX = 'wasm-vm-';
const IMAGE = `${PREFIX}image `;
const SEEN = `${PREFIX}seen`;
const NOTE = '.wasm-vm-offline.json';
const PARALLEL = 6;
const TRIES = 3;

const note = (o) => new Response(JSON.stringify(o), { headers: { 'content-type': 'application/json' } });
// Removes cache `name`: its entries first, which frees their space at once (the browser keeps a
// deleted cache's data while anything still holds the cache open, until garbage collection).
async function dropCache(name) {
  if (!(await caches.has(name))) return;
  const cache = await caches.open(name);
  for (const request of await cache.keys()) await cache.delete(request);
  await caches.delete(name);
}
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const hex = (buffer) => Array.from(new Uint8Array(buffer), (b) => b.toString(16).padStart(2, '0')).join('');

// What making image `jsonUrl` (its vm.json's text `text`) available offline takes: its directory,
// its files besides the chunks (absolute URLs), the chunks' URLs (each once), and the most bytes
// they can be (the chunks' uncompressed size: deflated ones are smaller).
export function offlinePlan(jsonUrl, text) {
  const spec = JSON.parse(text);
  const base = new URL('./', jsonUrl).href;
  const files = [spec.kernel, spec.initrd].filter((f) => f && spec.boot !== 'disk').map((f) => new URL(f, jsonUrl).href);
  const chunks = new Set();
  let most = 0;
  for (const d of [spec.disk, ...(spec.disks ?? [])]) {
    if (!d) continue;
    for (const h of d.chunks) {
      if (h === null || chunks.has(`${base}chunks/${h}`)) continue;
      chunks.add(`${base}chunks/${h}`);
      most += d.chunk_size;
    }
  }
  return { base, json: jsonUrl, files, chunks: [...chunks], most };
}

async function tagOf(text) {
  return hex(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))).slice(0, 16);
}

async function entryBytes(response) {
  const n = response.headers.get(BYTES);
  return n !== null ? Number(n) : (await response.blob()).size;
}

// The offline images, complete or not: { name, base, tag, complete, bytes, chunks, json, at }.
export async function offlineImages() {
  const out = [];
  for (const name of await caches.keys()) {
    if (!name.startsWith(IMAGE)) continue;
    const base = name.slice(IMAGE.length, name.lastIndexOf(' '));
    const tag = name.slice(name.lastIndexOf(' ') + 1);
    const cache = await caches.open(name);
    const note = await (await cache.match(`${base}${NOTE}`))?.json().catch(() => null);
    if (note?.complete) {
      out.push({ name, base, tag, complete: true, bytes: note.bytes, chunks: note.chunks, total: note.chunks, json: note.json, at: note.at });
      continue;
    }
    // Under way or interrupted: what's there so far.
    let bytes = 0;
    let chunks = 0;
    for (const request of await cache.keys()) {
      if (!/\/chunks\/[0-9a-f]+$/.test(request.url)) continue;
      chunks++;
      bytes += await entryBytes(await cache.match(request));
    }
    out.push({ name, base, tag, complete: false, bytes, chunks, total: note?.total ?? null, json: note?.json ?? null, at: note?.at ?? null });
  }
  return out;
}

// Image `jsonUrl` with vm.json `text` offline: 'current', 'older' (another version of it is),
// 'partial' (a download of this version didn't end) or 'none'.
export async function offlineState(jsonUrl, text) {
  if (typeof caches === 'undefined') return 'none';
  const base = new URL('./', jsonUrl).href;
  const tag = await tagOf(text);
  const mine = (await offlineImages()).filter((i) => i.base === base);
  if (mine.some((i) => i.tag === tag && i.complete)) return 'current';
  if (mine.some((i) => i.tag === tag)) return 'partial';
  return mine.some((i) => i.complete) ? 'older' : 'none';
}

// Downloads image `jsonUrl` (vm.json text `text`) for offline use. `onProgress({ done, total,
// downloaded, copied })`: chunks so far, of the chunks, bytes downloaded and bytes copied from
// what was here. `signal` stops it (an AbortError; what's done stays for the next time). Resolves
// to { bytes, chunks, downloaded, removed } (removed: bytes of older versions freed).
export async function makeOffline(jsonUrl, text, { onProgress = () => {}, signal = null } = {}) {
  const plan = offlinePlan(jsonUrl, text);
  const tag = await tagOf(text);
  const name = `${IMAGE}${plan.base} ${tag}`;
  const cache = await caches.open(name);
  const seen = await caches.open(SEEN);
  const others = (await offlineImages()).filter((i) => i.base === plan.base && i.name !== name);
  const at = Date.now();
  await cache.put(`${plan.base}${NOTE}`, note({ complete: false, json: jsonUrl, total: plan.chunks.length, at }));
  const fetchBody = async (url) => {
    for (let attempt = 1; ; attempt++) {
      signal?.throwIfAborted();
      try {
        const response = await fetch(url, { headers: { [BYPASS]: '1' }, signal });
        if (!response.ok) throw new Error(`${url}: ${response.status} ${response.statusText}`);
        return await response.arrayBuffer();
      } catch (e) {
        if (e.name === 'AbortError' || attempt >= TRIES) throw e;
        await sleep(1000 * attempt);
      }
    }
  };
  const keep = (url, body, type = 'application/octet-stream') =>
    cache.put(url, new Response(body, { headers: { 'content-type': type, [BYTES]: String(body.byteLength) } }));
  const progress = { done: 0, total: plan.chunks.length, downloaded: 0, copied: 0 };
  let bytes = 0;
  let next = 0;
  const one = async (url) => {
    let have = await cache.match(url);
    if (have) {
      const n = await entryBytes(have); // (not `bytes += await`: that reads `bytes` before the wait)
      bytes += n;
    } else {
      have = await seen.match(url);
      for (const o of others) have ??= await (await caches.open(o.name)).match(url);
      if (have) {
        const body = await have.arrayBuffer();
        await keep(url, body);
        progress.copied += body.byteLength;
        bytes += body.byteLength;
      } else {
        const body = await fetchBody(url);
        await keep(url, body);
        progress.downloaded += body.byteLength;
        bytes += body.byteLength;
      }
    }
    progress.done++;
    onProgress({ ...progress });
  };
  // (The first failure stops them all, and only once none goes on is it this one's.)
  let failure = null;
  await Promise.all(Array.from({ length: PARALLEL }, async () => {
    try {
      while (!failure && next < plan.chunks.length) await one(plan.chunks[next++]);
    } catch (e) {
      failure ??= e;
    }
  }));
  if (failure) throw failure;
  // Then the kernel and initrd, and the vm.json the page booted (last: a cache without it serves
  // nothing but chunks, sw.js fallback).
  for (const url of plan.files) {
    const body = await fetchBody(url);
    await keep(url, body);
    progress.downloaded += body.byteLength;
    bytes += body.byteLength;
  }
  const json = new TextEncoder().encode(text);
  await keep(jsonUrl, json, 'application/json');
  bytes += json.byteLength;
  await cache.put(`${plan.base}${NOTE}`, note({ complete: true, json: jsonUrl, bytes, chunks: plan.chunks.length, at }));
  let removed = 0;
  for (const o of others) {
    await dropCache(o.name);
    removed += o.bytes;
  }
  const mine = new Set([...plan.chunks, ...plan.files, jsonUrl]);
  for (const request of await seen.keys()) if (mine.has(request.url)) await seen.delete(request);
  onProgress({ ...progress });
  return { bytes, chunks: plan.chunks.length, downloaded: progress.downloaded, removed };
}

// Removes offline image `name` (offlineImages' name); resolves to its bytes.
export async function removeOffline(name) {
  const image = (await offlineImages()).find((i) => i.name === name);
  await dropCache(name);
  return image?.bytes ?? 0;
}

// What wasm-vm-seen holds (what booting images online fetched): { files, bytes }.
export async function seenBytes() {
  if (typeof caches === 'undefined' || !(await caches.has(SEEN))) return { files: 0, bytes: 0 };
  const seen = await caches.open(SEEN);
  let bytes = 0;
  const keys = await seen.keys();
  for (const request of keys) bytes += await entryBytes(await seen.match(request));
  return { files: keys.length, bytes };
}

export async function removeSeen() {
  const { bytes } = await seenBytes();
  await dropCache(SEEN);
  return bytes;
}

// The page's files kept for offline use: { version, files, bytes } (null: none, as with
// `wasm-vm serve` or zig-out/web without build/site.sh).
export async function shellKept() {
  if (typeof caches === 'undefined') return null;
  const name = (await caches.keys()).find((n) => n.startsWith(`${PREFIX}shell-`));
  if (!name) return null;
  const cache = await caches.open(name);
  let bytes = 0;
  const keys = await cache.keys();
  for (const request of keys) bytes += (await (await cache.match(request)).blob()).size;
  return { version: name.slice(`${PREFIX}shell-`.length), files: keys.length, bytes };
}

// Makes sure this page's service worker is sw.js's latest version (online), and switches to a new
// one: resolves when there's none, or when the page stays on its version (another tab of the site
// is open: `say` tells), else reloads the page. `say(text)`: what's going on, for the status line.
export async function updatePage(say, reload) {
  const sw = navigator.serviceWorker;
  let reg = await sw.getRegistration();
  try {
    // (Offline, or a server that takes too long: this version.)
    const timeout = sleep(5000).then(() => {
      throw new Error('timed out');
    });
    if (!reg?.active || new URL(reg.active.scriptURL).pathname.split('/').pop() !== 'sw.js') {
      // Still coi-serviceworker (an older version of the site), or none.
      reg = await Promise.race([sw.register('sw.js'), timeout]);
    } else {
      await Promise.race([reg.update(), timeout]);
    }
  } catch {
    return;
  }
  const next = reg.installing ?? reg.waiting;
  if (!next) return;
  // Some tries at most per tab and minute (a broken deployment doesn't reload the page forever).
  const tries = JSON.parse(sessionStorage.getItem('swUpdates') ?? '[]').filter((t) => Date.now() - t < 60_000);
  if (tries.length >= 2) return;
  say('a new version of the page: downloading it, then reloading');
  await new Promise((resolve) => {
    const settled = () => ['installed', 'activating', 'activated', 'redundant'].includes(next.state);
    if (settled()) return resolve();
    next.addEventListener('statechange', () => settled() && resolve());
    setTimeout(resolve, 180_000);
  });
  if (next.state === 'redundant' || next.state === 'installing') return;
  if (next.state === 'installed') {
    const answer = await new Promise((resolve) => {
      const channel = new MessageChannel();
      channel.port1.onmessage = ({ data }) => resolve(data);
      next.postMessage({ type: 'activate' }, [channel.port2]);
      setTimeout(() => resolve({ ok: false, tabs: 0 }), 10_000);
    });
    if (!answer.ok) {
      say(`a new version of the page is ready: it starts once the site's other ${answer.tabs > 2 ? `${answer.tabs - 1} tabs close` : 'tab closes'}`);
      return;
    }
  }
  if (sw.controller !== next) {
    await new Promise((resolve) => {
      sw.addEventListener('controllerchange', resolve, { once: true });
      setTimeout(resolve, 10_000);
    });
  }
  sessionStorage.setItem('swUpdates', JSON.stringify([...tries, Date.now()]));
  reload();
  await new Promise(() => {});
}
