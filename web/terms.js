// The console page's views (console.html's tab strip): the screen (the display, when the machine
// has one), the console (the PL011, ttyAMA0) and the extra terminals. "New terminal" in the strip's
// + menu opens another xterm.js terminal on the next of the guest's virtio-console ports
// (engine/dev/virtio/console.zig: hvc0, then hvc1), and the tabs switch between them. Every tab
// closes (its x, or Delete on it) and the + menu opens it again: a closed terminal keeps its
// session and what it showed, a closed screen keeps the display running (an auto display keeps its
// mode). With a screen, "Split" shows it above the terminal (the default), else one view at a time;
// with every view closed the page says how to open one. The tabs take the keyboard: Left and
// Right (Home, End) move between them, Delete closes one.
// The demo images run a getty on each port that logs root in at the first Enter, which the page
// types when it opens the terminal (build/demo-image.sh), so a guest whose terminal nobody opened
// spends nothing on it. What the guest writes to a port before its terminal is open is kept (the
// last 64 KiB) and shown when it opens. The extra keys (main.js) type into the active terminal.
// Not in check mode, nor for a bare program: the machine has no virtio-console there (worker.js),
// and the strip stays hidden.
//
// The virtio-console takes the guest's writes in bulk (a whole write() per notification) where
// the PL011 takes a byte per register write, so a lot of output prints several times faster here.
//
// window.vmTerminals for the tests: .open() opens the next terminal (its port, or null), .select(i)
// shows tab i (0 the console), .text(port) what the guest wrote to the port, .active the tab shown,
// .close(i) and .reopen(i) a terminal's tab, .closeScreen() and .openScreen(), .views() what is open
// and shown.
import { Terminal } from './vendor/xterm.mjs';

const KEEP_BYTES = 64 << 10;
// What each port's text keeps (characters).
const TEXT_CHARS = 8192;

// Fits terminal `t` to its box `box` in whole cells, leaving room for the scrollbar (as xterm.js's
// fit addon does it), unless the box is hidden.
export function fitXterm(t, box) {
  if (box.hidden || box.offsetParent === null) return;
  const cell = t._core?._renderService?.dimensions?.css?.cell;
  if (!cell?.width || !cell?.height) return;
  const style = getComputedStyle(box);
  const scrollbar = t.options.scrollback === 0 ? 0 : (t.options.overviewRuler?.width || 14);
  const cols = Math.max(2, Math.floor((parseFloat(style.width) - scrollbar) / cell.width));
  const rows = Math.max(1, Math.floor(parseFloat(style.height) / cell.height));
  if (!(cols > 0 && rows > 0) || (cols === t.cols && rows === t.rows)) return;
  t.resize(cols, rows);
  // xterm.js brings its scroll area to the new size only in the next frame, and its scrollToBottom()
  // scrolls by lines from where the scroll area is: before that it can stop lines above the bottom,
  // the prompt hidden. So after that frame, to the bottom line itself (scrollToBottom(true)).
  t.scrollToBottom();
  requestAnimationFrame(() => requestAnimationFrame(() => t._core.scrollToBottom(true)));
}

// Ctrl+Shift+C copies the selection and Ctrl+Shift+V pastes, as in other terminals; Ctrl+C is still
// ^C. Copying through the clipboard API (or, without it, the copy event xterm.js answers with the
// selection); pasting is the browser's own paste event (Ctrl+Shift+V is paste as plain text),
// which xterm.js types in, without a clipboard permission prompt.
export function clipboardKeys(t) {
  t.attachCustomKeyEventHandler((e) => {
    if (!e.ctrlKey || !e.shiftKey || e.altKey || e.metaKey || (e.code !== 'KeyC' && e.code !== 'KeyV')) return true;
    if (e.type === 'keydown' && e.code === 'KeyC') {
      e.preventDefault(); // (not DevTools' inspector)
      const text = t.getSelection();
      if (text) navigator.clipboard?.writeText(text).catch(() => document.execCommand('copy')) ?? document.execCommand('copy');
    }
    return false;
  });
}

