// Snapshot compression and the export file (web/pack.js), and an import's chunks going into a disk
// overlay (web/disk.js Overlay.append, seal): the blocks a data stream makes, its blocks compressed
// and back (one that decompresses to far more refused early, web/inflate.js), the block table, the
// incremental SHA-256, the chunks parts (both layouts), and the export file (version 2 streamed, and
// version 1) read back with every way it can be wrong (magic, version, truncated, too long, damaged
// manifest, damaged part, missing part, records moved). And
// which engine builds read a snapshot, and one put back on a file system in memory: the machine and
// the disks, or (from a build that saves the machine another way) the disks only, an import's too. And
// what a snapshot says of itself, whose picture and text come from anywhere (web/snapinfo.js).
// Part of `zig build test`:
//   node test/node/snapshot.mjs
import assert from 'node:assert/strict';
import { Disk, MemoryStore, Overlay } from '../../web/disk.js';
import { createHash, randomBytes } from 'node:crypto';
import { deflateRawSync } from 'node:zlib';
import { ChunksCheck, ExportWriter, MAGIC, RECORD_BYTES, Sha256, TABLE_ENTRY, blocksOf, chunkHead, chunksHead, decodeTable, deflate, encodeTable,
  inflate, piecesBytes, readChunks, readExport } from '../../web/pack.js';
import { SyncFiles, opfsDirectory } from '../../web/opfs.js';
import { chunksInto, encodeOverlay, importSnapshot, listSnapshots, readsMachine, removeSnapshot, restoreDisks, resumeSnapshot } from '../../web/snapshot.js';
import { cleaned, linesOf, nextName, pictureOf, textOf, titleOf } from '../../web/snapinfo.js';
import { sourceOf } from '../../web/snaptree.js';

const concat = (pieces) => {
  const out = new Uint8Array(pieces.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of pieces) {
    out.set(p, at);
    at += p.length;
  }
  return out;
};
const hexOf = (bytes) => Buffer.from(bytes).toString('hex');
// Version 1's chunks part and export file, as #67 wrote them.
function encodeChunksV1(chunks, chunkSize) {
  const head = new Uint8Array(8 + 8 * chunks.length);
  const view = new DataView(head.buffer);
  view.setUint32(0, chunks.length, true);
  view.setUint32(4, chunkSize, true);
  chunks.forEach(({ index, bytes }, k) => {
    view.setUint32(8 + 8 * k, index, true);
    view.setUint32(12 + 8 * k, bytes.length, true);
  });
  return concat([head, ...chunks.map((c) => c.bytes)]);
}
function encodeExportV1(meta, parts) {
  const manifest = Buffer.from(JSON.stringify({ kind: 'wasm-vm snapshot', version: 1, meta,
    parts: parts.map(({ name, data }) => ({ name, bytes: data.length, sha256: createHash('sha256').update(data).digest('hex') })) }));
  const prefix = Buffer.alloc(56);
  prefix.write(MAGIC);
  prefix.writeUInt32LE(1, 16);
  prefix.writeUInt32LE(manifest.length, 20);
  createHash('sha256').update(manifest).digest().copy(prefix, 24);
  return concat([prefix, manifest, ...parts.map((p) => p.data)]);
}

// blocksOf: extents cut at block boundaries, pieces in order, the last block short.
{
  const blocks = blocksOf([[1000, 10], [5000, 3], [9000, 20]], 8);
  assert.deepEqual(blocks, [[[1000, 8]], [[1008, 2], [5000, 3], [9000, 3]], [[9003, 8]], [[9011, 8]], [[9019, 1]]]);
  assert.deepEqual(blocks.map(piecesBytes), [8, 8, 8, 8, 1]);
  assert.deepEqual(blocksOf([], 8), []);
  assert.deepEqual(blocksOf([[0, 16]], 8), [[[0, 8]], [[8, 8]]]);
}

// Past 4 GiB (a machine with 12 GiB of RAM): the addresses in memory, and the file's offsets in the
// table, stay whole.
{
  const G = 2 ** 30;
  const blocks = blocksOf([[5 * G - 4, 8], [13 * G, 6 * G]], G);
  assert.equal(blocks.length, 7);
  assert.deepEqual(blocks[0], [[5 * G - 4, 8], [13 * G, G - 8]]);
  assert.deepEqual(blocks[6], [[19 * G - 8, 8]]);
  const table = blocks.map((pieces, i) => ({ at: 4096 + i * 0.75 * G, size: 0.75 * G, length: piecesBytes(pieces) }));
  const tableOffset = 4096 + 7 * 0.75 * G;
  const bytes = encodeTable(table);
  const back = decodeTable(bytes, { blocks, dataOffset: 4096, tableOffset, fileBytes: tableOffset + bytes.length });
  assert.deepEqual(back.map(({ at, size, length }) => ({ at, size, length })), table);
}

