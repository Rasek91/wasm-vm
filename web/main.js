// The page: xterm.js on the main thread, the engine in one Worker on a shared WebAssembly.Memory.
//
// URL options: ?bare=<url of a bare aarch64 ELF> (default: bare.elf, which `wasm-vm serve --bare`
// provides) and ?mem=32|64 (the engine build, default 32).
import { Terminal } from './vendor/xterm.mjs';

// The first 16 MiB of the memory belong to the engine (its data, stack and buffers; the engine
// needs about 4 MiB now and instantiation fails if it ever outgrows this). Guest RAM follows.
const ENGINE_PAGES = 256;
const RAM_PAGES = 1024; // 64 MiB
// The builds' maximum memory (build.zig): 4 GiB for wasm32, the 16 GiB Memory64 cap for wasm64.
const MAX_PAGES = { 32: 65536, 64: 262144 };
const STATUS_MS = 250;

const params = new URLSearchParams(location.search);
const mem = params.get('mem') ?? '32';
const build = `engine${mem}`;
const statusLine = document.getElementById('status');
const term = new Terminal({ convertEol: true, disableStdin: true }); // bare programs print bare \n
term.open(document.getElementById('terminal'));

function status(text, error = false) {
  statusLine.textContent = `${build} · ${text}`;
  statusLine.classList.toggle('error', error);
}

// Memory64 takes its limits as BigInt; everything else in the engine interface is 32-bit.
function memoryDescriptor(initial, maximum) {
  if (mem === '64') return { address: 'i64', initial: BigInt(initial), maximum: BigInt(maximum), shared: true };
  return { initial, maximum, shared: true };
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

  const memory = new WebAssembly.Memory(memoryDescriptor(ENGINE_PAGES + RAM_PAGES, MAX_PAGES[mem]));
  const worker = new Worker('worker.js', { type: 'module' });
  let shown = 0;
  worker.onmessage = ({ data }) => {
    switch (data.type) {
      case 'uart':
        term.write(data.bytes);
        break;
      case 'running':
        if (performance.now() - shown < STATUS_MS) break;
        shown = performance.now();
        status(`running · ${data.insns.toLocaleString()} instructions`);
        break;
      case 'stopped':
        status(`${data.reason} at 0x${data.pc.toString(16)} · ${data.insns.toLocaleString()} instructions`,
          data.reason !== 'self_loop');
        break;
      case 'error':
        status(data.message, true);
        break;
    }
  };
  worker.onerror = (e) => status(`worker: ${e.message}`, true);
  status(`running ${bare}`);
  worker.postMessage({ memory, mem, bare: new URL(bare, location.href).href, enginePages: ENGINE_PAGES, ramPages: RAM_PAGES });
}

main().catch((e) => status(e.message, true));
