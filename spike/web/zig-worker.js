// One vCPU worker running the Zig mini engine (wasm32 or wasm64).
import * as C from './common.js';

const { L, G, MB, now, median } = C;
C.setLog((s) => postMessage({ log: s }));
let eng, x, memory, table, is64, port, progs;
const pagesMax = (m) => (m === 64 ? 262144 : 65536);

function adapter(name) {
  const A = is64 ? BigInt : Number;
  const st = (v) => L.states + v * 16384; // the TLB lives at st + 4096; an 8 KB stride made vCPU 1 ~30% slower
  let tableNext = Number(table.length);
  return {
    name, is64, ram: L.ram, st, out: () => L.out, tlb: true,
    u8: () => new Uint8Array(memory.buffer),
    interp: (v, max) => Number(x.interp_run(A(st(v)), BigInt(max))),
    jitRun: (v, max) => Number(x.jit_run(A(st(v)), BigInt(max))),
    discover: (pc, max) => x.jit_discover(pc, max, A(L.pcs)),
    setPcs: (list) => new Uint32Array(memory.buffer, L.pcs, list.length).set(list),
    tableAlloc(n) {
      const base = tableNext;
      if (base + n > Number(table.length)) C.grow(table, is64, Math.max(n, 1024));
      tableNext += n;
      return base;
    },
    syncTable(end) {
      if (end > Number(table.length)) C.grow(table, is64, end - Number(table.length) + 1024);
      tableNext = Math.max(tableNext, end);
    },
    emit: (count, base, flags) => Number(x.jit_emit(A(L.pcs), count, A(base), A(L.out), flags, BigInt(pagesMax(is64 ? 64 : 32)))),
    imports: () => ({ e: { m: memory, t: table } }),
    bound() {},
    jitReset: () => x.jit_reset(),
    callBench: (v, idx, n) => x.call_bench(A(st(v)), A(idx), n),
    localCallBench: (v, n) => x.local_call_bench(A(st(v)), n),
    log: [],
  };
}

function instantiate(module, vcpu) {
  table = C.newTable(is64, 16);
  const inst = new WebAssembly.Instance(module, { env: { memory, __indirect_function_table: table } });
  x = inst.exports;
  x.set_stack(is64 ? BigInt(L.stacks + (vcpu + 1) * 512 * 1024) : L.stacks + (vcpu + 1) * 512 * 1024);
  x.init(is64 ? BigInt(L.ram) : L.ram);
  return inst;
}

async function startup(bytes, reps = 5) {
  const rows = [];
  for (let r = 0; r < reps; r++) {
    const b = C.uncached(bytes);
    const t0 = now();
    const module = await WebAssembly.compile(b);
    const t1 = now();
    memory = C.newMemory(is64, L.pages, pagesMax(is64 ? 64 : 32));
    instantiate(module, 0);
    const t2 = now();
    eng = adapter('x');
    C.loadGuest(eng, progs);
    const t3 = now();
    C.runInterp(eng, 0, 'alu', { n: 1 }); // first call compiles interp_run lazily
    const t4 = now();
    rows.push({ compileMs: t1 - t0, instantiateMs: t2 - t1, firstCallMs: t4 - t3 });
  }
  const med = (k) => Number(median(rows.map((r) => r[k])).toFixed(3));
  return { compileMs: med('compileMs'), instantiateMs: med('instantiateMs'), firstCallMs: med('firstCallMs') };
}

