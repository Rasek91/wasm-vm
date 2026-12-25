// Folders out of the shared directory (sharefiles.js), as one tar archive.
//
// Tar, not zip: the guest is a Linux, and a tar keeps what a project folder there has: modes,
// symbolic and hard links, names and sizes of any length. It needs no checksum of a file before or
// after it, so the archive can be written as it is read, or be a list of the files themselves
// (`tarBlob`) where a page can't write to the visitor's disk. Windows, macOS and Linux all open it.
//
// - listTree(root, path, names, meta): what goes in, read from the directory handles, with the
//   metadata the guest gave it (sharemeta.js).
// - pourTar(entries, sink): the archive, written piece by piece.
// - tarBlob(entries): the archive as a Blob that refers to the files, for the browser to read as it
//   saves it. Only the headers are in memory. (A file the guest changes before the browser has read it
//   may fail that download, or be in it as a mix of both; there's no other way without a save picker.)
//
// The archive is for a disk outside the machine, and everything in it is the guest's word:
// - It has one folder at its top, which everything is in, and no name with .., / or \ in it (\ is a
//   separator on Windows: _ is there instead).
// - A symbolic link goes in as the link it is, never as what it leads to. Links come last, so that
//   nothing is unpacked through one, also where a disk takes two names for the same.
// - A file with several names goes in once, its other names as links to the first.
// - FIFOs, sockets and device nodes are left out, and so are the set-user-ID and set-group-ID bits.
// - The guest may change it all meanwhile. The list is made first, and has an end (MAX_ENTRIES). A file
//   that's gone when its turn comes is left out; one that got shorter is filled up with zeros to the
//   size its header has, one that got longer is cut there; the visitor is told of both.
import { KIND, hidden } from './sharemeta.js';
import { Cancelled, PART } from './sharetree.js';

const BLOCK = 512;
const PIECE = 1 << 20; // read and written at a time
const MAX_ENTRIES = 1_000_000;
const MAX_DEPTH = 2000;
const TRIES = 3; // to read a piece of a file that changes under the reading (then it's zeros to its end)
const PROGRESS_MS = 250;

const encoder = new TextEncoder();
const join = (dir, name) => (dir === '' ? name : `${dir}/${name}`);
class TooMany extends Error {}
const ends = (e) => e instanceof Cancelled || e instanceof TooMany; // the whole archive, not one entry of it
const check = (signal) => {
  if (signal?.aborted) throw new Cancelled();
};

// `name` as the archive has it, or null: not a name.
const safe = (name) => (name === '' || name === '.' || name === '..' || /[/\0]/.test(name) ? null : name.replaceAll('\\', '_'));

