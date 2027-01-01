// Runs the bare test programs on the wasm32 engine in node, with the interpreter only, with the
// JIT, and in check mode, and checks their output. boot.img is booted like a Linux kernel. Then
// the SMP programs run on 4 vCPUs (2 on small hosts), one worker thread each, as in the browser.
// (Node can't load the wasm64 engine: its JIT modules need memory64 + table64, so that build is
// tested in Chrome only.)
//
// The JIT has two ways for multiply-adds, by what the host's relaxed SIMD does (web/jit.js
// `fusedMadd`): programs with them also run with the emulation where the host has the other one
// (without FMA3 or NEON, that is what every run uses). test/node/fma.mjs runs them in each of
// V8's compilers.
//
//   node test/node/bare.mjs <zig-out> [<program>,...]
import { readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { Worker, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { engineState } from '../../web/snapshot.js';
import { fusedMadd } from '../../web/jit.js';
import { createVm, layout, memoryDescriptor } from '../../web/vm.js';

const BUDGET = 100_000;
const MAX_INSNS = 2e9;
const MAX_OVERSHOOT = 1000;

if (isMainThread) {
  await main();
} else {
  await vcpu(workerData);
}

async function main() {
  const out = process.argv[2] ?? 'zig-out';
  const module = new WebAssembly.Module(readFileSync(join(out, 'web', 'engine32.wasm')));
  // How the build saves a machine, for snapshots of other builds.
  const state = engineState(module);
  if (!(state?.format >= 1 && /^\d+\.\d+\.\d+$/.test(state.version))) throw new Error(`the engine doesn't say how it saves a machine: ${JSON.stringify(state)}`);
  const programs = {
    hello: 'hello\n',
    arith: 'arith ok\n',
    smc: 'smc ok\n',
    edge: 'edge ok\n',
    bench: /^bench ok [0-9a-f]{16}\n$/,
    mmu: 'mmu on\nhello from el0\nel0 data\nmmu ok\n',
    faults: 'faults ok\n',
    tlb: 'tlb ok\n',
    cross: 'cross ok\n',
    pair: 'pair ok\n',
    pan: 'pan ok\n',
    phys: 'phys ok\n',
    chain: 'chain ok\n',
    benchmmu: /^benchmmu ok [0-9a-f]{16}\n$/,
    excl: 'excl ok\n',
    gic: 'gic ok\n',
    timer: 'timer ok\n',
    simd: /^simd ok [0-9a-f]{16}\n$/,
    uart: 'uart ready\nuart got hello\nuart ok\n',
    spin: 'spin ok\n',
    ipi: 'ipi ok\n',
    lse: 'lse ok\n',
    wrap: 'wrap ok\n',
    armv84: 'armv84 ok\n',
    fp16: 'fp16 ok\n',
    boot: 'boot ok console=ttyAMA0 boot-test\n',
  };
  // Typed into the PL011 once the program waits in WFI.
  const inputs = { uart: 'hello\n' };
  const smp = { spin: 'spin ok\n', ipi: 'ipi ok\n', chain: 'chain ok\n', lse: 'lse ok\n', wrap: 'wrap ok\n', armv84: 'armv84 ok\n' };
  const modes = {
    interpreter: { jit: false, check: false, threshold: 0 },
    jit: { jit: true, check: false, threshold: 32 },
    check: { jit: true, check: true, threshold: 1 },
  };
  const fused = fusedMadd();
  console.log(`     relaxed SIMD's multiply-adds ${fused ? 'round once: the JIT uses them' : 'are missing or round twice: the JIT emulates them'}`);
  const emulated = {
    'jit, emul.': { ...modes.jit, fma: false },
    'check, emul.': { ...modes.check, fma: false },
  };
  const multiplyAdds = ['simd', 'fp16'];
  const only = process.argv[3]?.split(',');
  const chosen = (list) => Object.entries(list).filter(([name]) => !only || only.includes(name));
  const ramPages = 1024;

  let failed = 0;
  const report = (ok, name, mode, stop, output, rest) => {
    if (!ok) failed++;
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name.padEnd(8)} ${mode.padEnd(12)} ${stop} ${JSON.stringify(output)} ${rest}`);
  };

  for (const [name, want] of chosen(programs)) {
    // A checksum must be the same in every mode (the JIT's code against the interpreter).
    let first;
    for (const [mode, options] of Object.entries({ ...modes, ...(fused && multiplyAdds.includes(name) ? emulated : {}) })) {
      const { pages, enginePages } = layout(ramPages, options.check);
      const memory = new WebAssembly.Memory(memoryDescriptor('32', pages, 65536));
      const vm = await createVm({ module, memory, mem: '32', enginePages, ramPages, ...options });
      const kernel = name === 'boot';
      if (kernel) {
        vm.loadKernel(readFileSync(join(out, 'bare', 'boot.img')));
        vm.boot('console=ttyAMA0 boot-test', new Uint8Array(8));
      } else {
        vm.load(readFileSync(join(out, 'bare', `${name}.elf`)));
      }
      const t0 = performance.now();
      const { stop, output, idles, overshoot } = await runLoop(vm, () => performance.now(), () => {}, inputs[name]);
      const ms = performance.now() - t0;
      const stats = vm.stats();
      first ??= output;
      // A run goes past its budget by less than a block or a pass through a JIT region (also
      // when regions go on from one to the next).
      const ok = stop === (kernel ? 'poweroff' : 'self_loop') && matches(want, output) && output === first && stats.failed === 0 &&
        overshoot < MAX_OVERSHOOT &&
        (!options.jit || stats.regions > 0 || ['hello', 'ipi', 'boot'].includes(name)); // never hot
      const mips = Math.round(vm.insns() / ms / 1000);
      report(ok, name, mode, stop, output, `${idles ? `${idles} idles, ` : ''}overshoot ${overshoot}, ` +
        `${vm.insns()} insns ${mips} MIPS, JIT ${stats.jitInsns} insns in ${stats.regions} regions` +
        `${stats.compileError ? ` (${stats.compileError})` : ''}${vm.report() ? `: ${vm.report()}` : ''}`);
    }
  }

  // 4 vCPUs, or 2 on hosts with fewer than 8 cores (CI): spinning vCPUs on oversubscribed host
  // cores wait for preempted lock holders for whole OS time slices.
  const nCpus = availableParallelism() >= 8 ? 4 : 2;
  for (const [name, want] of chosen(smp)) {
    for (const mode of ['interpreter', 'jit']) {
      const options = modes[mode];
      const { pages, enginePages } = layout(ramPages, false, nCpus);
      const memory = new WebAssembly.Memory(memoryDescriptor('32', pages, 65536));
      const elf = readFileSync(join(out, 'bare', `${name}.elf`));
      const t0 = performance.now();
      const result = await runSmp({ module, memory, nCpus, enginePages, ramPages, elf, timeOrigin: performance.timeOrigin,
        ...options });
      const ms = performance.now() - t0;
      const insns = result.cpus.reduce((sum, c) => sum + c.insns, 0);
      const ok = result.stop === 'self_loop' && matches(want, result.output) && result.cpus.every((c) => c.failed === 0);
      report(ok, name, `${mode} x${nCpus}`, result.stop, result.output,
        `${insns} insns in ${Math.round(ms)} ms, by vCPU ${result.cpus.map((c) => c.insns).join(' ')}, ` +
        `${result.cpus.map((c) => c.idles).join(' ')} idles`);
    }
  }
  process.exit(failed ? 1 : 0);
}

function matches(want, output) {
  return want instanceof RegExp ? want.test(output) : output === want;
}

// Runs a vCPU until it stops for another reason than the budget or WFI, sleeping through WFI.
// `input` goes to the PL011 at the first WFI.
async function runLoop(vm, now, uart, input = '') {
  let output = '';
  let pending = new TextEncoder().encode(input);
  let stop;
  let idles = 0;
  let overshoot = 0;
  for (;;) {
    const before = vm.insns();
    stop = vm.run(BUDGET, now());
    overshoot = Math.max(overshoot, vm.insns() - before - BUDGET);
    const { bytes, at } = vm.takeUart();
    output += new TextDecoder().decode(bytes);
    if (bytes.length > 0) uart(bytes, at);
    if (stop === 'idle') {
      idles++;
      if (pending.length > 0) {
        pending = pending.subarray(vm.input(pending));
        continue;
      }
      const wait = vm.idleMs();
      await vm.sleep(wait < 0 ? 100 : Math.min(wait, 100));
    } else if (stop !== 'budget' || vm.insns() >= MAX_INSNS) {
      break;
    }
  }
  return { stop, output, idles, overshoot };
}

// One worker thread per vCPU, like web/worker.js: vCPU 0's loads the ELF, then the others start.
// Ends when vCPU 0 stops; returns its stop, the output in order, and each vCPU's counters.
function runSmp(options) {
  return new Promise((resolve, reject) => {
    const workers = [];
    const cpus = [];
    const chunks = [];
    let stop = null;
    let running = options.nCpus;
    const done = () => {
      for (const w of workers) w.terminate();
      chunks.sort((a, b) => a.at - b.at);
      const output = chunks.map((c) => new TextDecoder().decode(c.bytes)).join('');
      resolve({ stop, output, cpus });
    };
    const spawn = (cpu) => {
      const worker = new Worker(new URL(import.meta.url), { workerData: { ...options, cpu } });
      workers.push(worker);
      worker.on('error', reject);
      worker.on('message', (m) => {
        if (m.type === 'ready') {
          for (let i = 1; i < options.nCpus; i++) spawn(i);
        } else if (m.type === 'uart') {
          chunks.push(m);
        } else if (m.type === 'stopped') {
          cpus[m.cpu] = m;
          // vCPU 0 is done: tell the others to stop too (they post their last output first).
          if (m.cpu === 0) {
            stop = m.stop;
            for (const w of workers.slice(1)) w.postMessage('stop');
          }
          if (--running === 0) done();
        }
      });
    };
    spawn(0);
  });
}

// A vCPU's worker thread.
async function vcpu({ module, memory, cpu, nCpus, enginePages, ramPages, jit, threshold, elf, timeOrigin }) {
  const vm = await createVm({ module, memory, mem: '32', cpu, nCpus, enginePages, ramPages, jit, threshold, check: false });
  if (cpu === 0) {
    vm.load(elf);
    parentPort.postMessage({ type: 'ready' });
  }
  let stopping = false;
  parentPort.on('message', () => {
    stopping = true;
  });
  const now = () => performance.timeOrigin + performance.now() - timeOrigin;
  const uart = (bytes, at) => parentPort.postMessage({ type: 'uart', bytes, at });
  let idles = 0;
  let stop;
  for (;;) {
    stop = vm.run(BUDGET, now());
    const { bytes, at } = vm.takeUart();
    if (bytes.length > 0) uart(bytes, at);
    if (stopping) break;
    if (stop === 'idle') {
      idles++;
      const wait = vm.idleMs();
      await vm.sleep(wait < 0 ? 100 : Math.min(wait, 100));
    } else if (stop !== 'budget' || vm.insns() >= MAX_INSNS) {
      break;
    } else {
      // Let the 'stop' message in.
      await new Promise((resolve) => setImmediate(resolve));
    }
  }
  parentPort.postMessage({ type: 'stopped', cpu, stop, insns: vm.insns(), idles, failed: vm.stats().failed });
}
