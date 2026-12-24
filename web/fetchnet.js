// The fetch network (#net=fetch): the guest's network without a Wisp server. The engine's stack
// (net.js NetHost on vCPU 0's worker) talks Wisp as it does with a server, and the other end is
// fetchnet.wasm (src/fetchnet/) in a worker of its own (fetch-worker.js): DNS gets made-up
// addresses, TCP to the HTTP ports ends there (TLS too, with certificates from a CA of this browser
// profile), and every HTTP request becomes a fetch() of the page. Other TCP ports are refused (an
// RST), other UDP ports too (ICMP port unreachable).
//
// The browser's rules hold: only what a page may fetch works. Cross-origin servers must allow it
// (CORS: Access-Control-Allow-Origin; or the page fetches their URLs through a CORS proxy,
// #proxy=, e.g. `wasm-vm cors-proxy` for package mirrors), the browser sets some headers itself
// (Cookie, User-Agent, Accept-Encoding, Origin...), and its cookies aren't sent (credentials:
// 'omit'). A fetch() that
// fails gets the guest a 502 that says why. Responses: the headers a cross-origin page may read,
// the body decoded (gzip, br), chunked. Redirects: a GET or HEAD that the server redirects is
// answered with a 302 to where the redirects ended (fetch() hides a redirect's Location, so the
// browser follows them and the guest gets the end of the chain); other methods get the final
// response. A page served over https:// can't fetch http:// URLs (mixed content): they're fetched
// as https://, except for localhost.
//
// WebSockets: fetch() can't upgrade a connection, so a guest's WebSocket request (Upgrade:
// websocket) becomes the browser's new WebSocketStream(ws(s)://..., the guest's subprotocols), or
// new WebSocket() where there is none (Firefox, Safari); fetchnet answers the 101 once it opened (a
// 502 if it didn't), and the messages go both ways: the guest's frames as messages (text stays
// text), the browser's messages as frames, close frames and their codes both ways, pings answered
// in fetchnet. Flow control: a WebSocketStream is read only as fast as the guest takes its messages
// (WINDOW), so the server is slowed down; a WebSocket can't be, and its messages wait here. Both
// ways, the guest's messages the browser hasn't sent yet (more than WINDOW) pause its stream in
// fetchnet (ws_pause), so the guest's upload waits. The browser's rules again: no headers of the
// guest's (the browser sends its own Origin, Cookie...), the browser's extensions only (the guest
// gets none), and a close code other than 1000 or 3000-4999 from the guest reaches the server as
// 1000.
//
// This file: the options (#net=fetch&ports=...), FetchBackend (fetchnet.wasm and fetch(), for the
// worker and for node tests), FetchNet (the main thread's end, WispSocket's twin) and caCpio (the
// CA's certificate as a newc cpio archive that the page appends to the image's initramfs, so the
// image's /init can add it to the guest's CA bundle).

import { Datagrams } from './datagrams.js';
import { lnaTarget } from './lna.js';
import { logEvent } from './log.js';

// Bytes of a response (or a WebSocket's messages) on their way to the engine before reading waits;
// and of the guest's WebSocket messages the browser hasn't sent before the guest's upload waits.
const WINDOW = 1 << 20;
const READ_MAX = 256 << 10;
// A guest's WebSocket close waits this long for the server's last messages: once it has sent its
// close, the browser drops what still arrives (WebSocket and WebSocketStream alike).
const CLOSE_GRACE_MS = 250;
// A bug in fetchnet.wasm (a trap) starts the network over, unless the last one was as recent as this:
// whatever sets it off is still there then.
const TRAP_AGAIN_MS = 60_000;
const enc = new TextEncoder();
const dec = new TextDecoder();

// The fetch network's options from the URL fragment's parameters, or null without #net=fetch.
export function fetchOptions(params) {
  if (params.get('net') !== 'fetch') return null;
  const ports = (params.get('ports') ?? '80,443,8080,8443').split(',').filter(Boolean).map(Number);
  if (ports.length === 0 || ports.some((p) => !(Number.isInteger(p) && p > 0 && p < 65536 && p !== 53))) {
    throw new Error(`#ports= must list TCP ports (1-65535, not 53), not ${params.get('ports')}`);
  }
  if (params.has('ipv6')) throw new Error('#ipv6= is for #wisp=: the fetch network is IPv4 only');
  return { mode: 'fetch', ports, resolver: '10.0.2.3', resolverPort: 53, ipv6: false, proxy: proxyOptions(params) };
}

