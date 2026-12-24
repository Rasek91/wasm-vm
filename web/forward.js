// Ports that lead into the guest from outside (#publish=<port>:<guest port>,...; the table "Ports" in
// Settings and on the start page): who connects to the port there gets the guest's port. "There" is
// something that can listen, which a page can't: the Wisp server's machine (`wasm-vm wisp
// --publish`), or the page's own node in a tailnet (tailnet.js).
//
// - Off unless the machine's own settings name the ports, and a link that names some is asked about
//   first (trust.js). What can be had is the server owner's choice too (--publish), and who connects
//   the tailnet's (its access rules).
// - `Forwards`: the connections that came in. Each is a stream into the guest whose packets the
//   network carries itself (inbound.js, ids 0x80000000-0xbfffffff); the engine opens one only because
//   the page says so ('net-connect'), for a port of the list. The event log has who connected and
//   what became of it.
// - `WispPorts`: the page's end of the published ports extension (src/wisp/frame.zig): once the
//   handshake is over it asks for the ports (LISTEN), takes the answers (LISTENING) and the
//   connections (ACCEPT) out of the server's packets, and asks again for a port that somebody else
//   has. The server stops listening when the connection ends. tailnet.wasm is such a server too.
// - `portsTable`: the table in a form.
import { CODES, REASONS } from './inbound.js';
import { logEvent } from './log.js';

const CONTINUE = 0x03;
const CLOSE = 0x04;
const INFO = 0x05;
const LISTEN = 0xe5;
const LISTENING = 0xe6;
const ACCEPT = 0xe7;
const PUBLISH = 0xe6; // (the extension's id in INFO)
const FIRST_ID = 0x80000000;
const END_ID = 0xc0000000;
const LISTENS = 0;
const BLOCKED = 0x48;
const PORT_TAKEN = 0xe0;
const RETRY_MS = 15_000;
const MAX_FORWARDS = 16;

const isPort = (text) => /^[1-9]\d{0,4}$/.test(text) && Number(text) < 65536;

// "2222:22,8080:80" as [{ port, guest }]; throws what's wrong with it.
export function parseForwards(text) {
  const list = (text ?? '').split(',').map((p) => p.trim()).filter((p) => p).map((pair) => {
    const [port, guest, more] = pair.split(':');
    if (!isPort(port) || !isPort(guest ?? '') || more !== undefined) throw new Error(`the ports: a port and the guest's port, each 1 to 65535, not ${pair.slice(0, 40)}`);
    return { port: Number(port), guest: Number(guest) };
  });
  if (new Set(list.map((f) => f.port)).size < list.length) throw new Error('the ports: one is there twice');
  if (list.length > MAX_FORWARDS) throw new Error(`the ports: at most ${MAX_FORWARDS}`);
  return list;
}

const view = (packet) => new DataView(packet.buffer ?? packet, packet.byteOffset ?? 0, packet.byteLength);
const idOf = (v) => (v.byteLength >= 5 ? v.getUint32(1, true) : 0);
const text = (v, at) => new TextDecoder().decode(new Uint8Array(v.buffer, v.byteOffset + at, Math.min(v.byteLength - at, 200))).replace(/[\p{C}\p{Zl}\p{Zp}]/gu, '\ufffd');

function packet(type, id, payload) {
  const p = new Uint8Array(5 + payload.length);
  p[0] = type;
  new DataView(p.buffer).setUint32(1, id, true);
  p.set(payload, 5);
  return p.buffer;
}

export class Forwards {
  // `deliver(message)` posts to vCPU 0's worker, `send(packet)` sends to the network's other end.
  constructor(list, { deliver, send }) {
    Object.assign(this, { list, deliver, send });
    this.open = new Map(); // id -> { from, port, guest, taken }
  }

  // `from` connected to `port`: the stream `id` into the guest. `window`: how many DATA packets the
  // guest may send at first.
  accept(id, { port, window, from }) {
    const f = this.list.find((x) => x.port === port);
    if (!f || !(id >= FIRST_ID && id < END_ID) || this.open.has(id)) {
      this.send(packet(CLOSE, id, [BLOCKED]));
      return;
    }
    this.open.set(id, { ...f, from, taken: false });
    this.deliver({ type: 'net-connect', id, port: f.guest, window });
  }

  // A packet either way, on its way: what it says about a connection.
  watch(p) {
    const v = view(p);
    const id = idOf(v);
    if (id < FIRST_ID || id >= END_ID) return;
    const c = this.open.get(id);
    if (!c) return;
    const type = v.getUint8(0);
    if (type === CONTINUE && !c.taken) {
      c.taken = true;
      logEvent('ports', 'info', `${c.from} connected to port ${c.port}, the guest's port ${c.guest}`);
    } else if (type === CLOSE) {
      this.open.delete(id);
      if (c.taken) return;
      const code = v.byteLength > 5 ? v.getUint8(5) : 0;
      const reason = Object.keys(CODES).find((k) => CODES[k] === code) ?? 'failed';
      logEvent('ports', 'warn', `${c.from} on port ${c.port}, the guest's port ${c.guest}: ${REASONS[reason]}`);
    }
  }
}

