// The shared directory's files from the page: files dropped on the page or picked with "Add
// files" go into it (sharefiles-worker.js writes them, piece by piece), and the "Files" panel lists
// it, with a download for each file. The demo images mount the share at /root/share
// (build/demo-image.sh), so a file added here is there in the guest, and a file the guest puts there
// can be downloaded here.
//
// The page reads and writes the directory itself, next to vCPU 0's worker serving it to the guest
// (share.js): a file the guest has open can't be replaced (OPFS: the worker's sync access handle),
// that's reported as busy. Files go into the folder the panel shows (the top one for a drop);
// directories are listed to open, not downloaded (tar them in the guest).
import { guestDirectory } from './opfs.js';
import { hidden } from './sharemeta.js';

const MAX_NAME = 255; // bytes (share.js)
const PART = /^\..+\.part$/; // a file being added (sharefiles-worker.js)

const mb = (n) => (n / 1e6).toFixed(n < 1e7 ? 2 : 1);
const size = (n) => (n < 1e3 ? `${n} B` : n < 1e6 ? `${(n / 1e3).toFixed(1)} kB` : `${mb(n)} MB`);

export class ShareFiles {
  // `share`: shareOptions' (with `handle` for pick); `status(text, error, ms)`: the page's status
  // line; `readOnly`: files are only downloaded (check mode: the guest's files must be those of
  // the recording).
  constructor(share, { status, readOnly = false, guestPath = '/root/share' }) {
    Object.assign(this, { share, status, readOnly, guestPath });
    this.queue = Promise.resolve();
    this.onchange = () => {};
  }

  async root() {
    return this.share.handle ?? (await guestDirectory(this.share.dir));
  }

  async folder(path) {
    let dir = await this.root();
    for (const name of path) dir = await dir.getDirectoryHandle(name);
    return dir;
  }

  // Adds `files` (File objects) to the folder at `path` (names under the share), one after
  // another; resolves to how many were added.
  add(files, path = []) {
    const list = [...files];
    const run = async () => {
      let added = 0;
      for (const [k, file] of list.entries()) {
        const what = `${list.length > 1 ? `${k + 1}/${list.length} ` : ''}${file.name}`;
        try {
          await this.addOne(file, path, what);
          added++;
        } catch (e) {
          this.status(`share: adding ${what}: ${e.message}`, true, 30_000);
        }
        this.onchange();
      }
      if (added > 0) {
        const where = `${this.guestPath}${path.map((n) => `/${n}`).join('')}`;
        const names = list.length === 1 ? list[0].name : `${added} files`;
        this.status(`share: added ${names} (${size(list.reduce((s, f) => s + f.size, 0))}); in the guest: ${where}`, false, 15_000);
      }
      return added;
    };
    const p = this.queue.then(run);
    this.queue = p.catch(() => {});
    return p;
  }

  async addOne(file, path, what) {
    if (this.readOnly) throw new Error('not in check mode (the guest\'s files must be the recording\'s)');
    const name = file.name;
    if (!name || name === '.' || name === '..' || name.includes('/') || new TextEncoder().encode(name).length > MAX_NAME) {
      throw new Error('not a name the guest can have');
    }
    if (path.length === 0 && hidden(name)) throw new Error('the shared folder keeps its own file by that name');
    const t0 = performance.now();
    const root = this.share.handle ?? null;
    const worker = new Worker(new URL('./sharefiles-worker.js', import.meta.url), { type: 'module' });
    try {
      await new Promise((resolve, reject) => {
        worker.onmessage = ({ data }) => {
          if (data.progress !== undefined) {
            this.status(`share: adding ${what}: ${mb(data.progress)} of ${mb(file.size)} MB`);
          } else if (data.error !== undefined) {
            reject(new Error(data.busy ? 'the guest has a file by that name open, try again once it\'s closed' :
              data.name === 'QuotaExceededError' ? 'the browser allows this page no more storage' : data.error));
          } else {
            resolve();
          }
        };
        worker.onerror = (e) => reject(new Error(e.message || 'the worker failed'));
        worker.postMessage({ root, opfs: root ? null : this.share.dir, path, name, file });
      });
    } finally {
      worker.terminate();
    }
    console.info(`share: added ${name} (${file.size} bytes) in ${Math.round(performance.now() - t0)} ms`);
  }

