// The fetch network (web/fetchnet.js FetchBackend on zig-out/web/fetchnet.wasm) in node, with a
// fake fetch(): the Wisp handshake, DNS, HTTP requests and responses, failures as 502s, redirects,
// a 10 MB body with flow control, WebSocket upgrades with a fake WebSocket and a fake WebSocketStream (and their flow control),
// and TLS against node's own client (OpenSSL): TLS 1.3 with both
// cipher suites, x25519, secp256r1 and a HelloRetryRequest, the certificate checked against the CA;
// TLS 1.2 with each of its suites, with and without the extended master secret, and the clients it
// refuses (CBC or RSA key exchange only, TLS 1.1, renegotiation). And FetchNet's bound on a guest's
// flood of DNS requests, with a stand-in for its worker. What isn't UTF-8 in a request, and what
// happens when fetchnet.wasm traps, with the real worker in this process.
//   node test/node/fetch.mjs <zig-out>
import assert from 'node:assert/strict';
import { createHash, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { Duplex } from 'node:stream';
import tls from 'node:tls';
import { pathToFileURL } from 'node:url';
import { appendCpio, caCpio, FetchBackend, FetchNet, fetchOptions } from '../../web/fetchnet.js';
import { netOptions } from '../../web/net.js';

const out = process.argv[2] ?? 'zig-out';
const module = new WebAssembly.Module(readFileSync(join(out, 'web/fetchnet.wasm')));
const enc = new TextEncoder();
const dec = new TextDecoder();

// Wisp packets: type, u32 stream id (little-endian), payload.
function packet(type, id, payload) {
  const p = new Uint8Array(5 + payload.length);
  p[0] = type;
  new DataView(p.buffer).setUint32(1, id, true);
  p.set(payload, 5);
  return p.buffer;
}
const connect = (id, tcp, host, port) => {
  const h = enc.encode(host);
  const b = new Uint8Array(3 + h.length);
  b[0] = tcp ? 1 : 2;
  new DataView(b.buffer).setUint16(1, port, true);
  b.set(h, 3);
  return packet(1, id, b);
};
const data = (id, bytes) => packet(2, id, typeof bytes === 'string' ? enc.encode(bytes) : bytes);
const close = (id) => packet(4, id, new Uint8Array([2]));

// The engine's side: every packet the backend sends, per stream, and the credit it gets back.
class Engine {
  constructor(fetch, { ports = [80, 443, 8080, 8443], ack = true, WebSocket, WebSocketStream = null, upgrade, onTrap } = {}) {
    this.packets = [];
    this.streams = new Map();
    this.listeners = new Map();
    this.backend = new FetchBackend(module, { ports, fetch, WebSocket, WebSocketStream, upgrade, onTrap, send: (ps) => this.got(ps) });
    this.ack = ack;
  }

  got(ps) {
    const credit = [];
    for (const buf of ps) {
      const b = new Uint8Array(buf);
      const id = new DataView(buf).getUint32(1, true);
      const p = { type: b[0], id, payload: b.subarray(5) };
      this.packets.push(p);
      if (p.type === 2) {
        const s = this.streams.get(id) ?? [];
        s.push(p.payload);
        this.streams.set(id, s);
        if (this.ack) credit.push([id, p.payload.length]);
      }
      this.listeners.get(id)?.(p);
    }
    // As vCPU 0's NetHost does after a poll.
    if (credit.length) queueMicrotask(() => this.backend.credit(credit));
  }

  text(id) {
    const parts = this.streams.get(id) ?? [];
    this.streams.delete(id);
    return dec.decode(Buffer.concat(parts));
  }

  closed(id) {
    return this.packets.find((p) => p.id === id && p.type === 4)?.payload[0];
  }

  send(...ps) {
    this.backend.input(ps);
  }
}

const tick = (ms = 0) => new Promise((r) => setTimeout(r, ms));
async function until(fn, what, ms = 10_000) {
  const end = Date.now() + ms;
  while (!fn()) {
    if (Date.now() > end) throw new Error(`timeout: ${what}`);
    await tick(5);
  }
}

// A fake fetch(): routes on the URL, records the requests.
function fakeFetch(log) {
  return async (url, init) => {
    log.push({ url, init, body: init.body ? Buffer.from(init.body) : null });
    const u = new URL(url);
    if (u.hostname === 'nocors.test') throw new TypeError('Failed to fetch');
    if (u.pathname === '/hello') return new Response('hello world', { status: 200, headers: { 'content-type': 'text/plain', 'x-a': 'b' } });
    if (u.pathname === '/echo') return new Response(init.body, { status: 201, headers: { 'content-type': 'application/octet-stream' } });
    if (u.pathname === '/missing') return new Response('nope', { status: 404, statusText: 'Not Found' });
    if (u.pathname === '/moved') {
      const r = new Response('final', { status: 200 });
      Object.defineProperty(r, 'redirected', { value: true });
      Object.defineProperty(r, 'url', { value: 'https://other.test/final' });
      return r;
    }
    if (u.pathname === '/big') {
      let left = 10 << 20;
      let x = 1;
      return new Response(new ReadableStream({
        pull(c) {
          if (left === 0) return c.close();
          const n = Math.min(left, 100_000);
          const chunk = new Uint8Array(n);
          for (let i = 0; i < n; i++) chunk[i] = (x = (x * 1103515245 + 12345) & 0x7fffffff) >> 16;
          left -= n;
          c.enqueue(chunk);
        },
      }));
    }
    return new Response('?', { status: 500 });
  };
}

function bigHash() {
  const h = createHash('sha256');
  let x = 1;
  for (let left = 10 << 20; left > 0;) {
    const n = Math.min(left, 100_000);
    const chunk = new Uint8Array(n);
    for (let i = 0; i < n; i++) chunk[i] = (x = (x * 1103515245 + 12345) & 0x7fffffff) >> 16;
    h.update(chunk);
    left -= n;
  }
  return h.digest('hex');
}

// Splits an HTTP/1.1 response with a chunked or Content-Length body.
function parseResponse(text) {
  const end = text.indexOf('\r\n\r\n');
  const head = text.slice(0, end);
  let rest = text.slice(end + 4);
  const status = Number(head.split(' ')[1]);
  const headers = Object.fromEntries(head.split('\r\n').slice(1).map((l) => [l.slice(0, l.indexOf(':')).toLowerCase(), l.slice(l.indexOf(':') + 2)]));
  let body = '';
  if (headers['transfer-encoding'] === 'chunked') {
    for (;;) {
      const nl = rest.indexOf('\r\n');
      const n = parseInt(rest.slice(0, nl), 16);
      rest = rest.slice(nl + 2);
      if (n === 0) break;
      body += rest.slice(0, n);
      rest = rest.slice(n + 2);
    }
  } else if (headers['content-length']) {
    body = rest.slice(0, Number(headers['content-length']));
  }
  return { status, headers, body, head };
}

const tests = [];
const test = (name, fn) => tests.push({ name, fn });

test('the CA: made once, saved and loaded back; its certificate is a CA', () => {
  const e = new Engine(fakeFetch([]));
  const first = e.backend.ca(null);
  assert.ok(first.fresh);
  const cert = new X509Certificate(first.pem);
  assert.ok(cert.ca);
  assert.match(cert.subject, /CN=wasm-vm fetch network CA [0-9a-f]{8}/);
  assert.ok(cert.verify(cert.publicKey));
  const again = new Engine(fakeFetch([])).backend.ca(first.saved);
  assert.equal(again.fresh, false);
  assert.equal(again.pem, first.pem);
  const broken = first.saved.slice();
  broken[3] ^= 1;
  assert.equal(new Engine(fakeFetch([])).backend.ca(broken).fresh, true);
});

test('fetchnet.wasm has its safety checks: a length past the buffer traps', () => {
  const { w } = new Engine(fakeFetch([])).backend;
  assert.throws(() => w.response_fail(1, 0x7fffffff), WebAssembly.RuntimeError);
});

test('handshake, DNS, refused ports, GET with keep-alive, POST, 404, failures, redirects', async () => {
  const log = [];
  const e = new Engine(fakeFetch(log));
  e.backend.ca(null);
  e.backend.open();
  assert.deepEqual(e.packets.map((p) => p.type), [5, 3]);
  e.send(connect(1, false, '10.0.2.3', 53), data(1, new Uint8Array([0, 7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 4, 115, 105, 116, 101, 4, 116, 101, 115, 116, 0, 0, 1, 0, 1])));
  assert.deepEqual([...e.streams.get(1).at(-1).slice(-4)], [198, 18, 0, 1]);
  e.send(connect(2, true, '198.18.0.1', 22), connect(3, false, '198.18.0.1', 123));
  assert.equal(e.closed(2), 0x44);
  assert.equal(e.closed(3), 0x44);

  e.send(connect(4, true, '198.18.0.1', 80));
  e.send(data(4, 'GET /hello HTTP/1.1\r\nHost: site.test\r\nUser-Agent: curl\r\nAccept: */*\r\n\r\n'));
  await until(() => e.text(4).length > 0 || false, 'GET /hello', 2000).catch(() => {});
  await tick(20);
  const all = [];
  e.streams.set(4, []);
  e.send(data(4, 'GET /missing HTTP/1.1\r\nHost: site.test\r\n\r\nPOST /echo HTTP/1.1\r\nHost: site.test\r\nContent-Length: 5\r\nContent-Type: text/plain\r\n\r\nabcde'));
  await until(() => {
    all.push(e.text(4));
    return all.join('').includes('abcde');
  }, 'the 404 and the POST');
  const text = all.join('');
  const second = text.indexOf('HTTP/1.1 201');
  const r404 = parseResponse(text.slice(0, second));
  assert.equal(r404.status, 404);
  assert.equal(r404.body, 'nope');
  const post = parseResponse(text.slice(second));
  assert.equal(post.status, 201);
  assert.equal(post.body, 'abcde');
  assert.equal(log[0].url, 'http://site.test/hello');
  assert.equal(log[0].init.headers.get('user-agent'), null);
  assert.equal(log[0].init.headers.get('accept'), '*/*');
  assert.equal(log[0].init.credentials, 'omit');
  assert.equal(log[2].init.method, 'POST');
  assert.equal(log[2].body.toString(), 'abcde');
  assert.equal(log[2].init.headers.get('content-type'), 'text/plain');
  assert.equal(e.closed(4), undefined);

  e.send(connect(5, true, '198.18.0.1', 80), data(5, 'GET /x HTTP/1.1\r\nHost: nocors.test\r\n\r\n'));
  let failed = '';
  await until(() => (failed += e.text(5)).includes('\n'.repeat(1)) && failed.includes('CORS'), 'the 502');
  const r502 = parseResponse(failed);
  assert.equal(r502.status, 502);
  assert.match(r502.body, /^wasm-vm fetch network: fetch\(http:\/\/nocors\.test\/x\) failed: TypeError: Failed to fetch\./);

  e.send(connect(6, true, '198.18.0.1', 80), data(6, 'GET /moved HTTP/1.1\r\nHost: site.test\r\n\r\n'));
  let moved = '';
  await until(() => (moved += e.text(6)).includes('0\r\n\r\n'), 'the redirect');
  const r302 = parseResponse(moved);
  assert.equal(r302.status, 302);
  assert.equal(r302.headers.location, 'https://other.test/final');

  const stats = e.backend.stats();
  assert.equal(stats.requests, 5);
  assert.equal(stats.failed, 1);
  assert.equal(stats.refused, 2);
});

// A TLS client (node, OpenSSL) on Wisp stream `id` of `e`.
function tlsClient(e, id, options) {
  let push;
  const duplex = new Duplex({
    read() {},
    write(chunk, _enc, cb) {
      e.send(data(id, new Uint8Array(chunk)));
      cb();
    },
  });
  push = (p) => {
    if (p.type === 2) duplex.push(Buffer.from(p.payload));
    if (p.type === 4) duplex.push(null);
  };
  e.listeners.set(id, push);
  return tls.connect({ socket: duplex, minVersion: 'TLSv1.3', ...options });
}

async function tlsGet(e, id, options, request) {
  e.send(connect(id, true, '198.18.0.1', 443));
  const socket = tlsClient(e, id, options);
  await new Promise((resolve, reject) => {
    socket.once('secureConnect', resolve);
    socket.once('error', reject);
  });
  const chunks = [];
  socket.on('data', (c) => chunks.push(c));
  const ended = new Promise((resolve) => socket.on('end', resolve));
  socket.write(request);
  return { socket, chunks, ended };
}

test('TLS 1.3 (OpenSSL client): suites, groups, HelloRetryRequest, the certificate, a 10 MB body', async () => {
  const e = new Engine(fakeFetch([]));
  const { pem } = e.backend.ca(null);
  e.backend.open();
  const variants = [
    { ciphers: 'TLS_AES_128_GCM_SHA256', ecdhCurve: 'X25519' },
    { ciphers: 'TLS_CHACHA20_POLY1305_SHA256', ecdhCurve: 'P-256' },
    // OpenSSL sends a share for its first group only: P-384 gets a HelloRetryRequest for x25519.
    { ciphers: 'TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256', ecdhCurve: 'P-384:X25519' },
  ];
  let id = 10;
  for (const v of variants) {
    const { socket, chunks, ended } = await tlsGet(e, ++id, { servername: 'secure.test', ca: pem, ALPNProtocols: ['h2', 'http/1.1'], ...v },
      'GET /hello HTTP/1.1\r\nHost: secure.test\r\nConnection: close\r\n\r\n');
    await ended;
    const r = parseResponse(Buffer.concat(chunks).toString());
    assert.equal(r.status, 200, JSON.stringify(v));
    assert.equal(r.body, 'hello world');
    assert.equal(socket.alpnProtocol, 'http/1.1');
    assert.equal(socket.getProtocol(), 'TLSv1.3');
    assert.equal(socket.getCipher().standardName, v.ciphers.split(':').at(-1));
    const cert = socket.getPeerX509Certificate();
    assert.equal(cert.subjectAltName, 'DNS:secure.test');
    assert.equal(cert.checkIssued(new X509Certificate(pem)), true);
    socket.destroy();
  }

  // A name the certificate is for, but a CA the client doesn't know: refused by the client.
  e.send(connect(30, true, '198.18.0.1', 443));
  const bad = tlsClient(e, 30, { servername: 'secure.test' });
  await assert.rejects(new Promise((resolve, reject) => {
    bad.once('secureConnect', resolve);
    bad.once('error', reject);
  }), /self-signed|unable to get local issuer|unable to verify/);
  bad.destroy();

  // TLS 1.1 and older: refused by the server.
  e.send(connect(31, true, '198.18.0.1', 443));
  const old = tlsClient(e, 31, { servername: 'secure.test', ca: pem, minVersion: 'TLSv1', maxVersion: 'TLSv1.1', ciphers: 'DEFAULT@SECLEVEL=0' });
  await assert.rejects(new Promise((resolve, reject) => {
    old.once('secureConnect', resolve);
    old.once('error', reject);
  }), /protocol version|alert/i);
  old.destroy();

  // A client that can do both gets TLS 1.3.
  {
    const { socket } = await tlsGet(e, 32, { servername: 'secure.test', ca: pem, minVersion: 'TLSv1.2' }, '');
    assert.equal(socket.getProtocol(), 'TLSv1.3');
    socket.destroy();
  }

  // 10 MB, keep-alive, then another request on the same connection.
  const { socket, chunks } = await tlsGet(e, 40, { servername: 'secure.test', ca: pem },
    'GET /big HTTP/1.1\r\nHost: secure.test\r\n\r\n');
  const t0 = Date.now();
  await until(() => Buffer.concat(chunks).toString('latin1').endsWith('0\r\n\r\n'), 'the 10 MB body', 60_000);
  const raw = Buffer.concat(chunks).toString('latin1');
  const r = parseResponse(raw);
  assert.equal(r.body.length, 10 << 20);
  assert.equal(createHash('sha256').update(Buffer.from(r.body, 'latin1')).digest('hex'), bigHash());
  const ms = Date.now() - t0;
  chunks.length = 0;
  socket.write('GET /hello HTTP/1.1\r\nHost: secure.test\r\n\r\n');
  await until(() => Buffer.concat(chunks).toString().endsWith('0\r\n\r\n'), 'the next request');
  assert.equal(parseResponse(Buffer.concat(chunks).toString()).body, 'hello world');
  socket.destroy();
  console.log(`     (10 MB over TLS in ${ms} ms)`);
  const stats = e.backend.stats();
  assert.equal(stats.tls, 7);
  assert.equal(stats.tls_failed, 1); // the TLS 1.1 client (the other one hung up itself)
});

// OpenSSL's session (DER) has flags [13] with SSL_SESS_FLAG_EXTMS (1) when the extended master
// secret was used.
const usedEms = (socket) => /ad03020101/.test(socket.getSession().toString('hex'));
// SSL_OP_NO_EXTENDED_MASTER_SECRET (OpenSSL 3; node doesn't name it).
const noEms = 1;

test('TLS 1.2 (OpenSSL client): its suites, groups, EMS or not, the refused ones, renegotiation, a 10 MB body', async () => {
  const e = new Engine(fakeFetch([]));
  const { pem } = e.backend.ca(null);
  e.backend.open();
  const v12 = { minVersion: 'TLSv1.2', maxVersion: 'TLSv1.2' };
  const variants = [
    // (The certificate's key is on P-256: an OpenSSL client wants it in its own list.)
    { ciphers: 'ECDHE-ECDSA-AES128-GCM-SHA256', ecdhCurve: 'P-256:X25519', name: 'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256', group: 'X25519' },
    { ciphers: 'ECDHE-ECDSA-CHACHA20-POLY1305', ecdhCurve: 'P-256', name: 'TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256', group: 'prime256v1' },
    { ciphers: 'ECDHE-ECDSA-AES256-GCM-SHA384', ecdhCurve: 'X25519:P-256', name: 'TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384', group: 'X25519' },
    // Node's default list (AES-128-GCM first).
    { name: 'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256', group: 'X25519' },
    // Without the extended master secret, as busybox's TLS.
    { ciphers: 'ECDHE-ECDSA-AES128-GCM-SHA256', ecdhCurve: 'P-256:X25519', secureOptions: noEms, name: 'TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256', group: 'X25519', ems: false },
  ];
  let id = 10;
  for (const { name, group, ems = true, ...v } of variants) {
    const { socket, chunks, ended } = await tlsGet(e, ++id, { servername: 'secure.test', ca: pem, ALPNProtocols: ['h2', 'http/1.1'], ...v12, ...v },
      'GET /hello HTTP/1.1\r\nHost: secure.test\r\nConnection: close\r\n\r\n');
    await ended;
    const r = parseResponse(Buffer.concat(chunks).toString());
    assert.equal(r.status, 200, name);
    assert.equal(r.body, 'hello world');
    assert.equal(socket.getProtocol(), 'TLSv1.2');
    assert.equal(socket.getCipher().standardName, name);
    assert.equal(socket.alpnProtocol, 'http/1.1');
    assert.equal(usedEms(socket), ems, `${name}: EMS`);
    assert.equal(socket.getEphemeralKeyInfo().name, group);
    const cert = socket.getPeerX509Certificate();
    assert.equal(cert.subjectAltName, 'DNS:secure.test');
    assert.equal(cert.checkIssued(new X509Certificate(pem)), true);
    socket.destroy();
  }

  // Refused with an alert: CBC only, RSA key exchange only, ECDHE-RSA only.
  for (const ciphers of ['ECDHE-ECDSA-AES128-SHA256:ECDHE-ECDSA-AES128-SHA', 'AES128-GCM-SHA256:AES256-SHA256', 'ECDHE-RSA-AES128-GCM-SHA256']) {
    e.send(connect(++id, true, '198.18.0.1', 443));
    const bad = tlsClient(e, id, { servername: 'secure.test', ca: pem, ...v12, ciphers });
    await assert.rejects(new Promise((resolve, reject) => {
      bad.once('secureConnect', resolve);
      bad.once('error', reject);
    }), /handshake failure/i, ciphers);
    bad.destroy();
  }

  // Renegotiation: refused (a no_renegotiation warning; OpenSSL gives up on the connection).
  {
    const { socket } = await tlsGet(e, ++id, { servername: 'secure.test', ca: pem, ...v12 }, '');
    const err = await new Promise((resolve) => {
      socket.on('error', resolve);
      socket.renegotiate({}, resolve);
    });
    assert.match(String(err), /no renegotiation|renegotiat/i);
    socket.destroy();
  }

  // 10 MB, then another request on the same connection.
  const { socket, chunks } = await tlsGet(e, 40, { servername: 'secure.test', ca: pem, ...v12, ciphers: 'ECDHE-ECDSA-AES128-GCM-SHA256' },
    'GET /big HTTP/1.1\r\nHost: secure.test\r\n\r\n');
  const t0 = Date.now();
  await until(() => Buffer.concat(chunks).toString('latin1').endsWith('0\r\n\r\n'), 'the 10 MB body', 60_000);
  const r = parseResponse(Buffer.concat(chunks).toString('latin1'));
  assert.equal(r.body.length, 10 << 20);
  assert.equal(createHash('sha256').update(Buffer.from(r.body, 'latin1')).digest('hex'), bigHash());
  const ms = Date.now() - t0;
  chunks.length = 0;
  socket.write('GET /hello HTTP/1.1\r\nHost: secure.test\r\n\r\n');
  await until(() => Buffer.concat(chunks).toString().endsWith('0\r\n\r\n'), 'the next request');
  assert.equal(parseResponse(Buffer.concat(chunks).toString()).body, 'hello world');
  socket.destroy();
  console.log(`     (10 MB over TLS 1.2 in ${ms} ms)`);
  const stats = e.backend.stats();
  assert.equal(stats.tls, 10);
  assert.equal(stats.tls_failed, 3);
});

test('flow control: without credit, a body stops at the window', async () => {
  const e = new Engine(fakeFetch([]), { ack: false });
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80), data(1, 'GET /big HTTP/1.1\r\nHost: a.test\r\n\r\n'));
  await tick(300);
  const sent = (e.streams.get(1) ?? []).reduce((n, p) => n + p.length, 0);
  assert.ok(sent > 1 << 20 && sent < 2 << 20, `${sent} bytes went out`);
  e.backend.credit([[1, sent]]);
  await tick(100);
  const more = (e.streams.get(1) ?? []).reduce((n, p) => n + p.length, 0);
  assert.ok(more > sent, 'credit lets more go');
  // The guest goes away: the fetch is cancelled.
  e.send(close(1));
  await tick(50);
  assert.equal(e.backend.stats().fetching, 0);
});

