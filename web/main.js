// The page: xterm.js on the main thread, the engine in one Worker per vCPU on a shared
// WebAssembly.Memory. It is the console (console.html); the site's index.html is the start page
// (landing.js), which sends a URL with any option here at once, so old links keep working.
//
// The console (console.html, console.css; ui.js, terms.js): the header has the power state and
// controls (Power on, Power off and Reboot through the guest, Reset and Force off at once:
// window.vmPower, window.vmPowerControls, a vm-power event), the network's badge and the tools; the
// console, the screen and the extra terminals are closable tabs (window.vmTerminals); the event
// log (log.js's entries) is a panel (window.vmEventLog); the bottom bar has the machine's figures
// and the status line; a light or dark theme.
//
// URL options:
//   ?kernel=<url>    an arm64 Linux kernel to boot: Image, Image.gz or EFI zboot (vmlinuz); the
//                    default is kernel, which `wasm-vm serve --kernel` provides
//   ?initrd=<url>    an initramfs for the kernel (default: initrd if `wasm-vm serve --initrd`)
//   ?append=<text>   the kernel command line (default: console=ttyAMA0 earlycon)
//   ?bare=<url>      a bare aarch64 ELF instead (default: bare.elf, from `wasm-vm serve --bare`)
//   ?image=<url>     a VM image from `wasm-vm image`: its directory or its vm.json (default: image/,
//                    from `wasm-vm serve --image`). Its kernel, initrd, command line and RAM size are
//                    the defaults; its disks are attached as virtio-blk and their chunks load lazily.
//                    A full disk image (`wasm-vm image --disk`) has no kernel: the direct loader
//                    boots the kernel, initrd and command line of the disk's boot configuration
//                    (extlinux.conf, loader entries, unified kernel images or grub.cfg; without one
//                    the newest kernel in /boot or /), with the image's extra arguments.
//   ?vm=<id>         a VM of this browser (vms.js): its image, disks, snapshots and settings, instead
//                    of ?image= (which opens the image's default VM, made the first time).
//                    window.vmVms: { current, list(), create(name, { settings }) (another VM of this
//                    page's image), remove(id) }
//   ?entry=<n|title> full disks: the boot entry (default: the configuration's default; without a
//                    configuration, one of the kernels)
//   ?extra=<text>    full disks: arguments added to the entry's command line (default: the image's,
//                    console=ttyAMA0; for a CD image and a machine without an image those of
//                    PATIENCE); ?append= replaces the entry's command line instead
//   ?from=disk       a machine with a CD or DVD image in it starts from its disk, or its image, all
//                    the same. Default: from the first CD image that the direct loader finds an
//                    installer or a live system on, if one does (?entry=, ?extra= and ?append= are
//                    for that then)
//   ?ram=<MiB>       guest RAM (default 256, or the image's; on a device with less memory less:
//                    at most a quarter of it, device.js, except in check mode)
//   ?cache=<MiB>     the disks' chunk cache in memory (default 16 to 256, by the device's memory:
//                    device.js); window.vmDevice: { gb, ram, cache } as the page chose them
//   ?prefetch=0      no prefetch of the image's boot set (its boot-chunks.json: the chunks the boot
//                    reads, fetched 8 at a time once the kernel and initrd are in; never in check
//                    mode); window.vmBootChunks() gives what this run read so far, as that file has it
//   ?smp=<n>         vCPUs, 1 to 8 (default: the host's cores, at most 4, 2 on a phone; 1 in check
//                    mode and for ?bare=), each on a worker of its own
//   ?mem=32|64       the engine build (default 32; 64 for more than 3072 MiB of RAM)
//   ?jit=0|1         the wasm JIT (default 1); 0 runs everything on the interpreter
//   ?check=1         check mode: a reference interpreter runs in lockstep and the run stops at the
//                    first divergence (one vCPU only). The guest's clock follows the instructions,
//                    not the host's time, the RTC starts at a fixed time (?rtc=), the disks' writes
//                    stay in memory (?overlay=), and the disks' and the shared directory's replies
//                    reach the guest at fixed instruction counts however long the host takes (the
//                    vCPU waits for them: worker.js). So a run replays exactly, divergence
//                    included, with the same seed, image and shared files. Inputs from outside
//                    (typing, the Wisp server's messages, the display's input events) reach the
//                    guest at the start of a slice and are logged with its instruction count:
//                    window.vmInputLog() is the log (JSON-able), for ?replay=; the "Save log" button
//                    saves it as a file. window.vmInsnsAt(i) gives the instruction count at which
//                    output character i was printed. The instruction counts don't depend on the
//                    block cache or the JIT (engine/vm/machine.zig `exact`): the same run with
//                    ?jit=0, another ?threshold= or another build of the engine is the same.
//   ?replay=<url>    check mode: the inputs from outside come from this input log (a recorded run's
//                    window.vmInputLog(), see replay.js) at its instruction counts, and the live
//                    ones are dropped (no Wisp connection is made), so the run replays the recorded
//                    one exactly, network traffic included. The page needs the same image, seed,
//                    ?rtc, shared files and devices (#wisp or #net, #share, #display) as the
//                    recorded run. With #net=fetch the log also has the CA the recording put into
//                    the initramfs, and the replay uses it (no fetch network is started). The log
//                    has the recorded output too: the replay compares its own with it as it goes,
//                    and stops at the first difference, saying where it is (window.vmReplay).
//                    ?replay=opfs:<name> is a log the "Replay log" button stored (replay.js).
//   ?seed=<n>        the RNG seed the kernel gets (default: random; 0 in check mode, so it replays)
//   ?rtc=<s>|now     the real-time clock's time at boot in seconds since 1970, to the millisecond
//                    (default: now; in check mode 1767225600, 2026-01-01, so it replays)
//   ?threshold=<n>   interpreted runs before a block is compiled (default 1024 for a kernel, 512 for
//                    a ?bare= program, which is short; 1 in check mode)
//   ?overlay=0       the disks' writes stay in memory (gone with the page) instead of going to their
//                    OPFS overlay; no snapshots then, except in check mode (the default there, so
//                    every run starts from the same disk), whose snapshots keep the writes. The
//                    default (1) keeps them in OPFS, per VM and disk (vms.js; a changed image starts
//                    with a fresh overlay), so they survive a reload. If another tab has the VM
//                    open, its writes stay in memory (the status line says so).
//   ?resume=1|<id>   resumes the latest snapshot of this image (or snapshot <id>) instead of booting.
//                    The page needs the same image, devices (#wisp, #share, #display), vCPUs and RAM
//                    as when it was taken (?mem, ?smp and ?ram default to the snapshot's), and an
//                    engine build that saves the machine the same way (snapshot.js readsMachine),
//                    else it offers ?restore=; the disks go back to what they were then. With
//                    ?check=1 it resumes a snapshot taken in check mode (only those, and only by the
//                    same engine build), and the run goes on in lockstep; with ?replay= too, the
//                    log of a run resumed from that snapshot. The URL loses the ?resume= once the machine
//                    is back, so a reload, the Back button or the same URL again keep the writes since
//                    (in check mode it stays, as the run's start: its writes are in memory only).
//   ?restore=<id>    puts only the disks back to what they were at snapshot <id>, and boots, as after
//                    a power cut: for a snapshot of any engine build, and any devices (the URL loses
//                    the ?restore= again, so a reload keeps the writes since; not in check mode).
//   ?catchup=0       resuming: the guest's clock goes on from the snapshot's time (it lags by the
//                    time the snapshot sat) instead of catching up with it (the default, below; never
//                    in check mode).
//   ?background=run  the vCPUs keep running while the page is hidden (by default they pause, below)
//   ?import=<url>    imports the snapshot export file at <url> (fetched: same origin, or CORS) as a
//                    snapshot of this image and resumes it (the URL gets ?resume=<id> instead, until it's back).
//   ?fresh=1         boots instead of resuming the image's prebuilt boot snapshot (below)
//   #reset           discards this VM's disk overlays and snapshots before starting (the URL loses
//                    the #reset again); the "Reset disk" button does this
//   #wisp=<url>&dns=<ip[:port]>&ipv6=0&publish=<port>:<guest port>,...
//                    networking: a virtio-net card whose traffic goes through the Wisp server at
//                    <url> (`wasm-vm wisp`), see net.js. Its token is never in the URL: the start
//                    page and Settings keep it in this browser (an old link's &token= leaves
//                    the URL at once, secrets.js). Without it (or #net=) the guest has no network card.
//                    The guest gets IPv4 and IPv6 (SLAAC); ipv6=0 leaves it IPv4 only.
//   #net=fetch&ports=<port,...>
//                    networking without a server: the guest's HTTP and HTTPS requests are made with
//                    the page's fetch(), DNS answers made-up addresses, TLS ends in the page with a
//                    CA of this browser profile (added to the guest's CA bundle by the image's
//                    /init; http://ca.wasm-vm.internal/ serves it), other TCP and UDP are refused.
//                    TCP to <ports> (default 80,443,8080,8443) is HTTP or TLS; see fetchnet.js for
//                    what the browser allows (CORS). Fetch failures are 502s for the guest.
//   #net=tailscale&exitnode=<name|ip|auto>&hostname=<name>&controlurl=<url>&publish=<port>:<guest port>,...
//                    networking through the owner's tailnet: the page joins it as an ephemeral node
//                    (Tailscale's client in tailnet.wasm, loaded only then), the guest reaches its
//                    machines, and the internet through the exit node if one is picked (also in the
//                    bar). The auth key: the start page or Settings keep it in this tab (an old
//                    link's &authkey= leaves the URL at once, secrets.js); without one the bar
//                    shows Tailscale's login link. With &publish= the tailnet's machines reach
//                    ports of the guest at the page's node. See tailnet.js.
//   #share=opfs[:<dir>]|own|pick[:new]|off&tag=<tag>
//                    a shared directory: virtio-9p with the mount tag <tag> (default share), serving
//                    the OPFS directory <dir> (default share; not the OPFS root nor the
//                    site's own data, opfs.js guestPath) or a folder picked after a click on the
//                    page's button (remembered: the next time it's used again, or offered again if the
//                    browser asks for permission; pick:new picks another), see share.js. Modes,
//                    owners, times and symbolic links are kept in the directory's .wasm-vm-meta.json
//                    (sharemeta.js). Without it a Linux guest (not check mode's) shares the OPFS
//                    directory share, an image of another site one of its own (own: any image's
//                    own); off: no shared directory. "Files", and files and folders dropped on the
//                    page, add files to it and download its files and folders (sharefiles.js).
//                    &ro=1: the guest can only read it. The machine's further shared folders are
//                    directories of it (/root/share/<name> in the demo); the visitor adds and
//                    removes them in "Files" or on the start page, no link does (shares.js);
//                    &shares=off leaves them out
//   #oci=<ref>&cmd=<command>&entrypoint=<command>&shell=1&pull=1&max=<MiB>&auth=<user>:<token>
//                    an OCI image pulled by the page from a registry that allows CORS (oci.js): its
//                    layers made into the disk `wasm-vm image --oci` would make, booted on the kernel
//                    and initramfs of the page's image (or ?kernel= and ?initrd=), running its
//                    Entrypoint and Cmd (or &cmd=, &entrypoint=, &shell=1 for /bin/sh). The blobs and
//                    the disk are kept in OPFS: a reference resolved before boots without any request
//                    (&pull=1 resolves the tag again). In check mode the input log has the digest, and
//                    a replay boots that. &auth=: credentials for the registry (&auth=<user> or a
//                    bare &auth: asked for when it wants some), taken out of the URL at once, kept in
//                    memory for the pull only.
//                    &proxy=<url prefix> (and &proxyhosts=, as for #net=fetch): the registry's
//                    URLs through a CORS proxy (`wasm-vm cors-proxy --registry`) for registries that
//                    send no CORS headers (Docker Hub, ghcr.io, ...); the reference names the real one.
//   #display=1|<width>x<height>|auto|0[&scale=<1-4>][&view=fit|100][&render=webgl|offscreen|main][&gpu=virgl|venus|virgl,venus][&desktop=1|xfce|0]
//                    a display: virtio-gpu shown on a canvas above the terminal (1024x768, that mode,
//                    or the size of the page's display area in the screen's pixels, `scale` of them
//                    a guest pixel, by default the devicePixelRatio rounded; one of the first two shown as
//                    large as there's room, or &view=100 as it is; "View" changes that; drawn by a worker of its own with WebGL
//                    2, or with a 2D context there, or on the main thread), and a virtio-input
//                    keyboard, tablet and mouse fed from the canvas's keyboard, pointer and touch events (the
//                    "Lock mouse" button locks the pointer: relative moves; touch screens: a drag holds
//                    the left button, a long press clicks right, two fingers scroll, "Keyboard"
//                    opens the on-screen keyboard for it; "Keys": Ctrl+Alt+Del and other keys the
//                    browser takes; "Screenshot": a PNG of it, screenshot.js), see display.js. The kernel command line gets
//                    console=tty0 first (unless it names a tty console already): kernel messages go to
//                    the display too, while ttyAMA0 stays the console (/dev/console). Without it the
//                    guest has no display and no input devices. &gpu=virgl: 3D too (Mesa's virgl in
//                    the guest, rendered with the canvas's WebGL 2 by virgl.js); needs render=webgl
//                    and WebGL 2, not in check mode, no snapshots. &gpu=venus: Vulkan (Mesa's venus in
//                    the guest, run with WebGPU by venus.js); needs WebGPU and the display's worker,
//                    not in check mode, no snapshots. &gpu=virgl,venus: both.
//                    An image may have a display by default (vm.json's "display", `wasm-vm image
//                    --display`: the desktop demo's is auto, so ?image=desktop/ alone shows it, vms.js displayOf; not in
//                    check mode nor for #oci=); #display=0 turns it off.
//                    &desktop=1|xfce|0: which desktop an image with desktops starts at boot (default
//                    1, or weston: the desktop demo comes up in Weston with a weston-terminal, by
//                    itself, with Weston's GL renderer when &gpu=virgl gives OpenGL; xfce: XFCE on
//                    Xorg with an xfce4-terminal, Xorg's glamor on OpenGL with &gpu=virgl, and the
//                    image's boot-chunks-xfce.json as its boot set; 0: none, the console as before,
//                    and weston.sh or xfce.sh starts one by hand). It goes to the guest as
//                    wasmvm.desktop=0, xfce or xfce-gl (or gl, for Weston's GL renderer) on the kernel
//                    command line. window.vmDesktop says when the desktop is up ({ up, ms, name }:
//                    its clipboard module's first word, clipboard.js), and window gets a `vm-desktop`
//                    event then (the event log, log.js, an entry).
//
// A link that starts something of another site (an image, a kernel, a snapshot, an OCI image), a
// command line, a server the visitor hasn't used or another shared folder is asked about first
// (trust.js, askAboutLink), once per origin. #reset, ?import=, ?resume= and ?restore= are each time, unless the
// page's own buttons, the start page or Settings went there.
//
// Typing into the terminal sends the bytes to the guest's PL011. While it runs, `window.vmLive`
// holds the output and progress (with each vCPU's JIT and block cache counters, vm.js `stats`, and
// the network's state and counters, `net`, the shared directory's, `share`, and the display's,
// `display`: frames shown, fps, the engine's counters);
// when the guest stops (vCPU 0 stops, or any vCPU fails), `window.vmResult` holds the outcome
// (for headless tests).
//
// A network outage (the browser offline, a broken connection, a server error) doesn't fail the
// fetches: the disks' chunks, vm.json, the engine and the kernel are tried again until the network
// is back (retry.js; the files at boot give up after 2 minutes online), and the status line says
// "waiting for network" meanwhile (window.vmLive.netWait). The guest's disk reads wait, they don't
// get I/O errors. A 404 or a chunk with the wrong hash fails at once.
//
// A reboot (the guest's PSCI SYSTEM_RESET) starts the machine again in the page: the same image,
// options and devices, the disks with their writes (those kept in memory too), a fresh memory, the
// guest's clock from then; the network's connections start over, the terminal keeps its output (a
// machine resumed from a snapshot boots this time). A power off (SYSTEM_OFF) stops it, with
// `vmResult`, and the "Power on" button starts it again the same way. `window.vmBoots` counts the
// starts, `window.vmStopped` is the last of these stops ({ reason, pc, cpu }). In check mode the
// run ends at either (so it replays).
//
// Snapshots (snapshot.js): the "Snapshot" button (window.vmSnapshot.take()) pauses every vCPU
// between slices and saves the machine (CPU state, the RAM that isn't zeros, compressed, every
// device) and the disks' overlay indexes to OPFS: the vCPUs go on once the RAM is copied aside,
// while it's compressed and written (vmSnapshot.take() resolves then, `pausedMs` saying how long
// they were paused); "Snapshots" lists them, each after the one the machine came from (snaptree.js), to
// resume, export or delete, or to put only the disks back, ?restore=; before the machine goes back to one, the
// page asks whether to take one of its present state, but not for a URL that says so (vmSnapshot.list(),
// .exportBlob(id), .download(id, handle), .remove(id)). An export
// is one file (pack.js) with the disks' chunks the snapshot needs, written as it's made: to the file the
// save picker gives (showSaveFilePicker, where the browser has it), else as a download of a Blob;
// "Import" (or dropping the file on the page, or ?import=<url>; vmSnapshot.import(blob)) reads it
// part by part into another browser's page of the same image and resumes it. After a resume the guest goes on where it was, with these differences:
//   - the network starts over: the TCP connections the guest had get resets (RSTs), UDP flows are
//     gone; its address and DHCP lease stay valid (the network hands out fixed ones);
//   - the shared directory's open files are opened again by path when the guest next uses them (one
//     removed or renamed by the host meanwhile gives an error);
//   - the guest's clock catches up with the time between snapshot and resume, as if the guest had
//     slept meanwhile: its counter moves forward by that time in steps of 30 s at most, each at a
//     moment every vCPU waits for a timer that isn't due soon (a busy guest's once it idles), and
//     what is left 10 s after the resume in one step (worker.js catchUp). Its wall clock is the
//     host's again, timers that came due fire (each step's before the next: systemd's watchdogs
//     see their pings), uptime counts the time too. With ?catchup=0 (and in check mode) the clock
//     goes on from the snapshot's time instead: its wall clock lags by the time it sat (hwclock -s,
//     NTP or the QEMU guest agent, agent.js, fixes it; the RTC reads the real time);
//   - the disks go back to the snapshot (the writes since are discarded);
//   - check mode's snapshots also have the disks' writes (in memory there); a resumed run's input
//     log (window.vmInputLog()) names the snapshot (`resumed`), and replays onto it.
// The guest's kernel reseeds its RNG after every resume (but check mode's): the VM generation ID
// (dev/vmgenid.zig) changes, so machines resumed from one snapshot draw different random numbers.
//
// The prebuilt boot snapshot (build/site.sh: <image>/boot-snapshot.json and .snapshot, the demo
// booted to its prompt in headless Chrome, exported): a visit with the image's defaults resumes it
// instead of booting, its clock caught up at once. That is: no ?resume=, ?import=, ?replay=,
// ?check=1 or ?fresh=1, no URL option but ?image=, ?cache=, ?background=, ?prefetch= and ?mem=,
// ?smp=, ?ram= as the snapshot's, nothing after the #, a device with that RAM (device.js) and as
// many cores as its vCPUs, an engine that reads it (snapshot.js readsMachine), and nothing of the
// visitor's own for the image yet: no snapshot, no disk writes (it would undo them). Any other visit
// boots, and so does one whose download or import fails.
// The terminal (and window.vmLive.output) shows the boot's last output, the status line says it
// resumed the prebuilt snapshot, and "Boot fresh" (?fresh=1) boots instead (`window.vmPrebuilt`
// says what became of it).
//
// Settings (settings.js): the "Settings" button's panel sets the image, RAM, vCPUs, engine, JIT,
// display, GPU, keyboard layout, network and shared directory by going to the URL with those
// options (shown, to bookmark or share); its "Start page" link has all of them (landing.js).
// It remembers them per image (a VM of ?vm=: in its record): a visit without these options gets the
// last ones applied.
//
// Storage (oci.js): the "Storage" button lists what the page keeps in OPFS (the pulled OCI images:
// their disks, layers and writes; all the disk writes and snapshots; what no image uses) with the
// browser's estimate, and removes pulled images, their layers only, or what no image uses
// (window.vmStorage.list(), .remove(hex, { layersOnly }), .removeUnused(), .estimate()). It also
// says whether the browser keeps that storage for good (navigator.storage.persist(), asked for at
// the start: window.vmStorage.persisted(), .persist() asks again).
//
// The storage full (space.js): the machine is paused, with a card that says so (#full), instead of
// I/O errors in the guest; Retry goes on once there's room again. A notice warns before that.
//
// Out of sight (another tab, a minimized window, a phone's home screen) the vCPUs pause between
// slices, so a hidden page costs no CPU, and go on when it's shown again (?background=run keeps
// them running). Back in sight the guest's clock goes on from where it paused and catches up with
// the time it was hidden as after a resume (in steps at its quiet moments, the rest after 10 s in
// one), as if the guest had slept, so `date` is right again and the timers that came due fire. A
// browser may discard a hidden tab (phones do) and load it again when it's shown: a page hidden
// for AUTO_SNAPSHOT_MS takes an automatic snapshot first (if it can have snapshots: a disk in
// OPFS, no 3D renderer, not check mode), which a page loaded again in the same tab resumes
// instead of booting, its clock caught up (sessionStorage names it). The snapshot is deleted once
// the vCPUs went on for a few seconds, as the disks move on from it then. After a tab that closed or
// crashed, the start page and the next page of the VM offer it ("Resume where you left off").
//
// Automatic snapshots (autosnap.js), if the visitor chose them for the VM in "Snapshots": every so often while it runs,
// the last few kept. They are not its state: nothing resumes one by itself, and the snapshots taken next
// don't come from it (window.vmAutoSnapshots.look(ms), for the tests: looks now, as if one were due every `ms`).
//
// Pause (pause.js) stops the vCPUs until Resume, like a hidden page. Suspend saves the machine as a
// snapshot marked `suspended` and powers it off: the VM's next start resumes that by itself, in this tab
// ("Resume") or any other, and it goes the same way (window.vmPowerControls: pause, resume, suspend).
//
// Not losing the machine: leaving the page while it runs (closing the tab, reloading, another
// URL) asks first; "Fullscreen" locks the keyboard where the browser can, so Esc and Ctrl-W reach
// the guest (window.vmFullscreen); manifest.webmanifest makes the page an installable app, and
// the page links a version of it that starts this page's URL; a tab whose disk writes are kept in
// memory only (another tab has the disk) shows a badge for as long as it runs.
//
// Offline (offline.js, sw.js): after one visit the page itself (its scripts, the engines) loads
// without a network; "Make available offline" downloads the whole image into the browser's storage
// (asking first for a big one), so it boots without a network too, and the images booted online
// keep what they read. "Storage" lists them with their size, to remove. A new version of the site
// is picked up on the next load online: all its files at once, never mixed with the old version's
// (window.vmOffline for the tests: .state(), .make(), .list(), .remove(name), .seen(), .removeSeen(), .shell()).
import { Terminal } from './vendor/xterm.mjs';
import { Terminals, clipboardKeys, fitXterm } from './terms.js';
import { GuestClipboard } from './clipboard.js';
import { GuestAgent } from './agent.js';
import { agentPanel } from './agentpanel.js';
import { layout, memoryDescriptor } from './vm.js';
import { logEvent } from './log.js';
import { askLocalNetwork, lnaTarget, lnaText } from './lna.js';
import { netOptions, shownUrl, wispToken, WispSocket } from './net.js';
import { FetchNet } from './fetchnet.js';
import { TailNet } from './tailnet.js';
import { Inbound } from './inbound.js';
import { defaultShare, pickFolder, shareOptions } from './share.js';
import { ShareFiles, askExisting, filesPanel } from './sharefiles.js';
import { droppedItems } from './sharetree.js';
import { MoreShares } from './moreshares.js';
import { sharesOf } from './shares.js';
import { CdDrives } from './cddrive.js';
import { imageDisks } from './disk.js';
import { guestDirectory, ownShare } from './opfs.js';
import { Display, autoScale, displayOptions, gpuKinds, largePool, venusUnavailable, virglAvailable } from './display.js';
import { detectKbd } from './keymap.js';
import { SNAPSHOTS, copyBudget, diskId, engineState, exportBlob as snapshotBlob, exportSnapshot, hex, importSnapshot, listSnapshots, newId, readsMachine, removeAutomatic, removeSnapshot, resetPlace,
  labelSnapshot, saveDisks, sha256 } from './snapshot.js';