export class Terminals {
  // `main`: the console's terminal in `mainBox`; `strip`: the tab strip (#tabs); `options`: the
  // terminals' xterm.js options; `typed(text)`: what a key typed becomes (the extra keys'
  // modifiers); `panes`: the views' box (#panes), `area` the display's (#display), `empty` what
  // shows with every view closed.
  constructor({ main, mainBox, strip, options, typed, panes, area, empty }) {
    Object.assign(this, { main, mainBox, strip, options, typed, panes, area, empty });
    this.encoder = new TextEncoder();
    this.ports = 0;
    this.post = null;
    // Per port: { term, box, tab } once open; what came before (`kept`), what the guest wrote (`text`).
    this.open_ = [];
    this.kept = [];
    this.texts = [];
    this.received = [];
    this.decoders = [];
    this.current = 0; // the terminal shown: 0 the console, i the i-th terminal opened
    this.view = 'term'; // one view at a time: the terminal ('term') or the screen ('screen')
    this.split = true;
    this.scroll = strip.querySelector('.tabs-scroll');
    this.menu = strip.querySelector('#tab-menu');
    this.addButton = strip.querySelector('[data-new]');
    this.splitButton = strip.querySelector('#split');
    const wrap = strip.querySelector('[data-view="0"]');
    this.tabs = [{ term: main, box: mainBox, wrap, tab: wrap.querySelector('[role="tab"]'), shown: true, name: 'Console', what: 'Console (ttyAMA0)' }];
    const screenWrap = strip.querySelector('[data-view="screen"]');
    this.screen = { wrap: screenWrap, tab: screenWrap.querySelector('[role="tab"]'), exists: false, shown: true };
    this.tabs[0].tab.onclick = () => this.select(0);
    wrap.querySelector('.x').onclick = () => this.close(0);
    this.screen.tab.onclick = () => this.selectScreen();
    screenWrap.querySelector('.x').onclick = () => this.closeScreen();
    this.addButton.onclick = (e) => {
      e.stopPropagation();
      this.toggleMenu();
    };
    this.splitButton.onclick = () => {
      this.split = !this.split;
      this.layout(true);
    };
    this.scroll.addEventListener('keydown', (e) => this.key(e));
    this.menu.addEventListener('keydown', (e) => this.menuKey(e));
    document.addEventListener('click', (e) => {
      if (!this.menu.hidden && !e.composedPath().includes(this.menu)) this.toggleMenu(false);
    });
    this.resizer = new ResizeObserver((entries) => {
      for (const e of entries) {
        const tab = this.tabs.find((t) => t.box === e.target);
        if (tab && tab.term !== this.main) requestAnimationFrame(() => fitXterm(tab.term, tab.box));
      }
    });
    const self = this;
    window.vmTerminals = {
      open: () => this.open(),
      select: (i) => this.select(i),
      text: (port) => this.texts[port] ?? '',
      close: (i) => this.close(i),
      reopen: (i) => this.select(i),
      closeScreen: () => this.closeScreen(),
      openScreen: () => this.selectScreen(),
      views: () => this.views(),
      get active() {
        return self.current;
      },
    };
    this.layout();
  }

  // The machine has `ports` extra terminals (0: none), which `post(message)` reaches (vCPU 0's
  // worker). A machine started again (Power on) has new gettys: the open terminals get an Enter,
  // and what the old machine wrote to a port nobody opened is gone.
  ready(ports, post) {
    this.ports = ports;
    this.post = post;
    for (let p = 0; p < this.open_.length; p++) this.send(p, '\r');
    for (let p = this.open_.length; p < this.kept.length; p++) this.kept[p] = null;
    this.layout();
  }

