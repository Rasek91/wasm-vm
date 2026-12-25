// Reads a disk file for diskfile.js (DiskFile starts this worker), in a worker of its own: the file can be
// anything, so nothing else of the page looks into it.
//
// Messages, each answered with { id, result } or { id, error: { message, code } }:
//   { id, type: 'open', file, name }   first: { format, size, cd } of the disk in it
//   { id, type: 'read', i }            chunk i of the disk, an ArrayBuffer of FILE_CHUNK bytes
//   { id, type: 'copy', dir }          the whole disk into the OPFS directory `dir` (diskfile.js says how
//                                      it looks there), with { id, progress } (0 to 1) meanwhile
//
// A format is an object with the disk's `size` (bytes) and `read(at, len)`: a promise of those bytes (fewer at the
// disk's end), or of null if they are all zeros. A raw image is the disk itself. The others (qcow2, VMDK, VDI, VHD,
// VHDX) are read by diskfile.wasm (src/diskfile/), which this worker loads for them alone.
import { FILE_CHUNK } from './diskfile.js';
import { errorCode, opfsDirectory } from './opfs.js';
import { BOOT_PATIENCE_MS, fetchRetry } from './retry.js';

const MOST = 256 * 2 ** 30; // the biggest disk
const PIECE = 32 * FILE_CHUNK; // copied at a time
const PROGRESS_MS = 200;

const raw = (file) => ({ format: 'raw', size: file.size, read: (at, len) => file.slice(at, at + len).arrayBuffer() });

const text = (s) => [...s].map((c) => c.charCodeAt(0));
// The formats' first bytes, where a file has them: [offset, bytes]. A fixed VHD image has only a footer.
const VHD = text('conectix');
const VHD_FOOTER = 512;
const IMAGES = [
  [0, [...text('QFI'), 0xfb]],
  [0, text('KDMV')],
  [0, text('# Disk DescriptorFile')],
  [64, [0x7f, 0x10, 0xda, 0xbe]],
  [0, text('vhdxfile')],
  [0, VHD],
];
const PACKED = [
  [0, [0x1f, 0x8b], 'gzip'],
  [0, [0xfd, ...text('7zXZ'), 0], 'xz'],
  [0, [0x28, 0xb5, 0x2f, 0xfd], 'zstd'],
  [0, text('BZh'), 'bzip2'],
  [0, [...text('PK'), 3, 4], 'zip'],
  [0, [...text('7z'), 0xbc, 0xaf, 0x27, 0x1c], '7z'],
];

const FORMATS = ['qcow2', 'vmdk', 'vdi', 'vhd', 'vhdx']; // by diskfile.wasm's number

// An image that diskfile.wasm reads. It gets the file's bytes when it asks for them (FileReaderSync), and has no
// other import. If an image makes it trap, that read fails, and the next one has a new instance: the old one's memory
// is in no known state.
class Image {
  constructor(module, file, name) {
    this.module = module;
    this.file = file;
    this.name = name;
    this.reader = new FileReaderSync();
    this.start();
    this.format = FORMATS[this.wasm.format()];
    this.size = this.wasm.size();
  }

  start() {
    const env = {
      file_read: (ptr, len, at) => {
        try {
          const bytes = this.reader.readAsArrayBuffer(this.file.slice(at, at + len));
          if (bytes.byteLength !== len) throw new DOMException('the file ended early', 'NotReadableError');
          new Uint8Array(this.wasm.memory.buffer, ptr >>> 0, len).set(new Uint8Array(bytes));
          return 1;
        } catch (e) {
          this.error = e;
          return 0;
        }
      },
    };
    this.wasm = new WebAssembly.Instance(this.module, { env }).exports;
    this.call(() => this.wasm.open(this.file.size));
  }

  // What `f`, a call into the module, returns, or throws why it failed.
  call(f) {
    this.error = null;
    let status;
    try {
      status = f();
    } catch (e) {
      if (!(e instanceof WebAssembly.RuntimeError)) throw e;
      this.wasm = null;
      throw new Error(`${this.name} is a damaged disk image`);
    }
    if (status >= 0) return status;
    if (this.error) throw this.error;
    const { memory, message_ptr, message_len } = this.wasm;
    throw new Error(`${this.name} ${new TextDecoder().decode(new Uint8Array(memory.buffer, message_ptr(), message_len()))}`);
  }

  async read(at, len) {
    if (!this.wasm) this.start();
    if (this.call(() => this.wasm.read(at, len)) === 0) return null;
    return new Uint8Array(this.wasm.memory.buffer, this.wasm.buffer(), Math.min(len, this.size - at)).slice().buffer;
  }
}

// Whether `file` is a CD or DVD image: its volume descriptors, from sector 16 on, are ISO 9660's or start as
// UDF's do.
async function isCd(file) {
  const id = new TextDecoder('latin1').decode(await file.slice(16 * 2048 + 1, 16 * 2048 + 6).arrayBuffer());
  return id === 'CD001' || id === 'BEA01';
}

