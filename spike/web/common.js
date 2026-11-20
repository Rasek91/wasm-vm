// Shared by the Zig and Go workers: layout, guest programs, and the benchmark bodies.
// An "engine adapter" hides the Zig/Go and wasm32/wasm64 differences (see zig-worker.js).

export const MB = 1 << 20;
// wasm addresses (Zig engines; the Go engine has its own arena)
export const L = {
  stacks: 4 * MB, // 512 KB per worker, below 6 MB
  states: 8 * MB, // 512 bytes per vCPU
  flags: 8 * MB + 64 * 1024, // Atomics ping-pong words
  pcs: 9 * MB,
  out: 10 * MB, // JIT output buffer
  ram: 16 * MB, // guest physical 0
  pages: 1024, // 64 MB initial
};
// guest physical addresses
export const G = { alu: 0x1000, mem: 0x2000, nop: 0x3000, data: [0x100000, 0x200000], synth: 0x400000 };
export const SYNTH_BLOCKS = 8192;
export const EXIT = { budget: 0, halt: 1, miss: 2, undef: 3 };

export const now = () => performance.now();
export function median(xs) {
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
}
const round = (x, d = 3) => Number(x.toFixed(d));

let logSink = () => {};
export function setLog(f) { logSink = f; }
export function log(...a) { logSink(a.join(' ')); }

// ---------------------------------------------------------------------------------------
// guest code

export async function fetchPrograms() {
  const out = {};
  for (const p of ['alu', 'mem']) out[p] = new Uint8Array(await (await fetch(`gen/${p}.bin`)).arrayBuffer());
  return out;
}

const enc = {
  addi: (d, n, imm) => (0x91000000 | (imm << 10) | (n << 5) | d) >>> 0,
  subi: (d, n, imm) => (0xd1000000 | (imm << 10) | (n << 5) | d) >>> 0,
  addr: (d, n, m, sh = 0) => (0x8b000000 | (m << 16) | (sh << 10) | (n << 5) | d) >>> 0,
  subr: (d, n, m, sh = 0) => (0xcb000000 | (m << 16) | (sh << 10) | (n << 5) | d) >>> 0,
  ldr: (t, n, off) => (0xf9400000 | ((off >> 3) << 10) | (n << 5) | t) >>> 0,
  str: (t, n, off) => (0xf9000000 | ((off >> 3) << 10) | (n << 5) | t) >>> 0,
  b: (from, to) => (0x14000000 | (((to - from) >> 2) & 0x3ffffff)) >>> 0,
};

/// SYNTH_BLOCKS straight-line blocks of 7 random add/sub/ldr/str + `b next`; the last one halts.
/// x9 must point at a data buffer. Distinct immediates keep every block's wasm bytes unique.
export function synthCode() {
  let seed = 12345;
  const rnd = (n) => { seed = (seed * 1103515245 + 12345) >>> 0; return (seed >>> 8) % n; };
  const words = new Uint32Array(SYNTH_BLOCKS * 8);
  for (let k = 0; k < SYNTH_BLOCKS; k++) {
    const pc = G.synth + k * 32;
    words[k * 8] = enc.addi(1 + rnd(6), 1 + rnd(6), k & 0xfff);
    for (let j = 1; j < 7; j++) {
      const d = 1 + rnd(6), n = 1 + rnd(6), m = 1 + rnd(6);
      words[k * 8 + j] = [
        () => enc.addi(d, n, rnd(4096)), () => enc.subi(d, n, rnd(4096)),
        () => enc.addr(d, n, m, rnd(4)), () => enc.subr(d, n, m),
        () => enc.ldr(d, 9, rnd(512) * 8), () => enc.str(d, 9, rnd(512) * 8),
      ][rnd(6)]();
    }
    const last = pc + 28;
    words[k * 8 + 7] = enc.b(last, k === SYNTH_BLOCKS - 1 ? last : pc + 32);
  }
  return new Uint8Array(words.buffer);
}

export function nopCode() {
  // one block that is only `b +8`, then `b .`
  return new Uint8Array(new Uint32Array([enc.b(G.nop, G.nop + 8), 0, enc.b(G.nop + 8, G.nop + 8)]).buffer);
}

