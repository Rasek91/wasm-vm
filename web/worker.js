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
// Disk writes go to an overlay per disk (disk.js Overlay), in OPFS (snapshot.js DISKS) unless the
// page says not to or OPFS is busy (another tab has the disk), then in memory. Snapshots: the page
// pauses every worker between slices ('pause', each answers 'paused'), has vCPU 0's save the machine
// ('snapshot': snapshot.js saveSnapshot), then lets them go on ('resume'). A page resuming a snapshot
// gives vCPU 0's worker `resume` (its meta.json): it sets the machine up as usual, then loads the
// snapshot instead of booting.
import { createVm } from './vm.js';
import { Disk, DiskHost, MemoryStore, Overlay } from './disk.js';
import { SyncFiles, syncAccess } from './opfs.js';
import { DISKS, resumeSnapshot, saveSnapshot } from './snapshot.js';
import { NetHost } from './net.js';
import { ShareHost, openTree } from './share.js';
import { DisplayHost } from './display.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often
const MAX_IDLE_MS = 100; // WFI without an armed timer, or powered off: look again this often
const DISK_SLICE_MS = 2; // while disk chunks are on their way: return to the event loop this often

// Terminal input (vCPU 0's worker only) waits here until the PL011 takes it.
let input = new Uint8Array(0);
let feed = () => {};
// vCPU 0's worker's network, shared directory and display, if the page has them.
let net = null;
let share = null;
let display = null;
// Paused for a snapshot: the next slice waits in `parked` until 'resume'.
let paused = false;
let parked = null;
// vCPU 0's worker: what snapshots need (set by start).
let machine = null;
let thisCpu = -1;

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
      return;
  }
  if (data.type?.startsWith('net-')) {
    net?.handle(data);
    return;
  }
  if (data.type?.startsWith('display-')) {
    display?.handle(data);
    return;
  }
  if (data.type === 'input') {
    const joined = new Uint8Array(input.length + data.bytes.length);
    joined.set(input);
    joined.set(data.bytes, input.length);
    input = joined;
    feed();
    return;
  }
  start(data).catch((e) => postMessage({ type: 'error', cpu: data.cpu, message: e.message }));
};

