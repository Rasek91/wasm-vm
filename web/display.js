// The display: a virtio-gpu (2D, one scanout) whose resources live in the engine
// (dev/virtio/gpu.zig), shown on a canvas, and three virtio-input devices (dev/virtio/input.zig) fed
// from the page's DOM events: a keyboard, a tablet (absolute pointer: where the pointer is on the
// canvas) and a mouse (relative, while the pointer is locked to the canvas).
//
// The page gets it from its URL's fragment:
//   #display=1|<width>x<height>|auto|0[&scale=<1-4>][&view=fit|100][&render=webgl|offscreen|main][&gpu=virgl|venus|virgl,venus][&kbd=<layout>][&desktop=1|xfce|0]
// or, without #display=, from the image (its vm.json's "display", `wasm-vm image --display`: the
// desktop demo's is auto; vms.js displayOf says what a machine takes of it); #display=0 is none even
// then.
// - 1: 1024x768; <width>x<height>: that mode (64x64 to 3840x2160); auto: the size of the page's
//   display area, and again whenever the window is resized (the guest's driver picks it up). auto
//   counts in the screen's own pixels: a guest pixel is `scale` of them (default: the page's
//   devicePixelRatio rounded, so about a CSS pixel, as big as before but sharp; scale=1: every
//   pixel of a phone's screen, more room and smaller text), and the canvas is shown at exactly
//   that, without smoothing. It goes above 2560x1600 only on a machine set up for that (largePool).
// - view: how a mode that isn't auto is shown (fitScale). fit (the default): as large as the area has
//   room for, larger than it is too; 100: a guest pixel as large as auto has it, and what
//   doesn't fit scrolls. The page's View menu changes it while the machine runs (setView), and turns
//   auto on and off.
// - render: who puts the frames on the canvas (Screen). webgl (the default): a worker of its own
//   (display-worker.js, the canvas handed to it as an OffscreenCanvas) uploads the damaged
//   rectangle straight from the shared memory into a WebGL 2 texture (texSubImage2D) and draws it;
//   offscreen: that worker with a 2D context (an ImageData and putImageData); main: the page's main
//   thread with a 2D context. Without OffscreenCanvas or WebGL 2 it falls back to the next one.
// - gpu=virgl: the display can do 3D too (virtio-gpu's VIRGL feature: Mesa's virgl driver in the
//   guest, OpenGL ES 3 / OpenGL 2.1). The guest's command streams go to a renderer in the display's
//   worker (virgl.js, shaders by tgsi.js) that draws them with the canvas's WebGL 2 context. Needs
//   render=webgl and WebGL 2 (else the display stays 2D, with a warning); not in check mode, and no
//   snapshots with it.
// - gpu=venus: Vulkan (Mesa's venus driver in the guest): its command streams go to a renderer in
//   the display's worker (venus.js, loaded only then; shaders by spirv.js) that runs them with
//   WebGPU. What it renders reaches the screen through the guest (a Vulkan program's frames are
//   copied into memory the guest shows, Weston's for a Wayland client), so it needs WebGPU but not
//   WebGL (else the display stays without it, with a warning); render=webgl or offscreen (a
//   worker). gpu=virgl,venus: both (OpenGL by virgl.js, Vulkan by venus.js). Not in check mode, no
//   snapshots.
// - kbd: the guest's keyboard layout (keymap.js): us, gb, de, hu, fr, ... or <layout>-<variant>,
//   default: the page's keyboard's, where Chrome tells it (main.js), else us. Keys go to the guest
//   as the physical keys they are (KeyboardEvent.code), and the guest's console and Weston map them
//   with this layout (the kernel command line's wasmvm.kbd=), so its characters are the layout's.
// - desktop: which desktop an image with desktops starts at boot (main.js puts wasmvm.desktop= on
//   the kernel command line: the desktop demo's /etc/init.d/desktop reads it). 1 (or weston, the
//   default): Weston with a weston-terminal comes up by itself, with Weston's GL renderer when
//   gpu=virgl gives OpenGL; xfce: XFCE on Xorg with an xfce4-terminal, Xorg's glamor on OpenGL
//   when gpu=virgl gives it; 0: none (the console as before: weston.sh or xfce.sh starts one by
//   hand).
// Without #display= (and no display from the image) the guest has no display and no input
// devices, and nothing changes.
//
// On the animation frame after the engine changed what it shares in the memory (gpu.zig Display:
// its serial goes up, and the engine wakes whoever waits on it), the Screen takes the damaged
// rectangle under the display's spinlock and puts those rows (already RGBA) of the resource's
// pixels on the canvas. While nothing changes nothing runs: no animation frames, only a wait on
// the serial (Atomics.waitAsync; without it, every animation frame looks). It only reads the
// memory: nothing goes back to the guest. Main thread (Display): the guest's cursor is a second
// canvas on top. Keys (KeyboardEvent.code mapped to evdev codes), pointer moves, buttons and the
// wheel go to vCPU 0's worker as batches of evdev events; the "lock mouse" button locks the pointer
// to the canvas, and moves are relative then. A resize goes there too, and a reconnect a while
// later in case the guest didn't let go of the display a resize unplugged (gpu.zig).
// Touch screens (pointer events of type touch): one finger is the pointer: a tap clicks, a drag
// holds the left button (moves a window by its title), a long press clicks the right button; two
// fingers scroll (the wheel), or tapped together click the right button. A cancelled touch (the
// browser took it) lets go of every button. The "Keyboard" button (touch screens only) focuses a
// hidden text field, which opens the on-screen keyboard: what it types goes to the guest's keyboard
// as the keys that type it on the guest's layout (kbd=, with Shift or AltGr where needed), and the
// page's extra keys (Esc, Tab, Ctrl, Alt, arrows: main.js) go to the display while it has the
// keyboard, as do the "Keys" menu's (Ctrl+Alt+Del, Alt+Tab: main.js) always. Such keys go as one batch,
// pressed and let go: the engine takes a batch whole or not at all, so no modifier stays pressed in
// the guest, whatever happens to the page after it. While the on-screen keyboard
// is open the terminal below is hidden and an auto display keeps its mode (the canvas shrinks).
// vCPU 0's worker (DisplayHost): attaches the devices and hands the batches to the engine.

import { layoutChars, validKbd } from './keymap.js';

const DEFAULT_WIDTH = 1024;
const DEFAULT_HEIGHT = 768;
const MIN_MODE = 64;
const MAX_WIDTH = 3840;
const MAX_HEIGHT = 2160;
// The largest mode without the large pool (gpu.zig mode_width, mode_height).
const POOL_WIDTH = 2560;
const POOL_HEIGHT = 1600;
const CURSOR = 64;
const ABS_MAX = 32767;
const RESIZE_MS = 300;
// desktop=: Weston (1, the default), XFCE, none at boot (0).
const DESKTOPS = ['1', 'xfce', '0'];
// How long after a resize the display is plugged in again if the guest hasn't let go of it.
const RECONNECT_MS = 10_000;
const CAPTURE_WAIT_MS = 250; // gpu=virgl: how long a capture waits for the guest's next frame
const MAX_SCALE = 4; // #display=auto&scale=: screen pixels a guest pixel at most
const VIEWS = ['fit', '100'];
// view=fit: a whole number of screen pixels a guest pixel (sharp) if that fills this much of the room.
const WHOLE_STEP = 0.9;
// view=100, scrolling: the view follows the pointer this close (CSS px) to the area's edges.
const PAN_EDGE = 32;
// Touch: how far (CSS px) a finger may move and still tap or long-press, how long a long press is,
// how far two fingers move for a wheel step, and how quickly two fingers lift to click right.
const TAP_SLOP = 10;
const LONG_PRESS_MS = 500;
const SCROLL_STEP = 20;
const TWO_TAP_MS = 400;
// Keys typed with the on-screen keyboard (and the extra keys) go one every TYPED_MS (a fast
// typist's pace): each reader of the guest's keyboard (/dev/input/event*: Weston's libinput) has a
// buffer of 64 events, which a burst (a pasted text, a word from the keyboard's suggestions)
// overflows while it's busy, and the guest loses keys.
const TYPED_MS = 40;
const RENDERS = ['webgl', 'offscreen', 'main'];
const GPUS = ['2d', 'virgl', 'venus', 'virgl,venus'];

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
const BTN_LEFT = 0x110;
const BTN_RIGHT = 0x111;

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
const SHIFT = KEYS.ShiftLeft;
const CTRL = KEYS.ControlLeft;
const ALT = KEYS.AltLeft;
const META = KEYS.MetaLeft;
const ALTGR = KEYS.AltRight;
const METAS = [META, KEYS.MetaRight];
const MODIFIERS = new Set([CTRL, KEYS.ControlRight, SHIFT, KEYS.ShiftRight, ALT, ALTGR, ...METAS]);

