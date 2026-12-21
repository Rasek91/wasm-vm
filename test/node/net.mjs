// The guest network's worker end (web/net.js NetHost): a held packet is offered again only once its
// connection has room for it, and the packets of its stream after it wait their turn. The main
// thread's end (WispSocket): when it falls back to Wisp v1 while reconnecting, and what it says
// (diagnoseWisp, the event log) when the server refuses or is away. Part of
// `zig build test`:
//   node test/node/net.mjs
import assert from 'node:assert/strict';
import { logEntries } from '../../web/log.js';
import { diagnoseWisp, NetHost, shownUrl, WispSocket } from '../../web/net.js';

// A Wisp DATA packet for stream `id`.
function data(id, payload) {
  const p = new Uint8Array(5 + payload.length);
  p[0] = 2;
  new DataView(p.buffer).setUint32(1, id, true);
  p.set(payload, 5);
  return p;
}

const tests = {
  'a held packet waits for room in its connection, the packets behind it with it'() {
    const calls = [];
    let room = 0;
    let holding = true;
    const vm = {
      attachNet: () => {},
      netOpen: () => calls.push('open'),
      netClose: () => calls.push('close'),
      netInput(b) {
        calls.push(`in ${b[5]}`);
        return b[5] === 0xee && holding ? 'held' : 'accepted';
      },
      netRoom: () => room,
      netPoll: () => 0,
      netStats: () => ({}),
    };
    const posted = [];
    const host = new NetHost(vm, { resolver: '1.1.1.1', resolverPort: 53 }, (m) => posted.push(m.type));
    const message = (bytes) => host.handle({ type: 'net-message', bytes: bytes.buffer });
    host.handle({ type: 'net-open' });
    message(data(7, [1, 2]));
    message(data(7, [0xee, 0, 0, 0]));
    // Behind the held one: waits too; another stream doesn't.
    message(data(7, [3]));
    message(data(8, [4]));
    assert.deepEqual(calls, ['open', 'in 1', 'in 238', 'in 4']);
    assert.equal(host.stats().heldNow, 2);
    // No room yet: not offered again; then room for its 4 bytes: it and the one after it.
    host.poll();
    assert.deepEqual(calls.slice(4), []);
    room = 4;
    holding = false;
    host.poll();
    assert.deepEqual(calls.slice(4), ['in 238', 'in 3']);
    assert.equal(host.stats().heldNow, 0);
    assert.equal(host.stats().retries, 2);
    host.handle({ type: 'net-close' });
    assert.equal(calls.at(-1), 'close');
    assert.deepEqual(posted, []);
  },

  async 'reconnecting: v1 every other try after two failures, never once the server took v2'() {
    // A WebSocket that fails or opens as told; setTimeout runs the retries at once.
    const opened = [];
    let behave = 'fail';
    class FakeSocket {
      constructor(url, protocols) {
        this.url = url;
        this.protocol = '';
        opened.push(protocols.length ? `v2 ${url}` : `v1 ${url}`);
        queueMicrotask(() => {
          if (behave === 'open' && protocols.includes('wisp-v2')) {
            this.protocol = 'wisp-v2';
            this.onopen();
          } else this.onclose({ code: 1006 });
        });
      }
    }
    const realSocket = globalThis.WebSocket;
    const realTimeout = globalThis.setTimeout;
    globalThis.WebSocket = FakeSocket;
    const pending = [];
    globalThis.setTimeout = (f) => pending.push(f);
    const step = async () => {
      await new Promise((r) => realTimeout(r, 0));
      pending.shift()?.();
      await new Promise((r) => realTimeout(r, 0));
    };
    try {
      const w = new WispSocket({ url: 'ws://s/', token: 't0123456789abcdef' }, { deliver: () => {}, onStatus: () => {},
        diagnose: async () => ({ kind: 'unreachable', text: 'away' }) });
      for (let i = 0; i < 4; i++) await step();
      // A server that never answers: v2, v2, then v1 (token in the URL) every other time.
      assert.deepEqual(opened.slice(0, 5), ['v2 ws://s/', 'v2 ws://s/', 'v1 ws://s/?token=t0123456789abcdef', 'v2 ws://s/', 'v1 ws://s/?token=t0123456789abcdef']);
      // It comes up and takes v2; then it goes away for a while: v2 only from now on.
      behave = 'open';
      opened.length = 0;
      await step();
      assert.deepEqual(opened, ['v2 ws://s/']);
      assert.equal(w.v2, true);
      behave = 'fail';
      opened.length = 0;
      w.ws.onclose({ code: 1006 });
      for (let i = 0; i < 5; i++) await step();
      assert.ok(opened.length >= 4);
      assert.deepEqual(opened.filter((o) => o.startsWith('v1')), []);
      w.stopped = true;
    } finally {
      globalThis.WebSocket = realSocket;
      globalThis.setTimeout = realTimeout;
    }
  },
};