async function open(file, name) {
  if (file.size === 0) throw new Error(`${name} is empty`);
  const bytesAt = async (at) => new Uint8Array(await file.slice(at, at + 512).arrayBuffer());
  const has = (bytes, [at, want]) => want.every((b, k) => bytes[at + k] === b);
  const head = await bytesAt(0);
  const packed = PACKED.find((p) => has(head, p));
  if (packed) throw new Error(`${name} is compressed (${packed[2]}): unpack it first`);
  let disk;
  if (IMAGES.some((i) => has(head, i)) || (file.size >= VHD_FOOTER && has(await bytesAt(file.size - VHD_FOOTER), [0, VHD]))) {
    const wasm = await fetchRetry(new URL('./diskfile.wasm', import.meta.url), { what: 'diskfile.wasm', patience: BOOT_PATIENCE_MS });
    disk = new Image(await WebAssembly.compile(wasm), file, name);
    if (disk.size === 0) throw new Error(`the disk in ${name} is empty`);
  } else {
    disk = raw(file);
  }
  if (disk.size > MOST) throw new Error(`the disk in ${name} has ${Math.round(disk.size / 2 ** 30)} GiB, and this page takes at most ${MOST / 2 ** 30}`);
  return disk;
}

// The errors of a file that changed (or went) since it was opened: what the browser says is hard to read.
const readable = (name, e) => (['NotReadableError', 'NotFoundError'].includes(e.name) ?
  new Error(`${name} can't be read any more: it was changed, moved or deleted since it was opened`) : e);

let name = '';
let disk = null;

async function chunk(i) {
  const at = i * FILE_CHUNK;
  if (!(Number.isInteger(i) && i >= 0 && at < disk.size)) throw new Error(`${name} has no chunk ${i}`);
  const bytes = await disk.read(at, FILE_CHUNK);
  if (!bytes) return new ArrayBuffer(FILE_CHUNK);
  if (bytes.byteLength < Math.min(FILE_CHUNK, disk.size - at)) throw new Error(`${name} ended early`);
  if (bytes.byteLength === FILE_CHUNK) return bytes;
  // (The disk's end isn't a chunk's: zeros after it.)
  const whole = new Uint8Array(FILE_CHUNK);
  whole.set(new Uint8Array(bytes));
  return whole.buffer;
}

function zeros(bytes) {
  const words = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.length / 4);
  for (let k = 0; k < words.length; k++) if (words[k] !== 0) return false;
  return true;
}

async function copy(dir, say) {
  const n = Math.ceil(disk.size / FILE_CHUNK);
  const index = new Uint32Array(n);
  const to = await opfsDirectory(dir);
  const open = async (file) => (await to.getFileHandle(file, { create: true })).createSyncAccessHandle();
  const write = (h, bytes, at) => {
    if (h.write(bytes, { at }) !== bytes.length) throw Object.assign(new Error('the browser\'s storage is full'), { code: 'ENOSPC' });
  };
  const data = await open('data');
  let used = 0;
  try {
    let said = 0;
    const piece = new Uint8Array(PIECE);
    for (let i = 0; i < n; i += PIECE / FILE_CHUNK) {
      const at = i * FILE_CHUNK;
      const want = Math.min(PIECE, disk.size - at);
      const got = await disk.read(at, want);
      if (got && got.byteLength !== want) throw new Error(`${name} ended early`);
      if (got) piece.set(new Uint8Array(got));
      piece.fill(0, want);
      // (Chunks that follow each other are written at once.)
      let from = 0;
      let end = 0;
      const flush = () => {
        if (end > from) write(data, piece.subarray(from, end), used * FILE_CHUNK - (end - from));
      };
      for (let k = 0; got && k < Math.ceil(want / FILE_CHUNK); k++) {
        const c = k * FILE_CHUNK;
        if (zeros(piece.subarray(c, c + FILE_CHUNK))) continue;
        if (end !== c) {
          flush();
          from = c;
        }
        end = c + FILE_CHUNK;
        index[i + k] = ++used;
      }
      flush();
      if (performance.now() - said < PROGRESS_MS) continue;
      said = performance.now();
      say((at + want) / disk.size);
    }
    data.flush();
  } finally {
    data.close();
  }
  // The index last: a copy without one isn't whole.
  const h = await open('index');
  try {
    write(h, new Uint8Array(index.buffer), 0);
    h.flush();
  } finally {
    h.close();
  }
  return { bytes: used * FILE_CHUNK };
}

onmessage = async ({ data: m }) => {
  try {
    if (m.type === 'open') {
      name = m.name;
      disk = await open(m.file, m.name);
      postMessage({ id: m.id, result: { format: disk.format, size: Math.ceil(disk.size / FILE_CHUNK) * FILE_CHUNK, cd: disk.format === 'raw' && (await isCd(m.file)) } });
    } else if (m.type === 'read') {
      const bytes = await chunk(m.i);
      postMessage({ id: m.id, result: bytes }, [bytes]);
    } else {
      postMessage({ id: m.id, result: await copy(m.dir, (progress) => postMessage({ id: m.id, progress })) });
    }
  } catch (err) {
    const e = readable(name, err);
    const code = errorCode(e);
    postMessage({ id: m.id, error: { message: code === 'ENOSPC' ? 'the browser\'s storage is full' : e.message, code: e.code ?? code } });
  }
};
