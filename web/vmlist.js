// The start page's list of the VMs in this browser (landing.js, vms.js): a card each, with its name,
// what it's doing (from the locks its tab holds and its snapshots: vms.js vmState), its image and
// whose that is, how much of the browser's storage it takes and when it last ran; Start (Resume, if
// it's suspended), Settings, Rename and Delete, which says what goes, and which a VM that is open in a
// tab refuses. The list follows what other tabs do.
//
// Names and URLs can come from a link: they're only ever text (textContent).
import { errorCode } from './opfs.js';
import { sharesSettings } from './settings.js';
import { ociRepository, ownerOf, shown } from './trust.js';
import { heldLocks, listVms, nameText, removeVm, suspendedAs, updateVm, usageOf, vmState } from './vms.js';

const POLL_MS = 2000;
const STATES = {
  running: ['ok', 'Running in another tab'],
  open: ['ok', 'Open in another tab, powered off'],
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

// The name to show for a VM (or a snapshot of one that has none).
export const vmName = (vm) => nameText(vm.name) || 'No name';

// A question in the page's dialog (index.html #ask): `title`, `lines` of text, a name to change
// (`name`), the button `ok` (`danger`: a red one, and Enter is Cancel); without `ok` only a message.
// `act(name)` runs on it; what it throws is shown, and the dialog stays. Returns whether it ran.
export function ask({ title, lines = [], name = null, ok = null, danger = false, act = async () => {} }) {
  const dialog = byId('ask');
  const okButton = byId('ask-ok');
  const cancel = byId('ask-cancel');
  const input = byId('ask-name');
  const problem = byId('ask-problem');
  byId('ask-title').textContent = title;
  byId('ask-text').replaceChildren(...lines.map((text) => el('p', { textContent: text })));
  byId('ask-name-box').hidden = name === null;
  input.value = name ?? '';
  problem.hidden = true;
  okButton.hidden = !ok;
  okButton.textContent = ok ?? '';
  okButton.className = `btn ${danger ? 'danger' : 'primary'}`;
  cancel.textContent = ok ? 'Cancel' : 'Close';
  let done = false;
  const busy = (on) => (okButton.disabled = cancel.disabled = on);
  busy(false);
  cancel.onclick = () => dialog.close();
  dialog.oncancel = (e) => {
    if (cancel.disabled) e.preventDefault();
  };
  dialog.querySelector('form').onsubmit = async (e) => {
    e.preventDefault();
    if (!ok || okButton.disabled) return;
    busy(true);
    problem.hidden = true;
    try {
      await act(input.value);
      done = true;
      dialog.close();
    } catch (err) {
      problem.textContent = err.message;
      problem.hidden = false;
      busy(false);
      cancel.focus();
    }
  };
  return new Promise((resolve) => {
    dialog.onclose = () => resolve(done);
    dialog.showModal();
    if (name === null) {
      cancel.focus();
    } else {
      input.focus();
      input.select();
    }
  });
}

// The list in `box` (a <ul>). `imageName(url)`: a site's image in words; `stale(vm)`: whether the image
// at the VM's URL has another disk now; `start(vm, snapshot)`, `settings(vm)`: its buttons;
// `changed(vms)`: runs when the list is new; `removed(vm, vms)`: after a VM is deleted.
// Returns { refresh() (reads the VMs again, returns them), state(id) }.
export function vmList(box, { imageName, stale, start, settings, changed, removed }) {
  const cards = new Map(); // id -> { li, show(view) }
  let last = 0;
  let drawn = '';
  let states = new Map();
  let locks = '';
  let vms = [];

  // What a card shows of `vm`.
  const viewOf = async (vm, held) => {
    const used = await usageOf(vm, vms).catch(() => null);
    const snapshots = used?.snapshots ?? [];
    const state = vmState(vm, held, snapshots);
    const url = vm.image.url;
    const { oci } = vm.image.oci ?? {};
    const from = vm.owner || ownerOf([url]);
    const facts = [
      used && (used.writes + used.snapshotBytes > 0 ? `${sizeText(used.writes + used.snapshotBytes)} in this browser` : 'nothing written yet'),
      snapshots.length ? count(snapshots.length, 'snapshot') : null,
      // (A page from before there were VMs didn't keep it.)
      vm.lastRun ? `last run ${agoText(vm.lastRun)}` : vm.default ? null : 'not run yet',
    ].filter((x) => x);
    return { vm, state, name: vmName(vm), facts: facts.join(' · '), stale: stale(vm), suspended: state === 'suspended' ? suspendedAs(vm, snapshots) : null,
      image: oci ? `OCI image ${shown(oci)}` : imageName(url),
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
      return b;
    };
    const go = button('Start', 'primary', 'play', () => start(now().vm, now().suspended));
    const buttons = [go, button('Settings', '', '', () => settings(now().vm)), button('Rename', '', '', () => rename(now().vm)),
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
      state.title = v.state === 'suspended' ? 'Its tab closed while it was hidden: Resume goes on from there' : '';
      image.textContent = v.image;
      from.textContent = v.from;
      from.hidden = !v.from;
      facts.textContent = v.facts;
      why.hidden = !v.stale;
      go.textContent = v.suspended ? 'Resume' : 'Start';
      go.disabled = v.stale || v.state === 'running' || v.state === 'open';
      for (const b of buttons) b.setAttribute('aria-label', `${b.textContent} ${v.name}`);
    } };
  };

  const lockNames = (held) => [...held].filter((l) => /^wasm-vm (vm|running) /.test(l)).sort().join('\n');

  async function refresh() {
    const n = ++last;
    const [found, held] = await Promise.all([listVms().catch(() => []), heldLocks()]);
    if (n !== last) return vms;
    vms = found;
    const views = await Promise.all(found.map((vm) => viewOf(vm, held)));
    if (n !== last) return vms;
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
    const { writes, snapshots, snapshotBytes } = await usageOf(vm, vms).catch(() => ({ writes: 0, snapshots: [], snapshotBytes: 0 }));
    const goes = [writes > 0 ? `everything it wrote to its disk (${sizeText(writes)})` : null,
      snapshots.length ? `${count(snapshots.length, 'snapshot')} (${sizeText(snapshotBytes)})` : null, sharesSettings(vm, vms) ? null : 'its settings'].filter((x) => x);
    const text = goes.length ? `, with ${goes.slice(0, -1).join(', ')}${goes.length > 1 ? ' and ' : ''}${goes.at(-1)}` : '';
    const at = [...cards.keys()].indexOf(id);
    const done = await ask({ title, danger: true, ok: 'Delete',
      lines: [`This deletes the machine from this browser${text}. It can't be undone.`, 'Its image and the files in the shared folder stay.'], act: async () => {
        try {
          await removeVm(id);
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
