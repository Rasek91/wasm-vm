// The shared directory's files from the page: files and folders dropped on the page, and files picked
// with "Add files", go into it, and the "Files" panel lists it, with a download for each file, and for
// folders and what's selected as one tar archive. The demo images mount the share at /root/share
// (build/demo-image.sh), so a file added here is there in the guest, and a file the guest puts there
// can be downloaded here.
//
// The page reads and writes the directory itself (sharefiles-worker.js, with sharetree.js to add and
// sharetar.js for the archives), next to vCPU 0's worker serving it to the guest (share.js): a file the
// guest has open can't be replaced (OPFS: the worker's sync access handle), that's reported as busy.
// A machine may have more shared folders (shares.js), a ShareFiles each: the panel has one of them at a time.
// Files go into the folder the panel shows (the top one of the first for a drop while it's closed). Files alone replace those by
// their names; of a dropped folder the visitor is asked once about all the files that are there.
//
// A download of several files or a folder goes straight into the file the visitor picks, where the
// browser has a save picker (Chrome, Edge); elsewhere the archive is a Blob that refers to the files,
// which the browser reads from the disk as it saves it. In Chrome and Edge a file's name can be
// dragged out of the panel, onto the desktop or into a folder (`DownloadURL`; no other browser has it,
// and it takes one file).
import { guestDirectory } from './opfs.js';
import { KIND, Meta, hidden } from './sharemeta.js';
import { archiveName } from './sharetar.js';
import { Cancelled, PART, gather } from './sharetree.js';

const SHOWN = 20; // problems listed in the panel

const mb = (n) => (n / 1e6).toFixed(n < 1e7 ? 2 : 1);
const size = (n) => (n < 1e3 ? `${n} B` : n < 1e6 ? `${(n / 1e3).toFixed(1)} kB` : `${mb(n)} MB`);
const count = (n, what) => `${n.toLocaleString()} ${what}${n === 1 ? '' : 's'}`;

// The DownloadURL of a dragged file: its type, name and URL, with colons between them (so none in the
// name, which is the guest's word: what follows one would be taken for the URL).
export const dragUrl = (name, url) => `application/octet-stream:${archiveName(name)}:${url}`;

// (No browser says whether it takes a DownloadURL: the Chromium ones do.)
const canDragOut = () => navigator.userAgentData?.brands?.some((b) => b.brand === 'Chromium') ?? false;

export class ShareFiles {
  // `share`: shareOptions' (with `handle` for pick); `status(text, error, ms)`: the page's status
  // line; `ask(question)`: about files that are there already (askExisting); `readOnly`: why files are
  // only downloaded, if they are (check mode: the guest's files must be those of the recording).
  constructor(share, { status, ask = async () => 'replace', readOnly = false, guestPath = '/root/share' }) {
    Object.assign(this, { share, status, ask, readOnly, guestPath });
    this.others = () => []; // the names of the machine's further shared folders, for its first one
    this.queue = Promise.resolve();
    this.jobs = new Set(); // what's being added and downloaded: { text, percent, cancel() }
    this.problems = null; // what the last one couldn't: { text, list: [{ path, why }] }
    this.onchange = () => {}; // the folder's files
    this.onjobs = () => {}; // `jobs` or `problems`
  }

  async root() {
    return this.share.handle ?? (await guestDirectory(this.share.dir));
  }

  async folder(path) {
    let dir = await this.root();
    for (const name of path) dir = await dir.getDirectoryHandle(name);
    return dir;
  }

  where(path) {
    return [this.guestPath, ...path].join('/');
  }

  // A job with its line in the panel and on the status line: `run(job)`, whose signal `job.cancel()`
  // aborts. A failure is told, and it's null then.
  async job(what, run) {
    const stop = new AbortController();
    const job = { what, text: `${what}: waiting`, percent: null, signal: stop.signal, cancel: () => stop.abort() };
    job.say = (text, percent = null) => {
      Object.assign(job, { text: `${what}: ${text}`, percent });
      this.status(`share: ${job.text}`, false, 0, percent);
      this.onjobs();
    };
    this.jobs.add(job);
    this.onjobs();
    try {
      return await run(job);
    } catch (e) {
      if (e?.name === 'AbortError') this.status(`share: ${what}: cancelled`, false, 10_000);
      else this.status(`share: ${what}: ${e.message}`, true, 30_000);
      return null;
    } finally {
      this.jobs.delete(job);
      this.onjobs();
    }
  }

