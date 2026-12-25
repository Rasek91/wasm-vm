// Snapshot data compressed in blocks, and the export file that carries a snapshot to another
// browser. No OPFS and no workers here (snapshot.js has those), so node can test it all.
//
// A compressed snapshot's machine file (format 2, snapshot.js): the engine's header and sections up
// to the data offset as before, then the data (the RAM pages that aren't zeros and the display
// pool's units in use, the extents in order, as one stream) cut into blocks of `blockBytes`, each
// compressed on its own with deflate-raw and written where it fits (in the order they're done),
// then the block table at `tableOffset`: per block its offset in the file (u64), its compressed
// length (u32) and its length (u32), little-endian. Independent blocks are compressed and
// decompressed in parallel (snapshot.js Pool), straight between the file and the memory.
//
// The export file: MAGIC (16 bytes), the version (u32), the manifest's length (u32), the manifest's
// SHA-256 (32 bytes), the manifest (JSON) { kind: 'wasm-vm snapshot', version, meta (the snapshot's
// meta.json), parts }, then the parts: 'machine' (the machine file, compressed: format 2) and per
// disk k 'chunks<k>' (the disk's chunks the snapshot's overlay index points to, compressed one by
// one). It's written and read as a stream (ExportWriter, readExport), so neither side holds it whole.
// - Version 2 (written now): parts: [{ name }], then records: the part's index in `parts` (u32), the
//   record's length (u32, at most RECORD_BYTES) and the SHA-256 of its bytes (32 bytes), then the
//   bytes; a part's bytes are its records' in order, the parts in the manifest's order. The last
//   record is the end: part END, the count of records before it, and the SHA-256 of their 40-byte
//   heads one after the other (so a record missing, repeated or moved shows). A chunks part is the
//   chunk size (u32), then per chunk its index in the disk (u32), its compressed length (u32) and
//   its bytes (chunks layout 2).
// - Version 1 (read only): parts: [{ name, bytes, sha256 (hex) }], the parts back to back. A chunks
//   part is the chunk count (u32), the chunk size (u32), per chunk its index and compressed length
//   (u32 each), then the chunks (chunks layout 1).
// - Version 3 is a whole VM (export.js, which says what its `meta` and parts are): kind 'wasm-vm vm', the rest
//   as in version 2. The pages from before it say that they don't read that version.
// A format 1 machine file (uncompressed, from before #67) is compressed while it's exported.

export const FORMAT = 'deflate-raw';
export const BLOCK_BYTES = 1 << 20;
export const TABLE_ENTRY = 16;
// A compressed block's most bytes (deflate's stored blocks add 5 bytes per 64 KiB at worst).
export const OUT_BYTES = BLOCK_BYTES + (BLOCK_BYTES >> 6) + 4096;
// A pool worker's state (its control word: pack-worker.js).
export const IDLE = 0;
export const BUSY = 1;
export const DONE = 2;
export const FAILED = 3;

export const MAGIC = 'wasm-vm-snapshot';
export const EXPORT_VERSION = 2;
export const SNAPSHOT = 'wasm-vm snapshot';
export const VM = 'wasm-vm vm';
const VM_VERSION = 3;
const READS = { [SNAPSHOT]: [1, EXPORT_VERSION], [VM]: [VM_VERSION] }; // the export versions read
export const RECORD_BYTES = 4 << 20;
export const RECORD_HEAD = 40;
export const END = 0xffffffff;
const PREFIX = 56; // MAGIC, version, manifest length, manifest hash
const MAX_MANIFEST = 1 << 20;
// The sizes a block may have (BLOCK_BYTES, or what another build of the page cuts the data into).
const MIN_BLOCK = 4 << 10;
const MAX_BLOCK = 256 << 20;

// Checks the `pack` of a snapshot's meta.json (from an import, so anyone's): throws if its numbers
// make no sense, before a loop or an allocation runs on them.
export function checkPack({ format, blockBytes, blocks, tableOffset }) {
  if (format !== FORMAT) throw new Error(`the snapshot is compressed with ${format}, which this page doesn't read`);
  const whole = (v, min, max) => Number.isInteger(v) && v >= min && v <= max;
  if (!whole(blockBytes, MIN_BLOCK, MAX_BLOCK)) throw new Error(`the snapshot is damaged (blocks of ${blockBytes} bytes)`);
  if (!whole(blocks, 0, END) || (tableOffset != null && !whole(tableOffset, 0, Number.MAX_SAFE_INTEGER))) {
    throw new Error('the snapshot is damaged (its block table)');
  }
}

