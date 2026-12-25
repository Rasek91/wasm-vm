// The page's reader of disk image files (web/diskfile-worker.js with diskfile.wasm) in node, on the
// installed build: the images of src/diskfile/testdata (qemu-img's, one disk in each format) give that
// disk, chunk by chunk and copied; what can't be opened says why; and an image that makes the module trap
// or a file that changed fails the reads it's needed for, and no others.
//   node test/node/diskfile.mjs <zig install prefix, e.g. zig-out>
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync, readdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const prefix = process.argv[2] ?? 'zig-out';
const web = pathToFileURL(resolve(prefix, 'web') + '/');
const CHUNK = 128 << 10;

// --- The browser's side: fetch() of the module, a File read at once or later, OPFS, the worker's messages. ---
globalThis.fetch = async (url) => new Response(readFileSync(new URL(url)));
class FakeFile {
  constructor(bytes, name) {
    Object.assign(this, { bytes, name, size: bytes.length, gone: false });
  }

  slice(from, to) {
    const part = () => {
      if (this.gone) throw new DOMException('gone', 'NotReadableError');
      return new Uint8Array(this.bytes.subarray(from, to)).buffer;
    };
    return { arrayBuffer: async () => part(), part };
  }
}
globalThis.FileReaderSync = class {
  readAsArrayBuffer(blob) {
    return blob.part();
  }
};
const opfs = new Map(); // path -> bytes
const directory = (path) => ({
  getDirectoryHandle: async (name) => directory(`${path}${name}/`),
  getFileHandle: async (name) => ({ createSyncAccessHandle: async () => {
    opfs.set(path + name, Buffer.alloc(0));
    return {
      write(bytes, { at }) {
        const file = opfs.get(path + name);
        assert.equal(at, file.length);
        opfs.set(path + name, Buffer.concat([file, bytes]));
        return bytes.length;
      },
      flush() {},
      close() {},
    };
  } }),
});
Object.defineProperty(globalThis, 'navigator', { value: { storage: { getDirectory: async () => directory('') } }, configurable: true });

let answer = null;
globalThis.postMessage = (m) => {
  if (m.progress === undefined) answer(m);
};
globalThis.onmessage = null;
await import(new URL('diskfile-worker.js', web));
const ask = async (message) => {
  const { result, error } = await new Promise((done) => {
    answer = done;
    globalThis.onmessage({ data: { id: 1, ...message } });
  });
  if (error) throw new Error(error.message);
  return result;
};
const open = (file) => ask({ type: 'open', file, name: file.name });
const read = async (i) => new Uint8Array(await ask({ type: 'read', i }));

// --- The disk of the images (testdata/formats.sh). ---
const size = (5 << 20) + 512;
const disk = Buffer.alloc(size);
for (const [at, length] of [[0, 100 << 10], [(2 << 20) - (100 << 10), 300 << 10], [size - 1536, 1536]]) {
  for (let k = at; k < at + length; k += 8) disk.write(`${String(k >> 9).padStart(7, '0')}\n`, k);
}
const zeros = (bytes) => bytes.every((b) => b === 0);
const testdata = new URL('../../src/diskfile/testdata/', import.meta.url).pathname;
const image = (name) => new FakeFile(execFileSync('zstd', ['-dcq', join(testdata, `${name}.zst`)], { maxBuffer: 64 << 20 }), name);

const names = readdirSync(testdata).filter((n) => n.endsWith('.zst')).map((n) => n.slice(0, -4));
assert.equal(names.length, 12);
for (const name of names) {
  const opened = await open(image(name));
  assert.equal(opened.format, name.split('.')[1]);
  assert.ok(opened.size >= size && opened.size % CHUNK === 0);
  const n = opened.size / CHUNK;
  // From the end: no read depends on the one before.
  for (let i = n - 1; i >= 0; i--) {
    const want = disk.subarray(i * CHUNK, (i + 1) * CHUNK);
    const got = await read(i);
    assert.equal(got.length, CHUNK);
    assert.ok(want.equals(got.subarray(0, want.length)) && zeros(got.subarray(want.length)), `${name}: chunk ${i}`);
  }
  await assert.rejects(read(n), new RegExp(`${name} has no chunk ${n}`));
  // The copy: the chunks that aren't zeros, where the index says.
  const { bytes } = await ask({ type: 'copy', dir: 'copy' });
  const [data, index] = ['data', 'index'].map((f) => opfs.get(`copy/${f}`));
  assert.equal(index.length, 4 * n);
  assert.ok(bytes === data.length && bytes === 6 * CHUNK);
  for (let i = 0; i < n; i++) {
    const at = index.readUInt32LE(4 * i);
    const want = disk.subarray(i * CHUNK, (i + 1) * CHUNK);
    if (at === 0) assert.ok(zeros(want));
    else assert.ok(want.equals(data.subarray((at - 1) * CHUNK, (at - 1) * CHUNK + want.length)), `${name}: the copy's chunk ${i}`);
  }
  console.log(`ok   ${name}: its disk, read and copied`);
}

