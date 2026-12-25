// The Tailscale network's end in the page (web/tailnet.js TailnetBackend on zig-out/web/tailnet.wasm,
// from build/tailnet.sh) in node, with the wasm's loopback network instead of a tailnet (servers
// inside the wasm on 127.0.0.1, ICMP echo answered in memory, 192.0.2.0/24 without a route): the
// Wisp handshake and its extensions, TCP with both half-closes, HTTP, UDP, ping over IPv4 and IPv6,
// refused and unreachable destinations, a protocol error, a new connection after a reset, the end of
// the Go program, connections into the guest (#publish=); and TailNet's connection to the engine (it opens once vCPU 0 and the node are both
// ready, starts over on a new exit node, drops the packets of an earlier connection, ends with
// tailnet.wasm and comes back with a relaunch), what the page says about each
// state and failure (tailnetSummary, the event log), and the options.
//   node test/node/tailnet.mjs <zig-out>
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { netOptions } from '../../web/net.js';
import { logEntries } from '../../web/log.js';
import { TailNet, TailnetBackend, tailnetOptions, tailnetSummary } from '../../web/tailnet.js';

const out = process.argv[2] ?? 'zig-out';
const enc = new TextEncoder();
const dec = new TextDecoder();

// Wisp packets: type, u32 stream id (little-endian), payload.
function packet(type, id, payload = new Uint8Array(0)) {
  const p = new Uint8Array(5 + payload.length);
  p[0] = type;
  new DataView(p.buffer).setUint32(1, id, true);
  p.set(payload, 5);
  return p.buffer;
}
const connect = (id, kind, host, port) => {
  const h = enc.encode(host);
  const b = new Uint8Array(3 + h.length);
  b[0] = kind;
  new DataView(b.buffer).setUint16(1, port, true);
  b.set(h, 3);
  return packet(1, id, b);
};
const TCP = 1;
const UDP = 2;
const ICMP = 0xe1;
const data = (id, bytes) => packet(2, id, typeof bytes === 'string' ? enc.encode(bytes) : bytes);
const close = (id) => packet(4, id, new Uint8Array([2]));
const shutdown = (id) => packet(0xe0, id);
const extension = (id, payload = []) => {
  const b = new Uint8Array(5 + payload.length);
  b[0] = id;
  new DataView(b.buffer).setUint32(1, payload.length, true);
  b.set(payload, 5);
  return b;
};
// The engine's INFO, as src/wisp/client.zig sends it to a server with all of wasm-vm's extensions
// this one has (half-close, ICMP, downlink half-close, a 1 MiB downlink window).
const clientInfo = () => {
  const window = new Uint8Array(4);
  new DataView(window.buffer).setUint32(0, 1 << 20, true);
  const exts = [extension(1), extension(5), extension(0xe0), extension(0xe1), extension(0xe2), extension(0xe4, [...window])];
  return packet(5, 0, new Uint8Array([2, 0, ...exts.flatMap((e) => [...e])]));
};
function extensions(payload) {
  const list = [];
  for (let at = 2; at < payload.length;) {
    const n = new DataView(payload.buffer, payload.byteOffset + at + 1, 4).getUint32(0, true);
    list.push([payload[at], [...payload.subarray(at + 5, at + 5 + n)]]);
    at += 5 + n;
  }
  return list;
}

const tick = (ms = 0) => new Promise((r) => setTimeout(r, ms));
async function until(fn, what, ms = 10_000) {
  const end = Date.now() + ms;
  while (!fn()) {
    if (Date.now() > end) throw new Error(`timeout: ${what}`);
    await tick(5);
  }
}

// The engine's side: the packets the backend sends.
class Engine {
  constructor(backend) {
    this.backend = backend;
    this.packets = [];
  }

  got(ps) {
    for (const buf of ps) {
      const b = new Uint8Array(buf);
      this.packets.push({ type: b[0], id: new DataView(buf).getUint32(1, true), payload: b.subarray(5) });
    }
  }

  send(...ps) {
    const error = this.backend.input(ps);
    assert.equal(error, null);
  }

  of(id, type = null) {
    return this.packets.filter((p) => p.id === id && (type === null || p.type === type));
  }

  text(id) {
    return dec.decode(Buffer.concat(this.of(id, 2).map((p) => p.payload)));
  }

