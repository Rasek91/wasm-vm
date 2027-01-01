# wasm-vm
Run virtual machines in your browser: an aarch64 full-system emulator written from scratch in Zig
and compiled to WebAssembly. It boots arm64 Linux in a Chrome tab with several vCPUs (a Web Worker
each, on one shared memory), a JIT to wasm, virtio disks, a network through a Wisp server (or HTTP
and HTTPS through the page's own fetch(), no server needed, or the page joining your Tailscale
tailnet), a shared folder and a display, and
keeps disk writes and snapshots in the browser (OPFS). The `wasm-vm` command line tool serves the
page, builds disk images, and is the Wisp server and a CORS proxy for the fetch network and the
page's OCI pull.

## Build
Needs [Zig](https://ziglang.org) 0.16.0; the tests also need node 22 or later, and `zig build e2e`
Chrome or Chromium. The Tailscale network's `tailnet.wasm` needs [Go](https://go.dev) (the version
in `src/tailnet/go.mod`, 1.27.5; an older `go` fetches it), and so does `build/site.sh`.
```sh
zig build               # everything into zig-out/ (ReleaseSafe; -Doptimize= for another mode)
```
- `zig-out/bin/wasm-vm`: the command line tool, a static Linux binary (x86_64; another with e.g.
  `-Dtarget=aarch64-linux-musl`). `zig build cli` builds only this.