// A fake browser WebSocket: opens (or fails) on the next tick, records what is sent, and the
// test plays the server with `serverSend` and `serverClose`.
class FakeWebSocket {
  static all = [];

  constructor(url, protocols) {
    if (protocols.includes('bad token')) throw new DOMException('bad protocol', 'SyntaxError');
    Object.assign(this, { url, protocols, sent: [], closed: null, protocol: '', binaryType: 'blob', readyState: 0, bufferedAmount: 0 });
    FakeWebSocket.all.push(this);
    setTimeout(() => {
      if (url.includes('down.test')) return this.onclose?.({ code: 1006, reason: '' });
      this.protocol = protocols.find((p) => p === 'v2') ?? '';
      this.readyState = 1;
      this.onopen?.();
    }, 1);
  }

  send(data) {
    this.sent.push(typeof data === 'string' ? data : Buffer.from(data));
    if (this.slow) this.bufferedAmount += data.length;
  }

  close(code, reason) {
    this.closed = [code, reason];
  }

  serverSend(data) {
    this.onmessage?.({ data: typeof data === 'string' ? data : data.buffer.slice(data.byteOffset, data.byteOffset + data.length) });
  }

  serverClose(code, reason) {
    this.onclose?.({ code, reason });
  }
}

// A client's (masked) frame.
function wsFrame(opcode, payload, fin = true) {
  const p = typeof payload === 'string' ? enc.encode(payload) : payload;
  const len = p.length < 126 ? [p.length] : p.length < 65536 ? [126, p.length >> 8, p.length & 255] : [127, 0, 0, 0, 0, 0, p.length >> 16, (p.length >> 8) & 255, p.length & 255];
  const key = [1, 2, 3, 4];
  return Buffer.from([(fin ? 0x80 : 0) | opcode, 0x80 | len[0], ...len.slice(1), ...key, ...p.map((b, i) => b ^ key[i & 3])]);
}

