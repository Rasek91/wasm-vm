// The clipboard shared with the guest's desktop: text both ways between this device's clipboard
// and the Wayland selection of the desktop image's Weston (build/wasmvm-clipboard.c, a Weston
// module), over the virtio-console's plain port org.wasm-vm.clipboard (worker.js CLIPBOARD_PORT).
//
// The port carries lines (both ways "S <base64 of the UTF-8 text>"; from the guest "R" when the
// module starts, or "R <desktop>" once that desktop is up, and "A" once the page's text is the
// selection). XFCE's end is build/wasmvm-x11-agent.c (the X11 CLIPBOARD selection).
//
// - Copied in the guest (weston-terminal's Ctrl+Shift+C, any client's copy): the text goes onto
//   this device's clipboard where the browser lets the page write it (focused, permitted);
//   otherwise the Clipboard button lights up and its panel has the text, with Copy.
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

const MAX_TEXT = 1 << 20;

const toBase64 = (bytes) => {
  let s = '';
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
};
const fromBase64 = (b64) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));

export class GuestClipboard {
  // `button`: the bar's Clipboard button; `dialog`: its panel; `display()`: the display, if any;
  // `status(text)`: the status line; `onReady(name)`: the guest's module said it's there (once a
  // boot), on desktop `name` (Weston, XFCE).
  constructor({ button, dialog, display, status, onReady = () => {} }) {
    Object.assign(this, { button, dialog, display, status, onReady });
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
    this.port = null;
    this.post = null;
    this.line = '';
    this.isReady = false;
    this.guest = '';
    this.copied = false;
    this.acks = 0;
    this.pasteOnAck = 0;
    this.fromGuest = dialog.querySelector('[name="from-guest"]');
    this.toGuest = dialog.querySelector('[name="to-guest"]');
    this.note = dialog.querySelector('.note');
    button.onclick = () => this.open();
    dialog.querySelector('[name="copy"]').onclick = () => this.copy(true);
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
    this.button.hidden = true;
    this.button.classList.remove('new');
  }

  // The machine stopped.
  stop() {
    this.ready(null, null);
    if (this.dialog.open) this.dialog.close();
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
    if (this.line.length > 2 * MAX_TEXT) this.line = '';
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
    } else if (line.startsWith('S ')) {
      try {
        this.guest = new TextDecoder().decode(fromBase64(line.slice(2)));
      } catch {
        return;
      }
      this.isReady = true;
      this.button.hidden = false;
      this.fromGuest.value = this.guest;
      this.copied = false;
      this.copy(false);
    }
  }

  // The guest's text onto this device's clipboard; where the browser doesn't let the page (not
  // focused, not a user's tap: `tapped`), the button lights up.
  async copy(tapped) {
    const text = this.guest;
    try {
      await navigator.clipboard.writeText(text);
      if (text !== this.guest) return;
      this.copied = true;
      this.button.classList.remove('new');
      this.say(tapped ? 'Copied.' : '');
      this.status(`the guest copied ${text.length} characters: they're on this device's clipboard`);
    } catch {
      if (text !== this.guest) return;
      if (tapped) {
        // The text selected in the field: the browser's own copy (Ctrl+C, the long-press menu).
        this.fromGuest.focus();
        this.fromGuest.select();
        this.say(document.execCommand?.('copy') ? 'Copied.' : 'Select the text and copy it.');
        return;
      }
      this.button.classList.add('new');
      this.status('the guest copied text: the Clipboard button has it');
    }
  }

  open() {
    this.fromGuest.value = this.guest;
    this.say('');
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