async function fetchBytes(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${url}: ${response.status} ${response.statusText}`);
  return new Uint8Array(await response.arrayBuffer());
}

// vCPU 0's worker owns the disks, if there are any: a DiskHost each.
let disks = [];

const diskHost = {
  poll: () => disks.forEach((d) => d.poll()),
  get busy() {
    return disks.some((d) => d.busy);
  },
  settled: () => Promise.race(disks.filter((d) => d.busy).map((d) => d.settled())),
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
async function bootDisk(vm, memory, { append, extra, entry, seed }) {
  const t0 = performance.now();
  vm.onDiskRead((d, offset, len, dst) => disks[d].disk.readNow(offset, len, dst ? new Uint8Array(memory.buffer, dst, len) : null));
  let rounds = 0;
  let result;
  while ((result = vm.loadDisk(entry ?? '')).status === 'disk_pending') {
    rounds++;
    await disks[0].disk.settle();
  }
  if (result.status !== 'ok') throw new Error(`the direct loader: ${result.text || result.status}`);
  const newline = result.text.indexOf('\n');
  const found = result.text.slice(0, newline);
  const cmdline = [append ?? found, extra].filter((s) => s).join(' ');
  vm.boot(cmdline, seed);
  const s = disks[0].disk.stats();
  postMessage({ type: 'loaded', what: result.text.slice(newline + 1), cmdline, rounds, ms: performance.now() - t0,
    fetches: s.fetches, fetchedBytes: s.fetchedBytes });
}

// The disk's overlay: in OPFS unless `persist` is false or that fails (then in memory, with a warning).
async function openOverlay(spec, persist) {
  const n = spec.size / spec.chunk_size;
  if (persist && syncAccess()) {
    try {
      const store = await SyncFiles.open(`${DISKS}/${spec.id}`, ['index', 'data']);
      try {
        return new Overlay(store, spec.chunk_size, n);
      } catch (e) {
        store.close();
        throw e;
      }
    } catch (e) {
      postMessage({ type: 'warning', message: `the disk's overlay can't be in OPFS (${e.message}): its writes are kept in memory only` });
    }
  }
  return new Overlay(new MemoryStore(), spec.chunk_size, n);
}

// vCPU 0's worker, every vCPU paused: saves the machine (snapshot.js saveSnapshot).
async function snapshot(meta) {
  if (!machine) throw new Error('the machine is still starting');
  if (machine.check) throw new Error('check mode has no snapshots');
  const volatile = disks.find((d) => !d.disk.overlay.store.persistent);
  if (volatile) throw new Error("a disk's overlay is in memory (?overlay=0, or OPFS was busy): the snapshot couldn't go back to its writes");
  // The shared directory's host finishes what it's doing first (with no vCPU running, nothing new
  // comes in).
  for (let tries = 0; ; tries++) {
    while (share?.pending) await share.pending;
    try {
      return await saveSnapshot({ ...machine, disks: disks.map((d) => d.disk), meta });
    } catch (e) {
      if (!/snapshot_busy/.test(e.message) || tries > 100) throw e;
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  }
}

async function start({ module, memory, mem, cpu, nCpus, bare, kernel, initrd, append, extra, entry, seed, enginePages,
  ramPages, jit, threshold, check, timeOrigin, image, network, shared, screen, overlay = true, imageId, resume }) {
  thisCpu = cpu;
  const vm = await createVm({ module, memory, mem, cpu, nCpus, enginePages, ramPages, jit, threshold, check });
  // The guest's counter runs on the page's clock, the same for every vCPU.
  const now = () => performance.timeOrigin + performance.now() - timeOrigin;

  const clock = { ms: 0, idleMs: 0, idles: 0, started: 0, insns0: 0 }; // time in vm_run (for MIPS), asleep in WFI
  if (cpu === 0) {
    const rngSeed = seed === null ? crypto.getRandomValues(new Uint8Array(64)) : seedBytes(seed);
    // The guest's real-time clock: the counter runs from the page's time origin.
    vm.setRtc(Math.floor(timeOrigin / 1000));
    for (const d of image?.disks ?? []) {
      const disk = new Disk({ base: image.base, ...d }, { overlay: await openOverlay(d, overlay) });
      disk.id = d.id;
      disks.push(new DiskHost(vm, disk, memory, vm.ramAddress));
    }
    // The network card goes into the slot after the disks.
    if (network) net = new NetHost(vm, network, (message, transfer) => postMessage(message, transfer));
    // The shared directory after it.
    if (shared) share = new ShareHost(vm, memory, await openTree(shared), shared.tag);
    // The display and its input devices after that.
    if (screen) display = new DisplayHost(vm, screen);
    machine = { vm, memory, imageId, now, check };
    if (resume) {
      const r = await resumeSnapshot({ vm, memory, imageId, disks: disks.map((d) => d.disk), meta: resume });
      postMessage({ type: 'resumed', ...r });
    } else if (kernel) {
      const t0 = performance.now();
      vm.loadKernel(await fetchBytes(kernel));
      if (initrd) vm.loadInitrd(await fetchBytes(initrd));
      vm.boot(append, rngSeed);
      postMessage({ type: 'booting', loadMs: performance.now() - t0 });
    } else if (image?.boot === 'disk') {
      await bootDisk(vm, memory, { append, extra, entry, seed: rngSeed });
    } else {
      vm.load(await fetchBytes(bare));
    }
  }
  postMessage({ type: 'ready', cpu, display: display && { address: display.address, devices: display.devices } });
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
// stays responsive.
function run(vm, clock, now, port, check) {
  if (paused) {
    parked = () => run(vm, clock, now, port, check);
    return;
  }
  const start = performance.now();
  const disk = disks.length > 0 ? diskHost : null;
  disk?.poll();
  net?.poll();
  share?.poll();
  const deadline = start + (disk?.busy ? DISK_SLICE_MS : SLICE_MS);
  let stop;
  do {
    stop = vm.run(BUDGET, now());
    drainUart(vm);
    feed();
    disk?.poll();
    net?.poll();
    share?.poll();
  } while (stop === 'budget' && performance.now() < deadline);
  const end = performance.now();
  clock.ms += end - start;

  const progress = { cpu: vm.cpu, insns: vm.insns() - clock.insns0, ms: clock.ms, idleMs: clock.idleMs, idles: clock.idles,
    wallMs: end - clock.started, disk: disk?.stats(), net: net?.stats(), share: share?.stats(), display: display?.stats() };
  if (stop === 'budget') {
    postMessage({ type: 'running', ...progress, stats: vm.stats() });
    port.postMessage(null);
  } else if (stop === 'idle') {
    // WFI (or off): sleep until woken or the next timer interrupt is due.
    const wait = vm.idleMs();
    const ms = Math.min(wait < 0 ? MAX_IDLE_MS : wait, MAX_IDLE_MS);
    clock.idles++;
    postMessage({ type: 'running', ...progress, stats: vm.stats() });
    const asleep = performance.now();
    // Check mode's clock skips to the next timer in WFI: while the disk or the shared directory has
    // requests out, wait for them instead (the vCPU waits for the device).
    const waits = check ? [disk?.busy && disk.settled(), share?.pending].filter((w) => w) : [];
    const sleep = waits.length > 0 ? Promise.race(waits) : vm.sleep(ms);
    sleep.then(() => {
      clock.idleMs += performance.now() - asleep;
      run(vm, clock, now, port, check);
    });
  } else {
    postMessage({ type: 'stopped', reason: stop, pc: vm.pc(), ...progress, stats: vm.stats(), report: vm.report(),
      exception: vm.exception() });
  }
}

// The kernel's RNG seed from a number (?seed=): the number's 4 bytes, then zeros.
function seedBytes(seed) {
  const bytes = new Uint8Array(64);
  new DataView(bytes.buffer).setUint32(0, seed, true);
  return bytes;
}

function drainUart(vm) {
  const { bytes, at } = vm.takeUart();
  if (bytes.length > 0) postMessage({ type: 'uart', bytes, at }, [bytes.buffer]);
}
