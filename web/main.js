// The page: xterm.js on the main thread, the engine in one Worker on a shared WebAssembly.Memory.
//
// URL options:
//   ?kernel=<url>    an arm64 Linux kernel to boot: Image, Image.gz or EFI zboot (vmlinuz); the
//                    default is kernel, which `wasm-vm serve --kernel` provides
//   ?initrd=<url>    an initramfs for the kernel (default: initrd if `wasm-vm serve --initrd`)
//   ?append=<text>   the kernel command line (default: console=ttyAMA0 earlycon)
//   ?bare=<url>      a bare aarch64 ELF instead (default: bare.elf, from `wasm-vm serve --bare`)
//   ?ram=<MiB>       guest RAM (default 256)
//   ?mem=32|64       the engine build (default 32)
//   ?jit=0|1         the wasm JIT (default 1); 0 runs everything on the interpreter
//   ?check=1         check mode: a reference interpreter runs in lockstep and the run stops at the
//                    first divergence
//   ?threshold=<n>   interpreted runs before a block is compiled (default 512, 1 in check mode)
//
// While it runs, `window.vmLive` holds the output and progress; when the guest stops,
// `window.vmResult` holds the outcome (for headless tests).
import { Terminal } from './vendor/xterm.mjs';
import { layout, memoryDescriptor } from './vm.js';

// The first 64 MiB of the memory belong to the engine (its data, stack and heap; the engine needs
// about 48 MiB now, mostly two block caches, and vm_init fails if it ever outgrows this). Guest
// RAM follows.
const ENGINE_PAGES = 1024;
const DEFAULT_RAM_MIB = 256;
const DEFAULT_APPEND = 'console=ttyAMA0 earlycon';
// The builds' maximum memory (build.zig): 4 GiB for wasm32, the 16 GiB Memory64 cap for wasm64.
const MAX_PAGES = { 32: 65536, 64: 262144 };
const STATUS_MS = 250;

const params = new URLSearchParams(location.search);
const mem = params.get('mem') ?? '32';
const jit = params.get('jit') !== '0';
const check = params.get('check') === '1';
const threshold = Number(params.get('threshold') ?? (check ? 1 : 512));
const ramMiB = Number(params.get('ram') ?? DEFAULT_RAM_MIB);
const build = `engine${mem}${jit ? '' : ' (no JIT)'}${check ? ' (check)' : ''}`;
const statusLine = document.getElementById('status');
const term = new Terminal({ convertEol: true, disableStdin: true }); // bare programs print bare \n
term.open(document.getElementById('terminal'));
let output = '';
const decoder = new TextDecoder();

function status(text, error = false) {
  statusLine.textContent = `${build} · ${text}`;
  statusLine.classList.toggle('error', error);
}

function finish(result) {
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

function summary({ insns, ms, stats }) {
  const parts = [`${insns.toLocaleString()} instructions`, `${mips(insns, ms).toLocaleString()} MIPS`];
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
  if (!(ramMiB >= 16 && ramMiB <= 3072 && ramMiB % 1 === 0)) throw new Error(`?ram must be 16 to 3072 MiB, not ${ramMiB}`);
  const ramPages = ramMiB * 16;
  let bare = params.get('bare');
  let kernel = params.get('kernel');
  if (!bare && !kernel) {
    if (await exists('kernel')) kernel = 'kernel';
    else if (await exists('bare.elf')) bare = 'bare.elf';
    else throw new Error('nothing to run: pass ?kernel=<url> or ?bare=<url>, or start wasm-vm serve with --kernel or --bare');
  }
  const initrd = params.get('initrd') ?? (kernel && !params.has('kernel') && (await exists('initrd')) ? 'initrd' : null);
  const append = params.get('append') ?? DEFAULT_APPEND;
  const absolute = (url) => (url ? new URL(url, location.href).href : null);

  const { pages } = layout(ENGINE_PAGES, ramPages, check);
  if (pages > MAX_PAGES[mem]) throw new Error(`${ramMiB} MiB of RAM don't fit into the engine${mem} memory${check ? ' in check mode' : ''}`);
  const memory = new WebAssembly.Memory(memoryDescriptor(mem, pages, MAX_PAGES[mem]));
  const worker = new Worker('worker.js', { type: 'module' });
  let shown = 0;
  worker.onmessage = ({ data }) => {
    switch (data.type) {
      case 'uart': {
        output += decoder.decode(data.bytes, { stream: true });
        term.write(data.bytes);
        break;
      }
      case 'booting':
        status(`booting ${kernel} (unpacked in ${Math.round(data.loadMs)} ms)`);
        break;
      case 'running':
        window.vmLive = { output, insns: data.insns, ms: data.ms, wallMs: data.wallMs, idleMs: data.idleMs,
          idles: data.idles, mips: mips(data.insns, data.ms) };
        if (performance.now() - shown < STATUS_MS) break;
        shown = performance.now();
        status(`running · ${data.insns.toLocaleString()} instructions · ${mips(data.insns, data.ms).toLocaleString()} MIPS` +
          ` · ${(data.wallMs / 1000).toFixed(1)} s, ${Math.round((100 * data.idleMs) / Math.max(data.wallMs, 1))}% idle`);
        break;
      case 'stopped': {
        let where = `${data.reason} at 0x${data.pc.toString(16)}`;
        if (!CLEAN_STOPS.includes(data.reason) && data.reason !== 'divergence') {
          const e = data.exception;
          where += ` (PSTATE ${e.pstate} ELR ${e.elr} ESR ${e.esr} FAR ${e.far})`;
        }
        if (data.reason === 'divergence') {
          status(`divergence: ${data.report} · ${summary(data)}`, true);
        } else {
          status(`${where} · ${summary(data)}${check ? ' · check passed' : ''}`, !CLEAN_STOPS.includes(data.reason));
        }
        finish({ reason: data.reason, pc: `0x${data.pc.toString(16)}`, insns: data.insns, ms: data.ms, wallMs: data.wallMs,
          idleMs: data.idleMs, idles: data.idles,
          mips: mips(data.insns, data.ms), stats: data.stats, report: data.report, exception: data.exception });
        break;
      }
      case 'error':
        status(data.message, true);
        finish({ error: data.message });
        break;
    }
  };
  worker.onerror = (e) => {
    status(`worker: ${e.message}`, true);
    finish({ error: e.message });
  };
  status(kernel ? `loading ${kernel}` : `running ${bare}`);
  worker.postMessage({ memory, mem, bare: absolute(bare), kernel: absolute(kernel), initrd: absolute(initrd), append,
    enginePages: ENGINE_PAGES, ramPages, jit, threshold, check });
}

main().catch((e) => {
  status(e.message, true);
  finish({ error: e.message });
});
