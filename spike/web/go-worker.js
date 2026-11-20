// The Go (GOOS=js GOARCH=wasm) mini engine in a worker.
import * as C from './common.js';

const { now, median } = C;
C.setLog((s) => postMessage({ log: s }));
const goLoaded = import('./gen/wasm_exec.js');

// (func (param idx i32) (param st i32) (result i32)): call_indirect into the JS table.
// Go reaches it through go:wasmimport, so the block call stays wasm -> wasm.
function trampoline() {
  const sec = (id, body) => [id, body.length, ...body];
  return new Uint8Array([
    0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
    ...sec(1, [2, 0x60, 2, 0x7f, 0x7f, 1, 0x7f, 0x60, 1, 0x7f, 1, 0x7f]),
    ...sec(2, [1, 1, 0x65, 1, 0x74, 0x01, 0x70, 0x00, 0x00]),
    ...sec(3, [1, 0]),
    ...sec(7, [1, 4, 0x63, 0x61, 0x6c, 0x6c, 0x00, 0]),
    ...sec(10, [1, 9, 0, 0x20, 1, 0x20, 0, 0x11, 1, 0, 0x0b]),
  ]);
}

async function boot(bytes) {
  await goLoaded;
  const table = new WebAssembly.Table({ element: 'anyfunc', initial: 16 });
  self.jitTable = table;
  const tramp = new WebAssembly.Instance(new WebAssembly.Module(trampoline()), { e: { t: table } });
  const go = new globalThis.Go();
  go.importObject.jit = { call: tramp.exports.call };
  const ready = new Promise((resolve) => { self.goReady = resolve; });
  const t0 = now();
  const module = await WebAssembly.compile(bytes);
  const t1 = now();
  const instance = await WebAssembly.instantiate(module, go.importObject);
  const t2 = now();
  go.run(instance);
  await ready;
  const t3 = now();
  return { instance, table, timing: { compileMs: t1 - t0, instantiateMs: t2 - t1, runtimeInitMs: t3 - t2 } };
}

function adapter(instance, table, path) {
  const x = instance.exports;
  const arena = x.arena_addr() >>> 0;
  let tableNext = table.length;
  const eng = {
    name: `go/path${path}`, is64: false, ram: arena + C.MB, st: (v) => arena + v * 512,
    out: () => x.out_addr() >>> 0,
    u8: () => new Uint8Array(x.mem.buffer),
    interp: (v, max) => Number(x.interp_run(v, BigInt(max))),
    jitRun: (v, max) => Number(x.jit_run(v, BigInt(max), eng.path)),
    discover: (pc, max) => x.jit_discover(pc, max),
    setPcs: (list) => new Uint32Array(x.mem.buffer, x.pcs_addr() >>> 0, list.length).set(list),
    tableAlloc(n) {
      const base = tableNext;
      if (base + n > table.length) table.grow(Math.max(n, 1024));
      tableNext += n;
      return base;
    },
    emit: (count, base, flags) => x.jit_emit(count, base, flags),
    imports: () => ({ e: { m: x.mem, t: table } }),
    bound: (base, count) => x.jit_bind(base, count),
    jitReset: () => x.jit_reset(),
    callBench: (v, idx, n) => x.call_bench(v, idx, n, eng.path),
    path,
  };
  return eng;
}

async function single({ suites }) {
  const bytes = new Uint8Array(await (await fetch('gen/spike_go.wasm')).arrayBuffer());
  const startups = [];
  for (let r = 0; r < 3; r++) startups.push((await boot(C.uncached(bytes))).timing);
  const med = (k) => Number(median(startups.map((s) => s[k])).toFixed(2));
  const out = { startup: { compileMs: med('compileMs'), instantiateMs: med('instantiateMs'), runtimeInitMs: med('runtimeInitMs') } };

  const { instance, table } = await boot(bytes);
  const eng = adapter(instance, table, 0);
  C.loadGuest(eng, await C.fetchPrograms());
  out.synthMatchesInterp = await C.checkSynth(eng);
  if (suites.includes('interp')) out.interp = C.benchInterp(eng, 5);
  if (suites.includes('jit')) {
    out.jit = {};
    for (const path of [0, 1]) {
      eng.path = path;
      eng.name = `go/path${path}`;
      const r = await C.benchJit(eng, path ? 3 : 5, [['dispatch', 0], ['loop', 1]]);
      for (const [k, v] of Object.entries(r)) out.jit[`${path ? 'syscalljs' : 'wasmimport'}/${k}`] = v;
    }
  }
  if (suites.includes('call')) {
    out.call = {};
    for (const path of [0, 1]) {
      eng.path = path;
      eng.name = `go/path${path}`;
      const r = await C.benchCall(eng, path ? 1_000_000 : 10_000_000);
      for (const [k, v] of Object.entries(r)) out.call[`${path ? 'syscalljs' : 'wasmimport'}/${k}`] = v;
    }
    // guest RAM in a SharedArrayBuffer outside Go's memory: one syscall/js call per access
    self.sharedView = new DataView(new SharedArrayBuffer(65536));
    const runs = [];
    for (let r = 0; r < 5; r++) {
      const t0 = now();
      instance.exports.sab_bench(1_000_000);
      runs.push((now() - t0) * 1e6 / 1_000_000);
    }
    out.call.sabLoadViaSyscallJs = { nsPerAccess: Number(median(runs).toFixed(2)) };
  }
  if (suites.includes('compile')) {
    eng.path = 0;
    eng.name = 'go';
    eng.bound = () => {}; // the js.Value lookups only matter for the syscall/js path
    out.compile = await C.benchCompile(eng, [1, 8, 64], 512);
  }
  return out;
}

onmessage = async ({ data }) => {
  try {
    postMessage({ id: data.id, result: await single(data) });
  } catch (e) {
    postMessage({ id: data.id, error: String(e.stack || e) });
  }
};
