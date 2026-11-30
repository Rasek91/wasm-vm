// The display: a virtio-gpu (2D, one scanout) whose resources live in the engine
// (dev/virtio/gpu.zig), shown on a canvas, and three virtio-input devices (dev/virtio/input.zig) fed
// from the page's DOM events: a keyboard, a tablet (absolute pointer: where the pointer is on the
// canvas) and a mouse (relative, while the pointer is locked to the canvas).
//
// The page gets it from its URL's fragment:
//   #display=1|<width>x<height>|auto
// - 1: 1024x768; <width>x<height>: that mode (64x64 to 2560x1600); auto: the size of the page's
//   display area, and again whenever the window is resized (the guest's driver picks it up).
// Without #display= the guest has no display and no input devices, and nothing changes.
//
// Main thread (Display): every animation frame it looks at what the engine shares in the memory
// (gpu.zig Display): when the serial changed, it takes the damaged rectangle under the display's
// spinlock and copies those rows (already RGBA) from the resource's pixels to an ImageData, and puts
// that on the canvas. The guest's cursor is a second canvas on top. Keys (KeyboardEvent.code mapped
// to evdev codes), pointer moves, buttons and the wheel go to vCPU 0's worker as batches of evdev
// events; the "lock mouse" button locks the pointer to the canvas, and moves are relative then.
// vCPU 0's worker (DisplayHost): attaches the devices and hands the batches to the engine.

const DEFAULT_WIDTH = 1024;
const DEFAULT_HEIGHT = 768;
const MIN_MODE = 64;
const MAX_WIDTH = 2560;
const MAX_HEIGHT = 1600;
const CURSOR = 64;
const ABS_MAX = 32767;
const RESIZE_MS = 300;

// Event types and codes (include/uapi/linux/input-event-codes.h).
const EV_SYN = 0;
const EV_KEY = 1;
const EV_REL = 2;
const EV_ABS = 3;
const SYN = [EV_SYN, 0, 0];
const REL_X = 0;
const REL_Y = 1;
const REL_HWHEEL = 6;
const REL_WHEEL = 8;
const ABS_X = 0;
const ABS_Y = 1;
// PointerEvent.button: left, middle, right, back, forward.
const BUTTONS = [0x110, 0x112, 0x111, 0x113, 0x114];

// KeyboardEvent.code to evdev key codes (the layout is the guest's).
const KEYS = {
  Escape: 1, Digit1: 2, Digit2: 3, Digit3: 4, Digit4: 5, Digit5: 6, Digit6: 7, Digit7: 8, Digit8: 9, Digit9: 10,
  Digit0: 11, Minus: 12, Equal: 13, Backspace: 14, Tab: 15, KeyQ: 16, KeyW: 17, KeyE: 18, KeyR: 19, KeyT: 20,
  KeyY: 21, KeyU: 22, KeyI: 23, KeyO: 24, KeyP: 25, BracketLeft: 26, BracketRight: 27, Enter: 28, ControlLeft: 29,
  KeyA: 30, KeyS: 31, KeyD: 32, KeyF: 33, KeyG: 34, KeyH: 35, KeyJ: 36, KeyK: 37, KeyL: 38, Semicolon: 39,
  Quote: 40, Backquote: 41, ShiftLeft: 42, Backslash: 43, KeyZ: 44, KeyX: 45, KeyC: 46, KeyV: 47, KeyB: 48,
  KeyN: 49, KeyM: 50, Comma: 51, Period: 52, Slash: 53, ShiftRight: 54, NumpadMultiply: 55, AltLeft: 56,
  Space: 57, CapsLock: 58, F1: 59, F2: 60, F3: 61, F4: 62, F5: 63, F6: 64, F7: 65, F8: 66, F9: 67, F10: 68,
  NumLock: 69, ScrollLock: 70, Numpad7: 71, Numpad8: 72, Numpad9: 73, NumpadSubtract: 74, Numpad4: 75,
  Numpad5: 76, Numpad6: 77, NumpadAdd: 78, Numpad1: 79, Numpad2: 80, Numpad3: 81, Numpad0: 82,
  NumpadDecimal: 83, IntlBackslash: 86, F11: 87, F12: 88, IntlRo: 89, Convert: 92, KanaMode: 93,
  NonConvert: 94, NumpadEnter: 96, ControlRight: 97, NumpadDivide: 98, PrintScreen: 99, AltRight: 100,
  Home: 102, ArrowUp: 103, PageUp: 104, ArrowLeft: 105, ArrowRight: 106, End: 107, ArrowDown: 108,
  PageDown: 109, Insert: 110, Delete: 111, AudioVolumeMute: 113, AudioVolumeDown: 114, AudioVolumeUp: 115,
  NumpadEqual: 117, Pause: 119, NumpadComma: 121, Lang1: 122, Lang2: 123, IntlYen: 124, MetaLeft: 125,
  MetaRight: 126, ContextMenu: 127, F13: 183, F14: 184, F15: 185, F16: 186, F17: 187, F18: 188, F19: 189,
  F20: 190, F21: 191, F22: 192, F23: 193, F24: 194,
};

