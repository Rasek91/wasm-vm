// The page's OCI pull (#oci=, oci.js pullOci starts this worker): pulls an image from a registry
// that allows CORS and builds the disk `wasm-vm image --oci` would, with ocipull.wasm (the image
// tools' Zig code, src/ocipull/) doing everything but the fetch() calls and OPFS, which are here.
//
// OPFS (under wasm-vm/oci/):
//   blobs/<hex>              the blobs pulled (manifests, configs, layers), by digest, each checked
//                            against it (a download goes to <hex>.part first)
//   refs/<hex>.json          what a reference (its SHA-256) resolved to: { name, digest, time }
//   tars/<hex>               while a disk is built: a compressed layer's tar (by diff_id), which
//                            the tree's files point into; removed when the build ends
//   images/<hex>/            an image built from the manifest <hex>: chunks (the pack: the disk's
//                            chunks compressed with deflate-raw, each unique one once, back to
//                            back), run.json (what it runs), meta.json, and disk.json (vm.json's
//                            disk, with each chunk's slot in the pack and the slots' offsets),
//                            written last: an image without one is unfinished (older builds: an
//                            uncompressed pack, a slot per chunk size, no offsets)
// A reference that was resolved before boots from images/ without any request (#oci=...&pull=1
// resolves it again); a digest reference needs none either way. A Web Lock keeps two tabs from
// pulling at once (and the storage list from removing what a pull uses, oci.js).
//
// The build streams: one layer at a time, ocipull.wasm reads its blob and writes its tar through
// sync access handles (file_read and file_write, called from inside the module), and the tree it
// stacks keeps where each file's data is in those files, not the data; the filesystem's chunks are
// made one at a time from them. The module's memory holds the tree and the filesystem's metadata
// (its size grows with the number of files, not their bytes); the storage holds the blobs, the
// tars while the disk is built, and the pack.
//
// Credentials (#oci=...&auth=, oci.js): `auth` { user, secret } comes with the message and lives in
// this worker's memory only, for the pull: as Basic on the token endpoint's request (a Bearer
// challenge) or on every request to the registry (a Basic challenge). Never written to OPFS,
// never in a message or the progress (ocipull.wasm only knows that there are some). fetch() drops
// the Authorization header on a redirect to another origin (blobs from a CDN).
//
// Through a CORS proxy (#oci=...&proxy=, `wasm-vm cors-proxy --registry`): every registry and
// token-endpoint URL (of proxyhosts' hosts, if listed) is fetched as <prefix><url>; the module
// only ever sees the real URLs (so its checks of where credentials may go are of the real token
// endpoint), the proxy follows the blobs' redirects (and drops Authorization on one to another
// host, as the browser does). Credentials never go to a proxy over plain http but on this machine.
import { isLocal, proxied } from './fetchnet.js';
import { opfsDirectory, opfsRemove } from './opfs.js';
import { BOOT_PATIENCE_MS, HttpError, RETRY_STATUSES, fetchRetry, offline, retrying, waitText, watch } from './retry.js';

const ROOT = 'wasm-vm/oci';
const PROGRESS_MS = 200;
const enc = new TextEncoder();
const dec = new TextDecoder();

let w = null; // ocipull.wasm's exports
let memory = null;

// The build's files, by the module's ids (Files.open): sync access handles.
let files = null;

class Files {
  constructor(onIo) {
    this.handles = [];
    this.onIo = onIo;
    this.error = null;
    this.read = 0;
    this.written = 0;
  }

  // The module's id for the file `name` (of the module: "blobs/<hex>", "tars/<hex>"), `dir`'s
  // `file`, opened.
  async open(name, dir, file, create = false) {
    const [len] = put(name);
    const id = check(w.file(len));
    this.handles[id] ??= await (await dir.getFileHandle(file, { create })).createSyncAccessHandle();
    return id;
  }

  close() {
    for (const h of this.handles) h?.close();
    this.handles = [];
  }
}

// ocipull.wasm's imports: the build's files, read and written synchronously (-1: failed, the
// error in files.error).
const imports = {
  env: {
    file_read(id, ptr, len, at) {
      try {
        const n = files.handles[id].read(new Uint8Array(memory.buffer, ptr, len), { at });
        files.read += n;
        files.onIo();
        return n;
      } catch (e) {
        files.error ??= e;
        return -1;
      }
    },
    file_write(id, ptr, len, at) {
      try {
        const n = files.handles[id].write(new Uint8Array(memory.buffer, ptr, len), { at });
        files.written += n;
        files.onIo();
        return n;
      } catch (e) {
        files.error ??= e;
        return -1;
      }
    },
  },
};

