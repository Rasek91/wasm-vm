// The Tailscale network (#net=tailscale): the page itself joins the owner's tailnet as an
// ephemeral node, with Tailscale's userspace client compiled to wasm (tailnet.wasm, from
// src/tailnet/, built by build/tailnet.sh; Go, BSD-3 like Tailscale itself). The engine's stack
// (net.js NetHost on vCPU 0's worker) talks Wisp as it does with a server, and the other end is
// tailnet.wasm in a worker of its own (tailnet-worker.js): each TCP connection, UDP flow and ping
// of the guest becomes a connection of Tailscale's netstack, to the tailnet's peers directly
// (their Tailscale IPs, and the subnets they route) and to the internet through an exit node, if
// one is picked. The node reaches Tailscale's control server and DERP relays over HTTPS and
// WebSockets, so no server of the page's own is needed.
//
//   #net=tailscale&exitnode=<name|ip|auto>&hostname=<name>&controlurl=<url>&publish=<port>:<guest port>,...
// - The auth key (a Tailscale auth key, made in the tailnet's admin console, best reusable and
//   ephemeral) is never in a URL: the start page and Settings keep it in this tab's
//   sessionStorage (an old link's &authkey= too, once the link is accepted: secrets.js, trust.js; read
//   from the fragment only if the tab couldn't keep it), with the coordination server it is for: a
//   link with another &controlurl= doesn't get it. It goes only to that server, inside its
//   encrypted control protocol (no URL, no log). Without it, the page shows a link to Tailscale's
//   login page instead, and the node joins as whoever logs in there.
// - exitnode: the exit node for the internet: a node's name or Tailscale IP, or `auto` (the first
//   online one). Opt-in: without it the guest reaches the tailnet only. The page has a picker too.
//   The node must offer itself (`tailscale set --advertise-exit-node`) and the admin must have
//   approved it.
// - hostname: the node's name in the tailnet (default wasm-vm; Tailscale adds -1, -2... if taken).
// - controlurl: another coordination server (e.g. Headscale), https://.
// - publish: ports of the node that lead into the guest (forward.js): the tailnet's machines that its
//   access rules let reach the node connect to them. Off without it, and every other port refuses.
//   TCP only, and nothing comes in from the internet through an exit node.
// - dns: where the guest's DNS requests (to 10.0.2.3) go, default 100.100.100.100: Tailscale's
//   own resolver in the page, with MagicDNS names, and the rest through the exit node's resolver
//   (or the tailnet's DNS settings).
// - ipv6=0: no IPv6 for the guest. With it, the guest gets IPv6 if the exit node has it.
// - tsverbose=1: Tailscale's own logs to the console.
// The node is ephemeral: the tailnet forgets it soon after the page goes away (the page logs it
// out when it can).
//
// This file: the options, TailnetBackend (tailnet.wasm, for the worker and for node tests) and
// TailNet (the main thread's end, WispSocket's twin).

import { Datagrams } from './datagrams.js';
import { WispPorts } from './forward.js';
import { logEvent } from './log.js';

const IPV4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
// How long packets for the engine collect before they go out together.
const FLUSH_MS = 0;

// Where the start page, Settings and an accepted old link (trust.js keepLinkSecrets) keep the auth key for the console (this tab only):
// { key, controlURL }, controlURL as in &controlurl= ('' is Tailscale's own). (A page from before
// that kept the key alone: it is for Tailscale's.)
export const AUTHKEY_SESSION = 'wasm-vm-tailscale-authkey';

// The auth key kept for the coordination server at `controlURL`; '' for none.
export function tailscaleKey(controlURL, session = globalThis.sessionStorage) {
  let text;
  try {
    text = session.getItem(AUTHKEY_SESSION);
  } catch {
    return '';
  }
  if (!text) return '';
  let kept = null;
  try {
    kept = JSON.parse(text);
  } catch {}
  if (kept === null || typeof kept !== 'object') kept = { key: text, controlURL: '' };
  return kept.controlURL === controlURL ? kept.key ?? '' : '';
}

// Keeps `key` for the coordination server at `controlURL` in this tab (no key: forgets the one
// it has).
export function keepTailscaleKey(controlURL, key, session = globalThis.sessionStorage) {
  if (key) session.setItem(AUTHKEY_SESSION, JSON.stringify({ key, controlURL }));
  else session.removeItem(AUTHKEY_SESSION);
}

// The coordination server in a URL (a Location or URL): its &controlurl=, '' for Tailscale's.
export const controlUrlOf = (url) => new URLSearchParams(url.hash.slice(1)).get('controlurl') ?? '';