async function single({ variant, suites }) {
  is64 = variant === 64;
  progs = await C.fetchPrograms();
  const bytes = new Uint8Array(await (await fetch(`gen/spike${variant}.wasm`)).arrayBuffer());
  const out = { startup: await startup(bytes) };
  const name = `zig${variant}`;
  memory = C.newMemory(is64, L.pages, pagesMax(variant));
  instantiate(await WebAssembly.compile(bytes), 0);
  eng = adapter(name);
  C.loadGuest(eng, progs);
  out.synthMatchesInterp = await C.checkSynth(eng);
  if (suites.includes('interp')) out.interp = C.benchInterp(eng, 5);
  if (suites.includes('jit')) out.jit = await C.benchJit(eng, 5, [['dispatch', 0], ['dispatch+tlb', 8], ['loop', 1], ['loop+poll', 3], ['loop+poll+tlb', 11]]);
  if (suites.includes('call')) out.call = await C.benchCall(eng);
  if (suites.includes('compile')) out.compile = await C.benchCompile(eng);
  return out;
}

// ---------------------------------------------------------------------------------------
// threads: worker A (vcpu 0) and B (vcpu 1) on one shared memory

async function threadInit(msg) {
  is64 = msg.variant === 64;
  memory = msg.memory;
  port = msg.port;
  const t0 = now();
  instantiate(msg.module, msg.vcpu);
  const instantiateMs = now() - t0;
  eng = adapter(`zig${msg.variant}/${msg.vcpu ? 'B' : 'A'}`);
  if (msg.vcpu === 0) {
    progs = await C.fetchPrograms();
    C.loadGuest(eng, progs);
  } else {
    port.onmessage = onPeer;
  }
  return { instantiateMs };
}

// worker B: answers A's messages
function onPeer({ data }) {
  if (data.ping) return port.postMessage({ pong: true });
  if (data.modules) {
    const t0 = now();
    for (const { module, base, count } of data.modules) {
      eng.syncTable(base + count);
      new WebAssembly.Instance(module, eng.imports());
    }
    port.postMessage({ ack: true, ms: now() - t0 });
  }
}

function peer(msg, transfer) {
  return new Promise((resolve) => {
    port.onmessage = ({ data }) => resolve(data);
    port.postMessage(msg, transfer);
  });
}

async function postBench() {
  const ping = [];
  for (let i = 0; i < 200; i++) {
    const t0 = now();
    await peer({ ping: true });
    ping.push(now() - t0);
  }
  const post = [], remote = [];
  for (let i = 0; i < 50; i++) {
    eng.setPcs(Array.from({ length: 8 }, (_, k) => G.synth + (i * 8 + k) * 32));
    const r = await C.compileBatch(eng, 8, 0);
    const mod = eng.log.pop();
    const t0 = now();
    const ack = await peer({ modules: [mod] });
    post.push(now() - t0);
    remote.push(ack.ms);
  }
  // bulk: 256 one-block modules replayed into B at once (what a late-joining vCPU needs)
  for (let i = 0; i < 256; i++) {
    eng.setPcs([G.synth + (400 + i) * 32]);
    await C.compileBatch(eng, 1, 0);
  }
  const bulk = await syncModules();
  eng.jitReset();
  eng.log.length = 0;
  const mean = (xs) => Number((xs.reduce((a, b) => a + b, 0) / xs.length).toFixed(4));
  return { emptyRttMs: mean(ping), moduleRttMs: mean(post), peerInstantiateMs: mean(remote), bulk256: bulk };
}

function pingPong({ role, n, spin }) {
  const f = new Int32Array(memory.buffer, L.flags, 4);
  const t0 = now();
  for (let i = 0; i < n; i++) {
    if (role === 'A') {
      Atomics.store(f, 0, 1);
      if (!spin) Atomics.notify(f, 0);
      while (Atomics.load(f, 0) === 1) if (!spin) Atomics.wait(f, 0, 1);
    } else {
      while (Atomics.load(f, 0) === 0) if (!spin) Atomics.wait(f, 0, 0);
      Atomics.store(f, 0, 0);
      if (!spin) Atomics.notify(f, 0);
    }
  }
  return { usPerRoundTrip: Number((((now() - t0) * 1000) / n).toFixed(2)) };
}