async function load() {
  if (w) return;
  const bytes = await fetchRetry(new URL('./ocipull.wasm', import.meta.url), { what: 'ocipull.wasm', patience: BOOT_PATIENCE_MS });
  const { instance } = await WebAssembly.instantiate(bytes, imports);
  w = instance.exports;
  memory = w.memory;
}

// The browser's storage for the page is full (or the error as it is).
async function storageError(e, what) {
  if (e?.name !== 'QuotaExceededError') return e;
  const { usage = 0, quota = 0 } = await navigator.storage.estimate().catch(() => ({}));
  return new Error(`${what}: the browser's storage for this page is full (${mb(usage)} MB used of the ${mb(quota)} MB it allows): ` +
    'remove pulled images or snapshots in Storage, or free disk space');
}

// Bytes into the module's scratch (several arguments one after the other).
function put(...parts) {
  const bytes = parts.map((p) => (typeof p === 'string' ? enc.encode(p) : p));
  const len = bytes.reduce((n, b) => n + b.length, 0);
  const ptr = w.scratch(len);
  if (!ptr && len) throw new Error('out of memory');
  let at = ptr;
  for (const b of bytes) {
    new Uint8Array(memory.buffer, at, b.length).set(b);
    at += b.length;
  }
  return bytes.map((b) => b.length);
}

function resultBytes() {
  return new Uint8Array(memory.buffer, w.result_ptr(), w.result_len()).slice();
}

function resultText() {
  return dec.decode(resultBytes());
}

// A call's status: throws the module's message if it failed.
function check(status) {
  if (status < 0) throw new Error(resultText());
  return status;
}

async function sha256Hex(text) {
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', enc.encode(text)));
  return Array.from(d, (b) => b.toString(16).padStart(2, '0')).join('');
}

async function readJson(dir, name) {
  try {
    return JSON.parse(await (await (await dir.getFileHandle(name)).getFile()).text());
  } catch {
    return null;
  }
}

async function writeFile(dir, name, data) {
  const access = await (await dir.getFileHandle(name, { create: true })).createSyncAccessHandle();
  try {
    const bytes = typeof data === 'string' ? enc.encode(data) : data;
    access.truncate(0);
    access.write(bytes, { at: 0 });
    access.flush();
  } finally {
    access.close();
  }
}

// The size of a file of `dir` (null: none).
async function fileSize(dir, name) {
  try {
    return (await (await dir.getFileHandle(name)).getFile()).size;
  } catch {
    return null;
  }
}

// An image built before: { disk, run, meta } (null: none, or unfinished).
async function builtImage(hex) {
  let dir;
  try {
    dir = await opfsDirectory(`${ROOT}/images/${hex}`, false);
  } catch {
    return null;
  }
  const disk = await readJson(dir, 'disk.json');
  const run = await readJson(dir, 'run.json');
  if (!disk || !run) return null;
  return { disk, run, meta: await readJson(dir, 'meta.json') };
}

// The Authorization header for a user and secret (Basic).
function basic({ user, secret }) {
  const bytes = enc.encode(`${user}:${secret}`);
  let text = '';
  for (const b of bytes) text += String.fromCharCode(b);
  return `Basic ${btoa(text)}`;
}

// The page's answer when the worker asks for credentials (`ask`).
let answered = null;

class Puller {
  constructor({ ref, max, refresh, pin, auth, ask, proxy = null }, progress) {
    Object.assign(this, { ref, max, refresh, pin, proxy, progress });
    // (A closure, not a property: nothing that dumps the object shows it.)
    let credentials = auth ? basic(auth) : null;
    this.credentials = () => credentials;
    // Asks the page for them (once, if `ask`): true if there are some now.
    let askable = !!ask && !auth;
    this.ask = async () => {
      if (!askable) return false;
      askable = false;
      const answer = await new Promise((resolve) => {
        answered = resolve;
        postMessage({ type: 'credentials', name: this.name });
      });
      if (!answer) return false;
      credentials = basic(answer);
      check(w.credentials());
      return true;
    };
    this.authorization = null;
    this.counters = { requests: 0, downloaded: 0, cachedBlobs: 0, downloadedBlobs: 0 };
    this.shown = 0;
  }

  say(text, force = false) {
    if (!force && performance.now() - this.shown < PROGRESS_MS) return;
    this.shown = performance.now();
    this.progress(text);
  }

