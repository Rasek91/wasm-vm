// What plays the guest's sound (web/sound-worklet.js RingReader) on a ring filled as the engine
// fills it (src/engine/dev/virtio/sound.zig), and the worker's end of it (web/sound.js SoundHost).
// Part of `zig build test`:
//   node test/node/sound.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { H, HEADER_BYTES, LATE, RING_FRAMES, RUNNING, RingReader, START } from '../../web/sound-worklet.js';
import { M } from '../../web/mic-worklet.js';
import { SoundHost, gainOf, savedVolume } from '../../web/sound.js';

const QUANTUM = 128;
const ADDRESS = 4096;
const MIC = 6144;

// The engine's side: frames that count up from 1 (left; right is their negative), so each one heard
// says which it is. `clock` moves the guest's clock on.
class Engine {
  constructor(from = 0) {
    const buffer = new SharedArrayBuffer(ADDRESS + HEADER_BYTES + 4 * RING_FRAMES);
    this.h = new Int32Array(buffer, ADDRESS, HEADER_BYTES / 4);
    this.samples = new Int16Array(buffer, ADDRESS + HEADER_BYTES, 2 * RING_FRAMES);
    this.h.fill(from, H.limit, H.pos + 1);
    this.h[H.read] = from;
    this.h[H.state] = RUNNING;
    this.count = 0;
    this.heard = [];
    this.reader = new RingReader(buffer, ADDRESS);
  }

  write(frames) {
    for (let i = 0; i < frames; i++) {
      const s = 2 * ((this.h[H.limit] + i) & (RING_FRAMES - 1));
      this.count++;
      this.samples[s] = value(this.count);
      this.samples[s + 1] = -value(this.count);
    }
    this.h[H.limit] += frames;
  }

  clock(frames) {
    this.h[H.pos] += frames;
  }

  // The browser asks for the next frames: how many weren't silence.
  play(times = 1) {
    let n = 0;
    for (let i = 0; i < times; i++) {
      const [left, right] = [new Float32Array(QUANTUM).fill(9), new Float32Array(QUANTUM).fill(9)];
      this.reader.read(left, right);
      for (let k = 0; k < QUANTUM; k++) {
        assert.equal(right[k], left[k] === 0 ? 0 : -left[k]);
        if (left[k] === 0) continue;
        this.heard.push(left[k] * 32768);
        n++;
      }
    }
    return n;
  }

  get(name) {
    return this.h[H[name]];
  }
}
const value = (count) => 1 + ((count - 1) % 30000);
const counts = (from, to) => Array.from({ length: to - from }, (_, i) => value(from + i + 1));