  async closed(id) {
    await until(() => this.of(id, 4).length > 0, `CLOSE on stream ${id}`);
    return this.of(id, 4)[0].payload[0];
  }
}

if (!existsSync(join(out, 'web/tailnet.wasm'))) {
  console.log(`skipped: no ${join(out, 'web/tailnet.wasm')} (build/tailnet.sh builds it, with Go)`);
  process.exit(process.env.TAILNET_REQUIRED ? 1 : 0);
}
await import(pathToFileURL(resolve(out, 'web/wasm_exec.js')).href);
const module = new WebAssembly.Module(readFileSync(join(out, 'web/tailnet.wasm')));
let engine = null;
const statuses = [];
const backend = await TailnetBackend.start(module, globalThis.Go, {
  config: { loopback: true },
  send: (ps) => engine.got(ps),
  onStatus: (s) => statuses.push(s),
});
engine = new Engine(backend);

const tests = [];
const test = (name, fn) => tests.push({ name, fn });

test('the handshake: INFO with UDP, stream confirmation and wasm-vm\'s extensions, then the window', async () => {
  backend.open();
  await until(() => engine.packets.length >= 2, 'INFO and CONTINUE');
  const [info, window] = engine.packets;
  assert.equal(info.type, 5);
  assert.deepEqual([...info.payload.subarray(0, 2)], [2, 0]);
  assert.deepEqual(extensions(info.payload), [[1, []], [5, []], [0xe0, []], [0xe2, []], [0xe4, []], [0xe6, []], [0xe1, [3]]]);
  assert.equal(window.type, 3);
  assert.equal(window.id, 0);
  assert.equal(new DataView(window.payload.buffer, window.payload.byteOffset).getUint32(0, true), 128);
  engine.send(clientInfo());
  assert.deepEqual(statuses.at(-1), { state: 'Running', self: 'loopback', peers: 0 });
});

test('TCP: confirmed, data both ways, the guest\'s FIN and the destination\'s, then the CLOSE', async () => {
  engine.send(connect(1, TCP, '127.0.0.1', 7));
  await until(() => engine.of(1, 3).length === 1, 'the stream confirmation');
  engine.send(data(1, 'hello '), data(1, 'tailnet'), shutdown(1));
  await until(() => engine.of(1, 0xe0).length === 1, 'the destination\'s FIN');
  assert.equal(engine.text(1), 'HELLO TAILNET');
  // Both sides are done: the server ends the stream.
  assert.equal(await engine.closed(1), 0x02);
});

test('HTTP over a TCP stream', async () => {
  engine.send(connect(2, TCP, '127.0.0.1', 80));
  await until(() => engine.of(2, 3).length === 1, 'the stream confirmation');
  engine.send(data(2, 'GET / HTTP/1.1\r\nHost: peer\r\nConnection: close\r\n\r\n'));
  await until(() => engine.of(2, 0xe0).length === 1, 'the end of the response');
  const text = engine.text(2);
  assert.match(text, /^HTTP\/1\.1 200 OK\r\n/);
  assert.ok(text.endsWith('\r\n\r\nhello from the loopback tailnet\n'), text);
  engine.send(close(2));
});

test('UDP: each datagram on its own', async () => {
  engine.send(connect(3, UDP, '127.0.0.1', 9));
  engine.send(data(3, 'one'), data(3, 'two'));
  await until(() => engine.of(3, 2).length === 2, 'two datagrams back');
  assert.deepEqual(engine.of(3, 2).map((p) => dec.decode(p.payload)), ['one', 'two']);
  engine.send(close(3));
});

test('UDP: an empty datagram is one too, both ways', async () => {
  engine.send(connect(13, UDP, '127.0.0.1', 9));
  engine.send(data(13, ''), data(13, 'after'));
  await until(() => engine.of(13, 2).length === 2, 'two datagrams back');
  assert.deepEqual(engine.of(13, 2).map((p) => dec.decode(p.payload)), ['', 'after']);
  engine.send(close(13));
});

