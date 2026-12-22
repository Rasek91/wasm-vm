// Local Network Access and mixed content: why a page on the web (the live site) can't reach a Wisp
// server or the fetch network's CORS proxy on this device or the local network, and what to do.
//
// What Chrome 159 does (checked in headless Chrome, see #222):
// - A page whose own address is public may reach a loopback address (127.0.0.0/8, ::1, localhost)
//   only with the "loopback-network" permission (Site settings: "Apps on device", the prompt "Access
//   other apps and services on this device"), and a private one (RFC 1918, link-local, ULA,
//   100.64.0.0/10 as Tailscale uses, a .local name) only with "local-network" (Site settings:
//   "Local network", the prompt "Access other devices on your local network"); a local page may
//   reach loopback only with the first. navigator.permissions.query knows both names and the older
//   "local-network-access". There's no way to ask ahead other than making such a request: the
//   first one shows Chrome's prompt (headless Chrome denies it at once), and a worker can't prompt.
// - A blocked WebSocket closes with 1006 and a blocked fetch() throws "Failed to fetch", as when
//   nothing listens there: what tells them apart is the permission's state, "denied" once Chrome
//   has blocked it (or the user said no), "granted" once allowed, "prompt" before.
// - Mixed content: a page on https:// may open ws:// (and fetch http://) to a loopback address;
//   Chrome lets it to a private IP address or a .local name too, as a local network request (it
//   warns that this is deprecated), and throws a SecurityError at once for any other host (a
//   name, a public address, a *.ts.net name). With the Local Network Access checks off, and in
//   other browsers, ws:// from an https:// page only reaches loopback.
// Pure functions (no DOM) but for the permission's state and askLocalNetwork; test/node/lna.mjs.

const V4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;

// An IPv4 address as 4 numbers, or null.
function v4(host) {
  const m = V4.exec(host);
  if (!m) return null;
  const o = m.slice(1).map(Number);
  return o.every((x) => x <= 255) ? o : null;
}

// An IPv6 literal (URL.hostname keeps its brackets) as 8 numbers, or null.
function v6(host) {
  if (!/^\[[0-9a-f:.]+\]$/i.test(host)) return null;
  let s = host.slice(1, -1).toLowerCase();
  // A trailing IPv4 (::ffff:1.2.3.4): as two groups.
  const tail = /(\d+\.\d+\.\d+\.\d+)$/.exec(s);
  if (tail) {
    const o = v4(tail[1]);
    if (!o) return null;
    s = `${s.slice(0, -tail[1].length)}${((o[0] << 8) | o[1]).toString(16)}:${((o[2] << 8) | o[3]).toString(16)}`;
  }
  const [head, rest] = s.split('::');
  if (s.split('::').length > 2) return null;
  const a = head ? head.split(':') : [];
  const b = rest === undefined ? [] : rest ? rest.split(':') : [];
  const fill = rest === undefined ? 0 : 8 - a.length - b.length;
  if (fill < 0 || a.length + b.length + fill !== 8) return null;
  const groups = [...a, ...Array(fill).fill('0'), ...b].map((g) => parseInt(g, 16));
  return groups.every((g) => g >= 0 && g <= 0xffff) ? groups : null;
}

function classV4([a, b]) {
  if (a === 127 || (a === 0 && b === 0)) return 'loopback';
  if (a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)) return 'private';
  if (a === 169 && b === 254) return 'link-local';
  if (a === 100 && b >= 64 && b <= 127) return 'cgnat';
  return 'public';
}