// `name` as the file and the top folder of an archive are called: also a disk on Windows takes it.
export function archiveName(name) {
  const plain = name.replace(/[\\/:*?"<>|\p{Cc}\p{Cf}]/gu, '_').replace(/^[. ]+|[. ]+$/g, '').slice(0, 80);
  return plain === '' ? 'share' : plain;
}

// The entries of an archive of `names` in the folder `path` (names under the shared directory,
// whose handle is `root`), under one folder `top`; of a single folder, what's in it. `meta`: the
// shared directory's (sharemeta.js Meta). Resolves to { entries, bytes, special, problems }:
// entries: [{ at, type: 'dir' | 'file' | 'symlink', mode, uid, gid, mtime, handle, size, data, target }],
// `data` the path of a file's data if it has several names; special: how many were left out.
export async function listTree(root, path, names, meta, { top, signal, onprogress = () => {} }) {
  const out = { entries: [], bytes: 0, special: 0, problems: [] };
  const links = [];
  const started = meta.since ?? Date.now();
  const about = (p, host) => {
    const { mode, uid, gid, mtime } = meta.attr(p, host, { started });
    return { mode: mode & 0o1777, uid, gid, mtime: mtime[0] };
  };
  const at = async (p, kind) => {
    const parts = p.split('/');
    const last = parts.pop();
    let dir = root;
    for (const n of parts) dir = await dir.getDirectoryHandle(n);
    return kind === 'directory' ? dir.getDirectoryHandle(last) : dir.getFileHandle(last);
  };
  const gone = (p, e) => out.problems.push({ path: p, why: e?.name === 'NotFoundError' ? 'gone meanwhile' : e?.message ?? String(e) });

  // One entry, `p` in the shared directory, `to` in the archive; a folder's contents come later.
  const folders = [];
  const add = async (p, to, handle) => {
    if (out.entries.length + links.length >= MAX_ENTRIES || folders.length >= MAX_ENTRIES) throw new TooMany(`more than ${MAX_ENTRIES.toLocaleString()} files and folders: pack them in the guest (tar)`);
    if (handle.kind === 'directory') {
      out.entries.push({ at: `${to}/`, type: 'dir', ...about(p, { kind: 'directory' }) });
      if (p.split('/').length < MAX_DEPTH) folders.push([p, to, handle]);
      else out.problems.push({ path: p, why: 'too many folders deep' });
      return;
    }
    const kind = meta.kind(p, 'file');
    if (kind === KIND.special) {
      out.special++;
      return;
    }
    const data = meta.resolve(p);
    const inode = meta.get(data);
    const from = data === p ? handle : await at(data, 'file');
    const f = await from.getFile();
    const attr = about(p, { kind: 'file', size: f.size, mtime: f.lastModified });
    if (kind === KIND.symlink) {
      if (inode.l === '' || inode.l.includes('\0')) out.problems.push({ path: p, why: 'a link to nowhere' });
      else links.push({ at: to, type: 'symlink', target: inode.l, ...attr });
      return;
    }
    out.entries.push({ at: to, type: 'file', handle: from, size: f.size, data: inode?.ln ? data : null, ...attr });
    out.bytes += f.size;
  };
  // The entries of a directory (`only`: those of these names), by name.
  const read = async (p, to, dir, only) => {
    const found = [];
    for await (const [name, h] of dir.entries()) {
      check(signal);
      if (!(only && !only.has(name)) && !(p === '' && hidden(name)) && !PART.test(name)) found.push([name, h]);
      if (found.length > MAX_ENTRIES) break;
    }
    found.sort((a, b) => (a[0] < b[0] ? -1 : 1));
    const used = new Set(found.map(([name]) => name));
    for (const [name, h] of found) {
      check(signal);
      let plain = safe(name);
      if (plain === null) {
        out.problems.push({ path: join(p, name), why: 'not a name' });
        continue;
      }
      // (a\b beside a_b)
      if (plain !== name) for (let k = 2; used.has(plain); k++) plain = `${safe(name)}_${k}`;
      used.add(plain);
      try {
        await add(join(p, name), `${to}/${plain}`, h);
      } catch (e) {
        if (ends(e)) throw e;
        gone(join(p, name), e);
      }
      onprogress(out.entries.length);
    }
  };

  const here = path.join('/');
  if (names.length === 1 && (await isFolder(root, at, join(here, names[0])))) {
    const p = join(here, names[0]);
    await add(p, top, await at(p, 'directory'));
  } else {
    const dir = here === '' ? root : await at(here, 'directory');
    out.entries.push({ at: `${top}/`, type: 'dir', ...about(here, { kind: 'directory' }) });
    await read(here, top, dir, new Set(names));
  }
  while (folders.length > 0) {
    const [p, to, dir] = folders.pop();
    try {
      await read(p, to, dir);
    } catch (e) {
      if (ends(e)) throw e;
      gone(p, e);
    }
  }
  for (const l of links) out.entries.push(l);
  return out;
}

async function isFolder(root, at, p) {
  try {
    await at(p, 'directory');
    return true;
  } catch (e) {
    if (e?.name === 'TypeMismatchError') return false;
    throw e;
  }
}

function field(header, at, length, text) {
  header.set(encoder.encode(text).subarray(0, length), at);
}

const octal = (n, digits) => n.toString(8).padStart(digits, '0');

// One record of a pax header: its length, which counts itself, the key and the value.
function record(key, value) {
  const rest = encoder.encode(` ${key}=${value}\n`);
  let n = rest.length + 1;
  while (`${n}`.length + rest.length !== n) n = `${n}`.length + rest.length;
  const out = new Uint8Array(n);
  out.set(encoder.encode(`${n}`));
  out.set(rest, n - rest.length);
  return out;
}

const concat = (parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
};
const padding = (size) => new Uint8Array((BLOCK - (size % BLOCK)) % BLOCK);

const TYPES = { file: '0', link: '1', symlink: '2', dir: '5', pax: 'x' };

function ustar({ at, type, mode, uid = 0, gid = 0, mtime = 0, size = 0, target = '' }) {
  const h = new Uint8Array(BLOCK);
  field(h, 0, 100, at);
  field(h, 100, 8, octal(mode, 7));
  field(h, 108, 8, octal(uid, 7));
  field(h, 116, 8, octal(gid, 7));
  field(h, 124, 12, octal(size, 11));
  field(h, 136, 12, octal(mtime, 11));
  field(h, 148, 8, ' '.repeat(8));
  field(h, 156, 1, TYPES[type]);
  field(h, 157, 100, target);
  field(h, 257, 8, 'ustar\x0000');
  field(h, 148, 8, `${octal(h.reduce((a, b) => a + b, 0), 6)}\0 `);
  return h;
}

// An entry's header: a ustar one, after a pax one with what doesn't fit there (a name longer than 100
// bytes or not in ASCII, a file of 8 GiB and more, large numbers).
export function tarHeader(e) {
  const records = [];
  const plain = { ...e };
  for (const [key, name] of [['at', 'path'], ['target', 'linkpath']]) {
    const text = e[key] ?? '';
    if (text.length <= 100 && /^[\x20-\x7e]*$/.test(text)) continue;
    records.push(record(name, text));
    plain[key] = text.replace(/[^\x20-\x7e]/g, '_').slice(0, 100);
  }
  for (const [key, max] of [['size', 8 ** 11], ['uid', 8 ** 7], ['gid', 8 ** 7], ['mtime', 8 ** 11]]) {
    const n = e[key] ?? 0;
    if (n >= 0 && n < max) continue;
    records.push(record(key, `${n}`));
    plain[key] = 0;
  }
  if (records.length === 0) return ustar(plain);
  const pax = concat(records);
  return concat([ustar({ at: 'PaxHeaders/entry', type: 'pax', mode: 0o644, size: pax.length }), pax, padding(pax.length), ustar(plain)]);
}

const END = new Uint8Array(2 * BLOCK);

// The archive's pieces in order: bytes, or { file, handle, size, path } for `size` bytes of a file.
// `out`: { files, problems }, how many files and links are in it, and what isn't.
async function* pieces(entries, out, signal) {
  const first = new Map(); // a file's data -> the name it's in the archive by
  for (const e of entries) {
    check(signal);
    if (e.type !== 'dir') out.files++;
    if (e.type !== 'file') {
      yield tarHeader(e);
      continue;
    }
    if (e.data !== null && first.has(e.data)) {
      yield tarHeader({ ...e, type: 'link', size: 0, target: first.get(e.data) });
      continue;
    }
    let file;
    try {
      file = await e.handle.getFile();
    } catch (error) {
      out.files--;
      out.problems.push({ path: e.at, why: error?.name === 'NotFoundError' ? 'gone meanwhile' : error?.message ?? String(error) });
      continue;
    }
    if (e.data !== null) first.set(e.data, e.at);
    yield tarHeader({ ...e, size: file.size });
    yield { file, handle: e.handle, size: file.size, path: e.at };
    yield padding(file.size);
  }
  yield END;
}

// The archive as a Blob, and what's in it and missing: { blob, files, problems }.
export async function tarBlob(entries, { signal } = {}) {
  const parts = [];
  const out = { files: 0, problems: [] };
  for await (const p of pieces(entries, out, signal)) {
    if (p.file) parts.push(p.file);
    else if (p.length > 0) parts.push(p);
  }
  return { blob: new Blob(parts, { type: 'application/x-tar' }), ...out };
}

// Writes the archive with `write(bytes)` (a promise; the bytes are the callee's). Resolves to
// { bytes, files, problems }; `onprogress(bytes)` a few times a second.
export async function pourTar(entries, write, { signal, onprogress = () => {} } = {}) {
  const out = { files: 0, problems: [] };
  let held = new Uint8Array(PIECE);
  let fill = 0;
  let bytes = 0;
  let last = performance.now();
  const put = async (b) => {
    for (let at = 0; at < b.length;) {
      const n = Math.min(b.length - at, PIECE - fill);
      held.set(b.subarray(at, at + n), fill);
      at += n;
      fill += n;
      if (fill < PIECE) break;
      check(signal);
      const full = held;
      held = new Uint8Array(PIECE);
      fill = 0;
      await write(full);
    }
    bytes += b.length;
    const now = performance.now();
    if (now - last < PROGRESS_MS) return;
    last = now;
    onprogress(bytes);
  };
  for await (const p of pieces(entries, out, signal)) {
    if (p.file) await pourFile(p, put, out.problems, signal);
    else await put(p);
  }
  if (fill > 0) await write(held.subarray(0, fill));
  return { bytes, ...out };
}

// Exactly `size` bytes of a file that may change meanwhile.
async function pourFile({ file, handle, size, path }, put, problems, signal) {
  const taken = file.lastModified;
  let f = file;
  let tries = 0;
  let changed = false;
  for (let at = 0; at < size;) {
    check(signal);
    const want = Math.min(PIECE, size - at);
    let got = null;
    if (tries < TRIES) {
      try {
        f ??= await handle.getFile();
        got = new Uint8Array(await f.slice(at, at + want).arrayBuffer());
      } catch {
        // Changed since the File was taken (another one), or gone.
      }
      if (!(got?.length > 0)) {
        f = null;
        tries++;
        changed = true;
        continue;
      }
    }
    if (got) tries = 0;
    got ??= new Uint8Array(want);
    await put(got);
    at += got.length;
  }
  if (!changed) {
    try {
      changed = (await handle.getFile()).lastModified !== taken;
    } catch {
      changed = true;
    }
  }
  if (changed) problems.push({ path, why: 'changed while it was read' });
}