// The server's (unmasked) frames in `bytes`: [opcode, payload].
function wsFrames(bytes) {
  const out = [];
  for (let at = 0; at < bytes.length;) {
    let len = bytes[at + 1] & 0x7f;
    let head = 2;
    if (len === 126) [len, head] = [bytes.readUInt16BE(at + 2), 4];
    else if (len === 127) [len, head] = [Number(bytes.readBigUInt64BE(at + 2)), 10];
    out.push([bytes[at] & 0x0f, bytes.subarray(at + head, at + head + len)]);
    at += head + len;
  }
  return out;
}

const upgrade = (path, protocols = '') => `GET ${path} HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
  `Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n${protocols ? `Sec-WebSocket-Protocol: ${protocols}\r\n` : ''}\r\n`;

test('WebSockets: the 101 once open, messages and close both ways, a failed open, the guest going away', async () => {
  const e = new Engine(fakeFetch([]), { WebSocket: FakeWebSocket });
  e.backend.ca(null);
  e.backend.open();
  const bytes = (id) => Buffer.concat(e.streams.get(id) ?? []);
  e.send(connect(1, true, '198.18.0.1', 8080), data(1, upgrade('/chat?x=1', 'v1, v2')));
  await until(() => bytes(1).length > 0, '101');
  const ws = FakeWebSocket.all.at(-1);
  assert.equal(ws.url, 'ws://ws.test/chat?x=1');
  assert.deepEqual(ws.protocols, ['v1', 'v2']);
  assert.equal(ws.binaryType, 'arraybuffer');
  assert.equal(bytes(1).toString(), 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: v2\r\n\r\n');
  e.streams.set(1, []);
  // Guest to server: text, binary in fragments, a large one; a ping answered here.
  const large = new Uint8Array(200_000).map((_, i) => i * 13);
  e.send(data(1, Buffer.concat([wsFrame(1, 'héllo'), wsFrame(2, 'ab', false), wsFrame(9, 'p'), wsFrame(0, 'c'), wsFrame(2, large)])));
  assert.deepEqual(ws.sent.slice(0, 2), ['héllo', Buffer.from('abc')]);
  assert.ok(Buffer.from(large).equals(ws.sent[2]));
  assert.deepEqual(wsFrames(bytes(1)), [[0xa, Buffer.from('p')]]);
  e.streams.set(1, []);
  // Server to guest: text stays text, binary binary.
  ws.serverSend('hi there');
  ws.serverSend(large);
  const got = wsFrames(bytes(1));
  assert.deepEqual(got.map((f) => f[0]), [1, 2]);
  assert.equal(got[0][1].toString(), 'hi there');
  assert.ok(got[1][1].equals(Buffer.from(large)));
  e.streams.set(1, []);
  // The guest closes with 1001: the browser may only send 1000. Its close waits a moment for the
  // server's last messages, which still reach the guest.
  e.send(data(1, wsFrame(8, Buffer.from([0x03, 0xe9, 0x62, 0x79, 0x65]))));
  assert.equal(ws.closed, null);
  ws.serverSend('late answer');
  assert.deepEqual(wsFrames(bytes(1)), [[1, Buffer.from('late answer')]]);
  e.streams.set(1, []);
  await until(() => ws.closed !== null, 'the close');
  assert.deepEqual(ws.closed, [1000, 'bye']);
  ws.serverClose(1000, 'bye');
  assert.deepEqual(wsFrames(bytes(1)), [[8, Buffer.from([0x03, 0xe8, 0x62, 0x79, 0x65])]]);
  assert.equal(e.closed(1), 0x02);

  // The server closes first; the guest answers.
  e.send(connect(2, true, '198.18.0.1', 80), data(2, upgrade('/x')));
  await until(() => bytes(2).length > 0, '101');
  e.streams.set(2, []);
  FakeWebSocket.all.at(-1).serverClose(4001, 'done');
  assert.deepEqual(wsFrames(bytes(2)), [[8, Buffer.from([0x0f, 0xa1, ...enc.encode('done')])]]);
  assert.equal(e.closed(2), undefined);
  e.send(data(2, wsFrame(8, Buffer.from([0x0f, 0xa1]))));
  assert.equal(e.closed(2), 0x02);

  // No connection, or a subprotocol the browser refuses: a 502 that says why.
  e.send(connect(3, true, '198.18.0.1', 80), data(3, upgrade('/x').replace('ws.test', 'down.test')));
  await until(() => e.closed(3) !== undefined, '502');
  assert.match(bytes(3).toString(), /^HTTP\/1\.1 502 Bad Gateway\r\n[^]*new WebSocket\(ws:\/\/down\.test\/x\) didn't open \(1006\)/);
  e.send(connect(4, true, '198.18.0.1', 80), data(4, upgrade('/x', 'bad token')));
  await until(() => e.closed(4) !== undefined, '502');
  assert.match(bytes(4).toString(), /502 Bad Gateway[^]*failed: SyntaxError: bad protocol/);

  // The guest goes away: the WebSocket is closed.
  e.send(connect(5, true, '198.18.0.1', 80), data(5, upgrade('/x')));
  await until(() => bytes(5).length > 0, '101');
  e.send(close(5));
  assert.deepEqual(FakeWebSocket.all.at(-1).closed, [undefined, undefined]);
  assert.equal(e.backend.stats().fetching, 0);
  assert.equal(e.backend.stats().websockets, 5);
});

test('bytes that aren\'t UTF-8: %XX in the URL, a header\'s as they are; no valid URL: 400, a WebSocket\'s 502', async () => {
  const log = [];
  // (`upgrade`: as on a page on https://, which looks into the URL.)
  const e = new Engine(fakeFetch(log), { WebSocket: FakeWebSocket, upgrade: true });
  e.backend.ca(null);
  e.backend.open();
  const raw = (text) => Buffer.from(text, 'latin1');
  e.send(connect(1, true, '198.18.0.1', 80), data(1, raw('GET /caf\xe9?q=\xff\xc3\xa9 HTTP/1.1\r\nHost: raw.test\r\nX-Name: caf\xe9 \xc3\xa9\r\n\r\n')));
  await until(() => e.streams.has(1), 'the answer');
  assert.equal(log[0].url, 'https://raw.test/caf%E9?q=%FF%C3%A9');
  assert.equal(log[0].init.headers.get('x-name'), 'caf\xe9 \xc3\xa9');
  await until(() => e.backend.stats().fetching === 0, 'its end');
  e.text(1);
  for (const url of ['http://a\xe9.test/x', 'http://[::/']) {
    e.send(data(1, raw(`GET ${url} HTTP/1.1\r\nHost: raw.test\r\n\r\n`)));
    const r = parseResponse(e.text(1));
    assert.equal(r.status, 400);
    assert.match(r.body, /is not a valid URL/);
  }
  e.send(data(1, 'HEAD / HTTP/1.1\r\nHost: [::\r\n\r\n'));
  assert.match(e.text(1), /^HTTP\/1.1 400 .*\r\n\r\n$/s);
  assert.equal(log.length, 1);
  assert.equal(e.closed(1), undefined);

  e.send(connect(2, true, '198.18.0.1', 80), data(2, raw(upgrade('/caf\xe9'))));
  assert.equal(FakeWebSocket.all.at(-1).url, 'wss://ws.test/caf%E9');
  await until(() => e.streams.has(2), '101');
  const opened = FakeWebSocket.all.length;
  e.send(connect(3, true, '198.18.0.1', 80), data(3, raw(upgrade('http://\xe9/'))));
  assert.match(e.text(3), /^HTTP\/1.1 502 .*http:\/\/%E9\/ is not a valid URL/s);
  assert.equal(FakeWebSocket.all.length, opened);
});

test('WebSockets: the messages for the guest wait for the engine\'s credit', async () => {
  const e = new Engine(fakeFetch([]), { WebSocket: FakeWebSocket, ack: false });
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80), data(1, upgrade('/x')));
  await until(() => (e.streams.get(1) ?? []).length > 0, '101');
  const ws = FakeWebSocket.all.at(-1);
  const sent = () => (e.streams.get(1) ?? []).reduce((n, p) => n + p.length, 0);
  for (let i = 0; i < 40; i++) ws.serverSend(new Uint8Array(100_000).fill(i));
  ws.serverClose(1000, '');
  const first = sent();
  assert.ok(first > 1 << 20 && first < 1.2 * (1 << 20), `${first} bytes went out`);
  e.backend.credit([[1, first]]);
  await tick(10);
  assert.ok(sent() > first, 'credit lets more go');
  e.backend.credit([[1, 1 << 30]]);
  e.backend.credit([[1, 1 << 30]]);
  e.backend.credit([[1, 1 << 30]]);
  e.backend.credit([[1, 1 << 30]]);
  await tick(10);
  const frames = wsFrames(Buffer.concat(e.streams.get(1)).subarray(Buffer.concat(e.streams.get(1)).indexOf('\r\n\r\n') + 4));
  assert.equal(frames.length, 41);
  assert.deepEqual(frames.at(-1), [8, Buffer.from([0x03, 0xe8])]);
});

// The CONTINUE packets the engine got for a stream (their buffer_remaining).
const continues = (e, id) => e.packets.filter((p) => p.id === id && p.type === 3).map((p) => new DataView(p.payload.buffer, p.payload.byteOffset).getUint32(0, true));

test('WebSockets: the guest\'s upload waits while the browser\'s WebSocket has too much to send', async () => {
  const e = new Engine(fakeFetch([]), { WebSocket: FakeWebSocket });
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80), data(1, upgrade('/x')));
  await until(() => (e.streams.get(1) ?? []).length > 0, '101');
  const ws = FakeWebSocket.all.at(-1);
  ws.slow = true;
  const before = continues(e, 1).length;
  // 130 packets of 10 KB messages: the 128th (with the upgrade's) would renew the window, but
  // over 1 MiB is waiting in the browser by then.
  e.send(...Array.from({ length: 130 }, () => data(1, wsFrame(2, new Uint8Array(10_000)))));
  assert.equal(ws.sent.length, 130);
  await tick(30);
  assert.equal(continues(e, 1).length, before);
  ws.bufferedAmount = 0;
  await until(() => continues(e, 1).length > before, 'the window after the browser sent it');
  assert.deepEqual(continues(e, 1).slice(before), [128]);
});

// A fake WebSocketStream: opens (or fails) on the next tick; its readable is read only on demand
// (`pulled` counts the server's messages read, `outbox` holds the rest); its writes finish at once,
// or with `hold` only on `release()`. The test plays the server with `serverSend`, `serverClose`
// and `serverBreak`.
class FakeWebSocketStream {
  static all = [];

  constructor(url, { protocols = [] } = {}) {
    if (protocols.includes('bad token')) throw new DOMException('bad protocol', 'SyntaxError');
    Object.assign(this, { url, protocols, sent: [], closedWith: null, outbox: [], pulled: 0, hold: false, held: [] });
    FakeWebSocketStream.all.push(this);
    let open, refuse, closed, broke;
    this.opened = new Promise((resolve, reject) => ([open, refuse] = [resolve, reject]));
    this.closed = new Promise((resolve, reject) => ([closed, broke] = [resolve, reject]));
    const readable = new ReadableStream({
      pull: async (c) => {
        while (this.outbox.length === 0) await new Promise((r) => (this.more = r));
        const m = this.outbox.shift();
        if (m.close === undefined) {
          this.pulled++;
          return c.enqueue(m.data);
        }
        if (m.close === 1006) {
          const err = Object.assign(new Error('WebSocket was not cleanly closed.'), { name: 'WebSocketError', closeCode: 1006, reason: '' });
          c.error(err);
          return broke(err);
        }
        c.close();
        closed({ closeCode: m.close, reason: m.reason });
      },
    }, { highWaterMark: 0 });
    const writable = new WritableStream({
      write: (chunk) => {
        this.sent.push(typeof chunk === 'string' ? chunk : Buffer.from(chunk));
        if (this.hold) return new Promise((r) => this.held.push(r));
      },
    });
    setTimeout(() => {
      if (url.includes('down.test')) {
        refuse(Object.assign(new Error('WebSocket closed before handshake complete.'), { name: 'WebSocketError', closeCode: null }));
        return broke(Object.assign(new Error('closed'), { name: 'WebSocketError', closeCode: 1006 }));
      }
      open({ readable, writable, protocol: protocols.find((p) => p === 'v2') ?? '', extensions: '' });
    }, 1);
  }

  close(info) {
    this.closedWith = [info?.closeCode, info?.reason];
  }

  release() {
    this.hold = false;
    for (const r of this.held.splice(0)) r();
  }

  push(m) {
    this.outbox.push(m);
    this.more?.();
  }

  serverSend(data) {
    this.push({ data: typeof data === 'string' ? data : data.buffer.slice(data.byteOffset, data.byteOffset + data.length) });
  }

  serverClose(code, reason) {
    this.push({ close: code, reason });
  }

  serverBreak() {
    this.push({ close: 1006 });
  }
}

test('WebSocketStream: the 101 once open, messages and close both ways, a failed open, a broken one, the guest going away', async () => {
  const e = new Engine(fakeFetch([]), { WebSocketStream: FakeWebSocketStream });
  e.backend.ca(null);
  e.backend.open();
  const bytes = (id) => Buffer.concat(e.streams.get(id) ?? []);
  e.send(connect(1, true, '198.18.0.1', 8080), data(1, upgrade('/chat?x=1', 'v1, v2')));
  await until(() => bytes(1).length > 0, '101');
  const ws = FakeWebSocketStream.all.at(-1);
  assert.equal(ws.url, 'ws://ws.test/chat?x=1');
  assert.deepEqual(ws.protocols, ['v1', 'v2']);
  assert.equal(bytes(1).toString(), 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
    'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: v2\r\n\r\n');
  e.streams.set(1, []);
  // Guest to server: text, binary in fragments, a large one; a ping answered here.
  const large = new Uint8Array(200_000).map((_, i) => i * 13);
  e.send(data(1, Buffer.concat([wsFrame(1, 'héllo'), wsFrame(2, 'ab', false), wsFrame(9, 'p'), wsFrame(0, 'c'), wsFrame(2, large)])));
  await until(() => ws.sent.length === 3, 'the messages');
  assert.deepEqual(ws.sent.slice(0, 2), ['héllo', Buffer.from('abc')]);
  assert.ok(Buffer.from(large).equals(ws.sent[2]));
  assert.deepEqual(wsFrames(bytes(1)), [[0xa, Buffer.from('p')]]);
  e.streams.set(1, []);
  // Server to guest: text stays text, binary binary.
  ws.serverSend('hi there');
  ws.serverSend(large);
  await until(() => wsFrames(bytes(1)).length === 2, 'the frames');
  const got = wsFrames(bytes(1));
  assert.deepEqual(got.map((f) => f[0]), [1, 2]);
  assert.equal(got[0][1].toString(), 'hi there');
  assert.ok(got[1][1].equals(Buffer.from(large)));
  e.streams.set(1, []);
  // The guest closes with 1001: the browser may only send 1000. Its close waits a moment for the
  // server's last messages, which still reach the guest.
  e.send(data(1, wsFrame(8, Buffer.from([0x03, 0xe9, 0x62, 0x79, 0x65]))));
  await tick(20);
  assert.equal(ws.closedWith, null);
  ws.serverSend('late answer');
  await until(() => bytes(1).length > 0, 'the late answer');
  assert.deepEqual(wsFrames(bytes(1)), [[1, Buffer.from('late answer')]]);
  e.streams.set(1, []);
  await until(() => ws.closedWith !== null, 'the close');
  assert.deepEqual(ws.closedWith, [1000, 'bye']);
  ws.serverClose(1000, 'bye');
  await until(() => e.closed(1) !== undefined, 'the end');
  assert.deepEqual(wsFrames(bytes(1)), [[8, Buffer.from([0x03, 0xe8, 0x62, 0x79, 0x65])]]);
  assert.equal(e.closed(1), 0x02);

  // The server closes first; the guest answers.
  e.send(connect(2, true, '198.18.0.1', 80), data(2, upgrade('/x')));
  await until(() => bytes(2).length > 0, '101');
  e.streams.set(2, []);
  FakeWebSocketStream.all.at(-1).serverClose(4001, 'done');
  await until(() => bytes(2).length > 0, 'the close');
  assert.deepEqual(wsFrames(bytes(2)), [[8, Buffer.from([0x0f, 0xa1, ...enc.encode('done')])]]);
  assert.equal(e.closed(2), undefined);
  e.send(data(2, wsFrame(8, Buffer.from([0x0f, 0xa1]))));
  assert.equal(e.closed(2), 0x02);

  // No connection, or a subprotocol the browser refuses: a 502 that says why.
  e.send(connect(3, true, '198.18.0.1', 80), data(3, upgrade('/x').replace('ws.test', 'down.test')));
  await until(() => e.closed(3) !== undefined, '502');
  assert.match(bytes(3).toString(), /^HTTP\/1\.1 502 Bad Gateway\r\n[^]*new WebSocketStream\(ws:\/\/down\.test\/x\) didn't open \(1006\)/);
  e.send(connect(4, true, '198.18.0.1', 80), data(4, upgrade('/x', 'bad token')));
  await until(() => e.closed(4) !== undefined, '502');
  assert.match(bytes(4).toString(), /502 Bad Gateway[^]*new WebSocketStream\([^]*failed: SyntaxError: bad protocol/);

  // The guest goes away: the WebSocketStream is closed.
  e.send(connect(5, true, '198.18.0.1', 80), data(5, upgrade('/x')));
  await until(() => bytes(5).length > 0, '101');
  e.send(close(5));
  assert.deepEqual(FakeWebSocketStream.all.at(-1).closedWith, [undefined, undefined]);

  // The server's connection breaks (1006): so does the guest's.
  e.send(connect(6, true, '198.18.0.1', 80), data(6, upgrade('/x')));
  await until(() => bytes(6).length > 0, '101');
  FakeWebSocketStream.all.at(-1).serverBreak();
  await until(() => e.closed(6) !== undefined, 'the broken connection');
  assert.notEqual(e.closed(6), 0x02);
  assert.equal(e.backend.stats().fetching, 0);
  assert.equal(e.backend.stats().websockets, 6);
});

test('WebSocketStream: read only as fast as the engine takes the messages; the guest\'s upload waits for the writes', async () => {
  const e = new Engine(fakeFetch([]), { WebSocketStream: FakeWebSocketStream, ack: false });
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80), data(1, upgrade('/x')));
  await until(() => (e.streams.get(1) ?? []).length > 0, '101');
  const ws = FakeWebSocketStream.all.at(-1);
  const sent = () => (e.streams.get(1) ?? []).reduce((n, p) => n + p.length, 0);
  for (let i = 0; i < 40; i++) ws.serverSend(new Uint8Array(100_000).fill(i));
  ws.serverClose(1000, '');
  await tick(20);
  // Read until the window was full: the rest is still the server's.
  const first = sent();
  assert.ok(first > 1 << 20 && first < 1.2 * (1 << 20), `${first} bytes went out`);
  assert.equal(ws.pulled, 11);
  assert.equal(ws.outbox.length, 30);
  e.backend.credit([[1, first]]);
  await tick(20);
  assert.ok(sent() > first, 'credit lets more go');
  assert.ok(ws.pulled > 11 && ws.pulled < 25, `${ws.pulled} read`);
  for (let i = 0; i < 6; i++) {
    e.backend.credit([[1, 1 << 30]]);
    await tick(10);
  }
  const all = Buffer.concat(e.streams.get(1));
  const frames = wsFrames(all.subarray(all.indexOf('\r\n\r\n') + 4));
  assert.equal(frames.length, 41);
  assert.ok(frames.slice(0, 40).every((f, i) => f[0] === 2 && f[1].length === 100_000 && f[1][0] === i));
  assert.deepEqual(frames.at(-1), [8, Buffer.from([0x03, 0xe8])]);

  // The guest's upload: with the browser's writes not done, the window waits past 1 MiB.
  e.send(connect(2, true, '198.18.0.1', 80), data(2, upgrade('/x')));
  await until(() => (e.streams.get(2) ?? []).length > 0, '101');
  const up = FakeWebSocketStream.all.at(-1);
  up.hold = true;
  const before = continues(e, 2).length;
  e.send(...Array.from({ length: 130 }, (_, i) => data(2, wsFrame(2, new Uint8Array(10_000).fill(i)))));
  await tick(30);
  assert.equal(up.sent.length, 1); // the first write, not done yet
  assert.equal(continues(e, 2).length, before);
  up.release();
  await until(() => up.sent.length === 130, 'the writes');
  await until(() => continues(e, 2).length > before, 'the window after the writes');
  assert.deepEqual(continues(e, 2).slice(before), [128]);
  assert.ok(up.sent.every((b, i) => b.length === 10_000 && b[0] === i));
});

test('a CORS proxy (#proxy=): its hosts\' URLs go through it, a redirect comes back as the guest\'s URL', async () => {
  const opts = (h) => fetchOptions(new URLSearchParams(h)).proxy;
  assert.equal(opts('net=fetch'), null);
  assert.deepEqual(opts('net=fetch&proxy=http://127.0.0.1:8082/'), { prefix: 'http://127.0.0.1:8082/', hosts: null, host: '127.0.0.1:8082' });
  assert.deepEqual(opts('net=fetch&proxy=https://p.test/?url=&proxyhosts=deb.debian.org,*.alpinelinux.org.').hosts, ['deb.debian.org', '*.alpinelinux.org']);
  assert.throws(() => opts('net=fetch&proxyhosts=deb.debian.org'), /proxy=/);
  assert.throws(() => opts('net=fetch&proxy=ftp://p.test/'));
  assert.throws(() => opts('net=fetch&proxy=nope'));
  assert.throws(() => opts('net=fetch&proxy=http://p.test/&proxyhosts=,'));
  assert.throws(() => opts('net=fetch&proxy=http://p.test/&proxyhosts=a/b'));

  const backend = (proxy, upgrade = false) => new FetchBackend(module, { ports: [80, 443], upgrade, proxy, fetch: async () => null, send: () => {} });
  const all = backend(opts('net=fetch&proxy=http://127.0.0.1:8082/tok/'));
  assert.equal(all.target('https://deb.debian.org/debian/dists/trixie/InRelease'), 'http://127.0.0.1:8082/tok/https://deb.debian.org/debian/dists/trixie/InRelease');
  assert.equal(all.target('http://a.test/x?y=1'), 'http://127.0.0.1:8082/tok/http://a.test/x?y=1');
  assert.equal(all.unproxied('http://127.0.0.1:8082/tok/https://deb.debian.org/b'), 'https://deb.debian.org/b');
  assert.equal(all.unproxied('https://elsewhere.test/'), 'https://elsewhere.test/');
  const some = backend(opts('net=fetch&proxy=https://p.test/?url=&proxyhosts=deb.debian.org,*.alpinelinux.org'), true);
  assert.equal(some.target('https://deb.debian.org/a b'), `https://p.test/?url=${encodeURIComponent('https://deb.debian.org/a b')}`);
  assert.equal(some.target('http://dl-cdn.alpinelinux.org/x'), `https://p.test/?url=${encodeURIComponent('http://dl-cdn.alpinelinux.org/x')}`);
  assert.equal(some.unproxied(`https://p.test/?url=${encodeURIComponent('https://deb.debian.org/z')}`), 'https://deb.debian.org/z');
  // Other hosts as without a proxy (http:// as https:// on an https:// page).
  assert.equal(some.target('http://alpinelinux.org/'), 'https://alpinelinux.org/');
  assert.equal(some.target('https://cdn.test/'), 'https://cdn.test/');
  // An https:// page can't use an http:// proxy but on localhost.
  assert.throws(() => backend(opts('net=fetch&proxy=http://p.test/'), true), /mixed content/);
  backend(opts('net=fetch&proxy=http://localhost:8082/'), true);

  // A request through it, and a redirect the proxy let the browser follow.
  const log = [];
  const e = new Engine(async (url, init) => {
    log.push(url);
    if (url.endsWith('/moved')) {
      const r = new Response('final', { status: 200 });
      Object.defineProperty(r, 'redirected', { value: true });
      Object.defineProperty(r, 'url', { value: 'http://127.0.0.1:8082/https://deb.debian.org/final' });
      return r;
    }
    return new Response('via proxy', { status: 200, headers: { 'content-type': 'text/plain' } });
  });
  e.backend.proxy = opts('net=fetch&proxy=http://127.0.0.1:8082/&proxyhosts=deb.debian.org');
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80));
  e.send(data(1, 'GET /debian/x HTTP/1.1\r\nHost: deb.debian.org\r\n\r\n'));
  await until(() => (e.streams.get(1) ?? []).length > 0 && /via proxy/.test(Buffer.concat(e.streams.get(1)).toString()), 'the proxied GET');
  e.streams.set(1, []);
  e.send(data(1, 'GET /moved HTTP/1.1\r\nHost: deb.debian.org\r\n\r\n'));
  await until(() => /redirected/.test(Buffer.concat(e.streams.get(1) ?? []).toString()), 'the redirect');
  const r = parseResponse(e.text(1));
  assert.equal(r.status, 302);
  assert.equal(r.headers.location, 'https://deb.debian.org/final');
  e.send(connect(2, true, '198.18.0.2', 80));
  e.send(data(2, 'GET /y HTTP/1.1\r\nHost: other.test\r\n\r\n'));
  await until(() => log.length === 3, 'the direct GET');
  assert.deepEqual(log, ['http://127.0.0.1:8082/http://deb.debian.org/debian/x', 'http://127.0.0.1:8082/http://deb.debian.org/moved', 'http://other.test/y']);
});

