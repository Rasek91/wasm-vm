// One vCPU worker: instantiates the engine on the shared memory and runs its vCPU in budget slices
// on the host's clock. vCPU 0's worker also sets the machine up and loads a bare ELF, boots a
// Linux kernel, or boots a full disk with the direct loader (the kernel, initrd and command line
// from the disk's boot configuration); the page starts the other vCPUs' workers once it has.
// PL011 output, progress and the stop reason go to the main thread; terminal input comes from it,
// to vCPU 0's worker. With a network card, vCPU 0's worker also runs the network (net.js NetHost):
// the Wisp server's messages come from the main thread's WebSocket, and what to send goes back.
// With a shared directory it serves that too (share.js ShareHost). With a display it attaches the
// virtio-gpu and the input devices and hands the page's input events to them (display.js
// DisplayHost); the page reads the display from the shared memory itself.
//
// A disk the page pulled from an OCI registry (oci.js) is read from its pack in OPFS instead of
// fetched, and the container's cpio (what to run) is appended to the initrd.
//
// Disk writes go to an overlay per disk (disk.js Overlay), in OPFS (snapshot.js DISKS) unless the
// page says not to or OPFS is busy (another tab has the disk), then in memory. The overlays are
// compacted (Overlay.compact) a moment after the start and whenever a snapshot is deleted (in any
// tab: snapshot.js removeSnapshot says so on a BroadcastChannel), in steps between slices. Snapshots: the page
// pauses every worker between slices ('pause', each answers 'paused'), has vCPU 0's save the machine
// ('snapshot': snapshot.js saveSnapshot, its data copied aside and compressed by a pool of workers
// this one starts, snapshot.js Pool), and lets them go on ('resume') once vCPU 0's says the state is
// saved ('snapshot-saved'), while the copies are still being compressed ('snapshot-done' when the
// snapshot is written). A page resuming a snapshot gives vCPU 0's
// worker `resume` (its meta.json): it sets the machine up as usual, then loads the snapshot instead
// of booting (decompressed by the pool). With ?catchup=1 the guest's clock then catches up with the
// time the snapshot sat, at the first quiet moment (`catchUp`).
//
// Check mode (one vCPU) replays: the guest's clock follows its instructions, the RTC starts at a
// fixed time, and the host's replies reach the guest at fixed instruction counts. After every
// slice the worker takes the requests the guest made to the disks and the shared directory, and
// it runs the next slice only once it has answered all of them (in the order taken), however long
// the fetches or OPFS take: the vCPU waits in wall time, not in guest time (engine/vm/inorder.zig;
// the engine refuses to run before that, `host`). Inputs from outside (terminal input, the Wisp
// server's messages, the display's input events) reach the guest only at the start of a slice
// and are logged with its instruction count, or come from a recorded log instead (replay.js).
// A slice runs exactly BUDGET instructions (unless the vCPU stops before), so its start doesn't
// depend on the JIT (engine/vm/machine.zig `exact`).
// The PL011 output carries the instruction count of the slice it came from. A snapshot waits until
// the host owes the guest nothing, and keeps the disks' writes (in memory here): a run resumed
// from it goes on in lockstep.
import { createVm } from './vm.js';
import { Disk, DiskHost, MemoryStore, Overlay } from './disk.js';
import { BOOT_PATIENCE_MS, fetchRetry, readProgress, watch } from './retry.js';
import { SyncFiles, opfsDirectory, syncAccess } from './opfs.js';
import { NetHost } from './net.js';
import { appendCpio, caCpio } from './fetchnet.js';
import { ShareHost } from './share.js';
import { DisplayHost } from './display.js';
import { InputLog } from './replay.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often
const MAX_IDLE_MS = 100; // WFI without an armed timer, or powered off: look again this often
const DISK_SLICE_MS = 2; // while disk chunks are on their way: return to the event loop this often
// Resuming: the guest's clock catches up when every vCPU waits for an interrupt with no timer due
// for this long.
const QUIET_MS = 50;

