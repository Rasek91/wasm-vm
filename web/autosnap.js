// Automatic snapshots of a running machine, every so often (main.js takes them): off, or as the VM's record
// (vms.js `autoSnapshots`) says. Their meta.json has `periodic: true`; the oldest go when there are more
// than wanted, and one that got a name or a note is the visitor's from then on (snapshot.js labelSnapshot). They
// aren't the machine's state, as the one of a hidden tab is (`auto`): nothing resumes them by itself.
//
// When one is due (so long after the last snapshot, also over reloads), it's taken at the next look at which
//   - the machine runs, in a page that keeps its disk writes,
//   - something changed since the last snapshot of any kind, or since the start, and some time went by with it
//     changing: an idle machine's snapshots would only push the useful ones out,
//   - no vCPU was busy for most of the time since the look before: a snapshot pauses them all,
//   - twice the room it needs is free.
const MINUTE = 60_000;
export const EVERY = { '30m': { ms: 30 * MINUTE, text: 'Every 30 minutes' }, hour: { ms: 60 * MINUTE, text: 'Every hour' }, day: { ms: 24 * 60 * MINUTE, text: 'Every day' } };
export const KEEP = [1, 3, 5, 10];
const LOOK_MS = MINUTE;
const SETTLE_MS = 10 * MINUTE; // so long after the first change, at most
const BUSY = 0.5; // of the time
const WORKS = 0.05; // ... less than this is an idle guest's timers

// VM `vm`'s schedule: { every, ms, keep, since }, null if it's off (or is anything else).
export function scheduleOf(vm) {
  const { every, keep, since } = vm?.autoSnapshots ?? {};
  if (!Object.hasOwn(EVERY, `${every}`)) return null;
  return { every, ms: EVERY[every].ms, keep: Number.isInteger(keep) && keep >= 1 && keep <= 100 ? keep : 3, since: Number.isFinite(since) ? since : 0 };
}

// What the record has for a choice: every so often ('' is off), keeping so many.
export const scheduled = (every, keep, now = Date.now()) => (every ? { every, keep, since: now } : null);

export const isAutomatic = (m) => !!m.periodic && !m.name && !m.note && !m.imported && !m.check;

// Those of `list` that are too many, the oldest, but not those in `busy` (ids).
export const surplus = (list, keep, busy = []) => list.filter(isAutomatic).sort((a, b) => b.created - a.created).slice(keep).filter((m) => !busy.includes(m.id));

// When the last snapshot of `list` that stays was taken, 0 if there's none. (The visitor's own count too: an automatic
// one right after it would be of no use, and an automatic one that got a name is the visitor's.)
export const lastOf = (list) => list.reduce((last, m) => (m.auto || m.suspended || m.imported || m.check ? last : Math.max(last, m.created)), 0);

// How much one needs, from the last of the machine in `list`, or a quarter of its RAM (bytes).
export const roomFor = (list, ram) => list.find((m) => !m.disksOnly && !m.imported && m.bytes > 0)?.bytes ?? ram / 4;

// How long until the next look, taking one every `ms`.
export const lookAfter = (ms) => Math.min(LOOK_MS, ms / 4);

// How busy the vCPUs were between two counts of `cpus` ({ wallMs, idleMs } each, since the machine's start): a
// share of the time each. (Counters that went back: it was started again.)
const busyShares = (from, to) => to.map((c, k) => {
  const old = from[k]?.wallMs <= c.wallMs ? from[k] : { wallMs: 0, idleMs: 0 };
  const wall = c.wallMs - old.wallMs;
  return wall > 0 ? 1 - (c.idleMs - old.idleMs) / wall : 0;
});

// `facts` below: { writes (to the disks), output (the terminal's length), cpus }.
export class Schedule {
  // `last`: when the last snapshot was taken (0: never). `now()`: the clock.
  constructor({ last = 0, now = Date.now } = {}) {
    // `changed`: when the machine was first seen to do something since the last snapshot; `before`: the facts at the
    // last look; `notBefore`: not again until then; `why`: why there is none though one is due, for the visitor.
    Object.assign(this, { last, now, changed: null, before: null, notBefore: 0, why: '' });
  }

  // Whether to take one now, for schedule `s` (null: off): '' or why not. `blocked`: why there can't be one now, else
  // ''; `free`: the room left (null: unknown), `needs`: what one takes.
  look(s, { facts, blocked = '', free = null, needs = 0 }) {
    const now = this.now();
    const before = this.before ?? facts;
    this.before = facts;
    const busy = busyShares(before.cpus, facts.cpus);
    const worked = busy.reduce((sum, x) => sum + x, 0) / Math.max(busy.length, 1);
    if (facts.writes !== before.writes || facts.output !== before.output || worked > WORKS) this.changed ??= now;
    this.why = '';
    if (!s) return 'off';
    // (A time in the future is of a clock that was wrong.)
    const last = Math.max(...[this.last, s.since].map((t) => (t <= now ? t : 0)));
    if (now < last + s.ms) return 'not due';
    this.why = blocked || (this.changed === null ? 'nothing changed since the last snapshot' :
      now < Math.max(this.changed + Math.min(s.ms / 3, SETTLE_MS), this.notBefore) ? 'the machine only just went on' :
      Math.max(0, ...busy) > BUSY ? 'the machine is busy' :
      free !== null && free < 2 * needs ? 'too little room is left in the browser\'s storage' : '');
    return this.why;
  }

  // A snapshot of the machine was taken: any one.
  mark(facts) {
    Object.assign(this, { changed: null, before: facts });
  }

  // ... an automatic one, at `created`.
  taken(created) {
    Object.assign(this, { last: created, why: '' });
  }

  // One failed: not at once again.
  failed(s, message) {
    Object.assign(this, { why: message, notBefore: this.now() + Math.min(s.ms / 3, SETTLE_MS) });
  }
}

// What the visitor should know about how long a snapshot pauses the machine: how long the last one of `list` did, and
// with more RAM (bytes) than is copied aside at once (`aside`, snapshot.js copyBudget), that it can be long.
export function pauseText(list, ram, aside) {
  const ms = list.find((m) => !m.disksOnly && !m.imported && m.saveMs > 0)?.saveMs;
  const long = ram > aside ? 'With this much RAM it can take a minute or more.' : '';
  return [ms ? `The last snapshot paused it for ${ms < 950 ? `${Math.max(0.1, ms / 1000).toFixed(1)}` : Math.round(ms / 1000)} s.` : '', long].filter((x) => x).join(' ');
}
