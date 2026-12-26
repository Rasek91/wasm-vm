// The clipboard shared with the guest's desktop: text both ways between this device's clipboard
// and the Wayland selection of the desktop image's Weston (build/wasmvm-clipboard.c, a Weston
// module), over the virtio-console's plain port org.wasm-vm.clipboard (worker.js CLIPBOARD_PORT).
//
// The port carries lines (both ways "S <base64 of the UTF-8 text>"; from the guest "R" when the
// module starts, or "R <desktop>" once that desktop is up, and "A" once the page's text is the
// selection). XFCE's end is build/wasmvm-x11-agent.c (the X11 CLIPBOARD selection).
//
// - Copied in the guest (weston-terminal's Ctrl+Shift+C, any client's copy): the text goes onto
//   this device's clipboard by itself where CopyRules lets it (any program of the guest can write
//   the port, and what it puts there the visitor pastes somewhere) and the browser too (focused,
//   permitted); otherwise the Clipboard button lights up and its panel has the text, with Copy.
// - To the guest: Ctrl+Shift+V on the display (the browser's own paste event: no permission
//   prompt) makes the host's text the guest's selection, then types Ctrl+Shift+V into the guest,
//   which weston-terminal pastes; the extra keys' Paste does the same while the display has the
//   keyboard. The Clipboard panel: a text field to paste into (or "Paste from this device"), then
//   "Paste in guest" (the same) or "Set guest clipboard" (the selection only).
//
// The button shows once the guest's module said it's there (Weston started: the desktop service
// at boot, or weston.sh; XFCE: once its first terminal is up), so a terminal-only machine never
// shows it; `onReady(name)` runs then, with the desktop's name (main.js: the desktop is up).
//
// window.vmClipboard for the tests: .ready, .guest (the last text from the guest), .copied (it's
// on this device's clipboard), .send(text, paste), .acks (selections the guest set).

const MAX_TEXT = 1 << 20; // bytes; the guest's modules have the same
const MAX_LINE = 2 + Math.ceil(MAX_TEXT / 3) * 4;
// The most copies that go onto this device's clipboard by themselves in any COPIES_MS.
const MAX_COPIES = 5;
const COPIES_MS = 10_000;
const TOLD_MS = 5000;

// Whether what the guest copies goes onto this device's clipboard by itself:
// - only of a machine that `allowed()` says it of: the site's own, or of an origin the visitor
//   accepted, and with no state from a file (main.js);
// - only after the visitor did something on the display (a key, a click, a touch), since the machine
//   started or resumed and since the last such copy: a copy is something a person does there;
// - MAX_COPIES at most in COPIES_MS.
export class CopyRules {
  constructor({ allowed, now = () => performance.now() }) {
    Object.assign(this, { allowed, now, used: false, copies: [] });
  }

  // (The guest can restart its machine itself: the copies still count.)
  started() {
    this.used = false;
  }

  // The visitor did something on the display.
  use() {
    this.used = true;
  }

  // Whether this copy may, which counts it.
  take() {
    const now = this.now();
    this.copies = this.copies.filter((at) => now - at < COPIES_MS);
    if (!this.used || this.copies.length >= MAX_COPIES || !this.allowed()) return false;
    this.used = false;
    this.copies.push(now);
    return true;
  }
}

const toBase64 = (bytes) => {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
};
const fromBase64 = (b64) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));

export class GuestClipboard {
  // `button`: the bar's Clipboard button; `dialog`: its panel; `display()`: the display, if any;
  // `status(text)`: the status line; `onReady(name)`: the guest's module said it's there (once a
  // boot), on desktop `name` (Weston, XFCE); `allowed()`: CopyRules'.
  constructor({ button, dialog, display, status, onReady = () => {}, allowed = () => false }) {
    Object.assign(this, { button, dialog, display, status, onReady });
    this.rules = new CopyRules({ allowed });
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
    this.port = null;
    this.post = null;
    this.line = '';
    this.isReady = false;
    this.guest = '';
    this.shown = ''; // what the panel has of it
    this.copied = false;
    this.toldAt = -Infinity;
    this.acks = 0;
    this.pasteOnAck = 0;
    this.fromGuest = dialog.querySelector('[name="from-guest"]');
    this.toGuest = dialog.querySelector('[name="to-guest"]');
    this.note = dialog.querySelector('.note');
    button.onclick = () => this.open();
    dialog.querySelector('[name="copy"]').onclick = () => this.copyShown();
    dialog.querySelector('[name="read"]').onclick = async () => {
      try {
        this.toGuest.value = await navigator.clipboard.readText();
      } catch {
        this.say('The browser didn\'t let the page read the clipboard: paste into the field (long-press or Ctrl+V).');
        this.toGuest.focus();
      }
    };
    dialog.querySelector('[name="paste"]').onclick = () => {
      this.send(this.toGuest.value, true);
      dialog.close();
    };
    dialog.querySelector('[name="set"]').onclick = () => {
      this.send(this.toGuest.value, false);
      dialog.close();
    };
    dialog.querySelector('[name="close"]').onclick = () => dialog.close();
    dialog.addEventListener('close', () => this.display()?.canvas.focus({ preventScroll: true }));
    const self = this;
    window.vmClipboard = {
      get ready() {
        return self.isReady;
      },
      get guest() {
        return self.guest;
      },
      get copied() {
        return self.copied;
      },
      get acks() {
        return self.acks;
      },
      send: (text, paste = false) => this.send(text, paste),
    };
  }

