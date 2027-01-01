// The console page's chrome (console.html; main.js wires it to the machine): the theme, the event
// log panel (log.js's entries: `vm-log` events), notices (toasts) for errors, the status line's
// chips, and closing the panels and menus with a click elsewhere. The start page (landing.js)
// uses the theme too.
//
// - theme(): 'dark' (the default) or 'light'; setTheme(name) applies it to the page (the <html>
//   element's data-theme, which theme.css follows), remembers it (localStorage wasm-vm-theme) and
//   tells `onTheme` listeners (main.js: the terminals' colours); themeButton(button) makes a
//   button that switches between them.
// - terminalTheme(): xterm.js's colours for the theme.
// - eventLog(...): the panel; window.vmEventLog: { open(), close(), text(), unread } (for the tests).
// - toast(level, title, text, actions): a notice in the corner for a few seconds.
// - statusChips(element, facts): the chips, every half a second, from facts() (main.js:
//   the engine, vCPUs, RAM, MIPS, disk, uptime).
// - askStart(dialog, question): the question before a link's machine starts (trust.js).
// - fitBar(bar): the header's buttons fit at any width.
// - saveFile(name, blob): a download; fileName(what, extension): its name.
// - dismissable(panel, toggles): `panel` hides at a click outside it, its `toggles` and any dialog, but
//   not at one the page makes itself (a file input's click() for a panel's button, a download's link).
import { logEntries } from './log.js';

const THEME_KEY = 'wasm-vm-theme';
const themeListeners = [];

export function theme() {
  return document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';
}

export function setTheme(name) {
  if (name === 'light') document.documentElement.dataset.theme = 'light';
  else document.documentElement.dataset.theme = 'dark';
  try {
    localStorage.setItem(THEME_KEY, theme());
  } catch {
    // (storage off: for this page only)
  }
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.content = theme() === 'light' ? '#eef1f6' : '#0a0d13';
  for (const f of themeListeners) f(theme());
}

export function onTheme(f) {
  themeListeners.push(f);
}

// A button that switches the theme, its label and icon saying to which.
export function themeButton(button) {
  const show = () => {
    const light = theme() === 'light';
    button.textContent = light ? 'Dark theme' : 'Light theme';
    button.dataset.icon = light ? 'moon' : 'sun';
  };
  button.onclick = () => {
    setTheme(theme() === 'light' ? 'dark' : 'light');
    show();
  };
  onTheme(show);
  show();
}

const DARK_TERMINAL = {
  background: '#06080c', foreground: '#e3e7ee', cursor: '#9fb7ff', cursorAccent: '#06080c', selectionBackground: 'rgba(91, 140, 255, 0.35)',
  black: '#1b1f27', red: '#ff6b6b', green: '#3ddc84', yellow: '#f5c14b', blue: '#6aa1ff', magenta: '#c792ea', cyan: '#5ad4e6', white: '#d0d6e0',
  brightBlack: '#5c6370', brightRed: '#ff8787', brightGreen: '#69f0a5', brightYellow: '#ffd77a', brightBlue: '#8fb8ff', brightMagenta: '#ddb0ff',
  brightCyan: '#86e8f5', brightWhite: '#ffffff',
};
const LIGHT_TERMINAL = {
  background: '#fbfbfd', foreground: '#1d2430', cursor: '#2f6be4', cursorAccent: '#fbfbfd', selectionBackground: 'rgba(47, 107, 228, 0.25)',
  black: '#1d2430', red: '#c62828', green: '#1b7f3b', yellow: '#9a6700', blue: '#1f5fd1', magenta: '#8e3cc8', cyan: '#0f7c8c', white: '#6b7280',
  brightBlack: '#4b5563', brightRed: '#e53935', brightGreen: '#2e9d50', brightYellow: '#b7791f', brightBlue: '#2f6be4', brightMagenta: '#a855f7',
  brightCyan: '#1696a8', brightWhite: '#111827',
};

export function terminalTheme() {
  return theme() === 'light' ? LIGHT_TERMINAL : DARK_TERMINAL;
}

