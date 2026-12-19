// Images made available offline (web/offline.js) against a Cache Storage and a network in memory:
// what an image needs, downloading it (copying what's here already), going on after a stop, a new
// version replacing the old one, removing it. Part of `zig build test`:
//   node test/node/offline.mjs
import assert from 'node:assert/strict';

class MemoryCache {
  entries = new Map(); // url -> { body, headers }
  async match(request) {
    const e = this.entries.get(typeof request === 'string' ? request : request.url);
    return e ? new Response(e.body.slice(0), { headers: e.headers }) : undefined;
  }
  async put(request, response) {
    this.entries.set(typeof request === 'string' ? request : request.url, { body: await response.arrayBuffer(), headers: [...response.headers] });
  }
  async delete(request) {
    return this.entries.delete(typeof request === 'string' ? request : request.url);
  }
  async keys() {
    return [...this.entries.keys()].map((url) => ({ url }));
  }
}
const store = new Map();
globalThis.caches = {
  async open(name) {
    if (!store.has(name)) store.set(name, new MemoryCache());
    return store.get(name);
  },
  async has(name) {
    return store.has(name);
  },
  async delete(name) {
    return store.delete(name);
  },
  async keys() {
    return [...store.keys()];
  },
  async match(url) {
    for (const c of store.values()) {
      const hit = await c.match(url);
      if (hit) return hit;
    }
    return undefined;
  },
};
// The site: files by URL; every request counted; `failAfter` requests, then the network is gone.
const site = new Map();
const requests = [];
let failAfter = Infinity;
globalThis.fetch = async (url, init = {}) => {
  init.signal?.throwIfAborted();
  assert.equal(init.headers?.['x-wasm-vm-offline'], '1', 'downloads bypass the service worker');
  if (requests.length >= failAfter) throw new TypeError('Failed to fetch');
  requests.push(String(url));
  const body = site.get(String(url));
  return body ? new Response(body) : new Response(null, { status: 404, statusText: 'Not Found' });
};

const { makeOffline, offlineImages, offlinePlan, offlineState, removeOffline, removeSeen, seenBytes } = await import('../../web/offline.js');

const base = 'https://example.org/site/image/';
const json = `${base}vm.json`;
const bytes = (n, fill) => new Uint8Array(n).fill(fill);
function image(hashes, kernel = 'k1') {
  site.set(`${base}kernel`, new TextEncoder().encode(kernel));
  site.set(`${base}initrd`, bytes(30, 7));
  for (const h of hashes) if (h) site.set(`${base}chunks/${h}`, bytes(100, parseInt(h, 16) & 255));
  return JSON.stringify({ version: 1, kernel: 'kernel', initrd: 'initrd', disk: { size: hashes.length * 1024, chunk_size: 1024, compression: 'deflate-raw', chunks: hashes } });
}