// Characters every layout types with the same key: [code, with Shift, with AltGr] (the rest: keymap.js).
const SPACES = { ' ': [KEYS.Space, false, false], '\n': [KEYS.Enter, false, false], '\r': [KEYS.Enter, false, false],
  '\t': [KEYS.Tab, false, false] };
// KeyboardEvent.key to a code where the event has no code (on-screen keyboards), and the page's
// extra keys and "Keys" menu (main.js).
const NAMED = { Enter: KEYS.Enter, Backspace: KEYS.Backspace, Tab: KEYS.Tab, Escape: KEYS.Escape, Delete: KEYS.Delete,
  ArrowUp: KEYS.ArrowUp, ArrowDown: KEYS.ArrowDown, ArrowLeft: KEYS.ArrowLeft, ArrowRight: KEYS.ArrowRight, Home: KEYS.Home,
  End: KEYS.End, PageUp: KEYS.PageUp, PageDown: KEYS.PageDown, esc: KEYS.Escape, tab: KEYS.Tab, up: KEYS.ArrowUp,
  down: KEYS.ArrowDown, left: KEYS.ArrowLeft, right: KEYS.ArrowRight, PrintScreen: KEYS.PrintScreen, Meta: META };
for (let n = 1; n <= 12; n++) NAMED[`F${n}`] = KEYS[`F${n}`];

// The keyboard's events for evdev code `code` with modifiers, with a SYN after each: the modifiers
// pressed, then the key, all let go in the opposite order. Not those in `held`, which the visitor
// holds down already and lets go later.
function chord(code, { ctrl = false, alt = false, shift = false, meta = false, altGr = false }, held = new Set()) {
  const mods = [ctrl && CTRL, alt && ALT, shift && SHIFT, meta && META, altGr && ALTGR].filter((m) => m && m !== code && !held.has(m));
  const events = [];
  for (const m of mods) events.push([EV_KEY, m, 1], SYN);
  events.push([EV_KEY, code, 1], SYN, [EV_KEY, code, 0]);
  for (const m of mods.reverse()) events.push(SYN, [EV_KEY, m, 0]);
  return events;
}

// The keyboard's events (chord) for character or named key `key` with the modifiers `mods` ({ ctrl,
// alt, shift, meta }), and Shift or AltGr where the character needs them on keyboard layout `kbd`
// (keymap.js); null for one the layout doesn't have.
export function keyEvents(key, { kbd = 'us', held, ...mods } = {}) {
  const [code, shift, altGr] = NAMED[key] !== undefined ? [NAMED[key], false, false] : SPACES[key] ?? layoutChars(kbd).get(key) ?? [];
  if (code === undefined) return null;
  return chord(code, { ...mods, shift: shift || mods.shift, altGr }, held);
}

// keyEvents for a combination as the "Keys" menu names them (console.html's data-keys): modifiers and
// a key, 'ctrl+alt+Delete', 'ctrl+w' (the key that types w on the guest's layout), 'Meta'.
export function comboEvents(combo, options = {}) {
  const mods = combo.split('+');
  const key = mods.pop();
  return keyEvents(key, { ...options, ...Object.fromEntries(mods.map((m) => [m, true])) });
}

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
const VIRGL = 21; // the scanout shows a 3D resource: the renderer (virgl.js) puts it on the canvas
const CURSOR_IMAGE = 128;

// Resolves once the display's serial (`i32`: the display's words) is no longer `serial`: at once
// if it already isn't, else when the engine changes it. Null without Atomics.waitAsync.
export function serialChanged(i32, serial) {
  if (typeof Atomics.waitAsync !== 'function') return null;
  const w = Atomics.waitAsync(i32, SERIAL, serial);
  return w.async ? w.value : Promise.resolve();
}

// The page's display from its URL fragment, or null without #display=. `auto` takes its size from
// the page later (Display.fitMode).
export function displayOptions(hash, imageDefault = null) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const display = params.get('display') ?? imageDefault;
  if (display === null || display === '0') return null;
  // (weston is 1's other name.)
  const desktop = (params.get('desktop') ?? '1').replace(/^weston$/, '1');
  if (!DESKTOPS.includes(desktop)) throw new Error(`desktop= must be 1 (Weston), xfce or 0, not ${desktop}`);
  const render = params.get('render') ?? 'webgl';
  if (!RENDERS.includes(render)) throw new Error(`render= must be ${RENDERS.join(', ')}, not ${render}`);
  let gpu = params.get('gpu') ?? '2d';
  if (gpu === 'venus,virgl') gpu = 'virgl,venus';
  if (!GPUS.includes(gpu)) throw new Error(`gpu= must be ${GPUS.join(', ')}, not ${gpu}`);
  const kbd = params.get('kbd');
  if (kbd !== null && !validKbd(kbd)) throw new Error(`kbd= must be a keyboard layout (us, de, hu, de-nodeadkeys, ...), not ${kbd}`);
  const scaleText = params.get('scale');
  const scale = scaleText === null ? null : Number(scaleText);
  if (scale !== null && !(Number.isInteger(scale) && scale >= 1 && scale <= MAX_SCALE)) {
    throw new Error(`scale= must be 1 to ${MAX_SCALE} (screen pixels a guest pixel), not ${scaleText}`);
  }
  const view = params.get('view') ?? 'fit';
  if (!VIEWS.includes(view)) throw new Error(`view= must be ${VIEWS.join(' or ')}, not ${view}`);
  if (display === '1' || display === '') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: false, view, scale, render, gpu, kbd, desktop };
  if (display === 'auto') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: true, view: 'auto', scale, render, gpu, kbd, desktop };
  const m = /^(\d+)x(\d+)$/.exec(display);
  const width = Number(m?.[1]);
  const height = Number(m?.[2]);
  if (!m || !validMode(width, height)) {
    throw new Error(`#display= must be 1, auto, <width>x<height> (${MIN_MODE}x${MIN_MODE} to ${MAX_WIDTH}x${MAX_HEIGHT}) or 0, not ${display}`);
  }
  return { width, height, auto: false, view, scale, render, gpu, kbd, desktop };
}

// What gpu= asks for: OpenGL (virgl), Vulkan (venus).
export function gpuKinds(gpu) {
  return { gl: gpu === 'virgl' || gpu === 'virgl,venus', venus: gpu === 'venus' || gpu === 'virgl,venus' };
}

// Whether this browser can render gpu=virgl's 3D: the display's worker with WebGL 2.
export function virglAvailable(options, canvas) {
  return options.render === 'webgl' && pickRender('webgl', canvas) === 'webgl';
}

// Whether this browser can render gpu=venus's Vulkan: the display's worker (render=webgl or
// offscreen) and a WebGPU adapter. A Promise: why not (a string), or null if it can.
export async function venusUnavailable(options, canvas) {
  if (options.render === 'main' || pickRender(options.render, canvas) === 'main') return 'it needs the display\'s worker (render=webgl or offscreen)';
  if (typeof navigator === 'undefined' || !navigator.gpu) return 'this browser has no WebGPU (it needs a secure context: https or localhost)';
  try {
    if (await navigator.gpu.requestAdapter()) return null;
  } catch {}
  return 'WebGPU has no adapter here (no GPU, or it is blocked)';
}

