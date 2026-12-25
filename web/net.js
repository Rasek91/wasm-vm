// The guest's network: its virtio-net card and the engine's user-space TCP/IP stack and NAT
// (engine/net/nat.zig) on vCPU 0's worker, and one WebSocket to a Wisp server (`wasm-vm wisp`) on
// the main thread. Each TCP connection and UDP flow of the guest is a Wisp stream over it.
//
// The page gets the server from its URL's fragment (it stays in the browser: never sent to the
// page's own server):
//   #wisp=<ws:// or wss:// URL>&dns=<ip[:port]>
// - wisp: the Wisp server's WebSocket URL (percent-encode it if it has a '&' or '#' itself).
// - The server's token (16-256 characters of A-Za-z0-9._~-) is never in a URL: the start page and
//   Settings keep it in this tab's sessionStorage (and, with the remembered settings, in this
//   browser's localStorage), for this server's URL only (wispToken). It goes to the server as the
//   WebSocket subprotocol `wisp-token.<token>` next to `wisp-v2` (what a browser can send on a
//   WebSocket), and as `Authorization: Bearer` on diagnoseWisp's GET; never in a query.
//   An old link's &token= (or a ?token= in the Wisp URL) leaves the address bar at once (secrets.js),
//   and goes there once the link is accepted (trust.js).
// - &publish=<port>:<guest port>,...: ports of the server's machine that lead into the guest
//   (forward.js), if the server was started with --publish for them.
// - dns: where the guest's DNS requests (to 10.0.2.3) go, default 1.1.1.1:53.
// Or #net=fetch: no server, HTTP(S) through the page's fetch() (fetchnet.js). Or #net=tailscale:
// the page joins a tailnet, and the guest's traffic goes to its peers and through its exit node
// (tailnet.js). Without any of them the guest has no network card.
//
// Main thread (WispSocket): the WebSocket, reconnecting with a growing delay after it closes; its
// messages go to vCPU 0's worker as they come, and what the engine sends comes back from it.
// vCPU 0's worker (NetHost): feeds the messages to the engine and polls it after every slice:
// frames between the card and the stack, timers, and the outbox to send. Wisp has no flow
// control towards the client, so a DATA packet that a connection has no room for yet (the guest
// is slower than the remote) is held here with the stream's packets after it, and offered again
// once the connection has room for it. With `wasm-vm wisp` that stays small: its downlink flow
// control extension keeps each stream within 1 MiB of what the guest took (engine/net/nat.zig).
// Datagrams have no flow control at all: datagrams.js drops them once too many wait on the page.

import { Datagrams } from './datagrams.js';
import { fetchOptions } from './fetchnet.js';
import { parseForwards, WispPorts } from './forward.js';
import { lnaState, lnaTarget, lnaText, mixedContent } from './lna.js';
import { logEvent } from './log.js';
import { tailnetOptions } from './tailnet.js';

const DATA = 0x02;
const CLOSE = 0x04;
// wasm-vm's downlink half-close: the remote's FIN, after its last DATA.
const SHUTDOWN = 0xe0;
// Streams into the guest have ids from here on, the page's own from there (inbound.js).
const INBOUND = 0x80000000;
const PAGE_INBOUND = 0xc0000000;
const MIN_RETRY_MS = 1000;
const MAX_RETRY_MS = 30_000;
// How long the check of why the WebSocket failed may take.
const DIAGNOSE_MS = 10_000;

