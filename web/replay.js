// Check mode's inputs from outside the machine (vCPU 0's worker): terminal input, the Wisp
// server's messages and the display's input events arrive whenever the host has them. In check
// mode the worker hands them to the guest only at the start of a slice, and logs each with the
// guest's instruction count there (InputLog, recording). A run given that log (?replay=<url>, the
// page's window.vmInputLog()) hands the same inputs to the guest at the same instruction counts
// instead of the live ones, which it drops, so it replays exactly, network traffic included.
//
// A log: { version: 1, entries: [{ insns, type, ... }] } in the order delivered, with the worker
// messages' own fields ('input': bytes; 'net-open': protocol; 'net-message': bytes; 'net-close';
// 'display-input': device, events; 'display-resize': width, height; 'display-reconnect'); bytes as
// base64 strings.
// With the fetch network, also `fetchCa`: the CA certificate the page put into the initramfs (it
// is part of what the guest reads, so a replay needs the same one). A run resumed from a check mode
// snapshot logs from there, and `resumed` is the snapshot's id: the log replays onto it (only).
//

const VERSION = 1;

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
  if (log?.version !== VERSION || !Array.isArray(log.entries)) throw new Error('not an input log of this version');
  let last = 0;
  return log.entries.map((e, i) => {
    if (!(Number.isSafeInteger(e.insns) && e.insns >= last && typeof e.type === 'string')) throw new Error(`input log entry ${i} is damaged`);
    last = e.insns;
    return e.bytes === undefined ? e : { ...e, bytes: unbase64(e.bytes) };
  });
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