- `zig-out/web/`: the page (`index.html`, the start page; `console.html`, the console; their scripts and styles, `vendor/`, the service worker `sw.js`),
  `fetchnet.wasm` (the fetch network's end in the page, below), `ocipull.wasm` (the page's OCI
  pull, below), `diskfile.wasm` (its reader of qcow2, VMDK, VDI, VHD and VHDX files, below) and the
  two engine builds: `engine32.wasm` (wasm32, up to 3 GB of guest RAM, the faster) and
  `engine64.wasm` (Memory64, up to 15 GB, slower by its bounds checks). `-Dmemory=32` or `-Dmemory=64` builds only one; the page
  picks one with `?mem=`. The engines are about 1.6 MB each, and reproducible: the same commit and
  Zig version give the same engines, byte for byte, in any checkout's directory, on any machine
  and on CI, so snapshots move between them. They go out without their DWARF debug info (it has
  the checkout's path) and without the numbers the compiler gives to anonymous functions' names
  (they change with the number of CPUs): build/wasm-reproducible.zig. `-Doptimize=Debug` builds
  keep both, for DevTools.
- `zig-out/bare/`: the bare test programs (below).

`build/tailnet.sh` adds `zig-out/web/tailnet.wasm`, the Tailscale network's end in the page
(`#net=tailscale`, below; Go, src/tailnet/), with the Go toolchain's `wasm_exec.js` that loads it
and `tailnet-licenses.txt` (the licences of the modules in it). Tailscale's version is pinned in
src/tailnet/go.mod (and every module's checksum in go.sum), and the build is reproducible: the same
Go and source give the same bytes in any directory (CI builds it twice and compares). It is about
28 MB (6.5 MB with gzip, as GitHub Pages sends it), within its budget of 32 MB and 8 MB, which the
script checks; the page loads it only for `#net=tailscale`.

The site, what GitHub Pages serves (below), is the page with a demo image:
```sh
build/site.sh [<dir>]   # into zig-out/site: zig-out/web, the demos in image/ and desktop/, bare/, registry/
```
It downloads Alpine Linux for aarch64 from the Alpine mirror (build/demo-image.sh, kept in
`~/.cache/wasm-vm/demo`), builds the demo image with `wasm-vm image` and the desktop demo next to
it (`desktop/`, below: `DEMO=desktop build/demo-image.sh`, kept in `~/.cache/wasm-vm/desktop`),
builds the demo OCI image (build/demo-oci.sh: Alpine's minirootfs as a one-layer linux/arm64
image, `alpine:3.24`, as an OCI image layout in zig-out/oci/alpine) and puts it into the site's
static OCI registry, `registry/` (build/static-registry.sh, below), records each demo's boot set
(`image/boot-chunks.json`, `desktop/boot-chunks.json`, and `desktop/boot-chunks-xfce.json` for
XFCE: the disk chunks its boot reads up to the shell prompt (the desktop's: up to its desktop), in order, from a boot of the image just built in headless Chrome, `zig build e2e --
--record`; skipped without Chrome or with `RECORD_BOOT=0`), makes the demo's prebuilt boot snapshot
(`image/boot-snapshot.snapshot` and `.json`, below: `zig build e2e -- --boot-snapshot`, 2 vCPUs;
skipped with them, or with `BOOT_SNAPSHOT=0`), and checks GitHub Pages'
limits: every file under 100 MB and the site under 1 GB (it is about 470 MB, 7500 files: the demo
78 MB with its boot snapshot, the desktop demo 350 MB). The demo images are reproducible: the same APKINDEX (the
branch's packages at the time) gives the same image, byte for byte, on any machine (times are
clamped to the newest package's build time). The image keeps the index it was built
from, `image/APKINDEX.tar.gz`, and `image/SOURCES.txt` has its sha256 and version (e.g.
`v3.24.4-272-g271f7eddc5f`); those of its other repositories are next to it,
`APKINDEX-community.tar.gz` and the desktop demo's `APKINDEX-testing.tar.gz`. To build an older demo again exactly
(the site's, or one pulled from ghcr.io, below), give build/demo-image.sh (or build/site.sh) its
index, with the commit of wasm-vm it was built with (`DEMO=desktop` for the desktop demo; the
other indexes are taken from next to the first):
```sh
ALPINE_INDEX=<image dir>/APKINDEX.tar.gz build/demo-image.sh <out dir> [work dir]
```
Its packages come from the work dir if they are there (`apk/`), else from the mirror, which keeps
only the branch's latest versions: a package that has since been updated is gone from it.

Everything from the mirror is checked before it is used, so a mirror can't put anything of its own
into the demos (build/alpine.sh; it says where the keys are from): the index's signature (a given
`ALPINE_INDEX`'s too) with Alpine's public keys, `build/alpine-keys/`, every package, also one from
the work dir, against the index, and the minirootfs against its SHA-256 in the script. What doesn't
match stops the build. It needs python3 and openssl.

Tests:
```sh
zig build test          # unit tests (and the disk overlay's, in node)
zig build test-node     # the bare programs on the wasm32 engine, the fetch and Tailscale networks, in node
(cd src/tailnet && go test -tags unit ./...)   # the Tailscale network's Go side
build/alpine-test.sh    # the checks of the demo images' downloads from Alpine
build/site.sh && zig build e2e   # the demo in headless Chrome, with a network (needs the internet)
```
`zig build e2e` starts `wasm-vm serve` with the page and zig-out/site/image and `wasm-vm wisp` with
a fresh token and the default egress policy, launches headless Chrome on a fresh profile and drives
it over the DevTools protocol (test/e2e, on the WebSocket client in src/websocket/client.zig)
through these scenarios (`-- --only <list>` runs some of them, `--part 1/2` and `--part 2/2` half of
them each; each also runs alone, on a page of its own; about 12 minutes for all of them on
GitHub's runners; every page but `prebuilt`'s has `?fresh=1`, so it boots):
- `prebuilt` (first, on the fresh profile): the page with no options resumes the image's prebuilt
  boot snapshot (skipped where the image has none), the guest's clock is the host's, the kernel saw
  the VM generation ID's interrupt once, and a second visit (after `#reset`) reads other bytes from
  `/dev/urandom` than the first.
- `boot`: the shell prompt with `#wisp=`, `uname -a`, http:// and https://example.com with `wget`,
  and the bar and the page's event log say the page is connected to the Wisp server.
- `ports`: an HTTP request to a port of this machine that `wasm-vm wisp` publishes is answered by
  `nc` in the guest, and reset once nothing listens there.
- `apk`: `apk update`, every package of `/etc/apk/world` installed (`apk info -e`), `apk add less`
  installs only less (no upgrade, reinstall, replace or purge), `apk audit --system` (also with
  `--check-permissions`, owners and modes, on the disk: `/bin/bbsuid`'s 4111) and `apk fix` find
  nothing to do.
- `overlay`: a file written and synced, the page reloaded: the file is still there, the disk's
  overlay in OPFS.
- `input`: keys typed into the terminal while every vCPU is busy (`yes`): their echoes take a few
  milliseconds, not a run slice's 20.
- `full`: the browser's quota used up while the guest writes: the machine pauses, and once there's
  room again Retry goes on, the file is whole (also after a reload) and the guest saw no error.
- `reboot`: a file written and synced, `reboot`: the machine starts again in the same tab, back
  at the prompt with the file there and the network up, the PC printed unsigned; then `poweroff`
  and the "Power on" button: the same.
- `agent`: the page shows the address the guest has, which the image's QEMU guest agent told it, its
  "Guest" panel runs `uname -m` and copies a file to the guest and back, and "Power off" while a
  command runs in the shell shuts the guest down through the agent alone.
- `power`: the "Power off" button while a command runs in the shell and the agent is stopped: the
  power button alone shuts the guest down, and after "Power on" a file written just before, not
  synced, is there.
- `snapshot`: a shell variable and a file, a snapshot (`window.vmSnapshot.take()`), a file written
  after it; `?resume=1`: the variable is back and the later file gone, and what is written then is there
  after a reload. Then as if the page had been
  updated since: the snapshot of another engine build resumes too, and from one with another layout
  "Restore the disk only" boots with the disk as it was. Then automatic snapshots, every few seconds:
  one after each change, the older one deleted unless it got a name.
- `pause`: "Pause", and the instruction count stands still, also once the tab was hidden and shown
  again; then "Suspend" and a reload: the same shell process goes on, and the saved state is gone;
  then "Force off" while a snapshot is taken, a snapshot of the machine that is off, which gets a name
  in "Snapshots", "Power on", and "Restore disk only": the disk is as it was in the named one. What was
  there before is saved first, and the disk goes back and forth between the two.
- `vms`: a file in the image's default VM and another in a second VM of the same image
  (`?vm=<id>`): after reloads each has its own only; then the start page in another tab shows the
  first one as running, clones the second and renames it, and the clone, started, has its file, but
  writes, random numbers and a MAC address of its own; then the second and the clone are deleted.
- `file`: a raw disk image made from the image (a partition with its kernel, one with its disk),
  dropped on the start page: it boots, a file written there is there after a reload, and the image on
  disk is as it was; with one byte more in it the page refuses it. The same disk as a qcow2 image
  boots too. Then the raw image copied into the browser, and the copy gone with its machine.
- `disks`: the start page adds a blank disk of 1 GiB to a VM that is off: the guest makes a
  filesystem on `/dev/vdb`, and a file on it is there after a reload; then the start page enlarges the
  VM's first disk, and `resize2fs` grows the filesystem on it.
- `iso`: a small ISO 9660 image with the image's system on it, dropped on the start page: a new machine
  with a blank disk, or into a VM that is off, which starts from it: the guest mounts it, the hashes
  of its files are right, and writes to it are refused; a snapshot with it resumes and reads on; while
  the machine runs the guest ejects it, and mounts another one that the page inserts; without the first
  one its snapshot says which file it wants; then the image as a copy in the browser, after a reboot
  "Start from the disk", and the copy gone with its machine.
- `export`: a file in a VM, whose disk the start page exports as a qcow2 image with that file in it, and
  the whole VM as a download; the VM is deleted, the download dropped on the start page, and the
  machine made of it has the file, and no shared folder, and what it copies waits behind the
  Clipboard button.
- `share`: `#share=opfs:<a fresh dir>`: the page adds a file to the shared folder (as "Files" and
  a drop do), the guest reads it where the demo mounts the share (/root/share) and writes one, and
  the page lists and reads that. Then a folder is dropped on the page: the guest finds the same
  SHA-256 hashes; dropped again, the page asks about the files that are there; and the guest's tar
  unpacks its download to the same tree, with the mode and the link the guest gave it. And two more
  folders are shared while the machine runs, one of them read-only, and removed with a file of it open.
- `sound`: `aplay` of a sine of 4 s, a WAV file the page put into the shared folder: it takes 4 s, and
  the page plays it along, which isn't silence; "Mute" mutes it.
- `microphone`: `arecord` of 3 s from the browser's fake microphone, which beeps: silence, and the
  browser isn't asked, until "Mic" in the bar is clicked; then it isn't silent; another click stops
  it and the guest records silence again.
- `display`: `#display=1`: fbcon on virtio-gpu, the canvas shows text, and a command typed on the
  canvas (keys through the virtio keyboard to tty1's shell) writes to the serial console and
  redraws the canvas; what the guest copies before that waits behind the Clipboard button, after
  it it's on the browser's clipboard. On the desktop demo the desktop comes up by itself instead (the page's
  `window.vmDesktop`), its weston-terminal's window covers the screen and a command typed on the
  canvas reaches its shell (typed again after a Ctrl+U if it didn't come back); then `#desktop=0` alone (the image's own display): no Weston, tty1 as above.
  `--desktop xfce` does the same with XFCE (`#desktop=xfce`): the page says XFCE is up, and the
  keys reach xfce4-terminal's shell.
- `link`: a link with another site's image asks first, with nothing fetched from that site, and
  Cancel starts nothing; the site's own image and the start page's Start don't ask.
- `bigram`: a machine with 6 GiB of RAM (`?ram=6144`, so engine64) fills 5 GiB of it with files,
  their checksum is right, and right again from a snapshot of it. Without `--only` it runs with
  `--mem 64` only, and where 12 GiB of memory are free.

It waits for what it checks (the prompt, a marker after each command, the page's state), with
no fixed sleeps, and exits 1 on a failure, with the guest's output and the servers' and the
browser's logs.
- The browser is `$CHROME`, else the first of `google-chrome`, `chromium` and similar names on the
  PATH; `$CHROME_FLAGS` adds flags (e.g. `--no-sandbox` where Chrome can't use its sandbox).
- `-De2e-image=<dir>` boots another image, `-De2e-root=<dir>` serves another page directory, and
  `-De2e-root=zig-out/site -De2e-image=` boots the site as it is (its `image/`).
- Options after `--`: `--only <scenario,...>`, `--mem 64`, `--smp <n>`, `--desktop weston|xfce`
  (the desktop the display scenario, and `--record-display`, asks for), `--timeout <s>` (default
  900), `--keep` (keep the profile, the token and the logs), `--serve-port`, `--wisp-port` and
  `--devtools-port` (default: free ones the system picks), and `--url <url>` to open a page served
  by something else, e.g.
  `python3 -m http.server -d zig-out/site 8000` and `--url http://127.0.0.1:8000/`: without the
  COOP/COEP headers the page is isolated by its service worker, `sw.js` (it says which).
- `--boot-snapshot <dir>` runs no scenario: it boots the page (`?fresh=1`, with `--mem` and
  `--smp`, no network) to the shell prompt, takes a snapshot and writes its export and what the
  page needs to resume it by default to `<dir>/boot-snapshot.snapshot` and `.json` (build/site.sh,
  above). `--record <file>` likewise writes the boot set.
- `--oci <ref>` boots an OCI image (`#oci=<ref>`, no network) instead of the scenarios and checks
  `uname -a` and `/etc/os-release`, e.g. from the site's own registry:
  `--url http://127.0.0.1:8000/ --oci http://127.0.0.1:8000/registry/alpine:3.24`.
- The live site: `zig build e2e -- --url https://rasek91.github.io/wasm-vm/`, and
  `--oci https://rasek91.github.io/wasm-vm/registry/alpine:3.24`. The Wisp server runs on your
  machine: a page on https may open ws:// to 127.0.0.1, but Chrome asks the user first whether a
  site from the internet may reach the local network; the e2e browser runs with that check off
  (`--disable-features=LocalNetworkAccessChecks`).

CI: `.github/workflows/ci.yml` checks the formatting, builds both engines and runs `zig build test`
and `zig build test-node`, and for src/tailnet/ `gofmt`, `go vet` (for the host and for js/wasm),
the Go unit tests with the race detector, and `build/tailnet.sh` twice from two directories (the
same bytes). `.github/workflows/pages.yml` builds the site and runs `zig build e2e`
on it (every scenario in engine32 from a static server through the service worker, also `#oci=`
from the site's registry there and `boot`, `apk` and `display` (Weston's, then XFCE's) on the
desktop demo, and every
scenario in engine64 with 2 vCPUs from `wasm-vm serve`), on pull requests too; it pushes the demo
images to ghcr.io, deploys the site from main and runs `zig build e2e` against the deployed site
(every scenario in engine32, `boot` and `snapshot` in engine64 with 2 vCPUs, `#oci=` from its
registry, and `boot` and `display`, Weston's and XFCE's, on the desktop demo). `.github/workflows/wisp.yml` builds
the Wisp server's container for amd64 and arm64, pushes it to ghcr.io and runs each on a runner
of its architecture; main's and a version tag's get a GitHub attestation, and `deploy/pi/setup.sh`
installs them there. `.github/workflows/ghcr-cleanup.yml` lists the old versions on ghcr.io and
deletes them once that is turned on. (Deploy, below.)

## Usage
### The demo
The site (`build/site.sh`, or GitHub Pages once deployed, see Deploy) opens with its start page
(`index.html`): the virtual machines in this browser, and every setting of one before it starts;
"Start" opens its console (`console.html`), which boots the demo when its URL names nothing else:
Alpine Linux v3.24 (busybox, OpenRC, bash, curl, ssh) with root logged in on the console.
```sh
build/site.sh && zig-out/bin/wasm-vm serve --root zig-out/site          # http://localhost:8080/
openssl rand -hex 32 > token && zig-out/bin/wasm-vm wisp --token-file token
# http://localhost:8080/: Network: Wisp, ws://127.0.0.1:8081/ and the token    with a network
```
The start page lists the machines, the one that ran last first, each with its state (off; running,
or open but not running, in another tab; suspended: Resume goes on from there), its image, and the
site or registry it's from if that isn't this site, the storage it takes in the browser and when it
last ran. Start opens it with its settings (if its tab closed while it was hidden, "Resume where you
left off" beside it goes on from the automatic snapshot of then), Settings shows them below, Snapshots
lists its snapshots, to resume, name or delete, and takes one of the disk of a machine that is off, Clone
makes a copy of it under another name, Export saves it or a disk of it as a file, Rename changes its
name, and Delete removes it after a
question that says what goes: what it wrote to its disk, its snapshots and its settings. A machine
that is open in a tab can't be deleted, and only a snapshot of it can be cloned or its disk exported. When the site
has another image than the one a machine was made from, the list says so: what it wrote doesn't fit
the new disk, so it can't start or be cloned.

"New VM" (open by itself while there is none) has presets (the terminal, the desktop, the desktop
with OpenGL, the full desktop with XFCE, a build box: engine64, 4 CPUs and 2 GiB running while
hidden, check mode, which makes no machine of its own), "Install from an ISO", another image by its URL,
and a disk file of your computer (both below), each to start at once or to name and change first. The first machine of an
image is its default one, which its link opens too; the next ones have a disk of their own beside
it, and so has one with a bigger disk or one more.
"Create without starting" only puts it into the list. The settings are in groups: the machine (for a
new one its name, the image: the demo, the desktop demo or another image's URL, and the disk's size;
its disks: Add disk, Enlarge, Remove, Insert CD/DVD image, Eject; RAM, CPUs, the engine, engine32 or engine64 (`?mem=64`), and
the JIT), the display (off or on, its size, its 3D, the keyboard layout, the desktop at boot:
Weston, XFCE or none), the network (none,
the web only, a Wisp server's URL and token and the ports that lead into the guest, Tailscale with
an auth key or its login, exit node and host name), storage (the shared folder, Reset disk), how it
starts (as usual, which is the prebuilt boot snapshot where it applies, the page says whether; boot
fresh; resume one of the image's snapshots in this browser, listed with their engine, vCPUs, RAM and
devices, to resume or delete) and the advanced ones (running in the background, the boot's prefetch,
the clock's catch-up, check mode). It shows the console's URL for them, to copy, bookmark or share,
and what the choice means (a fast start or not, and why; a phone's RAM; a browser without WebGPU).
The settings are remembered per machine in the browser (if there are none, and it's the one that was
started last, from a link, it starts with that link's options again, but for one-shot options and
secrets). The page's URL with any option (`/?image=desktop/`, `/#wisp=...`, old links and bookmarks)
goes straight to the console with them, so links keep working; the console's brand and its Settings'
"Start page" go back to the start page with the console's settings. No secret is ever in a URL: a
Wisp token stays in the browser's storage (the tab's sessionStorage, and with the remembered
settings), for its server only, and goes to the server only in the WebSocket's handshake; a
Tailscale auth key stays in the tab (sessionStorage), for its coordination server only. An old
link's `&token=` or `&authkey=` still works: the console takes it out of the address bar at once,
and uses it once you have accepted the link, if it asks (below; for an `&authkey=` it does).

A link can ask for a machine that isn't the site's: the console then says what it runs, from where,
with which network and shared folder, before it fetches anything of it, and starts it only on
"Start" (or "Start without my files": with an empty folder of its own). It asks about an image,
kernel, snapshot (`?import=`) or input log of another origin, an OCI image, a command line or
command in the link (`?append=`, `?extra=`, `&cmd=`, `&entrypoint=`), a Wisp server, CORS proxy or
Tailscale control server you haven't used, ports into the guest that aren't in that machine's
settings, and a shared folder other than the default one. (No link adds or names a machine's further
shared folders; if the machine it starts has some, the dialog lists them.) Each is asked about once: the browser
remembers the origins (for an OCI image, the repository) and what they were given; Settings lists
them ("Accepted from links"), to remove. The site's own images start at once, and so does what you pick on the start page or in Settings. The same dialog asks, every
time, before a link touches your own machine: `#reset` (it deletes the machine's disk writes and
snapshots), `?import=`, `?resume=` and `?restore=` (the disk goes back to the snapshot). The page's
own buttons don't ask again, nor does loading a page again that hasn't finished resuming. (A test that opens such a URL
sets `window.vmLinkAllowed = true` with a script before the page loads: nothing in a URL can.)

The console is laid out like a server's remote console (a BMC's, iLO's or a VNC viewer's): the
header has the machine's power state (starting, running, paused, suspended, stopping, rebooting,
off) and its power controls: "Pause" and "Suspend" (below); "Power off" and "Reboot" ask the guest,
which shuts down cleanly (below), "Reset" restarts the machine at once and "Force off" turns it off
at once (both as a PSCI reset or power off would: the disks keep what was written, nothing is lost
but what the guest hadn't written yet; they ask first), and "Power on" starts it again, all in the
same tab.
"Power off" and "Reboot" ask the QEMU guest agent first, if it runs in the guest (below). Without
one, or if the guest is still on 60 s later, "Power off" presses the machine's power button: the
`KEY_POWER` of a virtio-input keyboard, which every machine has, also without a display.
systemd-logind powers the guest off at it without any setup, and so does busybox's `acpid` (on
Alpine `rc-update add acpid`; the demos run it). The guest gets 30 s, counted down in the status
line. If it is still on then, or has no `virtio_input` driver, the page runs `poweroff` in a shell
(`reboot` for "Reboot", which has no button): one of its own on a terminal port nobody opened, else
on the console at a prompt. Without a shell to run it in it says so and offers "Force off".

A guest with the QEMU guest agent (the package `qemu-guest-agent` of Alpine, Debian, Ubuntu, Fedora
and others; the demos have it) tells the page about itself: the bar at the bottom shows its IP address
(its title: the system, the kernel, the host name and every interface). The agent shuts the guest
down or reboots it cleanly, and after a resume the page sets the guest's clock through it, if that is
still more than 2 s off. The agent finds its port, `org.qemu.guest_agent.0` on the machine's
virtio-console, by itself where udev runs; on Alpine without udev, name it in
`/etc/conf.d/qemu-guest-agent`: `GA_PATH=/dev/vport<n>p3` (`ls /dev/vport*`). It runs as root in the
guest and does what the page asks, as on any host. What it answers is only shown as text
(web/agent.js). A machine that resumes a snapshot from before it had this port gets it at
its next boot; check mode has none.

"Guest" runs a command through the agent, in `/bin/sh` as root, and shows its exit code and what it
printed (the last 100,000 characters; the agent itself keeps 16 MiB); "Stop" ends it. The same panel
copies one file from the guest ("Get file") or to it ("Send a file", in place of one already there
only if you say so), with its progress and "Cancel", without a shell, a shared folder or a network.
Fedora, RHEL and others block these commands in the agent's settings; the page then says so: allow
them in the guest's `/etc/sysconfig/qemu-ga` and restart `qemu-guest-agent`. Only a click in the
page starts any of this, never a link. Scripts in the page have the same as functions,
`window.vmAgent`: `.ready`, `.info`, `.refresh()`, `.shutdown('powerdown' or 'reboot')`,
`.run(command, { input, signal })` (gives `{ code, signal, out, err, truncated }`),
`.readFile(path, { signal, progress, max })` (a Blob, 1 GiB at most) and
`.writeFile(path, data, { signal, progress })`, with an `AbortSignal` to cancel.

The bar at the bottom shows what the machine is doing, the engine, vCPUs, RAM, MIPS, the disk's
downloads, the time since the start and the status line; the network's badge is in the header. What
it's doing is an icon each for the CPU, the disk, the network (with its state) and the shared folder,
filled while there's activity (the CPU's from 10 % of a vCPU), with the details as a tooltip. They and
the "Performance" tool open a panel with graphs of the last 60 s or 10 min: each vCPU, the disk's and
the network's bytes a second, and the screen's frames. They're drawn from what the workers tell the
page anyway, and only while the page is visible: the time it was hidden, and the time the machine was
paused or off, is a gap in the lines. "Log" opens the event log: the
boot's milestones, power, snapshots and the network's connects, disconnects and errors (a Wisp
server's refused token or origin, an unreachable server, Tailscale's refused key, ...), with a
filter, Copy and Save; an error also shows a notice and a count on the button. The console, the
screen and the extra terminals are tabs, each closable (its ×, or Delete on the focused tab) and
opened again from "+" (a closed terminal's shell goes on); with every tab closed the page says so
and offers them. The other tools (Settings, Fullscreen, Screenshot, Files, Snapshot, Snapshots,
Export, Import, logs, offline, Performance, Storage, Reset disk) are icons in the header (a menu where it has no
room for them, as on a phone), and the light or dark theme is a button there and on the start page
(dark by default, remembered).
Its disk writes stay in the browser ("Reset disk" starts over). With a network,
`wget -qO- https://example.com` works in the guest, and so does apk: the image is built as apk
would install its packages (build/demo-image.sh writes the apk database from the packages
themselves: `/lib/apk/db/installed`, `scripts.tar.gz`, `triggers`, `/etc/apk/world`), so
`apk update && apk add <package>` installs just that package and what it needs, `apk info` lists
what is installed, and `apk audit --system` and `apk fix` find nothing to do (`apk audit` lists the
configuration files the demo changed: `/etc/inittab`, `/etc/shadow`, ...; `--check-permissions`
adds only the filesystems mounted at boot, `/proc`, `/sys`, `/dev/shm` and `/run/lock`, as on any
Alpine). The disk is a 2 GiB filesystem with about 1.9 GiB free, room to work: `apk add build-base
python3 git` (gcc, make, Python and git, about 300 MiB) fits with 1.6 GiB to spare. Its free space
costs nothing to download (all-zero chunks aren't stored) or to keep: the browser stores only the
chunks the guest writes (`DISK_MIB=<MiB> build/demo-image.sh` builds another size). apk needs
`#wisp=`, or under `#net=fetch` a CORS proxy: the page can't read Alpine's
mirrors by itself (they send no CORS headers), so `wasm-vm cors-proxy` relays them
(`#net=fetch&proxy=http://127.0.0.1:8082/`, below). With `#display=1` fbcon shows on the canvas and root is logged in
on tty1 there too (the image's wasmvm-boot service loads the modules of the devices the page gives
the guest). Its OpenRC starts only what the VM needs: /dev, /sys, the drivers, the clock as the
kernel set it from the RTC, the hostname, syslog and networking (eth0 when there is a network card).

The first visit downloads about 16 MB before the shell prompt (GitHub Pages gzips what it serves):
the engine, the kernel (8.6 MB: linux-virt's Image compressed with zstd, instead of the 10.4 MB
of its zboot file's gzip), the initrd, and the disk chunks the boot reads (about 6 MB). The status
line shows each download with how much of how much has arrived and a bar behind it
("downloading kernel: 3.4 of 8.6 MB (39%)"), then the disk's "N MB fetched" while it boots; a visit
within 10 minutes takes them from the browser's cache, a later one only checks them. Once the kernel
and initrd are in, the page fetches the chunks the boot will read (the image's `boot-chunks.json`,
recorded by the site build from a boot to the prompt; with `#desktop=xfce` its
`boot-chunks-xfce.json`) 8 at a time, ahead of the guest, so the boot
hardly waits for the disk; a list from an older image skips the chunks that changed, and an image
without one boots as before. Later on, when the guest reads a file (or several at once) in sequence,
the page fetches up to 8 of the next chunks ahead of it too (5 from an http:// server), except in
check mode.

The desktop demo (`?image=desktop/`, opt-in: the default stays the small one) adds a graphical
session and 3D to it, for the display below: Alpine Linux v3.25 with Weston, Mesa with its virgl
driver, `eglinfo`, kmscube and glmark2-es2-wayland, and 1 GiB of RAM. On the live site:
https://rasek91.github.io/wasm-vm/?image=desktop/ (2D), or
https://rasek91.github.io/wasm-vm/?image=desktop/#display=1&gpu=virgl with 3D (it needs WebGL 2).
It boots straight into its desktop: the image has a display by default (its `vm.json` says
`"display": "auto"`, so `?image=desktop/` alone is `#display=auto`, as large as the page, but for a new
machine on a phone, which gets 1024x768; `#display=0` turns it off), and
with a display Weston starts by itself at boot, root's, with a maximized weston-terminal open
(more from the panel's icon), next to the console's login: the serial console in the terminal below
logs root in as before, and "+ Terminal" opens more shells. With `&gpu=virgl` the desktop uses
Weston's GL renderer (3D clients such as `glmark2-es2-wayland` then render with virgl), else the
pixman renderer. `#desktop=0` (e.g. `?image=desktop/#display=1&desktop=0`) keeps it off: the
display shows the kernel's console (tty1), and `weston.sh` (pixman) or `weston-gl.sh` (GL) on the
console start Weston by hand, as before. In the guest, `rc-service desktop stop` stops the
desktop (e.g. for `kmscube`, which wants the display to itself) and `rc-service desktop start`
starts it again; its logs are /tmp/desktop.log, /tmp/weston.log (weston-gl.log with the GL renderer)
and /tmp/weston-terminal.log. The
page says when the desktop is up (the status line; `window.vmDesktop`, a `vm-desktop` event:
Weston's clipboard module, below, said hello). Its motd says what to try: `eglinfo -B -p gbm`
(`virgl (wasm-vm WebGL 2)`) and `glmark2-es2-wayland`, from the console or a weston-terminal.
With `&gpu=venus` (WebGPU) it has Vulkan too: `vulkaninfo --summary`, and `vkcube --wsi wayland`
on the (pixman) desktop. The image is 350 MB (chunks compressed; Weston alone was 178 MB), but
like any image it is fetched as the guest reads it: about 24 MB to the shell prompt and Weston's
desktop (its boot set has the desktop's chunks too; XFCE's, `boot-chunks-xfce.json`, about 43 MB), then about 70 MB more the first time a program loads Mesa (its Gallium
library and LLVM: at boot with `&gpu=virgl`, for Weston's GL renderer). Its disk is a 4 GiB
filesystem with 3.1 GiB free, and Firefox is installed (`firefox` from a terminal on the desktop).

XFCE, a full desktop, is in the same image, picked instead of Weston on the start page (Desktop:
XFCE, or the "Full desktop (XFCE)" preset) or in the console's Settings, remembered for the
image: `?image=desktop/#desktop=xfce` (https://rasek91.github.io/wasm-vm/?image=desktop/#desktop=xfce,
with 3D `#desktop=xfce&gpu=virgl`). It is XFCE 4.20 on Xorg (its modesetting driver on the
virtio GPU, libinput), started at boot by the same service (`wasmvm.desktop=xfce` on the kernel
command line) and logged in as root, with everything installed: the panel (the applications
menu, launchers for a terminal, the file manager and the web browser, the windows, a clock),
xfwm4, xfdesktop, Thunar, xfce4-terminal (open and maximized at the start), Mousepad, Ristretto,
the task manager and Firefox. It is set up to be light (its defaults in /etc/xdg/wasm-vm): no
compositing, no animations, one workspace, a plain background without icons, no power manager,
screensaver, thumbnailer, notification area or update notifier, an XPM window theme (its PNG
themes cost seconds to decode), DejaVu as the one font, and GTK without OpenGL (Mesa isn't
loaded without 3D). With `&gpu=virgl` Xorg's glamor draws with virgl (`glxinfo -B`: `virgl
(wasm-vm WebGL 2)`), and GL programs get it too. `wasmvm-x11-agent` (started with the session)
tells the page when the terminal is up (the status line, `window.vmDesktop.name` is `XFCE`),
shares the clipboard (below), and follows the page's display size (`#display=auto`: a new size
is a new mode, `xrandr --auto`). The keyboard layout (`&kbd=`) is Xorg's too. `rc-service desktop
stop|start` as for Weston; with `#desktop=0`, `xfce.sh` starts it by hand. Its logs are
/tmp/Xorg.log, /tmp/xfce.log, /tmp/xfce4-terminal.log and /tmp/wasmvm-x11-agent.log. It is
heavier than Weston: on a desktop PC (Chrome, 4 vCPUs) XFCE is up about 37 s after the machine
starts (44 s with `&gpu=virgl`) and its terminal takes keys about 44 s after the page opens (Weston:
16 s and 23 s), its boot reads about 43 MB of the disk (Weston's 24 MB), the guest uses about 180 MB
of its RAM (Weston about 145 MB), and a program takes 7 to 9 s to open the first time (the
terminal, Thunar, Mousepad); moving a window draws about 50 frames a second, and a key shows on
the display about 35 ms after it's typed (weston-terminal: about 120 ms). A phone takes longer.

The terminal fills the page's terminal area and follows its size (the window, a phone turned, an
on-screen keyboard). A serial console has no way to tell the guest that size, so the demos' shell
(bash) asks the terminal for it before each command (`/etc/profile.d/winsize.sh`: the escape
sequence `CSI 18 t`, which the page's xterm.js answers, then `stty rows <n> cols <n>` when it
changed): `stty size`, `vi`, `top` and `less` see the page's size. Not while the shell has input
waiting (a paste, typing ahead), which it would read with the answer; then at the next command.
In another image busybox's `resize` sets it once. Ctrl+Shift+C copies the terminal's selection
and Ctrl+Shift+V pastes, as in other terminals (Ctrl-C is still the guest's ^C).

More terminals: "+" in the tab strip above the terminal, then "New terminal", opens another one, a
shell on the guest's `hvc0` (then `hvc1`), and the tabs switch between them, the console and the
screen (a display's; split: the screen above a terminal, the split button turns that off). Each
tab closes and opens again (from "+"); the arrow keys move between focused tabs. They are the ports
of a virtio-console device the page gives every Linux guest (not in check mode); the demos run a
getty on each that logs root in when the page opens the terminal (`/usr/local/sbin/hvc-getty`), so
a terminal nobody opened costs the guest nothing. The console stays `ttyAMA0` (the PL011, the
kernel's messages). Output is faster there: the guest hands the device a whole write at a time,
where the PL011 takes one byte per register write. The extra keys type into the terminal shown.

On a phone (narrow, or short in landscape) the header has the power state (a tap: the power
controls), the event log and a menu with the other buttons, and the status line is under it in at
most two lines (a tap shows all of it); the event log opens as a sheet from the bottom. A touch screen gets a row of the keys phone
keyboards lack: Esc, Tab, Ctrl and Alt (for the next key, from the row or the keyboard; tapped
twice, until tapped again), the arrows, `|`, `~`, `/`, `-` and Paste (the clipboard, or a box to
paste into). With the keyboard open the page shrinks to what it leaves free, so the prompt stays in
sight. The shared memory's maximum is what the machine needs, not the engine build's 4 or 16 GiB:
Safari (every browser on an iPhone or iPad) reserves all of it up front. If the browser can't give
the page that much, the page says so and to try less RAM (`?ram=256`); the start page and the
Settings warn before that when the RAM chosen is more than half of the device's memory. The default
RAM is scaled to the device's memory (below, `?ram=`): an iPhone gets the desktop demo with 512 MiB.

The machine is hard to lose by mistake:
- Leaving the page while the machine runs (closing the tab, reloading, another URL) asks first: its
  RAM goes with the page (the disk writes and the snapshots stay). Browsers ask only once the page had
  a click or a key, in their own words; once you stay, a notice offers "Suspend", which keeps the
  machine (a page can't save it while it closes). The page's own Resume, Import and Replay log don't
  ask; "Reset disk" asks whether to discard the disk writes and snapshots.
- "Fullscreen" (in the bar; in the menu on a phone) puts the page on the whole screen and, where
  the browser allows it (`navigator.keyboard.lock`: Chrome and Edge on a computer), sends Esc,
  Ctrl-W (delete a word in bash and vi) and the other keys the browser would take to the guest;
  holding Esc leaves fullscreen. An iPhone has no fullscreen for pages (no button there): add the
  page to the Home Screen instead.
- The page is an installable app ("Install app", "Add to Home Screen"; `manifest.webmanifest`):
  it opens standalone, without the browser's bar. The app starts the URL it was installed from, so
  `?image=desktop/#display=1&gpu=virgl` installs the desktop demo; `?resume=`, `?import=`,
  `?replay=`, `#reset` and a Tailscale `authkey` stay out of it.
- The page asks the browser to keep its storage for good (`navigator.storage.persist()`): without
  that the browser may delete the disk writes and the snapshots when it runs short of space, and
  Safari does after 7 days without a visit. Chrome grants it by itself to a site installed as an
  app or bookmarked (or used a lot), Firefox asks. The Storage dialog says whether the page has
  it, and asks again.
- A second tab of the same VM (below) keeps its disk writes in memory only (the first has the disk):
  it shows a "writes not saved" badge in the bar for as long as it runs (a tap says why).
- Offline: after one visit the page itself (its scripts and engines, about 5 MB) loads without a
  network, from its service worker's cache (`web/sw.js`), installed as an app or not. "Make
  available offline" (in the menu) downloads the whole image into the browser's storage, with its
  progress in the status line and on the button (a click stops it; the next one goes on): its
  kernel, initrd and every chunk of its disk that isn't all zeros (the demo about 65 MB, the
  desktop about 350 MB; for more than 200 MB it asks first, saying how much at most). The image
  then boots without a network. Without it an image booted online before still has what it read
  (chunks are kept as they're fetched), and the status line says that the rest loads once the
  network is back. Storage lists the offline images, their size and what booting read, to
  remove. A new version of the site is picked up on the next load online: its service worker
  downloads all the new files (checking each one's SHA-256) before the page switches to them and
  reloads, so the page never runs a mix of two versions; with another tab of the site open the
  page keeps the old version until that one closes. A new version of an image (its vm.json
  changed) shows "Update offline copy": the chunks it shares with the old one are copied, not
  downloaded.

The "Settings" button (in the header, or under Menu on a phone) sets these options without editing
the URL (the start page has them all, below): the image (the demo, the desktop demo or another
image's URL), RAM, CPUs, the engine (`?mem=64`), the JIT (`?jit=0`), the display
(off, the page's size, with its `&scale=`, or 1024x768), its 3D (OpenGL, Vulkan, both) and its
keyboard layout (`&kbd=`: automatic, or one of the layouts the page knows), the network (none, `#net=fetch`
with an optional CORS proxy, a Wisp server's URL and token, or Tailscale with an optional auth key,
exit node and host name) and a shared folder (in the browser's storage, or one picked on the
device). It shows what runs now and the URL for the settings it shows, to copy, bookmark or share;
"Apply" goes to that URL, which starts the machine again with them. The URL stays the
configuration: options in it win. The page remembers the settings last applied for each image in
the browser (localStorage, with the Wisp server's URL and token, the CORS proxy and the Tailscale
host name and exit node): a visit without any of these options (the page's plain URL, or only
`?image=`) starts with them, and "Reset to defaults" forgets them. A VM opened with `?vm=<id>`
has settings of its own (below). The Wisp token isn't put into
the URL: the console takes it from the tab or the remembered settings, for the same server's URL.
A Tailscale auth key typed there is neither stored nor put into the URL: it stays in that tab only
(sessionStorage), for its reloads and for the coordination server in the URL then (`&controlurl=`,
else Tailscale's): a link to another one doesn't get it. Without a network the status line says `no network`. The
number of CPUs defaults to the device's cores up to 4 (2 on a phone), one per worker; `?smp=1`
runs one.

### Linux, images, devices
Boot an arm64 Linux kernel (an `Image`, `Image.gz`, `Image.zst` or EFI zboot `vmlinuz`, e.g. Alpine's
`netboot/vmlinuz-virt`; the stage 5b tests used Linux 6.18 from Alpine v3.24):
```sh
zig build && zig-out/bin/wasm-vm serve --kernel vmlinuz-virt [--initrd initramfs]
```
With Alpine's `netboot/initramfs-virt` it ends at a shell (after looking for boot media for a
while): the terminal takes keyboard input, which goes to the guest's PL011.

The guest's CPU runs programs built for ARMv8.2 and older (`-march=armv8.2-a`), also with the
options `crypto`, `sha3`, `fp16`, `fp16fml`, `dotprod`, `rcpc` and `flagm`, and those of `rcpc-immo`
(ARMv8.4's LDAPUR and STLUR) and the complex numbers and JavaScript conversion of ARMv8.3 (FCMLA,
FCADD, FJCVTZS). `/proc/cpuinfo` lists `fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp
asimdhp cpuid asimdrdm jscvt fcma lrcpc dcpop sha3 asimddp sha512 asimdfhm ilrcpc flagm`. Not there:
SVE, which is optional in ARMv8.2, the rest of what came later (memory tagging, for one), and
pointer authentication and BTI, whose hints do nothing. For the kernel
it's ARMv8.0 with PAN (no VHE or hardware access flag) and 4K pages. A guest resumed from an older
build's snapshot sees the new features once it boots again.

Compilers for arm64 make most `a * b + c` of a program one instruction that rounds once (FMADD,
FMLA). Where the browser has relaxed SIMD and the host's CPU does the same (x86 with FMA3, arm64),
those use it, several times as fast as the emulation that is used elsewhere. The results are the
same to the last bit, so a snapshot or a recording goes from one host to the other.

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
`e2fsck`, `--display 1|auto|<width>x<height>` gives the image a display by default, as if the URL
had `#display=` (the desktop demo's: 1); `wasm-vm image` alone lists the options.) Files are owned by root on the disk and keep
their modes, also those that you, their owner, may not read (busybox-suid's `/bin/bbsuid` is
4111): `wasm-vm image` reads such a file through a moment of `u+r`, then gives it its mode back.

Or boot an OCI (Docker) image. The CLI pulls it ahead of time (most registries don't let a page
fetch from them, no CORS; for those that do, or through a CORS proxy, the page can pull by itself:
`#oci=`, below):
```sh
zig-out/bin/wasm-vm image --oci alpine:latest --kernel vmlinuz-virt \
    --modules modloop/modules/6.18.60-0-virt --out img/
zig-out/bin/wasm-vm serve --image img/
```
- Sources: `--oci <ref>` pulls from a registry (`alpine`, `debian:trixie-slim`,
  `ghcr.io/owner/repo:tag`, `name@sha256:...`; Docker Hub if no registry is named) over HTTPS with
  an anonymous token, or with `--auth user:password` / `$WASM_VM_REGISTRY_AUTH` (never printed).
  The credentials go to the registry itself or to the token endpoint its challenge names (often
  another host, as Docker Hub's `auth.docker.io`), over HTTPS unless `--plain-http` is given; a
  host the registry redirects to gets neither them nor its token, and a redirect from https to
  http is refused. `--oci-layout <dir>` reads an OCI image layout and
  `--docker-archive <file.tar>` a `docker save` archive (`--tag` picks an image if there are
  several).
- It picks the `linux/arm64/v8` image from a multi-platform index (`--platform`), checks every
  digest, keeps blobs and decompressed layers (gzip or zstd) in `--cache` (default
  `~/.cache/wasm-vm`), and stacks the layers as a container runtime does (whiteouts, opaque
  directories, owners, modes, hard and symbolic links, device nodes; extended attributes such as
  file capabilities are not kept). A small layer can unpack to any size (a zip bomb), so one may
  take 100 times its compressed size plus 64 MiB, and all together 64 GiB; `--max-unpacked <MiB>`
  is one limit instead of both.
- An image has no kernel or init system: it gets `--kernel`, and the initramfs's `/init` stays
  PID 1. It mounts `/proc`, `/sys`, `/dev/pts`, `/dev/shm` and `/tmp`, sets the hostname
  (`--hostname`, default `wasm-vm`), and runs the image's Entrypoint and Cmd with its Env,
  WorkingDir and User on the console as the controlling terminal (so a shell has job control and
  Ctrl-C). When the command exits, it says with what status and powers the VM off.
- `--shell` runs `/bin/sh` instead, `--entrypoint` and `--cmd` replace the image's (a JSON array,
  or a string for `/bin/sh -c`), and words after `--` on the kernel command line
  (`?append=console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw -- ls -l /`) replace the Cmd at boot.

Or let the page pull an OCI image itself, with no host tool, from a registry that allows CORS (or
from any, Docker Hub and ghcr.io too, through `wasm-vm cors-proxy --registry`, below):
`#oci=<ref>` in the URL boots it on the kernel and initramfs of the page's image (the site's demo,
`?image=`, or `?kernel=` and `?initrd=` of an image from `wasm-vm image`):
```sh
zig-out/bin/wasm-vm serve --image img/
# http://localhost:8080/?image=/image/#oci=ghcr.io/owner/name:tag
# http://localhost:8080/?image=/image/#oci=http://127.0.0.1:5000/test/app:v1&cmd=["ls","-l","/"]
```
- The reference is `--oci`'s (`name[:tag]`, `name@sha256:...`, a registry first unless it's Docker
  Hub), with `http://` before it for a registry without TLS (a local one). The page resolves the
  tag (OCI and Docker v2 media types, indexes and manifest lists), picks linux/arm64, answers the
  registry's `WWW-Authenticate: Bearer realm=...` with a token from it (anonymous, or for the
  credentials below), and fetches the config and the layers (gzip or zstd) in a worker, checking
  every digest as they arrive.
- Private images: `#oci=<ref>&auth=<user>:<token>` gives the page credentials for the registry
  (a token or password; URL-encode it if it has `&`, `#` or `%`), or `&auth=<user>` (or a bare
  `&auth`) to be asked for them in a form when the registry wants some. Where they go: as
  `Authorization: Basic` on the request to the token endpoint the registry's `Bearer` challenge
  names (then the token it gives, as for anonymous pulls), or, if the registry's challenge is
  `Basic`, on every request to the registry itself; only over https, or to a registry on this
  machine (`localhost`, `127.0.0.1`, `[::1]`). The browser leaves the header out when the registry
  redirects a blob to another origin (a CDN), and the page doesn't answer a challenge of that one.
  What's kept: nothing. The fragment never reaches a server, and the page takes `auth` out of the
  URL as it starts (the address bar, a reload, `?resume=` and replay URLs don't have it); the
  credentials live in the pull's worker for the pull only: not in OPFS (the pulled image is kept
  there as for any pull, so the next visit boots it without asking), the check-mode input log, the
  console or an error message. The browser's own history and session records do keep the URL as it
  was typed: `&auth=<user>`, with the token typed into the form, keeps the token out of them.
- It then builds the disk `wasm-vm image --oci` would build from the image (the same code, in
  `ocipull.wasm`: the layers stacked with whiteouts and opaque directories, the container's files,
  ext4, the chunks; for the same image the chunks are the same), and the image's `/init` gets what
  to run (Entrypoint, Cmd, Env, WorkingDir, User) as a cpio archive appended to the initramfs.
  The build streams through OPFS, a layer at a time: a compressed layer is decompressed into a
  tar file there, and the tree keeps where each file's data is in those files rather than the
  data; the ext4 chunks are then made one at a time from them. The worker's memory holds the tree
  and the filesystem's metadata only (it grows with the number of files, not their size: 17 MB
  for an image of 2.6 GB in 20 files); the size limit is the browser's storage.
  `&cmd=`, `&entrypoint=` (a JSON array, or a string for `/bin/sh -c`) and `&shell=1` replace them
  as `--cmd`, `--entrypoint` and `--shell` do. The hostname is `wasm-vm`; RAM and the command
  line are the base image's (`?ram=`, `?append=`).
- Everything is kept in the origin's OPFS under `wasm-vm/oci/`: the blobs by digest, what each
  reference resolved to, and the built disk by manifest digest (its chunks each once, compressed
  with deflate-raw as in `wasm-vm image`'s chunks: the page decompresses a chunk when the guest
  first reads it). The layers' tars are there while the disk is built only. A reference resolved
  before boots from there without any request (`&pull=1` resolves the tag again; a
  `name@sha256:` reference never needs to). Disk writes go to an overlay as for any image
  (`#reset` discards them).
- "Storage" (the page's button) lists what is kept: per pulled image its disk, its layers' blobs
  (and how much of them other images share), its disk's writes, with the browser's estimate of
  the page's usage and quota, the disk writes and snapshots of all images, and what no image uses
  (downloads and builds that didn't end, layers of removed images). "Remove" takes an image's
  disk, references and the blobs no other image uses out of OPFS (the next visit pulls it
  again; its disk writes and snapshots stay, and fit the same disk built again); "Remove layers"
  keeps the disk, which boots without them (a new version of the image downloads what it needs
  again); "Remove unused" the rest. The layers stay after a build by default: a new tag of the
  same image, or another image on the same base, downloads only the layers it doesn't share. An
  image a page runs can't be removed (a Web Lock says so, in any tab), and nothing is removed
  while a pull is under way.
- The status line shows the progress (resolving, each layer's bytes, unpacking, writing the disk);
  `window.vmOci` has the counters. Errors say what went wrong: a registry without CORS (the
  browser can't tell that from one it can't reach; the message says both, and that the host tool
  or a CORS proxy is needed), credentials needed or refused (`authentication required`, and how
  to give them), no linux/arm64 image (it
  lists those there are), a digest mismatch (the blob isn't kept), too large (more than 8192 MiB
  of layers, compressed or unpacked: `&max=<MiB>` changes that, up to 65535; the limit keeps a
  pull from filling the disk by mistake), or the browser's storage for the page full (the page
  checks the room for the layers before it downloads them; the tars and the disk need about the
  unpacked size again while it builds, the disk alone after: Storage frees space). Through a CORS
  proxy: the proxy's own refusals with its reason (`the CORS proxy (#proxy=...) refused <url>: HTTP
  403: ... is not allowed`, a wrong token, a page `--origin` doesn't list), a proxy that can't be
  reached, or one without `--registry` (it doesn't pass the registry's challenge on).
- Check mode: the pull is an input like the others. The image is a function of its manifest's
  digest (every blob is checked against its digest, and the build is deterministic), so the input
  log records the digest, and `?replay=` boots that one (from OPFS, or pulled again by digest if
  it isn't there), even if the tag has moved since.
- Registries: the big public ones (Docker Hub, ghcr.io, quay.io, ...) send no CORS headers. One of
  your own (or a reverse proxy in front of it) has to send `Access-Control-Allow-Origin`, answer
  the preflight requests (`Access-Control-Allow-Headers: Authorization, Accept`) and expose
  `WWW-Authenticate` (`Access-Control-Expose-Headers`), on the registry, its token endpoint and
  wherever it redirects blobs to. `Authorization` in the allowed headers covers the credentials
  too: the token endpoint gets them in a request with a preflight, as the registry gets its token
  (no `Access-Control-Allow-Credentials` needed: the page sends no cookies).
- Or through a CORS proxy, for the registries that send no CORS headers: `&proxy=<url prefix>`
  fetches the registry's and its token endpoint's URLs as `<prefix><url>`, as `#net=fetch`'s
  `proxy` does (`&proxyhosts=` limits it to some hosts, e.g.
  `registry-1.docker.io,auth.docker.io`). The reference keeps naming the real registry, so the
  image kept in OPFS, its digest and the check-mode input log are the same as without the proxy.
  `wasm-vm cors-proxy --registry` is one to run yourself:
  ```sh
  zig-out/bin/wasm-vm cors-proxy --registry       # http://127.0.0.1:8082/
  # http://localhost:8080/?image=/image/#oci=alpine&proxy=http://127.0.0.1:8082/
  # https://rasek91.github.io/wasm-vm/#oci=ghcr.io/owner/name:tag&proxy=http://127.0.0.1:8082/
  ```
  `--registry` adds to the proxy (below, under the fetch network) what a registry needs: it passes
  the page's `Authorization` header on (the registry's Bearer token; the credentials of `&auth=`,
  which the page sends to the token endpoint only), to the URL asked for only: a redirect to
  another host (a blob's CDN: Docker Hub's and ghcr.io's blobs come from one) drops it, as the
  browser does. It passes `WWW-Authenticate` and `Docker-Content-Digest` back, readable by the
  page, and follows the blobs' redirects itself (each one checked by its policy, as any
  destination), so the CDN's CORS doesn't matter either. The challenge's realm stays as it is: the
  page sends the token request through the proxy itself, after checking that credentials may go
  to the real token URL. Its safety defaults are the same: 127.0.0.1 only (any other address
  needs a token or an allow-list, e.g. `--allow registry-1.docker.io --allow auth.docker.io
  --allow '*.docker.com' --allow-only` for Docker Hub: the blob CDNs' hosts too, since the
  redirects to them are checked), no private, loopback or link-local destinations (a local
  registry needs `--allow 127.0.0.1 --allow port:5000`), only `GET`, `HEAD` and the preflight.
  What it sees: the images pulled through it (names, manifests, layers) and the tokens the
  registry gives the page (anonymous ones for public images), and for a private image the
  credentials of `&auth=` on the token request: use a proxy you run or trust for those. The page
  sends credentials to a proxy over https, or over http only to one on this machine
  (`localhost`, `127.0.0.1`, `[::1]`). It logs the method, host, port, status and size of each
  request, never a URL's path or query, a header or a token. The challenge of another host the
  registry redirects to isn't passed back: the page would answer it with the credentials.
- Or a static registry: files on any static host that allows CORS (GitHub Pages does, with
  `Access-Control-Allow-Origin: *`), laid out as the registry API's paths,
  `<base>/v2/<name>/manifests/<tag or digest>` and `<base>/v2/<name>/blobs/<digest>`.
  `build/static-registry.sh <OCI image layout> <name> <dir>` writes one from an OCI image layout
  (e.g. one from `oras cp --platform linux/arm64 --to-oci-layout <image> <layout>:<tag>`) byte for
  byte, so with the digests of the registry the image came from. The site has one (`registry/`,
  Deploy below). A static host has no token endpoint, sends every file as
  `application/octet-stream` (the page reads the media types from the documents) and answers no
  CORS preflight: the page's `Accept` header for manifests is too long for a request without one,
  so if the first request fails, the page asks again without it, and leaves it out from then on.
- A registry under a path rather than at its host's root: the reference is the path and the
  name, e.g. `#oci=https://owner.github.io/site/registry/alpine:3.24`. The page first asks as for
  a registry at the root (the repository `site/registry/alpine`); if that is a 404 (from a
  registry that wanted no token), it moves the path's segments one by one from the repository to
  the registry's path (`/site/v2/registry/alpine/...`, then `/site/registry/v2/alpine/...`): a
  request more per segment, and only when the reference wasn't resolved before. A request at the
  root that fails (no CORS there: on `owner.github.io` without a user site, a page of another
  origin can't read the 404) moves on the same way.

Or boot a distribution's own disk image (a cloud image: GPT or MBR, raw or qcow2) with its own
kernel, initrd and init system. The CLI converts it to chunks (qcow2 v2/v3 with compressed
clusters and backing files; all-zero clusters aren't stored), and the page's direct loader reads
the partitions and LVM volumes (ext4, FAT, btrfs or XFS, read-only) through the chunks, finds the
boot entry in `extlinux.conf`, systemd-boot's menu (loader entries and unified kernel images) or
`grub.cfg`, and boots its kernel (`Image`, `Image.gz`, `Image.zst` or EFI zboot with gzip or zstd), initrd and command line, plus
`console=ttyAMA0 systemd.default_device_timeout_sec=600` (under emulation udev can take longer
than systemd's default 45 s to bring up a device, and a system that waits for one, as Fedora does
for its partitions, would end in emergency mode):
```sh
zig-out/bin/wasm-vm image --disk debian-13-genericcloud-arm64.qcow2 --cidata seed/ --out img/
zig-out/bin/wasm-vm serve --image img/
```
`--cidata <dir>` adds a second disk, a FAT filesystem labelled `CIDATA` with the directory's files:
a cloud-init NoCloud seed (`meta-data`, and `user-data` with e.g. a password for root) for images
that are configured by cloud-init, plus a `vendor-data` of wasm-vm's if the directory has none (it
makes the guest trust the fetch network's CA, below). `?extra=` replaces the arguments added to the entry's command
line, `?append=` the whole command line, and `?entry=<n|title>` picks another boot entry.

A qcow2 image names its backing file, and the converter puts that file's content on the guest's
disk, so a downloaded image could ask for any file of yours (`/home/me/.ssh/id_ed25519`). It gets
only regular files in the directory of the image given to `--disk`, or below it, symlinks followed:
one rule for the whole chain. A backing file anywhere else is refused, with its path, unless
`--allow-backing <file>` names it (repeatable: each such file of a chain has to be named). Names that
aren't plain files (`json:{...}`, `nbd://...`) and external data files are refused in any case.

There is no UEFI firmware: of what a disk made for UEFI has on its EFI system partition, the loader
reads the parts that lead to a kernel. GRUB's few lines there (`EFI/<distribution>/grub.cfg`) are
followed to the configuration on the filesystem they name. systemd-boot's menu is made of the
entries in `loader/entries` and the unified kernel images in `EFI/Linux` on that partition and the
extended boot loader partition, if there is one, with `loader.conf`'s default. Of a unified kernel
image (a `.efi` file with the kernel, the initrd and the command line in it) only the arm64 kernel
is started, not the program around it, and signatures aren't checked. An entry of that menu without
`root=` relies on systemd finding the root partition through UEFI, so the loader finds it as below and
adds it to the command line; the status line says so.

A disk without a boot configuration (an installer that found no UEFI leaves one, or a bare root
filesystem) boots too: the loader takes the newest arm64 kernel in `/boot` or `/` (`vmlinuz*`,
`Image*`; 6.10 after 6.9, rescue kernels last), its initrd by the names Debian, Fedora, Arch,
Alpine and openSUSE give it, and as root filesystem the one with that kernel's modules, or the
first with an `/etc/fstab` or `/etc/os-release`. The command line gets `root=` (the UUID, the LVM
volume, or a name like `/dev/vda1` if there is no initrd), `rootfstype=` and, on btrfs, the
subvolume from the fstab. The status line and the log say what was chosen; `?entry=` picks another
of the kernels.

XFS is read as `mkfs.xfs` makes it (version 5, and the older version 4), but without its log: after
an unclean shutdown the last changes may be missing for the loader. LVM volumes are read if they
are linear and all of the volume is on this disk; striped, mirrored and thin volumes and encrypted
partitions are named in the error when nothing else can be booted.

A CD or DVD image is read as its ISO 9660 filesystem, with Rock Ridge's or Joliet's names if it has
them, and the FAT partition many have beside it. There is no El Torito: what it names for arm64 is a
UEFI program, and its `grub.cfg` is a file in one of the two. Only the kernel, the initrd and the
command line come from the loader; the installer then finds the CD by itself in the CD drive:

- Alpine (tried: `alpine-virt` 3.25.1, installed with `setup-alpine` and started from the disk): it needs
  the network, as that image has no kernel package. Under `#net=fetch` give an `http://` mirror: the
  live system doesn't trust the page's CA.
- Ubuntu Server (tried: 26.04.1 live-server, as far as its installer's first screen, not an installation):
  it finds the CD by itself. It is slow to start: 46 minutes on a busy computer.
- Debian (not tried; made after its documented layout): its installer looks for CD drives.
- Fedora (not tried; made after its documented layout): `inst.stage2=hd:LABEL=...` finds any disk or CD. The
  menu's default checks the medium first, which takes long here: `?entry=0` skips it.

Such a system is slower here than its services expect, so the command line gets
`systemd.default_timeout_start_sec=1800 systemd.default_device_timeout_sec=1800` (`?extra=` replaces
that), on a machine without an image also when it starts from its disk; and such a machine has 2 GiB of
RAM by default, one of a disk file 1 GiB. An entry that names only the PC's screen as console gets
`console=ttyAMA0` too, else the terminal would stay empty.

On btrfs (Fedora's cloud images, openSUSE) the loader reads one device's filesystem: the chunk
tree, the subvolumes, and files stored inline, as extents or compressed (zlib, lzo, zstd). Paths
are looked up in the default subvolume (what Linux mounts), then from the top level (where GRUB
starts), then in the subvolume installers put the root filesystem in (`@`, `root` or `@rootfs`);
an entry's kernel and initrd in that of its `rootflags=subvol=` (or `subvolid=`) instead. Profiles
that stripe data across devices (RAID0/10/5/6 with several stripes) and filesystems on several devices are refused; checksums of the trees are checked, those of file
data aren't. So Fedora's cloud image boots as it is, with SELinux enforcing (its files keep their
labels):
```sh
zig-out/bin/wasm-vm image --disk Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2 --cidata seed/ --out img/
```

Give the guest a network: `wasm-vm wisp` is a [Wisp](https://github.com/MercuryWorkshop/wisp-protocol)
server (TCP and UDP over one WebSocket), and the page connects to it when its URL has
`#wisp=<url>`, with the server's token from the start page or Settings (Network: Wisp):
```sh
openssl rand -hex 32 > token
zig-out/bin/wasm-vm wisp --token-file token     # ws://127.0.0.1:8081/
zig-out/bin/wasm-vm serve --image img/
# http://localhost:8080/?image=/image/: Network: Wisp, ws://127.0.0.1:8081/ and the token
```
The token is never in a URL: the browser keeps it (the tab's sessionStorage, and the remembered
settings' localStorage), for that server's URL only, and sends it as the WebSocket subprotocol
`wisp-token.<token>`. A link of the older kind, `#wisp=<url>&token=<token>`, still works: the
console moves the token into the tab's storage and out of the address bar at once (and so with a
`?token=` in the Wisp URL); links the page makes (Settings' and the start page's, the installed
app's, the start page's list) never have it.
The guest gets a virtio-net card, and the engine is its network: a user-space TCP/IP stack and NAT
like QEMU's `-netdev user`. A DHCP server gives the guest 10.0.2.15/24, the gateway 10.0.2.2 and
the DNS server 10.0.2.3; the gateway answers ARP and ping. Each TCP connection and UDP flow of the
guest becomes a Wisp stream to its destination, and DNS requests to 10.0.2.3 go to `&dns=<ip[:port]>`
(default 1.1.1.1:53) through the server. The page reconnects when the WebSocket closes (the guest's connections are reset);
the status line and the console say how it's going.

Connections into the guest: a port of the Wisp server's machine can lead to one of the guest's (one of
the page's own node in a tailnet can too, below). The
server allows the port (`--publish <ip:port>`, more than once for more), and the machine's
settings say where it goes ("Ports into the guest" in Settings and on the start page, or
`&publish=<port>:<guest port>,...` after `#wisp=`):
```sh
zig-out/bin/wasm-vm wisp --token-file token --publish 127.0.0.1:2222 --publish 127.0.0.1:8000
# Settings: 2222 -> 22 and 8000 -> 8000 (&publish=2222:22,8000:8000)
printf 'HTTP/1.0 200 OK\r\n\r\nhello\n' | nc -l -p 8000    # in the demo's guest: a web server for one request
curl http://127.0.0.1:8000/                                # on the server's machine
ssh -p 2222 root@127.0.0.1                                 # a guest with an ssh server (the demo has none)
```
- Off unless both sides say so. The server listens only on what `--publish` names, only while a
  client that knows the token asks for the port (so it needs a token), and stops when that client's
  connection ends. One client at a time has a port: another one is told so on its page, and asks
  again every 15 s. The ports belong to the machine they were chosen for (two VMs of an image have
  their own), and a link that names others is asked about first (above).
- Who can connect: with 127.0.0.1, every program and user of the server's machine, and any web page
  open in a browser there can send requests to the port, so a web service of the guest's needs its
  own login if that matters. With any other
  address (`0.0.0.0:2222`, `[::]:2222`, a LAN's), everybody who reaches it, and the server warns about
  it at the start. The server asks them for nothing and encrypts nothing: that's up to the guest's
  service, so give it a login (or use ssh). The egress policy and `--deny-local-nets` are for where the
  guest goes and don't apply here. In a container the server must listen on `0.0.0.0:2222`; `docker run
  -p 127.0.0.1:2222:2222` then keeps it to the machine.
- At most 32 connections at once: more are reset, as is one the guest doesn't take, or one on which
  nobody sends a byte for the first minute. A guest that is slow to read slows the sender down
  (up to 2 MiB of each connection wait on the server). When the page is closed, the machine starts
  again or the WebSocket breaks, the open ones are reset.
- The page's event log has who connected, and why a port or a connection didn't work.

Scripts on the page can connect too (web/inbound.js), in every network mode: `const { readable,
writable } = await vmConnect(22).opened` in the browser's console is the guest's port 22 as two
streams. A Wisp server can't open a connection the page didn't ask for. The guest sees all of them coming from the gateway, 10.0.2.2, and a port of 49152-65535, in
every network mode: it always has a way to answer that address (no default route needed), which it
hasn't for every real one (127.0.0.1, or a network of its own containers). Who really connects is in
the page's event log. So rules in the guest that go by the source address see 10.0.2.2 only, and a
service must listen on 10.0.2.15 or on all addresses, not just on 127.0.0.1. At most 32 at once; a
resumed snapshot's are reset, like all of the guest's connections.

What went wrong is on the page: the bar has the network's state in a word or two (green while
connected, red on an error; a tap shows the whole message on the status line), a new error shows
on the status line for 10 s, and every connect, disconnect, refusal and reconnect attempt is in
the page's event log (`window.vmLog()`, also the console), never with the token. A browser doesn't
tell a page why a server refused its WebSocket, so after a failed attempt the page asks: a plain
`GET` of the same URL, without the token, and if that's a 401 again with the token as
`Authorization: Bearer <token>` (never in the URL), which `wasm-vm wisp` answers as it would the
upgrade (401 for a missing or wrong token, 403 for an origin `--origin` doesn't allow, else 426),
readable by any page (`Access-Control-Allow-Origin: *` on its refusals; the header's CORS
preflight, `OPTIONS`, it allows for the origins it allows). So the page says "the
server wants a token (401)", "the server refused the token (401)", "the server doesn't allow this
page's origin (403): start it with --origin <the page's origin>", "no Wisp endpoint at <path>
(404)", or, with no answer at all, "can't reach the Wisp server at <host:port> (not running? a
wrong address or port? a firewall?)"; another Wisp server's refusal is "refused the WebSocket
without saying why". A `wasm-vm wisp` from before the preflight (older than this page) can't be
asked about the token: with a token the page says "the server wants a token (401) and couldn't be
asked about this one: a wrong token, or a wasm-vm wisp older than this page". A connection that closes mid-run says so ("the connection closed (1006)"), and
"reconnected after N failed attempts" once it's back. The event log keeps a failure that repeats
once for each new reason and then now and then (attempts 2, 4, 8...). The server decides
where the guest may go (`wasm-vm wisp` alone lists its options: by default no private or loopback
addresses). The card hands the guest TCP data in segments of up to 64 KiB (as from a card with
receive offloads: one frame and one interrupt instead of ~45).

A page on the web (the live site) and a server on this machine or at home meet two browser rules,
and the page says which one stopped it: the badge ("net: blocked by Chrome", "net: needs wss://"),
the status line and the event log; the start page and Settings say so as soon as such a URL is
entered.
- Local Network Access (Chrome 142 and later): a page on a public address may reach this device
  (127.0.0.1, `localhost`, `::1`) only once the site is allowed "Apps on device", and the local
  network (10/8, 172.16/12, 192.168/16, link-local, IPv6 ULA, `.local` names, Tailscale's
  100.64.0.0/10 and so `*.ts.net` names) only once it is allowed "Local network". Chrome asks the
  first time ("Access other apps and services on this device", "Access other devices on your
  local network"); Start on the start page (Apply in Settings) makes that first request, so the
  prompt comes there and not in the console, whose fetch network can't show it from its worker.
  Headless Chrome says no without asking. A blocked connection looks to the page just like a
  server that isn't running; the permission's state tells them apart, so once Chrome has blocked
  it the page says "Chrome blocks this page from reaching the Wisp server at 127.0.0.1:8081 on this
  device (Local Network Access: "Apps on device" isn't allowed for this site), so whether it runs
  can't be told: allow it: ...", and before that, with Chrome's question still open, the "can't
  reach" text adds "or Chrome's Local Network Access: it asks ...". The same for the fetch
  network's CORS proxy (`#proxy=`).
- Mixed content: a page on `https://` can't open an unencrypted `ws://` (or fetch `http://`) to
  anything but this device. Chrome lets it through to a private IP address or a `.local` name, as
  a local network request ("Local network" allowed; it warns that this is deprecated); any other
  name (`pi.lan`, `*.ts.net`) or a public address it refuses at once, and so do other browsers.
  The page says so before it connects.

The ways out:
1. Allow it: the lock icon left of the address → Site settings → "Apps on device" (a server on
   this machine) or "Local network" (one at home or on the tailnet) → Allow, then reload.
2. A local page: `wasm-vm serve`, or the site served from this machine
   (`python3 -m http.server --directory zig-out/site`), at `http://127.0.0.1:8080/`. A loopback page
   is already the most private, so there is nothing to allow, and on `http://` a `ws://` is fine.
3. A public `wss://` address: the server behind a domain with a certificate (a reverse proxy, or a
   platform: see [the container](#the-network-wasm-vm-wisp-in-a-container)), or Tailscale Funnel.
   A public address needs no permission. (`tailscale serve` gives `wss://<machine>.<tailnet>.ts.net/`
   with a certificate, but that name is a 100.x address: "Local network" still applies.)
4. An admin policy: `LocalNetworkAllowedForUrls` and `LoopbackNetworkAllowedForUrls` (Chrome before
   the two: `LocalNetworkAccessAllowedForUrls`) list the sites allowed without asking, e.g.
   `["https://rasek91.github.io"]` in a JSON file in `/etc/opt/chrome/policies/managed/` on Linux.
   For tests only: `--disable-features=LocalNetworkAccessChecks` turns the checks off.

The [Pi at home](#the-network-on-a-raspberry-pi) and a phone on the live site: the phone needs
`wss://` (3: Tailscale Serve on a phone in the tailnet, with "Local network" allowed; or Funnel or a
domain), or a page served on the LAN. `ws://<pi-lan-ip>:8080/` from the live site works only in
Chrome with "Local network" allowed, and only while Chrome still lets `ws://` through.

Wisp itself has no half-close, no ICMP and no flow control towards the client, so `wasm-vm wisp`
and the engine add Wisp v2 extensions of their own, which they use only when both list them in the
handshake (other Wisp servers work as before, without them):
- TCP half-close, the guest's side: when the guest closes its sending side first
  (`shutdown(SHUT_WR)`: `printf x | nc -N host port`, busybox `nc`, some HTTP/1.0 and RPC clients),
  the server shuts down the sending side of its socket too, so the remote sees the end at once, and
  its answer comes back however long it takes; the connection ends when the remote closes (or after
  10 minutes without a byte from it). Without the extension the engine can't pass the end on: the
  connection stays open until the remote has been quiet for 30 s (1 s if it had sent something
  already), then closes; a later answer is lost, and a remote that waits for the end sees it only
  then, as a full close.
- TCP half-close, the remote's side: when the remote closes its sending side first (it sends
  everything, `shutdown(SHUT_WR)`s and then waits for the guest's last data, as `nc -N` on the far
  side does), the guest gets the FIN after the remote's data, and what it sends after that still
  reaches the remote; the connection ends once both sides are done. Without the extension the
  remote's FIN ends the connection: the guest's data after it is lost (an RST).
- ICMP echo: `ping` to hosts beyond the gateway (IPv4, and IPv6 when the guest has it) goes out
  through the server, which needs ping sockets (Linux allows them to the groups in
  `sysctl net.ipv4.ping_group_range`, for both families; most distributions and Docker allow every
  group) or raw sockets (`CAP_NET_RAW`); it logs what it found at the start (`icmp ipv4 ping, ipv6
  ping`) and offers the extension for those families. The egress policy applies as for TCP and
  UDP. Without it, pings beyond the gateway and the DNS address get no answer.
- ICMP errors: the ICMP errors the server's UDP and ping sockets get (destination unreachable, time
  exceeded, packet too big, from the router on the way that sent them or from the destination)
  reach the guest from that address, quoting the guest's own packet, and the TTL / hop limit of the
  guest's UDP datagrams and pings goes with them. So `traceroute -I 1.1.1.1`, UDP `traceroute` and
  `traceroute -6` show the hops (the gateway, 10.0.2.2 or 2001:db8::2, is the first: a TTL of 1
  gets the time exceeded from it, and the rest go on with one less), a ping to a host the server
  can't reach says "Destination Host Unreachable" (iputils' `ping`; busybox's prints nothing), one
  the policy blocks "Packet filtered" (from the gateway), and UDP to a closed port gets "connection
  refused". The server needs nothing more for it than for the rest (the sockets' error queues,
  `IP_RECVERR`). TCP has an extension of its own (next). Without the extension there are no
  ICMP errors from beyond, the TTLs of the guest's packets don't matter, and a ping to an
  unreachable host just goes unanswered.
- ICMP errors and the TTL for TCP: a SYN with a TTL / hop limit below 64 (a probe of `traceroute
  -T`, `traceroute -T -6` or `tcptraceroute`; the guest's own connections have 64) goes out from the
  server with that TTL, one less for the gateway (a TTL of 1 gets the time exceeded from the
  gateway itself), so the router where it runs out answers it, and that answer reaches the guest
  from the router. So TCP traceroute shows the hops as `traceroute -I` does, and the destination's
  SYN-ACK (an open port: the server's connect succeeded, so the destination sees a connection
  opened and closed again) or RST (a closed one) at the end. A probe that gets no answer gets the
  guest nothing (a `*`), one the policy blocks a `!X` from the gateway. Each probe is a TCP
  connect of its own for the server, which the egress policy judges like any (after DNS, every
  probe), and the server takes at most 16 a second per connection (bursts of up to 64; `--probe-rate
  <n>`, 0 for no limit; more get nothing). A guest connection whose SYN has a low TTL still works:
  the probe is the connection (its packets keep that TTL). Any TCP connect that fails because of
  an ICMP error a router sent (unreachable, a routing loop's time exceeded) gets the guest that
  error, from that router, instead of one from the destination. ICMP errors for an established
  connection aren't passed on: the guest's connection ends at the gateway, and the server's TCP
  deals with them itself (a "packet too big" makes it send smaller segments; the guest's own
  segments never cross that path). Without the extension a TTL-limited SYN is a connection like
  any, and every hop of a TCP traceroute shows the destination.
  This, like the ICMP errors above, shows the guest the routers between the server and the
  destination, including the server host's own network: its home router or a cloud's internal
  hops, by address (`traceroute -I` and UDP traceroute too). `--no-tcp-icmp-errors` turns TCP's
  off, `--no-icmp-errors` the others, `--no-icmp` all of them.
- Published ports (`--publish`, above): the client asks for a port, and each connection that comes in
  on it is a stream the server opens, with both half-closes and flow control both ways.
- Downlink flow control: the server sends each TCP connection's data at most 1 MiB ahead of what
  the guest took (the engine tells it what the guest took, CREDIT), and leaves the rest with the
  remote (TCP's own flow control), instead of the page buffering whatever the guest can't take
  yet (a download faster than the guest can take it: the whole rest of the file). Without it
  the page holds that data and offers it again once there is room.
- `--no-half-close` (both half-closes), `--no-downlink-half-close` (the remote's side only),
  `--no-icmp` (echo and errors), `--no-icmp-errors`, `--no-tcp-icmp-errors` and
  `--no-downlink-credit` turn them off. The protocol is described in src/wisp/frame.zig.

A TCP connection the server can't open because the host is unreachable, the connect timed out or
the policy blocks it gets the guest an ICMP host unreachable (administratively prohibited for the
policy; with the TCP ICMP errors extension the error a router sent, from it, if there was one), so
its connect fails at once with "No route to host"; a refused port gets an RST ("Connection
refused"), as from a real host.

IPv6 too, when the server has it: the gateway's router advertisements give the guest an address
in 2001:db8::/64 (SLAAC; a documentation prefix, but global, so programs prefer IPv6 to the
destinations that have it, as on a real network), the default route via fe80::2 (also 2001:db8::2)
and the DNS server 2001:db8::3 (RDNSS; its requests go to the same `dns=`). The gateway answers
Neighbor Discovery and ping on these addresses; IPv6 TCP and UDP become Wisp streams to the IPv6
address, which the server connects to over its own IPv6. Whether it can is tried when the page
connects (a TCP connection to Cloudflare's DNS, [2606:4700:4700::1111]:53, opened and closed
again): if it can't (no IPv6 route, as in Docker's default network, or `--deny ::/0`), there are
no router advertisements and the guest stays IPv4 only, as programs that try just the first
address of a name (busybox `wget`) would fail otherwise. `&ipv6=0` turns IPv6 off for the guest.

Or give the guest a network without any server: with `#net=fetch` the page itself is the far end
of the guest's network, and HTTP and HTTPS go out through the browser's `fetch()`:
```sh
zig-out/bin/wasm-vm serve --image img/
# http://localhost:8080/?image=/image/#net=fetch
wget -qO- https://<a site that allows CORS>/        # in the guest
```
- DNS: the browser can't look names up, so every name the guest asks for gets a made-up address
  of its own in 198.18.0.0/15 (A records with a TTL of 60 s; AAAA and other types have no records;
  PTR works for the made-up addresses), and connections to it go to that name. A name that doesn't
  exist resolves anyway; fetching it fails (a 502, below). UDP and TCP to port 53 anywhere are
  answered this way.
- TCP to the HTTP ports (`&ports=`, default 80, 443, 8080 and 8443) ends in the page: a TLS
  handshake there is TLS, anything else plain HTTP. Every HTTP/1.1 request (HTTP/1.0 too) becomes a
  `fetch()` of the page with its method, headers and body; the response goes back as HTTP/1.1, its
  body chunked (or until the connection ends for HTTP/1.0), as it arrives, with keep-alive,
  pipelining, HEAD, `Expect: 100-continue` and bodies by Content-Length or chunked. Request bodies
  are collected before the `fetch()` (it can't stream one over HTTP/1.1), up to 64 MiB. The URL is
  the Host header's (or the TLS name's) with the port the guest connected to.
- Any other TCP port is refused at once (the guest's connect gets "connection refused"), and so is
  UDP to any other port (an ICMP port unreachable, so e.g. `dig` says "connection refused" instead
  of waiting). No ICMP beyond the gateway, nothing from outside into the guest, IPv4 only (no router
  advertisements: the guest has just its link-local IPv6 address, and the names no AAAA records).
- HTTPS: the TLS connection ends in the page, in `fetchnet.wasm` (Zig and std.crypto, no
  third-party code). TLS 1.3 when the client offers it: TLS_CHACHA20_POLY1305_SHA256 or
  TLS_AES_128_GCM_SHA256, x25519 or secp256r1 (with a HelloRetryRequest if the client sent a share
  for neither). TLS 1.2 for clients that only speak that (busybox's own TLS in `wget` without
  `ssl_client`, older OpenSSL and language runtimes): ECDHE (x25519 or secp256r1) with the ECDSA
  certificate and AEAD suites only, TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, _AES_256_GCM_SHA384 or
  _CHACHA20_POLY1305_SHA256 (no CBC, no RSA key exchange), the extended master secret when the
  client offers it (busybox's TLS doesn't, so it isn't required), no renegotiation, and the
  downgrade sentinel in ServerHello.random so a TLS 1.3 client notices a downgrade. ALPN
  http/1.1, no session resumption or 0-RTT; TLS 1.1 and older get a protocol_version alert. The
  page then fetches the `https://` URL itself, so the browser checks the real site's certificate.
- The CA: the certificates the guest sees are issued, per name the client asks for (SNI), by a CA
  made in the browser the first time (P-256; its key and certificate are in the origin's OPFS,
  `wasm-vm/fetch-ca.bin`; deleting the site's data makes a new one). The guest has to trust it, and
  only while it's on the fetch network: the page hands the CA over at every boot under
  `#net=fetch` (and not otherwise), in two places: in the device tree, as
  `/sys/firmware/devicetree/base/chosen/wasm-vm,fetch-ca` (the PEM text and a NUL; any Linux guest
  can read it), and as `/wasm-vm/ca.pem` in a second cpio archive after the initramfs of a page
  that boots a kernel (`?kernel=`, images from `--rootfs` or `--oci`).
  - Images from `wasm-vm image --rootfs` or `--oci`: their `/init` adds `/wasm-vm/ca.pem` to the
    CA bundle of the root filesystem (between marker lines; nothing is written if it's there
    already), which OpenSSL, curl, `wget` (through `ssl_client`), `apk` and the rest read: Debian's,
    Ubuntu's and Alpine's `/etc/ssl/certs/ca-certificates.crt`, and it puts the CA in
    `/usr/local/share/ca-certificates/wasm-vm-fetch-ca.crt` too if the root has that directory
    (Alpine's `ca-certificates`, Debian's), so `update-ca-certificates` keeps it in the bundle it
    writes. Fedora, RHEL and CentOS (`/etc/pki/ca-trust/source/anchors`), openSUSE
    (`/etc/pki/trust/anchors`) and Arch (`/etc/ca-certificates/trust-source/anchors`) keep the
    bundle elsewhere and link to it (`/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`,
    `/var/lib/ca-certificates/ca-bundle.pem`, `/etc/ca-certificates/extracted/tls-ca-bundle.pem`):
    `/init` adds the CA to that file (never through a link) for the boot, and `update-ca-trust`
    rewrites it without the CA (fetch-ca.sh, below, puts it among the anchors so it stays). On
    its own that covers the programs that read the bundle file (curl, wget), not the ones that
    look a CA up in the hashed directory (OpenSSL's default paths on Fedora 45, so Python's
    `ssl`) or in p11-kit's anchors (GnuTLS on Fedora): a root without cloud-init can run
    fetch-ca.sh at boot itself (a oneshot systemd unit before `network-online.target`) for all
    of them. Images built before this need rebuilding with `wasm-vm image` for the new `/init`. A root mounted
    read-only isn't changed (the console says so).
  - Full disk images with cloud-init (`wasm-vm image --disk --cidata <dir>`): the `vendor-data`
    the CLI adds runs [src/cli/fetch-ca.sh](src/cli/fetch-ca.sh) at every boot (cloud-init's
    `bootcmd`, before the logins). It reads the CA from the device tree and finds the system's
    trust store by its layout:
    - Debian, Ubuntu, Alpine: it does what `/init` does: the CA goes to
      `/usr/local/share/ca-certificates/wasm-vm-fetch-ca.crt` and into the bundle (between marker
      lines, with the links `update-ca-certificates` would make in `/etc/ssl/certs`), so curl,
      wget, OpenSSL, apt (GnuTLS) and the rest trust it from the first boot on, and a later
      `update-ca-certificates` keeps it. It doesn't run `update-ca-certificates` itself: on Debian
      that takes 15-30 s of the emulated CPU, the script under a second (the hooks of
      `/etc/ca-certificates/update.d`, e.g. Java's keystore, see the CA once you run it).
    - Fedora, RHEL, CentOS Stream: the CA goes to
      `/etc/pki/ca-trust/source/anchors/wasm-vm-fetch-ca.pem`, then `update-ca-trust` writes all
      the formats (the PEM bundle, OpenSSL's, the hashed directory, Java's keystore); NSS and GnuTLS
      read the anchors through p11-kit at once.
    - openSUSE: `/etc/pki/trust/anchors/wasm-vm-fetch-ca.pem`, then `update-ca-certificates`.
    - Arch: `/etc/ca-certificates/trust-source/anchors/wasm-vm-fetch-ca.pem`, then
      `update-ca-trust` (or `trust extract-compat`).

    A new CA replaces the old file, a boot off the fetch network deletes it (and runs the tool
    again), and a boot with the same CA as the last one costs a `cmp`. Nothing is downloaded. Your
    own `vendor-data` in the directory replaces it; so does a `bootcmd` in your `user-data` (add
    the script's lines to it then), and `vendor_data: {enabled: false}` in `user-data` turns it
    off.
  - Other full disk images (without cloud-init): run
    fetch-ca.sh as root at every boot, before what needs https: e.g. copy it to
    `/usr/local/sbin/wasm-vm-fetch-ca` and add a systemd unit (`Type=oneshot`,
    `ExecStart=/usr/local/sbin/wasm-vm-fetch-ca`, `After=local-fs.target`,
    `Before=network-online.target systemd-user-sessions.service`, `WantedBy=multi-user.target`)
    or an OpenRC `/etc/local.d/wasm-vm-fetch-ca.start`. Or once, by hand: `tr -d '\000' <
    /sys/firmware/devicetree/base/chosen/wasm-vm,fetch-ca >
    /usr/local/share/ca-certificates/wasm-vm-fetch-ca.crt && update-ca-certificates` (that CA
    stays trusted until you delete the file and run `update-ca-certificates` again; on Fedora
    `/etc/pki/ca-trust/source/anchors/` and `update-ca-trust`). The page
    also serves the CA at `http://ca.wasm-vm.internal/ca.pem` (and `/ca.der`).
  - Another browser profile has another CA: the next boot under `#net=fetch` replaces the old one
    (`/init` and fetch-ca.sh take the old CA out of the bundle, wherever it is, and out of
    `/usr/local/share/ca-certificates` or the anchors), so they don't pile up. A boot under `#wisp=` or without a
    network takes the CA out again, the same way: a guest trusts it only while the page that has
    its private key is its network. (A snapshot resumes with what its boot had.)
  - Why this way: a CA put into images when they're built would need its private key in the page
    for anyone to use, which makes it a CA anybody can sign with; a CA per browser profile that the
    page hands over at boot is trusted only by the guests of that profile. The kernel command line
    shows in /proc/cmdline and has little room; a 9p share or an extra disk would be a device just
    for one file; fetching `ca.wasm-vm.internal` at boot needs the network up first, and a guest
    can't tell that answer from one of another network's DNS, while only the page writes the
    device tree and the initramfs. The cost: a full disk image needs the hook (cloud-init's, with
    `--cidata`, or the script), as an image needs the new `/init`.
- What the browser allows is what works: a page may read a cross-origin response only if the site
  allows it (CORS: `Access-Control-Allow-Origin`), so sites that send CORS headers (many APIs and
  CDNs, e.g. `https://cdn.jsdelivr.net`), the page's own origin and local servers you control
  work, and most web pages don't (`https://example.com` doesn't; nor do Alpine's and Debian's
  mirrors, so `apk` and `apt` need `#wisp=`, or a CORS proxy, below).
  Requests that aren't "simple" (a JSON body, Authorization, PUT...) need the site to answer the
  CORS preflight. The browser sets
  some headers itself (Cookie, Origin, Referer, Accept-Encoding, ...) and the page leaves out
  User-Agent (it would make every request need a preflight); no cookies are sent (`credentials:
  omit`). The guest sees the response headers a cross-origin page may read (Content-Type,
  Content-Length, Cache-Control, Expires, Last-Modified, Pragma, and what the site exposes); the
  body is already decoded (gzip, br), so Content-Encoding and Content-Length are dropped. A page on
  https:// (GitHub Pages) can't fetch http:// URLs (mixed content): they are fetched as https://,
  except localhost.
- A `fetch()` that fails (CORS, a name that doesn't exist, no connection) gets the guest a
  `502 Bad Gateway` whose body says why, and the status line counts it ("net: fetch, N requests,
  M failed (502)", with the last failure; `window.vmLive.net.socket.fetch` has every counter).
- A CORS proxy for the sites that send no CORS headers (package mirrors, for `apt` and `apk`):
  `#net=fetch&proxy=<url prefix>` fetches every URL as `<prefix><url>` (`<prefix><url, encoded>`
  if the prefix ends in `=`, as `https://proxy.example/?url=`), and `&proxyhosts=` limits that to
  some hosts (`deb.debian.org,security.debian.org` or `*.debian.org`; the others are fetched
  directly). `wasm-vm cors-proxy` is one to run yourself:
  ```sh
  zig-out/bin/wasm-vm cors-proxy        # http://127.0.0.1:8082/
  # http://localhost:8080/?image=/image/#net=fetch&proxy=http://127.0.0.1:8082/&proxyhosts=deb.debian.org,security.debian.org
  apt-get update && apt-get install hello                 # in the guest (or apk update && apk add ...)
  ```
  It takes `GET` and `HEAD /<url>` (http or https, as it is or percent-encoded), answers the CORS
  preflight, follows redirects itself (up to 5), and streams the response back with
  `Access-Control-Allow-Origin` and the headers `apt` and `apk` read exposed (Content-Length,
  Content-Range, ETag, Last-Modified, ...). It passes on Range, If-Range, If-Modified-Since,
  If-None-Match, Cache-Control and a few more, never cookies or credentials (`Authorization` only
  with `--registry`, for `#oci=`, above). Safe by default, so
  it's no open proxy:
  - It listens on 127.0.0.1 (`--addr`, `--port`). Any other address needs a token
    (`--token-file`, `--token-env`; the page then uses `proxy=http://<host>:8082/<token>/`) or an
    allow-list (`--allow deb.debian.org --allow security.debian.org --allow-only`), or it refuses
    to start.
  - Only http:// and https:// URLs, to ports 80 and 443 (`--allow port:8080` adds one), `GET` and
    `HEAD` only.
  - One request in is one request out: a URL that has a space, a line break or another control or
    non-ASCII character once it's decoded is refused (400; 502 for a redirect to one), as is a
    line break in a header passed on, either way. In a URL encoded as a whole, its own `%20` is
    `%2520`.
  - The egress policy of `wasm-vm wisp` (`--allow`, `--deny`, `--allow-only`, above): private,
    loopback, link-local (cloud metadata), CGNAT and other non-public addresses are refused (403),
    also when a name resolves to one or a redirect leads there; the proxy checks every address a
    name resolves to and connects only to a checked one.
    `--deny-local-nets` adds the networks the machine is on: with it a page can't reach the LAN's
    devices through the proxy at their public IPv6 addresses.
  - `--origin https://<owner>.github.io` accepts only that page (and what isn't a browser, such as
    `curl`); `--max-conns` limits the connections.
  - Connections don't pile up: 10 s for a request to arrive, 60 s idle between two, 30 s to connect
    to the site and 30 s for it to start answering (504), 60 s without a byte of its answer (a slow
    download that goes on has no limit), 5 minutes for a client that takes none of it (a paused
    machine). With `--max-conns` connections open, a new one takes the place of the one that has
    waited longest for a request; if all are at work, it gets a 503.
  - It is for `fetch()` only: a URL of the proxy opened in a tab or a frame is refused (403), and
    every response carries `Content-Security-Policy: sandbox; default-src 'none'` and
    `X-Content-Type-Options: nosniff`, so a site's HTML can't run as a page of the proxy's own
    origin, which could use the proxy past `--origin` (and `Cross-Origin-Resource-Policy:
    cross-origin`, for pages with `Cross-Origin-Embedder-Policy`, as this one).
  - Against DNS rebinding (a page's own name made to point to the proxy), a request without an
    `Origin` header must name the proxy by an IP address, as `localhost` or as an `--origin`'s
    host, else it's a 403; not with a token, nor on a network address without `--origin`. Behind a
    reverse proxy with a public name, a page on another origin needs nothing (its requests have an
    `Origin`). A page on that same name, whose requests have none, needs `--public-host <name>`,
    or `--origin https://<name>` with the `Host` header passed on (nginx: `proxy_set_header Host
    $http_host`); `curl` by that name needs either one.

  The trade-off: the proxy sees what the guest fetches through it in plain text (the URLs and the
  bodies): TLS ends in the page under `#net=fetch` anyway, and the proxy makes its own https
  connection to the site (checking its certificate). Use a proxy you run or trust, and
  `proxyhosts=` to send it only what needs it; package managers check their downloads' signatures
  themselves (apt's `InRelease`, apk's signed index), so a proxy can't slip them other packages,
  but it sees which ones they fetch. Third-party public CORS proxies see everything and often
  limit sizes; `wasm-vm cors-proxy` on your machine is the safe choice. A page on https:// (the
  site on Pages) can use a proxy on `http://127.0.0.1` or `http://localhost` (Chrome asks first
  whether the site may reach your local network), others only over https://. WebSockets don't go
  through it (CORS doesn't apply to them).
- Redirects: `fetch()` never shows a redirect's Location (`redirect: "manual"` gives an opaque
  response), so for GET and HEAD the browser follows the redirects and the guest gets a
  `302 Found` with Location set to where they ended (the guest then asks for that; `curl` without
  `-L` sees the 302, a chain of redirects becomes one). Other methods get the response at the end
  of the chain (the browser follows 301/302/303 with a GET and 307/308 with the same method). A
  redirect the browser may not follow (to a site without CORS) is a 502 that says so.
- Flow control: a response is read from `fetch()` only as fast as the guest takes it (at most
  1 MiB on its way per connection).
- WebSockets: `fetch()` can't upgrade a connection, so a WebSocket request from the guest
  (`Connection: Upgrade`, `Upgrade: websocket`, over http:// or https://) is opened with the
  browser's own `new WebSocketStream("ws(s)://host[:port]/path?query", { protocols: <the guest's
  Sec-WebSocket-Protocol list> })` (Chrome), or `new WebSocket(...)` where there is no
  WebSocketStream (Firefox, Safari). Once that is open, the guest gets the `101 Switching Protocols`
  (the Sec-WebSocket-Accept for its key, and the subprotocol the server chose); if it doesn't open
  (no server, the server refuses the upgrade or the subprotocols), a `502` that says so. Then the
  guest's frames become the WebSocket's messages (text stays text, binary stays binary, fragments
  are joined, up to 64 MiB a message) and the server's messages become frames for the guest, of any
  length. A close from either side reaches the other with its code and reason. The limits:
  - None of the guest's headers go along (Authorization, Cookie, its own ones): the browser sends
    its own (the page's Origin, its User-Agent, its cookies for the site), as for any WebSocket of
    a page. CORS doesn't apply; the server checks Origin if it cares.
  - No extensions: the guest's offer (e.g. `permessage-deflate`) is ignored and the 101 has none
    (the browser may compress with the server, which the guest doesn't see).
  - Pings: the guest's are answered by the page, and the server's by the browser (they don't reach
    the guest).
  - Close codes: the browser can only send 1000 and 3000-4999, so the guest's other codes (1001,
    1002...) reach the server as 1000 (the reason goes along). The browser drops what the server
    sends once the page has closed the WebSocket (a WebSocketStream too), so the guest's close goes
    out 250 ms after its last message has (an answer to it that arrives meanwhile still reaches
    the guest). A server connection that breaks without a close (1006) breaks the guest's
    connection too.
  - Flow control: the server's messages go to the guest only as fast as it takes them (at most
    1 MiB on its way). With a WebSocketStream the page reads no more than that, so the server is
    slowed down (a server that sends 32 MiB at once to a guest that doesn't read gets 4-6 MiB out,
    what the browser and the OS buffer); a WebSocket can't slow the server down, so there the
    rest waits in the page. The guest's messages: once the browser has more than 1 MiB of them
    still to send, the guest's upload waits until it has sent them.
  - A page on https:// opens wss:// for ws:// (mixed content), except localhost, as for `fetch()`.
- Bytes of a request's URL that aren't ASCII go out as `%XX`, as a browser sends them. A request
  for something that isn't a valid URL gets a `400` (a WebSocket's a `502`).
- If `fetchnet.wasm` itself breaks (a bug), the event log says so and the network starts over: the
  guest's open connections are lost, its CA stays the same. If it breaks again within a minute, the
  guest has no network until the machine restarts, and the page's network badge says why.
- Check mode records the network's messages like the Wisp server's, so `?check=1#net=fetch`
  replays with `?replay=` (no network then), and the log carries the CA the recording put into the
  initramfs and the device tree.

Or let the page join your [Tailscale](https://tailscale.com) tailnet: with `#net=tailscale` the page
becomes a node of it (an ephemeral one), with Tailscale's own client compiled to wasm, as
[WebVM](https://webvm.io) does, and the guest reaches the tailnet's machines by their Tailscale
addresses and, through an exit node you pick, the internet. No server of your own is needed: the
page talks to Tailscale's coordination server and its DERP relays over HTTPS and WebSockets.
```sh
# http://localhost:8080/?image=/image/#net=tailscale&authkey=tskey-auth-...                    the tailnet
# http://localhost:8080/?image=/image/#net=tailscale&authkey=tskey-auth-...&exitnode=<machine>  and the internet
# http://localhost:8080/?image=/image/#net=tailscale        Tailscale's login page instead of a key
ping <a machine's 100.x.y.z>; wget -qO- http://<machine>.<tailnet>.ts.net:8080/   # in the guest
```
- Login: `&authkey=` takes an auth key from the tailnet's admin console (Settings > Keys; best
  reusable, ephemeral, and with a tag whose access rules allow what the guest needs). Like the rest
  of the fragment it stays in the browser: the page's server never sees it, it goes only to
  Tailscale's coordination server, and nothing stores it (but the browser's history keeps the URL).
  Without a key a card in the middle of the page (and a button in the bar, which stays) says "Log
  in to Tailscale": it opens Tailscale's login page in a new tab, and once you have logged in
  there the node joins the tailnet as whoever logged in, and the guest's network comes up by
  itself (the page needn't be reloaded; a hidden tab pauses the machine, not the node). "Later"
  closes the card. The status line says how it's going (`net: tailscale: ...`), the bar has the
  state in a word or two (a tap shows all of it), and the page's event log (`window.vmLog()`) has
  every step: the login, the guest's network connected or disconnected, the exit node.
- What went wrong, on the page (the bar in red, the status line for 10 s, the event log): an auth
  key that the coordination server refused ("the auth key was refused (invalid key: ...)":
  expired, revoked, a one-off key used already, or mistyped), a coordination server the page can't
  reach (with Tailscale's last login error), the relay servers (DERP) unreachable (Tailscale's own
  health warning), an exit node that no machine by that name offers, that the admin hasn't
  approved, or none online for `auto` (the guest then reaches the tailnet only), a device the
  admin must approve first, and tailnet.wasm failing to load or start, or stopping while it runs.
  After such a failure the guest has no network, and the bar has "Restart Tailscale": it starts the
  client again without a reload, as a new node of the tailnet (with the auth key, which must be a
  reusable one, or another login), and the guest's network comes back. Tailscale's other health
  warnings that bear on the connection are on the status line too.
- The node is ephemeral: the tailnet forgets it soon after the page is gone (the page logs it out
  when it closes, which removes it at once). Its name is `&hostname=` (default `wasm-vm`; Tailscale
  adds `-1`, `-2`... when the name is taken). `&controlurl=<https://...>` uses another coordination
  server (e.g. Headscale).
- Exit node: opt-in. `&exitnode=<name or Tailscale IP>` or `auto` (the first online one), or the
  picker in the bar, which lists the tailnet's exit nodes (those not approved yet, and offline
  ones, are marked). A machine offers itself with `tailscale set --advertise-exit-node`, and the
  admin has to approve it (admin console, the machine's "Edit route settings");
  [the network on a Raspberry Pi](#the-network-on-a-raspberry-pi) sets one up that keeps the
  guests out of its LAN. Without an exit node the guest reaches the tailnet only: connections
  elsewhere are refused at once ("No route to host").
  A new exit node resets the guest's connections (the page's connection to the engine starts over),
  once it answers a ping through the tailnet (or after 15 s), so the guest's first connections and
  its IPv6 go through it.
- What the guest gets: the same network as with `#wisp=` (10.0.2.15, the gateway 10.0.2.2, DNS
  10.0.2.3, DHCP), and the engine's TCP/IP stack and NAT turn its connections into Wisp streams as
  for a Wisp server; the far end is `tailnet.wasm` in a worker of the page, which opens each of them
  in Tailscale's userspace network stack (gVisor's netstack): TCP (with the half-closes and the
  downlink flow control of `wasm-vm wisp`), UDP, and ping (the echo requests go into the tailnet as
  packets from the node's address, the replies come back the same way). Datagrams that come faster
  than the guest takes them, or that it sends faster than they go out, are dropped, as a full
  socket buffer would (with a Wisp server too). The destinations: the tailnet's machines (their
  100.x.y.z and fd7a:115c:a1e0:: addresses, the subnets they route), and everything else through
  the exit node, if one is in use. DNS goes to Tailscale's own resolver in
  the page (`&dns=` changes that): MagicDNS names (`<machine>.<tailnet>.ts.net`), and the rest as
  the tailnet's DNS settings say, through the exit node's resolver when there is one. IPv6: the
  guest gets it (as with a Wisp server, above) if the exit node has it; `&ipv6=0` keeps it IPv4
  only. No traceroute (ICMP errors).
- Connections into the guest: off, unless the machine's settings name ports ("Ports into the
  guest", or `&publish=2222:22,8000:8000`): the tailnet's machines then reach the guest's port 22 at
  the node's port 2222, by its name or address, IPv4 or IPv6 (`ssh -p 2222 root@wasm-vm`; the name
  is on the status line, and changes when another node has it). Who may is up to the tailnet's access
  rules (unless you changed them: every machine of every user of it), and nothing comes in from the
  internet, with an exit node either. Every other port of the node refuses. The way there is
  encrypted by Tailscale, but the guest's service sees all of them coming from 10.0.2.2, so it
  should ask for a login of its own if not everybody in the tailnet may use it; the event log has
  the address and name of the machine that connected. TCP only, at most 32 at once, and one on
  which nobody sends a byte for the first minute is closed.
- The tailnet's access rules apply to the node as to any (with a tagged key, its tag's).
- `tailnet.wasm` (about 6.5 MB to download) loads only for `#net=tailscale`; `&tsverbose=1` puts
  Tailscale's own logs on the console. Tailscale's log upload is left out of it.
- Check mode records the network's messages as with the other networks: `?check=1#net=tailscale`
  replays with `?replay=` and `#net=tailscale` (no key, no tailnet then).

Move files between your device and the guest: drop files and folders on the page (or tap "Files", then
"Add files", on a phone too) and they are in the guest's `/root/share`; copy a file or a folder into
`/root/share` in the guest and "Files" lists it with a "Download" button. The page shares the OPFS directory
`share` with a Linux guest by default (not in check mode, and resuming a snapshot only if it had
one; `#share=off` turns it off), but an image of another site gets a directory of its own
(`#share=own`, in `shares/`; to give it yours, name it in Settings: `share`), and the demo images
mount it at `/root/share` at boot (with the tag `share`, without the guest's page cache, so each side sees the other's files at once). An
added file is read and written piece by piece (never whole in memory), under a hidden name
(`.wasm-vm-<random>.part`) until it is complete, and replaces a file of that name, unless the guest has that
one open or made it a link or a device. Dropping one
`.snapshot` export still imports it, and one `wasm-vm-input-log*.json` replays it. In check mode
"Files" only downloads (the guest's files must stay those of the recording).

A dropped folder goes in with everything in it, empty folders too, and into a folder of its name that is
there. "Files" shows its progress, with Cancel. If files of it are there already, the page asks once
whether to replace or keep them all, before it writes anything. Cancelled, or with the browser's storage
full, the files that are complete stay, and there is no half one. What can't go in is listed with the
reason, and the rest goes in: a name the guest or the browser doesn't take (over 255 bytes, one with `/`,
in Chrome one with `\`), a file where there is a folder or the other way round, folders over 200 deep, and
on a picked folder's disk that doesn't tell upper and lower case, a name that differs from another only in
that. Browsers don't say what is executable, so every file is mode 0644, and Chrome leaves symbolic links
out. (Where the browser can't rename the files of a picked folder, a new one is there but empty until it
is complete.)

A folder's "Download", and "Download selected" for the ones ticked, make one tar archive, with the modes
(without set-user-ID and set-group-ID), owners, times, symbolic and hard links the guest gave them; FIFOs,
sockets and device nodes are left out, and the page says how many. A symbolic link is kept as a link, never
followed, and all of them come last in the archive. In the panel, a link's "Download" is the file it leads to,
if that is in the shared folder: the page follows none out of it. Chrome and Edge ask where to save it and write it
there as it is read. Other browsers get it as a download that refers to the files, so it isn't built in
memory either, but if the guest changes a file before the browser has read it, that download may fail or
have a mix of both. Written as it is read, a file that changes meanwhile is cut or filled with zeros to
the size it had, and the page names it. In Chrome and Edge a file can also be dragged by its name out of
"Files" onto the desktop or into a folder.

Share another directory: with `#share=` in the page's URL the guest gets a virtio-9p device for
it, and mounts it with 9P2000.L (the demo images at `/root/share` themselves):
```sh
# http://localhost:8080/?image=/image/#share=opfs:mydir      the browser's OPFS directory mydir
# http://localhost:8080/?image=/image/#share=pick            a folder on your disk
mount -t 9p -o trans=virtio share /mnt                       # in the guest
```
`opfs:<dir>` serves a directory of the page's origin private file system (made if it isn't there;
`opfs` alone is `opfs:share`), but not that file system's root, nor the site's own directories in
it: `wasm-vm` (the disks' writes, snapshots, pulled images and the fetch network's CA key of every
machine), `replay-logs` and `shares` (other sites' images' folders). The page refuses such a name
in a link, in the settings and in a snapshot, and settings remembered with one start the machine without a shared folder. `pick` shows a
button, and the guest boots once you have picked a folder with it (read and write permission; Chrome
and Edge only). The page remembers the folder (its handle in IndexedDB): the next time it boots with
it at once if the browser still allows it, else it offers "Share <folder> again" (one click to allow
it) next to "Pick another folder"; `pick:new` shows only the picker. `&tag=<tag>` changes the mount
tag (default `share`); it can be combined with `#wisp=` (`#wisp=...&share=opfs`). The guest's kernel
needs `9p` and `9pnet_virtio` (modules in Alpine's linux-virt, which mount loads itself). `&ro=1`
("The guest can: only read them" in the settings) makes it read-only: the 9p server refuses every change
(EROFS) whatever the guest does; the page can still add files, but not to a picked folder, which
the browser then lets it only read.

A machine can have up to 15 more shared folders: "Add folder" in "Files", also while it runs, or on the
start page. Each has a name, is a directory of the browser's storage or a folder on your device, and is
read-only or not. They are directories of the first one, on the same device and mount: the guest has them at once at
`/root/share/<name>` in the demo images, at `/mnt/<name>` after the `mount` above, and nothing in
it has to know (`mount --bind /mnt/work /srv/work` puts one elsewhere). A machine without the first one, or in
check mode, has none. To the guest each is a filesystem of its own: `mv` from one to another
copies, a hard link between two is refused (EXDEV), and it can't remove or rename the directory itself.
"Files" has a choice of the folder to show. "Remove folder" takes one away from the guest at once: what it has open there gives
errors, and the folder and its files stay. (Linux finds another folder by the same name only when no program
has a file or its working directory in the one before.) Two of a machine's folders can't be the same or one inside the other.

They belong to the machine (its record, not the URL) and only you add them: an image of another site has only
those you gave that machine, a link can't add any (`&shares=off` leaves them out of a start, as "Start without my
files" does), and a snapshot from another site resumes without them. After a reload the browser may want your permission again for a picked folder: until "Allow
again" in "Files" the guest finds its directory and can't open anything in it (EACCES). A clone has the
same folders, not copies. A snapshot notes which folders its guest had: resumed with others, the page says which changed, and
what the guest had open in one that is gone, or whose name is another folder's now, gives errors.

Modes, owners, times, symbolic links, FIFOs, device nodes, hard links and extended attributes are
kept in a small file at the top of the shared directory, `.wasm-vm-meta.json` (OPFS and the File
System Access API have no such fields); the guest doesn't see it. So `chmod +x`, `chown`,
`touch -d`, `ln -s`, `ln`, `mkfifo`, `setfattr`, `tar x`, `cp -a` and git work as on a disk, and
survive a remount and a reload. A symbolic link is a small file holding its target (on the host,
too); a FIFO or device node is an empty file. A hard link's names share the data, the mode, owner,
times and attributes, `stat -c %h` counts them and they have one inode number: the data is in the
file of one name, the other names are empty files on the host, and when the name holding the data
goes, the data moves to another name. Extended attributes (`user.*`, and whatever else the guest's
9p client passes on) are kept as given, up to 64 KiB per file; an empty value removes one. A file
without an entry is root's, mode 0644 (directories 0755), with the host's time, so a folder
without the file works as before (and an older page reads a newer file, without the links and
attributes). A time the guest sets counts until the file is written (by the guest or outside); the
guest's 9p client sends times to the second. Directories get their time from the file (when the
guest last changed them). The file is rewritten whole, atomically (the browser puts the new one in
place when it is complete), a second after a change, on fsync and when the page is hidden or
closed; reads and writes of file data don't touch it. A file removed while the guest has it open
is gone at once. OPFS files are read and written synchronously by vCPU 0's worker; a picked folder
goes through the slower asynchronous File System Access calls (a small read fetches 256 KiB at
once, adjacent small writes are joined up to 1 MiB), and a file's writes reach the disk when the
guest closes it or calls fsync. Extended attributes outside `user.*` depend on the guest's 9p
client: Alpine's linux-virt passes `trusted.*` but not `security.*` (so no file capabilities).

For speed, mount with a larger message size and the guest's page cache:
```sh
mount -t 9p -o trans=virtio,msize=512000,cache=loose share /mnt
```
Without `cache=loose` every read and write a program makes goes to the host as it is (4 KiB each
for `cat` and `cp`: a 12.6 MB file is 3080 requests); with it the guest reads ahead and writes back
in `msize`-sized pieces (31 requests) and keeps what it read in memory. The cost: the guest doesn't
see changes made outside (on the host, from another tab) to files it has cached until a remount or
`echo 3 > /proc/sys/vm/drop_caches`, and its writes reach the host when its kernel writes them
back (at once on `sync` or fsync, else within about 30 s), so sync before using them outside.
With it `cat` of a 12.6 MB file from OPFS or a picked folder runs at about 90 MB/s with smp=1
(40-50 with smp=4), `cp` into the share at about 40 (20).

A Linux guest has a sound card (virtio-snd; not in check mode): a playback stream and a recording
one, 48 kHz stereo, 16 bits, to which ALSA converts what programs play and record. Linux's driver
is `virtio_snd` (a module in Alpine's linux-virt), and the demo images have `aplay`, `arecord` and
`speaker-test`. The page plays it with an AudioWorklet, 30 to 80 ms after the guest, plus the
browser's own delay. Once the guest uses the card, "Sound" in the bar has the volume and "Mute"
(remembered). Browsers allow sound only after a click or a key in the page: a guest that plays
before that isn't held up, and the page says to click. Its programs never wait for the page: the
card keeps the time of this computer's clock, whether anybody hears it or not, and stands still
while the machine is paused. After a pause or a resume the guest's clock catches up only once the
sound is over. A machine resumed from a snapshot of an older version has no sound card until its
next boot, or one that only plays.

What the guest records is silence until you turn the microphone on: "Mic" in the bar, once the
guest uses the card. Only that click makes the page ask the browser for it, and it's off again in
every new page. While it's on, the button says "Mic on"; a click turns it off, which ends the
browser's access too. So do a pause (the page then offers to turn it on again), Suspend and a power
off; over a reboot it stays on. For a machine from another site or from a file the page asks first,
and says whose it is. What you say goes to the guest alone, about 30 ms later (its programs buffer
more), and not into the page's log. A snapshot has none of it but what the guest has recorded in
its own memory.

Give the guest a screen: with `#display=` in the page's URL it gets a virtio-gpu (2D, one
scanout) shown on a canvas above the terminal, and a virtio-input keyboard, tablet and mouse fed
from the canvas:
```sh
# http://localhost:8080/?image=/image/#display=1           1024x768
# http://localhost:8080/?image=/image/#display=1280x800    that mode (64x64 to 3840x2160)
# http://localhost:8080/?image=/image/#display=auto        the size of the page, following it
# http://localhost:8080/?image=/image/#display=auto&scale=1   every pixel of a phone's screen
# http://localhost:8080/?image=/image/#display=1&view=100  1024x768, not scaled to the page
```
Click the canvas to type into it. Keys go to the guest as the physical keys they are, and the
guest maps them with its keyboard layout: `&kbd=<layout>` (`us`, `gb`, `de`, `hu`, `fr`, `es`,
`it`, ... or `<layout>-<variant>` such as `de-nodeadkeys`; default: the computer's own layout where
Chrome tells it, else `us`). The kernel command line gets it as `wasmvm.kbd=<layout>`, and the
demo images load it as the console's keymap (kbd-bkeymaps' file of that name) and give it to
Weston (or Xorg, for XFCE) as its xkb layout: with `&kbd=hu` (a Hungarian layout, as an example) the key right of T
types z, the key right of 9 types ö and AltGr+V @, on the console and in weston-terminal (or
xfce4-terminal) alike.
Text the page types itself (the on-screen keyboard, the extra keys, Paste) goes through the same
layout, each character to the key that types it there; the page knows the characters of us, gb,
de, ch, fr, be, es, it, pt, nl, se, no, dk, pl, cz, sk, hu and ro (other layouts: a US keyboard's).
"Keys" in the bar, while the screen is shown, has the combinations the browser or this device keeps
for itself: Ctrl+Alt+Del, Ctrl+Alt+Backspace, Alt+Tab, Alt+F4, Ctrl+W, Ctrl+T, Ctrl+N, Super, Print
Screen, and Ctrl+Alt+F1 to F7 (the guest's consoles). Under "Hold for the next key", Ctrl, Alt, Shift
and Super go with the next key pressed on the screen or chosen in the menu (clicked twice: with every
key, until clicked again); on a touch screen Ctrl and Alt are in the extra keys row instead. Such a
key and its modifiers are pressed and let go at once, so none stays pressed in the guest.
"Screenshot" copies the guest's screen as a PNG of its mode's size, however the page scales it and also
while the machine is paused, without the mouse pointer where the page draws it as a layer of its own.
Without a screen in sight (closed, off, or no display) it copies the text of the terminal shown, with
what scrolled away. Where the browser doesn't let the page copy it, it's saved as a file.
The pointer is an absolute tablet. "Lock mouse" locks it and
sends relative moves instead (Esc unlocks), for programs that want a mouse.
`#display=auto` counts in the screen's own pixels: a guest pixel is `scale` of them, by default the
page's devicePixelRatio rounded (1 on most desktops, 2 or 3 on phones), so about as big as a CSS
pixel, and the canvas is shown at exactly that size without smoothing, so it's sharp. `&scale=1` to
`&scale=4` picks it: `scale=1` on a phone gives the guest all of its pixels (more room, smaller
text, and more for the guest to draw).
A mode of its own (`#display=1`, `1280x800`) is shown as large as the page has room for, larger than it
is too: at a whole number of the screen's pixels a guest pixel, which is sharp, where that fills nine
tenths of the room, else smoothed. `&view=100` shows it at the size `auto` has, and scrolls what doesn't
fit (the view follows the pointer near its edges, and two fingers on a touch screen). "View", beside the
tabs, switches between "Auto size", "Fit to window" and "100 %" while the machine runs. The choice goes
into the URL, and into the machine's settings. (Without a desktop the guest's text console never gets
larger than it was at boot, a limit of Linux: it's scaled then.)
An image's own `auto` (`wasm-vm image --display auto`: the desktop demo) is for new machines: one that ran
before keeps the display it had, also when its image changes. A new machine on a phone gets 1024x768,
shown whole, as a desktop as narrow as the phone has no room for windows; "View" has "Auto size" there too.
Modes above 2560x1600, up to 3840x2160, need more memory for the guest's pictures (192 MiB in place of
64, which count once they're used): a machine is set up for them if its URL asks for such a mode, or if
`auto` on this whole screen is one, else `auto` stops at 2560x1600. A snapshot taken in such a mode, or
with that much in use, resumes on a machine set up for it, which the page sees to; all others are as before.
On a touch screen the canvas takes the fingers: a tap clicks, a drag holds the left button (move a
window by its title bar), a long press (half a second) clicks the right button, two fingers moved
up or down scroll (the content follows them), and two fingers tapped together click the right
button. When the browser takes a touch away (a cancel), every button is let go. The "Keyboard"
button in the bar (touch screens only) opens the on-screen keyboard for the display: what it types
reaches the guest as the keys that type it on the guest's keyboard layout (below), the extra keys row (Esc, Tab, Ctrl, Alt, arrows, Paste)
types into the display while it has the keyboard, and the terminal below makes room until the
keyboard closes (a tap on the button again, or on the terminal). The guest's kernel needs
`virtio-gpu`, `virtio_input` and `evdev` (modules in Alpine's linux-virt). The kernel command line
gets `console=tty0` first, so its messages and fbcon's text console (tty1) show on the canvas.
ttyAMA0 stays the console in the terminal. On the desktop demo Weston takes the display at boot
(above; not with `&desktop=0`): its drm backend, started by seatd-launch, the pixman renderer by
default (with `&gpu=virgl`, below, its GL renderer), and a weston-terminal.
The desktop demo's Weston shares its clipboard (text) with the page once it runs: a "Clipboard"
button appears in the bar. Text copied in the guest (Ctrl+Shift+C in weston-terminal) goes onto
this device's clipboard by itself for the site's own images and those of an origin (or a container
image's repository) you accepted: once for each thing you do on the display (a key, a click, a touch)
since the machine started or resumed, and at most 5 times in 10 seconds, since any program in the
guest can do it. Otherwise, and where the browser doesn't let the page write it (another browser, the
page not focused), the button lights up and its panel has the text with "Copy to this device". It is
only by the button for a disk file of yours, for a machine without an image or one that has started from
a CD or DVD image, for a machine you opened from a machine's file (`.wasmvm`),
and for one that goes on from a snapshot file you imported, until its disk is reset or goes back to a
snapshot from before (a reset changes nothing for a disk file, or a container image that has a command
or a proxy of its own); a snapshot imported from a URL counts as its origin.
Ctrl+Shift+V on the display pastes this device's clipboard into the guest: the text becomes
Weston's selection, then the guest gets Ctrl+Shift+V (weston-terminal's paste). On a phone the
extra keys' Paste does the same while the display has the keyboard, and the panel takes text to
"Paste in guest" or just "Set guest clipboard". It works through a third virtio-console port,
`org.wasm-vm.clipboard` (`/dev/vport*p2`), and a small Weston module in the image
(`build/wasmvm-clipboard.c`, `/usr/local/lib/weston/wasmvm-clipboard.so`, loaded by `weston.sh`),
because Weston has no data-control protocol for a client such as `wl-copy` to use; up to 1 MiB.
XFCE does the same through `wasmvm-x11-agent` (`build/wasmvm-x11-agent.c`, started with the
session): it owns the X CLIPBOARD for the page's text and reads what any X program puts there
(Ctrl+Shift+C in xfce4-terminal, Ctrl+C in Mousepad or Firefox); Ctrl+Shift+V on the display
pastes, as on Weston.
The site's desktop demo (The demo, above) has all of this ready, 3D too:
```sh
# https://rasek91.github.io/wasm-vm/?image=desktop/#display=1&gpu=virgl   the live site
# http://localhost:8080/?image=/desktop/#display=1&gpu=virgl               build/site.sh, then
#                                               wasm-vm serve --root zig-out/site
```
- The display has an EDID (`/sys/class/drm/card0-Virtual-1/edid`, e.g. `di-edid-decode` of
  libdisplay-info-tools): monitor "wasm-vm", the display's mode as its preferred one at 60 Hz, and
  a few standard modes.
- The guest's frames reach the canvas once per animation frame, only the rectangle that changed. By
  default a worker of the display's own does it (the canvas is handed to it as an OffscreenCanvas):
  it uploads the rectangle straight from the shared memory into a WebGL 2 texture, so the page's
  main thread does no copying. `&render=offscreen` draws with a 2D context in that worker,
  `&render=main` on the page's main thread; without WebGL 2 (headless Chrome without a GPU) the
  page falls back to `offscreen`, without OffscreenCanvas to `main`. `window.vmDisplay.capture()`
  reads the canvas back (a Promise of an ImageData, for tests). A full-screen 2560x1600 update
  reaches the canvas at the browser's refresh rate (60 frames/s) as long as the guest draws that
  fast. Only what really changed counts: the engine compares the pixels a transfer brings with
  the ones it had, so a guest that flushes its whole screen for a blinking cursor (Linux's fbcon
  does) costs the page the cursor's pixels. While the guest changes nothing, nothing runs on the
  page's side (no animation frames: the page waits for the engine to wake it). The demo images'
  console cursor doesn't blink, so an idle guest doesn't redraw at all.
- The guest's hardware cursor (a KMS client's cursor plane) is drawn above the canvas, where the
  guest puts it.
- A resize while the guest shows something (`#display=auto` and the window, or
  `vmDisplay.resize`) unplugs the display and plugs it in again with the new mode once the guest
  has turned it off (or after 10 s): Weston changes its output's mode only for a monitor that is
  plugged in, so its desktop then fills the new canvas. The canvas is black for that moment.
- `&gpu=virgl` (opt-in) adds 3D: the virtio-gpu offers virgl, so Mesa's virgl driver in the guest
  (Alpine v3.25's Mesa: v3.24's is built without it) sends Gallium command streams, which the
  display's worker renders with the canvas's WebGL 2 context (`web/virgl.js`, shaders translated
  from TGSI to GLSL ES 3.0 by `web/tgsi.js`). The guest sees OpenGL ES 3.0 and OpenGL 3.1, core
  and compatibility profiles (GLSL ES 3.00, GLSL 1.40; `eglinfo` says `virgl (wasm-vm WebGL 2)`):
  integer shaders and textures, uniform buffers, transform feedback, instancing, primitive restart,
  4 render targets, 3D and array textures, sRGB, float, packed-float and 10-bit formats. kmscube,
  Weston's GL renderer and glmark2-es2-wayland run. What WebGL 2 doesn't have, the guest does
  without: no multisampling (Mesa renders such targets single-sampled), no texture buffers, no
  geometry or tessellation shaders, no clip distances; occlusion queries always say something
  passed (so conditional rendering always draws); transform feedback captures points, lines and
  triangles drawn without indexes (all OpenGL ES 3.0 allows), at most 4 components a buffer when
  separate; 32-bit float targets blend and filter only with the browser's `EXT_float_blend` and
  `OES_texture_float_linear` (float targets need `EXT_color_buffer_float`); depth, RGB9E5, snorm and
  R11G11B10F textures can't be read back. It needs WebGL 2 in the worker (`render=webgl`; headless Chrome needs `--enable-gpu`):
  without it the display stays 2D and the status line says so. Not in check mode (the host's GPU
  isn't deterministic) and not with snapshots (both refuse with a message). The command stream is
  the guest's: every handle, length and offset is checked against its own resources and memory,
  and resources, contexts, shaders and programs are capped, so a guest can only break its own
  rendering. `window.vmDisplay.stats().virgl` counts what the renderer did; `vmDisplay.virglDump()`
  gives the last programs (TGSI and GLSL) and failures.
- With `gpu=virgl` the guest's page flips go at the canvas's refresh rate, like a 60 Hz monitor's
  with one frame queued: the renderer puts a flipped frame on the canvas on the display worker's
  next animation frame, and when the guest flips again before that, its 3D work after the second
  flip completes only once the first is on the canvas. Linux waits for a frame's rendering before
  it flips to it, so a program that flips and waits (kmscube, glmark2 with `--swap-mode fifo`,
  Weston's GL renderer) draws one frame per refresh instead of hundreds the canvas never shows. A
  hidden page (no animation frames) gets a frame every 100 ms. 2D flips aren't paced: Linux's
  driver doesn't wait for anything after a 2D flip (Weston's pixman renderer paces itself at the
  mode's 60 Hz), and check mode doesn't change.
- `&gpu=venus` (opt-in) adds Vulkan: the virtio-gpu offers a venus capset with blob resources
  and a host-visible memory region (dmesg: `+resource_blob +host_visible`), so Mesa's venus driver
  in the guest (mesa-vulkan-virtio) sends Vulkan command streams, which the display's worker runs
  with the page's WebGPU (`web/venus.js`; SPIR-V shaders translated to WGSL by `web/spirv.js`;
  the stream's layout from virglrenderer's generated venus protocol, `web/venus-schema.js`, made
  by `build/venus-schema.mjs`). `vulkaninfo` shows `Virtio-GPU Venus (wasm-vm WebGPU)`, Vulkan
  1.1 without device extensions; `vkcube --wsi wayland` runs on Weston's desktop (`weston.sh`, the
  pixman renderer: Mesa copies each frame into the window's shared memory). `&gpu=virgl,venus`
  gives both (OpenGL through virgl, Vulkan through venus). The guest maps Vulkan memory through a
  128 MiB window after its RAM (the host-visible region); its contents are copied to WebGPU
  buffers before the GPU reads them and back after it wrote them. What WebGPU can't do, the guest
  goes without: no geometry or tessellation shaders, no multisampling, no wide lines or large
  points, no logic ops, no depth bounds, no triangle fans, no sparse resources, no linear-tiled
  images and no image blits (no format reports BLIT), queries return zeros, one queue, one memory
  type, and no compute yet. It needs WebGPU in the display's worker (`render=webgl`; headless
  Chrome needs `--enable-gpu --enable-unsafe-webgpu`, and `--enable-features=Vulkan` for the GPU
  rather than SwiftShader): without it the status line says so and the guest has no Vulkan device.
  Its code (about 270 KB, 58 KB compressed) is fetched only with `gpu=venus`. Not in check mode or
  with snapshots (both refuse, as with virgl). The command stream is the guest's: every handle,
  count, size and offset is checked, objects, rings and memory are capped, and a command that
  breaks a rule makes that context lost (the guest's driver reports the device lost), so a guest
  can only break its own rendering. `window.vmDisplay.stats().venus` counts what the renderer did.

One image can have several VMs in the browser, each with its own disk writes, snapshots and
settings; the image's chunks are shared. `?image=` (or the page without options, or `#oci=`) opens
the image's default VM, made the first time, and `?vm=<id>` any VM, by its id. The start page lists
them, makes, clones, renames and deletes them (The demo, above); `window.vmVms` in the console has
`list()`, `create(name)` (another VM of the page's image, starting from its disk as it is) and
`remove(id)` (its disk writes and snapshots too; not while a tab has it open). A VM is a small
record in OPFS, `wasm-vm/vms/<id>/vm.json` (web/vms.js says what's in it): its name, its image, its
disks with the content they were made from, its network card's MAC address, its settings, and when
it was made and last run. If the image at its URL has another disk since, `?vm=` refuses with a
message and keeps the VM's data, and `?image=` opens a new default VM, of the new image.

A new VM's disk can be bigger than its image's (up to 64 GiB on the start page): zeros follow the
image's data, which take no room. The filesystem on it is still the image's size: the cloud images of
the distributions grow it at boot, in the demo `apk add e2fsprogs-extra && resize2fs /dev/vda` does.
A machine with a bigger disk boots instead of resuming the prebuilt boot snapshot.

"Disks" in a machine's settings changes its disks (web/vmdisks.js), only while it's off: not open in a
tab, nor suspended. A machine has up to 4:
- Add disk: a blank one of 1 to 64 GiB, the last in the guest (`/dev/vdb`, ...). It takes storage only
  as it's written. The guest formats it: `mkfs.ext4 /dev/vdb`.
- Enlarge: up to 64 GiB, never smaller; the rest reads as zeros. The page moves a GPT's second header
  to the new end at the next boot (web/gpt.js, as `sgdisk -e` does), the partition and the filesystem
  are the guest's to grow, as above (`growpart` first if there is a partition). A default VM's
  overlay moves into the VM's own directory: an older version of the page would start one of another
  size over.
- Remove: a disk that was added, with everything on it. Those after it move up a letter.

Each disk has a serial number (`/dev/disk/by-id/virtio-<serial>` with udev, `/sys/block/vdb/serial`):
`wasm-vm` for the first, `wasm-vm-2` ... for the image's others, and for an added one
`wasm-vm-<8 digits of its own>`, which stays when another disk is removed. Snapshots are of the disks
the machine had: those of a disk that is enlarged or removed are deleted with it (the page asks
first), and one from before a disk was added can be resumed again once that disk is removed.

A VM can also start from a disk file of your computer: "A disk file" on the start page, or drop the
file there. It is a disk image, up to 256 GiB: raw (`.img`, `.raw`), qcow2, VMDK (QEMU's, VMware's and
an OVA's single-file ones), VDI (VirtualBox), VHD or VHDX (Hyper-V); not one packed with gzip, xz and
the like. On it is an arm64 Linux: the direct loader (below) finds the kernel on it, and says why if there is none it can start,
for example on a disk for x86 PCs. The file is never written to: the machine's writes go to its overlay
in the browser. There are two ways to have it, chosen when the VM is made:

- Use the file: the page reads the parts the guest reads, straight from the file (web/diskfile.js, in
  a worker of its own). It keeps the browser's handle of the file, and the browser may ask again
  whether the page may read it: a button in the console. If the file was moved, the console asks where
  it is; if its size or date changed, it refuses, as what the machine wrote doesn't fit it any more.
  For browsers with file handles (Chrome, Edge).
- Copy into the browser: for every browser, and the file isn't needed afterwards. The copy
  (`wasm-vm/files/<id>/` in OPFS) takes only the room of the parts that aren't zeros.

All formats but raw are read by a module of their own (`diskfile.wasm`, src/diskfile/), in the file's
worker and away from the engine: it gets the file's bytes and nothing else, and has at most 64 MiB of
memory whatever the image says. An image that isn't the whole disk is refused, and the page says why:
one with a backing file or another parent (a snapshot, a linked clone), an encrypted one, a qcow2 with
an external data file or extended L2 entries, a VMDK split into several files, a VHDX that wasn't
closed properly. `qemu-img convert -O qcow2` makes a single image of most of them.

A clone shares the file or the copy, and the copy goes with the last VM that has it. There's no link to
such a VM for others, and its RAM is 1 GiB unless you choose another.

A CD or DVD image (an ISO 9660 or UDF file, `.iso`) goes into a machine that is off with "Insert CD/DVD
image" in its settings. It is in a CD drive (virtio-scsi, src/engine/dev/virtio/scsi.zig): `mount
/dev/sr0 /mnt`, a second one is in `/dev/sr1`, and disks and CDs are 4 at most together. The file is
used in place or copied, as a disk file is, and machines that have the same one share it. "Eject" takes
it out. A snapshot has only the name of the file and the drive: one taken with the CD resumes only while
that CD is in the machine (the page says which file it wants; inserting the same one again will do), and
one taken without it only once it's ejected. A page from before this refuses to run a VM with a CD.

While the machine runs, "CD/DVD" in the console ejects the CD or inserts another one (web/cddrive.js),
as long as the machine has a drive: it gets one with its first CD, at its next start if it runs, and
keeps it. What the guest has mounted isn't taken out: the page asks the guest to let go of it
(`umount`), and "Eject anyway" does it all the same. `eject` in the guest takes the CD out of the
machine too, as an installer does at its end, which then starts from its disk. A snapshot from before
there were CD drives still resumes, with its CD as the read-only disk it was then (`/dev/vdb` or so);
that machine has the drive from its next boot.

To install a system, choose "Install from an ISO" on the start page, or drop the `.iso` there: a new
machine with the CD image in it, a blank disk of 16 GiB and no image of its own (the page can put the
CD into the machine whose settings are open instead). A machine starts from the first CD image the
direct loader (below) finds a system for arm64 on, else as without it, and the log says why. Once the
system is installed and the guest reboots or powers off, the page offers "Start from the disk", which it
remembers; it is "Starts from" in the settings and `?from=disk` in the link. "Eject" does as well.

A clone (web/clone.js) has a copy of what the other VM wrote to its disks, as they are now (while no
tab has the VM open) or as one of its snapshots has them, and of its snapshots if you ask for them.
The image stays shared, so a clone takes only the room of the writes in use; the page checks first
that there is that much. A copy that is stopped, or cut off as the tab closes, leaves nothing in the
list, and what it had written goes at the next visit of the start page. Every VM but an image's
default one has a MAC address of its own, a clone another than its original's; and as the VM
generation ID and the kernel's random seed are new at every boot and resume, two copies draw
different random numbers. (Resumed from a copied snapshot, a guest keeps the MAC address it had
until it boots again.) What the guest has on its disk is the same in both, e.g. its host name, its
SSH host keys and `/etc/machine-id`: delete those in the clone if both are to be on one network.

Export (web/export.js) saves a VM that no tab has open as a file, or a disk of one of its snapshots
while it runs too:

- A disk, as the guest sees it: what the VM wrote over the image's disk or the disk file. As qcow2
  (no compression; what is all zeros isn't in it), or raw. QEMU, UTM and the like read both, and so
  does "A disk file" here. The disks of wasm-vm's images have no kernel on them (`vm.json` names one
  beside the disk): another emulator needs that too.
- The whole machine (`.wasmvm`): its name, settings, disk writes and snapshots, a suspended state too,
  and its disk file if it has one. Choose the file on the start page ("A disk file") or drop it there,
  in this browser or another, and it's a machine again. Its image isn't in it, so it starts where the
  page finds the same one: on a site with that image, or from the other site it came from. The Wisp
  token and the Tailscale key aren't in it either. As such a file can come from anybody, the page
  says what's in it first, and gives the machine your network and shared folder only if you say so.
  Until then it has none, however it's opened (its record says so); its Settings change that. A CD/DVD
  image isn't in the file, and the new machine starts without it; the snapshots taken with one say
  which file it was, and resume once it's inserted. The machine's further shared folders stay where
  they are: no file gives a machine one. How often it takes automatic snapshots goes along.

Files are written as they are made, never whole in memory: to where
the save dialog says in Chrome and Edge, elsewhere as a download through the page's service worker
(so the page has to come over https or from localhost). A raw disk leaves holes for its zeros where
the save dialog is, but a download has all of its bytes.

What the page kept before it had VMs (an image's disk writes, snapshots and settings) is its default
VM now, where it was: the first visit only adds the record (the start page does for the site's own
images; one of another image is listed once it was opened). So nothing is copied, a visit
interrupted there loses nothing, and a tab with an older version of the page still open has the same
machine, and the same lock on its disk.

An image from another origin than the page's (`?image=https://...`, or the page's image with such a
`?kernel=` or `?initrd=`) has a default VM of its own per origin: it doesn't get the disk writes or
snapshots of the site's own images, not even with the same disk. What such an image wrote before
the page told them apart isn't given to it either (it could be a site's own machine's), and isn't
deleted: "Storage" counts it with the others.

Disk writes go to an overlay in the browser's origin private file system (OPFS), one per disk of a
VM. The default VM's are keyed by the disk's content (its chunk list in `vm.json`), so a rebuilt
image starts with a fresh one. Reads look in the overlay first, then in the chunks. The overlay is
made durable when the guest flushes (`sync`), when the page is hidden or closed, and when the machine
stops: first the chunks written, then the index that says where they are, so it never points to a
chunk that isn't there. A guest that doesn't flush has the index written a quarter of a second after
its last write to a new chunk, or 5 seconds after the first one if it keeps writing. So a tab that
crashes, like a power cut, loses at most what the guest wrote since its last flush, as with any disk
that has a write cache. `#reset` in the
URL (or the "Reset disk" button) discards the VM's overlays and snapshots before it starts; in a
link it asks first. `?overlay=0` keeps the writes in memory only. If another tab already has the disk, this one keeps
its writes in memory and says so in the status line, and with a "writes not saved" badge in the bar
that stays (`?overlay=0` too). Overlays and snapshots live under `wasm-vm/` in the origin's OPFS
(in `disks/` and `snapshots/` for the default VMs of the page's own images, else in `vms/<id>/`).
Chunks that a resume or a deleted snapshot left behind are reused for the next writes, and the
overlay is compacted two seconds after the start and whenever a snapshot is deleted (in any tab):
the chunks in use move into the free room below them and the file is cut after the last one, so it
holds the live disk's chunks and the remaining snapshots' and no more. It works in steps of about
10 ms (2 MiB copied and flushed) between which the guest runs, and waits while an export reads the
overlay. A page closed or crashing during it leaves the disk and every snapshot as they were
(chunks are copied and flushed before an index points to them, and a moved chunk's old copy stays
until every index is rewritten).

The disk supports discard and write zeroes (virtio-blk `VIRTIO_BLK_F_DISCARD` and
`VIRTIO_BLK_F_WRITE_ZEROES`), so `fstrim -v /`, a filesystem mounted with `-o discard`, or
`blkdiscard` give the room of deleted files back: a discarded or zeroed range reads as zeros from
then on, and the overlay chunks it covers whole hold no data any more (chunks it covers in part get
zeros written). The chunks left free are reused, and the overlay is compacted three seconds after
the last discard. A snapshot keeps the chunks it points to. Chrome's `navigator.storage.estimate()`
counts the smaller file only once the page is reloaded (it keeps counting the room the open file
had); the file in OPFS is smaller at once.

When the browser's storage is full (its quota for the page, or the device's disk), the guest doesn't
get I/O errors, which can turn its filesystem read-only or damage it. The machine is paused, and a
card says so. Delete snapshots or offline images (the card opens both lists) and press Retry: the
guest's requests are then carried out in the order it made them, and it only sees a slow disk. Its
clock catches up as after a hidden page. "Continue with errors" gives the guest the I/O errors until
the machine starts again, and "Power off" stops it at once. A notice warns below 500 MB or 5 % of
free quota (looked at once a minute, and before a snapshot), where the browser tells: recent
versions of Chrome always report 10 GiB free. Check mode doesn't wait, a full storage is an I/O
error there. Every I/O error the guest gets is in the event log, with a notice (one a minute).

The disk's chunks are fetched as the guest reads them, so a network outage no longer turns into
I/O errors in the guest. A fetch that fails because the network is gone (the browser offline, a
broken connection, a server error: 408, 425, 429, 500, 502, 503 or 504) is tried again after
0.5 s, 1 s, 2 s, and then every 4 s. It is tried at once when the browser comes
back online or another fetch gets through. The guest's read just waits, however long it takes.
Meanwhile the status line says "waiting for network", with the error and how long it has waited,
and then "the network is back". The page's own files at boot (`vm.json`, the engine, the kernel
and initrd, `?replay=` and `?import=`) are retried the same way. They give up after 2 minutes
while the browser says it's online, because a network error there may really be CORS refusing
the URL. While the browser is offline they wait. An OCI pull waits while the browser is offline,
retries server errors for 2 minutes, and starts a layer over if its download breaks off. Real
errors still fail at once: a 404 is an I/O error in the guest (or the page's error), and so is a
chunk whose content doesn't match its hash. Check mode and replays stay exact: an outage only
delays the disk's replies, and they reach the guest at the same instruction counts.

`reboot` in the guest (PSCI SYSTEM_RESET) starts the machine again in the same tab: the same
image, URL options and devices, with the disks' writes (kept in memory too, with `?overlay=0`) and
a fresh memory. The terminal keeps what it showed, the display and the shared directory come back,
and the network starts over (the guest's connections are gone; the fetch and Tailscale networks
stay up, a Wisp server gets a new connection). `poweroff` stops the machine, and the "Power on"
button in the header starts it again the same way. The header's Reboot and Power off do the same
from the page (above), Reset and Force off without the guest. A page that resumed a snapshot boots on a reboot.
In check mode the run still ends at a reboot or a power off, so it replays.

Snapshots save the running machine to OPFS: every vCPU's registers and timers, the RAM pages that
aren't zeros, every device's state (GIC, UART with its FIFOs, RTC, virtio queues, the display's
buffers) and the disks' overlay indexes. The "Snapshot" button (or `window.vmSnapshot.take()`)
pauses the vCPUs for a moment to take one. "Snapshots" lists them, with Resume, Restore disk only,
Export, Name and note, and Delete, and so does "Snapshots" on the machine's card on the start page
(without Export). Each has a name ("Snapshot 3" unless you give it another), a note if you write one,
and a small picture of what the display showed, or without a display the terminal's last lines. They go
along with an export. While the machine is off, a snapshot has only its disks (it takes no room of its
own until the disk changes); the start page takes one too. It can't resume: "Restore disk only" puts the
disk back and boots.

The list is a tree: "Current state" and under it the snapshots it comes from, the newest first; what was
taken after one of them on another branch is indented below it. Before the machine goes back to a snapshot,
the page asks whether to take one of the current state first ("Save and go back", the default), so you can go
back and forth between branches; it doesn't ask when nothing would be lost, nor for `?resume=` and
`?restore=` in the URL. Snapshots share the disk chunks they have in common, and one you delete takes only its
own along: those after it stay, after the one before it. Each has the ids of the ones it comes from
(`parents` in its meta.json); one from before that has none and stands by itself, and so does an imported one
unless a snapshot it comes from is here too.

"Snapshots" also has automatic snapshots, per machine and off by default: every 30 minutes, every hour or
every day while the machine runs, the last 3 (or 1, 5, 10) kept. They're marked "Automatic" in the list, beside the
machine's way, not on it. Only they are deleted to make room for the next: one you give a name or a note is yours
from then on. None is taken while the machine is paused, its tab is hidden (then it's paused), or in a second tab of the
same machine; nor if it did nothing since the last snapshot, a vCPU was busy for more than half of the last minute, or
less than twice the room it needs is left. It's taken once that's over, and "Snapshots" says why there is none.
Nothing resumes one by itself. A snapshot pauses the machine, 0.1 to 0.3 s for the demo, and "Snapshots" says how long the last
one did. With more RAM in use than the page can copy aside at once (an eighth of the computer's, 1 GiB at most) it
can be a minute or more (49 s measured with 5 GiB in use).

`?resume=1` resumes the VM's latest snapshot instead of booting, and `?resume=<id>` resumes a
given one. The page must have the same image, devices, vCPUs and RAM. `?mem`, `?smp`
and `?ram` default to the snapshot's, and the engine says what doesn't match. A snapshot file can come
from anywhere, so the engine checks what it holds and refuses a state that no machine could have saved,
such as a disk request outside the guest's RAM. After a resume:
- The disks are back to what they were at the snapshot. Writes made after it are dropped.
- The URL loses `?resume=` (and `?restore=`): it was for once. Loading the page again, by a reload, the
  Back button or the same URL, boots with the disk as it is then, like a machine that was started normally.
  Until the machine is back, a reload resumes it.
- The network starts over. TCP connections the guest had open get resets, and UDP flows are gone.
  The guest keeps its address and DHCP lease, since the network always hands out the same ones.
- The shared directory's open files are reopened by path the next time the guest uses them. A file
  the host removed or renamed in the meantime gives an error.
- The guest's clock catches up with the time the snapshot sat, as if the guest had slept meanwhile.
  So `date` is right again, timers that came due meanwhile fire, and `uptime` counts the time too.
  This needs nothing in the guest (no agent, no NTP). The guest's counter (the clock its kernel
  runs on) moves forward in steps, only while every vCPU waits for an interrupt and the guest
  waits for no disk or shared directory reply: a guest caught in the middle of something would take the time that
  passed in a moment for a stall (the kernel's soft lockup, RCU stall and hung task warnings).
  - The steps are 30 seconds at most, so the timers that come due in one step fire before the
    next one is made. That way systemd's services ping their watchdogs in time, and systemd
    doesn't kill and restart them, which it does after one jump of more than 3 minutes. While a
    timer is due within 50 ms, the step only goes as far as that timer.
  - Each step runs the guest's timers that came due, and what they start, before the next one. An
    idle Alpine catches up an hour in under a second, or a few seconds with programs that wake up
    every second. Debian takes minutes: systemd's services and the hourly and daily jobs that came
    due keep it busy. So whatever is left 10 seconds after the resume goes in one step, at the next
    moment every vCPU waits with no timer due soon. If that step is longer than 3 minutes, systemd
    may restart the services whose watchdog it overran (journald, logind, udevd, networkd, ...).
    They come back by themselves.
  - `window.vmResumed.caughtUp` says when it was done, in how many steps and how long the last one
    was; `window.vmResumed.behindMs` says how far behind the clock is meanwhile.

  Limits:
  - A guest that is never quiet (a busy one) catches up only once it is idle. Until then its clock
    stays behind.
  - If the host's clock is behind the snapshot's (another machine), there is nothing to catch up.
  - `?catchup=0` turns this off: the guest's clock then continues from the snapshot's time, so its
    wall clock lags behind by however long the snapshot sat. The RTC reads the real time, so
    `hwclock -s` in the guest fixes this (Debian has it in util-linux-extra; without it,
    `date -s @$(cat /sys/class/rtc/rtc0/since_epoch)` does the same), and so do the QEMU guest
    agent (the page then sets the time, above) and NTP (chrony, systemd-timesyncd, busybox `ntpd`)
    if the guest has them.
- In check mode (`?check=1`) the clock follows the instructions, as always there: it doesn't catch
  up, so a resumed run and its replays stay the same.

A hidden page (another tab in front, a minimized window, a phone's home screen) pauses its vCPUs, so
an idle or busy guest costs no CPU there, and they go on when it's shown again. Back in sight the
guest's clock goes on from where it paused and then catches up with the time it was hidden the way a
resumed snapshot's does: in steps of at most 30 s while the guest is idle, the rest in one step
after 10 s, as if the guest had slept. So `date` is right again and the timers that came due fire,
without systemd's watchdogs or the kernel's hung-task check seeing one long stall (`?catchup=0`
doesn't change this; it is about snapshots). `?background=run` keeps the vCPUs running while hidden
(a build or a server that should go on). Phones (and Chrome under memory pressure) discard
background tabs and load them again when they're shown: so a page that stays hidden for 5 s takes an
automatic snapshot (if it can: a disk in OPFS, no 3D renderer, not check mode). A page loaded again
in that tab before its vCPUs ran again resumes it instead of booting (its clock catches up as any
resume's does) and the status line says so. If the tab closed or crashed instead, the start page and
the machine's next page offer it: "Resume where you left off". The snapshot is deleted once the
vCPUs went on for 5 s, since the disk moves on from it then: an older state is never resumed over
newer disk writes by itself. The Snapshots list marks it "automatic" while it's there.

"Pause" stops the vCPUs until "Resume", in sight too, with a badge over the screen; the clock
catches up as after a hidden page. (The guest can't shut down meanwhile: "Reset" and "Force off"
work.) "Suspend" saves the machine as a snapshot marked "suspended" and powers it off, and the tab
can be closed. The next start of the machine, in this tab or from the start page or its link,
resumes it by itself, with the RAM, CPUs and engine it had, whatever the settings are by then. The
snapshot is deleted like an automatic one, once the machine ran on for 5 s: a page that closes or
fails before resumes it again. `?fresh=1` boots instead, and the state is then an ordinary snapshot.
It isn't there for a machine with a 3D renderer, in check mode, or in a tab whose disk writes aren't
kept; if the state can't be saved (the storage is full, say), the machine goes on.

An update of the page usually brings another engine build. Snapshots taken before it go on working if
both builds save the machine the same way: each snapshot records the engine's version, format and layout, and
the format and the layout must match. (The layout is a fingerprint of the saved fields. The format
is raised by hand when a field means something else than before: src/engine/vm/snapshot.zig says
when, and a unit test asks.) If they don't match, or the devices don't, the page offers "Restore the
disk only": the disk goes back to the snapshot and the machine boots, as after a power cut. "Restore
disk only" in "Snapshots" (or `?restore=<id>`) does that with any snapshot. A snapshot taken
before this was recorded only gives its disk. (One from before machines without a display had a
power button resumes; its guest just doesn't have the button until it boots again.) The disk of a
snapshot imported from another site boots with a shared folder of its own (`#share=own`).

Check mode has snapshots too: take one as usual, and `?check=1&resume=1` resumes the latest
snapshot taken in check mode (and only those; a normal page resumes only normal ones), with the
engine build that took it: a replay must be of the recorded run. They have no "Restore disk only". The
snapshot is taken once the host owes the guest no disk or shared directory replies, after
comparing the reference interpreter with the vCPU in full (registers and all of RAM: if they
differ, the snapshot is refused with the difference). It saves the vCPU's machine only; a resume
makes the reference a copy of it again. The disks' writes, in memory in check mode, are saved
with the snapshot (compressed) and loaded into memory again on every resume. The run then goes
on in lockstep, the reference checking every slice as before. `?resume=` stays in the URL here, as the
run's start: nothing is lost by it (but it goes with `?overlay=1`, which keeps the writes). A resumed run's input log
(`window.vmInputLog()`) names the snapshot (`resumed`), and `?check=1&resume=<id>&replay=<url>`
replays it exactly, so a divergence found in a run resumed from a snapshot reproduces from that
snapshot. The log of the run that took the snapshot replays from boot only. The network starts
over after a resume, as always.

The snapshot's RAM pages and display buffers are compressed (deflate-raw, the browser's
`CompressionStream`) in independent 1 MiB blocks, by a pool of workers (one per core, at most 8)
that read and write the shared memory directly. So taking and resuming a snapshot uses every core.
A booted Alpine shell snapshot is about 15 MB instead of 55 MB, and a Debian 13 one about 90 MB
instead of 275 MB. Snapshots taken before compression (uncompressed) still resume. To keep the
pause short, the workers first copy the data aside and the vCPUs go on while the copy is compressed
and written (a Debian shell pauses for about 0.1 s instead of about 1 s). The copy takes memory
for a while: up to an eighth of what the browser says the device has (at most 1 GiB); data beyond
that is compressed before the vCPUs go on.

To move a snapshot to another browser, profile or machine, click "Export" next to it in
"Snapshots" (or call `window.vmSnapshot.download(id)`). This saves one file,
`wasm-vm-<id>.snapshot`, written as it's made to where the save dialog says (in browsers with
`showSaveFilePicker`, such as Chrome), else downloaded. The file holds the compressed snapshot and
the disk overlay chunks it needs (compressed too), plus a manifest naming the image and the engine
build, with a SHA-256 for every 4 MiB of it. A snapshot taken before compression is compressed on
the way. To bring it in, open a page of the same image (the same `vm.json`, e.g. the same site)
and click "Import", or drop the file onto the page, or pass `?import=<url>` (same origin, or a
server that allows CORS). The page reads the file part by part, checking it as it stores it in OPFS (so neither export nor
import holds the whole file in memory), and resumes it. The first resume copies the snapshot's disk chunks into the
local disk overlay. The import is refused with a message (and nothing kept) if the file isn't an export, has
a format version this page doesn't read (it reads versions 1 and 2), is truncated or damaged (a hash doesn't match), or is of another
image. One of an engine build that saves the machine another way (above) is imported too, and the
page offers its disk. A page
of `?kernel=` URLs (instead of an image) names its image by those URLs, so its exports only import
on the same URLs.

Every resume gives the guest a new VM generation ID (a `microsoft,vmgenid` device in the device
tree, which Linux 6.10 and later read; the demos' kernels have it built in): the kernel reseeds its
random number generator from it at once, so two machines resumed from one snapshot (two visits,
two tabs, two browsers) draw different random numbers, keys and UUIDs from then on. Check mode
doesn't change it, so its runs replay. (`/proc/sys/kernel/random/boot_id` is made once per boot,
so it stays the snapshot's; `head -c16 /dev/urandom | od` differs.)

The prebuilt boot snapshot: the site's demo comes with one, so a first visit gets a shell about
half a second after a 15 MB download instead of booting (about 15 s after a 16 MB download, here).
build/site.sh boots the demo just built in headless Chrome to its prompt, takes a snapshot and
exports it as `image/boot-snapshot.snapshot`, with `image/boot-snapshot.json` (its settings, the
engine build, its size and the boot's last lines of output); every deploy makes its own, with its
engines. The page resumes it (imported as any
`?import=`, named "prebuilt boot snapshot" in "Snapshots") when the visit uses the image's
defaults and the browser has nothing of its own for the image yet:
- no URL options but `?image=` or `?vm=` (and `?mem=32`, `?smp=2`, `?ram=512`, the snapshot's, or `?cache=`,
  `?background=`, `?prefetch=`), nothing after the `#` (no network, shared folder of its own,
  display, ...), not check mode, no `?resume=`, `?import=` or `?replay=`;
- a device with the RAM and cores for it: the snapshot has 2 vCPUs and the image's 512 MiB, which
  is the default RAM on a device of 2 GB or more and needs 2 cores (device.js). A resume takes the
  snapshot's vCPUs, so a PC with 4 or more cores gets 2 there instead of its default 4 (the boot is
  what more vCPUs speed up most). One snapshot for every device keeps the site and the CI run
  small: one at 4 vCPUs too would be another 15 MB and boot;
- the page's engine is the build that took it, or saves the machine the same way (above). They
  differ for a moment after a deploy, when the browser still has the page from before;
- no snapshot and no disk writes of the VM in this browser: resuming would put the disk back to
  the boot's and drop them. So the first visit resumes it, a later one boots its disk as it is
  then (as it did before), and "Reset disk" makes the next visit a first one again.

Anything else boots, and so does a visit whose download, import or resume fails (it boots with
`?fresh=1`). Before the snapshot the site build drops the guest's page cache and zeroes its free
memory (19 MB down to 15: what the guest reads again comes from the disk as it reads it). The
terminal shows the boot's last lines (the motd and the prompt), the status line
says "resumed the prebuilt boot snapshot", and the guest's clock catches up with the time since
the site was built in one step, at once (the demo has no watchdogs that the jump would upset): so
`date` is right at the prompt. "Boot fresh" in the bar (`?fresh=1`) boots instead.
`window.vmPrebuilt` says what became of it (`state`: none, not taken with `why`, failed, resumed).

Or run a bare test program:
```sh
zig build && zig-out/bin/wasm-vm serve --bare zig-out/bare/hello.elf
```
The bare test programs in `test/bare` are installed in `zig-out/bare`: `mmu.elf`, `faults.elf`,
`tlb.elf`, `cross.elf`, `pair.elf` and `pan.elf` exercise exceptions, EL0 and the MMU, `excl.elf`,
`gic.elf` and `timer.elf` the exclusives, the GIC and the timers, `spin.elf` (an atomics and
spinlock stress test) and `ipi.elf` (PSCI CPU_ON, IPIs, cross-vCPU code and TLB invalidation) are
for `?smp=4`, `boot.img` boots like a kernel and tests the boot protocol and PSCI, `simd.elf` tests
FP and AdvSIMD, `fp16.elf` half precision, complex numbers and FJCVTZS, `armv84.elf` the other
later instructions from ARMv8.1 to ARMv8.4, `wrap.elf` runs instructions at the end of the address space, `uart.elf` echoes a line typed into the terminal, and
`bench.elf` and `benchmmu.elf` measure speed with the MMU off and on.
Then open http://localhost:8080.
A bare program ends by spinning on a branch to itself (`b .`), and the run stops there, when
nothing can interrupt it: IRQs masked, or no timer armed. With IRQs unmasked and a timer armed, a
`b .` is only waiting, as a WFI is (a Linux program's `for (;;);`, which the timer preempts): the
vCPU sleeps until the timer or another interrupt, without using the host's CPU meanwhile.

### URL options
These are the console's (`console.html`); the site's own URL with any of them (`/?...`, `/#...`)
goes to the console with them, the plain one is the start page (which goes to the console at once
on a `wasm-vm serve --kernel` or `--bare`, which has no image). The console runs what its URL says,
else the server's `image/` (`serve --image`, or the site's demo),
else `kernel` (`serve --kernel`), else `bare.elf` (`serve --bare`). Options after `?` are sent to
the page's server; the ones after `#` stay in the browser. No secret goes into either (see
`#wisp=` and `#net=tailscale`).

- `?kernel=<url>`, `?initrd=<url>`, `?append=<command line>` (default
  `console=ttyAMA0 earlycon`), or `?bare=<url>`: what to run instead of what `serve` provides
- `?image=<url>`: an image from `wasm-vm image` (its directory or its `vm.json`); its kernel, initrd,
  command line and RAM are the defaults; the machine is the image's default VM (above). Of a disk
  only its size, chunk size, compression and chunk list count, and a `vm.json` with a malformed one
  is refused: any site can name its image here
- `?vm=<id>`: a VM of this browser instead (above): its image or disk file, disk writes, snapshots
  and settings
- `?entry=<n|title>`, `?extra=<args>`: with a full disk image, the boot entry (default: the boot
  config's default) and the arguments added to its command line (default: the image's); with a CD or
  DVD image, of the system on that
- `?from=disk`: a machine with a CD or DVD image in it starts from its disk or image all the same
- `?ram=<MiB>`: guest RAM (default 256, or the image's; at most a quarter of the device's memory:
  `navigator.deviceMemory`, an iPhone or iPad counting as 2 GB and a phone as 4 GB at most, so
  512 MiB there for the desktop demo; not in check mode). At most 3072 with engine32 and 15360
  with engine64 (half of that in check mode, whose reference interpreter has a RAM of its own); more
  than 3072 selects engine64 unless `?mem=` says otherwise
- `?prefetch=0`: no prefetch of the image's boot set (`boot-chunks.json`; never in check mode, which
  stays exact); `window.vmBootChunks()` gives the chunks this run read so far, as that file has
  them, and `window.vmLive.disk.waitMs` how long the guest waited for the disk
- `?cache=<MiB>`: the disk chunks kept in memory (default 32 MiB per GB of the device's memory, 16
  to 256 MiB; the one used longest ago goes first, a chunk fetched again mostly comes from the HTTP
  cache, and the guest's writes are never evicted)
- `?mem=64`: the Memory64 engine, for a browser with Memory64 (the page says so where there is none)
- `?smp=<n>`: vCPUs, 1 to 8 (default: the device's cores up to 4, 2 on a phone; 1 in check mode and for `?bare=`), each on a Web Worker of its own
- `?jit=0`: interpreter only, no wasm JIT
- `?check=1`: check mode; a reference interpreter runs in lockstep and the page shows the first
  divergence (one vCPU only), with snapshots too (above). A run replays exactly: the guest's clock
  follows the instructions, the RTC starts at a fixed time, disk writes stay in memory, and the
  disks' and the shared directory's replies reach the guest at fixed instruction counts (the vCPU
  waits for slow fetches), with the shared directory's times from the guest's clock (not the
  host's). Typing, the network's traffic and display input are logged with the instruction count
  they reached the guest at (`window.vmInputLog()`, or the "Save log" button: a file with the
  output so far too). The instruction counts don't depend on the block cache or the JIT: the same
  run with `?jit=0`, another `?threshold=`, the other engine build or another version of the engine
  whose changes are in the JIT, the IR or the block cache prints the same output at the same
  counts. (The run slices, timer interrupts and device accesses end JIT regions and interpreted
  blocks at exact instructions in check mode; the guest's clock is the same function of the
  instruction count however the run was cut into slices.)
- `?replay=<url>`: check mode with a recorded input log instead of the live inputs (no Wisp
  connection or fetches), so the recorded run, network included, replays exactly (with
  `#net=fetch` the log also has the CA the recording gave the guest). Or load a saved log with
  "Replay log" (or drop it on the page): the page starts again in check mode replaying it
  (`?replay=opfs:<name>`, the latest four loaded are kept in OPFS). The replay compares its output
  with the recorded output as it goes, and stops at the first difference (a character, or the
  same character printed at another instruction count), showing where it is and both sides' text
  there (`window.vmReplay`). Logs saved before check mode's counts became independent of the JIT
  (version 1, before #89) are refused with a message: their counts don't come again, so record
  the run again
- `?seed=<n>`: the RNG seed the kernel gets (default: random; 0 in check mode)
- `?rtc=<seconds>|now`: the RTC's time at boot, to the millisecond (default: now; 2026-01-01 in
  check mode)
- `#wisp=<ws:// or wss:// url>&dns=<ip[:port]>&ipv6=0`: the guest's network through
  a Wisp server (above, with `wasm-vm wisp`'s half-close, ping and traceroute; its token from the
  start page or Settings, or an old link's `&token=`, which the console takes out of the address
  bar at once); without it (or
  `#net=fetch` or `#net=tailscale`) the guest has no network card. IPv4 and, if the server reaches
  it, IPv6; `ipv6=0` keeps the guest IPv4 only
- `#net=fetch&ports=<port,...>&proxy=<url prefix>&proxyhosts=<host,...>`: the guest's network
  through the page's `fetch()`, no server (above; WebSockets through the browser's
  WebSocketStream or WebSocket); `ports` are the TCP ports that take HTTP or TLS (default
  80,443,8080,8443); `proxy` a CORS proxy for the URLs of all hosts or of `proxyhosts` (e.g.
  `wasm-vm cors-proxy`, above)
- `#net=tailscale&exitnode=<name|ip|auto>&hostname=<name>&controlurl=<url>&dns=<ip[:port]>&publish=<port>:<guest port>,...&ipv6=0&tsverbose=1`:
  the guest's network through the page's own node in your tailnet (above): its machines, and the
  internet through the exit node, and ports of the node that lead into the guest; the auth key from the start page or Settings (the tab keeps it;
  an old link's `&authkey=` is taken out of the address bar at once), without one the page shows
  Tailscale's login link
- `#share=opfs[:<dir>]|own|pick[:new]|off&tag=<tag>&ro=1&shares=off`: a directory shared with the guest over virtio-9p
  (above; `pick` remembers the folder, `pick:new` picks another); without it a Linux guest shares
  the OPFS directory `share`, another site's image one of its own, `own` (not in check mode), `off`:
  no shared directory; `<dir>` can't be the OPFS root nor the site's own data (above). `&ro=1`: the guest
  can only read it; `&shares=off`: without the machine's further shared folders
- `#display=1|<width>x<height>|auto|0&scale=<1-4>&view=fit|100&render=webgl|offscreen|main&gpu=2d|virgl|venus|virgl,venus&kbd=<layout>&desktop=0|1`: a
  display and a keyboard, tablet and mouse (above; `scale`: auto's screen pixels a guest pixel, `view`: a mode of its own fitted to the page or as large as it is, `render`: who draws the canvas, `gpu=virgl`: 3D
  too, `gpu=venus`: Vulkan, `kbd`: the guest's keyboard layout, `desktop=0`: an image with a
  desktop, the desktop demo, doesn't start it at boot; default 1, it does); without
  it the guest has neither, unless the image has a display of its own (its `vm.json`'s `"display"`:
  the desktop demo's), which `#display=0` turns off
- `#oci=<ref>&cmd=<command>&entrypoint=<command>&shell=1&pull=1&max=<MiB>&auth=<user>[:<token>]&proxy=<url prefix>&proxyhosts=<hosts>`: an
  OCI image the page pulls from a registry that allows CORS (above; or a static one under a path,
  e.g. the site's `#oci=https://rasek91.github.io/wasm-vm/registry/alpine:3.24`), on the kernel and
  initramfs of the image; `&auth=`: credentials for a private one; `&proxy=`: through a CORS proxy
  (`wasm-vm cors-proxy --registry`) for the registries that send no CORS headers (above)
- `?overlay=0`: disk writes stay in memory instead of OPFS (no snapshots then, but in check mode,
  where it's the default and snapshots keep the writes; `?overlay=1` keeps them in OPFS)
- `?resume=1|<id>`: resume the VM's latest snapshot (or snapshot `<id>`) instead of booting; with
  `?check=1` the latest one taken in check mode, and with `?replay=` too a log of a run resumed
  from it; the URL loses it once the machine is back (above)
- `?restore=<id>`: put only the disk back to snapshot `<id>`, then boot (above); the URL loses it, so
  a reload keeps the writes made since
- `?catchup=0`: resuming, the guest's clock continues from the snapshot's time instead of catching
  up with the time the snapshot sat (above; check mode never catches up)
- `?background=run`: the vCPUs keep running while the page is hidden (by default they pause, above)
- `?import=<url>`: import the snapshot export file at `<url>` and resume it (above)
- `?fresh=1`: boot, instead of resuming the image's prebuilt boot snapshot (above)
- `#reset`: discard the VM's disk overlays and snapshots before starting (a link with
  it asks first, as with `?resume=`, `?restore=` and `?import=`)
- `?threshold=<n>`: interpreted runs before a block is compiled (default 1024 for a kernel, 512 for a
  `?bare=` program)

## Deploy
### The page: GitHub Pages
`.github/workflows/pages.yml` builds the site (`build/site.sh`), tests it (`zig build e2e`) and
uploads it as the `github-pages` artifact on every pull request and push to main. It deploys it from
main only when the repository is set up for it; until then the deploy job is skipped. To turn it on:
1. Pages for a private repository needs a paid plan (GitHub Pro, Team or Enterprise); on the free
   plan the repository has to be public.
2. Settings > Pages > Build and deployment > Source: **GitHub Actions**.
3. Settings > Secrets and variables > Actions > Variables: a repository variable `PAGES_ENABLED`
   with the value `true` (or `gh variable set PAGES_ENABLED --body true`).
4. Run the workflow on main: Actions > pages > Run workflow (or
   `gh workflow run pages.yml --ref main`), or push to main.

The site is then at `https://<owner>.github.io/wasm-vm/` and boots the demo;
`#wisp=wss://<your wisp server>/` (with its token on the start page) gives it a network. Pages can't send the COOP/COEP
headers that make the page cross-origin isolated (needed for the shared memory of the vCPUs):
the page's service worker (`web/sw.js`) adds them, so the first visit reloads once. It sends
`Cross-Origin-Embedder-Policy: require-corp` in every browser (`credentialless` isn't in Safari).
It also keeps the page's files for offline use, all of one version: `build/site.sh` writes the
version and every file's SHA-256 into it, so a deployment is a new version, which the page picks
up on its next load online (above, the demo). The same goes for any other static host serving
`zig-out/site` over https. After deploying,
the workflow boots the live site with `zig build e2e` (both engines, and `#oci=` from its
registry).

#### Content-Security-Policy
Whatever text of an image, a manifest or a server the page shows, only its own scripts run: its
policy allows scripts and workers from its own site and the inline scripts of its HTML files (by
their hashes, which the build puts in), WebAssembly but no `eval()`, no plugins and no form that
sends anywhere. Connections stay open to any host (images, Wisp servers and proxies may be
anywhere). No other site may show the page in a frame, where a click could be made to land on
Import or a folder's button. `test/node/csp.mjs` checks the hashes, and `zig build e2e` fails on
anything the policy blocks.

The policy is a `<meta>` in the HTML files and a header, from `wasm-vm serve` and `web/sw.js`. A
browser takes the part about frames only from a header, so on a host that sends none (GitHub Pages)
it comes with the service worker: on a browser's very first visit the start page can still be
framed. The console can't be used in a frame even then: it reloads through the service worker before
it starts. A host that can send headers should send `Content-Security-Policy: frame-ancestors 'none'`.

### Images: ghcr.io, and the site's static registry
The workflows push every image to the GitHub Container Registry, under
`ghcr.io/<owner>/wasm-vm/`, with the `GITHUB_TOKEN` (`packages: write`, only in a job that pushes
what another one built, and not for pull requests from forks or Dependabot's), labelled with
`org.opencontainers.image.source` (so the packages show on the repository's page):

| what | where | how to use it |
|---|---|---|
| the site: the page and the demo | `https://rasek91.github.io/wasm-vm/` | a browser |
| the desktop demo (Weston, Mesa's virgl) | `https://rasek91.github.io/wasm-vm/?image=desktop/#display=1&gpu=virgl` (in the site, `desktop/`) | a browser with WebGL 2 |
| the demo OCI image (Alpine's minirootfs, linux/arm64) for `#oci=` | `https://rasek91.github.io/wasm-vm/registry/alpine:3.24` (static files in the site, `registry/`) | `#oci=` only: `https://rasek91.github.io/wasm-vm/#oci=https://rasek91.github.io/wasm-vm/registry/alpine:3.24` |
| the same image, the same digests | `ghcr.io/rasek91/wasm-vm/alpine:3.24` (`latest`) | `docker pull --platform linux/arm64`, podman, `oras`, `wasm-vm image --oci` |
| the demo image (`zig-out/site/image`) as an OCI artifact | `ghcr.io/rasek91/wasm-vm/demo:main` | `oras pull ghcr.io/rasek91/wasm-vm/demo:main` gives `image/`; `wasm-vm serve --image image/` |
| the Wisp server, linux/amd64 and linux/arm64 | `ghcr.io/rasek91/wasm-vm/wisp:main` | `docker run` (below) |

- Tags: `main` and `sha-<commit>` from main, `1.2.3`, `1.2` and `latest` from a tag `v1.2.3`,
  `pr-<number>` from a pull request of this repository (pull requests from forks only build). The
  demo OCI image keeps its own tags, `3.24` and `latest` (it changes only with build/demo-oci.sh).
- The site's registry is for the page only: GitHub Pages sends every file as
  `application/octet-stream` and has no token endpoint, which the page doesn't need and docker and
  podman do; they pull from ghcr.io, which the page can't (no CORS). Both have the same bytes:
  build/demo-oci.sh makes the image from the Alpine release alone (no time stamps), the site has
  it through build/static-registry.sh, and pages.yml pushes the same layout to ghcr.io with
  `oras cp` and checks that the digests agree. Pages caches files for 10 minutes, so a moved tag
  may take that long to show (digests never change).
- Pages' limits: the site under 1 GB, each file under 100 MB (build/site.sh checks both; the
  registry adds 4 MB), about 100 GB of traffic a month. Larger images belong on ghcr.io (or a
  registry with CORS), not in the site.
- Visibility: the packages a workflow of a public repository creates with its `GITHUB_TOKEN` are
  public and linked to the repository from the start (so it was here: anonymous pulls work). If
  one ends up private (a private repository, or one pushed by hand), its owner makes it public on
  the package's page: Package settings > Danger Zone > Change visibility > Public (there is no API
  for it).
- Old versions: `.github/workflows/ghcr-cleanup.yml` runs build/ghcr-cleanup.sh, which lists every
  version of the three packages, whether it is kept or deleted, and why. The rules:
  - only `pr-<n>` and `sha-<commit>` tags can go: a version with any other tag (`main`, `latest`,
    `3.24`, `1.2.3`, `1.2`) stays, and a version goes only if all its tags can go (ghcr.io can't
    remove one tag of a version);
  - `pr-<n>` stays while pull request #n is open; `sha-<commit>` stays for the last 10 builds of main
    (`--keep`), and goes for older ones and for a pull request's test merge commit (wisp.yml tags
    those too);
  - what a kept version refers to stays with it: a multi-arch index (the wisp image, and the demo OCI
    image's index of its linux/arm64 image) is one version and each platform's manifest another,
    untagged one. Deleting such an untagged manifest breaks the kept tag (`docker pull` of that
    platform fails), so before anything untagged goes, every kept index is read from the registry
    and its platforms are kept, and so are signatures and attestations (manifests with a `subject`)
    of what is kept (an attestation's own tag, `sha256-<digest>`, always stays). If a kept version's
    manifest can't be read, nothing is deleted;
  - anything else untagged goes: with the index that refers to it, or, if nothing does, once it is
    6 hours old (`--min-age`; a younger one may be a platform of a push that hasn't put up its index
    yet). Before deleting a version the script reads it again and leaves it if its tags changed.

  `build/ghcr-cleanup.sh wisp demo alpine` (gh logged in with `read:packages`) prints the list and
  deletes nothing; build/ghcr-cleanup-test.sh tests the rules on made-up packages. The workflow
  lists on every pull request, weekly and by hand; for a closed pull request only its `pr-<n>`
  versions and their platforms. It deletes only when run by hand (Actions > ghcr-cleanup > Run
  workflow, "delete" checked) or, for the schedule and closed pull requests, once the repository
  variable `GHCR_CLEANUP_DELETE` is `true` (`gh variable set GHCR_CLEANUP_DELETE --body true`).

### The network: `wasm-vm wisp` in a container
`build/Dockerfile.wisp` builds the static binary with Zig and puts it alone on an empty image
(`FROM scratch`, about 11 MB, running as `nobody`). It listens on 0.0.0.0:8080 and takes the token
from the `WISP_TOKEN` environment variable (`--token-env`; arguments after the image replace that):
```sh
docker run --rm -p 8080:8080 -e WISP_TOKEN="$(openssl rand -hex 32)" ghcr.io/rasek91/wasm-vm/wisp:main
docker build -f build/Dockerfile.wisp -t wasm-vm-wisp .     # or build it yourself
docker run --rm -p 8080:8080 -e WISP_TOKEN="$(openssl rand -hex 32)" wasm-vm-wisp
docker run --rm -p 8080:8080 -v $PWD/token:/token:ro wasm-vm-wisp --token-file /token --origin https://<owner>.github.io
```
- The token is required (16 to 256 characters of `A-Z a-z 0-9 . _ ~ -`, e.g.
  `openssl rand -hex 32`). The page sends it as a `wisp-token.<token>` WebSocket subprotocol (other
  clients may use `Authorization: Bearer <token>`); a wrong one gets HTTP 401. Never in the URL: a
  request with `?token=` is refused (401, saying why), whatever the token, and the server logs no
  request's query. To check a server and its token:
  `curl -i -H "Authorization: Bearer $(cat token)" http://127.0.0.1:8080/` answers
  `426 Upgrade Required` (the token is right; 401 if not, 403 with an `Origin` it doesn't allow).
- The egress policy keeps the server from being an open proxy: by default every public address is
  allowed, while private, loopback, link-local, CGNAT, multicast and other non-public ranges (IPv4
  and IPv6, also when a hostname resolves to them) and port 25 are blocked. `--allow`, `--deny`
  and `--allow-only` change that (with `--allow-only`, `--allow port:` rules alone allow only those
  ports, to any public address: `--allow port:80 --allow port:443 --allow-only` is the web only;
  with CIDRs or hostnames too, both have to match), `--origin https://<owner>.github.io` accepts
  only that page,
  and `--max-conns`, `--max-streams` and `--rate` limit the use (`wasm-vm wisp` lists them all).
- `--deny-local-nets` also denies the networks the machine is on and its own addresses, whatever
  they are. Use it for a server on a LAN with public IPv6 addresses, where every device has one and
  the default denials don't cover it, or on a VPS, whose own services listen on its public address:
  without it the guests reach these from the inside, past the router's or the provider's firewall.
  The server reads the interfaces' addresses and the routes without a gateway from the kernel (not
  the default route, nor a VPN's `0.0.0.0/1` or `2000::/3`), again every 10 s, logs what it denies,
  and doesn't start if it can't read them. An `--allow` CIDR lifts it for its range. It also denies
  168.63.129.16, Azure's host. What the machine can't know needs a `--deny` of its own: other
  networks behind the router (e.g. all of the /56 it got), a public IPv4 address that the router or
  the cloud translates (AWS, GCP), and in a container, which sees only its own network, the host's
  (or run it with `--network host`).
- `GET /healthz` answers 200 without a token: the platform's health check.
- IPv6: the guests get it only if the server can connect over IPv6 (above). Docker's default
  network has no IPv6, so there they stay IPv4 only; with a network that has it (`docker network
  create --ipv6`, or `--network host`) they get IPv6 too. `--deny ::/0` turns it off for them.
- Ping (the ICMP extension, above): Docker sets `net.ipv4.ping_group_range` to every group in a
  container's network, so `nobody` can open ping sockets and the log says `icmp ipv4 ping, ipv6
  ping`. Where a platform doesn't, the log warns and the guests' pings beyond the gateway go
  unanswered; `--sysctl net.ipv4.ping_group_range="0 2147483647"` on `docker run` (or the
  platform's equivalent) allows them, as would running as root with `CAP_NET_RAW` (raw sockets),
  which the image doesn't.
  ICMP errors and traceroute (the ICMP errors extension) need no more: they come from the error
  queues of the UDP and ping sockets, which `nobody` has, so the log says `icmp errors on`
  (traceroute -I and pings' errors need the ping sockets, UDP traceroute nothing), and so do TCP's
  (`tcp icmp errors on`: TCP sockets' `IP_TTL` and error queues).
- It speaks plain ws://. A page on https (Pages) can only open wss://, so it needs TLS in front of it,
  which the platforms below provide: the page's URL then has `#wisp=wss://<host>/`.
  The exception is your own machine: the site on Pages may open `ws://127.0.0.1:8080/` (e.g. the
  container above), after Chrome has asked you whether the site may reach your local network.
- Check the platform's terms first: some don't allow running a general-purpose proxy.

On a platform (each builds the image from this repository's `build/Dockerfile.wisp`, or runs
`ghcr.io/rasek91/wasm-vm/wisp:main` or one you built and pushed to a registry of yours):
- **Hugging Face Docker Spaces**: a Space with the Docker SDK, its `README.md` header saying
  `sdk: docker` and `app_port: 8080`; the Space's repository needs the Dockerfile as `Dockerfile`
  at its top with `build.zig`, `build.zig.zon` and `src/` next to it. Add `WISP_TOKEN` as a secret
  (Settings > Variables and secrets). URL: `wss://<user>-<space>.hf.space/`.
- **Fly.io**: `fly launch --dockerfile build/Dockerfile.wisp --internal-port 8080 --no-deploy`, then
  `fly secrets set WISP_TOKEN=<token>`, an HTTP check on `/healthz` in `fly.toml`
  (`[[http_service.checks]]`), and `fly deploy`. URL: `wss://<app>.fly.dev/`.
- **Render**: a Web Service from the repository with the Docker runtime, Dockerfile path
  `build/Dockerfile.wisp`, build context `.`, the environment variables `WISP_TOKEN` (the token)
  and `PORT=8080`, and the health check path `/healthz`. URL: `wss://<service>.onrender.com/`.
- **Koyeb**: a Web Service from the repository with the Dockerfile builder (location
  `build/Dockerfile.wisp`), port 8080 (HTTP, path `/`), a secret `WISP_TOKEN` given to the service
  as the environment variable `WISP_TOKEN`, and an HTTP health check on `/healthz`. URL:
  `wss://<app>-<org>.koyeb.app/`.

### The network on a Raspberry Pi
`deploy/pi/` runs `wasm-vm wisp` as a service on a Raspberry Pi at home (a Pi 3 or later, with a
64-bit kernel; a 32-bit userland is fine, the binary is static) or on any systemd Linux on arm64 or
amd64, and makes the Pi a Tailscale exit node. No container engine: `deploy/pi/setup.sh` takes the
static binary out of `ghcr.io/rasek91/wasm-vm/wisp` with the registry's HTTP API.

By hand, once:
1. Flash Raspberry Pi OS Lite with Raspberry Pi Imager, with ssh on (a key, no password) and the
   Wi-Fi or Ethernet set. Pi 3s and later boot a 64-bit kernel by default (`uname -m` says
   `aarch64`).
2. `ssh pi@<pi-lan-ip>`; `sudo apt update && sudo apt full-upgrade`.
3. Tailscale (optional, for the exit node): `curl -fsSL https://tailscale.com/install.sh | sh`, then
   `sudo tailscale up` and log in.
4. Copy `deploy/pi/` to the Pi and run `sudo ./setup.sh` (again after a change: it keeps the token
   and the options file). `--origin <page>` (repeatable) names the pages that may use the server
   (default: `https://rasek91.github.io`, `http://localhost:8080` and `http://127.0.0.1:8080`; a fork's
   owner names their own), `--port` the port (8080), `--image` a tag or digest to follow,
   `--no-exit-node` leaves Tailscale alone; `./setup.sh --help` lists the rest.
5. The exit node: approve it in Tailscale's admin console (Machines > the Pi > Edit route
   settings > Use as exit node). Until then it is only advertised.
6. The router: forward TCP 8080 (the server) to the Pi for the networks whose browsers use it,
   and UDP 41641 (Tailscale's port) for direct connections to it. Only within your own networks:
   the server needs no port open to the internet (see the https note below).

What `setup.sh` installs:
- `/usr/local/lib/wasm-vm-wisp/wasm-vm`, out of the image for the machine's platform, every
  manifest and blob checked against its sha256 digest; the previous one stays as `wasm-vm.prev`.
  `/var/lib/wasm-vm-wisp/installed.json` says which digest is installed, and the commit it is from.
  Only an image that `.github/workflows/wisp.yml` of the image's repository built for `main` or a
  version tag is installed (a fork's too, from `ghcr.io/<owner>/<repository>/wisp`): the updater
  checks GitHub's attestation of it with `gh attestation verify`. It downloads that GitHub CLI
  itself (a fixed version, by its sha256, next to the binary, 40 MB); no GitHub login is needed.
- `/etc/wasm-vm-wisp/token`: a new random token (64 hex digits), root's only, never printed. The
  page needs it (its start page's Wisp token): `sudo cat /etc/wasm-vm-wisp/token`. The service gets a copy from systemd
  (`LoadCredential`), so the server itself can't read the file.
- `/etc/wasm-vm-wisp/wisp.env`: the image to follow (`WISP_IMAGE`) and the server's options
  (`WISP_ARGS`): the pages (`--origin`), at most 16 browsers at once (`--max-conns`), 128 streams
  each, 8 MiB/s each way per browser (`--rate`), no SMTP (`--deny port:25`), and web, DNS and ssh
  only (`--allow port:22 --allow port:53 --allow port:80 --allow port:443 --allow-only`). Private,
  loopback, link-local and CGNAT addresses stay refused, and the service adds a `--deny` for every
  network the Pi is on (`wasm-vm-wisp-start`, `wasm-vm-local-nets`: the LAN's IPv6 prefix is
  public, so the default denials don't cover it; the health timer restarts the service when the
  router hands out a new one). So the guests reach neither the LAN, the router, the Pi itself nor
  the tailnet, over IPv4 or IPv6. `WISP_ADDR=0.0.0.0` listens on IPv4 only, not on the Pi's
  public IPv6 address. After a change: `sudo systemctl restart wasm-vm-wisp`.
  If the Pi gets an IPv6 address and route from the router but IPv6 doesn't reach the internet
  (`curl -6 https://one.one.one.one` times out), add `--deny ::/0`: the guests then stay on IPv4 at
  once, instead of waiting for IPv6 connects that time out.
- `wasm-vm-wisp.service`: `Restart=always`, a user of its own made up at each start
  (`DynamicUser`), no capabilities, `NoNewPrivileges`, a read-only system (`ProtectSystem=strict`),
  no home directories, private `/tmp` and `/dev`, no kernel or cgroup settings, at most 256 MB.
  Its seccomp settings (`SystemCallFilter`, `RestrictAddressFamilies`) cover only the
  architectures systemd was built for: under a 32-bit userland (armhf systemd) they don't apply to
  the aarch64 binary; under a 64-bit one they do.
- `wasm-vm-wisp-health.timer`: every minute, `/healthz`; three misses in a row restart the service.
- `wasm-vm-wisp-update.timer`: daily, `wasm-vm-wisp-update` resolves `WISP_IMAGE` (a tag moves to
  its newest digest; `...@sha256:<digest>` stays put), installs a newer binary, restarts the
  service and puts the old one back if `/healthz` doesn't answer within 30 s. It leaves the
  installed one alone, and the unit fails with the reason, if the new image has no valid attestation
  (none from before December 2026 has one, nor a pull request's) or if the tag went back to an older
  image (`--force` takes it). The new binary is first tried as a user without any rights or network.
  `sudo wasm-vm-wisp-update --check` tells whether there is a newer one, `--image <ref> --save`
  switches to another tag or digest, `--binary <file>` installs one you built
  (`zig build cli -Dtarget=aarch64-linux-musl`; the timer then leaves it alone until `--force`),
  `--rollback` goes back to the previous one.
- With Tailscale logged in: IP forwarding, `tailscale set --advertise-exit-node`, and
  `wasm-vm-exit-node-guard.service`, which drops what the exit node's clients send to private,
  link-local and CGNAT addresses and to the networks the Pi is on (Tailscale would forward it into
  the LAN). IPv6 forwarding is on globally (`all.forwarding`) while the interfaces stay hosts
  (their own `forwarding` 0), so dhcpcd and the kernel keep taking the router's advertisements
  and the Pi keeps its own IPv6 route.
  Funnel, Tailscale SSH and the tailnet's other settings stay as they are.
- Logs go to the journal; cap it so the SD card isn't worn out (`SystemMaxUse=64M` in
  `/etc/systemd/journald.conf.d/`). The token is never logged.

The page reaches the server at `ws://<pi-lan-ip>:8080/`:
- From a page on `http://localhost` or `http://127.0.0.1` (`wasm-vm serve`):
  `http://127.0.0.1:8080/#wisp=ws://<pi-lan-ip>:8080/`, with the token on the start page (or in
  Settings). Chrome's local network access
  checks (formerly Private Network Access) don't get in the way: they ask only when a page goes to
  a more private address than its own, and the loopback page is already the most private.
- From an https page (the site on Pages): browsers don't open `ws://` to a LAN address (mixed
  content); Chrome does for now, only with "Local network" allowed for the site (see
  "The ways out" in Usage, by the Wisp server), and a phone needs `wss://`.
  Its way to the Pi is the page's Tailscale backend with the Pi as the exit node. Devices in the
  tailnet can also get `wss://` from the Pi without opening anything to the internet:
  `sudo tailscale serve --bg --https=443 http://127.0.0.1:8080` gives
  `wss://<pi>.<tailnet>.ts.net/` (HTTPS within the tailnet only, with the tailnet's HTTPS
  certificates turned on in the admin console's DNS page; `tailscale serve reset` undoes it); a
  page on the web still needs "Local network" allowed for it (a 100.x address).
  Tailscale Funnel would put the same on the internet; `deploy/pi/` doesn't turn it on.
- Older binaries (before `--allow-only` took port rules alone) refuse every stream with the
  options above: follow `main`, or remove the `--allow port:` rules and `--allow-only` before
  pinning an older digest.

## Licences
- wasm-vm: Apache License 2.0 (`LICENSE`).
- `tailnet.wasm` (`build/tailnet.sh`): wasm-vm's src/tailnet/ compiled with Go and the modules it
  uses, among them [Tailscale](https://github.com/tailscale/tailscale) and wireguard-go (BSD-3 and
  MIT), gVisor (Apache 2.0) and Go itself (BSD-3), unmodified; `tailnet-licenses.txt` next to it has
  each one's licence. `wasm_exec.js` is the Go toolchain's (BSD-3).
- `web/vendor/`: xterm.js, MIT; its version and checksums in
  `web/vendor/README.md`.
- The demo image (`build/demo-image.sh`): [Alpine Linux](https://alpinelinux.org) v3.24 for aarch64,
  its minirootfs, its packages and their dependencies and its linux-virt kernel, unmodified but for
  a few configuration files. Each package is under its own licence (the Linux kernel, busybox and
  others under the GPL, the rest under MIT, BSD, Apache and other licences). The image's
  `SOURCES.txt` lists every file it was made of with its sha256 and licence (and the package
  index, `APKINDEX.tar.gz` next to it); their sources are in
  [aports](https://gitlab.alpinelinux.org/alpine/aports) (branch 3.24-stable) and at
  https://distfiles.alpinelinux.org. The demo is not made or endorsed by the Alpine Linux project.
- The desktop demo (`DEMO=desktop build/demo-image.sh`, the site's `desktop/`): the same, from
  Alpine Linux v3.25 (aports branch 3.25-stable), and glmark2 from edge/testing (aports master);
  its `SOURCES.txt` lists them, with the indexes `APKINDEX*.tar.gz` next to it.
