// One vCPU's engine instance on the shared memory, without the browser around it: used by the
// worker and by test/node/bare.mjs.
//
// Engine exports return u32 (a signed i32 in JS: `>>> 0` makes offsets unsigned) or u64 (a
// BigInt), the same in both builds, so this file doesn't care which one it runs.
import { Jit } from './jit.js';

export const STOP = ['budget', 'self_loop', 'exception_loop', 'bus_error', 'divergence']; // machine.Stop
const STATUS = ['ok', 'bad_ram', 'too_large', 'invalid_elf', 'not_aarch64', 'segment_outside_ram']; // main.zig Status
const STATS = ['jitInsns', 'regions', 'blocks', 'bytes', 'failed', 'slow']; // main.zig vm_stat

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

    // Runs about `budget` instructions; returns the stop reason's name.
    run(budget) {
      const stop = vm.vm_run(budget);
      return STOP[stop] ?? `stop ${stop}`;
    },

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