  // Whether the machine has a screen (the display): its tab, shown above the terminal at first.
  setScreen(on) {
    this.screen.exists = on;
    if (on) this.area.hidden = false;
    this.layout();
  }

  // The terminal shown, which the extra keys type into.
  active() {
    return this.tabs[this.current].term;
  }

  // A port no terminal has been opened on (the last one), for a command of the page's own
  // (main.js: the power controls ask the guest for its poweroff there), or null.
  freePort() {
    return this.ports > this.open_.length ? this.ports - 1 : null;
  }

  output(port, bytes) {
    // (The last few KB as text, for the page's own commands: main.js's power controls.)
    const more = (this.decoders[port] ??= new TextDecoder()).decode(bytes, { stream: true });
    const text = (this.texts[port] ?? '') + more;
    this.texts[port] = text.length > TEXT_CHARS ? text.slice(-TEXT_CHARS) : text;
    this.received[port] = (this.received[port] ?? 0) + more.length;
    const o = this.open_[port];
    if (o) {
      o.term.write(bytes);
      return;
    }
    const kept = this.kept[port] ?? new Uint8Array(0);
    const joined = new Uint8Array(Math.min(kept.length + bytes.length, KEEP_BYTES));
    const all = new Uint8Array(kept.length + bytes.length);
    all.set(kept);
    all.set(bytes, kept.length);
    joined.set(all.subarray(all.length - joined.length));
    this.kept[port] = joined;
  }

  send(port, text) {
    this.post?.({ type: 'console-input', port, bytes: this.encoder.encode(text) });
  }

  // Opens the next port's terminal and shows it; returns the port, or null if all are open.
  open() {
    const port = this.open_.length;
    if (port >= this.ports) return null;
    const box = document.createElement('div');
    box.className = 'terminal extra term';
    box.hidden = true;
    this.tabs[this.tabs.length - 1].box.after(box);
    const term = new Terminal({ ...this.options, convertEol: false });
    term.open(box);
    clipboardKeys(term);
    term.onData((text) => this.send(port, this.typed(text)));
    term.onBinary((text) => this.post?.({ type: 'console-input', port, bytes: Uint8Array.from(text, (c) => c.charCodeAt(0)) }));
    const index = this.tabs.length;
    const name = `hvc${port}`;
    const wrap = document.createElement('div');
    wrap.className = 'tab';
    wrap.dataset.view = String(index);
    const tab = document.createElement('button');
    tab.setAttribute('role', 'tab');
    tab.dataset.tab = String(index);
    tab.dataset.icon = 'terminal';
    tab.tabIndex = -1;
    tab.textContent = name;
    tab.title = `A shell on the guest's terminal ${name} (virtio-console)`;
    tab.onclick = () => this.select(index);
    const x = document.createElement('button');
    x.className = 'x';
    x.dataset.icon = 'x';
    x.tabIndex = -1;
    x.setAttribute('aria-label', `Close ${name}`);
    x.title = `Close ${name} (its shell goes on; the + menu opens it again)`;
    x.onclick = () => this.close(index);
    wrap.append(tab, x);
    this.scroll.append(wrap);
    this.open_[port] = { term, box, tab };
    this.tabs.push({ term, box, wrap, tab, shown: true, name, what: `${name} (its shell goes on)` });
    this.resizer.observe(box);
    this.select(index);
    if (this.kept[port]) term.write(this.kept[port]);
    this.kept[port] = null;
    // The getty waits for an Enter (getty -w), so the login starts now; again every 3 s while the
    // port shows nothing but those Enters (opened while the guest still boots: its getty isn't
    // there yet), for 2 min.
    this.send(port, '\r');
    const from = this.received[port] ?? 0;
    let tries = 0;
    const wake = setInterval(() => {
      const n = Math.min(TEXT_CHARS, (this.received[port] ?? 0) - from);
      const fresh = n > 0 ? (this.texts[port] ?? '').slice(-n) : '';
      if (/\S/.test(fresh) || ++tries > 40 || !this.open_[port]) clearInterval(wake);
      else this.send(port, '\r');
    }, 3000);
    return port;
  }

