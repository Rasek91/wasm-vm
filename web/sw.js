// The page's service worker (registered by main.js, offline.js, landing.js): cross-origin isolation where the
// server sends no COOP/COEP headers (GitHub Pages), the page's Content-Security-Policy as a header,
// offline use, and downloads that the page makes as they go.
//
// Isolation: every response it gives the page gets Cross-Origin-Opener-Policy: same-origin,
// Cross-Origin-Embedder-Policy: require-corp and Cross-Origin-Resource-Policy: cross-origin (as
// coi-serviceworker did before it), so the page can use SharedArrayBuffer. COEP require-corp in
// every browser: credentialless isn't in Safari.
//
// Offline (Cache Storage, all of it under names that start with wasm-vm-):
//   - wasm-vm-shell-<version>: the page's own files (index.html, console.html, the scripts, the engines, vendor/,
//     the icons), all of one version of the site. build/site.sh writes the BUILD line below: the
//     version and every file's SHA-256 (null: not kept, tailnet.wasm, which needs the network
//     anyway). A new version installs a new worker, which downloads all of them (checking each
//     hash, so a file of another version fails the install, which is tried again later) before it
//     takes over; the page then runs either the old version's files or the new one's, never a mix
//     (offline.js updatePage: it switches only when it's the only tab of the page, and reloads).
//     Without a build/site.sh line (zig-out/web as it is, version 'dev') nothing is kept: every file
//     comes from the network, as files change while they're worked on.
//   - wasm-vm-image <base> <tag>: an image made available offline (offline.js makeOffline): its
//     vm.json, kernel, initrd and all its chunks; <base> is its directory's URL, <tag> the start of
//     its vm.json's SHA-256.
//   - wasm-vm-seen: what images the page booted online fetched: every chunk (they're named by their
//     content: one never changes), and the vm.json, kernel and initrd beside a vm.json it fetched.
// The page's files come from their version's cache. A chunk comes from any cache that has it, else
// from the network (and is kept in wasm-vm-seen). Any other file of the page's origin comes from
// the network (kept in wasm-vm-seen if it's an image's), and only if the network fails from a cache:
// an offline image whose directory holds it first (the closest), so an image's vm.json, kernel and
// initrd come from one place. A chunk neither here nor on the network is a 503 that says so.
//
// Downloads (save.js): the page says that it has one, and goes to a URL of its own under download/; the answer
// is a stream of what the page sends, piece by piece, as the browser takes them. Nothing is kept here.
//
// Requests with the x-wasm-vm-offline header (offline.js's own downloads) and other origins'
// pass through (the latter only made isolated).

// The page's Content-Security-Policy as a header, for the hosts that send none (wasm-vm serve sends
// the same): only as a header can it say who may frame the page, and the page's workers have only
// this one. The pages have it in a <meta> too, with the hashes of their inline scripts for the
// 'unsafe-inline' here: both apply, so no other inline script runs.
const CSP = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval' 'unsafe-inline'; worker-src 'self' blob:; connect-src * data: blob:; img-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; manifest-src 'self' data:; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

const BUILD = { version: 'dev', files: {} }; // build/site.sh writes this line

const PREFIX = 'wasm-vm-';
const SHELL = `${PREFIX}shell-${BUILD.version}`;
const SEEN = `${PREFIX}seen`;
const IMAGE = `${PREFIX}image `;
const BYPASS = 'x-wasm-vm-offline';
const BYTES = 'x-wasm-vm-bytes';
const dev = BUILD.version === 'dev';
const scope = new URL(self.registration.scope);
// URL (no query) -> SHA-256 hex, or null for a file that isn't kept.
const shellFiles = new Map(Object.entries(BUILD.files).map(([path, hash]) => [new URL(path, scope).href, hash]));
const indexUrl = new URL('index.html', scope).href;
const consoleUrl = new URL('console.html', scope).href;

const hex = (buffer) => Array.from(new Uint8Array(buffer), (b) => b.toString(16).padStart(2, '0')).join('');

self.addEventListener('install', (event) => {
  // The first worker, or one after coi-serviceworker (which kept nothing), takes over at once;
  // after an older version of this one, the page decides when (message 'activate' below).
  const active = self.registration.active;
  const first = !active || !/\/sw\.js$/.test(new URL(active.scriptURL).pathname);
  if (dev || first) self.skipWaiting();
  // The first one installs even if a file didn't download (it comes from the network then): the
  // page needs it for its isolation. A new version doesn't: the old one stays, and it's tried again.
  if (!dev) event.waitUntil(first ? precache().catch((e) => console.warn(`sw: not all of the page is kept: ${e.message}`)) : precache());
});