// The renderer `wanted` if this browser has it, else the next one that it has.
function pickRender(wanted, canvas) {
  const offscreen = typeof OffscreenCanvas !== 'undefined' && typeof canvas.transferControlToOffscreen === 'function' &&
    typeof Worker !== 'undefined';
  let webgl = false;
  if (offscreen && wanted === 'webgl') {
    try {
      webgl = !!new OffscreenCanvas(1, 1).getContext('webgl2');
    } catch {}
  }
  if (wanted === 'webgl' && webgl) return 'webgl';
  if (wanted !== 'main' && offscreen) return 'offscreen';
  return 'main';
}

const VERTEX = `#version 300 es
void main() { gl_Position = vec4(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0, 0.0, 1.0); }`;
// The texture's rows are the display's from the top; the canvas's from the bottom.
const FRAGMENT = `#version 300 es
precision mediump float;
uniform mediump sampler2D image;
uniform int height;
uniform ivec2 origin;
out vec4 colour;
void main() {
  ivec2 p = ivec2(gl_FragCoord.xy);
  colour = vec4(texelFetch(image, ivec2(p.x, height - 1 - p.y) + origin, 0).rgb, 1.0);
}`;

// Puts the display at `address` of `memory` on `canvas` (an HTMLCanvasElement on the main thread,
// an OffscreenCanvas in display-worker.js) with `render` ('webgl', else 2D), once per call of
// frame(). Counts the frames it drew and the pixels it took in `counts` ([frames, pixels]; shared
// with the main thread when in a worker). With gpu=virgl the renderer (virgl.js) shares its WebGL
// context: while the scanout shows a 3D resource, the renderer calls present() on the animation
// frame after each flush, and the Screen sets its own GL state again before it draws (`touched`).
export class Screen {
  constructor({ memory, address, canvas, render, counts }) {
    this.u32 = new Uint32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    this.i32 = new Int32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    // (The resources' pixels are in the engine's part, which comes first: no view of the guest's RAM,
    // which may be longer than WebGL and typed arrays take.)
    this.bytes = new Uint8Array(memory.buffer, 0, Math.min(memory.buffer.byteLength, 2 ** 30));
    this.canvas = canvas;
    this.counts = counts;
    this.serial = -1;
    this.enabled = false;
    this.width = 0;
    this.height = 0;
    this.gl = render === 'webgl' ? this.initGl() : null;
    this.virgl = false;
    this.touched = false; // the renderer changed the GL state since the Screen last drew
    this.source = null; // virgl: what the scanout shows ({ texture, x, y, width, height })
    this.render = this.gl ? 'webgl' : '2d';
    if (!this.gl) {
      this.ctx = canvas.getContext('2d', { alpha: false });
      this.image = null;
    }
  }

  initGl() {
    const gl = this.canvas.getContext('webgl2', { alpha: false, antialias: false, depth: false, stencil: false,
      premultipliedAlpha: false, preserveDrawingBuffer: false });
    if (!gl) return null;
    const shader = (type, text) => {
      const s = gl.createShader(type);
      gl.shaderSource(s, text);
      gl.compileShader(s);
      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(`display: ${gl.getShaderInfoLog(s)}`);
      return s;
    };
    const program = gl.createProgram();
    gl.attachShader(program, shader(gl.VERTEX_SHADER, VERTEX));
    gl.attachShader(program, shader(gl.FRAGMENT_SHADER, FRAGMENT));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(`display: ${gl.getProgramInfoLog(program)}`);
    gl.useProgram(program);
    gl.uniform1i(gl.getUniformLocation(program, 'image'), 0);
    this.heightAt = gl.getUniformLocation(program, 'height');
    this.originAt = gl.getUniformLocation(program, 'origin');
    this.program = program;
    this.vao = gl.createVertexArray();
    gl.bindVertexArray(this.vao);
    gl.clearColor(0, 0, 0, 1);
    this.texture = null;
    return gl;
  }

  // The Screen's GL state again, after the renderer drew (it leaves anything bound).
  restore(texture, width, height) {
    const gl = this.gl;
    this.touched = false;
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.useProgram(this.program);
    gl.bindVertexArray(this.vao);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.bindSampler(0, null);
    for (const cap of [gl.BLEND, gl.DEPTH_TEST, gl.STENCIL_TEST, gl.SCISSOR_TEST, gl.CULL_FACE, gl.RASTERIZER_DISCARD,
      gl.POLYGON_OFFSET_FILL, gl.SAMPLE_ALPHA_TO_COVERAGE]) gl.disable(cap);
    gl.colorMask(true, true, true, true);
    gl.clearColor(0, 0, 0, 1);
    gl.bindBuffer(gl.PIXEL_UNPACK_BUFFER, null);
    gl.bindBuffer(gl.PIXEL_PACK_BUFFER, null);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
    gl.pixelStorei(gl.UNPACK_SKIP_ROWS, 0);
    gl.pixelStorei(gl.UNPACK_SKIP_PIXELS, 0);
    gl.pixelStorei(gl.PACK_ALIGNMENT, 4);
    gl.pixelStorei(gl.PACK_ROW_LENGTH, 0);
    gl.viewport(0, 0, width, height);
  }

  // virgl: shows `texture`'s rectangle (rows from the top) on the canvas.
  present(texture, x, y, width, height, count = true) {
    const gl = this.gl;
    this.source = { texture, x, y, width, height };
    if (this.canvas.width !== width || this.canvas.height !== height) {
      this.canvas.width = width;
      this.canvas.height = height;
    }
    this.restore(texture, width, height);
    this.touched = true;
    gl.uniform1i(this.heightAt, height);
    gl.uniform2i(this.originAt, x, y);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    if (!count) return;
    if (this.waiting?.length) {
      const image = this.readBack(width, height);
      for (const done of this.waiting.splice(0)) done(image && { ...image, data: image.data.slice() });
    }
    this.counts[0]++;
    this.counts[1] += width * height;
  }

  // Takes the damage and puts it on the canvas; true if the scanout's size changed.
  frame() {
    const serial = Atomics.load(this.i32, SERIAL);
    if (serial === this.serial) return false;
    this.serial = serial;
    // What changed, under the display's lock (the engine holds it for a few stores only).
    const u = this.u32;
    while (Atomics.compareExchange(this.i32, LOCK, 0, 1) !== 0);
    const enabled = u[ENABLED] !== 0;
    const pixels = u[POOL] + u[PIXELS];
    const width = u[WIDTH];
    const height = u[HEIGHT];
    const stride = u[STRIDE];
    const virgl = u[VIRGL] !== 0;
    let [x0, y0, x1, y1] = [u[DIRTY], u[DIRTY + 1], u[DIRTY + 2], u[DIRTY + 3]];
    u[DIRTY + 2] = 0;
    Atomics.store(this.i32, LOCK, 0);

    let resized = false;
    if (!enabled) {
      if (this.enabled) this.clear();
      this.enabled = false;
      this.virgl = false;
      return false;
    }
    if (virgl) {
      // The renderer puts it on the canvas (present()).
      resized = width !== this.width || height !== this.height;
      this.width = width;
      this.height = height;
      this.enabled = true;
      this.virgl = true;
      return resized;
    }
    if (this.virgl) {
      // Back to a 2D resource: all of it.
      this.virgl = false;
      this.width = 0;
    }
    if (!this.enabled || width !== this.width || height !== this.height) {
      // A new scanout: all of it.
      resized = width !== this.width || height !== this.height;
      this.setSize(width, height);
      [x0, y0, x1, y1] = [0, 0, width, height];
    }
    this.enabled = true;
    x1 = Math.min(x1, width);
    y1 = Math.min(y1, height);
    if (x1 > x0 && y1 > y0) {
      this.put(pixels, stride, x0, y0, x1, y1);
      this.counts[0]++;
      this.counts[1] += (x1 - x0) * (y1 - y0);
    }
    return resized;
  }