Object.assign(tests, {
  async 'why a WebSocket failed: the plain GET of the same URL, with the token'() {
    const seen = [];
    const answer = (status) => async (url, options) => {
      seen.push(`${options.mode ?? 'cors'} ${url}`);
      return { status };
    };
    const at = { origin: 'https://page.example' };
    assert.equal((await diagnoseWisp('ws://h:1/w/', 'tok0123456789abcd', { ...at, fetchImpl: answer(401) })).kind, 'token');
    assert.deepEqual(seen, ['cors http://h:1/w/?token=tok0123456789abcd']);
    assert.match((await diagnoseWisp('wss://h/', null, { ...at, fetchImpl: answer(401) })).text, /wants a token/);
    assert.match((await diagnoseWisp('wss://h/', 'x'.repeat(16), { ...at, fetchImpl: answer(401) })).text, /refused the token/);
    const origin = await diagnoseWisp('wss://h/', null, { ...at, fetchImpl: answer(403) });
    assert.equal(origin.kind, 'origin');
    assert.match(origin.text, /--origin https:\/\/page\.example/);
    assert.equal((await diagnoseWisp('wss://h/x', null, { ...at, fetchImpl: answer(404) })).kind, 'path');
    assert.equal((await diagnoseWisp('wss://h/', null, { ...at, fetchImpl: answer(426) })).kind, 'accepts');
    // Another server (its answer unreadable: the CORS fetch fails, the no-cors one doesn't), and none.
    const corsFails = async (url, options) => {
      if (options.mode !== 'no-cors') throw new TypeError('Failed to fetch');
      return { status: 0 };
    };
    assert.equal((await diagnoseWisp('wss://h/', null, { ...at, fetchImpl: corsFails })).kind, 'refused');
    const away = await diagnoseWisp('wss://h:9/', null, { ...at, fetchImpl: async () => { throw new TypeError('Failed to fetch'); } });
    assert.equal(away.kind, 'unreachable');
    assert.match(away.text, /can't reach the Wisp server at h:9 .*certificate/);
    assert.equal(shownUrl('wss://h/?a=1&token=secret&b=2'), 'wss://h/?a=1&token=...&b=2');
  },

  async 'a refusal: on the status and in the event log, once per reason, the token never'() {
    class FakeSocket {
      constructor() {
        queueMicrotask(() => this.onclose({ code: 1006 }));
      }
    }
    const realSocket = globalThis.WebSocket;
    const realTimeout = globalThis.setTimeout;
    globalThis.WebSocket = FakeSocket;
    const pending = [];
    globalThis.setTimeout = (f) => pending.push(f);
    const flush = () => new Promise((r) => realTimeout(r, 0));
    const statuses = [];
    let kind = 'token';
    try {
      const before = logEntries().length;
      const w = new WispSocket({ url: 'ws://s/?token=secret0123456789', token: null }, { deliver: () => {}, onStatus: (s) => statuses.push(s),
        diagnose: async () => (kind === 'token' ? { kind, text: 'the server refused the token (401): &token= is wrong' } : { kind, text: 'can\'t reach it' }) });
      for (let i = 0; i < 3; i++) {
        await flush();
        await flush();
        pending.shift()?.();
      }
      kind = 'unreachable';
      for (let i = 0; i < 2; i++) {
        await flush();
        await flush();
        pending.shift()?.();
      }
      await flush();
      await flush();
      w.stopped = true;
      const logged = logEntries().slice(before).filter((e) => e.source === 'wisp');
      // Connecting, then attempt 1 (token), 2 (again: a power of two), not 3; then the new reason (4).
      assert.deepEqual(logged.map((e) => `${e.level} ${e.text.replace(/;.*/, '')}`), [
        'info connecting to ws://s/?token=...',
        'error ws://s/?token=...: the server refused the token (401): &token= is wrong',
        'error ws://s/?token=...: the server refused the token (401): &token= is wrong',
        'error ws://s/?token=...: can\'t reach it',
      ]);
      assert.ok(logged.every((e) => !e.text.includes('secret0123456789')));
      assert.ok(statuses.some((s) => s.state === 'closed' && s.kind === 'token' && /refused the token/.test(s.error)));
      // While it tries again the last reason stays on the status.
      assert.ok(statuses.some((s) => s.state === 'connecting' && /refused the token/.test(s.error ?? '')));
    } finally {
      globalThis.WebSocket = realSocket;
      globalThis.setTimeout = realTimeout;
    }
  },
});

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
