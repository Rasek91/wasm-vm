// Decompressing what a file or a server gave (raw deflate): a disk's chunks (disk.js), a snapshot's
// blocks and chunks (pack.js). Deflate makes up to 1032 bytes of one, so some MB can ask for some GB:
// the data goes in piece by piece, and no more is made once it's longer than it may be.

// The browser decompresses all it's given at once, however slowly it's read: this much at a time (so
// at most 16 MiB more than wanted).
const STEP = 16 << 10;

// `bytes` (an ArrayBuffer or a Uint8Array, not of shared memory) decompressed; throws (saying so) if
// that isn't `length` bytes or the data is damaged.
export async function inflate(bytes, length, what = 'the data') {
  const input = new Uint8Array(bytes.buffer ?? bytes, bytes.byteOffset ?? 0, bytes.byteLength);
  const out = new Uint8Array(length);
  const stream = new DecompressionStream('deflate-raw');
  const writer = stream.writable.getWriter();
  // Each piece waits until what the one before made is read. (Errors come out at the reader.)
  for (let at = 0; at < input.length; at += STEP) writer.write(input.subarray(at, at + STEP)).catch(() => {});
  writer.close().catch(() => {});
  const reader = stream.readable.getReader();
  let n = 0;
  for (;;) {
    let r;
    try {
      r = await reader.read();
    } catch {
      throw new Error(`${what} is damaged (it doesn't decompress)`);
    }
    if (r.done) break;
    if (r.value.length > length - n) {
      reader.cancel().catch(() => {});
      throw new Error(`${what} is damaged (more than ${length} bytes)`);
    }
    out.set(r.value, n);
    n += r.value.length;
  }
  if (n !== length) throw new Error(`${what} is damaged (${n} bytes, not ${length})`);
  return out;
}