  // Runs one job (sharefiles-worker.js) in a worker; `ask(question)` answers it.
  async work(message, { signal, onprogress, ask }) {
    if (signal.aborted) throw new Cancelled();
    const worker = new Worker(new URL('./sharefiles-worker.js', import.meta.url), { type: 'module' });
    // (It ends by itself: what it was writing goes.)
    const cancel = () => worker.postMessage({ cancel: true });
    signal.addEventListener('abort', cancel);
    try {
      return await new Promise((resolve, reject) => {
        worker.onmessage = async ({ data }) => {
          if (data.progress) onprogress(data.progress);
          else if (data.ask) worker.postMessage({ answer: await ask(data.ask).catch(() => null) });
          else if (data.error !== undefined) reject(Object.assign(new Error(data.error), { name: data.name ?? 'Error' }));
          else resolve(data.done);
        };
        worker.onerror = (e) => reject(new Error(e.message || 'the worker failed'));
        worker.postMessage(message);
      });
    } finally {
      signal.removeEventListener('abort', cancel);
      worker.terminate();
    }
  }

  // Whether there is something by that name at the top.
  async has(name) {
    try {
      await this.handle([name]);
      return true;
    } catch (e) {
      if (e?.name === 'NotFoundError') return false;
      throw e;
    }
  }

  // Which folder, for the worker.
  place(path) {
    return { root: this.share.handle ?? null, opfs: this.share.handle ? null : this.share.dir, path };
  }

  // Adds `dropped` (File objects and FileSystemDirectoryEntry's: sharetree.js droppedItems) to the
  // folder at `path` (names under the share), one drop after another; resolves to how many files were
  // added.
  add(dropped, path = []) {
    const list = [...dropped];
    const what = list.some((d) => d.isDirectory) ? 'item' : 'file';
    const p = this.job(`adding ${list.length === 1 ? list[0].name : count(list.length, what)}`, async (job) => {
      if (this.readOnly) throw new Error(this.readOnly);
      const other = path.length === 0 && this.others().find((name) => list.some((d) => d.name === name));
      if (other) throw new Error(`${this.where([other])} is another shared folder: choose it in "Files", and add what is in it there`);
      const before = this.queue;
      let done;
      this.queue = new Promise((resolve) => (done = resolve));
      try {
        await before;
        return await this.addNow(list, path, job, what);
      } finally {
        done();
        this.onchange();
      }
    });
    return p.then((n) => n ?? 0);
  }

  async addNow(list, path, job, what) {
    const t0 = performance.now();
    this.problems = null;
    const { signal } = job;
    const found = await gather(list, { path, signal, onprogress: ({ files }) => job.say(`${count(files, 'file')} found`) });
    const total = found.files;
    const of = (n) => `${n.toLocaleString()} of ${count(total, 'file')}`;
    const r = await this.work({ add: { ...this.place(path), items: found.items, confirm: list.some((d) => d.isDirectory) } }, {
      signal,
      ask: (question) => this.ask({ ...question, where: this.where(path) }),
      onprogress: ({ files, bytes }) => job.say(`${total > 1 ? `${of(files)}, ` : ''}${mb(bytes)} of ${mb(found.bytes)} MB`, found.bytes > 0 ? Math.floor((100 * bytes) / found.bytes) : null),
    });
    // (Of one that was cancelled they don't matter.)
    const problems = r.stopped === 'cancelled' ? [] : [...found.problems, ...r.problems];
    const whole = !r.stopped && r.skipped === 0 && problems.length === 0;
    const [first] = list;
    const label = list.length > 1 ? count(list.length, what) : first.name;
    const added = `${whole ? label : of(r.files)} (${whole && what === 'item' ? `${count(total, 'file')}, ` : ''}${size(r.bytes)})`;
    const left = r.skipped > 0 ? `, ${r.skipped.toLocaleString()} left as they were` : '';
    let text = whole || r.files + r.folders > 0 ? `added ${added}${left}; in the guest: ${this.where(path)}` : `nothing was added${left}`;
    if (r.need !== undefined) text = `nothing was added: it needs ${mb(r.need)} MB, and the browser allows this page ${mb(r.free)} MB more`;
    else if (r.stopped === 'full') text = `the browser allows this page no more storage: ${text}`;
    else if (r.stopped === 'cancelled') text = `cancelled: ${text}`;
    if (problems.length > 0) {
      text += `; not added: ${problems[0].path}: ${problems[0].why}${problems.length > 1 ? `, and ${problems.length - 1} more (Files lists them)` : ''}`;
      this.problems = { text: `Not added to ${this.where(path)}`, list: problems };
    }
    this.status(`share: ${text}`, r.stopped === 'full' || problems.length > 0, whole ? 15_000 : 30_000);
    console.info(`share: ${text} in ${Math.round(performance.now() - t0)} ms`);
    return r.files;
  }