async function precache() {
  const cache = await caches.open(SHELL);
  await Promise.all([...shellFiles].map(async ([url, hash]) => {
    if (hash === null || (await cache.match(url))) return;
    // Past the HTTP cache, which may hold the older version's file.
    const response = await fetch(url, { cache: 'reload' });
    if (!response.ok) throw new Error(`${url}: ${response.status} ${response.statusText}`);
    const body = await response.arrayBuffer();
    const got = hex(await crypto.subtle.digest('SHA-256', body));
    if (got !== hash) throw new Error(`${url} isn't version ${BUILD.version}'s (a deployment under way?)`);
    const type = response.headers.get('content-type');
    await cache.put(url, new Response(body, { headers: type ? { 'content-type': type } : {} }));
  }));
}

self.addEventListener('activate', (event) => event.waitUntil((async () => {
  for (const name of await caches.keys()) {
    if (name.startsWith(`${PREFIX}shell-`) && name !== SHELL) await caches.delete(name);
  }
  await self.clients.claim();
})()));

// 'activate' (from a page, to this worker while it waits): take over if that page is the only one
// of this site (another tab still runs the old version's files); the answer says.
self.addEventListener('message', (event) => {
  if (event.data?.type === 'download' && event.data.url.startsWith(DOWNLOADS)) {
    downloads.set(event.data.url, { ...event.data, port: event.ports[0] });
    event.ports[0].postMessage('ready');
  }
  // (A download's page says 'ping' now and then, which keeps this worker running.)
  if (event.data?.type !== 'activate') return;
  event.waitUntil((async () => {
    const tabs = (await self.clients.matchAll({ type: 'window', includeUncontrolled: true })).filter((c) => c.url.startsWith(scope.href));
    const ok = tabs.length <= 1;
    if (ok) await self.skipWaiting();
    event.ports[0]?.postMessage({ ok, tabs: tabs.length });
  })());
});

const DOWNLOADS = new URL('download/', scope).href;
const downloads = new Map(); // URL -> { name, size, port }

// The download at `url`, once. (If there's none, no content: the page that went there stays.)
function download(url) {
  const d = downloads.get(url);
  downloads.delete(url);
  if (!d) return new Response(null, { status: 204 });
  const { name, size, port } = d;
  let next = null; // (the pull that waits for its piece)
  const body = new ReadableStream({
    start(controller) {
      port.onmessage = ({ data }) => {
        if (data === 'end') controller.close();
        else if (data.error) controller.error(new Error(data.error));
        else controller.enqueue(data);
        next?.();
      };
    },
    pull: () => new Promise((resolve) => {
      next = resolve;
      port.postMessage('pull');
    }),
    cancel: () => port.postMessage('cancel'),
  }, { highWaterMark: 0 });
  const file = encodeURIComponent(name).replace(/['()*]/g, (c) => `%${c.charCodeAt(0).toString(16)}`);
  return new Response(body, { headers: { 'content-type': 'application/octet-stream', 'content-disposition': `attachment; filename*=UTF-8''${file}`,
    'x-content-type-options': 'nosniff', ...(size === null ? {} : { 'content-length': String(size) }) } });
}

self.addEventListener('fetch', (event) => {
  const r = event.request;
  if (r.url.startsWith(DOWNLOADS)) {
    event.respondWith(download(r.url));
    return;
  }
  if (r.cache === 'only-if-cached' && r.mode !== 'same-origin') return;
  if (r.headers.has(BYPASS)) return;
  event.respondWith(respond(event).then(isolate));
});

function isolate(response) {
  if (response.status === 0) return response;
  const headers = new Headers(response.headers);
  headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
  headers.set('Cross-Origin-Resource-Policy', 'cross-origin');
  headers.set('Cross-Origin-Opener-Policy', 'same-origin');
  // (With the server's own, if it has one: both apply.)
  headers.append('Content-Security-Policy', CSP);
  // (A kept file's size, for the page's download progress.)
  if (headers.has(BYTES) && !headers.has('content-length')) headers.set('content-length', headers.get(BYTES));
  headers.delete(BYTES);
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}

async function respond(event) {
  const r = event.request;
  const url = new URL(r.url);
  if (url.origin !== scope.origin || (r.method !== 'GET' && r.method !== 'HEAD') || !url.href.startsWith(scope.href)) return fetch(r);
  const path = url.origin + url.pathname;
  // The pages themselves, whatever the query: the start page (the site's directory or its
  // index.html) and the console (console.html).
  if (r.mode === 'navigate' && (path === scope.href || path === indexUrl)) return shell(r, indexUrl);
  if (r.mode === 'navigate' && path === consoleUrl) return shell(r, consoleUrl);
  if (shellFiles.has(path) && !url.search) return shell(r, path);
  if (/\/chunks\/[0-9a-f]+$/.test(url.pathname) && !url.search && r.method === 'GET') return chunk(event, url.href);
  return file(event);
}

async function shell(r, url) {
  if (dev) return fetch(r);
  const cache = await caches.open(SHELL);
  const hit = await cache.match(url);
  if (hit) return hit;
  // Not kept (the first install missed it): kept now, if it's this version's.
  const response = await fetch(r);
  const hash = shellFiles.get(url);
  if (!hash || r.method !== 'GET' || response.status !== 200) return response;
  const body = await response.arrayBuffer();
  if (hex(await crypto.subtle.digest('SHA-256', body)) === hash) {
    const type = response.headers.get('content-type');
    await cache.put(url, new Response(body.slice(0), { headers: type ? { 'content-type': type } : {} })).catch(() => {});
  }
  return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers });
}