// gpu.zig Display, as u32 indexes (and the cursor image's byte offset).
const LOCK = 0;
const SERIAL = 1;
const POOL = 2;
const ENABLED = 3;
const PIXELS = 4;
const WIDTH = 5;
const HEIGHT = 6;
const STRIDE = 7;
const DIRTY = 8; // x0, y0, x1, y1
const CURSOR_VISIBLE = 12;
const CURSOR_X = 13;
const CURSOR_Y = 14;
const HOT_X = 15;
const HOT_Y = 16;
const CURSOR_SERIAL = 17;
const MODE_WIDTH = 18;
const MODE_HEIGHT = 19;
const FLUSHES = 20;
const CURSOR_IMAGE = 128;

// The page's display from its URL fragment, or null without #display=. `auto` takes its size from
// the page later (Display.fitMode).
export function displayOptions(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const display = params.get('display');
  if (display === null) return null;
  if (display === '1' || display === '') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: false };
  if (display === 'auto') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: true };
  const m = /^(\d+)x(\d+)$/.exec(display);
  const width = Number(m?.[1]);
  const height = Number(m?.[2]);
  if (!m || !validMode(width, height)) {
    throw new Error(`#display= must be 1, auto or <width>x<height> (${MIN_MODE}x${MIN_MODE} to ${MAX_WIDTH}x${MAX_HEIGHT}), not ${display}`);
  }
  return { width, height, auto: false };
}

function validMode(width, height) {
  return width >= MIN_MODE && height >= MIN_MODE && width <= MAX_WIDTH && height <= MAX_HEIGHT;
}

// The mode that fills a `width` x `height` area: Linux's driver makes CVT modes, whose widths are
// multiples of 8.
function modeFor(width, height) {
  const clamp = (v, max) => Math.max(MIN_MODE, Math.min(max, Math.floor(v)));
  return { width: clamp(width, MAX_WIDTH) & ~7, height: clamp(height, MAX_HEIGHT) };
}

