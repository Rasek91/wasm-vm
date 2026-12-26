// Automatic snapshots (web/autosnap.js) with a clock of the test's own: when one is taken and why not, and which ones
// go. Part of `zig build test`:
//   node test/node/autosnap.mjs
import assert from 'node:assert/strict';
import { Schedule, lastOf, lookAfter, pauseText, roomFor, scheduleOf, scheduled, surplus } from '../../web/autosnap.js';
import { titleOf } from '../../web/snapinfo.js';

const MINUTE = 60_000;

// A machine looked at once a minute: `run(minutes, what)` with `what` a minute does: { writes, output, busy (a share of
// one of its two vCPUs' time), ...look()'s }; gives the minutes at which one was taken.
function machine({ every = 'hour', keep = 3, last = 0, at = 1e12 } = {}) {
  const m = { time: at, facts: { writes: 0, output: 0, cpus: [{ wallMs: 0, idleMs: 0 }, { wallMs: 0, idleMs: 0 }] }, record: { autoSnapshots: scheduled(every, keep, at) }, whys: [] };
  m.schedule = new Schedule({ last, now: () => m.time });
  m.copy = () => structuredClone(m.facts);
  m.run = (minutes, { writes = 0, output = 0, busy = 0.01, ...now } = {}) => {
    const taken = [];
    for (let i = 0; i < minutes; i++) {
      m.time += MINUTE;
      m.facts.writes += writes;
      m.facts.output += output;
      for (const [k, c] of m.facts.cpus.entries()) {
        c.wallMs += MINUTE;
        c.idleMs += MINUTE * (1 - (k === 0 ? busy : 0.01));
      }
      const why = m.schedule.look(scheduleOf(m.record), { facts: m.copy(), ...now });
      m.whys.push(why);
      if (why === '') {
        m.schedule.mark(m.copy());
        m.schedule.taken(m.time);
        taken.push((m.time - at) / MINUTE);
      }
    }
    return taken;
  };
  m.why = () => m.whys.at(-1);
  return m;
}

// Off unless it was chosen, whatever a record says.
{
  for (const autoSnapshots of [undefined, null, {}, { every: '' }, { every: 'toString' }, { every: 5 }, 'hour']) assert.equal(scheduleOf({ autoSnapshots }), null);
  assert.equal(scheduleOf(null), null);
  assert.equal(scheduled('', 3), null);
  assert.deepEqual(scheduleOf({ autoSnapshots: { every: 'day', keep: 0, since: 'x' } }), { every: 'day', ms: 1440 * MINUTE, keep: 3, since: 0 });
  assert.deepEqual(scheduleOf({ autoSnapshots: scheduled('30m', 5, 7) }), { every: '30m', ms: 30 * MINUTE, keep: 5, since: 7 });
  const m = machine();
  m.record = {};
  assert.deepEqual([m.run(200, { writes: 1 }), m.why(), m.schedule.why], [[], 'off', '']);
  assert.deepEqual([lookAfter(60 * MINUTE), lookAfter(2000)], [MINUTE, 500]);
}

// Each of the choices, on a machine that always does something.
for (const [every, minutes] of [['30m', 30], ['hour', 60], ['day', 1440]]) assert.deepEqual(machine({ every }).run(3 * minutes, { writes: 1 }), [minutes, 2 * minutes, 3 * minutes]);

// None while nothing changed; then not at once, but once there's something in it.
{
  const m = machine();
  assert.deepEqual(m.run(300), []);
  assert.equal(m.why(), 'nothing changed since the last snapshot');
  assert.equal(m.schedule.why, m.why());
  // (A write, a line in the terminal, or some work is something, and stays so: idle from then on, there's one, once.)
  for (const what of [{ writes: 1 }, { output: 1 }, { busy: 0.4 }]) {
    const from = m.whys.length;
    assert.deepEqual(m.run(1, what), []);
    assert.equal(m.why(), 'the machine only just went on');
    assert.deepEqual(m.run(200), [from + 11]);
  }
  // Any other snapshot has it already.
  m.run(1, { writes: 1 });
  m.schedule.mark(m.copy());
  assert.deepEqual(m.run(200), []);
}