import { cleaned, linesOf, nextName, pictureFrom, titleOf } from './snapinfo.js';
import { askBack, schedulePicker, showSnapshotList } from './snaplist.js';
import { Schedule, lastOf, lookAfter, pauseText, roomFor, scheduleOf, surplus } from './autosnap.js';
import { known, pathFrom, pathOf, resetSource, sourceOf } from './snaptree.js';
import { OutputCompare, decodeLog, describeDiff, encodeLog, loadStoredLog, storeLog } from './replay.js';
import { MAX_RAM, chunkCacheBytes, defaultRam, deviceGb, engineFor, hasMemory64 } from './device.js';
import { askFile, fileDisk } from './diskfile.js';
import { askAuth, holdImage, ociNamed, ociOptions, ociStorage, pullOci, removeOciImage, removeOciUnused, takeAuth } from './oci.js';
import { BOOT_PATIENCE_MS, fetchRetry, readProgress, waitText, watch } from './retry.js';
import { applyRemembered, defaultCpus, imageKey, imageOfVm, ownRam, rememberFrom, rememberView, settingsPanel, shortImage, tidyUrl, usedBefore } from './settings.js';
import { accept, accepted, keepAnswer, keepLinkSecrets, linkQuestion, linkSecrets, markOwn, ownerOf, shown as shownName, takeMark, trusted, wasAnswered } from './trust.js';
import { showActivity } from './activity.js';
import { Pauses } from './pause.js';
import { fullCard, watchSpace } from './space.js';
import { askStart, dismissable, eventLog, fileName, fitBar, onTheme, saveFile, statusChips, terminalTheme, themeButton, toast } from './ui.js';
import { Sound } from './sound.js';
import { Mic } from './mic.js';
import { RUNNING } from './sound-worklet.js';
import { copyOrSave, screenPng, terminalText } from './screenshot.js';
import { cameFrom, cdsOf, createVm, defaultPlace, drivesOf, displayOf, fileOfVm, fitsDisks, hasWrites, heldLocks, holdVm, leftOffAs, listVms, openDefault, otherDisks, placeOf, readVm, removeVm, showRunning, suspendedAs,
  updateVm, vmDisks, vmLock, vmSnapshots } from './vms.js';
import { finishMove } from './vmdisks.js';
import { makeOffline, offlineImages, offlinePlan, offlineState, removeOffline, removeSeen, seenBytes, shellKept, updatePage } from './offline.js';

// What a distribution's own system is started with: under emulation systemd's 90 s for a service to start and a
// device to appear are too short for Ubuntu's installer (it would give up on snapd, and on the terminal).
const PATIENCE = 'systemd.default_timeout_start_sec=1800 systemd.default_device_timeout_sec=1800';
const DEFAULT_RAM_MIB = 256;
const MAX_CPUS = 8; // smp.max_cpus
const DEFAULT_APPEND = 'console=ttyAMA0 earlycon';
// The builds' maximum memory (build.zig): 4 GiB for wasm32, the 16 GiB Memory64 cap for wasm64.
const MAX_PAGES = { 32: 65536, 64: 262144 };
const STATUS_MS = 250;
// Check mode's real-time clock at boot: 2026-01-01T00:00:00Z.
const CHECK_RTC = 1767225600;

// (Secrets are out of the address bar already: secrets.js, which console.html runs first, moved an
// old link's Wisp token and Tailscale auth key into this tab's sessionStorage. They're the link's until
// it is accepted: askAboutLink.)
const secrets = linkSecrets(location.href);

// The VM of ?vm= (vms.js: its record), whose image this page runs; main says it if there's none.
// (Without it, the image's default VM, once the image is known.)
let vm = null;
let vmError = null;
const vmId = new URLSearchParams(location.search).get('vm');
if (vmId !== null) {
  try {
    vm = await readVm(vmId);
    if (!vm) throw new Error(`there is no VM ${vmId} in this browser: it was deleted, or it is in another browser or profile`);
  } catch (e) {
    vmError = e;
  }
}
// A visit without settings in its URL: the ones last applied with "Settings" for its image or VM.
const remembered = applyRemembered(vm);
const params = new URLSearchParams(location.search);
// (The console's fragment, with what names the VM's image if that's an OCI one.)
const fragment = () => new URLSearchParams([...new URLSearchParams(location.hash.slice(1)), ...Object.entries((vmId && vm?.image?.oci) || {})]);
if (vm) {
  const other = ['image', 'kernel', 'initrd', 'bare'].find((k) => params.has(k)) ?? (new URLSearchParams(location.hash.slice(1)).has('oci') ? 'oci' : null);
  if (other) vmError = new Error(`?vm= has its own image: the URL can't have ${other}= too`);
  if (vm.image) params.set('image', vm.image.url || 'image/');
}
let mem = params.get('mem') ?? '32';
const jit = params.get('jit') !== '0';
const check = params.get('check') === '1';
const fresh = params.get('fresh') === '1';
// Resuming: the guest's clock catches up with the time the snapshot sat (not in check mode).
const catchUp = params.get('catchup') !== '0' && !check;
const threshold = Number(params.get('threshold') ?? (check ? 1 : params.has('bare') ? 512 : 1024));
let ramMiB = Number(params.get('ram') ?? DEFAULT_RAM_MIB);
// (Default: settings.js defaultCpus, the host's cores up to 4; 1 in check mode and for ?bare=.)
let nCpus = Number(params.get('smp') ?? (check ? 1 : defaultCpus()));
const seed = params.has('seed') ? Number(params.get('seed')) : check ? 0 : null;
const overlay = params.has('overlay') ? params.get('overlay') !== '0' : !check;
// The boot set's prefetch (worker.js warmBoot): only timing, but check mode stays as it was.
const prefetch = params.get('prefetch') !== '0' && !check;
const rtc = !params.has('rtc') ? (check ? CHECK_RTC : null) : params.get('rtc') === 'now' ? null : Number(params.get('rtc'));
let resume = params.get('resume');
// A page hidden long enough to take an automatic snapshot that is loaded again in the same tab
// before its vCPUs went on (the browser discarded it): it resumes that snapshot (its clock catches
// up as any resume's does), unless the VM ran elsewhere since (main).
const AUTO_SNAPSHOT_KEY = 'wasm-vm-auto-snapshot';
const AUTO_SNAPSHOT_MS = 5000;
// (So often: a snapshot whose resume makes the browser discard the tab again doesn't do it for ever.)
const AUTO_TRIES = 3;
// A snapshot that was the machine's state goes once the machine ran on from it for so long.
const RAN_ON_MS = 5000;
const LAST_FLUSH_MS = 500; // how long vCPU 0's worker is waited for, at most, before it's ended (lastFlush)
let autoResumed = (() => {
  try {
    const a = JSON.parse(sessionStorage.getItem(AUTO_SNAPSHOT_KEY));
    if (a?.href !== location.href || check || a.tries >= AUTO_TRIES) return null;
    sessionStorage.setItem(AUTO_SNAPSHOT_KEY, JSON.stringify({ ...a, tries: (a.tries ?? 0) + 1 }));
    return a.id;
  } catch {
    return null;
  }
})();
if (autoResumed) resume = autoResumed;
let restore = params.get('restore');
if (restore) resume = null;
const buildName = () => `engine${mem}${jit ? '' : ' (no JIT)'}${check ? ' (check)' : ''}${nCpus > 1 ? ` smp=${nCpus}` : ''}`;
let build = buildName();
const statusLine = document.getElementById('status');
// convertEol: bare programs print bare \n. getWinSizeChars: the terminal answers CSI 18 t with its
// size (CSI 8 ; rows ; cols t), which is how the demo's shell learns it (below).
// On a phone (a screen under 600 CSS px on its short side) a smaller font: about 46 columns in portrait.
const phone = Math.min(window.screen.width, window.screen.height) < 600;
const termOptions = { windowOptions: { getWinSizeChars: true }, theme: terminalTheme(), ...(phone ? { fontSize: 13 } : {}) };
const term = new Terminal({ convertEol: true, ...termOptions });
const termBox = document.getElementById('terminal');
term.open(termBox);
// Ctrl+Shift+C copies the selection and Ctrl+Shift+V pastes (terms.js clipboardKeys).
clipboardKeys(term);
term.focus();
fitTerminal();
window.vmTerminal = term; // (for the tests: its cols and rows)
const encoder = new TextEncoder();
let output = '';
const decoder = new TextDecoder();
let workers = [];
let cdDrives = null; // the machine's CD drives (cddrive.js), null: not for this one
let moreShares = null; // the machine's shared folders besides the first one (moreshares.js)

// Leaving the page while the machine runs (closing the tab or the window, reloading, typing
// another URL, Ctrl-W outside fullscreen) asks first: its RAM goes with the page (the disks'
// writes and the snapshots stay). Browsers ask only once the page had a click or a key, in words
// of their own, so what to do instead (Suspend) comes as a notice once the visitor stays (`stayed`, set
// by main). A page can't save the machine while it closes. The page's own navigations (Resume, Import,
// Replay log) don't ask; "Reset disk" asks a question of its own.
let leaving = false;
let stayed = null;
addEventListener('beforeunload', (e) => {
  if (leaving || workers.length === 0) return;
  e.preventDefault();
  e.returnValue = 'The machine is running: Suspend keeps it as it is, to go on later.';
  setTimeout(() => stayed?.(), 300);
});
function leaveFor(url) {
  leaving = true;
  // (The visitor's own click, not a link to ask about: trust.js.)
  if (url !== null) markOwn(url);
  if (url === null) location.reload();
  else location.assign(url);
}
// The network's end in the page: net.js WispSocket, fetchnet.js FetchNet, or tailnet.js TailNet.
let wisp = null;
// The page's connections into the guest (inbound.js); `toGuestNet` posts to its network, vCPU 0's
// worker, and ends them when that starts over.
const inbound = new Inbound((message, transfer) => workers[0]?.postMessage(message, transfer));
const toGuestNet = (message, transfer) => {
  if (message.type === 'net-open' || message.type === 'net-close') inbound.reset(message.type === 'net-open');
  workers[0]?.postMessage(message, transfer);
};
// The network's state for the status line and window.vmLive (set by main).
let net = null;
// The display (display.js Display), once the guest has one: the extra keys go to it while it has
// the keyboard.
let keyDisplay = null;

// The terminal fills its box (as xterm.js's fit addon does it: whole cells, room for the
// scrollbar), again whenever the box changes size: the window, a phone turned, an on-screen
// keyboard. The guest's serial console has no way to carry the size: the demo's shell asks the
// terminal for it before each command (build/demo-image.sh, /etc/profile.d/winsize.sh; busybox's
// `resize` does it once, in any image).
function fitTerminal() {
  fitXterm(term, termBox);
}
let fitFrame = 0;
new ResizeObserver(() => {
  cancelAnimationFrame(fitFrame);
  fitFrame = requestAnimationFrame(fitTerminal);
}).observe(termBox);

// Where the browser doesn't resize the page for an on-screen keyboard (iOS; others do with the
// viewport's interactive-widget=resizes-content), the page shrinks to the part the keyboard
// leaves (the visual viewport), so the prompt stays above it. Not while zoomed in.
const viewport = window.visualViewport;
if (viewport) {
  const followViewport = () => {
    const covered = viewport.scale < 1.01 && viewport.height < innerHeight - 1;
    document.documentElement.style.setProperty('--vvh', covered ? `${viewport.height}px` : '');
    document.body.style.transform = covered && viewport.offsetTop ? `translateY(${viewport.offsetTop}px)` : '';
  };
  viewport.addEventListener('resize', followViewport);
  viewport.addEventListener('scroll', followViewport);
}

// Phones and narrow windows: the bar's buttons in a menu (console.html), the status in full on a tap.
const bar = document.getElementById('bar');
const menu = document.getElementById('menu');
const openMenu = (open) => {
  bar.classList.toggle('open', open);
  menu.setAttribute('aria-expanded', String(open));
};
menu.onclick = (e) => {
  e.stopPropagation();
  openMenu(!bar.classList.contains('open'));
};
document.getElementById('actions').addEventListener('click', () => openMenu(false));
document.addEventListener('click', (e) => !bar.contains(e.target) && openMenu(false));
statusLine.onclick = () => statusLine.classList.toggle('full');
new ResizeObserver(() => document.documentElement.style.setProperty('--bar-h', `${bar.offsetHeight}px`)).observe(bar);
fitBar(bar);

// The power state in the header (console.html), and which power controls it offers: starting (the
// machine boots or resumes), on, paused (Pause), suspending and suspended (Suspend: Resume goes on from
// there), stopping and rebooting (the guest was asked, or a hard reset is
// under way), off (the guest powered off, or Force off: Power on starts it again), failed (an
// error stopped it) and ended (check mode's run, a bare program: done). window.vmPower is the
// state ({ state, at }), and window gets a `vm-power` event at each change. The controls are wired
// in main (they need the machine); a narrow window has them in a menu under the state.
const POWER_TEXT = { starting: 'Starting', on: 'Running', paused: 'Paused', stopping: 'Powering off', rebooting: 'Rebooting', off: 'Powered off',
  suspending: 'Suspending', suspended: 'Suspended', failed: 'Stopped: error', ended: 'Stopped' };
const powerBox = document.getElementById('power');
const powerButton = document.getElementById('power-button');
let powerState = null;
// (Set once the page has its VM: the start page's list says that it runs.)
let runs = null;
const poweredOn = (state) => ['starting', 'on', 'paused', 'suspending', 'stopping', 'rebooting'].includes(state);
// Why the machine can't be suspended, null if it can (set by main).
let noSuspend = () => 'the machine is still starting';
// The buttons that ask the guest, with their titles (console.html).
const asking = ['power-off', 'power-reboot'].map((id) => [document.getElementById(id), document.getElementById(id).title]);
function setPower(state) {
  if (state === powerState) return;
  powerState = state;
  document.body.dataset.power = state;
  document.getElementById('power-state').textContent = POWER_TEXT[state];
  powerButton.classList.toggle('busy', ['starting', 'suspending', 'stopping', 'rebooting'].includes(state));
  const running = poweredOn(state);
  runs?.(running);
  document.getElementById('power-on').hidden = running;
  document.getElementById('power-on').textContent = state === 'suspended' ? 'Resume' : 'Power on';
  document.getElementById('power-on').title = state === 'suspended' ? 'The machine goes on from where it was suspended (the page loads again)' : running || state === 'off' ? 'The guest powered off: start the machine again (the disks keep their writes)' :
    'The machine stopped: start it again (the page loads again)';
  const up = state === 'on' || state === 'paused';
  const pause = document.getElementById('power-pause');
  pause.textContent = state === 'paused' ? 'Resume' : 'Pause';
  pause.dataset.icon = state === 'paused' ? 'play' : 'pause';
  pause.disabled = !up;
  const suspend = document.getElementById('power-suspend');
  const why = up ? noSuspend() : null;
  suspend.disabled = !up || why !== null;
  suspend.title = `Suspend: saves the machine as it is and powers it off; its next start goes on from there${why ? `. Not here: ${why}` : ''}`;
  for (const id of ['power-pause', 'power-suspend', 'power-off', 'power-reboot', 'power-reset', 'power-force']) document.getElementById(id).hidden = !running;
  for (const [button, title] of asking) {
    button.disabled = state !== 'on';
    button.title = `${title}${state === 'paused' ? '. Not while the machine is paused: Resume first' : ''}`;
  }
  document.getElementById('power-reset').disabled = state === 'starting' && workers.length === 0;
  document.getElementById('power-force').disabled = state === 'starting' && workers.length === 0;
  window.vmPower = { state, at: Date.now() };
  window.dispatchEvent(new CustomEvent('vm-power', { detail: window.vmPower }));
}
setPower('starting');
// (Until main has the machine: a page that failed before loads again.)
document.getElementById('power-on').onclick = () => leaveFor(null);
const openPower = (open) => {
  powerBox.classList.toggle('open', open);
  powerButton.setAttribute('aria-expanded', String(open));
};
powerButton.onclick = (e) => {
  e.stopPropagation();
  openPower(!powerBox.classList.contains('open'));
};
document.getElementById('power-actions').addEventListener('click', () => openPower(false));
dismissable(powerBox, [], () => openPower(false));

// The event log (ui.js, from log.js's entries) beside the views, and the panels that close with a
// click elsewhere (not on a notice, whose button may open one).
eventLog({ panel: document.getElementById('log-panel'), list: document.getElementById('log-list'), empty: document.getElementById('log-empty'),
  button: document.getElementById('log-button'), copy: document.getElementById('log-copy'), save: document.getElementById('log-save'),
  close: document.getElementById('log-close'), onToggle: () => requestAnimationFrame(fitTerminal) });
for (const [panel, button] of [['snapshots', 'snaps'], ['storage', 'storage-button'], ['files', 'files-button'],
  ['guest', 'guest-button']]) {
  dismissable(document.getElementById(panel), [button, 'toasts', 'files-ask'].map((id) => document.getElementById(id)));
}

// The start page (index.html), from the brand or the Settings panel's link: it opens with this
// machine's settings (the URL, handed over in this tab's sessionStorage, which the start page
// reads once: a Wisp token in it stays in the tab).
const SETUP_KEY = 'wasm-vm-setup';
for (const id of ['home', 'settings-start-page']) {
  document.getElementById(id).addEventListener('click', () => {
    try {
      sessionStorage.setItem(SETUP_KEY, location.href);
    } catch {}
  });
}