// A bigger disk, for a copy in three pieces: the last one is all zeros, and none of the piece before it.
{
  const f = image('v3.qcow2');
  f.bytes = Uint8Array.from(f.bytes);
  new DataView(f.bytes.buffer).setBigUint64(24, 12n << 20n);
  const { size: bigger } = await open(f);
  assert.equal(bigger, 12 << 20);
  assert.equal((await ask({ type: 'copy', dir: 'bigger' })).bytes, 6 * CHUNK);
  const index = opfs.get('bigger/index');
  assert.deepEqual([...new Uint32Array(index.buffer, index.byteOffset, 96)].flatMap((at, i) => (at ? [i] : [])), [0, 15, 16, 17, 39, 40]);
  console.log('ok   the copy of a disk that ends in zeros');
}

// What isn't opened says why, after the file's name.
{
  const changed = (name, at, bytes, as = name) => {
    const f = image(name);
    f.bytes = Uint8Array.from(f.bytes);
    f.bytes.set(bytes, at);
    f.name = as;
    return f;
  };
  const text = (s) => new FakeFile(new TextEncoder().encode(s), 'd.vmdk');
  for (const [file, why] of [
    [changed('v3.qcow2', 32, [0, 0, 0, 1], 'mine.img'), /^mine\.img is an encrypted qcow2 image\. Decrypt it first/],
    [changed('v3.qcow2', 24, [0, 0, 0, 0, 0, 0, 0, 0]), /^the disk in v3\.qcow2 is empty$/],
    [changed('dynamic.vdi', 76, [4]), /^dynamic\.vdi is a differencing VDI image/],
    [changed('dynamic.vdi', 384, [1, 0, 0, 0]), /^dynamic\.vdi is a damaged disk image$/],
    // 1 TiB of a table that has room for it.
    [changed('sparse.vmdk', 12, [0, 0, 0, 0x80]), /^the disk in sparse\.vmdk has 1024 GiB, and this page takes at most 256$/],
    [text('# Disk DescriptorFile\ncreateType="monolithicFlat"\nRW 8 FLAT "d-flat.vmdk" 0\n'), /^d\.vmdk is only the description of a VMDK image\. Its disk is in the file "d-flat\.vmdk"/],
  ]) await assert.rejects(open(file), (e) => why.test(e.message) || assert.fail(e.message));
  console.log('ok   what isn\'t opened says why');
}

// A cluster that points outside the file fails its chunk alone.
{
  const f = image('v3.qcow2');
  f.bytes = Uint8Array.from(f.bytes);
  const view = new DataView(f.bytes.buffer);
  const mask = 0x00ff_ffff_ffff_fe00n;
  const l2 = Number(view.getBigUint64(Number(view.getBigUint64(40))) & mask);
  view.setBigUint64(l2, 1n << 50n);
  await open(f);
  await assert.rejects(read(0), /v3\.qcow2 is damaged or cut off: a part of its disk can't be read/);
  assert.ok(disk.subarray(15 * CHUNK, 16 * CHUNK).equals(await read(15)));
  console.log('ok   a cluster outside the file');
}

// A trap: that read fails, the next one has a new module.
{
  const { Instance } = WebAssembly;
  let trap = 0;
  let instances = 0;
  WebAssembly.Instance = function (...args) {
    instances++;
    const { exports } = new Instance(...args);
    return { exports: { ...exports, read: (...a) => {
      if (trap-- === 1) throw new WebAssembly.RuntimeError('unreachable');
      return exports.read(...a);
    } } };
  };
  await open(image('deflate.qcow2'));
  trap = 1;
  await assert.rejects(read(0), /deflate\.qcow2 is a damaged disk image/);
  assert.ok(disk.subarray(0, CHUNK).equals(await read(0)));
  assert.equal(instances, 2);
  WebAssembly.Instance = Instance;
  console.log('ok   a trap');
}

// The file changed since: the browser gives no more of it.
{
  const f = image('dynamic.vhdx');
  await open(f);
  f.gone = true;
  await assert.rejects(read(0), /dynamic\.vhdx can't be read any more: it was changed, moved or deleted/);
  console.log('ok   a file that is gone');
}
