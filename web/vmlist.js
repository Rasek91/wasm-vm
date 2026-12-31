// The start page's list of the VMs in this browser (landing.js, vms.js): a card each, with its name,
// what it's doing (from the locks its tab holds and its snapshots: vms.js vmState), its image and
// whose that is, how much of the browser's storage it takes and when it last ran; Start (Resume, if
// it's suspended), "Resume where you left off" if its tab closed while it was hidden (from the automatic
// snapshot of then), Settings, Snapshots (snaplist.js: a dialog with them, which takes one of the disk of a
// VM that is off), Clone (clone.js), Export (export.js), Rename and Delete, which says what goes, and which a VM
// that is open in a tab refuses, as it does a clone or an export of its disk as it is. The list follows what other
// tabs do.
//
// Names and URLs can come from a link: they're only ever text (textContent).
import { pauseText } from './autosnap.js';
import { cloneVm, cloneable } from './clone.js';
import { exportDisk, exportVm, quiet } from './export.js';
import { errorCode } from './opfs.js';
import { picksFile, saveStream } from './save.js';
import { imageOfVm, settingsOfVm, sharesSettings } from './settings.js';
import { forgetFolders, sharesOf } from './shares.js';
import { nextName, titleOf } from './snapinfo.js';
import { schedulePicker, showSnapshotList } from './snaplist.js';
import { copyBudget, labelSnapshot, otherCds, removeSnapshot } from './snapshot.js';
import { nameText } from './text.js';
import { ociRepository, ownerOf, shown } from './trust.js';
import { fileOfVm, fitsDisks, freeName, heldLocks, leftOffAs, listVms, removeVm, snapshotsOf, updateVm, pathOfVm, usageOf, vmSnapshots, vmState } from './vms.js';

const POLL_MS = 2000;
const STATES = {
  running: ['ok', 'Running in another tab'],
  open: ['ok', 'Open in another tab, not running'],
  suspended: ['warn', 'Suspended'],
  off: ['', 'Off'],
};
const byId = (id) => document.getElementById(id);
const el = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};

export const sizeText = (n) => (n >= 1e9 ? `${(n / 1e9).toFixed(1)} GB` : n >= 1e5 ? `${(n / 1e6).toFixed(1)} MB` : `${Math.ceil(n / 1e3)} KB`);
const count = (n, what) => `${n} ${what}${n === 1 ? '' : 's'}`;
export function agoText(at, now = Date.now()) {
  const ago = Math.max(0, now - at);
  return ago < 60_000 ? 'just now' : ago < 3600_000 ? `${Math.round(ago / 60_000)} min ago` : ago < 86400_000 ? `${Math.round(ago / 3600_000)} h ago` :
    new Date(at).toLocaleDateString();
}

// A disk file's VM's image (vms.js `base.file`) in words.
export const fileText = ({ name, copy }) => `${shown(name)}, ${copy ? 'copied into this browser' : 'a file on this device'}`;

// The name to show for a VM (or a snapshot of one that has none).
export const vmName = (vm) => nameText(vm.name) || 'No name';

