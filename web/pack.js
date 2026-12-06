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
// SHA-256 (32 bytes), the manifest (JSON), then its parts back to back. The manifest: { kind: 'wasm-vm snapshot', version, meta (the
// snapshot's meta.json), parts: [{ name, bytes, sha256 (hex) }] }. The parts: 'machine' (the
// machine file as stored) and per disk k 'chunks<k>' (the disk's chunks the snapshot's overlay
// index points to, see encodeChunks).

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
export const EXPORT_VERSION = 1;
const PREFIX = 56; // MAGIC, version, manifest length, manifest hash
const MAX_MANIFEST = 1 << 20;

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

async function through(bytes, stream) {
  const out = new Response(new Blob([bytes]).stream().pipeThrough(stream));
  return new Uint8Array(await out.arrayBuffer());
}

// `bytes` (not a view of shared memory) compressed.
export function deflate(bytes) {
  return through(bytes, new CompressionStream(FORMAT));
}

// `bytes` decompressed; throws (saying so) if that isn't `length` bytes or the data is damaged.
export async function inflate(bytes, length, what = 'the data') {
  let out;
  try {
    out = await through(bytes, new DecompressionStream(FORMAT));
  } catch {
    throw new Error(`${what} is damaged (it doesn't decompress)`);
  }
  if (out.length !== length) throw new Error(`${what} is damaged (${out.length} bytes, not ${length})`);
  return out;
}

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

// A disk's chunks for the export: the chunk count (u32), the chunk size (u32), per chunk its
// index in the disk (u32) and its compressed length (u32), then the chunks compressed one by one.
// `chunks`: [{ index, bytes (compressed) }].
export function encodeChunks(chunks, chunkSize) {
  const head = new Uint8Array(8 + 8 * chunks.length);
  const view = new DataView(head.buffer);
  view.setUint32(0, chunks.length, true);
  view.setUint32(4, chunkSize, true);
  chunks.forEach(({ index, bytes }, k) => {
    view.setUint32(8 + 8 * k, index, true);
    view.setUint32(12 + 8 * k, bytes.length, true);
  });
  return [head, ...chunks.map((c) => c.bytes)];
}

// The chunks of an export's 'chunks<k>' part: [{ index, bytes (compressed) }], checked against the
// disk (`nChunks` of `chunkSize` bytes).
export function decodeChunks(bytes, chunkSize, nChunks, what = 'the disk') {
  const bad = (why) => new Error(`${what}'s chunks are damaged (${why})`);
  if (bytes.length < 8) throw bad('too short');
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  const n = view.getUint32(0, true);
  if (view.getUint32(4, true) !== chunkSize) throw bad(`chunks of ${view.getUint32(4, true)} bytes, not ${chunkSize}`);
  if (8 + 8 * n > bytes.length) throw bad('too short');
  let at = 8 + 8 * n;
  const out = [];
  for (let k = 0; k < n; k++) {
    const index = view.getUint32(8 + 8 * k, true);
    const size = view.getUint32(12 + 8 * k, true);
    if (index >= nChunks) throw bad(`chunk ${index} is past the disk's end`);
    if (at + size > bytes.length) throw bad('too short');
    out.push({ index, bytes: bytes.subarray(at, at + size) });
    at += size;
  }
  if (at !== bytes.length) throw bad('trailing bytes');
  return out;
}

function hexOf(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

export async function sha256Hex(bytes) {
  return hexOf(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)));
}