// #proxy=<url prefix>&proxyhosts=<host,*.domain,...>: fetch() these hosts' URLs (all without
// proxyhosts) through a CORS proxy, as <prefix><url> (<prefix><encoded url> if the prefix ends in
// "="), e.g. `wasm-vm cors-proxy`'s http://127.0.0.1:8082/. Null without #proxy=. (The fetch
// network's, and #oci='s, oci.js.)
export function proxyOptions(params) {
  const prefix = params.get('proxy');
  const list = params.get('proxyhosts');
  if (prefix === null) {
    if (list !== null) throw new Error('#proxyhosts= lists the hosts for #proxy=, which is missing');
    return null;
  }
  let url;
  try {
    url = new URL(prefix);
  } catch {
    throw new Error(`#proxy= must be a URL prefix (e.g. http://127.0.0.1:8082/), not ${prefix}`);
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') throw new Error(`#proxy= must be an http:// or https:// URL, not ${prefix}`);
  const hosts = list === null ? null : list.split(',').map((h) => h.trim().toLowerCase().replace(/\.$/, '')).filter(Boolean);
  if (hosts?.length === 0) throw new Error('#proxyhosts= lists no hosts');
  if (hosts?.some((h) => !/^(\*\.)?[a-z0-9.-]+$/.test(h))) throw new Error(`#proxyhosts= lists host names (or *.domain), not ${list}`);
  return { prefix, hosts, host: url.host };
}

// `url` through the proxy (proxyOptions'), or null if its host doesn't go through it.
export function proxied(proxy, url) {
  if (!proxy) return null;
  const { prefix, hosts } = proxy;
  const host = new URL(url).hostname.toLowerCase();
  if (hosts && !hosts.some((h) => (h.startsWith('*.') ? host.endsWith(h.slice(1)) : host === h))) return null;
  return prefix.endsWith('=') ? prefix + encodeURIComponent(url) : prefix + url;
}

function isUrl(url) {
  try {
    return !!new URL(url);
  } catch {
    return false;
  }
}

export const isLocal = (host) => host === 'localhost' || host.endsWith('.localhost') || host === '127.0.0.1' || host === '[::1]';

// fetchnet.wasm and the fetch() calls. `send(packets)` gets the Wisp packets for the engine
// (ArrayBuffers); `fetch` is the fetch() to use. `onTrap(error)`: fetchnet.wasm trapped (a bug in
// it). Its memory can't be trusted any more, so nothing calls it again, and the fetch() calls and
// WebSockets are given up: another FetchBackend has to take over (with the same CA).
export class FetchBackend {
  constructor(module, { ports, upgrade = false, proxy = null, fetch = globalThis.fetch.bind(globalThis), WebSocket = globalThis.WebSocket,
    WebSocketStream = globalThis.WebSocketStream, send, onTrap = () => {} }) {
    if (proxy && upgrade && proxy.prefix.startsWith('http:') && !isLocal(new URL(proxy.prefix).hostname)) {
      throw new Error(`#proxy=${proxy.prefix}: a page on https:// can't fetch from an http:// proxy (mixed content), except on localhost`);
    }
    Object.assign(this, { send, fetch, upgrade, proxy, WebSocket, WebSocketStream, onTrap });
    this.trap = null;
    this.w = this.guarded(new WebAssembly.Instance(module, {}).exports);
    this.active = new Map(); // request id -> AbortController (a WebSocket's: closes it)
    // request id -> a WebSocket { ws, open, queue: messages for the guest, paused } or a
    // WebSocketStream { wss, open, writer, unsent: bytes it hasn't sent, sending: the last write, paused }
    this.sockets = new Map();
    this.waiters = [];
    const seed = crypto.getRandomValues(new Uint8Array(32));
    const args = new Uint8Array(32 + 2 * ports.length);
    args.set(seed);
    ports.forEach((p, i) => new DataView(args.buffer).setUint16(32 + 2 * i, p, true));
    this.put(args);
    this.call('init', args.length);
  }

  guarded(exports) {
    const w = { memory: exports.memory };
    for (const [name, f] of Object.entries(exports)) {
      if (typeof f !== 'function') continue;
      w[name] = (...args) => {
        if (this.trap) throw this.trap;
        try {
          return f(...args);
        } catch (e) {
          this.trap = e;
          this.abort();
          this.onTrap(e);
          throw e;
        }
      };
    }
    return w;
  }

  // Gives up every fetch() and WebSocket.
  abort() {
    for (const c of [...this.active.values()]) c.abort();
    this.active.clear();
    this.sockets.clear();
    const w = this.waiters;
    this.waiters = [];
    for (const resolve of w) resolve();
  }

  put(bytes) {
    const ptr = this.w.scratch(bytes.length) >>> 0;
    if (ptr === 0 && bytes.length > 0) throw new Error('fetchnet: out of memory');
    new Uint8Array(this.w.memory.buffer, ptr, bytes.length).set(bytes);
    return ptr;
  }

  call(name, ...args) {
    const r = this.w[name](...args);
    if (r === -1) throw new Error(`fetchnet: ${name} failed`);
    return r;
  }

  result() {
    return new Uint8Array(this.w.memory.buffer, this.w.result_ptr() >>> 0, this.w.result_len() >>> 0).slice();
  }

  // The CA: `saved` (a Uint8Array from an earlier `ca().saved`) or a new one. Returns
  // { saved, pem, fresh }.
  ca(saved = null) {
    let fresh = false;
    if (!(saved && this.put(saved) && this.w.ca_load(saved.length) === 0)) {
      this.call('ca_generate');
      fresh = true;
    }
    this.call('ca_saved');
    const kept = this.result();
    this.call('ca_pem');
    return { saved: kept, pem: dec.decode(this.result()), fresh };
  }

  // The engine is "connected": the handshake goes out.
  open() {
    this.abort();
    this.call('open');
    this.drain();
  }

  // Wisp packets from the engine.
  input(packets) {
    for (const p of packets) {
      const bytes = new Uint8Array(p);
      this.put(bytes);
      this.call('input', bytes.length);
      this.drain();
    }
  }

  // The engine took these bytes ([[stream id, bytes], ...]).
  credit(list) {
    for (const [stream, bytes] of list) this.w.credit(stream, bytes);
    this.wake();
  }

  wake() {
    const w = this.waiters;
    this.waiters = [];
    for (const resolve of w) resolve();
    for (const [id, s] of this.sockets) if (s.queue?.length > 0) this.toGuest(id, s);
  }

  stats() {
    this.call('stats');
    return { ...JSON.parse(dec.decode(this.result())), fetching: this.active.size };
  }

  // Sends what fetchnet put out and handles its events.
  drain() {
    const len = this.w.out_len() >>> 0;
    const packets = [];
    if (len > 0) {
      const base = this.w.out_ptr() >>> 0;
      const view = new DataView(this.w.memory.buffer, base, len);
      for (let at = 0; at + 4 <= len;) {
        const n = view.getUint32(at, true);
        packets.push(new Uint8Array(this.w.memory.buffer, base + at + 4, n).slice().buffer);
        at += 4 + n;
      }
    }
    const events = (this.w.events_len() >>> 0) > 0
      ? dec.decode(new Uint8Array(this.w.memory.buffer, this.w.events_ptr() >>> 0, this.w.events_len() >>> 0)).split('\n').filter(Boolean)
      : [];
    // The guest's WebSocket messages: u32 request, u8 opcode, u32 length, payload.
    const messages = [];
    const wsLen = this.w.ws_len() >>> 0;
    if (wsLen > 0) {
      const base = this.w.ws_ptr() >>> 0;
      const view = new DataView(this.w.memory.buffer, base, wsLen);
      for (let at = 0; at + 9 <= wsLen;) {
        const n = view.getUint32(at + 5, true);
        messages.push([view.getUint32(at, true), view.getUint8(at + 4), new Uint8Array(this.w.memory.buffer, base + at + 9, n).slice()]);
        at += 9 + n;
      }
    }
    this.w.drained();
    if (packets.length > 0) this.send(packets);
    for (const [id, opcode, bytes] of messages) this.toServer(id, opcode, bytes);
    for (const line of events) {
      const e = JSON.parse(line);
      if (e.t === 'fetch') {
        // The body is in fetchnet's memory only until the response starts: take it now.
        const body = e.bodyLength > 0 && this.w.request_body(e.id) === 0 ? this.result() : null;
        // (What still runs when fetchnet.wasm traps ends with that error, which onTrap told.)
        this.perform(e, body).catch(this.unlessTrap);
      } else if (e.t === 'ws') {
        this.socket(e);
      } else if (e.t === 'cancel') {
        this.active.get(e.id)?.abort();
        this.active.delete(e.id);
        this.wake();
      }
    }
  }

  unlessTrap = (e) => {
    if (e !== this.trap) throw e;
  };

  // The URL fetch() gets: through the CORS proxy (#proxy=) for its hosts, with the guest's URL as
  // it is (the proxy fetches http:// URLs as such); else the URL, but http:// from a page on
  // https:// would be blocked as mixed content: https:// then.
  target(url) {
    return this.viaProxy(url) ?? this.direct(url);
  }

  // `url` without the proxy: http:// as https:// on an https:// page, but for localhost.
  direct(url) {
    if (!this.upgrade || !url.startsWith('http:')) return url;
    if (isLocal(new URL(url).hostname)) return url;
    return `https:${url.slice(5)}`;
  }

  viaProxy(url) {
    return proxied(this.proxy, url);
  }

  // Where a redirect through the proxy ended, as the guest's URL (a proxy that lets the browser
  // follow redirects: their URLs are the proxy's).
  unproxied(url) {
    const prefix = this.proxy?.prefix;
    if (!prefix || !url.startsWith(prefix)) return url;
    const rest = url.slice(prefix.length);
    try {
      return prefix.endsWith('=') ? decodeURIComponent(rest) : rest;
    } catch {
      return url;
    }
  }

  async perform({ id, method, url, headers }, body) {
    if (!isUrl(url)) return this.badUrl(id, method, url);
    const controller = new AbortController();
    this.active.set(id, controller);
    const safe = method === 'GET' || method === 'HEAD';
    const target = this.target(url);
    const init = (redirect) => {
      const h = new Headers();
      for (const [k, v] of headers) {
        try {
          h.append(k, v);
        } catch {}
      }
      return { method, headers: h, body: safe ? undefined : body ?? undefined, redirect, signal: controller.signal,
        credentials: 'omit', cache: 'no-store', referrerPolicy: 'no-referrer', mode: 'cors' };
    };
    let response;
    try {
      response = await this.fetch(target, init('follow'));
    } catch (e) {
      if (controller.signal.aborted) return;
      let why = `fetch(${target}) failed: ${e.name}: ${e.message}. The browser refused the request or couldn't complete it: ` +
        (target !== url && this.proxy && target.startsWith(this.proxy.prefix)
          ? `the CORS proxy (#proxy=${this.proxy.host}) may not be running or may not allow this page, or the connection failed` +
            `${lnaTarget(this.proxy.host.replace(/:\d+$/, '')) ? ', or Chrome\'s Local Network Access keeps this page from it (the page\'s event log says)' : ''} `
          : 'the site may not allow cross-origin requests (CORS), the name may not exist, or the connection failed ') +
        '(the browser console says which).';
      // A redirect to somewhere fetch() may not go? fetch() hides where (redirect: manual).
      if (safe) {
        const r = await this.fetch(target, init('manual')).catch(() => null);
        if (r?.type === 'opaqueredirect') {
          why = `fetch(${target}): the server redirects, but following the redirect failed (CORS?), and fetch() doesn't ` +
            'say where it goes.';
        }
      }
      return this.fail(id, why);
    }
    if (controller.signal.aborted) return;
    try {
      if (safe && response.redirected) {
        // Back to the guest as a redirect to where the chain ended.
        response.body?.cancel().catch(() => {});
        const location = this.unproxied(response.url);
        const text = enc.encode(`redirected to ${location}\n`);
        if (!this.head(id, { status: 302, statusText: 'Found', headers: [['Location', location], ['Content-Type', 'text/plain']] })) return;
        if (method === 'GET') this.body(id, text);
        return this.finish(id, () => this.call('response_end', id));
      }
      if (!this.head(id, { status: response.status, statusText: response.statusText, headers: [...response.headers] })) {
        response.body?.cancel().catch(() => {});
        return this.finish(id);
      }
      if (method !== 'HEAD' && response.body) {
        const reader = response.body.getReader();
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          for (let at = 0; at < value.length; at += READ_MAX) {
            let inflight = this.body(id, value.subarray(at, at + READ_MAX));
            while (inflight > WINDOW) {
              await new Promise((resolve) => this.waiters.push(resolve));
              inflight = this.w.inflight(id);
            }
            if (inflight < 0) {
              reader.cancel().catch(() => {});
              return this.finish(id);
            }
          }
        }
      } else {
        response.body?.cancel().catch(() => {});
      }
      this.finish(id, () => this.call('response_end', id));
    } catch (e) {
      if (controller.signal.aborted) return this.finish(id);
      const why = `fetch(${target}): the response broke off: ${e.name}: ${e.message}`;
      this.fail(id, why);
    }
  }

  // The guest asked for something that isn't a URL (a host name no URL has, say): a 400.
  badUrl(id, method, url) {
    if (!this.head(id, { status: 400, statusText: 'Bad Request', headers: [['Content-Type', 'text/plain; charset=utf-8']] })) return;
    if (method !== 'HEAD') this.body(id, enc.encode(`wasm-vm fetch network: ${url} is not a valid URL\n`));
    this.finish(id, () => this.call('response_end', id));
  }

  // A guest's WebSocket request: the browser's WebSocketStream (or WebSocket), and the 101 once it
  // opened.
  socket({ id, url, protocols }) {
    if (!isUrl(url)) return this.fail(id, `${url} is not a valid URL`);
    // Not through the CORS proxy: CORS doesn't apply to WebSockets.
    const target = this.direct(url).replace(/^http/, 'ws');
    const api = this.WebSocketStream ? 'WebSocketStream' : 'WebSocket';
    const failed = (why) => `new ${api}(${target}${protocols.length ? `, ${JSON.stringify(protocols)}` : ''}) ${why}`;
    const refused = (code) => failed(`didn't open (${code}): the browser couldn't connect, or the server refused the ` +
      'upgrade or the subprotocols (the browser console says which)');
    if (this.WebSocketStream) return this.stream(id, target, protocols, failed, refused);
    let ws;
    try {
      ws = new this.WebSocket(target, protocols);
    } catch (e) {
      return this.fail(id, failed(`failed: ${e.name}: ${e.message}`));
    }
    ws.binaryType = 'arraybuffer';
    const s = { ws, open: false, queue: [], paused: false };
    this.sockets.set(id, s);
    const drop = () => {
      this.sockets.delete(id);
      this.active.delete(id);
      ws.onopen = ws.onmessage = ws.onclose = ws.onerror = null;
    };
    // The guest went away, or broke the protocol.
    this.active.set(id, { abort: () => {
      drop();
      try {
        ws.close();
      } catch {}
    } });
    ws.onopen = () => {
      s.open = true;
      this.opened(id, ws.protocol);
    };
    ws.onmessage = ({ data }) => {
      s.queue.push(typeof data === 'string' ? { binary: 0, bytes: enc.encode(data) } : { binary: 1, bytes: new Uint8Array(data) });
      if (s.queue.length === 1) this.toGuest(id, s);
    };
    ws.onclose = ({ code, reason }) => {
      if (!s.open) {
        drop();
        return this.fail(id, refused(code));
      }
      s.queue.push({ close: code, bytes: enc.encode(reason) });
      if (s.queue.length === 1) this.toGuest(id, s);
    };
  }

  // The same with a WebSocketStream.
  stream(id, target, protocols, failed, refused) {
    let wss;
    try {
      wss = new this.WebSocketStream(target, { protocols });
    } catch (e) {
      return this.fail(id, failed(`failed: ${e.name}: ${e.message}`));
    }
    const s = { wss, open: false, writer: null, unsent: 0, sending: Promise.resolve(), paused: false };
    const live = () => this.sockets.get(id) === s;
    const close = () => {
      try {
        wss.close();
      } catch {}
    };
    this.sockets.set(id, s);
    // The guest went away, or broke the protocol.
    this.active.set(id, { abort: () => {
      this.sockets.delete(id);
      this.active.delete(id);
      close();
    } });
    wss.closed.catch(() => {});
    wss.opened.then(({ readable, writable, protocol }) => {
      if (!live()) return close();
      s.open = true;
      s.writer = writable.getWriter();
      if (this.opened(id, protocol)) this.pump(id, s, readable.getReader()).catch(this.unlessTrap);
    }, async () => {
      const code = await wss.closed.then(({ closeCode }) => closeCode, (e) => e?.closeCode ?? 1006);
      if (!live()) return;
      this.sockets.delete(id);
      this.active.delete(id);
      this.fail(id, refused(code));
    });
  }

  // The browser's WebSocket opened with `protocol`: the 101 for the guest. False if the guest is
  // gone (the WebSocket is closed then).
  opened(id, protocol) {
    const bytes = enc.encode(protocol);
    this.put(bytes);
    const r = this.w.ws_open(id, bytes.length);
    this.drain();
    if (r !== 0) this.active.get(id)?.abort();
    return r === 0;
  }

  // A WebSocketStream's messages for the guest, read only while the window allows (the server
  // waits meanwhile); the close after them.
  async pump(id, s, reader) {
    const live = () => this.sockets.get(id) === s;
    try {
      for (;;) {
        let inflight = this.w.inflight(id);
        while (inflight > WINDOW) {
          await new Promise((resolve) => this.waiters.push(resolve)); // credit wakes it
          if (!live()) return;
          inflight = this.w.inflight(id);
        }
        if (inflight < 0) return; // the guest is gone: its cancel closes the WebSocketStream
        const { value, done } = await reader.read();
        if (!live()) return;
        if (done) break;
        const text = typeof value === 'string';
        const bytes = text ? enc.encode(value) : ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value);
        this.put(bytes);
        this.w.ws_message(id, text ? 0 : 1, bytes.length);
        this.drain();
      }
    } catch {} // the connection broke: `closed` says how
    const [code, reason] = await s.wss.closed.then((c) => [c?.closeCode ?? 1005, c?.reason ?? ''], (e) => [e?.closeCode ?? 1006, e?.reason ?? '']);
    if (!live()) return;
    this.sockets.delete(id);
    this.active.delete(id);
    const bytes = enc.encode(reason);
    this.put(bytes);
    this.w.ws_closed(id, code, bytes.length);
    this.drain();
  }

  // A WebSocket's messages for the guest, as far as the window allows; the close after them.
  toGuest(id, s) {
    while (s.queue.length > 0) {
      const m = s.queue[0];
      if (m.close !== undefined) {
        this.sockets.delete(id);
        this.active.delete(id);
        this.put(m.bytes);
        this.w.ws_closed(id, m.close, m.bytes.length);
        return this.drain();
      }
      const inflight = this.w.inflight(id);
      if (inflight > WINDOW) return; // credit wakes it
      s.queue.shift();
      if (inflight >= 0) {
        this.put(m.bytes);
        this.w.ws_message(id, m.binary, m.bytes.length);
        this.drain();
      }
    }
  }

  // A message of the guest's for the server (1 text, 2 binary, 8 close).
  toServer(id, opcode, bytes) {
    const s = this.sockets.get(id);
    if (!s?.open) return;
    let close = null;
    if (opcode === 8) {
      // The browser may only send 1000 and 3000-4999.
      const code = bytes.length < 2 ? undefined : (bytes[0] << 8) | bytes[1];
      close = code === undefined ? [] : [code === 1000 || (code >= 3000 && code <= 4999) ? code : 1000, dec.decode(bytes.subarray(2))];
    }
    if (s.wss) return this.toStream(id, s, opcode, bytes, close);
    const { ws } = s;
    try {
      if (opcode === 1) ws.send(dec.decode(bytes));
      else if (opcode === 2) ws.send(bytes);
      else if (close) {
        // The close waits until the guest's messages are out and then CLOSE_GRACE_MS more (the
        // guest gets what arrives meanwhile).
        const later = () => {
          if (ws.readyState !== 1) return;
          if (ws.bufferedAmount > 0) return setTimeout(later, 10);
          setTimeout(() => {
            try {
              ws.close(...close);
            } catch {}
          }, CLOSE_GRACE_MS);
        };
        later();
      }
      // Too much to send: the guest's upload waits until the browser has sent it.
      if (ws.bufferedAmount > WINDOW && !s.paused) {
        this.pause(id, s, true);
        const check = () => {
          if (this.sockets.get(id) !== s) return;
          if (ws.bufferedAmount > WINDOW) return setTimeout(check, 10);
          this.pause(id, s, false);
        };
        setTimeout(check, 10);
      }
    } catch (e) {
      console.warn(`fetch network: WebSocket ${ws.url}: ${e.message}`);
    }
  }

  // The same for a WebSocketStream: its writes resolve once the browser has sent them.
  toStream(id, s, opcode, bytes, close) {
    if (close) {
      // Once the guest's messages are out, and CLOSE_GRACE_MS more.
      return s.sending.then(() => setTimeout(() => {
        try {
          s.wss.close(close.length ? { closeCode: close[0], reason: close[1] } : undefined);
        } catch (e) {
          console.warn(`fetch network: WebSocketStream: ${e.message}`);
        }
      }, CLOSE_GRACE_MS));
    }
    const n = bytes.length;
    s.unsent += n;
    s.sending = s.writer.write(opcode === 1 ? dec.decode(bytes) : bytes).catch(() => {}).then(() => {
      s.unsent -= n;
      if (s.paused && s.unsent <= WINDOW) this.pause(id, s, false);
    });
    if (s.unsent > WINDOW && !s.paused) this.pause(id, s, true);
  }

  // The guest's upload on a WebSocket waits (`paused`: fetchnet gives the engine no new window),
  // or goes on.
  pause(id, s, paused) {
    s.paused = paused;
    if (this.sockets.get(id) !== s) return;
    this.w.ws_pause(id, paused ? 1 : 0);
    if (!paused) this.drain();
  }

  head(id, head) {
    const json = enc.encode(JSON.stringify(head));
    this.put(json);
    const r = this.w.response_head(id, json.length);
    this.drain();
    return r === 0;
  }

  // Returns the bytes in flight on the request's connection, or -2 if it is gone.
  body(id, bytes) {
    this.put(bytes);
    const r = this.w.response_body(id, bytes.length);
    this.drain();
    return r;
  }

  // fetch() failed: a 502 for the guest (or the connection cut, if the response had started).
  fail(id, why) {
    const bytes = enc.encode(why);
    this.finish(id, () => {
      this.put(bytes);
      this.call('response_fail', id, bytes.length);
    });
  }

  finish(id, last = null) {
    this.active.delete(id);
    last?.();
    this.drain();
  }
}