  // Shows terminal tab `index` (opening it again if it was closed).
  select(index) {
    const t = this.tabs[index];
    if (!t) return;
    t.shown = true;
    this.current = index;
    this.view = 'term';
    this.layout(true);
  }

  selectScreen() {
    if (!this.screen.exists) return;
    this.screen.shown = true;
    this.view = 'screen';
    this.layout(true);
  }

  close(index) {
    const t = this.tabs[index];
    if (!t || !t.shown) return;
    t.shown = false;
    if (index === this.current) {
      // The nearest terminal still open, else none (the screen alone, or nothing).
      const next = [...this.tabs.keys()].filter((i) => this.tabs[i].shown).sort((a, b) => Math.abs(a - index) - Math.abs(b - index))[0];
      if (next !== undefined) this.current = next;
      else this.view = 'screen';
    }
    this.layout(true);
  }

  closeScreen() {
    if (!this.screen.exists || !this.screen.shown) return;
    this.screen.shown = false;
    this.view = 'term';
    this.layout(true);
  }

  // What is open and what is shown: { screen: null|{ open, shown }, terminals: [{ name, open, shown }], split }.
  views() {
    const s = this.state();
    return { screen: this.screen.exists ? { open: this.screen.shown, shown: s.screen } : null,
      terminals: this.tabs.map((t, i) => ({ name: t.name, open: t.shown, shown: s.term === i })), split: this.split && s.screen && s.term !== null };
  }

  // What to show: the screen (bool) and the terminal (its index, or null).
  state() {
    const t = this.tabs[this.current];
    const termOpen = !!t?.shown;
    const screenOpen = this.screen.exists && this.screen.shown;
    if (screenOpen && termOpen) {
      if (this.split) return { screen: true, term: this.current };
      return this.view === 'screen' ? { screen: true, term: null } : { screen: false, term: this.current };
    }
    return { screen: screenOpen, term: termOpen ? this.current : null };
  }

  // Shows what state() says; `focus`: and puts the keyboard there.
  layout(focus = false) {
    const s = this.state();
    for (const [i, t] of this.tabs.entries()) {
      t.box.hidden = i !== s.term;
      t.wrap.hidden = !t.shown;
      const selected = i === s.term && !(this.view === 'screen' && s.screen && this.split);
      t.tab.classList.toggle('on', i === s.term);
      t.tab.setAttribute('aria-selected', String(selected));
      t.wrap.classList.toggle('shown', i === s.term);
    }
    const sc = this.screen;
    sc.wrap.hidden = !(sc.exists && sc.shown);
    if (sc.exists) this.area.classList.toggle('closed', !s.screen);
    const screenSelected = s.screen && (s.term === null || this.view === 'screen');
    sc.tab.setAttribute('aria-selected', String(screenSelected));
    sc.wrap.classList.toggle('shown', s.screen);
    this.panes.classList.toggle('split', s.screen && s.term !== null);
    this.splitButton.hidden = !(sc.exists && sc.shown && this.tabs.some((t) => t.shown));
    this.splitButton.setAttribute('aria-pressed', String(this.split));
    const nothing = !s.screen && s.term === null;
    this.empty.hidden = !nothing;
    if (nothing) this.emptyActions();
    // The keyboard moves between the tabs: only the selected one is in the Tab order.
    const tabs = this.visibleTabs();
    const sel = tabs.find((b) => b.getAttribute('aria-selected') === 'true') ?? tabs[0];
    for (const b of tabs) b.tabIndex = b === sel ? 0 : -1;
    if (s.term !== null) {
      const t = this.tabs[s.term];
      requestAnimationFrame(() => {
        fitXterm(t.term, t.box);
        if (focus && !(this.view === 'screen' && s.screen)) t.term.focus();
      });
    }
    if (focus && s.screen && (this.view === 'screen' || s.term === null)) requestAnimationFrame(() => document.getElementById('screen')?.focus({ preventScroll: true }));
  }