// A question in the page's dialog (index.html #ask): `title`, `lines` of text, a name to change
// (`name`), `more` elements under it, the button `ok` (`danger`: a red one, and Enter is Cancel; `now`: as if it was
// clicked already); without `ok` only a message. `act(name, { say, signal })` runs on it, `say(text)` shows how far it is, and Cancel
// aborts `signal`, if it's `stoppable`; what it throws is shown, and the dialog stays, as it does if it gives
// false. Returns whether it ran.
export function ask({ title, lines = [], name = null, more = [], ok = null, danger = false, now = false, stoppable = false, act = async () => {} }) {
  const dialog = byId('ask');
  const okButton = byId('ask-ok');
  const cancel = byId('ask-cancel');
  const input = byId('ask-name');
  const problem = byId('ask-problem');
  const progress = byId('ask-progress');
  byId('ask-title').textContent = title;
  byId('ask-text').replaceChildren(...lines.map((text) => el('p', { textContent: text })));
  byId('ask-name-box').hidden = name === null;
  input.value = name ?? '';
  byId('ask-more').replaceChildren(...more);
  progress.textContent = '';
  problem.hidden = true;
  okButton.hidden = !ok;
  okButton.textContent = ok ?? '';
  okButton.className = `btn ${danger ? 'danger' : 'primary'}`;
  cancel.textContent = ok ? 'Cancel' : 'Close';
  let done = false;
  let running = null; // (an AbortController)
  const busy = (on) => {
    running = on ? new AbortController() : null;
    okButton.disabled = on;
    cancel.disabled = on && !stoppable;
    for (const field of dialog.querySelectorAll('input, select')) field.disabled = on;
    if (!on) progress.textContent = '';
  };
  busy(false);
  cancel.onclick = () => (running ? running.abort() : dialog.close());
  dialog.oncancel = (e) => {
    if (!running) return;
    e.preventDefault();
    if (stoppable) running.abort();
  };
  dialog.querySelector('form').onsubmit = async (e) => {
    e.preventDefault();
    if (!ok || okButton.disabled) return;
    busy(true);
    problem.hidden = true;
    const { signal } = running;
    try {
      if ((await act(input.value, { say: (text) => (progress.textContent = text), signal })) === false) {
        busy(false);
        return;
      }
      done = true;
      dialog.close();
    } catch (err) {
      if (signal.aborted) {
        dialog.close();
        return;
      }
      problem.textContent = err.message;
      problem.hidden = false;
      busy(false);
      cancel.focus();
    }
  };
  return new Promise((resolve) => {
    dialog.onclose = () => resolve(done);
    dialog.showModal();
    if (now) dialog.querySelector('form').requestSubmit(okButton);
    if (name === null) {
      cancel.focus();
    } else {
      input.focus();
      input.select();
    }
  });
}

