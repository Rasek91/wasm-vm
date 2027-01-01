// What writes the visitor's microphone into the ring the guest records from (web/mic-worklet.js,
// src/engine/dev/virtio/sound.zig `Mic`): the samples at the card's rate, and nothing once it's off. And
// the page's part (web/mic.js): when the browser is asked, and what ends it.
// Part of `zig build test`:
//   node test/node/mic.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { M, MicWriter, Resampler } from '../../web/mic-worklet.js';
import { Mic, refusal, whose } from '../../web/mic.js';
import { HEADER_BYTES, RATE, RING_FRAMES, RUNNING } from '../../web/sound-worklet.js';

const QUANTUM = 128;
const ADDRESS = 4096;
const RATES = [48000, 44100, 96000, 88200, 32000, 22050, 16000, 8000, 192000, 47999];

const sine = (hz, rate, n, from = 0) => Float32Array.from({ length: n }, (_, i) => 0.5 * Math.sin(2 * Math.PI * hz * (from + i) / rate));

// A second of `hz` at `rate`, in the pieces the browser gives it.
function resampled(hz, rate, seconds = 1) {
  const r = new Resampler(rate);
  const out = [];
  for (let at = 0; at < rate * seconds; at += QUANTUM) {
    const piece = sine(hz, rate, QUANTUM, at);
    const n = r.push(piece, piece.map((s) => -s));
    for (let i = 0; i < n; i++) assert.ok(r.out[1][i] + r.out[0][i] === 0);
    out.push(...r.out[0].slice(0, n));
  }
  return out;
}

// How loud `hz` is in `samples` (at RATE), and how loud everything else is together.
function tone(samples, hz) {
  let [s, c] = [0, 0];
  const w = 2 * Math.PI * hz / RATE;
  samples.forEach((v, i) => {
    s += v * Math.sin(w * i);
    c += v * Math.cos(w * i);
  });
  [s, c] = [2 * s / samples.length, 2 * c / samples.length];
  const rest = samples.reduce((sum, v, i) => sum + (v - s * Math.sin(w * i) - c * Math.cos(w * i)) ** 2, 0);
  return { level: Math.hypot(s, c), noise: Math.sqrt(2 * rest / samples.length) };
}

function ring() {
  const buffer = new SharedArrayBuffer(ADDRESS + HEADER_BYTES + 4 * RING_FRAMES);
  const h = new Int32Array(buffer, ADDRESS, HEADER_BYTES / 4);
  return { buffer, h, samples: new Int16Array(buffer, ADDRESS + HEADER_BYTES, 2 * RING_FRAMES) };
}

// The browser around mic.js: what the visitor sees and what the page asked for. `answer()` is what
// getUserMedia gives.
function page({ owners = [''] } = {}) {
  const at = { asked: 0, tracks: [], contexts: [], nodes: [], toasts: [], log: [], questions: [], dismissed: [], ...ring() };
  const element = () => ({ hidden: true, textContent: '', title: '', dataset: {}, classList: { toggle() {} }, attributes: {}, setAttribute(k, v) { this.attributes[k] = v; } });
  at.button = element();
  const who = element();
  const yes = element();
  const closed = [];
  const dialog = { open: false, returnValue: '', querySelector: (q) => (q.startsWith('button') ? yes : who),
    addEventListener: (_, f) => closed.push(f),
    showModal() {
      this.open = true;
      at.questions.push(who.textContent);
    },
    close(value) {
      Object.assign(this, { open: false, returnValue: value });
      for (const f of closed.splice(0)) f();
    } };
  at.dialog = dialog;
  at.answer = async () => at.stream();
  at.stream = () => {
    const track = { readyState: 'live', stop() { this.readyState = 'ended'; } };
    at.tracks.push(track);
    return { getTracks: () => [track], getAudioTracks: () => [track] };
  };
  Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { mediaDevices: { getUserMedia: (c) => {
    at.asked++;
    assert.deepEqual(c, { audio: true });
    return at.answer();
  } } } });
  globalThis.AudioContext = class {
    constructor() {
      this.audioWorklet = { addModule: async () => {} };
      this.state = 'running';
      at.contexts.push(this);
    }

    async resume() {}

    async close() {
      this.state = 'closed';
    }
  };
  globalThis.MediaStreamAudioSourceNode = class {
    connect() {}

    disconnect() {}
  };
  globalThis.AudioWorkletNode = class {
    constructor(_, name, { processorOptions: { buffer, address, on } }) {
      assert.equal(name, 'guest-microphone');
      this.writer = new MicWriter(buffer, address, RATE, on);
      this.port = { postMessage: () => (this.writer = null) };
      at.nodes.push(this);
    }

    connect() {}

    disconnect() {}
  };
  at.mic = new Mic({ button: at.button, dialog }, { toast: (level, title, text, actions) => {
    at.toasts.push({ title, text, actions });
    return () => at.dismissed.push(title);
  }, log: (level, text) => at.log.push(text), owners: () => owners });
  at.click = async () => {
    at.button.onclick();
    for (let i = 0; i < 20; i++) await null;
  };
  at.live = () => at.tracks.filter((t) => t.readyState === 'live').length;
  return at;
}

