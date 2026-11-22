# wasm-vm
Run virtual machines in your browser.

## Run
```sh
zig build && zig-out/bin/wasm-vm serve --bare zig-out/bare/hello.elf
```
The bare test programs in `test/bare` are installed in `zig-out/bare`: `mmu.elf`, `faults.elf`
and `tlb.elf` exercise exceptions, EL0 and the MMU, `bench.elf` and `benchmmu.elf` measure
speed with the MMU off and on.
Then open http://localhost:8080. Options:

- `?mem=64`: the Memory64 engine
- `?jit=0`: interpreter only, no wasm JIT
- `?check=1`: check mode; a reference interpreter runs in lockstep and the page shows the first
  divergence
- `?threshold=<n>`: interpreted runs before a block is compiled (default 32)

## Test
```sh
zig build test        # unit tests
zig build test-node   # the bare programs on the wasm32 engine in node
```
