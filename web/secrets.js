// Secrets out of the console's address bar at once: console.html runs this first, a classic script
// in its <head>, before the page draws or anything else reads or shows its URL. No secret is ever
// in a URL the page makes (the start page and Settings hand them over in this tab's
// sessionStorage), but an old link may have one in its fragment:
// - a Wisp token: #wisp=<url>&token=<token>, or a ?token= in the #wisp= URL. It goes where the
//   start page puts it (net.js WISP_SESSION: { url, token }, for that server only), and the #wisp=
//   URL loses its ?token=;
// - a Tailscale auth key: &authkey=<key>, where the start page puts it (tailnet.js
//   AUTHKEY_SESSION: { key, controlURL }, for the link's &controlurl= only).
// The address bar then has the URL without them (history.replaceState). If this tab can't keep
// them (storage off), the URL keeps them, and the page reads them from it as before.
// globalThis.vmTakeSecrets(hash, session): the fragment without the secrets (as it was otherwise),
// or null if it has none or the tab can't keep them; for the tests too.
globalThis.vmTakeSecrets = function takeSecrets(hash, session) {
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
  try {
    // (A token without a server is dropped: there is nothing it is for.)
    if (wisp !== null && (tokenPart !== undefined || inUrl !== null)) {
      session.setItem('wasm-vm-wisp-token', JSON.stringify({ url: wisp, token: tokenPart !== undefined ? value(tokenPart) : inUrl }));
    }
    if (keyPart !== undefined && value(keyPart)) {
      session.setItem('wasm-vm-tailscale-authkey', JSON.stringify({ key: value(keyPart), controlURL: controlPart === undefined ? '' : value(controlPart) }));
    }
  } catch {
    return null;
  }
  const readable = (url) => encodeURIComponent(url).replace(/%3A/gi, ':').replace(/%2F/gi, '/').replace(/%3F/gi, '?');
  return parts.filter((p) => p !== tokenPart && p !== keyPart)
    .map((p) => (p === wispPart && inUrl !== null ? `wisp=${readable(wisp)}` : p)).join('&');
};

if (globalThis.location && globalThis.history) {
  try {
    const rest = globalThis.vmTakeSecrets(location.hash, sessionStorage);
    if (rest !== null) history.replaceState(history.state, '', `${location.pathname}${location.search}${rest ? `#${rest}` : ''}`);
  } catch {
    // (the URL stays as it was)
  }
}
