// What the machine is doing: the lights in the status line (CPU, disk, network, shared folder) and the
// "Performance" panel's graphs (main.js shows both). All of it comes from the counters that the
// workers' messages bring the page anyway (window.vmLive): nothing is measured for it.
//
// - counters(facts): the counters as one sample, or null while the machine stands still or is off.
// - rates(a, b): what happened a second from sample a to sample b, or null if the time between them
//   says nothing (gaps, below).
// - History: the rates of the last ten minutes, one point a second; means(points, step) has fewer.
// - Light: lit from the moment something happens, and long enough to be seen.
// - showActivity(...): the lights and the panel; window.vmActivity is for the tests.
//
// Gaps: one timer looks at the counters, and only while the page is visible. The time a tab was
// hidden, a pause, a suspend and a restart aren't "0 bytes a second", nor are they spread over the
// seconds around them: the graphs have no line there. A counter that is lower than before (it
// started again, or a disk was ejected) has no rate for that second either.
import { onTheme } from './ui.js';

const LIGHT_MS = 250; // how often the lights look
const SAMPLE_MS = 1000; // and the graphs
const GAP_MS = 3000; // samples further apart than this: nobody looked in between
const KEPT_MS = 600_000;
const IDLE_MS = 250; // worker.js IDLE_PROGRESS_MS: how old an idle vCPU's counters may be
const LIT_MS = 500; // at least this long, so at most 2 flashes a second
const CPU_LIT = 0.1; // the CPU's light: a vCPU this busy (a guest at its prompt isn't)
const SPANS = { '60 s': { ms: 60_000, step: SAMPLE_MS }, '10 min': { ms: KEPT_MS, step: 5000 } };

// `live`: window.vmLive; `boot`: which start of the machine this is; `still`: it's paused or off.
export function counters({ live, boot, still }, t) {
  if (still || !live?.cpus) return null;
  const { cpus, disk, net, share, display } = live;
  const card = net?.engine;
  return {
    t,
    boot,
    cpus: cpus.map(({ ms, wallMs }) => ({ ms, wallMs })),
    // (The card counts as the network sees it: `bytesIn` comes from the guest.)
    disk: disk ? { read: disk.readBytes, written: disk.writtenBytes } : null,
    net: card ? { received: card.bytesOut, sent: card.bytesIn } : null,
    share: share ? { read: share.readBytes, written: share.writtenBytes, requests: share.requests } : null,
    screen: display ? { frames: display.frames } : null,
    waiting: disk?.inFlight ?? 0,
  };
}

const GROUPS = ['disk', 'net', 'share', 'screen'];

// How much each counter of a group grew, or null: there's none, or one started again.
function grown(a, b) {
  if (!a || !b) return null;
  const d = Object.fromEntries(Object.keys(b).map((k) => [k, b[k] - a[k]]));
  return Object.values(d).every((v) => v >= 0) ? d : null;
}

// { t, cpu: [0 to 1 for each vCPU], disk: { read, written } a second, ... }; null for a group without a rate.
export function rates(a, b) {
  const ms = a && b ? b.t - a.t : 0;
  if (ms <= 0 || ms > GAP_MS || a.boot !== b.boot) return null;
  const cpu = b.cpus.map((c, i) => {
    const d = grown(a.cpus[i], c);
    if (!d) return null;
    // By the vCPU's own clock, as its last message may be a little old. (After a pause that clock
    // has the pause in it, which nobody has to see: no longer than the page's time.)
    return d.wallMs > 0 ? Math.min(1, d.ms / Math.min(d.wallMs, ms + IDLE_MS)) : 0;
  });
  const point = { t: b.t, cpu };
  for (const g of GROUPS) {
    const d = grown(a[g], b[g]);
    point[g] = d && Object.fromEntries(Object.entries(d).map(([k, v]) => [k, (1000 * v) / ms]));
  }
  return point;
}

// The points of the last `kept` ms, oldest first; { t, gap: true } where the line breaks.
export class History {
  points = [];
  #last = null;

  constructor(kept = KEPT_MS) {
    this.kept = kept;
  }

