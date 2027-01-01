// The machine's CD drives in the console ("CD/DVD"): its CD and DVD images (vms.js cdDisk) inserted, changed and
// ejected, at once also while it runs. vCPU 0's worker does it (worker.js changeCd) and says when the guest
// ejected one itself, which takes it out of the machine too: an installer that ends so starts its system from
// the disk. The machine's record follows (vmdisks.js setCds), so its next start has what was in it last.
import { DiskFile, FILE_CHUNK, canKeep, fileDisk, keepCd } from './diskfile.js';
import { shown } from './trust.js';
import { setCds } from './vmdisks.js';
import { MAX_DISKS, cdDisk, cdFor, cdId } from './vms.js';

const el = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};

// A CD that the guest doesn't let go of.
class LockedError extends Error {}

export class CdDrives {
  // `image`: main.js's, whose `disks` have the CDs that are in the machine (vms.js cdFor), as its next start gets
  // them; `vm`: the machine's record; `from`: the other site its image is from, or ''; `running()`: whether there are
  // workers to tell, `busy()`: why nothing can be changed now, or ''; `post(message)`: to vCPU 0's worker;
  // `log(level, text)`; `changed()`: `image.disks` did.
  constructor({ image, vm, from, running, busy, post, log, changed }) {
    Object.assign(this, { image, vm, from, running, busy, post, log, changed });
    this.drives = 0; // of the machine as it runs
    this.waiting = new Map(); // what the worker was asked: id -> { resolve, reject }
    this.last = 0;
    this.changing = Promise.resolve();
    this.dialog = null;
  }

  // The CD in drive `n`, or none.
  inside(n) {
    return this.image.disks.find((d) => d.readOnly && d.drive === n);
  }

  // How many there are to show: a machine without any gets its first one with a CD.
  get count() {
    return Math.max(1, this.drives, this.vm?.drives ?? 0, ...this.image.disks.filter((d) => d.readOnly).map((d) => d.drive + 1));
  }

  // Tells the worker, if the machine runs and has that drive: resolves once it's done (or the machine stopped: the
  // next start gets it).
  tell(change) {
    if (!this.running() || !(change.drive < this.drives)) return Promise.resolve('done');
    const id = ++this.last;
    return new Promise((resolve, reject) => {
      this.waiting.set(id, { resolve, reject });
      this.post({ type: 'cd', id, ...change });
    });
  }

  // The worker's answer.
  done({ id, result, error }) {
    const w = this.waiting.get(id);
    this.waiting.delete(id);
    if (error) w?.reject(new Error(error));
    else w?.resolve(result);
  }

  halted() {
    for (const { resolve } of this.waiting.values()) resolve('done');
    this.waiting.clear();
    this.drives = 0;
    this.draw();
  }

  // The worker is ready: the machine has `drives` drives.
  started(drives) {
    this.drives = drives;
    this.draw();
  }

  // One change after another. `d` (cdFor's) goes into drive `n`, or nothing. Throws LockedError if the guest uses the
  // one there now, unless with `force`.
  change(n, d, force = false) {
    const p = this.changing.then(async () => {
      const why = this.busy();
      if (why) throw new Error(why);
      const now = this.inside(n);
      if (d && this.image.disks.some((x) => x.id === d.id)) throw new Error('it\'s in the machine already');
      if (d && !now && this.image.disks.length >= MAX_DISKS) throw new Error(`a machine has at most ${MAX_DISKS} disks and CDs: eject one first`);
      if ((await this.tell({ drive: n, insert: d, force })) === 'locked') throw new LockedError(`the guest uses ${shown(now.name)}, and was asked to let go of it`);
      await this.keep((disks) => [...disks.filter((x) => x !== now && x.id !== now?.id), ...(d ? [d] : [])]);
      this.log('info', d ? `inserted ${shown(d.name)}: ${this.running() && n < this.drives ? `/dev/sr${n} in the guest` : 'the machine\'s next start has it'}` : `ejected ${shown(now?.name ?? '')}`);
    });
    this.changing = p.catch(() => {});
    return p;
  }

  // The guest ejected the CD image `id`.
  ejected(id) {
    const p = this.changing.then(async () => {
      const now = this.image.disks.find((d) => d.id === id);
      if (!now) return;
      if (this.dialog?.force?.n === now.drive) {
        this.dialog.force = null;
        this.dialog.problem.hidden = true;
      }
      await this.keep((disks) => disks.filter((d) => d !== now));
      this.log('info', `the guest ejected ${shown(now.name)}: it isn't in the machine any more`);
    });
    this.changing = p.catch((e) => console.warn(`cd: ${e.message}`));
  }

  // The machine's disks are `f(image.disks)` from now on, its record too.
  async keep(f) {
    const disks = f(this.image.disks);
    const cds = disks.filter((d) => d.readOnly).sort((a, b) => a.drive - b.drive);
    this.image.disks = [...disks.filter((d) => !d.readOnly), ...cds];
    if (this.vm && !this.vm.unsaved) this.vm = await setCds(this.vm.id, cds.map((d) => ({ base: { file: d.of, id: d.id, size: d.size }, drive: d.drive })));
    this.changed();
    this.draw();
  }