// Terminal input (vCPU 0's worker only) waits here until the PL011 takes it.
let input = new Uint8Array(0);
let feed = () => {};
// vCPU 0's worker's network, shared directory and display, if the page has them.
let net = null;
let share = null;
let display = null;
let gpu = null; // the display, if it has a 3D renderer to poll (gpu=virgl)
// Paused for a snapshot: the next slice waits in `parked` until 'resume'.
let paused = false;
let parked = null;
// vCPU 0's worker: what snapshots need (set by start), and the workers that compress and
// decompress their data (snapshot.js Pool, started the first time it's needed).
let machine = null;
let pool = null;
// snapshot.js, loaded by vCPU 0's worker only (when it has a disk, or a snapshot to take or resume).
const snapshots = () => import('./snapshot.js');
const getPool = () => (pool ??= snapshots().then((s) => s.Pool.start(machine.memory)).catch((e) => {
  pool = null;
  throw e;
}));
let thisCpu = -1;
// Resuming a snapshot with ?catchup=1 (main.js gives the workers `clockJump`, shared by them all):
// the guest's clock goes on from the snapshot's, then catches up with the time the snapshot sat in
// one jump of its counter, as if the guest had slept that long. The jump waits for a quiet moment:
// every vCPU in WFI with no timer due for QUIET_MS (a busy guest catches up once it idles). A
// kernel that is just waiting for its next timer takes any jump as a long sleep, while one in the
// middle of something takes the time that passed in a moment for a stall: an RCU grace period under
// way, a CPU running a task (soft lockup), systemd's watchdogs for its services. Float64s: 0 the
// milliseconds added to the clock (0 until the jump), 1 the time the snapshot sat, 2 the host's
// time at the resume, then per vCPU the host's time until which it is quiet (0 while it runs);
// after them an Int32, set by the worker that makes the jump. Null once the jump is made.
let catchUp = null;
const hostNow = () => performance.timeOrigin + performance.now();
// vCPU 0's worker in check mode: the inputs from outside, delivered at the start of a slice.
let inputs = null;

onmessage = ({ data }) => {
  switch (data.type) {
    case 'pause':
      paused = true;
      postMessage({ type: 'paused', cpu: thisCpu });
      return;
    case 'resume': {
      paused = false;
      const p = parked;
      parked = null;
      p?.();
      return;
    }
    case 'snapshot':
      snapshot(data.meta).then((meta) => postMessage({ type: 'snapshot-done', meta }),
        (e) => postMessage({ type: 'snapshot-failed', message: e.message }));
      return;
    case 'flush':
      for (const d of disks) d.disk.flush();
      share?.flush();
      return;
  }
  if (data.type === 'input' || data.type?.startsWith('net-') || data.type?.startsWith('display-')) {
    if (inputs) inputs.add(data);
    else deliver(data);
    return;
  }
  start(data).catch((e) => postMessage({ type: 'error', cpu: data.cpu, message: e.message }));
};

// Hands an input from outside to the guest: terminal input to the PL011, the Wisp server's
// messages to the network, the display's input events to the input devices.
function deliver(data) {
  if (data.type.startsWith('net-')) {
    net?.handle(data);
  } else if (data.type.startsWith('display-')) {
    display?.handle(data);
  } else {
    const joined = new Uint8Array(input.length + data.bytes.length);
    joined.set(input);
    joined.set(data.bytes, input.length);
    input = joined;
    feed();
  }
}

async function fetchBytes(url) {
  return new Uint8Array(await fetchRetry(url, { patience: BOOT_PATIENCE_MS }));
}

// The fetches waiting for the network (the disks' chunks, the kernel), for the status line.
watch((wait) => postMessage({ type: 'net-wait', wait }));

// vCPU 0's worker owns the disks, if there are any: a DiskHost each.
let disks = [];

// The disks' overlays compacted (snapshot.js compactOverlay) `ms` from now; again later if an
// export was reading them (or it failed).
const COMPACT_START_MS = 2000;
const COMPACT_DELETED_MS = 300;
const COMPACT_RETRY_MS = 10_000;
let compactTimer = null;
let compacting = false;
let compactAgain = false;
function compactSoon(ms) {
  clearTimeout(compactTimer);
  compactTimer = setTimeout(compactDisks, ms);
}
async function compactDisks() {
  if (compacting) {
    compactAgain = true;
    return;
  }
  compacting = true;
  let retry = false;
  try {
    const s = await snapshots();
    for (const d of disks) {
      const o = d.disk.overlay;
      try {
        if (!o.store.persistent) await o.compact(async () => []);
        else if ((await s.compactOverlay(d.disk.id, o)) === false) retry = true;
      } catch (e) {
        console.warn(`compacting the disk overlay: ${e.message}`);
        retry = true;
      }
    }
  } finally {
    compacting = false;
  }
  if (compactAgain) {
    compactAgain = false;
    compactSoon(0);
  } else if (retry) {
    compactSoon(COMPACT_RETRY_MS);
  }
}

