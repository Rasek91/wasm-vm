// What a link to the page may start by itself, and what the page asks about first (main.js, before it
// fetches anything of it; ui.js askStart is the dialog). Anybody can send a visitor to this page with
// any option in the URL, and what then runs is a machine with a way to the network and to files: so
// an image from another site starts only once the visitor said so. No DOM here: the decision is
// tested in node (test/node/trust.mjs).
//
// linkQuestion(...) lists what of the URL needs an answer, each with an id. Asked about are:
//   run    an image, a kernel, an initramfs, a bare program, a snapshot (?import=) or an input log
//          (?replay=) of another origin (`ownerOf`), by origin; an OCI image, by repository: its
//          registry is everybody's (one of the page's own origin is the site's)
//   text   a command line or a command the link gives (?append=, ?extra=, #cmd=, #entrypoint=):
//          it can make the site's own image run anything
//   net    a Wisp server, a CORS proxy or a Tailscale control server that isn't on the page's origin and
//          the visitor hasn't used (settings.js), for another site's image every one, and the visitor's tailnet too: they may
//          come with a token this browser has
//   share  a shared folder the link names (`share`, the default, isn't asked about for the site's own
//          images; another site's image gets one of its own by default, `place`)
// An id accepted once (accept(), localStorage) isn't asked about again. What a text, net or share id
// says is for the origins (and the visitor's folder) it was accepted with: a folder given to one
// site's image isn't another's.
//
// The start page and Settings mark the URL they go to (markOwn, takeMark: this tab's sessionStorage,
// once): the visitor picked it there, so it counts as accepted. A link can't set the mark.
import { splitWispUrl } from './net.js';

const STORE = 'wasm-vm-accepted';
const MARK = 'wasm-vm-own-url';
// The accepted ids kept, the last ones.
const MAX_IDS = 300;
const MAX_SHOWN = 300;

// Whose the machine is that these URLs (the image's, a kernel's and an initramfs's of its own; null:
// none) make: '' for the page's own origin (`page`: its location), else the other origins they're
// from. (A URL without an origin, like data:, is one of its own.)
export function ownerOf(urls, page = location) {
  const others = urls.filter((url) => url).map((url) => new URL(url, page.href)).filter((url) => url.origin !== page.origin);
  return [...new Set(others.map((url) => (url.origin === 'null' ? url.href : url.origin)))].sort().join(' ');
}

// The repository of #oci=`ref` ("ghcr.io/owner/name", "docker.io/library/alpine", "http://" before it
// for a registry without TLS), as src/image/registry.zig reads it; '' for a registry on the page's
// own origin.
export function ociRepository(ref, page = location) {
  let rest = ref.replace(/^ +| +$/g, '');
  const scheme = /^(https?):\/\//i.exec(rest);
  if (scheme) rest = rest.slice(scheme[0].length);
  rest = rest.split('@')[0];
  let registry = 'docker.io';
  const slash = rest.indexOf('/');
  if (slash >= 0 && (/[.:]/.test(rest.slice(0, slash)) || rest.slice(0, slash) === 'localhost')) {
    registry = rest.slice(0, slash).toLowerCase();
    rest = rest.slice(slash + 1);
  }
  if (registry === 'index.docker.io') registry = 'docker.io';
  rest = rest.replace(/:[^/:]*$/, '');
  const http = scheme?.[1].toLowerCase() === 'http';
  try {
    if (new URL(`${http ? 'http' : 'https'}://${registry}`).origin === page.origin) return '';
  } catch {
    // (No host: the pull refuses it.)
  }
  return `${http ? 'http://' : ''}${registry}/${registry === 'docker.io' && !rest.includes('/') ? 'library/' : ''}${rest}`;
}

