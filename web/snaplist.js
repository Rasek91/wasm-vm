// A machine's snapshots as a list, the newest first: the console's Snapshots panel (main.js) and the start
// page's dialog (vmlist.js). Each has its picture (what the display or the terminal showed), name, date, what
// it's of, and note, with the buttons its page gives it, Name and note, which changes these two in place,
// and Delete.
//
// Names and notes are the visitor's or a file's, the pictures the guest's: they're only ever text
// (textContent), or an <img> of a checked data: URL (snapinfo.js).
import { noteOf, pictureOf, textOf, titleOf } from './snapinfo.js';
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

// Fills `box` with `list` (their meta.json). `buttons(m)`: [{ text, title, disabled, run }] of one; `label(m,
// { name, note })` and `remove(m)` do what they say (and throw), then `changed()` runs; `edit`: the id of the
// one whose name is asked for at once.
export function showSnapshotList(box, list, { buttons, label, remove, changed, edit = null }) {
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
  const item = (m) => {
    const name = titleOf(m);
    const li = el('li', { className: 'snap-item' });
    li.dataset.id = m.id;
    const button = ({ text, title = '', disabled = false, run }, cls = '') => {
      const b = el('button', { type: 'button', className: `btn ${cls}`, textContent: text, title, disabled, onclick: run });
      b.setAttribute('aria-label', `${text}: ${name}`);
      return b;
    };
    const show = () => {
      const about = el('div', { className: 'snap-about' }, el('b', { textContent: name, dir: 'auto' }), el('small', { textContent: factsOf(m) }));
      const note = noteOf(m);
      if (note) about.append(el('p', { textContent: note, dir: 'auto' }));
      // (An automatic one goes by itself once the machine ran on.)
      const change = m.auto ? [] : [button({ text: 'Name and note', run: () => ask() }, 'snap-edit')];
      const del = button({ text: 'Delete', run: async () => {
        if (confirm(`Delete the snapshot "${name}"? ${m.disksOnly ? 'The disk as it was then' : 'The machine and its disk as they were then'} can't be brought back after that.`) &&
          (await attempt(() => remove(m)))) changed();
      } }, 'danger');
      about.append(el('div', { className: 'row' }, ...buttons(m).map((b) => button(b)), ...change, del));
      li.replaceChildren(pictureBox(m), about);
    };
    const ask = () => {
      const input = el('input', { maxLength: MAX_NAME, value: nameText(`${m.name ?? ''}`), placeholder: name, spellcheck: false, autocomplete: 'off' });
      const area = el('textarea', { maxLength: MAX_NOTE, value: noteOf(m), rows: 3 });
      const back = () => {
        show();
        li.querySelector('.snap-edit')?.focus();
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
      li.replaceChildren(pictureBox(m), form);
      input.select();
      input.focus();
      return input;
    };
    show();
    if (m.id === edit) focus = ask;
    return li;
  };
  box.replaceChildren(problem, el('ul', { className: 'snap-list' }, ...list.map(item)));
  // (Once it's in the page.)
  focus?.();
}
