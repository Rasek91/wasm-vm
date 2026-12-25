// The guest network's worker end (web/net.js NetHost): a held packet is offered again only once its
// connection has room for it, and the packets of its stream after it wait their turn. The main
// thread's end (WispSocket): when it falls back to Wisp v1 while reconnecting, and what it says
// (diagnoseWisp, the event log) when the server refuses or is away. The token never in a URL:
// not on the WebSocket's nor on diagnoseWisp's, and an old link's taken out of the page's. Floods of
// datagrams either way (web/datagrams.js). The page's connections into the guest (web/inbound.js),
// and those that come in on the server's ports (web/forward.js). Part of `zig build test`:
//   node test/node/net.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { logEntries } from '../../web/log.js';
import { AUTHKEY_SESSION, controlUrlOf, keepTailscaleKey, tailscaleKey } from '../../web/tailnet.js';
import { diagnoseWisp, keepWispToken, netOptions, NetHost, shownUrl, splitWispUrl, WISP_SESSION, WispSocket, wispToken } from '../../web/net.js';
import '../../web/secrets.js';
import { keepSecrets, problem, settingsOf, settingsUrl } from '../../web/settings.js';
import { Inbound } from '../../web/inbound.js';
import { keepLinkSecrets, linkSecrets } from '../../web/trust.js';
import { parseForwards, WispPorts } from '../../web/forward.js';

// A Storage for sessionStorage and localStorage.
class MemoryStorage {
  constructor() {
    this.map = new Map();
  }

  getItem(k) {
    return this.map.has(k) ? this.map.get(k) : null;
  }

  setItem(k, v) {
    this.map.set(k, String(v));
  }

  removeItem(k) {
    this.map.delete(k);
  }
}