async function run({ kind, prog, params, flags, vcpu }) {
  if (kind === 'interp') {
    const r = C.runInterp(eng, vcpu, prog, params);
    return { insns: r.steps, ms: r.ms, check: C.snapshot(eng, vcpu) };
  }
  const r = await C.runJit(eng, vcpu, prog, params, { flags });
  return { blocks: r.blocks, ms: r.ms, compileMs: r.compileMs, modules: r.modules, check: C.snapshot(eng, vcpu) };
}

async function syncModules() {
  const mods = eng.log.splice(0);
  const t0 = now();
  const ack = await peer({ modules: mods });
  return { modules: mods.length, totalMs: now() - t0, peerInstantiateMs: ack.ms };
}

/// wasm64: move guest RAM above 4 GB (both workers see the new ram_base through memory)
function highRam({ base, grow }) {
  const t0 = now();
  if (grow) C.grow(memory, true, grow);
  const growMs = now() - t0;
  eng.ram = base;
  x.init(BigInt(base));
  x.jit_reset();
  if (progs) C.loadGuest(eng, progs);
  return { growMs, bytes: memory.buffer.byteLength };
}

// ---------------------------------------------------------------------------------------
// max memory

function tryGrow(is64m, maxPages, targets) {
  const rows = [];
  let mem;
  try {
    mem = C.newMemory(is64m, 1, maxPages);
  } catch (e) {
    return [{ create: `max ${maxPages} pages`, ok: false, error: String(e) }];
  }
  for (const gb of targets) {
    const pages = Math.round(gb * 16384);
    const cur = mem.buffer.byteLength / 65536;
    const t0 = now();
    try {
      C.grow(mem, is64m, pages - cur);
      // touch the last page
      const buf = mem.buffer;
      new Uint8Array(buf, buf.byteLength - 65536, 65536)[65535] = 1;
      rows.push({ gb, ok: true, ms: Number((now() - t0).toFixed(2)) });
    } catch (e) {
      rows.push({ gb, ok: false, error: String(e) });
      break;
    }
  }
  return rows;
}

function maxMem() {
  // run with --js-flags=--expose-gc so each probe starts without the previous memories
  const gc = () => globalThis.gc?.();
  const out = { gcExposed: !!globalThis.gc };
  out.wasm32_steps = tryGrow(false, 65536, [1, 2, 3, 3.5, 4]);
  gc();
  out.wasm32_oneStep4G = tryGrow(false, 65536, [4]);
  gc();
  out.wasm32_max65537 = tryGrow(false, 65537, [1]);
  out.wasm64_steps = tryGrow(true, 262144, [1, 2, 4, 6, 8, 10, 12, 13, 14, 15, 15.125, 15.25, 15.375, 15.5, 15.625, 15.75, 15.875, 16]);
  gc();
  out.wasm64_oneStep16G = tryGrow(true, 262144, [16]);
  gc();
  out.wasm64_oneStep12G = tryGrow(true, 262144, [12]);
  gc();
  out.wasm64_max65G = tryGrow(true, 1048576, [17]);
  gc();
  // per memory or per process? grow several memories 1 GB at a time
  const mems = [C.newMemory(true, 0, 262144), C.newMemory(true, 0, 262144), C.newMemory(false, 0, 65536)];
  let total = 0;
  try {
    for (let i = 0; i < 16; i++) {
      for (const m of mems) {
        if (m === mems[2] && i >= 4) continue;
        C.grow(m, m !== mems[2], 16384);
        total++;
      }
    }
    out.severalMemoriesTotalGB = { total };
  } catch (e) {
    out.severalMemoriesTotalGB = { total, error: String(e) };
  }
  return out;
}

const handlers = {
  single, threadInit, postBench, pingPong, run, syncModules, highRam,
  maxMem,
};

onmessage = async ({ data }) => {
  try {
    postMessage({ id: data.id, result: await handlers[data.cmd](data) });
  } catch (e) {
    postMessage({ id: data.id, error: String(e.stack || e) });
  }
};
