// The page: xterm.js on the main thread, the engine in one Worker per vCPU on a shared
// WebAssembly.Memory.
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
//                    (extlinux.conf, loader entries or grub.cfg), with the image's extra arguments.
//   ?entry=<n|title> full disks: the boot entry (default: the configuration's default)
//   ?extra=<text>    full disks: arguments added to the entry's command line (default: the image's,
//                    console=ttyAMA0); ?append= replaces the entry's command line instead
//   ?ram=<MiB>       guest RAM (default 256, or the image's)
//   ?smp=<n>         vCPUs, 1 to 8 (default 1), each on a worker of its own
//   ?mem=32|64       the engine build (default 32)
//   ?jit=0|1         the wasm JIT (default 1); 0 runs everything on the interpreter
//   ?check=1         check mode: a reference interpreter runs in lockstep and the run stops at the
//                    first divergence (one vCPU only). The guest's clock follows the instructions,
//                    not the host's time, so a run replays exactly (with the same terminal input).
//   ?seed=<n>        the RNG seed the kernel gets (default: random; 0 in check mode, so it replays)
//   ?threshold=<n>   interpreted runs before a block is compiled (default 1024 for a kernel, 512 for
//                    a ?bare= program, which is short; 1 in check mode)
//   #wisp=<url>&token=<token>&dns=<ip[:port]>
//                    networking: a virtio-net card whose traffic goes through the Wisp server at
//                    <url> (`wasm-vm wisp`), see net.js. In the fragment, so the token never reaches
//                    the page's server. Without it the guest has no network card.
//   #share=opfs[:<dir>]|pick&tag=<tag>
//                    a shared directory: virtio-9p with the mount tag <tag> (default share), serving
//                    the OPFS directory <dir> (default share) or a folder picked after a click on the
//                    page's button, see share.js. Without it the guest has no shared directory.
//   #display=1|<width>x<height>|auto
//                    a display: virtio-gpu shown on a canvas above the terminal (1024x768, that mode,
//                    or the size of the page's display area), and a virtio-input keyboard, tablet and
//                    mouse fed from the canvas's keyboard and pointer events (the "Lock mouse" button
//                    locks the pointer: relative moves), see display.js. The kernel command line gets
//                    console=tty0 first (unless it names a tty console already): kernel messages go to
//                    the display too, while ttyAMA0 stays the console (/dev/console). Without it the
//                    guest has no display and no input devices.
//
// Typing into the terminal sends the bytes to the guest's PL011. While it runs, `window.vmLive`
// holds the output and progress (with each vCPU's JIT and block cache counters, vm.js `stats`, and
// the network's state and counters, `net`, the shared directory's, `share`, and the display's,
// `display`: frames shown, fps, the engine's counters);
// when the guest stops (vCPU 0 stops, or any vCPU fails), `window.vmResult` holds the outcome
// (for headless tests).
import { Terminal } from './vendor/xterm.mjs';
import { layout, memoryDescriptor } from './vm.js';
import { netOptions, WispSocket } from './net.js';
import { pickFolder, shareOptions } from './share.js';
import { Display, displayOptions } from './display.js';

const DEFAULT_RAM_MIB = 256;
const MAX_CPUS = 8; // smp.max_cpus
const DEFAULT_APPEND = 'console=ttyAMA0 earlycon';
// The builds' maximum memory (build.zig): 4 GiB for wasm32, the 16 GiB Memory64 cap for wasm64.
const MAX_PAGES = { 32: 65536, 64: 262144 };
const STATUS_MS = 250;

const params = new URLSearchParams(location.search);
const mem = params.get('mem') ?? '32';
const jit = params.get('jit') !== '0';
const check = params.get('check') === '1';
const threshold = Number(params.get('threshold') ?? (check ? 1 : params.has('bare') ? 512 : 1024));
let ramMiB = Number(params.get('ram') ?? DEFAULT_RAM_MIB);
const nCpus = Number(params.get('smp') ?? 1);
const seed = params.has('seed') ? Number(params.get('seed')) : check ? 0 : null;
const build = `engine${mem}${jit ? '' : ' (no JIT)'}${check ? ' (check)' : ''}${nCpus > 1 ? ` smp=${nCpus}` : ''}`;
const statusLine = document.getElementById('status');
const term = new Terminal({ convertEol: true }); // bare programs print bare \n
term.open(document.getElementById('terminal'));
term.focus();
const encoder = new TextEncoder();
let output = '';
const decoder = new TextDecoder();
let workers = [];
let wisp = null;

