// Files that the page writes as it makes them, never whole in memory (export.js): to a file that the visitor picks
// (Chrome and Edge have a picker for that), else as a download that the service worker answers with a stream
// (sw.js, which every other browser has where the page is served over https or from localhost).
//
// Either way the file is an object with these, called one after the other:
//   start(size)      before anything else; the file's size, null if it isn't known yet
//   write(bytes)     the next bytes (a Uint8Array of its own memory: it's given away)
//   skip(n)          n zeros: a hole in a file that was picked, sent in a download
//   end()            the file is whole
//   abort(why)       there will be no file: the picked one stays as it was, the download fails
const ZEROS = 1 << 20;
const START_MS = 15_000;
const PING_MS = 10_000; // (browsers stop a service worker that hears nothing for 30 s)

// A file for `name`, of `types` (showSaveFilePicker's). To be called in a click. Null: the visitor chose none.
export async function saveStream(name, types) {
  if (typeof globalThis.showSaveFilePicker !== 'function') return new Download(name);
  try {
    return new Picked(await showSaveFilePicker({ suggestedName: name, types }));
  } catch (e) {
    if (e?.name === 'AbortError') return null;
    throw e;
  }
}

// Whether what's saved goes straight to a file, with holes where it has only zeros.
export const picksFile = () => typeof globalThis.showSaveFilePicker === 'function';

class Picked {
  constructor(handle) {
    Object.assign(this, { handle, out: null, at: 0, holes: false });
  }

  async start() {
    this.out = await this.handle.createWritable();
  }

  async write(bytes) {
    await this.out.write({ type: 'write', position: this.at, data: bytes });
    this.at += bytes.length;
    this.holes = false;
  }

  async skip(n) {
    this.at += n;
    this.holes = true;
  }

  async end() {
    if (this.holes) await this.out.truncate(this.at);
    await this.out.close();
  }

  async abort() {
    await this.out?.abort().catch(() => {});
    // (The browser made an empty file when a new name was picked.)
    if ((await this.handle.getFile().catch(() => null))?.size === 0) await this.handle.remove?.().catch(() => {});
  }
}

class Download {
  constructor(name) {
    Object.assign(this, { name, port: null, wanted: null, ended: null, timer: null });
  }

  async start(size) {
    const worker = await serviceWorker();
    const { port1, port2 } = new MessageChannel();
    const url = new URL(`download/${crypto.randomUUID()}`, location.href).href;
    this.port = port1;
    // (The worker asks for each piece once the browser has taken the one before.)
    this.next = this.want();
    const ready = new Promise((resolve) => {
      port1.onmessage = ({ data }) => {
        if (data === 'ready') resolve();
        else if (data === 'pull') this.wanted.resolve();
        else this.wanted.reject(this.ended = new Error('the download was stopped'));
      };
    });
    worker.postMessage({ type: 'download', url, name: this.name, size }, [port2]);
    await soon(ready, 'the page\'s service worker didn\'t answer: reload the page and try again');
    this.timer = setInterval(() => worker.postMessage({ type: 'ping' }), PING_MS);
    // (The answer is a download, so the page stays.)
    const a = Object.assign(document.createElement('a'), { href: url });
    document.body.append(a);
    a.click();
    a.remove();
    await soon(this.next, 'the browser didn\'t start the download');
  }

  want() {
    const next = new Promise((resolve, reject) => (this.wanted = { resolve, reject }));
    next.catch(() => {});
    return next;
  }

  async send(message, transfer = []) {
    await this.next;
    if (this.ended) throw this.ended;
    this.next = this.want();
    this.port.postMessage(message, transfer);
  }

  async write(bytes) {
    // (Only the bytes themselves, if they're a part of more.)
    const own = bytes.byteLength === bytes.buffer.byteLength ? bytes : bytes.slice();
    await this.send(own, [own.buffer]);
  }

  async skip(n) {
    for (let left = n; left > 0; left -= ZEROS) await this.write(new Uint8Array(Math.min(left, ZEROS)));
  }

  async end() {
    await this.send('end');
    this.close();
  }

  async abort(why) {
    this.port?.postMessage({ error: why?.message ?? 'stopped' });
    this.close();
  }

  close() {
    clearInterval(this.timer);
    this.port = null;
  }
}

async function soon(promise, why) {
  let timer;
  try {
    return await Promise.race([promise, new Promise((_, reject) => (timer = setTimeout(() => reject(new Error(why)), START_MS)))]);
  } finally {
    clearTimeout(timer);
  }
}

// The page's service worker, started if there's none.
async function serviceWorker() {
  const sw = navigator.serviceWorker;
  if (!sw || !isSecureContext) throw new Error('this browser has no way to save a file this big from a page here: it needs the page over https or from localhost');
  try {
    if (!(await sw.getRegistration())) await sw.register('sw.js');
    return (await soon(sw.ready, 'it takes too long')).active;
  } catch (e) {
    throw new Error(`this browser can't save the file: the page's service worker (sw.js) didn't start: ${e.message}`);
  }
}
