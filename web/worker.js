// One vCPU worker: instantiates the engine on the shared memory and runs its vCPU in budget slices
// on the host's clock. vCPU 0's worker also sets the machine up and loads a bare ELF, boots a
// Linux kernel, or boots a full disk with the direct loader (the kernel, initrd and command line
// from the disk's boot configuration); the page starts the other vCPUs' workers once it has.
// PL011 output, progress and the stop reason go to the main thread; terminal input comes from it,
// to vCPU 0's worker. With a network card, vCPU 0's worker also runs the network (net.js NetHost):
// the Wisp server's messages come from the main thread's WebSocket, and what to send goes back.
// With a shared directory it serves that too (share.js ShareHost). With a display it attaches the
// virtio-gpu and the input devices and hands the page's input events to them (display.js
// DisplayHost); the page reads the display from the shared memory itself. So it does with what the
// guest plays, which this worker keeps on time (sound.js SoundHost).
//
// A disk the page pulled from an OCI registry (oci.js) is read from its pack in OPFS instead of
// fetched, and the container's cpio (what to run) is appended to the initrd.
//
// Disk writes go to an overlay per disk (disk.js Overlay), in OPFS (`place`, vms.js placeOf) unless the
// page says not to or OPFS is busy (another tab has the disk), then in memory. The overlays are
// compacted (Overlay.compact) a moment after the start, a moment after the guest's discards took
// chunks out of their slots, and whenever a snapshot is deleted (in any
// tab: snapshot.js removeSnapshot says so on a BroadcastChannel), in steps between slices. Snapshots: the page
// pauses every worker between slices ('pause', each answers 'paused'), has vCPU 0's save the machine
// ('snapshot': snapshot.js saveSnapshot, its data copied aside and compressed by a pool of workers
// this one starts, snapshot.js Pool), and lets them go on ('resume') once vCPU 0's says the state is
// saved ('snapshot-saved'), while the copies are still being compressed ('snapshot-done' when the
// snapshot is written). A page resuming a snapshot gives vCPU 0's
// worker `resume` (its meta.json): it sets the machine up as usual, then loads the snapshot instead
// of booting (decompressed by the pool). The guest's clock then catches up with the time the
// snapshot sat, in steps at quiet moments (`catchUp`; not with ?catchup=0 or in check mode). With
// `restore` (a meta.json) instead, it puts only the disks back to that snapshot, and boots.
//
// The browser's storage full: the disks hold the guest's requests (disk.js DiskHost), the page pauses
// every worker ('disk-full') and asks the visitor for room; at 'disk-retry' vCPU 0's worker makes the
// held requests again and says how that went ('disk-room', or 'disk-full' again).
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
import { fileLoader } from './diskfile.js';
import { growGpt } from './gpt.js';
import { BOOT_PATIENCE_MS, fetchRetry, readProgress, watch } from './retry.js';
import { SyncFiles, packLoader, syncAccess } from './opfs.js';
import { NetHost } from './net.js';
import { appendCpio, caCpio } from './fetchnet.js';
import { ShareHost } from './share.js';
import { DisplayHost } from './display.js';
import { SoundHost } from './sound.js';
import { InputLog } from './replay.js';

// Guest instructions per vm_run. Small enough that a guest printing in a loop (at least a store
// and a branch per byte) can't fill the engine's 64 KiB PL011 buffer between two drains.
const BUDGET = 100_000;
const SLICE_MS = 20; // return to the event loop this often
const INPUT_EVERY_MS = 10; // input from the page ends a slice early, at most this often
const MAX_IDLE_MS = 100; // WFI without an armed timer, or powered off: look again this often
const IDLE_PROGRESS_MS = 250; // an idle vCPU tells the page how it's doing at most this often
const DISK_SLICE_MS = 2; // while disk chunks are on their way: return to the event loop this often
// Resuming: the guest's clock catches up in steps of STEP_MS while every vCPU waits for an
// interrupt with no timer due for QUIET_MS, and to the next timer while one is due sooner; what is
// left after STEPS_MS in one step (`catchUp`).
const QUIET_MS = 50;
const STEP_MS = 30_000;
const STEPS_MS = 10_000;

