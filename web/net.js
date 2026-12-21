// The guest's network: its virtio-net card and the engine's user-space TCP/IP stack and NAT
// (engine/net/nat.zig) on vCPU 0's worker, and one WebSocket to a Wisp server (`wasm-vm wisp`) on
// the main thread. Each TCP connection and UDP flow of the guest is a Wisp stream over it.
//
// The page gets the server from its URL's fragment (it stays in the browser: never sent to the
// page's own server):
//   #wisp=<ws:// or wss:// URL>&token=<token>&dns=<ip[:port]>
// - wisp: the Wisp server's WebSocket URL (percent-encode it if it has a '&' or '#' itself).
// - token: the server's token (16-256 characters of A-Za-z0-9._~-). It goes as the WebSocket
//   subprotocol `wisp-token.<token>` next to `wisp-v2`, which is what a browser can send; a URL
//   with ?token= works too.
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

import { fetchOptions } from './fetchnet.js';
import { logEvent } from './log.js';
import { tailnetOptions } from './tailnet.js';

const DATA = 0x02;
const CLOSE = 0x04;
// wasm-vm's downlink half-close: the remote's FIN, after its last DATA.
const SHUTDOWN = 0xe0;
const MIN_RETRY_MS = 1000;
const MAX_RETRY_MS = 30_000;
// How long the check of why the WebSocket failed may take.
const DIAGNOSE_MS = 10_000;

// A Wisp URL for messages: a token in its query masked.
export function shownUrl(url) {
  return url.replace(/([?&]token=)[^&#]*/g, '$1...');
}

// Why a WebSocket to a Wisp server failed before it opened (a browser doesn't tell a page the
// HTTP status of a refused handshake): a plain GET of the same URL, with the token as `?token=`.
// `wasm-vm wisp` answers it as it would the upgrade (401 for a missing or wrong token, 403 for an
// origin it doesn't allow, else 426) and lets any page read the answer; another server's answer the
// page may not read, and no answer at all is a server it can't reach. `fetchImpl`: for tests.
// Returns { kind: 'token' | 'origin' | 'path' | 'refused' | 'unreachable' | 'accepts', text }.
export async function diagnoseWisp(url, token, { origin = globalThis.location?.origin, fetchImpl = fetch } = {}) {
  const target = new URL(url.replace(/^ws/, 'http'));
  if (token) target.searchParams.set('token', token);
  const options = { cache: 'no-store', credentials: 'omit', redirect: 'manual', signal: AbortSignal.timeout?.(DIAGNOSE_MS) };
  let response;
  try {
    response = await fetchImpl(target, options);
  } catch {
    try {
      await fetchImpl(target, { ...options, mode: 'no-cors' });
      return { kind: 'refused', text: 'the server answered but refused the WebSocket without saying why (a wrong or missing token, or an origin it doesn\'t allow?)' };
    } catch {
      return { kind: 'unreachable', text: `can't reach the Wisp server at ${target.host} (not running? a wrong address or port? a firewall?` +
        `${/^wss:/.test(url) ? ' a certificate this browser doesn\'t trust?' : ''})` };
    }
  }
  switch (response.status) {
    case 401:
      return token ? { kind: 'token', text: 'the server refused the token (401): &token= is wrong' } :
        { kind: 'token', text: 'the server wants a token (401): add &token=<the token> to the URL\'s #wisp= (or in Settings)' };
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
  const fetchNet = fetchOptions(params);
  if (fetchNet) {
    if (params.has('wisp')) throw new Error('#net=fetch and #wisp= exclude each other: pick one');
    return fetchNet;
  }
  const tailnet = tailnetOptions(params);
  if (tailnet) return tailnet;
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
  return { mode: 'wisp', url, token: params.get('token'), resolver: ip, resolverPort: Number(port), ipv6: ipv6 === '1' };
}

// The WebSocket on the main thread. `deliver(message)` posts to vCPU 0's worker; `onStatus(state)`
// gets { state: 'connecting' | 'open' | 'closed', protocol, error, retryMs, ... } on every change.
export class WispSocket {
  constructor({ url, token }, { deliver, onStatus, diagnose = diagnoseWisp }) {
    Object.assign(this, { url, token, deliver, onStatus, diagnose });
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
    this.connect();
  }

  // Wisp v2 with the token as a subprotocol; after two failures in a row, every other attempt
  // as a v1 client (no subprotocol, the token in the URL), for servers that refuse subprotocols;
  // never once the server has taken v2 (it restarting would otherwise cost the session wasm-vm's
  // extensions and stream confirmation, which the guest's IPv6 and refused connects rely on).
  connect() {
    const v1 = !this.v2 && this.failures >= 2 && this.failures % 2 === 0;
    let url = this.url;
    const protocols = v1 ? [] : ['wisp-v2'];
    if (this.token) {
      if (v1) url += `${url.includes('?') ? '&' : '?'}token=${encodeURIComponent(this.token)}`;
      else protocols.push(`wisp-token.${this.token}`);
    }
    let ws;
    try {
      ws = new WebSocket(url, protocols);
    } catch (e) {
      return this.closed({ code: 0, reason: e.message });
    }
    ws.binaryType = 'arraybuffer';
    this.ws = ws;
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
      this.deliver({ type: 'net-message', bytes: data }, [data]);
    };
    ws.onclose = (e) => {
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
      const done = code === 0 ? Promise.resolve({ kind: 'blocked', text: `the browser won't open it: ${reason}` }) : this.diagnose(this.url, this.token);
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

  // Sends the engine's packets (ArrayBuffers).
  send(packets) {
    if (this.ws?.readyState !== WebSocket.OPEN) return;
    for (const p of packets) {
      this.ws.send(p);
      this.counters.messagesOut++;
      this.counters.bytesOut += p.byteLength;
    }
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

// vCPU 0's worker: the engine's end. `post(message, transfer)` posts to the main thread. With
// `credit` (the fetch network), the DATA bytes the engine took are reported back after each poll
// ('net-credit'): the page's end has flow control towards the engine, a Wisp server has none.
export class NetHost {
  constructor(vm, { resolver, resolverPort, ipv6 = true, credit = false }, post) {
    Object.assign(this, { vm, post });
    this.held = new Map(); // stream id -> [message, ...]
    this.retries = 0;
    this.credit = credit ? new Map() : null; // stream id -> bytes taken since the last report
    vm.attachNet(resolver, resolverPort, ipv6);
  }

  took(id, bytes) {
    if (this.credit && bytes[0] === DATA) this.credit.set(id, (this.credit.get(id) ?? 0) + bytes.length - 5);
  }

  // A message from the main thread ('net-open', 'net-message', 'net-close').
  handle(data) {
    switch (data.type) {
      case 'net-open':
        this.held.clear();
        this.vm.netOpen();
        break;
      case 'net-close':
        this.held.clear();
        this.vm.netClose();
        break;
      case 'net-message':
        this.input(new Uint8Array(data.bytes));
        break;
    }
    this.poll();
  }

  input(bytes) {
    const id = bytes.length >= 5 ? new DataView(bytes.buffer, bytes.byteOffset, 5).getUint32(1, true) : 0;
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
