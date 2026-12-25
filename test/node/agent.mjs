// The page's side of the QEMU guest agent (web/agent.js) against guests that answer as qemu-ga does,
// in pieces, with an older command's answer still on its way, with garbage, too much, or never: what
// the page shows, the shutdown, the clock, and the sync that finds the place again.
// Part of `zig build test`:
//   node test/node/agent.mjs
import assert from 'node:assert/strict';
import { addressesOf, GuestAgent, interfacesOf, parse, text } from '../../web/agent.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const turn = (ms = 0) => new Promise((resolve) => setTimeout(resolve, ms));

const INTERFACES = [
  { name: 'lo', 'hardware-address': '00:00:00:00:00:00', 'ip-addresses': [{ 'ip-address-type': 'ipv4', 'ip-address': '127.0.0.1', prefix: 8 }, { 'ip-address': '::1', prefix: 128 }] },
  { name: 'eth0', 'hardware-address': '52:54:00:12:34:56', 'ip-addresses': [{ 'ip-address': 'fe80::5054:ff:fe12:3456', prefix: 64 }, { 'ip-address': 'fd00::15', prefix: 64 },
    { 'ip-address': '10.0.2.15', prefix: 24 }] },
];

// A guest with an agent: `answers` by command name (a value, or a function of the arguments that
// returns one or throws the reason of an error, or undefined for no answer), `wire(bytes)`: how what
// it writes reaches the page.
function guest(answers = {}, { wire = null, options = {} } = {}) {
  const g = { asked: [], syncs: 0, log: [], timers: [] };
  const all = { 'guest-info': { version: '11.0.5', supported_commands: [] }, 'guest-get-host-name': { 'host-name': 'wasm-vm' },
    'guest-get-osinfo': { 'pretty-name': 'Alpine Linux v3.24', 'kernel-release': '6.18.70-0-virt' }, 'guest-network-get-interfaces': INTERFACES,
    'guest-sync-delimited': ({ id }) => id, ...answers };
  const agent = new GuestAgent({ log: (level, line) => g.log.push(`${level}: ${line}`), syncMs: 30, replyMs: 30, shutdownMs: 20, ...options });
  g.write = (data) => {
    const bytes = typeof data === 'string' ? encoder.encode(data) : data;
    if (wire) wire(agent, bytes);
    else agent.output(bytes);
  };
  let line = '';
  agent.start(3, ({ type, port, bytes }) => {
    assert.deepEqual([type, port], ['console-input', 3]);
    // The agent's reader: a 0xFF starts over.
    const reset = bytes.lastIndexOf(0xff);
    if (reset >= 0) line = '';
    line += decoder.decode(bytes.subarray(reset + 1));
    for (let end; (end = line.indexOf('\n')) >= 0;) {
      const { execute, arguments: args } = JSON.parse(line.slice(0, end));
      g.raw = line.slice(0, end);
      line = line.slice(end + 1);
      g.asked.push(execute);
      if (execute === 'guest-sync-delimited') g.syncs++;
      queueMicrotask(() => {
        let reply;
        try {
          const value = typeof all[execute] === 'function' ? all[execute](args, g) : all[execute];
          if (value === undefined) return;
          reply = { return: value };
        } catch (e) {
          reply = { error: { class: 'GenericError', desc: e.message } };
        }
        const out = encoder.encode(`${JSON.stringify(reply)}\n`);
        g.write(execute === 'guest-sync-delimited' ? Uint8Array.of(0xff, ...out) : out);
      });
    }
  });
  g.agent = agent;
  return g;
}
const until = async (f, what) => {
  for (let i = 0; i < 400; i++) {
    if (f()) return;
    await turn(5);
  }
  assert.fail(`never: ${what}`);
};

