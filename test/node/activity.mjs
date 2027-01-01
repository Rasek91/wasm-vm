// What the page makes of the machine's counters (web/activity.js): the rates, and the gaps where there
// are none (a hidden tab, a pause, a suspend, a restart, a counter that starts again); the lights.
// Part of `zig build test`:
//   node test/node/activity.mjs
import assert from 'node:assert/strict';
import { History, Light, axisEnd, bytesText, counters, lines, means, rateText, rates, words } from '../../web/activity.js';

// A page of a machine with two vCPUs: each second vCPU 0 is busy for `busy` ms, the disk reads and the
// network receives so many bytes. The workers' messages are `late` ms old.
function machine() {
  const m = { t: 5000, boot: 0, still: false, late: 0, history: new History(), up: 0 };
  const fresh = () => ({ cpus: [{ ms: 0, wallMs: 0 }, { ms: 0, wallMs: 0 }], disk: { readBytes: 0, writtenBytes: 0, inFlight: 0 },
    net: { engine: { bytesIn: 0, bytesOut: 0 } }, share: { readBytes: 0, writtenBytes: 0, requests: 0 }, display: { frames: 0 } });
  m.live = fresh();
  m.look = () => m.history.add(counters(m, m.t), m.t);
  m.works = ({ ms = 1000, busy = 0.5, read = 0, received = 0, frames = 0 }) => {
    m.t += ms;
    const wall = m.live.cpus[0].wallMs + ms;
    m.live = { cpus: [{ ms: m.live.cpus[0].ms + busy * ms, wallMs: wall }, { ms: m.live.cpus[1].ms, wallMs: wall }],
      disk: { ...m.live.disk, readBytes: m.live.disk.readBytes + read }, net: { engine: { bytesIn: 0, bytesOut: m.live.net.engine.bytesOut + received } },
      share: m.live.share, display: { frames: m.live.display.frames + frames } };
  };
  m.second = (work = {}) => {
    m.works(work);
    return m.look();
  };
  m.restarts = () => {
    m.boot++;
    m.live = fresh();
  };
  return m;
}
const close = (a, b) => assert.ok(Math.abs(a - b) < 1e-9, `${a} isn't ${b}`);
const gaps = (m) => m.history.points.map((p) => (p.gap ? '-' : 'x')).join('');

// Rates by the time between two samples, whatever that was.
{
  const m = machine();
  assert.equal(m.look(), null, 'one sample has no rate');
  const p = m.second({ read: 3e6, received: 1000, frames: 30 });
  close(p.cpu[0], 0.5);
  assert.deepEqual([p.cpu[1], p.disk, p.net, p.screen], [0, { read: 3e6, written: 0 }, { received: 1000, sent: 0 }, { frames: 30 }]);
  const q = m.second({ ms: 2000, read: 3e6 });
  close(q.disk.read, 1.5e6);
  assert.equal(gaps(m), 'xx');
}

// An idle vCPU's message is up to 250 ms old: its share is by its own clock, and never over 100 %.
{
  const at = (t, ms, wallMs) => ({ t, boot: 0, cpus: [{ ms, wallMs }] });
  close(rates(at(1000, 400, 800), at(2000, 1000, 2000)).cpu[0], 0.5);
  close(rates(at(1000, 0, 0), at(2000, 1200, 1200)).cpu[0], 1);
  assert.equal(rates(at(1000, 0, 0), at(2000, 1900, 2000)).cpu[0], 1);
  assert.equal(rates(at(1000, 400, 800), at(2000, 400, 800)).cpu[0], 0, 'no message: it sleeps');
  assert.equal(rates(at(1000, 1, 1), at(1000, 2, 2)), null);
}

// A hidden tab: with the machine paused, or going on in the background (?background=1), nobody looked.
// What it did meanwhile isn't a peak on the way back, and the line has a gap.
for (const ms of [500, 1500, 600_000 - 5000]) {
  const m = machine();
  m.look();
  m.second({ read: 1e6 });
  m.history.stop(m.t);
  m.works({ ms, read: 1e9 });
  assert.equal(m.look(), null);
  close(m.second({ read: 1e6 }).disk.read, 1e6);
  assert.equal(gaps(m), 'x-x', `hidden for ${ms} ms`);
}
// Also when the browser held the timers without saying so (a laptop that slept).
{
  const m = machine();
  m.look();
  m.second();
  assert.equal(m.second({ ms: 60_000, read: 1e9 }), null);
  m.second();
  assert.equal(gaps(m), 'x-x');
}

// A pause: no zeros while it lasts, and the vCPUs' clocks, which went on, don't count after it.
{
  const m = machine();
  m.look();
  m.second({ busy: 1 });
  m.still = true;
  for (let i = 0; i < 20; i++) assert.equal(m.look((m.t += 1000)), null);
  m.still = false;
  m.look(); // (the workers' last message is from before it)
  m.works({ busy: 1 });
  for (const c of m.live.cpus) c.wallMs += 20_000;
  close(m.look().cpu[0], 1000 / 1250);
  close(m.second({ busy: 1 }).cpu[0], 1);
  assert.equal(gaps(m), 'x-xx');
}

