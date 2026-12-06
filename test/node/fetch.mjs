// The fetch network (web/fetchnet.js FetchBackend on zig-out/web/fetchnet.wasm) in node, with a
// fake fetch(): the Wisp handshake, DNS, HTTP requests and responses, failures as 502s, redirects,
// a 10 MB body with flow control, and TLS against node's own client (OpenSSL): TLS 1.3 with both
// cipher suites, x25519, secp256r1 and a HelloRetryRequest, the certificate checked against the CA;
// TLS 1.2 with each of its suites, with and without the extended master secret, and the clients it
// refuses (CBC or RSA key exchange only, TLS 1.1, renegotiation).
//   node test/node/fetch.mjs <zig-out>
import assert from 'node:assert/strict';
import { createHash, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Duplex } from 'node:stream';
import tls from 'node:tls';
import { appendCpio, caCpio, FetchBackend, fetchOptions } from '../../web/fetchnet.js';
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
  constructor(fetch, { ports = [80, 443, 8080, 8443], ack = true } = {}) {
    this.packets = [];
    this.streams = new Map();
    this.listeners = new Map();
    this.backend = new FetchBackend(module, { ports, fetch, send: (ps) => this.got(ps) });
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
