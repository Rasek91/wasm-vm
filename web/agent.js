// The QEMU guest agent (the distributions' package qemu-guest-agent) as the page's helper in the
// guest: its IP addresses and system on the page, a clean power off and reboot, the time set after a
// resume, a command run there and files copied both ways (agentpanel.js). The page has the host's end of its port, org.qemu.guest_agent.0 (virtio-console:
// engine/dev/virtio/console.zig agent_port); worker.js says when a program in the guest has it open.
//
// The protocol (qga/qapi-schema.json): a line of JSON each way, {"execute": <name>, "arguments": {}},
// then {"return": <value>} or {"error": {"class", "desc"}}, one command at a time. An answer doesn't
// say what it answers, so before the first command, and after one that got no proper answer in time,
// `sync` finds the place again: guest-sync-delimited sends a number back after a 0xFF byte (never
// part of UTF-8), and everything before that is an older answer's rest. The 0xFF the page sends first
// does the same for the agent's reader.
//
// Everything that comes is the guest's word: any program there can open the port. So a line has a
// size, its JSON a depth, a list a length, and `text` takes out what isn't printable; the page shows it
// as text only, and decides nothing by it but what it asks the guest next.
//
// window.vmAgent for scripts in this page (nothing in a URL, and no page around this one, gets to it):
// .ready (the agent answers), .info (below), .refresh(), .shutdown('powerdown' or 'reboot'),
// .run(command, options), .readFile(path, options), .writeFile(path, data, options): each below.

const SYNC_MS = 10_000;
const SYNCS = 3;
const REPLY_MS = 30_000;
const LONGER = 10;
const SHUTDOWN_MS = 5000; // guest-shutdown answers only if it failed
const MAX_LINE = 1 << 20; // bytes of an answer
const MAX_DEPTH = 32;
const MAX_INTERFACES = 32;
const MAX_ADDRESSES = 32; // per interface
const LOOK_AGAIN_MS = [2000, 5000, 10_000, 20_000, 40_000, 60_000]; // (see `look`)
const CLOCK_OFF_MS = 2000;
// The agent keeps 16 MiB of a command's output, and of its errors: base64 in one answer.
const MAX_OUTPUT_LINE = 46 << 20;
const MAX_FILE = 1 << 30; // of a file read from the guest
const CHUNK = 192 << 10; // bytes of a file per command: a power off waits for one at most
const POLL_MS = [50, 100, 200, 400, 1000]; // for a command's end
// What `run` and the files need: `info.blocked` has those the agent's settings don't allow.
export const RUN = ['guest-exec', 'guest-exec-status'];
export const READ = ['guest-file-open', 'guest-file-read', 'guest-file-close'];
export const WRITE = ['guest-file-open', 'guest-file-write', 'guest-file-close'];

// The guest's text for the page: one line of printable characters, `max` at most.
export function text(value, max = 100) {
  if (typeof value !== 'string') return '';
  const clean = value.slice(0, 8 * max).replace(/[\p{C}\p{Zl}\p{Zp}]+/gu, ' ').trim();
  return clean.length > max ? `${clean.slice(0, max)}...` : clean;
}

// JSON with arrays and objects `MAX_DEPTH` deep at most; throws for anything else.
export function parse(line) {
  let depth = 0;
  let quoted = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (quoted) {
      if (c === '\\') i++;
      else if (c === '"') quoted = false;
    } else if (c === '"') quoted = true;
    else if (c === '[' || c === '{') {
      if (++depth > MAX_DEPTH) throw new Error('it is nested too deep');
    } else if (c === ']' || c === '}') depth--;
  }
  return JSON.parse(line);
}

const isObject = (v) => typeof v === 'object' && v !== null && !Array.isArray(v);
const isAddress = (ip) => typeof ip === 'string' && (/^\d{1,3}(\.\d{1,3}){3}$/.test(ip) || (/^[0-9a-f:.]{2,45}$/i.test(ip) && ip.includes(':')));

