// Runs the bare test programs on the wasm32 engine in node, with the interpreter only, with the
// JIT, and in check mode, and checks their output. boot.img is booted like a Linux kernel. (Node can't load the wasm64 engine: its JIT
// modules need memory64 + table64, so that build is tested in Chrome only.)
//
//   node test/node/bare.mjs <zig-out>
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createVm, layout, memoryDescriptor } from '../../web/vm.js';

const out = process.argv[2] ?? 'zig-out';
const module = new WebAssembly.Module(readFileSync(join(out, 'web', 'engine32.wasm')));
const programs = {
  hello: 'hello\n',
  arith: 'arith ok\n',
  smc: 'smc ok\n',
  edge: 'edge ok\n',
  bench: /^bench ok [0-9a-f]{16}\n$/,
  mmu: 'mmu on\nhello from el0\nel0 data\nmmu ok\n',
  faults: 'faults ok\n',
  tlb: 'tlb ok\n',
  benchmmu: /^benchmmu ok [0-9a-f]{16}\n$/,
  excl: 'excl ok\n',
  gic: 'gic ok\n',
  timer: 'timer ok\n',
  boot: 'boot ok console=ttyAMA0 boot-test\n',
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const modes = {
  interpreter: { jit: false, check: false, threshold: 0 },
  jit: { jit: true, check: false, threshold: 32 },
  check: { jit: true, check: true, threshold: 1 },
};

let failed = 0;
for (const [name, want] of Object.entries(programs)) {
  for (const [mode, options] of Object.entries(modes)) {
    const { pages } = layout(1024, 1024, options.check);
    const memory = new WebAssembly.Memory(memoryDescriptor('32', pages, 65536));
    const vm = await createVm({ module, memory, mem: '32', enginePages: 1024, ramPages: 1024, ...options });
    const kernel = name === 'boot';
    if (kernel) {
      vm.loadKernel(readFileSync(join(out, 'bare', 'boot.img')));
      vm.boot('console=ttyAMA0 boot-test', new Uint8Array(8));
    } else {
      vm.load(readFileSync(join(out, 'bare', `${name}.elf`)));
    }
    const t0 = performance.now();
    let output = '';
    let stop;
    let idles = 0;
    for (;;) {
      stop = vm.run(100_000, performance.now());
      output += new TextDecoder().decode(vm.takeUart());
      if (stop === 'idle') {
        idles++;
        await sleep(Math.min(Math.max(vm.idleMs(), 0), 100));
      } else if (stop !== 'budget' || vm.insns() >= 2e9) {
        break;
      }
    }
    const ms = performance.now() - t0;
    const stats = vm.stats();
    const ok = stop === (kernel ? 'poweroff' : 'self_loop') && (want instanceof RegExp ? want.test(output) : output === want) &&
      stats.failed === 0 && (!options.jit || stats.regions > 0 || ['hello', 'gic', 'boot'].includes(name)); // never hot
    if (!ok) failed++;
    const mips = Math.round(vm.insns() / ms / 1000);
    console.log(`${ok ? 'ok  ' : 'FAIL'} ${name.padEnd(8)} ${mode.padEnd(11)} ${stop} ${JSON.stringify(output)} ` +
      `${idles ? `${idles} idles, ` : ''}` +
      `${vm.insns()} insns ${mips} MIPS, JIT ${stats.jitInsns} insns in ${stats.regions} regions` +
      `${stats.compileError ? ` (${stats.compileError})` : ''}${vm.report() ? `: ${vm.report()}` : ''}`);
  }
}
process.exit(failed ? 1 : 0);