test('UDP faster than the engine takes it: bounded, dropped beyond that, and on once it does', async () => {
  engine.send(connect(14, UDP, '127.0.0.1', 19), data(14, '5000 1200'));
  await until(() => backend.counters().dropped > 4000, 'dropped datagrams');
  await tick(50);
  const got = engine.of(14, 2);
  assert.ok(got.length > 100 && got.length * 1200 <= 256 << 10, `${got.length} datagrams`);
  assert.ok(got.every((p) => p.payload.length === 1200));
  // The engine took what it has, and takes the rest as it comes: all of it arrives, far more than
  // its window for a TCP stream.
  const dropped = backend.counters().dropped;
  for (let round = 1; round <= 30; round++) {
    backend.taken(engine.packets.length);
    engine.send(data(14, '100 1200'));
    await until(() => engine.of(14, 2).length === got.length + 100 * round, `round ${round}`);
  }
  assert.equal(backend.counters().dropped, dropped);
  engine.send(close(14));
});

test('ping: echo replies over IPv4 and IPv6', async () => {
  const request = (type) => new Uint8Array([type, 0, 0, 0, 0x12, 0x34, 0, 7, 0xaa, 0xbb]);
  engine.send(connect(4, ICMP, '100.64.0.1', 0), data(4, request(8)));
  engine.send(connect(5, ICMP, 'fd7a:115c:a1e0::1', 0), data(5, request(128)));
  await until(() => engine.of(4, 2).length === 1 && engine.of(5, 2).length === 1, 'the echo replies');
  assert.deepEqual([...engine.of(4, 2)[0].payload], [0, 0, 0, 0, 0x12, 0x34, 0, 7, 0xaa, 0xbb]);
  assert.deepEqual([...engine.of(5, 2)[0].payload], [129, 0, 0, 0, 0x12, 0x34, 0, 7, 0xaa, 0xbb]);
  engine.send(close(4), close(5));
});

test('refused, unreachable and invalid destinations get the CLOSE reason the engine maps', async () => {
  engine.send(connect(6, TCP, '127.0.0.1', 8));
  assert.equal(await engine.closed(6), 0x44);
  engine.send(connect(7, TCP, '192.0.2.1', 80));
  assert.equal(await engine.closed(7), 0x42);
  engine.send(connect(8, UDP, '192.0.2.1', 53));
  assert.equal(await engine.closed(8), 0x42);
  engine.send(connect(9, ICMP, '192.0.2.1', 0));
  assert.equal(await engine.closed(9), 0x42);
  engine.send(connect(10, TCP, 'peer.example', 80));
  assert.equal(await engine.closed(10), 0x42);
  engine.send(connect(11, TCP, '127.0.0.1', 0));
  assert.equal(await engine.closed(11), 0x41);
  const c = backend.counters();
  assert.equal(c.active, 0);
  assert.equal(c.refused, 6);
  // Streams opened (those whose connect failed too).
  assert.equal(c.tcp, 4);
  assert.equal(c.udp, 4);
  assert.equal(c.icmp, 3);
});

test('a port that leads into the guest: refused until it is asked for, then who connects, data and both ends', async () => {
  const port = 2222;
  const number = [port & 0xff, port >> 8];
  // (With the loopback network the guest itself is the one who connects.)
  engine.send(connect(100, TCP, '127.0.0.1', port));
  assert.equal(await engine.closed(100), 0x44);
  engine.send(packet(0xe5, 0, new Uint8Array(number)));
  await until(() => engine.of(0, 0xe6).length === 1, 'the answer');
  assert.deepEqual([...engine.of(0, 0xe6)[0].payload], [...number, 0, ...enc.encode(`127.0.0.1:${port}`)]);
  engine.send(connect(101, TCP, '127.0.0.1', port));
  await until(() => engine.packets.some((p) => p.type === 0xe7) && engine.of(101, 3).length === 1, 'the connection');
  const accept = engine.packets.find((p) => p.type === 0xe7);
  const id = 0x80000000;
  assert.equal(accept.id, id);
  assert.deepEqual([...accept.payload.subarray(0, 6)], [...number, 16, 0, 0, 0]);
  assert.match(dec.decode(accept.payload.subarray(6)), /^127\.0\.0\.1:\d+$/);
  // The guest takes it: its credit window, then data both ways, and the FINs.
  engine.send(packet(3, id, new Uint8Array([0, 0, 0x10, 0])), data(id, 'banner'), data(101, 'hello'));
  await until(() => engine.text(101) === 'banner' && engine.text(id) === 'hello', 'the data');
  engine.send(shutdown(101));
  await until(() => engine.of(id, 0xe0).length === 1, 'the end of what the other side sends');
  engine.send(data(id, ' bye'), shutdown(id));
  await until(() => engine.of(101, 0xe0).length === 1, 'the end of what the guest sends');
  assert.equal(engine.text(101), 'banner bye');
  assert.equal(await engine.closed(id), 0x02);
  assert.equal(await engine.closed(101), 0x02);
});