  // fetch() of a registry URL: the bearer-token flow on a 401 (the challenge and the token are
  // the module's), a failed fetch() said in words (CORS, most likely). `first`: the first
  // manifest, whose 404 tries the registry under a path prefix (the module's next_base).
  async fetch(url, what, accept = null, first = false) {
    for (let tries = 0; ; tries++) {
      const headers = {};
      if (accept && !this.simple) headers.Accept = accept;
      if (this.authorization) headers.Authorization = this.authorization;
      let response;
      try {
        try {
          response = await this.send(url, { headers });
        } catch (e) {
          // A static registry (files on GitHub Pages, a bucket) allows CORS but answers no
          // preflight, which the Accept header (longer than the 128 bytes of a "simple" request)
          // needs: without it, a request is simple, and a static file is what it is anyway.
          if (!headers.Accept || headers.Authorization) throw e;
          delete headers.Accept;
          response = await this.send(url, { headers });
          this.simple = true;
        }
      } catch (e) {
        // Under a path, the host's root may not allow CORS where the registry does (a GitHub
        // Pages project site: no user site at the root): the next prefix, the first error if
        // none works.
        if (!(first && !this.authorization && w.next_base() > 0)) throw this.firstError ?? e;
        this.firstError ??= e;
        url = resultText();
        tries = -1;
        continue;
      }
      if (response.status === 404 && first && !this.authorization) {
        if (w.next_base() > 0) {
          url = resultText();
          tries = -1; // (a token, if the registry there wants one)
          continue;
        }
      }
      if (response.status === 401 && tries === 0) {
        // A challenge is the registry's only if the registry answered: a host it redirects to (a
        // blob's CDN) could name a token endpoint of its own, which would get the credentials. (No
        // use in a token without them: fetch() drops Authorization on such a redirect. The CORS
        // proxy refuses to pass such a challenge on.)
        const from = response.url ? new URL(response.url).origin : null;
        if (from && !proxied(this.proxy, url) && from !== new URL(url).origin) {
          throw new Error(`${this.name}: authentication required: the registry redirects ${what} to ${from}, which wants credentials, ` +
            'and they only go to the registry itself: name that one in the reference if it is the image\'s registry');
        }
        const challenge = response.headers.get('www-authenticate');
        if (!challenge) {
          if (proxied(this.proxy, url)) {
            throw new Error(`${this.name}: authentication required (HTTP 401 for ${what}), and the CORS proxy (#proxy=${this.proxy.host}) ` +
              'doesn\'t pass the registry\'s challenge on: run wasm-vm cors-proxy with --registry');
          }
          throw new Error(`${this.name}: authentication required (HTTP 401 for ${what}), and the registry doesn't let the page read ` +
            'its challenge (WWW-Authenticate isn\'t in Access-Control-Expose-Headers)');
        }
        // Basic: the credentials go to the registry itself (asked for first, if the page may).
        if (/^\s*basic\b/i.test(challenge) && !this.credentials()) await this.ask();
        put(challenge);
        check(w.challenge(enc.encode(challenge).length));
        const answer = resultText();
        if (answer === 'basic') {
          // (The module only answers so when there are credentials.)
          this.authorization = this.credentials();
          continue;
        }
        const tokenUrl = answer.slice('token '.length);
        let t = await this.send(tokenUrl, { headers: this.credentials() ? { Authorization: this.credentials() } : {} });
        // No anonymous token: with credentials, if the page may ask for them.
        if ((t.status === 401 || t.status === 403) && !this.credentials() && (await this.ask())) {
          put(challenge);
          check(w.challenge(enc.encode(challenge).length));
          t = await this.send(resultText().slice('token '.length), { headers: { Authorization: this.credentials() } });
        }
        const body = new Uint8Array(await t.arrayBuffer());
        const [len] = put(body);
        check(w.token(t.status, len));
        this.authorization = resultText();
        continue;
      }
      if (response.status !== 200) {
        const [len] = put(what);
        check(w.http_error(response.status, len));
      }
      return response;
    }
  }

  async send(url, { headers }) {
    this.counters.requests++;
    const via = this.proxy ? proxied(this.proxy, url) : null;
    if (via) return this.sendProxied(url, via, headers);
    try {
      return await this.waiting(url, { headers, credentials: 'omit', cache: 'no-store', referrerPolicy: 'no-referrer' });
    } catch (e) {
      const origin = new URL(url).origin;
      throw new Error(`${this.name}: the browser can't fetch ${url} (${e.message}): ${origin} doesn't allow CORS (no ` +
        'Access-Control-Allow-Origin for this page), or it can\'t be reached. The page can only pull from registries that send CORS ' +
        'headers: build the image with wasm-vm image --oci on the host and boot it with ?image=, or pull through a CORS proxy');
    }
  }

