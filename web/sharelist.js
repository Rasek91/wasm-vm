// "Add a shared folder" (shares.js), on the start page and in the console's "Files", and the start page's
// list of a machine's.
import { accessMode, permissionOf } from './share.js';
import { addShare, removeShare, shareProblem, sharesOf, whichFolder } from './shares.js';
import { shown } from './trust.js';

const el = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};

// Asks for one more folder: its name in the guest (under `guestPath`), where it is, read-only or not. `others`:
// what the machine has (shareProblem's); `from`: the other site its image is from, or ''; `act(share)`
// adds it, and may throw. Resolves once the dialog is closed.
export function askShare({ guestPath, others, from = '', act }) {
  const name = el('input', { id: 'share-name', maxLength: 255, spellcheck: false, autocomplete: 'off', autocapitalize: 'off' });
  const inGuest = el('small', {});
  const where = el('select', { id: 'share-where' }, new Option('In the browser\'s storage', 'opfs'), new Option('A folder on this device', 'pick'));
  const dir = el('input', { id: 'share-folder', spellcheck: false, autocomplete: 'off', autocapitalize: 'off' });
  const dirBox = el('div', { className: 'share-field' }, el('label', { htmlFor: 'share-folder', textContent: 'Folder in the storage' }), dir);
  const picked = el('span', { textContent: 'None picked yet' });
  const pick = el('button', { type: 'button', className: 'btn', textContent: 'Pick the folder' });
  const pickBox = el('div', { className: 'share-field' }, el('div', { className: 'share-row' }, pick, picked));
  const readOnly = el('input', { type: 'checkbox', id: 'share-ro' });
  const note = el('p', {});
  const problem = el('p', { className: 'share-problem', role: 'alert', hidden: true });
  const ok = el('button', { type: 'submit', className: 'btn primary', textContent: 'Add' });
  const cancel = el('button', { type: 'button', className: 'btn', textContent: 'Cancel' });
  const form = el('form', { method: 'dialog' }, el('h2', { id: 'share-title', textContent: 'Add a shared folder' }),
    el('div', { className: 'share-field' }, el('label', { htmlFor: 'share-name', textContent: 'Name in the guest' }), name, inGuest),
    el('div', { className: 'share-field' }, el('label', { htmlFor: 'share-where', textContent: 'Where it is' }), where), dirBox, pickBox,
    el('label', { className: 'share-row' }, readOnly, el('span', { textContent: 'Read-only: the guest can\'t change anything in it' })),
    note, problem, el('div', { className: 'share-row share-actions' }, cancel, ok));
  const dialog = el('dialog', { className: 'sheet share-dialog' }, form);
  dialog.setAttribute('aria-labelledby', 'share-title');
  // (Not in Firefox and Safari.)
  if (typeof showDirectoryPicker !== 'function') Object.assign(where.options[1], { disabled: true, textContent: 'A folder on this device (not in this browser)' });
  let handle = null;
  const update = () => {
    inGuest.textContent = `${guestPath}/${name.value.trim() || '...'}`;
    dir.placeholder = name.value.trim();
    dirBox.hidden = where.value !== 'opfs';
    pickBox.hidden = where.value !== 'pick';
    note.textContent = `The guest gets it at once, and ${readOnly.checked ? 'can read' : 'can read, change and delete'} the files there.${from ? ` This machine's image is from another site, ${shown(from)}.` : ''}`;
  };
  form.oninput = update;
  update();
  const fail = (text) => {
    problem.textContent = text;
    problem.hidden = !text;
  };
  pick.onclick = async () => {
    try {
      handle = await showDirectoryPicker({ id: 'wasm-vm-more', ...accessMode(readOnly.checked) });
    } catch (e) {
      if (e?.name !== 'AbortError') fail(e.message);
      return;
    }
    fail('');
    picked.textContent = handle.name;
    if (!name.value.trim()) name.value = handle.name;
    update();
  };
  cancel.onclick = () => dialog.close();
  form.onsubmit = async (e) => {
    e.preventDefault();
    if (ok.disabled) return;
    ok.disabled = true;
    fail('');
    try {
      const share = { name: name.value.trim(), kind: where.value, readOnly: readOnly.checked };
      if (share.kind === 'pick') {
        if (!handle) throw new Error('pick the folder first');
        const folder = crypto.randomUUID();
        Object.assign(share, { handle, folder, id: `pick:${folder}`, label: handle.name });
        // (It was picked to read, and is to be written to now.)
        if ((await permissionOf(handle, share.readOnly)) !== 'granted' && (await handle.requestPermission(accessMode(share.readOnly))) !== 'granted') throw new Error('the browser didn\'t allow it');
      } else {
        const path = (dir.value.trim() || share.name).split('/').filter((n) => n !== '' && n !== '.').join('/');
        Object.assign(share, { dir: path, id: `opfs:${path}`, label: path });
      }
      const why = await shareProblem(share, others());
      if (why) throw new Error(why);
      await act(share);
      dialog.close();
    } catch (err) {
      fail(err.message);
    } finally {
      ok.disabled = false;
    }
  };
  document.body.append(dialog);
  return new Promise((resolve) => {
    dialog.onclose = () => {
      dialog.remove();
      resolve();
    };
    dialog.showModal();
    name.focus();
  });
}

// The start page's list (`list`, a <ul>, and the button `add`) of the further shared folders of the machine
// there. A change is in its record at once; `changed()` runs then. `ask`: vmlist.js's dialog.
export function shareList({ list, add, why, ask, changed }) {
  let now = {};
  add.onclick = () => askShare({ guestPath: '/root/share', from: now.vm.owner ?? '', others: () => [{ ...now.first, first: true }, ...sharesOf(now.vm)],
    act: async (share) => {
      await addShare(now.vm.id, share);
      await changed();
    } });
  const remove = async (s) => {
    await ask({ title: `Stop sharing "${shown(s.name)}"?`, ok: 'Stop sharing', lines: [`The machine doesn't get ${shown(whichFolder(s))} any more. The folder and its files stay.`],
      act: async () => {
        await removeShare(now.vm.id, s.name);
        await changed();
      } });
  };
  return {
    // Shows those of `vm` (null: a new machine, which has none yet), whose state (vms.js vmState) is `state`;
    // `first`: its first one ({ kind, dir }), null for none; `off`: why it doesn't get them now.
    show({ vm, state = 'off', first, off = '' }) {
      now = { vm, first };
      const shares = sharesOf(vm);
      const open = state === 'running' || state === 'open';
      why.textContent = !vm ? 'Once the machine is there, "Files" adds more folders to it, also while it runs' :
        open ? 'It\'s open in another tab: "Files" there adds and removes them' :
        !first ? 'They are directories of the shared folder: without one the machine doesn\'t get them' : off;
      why.hidden = !why.textContent;
      add.hidden = !vm;
      add.disabled = open || !first;
      list.replaceChildren(...shares.map((s) => {
        const b = el('button', { type: 'button', className: 'btn', textContent: 'Remove', disabled: open, onclick: () => remove(s) });
        b.setAttribute('aria-label', `Remove the shared folder ${s.name}`);
        return el('li', {}, el('span', {}, el('b', { textContent: shown(s.name) }), el('small', { textContent: `${shown(whichFolder(s))}${s.readOnly ? ', read-only' : ''}` })), b);
      }));
      list.hidden = shares.length === 0;
    },
  };
}
