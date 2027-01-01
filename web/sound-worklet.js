// The AudioWorklet that plays what the guest plays (sound.js starts it): it reads the ring in the
// machine's memory, which the engine fills (engine/dev/virtio/sound.zig `Ring`), 128 frames at a
// time on the browser's audio thread, whatever the page's own thread is doing.
//
// The engine writes `limit`, up to where there is something to play, and `pos`, where the guest's
// stream is by its clock; everything here counts in frames and wraps at 2^32. The reader begins with
// START frames in hand, never before the guest's clock (the engine adds frames as that goes on, some
// time at once), or with fewer if there are no more (a short sound). Out of them it is silent until
// it can begin again: from then on it is that much later, which is what it was short of. More than
// LATE behind the guest (the page couldn't play for a while) it skips to where the guest is.

// Indexes into the ring's header (32-bit words) and its size, as in sound.zig.
export const H = { limit: 0, pos: 1, state: 2, dry: 3, refused: 4, read: 5, playing: 6, starts: 7, underruns: 8, skips: 9 };
export const RUNNING = 2;
export const HEADER_BYTES = 64;
export const RING_FRAMES = 16384;
export const RATE = 48000;

export const START = 1440; // 30 ms
export const LATE = 4096; // 85 ms (the engine leaves that much in the ring behind `pos`)

export class RingReader {
  constructor(buffer, address) {
    this.header = new Int32Array(buffer, address, HEADER_BYTES / 4);
    this.samples = new Int16Array(buffer, address + HEADER_BYTES, 2 * RING_FRAMES);
    this.at = Atomics.load(this.header, H.read);
    this.playing = false;
    this.out = null; // ran out of frames in a stream that goes on: how often the guest had by then
  }

  // Fills both channels (Float32Arrays of the same length) with the next frames, or silence.
  read(left, right) {
    const h = this.header;
    const n = left.length;
    const limit = Atomics.load(h, H.limit);
    const pos = Atomics.load(h, H.pos);
    let fill = (limit - this.at) | 0;
    let lag = (pos - this.at) | 0;
    if (lag > LATE || lag < -RING_FRAMES || fill > RING_FRAMES) {
      // Too late, or lost: where the guest is, but with START in hand.
      this.at = (limit - Math.max(START, (limit - pos) | 0)) | 0;
      fill = (limit - this.at) | 0;
      lag = (pos - this.at) | 0;
      if (this.playing) {
        Atomics.add(h, H.skips, 1);
        Atomics.add(h, H.starts, 1);
      }
    } else if (fill < 0) {
      // (The guest took back what it hadn't played yet.)
      this.at = limit;
      fill = 0;
    }
    if (Atomics.load(h, H.state) !== RUNNING) this.out = null;
    if (!this.playing && fill > 0 && (limit === pos || (fill >= START && lag >= 0))) {
      this.playing = true;
      Atomics.add(h, H.starts, 1);
      // (The guest had more all the while: the engine came too late.)
      if (this.out === Atomics.load(h, H.dry)) Atomics.add(h, H.underruns, 1);
      this.out = null;
    }
    const m = this.playing ? Math.min(n, fill) : 0;
    for (let i = 0; i < m; i++) {
      const s = 2 * ((this.at + i) & (RING_FRAMES - 1));
      left[i] = this.samples[s] / 32768;
      right[i] = this.samples[s + 1] / 32768;
    }
    left.fill(0, m);
    right.fill(0, m);
    this.at = (this.at + m) | 0;
    if (this.playing && m < n) {
      this.playing = false;
      this.out = Atomics.load(h, H.dry);
    }
    Atomics.store(h, H.read, this.at);
    Atomics.store(h, H.playing, this.playing ? 1 : 0);
    return m;
  }
}

if (typeof registerProcessor === 'function') {
  registerProcessor('guest-sound', class extends AudioWorkletProcessor {
    constructor({ processorOptions: { buffer, address } }) {
      super();
      this.reader = new RingReader(buffer, address);
      // The machine is gone: let go of its memory.
      this.port.onmessage = () => (this.reader = null);
    }

    process(_, [[left, right]]) {
      if (!this.reader) return false;
      this.reader.read(left, right);
      return true;
    }
  });
}
