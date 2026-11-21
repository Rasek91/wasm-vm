// One vCPU worker: instantiates the engine on the shared memory, loads a bare ELF and runs it in
// budget slices. PL011 output and the stop reason go to the main thread.
//
// Engine exports return u32 (a signed i32 in JS: `>>> 0` makes offsets unsigned) or u64 (a
// BigInt), the same in both builds, so this file doesn't care which one it runs.

const STOP = ['budget', 'self_loop', 'undefined_instruction', 'bus_error']; // machine.Stop
const STATUS = ['ok', 'bad_ram', 'too_large', 'invalid_elf', 'not_aarch64', 'segment_outside_ram']; // main.zig Status
// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often

onmessage = ({ data }) => {
  boot(data).catch((e) => postMessage({ type: 'error', message: e.message }));
};

async function boot({ memory, mem, bare, enginePages, ramPages }) {
  const { instance } = await WebAssembly.instantiateStreaming(fetch(`engine${mem}.wasm`), { env: { memory } });
  const vm = instance.exports;
  check('vm_init', vm.vm_init(enginePages, ramPages));

  const response = await fetch(bare);
  if (!response.ok) throw new Error(`${bare}: ${response.status} ${response.statusText}`);
  const elf = new Uint8Array(await response.arrayBuffer());
  const capacity = vm.vm_elf_capacity() >>> 0;
  if (elf.length > capacity) throw new Error(`${bare}: ${elf.length} bytes, the engine takes at most ${capacity}`);
  new Uint8Array(memory.buffer, vm.vm_elf_buffer() >>> 0, elf.length).set(elf);
  check('vm_load_elf', vm.vm_load_elf(elf.length));
  run(vm, memory);
}

function check(what, status) {
  if (status !== 0) throw new Error(`${what}: ${STATUS[status] ?? status}`);
}

// Runs slices until the guest stops, yielding regularly so the worker stays responsive.
function run(vm, memory) {
  const deadline = performance.now() + SLICE_MS;
  let stop;
  do {
    stop = vm.vm_run(BUDGET);
    drainUart(vm, memory);
  } while (STOP[stop] === 'budget' && performance.now() < deadline);

  const insns = Number(vm.vm_insns());
  if (STOP[stop] === 'budget') {
    postMessage({ type: 'running', insns });
    setTimeout(run, 0, vm, memory);
  } else {
    postMessage({ type: 'stopped', reason: STOP[stop] ?? `stop ${stop}`, pc: vm.vm_pc(), insns });
  }
}

function drainUart(vm, memory) {
  const len = vm.vm_uart_take();
  if (len === 0) return;
  // slice() copies the bytes out of the shared memory into a buffer we can transfer.
  const bytes = new Uint8Array(memory.buffer, vm.vm_uart_buffer() >>> 0, len).slice();
  postMessage({ type: 'uart', bytes }, [bytes.buffer]);
}