export function loadGuest(eng, progs) {
  const u8 = eng.u8();
  u8.set(progs.alu, eng.ram + G.alu);
  u8.set(progs.mem, eng.ram + G.mem);
  u8.set(nopCode(), eng.ram + G.nop);
  u8.set(synthCode(), eng.ram + G.synth);
}

// params: alu { n }, mem { passes }
export function resetCpu(eng, vcpu, prog, params) {
  const st = eng.st(vcpu);
  const dv = new DataView(eng.u8().buffer);
  for (let i = 0; i < 70; i++) dv.setUint32(st + i * 4 + 0, 0, true);
  const set = (r, v) => dv.setBigUint64(st + r * 8, BigInt(v), true);
  const data = G.data[vcpu % 2];
  eng.u8().fill(0, eng.ram + data, eng.ram + data + 65536);
  set(9, data);
  if (eng.tlb) {
    // identity-mapped TLB entries for the 16 data pages, all others invalid
    for (let i = 0; i < 256; i++) {
      dv.setBigUint64(st + 4096 + i * 16, 1n, true);
      dv.setBigUint64(st + 4096 + i * 16 + 8, 0n, true);
    }
    for (let a = data; a < data + 65536; a += 4096) dv.setBigUint64(st + 4096 + ((a >> 12) & 255) * 16, BigInt(a), true);
  }
  if (prog === 'alu') { set(10, params.n); set(32, G.alu); }
  if (prog === 'mem') { set(8, 4096); set(7, params.passes); set(32, G.mem); }
  if (prog === 'synth') set(32, G.synth);
  if (prog === 'nop') set(32, G.nop);
}

export function snapshot(eng, vcpu) {
  const st = eng.st(vcpu);
  const dv = new DataView(eng.u8().buffer);
  const regs = [];
  const data = G.data[vcpu % 2];
  // x1 and x9 hold buffer addresses: make them relative so vCPUs compare equal
  for (let r = 0; r < 34; r++) regs.push((dv.getBigUint64(st + r * 8, true) - (r === 1 || r === 9 ? BigInt(data) : 0n)).toString(16));
  let sum = 0n;
  for (let a = 0; a < 65536; a += 8) sum = (sum + dv.getBigUint64(eng.ram + data + a, true)) & 0xffffffffffffffffn;
  return regs.join(',') + ':' + sum.toString(16);
}

export function exitOf(eng, vcpu) {
  return new DataView(eng.u8().buffer).getUint32(eng.st(vcpu) + 272, true);
}

// ---------------------------------------------------------------------------------------
// runs

export function runInterp(eng, vcpu, prog, params) {
  resetCpu(eng, vcpu, prog, params);
  let steps = 0;
  const t0 = now();
  for (;;) {
    steps += eng.interp(vcpu, 4_000_000);
    const e = exitOf(eng, vcpu);
    if (e === EXIT.halt) break;
    if (e !== EXIT.budget) throw new Error(`interp exit ${e}`);
  }
  return { steps, ms: now() - t0 };
}

/// Compiles the blocks in the engine's pc list into one module and plugs it into the table.
export async function compileBatch(eng, count, flags, mode = 'sync') {
  const base = eng.tableAlloc(count);
  const t0 = now();
  const len = eng.emit(count, base, flags);
  const t1 = now();
  const bytes = eng.u8().slice(eng.out(), eng.out() + len);
  const t2 = now();
  let module, t3, t4;
  if (mode === 'sync') {
    module = new WebAssembly.Module(bytes);
    t3 = now();
    new WebAssembly.Instance(module, eng.imports());
    t4 = now();
  } else {
    module = await WebAssembly.compile(bytes);
    t3 = now();
    await WebAssembly.instantiate(module, eng.imports());
    t4 = now();
  }
  eng.bound(base, count);
  eng.log?.push({ module, base, count });
  return { emit: t1 - t0, copy: t2 - t1, compile: t3 - t2, instantiate: t4 - t3, bytes: len, base };
}

