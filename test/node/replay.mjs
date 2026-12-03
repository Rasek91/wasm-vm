// Check mode's input log (web/replay.js InputLog): recording the inputs from outside with the
// instruction count of the slice they reach the guest at, encoding the log, and replaying it at
// those counts with the live inputs dropped. Part of `zig build test`:
//   node test/node/replay.mjs
import assert from 'node:assert/strict';
import { InputLog, decodeLog, encodeLog } from '../../web/replay.js';

const tests = {
  'recording: inputs wait for the next slice and are logged with its count'() {
    const got = [];
    const log = new InputLog((e) => got.push(e));
    assert.deepEqual(log.due(0), []);
    log.add({ type: 'input', bytes: Uint8Array.of(104, 105) });
    log.add({ type: 'net-message', bytes: Uint8Array.of(2, 1, 0, 0, 0, 9).buffer });
    assert.equal(got.length, 0);
    const made = log.due(100_000);
    assert.deepEqual(made.map((e) => [e.type, e.insns]), [['input', 100_000], ['net-message', 100_000]]);
    assert.deepEqual(got, made);
    log.add({ type: 'display-input', device: 1, events: [[3, 0, 5]] });
    assert.equal(log.due(250_123)[0].insns, 250_123);
    assert.equal(log.replaying, false);
  },

  'a log survives JSON, bytes included'() {
    const big = new Uint8Array(100_000).map((_, i) => i * 7);
    const entries = [
      { type: 'net-open', protocol: 'wisp-v2', insns: 5 },
      { type: 'net-message', bytes: big.buffer, insns: 5 },
      { type: 'input', bytes: Uint8Array.of(0, 255, 10), insns: 9 },
      { type: 'display-resize', width: 640, height: 480, insns: 12 },
    ];
    const back = decodeLog(JSON.parse(JSON.stringify(encodeLog(entries))));
    assert.deepEqual(back.map((e) => e.insns), [5, 5, 9, 12]);
    assert.deepEqual(back[1].bytes, big);
    assert.deepEqual([...back[2].bytes], [0, 255, 10]);
    assert.equal(back[0].protocol, 'wisp-v2');
    assert.equal(back[3].width, 640);
    assert.throws(() => decodeLog({ version: 2, entries: [] }), /version/);
    assert.throws(() => decodeLog({ version: 1, entries: [{ type: 'input', insns: 9 }, { type: 'input', insns: 3 }] }), /damaged/);
  },

  'replaying: the logged inputs at their counts, the live ones dropped'() {
    const got = [];
    const entries = decodeLog(encodeLog([
      { type: 'input', bytes: Uint8Array.of(1), insns: 0 },
      { type: 'input', bytes: Uint8Array.of(2), insns: 300 },
      { type: 'net-close', insns: 300 },
      { type: 'input', bytes: Uint8Array.of(3), insns: 700 },
    ]));
    const log = new InputLog((e) => got.push(e), entries);
    assert.equal(log.replaying, true);
    log.add({ type: 'input', bytes: Uint8Array.of(9) });
    assert.equal(log.dropped, 1);
    for (const insns of [0, 100, 200, 300, 400]) assert.deepEqual(log.due(insns), []);
    assert.deepEqual(got.map((e) => [e.type, e.insns]), [['input', 0], ['input', 300], ['net-close', 300]]);
    assert.equal(log.left, 1);
    // A run that steps over an entry's count isn't the recorded one.
    assert.throws(() => log.due(701), /due at instruction 700, but the run is at 701/);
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
process.exit(failed > 0 ? 1 : 0);
