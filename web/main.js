// The page: xterm.js on the main thread, the engine in one Worker on a shared WebAssembly.Memory.
//
// URL options:
//   ?bare=<url>      a bare aarch64 ELF (default: bare.elf, which `wasm-vm serve --bare` provides)
//   ?mem=32|64       the engine build (default 32)
//   ?jit=0|1         the wasm JIT (default 1); 0 runs everything on the interpreter
//   ?check=1         check mode: a reference interpreter runs in lockstep and the run stops at the
//                    first divergence
//   ?threshold=<n>   interpreted runs before a block is compiled (default 32, 1 in check mode)
//
// When the guest stops, `window.vmResult` holds the outcome (for headless tests).
import { Terminal } from './vendor/xterm.mjs';
import { layout, memoryDescriptor } from './vm.js';

// The first 16 MiB of the memory belong to the engine (its data, stack and heap; the engine needs
// about 9 MiB now and vm_init fails if it ever outgrows this). Guest RAM follows.
const ENGINE_PAGES = 256;
const RAM_PAGES = 1024; // 64 MiB
// The builds' maximum memory (build.zig): 4 GiB for wasm32, the 16 GiB Memory64 cap for wasm64.
const MAX_PAGES = { 32: 65536, 64: 262144 };
const STATUS_MS = 250;

const params = new URLSearchParams(location.search);
const mem = params.get('mem') ?? '32';
const jit = params.get('jit') !== '0';
const check = params.get('check') === '1';
const threshold = Number(params.get('threshold') ?? (check ? 1 : 32));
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
  const bare = params.get('bare') ?? ((await fetch('bare.elf', { method: 'HEAD' })).ok ? 'bare.elf' : null);
  if (!bare) throw new Error('nothing to run: pass ?bare=<url>, or start wasm-vm serve with --bare <file.elf>');

  const { pages } = layout(ENGINE_PAGES, RAM_PAGES, check);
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
      case 'running':
        if (performance.now() - shown < STATUS_MS) break;
        shown = performance.now();
        status(`running · ${data.insns.toLocaleString()} instructions · ${mips(data.insns, data.ms).toLocaleString()} MIPS`);
        break;
      case 'stopped': {
        let where = `${data.reason} at 0x${data.pc.toString(16)}`;
        if (data.reason !== 'self_loop' && data.reason !== 'divergence') {
          const e = data.exception;
          where += ` (PSTATE ${e.pstate} ELR ${e.elr} ESR ${e.esr} FAR ${e.far})`;
        }
        if (data.reason === 'divergence') {
          status(`divergence: ${data.report} · ${summary(data)}`, true);
        } else {
          status(`${where} · ${summary(data)}${check ? ' · check passed' : ''}`, data.reason !== 'self_loop');
        }
        finish({ reason: data.reason, pc: `0x${data.pc.toString(16)}`, insns: data.insns, ms: data.ms,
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
  status(`running ${bare}`);
  worker.postMessage({ memory, mem, bare: new URL(bare, location.href).href, enginePages: ENGINE_PAGES,
    ramPages: RAM_PAGES, jit, threshold, check });
}

main().catch((e) => {
  status(e.message, true);
  finish({ error: e.message });
});