  // fetch(url, init) through retry.js: while the browser is offline it waits for the network (a
  // network error online is most likely CORS: it fails at once), and a server error (5xx, 429) is
  // tried again for up to 2 minutes, then its response is the answer. `shown`: the URL to name.
  async waiting(url, init, shown = url) {
    let last = null;
    try {
      return await retrying(`${this.name}: ${new URL(shown).host}`, async () => {
        const response = await fetch(url, init);
        if (!RETRY_STATUSES.has(response.status)) return response;
        last = response;
        throw new HttpError(new URL(shown).host, response);
      }, { patience: BOOT_PATIENCE_MS, retryIf: (e) => e instanceof HttpError || offline() });
    } catch (e) {
      if (e instanceof HttpError && last) return last;
      throw e;
    }
  }

  // `url` fetched as `via`, through the CORS proxy: its own refusals (X-Cors-Proxy-Error: a
  // wrong token, a destination its policy refuses, an upstream it can't reach) said as such.
  async sendProxied(url, via, headers) {
    const proxyUrl = new URL(this.proxy.prefix);
    if (headers.Authorization && this.credentials() && proxyUrl.protocol === 'http:' && !isLocal(proxyUrl.hostname)) {
      throw new Error(`${this.name}: the credentials of &auth= don't go to a CORS proxy over plain http (#proxy=${this.proxy.host}), ` +
        'except one on this machine: use an https:// proxy');
    }
    let response;
    try {
      response = await this.waiting(via, { headers, credentials: 'omit', cache: 'no-store', referrerPolicy: 'no-referrer' }, url);
    } catch (e) {
      throw new Error(`${this.name}: the browser can't fetch ${url} through the CORS proxy (#proxy=${this.proxy.host}): ${e.message}. ` +
        'The proxy may not be running, or not allow this page (wasm-vm cors-proxy --origin), or not be reachable');
    }
    if (response.headers.get('x-cors-proxy-error')) {
      const text = (await response.text().catch(() => '')).trim();
      throw new Error(`${this.name}: the CORS proxy (#proxy=${this.proxy.host}) refused ${url}: HTTP ${response.status}${text ? `: ${text}` : ''}`);
    }
    return response;
  }

  async bytes(url, what, accept, first = false) {
    const r = await this.fetch(url, what, accept, first);
    const body = new Uint8Array(await r.arrayBuffer());
    this.counters.downloaded += body.length;
    return { body, type: r.headers.get('content-type') ?? '' };
  }

