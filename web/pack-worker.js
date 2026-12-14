// One worker of snapshot.js's Pool: compresses and decompresses snapshot blocks (pack.js) straight
// between the shared memory and the block.
//   { type: 'init', memory, control, out }: the machine's memory; this worker's control words
//     (Int32Array on shared memory: [state, length], and the pool's signal at `signal`) and its
//     output buffer (Uint8Array on shared memory) for compressed blocks.
//   { type: 'deflate', pieces }: compresses the memory's pieces ([[address, length], ...]) as one
//     block into `out`, then sets [DONE, length] (or [FAILED, 0]) and wakes the pool's signal.
//     Answered through the shared words, not by message: vCPU 0's worker waits for them blocked
//     (a snapshot is taken with nothing else running there).
//   { type: 'copy', jobs: [{ block, pieces }, ...] }: copies the memory's pieces of these blocks
//     aside (the vCPUs go on once they're all copied), then sets [DONE, count] like 'deflate'.
//   { type: 'pack' }: compresses the blocks copied aside, one by one, answering each with
//     { type: 'packed', block, bytes (handed over) } or { type: 'packed', block, error } by message.
//   { type: 'drop' }: forgets the blocks copied aside (a snapshot that failed).
//   { type: 'inflate', id, pieces, data }: decompresses `data` into the pieces; answers
//     { id, error } by message.
//   { type: 'deflate-bytes', id, bytes }: compresses `bytes` (an export's data, no memory needed);
//     answers { type: 'deflated', id, bytes (handed over) } or { type: 'deflated', id, error }.
import { DONE, FAILED, deflate, inflate, piecesBytes } from './pack.js';

let memory = null;
let control = null;
let signal = null;
let out = null;
// The blocks copied aside: [{ block, bytes }], compressed by 'pack'.
let copied = [];

function gather(pieces) {
  const bytes = new Uint8Array(piecesBytes(pieces));
  let at = 0;
  for (const [addr, len] of pieces) {
    bytes.set(new Uint8Array(memory.buffer, addr, len), at);
    at += len;
  }
  return bytes;
}

function scatter(bytes, pieces) {
  let at = 0;
  for (const [addr, len] of pieces) {
    new Uint8Array(memory.buffer, addr, len).set(bytes.subarray(at, at + len));
    at += len;
  }
}

function answer(state, length) {
  Atomics.store(control, 1, length);
  Atomics.store(control, 0, state);
  Atomics.add(signal, 0, 1);
  Atomics.notify(signal, 0);
}

onmessage = async ({ data }) => {
  switch (data.type) {
    case 'init':
      ({ memory, control, signal, out } = data);
      postMessage({ type: 'ready' });
      break;
    case 'deflate':
      try {
        const packed = await deflate(gather(data.pieces));
        if (packed.length > out.length) throw new Error('a block grew past its buffer');
        out.set(packed);
        answer(DONE, packed.length);
      } catch (e) {
        console.error(`snapshot block: ${e.message}`);
        answer(FAILED, 0);
      }
      break;
    case 'copy':
      try {
        for (const { block, pieces } of data.jobs) copied.push({ block, bytes: gather(pieces) });
        answer(DONE, data.jobs.length);
      } catch (e) {
        console.error(`snapshot copy: ${e.message}`);
        copied = [];
        answer(FAILED, 0);
      }
      break;
    case 'pack':
      while (copied.length > 0) {
        const { block, bytes } = copied.shift();
        try {
          const packed = await deflate(bytes);
          postMessage({ type: 'packed', block, bytes: packed }, [packed.buffer]);
        } catch (e) {
          copied = [];
          postMessage({ type: 'packed', block, error: e.message });
        }
      }
      break;
    case 'drop':
      copied = [];
      break;
    case 'deflate-bytes':
      try {
        const packed = await deflate(data.bytes);
        postMessage({ type: 'deflated', id: data.id, bytes: packed }, [packed.buffer]);
      } catch (e) {
        postMessage({ type: 'deflated', id: data.id, error: e.message });
      }
      break;
    case 'inflate':
      try {
        scatter(await inflate(data.data, piecesBytes(data.pieces), data.what), data.pieces);
        postMessage({ type: 'inflated', id: data.id, error: null });
      } catch (e) {
        postMessage({ type: 'inflated', id: data.id, error: e.message });
      }
      break;
  }
};
