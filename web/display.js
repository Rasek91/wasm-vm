// The display: a virtio-gpu (2D, one scanout) whose resources live in the engine
// (dev/virtio/gpu.zig), shown on a canvas, and three virtio-input devices (dev/virtio/input.zig) fed
// from the page's DOM events: a keyboard, a tablet (absolute pointer: where the pointer is on the
// canvas) and a mouse (relative, while the pointer is locked to the canvas).
//
// The page gets it from its URL's fragment:
//   #display=1|<width>x<height>|auto[&render=webgl|offscreen|main][&gpu=virgl|venus|virgl,venus]
// - 1: 1024x768; <width>x<height>: that mode (64x64 to 2560x1600); auto: the size of the page's
//   display area, and again whenever the window is resized (the guest's driver picks it up).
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
// Without #display= the guest has no display and no input devices, and nothing changes.
//
// Every animation frame the Screen looks at what the engine shares in the memory (gpu.zig
// Display): when the serial changed, it takes the damaged rectangle under the display's spinlock
// and puts those rows (already RGBA) of the resource's pixels on the canvas. It only reads the
// memory: nothing goes back to the guest. Main thread (Display): the guest's cursor is a second
// canvas on top. Keys (KeyboardEvent.code mapped to evdev codes), pointer moves, buttons and the
// wheel go to vCPU 0's worker as batches of evdev events; the "lock mouse" button locks the pointer
// to the canvas, and moves are relative then. A resize goes there too, and a reconnect a while
// later in case the guest didn't let go of the display a resize unplugged (gpu.zig).
// vCPU 0's worker (DisplayHost): attaches the devices and hands the batches to the engine.

const DEFAULT_WIDTH = 1024;
const DEFAULT_HEIGHT = 768;
const MIN_MODE = 64;
const MAX_WIDTH = 2560;
const MAX_HEIGHT = 1600;
const CURSOR = 64;
const ABS_MAX = 32767;
const RESIZE_MS = 300;
// How long after a resize the display is plugged in again if the guest hasn't let go of it.
const RECONNECT_MS = 10_000;
const CAPTURE_WAIT_MS = 250; // gpu=virgl: how long a capture waits for the guest's next frame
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
const VIRGL = 21; // the scanout shows a 3D resource: the renderer (virgl.js) puts it on the canvas
const CURSOR_IMAGE = 128;

// The page's display from its URL fragment, or null without #display=. `auto` takes its size from
// the page later (Display.fitMode).
export function displayOptions(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ''));
  const display = params.get('display');
  if (display === null) return null;
  const render = params.get('render') ?? 'webgl';
  if (!RENDERS.includes(render)) throw new Error(`render= must be ${RENDERS.join(', ')}, not ${render}`);
  let gpu = params.get('gpu') ?? '2d';
  if (gpu === 'venus,virgl') gpu = 'virgl,venus';
  if (!GPUS.includes(gpu)) throw new Error(`gpu= must be ${GPUS.join(', ')}, not ${gpu}`);
  if (display === '1' || display === '') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: false, render, gpu };
  if (display === 'auto') return { width: DEFAULT_WIDTH, height: DEFAULT_HEIGHT, auto: true, render, gpu };
  const m = /^(\d+)x(\d+)$/.exec(display);
  const width = Number(m?.[1]);
  const height = Number(m?.[2]);
  if (!m || !validMode(width, height)) {
    throw new Error(`#display= must be 1, auto or <width>x<height> (${MIN_MODE}x${MIN_MODE} to ${MAX_WIDTH}x${MAX_HEIGHT}), not ${display}`);
  }
  return { width, height, auto: false, render, gpu };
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
    this.bytes = new Uint8Array(memory.buffer);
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
  constructor({ memory, address, area, canvas, cursorCanvas, lockButton, devices, options, post, virgl = null }) {
    Object.assign(this, { memory, area, canvas, cursorCanvas, lockButton, devices, options, post, virgl });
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
    this.counters = { inputBatches: 0, keys: 0, fps: 0 };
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

  // Asks the guest for a new mode; false if it's out of range. If the guest doesn't let go of the
  // display the resize unplugs (gpu.zig), it's plugged in again after RECONNECT_MS.
  resize(width, height) {
    if (!validMode(width, height)) return false;
    this.post({ type: 'display-resize', width, height });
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

  // gpu=virgl: the renderer's last programs (their TGSI and GLSL) and failures, for debugging: a Promise.
  virglDump() {
    if (this.screen) return Promise.resolve(null);
    const id = (this.captureId = (this.captureId ?? 0) + 1);
    return new Promise((resolve) => {
      this.captures.set(id, resolve);
      this.worker.postMessage({ type: 'virgl-dump', id });
    });
  }

  frame() {
    this.sendPointer();
    const now = performance.now();
    if (now - this.second.at >= 1000) {
      this.counters.fps = Math.round((1000 * (this.counts[0] - this.second.frames)) / (now - this.second.at));
      this.second = { at: now, frames: this.counts[0] };
    }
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

  // Scales the canvas to the display area (never up), keeping its aspect.
  fit() {
    const { width: w, height: h } = this.size;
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
    // The position is the image's top-left (Linux's driver sends its cursor plane's position; the
    // hotspot is only where the pointer is in the image).
    this.cursorCanvas.style.left = `${this.canvas.offsetLeft + c.x * s}px`;
    this.cursorCanvas.style.top = `${this.canvas.offsetTop + c.y * s}px`;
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
    return { ...this.counters, frames: this.counts[0], pixels: this.counts[1], render: this.render, enabled: this.enabled,
      width: this.size.width, height: this.size.height, mode: [u[MODE_WIDTH], u[MODE_HEIGHT]], flushes: u[FLUSHES],
      cursor: this.cursor, locked: this.locked, ...(this.virgl ? { virgl: this.virglStats ?? null } : {}),
      ...(this.virgl?.venus ? { venus: this.venusStats ?? null } : {}) };
  }
}

// vCPU 0's worker: gives the machine its display (`options` from displayOptions) and input devices
// (after the disks, the network card and the shared directory), and hands the page's events to them.
export class DisplayHost {
  constructor(vm, { width, height, virgl = false, venus = false, windowPages = 0 }) {
    this.vm = vm;
    this.address = vm.attachGpu(width, height);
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
