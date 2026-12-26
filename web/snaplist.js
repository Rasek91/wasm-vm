// A machine's snapshots as a tree (snaptree.js): the console's Snapshots panel (main.js) and the start page's
// dialog (vmlist.js). The present state comes first and under it the snapshots it comes from, the newest first;
// what else was taken after one of them is a list in its item. Each has its picture (what the display or the
// terminal showed), name, date, what it's of, and note, with the buttons its page gives it, Name and note,
// which changes these two in place, and Delete. And the question before the machine goes back to one (`askBack`).
//
// Names and notes are the visitor's or a file's, the pictures the guest's: they're only ever text
// (textContent), or an <img> of a checked data: URL (snapinfo.js).
import { EVERY, KEEP, scheduleOf, scheduled } from './autosnap.js';
import { noteOf, pictureOf, textOf, titleOf } from './snapinfo.js';
import { treeOf } from './snaptree.js';
import { MAX_NAME, MAX_NOTE, nameText } from './text.js';

const el = (tag, props = {}, ...children) => {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
};

// What a snapshot is of: when it was taken (unless its title says so), how big it is, its machine.
export function factsOf(m) {
  const mb = (n) => `${(n / 1e6).toFixed(1)} MB`;
  const at = new Date(m.created).toLocaleString();
  return [titleOf(m).includes(at) ? null : at, ...(m.disksOnly ? ['the disk only, the machine was off'] : [mb(m.bytes), `${m.smp} vCPU${m.smp === 1 ? '' : 's'}, ${m.ram} MiB, engine${m.mem}`]),
    m.suspended && m.name ? 'suspended' : null, m.auto && m.name ? 'automatic' : null, m.imported && m.name ? 'imported' : null, m.check ? 'check mode' : null].filter((x) => x).join(' · ');
}

// Its picture, for the eye only: its name says which one it is.
export function pictureBox(m) {
  const box = el('div', { className: 'snap-picture' });
  box.setAttribute('aria-hidden', 'true');
  const none = () => {
    box.classList.add('none');
    box.replaceChildren(el('span', {}));
    box.firstChild.dataset.icon = m.disksOnly ? 'storage' : 'camera';
  };
  const picture = pictureOf(m);
  const text = textOf(m);
  if (picture) box.append(el('img', { src: picture, alt: '', decoding: 'async', onerror: none }));
  else if (text.trim()) box.append(el('pre', { textContent: text, dir: 'ltr' }));
  else none();
  return box;
}