// What a host (a URL's hostname) is, and the address space Chrome puts it in:
// { cls: 'loopback' | 'private' | 'link-local' | 'ula' | 'cgnat' | 'mdns' | 'tailnet' | 'public' | 'name',
//   space: 'loopback' | 'local' | 'public' | null (a name: wherever it resolves to), literal }.
// - loopback: localhost, *.localhost, 127.0.0.0/8, ::1 (and 0.0.0.0);
// - private: RFC 1918 (10/8, 172.16/12, 192.168/16); link-local: 169.254/16, fe80::/10;
//   ula: fc00::/7; cgnat: 100.64.0.0/10 (Tailscale's addresses); mdns: a .local name;
// - tailnet: a *.ts.net name (Tailscale's MagicDNS: a 100.x address, local to Chrome; but a
//   Funnel name is public, so the space stays unknown).
export function addressClass(host) {
  host = String(host ?? '').toLowerCase().replace(/\.$/, '');
  const say = (cls, space, literal = true) => ({ cls, space, literal });
  if (host === 'localhost' || host.endsWith('.localhost')) return say('loopback', 'loopback', false);
  const four = v4(host);
  if (four) {
    const cls = classV4(four);
    return say(cls, cls === 'loopback' ? 'loopback' : cls === 'public' ? 'public' : 'local');
  }
  const six = v6(host);
  if (six) {
    if (six.slice(0, 7).every((g) => g === 0) && six[7] <= 1) return say('loopback', 'loopback');
    if (six.slice(0, 5).every((g) => g === 0) && six[5] === 0xffff) {
      const cls = classV4([six[6] >> 8, six[6] & 0xff]);
      return say(cls, cls === 'loopback' ? 'loopback' : cls === 'public' ? 'public' : 'local');
    }
    if ((six[0] & 0xfe00) === 0xfc00) return say('ula', 'local');
    if ((six[0] & 0xffc0) === 0xfe80) return say('link-local', 'local');
    return say('public', 'public');
  }
  if (host.endsWith('.local')) return say('mdns', 'local', false);
  if (host.endsWith('.ts.net')) return say('tailnet', null, false);
  return say('name', null, false);
}

// The page's own address space: a name that isn't localhost nor .local counts as public (the live
// site); a file: or other page without a host as public too.
export function pageSpace(page = globalThis.location?.href) {
  let url;
  try {
    url = new URL(page);
  } catch {
    return 'public';
  }
  return addressClass(url.hostname).space ?? 'public';
}

const RANK = { public: 0, local: 1, loopback: 2 };
const PERMISSION = { loopback: 'loopback-network', local: 'local-network' };
// Chrome's names for them: Site settings and its prompt.
const SETTING = { loopback: 'Apps on device', local: 'Local network' };
const PROMPT = { loopback: 'access other apps and services on this device', local: 'access other devices on your local network' };

// Whether Chrome's Local Network Access stands between the page and `host`: null if not (the
// page is as local as the host, or the host is public), else { space, cls, permission, setting,
// where, sure } (sure: false for a name that may or may not resolve to a local address: then
// as for the local network).
export function lnaTarget(host, page = globalThis.location?.href) {
  const a = addressClass(host);
  const from = pageSpace(page);
  if (a.space === 'public') return null;
  const space = a.space ?? 'local';
  if (RANK[space] <= RANK[from]) return null;
  const where = space === 'loopback' ? 'on this device' : a.cls === 'cgnat' || a.cls === 'tailnet' ? 'on your tailnet' : 'on your local network';
  return { space, cls: a.cls, permission: PERMISSION[space], setting: SETTING[space], prompt: PROMPT[space], where, sure: a.space !== null };
}

// The state of the permission a target needs: 'granted' | 'denied' | 'prompt', or 'unknown' when
// the browser has no such permission (not Chrome, or an older one: then its single
// 'local-network-access' is asked).
export async function lnaState(target, permissions = globalThis.navigator?.permissions) {
  if (!target || !permissions?.query) return 'unknown';
  for (const name of [target.permission, 'local-network-access']) {
    try {
      return (await permissions.query({ name })).state;
    } catch {}
  }
  return 'unknown';
}

// How to let the page through, for a text.
function remedy(t) {
  return `allow it: the lock icon left of the address → Site settings → ${t.setting} → Allow, then reload; ` +
    `or open the page from ${t.space === 'loopback' ? 'this machine' : 'a machine on that network'} (wasm-vm serve), or give the server a public wss:// address`;
}

