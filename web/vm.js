// One vCPU's engine instance on the shared memory, without the browser around it: used by the
// worker and by test/node/bare.mjs.
//
// Engine exports return u32 (a signed i32 in JS: `>>> 0` makes offsets unsigned) or u64 (a
// BigInt), the same in both builds, so this file doesn't care which one it runs.
import { Jit } from './jit.js';

export const STOP = ['budget', 'self_loop', 'exception_loop', 'bus_error', 'divergence', 'idle', 'poweroff', 'reset']; // machine.Stop
const STATUS = ['ok', 'bad_ram', 'too_large', 'invalid_elf', 'not_aarch64', 'segment_outside_ram', 'not_a_kernel',
  'unsupported_compression', 'bad_compression', 'no_kernel']; // main.zig Status
const WASM_PAGE = 65536;
const STATS = ['jitInsns', 'regions', 'blocks', 'bytes', 'failed', 'slow', 'cacheResets', 'codeWriteDrops', 'tlbiDrops',
  'droppedBlocks']; // main.zig vm_stat

// Memory layout in wasm pages: the engine (its data, stack and heap) first, then the guest RAM,
// then (check mode) the reference interpreter's copy of it.
export function layout(enginePages, ramPages, check) {
  return { enginePages, ramPages, pages: enginePages + ramPages * (check ? 2 : 1) };
}

// Options: module (the engine's WebAssembly.Module), memory, mem ('32' or '64'), enginePages,
// ramPages, jit (bool), threshold (interpreted runs before a block is compiled), check (bool).
export async function createVm({ module, memory, mem, enginePages, ramPages, jit, threshold, check }) {
  const host = new Jit(memory, mem);
  const instance = await WebAssembly.instantiate(module, { env: { memory, ...host.imports() } });
  const vm = instance.exports;
  expect('vm_init', vm.vm_init(enginePages, ramPages));
  if (jit) vm.vm_jit_init(host.reserve(), threshold);
  if (check) expect('vm_check_init', vm.vm_check_init(enginePages + ramPages));

  return {
    jit: host,

    load(elf) {
      const capacity = vm.vm_elf_capacity() >>> 0;
      if (elf.length > capacity) throw new Error(`the ELF has ${elf.length} bytes, the engine takes at most ${capacity}`);
      new Uint8Array(memory.buffer, vm.vm_elf_buffer() >>> 0, elf.length).set(elf);
      expect('vm_load_elf', vm.vm_load_elf(elf.length));
    },

    // Copies an arm64 Linux kernel (Image, Image.gz or EFI zboot) into the top of guest RAM and
    // unpacks it.
    loadKernel(file) {
      const page = vm.vm_kernel_buffer(file.length) >>> 0;
      if (page === 0) throw new Error(`the kernel has ${file.length} bytes: too large for the guest RAM`);
      new Uint8Array(memory.buffer, page * WASM_PAGE, file.length).set(file);
      expect('vm_load_kernel', vm.vm_load_kernel(file.length));
    },

    // Copies an initrd into guest RAM after the kernel (after loadKernel, before boot).
    loadInitrd(file) {
      const page = vm.vm_initrd_buffer(file.length) >>> 0;
      if (page === 0) throw new Error(`the initrd has ${file.length} bytes: no room in the guest RAM`);
      new Uint8Array(memory.buffer, page * WASM_PAGE, file.length).set(file);
      expect('vm_set_initrd', vm.vm_set_initrd(file.length));
    },

    // Generates the device tree (with the command line and an RNG seed) and resets the vCPU to
    // the kernel's entry.
    boot(cmdline, seed) {
      const bytes = new TextEncoder().encode(cmdline);
      if (bytes.length + seed.length > vm.vm_boot_capacity() >>> 0) throw new Error('the command line is too long');
      const buffer = new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, bytes.length + seed.length);
      buffer.set(bytes);
      buffer.set(seed, bytes.length);
      expect('vm_boot', vm.vm_boot(bytes.length, seed.length));
    },

    // Runs about `budget` instructions at host time `nowMs` (performance.now()); returns the stop
    // reason's name.
    run(budget, nowMs) {
      const stop = vm.vm_run(budget, nowMs);
      return STOP[stop] ?? `stop ${stop}`;
    },

    // After an 'idle' stop: milliseconds until the next timer interrupt, or -1 if none is armed.
    idleMs: () => vm.vm_idle_ms(),

    // The PL011 output since the last call, copied out of the shared memory.
    takeUart() {
      const len = vm.vm_uart_take();
      return new Uint8Array(memory.buffer, vm.vm_uart_buffer() >>> 0, len).slice();
    },

    pc: () => vm.vm_pc(),
    insns: () => Number(vm.vm_insns()),

    // The exception state (main.zig vm_debug), as hex strings.
    exception() {
      const hex = (i) => `0x${vm.vm_debug(i).toString(16)}`;
      return { pstate: hex(0), elr: hex(1), esr: hex(2), far: hex(3) };
    },

    stats() {
      const s = Object.fromEntries(STATS.map((name, i) => [name, Number(vm.vm_stat(i))]));
      return { ...s, modules: host.modules, compileMs: host.ms, compileError: host.lastError };
    },

    // Check mode: the first divergence, or ''.
    report() {
      const len = vm.vm_check_report_len();
      return new TextDecoder().decode(new Uint8Array(memory.buffer, vm.vm_check_report() >>> 0, len).slice());
    },
  };
}

function expect(what, status) {
  if (status !== 0) throw new Error(`${what}: ${STATUS[status] ?? status}`);
}

// Memory64 takes its limits as BigInt; everything else in the engine interface is 32-bit.
export function memoryDescriptor(mem, initial, maximum) {
  if (mem === '64') return { address: 'i64', initial: BigInt(initial), maximum: BigInt(maximum), shared: true };
  return { initial, maximum, shared: true };
}
