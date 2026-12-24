// The page's OCI pull (ocipull.wasm, as web/oci-worker.js drives it) in node, on the installed
// wasm32 build: a registry's answers made here (an index, a 401 with a bearer challenge, the token,
// the manifest, the config, three layers: gzip, plain tar with whiteouts and an opaque directory,
// zstd), the digests checked as the bytes come, the disk built, and its chunks compared with what
// `wasm-vm image --oci-layout` makes from the same image (zig-out/bin/wasm-vm), the pack's chunks
// (compressed) decompressing to them. The build's files (OPFS in the page) are buffers here, read
// in small pieces. Then the failures: a corrupt blob, no arm64 image, no anonymous token, too large.
//   node test/node/oci.mjs <zig install prefix, e.g. zig-out>
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { gzipSync, inflateRawSync } from 'node:zlib';

const prefix = process.argv[2] ?? 'zig-out';
const enc = new TextEncoder();
const dec = new TextDecoder();
const sha = (b) => createHash('sha256').update(b).digest('hex');
const digest = (b) => `sha256:${sha(b)}`;
const work = mkdtempSync(join(tmpdir(), 'wasm-vm-oci-'));
let failures = 0;

function check(name, ok, detail = '') {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${detail ? `: ${detail}` : ''}`);
}

// A minimal ustar writer (the layers): entries { name, data?, type: '0' | '5', mode }.
function tar(entries) {
  const blocks = [];
  for (const e of entries) {
    const data = e.data === undefined ? Buffer.alloc(0) : Buffer.from(e.data);
    const h = Buffer.alloc(512);
    h.write(e.name, 0, 100);
    h.write(`${(e.mode ?? (e.type === '5' ? 0o755 : 0o644)).toString(8).padStart(7, '0')}\0`, 100);
    h.write('0000000\0', 108);
    h.write('0000000\0', 116);
    h.write(`${data.length.toString(8).padStart(11, '0')}\0`, 124);
    h.write(`${(1767225600).toString(8).padStart(11, '0')}\0`, 136);
    h.write('        ', 148);
    h.write(e.type ?? '0', 156);
    h.write('ustar\0', 257);
    h.write('00', 263);
    let sum = 0;
    for (const b of h) sum += b;
    h.write(`${sum.toString(8).padStart(6, '0')}\0 `, 148);
    blocks.push(h, data, Buffer.alloc((512 - (data.length % 512)) % 512));
  }
  blocks.push(Buffer.alloc(1024));
  return Buffer.concat(blocks);
}

// The test image.
const l1 = tar([
  { name: 'etc/', type: '5' },
  { name: 'etc/passwd', data: 'root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534::/:/bin/false\n' },
  { name: 'etc/group', data: 'root:x:0:\nnogroup:x:65534:\n' },
  { name: 'etc/motd', data: 'hi\n' },
  { name: 'bin/', type: '5' },
  { name: 'bin/tool', data: '#!/bin/sh\n', mode: 0o755 },
  { name: 'data/', type: '5' },
  { name: 'data/gone', data: 'x' },
  { name: 'data/keep', data: 'kept' },
  { name: 'opq/', type: '5' },
  { name: 'opq/a', data: 'a' },
  { name: 'big', data: Buffer.alloc(3 << 20, 'abcdefgh') },
]);
const l2 = tar([
  { name: 'data/.wh.gone', data: '' },
  { name: 'etc/.wh.motd', data: '' },
  { name: 'opq/.wh..wh..opq', data: '' },
  { name: 'opq/b', data: 'b' },
]);
const l3 = tar([{ name: 'z.txt', data: 'zstd layer\n' }]);
const layers = [
  { bytes: gzipSync(l1), diffId: digest(l1), type: 'application/vnd.oci.image.layer.v1.tar+gzip' },
  { bytes: l2, diffId: digest(l2), type: 'application/vnd.oci.image.layer.v1.tar' },
  { bytes: execFileSync('zstd', ['-q', '-c'], { input: l3 }), diffId: digest(l3), type: 'application/vnd.oci.image.layer.v1.tar+zstd' },
];
const config = Buffer.from(JSON.stringify({ architecture: 'arm64', os: 'linux',
  config: { User: 'nobody', Env: ['PATH=/bin', 'A=1'], Entrypoint: ['/bin/tool'], Cmd: ['x'], WorkingDir: '/w' },
  rootfs: { type: 'layers', diff_ids: layers.map((l) => l.diffId) } }));
const manifest = Buffer.from(JSON.stringify({ schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
  config: { mediaType: 'application/vnd.oci.image.config.v1+json', digest: digest(config), size: config.length },
  layers: layers.map((l) => ({ mediaType: l.type, digest: digest(l.bytes), size: l.bytes.length })) }));
const indexOf = (platforms) => Buffer.from(JSON.stringify({ schemaVersion: 2, mediaType: 'application/vnd.oci.image.index.v1+json',
  manifests: platforms.map(([arch, d]) => ({ mediaType: 'application/vnd.oci.image.manifest.v1+json', digest: d, size: manifest.length,
    platform: { architecture: arch, os: 'linux' } })) }));
const blobs = new Map([[digest(manifest), manifest], [digest(config), config], ...layers.map((l) => [digest(l.bytes), l.bytes])]);

// A registry in a function: url -> { status, type, auth, body } (or { cors: false }: the browser
// can't read the answer). `staticFiles`: one made of files under /site/registry (a GitHub Pages
// project site): no tokens, every file application/octet-stream, no CORS outside /site/.
const BASE = 'http://reg.test/v2/test/app/';
const STATIC_BASE = 'http://reg.test/site/registry/v2/test/app/';
function registry({ arm64 = true, corrupt = false, privateRepo = false, staticFiles = false } = {}) {
  const index = indexOf(arm64 ? [['amd64', 'sha256:' + '1'.repeat(64)], ['arm64', digest(manifest)]] : [['amd64', 'sha256:' + '1'.repeat(64)]]);
  const counts = { requests: 0 };
  const get = (url, authorization) => {
    counts.requests++;
    if (url.startsWith('http://reg.test/token?')) {
      if (privateRepo) return { status: 401, body: Buffer.alloc(0) };
      return { status: 200, body: Buffer.from('{"token":"tok"}') };
    }
    if (!staticFiles && authorization !== 'Bearer tok') return { status: 401, auth: 'Bearer realm="http://reg.test/token",service="reg.test"', body: Buffer.alloc(0) };
    if (staticFiles && !url.startsWith('http://reg.test/site/')) return { cors: false };
    const base = staticFiles ? STATIC_BASE : BASE;
    if (!url.startsWith(base)) return { status: 404, body: Buffer.alloc(0) };
    const rest = url.slice(base.length);
    if (staticFiles) {
      const body = rest === 'manifests/latest' ? index : blobs.get(rest.replace(/^(manifests|blobs)\//, ''));
      return body ? { status: 200, type: 'application/octet-stream', body } : { status: 404, body: Buffer.alloc(0) };
    }
    if (rest === 'manifests/latest') return { status: 200, type: 'application/vnd.oci.image.index.v1+json', body: index };
    const d = rest.replace(/^(manifests|blobs)\//, '');
    let body = blobs.get(d);
    if (!body) return { status: 404, body: Buffer.alloc(0) };
    if (corrupt && rest.startsWith('blobs/') && body.length > 4096) {
      body = Buffer.from(body);
      body[100] ^= 1;
    }
    return { status: 200, type: rest.startsWith('manifests/') ? 'application/vnd.oci.image.manifest.v1+json' : '', body };
  };
  return { get, counts };
}

// A registry with an image of one uncompressed layer.
function layered(layer) {
  const c = Buffer.from(JSON.stringify({ architecture: 'arm64', os: 'linux', rootfs: { type: 'layers', diff_ids: [digest(layer)] } }));
  const m = Buffer.from(JSON.stringify({ schemaVersion: 2, mediaType: 'application/vnd.oci.image.manifest.v1+json',
    config: { mediaType: 'application/vnd.oci.image.config.v1+json', digest: digest(c), size: c.length },
    layers: [{ mediaType: 'application/vnd.oci.image.layer.v1.tar', digest: digest(layer), size: layer.length }] }));
  const get = (url) => {
    if (url === `${BASE}manifests/latest`) return { status: 200, type: 'application/vnd.oci.image.manifest.v1+json', body: m };
    return { status: 200, body: url.endsWith(digest(c)) ? c : layer };
  };
  return { get, counts: { requests: 0 } };
}

const module = await WebAssembly.compile(readFileSync(join(prefix, 'web/ocipull.wasm')));

// A pull as oci-worker.js makes it; returns { disk, run, cpio, chunks, pack, files } or { error }.
function pull(reg, { max = 0, options = {}, ref = 'http://reg.test/test/app:latest' } = {}) {
  // The build's files by id: growing buffers ({ bytes, size }).
  const files = [];
  const fileOf = (id) => (files[id] ??= { bytes: Buffer.alloc(0), size: 0 });
  let w = null;
  const env = {
    file_read(id, ptr, len, at) {
      const f = fileOf(id);
      const n = Math.max(0, Math.min(len, f.size - at, 5000));
      new Uint8Array(w.memory.buffer, ptr, n).set(f.bytes.subarray(at, at + n));
      return n;
    },
    file_write(id, ptr, len, at) {
      const f = fileOf(id);
      if (at + len > f.bytes.length) {
        const grown = Buffer.alloc(Math.max(at + len, 2 * f.bytes.length));
        f.bytes.copy(grown);
        f.bytes = grown;
      }
      f.bytes.set(new Uint8Array(w.memory.buffer, ptr, len), at);
      f.size = Math.max(f.size, at + len);
      return len;
    },
  };
  w = new WebAssembly.Instance(module, { env }).exports;
  const put = (...parts) => {
    const bytes = parts.map((p) => (typeof p === 'string' ? enc.encode(p) : p));
    const ptr = w.scratch(bytes.reduce((n, b) => n + b.length, 0));
    let at = ptr;
    for (const b of bytes) {
      new Uint8Array(w.memory.buffer, at, b.length).set(b);
      at += b.length;
    }
    return bytes.map((b) => b.length);
  };
  const result = () => new Uint8Array(w.memory.buffer, w.result_ptr(), w.result_len()).slice();
  const text = () => dec.decode(result());
  const ok = (s) => {
    if (s < 0) throw new Error(text());
    return s;
  };
  let authorization = null;
  const fetchUrl = (url, what, first = false) => {
    for (let tries = 0; ; tries++) {
      const r = reg.get(url, authorization);
      if ((r.cors === false || r.status === 404) && first && !authorization && w.next_base() > 0) {
        url = text();
        tries = -1;
        continue;
      }
      if (r.cors === false) throw new Error(`${url}: no CORS`);
      if (r.status === 401 && tries === 0) {
        put(r.auth);
        ok(w.challenge(enc.encode(r.auth).length));
        const t = reg.get(text().replace(/^token /, ''), null);
        const [len] = put(t.body);
        ok(w.token(t.status, len));
        authorization = text();
        continue;
      }
      if (r.status !== 200) {
        const [len] = put(what);
        ok(w.http_error(r.status, len));
      }
      return r;
    }
  };
  try {
    const [len, pinLen] = put(ref, '');
    ok(w.start(len, pinLen, max, 0));
    const file = (name, bytes = null) => {
      const id = ok(w.file(put(name)[0]));
      if (bytes) Object.assign(fileOf(id), { bytes: Buffer.from(bytes), size: bytes.length });
      return id;
    };
    let [url] = text().split('\n');
    let configUrl = null;
    for (let depth = 0; !configUrl; depth++) {
      const r = fetchUrl(url, depth === 0 ? 'the tag' : 'the manifest', depth === 0);
      const [n, t] = put(r.body, r.type ?? '');
      ok(w.document(n, t));
      const [kind, next] = text().split(' ');
      if (kind === 'config') configUrl = next;
      else url = next;
    }
    const c = fetchUrl(configUrl, 'the config');
    ok(w.config(put(c.body)[0]));
    const m = JSON.parse(text());
    const bodies = [];
    for (const l of m.layers) {
      const r = fetchUrl(l.url, 'a layer');
      w.hash_begin();
      for (let at = 0; at < r.body.length; at += 65536) w.hash_update(put(r.body.subarray(at, at + 65536))[0]);
      ok(w.hash_check(put(l.digest)[0], l.size));
      bodies.push(r.body);
    }
    const where = [];
    for (const [i, b] of bodies.entries()) {
      const blob = file(`blobs/${m.layers[i].digest.slice(7)}`, b);
      const tar = file(`tars/${m.diff_ids[i].slice(7)}`);
      ok(w.layer(i, blob, tar));
      where.push(`${text()} ${fileOf(tar).size}`);
    }
    const n = ok(w.finish());
    const chunks = [];
    const pack = [];
    for (let i = 0; i < n; i++) {
      const r = w.chunk(i);
      ok(r === -2 ? 0 : r);
      chunks.push(r === -2 ? null : sha(new Uint8Array(w.memory.buffer, w.chunk_ptr(), 128 << 10)).slice(0, 32));
      if (r >= 0 && r % 2 === 1) pack.push(Buffer.from(new Uint8Array(w.memory.buffer, w.packed_ptr(), w.packed_len())));
    }
    ok(w.disk_json());
    const disk = JSON.parse(text());
    ok(w.run_json());
    const run = text();
    const [rl, ol] = put(run, JSON.stringify(options));
    ok(w.container(rl, ol));
    return { disk, run: JSON.parse(run), cpio: Buffer.from(result()), chunks, pack: Buffer.concat(pack), where, requests: reg.counts.requests };
  } catch (e) {
    return { error: e.message };
  }
}

try {
  const got = pull(registry());
  check('a pull through the token flow builds a disk', !got.error, got.error ?? `${got.disk?.chunks.length} chunks, ${got.requests} requests`);
  if (!got.error) {
    // The same image through the host tool.
    const layout = join(work, 'layout');
    mkdirSync(join(layout, 'blobs/sha256'), { recursive: true });
    writeFileSync(join(layout, 'oci-layout'), '{"imageLayoutVersion":"1.0.0"}');
    writeFileSync(join(layout, 'index.json'), JSON.stringify({ schemaVersion: 2, manifests: [{ mediaType: 'application/vnd.oci.image.manifest.v1+json',
      digest: digest(manifest), size: manifest.length }] }));
    for (const [d, b] of blobs) writeFileSync(join(layout, 'blobs/sha256', d.slice(7)), b);
    writeFileSync(join(work, 'kernel'), 'kernel');
    execFileSync(join(prefix, 'bin/wasm-vm'), ['image', '--oci-layout', layout, '--kernel', join(work, 'kernel'), '--out', join(work, 'out'),
      '--cache', join(work, 'cache')], { stdio: 'ignore' });
    const cli = JSON.parse(readFileSync(join(work, 'out/vm.json'), 'utf8')).disk;
    check('the disk is the one wasm-vm image --oci-layout makes', JSON.stringify(cli.chunks) === JSON.stringify(got.disk.chunks) && cli.size === got.disk.size,
      `${got.disk.chunks.filter((c) => c).length} chunks with data, ${cli.size} bytes`);
    check('the chunks hash as disk.json says', JSON.stringify(got.chunks) === JSON.stringify(got.disk.chunks));
    // The layers: gzip and zstd into their tar files (the size of their tars), the plain tar from its blob.
    check('the layers\' data: the compressed ones in their tar files, the plain one in its blob', got.where[0] === `tar ${l1.length}` &&
      got.where[1] === 'blob 0' && got.where[2] === `tar ${l3.length}`, got.where.join(', '));
    // The pack: each slot at its offset, deflate-raw, decompressing to the chunk.
    const { offsets, slots } = got.disk;
    const packOk = got.disk.compression === 'deflate-raw' && offsets[0] === 0 && offsets.at(-1) === got.pack.length &&
      got.disk.chunks.every((c, i) => c === null || sha(inflateRawSync(got.pack.subarray(offsets[slots[i]], offsets[slots[i] + 1]))).slice(0, 32) === c);
    check('the pack: compressed chunks at their slots\' offsets', packOk, `${offsets.length - 1} slots, ${got.pack.length} bytes for ` +
      `${(offsets.length - 1) * (128 << 10)} bytes of chunks`);
    check('every chunk with data has a slot, the same bytes the same slot', slots.every((s, i) => (s === null) === (got.disk.chunks[i] === null)) &&
      got.disk.chunks.every((c, i) => c === null || got.disk.chunks.findIndex((x) => x === c) === i || slots[got.disk.chunks.indexOf(c)] === slots[i]));
    check('what it runs', got.run.uid === 65534 && got.run.cwd === '/w' && got.run.env.includes('A=1') && got.run.entrypoint[0] === '/bin/tool',
      JSON.stringify(got.run));
    const cpio = got.cpio.toString('latin1');
    check('the /container/ cpio', cpio.startsWith('070701') && cpio.includes('container/entrypoint') && cpio.includes('/bin/tool\0') &&
      cpio.includes('65534 65534\n') && cpio.includes('TRAILER!!!'));
    const over = pull(registry(), { options: { cmd: '["echo","hi"]' } });
    check('&cmd= replaces the Cmd', over.cpio?.toString('latin1').includes('echo\0hi\0') && !over.cpio.toString('latin1').includes('x\0container'));
    // The same image from static files under a path (GitHub Pages): a failed request (the
    // root) and a 404 find the prefix, then the index, the manifest, the config and three layers.
    const pages = pull(registry({ staticFiles: true }), { ref: 'http://reg.test/site/registry/test/app:latest' });
    check('a static registry under /site/registry: the same disk', !pages.error && JSON.stringify(pages.disk) === JSON.stringify(got.disk) &&
      pages.requests === 8, pages.error ?? `${pages.requests} requests`);
    const none = pull(registry({ staticFiles: true }), { ref: 'http://reg.test/site/registry/test/nothing:latest' });
    check('fails: not in the static registry', /site\/registry\/test\/nothing:latest: not found \(HTTP 404 for the tag\)/.test(none.error ?? ''), none.error);
  }
  // A layer whose tar says that an entry has 2^64 - 1 bytes (base-256): refused, not a trap.
  const huge = tar([{ name: 'huge' }]);
  huge.fill(0, 125, 128);
  huge.fill(0xff, 128, 136);
  huge[124] = 0x80;
  huge.write('        ', 148);
  huge.write(`${huge.subarray(0, 512).reduce((a, b) => a + b, 0).toString(8).padStart(6, '0')}\0 `, 148);
  const failing = [
    ['an entry of 2^64 - 1 bytes', layered(huge), {}, /isn't a good tar archive: BadTarNumber/],
    ['a corrupt blob', registry({ corrupt: true }), {}, /digest mismatch: the blob sha256:[0-9a-f]{64} the registry sent/],
    ['no arm64 image', registry({ arm64: false }), {}, /has no linux\/arm64 image \(the machine is arm64\); it has: linux\/amd64$/],
    ['no anonymous token', registry({ privateRepo: true }), {}, /authentication required/],
    ['too large (unpacked)', registry(), { max: 1 }, /its layers unpack to more than 1 MiB/],
  ];
  // (Too large compressed is in the unit tests: these layers are under 1 MiB compressed.)
  for (const [name, reg, opts, re] of failing) {
    const r = pull(reg, opts);
    check(`fails: ${name}`, re.test(r.error ?? ''), r.error);
  }
  let trapped = null;
  try {
    new WebAssembly.Instance(module, { env: { file_read: () => 0, file_write: () => 0 } }).exports.start(0x7fffffff, 0, 0, 0);
  } catch (e) {
    trapped = e;
  }
  check('ocipull.wasm has its safety checks: a length past the buffer traps', trapped instanceof WebAssembly.RuntimeError, trapped?.message ?? 'no trap');

  // What the page says of a trap: oci.js with the real worker in this process, whose ocipull.wasm
  // gets a length past its buffer.
  const page = { postMessage: (message) => queueMicrotask(() => globalThis.onmessage({ data: message })), terminate() {} };
  const { fetch: httpFetch } = globalThis;
  const { instantiate } = WebAssembly;
  const { error } = console;
  const errors = [];
  Object.assign(globalThis, {
    fetch: async (url) => new Response(readFileSync(new URL(url))),
    postMessage: (message) => page.onmessage({ data: message }),
    onmessage: null,
    Worker: function Worker() { return page; },
  });
  WebAssembly.instantiate = async (...args) => {
    const { instance } = await instantiate(...args);
    return { instance: { exports: { ...instance.exports, start: (n, ...rest) => instance.exports.start(0x7fffffff, ...rest) } } };
  };
  console.error = (e) => errors.push(e);
  await import(pathToFileURL(resolve(prefix, 'web/oci-worker.js')));
  const { pullOci } = await import(pathToFileURL(resolve(prefix, 'web/oci.js')));
  const said = await pullOci({ ref: 'example.org/a/image:v1', options: {} }).then(() => 'no error', (e) => e.message);
  Object.assign(globalThis, { fetch: httpFetch });
  WebAssembly.instantiate = instantiate;
  console.error = error;
  check('a trap in the pull: the message names the image and says it is a bug',
    /^example\.org\/a\/image:v1: a bug in wasm-vm's image code \(ocipull\.wasm: .+please report it/.test(said) && errors[0] instanceof WebAssembly.RuntimeError, said);
} finally {
  rmSync(work, { recursive: true, force: true });
}
console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