  setSize(width, height) {
    this.width = width;
    this.height = height;
    this.canvas.width = width;
    this.canvas.height = height;
    const gl = this.gl;
    if (!gl) {
      this.image = new ImageData(width, height);
      return;
    }
    if (this.touched) this.restore(null, width, height);
    if (this.texture) gl.deleteTexture(this.texture);
    this.texture = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, this.texture);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, width, height);
    gl.viewport(0, 0, width, height);
    gl.uniform1i(this.heightAt, height);
    gl.uniform2i(this.originAt, 0, 0);
  }

  // The rows [y0, y1) of [x0, x1) from the resource's `pixels` (rows `stride` bytes apart) to the canvas.
  put(pixels, stride, x0, y0, x1, y1) {
    const gl = this.gl;
    if (gl) {
      if (this.touched) {
        this.restore(this.texture, this.width, this.height);
        gl.uniform1i(this.heightAt, this.height);
        gl.uniform2i(this.originAt, 0, 0);
      }
      // Straight from the shared memory into the texture, then all of the canvas from it.
      gl.pixelStorei(gl.UNPACK_ROW_LENGTH, stride / 4);
      gl.texSubImage2D(gl.TEXTURE_2D, 0, x0, y0, x1 - x0, y1 - y0, gl.RGBA, gl.UNSIGNED_BYTE, this.bytes,
        pixels + y0 * stride + x0 * 4);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      return;
    }
    const data = this.image.data;
    const width = this.width;
    for (let y = y0; y < y1; y++) {
      const from = pixels + y * stride + x0 * 4;
      data.set(this.bytes.subarray(from, from + (x1 - x0) * 4), (y * width + x0) * 4);
    }
    this.ctx.putImageData(this.image, 0, 0, x0, y0, x1 - x0, y1 - y0);
  }

  clear() {
    if (this.gl && this.touched) this.restore(this.texture, this.canvas.width, this.canvas.height);
    if (this.gl) this.gl.clear(this.gl.COLOR_BUFFER_BIT);
    else this.ctx.fillRect(0, 0, this.canvas.width, this.canvas.height);
  }

  // What the canvas shows: { width, height, data (RGBA rows from the top) }, or null when off.
  capture() {
    if (!this.enabled) return null;
    const { gl } = this;
    let { width, height } = this;
    if (!gl) return { width, height, data: this.ctx.getImageData(0, 0, width, height).data };
    // The drawing buffer is gone once a frame is shown: draw it again and read it back.
    if (this.virgl) {
      if (!this.source) return null;
      const s = this.source;
      ({ width, height } = s);
      this.present(s.texture, s.x, s.y, width, height, false);
    } else {
      if (this.touched) {
        this.restore(this.texture, width, height);
        gl.uniform1i(this.heightAt, height);
        gl.uniform2i(this.originAt, 0, 0);
      }
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }
    return this.readBack(width, height);
  }

  // capture() for the display's worker: with gpu=virgl the next frame the guest shows (the source
  // drawn again could be half way through the guest's next frame), or after CAPTURE_WAIT_MS what
  // capture() gives.
  captureNext(done) {
    if (!this.gl || !this.virgl || !this.source) {
      done(this.capture());
      return;
    }
    (this.waiting ??= []).push(done);
    setTimeout(() => {
      const i = this.waiting.indexOf(done);
      if (i < 0) return;
      this.waiting.splice(i, 1);
      done(this.capture());
    }, CAPTURE_WAIT_MS);
  }

  // The drawing buffer, top row first.
  readBack(width, height) {
    const gl = this.gl;
    const up = new Uint8Array(width * height * 4);
    gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, up);
    const data = new Uint8ClampedArray(up.length);
    const row = width * 4;
    for (let y = 0; y < height; y++) data.set(up.subarray((height - 1 - y) * row, (height - y) * row), y * row);
    return { width, height, data };
  }
}

function validMode(width, height) {
  return width >= MIN_MODE && height >= MIN_MODE && width <= MAX_WIDTH && height <= MAX_HEIGHT;
}

// The mode that fills a `width` x `height` area, up to `large` ? 3840x2160 : 2560x1600: Linux's driver
// makes CVT modes, whose widths are multiples of 8.
function modeFor(width, height, large) {
  const clamp = (v, max) => Math.max(MIN_MODE, Math.min(max, Math.floor(v)));
  return { width: clamp(width, large ? MAX_WIDTH : POOL_WIDTH) & ~7, height: clamp(height, large ? MAX_HEIGHT : POOL_HEIGHT) };
}

// #display=auto: screen pixels a guest pixel (`scale`, else the devicePixelRatio `ratio` rounded).
export function autoScale(scale, ratio) {
  return scale ?? Math.max(1, Math.min(MAX_SCALE, Math.round(ratio)));
}

// #display=auto: the mode that fills a `width` x `height` (CSS px) area at devicePixelRatio
// `ratio`, `scale` screen pixels a guest pixel; `large`: the machine has the large pool.
export function autoMode(width, height, ratio, scale, large = false) {
  const k = autoScale(scale, ratio);
  return modeFor((width * ratio) / k, (height * ratio) / k, large);
}

// Whether the machine needs the engine's large pool (gpu.zig: 192 MiB in place of 64, more of the page's
// memory): for a mode above 2560x1600 in `options` (displayOptions'), or where auto on a whole
// `screen` ({ width, height } in CSS px, `ratio`) is above it: the View menu may turn it on later. Null
// for no screen: then only the mode counts.
export function largePool({ width, height, scale }, screen = null, ratio = 1) {
  const above = (m) => m.width > POOL_WIDTH || m.height > POOL_HEIGHT;
  return above({ width, height }) || (screen !== null && above(autoMode(screen.width, screen.height, ratio, scale, true)));
}

// How large a guest pixel of a `w` x `h` picture is in an `area` (CSS px) at devicePixelRatio
// `ratio`, `view` (auto, fit, 100) and `scale` as displayOptions': { scale (CSS px), sharp (two screen
// pixels or more, a whole number of them: shown without smoothing) }.
export function fitScale({ view, scale: wanted = null }, w, h, area, ratio) {
  // (A hundredth of a pixel for a box whose size isn't exact.)
  const room = Math.min((area.width + 0.01) / w, (area.height + 0.01) / h);
  let scale = autoScale(wanted, ratio) / ratio;
  if (view === 'fit') {
    const whole = Math.floor(room * ratio);
    scale = whole >= WHOLE_STEP * room * ratio ? whole / ratio : room;
  } else if (view === 'auto') {
    scale = Math.min(room, scale);
  }
  const pixels = scale * ratio;
  return { scale, sharp: pixels > 1.5 && Math.abs(pixels - Math.round(pixels)) < 1e-6 };
}

// The tablet's position [x, y] for the guest's pixel at `x`, `y` (CSS px from the top left) of its
// `size` ({ width, height }) picture shown `shown.width` x `shown.height` large: inside that pixel, as
// the guest maps 0 to ABS_MAX + 1 to its width and height.
export function tabletPosition(x, y, shown, size) {
  const axis = (v, px, n) => {
    const at = Math.max(0, Math.min(n - 1, Math.floor((v * n) / px + 1e-6)));
    return Math.min(ABS_MAX, Math.ceil(((at + 0.25) * (ABS_MAX + 1)) / n));
  };
  return [axis(x, shown.width, size.width || 1), axis(y, shown.height, size.height || 1)];
}

// The size of `element`'s box in CSS px, fractions too.
function boxOf(element) {
  const r = element.getBoundingClientRect();
  return { width: r.width, height: r.height };
}