test('a protocol error, a reset that cuts the streams, and a new connection', async () => {
  assert.match(backend.input([new Uint8Array([2, 1]).buffer]), /truncated/);
  engine.send(connect(12, TCP, '127.0.0.1', 7));
  await until(() => engine.of(12, 3).length === 1, 'the stream confirmation');
  backend.reset();
  assert.equal(backend.counters().active, 0);
  engine.packets = [];
  backend.open();
  await until(() => engine.packets.length >= 2, 'a new handshake');
  assert.equal(engine.packets[0].type, 5);
  await tick(50);
  assert.equal(engine.of(12).length, 0);
});

// TailNet on the main thread, with a stand-in for its worker.
function tailNet() {
  const delivered = [];
  const posted = [];
  const reported = [];
  const net = new TailNet((m) => delivered.push(m), (s) => reported.push(s));
  net.worker = { postMessage: (m) => posted.push(m), terminate: () => posted.push({ type: 'terminate' }) };
  return { net, delivered, posted, reported };
}

test('TailNet: a flood of datagrams while the worker is busy is bounded, TCP goes on, and on once it took them', () => {
  const { net, delivered, posted } = tailNet();
  net.open();
  net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  const send = (...packets) => net.send(packets);
  const inputs = () => posted.filter((m) => m.type === 'input').flatMap((m) => m.packets);
  send(connect(1, TCP, '100.64.0.2', 80), connect(2, UDP, '100.64.0.2', 53));
  for (let i = 0; i < 5000; i++) send(data(2, new Uint8Array(1200)), data(2, ''));
  const bytes = inputs().reduce((sum, p) => sum + p.byteLength, 0);
  assert.ok(bytes > 128 << 10 && bytes <= 256 << 10, `${bytes} bytes`);
  const before = inputs().length;
  // Another flow gets a CLOSE at once; TCP goes on.
  send(connect(3, UDP, '100.64.0.2', 54), data(3, 'x'), data(1, 'tcp'));
  assert.equal(inputs().length, before + 1);
  assert.deepEqual([...new Uint8Array(delivered.at(-1).bytes)], [4, 3, 0, 0, 0, 0x49]);
  // The worker took all of it (what it says of an earlier connection doesn't count).
  net.message({ type: 'handled', generation: 0, bytes: net.sentBytes });
  send(data(2, 'x'));
  assert.equal(inputs().length, before + 1);
  net.message({ type: 'handled', generation: 1, bytes: net.sentBytes });
  send(data(2, 'x'));
  assert.equal(inputs().length, before + 2);
});