test('options, and the CA as a cpio archive after an initramfs', () => {
  assert.equal(fetchOptions(new URLSearchParams('wisp=x')), null);
  assert.deepEqual(fetchOptions(new URLSearchParams('net=fetch')).ports, [80, 443, 8080, 8443]);
  assert.deepEqual(fetchOptions(new URLSearchParams('net=fetch&ports=80,9000')).ports, [80, 9000]);
  assert.throws(() => fetchOptions(new URLSearchParams('net=fetch&ports=53')));
  // IPv6: on for a Wisp server unless ipv6=0; the fetch network is IPv4 only.
  assert.equal(fetchOptions(new URLSearchParams('net=fetch')).ipv6, false);
  assert.throws(() => fetchOptions(new URLSearchParams('net=fetch&ipv6=1')));
  assert.equal(netOptions('#wisp=ws://x/').ipv6, true);
  assert.equal(netOptions('#wisp=ws://x/&ipv6=0').ipv6, false);
  assert.throws(() => netOptions('#wisp=ws://x/&ipv6=no'));
  const pem = '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n';
  const cpio = caCpio(pem);
  assert.equal(cpio.length % 4, 0);
  const names = [];
  for (let at = 0; at < cpio.length;) {
    const h = dec.decode(cpio.subarray(at, at + 110));
    assert.equal(h.slice(0, 6), '070701');
    const field = (i) => parseInt(h.slice(6 + 8 * i, 14 + 8 * i), 16);
    const nameSize = field(11);
    const size = field(6);
    const name = dec.decode(cpio.subarray(at + 110, at + 110 + nameSize - 1));
    names.push([name, field(1).toString(8)]);
    at += Math.ceil((110 + nameSize) / 4) * 4;
    if (name === 'wasm-vm/ca.pem') assert.equal(dec.decode(cpio.subarray(at, at + size)), pem);
    at += Math.ceil(size / 4) * 4;
  }
  assert.deepEqual(names, [['wasm-vm', '40755'], ['wasm-vm/ca.pem', '100644'], ['TRAILER!!!', '0']]);
  const joined = appendCpio(new Uint8Array(5).fill(1), cpio);
  assert.equal(joined.length, 8 + cpio.length);
  assert.deepEqual([...joined.subarray(5, 8)], [0, 0, 0]);
});