// The last machine started in this browser, for the start page, which starts a VM with these options
// again if none are remembered for it (it was started from a link): its id, and this URL without the
// one-shot options (?resume=, ?restore=, ?import=, ?replay=, ?fresh=, #reset) and the secrets (the
// Wisp token, a Tailscale auth key, a registry's credentials), which the start page puts back from
// what it remembers.
const LAST_KEY = 'wasm-vm-last';
function rememberLast() {
  try {
    const url = new URL(location.href);
    for (const k of ['resume', 'restore', 'import', 'replay', 'fresh']) url.searchParams.delete(k);
    const hash = new URLSearchParams(url.hash.slice(1));
    for (const k of ['token', 'authkey', 'auth', 'reset']) hash.delete(k);
    const tidy = (p) => p.toString().replace(/%3A/gi, ':').replace(/%2F/gi, '/').replace(/%2C/gi, ',');
    const q = tidy(url.searchParams);
    const h = tidy(hash);
    localStorage.setItem(LAST_KEY, JSON.stringify({ href: `${url.origin}${url.pathname}${q ? `?${q}` : ''}${h ? `#${h}` : ''}`, at: Date.now(), vm: vm?.id }));
  } catch {
    // (storage off: nothing remembered)
  }
}

// The badge that stays (console.html): this tab's disk writes are kept in memory only, gone with the
// page (another tab of the VM has its disks, or ?overlay=0). A tap says why in the status line.
const badge = document.getElementById('badge');
function notSaved(why, remedy) {
  badge.hidden = false;
  badge.title = `${why}: they're gone when this tab closes. ${remedy}`;
  badge.onclick = () => status(badge.title, true, 15_000);
  window.vmNotSaved = why;
}

// "Fullscreen" (in the bar, in the menu on phones): the page on the whole screen, with the keyboard
// locked where the browser can (navigator.keyboard.lock: Chrome and Edge on computers), so that
// Esc, Ctrl-W, Ctrl-T, Ctrl-N... go to the guest and not to the browser (holding Esc leaves
// fullscreen). Hidden where a page can't go fullscreen (an iPhone: there the app added to the Home
// Screen has no browser bar, manifest.webmanifest). window.vmFullscreen for the tests.
const fullscreenButton = document.getElementById('fullscreen');
const fullscreenElement = () => document.fullscreenElement ?? document.webkitFullscreenElement ?? null;
window.vmFullscreen = { on: false, keyboardLock: null };
if (document.fullscreenEnabled || document.webkitFullscreenEnabled) {
  fullscreenButton.hidden = false;
  fullscreenButton.onclick = async () => {
    const root = document.documentElement;
    try {
      if (fullscreenElement()) await (document.exitFullscreen ?? document.webkitExitFullscreen).call(document);
      else await (root.requestFullscreen ?? root.webkitRequestFullscreen).call(root, { navigationUI: 'hide' });
    } catch (e) {
      status(`fullscreen: ${e.message}`, true, 5000);
    }
  };
  const fullscreenChanged = async () => {
    const on = fullscreenElement() !== null;
    fullscreenButton.textContent = on ? 'Exit fullscreen' : 'Fullscreen';
    window.vmFullscreen = { on, keyboardLock: null };
    if (!on) {
      navigator.keyboard?.unlock?.();
      return;
    }
    if (navigator.keyboard?.lock) {
      try {
        await navigator.keyboard.lock();
        window.vmFullscreen.keyboardLock = 'locked';
      } catch (e) {
        window.vmFullscreen.keyboardLock = `${e.name}: ${e.message}`;
      }
    } else {
      window.vmFullscreen.keyboardLock = 'unsupported';
    }
    status(window.vmFullscreen.keyboardLock === 'locked' ? 'fullscreen: Esc and keys like Ctrl-W go to the guest; hold Esc to leave' :
      'fullscreen: Esc leaves it (this browser keeps Esc and Ctrl-W for itself)', false, 5000);
    // Typing goes on where it was (not on a touch screen: the on-screen keyboard would open).
    if (!matchMedia('(pointer: coarse)').matches) (document.getElementById('display').hidden ? activeTerm() : document.getElementById('screen')).focus();
  };
  document.addEventListener('fullscreenchange', fullscreenChanged);
  document.addEventListener('webkitfullscreenchange', fullscreenChanged);
}

// Persistent storage, asked for at the start: without it the browser may delete the disks' writes
// and the snapshots when it runs short of space, and Safari does after 7 days without a visit.
// Chrome decides by itself (it grants it to a site installed as an app or bookmarked, or used a
// lot), Firefox asks. The Storage dialog says which, and asks again.
const persistence = { state: 'asking', error: null };
async function askPersist() {
  try {
    if (!navigator.storage?.persist) {
      persistence.state = 'unsupported';
    } else {
      persistence.state = (await navigator.storage.persisted()) || (await navigator.storage.persist()) ? 'granted' : 'denied';
    }
  } catch (e) {
    persistence.state = 'error';
    persistence.error = e.message;
  }
  console.info(`storage: persistent ${persistence.state}${persistence.error ? ` (${persistence.error})` : ''}`);
  return { ...persistence };
}
let persisted = askPersist();

// The extra keys (touch screens, console.html): Esc, Tab, arrows and a few characters, typed into the
// terminal as if from its keyboard (into the display while it has the keyboard: display.js); Ctrl and Alt apply to the next key, from the row or the
// on-screen keyboard (a second tap keeps them on until a third). Taps on the row leave the focus
// (and so the on-screen keyboard) where it is. The "Keys" menu (below) has the same modifiers and more,
// for the display.
const modifiers = { ctrl: 0, alt: 0, shift: 0, meta: 0 }; // 0 off, 1 the next key, 2 until tapped again
const keyRow = document.getElementById('keys');
const keysButton = document.getElementById('keys-button');
const keysMenu = document.getElementById('keys-menu');
const showModifiers = () => {
  for (const [name, state] of Object.entries(modifiers)) {
    for (const b of [keyRow.querySelector(`[data-key="${name}"]`), keysMenu.querySelector(`[data-mod="${name}"]`)]) {
      b?.classList.toggle('on', state === 1);
      b?.classList.toggle('locked', state === 2);
      if (b?.dataset.mod) b.setAttribute('aria-checked', String(state > 0));
    }
  }
  keysButton.classList.toggle('on', Object.values(modifiers).some(Boolean));
};
const armModifier = (name) => {
  modifiers[name] = (modifiers[name] + 1) % 3;
  showModifiers();
};
// Takes the modifiers `names` for one key: { ctrl, alt, shift, meta }, and the one-shot ones are off again.
const takeModifiers = (names = Object.keys(modifiers)) => {
  const taken = Object.fromEntries(names.map((name) => [name, modifiers[name] > 0]));
  for (const name of names) if (modifiers[name] === 1) modifiers[name] = 0;
  if (Object.values(taken).some(Boolean)) showModifiers();
  return taken;
};
// A character with Ctrl (the control character a terminal's keyboard sends) and Alt (Esc first).
function modified(ch, { ctrl, alt }) {
  if (ctrl) {
    const c = ch.toUpperCase().charCodeAt(0);
    if (c >= 0x40 && c <= 0x5f) ch = String.fromCharCode(c & 0x1f);
    else if (ch === ' ' || ch === '2') ch = '\x00';
    else if (ch === '/') ch = '\x1f';
    else if (ch === '?') ch = '\x7f';
  }
  return alt ? `\x1b${ch}` : ch;
}
// What a modifier armed on the row does to the next key typed (one character; a longer piece, from
// an IME, gets it on its first). Without the row they're the "Keys" menu's: for the display only.
let fromRow = false; // the row's own keys have their modifiers already
const applyModifiers = (text) => {
  if (fromRow || !(modifiers.ctrl || modifiers.alt) || text.length === 0 || text.startsWith('\x1b') || keyRow.offsetHeight === 0) return text;
  return modified(text[0], takeModifiers(['ctrl', 'alt'])) + text.slice(1);
};
// The extra terminals (terms.js): a tab strip above the terminal while the machine has them; the
// extra keys type into the terminal shown.
const terms = new Terminals({ main: term, mainBox: termBox, strip: document.getElementById('tabs'), options: termOptions,
  typed: applyModifiers, panes: document.getElementById('panes'), area: document.getElementById('display'), empty: document.getElementById('empty') });
// The theme (ui.js): the terminals' colours follow it.
onTheme(() => {
  termOptions.theme = terminalTheme();
  for (const t of terms.tabs) t.term.options.theme = terminalTheme();
});
themeButton(document.getElementById('theme'));
const activeTerm = () => terms.active();
// The clipboard shared with the desktop image's Weston or XFCE (clipboard.js): the Clipboard
// button, a paste on the display. Its module's first word in a boot is also the sign that the
// desktop is up: window.vmDesktop = { up, ms (since the machine started), at (performance.now()),
// name (Weston, XFCE) }, and a `vm-desktop` event on window (for a page that shows the display then).
window.vmDesktop = { up: false, ms: null, at: null, name: null };
let machineStartedAt = 0;
// Whose the machine is (trust.js `trusted`; main() knows): what another's copies waits for the visitor.
let machineOwners = () => ['file'];
const guestClipboard = new GuestClipboard({ button: document.getElementById('clipboard-button'),
  dialog: document.getElementById('clipboard'), display: () => keyDisplay, status: (text, error) => status(text, error, error ? 0 : 5000),
  allowed: () => trusted(machineOwners()),
  onReady: (name) => {
    const at = performance.now();
    window.vmDesktop = { up: true, ms: Math.round(at - machineStartedAt), at: Math.round(at), name };
    status(`the desktop is up on the display (${name}, ${(window.vmDesktop.ms / 1000).toFixed(1)} s after the start)`, false, 8000);
    logEvent('desktop', 'info', `the desktop is up on the display (${name}, ${(window.vmDesktop.ms / 1000).toFixed(1)} s after the start)`);
    window.dispatchEvent(new CustomEvent('vm-desktop', { detail: window.vmDesktop }));
  } });
let clipboardPort = null;
// The guest agent (agent.js), on the same device's port `agentPort`.
let agentPort = null;
const agent = new GuestAgent({ log: (level, text) => logEvent('agent', level, text) });
agentPanel(document.getElementById('guest'), document.getElementById('guest-button'), document.getElementById('guest-pick'), agent);
const ARROWS = { up: 'A', down: 'B', right: 'C', left: 'D' };
async function extraKey(key) {
  if (key === 'ctrl' || key === 'alt') {
    armModifier(key);
    return;
  }
  // While the display has the keyboard (its canvas, or its on-screen keyboard), the keys go there.
  const toDisplay = keyDisplay?.hasKeyboard() ? keyDisplay : null;
  if (key === 'paste') {
    let text = null;
    try {
      text = await navigator.clipboard.readText();
    } catch {
      text = prompt('Paste the text to type into the terminal here');
    }
    // (Through the guest's clipboard where its module is there: any text, pasted at once.)
    if (text && toDisplay && guestClipboard.send(text, true)) return;
    if (text && toDisplay) toDisplay.typeText(text);
    else if (text) typeFromRow(() => activeTerm().paste(text));
    return;
  }
  if (toDisplay) {
    toDisplay.typeKey(key, takeModifiers());
    return;
  }
  const mods = takeModifiers(['ctrl', 'alt']);
  if (key in ARROWS) {
    // Modified arrows as xterm sends them (CSI 1;<1 + Alt 2 + Ctrl 4> A), plain ones in the cursor
    // key mode the program set (application mode: SS3 A).
    const m = 1 + (mods.alt ? 2 : 0) + (mods.ctrl ? 4 : 0);
    const seq = m > 1 ? `\x1b[1;${m}${ARROWS[key]}` : `${activeTerm().modes.applicationCursorKeysMode ? '\x1bO' : '\x1b['}${ARROWS[key]}`;
    typeFromRow(() => activeTerm().input(seq));
    return;
  }
  const text = key === 'esc' ? '\x1b' : key === 'tab' ? '\t' : key;
  typeFromRow(() => activeTerm().input(key.length === 1 ? modified(text, mods) : mods.alt ? `\x1b${text}` : text));
}
function typeFromRow(type) {
  fromRow = true;
  try {
    type();
  } finally {
    fromRow = false;
  }
}
for (const type of ['pointerdown', 'mousedown']) keyRow.addEventListener(type, (e) => e.target.closest('button') && e.preventDefault());
keyRow.addEventListener('click', (e) => {
  const b = e.target.closest('button[data-key]');
  if (b) extraKey(b.dataset.key);
});

// A menu for the guest's screen: `menu` under `button`, in the button's strip; `chosen(item)` for a click
// on an item. The screen has the keyboard all the while (a click takes it nowhere), unless the menu was
// opened with the keyboard: then the arrows move in it, and Esc or a choice goes back.
function screenMenu(button, menu, chosen, opened = () => {}) {
  const open = (on) => {
    menu.hidden = !on;
    button.setAttribute('aria-expanded', String(on));
    if (!on) return;
    opened();
    const strip = menu.offsetParent;
    const left = button.getBoundingClientRect().right - strip.getBoundingClientRect().left - menu.offsetWidth;
    menu.style.left = `${Math.max(6, Math.min(left, strip.clientWidth - menu.offsetWidth - 6))}px`;
  };
  const close = () => {
    open(false);
    keyDisplay?.focus();
  };
  const list = () => [...menu.querySelectorAll('button')].filter((b) => b.offsetParent !== null);
  button.addEventListener('click', (e) => {
    openPower(false);
    openMenu(false);
    if (!menu.hidden) return close();
    open(true);
    // (detail 0: Enter or Space on the button, no click.)
    if (e.detail === 0) (list().find((b) => b.getAttribute('role') === 'menuitemradio' && b.ariaChecked === 'true') ?? list()[0])?.focus();
    else keyDisplay?.focus();
  });
  for (const b of [button, menu]) for (const type of ['pointerdown', 'mousedown']) b.addEventListener(type, (e) => e.preventDefault());
  menu.addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (b) chosen(b);
  });
  document.addEventListener('keydown', (e) => {
    if (menu.hidden) return;
    const items = list();
    const at = items.indexOf(document.activeElement);
    const to = { ArrowDown: at + 1, ArrowRight: at + 1, ArrowUp: at - 1, ArrowLeft: at - 1, Home: 0, End: -1 }[e.key];
    if (e.key === 'Escape' || (at >= 0 && e.key === 'Tab')) close();
    else if (at >= 0 && to !== undefined) items.at(to % items.length).focus();
    else {
      // (A key for the screen: out of its way.)
      if (at < 0 && !['Control', 'Alt', 'Shift', 'Meta'].includes(e.key) && e.target !== button) open(false);
      return;
    }
    e.preventDefault();
    e.stopPropagation();
  }, true);
  // (dismissable, but before the clicked button's own handler, which may keep the click from the page.)
  document.addEventListener('click', (e) => {
    if (!menu.hidden && e.isTrusted && !menu.contains(e.target) && !button.contains(e.target)) open(false);
  }, true);
  return { open, close };
}

// The "Keys" menu, for a machine with a display: combinations the browser or this device keeps for
// itself (Ctrl+Alt+Del, Alt+Tab, Ctrl+W), and modifiers for the next key, pressed on the screen or
// chosen in the menu.
const keys = screenMenu(keysButton, keysMenu, (b) => {
  if (b.dataset.mod) {
    armModifier(b.dataset.mod);
    return;
  }
  keyDisplay?.typeCombo(b.dataset.keys, takeModifiers());
  keys.close();
});
// (The guest takes no keys while it's paused or off.)
addEventListener('vm-power', ({ detail: { state } }) => {
  keysButton.disabled = !['on', 'stopping', 'rebooting'].includes(state);
  if (keysButton.disabled) keys.open(false);
});

// The "View" menu, for a machine with a display: how the page shows the guest's screen (display.js
// setView). `viewChosen(view)`: puts the choice into the URL and the machine's settings.
const viewButton = document.getElementById('view-button');
const viewMenu = document.getElementById('view-menu');
let viewChosen = () => {};
const showView = () => {
  const { view, width, height, scale, enabled } = keyDisplay.stats();
  for (const b of viewMenu.querySelectorAll('button')) b.ariaChecked = String(b.dataset.view === view);
  const full = autoScale(keyDisplay.options.scale, devicePixelRatio) / devicePixelRatio;
  document.getElementById('view-now').textContent = enabled ? `Now ${width}x${height} at ${Math.round((100 * scale) / full)} %` : 'The guest\'s screen is off';
};
const views = screenMenu(viewButton, viewMenu, (b) => {
  keyDisplay?.setView(b.dataset.view);
  viewChosen(b.dataset.view);
  views.close();
}, showView);

// The guest's sound: its volume and mute, in the header once the guest uses it (sound.js).
const soundMenu = document.getElementById('sound-menu');
const soundButton = document.getElementById('sound-button');
const sound = new Sound({ button: soundButton, menu: soundMenu, slider: document.getElementById('sound-volume'), mute: document.getElementById('sound-mute') },
  { toast, log: (level, text) => logEvent('sound', level, text) });
dismissable(soundMenu, [soundButton], () => sound.open(false));
window.vmSound = sound; // (tests)

// What the guest records: the visitor's microphone, while they have it on (mic.js).
const mic = new Mic({ button: document.getElementById('mic-button'), dialog: document.getElementById('mic-ask') },
  { toast, log: (level, text) => logEvent('sound', level, text), owners: () => machineOwners() });
window.vmMic = mic; // (tests)

// "Screenshot": the guest's screen, while it's shown and on, else the text of the terminal shown.
// window.vmScreenshot is the last one, for the tests: { blob, copied }.
const screenshotButton = document.getElementById('screenshot');
screenshotButton.onclick = async () => {
  const shown = terms.state();
  const screen = shown.screen && keyDisplay?.enabled ? keyDisplay : null;
  if (!screen && shown.term === null) {
    toast('warn', 'No screenshot', shown.screen ? 'The guest\'s screen is off.' : 'No screen or terminal is open.');
    return;
  }
  const [type, content, name] = screen ? ['image/png', screenPng(screen), fileName('screen', 'png')] :
    ['text/plain', Promise.resolve(new Blob([terminalText(activeTerm())], { type: 'text/plain' })), fileName('terminal', 'txt')];
  try {
    const { blob, copied } = window.vmScreenshot = await copyOrSave(type, content, (b) => saveFile(name, b));
    const what = screen ? 'Screenshot' : 'The terminal\'s text';
    if (copied) toast('ok', `${what} copied`, 'It\'s on the clipboard.', [['Save as a file', () => saveFile(name, blob)]]);
    else toast('ok', `${what} saved`, name);
  } catch (e) {
    toast('warn', 'No screenshot', e.message);
  }
};
// (The keyboard stays where it is.)
for (const type of ['pointerdown', 'mousedown']) screenshotButton.addEventListener(type, (e) => e.preventDefault());

// This page's engine `m` (32 or 64), fetched once: { hash (SHA-256, hex), state() (snapshot.js
// engineState, compiled for it) }.
const engines = new Map();
function engineOf(m) {
  // (`m` comes from outside: an image's boot-snapshot.json.)
  if (!['32', '64'].includes(String(m))) return Promise.reject(new Error(`the snapshot is of an unknown engine (${JSON.stringify(m)})`));
  if (!engines.has(String(m))) {
    engines.set(String(m), (async () => {
      const bytes = new Uint8Array(await fetchRetry(`engine${m}.wasm`, { patience: BOOT_PATIENCE_MS }));
      return { hash: hex(await sha256(bytes)), state: async () => engineState(await WebAssembly.compile(bytes)) };
    })());
  }
  return engines.get(String(m));
}

const mb = (n) => (n / 1e6).toFixed(1);
// A time span for the status line: "42 s", "3 min 12 s", "5 h 2 min", "3 d 4 h".
function duration(ms) {
  const s = Math.round(ms / 1000);
  const [d, h, m] = [Math.floor(s / 86400), Math.floor(s / 3600) % 24, Math.floor(s / 60) % 60];
  if (d > 0) return `${d} d ${h} h`;
  if (h > 0) return `${h} h ${m} min`;
  return m > 0 ? `${m} min ${s % 60} s` : `${s} s`;
}

// The status line; a message with `holdMs` stays that long unless an error comes (the running
// progress doesn't replace it). `percent`: a download's, as a bar behind the text.
let heldUntil = 0;
let errorUntil = 0; // an error stays at least 10 s, also while waiting for the network
function status(text, error = false, holdMs = 0, percent = null) {
  if (!error && !holdMs && performance.now() < heldUntil) return;
  heldUntil = holdMs ? performance.now() + holdMs : 0;
  if (error) errorUntil = performance.now() + 10_000;
  statusLine.textContent = `${build} · ${text}`;
  statusLine.classList.toggle('error', error);
  statusLine.classList.toggle('progress', percent !== null);
  statusLine.style.setProperty('--progress', `${percent ?? 0}%`);
}

// A download's progress (retry.js readProgress) on the status line: the file, how much of how much, the
// percentage (and its bar) when the size is known.
function downloading(url, { loaded, total }) {
  const name = decodeURIComponent(new URL(url, location.href).pathname.split('/').pop() || url);
  const percent = total ? Math.min(100, Math.floor((100 * loaded) / total)) : null;
  status(`downloading ${name}: ${total ? `${mb(loaded)} of ${mb(total)} MB (${percent}%)` : `${mb(loaded)} MB`}`, false, 0, percent);
}

// The fetches waiting for the network (retry.js waiting()): the page's own and vCPU 0's worker's
// (its disks' chunks). While there are some, the status line says so (every second) instead of
// the progress (an error still shows for 10 s first), and says when the network is back.
const netWaits = { page: null, worker: null };
let netWait = null; // the longest waiting of the two, or null
let netWaitTimer = null;
function netWaitChanged(from, wait) {
  netWaits[from] = wait;
  const was = netWait;
  netWait = [netWaits.page, netWaits.worker].filter((w) => w).sort((a, b) => a.since - b.since)[0] ?? null;
  if (netWait && !netWaitTimer) netWaitTimer = setInterval(showNetWait, 1000);
  if (!netWait) {
    clearInterval(netWaitTimer);
    netWaitTimer = null;
    if (was && performance.now() >= errorUntil) status(`the network is back, after waiting ${duration(Date.now() - was.since)}`, false, 3000);
    return;
  }
  showNetWait();
}
function showNetWait() {
  // (Offline, what's waited for isn't kept for offline use: offline.js.)
  const hint = netWait?.offline ? ' · this isn\'t available offline: "Make available offline", while online, keeps a whole image' : '';
  if (netWait && performance.now() >= errorUntil) status(`${waitText(netWait)}${hint}`, false, 1500);
}
watch((wait) => netWaitChanged('page', wait));

// What the page says about a Wisp server's connection (net.js WispSocket's state), as
// tailnet.js tailnetSummary does for Tailscale: { level, kind, short, text, key }.
function wispSummary(s) {
  const say = (level, kind, short, text) => ({ level, kind, short, text, key: `${kind} ${text}` });
  if (s.state === 'open') {
    const text = `connected to the Wisp server ${shownUrl(s.url)}${s.ports ? `; ${s.ports.text}` : ''}`;
    return s.ports && !s.ports.ok ? say('warn', 'ports', 'net: port closed', text) : say('info', 'open', 'net: wisp', text);
  }
  const short = { token: 'net: token refused', origin: 'net: origin refused', path: 'net: wrong path', unreachable: 'net: server unreachable',
    refused: 'net: refused', blocked: 'net: blocked', lna: 'net: blocked by Chrome', mixed: 'net: needs wss://', accepts: 'net: reconnecting' }[s.kind];
  if (!s.error) return say('info', 'connecting', 'net: connecting…', `connecting to the Wisp server ${shownUrl(s.url)}`);
  const level = s.kind === 'accepts' || (!s.kind && /^the connection closed/.test(s.error)) ? 'warn' : 'error';
  return say(level, s.kind ?? 'closed', short ?? (level === 'warn' ? 'net: reconnecting' : 'net: no server'),
    `Wisp server ${shownUrl(s.url)}: ${s.error}${s.state === 'closed' && s.retryMs ? `, trying again in ${s.retryMs / 1000} s` : ', trying again'}`);
}

// The fetch network's CORS proxy on this device or the local network, from a page on the web:
// Chrome's Local Network Access asks first (lna.js), and the fetch network's worker can't show
// its prompt, so the page asks (once, now: lna.js askLocalNetwork); if Chrome says no, the event
// log and the status line say so and how to allow it.
function proxyAccess(prefix) {
  askLocalNetwork(prefix).then((state) => {
    const url = new URL(prefix);
    const said = lnaText('the CORS proxy', url.host, lnaTarget(url.hostname), state, `the fetch network can't reach the CORS proxy at ${url.host} ` +
      '(not running? a wrong address or port?)');
    if (!said) return;
    logEvent('fetch', said.kind === 'lna' ? 'error' : 'warn', said.text);
    if (said.kind === 'lna') status(`net: ${said.text}`, true, 15_000);
  });
}

// The network's state in the bar (#net-state: a word or two, coloured; a tap shows all of it on
// the status line), and on the status line for 10 s when a new error comes. `summary`: from
// wispSummary or tailnet.js tailnetSummary.
let netShown = null;
function netBadge(summary) {
  const badge = document.getElementById('net-state');
  if (!summary) {
    badge.hidden = true;
    return;
  }
  badge.hidden = false;
  badge.textContent = summary.short;
  badge.title = summary.text;
  badge.className = summary.level === 'error' ? 'error' : summary.level === 'warn' ? 'warn' : summary.kind === 'open' || summary.kind === 'running' ? 'ok' : '';
  badge.onclick = () => {
    status(`net: ${badge.title}`, badge.className === 'error', 10_000);
    statusLine.classList.add('full');
    window.vmEventLog?.open();
  };
  if (summary.key !== netShown && (summary.level === 'error' || summary.kind === 'ports')) status(`net: ${summary.text}`, true, 10_000);
  netShown = summary.key;
}

// The Tailscale network's controls in the bar (tailnet.js): the link to Tailscale's login page
// while the node waits for one (and once a card in the middle that says what to do), the exit
// node picker once there are exit nodes, and a restart once tailnet.wasm failed.
let tsCardDismissed = false;
let tsLoginShown = false;
function tailnetControls(s) {
  const t = s?.tailscale;
  if (!t) return;
  const again = document.getElementById('ts-restart');
  again.hidden = !s.error;
  again.onclick = () => wisp?.relaunch?.();
  const login = document.getElementById('ts-login');
  login.hidden = !t.loginURL;
  if (t.loginURL) login.href = t.loginURL;
  const card = document.getElementById('ts-card');
  const cardLink = document.getElementById('ts-card-login');
  card.hidden = !t.loginURL || tsCardDismissed;
  if (t.loginURL) {
    cardLink.href = t.loginURL;
    tsLoginShown = true;
  }
  cardLink.onclick = () => {
    logEvent('tailscale', 'info', 'opened Tailscale\'s login page in a new tab: waiting for the login');
    tsCardDismissed = true;
    card.hidden = true;
  };
  login.onclick = () => logEvent('tailscale', 'info', 'opened Tailscale\'s login page in a new tab: waiting for the login');
  document.getElementById('ts-card-later').onclick = () => {
    tsCardDismissed = true;
    card.hidden = true;
  };
  if (tsLoginShown && t.state === 'Running') {
    tsLoginShown = false;
    status(`tailscale: logged in, as ${t.self ?? 'this page'}: the guest's network comes up`, false, 8000);
  }
  const picker = document.getElementById('exit-node');
  const nodes = t.exitNodes ?? [];
  picker.hidden = t.state !== 'Running' || (nodes.length === 0 && !t.exitNodeWanted);
  const options = [['', 'no exit node', false], ['auto', 'exit node: auto', false],
    ...nodes.map((n) => [n.name, `exit node: ${n.name}${n.approved ? '' : ' (not approved)'}${n.online ? '' : ' (offline)'}`, !n.approved])];
  const key = JSON.stringify(options);
  if (picker.dataset.key !== key) {
    picker.dataset.key = key;
    picker.replaceChildren(...options.map(([value, label, disabled]) => Object.assign(document.createElement('option'), { value, textContent: label, disabled })));
    picker.onchange = () => wisp?.setExitNode?.(picker.value);
  }
  if (document.activeElement !== picker) picker.value = t.exitNodeWanted ?? '';
}

// Before vCPU 0's worker ends without the guest's power off (the page goes away, or a vCPU or a worker
// failed): the disks' writes made durable, and waited for. What the guest's own flush left (Linux's `sync`
// writes the directories of a filesystem without a journal after it) would be lost. Not before the
// machine started: there is nothing of it to lose, and a worker that failed to start doesn't answer.
function lastFlush() {
  const [first] = workers;
  if (!first?.started) return;
  const done = new Int32Array(new SharedArrayBuffer(4));
  first.postMessage({ type: 'flush', done });
  // (Atomics.wait isn't allowed here.)
  for (const until = performance.now() + LAST_FLUSH_MS; Atomics.load(done, 0) === 0 && performance.now() < until;);
}

function finish(result) {
  lastFlush();
  for (const w of workers) w.terminate();
  workers = [];
  moreShares?.halted();
  cdDrives?.halted();
  inbound.reset(false);
  mic.ended();
  // (The outcome is what the status line says now.)
  netWaits.page = netWaits.worker = netWait = null;
  clearInterval(netWaitTimer);
  netWaitTimer = null;
  wisp?.stop();
  wisp = null;
  window.vmResult = { done: true, output, ...result };
  setPower(result.error ? 'failed' : 'ended');
}

// Stops that end a run the way the guest meant to (self_loop: a `b .` that nothing can interrupt,
// vm/machine.zig `selfLoop`; with IRQs on and a timer armed it's a wait, `idle`).
const CLEAN_STOPS = ['self_loop', 'poweroff', 'reset'];

// The image's prebuilt boot snapshot, imported (its meta.json, with `prebuilt`: its JSON), if this
// visit takes it (main.js's notes above: the settings, nothing of the visitor's own for the image);
// else null. Throws if the download or the import fails.
// `window.vmPrebuilt.state` says what became of it: none (the image has none), not taken (`why`),
// failed, resumed.
async function prebuiltSnapshot(image, imageHex, place, imageRam, changedDisks) {
  const json = new URL('boot-snapshot.json', image.base).href;
  // (Past the service worker: not kept in its caches, and streamed.)
  const response = await fetch(json, { cache: 'no-store' }).catch(() => null);
  if (!response?.ok) {
    window.vmPrebuilt = { state: 'none' };
    return null;
  }
  const j = await response.json();
  const notTaken = (why) => {
    window.vmPrebuilt = { state: 'not taken', why };
    console.info(`prebuilt boot snapshot: not taken: ${why}`);
    return null;
  };
  const want = (name, value, fallback) => (params.has(name) ? params.get(name) === String(value) : fallback);
  if (!want('mem', j.mem, true)) return notTaken(`?mem=${params.get('mem')}, the snapshot's is ${j.mem}`);
  if (!want('smp', j.smp, defaultCpus() >= j.smp)) return notTaken(`${params.get('smp') ?? `${defaultCpus()} cores`}, the snapshot has ${j.smp} vCPUs`);
  if (!want('ram', j.ram, defaultRam(imageRam) >= j.ram)) return notTaken(`${params.get('ram') ?? defaultRam(imageRam)} MiB of RAM, the snapshot's is ${j.ram}`);
  if (changedDisks) return notTaken('this VM has a bigger disk than the image\'s, or one more');
  if (image.drives > 0) return notTaken('this VM has a CD drive');
  if ((await listSnapshots(imageHex, place.snapshots)).some((m) => !m.disksOnly)) return notTaken('this browser has snapshots of the image');
  try {
    if (await hasWrites(place.disks)) return notTaken('this browser has disk writes of the image');
  } catch (e) {
    // (Open in another tab, or anything else: not ours to judge, so a boot.)
    return notTaken(`its disk writes: ${e?.message ?? e}`);
  }
  const engine = await engineOf(j.mem);
  if (j.engine !== engine.hash && !readsMachine({ hash: engine.hash, state: await engine.state() }, j)) return notTaken('it is of another engine build');
  const url = new URL(j.file, image.base).href;
  const file = await fetch(url, { cache: 'no-store' });
  if (!file.ok) throw new Error(`${url}: HTTP ${file.status}`);
  // The download's progress on the status line, as the import reads it.
  let loaded = 0;
  const total = j.bytes ?? (Number(file.headers.get('content-length')) || null);
  const body = file.body.pipeThrough(new TransformStream({
    transform(piece, out) {
      loaded += piece.length;
      downloading(url, { loaded, total });
      out.enqueue(piece);
    },
  }));
  const t0 = performance.now();
  const m = await importSnapshot(body, { imageId: imageHex, disks: image.disks, place, name: 'prebuilt boot snapshot', from: '' });
  console.info(`prebuilt boot snapshot: ${m.id}, ${mb(loaded)} MB downloaded and imported in ${Math.round(performance.now() - t0)} ms`);
  return { ...m, prebuilt: { ...j, id: m.id, downloaded: loaded, importMs: performance.now() - t0 } };
}

async function exists(url) {
  return fetchRetry(url, { init: { method: 'HEAD' }, anyStatus: true, read: (r) => r.ok, patience: BOOT_PATIENCE_MS });
}

function mips(insns, ms) {
  return ms > 0 ? Math.round(insns / ms / 1000) : 0;
}

// The vCPUs' MIPS added up.
function totalMips(cpus) {
  return cpus.reduce((sum, c) => sum + mips(c.insns, c.ms), 0);
}

function summary({ insns, ms, stats }, cpus) {
  const total = cpus.reduce((sum, c) => sum + c.insns, 0);
  const parts = [`${total.toLocaleString()} instructions`, `${totalMips(cpus).toLocaleString()} MIPS`];
  if (cpus.length > 1) parts.push(`vCPU 0 ${insns.toLocaleString()} instructions in ${Math.round(ms)} ms`);
  if (jit) {
    const share = insns > 0 ? Math.round((100 * stats.jitInsns) / insns) : 0;
    parts.push(`JIT ${share}% · ${stats.regions} regions (${stats.blocks} blocks) in ${Math.round(stats.compileMs)} ms`);
    if (stats.failed > 0) parts.push(`${stats.failed} failed compiles: ${stats.compileError}`);
  }
  return parts.join(' · ');
}

// What a link starts that isn't the site's own (trust.js: an image of another site, a server the
// visitor hasn't used...; of ?vm=, what its record says too) is asked about, once, before anything
// of it is fetched; what it does to the visitor's machine (#reset, ?import=, ?resume=, ?restore=) each
// time, before it does it. Throws if the visitor says no. "Without my files" goes into the URL
// (#share=own&shares=off), so it stays so. The shared folders of an image's own VM are known only once
// it's read (`askAboutShares`): what was accepted without them is asked about again then. A test's page
// has window.vmLinkAllowed = true (set by a script: no link can), and isn't asked.
async function askAboutLink() {
  // (The URL's own: the image's defaults go into `params` later.)
  const search = new URLSearchParams(params);
  const question = (of = vm) => linkQuestion({ search, hash: fragment(), accepted: accepted(),
    used: usedBefore(search.get('image'), vm), token: (url) => wispToken(url) !== '', secrets, again, shares: sharesOf(of),
    machine: of && `your machine "${of.name}"` });
  // (Before anything changes the URL.)
  const again = wasAnswered(location.href);
  let link = question();
  // (Read in any case: the mark is for one visit.)
  const own = takeMark(location.href);
  // (What the start page and Settings put into the tab goes before what an old link left.)
  if (own) keepLinkSecrets(null);
  if (!own && window.vmLinkAllowed !== true) {
    askAboutShares = async (of) => {
      const more = { ...question(of), once: [], data: [], start: 'Start' };
      if (sharesOf(of).length === 0 || more.ids.length === 0) return;
      status('a link opened this page: start its machine with your shared folders?');
      const go = await askStart(document.getElementById('link'), more);
      if (!go) throw new Error('not started: cancelled (Power on asks again)');
      if (go === 'own') withoutFiles();
      accept(go === 'own' ? question(of) : more);
    };
  }
  if ((link.ids.length === 0 && link.once.length === 0) || window.vmLinkAllowed === true) {
    if (!own) keepLinkSecrets(secrets);
    return link;
  }
  if (!own) {
    status('a link opened this page: start its machine?');
    const answer = await askStart(document.getElementById('link'), link);
    if (!answer) throw new Error('not started: cancelled (Power on asks again)');
    if (answer === 'own') {
      withoutFiles();
      link = question();
    }
    keepLinkSecrets(secrets);
  }
  accept(link);
  return link;
}
let askAboutShares = async () => {};

// The URL as it is, with a shared folder of the image's own and none of the visitor's.
function withoutFiles() {
  const rest = location.hash.slice(1).split('&').filter((p) => p && !/^shares?(=|$)/.test(p));
  history.replaceState(history.state, '', `${location.pathname}${location.search}#${[...rest, 'share=own', 'shares=off'].join('&')}`);
}

async function main() {
  // A shared memory needs SharedArrayBuffer, which browsers only allow on cross-origin isolated
  // pages: served with Cross-Origin-Opener-Policy: same-origin and
  // Cross-Origin-Embedder-Policy: require-corp (wasm-vm serve sends both).
  const sw = navigator.serviceWorker;
  if (!crossOriginIsolated) {
    // On a host that can't send the headers (GitHub Pages), the page's service worker (sw.js) adds
    // them, and the page has to be loaded again through it, once the worker is active (it
    // downloads the page's files first, for offline use); a few times at most.
    const reloads = Number(sessionStorage.getItem('swReloads') ?? 0);
    if (isSecureContext && sw && reloads < 3) {
      status('starting the service worker that makes the page cross-origin isolated and keeps it for offline use, then reloading');
      const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
      // The worker may be active already: Chrome loads a page reloaded while the one before was
      // still loading past it, uncontrolled. Then only the reload, and once the page has loaded:
      // a reload before that can come to nothing.
      const reg = await Promise.race([sw.getRegistration().catch(() => null), wait(3000)]);
      if (reg?.active) {
        if (document.readyState !== 'complete') await new Promise((resolve) => addEventListener('load', resolve, { once: true }));
      } else {
        try {
          await sw.register('sw.js');
        } catch (e) {
          throw new Error(`the page is not cross-origin isolated, and its service worker (sw.js) didn't start: ${e.message}`);
        }
        await Promise.race([sw.ready, wait(120_000)]);
      }
      sessionStorage.setItem('swReloads', String(reloads + 1));
      // (Again if it came to nothing.)
      for (let i = 1; i <= 5; i++) {
        location.reload();
        await wait(1000 * i);
      }
      await new Promise(() => {});
    }
    throw new Error('the page is not cross-origin isolated: serve it with COOP/COEP headers (wasm-vm serve), or with ' +
      'sw.js next to it over https or from localhost');
  }
  sessionStorage.removeItem('swReloads');
  // Isolated by the service worker: a new version of the site, if there is one, is picked up now.
  if (sw?.controller) await updatePage((text) => status(text, false, 10_000), () => leaveFor(null));
  if (vmError) throw vmError;
  // #oci=...&auth=: out of the URL before anything else reads it (after the reloads above, which
  // need it still).
  const ociAuth = takeAuth();
  const link = await askAboutLink();
  if (seed !== null && !(seed >= 0 && seed <= 0xffffffff && seed % 1 === 0)) throw new Error(`?seed must be 0 to 2^32 - 1, not ${seed}`);
  if (rtc !== null && !(rtc >= 0 && rtc < 2 ** 43)) throw new Error(`?rtc must be now or seconds since 1970, not ${params.get('rtc')}`);
  if (params.has('catchup') && !['0', '1'].includes(params.get('catchup'))) throw new Error(`?catchup must be 0 or 1, not ${params.get('catchup')}`);
  if (params.get('catchup') === '1' && check) throw new Error('?catchup=1 doesn\'t apply in check mode: its clock follows the instructions');
  // The input log to replay, and the snapshot its run resumed (null: a run from boot).
  let replay = null;
  let replayOutput = null; // the recorded output, compared with this run's (replay.js)
  let replayResumed = null;
  let replayCa = null;
  let replayOci = null;
  if (params.has('replay')) {
    if (!check) throw new Error('?replay= needs check mode (?check=1)');
    const url = params.get('replay');
    let log;
    if (url.startsWith('opfs:')) {
      log = await loadStoredLog(url.slice(5));
    } else {
      log = await fetchRetry(url, { what: `?replay=${url}`, read: (r) => r.json(), patience: BOOT_PATIENCE_MS });
    }
    try {
      replay = decodeLog(log);
    } catch (e) {
      throw new Error(`?replay=${url}: ${e.message}`);
    }
    replayOutput = new OutputCompare(log);
    replayResumed = log.resumed ?? null;
    replayCa = log.fetchCa ?? null;
    replayOci = log.oci ?? null;
  }
  let bare = params.get('bare');
  let kernel = params.get('kernel');
  let imageUrl = params.get('image');
  // (The URL's own ones: once the image is read, `params` has its command line.)
  const askedAppend = params.get('append');
  const askedExtra = params.get('extra');
  // (A VM of a disk file has no image: diskfile.js. Nor has one of blank disks, for a system to install from a
  // CD.)
  const ownDisks = !!vm && !vm.image;
  const ownFile = vm && fileOfVm(vm);
  const openDisk = async (d, cd = false) => fileDisk(d, d.base.file.copy ? null :
    await askFile(d.base, { pick: document.getElementById('pick'), again: document.getElementById('pick-again'), status, cd }));
  if (!bare && !kernel && !imageUrl && !ownDisks) {
    if (await exists('image/vm.json')) imageUrl = 'image/';
    else if (await exists('kernel')) kernel = 'kernel';
    else if (await exists('bare.elf')) bare = 'bare.elf';
    else throw new Error('nothing to run: pass ?image=, ?kernel= or ?bare=, or start wasm-vm serve with --image, --kernel or --bare');
  }
  if (bare && !params.has('smp')) {
    nCpus = 1;
    build = buildName();
  }
  // (Before vm.json fills in its own kernel and initramfs: those are the image's choice.)
  const owner = ownerOf([imageUrl, kernel, params.get('initrd')]);
  const absolute = (url, base = location.href) => (url ? new URL(url, base).href : null);
  // An image: vm.json gives the kernel, initrd, command line, RAM and disk.
  let image = null;
  let imageText = '';
  let spec = null;
  let sizes = null;
  if (imageUrl) {
    const json = absolute(imageUrl.endsWith('.json') ? imageUrl : `${imageUrl.replace(/\/?$/, '/')}vm.json`);
    imageText = await fetchRetry(json, { read: (r) => r.text(), patience: BOOT_PATIENCE_MS });
    spec = JSON.parse(imageText);
    offlineImage = { json, text: imageText, state: sw?.controller ? await offlineState(json, imageText).catch(() => 'none') : null };
    offlineButton();
    if (!navigator.onLine && offlineImage.state !== 'current') {
      status('offline: this image isn\'t available offline, only what it read before is here: the rest loads once the network is ' +
        'back (Make available offline, while online, keeps all of it)', false, 30_000);
    }
    let disks;
    try {
      disks = imageDisks(spec);
    } catch (e) {
      throw new Error(`${json}: ${e.message}`);
    }
    image = { base: absolute('./', json), disks, boot: spec.boot ?? null };
    if (spec.boot === 'disk' && !kernel) {
      image.boot = 'disk';
      image.extra = params.get('extra') ?? spec.extra ?? '';
      if (!image.disks.length) throw new Error(`${json}: a full disk image without a disk`);
    } else {
      image.boot = null;
      kernel ??= absolute(spec.kernel, json);
    }
    if (!params.has('initrd') && spec.initrd) params.set('initrd', absolute(spec.initrd, json));
    // The sizes of its kernel and initrd (if they are the ones booted), for the downloads' progress.
    const size = (name, url) => (spec[name] && url === absolute(spec[name], json) ? spec[`${name}_size`] ?? null : null);
    sizes = { kernel: size('kernel', kernel), initrd: size('initrd', params.get('initrd')) };
    if (!params.has('append') && spec.append) params.set('append', spec.append);
    if (!params.has('ram') && spec.ram) ramMiB = spec.ram;
  }
  if (ownDisks) {
    if (vm.disks.length === 0) throw new Error('the machine has nothing to start from: add a disk or insert a CD/DVD image on the start page');
    imageText = vm.disks[0].base.id;
    const disks = [];
    for (const d of vm.disks) {
      if (!d.base.file || d.readOnly) continue; // (placeOf says whether this page knows it.)
      disks.push(await openDisk(d));
    }
    image = { base: null, disks, boot: 'disk', extra: askedExtra ?? PATIENCE };
    if (!params.has('ram')) ramMiB = ownRam(imageOfVm(vm));
  }
  const initrd = params.get('initrd') ?? (kernel && !params.has('kernel') && !image && (await exists('initrd')) ? 'initrd' : null);

  // #oci=: an image pulled by the page itself (oci.js), on the image's kernel and initramfs, its
  // disk instead of the image's and what it runs appended to the initramfs. Replaying, the digest
  // the recording pulled.
  const oci = ociOptions(fragment());
  let container = null;
  let pulled = null;
  if (oci) {
    if (bare || !kernel) throw new Error('#oci= needs a kernel and an initramfs: the page\'s image (?image=, or the server\'s), or ?kernel= and ?initrd=');
    if (image?.boot === 'disk') throw new Error('#oci= boots on the kernel and initramfs of an image from wasm-vm image (--rootfs or --oci), not of a full disk image');
    if (!initrd) throw new Error('#oci= needs the initramfs of an image from wasm-vm image (its /init runs the container): ?image= or ?initrd=');
    status(`oci: ${oci.ref}${oci.proxy ? ` (through the CORS proxy ${oci.proxy.host})` : ''}`);
    const t0 = performance.now();
    pulled = await pullOci(oci, { pin: replayOci?.digest ?? null, onProgress: (text) => status(`oci: ${text}`), auth: ociAuth,
      ask: (name, user) => {
        status(`oci: ${name} wants credentials`);
        return askAuth(name, user);
      } });
    if (replayOci && replayOci.name !== pulled.name) throw new Error(`?replay= is of #oci=${replayOci.name}, not ${pulled.name}`);
    container = pulled.cpio;
    // (Not removed from the Storage list of another tab while this page runs it.)
    holdImage(pulled.digest.slice(7));
    window.vmOci = { name: pulled.name, digest: pulled.digest, cached: pulled.cached, requests: pulled.requests, proxy: oci.proxy?.host ?? null,
      downloaded: pulled.downloaded, cachedBlobs: pulled.cachedBlobs, downloadedBlobs: pulled.downloadedBlobs, meta: pulled.meta,
      ms: Math.round(performance.now() - t0) };
    console.info(`oci: ${pulled.name} ${pulled.digest} ${pulled.cached ? 'from OPFS' : 'pulled and built'} in ${window.vmOci.ms} ms`);
    imageText = `oci ${JSON.stringify({ name: pulled.name, digest: pulled.digest, kernel: absolute(kernel), initrd: absolute(initrd),
      container: hex(await sha256(container)) })}`;
    image = { base: null, disks: [pulled.disk], boot: null };
    // `wasm-vm image --oci`'s command line and RAM, unless the image or the URL say.
    if (!params.has('append')) params.set('append', 'console=ttyAMA0 root=/dev/vda rootfstype=ext4 rw');
    if (!params.has('ram') && !spec?.ram) ramMiB = 512;
  }

  // What the snapshots are of: the image (its vm.json), or the kernel and initrd, or the program.
  const identity = image ? `image ${imageText}` : kernel ? `kernel ${absolute(kernel)} ${absolute(initrd)}` : `bare ${absolute(bare)}`;
  const imageId = await sha256(identity);
  const imageHex = hex(imageId);
  // The disks' ids, by content (two alike in one image get one each).
  const diskIds = [];
  for (const d of image?.disks ?? []) {
    let id = d.of ? d.id : await diskId(d);
    if (diskIds.includes(id)) id = `${id}.${diskIds.length}`;
    diskIds.push(id);
    d.id = id;
  }
  // The machine's VM (vms.js) and where its data is: ?vm='s, or the image's default one (a kernel or
  // a bare program without an image has none, only snapshots).
  let place = { snapshots: SNAPSHOTS, disks: [] };
  let openElsewhere = false; // (in another tab)
  let changedDisks = false;
  if (image) {
    const of = { image: ownDisks ? null : { url: imageKey(imageUrl), id: imageHex, ...(oci ? { oci: ociNamed(fragment()) } : {}) }, disks: image.disks };
    vm ??= await openDefault({ ...of, owner, name: pulled?.name ?? shortImage(of.image.url) });
    if (!vmId) await askAboutShares(vm);
    openElsewhere = (await heldLocks()).has(vmLock(vm.id));
    // (Held first: from then on no other tab changes its disks. One that does is done in a moment.)
    await Promise.race([holdVm(vm.id), new Promise((resolve) => setTimeout(resolve, 5000))]);
    vm = (await finishMove(vm.id)) ?? vm;
    place = placeOf(vm, image.disks);
    changedDisks = otherDisks(vm, image.disks);
    const cds = [];
    for (const d of cdsOf(vm)) cds.push(await openDisk(d, true));
    image.disks = vmDisks(vm, image.disks, cds);
    image.drives = drivesOf(vm).count;
    runs = showRunning(vm.id);
    runs(poweredOn(powerState));
    // (What it wrote before images of other sites had disks of their own could be the site's.)
    if (vm.owner && vm.default && (await hasWrites((await defaultPlace(of)).disks).catch(() => false))) {
      logEvent('storage', 'info', `the disk writes and snapshots saved earlier for disks like this image's aren't given to it: it's from ${vm.owner}, ` +
        'and they may be of one of this site\'s own images. They stay in the browser\'s storage');
    }
    window.vmVms = { current: vm, list: listVms, remove: removeVm, create: (name, more = {}) => createVm({ ...of, name, ...more }) };
  }
  if (image?.disks.length > 0 && !overlay && !check) notSaved('?overlay=0: the disk\'s writes are kept in memory only', 'Without ?overlay=0 they\'re kept.');
  const hashParams = new URLSearchParams(location.hash.slice(1));
  if (hashParams.has('reset')) {
    status('discarding the disk overlays and snapshots of this machine');
    await resetPlace(imageHex, place);
    if (vm?.source && !vm.unsaved) vm = (await updateVm(vm.id, (r) => ({ ...r, source: resetSource(r) })).catch(() => null)) ?? vm;
    hashParams.delete('reset');
    const rest = hashParams.toString();
    history.replaceState(null, '', `${location.pathname}${location.search}${rest ? `#${rest}` : ''}`);
  }
  // Importing a snapshot: the export file dropped on the page, picked with "Import", or ?import=.
  // `source`: a Blob (File), a Response or a ReadableStream; `from`: whose it is (snaptree.js sourceOf).
  const importFile = async (source, name, from = 'file') => {
    status(`importing snapshot ${name}`);
    const t0 = performance.now();
    const m = await importSnapshot(source, { imageId: imageHex, disks: image?.disks ?? [], place, name, from });
    console.info(`imported snapshot ${m.id} (${mb(m.bytes)} MB machine) in ${Math.round(performance.now() - t0)} ms`);
    return m;
  };
  // This page resuming snapshot `id`, with the snapshot's ?mem, ?smp and ?ram.
  const resumeHere = (id) => {
    const search = new URLSearchParams(location.search);
    for (const name of ['import', 'restore', 'mem', 'smp', 'ram']) search.delete(name);
    search.set('resume', id);
    return `${location.pathname}?${search}${location.hash}`;
  };
  // This page booting with the disks of snapshot `id` (null: as they are; `fresh`: a suspended machine
  // too, which would resume).
  const bootHere = (id, fresh = false) => {
    const search = new URLSearchParams(location.search);
    for (const name of ['import', 'resume', 'restore', 'replay', 'check', 'fresh']) search.delete(name);
    if (id) search.set('restore', id);
    if (fresh) search.set('fresh', '1');
    const rest = search.toString();
    return `${location.pathname}${rest ? `?${rest}` : ''}${location.hash}`;
  };
  // The machine is back at the snapshot the URL named: that was for once, and a reload goes on with the disk
  // as it is then (another site's: with its own share, and without the visitor's others). Not in check mode with its disk writes in memory: the URL is
  // how its run starts.
  const wentBack = () => {
    const search = new URLSearchParams(location.search);
    if ((check && !overlay) || !(search.has('resume') || search.has('restore'))) return;
    // (The rest stays as it's written.)
    const rest = location.search.slice(1).split('&').filter((p) => p && !/^(import|resume|restore|replay|fresh)(=|$)/.test(p)).join('&');
    const set = [...(share?.kind === 'opfs' && share.dir === ownDir ? ['share=own'] : []), ...(leftOut ? ['shares=off'] : [])];
    const hash = [...location.hash.slice(1).split('&').filter((p) => p && !set.some((s) => p.split('=')[0] === s.split('=')[0])), ...set].join('&');
    history.replaceState(null, '', `${location.pathname}${rest ? `?${rest}` : ''}${hash ? `#${hash}` : ''}`);
  };
  // Snapshot `m` doesn't resume here: the panel offers its disks alone, and a boot.
  const offerDisks = (m) => {
    // (A page that resumed it by itself boots next time.)
    if (autoResumed) sessionStorage.removeItem(AUTO_SNAPSHOT_KEY);
    const button = (text, id) => Object.assign(document.createElement('button'), { type: 'button', textContent: text, onclick: () => leaveFor(bootHere(id, id === null)) });
    const text = document.createElement('div');
    text.textContent = `Snapshot ${m.id} can't resume here, but its disk can be restored: it goes back to ${new Date(m.created).toLocaleString()} ` +
      '(what was written since is dropped), and the machine boots.';
    const box = document.getElementById('snapshots');
    box.replaceChildren(text, button('Restore the disk only', m.id), ' ', button('Boot with the disk as it is', null));
    box.classList.add('offer');
    box.hidden = false;
    document.getElementById('snaps').onclick ??= () => (box.hidden = !box.hidden);
  };
  // Going back to snapshot `m`, at `url`: asks first if that loses the machine's state (below, once there's one).
  let mayGoBack = async () => true;
  const goBack = async (m, url) => {
    const go = await mayGoBack(m);
    if (go) leaveFor(url);
    return go;
  };
  const importAndResume = (blob, name) =>
    importFile(blob, name).then(async (m) => {
      logEvent('snapshot', 'info', `imported snapshot ${m.id} from ${name}`);
      if (!(await goBack(m, m.disksOnly ? bootHere(m.id) : resumeHere(m.id)))) status(`imported snapshot ${m.id}: Snapshots lists it`);
    }).catch((e) => {
      status(`import: ${e.message}`, true);
      logEvent('snapshot', 'error', `import ${name}: ${e.message}`);
    });
  // Files and folders dropped on the page go into the shared directory (sharefiles.js), but for one
  // snapshot export (.snapshot), imported, or one input log, replayed; without a shared directory one
  // file is either.
  let shareFiles = null;
  let files = null; // its panel
  // (Both events: landing.js dropFiles.)
  for (const type of ['dragenter', 'dragover']) addEventListener(type, (e) => e.preventDefault());
  addEventListener('drop', (e) => {
    e.preventDefault();
    const dropped = droppedItems(e.dataTransfer);
    const folder = dropped.some((d) => d.isDirectory);
    const file = dropped.length === 1 && !folder ? dropped[0] : null;
    const log = file && (shareFiles ? /^wasm-vm-input-log.*\.json$/i : /\.json$/i).test(file.name);
    // (An input log goes where "Replay log" takes it.)
    if (log) replayFile(file);
    else if (file && (!shareFiles || /\.snapshot$/i.test(file.name))) importAndResume(file, file.name);
    else if (shareFiles && dropped.length > 0) {
      // (With the panel, for its progress and Cancel.)
      const to = files.target();
      if (folder) files.open();
      to.add(dropped);
    } else if (folder) status('there is no shared folder to put a folder in (Files says why)', true, 15_000);
  });
  const picker = document.getElementById('import-file');
  document.getElementById('import').onclick = () => picker.click();
  picker.onchange = () => {
    if (picker.files[0]) importAndResume(picker.files[0], picker.files[0].name);
  };
  window.vmImport = (blob, name = 'blob') => importFile(blob, name);
  if (params.has('import')) {
    const url = absolute(params.get('import'));
    status(`fetching snapshot ${url}`);
    // (Its body is read as it's imported: a break there fails the import.)
    const response = await fetchRetry(url, { what: `?import=${url}`, read: (r) => r, patience: BOOT_PATIENCE_MS });
    const other = ownerOf([url]);
    const m = await importFile(response, url, other === '' || /^https?:/.test(other) ? other : 'file');
    window.vmImported = m;
    if (m.disksOnly) restore = m.id;
    else resume = m.id;
    // The page's own URL (`params` has the image's defaults by now).
    const search = new URLSearchParams(location.search);
    search.delete('import');
    search.set(m.disksOnly ? 'restore' : 'resume', m.id);
    history.replaceState(null, '', `${location.pathname}?${search}${location.hash}`);
  }
  // The state the VM stopped in (vms.js): a suspended machine goes on from it by itself, unless the URL
  // has another start in mind; that of a tab that closed while it was hidden is offered (below).
  // `leftovers`: automatic snapshots the VM ran on without.
  let leftOff = null;
  let suspended = null;
  const leftovers = [];
  if (vm && overlay && !check) {
    const all = await vmSnapshots(vm);
    const ran = vm.lastRun ?? 0;
    suspended = suspendedAs(vm, all);
    leftOff = openElsewhere ? null : leftOffAs(vm, all);
    leftovers.push(...all.filter((m) => m.auto && !m.imported && m.created < ran).map((m) => m.id));
    if (autoResumed && !all.some((m) => m.id === autoResumed && m.created >= ran)) {
      sessionStorage.removeItem(AUTO_SNAPSHOT_KEY);
      autoResumed = null;
      resume = restore ? null : params.get('resume');
    }
    if (suspended && suspended.imageId !== imageHex) {
      logEvent('boot', 'warn', 'this machine was suspended with the image from before an update, which can\'t be resumed: it boots instead, its disk is as it was then');
      suspended = null;
    }
    if (suspended && !resume && !restore && !fresh) resume = suspended.id;
  }
  // The snapshots the machine's state comes from (snaptree.js), in its record too, unless the state is only this tab's.
  let at = check ? [] : pathOf({ parents: vm?.at });
  let source = ''; // where it was imported from (snaptree.js; below, once it's known what starts)
  const stateFrom = async (m) => {
    at = pathFrom(m);
    if (vm && !vm.unsaved && !check && !window.vmNotSaved) await cameFrom(vm.id, { ...m, source }).catch((e) => console.warn(`vms: ${e.message}`));
  };
  // The prebuilt boot snapshot, on a visit with the image's defaults (above). `bootFresh`: this
  // page booting instead.
  let prebuilt = null;
  const bootFresh = () => {
    const search = new URLSearchParams(location.search);
    search.set('fresh', '1');
    leaveFor(`${location.pathname}?${search}${location.hash}`);
  };
  const prebuiltWanted = !resume && !check && !fresh && !bare && !oci && imageUrl && image && !location.hash.slice(1) &&
    [...new URLSearchParams(location.search).keys()].every((k) => ['image', 'vm', 'cache', 'background', 'prefetch', 'mem', 'smp', 'ram', 'from'].includes(k));
  if (prebuiltWanted) {
    try {
      prebuilt = await prebuiltSnapshot(image, imageHex, place, ramMiB, changedDisks);
    } catch (e) {
      window.vmPrebuilt = { state: 'failed', error: e.message };
      console.warn(`prebuilt boot snapshot: ${e.message}`);
      status(`prebuilt boot snapshot: ${e.message}; booting instead`, true, 5000);
    }
    if (prebuilt) resume = prebuilt.id;
  } else {
    window.vmPrebuilt = { state: 'not wanted' };
  }
  linkManifest(vmId ? vm.name : imageUrl ?? (oci ? `#oci=${oci.ref}` : null));
  // The default RAM scaled to the device (a snapshot's own RAM below goes first); check mode's
  // isn't, so a run replays the same anywhere.
  if (!params.has('ram') && !check) ramMiB = defaultRam(ramMiB);
  let snapshot = null; // the meta.json of the snapshot to resume
  if (resume) {
    keepAnswer(location.href);
    // Check mode resumes the snapshots taken in check mode, and only those.
    const all = await listSnapshots(imageHex, place.snapshots);
    snapshot = resume === '1' ? all.find((m) => !!m.check === check && !m.disksOnly) : all.find((m) => m.id === resume);
    if (!snapshot) throw new Error(resume === '1' ? `no snapshot of this machine${check ? ' taken in check mode' : ''} to resume` : `no snapshot ${resume} of this machine`);
    if (!!snapshot.check !== check) {
      throw new Error(check ? `snapshot ${snapshot.id} wasn't taken in check mode: it resumes without ?check=1` :
        `snapshot ${snapshot.id} was taken in check mode: it resumes with ?check=1`);
    }
    if (snapshot.disksOnly) {
      offerDisks(snapshot);
      throw new Error(`snapshot ${snapshot.id} was taken while the machine was off: it has only its disk`);
    }
    // (One the page resumes by itself goes on as it was, whatever the settings are by now: they're for the next boot.)
    const byItself = autoResumed !== null || (suspended?.id === snapshot.id && !params.has('resume'));
    const adopt = (name, value, current, set) => {
      if (!params.has(name) || byItself) {
        if (params.has(name) && String(current) !== String(value)) logEvent('boot', 'warn', `the machine goes on with ?${name}=${value}, as it was: ${current} is for its next boot`);
        set(value);
      } else if (String(current) !== String(value)) throw new Error(`snapshot ${snapshot.id} is of ?${name}=${value}, not ${current}`);
    };
    adopt('mem', snapshot.mem, mem, (v) => (mem = v));
    adopt('smp', snapshot.smp, nCpus, (v) => (nCpus = v));
    adopt('ram', snapshot.ram, ramMiB, (v) => (ramMiB = v));
    build = buildName();
  }
  let restored = null; // the meta.json of the snapshot whose disks to restore
  if (restore) {
    if (check) throw new Error('?restore= isn\'t for check mode: its runs start from the image\'s disk');
    restored = (await listSnapshots(imageHex, place.snapshots)).find((m) => m.id === restore);
    if (!restored) throw new Error(`no snapshot ${restore} of this machine`);
    if (restored.check) throw new Error(`snapshot ${restore} was taken in check mode: only check mode has its disk`);
  }
  if (!snapshot && !params.has('mem') && engineFor(ramMiB) === '64') {
    mem = '64';
    build = buildName();
  }
  if (!(mem in MAX_PAGES)) throw new Error(`?mem must be 32 or 64, not ${mem}`);
  if (mem === '64' && !hasMemory64()) {
    throw new Error(`this browser can't run engine64 (it has no Memory64): ${snapshot ? `snapshot ${snapshot.id} needs it` : `leave out ?mem=64 and use at most ${MAX_RAM[32]} MiB of RAM`}`);
  }
  if (!(nCpus >= 1 && nCpus <= MAX_CPUS && nCpus % 1 === 0)) throw new Error(`?smp must be 1 to ${MAX_CPUS}, not ${nCpus}`);
  if (check && nCpus > 1) throw new Error('check mode runs one vCPU only: ?check=1 needs ?smp=1');
  // A log replays the way its run started: from boot, or from the snapshot it resumed.
  if (replay && replayResumed !== (snapshot?.id ?? null)) {
    throw new Error(replayResumed ? `the input log is of a run resumed from snapshot ${replayResumed}: it replays with ?resume=${replayResumed}` :
      'the input log is of a run from boot: it replays without ?resume=');
  }
  const ramPages = ramMiB * 16;
  if (!(ramMiB >= 16 && ramMiB <= MAX_RAM[mem] && ramMiB % 1 === 0)) {
    throw new Error(`?ram must be 16 to ${MAX_RAM[mem]} MiB${mem === '32' ? ` (${MAX_RAM[64]} with ?mem=64)` : ''}, not ${ramMiB}`);
  }
  const cacheMiB = params.has('cache') ? Number(params.get('cache')) : chunkCacheBytes() / 1048576;
  if (!(cacheMiB >= 1 && cacheMiB <= 4096 && cacheMiB % 1 === 0)) throw new Error(`?cache must be 1 to 4096 MiB, not ${params.get('cache')}`);
  window.vmDevice = { gb: deviceGb(), ram: ramMiB, cache: cacheMiB };
  running = { ram: ramMiB, smp: nCpus };
  // A full disk's command line is the boot entry's, unless ?append= replaces it.
  let append = params.get('append') ?? (image?.boot === 'disk' ? null : DEFAULT_APPEND);

  // (An image's own display, vm.json's "display": not for an OCI image's disk, nor in check mode,
  // whose runs stay as they were.)
  const ownDisplay = oci || check ? null : displayOf(vm, spec?.display ?? null, imageHex);
  const screen = displayOptions(location.hash, ownDisplay);
  running.display = ownDisplay;
  const displayArea = document.getElementById('display');
  // (Its tab, above the terminal: before an auto display measures its area.)
  if (screen) terms.setScreen(true);
  // The large pool, for modes above 2560x1600: where this screen may need it, or the snapshot had it. (In
  // check mode only for the URL's own mode, so a replay has the same.)
  if (screen) screen.large = !!snapshot?.devices?.display?.large || largePool(screen, check ? null : window.screen, devicePixelRatio);
  if (screen?.auto) Object.assign(screen, Display.fitMode(displayArea, screen));
  const gpuWarnings = [];
  const kinds = gpuKinds(screen?.gpu ?? '2d');
  if (kinds.gl || kinds.venus) {
    // The 3D renderer is the host's GPU: what it draws a replay couldn't reproduce, and a snapshot
    // couldn't keep its state.
    if (check) throw new Error(`#display=...&gpu=${screen.gpu} doesn't run in check mode: the 3D renderer (the host's GPU) isn't deterministic`);
    if (snapshot) throw new Error(`#display=...&gpu=${screen.gpu} doesn't resume snapshots: they're of machines without the 3D renderer`);
    if (kinds.gl && !virglAvailable(screen, document.getElementById('screen'))) {
      gpuWarnings.push(`gpu=virgl needs WebGL 2 in a worker (render=webgl): the display has no OpenGL`);
      kinds.gl = false;
    }
    if (kinds.venus) {
      const why = await venusUnavailable(screen, document.getElementById('screen'));
      if (why) {
        gpuWarnings.push(`gpu=venus: ${why}: the display has no Vulkan`);
        kinds.venus = false;
      }
    }
    for (const w of gpuWarnings) console.warn(`display: ${w}`);
    screen.gpu = kinds.gl && kinds.venus ? 'virgl,venus' : kinds.gl ? 'virgl' : kinds.venus ? 'venus' : '2d';
  }
  // With a display the kernel's messages go there too (console=tty0 first: ttyAMA0, the last,
  // stays /dev/console). An explicit ?append= is left alone.
  const ttyConsole = (cmdline) => (/(^|\s)console=tty\d/.test(cmdline) ? cmdline : `console=tty0 ${cmdline}`.trim());
  if (screen && !params.has('append')) {
    if (append !== null) append = ttyConsole(append);
    else if (image) image.extra = ttyConsole(image.extra);
  }
  // The display's keyboard layout (kbd=, else the page's keyboard's where Chrome tells it, else us)
  // goes to the guest on the kernel command line (wasmvm.kbd=: its console's keymap and Weston's).
  const guestArg = (arg) => {
    if (image?.boot === 'disk') image.extra = `${image.extra ?? ''} ${arg}`.trim();
    else if (append !== null) append = `${append} ${arg}`.trim();
  };
  if (screen) {
    screen.kbd ??= (await detectKbd()) ?? 'us';
    if (screen.kbd !== 'us') guestArg(`wasmvm.kbd=${screen.kbd}`);
    // The desktop at boot (an image with one: the desktop demo's /etc/init.d/desktop): off with
    // desktop=0; XFCE with desktop=xfce (Xorg's glamor on OpenGL where the display has it, xfce-gl);
    // else Weston, its GL renderer where the display has OpenGL (gpu=virgl), else pixman's. XFCE
    // reads a boot set of its own (boot-chunks-xfce.json).
    if (screen.desktop === '0') guestArg('wasmvm.desktop=0');
    else if (screen.desktop === 'xfce') guestArg(kinds.gl ? 'wasmvm.desktop=xfce-gl' : 'wasmvm.desktop=xfce');
    else if (kinds.gl) guestArg('wasmvm.desktop=gl');
    if (screen.desktop === 'xfce' && image) image.bootSet = 'boot-chunks-xfce.json';
  }

  // A snapshot has each CD in the drive that it was in then.
  const cdsThen = snapshot ?? restored;
  if (image && cdsThen) {
    const at = (d) => cdsThen.disks.findIndex((x) => x.id === d.id);
    if (cdsThen.drives) for (const d of image.disks) if (d.readOnly) d.drive = cdsThen.disks[at(d)]?.drive ?? d.drive;
    image.disks = [...image.disks.filter((d) => !d.readOnly), ...image.disks.filter((d) => d.readOnly).sort((a, b) => at(a) - at(b))];
    image.drives = Math.max(image.drives, cdsThen.drives ?? 0);
  }

  // The CD and DVD images to start from, if one of them starts something (worker.js bootCd), before the
  // machine's own way: with the command line of their system, not the image's.
  let fromDisk = params.get('from') === 'disk'; // (or "Start from the disk")
  const cdStart = () => {
    const cdDisks = (image?.disks ?? []).flatMap((d, k) => (d.readOnly ? [k] : []));
    if (params.has('kernel') || oci || fromDisk || cdDisks.length === 0) return null;
    return { disks: cdDisks, append: askedAppend, extra: screen ? ttyConsole(askedExtra ?? PATIENCE) : askedExtra ?? PATIENCE };
  };

  const network = netOptions(location.hash);
  // The fetch network starts before the boot: its CA goes into the initramfs and the device tree.
  // Replaying, the recording's CA does, and the network's messages come from the log.
  let fetchCa = null;
  if (network?.mode === 'fetch') {
    if (replay) {
      fetchCa = replayCa;
    } else {
      status('starting the fetch network');
      if (network.proxy) proxyAccess(network.proxy.prefix);
      wisp = await FetchNet.start(network, {
        deliver: toGuestNet,
        onStatus: (s) => {
          netBadge(s.summary);
          if (!net) return;
          net.socket = s;
          live();
        },
      });
      fetchCa = wisp.pem;
      console.info(`fetch network: ${wisp.caNote}`);
    }
  }
  // The Tailscale network logs in while the machine boots (tailnet.wasm loads only now).
  if (network?.mode === 'tailscale' && !replay) {
    wisp = TailNet.start(network, {
      deliver: toGuestNet,
      onStatus: (s) => {
        tailnetControls(s);
        netBadge(s.summary);
        if (!net) return;
        net.socket = s;
        live();
      },
    });
  }
  // Without #share= a Linux guest gets the OPFS directory share (not in check mode; resuming a
  // snapshot, only if it had a shared directory, an OPFS one by its name), if the browser has OPFS.
  // One of another site (its image, or the snapshot or its disk: ?import=) gets a directory of its own instead.
  const ownDir = ownShare(hex(await sha256(link.place)));
  const from = (snapshot ?? restored)?.imported?.name ?? '';
  const foreign = link.foreign || (/^https?:\/\//.test(from) && ownerOf([from]) !== '');
  // (A disk file of the visitor's may be anybody's, and so is what a snapshot from a file brought, and a CD
  // image's system: 'loaded' below says so of a machine that has started from one.)
  source = sourceOf(snapshot ?? restored ?? vm ?? {}, await listSnapshots(imageHex, place.snapshots));
  machineOwners = () => [...link.owners, ...(ownDisks ? ['file'] : []), source];
  const shareFallback = bare || check ? null : defaultShare({ vm, snapshot, own: ownDir, foreign });
  const shareAsked = new URLSearchParams(location.hash.slice(1)).has('share');
  let share;
  try {
    share = shareOptions(location.hash, shareFallback, { own: ownDir, foreign });
  } catch (e) {
    // (The guest has the device: it can't go on without one, but it can with another folder.)
    if (!snapshot || shareAsked) throw e;
    throw new Error(`snapshot ${snapshot.id} can't have its shared folder: ${e.message}. #share=opfs:<name> in the URL resumes it with another one`);
  }
  if (remembered?.refused) {
    status(`no shared folder: ${remembered.refused} (Settings, Shared folder)`, true, 30_000);
    logEvent('share', 'warn', `no shared folder: ${remembered.refused}`);
  }
  if (share?.kind === 'opfs' && !shareAsked) {
    try {
      await guestDirectory(share.dir);
    } catch (e) {
      console.warn(`share: no shared directory (OPFS: ${e?.message ?? e})`);
      share = null;
    }
  }
  if (share?.kind === 'pick') {
    const picked = await pickFolder(document.getElementById('pick'), document.getElementById('pick-again'), { fresh: share.fresh, readOnly: share.readOnly, status });
    share.handle = picked.handle;
    share.name = picked.remembered ? `${picked.handle.name} (remembered; #share=pick:new picks another)` : picked.handle.name;
  }
  // "Files": the shared directory's files, to add and download (check mode: download only).
  const askReplace = (question) => askExisting(document.getElementById('files-ask'), question);
  shareFiles = share && new ShareFiles(share, { status, ask: askReplace, readOnly: check ? 'not in check mode (the guest\'s files must be the recording\'s)' :
    share.kind === 'pick' && share.readOnly ? 'it is shared read-only, and the browser lets the page read it only' : false });
  const noShare = remembered?.refused ? `no shared folder: ${remembered.refused}` :
    bare ? 'no shared folder: a bare program has none' :
    check ? 'no shared folder: check mode has one only with #share= in the URL' :
    vm?.noShare && !shareAsked ? 'no shared folder: this machine was opened from a file, and has one only if you give it one (Settings, Shared folder)' :
    snapshot && shareFallback === null ? `no shared folder: snapshot ${snapshot.id} was taken without one` :
    shareFallback === null || new URLSearchParams(location.hash.slice(1)).get('share') === 'off' ? 'no shared folder (#share=off)' :
    'no shared folder: this browser keeps no files for the page (OPFS)';
  // The machine's further ones, directories of that one (shares.js): not for what somebody else's
  // snapshot brings into the visitor's own machine, nor for a snapshot of a machine that ran without them
  // (that one's next snapshot).
  const taken = snapshot?.devices?.shares;
  const leftOut = foreign && ownerOf([from]) !== vm?.owner && /^https?:\/\//.test(from) ? `the snapshot is from another site (${from})` :
    taken === null || (taken === undefined && !link.foreign && snapshot?.devices?.share === `opfs:${ownDir}`) ? 'the machine ran without them when the snapshot was taken (its next start from the start page has them)' : '';
  const more = moreShares = new MoreShares({ vm, main: shareFiles, status, ask: askReplace, log: (level, text) => logEvent('share', level, text),
    off: !share ? noShare.replace(/^no shared folder/, 'they are directories of the first one, and there is none') :
      check ? 'check mode has the first one only' :
      new URLSearchParams(location.hash.slice(1)).get('shares') === 'off' ? 'this start is without them (#shares=off in the URL)' :
      !vm || vm.unsaved ? 'this browser keeps no machine to have them' : leftOut,
    running: () => workers.length > 0,
    busy: () => (snapshots.busy ? 'a snapshot is being taken: try again in a moment' : workers.length > 0 && readies < nCpus ? 'the machine is still starting' : ''),
    post: (message) => workers[0].postMessage(message) });
  await more.load();
  files = filesPanel(document.getElementById('files'), document.getElementById('files-pick'), shareFiles, noShare, more);
  document.getElementById('files-button').onclick = files.toggle;
  window.vmShare = shareFiles; // (tests)
  window.vmShares = more; // (tests)
  // vmConnect(port, { from }): a TCP connection into the guest (inbound.js).
  window.vmConnect = (port, options) => {
    if (!network) throw new Error('the machine has no network');
    return inbound.connect(port, options);
  };
  const { pages, enginePages, windowPages } = layout(ramPages, check, nCpus, network !== null, share !== null, screen !== null,
    kinds.gl, kinds.venus, !!screen?.large);
  if (pages > MAX_PAGES[mem]) throw new Error(`${ramMiB} MiB of RAM don't fit into the engine${mem} memory${check ? ' in check mode' : ''}`);
  // The memory's maximum is what the machine needs (the engine never grows it): Safari reserves
  // the whole maximum up front, and fails on a phone for the build's 4 or 16 GiB. A new one for
  // every start of the machine (a reboot too: fresh, so the kernel's loader needn't zero the RAM).
  const newMemory = () => {
    try {
      return new WebAssembly.Memory(memoryDescriptor(mem, pages, pages));
    } catch (e) {
      if (!(e instanceof RangeError)) throw e;
      const less = ramMiB > 256 ? 256 : Math.max(16, ramMiB >> 1);
      throw new Error(`the browser couldn't give the page ${Math.ceil(pages / 16)} MiB of memory (${ramMiB} MiB of guest RAM and the engine's own): ` +
        `try less RAM, e.g. ?ram=${less} in the URL (${e.message})`);
    }
  };
  let memory = newMemory();
  const engineBytes = await fetchRetry(`engine${mem}.wasm`, { patience: BOOT_PATIENCE_MS, read: readProgress((p) => downloading(`engine${mem}.wasm`, p)) });
  const [module, engineHash] = await Promise.all([WebAssembly.compile(engineBytes), sha256(engineBytes).then(hex)]);
  const engine = { hash: engineHash, state: engineState(module) };
  // (Check mode's: by the same build only, so that a replay is of the recorded run.)
  const resumes = (m) => !m.disksOnly && (m.engine === engineHash || (!m.check && readsMachine(engine, m)));
  const hasDisks = (m) => !m.check && m.disks.length > 0 && (!vm || fitsDisks(vm, m));
  if (snapshot && !resumes(snapshot)) {
    if (hasDisks(snapshot)) offerDisks(snapshot);
    throw new Error(`snapshot ${snapshot.id} is of another engine build${check ? '' : ' that saves the machine another way (the page was updated since)'}`);
  }
  const options = { module, memory, mem, nCpus, bare: absolute(bare), kernel: absolute(kernel), initrd: absolute(initrd),
    append, extra: image?.extra ?? null, entry: params.get('entry'), seed, enginePages, ramPages, jit, threshold, check,
    timeOrigin: performance.timeOrigin, rtc, image, place, overlay, imageId, resume: snapshot, restore: restored, replay, container, cd: cdStart(), cacheBytes: cacheMiB * 1048576, kept: [], prefetch,
    network: network && { resolver: network.resolver, resolverPort: network.resolverPort, ipv6: network.ipv6, credit: network.mode === 'fetch',
      taken: network.mode !== 'fetch', mac: (!check && vm?.mac) || null }, fetchCa,
    shared: share && { kind: share.kind, dir: share.dir, handle: share.handle, tag: share.tag, readOnly: share.readOnly },
    screen: screen && { width: screen.width, height: screen.height, large: screen.large, virgl: kinds.gl, venus: kinds.venus, windowPages },
    // (A machine from a snapshot of before there was a sound card goes on without; its next boot has one.)
    sound: !check && !bare && (!snapshot || !!snapshot.devices?.sound),
    sizes };

  // The machine's CD drives (not in check mode, whose recording has no such changes).
  if (vm && image && !oci && !check) {
    cdDrives = new CdDrives({ image, vm, from: vm.owner ?? '', running: () => workers.length > 0,
      busy: () => (snapshots.busy ? 'a snapshot is being taken: try again in a moment' : workers.length > 0 && readies < nCpus ? 'the machine is still starting' : ''),
      post: (message) => workers[0].postMessage(message), log: (level, text) => logEvent('machine', level, text),
      changed: () => {
        vm = cdDrives.vm;
        image.drives = Math.max(image.drives, cdDrives.count);
        options.cd = cdStart();
        if (fromCd && !image.disks.some((d) => d.readOnly && d.name === fromCd)) fromCd = null;
      } });
    const button = document.getElementById('cd-button');
    button.hidden = false;
    button.onclick = () => cdDrives.open();
    window.vmCds = cdDrives; // (tests)
  }

  // Progress by vCPU, and the PL011 output in order: the vCPUs take it in turns.
  const freshCpus = () => Array.from({ length: nCpus }, () => ({ insns: 0, ms: 0, idleMs: 0, idles: 0, wallMs: 0 }));
  let cpus = freshCpus();
  let uartAt = 0;
  const uartPending = new Map();
  // Check mode: the output's length after each chunk, and the instruction count it was printed at.
  const marks = { ends: [], insns: [] };
  window.vmInsnsAt = (i) => {
    let lo = 0;
    let hi = marks.ends.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (marks.ends[mid] > i) hi = mid;
      else lo = mid + 1;
    }
    return marks.insns[lo] ?? null;
  };
  const uart = (bytes, at, insns) => {
    uartPending.set(at, { bytes, insns });
    for (let next; (next = uartPending.get(uartAt)); uartAt += next.bytes.length) {
      uartPending.delete(uartAt);
      const from = output.length;
      output += decoder.decode(next.bytes, { stream: true });
      if (window.vmLive) window.vmLive.output = output;
      term.write(next.bytes);
      if (check) {
        marks.ends.push(output.length);
        marks.insns.push(next.insns);
      }
      if (replayOutput && !finishing && replayOutput.add(output, from, next.insns)) {
        // Not the recorded run any more: stop here, where it shows.
        const message = `replay: ${describeDiff(replayOutput.diff)}`;
        status(message, true);
        live();
        finishing = true;
        finish({ error: message, replayDiff: replayOutput.diff });
        return;
      }
    }
  };
  let shown = 0;
  let disk = null; // vCPU 0's disk counters (disk.js)
  let shared = null; // vCPU 0's shared directory counters (share.js)
  let display = null; // the canvas (display.js Display), and the engine's counters
  let displayEngine = null;
  // The network: the WebSocket's state (net.js WispSocket) and the engine's counters.
  net = network && { socket: { state: 'connecting' }, engine: null };
  const warnings = [...gpuWarnings];
  let readies = 0; // workers that have started
  // Check mode: the inputs from outside as the guest got them (replay.js), and the replay's state.
  const inputLog = [];
  let inputs = null;
  window.vmInputLog = () => encodeLog(inputLog, { ...(fetchCa ? { fetchCa } : {}), ...(pulled ? { oci: { name: pulled.name, digest: pulled.digest } } : {}),
    ...(snapshot ? { resumed: snapshot.id } : {}), output, outputAt: marks.ends.map((end, i) => [end, marks.insns[i]]) });
  // How the replay compares with the recording (replay.js OutputCompare).
  const replayState = () => replayOutput && { recorded: replayOutput.recorded?.length ?? null, compared: replayOutput.checked,
    complete: replayOutput.complete, diff: replayOutput.diff };
  const live = () => {
    const c = cpus[0];
    window.vmLive = { output, insns: c.insns, ms: c.ms, wallMs: c.wallMs, idleMs: c.idleMs, idles: c.idles,
      mips: totalMips(cpus), cpus, disk, net, netWait, share: shared, display: display && { ...display.stats(), engine: displayEngine },
      warnings, inputs: check ? { logged: inputLog.length, ...inputs } : null, replay: replayState() };
    window.vmReplay = replayState();
  };

  // The chunks of the disk the guest read so far, in order: boot-chunks.json's text (build/site.sh
  // records it at the prompt), or 'null' without a disk.
  const bootChunks = [];
  window.vmBootChunks = () => new Promise((resolve) => {
    bootChunks.push(resolve);
    workers[0].postMessage({ type: 'boot-chunks' });
  });

  // Snapshots: every worker pauses between slices, vCPU 0's saves the machine, all go on.
  // `stopped`: the machine stopped before that.
  const snapshots = { busy: false, paused: null, done: null, stopped: () => {} };
  let clockMs = 0; // resuming: how long ago the snapshot was taken (the guest's clock catches up, unless ?catchup=0)
  // What a snapshot taken now says of itself (snapinfo.js): the next default name unless it has one, and what
  // the display shows, or the terminal's last lines. (A picture is no reason for a snapshot to fail or wait.)
  const aboutNow = async ({ name = '', note = '', auto, suspended, periodic }) => {
    const all = await listSnapshots(imageHex, place.snapshots);
    const about = { name: name || (auto || suspended || periodic ? '' : nextName(all)), note, parents: known(at, all), source };
    if (!display) return cleaned({ ...about, text: workers.length > 0 ? linesOf(activeTerm()) : '' });
    const picture = Promise.resolve(display.capture()).then((image) => image && pictureFrom(image));
    const shown = await Promise.race([picture, wait(1000)]).catch((e) => console.info(`snapshot: no picture (${e.message})`));
    return cleaned({ ...about, ...(shown ? { picture: shown } : { text: linesOf(activeTerm()) }) });
  };
  // The automatic snapshots (below, autosnap.js), and what tells whether the machine did anything since the last.
  const facts = () => ({ writes: (disk?.overlay?.slotWrites ?? 0) + (disk?.overlay?.cleared ?? 0), output: output.length, cpus: cpus.map(({ wallMs, idleMs }) => ({ wallMs, idleMs })) });
  const schedule = new Schedule();
  let taking = Promise.resolve(); // the one being taken, if any
  // The machine is off (in this page), and its disks' overlays are in OPFS: a snapshot of them alone.
  let savedOff = null; // the id of the one taken since it's off
  const canSaveDisks = () => powerState === 'off' && workers.length === 0 && image?.disks.length > 0 && overlay && !check && !window.vmNotSaved;
  // A snapshot of the machine, or of its disks if it's off. `extra`: name, note, and what else its meta.json has.
  const takeSnapshot = async (extra = {}) => {
    if (!extra.periodic) await taking;
    if (canSaveDisks() && !snapshots.busy) {
      snapshots.busy = true;
      const t0 = performance.now();
      try {
        const meta = { id: newId(), created: Date.now(), imageId: imageHex, image: pulled?.name ?? imageUrl ?? ownFile?.name ?? vm?.name, search: location.search, ...(await aboutNow(extra)), devices: { disks: image.disks.length } };
        const done = await saveDisks({ disks: image.disks, place, meta });
        savedOff = done.id;
        await stateFrom(done);
        return { ...done, ms: performance.now() - t0, pausedMs: 0 };
      } finally {
        snapshots.busy = false;
      }
    }
    if (finishing || workers.length === 0) throw new Error('the machine isn\'t running');
    if (readies < nCpus) throw new Error('the machine is still starting');
    if (snapshots.busy) throw new Error('a snapshot is being taken');
    if (full.open) throw new Error('the browser\'s storage is full');
    snapshots.busy = true;
    let t0 = performance.now();
    const stopped = new Promise((_, reject) => (snapshots.stopped = () => reject(new Error('the machine stopped meanwhile'))));
    stopped.catch(() => {});
    try {
      await Promise.race([stopped, more.changing]);
      // (Before the vCPUs pause: they don't wait for it.)
      const { name, note, ...marks } = extra;
      const about = await Promise.race([stopped, aboutNow(extra)]);
      t0 = performance.now();
      await Promise.race([stopped, new Promise((resolve) => {
        const paused = new Set();
        snapshots.paused = (cpu) => {
          paused.add(cpu);
          if (paused.size === nCpus) resolve();
        };
        for (const w of workers) w.postMessage({ type: 'pause' });
      })]);
      const pausedAt = performance.now();
      const pauseMs = pausedAt - t0;
      // The vCPUs go on once the state is saved (its data copied aside), before it's all written.
      let pausedMs = null;
      const release = () => {
        if (pausedMs !== null) return;
        pausedMs = performance.now() - t0;
        // (Its sound goes on where it was: worker.js catchUp. Not twice for a pause that ended meanwhile.)
        if ((sound.state === RUNNING || mic.state === RUNNING) && pauses.reasons.length === 0) holdClock(performance.now() - Math.max(pausedAt, heldAt));
        for (const w of workers) w.postMessage({ type: 'resume' });
      };
      // clockOrigin: the host's time when the guest's clock was zero (caught up or not yet), so a
      // resume knows how long ago the snapshot was taken.
      const meta = { id: newId(), created: Date.now(), imageId: imageHex, image: pulled?.name ?? imageUrl ?? kernel ?? bare ?? ownFile?.name ?? vm?.name, search: location.search,
        engine: engineHash, mem, smp: nCpus, ram: ramMiB, clockOrigin: options.timeOrigin - clockMs, ...(check ? { check: true } : {}), ...marks, ...about,
        devices: { disks: image?.disks.length ?? 0, net: network !== null, share: share?.name ?? null, shares: more.about(), display: screen && { width: screen.width, height: screen.height, ...(screen.large ? { large: true } : {}) }, sound: options.sound } };
      try {
        const done = await Promise.race([stopped, new Promise((resolve, reject) => {
          snapshots.done = { resolve, reject, saved: release };
          workers[0].postMessage({ type: 'snapshot', meta });
        })]);
        schedule.mark(facts());
        // (The first two are the machine's state itself, and go once it ran on. An automatic one is beside its way.)
        if (!marks.auto && !marks.suspended && !marks.periodic) await stateFrom(meta);
        return { ...done, pauseMs, pausedMs, ms: performance.now() - t0 };
      } finally {
        release();
      }
    } finally {
      snapshots.paused = null;
      snapshots.done = null;
      snapshots.busy = false;
    }
  };
  // This page resuming snapshot `id`, in check mode if it was taken in it (`inCheck`; default: as
  // this page runs).
  const resumeUrl = (id, inCheck = check) => {
    const search = new URLSearchParams(location.search);
    search.set('resume', id);
    search.delete('restore');
    if (inCheck) search.set('check', '1');
    else search.delete('check');
    search.delete('replay');
    return `${location.pathname}?${search}${location.hash}`;
  };
  const metaOf = async (id) => {
    const m = (await listSnapshots(imageHex, place.snapshots)).find((s) => s.id === id);
    if (!m) throw new Error(`no snapshot ${id} of this machine`);
    return m;
  };
  // Nothing is lost by it from a suspended machine, or one without disks that is off.
  mayGoBack = async (m) => {
    if (powerState === 'suspended' || (workers.length === 0 && !(image?.disks.length > 0 && overlay))) return true;
    if (powerState === 'off' && savedOff && (await listSnapshots(imageHex, place.snapshots)).some((s) => s.id === savedOff)) return true;
    return askBack(m, workers.length > 0 || canSaveDisks() ? async () => {
      const taken = await takeSnapshot();
      logEvent('snapshot', 'info', `snapshot ${taken.id} taken, before going back to ${m.id}`);
    } : null);
  };
  const exportBlob = async (id) => snapshotBlob(await metaOf(id), place);
  const dropSnapshot = (id) => removeSnapshot(id, place.snapshots);
  const exportName = (id) => `wasm-vm-${id}.snapshot`;
  // Saves the export file of snapshot `id`: written to `handle` (a FileSystemFileHandle, from the
  // save picker) as it's made, else a download.
  const download = async (id, handle = null) => {
    const t0 = performance.now();
    if (handle) {
      const m = await metaOf(id);
      const w = await handle.createWritable();
      try {
        const bytes = await exportSnapshot(m, place, (piece) => w.write(piece));
        await w.close();
        return { bytes, ms: performance.now() - t0, name: handle.name, streamed: true };
      } catch (e) {
        await w.abort().catch(() => {});
        throw e;
      }
    }
    const blob = await exportBlob(id);
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = exportName(id);
    document.body.append(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
    return { bytes: blob.size, ms: performance.now() - t0, name: a.download, streamed: false };
  };
  // The file to export snapshot `id` to: the save picker's (null: there's none here, export as a
  // download; undefined: the user cancelled).
  const pickExport = async (id) => {
    if (typeof window.showSaveFilePicker !== 'function') return null;
    try {
      return await window.showSaveFilePicker({ suggestedName: exportName(id), types: [{ description: 'wasm-vm snapshot', accept: { 'application/octet-stream': ['.snapshot'] } }] });
    } catch (e) {
      if (e?.name === 'AbortError') return undefined;
      return null;
    }
  };
  window.vmSnapshot = {
    take: takeSnapshot,
    list: () => listSnapshots(imageHex, place.snapshots),
    remove: dropSnapshot,
    label: (id, about) => labelSnapshot(id, about, place.snapshots),
    resumeUrl,
    exportBlob,
    download,
    import: (blob, name) => window.vmImport(blob, name),
  };
  const panel = document.getElementById('snapshots');
  // `edit`: the snapshot whose name to ask for.
  const showSnapshots = async (edit = null) => {
    const list = await listSnapshots(imageHex, place.snapshots);
    const record = vm && !vm.unsaved ? await readVm(vm.id).catch(() => null) : null;
    panel.classList.remove('offer');
    // (The other engine's snapshots: the page that resumes one finds out.)
    const stuck = (m) => String(m.mem) === String(mem) && !resumes(m);
    const buttons = (m) => [
      ...(m.disksOnly ? [] : [{ text: 'Resume', disabled: stuck(m), run: () => goBack(m, resumeUrl(m.id, m.check)),
        title: stuck(m) ? 'It is of another engine build that saves the machine another way (the page was updated since)' : '' }]),
      ...(hasDisks(m) ? [{ text: 'Restore disk only', title: 'Put only the disk back to this snapshot, and boot', run: () => goBack(m, bootHere(m.id)) }] : []),
      { text: 'Export', title: 'Save it as one file, to import into another browser', run: () => exportOne(m) },
    ];
    showSnapshotList(panel, list, { at: saved ? [saved, ...at] : at, buttons, edit,
      head: record && !check ? schedulePicker(record, aboutSchedule(record, list), (autoSnapshots) => updateVm(vm.id, (v) => ({ ...v, autoSnapshots }))
        .catch((e) => status(`automatic snapshots: ${e.message}`, true))) : null, label: (m, about) => labelSnapshot(m.id, about, place.snapshots), changed: () => showSnapshots(), remove: async (m) => {
      await dropSnapshot(m.id);
      logEvent('snapshot', 'info', `deleted snapshot ${m.id}`);
    } });
  };
  const exporting = new Set(); // their ids
  const exportOne = async (m) => {
    const handle = await pickExport(m.id);
    if (handle === undefined) {
      status(`exporting snapshot ${m.id}: cancelled`);
      return;
    }
    status(`exporting snapshot ${m.id}`);
    exporting.add(m.id);
    try {
      const d = await download(m.id, handle);
      status(`exported snapshot ${m.id}: ${d.name}, ${mb(d.bytes)} MB in ${Math.round(d.ms)} ms`);
      logEvent('snapshot', 'info', `exported snapshot ${m.id}: ${d.name}, ${mb(d.bytes)} MB`);
    } catch (e) {
      status(`exporting snapshot ${m.id}: ${e.message}`, true);
      logEvent('snapshot', 'error', `exporting snapshot ${m.id}: ${e.message}`);
    } finally {
      exporting.delete(m.id);
    }
  };
  // "Save log": the input log (with the output so far) as a file, for "Replay log".
  if (check) {
    const save = document.getElementById('save-log');
    save.hidden = false;
    save.onclick = () => {
      const log = window.vmInputLog();
      const blob = new Blob([JSON.stringify(log)], { type: 'application/json' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = `wasm-vm-input-log-${new Date().toISOString().replace(/[:.]/g, '-')}.json`;
      document.body.append(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
      status(`saved the input log: ${a.download}, ${log.entries.length} inputs, ${output.length.toLocaleString()} characters of output, ` +
        `${mb(blob.size)} MB`, false, 10_000);
    };
  }
  // The automatic snapshots (autosnap.js), as the machine's record says at each look: the start page changes it too.
  // `look()`, for the tests: at once, and every `ms` if that's given.
  const aboutSchedule = (record, list) => [pauseText(list, ramMiB * 2 ** 20, copyBudget()),
    scheduleOf(record) && schedule.why ? `None now: ${schedule.why}.` : ''].filter((x) => x).join(' ');
  const cantTake = () => (window.vmNotSaved ? 'this tab\'s disk writes aren\'t kept' : screen && screen.gpu !== '2d' ? 'a 3D renderer\'s state can\'t be saved' :
    powerState !== 'on' || readies < nCpus || hiddenPaused || finishing || saved ? 'the machine isn\'t running' : full.open ? 'the browser\'s storage is full' : snapshots.busy ? 'a snapshot is being taken' : '');
  const lookAtSchedule = async (ms = null) => {
    const own = scheduleOf(await readVm(vm.id));
    const s = own && ms ? { ...own, ms } : own;
    const list = s ? await listSnapshots(imageHex, place.snapshots) : [];
    schedule.last = Math.max(schedule.last, lastOf(list));
    const e = s ? await navigator.storage?.estimate?.().catch(() => null) : null;
    const before = schedule.why;
    const why = schedule.look(s, { facts: facts(), blocked: cantTake(), free: e?.quota > 0 ? e.quota - e.usage : null, needs: roomFor(list, ramMiB * 2 ** 20) });
    if (/storage|busy/.test(why) && why !== before) logEvent('snapshot', /storage/.test(why) ? 'warn' : 'info', `no automatic snapshot for now: ${why}`);
    if (why) return { why };
    let done;
    try {
      const run = takeSnapshot({ periodic: true });
      taking = run.catch(() => {});
      const m = await run;
      schedule.taken(m.created);
      logEvent('snapshot', 'info', `automatic snapshot ${m.id} taken: ${mb(m.bytes)} MB in ${Math.round(m.ms)} ms (the machine paused ${Math.round(m.pausedMs)} ms)`);
      done = { id: m.id, pausedMs: m.pausedMs };
      // (Only now: until then the older ones were all there was. And not one that is being named or exported.)
      const busy = [...exporting, ...[...panel.querySelectorAll('.snap-item:has(form)')].map((x) => x.dataset.id)];
      for (const old of surplus(await listSnapshots(imageHex, place.snapshots), s.keep, busy)) await removeAutomatic(old.id, place.snapshots);
    } catch (e) {
      if (!done) schedule.failed(s, e.message);
      logEvent('snapshot', 'warn', `${done ? 'deleting an older automatic snapshot' : 'no automatic snapshot'}: ${e.message}`);
      done ??= { why: e.message };
    }
    if (!panel.hidden && !panel.contains(document.activeElement) && !panel.querySelector('form')) showSnapshots();
    return done;
  };
  document.getElementById('snaps').onclick = () => {
    panel.hidden = !panel.hidden;
    if (!panel.hidden) showSnapshots();
  };
  document.getElementById('snap').onclick = async () => {
    lookForSpace();
    status('taking a snapshot');
    try {
      const m = await takeSnapshot();
      status(m.disksOnly ? `snapshot ${m.id} of the disk, the machine is off` :
        `snapshot ${m.id}: ${mb(m.bytes)} MB (${mb(m.rawBytes)} MB uncompressed) in ${Math.round(m.ms)} ms`);
      logEvent('snapshot', 'info', m.disksOnly ? `snapshot ${m.id} taken: the disk only, the machine is off` :
        `snapshot ${m.id} taken: ${mb(m.bytes)} MB in ${Math.round(m.ms)} ms (the machine paused ${Math.round(m.pausedMs)} ms)`);
      toast('ok', 'Snapshot taken', `${titleOf(m)}, ${m.disksOnly ? 'the disk only: the machine is off' : `${mb(m.bytes)} MB`}. Snapshots lists it`, [['Name and note', () => {
        panel.hidden = false;
        showSnapshots(m.id);
      }]], 10_000);
      if (!panel.hidden) showSnapshots();
    } catch (e) {
      status(`snapshot: ${e.message}`, true);
      logEvent('snapshot', 'error', `snapshot: ${e.message}`);
    }
  };
  // The disks' writes made durable when the page goes away (the browser ends the workers with it) or out
  // of sight.
  addEventListener('pagehide', lastFlush);
  document.addEventListener('visibilitychange', () => document.visibilityState === 'hidden' && workers[0]?.postMessage({ type: 'flush' }));
  // `saved`: the id of the snapshot that is the machine's state, automatic or `suspended`, which goes
  // once the machine ran on from it for RAN_ON_MS (a page that closes or fails before resumes it
  // again), stopped, or is paused again: then the record says that the VM ran, so a state from before is
  // never resumed over newer disk writes. (Not where they're in memory only: the VM didn't run on.)
  let saved = snapshot && overlay && !check && (snapshot.auto || snapshot.id === suspended?.id) ? snapshot.id : null;
  let stateSaved = null; // `saved`, if this page suspended the machine
  let ranTimer = null;
  const ranOn = () => {
    clearTimeout(ranTimer);
    ranTimer = null;
    const at = Date.now();
    const gone = window.vmNotSaved ? [] : leftovers.splice(0);
    if (saved) {
      gone.push(saved);
      saved = null;
      try {
        sessionStorage.removeItem(AUTO_SNAPSHOT_KEY);
      } catch {}
    }
    const noted = vm && !vm.unsaved && !check && !window.vmNotSaved ? updateVm(vm.id, (v) => ({ ...v, lastRun: Math.max(v.lastRun ?? 0, at), ...(ownDisplay ? { display: ownDisplay } : {}) })) : Promise.resolve();
    noted.catch((e) => console.warn(`vms: ${e.message}`)).then(() => {
      for (const id of gone) dropSnapshot(id).catch((e) => console.warn(`deleting the snapshot ${id}: ${e.message}`));
    });
  };
  const goesOn = () => {
    clearTimeout(ranTimer);
    ranTimer = saved && readies === nCpus ? setTimeout(ranOn, RAN_ON_MS) : null;
  };
  // Out of sight the vCPUs pause (unless ?background=run), and after AUTO_SNAPSHOT_MS the machine
  // is saved in case the browser discards the tab (sessionStorage names the snapshot for the page
  // loaded again).
  const background = params.get('background') === 'run';
  let hiddenPaused = false;
  let autoTimer = null;
  const saveForDiscard = async () => {
    autoTimer = null;
    if (!hiddenPaused || saved || check || finishing || !['on', 'paused'].includes(powerState) || (screen && screen.gpu !== '2d')) return;
    try {
      const m = await takeSnapshot({ auto: true });
      if (!hiddenPaused) {
        // Shown again meanwhile: the machine went on from it.
        dropSnapshot(m.id).catch(() => {});
        return;
      }
      saved = m.id;
      sessionStorage.setItem(AUTO_SNAPSHOT_KEY, JSON.stringify({ id: m.id, href: location.href }));
      logEvent('snapshot', 'info', `hidden: automatic snapshot ${m.id}, resumed if the browser discards the tab`);
      console.info(`hidden: automatic snapshot ${m.id} (${mb(m.bytes)} MB in ${Math.round(m.ms)} ms), resumed if the browser discards the tab`);
    } catch (e) {
      console.info(`hidden: no automatic snapshot (${e.message})`);
    }
  };
  // The guest's clock after `ms` paused: it goes on from where it paused, and catches up in steps, at
  // its quiet moments, as after a resume (worker.js catchUp; the steps made, times 2, odd while a worker
  // makes one: so is this). Check mode's clock follows the instructions.
  let heldAt = 0;
  const holdClock = (ms) => {
    heldAt = performance.now();
    const jump = options.clockJump;
    if (!jump || !(ms > 0)) return;
    const f = new Float64Array(jump, 0, 3);
    const steps = new Int32Array(jump, 8 * (3 + nCpus), 1);
    let made;
    do made = Atomics.load(steps, 0) & ~1; while (Atomics.compareExchange(steps, 0, made, made + 1) !== made);
    f[0] -= ms;
    f[2] = performance.timeOrigin + performance.now();
    Atomics.store(steps, 0, made + 2);
  };
  const pauses = new Pauses({
    running: () => readies === nCpus,
    send: (type, reason) => {
      for (const w of workers) w.postMessage({ type, reason });
    },
    // (What the machine did since it went on is missing in the saved state.)
    paused: () => {
      if (ranTimer !== null) ranOn();
      mic.pausing();
    },
    goesOn: (ms) => {
      holdClock(ms);
      mic.goesOn();
      goesOn();
      agent.goesOn();
    },
  });
  agent.paused = () => pauses.reasons.length > 0;
  // The browser's storage is full (space.js), or runs low.
  const full = fullCard(document.getElementById('full'), {
    retry: () => workers[0]?.postMessage({ type: 'disk-retry', giveUp: false }),
    giveUp: () => workers[0]?.postMessage({ type: 'disk-retry', giveUp: true }),
    powerOff: () => halt('poweroff'),
    open: (name) => {
      if (document.getElementById(name === 'snaps' ? 'snapshots' : name).hidden) document.getElementById(name === 'snaps' ? 'snaps' : 'storage-button').click();
    },
  });
  const lookForSpace = watchSpace(() => disk?.overlay?.persistent && !full.open, (text) => {
    logEvent('disk', 'warn', `the browser's storage is almost full: ${text}`);
    toast('warn', 'The browser\'s storage is almost full', text, [], 12_000);
  });
  let diskErrorAt = -Infinity;
  const followVisibility = () => {
    const hide = document.visibilityState === 'hidden' && !background;
    if (hide === hiddenPaused || finishing) return;
    hiddenPaused = hide;
    if (hide) {
      window.vmHidden = { paused: true, at: Date.now() };
      pauses.set('hidden', true);
    } else {
      // pausedMs: how long the vCPUs were paused; caughtUp: once the guest's clock caught up, how
      // long after this (afterMs) and its last step (lastMs).
      window.vmHidden = { paused: false, at: Date.now(), pausedMs: 0, caughtUp: null };
      window.vmHidden.pausedMs = pauses.set('hidden', false);
    }
    clearTimeout(autoTimer);
    autoTimer = hide ? setTimeout(saveForDiscard, AUTO_SNAPSHOT_MS) : null;
  };
  document.addEventListener('visibilitychange', followVisibility);
  const replayStatus = () => {
    if (!replayOutput || replayOutput.recorded === null) return '';
    return replayOutput.complete ? `, the recorded output (${replayOutput.recorded.length.toLocaleString()} characters) all the same` :
      `, the output the same so far (${replayOutput.checked.toLocaleString()} of ${replayOutput.recorded.length.toLocaleString()} characters)`;
  };
  const netStatus = () => {
    if (!net) return network ? '' : ' · no network (Settings)';
    if (replay) return ' · net: from the input log';
    const s = net.socket;
    if (s.protocol === 'fetch') {
      if (s.summary) return ` · net: ${s.summary.text}`;
      const f = s.fetch ?? {};
      return ` · net: fetch${network.proxy ? ` (CORS proxy ${network.proxy.host})` : ''}, ${f.requests ?? 0} requests${f.failed ? `, ${f.failed} failed (502)` : ''}` +
        `${f.websockets ? `, ${f.websockets} WebSocket${f.websockets === 1 ? '' : 's'}` : ''}` +
        `${f.refused ? `, ${f.refused} refused` : ''}, ${((f.down ?? 0) / 1e6).toFixed(1)} MB in, ${((f.up ?? 0) / 1e6).toFixed(1)} MB out` +
        `${f.failed && f.last_error ? ` · last failure: ${f.last_error.slice(0, 120)}` : ''}`;
    }
    if (s.protocol === 'tailscale') {
      const c = s.counters ?? {};
      return ` · net: tailscale: ${(s.summary?.text ?? '').slice(0, 240)}` +
        `${s.state === 'open' ? `, ${c.tcp ?? 0} TCP, ${c.udp ?? 0} UDP, ${((c.bytesDown ?? 0) / 1e6).toFixed(1)} MB in, ` +
          `${((c.bytesUp ?? 0) / 1e6).toFixed(1)} MB out` : ''}`;
    }
    if (s.state !== 'open') return ` · net: ${wispSummary(s).text}`;
    const e = net.engine;
    return ` · net: wisp ${s.protocol ? 'v2' : 'v1'}${e ? `, ${e.tcp} TCP, ${e.udp} UDP, ${(e.down / 1e6).toFixed(1)} MB in, ` +
      `${(e.up / 1e6).toFixed(1)} MB out` : ''}`;
  };
  // Ends the run once the output is complete: another vCPU may not have posted what it took
  // before the stopping vCPU's last output yet (give it a second).
  let finishing = false;
  // (The first look can see all of the above.)
  if (vm && overlay && !vm.unsaved && !check) {
    let timer = null;
    let looking = Promise.resolve();
    const look = (ms = null) => {
      clearTimeout(timer);
      looking = looking.then(() => lookAtSchedule(ms)).catch((e) => ({ why: e.message })).finally(() => {
        clearTimeout(timer);
        timer = setTimeout(look, lookAfter(ms ?? Infinity), ms);
      });
      return looking;
    };
    look();
    window.vmAutoSnapshots = { look };
  }
  const settle = (result, then = finish, deadline = performance.now() + 1000) => {
    finishing = true;
    snapshots.stopped();
    full.close();
    pauses.stopped();
    clearTimeout(ranTimer);
    ranTimer = null;
    if (uartPending.size > 0 && performance.now() < deadline) {
      setTimeout(() => settle(result, then, deadline), 10);
      return;
    }
    // A gap that never filled: show what came after it anyway.
    for (const at of [...uartPending.keys()].sort((x, y) => x - y)) {
      output += decoder.decode(uartPending.get(at).bytes, { stream: true });
      term.write(uartPending.get(at).bytes);
    }
    uartPending.clear();
    then({ ...result, output });
  };
  let powerPressed = null; // pressPowerButton's, below
  const onmessage = ({ data }) => {
    if (finishing && data.type !== 'uart') return;
    switch (data.type) {
      case 'power-button':
        powerPressed?.(data.taken);
        break;
      case 'uart':
        uart(data.bytes, data.at, data.insns);
        break;
      case 'console':
        if (data.port === clipboardPort) guestClipboard.output(data.bytes);
        else if (data.port === agentPort) agent.output(data.bytes);
        else terms.output(data.port, data.bytes);
        break;
      case 'agent-port':
        agent.opened(data.open);
        break;
      case 'download':
        downloading(data.url, data);
        break;
      case 'unpacking':
        status(`unpacking ${kernel}`);
        break;
      case 'booting':
        status(`booting ${kernel} (unpacked in ${Math.round(data.loadMs)} ms)`);
        logEvent('boot', 'info', `booting ${kernel}`);
        break;
      case 'cd-done':
        cdDrives?.done(data);
        break;
      case 'cd-ejected':
        cdDrives?.ejected(data.id);
        break;
      case 'cd-skipped':
        logEvent('boot', 'info', `not started from the CD/DVD image: ${data.why}`);
        break;
      case 'loaded':
        // The direct loader found and loaded the boot entry.
        window.vmLoaded = data;
        fromCd = data.cd;
        if (fromCd && source !== 'file') {
          // (It may have written to the machine's disks from now on.)
          source = 'file';
          if (vm && !vm.unsaved && overlay) updateVm(vm.id, (r) => ({ ...r, source })).catch((e) => console.warn(`vm: ${e.message}`));
        }
        status(`booting ${data.cd ? `${data.cd}: ` : ''}${data.what}: ${data.cmdline} (loaded in ${Math.round(data.ms)} ms, ` +
          `${data.rounds} rounds, ${(data.fetchedBytes / 1e6).toFixed(1)} MB fetched)`);
        logEvent('boot', 'info', `booting ${data.cd ? `${data.cd}: ` : ''}${data.what}`);
        break;
      case 'resumed':
        // behindMs: how far the guest's clock is behind now (what it hasn't caught up yet).
        window.vmResumed = { id: snapshot.id, ...data, clockMs, catchUp, caughtUp: null, auto: !!autoResumed,
          get behindMs() {
            return options.clockJump ? Math.max(clockMs - new Float64Array(options.clockJump, 0, 1)[0], 0) : clockMs;
          } };
        const why = autoResumed ? 'the browser discarded the hidden tab: ' : saved && snapshot.suspended ? 'the machine was suspended: ' : '';
        status(`${why}${prebuilt ? 'resumed the prebuilt boot snapshot, no boot ("Boot fresh" boots)' : `resumed snapshot ${snapshot.id}`} (${mb(data.bytes)} MB in ${Math.round(data.ms)} ms` +
          `${data.mergeMs ? `, its disk chunks imported in ${Math.round(data.mergeMs)} ms` : ''}` +
          `${clockMs < 1000 ? '' : catchUp ? `; the guest's clock catches up by ${duration(clockMs)}, the time it sat, while it is idle` :
            `; the guest's clock is ${duration(clockMs)} behind, the time it sat (without ?catchup=0 it catches up)`})`);
        logEvent('boot', 'info', `${why}resumed ${prebuilt ? 'the prebuilt boot snapshot' : `snapshot ${snapshot.id}`}`);
        more.resumed(data.changedShares);
        if (prebuilt) window.vmPrebuilt = { ...prebuilt.prebuilt, state: 'resumed', output: undefined };
        stateFrom(snapshot);
        wentBack();
        // The automatic snapshot it came from is still the machine's state, until it ran on.
        if (saved && snapshot.auto) {
          try {
            sessionStorage.setItem(AUTO_SNAPSHOT_KEY, JSON.stringify({ id: saved, href: location.href }));
          } catch {}
        }
        break;
      case 'disks-restored':
        stateFrom(restored);
        wentBack();
        window.vmRestored = { id: restored.id, ms: data.ms };
        logEvent('boot', 'info', `the disk restored to snapshot ${restored.id}`);
        break;
      case 'caught-up': {
        // (After a resume or a hidden pause, or both.)
        const caught = { ms: data.ms, afterMs: data.afterMs, steps: data.steps, lastMs: data.lastMs };
        if (window.vmResumed?.catchUp && clockMs > 0 && !window.vmResumed.caughtUp) {
          window.vmResumed.caughtUp = caught;
          agent.resumed();
        }
        if (window.vmHidden && !window.vmHidden.paused && !window.vmHidden.caughtUp) window.vmHidden.caughtUp = { afterMs: data.afterMs, lastMs: data.lastMs };
        break;
      }
      case 'warning':
        warnings.push(data.message);
        console.warn(data.message);
        status(data.message, true);
        if (data.memoryOnly) notSaved(data.message, 'Another tab may have this machine\'s disk: close it and reload this one to keep the writes.');
        break;
      case 'disk-full':
        if (!pauses.has('disk')) {
          pauses.set('disk', true);
          document.exitPointerLock?.();
          logEvent('disk', 'warn', `the browser's storage is full, the machine is paused: ${data.message}`);
          status('paused: the browser\'s storage is full', true);
        }
        full.show(data.message);
        break;
      case 'disk-room':
        full.close();
        pauses.set('disk', false);
        logEvent('disk', 'info', 'the machine goes on');
        activeTerm().focus();
        break;
      case 'disk-error': {
        // (An error in the log shows a notice: one a minute, however many requests fail.)
        const first = performance.now() - diskErrorAt > 60_000;
        if (first) diskErrorAt = performance.now();
        logEvent('disk', first ? 'error' : 'warn', `the guest got an I/O error: ${data.message}`);
        break;
      }
      case 'paused':
        if (data.reason === 'snapshot') snapshots.paused?.(data.cpu);
        break;
      case 'snapshot-saved':
        snapshots.done?.saved();
        break;
      case 'snapshot-done':
        snapshots.done?.resolve(data.meta);
        break;
      case 'snapshot-failed':
        snapshots.done?.reject(new Error(data.message));
        break;
      case 'share-done':
        more.done(data);
        break;
      case 'share-problems':
        more.failed(data.problems);
        break;
      case 'boot-chunks':
        for (const resolve of bootChunks.splice(0)) resolve(JSON.stringify(data.set));
        break;
      case 'ready':
        readies++;
        if (data.cpu === 0) cdDrives?.started(data.drives);
        if (readies === nCpus) {
          document.getElementById('snap').disabled = false;
          logEvent('boot', 'info', `the machine runs (${nCpus} vCPU${nCpus === 1 ? '' : 's'})`);
          setPower('on');
          if (!saved) ranOn();
          else if (pauses.reasons.length === 0) goesOn();
          if (boots === 1) rememberLast();
        }
        // vCPU 0 has set the machine up: start the others, and the network's WebSocket.
        if (data.cpu !== 0) break;
        workers[0].started = true;
        for (let cpu = 1; cpu < nCpus; cpu++) spawn(cpu);
        terms.ready(data.consoles ?? 0, sendInput);
        clipboardPort = data.clipboard ?? null;
        machineStartedAt = performance.now();
        window.vmDesktop = { up: false, ms: null, at: null, name: null };
        guestClipboard.ready(clipboardPort, sendInput);
        agentPort = data.agent ?? null;
        agent.start(agentPort, (message) => workers[0]?.postMessage(message));
        // (A clock that catches up is set after that, if it is still off: 'caught-up'.)
        if (window.vmResumed && boots === 1 && clockMs > 0 && !catchUp) agent.resumed();
        if (data.sound) {
          sound.attach(memory, data.sound.address);
          // (None from a snapshot of before the card could record; its next boot has it.)
          mic.attach(memory, data.sound.mic);
        }
        else if (options.sound) logEvent('sound', 'warn', 'this machine has no sound card: its other devices leave no room for one');
        options.sound = !!data.sound;
        if (data.display) {
          display = new Display({ memory, address: data.display.address, area: displayArea,
            canvas: document.getElementById('screen'), cursorCanvas: document.getElementById('cursor'),
            lockButton: document.getElementById('lock'), keyboardButton: document.getElementById('keyboard'),
            modifiers: takeModifiers, devices: data.display.devices, options: screen,
            post: sendInput,
            virgl: data.display.virgl && { ...data.display.virgl, ram: enginePages * 65536, ramBytes: ramPages * 65536,
              window: (enginePages + ramPages) * 65536, windowBytes: windowPages * 65536 } });
          window.vmDisplay = keyDisplay = display;
          display.clipboard = guestClipboard;
          keysButton.hidden = viewButton.hidden = false;
          document.getElementById('screen').focus();
        }
        // Replaying, the network's messages come from the log.
        if ((network?.mode === 'fetch' || network?.mode === 'tailscale') && !replay) wisp?.open();
        if (network?.mode === 'wisp' && !replay) {
          wisp = new WispSocket(network, {
            deliver: toGuestNet,
            onStatus: (s) => {
              net.socket = s;
              netBadge(wispSummary(s));
              live();
            },
          });
        }
        break;
      case 'sound':
        sound.changed(data.state);
        if (data.state > 0) mic.usable();
        mic.changed(data.recording);
        break;
      case 'inputs':
        inputLog.push(...data.entries);
        break;
      case 'net-wait':
        netWaitChanged('worker', data.wait);
        live();
        break;
      case 'net-send':
        wisp?.send(inbound.out(data.packets));
        break;
      case 'net-failed':
        wisp?.restart(network.mode === 'fetch' ? 'the fetch network broke the protocol' : network.mode === 'tailscale' ?
          'the Tailscale network broke the protocol' : 'the Wisp server broke the protocol');
        break;
      case 'net-credit':
        wisp?.credit?.(data.list);
        break;
      case 'net-taken':
        wisp?.taken?.(data.packets);
        break;
      case 'running': {
        if (data.disk) disk = data.disk;
        if (data.share) shared = data.share;
        if (data.display) displayEngine = data.display;
        if (data.inputs) inputs = data.inputs;
        if (data.net && net) net.engine = data.net;
        if (wisp && net) net.socket = { ...net.socket, ...wisp.counters };
        cpus[data.cpu] = { insns: data.insns, ms: data.ms, wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles,
          hostMs: data.hostMs, hostWaits: data.hostWaits, stats: data.stats };
        live();
        if (performance.now() - shown < STATUS_MS) break;
        shown = performance.now();
        const total = cpus.reduce((sum, c) => sum + c.insns, 0);
        const c = cpus[0];
        status(`running · ${total.toLocaleString()} instructions · ${totalMips(cpus).toLocaleString()} MIPS` +
          ` · ${(c.wallMs / 1000).toFixed(1)} s, ${Math.round((100 * c.idleMs) / Math.max(c.wallMs, 1))}% idle` +
          (disk ? ` · disk ${(disk.fetchedBytes / 1e6).toFixed(1)} MB fetched${disk.error ? `, error: ${disk.error}` : ''}` : '') +
          netStatus() +
          (shared ? ` · share ${share.name}: ${(shared.readBytes / 1e6).toFixed(1)} MB read, ${(shared.writtenBytes / 1e6).toFixed(1)} MB written` : '') +
          (display ? ` · display ${display.enabled ? `${display.size.width}x${display.size.height}, ${display.counters.fps} fps` : 'off'}` : '') +
          (inputs?.replaying ? ` · replaying, ${inputs.left} inputs left${replayStatus()}` : ''));
        break;
      }
      case 'stopped': {
        cpus[data.cpu] = { insns: data.insns, ms: data.ms, wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles,
          hostMs: data.hostMs, hostWaits: data.hostWaits, stats: data.stats, reason: data.reason };
        const clean = CLEAN_STOPS.includes(data.reason);
        // The guest is done when vCPU 0 stops; another vCPU only ends it by failing.
        if (data.cpu !== 0 && clean) break;
        let where = `${data.reason} at 0x${data.pc.toString(16)}${nCpus > 1 ? ` on vCPU ${data.cpu}` : ''}`;
        if (!clean && data.reason !== 'divergence') {
          const e = data.exception;
          where += ` (PSTATE ${e.pstate} ELR ${e.elr} ESR ${e.esr} FAR ${e.far})`;
        }
        heldUntil = 0; // (said now, not held back by the power button's countdown)
        if (data.reason === 'divergence') {
          status(`divergence: ${data.report} · ${summary(data, cpus)}`, true);
        } else {
          status(`${where} · ${summary(data, cpus)}${check ? ' · check passed' : ''}`, !clean);
        }
        logEvent('boot', clean ? 'info' : 'error', data.reason === 'divergence' ? `divergence: ${data.report}` : `the machine stopped: ${where}`);
        live();
        // A reboot starts the machine again at once, a power off on "Power on" (not in check mode,
        // whose run ends there, so it replays).
        const again = !check && (data.reason === 'reset' || data.reason === 'poweroff');
        settle({ reason: data.reason, cpu: data.cpu, pc: `0x${data.pc.toString(16)}`, insns: data.insns, ms: data.ms,
          wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles, mips: totalMips(cpus), cpus, stats: data.stats,
          report: data.report, exception: data.exception }, again ? (result) => halted(result, data.kept) : finish);
        break;
      }
      case 'error': {
        // The prebuilt boot snapshot didn't resume: a boot instead.
        if (prebuilt && !window.vmResumed) {
          console.warn(`prebuilt boot snapshot: vCPU ${data.cpu}: ${data.message}; booting instead`);
          window.vmPrebuilt = { state: 'failed', error: data.message };
          bootFresh();
          break;
        }
        // (A page that resumed one by itself, and can't, boots next time.)
        if (autoResumed && !window.vmResumed) sessionStorage.removeItem(AUTO_SNAPSHOT_KEY);
        if (data.disksFit && hasDisks(snapshot)) offerDisks(snapshot);
        // A replay that went wrong: how far its output was the same.
        const same = replayOutput?.recorded != null && /^replay:/.test(data.message) ?
          ` (the output was the same as the recording's up to there: ${replayOutput.checked.toLocaleString()} of ${replayOutput.recorded.length.toLocaleString()} characters)` : '';
        snapshots.stopped();
        full.close();
        clearTimeout(ranTimer);
        ranTimer = null;
        status(`vCPU ${data.cpu}: ${data.message}${same}`, true);
        logEvent('boot', 'error', `vCPU ${data.cpu}: ${data.message}`);
        live();
        finish({ error: `${data.message}${same}` });
        break;
      }
    }
  };
  // Input for the guest (terminal, keyboard, pointer), to vCPU 0's worker: posted with its
  // number, then that number in shared memory, so a busy vCPU's slice ends for it (worker.js inputSent;
  // not in check mode, whose slices don't depend on the host). A new worker starts from 0 again.
  let inputSent = null;
  const sendInput = (message) => {
    if (!inputSent || workers.length === 0) {
      workers[0]?.postMessage(message);
      return;
    }
    const nth = (inputSent[0] + 1) | 0;
    workers[0].postMessage({ ...message, nth });
    Atomics.store(inputSent, 0, nth);
  };
  const spawn = (cpu) => {
    if (cpu === 0) inputSent = check ? null : new Int32Array(new SharedArrayBuffer(4));
    const worker = new Worker('worker.js', { type: 'module' });
    // (Not what a worker of the machine before a restart still had on its way.)
    const boot = boots;
    worker.onmessage = (e) => boot === boots && onmessage(e);
    worker.onerror = (e) => {
      snapshots.stopped();
      status(`worker ${cpu}: ${e.message}`, true);
      logEvent('boot', 'error', `worker ${cpu}: ${e.message}`);
      finish({ error: e.message });
    };
    workers.push(worker);
    // (vCPU 0's serves the shared folders: the further ones as they are by now.)
    worker.postMessage({ ...options, cpu, inputSent: cpu === 0 ? inputSent : null, shared: cpu === 0 && options.shared ? { ...options.shared, more: moreShares.forWorker() } : null });
    for (const reason of pauses.reasons) worker.postMessage({ type: 'pause', reason });
  };
  // Keystrokes (and the terminal's replies to queries) go to the PL011, through vCPU 0's worker.
  term.onData((text) => sendInput({ type: 'input', bytes: encoder.encode(applyModifiers(text)) }));
  term.onBinary((text) => sendInput({ type: 'input', bytes: Uint8Array.from(text, (c) => c.charCodeAt(0)) }));
  const starting = () => (snapshot ? `resuming snapshot ${snapshot.id}` : restored ? `restoring the disk of snapshot ${restored.id}, then booting` : kernel ? `loading ${kernel}` : image?.boot === 'disk' ? 'reading the disk' : `running ${bare}`);
  status(starting());
  logEvent('boot', 'info', `${build}: ${starting()}${network ? `, network ${network.mode}` : ''}`);
  // Resuming: the page's clock goes on from the snapshot's. Unless ?catchup=0, it then catches up
  // with the time since it was taken (`clockMs`: none if the host's clock is behind the snapshot's)
  // in steps, at the guest's quiet moments (worker.js catchUp; the clock behind by `behind` ms).
  // So does the time the page was hidden (holdClock). Check mode's clock follows the instructions.
  const newClockJump = (behind) => {
    // Float64s 0-2 and one per vCPU, then Int32s: the steps made and one per vCPU.
    const jump = new SharedArrayBuffer(8 * (3 + nCpus) + 4 * (1 + nCpus));
    new Float64Array(jump, 0, 3).set([0, behind, Infinity]);
    return jump;
  };
  if (snapshot) {
    options.timeOrigin = performance.timeOrigin + performance.now() - snapshot.nowMs;
    if (!check) clockMs = Math.max(options.timeOrigin - (snapshot.clockOrigin ?? options.timeOrigin), 0);
  }
  if (!check) options.clockJump = newClockJump(catchUp ? clockMs : 0);
  // The prebuilt boot snapshot: its clock catches up in one step, at once (the demo's guest has no
  // watchdogs that a jump of days would upset), the terminal shows what the boot printed last, and
  // "Boot fresh" boots instead.
  if (prebuilt) {
    options.quickCatchUp = true;
    // (In the output too, as the guest printed it: a page or a test waiting for the prompt sees it.)
    output = (prebuilt.prebuilt.output ?? '').replace(/\x1b\[[0-9;?]*[tnc]/g, '');
    term.write(output);
    const button = document.getElementById('fresh');
    button.hidden = false;
    button.onclick = bootFresh;
  }

  // The guest powered off or reset (worker.js has closed the disks' files and sent the writes it
  // kept in memory, `kept`): the workers go, the network waits for the next machine (a Wisp
  // server's connection starts over, the fetch and Tailscale networks stay up), the display lets
  // go of the memory. A reset starts the machine again at once; after a power off, `vmResult` says
  // so and "Power on" starts it.
  let boots = 1;
  window.vmBoots = boots;
  // The CD or DVD image the machine started from (its name), null if from none. An installer ends with a reboot
  // or a power off: what it installed starts from the disk, with the visitor's "Start from the disk", for good
  // (the start page's settings have it), or once the CD is ejected.
  let fromCd = snapshot && options.cd ? image.disks[options.cd.disks[0]].name : null;
  const offerDisk = () => {
    if (!fromCd || !image.disks.some((d) => !d.readOnly)) return;
    const again = () => {
      if (powerState === 'off') {
        powerOn.click();
      } else {
        setPower('rebooting');
        workers[0]?.postMessage({ type: 'halt', reason: 'reset' });
      }
    };
    toast('info', 'Is the system installed?', `The machine starts from ${shownName(fromCd)} as long as that is in it.`, [['Start from the disk', async () => {
      fromDisk = true;
      options.cd = null;
      const search = new URLSearchParams(location.search);
      search.set('from', 'disk');
      history.replaceState(history.state, '', `${location.pathname}?${search}${location.hash}`);
      logEvent('power', 'info', 'from now on the machine starts from its disk');
      await rememberFrom(vm, 'disk');
      again();
    }]], 10 * 60_000);
  };
  const powerOn = document.getElementById('power-on');
  const halted = (result, kept = []) => {
    window.vmStopped = { reason: result.reason, pc: result.pc, cpu: result.cpu };
    for (const w of workers) w.terminate();
    workers = [];
    moreShares.halted();
    cdDrives?.halted();
    inbound.reset(false);
    if (network?.mode === 'wisp') {
      wisp?.stop();
      wisp = null;
    } else {
      wisp?.detach?.();
    }
    if (net) net = { socket: network.mode === 'wisp' ? { state: 'connecting' } : net.socket, engine: null };
    guestClipboard.stop();
    clipboardPort = agentPort = null;
    agent.start(null, null);
    sound.detach();
    mic.detach();
    if (display) {
      display.close();
      display = null;
      window.vmDisplay = keyDisplay = null;
      document.getElementById('screen').replaceWith(Object.assign(document.createElement('canvas'), { id: 'screen' }));
    }
    options.kept = kept;
    if (saved && saved === stateSaved) {
      window.vmResult = { done: true, ...result, suspended: saved };
      mic.ended();
      // (Not another start's URL: the next one, a reload too, resumes it.)
      history.replaceState(null, '', bootHere(null));
      setPower('suspended');
      document.getElementById('snap').disabled = true;
      logEvent('power', 'info', 'the machine is suspended: Resume, or its next start, goes on from there');
      status('suspended: this tab can be closed, the machine goes on from here at its next start', false, 2000);
      powerOn.focus();
      return;
    }
    if (saved) ranOn();
    offerDisk();
    if (result.reason === 'reset') {
      setPower('rebooting');
      restart().catch((e) => {
        status(e.message, true);
        finish({ error: e.message });
      });
      return;
    }
    window.vmResult = { done: true, ...result };
    mic.ended();
    setPower('off');
    logEvent('power', 'info', 'the machine is off: Power on starts it again');
    powerOn.hidden = false;
    powerOn.focus();
  };
  powerOn.onclick = () => {
    if (powerState === 'suspended') {
      markOwn(location.href);
      leaveFor(null);
      return;
    }
    // (A machine an error stopped, or check mode's ended run: the page again.)
    if (powerState === 'failed' || powerState === 'ended') {
      leaveFor(null);
      return;
    }
    powerOn.hidden = true;
    delete window.vmResult;
    logEvent('power', 'info', 'Power on');
    activeTerm().focus();
    restart().catch((e) => {
      status(e.message, true);
      finish({ error: e.message });
    });
  };
  // The power controls (console.html's header). Power off and Reboot ask the guest, which then shuts
  // down and powers off (Power on starts it again) or restarts in this tab. In this order, each with
  // a time to do it: the QEMU guest agent, if one runs (agent.js); for Power off the machine's power button
  // (worker.js pressPower: KEY_POWER), which systemd-logind, elogind and acpid listen to without anything
  // set up in the guest. A guest that is still on then, or has neither, is asked with a command: the
  // page runs `poweroff` or `reboot` in a shell of its own on a terminal port nobody opened (the
  // demos' getty logs root in there, hvc-getty), else on the console if it shows a shell prompt. With
  // no shell either, or if that didn't do it within 90 s, the page says so and offers Force off or
  // Reset.
  // Reset and Force off are the machine's own: vCPU 0 stops at once (worker.js `halt`) as at a
  // PSCI SYSTEM_RESET or SYSTEM_OFF, the disks' writes made durable, and the machine starts again,
  // or is off. Check mode's run ends at any of them (so it replays).
  const unescaped = (t) => t.replace(/\x1b\[[0-9;?]*[ -\/]*[@-~]/g, '').replace(/\x1b\][^\x07\x1b]*(\x07|\x1b\\)/g, '').replace(/\x1b[()][0-9A-Za-z]/g, '');
  const atPrompt = (t) => /[#$] $/.test(unescaped(t.slice(-400)));
  const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  // Runs `command` in the guest; returns where (a terminal's name), or null if there's no shell.
  const guestCommand = async (command) => {
    const port = terms.freePort();
    if (port !== null) {
      const text = () => terms.texts[port] ?? '';
      // The demos' shell asks its terminal for its size (CSI 18 t) after the login and before each
      // command, and waits for the answer, which no xterm.js gives on this port: the page does,
      // while it waits for the prompt and for 10 s after the command.
      const received = () => terms.received[port] ?? 0;
      let answered = -1;
      const answer = () => {
        if (text().endsWith('\x1b[18t') && answered !== received()) {
          answered = received();
          terms.send(port, '\x1b[8;24;80t');
        }
      };
      const from = received();
      for (let tries = 0; tries < 8 && workers.length > 0; tries++) {
        terms.send(port, '\r');
        for (let t = 0; t < 25; t++) {
          await wait(100);
          answer();
          if (received() === from || !atPrompt(text())) continue;
          terms.send(port, `\x15${command}\r`);
          (async () => {
            for (let i = 0; i < 100 && workers.length > 0; i++) {
              await wait(100);
              answer();
            }
          })();
          return `hvc${port}`;
        }
      }
    }
    if (atPrompt(output) && workers.length > 0) {
      sendInput({ type: 'input', bytes: encoder.encode(`\x15${command}\r`) });
      return 'the console (ttyAMA0)';
    }
    return null;
  };
  // (An agent that took the command shuts the guest down, on a loaded host in more than half a minute.
  // Nobody may listen to the button.)
  const AGENT_WAIT_S = 60;
  const BUTTON_WAIT_S = 30;
  // Presses the power button; false if no driver in the guest took it (or the worker, busy or
  // replaying a log, didn't answer).
  const pressPowerButton = () => Promise.race([wait(5000).then(() => false), new Promise((resolve) => {
    powerPressed = resolve;
    workers[0].postMessage({ type: 'power-button' });
  })]);
  const askGuest = async (command) => {
    if (workers.length === 0 || powerState !== 'on') return;
    const off = command === 'poweroff';
    // (Paused, the storage full: the guest can't shut down.)
    if (full.open) {
      halt(off ? 'poweroff' : 'reset');
      return;
    }
    const name = off ? 'Power off' : 'Reboot';
    const pending = off ? 'stopping' : 'rebooting';
    setPower(pending);
    logEvent('power', 'info', `${name}: asking the guest to ${off ? 'shut down and power off' : 'restart'}`);
    const boot = boots;
    const done = () => boots !== boot || powerState !== pending;
    // The guest didn't do it: says why, and offers the way that doesn't ask it.
    const giveUp = (text) => {
      setPower('on');
      const why = `${name}: ${text}`;
      logEvent('power', 'warn', why);
      status(why, true, 10_000);
      toast('warn', name, text, [off ? ['Force off', () => halt('poweroff')] : ['Reset', () => halt('reset')]], 30_000);
    };
    // Each way the guest was asked, and how the page waits for it to do it.
    const asked = [];
    const waitFor = async (what, seconds) => {
      asked.push(what);
      const until = performance.now() + seconds * 1000;
      for (let left; (left = Math.ceil((until - performance.now()) / 1000)) > 0;) {
        status(`${name}: ${what}, waiting for the guest to shut down (${left} s)`, false, 1500);
        await wait(Math.min(1000, until - performance.now()));
        if (done()) return;
      }
      logEvent('power', 'info', `${name}: the guest is still on after ${seconds} s`);
    };
    if (agent.open) {
      status(`${name}: asking the guest's agent`, false, 20_000);
      const took = await agent.shutdown(off ? 'powerdown' : 'reboot').then(() => true, (e) => {
        if (!done()) logEvent('power', 'info', `${name}: ${e.message}`);
        return false;
      });
      if (done()) return;
      if (took) {
        logEvent('power', 'info', `${name}: asked the guest's agent`);
        await waitFor('asked the guest\'s agent', AGENT_WAIT_S);
        if (done()) return;
      }
    }
    if (off) {
      const pressed = await pressPowerButton();
      if (done()) return;
      logEvent('power', 'info', `${name}: ${pressed ? 'pressed the machine\'s power button' : 'no driver in the guest took the power button'}`);
      if (pressed) await waitFor('pressed the power button', BUTTON_WAIT_S);
      if (done()) return;
    }
    if (asked.length || off) logEvent('power', 'info', `${name}: trying a shell`);
    status(`${name}: looking for a shell in the guest to run ${command} in`, false, 20_000);
    const where = await guestCommand(command);
    if (done()) return;
    if (!where) {
      const noShell = `the page has no shell in the guest to run ${command} in (no free terminal, and the console shows no prompt)`;
      if (asked.length) logEvent('power', 'info', `${name}: ${noShell}`);
      giveUp(asked.length ? `the page ${asked.join(' and ')}, but the guest is still on. It may be shutting down slowly` +
        `${off ? ', or nothing in it listens to the button (systemd and acpid do)' : ''}: then run ${command} in the guest, or use ${off ? 'Force off' : 'Reset'}` :
        `${off ? 'the guest has no driver for the power button (yet), and ' : ''}${noShell}: run ${command} in the guest, or use ${off ? 'Force off' : 'Reset'}`);
      return;
    }
    logEvent('power', 'info', `${name}: ${command} runs in the guest, on ${where}`);
    status(`${name}: ${command} runs in the guest (on ${where})`, false, 5000);
    setTimeout(() => {
      if (!done()) giveUp(`the guest didn't ${off ? 'power off' : 'restart'} within 90 s: ${off ? 'Force off' : 'Reset'} does it at once`);
    }, 90_000);
  };
  const pause = (on) => {
    if (powerState !== (on ? 'on' : 'paused')) return;
    pauses.set('user', on);
    setPower(on ? 'paused' : 'on');
    logEvent('power', 'info', on ? 'paused' : 'the machine goes on');
    status(on ? 'paused: Resume goes on' : 'running', false, on ? 2000 : 0);
    if (on) document.exitPointerLock?.();
    else activeTerm().focus();
  };
  noSuspend = () => (check ? 'check mode\'s runs end at a power off' : !vm || vm.unsaved ? 'it\'s no machine this browser keeps' :
    screen && screen.gpu !== '2d' ? 'a 3D renderer\'s state can\'t be saved' : window.vmNotSaved ? 'this tab\'s disk writes aren\'t kept' : null);
  // Suspend: the machine paused until its worker let go of the disks (`halt`), so nothing runs after
  // what the snapshot has; it goes on if that can't be taken.
  const suspend = async () => {
    if (powerState !== 'on' && powerState !== 'paused') return;
    const was = powerState;
    const why = noSuspend();
    if (why) {
      toast('warn', 'Suspend', `It can't be suspended: ${why}`);
      return;
    }
    lookForSpace();
    logEvent('power', 'info', 'Suspend: saving the machine');
    setPower('suspending');
    status('suspending: saving the machine', false, 2000);
    pauses.set('suspend', true);
    let m;
    try {
      m = await takeSnapshot({ suspended: true });
    } catch (e) {
      if (finishing) return;
      setPower(was);
      pauses.set('suspend', false);
      status(`suspend: ${e.message}`, true);
      logEvent('power', 'error', `Suspend: ${e.message}: the machine ${was === 'on' ? 'goes on' : 'is still paused'}`);
      return;
    }
    logEvent('snapshot', 'info', `the machine's state is saved: ${mb(m.bytes)} MB in ${Math.round(m.ms)} ms`);
    if (saved) dropSnapshot(saved).catch(() => {});
    saved = stateSaved = m.id;
    try {
      sessionStorage.removeItem(AUTO_SNAPSHOT_KEY);
    } catch {}
    workers[0]?.postMessage({ type: 'halt', reason: 'poweroff' });
  };
  stayed = () => {
    if (!['on', 'paused'].includes(powerState) || noSuspend()) return;
    toast('warn', 'To go on later: Suspend', 'It saves the machine as it is and powers it off. Its next start goes on from there.', [['Suspend', suspend]], 15_000);
  };
  const halt = (reason) => {
    if (workers.length === 0 || finishing || powerState === 'suspending') return;
    const what = reason === 'reset' ? 'Reset: a hard reset' : 'Force off: off at once';
    if (!confirm(`${what}? The guest doesn't shut down first: what it hasn't written to its disk is lost (the disks keep what was written).`)) return;
    logEvent('power', 'warn', `${what}, from the console`);
    setPower(reason === 'reset' ? 'rebooting' : 'stopping');
    workers[0].postMessage({ type: 'halt', reason });
  };
  document.getElementById('power-pause').onclick = document.getElementById('paused-resume').onclick = () => pause(powerState !== 'paused');
  document.getElementById('power-suspend').onclick = suspend;
  document.getElementById('power-off').onclick = () => askGuest('poweroff');
  document.getElementById('power-reboot').onclick = () => askGuest('reboot');
  document.getElementById('power-reset').onclick = () => halt('reset');
  document.getElementById('power-force').onclick = () => halt('poweroff');
  window.vmPowerControls = { pause: () => pause(true), resume: () => pause(false), suspend, poweroff: () => askGuest('poweroff'), reboot: () => askGuest('reboot'), reset: () => halt('reset'), forceOff: () => halt('poweroff') };
  // The machine again from boot: the same image, options and devices, the disks with their writes;
  // a new memory (the old one goes once nothing holds it: a few tries, for a browser that frees it
  // late), the guest's clock and RTC from now, never a snapshot.
  const restart = async () => {
    boots++;
    window.vmBoots = boots;
    memory = options.memory = null;
    for (let tries = 0; ; tries++) {
      try {
        memory = newMemory();
        break;
      } catch (e) {
        if (tries >= 4) throw e;
        await new Promise((resolve) => setTimeout(resolve, 500));
      }
    }
    if (screen) Object.assign(options.screen, { width: screen.width, height: screen.height });
    snapshot = restored = savedOff = null;
    clockMs = 0;
    if (!check) options.clockJump = newClockJump(0);
    Object.assign(options, { memory, resume: null, restore: null, sound: !check && !bare, timeOrigin: performance.timeOrigin + performance.now() });
    cpus = freshCpus();
    uartAt = 0;
    uartPending.clear();
    readies = 0;
    finishing = false;
    disk = shared = displayEngine = null;
    document.getElementById('snap').disabled = true;
    setPower('starting');
    status(`${boots - 1 === 1 ? 'restarted' : `restarted (${boots - 1} times)`} · ${starting()}`);
    logEvent('boot', 'info', `the machine restarted${boots - 1 === 1 ? '' : ` (${boots - 1} times)`}`);
    spawn(0);
  };
  if (leftOff && !snapshot && !restored) {
    toast('ok', 'Resume where you left off', `This machine's tab closed while it was hidden, ${new Date(leftOff.created).toLocaleString()}. ` +
      'Resume goes on from there; what this start writes to the disk is dropped then.', [['Resume', () => leaveFor(resumeHere(leftOff.id))]], 60_000);
  }
  // The View menu's choice: in the URL (auto, or the mode there is now), and in the machine's settings if it
  // has its display from those or from the image, not from this URL alone.
  viewChosen = (view) => {
    const was = location.href;
    const hash = new URLSearchParams(location.hash.slice(1));
    const mode = screen.width === 1024 && screen.height === 768 ? '1' : `${screen.width}x${screen.height}`;
    hash.set('display', view === 'auto' ? 'auto' : mode);
    if (view === '100') hash.set('view', view);
    else hash.delete('view');
    history.replaceState(history.state, '', `${location.pathname}${location.search}#${tidyUrl(hash)}`);
    if (wasAnswered(was, { type: 'reload' })) keepAnswer(location.href);
    if (vm && !vm.unsaved && !check) rememberView(vm, { display: hash.get('display'), view: hash.get('view') ?? '' }, !!ownDisplay).catch((e) => console.warn(`settings: the view isn't remembered: ${e.message}`));
  };
  // What runs, for the status line's chips and the tests.
  window.vmConfig = { mem, jit, check, smp: nCpus, ram: ramMiB, image: pulled?.name ?? imageUrl ?? kernel ?? bare ?? ownFile?.name ?? vm?.name, network: network?.mode ?? null,
    display: screen ? `${screen.width}x${screen.height}` : null, gpu: screen?.gpu ?? null };
  statusChips(document.getElementById('chips'), () => {
    const l = window.vmLive;
    const c = l?.cpus?.[0];
    const chips = [['cpu', `engine${mem}${jit ? '' : ' · no JIT'}${check ? ' · check' : ''}`, null, `The engine build (?mem=${mem})${jit ? ', with the JIT' : ', the interpreter only (?jit=0)'}`],
      [null, `vCPU${nCpus === 1 ? '' : 's'}`, String(nCpus), 'vCPUs, one worker each (?smp=)'],
      [null, 'MiB', String(ramMiB), 'The guest\'s RAM (?ram=)']];
    if (l && powerState === 'on') chips.push(['bolt', 'MIPS', (l.mips ?? 0).toLocaleString(), 'Millions of guest instructions a second, all vCPUs']);
    if (l?.disk) chips.push(['storage', 'MB', mb(l.disk.fetchedBytes ?? 0), 'The disk: what was fetched so far']);
    const guest = agent.info;
    if (guest?.addresses.length) {
      chips.push(['globe', guest.addresses.length > 1 ? `+${guest.addresses.length - 1}` : '', guest.addresses[0],
        ['The guest, as its agent says:', guest.system, guest.kernel && `kernel ${guest.kernel}`, guest.host && `host ${guest.host}`,
          ...guest.interfaces.filter((i) => i.name !== 'lo').map((i) => `${i.name}: ${i.addresses.join(', ') || 'no address'}`)].filter(Boolean).join('\n')]);
    }
    if (c && powerState === 'on') chips.push(['clock', '', duration(c.wallMs), 'How long this machine has run']);
    return chips;
  });
  showActivity({ button: document.getElementById('activity'), opener: document.getElementById('performance-button'), panel: document.getElementById('performance'),
    badge: document.getElementById('net-state'), facts: () => ({ live: window.vmLive, boot: boots, still: pauses.reasons.length > 0 || workers.length === 0,
      smp: nCpus, screen: !!screen, network: network?.mode ?? null }) });
  spawn(0);
  followVisibility();
}

// The page's web app manifest, for this page's URL: installed (Install app, Add to Home Screen) it
// starts the same image with the same devices, not the default demo. manifest.webmanifest has the
// rest (standalone, the icons); this one replaces it as a data: URL. One-shot parts of the URL stay
// out (?import=, ?replay=, ?resume=, ?restore=, #reset), and so do the secrets (never in the URL anyway:
// secrets.js): a Tailscale auth key (the app's page shows Tailscale's login link instead) and a
// Wisp token (the app's page has the one this browser remembers for the server). `what`: the
// image, for the app's name.
async function linkManifest(what) {
  const link = document.querySelector('link[rel="manifest"]');
  // The parts of a query or fragment, as written, without those `drop` names.
  const keep = (text, drop) => text.split('&').filter((p) => p && !drop(p.split('=')[0])).join('&');
  const search = keep(location.search.slice(1), (k) => ['import', 'replay', 'resume', 'restore'].includes(k));
  const hash = keep(location.hash.slice(1), (k) => ['reset', 'auth', 'authkey', 'token'].includes(k));
  if (!link || (!search && !hash)) return;
  try {
    const manifestUrl = new URL(link.getAttribute('href'), location.href);
    const manifest = await (await fetch(manifestUrl)).json();
    const absolute = (url) => new URL(url, manifestUrl).href;
    // (The site's own URL with the options, which the start page sends here: the same app as
    // before the start page, whose id this is.)
    const start = `${location.pathname.replace(/console\.html$/, '')}${search ? `?${search}` : ''}`;
    Object.assign(manifest, {
      id: absolute(start),
      start_url: absolute(`${start}${hash ? `#${hash}` : ''}`),
      scope: absolute(manifest.scope ?? './'),
      icons: manifest.icons.map((icon) => ({ ...icon, src: absolute(icon.src) })),
    });
    if (what) {
      manifest.name = `${manifest.name} ${what}`;
      manifest.short_name = `${manifest.short_name} ${what.replace(/\/?vm\.json$|\/$/, '').split('/').pop()}`.slice(0, 24);
    }
    link.href = `data:application/manifest+json,${encodeURIComponent(JSON.stringify(manifest))}`;
  } catch (e) {
    console.warn(`manifest: ${e.message}`);
  }
}

// "Make available offline": the whole image into the browser's storage (offline.js makeOffline),
// asking first for a big one; the progress in the status line and on the button, which stops it.
// Shown for an image (?image=, the demo) on a page with the service worker.
let offlineImage = null; // { json: its vm.json's URL, text: its vm.json, state: offline.js offlineState }
let offlineRun = null; // an AbortController while it downloads
const BIG_OFFLINE = 200e6;
const offlineBtn = document.getElementById('offline');
function offlineButton(percent = null) {
  offlineBtn.hidden = !offlineImage?.state;
  if (offlineBtn.hidden) return;
  offlineBtn.textContent = percent !== null ? `Stop offline download (${percent}%)` :
    { current: 'Available offline', older: 'Update offline copy', partial: 'Finish offline download', none: 'Make available offline' }[offlineImage.state];
}
async function refreshOffline() {
  if (!offlineImage?.state) return;
  offlineImage.state = await offlineState(offlineImage.json, offlineImage.text).catch(() => offlineImage.state);
  if (!offlineRun) offlineButton();
}
async function makeAvailableOffline() {
  if (offlineRun) {
    offlineRun.abort();
    return;
  }
  if (offlineImage.state === 'current') {
    storagePanel.hidden = false;
    showStorage();
    return;
  }
  const { json, text } = offlineImage;
  const plan = offlinePlan(json, text);
  if (plan.most > BIG_OFFLINE) {
    const e = await navigator.storage?.estimate?.().catch(() => null);
    const free = e ? ` (${mb(e.quota - e.usage)} MB of the browser's storage is free for this page)` : '';
    if (!confirm(`Make this image available offline? It downloads at most ${mb(plan.most)} MB: the ${plan.chunks.length} parts of its disk ` +
      `that aren't empty (compressed, usually much less), and keeps them in this browser${free}.`)) return;
  }
  offlineRun = new AbortController();
  const t0 = performance.now();
  offlineButton(0);
  try {
    const r = await makeOffline(json, text, { signal: offlineRun.signal, onProgress: (p) => {
      const percent = Math.floor((100 * p.done) / Math.max(1, p.total));
      offlineButton(percent);
      status(`offline: ${p.done} of ${p.total} parts, ${mb(p.downloaded)} MB downloaded${p.copied ? `, ${mb(p.copied)} MB were here already` : ''} ` +
        `(${percent}%)`, false, 3000);
    } });
    offlineImage.state = 'current';
    const p = await persisted;
    status(`offline: this image is available offline now: ${mb(r.bytes)} MB, in ${duration(performance.now() - t0)}` +
      (p.state === 'granted' ? '' : '; the browser may still delete it when space runs short (Storage: persistent storage)'), false, 15_000);
  } catch (e) {
    const stopped = e.name === 'AbortError';
    status(stopped ? 'offline: stopped; what\'s downloaded stays, and the button goes on from there' : `offline: ${e.message}`, !stopped, 15_000);
  }
  offlineRun = null;
  await refreshOffline();
  if (!storagePanel.hidden) showStorage();
}
offlineBtn.onclick = makeAvailableOffline;
window.vmOffline = { state: () => offlineImage?.state ?? null, make: makeAvailableOffline, list: offlineImages, remove: removeOffline,
  seen: seenBytes, removeSeen, shell: shellKept, refresh: refreshOffline };

// "Storage": what the page keeps in OPFS (the pulled OCI images, their blobs, the disks' writes and
// the snapshots) with the browser's estimate, and removing pulled images (the next visit pulls
// again). window.vmStorage for the tests.
window.vmStorage = { list: ociStorage, remove: removeOciImage, removeUnused: removeOciUnused,
  estimate: () => navigator.storage.estimate(), persisted: () => persisted, persist: () => (persisted = askPersist()) };
const storagePanel = document.getElementById('storage');
async function showStorage() {
  const s = await ociStorage().catch((e) => ({ error: e.message }));
  storagePanel.replaceChildren();
  if (s.error) {
    storagePanel.textContent = `storage: ${s.error}`;
    return;
  }
  const line = (text) => {
    const div = document.createElement('div');
    div.textContent = text;
    storagePanel.append(div);
    return div;
  };
  const button = (text, title, run) => {
    const b = document.createElement('button');
    b.textContent = text;
    b.title = title;
    b.onclick = async () => {
      b.disabled = true;
      try {
        const bytes = await run();
        status(`storage: ${text.toLowerCase()}: ${mb(bytes)} MB freed`);
      } catch (e) {
        status(`storage: ${e.message}`, true);
      }
      showStorage();
    };
    return b;
  };
  line(`${mb(s.usage)} MB used of the ${mb(s.quota)} MB the browser allows this page`);
  // Whether the browser keeps it for good, and a button that asks again.
  const p = await persisted;
  if (p.state === 'granted') {
    line('persistent storage: yes, the browser keeps it until you remove it');
  } else if (p.state === 'unsupported') {
    line('persistent storage: this browser can\'t say; it may delete it when space runs short');
  } else {
    const ask = document.createElement('button');
    ask.textContent = 'Ask again';
    ask.title = 'Ask the browser to keep this page\'s storage for good';
    ask.onclick = async () => {
      ask.disabled = true;
      const again = await (persisted = askPersist());
      status(`storage: persistent storage: ${again.state === 'granted' ? 'yes' : 'no'}`, false, 5000);
      showStorage();
    };
    line(`persistent storage: no${p.error ? ` (${p.error})` : ''}, the browser may delete it when space runs short (Safari: after 7 ` +
      'days without a visit); Chrome keeps it for a site installed as an app or bookmarked ').append(ask);
  }
  // Offline (offline.js): the page's own files, the images made available offline, and what the
  // images booted online read.
  const shell = await shellKept().catch(() => null);
  line(shell ? `offline: the page itself (version ${shell.version.slice(0, 8)}): ${mb(shell.bytes)} MB` :
    'offline: the page itself isn\'t kept (no service worker: served with COOP/COEP headers, or not built by build/site.sh)');
  const offline = await offlineImages().catch(() => []);
  const here = new URL('./', location.href).href;
  const offlineTable = document.createElement('table');
  for (const i of offline) {
    const row = offlineTable.insertRow();
    row.insertCell().textContent = i.base.startsWith(here) ? i.base.slice(here.length) || './' : i.base;
    row.cells[0].title = i.json ?? i.base;
    row.insertCell().textContent = i.complete ? `available offline${i.at ? ` since ${new Date(i.at).toLocaleString()}` : ''}` :
      `download stopped at ${i.chunks} of ${i.total ?? '?'} parts`;
    row.insertCell().textContent = `${mb(i.bytes)} MB`;
    row.insertCell().append(button('Remove', 'Remove this offline copy (online, the image loads as before)', async () => {
      const bytes = await removeOffline(i.name);
      await refreshOffline();
      return bytes;
    }));
  }
  if (offline.length === 0) line('no images available offline (Make available offline)');
  storagePanel.append(offlineTable);
  const seen = await seenBytes().catch(() => ({ files: 0, bytes: 0 }));
  if (seen.files > 0) {
    line(`read by images booted online (kept for offline use): ${seen.files} files, ${mb(seen.bytes)} MB `).append(
      button('Remove', 'Remove what images read while online (online, they load it again)', removeSeen));
  }
  const table = document.createElement('table');
  if (s.images.length === 0) line('no pulled OCI images (#oci=)');
  for (const i of s.images) {
    const row = table.insertRow();
    row.insertCell().textContent = `${i.names[0] ?? i.name}${i.names.length > 1 ? ` (+${i.names.length - 1})` : ''}`;
    row.cells[0].title = [i.digest, ...i.names].join('\n');
    row.insertCell().textContent = i.built ? new Date(i.built).toLocaleString() : '';
    row.insertCell().textContent = `disk ${mb(i.disk)} MB`;
    row.insertCell().textContent = i.blobs > 0 ? `layers ${mb(i.blobs)} MB${i.shared ? ` (${mb(i.shared)} shared)` : ''}` : 'layers removed';
    row.insertCell().textContent = i.writes ? `writes ${mb(i.writes)} MB` : '';
    const cell = row.insertCell();
    if (i.inUse) cell.append('in use ');
    if (i.blobs - i.shared > 0) {
      cell.append(button('Remove layers', 'Remove the layers\' blobs (the disk is built, and boots without them; a new version of the image pulls them again)',
        () => removeOciImage(i.hex, { layersOnly: true })), ' ');
    }
    if (!i.inUse) {
      cell.append(button('Remove', 'Remove the image (its disk and the blobs no other image uses); its disk\'s writes and snapshots stay, the next visit pulls it again',
        () => removeOciImage(i.hex)));
    }
  }
  storagePanel.append(table);
  if (s.unused.bytes > 0) {
    line(`not used by any image: ${s.unused.files} files, ${mb(s.unused.bytes)} MB `).append(
      button('Remove unused', 'Remove blobs no pulled image uses, and downloads and builds that didn\'t end', removeOciUnused));
  }
  line(`disk writes (all images): ${mb(s.overlays.bytes)} MB; snapshots: ${mb(s.snapshots.bytes)} MB (Snapshots, Reset disk)`);
  if (s.files.bytes > 0) line(`disk files copied into the browser: ${mb(s.files.bytes)} MB (deleting their VMs on the start page removes them)`);
}
document.getElementById('storage-button').onclick = () => {
  storagePanel.hidden = !storagePanel.hidden;
  if (!storagePanel.hidden) showStorage();
};

// "Replay log": a saved input log, stored in OPFS (replay.js storeLog), replayed by this page again
// in check mode (?replay=opfs:<name>), from the snapshot its run resumed if it did.
const logPicker = document.getElementById('log-file');
document.getElementById('load-log').onclick = () => logPicker.click();
logPicker.onchange = () => logPicker.files[0] && replayFile(logPicker.files[0]);
async function replayFile(file) {
  try {
    const { name, log } = await storeLog(await file.text());
    const search = new URLSearchParams(location.search);
    search.set('check', '1');
    search.set('replay', `opfs:${name}`);
    search.delete('import');
    if (log.resumed) search.set('resume', log.resumed);
    else search.delete('resume');
    leaveFor(`${location.pathname}?${search}${location.hash}`);
  } catch (e) {
    status(`replay log ${file.name}: ${e instanceof SyntaxError ? 'not JSON' : e.message}`, true, 30_000);
  }
}

// "Settings" (settings.js): the URL options in a form; what this page runs with, once known.
let running = null;
settingsPanel(document.getElementById('settings'), document.getElementById('settings-button'), {
  current: () => running,
  onClose: () => activeTerm().focus(),
  vm: vmId ? vm : null,
});
if (remembered) console.info(`settings: the ones last applied for this image (Settings, Reset to defaults forgets them): ${location.href}`);

// "Reset disk": the page again with #reset (and without ?resume=), once confirmed. (Its id
// isn't "reset": the browser would focus it for a URL with #reset, away from the question's Cancel.)
document.getElementById('reset-disk').onclick = () => {
  if (!confirm('Discard this machine\'s disk writes and snapshots, and start over?')) return;
  const search = new URLSearchParams(location.search);
  search.delete('resume');
  const hash = new URLSearchParams(location.hash.slice(1));
  hash.delete('reset');
  const rest = hash.toString();
  history.replaceState(null, '', `${location.pathname}${search.size ? `?${search}` : ''}#${rest ? `${rest}&` : ''}reset`);
  markOwn(location.href);
  leaveFor(null);
};

main().catch((e) => {
  // (A request failing for want of a network: say what to do.)
  if (!navigator.onLine || (e instanceof TypeError && /fetch|network|load/i.test(e.message))) {
    status(`offline? ${e.message}: what the page needs isn't available offline. Load it once while online (and use ` +
      '"Make available offline" for the whole image), then it works without a network', true);
    finish({ error: e.message });
    return;
  }
  status(e.message, true);
  logEvent('boot', 'error', e.message);
  finish({ error: e.message });
});
