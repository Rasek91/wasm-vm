// One vCPU worker: instantiates the engine on the shared memory, loads a bare ELF and runs it in
// budget slices. PL011 output, progress and the stop reason go to the main thread.
import { createVm } from './vm.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often

onmessage = ({ data }) => {
  boot(data).catch((e) => postMessage({ type: 'error', message: e.message }));
};

async function boot({ memory, mem, bare, enginePages, ramPages, jit, threshold, check }) {
  const module = await WebAssembly.compileStreaming(fetch(`engine${mem}.wasm`));
  const vm = await createVm({ module, memory, mem, enginePages, ramPages, jit, threshold, check });

  const response = await fetch(bare);
  if (!response.ok) throw new Error(`${bare}: ${response.status} ${response.statusText}`);
  vm.load(new Uint8Array(await response.arrayBuffer()));

  // Yield through a MessageChannel: setTimeout(0) is clamped to 4 ms when nested.
  const channel = new MessageChannel();
  const clock = { ms: 0 }; // time spent in vm_run, for MIPS
  channel.port1.onmessage = () => run(vm, clock, channel.port2);
  run(vm, clock, channel.port2);
}

// Runs slices until the guest stops, yielding regularly so the worker stays responsive.
function run(vm, clock, port) {
  const start = performance.now();
  const deadline = start + SLICE_MS;
  let stop;
  do {
    stop = vm.run(BUDGET);
    drainUart(vm);
  } while (stop === 'budget' && performance.now() < deadline);
  clock.ms += performance.now() - start;

  const insns = vm.insns();
  if (stop === 'budget') {
    postMessage({ type: 'running', insns, ms: clock.ms });
    port.postMessage(null);
  } else {
    postMessage({ type: 'stopped', reason: stop, pc: vm.pc(), insns, ms: clock.ms, stats: vm.stats(), report: vm.report(),
      exception: vm.exception() });
  }
}

function drainUart(vm) {
  const bytes = vm.takeUart();
  if (bytes.length > 0) postMessage({ type: 'uart', bytes }, [bytes.buffer]);
}
