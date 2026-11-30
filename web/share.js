// The shared directory: a virtio-9p device whose 9P2000.L server is in the engine
// (dev/virtio/p9.zig), and the directory it serves, an OPFS directory or a folder the user picked,
// on vCPU 0's worker (opfs.js Tree). The guest mounts it with
//   mount -t 9p -o trans=virtio share /mnt
//
// The page gets it from its URL's fragment:
//   #share=opfs[:<dir>]&tag=<tag>   the OPFS directory <dir> (default share), made if it isn't there
//   #share=pick&tag=<tag>           a folder the user picks: the page waits for a click on its button
//                                   (browsers only show the picker after one), then boots
// - tag: the mount tag (default share).
// Without #share= the guest has no shared directory.
//
// vCPU 0's worker (ShareHost): after every slice it asks the engine for the next operation on the
// directory (vm_p9_next: the server answers what it can itself) and carries it out. Operations on
// open files of an OPFS directory are synchronous (sync access handles) and done at once; the others
// are promises, and the next request waits until the operation is done (vm_p9_done).
import { Tree, errorCode, opfsDirectory } from './opfs.js';

const DEFAULT_TAG = 'share';
const DEFAULT_DIR = 'share';
const OPS = ['forget', 'stat', 'walk', 'read', 'write', 'readdir', 'create', 'mkdir', 'remove', 'rename', 'truncate',
  'fsync', 'close', 'statfs']; // p9.zig OpKind
const KIND = { file: 1, directory: 2 };
const ERRNO = { EPERM: 1, ENOENT: 2, EIO: 5, EBADF: 9, EACCES: 13, EBUSY: 16, EEXIST: 17, ENOTDIR: 20, EISDIR: 21,
  EINVAL: 22, ENOSPC: 28, ENAMETOOLONG: 36, ENOTEMPTY: 39 };
const MAX_NAME = 255;

// The page's shared directory from its URL fragment, or null without #share=.
export function shareOptions(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const share = params.get('share');
  if (share === null) return null;
  const tag = params.get('tag') ?? DEFAULT_TAG;
  const bytes = new TextEncoder().encode(tag).length;
  if (bytes < 1 || bytes > 64) throw new Error(`&tag= must be 1 to 64 bytes, not ${JSON.stringify(tag)}`);
  if (share === 'pick') return { kind: 'pick', tag, name: 'a picked folder' };
  const m = /^opfs(?::(.*))?$/.exec(share);
  if (!m) throw new Error(`#share= must be opfs, opfs:<dir> or pick, not ${share}`);
  const dir = (m[1] ?? DEFAULT_DIR).replace(/^\/+|\/+$/g, '');
  return { kind: 'opfs', dir, tag, name: `opfs:${dir}` };
}

// Main thread: shows `button` and waits until the user picks a folder with it (read and write
// permission); returns its handle.
export function pickFolder(button) {
  if (typeof showDirectoryPicker !== 'function') return Promise.reject(new Error('#share=pick: this browser has no showDirectoryPicker'));
  button.hidden = false;
  return new Promise((resolve) => {
    button.onclick = async () => {
      try {
        const handle = await showDirectoryPicker({ id: 'wasm-vm-share', mode: 'readwrite' });
        button.hidden = true;
        resolve(handle);
      } catch (e) {
        // Cancelled: the button stays for another try.
        console.warn(`share: no folder picked (${e.message})`);
      }
    };
  });
}

// vCPU 0's worker: the directory as a Tree (`share` from shareOptions, with `handle` for pick).
export async function openTree(share) {
  if (share.kind === 'opfs') return new Tree(await opfsDirectory(share.dir), { sync: true });
  const permission = share.handle.queryPermission ? await share.handle.queryPermission({ mode: 'readwrite' }) : 'granted';
  if (permission !== 'granted') {
    throw new Error(`share: no permission to write to ${share.handle.name}`);
  }
  return new Tree(share.handle);
}

// vCPU 0's worker: carries out the engine's operations on the directory.
export class ShareHost {
  constructor(vm, memory, tree, tag) {
    Object.assign(this, { vm, memory, tree });
    this.decoder = new TextDecoder();
    this.encoder = new TextEncoder();
    this.pending = null; // the operation in progress (a promise), if any
    this.listing = null; // { path, entries }: the directory being read
    this.counters = { ops: 0, asyncOps: 0, hostErrors: 0 };
    vm.attachShare(tag);
  }

  get busy() {
    return this.pending !== null;
  }

  // After every slice and every operation: the engine's next operations until one has to wait.
  poll() {
    while (!this.pending) {
      const call = this.vm.shareNext();
      if (call === 0) return;
      const done = this.exec(call);
      if (done instanceof Promise) {
        this.counters.asyncOps++;
        this.pending = done.then(() => {
          this.pending = null;
          this.vm.shareDone();
          this.poll();
        });
        return;
      }
      this.vm.shareDone();
    }
  }

