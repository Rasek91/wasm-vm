// The guest's datagrams on the page (UDP and pings: Wisp streams without flow control, unlike
// TCP's): what waits for a slower other end is bounded, and what comes beyond that is dropped, as
// a full socket buffer would. On the main thread, one per connection of WispSocket (net.js),
// TailNet (tailnet.js) or FetchNet (fetchnet.js), which show it the packets both ways:
// - `out`, from the engine: waits for the WebSocket to send it, or for the worker of the Tailscale
//   or the fetch network to take it.
// - `in`, from a Wisp server: waits for the engine to take it. (The Tailscale network's worker
//   bounds those itself, src/tailnet, and the fetch network's are answers to DNS requests: they
//   only say which streams closed, `closed`.)
// TCP's packets always go through and don't count, so a large upload doesn't cost the guest its DNS.

const CONNECT = 0x01;
const DATA = 0x02;
const CLOSE = 0x04;
const ICMP_ERROR = 0xe1;
const HOP_LIMIT = 0xe2;
const TCP = 0x01;
// The CLOSE reason of a server at a limit: the engine forgets the flow, and the guest gets no ICMP
// error for it.
const THROTTLED = 0x49;
// The datagrams that may wait, in bytes, each with this much on top for the message it comes in.
const MAX_WAITING = 256 << 10;
const OVERHEAD = 256;
// More streams than the engine has open at once (max_streams in src/wisp/client.zig).
const MAX_REFUSED = 1024;

// The datagrams on their way to an end that says how far it got.
class Waiting {
  constructor() {
    this.position = 0;
    this.bytes = 0;
    this.queue = []; // { end, bytes }, `end`: the position once the other end has it
  }

  full(bytes) {
    return this.bytes + bytes + OVERHEAD > MAX_WAITING;
  }

  // `advance`: how much the packet adds to the position. `bytes`: a datagram's, null for the others.
  add(advance, bytes = null) {
    this.position += advance;
    if (bytes === null) return;
    this.queue.push({ end: this.position, bytes: bytes + OVERHEAD });
    this.bytes += bytes + OVERHEAD;
  }

  done(position) {
    while (this.queue.length > 0 && this.queue[0].end <= position) this.bytes -= this.queue.shift().bytes;
  }
}

export class Datagrams {
  // `refuse(packet)`: a CLOSE for the engine, of a stream that doesn't get to the server.
  constructor(refuse) {
    this.refuse = refuse;
    this.streams = new Map(); // id -> its HOP_LIMIT that is still to go out, or null
    this.refused = new Set();
    this.waitingOut = new Waiting();
    this.waitingIn = new Waiting();
    this.dropped = 0;
  }

  // The engine's packets (ArrayBuffers) that go out now. `behind`: how many bytes of the earlier
  // ones the other end hasn't taken.
  out(packets, behind) {
    const w = this.waitingOut;
    w.done(w.position - behind);
    const go = [];
    const add = (packet, datagram) => {
      w.add(packet.byteLength, datagram ? packet.byteLength : null);
      go.push(packet);
    };
    for (const p of packets) {
      const [type, id] = header(p);
      if (type === CONNECT && new Uint8Array(p)[5] !== TCP) {
        // (Streams too, not only their data: a guest that sends each datagram to another port opens
        // one for each.)
        if (w.full(p.byteLength)) {
          this.dropped++;
          this.refused.add(id);
          if (this.refused.size > MAX_REFUSED) this.refused.delete(this.refused.values().next().value);
          this.refuse(closePacket(id));
          continue;
        }
        this.refused.delete(id);
        this.streams.set(id, null);
        add(p, true);
      } else if (this.refused.has(id)) {
        // (What the engine sent before it knew.)
        if (type === DATA) this.dropped++;
      } else if (!this.streams.has(id)) {
        add(p, false);
      } else if (type === HOP_LIMIT) {
        // With the next datagram that goes out: those that don't may each have another one.
        this.streams.set(id, p);
      } else if (type === DATA) {
        const hop = this.streams.get(id);
        if (w.full(p.byteLength + (hop ? hop.byteLength + OVERHEAD : 0))) {
          this.dropped++;
          continue;
        }
        if (hop) {
          this.streams.set(id, null);
          add(hop, true);
        }
        add(p, true);
      } else {
        // (Its CLOSE: always, or the server keeps the stream.)
        if (type === CLOSE) this.streams.delete(id);
        add(p, true);
      }
    }
    return go;
  }

  // Whether the server's packet (an ArrayBuffer) goes to the engine.
  in(packet) {
    const w = this.waitingIn;
    const [type, id] = header(packet);
    const datagram = (type === DATA || type === ICMP_ERROR) && this.streams.has(id);
    if (datagram && w.full(packet.byteLength)) {
      this.dropped++;
      return false;
    }
    w.add(1, datagram ? packet.byteLength : null);
    this.closed(packet);
    return true;
  }

  // A packet for the engine: a CLOSE ends its stream.
  closed(packet) {
    const [type, id] = header(packet);
    if (type === CLOSE) this.streams.delete(id);
  }

  // The engine took this many of the packets that `in` let through (NetHost's 'net-taken').
  taken(packets) {
    this.waitingIn.done(packets);
  }
}

// A packet's type and stream (0, 0 if it has none).
function header(packet) {
  if (packet.byteLength < 5) return [0, 0];
  const view = new DataView(packet);
  return [view.getUint8(0), view.getUint32(1, true)];
}

function closePacket(id) {
  const view = new DataView(new ArrayBuffer(6));
  view.setUint8(0, CLOSE);
  view.setUint32(1, id, true);
  view.setUint8(5, THROTTLED);
  return view.buffer;
}