test('FetchNet: a flood of DNS requests while the worker is busy is bounded, TCP goes on, and on once it took them', () => {
  const delivered = [];
  const posted = [];
  const net = new FetchNet((m) => delivered.push(m), () => {});
  net.worker = { postMessage: (m) => posted.push(m) };
  net.open();
  const inputs = () => posted.filter((m) => m.type === 'input').flatMap((m) => m.packets);
  const connect = (id, kind, port) => packet(1, id, new Uint8Array([kind, port, 0, 0x31]));
  net.send([connect(1, 1, 80), connect(2, 2, 53)]);
  for (let i = 0; i < 5000; i++) net.send([packet(2, 2, new Uint8Array(1200)), packet(2, 2, new Uint8Array(0))]);
  const bytes = inputs().reduce((sum, p) => sum + p.byteLength, 0);
  assert.ok(bytes > 128 << 10 && bytes <= 256 << 10, `${bytes} bytes`);
  const before = inputs().length;
  // Another flow gets a CLOSE at once; TCP goes on.
  net.send([connect(3, 2, 53), packet(2, 3, enc.encode('x')), packet(2, 1, enc.encode('tcp'))]);
  assert.equal(inputs().length, before + 1);
  assert.deepEqual([...new Uint8Array(delivered.at(-1).bytes)], [4, 3, 0, 0, 0, 0x49]);
  net.message({ type: 'handled', generation: 1, bytes: net.sentBytes });
  net.send([packet(2, 2, enc.encode('x'))]);
  assert.equal(inputs().length, before + 2);
  // The next engine starts with nothing waiting, whatever an earlier connection's worker still says.
  net.open();
  net.message({ type: 'handled', generation: 1, bytes: 1 << 20 });
  assert.equal(net.handledBytes, 0);
});