// A Wisp URL for messages: a token in its query masked (the page never sends one: netOptions takes
// it out).
export function shownUrl(url) {
  return url.replace(/([?&]token=)[^&#]*/gi, '$1...');
}

// Where the start page, Settings and an accepted old link (trust.js keepLinkSecrets) keep the Wisp token for the console (this tab
// only): { url, token }. settings.js's remembered settings keep { url, token } too (localStorage).
export const WISP_SESSION = 'wasm-vm-wisp-token';
const WISP_STORE = 'wasm-vm-settings';

// A Wisp URL without a token in its query, and that token (null if none).
export function splitWispUrl(url) {
  const q = url.indexOf('?');
  if (q < 0) return { url, token: null };
  let token = null;
  const end = url.indexOf('#', q);
  const query = url.slice(q + 1, end < 0 ? url.length : end).split('&').filter((p) => {
    if (!/^token(=|$)/i.test(p)) return true;
    try {
      token ??= decodeURIComponent(p.slice(6));
    } catch {
      token ??= p.slice(6);
    }
    return false;
  });
  return { url: `${url.slice(0, q)}${query.length ? `?${query.join('&')}` : ''}${end < 0 ? '' : url.slice(end)}`, token };
}

// The token kept for the Wisp server at `url`: this tab's (sessionStorage), else the one this
// browser remembers with its settings, if for the same URL; '' for none.
export function wispToken(url, { session = globalThis.sessionStorage, local = globalThis.localStorage } = {}) {
  const read = (f) => {
    try {
      return f();
    } catch {
      return null;
    }
  };
  const tab = read(() => JSON.parse(session.getItem(WISP_SESSION)));
  if (tab && tab.url === url) return tab.token ?? '';
  const stored = read(() => JSON.parse(local.getItem(WISP_STORE)))?.wisp;
  if (stored && stored.url === url) return stored.token ?? '';
  return '';
}

// Keeps `token` for the Wisp server at `url` in this tab (no URL: forgets it). Returns whether it
// could.
export function keepWispToken(url, token, session = globalThis.sessionStorage) {
  try {
    if (url) session.setItem(WISP_SESSION, JSON.stringify({ url, token: token ?? '' }));
    else session.removeItem(WISP_SESSION);
    return true;
  } catch {
    return false;
  }
}

// Why a WebSocket to a Wisp server failed before it opened (a browser doesn't tell a page the
// HTTP status of a refused handshake): a plain GET of the same URL, first without the token (a
// simple request, no preflight); if that's a 401 and there is a token, again with it as
// `Authorization: Bearer <token>` (never in the URL). `wasm-vm wisp` answers them as it would the
// upgrade (401 for a missing or wrong token, 403 for an origin it doesn't allow, else 426), lets
// any page read the answer, and answers the second's CORS preflight for the origins it allows (one
// from before that can't: the token's check fails, and the page says so); another server's answer
// the page may not read, and no answer at all is a server it can't reach, or one that Chrome's
// Local Network Access keeps this page from (lna.js: a page on the web and a server on this device
// or the local network; the permission's state tells them apart, once Chrome has blocked it).
// `page`, `fetchImpl`, `permissions`: for tests.
// Returns { kind: 'token' | 'origin' | 'path' | 'refused' | 'unreachable' | 'lna' | 'accepts', text }.
export async function diagnoseWisp(url, token, { origin = globalThis.location?.origin, page = globalThis.location?.href, fetchImpl = fetch,
  permissions = globalThis.navigator?.permissions } = {}) {
  const target = new URL(splitWispUrl(url).url.replace(/^ws/, 'http'));
  const options = { cache: 'no-store', credentials: 'omit', redirect: 'manual', signal: AbortSignal.timeout?.(DIAGNOSE_MS) };
  let response;
  try {
    response = await fetchImpl(target, options);
    if (response.status === 401 && token) {
      try {
        response = await fetchImpl(target, { ...options, headers: { Authorization: `Bearer ${token}` } });
      } catch {
        return { kind: 'token', text: 'the server wants a token (401) and couldn\'t be asked about this one: a wrong token, or a wasm-vm wisp older ' +
          'than this page (it doesn\'t answer the check\'s CORS preflight: update it)' };
      }
    }
  } catch {
    try {
      await fetchImpl(target, { ...options, mode: 'no-cors' });
      return { kind: 'refused', text: 'the server answered but refused the WebSocket without saying why (a wrong or missing token, or an origin it doesn\'t allow?)' };
    } catch {
      const text = `can't reach the Wisp server at ${target.host} (not running? a wrong address or port? a firewall?` +
        `${/^wss:/.test(url) ? ' a certificate this browser doesn\'t trust?' : ''})`;
      const lna = lnaTarget(target.hostname, page);
      return (lna && lnaText('the Wisp server', target.host, lna, await lnaState(lna, permissions), text)) ?? { kind: 'unreachable', text };
    }
  }
  switch (response.status) {
    case 401:
      return token ? { kind: 'token', text: 'the server refused the token (401): the Wisp token in Settings is wrong' } :
        { kind: 'token', text: 'the server wants a token (401): give it as the Wisp token in Settings (or on the start page)' };
    case 403:
      return { kind: 'origin', text: `the server doesn't allow this page's origin (403): start it with --origin ${origin}` };
    case 404:
      return { kind: 'path', text: `the server has no Wisp endpoint at ${target.pathname} (404): check the URL's path (wasm-vm wisp --path)` };
    default:
      return { kind: 'accepts', text: `the server accepts this page and token (${response.status}), but the WebSocket failed` };
  }
}

// The page's network options from its URL fragment ({ mode: 'wisp' | 'fetch' | 'tailscale', ... }),
// or null without #wisp= or #net=.
export function netOptions(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const publish = parseForwards(params.get('publish'));
  if (publish.length > 0 && !params.has('wisp') && params.get('net') !== 'tailscale') {
    throw new Error('#publish= needs a Wisp server (#wisp=<url>) or Tailscale (#net=tailscale): the page itself can\'t listen on a port');
  }
  const fetchNet = fetchOptions(params);
  if (fetchNet) {
    if (params.has('wisp')) throw new Error('#net=fetch and #wisp= exclude each other: pick one');
    return fetchNet;
  }
  const tailnet = tailnetOptions(params);
  if (tailnet) return { ...tailnet, publish };
  if (params.has('net') && params.get('net') !== 'wisp') throw new Error(`#net= is fetch, tailscale, or wisp (with #wisp=), not ${params.get('net')}`);
  const url = params.get('wisp');
  if (!url) {
    if (params.get('net') === 'wisp') throw new Error('#net=wisp needs #wisp=<url>');
    return null;
  }
  if (!/^wss?:\/\//.test(url)) throw new Error(`#wisp= must be a ws:// or wss:// URL, not ${url}`);
  const [ip, port = '53'] = (params.get('dns') ?? '1.1.1.1:53').split(':');
  const octets = ip.split('.').map(Number);
  if (octets.length !== 4 || octets.some((o) => !(o >= 0 && o <= 255 && o % 1 === 0)) || !(Number(port) > 0 && Number(port) < 65536)) {
    throw new Error(`#dns= must be an IPv4 address and optionally a port, not ${params.get('dns')}`);
  }
  const ipv6 = params.get('ipv6') ?? '1';
  if (ipv6 !== '0' && ipv6 !== '1') throw new Error(`#ipv6= is 1 (the default) or 0, not ${ipv6}`);
  // (The token: from the old link's &token= or the URL's ?token=, which main.js has moved into
  // storage before this, else what's kept for this server; the URL without it, always.)
  const clean = splitWispUrl(url);
  const token = params.get('token') ?? clean.token ?? (wispToken(clean.url) || null);
  return { mode: 'wisp', url: clean.url, token, resolver: ip, resolverPort: Number(port), ipv6: ipv6 === '1', publish };
}

// The WebSocket on the main thread. `deliver(message)` posts to vCPU 0's worker; `onStatus(state)`
// gets { state: 'connecting' | 'open' | 'closed', protocol, error, retryMs, ... } on every change.
// `publish`: the ports that lead into the guest (forward.js), whose state is `ports` there.
export class WispSocket {
  constructor({ url, token, publish = [] }, { deliver, onStatus, diagnose = diagnoseWisp }) {
    Object.assign(this, { url, token, publish, deliver, onStatus, diagnose });
    this.ws = null;
    this.open = false;
    this.failures = 0;
    // The server took wisp-v2 once: it speaks it, and a failure is it being away, not refusing.
    this.v2 = false;
    this.stopped = false;
    this.counters = { opened: 0, messagesIn: 0, messagesOut: 0, bytesIn: 0, bytesOut: 0 };
    // What the page says about it: the last failure's reason (logged when it changes), and
    // whether it was open before the failures began.
    this.reason = null;
    this.wasOpen = false;
    this.diagnosis = null;
    logEvent('wisp', 'info', `connecting to ${shownUrl(url)}`);
    // ws:// from a page on https://: said before it's tried (lna.js).
    this.mixed = mixedContent(url);
    if (this.mixed) logEvent('wisp', this.mixed.block ? 'error' : 'warn', `${shownUrl(url)}: ${this.mixed.text}`);
    this.connect();
  }

  // Wisp v2 with the token as a subprotocol. Without a token, after two failures in a row, every
  // other attempt as a v1 client (no subprotocol), for servers that refuse subprotocols; never
  // with a token (a v1 client has nowhere to put it but the URL, where a secret doesn't go, and a
  // server that wants a token takes it as a subprotocol or a header), and never once the server
  // has taken v2 (it restarting would otherwise cost the session wasm-vm's extensions and stream
  // confirmation, which the guest's IPv6 and refused connects rely on).
  connect() {
    const v1 = !this.token && !this.v2 && this.failures >= 2 && this.failures % 2 === 0;
    const url = this.url;
    const protocols = v1 ? [] : ['wisp-v2'];
    if (this.token) protocols.push(`wisp-token.${this.token}`);
    let ws;
    try {
      ws = new WebSocket(url, protocols);
    } catch (e) {
      return this.closed({ code: 0, reason: e.message });
    }
    ws.binaryType = 'arraybuffer';
    this.ws = ws;
    const datagrams = this.datagrams = new Datagrams((bytes) => this.deliver({ type: 'net-message', bytes, own: true }, [bytes]));
    const ports = this.ports = this.publish.length === 0 ? null : new WispPorts(this.publish, {
      deliver: (message) => this.deliver(message),
      send: (packet) => ws.readyState === WebSocket.OPEN && ws.send(packet),
      onChange: () => this.open && this.status({ state: 'open', protocol: ws.protocol, ports: ports.state() }),
    });
    this.status({ state: 'connecting', error: this.reason });
    ws.onopen = () => {
      const failures = this.failures;
      this.failures = 0;
      if (ws.protocol === 'wisp-v2') this.v2 = true;
      this.open = true;
      this.counters.opened++;
      this.reason = this.diagnosis = null;
      logEvent('wisp', 'info', `${this.wasOpen ? 'reconnected' : 'connected'} to ${shownUrl(this.url)} (${ws.protocol || 'no subprotocol: wisp v1'})` +
        `${failures ? ` after ${failures} failed attempt${failures === 1 ? '' : 's'}` : ''}`);
      this.wasOpen = true;
      this.status({ state: 'open', protocol: ws.protocol });
      this.deliver({ type: 'net-open', protocol: ws.protocol });
    };
    ws.onmessage = ({ data }) => {
      if (!(data instanceof ArrayBuffer)) return;
      this.counters.messagesIn++;
      this.counters.bytesIn += data.byteLength;
      if (ports?.in(data)) return;
      if (datagrams.in(data)) this.deliver({ type: 'net-message', bytes: data }, [data]);
    };
    ws.onclose = (e) => {
      ports?.stop();
      if (this.ws !== ws) return;
      this.ws = null;
      const wasOpen = this.open;
      if (this.open) {
        this.open = false;
        this.deliver({ type: 'net-close' });
      }
      this.closed(e, wasOpen);
    };
  }

  // `wasOpen`: the connection was up (it closed mid-run), else the attempt failed: why, the page
  // finds out (diagnoseWisp) while it waits to try again.
  closed({ code, reason }, wasOpen = false) {
    this.failures++;
    if (this.stopped) return;
    const retryMs = Math.min(MIN_RETRY_MS * 2 ** Math.min(this.failures - 1, 5), MAX_RETRY_MS);
    const how = `${code}${reason ? `: ${reason}` : ''}`;
    if (wasOpen) {
      this.reason = `the connection closed (${how})`;
      logEvent('wisp', 'warn', `the connection to ${shownUrl(this.url)} closed (${how}): reconnecting in ${retryMs / 1000} s`);
      this.status({ state: 'closed', error: this.reason, retryMs });
    } else {
      this.status({ state: 'closed', error: this.diagnosis?.text ?? `closed (${how})`, retryMs });
      // (A WebSocket that the page may not open at all, e.g. ws:// from a page on https://, says so itself.)
      const failure = this.failures;
      const done = code === 0 ? Promise.resolve(this.mixed?.block ? { kind: 'mixed', text: this.mixed.text } :
        { kind: 'blocked', text: `the browser won't open it: ${reason}` }) : this.diagnose(this.url, this.token);
      done.then((d) => {
        if (this.stopped || this.failures !== failure || this.open) return;
        this.diagnosis = d;
        const text = `${d.text}; trying again in ${retryMs / 1000} s (attempt ${failure})`;
        // Each new reason, then now and then (attempts 2, 4, 8...) while it stays.
        if (d.text !== this.reason || (failure & (failure - 1)) === 0) {
          logEvent('wisp', d.kind === 'accepts' ? 'warn' : 'error', `${shownUrl(this.url)}: ${text}`);
        }
        this.reason = d.text;
        this.status({ state: 'closed', error: d.text, kind: d.kind, retryMs });
      });
    }
    this.timer = setTimeout(() => this.connect(), retryMs);
  }

  status(s) {
    this.onStatus({ ...s, url: this.url, failures: this.failures, ...this.counters });
  }

  // Sends the engine's packets (ArrayBuffers), but for the datagrams that would wait behind too many.
  send(packets) {
    if (this.ws?.readyState !== WebSocket.OPEN) return;
    this.ports?.out(packets);
    for (const p of this.datagrams.out(packets, this.ws.bufferedAmount)) {
      this.ws.send(p);
      this.counters.messagesOut++;
      this.counters.bytesOut += p.byteLength;
    }
  }

  // The engine handled this many of the connection's packets (NetHost).
  taken(packets) {
    this.datagrams.taken(packets);
  }

  // The engine found the server breaking the protocol: start over with a new connection.
  restart(why) {
    logEvent('wisp', 'warn', `${why}: reconnecting`);
    this.ws?.close(4000, why);
  }

  stop() {
    this.stopped = true;
    clearTimeout(this.timer);
    // (Quietly: the engine it served is gone, a new one may have its own socket by the time the
    // close comes.)
    const ws = this.ws;
    this.ws = null;
    ws?.close();
  }
}

// The stream a packet is for (0 if it has none).
const streamOf = (bytes) => (bytes.length >= 5 ? new DataView(bytes.buffer, bytes.byteOffset, 5).getUint32(1, true) : 0);

// How many messages, or bytes, between two 'net-taken' (NetHost): well below what the page's end
// lets datagrams be ahead (datagrams.js; src/tailnet, MaxDatagramsAhead), or it would wait for one
// for good.
const TAKEN_PACKETS = 32;
const TAKEN_BYTES = 64 << 10;

// vCPU 0's worker: the engine's end. `post(message, transfer)` posts to the main thread. With
// `credit` (the fetch network), the DATA bytes the engine took are reported back after each poll
// ('net-credit'): the page's end has flow control towards the engine, a Wisp server has none. With
// `taken` (a Wisp server, the Tailscale network), it says every so often how many messages it
// handled since the connection opened ('net-taken'): the page's end drops datagrams once too many
// are on their way, which nothing else bounds. `mac`: the card's MAC address (vm.js's default without).
export class NetHost {
  constructor(vm, { resolver, resolverPort, ipv6 = true, credit = false, taken = false, mac = null }, post) {
    Object.assign(this, { vm, post, mac });
    this.held = new Map(); // stream id -> [message, ...]
    this.retries = 0;
    this.credit = credit ? new Map() : null; // stream id -> bytes taken since the last report
    this.taken = taken ? { packets: 0, said: 0, bytes: 0 } : null;
    vm.attachNet(resolver, resolverPort, ipv6, mac ?? undefined);
  }

  took(id, bytes) {
    // (Those into the guest have their own flow control: the engine's CREDIT.)
    if (this.credit && bytes[0] === DATA && id < INBOUND) this.credit.set(id, (this.credit.get(id) ?? 0) + bytes.length - 5);
  }

  // A message from the main thread ('net-open', 'net-message', 'net-close', 'net-connect').
  handle(data) {
    switch (data.type) {
      case 'net-open':
        this.held.clear();
        if (this.taken) this.taken = { packets: 0, said: 0, bytes: 0 };
        this.vm.netOpen();
        break;
      case 'net-close':
        this.held.clear();
        this.vm.netClose();
        break;
      case 'net-message':
        // (`own`: from the page itself (a CLOSE for a stream that the other end never saw, its
        // connections into the guest, in which the other end has no say), so not counted for that.)
        if (data.own || streamOf(new Uint8Array(data.bytes)) < PAGE_INBOUND) this.input(new Uint8Array(data.bytes));
        if (this.taken && !data.own) this.count(data.bytes.byteLength);
        break;
      case 'net-connect': {
        // A connection into the guest (inbound.js). With a full outbox, once that is sent.
        const connect = () => this.vm.netConnect(data.id, data.port, data.window);
        let r = connect();
        if (r === 'held') {
          this.poll();
          r = connect();
        }
        if (r !== 'accepted') this.post({ type: 'net-failed' });
        break;
      }
    }
    this.poll();
  }

  count(bytes) {
    const t = this.taken;
    t.packets++;
    t.bytes += bytes;
    if (t.packets - t.said < TAKEN_PACKETS && t.bytes < TAKEN_BYTES) return;
    t.said = t.packets;
    t.bytes = 0;
    this.post({ type: 'net-taken', packets: t.packets });
  }

  input(bytes) {
    const id = streamOf(bytes);
    const queued = this.held.get(id);
    // Behind a held packet of its stream: DATA, SHUTDOWN and CLOSE wait their turn (CONTINUE
    // needn't).
    if (queued && (bytes[0] === DATA || bytes[0] === SHUTDOWN || bytes[0] === CLOSE)) {
      queued.push(bytes);
      return;
    }
    const r = this.vm.netInput(bytes);
    if (r === 'held') this.held.set(id, [bytes]);
    else if (r === 'failed') this.post({ type: 'net-failed' });
    else this.took(id, bytes);
  }

  // After every slice: the engine's work, the held packets that fit now, and the outbox.
  poll() {
    let pending = this.vm.netPoll(performance.now());
    if (this.held.size > 0) {
      for (const [id, queue] of this.held) {
        // Offered again only once its connection has room for it.
        while (queue.length > 0 && (queue[0][0] !== DATA || this.vm.netRoom(id) >= queue[0].length - 5)) {
          this.retries++;
          if (this.vm.netInput(queue[0]) === 'held') break;
          this.took(id, queue.shift());
        }
        if (queue.length === 0) this.held.delete(id);
      }
      pending = this.vm.netPoll(performance.now());
    }
    if (pending > 0) {
      const packets = this.vm.netOutput(pending);
      this.post({ type: 'net-send', packets }, packets);
    }
    if (this.credit?.size > 0) {
      this.post({ type: 'net-credit', list: [...this.credit] });
      this.credit.clear();
    }
  }

  stats() {
    let held = 0;
    for (const q of this.held.values()) held += q.length;
    return { ...this.vm.netStats(), heldNow: held, retries: this.retries };
  }
}
