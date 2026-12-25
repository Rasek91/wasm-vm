// The QEMU guest agent (the distributions' package qemu-guest-agent) as the page's helper in the
// guest: its IP addresses and system on the page, a clean power off and reboot, the time set after a
// resume. The page has the host's end of its port, org.qemu.guest_agent.0 (virtio-console:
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
// window.vmAgent for the tests and an embedding page: .ready (the agent answers), .info (below),
// .refresh(), .shutdown('powerdown' or 'reboot').

const SYNC_MS = 10_000;
const SYNCS = 3;
const REPLY_MS = 30_000;
const SHUTDOWN_MS = 5000; // guest-shutdown answers only if it failed
const MAX_LINE = 1 << 20; // bytes of an answer
const MAX_DEPTH = 32;
const MAX_INTERFACES = 32;
const MAX_ADDRESSES = 32; // per interface
const LOOK_AGAIN_MS = [2000, 5000, 10_000, 20_000, 40_000, 60_000]; // (see `look`)
const CLOCK_OFF_MS = 2000;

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

// An answer that says no (`refused`), or none (in time, or that makes sense).
export class AgentError extends Error {
  constructor(message, refused = false) {
    super(message);
    this.refused = refused;
  }
}

export class GuestAgent {
  // `log(level, text)`: the page's event log. The rest is for the tests (`timer`: setTimeout).
  constructor({ log = () => {}, timer = (f, ms) => setTimeout(f, ms), syncMs = SYNC_MS, replyMs = REPLY_MS, shutdownMs = SHUTDOWN_MS } = {}) {
    Object.assign(this, { log, timer, syncMs, replyMs, shutdownMs });
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
    this.lastId = 0;
    this.paused = () => false; // whether the machine is, and can't answer (main.js sets it)
    this.wentOn = 0; // how often it went on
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
      };
    }
  }

  // The machine started (null: it stopped): the guest's port is `port`, which `post(message)` reaches.
  start(port, post) {
    Object.assign(this, { port, post });
    this.info = null; // { version, host, system, kernel, interfaces, addresses }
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
    };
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

  // Runs command `name` and returns its value. Commands go one after the other. `args`: an object, or
  // what makes their JSON when the command goes out. `ms`: how long the answer may take; `silentMs`: none
  // for this long is the answer null (guest-shutdown's); `max`: the answer's bytes. Throws an AgentError.
  command(name, args = null, { ms = this.replyMs, silentMs = 0, max = MAX_LINE } = {}) {
    const { session } = this;
    const run = async () => {
      if (this.session !== session || !this.open) throw new AgentError('no agent runs in the guest');
      if (!this.isReady) await this.sync();
      const json = typeof args === 'function' ? args() : args && JSON.stringify(args);
      this.asked = name === 'guest-shutdown';
      return this.exchange(`{"execute":${JSON.stringify(name)}${json ? `,"arguments":${json}` : ''}}\n`, { name, ms: silentMs || ms, silent: silentMs > 0, max });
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
  exchange(line, { name, ms, silent = false, id = null, max }) {
    return new Promise((resolve, reject) => {
      const waiting = { name, id, max, resolve, reject };
      this.waiting = waiting;
      this.line = [];
      this.lineBytes = 0;
      this.delimited = id === null;
      const bytes = line[0] === '\xff' ? Uint8Array.of(0xff, ...this.encoder.encode(line.slice(1))) : this.encoder.encode(line);
      this.post({ type: 'console-input', port: this.port, bytes });
      // (A paused machine has its time again from when it goes on.)
      const wait = (wentOn) => this.timer(() => {
        if (this.waiting !== waiting) return;
        if (this.paused() || wentOn !== this.wentOn) {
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
    else waiting.reject(new AgentError(`the agent said no to ${waiting.name}: ${text(reply.error.desc, 300) || 'without a reason'}`, true));
  }
}