  // The next sample (null: the machine stands still); returns its point, if there's one.
  add(sample, t = sample.t) {
    const point = rates(this.#last, sample);
    if (point) this.points.push(point);
    else this.#gap(t);
    this.#last = sample;
    const old = this.points.findIndex((p) => p.t >= t - this.kept);
    this.points.splice(0, old < 0 ? this.points.length : old);
    return point;
  }

  // Nobody looks from now on.
  stop(t) {
    this.#last = null;
    this.#gap(t);
  }

  #gap(t) {
    if (this.points.length > 0 && !this.points.at(-1).gap) this.points.push({ t, gap: true });
  }

  since(t) {
    return this.points.filter((p) => p.t >= t);
  }
}

// One point for every `step` ms: the mean of each rate (of those there are), at the time of the last
// of them. A step with a gap in it starts a new line.
export function means(points, step) {
  const out = [];
  const mean = (all) => {
    const there = all.filter((v) => v !== null && v !== undefined);
    return there.length > 0 ? there.reduce((a, b) => a + b, 0) / there.length : null;
  };
  for (let i = 0; i < points.length;) {
    const n = Math.floor(points[i].t / step);
    const all = [];
    for (; i < points.length && Math.floor(points[i].t / step) === n; i++) all.push(points[i]);
    const there = all.filter((p) => !p.gap);
    if (there.length < all.length) out.push({ t: all[0].t, gap: true });
    if (there.length === 0) continue;
    const point = { t: there.at(-1).t, cpu: there[0].cpu.map((_, k) => mean(there.map((p) => p.cpu[k]))) };
    for (const g of GROUPS) {
      const some = there.map((p) => p[g]).filter((v) => v);
      point[g] = some.length > 0 ? Object.fromEntries(Object.keys(some[0]).map((k) => [k, mean(some.map((v) => v[k]))])) : null;
    }
    out.push(point);
  }
  return out;
}

// The lines to draw: runs of { t, v } without a gap between them.
export function lines(points, value, step = SAMPLE_MS) {
  const out = [];
  let line = null;
  for (const p of points) {
    const v = p.gap ? null : value(p);
    if (v === null || v === undefined) {
      line = null;
      continue;
    }
    if (!line || p.t - line.at(-1).t > Math.max(GAP_MS, 1.5 * step)) out.push((line = []));
    line.push({ t: p.t, v });
  }
  return out;
}

// The end of an axis that has room for `max`: 1, 2 or 5 times a power of ten, at least `least`.
export function axisEnd(max, least) {
  if (max <= least) return least;
  const ten = 10 ** Math.floor(Math.log10(max));
  return [1, 2, 5, 10].map((n) => n * ten).find((n) => n >= max * (1 - 1e-9));
}

const digits = (n) => (n < 99.95 ? n.toFixed(1).replace(/\.0$/, '') : String(Math.round(n)));
export const bytesText = (n) => (n < 999.5 ? `${Math.round(n)} B` : n < 999.5e3 ? `${digits(n / 1e3)} kB` : n < 999.5e6 ? `${digits(n / 1e6)} MB` : `${digits(n / 1e9)} GB`);
export const rateText = (n) => `${bytesText(n)}/s`;
export const shareText = (n) => `${Math.round(100 * n)} %`;
const framesText = (n) => String(Math.round(n));

export class Light {
  #until = -Infinity;

  constructor(hold = LIT_MS) {
    this.hold = hold;
  }

  look(active, t) {
    if (active) this.#until = t + this.hold;
    return t < this.#until;
  }
}

// What a light stands for, in words (its tooltip, and the button's description for a screen reader).
export function words({ sample, point, network, netState }) {
  const off = sample ? null : 'the machine isn\'t running';
  const pair = (r, [a, x], [b, y]) => (r && r[x] + r[y] >= 1 ? `${a} ${rateText(r[x])}, ${b} ${rateText(r[y])}` : r?.requests > 0 ? 'in use' : 'idle');
  const waiting = sample?.waiting ? `, waiting for ${sample.waiting} request${sample.waiting === 1 ? '' : 's'}` : '';
  return {
    cpu: `CPU: ${off ?? (point ? point.cpu.map((c, i) => `vCPU ${i} ${c === null ? '–' : shareText(c)}`).join(', ') : 'idle')}`,
    disk: `Disk: ${off ?? pair(point?.disk, ['reading', 'read'], ['writing', 'written']) + waiting}`,
    net: `Network: ${!network ? 'none (Settings)' : `${off ?? pair(point?.net, ['receiving', 'received'], ['sending', 'sent'])}${netState ? ` · ${netState}` : ''}`}`,
    share: `Shared folder: ${off ?? pair(point?.share, ['reading', 'read'], ['writing', 'written'])}`,
  };
}