// Main thread: shows the display at `address` (vm.js attachGpu) of `memory` on `canvas` (with
// `cursorCanvas` for the cursor, inside `area`), and sends input to vCPU 0's worker with
// `post(message)`; `devices` are the input devices' indexes ({ keyboard, tablet, mouse }).
// `keyboardButton` opens the on-screen keyboard for the display; `modifiers()` takes the modifiers
// the page's extra keys and "Keys" menu armed for the next key ({ ctrl, alt, shift, meta }; main.js).
export class Display {
  constructor({ memory, address, area, canvas, cursorCanvas, lockButton, keyboardButton = null, modifiers = null, devices,
    options, post, virgl = null }) {
    Object.assign(this, { memory, area, canvas, cursorCanvas, lockButton, keyboardButton, modifiers, devices, options, post,
      virgl });
    this.u32 = new Uint32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    this.i32 = new Int32Array(memory.buffer, address, CURSOR_IMAGE / 4);
    this.cursorBytes = new Uint8Array(memory.buffer, address + CURSOR_IMAGE, CURSOR * CURSOR * 4);
    this.cursorCtx = cursorCanvas.getContext('2d');
    this.cursorImage = new ImageData(CURSOR, CURSOR);
    this.serial = -1;
    this.cursorSerial = -1;
    this.enabled = false;
    this.size = { width: 0, height: 0 };
    this.scale = 1;
    this.cursor = { visible: false, x: 0, y: 0, hotX: 0, hotY: 0 };
    // Counters: frames put on the canvas and pixels taken (by the Screen: [frames, pixels], in shared
    // memory when it's in a worker), input, and frames in the last second.
    this.counters = { inputBatches: 0, keys: 0, fps: 0, taps: 0, drags: 0, longPresses: 0, scrolls: 0, twoFingerTaps: 0,
      cancels: 0, typed: 0, untyped: 0 };
    this.second = { at: performance.now(), frames: 0 };
    this.render = pickRender(options.render ?? 'webgl', canvas);
    if (this.render === 'main') {
      this.counts = new Float64Array(2);
      this.screen = new Screen({ memory, address, canvas, render: '2d', counts: this.counts });
    } else {
      this.counts = new Float64Array(new SharedArrayBuffer(16));
      this.captures = new Map();
      this.worker = new Worker(new URL('display-worker.js', import.meta.url), { type: 'module' });
      this.worker.onmessage = ({ data }) => {
        if (data.type === 'started') {
          this.render = data.render;
        } else if (data.type === 'virgl') {
          this.virglStats = data.stats;
        } else if (data.type === 'venus') {
          this.venusStats = data.stats;
        } else if (data.type === 'virgl-dump') {
          const done = this.captures.get(data.id);
          this.captures.delete(data.id);
          done?.(data.dump);
        } else if (data.type === 'captured') {
          const done = this.captures.get(data.id);
          this.captures.delete(data.id);
          done?.(data.image && new ImageData(new Uint8ClampedArray(data.image.data.buffer), data.image.width, data.image.height));
        }
      };
      this.worker.onerror = (e) => console.warn(`display: the worker failed (${e.message})`);
      const offscreen = canvas.transferControlToOffscreen();
      this.worker.postMessage({ memory, address, canvas: offscreen, render: this.render === 'webgl' ? 'webgl' : '2d',
        counts: this.counts, virgl }, [offscreen]);
    }
    this.pressed = new Set();
    this.apple = /Mac|iPhone|iPad|iPod/.test(navigator.platform);
    this.buttons = new Set();
    this.pending = null; // the pointer's position not yet sent ([x, y] on the tablet's scale)
    this.wheel = 0;
    this.locked = false;
    this.touches = new Map(); // pointerId: { x, y } (client px) of the fingers on the canvas
    this.gesture = null; // what the fingers do (listenTouch)
    this.typedQueue = []; // batches typed with the on-screen keyboard, sent one every TYPED_MS
    this.typedAt = 0;
    this.closed = new AbortController(); // (`close`)
    area.hidden = false;
    this.listen();
    this.observer = new ResizeObserver(() => this.fit());
    this.observer.observe(area);
    // An animation frame only when there is something to do: the guest changed the display, the
    // pointer moved, keys typed on the on-screen keyboard wait.
    this.scheduled = false;
    this.watching = false;
    this.schedule();
  }

  // frame() on the next animation frame (once however often it's asked for), then watch().
  schedule() {
    if (this.scheduled || this.closed.signal.aborted) return;
    this.scheduled = true;
    requestAnimationFrame(() => {
      this.scheduled = false;
      if (this.closed.signal.aborted) return;
      this.frame();
      this.watch();
    });
  }

  // Waits for the guest's next change to the display, then schedule(); without
  // Atomics.waitAsync, every animation frame.
  watch() {
    if (this.watching) return;
    const changed = serialChanged(this.i32, this.serial);
    if (!changed) return this.schedule();
    this.watching = true;
    changed.then(() => {
      this.watching = false;
      this.schedule();
    });
  }

  // The machine is gone (it starts again with a new memory: main.js): the worker, the frame loop
  // and the page's listeners stop. The canvas is spent (its control went to the worker): the next
  // Display gets a new one.
  close() {
    this.closed.abort();
    Atomics.notify(this.i32, SERIAL); // (watch() lets go of the memory)
    this.worker?.terminate();
    this.observer.disconnect();
    clearTimeout(this.resizeTimer);
    if (document.pointerLockElement === this.canvas) document.exitPointerLock();
    this.cursorCanvas.hidden = true;
    this.input?.remove();
    this.area.classList.remove('typing');
    this.keyboardButton?.classList.remove('on');
  }

  // The mode that fills the display area (#display=auto, `options` from displayOptions).
  static fitMode(area, options = {}) {
    area.hidden = false;
    const { width, height } = boxOf(area);
    return autoMode(width, height, globalThis.devicePixelRatio || 1, options.scale ?? null, options.large);
  }

  // How the display is shown from now on (the View menu): 'auto', 'fit' or '100'. The mode stays as it
  // is until auto finds another.
  setView(view) {
    clearTimeout(this.resizeTimer);
    Object.assign(this.options, { view, auto: view === 'auto', width: this.u32[MODE_WIDTH], height: this.u32[MODE_HEIGHT] });
    this.fit();
  }

  // Asks the guest for a new mode; false if it's out of range. If the guest doesn't let go of the
  // display the resize unplugs (gpu.zig), it's plugged in again after RECONNECT_MS.
  resize(width, height) {
    if (!validMode(width, height)) return false;
    this.post({ type: 'display-resize', width, height });
    Object.assign(this.options, { width, height }); // (The next boot in this page starts with it.)
    clearTimeout(this.reconnectTimer);
    this.reconnectTimer = setTimeout(() => this.post({ type: 'display-reconnect' }), RECONNECT_MS);
    return true;
  }

  // What the canvas shows, as an ImageData (null while the scanout is off): a Promise.
  capture() {
    if (this.screen) {
      const c = this.screen.capture();
      return Promise.resolve(c && new ImageData(c.data, c.width, c.height));
    }
    const id = (this.captureId = (this.captureId ?? 0) + 1);
    return new Promise((resolve) => {
      this.captures.set(id, resolve);
      this.worker.postMessage({ type: 'capture', id });
    });
  }

  // gpu=virgl or venus: the renderer's last programs (their TGSI and GLSL) and failures, where its
  // ring is, and venus.js's rings, replies and waits (a guest's Vulkan that seems stuck), for
  // debugging: a Promise.
  virglDump() {
    if (this.screen) return Promise.resolve(null);
    const id = (this.captureId = (this.captureId ?? 0) + 1);
    return new Promise((resolve) => {
      this.captures.set(id, resolve);
      this.worker.postMessage({ type: 'virgl-dump', id });
    });
  }

  // A batch of keys from the on-screen keyboard, for frame() to send.
  typed(events) {
    this.typedQueue.push(events);
    this.schedule();
  }

  // Frames in the last second (counters.fps), about once a second.
  countFps() {
    const now = performance.now();
    if (now - this.second.at < 1000) return;
    this.counters.fps = Math.round((1000 * (this.counts[0] - this.second.frames)) / (now - this.second.at));
    this.second = { at: now, frames: this.counts[0] };
  }

