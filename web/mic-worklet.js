// The AudioWorklet that writes what the visitor's microphone hears into the guest's sound card
// (mic.js starts it, once the visitor turned the microphone on): into the ring in the machine's
// memory from which the engine fills what the guest records into (engine/dev/virtio/sound.zig `Mic`),
// at the card's 48 kHz, whatever this computer's microphone has.
//
// It writes only while the guest records and the microphone is on. `on` in the ring is the writer's
// own number: the page takes it away (0) and then clears the ring, so the last thing a writer does is
// to look at it again, and to clear what it wrote if it isn't there any more.
import { HEADER_BYTES, RATE, RING_FRAMES, RUNNING } from './sound-worklet.js';

// Indexes into the ring's header (32-bit words), as in sound.zig. Its size, the ring's and the states
// are as the other ring's.
export const M = { state: 0, read: 1, starts: 2, gaps: 3, skips: 4, on: 5, write: 6 };

// The filter's half width in samples of the lower of the two rates, and how many positions between two
// samples of the microphone there are at most.
const WIDTH = 16;
const MAX_PHASES = 1024;

const gcd = (a, b) => (b ? gcd(b, a % b) : a);

// Samples at `rate` a second to samples at RATE, piece by piece: each one is a sum of those around it,
// weighted by a windowed sinc, which leaves out what one of the two rates can't have (it would be heard
// as other tones).
export class Resampler {
  constructor(rate) {
    const g = gcd(RATE, rate);
    // Each output is `step / phases` inputs after the one before.
    this.phases = RATE / g;
    this.step = rate / g;
    const cut = Math.min(1, RATE / rate) * (rate === RATE ? 1 : 0.94);
    this.half = rate === RATE ? 0 : Math.ceil(WIDTH / cut);
    this.taps = 2 * this.half + 1;
    this.tables = Math.min(this.phases, MAX_PHASES);
    this.weights = new Float32Array(this.tables * this.taps);
    for (let p = 0; p < this.tables; p++) {
      let sum = 0;
      for (let k = 0; k < this.taps; k++) {
        const x = k - this.half - p / this.tables;
        const sinc = x === 0 ? 1 : Math.sin(Math.PI * cut * x) / (Math.PI * cut * x);
        // (Blackman's window)
        const w = Math.PI * x / (this.half + 1);
        sum += this.weights[p * this.taps + k] = sinc * (0.42 + 0.5 * Math.cos(w) + 0.08 * Math.cos(2 * w));
      }
      for (let k = 0; k < this.taps; k++) this.weights[p * this.taps + k] /= sum;
    }
    this.past = [new Float32Array(this.taps - 1), new Float32Array(this.taps - 1)];
    this.out = [new Float32Array(0), new Float32Array(0)];
    this.reset();
  }

  // Silence before what comes next.
  reset() {
    for (const p of this.past) p.fill(0);
    this.at = 0; // the next output's first input, in `past` and what comes after it
    this.phase = 0;
  }

  // The next samples of both channels (Float32Arrays of the same length): returns how many there are for
  // it in `out`.
  push(left, right) {
    const { taps, weights, tables, phases, step } = this;
    const n = left.length;
    const room = Math.ceil((n + 1) * phases / step) + 1;
    if (this.out[0].length < room) this.out = [new Float32Array(room), new Float32Array(room)];
    if (this.input?.[0].length !== taps - 1 + n) this.input = [new Float32Array(taps - 1 + n), new Float32Array(taps - 1 + n)];
    let count = 0;
    let at = this.at;
    let phase = this.phase;
    for (const [c, from] of [left, right].entries()) {
      const input = this.input[c];
      const out = this.out[c];
      input.set(this.past[c]);
      input.set(from, taps - 1);
      [at, phase, count] = [this.at, this.phase, 0];
      for (; at < n; count++) {
        const w = (tables === phases ? phase : Math.floor(phase * tables / phases)) * taps;
        let sum = 0;
        for (let k = 0; k < taps; k++) sum += input[at + k] * weights[w + k];
        out[count] = sum;
        phase += step;
        at += Math.floor(phase / phases);
        phase %= phases;
      }
      this.past[c].set(input.subarray(n));
    }
    this.at = at - n;
    this.phase = phase;
    return count;
  }
}

export class MicWriter {
  // `rate`: of the samples it gets; `on`: its number (not 0).
  constructor(buffer, address, rate, on) {
    this.header = new Int32Array(buffer, address, HEADER_BYTES / 4);
    this.samples = new Int16Array(buffer, address + HEADER_BYTES, 2 * RING_FRAMES);
    this.resampler = new Resampler(rate);
    this.on = on;
    this.writing = false;
  }

  // The next samples, one channel (`right` undefined: it's on both) or two. Returns how many frames of it
  // the guest gets.
  write(left, right = left) {
    const h = this.header;
    if (Atomics.load(h, M.state) !== RUNNING || Atomics.load(h, M.on) !== this.on) {
      this.writing = false;
      return 0;
    }
    if (!this.writing) this.resampler.reset();
    this.writing = true;
    const n = this.resampler.push(left, right);
    const at = Atomics.load(h, M.write);
    const [l, r] = this.resampler.out;
    for (let i = 0; i < n; i++) this.put(at + i, l[i], r[i]);
    Atomics.store(h, M.write, (at + n) | 0);
    if (Atomics.load(h, M.on) === this.on) return n;
    for (let i = 0; i < n; i++) this.put(at + i, 0, 0);
    return 0;
  }

  put(at, left, right) {
    const s = 2 * (at & (RING_FRAMES - 1));
    this.samples[s] = Math.max(-32768, Math.min(32767, Math.round(left * 32768)));
    this.samples[s + 1] = Math.max(-32768, Math.min(32767, Math.round(right * 32768)));
  }
}

if (typeof registerProcessor === 'function') {
  registerProcessor('guest-microphone', class extends AudioWorkletProcessor {
    constructor({ processorOptions: { buffer, address, on } }) {
      super();
      this.writer = new MicWriter(buffer, address, sampleRate, on);
      // Turned off, or the machine is gone: let go of its memory.
      this.port.onmessage = () => (this.writer = null);
    }

    process([[left, right]]) {
      if (!this.writer) return false;
      // (No channel: the browser has nothing from the microphone yet.)
      if (left) this.writer.write(left, right);
      return true;
    }
  });
}
