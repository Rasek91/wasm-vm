// Check mode's inputs from outside the machine (vCPU 0's worker): terminal input, the Wisp
// server's messages and the display's input events arrive whenever the host has them. In check
// mode the worker hands them to the guest only at the start of a slice, and logs each with the
// guest's instruction count there (InputLog, recording). A run given that log (?replay=<url>, the
// page's window.vmInputLog(), its "Save log" and "Replay log" buttons) hands the same inputs to the
// guest at the same instruction counts instead of the live ones, which it drops, so it replays
// exactly, network traffic included.
//
// A log: { version: 2, entries: [{ insns, type, ... }] } in the order delivered, with the worker
// messages' own fields ('input': bytes; 'net-open': protocol; 'net-message': bytes; 'net-close';
// 'display-input': device, events; 'display-resize': width, height; 'display-reconnect';
// 'power-button'); bytes as base64 strings.
// With the fetch network, also `fetchCa`: the CA certificate the page put into the initramfs (it
// is part of what the guest reads, so a replay needs the same one). A run resumed from a check mode
// snapshot logs from there, and `resumed` is the snapshot's id: the log replays onto it (only).
// `output` is the PL011 output the recorded run had printed when the log was taken, and
// `outputAt` where it was printed: [end, insns] pairs, the output's length after each piece and
// the instruction count it came at. A replay compares its output with it as it goes
// (OutputCompare) and stops at the first difference, saying where it is.
//
// Version 1 logs (before #89) were recorded when the slices of check mode ended wherever the JIT
// stopped and the guest's clock was rounded at every slice: their instruction counts don't come
// again, so they are refused (decodeLog) rather than replayed into a divergence.

const VERSION = 2;

export class InputLog {
  // deliver(entry): hands an input to the guest. replay: a log's entries (decodeLog), or null to
  // record.
  constructor(deliver, replay = null) {
    Object.assign(this, { deliver, replay });
    this.pending = [];
    this.next = 0; // replaying: the next entry
    this.dropped = 0; // replaying: live inputs dropped
  }

  get replaying() {
    return this.replay !== null;
  }

  // An input from outside: kept for the next slice (recording) or dropped (replaying).
  add(message) {
    if (this.replaying) {
      this.dropped++;
      return;
    }
    this.pending.push(message);
  }

  // At the start of a slice, at instruction count `insns`: delivers the inputs due and returns
  // the log entries this made (recording). Replaying, throws if the run went past an entry's
  // count without stopping there (it isn't the recorded run).
  due(insns) {
    if (this.replaying) {
      const entries = this.replay;
      for (; this.next < entries.length && entries[this.next].insns <= insns; this.next++) {
        const e = entries[this.next];
        if (e.insns < insns) {
          throw new Error(`replay: input ${this.next} (${e.type}) is due at instruction ${e.insns}, but the run is at ${insns}: not the recorded run`);
        }
        this.deliver(e);
      }
      return [];
    }
    if (this.pending.length === 0) return [];
    const made = this.pending.map((m) => ({ ...m, insns }));
    this.pending = [];
    for (const e of made) this.deliver(e);
    return made;
  }

  // Replaying: entries not delivered yet.
  get left() {
    return this.replaying ? this.replay.length - this.next : 0;
  }
}

// A log's entries as JSON-able data, and `extra` fields (fetchCa).
export function encodeLog(entries, extra = {}) {
  return {
    ...extra,
    version: VERSION,
    entries: entries.map(({ bytes, ...rest }) => (bytes === undefined ? rest : { ...rest, bytes: base64(new Uint8Array(bytes)) })),
  };
}

// The entries of a log (encodeLog's), with their bytes as Uint8Arrays; throws if it isn't one.
export function decodeLog(log) {
  if (log?.version === 1) {
    throw new Error('an input log of version 1: recorded before check mode\'s instruction counts became independent of the JIT (#89), ' +
      'so it doesn\'t replay on this engine; record the run again');
  }
  if (log?.version !== VERSION || !Array.isArray(log.entries)) {
    throw new Error(Number.isInteger(log?.version) && Array.isArray(log?.entries) ? `an input log of version ${log.version}: this page reads version ${VERSION}` : 'not an input log');
  }
  if (log.output !== undefined && !(typeof log.output === 'string' && Array.isArray(log.outputAt))) throw new Error('the input log\'s output is damaged');
  let last = 0;
  return log.entries.map((e, i) => {
    if (!(Number.isSafeInteger(e.insns) && e.insns >= last && typeof e.type === 'string')) throw new Error(`input log entry ${i} is damaged`);
    last = e.insns;
    return e.bytes === undefined ? e : { ...e, bytes: unbase64(e.bytes) };
  });
}