  // What the guest gave its files (vCPU 0's worker writes it a second after a change).
  async meta() {
    const top = await this.root();
    return Meta.open(top).catch(() => new Meta(top));
  }

  // The folder's entries, directories first: [{ name, path, kind, link, why, at, size, mtime, handle,
  // file }]. On the host a guest's symbolic link is a file with its target in it, and another name of
  // a hard-linked file an empty one: `kind`, `at` (names from the top), `size`, `handle` and `file` are
  // those of the file or folder it leads to. `link`: the target; `why`: there's nothing to download.
  async list(path) {
    const dir = await this.folder(path);
    const meta = await this.meta();
    const out = [];
    for await (const [name, handle] of dir.entries()) {
      if ((path.length === 0 && hidden(name)) || PART.test(name)) continue;
      out.push(await this.entry(meta, path, name, handle));
    }
    return out.sort((a, b) => (a.kind === b.kind ? a.name.localeCompare(b.name) : a.kind === 'directory' ? -1 : 1));
  }

  async entry(meta, path, name, handle) {
    const own = [...path, name];
    const e = { name, path, kind: handle.kind, at: own, size: null, mtime: null, handle, file: null };
    const p = own.join('/');
    const link = handle.kind === 'file' ? meta.inode(p)?.l : undefined;
    if (link !== undefined) e.link = link;
    if (handle.kind === 'directory') return e;
    if (link !== undefined || meta.resolve(p) !== p) {
      const to = meta.follow(own, this.guestPath);
      if (to.why) return { ...e, why: to.why };
      if (this.others().includes(to.path[0])) return { ...e, why: 'the link leads into another shared folder' };
      try {
        e.handle = await this.handle(to.path);
      } catch {
        return { ...e, why: 'what it leads to is not there' };
      }
      Object.assign(e, { at: to.path, kind: e.handle.kind });
      if (e.kind === 'directory') return e;
    }
    if (meta.kind(e.at.join('/'), 'file') === KIND.special) return { ...e, why: 'a device, FIFO or socket' };
    try {
      e.file = await e.handle.getFile();
      Object.assign(e, { size: e.file.size, mtime: e.file.lastModified });
    } catch {
      // (Gone since, or open in the guest: listed without its size.)
    }
    return e;
  }

  // The file or folder at `path`.
  async handle(path) {
    if (path.length === 0) return this.root();
    const dir = await this.folder(path.slice(0, -1));
    try {
      return await dir.getFileHandle(path.at(-1));
    } catch (e) {
      if (e?.name !== 'TypeMismatchError') throw e;
      return dir.getDirectoryHandle(path.at(-1));
    }
  }

  // The File of an entry of list() as it is now: the guest may have changed the link since.
  async file({ path, name }) {
    const e = await this.entry(await this.meta(), path, name, await this.handle([...path, name]));
    if (e.why) throw new Error(e.why);
    if (e.kind !== 'file') throw new Error('a folder now');
    return e.file ?? e.handle.getFile();
  }

  // Saves the file (an entry of list()) as a download: the browser reads it from the disk as it
  // saves it.
  async download(entry) {
    const file = await this.file(entry);
    this.offer(file, entry.name);
    return file.size;
  }