// The main thread's end: fetch-worker.js runs FetchBackend. The same interface as net.js
// WispSocket: `deliver(message, transfer)` posts to vCPU 0's worker, `onStatus(state)` gets the
// counters. `FetchNet.start` resolves once the CA is there (its PEM in `pem`), before the boot.
export class FetchNet {
  static start({ ports, proxy }, { deliver, onStatus }) {
    const net = new FetchNet(deliver, onStatus);
    net.worker = new Worker(new URL('./fetch-worker.js', import.meta.url), { type: 'module' });
    return new Promise((resolve, reject) => {
      net.worker.onerror = (e) => reject(new Error(`fetch network: ${e.message}`));
      net.worker.onmessage = ({ data }) => {
        switch (data.type) {
          case 'ready':
            net.pem = data.pem;
            net.caNote = data.note;
            net.worker.onmessage = ({ data: m }) => net.message(m);
            resolve(net);
            break;
          case 'error':
            reject(new Error(`fetch network: ${data.message}`));
            break;
        }
      };
      net.worker.postMessage({ type: 'init', ports, proxy, upgrade: location.protocol === 'https:' });
    });
  }

  constructor(deliver, onStatus) {
    Object.assign(this, { deliver, onStatus });
    this.counters = {};
    this.attached = false;
    this.generation = 0;
    this.trappedAt = -Infinity;
  }