  // Carries out the operation at `call` (main.zig ShareCall), writing its results there; a
  // promise if it isn't done yet.
  exec(call) {
    const view = new DataView(this.memory.buffer, call, 64 + 16 * 24);
    const op = OPS[view.getUint32(0, true)];
    this.counters.ops++;
    const finish = (result) => {
      try {
        this.result(view, op, call, result);
      } catch (e) {
        this.fail(view, op, e);
      }
    };
    try {
      const result = this.run(view, op);
      if (result instanceof Promise) return result.then(finish, (e) => this.fail(view, op, e));
      finish(result);
    } catch (e) {
      this.fail(view, op, e);
    }
    return undefined;
  }

  string(view, at) {
    const len = view.getUint32(at + 4, true);
    if (len === 0) return '';
    return this.decoder.decode(new Uint8Array(this.memory.buffer, view.getUint32(at, true), len).slice());
  }

  data(view) {
    return new Uint8Array(this.memory.buffer, view.getUint32(32, true), view.getUint32(36, true));
  }

  // Starts the operation: a value or a promise of one.
  run(view, op) {
    const t = this.tree;
    const path = this.string(view, 8);
    const offset = view.getFloat64(24, true);
    switch (op) {
      case 'forget':
        this.listing = null;
        return t.forget();
      case 'stat':
        return t.stat(path);
      case 'walk':
        return t.walk(path, this.string(view, 16).split('/'));
      case 'read':
        return t.read(path, offset, this.data(view));
      case 'write':
        return t.write(path, offset, this.data(view));
      case 'readdir':
        // A new listing when the guest starts from the beginning (or another directory).
        if (offset === 0 || this.listing?.path !== path) {
          return t.list(path).then((entries) => (this.listing = { path, entries }));
        }
        return this.listing;
      case 'create': {
        const flags = view.getUint32(4, true);
        return t.create(path, { excl: (flags & 1) !== 0, trunc: (flags & 2) !== 0 });
      }
      case 'mkdir':
        return t.mkdir(path);
      case 'remove':
        return t.remove(path, (view.getUint32(4, true) & 1) !== 0);
      case 'rename':
        return t.rename(path, this.string(view, 16));
      case 'truncate':
        return t.truncate(path, offset);
      case 'fsync':
        return t.flush(path);
      case 'close':
        return t.close(path);
      case 'statfs':
        return t.space();
      default:
        throw new Error(`share: unknown operation ${view.getUint32(0, true)}`);
    }
  }

  result(view, op, call, r) {
    const attr = (i, a) => {
      const at = 64 + 24 * i;
      view.setUint32(at, KIND[a.kind] ?? 0, true);
      view.setFloat64(at + 8, a.size ?? 0, true);
      view.setFloat64(at + 16, a.mtime ?? 0, true);
    };
    switch (op) {
      case 'stat':
      case 'create':
      case 'mkdir':
        attr(0, r);
        break;
      case 'walk':
        r.kinds.forEach((kind, i) => attr(i, { kind }));
        view.setUint32(44, r.kinds.length, true);
        if (r.error) view.setUint32(40, ERRNO[r.error] ?? ERRNO.EIO, true);
        break;
      case 'read':
      case 'write':
        view.setUint32(44, r, true);
        break;
      case 'readdir':
        view.setUint32(44, this.entries(view, r.entries), true);
        break;
      case 'statfs':
        view.setFloat64(48, r.total, true);
        view.setFloat64(56, r.free, true);
        break;
    }
  }

  // Writes the listing's entries from index `offset` as kind, name length, name, while their 9P
  // sizes (24 + the name's length) fit `count`; returns how many.
  entries(view, entries) {
    const out = this.data(view);
    let budget = view.getUint32(36, true);
    let at = 0;
    let n = 0;
    for (const e of entries.slice(view.getFloat64(24, true))) {
      const name = this.encoder.encode(e.name);
      if (name.length > MAX_NAME) continue;
      if (24 + name.length > budget) break;
      budget -= 24 + name.length;
      out[at] = KIND[e.kind];
      out[at + 1] = name.length;
      out.set(name, at + 2);
      at += 2 + name.length;
      n++;
    }
    return n;
  }

  fail(view, op, e) {
    const code = errorCode(e);
    this.counters.hostErrors++;
    // TypeMismatchError: a file where a directory was expected, or the other way round.
    const errno = op === 'create' && code === 'ENOTDIR' ? ERRNO.EISDIR : (ERRNO[code] ?? ERRNO.EIO);
    if (errno === ERRNO.EIO) console.warn(`share: ${op}: ${e?.message ?? e}`);
    view.setUint32(40, errno, true);
  }

  stats() {
    return { ...this.vm.shareStats(), ...this.counters, open: this.tree.open.size };
  }
}