  offer(blob, name) {
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = name;
    document.body.append(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
  }

  // Saves `names` in the folder at `path`, folders with everything in them, as one tar archive
  // (sharetar.js). Resolves to its bytes, or null. Has to run in a click: the save picker wants one.
  async save(names, path = [], { folder = false } = {}) {
    const top = archiveName(folder ? names[0] : path.at(-1) ?? 'share');
    const name = `${top}.tar`;
    let to = null;
    if (typeof window.showSaveFilePicker === 'function') {
      try {
        to = await window.showSaveFilePicker({ suggestedName: name, types: [{ description: 'tar archive', accept: { 'application/x-tar': ['.tar'] } }] });
      } catch (e) {
        if (e?.name === 'AbortError') return null;
      }
    }
    return this.job(`downloading ${to?.name ?? name}`, async (job) => {
      this.problems = null;
      const r = await this.work({ save: { ...this.place(path), names, top, to } }, {
        signal: job.signal,
        onprogress: ({ listed, bytes, total }) => (listed !== undefined ? job.say(`${listed.toLocaleString()} files and folders found`) :
          job.say(`${mb(bytes)} of ${mb(total)} MB`, total > 0 ? Math.min(100, Math.floor((100 * bytes) / total)) : null)),
      });
      if (r.blob) this.offer(r.blob, name);
      const n = r.problems.length;
      const first = n > 0 ? `; ${r.problems[0].path}: ${r.problems[0].why}${n > 1 ? `, and ${n - 1} more (Files lists them)` : ''}` : '';
      if (n > 0) this.problems = { text: `Missing or changed in ${to?.name ?? name}`, list: r.problems };
      this.status(`share: ${r.blob ? 'downloading' : 'downloaded'} ${to?.name ?? name} (${count(r.files, 'file')}, ${size(r.bytes)})` +
        `${r.special > 0 ? `, without ${r.special.toLocaleString()} device nodes, FIFOs or sockets` : ''}${first}`, n > 0, n > 0 ? 30_000 : 15_000);
      return r.bytes;
    });
  }
}

// Asks about the files of a dropped folder that are there already (`dialog`: console.html's
// #files-ask): 'replace', 'skip' or null.
export function askExisting(dialog, { count: n, files, names, where }) {
  const part = (name) => dialog.querySelector(`[data-ask="${name}"]`);
  part('what').textContent = `${n.toLocaleString()} of the ${count(files, 'file')} ${n === 1 ? 'is' : 'are'} in ${where} already:`;
  part('names').textContent = `${names.join('\n')}${n > names.length ? `\nand ${(n - names.length).toLocaleString()} more` : ''}`;
  dialog.returnValue = '';
  dialog.showModal();
  return new Promise((resolve) => dialog.addEventListener('close', () => resolve(dialog.returnValue || null), { once: true }));
}

// The "Files" panel: the folder at `path` of `files` (`main`, a ShareFiles, or null: no shared directory,
// `why` says why; or another one of `more`, moreshares.js MoreShares), with what's being added and downloaded, "Add
// files" (the `picker` input), "Up", "Refresh", and a download per file and folder and for the selected ones.
export function filesPanel(panel, picker, main, why, more = null) {
  let files = main;
  let path = [];
  let selected = new Set(); // names in `path`
  let listing = 0;
  const element = (tag, className, text = '') => {
    const e = document.createElement(tag);
    if (className) e.className = className;
    e.textContent = text;
    return e;
  };
  const button = (text, title, onclick) => {
    const b = element('button', '', text);
    if (title) b.title = title;
    b.onclick = onclick;
    return b;
  };
  const enter = (to) => {
    path = to;
    selected = new Set();
    show();
  };

  // The folder to show, of the machine's.
  const all = () => [main, ...(more?.list ?? [])];
  const choose = (to) => {
    files = to;
    enter([]);
  };
  const nameOf = (f) => (f === main ? `${main.guestPath} (the first one)` : `${f.guestPath}${f.share.readOnly ? ', read-only' : ''}${f.share.locked ? ', needs your permission' : ''}`);
  const chooser = () => {
    const select = element('select', 'which');
    select.setAttribute('aria-label', 'Shared folder');
    for (const [i, f] of all().entries()) select.add(new Option(nameOf(f), i, false, f === files));
    select.onchange = () => choose(all()[select.value]);
    return select;
  };
  const doing = (what) => what().catch((e) => files.status(`share: ${e.message}`, true, 30_000));

  // What's under way, each with its Cancel, and what the last one couldn't do.
  const jobs = element('div', 'jobs');
  const showJobs = () => {
    jobs.replaceChildren();
    for (const job of all().flatMap((f) => [...f.jobs])) {
      const line = element('div', 'job');
      const bar = element('progress');
      bar.max = 100;
      if (job.percent !== null) bar.value = job.percent;
      line.append(element('span', '', job.text), bar, button('Cancel', 'End it: what is complete stays', job.cancel));
      jobs.append(line);
    }
    for (const f of all().filter((x) => x.problems)) jobs.append(problems(f));
  };
  const problems = (f) => {
    const p = f.problems;
    const box = element('div', 'problems');
    box.append(element('b', '', `${p.text} (${p.list.length.toLocaleString()}):`));
    for (const { path: at, why: reason } of p.list.slice(0, SHOWN)) box.append(element('div', '', `${at}: ${reason}`));
    if (p.list.length > SHOWN) box.append(element('div', '', `and ${(p.list.length - SHOWN).toLocaleString()} more`));
    box.append(button('OK', null, () => {
      f.problems = null;
      showJobs();
    }));
    return box;
  };

  const download = async (entries) => {
    const [e] = entries;
    // (Among several a link stays one, as in any archive; one to the shared folder itself does, too.)
    if (entries.length === 1 && e.kind === 'directory' && e.at.length > 0) {
      await files.save([e.at.at(-1)], e.at.slice(0, -1), { folder: true });
      return;
    }
    if (entries.length > 1 || e.kind === 'directory') {
      await files.save(entries.map((x) => x.name), path);
      return;
    }
    try {
      const bytes = await files.download(e);
      files.status(`share: downloading ${e.name} (${size(bytes)})`, false, 10_000);
    } catch (err) {
      files.status(`share: downloading ${e.name}: ${err.message}`, true, 30_000);
    }
  };

  // The file's name can be dragged out: the URL must be there when the drag starts, so it's of the
  // File taken when the button went down.
  const draggable = (cell, e) => {
    const name = element('span', '', e.name);
    name.draggable = true;
    name.title = 'Drag it out of the page to save it there';
    name.onpointerdown = () => files.file(e).then((f) => (e.file = f), () => (e.file = null));
    name.ondragstart = (event) => {
      if (!e.file) return event.preventDefault();
      const url = URL.createObjectURL(e.file);
      event.dataTransfer.setData('DownloadURL', dragUrl(e.name, url));
      event.dataTransfer.effectAllowed = 'copy';
      name.ondragend = () => setTimeout(() => URL.revokeObjectURL(url), 60_000);
    };
    cell.append(name);
  };

  const table = (entries, tools) => {
    const t = document.createElement('table');
    const some = button('', 'Save the selected files and folders on this device, as one tar archive', () => download(entries.filter((e) => selected.has(e.name))));
    const all = document.createElement('input');
    const boxes = [];
    const picked = () => {
      some.hidden = selected.size === 0;
      some.textContent = `Download selected (${selected.size})`;
      all.checked = selected.size === entries.length;
      all.indeterminate = selected.size > 0 && !all.checked;
    };
    const box = (input, label, onchange) => {
      Object.assign(input, { type: 'checkbox', title: label, onchange });
      input.setAttribute('aria-label', label);
      return input;
    };
    const head = t.insertRow();
    head.insertCell().append(box(all, 'Select all', () => {
      selected = new Set(all.checked ? entries.map((e) => e.name) : []);
      for (const b of boxes) b.checked = all.checked;
      picked();
    }));
    Object.assign(head.insertCell(), { colSpan: 3, textContent: 'All' });
    const drags = canDragOut();
    for (const e of entries) {
      const row = t.insertRow();
      const b = box(document.createElement('input'), `Select ${e.name}`, () => {
        if (b.checked) selected.add(e.name);
        else selected.delete(e.name);
        picked();
      });
      b.checked = selected.has(e.name);
      boxes.push(b);
      row.insertCell().append(b);
      const name = row.insertCell();
      name.className = 'name';
      if (drags && e.file) draggable(name, e);
      else name.append(e.kind === 'directory' && e.link === undefined ? `${e.name}/` : e.name);
      if (e.link !== undefined) name.append(` \u2192 ${e.link}`);
      row.insertCell().textContent = e.kind === 'directory' || e.why ? '' : e.size === null ? '?' : size(e.size);
      const cell = row.insertCell();
      if (e.kind === 'directory') cell.append(button('Open', null, () => enter(e.at)), ' ');
      if (e.why) cell.append(element('span', '', `(${e.why})`));
      else if (e.at.length > 0) cell.append(button('Download', e.kind === 'directory' ? `Save ${e.name} with everything in it on this device, as a tar archive` : `Save ${e.name} on this device`, () => download([e])));
    }
    picked();
    tools.append(' ', some);
    return t;
  };

  const show = async () => {
    if (panel.hidden) return;
    if (!files) {
      panel.replaceChildren(element('div', 'head', why));
      return;
    }
    const mine = ++listing;
    const { share } = files;
    const parts = [element('div', 'head', `Shared folder ${files === main || share.kind === 'opfs' ? share.name : share.label}${path.map((n) => `/${n}`).join('')}: ${files.where(path)} in the guest${share.readOnly ? ', which can only read it' : ''}`)];
    if (more) {
      const folders = element('div', 'tools');
      if (more.list.length > 0) folders.append(chooser(), ' ');
      const add = button('Add folder', more.off || 'Share one more folder with this machine', () => doing(() => more.add()));
      add.disabled = !!more.off;
      folders.append(add);
      if (files !== main) folders.append(' ', button('Remove folder', 'Take it away from the guest: the folder and its files stay', () => doing(() => more.remove(files))));
      parts.push(folders);
    }
    const tools = element('div', 'tools');
    if (share.locked) {
      parts.push(element('div', '', share.lost ? 'This browser doesn\'t have this folder any more: remove it, and add it again.' :
        `The browser wants your permission again for the folder "${share.label}" on this device. Until then the guest can't open anything in it.`));
      if (!share.lost) tools.append(button('Allow again', null, () => doing(() => more.allow(files))), ' ');
      tools.append(button('Close', null, () => (panel.hidden = true)));
      showJobs();
      panel.replaceChildren(...parts, tools, jobs);
      return;
    }
    if (!files.readOnly) {
      tools.append(button('Add files', 'Put files from this device into this folder (or drop files and folders on the page)', () => picker.click()), ' ');
    }
    if (path.length > 0) tools.append(button('Up', 'The folder above', () => enter(path.slice(0, -1))), ' ');
    tools.append(button('Refresh', 'List the folder again', show), ' ', button('Close', null, () => {
      panel.hidden = true;
    }));
    parts.push(tools, jobs);
    showJobs();
    if (!panel.contains(jobs)) panel.replaceChildren(...parts);
    let entries;
    try {
      entries = await files.list(path);
    } catch (e) {
      parts.push(`can't list it: ${e.message}`);
    }
    if (mine !== listing) return; // (listed again meanwhile)
    if (entries?.length === 0) {
      parts.push(element('div', '', files.readOnly ? 'empty' :
        `empty: drop files and folders on the page or "Add files"; to download a guest's file here, copy it into ${files.guestPath}`));
    } else if (entries) {
      selected = new Set(entries.map((e) => e.name).filter((n) => selected.has(n)));
      parts.push(table(entries, tools));
    }
    panel.replaceChildren(...parts);
  };
  if (main) {
    const listen = () => {
      for (const f of all()) Object.assign(f, { onchange: () => f === files && show(), onjobs: showJobs });
    };
    listen();
    if (more) {
      // (`added`: it is shown next. One that is gone isn't shown any more.)
      more.onchange = (added) => {
        listen();
        if (added && !panel.hidden) choose(added);
        else if (!all().includes(files)) choose(main);
        else show();
      };
    }
    picker.onchange = () => {
      const picked = [...picker.files];
      picker.value = '';
      if (picked.length > 0) files.add(picked, path);
    };
  }
  // `target()`: where a drop goes.
  return { show, target: () => (panel.hidden ? main : files), toggle: () => {
    panel.hidden = !panel.hidden;
    show();
  }, open: () => {
    panel.hidden = false;
    show();
  } };
}