// Main thread: shows the display at `address` (vm.js attachGpu) of `memory` on `canvas` (with
// `cursorCanvas` for the cursor, inside `area`), and sends input to vCPU 0's worker with
// `post(message)`; `devices` are the input devices' indexes ({ keyboard, tablet, mouse }).
export class Display {
  constructor({ memory, address, area, canvas, cursorCanvas, lockButton, devices, options, post }) {
    Object.assign(this, { memory, area, canvas, cursorCanvas, lockButton, devices, options, post });
    this.u32 = new Uint32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    this.i32 = new Int32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    this.cursorBytes = new Uint8Array(memory.buffer, address + CURSOR_IMAGE, CURSOR * CURSOR * 4);
    this.bytes = new Uint8Array(memory.buffer);
    this.ctx = canvas.getContext('2d', { alpha: false });
    this.cursorCtx = cursorCanvas.getContext('2d');
    this.cursorImage = new ImageData(CURSOR, CURSOR);
    this.image = null;
    this.serial = -1;
    this.cursorSerial = -1;
    this.enabled = false;
    this.scale = 1;
    this.cursor = { visible: false, x: 0, y: 0, hotX: 0, hotY: 0 };
    // Counters: frames put on the canvas, pixels copied, and frames in the last second.
    this.counters = { frames: 0, pixels: 0, inputBatches: 0, keys: 0, fps: 0 };
    this.second = { at: performance.now(), frames: 0 };
    this.pressed = new Set();
    this.buttons = new Set();
    this.pending = null; // the pointer's position not yet sent ([x, y] on the tablet's scale)
    this.wheel = 0;
    this.locked = false;
    area.hidden = false;
    this.listen();
    new ResizeObserver(() => this.fit()).observe(area);
    const frame = () => {
      this.frame();
      requestAnimationFrame(frame);
    };
    requestAnimationFrame(frame);
  }

  // The mode that fills the display area (#display=auto).
  static fitMode(area) {
    area.hidden = false;
    return modeFor(area.clientWidth, area.clientHeight);
  }

  // Asks the guest for a new mode; false if it's out of range.
  resize(width, height) {
    if (!validMode(width, height)) return false;
    this.post({ type: 'display-resize', width, height });
    return true;
  }

  frame() {
    this.sendPointer();
    const now = performance.now();
    if (now - this.second.at >= 1000) {
      this.counters.fps = Math.round((1000 * (this.counters.frames - this.second.frames)) / (now - this.second.at));
      this.second = { at: now, frames: this.counters.frames };
    }
    const serial = Atomics.load(this.i32, SERIAL);
    if (serial === this.serial) return;
    this.serial = serial;
    // What changed, under the display's lock (the engine holds it for a few stores only).
    const u = this.u32;
    while (Atomics.compareExchange(this.i32, LOCK, 0, 1) !== 0);
    const enabled = u[ENABLED] !== 0;
    const pixels = u[POOL] + u[PIXELS];
    const width = u[WIDTH];
    const height = u[HEIGHT];
    const stride = u[STRIDE];
    let [x0, y0, x1, y1] = [u[DIRTY], u[DIRTY + 1], u[DIRTY + 2], u[DIRTY + 3]];
    u[DIRTY + 2] = 0;
    const cursor = { visible: u[CURSOR_VISIBLE] !== 0, x: this.i32[CURSOR_X], y: this.i32[CURSOR_Y], hotX: u[HOT_X],
      hotY: u[HOT_Y] };
    const cursorSerial = u[CURSOR_SERIAL];
    if (cursorSerial !== this.cursorSerial) this.cursorImage.data.set(this.cursorBytes);
    Atomics.store(this.i32, LOCK, 0);

    if (!enabled) {
      if (this.enabled) this.ctx.fillRect(0, 0, this.canvas.width, this.canvas.height);
      this.enabled = false;
    } else {
      if (!this.enabled || !this.image || width !== this.image.width || height !== this.image.height) {
        // A new scanout: all of it.
        this.canvas.width = width;
        this.canvas.height = height;
        this.image = new ImageData(width, height);
        [x0, y0, x1, y1] = [0, 0, width, height];
        this.fit();
      }
      this.enabled = true;
      x1 = Math.min(x1, width);
      y1 = Math.min(y1, height);
      if (x1 > x0 && y1 > y0) {
        // The rows of the damage, from the resource's pixels (shared memory) to the ImageData.
        const data = this.image.data;
        for (let y = y0; y < y1; y++) {
          const from = pixels + y * stride + x0 * 4;
          data.set(this.bytes.subarray(from, from + (x1 - x0) * 4), (y * width + x0) * 4);
        }
        this.ctx.putImageData(this.image, 0, 0, x0, y0, x1 - x0, y1 - y0);
        this.counters.frames++;
        this.counters.pixels += (x1 - x0) * (y1 - y0);
      }
    }
    if (cursorSerial !== this.cursorSerial) {
      this.cursorSerial = cursorSerial;
      this.cursorCtx.putImageData(this.cursorImage, 0, 0);
    }
    this.cursor = cursor;
    this.placeCursor();
  }

