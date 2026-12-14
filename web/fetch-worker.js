// The fetch network's worker (fetchnet.js FetchNet starts it): fetchnet.wasm and the fetch()
// calls (fetchnet.js FetchBackend), between the page and vCPU 0's network stack. The CA is kept in
// the origin's OPFS (wasm-vm/fetch-ca.bin: its secret key and certificate), made on first use;
// a Web Lock keeps two tabs from making two.
import { FetchBackend } from './fetchnet.js';

const CA_FILE = 'fetch-ca.bin';
const STATS_MS = 500;
let backend = null;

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

onmessage = async ({ data }) => {
  switch (data.type) {
    case 'init':
      try {
        const response = await fetch(new URL('./fetchnet.wasm', import.meta.url));
        if (!response.ok) throw new Error(`fetchnet.wasm: ${response.status} ${response.statusText}`);
        const module = await WebAssembly.compile(await response.arrayBuffer());
        backend = new FetchBackend(module, {
          ports: data.ports,
          upgrade: data.upgrade,
          proxy: data.proxy,
          send: (packets) => postMessage({ type: 'packets', packets }, packets),
        });
        const { pem, note } = await setUpCa();
        postMessage({ type: 'ready', pem, note });
        let last = '';
        setInterval(() => {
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
      backend.open();
      break;
    case 'input':
      backend.input(data.packets);
      break;
    case 'credit':
      backend.credit(data.list);
      break;
  }
};