// What is said about a port of a Wisp server.
const SERVER_WORDS = {
  none: (port) => `the Wisp server lets nothing in: start it with --publish 127.0.0.1:${port}`,
  open: (port, where) => `port ${port} of the Wisp server's machine (${where})`,
  blocked: (port) => `the Wisp server doesn't let port ${port} be used: start it with --publish 127.0.0.1:${port}`,
  taken: (port) => `another page or client of the Wisp server has its port ${port}`,
  failed: (port) => `the Wisp server can't listen on port ${port} (another program has it?)`,
};

export class WispPorts {
  // `onChange()` when `state()` is news. `words`: another server's.
  constructor(list, { deliver, send, onChange = () => {}, words = SERVER_WORDS, retryMs = RETRY_MS }) {
    Object.assign(this, { list, send, onChange, words, retryMs });
    this.forwards = new Forwards(list, { deliver, send });
    this.offered = false;
    this.ready = false;
    this.said = new Map(); // port -> { ok, text }
    this.timers = new Set();
  }

  // A packet of the server's; returns whether it was for the page (the engine doesn't get it).
  in(p) {
    const v = view(p);
    if (v.byteLength < 5) return false;
    const type = v.getUint8(0);
    const id = idOf(v);
    if (type === INFO && id === 0 && !this.ready) {
      for (let at = 7; at + 5 <= v.byteLength; at += 5 + v.getUint32(at + 1, true)) this.offered ||= v.getUint8(at) === PUBLISH;
    } else if (type === CONTINUE && id === 0 && !this.ready) {
      this.ready = true;
      // (The engine's INFO came before it: the server takes what comes now.)
      for (const f of this.list) {
        if (this.offered) this.ask(f.port);
        else this.say(f, false, this.words.none(f.port));
      }
    } else if (type === LISTENING && id === 0) {
      if (v.byteLength >= 8) this.answered(v.getUint16(5, true), v.getUint8(7), text(v, 8));
      return true;
    } else if (type === ACCEPT) {
      if (v.byteLength >= 11) this.forwards.accept(id, { port: v.getUint16(5, true), window: v.getUint32(7, true), from: text(v, 11) });
      return true;
    }
    this.forwards.watch(p);
    return false;
  }

  // The engine's packets, on their way to the server.
  out(packets) {
    if (this.forwards.open.size > 0) for (const p of packets) this.forwards.watch(p);
  }

  ask(port) {
    this.send(packet(LISTEN, 0, [port & 0xff, port >> 8]));
  }

  answered(port, reason, where) {
    const f = this.list.find((x) => x.port === port);
    if (!f) return;
    if (reason === LISTENS) return this.say(f, true, `${this.words.open(port, where)} leads to the guest's port ${f.guest}`);
    if (reason === BLOCKED) return this.say(f, false, this.words.blocked(port));
    this.say(f, false, `${reason === PORT_TAKEN ? this.words.taken(port) : this.words.failed(port)}: trying again every ${this.retryMs / 1000} s`);
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      this.ask(port);
    }, this.retryMs);
    this.timers.add(timer);
  }

  say(f, ok, what) {
    if (this.said.get(f.port)?.text === what) return;
    this.said.set(f.port, { ok, text: what });
    logEvent('ports', ok ? 'info' : 'error', what);
    this.onChange();
  }

  // { ok, text } of all ports, or null before the server said anything.
  state() {
    const said = [...this.said.values()];
    const bad = said.filter((s) => !s.ok);
    return said.length ? { ok: bad.length === 0, text: (bad.length ? bad : said).map((s) => s.text).join('; ') } : null;
  }

  // The connection to the server is over, and the ports with it.
  stop() {
    for (const t of this.timers) clearTimeout(t);
    this.timers.clear();
  }
}

// The table of ports in `box`, which has the form's hidden input `publish`: its value is the rows' as
// #publish= has them, and its `input` event says it changed. Returns show(value).
export function portsTable(box) {
  const field = box.querySelector('input[name="publish"]');
  const rows = document.createElement('div');
  const add = Object.assign(document.createElement('button'), { type: 'button', className: 'btn', textContent: 'Add a port' });
  const changed = () => {
    field.value = [...rows.children].map((r) => [...r.querySelectorAll('input')].map((i) => i.value.trim())).filter(([a, b]) => a || b)
      .map((pair) => pair.join(':')).join(',');
    field.dispatchEvent(new Event('input', { bubbles: true }));
  };
  const row = (port = '', guest = '') => {
    const r = document.createElement('div');
    r.className = 'ports-row';
    const input = (value, placeholder, label) => Object.assign(document.createElement('input'), { value, placeholder, inputMode: 'numeric', autocomplete: 'off', ariaLabel: label, title: label });
    const remove = Object.assign(document.createElement('button'), { type: 'button', className: 'btn ghost', textContent: 'Remove' });
    remove.onclick = () => {
      r.remove();
      changed();
    };
    r.append(input(port, '2222', 'Port that others connect to'), '→', input(guest, '22', 'Port of the guest'), remove);
    rows.append(r);
    return r;
  };
  rows.addEventListener('input', (e) => {
    e.stopPropagation();
    changed();
  });
  add.onclick = () => row().querySelector('input').focus();
  box.append(rows, add);
  return (value) => {
    field.value = value ?? '';
    rows.replaceChildren();
    for (const pair of field.value.split(',').filter((p) => p)) row(...pair.split(':'));
  };
}