function status(text, error = false) {
  statusLine.textContent = `${build} · ${text}`;
  statusLine.classList.toggle('error', error);
}

function finish(result) {
  for (const w of workers) w.terminate();
  workers = [];
  wisp?.stop();
  wisp = null;
  window.vmResult = { done: true, output, ...result };
}

// Stops that end a run the way the guest meant to.
const CLEAN_STOPS = ['self_loop', 'poweroff', 'reset'];

async function exists(url) {
  return (await fetch(url, { method: 'HEAD' })).ok;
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

async function main() {
  if (!(mem in MAX_PAGES)) throw new Error(`?mem must be 32 or 64, not ${mem}`);
  // A shared memory needs SharedArrayBuffer, which browsers only allow on cross-origin isolated
  // pages: served with Cross-Origin-Opener-Policy: same-origin and
  // Cross-Origin-Embedder-Policy: require-corp (wasm-vm serve sends both).
  if (!crossOriginIsolated) {
    throw new Error('the page is not cross-origin isolated: serve it with COOP/COEP headers (wasm-vm serve)');
  }
  if (!(nCpus >= 1 && nCpus <= MAX_CPUS && nCpus % 1 === 0)) throw new Error(`?smp must be 1 to ${MAX_CPUS}, not ${nCpus}`);
  if (check && nCpus > 1) throw new Error('check mode runs one vCPU only: ?check=1 needs ?smp=1');
  if (seed !== null && !(seed >= 0 && seed <= 0xffffffff && seed % 1 === 0)) throw new Error(`?seed must be 0 to 2^32 - 1, not ${seed}`);
  let bare = params.get('bare');
  let kernel = params.get('kernel');
  let imageUrl = params.get('image');
  if (!bare && !kernel && !imageUrl) {
    if (await exists('image/vm.json')) imageUrl = 'image/';
    else if (await exists('kernel')) kernel = 'kernel';
    else if (await exists('bare.elf')) bare = 'bare.elf';
    else throw new Error('nothing to run: pass ?image=, ?kernel= or ?bare=, or start wasm-vm serve with --image, --kernel or --bare');
  }
  const absolute = (url, base = location.href) => (url ? new URL(url, base).href : null);
  // An image: vm.json gives the kernel, initrd, command line, RAM and disk.
  let image = null;
  if (imageUrl) {
    const json = absolute(imageUrl.endsWith('.json') ? imageUrl : `${imageUrl.replace(/\/?$/, '/')}vm.json`);
    const response = await fetch(json);
    if (!response.ok) throw new Error(`${json}: ${response.status} ${response.statusText}`);
    const spec = await response.json();
    image = { base: absolute('./', json), disks: [spec.disk, ...(spec.disks ?? [])].filter((d) => d), boot: spec.boot ?? null };
    if (spec.boot === 'disk' && !kernel) {
      image.boot = 'disk';
      image.extra = params.get('extra') ?? spec.extra ?? '';
      if (!image.disks.length) throw new Error(`${json}: a full disk image without a disk`);
    } else {
      image.boot = null;
      kernel ??= absolute(spec.kernel, json);
    }
    if (!params.has('initrd') && spec.initrd) params.set('initrd', absolute(spec.initrd, json));
    if (!params.has('append') && spec.append) params.set('append', spec.append);
    if (!params.has('ram') && spec.ram) ramMiB = spec.ram;
  }
  const ramPages = ramMiB * 16;
  if (!(ramMiB >= 16 && ramMiB <= 3072 && ramMiB % 1 === 0)) throw new Error(`?ram must be 16 to 3072 MiB, not ${ramMiB}`);
  const initrd = params.get('initrd') ?? (kernel && !params.has('kernel') && !image && (await exists('initrd')) ? 'initrd' : null);
  // A full disk's command line is the boot entry's, unless ?append= replaces it.
  let append = params.get('append') ?? (image?.boot === 'disk' ? null : DEFAULT_APPEND);

  const screen = displayOptions(location.hash);
  const displayArea = document.getElementById('display');
  if (screen?.auto) Object.assign(screen, Display.fitMode(displayArea));
  // With a display the kernel's messages go there too (console=tty0 first: ttyAMA0, the last,
  // stays /dev/console). An explicit ?append= is left alone.
  const ttyConsole = (cmdline) => (/(^|\s)console=tty\d/.test(cmdline) ? cmdline : `console=tty0 ${cmdline}`.trim());
  if (screen && !params.has('append')) {
    if (append !== null) append = ttyConsole(append);
    else if (image) image.extra = ttyConsole(image.extra);
  }

  const network = netOptions(location.hash);
  const share = shareOptions(location.hash);
  if (share?.kind === 'pick') {
    status('click the button to pick the folder to share');
    share.handle = await pickFolder(document.getElementById('pick'));
    share.name = share.handle.name;
  }
  const { pages, enginePages } = layout(ramPages, check, nCpus, network !== null, share !== null, screen !== null);
  if (pages > MAX_PAGES[mem]) throw new Error(`${ramMiB} MiB of RAM don't fit into the engine${mem} memory${check ? ' in check mode' : ''}`);
  const memory = new WebAssembly.Memory(memoryDescriptor(mem, pages, MAX_PAGES[mem]));
  const module = await WebAssembly.compileStreaming(fetch(`engine${mem}.wasm`));
  const options = { module, memory, mem, nCpus, bare: absolute(bare), kernel: absolute(kernel), initrd: absolute(initrd),
    append, extra: image?.extra ?? null, entry: params.get('entry'), seed, enginePages, ramPages, jit, threshold, check,
    timeOrigin: performance.timeOrigin, image,
    network: network && { resolver: network.resolver, resolverPort: network.resolverPort },
    shared: share && { kind: share.kind, dir: share.dir, handle: share.handle, tag: share.tag },
    screen: screen && { width: screen.width, height: screen.height } };

  // Progress by vCPU, and the PL011 output in order: the vCPUs take it in turns.
  const cpus = Array.from({ length: nCpus }, () => ({ insns: 0, ms: 0, idleMs: 0, idles: 0, wallMs: 0 }));
  let uartAt = 0;
  const uartPending = new Map();
  const uart = (bytes, at) => {
    uartPending.set(at, bytes);
    for (let next; (next = uartPending.get(uartAt)); uartAt += next.length) {
      uartPending.delete(uartAt);
      output += decoder.decode(next, { stream: true });
      term.write(next);
    }
  };
  let shown = 0;
  let disk = null; // vCPU 0's disk counters (disk.js)
  let shared = null; // vCPU 0's shared directory counters (share.js)
  let display = null; // the canvas (display.js Display), and the engine's counters
  let displayEngine = null;
  // The network: the WebSocket's state (net.js WispSocket) and the engine's counters.
  const net = network && { socket: { state: 'connecting' }, engine: null };
  const live = () => {
    const c = cpus[0];
    window.vmLive = { output, insns: c.insns, ms: c.ms, wallMs: c.wallMs, idleMs: c.idleMs, idles: c.idles,
      mips: totalMips(cpus), cpus, disk, net, share: shared, display: display && { ...display.stats(), engine: displayEngine } };
  };
  const netStatus = () => {
    if (!net) return '';
    const s = net.socket;
    if (s.state !== 'open') return ` · net: ${s.state === 'closed' ? `${s.error}, retrying in ${s.retryMs / 1000} s` : 'connecting'}`;
    const e = net.engine;
    return ` · net: wisp ${s.protocol ? 'v2' : 'v1'}${e ? `, ${e.tcp} TCP, ${e.udp} UDP, ${(e.down / 1e6).toFixed(1)} MB in, ` +
      `${(e.up / 1e6).toFixed(1)} MB out` : ''}`;
  };
  // Ends the run once the output is complete: another vCPU may not have posted what it took
  // before the stopping vCPU's last output yet (give it a second).
  let finishing = false;
  const settle = (result, deadline = performance.now() + 1000) => {
    finishing = true;
    if (uartPending.size > 0 && performance.now() < deadline) {
      setTimeout(() => settle(result, deadline), 10);
      return;
    }
    // A gap that never filled: show what came after it anyway.
    for (const at of [...uartPending.keys()].sort((x, y) => x - y)) {
      output += decoder.decode(uartPending.get(at), { stream: true });
      term.write(uartPending.get(at));
    }
    finish({ ...result, output });
  };
  const onmessage = ({ data }) => {
    if (finishing && data.type !== 'uart') return;
    switch (data.type) {
      case 'uart':
        uart(data.bytes, data.at);
        break;
      case 'booting':
        status(`booting ${kernel} (unpacked in ${Math.round(data.loadMs)} ms)`);
        break;
      case 'loaded':
        // The direct loader found and loaded the boot entry.
        window.vmLoaded = data;
        status(`booting ${data.what}: ${data.cmdline} (loaded in ${Math.round(data.ms)} ms, ` +
          `${data.rounds} rounds, ${(data.fetchedBytes / 1e6).toFixed(1)} MB fetched)`);
        break;
      case 'ready':
        // vCPU 0 has set the machine up: start the others, and the network's WebSocket.
        if (data.cpu !== 0) break;
        for (let cpu = 1; cpu < nCpus; cpu++) spawn(cpu);
        if (data.display) {
          display = new Display({ memory, address: data.display.address, area: displayArea,
            canvas: document.getElementById('screen'), cursorCanvas: document.getElementById('cursor'),
            lockButton: document.getElementById('lock'), devices: data.display.devices, options: screen,
            post: (message) => workers[0]?.postMessage(message) });
          window.vmDisplay = display;
          document.getElementById('screen').focus();
        }
        if (network) {
          wisp = new WispSocket(network, {
            deliver: (message, transfer) => workers[0]?.postMessage(message, transfer),
            onStatus: (s) => {
              net.socket = s;
              live();
            },
          });
        }
        break;
      case 'net-send':
        wisp?.send(data.packets);
        break;
      case 'net-failed':
        wisp?.restart('the Wisp server broke the protocol');
        break;
      case 'running': {
        if (data.disk) disk = data.disk;
        if (data.share) shared = data.share;
        if (data.display) displayEngine = data.display;
        if (data.net && net) net.engine = data.net;
        if (wisp && net) net.socket = { ...net.socket, ...wisp.counters };
        cpus[data.cpu] = { insns: data.insns, ms: data.ms, wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles,
          stats: data.stats };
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
          (display ? ` · display ${display.enabled ? `${display.canvas.width}x${display.canvas.height}, ${display.counters.fps} fps` : 'off'}` : ''));
        break;
      }
      case 'stopped': {
        cpus[data.cpu] = { insns: data.insns, ms: data.ms, wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles,
          stats: data.stats, reason: data.reason };
        const clean = CLEAN_STOPS.includes(data.reason);
        // The guest is done when vCPU 0 stops; another vCPU only ends it by failing.
        if (data.cpu !== 0 && clean) break;
        let where = `${data.reason} at 0x${data.pc.toString(16)}${nCpus > 1 ? ` on vCPU ${data.cpu}` : ''}`;
        if (!clean && data.reason !== 'divergence') {
          const e = data.exception;
          where += ` (PSTATE ${e.pstate} ELR ${e.elr} ESR ${e.esr} FAR ${e.far})`;
        }
        if (data.reason === 'divergence') {
          status(`divergence: ${data.report} · ${summary(data, cpus)}`, true);
        } else {
          status(`${where} · ${summary(data, cpus)}${check ? ' · check passed' : ''}`, !clean);
        }
        live();
        settle({ reason: data.reason, cpu: data.cpu, pc: `0x${data.pc.toString(16)}`, insns: data.insns, ms: data.ms,
          wallMs: data.wallMs, idleMs: data.idleMs, idles: data.idles, mips: totalMips(cpus), cpus, stats: data.stats,
          report: data.report, exception: data.exception });
        break;
      }
      case 'error':
        status(`vCPU ${data.cpu}: ${data.message}`, true);
        finish({ error: data.message });
        break;
    }
  };
  const spawn = (cpu) => {
    const worker = new Worker('worker.js', { type: 'module' });
    worker.onmessage = onmessage;
    worker.onerror = (e) => {
      status(`worker ${cpu}: ${e.message}`, true);
      finish({ error: e.message });
    };
    workers.push(worker);
    worker.postMessage({ ...options, cpu });
  };
  // Keystrokes (and the terminal's replies to queries) go to the PL011, through vCPU 0's worker.
  term.onData((text) => workers[0]?.postMessage({ type: 'input', bytes: encoder.encode(text) }));
  term.onBinary((text) => workers[0]?.postMessage({ type: 'input', bytes: Uint8Array.from(text, (c) => c.charCodeAt(0)) }));
  status(kernel ? `loading ${kernel}` : image?.boot === 'disk' ? 'reading the disk' : `running ${bare}`);
  spawn(0);
}

main().catch((e) => {
  status(e.message, true);
  finish({ error: e.message });
});