const diskHost = {
  poll: () => disks.forEach((d) => d.poll()),
  get busy() {
    return disks.some((d) => d.busy);
  },
  // The disks' counters added up (error: the first one).
  stats() {
    const all = disks.map((d) => d.stats());
    const sum = { ...all[0] };
    for (const s of all.slice(1)) {
      for (const [k, v] of Object.entries(s)) if (typeof v === 'number') sum[k] += v;
      sum.error ??= s.error;
    }
    return sum;
  },
};

// Boots a full disk with the direct loader: runs it until the chunks it reads have all arrived,
// then boots the entry it found with its command line (or `append` instead), plus `extra`.
async function bootDisk(vm, memory, { append, extra, entry, seed, fetchCa }) {
  const t0 = performance.now();
  vm.onDiskRead((d, offset, len, dst) => disks[d].disk.readNow(offset, len, dst ? new Uint8Array(memory.buffer, dst, len) : null));
  let rounds = 0;
  let result;
  // Each round reads it all again: the caches keep every chunk until it's done (disk.js `hold`).
  for (const d of disks) d.disk.hold(true);
  try {
    while ((result = vm.loadDisk(entry ?? '')).status === 'disk_pending') {
      rounds++;
      await disks[0].disk.settle();
    }
  } finally {
    for (const d of disks) d.disk.hold(false);
  }
  if (result.status !== 'ok') throw new Error(`the direct loader: ${result.text || result.status}`);
  const newline = result.text.indexOf('\n');
  const found = result.text.slice(0, newline);
  const cmdline = [append ?? found, extra].filter((s) => s).join(' ');
  vm.boot(cmdline, seed, fetchCa);
  const s = disks[0].disk.stats();
  postMessage({ type: 'loaded', what: result.text.slice(newline + 1), cmdline, rounds, ms: performance.now() - t0,
    fetches: s.fetches, fetchedBytes: s.fetchedBytes });
}

// The disk's overlay: in OPFS unless `persist` is false or that fails (then in memory, with a
// warning that the page shows for good: `memoryOnly`). `kept`: the files of its overlay in memory
// before the machine restarted (release), which it goes on with.
async function openOverlay(spec, persist, kept = null) {
  const n = spec.size / spec.chunk_size;
  if (kept) return new Overlay(new MemoryStore(kept), spec.chunk_size, n);
  if (persist && !syncAccess()) {
    postMessage({ type: 'warning', memoryOnly: true, message: 'this browser can\'t write OPFS files from a worker: the disk\'s writes are kept in memory only' });
  } else if (persist) {
    try {
      const store = await SyncFiles.open(`${(await snapshots()).DISKS}/${spec.id}`, ['index', 'data']);
      try {
        return new Overlay(store, spec.chunk_size, n);
      } catch (e) {
        store.close();
        throw e;
      }
    } catch (e) {
      postMessage({ type: 'warning', memoryOnly: true, message: `the disk's overlay can't be in OPFS (${e.message}): its writes are kept in memory only` });
    }
  }
  return new Overlay(new MemoryStore(), spec.chunk_size, n);
}

// A disk of the page's OCI pull (oci.js): its chunks in a file of OPFS, `pack`, chunk i in slot
// `slots[i]`, the slot at `offsets[slot]` up to the next one's (compressed: the disk's
// `compression` says how, and Disk decompresses), or (older builds) a chunk's size each, slot k
// at k * the chunk size.
async function packLoader({ pack, slots, offsets = null, chunk_size: chunkSize }) {
  const names = pack.split('/');
  const name = names.pop();
  const file = await (await (await opfsDirectory(names.join('/'), false)).getFileHandle(name)).getFile();
  return async (i) => {
    const s = slots[i];
    const [at, end] = offsets ? [offsets[s], offsets[s + 1]] : [s * chunkSize, (s + 1) * chunkSize];
    return file.slice(at, end).arrayBuffer();
  };
}