export async function runJit(eng, vcpu, prog, params, { flags = 0, batch = 64, mode = 'sync' } = {}) {
  resetCpu(eng, vcpu, prog, params);
  let blocks = 0, compileMs = 0, modules = 0;
  const t0 = now();
  for (;;) {
    blocks += eng.jitRun(vcpu, 4_000_000);
    const e = exitOf(eng, vcpu);
    if (e === EXIT.halt) break;
    if (e === EXIT.miss) {
      const c0 = now();
      const pc = Number(new DataView(eng.u8().buffer).getBigUint64(eng.st(vcpu) + 256, true));
      const count = eng.discover(pc, batch);
      await compileBatch(eng, count, flags, mode);
      compileMs += now() - c0;
      modules++;
      continue;
    }
    if (e !== EXIT.budget) throw new Error(`jit exit ${e}`);
  }
  return { blocks, ms: now() - t0, compileMs, modules };
}

const SIZES = {
  interp: { alu: { n: 5_000_000 }, mem: { passes: 1000 } },
  jit: { alu: { n: 50_000_000 }, mem: { passes: 10_000 } },
  jitDispatch: { alu: { n: 10_000_000 }, mem: { passes: 2000 } },
};

export function benchInterp(eng, reps) {
  const out = {};
  for (const prog of ['alu', 'mem']) {
    const runs = [];
    let steps = 0;
    for (let r = 0; r < reps; r++) {
      const res = runInterp(eng, 0, prog, SIZES.interp[prog]);
      steps = res.steps;
      runs.push(res.steps / res.ms / 1000);
    }
    out[prog] = { insns: steps, mips: round(median(runs), 1), first: round(runs[0], 1), runs: runs.map((x) => round(x, 1)), check: snapshot(eng, 0) };
    log(eng.name, 'interp', prog, out[prog].mips, 'MIPS');
  }
  return out;
}

/// Steady state once JITted: run 1 includes compiling, the median is over the others.
export async function benchJit(eng, reps, configs) {
  const out = {};
  for (const [name, flags] of configs) {
    for (const prog of ['alu', 'mem']) {
      const size = flags & 1 ? SIZES.jit[prog] : SIZES.jitDispatch[prog];
      // instruction count from the interpreter, and its state as the oracle
      const ref = runInterp(eng, 0, prog, size);
      const refState = snapshot(eng, 0);
      eng.jitReset();
      const runs = [];
      let cold = null, ok = true;
      for (let r = 0; r < reps + 1; r++) {
        const res = await runJit(eng, 0, prog, size, { flags });
        ok &&= snapshot(eng, 0) === refState;
        const mips = ref.steps / res.ms / 1000;
        if (r === 0) cold = { mips: round(mips, 1), compileMs: round(res.compileMs), modules: res.modules };
        else runs.push(mips);
      }
      out[`${name}/${prog}`] = { insns: ref.steps, mips: round(median(runs), 1), runs: runs.map((x) => round(x, 1)), cold, matchesInterp: ok };
      log(eng.name, 'jit', name, prog, out[`${name}/${prog}`].mips, 'MIPS', ok ? 'ok' : 'MISMATCH');
    }
  }
  return out;
}

/// Differential test on the random synth chain: interpreter vs JIT (one block per module).
export async function checkSynth(eng) {
  runInterp(eng, 0, 'synth', {});
  const ref = snapshot(eng, 0);
  eng.jitReset();
  await runJit(eng, 0, 'synth', {}, { batch: 64 });
  const ok = snapshot(eng, 0) === ref;
  eng.jitReset();
  return ok;
}