// The export file of snapshot `meta` with `parts` ([{ name, data: [Uint8Array | Blob, ...] }]):
// a Blob.
export async function encodeExport(meta, parts) {
  const described = [];
  for (const { name, data } of parts) {
    const bytes = new Uint8Array(await new Blob(data).arrayBuffer());
    described.push({ name, bytes: bytes.length, sha256: await sha256Hex(bytes), blob: new Blob([bytes]) });
  }
  const manifest = new TextEncoder().encode(JSON.stringify({ kind: 'wasm-vm snapshot', version: EXPORT_VERSION, meta,
    parts: described.map(({ name, bytes, sha256 }) => ({ name, bytes, sha256 })) }));
  const prefix = new Uint8Array(PREFIX);
  prefix.set(new TextEncoder().encode(MAGIC));
  const view = new DataView(prefix.buffer);
  view.setUint32(16, EXPORT_VERSION, true);
  view.setUint32(20, manifest.length, true);
  prefix.set(new Uint8Array(await crypto.subtle.digest('SHA-256', manifest)), 24);
  return new Blob([prefix, manifest, ...described.map((p) => p.blob)], { type: 'application/octet-stream' });
}

// An export file (a Blob) read back: { meta, parts: Map(name -> Uint8Array) }, every part's hash
// checked. Throws with what's wrong: not an export, another version, truncated, damaged.
export async function decodeExport(blob) {
  const notOurs = new Error('not a wasm-vm snapshot export (its magic is wrong)');
  if (blob.size === 0) throw new Error('the snapshot file is empty');
  const prefix = new Uint8Array(await blob.slice(0, PREFIX).arrayBuffer());
  if (blob.size < MAGIC.length || new TextDecoder().decode(prefix.subarray(0, MAGIC.length)) !== MAGIC) throw notOurs;
  if (blob.size < PREFIX) throw new Error(`the snapshot file is truncated (${blob.size} bytes)`);
  const view = new DataView(prefix.buffer);
  const version = view.getUint32(16, true);
  if (version !== EXPORT_VERSION) throw new Error(`the snapshot file is of export version ${version}: this page reads version ${EXPORT_VERSION}`);
  const manifestBytes = view.getUint32(20, true);
  if (manifestBytes > MAX_MANIFEST) throw new Error('the snapshot file is damaged (its manifest is too long)');
  if (PREFIX + manifestBytes > blob.size) throw new Error(`the snapshot file is truncated (${blob.size} bytes)`);
  const manifestRaw = new Uint8Array(await blob.slice(PREFIX, PREFIX + manifestBytes).arrayBuffer());
  if ((await sha256Hex(manifestRaw)) !== hexOf(prefix.subarray(24, 56))) throw new Error('the snapshot file is damaged (its manifest doesn\'t match its hash)');
  let manifest;
  try {
    manifest = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(manifestRaw));
  } catch {
    throw new Error('the snapshot file is damaged (its manifest doesn\'t parse)');
  }
  const ok = manifest?.kind === 'wasm-vm snapshot' && manifest.version === version && typeof manifest.meta?.id === 'string' &&
    /^[\w-]+$/.test(manifest.meta.id) && Array.isArray(manifest.meta.disks) && Array.isArray(manifest.parts) &&
    manifest.parts.every((p) => typeof p?.name === 'string' && Number.isSafeInteger(p.bytes) && p.bytes >= 0 && /^[0-9a-f]{64}$/.test(p.sha256));
  if (!ok) throw new Error('the snapshot file is damaged (its manifest isn\'t a snapshot\'s)');
  const total = PREFIX + manifestBytes + manifest.parts.reduce((n, p) => n + p.bytes, 0);
  if (blob.size < total) throw new Error(`the snapshot file is truncated (${blob.size} of ${total} bytes)`);
  if (blob.size > total) throw new Error(`the snapshot file is damaged (${blob.size - total} bytes too many)`);
  const parts = new Map();
  let at = PREFIX + manifestBytes;
  for (const p of manifest.parts) {
    const bytes = new Uint8Array(await blob.slice(at, at + p.bytes).arrayBuffer());
    if ((await sha256Hex(bytes)) !== p.sha256) throw new Error(`the snapshot file is damaged (its ${p.name} doesn't match its hash)`);
    parts.set(p.name, bytes);
    at += p.bytes;
  }
  for (const name of ['machine', ...manifest.meta.disks.map((_, k) => `chunks${k}`)]) {
    if (!parts.has(name)) throw new Error(`the snapshot file is damaged (it has no ${name})`);
  }
  return { meta: manifest.meta, parts };
}
