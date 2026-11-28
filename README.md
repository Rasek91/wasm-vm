# wasm-vm
Run virtual machines in your browser.

## Run
Boot an arm64 Linux kernel (an `Image`, `Image.gz` or EFI zboot `vmlinuz`, e.g. Alpine's
`netboot/vmlinuz-virt`; the stage 5b tests used Linux 6.18 from Alpine v3.24):
```sh
zig build && zig-out/bin/wasm-vm serve --kernel vmlinuz-virt [--initrd initramfs]
```
With Alpine's `netboot/initramfs-virt` it ends at a shell (after looking for boot media for a
while): the terminal takes keyboard input, which goes to the guest's PL011.

Or boot a whole system from a disk image: `wasm-vm image` turns a root filesystem (a directory,
e.g. an extracted Alpine minirootfs with packages, or a disk image) into an ext4 disk cut into
compressed, content-addressed chunks, plus `vm.json` with the kernel, a small initramfs (an `/init`
that loads the disk's modules from `--modules`, the kernel's `/lib/modules/<version>`, and mounts
it) and the command line. The page attaches the disk as virtio-blk and fetches only the chunks the
guest reads; writes stay in memory.
```sh
zig build
zig-out/bin/wasm-vm image --rootfs rootfs/ --kernel vmlinuz-virt \
    --modules rootfs/lib/modules/6.18.60-0-virt --out img/
zig-out/bin/wasm-vm serve --image img/
```
(`--size`/`--free` set the filesystem's size, `--raw` also writes it as a plain file, e.g. for
`e2fsck`; `wasm-vm image` alone lists the options.)

Or run a bare test program:
```sh
zig build && zig-out/bin/wasm-vm serve --bare zig-out/bare/hello.elf
```
The bare test programs in `test/bare` are installed in `zig-out/bare`: `mmu.elf`, `faults.elf`
and `tlb.elf` exercise exceptions, EL0 and the MMU, `excl.elf`, `gic.elf` and `timer.elf` the
exclusives, the GIC and the timers, `spin.elf` (an atomics and spinlock stress test) and
`ipi.elf` (PSCI CPU_ON, IPIs, cross-vCPU code and TLB invalidation) are for `?smp=4`,
`boot.img` boots like a kernel and tests the boot protocol and PSCI, `simd.elf` tests FP and
AdvSIMD, `uart.elf` echoes a line typed into the terminal, and `bench.elf` and
`benchmmu.elf` measure speed with the MMU off and on.
Then open http://localhost:8080. Options:

- `?kernel=<url>`, `?initrd=<url>`, `?append=<command line>` (default
  `console=ttyAMA0 earlycon`), or `?bare=<url>`: what to run instead of what `serve` provides
- `?image=<url>`: an image from `wasm-vm image` (its directory or its `vm.json`); its kernel, initrd,
  command line and RAM are the defaults
- `?ram=<MiB>`: guest RAM (default 256, or the image's)
- `?mem=64`: the Memory64 engine
- `?smp=<n>`: vCPUs, 1 to 8 (default 1), each on a Web Worker of its own
- `?jit=0`: interpreter only, no wasm JIT
- `?check=1`: check mode; a reference interpreter runs in lockstep and the page shows the first
  divergence (one vCPU only)
- `?threshold=<n>`: interpreted runs before a block is compiled (default 1024 for a kernel, 512 for a
  `?bare=` program)

## Test
```sh
zig build test        # unit tests
zig build test-node   # the bare programs on the wasm32 engine in node
```
