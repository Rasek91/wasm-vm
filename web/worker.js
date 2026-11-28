// One vCPU worker: instantiates the engine on the shared memory and runs its vCPU in budget slices
// on the host's clock. vCPU 0's worker also sets the machine up and loads a bare ELF or boots a
// Linux kernel; the page starts the other vCPUs' workers once it has. PL011 output, progress and
// the stop reason go to the main thread; terminal input comes from it, to vCPU 0's worker.
import { createVm } from './vm.js';
import { Disk, DiskHost } from './disk.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often
const MAX_IDLE_MS = 100; // WFI without an armed timer, or powered off: look again this often
const DISK_SLICE_MS = 2; // while disk chunks are on their way: return to the event loop this often

// Terminal input (vCPU 0's worker only) waits here until the PL011 takes it.
let input = new Uint8Array(0);
let feed = () => {};

onmessage = ({ data }) => {
  if (data.type === 'input') {
    const joined = new Uint8Array(input.length + data.bytes.length);
    joined.set(input);
    joined.set(data.bytes, input.length);
    input = joined;
    feed();
    return;
  }
  start(data).catch((e) => postMessage({ type: 'error', cpu: data.cpu, message: e.message }));
};

async function fetchBytes(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url}: ${response.status} ${response.statusText}`);
  return new Uint8Array(await response.arrayBuffer());
}

// vCPU 0's worker owns the disk, if there is one.
let disk = null;

async function start({ module, memory, mem, cpu, nCpus, bare, kernel, initrd, append, seed, enginePages, ramPages, jit,
  threshold, check, timeOrigin, image }) {
  const vm = await createVm({ module, memory, mem, cpu, nCpus, enginePages, ramPages, jit, threshold, check });
  // The guest's counter runs on the page's clock, the same for every vCPU.
  const now = () => performance.timeOrigin + performance.now() - timeOrigin;

  const clock = { ms: 0, idleMs: 0, idles: 0, started: 0 }; // time in vm_run (for MIPS), asleep in WFI
  if (cpu === 0) {
    if (kernel) {
      const t0 = performance.now();
      vm.loadKernel(await fetchBytes(kernel));
      if (initrd) vm.loadInitrd(await fetchBytes(initrd));
      if (image?.disk) disk = new DiskHost(vm, new Disk({ base: image.base, ...image.disk }), memory, vm.ramAddress);
      vm.boot(append, seed === null ? crypto.getRandomValues(new Uint8Array(64)) : seedBytes(seed));
      postMessage({ type: 'booting', loadMs: performance.now() - t0 });
    } else {
      vm.load(await fetchBytes(bare));
    }
  }
  postMessage({ type: 'ready', cpu });
  clock.started = performance.now();
  // Offers the pending input to the PL011: when it arrives (which wakes a vCPU waiting for the
  // interrupt) and after every slice, while the guest hasn't read enough to take it all.
  feed = () => {
    if (input.length > 0) input = input.subarray(vm.input(input));
  };

  // Yield through a MessageChannel: setTimeout(0) is clamped to 4 ms when nested.
  const channel = new MessageChannel();
  channel.port1.onmessage = () => run(vm, clock, now, channel.port2, check);
  run(vm, clock, now, channel.port2, check);
}

// Runs slices until the vCPU stops or waits for an interrupt, yielding regularly so the worker
// stays responsive.
function run(vm, clock, now, port, check) {
  const start = performance.now();
  disk?.poll();
  const deadline = start + (disk?.busy ? DISK_SLICE_MS : SLICE_MS);
  let stop;
  do {
    stop = vm.run(BUDGET, now());
    drainUart(vm);
    feed();
    disk?.poll();
  } while (stop === 'budget' && performance.now() < deadline);
  const end = performance.now();
  clock.ms += end - start;

  const progress = { cpu: vm.cpu, insns: vm.insns(), ms: clock.ms, idleMs: clock.idleMs, idles: clock.idles,
    wallMs: end - clock.started, disk: disk?.stats() };
  if (stop === 'budget') {
    postMessage({ type: 'running', ...progress, stats: vm.stats() });
    port.postMessage(null);
  } else if (stop === 'idle') {
    // WFI (or off): sleep until woken or the next timer interrupt is due.
    const wait = vm.idleMs();
    const ms = Math.min(wait < 0 ? MAX_IDLE_MS : wait, MAX_IDLE_MS);
    clock.idles++;
    postMessage({ type: 'running', ...progress, stats: vm.stats() });
    const asleep = performance.now();
    // Check mode's clock skips to the next timer in WFI: while the disk has requests out, wait for
    // them instead (the vCPU waits for the disk).
    const sleep = check && disk?.busy ? disk.settled() : vm.sleep(ms);
    sleep.then(() => {
      clock.idleMs += performance.now() - asleep;
      run(vm, clock, now, port, check);
    });
  } else {
    postMessage({ type: 'stopped', reason: stop, pc: vm.pc(), ...progress, stats: vm.stats(), report: vm.report(),
      exception: vm.exception() });
  }
}

// The kernel's RNG seed from a number (?seed=): the number's 4 bytes, then zeros.
function seedBytes(seed) {
  const bytes = new Uint8Array(64);
  new DataView(bytes.buffer).setUint32(0, seed, true);
  return bytes;
}

function drainUart(vm) {
  const { bytes, at } = vm.takeUart();
  if (bytes.length > 0) postMessage({ type: 'uart', bytes, at }, [bytes.buffer]);
}
