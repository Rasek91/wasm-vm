// The fetch network's worker (fetchnet.js FetchNet starts it): fetchnet.wasm and the fetch()
// calls (fetchnet.js FetchBackend), between the page and vCPU 0's network stack. The CA is kept in
// the origin's OPFS (wasm-vm/fetch-ca.bin: its secret key and certificate), made on first use;
// a Web Lock keeps two tabs from making two. If fetchnet.wasm traps (a bug in it), the page hears of
// it and the next connection gets a new instance with the same CA; until then, what the engine sends
// is dropped.
import { FetchBackend } from './fetchnet.js';
import { BOOT_PATIENCE_MS, fetchRetry } from './retry.js';

const CA_FILE = 'fetch-ca.bin';
const STATS_MS = 500;
let backend = null;
let start = null; // a new backend
let ca = null;
// The engine's connection, and how many bytes of its packets it handled (datagrams.js).
let generation = 0;
let handled = 0;

async function caDir() {
  const root = await navigator.storage.getDirectory();
  return root.getDirectoryHandle('wasm-vm', { create: true });
}

async function readCa() {
  try {
    const file = await (await (await caDir()).getFileHandle(CA_FILE)).getFile();
    return new Uint8Array(await file.arrayBuffer());
  } catch {
    return null;
  }
}

async function writeCa(bytes) {
  const w = await (await (await caDir()).getFileHandle(CA_FILE, { create: true })).createWritable();
  await w.write(bytes);
  await w.close();
}

// The CA from OPFS, or a new one saved there. Without OPFS, one for this page only.
async function setUpCa() {
  const run = async () => {
    const ca = backend.ca(await readCa());
    if (!ca.fresh) return { ...ca, note: 'the CA of this browser profile' };
    try {
      await writeCa(ca.saved);
      return { ...ca, note: 'a new CA, kept in this browser profile' };
    } catch (e) {
      return { ...ca, note: `a new CA for this page only (OPFS: ${e.message})` };
    }
  };
  if (!navigator.storage?.getDirectory) return { ...backend.ca(null), note: 'a CA for this page only (no OPFS)' };
  return navigator.locks ? navigator.locks.request('wasm-vm-fetch-ca', run) : run();
}

async function handle(data) {
  switch (data.type) {
    case 'init':
      try {
        const bytes = await fetchRetry(new URL('./fetchnet.wasm', import.meta.url), { what: 'fetchnet.wasm', patience: BOOT_PATIENCE_MS });
        const module = await WebAssembly.compile(bytes);
        start = () => new FetchBackend(module, {
          ports: data.ports,
          upgrade: data.upgrade,
          proxy: data.proxy,
          send: (packets) => postMessage({ type: 'packets', packets }, packets),
          onTrap: (e) => {
            console.error(e);
            postMessage({ type: 'trapped', message: e.message });
          },
        });
        backend = start();
        ca = await setUpCa();
        postMessage({ type: 'ready', pem: ca.pem, note: ca.note });
        let last = '';
        setInterval(() => {
          if (backend.trap) return;
          const stats = backend.stats();
          const text = JSON.stringify(stats);
          if (text === last) return;
          last = text;
          postMessage({ type: 'stats', stats });
        }, STATS_MS);
      } catch (e) {
        postMessage({ type: 'error', message: e.message });
      }
      break;
    case 'open':
      generation = data.generation;
      handled = 0;
      if (backend.trap) {
        backend = start();
        backend.ca(ca.saved);
      }
      backend.open();
      break;
    case 'input':
      if (backend.trap) break;
      backend.input(data.packets);
      for (const p of data.packets) handled += p.byteLength;
      postMessage({ type: 'handled', generation, bytes: handled });
      break;
    case 'credit':
      if (!backend.trap) backend.credit(data.list);
      break;
  }
}

onmessage = async ({ data }) => {
  try {
    await handle(data);
  } catch (e) {
    if (e !== backend?.trap) throw e; // (a trap: onTrap told)
  }
};