async function chunk(event, url) {
  const hit = await caches.match(url);
  if (hit) return hit;
  let response;
  try {
    response = await fetch(event.request);
  } catch {
    return new Response(null, { status: 503, statusText: 'Service Unavailable (offline, and this chunk was never downloaded: Make available offline)' });
  }
  if (response.status !== 200) return response;
  const body = await response.arrayBuffer();
  event.waitUntil(keep(url, body, response.headers));
  return new Response(body, { headers: response.headers });
}

async function file(event) {
  const r = event.request;
  // Downloads meant to bypass caches (the OCI pull's registry requests), and parts of files.
  if (r.cache === 'no-store' || r.cache === 'reload' || r.headers.has('range')) return fetch(r);
  try {
    const response = await fetch(r);
    if (r.method === 'GET' && response.status === 200 && response.type === 'basic') {
      const dir = r.url.replace(/[?#].*$/, '').replace(/[^/]*$/, '');
      const seen = await caches.open(SEEN);
      if (r.url.endsWith('/vm.json') || (await seen.match(`${dir}vm.json`))) {
        const body = await response.arrayBuffer();
        event.waitUntil(keep(r.url, body, response.headers, seen));
        return new Response(body, { headers: response.headers });
      }
    }
    return response;
  } catch (e) {
    const hit = await fallback(r.url);
    if (!hit) throw e;
    return r.method === 'HEAD' ? new Response(null, { status: hit.status, headers: hit.headers }) : hit;
  }
}

// Into wasm-vm-seen, unless it's there already (the same ETag or Last-Modified and size). A full
// storage only means it isn't kept.
async function keep(url, body, headers, seen = null) {
  try {
    seen ??= await caches.open(SEEN);
    const old = await seen.match(url);
    const same = (h) => old && headers.get(h) && old.headers.get(h) === headers.get(h);
    if (same('etag') || (same('last-modified') && Number(old.headers.get(BYTES)) === body.byteLength)) return;
    const h = { [BYTES]: String(body.byteLength) };
    for (const name of ['content-type', 'etag', 'last-modified']) if (headers.get(name)) h[name] = headers.get(name);
    await seen.put(url, new Response(body, { headers: h }));
  } catch (e) {
    console.warn(`sw: not kept: ${url}: ${e.message}`);
  }
}

// A file of the origin while the network fails: from the offline image whose directory is the
// closest to it, else from what the page fetched before.
async function fallback(url) {
  const bases = (await caches.keys()).filter((n) => n.startsWith(IMAGE)).map((n) => [n, n.slice(IMAGE.length, n.lastIndexOf(' '))])
    .filter(([, base]) => url.startsWith(base)).sort((a, b) => b[1].length - a[1].length);
  for (const [name] of bases) {
    const hit = await (await caches.open(name)).match(url);
    if (hit) return hit;
  }
  return (await (await caches.open(SEEN)).match(url)) ?? null;
}
