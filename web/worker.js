// One vCPU worker: instantiates the engine on the shared memory, loads a bare ELF or boots a Linux
// kernel, and runs it in budget slices on the host's clock. PL011 output, progress and the stop
// reason go to the main thread.
import { createVm } from './vm.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often
const MAX_IDLE_MS = 100; // WFI without an armed timer: look again this often

onmessage = ({ data }) => {
  start(data).catch((e) => postMessage({ type: 'error', message: e.message }));
};

async function fetchBytes(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url}: ${response.status} ${response.statusText}`);
  return new Uint8Array(await response.arrayBuffer());
}

async function start({ memory, mem, bare, kernel, initrd, append, enginePages, ramPages, jit, threshold, check }) {
  const module = await WebAssembly.compileStreaming(fetch(`engine${mem}.wasm`));
  const vm = await createVm({ module, memory, mem, enginePages, ramPages, jit, threshold, check });

  const clock = { ms: 0, idleMs: 0, idles: 0, started: 0 }; // time in vm_run (for MIPS), asleep in WFI
  if (kernel) {
    const t0 = performance.now();
    vm.loadKernel(await fetchBytes(kernel));
    if (initrd) vm.loadInitrd(await fetchBytes(initrd));
    vm.boot(append, crypto.getRandomValues(new Uint8Array(64)));
    postMessage({ type: 'booting', loadMs: performance.now() - t0 });
  } else {
    vm.load(await fetchBytes(bare));
  }
  clock.started = performance.now();

  // Yield through a MessageChannel: setTimeout(0) is clamped to 4 ms when nested.
  const channel = new MessageChannel();
  channel.port1.onmessage = () => run(vm, clock, channel.port2);
  run(vm, clock, channel.port2);
}

// Runs slices until the guest stops or waits for an interrupt, yielding regularly so the worker
// stays responsive.
function run(vm, clock, port) {
  const start = performance.now();
  const deadline = start + SLICE_MS;
  let stop;
  do {
    stop = vm.run(BUDGET, performance.now());
    drainUart(vm);
  } while (stop === 'budget' && performance.now() < deadline);
  const now = performance.now();
  clock.ms += now - start;

  const insns = vm.insns();
  const progress = { insns, ms: clock.ms, idleMs: clock.idleMs, idles: clock.idles, wallMs: now - clock.started };
  if (stop === 'budget') {
    postMessage({ type: 'running', ...progress });
    port.postMessage(null);
  } else if (stop === 'idle') {
    // WFI: sleep until the next timer interrupt is due.
    const wait = vm.idleMs();
    const ms = Math.min(wait < 0 ? MAX_IDLE_MS : wait, MAX_IDLE_MS);
    clock.idles++;
    postMessage({ type: 'running', ...progress });
    const asleep = performance.now();
    setTimeout(() => {
      clock.idleMs += performance.now() - asleep;
      run(vm, clock, port);
    }, ms);
  } else {
    postMessage({ type: 'stopped', reason: stop, pc: vm.pc(), ...progress, stats: vm.stats(), report: vm.report(),
      exception: vm.exception() });
  }
}

function drainUart(vm) {
  const bytes = vm.takeUart();
  if (bytes.length > 0) postMessage({ type: 'uart', bytes }, [bytes.buffer]);
}
