// Orchestrates the spike in headless Chrome and POSTs the results to run.mjs.
import * as C from './common.js';

const { L, now } = C;
const params = new URLSearchParams(location.search);
const suites = (params.get('suites') || 'startup,interp,jit,call,compile,go,threads,maxmem').split(',');
const out = document.getElementById('out');
function log(s) {
  out.textContent += s + '\n';
  fetch('/log', { method: 'POST', body: s });
}

let nextId = 0;
function spawn(file) {
  const w = new Worker(file, { type: 'module' });
  const pending = new Map();
  w.onmessage = ({ data }) => {
    if (data.log) return log(data.log);
    const p = pending.get(data.id);
    pending.delete(data.id);
    data.error ? p.reject(new Error(data.error)) : p.resolve(data.result);
  };
  w.onerror = (e) => log('worker error ' + e.message);
  w.call = (msg, transfer = []) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject });
    w.postMessage({ ...msg, id }, transfer);
  });
  return w;
}

async function threads(variant) {
  const is64 = variant === 64;
  const memory = C.newMemory(is64, L.pages, is64 ? 262144 : 65536);
  const module = await WebAssembly.compile(await (await fetch(`gen/spike${variant}.wasm`)).arrayBuffer());
  const channel = new MessageChannel();
  const A = spawn('zig-worker.js'), B = spawn('zig-worker.js');
  const res = {};
  try {
    const t0 = now();
    const a = await A.call({ cmd: 'threadInit', variant, memory, module, vcpu: 0, port: channel.port1 }, [channel.port1]);
    const t1 = now();
    const b = await B.call({ cmd: 'threadInit', variant, memory, module, vcpu: 1, port: channel.port2 }, [channel.port2]);
    res.workerStart = { A: { totalMs: t1 - t0, ...a }, B: b };
    res.post = await A.call({ cmd: 'postBench' });
    log(`threads ${variant} post ${JSON.stringify(res.post)}`);
    const flags = new Int32Array(memory.buffer, L.flags, 4);
    for (const spin of [false, true]) {
      flags.fill(0);
      const n = spin ? 200_000 : 20_000;
      const [ra] = await Promise.all([A.call({ cmd: 'pingPong', role: 'A', n, spin }), B.call({ cmd: 'pingPong', role: 'B', n, spin })]);
      res[spin ? 'atomicsSpin' : 'atomicsWaitNotify'] = ra;
      log(`threads ${variant} pingpong spin=${spin} ${JSON.stringify(ra)}`);
    }
    const smp = async (tag, kind, params, flags) => {
      const solo = await A.call({ cmd: 'run', kind, prog: 'mem', params, flags, vcpu: 0 });
      // B runs solo first too, so its engine code has tiered up like A's
      const soloB = await B.call({ cmd: 'run', kind, prog: 'mem', params, flags, vcpu: 1 });
      const [ra, rb] = await Promise.all([
        A.call({ cmd: 'run', kind, prog: 'mem', params, flags, vcpu: 0 }),
        B.call({ cmd: 'run', kind, prog: 'mem', params, flags, vcpu: 1 }),
      ]);
      const insns = kind === 'interp' ? solo.insns : res.memInsns;
      const r = {
        soloMips: Number((insns / solo.ms / 1000).toFixed(1)),
        soloBMips: Number((insns / soloB.ms / 1000).toFixed(1)),
        perWorkerMips: [ra, rb].map((r) => Number((insns / r.ms / 1000).toFixed(1))),
        aggregateMips: Number(((2 * insns) / Math.max(ra.ms, rb.ms) / 1000).toFixed(1)),
        checksMatch: solo.check === ra.check && ra.check === rb.check,
      };
      res[tag] = r;
      log(`threads ${variant} ${tag} ${JSON.stringify(r)}`);
      return solo;
    };
    const interpParams = { passes: 1000 }, jitParams = { passes: 10_000 };
    const ref = await A.call({ cmd: 'run', kind: 'interp', prog: 'mem', params: jitParams, vcpu: 0 });
    res.memInsns = ref.insns;
    await smp('smpInterp', 'interp', interpParams);
    const cold = await A.call({ cmd: 'run', kind: 'jit', prog: 'mem', params: jitParams, flags: 3, vcpu: 0 });
    res.jitCold = { compileMs: cold.compileMs, modules: cold.modules, matchesInterp: cold.check === ref.check };
    res.syncModulesToB = await A.call({ cmd: 'syncModules' });
    await smp('smpJit', 'jit', jitParams, 3);
    if (is64) {
      // guest RAM above 4 GB, both workers
      const base = 4.5 * 1024 * C.MB;
      const target = (base + 64 * C.MB) / 65536;
      res.high = { base, A: await A.call({ cmd: 'highRam', base, grow: target - L.pages }) };
      res.high.B = await B.call({ cmd: 'highRam', base });
      const hiRef = await A.call({ cmd: 'run', kind: 'interp', prog: 'mem', params: jitParams, vcpu: 0 });
      res.high.interpMatches = hiRef.check === ref.check;
      await smp('highSmpInterp', 'interp', interpParams);
      const hiCold = await A.call({ cmd: 'run', kind: 'jit', prog: 'mem', params: jitParams, flags: 3, vcpu: 0 });
      res.high.jitMatches = hiCold.check === ref.check;
      await A.call({ cmd: 'syncModules' });
      await smp('highSmpJit', 'jit', jitParams, 3);
    }
  } catch (e) {
    res.error = String(e.stack || e);
    log(`threads ${variant} error ${res.error}`);
  }
  A.terminate();
  B.terminate();
  return res;
}

const results = { suites, crossOriginIsolated, userAgent: navigator.userAgent, deviceMemory: navigator.deviceMemory, hardwareConcurrency: navigator.hardwareConcurrency };
try {
  results.zig = {};
  for (const variant of [32, 64]) {
    const w = spawn('zig-worker.js');
    try {
      results.zig[variant] = await w.call({ cmd: 'single', variant, suites });
    } catch (e) {
      results.zig[variant] = { error: String(e) };
      log(`zig${variant} error ${e}`);
    }
    w.terminate();
  }
  if (suites.includes('go')) {
    const w = spawn('go-worker.js');
    try {
      results.go = await w.call({ suites });
    } catch (e) {
      results.go = { error: String(e) };
      log(`go error ${e}`);
    }
    w.terminate();
  }
  if (suites.includes('threads')) {
    results.threads = {};
    for (const variant of [32, 64]) results.threads[variant] = await threads(variant);
  }
  if (suites.includes('maxmem')) {
    const w = spawn('zig-worker.js');
    results.maxmem = await w.call({ cmd: 'maxMem' }).catch((e) => ({ error: String(e) }));
    w.terminate();
  }
} catch (e) {
  results.error = String(e.stack || e);
}
await fetch('/done', { method: 'POST', body: JSON.stringify(results) });
log('done');