// vCPU 0's worker, every vCPU paused: saves the machine (snapshot.js saveSnapshot). Check mode's
// disks keep their writes in memory: the snapshot keeps them.
async function snapshot(meta) {
  if (!machine) throw new Error('the machine is still starting');
  const volatile = disks.find((d) => !d.disk.overlay.store.persistent);
  if (volatile && !machine.check) throw new Error("a disk's overlay is in memory (?overlay=0, or OPFS was busy): the snapshot couldn't go back to its writes");
  // The shared directory's host finishes what it's doing first (with no vCPU running, nothing new
  // comes in), and in check mode the disks' too: their replies reach the guest at fixed points.
  for (let tries = 0; ; tries++) {
    while (share?.pending) await share.pending;
    if (machine.check) await hostOwed();
    try {
      return await (await snapshots()).saveSnapshot({ ...machine, disks: disks.map((d) => d.disk), meta, pool: getPool,
        saved: () => postMessage({ type: 'snapshot-saved' }) });
    } catch (e) {
      if (!/snapshot_busy/.test(e.message) || tries > 100) {
        // The pool may be stuck halfway: the next snapshot starts another.
        pool?.then((p) => p.terminate(), () => {});
        pool = null;
        throw e;
      }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  }
}

async function start({ module, memory, mem, cpu, nCpus, bare, kernel, initrd, append, extra, entry, seed, enginePages,
  ramPages, jit, threshold, check, timeOrigin, rtc = null, image, network, shared, screen, overlay = true, imageId, resume,
  replay = null, fetchCa = null, container = null, clockJump = null, cacheBytes, sizes = null, kept = [] }) {
  thisCpu = cpu;
  if (clockJump) {
    catchUp = { f: new Float64Array(clockJump, 0, 3 + nCpus), made: new Int32Array(clockJump, 8 * (3 + nCpus), 1), nCpus };
  }
  // Before anything else: inputs that come in meanwhile wait for the first slice.
  if (check && cpu === 0) inputs = new InputLog(deliver, replay);
  const vm = await createVm({ module, memory, mem, cpu, nCpus, enginePages, ramPages, jit, threshold, check });
  // The guest's counter runs on the page's clock, the same for every vCPU (plus the catch-up).
  const shift = catchUp?.f;
  const now = shift ? () => performance.timeOrigin + performance.now() - timeOrigin + shift[0] :
    () => performance.timeOrigin + performance.now() - timeOrigin;

  // Time in vm_run (for MIPS), asleep in WFI, and (check mode) waiting for the host's replies.
  const clock = { ms: 0, idleMs: 0, idles: 0, hostMs: 0, hostWaits: 0, started: 0, insns0: 0 };
  if (cpu === 0) {
    const rngSeed = seed === null ? crypto.getRandomValues(new Uint8Array(64)) : seedBytes(seed);
    // The guest's real-time clock: the counter runs from the page's time origin (or from `rtc`;
    // resuming, minus the catch-up, which the counter gets later).
    vm.setRtc(rtc ?? (timeOrigin - (catchUp?.f[1] ?? 0)) / 1000);
    for (const d of image?.disks ?? []) {
      const disk = new Disk({ base: image.base, ...d }, { overlay: await openOverlay(d, overlay, kept.find((k) => k.id === d.id)?.files),
        load: d.pack ? await packLoader(d) : null, cacheBytes });
      disk.id = d.id;
      disks.push(new DiskHost(vm, disk, memory, vm.ramAddress, { ordered: check }));
    }
    // The network card goes into the slot after the disks.
    if (network) net = new NetHost(vm, network, (message, transfer) => postMessage(message, transfer));
    // The shared directory after it.
    if (shared) share = await ShareHost.open(vm, memory, shared, { check });
    // The display and its input devices after that.
    if (screen) display = new DisplayHost(vm, screen);
    if (display?.virgl) gpu = display;
    machine = { vm, memory, imageId, now, check };
    if (resume) {
      const r = await (await snapshots()).resumeSnapshot({ vm, memory, imageId, disks: disks.map((d) => d.disk), meta: resume, pool: getPool });
      if (catchUp) catchUp.f[2] = hostNow();
      postMessage({ type: 'resumed', ...r });
    } else if (kernel) {
      // Both downloaded first, the page showing how far (main.js 'download'), then unpacked.
      const fetchFile = (url, size) => fetchRetry(url, { patience: BOOT_PATIENCE_MS,
        read: readProgress((p) => postMessage({ type: 'download', url, ...p }), size) });
      const kernelBytes = await fetchFile(kernel, sizes?.kernel);
      let initrdBytes = initrd && (await fetchFile(initrd, sizes?.initrd));
      postMessage({ type: 'unpacking' });
      const t0 = performance.now();
      vm.loadKernel(kernelBytes);
      // At the end of the initramfs: what an image of the page's OCI pull runs (/container/), and
      // the fetch network's CA (/wasm-vm/ca.pem), for the image's /init to add to the guest's CA
      // bundle. The CA is in the device tree too (for any guest, also from the disk: below).
      if (initrdBytes) {
        if (container) initrdBytes = appendCpio(initrdBytes, container);
        if (fetchCa) initrdBytes = appendCpio(initrdBytes, caCpio(fetchCa));
        vm.loadInitrd(initrdBytes);
      }
      vm.boot(append, rngSeed, fetchCa);
      postMessage({ type: 'booting', loadMs: performance.now() - t0 });
    } else if (image?.boot === 'disk') {
      await bootDisk(vm, memory, { append, extra, entry, seed: rngSeed, fetchCa });
    } else {
      vm.load(await fetchBytes(bare));
    }
  }
  if (cpu === 0 && disks.length > 0) {
    compactSoon(COMPACT_START_MS);
    if (typeof BroadcastChannel === 'function') {
      new BroadcastChannel((await snapshots()).CHANNEL).onmessage = ({ data }) => data?.type === 'removed' && compactSoon(COMPACT_DELETED_MS);
    }
  }
  postMessage({ type: 'ready', cpu, display: display && { address: display.address, devices: display.devices, virgl: display.virgl } });
  clock.started = performance.now();
  // Counted from here (a resumed vCPU's count starts at the snapshot's).
  clock.insns0 = vm.insns();
  // Offers the pending input to the PL011: when it arrives (which wakes a vCPU waiting for the
  // interrupt) and after every slice, while the guest hasn't read enough to take it all.
  feed = () => {
    if (input.length > 0) input = input.subarray(vm.input(input));
  };

  // Yield through a MessageChannel: setTimeout(0) is clamped to 4 ms when nested.
  const channel = new MessageChannel();
  channel.port1.onmessage = () => run(vm, clock, now, channel.port2, check);
  run(vm, clock, now, channel.port2, check);
}

// Runs slices until the vCPU stops or waits for an interrupt, yielding regularly so the worker
// stays responsive. In check mode a slice starts only once the host owes the guest nothing.
function run(vm, clock, now, port, check) {
  if (paused) {
    parked = () => run(vm, clock, now, port, check);
    return;
  }
  const start = performance.now();
  if (catchUp) catchUp.f[3 + vm.cpu] = 0;
  const disk = disks.length > 0 ? diskHost : null;
  disk?.poll();
  net?.poll();
  share?.poll();
  gpu?.poll();
  let owed = check ? hostOwed() : null;
  const deadline = start + (disk?.busy ? DISK_SLICE_MS : SLICE_MS);
  let stop = null;
  let failed = null;
  if (!owed) {
    do {
      if (inputs) {
        try {
          const made = inputs.due(vm.insns());
          if (made.length > 0) postMessage({ type: 'inputs', entries: made });
        } catch (e) {
          failed = e.message;
          break;
        }
      }
      stop = vm.run(BUDGET, now());
      drainUart(vm);
      feed();
      disk?.poll();
      net?.poll();
      share?.poll();
      gpu?.poll();
      if (check) owed = hostOwed();
    } while (stop === 'budget' && !owed && performance.now() < deadline);
  }
  const end = performance.now();
  clock.ms += end - start;
  if (catchUp) catchUpWhenQuiet(vm, stop === 'idle' ? vm.idleMs() : null);

  const progress = () => ({ cpu: vm.cpu, insns: vm.insns() - clock.insns0, ms: clock.ms, idleMs: clock.idleMs, idles: clock.idles,
    hostMs: clock.hostMs, hostWaits: clock.hostWaits, wallMs: end - clock.started, disk: disk?.stats(), net: net?.stats(),
    share: share?.stats(), display: display?.stats(), inputs: inputs && { replaying: inputs.replaying, left: inputs.left, dropped: inputs.dropped } });
  if (failed) {
    postMessage({ type: 'error', cpu: vm.cpu, message: failed });
    return;
  }
  if (stop === 'host' && !owed) {
    // The engine waits for a reply this worker doesn't know it owes: it would never come.
    postMessage({ type: 'error', cpu: vm.cpu, message: 'check mode: the engine waits for a device reply the host never got a request for' });
    return;
  }
  if (owed) {
    // Check mode: the vCPU waits for the host (after a WFI too: the replies end it, the clock
    // doesn't skip ahead).
    clock.hostWaits++;
    if (stop === 'idle') clock.idles++;
    postMessage({ type: 'running', ...progress(), stats: vm.stats() });
    const waiting = performance.now();
    owed.then(() => {
      clock.hostMs += performance.now() - waiting;
      run(vm, clock, now, port, check);
    });
  } else if (stop === 'budget') {
    postMessage({ type: 'running', ...progress(), stats: vm.stats() });
    port.postMessage(null);
  } else if (stop === 'idle') {
    // WFI (or off): sleep until woken or the next timer interrupt is due.
    const wait = vm.idleMs();
    const ms = Math.min(wait < 0 ? MAX_IDLE_MS : wait, MAX_IDLE_MS);
    clock.idles++;
    postMessage({ type: 'running', ...progress(), stats: vm.stats() });
    const asleep = performance.now();
    vm.sleep(ms).then(() => {
      clock.idleMs += performance.now() - asleep;
      run(vm, clock, now, port, check);
    });
  } else {
    const stopped = { type: 'stopped', reason: stop, pc: vm.pc(), ...progress(), stats: vm.stats(), report: vm.report(),
      exception: vm.exception() };
    // Powered off or reset (not in check mode, whose run ends there): the page may start the
    // machine again, in new workers, so the disks and the shared directory let go of their files
    // first; the disks' writes kept in memory go with the message, for the new machine.
    if (vm.cpu !== 0 || check || (stop !== 'poweroff' && stop !== 'reset')) postMessage(stopped);
    else {
      release().then(({ kept, transfer }) => postMessage({ ...stopped, kept }, transfer), (e) => {
        console.warn(`releasing the disks: ${e.message}`);
        postMessage(stopped);
      });
    }
  }
}

// vCPU 0's worker, the machine stopped: the disks' writes made durable and their OPFS files closed,
// and the shared directory's (open files committed, the metadata written). Returns the overlays
// kept in memory: [{ id, files }] (MemoryStore files), and their pages' buffers (to transfer).
async function release() {
  clearTimeout(compactTimer);
  for (let tries = 0; compacting && tries < 500; tries++) await new Promise((resolve) => setTimeout(resolve, 10));
  if (share) {
    while (share.pending) await share.pending;
    await share.tree.forget();
    await share.flush();
    share = null;
  }
  const kept = [];
  const transfer = [];
  for (const d of disks) {
    const store = d.disk.overlay.store;
    d.disk.flush();
    if (!store.persistent) {
      kept.push({ id: d.disk.id, files: store.files });
      for (const f of store.files.values()) for (const page of f.pages.values()) transfer.push(page.buffer);
    }
    store.close();
  }
  disks = [];
  return { kept, transfer };
}

// After a slice of a resumed machine whose clock hasn't caught up yet (`catchUp`): notes whether the
// vCPU waits for an interrupt (`idleMs` until its next timer, -1 none) or runs (null), and makes
// the jump if every vCPU is quiet now. Then wakes them all, to see it.
function catchUpWhenQuiet(vm, idleMs) {
  const { f, made, nCpus } = catchUp;
  if (Atomics.load(made, 0) !== 0) {
    catchUp = null;
    return;
  }
  const t = hostNow();
  f[3 + vm.cpu] = idleMs === null ? 0 : idleMs < 0 ? Infinity : t + idleMs;
  for (let c = 0; c < nCpus; c++) if (!(f[3 + c] >= t + QUIET_MS)) return;
  catchUp = null;
  if (Atomics.compareExchange(made, 0, 0, 1) !== 0) return;
  f[0] = f[1];
  for (let c = 0; c < nCpus; c++) vm.kick(c);
  postMessage({ type: 'caught-up', ms: f[1], afterMs: t - f[2] });
}

// Check mode: a promise that resolves once the host has answered every request the guest made to
// the disks and the shared directory so far, or null if it has.
function hostOwed() {
  const waits = disks.filter((d) => d.busy).map((d) => d.idle());
  if (share?.pending) waits.push(shareIdle());
  return waits.length > 0 ? Promise.all(waits) : null;
}

async function shareIdle() {
  while (share.pending) await share.pending;
}

// The kernel's RNG seed from a number (?seed=): the number's 4 bytes, then zeros.
function seedBytes(seed) {
  const bytes = new Uint8Array(64);
  new DataView(bytes.buffer).setUint32(0, seed, true);
  return bytes;
}

// The PL011 output since the last slice, with the instruction count it was taken at.
function drainUart(vm) {
  const { bytes, at } = vm.takeUart();
  if (bytes.length > 0) postMessage({ type: 'uart', bytes, at, insns: vm.insns() }, [bytes.buffer]);
}