// The blocks of a data stream made of `extents` ([address, length] in memory, in order): per block
// the pieces of memory it covers, [[address, length], ...].
export function blocksOf(extents, blockBytes = BLOCK_BYTES) {
  const blocks = [];
  let block = [];
  let room = blockBytes;
  for (const [addr, len] of extents) {
    for (let done = 0; done < len;) {
      const n = Math.min(len - done, room);
      block.push([addr + done, n]);
      done += n;
      room -= n;
      if (room === 0) {
        blocks.push(block);
        block = [];
        room = blockBytes;
      }
    }
  }
  if (block.length > 0) blocks.push(block);
  return blocks;
}

export function piecesBytes(pieces) {
  return pieces.reduce((n, [, len]) => n + len, 0);
}

// `bytes` (not a view of shared memory) compressed. They're written to the stream as they are (no copy
// of them on the way: a snapshot's worth of blocks is a lot of garbage otherwise).
export async function deflate(bytes) {
  const stream = new CompressionStream(FORMAT);
  const writer = stream.writable.getWriter();
  writer.write(bytes).catch(() => {});
  writer.close().catch(() => {});
  return new Uint8Array(await new Response(stream.readable).arrayBuffer());
}

export { inflate } from './inflate.js';

// The block table: [{ at, size, length }] to bytes and back.
export function encodeTable(table) {
  const bytes = new Uint8Array(table.length * TABLE_ENTRY);
  const view = new DataView(bytes.buffer);
  table.forEach(({ at, size, length }, b) => {
    view.setBigUint64(b * TABLE_ENTRY, BigInt(at), true);
    view.setUint32(b * TABLE_ENTRY + 8, size, true);
    view.setUint32(b * TABLE_ENTRY + 12, length, true);
  });
  return bytes;
}

