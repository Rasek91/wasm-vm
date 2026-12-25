// The reasons a machine is paused for (web/pause.js): the visitor, a hidden page, a full storage and
// Suspend, in any order and together. Part of `zig build test`:
//   node test/node/pause.mjs
import assert from 'node:assert/strict';
import { Pauses } from '../../web/pause.js';

// A page with a clock of its own and a worker, which stands still as long as it has a reason (worker.js).
function machine() {
  const m = { time: 1000, started: true, held: [], stops: 0, worker: new Set(), sent: [] };
  m.pauses = new Pauses({
    now: () => m.time,
    running: () => m.started,
    send: (type, reason) => {
      m.sent.push(`${type} ${reason}`);
      if (type === 'pause') m.worker.add(reason);
      else m.worker.delete(reason);
    },
    paused: () => m.stops++,
    goesOn: (ms) => {
      assert.ok(m.worker.size > 0, 'the clock is held before the vCPUs go on');
      m.held.push(ms);
    },
  });
  m.runs = () => m.worker.size === 0;
  return m;
}

// One reason: the guest's clock is held for the whole time.
{
  const m = machine();
  assert.equal(m.pauses.set('user', true), 0);
  assert.deepEqual([m.runs(), m.pauses.has('user'), m.stops], [false, true, 1]);
  m.time += 500;
  assert.equal(m.pauses.set('user', false), 500);
  assert.deepEqual([m.runs(), m.held, m.stops], [true, [500], 1]);
  // Again, and what doesn't change anything sends nothing.
  assert.equal(m.pauses.set('user', false), 0);
  m.pauses.set('user', true);
  m.pauses.set('user', true);
  assert.deepEqual(m.sent, ['pause user', 'resume user', 'pause user']);
}

// Paused by the visitor and by a hidden tab, whichever comes and goes first: it goes on once, after
// both, and its clock is held from the first to the last.
for (const [first, second] of [['user', 'hidden'], ['hidden', 'user']]) {
  for (const ends of [[first, second], [second, first]]) {
    const m = machine();
    m.pauses.set(first, true);
    m.time += 10;
    m.pauses.set(second, true);
    m.time += 100;
    assert.equal(m.pauses.set(ends[0], false), 0);
    assert.deepEqual([m.runs(), m.held, m.pauses.reasons], [false, [], [ends[1]]]);
    m.time += 1000;
    assert.equal(m.pauses.set(ends[1], false), 1110);
    assert.deepEqual([m.runs(), m.held, m.stops, m.pauses.reasons], [true, [1110], 1, []]);
  }
}

// Paused by the visitor, the tab hidden and shown again and again: it stays paused.
{
  const m = machine();
  m.pauses.set('user', true);
  for (let k = 0; k < 3; k++) {
    m.time += 10;
    m.pauses.set('hidden', true);
    m.time += 10;
    m.pauses.set('hidden', false);
    assert.equal(m.runs(), false);
  }
  assert.equal(m.pauses.set('user', false), 60);
  assert.equal(m.runs(), true);
}

// A page that was hidden before the vCPUs started has no clock to hold.
{
  const m = machine();
  m.started = false;
  m.pauses.set('hidden', true);
  m.time += 100;
  m.started = true;
  assert.equal(m.pauses.set('hidden', false), 0);
  assert.deepEqual([m.runs(), m.held], [true, [0]]);
}

// The machine stops while it's paused (Suspend, or Force off): the next one in this tab runs, but
// not in a hidden one, and nothing holds its clock for the time before it.
{
  const m = machine();
  m.pauses.set('user', true);
  m.pauses.set('suspend', true);
  m.pauses.set('disk', true);
  m.pauses.set('hidden', true);
  m.time += 100;
  m.pauses.stopped();
  assert.deepEqual(m.pauses.reasons, ['hidden']);
  assert.equal(m.pauses.set('hidden', false), 0);
  assert.deepEqual([m.held, m.pauses.reasons], [[0], []]);
  m.pauses.set('user', true);
  m.time += 7;
  assert.equal(m.pauses.set('user', false), 7);
}
console.log('pause: ok');