// The Tailscale network's options from the URL fragment's parameters, or null without
// #net=tailscale.
export function tailnetOptions(params) {
  if (params.get('net') !== 'tailscale') return null;
  if (params.has('wisp')) throw new Error('#net=tailscale and #wisp= exclude each other: pick one');
  const controlURL = params.get('controlurl') ?? '';
  // (Or the key kept in this tab for this server: not in the URL nor stored.)
  const authKey = params.get('authkey') ?? tailscaleKey(controlURL);
  if (/[\s#&]/.test(authKey)) throw new Error('#authkey= must be a Tailscale auth key (tskey-...)');
  const hostname = params.get('hostname') ?? 'wasm-vm';
  if (!/^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/.test(hostname)) {
    throw new Error(`#hostname= must be a host name (letters, digits and '-', up to 63), not ${hostname}`);
  }
  if (controlURL && !/^https:\/\/[^/\s]+/.test(controlURL)) throw new Error(`#controlurl= must be an https:// URL, not ${controlURL}`);
  const exitNode = params.get('exitnode') ?? '';
  if (/\s/.test(exitNode)) throw new Error(`#exitnode= must be a node's name or Tailscale IP, or auto, not ${exitNode}`);
  const [ip, port = '53'] = (params.get('dns') ?? '100.100.100.100:53').split(':');
  const m = IPV4.exec(ip);
  if (!m || m.slice(1).some((o) => Number(o) > 255) || !(Number(port) > 0 && Number(port) < 65536 && Number.isInteger(Number(port)))) {
    throw new Error(`#dns= must be an IPv4 address and optionally a port, not ${params.get('dns')}`);
  }
  const ipv6 = params.get('ipv6') ?? '1';
  if (ipv6 !== '0' && ipv6 !== '1') throw new Error(`#ipv6= is 1 (the default) or 0, not ${ipv6}`);
  return { mode: 'tailscale', authKey, hostname, controlURL, exitNode, verbose: params.get('tsverbose') === '1',
    resolver: ip, resolverPort: Number(port), ipv6: ipv6 === '1' };
}

// Tailscale's warnings about its relay servers (DERP).
const DERP_WARNINGS = ['no-derp-home', 'no-derp-connection', 'derp-timed-out', 'derp-region-error'];

// What the page says about the Tailscale network, from TailNet's state (`s`: { state, error,
// tailscale: the node's status, ports: WispPorts' state }): { level: 'info' | 'warn' | 'error', kind, text, short (for the
// bar), key (what the event log logs again only when it changes) }. Kinds: failed (tailnet.wasm),
// key (the auth key refused), control (the coordination server unreachable), login (waits for
// one on Tailscale's page), approve (the admin must approve the device), exitnode (not found, not
// approved, offline), derp (the relays unreachable), problem (another error), running (the guest's
// network is up), starting.
export function tailnetSummary({ authKey = '', controlURL = '' } = {}, s = {}) {
  const t = s.tailscale ?? {};
  const say = (level, kind, short, text, key = `${kind} ${text}`) => ({ level, kind, short, text, key });
  if (s.error) {
    const memory = /memory|RangeError/i.test(s.error) ? ': the browser hasn\'t the memory for it next to the machine (try less RAM in Settings)' : '';
    return say('error', 'failed', 'Tailscale failed', `Tailscale's client (tailnet.wasm) failed: ${s.error}${memory}. ` +
      'The guest has no network until "Restart Tailscale" (in the bar) starts it again');
  }
  const warnings = t.warnings ?? [];
  const lastLogin = /last login error was: ([^]*)$/.exec(warnings.find((w) => w.code === 'login-state')?.text ?? '')?.[1]?.trim();
  const error = t.error ?? '';
  if (/invalid key|unable to validate|key (has )?expired|not valid|revoked/i.test(error) || (authKey && /invalid key|expired/i.test(lastLogin ?? ''))) {
    return say('error', 'key', 'Tailscale: key refused', `the auth key was refused (${error || lastLogin}): expired, revoked, a one-off key used already, ` +
      'or mistyped? Make a new one in the admin console (Settings > Keys), or leave it out to log in on Tailscale\'s page instead');
  }
  if (lastLogin && t.state !== 'Running') {
    const host = controlURL ? new URL(controlURL).host : 'controlplane.tailscale.com';
    return say('error', 'control', 'Tailscale: no control server', `can't reach Tailscale's coordination server (${host}): ${lastLogin}`);
  }
  if (t.state === 'NeedsLogin' && t.loginURL) {
    return say('info', 'login', 'Tailscale: log in', '"Log in to Tailscale" opens Tailscale\'s login page in a new tab: once you have logged in there, ' +
      'the guest\'s network comes up here by itself', 'login');
  }
  if (t.state === 'NeedsMachineAuth') {
    return say('warn', 'approve', 'Tailscale: approve', 'the tailnet\'s admin must approve this device first (admin console, Machines)');
  }
  if (/^exit node/.test(error) || /: exit node /.test(error)) {
    if (/waiting for it/.test(error)) return say('info', 'starting', 'net: tailscale…', error, 'exitnode-wait');
    const at = error.lastIndexOf('exit node "');
    const what = at >= 0 ? error.slice(at) : error;
    const hint = /not approved/.test(error) ? ': approve its exit routes in the admin console (the machine\'s "Edit route settings"), or pick another' :
      /no online/.test(error) ? ': no exit node of the tailnet is online and approved' :
        ': no machine of the tailnet by that name offers itself as an exit node (tailscale set --advertise-exit-node); the picker lists those that do';
    return say('error', 'exitnode', 'Tailscale: exit node?', `${what}${hint}; until then the guest reaches the tailnet only`);
  }
  const derp = warnings.find((w) => DERP_WARNINGS.includes(w.code));
  if (derp) {
    const bad = derp.code === 'no-derp-home' || derp.code === 'no-derp-connection';
    return say(bad ? 'error' : 'warn', 'derp', 'Tailscale: no relays', `can't reach Tailscale's relay servers (DERP), which carry the page's traffic: ` +
      `${derp.title}${derp.text ? `: ${derp.text}` : ''}`);
  }
  if (error) return say('error', 'problem', 'Tailscale: error', error);
  const other = warnings.find((w) => w.impactsConnectivity || w.severity === 'high');
  if (t.state === 'Running') {
    const where = `${t.self ?? 'the node'}${t.exitNode ? `, exit node ${t.exitNode}` : ''}`;
    if (s.state === 'open') {
      return say(other ? 'warn' : 'info', 'running', 'net: tailscale', `joined the tailnet as ${where}, ${t.peers} peer${t.peers === 1 ? '' : 's'}` +
        `${s.ports ? `; ${s.ports.text}` : ''}${other ? ` · ${other.title}: ${other.text}` : ''}`, `running ${where}`);
    }
    return say('info', 'starting', 'net: tailscale…', `joined the tailnet as ${where}${t.exitNodePending ? ', waiting for the exit node to answer' : ''}`,
      `starting ${where}`);
  }
  if (other) return say('warn', 'problem', 'Tailscale: warning', `${other.title}: ${other.text}`);
  const state = (t.state ?? 'loading').replace(/^NoState$/, 'starting').toLowerCase();
  return say('info', 'starting', 'net: tailscale…', authKey ? `logging in with the auth key (${state})` : `asking Tailscale for a login page (${state})`,
    'starting');
}

// tailnet.wasm: `Go` is wasm_exec.js's (the Go toolchain's, next to tailnet.wasm). `send(packets)`
// gets the Wisp packets for the engine (ArrayBuffers), `onStatus(status)` the node's status
// (state, loginURL, self, addresses, peers, exitNode, exitNodes, error). `onExit(why)`: the Go
// program ended, which it never does by itself (a panic, no memory): nothing here works any more.
// `loopback`: no tailnet, test servers inside the wasm instead (node tests).
export class TailnetBackend {
  static async start(module, Go, { config, send, onStatus, onExit = () => {} }) {
    const go = new Go();
    let ended = null;
    // (Go prints why, a panic's text and stack, on the console.)
    go.exit = (code) => {
      ended = `it stopped unexpectedly (exit code ${code}; the browser's console has the details)`;
    };
    const instance = await WebAssembly.instantiate(module, go.importObject);
    go.run(instance).then(() => onExit(ended ?? 'it stopped unexpectedly'), (e) => onExit(e.message));
    const backend = new TailnetBackend(send);
    const api = globalThis.tailnetStart(config, {
      send: (bytes) => backend.queue(bytes),
      status: (json) => onStatus(JSON.parse(json)),
    });
    if (typeof api === 'string') throw new Error(`tailnet: ${api}`);
    if (!api) throw new Error(ended ?? 'it did not start');
    backend.api = api;
    return backend;
  }

  constructor(send) {
    this.send = send;
    this.pending = [];
    this.timer = null;
  }

  queue(bytes) {
    this.pending.push(bytes.buffer);
    if (this.timer === null) this.timer = setTimeout(() => this.flush(), FLUSH_MS);
  }

  flush() {
    this.timer = null;
    const packets = this.pending;
    this.pending = [];
    if (packets.length > 0) this.send(packets);
  }

  // The engine's "WebSocket" opened: the handshake goes out.
  open() {
    this.pending = [];
    this.api.open();
  }

  // The engine's connection is gone: every stream with it.
  reset() {
    this.api.reset();
    this.pending = [];
  }

  // Wisp packets from the engine. Returns an error message if one broke the protocol.
  input(packets) {
    for (const p of packets) {
      const error = this.api.input(new Uint8Array(p));
      if (error) return error;
    }
    return null;
  }

  // The engine handled this many packets since `open`: datagrams go out only so far ahead of it.
  taken(packets) {
    this.api.taken(packets);
  }

  setExitNode(name) {
    this.api.setExitNode(name);
  }

  login() {
    this.api.login();
  }

  logout() {
    this.api.logout();
  }

  counters() {
    return JSON.parse(this.api.counters());
  }
}

// What the page says about a port of the node (forward.js).
const PORT_WORDS = {
  none: () => 'nothing can connect into the guest: tailnet.wasm is of an earlier version, reload the page',
  open: (port, where) => `port ${port} of the page's node in the tailnet${where ? ` (${where})` : ''}`,
  blocked: (port) => `the page's node in the tailnet doesn't take port ${port}`,
  taken: (port) => `the page's node in the tailnet has port ${port} already`,
  failed: (port) => `the page's node in the tailnet can't listen on port ${port}`,
};

// The main thread's end: tailnet-worker.js runs TailnetBackend. The same interface as net.js
// WispSocket: `deliver(message, transfer)` posts to vCPU 0's worker, `onStatus(state)` gets the
// state ({ state, protocol: 'tailscale', tailscale: the node's status, counters }). The engine's
// "WebSocket" opens once vCPU 0 is up (`open`) and the node is running, and starts over when the
// exit node changes (the guest's connections get resets; it finds out about IPv6 again). If
// tailnet.wasm fails (it doesn't load, or its program ends), the engine's connection closes and the
// state is `closed`, with `error`, until `relaunch`: not by itself, as the new node has to log in
// again, which takes a person without a reusable auth key.
export class TailNet {
  static start(options, { deliver, onStatus }) {
    const net = new TailNet(deliver, onStatus);
    net.options = options;
    logEvent('tailscale', 'info', `starting Tailscale's client${options.authKey ? ', with an auth key' : ', without an auth key (a login on Tailscale\'s page)'}` +
      `${options.controlURL ? `, coordination server ${options.controlURL}` : ''}${options.exitNode ? `, exit node ${options.exitNode}` : ''}`);
    net.launch();
    addEventListener('pagehide', () => net.stop());
    return net;
  }

  constructor(deliver, onStatus) {
    Object.assign(this, { deliver, onStatus });
    this.node = { state: 'loading' };
    this.engineReady = false;
    this.connected = false;
    this.exitNode = '';
    this.generation = 0;
    this.error = null;
    this.counters = {};
    this.options = {};
    this.ports = null;
    // What the event log said last (tailnetSummary's key).
    this.logged = null;
  }

  // The worker with tailnet.wasm. (Nothing counts that an earlier one still says.)
  launch() {
    const { authKey, controlURL, hostname, exitNode, verbose } = this.options;
    const worker = new Worker(new URL('./tailnet-worker.js', import.meta.url), { type: 'module' });
    worker.onerror = (e) => this.worker === worker && this.failed(`the worker failed: ${e.message}`);
    worker.onmessage = ({ data }) => this.worker === worker && this.message(data);
    worker.postMessage({ type: 'init', config: { authKey, controlURL, hostname, exitNode, verbose } });
    this.worker = worker;
  }

  // After a failure: a new worker, whose node logs in again; the engine connects once it runs.
  relaunch() {
    if (!this.error) return;
    logEvent('tailscale', 'info', 'starting Tailscale\'s client again');
    this.error = null;
    this.node = { state: 'loading' };
    this.counters = {};
    this.launch();
    this.report();
  }

  message(m) {
    switch (m.type) {
      case 'packets':
        // Not those of an earlier connection still on their way.
        if (!this.connected || m.generation !== this.generation) break;
        for (const bytes of m.packets) {
          if (this.ports?.in(bytes)) continue;
          this.datagrams.closed(bytes);
          this.deliver({ type: 'net-message', bytes }, [bytes]);
        }
        break;
      case 'handled':
        if (m.generation === this.generation) this.handledBytes = m.bytes;
        break;
      case 'status':
        this.node = m.status;
        this.settle();
        break;
      case 'counters':
        this.counters = m.counters;
        this.report();
        break;
      case 'protocol':
        this.restart(`the engine broke the protocol (${m.error})`);
        break;
      case 'error':
        this.failed(m.message);
        break;
    }
  }

  // tailnet.wasm is of no use any more: its worker goes, and the engine's connection.
  failed(message) {
    this.error = message;
    this.node = { state: 'Stopped' };
    if (this.connected) this.disconnect();
    this.worker?.terminate();
    this.worker = null;
    this.report();
  }

  // Connects the engine once both ends are ready (and a new exit node answers through the tailnet,
  // or had 15 s to, so the engine's IPv6 check goes through it); starts over on a new exit node;
  // disconnects if the node stops running.
  settle() {
    const running = this.node.state === 'Running';
    const exitNode = this.node.exitNode ?? '';
    if (this.connected && (!running || exitNode !== this.exitNode)) this.disconnect();
    if (!this.connected && running && this.engineReady && !this.node.exitNodePending) {
      this.exitNode = exitNode;
      this.connected = true;
      this.generation++;
      // What the engine sent on this connection, and how much of it the worker handled.
      this.sentBytes = this.handledBytes = 0;
      this.datagrams = new Datagrams((bytes) => this.deliver({ type: 'net-message', bytes, own: true }, [bytes]));
      const { publish = [] } = this.options;
      const ports = this.ports = publish.length === 0 ? null : new WispPorts(publish, {
        deliver: (message) => this.deliver(message),
        send: (packet) => this.ports === ports && this.post([packet]),
        onChange: () => this.ports === ports && this.report(),
        words: PORT_WORDS,
      });
      this.deliver({ type: 'net-open', protocol: 'wisp-v2' });
      this.worker.postMessage({ type: 'open', generation: this.generation });
      logEvent('tailscale', 'info', `the guest's network is connected${exitNode ? `, through exit node ${exitNode}` : ', to the tailnet only (no exit node)'}`);
    }
    this.report();
  }

  disconnect() {
    logEvent('tailscale', this.node.state === 'Running' ? 'info' : 'warn', `the guest's network is disconnected` +
      `${this.node.state !== 'Running' ? ` (the node is ${(this.node.state ?? 'gone').toLowerCase()})` : ''}`);
    this.connected = false;
    this.ports?.stop();
    this.ports = null;
    this.deliver({ type: 'net-close' });
    this.worker?.postMessage({ type: 'reset' });
  }

  report() {
    const state = this.error ? 'closed' : this.connected ? 'open' : 'connecting';
    const s = { state, protocol: 'tailscale', error: this.error, tailscale: this.node, counters: this.counters, ports: this.ports?.state() ?? null };
    s.summary = tailnetSummary(this.options, s);
    if (s.summary.key !== this.logged) {
      this.logged = s.summary.key;
      logEvent('tailscale', s.summary.level, s.summary.text);
    }
    this.onStatus(s);
  }

  // vCPU 0 is up.
  open() {
    this.engineReady = true;
    this.settle();
  }

  // The engine is gone (the machine restarts, or powered off): its connection with it, until the
  // next one is up (`open`). The node stays logged in.
  detach() {
    this.engineReady = false;
    if (this.connected) this.disconnect();
    this.report();
  }

  // The engine's packets, but for the datagrams that would wait behind too many: the worker may be
  // busy, and nothing slows a guest that sends them.
  send(packets) {
    if (!this.connected) return;
    this.ports?.out(packets);
    const go = this.datagrams.out(packets, this.sentBytes - this.handledBytes);
    if (go.length > 0) this.post(go);
  }

  post(packets) {
    for (const p of packets) this.sentBytes += p.byteLength;
    this.worker.postMessage({ type: 'input', packets }, packets);
  }

  // The engine handled this many of the connection's packets (net.js NetHost).
  taken(packets) {
    if (this.connected) this.worker.postMessage({ type: 'taken', packets });
  }

  // The engine found a protocol error, or the backend did: start over.
  restart(why) {
    logEvent('tailscale', 'warn', `${why}: starting over`);
    if (this.connected) this.disconnect();
    this.settle();
  }

  setExitNode(name) {
    logEvent('tailscale', 'info', name ? `exit node ${name} picked` : 'no exit node picked: the guest reaches the tailnet only');
    // (For a relaunch too.)
    this.options = { ...this.options, exitNode: name };
    this.worker?.postMessage({ type: 'exitnode', name });
  }

  login() {
    this.worker?.postMessage({ type: 'login' });
  }

  // The page goes away: the node logs out (the tailnet drops it at once).
  stop() {
    this.worker?.postMessage({ type: 'logout' });
  }
}
