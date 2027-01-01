// One vCPU's engine instance on the shared memory, without the browser around it: used by the
// vCPU workers and by test/node/bare.mjs. Every vCPU has an instance of its own (in its own
// worker); vCPU 0's sets the machine up, loads and boots, the others only run.
//
// Engine exports return u32 (a signed i32 in JS: `>>> 0` makes offsets unsigned) or u64 (a
// BigInt), the same in both builds, so this file doesn't care which one it runs.
import { Jit, fusedMadd } from './jit.js';

export const STOP = ['budget', 'self_loop', 'exception_loop', 'bus_error', 'divergence', 'idle', 'poweroff', 'reset', 'host']; // machine.Stop
const STATUS = ['ok', 'bad_ram', 'too_large', 'invalid_elf', 'not_aarch64', 'segment_outside_ram', 'not_a_kernel',
  'unsupported_compression', 'bad_compression', 'no_kernel', 'check_smp', 'bad_cpus', 'disk_pending', 'disk_boot_failed',
  'no_disk', 'no_slot', 'bad_device', 'snapshot_diverged', 'snapshot_busy', 'snapshot_too_large', 'snapshot_corrupt',
  'snapshot_mismatch', 'snapshot_unsupported']; // main.zig Status
const WASM_PAGE = 65536;
const INPUT_CAPACITY = 4096; // dev/pl011.zig rx_capacity
// A network card's MAC address, unless the VM's record has one (vms.js).
const DEFAULT_MAC = '52:54:00:12:34:56';
const STATS = ['jitInsns', 'regions', 'blocks', 'bytes', 'failed', 'slow', 'cacheResets', 'codeWriteDrops', 'tlbis',
  'droppedBlocks', 'evictions', 'regionEvictions', 'jumpMisses', 'calls', 'links', 'tlbiBroadcasts', 'tlbiWaited',
  'tlbiSkipped', 'rehomed']; // main.zig vm_stat
const NET_STATS = ['wisp', 'version', 'streams', 'tcp', 'udp', 'framesIn', 'framesOut', 'bytesIn', 'bytesOut', 'dropped',
  'tcpOpened', 'udpOpened', 'up', 'down', 'held', 'icmp', 'icmpOpened', 'extensions', 'tcpInbound']; // main.zig vm_net_stat
const WISP_STATES = ['none', 'handshake', 'ready'];
const NET_FEED = ['accepted', 'held', 'failed']; // net/nat.zig Feed
const SHARE_STATS = ['requests', 'hostOps', 'errors', 'readBytes', 'writtenBytes', 'fids']; // main.zig vm_p9_stat
const GPU_STATS = ['commands', 'errors', 'transfers', 'transferBytes', 'flushes', 'cursorUpdates', 'resources', 'poolUnits', 'replug',
  'submits', 'submitBytes', 'transfers3d', 'held', 'stalls']; // main.zig vm_gpu_stat
const INPUT_STATS = ['events', 'delivered', 'dropped', 'waiting', 'status']; // main.zig vm_input_stat
const INPUT_KINDS = ['keyboard', 'tablet', 'mouse']; // dev/virtio/input.zig Kind