// guest-network-get-interfaces' answer: [{ name, mac, addresses: ['10.0.2.15/24', ...] }].
export function interfacesOf(value) {
  if (!Array.isArray(value)) return [];
  return value.slice(0, MAX_INTERFACES).filter(isObject).map((i) => ({
    name: text(i.name, 32),
    mac: /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/i.test(i['hardware-address']) ? i['hardware-address'] : null,
    addresses: (Array.isArray(i['ip-addresses']) ? i['ip-addresses'] : []).slice(0, MAX_ADDRESSES)
      .filter((a) => isObject(a) && isAddress(a['ip-address']))
      .map((a) => `${a['ip-address']}${Number.isInteger(a.prefix) && a.prefix >= 0 && a.prefix <= 128 ? `/${a.prefix}` : ''}`),
  }));
}

// The addresses others reach the guest at: not the loopback's, nor the link-local ones. IPv4 first.
export function addressesOf(interfaces) {
  const all = interfaces.flatMap((i) => i.addresses).map((a) => a.split('/')[0]).filter((a) => !/^(127\.|169\.254\.|::1$|fe[89ab])/i.test(a));
  return [...all.filter((a) => !a.includes(':')), ...all.filter((a) => a.includes(':'))];
}

// The commands of `names` that an agent with this guest-info answer doesn't run: switched off in its
// settings, or not known to it (an older one's list has no `enabled`).
export function blockedOf(about, names) {
  const list = Array.isArray(about?.supported_commands) ? about.supported_commands.filter(isObject) : [];
  if (list.length === 0) return [];
  const runs = new Set(list.filter((c) => c.enabled !== false).map((c) => c.name));
  return names.filter((name) => !runs.has(name));
}

export const blockedText = (name) => `the guest's agent doesn't allow ${name}. Fedora, RHEL and others block it by default: ` +
  'allow it in the guest, in /etc/sysconfig/qemu-ga, and restart qemu-guest-agent';

// An answer that says no (`refused`), also because the agent may not run that command (`blocked`), or
// none (in time, or that makes sense).
export class AgentError extends Error {
  constructor(message, refused = false, blocked = false) {
    super(message);
    this.refused = refused;
    this.blocked = blocked;
  }
}

const nonsense = (name) => new AgentError(`the answer to ${name} makes no sense`);

function fromBase64(value, name) {
  if (value === undefined) return new Uint8Array(0);
  try {
    if (typeof value !== 'string') throw nonsense(name);
    const chars = atob(value);
    const bytes = new Uint8Array(chars.length);
    for (let i = 0; i < chars.length; i++) bytes[i] = chars.charCodeAt(i);
    return bytes;
  } catch {
    throw nonsense(name);
  }
}

function toBase64(bytes) {
  let chars = '';
  for (let i = 0; i < bytes.length; i += 0x2000) chars += String.fromCharCode(...bytes.subarray(i, i + 0x2000));
  return btoa(chars);
}

const isHandle = (v) => Number.isSafeInteger(v) && v >= 0;

export class GuestAgent {
  // `log(level, text)`: the page's event log. The rest is for the tests (`timer`: setTimeout).
  constructor({ log = () => {}, timer = (f, ms) => setTimeout(f, ms), syncMs = SYNC_MS, replyMs = REPLY_MS, shutdownMs = SHUTDOWN_MS } = {}) {
    Object.assign(this, { log, timer, syncMs, replyMs, shutdownMs });
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
    this.lastId = 0;
    this.paused = () => false; // whether the machine is, and can't answer (main.js sets it)
    this.wentOn = 0; // how often it went on
    this.onchange = () => {}; // `open` or `info` is another (agentpanel.js)
    this.start(null, null);
    const self = this;
    if (typeof window !== 'undefined') {
      window.vmAgent = {
        get ready() {
          return self.isReady;
        },
        get info() {
          return self.info;
        },
        refresh: () => this.refresh(),
        shutdown: (mode) => this.shutdown(mode),
        run: (command, options) => this.run(command, options),
        readFile: (path, options) => this.readFile(path, options),
        writeFile: (path, data, options) => this.writeFile(path, data, options),
      };
    }
  }