// What console.html's secrets.js does on a page at `url`: the page's URL after it, or the URL left as
// it was if the tab can't keep them.
function load(url, session, type = 'navigate') {
  const names = ['location', 'history', 'sessionStorage', 'performance'];
  const before = names.map((n) => Object.getOwnPropertyDescriptor(globalThis, n));
  const page = new URL(url);
  const values = { location: page, history: { replaceState: (_, __, to) => (page.href = new URL(to, page).href) }, sessionStorage: session,
    performance: { getEntriesByType: () => [{ type }] } };
  for (const n of names) Object.defineProperty(globalThis, n, { configurable: true, writable: true, value: values[n] });
  try {
    new Function(SECRETS)();
    return page.href;
  } finally {
    names.forEach((n, i) => (before[i] ? Object.defineProperty(globalThis, n, before[i]) : delete globalThis[n]));
  }
}
const SECRETS = readFileSync(new URL('../../web/secrets.js', import.meta.url), 'utf8');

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

  'taken: how many messages it handled, every 32 or 64 KiB, from the connection\'s start; only if asked'() {
    const vm = { attachNet: () => {}, netOpen: () => {}, netClose: () => {}, netInput: () => 'accepted', netRoom: () => 0, netPoll: () => 0, netStats: () => ({}) };
    let posted = [];
    const options = { resolver: '100.100.100.100', resolverPort: 53 };
    const host = new NetHost(vm, { ...options, taken: true }, (m) => posted.push(m));
    const messages = (n, size) => {
      for (let i = 0; i < n; i++) host.handle({ type: 'net-message', bytes: data(1, new Uint8Array(size)).buffer });
    };
    host.handle({ type: 'net-open' });
    messages(31, 1);
    assert.deepEqual(posted, []);
    messages(33, 0);
    assert.deepEqual(posted, [{ type: 'net-taken', packets: 32 }, { type: 'net-taken', packets: 64 }]);
    messages(3, 30000);
    assert.deepEqual(posted.at(-1), { type: 'net-taken', packets: 67 });
    host.handle({ type: 'net-close' });
    host.handle({ type: 'net-open' });
    posted = [];
    messages(32, 1);
    assert.deepEqual(posted, [{ type: 'net-taken', packets: 32 }]);
    const without = new NetHost(vm, options, (m) => posted.push(m));
    for (let i = 0; i < 64; i++) without.handle({ type: 'net-message', bytes: data(1, [1]).buffer });
    assert.equal(posted.length, 1);
  },

  async 'reconnecting: v1 every other try after two failures (never with a token), never once the server took v2'() {
    // A WebSocket that fails or opens as told; setTimeout runs the retries at once.
    const opened = [];
    const offered = [];
    let behave = 'fail';
    class FakeSocket {
      constructor(url, protocols) {
        this.url = url;
        this.protocol = '';
        opened.push(protocols.length ? `v2 ${url}` : `v1 ${url}`);
        offered.push(protocols);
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
      // With a token, a server that never answers: v2 every time, the token as a subprotocol only.
      const t = new WispSocket({ url: 'ws://s/', token: 't0123456789abcdef' }, { deliver: () => {}, onStatus: () => {},
        diagnose: async () => ({ kind: 'unreachable', text: 'away' }) });
      for (let i = 0; i < 4; i++) await step();
      assert.deepEqual(opened.slice(0, 5), ['v2 ws://s/', 'v2 ws://s/', 'v2 ws://s/', 'v2 ws://s/', 'v2 ws://s/']);
      assert.ok(offered.every((p) => p.join() === 'wisp-v2,wisp-token.t0123456789abcdef'));
      t.stopped = true;
      await step();
      pending.length = 0;
      opened.length = 0;
      // Without one: v2, v2, then v1 every other time.
      const w = new WispSocket({ url: 'ws://s/', token: null }, { deliver: () => {}, onStatus: () => {},
        diagnose: async () => ({ kind: 'unreachable', text: 'away' }) });
      for (let i = 0; i < 4; i++) await step();
      assert.deepEqual(opened.slice(0, 5), ['v2 ws://s/', 'v2 ws://s/', 'v1 ws://s/', 'v2 ws://s/', 'v1 ws://s/']);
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
  async 'why a WebSocket failed: the plain GET of the same URL, then with the token as Authorization'() {
    const seen = [];
    const answer = (status, withToken = status) => async (url, options) => {
      const auth = options.headers?.Authorization;
      seen.push(`${options.mode ?? 'cors'} ${url}${auth ? ` ${auth}` : ''}`);
      return { status: auth ? withToken : status };
    };
    const at = { origin: 'https://page.example' };
    assert.equal((await diagnoseWisp('ws://h:1/w/', 'tok0123456789abcd', { ...at, fetchImpl: answer(401) })).kind, 'token');
    assert.deepEqual(seen, ['cors http://h:1/w/', 'cors http://h:1/w/ Bearer tok0123456789abcd']);
    // (A ?token= in the URL never goes: netOptions takes it out, and so does this.)
    seen.length = 0;
    await diagnoseWisp('ws://h:1/w/?a=1&token=tok0123456789abcd', 'tok0123456789abcd', { ...at, fetchImpl: answer(401, 426) });
    assert.deepEqual(seen, ['cors http://h:1/w/?a=1', 'cors http://h:1/w/?a=1 Bearer tok0123456789abcd']);
    assert.match((await diagnoseWisp('wss://h/', null, { ...at, fetchImpl: answer(401) })).text, /wants a token/);
    assert.match((await diagnoseWisp('wss://h/', 'x'.repeat(16), { ...at, fetchImpl: answer(401) })).text, /refused the token/);
    assert.equal((await diagnoseWisp('wss://h/', 'x'.repeat(16), { ...at, fetchImpl: answer(401, 426) })).kind, 'accepts');
    // A server that wants none: asked once, without it.
    seen.length = 0;
    assert.equal((await diagnoseWisp('wss://h/', 'x'.repeat(16), { ...at, fetchImpl: answer(426) })).kind, 'accepts');
    assert.equal(seen.length, 1);
    // A server from before the preflight (the request with the header fails): it says so.
    const old = await diagnoseWisp('wss://h/', 'x'.repeat(16), { ...at, fetchImpl: async (url, options) => {
      if (options.headers) throw new TypeError('Failed to fetch');
      return { status: 401 };
    } });
    assert.equal(old.kind, 'token');
    assert.match(old.text, /older than this page/);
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
        diagnose: async () => (kind === 'token' ? { kind, text: 'the server refused the token (401): the Wisp token in Settings is wrong' } : { kind, text: 'can\'t reach it' }) });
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
        'error ws://s/?token=...: the server refused the token (401): the Wisp token in Settings is wrong',
        'error ws://s/?token=...: the server refused the token (401): the Wisp token in Settings is wrong',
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

Object.assign(tests, {
  async 'a link\'s secrets are the link\'s until it is accepted, and only for its URL'() {
    const session = new MemoryStorage();
    keepWispToken('wss://mine/', 'mytoken', session);
    keepTailscaleKey('', 'mykey', session);
    const mine = () => [wispToken('wss://mine/', { session }), tailscaleKey('', session)];
    const link = 'https://page.example/console.html?image=x/#wisp=wss://mine/&token=planted&authkey=planted key';
    const at = load(link, session);
    assert.equal(at, 'https://page.example/console.html?image=x/#wisp=wss://mine/');
    assert.deepEqual(mine(), ['mytoken', 'mykey']);
    assert.deepEqual(linkSecrets(`${at}&share=pick`, session), {});
    const { href, ...secrets } = linkSecrets(at, session);
    assert.deepEqual([href, secrets], [at, { wisp: { url: 'wss://mine/', token: 'planted' }, tailscale: { key: 'planted key', controlURL: '' } }]);
    // Loaded again (the service worker's reload): still there. Another visit to that URL: gone.
    load(at, session, 'reload');
    assert.equal(linkSecrets(at, session).wisp.token, 'planted');
    load(at, session);
    assert.deepEqual(linkSecrets(at, session), {});
    assert.deepEqual(mine(), ['mytoken', 'mykey']);
    // Accepted: where the network reads them.
    load(link, session);
    keepLinkSecrets(linkSecrets(at, session), session);
    assert.deepEqual(mine(), ['planted', 'planted key']);
    assert.deepEqual(linkSecrets(at, session), {});
    // Dropped, as for the start page's own secrets.
    load(link, session);
    keepLinkSecrets(null, session);
    assert.deepEqual(linkSecrets(at, session), {});
    const full = { getItem: () => null, setItem: () => {
      throw new Error('QuotaExceededError');
    }, removeItem: () => {} };
    assert.equal(load(link, full), new URL(link).href);
  },

  async 'the secrets out of URLs: a Wisp URL\'s ?token=, an old link\'s &token= and &authkey=, the token kept per server'() {
    assert.deepEqual(splitWispUrl('wss://h/w/'), { url: 'wss://h/w/', token: null });
    assert.deepEqual(splitWispUrl('wss://h/w/?token=a%2Bb'), { url: 'wss://h/w/', token: 'a+b' });
    assert.deepEqual(splitWispUrl('wss://h/?x=1&TOKEN=t&y=2'), { url: 'wss://h/?x=1&y=2', token: 't' });
    assert.deepEqual(splitWispUrl('wss://h/?tokens=1'), { url: 'wss://h/?tokens=1', token: null });
    const session = new MemoryStorage();
    const local = new MemoryStorage();
    // An old link (secrets.js): the token, for that server; the rest of the fragment as it was.
    const take = globalThis.vmTakeSecrets;
    assert.deepEqual(take('#wisp=ws://127.0.0.1:8081/&token=secret0123456789ab&dns=9.9.9.9&share=opfs:x'),
      { rest: 'wisp=ws://127.0.0.1:8081/&dns=9.9.9.9&share=opfs:x', wisp: { url: 'ws://127.0.0.1:8081/', token: 'secret0123456789ab' } });
    assert.deepEqual(take('#wisp=ws%3A%2F%2Fh%2F%3Ftoken%3Dsecret0123456789ab&display=1'),
      { rest: 'wisp=ws://h/&display=1', wisp: { url: 'ws://h/', token: 'secret0123456789ab' } });
    assert.equal(take('#wisp=ws%3A%2F%2Fh%2F%3Fa%3D1%26token%3Dsecret0123456789ab').rest, 'wisp=ws://h/?a%3D1');
    assert.equal(take('#wisp=ws://h/&dns=9.9.9.9'), null);
    assert.equal(take(''), null);
    assert.deepEqual(take('#display=1&token=x'), { rest: 'display=1' });
    // And a Tailscale auth key.
    assert.deepEqual(take('#net=tailscale&authkey=tskey-auth-k0123-abcdef&hostname=n'),
      { rest: 'net=tailscale&hostname=n', tailscale: { key: 'tskey-auth-k0123-abcdef', controlURL: '' } });
    assert.deepEqual(take('#net=tailscale&controlurl=https%3A%2F%2Fhs.example&authkey=hskey'),
      { rest: 'net=tailscale&controlurl=https%3A%2F%2Fhs.example', tailscale: { key: 'hskey', controlURL: 'https://hs.example' } });
    // (A tab that can't keep them: the URL keeps them.)
    assert.equal(netOptions('#wisp=ws://h/&token=secret0123456789ab').token, 'secret0123456789ab');
    // The token kept: this tab's for its server, else the remembered one for its server, else none.
    keepWispToken('ws://a/', 'tabtoken0123456789', session);
    local.setItem('wasm-vm-settings', JSON.stringify({ wisp: { url: 'ws://b/', token: 'stored0123456789ab' } }));
    assert.equal(wispToken('ws://a/', { session, local }), 'tabtoken0123456789');
    assert.equal(wispToken('ws://b/', { session, local }), 'stored0123456789ab');
    assert.equal(wispToken('ws://c/', { session, local }), '');
    // netOptions: the URL without it, the token from the old fragment, else what's kept.
    const real = { s: globalThis.sessionStorage, l: globalThis.localStorage };
    try {
      globalThis.sessionStorage = session;
      globalThis.localStorage = local;
      assert.deepEqual([netOptions('#wisp=ws://a/').url, netOptions('#wisp=ws://a/').token], ['ws://a/', 'tabtoken0123456789']);
      assert.deepEqual([netOptions('#wisp=ws://b/').url, netOptions('#wisp=ws://b/').token], ['ws://b/', 'stored0123456789ab']);
      assert.equal(netOptions('#wisp=ws://c/').token, null);
      const q = netOptions('#wisp=ws%3A%2F%2Fc%2F%3Ftoken%3Dq0123456789abcdef');
      assert.deepEqual([q.url, q.token], ['ws://c/', 'q0123456789abcdef']);
      assert.equal(netOptions('#wisp=ws://c/&token=old0123456789abcd').token, 'old0123456789abcd');
    } finally {
      globalThis.sessionStorage = real.s;
      globalThis.localStorage = real.l;
    }
  },
});

Object.assign(tests, {
  'the Tailscale auth key: for its coordination server only, as the console, Settings and an old link keep it'() {
    const session = new MemoryStorage();
    const real = globalThis.sessionStorage;
    try {
      globalThis.sessionStorage = session;
      const key = (hash) => netOptions(hash).authKey;
      assert.equal(key('#net=tailscale'), '');
      keepTailscaleKey('', 'tskey-auth-mine');
      assert.equal(key('#net=tailscale'), 'tskey-auth-mine');
      // A link to another server, in the same tab.
      assert.equal(key('#net=tailscale&controlurl=https://evil.example'), '');
      keepTailscaleKey('https://hs.example', 'hskey');
      assert.equal(key('#net=tailscale&controlurl=https://hs.example'), 'hskey');
      assert.equal(key('#net=tailscale&controlurl=https://hs.example.evil.example'), '');
      assert.equal(key('#net=tailscale'), '');
      // A key alone, as pages before kept it: for Tailscale's own server.
      session.setItem(AUTHKEY_SESSION, 'tskey-auth-old');
      assert.equal(key('#net=tailscale'), 'tskey-auth-old');
      assert.equal(key('#net=tailscale&controlurl=https://evil.example'), '');
      session.setItem(AUTHKEY_SESSION, '12345');
      assert.equal(key('#net=tailscale'), '12345');
      // The settings start a URL: the key is for that URL's server.
      const evil = 'https://page.example/console.html#net=tailscale&controlurl=https://evil.example';
      keepSecrets({ net: 'tailscale', authkey: 'typed' }, settingsUrl({ ...settingsOf(new URL(evil)) }, new URL(evil)));
      assert.equal(tailscaleKey('https://evil.example'), 'typed');
      assert.equal(tailscaleKey(''), '');
      keepSecrets({ net: 'tailscale', authkey: 'typed' }, 'https://page.example/console.html#net=tailscale');
      assert.equal(tailscaleKey(controlUrlOf(new URL('https://page.example/console.html#net=tailscale'))), 'typed');
      // No key, or another network: forgotten.
      keepSecrets({ net: 'none', authkey: 'typed' }, 'https://page.example/console.html');
      assert.equal(session.getItem(AUTHKEY_SESSION), null);
    } finally {
      globalThis.sessionStorage = real;
    }
  },
});

// A Wisp packet that opens stream `id` (1: TCP, 2: UDP, 0xe1: ping).
function connect(id, kind) {
  const p = new Uint8Array([1, 0, 0, 0, 0, kind, 53, 0, 0x31]);
  new DataView(p.buffer).setUint32(1, id, true);
  return p;
}
function other(type, id, ...payload) {
  const p = data(id, payload);
  p[0] = type;
  return p;
}

// A connected WispSocket: `socket.sent` what it sent, `socket.bufferedAmount` for the test to set.
async function connected(fn, options = {}) {
  let socket;
  const real = globalThis.WebSocket;
  globalThis.WebSocket = class {
    static OPEN = 1;
    constructor() {
      socket = this;
      Object.assign(this, { readyState: 1, protocol: 'wisp-v2', bufferedAmount: 0, sent: [], stuck: true });
    }

    send(p) {
      this.sent.push(new Uint8Array(p));
      if (this.stuck) this.bufferedAmount += p.byteLength;
    }

    close() {}
  };
  try {
    const delivered = [];
    const wisp = new WispSocket({ url: 'ws://s/', token: null, ...options }, { deliver: (m) => delivered.push(m), onStatus: options.onStatus ?? (() => {}) });
    socket.onopen();
    delivered.length = 0;
    await fn({ wisp, socket, delivered, send: (...packets) => wisp.send(packets.map((p) => p.buffer)) });
    wisp.stop();
  } finally {
    globalThis.WebSocket = real;
  }
}
const BOUND = 256 << 10;

Object.assign(tests, {
  async 'a guest\'s flood of datagrams on a stuck WebSocket: bounded, TCP goes on, and datagrams again once it drains'() {
    await connected(({ wisp, socket, send }) => {
      send(connect(1, 1), connect(2, 2));
      for (let i = 0; i < 5000; i++) send(data(2, new Uint8Array(1400)), data(2, []));
      const queued = socket.bufferedAmount;
      assert.ok(queued > BOUND / 2 && queued <= BOUND, `${queued} bytes`);
      // TCP: all of it, however much waits, and it takes no room from the datagrams.
      const before = socket.sent.length;
      for (let i = 0; i < 100; i++) send(data(1, new Uint8Array(16000)));
      assert.equal(socket.sent.length, before + 100);
      send(data(2, [1]));
      assert.equal(socket.sent.length, before + 100);
      // All but the uploads sent since: room again.
      socket.bufferedAmount = 100 * 16005;
      send(data(2, [1]));
      assert.deepEqual([...socket.sent.at(-1)], [...data(2, [1])]);
      assert.ok(wisp.datagrams.dropped > 9000);
      // Another stream's empty datagrams: the messages count, not only their bytes.
      socket.bufferedAmount = 0;
      const n = socket.sent.length;
      for (let i = 0; i < 5000; i++) send(data(2, []));
      assert.ok(socket.sent.length - n <= 1024, `${socket.sent.length - n} messages`);
    });
  },

  async 'a guest that sends each datagram to another port: no stream for those dropped, and the engine hears it'() {
    await connected(({ wisp, socket, delivered, send }) => {
      // As the engine does it: a new flow closes the oldest one.
      for (let id = 10; id < 5010; id++) send(connect(id, id % 2 ? 2 : 0xe1), data(id, [1]), ...(id >= 74 ? [other(4, id - 64, 2)] : []));
      assert.ok(socket.bufferedAmount <= BOUND && socket.sent.length < 2000, `${socket.sent.length} messages`);
      const opened = socket.sent.filter((p) => p[0] === 1).length;
      assert.equal(delivered.length, 5000 - opened);
      // CLOSE (throttled) for the first refused one, not counted as a message of the server's.
      const refused = 10 + opened;
      assert.deepEqual([...new Uint8Array(delivered[0].bytes)], [...other(4, refused, 0x49)]);
      assert.equal(delivered[0].own, true);
      // The server hears nothing about it, but the CLOSE of every stream that it has.
      assert.ok(socket.sent.every((p) => new DataView(p.buffer).getUint32(1, true) !== refused));
      assert.equal(socket.sent.filter((p) => p[0] === 4).length, opened);
      assert.equal(wisp.datagrams.streams.size, 0);
      assert.ok(wisp.datagrams.refused.size <= 1024);
    });
  },

  async 'a datagram\'s TTL goes out with it, the last one said if some were dropped'() {
    await connected(({ socket, send }) => {
      const hop = (n) => other(0xe2, 2, n);
      send(connect(2, 2), hop(3), data(2, [3]));
      assert.deepEqual(socket.sent.slice(1).map((p) => [...p]), [[...hop(3)], [...data(2, [3])]]);
      for (let i = 0; i < 5000; i++) send(hop(i % 60), data(2, [1]));
      assert.ok(socket.sent.length < 1100, `${socket.sent.length} messages`);
      send(hop(7), data(2, [7]));
      socket.bufferedAmount = 0;
      send(data(2, [8]));
      assert.deepEqual(socket.sent.slice(-2).map((p) => [...p]), [[...hop(7)], [...data(2, [8])]]);
    });
  },

  async 'a server\'s flood of datagrams while the engine is stuck: bounded, TCP goes on, and datagrams again once it takes them'() {
    await connected(({ wisp, socket, delivered, send }) => {
      send(connect(1, 1), connect(2, 2));
      const flood = (n) => {
        for (let i = 0; i < n; i++) socket.onmessage({ data: data(2, new Uint8Array(1200)).buffer });
      };
      flood(5000);
      const bytes = delivered.reduce((sum, m) => sum + m.bytes.byteLength, 0);
      assert.ok(bytes > BOUND / 2 && bytes <= BOUND, `${bytes} bytes`);
      const before = delivered.length;
      for (let i = 0; i < 100; i++) socket.onmessage({ data: data(1, new Uint8Array(16000)).buffer });
      assert.equal(delivered.length, before + 100);
      // The engine took the first ten: room for as many.
      wisp.taken(10);
      flood(100);
      assert.equal(delivered.length, before + 110);
      // With the engine's own count (NetHost), nothing gets lost while it keeps up.
      wisp.taken(delivered.length);
      const dropped = wisp.datagrams.dropped;
      const vm = { attachNet: () => {}, netOpen: () => {}, netInput: () => 'accepted', netPoll: () => 0 };
      const host = new NetHost(vm, { taken: true }, (m) => m.type === 'net-taken' && wisp.taken(before + 110 + m.packets));
      for (let i = 0; i < 5000; i++) {
        flood(1);
        host.handle(delivered.at(-1));
        // (The page's own CLOSE in between doesn't count.)
        host.handle({ type: 'net-message', bytes: other(4, 9, 0x49).buffer, own: true });
      }
      assert.equal(wisp.datagrams.dropped, dropped);
      assert.ok(wisp.datagrams.waitingIn.bytes <= 64 << 10);
    });
  },
});

// The page's connections into the guest (inbound.js) on a stand-in for the engine, which speaks
// for a guest that `accept`s: what the page sends it, and what it answers.
function guestEnd() {
  const sent = [];
  const inbound = new Inbound((m) => sent.push(m.type === 'net-message' ? new Uint8Array(m.bytes) : m));
  const packet = (type, id, payload) => {
    const p = data(id, payload);
    p[0] = type;
    return p.buffer;
  };
  const u32 = (n) => new Uint8Array(new Uint32Array([n]).buffer);
  const say = (type, id, payload = []) => assert.deepEqual(inbound.out([packet(type, id, payload)]), []);
  return { inbound, sent, u32, say, accept: (id) => say(3, id, u32(1 << 20)) };
}
const settled = () => new Promise((resolve) => setImmediate(resolve));

Object.assign(tests, {
  async 'into the guest: opened, data and the end both ways, the log says who'() {
    const { inbound, sent, say, accept } = guestEnd();
    inbound.reset(true);
    const c = inbound.connect(22, { from: '203.0.113.7:50000' });
    const { id } = sent[0];
    assert.deepEqual(sent, [{ type: 'net-connect', id: 0xc0000000, port: 22, window: 32 }]);
    accept(id);
    const { readable, writable } = await c.opened;
    assert.equal(logEntries().at(-1).text, '203.0.113.7:50000 connected to the guest\'s port 22');
    const writer = writable.getWriter();
    await writer.write(new TextEncoder().encode('hello'));
    assert.deepEqual([...sent.at(-1)], [...data(id, new TextEncoder().encode('hello'))]);
    // The page's end, then what the guest still sends, and its end.
    await writer.close();
    assert.deepEqual([...sent.at(-1).subarray(0, 1)], [0xe0]);
    const reader = readable.getReader();
    say(2, id, [1, 2]);
    assert.deepEqual([...(await reader.read()).value], [1, 2]);
    say(0xe0, id);
    assert.equal((await reader.read()).done, true);
    say(4, id, [2]);
    assert.deepEqual(await c.closed, { reason: 'closed' });
    assert.equal(inbound.connections.size, 0);
    // Packets of other streams go on to the server: the client's own, and those it carries itself.
    const others = [data(5, [1]).buffer, data(0x80000005, [1]).buffer];
    assert.deepEqual(inbound.out(others), others);
  },

  async 'into the guest: refused with why, reset, closed by the page, and with the network'() {
    const { inbound, sent, say, accept } = guestEnd();
    // No network yet.
    await assert.rejects(inbound.connect(80).opened, { reason: 'unreachable' });
    assert.deepEqual(sent, []);
    inbound.reset(true);
    for (const [code, reason] of [[0x42, 'unreachable'], [0x43, 'timeout'], [0x44, 'refused'], [0x48, 'blocked'], [0x49, 'busy'], [0x99, 'failed']]) {
      const c = inbound.connect(80);
      say(4, sent.at(-1).id, [code]);
      await assert.rejects(c.opened, { reason });
      assert.deepEqual(await c.closed, { reason });
    }
    assert.match(logEntries().at(-2).text, /^the page to the guest's port 80: too many connections/);
    const open = async () => {
      const c = inbound.connect(80);
      const { id } = sent.at(-1);
      accept(id);
      return { c, id, ...(await c.opened) };
    };
    // The guest resets it: both streams fail.
    let o = await open();
    say(4, o.id, [3]);
    await assert.rejects(o.readable.getReader().read(), { reason: 'reset' });
    await assert.rejects(o.writable.getWriter().write(new Uint8Array(1)), { reason: 'reset' });
    // The page does, in each way it can: a CLOSE for the engine.
    for (const end of [(p) => p.c.close(), (p) => p.readable.cancel(), (p) => p.writable.abort()]) {
      o = await open();
      await end(o);
      assert.deepEqual([...sent.at(-1)], [...new Uint8Array([4, ...new Uint8Array(new Uint32Array([o.id]).buffer), 3])]);
      assert.deepEqual(await o.c.closed, { reason: 'reset' });
    }
    // The network goes away, also under a write that waits.
    o = await open();
    const write = o.writable.getWriter().write(new Uint8Array(2 << 20));
    inbound.reset(false);
    assert.deepEqual(await o.c.closed, { reason: 'reset' });
    await write.catch(() => {});
    assert.equal(inbound.connections.size, 0);
    for (const port of [0, 65536, 1.5, '22']) assert.throws(() => inbound.connect(port), RangeError);
  },

  async 'into the guest: a slow guest holds the writer, a slow reader the guest'() {
    const { inbound, sent, u32, say, accept } = guestEnd();
    inbound.reset(true);
    const c = inbound.connect(80);
    const { id } = sent[0];
    accept(id);
    const { readable, writable } = await c.opened;
    let done = false;
    writable.getWriter().write(new Uint8Array(3 << 20)).then(() => (done = true));
    const down = () => sent.slice(1).filter((p) => p[0] === 2).reduce((n, p) => n + p.length - 5, 0);
    await settled();
    assert.equal(down(), 1 << 20);
    say(0xe3, id, u32(100_000));
    await settled();
    assert.equal(down(), (1 << 20) + 100_000);
    assert.ok(!done);
    say(0xe3, id, u32(2 << 20));
    await settled();
    assert.equal(down(), 3 << 20);
    assert.ok(done);
    // The engine's packets: a new window once it used up the last and the reader is close behind.
    const grants = () => sent.slice(1).filter((p) => p[0] === 3).length;
    for (let i = 0; i < 31; i++) say(2, id, new Uint8Array(64 << 10));
    await settled();
    assert.equal(grants(), 0);
    say(2, id, [1]);
    await settled();
    assert.equal(grants(), 0); // 2 MB wait for the reader
    const reader = readable.getReader();
    for (let i = 0; i < 25; i++) await reader.read();
    await settled();
    assert.equal(grants(), 1);
    // A reader that keeps up: a grant every 32 packets.
    for (let i = 0; i < 64 + 7; i++) {
      say(2, id, [i]);
      await reader.read();
    }
    await settled();
    assert.equal(grants(), 3);
  },

  'into the guest: NetHost passes them on, again after a full outbox, and counts none of it as the other end\'s'() {
    const calls = [];
    const results = ['held', 'accepted', 'accepted', 'failed'];
    let inputs = 0;
    const vm = { attachNet: () => {}, netOpen: () => {}, netInput: () => ++inputs && 'accepted', netOutput: () => [], netPoll: () => {
      calls.push('poll');
      return 1;
    }, netConnect: (...args) => {
      calls.push(args.join());
      return results.shift();
    } };
    const posted = [];
    const host = new NetHost(vm, { taken: true, credit: true }, (m) => posted.push(m));
    host.handle({ type: 'net-open' });
    calls.length = 0;
    host.handle({ type: 'net-connect', id: 0xc0000001, port: 22, window: 32 });
    assert.deepEqual(calls, ['3221225473,22,32', 'poll', '3221225473,22,32', 'poll']);
    host.handle({ type: 'net-connect', id: 0xc0000002, port: 22, window: 32 });
    posted.length = 0;
    for (let i = 0; i < 64; i++) host.handle({ type: 'net-message', bytes: data(0xc0000001, [1]).buffer, own: true });
    assert.ok(posted.every((m) => m.type === 'net-send'));
    // The other end's packets on the page's connections are nothing; on one it carries itself they count.
    assert.equal(inputs, 64);
    host.handle({ type: 'net-message', bytes: data(0xc0000001, [1]).buffer });
    assert.equal(inputs, 64);
    host.handle({ type: 'net-message', bytes: data(0x80000001, [1]).buffer });
    assert.equal(inputs, 65);
    host.handle({ type: 'net-connect', id: 1, port: 22, window: 32 });
    assert.ok(posted.some((m) => m.type === 'net-failed'));
  },
});

// The published ports extension's packets, as `wasm-vm wisp` sends them.
const text = (s) => [...new TextEncoder().encode(s)];
const PUBLISH = 0xe6;
const info = (...ids) => other(5, 0, 2, 0, ...ids.flatMap((id) => [id, 0, 0, 0, 0]));
const go = () => other(3, 0, 128, 0, 0, 0);
const listening = (port, reason, where = '') => other(0xe6, 0, port & 0xff, port >> 8, reason, ...text(where));
const cameIn = (id, port, from) => other(0xe7, id, port & 0xff, port >> 8, 16, 0, 0, 0, ...text(from));

Object.assign(tests, {
  'the ports of #publish='() {
    assert.deepEqual(parseForwards(null), []);
    assert.deepEqual(parseForwards('2222:22,8080:80'), [{ port: 2222, guest: 22 }, { port: 8080, guest: 80 }]);
    for (const bad of ['2222', '2222:', ':22', '0:22', '22:0', '65536:1', '1:65536', '-1:2', '1:2:3', '1:2,1:3', 'a:b', '1e3:1', Array.from({ length: 17 }, (_, i) => `${i + 1}:1`).join()]) {
      assert.throws(() => parseForwards(bad), /the ports/, bad);
    }
    assert.deepEqual(netOptions('#wisp=ws://a/&publish=2222:22').publish, [{ port: 2222, guest: 22 }]);
    assert.deepEqual(netOptions('#wisp=ws://a/').publish, []);
    assert.deepEqual(netOptions('#net=tailscale&publish=2222:22').publish, [{ port: 2222, guest: 22 }]);
    assert.throws(() => netOptions('#net=tailscale&publish=22'), /the ports/);
    assert.throws(() => netOptions('#net=fetch&publish=2222:22'), /needs a Wisp server/);
    assert.throws(() => netOptions('#publish=2222:22'), /needs a Wisp server/);
    // Settings: in the URL for a Wisp server or Tailscale only, wrong ones said, and out of another machine's URL.
    const from = new URL('https://page.example/console.html#wisp=ws://a/&publish=1:2');
    const s = settingsOf(from);
    assert.equal(s.publish, '1:2');
    assert.equal(settingsUrl({ ...s, publish: '2222:22,8080:80' }, from), 'https://page.example/console.html#wisp=ws://a/&publish=2222:22,8080:80');
    assert.equal(settingsUrl({ ...s, publish: '' }, from), 'https://page.example/console.html#wisp=ws://a/');
    assert.equal(settingsUrl({ ...s, net: 'fetch' }, from), 'https://page.example/console.html#net=fetch');
    assert.equal(settingsUrl({ ...s, net: 'tailscale' }, from), 'https://page.example/console.html#net=tailscale&publish=1:2');
    assert.equal(problem(s), '');
    assert.match(problem({ ...s, publish: '2222:' }), /the ports/);
    assert.equal(problem({ ...s, net: 'none', publish: '2222:' }), '');
  },

  async 'a port of the server: asked for after the handshake, its connections into the guest, the log says who'() {
    const statuses = [];
    await connected(({ socket, delivered, send }) => {
      const say = (p) => socket.onmessage({ data: p.buffer });
      say(info(1, PUBLISH));
      send(info(1, PUBLISH)); // (the engine's answer)
      assert.equal(socket.sent.length, 1);
      say(go());
      assert.deepEqual(socket.sent.slice(1).map((p) => [...p]), [[0xe5, 0, 0, 0, 0, 2222 & 0xff, 2222 >> 8], [0xe5, 0, 0, 0, 0, 80, 0]]);
      const handshake = delivered.length;
      say(listening(2222, 0, '127.0.0.1:2222'));
      assert.match(logEntries().at(-1).text, /^port 2222 of the Wisp server's machine \(127\.0\.0\.1:2222\) leads to the guest's port 22$/);
      assert.equal(statuses.at(-1).ports.ok, true);
      say(listening(80, 0x48));
      assert.match(logEntries().at(-1).text, /start it with --publish 127\.0\.0\.1:80$/);
      assert.deepEqual([statuses.at(-1).state, statuses.at(-1).ports.ok], ['open', false]);
      // A connection: the page lets it in, to the port of its own list.
      const id = 0x80000007;
      say(cameIn(id, 2222, '203.0.113.7:50000'));
      say(data(id, [1, 2]));
      assert.deepEqual(delivered.slice(handshake).map((m) => (m.type === 'net-connect' ? m : [...new Uint8Array(m.bytes)])),
        [{ type: 'net-connect', id, port: 22, window: 16 }, [...data(id, [1, 2])]]);
      const accepted = other(3, id, 0, 0, 0x10, 0);
      send(accepted, data(id, [3]));
      assert.deepEqual(socket.sent.slice(-2).map((p) => [...p]), [[...accepted], [...data(id, [3])]]);
      assert.equal(logEntries().at(-1).text, '203.0.113.7:50000 connected to port 2222, the guest\'s port 22');
      // One the guest refuses.
      say(cameIn(id + 1, 2222, 'x\u202ey'));
      send(other(4, id + 1, 0x44));
      assert.equal(logEntries().at(-1).text, 'x\ufffdy on port 2222, the guest\'s port 22: nothing listens on the port');
      // What the page didn't ask for: another port, an id of its own streams or the guest's, one twice.
      const n = delivered.length;
      for (const [stream, port] of [[id + 2, 23], [0xc0000001, 2222], [5, 2222], [id, 2222]]) {
        say(cameIn(stream, port, 'x'));
        assert.deepEqual([...socket.sent.at(-1)], [...other(4, stream, 0x48)]);
      }
      assert.equal(delivered.length, n);
    }, { publish: parseForwards('2222:22,80:8000'), onStatus: (s) => statuses.push(s) });
  },

  async 'a port somebody else has: said once, asked for again; a server that publishes none'() {
    const sent = [];
    const count = () => logEntries().filter((e) => e.source === 'ports').length;
    const ports = new WispPorts(parseForwards('2222:22'), { deliver: () => {}, send: (p) => sent.push([...new Uint8Array(p)]), retryMs: 5 });
    for (const p of [info(PUBLISH), go()]) assert.equal(ports.in(p.buffer), false);
    const n = count();
    for (let i = 1; i <= 3; i++) {
      assert.equal(ports.in(listening(2222, 0xe0).buffer), true);
      while (sent.length <= i) await new Promise((r) => setTimeout(r, 5));
    }
    assert.equal(count(), n + 1);
    assert.match(ports.state().text, /^another page or client of the Wisp server has its port 2222/);
    ports.in(listening(2222, 0, 'here').buffer);
    assert.equal(ports.state().ok, true);
    // Gone with the connection: nothing is asked any more.
    ports.in(listening(2222, 0xe1).buffer);
    ports.stop();
    const asked = sent.length;
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(sent.length, asked);
    // No --publish (or another Wisp server): said, and nothing sent that it doesn't know.
    const none = new WispPorts(parseForwards('2222:22'), { deliver: () => {}, send: () => assert.fail('sent') });
    for (const p of [info(1), go()]) none.in(p.buffer);
    assert.match(none.state().text, /lets nothing in: start it with --publish/);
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
