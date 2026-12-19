// The Tailscale network's worker (tailnet.js TailNet starts it): tailnet.wasm (Tailscale's
// userspace node and the Wisp server end, src/tailnet/) between the page and vCPU 0's network
// stack. Loaded only for #net=tailscale.
import { TailnetBackend } from './tailnet.js';
import { BOOT_PATIENCE_MS, fetchRetry } from './retry.js';

const COUNTERS_MS = 500;
let backend = null;
// The page's connection the packets belong to (TailNet drops those of an earlier one).
let generation = 0;

onmessage = async ({ data }) => {
  switch (data.type) {
    case 'init':
      try {
        // The Go toolchain's wasm_exec.js, which defines globalThis.Go.
        await import(new URL('./wasm_exec.js', import.meta.url).href);
        const response = await fetchRetry(new URL('./tailnet.wasm', import.meta.url), { what: 'tailnet.wasm', read: (r) => r,
          patience: BOOT_PATIENCE_MS }).catch((e) => {
          throw e.status ? new Error(`${e.message} (build it with build/tailnet.sh)`) : e;
        });
        const module = await WebAssembly.compileStreaming(response);
        backend = await TailnetBackend.start(module, globalThis.Go, {
          config: data.config,
          send: (packets) => postMessage({ type: 'packets', packets, generation }, packets),
          onStatus: (status) => postMessage({ type: 'status', status }),
        });
        let last = '';
        setInterval(() => {
          const counters = backend.counters();
          const text = JSON.stringify(counters);
          if (text === last) return;
          last = text;
          postMessage({ type: 'counters', counters });
        }, COUNTERS_MS);
      } catch (e) {
        postMessage({ type: 'error', message: e.message });
      }
      break;
    case 'open':
      generation = data.generation;
      backend?.open();
      break;
    case 'reset':
      backend?.reset();
      break;
    case 'input': {
      const error = backend?.input(data.packets);
      if (error) postMessage({ type: 'protocol', error });
      break;
    }
    case 'exitnode':
      backend?.setExitNode(data.name);
      break;
    case 'login':
      backend?.login();
      break;
    case 'logout':
      backend?.logout();
      break;
  }
};
