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