  message(m) {
    switch (m.type) {
      case 'packets':
        // (Not those for an engine that is gone: `detach`.)
        if (!this.attached) break;
        for (const bytes of m.packets) {
          this.datagrams.closed(bytes);
          this.deliver({ type: 'net-message', bytes }, [bytes]);
        }
        break;
      case 'handled':
        if (m.generation === this.generation) this.handledBytes = m.bytes;
        break;
      case 'stats':
        this.counters = m.stats;
        this.onStatus({ state: 'open', protocol: 'fetch', fetch: m.stats });
        break;
      case 'trapped':
        this.trapped(m.message);
        break;
    }
  }

  // A bug in fetchnet.wasm ended it: the guest's connections are lost, as when a server goes away. The
  // worker starts a new one at the next `open`: now, or, if this keeps happening, when the machine
  // restarts.
  trapped(why) {
    const now = performance.now();
    const again = now - this.trappedAt < TRAP_AGAIN_MS;
    this.trappedAt = now;
    const bug = `a bug in wasm-vm's fetch network (fetchnet.wasm: ${why}) broke the guest's connections`;
    if (!this.attached || !again) {
      logEvent('fetch', 'error', `${bug}${this.attached ? ': starting over' : ''}`);
      if (!this.attached) return;
      this.deliver({ type: 'net-close' });
      return this.open();
    }
    const text = `${bug} again: the guest has no network until the machine restarts`;
    logEvent('fetch', 'error', text);
    this.attached = false;
    this.deliver({ type: 'net-close' });
    this.onStatus({ state: 'closed', protocol: 'fetch', fetch: this.counters,
      summary: { kind: 'closed', key: text, level: 'error', short: 'no network', text } });
  }