// Suspended, then resumed (in the same page or another: the counters start again), and a reboot: a new
// machine's counters have nothing to do with the old one's, not even when they're higher already.
for (const higher of [false, true]) {
  const m = machine();
  m.look();
  m.second({ read: 100 });
  m.restarts();
  m.t += 1000;
  if (higher) m.live.disk.readBytes = 1e9;
  assert.equal(m.look(), null);
  assert.equal(m.second({ read: 5 }).disk.read, 5);
  assert.equal(gaps(m), 'x-x');
}
// Off in between, and the page's last words about the old machine are still there as the new one starts.
{
  const m = machine();
  m.look();
  m.second({ read: 1e6 });
  m.second({ read: 1e6 });
  m.still = true;
  m.t += 1000;
  m.look();
  m.still = false;
  m.boot++;
  m.t += 1000;
  m.look();
  m.live = machine().live;
  const p = m.second({ read: 7 });
  assert.deepEqual([p.cpu, p.disk], [[null, null], null], 'lower counters: no rates, not negative ones');
  assert.equal(m.second({ read: 7 }).disk.read, 7);
}

// A counter that starts again (a CD ejected: the disks' sum is less) or comes later: only its line breaks.
{
  const m = machine();
  m.look();
  m.second({ read: 1e6 });
  m.live.disk = { readBytes: 10, writtenBytes: 0, inFlight: 0 };
  const p = m.second();
  assert.deepEqual([p.disk, p.net], [null, { received: 0, sent: 0 }]);
  m.live.disk = null;
  assert.equal(counters(m, m.t).disk, null);
  assert.equal(counters({ ...m, live: null }, m.t), null);
  assert.equal(counters({ ...m, still: true }, m.t), null);
}

// Ten minutes are kept, and 60 s of them cut out.
{
  const m = machine();
  for (let i = 0; i < 1000; i++) m.second();
  assert.ok(m.history.points.length <= 601 && m.history.points.length >= 600, String(m.history.points.length));
  assert.equal(m.history.since(m.t - 60_000).length, 61);
  m.history.stop(m.t);
  m.t += 700_000;
  m.look();
  assert.deepEqual(m.history.points, [], 'hidden for longer than that: nothing is left');
}

// The 10 minutes' graph: means of 5 s, which keep the gaps, and the rates only of the seconds that have one.
{
  const point = (t, read, cpu = 0) => ({ t, cpu: [cpu], disk: read === null ? null : { read, written: 0 }, net: null, share: null, screen: null });
  const points = [point(1000, 10, 1), point(2000, 20, 0), point(3000, null, 0.5), { t: 5000, gap: true }, point(61_000, 4), point(62_000, 6), point(65_000, 8)];
  const some = means(points, 5000);
  assert.deepEqual(some.map((p) => [p.t, p.gap ? 'gap' : p.disk.read]), [[3000, 15], [5000, 'gap'], [62_000, 5], [65_000, 8]]);
  close(some[0].cpu[0], 0.5);
  assert.equal(some[0].net, null);
  assert.deepEqual(lines(some, (p) => p.disk?.read, 5000).map((l) => l.map((p) => p.v)), [[15], [5, 8]]);
  // Time without points breaks a line too.
  assert.deepEqual(lines([point(0, 1), point(1000, 2), point(9000, 3)], (p) => p.disk?.read).map((l) => l.length), [2, 1]);
  assert.deepEqual(lines(points.slice(0, 3), (p) => p.net?.received), []);
}

// A light is lit for half a second at least, so many short accesses don't make it flash.
{
  const l = new Light(500);
  const on = [];
  for (let t = 0; t < 3000; t += 250) on.push(l.look(t === 250 || t === 750 || t === 2000, t) ? 1 : 0);
  assert.deepEqual(on, [0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 0, 0]);
}

// Axes, numbers and words.
assert.deepEqual([0, 9, 11, 20, 21, 51, 100, 3e6].map((n) => axisEnd(n, 10)), [10, 10, 20, 20, 50, 100, 100, 5e6]);
assert.deepEqual([0, 999, 999.7, 1500, 123_456, 999_900, 12.34e6, 2.5e9].map(bytesText), ['0 B', '999 B', '1 kB', '1.5 kB', '123 kB', '1 MB', '12.3 MB', '2.5 GB']);
assert.equal(rateText(1e6), '1 MB/s');
{
  const m = machine();
  m.look();
  m.works({ read: 2e6 });
  m.live.disk.inFlight = 1;
  const sample = counters(m, m.t);
  const point = m.look();
  assert.deepEqual(words({ sample, point, network: 'wisp', netState: 'connected' }), { cpu: 'CPU: vCPU 0 50 %, vCPU 1 0 %',
    disk: 'Disk: reading 2 MB/s, writing 0 B/s, waiting for 1 request', net: 'Network: idle · connected', share: 'Shared folder: idle' });
  const off = words({ sample: null, point: null, network: null, netState: '' });
  assert.deepEqual([off.disk, off.net], ['Disk: the machine isn\'t running', 'Network: none (Settings)']);
}
console.log('activity: ok');