// `text` from a link as the dialog shows it: no control or invisible characters (they could make it
// read as something else), and not endless.
export function shown(text) {
  const clean = String(text).replace(/[\p{C}\p{Zl}\p{Zp}]/gu, '\ufffd');
  return clean.length > MAX_SHOWN ? `${clean.slice(0, MAX_SHOWN)}... (${clean.length} characters)` : clean;
}

// Whether a server is on the page's own origin (a ws:// URL's is its http:// one's): the site's.
function onPage(server, page) {
  try {
    return new URL(server.replace(/^ws/i, 'http')).origin === page.origin;
  } catch {
    return false;
  }
}

// What this URL starts and what of it to ask about.
//   search, hash   its options (URLSearchParams), the image's defaults not in them yet
//   page           its location
//   accepted       the ids accepted before (a Set: accepted())
//   used           what the visitor's own settings have (settings.js usedBefore): { servers, share }
//   token          (url) => whether this browser has a token for that Wisp server
// Returns
//   ids      what needs an answer: [] for a URL that starts at once
//   foreign  whether the machine is somebody else's (its default shared folder isn't the visitor's)
//   place    what names the machine's own shared folder: its image's URLs, so it stays the same when
//            the image gets a new version
//   runs, network, folder   what the dialog says (texts)
//   files    whether the link gives it the visitor's files ("Start without my files" is a choice)
//   remembered  what Start remembers: the origins and repositories
//   opaque   whether a program is in the link itself (data:): it has no origin to trust, so what is
//            accepted with it isn't remembered
export function linkQuestion({ search, hash, page = location, accepted = new Set(), used = {}, token = () => false }) {
  const url = (name) => (search.get(name) ? new URL(search.get(name), page.href) : null);
  const asks = [];
  const runs = [];
  const remembered = [];
  let opaque = false;
  const ask = (...parts) => asks.push(JSON.stringify(parts));

  const image = url('image');
  const from = { image, kernel: url('kernel'), initrd: url('initrd'), bare: url('bare'), import: url('import'),
    replay: search.get('replay')?.startsWith('opfs:') ? null : url('replay') };
  const what = { image: 'the image', kernel: 'the kernel', initrd: 'the initramfs', bare: 'the program', import: 'the snapshot', replay: 'the input log' };
  for (const [name, u] of Object.entries(from)) {
    const other = u && ownerOf([u.href], page);
    if (!other) continue;
    const inside = u.origin === 'null';
    opaque ||= inside;
    ask('run', other);
    runs.push(`${what[name]} ${inside ? 'in the link itself' : shown(u.href)}`);
    if (!inside && !remembered.includes(other)) remembered.push(other);
  }
  let owner = ownerOf(Object.values(from).filter((u) => u).map((u) => u.href), page);

  const oci = hash.get('oci');
  const repository = oci ? ociRepository(oci, page) : '';
  if (repository) {
    ask('run', `oci ${repository}`);
    runs.push(`the container image ${shown(oci)}`);
    remembered.push(shown(repository));
    owner = [owner, `oci ${repository}`].filter((o) => o).join(' ');
  }
  const foreign = owner !== '';

  // The shared folder, as main.js gives it: for another site's image `opfs` is its own.
  const share = hash.get('share') ?? 'opfs';
  // (A bare program and check mode have none by default.)
  const without = share === 'off' || ((from.bare || search.get('check') === '1') && !hash.has('share'));
  const pick = share === 'pick' || share === 'pick:new';
  const own = share === 'own' || (foreign && share === 'opfs');
  const dir = pick || own || without ? null : share === 'opfs' ? 'share' : share.replace(/^opfs:/, '');
  // The visitor's folder it gets, '' for none: what a command or a server is accepted with, so that
  // "without my files" isn't an answer about the same link with them.
  const files = pick ? 'pick' : dir !== null ? `opfs:${dir}` : '';

  for (const [params, name, of] of [[search, 'append', 'the kernel command line'], [search, 'extra', 'the kernel arguments'],
    [hash, 'cmd', 'the command'], [hash, 'entrypoint', 'the entry point']]) {
    const text = params.get(name);
    if (!text || (params === hash && !oci)) continue;
    ask('text', owner, `${name}=${text}`, files);
    runs.push(`${of} ${shown(text)}`);
  }

  // The servers, whatever #net= says: a wrong combination is refused later.
  const kind = hash.get('net') ?? (hash.has('wisp') ? 'wisp' : 'none');
  const known = (server) => !foreign && ((used.servers ?? []).includes(server) || onPage(server, page));
  const wisp = hash.get('wisp') ? splitWispUrl(hash.get('wisp')).url : '';
  const proxy = hash.get('proxy') ?? '';
  const control = hash.get('controlurl') ?? '';
  if (wisp && !known(wisp)) ask('net', owner, `wisp ${wisp}`, files);
  if (proxy && !known(proxy)) ask('net', owner, `proxy ${proxy}`, files);
  if (kind === 'tailscale' && (foreign || control)) ask('net', owner, `tailscale ${control}`, files);
  const through = proxy ? `, through the CORS proxy ${shown(proxy)}` : '';
  const network = kind === 'wisp' ? `everything, through the Wisp server ${shown(wisp)}${token(wisp) ? ', with the token this browser has for it' : ''}` :
    kind === 'fetch' ? `the web (HTTP and HTTPS)${through}` :
    kind === 'tailscale' ? `your Tailscale network${control ? `, of the control server ${shown(control)}` : ''}` :
    `none${through && oci ? ` (the container image is pulled${through.slice(1)})` : ''}`;

  if (files && (foreign || files !== 'opfs:share') && !(!foreign && used.share === files)) ask('share', owner, files);
  const folder = without ? 'none' :
    own ? 'one of its own in this browser\'s storage, without your files' :
    share === 'pick' ? 'the folder on this device you picked last, or one you pick: it can read, change and delete your files there' :
    pick ? 'a folder on this device you pick: it can read, change and delete your files there' :
    `your folder "${shown(dir)}" in this browser's storage: it can read, change and delete your files there`;

  const json = image && !/\.json$/.test(image.href) ? `${image.href.replace(/\/?$/, '/')}vm.json` : image?.href;
  const place = [json ?? (from.kernel || from.bare ? null : new URL('image/vm.json', page.href).href), from.kernel?.href, from.initrd?.href, from.bare?.href,
    repository ? `oci ${repository}` : null].filter((p) => p).join('\n');
  if (runs.length === 0) runs.push('this site\'s own machine');
  return { ids: asks.filter((a) => opaque || !accepted.has(a)), opaque, foreign, place, runs, network, folder, files: files !== '', remembered };
}

// The ids accepted in this browser.
export function accepted(local = globalThis.localStorage) {
  try {
    const ids = JSON.parse(local.getItem(STORE));
    return new Set(Array.isArray(ids) ? ids : []);
  } catch {
    return new Set();
  }
}

// Keeps what linkQuestion asked about as accepted.
export function accept({ ids, opaque }, local = globalThis.localStorage) {
  if (ids.length === 0 || opaque) return;
  try {
    local.setItem(STORE, JSON.stringify([...new Set([...accepted(local), ...ids])].slice(-MAX_IDS)));
  } catch {
    // (storage off: asked again the next time)
  }
}

// The page itself is about to go to `url`, as its visitor asked (the start page, Settings).
export function markOwn(url, page = location, session = globalThis.sessionStorage) {
  try {
    session.setItem(MARK, new URL(url, page.href).href);
  } catch {
    // (storage off: the console asks)
  }
}

// Whether the page itself sent the visitor to `url` (markOwn); once.
export function takeMark(url, session = globalThis.sessionStorage) {
  try {
    const mark = session.getItem(MARK);
    session.removeItem(MARK);
    return mark !== null && mark === url;
  } catch {
    return false;
  }
}