const tests = {
  'the plan: every chunk that isn\'t zeros once, the kernel and initrd, at most their uncompressed size'() {
    const text = JSON.stringify({ kernel: 'kernel', initrd: '../initrd', disk: { chunk_size: 1024, chunks: ['aa', null, 'bb', 'aa'] },
      disks: [{ chunk_size: 1024, chunks: [null, 'cc', 'bb'] }] });
    const plan = offlinePlan(json, text);
    assert.equal(plan.base, base);
    assert.deepEqual(plan.files, [`${base}kernel`, 'https://example.org/site/initrd']);
    assert.deepEqual(plan.chunks, ['aa', 'bb', 'cc'].map((h) => `${base}chunks/${h}`));
    assert.equal(plan.most, 3 * 1024);
    // A full disk image boots the disk's kernel: there's none to keep.
    assert.deepEqual(offlinePlan(json, JSON.stringify({ boot: 'disk', disk: { chunk_size: 512, chunks: [] } })).files, []);
  },

  async 'a download keeps everything, copies what was read before, and stops and goes on'() {
    const text = image(['01', null, '02', '03', '04', '05', '06', '07', '08']);
    // Booting online read chunk 01 and the kernel (sw.js keeps them in wasm-vm-seen).
    const seen = await caches.open('wasm-vm-seen');
    await seen.put(`${base}chunks/01`, new Response(site.get(`${base}chunks/01`)));
    await seen.put(`${base}kernel`, new Response(site.get(`${base}kernel`)));
    assert.equal(await offlineState(json, text), 'none');
    // The network goes after 3 requests: the download stops (each chunk tried 3 times).
    requests.length = 0;
    failAfter = 3;
    await assert.rejects(makeOffline(json, text), /Failed to fetch/);
    assert.equal(await offlineState(json, text), 'partial');
    const [partial] = await offlineImages();
    assert.equal(partial.complete, false);
    assert.equal(partial.chunks, 4); // 01 copied, three downloaded
    // Back: it goes on where it stopped.
    failAfter = Infinity;
    requests.length = 0;
    const progress = [];
    const r = await makeOffline(json, text, { onProgress: (p) => progress.push(p) });
    assert.equal(requests.filter((u) => u.includes('/chunks/')).length, 4);
    assert.deepEqual(requests.slice(-2), [`${base}kernel`, `${base}initrd`]);
    assert.equal(r.chunks, 8);
    assert.equal(r.bytes, 8 * 100 + 2 + 30 + text.length);
    assert.equal(progress.at(-1).done, 8);
    assert.equal(await offlineState(json, text), 'current');
    const [done] = await offlineImages();
    assert.equal(done.complete, true);
    assert.equal(done.bytes, r.bytes);
    // What was kept in wasm-vm-seen is in the offline image now, not twice.
    assert.equal((await seenBytes()).files, 0);
    const cache = await caches.open(done.name);
    assert.equal(await (await cache.match(json)).text(), text);
    assert.deepEqual(new Uint8Array(await (await cache.match(`${base}chunks/05`)).arrayBuffer()), site.get(`${base}chunks/05`));
  },

  async 'stopped by its signal, nothing is lost'() {
    const text = image(['11', '12', '13']);
    const stop = new AbortController();
    stop.abort();
    await assert.rejects(makeOffline(json, text, { signal: stop.signal }), { name: 'AbortError' });
    assert.equal(await offlineState(json, text), 'partial');
  },

  async 'a new version of the image: the old one is "older", then replaced, its chunks copied, not downloaded'() {
    for (const i of await offlineImages()) await removeOffline(i.name);
    const v1 = image(['21', '22', '23']);
    await makeOffline(json, v1);
    const v2 = image(['21', '22', '24'], 'k2');
    assert.equal(await offlineState(json, v2), 'older');
    requests.length = 0;
    const r = await makeOffline(json, v2);
    assert.deepEqual(requests, [`${base}chunks/24`, `${base}kernel`, `${base}initrd`]);
    assert.ok(r.removed > 0);
    const list = await offlineImages();
    assert.equal(list.length, 1);
    assert.equal(await offlineState(json, v2), 'current');
    assert.equal(await offlineState(json, v1), 'older');
  },

  async 'removing an image or what was seen frees their bytes'() {
    const [i] = await offlineImages();
    assert.equal(await removeOffline(i.name), i.bytes);
    assert.deepEqual(await offlineImages(), []);
    assert.equal(await caches.has(i.name), false);
    const seen = await caches.open('wasm-vm-seen');
    await seen.put(`${base}chunks/99`, new Response(bytes(50, 1), { headers: { 'x-wasm-vm-bytes': '50' } }));
    assert.deepEqual(await seenBytes(), { files: 1, bytes: 50 });
    assert.equal(await removeSeen(), 50);
    assert.deepEqual(await seenBytes(), { files: 0, bytes: 0 });
  },
};

for (const [name, test] of Object.entries(tests)) {
  await test();
  console.log(`ok  ${name}`);
}