// A replay's output against the recording's (`log.output`, `log.outputAt`): `add` takes the
// replay's output as it grows (with the instruction count of its new piece) and returns the
// first difference once there is one: the character, the recorded and the replayed text from
// there, and the instruction counts each printed it at; null while they agree.
export class OutputCompare {
  constructor(log) {
    this.recorded = log.output ?? null;
    this.at = log.outputAt ?? [];
    this.checked = 0; // characters compared
    this.diff = null;
  }

  // The instruction count at which the recording printed character i (null: it didn't).
  recordedInsns(i) {
    let lo = 0;
    let hi = this.at.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (this.at[mid][0] > i) hi = mid;
      else lo = mid + 1;
    }
    return this.at[lo]?.[1] ?? null;
  }

  // The replay's output is now `output`, its characters from `from` on printed at `insns`.
  add(output, from, insns) {
    if (this.recorded === null || this.diff) return this.diff;
    const end = Math.min(output.length, this.recorded.length);
    for (let i = Math.min(this.checked, from); i < end; i++) {
      const recordedInsns = this.recordedInsns(i);
      const replayedInsns = i >= from ? insns : null;
      if (output[i] !== this.recorded[i] || (replayedInsns !== null && replayedInsns !== recordedInsns)) {
        this.diff = { at: i, recordedInsns, replayedInsns, recorded: this.recorded.slice(i, i + 80), replayed: output.slice(i, i + 80),
          before: output.slice(Math.max(0, i - 80), i) };
        return this.diff;
      }
    }
    this.checked = Math.max(this.checked, end);
    return null;
  }

  // Whether the replay has printed all of the recorded output, the same.
  get complete() {
    return this.recorded !== null && !this.diff && this.checked >= this.recorded.length;
  }
}

// Logs loaded from a file ("Replay log") wait in OPFS for the page that replays them
// (?replay=opfs:<name>): a page can't hand a file to the next one. The latest few are kept.
// (No guest gets this directory: opfs.js SITE_DIRS.)
const STORED = 'replay-logs';
const KEEP_STORED = 4;

async function storedDir(create) {
  return (await navigator.storage.getDirectory()).getDirectoryHandle(STORED, { create });
}

// Stores log `text` (checked: decodeLog) and returns its name for ?replay=opfs:<name>.
export async function storeLog(text) {
  const log = JSON.parse(text);
  decodeLog(log);
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)));
  const name = `${Date.now()}-${[...digest.slice(0, 8)].map((b) => b.toString(16).padStart(2, '0')).join('')}.json`;
  const dir = await storedDir(true);
  const w = await (await dir.getFileHandle(name, { create: true })).createWritable();
  await w.write(text);
  await w.close();
  const names = [];
  for await (const [n, h] of dir.entries()) if (h.kind === 'file') names.push(n);
  names.sort((a, b) => parseInt(b, 10) - parseInt(a, 10));
  for (const n of names.slice(KEEP_STORED)) await dir.removeEntry(n).catch(() => {});
  return { name, log };
}

// The log stored as `name` (storeLog's), parsed.
export async function loadStoredLog(name) {
  if (!/^[\w.-]+$/.test(name)) throw new Error(`?replay=opfs:${name}: not a stored log's name`);
  try {
    return JSON.parse(await (await (await (await storedDir(false)).getFileHandle(name)).getFile()).text());
  } catch (e) {
    throw new Error(`?replay=opfs:${name}: ${e.name === 'NotFoundError' ? 'no such stored log (only the latest few are kept): load the file again' : e.message}`);
  }
}

// A difference (OutputCompare's) for the status line.
export function describeDiff(d) {
  const count = (n) => (n === null ? '?' : n.toLocaleString('en-US'));
  return `the output differs from the recording at character ${d.at.toLocaleString('en-US')} ` +
    `(recorded at instruction ${count(d.recordedInsns)}, replayed at ${count(d.replayedInsns)}) after ${JSON.stringify(d.before.slice(-40))}: ` +
    `recorded ${JSON.stringify(d.recorded.slice(0, 40))}, replayed ${JSON.stringify(d.replayed.slice(0, 40))}`;
}

function base64(bytes) {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

function unbase64(text) {
  const s = atob(text);
  const bytes = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i);
  return bytes;
}