const pad = (n, w = 2) => String(n).padStart(w, '0');
const clock = (t) => {
  const d = new Date(t);
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
};
const stamp = (t) => {
  const d = new Date(t);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${clock(t)}.${pad(d.getMilliseconds(), 3)}`;
};
// An entry as a line of text (the copy, the file).
export const logLine = (e) => `${stamp(e.t)}  ${e.level.toUpperCase().padEnd(5)}  ${e.source}: ${e.text}`;

// The event log panel: every entry of log.js, as they come; a filter (all, warnings and errors,
// errors); Copy and Save; the header's button shows how many errors came while it was closed. An
// error also shows a notice, with a button that opens the log.
export function eventLog({ panel, list, empty, button, copy, save, close, onToggle = () => {} }) {
  let unread = 0;
  const count = button.querySelector('.count');
  const showCount = () => {
    count.hidden = unread === 0;
    count.textContent = String(unread);
    button.title = `${button.title.replace(/ \(\d+ new errors?\)$/, '')}${unread ? ` (${unread} new error${unread === 1 ? '' : 's'})` : ''}`;
  };
  const filter = () => list.dataset.filter ?? 'all';
  const shown = (e) => filter() === 'all' || (filter() === 'warn' ? e.level !== 'info' : e.level === 'error');
  const add = (e) => {
    const li = document.createElement('li');
    li.className = e.level;
    const time = document.createElement('time');
    time.dateTime = new Date(e.t).toISOString();
    time.textContent = clock(e.t);
    time.title = stamp(e.t);
    const src = document.createElement('span');
    src.className = 'src';
    src.textContent = e.source;
    const txt = document.createElement('span');
    txt.className = 'txt';
    txt.textContent = e.text;
    li.append(time, src, txt);
    const atEnd = list.scrollTop + list.clientHeight >= list.scrollHeight - 8;
    list.append(li);
    while (list.children.length > 500) list.firstElementChild.remove();
    empty.hidden = list.children.length > 0;
    if (atEnd) list.scrollTop = list.scrollHeight;
  };
  for (const e of logEntries()) add(e);
  const open = (on) => {
    panel.hidden = !on;
    button.setAttribute('aria-expanded', String(on));
    if (on) {
      unread = 0;
      showCount();
      list.scrollTop = list.scrollHeight;
    }
    onToggle(on);
  };
  let lastToast = { text: null, at: 0 };
  addEventListener('vm-log', ({ detail: e }) => {
    add(e);
    // (An error with the log open is in sight already.)
    if (e.level !== 'error' || !panel.hidden) return;
    unread++;
    showCount();
    // (The same error again and again, e.g. a server that keeps refusing: one notice a minute.)
    const now = performance.now();
    if (e.text === lastToast.text && now - lastToast.at < 60_000) return;
    lastToast = { text: e.text, at: now };
    toast('error', `${e.source}: error`, e.text, [['Show log', () => open(true)]]);
  });
  button.onclick = () => open(panel.hidden);
  close.onclick = () => open(false);
  for (const b of panel.querySelectorAll('[data-filter]')) {
    b.onclick = () => {
      list.dataset.filter = b.dataset.filter;
      for (const o of panel.querySelectorAll('[data-filter]')) {
        o.classList.toggle('on', o === b);
        o.setAttribute('aria-pressed', String(o === b));
      }
    };
  }
  const text = () => logEntries().filter(shown).map(logLine).join('\n');
  copy.onclick = async () => {
    try {
      await navigator.clipboard.writeText(text());
      toast('ok', 'Copied', 'the event log is on the clipboard');
    } catch {
      // (No clipboard permission: select the entries, for Ctrl+C.)
      const range = document.createRange();
      range.selectNodeContents(list);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      toast('warn', 'Select and copy', 'the browser didn\'t let the page copy: the entries are selected, Ctrl+C copies them');
    }
  };
  save.onclick = () => {
    saveFile(fileName('log', 'txt'), new Blob([`${text()}\n`], { type: 'text/plain' }));
  };
  window.vmEventLog = { open: () => open(true), close: () => open(false), text, get unread() {
    return unread;
  } };
  return window.vmEventLog;
}

// A download's name: wasm-vm-<what>-<now>.<extension>.
export const fileName = (what, extension) => `wasm-vm-${what}-${new Date().toISOString().replace(/[:.]/g, '-')}.${extension}`;

// Downloads `blob` as `name`.
export function saveFile(name, blob) {
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(a.href), 60_000);
}

// Keeps all of the bar's buttons in sight at any width, with whichever of them are there: <html>'s
// data-bar (console.css) has as many of these steps as it takes: 1 the power controls as icons, 2
// the other buttons too, 3 the power controls and the tools in menus (in a narrow or low window
// anyway: console.html's script says so before this one runs), 4 more rows.
export function fitBar(bar) {
  const small = matchMedia('(max-width: 1040px), (max-height: 500px)');
  const fits = () => {
    const end = bar.getBoundingClientRect().right - parseFloat(getComputedStyle(bar).paddingRight) + 0.5;
    return [...bar.children].every((c) => getComputedStyle(c).position === 'absolute' || c.getBoundingClientRect().right <= end);
  };
  const fit = () => {
    for (let steps = small.matches ? 3 : 0; steps <= 4; steps++) {
      document.documentElement.dataset.bar = '1 2 3 4'.slice(0, Math.max(0, 2 * steps - 1));
      if (fits()) break;
    }
  };
  let frame = 0;
  const soon = () => {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(fit);
  };
  // (A button that comes, goes or changes its text changes its size.)
  const sizes = new ResizeObserver(soon);
  for (const e of [bar, ...bar.children]) sizes.observe(e);
  small.addEventListener('change', soon);
}

// A notice in the corner: `level` info, ok, warn or error; `actions`: [[label, run], ...]. Returns
// what takes it away.
export function toast(level, title, text, actions = [], ms = level === 'error' ? 12_000 : 5000) {
  const box = document.getElementById('toasts');
  if (!box) return;
  const t = document.createElement('div');
  t.className = `toast ${level}`;
  t.setAttribute('role', level === 'error' ? 'alert' : 'status');
  const body = document.createElement('div');
  const b = document.createElement('b');
  b.textContent = title;
  body.append(b, text);
  const acts = document.createElement('div');
  acts.className = 'acts';
  const dismiss = () => t.remove();
  for (const [label, run] of actions) {
    const button = document.createElement('button');
    button.className = 'btn';
    button.textContent = label;
    button.onclick = () => {
      dismiss();
      run();
    };
    acts.append(button);
  }
  const x = document.createElement('button');
  x.className = 'btn ghost icon';
  x.dataset.icon = 'x';
  x.setAttribute('aria-label', 'Dismiss');
  x.onclick = dismiss;
  acts.prepend(x);
  t.append(body, acts);
  box.append(t);
  while (box.children.length > 3) box.firstElementChild.remove();
  setTimeout(dismiss, ms);
  return dismiss;
}

// The status line's chips: facts() gives [[icon, label, value, title], ...] (value bold).
export function statusChips(element, facts) {
  let key = '';
  const draw = () => {
    const list = facts();
    const k = JSON.stringify(list);
    if (k === key) return;
    key = k;
    element.replaceChildren(...list.map(([icon, label, value, title]) => {
      const chip = document.createElement('span');
      chip.className = 'chip';
      if (icon) chip.dataset.icon = icon;
      if (title) chip.title = title;
      if (value !== undefined && value !== null) {
        const b = document.createElement('b');
        b.textContent = value;
        chip.append(b, label ? ` ${label}` : '');
      } else {
        chip.append(label);
      }
      return chip;
    }));
  };
  draw();
  setInterval(draw, 500);
}

// The question before a link starts something (trust.js linkQuestion's result) in `dialog`
// (console.html's #link). Resolves to 'start', 'own' (start, but without the visitor's files), or ''
// (Cancel, which has the focus, or Esc).
export function askStart(dialog, { runs, network, folder, data, start, files, remembered }) {
  const button = (name) => dialog.querySelector(`button[value="${name}"]`);
  const line = (name, texts) => dialog.querySelector(`[data-link="${name}"]`).replaceChildren(...texts.map((text) => {
    const p = document.createElement('div');
    p.textContent = text;
    return p;
  }));
  line('runs', runs);
  line('network', [network]);
  line('folder', [folder]);
  line('data', data);
  for (const e of dialog.querySelectorAll('.link-data')) e.hidden = data.length === 0;
  button('start').textContent = start;
  line('remembered', remembered.length ? [`You're asked once: Start remembers ${remembered.join(', ')}.`] : []);
  button('own').hidden = !files;
  // (A click meant for the page before, as in a double click that a link opened this with, isn't an answer.)
  for (const name of ['start', 'own']) {
    button(name).disabled = true;
    setTimeout(() => (button(name).disabled = false), 700);
  }
  dialog.returnValue = '';
  dialog.showModal();
  return new Promise((resolve) => dialog.addEventListener('close', () => resolve(dialog.returnValue), { once: true }));
}

// `panel` hides at a visitor's click (or tap) outside it and outside the buttons that toggle it.
export function dismissable(panel, toggles = [], hide = () => (panel.hidden = true)) {
  document.addEventListener('click', (e) => {
    if (!e.isTrusted || panel.hidden || !panel.isConnected) return;
    const path = e.composedPath();
    // (A dialog on top of it isn't outside: one the panel opened, mostly.)
    if (path.includes(panel) || path.some((e) => e.localName === 'dialog') || toggles.some((t) => t && path.includes(t))) return;
    hide();
  });
}
