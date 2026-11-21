# wasm-vm
Run virtual machines in your browser.

## Run
```sh
zig build && zig-out/bin/wasm-vm serve --bare zig-out/bare/hello.elf
```
Then open http://localhost:8080 (`?mem=64` for the Memory64 engine).