test('TailNet: the engine connects once vCPU 0 and the node are ready, again on a new exit node', () => {
  const { net, delivered, posted, reported } = tailNet();
  net.message({ type: 'status', status: { state: 'NeedsLogin', loginURL: 'https://login.example/a' } });
  net.open();
  assert.deepEqual(delivered, []);
  assert.equal(reported.at(-1).state, 'connecting');
  assert.equal(reported.at(-1).tailscale.loginURL, 'https://login.example/a');
  // An exit node that hasn't answered yet: the engine waits for it.
  net.message({ type: 'status', status: { state: 'Running', exitNode: '', exitNodePending: true } });
  assert.deepEqual(delivered, []);
  assert.equal(reported.at(-1).state, 'connecting');
  net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  assert.deepEqual(delivered, [{ type: 'net-open', protocol: 'wisp-v2' }]);
  assert.deepEqual(posted, [{ type: 'open', generation: 1 }]);
  assert.equal(reported.at(-1).state, 'open');
  // Packets of this connection go to the engine; those of an earlier one don't.
  const bytes = new ArrayBuffer(5);
  net.message({ type: 'packets', packets: [bytes], generation: 1 });
  net.message({ type: 'packets', packets: [new ArrayBuffer(5)], generation: 0 });
  assert.equal(delivered.length, 2);
  assert.equal(delivered[1].bytes, bytes);
  // The same status again changes nothing; a new exit node starts over.
  net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  assert.equal(delivered.length, 2);
  // A new exit node: the connection stays while it is pending, then starts over.
  net.message({ type: 'status', status: { state: 'Running', exitNode: '', exitNodePending: true } });
  assert.equal(delivered.length, 2);
  net.message({ type: 'status', status: { state: 'Running', exitNode: 'pi' } });
  assert.deepEqual(delivered.slice(2).map((m) => m.type), ['net-close', 'net-open']);
  assert.deepEqual(posted.slice(1), [{ type: 'reset' }, { type: 'open', generation: 2 }]);
  // The node stops: the engine's connection closes until it runs again.
  net.message({ type: 'status', status: { state: 'Starting', exitNode: 'pi' } });
  assert.equal(delivered.at(-1).type, 'net-close');
  net.send([new ArrayBuffer(5)]);
  assert.equal(posted.at(-1).type, 'reset');
  net.message({ type: 'protocol', error: 'truncated' });
  assert.equal(delivered.at(-1).type, 'net-close');
  net.setExitNode('auto');
  net.login();
  assert.deepEqual(posted.slice(-2), [{ type: 'exitnode', name: 'auto' }, { type: 'login' }]);
  net.message({ type: 'error', message: 'tailnet.wasm: 404 Not Found' });
  assert.equal(reported.at(-1).state, 'closed');
  assert.equal(reported.at(-1).error, 'tailnet.wasm: 404 Not Found');
});