// Terminal input (vCPU 0's worker only) waits here until the PL011 takes it.
let input = new Uint8Array(0);
let feed = () => {};
// vCPU 0's worker: the extra terminals (virtio-console's ports, the guest's hvc0 and hvc1) and the
// clipboard's port (the desktop's Weston module: web/clipboard.js) and the guest agent's (web/agent.js),
// not in check mode or for a bare program, and per port the input waiting for the guest to take it.
const CONSOLE_PORTS = 4; // engine/dev/virtio/console.zig n_ports
const TERMINAL_PORTS = 2; // n_consoles
const CLIPBOARD_PORT = 2; // clipboard_port
const AGENT_PORT = 3; // agent_port
let consoles = null;
let agentOpen = false; // a program in the guest has the agent's port open, as the page knows it
// vCPU 0's worker's network, shared directory and display, if the page has them.
let net = null;
let share = null;
let display = null;
let sound = null; // the guest's sound card (sound.js SoundHost)
let gpu = null; // the display, if it has a 3D renderer to poll (gpu=virgl)
// Paused (for a snapshot, or for one of the page's reasons, pause.js: 'pause' and 'resume' say
// which): the next slice waits in `parked` until no reason is left.
const pauses = new Set();
let parked = null;
function unpause(reason) {
  pauses.delete(reason);
  if (pauses.size > 0) return;
  const p = parked;
  parked = null;
  p?.();
}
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
// vCPU 0's worker, not in check mode: input from the page (terminal, keyboard, pointer) ends a slice
// early instead of waiting up to SLICE_MS for its end. A slice can't see messages, only the shared
// memory: `inputSent` is the number of the page's last input message. Only the page writes it (main.js
// sendInput), after it posted that message, which has the number too (`nth`); `inputSeen` is the
// number of the last one handled here (it may be ahead for a moment). While `inputSent` is ahead,
// a message is in the queue: the slice ends, and the queue is handled before the next one. Nobody
// clears anything, so no input is missed because another one was being handled just then.
// A flood of input must not cost the guest its speed: input ends a slice only INPUT_EVERY_MS after it
// ended one (`inputFrom`). (The network's messages never do: they'd cost throughput.)
let inputSent = null;
let inputSeen = 0;
let inputFrom = 0;
const inputWaits = () => inputSent !== null && ((Atomics.load(inputSent, 0) - inputSeen) | 0) > 0;
// Resuming a snapshot (main.js gives the workers `clockJump`, shared by them all, unless check mode):
// the guest's clock goes on from the snapshot's, then catches up with the time the snapshot sat
// (unless ?catchup=0), as if the guest had slept that long. So does the time the page was hidden,
// its vCPUs paused (main.js holdClock takes that time off the clock and restarts STEPS_MS): its counter moves forward in steps, made only
// while every vCPU waits for an interrupt (WFI) and the host owes the guest no disk or shared
// directory replies (a busy guest catches up once it idles). A kernel that is just waiting for its
// next timer takes a step as a sleep, while one in the middle of something would take the time that
// passed in a moment for a stall (a CPU running a task: soft lockup; a task waiting for the disk:
// hung task). If the next timer of any vCPU is due within QUIET_MS (an RCU grace period under way,
// the timers of the last step still settling), the step goes to that timer only: nothing fires
// late, the guest just doesn't wait for it in real time. Otherwise the step is STEP_MS. It is short
// so that the timers that come due in one step fire before the next: a service pings systemd's
// watchdog (every 90 to 135 s of its 3 minutes) before systemd sees it overdue, so nothing gets
// restarted (one jump of the whole time made systemd kill and restart journald, logind, udevd, ...).
// But every step runs the guest's timers that came due, and the jobs they start, before the next
// one: an idle Alpine catches up an hour in under a second, Debian (systemd's services, the hourly
// and daily jobs that came due) takes minutes. So what is left STEPS_MS after the resume goes in
// one step at the next quiet moment (systemd may then restart the services whose watchdog it
// overran; they come back by themselves). While the guest plays or records sound there are no steps at all: ALSA
// takes a card that needs much longer for a buffer than it lasts for broken (an I/O error for
// the program, after 0.1 to 0.2 s of the guest's clock), so the clock catches up after the sound.
// Float64s: 0 the milliseconds added to the clock so far, 1 the time the snapshot sat, 2 the host's
// time at the resume, then per vCPU the host's time of its next timer (Infinity: none) while it
// waits for an interrupt (0 while it runs). After them Int32s: 0 the steps made, times 2 (odd while
// a worker makes one), then per vCPU the steps (times 2) its next timer was measured after: a slice
// that began before the last step saw the old clock, so it doesn't count. `clockShared` holds them;
// `catchUp` also what this worker saw, null while the clock is caught up.
let clockShared = null;
let catchUp = null;
// The prebuilt boot snapshot's resume (main.js): its catch-up is one step, at the first quiet moment.
let quickCatchUp = false;
const hostNow = () => performance.timeOrigin + performance.now();
// vCPU 0's worker in check mode: the inputs from outside, delivered at the start of a slice.
let inputs = null;
// The page's power controls (console.html: Reset, Force off): vCPU 0 stops at the end of its slice
// as if the guest had asked the PSCI for that ('reset' or 'poweroff'), so the page starts the
// machine again or waits for Power on, the disks' writes made durable first.
let halting = null;
// The snapshot being taken, or the last one (a promise that never fails), and whether the machine has ended:
// its disks are being let go of.
let taking = null;
let ended = false;
// The input device with the power button (the keyboard's index): the display's keyboard, or a
// machine without a display has one for it alone. Null: a bare program's machine.
let powerKeyboard = null;

