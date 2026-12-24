// TCP connections into the guest, opened by the page: a port of the guest as a pair of web
// streams. On the main thread, one Inbound for the machine; the engine's network stack
// (engine/net/nat.zig `connectGuest`) is the TCP end, so a machine without a network has none.
//
//   const c = inbound.connect(22, { from: '203.0.113.7:50000' });
//   const { readable, writable } = await c.opened;  // rejects if the guest refuses (error.reason)
//   const { reason } = await c.closed;              // always resolves
//   c.close();                                      // at once: the guest gets an RST
//
// - `from`: who connects, for the event log only. The guest always sees 10.0.2.2 (nat.zig).
// - Half-close both ways: `writable.close()` is the FIN for the guest, `readable` ends with the
//   guest's. A canceled `readable` or an aborted `writable` closes the whole connection.
// - Flow control both ways: `writable` takes more only as the guest takes what it has, the guest's
//   window closes while `readable` isn't read.
// - `reason`: REASONS' keys ('refused': nobody listens on the port, ...).
//
// On the wire it is a Wisp stream the other way round (wisp/client.zig, "Streams the other way"):
// a 'net-connect' message for vCPU 0's worker, { id, port, window }, opens it, and its packets go
// with the network's: to the engine as 'net-message', from it among 'net-send' (`out` takes those
// out). A Wisp server or the Tailscale network that carries such streams itself needs a
// 'net-connect' for each from the page, which so decides what gets in, and ids of its own:
// 0x80000000-0xbfffffff (the page's are 0xc0000000 and up). `out` leaves theirs alone.
import { logEvent } from './log.js';

const DATA = 0x02;
const CONTINUE = 0x03;
const CLOSE = 0x04;
const SHUTDOWN = 0xe0;
const CREDIT = 0xe3;

const FIRST_ID = 0xc0000000;
// What the guest may be behind with, in bytes (client.zig `inbound_window`).
const DOWN_WINDOW = 1 << 20;
// How many packets (of 64 KiB at most) the engine may send at a time, and how much of it may wait
// for the reader before it gets no more.
const UP_WINDOW = 32;
const UP_WAITING = 512 << 10;
const MAX_DATA = 64 << 10;

export const CODES = { closed: 0x02, reset: 0x03, unreachable: 0x42, timeout: 0x43, refused: 0x44, blocked: 0x48, busy: 0x49 };
export const REASONS = {
  closed: 'both sides are done',
  reset: 'the connection was reset',
  unreachable: 'the guest\'s network isn\'t up',
  timeout: 'the guest didn\'t answer',
  refused: 'nothing listens on the port',
  blocked: 'the guest\'s firewall blocks it',
  busy: 'too many connections',
  failed: 'the connection failed',
};

class Connection {
  constructor(inbound, id, port, from) {
    Object.assign(this, { inbound, id, port, from });
    this.accepted = false;
    this.window = DOWN_WINDOW; // bytes the guest still takes
    this.granted = UP_WINDOW; // packets the engine still may send
    this.waiter = null; // a write that waits for the window
    this.readDone = false;
    this.writeDone = false;
    this.opened = new Promise((resolve, reject) => Object.assign(this, { resolve, reject }));
    this.opened.catch(() => {}); // (`closed` says it too)
    this.closed = new Promise((resolve) => (this.ended = resolve));
  }

  packet(type, payload = []) {
    const p = new Uint8Array(5 + payload.length);
    p[0] = type;
    new DataView(p.buffer).setUint32(1, this.id, true);
    p.set(payload, 5);
    this.inbound.deliver({ type: 'net-message', bytes: p.buffer, own: true }, [p.buffer]);
  }