  async run() {
    await load();
    const [refLen, pinLen] = put(this.ref, this.pin ?? '');
    check(w.start(refLen, pinLen, this.max ?? 0, this.credentials() ? 1 : 0));
    const [firstUrl, name, accept] = resultText().split('\n');
    this.name = name;
    const refs = await opfsDirectory(`${ROOT}/refs`);
    const refFile = `${(await sha256Hex(name)).slice(0, 32)}.json`;
    const digestRef = /@sha256:[0-9a-f]{64}$/.exec(name)?.[0].slice(1) ?? null;
    // Built before, by digest or as this reference resolved last time: no request at all.
    const known = this.pin ?? digestRef ?? (this.refresh ? null : (await readJson(refs, refFile))?.digest);
    if (known) {
      const built = await builtImage(known.slice(7));
      if (built) return { name, digest: known, cached: true, ...built };
    }

    // The manifest (through an index), the config.
    this.say(`${name}: resolving`, true);
    let url = firstUrl;
    let configUrl = null;
    let manifestBytes = null;
    for (let depth = 0; !configUrl; depth++) {
      const { body, type } = await this.bytes(url, depth === 0 ? (this.pin ? `the manifest ${this.pin}` : 'the tag') : 'the manifest', accept, depth === 0);
      manifestBytes = body;
      const [len, typeLen] = put(body, type);
      check(w.document(len, typeLen));
      const [kind, next] = resultText().split(' ');
      if (kind === 'config') configUrl = next;
      else url = next;
    }
    const config = await this.bytes(configUrl, 'the config');
    const [configLen] = put(config.body);
    check(w.config(configLen));
    const manifest = JSON.parse(resultText());
    const hex = manifest.digest.slice(7);
    // (A pinned digest isn't what the tag resolves to now.)
    if (!this.pin) await writeFile(refs, refFile, JSON.stringify({ name, digest: manifest.digest, time: Date.now() }));
    const built = await builtImage(hex);
    if (built) return { name, digest: manifest.digest, cached: true, ...built };

    // The layers: from OPFS if they're there, else downloaded (and checked) into it.
    const blobs = await opfsDirectory(`${ROOT}/blobs`);
    await writeFile(blobs, manifest.digest.slice(7), manifestBytes);
    await writeFile(blobs, manifest.config.slice(7), config.body);
    const total = manifest.total;
    // Room for the layers to download at least (the tars and the pack need more: the build says
    // when the storage is full).
    let missing = 0;
    for (const layer of manifest.layers) if ((await fileSize(blobs, layer.digest.slice(7))) !== layer.size) missing += layer.size;
    const { usage = 0, quota = Infinity } = await navigator.storage.estimate().catch(() => ({}));
    if (missing > quota - usage) {
      throw new Error(`${this.name}: ${mb(missing)} MB of layers to download, but the browser's storage for this page has ${mb(quota - usage)} MB free ` +
        `(${mb(usage)} used of ${mb(quota)} MB): remove pulled images or snapshots in Storage, or free disk space`);
    }
    let done = 0;
    for (const [i, layer] of manifest.layers.entries()) {
      const name = layer.digest.slice(7);
      if ((await fileSize(blobs, name)) === layer.size) {
        this.counters.cachedBlobs++;
      } else {
        await this.download(blobs, layer, i, manifest.layers.length, done, total);
        this.counters.downloadedBlobs++;
      }
      done += layer.size;
    }

    // The disk: the layers stacked (each from its blob, a compressed one through its tar), the
    // filesystem, its chunks compressed into the pack.
    const t0 = performance.now();
    const tars = await opfsDirectory(`${ROOT}/tars`);
    await clearDirectory(tars); // (a build that didn't end)
    const dir = await opfsDirectory(`${ROOT}/images/${hex}`);
    files = new Files(() => this.say(this.building()));
    let unpacked = 0;
    let stored = 0;
    let packBytes = 0;
    let chunks = 0;
    let diskText;
    let run;
    try {
      for (const [i, layer] of manifest.layers.entries()) {
        this.building = () => `${this.name}: unpacking layer ${i + 1}/${manifest.layers.length} (${mb(unpacked + files.written)} MB so far)`;
        this.say(this.building(), true);
        const blobHex = layer.digest.slice(7);
        const diffHex = manifest.diff_ids[i].slice(7);
        const blob = await files.open(`blobs/${blobHex}`, blobs, blobHex);
        const tar = await files.open(`tars/${diffHex}`, tars, diffHex, true);
        files.written = 0;
        const n = w.layer(i, blob, tar);
        if (n < 0) {
          if (files.error) throw await storageError(files.error, this.name);
          // A blob in OPFS that isn't what it should be: gone, so the next pull fetches it again.
          const message = resultText();
          if (/digest mismatch/.test(message)) {
            files.close();
            await blobs.removeEntry(blobHex).catch(() => {});
          }
          throw new Error(message);
        }
        unpacked += n;
      }
      this.building = () => `${this.name}: planning the filesystem (${mb(files.read)} MB read)`;
      this.say(this.building(), true);
      chunks = w.finish();
      if (chunks < 0) throw files.error ? await storageError(files.error, this.name) : new Error(resultText());
      const pack = await (await dir.getFileHandle('chunks', { create: true })).createSyncAccessHandle();
      try {
        pack.truncate(0);
        let i = 0;
        this.building = () => `${this.name}: writing the disk, ${Math.round((100 * i) / chunks)}% of ${mb(chunks * CHUNK)} MB (${mb(packBytes)} MB compressed)`;
        for (; i < chunks; i++) {
          const r = w.chunk(i);
          if (r === -1) throw files.error ? await storageError(files.error, this.name) : new Error(resultText());
          if (r >= 0 && r % 2 === 1) {
            const len = w.packed_len();
            try {
              pack.write(new Uint8Array(memory.buffer, w.packed_ptr(), len), { at: packBytes });
            } catch (e) {
              throw await storageError(e, this.name);
            }
            packBytes += len;
            stored++;
          }
          if (i % 64 === 0) this.say(this.building());
        }
        pack.flush();
      } finally {
        pack.close();
      }
      check(w.run_json());
      run = JSON.parse(resultText());
      check(w.disk_json());
      diskText = resultText();
    } finally {
      files.close();
      // The tars were for the build only (the pack has the disk now).
      await clearDirectory(tars).catch(() => {});
    }
    const wasmBytes = memory.buffer.byteLength;
    w.end();
    const meta = { name, digest: manifest.digest, built: Date.now(), layers: manifest.layers.length, compressed: total, unpacked,
      chunks, stored, packBytes, wasmBytes, ioRead: files.read, buildMs: Math.round(performance.now() - t0),
      blobs: [manifest.digest, manifest.config, ...manifest.layers.map((l) => l.digest)] };
    await writeFile(dir, 'run.json', JSON.stringify(run));
    await writeFile(dir, 'meta.json', JSON.stringify(meta));
    await writeFile(dir, 'disk.json', diskText);
    return { name, digest: manifest.digest, cached: false, disk: JSON.parse(diskText), run, meta };
  }