onmessage = ({ data }) => {
  if (data.nth !== undefined) inputSeen = data.nth;
  switch (data.type) {
    case 'pause':
      pauses.add(data.reason ?? 'snapshot');
      postMessage({ type: 'paused', cpu: thisCpu, reason: data.reason ?? 'snapshot' });
      return;
    case 'resume':
      unpause(data.reason ?? 'snapshot');
      return;
    case 'disk-retry':
      retryDisks(data.giveUp).catch((e) => postMessage({ type: 'disk-full', message: e.message }));
      return;
    case 'snapshot':
      taking = snapshot(data.meta).then((meta) => postMessage({ type: 'snapshot-done', meta }),
        (e) => postMessage({ type: 'snapshot-failed', message: e.message }));
      return;
    case 'flush':
      flushDisks();
      if (data.done) Atomics.store(data.done, 0, 1);
      share?.flush();
      return;
    case 'share':
      changeShare(data).then(() => postMessage({ type: 'share-done', id: data.id }), (e) => postMessage({ type: 'share-done', id: data.id, error: e.message }));
      return;
    case 'cd':
      changeCd(data).then((result) => postMessage({ type: 'cd-done', id: data.id, result }), (e) => postMessage({ type: 'cd-done', id: data.id, error: e.message }));
      return;
    case 'boot-chunks':
      postMessage({ type: 'boot-chunks', set: disks[0]?.disk.bootSet() ?? null });
      return;
    case 'halt':
      halting = data.reason === 'reset' ? 'reset' : 'poweroff';
      machine?.vm.kick(thisCpu);
      // (No slice runs any more, so no reason but a snapshot in the making keeps it waiting.)
      for (const reason of [...pauses]) if (reason !== 'snapshot') unpause(reason);
      return;
    case 'console-input':
      // (What the page asks an agent that is gone isn't for the next one.)
      if (!consoles?.[data.port] || (data.port === AGENT_PORT && !agentOpen)) return;
      consoles[data.port] = joinBytes(consoles[data.port], data.bytes);
      feedConsoles();
      return;
  }
  if (data.type === 'input' || data.type === 'power-button' || data.type?.startsWith('net-') || data.type?.startsWith('display-')) {
    if (inputs) inputs.add(data);
    else deliver(data);
    return;
  }
  start(data).catch((e) => postMessage({ type: 'error', cpu: data.cpu, message: e.message, disksFit: e.disksFit }));
};

// Hands an input from outside to the guest: terminal input to the PL011, the Wisp server's
// messages to the network, the display's input events to the input devices, the page's Power off to
// the power button.
function deliver(data) {
  if (data.type === 'power-button') {
    pressPower();
  } else if (data.type.startsWith('net-')) {
    net?.handle(data);
  } else if (data.type.startsWith('display-')) {
    display?.handle(data);
  } else {
    input = joinBytes(input, data.bytes);
    feed();
  }
}

// The machine's power button: the keyboard's KEY_POWER, pressed and let go. Tells the page whether
// a driver took it: with none (the guest is still booting, has no virtio-input, or resumed a
// snapshot of a machine without the button) the page needn't wait for the guest to react.
const EV_KEY = 1;
const KEY_POWER = 116;
function pressPower() {
  const press = (down) => powerKeyboard !== null && machine.vm.inputSend(powerKeyboard, [[EV_KEY, KEY_POWER, down], [0, 0, 0]]);
  postMessage({ type: 'power-button', taken: press(1) && press(0) });
}

function joinBytes(a, b) {
  const joined = new Uint8Array(a.length + b.length);
  joined.set(a);
  joined.set(b, a.length);
  return joined;
}

// Offers the extra terminals' pending input to the guest (when it arrives and after every slice).
function feedConsoles() {
  if (!consoles || !machine) return;
  for (let p = 0; p < consoles.length; p++) {
    if (consoles[p].length > 0) consoles[p] = consoles[p].subarray(machine.vm.consoleInput(p, consoles[p]));
  }
}

// What the guest wrote to the extra terminals since the last slice, to the page, and whether an agent
// has its port open (said before what it wrote).
function drainConsoles(vm) {
  if (!consoles) return;
  if (vm.consoleOpen(AGENT_PORT) !== agentOpen) {
    agentOpen = !agentOpen;
    consoles[AGENT_PORT] = new Uint8Array(0);
    postMessage({ type: 'agent-port', open: agentOpen });
  }
  for (let p = 0; p < consoles.length; p++) {
    for (let bytes; (bytes = vm.consoleTake(p)) !== null;) postMessage({ type: 'console', port: p, bytes }, [bytes.buffer]);
  }
}

async function fetchBytes(url) {
  return new Uint8Array(await fetchRetry(url, { patience: BOOT_PATIENCE_MS }));
}

// The fetches waiting for the network (the disks' chunks, the kernel), for the status line.
watch((wait) => postMessage({ type: 'net-wait', wait }));

// vCPU 0's worker owns the disks, if there are any: a DiskHost each, those of the CDs in the CD drives (`drive`)
// last, in the drives' order. `drives`: how many drives the machine has.
let disks = [];
let drives = 0;