// Fills `box` with `list` (their meta.json), for a machine whose present state has path `at` (snaptree.js).
// `buttons(m)`: [{ text, title, disabled, run }] of one; `label(m, { name, note })` and `remove(m)` do what they
// say (and throw), then `changed()` runs; `edit`: the id of the one whose name is asked for at once;
// `head`: what comes before the list (schedulePicker).
export function showSnapshotList(box, list, { at = [], head = null, buttons, label, remove, changed, edit = null }) {
  const problem = el('div', { className: 'problem', hidden: true });
  problem.setAttribute('role', 'alert');
  const attempt = async (f) => {
    problem.hidden = true;
    try {
      await f();
      return true;
    } catch (e) {
      problem.textContent = e.message;
      problem.hidden = false;
      return false;
    }
  };
  let focus = null;
  const unfolded = new Set([...box.querySelectorAll('details.snap-more[open]')].map((d) => d.dataset.of));
  const { current, lines } = treeOf(list, at);
  const parents = new Set(); // (their ids)
  const after = (m) => `after "${titleOf(m)}"`;
  const card = ({ m, parent }) => {
    if (parent) parents.add(parent.id);
    const name = titleOf(m);
    const own = el('div', { className: 'snap-item' });
    own.dataset.id = m.id;
    const button = ({ text, title = '', disabled = false, run }, cls = '') => {
      const b = el('button', { type: 'button', className: `btn ${cls}`, textContent: text, title, disabled, onclick: run });
      b.setAttribute('aria-label', `${text}: ${name}`);
      return b;
    };
    const show = () => {
      const about = el('div', { className: 'snap-about' }, el('b', { textContent: name, dir: 'auto' }), el('small', { textContent: [factsOf(m), parent && after(parent)].filter((x) => x).join(' · ') }));
      const note = noteOf(m);
      if (note) about.append(el('p', { textContent: note, dir: 'auto' }));
      // (An automatic one goes by itself once the machine ran on.)
      const change = m.auto ? [] : [button({ text: 'Name and note', run: () => ask() }, 'snap-edit')];
      const del = button({ text: 'Delete', run: async () => {
        if (confirm(`Delete the snapshot "${name}"? ${m.disksOnly ? 'The disk as it was then' : 'The machine and its disk as they were then'} can't be brought back after that.${parents.has(m.id) ? ' The snapshots after it stay.' : ''}`) &&
          (await attempt(() => remove(m)))) changed();
      } }, 'danger');
      about.append(el('div', { className: 'row' }, ...buttons(m).map((b) => button(b)), ...change, del));
      own.replaceChildren(pictureBox(m), about);
    };
    const ask = () => {
      const input = el('input', { maxLength: MAX_NAME, value: nameText(`${m.name ?? ''}`), placeholder: name, spellcheck: false, autocomplete: 'off' });
      const area = el('textarea', { maxLength: MAX_NOTE, value: noteOf(m), rows: 3 });
      const back = () => {
        show();
        own.querySelector('.snap-edit')?.focus();
      };
      const form = el('form', { className: 'snap-about', onsubmit: async (e) => {
        e.preventDefault();
        if (await attempt(() => label(m, { name: input.value, note: area.value }))) changed();
      }, onkeydown: (e) => {
        if (e.key !== 'Escape') return;
        // (Not the dialog around it.)
        e.preventDefault();
        e.stopPropagation();
        back();
      } }, el('label', {}, 'Name', input), el('label', {}, 'Note', area),
      el('div', { className: 'row' }, el('button', { type: 'submit', className: 'btn primary', textContent: 'Save' }), button({ text: 'Cancel', run: back })));
      own.replaceChildren(pictureBox(m), form);
      input.select();
      input.focus();
      return input;
    };
    show();
    if (m.id === edit) focus = ask;
    return own;
  };
  // (`joined`: with a line to the next item, which it comes from.)
  const item = (joined, ...children) => el('li', { className: joined ? 'joined' : '' }, ...children);
  // (The automatic ones after a snapshot, which nothing comes from, behind one line.)
  const aside = ({ m, branches }) => m.periodic && branches.length === 0 && m !== current;
  const branchesOf = ({ m, branches }) => {
    const automatic = branches.filter((entry, i) => aside(entry) && entry.parent === m && branches[i - 1]?.parent !== entry.m);
    const others = branches.filter((entry) => !automatic.includes(entry));
    const some = automatic.length === 1 ? '1 automatic snapshot' : `${automatic.length} automatic snapshots`;
    const list = automatic.length > 0 && listOf(automatic, `Automatic ones ${after(m)}`);
    const more = list && el('details', { className: 'snap-more', open: unfolded.has(m.id) || automatic.some((x) => x.m.id === edit) }, el('summary', { textContent: some }), list);
    if (more) more.dataset.of = m.id;
    return [...(others.length > 0 ? [listOf(others, `Others ${after(m)}`)] : []), ...(more ? [more] : [])];
  };
  const listOf = (entries, label, ...first) => {
    const ul = el('ul', { className: 'snap-list' }, ...first, ...entries.map((entry, i) => item(entry.parent !== null && entry.parent === entries[i + 1]?.m,
      card(entry), ...branchesOf(entry))));
    ul.setAttribute('aria-label', label);
    return ul;
  };
  const now = current ? [item(true, el('div', { className: 'snap-now' }, el('b', { textContent: 'Current state' }), el('small', { textContent: after(current) })))] : [];
  box.replaceChildren(problem, ...(head ? [head] : []), list.length > 0 ? listOf(lines, 'Snapshots', ...now) : el('p', { className: 'muted', textContent: 'No snapshots of this machine yet.' }));
  // (Once it's in the page.)
  focus?.();
}