// The engine's part of the memory: its data (with check mode's reference machine and its block cache), stack and code
// maps and the snapshot buffer (44 MiB), per vCPU its state,
// block cache, JIT and stack (main.zig cpu_heap_bytes, 32 MiB), with a network card its stack
// (main.zig net_heap_bytes, 24 MiB), with a shared directory its 9P server (main.zig
// share_heap_bytes, 8 MiB), with a display its pool (main.zig gpu_heap_bytes, 64 MiB + 64 KiB; the
// `large` one, for modes above 2560x1600, takes gpu_large_bytes more, 128 MiB), and with its 3D side
// (gpu=virgl or venus) the ring to the renderer (main.zig virgl_heap_bytes, 9 MiB).
// vm_init, vm_net_attach, vm_p9_attach, vm_gpu_attach and vm_gpu_virgl fail if they outgrow this.
// With gpu=venus the device's host-visible window takes VENUS_WINDOW_PAGES after the RAM (virgl.zig),
// and the code map 16 KiB more of the engine's part.
const ENGINE_BASE_PAGES = 704;
const ENGINE_CPU_PAGES = 512;
const ENGINE_NET_PAGES = 384;
const ENGINE_SHARE_PAGES = 128;
const ENGINE_GPU_PAGES = 1025;
const ENGINE_GPU_LARGE_PAGES = 2048;
const ENGINE_VIRGL_PAGES = 144;
export const VENUS_WINDOW_PAGES = 2048; // 128 MiB
// The base part has room for the code maps (vm/machine.zig CodeMap: a byte per 4 KiB of RAM, another
// one in check mode and with the window) of this much RAM: a wasm page more for every MAPPED_PAGES
// above it.
const BASE_RAM_PAGES = 3072 * 16;
const MAPPED_PAGES = 4096;

// Memory layout in wasm pages: the engine first, then the guest RAM, then (check mode) the
// reference interpreter's copy of it, or (gpu=venus, never in check mode) the 3D display's window.
export function layout(ramPages, check, nCpus = 1, net = false, share = false, display = false, virgl = false, venus = false, large = false) {
  const windowPages = display && venus && !check ? VENUS_WINDOW_PAGES : 0;
  const mapPages = Math.ceil(Math.max(0, ramPages - BASE_RAM_PAGES) / MAPPED_PAGES) * (check || windowPages > 0 ? 2 : 1);
  const enginePages = ENGINE_BASE_PAGES + mapPages + nCpus * ENGINE_CPU_PAGES + (net ? ENGINE_NET_PAGES : 0) +
    (share ? ENGINE_SHARE_PAGES : 0) + (display ? ENGINE_GPU_PAGES + (large ? ENGINE_GPU_LARGE_PAGES : 0) : 0) + (display && (virgl || venus) ? ENGINE_VIRGL_PAGES : 0);
  return { enginePages, ramPages, windowPages, pages: enginePages + ramPages * (check ? 2 : 1) + windowPages };
}