const tests = {
  async 'the guest\'s system and addresses, once a program opens the port'() {
    const g = guest();
    await assert.rejects(g.agent.command('guest-ping'), /no agent runs/);
    assert.equal(g.asked.length, 0);
    g.agent.opened(true);
    await until(() => g.log.length === 2, 'the log');
    assert.deepEqual(g.log, ['info: the guest\'s agent answers (version 11.0.5): Alpine Linux v3.24', 'info: the guest\'s address: 10.0.2.15, fd00::15']);
    assert.equal(g.syncs, 1);
    assert.deepEqual(g.agent.info.interfaces[1], { name: 'eth0', mac: '52:54:00:12:34:56', addresses: ['fe80::5054:ff:fe12:3456/64', 'fd00::15/64', '10.0.2.15/24'] });
    assert.deepEqual([g.agent.info.host, g.agent.info.kernel], ['wasm-vm', '6.18.70-0-virt']);
    // The machine stops.
    g.agent.start(null, null);
    assert.equal(g.agent.info, null);
  },

  async 'an address that comes later'() {
    let up = false;
    const g = guest({ 'guest-network-get-interfaces': () => (up ? INTERFACES : INTERFACES.slice(0, 1)) }, { options: { timer: (f, ms) => setTimeout(f, ms === 30 ? 30 : ms / 1000) } });
    g.agent.opened(true);
    await until(() => g.log.length === 1, 'the first look');
    assert.deepEqual(g.agent.info.addresses, []);
    up = true;
    await until(() => g.log.length === 2, 'the address');
    assert.match(g.log[1], /10\.0\.2\.15/);
  },

  async 'answers in pieces of a byte, and an older command\'s before the sync'() {
    const wire = (agent, bytes) => bytes.forEach((b) => agent.output(Uint8Array.of(b)));
    const g = guest({}, { wire });
    // (What a program before this page's machine was asked: half an answer, and one with another id.)
    const sync = (id) => Uint8Array.of(0xff, ...encoder.encode(`{"return": ${id}}\n`));
    g.agent.opened(true);
    g.write('": 5}\n{"return": {"version": "old"}}\n');
    g.write(sync(-1));
    await until(() => g.log.length === 2, 'the log');
    assert.match(g.log[0], /version 11\.0\.5/);
  },

  async 'no answer for a while: said once, the page goes on asking'() {
    let paused = true;
    const g = guest({ 'guest-sync-delimited': ({ id }) => (paused ? undefined : id) }, { options: { timer: (f, ms) => setTimeout(f, ms === 30 ? 30 : ms / 200) } });
    g.agent.opened(true);
    await until(() => g.syncs > 5, 'more tries');
    assert.deepEqual(g.log, ['warn: the guest\'s agent: it doesn\'t answer']);
    paused = false;
    await until(() => g.log.length === 3, 'the address');
    assert.match(g.log[2], /10\.0\.2\.15/);
    // Looked at again: nothing new, nothing said.
    await g.agent.look();
    assert.equal(g.log.length, 3);
  },

  async 'a paused machine: a command waits for it to go on, and the page looks again'() {
    const g = guest();
    g.agent.opened(true);
    await until(() => g.log.length === 2, 'the log');
    const { post } = g.agent;
    const held = [];
    g.agent.post = (m) => held.push(m);
    let paused = true;
    g.agent.paused = () => paused;
    const asked = g.agent.command('guest-get-host-name');
    await turn(100);
    paused = false;
    g.agent.goesOn();
    g.agent.post = post;
    held.forEach(post);
    assert.deepEqual(await asked, { 'host-name': 'wasm-vm' });
    const n = g.asked.length;
    await until(() => g.asked.length >= n + 4, 'another look');
    assert.equal(g.syncs, 1);
    // One that goes on and still says nothing has its time from then.
    g.agent.post = () => {};
    await assert.rejects(g.agent.command('guest-ping'), /no answer/);
  },

  async 'no answer: one try for a command'() {
    const g = guest({ 'guest-sync-delimited': () => undefined });
    g.agent.opened(true);
    await until(() => g.log.length > 0, 'the log');
    assert.deepEqual(g.log, ['warn: the guest\'s agent: it doesn\'t answer']);
    assert.equal(g.syncs, 3);
    await assert.rejects(g.agent.shutdown('powerdown'), /doesn't answer/);
    assert.equal(g.syncs, 4);
    assert.ok(!g.asked.includes('guest-shutdown'));
    assert.equal(g.agent.isReady, false);
  },

  async 'garbage: the command fails, and the next one finds the place again'() {
    for (const garbage of ['hello\n', '{"return": \n', '[1]\n', '{"error": "no"}\n', '{}\n', 'null\n', `${'['.repeat(40)}${']'.repeat(40)}\n`]) {
      const g = guest({ 'guest-ping': (_, me) => (me.write(garbage), undefined), 'guest-get-time': 5 });
      g.agent.opened(true);
      await until(() => g.log.length === 2, 'the log');
      await assert.rejects(g.agent.command('guest-ping'), /makes no sense/, garbage);
      assert.equal(g.agent.isReady, false);
      assert.equal(await g.agent.command('guest-get-time'), 5);
      assert.equal(g.syncs, 2);
    }
  },

  async 'an answer that never ends, and one that comes too late'() {
    const g = guest({ 'guest-ping': (_, me) => {
      for (let i = 0; i < 40 && me.agent.waiting; i++) me.write(new Uint8Array(50_000).fill(0x20));
    }, 'guest-get-time': 7, 'guest-late': () => undefined });
    g.agent.opened(true);
    await until(() => g.log.length === 2, 'the log');
    await assert.rejects(g.agent.command('guest-ping'), /too long/);
    assert.equal(g.agent.lineBytes <= 1 << 21, true);
    const late = assert.rejects(g.agent.command('guest-late'), /no answer to guest-late within/);
    const after = g.agent.command('guest-get-time');
    await late;
    g.write('{"return": "late"}\n');
    assert.equal(await after, 7);
    // What comes unasked is nobody's answer.
    g.write('{"return": 1}\n');
    assert.equal(await g.agent.command('guest-get-time'), 7);
  },

  async 'a command the agent may not run'() {
    const g = guest({ 'guest-get-osinfo': () => {
      throw new Error('Command guest-get-osinfo has been disabled: the command is not allowed\u202e\n');
    } });
    g.agent.opened(true);
    await until(() => g.log.length === 2, 'the log');
    assert.equal(g.agent.info.system, '');
    await assert.rejects(g.agent.command('guest-get-osinfo'), (e) => e.refused && e.message === 'the agent said no to guest-get-osinfo: Command guest-get-osinfo has been disabled: the command is not allowed');
    assert.equal(g.syncs, 1);
  },

  async 'the shutdown: no answer is a yes, so is a port that closes, an error is a no'() {
    const g = guest({ 'guest-shutdown': () => undefined });
    g.agent.opened(true);
    await until(() => g.log.length === 2, 'the log');
    await g.agent.shutdown('powerdown');
    assert.deepEqual(JSON.parse(g.raw), { execute: 'guest-shutdown', arguments: { mode: 'powerdown' } });
    const again = g.agent.shutdown('reboot');
    await until(() => JSON.parse(g.raw).arguments?.mode === 'reboot', 'the second one');
    g.agent.opened(false);
    await again;
    await assert.rejects(g.agent.shutdown('powerdown'), /no agent runs/);
    const no = guest({ 'guest-shutdown': () => {
      throw new Error('child process has failed to shutdown');
    } });
    no.agent.opened(true);
    await until(() => no.log.length === 2, 'the log');
    await assert.rejects(no.agent.shutdown('powerdown'), /failed to shutdown/);
  },

  async 'the clock after a resume: set if it is off, whatever the agent says of the hardware clock'() {
    let behind = 3_600_000;
    let sets = 0;
    const time = { 'guest-get-time': () => (Date.now() - behind) * 1e6, 'guest-set-time': ({ time: t }) => {
      sets++;
      behind = Date.now() - t / 1e6;
      throw new Error('hwclock failed to set hardware clock to system time');
    } };
    const g = guest(time);
    g.agent.resumed();
    g.agent.opened(true);
    await until(() => g.log.length === 3, 'the log');
    assert.equal(g.log[0], 'info: set the guest\'s clock: it was 3600 s behind');
    assert.match(g.asked.join(), /guest-get-time,guest-set-time,guest-get-time/);
    // Right already: not touched.
    g.agent.resumed();
    await turn(20);
    assert.equal(sets, 1);
    // One that can't be set.
    const no = guest({ 'guest-get-time': 1e18, 'guest-set-time': () => {
      throw new Error('not allowed');
    } });
    no.agent.opened(true);
    await until(() => no.log.length === 2, 'the log');
    no.agent.resumed();
    await until(() => no.log.length === 3, 'the warning');
    assert.match(no.log[2], /^warn: the guest's clock is off by -\d+ s and couldn't be set: .*not allowed$/);
  },

  'the guest\'s text and lists, whatever they are'() {
    assert.equal(text('a\u001b[31mb\u0000\u202e\nc'), 'a [31mb c');
    assert.equal(text('x'.repeat(200), 10), `${'x'.repeat(10)}...`);
    for (const v of [null, undefined, 5, {}, []]) assert.equal(text(v), '');
    for (const v of [null, 5, {}, 'x', [null, 5, []]]) assert.deepEqual(interfacesOf(v), []);
    const odd = interfacesOf([{ name: 5, 'hardware-address': '<b>', 'ip-addresses': [null, { 'ip-address': '<img src=x>' }, { 'ip-address': 5 }, { 'ip-address': '10.0.0.1', prefix: '24' }] }]);
    assert.deepEqual(odd, [{ name: '', mac: null, addresses: ['10.0.0.1'] }]);
    const many = interfacesOf(Array(5000).fill({ name: 'e', 'ip-addresses': Array(5000).fill({ 'ip-address': '10.0.0.1', prefix: 8 }) }));
    assert.equal(many.length * many[0].addresses.length, 1024);
    assert.deepEqual(addressesOf([{ addresses: ['fd00::1/64', '127.0.0.1/8', '::1/128', 'fe80::1/64', '169.254.1.1/16', '10.0.2.15/24'] }]), ['10.0.2.15', 'fd00::1']);
    assert.deepEqual(parse('{"a": "[[[\\"[[", "b": [{}]}'), { a: '[[["[[', b: [{}] });
    assert.throws(() => parse('['.repeat(1 << 20)), /too deep/);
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