  frame() {
    this.sendPointer();
    if (this.typedQueue.length && performance.now() - this.typedAt >= TYPED_MS) {
      this.typedAt = performance.now();
      this.send(this.devices.keyboard, this.typedQueue.shift());
    }
    if (this.typedQueue.length) this.schedule();
    this.countFps();
    this.screen?.frame();
    const serial = Atomics.load(this.i32, SERIAL);
    if (serial === this.serial) return;
    this.serial = serial;
    // The scanout's size and the cursor, under the display's lock (the Screen takes the damage).
    const u = this.u32;
    while (Atomics.compareExchange(this.i32, LOCK, 0, 1) !== 0);
    const enabled = u[ENABLED] !== 0;
    const width = u[WIDTH];
    const height = u[HEIGHT];
    const cursor = { visible: u[CURSOR_VISIBLE] !== 0, x: this.i32[CURSOR_X], y: this.i32[CURSOR_Y], hotX: u[HOT_X],
      hotY: u[HOT_Y] };
    const cursorSerial = u[CURSOR_SERIAL];
    if (cursorSerial !== this.cursorSerial) this.cursorImage.data.set(this.cursorBytes);
    Atomics.store(this.i32, LOCK, 0);

    this.enabled = enabled;
    if (enabled && (width !== this.size.width || height !== this.size.height)) {
      this.size = { width, height };
      this.fit();
    }
    if (cursorSerial !== this.cursorSerial) {
      this.cursorSerial = cursorSerial;
      this.cursorCtx.putImageData(this.cursorImage, 0, 0);
    }
    this.cursor = cursor;
    this.placeCursor();
  }