// The panel's graphs: what each shows, from a point. `least`: the smallest axis. (CPUs: one graph each.)
const graphs = (smp, screen) => [
  ...Array.from({ length: smp }, (_, i) => ({ title: `vCPU ${i}`, small: true, text: shareText, end: 1, series: [['Busy', (p) => p.cpu[i]]] })),
  { title: 'Disk', text: rateText, least: 1e5, series: [['Read', (p) => p.disk?.read], ['Written', (p) => p.disk?.written]] },
  { title: 'Network', text: rateText, least: 1e4, series: [['Received', (p) => p.net?.received], ['Sent', (p) => p.net?.sent]] },
  ...(screen ? [{ title: 'Screen', text: (n) => `${framesText(n)} fps`, least: 10, series: [['Frames a second', (p) => p.screen?.frames]] }] : []),
];

const make = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};

// One graph: its name, the values (now, or where the pointer is), and a canvas.
class Graph {
  constructor(spec) {
    Object.assign(this, spec);
    this.values = this.series.map(() => make('b'));
    this.canvas = make('canvas');
    this.canvas.setAttribute('role', 'img');
    const keys = this.series.map(([name], i) => make('span', { className: 'key' }, ...(this.series.length > 1 ? [make('i'), `${name} `] : []), this.values[i]));
    this.element = make('div', { className: this.small ? 'graph small' : 'graph' }, make('div', { className: 'graph-head' }, make('span', { className: 'graph-title' }, this.title), ...keys), this.canvas);
  }

  // `points` from `from` to `to`; `at`: the time under the pointer, or null, and the values are `now`'s.
  draw({ points, now, from, to, step, span, at, colors }) {
    const { canvas } = this;
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    const ratio = devicePixelRatio;
    if (width === 0) return;
    if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) {
      canvas.width = Math.round(width * ratio);
      canvas.height = Math.round(height * ratio);
    }
    const c = canvas.getContext('2d');
    c.setTransform(ratio, 0, 0, ratio, 0, 0);
    c.clearRect(0, 0, width, height);
    const drawn = this.series.map(([, value]) => lines(points, value, step));
    const end = this.end ?? axisEnd(Math.max(0, ...drawn.flat(2).map((p) => p.v)), this.least);
    const [top, bottom] = this.small ? [4, height - 2] : [14, height - 15];
    const [left, right] = [1, width - 5];
    const x = (t) => left + ((t - from) / (to - from)) * (right - left);
    const y = (v) => bottom - (v / end) * (bottom - top);
    c.lineWidth = 1;
    c.strokeStyle = colors.grid;
    for (const v of this.small ? [0, end] : [0, end / 2, end]) {
      c.beginPath();
      c.moveTo(left, Math.round(y(v)) + 0.5);
      c.lineTo(right, Math.round(y(v)) + 0.5);
      c.stroke();
    }
    c.font = `10px ${colors.font}`;
    c.fillStyle = colors.muted;
    if (!this.small) {
      c.textAlign = 'left';
      c.fillText(this.text(end), left, top - 4);
      c.fillText(`${span} ago`, left, height - 3);
      c.textAlign = 'right';
      c.fillText('now', right, height - 3);
    }
    c.lineWidth = 2;
    c.lineJoin = c.lineCap = 'round';
    drawn.forEach((all, i) => {
      c.strokeStyle = c.fillStyle = colors.series[i];
      // (The second line is dashed: told apart without its colour too.)
      c.setLineDash(i === 0 ? [] : [3, 5]);
      for (const line of all) {
        c.beginPath();
        line.forEach((p, k) => (k === 0 ? c.moveTo(x(p.t), y(p.v)) : c.lineTo(x(p.t), y(p.v))));
        c.stroke();
        if (i > 0) continue;
        c.lineTo(x(line.at(-1).t), bottom);
        c.lineTo(x(line[0].t), bottom);
        c.globalAlpha = 0.12;
        c.fill();
        c.globalAlpha = 1;
      }
      c.setLineDash([]);
    });
    // Under the pointer: that time's point in every graph.
    const near = at === null ? points.at(-1) : points.reduce((a, b) => (Math.abs(b.t - at) < Math.abs(a.t - at) ? b : a), points[0]);
    const shown = near && !near.gap && (at === null || Math.abs(near.t - at) <= Math.max(GAP_MS, step)) ? near : null;
    if (at !== null) {
      c.fillStyle = colors.muted;
      c.fillRect(Math.round(x(shown?.t ?? at)), top, 1, bottom - top);
    }
    this.series.forEach(([, value], i) => {
      const v = shown ? value(shown) ?? null : null;
      const said = at === null ? (now && value(now)) ?? null : v;
      this.values[i].textContent = said === null ? '–' : this.text(said);
      if (v === null) return;
      c.beginPath();
      c.arc(x(shown.t), y(v), 3, 0, 2 * Math.PI);
      c.fillStyle = colors.series[i];
      c.strokeStyle = colors.surface;
      c.fill();
      c.stroke();
    });
  }
}