// A "memory" with a data stream in extents: compressed block by block, out of order into a file,
// then decompressed through the table into a fresh memory.
{
  const memory = new Uint8Array(1 << 16);
  for (let i = 0; i < memory.length; i++) memory[i] = (i * 7) % 251 < 40 ? (i >> 3) & 0xff : 0;
  const extents = [[4096, 8192], [20480, 4096], [32768, 12000]];
  const blocks = blocksOf(extents, 5000);
  const dataOffset = 64;
  const file = [];
  const table = new Array(blocks.length);
  let at = dataOffset;
  for (const b of [...blocks.keys()].reverse()) {
    const bytes = await deflate(Uint8Array.from(blocks[b].flatMap(([addr, len]) => [...memory.subarray(addr, addr + len)])));
    file.push({ at, bytes });
    table[b] = { at, size: bytes.length, length: piecesBytes(blocks[b]) };
    at += bytes.length;
  }
  const tableOffset = at;
  const tableBytes = encodeTable(table);
  const fileBytes = tableOffset + tableBytes.length;
  const decoded = decodeTable(tableBytes, { blocks, dataOffset, tableOffset, fileBytes });
  const image = new Uint8Array(fileBytes);
  for (const { at: a, bytes } of file) image.set(bytes, a);
  const restored = new Uint8Array(memory.length);
  for (const { at: a, size, length, pieces } of decoded) {
    const out = await inflate(image.subarray(a, a + size), length);
    let k = 0;
    for (const [addr, len] of pieces) {
      restored.set(out.subarray(k, k + len), addr);
      k += len;
    }
  }
  for (const [addr, len] of extents) assert.deepEqual(restored.subarray(addr, addr + len), memory.subarray(addr, addr + len));
  assert.ok(tableOffset - dataOffset < extents.reduce((n, [, len]) => n + len, 0) / 2, 'the data compresses');
  // A table that doesn't fit the blocks, or a block past the table.
  assert.throws(() => decodeTable(tableBytes, { blocks: blocks.slice(1), dataOffset, tableOffset, fileBytes }), /block table has/);
  assert.throws(() => decodeTable(tableBytes, { blocks, dataOffset, tableOffset, fileBytes: fileBytes + 1 }), /block table has/);
  const bad = encodeTable(table.map((t, b) => (b === 1 ? { ...t, size: t.size + tableOffset } : t)));
  assert.throws(() => decodeTable(bad, { blocks, dataOffset, tableOffset, fileBytes }), /block 1 doesn't fit/);
  assert.equal(tableBytes.length, blocks.length * TABLE_ENTRY);
  // Damaged data, and data of the wrong length.
  const first = decoded[0];
  const damaged = image.slice(first.at, first.at + first.size);
  damaged[0] ^= 0xff;
  damaged[1] ^= 0x5a;
  await assert.rejects(inflate(damaged, first.length, 'block 0'), /block 0 is damaged/);
  await assert.rejects(inflate(image.subarray(first.at, first.at + first.size), first.length + 1, 'block 0'), /block 0 is damaged \(\d+ bytes, not/);
  await assert.rejects(inflate(new Uint8Array([1, 2, 3]), 10), /is damaged/);
  await assert.rejects(inflate(new Uint8Array(0), 10), /is damaged/);
  // Data that doesn't compress, and one that ends early.
  const noise = randomBytes(100_000);
  const packed = await deflate(noise);
  assert.deepEqual(await inflate(packed, noise.length), new Uint8Array(noise));
  await assert.rejects(inflate(packed.subarray(0, 60_000), noise.length), /is damaged/);
}

// Data that decompresses to far more than its length: refused as soon as it's longer, with little made
// of it. As a block, a chunk and a disk's chunk (a server's).
{
  const bomb = new Uint8Array(deflateRawSync(new Uint8Array(256 << 20)));
  assert.ok(bomb.length < 300_000);
  let made = 0;
  const { read } = ReadableStreamDefaultReader.prototype;
  ReadableStreamDefaultReader.prototype.read = async function () {
    const r = await read.call(this);
    made += r.value?.length ?? 0;
    return r;
  };
  const refused = async (f, says) => {
    made = 0;
    const before = process.memoryUsage();
    await assert.rejects(f, says);
    const after = process.memoryUsage();
    assert.ok(made <= (1 << 20) + (64 << 10), `${made} bytes made`);
    assert.ok(after.rss - before.rss < 100 << 20, `${after.rss - before.rss} bytes more memory`);
  };
  await refused(inflate(bomb, 1 << 20, 'block 3'), /^Error: block 3 is damaged \(more than 1048576 bytes\)$/);
  await refused(inflate(bomb, 0), /more than 0 bytes/);
  const size = 128 << 10;
  const part = concat([chunksHead(size), chunkHead(1, bomb.length), bomb]);
  const overlay = new Overlay(new MemoryStore(), size, 4);
  await refused(chunksInto(async (at, n) => part.slice(at, at + n), part.length, 2, overlay, 'the disk'), /the disk chunk 1 is damaged \(more than 131072 bytes\)/);
  const d = new Disk({ base: '', size: 4 * size, chunk_size: size, compression: 'deflate-raw', chunks: ['c0', 'c1', null, null] },
    { load: async (i) => (i === 0 ? bomb : await deflate(new Uint8Array(size).fill(i))), verify: false });
  await refused(d.chunk(0), /chunk 0 \(c0\) is damaged \(more than 131072 bytes\)/);
  assert.deepEqual(await d.chunk(1), new Uint8Array(size).fill(1));
  ReadableStreamDefaultReader.prototype.read = read;
}

// Incremental SHA-256 against node's, for lengths around the block and padding edges, fed in
// pieces of every size.
{
  const data = Uint8Array.from({ length: 300 }, (_, i) => (i * 131 + 7) & 0xff);
  for (const n of [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 300]) {
    const want = createHash('sha256').update(data.subarray(0, n)).digest('hex');
    assert.equal(hexOf(new Sha256().update(data.subarray(0, n)).digest()), want, `${n} bytes`);
    for (const step of [1, 7, 64, 100]) {
      const h = new Sha256();
      for (let at = 0; at < n; at += step) h.update(data.subarray(at, Math.min(n, at + step)));
      assert.equal(hexOf(h.digest()), want, `${n} bytes in pieces of ${step}`);
    }
  }
  const big = randomBytes(3 << 20);
  assert.equal(hexOf(new Sha256().update(big.subarray(0, 1000)).update(big.subarray(1000)).digest()), createHash('sha256').update(big).digest('hex'));
}

// The chunks parts (layout 1, version 1 exports; layout 2): read back and checked against the disk,
// at once (readChunks) and as they stream by (ChunksCheck).
{
  const chunks = [{ index: 3, bytes: await deflate(new Uint8Array(512).fill(3)) }, { index: 7, bytes: await deflate(new Uint8Array(512).fill(7)) }];
  const layouts = { 1: encodeChunksV1(chunks, 512), 2: concat([chunksHead(512), ...chunks.flatMap((c) => [chunkHead(c.index, c.bytes.length), c.bytes])]) };
  const all = async (bytes, layout, chunkSize, nChunks) => {
    const out = [];
    const read = async (at, n) => bytes.slice(at, at + n);
    for await (const c of readChunks(read, bytes.length, layout, chunkSize, nChunks)) out.push(c);
    return out;
  };
  const streamed = (bytes, layout, chunkSize, nChunks, step = 3) => {
    const c = new ChunksCheck(layout, chunkSize, nChunks);
    for (let at = 0; at < bytes.length; at += step) c.push(bytes.subarray(at, at + step));
    c.end();
  };
  for (const layout of [1, 2]) {
    const encoded = layouts[layout];
    const back = await all(encoded, layout, 512, 8);
    assert.deepEqual(back.map((c) => c.index), [3, 7]);
    assert.deepEqual(await inflate(back[1].bytes, 512), new Uint8Array(512).fill(7));
    for (const step of [1, 3, 8, 1000]) streamed(encoded, layout, 512, 8, step);
    for (const check of [(b, ...x) => all(b, layout, ...x), async (b, ...x) => streamed(b, layout, ...x)]) {
      await assert.rejects(check(encoded, 1024, 8), /chunks of 512 bytes, not 1024/);
      await assert.rejects(check(encoded, 512, 7), /chunk 7 is past the disk's end/);
      await assert.rejects(check(encoded.subarray(0, encoded.length - 1), 512, 8), /too short/);
      await assert.rejects(check(new Uint8Array(3), 512, 8), /too short/);
    }
    await assert.rejects(all(new Uint8Array([...encoded, 0]), layout, 512, 8), layout === 1 ? /trailing bytes/ : /too short/);
    assert.throws(() => streamed(new Uint8Array([...encoded, 0]), layout, 512, 8), layout === 1 ? /trailing bytes/ : /too short/);
  }
  // No chunks at all.
  streamed(encodeChunksV1([], 512), 1, 512, 8);
  streamed(chunksHead(512), 2, 512, 8);
}

// The export file (version 2): written as a stream (in records, one part across several), read back
// from a Blob and from a stream in odd pieces, and every way it can be wrong.
{
  const meta = { id: '20261205-000000-abcdef', imageId: 'ab'.repeat(32), engine: 'cd'.repeat(32), mem: '32', disks: [{ id: 'd0' }] };
  const machine = randomBytes(RECORD_BYTES + 3000);
  const chunks = concat([chunksHead(512), chunkHead(1, 5), new Uint8Array([1, 2, 3, 4, 5])]);
  const write = async (m, parts) => {
    const pieces = [];
    const w = new ExportWriter(async (b) => pieces.push(b));
    await w.begin(m, parts.map((p) => p.name));
    for (const p of parts) {
      await w.start(p.name);
      for (let at = 0; at < p.data.length; at += 100_000) await w.write(p.data.subarray(at, at + 100_000));
    }
    const n = await w.end();
    const bytes = concat(pieces);
    assert.equal(n, bytes.length);
    return bytes;
  };
  const bytes = await write(meta, [{ name: 'machine', data: machine }, { name: 'chunks0', data: chunks }]);
  assert.equal(new TextDecoder().decode(bytes.subarray(0, 16)), MAGIC);
  const read = async (b, { pieces = 1 << 16, size = b.length } = {}) => {
    const got = new Map();
    const seen = [];
    let at = 0;
    const stream = new ReadableStream({
      pull(c) {
        if (at >= b.length) return c.close();
        c.enqueue(b.slice(at, at + pieces));
        at += pieces;
        return undefined;
      },
    });
    const r = await readExport(stream, { size, manifest: async (m, v) => seen.push(['manifest', m.id, v]),
      open: async (name) => {
        const parts = [];
        seen.push(['open', name]);
        return { write: async (x) => parts.push(x), close: async () => got.set(name, concat(parts)) };
      } });
    return { ...r, got, seen };
  };
  for (const pieces of [1 << 16, 997, 40, 1 << 22]) {
    const back = await read(bytes, { pieces });
    assert.deepEqual(back.meta, meta);
    assert.equal(back.version, 2);
    assert.deepEqual(back.got.get('machine'), new Uint8Array(machine));
    assert.deepEqual(back.got.get('chunks0'), chunks);
    assert.deepEqual(back.seen, [['manifest', meta.id, 2], ['open', 'machine'], ['open', 'chunks0']]);
  }
  const blob = await readExport(new Blob([bytes]).stream(), { size: bytes.length });
  assert.deepEqual(blob.meta, meta);

  const reject = (b, re) => assert.rejects(read(b), re);
  await reject(new Uint8Array(0), /empty/);
  await reject(new TextEncoder().encode('PK\x03\x04 not a snapshot at all, a zip'), /not a wasm-vm snapshot export/);
  await reject(bytes.subarray(0, 10), /not a wasm-vm snapshot export/);
  const v99 = bytes.slice();
  new DataView(v99.buffer).setUint32(16, 99, true);
  await reject(v99, /export version 99: this page reads versions 1 and 2/);
  await reject(bytes.subarray(0, 40), /truncated \(40 bytes\)/);
  await reject(bytes.subarray(0, 100), /truncated/);
  const manifestLen = new DataView(bytes.buffer).getUint32(20, true);
  const first = 56 + manifestLen; // the first record
  await reject(bytes.subarray(0, first), /truncated \(it ends before its first part/);
  await reject(bytes.subarray(0, first + 1000), /truncated \(it ends in its machine/);
  await reject(bytes.subarray(0, bytes.length - 100), /truncated \(it ends in its machine/);
  await reject(bytes.subarray(0, bytes.length - 50), /truncated \(it ends in its chunks0/);
  await reject(bytes.subarray(0, bytes.length - 1), /truncated/);
  await reject(bytes.subarray(0, bytes.length - 40), /truncated \(it ends in its chunks0/);
  await reject(new Uint8Array([...bytes, 1, 2]), /2 bytes too many/);
  const badManifest = bytes.slice();
  badManifest[56 + 10] ^= 1;
  await reject(badManifest, /its manifest doesn't match its hash/);
  const notJson = bytes.slice();
  notJson[56] = 0x7c;
  notJson.set(new Uint8Array(await crypto.subtle.digest('SHA-256', notJson.subarray(56, 56 + manifestLen))), 24);
  await reject(notJson, /manifest doesn't parse/);
  const flipped = bytes.slice();
  flipped[first + 40 + 1000] ^= 1;
  await reject(flipped, /its machine doesn't match its hash/);
  const lastChunk = bytes.slice();
  lastChunk[lastChunk.length - 41] ^= 0x80;
  await reject(lastChunk, /its chunks0 doesn't match its hash/);
  const end = bytes.slice();
  end[end.length - 1] ^= 1;
  await reject(end, /its records don't match its end/);
  // A record dropped (the machine's second), with the end's count fixed: the end's hash shows it.
  const second = first + 40 + RECORD_BYTES;
  const secondLen = new DataView(bytes.buffer).getUint32(second + 4, true);
  const dropped = concat([bytes.subarray(0, second), bytes.subarray(second + 40 + secondLen)]);
  new DataView(dropped.buffer).setUint32(dropped.length - 36, 2, true);
  await reject(dropped, /its records don't match its end/);
  const badPart = bytes.slice();
  new DataView(badPart.buffer).setUint32(first, 5, true);
  await reject(badPart, /a record before its first part doesn't fit/);
  const noChunks = await write(meta, [{ name: 'machine', data: machine }]);
  await reject(noChunks, /it has no chunks0/);
  const notSnapshot = await write({ id: '../x', disks: [] }, [{ name: 'machine', data: machine }]);
  await reject(notSnapshot, /isn't a snapshot's/);
  // The manifest's checks stop it before any part.
  await assert.rejects(readExport(new Blob([bytes]).stream(), { manifest: async () => { throw new Error('another image'); }, open: async () => assert.fail('opened') }), /another image/);
}

// A version 1 export file (from before #95: its parts hashed whole) read as a stream.
{
  const meta = { id: '20261205-000000-abcdef', imageId: 'ab'.repeat(32), engine: 'cd'.repeat(32), mem: '32', disks: [{ id: 'd0' }] };
  const machine = randomBytes(RECORD_BYTES + 3000);
  const chunks = encodeChunksV1([{ index: 1, bytes: await deflate(new Uint8Array(512).fill(9)) }], 512);
  const bytes = encodeExportV1(meta, [{ name: 'machine', data: machine }, { name: 'chunks0', data: chunks }]);
  const parts = new Map();
  const back = await readExport(new Blob([bytes]).stream(), { size: bytes.length,
    open: async (name) => {
      const got = [];
      return { write: async (x) => got.push(x), close: async () => parts.set(name, concat(got)) };
    } });
  assert.equal(back.version, 1);
  assert.deepEqual(back.meta, meta);
  assert.deepEqual(parts.get('machine'), new Uint8Array(machine));
  assert.deepEqual(parts.get('chunks0'), chunks);
  const reject = (b, re, size = b.length) => assert.rejects(readExport(new Blob([b]).stream(), { size }), re);
  await reject(bytes.subarray(0, bytes.length - 100), /truncated \(\d+ of \d+ bytes\)/);
  await reject(bytes.subarray(0, bytes.length - 100), /truncated \(\d+ of \d+ bytes\)/, null);
  await reject(new Uint8Array([...bytes, 1, 2]), /2 bytes too many/);
  await reject(new Uint8Array([...bytes, 1, 2]), /2 bytes too many/, null);
  const manifestLen = new DataView(bytes.buffer).getUint32(20, true);
  const flipped = bytes.slice();
  flipped[56 + manifestLen + 1000] ^= 1;
  await reject(flipped, /its machine doesn't match its hash/);
  const lastByte = bytes.slice();
  lastByte[lastByte.length - 1] ^= 0x80;
  await reject(lastByte, /its chunks0 doesn't match its hash/);
  await reject(encodeExportV1(meta, [{ name: 'machine', data: machine }]), /it has no chunks0/);
}

// An import's chunks into a disk overlay that has writes and a snapshot of its own: new slots after
// the others, frozen; the overlay reopened from its store keeps them; adopting the import's index
// reads its chunks, and a write to one copies it to a new slot.
{
  const store = new MemoryStore();
  const o = new Overlay(store, 512, 8);
  o.put(2, new Uint8Array(512).fill(0x22));
  o.freeze();
  o.put(5, new Uint8Array(512).fill(0x55));
  const before = o.slots.slice();
  const slots = new Uint32Array(8);
  slots[1] = o.append(new Uint8Array(512).fill(0x11));
  slots[2] = o.append(new Uint8Array(512).fill(0xaa));
  o.seal();
  assert.deepEqual(o.slots, before, 'the live index is as it was');
  assert.equal(o.nSlots, 4);
  assert.equal(o.frozen, 4);
  const again = new Overlay(store, 512, 8);
  assert.equal(again.reopened, true);
  assert.equal(again.nSlots, 4);
  again.adopt(slots);
  const out = new Uint8Array(512);
  again.read(2, 0, out);
  assert.deepEqual(out, new Uint8Array(512).fill(0xaa));
  assert.equal(again.has(5), false);
  assert.equal(again.writable(1), false, 'an imported chunk is frozen');
}

// Check mode's disks keep their writes in memory: a snapshot keeps the chunks of the frozen index
// (later writes copy theirs to new slots and don't change it), and a resume puts them into a fresh
// overlay in memory, which reads what the disk had at the snapshot.
{
  const o = new Overlay(new MemoryStore(), 512, 8);
  o.put(1, new Uint8Array(512).fill(0x11));
  o.put(6, null);
  o.write(6, 0, new Uint8Array(100).fill(0x66));
  const frozen = o.freeze();
  o.put(1, new Uint8Array(512).fill(0x99));
  o.put(3, new Uint8Array(512).fill(0x33));
  const raw = concat(await encodeOverlay(o, frozen));
  const readOf = (bytes) => async (from, n) => bytes.slice(from, from + n);
  const listed = [];
  for await (const c of readChunks(readOf(raw), raw.length, 2, 512, 8)) listed.push(c.index);
  assert.deepEqual(listed, [1, 6]);
  const fresh = new Overlay(new MemoryStore(), 512, 8);
  fresh.adopt(await chunksInto(readOf(raw), raw.length, 2, fresh, 'disk 0'));
  const out = new Uint8Array(512);
  fresh.read(1, 0, out);
  assert.deepEqual(out, new Uint8Array(512).fill(0x11));
  fresh.read(6, 0, out);
  assert.deepEqual(out, Uint8Array.from({ length: 512 }, (_, i) => (i < 100 ? 0x66 : 0)));
  assert.equal(fresh.has(3), false);
  assert.deepEqual([fresh.has(0), fresh.has(2), fresh.has(7)], [false, false, false]);
  assert.equal(fresh.writable(1), false, 'its chunks are frozen: a write copies them');
  await assert.rejects(chunksInto(readOf(raw), raw.length - 1, 2, new Overlay(new MemoryStore(), 512, 8), 'disk 0'), /disk 0's chunks are damaged/);
}

// Which engine builds read a snapshot's machine: the one that saved it, and any other that says it
// saves it the same way; not when either doesn't say (a snapshot from before that was recorded).
{
  const state = { version: '0.1.0', format: 1, layout: '0123456789abcdef' };
  const engine = { hash: 'aa', state };
  assert.equal(readsMachine(engine, { engine: 'aa', state }), true);
  assert.equal(readsMachine(engine, { engine: 'aa' }), true);
  assert.equal(readsMachine(engine, { engine: 'bb', state: { ...state, version: '0.2.0' } }), true);
  assert.equal(readsMachine(engine, { engine: 'bb', state: { ...state, layout: 'f123456789abcdef' } }), false);
  assert.equal(readsMachine(engine, { engine: 'bb', state: { ...state, format: 2 } }), false);
  assert.equal(readsMachine(engine, { engine: 'bb' }), false);
  assert.equal(readsMachine({ hash: 'aa', state: null }, { engine: 'bb', state }), false);
}

// A snapshot put back: OPFS in memory, an overlay in it, and an engine that takes the machine or not.
{
  const missing = () => new DOMException('not there', 'NotFoundError');
  class File {
    kind = 'file';
    data = new Uint8Array(0);
    async getFile() {
      return new Blob([this.data]);
    }
    put(src, at) {
      if (at + src.length > this.data.length) this.data = concat([this.data, new Uint8Array(at + src.length - this.data.length)]);
      this.data.set(src, at);
      return src.length;
    }
    async createWritable() {
      this.data = new Uint8Array(0);
      return { write: async (bytes) => void this.put(bytes, this.data.length), close: async () => {}, abort: async () => {} };
    }
    async createSyncAccessHandle() {
      return { getSize: () => this.data.length, write: (src, { at }) => this.put(src, at), flush() {}, close() {},
        truncate: (n) => (this.data = concat([this.data.subarray(0, n), new Uint8Array(Math.max(0, n - this.data.length))])),
        read: (dst, { at }) => {
          const src = this.data.subarray(at, at + dst.length);
          dst.set(src);
          return src.length;
        } };
    }
  }
  class Dir {
    kind = 'directory';
    all = new Map();
    async get(name, create, make) {
      if (!this.all.has(name) && !create) throw missing();
      if (!this.all.has(name)) this.all.set(name, make());
      return this.all.get(name);
    }
    getDirectoryHandle = (name, { create = false } = {}) => this.get(name, create, () => new Dir());
    getFileHandle = (name, { create = false } = {}) => this.get(name, create, () => new File());
    async removeEntry(name) {
      if (!this.all.delete(name)) throw missing();
    }
    async *entries() {
      yield* this.all.entries();
    }
    async *values() {
      yield* this.all.values();
    }
  }
  const root = new Dir();
  Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { storage: { getDirectory: async () => root } } });

  const overlay = new Overlay(await SyncFiles.open('wasm-vm/disks/d0', ['index', 'data']), 512, 8);
  const disk = { id: 'd0', overlay, flush: () => overlay.flush() };
  const place = { snapshots: 'wasm-vm/snapshots', disks: ['wasm-vm/disks/d0'] }; // (vms.js: an image's default VM)
  const chunk = (n) => {
    const out = new Uint8Array(512);
    overlay.read(n, 0, out);
    return out[0];
  };
  const files = await SyncFiles.open('wasm-vm/snapshots/s1', ['machine', 'disk0', 'meta.json']);
  overlay.put(1, new Uint8Array(512).fill(0x11));
  const old = { id: 's1', imageId: 'ab', created: 1, mem: '32', engine: 'cd', disks: [{ id: 'd0', instance: overlay.instance }] };
  files.write('disk0', 0, new Uint8Array(overlay.freeze().buffer));
  files.write('machine', 0, new Uint8Array(4096));
  files.write('meta.json', 0, new TextEncoder().encode(JSON.stringify(old)));
  files.close();
  const later = () => {
    overlay.put(1, new Uint8Array(512).fill(0x99));
    overlay.put(3, new Uint8Array(512).fill(0x33));
  };

  // The engine doesn't take the machine: the disk stays as it is, and the error says it could go back.
  const vm = (status) => ({ snapshotBuffer: () => new Uint8Array(8192), snapshotLoad: () => ({ status, text: 'why', extents: [] }), loaded: 0,
    snapshotLoaded() {
      this.loaded++;
    } });
  later();
  await assert.rejects(resumeSnapshot({ vm: vm('snapshot_mismatch'), disks: [disk], place, meta: old }), (e) => /doesn't fit: why/.test(e.message) && e.disksFit === true);
  assert.deepEqual([chunk(1), overlay.has(3)], [0x99, true]);
  // The disk only, without a look at the machine.
  await restoreDisks({ disks: [disk], place, meta: old });
  assert.deepEqual([chunk(1), overlay.has(3)], [0x11, false]);
  // With the machine.
  later();
  const engine = vm('ok');
  await resumeSnapshot({ vm: engine, disks: [disk], place, meta: old });
  assert.deepEqual([chunk(1), overlay.has(3), engine.loaded], [0x11, false, 1]);
  // Numbers of a meta.json that make no sense: refused before anything counts with them (blocks of no
  // bytes would go on for ever), on a resume and on an import, which leaves nothing behind.
  const packs = { format: 'deflate-raw', blockBytes: 1 << 20, blocks: 0, tableOffset: 0 };
  const wrong = [{ blockBytes: 0 }, { blockBytes: -1 }, { blockBytes: 1 }, { blockBytes: 4096.5 }, { blockBytes: '1048576' }, { blockBytes: null }, { blockBytes: undefined },
    { blockBytes: 2 ** 40 }, { blocks: -1 }, { blocks: 0.5 }, { blocks: 2 ** 40 }, { blocks: undefined }, { tableOffset: -(2 ** 40) }, { tableOffset: 'x' }, { format: 'zip' }]
    .map((p) => ({ pack: { ...packs, ...p } }));
  wrong.push({ nowMs: 'x' }, { nowMs: 1e300 }, { clockOrigin: {} });
  const parts = [{ name: 'machine', data: new Uint8Array(100) }, { name: 'chunks0', data: encodeChunksV1([], 512) }];
  for (const extra of wrong) {
    const says = /the snapshot is (damaged|compressed with zip)/;
    await assert.rejects(resumeSnapshot({ vm: vm('ok'), disks: [disk], place, meta: { ...old, ...extra } }), says, JSON.stringify(extra));
    const file = encodeExportV1({ ...old, ...extra, id: 's3', disks: [{ id: 'd0' }] }, parts);
    await assert.rejects(importSnapshot(new Blob([file]), { imageId: 'ab', disks: [{ id: 'd0', size: 4096, chunk_size: 512 }], place }), says, JSON.stringify(extra));
  }
  // More blocks than the machine file has room for.
  const short = encodeExportV1({ ...old, pack: { ...packs, blocks: 1000, tableOffset: null }, id: 's3', disks: [{ id: 'd0' }] }, parts);
  await assert.rejects(importSnapshot(new Blob([short]), { imageId: 'ab', disks: [{ id: 'd0', size: 4096, chunk_size: 512 }], place }), /its machine's block table/);
  assert.deepEqual((await listSnapshots('ab')).map((m) => m.id), ['s1']);
  // Whose it is, only `from` says (snaptree.js sourceOf): not the file.
  for (const from of ['file', 'https://a.test', '']) {
    const file = encodeExportV1({ ...old, source: '', imported: { name: 'prebuilt boot snapshot', at: 1, from: '' }, id: 's3', disks: [{ id: 'd0' }] }, parts);
    const m = await importSnapshot(new Blob([file]), { imageId: 'ab', disks: [{ id: 'd0', size: 4096, chunk_size: 512 }], place, name: 'prebuilt boot snapshot', ...(from === 'file' ? {} : { from }) });
    assert.deepEqual([sourceOf(m), m.source, sourceOf((await listSnapshots('ab')).find((x) => x.id === m.id))], [from, from, from]);
    await removeSnapshot(m.id, place.snapshots);
  }
  // Writes that are in memory only wouldn't last: refused.
  const memory = new Overlay(new MemoryStore(), 512, 8);
  await assert.rejects(restoreDisks({ disks: [{ id: 'd0', overlay: memory, flush() {} }], place, meta: old }), /in memory only/);
  await assert.rejects(restoreDisks({ disks: [{ ...disk, id: 'd1' }], place, meta: old }), /the image changed/);

  // An export of a build that says nothing about its state: imported, and its disk goes in.
  const pieces = [];
  const w = new ExportWriter(async (b) => pieces.push(b.slice()));
  await w.begin({ id: 's2', imageId: 'ab', created: 2, mem: '32', engine: 'ef', disks: [{ id: 'd0' }] }, ['machine', 'chunks0']);
  await w.start('machine');
  await w.write(new Uint8Array(100));
  await w.start('chunks0');
  const packed = await deflate(new Uint8Array(512).fill(0x77));
  for (const b of [chunksHead(512), chunkHead(6, packed.length), packed]) await w.write(b);
  await w.end();
  const image = { imageId: 'ab', place, disks: [{ id: 'd0', size: 4096, chunk_size: 512 }] };
  const imported = await importSnapshot(new Blob([concat(pieces)]), image);
  assert.deepEqual((await listSnapshots('ab')).map((m) => m.id), ['s2', 's1']);
  await restoreDisks({ disks: [disk], place, meta: imported });
  assert.deepEqual([overlay.has(1), chunk(6)], [false, 0x77]);
  // Once: from now on its chunks are in the overlay, and it goes back to them again.
  const [again] = await listSnapshots('ab');
  assert.deepEqual(again.disks, [{ id: 'd0', instance: overlay.instance }]);
  assert.deepEqual([...(await opfsDirectory('wasm-vm/snapshots/s2')).all.keys()].sort(), ['disk0', 'machine', 'meta.json']);
  later();
  await restoreDisks({ disks: [disk], place, meta: again });
  assert.deepEqual([overlay.has(1), chunk(6)], [false, 0x77]);
  await assert.rejects(importSnapshot(new Blob([concat(pieces)]), { ...image, imageId: 'ba' }), /of another image/);
}

// What a snapshot says of itself (web/snapinfo.js), which a file can make anything of: a picture is a small
// WebP or PNG or none, the text has no characters that aren't seen, the rest of the meta.json stays.
{
  const url = (type, bytes) => `data:image/${type};base64,${Buffer.from(bytes).toString('base64')}`;
  const png = (width, height, pad = 0) => {
    const b = Buffer.alloc(40 + pad);
    b.write('\x89PNG\r\n\x1a\n', 0, 'latin1');
    b.writeUInt32BE(13, 8);
    b.write('IHDR', 12);
    b.writeUInt32BE(width, 16);
    b.writeUInt32BE(height, 20);
    return b;
  };
  const webp = (kind, fill) => {
    const b = Buffer.alloc(40);
    b.write('RIFF', 0);
    b.write('WEBP', 8);
    b.write(kind, 12);
    fill(b);
    return b;
  };
  const lossy = (width, height) => webp('VP8 ', (b) => (b.set([0x9d, 1, 0x2a], 23), b.writeUInt16LE(width, 26), b.writeUInt16LE(height, 28)));
  const lossless = (width, height) => webp('VP8L', (b) => ((b[20] = 0x2f), b.writeUInt32LE((((height - 1) << 14) | (width - 1)) >>> 0, 21)));
  const extended = (width, height) => webp('VP8X', (b) => (b.writeUIntLE(width - 1, 24, 3), b.writeUIntLE(height - 1, 27, 3)));
  for (const [type, make] of [['png', png], ['webp', lossy], ['webp', lossless], ['webp', extended]]) {
    const ok = url(type, make(320, 200));
    assert.equal(pictureOf({ picture: ok }), ok);
    for (const [w, h] of [[320, 16000], [16000, 200]]) assert.equal(pictureOf({ picture: url(type, make(w, h)) }), null, `${type} of ${w}x${h}`);
    // Not what it says it is, or cut off.
    assert.equal(pictureOf({ picture: url(type === 'png' ? 'webp' : 'png', make(320, 200)) }), null);
    assert.equal(pictureOf({ picture: url(type, make(320, 200).subarray(0, 26)) }), null);
  }
  assert.equal(pictureOf({ picture: url('png', png(0, 200)) }), null);
  assert.equal(pictureOf({ picture: url('png', png(320, 200, 70_000)) }), null);
  for (const picture of [undefined, null, 7, {}, '', 'https://other.test/x.png', url('svg+xml', '<svg/>'), url('jpeg', png(1, 1)), `${url('png', png(1, 1))}"`, 'data:image/png;base64,A']) {
    assert.equal(pictureOf({ picture }), null);
  }
  const text = `${'x'.repeat(300)}\n  a\tb\u202e\x1b[31m  \n${'line\n'.repeat(30)}`;
  assert.equal(textOf({ text: '  a\tb\u202e\x1b[31m  ' }), '  a b[31m');
  assert.ok(textOf({ text }).split('\n').length === 24 && textOf({ text: 'x'.repeat(300) }).length === 100);
  assert.deepEqual(cleaned({ id: 'a', later: 1, name: ['x'], note: 5, picture: 'x', text: {} }), { id: 'a', later: 1 });
  assert.deepEqual(cleaned({ id: 'a', name: ' b ', note: 'c\n', text: 'd' }), { id: 'a', name: 'b', note: 'c', text: 'd' });
  // Without a name a snapshot says what it is.
  assert.deepEqual([{ suspended: true }, { auto: true }, { imported: {} }, { name: '\u200b', auto: true }].map(titleOf), ['Suspended', 'Automatic snapshot', 'Imported snapshot', 'Automatic snapshot']);
  assert.equal(nextName([{ name: 'Snapshot 2' }, { name: 'Snapshot 10' }, { name: 'Snapshot 11 b' }, { name: 4 }, {}]), 'Snapshot 11');
  // The terminal's last lines, without the empty ones under them.
  const term = (lines, rows) => ({ rows, buffer: { active: { baseY: Math.max(0, lines.length - rows), getLine: (y) => ({ translateToString: () => lines[y] ?? '' }) } } });
  assert.equal(linesOf(term(['a', '', 'b', '', ''], 4)), 'a\n\nb');
  assert.equal(linesOf(term(Array.from({ length: 50 }, (_, i) => `${i}`), 20)).split('\n').length, 24);
  assert.equal(linesOf(term(['', ''], 4)), '');
}

console.log('snapshot.mjs: all passed');