  // The machine started: the guest's port is `port` (null: none), which `post(message)` reaches.
  // Hidden until the guest's module says it's there.
  ready(port, post) {
    Object.assign(this, { port, post, line: '', isReady: false, pasteOnAck: 0 });
    this.rules.started();
    this.button.hidden = true;
    this.button.classList.remove('new');
  }

  // The machine stopped.
  stop() {
    this.ready(null, null);
    if (this.dialog.open) this.dialog.close();
  }

  // The visitor did something on the display.
  use() {
    this.rules.use();
  }

  // What the guest wrote to the port.
  output(bytes) {
    this.line += this.decoder.decode(bytes, { stream: true });
    let end;
    while ((end = this.line.indexOf('\n')) >= 0) {
      const line = this.line.slice(0, end);
      this.line = this.line.slice(end + 1);
      this.message(line);
    }
    // (A line longer than any the module writes: not one of its.)
    if (this.line.length > MAX_LINE) this.line = '';
  }

  message(line) {
    if (line === 'R' || line.startsWith('R ')) {
      const first = !this.isReady;
      this.isReady = true;
      this.button.hidden = false;
      // (Weston's module says "R", the X11 agent "R <desktop>".)
      if (first) this.onReady(line.slice(2) || 'Weston');
    } else if (line === 'A') {
      this.acks++;
      if (this.pasteOnAck > 0) {
        this.pasteOnAck--;
        this.display()?.pasteKeys();
      }
    } else if (line.startsWith('S ') && line.length <= MAX_LINE) {
      let text;
      try {
        text = new TextDecoder().decode(fromBase64(line.slice(2)));
      } catch {
        return;
      }
      this.isReady = true;
      this.button.hidden = false;
      // (Nothing to take, and it would empty this device's clipboard.)
      if (!text) return;
      const again = this.copied && text === this.guest;
      const may = this.rules.take();
      // (A clipboard manager in the guest says a copy again.)
      if (again && !may) return;
      this.guest = text;
      this.copied = false;
      if (may) this.copy();
      else this.offer();
    }
  }

  // The guest's text onto this device's clipboard; the browser may not let the page (not focused).
  async copy() {
    const text = this.guest;
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      if (text === this.guest) this.offer();
      return;
    }
    if (text === this.guest) this.taken(text);
  }

  // The guest's text waits behind the button. (Said now and then only: a guest could copy without end.)
  offer() {
    this.button.classList.add('new');
    // (What the panel shows stays while it's open: the visitor reads it and then copies that.)
    if (this.dialog.open) this.say('The guest has copied something else since: close this and open it again to see it.');
    const now = performance.now();
    if (now - this.toldAt < TOLD_MS) return;
    this.toldAt = now;
    this.status('the guest copied text: the Clipboard button has it');
  }

  // `text` is on this device's clipboard.
  taken(text) {
    if (text === this.guest) {
      this.copied = true;
      this.button.classList.remove('new');
    }
    this.status(`the guest copied ${text.length} characters: they're on this device's clipboard`);
  }

  // The panel's "Copy to this device".
  async copyShown() {
    const text = this.shown;
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      // The text selected in the field: the browser's own copy (Ctrl+C, the long-press menu).
      this.fromGuest.focus();
      this.fromGuest.select();
      if (!document.execCommand?.('copy')) {
        this.say('Select the text and copy it.');
        return;
      }
    }
    this.say('Copied.');
    this.taken(text);
  }

  open() {
    this.fromGuest.value = this.shown = this.guest;
    this.say(this.guest && !this.copied ? 'What the guest copied isn\'t on this device\'s clipboard yet: "Copy to this device" puts it there.' : '');
    this.button.classList.remove('new');
    if (!this.dialog.open) this.dialog.showModal();
  }

  say(text) {
    this.note.textContent = text;
  }

  // `text` becomes the guest's selection; `paste`: then Ctrl+Shift+V goes to the guest (once the
  // module says the selection is set). False if the guest's module isn't there.
  send(text, paste) {
    if (!this.isReady || this.port === null || !this.post) return false;
    const bytes = this.encoder.encode(text);
    if (bytes.length > MAX_TEXT) {
      this.status(`the text is too long for the guest's clipboard (${bytes.length} bytes, at most ${MAX_TEXT})`, true);
      return false;
    }
    if (paste) this.pasteOnAck++;
    this.post({ type: 'console-input', port: this.port, bytes: this.encoder.encode(`S ${toBase64(bytes)}\n`) });
    return true;
  }
}
