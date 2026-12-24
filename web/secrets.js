// Secrets out of the console's address bar at once: console.html runs this first, a classic script
// in its <head>, before the page draws or anything else reads or shows its URL. No secret is ever
// in a URL the page makes (the start page and Settings hand them over in this tab's
// sessionStorage), but an old link may have one in its fragment:
// - a Wisp token: #wisp=<url>&token=<token>, or a ?token= in the #wisp= URL, which loses it: `wisp`,
//   { url, token }, for that server only;
// - a Tailscale auth key: &authkey=<key>: `tailscale`, { key, controlURL }, for the link's
//   &controlurl= only.
// The address bar then has the URL without them (history.replaceState). They wait in this tab's
// sessionStorage (wasm-vm-link-secrets: { href: that URL, wisp, tailscale }) until the visitor has
// said yes to the link, if it asks (trust.js linkSecrets, keepLinkSecrets): only then they go where
// the start page puts such secrets, which later starts in this tab use too. They are dropped when the
// tab goes to another URL. If this tab can't keep them (storage off), the URL keeps them, and the page
// reads them from it as before.
// globalThis.vmTakeSecrets(hash): { rest: the fragment without the secrets (as it was otherwise), wisp,
// tailscale }, or null if it has none; for the tests too.
globalThis.vmTakeSecrets = function takeSecrets(hash) {
  const text = hash.replace(/^#/, '');
  const decode = (s) => {
    try {
      return decodeURIComponent(s.replace(/\+/g, ' '));
    } catch {
      return s;
    }
  };
  const name = (part) => decode(part.split('=')[0]);
  const value = (part) => (part.includes('=') ? decode(part.slice(part.indexOf('=') + 1)) : '');
  const parts = text.split('&');
  const wispPart = parts.find((p) => name(p) === 'wisp');
  const tokenPart = parts.find((p) => name(p) === 'token');
  const keyPart = parts.find((p) => name(p) === 'authkey');
  const controlPart = parts.find((p) => name(p) === 'controlurl');
  // The #wisp= URL without a ?token= (net.js splitWispUrl does the same).
  let wisp = wispPart === undefined ? null : value(wispPart);
  let inUrl = null;
  if (wisp !== null) {
    const q = wisp.indexOf('?');
    if (q >= 0) {
      const end = wisp.indexOf('#', q) < 0 ? wisp.length : wisp.indexOf('#', q);
      const query = wisp.slice(q + 1, end).split('&').filter((p) => {
        if (!/^token(=|$)/i.test(p)) return true;
        inUrl ??= decode(p.slice(6));
        return false;
      });
      if (inUrl !== null) wisp = `${wisp.slice(0, q)}${query.length ? `?${query.join('&')}` : ''}${wisp.slice(end)}`;
    }
  }
  if (tokenPart === undefined && inUrl === null && keyPart === undefined) return null;
  const taken = {};
  // (A token without a server is dropped: there is nothing it is for.)
  if (wisp !== null && (tokenPart !== undefined || inUrl !== null)) taken.wisp = { url: wisp, token: tokenPart !== undefined ? value(tokenPart) : inUrl };
  if (keyPart !== undefined && value(keyPart)) taken.tailscale = { key: value(keyPart), controlURL: controlPart === undefined ? '' : value(controlPart) };
  const readable = (url) => encodeURIComponent(url).replace(/%3A/gi, ':').replace(/%2F/gi, '/').replace(/%3F/gi, '?');
  taken.rest = parts.filter((p) => p !== tokenPart && p !== keyPart)
    .map((p) => (p === wispPart && inUrl !== null ? `wisp=${readable(wisp)}` : p)).join('&');
  return taken;
};

if (globalThis.location && globalThis.history) {
  try {
    const KEPT = 'wasm-vm-link-secrets';
    const taken = globalThis.vmTakeSecrets(location.hash);
    if (taken) {
      const { rest, ...secrets } = taken;
      const { href } = new URL(`${location.pathname}${location.search}${rest ? `#${rest}` : ''}`, location.href);
      sessionStorage.setItem(KEPT, JSON.stringify({ ...secrets, href }));
      history.replaceState(history.state, '', href);
    } else if (performance.getEntriesByType('navigation')[0]?.type !== 'reload') {
      // (A reload is the same link: main.js reloads once for the service worker.)
      sessionStorage.removeItem(KEPT);
    }
  } catch {
    // (the URL stays as it was)
  }
}