// Options: module (the engine's WebAssembly.Module), memory, mem ('32' or '64'), cpu (this
// instance's vCPU), nCpus, enginePages, ramPages, jit (bool), threshold (interpreted runs before
// a block is compiled), check (bool), fma (false: no relaxed SIMD even if the host's multiply-adds
// round once, for the tests). vCPU 0's instance sets the machine up: create it first.
export async function createVm({ module, memory, mem, cpu = 0, nCpus = 1, enginePages, ramPages, jit, threshold, check, fma = true }) {
  const host = new Jit(memory, mem);
  // The direct loader's reads (vCPU 0's worker sets `diskRead`: disk.js `Disk.readNow`).
  const hooks = { diskRead: null };
  const diskRead = (disk, offset, len, dst) => (hooks.diskRead ? (hooks.diskRead(disk, offset, len, dst) ? 1 : 0) : 0);
  const instance = await WebAssembly.instantiate(module, { env: { memory, ...host.imports(), disk_read: diskRead } });
  const vm = instance.exports;
  host.link(vm);
  if (cpu === 0) {
    expect('vm_init', vm.vm_init(enginePages, ramPages, nCpus));
    if (check) expect('vm_check_init', vm.vm_check_init(enginePages + ramPages));
  } else {
    // Before anything else: off the stack vCPU 0's instance uses.
    vm.vm_set_stack(cpu);
  }
  // vCPU 0 finds out about the multiply-adds for all (the engine ignores what the others say).
  if (jit) vm.vm_jit_init(cpu, host.reserve(), threshold, cpu === 0 && fma && fusedMadd() ? 1 : 0);
  const wake = new Int32Array(memory.buffer, vm.vm_wake(cpu) >>> 0, 1);
  // Puts `text` where the engine reads it; returns its length in bytes.
  const boot = (text) => {
    const bytes = new TextEncoder().encode(text);
    if (bytes.length > vm.vm_boot_capacity() >>> 0) throw new Error('too long for the engine');
    new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, bytes.length).set(bytes);
    return bytes.length;
  };

  return {
    jit: host,
    cpu,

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

    // Generates the device tree (with the command line, an RNG seed and the fetch network's CA,
    // PEM, if there is one: /chosen/wasm-vm,fetch-ca) and resets the vCPU to the kernel's entry.
    boot(cmdline, seed, fetchCa = null) {
      const enc = new TextEncoder();
      const bytes = enc.encode(cmdline);
      const ca = enc.encode(fetchCa ?? '');
      const len = bytes.length + seed.length + ca.length;
      if (len > vm.vm_boot_capacity() >>> 0) throw new Error('the command line is too long');
      const buffer = new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, len);
      buffer.set(bytes);
      buffer.set(seed, bytes.length);
      buffer.set(ca, bytes.length + seed.length);
      expect('vm_boot', vm.vm_boot(bytes.length, seed.length, ca.length));
    },

    // Runs this vCPU for about `budget` instructions at host time `nowMs` (milliseconds on a clock
    // all vCPUs share); returns the stop reason's name.
    run(budget, nowMs) {
      const stop = vm.vm_run(cpu, budget, nowMs);
      return STOP[stop] ?? `stop ${stop}`;
    },

    // After an 'idle' stop: milliseconds until the vCPU's next timer interrupt, or -1 if none is
    // armed or the vCPU is off.
    idleMs: () => vm.vm_idle_ms(cpu),

    // After an 'idle' stop: sleeps until an interrupt, a CPU_ON or the machine's halt wakes the
    // vCPU (the engine sets the wake word to 1), or `ms` have passed. Without Atomics.waitAsync,
    // just the timer.
    async sleep(ms) {
      // Check mode has nothing to wait for (virtual time: vm_idle_ms is 0), but the host's
      // event loop still gets its turn (terminal input, timers).
      if (ms <= 0) return new Promise((resolve) => setTimeout(resolve, 0));
      if (Atomics.waitAsync) {
        const { async, value } = Atomics.waitAsync(wake, 0, 0, ms);
        if (!async) return;
        // The timer too: node doesn't keep its event loop alive for a waitAsync alone.
        let timer;
        await Promise.race([value, new Promise((resolve) => (timer = setTimeout(resolve, ms + 1)))]);
        clearTimeout(timer);
      } else {
        await new Promise((resolve) => setTimeout(resolve, ms));
      }
    },

    // Wakes vCPU `c`'s worker if it sleeps after an 'idle' stop, as an interrupt for it would: its
    // next slice runs the vCPU at the time then (WFI may end without a reason).
    kick(c) {
      const word = new Int32Array(memory.buffer, vm.vm_wake(c) >>> 0, 1);
      Atomics.store(word, 0, 1);
      Atomics.notify(word, 0);
    },

    // Attaches another disk of `sectors` 512-byte sectors (virtio-blk in the next virtio-mmio
    // slot, before boot) and returns its index; disk.js's DiskHost serves its requests. `serial`: its
    // serial number, at most 20 letters, digits and dashes (the guest's /dev/disk/by-id/virtio-<serial>).
    attachDisk(sectors, readOnly = false, serial = 'wasm-vm') {
      if (!/^[\w-]{1,20}$/.test(serial)) throw new Error(`${JSON.stringify(serial)} isn't a disk's serial number`);
      new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, serial.length).set(new TextEncoder().encode(serial));
      const index = vm.vm_blk_attach(sectors % 2 ** 32, Math.floor(sectors / 2 ** 32), readOnly ? 1 : 0, serial.length) >>> 0;
      if (index === 0xffffffff) throw new Error('too many disks');
      return index;
    },

    // `n` empty CD drives (virtio-scsi in the next slot, before boot): the guest's /dev/sr0 and on.
    attachDrives: (n) => expect('vm_cd_attach', vm.vm_cd_attach(n)),
    // Another medium of `sectors` 512-byte sectors into CD drive `drive`, or none (0), at any time. Its disk's
    // number is FIRST_DRIVE + `drive`. False while a request of the drive is still the host's.
    changeCd: (drive, sectors) => vm.vm_cd_change(drive, sectors % 2 ** 32, Math.floor(sectors / 2 ** 32)) === 1,
    // Asks the guest to let go of the medium in CD drive `drive`, as the drive's button would.
    askEject: (drive) => vm.vm_cd_ask_eject(drive),
    // CD drive `drive`: { locked: the guest uses its medium, ejected: it ejected it since the last call }.
    driveState(drive) {
      const s = vm.vm_cd_state(drive);
      return { locked: (s & 1) !== 0, ejected: (s & 2) !== 0 };
    },

    // The address of disk `disk`'s next request (dev/virtio/blk.zig Request), now the host's, or 0.
    takeDisk: (disk) => vm.vm_blk_take(disk) >>> 0,

    // Completes a request of disk `disk`: status 0 ok, 1 I/O error.
    completeDisk: (disk, id, status) => vm.vm_blk_complete(disk, id, status),

    // The direct loader's reads of the disks: `read(disk, offset, len, dst)` copies the bytes to
    // the memory at `dst` (0: only asks for them) and returns whether they were all there.
    onDiskRead(read) {
      hooks.diskRead = read;
    },

    // The direct loader (boot/loader.zig) on disk `disk`: finds the boot entry `selector` picks ('':
    // the default, an index or a title), loads its kernel and initrds. Returns { status, text }:
    // 'ok' with text = the entry's command line, a newline and what was found where;
    // 'disk_pending' when chunks are on their way (call again once they are); else an error,
    // with text saying why.
    loadDisk(selector = '', disk = 0) {
      const bytes = new TextEncoder().encode(selector);
      new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, bytes.length).set(bytes);
      const status = vm.vm_load_disk(disk, bytes.length);
      const len = vm.vm_loader_text_len();
      const text = new TextDecoder().decode(new Uint8Array(memory.buffer, vm.vm_loader_text() >>> 0, len).slice());
      return { status: STATUS[status] ?? `status ${status}`, text };
    },

    // Gives the machine its network card (virtio-net in the next virtio-mmio slot, before boot),
    // with DNS going to `resolver` ('a.b.c.d') port `port`, and IPv6 on the segment unless `ipv6`
    // is false. `mac`: the card's MAC address, 'aa:bb:cc:dd:ee:ff'. net.js's NetHost drives it.
    attachNet(resolver, port, ipv6 = true, mac = DEFAULT_MAC) {
      const ip = resolver.split('.').reduce((v, o) => v * 256 + Number(o), 0);
      if (!/^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/.test(mac)) throw new Error(`${JSON.stringify(mac)} isn't a network card's MAC address`);
      const hexed = mac.replaceAll(':', '');
      expect('vm_net_attach', vm.vm_net_attach(ip, port, ipv6 ? 1 : 0, parseInt(hexed.slice(0, 4), 16), parseInt(hexed.slice(4), 16)));
    },

    // The WebSocket to the Wisp server opened / closed.
    netOpen: () => vm.vm_net_open(),
    netClose: () => vm.vm_net_close(),

    // Hands a message from the Wisp server to the stack: 'accepted', 'held' (offer it again later)
    // or 'failed' (the server broke the protocol).
    netInput(bytes) {
      const capacity = vm.vm_net_input_capacity() >>> 0;
      if (bytes.length > capacity) return 'failed';
      new Uint8Array(memory.buffer, vm.vm_net_input_buffer() >>> 0, bytes.length).set(bytes);
      return NET_FEED[vm.vm_net_input(bytes.length)] ?? 'failed';
    },

    // Opens a TCP connection to the guest's `port` for the stream `id` (inbound.js), on which the
    // engine may send `window` packets at first: 'accepted', 'held' (the outbox is full: again after
    // the next netOutput) or 'failed' (a bad id or port).
    netConnect: (id, port, window) => NET_FEED[vm.vm_net_connect(id, port, window)] ?? 'failed',

    // How many bytes of DATA the stream `id` takes now (the most there is for all but TCP).
    netRoom: (id) => vm.vm_net_room(id) >>> 0,

    // Moves frames between the card and the stack, runs its timers; returns the outbox's bytes.
    netPoll: (nowMs) => vm.vm_net_poll(nowMs) >>> 0,

    // The Wisp messages to send (ArrayBuffers, copied out of the shared memory), taken out of the
    // outbox of `len` bytes (netPoll's result).
    netOutput(len) {
      const base = vm.vm_net_output() >>> 0;
      const view = new DataView(memory.buffer, base, len);
      const packets = [];
      for (let at = 0; at + 4 <= len;) {
        const n = view.getUint32(at, true);
        const copy = new Uint8Array(n);
        copy.set(new Uint8Array(memory.buffer, base + at + 4, n));
        packets.push(copy.buffer);
        at += 4 + n;
      }
      vm.vm_net_output_done();
      return packets;
    },

    netStats() {
      const s = Object.fromEntries(NET_STATS.map((name, i) => [name, Number(vm.vm_net_stat(i))]));
      return { ...s, wisp: WISP_STATES[s.wisp] ?? s.wisp };
    },

    // Gives the machine its shared directory (virtio-9p in the next virtio-mmio slot, before boot)
    // with the mount tag `tag`. share.js's ShareHost answers it.
    attachShare: (tag) => expect('vm_p9_attach', vm.vm_p9_attach(boot(tag))),

    // One more share: the directory `name` of the shared directory's root ('': the root itself), or
    // whether it's `readOnly`; `unshare` takes it away. Not while an operation is carried out.
    share: (name, readOnly) => expect('vm_p9_share', vm.vm_p9_share(boot(name), readOnly ? 1 : 0)),
    unshare: (name) => expect('vm_p9_unshare', vm.vm_p9_unshare(boot(name))),

    // The address of the next operation on the shared directory (main.zig ShareCall), or 0; once
    // it's carried out (its results written there), shareDone.
    shareNext: () => vm.vm_p9_next() >>> 0,
    shareDone: () => vm.vm_p9_done(),
    shareStats: () => Object.fromEntries(SHARE_STATS.map((name, i) => [name, Number(vm.vm_p9_stat(i))])),

    // Gives the machine its display (virtio-gpu in the next virtio-mmio slot, before boot) with the
    // mode width x height and, for modes above 2560x1600, the `large` pool; returns the address of what
    // the page reads of it (gpu.zig Display).
    attachGpu(width, height, large = false) {
      expect('vm_gpu_attach', vm.vm_gpu_attach(width, height, large ? 1 : 0));
      return vm.vm_gpu_display() >>> 0;
    },

    // Changes the display mode (the guest's driver picks it up); false if it's out of range.
    gpuResize: (width, height) => vm.vm_gpu_resize(width, height) === 0,
    // Plugs the display in again if a resize unplugged it and the guest hasn't let go of it yet.
    gpuReconnect: () => vm.vm_gpu_reconnect() === 1,
    // Makes the display 3D-capable (after attachGpu, before boot; not in check mode): OpenGL (virgl)
    // if `gl`, Vulkan (venus) if `venus`, with the window of `windowPages` after the RAM; returns
    // the address of the ring its renderer reads (dev/virtio/virgl.zig Ring).
    attachVirgl({ gl = true, venus = false, windowPages = 0 } = {}) {
      expect('vm_gpu_virgl', vm.vm_gpu_virgl((gl ? 1 : 0) | (venus ? 2 : 0), venus ? windowPages : 0));
      return vm.vm_gpu_ring() >>> 0;
    },
    // Hands the renderer's finished work back to the guest (after every slice of vCPU 0).
    gpuPoll: () => vm.vm_gpu_poll(),
    // The address of vCPU `c`'s wake word (what kick() sets).
    wakeAddress: (c) => vm.vm_wake(c) >>> 0,
    gpuStats: () => Object.fromEntries(GPU_STATS.map((name, i) => [name, Number(vm.vm_gpu_stat(i))])),

    // Gives the machine an input device ('keyboard', 'tablet' or 'mouse': virtio-input in the next
    // virtio-mmio slot, before boot); returns its index.
    attachInput(kind) {
      const index = vm.vm_input_attach(INPUT_KINDS.indexOf(kind)) >>> 0;
      if (index === 0xffffffff) throw new Error(`vm_input_attach: no slot for the ${kind}`);
      return index;
    },

    // Hands a batch of evdev events ([type, code, value] each, ending with a SYN_REPORT) to input
    // device `index`; false if it was dropped (the driver isn't ready, or the guest is behind).
    inputSend(index, events) {
      const n = Math.min(events.length, vm.vm_input_capacity() >>> 0);
      const view = new DataView(memory.buffer, vm.vm_input_buffer() >>> 0, 8 * n);
      for (let i = 0; i < n; i++) {
        const [type, code, value] = events[i];
        view.setUint16(8 * i, type, true);
        view.setUint16(8 * i + 2, code, true);
        view.setInt32(8 * i + 4, value, true);
      }
      return vm.vm_input_send(index, n) === 1;
    },

    inputStats: (index) => Object.fromEntries(INPUT_STATS.map((name, i) => [name, Number(vm.vm_input_stat(index, i))])),

    // Gives the machine its extra terminals (virtio-console in the next virtio-mmio slot, before
    // boot; not in check mode): ports 0 and 1, the guest's hvc0 and hvc1.
    attachConsole: () => expect('vm_console_attach', vm.vm_console_attach()),
    // What the guest wrote to extra terminal `port` since the last take (copied out).
    consoleTake(port) {
      const len = vm.vm_console_take(port) >>> 0;
      return len === 0 ? null : new Uint8Array(memory.buffer, vm.vm_console_buffer() >>> 0, len).slice();
    },
    // Hands typed bytes to extra terminal `port`; returns how many it took (the rest has to be
    // offered again once the guest has read some).
    consoleInput(port, bytes) {
      const n = Math.min(bytes.length, vm.vm_console_capacity() >>> 0);
      new Uint8Array(memory.buffer, vm.vm_console_buffer() >>> 0, n).set(bytes.subarray(0, n));
      return vm.vm_console_input(port, n) >>> 0;
    },
    // Whether a program in the guest has port `port` open (the clipboard's or the guest agent's).
    consoleOpen: (port) => vm.vm_console_open(port) === 1,

    // Gives the machine a sound card (virtio-snd in the next virtio-mmio slot, before boot; not in
    // check mode). False if no slot is left. What the guest plays is in the ring at soundRing()
    // (sound-worklet.js).
    attachSound: () => vm.vm_sound_attach() === 0,
    soundRing: () => vm.vm_sound_ring() >>> 0,
    // What the guest records comes from the ring at soundMic() (mic-worklet.js), 0 if its card can't record.
    soundMic: () => vm.vm_sound_mic() >>> 0,
    // Goes on with what the guest plays, at host time `nowMs`; returns how many milliseconds later
    // to call it again, -1 if nothing plays.
    soundPoll: (nowMs) => vm.vm_sound_poll(nowMs),

    // Saves the machine (no vCPU may run meanwhile) with the image id `imageId` (32 bytes) and the
    // page's clock `nowMs`. Returns { status, head, extents }: on 'ok', `head` is the snapshot's
    // header and sections (a view of the engine's buffer, valid until the next snapshot call) and
    // `extents` where its data is in the memory ([address, length], in order), which goes into
    // the snapshot from the header's data offset on (snapshot.js). Check mode's 'snapshot_diverged'
    // comes with `text`: the difference.
    snapshotSave(imageId, nowMs) {
      new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, 32).set(imageId);
      const status = STATUS[vm.vm_snapshot_save(nowMs)];
      if (status !== 'ok') {
        return { status, text: new TextDecoder().decode(new Uint8Array(memory.buffer, vm.vm_snapshot_text() >>> 0, vm.vm_snapshot_text_len()).slice()) };
      }
      const head = new Uint8Array(memory.buffer, vm.vm_snapshot_buffer() >>> 0, vm.vm_snapshot_len() >>> 0);
      return { status, head, extents: this.snapshotExtents() };
    },

    // The snapshot buffer: where snapshotLoad reads the header and sections from.
    snapshotBuffer: () => new Uint8Array(memory.buffer, vm.vm_snapshot_buffer() >>> 0, vm.vm_snapshot_capacity() >>> 0),

    // Loads the snapshot whose first `len` bytes (header and sections) are in the snapshot buffer
    // into this machine (set up like the one it was taken of, before boot, before any vCPU ran).
    // Returns { status, text, extents }: on 'ok', the data goes to the extents; then
    // snapshotLoaded. `text` says why on a mismatch.
    snapshotLoad(imageId, len) {
      new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, 32).set(imageId);
      const status = STATUS[vm.vm_snapshot_load(len)] ?? 'snapshot_corrupt';
      const text = new TextDecoder().decode(new Uint8Array(memory.buffer, vm.vm_snapshot_text() >>> 0, vm.vm_snapshot_text_len()).slice());
      return { status, text, extents: status === 'ok' ? this.snapshotExtents() : [] };
    },

    snapshotExtents() {
      const n = vm.vm_snapshot_n_extents() >>> 0;
      const f = new Float64Array(memory.buffer, vm.vm_snapshot_extents() >>> 0, 2 * n);
      return Array.from({ length: n }, (_, i) => [f[2 * i], f[2 * i + 1]]);
    },

    // The snapshot's data is in place: the machine can run.
    snapshotLoaded: () => vm.vm_snapshot_loaded(),

    // After a resume: a new VM generation ID (16 bytes), which the guest's kernel reseeds its RNG
    // from (dev/vmgenid.zig).
    renewGeneration(id) {
      new Uint8Array(memory.buffer, vm.vm_boot_buffer() >>> 0, 16).set(id);
      vm.vm_renew_generation();
    },

    // The real-time clock: the epoch time (seconds, with a fraction) when the counter was zero.
    setRtc: (epochSeconds) => vm.vm_set_rtc(epochSeconds),

    // Where guest RAM is in the memory.
    ramAddress: enginePages * WASM_PAGE,
    ramBytes: ramPages * WASM_PAGE,

    // The PL011 output since the last take (of any vCPU), copied out of the shared memory, and
    // where it starts in the whole output: vCPUs take it in turns, so the host puts the chunks
    // in order by `at`.
    takeUart() {
      const len = vm.vm_uart_take(cpu);
      const bytes = new Uint8Array(memory.buffer, vm.vm_uart_buffer(cpu) >>> 0, len).slice();
      return { bytes, at: Number(vm.vm_uart_at(cpu)) };
    },

    // Queues terminal input for the PL011's receive FIFO; returns how many bytes it took (the
    // rest has to be offered again once the guest has read some).
    input(bytes) {
      const n = Math.min(bytes.length, INPUT_CAPACITY);
      new Uint8Array(memory.buffer, vm.vm_uart_input_buffer() >>> 0, n).set(bytes.subarray(0, n));
      return vm.vm_uart_input(n) >>> 0;
    },

    // (u64 exports come as signed BigInts: unsigned, so a kernel address prints as 0xffff...)
    pc: () => BigInt.asUintN(64, vm.vm_pc(cpu)),
    insns: () => Number(vm.vm_insns(cpu)),

    // The exception state (main.zig vm_debug), as hex strings.
    exception() {
      const hex = (i) => `0x${BigInt.asUintN(64, vm.vm_debug(cpu, i)).toString(16)}`;
      return { pstate: hex(0), elr: hex(1), esr: hex(2), far: hex(3) };
    },

    stats() {
      const s = Object.fromEntries(STATS.map((name, i) => [name, Number(vm.vm_stat(cpu, i))]));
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