  // The engine's packet for it.
  take(bytes) {
    const view = new DataView(bytes);
    switch (view.getUint8(0)) {
      case CONTINUE: {
        if (this.accepted) break;
        this.accepted = true;
        logEvent('inbound', 'info', `${this.from} connected to the guest's port ${this.port}`);
        const readable = new ReadableStream({
          start: (c) => (this.reader = c),
          pull: () => this.grant(),
          cancel: () => this.close(),
        }, new ByteLengthQueuingStrategy({ highWaterMark: UP_WAITING }));
        const writable = new WritableStream({
          start: (c) => (this.writer = c),
          write: (chunk) => this.write(chunk),
          close: () => {
            this.writeDone = true;
            this.packet(SHUTDOWN);
          },
          abort: () => this.close(),
        });
        this.resolve({ readable, writable });
        break;
      }
      case DATA:
        this.granted--;
        if (!this.readDone) this.reader.enqueue(new Uint8Array(bytes, 5));
        break;
      case CREDIT:
        this.window += view.getUint32(5, true);
        this.waiter?.();
        break;
      case SHUTDOWN:
        this.readDone = true;
        this.reader.close();
        break;
      case CLOSE: {
        const code = view.getUint8(5);
        this.over(Object.keys(CODES).find((k) => CODES[k] === code) ?? 'failed');
        break;
      }
    }
  }

  // The engine may send again: once it used up what it had, and the reader isn't far behind.
  grant() {
    if (this.granted > 0) return;
    this.granted = UP_WINDOW;
    this.packet(CONTINUE, new Uint8Array(new Uint32Array([UP_WINDOW]).buffer));
  }

  async write(chunk) {
    const bytes = ArrayBuffer.isView(chunk) ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength) : new Uint8Array(chunk);
    for (let at = 0; at < bytes.length;) {
      while (this.window === 0 && !this.reason) await new Promise((resolve) => (this.waiter = resolve));
      if (this.reason) return;
      const n = Math.min(bytes.length - at, MAX_DATA, this.window);
      this.window -= n;
      this.packet(DATA, bytes.subarray(at, at + n));
      at += n;
    }
  }

  close(reason = 'reset') {
    if (this.reason) return;
    this.packet(CLOSE, [CODES[reason]]);
    this.over(reason);
  }

  // The end, whoever's: what of the streams is still open fails, unless both sides were done.
  over(reason) {
    if (this.reason) return;
    this.reason = reason;
    this.inbound.connections.delete(this.id);
    const error = Object.assign(new Error(`the guest's port ${this.port}: ${REASONS[reason]}`), { reason });
    if (this.accepted) {
      if (!this.readDone) {
        if (reason === 'closed') this.reader.close();
        else this.reader.error(error);
      }
      this.readDone = true;
      if (!this.writeDone) this.writer.error(error);
    } else {
      logEvent('inbound', 'warn', `${this.from} to the guest's port ${this.port}: ${REASONS[reason]}`);
      this.reject(error);
    }
    this.waiter?.();
    this.ended({ reason });
  }
}

export class Inbound {
  // `deliver(message, transfer)` posts to vCPU 0's worker.
  constructor(deliver) {
    this.deliver = deliver;
    this.connections = new Map(); // id -> Connection
    this.next = 0;
    this.up = false;
  }

  connect(port, { from = 'the page' } = {}) {
    if (!(Number.isInteger(port) && port > 0 && port < 65536)) throw new RangeError(`not a TCP port: ${port}`);
    let id;
    do {
      id = FIRST_ID + this.next;
      this.next = (this.next + 1) % (2 ** 32 - FIRST_ID);
    } while (this.connections.has(id));
    const c = new Connection(this, id, port, from);
    this.connections.set(id, c);
    if (!this.up) c.over('unreachable');
    else this.deliver({ type: 'net-connect', id, port, window: UP_WINDOW });
    return c;
  }

  // The engine's packets (ArrayBuffers) without those of the page's connections, which get them.
  out(packets) {
    return packets.filter((p) => {
      const id = new DataView(p).getUint32(1, true);
      if (id < FIRST_ID) return true;
      this.connections.get(id)?.take(p);
      return false;
    });
  }

  // The engine's network starts over (`up`), or it has none now, and the connections go with the old.
  reset(up) {
    this.up = up;
    for (const c of [...this.connections.values()]) c.over('reset');
  }
}