// Not while there can't be one, the machine is busy, or room is short; soon after.
{
  const m = machine();
  assert.deepEqual(m.run(100, { writes: 1, blocked: 'the machine isn\'t running' }), []);
  assert.equal(m.schedule.why, 'the machine isn\'t running');
  assert.deepEqual(m.run(20, { writes: 1, busy: 0.9 }), []);
  assert.equal(m.schedule.why, 'the machine is busy');
  assert.deepEqual(m.run(20, { writes: 1, free: 199, needs: 100 }), []);
  assert.match(m.schedule.why, /too little room/);
  assert.deepEqual(m.run(20, { writes: 1, free: 200, needs: 100 }), [141]);
  assert.equal(m.schedule.why, '');
  // One that failed: said, and not again every minute.
  m.run(40, { writes: 1 });
  m.schedule.failed(scheduleOf(m.record), 'the browser\'s storage is full');
  assert.equal(m.schedule.why, 'the browser\'s storage is full');
  assert.deepEqual(m.run(30, { writes: 1 }), [210]);
}

// Over reloads it goes by the last snapshot, not by the page; a machine used for a while each day has one each day. A
// machine started again counts from zero. And a clock that was in the future doesn't end it.
{
  const at = 1e12;
  assert.deepEqual(machine({ every: 'day', at, last: at - 1430 * MINUTE }).run(30, { writes: 1 }), []); // (chosen just now)
  const m = machine({ every: 'day', at, last: at - 1430 * MINUTE });
  m.record.autoSnapshots.since = 0;
  assert.deepEqual(m.run(30, { writes: 1 }), [12]); // (ten minutes after it was seen to change)
  m.facts = { writes: 0, output: 0, cpus: m.facts.cpus.map(() => ({ wallMs: 0, idleMs: 0 })) };
  assert.deepEqual(m.run(1440, { writes: 1 }), [1452]);
  const late = machine({ last: at + 1e9, at });
  assert.deepEqual(late.run(60, { writes: 1 }), [60]);
}

// What counts as the last one, and as the room one needs.
{
  const list = [{ id: 'i', created: 9, imported: {}, bytes: 1 }, { id: 'h', created: 8, auto: true, bytes: 50 }, { id: 's', created: 7, suspended: true, bytes: 60 },
    { id: 'c', created: 6, check: true, bytes: 70 }, { id: 'd', created: 5, disksOnly: true, bytes: 4 }, { id: 'p', created: 4, periodic: true, bytes: 80, saveMs: 412 }];
  assert.deepEqual([lastOf(list), lastOf(list.slice(5)), lastOf([])], [5, 4, 0]);
  assert.deepEqual([roomFor(list, 400), roomFor([], 400)], [50, 100]);
  assert.equal(pauseText(list, 1, 2), 'The last snapshot paused it for 0.4 s.');
  assert.equal(pauseText([{ saveMs: 49_300 }], 3, 2), 'The last snapshot paused it for 49 s. With this much RAM it can take a minute or more.');
  assert.equal(pauseText([], 1, 2), '');
}

// The oldest go, but only automatic ones that are nobody's: no name, no note, not from a file.
{
  const p = (id, created, more = {}) => ({ id, created, periodic: true, ...more });
  const list = [p('a', 1), p('b', 2), { id: 'mine', created: 0 }, p('d', 5), p('c', 4), p('named', 0, { name: 'x' }), p('noted', 0, { note: 'x' }),
    p('file', 0, { imported: {} }), { id: 'hidden', created: 0, auto: true }];
  assert.deepEqual(surplus(list, 3).map((m) => m.id), ['a']);
  assert.deepEqual(surplus(list, 1).map((m) => m.id), ['c', 'b', 'a']);
  assert.deepEqual(surplus(list, 1, ['b']).map((m) => m.id), ['c', 'a']);
  assert.deepEqual(surplus(list, 4), []);
  assert.match(titleOf(list[0]), /^Automatic, /);
}

console.log('ok: automatic snapshots');