  // The file `file` (a File; `handle`: its FileSystemFileHandle, if the browser gave one, else it's copied into
  // the browser) into drive `n`. `say(share)`: how far the copy is.
  async insert(n, file, handle, { force = false, say = () => {}, signal } = {}) {
    const reader = new DiskFile(file);
    let opened;
    try {
      opened = await reader.opened;
    } finally {
      reader.close();
    }
    if (!opened.cd) throw new Error(`${shown(file.name)} isn't a CD or DVD image: there's no ISO 9660 or UDF filesystem in it`);
    const id = await cdId(file);
    await keepCd(file, id, handle, { say, signal });
    const base = { file: { name: file.name, size: file.size, lastModified: file.lastModified, ...(handle ? {} : { copy: true }) }, id, size: opened.size };
    const d = cdFor(cdDisk(this.vm?.id ?? '', base, n), n, await fileDisk({ base, chunkSize: FILE_CHUNK }, handle ? file : null));
    return this.change(n, d, force);
  }

  // The dialog.
  open() {
    if (this.dialog) return;
    const list = el('ul', { className: 'disks' });
    const say = el('p', { role: 'status' });
    const problem = el('p', { className: 'share-problem', role: 'alert', hidden: true });
    const close = el('button', { type: 'button', className: 'btn primary', textContent: 'Close', onclick: () => dialog.close() });
    const note = el('p', {});
    const input = el('input', { type: 'file', accept: '.iso,.udf,.img', hidden: true });
    const dialog = el('dialog', { className: 'sheet share-dialog' }, el('div', { className: 'body' }, el('h2', { id: 'cd-title', textContent: 'CD/DVD' }),
      list, note, say, problem, el('div', { className: 'share-row share-actions' }, close), input));
    dialog.id = 'cd-dialog';
    dialog.setAttribute('aria-labelledby', 'cd-title');
    const stop = new AbortController();
    dialog.onclose = () => {
      stop.abort(new Error('stopped'));
      dialog.remove();
      this.dialog = null;
    };
    this.dialog = { list, note, say, problem, input, busy: false, force: null, signal: stop.signal };
    document.body.append(dialog);
    this.draw();
    dialog.showModal();
  }

  // Runs `f(force)`, a change of drive `n`: once more, by force, if the visitor wants that (`verb`) from a guest
  // that still uses its CD.
  async run(n, verb, f, force = false) {
    const d = this.dialog;
    d.busy = true;
    d.force = null;
    d.problem.hidden = true;
    this.draw();
    try {
      await f(force);
    } catch (e) {
      if (e instanceof LockedError) d.force = { n, verb, f };
      d.problem.textContent = `${e.message[0].toUpperCase()}${e.message.slice(1)}.${e instanceof LockedError ? ` If it doesn't, run "umount /dev/sr${n}" there, or take it out with "${verb} anyway": what reads from it then gets errors.` : ''}`;
      d.problem.hidden = false;
    } finally {
      d.busy = false;
      d.say.textContent = '';
      this.draw();
    }
  }

  async choose(n, verb) {
    const d = this.dialog;
    let handle = null;
    let file;
    if (canKeep()) {
      [handle] = await showOpenFilePicker({ id: 'wasm-vm-disk' }).catch((e) => {
        if (e.name !== 'AbortError') throw e;
        return [];
      });
      file = await handle?.getFile();
    } else {
      d.input.value = '';
      file = await new Promise((resolve) => {
        d.input.onchange = () => resolve(d.input.files[0]);
        d.input.oncancel = () => resolve(null);
        d.input.click();
      });
    }
    if (!file) return;
    await this.run(n, verb, (force) => this.insert(n, file, handle, { force, signal: d.signal, say: (share) => {
      d.say.textContent = `Copying ${shown(file.name)} into the browser: ${Math.floor(100 * share)}%`;
    } }));
  }

  // Shows the drives as they are in the dialog, if it's open.
  draw() {
    const d = this.dialog;
    if (!d) return;
    const button = (text, label, f) => {
      const b = el('button', { type: 'button', className: 'btn', textContent: text, disabled: d.busy, onclick: f });
      b.setAttribute('aria-label', label);
      return b;
    };
    const runs = this.running();
    d.list.replaceChildren(...Array.from({ length: this.count }, (_, n) => {
      const now = this.inside(n);
      const name = now && shown(now.name);
      const forced = d.force?.n === n && now ? d.force : null;
      const verb = now ? 'Change' : 'Insert';
      return el('li', {}, el('span', {}, el('b', { textContent: name ?? 'Empty', dir: 'auto' }), el('small', { textContent: `CD drive ${n + 1}, /dev/sr${n}` })),
        ...(forced ? [button(`${forced.verb} anyway`, `${forced.verb} anyway`, () => this.run(n, forced.verb, forced.f, true))] : []),
        ...(now ? [button('Eject', `Eject ${name}`, () => this.run(n, 'Eject', (force) => this.change(n, null, force)))] : []),
        button(verb, now ? `Change ${name}` : `Insert a CD/DVD image into drive ${n + 1}`, () => this.choose(n, verb).catch((e) => console.warn(`cd: ${e.message}`))));
    }));
    d.note.textContent = `${runs && this.drives === 0 ? 'The machine started without a CD drive: a change counts from its next start.' :
      'An .iso file of yours, read-only for the guest: "mount /dev/sr0 /mnt" shows what\'s on it.'}${this.from ? ` This machine's image is from another site, ${shown(this.from)}, and gets to read all of it.` : ''}`;
  }
}