// The list in `box` (a <ul>). `imageName(url)`: a site's image in words; `stale(vm)`: whether the image
// at the VM's URL has another disk now; `start(vm, snapshot)` (null: as the VM starts by itself), `settings(vm)`: its buttons;
// `resume(vm, snapshot)` and `restore(vm, snapshot)`: go on from a snapshot, or boot with its disk alone;
// `take(vm, about)`: a snapshot of the disk of a VM that is off (its meta.json; `about`: its name); `disksOf(vm, ask)`: what
// an export reads its disks from (vms.js vmDisks'), `ask` as diskfile.js askFile's; all of them may throw;
// `changed(vms)`: runs when the list is new; `removed(vm, vms)`: after a VM is deleted.
// Returns { refresh() (reads the VMs again, returns them), state(id) }.
export function vmList(box, { imageName, stale, start, resume, restore, take, disksOf, settings, changed, removed }) {
  const cards = new Map(); // id -> { li, show(view) }
  let last = 0;
  let latest = null;
  let drawn = '';
  let states = new Map();
  let locks = '';
  let vms = [];

  // What a card shows of `vm`.
  const viewOf = async (vm, held) => {
    const used = await usageOf(vm, vms).catch(() => null);
    const snapshots = used?.snapshots ?? [];
    const state = vmState(vm, held, snapshots);
    const file = fileOfVm(vm);
    const url = imageOfVm(vm);
    const { oci } = vm.image?.oci ?? {};
    const from = !vm.image ? '' : vm.owner || ownerOf([url]);
    const cd = vm.disks.find((d) => d.readOnly);
    const bytes = used ? used.writes + used.copies + used.snapshotBytes : 0;
    const facts = [
      used && (bytes > 0 ? `${sizeText(bytes)} in this browser` : 'nothing written yet'),
      snapshots.length ? count(snapshots.length, 'snapshot') : null,
      // (A page from before there were VMs didn't keep it.)
      vm.lastRun ? `last run ${agoText(vm.lastRun)}` : vm.default ? null : 'not run yet',
    ].filter((x) => x);
    return { vm, state, name: vmName(vm), facts: facts.join(' · '), stale: stale(vm), leftOff: state === 'off' ? leftOffAs(vm, snapshots) : null,
      image: file ? fileText(file) : !vm.image ? (cd ? `${shown(cd.base.file.name)} (a CD/DVD image) and its own disk` : 'Its own disk, no image') : oci ? `OCI image ${shown(oci)}` : imageName(url),
      from: oci ? `from ${shown(ociRepository(oci) || 'this site\'s registry')}${from ? `, started by an image from ${shown(from)}` : ''}` : from ? `from ${shown(from)}, not this site` : '' };
  };

  const card = (id) => {
    const now = () => cards.get(id).view;
    const name = el('h3', { dir: 'auto' });
    const state = el('span', { className: 'pill' });
    const image = el('div', { className: 'vm-image muted' });
    const from = el('div', { className: 'vm-from small' });
    const facts = el('div', { className: 'vm-facts muted small' });
    const why = el('div', { className: 'vm-why small', textContent: 'The site has another image now, which this machine\'s disk writes don\'t fit: ' +
      'it can\'t start. A new VM starts from the new image.' });
    const button = (text, cls, icon, f) => {
      const b = el('button', { type: 'button', className: `btn ${cls}`, textContent: text, onclick: f });
      if (icon) b.dataset.icon = icon;
      b.title = cls === 'danger' ? text : '';
      return b;
    };
    const go = button('Start', 'primary', 'play', () => start(now().vm, null));
    const back = button('Resume where you left off', '', 'play', () => start(now().vm, now().leftOff));
    const clone = button('Clone', '', '', () => cloneOf(id));
    const buttons = [go, back, button('Settings', '', '', () => settings(now().vm)), button('Snapshots', '', '', () => snapshotsOfVm(id)), clone, button('Export', '', '', () => exportOf(id)), button('Rename', '', '', () => rename(now().vm)),
      button('Delete', 'danger', 'trash', () => remove(id))];
    const li = el('li', { className: 'card vm' }, el('div', { className: 'vm-top' }, name, state), image, from, facts, why, el('div', { className: 'row vm-actions' }, ...buttons));
    li.dataset.vm = id;
    return { li, go, view: null, show(v) {
      this.view = v;
      li.dataset.state = v.state;
      name.textContent = v.name;
      const [cls, text] = STATES[v.state];
      state.className = `pill ${cls}`;
      state.replaceChildren(el('span', { className: 'dot' }), text);
      state.title = v.state === 'suspended' ? 'Its state is saved: Resume goes on from there' : '';
      image.textContent = v.image;
      from.textContent = v.from;
      from.hidden = !v.from;
      facts.textContent = v.facts;
      why.hidden = !v.stale;
      go.textContent = v.state === 'suspended' ? 'Resume' : 'Start';
      go.title = v.leftOff ? 'Boots it, with its disk as it is' : '';
      back.hidden = !v.leftOff;
      back.disabled = v.stale;
      back.title = v.leftOff ? `Its tab closed while it was hidden: goes on from ${new Date(v.leftOff.created).toLocaleString()}` : '';
      go.disabled = v.stale || v.state === 'running' || v.state === 'open';
      clone.disabled = v.stale; // (its clone couldn't start either)
      for (const b of buttons) b.setAttribute('aria-label', `${b.textContent} ${v.name}`);
    } };
  };

  const lockNames = (held) => [...held].filter((l) => /^wasm-vm (vm|running) /.test(l)).sort().join('\n');

  // (One that starts while another is still reading takes its place: both are done when the list is as the later saw it.)
  const refresh = () => (latest = readAll());
  async function readAll() {
    const n = ++last;
    const [found, held] = await Promise.all([listVms().catch(() => []), heldLocks()]);
    if (n !== last) return latest;
    vms = found;
    const views = await Promise.all(found.map((vm) => viewOf(vm, held)));
    if (n !== last) return latest;
    locks = lockNames(held);
    states = new Map(views.map((v) => [v.vm.id, v.state]));
    const drawing = JSON.stringify(views);
    if (drawing === drawn) return vms;
    drawn = drawing;
    const focused = box.contains(document.activeElement) ? document.activeElement : null;
    for (const id of cards.keys()) if (!states.has(id)) cards.delete(id);
    for (const v of views) {
      if (!cards.has(v.vm.id)) cards.set(v.vm.id, card(v.vm.id));
      cards.get(v.vm.id).show(v);
    }
    box.replaceChildren(...views.map((v) => cards.get(v.vm.id).li));
    // (Moved cards lose it.)
    if (focused?.isConnected) focused.focus({ preventScroll: true });
    changed(vms);
    return vms;
  }

  const rename = (vm) => ask({ title: `Rename "${vmName(vm)}"`, name: vmName(vm), ok: 'Rename', act: async (text) => {
    const name = nameText(text);
    if (!name) throw new Error('A machine needs a name.');
    if (!(await updateVm(vm.id, (r) => ({ ...r, name })))) throw new Error('This machine was deleted in another tab.');
    await refresh();
  } });

  // Snapshots: the dialog with them, `edit` the one whose name to ask for.
  async function snapshotsOfVm(id, edit = null) {
    await refresh();
    const v = cards.get(id)?.view;
    const dialog = byId('snaps');
    if (!v) {
      dialog.close();
      return;
    }
    const { vm, name, state } = v;
    const list = await vmSnapshots(vm);
    const problem = byId('snaps-problem');
    const attempt = async (f) => {
      problem.hidden = true;
      try {
        return await f();
      } catch (e) {
        problem.textContent = e.message;
        problem.hidden = false;
        return null;
      }
    };
    const sentence = (text) => text && `${text[0].toUpperCase()}${text.slice(1)}`;
    const open = state === 'running' || state === 'open';
    const why = open ? 'It\'s open in another tab' : v.stale ? 'The site has another image now' : null;
    const old = (m) => (vm.image && m.imageId !== vm.image.id ? 'It was taken with the image from before an update of the site' :
      m.disks?.length > 0 && !fitsDisks(vm, m) ? sentence(otherCds(m, vm.disks.map((d) => ({ id: d.base.id, readOnly: d.readOnly, name: d.base.file?.name })))) || 'The machine has other disks now' : null);
    const button = (text, title, m, f) => ({ text, title: why ?? old(m) ?? title, disabled: !!(why ?? old(m)), run: () => attempt(() => f(vm, m)) });
    byId('snaps-title').textContent = `Snapshots of "${name}"`;
    byId('snaps-text').textContent = state === 'running' ? 'It runs in another tab: its Snapshot button there takes one of the machine as it is.' :
      state === 'suspended' ? 'It\'s suspended: resume it to take a snapshot.' :
      'A snapshot taken here has only the disk, as it is now: the machine is off.';
    const takeButton = byId('snaps-take');
    takeButton.disabled = state === 'running' || state === 'suspended' || v.stale || vm.disks.length === 0;
    takeButton.onclick = async () => {
      takeButton.disabled = true;
      const taken = await attempt(() => take(vm, { name: nextName(list) }));
      takeButton.disabled = false;
      if (taken) await snapshotsOfVm(id, taken.id);
    };
    byId('snaps-close').onclick = () => dialog.close();
    problem.hidden = true;
    if (!dialog.open) dialog.showModal();
    showSnapshotList(byId('snaps-list'), list, { at: pathOfVm(vm, list), edit,
      head: schedulePicker(vm, pauseText(list, (list.find((m) => !m.disksOnly)?.ram ?? 0) * 2 ** 20, copyBudget()), (autoSnapshots) => attempt(() => updateVm(id, (r) => ({ ...r, autoSnapshots })))), changed: () => snapshotsOfVm(id),
      label: (m, about) => labelSnapshot(m.id, about, snapshotsOf(vm)), remove: (m) => removeSnapshot(m.id, snapshotsOf(vm)),
      buttons: (m) => [...(m.disksOnly ? [] : [button('Resume', 'The machine goes on from there, with its disk as it was', m, resume)]),
        ...(m.check || !(m.disks?.length > 0) ? [] : [button('Restore disk only', 'Put only the disk back to this snapshot, and boot', m, restore)])] });
    if (!edit && !dialog.contains(document.activeElement)) byId('snaps-close').focus();
  }

  // The choice of which state of a disk is meant: as it is now, unless a tab has it `open`, or one of the snapshots `from`.
  const fromField = (open, from) => el('select', { id: 'ask-from' }, ...(open ? [] : [new Option('As it is now', '')]),
    ...from.map((m) => new Option(`From ${m.name ? `"${titleOf(m)}", ` : ''}the snapshot of ${new Date(m.created).toLocaleString()}${m.auto || m.periodic ? ' (automatic)' : m.suspended ? ' (suspended)' : ''}`, m.id)));
  const field = (label, control) => el('div', { className: 'field' }, el('label', { htmlFor: control.id, textContent: label }), control);

  // Export: the whole VM as one file, or a disk of it, as it is now (not while a tab has it open) or as a snapshot
  // has it.
  async function exportOf(id) {
    await refresh();
    const v = cards.get(id)?.view;
    if (!v) return;
    const { vm, name, state } = v;
    const open = state === 'running' || state === 'open';
    const { snapshots, snapshotBytes } = await usageOf(vm, vms).catch(() => ({ snapshots: [], snapshotBytes: 0 }));
    const from = cloneable(vm, snapshots);
    // (An inserted CD or DVD image is only the visitor's file.)
    const ks = [...vm.disks.keys()].filter((k) => !vm.disks[k].readOnly);
    if (open && from.length === 0) {
      await ask({ title: `Export "${name}"`, lines: ['It\'s open in another tab: close that tab first. Or take a snapshot there: a disk can be exported from one while the machine runs.'] });
      return;
    }
    const what = el('select', { id: 'ask-what' }, ...(open ? [] : [new Option('The whole machine, to open on this page again (.wasmvm)', 'vm')]),
      ...(ks.length === 0 ? [] : [new Option('A disk as qcow2, for QEMU, UTM, virt-manager', 'qcow2'), new Option('A disk as a raw image', 'raw')]));
    const disk = el('select', { id: 'ask-disk' }, ...ks.map((k) => new Option(`/dev/vd${'abcd'[k]}, ${sizeText(vm.disks[k].size)}`, k)));
    const pick = fromField(open, from);
    const all = el('input', { type: 'checkbox', id: 'ask-snapshots', checked: true });
    const allBox = el('label', { className: 'ask-check' }, all, el('span', { textContent: `With its ${count(snapshots.length, 'snapshot')} (${sizeText(snapshotBytes)})` }));
    const [diskBox, fromBox] = [field('Which disk', disk), field('Its state', pick)];
    const note = el('p', { className: 'muted small', id: 'ask-note' });
    // (For questions about the VM's own disk file, and a click for the browser's save dialog: hidden until then.)
    const [again, find, save] = ['again', 'find', 'save'].map((b) => el('button', { type: 'button', className: 'btn', id: `ask-${b}`, hidden: true }));
    const file = fileOfVm(vm);
    const show = () => {
      const whole = what.value === 'vm';
      diskBox.hidden = whole || ks.length < 2;
      fromBox.hidden = whole || from.length === 0;
      allBox.hidden = !whole || snapshots.length === 0;
      const size = sizeText(vm.disks[disk.value]?.size ?? 0);
      note.textContent = [
        whole ? (file ? `${shown(file.name)} is in it, so it can take a while.` : `The image isn't in it: the machine starts wherever this page finds ${vm.image.oci ? 'the same OCI image' : v.from ? shown(imageOfVm(vm)) : 'the same image'}.`) :
          what.value === 'raw' ? (picksFile() ? `The file has ${size}; its empty parts take no room where the file system knows holes.` : `The download has all of the disk, ${size}, its empty parts too: qcow2 leaves them out.`) :
            'Only what isn\'t empty is in the file.',
        !whole && !file ? 'Images of wasm-vm have their kernel beside the disk, not on it, unless they were made from a disk image: another emulator needs that too.' : '',
        state === 'suspended' && (!whole || snapshots.length === 0) && pick.value === '' ? 'The machine is suspended: the disk is as a power cut would leave it.' : '',
        vm.disks.length > ks.length ? `The CD/DVD image in the machine isn't exported${whole && state === 'suspended' ? ', so its copy boots: the state it was suspended in goes along as a snapshot, for when the file is inserted again' : ''}.` : '',
        whole && sharesOf(vm).length > 0 ? 'Its further shared folders stay with this machine.' : '',
      ].filter((t) => t).join(' ');
    };
    for (const e of [what, disk, pick, all]) e.onchange = show;
    show();
    await ask({ title: `Export "${name}"`, ok: 'Export', stoppable: true, more: [field('What', what), diskBox, fromBox, allBox, note, el('div', { className: 'row' }, again, find, save)],
      act: async (_, { say, signal }) => {
        const [format, k] = [what.value, Number(disk.value)];
        const whole = format === 'vm';
        const stopped = new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason)));
        const or = (promise) => Promise.race([promise, stopped]);
        try {
          const disks = whole && !file ? [] : await or(disksOf(vm, { again, pick: find, status: (text) => say(text.charAt(0).toUpperCase() + text.slice(1)) }));
          const to = `${name.replace(/[\\/:*?"<>|]/g, '_').replace(/^\.+/, '') || 'machine'}${whole || ks.length < 2 ? '' : `-vd${'abcd'[k]}`}`;
          const [extension, description] = whole ? ['.wasmvm', 'wasm-vm machine'] : format === 'raw' ? ['.img', 'Raw disk image'] : ['.qcow2', 'qcow2 disk image'];
          const choose = () => saveStream(`${to}${extension}`, [{ description, accept: { 'application/octet-stream': [extension] } }]);
          const out = await or(choose().catch((e) => {
            // (The browser opens its dialog for a while after a click only, and a question came in between.)
            if (e?.name !== 'SecurityError') throw e;
            save.textContent = 'Save as...';
            save.hidden = false;
            return new Promise((resolve, reject) => (save.onclick = () => choose().then(resolve, reject)));
          }));
          save.hidden = true;
          if (!out) return false;
          const how = { disks, out, signal, say: (share) => say(`Exporting: ${Math.floor(100 * share)}%`) };
          const source = whole ? null : from.find((m) => m.id === pick.value) ?? null;
          await quiet(id, source, (now) => (whole ? exportVm(now, { ...how, settings: settingsOfVm(vm), snapshots: all.checked && !allBox.hidden }) : exportDisk(now, k, { ...how, format, from: source })));
          return true;
        } finally {
          for (const b of [again, find, save]) b.hidden = true;
          await refresh(); // (it was locked meanwhile)
        }
      } });
  }

  // Clone: a copy of the VM's disk writes as they are now (not while a tab has it open) or as a
  // snapshot has them, with its snapshots if asked.
  async function cloneOf(id) {
    await refresh();
    const v = cards.get(id)?.view;
    if (!v) return;
    const { vm, name, state } = v;
    const open = state === 'running' || state === 'open';
    const { writes, snapshots, snapshotBytes } = await usageOf(vm, vms).catch(() => ({ writes: 0, snapshots: [], snapshotBytes: 0 }));
    const from = cloneable(vm, snapshots);
    if (open && from.length === 0) {
      await ask({ title: `Clone "${name}"`, lines: ['It\'s open in another tab: close that tab first. Or take a snapshot there: a clone can start from one while the machine runs.'] });
      return;
    }
    const pick = fromField(open, from);
    const all = el('input', { type: 'checkbox', id: 'ask-snapshots' });
    const allBox = el('label', { className: 'ask-check' }, all, el('span', { textContent: `Copy its ${count(snapshots.length, 'snapshot')} too (${sizeText(snapshotBytes)})` }));
    pick.onchange = () => (allBox.hidden = snapshots.length === 0 || pick.value !== '');
    pick.onchange();
    const more = from.length > 0 ? [field('Its disk', pick), allBox] : [allBox];
    let made = null;
    await ask({ title: `Clone "${name}"`, name: freeName(nameText(`${name} copy`), vms), more, ok: 'Clone', stoppable: true,
      lines: [`The clone is a machine of its own${writes > 0 ? `, with a copy of what "${name}" wrote to its disk (at most ${sizeText(writes)})` : ''}. ${vm.image || fileOfVm(vm) ? `They share the ${vm.image ? 'image' : 'disk file'}.` : ''}`.trim(),
        ...(sharesOf(vm).length > 0 ? [`It has the same shared folders as "${name}" (${sharesOf(vm).map((s) => shown(s.name)).join(', ')}): the folders themselves, not copies of the files.`] : []),
        ...(open ? [`"${name}" is open in another tab, so the clone starts from a snapshot of it.`] : []),
        ...(state === 'suspended' ? ['It\'s suspended: the clone boots, unless you copy the snapshots too.'] : [])],
      act: async (text, { say, signal }) => {
        const cloneName = nameText(text);
        if (!cloneName) throw new Error('A machine needs a name.');
        const settings = settingsOfVm(vm);
        // (The ports into the guest stay with the machine they were chosen for: two can't have one.)
        made = await cloneVm(id, { name: cloneName, settings: settings ? { ...settings, publish: '' } : null, from: from.find((m) => m.id === pick.value) ?? null,
          snapshots: all.checked && !allBox.hidden, signal, say: (share) => say(`Copying: ${Math.floor(100 * share)}%`) });
        await refresh();
      } });
    if (made) cards.get(made.id)?.go.focus();
  }

  async function remove(id) {
    await refresh();
    const v = cards.get(id)?.view;
    if (!v) return;
    const { vm, name, state } = v;
    const title = `Delete "${name}"?`;
    if (state === 'running' || state === 'open') {
      await ask({ title, lines: ['It\'s open in another tab: close that tab first, then delete it here.'] });
      return;
    }
    const { writes, copies, snapshots, snapshotBytes } = await usageOf(vm, vms).catch(() => ({ writes: 0, copies: 0, snapshots: [], snapshotBytes: 0 }));
    const file = fileOfVm(vm);
    const copied = vm.disks.filter((d) => d.base?.file?.copy);
    const folders = sharesOf(vm).length > 0 ? 'its shared folders' : 'the shared folder';
    const goes = [writes > 0 ? `everything it wrote to its disk (${sizeText(writes)})` : null,
      copies > 0 ? `${copied.length === 1 ? `the copy of ${shown(copied[0].base.file.name)}` : 'the copies of its disk and CD/DVD files'} (${sizeText(copies)})` : null, snapshots.length ? `${count(snapshots.length, 'snapshot')} (${sizeText(snapshotBytes)})` : null, sharesSettings(vm, vms) ? null : 'its settings'].filter((x) => x);
    const text = goes.length ? `, with ${goes.slice(0, -1).join(', ')}${goes.length > 1 ? ' and ' : ''}${goes.at(-1)}` : '';
    const at = [...cards.keys()].indexOf(id);
    const done = await ask({ title, danger: true, ok: 'Delete',
      lines: [`This deletes the machine from this browser${text}. It can't be undone.`, file ? `The file ${shown(file.name)} on this device and the files in ${folders} stay.` : `${vm.image ? 'Its image and the' : 'The'} files in ${folders} stay.`], act: async () => {
        try {
          await removeVm(id);
          await forgetFolders().catch((e) => console.warn(`shares: ${e.message}`));
        } catch (e) {
          // (A tab with a version of the page from before there were VMs says nothing of it, but has the files.)
          throw errorCode(e) === 'EBUSY' ? new Error('Another tab still uses its disk: close that tab first.') : e;
        }
        removed(vm, vms.filter((r) => r.id !== id));
        await refresh();
      } });
    if (!done) return;
    // The button that had the focus is gone: to the machine in its place, else to "New VM".
    const next = [...cards.values()][Math.min(at, cards.size - 1)];
    (next?.go.disabled ? next.li.querySelector('button:enabled') : next?.go ?? document.querySelector('#presets button'))?.focus();
  }

  // Other tabs start, close and change VMs: the locks tell (they have no event), and coming back here.
  let polls = 0;
  setInterval(async () => {
    if (document.visibilityState === 'hidden') return;
    // (Now and then all the same: "5 min ago".)
    if (++polls % 15 === 0 || lockNames(await heldLocks()) !== locks) refresh();
  }, POLL_MS);
  document.addEventListener('visibilitychange', () => document.visibilityState === 'visible' && refresh());

  return { refresh, state: (id) => states.get(id) ?? null };
}
