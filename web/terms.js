// The page's extra terminals: "+ Terminal" in the tab strip above the terminal opens another
// xterm.js terminal on the next of the guest's virtio-console ports (engine/dev/virtio/console.zig:
// hvc0, then hvc1), and the tabs switch between them and the main console (the PL011, ttyAMA0).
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
// shows tab i (0 the console), .text(port) what the guest wrote to the port, .active the tab shown.
import { Terminal } from './vendor/xterm.mjs';

const KEEP_BYTES = 64 << 10;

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
  // `main`: the console's terminal in `mainBox`; `strip`: the tab strip; `options`: the terminals'
  // xterm.js options; `typed(text)`: what a key typed becomes (the extra keys' modifiers).
  constructor({ main, mainBox, strip, options, typed }) {
    Object.assign(this, { main, mainBox, strip, options, typed });
    this.encoder = new TextEncoder();
    this.ports = 0;
    this.post = null;
    // Per port: { term, box, tab } once open; what came before (`kept`), what the guest wrote (`text`).
    this.open_ = [];
    this.kept = [];
    this.texts = [];
    this.decoders = [];
    this.current = 0; // 0 the console, i the i-th terminal opened
    this.tabs = [{ term: main, box: mainBox, tab: strip.querySelector('[data-tab="0"]') }];
    this.tabs[0].tab.onclick = () => this.select(0);
    this.addButton = strip.querySelector('[data-new]');
    this.addButton.onclick = () => this.open();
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
      get active() {
        return self.current;
      },
    };
  }

  // The machine has `ports` extra terminals (0: none), which `post(message)` reaches (vCPU 0's
  // worker). A machine started again (Power on) has new gettys: the open terminals get an Enter.
  ready(ports, post) {
    this.ports = ports;
    this.post = post;
    this.strip.hidden = ports === 0;
    this.addButton.hidden = this.tabs.length - 1 >= ports;
    for (let p = 0; p < this.open_.length; p++) this.send(p, '\r');
  }

  // The terminal shown, which the extra keys type into.
  active() {
    return this.tabs[this.current].term;
  }

  output(port, bytes) {
    this.texts[port] = (this.texts[port] ?? '') + (this.decoders[port] ??= new TextDecoder()).decode(bytes, { stream: true });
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
    box.className = 'terminal extra';
    box.hidden = true;
    this.tabs[this.tabs.length - 1].box.after(box);
    const term = new Terminal({ ...this.options, convertEol: false });
    term.open(box);
    clipboardKeys(term);
    term.onData((text) => this.send(port, this.typed(text)));
    term.onBinary((text) => this.post?.({ type: 'console-input', port, bytes: Uint8Array.from(text, (c) => c.charCodeAt(0)) }));
    const tab = document.createElement('button');
    tab.textContent = `hvc${port}`;
    tab.title = `A shell on the guest's terminal hvc${port} (virtio-console)`;
    const index = this.tabs.length;
    tab.onclick = () => this.select(index);
    this.addButton.before(tab);
    this.open_[port] = { term, box, tab };
    this.tabs.push({ term, box, tab });
    this.addButton.hidden = this.tabs.length - 1 >= this.ports;
    this.resizer.observe(box);
    this.select(index);
    if (this.kept[port]) term.write(this.kept[port]);
    this.kept[port] = null;
    // The getty waits for an Enter (getty -w), so the login starts now.
    this.send(port, '\r');
    return port;
  }

  select(index) {
    if (!this.tabs[index]) return;
    this.current = index;
    for (const [i, t] of this.tabs.entries()) {
      t.box.hidden = i !== index;
      t.tab.classList.toggle('on', i === index);
      t.tab.setAttribute('aria-selected', String(i === index));
    }
    const t = this.tabs[index];
    requestAnimationFrame(() => {
      fitXterm(t.term, t.box);
      t.term.focus();
    });
  }
}