const tests = {
  'the ring is as the engine lays it out'() {
    const zig = readFileSync(new URL('../../src/engine/dev/virtio/sound.zig', import.meta.url), 'utf8');
    const layout = /pub const Mic = extern struct \{([\s\S]*?)\n    frames: /.exec(zig)[1];
    const fields = [...layout.matchAll(/^    ([a-z]+): u32 = /gm)].map((m) => m[1]);
    assert.deepEqual(fields, Object.keys(M));
    assert.deepEqual(Object.values(M), fields.map((_, i) => i));
  },

  'resampling: as many samples as the time takes, the tone as it was and nothing beside it'() {
    for (const rate of RATES) {
      const out = resampled(1000, rate);
      assert.ok(Math.abs(out.length - RATE) <= Math.ceil(QUANTUM * RATE / rate), `${rate}: ${out.length} samples a second`);
      // (Not the start, which comes out of silence.)
      const { level, noise } = tone(out.slice(2400, 2400 + 43200), 1000);
      assert.ok(Math.abs(level - 0.5) < 0.005, `${rate}: the tone's level ${level}`);
      assert.ok(noise < 0.0015, `${rate}: noise ${noise}`);
    }
    // The card's own rate: every sample as it is.
    assert.deepEqual(resampled(1000, RATE).slice(0, 1000), [...sine(1000, RATE, 1000)]);
  },

  'resampling: the pieces don\'t show, and the speed is right over a long time'() {
    const whole = new Resampler(44100);
    const n = whole.push(sine(440, 44100, 4410), sine(440, 44100, 4410));
    const pieces = resampled(440, 44100, 0.2);
    assert.deepEqual([...whole.out[0].slice(0, n - 1)], pieces.slice(0, n - 1));
    for (const rate of [44100, 47999]) {
      const r = new Resampler(rate);
      const piece = new Float32Array(QUANTUM);
      let count = 0;
      for (let i = 0; i < 20_000; i++) count += r.push(piece, piece);
      assert.ok(Math.abs(count - 20_000 * QUANTUM * RATE / rate) <= 2, `${rate}: ${count}`);
    }
  },

  'resampling: what 48 kHz can\'t have isn\'t heard as another tone'() {
    for (const [hz, rate] of [[30_000, 96000], [40_000, 96000], [60_000, 192000]]) {
      const { noise } = tone(resampled(hz, rate).slice(2400), 1000);
      assert.ok(noise < 0.002, `${hz} Hz at ${rate}: ${noise}`);
    }
  },

  'the writer: only while the guest records and it\'s on, both channels, no louder than there is'() {
    const { buffer, h, samples } = ring();
    h[M.write] = h[M.read] = 0x7fffffc0; // (wraps, in the index and the ring)
    const w = new MicWriter(buffer, ADDRESS, RATE, 7);
    const said = new Float32Array(QUANTUM).fill(0.5);
    for (const [state, on] of [[0, 7], [1, 7], [RUNNING, 0], [RUNNING, 6]]) {
      h[M.state] = state;
      h[M.on] = on;
      assert.equal(w.write(said), 0);
    }
    assert.ok(samples.every((s) => s === 0));
    h[M.on] = 7;
    assert.equal(w.write(said), QUANTUM);
    assert.equal(h[M.write], (0x7fffffc0 + QUANTUM) | 0);
    w.write(said.fill(2), new Float32Array(QUANTUM).fill(-2));
    w.write(said.fill(NaN));
    const at = (i) => [samples[2 * ((0x7fffffc0 + i) & (RING_FRAMES - 1))], samples[2 * ((0x7fffffc0 + i) & (RING_FRAMES - 1)) + 1]];
    assert.deepEqual([at(0), at(QUANTUM - 1), at(QUANTUM), at(2 * QUANTUM)], [[16384, 16384], [16384, 16384], [32767, -32768], [0, 0]]);
  },

  'the writer: turned off while it writes, it leaves nothing'() {
    const { buffer, h, samples } = ring();
    h[M.state] = RUNNING;
    h[M.on] = 1;
    const w = new MicWriter(buffer, ADDRESS, RATE, 1);
    // (The page is at it in the middle: `on` away, the ring cleared.)
    const put = w.put;
    let n = 0;
    w.put = (...args) => {
      if (++n === 50) {
        h[M.on] = 0;
        samples.fill(0);
      }
      put.apply(w, args);
    };
    assert.equal(w.write(new Float32Array(QUANTUM).fill(0.5)), 0);
    assert.ok(samples.every((s) => s === 0));
  },

  async 'the page: nothing asks the browser but the visitor\'s click; off stops the track and clears the ring'() {
    const p = page();
    const { mic, button } = p;
    mic.attach(p, ADDRESS);
    assert.equal(button.hidden, true);
    mic.changed(1);
    mic.changed(RUNNING);
    mic.changed(0);
    mic.changed(RUNNING);
    p.h[M.state] = RUNNING;
    assert.deepEqual([p.asked, p.toasts.length, button.hidden, button.textContent, button.attributes['aria-pressed']], [0, 1, false, 'Mic', 'false']);
    await p.click();
    assert.deepEqual([p.asked, p.live(), mic.on, button.textContent, button.dataset.icon, button.attributes['aria-pressed']], [1, 1, true, 'Mic on', 'mic', 'true']);
    assert.deepEqual(p.dismissed, ['The guest records silence']);
    p.nodes[0].writer.write(new Float32Array(QUANTUM).fill(0.5));
    assert.equal(mic.stats().loud, 2 * QUANTUM);
    await p.click();
    assert.deepEqual([p.asked, p.live(), mic.on, button.textContent, mic.stats().loud, p.h[M.on], p.contexts[0].state], [1, 0, false, 'Mic', 0, 0, 'closed']);
    assert.equal(p.nodes[0].writer, null);
    assert.equal(p.questions.length, 0);
    assert.deepEqual(p.log, ['the microphone is on', 'the microphone is off']);
  },

  async 'the page: on over a reboot, off at a pause, a power off and a machine that can\'t record'() {
    const p = page();
    const { mic } = p;
    mic.attach(p, ADDRESS);
    mic.usable();
    await p.click();
    mic.detach();
    assert.deepEqual([p.live(), p.h[M.on]], [1, 0]);
    const next = ring();
    mic.attach(next, ADDRESS);
    assert.deepEqual([p.asked, mic.on, p.nodes.length], [1, true, 2]);
    assert.notEqual(next.h[M.on], 0);
    mic.pausing();
    assert.deepEqual([p.live(), mic.on, next.h[M.on]], [0, false, 0]);
    await p.click();
    assert.deepEqual([p.asked, p.toasts.at(-1).title], [1, 'The machine is paused']);
    mic.goesOn();
    // (The notice's button is the visitor's click as well.)
    const [[label, run]] = p.toasts.at(-1).actions;
    assert.equal(label, 'Turn on');
    await run();
    assert.deepEqual([p.asked, p.live()], [2, 1]);
    mic.ended();
    assert.deepEqual([p.live(), p.button.hidden], [0, true]);
    // A pause without it says nothing.
    const said = p.toasts.length;
    mic.attach(ring(), ADDRESS);
    mic.pausing();
    mic.goesOn();
    assert.equal(p.toasts.length, said);
    mic.usable();
    await p.click();
    mic.detach();
    mic.attach(ring(), 0);
    assert.deepEqual([p.live(), mic.on, p.button.hidden], [0, false, true]);
  },

  async 'the page: the browser\'s refusals, a device that goes, and a click or a pause before the answer'() {
    const p = page();
    const { mic } = p;
    mic.attach(p, ADDRESS);
    for (const [name, text] of [['NotAllowedError', /Allow the microphone/], ['NotFoundError', /has none/], ['NotReadableError', /another program/], ['OddError', /says: odd/]]) {
      p.answer = async () => {
        throw Object.assign(new Error('odd'), { name });
      };
      await p.click();
      assert.match(p.toasts.at(-1).text, text);
      assert.deepEqual([mic.on, p.contexts.at(-1).state], [false, 'closed']);
    }
    p.answer = async () => p.stream();
    await p.click();
    p.tracks.at(-1).onended();
    assert.deepEqual([mic.on, p.toasts.at(-1).title], [false, 'The microphone is off']);
    for (const meanwhile of [() => p.click(), () => mic.pausing(), () => mic.ended()]) {
      mic.attach(p, ADDRESS);
      let give;
      p.answer = () => new Promise((resolve) => (give = resolve));
      await p.click();
      await meanwhile();
      give(p.stream());
      for (let i = 0; i < 20; i++) await null;
      assert.deepEqual([mic.on, p.live(), p.contexts.at(-1).state], [false, 0, 'closed']);
      mic.goesOn();
    }
  },

  async 'the page: another\'s machine is asked about first, by name, and once'() {
    const p = page({ owners: ['https://images.example', 'oci ghcr.io/a/b', '', 'file'] });
    const { mic, dialog } = p;
    mic.attach(p, ADDRESS);
    await p.click();
    assert.deepEqual([p.asked, p.questions], [0, ['https://images.example, the container image ghcr.io/a/b, a file opened in this browser']]);
    dialog.close('');
    for (let i = 0; i < 20; i++) await null;
    assert.deepEqual([p.asked, mic.on, mic.asking], [0, false, null]);
    await p.click();
    dialog.close('on');
    for (let i = 0; i < 20; i++) await null;
    assert.deepEqual([p.asked, mic.on, p.questions.length], [1, true, 2]);
    await p.click();
    await p.click();
    assert.deepEqual([p.asked, mic.on, p.questions.length], [2, true, 2]);
    // (The machine is paused under the question: it's over.)
    await p.click();
    mic.answered = null;
    await p.click();
    mic.pausing();
    for (let i = 0; i < 20; i++) await null;
    assert.deepEqual([p.asked, mic.on, dialog.open], [2, false, false]);
  },

  'whose a machine is, and what a refusal means'() {
    assert.equal(whose(['', '']), '');
    assert.equal(whose(['https://a.example', 'https://a.example', '']), 'https://a.example');
    assert.match(refusal(undefined), /undefined/);
  },
};

let failed = 0;
for (const [name, test] of Object.entries(tests)) {
  try {
    await test();
    console.log(`ok   ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${name}\n${e.stack}`);
  }
}
console.log(`${Object.keys(tests).length - failed} of ${Object.keys(tests).length} passed`);
process.exit(failed ? 1 : 0);
