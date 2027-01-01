// The JIT's host side: the engine's funcref table and `jit_compile`, which turns the wasm module
// the engine emitted into a function in that table.
//
// Every JIT module imports the shared memory (`e.m`) and the engine's FP/AdvSIMD helper
// (`e.s`, the engine export `vm_simd`), and exports its one function (`f`), which
// goes into the table slot the engine chose. (An active element segment would need the table as
// an import, and V8 keeps every instance that imports a table alive with it: a leak, and
// instantiation gets slower with every module.) Compilation is synchronous: the vCPU worker may block, and for small
// modules `new WebAssembly.Module` beats the async API (stage 1 spike). V8 compiles the function
// lazily on its first call.
//
// Works in a worker and in node (test/node/bare.mjs). The table is per worker: every vCPU worker
// has its own Jit, and the engine compiles each vCPU's regions for it alone.

export class Jit {
  constructor(memory, mem) {
    this.memory = memory;
    this.is64 = mem === '64';
    // Starts with room for the engine's own functions (its element segment, 65 entries now) and
    // grows for the regions. wasm64 engines call through a table64, whose sizes are BigInts.
    this.table = this.is64
      ? new WebAssembly.Table({ element: 'anyfunc', address: 'i64', initial: 256n })
      : new WebAssembly.Table({ element: 'anyfunc', initial: 256 });
    this.base = 0;
    this.modules = 0;
    this.failed = 0;
    this.ms = 0;
    this.lastError = null;
    this.helper = null;
  }

  // The engine's exports the modules import (after instantiating the engine).
  link(exports) {
    this.helper = exports.vm_simd;
  }

  // The engine's imports for the table and the compile callback.
  imports() {
    return {
      __indirect_function_table: this.table,
      jit_compile: (ptr, len, index) => this.compile(ptr >>> 0, len >>> 0, index >>> 0),
    };
  }

  // The first free slot after the engine's own functions (its element segment fills 1..n-1),
  // where the JIT's slots start. Call after instantiating the engine.
  reserve() {
    let i = 1;
    while (i < this.length() && this.table.get(this.index(i)) !== null) i++;
    this.base = i;
    return i;
  }

  length() {
    return Number(this.table.length);
  }

  index(i) {
    return this.is64 ? BigInt(i) : i;
  }

  compile(ptr, len, index) {
    const t0 = performance.now();
    try {
      if (index >= this.length()) {
        const grow = Math.max(index + 1 - this.length(), 1024);
        this.table.grow(this.index(grow));
      }
      // slice(): copy the bytes out of the shared memory.
      const bytes = new Uint8Array(this.memory.buffer, ptr, len).slice();
      const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes), { e: { m: this.memory, s: this.helper } });
      this.table.set(this.index(index), instance.exports.f);
      this.modules++;
      return 1;
    } catch (e) {
      this.failed++;
      this.lastError = e.message;
      return 0;
    } finally {
      this.ms += performance.now() - t0;
    }
  }
}

// Whether the multiply-adds of relaxed SIMD (f32x4.relaxed_madd, f64x2.relaxed_madd) round once
// here, as arm64's do: the JIT then emits them for FMADD, FMLA and their like, instead of an
// exact emulation of some hundred operations (src/engine/jit/emit_fp.zig `mulAddFused`). Wasm
// leaves it to the host: with FMA3 or NEON they do, without, they round the product too.
//
// It has to be so in all code the browser makes of a region. So this runs them as a region does,
// on operands from memory, and on constants, which a compiler could compute itself; once at
// first (V8's Liftoff), then for PROBE_MS and in a hot loop, which gets it compiled by TurboFan
// (after 1-6 ms). V8's two compilers also take the instruction by the same rule, if the CPU has
// it (test/node/fma.mjs runs with each of them). A browser without relaxed SIMD refuses the
// module: false, as with any wrong bit.
const PROBE_MS = 6;
const PROBE_LOOPS = 20_000; // in one call

export function fusedMadd() {
  let run;
  try {
    run = new WebAssembly.Instance(new WebAssembly.Module(probeModule())).exports.f;
  } catch {
    return false;
  }
  if (run(1) !== 0) return false;
  const end = performance.now() + PROBE_MS;
  do {
    if (run(PROBE_LOOPS) !== 0) return false;
  } while (performance.now() < end);
  return run(1) === 0;
}

// (func (export "f") (param $loops i32) (result i32)): 0 if x * y + c is `want` in every lane,
// every time.
function probeModule() {
  const bytes = (array) => [...new Uint8Array(array.buffer)];
  const both = (f64, f32) => [bytes(new Float64Array(f64)), bytes(new Float32Array(f32))];
  // What is left of a product that cancels but for its last bit; a tie that only the addend, far
  // below, decides (in single precision also against a sum in double precision); exact ones.
  const x = both([1 + 2 ** -30, 1 + 2 ** -27], [1 + 2 ** -13, 1 + 2 ** -12, -1, 3]);
  const y = both([1 + 2 ** -30, 1 + 2 ** -26], [1 + 2 ** -13, 1 + 2 ** -12, 1, 5]);
  const c = both([-1 - 2 ** -29, 2 ** -100], [-1 - 2 ** -12, 2 ** -60, 1, 7]);
  const want = both([2 ** -60, 1 + 2 ** -26 + 2 ** -27 + 2 ** -52], [2 ** -26, 1 + 2 ** -11 + 2 ** -23, 0, 22]);

  const leb = (n) => (n < 128 ? [n] : [n & 127 | 128, ...leb(n >>> 7)]);
  const sized = (b) => [...leb(b.length), ...b];
  const section = (id, b) => [id, ...sized(b)];
  const simd = (op) => [0xfd, ...leb(op)];
  const load = (offset) => [0x41, 0, ...simd(0x00), 4, offset]; // i32.const 0, v128.load
  const constant = (b) => [...simd(0x0c), ...b];
  const MADD = [0x107, 0x105]; // f64x2.relaxed_madd, f32x4.relaxed_madd
  const loop = [];
  for (const i of [0, 1]) {
    const at = 64 * i; // x, y, c and `want`, 16 bytes each
    for (const operands of [[load(at), load(at + 16), load(at + 32)], [constant(x[i]), constant(y[i]), constant(c[i])]]) {
      // local 1 |= madd ^ want
      loop.push(...operands.flat(), ...simd(MADD[i]), ...load(at + 48), ...simd(0x51), 0x20, 1, ...simd(0x50), 0x21, 1);
    }
  }
  const code = [1, 1, 0x7b, // a v128 local
    0x03, 0x40, ...loop, 0x20, 0, 0x41, 1, 0x6b, 0x22, 0, 0x0d, 0, 0x0b, // loop, br_if --$loops
    0x20, 1, ...simd(0x53), 0x0b]; // v128.any_true
  const data = [0, 1].flatMap((i) => [...x[i], ...y[i], ...c[i], ...want[i]]);
  return new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
    ...section(1, [1, 0x60, 1, 0x7f, 1, 0x7f]), ...section(3, [1, 0]), ...section(5, [1, 0, 1]),
    ...section(7, [1, 1, 0x66, 0, 0]), ...section(10, [1, ...sized(code)]),
    ...section(11, [1, 0, 0x41, 0, 0x0b, ...sized(data)])]);
}
