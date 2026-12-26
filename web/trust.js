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
//   net    too: ports that lead into the guest (#publish=, forward.js) that aren't in the visitor's
//          settings of this machine: they open it to others
//   share  a shared folder the link names (`share`, the default, isn't asked about for the site's own
//          images; another site's image gets one of its own by default, `place`). The further ones of
//          the machine (shares.js) the visitor gave it, so they alone aren't asked about; but the dialog
//          says them, and what else is asked is asked again for a machine that has others by now
// And, every time (`once`), about what a link does to the visitor's own machine: deleting its disk
// writes and snapshots (#reset), a snapshot put into it (?import=), or going back to one of its own
// (?resume=, or ?restore= for the disk only), which drops the disk writes since; and about a Tailscale auth key in the link (secrets.js),
// which puts the machine into somebody's tailnet.
// An id accepted once (accept(), localStorage; Settings lists them, acceptedList, to forget) isn't asked about again. What a text, net or share id
// says is for the origins (and the visitor's folder) it was accepted with: a folder given to one
// site's image isn't another's.
//
// The start page and Settings mark the URL they go to (markOwn, takeMark: this tab's sessionStorage,
// once), as the console's own buttons do (Resume, Import, Reset disk): the visitor picked it there, so
// it counts as accepted. A link can't set the mark.
import { keepWispToken, splitWispUrl } from './net.js';
import { keepTailscaleKey } from './tailnet.js';
import { parseForwards } from './forward.js';
import { whichFolder } from './shares.js';

const STORE = 'wasm-vm-accepted';
const MARK = 'wasm-vm-own-url';
const ANSWERED = 'wasm-vm-answered';
const LINK_SECRETS = 'wasm-vm-link-secrets'; // (secrets.js)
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

// What #publish= opens, for the dialog: `net` says where.
function portsText(publish, net) {
  const there = net === 'tailscale' ? 'its address in the tailnet' : 'the server\'s machine';
  try {
    return parseForwards(publish).map((f) => `port ${f.port} of ${there} is its port ${f.guest}`).join(', ');
  } catch {
    return shown(publish); // (net.js refuses it)
  }
}