// The choice of automatic snapshots of VM `vm` (its record). `note`: what to say about them now; `set(autoSnapshots)`:
// puts the choice into the record.
export function schedulePicker(vm, note, set) {
  const s = scheduleOf(vm);
  const every = el('select', {}, new Option('Off', ''), ...Object.entries(EVERY).map(([value, { text }]) => new Option(text, value)));
  const keep = el('select', {}, ...[...new Set([...KEEP, s?.keep ?? 3])].sort((a, b) => a - b).map((n) => new Option(n === 1 ? 'the last one' : `the last ${n}`, n)));
  const small = el('small');
  every.value = s?.every ?? '';
  keep.value = s?.keep ?? 3;
  const show = () => {
    keep.parentElement.hidden = !every.value;
    small.textContent = [every.value ? 'Taken while the machine runs, if something changed; it pauses for that. One you name or note stays.' : '', note].filter((x) => x).join(' ');
  };
  const box = el('div', { className: 'snap-every' }, el('label', {}, 'Automatic snapshots', every), el('label', {}, 'Keep', keep), small);
  every.onchange = keep.onchange = () => {
    show();
    // (From now on, unless only their number changes.)
    const now = scheduled(every.value, Number(keep.value));
    set(now && s?.every === now.every ? { ...now, since: s.since } : now);
  };
  show();
  return box;
}

// Before the machine goes back to snapshot `m`: what it is now would be lost. `save()` takes a snapshot of that first
// (and throws); null: it can't be. Returns whether to go on, once it's taken if it was wanted.
export function askBack(m, save) {
  const dialog = el('dialog', { className: 'sheet' });
  dialog.setAttribute('role', 'alertdialog');
  dialog.setAttribute('aria-labelledby', 'back-title');
  dialog.setAttribute('aria-describedby', 'back-text');
  const problem = el('div', { className: 'problem', hidden: true });
  problem.setAttribute('role', 'alert');
  const button = (text, cls, onclick) => el('button', { type: 'button', className: `btn ${cls}`, textContent: text, onclick });
  let answer = false;
  const go = () => {
    answer = true;
    dialog.close();
  };
  const first = save && button('Save and go back', 'primary', async () => {
    for (const b of buttons) b.disabled = true;
    problem.hidden = true;
    first.textContent = 'Saving';
    try {
      await save();
      go();
    } catch (e) {
      problem.textContent = `No snapshot was taken: ${e.message}`;
      problem.hidden = false;
      first.textContent = 'Save and go back';
      for (const b of buttons) b.disabled = false;
      first.focus();
    }
  });
  const cancel = button('Cancel', '', () => dialog.close());
  const buttons = [...(first ? [first] : []), button(first ? 'Go back without saving' : 'Go back', 'danger', go), cancel];
  dialog.append(el('div', { className: 'body' }, el('h2', { id: 'back-title', textContent: `Go back to "${titleOf(m)}"?` }),
    el('p', { id: 'back-text', textContent: first ? 'Your current state will be lost. Save it first?' : 'Your current state will be lost: it can\'t be saved now.' }),
    problem, el('div', { className: 'snap-ask row' }, ...buttons)));
  dialog.oncancel = (e) => {
    if (cancel.disabled) e.preventDefault();
  };
  // (A click in it isn't one beside the panel it's asked from, which would close.)
  dialog.onclick = (e) => e.stopPropagation();
  document.body.append(dialog);
  return new Promise((resolve) => {
    dialog.onclose = () => {
      dialog.remove();
      resolve(answer);
    };
    dialog.showModal();
    (first ?? cancel).focus();
  });
}