const tests = {
  'the ring is as the engine lays it out'() {
    const zig = readFileSync(new URL('../../src/engine/dev/virtio/sound.zig', import.meta.url), 'utf8');
    const ring = /pub const Ring = extern struct \{([\s\S]*?)\n    frames: /.exec(zig)[1];
    const fields = [...ring.matchAll(/^    ([a-z]+): u32 = /gm)].map((m) => m[1]);
    assert.deepEqual(fields, Object.keys(H));
    assert.deepEqual(Object.values(H), fields.map((_, i) => i));
    assert.match(zig, /pub const ring_frames = 16 << 10;/);
    assert.equal(RING_FRAMES, 16 << 10);
  },

  'a steady guest: every frame once, in order, also where the ring and the indexes wrap'() {
    for (const from of [0, RING_FRAMES - 100, 0x7fffff00, -200]) {
      const e = new Engine(from);
      e.write(3840);
      for (let i = 0; i < 1000; i++) {
        e.play(1);
        e.clock(QUANTUM);
        if (i % 4 === 3) e.write(4 * QUANTUM);
      }
      assert.deepEqual(e.heard, counts(0, 1000 * QUANTUM));
      assert.deepEqual([e.get('underruns'), e.get('skips'), e.get('starts'), e.get('playing')], [0, 0, 1, 1]);
      assert.equal(e.get('read'), e.get('pos'));
    }
  },

  'it begins with 30 ms in hand; a shorter sound is heard too, to its end, which is no underrun'() {
    const e = new Engine();
    e.write(START - 1);
    assert.equal(e.play(2), 0);
    e.write(1);
    assert.equal(e.play(1), QUANTUM);
    assert.equal(e.get('playing'), 1);

    const short = new Engine();
    short.write(300);
    short.clock(300);
    short.h[H.state] = 1;
    short.play(20);
    assert.deepEqual(short.heard, counts(0, 300));
    assert.deepEqual([short.get('underruns'), short.get('playing')], [0, 0]);
    // The guest had no more, though its stream goes on (the engine says so a little later).
    const dry = new Engine();
    dry.write(2000);
    dry.clock(1000);
    dry.play(20);
    dry.clock(1000);
    dry.h[H.dry]++;
    dry.write(2000);
    dry.play(1);
    assert.deepEqual(dry.heard, counts(0, 2000 + QUANTUM));
    assert.equal(dry.get('underruns'), 0);
  },

  'underrun: the engine comes too late: silence, then all the rest, and from then on that much later'() {
    const e = new Engine();
    e.write(2000);
    assert.equal(e.play(20), 2000);
    assert.equal(e.get('playing'), 0);
    // (A few frames aren't enough to go on.)
    e.clock(500);
    e.write(500);
    assert.equal(e.play(3), 0);
    e.write(1500);
    // (Nor does it begin before the guest's clock.)
    assert.equal(e.play(3), 0);
    e.clock(1500);
    e.play(10);
    assert.deepEqual(e.heard, counts(0, 2000 + 10 * QUANTUM));
    assert.deepEqual([e.get('underruns'), e.get('starts'), e.get('skips')], [1, 2, 0]);
  },

  'overrun: a page that couldn\'t play is where the guest is again, once, and doesn\'t play what is gone'() {
    const e = new Engine();
    e.write(3840);
    e.play(1);
    // The guest's clock went on for a second.
    for (let i = 0; i < 100; i++) {
      e.clock(480);
      e.write(480);
    }
    e.heard = [];
    e.play(1);
    assert.deepEqual(e.heard, counts(48000, 48000 + QUANTUM));
    assert.deepEqual([e.get('skips'), e.get('starts'), e.get('underruns')], [1, 2, 0]);
    // A little late (as far as the ring still has it) it only is that much later.
    e.clock(LATE - QUANTUM);
    e.play(1);
    assert.equal(e.get('skips'), 1);
    assert.deepEqual(e.heard, counts(48000, 48000 + 2 * QUANTUM));
    // The page comes when the guest has played for hours: no skip, it hadn't begun.
    const late = new Engine();
    late.clock(0x7ffffff0);
    late.h[H.limit] = late.h[H.pos];
    late.write(3840);
    late.play(1);
    assert.deepEqual(late.heard, counts(0, QUANTUM));
    assert.equal(late.get('skips'), 0);
  },

  'the guest stops and takes back what it hadn\'t played; the next sound follows'() {
    const e = new Engine();
    e.write(3840);
    e.play(10);
    e.clock(1000);
    e.h[H.limit] = e.h[H.pos]; // (280 frames less than the page played)
    e.h[H.state] = 0;
    assert.equal(e.play(10), 0);
    assert.equal(e.get('underruns'), 0);
    e.heard = [];
    e.count = 0;
    e.h[H.state] = RUNNING;
    e.write(3840);
    e.play(5);
    assert.deepEqual(e.heard, counts(0, 5 * QUANTUM));
  },

  'the worker: the page hears of a stream once, and the vCPU sleeps no longer than its next buffer'() {
    const memory = { buffer: new SharedArrayBuffer(8192) };
    const state = new Int32Array(memory.buffer, ADDRESS, 16);
    let next = -1;
    const said = [];
    const host = new SoundHost({ soundRing: () => ADDRESS, soundMic: () => MIC, soundPoll: () => next }, memory, (m) => said.push(m));
    assert.equal(host.begin(), MIC);
    host.poll();
    assert.deepEqual([host.playing, host.sleep(100)], [false, 100]);
    state[H.state] = RUNNING;
    next = 7.5;
    host.poll();
    host.poll();
    assert.deepEqual([host.playing, host.sleep(100), host.sleep(3)], [true, 7.5, 3]);
    state[H.state] = 0;
    next = -1;
    host.poll();
    Atomics.store(new Int32Array(memory.buffer, MIC, 16), M.state, RUNNING);
    host.poll();
    host.poll();
    assert.deepEqual(said, [{ type: 'sound', state: RUNNING, recording: 0 }, { type: 'sound', state: 0, recording: 0 }, { type: 'sound', state: 0, recording: RUNNING }]);
    assert.deepEqual([host.playing, host.sleep(100)], [false, 100]);
  },

  'the volume: kept for the next visit, whatever is stored there'() {
    const full = { volume: 100, muted: false };
    for (const bad of [null, '', '{', 'null', '7', '{"volume":101}', '{"volume":-1}', '{"volume":"50"}', '{"volume":null}']) assert.deepEqual(savedVolume(bad), full);
    assert.deepEqual(savedVolume('{"volume":40,"muted":true}'), { volume: 40, muted: true });
    assert.deepEqual([gainOf(full), gainOf({ volume: 50, muted: false }), gainOf({ volume: 50, muted: true })], [1, 0.25, 0]);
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