// What this URL starts and what of it to ask about.
//   search, hash   its options (URLSearchParams), the image's defaults not in them yet
//   page           its location
//   accepted       the ids accepted before (a Set: accepted())
//   used           what the visitor's own settings have (settings.js usedBefore): { servers, share, readOnly, publish, publishNet }
//   token          (url) => whether this browser has a token for that Wisp server
//   secrets        the link's own (linkSecrets): { wisp, tailscale }
//   machine        the name of the visitor's machine it is about, by default its image's
//   shares         that machine's further shared folders (shares.js sharesOf)
//   again          the visitor loads the page again that they said yes to (wasAnswered)
// Returns
//   ids, once    what needs an answer, `once` each time (names): both [] for a URL that starts at once
//   foreign  whether the machine is somebody else's (its default shared folder isn't the visitor's)
//   owners   whose what runs is: the other origins and "oci <repository>", for `trusted`
//   place    what names the machine's own shared folder: its image's URLs, so it stays the same when
//            the image gets a new version
//   runs, network, folder   what the dialog says (texts)
//   data     what happens to the visitor's own machine (texts)
//   start    what the button that says yes says
//   files    whether the link gives it the visitor's files ("Start without my files" is a choice)
//   remembered  what Start remembers: the origins and repositories
//   opaque   whether a program is in the link itself (data:): it has no origin to trust, so what is
//            accepted with it isn't remembered
export function linkQuestion({ search, hash, page = location, accepted = new Set(), used = {}, token = () => false,
  secrets = {}, machine = null, shares = [], again = false }) {
  const url = (name) => (search.get(name) ? new URL(search.get(name), page.href) : null);
  const asks = [];
  const runs = [];
  const remembered = [];
  const owners = [];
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
    owners.push(other);
    runs.push(`${what[name]} ${inside ? 'in the link itself' : shown(u.href)}`);
    if (!inside && !remembered.includes(other)) remembered.push(other);
  }
  let owner = ownerOf(Object.values(from).filter((u) => u).map((u) => u.href), page);

  const oci = hash.get('oci');
  const repository = oci ? ociRepository(oci, page) : '';
  if (repository) {
    ask('run', `oci ${repository}`);
    owners.push(`oci ${repository}`);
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
  const readOnly = hash.get('ro') === '1';
  const gives = (reads) => `it can ${reads ? 'read' : 'read, change and delete'} your files there`;
  // The visitor's folder it gets, '' for none: what a command or a server is accepted with, so that
  // "without my files" isn't an answer about the same link with them. (To read alone, it's another one.)
  const grant = (id, reads) => (reads ? `ro:${id}` : id);
  const first = pick ? 'pick' : dir !== null ? `opfs:${dir}` : '';
  const given = without || hash.get('shares') === 'off' || from.bare || search.get('check') === '1' ? [] : shares;
  const files = [first && grant(first, readOnly), ...given.map((s) => grant(s.id, s.readOnly))].filter((f) => f).join('\n');

  for (const [params, name, of] of [[search, 'append', 'the kernel command line'], [search, 'extra', 'the kernel arguments'],
    [hash, 'cmd', 'the command'], [hash, 'entrypoint', 'the entry point']]) {
    const text = params.get(name);
    if (!text || (params === hash && !oci)) continue;
    ask('text', owner, `${name}=${text}`, files);
    runs.push(`${of} ${shown(text)}`);
  }

  const json = image && !/\.json$/.test(image.href) ? `${image.href.replace(/\/?$/, '/')}vm.json` : image?.href;
  const place = [json ?? (from.kernel || from.bare ? null : new URL('image/vm.json', page.href).href), from.kernel?.href, from.initrd?.href, from.bare?.href,
    repository ? `oci ${repository}` : null].filter((p) => p).join('\n');

  // The servers, whatever #net= says: a wrong combination is refused later.
  const kind = hash.get('net') ?? (hash.has('wisp') ? 'wisp' : 'none');
  const known = (server) => !foreign && ((used.servers ?? []).includes(server) || onPage(server, page));
  const wisp = hash.get('wisp') ? splitWispUrl(hash.get('wisp')).url : '';
  const proxy = hash.get('proxy') ?? '';
  const control = hash.get('controlurl') ?? '';
  if (wisp && !known(wisp)) ask('net', owner, `wisp ${wisp}`, files);
  if (proxy && !known(proxy)) ask('net', owner, `proxy ${proxy}`, files);
  const publish = hash.get('publish') ?? '';
  // (The machine too, a VM by its id: what is let into one isn't let into another. And the network:
  // others are in a tailnet than reach a server.)
  if (publish && (foreign || used.publish !== publish || (used.publishNet === 'tailscale') !== (kind === 'tailscale'))) {
    ask('net', owner, `${kind === 'tailscale' ? 'publish-tailnet' : 'publish'} ${publish}`, search.get('vm') ?? place, files);
  }
  if (kind === 'tailscale' && (foreign || control)) ask('net', owner, `tailscale ${control}`, files);
  const key = kind === 'tailscale' && (secrets.tailscale || hash.has('authkey'));
  const through = proxy ? `, through the CORS proxy ${shown(proxy)}` : '';
  const others = publish ? `. ${kind === 'tailscale' ? 'Others in that tailnet' : 'Others'} can connect to it: ${portsText(publish, kind)}` : '';
  const network = (kind === 'wisp' ? `everything, through the Wisp server ${shown(wisp)}${secrets.wisp?.url === wisp ? ', with the token in the link' :
      token(wisp) ? ', with the token this browser has for it' : ''}` :
    kind === 'fetch' ? `the web (HTTP and HTTPS)${through}` :
    kind === 'tailscale' ? `${key ? 'the Tailscale network that the key in the link is for' : 'your Tailscale network'}${control ? `, of the control server ${shown(control)}` : ''}` :
    `none${through && oci ? ` (the container image is pulled${through.slice(1)})` : ''}`) + others;

  // (Not when the visitor's settings have it, unless they only let the machine read it and the link doesn't say so.)
  const mayWrite = accepted.has(JSON.stringify(['share', owner, first]));
  if (first && (foreign || !(first === 'opfs:share' || used.share === first) || (used.readOnly && !readOnly))) ask('share', owner, mayWrite ? first : grant(first, readOnly));
  const folder = [without ? 'none' :
    own ? 'one of its own in this browser\'s storage, without your files' :
    share === 'pick' ? `the folder on this device you picked last, or one you pick: ${gives(readOnly)}` :
    pick ? `a folder on this device you pick: ${gives(readOnly)}` :
    `your folder "${shown(dir)}" in this browser's storage: ${gives(readOnly)}`,
  ...given.map((s) => `${shown(whichFolder(s))}, which you gave this machine: ${gives(s.readOnly)}`)].join('. And ');

  // The visitor's machine: check mode keeps its disk writes in memory, so a resume or a restore drops none.
  const mine = machine ?? `the machine of ${shown(oci ?? search.get('image') ?? search.get('kernel') ?? search.get('bare') ?? 'image/')}`;
  const overlay = search.has('overlay') ? search.get('overlay') !== '0' : search.get('check') !== '1';
  const once = [];
  const data = [];
  if (hash.has('reset')) {
    once.push('reset');
    data.push(`everything ${mine} wrote to its disk in this browser and all its snapshots are deleted`);
  }
  if (from.import) {
    once.push('import');
    data.push(`${mine} goes on from the snapshot ${shown(from.import.href)}, with the disk as it was there: what it wrote to its disk until now is lost`);
  }
  if (search.get('restore') && overlay) {
    once.push('restore');
    data.push(`the disk of ${mine} goes back to its ${snapshotName(search.get('restore'))}: what it wrote to it after that is lost`);
  } else if (search.get('resume') && !from.import && overlay && !again) {
    once.push('resume');
    data.push(`${mine} goes back to its ${snapshotName(search.get('resume'))}: what it wrote to its disk after that is lost`);
  }
  if (key) once.push('key');

  if (runs.length === 0) runs.push(machine ?? 'this site\'s own machine');
  const ids = asks.filter((a) => opaque || !accepted.has(a));
  return { ids, once, opaque, foreign, owners, place, runs, network, folder, data, start: hash.has('reset') ? 'Delete and start' : 'Start',
    files: files !== '' && (ids.length > 0 || !!key), remembered: ids.length > 0 ? remembered : [] };
}