  // The machine started (null: it stopped): the guest's port is `port`, which `post(message)` reaches.
  start(port, post) {
    Object.assign(this, { port, post });
    this.info = null; // { version, host, system, kernel, interfaces, addresses, blocked }
    this.clockDue = false;
    this.opened(false);
  }

  // A program in the guest opened the port, or closed it.
  opened(on) {
    this.open = on;
    this.session = {}; // (what an older one waited for doesn't count)
    this.isReady = false; // the agent answers: the next command needs no sync
    this.deaf = false; // it answered no sync so far: one try is enough
    this.fail(new AgentError('the guest closed the agent\'s port'));
    this.line = [];
    this.lineBytes = 0;
    this.queue = Promise.resolve();
    this.onchange();
    if (on) this.look();
  }

  // The machine was paused and goes on: what the page knows of the guest may be old.
  goesOn() {
    this.wentOn++;
    if (this.open) this.look();
  }

  // What the page shows of the guest, now and a few more times while the agent doesn't answer (the
  // guest may be busy with its boot) or the guest has no address yet. Logs what is new.
  async look() {
    const { session } = this;
    const looking = (this.looking = {});
    const current = () => this.session === session && this.looking === looking;
    for (let n = 0; ; n++) {
      try {
        await this.refresh();
        if (!current()) return;
        const { version, system, addresses } = this.info;
        this.say('info', `the guest's agent answers${version ? ` (version ${version})` : ''}${system ? `: ${system}` : ''}`);
        if (addresses.length > 0) {
          this.say('info', `the guest's address: ${addresses.join(', ')}`);
          return;
        }
      } catch (e) {
        if (current()) this.say('warn', `the guest's agent: ${e.message}`);
      }
      if (n === LOOK_AGAIN_MS.length || !current()) return;
      await new Promise((resolve) => this.timer(resolve, LOOK_AGAIN_MS[n]));
      if (!current()) return;
    }
  }

  // Logs `line`, once a session.
  say(level, line) {
    if (this.session.said?.has(line)) return;
    (this.session.said ??= new Set()).add(line);
    this.log(level, line);
  }

  // Asks for everything in `info` again. A question the agent doesn't know, or may not answer, leaves
  // its place empty.
  async refresh() {
    const ask = (name) => this.command(name).catch((e) => {
      if (e.refused) return null;
      throw e;
    });
    const about = await ask('guest-info');
    const host = await ask('guest-get-host-name');
    const os = await ask('guest-get-osinfo');
    const interfaces = interfacesOf(await ask('guest-network-get-interfaces'));
    this.info = {
      version: text(about?.version, 20),
      host: text(host?.['host-name'], 64),
      system: text(os?.['pretty-name']) || text(os?.name),
      kernel: text(os?.['kernel-release'], 64),
      interfaces,
      addresses: addressesOf(interfaces),
      blocked: blockedOf(about, [...new Set([...RUN, ...READ, ...WRITE])]),
    };
    this.onchange();
    await this.setClock();
    return this.info;
  }

  // Shuts the guest down cleanly: 'powerdown' or 'reboot'. Resolves once it's asked; throws if the
  // agent isn't there, doesn't answer or says that it failed.
  async shutdown(mode) {
    const { session } = this;
    try {
      await this.command('guest-shutdown', { mode }, { silentMs: this.shutdownMs });
    } catch (e) {
      // (The port closing is the shutdown stopping the agent.)
      if (e.refused || this.session === session || !this.asked) throw e;
    }
  }

  // The guest's clock may be behind (a resumed snapshot's, main.js): set to the page's as soon as the
  // agent answers, if it is off.
  resumed() {
    this.clockDue = true;
    if (this.isReady) this.setClock().catch((e) => this.log('warn', `the guest's clock: ${e.message}`));
  }