/// Per-module latency for batches of B synth blocks, sync and async compile.
export async function benchCompile(eng, batches = [1, 8, 64, 256], perConfig = 512) {
  const out = {};
  let next = 0; // synth block index: never reuse bytes (V8 caches modules by wire bytes)
  for (const mode of ['sync', 'async']) {
    for (const B of batches) {
      const rows = [];
      const t0 = now();
      for (let m = 0; m < perConfig / B; m++) {
        eng.setPcs(Array.from({ length: B }, (_, i) => G.synth + (next + i) * 32));
        const r = await compileBatch(eng, B, 0, mode);
        // first call of every block: V8 compiles wasm functions lazily
        const f0 = now();
        for (let i = 0; i < B; i++) eng.callBench(0, r.base + i, 1);
        r.firstCall = now() - f0;
        rows.push(r);
        next += B;
      }
      const total = now() - t0;
      // means: single phases are close to the 5 us timer resolution
      const mean = (k) => round(rows.reduce((a, r) => a + r[k], 0) / rows.length);
      const res = {
        modules: rows.length, bytesPerModule: mean('bytes'),
        emitMs: mean('emit'), copyMs: mean('copy'), compileMs: mean('compile'), instantiateMs: mean('instantiate'), firstCallMs: mean('firstCall'),
        perModuleMs: round(total / rows.length),
        perBlockUs: round((total * 1000) / perConfig, 1),
        emitPerBlockUs: round((rows.reduce((a, r) => a + r.emit, 0) * 1000) / perConfig, 2),
      };
      out[`${mode}/B${B}`] = res;
      log(eng.name, 'compile', mode, 'B' + B, JSON.stringify(res));
    }
  }
  // async throughput: all modules in flight at once
  for (const B of [1, 8]) {
    const n = perConfig / B;
    const t0 = now();
    const jobs = [], bases = [];
    for (let m = 0; m < n; m++) {
      eng.setPcs(Array.from({ length: B }, (_, i) => G.synth + (next + i) * 32));
      const base = eng.tableAlloc(B);
      bases.push(base);
      const len = eng.emit(B, base, 0);
      const bytes = eng.u8().slice(eng.out(), eng.out() + len);
      jobs.push(WebAssembly.instantiate(bytes, eng.imports()).then(() => eng.bound(base, B)));
      next += B;
    }
    await Promise.all(jobs);
    const t1 = now();
    for (const base of bases) for (let i = 0; i < B; i++) eng.callBench(0, base + i, 1);
    const total = now() - t0;
    out[`asyncParallel/B${B}`] = { modules: n, compileInstantiateMs: round(t1 - t0), firstCallsMs: round(total - (t1 - t0)), perBlockUs: round((total * 1000) / perConfig, 1) };
    log(eng.name, 'compile asyncParallel B' + B, round(total), 'ms');
  }
  eng.jitReset();
  return out;
}

/// engine -> block -> engine round trips.
export async function benchCall(eng, n = 10_000_000) {
  eng.setPcs([G.nop]);
  const nop = await compileBatch(eng, 1, 0);
  eng.setPcs([G.synth]);
  const synth = await compileBatch(eng, 1, 0);
  resetCpu(eng, 0, 'synth', {});
  const out = {};
  const cases = { nopBlock: () => eng.callBench(0, nop.base, n), synthBlock8: () => eng.callBench(0, synth.base, n) };
  if (eng.localCallBench) cases.inModuleIndirect = () => eng.localCallBench(0, n);
  for (const [k, f] of Object.entries(cases)) {
    const runs = [];
    for (let r = 0; r < 5; r++) {
      const t0 = now();
      f();
      runs.push(((now() - t0) * 1e6) / n);
    }
    out[k] = { nsPerCall: round(median(runs), 2) };
    log(eng.name, 'call', k, out[k].nsPerCall, 'ns');
  }
  eng.jitReset();
  return out;
}

// ---------------------------------------------------------------------------------------
// memory helpers (memory64 / table64 sizes are BigInt in the JS API)

export function newMemory(is64, initial, maximum) {
  if (!is64) return new WebAssembly.Memory({ initial, maximum, shared: true });
  return new WebAssembly.Memory({ address: 'i64', initial: BigInt(initial), maximum: BigInt(maximum), shared: true });
}

export function newTable(is64, initial) {
  if (!is64) return new WebAssembly.Table({ element: 'anyfunc', initial });
  return new WebAssembly.Table({ element: 'anyfunc', address: 'i64', initial: BigInt(initial) });
}

export function grow(obj, is64, delta) {
  return is64 ? Number(obj.grow(BigInt(delta))) : obj.grow(delta);
}

/// Appends a random custom section, so repeated compiles of the same code miss V8's cache.
export function uncached(bytes) {
  const name = 'r' + Math.random().toString(36).slice(2, 10);
  const out = new Uint8Array(bytes.length + 3 + name.length);
  out.set(bytes);
  out[bytes.length] = 0;
  out[bytes.length + 1] = 1 + name.length;
  out[bytes.length + 2] = name.length;
  for (let i = 0; i < name.length; i++) out[bytes.length + 3 + i] = name.charCodeAt(i);
  return out;
}