// A call that makes fetchnet.wasm trap, as a bug in it would.
const trap = (w) => w.response_fail(1, 0x7fffffff);

test('a trap: told once, the fetch() calls and WebSockets given up, nothing called after it', async () => {
  const traps = [];
  let signal = null;
  const e = new Engine((url, init) => new Promise((_, reject) => {
    signal = init.signal;
    signal.addEventListener('abort', () => reject(signal.reason));
  }), { WebSocket: FakeWebSocket, onTrap: (error) => traps.push(error) });
  e.backend.ca(null);
  e.backend.open();
  e.send(connect(1, true, '198.18.0.1', 80), data(1, 'GET / HTTP/1.1\r\nHost: a.test\r\n\r\n'));
  e.send(connect(2, true, '198.18.0.1', 80), data(2, upgrade('/')));
  await until(() => e.streams.has(2), '101');
  const ws = FakeWebSocket.all.at(-1);
  assert.throws(() => trap(e.backend.w), WebAssembly.RuntimeError);
  assert.equal(signal.aborted, true);
  assert.equal(ws.onmessage, null);
  assert.ok(ws.closed);
  const packets = e.packets.length;
  for (const again of [() => e.send(connect(3, true, '198.18.0.1', 80)), () => e.backend.stats(), () => e.backend.credit([[1, 1]]), () => e.backend.open()]) {
    assert.throws(again, (error) => error === traps[0]);
  }
  await tick(10);
  assert.equal(traps.length, 1);
  assert.equal(e.packets.length, packets);
});