  async setClock() {
    if (!this.clockDue) return;
    this.clockDue = false;
    try {
      const off = async () => Number(await this.command('guest-get-time')) / 1e6 - Date.now();
      const before = await off();
      if (!Number.isFinite(before) || Math.abs(before) < CLOCK_OFF_MS) return;
      // (It writes the guest's hardware clock too, and says so if only that failed: what counts is the time after.)
      let why = null;
      await this.command('guest-set-time', () => `{"time":${BigInt(Date.now()) * 1_000_000n}}`).catch((e) => {
        if (!e.refused) throw e;
        why = e.message;
      });
      const after = await off();
      if (Math.abs(after) < CLOCK_OFF_MS) this.log('info', `set the guest's clock: it was ${Math.round(Math.abs(before) / 1000)} s ${before < 0 ? 'behind' : 'ahead'}`);
      else this.log('warn', `the guest's clock is off by ${Math.round(after / 1000)} s and couldn't be set${why ? `: ${why}` : ''}`);
    } catch (e) {
      if (e.refused) return;
      this.clockDue = true;
      throw e;
    }
  }

  // Runs `command` in the guest's /bin/sh, as the agent (root), and waits for its end. `input`: bytes or
  // text for its standard input; `signal`: an AbortSignal that ends it, with what it started. Returns
  // { code, signal, out, err, truncated }: its exit code, or the number of the signal that ended it (the
  // other is null), what it printed (bytes: the guest's word), and whether the agent left some of that
  // out (after 16 MiB each).
  async run(command, { input = null, signal = null } = {}) {
    signal?.throwIfAborted();
    // (In a session of its own, so that its whole process group can be ended.)
    const sh = 'command -v setsid >/dev/null && exec setsid /bin/sh -c "$0"; exec /bin/sh -c "$0"';
    const args = { path: '/bin/sh', arg: ['-c', sh, String(command)], 'capture-output': true };
    if (input !== null) args['input-data'] = toBase64(typeof input === 'string' ? this.encoder.encode(input) : input);
    const started = await this.command('guest-exec', args);
    const pid = started?.pid;
    if (!Number.isSafeInteger(pid) || pid <= 1) throw nonsense('guest-exec');
    const status = async () => {
      const s = await this.command('guest-exec-status', { pid }, { max: MAX_OUTPUT_LINE, long: true });
      if (!isObject(s)) throw nonsense('guest-exec-status');
      return s;
    };
    let ended = false; // (one that goes on after SIGTERM isn't waited for)
    for (let n = 0; ; n++) {
      const s = await status();
      if (s.exited === true) {
        signal?.throwIfAborted();
        const number = (v) => (Number.isSafeInteger(v) ? v : null);
        return { code: number(s.exitcode), signal: number(s.signal), out: fromBase64(s['out-data'], 'guest-exec-status'), err: fromBase64(s['err-data'], 'guest-exec-status'),
          truncated: s['out-truncated'] === true || s['err-truncated'] === true };
      }
      if (ended && n === POLL_MS.length) signal.throwIfAborted();
      if (signal?.aborted && !ended) {
        ended = true;
        const kill = `kill -TERM -${pid} 2>/dev/null || kill -TERM ${pid}`;
        await this.command('guest-exec', { path: '/bin/sh', arg: ['-c', kill] });
        n = 0;
      }
      await this.pause(POLL_MS[Math.min(n, POLL_MS.length - 1)], signal);
    }
  }

  // Waits `ms`, or until `signal` aborts.
  pause(ms, signal) {
    return new Promise((resolve) => {
      if (!signal?.aborted) signal?.addEventListener('abort', resolve, { once: true });
      this.timer(() => {
        signal?.removeEventListener('abort', resolve);
        resolve();
      }, ms);
    });
  }