// Whether a target is worth a word when nothing more is known: an address that is local for sure,
// or a *.ts.net name (most are MagicDNS's 100.x addresses); not any other name.
const likely = (t) => t.sure || t.cls === 'tailnet';

// What to say about `what` (e.g. 'the Wisp server') at `hostPort` that couldn't be reached, given
// the target (lnaTarget) and the permission's state (lnaState): { kind, text }, or null when Local
// Network Access isn't why (no target, the permission granted, or nothing points at it). `base`:
// the text without it, "can't reach ... (...)".
export function lnaText(what, hostPort, target, state, base) {
  if (!target || state === 'granted') return null;
  const open = base.replace(/\)$/, '');
  const access = `Local Network Access: "${target.setting}" isn't allowed for this site`;
  if (state === 'denied') {
    if (!target.sure) return { kind: 'unreachable', text: `${open}; or, if it's ${target.where}, Chrome blocks this page from it (${access}): ${remedy(target)})` };
    return { kind: 'lna', text: `Chrome blocks this page from reaching ${what} at ${hostPort} ${target.where} (${access}), so whether it runs ` +
      `can't be told: ${remedy(target)}` };
  }
  if (!likely(target)) return null;
  if (state === 'prompt') {
    return { kind: 'unreachable', text: `${open}; or Chrome's Local Network Access: it asks before this page may ${target.prompt}: ` +
      `answer its prompt with Allow, or allow "${target.setting}" with the lock icon → Site settings, then reload)` };
  }
  return { kind: 'unreachable', text: `${open}; or the browser keeps this page from ${target.where.replace(/^on /, '')} ` +
    '(Local Network Access: allow it in the site\'s settings, or open the page locally with wasm-vm serve))' };
}

// An unencrypted ws:// (or http://) URL from a page on https://: null if fine (a secure URL, a page
// on http:, or a loopback host), else { block, text }: block when the browser refuses it at once
// (any host but a private IP address or a .local name), else a warning (Chrome lets it through as
// a local network request, which it means to stop; other browsers refuse it).
export function mixedContent(url, page = globalThis.location?.href) {
  let u;
  let p;
  try {
    u = new URL(url);
    p = new URL(page);
  } catch {
    return null;
  }
  if (p.protocol !== 'https:' || (u.protocol !== 'ws:' && u.protocol !== 'http:')) return null;
  const a = addressClass(u.hostname);
  if (a.space === 'loopback') return null;
  const scheme = u.protocol === 'ws:' ? 'ws://' : 'http://';
  const secure = u.protocol === 'ws:' ? 'wss://' : 'https://';
  const fix = `use ${secure} (a certificate: e.g. tailscale serve or Funnel, or a domain), or open the page over http from your machine ` +
    `or network (wasm-vm serve)`;
  if (a.space === 'local' && (a.literal || a.cls === 'mdns')) {
    return { block: false, text: `an unencrypted ${scheme} address from a page on https://: browsers block that (mixed content), ` +
      `but Chrome lets it through to a local address once "${SETTING.local}" is allowed for this site, for now; ${fix}` };
  }
  return { block: true, text: `the browser won't open an unencrypted ${scheme} address (${u.host}) from a page on https:// (mixed content): ${fix}` };
}

