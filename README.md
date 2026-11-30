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
guest reads; its writes go to the browser's OPFS (below), so they survive a reload.
```sh
zig build
zig-out/bin/wasm-vm image --rootfs rootfs/ --kernel vmlinuz-virt \
    --modules rootfs/lib/modules/6.18.60-0-virt --out img/
zig-out/bin/wasm-vm serve --image img/
```
(`--size`/`--free` set the filesystem's size, `--raw` also writes it as a plain file, e.g. for
`e2fsck`; `wasm-vm image` alone lists the options.)

Or boot an OCI (Docker) image. The CLI pulls it ahead of time, since registries don't allow the
browser to fetch from them (no CORS):
```sh
zig-out/bin/wasm-vm image --oci alpine:latest --kernel vmlinuz-virt \
    --modules modloop/modules/6.18.60-0-virt --out img/
zig-out/bin/wasm-vm serve --image img/
```
- Sources: `--oci <ref>` pulls from a registry (`alpine`, `debian:trixie-slim`,
  `ghcr.io/owner/repo:tag`, `name@sha256:...`; Docker Hub if no registry is named) over HTTPS
  with an anonymous token, or with `--auth user:password` / `$WASM_VM_REGISTRY_AUTH` (never
  printed). `--oci-layout <dir>` reads an OCI image layout and `--docker-archive <file.tar>` a
  `docker save` archive (`--tag` picks an image if there are several).
- It picks the `linux/arm64/v8` image from a multi-platform index (`--platform`), checks every
  digest, keeps blobs and decompressed layers (gzip or zstd) in `--cache` (default
  `~/.cache/wasm-vm`), and stacks the layers as a container runtime does (whiteouts, opaque
  directories, owners, modes, hard and symbolic links, device nodes; extended attributes such as
  file capabilities are not kept).
- An image has no kernel or init system: it gets `--kernel`, and the initramfs's `/init` stays
  PID 1. It mounts `/proc`, `/sys`, `/dev/pts`, `/dev/shm` and `/tmp`, sets the hostname
  (`--hostname`, default `wasm-vm`), and runs the image's Entrypoint and Cmd with its Env,
  WorkingDir and User on the console as the controlling terminal (so a shell has job control and
  Ctrl-C). When the command exits, it says with what status and powers the VM off.
- `--shell` runs `/bin/sh` instead, `--entrypoint` and `--cmd` replace the image's (a JSON array,
  or a string for `/bin/sh -c`), and words after `--` on the kernel command line
  (`?append=console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw -- ls -l /`) replace the Cmd at boot.

Or boot a distribution's own disk image (a cloud image: GPT or MBR, raw or qcow2) with its own
kernel, initrd and init system. The CLI converts it to chunks (qcow2 v2/v3 with compressed
clusters and backing files; all-zero clusters aren't stored), and the page's direct loader reads
the partitions (ext4 or FAT, read-only) through the chunks, finds the boot entry in
`extlinux.conf`, systemd-boot loader entries or `grub.cfg`, and boots its kernel (`Image`,
`Image.gz` or EFI zboot), initrd and command line, plus `console=ttyAMA0`:
```sh
zig-out/bin/wasm-vm image --disk debian-13-genericcloud-arm64.qcow2 --cidata seed/ --out img/
zig-out/bin/wasm-vm serve --image img/
```
`--cidata <dir>` adds a second disk, a FAT filesystem labelled `CIDATA` with the directory's files:
a cloud-init NoCloud seed (`meta-data`, and `user-data` with e.g. a password for root) for images
that are configured by cloud-init. `?extra=` replaces the arguments added to the entry's command
line, `?append=` the whole command line, and `?entry=<n|title>` picks another boot entry.

Give the guest a network: `wasm-vm wisp` is a [Wisp](https://github.com/MercuryWorkshop/wisp-protocol)
server (TCP and UDP over one WebSocket), and the page connects to it when its URL has
`#wisp=<url>&token=<token>`:
```sh
openssl rand -hex 32 > token
zig-out/bin/wasm-vm wisp --token-file token     # ws://127.0.0.1:8081/
zig-out/bin/wasm-vm serve --image img/
# http://localhost:8080/?image=/image/#wisp=ws://127.0.0.1:8081/&token=<the token>
```
The guest gets a virtio-net card, and the engine is its network: a user-space TCP/IP stack and NAT
like QEMU's `-netdev user`. A DHCP server gives the guest 10.0.2.15/24, the gateway 10.0.2.2 and
the DNS server 10.0.2.3; the gateway answers ARP and ping. Each TCP connection and UDP flow of the
guest becomes a Wisp stream to its destination, and DNS requests to 10.0.2.3 go to `&dns=<ip[:port]>`
(default 1.1.1.1:53) through the server. The fragment stays in the browser (it isn't sent to the
page's server). The page reconnects when the WebSocket closes (the guest's connections are reset);
the status line and the console say how it's going. IPv4 only; no ICMP beyond the gateway, no
inbound connections. The server decides where the guest may go (`wasm-vm wisp` alone lists its
options: by default no private or loopback addresses).

Share a directory with the guest: with `#share=` in the page's URL the guest gets a virtio-9p
device, and mounts it with 9P2000.L:
```sh
# http://localhost:8080/?image=/image/#share=opfs:mydir      the browser's OPFS directory mydir
# http://localhost:8080/?image=/image/#share=pick            a folder on your disk
mount -t 9p -o trans=virtio share /mnt                       # in the guest
```
`opfs:<dir>` serves a directory of the page's origin private file system (made if it isn't there;
`opfs` alone is `opfs:share`). `pick` shows a button, and the guest boots once you have picked a
folder with it (read and write permission; Chrome and Edge only). `&tag=<tag>` changes the mount
tag (default `share`); it can be combined with `#wisp=` (`#wisp=...&token=...&share=opfs`). The
guest's kernel needs `9p` and `9pnet_virtio` (modules in Alpine's linux-virt, which mount loads
itself). Every file is root's with mode 0644 (directories 0755): chmod, chown and times are
accepted but not kept. No symbolic or hard links, device nodes or extended attributes, and a file
removed while the guest has it open is gone at once. OPFS files are read and written
synchronously by vCPU 0's worker; a picked folder goes through the slower asynchronous File System
Access calls, and a file's writes reach the disk when the guest closes it or calls fsync.