  // Scales the canvas to the display area (never up), keeping its aspect.
  fit() {
    const w = this.canvas.width;
    const h = this.canvas.height;
    if (!w || !h) return;
    this.scale = Math.min(this.area.clientWidth / w, this.area.clientHeight / h, 1);
    this.canvas.style.width = `${w * this.scale}px`;
    this.canvas.style.height = `${h * this.scale}px`;
    this.placeCursor();
    if (this.options.auto) {
      clearTimeout(this.resizeTimer);
      this.resizeTimer = setTimeout(() => {
        const m = modeFor(this.area.clientWidth, this.area.clientHeight);
        if (m.width !== this.u32[MODE_WIDTH] || m.height !== this.u32[MODE_HEIGHT]) this.resize(m.width, m.height);
      }, RESIZE_MS);
    }
  }

  placeCursor() {
    const c = this.cursor;
    const show = c.visible && this.enabled;
    this.cursorCanvas.hidden = !show;
    // The guest draws the pointer (while it shows one): the page's own would be a second one.
    this.canvas.style.cursor = show && !this.locked ? 'none' : 'default';
    if (!show) return;
    const s = this.scale;
    this.cursorCanvas.style.width = `${CURSOR * s}px`;
    this.cursorCanvas.style.height = `${CURSOR * s}px`;
    this.cursorCanvas.style.left = `${this.canvas.offsetLeft + (c.x - c.hotX) * s}px`;
    this.cursorCanvas.style.top = `${this.canvas.offsetTop + (c.y - c.hotY) * s}px`;
  }

  send(device, events) {
    this.counters.inputBatches++;
    this.post({ type: 'display-input', device, events: [...events, SYN] });
  }

  // The tablet's position for a pointer event on the canvas.
  position(e) {
    const r = this.canvas.getBoundingClientRect();
    const scale = (v, size) => Math.round((Math.max(0, Math.min(v, size - 1)) * ABS_MAX) / Math.max(size - 1, 1));
    return [scale(e.clientX - r.left, r.width), scale(e.clientY - r.top, r.height)];
  }

  // Pointer moves go once per animation frame (the last position), wheel steps with them.
  sendPointer() {
    if (this.pending) {
      const [x, y] = this.pending;
      this.pending = null;
      this.send(this.devices.tablet, [[EV_ABS, ABS_X, x], [EV_ABS, ABS_Y, y]]);
    }
    if (this.relative) {
      const { dx, dy } = this.relative;
      this.relative = null;
      this.send(this.devices.mouse, [[EV_REL, REL_X, dx], [EV_REL, REL_Y, dy]]);
    }
  }