  // The guest's file at `path`, as a Blob. `progress(bytes, total)`: `total` is null where the guest
  // doesn't know it (/proc); `signal`: an AbortSignal.
  async readFile(path, { signal = null, progress = () => {}, max = MAX_FILE } = {}) {
    return this.withFile(path, 'r', signal, async (handle) => {
      const seek = async (offset, whence) => (await this.command('guest-file-seek', { handle, offset, whence }))?.position;
      // (Not every file has an end to look for, nor every agent the command.)
      const size = await seek(0, 2).catch((e) => {
        if (!e.refused) throw e;
        return null;
      });
      if (size !== null) await seek(0, 0);
      const total = Number.isSafeInteger(size) && size > 0 ? size : null;
      const tooBig = () => new AgentError(`${text(path, 200)} is bigger than ${Math.floor(max / (1 << 20))} MiB`);
      if (total > max) throw tooBig();
      const pieces = [];
      let at = 0;
      progress(at, total);
      for (;;) {
        signal?.throwIfAborted();
        const r = await this.command('guest-file-read', { handle, count: CHUNK }, { long: true });
        const bytes = fromBase64(r?.['buf-b64'], 'guest-file-read');
        if (!isObject(r) || r.count !== bytes.length || bytes.length > CHUNK) throw nonsense('guest-file-read');
        at += bytes.length;
        if (at > max) throw tooBig();
        if (bytes.length > 0) pieces.push(new Blob([bytes]));
        progress(at, total);
        if (r.eof === true || bytes.length === 0) return new Blob(pieces);
      }
    });
  }

  // Writes `data` (a Blob or File, bytes or text) to the guest's file at `path`, in place of what is
  // there. If it fails or `signal` aborts, a part of it is there. `progress(bytes, total)`.
  async writeFile(path, data, { signal = null, progress = () => {} } = {}) {
    const blob = data instanceof Blob ? data : new Blob([data]);
    // (A file the agent makes is one every user of the guest may write to: so the shell makes it, if the
    // agent may run one. If that fails, opening it says why.)
    const quoted = `'${path.replaceAll('\'', '\'\\\'\'')}'`;
    await this.run(`umask 022; [ -e ${quoted} ] || : > ${quoted}`, { signal }).catch((e) => {
      if (!e.blocked) throw e;
    });
    await this.withFile(path, 'w', signal, async (handle) => {
      progress(0, blob.size);
      for (let at = 0; at < blob.size;) {
        const bytes = new Uint8Array(await blob.slice(at, at + CHUNK).arrayBuffer());
        signal?.throwIfAborted();
        const r = await this.command('guest-file-write', { handle, 'buf-b64': toBase64(bytes) }, { long: true });
        if (!Number.isSafeInteger(r?.count) || r.count <= 0 || r.count > bytes.length) throw nonsense('guest-file-write');
        at += r.count;
        progress(at, blob.size);
      }
      // (A full disk may only show now.)
      await this.command('guest-file-flush', { handle });
    });
  }

  // Whether the guest has something at `path` that the agent can open.
  async hasFile(path) {
    return this.withFile(path, 'r', null, async () => true).catch((e) => {
      if (e.refused && !e.blocked) return false;
      throw e;
    });
  }

  // Opens `path`, gives `use` its handle and closes it, whatever happened: the agent keeps it else.
  async withFile(path, mode, signal, use) {
    signal?.throwIfAborted();
    const handle = await this.command('guest-file-open', { path, mode });
    if (!isHandle(handle)) throw nonsense('guest-file-open');
    try {
      return await use(handle);
    } finally {
      await this.command('guest-file-close', { handle }).catch(() => {});
    }
  }

  // Runs command `name` and returns its value. Commands go one after the other. `args`: an object, or
  // what makes their JSON when the command goes out. `ms`: how long the answer may take; `silentMs`: none
  // for this long is the answer null (guest-shutdown's); `max`: the answer's bytes; `long`: it may
  // take up to LONGER times `ms` while bytes of it come. Throws an AgentError.
  command(name, args = null, { ms = this.replyMs, silentMs = 0, max = MAX_LINE, long = false } = {}) {
    const { session } = this;
    const run = async () => {
      if (this.session !== session || !this.open) throw new AgentError('no agent runs in the guest');
      if (!this.isReady) await this.sync();
      const json = typeof args === 'function' ? args() : args && JSON.stringify(args);
      this.asked = name === 'guest-shutdown';
      return this.exchange(`{"execute":${JSON.stringify(name)}${json ? `,"arguments":${json}` : ''}}\n`, { name, ms: silentMs || ms, silent: silentMs > 0, max, long });
    };
    const result = this.queue.then(run, run);
    this.queue = result.catch(() => {});
    return result;
  }