test('TailNet: the ports of #publish= are asked for on each connection, what comes in goes to the engine, the log says who', () => {
  const { net, delivered, posted, reported } = tailNet();
  net.options = { publish: [{ port: 2222, guest: 22 }] };
  const before = logEntries().length;
  const log = () => logEntries().slice(before).filter((e) => e.source === 'ports').map((e) => e.text);
  net.open();
  net.message({ type: 'status', status: { state: 'Running', self: 'vm', peers: 1, exitNode: '' } });
  const say = (generation, ...packets) => net.message({ type: 'packets', packets, generation });
  const sent = () => posted.filter((m) => m.type === 'input').flatMap((m) => m.packets).map((p) => [...new Uint8Array(p)]);
  const info = packet(5, 0, new Uint8Array([2, 0, ...extension(1), ...extension(0xe6)]));
  const window = packet(3, 0, new Uint8Array([128, 0, 0, 0]));
  say(1, info, window);
  assert.deepEqual(delivered.slice(1).map((m) => m.type), ['net-message', 'net-message']);
  assert.deepEqual(sent(), [[0xe5, 0, 0, 0, 0, 0xae, 0x08]]);
  // (What the worker says it handled has it too.)
  assert.equal(net.sentBytes, 7);
  const listening = (...rest) => packet(0xe6, 0, new Uint8Array([0xae, 0x08, ...rest]));
  say(1, listening(0, ...enc.encode('100.64.0.5:2222')));
  assert.equal(delivered.length, 3);
  assert.deepEqual(log(), ['port 2222 of the page\'s node in the tailnet (100.64.0.5:2222) leads to the guest\'s port 22']);
  assert.match(reported.at(-1).summary.text, /^joined the tailnet as vm, .*; port 2222 of the page's node/);
  const id = 0x80000000;
  const from = '100.64.0.9:50000 (laptop)';
  const accept = (stream) => packet(0xe7, stream, new Uint8Array([0xae, 0x08, 16, 0, 0, 0, ...enc.encode(from)]));
  say(1, accept(id));
  assert.deepEqual(delivered.at(-1), { type: 'net-connect', id, port: 22, window: 16 });
  net.send([packet(3, id, new Uint8Array([0, 0, 0x10, 0]))]);
  assert.equal(sent().at(-1)[0], 3);
  say(1, accept(id + 1));
  net.send([packet(4, id + 1, new Uint8Array([0x44]))]);
  assert.deepEqual(log().slice(1), [`${from} connected to port 2222, the guest's port 22`, `${from} on port 2222, the guest's port 22: nothing listens on the port`]);
  // The connection starts over: what was asked for on the last one is asked for again.
  net.restart('a test');
  say(1, accept(id));
  assert.equal(delivered.at(-1).type, 'net-open');
  say(2, packet(5, 0, new Uint8Array([2, 0, ...extension(0xe6)])), packet(3, 0, new Uint8Array([128, 0, 0, 0])));
  assert.equal(sent().filter((p) => p[0] === 0xe5).length, 2);
  say(2, listening(0x48));
  assert.equal(log().at(-1), 'the page\'s node in the tailnet doesn\'t take port 2222');
  // Without the option nothing is asked for.
  const other = tailNet();
  other.net.open();
  other.net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  other.net.message({ type: 'packets', packets: [info.slice(0), window.slice(0)], generation: 1 });
  assert.deepEqual(other.posted.map((m) => m.type), ['open']);
});

test('TailNet: the engine gone (a reboot) disconnects it, the next one connects again', () => {
  const { net, delivered, posted } = tailNet();
  net.open();
  net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  assert.deepEqual(posted, [{ type: 'open', generation: 1 }]);
  net.detach();
  assert.equal(delivered.at(-1).type, 'net-close');
  assert.equal(posted.at(-1).type, 'reset');
  // Not before the new engine is up, whatever the node says meanwhile.
  net.message({ type: 'status', status: { state: 'Running', exitNode: '' } });
  assert.equal(posted.at(-1).type, 'reset');
  net.send([new ArrayBuffer(5)]);
  assert.equal(posted.at(-1).type, 'reset');
  net.open();
  assert.deepEqual(delivered.at(-1), { type: 'net-open', protocol: 'wisp-v2' });
  assert.deepEqual(posted.at(-1), { type: 'open', generation: 2 });
});

test('the Go program ends (a panic, a trap): onExit says so', async () => {
  const exits = [];
  const options = { config: { loopback: true }, send: () => {}, onStatus: () => {}, onExit: (why) => exits.push(why) };
  const b = await TailnetBackend.start(module, globalThis.Go, options);
  // A callback that throws is a panic in Go.
  b.queue = () => { throw new Error('a panic for the test'); };
  b.open();
  await until(() => exits.length > 0, 'the end of the Go program');
  assert.match(exits[0], /^it stopped unexpectedly \(exit code 2; the browser's console/);
  // go.run rejects.
  class Rejects extends globalThis.Go {
    async run(instance) {
      super.run(instance);
      throw new WebAssembly.RuntimeError('unreachable');
    }
  }
  await TailnetBackend.start(module, Rejects, options);
  await until(() => exits.length > 1, 'the rejected run');
  assert.equal(exits[1], 'unreachable');
});

test('TailNet: a client that stopped shows as failed, and a relaunch starts a new one', () => {
  const { net, delivered, posted, reported } = tailNet();
  const workers = [];
  const saved = globalThis.Worker;
  globalThis.Worker = class {
    constructor() {
      this.posted = [];
      this.terminated = false;
      workers.push(this);
    }

    postMessage(m) {
      this.posted.push(m);
    }

    terminate() {
      this.terminated = true;
    }
  };
  try {
    const before = logEntries().length;
    net.options = { authKey: 'tskey-auth-secret', controlURL: '', hostname: 'vm', exitNode: '', verbose: false };
    net.relaunch();
    assert.equal(workers.length, 0); // nothing failed
    net.launch();
    const [first] = workers;
    const say = (worker, m) => worker.onmessage({ data: m });
    assert.deepEqual(first.posted, [{ type: 'init', config: { authKey: 'tskey-auth-secret', controlURL: '', hostname: 'vm', exitNode: '', verbose: false } }]);
    net.open();
    say(first, { type: 'status', status: { state: 'Running', self: 'vm', peers: 1, exitNode: '' } });
    assert.equal(reported.at(-1).state, 'open');
    net.setExitNode('pi');
    say(first, { type: 'error', message: 'it stopped unexpectedly (exit code 2; the browser\'s console has the details)' });
    // The engine's connections end, and the page has the badge, the reason and the way out.
    assert.equal(delivered.at(-1).type, 'net-close');
    assert.equal(first.terminated, true);
    const s = reported.at(-1);
    assert.deepEqual([s.state, s.summary.kind, s.summary.level, s.summary.short], ['closed', 'failed', 'error', 'Tailscale failed']);
    assert.match(s.summary.text, /it stopped unexpectedly \(exit code 2; .*The guest has no network until "Restart Tailscale"/);
    const logged = logEntries().slice(before).filter((e) => e.source === 'tailscale' && e.level === 'error');
    assert.deepEqual(logged.map((e) => e.text), [s.summary.text]);
    // Neither what the old worker still says, nor a reboot meanwhile, connects the engine.
    const count = delivered.length;
    say(first, { type: 'status', status: { state: 'Running', self: 'vm', peers: 1, exitNode: '' } });
    first.onerror({ message: 'late' });
    net.detach();
    net.open();
    net.login();
    net.send([new ArrayBuffer(5)]);
    assert.equal(delivered.length, count);
    assert.equal(reported.at(-1).error, s.error);
    net.relaunch();
    const second = workers[1];
    assert.equal(workers.length, 2);
    assert.equal(second.posted[0].config.exitNode, 'pi'); // as picked meanwhile
    assert.deepEqual([reported.at(-1).state, reported.at(-1).summary.kind], ['connecting', 'starting']);
    say(second, { type: 'status', status: { state: 'Running', self: 'vm-1', peers: 1, exitNode: 'pi' } });
    assert.deepEqual(delivered.at(-1), { type: 'net-open', protocol: 'wisp-v2' });
    assert.deepEqual(second.posted.at(-1), { type: 'open', generation: 2 });
    assert.equal(reported.at(-1).state, 'open');
    // The same failure again is said again.
    second.onerror({ message: 'boom' });
    assert.equal(reported.at(-1).summary.kind, 'failed');
    assert.equal(second.terminated, true);
    assert.deepEqual(posted, []);
  } finally {
    globalThis.Worker = saved;
  }
});

test('what the page says: each failure, the login, running', () => {
  const kind = (options, s) => tailnetSummary(options, s);
  const key = { authKey: 'tskey-auth-x' };
  let r = kind({}, { error: 'tailnet.wasm: 404 Not Found' });
  assert.equal(r.kind, 'failed');
  assert.equal(r.level, 'error');
  assert.match(kind({}, { error: 'RangeError: WebAssembly.Memory(): could not allocate memory' }).text, /hasn't the memory/);
  r = kind(key, { tailscale: { state: 'NeedsLogin', error: 'invalid key: API key does not exist' } });
  assert.deepEqual([r.kind, r.level, r.short], ['key', 'error', 'Tailscale: key refused']);
  assert.match(r.text, /^the auth key was refused \(invalid key: API key does not exist\): expired, revoked, a one-off key used already/);
  const loggedOut = (error) => ({ code: 'login-state', title: 'Logged out', text: `You are logged out. The last login error was: ${error}`, severity: 'medium' });
  r = kind({ controlURL: 'https://hs.example' }, { tailscale: { state: 'NeedsLogin', warnings: [loggedOut('fetch control key: Failed to fetch')] } });
  assert.equal(r.kind, 'control');
  assert.match(r.text, /^can't reach Tailscale's coordination server \(hs\.example\): fetch control key: Failed to fetch$/);
  assert.match(kind({}, { tailscale: { state: 'NeedsLogin', warnings: [loggedOut('x')] } }).text, /\(controlplane\.tailscale\.com\)/);
  r = kind({}, { tailscale: { state: 'NeedsLogin', loginURL: 'https://login.tailscale.com/a/1' } });
  assert.deepEqual([r.kind, r.level, r.short], ['login', 'info', 'Tailscale: log in']);
  assert.equal(kind({}, { tailscale: { state: 'NeedsLogin' } }).kind, 'starting');
  assert.match(kind(key, { tailscale: { state: 'NoState' } }).text, /^logging in with the auth key \(starting\)$/);
  assert.equal(kind(key, { tailscale: { state: 'NeedsMachineAuth' } }).kind, 'approve');
  r = kind(key, { tailscale: { state: 'Running', error: 'no such exit node: exit node "nope": no such peer that offers it' } });
  assert.deepEqual([r.kind, r.level], ['exitnode', 'error']);
  assert.match(r.text, /^exit node "nope": no such peer that offers it: no machine of the tailnet by that name/);
  assert.match(kind(key, { tailscale: { state: 'Running', error: 'no such exit node: exit node "pi" is not approved in the tailnet\'s admin console' } }).text,
    /approve its exit routes/);
  assert.equal(kind(key, { tailscale: { state: 'Running', error: 'exit node "pi": waiting for it' } }).level, 'info');
  r = kind(key, { state: 'open', tailscale: { state: 'Running', self: 'vm', peers: 2,
    warnings: [{ code: 'no-derp-home', title: 'No home relay server', text: 'none', severity: 'medium' }] } });
  assert.deepEqual([r.kind, r.level], ['derp', 'error']);
  r = kind(key, { state: 'open', tailscale: { state: 'Running', self: 'vm', peers: 2, exitNode: 'pi' } });
  assert.deepEqual([r.kind, r.level, r.short], ['running', 'info', 'net: tailscale']);
  assert.equal(r.text, 'joined the tailnet as vm, exit node pi, 2 peers');
  // The peers come and go: the same entry for the event log.
  assert.equal(r.key, kind(key, { state: 'open', tailscale: { state: 'Running', self: 'vm', peers: 5, exitNode: 'pi' } }).key);
  assert.equal(kind(key, { state: 'connecting', tailscale: { state: 'Running', self: 'vm', peers: 2, exitNodePending: true } }).kind, 'starting');
});

test('TailNet: the event log gets each new state once, the status the summary', () => {
  const { net, reported } = tailNet();
  const before = logEntries().length;
  net.options = { authKey: 'tskey-auth-secret' };
  net.message({ type: 'status', status: { state: 'NeedsLogin', error: 'invalid key: API key does not exist' } });
  net.message({ type: 'status', status: { state: 'NeedsLogin', error: 'invalid key: API key does not exist' } });
  net.message({ type: 'counters', counters: { tcp: 1 } });
  assert.equal(reported.at(-1).summary.kind, 'key');
  const logged = logEntries().slice(before).filter((e) => e.source === 'tailscale');
  assert.deepEqual(logged.map((e) => e.level), ['error']);
  assert.ok(logged.every((e) => !e.text.includes('tskey-auth-secret')));
});

test('options', () => {
  const p = (s) => new URLSearchParams(s);
  assert.equal(tailnetOptions(p('net=fetch')), null);
  assert.deepEqual(tailnetOptions(p('net=tailscale')), { mode: 'tailscale', authKey: '', hostname: 'wasm-vm', controlURL: '', exitNode: '',
    verbose: false, resolver: '100.100.100.100', resolverPort: 53, ipv6: true });
  assert.deepEqual(netOptions('#net=tailscale&authkey=tskey-auth-abc-def&exitnode=pi&hostname=vm-1&dns=1.1.1.1&ipv6=0&tsverbose=1&controlurl=https://hs.example'),
    { mode: 'tailscale', authKey: 'tskey-auth-abc-def', hostname: 'vm-1', controlURL: 'https://hs.example', exitNode: 'pi', verbose: true,
      resolver: '1.1.1.1', resolverPort: 53, ipv6: false, publish: [] });
  assert.throws(() => netOptions('#net=tailscale&wisp=ws://x/'), /exclude each other/);
  assert.throws(() => netOptions('#net=tailscale&hostname=a_b'), /#hostname=/);
  assert.throws(() => netOptions('#net=tailscale&controlurl=http://hs.example'), /#controlurl=/);
  assert.throws(() => netOptions('#net=tailscale&dns=fd00::1'), /#dns=/);
  assert.throws(() => netOptions('#net=tailscale&ipv6=2'), /#ipv6=/);
  assert.throws(() => netOptions('#net=tailscale&authkey=a b'), /#authkey=/);
  assert.throws(() => netOptions('#net=bogus'), /fetch, tailscale, or wisp/);
});

let failed = 0;
for (const t of tests) {
  try {
    await t.fn();
    console.log(`ok   ${t.name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${t.name}\n     ${e.stack}`);
  }
}
console.log(`${tests.length - failed} of ${tests.length} passed`);
process.exit(failed ? 1 : 0);