  // Scales the canvas to the display area as the view has it (fitScale), keeping its aspect.
  fit() {
    const { width: w, height: h } = this.size;
    if (!w || !h) return;
    const area = boxOf(this.area);
    // (A closed view, console.html's Screen tab: nothing to fit, and an auto display keeps its mode.)
    if (!(area.width > 1 && area.height > 1)) return;
    const { scale, sharp } = fitScale(this.options, w, h, area, globalThis.devicePixelRatio || 1);
    this.scale = scale;
    this.canvas.style.width = `${w * scale}px`;
    this.canvas.style.height = `${h * scale}px`;
    this.canvas.style.imageRendering = this.cursorCanvas.style.imageRendering = sharp ? 'pixelated' : '';
    this.area.classList.toggle('scrolls', this.options.view === '100' && (w * scale > area.width + 0.02 || h * scale > area.height + 0.02));
    this.placeCursor();
    if (this.options.auto) {
      clearTimeout(this.resizeTimer);
      this.resizeTimer = setTimeout(() => {
        // Not while the on-screen keyboard covers part of the page: it's back to this size soon.
        if (this.typing()) return;
        const { width, height } = boxOf(this.area);
        if (!(width > 1 && height > 1)) return;
        const m = autoMode(width, height, globalThis.devicePixelRatio || 1, this.options.scale ?? null, this.options.large);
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
    // (In a layer as large as the screen, which cuts off what of the cursor is beyond it.)
    Object.assign(this.cursorCanvas.parentElement.style, { left: `${this.canvas.offsetLeft}px`, top: `${this.canvas.offsetTop}px`,
      width: this.canvas.style.width, height: this.canvas.style.height });
    this.cursorCanvas.style.width = `${CURSOR * s}px`;
    this.cursorCanvas.style.height = `${CURSOR * s}px`;
    // The position is the image's top-left (Linux's driver sends its cursor plane's position; the
    // hotspot is only where the pointer is in the image).
    this.cursorCanvas.style.left = `${c.x * s}px`;
    this.cursorCanvas.style.top = `${c.y * s}px`;
  }

  send(device, events) {
    this.counters.inputBatches++;
    this.post({ type: 'display-input', device, events: [...events, SYN] });
  }

  // The tablet's position for a pointer event on the canvas.
  position(e) {
    const r = this.canvas.getBoundingClientRect();
    return tabletPosition(e.clientX - r.left, e.clientY - r.top, r, this.size);
  }

  // Scrolls the area (view=100, a picture larger than it); false if it doesn't move.
  pan(dx, dy) {
    const a = this.area;
    if (!a.classList.contains('scrolls')) return false;
    const { scrollLeft, scrollTop } = a;
    a.scrollBy(dx, dy);
    return a.scrollLeft !== scrollLeft || a.scrollTop !== scrollTop;
  }

  // The same towards a pointer near the area's edge, so all of the picture is in its reach.
  follow(e) {
    const r = this.area.getBoundingClientRect();
    const past = (v, size) => Math.max(-PAN_EDGE, Math.min(0, v - PAN_EDGE)) + Math.max(0, Math.min(PAN_EDGE, v - size + PAN_EDGE));
    this.pan(past(e.clientX - r.left, this.area.clientWidth), past(e.clientY - r.top, this.area.clientHeight));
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
    // Touch: no panning, zooming, selecting or callouts over the canvas (listenTouch has the fingers).
    Object.assign(c.style, { touchAction: 'none', userSelect: 'none', webkitUserSelect: 'none', webkitTouchCallout: 'none' });
    const key = (e, down) => {
      const code = KEYS[e.code];
      if (code === undefined) return;
      // Ctrl+Shift+V with the guest's clipboard module there: left to the browser, whose paste
      // event (below) brings the host's text (clipboard.js), then the guest gets the keys.
      if (pastes(e)) return;
      if (down) this.clipboard?.use();
      e.preventDefault();
      // The guest repeats held keys itself.
      if (e.repeat) return;
      const armed = down && this.armed(code);
      if (armed) {
        this.counters.keys++;
        this.send(this.devices.keyboard, armed);
        return;
      }
      if (!down && METAS.includes(code)) this.commandUp();
      if (down) this.pressed.add(code);
      else if (!this.pressed.delete(code)) return;
      this.counters.keys++;
      this.send(this.devices.keyboard, [[EV_KEY, code, down ? 1 : 0]]);
    };
    const pastes = (e) => e.code === 'KeyV' && e.ctrlKey && e.shiftKey && !e.altKey && !e.metaKey && !!this.clipboard?.isReady;
    c.addEventListener('keydown', (e) => key(e, true));
    c.addEventListener('keyup', (e) => key(e, false));
    c.addEventListener('paste', (e) => this.pasted(e));
    // Keys and buttons held when the canvas loses the focus are let go.
    c.addEventListener('blur', () => this.letGo());
    // Also without the blur: fullscreen ends while Esc is held (the browser may keep its release for
    // itself), a phone's screen goes off.
    for (const type of ['fullscreenchange', 'webkitfullscreenchange', 'visibilitychange']) {
      document.addEventListener(type, () => this.letGo(), { signal: this.closed.signal });
    }
    c.addEventListener('pointermove', (e) => {
      if (e.pointerType === 'touch') {
        this.touchMove(e);
      } else if (this.locked) {
        const r = this.relative ?? { dx: 0, dy: 0 };
        this.relative = { dx: r.dx + e.movementX, dy: r.dy + e.movementY };
      } else {
        this.follow(e);
        this.pending = this.position(e);
      }
      this.schedule();
    });
    const button = (e, down) => {
      const code = BUTTONS[e.button];
      if (code === undefined) return;
      e.preventDefault();
      if (down) {
        this.clipboard?.use();
        c.focus({ preventScroll: true });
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
    c.addEventListener('pointerdown', (e) => (e.pointerType === 'touch' ? this.touchDown(e) : button(e, true)));
    c.addEventListener('pointerup', (e) => (e.pointerType === 'touch' ? this.touchUp(e) : button(e, false)));
    c.addEventListener('pointercancel', () => this.cancel());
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
        c.focus({ preventScroll: true });
        c.requestPointerLock?.()?.catch?.((e) => console.warn(`display: no pointer lock (${e.message})`));
      };
    }
    document.addEventListener('pointerlockchange', () => {
      this.locked = document.pointerLockElement === c;
      if (this.lockButton) this.lockButton.hidden = this.locked;
      this.placeCursor();
    }, { signal: this.closed.signal });
    this.listenKeyboard();
  }

  // Lets go of the keys held down (on the canvas, and on a keyboard typing into the hidden text
  // field), but not of those in `keep`.
  letGo(keep = new Set()) {
    const release = (pressed, send) => {
      for (const code of pressed) {
        if (keep.has(code)) continue;
        pressed.delete(code);
        send([[EV_KEY, code, 0]]);
      }
    };
    release(this.pressed, (events) => this.send(this.devices.keyboard, events));
    release(this.inputPressed ?? new Set(), (events) => this.typed(events));
  }

  // Cmd was let go: Apple's systems don't tell the browser when a key is released while Cmd is held (its
  // keyup never comes), so the guest would go on repeating it. A key still held is let go too:
  // nothing tells the two apart. Other systems report every release.
  commandUp() {
    if (this.apple) this.letGo(MODIFIERS);
  }

  // Key `code`, just pressed on a keyboard, with the modifiers armed for the next key: pressed and let
  // go at once. Null without any, or for a modifier itself (they wait for the key after it).
  armed(code) {
    if (MODIFIERS.has(code)) return null;
    const mods = this.modifiers?.() ?? {};
    return Object.values(mods).some(Boolean) ? chord(code, mods, this.pressed) : null;
  }

  // Touch. A finger down moves the pointer there; then lifted soon it clicks (left), moved it holds
  // the left button from where it went down (a drag), held still for LONG_PRESS_MS it clicks right.
  // A second finger down before the first did anything makes it two-finger: their middle moving
  // turns the wheel (the content follows the fingers, as a page scrolls on a phone), and both lifted
  // within TWO_TAP_MS without moving click right. Further fingers do nothing.
  touchDown(e) {
    e.preventDefault();
    this.clipboard?.use();
    // The canvas takes the keys (the extra keys go to the display then), unless the on-screen
    // keyboard is typing for it.
    if (!this.typing()) this.canvas.focus({ preventScroll: true });
    this.touches.set(e.pointerId, { x: e.clientX, y: e.clientY });
    const g = this.gesture;
    if (this.touches.size === 1) {
      clearTimeout(g?.timer);
      this.pending = this.position(e);
      this.sendPointer();
      this.gesture = { mode: 'pending', id: e.pointerId, x0: e.clientX, y0: e.clientY,
        timer: setTimeout(() => this.longPress(), LONG_PRESS_MS) };
    } else if (this.touches.size === 2 && g?.mode === 'pending') {
      clearTimeout(g.timer);
      Object.assign(g, { mode: 'two', at: performance.now(), mid: this.middle(), dx: 0, dy: 0, tx: 0, ty: 0, moved: false });
    }
  }

  touchMove(e) {
    const t = this.touches.get(e.pointerId);
    const g = this.gesture;
    if (!t || !g) return;
    t.x = e.clientX;
    t.y = e.clientY;
    if (g.mode === 'two') {
      const mid = this.middle();
      const [dx, dy] = [mid.x - g.mid.x, mid.y - g.mid.y];
      g.mid = mid;
      g.dx += dx;
      g.dy += dy;
      g.tx += Math.abs(dx);
      g.ty += Math.abs(dy);
      if (Math.max(g.tx, g.ty) > TAP_SLOP) g.moved = true;
      // (A picture larger than the area moves first, the guest's wheel turns once that's at its end.)
      if (this.pan(-dx, -dy)) return;
      // The way the fingers mostly went, a step per SCROLL_STEP px: down turns the wheel up (the
      // content follows the fingers), right turns it left.
      const events = [];
      if (g.ty >= g.tx) {
        const steps = Math.trunc(g.dy / SCROLL_STEP);
        g.dy -= steps * SCROLL_STEP;
        g.dx = 0;
        if (steps) events.push([EV_REL, REL_WHEEL, steps]);
      } else {
        const steps = Math.trunc(g.dx / SCROLL_STEP);
        g.dx -= steps * SCROLL_STEP;
        g.dy = 0;
        if (steps) events.push([EV_REL, REL_HWHEEL, -steps]);
      }
      if (events.length) {
        this.counters.scrolls++;
        this.sendPointer();
        this.send(this.devices.tablet, events);
      }
      return;
    }
    if (e.pointerId !== g.id) return;
    if (g.mode === 'pending' && Math.hypot(e.clientX - g.x0, e.clientY - g.y0) > TAP_SLOP) {
      clearTimeout(g.timer);
      g.mode = 'drag';
      this.counters.drags++;
      // The left button where the finger went down (the pointer is there), then the moves.
      this.press(BTN_LEFT, true);
    }
    if (g.mode === 'drag' || g.mode === 'menu') {
      this.follow(e);
      this.pending = this.position(e);
    }
  }

  touchUp(e) {
    if (!this.touches.delete(e.pointerId)) return;
    e.preventDefault();
    const g = this.gesture;
    if (g?.mode === 'pending' && e.pointerId === g.id) {
      clearTimeout(g.timer);
      this.counters.taps++;
      this.press(BTN_LEFT, true);
      this.press(BTN_LEFT, false);
      g.mode = 'done';
    } else if (g?.mode === 'drag' && e.pointerId === g.id) {
      this.pending = this.position(e);
      this.press(BTN_LEFT, false);
      g.mode = 'done';
    } else if (g?.mode === 'two') {
      if (!g.moved && performance.now() - g.at < TWO_TAP_MS) {
        this.counters.twoFingerTaps++;
        this.press(BTN_RIGHT, true);
        this.press(BTN_RIGHT, false);
      }
      g.mode = 'done';
    } else if (g?.mode === 'menu' && e.pointerId === g.id) {
      g.mode = 'done';
    }
    if (this.touches.size === 0) this.gesture = null;
  }

  longPress() {
    const g = this.gesture;
    if (g?.mode !== 'pending') return;
    g.mode = 'menu';
    this.counters.longPresses++;
    this.press(BTN_RIGHT, true);
    this.press(BTN_RIGHT, false);
  }

  // The middle of the first two fingers.
  middle() {
    const [a, b] = this.touches.values();
    return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
  }

  // A touch's button on the tablet, where the pointer is.
  press(code, down) {
    if (down) this.buttons.add(code);
    else if (!this.buttons.delete(code)) return;
    this.sendPointer();
    this.send(this.devices.tablet, [[EV_KEY, code, down ? 1 : 0]]);
  }

  // The browser took a pointer (a touch it pans or zooms, a pointer it lost): every finger and
  // button is let go, so the guest has none held.
  cancel() {
    this.counters.cancels++;
    clearTimeout(this.gesture?.timer);
    this.gesture = null;
    this.touches.clear();
    this.sendPointer();
    for (const code of this.buttons) this.send(this.locked ? this.devices.mouse : this.devices.tablet, [[EV_KEY, code, 0]]);
    this.buttons.clear();
  }

  // The on-screen keyboard: the keyboard button focuses a hidden text field (a canvas can't open
  // the keyboard). Text typed into it goes to the guest as the guest layout's keys: what changed in
  // the field (an IME's composition too: Backspaces for what it took back), then the field is
  // emptied. Keys that come with a code and type no text (Enter, Backspace on an empty field,
  // arrows, a hardware keyboard's Ctrl+C) go as those keys, held as long as they're held.
  listenKeyboard() {
    const b = this.keyboardButton;
    if (!b) return;
    const input = (this.input = document.createElement('textarea'));
    for (const [name, value] of [['autocapitalize', 'off'], ['autocomplete', 'off'], ['autocorrect', 'off'],
      ['spellcheck', 'false'], ['aria-label', 'Keyboard for the display'], ['tabindex', '-1']]) input.setAttribute(name, value);
    // (16 px: iOS zooms into a smaller text field it focuses)
    Object.assign(input.style, { position: 'absolute', left: '0', top: '0', width: '1px', height: '1px', padding: '0',
      border: '0', opacity: '0', resize: 'none', fontSize: '16px', pointerEvents: 'none', caretColor: 'transparent' });
    this.area.append(input);
    this.inputPressed = new Set();
    let last = '';
    const changed = (composing) => {
      this.clipboard?.use();
      const now = input.value;
      let same = 0;
      while (same < last.length && same < now.length && last[same] === now[same]) same++;
      for (let i = same; i < last.length; i++) this.typeKey('Backspace');
      this.typeText(now.slice(same));
      last = now;
      if (!composing) {
        input.value = '';
        last = '';
      }
    };
    input.addEventListener('input', (e) => changed(e.isComposing));
    // Pasted into the on-screen keyboard (its long-press menu): through the guest's clipboard when
    // its module is there (any text), else typed as keys.
    input.addEventListener('paste', (e) => this.pasted(e));
    input.addEventListener('compositionend', () => changed(false));
    const key = (e, down) => {
      if (e.isComposing || e.keyCode === 229 || e.key === 'Shift') return;
      // Text without Ctrl, Alt or Meta comes as input.
      if (e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey) return;
      const code = KEYS[e.code] ?? NAMED[e.key];
      if (code === undefined) return;
      if (down) this.clipboard?.use();
      e.preventDefault();
      if (e.repeat) return;
      const armed = down && this.armed(code);
      if (armed) {
        this.counters.keys++;
        this.typed(armed);
        return;
      }
      if (!down && METAS.includes(code)) this.commandUp();
      if (down) this.inputPressed.add(code);
      else if (!this.inputPressed.delete(code)) return;
      this.counters.keys++;
      this.typed([[EV_KEY, code, down ? 1 : 0]]);
    };
    input.addEventListener('keydown', (e) => key(e, true));
    input.addEventListener('keyup', (e) => key(e, false));
    const show = (on) => {
      b.classList.toggle('on', on);
      b.setAttribute('aria-pressed', String(on));
      this.area.classList.toggle('typing', on);
    };
    input.addEventListener('focus', () => show(true));
    input.addEventListener('blur', () => {
      show(false);
      this.letGo();
      input.value = '';
      last = '';
    });
    // A tap on the button leaves the focus where it is (so it can close the keyboard too).
    for (const type of ['pointerdown', 'mousedown']) b.addEventListener(type, (e) => e.preventDefault());
    b.onclick = () => (this.typing() ? input.blur() : input.focus({ preventScroll: true }));
    b.hidden = false;
  }

  // A paste on the display (Ctrl+Shift+V, the on-screen keyboard's menu): the text becomes the
  // guest's selection and the guest gets Ctrl+Shift+V (clipboard.js), when its module is there.
  pasted(e) {
    const text = e.clipboardData?.getData('text/plain');
    if (!text || !this.clipboard?.send(text, true)) return;
    e.preventDefault();
  }

  // Ctrl+Shift+V for the guest (weston-terminal's paste), with the modifiers not held already.
  pasteKeys() {
    const held = new Set([...this.pressed, ...(this.inputPressed ?? [])]);
    const mods = [[KEYS.ControlLeft, KEYS.ControlRight], [KEYS.ShiftLeft, KEYS.ShiftRight]]
      .filter(([l, r]) => !held.has(l) && !held.has(r)).map(([l]) => l);
    // (After the keys typed before it, as one batch: frame())
    this.typed([...mods.map((m) => [EV_KEY, m, 1]), [EV_KEY, KEYS.KeyV, 1], [EV_KEY, KEYS.KeyV, 0], ...mods.reverse().map((m) => [EV_KEY, m, 0])]);
    this.counters.keys++;
  }

  // Whether the on-screen keyboard types for the display.
  typing() {
    return !!this.input && document.activeElement === this.input;
  }

  // Whether the display has the keyboard (its canvas or the on-screen keyboard's field): the page's
  // extra keys go here then (main.js).
  hasKeyboard() {
    return document.activeElement === this.canvas || this.typing();
  }

  // Gives the display the keyboard, unless it has it (the on-screen keyboard stays open).
  focus() {
    if (!this.hasKeyboard()) this.canvas.focus({ preventScroll: true });
  }

  // Types `text` as the keys of the guest's keyboard layout (kbd=), each character with the
  // modifiers the extra keys armed; characters the layout doesn't have are left out (counted in
  // `untyped`).
  typeText(text) {
    for (const ch of text) {
      const events = keyEvents(ch, { ...this.modifiers?.(), kbd: this.options.kbd });
      if (!events) {
        this.counters.untyped++;
        continue;
      }
      this.counters.typed++;
      this.typed(events);
    }
  }

  // Types character or named key `key` (Enter, Backspace, an extra key's esc, tab, up, down, left,
  // right) with `mods` ({ ctrl, alt, shift, meta }).
  typeKey(key, mods = {}) {
    this.typeEvents(keyEvents(key, { ...mods, kbd: this.options.kbd, held: this.pressed }));
  }

  // Types a combination (comboEvents) with `mods` as well.
  typeCombo(combo, mods = {}) {
    this.typeEvents(comboEvents(combo, { ...mods, kbd: this.options.kbd, held: this.pressed }));
  }

  typeEvents(events) {
    this.clipboard?.use();
    if (!events) return;
    this.counters.typed++;
    this.typed(events);
  }

  stats() {
    const u = this.u32;
    this.countFps();
    return { ...this.counters, frames: this.counts[0], pixels: this.counts[1], render: this.render, enabled: this.enabled,
      width: this.size.width, height: this.size.height, mode: [u[MODE_WIDTH], u[MODE_HEIGHT]], flushes: u[FLUSHES],
      cursor: this.cursor, locked: this.locked, view: this.options.view, scale: this.scale, pixelated: this.canvas.style.imageRendering === 'pixelated',
      typing: this.typing(), ...(this.virgl ? { virgl: this.virglStats ?? null } : {}),
      ...(this.virgl?.venus ? { venus: this.venusStats ?? null } : {}) };
  }
}

// vCPU 0's worker: gives the machine its display (`options` from displayOptions) and input devices
// (after the disks, the network card and the shared directory), and hands the page's events to them.
export class DisplayHost {
  constructor(vm, { width, height, large = false, virgl = false, venus = false, windowPages = 0 }) {
    this.vm = vm;
    this.address = vm.attachGpu(width, height, large);
    // gpu=virgl or venus: the ring to the renderer, and the word that wakes this worker (the renderer
    // sets it when it moved on: poll() then hands the replies to the guest).
    this.virgl = virgl || venus ? { ring: vm.attachVirgl({ gl: virgl, venus, windowPages }), wake: vm.wakeAddress(0), gl: virgl, venus } : null;
    this.devices = { keyboard: vm.attachInput('keyboard'), tablet: vm.attachInput('tablet'), mouse: vm.attachInput('mouse') };
    this.counters = { batches: 0, dropped: 0, resizes: 0, reconnects: 0 };
  }

  // After every slice (gpu=virgl only).
  poll() {
    this.vm.gpuPoll();
  }

  handle(data) {
    if (data.type === 'display-input') {
      this.counters.batches++;
      if (!this.vm.inputSend(data.device, data.events)) this.counters.dropped++;
    } else if (data.type === 'display-resize') {
      if (this.vm.gpuResize(data.width, data.height)) this.counters.resizes++;
    } else if (data.type === 'display-reconnect') {
      if (this.vm.gpuReconnect()) this.counters.reconnects++;
    }
  }

  stats() {
    const inputs = Object.fromEntries(Object.entries(this.devices).map(([name, i]) => [name, this.vm.inputStats(i)]));
    return { gpu: this.vm.gpuStats(), ...inputs, ...this.counters };
  }
}
