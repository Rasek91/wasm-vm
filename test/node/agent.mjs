// The page's side of the QEMU guest agent (web/agent.js) against guests that answer as qemu-ga does,
// in pieces, with an older command's answer still on its way, with garbage, too much, or never: what
// the page shows, the shutdown, the clock, and the sync that finds the place again; commands run there
// (exit codes, much output, one that is stopped, one the agent may not run) and files copied both ways.
// Part of `zig build test`:
//   node test/node/agent.mjs
import assert from 'node:assert/strict';
import { addressesOf, blockedOf, GuestAgent, interfacesOf, parse, READ, RUN, text } from '../../web/agent.js';
import { endText, nameOf, outputText, targetOf } from '../../web/agentpanel.js';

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
          reply = { error: { class: e.class ?? 'GenericError', desc: e.message } };
        }
        const out = encoder.encode(`${JSON.stringify(reply)}\n`);
        g.write(execute === 'guest-sync-delimited' ? Uint8Array.of(0xff, ...out) : out);
      });
    }
  });
  g.agent = agent;
  return g;
}
// One that runs `commands` ({ polls: how often it still runs, exitcode, signal, out, err }) and has files.
function files(answers = {}) {
  const base64 = (v) => Buffer.from(v).toString('base64');
  const file = (g, handle) => {
    if (!g.handles.has(handle)) throw new Error(`handle '${handle}' has not been found`);
    return g.handles.get(handle);
  };
  let next = 1000;
  let pid = 100;
  const g = guest({
    'guest-exec': (args, me) => {
      me.started.push(args);
      me.running.set(pid, { polls: 0, ...me.commands[args.arg[2]] });
      return { pid: pid++ };
    },
    'guest-exec-status': (args, me) => {
      const c = me.running.get(args.pid);
      if (c.polls-- > 0) return { exited: false };
      if (c.raw) {
        const piece = new Uint8Array(1 << 20).fill(0x61);
        for (let i = 0; i < 64 && me.agent.waiting; i++) me.agent.output(piece);
        return undefined;
      }
      return { exited: true, exitcode: c.exitcode, signal: c.signal, ...(c.out && { 'out-data': base64(c.out) }), ...(c.err && { 'err-data': base64(c.err) }), 'out-truncated': c['out-truncated'] };
    },
    'guest-file-open': ({ path, mode }, me) => {
      if (mode === 'w') me.disk[path] = new Uint8Array(0);
      else if (!me.disk[path]) throw new Error(`failed to open file '${path}' (mode: 'r'): No such file or directory`);
      me.handles.set(next, { path, at: 0 });
      return next++;
    },
    'guest-file-close': ({ handle }, me) => (file(me, handle), me.handles.delete(handle), {}),
    'guest-file-seek': ({ handle, offset, whence }, me) => {
      const f = file(me, handle);
      f.at = whence === 2 ? me.disk[f.path].length + offset : offset;
      return { position: f.at, eof: false };
    },
    'guest-file-read': ({ handle, count }, me) => {
      const f = file(me, handle);
      if (me.endless) return { count, 'buf-b64': base64(new Uint8Array(count)), eof: false };
      const bytes = me.disk[f.path].subarray(f.at, f.at + count);
      f.at += bytes.length;
      return { count: bytes.length, 'buf-b64': base64(bytes), eof: bytes.length < count };
    },
    // (Not all of it at once.)
    'guest-file-write': ({ handle, 'buf-b64': data }, me) => {
      const f = file(me, handle);
      const bytes = new Uint8Array(Buffer.from(data, 'base64')).subarray(0, 150_000);
      me.disk[f.path] = new Uint8Array([...me.disk[f.path], ...bytes]);
      return { count: bytes.length, eof: false };
    },
    'guest-file-flush': (_, me) => {
      if (me.full) throw new Error('No space left on device');
      return {};
    },
    ...answers,
  }, { options: { syncMs: 1000, replyMs: 2000 } });
  return Object.assign(g, { commands: {}, started: [], running: new Map(), disk: {}, handles: new Map() });
}
const ready = async (g) => {
  g.agent.opened(true);
  await until(() => g.log.length === 2, 'the log');
};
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

  async 'a command: its exit code and output, once it ends'() {
    const g = files();
    await ready(g);
    g.commands['ls /nope'] = { polls: 3, exitcode: 2, err: 'ls: /nope: No such file\n' };
    const r = await g.agent.run('ls /nope');
    assert.deepEqual([r.code, r.signal, r.truncated, r.out.length, decoder.decode(r.err)], [2, null, false, 0, 'ls: /nope: No such file\n']);
    assert.equal(g.asked.filter((c) => c === 'guest-exec-status').length, 4);
    assert.deepEqual(g.started.slice(0, 1).map((a) => [a.path, a.arg[0], a.arg[2], a['capture-output'], 'input-data' in a]), [['/bin/sh', '-c', 'ls /nope', true, false]]);
    // With input, and ended by a signal.
    g.commands.cat = { polls: 0, signal: 9, out: 'x' };
    const k = await g.agent.run('cat', { input: 'h\u00e9' });
    assert.deepEqual([k.code, k.signal, g.started[1]['input-data']], [null, 9, btoa('h\u00c3\u00a9')]);
    // Much output: 16 MiB in one answer, in pieces.
    const much = new Uint8Array(16 << 20).fill(0x61);
    g.commands.yes = { polls: 1, exitcode: 0, out: much, 'out-truncated': true };
    const y = await g.agent.run('yes');
    assert.deepEqual([y.code, y.out.length, y.truncated, y.out[y.out.length - 1]], [0, much.length, true, 0x61]);
    // More than the agent ever keeps isn't its answer.
    g.commands.no = { polls: 0, exitcode: 0, out: 'a', raw: true };
    await assert.rejects(g.agent.run('no'), /too long/);
  },

  async 'a long answer: as long as it comes, but not forever'() {
    let pieces = 0;
    let every = 25;
    const g = files({ 'guest-exec-status': (_, me) => {
      const write = () => {
        if (pieces-- > 0) {
          me.write(' ');
          setTimeout(write, every);
        } else if (pieces === -1) me.write('{"return": {"exited": true, "exitcode": 3}}\n');
      };
      write();
      return undefined;
    } });
    await ready(g);
    g.agent.replyMs = 60;
    pieces = 8;
    assert.equal((await g.agent.run('x')).code, 3);
    pieces = 1000;
    every = 5;
    const t0 = performance.now();
    await assert.rejects(g.agent.run('x'), /no answer to guest-exec-status/);
    assert.ok(performance.now() - t0 < 2000);
    pieces = 0;
  },

  async 'a command that is stopped: ended in the guest, or left there'() {
    const g = files();
    await ready(g);
    const control = new AbortController();
    g.commands['sleep 100'] = { polls: Infinity, exitcode: 0 };
    const run = g.agent.run('sleep 100', { signal: control.signal });
    await until(() => g.asked.includes('guest-exec-status'), 'its start');
    control.abort();
    await assert.rejects(run, { name: 'AbortError' });
    assert.match(g.started[1].arg[1], /^kill -TERM -100 /);
    const polls = g.asked.filter((c) => c === 'guest-exec-status').length;
    assert.ok(polls < 12, `${polls} polls`);
    // Before it starts: nothing runs.
    await assert.rejects(g.agent.run('ls', { signal: control.signal }), { name: 'AbortError' });
    assert.equal(g.started.length, 2);
  },

  async 'answers about a command that make no sense'() {
    for (const pid of [undefined, '5', -1, 0, 1, 1.5]) {
      const g = guest({ 'guest-exec': { pid } });
      await ready(g);
      await assert.rejects(g.agent.run('ls'), /makes no sense/, String(pid));
      assert.ok(!g.asked.includes('guest-exec-status'));
    }
    for (const status of [5, null, { exited: true, 'out-data': '***' }, { exited: true, 'out-data': 5 }]) {
      const g = guest({ 'guest-exec': { pid: 7 }, 'guest-exec-status': status });
      await ready(g);
      await assert.rejects(g.agent.run('ls'), /makes no sense/);
    }
  },

  async 'what the agent\'s settings don\'t allow'() {
    const no = (name) => () => {
      throw Object.assign(new Error(`Command ${name} has been disabled: the command is not allowed`), { class: 'CommandNotFound' });
    };
    const list = [...RUN, ...READ].map((name) => ({ name, enabled: !name.startsWith('guest-exec') }));
    const g = guest({ 'guest-info': { version: '9', supported_commands: list }, 'guest-exec': no('guest-exec'), 'guest-file-open': no('guest-file-open') });
    await ready(g);
    assert.deepEqual(g.agent.info.blocked, ['guest-exec', 'guest-exec-status', 'guest-file-write']);
    for (const p of [g.agent.run('ls'), g.agent.readFile('/a'), g.agent.writeFile('/a', 'x'), g.agent.hasFile('/a')]) {
      await assert.rejects(p, (e) => e.blocked && /doesn't allow guest-(exec|file-open)\. Fedora, RHEL .*\/etc\/sysconfig\/qemu-ga/.test(e.message));
    }
    assert.deepEqual(blockedOf({}, RUN), []);
    assert.deepEqual(blockedOf({ supported_commands: ['x', { name: 'guest-exec' }] }, RUN), ['guest-exec-status']);
  },

  async 'files both ways, in pieces, closed whatever happens'() {
    const g = files();
    await ready(g);
    const data = new Uint8Array(500_000).map((_, i) => i * 7);
    const seen = [];
    await g.agent.writeFile('/root/a', new Blob([data]), { progress: (at, total) => seen.push([at, total]) });
    assert.deepEqual(g.disk['/root/a'], data);
    assert.deepEqual([seen[0], seen.at(-1), seen.length > 3], [[0, 500_000], [500_000, 500_000], true]);
    assert.equal(g.handles.size, 0);
    const back = await g.agent.readFile('/root/a');
    assert.deepEqual(new Uint8Array(await back.arrayBuffer()), data);
    // (Made by the shell first, where the agent may run one: the agent's own are for everybody to write.)
    assert.equal(g.started[0].arg[2], 'umask 022; [ -e \'/root/a\' ] || : > \'/root/a\'');
    await g.agent.writeFile('/it\'s $(x)', 'x');
    assert.equal(g.started[1].arg[2], 'umask 022; [ -e \'/it\'\\\'\'s $(x)\' ] || : > \'/it\'\\\'\'s $(x)\'');
    await g.agent.writeFile('/empty', '');
    assert.equal((await g.agent.readFile('/empty')).size, 0);
    assert.deepEqual([await g.agent.hasFile('/empty'), await g.agent.hasFile('/nope')], [true, false]);
    await assert.rejects(g.agent.readFile('/nope'), /No such file/);
    await assert.rejects(g.agent.readFile('/root/a', { max: 400_000 }), /bigger than/);
    // A file that says nothing of its size and never ends.
    g.agent.command = ((command) => function (name, args, o) {
      return name === 'guest-file-seek' ? Promise.resolve({ position: 0 }) : command.call(this, name, args, o);
    })(g.agent.command);
    g.endless = true;
    await assert.rejects(g.agent.readFile('/root/a', { max: 2_000_000 }), /bigger than/);
    g.endless = false;
    // Cancelled, and a full disk.
    const control = new AbortController();
    await assert.rejects(g.agent.readFile('/root/a', { signal: control.signal, progress: (at) => at > 0 && control.abort() }), { name: 'AbortError' });
    g.full = true;
    await assert.rejects(g.agent.writeFile('/b', 'x'), /No space left/);
    assert.equal(g.handles.size, 0);
  },

  async 'answers about a file that make no sense'() {
    const answers = [{ 'guest-file-open': 'x' }, { 'guest-file-read': { count: 5, 'buf-b64': 'YQ==', eof: true } }, { 'guest-file-read': null },
      { 'guest-file-read': { count: 300_000, 'buf-b64': btoa('a'.repeat(300_000)), eof: false } }];
    for (const a of answers) {
      const g = files(a);
      await ready(g);
      g.disk['/a'] = new Uint8Array(5);
      await assert.rejects(g.agent.readFile('/a'), /makes no sense/);
      assert.equal(g.handles.size, 0);
    }
    for (const count of [0, -1, 9, '1']) {
      const g = files({ 'guest-file-write': { count } });
      await ready(g);
      await assert.rejects(g.agent.writeFile('/a', 'x'), /makes no sense/);
      assert.equal(g.handles.size, 0);
    }
  },

  'what the panel shows of a command and a file'() {
    assert.deepEqual(outputText(encoder.encode('\u001b[1;31ma\u001b[0m\tb\r\nc\u0000\u202e\u0007<b>\n')), { text: 'a\tb\nc<b>\n', cut: false });
    assert.deepEqual(outputText(encoder.encode('0123456789'), 4), { text: '6789', cut: true });
    const end = { code: 0, signal: null, out: new Uint8Array(1), err: new Uint8Array(0), truncated: false };
    assert.equal(endText(end, 1234), 'exit code 0 after 1.2 s');
    assert.equal(endText({ ...end, code: null, signal: 15, out: end.err }, 0), 'ended by signal 15 after 0.0 s, printed nothing');
    assert.match(endText({ ...end, truncated: true }, 0), /first 16 MiB/);
    assert.deepEqual([targetOf('', 'a b'), targetOf('/tmp/', 'a'), targetOf('/tmp/x', 'a')], ['/root/a b', '/tmp/a', '/tmp/x']);
    assert.deepEqual([nameOf('/etc/os-release'), nameOf('/'), nameOf('a/')], ['os-release', 'file', 'a']);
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
