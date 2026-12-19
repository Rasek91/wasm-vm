// Fetches that wait out a network outage instead of failing at once. A fetch that fails for a
// reason that can pass (a network error: the browser offline, a connection that broke, the body
// cut off; or HTTP 408, 425, 429, 500, 502, 503 or 504) is tried again: after 0.5 s, then 1 s, 2 s
// and 4 s between tries, at once when the browser says it's online again or another fetch got
// through. Any other answer (a 404, a 403) fails at once, and so does what the caller checks after
// the fetch (a chunk's hash): those aren't tried again.
//
// `patience`: how long (ms) a fetch goes on trying while the browser says it's online, before it
// fails with the last error (default: forever). While the browser says it's offline the wait doesn't
// count: it waits for the network. `waiting()` sums up the fetches waiting right now, and
// `watch(f)` calls f whenever that changes (the status line's "waiting for network").

export const RETRY_STATUSES = new Set([408, 425, 429, 500, 502, 503, 504]);
// The pause after the first failed try, doubling up to `maxMs` (the node tests make them short).
export const timing = { firstMs: 500, maxMs: 4000 };

// A response that wasn't ok: `what` and its status, as the error says it.
export class HttpError extends Error {
  constructor(what, response) {
    super(`${what}: ${response.status} ${response.statusText}`);
    this.status = response.status;
  }
}

// Whether `e`, from a fetch or reading its body, can pass: fetch() and the body's readers throw a
// TypeError for a network error (and only for that: a bad URL fails before any try).
export function transient(e) {
  if (e instanceof HttpError) return RETRY_STATUSES.has(e.status);
  return e instanceof TypeError;
}

export const offline = () => globalThis.navigator?.onLine === false;

// The fetches between two tries: { what, error, since (Date.now()), tries, offline } each.
const waits = new Set();
const watchers = new Set();
let wake = null;

// Every fetch waiting tries again now: the browser is online again, or a fetch got through.
export function networkBack() {
  wake?.resolve();
  wake = null;
}
globalThis.addEventListener?.('online', networkBack);

function changed() {
  for (const f of watchers) f(waiting());
}

// The fetches waiting now, summed up (the longest waiting one's what, error and tries), or null.
export function waiting() {
  if (waits.size === 0) return null;
  let first = null;
  for (const w of waits) if (!first || w.since < first.since) first = w;
  return { ...first, count: waits.size, offline: offline() };
}

// Calls f(waiting()) on every change; returns what stops it.
export function watch(f) {
  watchers.add(f);
  return () => watchers.delete(f);
}

// attempt() until it gets through, or fails for good. `retryIf(e)`: whether error e can pass
// (default: `transient`); `onRetry(e, tries)` after each failed try that is tried again.
export async function retrying(what, attempt, { patience = Infinity, retryIf = transient, onRetry = null } = {}) {
  let wait = null;
  let online = 0; // ms waited while the browser said it was online
  try {
    for (let tries = 1; ; tries++) {
      let error;
      try {
        const result = await attempt();
        if (wait) networkBack();
        return result;
      } catch (e) {
        error = e;
      }
      if (!retryIf(error) || online >= patience) throw error;
      onRetry?.(error, tries);
      const away = offline();
      if (!wait) {
        wait = { what, since: Date.now() };
        waits.add(wait);
      }
      Object.assign(wait, { error: error instanceof HttpError ? error.message : `${what}: ${error.message}`, tries });
      changed();
      const ms = Math.min(timing.firstMs * 2 ** (tries - 1), timing.maxMs);
      const t0 = performance.now();
      let timer;
      wake ??= Promise.withResolvers();
      await Promise.race([new Promise((resolve) => (timer = setTimeout(resolve, ms))), wake.promise]);
      clearTimeout(timer);
      if (!away && !offline()) online += performance.now() - t0;
    }
  } finally {
    if (wait) {
      waits.delete(wait);
      changed();
    }
  }
}

// fetch(url, init) through `retrying`, then `read(response)` (default: its bytes, an ArrayBuffer),
// which a broken connection makes try again too. A response that isn't ok fails (an HttpError),
// unless `anyStatus` (then `read` gets it), but the RETRY_STATUSES are always tried again.
export function fetchRetry(url, { what = String(url), init, read = (r) => r.arrayBuffer(), anyStatus = false, ...options } = {}) {
  return retrying(what, async () => {
    const response = await fetch(url, init);
    if (RETRY_STATUSES.has(response.status) || (!response.ok && !anyStatus)) throw new HttpError(what, response);
    return read(response);
  }, options);
}

// A `read` for fetchRetry: the response's bytes (a Uint8Array), telling `onProgress({ loaded,
// total })` how far it got, at most every 100 ms and once at the end (a try again starts over).
// `total`: `size` if given (the image's vm.json knows its kernel's and initrd's), else the
// Content-Length, unless the server compressed the response (GitHub Pages gzips most files:
// Content-Length counts the compressed bytes, the body gives the uncompressed ones); null if unknown.
export function readProgress(onProgress, size = null) {
  return async (response) => {
    const encoding = response.headers.get('content-encoding');
    const length = Number(response.headers.get('content-length')) || null;
    let total = size ?? (encoding && encoding !== 'identity' ? null : length);
    if (!response.body) return new Uint8Array(await response.arrayBuffer());
    const parts = [];
    let loaded = 0;
    let shown = 0;
    for (const reader = response.body.getReader(); ;) {
      const { done, value } = await reader.read();
      if (done) break;
      parts.push(value);
      loaded += value.length;
      // A cross-origin response hides its encoding: a Content-Length it outgrows was compressed.
      if (total !== null && loaded > total && size === null) total = null;
      if (performance.now() - shown >= 100) {
        shown = performance.now();
        onProgress({ loaded, total });
      }
    }
    onProgress({ loaded, total: loaded });
    if (parts.length === 1) return parts[0];
    const bytes = new Uint8Array(loaded);
    let at = 0;
    for (const p of parts) {
      bytes.set(p, at);
      at += p.length;
    }
    return bytes;
  };
}

// The page's own files at boot (vm.json, the engine, the kernel): tried again for up to 2 minutes
// online (a server down, or a network error that's really CORS refusing a URL, fails after that),
// for as long as the browser is offline.
export const BOOT_PATIENCE_MS = 120_000;

// The status line's words for waiting() `w`, what matters first (a phone shows two lines): "waiting
// for network · 25 s · chunk 12: Failed to fetch · 3 fetches, try 4" (a chunk's hash left out).
export function waitText(w, now = Date.now()) {
  const s = Math.round((now - w.since) / 1000);
  const ago = s < 60 ? `${s} s` : `${Math.floor(s / 60)} min ${s % 60} s`;
  return `waiting for network${w.offline ? ' (the browser is offline)' : ''} · ${ago} · ${w.error.replace(/ \([0-9a-f]{16,}\)/, '')}` +
    ` · ${w.count > 1 ? `${w.count} fetches, ` : ''}try ${w.tries + 1}`;
}