// The lights in `button` (an element with data-light for each), which opens the panel, as `opener` does
// (the tools' button). `facts()`: { live, boot, still, smp, screen, network: its name or null };
// `badge`: the network's state in the header.
export function showActivity({ button, opener, panel, badge, facts }) {
  const history = new History();
  const calm = matchMedia('(prefers-reduced-motion: reduce)');
  const lights = [...button.querySelectorAll('[data-light]')].map((element) => ({ element, name: element.dataset.light, light: new Light(), lit: 0 }));
  const told = panel.querySelector('[data-perf="words"]');
  let last = null; // the lights' last sample
  let sampled = -Infinity;
  let point = null;
  let timer = null;
  const look = () => {
    const t = performance.now();
    const f = facts();
    const sample = counters(f, t);
    const graph = t - sampled >= SAMPLE_MS - LIGHT_MS / 2;
    if (graph) {
      sampled = t;
      point = history.add(sample, t);
    }
    const moved = rates(last, sample);
    last = sample;
    const some = (r) => r !== null && r !== undefined && Object.values(r).some((v) => v > 0);
    const active = { cpu: sample && point?.cpu.some((c) => c >= CPU_LIT), disk: some(moved?.disk) || sample?.waiting > 0, net: some(moved?.net), share: some(moved?.share) };
    for (const l of lights) {
      // (Calm: a light changes every few seconds at most.)
      l.light.hold = calm.matches ? 4 * LIT_MS : LIT_MS;
      const on = l.light.look(active[l.name], t);
      if (on === l.element.classList.contains('lit')) continue;
      l.element.classList.toggle('lit', on);
      if (on) l.lit++;
    }
    if (!graph) return;
    // (The fetch network's state is in the header only when there's something to say.)
    const connected = f.live?.net?.socket?.state === 'open';
    const text = words({ sample, point, network: f.network, netState: !badge.hidden ? badge.title : connected ? 'connected' : '' });
    for (const { element, name } of lights) if (element.title !== text[name]) element.title = text[name];
    button.querySelector('[data-light="net"]').dataset.state = !f.network ? 'none' : !badge.hidden ? badge.className : connected ? 'ok' : '';
    // (A machine without them has no such light; one that restarts keeps it.)
    if (f.live?.disk) button.querySelector('[data-light="disk"]').hidden = false;
    if (f.live?.share) button.querySelector('[data-light="share"]').hidden = false;
    const all = lights.filter((l) => !l.element.hidden).map((l) => text[l.name]).join('. ');
    if (told.textContent !== all) told.textContent = all;
    if (!panel.hidden) draw();
  };
  const follow = () => {
    clearInterval(timer);
    timer = null;
    if (document.visibilityState === 'hidden') {
      history.stop(performance.now());
      last = point = null;
      return;
    }
    sampled = -Infinity;
    look();
    timer = setInterval(look, LIGHT_MS);
  };

  const { smp, screen } = facts();
  const all = graphs(smp, screen).map((g) => new Graph(g));
  panel.querySelector('[data-perf="cpus"]').append(...all.filter((g) => g.small).map((g) => g.element));
  panel.querySelector('[data-perf="graphs"]').append(...all.filter((g) => !g.small).map((g) => g.element));
  const table = panel.querySelector('tbody');
  const rows = all.flatMap((g) => g.series.map(([name, value]) => {
    const cells = [make('td'), make('td'), make('td')];
    table.append(make('tr', {}, make('th', { scope: 'row' }, g.small ? g.title : `${g.title}: ${name.toLowerCase()}`), ...cells));
    return { graph: g, value, cells };
  }));
  const when = panel.querySelector('[data-perf="when"]');
  let span = Object.keys(SPANS)[0];
  let at = null; // where the pointer is, from 0 (the left end) to 1
  let colors = null;
  const draw = () => {
    if (!colors) {
      const style = getComputedStyle(panel);
      const of = (name) => style.getPropertyValue(name).trim();
      colors = { grid: of('--border'), muted: of('--muted'), surface: of('--surface'), font: of('--font'), series: [of('--series-1'), of('--series-2')] };
    }
    const { ms, step } = SPANS[span];
    const to = sampled;
    const seconds = history.since(to - ms);
    const points = step > SAMPLE_MS ? means(seconds, step) : seconds;
    const time = at === null ? null : to - ms * (1 - at);
    for (const g of all) g.draw({ points, now: point, from: to - ms, to, step, span, at: time, colors });
    when.textContent = time === null ? 'Now' : `${ago(to - time)} ago`;
    for (const { graph, value, cells } of rows) {
      const v = seconds.filter((p) => !p.gap).map(value).filter((x) => x !== null && x !== undefined);
      const now = point && value(point);
      const text = [now ?? null, v.length > 0 ? v.reduce((a, b) => a + b, 0) / v.length : null, v.length > 0 ? Math.max(...v) : null].map((n) => (n === null ? '–' : graph.text(n)));
      cells.forEach((cell, i) => (cell.textContent = text[i]));
      const said = `${graph.small ? graph.title : `${graph.title}, ${graph.series.find((s) => s[1] === value)[0].toLowerCase()}`}: now ${text[0]}, average ${text[1]}, peak ${text[2]}`;
      graph.said = value === graph.series[0][1] ? said : `${graph.said}; ${said}`;
    }
    for (const g of all) g.canvas.setAttribute('aria-label', `${g.said} in the last ${span}`);
  };
  const ago = (ms) => (ms < 60_000 ? `${Math.round(ms / 1000)} s` : `${Math.floor(ms / 60_000)} min ${Math.round(ms / 1000) % 60} s`);

  const open = (on) => {
    panel.hidden = !on;
    for (const b of [button, opener]) b.setAttribute('aria-expanded', String(on));
    at = null;
    if (on) draw();
  };
  for (const b of [button, opener]) b.onclick = () => open(panel.hidden);
  panel.querySelector('[data-perf="close"]').onclick = () => {
    open(false);
    button.focus();
  };
  const spans = [...panel.querySelectorAll('[data-span]')];
  for (const b of spans) {
    b.onclick = () => {
      span = b.dataset.span;
      for (const o of spans) {
        o.classList.toggle('on', o === b);
        o.setAttribute('aria-pressed', String(o === b));
      }
      draw();
    };
  }
  let frame = 0;
  const pointAt = (to) => {
    at = to;
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(() => !panel.hidden && draw());
  };
  for (const { canvas } of all) {
    canvas.onpointermove = canvas.onpointerdown = (e) => pointAt(Math.min(1, Math.max(0, (e.offsetX - 1) / (canvas.clientWidth - 6))));
    canvas.onpointerleave = () => pointAt(null);
  }
  onTheme(() => {
    colors = null;
    if (!panel.hidden) draw();
  });
  addEventListener('resize', () => !panel.hidden && pointAt(at));
  document.addEventListener('visibilitychange', follow);
  button.hidden = opener.disabled = false;
  follow();
  // `lit`: how many times each light went on.
  window.vmActivity = { history, get lit() {
    return Object.fromEntries(lights.map((l) => [l.name, l.lit]));
  } };
}
