// Turns spike/results/{main,maxmem,noliftoff}.json into markdown tables on stdout.
import { existsSync, readFileSync } from 'node:fs';

const dir = new URL('results/', import.meta.url).pathname;
const load = (n) => (existsSync(dir + n + '.json') ? JSON.parse(readFileSync(dir + n + '.json')) : null);
const main = load('main'), maxmem = load('maxmem'), nolift = load('noliftoff'), threads = load('threads');
const R = main.results, env = main.env;
const lines = [];
const p = (s = '') => lines.push(s);
const table = (head, rows) => {
  p('| ' + head.join(' | ') + ' |');
  p('|' + head.map((_, i) => (i ? '---:' : '---')).join('|') + '|');
  for (const r of rows) p('| ' + r.join(' | ') + ' |');
  p();
};
const f = (x, d = 1) => (x === undefined || x === null ? '–' : Number(x).toFixed(d));
// how much slower wasm64 is than wasm32 (negative: faster)
const slower = (m32, m64) => `${((1 - m64 / m32) * 100).toFixed(0)}%`;

p('### Environment');
table(['', ''], [
  ['CPU', `${env.cpu}, ${env.cores} threads`],
  ['RAM', env.free.split('\n')[1].replace(/\s+/g, ' ') + ' (MB: total used free shared cache available)'],
  ['Browser', `${env.chrome}, headless=new, crossOriginIsolated=${R.crossOriginIsolated}`],
  ['Zig / Go', `${env.zig} / ${env.go.replace('go version ', '')}`],
  ['Kernel', env.kernel],
]);

p('### Binary size and startup (median of 5, uncached)');
const z = R.zig, go = R.go;
table(['variant', 'bytes', 'gzip', 'compile ms', 'instantiate ms', 'first call / runtime init ms'], [
  ['zig wasm32 ReleaseFast', env.sizes['zig32-ReleaseFast'].bytes, env.sizes['zig32-ReleaseFast'].gzip, f(z[32].startup.compileMs, 2), f(z[32].startup.instantiateMs, 2), f(z[32].startup.firstCallMs, 2)],
  ['zig wasm64 ReleaseFast', env.sizes['zig64-ReleaseFast'].bytes, env.sizes['zig64-ReleaseFast'].gzip, f(z[64].startup.compileMs, 2), f(z[64].startup.instantiateMs, 2), f(z[64].startup.firstCallMs, 2)],
  ['zig wasm32 ReleaseSmall', env.sizes['zig32-ReleaseSmall'].bytes, env.sizes['zig32-ReleaseSmall'].gzip, '', '', ''],
  ['zig wasm64 ReleaseSmall', env.sizes['zig64-ReleaseSmall'].bytes, env.sizes['zig64-ReleaseSmall'].gzip, '', '', ''],
  ['go js/wasm', env.sizes.spike_go.bytes, env.sizes.spike_go.gzip, f(go.startup.compileMs, 2), f(go.startup.instantiateMs, 2), f(go.startup.runtimeInitMs, 2)],
  ['go js/wasm -s -w', env.sizes.spike_go_stripped.bytes, env.sizes.spike_go_stripped.gzip, '', '', ''],
]);

p('### Interpreter (guest MIPS, median of 5, one Worker)');
table(['program', 'zig wasm32', 'zig wasm64', 'wasm64 slowdown', 'go js/wasm'], ['alu', 'mem'].map((k) => [
  `${k} (${(z[32].interp[k].insns / 1e6).toFixed(0)}M insns)`, f(z[32].interp[k].mips), f(z[64].interp[k].mips), slower(z[32].interp[k].mips, z[64].interp[k].mips), f(go.interp[k].mips),
]));

p('### JIT steady state (guest MIPS, median of 5 warm runs; cold = first run incl. compile)');
const cfgs = Object.keys(z[32].jit);
const rows = cfgs.map((k) => {
  const a = z[32].jit[k], b = z[64].jit[k];
  const gw = go.jit[`wasmimport/${k}`], gs = go.jit[`syscalljs/${k}`];
  return [k, f(a.mips), f(a.cold.mips), f(b.mips), slower(a.mips, b.mips), gw ? f(gw.mips) : '–', gs ? f(gs.mips) : '–', [a, b, gw, gs].every((x) => !x || x.matchesInterp) ? 'yes' : 'NO'];
});
table(['config/program', 'zig32', 'zig32 cold', 'zig64', 'wasm64 slower by', 'go wasmimport', 'go syscall/js', 'matches interp'], rows);

p('### Call overhead (ns per engine → block → engine round trip, median of 5)');
const c32 = z[32].call, c64 = z[64].call, gc = go.call;
table(['case', 'zig32', 'zig64', 'go wasmimport', 'go syscall/js'], [
  ['nop block (`b` only)', f(c32.nopBlock.nsPerCall, 2), f(c64.nopBlock.nsPerCall, 2), f(gc['wasmimport/nopBlock'].nsPerCall, 2), f(gc['syscalljs/nopBlock'].nsPerCall, 2)],
  ['8-insn block', f(c32.synthBlock8.nsPerCall, 2), f(c64.synthBlock8.nsPerCall, 2), f(gc['wasmimport/synthBlock8'].nsPerCall, 2), f(gc['syscalljs/synthBlock8'].nsPerCall, 2)],
  ['call_indirect inside the engine module', f(c32.inModuleIndirect.nsPerCall, 2), f(c64.inModuleIndirect.nsPerCall, 2), '–', '–'],
  ['go: one guest load from a SharedArrayBuffer via syscall/js', '–', '–', '–', f(gc.sabLoadViaSyscallJs.nsPerAccess, 1)],
]);

