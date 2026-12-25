// The work on the shared directory's files for the page (sharefiles.js), in a worker of its own for
// each job, so that OPFS files are written through sync access handles, which every browser with OPFS
// has, and so that the page isn't held up.
//
// Messages: the job first,
//   { add: { root, opfs, path, items, confirm } }  puts `items` (sharetree.js gather) into a folder; with
//                            `confirm` it asks about files that are there, else it replaces them;
//   { save: { root, opfs, path, names, top, to } }  makes a tar of `names` in a folder (sharetar.js):
//                            into the file `to` (a save picker's handle), or without one as a Blob,
// where the folder is `path` (names) under root (a FileSystemDirectoryHandle) or opfs (an OPFS path);
// then { answer } to a question, and { cancel: true }. Answers: { progress }, { ask } (a question), and
// at the end { done } or { error, name }.
import { guestDirectory } from './opfs.js';
import { KIND, Meta } from './sharemeta.js';
import { listTree, pourTar, tarBlob } from './sharetar.js';
import { Cancelled, addTree } from './sharetree.js';

const cancel = new AbortController();
let answered = () => {};

onmessage = async ({ data }) => {
  if (data.cancel) {
    cancel.abort();
    answered(null);
    return;
  }
  if ('answer' in data) {
    answered(data.answer);
    return;
  }
  try {
    postMessage({ done: await (data.add ? add(data.add) : save(data.save)) });
  } catch (e) {
    postMessage({ error: e?.message ?? String(e), name: e?.name });
  }
};

const progress = (p) => postMessage({ progress: p });

async function open({ root, opfs, path }) {
  const top = root ?? (await guestDirectory(opfs));
  let dir = top;
  for (const name of path) dir = await dir.getDirectoryHandle(name);
  // What the guest gave its files (vCPU 0's worker writes it a second after a change).
  const meta = await Meta.open(top).catch(() => new Meta(top));
  return { top, dir, meta };
}

async function add(job) {
  const { dir, meta } = await open(job);
  // On the host a link and a device are plain files, but writing to one wouldn't make it one for the
  // guest, and a hard link's data may be in another file.
  const kept = (path) => {
    const p = [...job.path, path].join('/');
    const plain = meta.kind(p, 'file') === KIND.file && meta.resolve(p) === p;
    return plain ? null : 'it is a link or a device of the guest\'s: remove it there first';
  };
  return addTree(dir, job.items, {
    kept,
    ask: job.confirm ? (question) => new Promise((resolve) => {
      answered = resolve;
      postMessage({ ask: question });
    }) : undefined,
    // (The browser's limit says nothing about a picked folder's disk.)
    room: async () => {
      if (job.root) return null;
      const { quota, usage = 0 } = (await navigator.storage.estimate?.()) ?? {};
      return quota ? Math.max(quota - usage, 0) : null;
    },
    onprogress: progress,
    signal: cancel.signal,
  });
}

async function save(job) {
  const { signal } = cancel;
  const { top, meta } = await open(job);
  let out = null;
  try {
    const { entries, bytes, special, problems } = await listTree(top, job.path, job.names, meta, { top: job.top, signal, onprogress: (listed) => every(() => progress({ listed })) });
    if (!job.to) {
      const made = await tarBlob(entries, { signal });
      return { ...made, bytes: made.blob.size, special, problems: [...problems, ...made.problems] };
    }
    out = await job.to.createWritable();
    const poured = await pourTar(entries, (b) => out.write(b), { signal, onprogress: (done) => progress({ bytes: done, total: bytes }) });
    if (signal.aborted) throw new Cancelled();
    await out.close();
    return { ...poured, special, problems: [...problems, ...poured.problems] };
  } catch (e) {
    await out?.abort().catch(() => {});
    // (The picker has made the file, or emptied it.)
    if (job.to && (await job.to.getFile().catch(() => null))?.size === 0) await job.to.remove?.().catch(() => {});
    throw e;
  }
}

let last = 0;
function every(f) {
  const now = performance.now();
  if (now - last < 250) return;
  last = now;
  f();
}