// The table of a format 2 machine file whose data starts at `dataOffset` and ends at
// `tableOffset` (the table runs to `fileBytes`), checked against the blocks the engine's extents
// make (`blocks`, from blocksOf). Throws if it doesn't fit.
export function decodeTable(bytes, { blocks, dataOffset, tableOffset, fileBytes }) {
  if (bytes.length !== blocks.length * TABLE_ENTRY || tableOffset + bytes.length !== fileBytes) {
    throw new Error(`the snapshot is damaged (its block table has ${bytes.length / TABLE_ENTRY} blocks, not ${blocks.length})`);
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  return blocks.map((pieces, b) => {
    const at = Number(view.getBigUint64(b * TABLE_ENTRY, true));
    const size = view.getUint32(b * TABLE_ENTRY + 8, true);
    const length = view.getUint32(b * TABLE_ENTRY + 12, true);
    if (length !== piecesBytes(pieces) || at < dataOffset || at + size > tableOffset) {
      throw new Error(`the snapshot is damaged (block ${b} doesn't fit)`);
    }
    return { at, size, length, pieces };
  });
}

// Incremental SHA-256 (a version 1 export's parts are hashed whole: they're read a piece at a time).
const K = Uint32Array.from([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]);

export class Sha256 {
  constructor() {
    this.h = Uint32Array.from([0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]);
    this.w = new Uint32Array(64);
    this.buf = new Uint8Array(64);
    this.n = 0; // bytes in buf
    this.length = 0;
  }

  update(bytes) {
    let at = 0;
    this.length += bytes.length;
    if (this.n > 0) {
      at = Math.min(64 - this.n, bytes.length);
      this.buf.set(bytes.subarray(0, at), this.n);
      this.n += at;
      if (this.n < 64) return this;
      this.block(this.buf, 0);
      this.n = 0;
    }
    for (; at + 64 <= bytes.length; at += 64) this.block(bytes, at);
    if (at < bytes.length) {
      this.buf.set(bytes.subarray(at));
      this.n = bytes.length - at;
    }
    return this;
  }

  block(p, at) {
    const w = this.w;
    for (let i = 0; i < 16; i++, at += 4) w[i] = (p[at] << 24) | (p[at + 1] << 16) | (p[at + 2] << 8) | p[at + 3];
    for (let i = 16; i < 64; i++) {
      const x = w[i - 15];
      const y = w[i - 2];
      w[i] = w[i - 16] + (((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3)) + w[i - 7] +
        (((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10));
    }
    const h = this.h;
    let a = h[0] | 0, b = h[1] | 0, c = h[2] | 0, d = h[3] | 0, e = h[4] | 0, f = h[5] | 0, g = h[6] | 0, k = h[7] | 0;
    for (let i = 0; i < 64; i++) {
      const t1 = (k + (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) + ((e & f) ^ (~e & g)) + K[i] + w[i]) | 0;
      const t2 = ((((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) + ((a & b) ^ (a & c) ^ (b & c))) | 0;
      k = g;
      g = f;
      f = e;
      e = (d + t1) | 0;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) | 0;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
    h[5] += f;
    h[6] += g;
    h[7] += k;
  }

  // The hash (once: the state is used up).
  digest() {
    const bits = this.length * 8;
    const pad = new Uint8Array(((this.n < 56 ? 56 : 120) - this.n) + 8);
    pad[0] = 0x80;
    const view = new DataView(pad.buffer);
    view.setUint32(pad.length - 8, Math.floor(bits / 2 ** 32), false);
    view.setUint32(pad.length - 4, bits >>> 0, false);
    this.update(pad);
    const out = new Uint8Array(32);
    const o = new DataView(out.buffer);
    this.h.forEach((x, i) => o.setUint32(4 * i, x, false));
    return out;
  }
}

function hexOf(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

export async function sha256Hex(bytes) {
  return hexOf(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)));
}

function equal(a, b) {
  return a.length === b.length && a.every((x, i) => x === b[i]);
}

// A chunks part's (layout 2) start, and a chunk's head (its bytes follow it).
export function chunksHead(chunkSize) {
  const head = new Uint8Array(4);
  new DataView(head.buffer).setUint32(0, chunkSize, true);
  return head;
}

export function chunkHead(index, bytes) {
  const head = new Uint8Array(8);
  const view = new DataView(head.buffer);
  view.setUint32(0, index, true);
  view.setUint32(4, bytes, true);
  return head;
}

// The chunks of a chunks part (`layout` 1 or 2) of `size` bytes, read with `read(at, n)` (a promise
// of n bytes): yields { index, bytes (compressed) } in order, checked against the disk (`nChunks` of
// `chunkSize` bytes). Throws (saying what's wrong) when it doesn't fit.
export async function* readChunks(read, size, layout, chunkSize, nChunks, what = 'the disk') {
  const bad = (why) => new Error(`${what}'s chunks are damaged (${why})`);
  const take = async (at, n) => {
    if (at + n > size) throw bad('too short');
    const bytes = await read(at, n);
    if (bytes.length !== n) throw bad('too short');
    return bytes;
  };
  const check = (index, length) => {
    if (index >= nChunks) throw bad(`chunk ${index} is past the disk's end`);
    if (length === 0) throw bad(`chunk ${index} is empty`);
  };
  if (layout === 1) {
    const head = new DataView((await take(0, 8)).buffer);
    const n = head.getUint32(0, true);
    if (head.getUint32(4, true) !== chunkSize) throw bad(`chunks of ${head.getUint32(4, true)} bytes, not ${chunkSize}`);
    const table = new DataView((await take(8, 8 * n)).buffer);
    let at = 8 + 8 * n;
    for (let k = 0; k < n; k++) {
      const index = table.getUint32(8 * k, true);
      const length = table.getUint32(8 * k + 4, true);
      check(index, length);
      yield { index, bytes: await take(at, length) };
      at += length;
    }
    if (at !== size) throw bad('trailing bytes');
    return;
  }
  const own = new DataView((await take(0, 4)).buffer).getUint32(0, true);
  if (own !== chunkSize) throw bad(`chunks of ${own} bytes, not ${chunkSize}`);
  for (let at = 4; at < size;) {
    const head = new DataView((await take(at, 8)).buffer);
    const index = head.getUint32(0, true);
    const length = head.getUint32(4, true);
    check(index, length);
    yield { index, bytes: await take(at + 8, length) };
    at += 8 + length;
  }
}

// Checks a chunks part (`layout` 1 or 2) as it streams by, without keeping it: push(bytes) for each
// piece in order, then end(). Throws (saying what's wrong) like readChunks.
export class ChunksCheck {
  constructor(layout, chunkSize, nChunks, what = 'the disk') {
    Object.assign(this, { layout, chunkSize, nChunks, what });
    this.head = new Uint8Array(8);
    this.got = 0; // bytes of the head so far
    this.need = layout === 1 ? 8 : 4;
    this.skip = 0; // chunk bytes still to pass
    this.state = 'start';
    this.left = 0; // layout 1: table entries still to come
    this.data = 0; // layout 1: the chunks' bytes in all
  }

  bad(why) {
    return new Error(`${this.what}'s chunks are damaged (${why})`);
  }

  push(bytes) {
    for (let at = 0; at < bytes.length;) {
      if (this.state === 'done') throw this.bad('trailing bytes');
      if (this.skip > 0) {
        const k = Math.min(this.skip, bytes.length - at);
        this.skip -= k;
        at += k;
        if (this.skip === 0 && this.layout === 1) this.state = 'done';
        continue;
      }
      const k = Math.min(this.need - this.got, bytes.length - at);
      this.head.set(bytes.subarray(at, at + k), this.got);
      this.got += k;
      at += k;
      if (this.got === this.need) {
        this.got = 0;
        this.field(new DataView(this.head.buffer, 0, this.need));
      }
    }
  }

  field(view) {
    if (this.state === 'start') {
      const size = view.getUint32(this.layout === 1 ? 4 : 0, true);
      if (size !== this.chunkSize) throw this.bad(`chunks of ${size} bytes, not ${this.chunkSize}`);
      this.left = this.layout === 1 ? view.getUint32(0, true) : 0;
      this.need = 8;
      this.state = this.layout === 1 && this.left === 0 ? 'done' : 'chunk';
      return;
    }
    const index = view.getUint32(0, true);
    const length = view.getUint32(4, true);
    if (index >= this.nChunks) throw this.bad(`chunk ${index} is past the disk's end`);
    if (length === 0) throw this.bad(`chunk ${index} is empty`);
    if (this.layout === 2) {
      this.skip = length;
      return;
    }
    this.data += length;
    if (--this.left === 0) {
      this.skip = this.data;
      this.state = 'data';
    }
  }

  end() {
    const whole = this.layout === 1 ? this.state === 'done' : this.state === 'chunk' && this.got === 0 && this.skip === 0;
    if (!whole) throw this.bad('too short');
  }
}

// The chunks of a chunks part (layout 2, of chunks of `chunkSize` bytes) as it streams by: push(bytes) gives those
// that are whole now, { index, bytes (compressed) }; then end(). Their indexes are for who reads them to check.
// Throws like readChunks.
export class ChunkFeed {
  constructor(chunkSize, what) {
    Object.assign(this, { chunkSize, what, buffer: new Uint8Array(4), got: 0, head: null, started: false });
  }

  bad(why) {
    return new Error(`${this.what}'s chunks are damaged (${why})`);
  }

  push(bytes) {
    const out = [];
    for (let at = 0; at < bytes.length;) {
      const k = Math.min(this.buffer.length - this.got, bytes.length - at);
      this.buffer.set(bytes.subarray(at, at + k), this.got);
      this.got += k;
      at += k;
      if (this.got < this.buffer.length) break;
      const whole = this.buffer;
      const view = new DataView(whole.buffer);
      this.got = 0;
      if (!this.started) {
        if (view.getUint32(0, true) !== this.chunkSize) throw this.bad(`chunks of ${view.getUint32(0, true)} bytes, not ${this.chunkSize}`);
        this.started = true;
      } else if (this.head === null) {
        this.head = { index: view.getUint32(0, true), length: view.getUint32(4, true) };
        // (What deflate makes of a chunk that it can't make smaller is hardly longer.)
        if (this.head.length === 0 || this.head.length > this.chunkSize + (this.chunkSize >> 6) + 4096) throw this.bad(`chunk ${this.head.index} has ${this.head.length} bytes`);
        this.buffer = new Uint8Array(this.head.length);
        continue;
      } else {
        out.push({ index: this.head.index, bytes: whole });
        this.head = null;
      }
      this.buffer = new Uint8Array(8);
    }
    return out;
  }

  end() {
    if (!this.started || this.head !== null || this.got > 0) throw this.bad('too short');
  }
}

// Writes an export file (version 2, or 3 for a VM) as it's made, to `sink`: an async function given each piece of
// the file once, in order (it may keep it: the writer doesn't touch it again). begin(meta, names, kind),
// then for each part in that order part(name) and write(bytes) as often as needed, then end(): the
// file's length.
export class ExportWriter {
  constructor(sink) {
    this.sink = sink;
    this.names = null;
    this.part = -1;
    this.heads = [];
    this.record = null; // RECORD_HEAD + RECORD_BYTES: the head, then the record so far
    this.n = 0;
    this.bytes = 0;
  }

  async begin(meta, names, kind = SNAPSHOT) {
    this.names = names;
    const version = READS[kind].at(-1);
    const manifest = new TextEncoder().encode(JSON.stringify({ kind, version, meta, parts: names.map((name) => ({ name })) }));
    if (manifest.length > MAX_MANIFEST) throw new Error('the export\'s manifest is too long');
    const prefix = new Uint8Array(PREFIX + manifest.length);
    prefix.set(new TextEncoder().encode(MAGIC));
    const view = new DataView(prefix.buffer);
    view.setUint32(16, version, true);
    view.setUint32(20, manifest.length, true);
    prefix.set(new Uint8Array(await crypto.subtle.digest('SHA-256', manifest)), 24);
    prefix.set(manifest, PREFIX);
    await this.emit(prefix);
  }

  async start(name) {
    await this.flush();
    const part = this.names.indexOf(name);
    if (part <= this.part) throw new Error(`the export's part ${name} is out of order`);
    this.part = part;
  }

  async write(bytes) {
    if (this.part < 0) throw new Error('the export has no part started');
    for (let at = 0; at < bytes.length;) {
      this.record ??= new Uint8Array(RECORD_HEAD + RECORD_BYTES);
      const k = Math.min(bytes.length - at, RECORD_BYTES - this.n);
      this.record.set(bytes.subarray(at, at + k), RECORD_HEAD + this.n);
      this.n += k;
      at += k;
      if (this.n === RECORD_BYTES) await this.flush();
    }
  }

  async flush() {
    if (this.n === 0) return;
    const record = this.n === RECORD_BYTES ? this.record : this.record.slice(0, RECORD_HEAD + this.n);
    this.record = null;
    const view = new DataView(record.buffer);
    view.setUint32(0, this.part, true);
    view.setUint32(4, this.n, true);
    record.set(new Uint8Array(await crypto.subtle.digest('SHA-256', record.subarray(RECORD_HEAD))), 8);
    this.n = 0;
    this.heads.push(record.slice(0, RECORD_HEAD));
    await this.emit(record);
  }

  async end() {
    await this.flush();
    const end = new Uint8Array(RECORD_HEAD);
    const view = new DataView(end.buffer);
    view.setUint32(0, END, true);
    view.setUint32(4, this.heads.length, true);
    end.set(new Uint8Array(await crypto.subtle.digest('SHA-256', await new Blob(this.heads).arrayBuffer())), 8);
    await this.emit(end);
    return this.bytes;
  }

  async emit(bytes) {
    this.bytes += bytes.length;
    await this.sink(bytes);
  }
}

// Reads a ReadableStream of bytes `n` at a time.
class StreamReader {
  constructor(stream) {
    this.reader = stream.getReader();
    this.chunk = null;
    this.at = 0;
    this.done = false;
    this.count = 0; // bytes read so far
  }

  async fill() {
    while (!this.done && (!this.chunk || this.at === this.chunk.length)) {
      const { value, done } = await this.reader.read();
      if (done) this.done = true;
      else [this.chunk, this.at] = [value instanceof Uint8Array ? value : new Uint8Array(value), 0];
    }
    return !this.done || (this.chunk && this.at < this.chunk.length);
  }

  // `n` bytes, or fewer at the end of the stream.
  async read(n) {
    const out = new Uint8Array(n);
    let got = 0;
    while (got < n && (await this.fill())) {
      const k = Math.min(n - got, this.chunk.length - this.at);
      out.set(this.chunk.subarray(this.at, this.at + k), got);
      got += k;
      this.at += k;
    }
    this.count += got;
    return got === n ? out : out.subarray(0, got);
  }

  // How many bytes are left (read to the end).
  async rest() {
    let n = 0;
    while (await this.fill()) {
      n += this.chunk.length - this.at;
      this.at = this.chunk.length;
    }
    this.count += n;
    return n;
  }

  cancel() {
    this.reader.cancel().catch(() => {});
  }
}

// What an export file is, by its first bytes: SNAPSHOT or VM, or null if it's none (of a version this page knows).
export async function exportKind(file) {
  const head = new Uint8Array(await file.slice(0, 20).arrayBuffer());
  if (head.length < 20 || new TextDecoder().decode(head.subarray(0, MAGIC.length)) !== MAGIC) return null;
  const version = new DataView(head.buffer).getUint32(16, true);
  return Object.keys(READS).find((kind) => READS[kind].includes(version)) ?? null;
}

// What the errors of an export's reading call it.
const fileName = (kind) => (kind === VM ? 'the machine\'s file' : 'the snapshot file');

// Reads an export's start from StreamReader `r`: { manifest, version, bytes (where its parts begin) }.
async function readStart(r, kind) {
  const what = fileName(kind);
  const damaged = (why) => new Error(`${what} is damaged (${why})`);
  const truncated = () => new Error(`${what} is truncated (${r.count} bytes)`);
  const prefix = await r.read(PREFIX);
  if (prefix.length === 0) throw new Error(`${what} is empty`);
  if (prefix.length < MAGIC.length || new TextDecoder().decode(prefix.subarray(0, MAGIC.length)) !== MAGIC) {
    throw new Error(kind === VM ? 'not a wasm-vm machine\'s file (its magic is wrong)' : 'not a wasm-vm snapshot export (its magic is wrong)');
  }
  if (prefix.length < PREFIX) throw truncated();
  const view = new DataView(prefix.buffer);
  const version = view.getUint32(16, true);
  if (READS[kind === VM ? SNAPSHOT : VM].includes(version)) {
    throw new Error(kind === VM ? 'the file is a snapshot, not a whole machine: open the console of the machine it is of, and import it there' :
      'the file is a whole machine, not a snapshot: open it on the start page');
  }
  if (!READS[kind].includes(version)) throw new Error(`${what} is of export version ${version}: this page reads version${READS[kind].length > 1 ? 's' : ''} ${READS[kind].join(' and ')}`);
  const manifestBytes = view.getUint32(20, true);
  if (manifestBytes > MAX_MANIFEST) throw damaged('its manifest is too long');
  const manifestRaw = await r.read(manifestBytes);
  if (manifestRaw.length < manifestBytes) throw truncated();
  if ((await sha256Hex(manifestRaw)) !== hexOf(prefix.subarray(24, 56))) throw damaged('its manifest doesn\'t match its hash');
  let manifest;
  try {
    manifest = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(manifestRaw));
  } catch {
    throw damaged('its manifest doesn\'t parse');
  }
  const ok = manifest?.kind === kind && manifest.version === version && typeof manifest.meta === 'object' && manifest.meta !== null &&
    (kind === VM || (typeof manifest.meta.id === 'string' && /^[\w-]+$/.test(manifest.meta.id) && Array.isArray(manifest.meta.disks))) && Array.isArray(manifest.parts) &&
    manifest.parts.every((p) => typeof p?.name === 'string' &&
      (version !== 1 || (Number.isSafeInteger(p.bytes) && p.bytes >= 0 && /^[0-9a-f]{64}$/.test(p.sha256)))) &&
    new Set(manifest.parts.map((p) => p.name)).size === manifest.parts.length;
  if (!ok) throw damaged(`its manifest isn't a ${kind === VM ? 'machine' : 'snapshot'}'s`);
  return { manifest, version, bytes: PREFIX + manifestBytes };
}

// An export file's `meta` (`source`: a Blob of it), nothing after it read or checked.
export async function readMeta(source, kind) {
  const r = new StreamReader(source.stream());
  try {
    return (await readStart(r, kind)).manifest.meta;
  } finally {
    r.cancel();
  }
}

// Reads an export file of `kind` (a ReadableStream of its bytes; `size` its length if known) part by part,
// checking every hash as it goes, without keeping it: once the manifest is read and checked,
// manifest(meta, version, the parts' names) (which may throw: nothing is read further); then for each part in order
// open(name) gives where its bytes go (null: nowhere): { write(bytes) (async), close() (async) },
// closed after its last bytes. Throws with what's wrong: not an export, another version, truncated,
// damaged. Returns { meta, version }. (A part found damaged may have been given to its sink in part
// already: the caller throws what it wrote away.)
export async function readExport(stream, { kind = SNAPSHOT, size = null, manifest: onManifest = async () => {}, open = async () => null } = {}) {
  const r = new StreamReader(stream);
  const truncated = (detail) => new Error(`${fileName(kind)} is truncated (${detail})`);
  const damaged = (why) => new Error(`${fileName(kind)} is damaged (${why})`);
  try {
    const { manifest, version, bytes: startBytes } = await readStart(r, kind);
    const total = version === 1 ? startBytes + manifest.parts.reduce((n, p) => n + p.bytes, 0) : null;
    if (total !== null && size !== null && size < total) throw truncated(`${size} of ${total} bytes`);
    if (total !== null && size !== null && size > total) throw damaged(`${size - total} bytes too many`);
    for (const name of kind === VM ? [] : ['machine', ...manifest.meta.disks.map((_, k) => `chunks${k}`)]) {
      if (!manifest.parts.some((p) => p.name === name)) throw damaged(`it has no ${name}`);
    }
    await onManifest(manifest.meta, version, manifest.parts.map((p) => p.name));
    if (version === 1) {
      for (const p of manifest.parts) {
        const sink = await open(p.name);
        const hash = new Sha256();
        for (let left = p.bytes; left > 0;) {
          const bytes = await r.read(Math.min(left, RECORD_BYTES));
          if (bytes.length === 0) throw truncated(`${r.count} of ${total} bytes`);
          hash.update(bytes);
          await sink?.write(bytes);
          left -= bytes.length;
        }
        if (hexOf(hash.digest()) !== p.sha256) throw damaged(`its ${p.name} doesn't match its hash`);
        await sink?.close();
      }
    } else {
      const heads = [];
      let part = -1;
      let sink = null;
      const seen = new Set();
      for (;;) {
        const where = part < 0 ? 'before its first part' : `in its ${manifest.parts[part].name}`;
        const head = await r.read(RECORD_HEAD);
        if (head.length < RECORD_HEAD) throw truncated(`it ends ${where}, at ${r.count} bytes`);
        const hv = new DataView(head.buffer);
        const index = hv.getUint32(0, true);
        const length = hv.getUint32(4, true);
        if (index === END) {
          const chain = new Uint8Array(await crypto.subtle.digest('SHA-256', await new Blob(heads).arrayBuffer()));
          if (length !== heads.length || !equal(chain, head.subarray(8))) throw damaged('its records don\'t match its end');
          break;
        }
        if (index >= manifest.parts.length || index < part || length === 0 || length > RECORD_BYTES) throw damaged(`a record ${where} doesn't fit`);
        if (index !== part) {
          await sink?.close();
          part = index;
          seen.add(manifest.parts[part].name);
          sink = await open(manifest.parts[part].name);
        }
        const bytes = await r.read(length);
        if (bytes.length < length) throw truncated(`it ends in its ${manifest.parts[part].name}, at ${r.count} bytes`);
        if (!equal(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)), head.subarray(8))) {
          throw damaged(`its ${manifest.parts[part].name} doesn't match its hash`);
        }
        heads.push(head);
        await sink?.write(bytes);
      }
      await sink?.close();
      const missing = manifest.parts.find((p) => !seen.has(p.name));
      if (missing) throw damaged(`it has no ${missing.name}`);
    }
    const extra = await r.rest();
    if (extra > 0) throw damaged(`${extra} bytes too many`);
    return { meta: manifest.meta, version };
  } finally {
    r.cancel();
  }
}
