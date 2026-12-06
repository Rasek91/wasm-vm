// Snapshot compression and the export file (web/pack.js), and an import's chunks going into a disk
// overlay (web/disk.js Overlay.append, seal): the blocks a data stream makes, its blocks compressed
// and back, the block table, the chunks part, and the export file read back with every way it can
// be wrong (magic, version, truncated, too long, damaged manifest, damaged part, missing part).
// Part of `zig build test`:
//   node test/node/snapshot.mjs
import assert from 'node:assert/strict';
import { MemoryStore, Overlay } from '../../web/disk.js';
import { MAGIC, TABLE_ENTRY, blocksOf, decodeChunks, decodeExport, decodeTable, deflate, encodeChunks, encodeExport, encodeTable, inflate,
  piecesBytes } from '../../web/pack.js';

// blocksOf: extents cut at block boundaries, pieces in order, the last block short.
{
  const blocks = blocksOf([[1000, 10], [5000, 3], [9000, 20]], 8);
  assert.deepEqual(blocks, [[[1000, 8]], [[1008, 2], [5000, 3], [9000, 3]], [[9003, 8]], [[9011, 8]], [[9019, 1]]]);
  assert.deepEqual(blocks.map(piecesBytes), [8, 8, 8, 8, 1]);
  assert.deepEqual(blocksOf([], 8), []);
  assert.deepEqual(blocksOf([[0, 16]], 8), [[[0, 8]], [[8, 8]]]);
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
}

// The chunks part: encoded and decoded, and checked against the disk.
{
  const chunks = [{ index: 3, bytes: await deflate(new Uint8Array(512).fill(3)) }, { index: 7, bytes: await deflate(new Uint8Array(512).fill(7)) }];
  const encoded = new Uint8Array(await new Blob(encodeChunks(chunks, 512)).arrayBuffer());
  const back = decodeChunks(encoded, 512, 8);
  assert.deepEqual(back.map((c) => c.index), [3, 7]);
  assert.deepEqual(await inflate(back[1].bytes, 512), new Uint8Array(512).fill(7));
  assert.throws(() => decodeChunks(encoded, 1024, 8), /chunks of 512 bytes, not 1024/);
  assert.throws(() => decodeChunks(encoded, 512, 7), /chunk 7 is past the disk's end/);
  assert.throws(() => decodeChunks(encoded.subarray(0, encoded.length - 1), 512, 8), /too short/);
  assert.throws(() => decodeChunks(new Uint8Array([...encoded, 0]), 512, 8), /trailing bytes/);
  assert.throws(() => decodeChunks(new Uint8Array(4), 512, 8), /too short/);
}

// The export file: written, read back, and every way it can be wrong.
{
  const meta = { id: '20261205-000000-abcdef', imageId: 'ab'.repeat(32), engine: 'cd'.repeat(32), mem: '32', disks: [{ id: 'd0' }] };
  const machine = new Uint8Array(3000).map((_, i) => i & 0xff);
  const chunks = new Blob(encodeChunks([{ index: 1, bytes: await deflate(new Uint8Array(512).fill(9)) }], 512));
  const blob = await encodeExport(meta, [{ name: 'machine', data: [new Blob([machine])] }, { name: 'chunks0', data: [chunks] }]);
  const bytes = new Uint8Array(await blob.arrayBuffer());
  assert.equal(new TextDecoder().decode(bytes.subarray(0, 16)), MAGIC);
  const back = await decodeExport(blob);
  assert.deepEqual(back.meta, meta);
  assert.deepEqual(back.parts.get('machine'), machine);
  assert.deepEqual(decodeChunks(back.parts.get('chunks0'), 512, 4).map((c) => c.index), [1]);

  const reject = (b, re) => assert.rejects(decodeExport(new Blob([b])), re);
  await reject(new Uint8Array(0), /empty/);
  await reject(new TextEncoder().encode('PK\x03\x04 not a snapshot at all, a zip'), /not a wasm-vm snapshot export/);
  await reject(bytes.subarray(0, 10), /not a wasm-vm snapshot export/);
  const v2 = bytes.slice();
  new DataView(v2.buffer).setUint32(16, 2, true);
  await reject(v2, /export version 2: this page reads version 1/);
  await reject(bytes.subarray(0, 40), /truncated \(40 bytes\)/);
  await reject(bytes.subarray(0, 100), /truncated/);
  await reject(bytes.subarray(0, bytes.length - 100), /truncated \(\d+ of \d+ bytes\)/);
  await reject(new Uint8Array([...bytes, 1, 2]), /2 bytes too many/);
  const manifestLen = new DataView(bytes.buffer).getUint32(20, true);
  const badManifest = bytes.slice();
  badManifest[56 + 10] ^= 1;
  await reject(badManifest, /its manifest doesn't match its hash/);
  // A manifest that matches its hash but isn't JSON.
  const notJson = bytes.slice();
  notJson[56] = 0x7c;
  notJson.set(new Uint8Array(await crypto.subtle.digest('SHA-256', notJson.subarray(56, 56 + manifestLen))), 24);
  await reject(notJson, /manifest doesn't parse/);
  const flipped = bytes.slice();
  flipped[56 + manifestLen + 1000] ^= 1;
  await reject(flipped, /its machine doesn't match its hash/);
  const lastByte = bytes.slice();
  lastByte[lastByte.length - 1] ^= 0x80;
  await reject(lastByte, /its chunks0 doesn't match its hash/);
  const noChunks = await encodeExport(meta, [{ name: 'machine', data: [machine] }]);
  await assert.rejects(decodeExport(noChunks), /it has no chunks0/);
  const notSnapshot = await encodeExport({ id: '../x', disks: [] }, [{ name: 'machine', data: [machine] }]);
  await assert.rejects(decodeExport(notSnapshot), /isn't a snapshot's/);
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

console.log('snapshot.mjs: all passed');