test('FetchNet: a trap in the worker is reported and starts the network over with the same CA, a second one at once ends it', async () => {
  // The real worker in this process: what it has in the browser, and a request that makes its
  // fetchnet.wasm trap.
  const kept = {};
  for (const name of ['fetch', 'postMessage', 'onmessage', 'Worker', 'location', 'setInterval']) kept[name] = globalThis[name];
  const instance = WebAssembly.Instance;
  const intervals = [];
  let instances = 0;
  const worker = { onmessage: null, postMessage: (message) => queueMicrotask(() => globalThis.onmessage({ data: message })), terminate() {} };
  Object.assign(globalThis, {
    fetch: async (url) => (String(url).startsWith('file:') ? new Response(readFileSync(new URL(url))) : new Response('hello')),
    postMessage: (message) => queueMicrotask(() => worker.onmessage({ data: message })),
    onmessage: null,
    Worker: function Worker() { return worker; },
    location: { protocol: 'http:' },
    setInterval: (fn, ms) => intervals.push(kept.setInterval(fn, ms)),
  });
  WebAssembly.Instance = function Instance(...args) {
    instances++;
    const exports = { ...new instance(...args).exports };
    const { input } = exports;
    let last = 0;
    const { scratch } = exports;
    exports.scratch = (n) => (last = scratch(n));
    exports.input = (n) => (dec.decode(new Uint8Array(exports.memory.buffer, last, n)).includes('/trap') ? trap(exports) : input(n));
    return { exports };
  };
  const logged = [];
  const onLog = ({ detail }) => logged.push(detail);
  const events = new EventTarget();
  kept.dispatchEvent = globalThis.dispatchEvent;
  globalThis.dispatchEvent = (event) => events.dispatchEvent(event);
  events.addEventListener('vm-log', onLog);
  const { error } = console;
  console.error = () => {};
  try {
    await import(pathToFileURL(resolve(out, 'web/fetch-worker.js')));
    const delivered = [];
    const states = [];
    const net = await FetchNet.start({ ports: [80], proxy: null }, { deliver: (m) => delivered.push(m), onStatus: (s) => states.push(s) });
    assert.match(net.pem, /BEGIN CERTIFICATE/);
    // (From the end of the connection on: the guest's last packets may still get answers.)
    const types = () => delivered.map((m) => m.type).join().replace(/^(net-message,)*/, '');
    const text = () => dec.decode(Buffer.concat(delivered.filter((m) => m.type === 'net-message').map((m) => new Uint8Array(m.bytes))));
    const get = (id, path, host = 'a.test') => net.send([connect(id, true, '198.18.0.1', 80), data(id, `GET ${path} HTTP/1.1\r\nHost: ${host}\r\n\r\n`)]);
    net.open();
    get(1, '/hello');
    await until(() => text().includes('hello'), 'an answer');
    assert.equal(instances, 1);

    delivered.length = 0;
    get(3, '/trap');
    get(5, '/lost'); // on its way when it traps
    await until(() => types() === 'net-close,net-open,net-message,net-message', 'the new connection and its handshake');
    assert.equal(instances, 2);
    assert.equal(logged.length, 1);
    assert.equal(logged[0].level, 'error');
    assert.match(logged[0].text, /^a bug in wasm-vm's fetch network \(fetchnet.wasm: .+\) broke the guest's connections: starting over$/);
    assert.equal(states.at(-1).state, 'open');
    // It works, and the guest still trusts its certificates: the CA is the same.
    get(1, '/hello');
    await until(() => text().includes('hello'), 'an answer after it');
    get(3, '/ca.pem', 'ca.wasm-vm.internal');
    await until(() => text().includes(net.pem.trim()), 'the CA');

    delivered.length = 0;
    get(5, '/trap');
    await until(() => types() === 'net-close', 'the end');
    get(7, '/hello');
    await tick(20);
    assert.equal(types(), 'net-close');
    assert.equal(instances, 2);
    assert.equal(states.at(-1).state, 'closed');
    assert.equal(states.at(-1).summary.level, 'error');
    assert.match(logged.at(-1).text, /again: the guest has no network until the machine restarts$/);
    // The machine restarts.
    net.detach();
    delivered.length = 0;
    net.open();
    get(1, '/hello');
    await until(() => text().includes('hello'), 'an answer after the restart');
    assert.equal(instances, 3);
    assert.equal(states.at(-1).summary, undefined);
    // A trap later on starts it over again.
    net.trappedAt -= 61_000;
    delivered.length = 0;
    get(3, '/trap');
    await until(() => types().startsWith('net-close,net-open,net-message'), 'the new connection');
    assert.equal(instances, 4);
  } finally {
    for (const i of intervals) clearInterval(i);
    WebAssembly.Instance = instance;
    console.error = error;
    Object.assign(globalThis, kept);
  }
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