  // vCPU 0 is up: the engine's "WebSocket" opens.
  open() {
    this.attached = true;
    this.generation++;
    // What the engine sent on this connection, and how much of it the worker handled.
    this.sentBytes = this.handledBytes = 0;
    this.datagrams = new Datagrams((bytes) => this.deliver({ type: 'net-message', bytes, own: true }, [bytes]));
    this.deliver({ type: 'net-open', protocol: 'wisp-v2' });
    this.worker.postMessage({ type: 'open', generation: this.generation });
    this.onStatus({ state: 'open', protocol: 'fetch', fetch: this.counters });
  }

  // The engine's packets, but for the DNS requests that would wait behind too many.
  send(packets) {
    if (!this.attached) return;
    const go = this.datagrams.out(packets, this.sentBytes - this.handledBytes);
    if (go.length === 0) return;
    for (const p of go) this.sentBytes += p.byteLength;
    this.worker.postMessage({ type: 'input', packets: go }, go);
  }

  credit(list) {
    this.worker.postMessage({ type: 'credit', list });
  }

  // The engine found a protocol error: start over.
  restart(why) {
    console.warn(`fetch network: ${why}: starting over`);
    this.deliver({ type: 'net-close' });
    this.open();
  }

  // The engine is gone (the machine restarts, or powered off): what comes for it is dropped until
  // the next one is up (`open`, which starts the backend over). The CA stays.
  detach() {
    this.attached = false;
  }

