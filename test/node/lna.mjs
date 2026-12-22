// Local Network Access and mixed content (web/lna.js): which addresses Chrome keeps a page on the
// web from, what the page says when it does (diagnoseWisp, by the permission's state), the hints
// for the start page and Settings, and the up-front ask (a WebSocket without the token). Part of
// `zig build test`:
//   node test/node/lna.mjs
import assert from 'node:assert/strict';
import { addressClass, askLocalNetwork, knownState, lnaHint, lnaState, lnaTarget, lnaText, mixedContent, pageSpace } from '../../web/lna.js';
import { diagnoseWisp } from '../../web/net.js';

const LIVE = 'https://user.github.io/wasm-vm/console.html';
const LOCAL = 'http://127.0.0.1:8080/console.html';
const LAN_PAGE = 'http://192.168.1.10:8080/';

// navigator.permissions with these states ({ name: state }); a name not in it is unknown (throws).
const permissions = (states) => ({
  query: async ({ name }) => {
    if (!(name in states)) throw new TypeError(`'${name}' is not a valid enum value of type PermissionName`);
    return { state: states[name] };
  },
});

const tests = {
  'address classes and spaces'() {
    const c = (h) => `${addressClass(h).cls} ${addressClass(h).space}`;
    assert.equal(c('localhost'), 'loopback loopback');
    assert.equal(c('app.localhost'), 'loopback loopback');
    assert.equal(c('127.0.0.1'), 'loopback loopback');
    assert.equal(c('127.8.9.10'), 'loopback loopback');
    assert.equal(c('[::1]'), 'loopback loopback');
    assert.equal(c('[::ffff:127.0.0.1]'), 'loopback loopback');
    assert.equal(c('[::ffff:7f00:1]'), 'loopback loopback');
    assert.equal(c('10.1.2.3'), 'private local');
    assert.equal(c('172.16.0.1'), 'private local');
    assert.equal(c('172.31.255.255'), 'private local');
    assert.equal(c('172.32.0.1'), 'public public');
    assert.equal(c('192.168.1.5'), 'private local');
    assert.equal(c('[::ffff:c0a8:105]'), 'private local');
    assert.equal(c('169.254.10.1'), 'link-local local');
    assert.equal(c('[fe80::1]'), 'link-local local');
    assert.equal(c('[fd12:3456::1]'), 'ula local');
    assert.equal(c('[fc00::1]'), 'ula local');
    assert.equal(c('100.64.0.1'), 'cgnat local');
    assert.equal(c('100.127.255.254'), 'cgnat local');
    assert.equal(c('100.128.0.1'), 'public public');
    assert.equal(c('printer.local'), 'mdns local');
    assert.equal(c('pi.example.ts.net'), 'tailnet null');
    assert.equal(c('pi.lan'), 'name null');
    assert.equal(c('example.com'), 'name null');
    assert.equal(c('8.8.8.8'), 'public public');
    assert.equal(c('[2001:db8::1]'), 'public public');
    assert.equal(c('300.1.1.1'), 'name null');
    assert.equal(pageSpace(LIVE), 'public');
    assert.equal(pageSpace(LOCAL), 'loopback');
    assert.equal(pageSpace('http://localhost:8080/'), 'loopback');
    assert.equal(pageSpace(LAN_PAGE), 'local');
    assert.equal(pageSpace('not a url'), 'public');
  },

  'when Local Network Access stands between the page and the server'() {
    // From the web: this device and the local network; not a public address.
    assert.deepEqual(lnaTarget('127.0.0.1', LIVE), { space: 'loopback', cls: 'loopback', permission: 'loopback-network', setting: 'Apps on device',
      prompt: 'access other apps and services on this device', where: 'on this device', sure: true });
    assert.equal(lnaTarget('192.168.1.5', LIVE).permission, 'local-network');
    assert.equal(lnaTarget('192.168.1.5', LIVE).setting, 'Local network');
    assert.equal(lnaTarget('100.100.1.1', LIVE).where, 'on your tailnet');
    assert.equal(lnaTarget('pi.example.ts.net', LIVE).where, 'on your tailnet');
    assert.equal(lnaTarget('pi.example.ts.net', LIVE).sure, false);
    assert.equal(lnaTarget('8.8.8.8', LIVE), null);
    // From a local page: none (a loopback page is the most private); a LAN page: loopback only.
    assert.equal(lnaTarget('127.0.0.1', LOCAL), null);
    assert.equal(lnaTarget('192.168.1.5', LOCAL), null);
    assert.equal(lnaTarget('192.168.1.5', LAN_PAGE), null);
    assert.equal(lnaTarget('127.0.0.1', LAN_PAGE).permission, 'loopback-network');
  },

  async 'the permission\'s state: its own name, else the older single one, else unknown'() {
    const t = lnaTarget('127.0.0.1', LIVE);
    assert.equal(await lnaState(t, permissions({ 'loopback-network': 'denied', 'local-network-access': 'granted' })), 'denied');
    assert.equal(await lnaState(t, permissions({ 'local-network-access': 'prompt' })), 'prompt');
    assert.equal(await lnaState(t, permissions({})), 'unknown');
    assert.equal(await lnaState(t, undefined), 'unknown');
    assert.equal(await lnaState(null, permissions({})), 'unknown');
  },

  'the texts by the permission\'s state'() {
    const base = 'can\'t reach the Wisp server at 127.0.0.1:8081 (not running? a wrong address or port? a firewall?)';
    const t = lnaTarget('127.0.0.1', LIVE);
    const denied = lnaText('the Wisp server', '127.0.0.1:8081', t, 'denied', base);
    assert.equal(denied.kind, 'lna');
    assert.equal(denied.text, 'Chrome blocks this page from reaching the Wisp server at 127.0.0.1:8081 on this device (Local Network Access: ' +
      '"Apps on device" isn\'t allowed for this site), so whether it runs can\'t be told: allow it: the lock icon left of the address → ' +
      'Site settings → Apps on device → Allow, then reload; or open the page from this machine (wasm-vm serve), or give the server a public wss:// address');
    const lan = lnaText('the Wisp server', '192.168.1.5:8080', lnaTarget('192.168.1.5', LIVE), 'denied', base);
    assert.match(lan.text, /on your local network \(Local Network Access: "Local network" isn't allowed.*Site settings → Local network → Allow.*a machine on that network/);
    const prompt = lnaText('the Wisp server', '127.0.0.1:8081', t, 'prompt', base);
    assert.equal(prompt.kind, 'unreachable');
    assert.equal(prompt.text, 'can\'t reach the Wisp server at 127.0.0.1:8081 (not running? a wrong address or port? a firewall?; or Chrome\'s Local ' +
      'Network Access: it asks before this page may access other apps and services on this device: answer its prompt with Allow, or allow ' +
      '"Apps on device" with the lock icon → Site settings, then reload)');
    assert.match(lnaText('the Wisp server', '127.0.0.1:8081', t, 'unknown', base).text, /or the browser keeps this page from this device \(Local Network Access/);
    // Allowed, or nothing in the way: the text as it was (null: the caller keeps its own).
    assert.equal(lnaText('the Wisp server', '127.0.0.1:8081', t, 'granted', base), null);
    assert.equal(lnaText('the Wisp server', '127.0.0.1:8081', null, 'denied', base), null);
    // A name: only when Chrome has said no (it may be public), and then as a maybe; a *.ts.net name
    // with the question open too.
    const name = lnaTarget('pi.lan', LIVE);
    assert.equal(lnaText('the Wisp server', 'pi.lan', name, 'prompt', base), null);
    const maybe = lnaText('the Wisp server', 'pi.lan', name, 'denied', base);
    assert.equal(maybe.kind, 'unreachable');
    assert.match(maybe.text, /^can't reach .* a firewall\?; or, if it's on your local network, Chrome blocks this page from it/);
    assert.match(lnaText('the Wisp server', 'x.ts.net', lnaTarget('x.ts.net', LIVE), 'prompt', base).text, /Chrome's Local Network Access: it asks/);
  },

  'mixed content: ws:// from a page on https://'() {
    assert.equal(mixedContent('ws://127.0.0.1:8081/', LIVE), null);
    assert.equal(mixedContent('ws://localhost:8081/', LIVE), null);
    assert.equal(mixedContent('ws://[::1]:8081/', LIVE), null);
    assert.equal(mixedContent('wss://pi.example.ts.net/', LIVE), null);
    assert.equal(mixedContent('ws://192.168.1.5:8080/', 'http://127.0.0.1:8080/'), null);
    // Refused at once: a name, a public address.
    const pi = mixedContent('ws://pi.lan:8080/', LIVE);
    assert.equal(pi.block, true);
    assert.equal(pi.text, 'the browser won\'t open an unencrypted ws:// address (pi.lan:8080) from a page on https:// (mixed content): use wss:// ' +
      '(a certificate: e.g. tailscale serve or Funnel, or a domain), or open the page over http from your machine or network (wasm-vm serve)');
    assert.equal(mixedContent('ws://pi.example.ts.net/', LIVE).block, true);
    assert.equal(mixedContent('ws://8.8.8.8/', LIVE).block, true);
    // Through, in Chrome, as a local network request: a private address, a .local name.
    for (const url of ['ws://192.168.1.5:8080/', 'ws://100.64.1.2/', 'ws://[fd00::1]/', 'ws://pi.local/']) {
      const m = mixedContent(url, LIVE);
      assert.equal(m.block, false, url);
      assert.match(m.text, /Chrome lets it through to a local address once "Local network" is allowed/);
    }
    assert.match(mixedContent('http://10.0.0.2:8082/', LIVE).text, /unencrypted http:\/\/ .*use https:\/\//);
  },

  'the hints on the start page and in Settings'() {
    assert.equal(lnaHint('the Wisp server', 'ws://127.0.0.1:8081/', 'prompt', { page: LOCAL }), null);
    assert.equal(lnaHint('the Wisp server', 'wss://wisp.example.com/', 'unknown', { page: LIVE }), null);
    assert.deepEqual(lnaHint('the Wisp server', 'ws://127.0.0.1:8081/', 'prompt', { page: LIVE }), { level: '', text: 'The Wisp server is on this ' +
      'device: Chrome asks whether this page may access other apps and services on this device: allow it (Start asks first)' });
    assert.match(lnaHint('the Wisp server', 'ws://127.0.0.1:8081/', 'prompt', { page: LIVE, button: 'Apply' }).text, /\(Apply asks first\)$/);
    assert.deepEqual(lnaHint('the Wisp server', 'ws://127.0.0.1:8081/', 'denied', { page: LIVE }), { level: 'warn', text: 'Chrome blocks this page from ' +
      'the Wisp server on this device (Local Network Access): allow "Apps on device" with the lock icon → Site settings, or open the page from ' +
      'this machine (wasm-vm serve)' });
    assert.equal(lnaHint('the Wisp server', 'ws://127.0.0.1:8081/', 'granted', { page: LIVE }), null);
    assert.match(lnaHint('the Wisp server', 'ws://pi.lan:8080/', 'prompt', { page: LIVE }).text, /^This page is on https:\/\/, so the browser won't open ws:\/\/ to pi\.lan:8080 \(mixed content\): use wss:\/\//);
    const lan = lnaHint('the Wisp server', 'ws://192.168.1.5:8080/', 'prompt', { page: LIVE });
    assert.match(lan.text, /^The Wisp server is on your local network: Chrome asks .*; and ws:\/\/ from an https:\/\/ page works in Chrome only, for now: wss:\/\/ or a local page is safer$/);
    assert.match(lnaHint('the Wisp server', 'ws://192.168.1.5:8080/', 'granted', { page: LIVE }).text, /^An unencrypted ws:\/\//);
    assert.match(lnaHint('the CORS proxy', 'http://127.0.0.1:8082/', 'unknown', { page: LIVE }).text, /^The CORS proxy is on this device: the browser may ask/);
    assert.match(lnaHint('the Wisp server', 'wss://pi.example.ts.net/', 'prompt', { page: LIVE }).text, /^The Wisp server is on your tailnet/);
    assert.equal(lnaHint('the Wisp server', 'not a url', 'prompt', { page: LIVE }), null);
    assert.equal(knownState('ws://127.0.0.1:1/', { 'loopback-network': 'denied' }), 'denied');
    assert.equal(knownState('ws://pi.lan:1/', { 'local-network': 'denied' }), 'unknown');
    assert.equal(knownState('wss://pi.example.ts.net/', { 'local-network': 'prompt' }), 'prompt');
  },

  async 'the up-front ask: a WebSocket without the token, only when the answer is still open'() {
    const seen = [];
    let state = 'prompt';
    let ends = 'close';
    const perms = { query: async () => ({ state }) };
    class FakeSocket {
      constructor(url, protocols) {
        seen.push([url, protocols]);
        state = ends === 'open' ? 'granted' : 'denied';
        queueMicrotask(() => (ends === 'open' ? this.onopen() : this.onclose({ code: 1006 })));
      }

      close() {
        seen.push('closed');
      }
    }
    const ask = (url, page = LIVE) => askLocalNetwork(url, { page, WebSocketImpl: FakeSocket, permissions: perms });
    ends = 'open';
    assert.equal(await ask('ws://127.0.0.1:8081/w/?a=1'), 'granted');
    assert.deepEqual(seen, [['ws://127.0.0.1:8081/w/', undefined], 'closed']);
    // Answered already, a local page, a public server, any other name: nothing.
    assert.equal(await ask('ws://127.0.0.1:8081/'), 'granted');
    assert.equal(await ask('ws://127.0.0.1:8081/', LOCAL), null);
    assert.equal(await ask('wss://wisp.example.com/'), null);
    assert.equal(await ask('ws://pi.lan:8080/'), null);
    assert.equal(seen.length, 2);
    // A proxy's http:// and https://, as ws:// and wss://; Chrome said no: the state it ends in.
    state = 'prompt';
    ends = 'close';
    assert.equal(await ask('http://192.168.1.5:8082/'), 'denied');
    assert.equal(seen[2][0], 'ws://192.168.1.5:8082/');
    state = 'prompt';
    await ask('https://pi.example.ts.net/');
    assert.equal(seen[3][0], 'wss://pi.example.ts.net/');
    // A WebSocket the page may not open: the state as it is.
    state = 'prompt';
    assert.equal(await askLocalNetwork('ws://10.0.0.1/', { page: LIVE, permissions: perms, WebSocketImpl: class {
      constructor() {
        throw new DOMException('insecure', 'SecurityError');
      }
    } }), 'prompt');
  },

  async 'diagnoseWisp: blocked, maybe blocked, or unreachable, by the permission; the server\'s own answers as before'() {
    const away = async () => {
      throw new TypeError('Failed to fetch');
    };
    const at = { origin: 'https://user.github.io', page: LIVE, fetchImpl: away };
    const blocked = await diagnoseWisp('ws://127.0.0.1:8081/', null, { ...at, permissions: permissions({ 'loopback-network': 'denied' }) });
    assert.equal(blocked.kind, 'lna');
    assert.match(blocked.text, /^Chrome blocks this page from reaching the Wisp server at 127\.0\.0\.1:8081 on this device/);
    const asking = await diagnoseWisp('ws://127.0.0.1:8081/', null, { ...at, permissions: permissions({ 'loopback-network': 'prompt' }) });
    assert.equal(asking.kind, 'unreachable');
    assert.match(asking.text, /^can't reach the Wisp server at 127\.0\.0\.1:8081 \(not running\? .*; or Chrome's Local Network Access: it asks/);
    // Allowed (or no check: a local page): really not there, #210's text unchanged.
    const down = 'can\'t reach the Wisp server at 127.0.0.1:8081 (not running? a wrong address or port? a firewall?)';
    assert.deepEqual(await diagnoseWisp('ws://127.0.0.1:8081/', null, { ...at, permissions: permissions({ 'loopback-network': 'granted' }) }),
      { kind: 'unreachable', text: down });
    assert.deepEqual(await diagnoseWisp('ws://127.0.0.1:8081/', null, { ...at, page: LOCAL, permissions: permissions({ 'loopback-network': 'denied' }) }),
      { kind: 'unreachable', text: down });
    // A server that answers (401, 403): not blocked, whatever the permission says.
    const answer = (status) => async () => ({ status });
    const perms = permissions({ 'loopback-network': 'prompt' });
    assert.match((await diagnoseWisp('ws://127.0.0.1:8081/', 'x'.repeat(16), { ...at, permissions: perms, fetchImpl: answer(401) })).text,
      /^the server refused the token \(401\): the Wisp token in Settings is wrong$/);
    assert.match((await diagnoseWisp('ws://127.0.0.1:8081/', null, { ...at, permissions: perms, fetchImpl: answer(403) })).text,
      /^the server doesn't allow this page's origin \(403\): start it with --origin https:\/\/user\.github\.io$/);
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