// The disks' overlays compacted (snapshot.js compactOverlay) `ms` from now; again later if an
// export was reading them (or it failed).
const COMPACT_START_MS = 2000;
const COMPACT_DELETED_MS = 300;
const COMPACT_CLEARED_MS = 3000; // after the guest's discards took chunks out of their slots (the last one)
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
        else if ((await s.compactOverlay(d.disk.id, o, machine.place.snapshots)) === false) retry = true;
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

// What the disks wrote so far made durable.
function flushDisks() {
  for (const d of disks) {
    // (No room for it, say: the guest's own flush will tell.)
    try {
      d.disk.flush();
    } catch (e) {
      console.warn(`flushing the disk overlay: ${e.message}`);
    }
  }
}

const diskHost = {
  poll() {
    for (const d of [...disks]) {
      d.poll();
      if (d.drive !== null && !d.leaving) driveState(d);
    }
  },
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

// The state of the CD `d`'s drive (vm.js driveState). If the guest ejected it, it's gone, and the page hears of it.
const lastOut = new Map(); // drive -> once what the guest still reads from the CD it ejected there is read
function driveState(d) {
  const s = machine.vm.driveState(d.drive);
  if (s.ejected) {
    d.leaving = true;
    lastOut.set(d.drive, d.idle().then(() => d.disk.load?.close?.()));
    disks = disks.filter((x) => x !== d);
    postMessage({ type: 'cd-ejected', id: d.disk.id });
  }
  return s;
}

// The CD in `drive` out, and the one of `insert` (an image's disk: main.js) in. While the guest uses the one
// that's there nothing happens but that it's asked to let go of it ('locked'), unless with `force`.
let changing = Promise.resolve();
function changeCd(change) {
  const p = Promise.all([changing, taking]).then(() => changeCdNow(change));
  changing = p.catch(() => {});
  return p;
}
async function changeCdNow({ drive, insert, force }) {
  if (!machine || ended) throw new Error('the machine isn\'t running');
  if (!(drive < drives)) throw new Error('the machine has no such CD drive');
  const inside = () => disks.find((d) => d.drive === drive);
  if (inside() && driveState(inside()).locked && !force) {
    machine.vm.askEject(drive);
    return 'locked';
  }
  // (Before the old one goes: if the new one can't be read, that stays.)
  const next = insert && (await openDisk(insert, null, false));
  const old = inside();
  if (old) {
    await old.takeOut();
    disks = disks.filter((d) => d !== old);
    old.disk.load?.close?.();
  }
  await lastOut.get(drive);
  lastOut.delete(drive);
  if (ended) throw new Error('the machine stopped meanwhile');
  if (next) {
    const at = disks.findIndex((d) => d.drive > drive);
    disks = disks.toSpliced(at < 0 ? disks.length : at, 0, hostDisk(next, drive));
  }
  return 'done';
}

// The browser's storage is full, a disk holds the guest's requests: no more slices here from now on
// (the page pauses the other vCPUs).
function diskFull(message) {
  pauses.add('disk');
  postMessage({ type: 'disk-full', message });
}

// The held requests again. Without room for them the overlays are compacted first (a deleted
// snapshot's chunks are free then, room that needs none from the browser), unless with `giveUp`.
async function retryDisks(giveUp) {
  const retry = async () => {
    for (const d of disks) await d.retry(giveUp);
    return disks.every((d) => d.held.length === 0);
  };
  if (!(await retry())) {
    for (let tries = 0; compacting && tries < 500; tries++) await new Promise((resolve) => setTimeout(resolve, 10));
    await compactDisks();
    await retry();
  }
  const held = disks.find((d) => d.held.length > 0);
  postMessage(held ? { type: 'disk-full', message: held.fullError } : { type: 'disk-room' });
}

// Runs the direct loader on disk `k` until the chunks it reads have all arrived. Returns its { status, text }
// (vm.js loadDisk), with how long it took.
async function loadFrom(vm, memory, k, entry) {
  const t0 = performance.now();
  vm.onDiskRead((_, offset, len, dst) => disks[k].disk.readNow(offset, len, dst ? new Uint8Array(memory.buffer, dst, len) : null));
  let rounds = 0;
  let result;
  // Each round reads it all again: the caches keep every chunk until it's done (disk.js `hold`).
  disks[k].disk.hold(true);
  try {
    while ((result = vm.loadDisk(entry ?? '', disks[k].index)).status === 'disk_pending') {
      rounds++;
      await disks[k].disk.settle();
    }
  } finally {
    disks[k].disk.hold(false);
  }
  return { ...result, rounds, ms: performance.now() - t0 };
}

// The kernel's command line: the boot entry's (`found`) and `extra`. The terminal is ttyAMA0: an entry that names
// other consoles only (installers for PCs with a screen: tty0) gets it too, else nothing would show there.
function bootLine(found, extra) {
  const isTty = (w) => /^console=tty\d/.test(w);
  const words = found.split(/\s+/).filter((w) => w);
  // (Named again, tty0 would be the last one, so /dev/console.)
  const more = (extra ?? '').split(/\s+/).filter((w) => w && !(isTty(w) && words.some(isTty)));
  const all = [...words, ...more];
  if (all.some((w) => w.startsWith('console=')) && !all.some((w) => w.startsWith('console=ttyAMA'))) all.push('console=ttyAMA0');
  return all.join(' ');
}

// Boots what the direct loader loaded from disk `k` (`result`: loadFrom's) with its command line (or `append`
// instead), plus `extra`. `cd`: disk `k` is a CD or DVD image.
function bootLoaded(vm, k, result, { append, extra, seed, fetchCa, cd = false }) {
  const { disk } = disks[k];
  const newline = result.text.indexOf('\n');
  const cmdline = append === null ? bootLine(result.text.slice(0, newline), extra) : [append, extra].filter((s) => s).join(' ');
  vm.boot(cmdline, seed, fetchCa);
  const s = disk.stats();
  postMessage({ type: 'loaded', what: result.text.slice(newline + 1), cmdline, rounds: result.rounds, ms: result.ms, cd: cd ? disk.name : null,
    fetches: s.fetches, fetchedBytes: s.fetchedBytes });
}

// Boots from the first of the CD and DVD images `cd` (main.js: their disks' numbers) that starts something.
// Returns null, or why none does: the machine starts as without them then.
async function bootCd(vm, memory, { disks: numbers, append, extra }, { entry, seed, fetchCa }) {
  const why = [];
  for (const k of numbers) {
    const result = await loadFrom(vm, memory, k, entry);
    if (result.status === 'ok') {
      bootLoaded(vm, k, result, { append, extra, seed, fetchCa, cd: true });
      return null;
    }
    why.push(`${disks[k].disk.name}: ${result.text || result.status}`);
  }
  return why.join('; ');
}

// Boots a full disk, the machine's first, with the direct loader. `cdWhy`: why its CDs didn't start (bootCd).
async function bootDisk(vm, memory, { append, extra, entry, seed, fetchCa }, cdWhy) {
  if (disks.length === 0 || disks[0].disk.readOnly) throw new Error(cdWhy ? `the CD/DVD image doesn't start: ${cdWhy}` : 'the machine has nothing to start from: it needs a disk or a CD/DVD image');
  const result = await loadFrom(vm, memory, 0, entry);
  if (result.status !== 'ok') {
    const why = result.text || result.status;
    if (cdWhy) throw new Error(`neither the CD/DVD image nor the disk starts. ${cdWhy}. The disk: ${why}`);
    const hint = disks[0].disk.id.startsWith('blank-') ? '. To install a system on it, insert the CD/DVD image of an installer (the start page, Disks)' : '';
    throw new Error(`the direct loader: ${why}${hint}`);
  }
  bootLoaded(vm, 0, result, { append, extra, seed, fetchCa });
}

// Fetches the chunks of the image's boot set (`boot-chunks.json` next to vm.json, recorded by the
// site build from a boot to the prompt: disk.js `warm`; `name`: another one, the desktop demo's
// boot-chunks-xfce.json for XFCE) ahead of the guest's reads. Without one, or with a broken one,
// nothing happens: the guest reads as it would anyway.
async function warmBoot(disk, base, name = 'boot-chunks.json') {
  let list;
  try {
    const response = await fetch(`${base}${name ?? 'boot-chunks.json'}`);
    if (!response.ok) return;
    list = (await response.json())?.chunks;
  } catch {
    return;
  }
  if (Array.isArray(list)) await disk.warm(list);
}

// (Set by `start`.) A disk of the image's (main.js) with its overlay in `dir` (or in memory, without `persist`), and a
// Disk's place in the machine: as the next one, or in CD drive `drive`.
let openDisk;
let hostDisk;

// The disk's overlay: in OPFS (`dir`) unless `persist` is false or that fails (then in memory, with a
// warning that the page shows for good: `memoryOnly`). `kept`: the files of its overlay in memory
// before the machine restarted (release), which it goes on with.
async function openOverlay(spec, dir, persist, kept = null) {
  const n = spec.size / spec.chunk_size;
  if (kept) return new Overlay(new MemoryStore(kept), spec.chunk_size, n);
  if (persist && !syncAccess()) {
    postMessage({ type: 'warning', memoryOnly: true, message: 'this browser can\'t write OPFS files from a worker: the disk\'s writes are kept in memory only' });
  } else if (persist) {
    try {
      const store = await SyncFiles.open(dir, ['index', 'data']);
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

// vCPU 0's worker, while the guest runs: one more shared folder (`add`, share.js ShareHost.add), or one
// gone (`remove`).
async function changeShare({ add, remove }) {
  if (!share || ended) throw new Error('the machine isn\'t running');
  if (add) await share.add(add);
  else await share.remove(remove);
}

// vCPU 0's worker, every vCPU paused: saves the machine (snapshot.js saveSnapshot). Check mode's
// disks keep their writes in memory: the snapshot keeps them.
async function snapshot(meta) {
  const cds = changing;
  if (!machine) throw new Error('the machine is still starting');
  if (ended) throw new Error('the machine stopped meanwhile');
  const volatile = disks.find((d) => !d.disk.readOnly && !d.disk.overlay.store.persistent);
  if (volatile && !machine.check) throw new Error("a disk's overlay is in memory (?overlay=0, or OPFS was busy): the snapshot couldn't go back to its writes");
  // The shared directory's host finishes what it's doing first (with no vCPU running, nothing new
  // comes in), and in check mode the disks' too: their replies reach the guest at fixed points.
  for (let tries = 0; ; tries++) {
    while (share?.pending) await share.pending;
    if (machine.check) await hostOwed();
    await cds;
    // (A CD that the guest ejected last isn't in it any more.)
    for (const d of disks.filter((x) => x.drive !== null)) driveState(d);
    try {
      return await (await snapshots()).saveSnapshot({ ...machine, disks: disks.map((d) => d.disk), meta: { ...meta, ...(net?.mac ? { mac: net.mac } : {}), ...(drives > 0 ? { drives } : {}) }, pool: getPool,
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
  ramPages, jit, threshold, check, timeOrigin, rtc = null, image, place, network, shared, screen, sound: hasSound = false, overlay = true, imageId, resume, restore = null,
  replay = null, fetchCa = null, container = null, cd = null, clockJump = null, quickCatchUp: quick = false, cacheBytes, sizes = null, kept = [], prefetch = false, inputSent: sent = null }) {
  thisCpu = cpu;
  inputSent = sent;
  quickCatchUp = quick;
  if (clockJump) {
    clockShared = { f: new Float64Array(clockJump, 0, 3 + nCpus), steps: new Int32Array(clockJump, 8 * (3 + nCpus), 1 + nCpus), nCpus };
    if (clockShared.f[0] < clockShared.f[1]) catchUp = { ...clockShared, seen: 0 };
  }
  // Before anything else: inputs that come in meanwhile wait for the first slice.
  if (check && cpu === 0) inputs = new InputLog(deliver, replay);
  const vm = await createVm({ module, memory, mem, cpu, nCpus, enginePages, ramPages, jit, threshold, check });
  // The guest's counter runs on the page's clock, the same for every vCPU (plus the catch-up).
  const shift = clockShared?.f;
  const now = shift ? () => performance.timeOrigin + performance.now() - timeOrigin + shift[0] :
    () => performance.timeOrigin + performance.now() - timeOrigin;

  // Time in vm_run (for MIPS), asleep in WFI, and (check mode) waiting for the host's replies.
  const clock = { ms: 0, idleMs: 0, idles: 0, hostMs: 0, hostWaits: 0, started: 0, insns0: 0, posted: 0, ran: 0 };
  if (cpu === 0) {
    const rngSeed = seed === null ? crypto.getRandomValues(new Uint8Array(64)) : seedBytes(seed);
    // The guest's real-time clock: the counter runs from the page's time origin (or from `rtc`;
    // resuming, minus the catch-up, which the counter gets later).
    vm.setRtc(rtc ?? (timeOrigin - (clockShared?.f[1] ?? 0)) / 1000);
    openDisk = async (d, dir, persist) => {
      const disk = new Disk({ base: image.base, ...d }, { overlay: await openOverlay(d, dir, persist && !d.readOnly, kept.find((k) => k.id === d.id)?.files),
        load: d.pack ? await packLoader(d) : d.of ? await fileLoader(d) : null, verify: !d.of, cacheBytes, readAhead: !check });
      disk.id = d.id;
      disk.serial = d.serial;
      disk.name = d.name;
      disk.onClear = () => compactSoon(COMPACT_CLEARED_MS);
      return disk;
    };
    hostDisk = (disk, drive = null) => {
      if (drive !== null) disk.drive = drive;
      return new DiskHost(vm, disk, memory, vm.ramAddress, vm.ramBytes, { drive, ordered: check, onFull: diskFull,
        onError: (message) => postMessage({ type: 'disk-error', message }) });
    };
    // The CD images are in CD drives, in a slot after the disks'. (A machine of a snapshot from before there were any
    // has them as read-only disks, and any other as many drives as it had, each CD in the same one.)
    drives = resume ? resume.drives ?? 0 : image?.drives ?? 0;
    const cds = [];
    for (const [k, d] of (image?.disks ?? []).entries()) {
      const disk = await openDisk(d, place.disks[k], overlay);
      if (d.readOnly && drives > 0) cds.push([disk, resume ? resume.disks[k]?.drive : d.drive]);
      else disks.push(hostDisk(disk));
    }
    if (drives > 0) vm.attachDrives(drives);
    for (const [disk, drive] of cds) disks.push(hostDisk(disk, drive ?? 0));
    // The network card goes into the slot after them.
    // (A resumed guest goes on with the MAC address its card had: it asks for it only at boot.)
    if (network) net = new NetHost(vm, { ...network, mac: resume ? resume.mac : network.mac }, (message, transfer) => postMessage(message, transfer));
    // The shared directory after it.
    if (shared) share = await ShareHost.open(vm, memory, shared, { check });
    if (share?.problems.length > 0) postMessage({ type: 'share-problems', problems: share.problems });
    // The display and its input devices after that.
    if (screen) display = new DisplayHost(vm, screen);
    if (display?.virgl) gpu = display;
    // The extra terminals after them all (for a Linux guest, not in check mode).
    if (!check && !bare) {
      vm.attachConsole();
      consoles = Array.from({ length: CONSOLE_PORTS }, () => new Uint8Array(0));
    }
    // The sound card after them (not for a snapshot from before there was one). A machine with so many
    // devices that there's no slot left goes without.
    if (!check && !bare && hasSound && vm.attachSound()) sound = new SoundHost(vm, memory, (message) => postMessage(message));
    // The power button after everything, so a snapshot from before there was one still fits
    // (vm/snapshot.zig `newPowerButton`).
    if (display) powerKeyboard = display.devices.keyboard;
    else if (!bare) powerKeyboard = vm.attachInput('keyboard');
    machine = { vm, memory, imageId, now, check, place };
    if (restore) postMessage({ type: 'disks-restored', ...(await (await snapshots()).restoreDisks({ disks: disks.map((d) => d.disk), place, meta: restore })) });
    // A disk that got bigger since (the machine is off: a resumed one's kernel has its partitions).
    for (const [k, d] of (resume ? [] : image?.disks ?? []).entries()) {
      if (!d.resized) continue;
      await growGpt(disks[k].disk).catch((e) => postMessage({ type: 'warning', message: `the partition table of disk ${k + 1} doesn't know its new size yet: ${e.message}` }));
    }
    let cdWhy = null;
    if (resume) {
      const r = await (await snapshots()).resumeSnapshot({ vm, memory, imageId, disks: disks.map((d) => d.disk), place, meta: resume, pool: getPool });
      // Two machines resumed from one snapshot draw different random numbers (not in check mode,
      // which replays).
      if (!check) vm.renewGeneration(crypto.getRandomValues(new Uint8Array(16)));
      if (clockShared) clockShared.f[2] = hostNow();
      const changed = share?.resumed(resume.devices?.shares, { imported: !!resume.imported }) ?? [];
      postMessage({ type: 'resumed', ...r, changedShares: changed });
    } else if (cd) {
      cdWhy = await bootCd(vm, memory, cd, { entry, seed: rngSeed, fetchCa });
      if (cdWhy) postMessage({ type: 'cd-skipped', why: cdWhy });
    }
    if (resume || (cd && !cdWhy)) {
      // (It has started.)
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
      // The kernel and initrd are in: the chunks the boot will read, ahead of it.
      if (prefetch && image?.base && disks.length > 0 && !disks[0].disk.load) warmBoot(disks[0].disk, image.base, image.bootSet);
    } else if (image?.boot === 'disk') {
      await bootDisk(vm, memory, { append, extra, entry, seed: rngSeed, fetchCa }, cdWhy);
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
  postMessage({ type: 'ready', cpu, drives, display: display && { address: display.address, devices: display.devices, virgl: display.virgl },
    sound: sound && { address: sound.address, mic: sound.begin() }, consoles: consoles ? TERMINAL_PORTS : 0, clipboard: consoles ? CLIPBOARD_PORT : null, agent: consoles ? AGENT_PORT : null });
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
  if (pauses.size > 0) {
    parked = () => run(vm, clock, now, port, check);
    return;
  }
  const start = performance.now();
  // (Behind again: the page was hidden.)
  if (!catchUp && clockShared && clockShared.f[0] < clockShared.f[1]) catchUp = { ...clockShared, seen: 0 };
  if (catchUp) {
    catchUp.f[3 + vm.cpu] = 0;
    catchUp.seen = Atomics.load(catchUp.steps, 0);
  }
  const disk = disks.length > 0 ? diskHost : null;
  disk?.poll();
  net?.poll();
  share?.poll();
  gpu?.poll();
  sound?.poll();
  let owed = check ? hostOwed() : null;
  const deadline = start + (disk?.busy ? DISK_SLICE_MS : SLICE_MS);
  let stop = null;
  let failed = null;
  if (!owed && !halting) {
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
      drainConsoles(vm);
      feedConsoles();
      disk?.poll();
      net?.poll();
      share?.poll();
      gpu?.poll();
      sound?.poll();
      if (check) owed = hostOwed();
    } while (stop === 'budget' && !owed && !halting && performance.now() < (inputWaits() ? Math.min(inputFrom, deadline) : deadline));
  }
  if (halting && !failed) {
    stop = halting;
    owed = null;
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
    // Ended early: by input. Such slices don't make more messages: collecting all the counters costs
    // about as much as the rest of a slice's end.
    const early = end < deadline;
    if (early) inputFrom = end + INPUT_EVERY_MS;
    if (!early || end - clock.ran >= SLICE_MS) {
      clock.ran = end;
      postMessage({ type: 'running', ...progress(), stats: vm.stats() });
    }
    port.postMessage(null);
  } else if (stop === 'idle') {
    // WFI (or off): sleep until woken or the next timer interrupt is due.
    const wait = vm.idleMs();
    const idle = Math.min(wait < 0 ? MAX_IDLE_MS : wait, MAX_IDLE_MS);
    const ms = sound ? sound.sleep(idle) : idle;
    clock.idles++;
    // A guest waking up for its timers many times a second doesn't make as many messages.
    if (end - clock.posted >= IDLE_PROGRESS_MS) {
      clock.posted = end;
      postMessage({ type: 'running', ...progress(), stats: vm.stats() });
    }
    const asleep = performance.now();
    vm.sleep(ms).then(() => {
      clock.idleMs += performance.now() - asleep;
      run(vm, clock, now, port, check);
    });
  } else {
    const stopped = { type: 'stopped', reason: stop, pc: vm.pc(), ...progress(), stats: vm.stats(), report: vm.report(),
      exception: vm.exception(), requested: halting !== null };
    // Powered off or reset (not in check mode, whose run ends there): the page may start the
    // machine again, in new workers, so the disks and the shared directory let go of their files
    // first; the disks' writes kept in memory go with the message, for the new machine.
    // (Any other end isn't one the guest chose: the disks keep what it wrote until then.)
    if (vm.cpu !== 0 || check || (stop !== 'poweroff' && stop !== 'reset')) {
      flushDisks();
      postMessage(stopped);
    } else {
      release().then(({ kept, transfer }) => postMessage({ ...stopped, kept }, transfer), (e) => {
        console.warn(`releasing the disks: ${e.message}`);
        postMessage(stopped);
      });
    }
  }
}

// vCPU 0's worker, the machine stopped: a snapshot still being written finished (the page ends this
// worker then), the disks' writes made durable and their OPFS files closed, and the shared directory's
// (open files committed, the metadata written). Returns the overlays
// kept in memory: [{ id, files }] (MemoryStore files), and their pages' buffers (to transfer).
async function release() {
  ended = true;
  await taking;
  clearTimeout(compactTimer);
  for (let tries = 0; compacting && tries < 500; tries++) await new Promise((resolve) => setTimeout(resolve, 10));
  if (share) {
    // (Without room for the last of it the disks are let go all the same.)
    try {
      while (share.pending) await share.pending;
      await share.close();
    } catch (e) {
      console.warn(`releasing the shared directory: ${e.message}`);
    }
    share = null;
  }
  const kept = [];
  const transfer = [];
  for (const d of disks) {
    const store = d.disk.overlay.store;
    try {
      d.close();
    } catch (e) {
      console.warn(`flushing the disk overlay: ${e.message}`);
    }
    if (!store.persistent) {
      kept.push({ id: d.disk.id, files: store.files });
      for (const f of store.files.values()) for (const page of f.pages.values()) transfer.push(page.buffer);
    }
  }
  disks = [];
  return { kept, transfer };
}

// After a slice of a resumed machine whose clock hasn't caught up yet (`catchUp`): notes when the
// vCPU's next timer is due if it waits for an interrupt (`idleMs` until then, -1 none) or that it
// runs (null; and vCPU 0's worker while the host owes the guest replies), and makes the next step
// if every vCPU waits now, as measured since the last step. Then wakes them all, to see it.
function catchUpWhenQuiet(vm, idleMs) {
  const { f, steps, nCpus, seen } = catchUp;
  if (f[0] >= f[1]) {
    catchUp = null;
    quickCatchUp = false;
    return;
  }
  const t = hostNow();
  const owed = vm.cpu === 0 && (disks.some((d) => d.busy) || share?.pending || sound?.playing);
  f[3 + vm.cpu] = idleMs === null || owed ? 0 : idleMs < 0 ? Infinity : t + idleMs;
  Atomics.store(steps, 1 + vm.cpu, seen);
  const made = Atomics.load(steps, 0);
  if (made % 2 !== 0 || seen !== made) return;
  let next = Infinity;
  for (let c = 0; c < nCpus; c++) {
    if (Atomics.load(steps, 1 + c) !== made || f[3 + c] === 0) return;
    next = Math.min(next, f[3 + c] - t);
  }
  // A timer due already: its vCPU's worker wakes for it by itself.
  if (next <= 0) return;
  if (Atomics.compareExchange(steps, 0, made, made + 1) !== made) return;
  // (A hair past the timer: the counter is in whole ticks.)
  const from = f[0];
  f[0] = next < QUIET_MS ? Math.min(from + next + 0.001, f[1]) : t - f[2] < STEPS_MS && !quickCatchUp ? Math.min(from + STEP_MS, f[1]) : f[1];
  Atomics.store(steps, 0, made + 2);
  for (let c = 0; c < nCpus; c++) vm.kick(c);
  if (f[0] >= f[1]) {
    catchUp = null;
    quickCatchUp = false;
    postMessage({ type: 'caught-up', ms: f[1], afterMs: t - f[2], steps: made / 2 + 1, lastMs: f[1] - from });
  }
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
