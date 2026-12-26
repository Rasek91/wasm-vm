// The console's side of a machine's further shared folders (shares.js): which ones the next start gets,
// and those the visitor adds, removes and allows again in "Files", at once also while the machine runs
// (vCPU 0's worker does it, share.js ShareHost.add and remove).
import { accessMode } from './share.js';
import { ShareFiles } from './sharefiles.js';
import { askShare } from './sharelist.js';
import { addShare, readyShares, removeShare, shareProblem, sharesOf, whichFolder } from './shares.js';

const names = (list) => list.map((s) => `"${s.name}"`).join(', ');

export class MoreShares {
  // `vm`: the machine's record, `main`: its first shared folder (a ShareFiles) or null, `off`: why it has no others,
  // or ''; `running()`: whether there are workers to tell, `busy()`: why nothing can be changed now, or '';
  // `post(message)`: to vCPU 0's worker; `status`, `log(level, text)`, `ask` (ShareFiles').
  constructor({ vm, main, off, running, busy, post, status, log, ask }) {
    Object.assign(this, { vm, main, off, running, busy, post, status, log, ask });
    this.list = []; // [ShareFiles], each with its share (shares.js readyShares) as `share`
    this.waiting = new Map(); // what the worker was asked: id -> { resolve, reject }
    this.last = 0;
    this.changing = Promise.resolve();
    this.onchange = () => {}; // `list`
    if (main) main.others = () => this.list.map((f) => f.share.name);
  }

  // Before the first start.
  async load() {
    if (this.off) {
      const left = sharesOf(this.vm);
      if (left.length > 0) this.log('warn', `without the machine's other shared folders ${names(left)}: ${this.off}`);
      return;
    }
    const { shares, left } = await readyShares(this.vm, this.main.share);
    this.list = shares.map((s) => this.files(s));
    for (const { name, why } of left) this.missing(name, why);
    const locked = shares.filter((s) => s.locked);
    if (locked.length > 0) this.log('warn', `the browser wants your permission again for the shared folder${locked.length > 1 ? 's' : ''} ${names(locked)}: "Files", "Allow again". Until then the guest can't open anything there`);
  }

  missing(name, why) {
    this.log('warn', `without the shared folder "${name}": ${why}`);
  }

  files(share) {
    return new ShareFiles(share, { status: this.status, ask: this.ask, guestPath: `${this.main.guestPath}/${share.name}`,
      readOnly: share.kind === 'pick' && share.readOnly ? 'it is shared read-only, and the browser lets the page read it only' : false });
  }

  // What the worker gets of them, at a start or for `add`.
  forWorker(list = this.list) {
    return list.map(({ share: { name, id, kind, dir, handle, readOnly, locked = false } }) => ({ name, id, kind, dir, handle, readOnly, locked }));
  }

  // For a snapshot's meta.json: which folders its guest has under which names, null for a machine that
  // isn't to have any.
  about() {
    return this.off ? null : this.list.map(({ share: { name, id, readOnly } }) => ({ name, id, ro: readOnly }));
  }

  // Tells the worker, if there is one: resolves once the guest has it (or the machine stopped: the next start
  // gets `list`).
  tell(change) {
    if (!this.running()) return Promise.resolve();
    const id = ++this.last;
    return new Promise((resolve, reject) => {
      this.waiting.set(id, { resolve, reject });
      this.post({ type: 'share', id, ...change });
    });
  }

  // The worker's answer.
  done({ id, error }) {
    const w = this.waiting.get(id);
    this.waiting.delete(id);
    if (error) w?.reject(new Error(error));
    else w?.resolve();
  }

  halted() {
    for (const { resolve } of this.waiting.values()) resolve();
    this.waiting.clear();
  }

  // The worker couldn't share these ([{ name, why }]).
  failed(problems) {
    for (const { name, why } of problems) this.missing(name, why);
    this.list = this.list.filter((f) => !problems.some((p) => p.name === f.share.name));
    this.onchange();
  }

  // The machine was resumed: `changed` (ShareHost.resumed) are the folders its guest had, and has no more.
  resumed(changed) {
    if (changed.length === 0) return;
    const text = `the guest had other shared folders when the snapshot was taken: ${changed.map((c) => `"${c.name}" ${c.other ? 'is another folder now' : 'isn\'t shared any more'}`).join(', ')}. ` +
      `What it had open there gives errors${changed.some((c) => c.other) ? ', and it finds the other folder once its programs have let go of the one before' : ''}`;
    this.log('warn', text);
    this.status(`share: ${text}`, true, 30_000);
  }

  // One change after another, none while a snapshot is taken (which waits for `changing`).
  change(run) {
    const p = this.changing.then(() => {
      const why = this.off || this.busy();
      if (why) throw new Error(why);
      return run();
    });
    this.changing = p.catch(() => {});
    return p;
  }

  // "Add folder".
  add() {
    return askShare({ guestPath: this.main.guestPath, from: this.vm.owner ?? '', others: () => [{ ...this.main.share, first: true }, ...this.list.map((f) => f.share)],
      act: (share) => this.change(() => this.addNow(share)) });
  }

  async addNow(share) {
    // (Another tab's dialog, or another click, may have added one since.)
    const why = await shareProblem(share, [{ ...this.main.share, first: true }, ...this.list.map((f) => f.share)]);
    if (why) throw new Error(why);
    if (await this.main.has(share.name)) throw new Error(`the first shared folder has a file or folder named ${share.name}: take another name`);
    this.vm = await addShare(this.vm.id, share);
    const files = this.files(share);
    // (In the list first: a machine that restarts meanwhile gets it from there.)
    this.list = [...this.list, files];
    try {
      await this.tell({ add: this.forWorker([files])[0] });
    } catch (e) {
      this.list = this.list.filter((f) => f !== files);
      this.vm = await removeShare(this.vm.id, share.name);
      throw e;
    }
    this.log('info', `shared ${whichFolder(share)}${share.readOnly ? ' read-only' : ''}: ${files.guestPath} in the guest`);
    this.status(`share: in the guest: ${files.guestPath}`, false, 15_000);
    this.onchange(files);
  }

  // "Remove folder".
  remove(files) {
    return this.change(async () => {
      const { share } = files;
      if (!this.list.includes(files)) return;
      for (const job of files.jobs) job.cancel();
      this.vm = await removeShare(this.vm.id, share.name);
      this.list = this.list.filter((f) => f !== files);
      await this.tell({ remove: share.name });
      this.log('info', `${whichFolder(share)} isn't shared any more (${files.guestPath} in the guest); its files stay`);
      this.status(`share: ${files.guestPath} is gone from the guest; the folder and its files stay`, false, 15_000);
      this.onchange();
    });
  }

  // "Allow again", in its click: the browser asks.
  async allow(files) {
    const { share } = files;
    if ((await share.handle.requestPermission(accessMode(share.readOnly))) !== 'granted') throw new Error('the browser didn\'t allow it');
    await this.change(async () => {
      if (!share.locked || !this.list.includes(files)) return;
      share.locked = false;
      try {
        await this.tell({ add: this.forWorker([files])[0] });
      } catch (e) {
        share.locked = true;
        throw e;
      }
      this.log('info', `the guest has the shared folder "${share.name}" again`);
      this.onchange(files);
    });
  }
}