  // The folder's entries: [{ name, kind, size, mtime, handle }], directories first.
  async list(path) {
    const dir = await this.folder(path);
    const out = [];
    for await (const [name, handle] of dir.entries()) {
      if ((path.length === 0 && hidden(name)) || PART.test(name)) continue;
      if (handle.kind === 'directory') {
        out.push({ name, kind: 'directory', handle });
        continue;
      }
      try {
        const f = await handle.getFile();
        out.push({ name, kind: 'file', size: f.size, mtime: f.lastModified, handle });
      } catch {
        // (Gone since, or open in the guest: listed without its size.)
        out.push({ name, kind: 'file', size: null, mtime: null, handle });
      }
    }
    return out.sort((a, b) => (a.kind === b.kind ? a.name.localeCompare(b.name) : a.kind === 'directory' ? -1 : 1));
  }

  // Saves the file (an entry of list()) as a download: the browser reads it from the disk as it
  // saves it.
  async download(entry) {
    const file = await entry.handle.getFile();
    const a = document.createElement('a');
    a.href = URL.createObjectURL(file);
    a.download = entry.name;
    document.body.append(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
    return file.size;
  }
}

// The "Files" panel: the folder at `path` of `files` (a ShareFiles, or null: no shared directory,
// `why` says why), with "Add files" (the `picker` input), "Up", "Refresh" and a download per file.
export function filesPanel(panel, picker, files, why) {
  let path = [];
  const button = (text, title, onclick) => {
    const b = document.createElement('button');
    b.textContent = text;
    if (title) b.title = title;
    b.onclick = onclick;
    return b;
  };
  const show = async () => {
    if (panel.hidden) return;
    panel.replaceChildren();
    const head = document.createElement('div');
    head.className = 'head';
    panel.append(head);
    if (!files) {
      head.textContent = why;
      return;
    }
    const where = `${files.guestPath}${path.map((n) => `/${n}`).join('')}`;
    head.append(`Shared folder ${files.share.name}${path.map((n) => `/${n}`).join('')}: ${where} in the guest`);
    const tools = document.createElement('div');
    tools.className = 'tools';
    if (!files.readOnly) {
      tools.append(button('Add files', 'Put files from this device into this folder (or drop them on the page)', () => picker.click()), ' ');
    }
    if (path.length > 0) {
      tools.append(button('Up', 'The folder above', () => {
        path = path.slice(0, -1);
        show();
      }), ' ');
    }
    tools.append(button('Refresh', 'List the folder again', show), ' ', button('Close', null, () => {
      panel.hidden = true;
    }));
    panel.append(tools);
    let entries;
    try {
      entries = await files.list(path);
    } catch (e) {
      panel.append(`can't list it: ${e.message}`);
      return;
    }
    if (entries.length === 0) {
      const empty = document.createElement('div');
      empty.textContent = files.readOnly ? 'empty' :
        `empty: drop files on the page or "Add files"; to download a guest's file here, copy it into ${files.guestPath}`;
      panel.append(empty);
      return;
    }
    const table = document.createElement('table');
    for (const e of entries) {
      const row = table.insertRow();
      row.insertCell().textContent = e.kind === 'directory' ? `${e.name}/` : e.name;
      row.insertCell().textContent = e.kind === 'directory' ? '' : e.size === null ? '?' : size(e.size);
      const cell = row.insertCell();
      if (e.kind === 'directory') {
        cell.append(button('Open', null, () => {
          path = [...path, e.name];
          show();
        }));
      } else {
        cell.append(button('Download', `Save ${e.name} on this device`, async () => {
          try {
            const bytes = await files.download(e);
            files.status(`share: downloading ${e.name} (${size(bytes)})`, false, 10_000);
          } catch (err) {
            files.status(`share: downloading ${e.name}: ${err.message}`, true, 30_000);
          }
        }));
      }
    }
    panel.append(table);
  };
  if (files) {
    files.onchange = show;
    picker.onchange = () => {
      const picked = [...picker.files];
      picker.value = '';
      if (picked.length > 0) files.add(picked, path);
    };
  }
  return { show, toggle: () => {
    panel.hidden = !panel.hidden;
    show();
  } };
}