  listen() {
    const c = this.canvas;
    c.tabIndex = 0;
    const key = (e, down) => {
      const code = KEYS[e.code];
      if (code === undefined) return;
      e.preventDefault();
      // The guest repeats held keys itself.
      if (e.repeat) return;
      if (down) this.pressed.add(code);
      else if (!this.pressed.delete(code)) return;
      this.counters.keys++;
      this.send(this.devices.keyboard, [[EV_KEY, code, down ? 1 : 0]]);
    };
    c.addEventListener('keydown', (e) => key(e, true));
    c.addEventListener('keyup', (e) => key(e, false));
    // Keys and buttons held when the canvas loses the focus are let go.
    c.addEventListener('blur', () => {
      for (const code of this.pressed) this.send(this.devices.keyboard, [[EV_KEY, code, 0]]);
      this.pressed.clear();
    });
    c.addEventListener('pointermove', (e) => {
      if (this.locked) {
        const r = this.relative ?? { dx: 0, dy: 0 };
        this.relative = { dx: r.dx + e.movementX, dy: r.dy + e.movementY };
      } else {
        this.pending = this.position(e);
      }
    });
    const button = (e, down) => {
      const code = BUTTONS[e.button];
      if (code === undefined) return;
      e.preventDefault();
      if (down) {
        c.focus();
        if (!this.locked) c.setPointerCapture(e.pointerId);
        this.buttons.add(code);
      } else if (!this.buttons.delete(code)) return;
      // The position first, so the click lands where the pointer is.
      this.sendPointer();
      if (this.locked) {
        this.send(this.devices.mouse, [[EV_KEY, code, down ? 1 : 0]]);
      } else {
        const [x, y] = this.position(e);
        this.send(this.devices.tablet, [[EV_ABS, ABS_X, x], [EV_ABS, ABS_Y, y], [EV_KEY, code, down ? 1 : 0]]);
      }
    };
    c.addEventListener('pointerdown', (e) => button(e, true));
    c.addEventListener('pointerup', (e) => button(e, false));
    c.addEventListener('contextmenu', (e) => e.preventDefault());
    c.addEventListener('wheel', (e) => {
      e.preventDefault();
      const steps = (d) => (d === 0 ? 0 : -Math.sign(d) * Math.max(1, Math.round(Math.abs(d) / 100)));
      const events = [];
      if (steps(e.deltaY)) events.push([EV_REL, REL_WHEEL, steps(e.deltaY)]);
      if (steps(e.deltaX)) events.push([EV_REL, REL_HWHEEL, -steps(e.deltaX)]);
      if (events.length) this.send(this.locked ? this.devices.mouse : this.devices.tablet, events);
    }, { passive: false });
    // Pointer lock: relative moves for the mouse device until Escape (the browser's) unlocks.
    if (this.lockButton) {
      this.lockButton.hidden = false;
      this.lockButton.onclick = () => {
        c.focus();
        c.requestPointerLock?.()?.catch?.((e) => console.warn(`display: no pointer lock (${e.message})`));
      };
    }
    document.addEventListener('pointerlockchange', () => {
      this.locked = document.pointerLockElement === c;
      if (this.lockButton) this.lockButton.hidden = this.locked;
      this.placeCursor();
    });
  }

  stats() {
    const u = this.u32;
    return { ...this.counters, enabled: this.enabled, width: this.canvas.width, height: this.canvas.height,
      mode: [u[MODE_WIDTH], u[MODE_HEIGHT]], flushes: u[FLUSHES], cursor: this.cursor, locked: this.locked };
  }
}

// vCPU 0's worker: gives the machine its display (`options` from displayOptions) and input devices
// (after the disks, the network card and the shared directory), and hands the page's events to them.
export class DisplayHost {
  constructor(vm, { width, height }) {
    this.vm = vm;
    this.address = vm.attachGpu(width, height);
    this.devices = { keyboard: vm.attachInput('keyboard'), tablet: vm.attachInput('tablet'), mouse: vm.attachInput('mouse') };
    this.counters = { batches: 0, dropped: 0, resizes: 0 };
  }

  handle(data) {
    if (data.type === 'display-input') {
      this.counters.batches++;
      if (!this.vm.inputSend(data.device, data.events)) this.counters.dropped++;
    } else if (data.type === 'display-resize') {
      if (this.vm.gpuResize(data.width, data.height)) this.counters.resizes++;
    }
  }

  stats() {
    const inputs = Object.fromEntries(Object.entries(this.devices).map(([name, i]) => [name, this.vm.inputStats(i)]));
    return { gpu: this.vm.gpuStats(), ...inputs, ...this.counters };
  }
}
