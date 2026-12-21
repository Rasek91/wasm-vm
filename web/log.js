// The page's event log: what happened to the network (Wisp, the fetch network, Tailscale: connects,
// disconnects, refusals, logins) and the machine (its boot's milestones), for the page to show as
// an event log. On the main thread only (the workers' news reaches it as messages).
//
// - logEvent(source, level, text): source e.g. 'wisp', 'tailscale', 'fetch', 'boot'; level 'info',
//   'warn' or 'error'. The entry ({ t: Date.now(), source, level, text }) goes to the console too
//   and to a `vm-log` event on window (`detail`: the entry).
// - logEntries(): the last 500 entries, oldest first (also window.vmLog()).
// Secrets stay out: callers log no tokens nor keys (net.js masks a token in a URL).

const MAX_ENTRIES = 500;
const entries = [];

export function logEvent(source, level, text) {
  const entry = { t: Date.now(), source, level, text };
  entries.push(entry);
  if (entries.length > MAX_ENTRIES) entries.splice(0, entries.length - MAX_ENTRIES);
  const line = `${source}: ${text}`;
  if (level === 'error') console.error(line);
  else if (level === 'warn') console.warn(line);
  else console.info(line);
  globalThis.dispatchEvent?.(new CustomEvent('vm-log', { detail: entry }));
  return entry;
}

export function logEntries() {
  return entries.slice();
}

if (typeof window !== 'undefined') window.vmLog = logEntries;