  visibleTabs() {
    return [...this.scroll.querySelectorAll('[role="tab"]')].filter((b) => !b.parentElement.hidden);
  }

  // What the + menu (and the page with every view closed) offers: [label, icon, run].
  offers() {
    const items = [];
    if (this.ports > this.open_.length) items.push([`New terminal (hvc${this.open_.length})`, 'plus', () => this.open()]);
    if (this.screen.exists && !this.screen.shown) items.push(['Screen', 'screen', () => this.selectScreen()]);
    for (const [i, t] of this.tabs.entries()) if (!t.shown) items.push([t.what, 'terminal', () => this.select(i)]);
    return items;
  }

  toggleMenu(open = this.menu.hidden) {
    this.menu.hidden = !open;
    this.addButton.setAttribute('aria-expanded', String(open));
    if (!open) return;
    const items = this.offers();
    this.menu.replaceChildren(...items.map(([label, icon, run]) => {
      const b = document.createElement('button');
      b.className = 'btn';
      b.setAttribute('role', 'menuitem');
      b.dataset.icon = icon;
      b.textContent = label;
      b.onclick = (e) => {
        e.stopPropagation();
        this.toggleMenu(false);
        run();
      };
      return b;
    }));
    if (items.length === 0) {
      const hint = document.createElement('div');
      hint.className = 'hint';
      hint.textContent = this.ports === 0 ? 'Everything is open (this machine has no more terminals)' : 'Everything is open: both of the guest\'s terminals and every view';
      this.menu.append(hint);
    }
    const r = this.addButton.getBoundingClientRect();
    const s = this.strip.getBoundingClientRect();
    this.menu.style.left = `${Math.max(4, Math.min(r.left - s.left, s.width - 240))}px`;
    this.menu.querySelector('button')?.focus();
  }

  emptyActions() {
    const box = this.empty.querySelector('#empty-actions');
    box.replaceChildren(...this.offers().map(([label, icon, run]) => {
      const b = document.createElement('button');
      b.className = 'btn';
      b.dataset.icon = icon;
      b.textContent = label;
      b.onclick = run;
      return b;
    }));
  }

  // The tabs' keys: Left and Right, Home and End move to a tab and show it, Delete closes it.
  key(e) {
    const tabs = this.visibleTabs();
    const at = tabs.indexOf(document.activeElement);
    if (at < 0) return;
    let to = null;
    if (e.key === 'ArrowRight') to = (at + 1) % tabs.length;
    else if (e.key === 'ArrowLeft') to = (at - 1 + tabs.length) % tabs.length;
    else if (e.key === 'Home') to = 0;
    else if (e.key === 'End') to = tabs.length - 1;
    else if (e.key === 'Delete' || e.key === 'Backspace') {
      e.preventDefault();
      tabs[at].parentElement.querySelector('.x').click();
      this.visibleTabs()[Math.min(at, this.visibleTabs().length - 1)]?.focus();
      return;
    } else return;
    e.preventDefault();
    const b = tabs[to];
    if (b.dataset.tab === 'screen') {
      this.screen.shown = true;
      this.view = 'screen';
    } else {
      this.current = Number(b.dataset.tab);
      this.view = 'term';
    }
    this.layout(false);
    b.focus();
  }

  menuKey(e) {
    const items = [...this.menu.querySelectorAll('button')];
    const at = items.indexOf(document.activeElement);
    if (e.key === 'Escape') {
      e.preventDefault();
      this.toggleMenu(false);
      this.addButton.focus();
    } else if ((e.key === 'ArrowDown' || e.key === 'ArrowUp') && items.length > 0) {
      e.preventDefault();
      items[(at + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length].focus();
    }
  }
}