// A hint for the start page and Settings about a URL entered there (`what`: e.g. 'the Wisp
// server'): mixed content, then Local Network Access with the permission's state as known;
// { level: 'warn' | '', text } or null. `button`: the one that asks for the permission.
export function lnaHint(what, url, state = 'unknown', { page = globalThis.location?.href, button = 'Start' } = {}) {
  let u;
  try {
    u = new URL(url);
  } catch {
    return null;
  }
  const mixed = mixedContent(url, page);
  if (mixed?.block) return { level: 'warn', text: `This page is on https://, so the browser won't open ${u.protocol}// to ${u.host} (mixed content): ` +
    `use ${u.protocol === 'ws:' ? 'wss://' : 'https://'}, or open the page over http from your machine or network (wasm-vm serve)` };
  const t = lnaTarget(u.hostname, page);
  const tail = mixed ? `; and ${u.protocol}// from an https:// page works in Chrome only, for now: ${u.protocol === 'ws:' ? 'wss://' : 'https://'} ` +
    'or a local page is safer' : '';
  const from = t?.space === 'loopback' ? 'this machine' : 'a machine on that network';
  if (t && state === 'denied' && likely(t)) {
    return { level: 'warn', text: `Chrome blocks this page from ${what} ${t.where}${t.sure ? '' : ' (if it\'s there)'} (Local Network Access): ` +
      `allow "${t.setting}" with the lock icon → Site settings, or open the page from ${from} (wasm-vm serve)${tail}` };
  }
  if (t && state !== 'granted' && likely(t)) {
    return { level: '', text: `${what.replace(/^t/, 'T')} is ${t.where}: ${state === 'unknown' ? 'the browser may ask' : 'Chrome asks'} whether this page may ` +
      `${t.prompt}: allow it (${button} asks first)${tail}` };
  }
  return mixed ? { level: 'warn', text: mixed.text.replace(/^an/, 'An') } : null;
}

// The URL to ask Local Network Access about for a Wisp (ws://, wss://) or proxy (http(s)://) URL.
const httpUrl = (url) => url.replace(/^ws/, 'http');

// Asks for the permission ahead: a WebSocket to the server (no subprotocol, no token: never a
// secret; a proxy's http:// as ws://), which makes Chrome show its prompt now, while the user is
// here (Start), not on the console, where the fetch network's worker can't ask. A WebSocket, not
// a fetch(): the page's service worker (sw.js) would make that request itself, and a worker can't
// prompt. The server refuses it or it's closed at once. Resolves to the state once the user has
// answered (or after `timeoutMs`), or null when the URL needs no permission. `WebSocketImpl`,
// `permissions`: for tests.
export async function askLocalNetwork(url, { page = globalThis.location?.href, WebSocketImpl = globalThis.WebSocket,
  permissions = globalThis.navigator?.permissions, timeoutMs = 120_000 } = {}) {
  let u;
  try {
    u = new URL(httpUrl(url));
  } catch {
    return null;
  }
  const t = lnaTarget(u.hostname, page);
  if (!t || !likely(t)) return null;
  const state = await lnaState(t, permissions);
  if (state !== 'prompt') return state;
  await new Promise((resolve) => {
    let ws;
    const timer = setTimeout(() => {
      ws?.close();
      resolve();
    }, timeoutMs);
    const done = () => {
      clearTimeout(timer);
      resolve();
    };
    try {
      ws = new WebSocketImpl(`${u.protocol === 'https:' ? 'wss:' : 'ws:'}//${u.host}${u.pathname}`);
    } catch {
      return done();
    }
    ws.onopen = () => {
      ws.close();
      done();
    };
    ws.onerror = ws.onclose = done;
  });
  return lnaState(t, permissions);
}

// Calls `onChange()` whenever a Local Network Access permission's state changes (the user allows
// it in Site settings, or answers the prompt), and returns the states known now, as
// { 'loopback-network': state, 'local-network': state }, updated in place.
export function watchLocalNetwork(onChange, permissions = globalThis.navigator?.permissions) {
  const states = { 'loopback-network': 'unknown', 'local-network': 'unknown' };
  for (const name of Object.keys(states)) {
    permissions?.query?.({ name }).then((s) => {
      states[name] = s.state;
      s.onchange = () => {
        states[name] = s.state;
        onChange();
      };
      onChange();
    }, () => {});
  }
  return states;
}

// The state for a URL from watchLocalNetwork's states (synchronous, for a form's hints and its
// button): 'unknown' for a URL that needs no permission, or a name that may be anywhere.
export function knownState(url, states) {
  try {
    const t = lnaTarget(new URL(httpUrl(url)).hostname);
    return t && likely(t) ? states[t.permission] ?? 'unknown' : 'unknown';
  } catch {
    return 'unknown';
  }
}