  async sync() {
    const tries = this.deaf ? 1 : SYNCS;
    for (let n = 1; ; n++) {
      const id = (this.lastId = (this.lastId + 1 + Math.floor(Math.random() * 1000)) % (1 << 30));
      try {
        await this.exchange(`\xff{"execute":"guest-sync-delimited","arguments":{"id":${id}}}\n`, { name: 'guest-sync-delimited', ms: this.syncMs, id, max: MAX_LINE });
        this.isReady = true;
        this.deaf = false;
        return;
      } catch (e) {
        if (!this.open) throw e;
        if (n < tries) continue;
        this.deaf = true;
        throw new AgentError('it doesn\'t answer');
      }
    }
  }

  // Sends `line` and waits for its answer. After one that isn't an answer, or none, the next command syncs.
  exchange(line, { name, ms, silent = false, id = null, max, long = false }) {
    return new Promise((resolve, reject) => {
      const waiting = { name, id, max, resolve, reject, seen: 0, waits: 0 };
      this.waiting = waiting;
      this.line = [];
      this.lineBytes = 0;
      this.delimited = id === null;
      const bytes = line[0] === '\xff' ? Uint8Array.of(0xff, ...this.encoder.encode(line.slice(1))) : this.encoder.encode(line);
      this.post({ type: 'console-input', port: this.port, bytes });
      // (A paused machine has its time again from when it goes on.)
      const wait = (wentOn) => this.timer(() => {
        if (this.waiting !== waiting) return;
        const moves = long && this.lineBytes > waiting.seen && ++waiting.waits < LONGER;
        if (this.paused() || wentOn !== this.wentOn || moves) {
          waiting.seen = this.lineBytes;
          wait(this.wentOn);
          return;
        }
        this.waiting = null;
        this.isReady = false;
        if (silent) resolve(null);
        else reject(new AgentError(`no answer to ${name} within ${Math.round(ms / 1000)} s`));
      }, ms);
      wait(this.wentOn);
    });
  }

  fail(error) {
    const { waiting } = this;
    this.waiting = null;
    waiting?.reject(error);
  }

  // What the guest wrote to the port.
  output(bytes) {
    for (let at = 0; this.waiting && at < bytes.length;) {
      // (A 0xFF: what came before it is over; the answer to a sync begins.)
      let end = at;
      while (end < bytes.length && bytes[end] !== 0x0a && bytes[end] !== 0xff) end++;
      if (this.delimited) {
        this.line.push(bytes.subarray(at, end));
        this.lineBytes += end - at;
        if (this.lineBytes > this.waiting.max) {
          this.isReady = false;
          this.fail(new AgentError(`the answer to ${this.waiting.name} is too long`));
          return;
        }
      }
      if (end < bytes.length) {
        const line = this.line;
        const size = this.lineBytes;
        this.line = [];
        this.lineBytes = 0;
        if (bytes[end] === 0xff) this.delimited = true;
        else if (this.delimited && size > 0) this.answer(line, size);
      }
      at = end + 1;
    }
  }

  answer(pieces, size) {
    const { waiting } = this;
    const all = new Uint8Array(size);
    let at = 0;
    for (const p of pieces) {
      all.set(p, at);
      at += p.length;
    }
    let reply = null;
    let why = 'it has no value';
    try {
      reply = parse(this.decoder.decode(all));
    } catch (e) {
      why = text(e.message);
    }
    if (waiting.id !== null) {
      // (Any other line is an older command's answer.)
      if (!isObject(reply) || reply.return !== waiting.id) return;
    } else if (!isObject(reply) || (!('return' in reply) && !isObject(reply.error))) {
      this.isReady = false;
      this.fail(new AgentError(`the answer to ${waiting.name} makes no sense: ${why}`));
      return;
    }
    this.waiting = null;
    if ('return' in reply) waiting.resolve(reply.return);
    else if (reply.error.class === 'CommandNotFound' && !/frozen/.test(reply.error.desc)) waiting.reject(new AgentError(blockedText(waiting.name), true, true));
    else waiting.reject(new AgentError(`the agent said no to ${waiting.name}: ${text(reply.error.desc, 300) || 'without a reason'}`, true));
  }
}