  stop() {
    this.worker?.terminate();
  }
}

// The CA's certificate as a newc cpio archive with /wasm-vm/ca.pem, for the end of an initramfs
// (owned by root, time 0, so a check-mode run replays).
export function caCpio(pem) {
  const parts = [];
  const entry = (ino, mode, nlink, name, data) => {
    const nameBytes = enc.encode(`${name}\0`);
    const fields = [ino, mode, 0, 0, nlink, 0, data.length, 0, 0, 0, 0, nameBytes.length, 0];
    const head = enc.encode(`070701${fields.map((f) => f.toString(16).padStart(8, '0')).join('')}`);
    parts.push(head, nameBytes, new Uint8Array((4 - ((head.length + nameBytes.length) % 4)) % 4));
    parts.push(data, new Uint8Array((4 - (data.length % 4)) % 4));
  };
  entry(1, 0o40755, 2, 'wasm-vm', new Uint8Array(0));
  entry(2, 0o100644, 1, 'wasm-vm/ca.pem', enc.encode(pem));
  entry(0, 0, 1, 'TRAILER!!!', new Uint8Array(0));
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

// An initramfs with `cpio` after it: the kernel unpacks one archive after the other (the next one
// starts at a multiple of 4 bytes; zeros in between are skipped).
export function appendCpio(initrd, cpio) {
  const pad = (4 - (initrd.length % 4)) % 4;
  const out = new Uint8Array(initrd.length + pad + cpio.length);
  out.set(initrd);
  out.set(cpio, initrd.length + pad);
  return out;
}