// ?resume='s or ?restore='s snapshot, for a person: its id starts with when it was taken (snapshot.js newId).
function snapshotName(id) {
  const m = /^(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)-[0-9a-f]+$/.exec(id);
  return id === '1' ? 'latest snapshot' : m ? `snapshot of ${new Date(Date.UTC(m[1], m[2] - 1, ...m.slice(3))).toLocaleString()}` : `snapshot ${shown(id)}`;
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

// Whether all of `owners` are the site's own ('') or accepted by the visitor, by now: for what the page
// does by itself only for those (clipboard.js). One without an origin (a program in the link itself, a
// file) never is.
export const trusted = (owners, ids = accepted()) => owners.every((o) => o === '' || ids.has(JSON.stringify(['run', o])));

// Keeps what linkQuestion asked about as accepted.
export function accept({ ids, opaque }, local = globalThis.localStorage) {
  if (ids.length === 0 || opaque) return;
  try {
    local.setItem(STORE, JSON.stringify([...new Set([...accepted(local), ...ids])].slice(-MAX_IDS)));
  } catch {
    // (storage off: asked again the next time)
  }
}

// The accepted ids for a person to take back: [{ text, ids }], one for each origin or repository, with
// what it was given, and one for each server, folder and command of the site's own machines.
export function acceptedList(local = globalThis.localStorage) {
  const all = [...accepted(local)].flatMap((id) => {
    try {
      const [kind, owner, value = ''] = JSON.parse(id);
      return [{ id, kind, owner: String(owner), value: String(value) }];
    } catch {
      return [];
    }
  });
  const folder = (value) => (value === 'pick' ? 'a folder on this device' : `the folder "${shown(value.replace(/^opfs:/, ''))}"`);
  const text = ({ kind, value }) => (kind === 'share' ? `${folder(value.replace(/^ro:/, ''))}${value.startsWith('ro:') ? ' to read' : ''}` :
    kind === 'text' ? `the command ${shown(value)}` :
    value.startsWith('publish ') ? `connections into a machine (${portsText(value.slice(8), 'wisp')})` :
    value.startsWith('publish-tailnet ') ? `connections into a machine (${portsText(value.slice(16), 'tailscale')})` :
    value.replace(/^wisp /, 'the Wisp server ').replace(/^proxy /, 'the CORS proxy ').replace(/^tailscale ?/, 'Tailscale ').trim());
  const row = (name, items) => ({ text: [name, [...new Set(items.filter((i) => i.kind !== 'run').map(text))].join(', ')].filter((t) => t).join(', with '), ids: items.map((i) => i.id) });
  // (An owner is several origins if the image's and its kernel's differ: with any of them.)
  const origins = [...new Set(all.filter((i) => i.kind === 'run').map((i) => i.owner))];
  const rows = origins.map((o) => row(o.replace(/^oci /, ''), all.filter((i) => ` ${i.owner} `.includes(` ${o} `))));
  const own = new Map();
  for (const i of all.filter((i) => i.kind !== 'run' && i.owner === '')) own.set(text(i), [...(own.get(text(i)) ?? []), i]);
  return [...rows, ...[...own.values()].map((items) => row('', items))];
}

// Takes back accepted `ids`: a link that needs them asks again.
export function forget(ids, local = globalThis.localStorage) {
  try {
    local.setItem(STORE, JSON.stringify([...accepted(local)].filter((i) => !ids.includes(i))));
  } catch {
    // (storage off: nothing is kept)
  }
}

// The secrets of the link that opened the page at `url` (secrets.js took them out of it):
// { wisp: { url, token }, tailscale: { key, controlURL } }, either missing; {} for none. They're the
// link's until the visitor said yes to it.
export function linkSecrets(url, session = globalThis.sessionStorage) {
  try {
    const s = JSON.parse(session.getItem(LINK_SECRETS));
    return s?.href === url ? s : {};
  } catch {
    return {};
  }
}

// Puts a link's secrets, once it's accepted, where the network reads them (null: drops them).
export function keepLinkSecrets(secrets, session = globalThis.sessionStorage) {
  try {
    if (secrets?.wisp) keepWispToken(secrets.wisp.url, secrets.wisp.token, session);
    if (secrets?.tailscale) keepTailscaleKey(secrets.tailscale.controlURL, secrets.tailscale.key, session);
    session.removeItem(LINK_SECRETS);
  } catch {
    // (storage off: they're in the URL still)
  }
}

// The page resumes the snapshot its URL `url` names, with the visitor's yes: loading it again in this
// tab isn't asked about again. (A link to the same URL is: wasAnswered is for a reload only.)
export function keepAnswer(url, session = globalThis.sessionStorage) {
  try {
    session.setItem(ANSWERED, url);
  } catch {
    // (storage off: asked again)
  }
}

export function wasAnswered(url, { session = globalThis.sessionStorage, type = performance.getEntriesByType('navigation')[0]?.type } = {}) {
  try {
    // (Any other visit ends the answer: the page itself may load a link's page again, for an update.)
    if (type !== 'reload') session.removeItem(ANSWERED);
    return session.getItem(ANSWERED) === url;
  } catch {
    return false;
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