  // Layer `i` into blobs/<hex>, through <hex>.part, its digest checked as it comes. A download
  // that breaks off (a network error reading the body) starts over, once the network is back.
  download(blobs, layer, i, n, before, total) {
    return retrying(`${this.name}: layer ${i + 1}`, () => this.downloadOnce(blobs, layer, i, n, before, total),
      { patience: BOOT_PATIENCE_MS, retryIf: (e) => e instanceof TypeError });
  }

  async downloadOnce(blobs, layer, i, n, before, total) {
    const name = layer.digest.slice(7);
    const response = await this.fetch(layer.url, `layer ${i + 1} (${layer.digest})`);
    const part = await blobs.getFileHandle(`${name}.part`, { create: true });
    const access = await part.createSyncAccessHandle();
    let at = 0;
    try {
      access.truncate(0);
      w.hash_begin();
      const reader = response.body.getReader();
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (at + value.length > layer.size) {
          reader.cancel();
          throw new Error(`${this.name}: layer ${i + 1} (${layer.digest}) is larger than the ${layer.size} bytes the manifest says`);
        }
        try {
          access.write(value, { at });
        } catch (e) {
          reader.cancel();
          throw await storageError(e, this.name);
        }
        const [len] = put(value);
        w.hash_update(len);
        at += value.length;
        this.counters.downloaded += value.length;
        this.say(`${this.name}: layer ${i + 1}/${n}, ${mb(before + at)} of ${mb(total)} MB`);
      }
      access.flush();
    } finally {
      access.close();
    }
    const [len] = put(layer.digest);
    if (w.hash_check(len, layer.size) < 0) {
      const message = resultText();
      await blobs.removeEntry(`${name}.part`).catch(() => {});
      throw new Error(message);
    }
    await opfsRemove(`${ROOT}/blobs/${name}`);
    await part.move(name);
  }
}

const CHUNK = 128 << 10; // src/ocipull/root.zig chunk_size

// Removes the files of `dir` (the tars of a build).
async function clearDirectory(dir) {
  const names = [];
  for await (const name of dir.keys()) names.push(name);
  for (const name of names) await dir.removeEntry(name, { recursive: true }).catch(() => {});
}

function mb(n) {
  return (n / 1e6).toFixed(1);
}

// The cpio with /container/ for the initramfs: what `run` runs, with the page's options.
function containerCpio(run, options) {
  const [runLen, optionsLen] = put(JSON.stringify(run), JSON.stringify(options));
  check(w.container(runLen, optionsLen));
  return resultBytes();
}

onmessage = async ({ data }) => {
  if (data.type === 'credentials') {
    answered?.(data.auth);
    answered = null;
    return;
  }
  const progress = (text) => postMessage({ type: 'progress', text });
  const stop = watch((wait) => wait && progress(waitText(wait)));
  const t0 = performance.now();
  try {
    const puller = new Puller(data, progress);
    const pull = () => puller.run();
    const image = navigator.locks ? await navigator.locks.request('wasm-vm-oci', pull) : await pull();
    await load();
    const cpio = containerCpio(image.run, data.options);
    postMessage({ type: 'done', ...image, cpio, pack: `${ROOT}/images/${image.digest.slice(7)}/chunks`, ...puller.counters,
      ms: performance.now() - t0 }, [cpio.buffer]);
  } catch (e) {
    // (A trap in ocipull.wasm is a bug in it: oci.js says so. Where it is, for the console.)
    const trap = e instanceof WebAssembly.RuntimeError;
    if (trap) console.error(e);
    postMessage({ type: 'failed', message: e.message, trap });
  } finally {
    stop();
  }
};