p('### Module compile latency (512 synth blocks of 8 insns per row; means per module)');
const crow = (name, c, k, nl) => {
  const r = c[k];
  if (!r) return null;
  return [name, k, f(r.bytesPerModule, 0), f(r.emitMs * 1000, 1), f(r.compileMs * 1000, 1), f(r.instantiateMs * 1000, 1), f(r.firstCallMs * 1000, 1), f(r.perModuleMs * 1000, 0), f(r.perBlockUs, 1), nl?.[k] ? f(nl[k].perBlockUs, 1) : '–'];
};
const crows = [];
for (const [name, c, nl] of [['zig32', z[32].compile, nolift?.results.zig[32].compile], ['zig64', z[64].compile, nolift?.results.zig[64].compile], ['go', go.compile, null]]) {
  for (const k of Object.keys(c)) if (!k.startsWith('asyncParallel')) crows.push(crow(name, c, k, nl));
}
table(['engine', 'mode/batch', 'bytes', 'emit µs', 'compile µs', 'instantiate µs', 'first calls µs', 'total µs/module', 'µs/block', 'µs/block TurboFan only'], crows.filter(Boolean));
const par = [];
for (const [name, c] of [['zig32', z[32].compile], ['zig64', z[64].compile], ['go', go.compile]]) {
  for (const k of ['asyncParallel/B1', 'asyncParallel/B8']) if (c[k]) par.push([name, k, c[k].modules, f(c[k].compileInstantiateMs, 2), f(c[k].firstCallsMs, 2), f(c[k].perBlockUs, 1)]);
}
table(['engine', 'all in flight', 'modules', 'compile+instantiate ms', 'first calls ms', 'µs/block'], par);

if (nolift) {
  p('JIT steady state with `--js-flags=--no-liftoff` (TurboFan only):');
  table(['config/program', 'zig32', 'zig32 cold', 'zig64', 'zig64 cold'], Object.keys(nolift.results.zig[32].jit).map((k) => {
    const a = nolift.results.zig[32].jit[k], b = nolift.results.zig[64].jit[k];
    return [k, f(a.mips), f(a.cold.mips), f(b.mips), f(b.cold.mips)];
  }));
}

p('### Threads (2 Workers, one shared memory, engine module + JIT modules posted between them)');
const T = threads ? threads.results.threads : R.threads;
const trow = (label, fn) => [label, ...[32, 64].map((v) => { try { return fn(T[v]); } catch { return '–'; } })];
table(['measurement', 'zig wasm32', 'zig wasm64'], [
  trow('engine instantiate from posted Module (A / B), ms', (t) => `${f(t.workerStart.A.instantiateMs, 2)} / ${f(t.workerStart.B.instantiateMs, 2)}`),
  trow('postMessage RTT, empty, µs', (t) => f(t.post.emptyRttMs * 1000, 1)),
  trow('postMessage RTT, 8-block Module + B instantiates, µs', (t) => f(t.post.moduleRttMs * 1000, 1)),
  trow('  of which B instantiate, µs', (t) => f(t.post.peerInstantiateMs * 1000, 1)),
  trow('replay 256 one-block Modules into B (total / B instantiate), ms', (t) => `${f(t.post.bulk256.totalMs, 2)} / ${f(t.post.bulk256.peerInstantiateMs, 2)}`),
  trow('Atomics.wait/notify ping-pong RTT, µs', (t) => f(t.atomicsWaitNotify.usPerRoundTrip, 2)),
  trow('spin (Atomics.load) ping-pong RTT, µs', (t) => f(t.atomicsSpin.usPerRoundTrip, 2)),
  trow('interp mem: 1 worker (A, B) / 2 workers each / aggregate MIPS', (t) => `${t.smpInterp.soloMips}, ${t.smpInterp.soloBMips} / ${t.smpInterp.perWorkerMips.join(', ')} / ${t.smpInterp.aggregateMips}`),
  trow('JIT mem (loop+poll): 1 worker (A, B) / 2 workers each / aggregate MIPS', (t) => `${t.smpJit.soloMips}, ${t.smpJit.soloBMips} / ${t.smpJit.perWorkerMips.join(', ')} / ${t.smpJit.aggregateMips}`),
  trow('results identical on both vCPUs', (t) => String(t.smpInterp.checksMatch && t.smpJit.checksMatch && t.jitCold.matchesInterp)),
  trow('guest RAM at 4.5 GB: interp / JIT correct', (t) => (t.high ? `${t.high.interpMatches} / ${t.high.jitMatches}` : 'n/a')),
  trow('guest RAM at 4.5 GB: 2-worker interp / JIT aggregate MIPS', (t) => (t.high ? `${t.highSmpInterp.aggregateMips} / ${t.highSmpJit.aggregateMips}` : 'n/a')),
]);

if (maxmem) {
  p('### Max shared memory (Chrome 158, one tab)');
  const m = maxmem.results.maxmem;
  const fmt = (rows) => rows.map((r) => (r.create ? `create: ${r.error}` : `${r.gb} GB ${r.ok ? 'ok' : '✗ ' + r.error.replace('RangeError: ', '')}`)).join('; ');
  table(['probe', 'result'], Object.entries(m).filter(([k]) => k !== 'gcExposed').map(([k, v]) => [k, Array.isArray(v) ? fmt(v) : JSON.stringify(v)]));
}
console.log(lines.join('\n'));