Give the guest a screen: with `#display=` in the page's URL it gets a virtio-gpu (2D, one
scanout) shown on a canvas above the terminal, and a virtio-input keyboard, tablet and mouse fed
from the canvas:
```sh
# http://localhost:8080/?image=/image/#display=1           1024x768
# http://localhost:8080/?image=/image/#display=1280x800    that mode (64x64 to 2560x1600)
# http://localhost:8080/?image=/image/#display=auto        the size of the page, following it
```
Click the canvas to type into it. The pointer is an absolute tablet. "Lock mouse" locks it and
sends relative moves instead (Esc unlocks), for programs that want a mouse. The guest's kernel needs
`virtio-gpu`, `virtio_input` and `evdev` (modules in Alpine's linux-virt). The kernel command line
gets `console=tty0` first, so its messages and fbcon's text console (tty1) show on the canvas.
ttyAMA0 stays the console in the terminal. Weston runs with its drm backend and the pixman renderer,
started by seatd-launch. There is no 3D (no virgl) and no EDID. The guest's frames reach the canvas
once per animation frame: only the rectangle that changed is copied out of the shared memory.

Disk writes go to an overlay in the browser's origin private file system (OPFS), one per disk.
An overlay is keyed by the disk's content (its chunk list in `vm.json`), so a rebuilt image starts
with a fresh one. Reads look in the overlay first, then in the chunks. The overlay is made durable
when the guest flushes (`sync`) and when the page is hidden or closed. `#reset` in the URL (or the
"Reset disk" button) discards the image's overlays and snapshots before it starts. `?overlay=0`
keeps the writes in memory only. If another tab already has the disk, this one keeps its writes
in memory and says so in the status line. Overlays and snapshots live under `wasm-vm/` in the
origin's OPFS. An overlay's file only grows: chunks that a resume or a deleted snapshot left behind
aren't reused until the overlay is reset.

Snapshots save the running machine to OPFS: every vCPU's registers and timers, the RAM pages that
aren't zeros, every device's state (GIC, UART with its FIFOs, RTC, virtio queues, the display's
buffers) and the disks' overlay indexes. The "Snapshot" button (or `window.vmSnapshot.take()`)
pauses the vCPUs for a moment to take one. "Snapshots" lists them, with Resume and Delete.
`?resume=1` resumes the image's latest snapshot instead of booting, and `?resume=<id>` resumes a
given one. The page must have the same image, devices, vCPUs, RAM and engine build. `?mem`, `?smp`
and `?ram` default to the snapshot's, and the engine says what doesn't match. After a resume:
- The disks are back to what they were at the snapshot. Writes made after it are dropped.
- The network starts over. TCP connections the guest had open get resets, and UDP flows are gone.
  The guest keeps its address and DHCP lease, since the network always hands out the same ones.
- The shared directory's open files are reopened by path the next time the guest uses them. A file
  the host removed or renamed in the meantime gives an error.
- The guest's clock continues from the snapshot's time, so its wall clock lags behind by however
  long the snapshot sat (`hwclock -s` or NTP fixes this; the RTC reads the real time).
- Check mode (`?check=1`) has no snapshots.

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
- `?entry=<n|title>`, `?extra=<args>`: with a full disk image, the boot entry (default: the boot
  config's default) and the arguments added to its command line (default: the image's)
- `?ram=<MiB>`: guest RAM (default 256, or the image's)
- `?mem=64`: the Memory64 engine
- `?smp=<n>`: vCPUs, 1 to 8 (default 1), each on a Web Worker of its own
- `?jit=0`: interpreter only, no wasm JIT
- `?check=1`: check mode; a reference interpreter runs in lockstep and the page shows the first
  divergence (one vCPU only)
- `#wisp=<ws:// or wss:// url>&token=<token>&dns=<ip[:port]>`: the guest's network through a
  Wisp server (above); without it the guest has no network card
- `#share=opfs[:<dir>]|pick&tag=<tag>`: a directory shared with the guest over virtio-9p (above);
  without it the guest has no shared directory
- `#display=1|<width>x<height>|auto`: a display and a keyboard, tablet and mouse (above); without
  it the guest has neither
- `?overlay=0`: disk writes stay in memory instead of OPFS (no snapshots then)
- `?resume=1|<id>`: resume the image's latest snapshot (or snapshot `<id>`) instead of booting
- `#reset`: discard the image's disk overlays and snapshots before starting
- `?threshold=<n>`: interpreted runs before a block is compiled (default 1024 for a kernel, 512 for a
  `?bare=` program)

## Test
```sh
zig build test        # unit tests (and the disk overlay's, in node)
zig build test-node   # the bare programs on the wasm32 engine in node
```
