// The display's options and its Screen (web/display.js), which puts the guest's frames on the
// canvas: against a display in memory laid out as gpu.zig's, with a 2D context and a WebGL 2
// context that record what they're given. Part of `zig build test`:
//   node test/node/display.mjs
import assert from 'node:assert/strict';
import { Screen, autoMode, autoScale, displayOptions, gpuKinds, keyEvents } from '../../web/display.js';

// node has no ImageData.
globalThis.ImageData ??= class {
  constructor(width, height) {
    Object.assign(this, { width, height, data: new Uint8ClampedArray(width * height * 4) });
  }
};

// gpu.zig Display's fields (u32 indexes) and where the test's pool is.
const [SERIAL, POOL, ENABLED, PIXELS, WIDTH, HEIGHT, STRIDE, DIRTY] = [1, 2, 3, 4, 5, 6, 7, 8];
const ADDRESS = 4096;
const POOL_AT = 8192;

// A memory with a display whose scanout is `width` x `height` at (`sx`, `sy`) of a resource
// `rw` pixels wide; every pixel's bytes are (x, y, 7, 9) of the resource.
function memoryWith({ width, height, rw, rh, sx = 0, sy = 0 }) {
  const memory = { buffer: new SharedArrayBuffer(POOL_AT + rw * rh * 4) };
  const u32 = new Uint32Array(memory.buffer, ADDRESS, 32);
  const bytes = new Uint8Array(memory.buffer);
  for (let y = 0; y < rh; y++) for (let x = 0; x < rw; x++) bytes.set([x, y, 7, 9], POOL_AT + (y * rw + x) * 4);
  Object.assign(u32, { [POOL]: POOL_AT, [ENABLED]: 1, [PIXELS]: (sy * rw + sx) * 4, [WIDTH]: width, [HEIGHT]: height,
    [STRIDE]: rw * 4 });
  const damage = (x0, y0, x1, y1) => {
    u32.set([x0, y0, x1, y1], DIRTY);
    u32[SERIAL]++;
  };
  return { memory, u32, damage };
}

function canvas2d() {
  const puts = [];
  return {
    puts,
    width: 0,
    height: 0,
    getContext(kind) {
      if (kind !== '2d') return null;
      return {
        putImageData: (image, _x, _y, x, y, w, h) => puts.push({ image, rect: [x, y, w, h] }),
        fillRect: () => puts.push('clear'),
        getImageData: (_x, _y, w, h) => ({ data: new Uint8ClampedArray(w * h * 4).fill(1) }),
      };
    },
  };
}

// A WebGL 2 context that does what Screen asks and records the uploads and draws.
function canvasGl() {
  const calls = [];
  let rowLength = 0;
  const gl = new Proxy({
    COMPILE_STATUS: 1, LINK_STATUS: 2, UNPACK_ROW_LENGTH: 3, TEXTURE_2D: 4, RGBA: 5, UNSIGNED_BYTE: 6, RGBA8: 7,
    TRIANGLES: 8, COLOR_BUFFER_BIT: 9,
    getShaderParameter: () => true,
    getProgramParameter: () => true,
    pixelStorei: (p, v) => { if (p === 3) rowLength = v; },
    texStorage2D: (...a) => calls.push(['storage', a[3], a[4]]),
    texSubImage2D: (_t, _l, x, y, w, h, _f, _ty, src, offset) => calls.push(['upload', x, y, w, h, rowLength, src.buffer, offset]),
    drawArrays: () => calls.push(['draw']),
    clear: () => calls.push(['clear']),
    readPixels: (_x, _y, w, h, _f, _t, out) => {
      // Bottom row first: row i of the canvas from the bottom holds i.
      for (let i = 0; i < h; i++) out.fill(i, i * w * 4, (i + 1) * w * 4);
    },
  }, { get: (t, k) => (k in t ? t[k] : () => ({})) });
  return { calls, width: 0, height: 0, getContext: (kind) => (kind === 'webgl2' ? gl : null) };
}

const tests = {
  'options: modes, auto and the renderer'() {
    assert.equal(displayOptions('#foo=1'), null);
    assert.deepEqual(displayOptions('#display=1'), { width: 1024, height: 768, auto: false, scale: null, render: 'webgl', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=auto&render=main'), { width: 1024, height: 768, auto: true, scale: null, render: 'main', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=2560x1600&render=offscreen'), { width: 2560, height: 1600, auto: false, scale: null, render: 'offscreen', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=800x600&gpu=virgl'), { width: 800, height: 600, auto: false, scale: null, render: 'webgl', gpu: 'virgl', kbd: null, desktop: '1' });
    assert.throws(() => displayOptions('#display=2561x1600'), /2560x1600/);
    assert.throws(() => displayOptions('#display=1&render=gpu'), /render=/);
    assert.equal(displayOptions('#display=1&gpu=venus').gpu, 'venus');
    assert.equal(displayOptions('#display=1&gpu=venus,virgl').gpu, 'virgl,venus');
    assert.deepEqual(gpuKinds('virgl,venus'), { gl: true, venus: true });
    assert.deepEqual(gpuKinds('venus'), { gl: false, venus: true });
    assert.deepEqual(gpuKinds('2d'), { gl: false, venus: false });
    assert.throws(() => displayOptions('#display=1&gpu=vulkan'), /gpu=/);
  },

  'options: the image\'s display by default, #display=0, desktop='() {
    // An image whose vm.json has "display" (the desktop demo's 1): on without #display=.
    assert.equal(displayOptions('', null), null);
    assert.deepEqual(displayOptions('', '1'), { width: 1024, height: 768, auto: false, scale: null, render: 'webgl', gpu: '2d', kbd: null, desktop: '1' });
    assert.equal(displayOptions('#wisp=ws://h/&token=t', 'auto').auto, true);
    assert.deepEqual([displayOptions('', '800x600').width, displayOptions('', '800x600').height], [800, 600]);
    // The URL's wins, and 0 is none.
    assert.equal(displayOptions('#display=auto', '1').auto, true);
    assert.equal(displayOptions('#display=0', '1'), null);
    assert.equal(displayOptions('#display=0'), null);
    assert.equal(displayOptions('#display=1&desktop=0').desktop, '0');
    assert.equal(displayOptions('#desktop=0', '1').desktop, '0');
    assert.equal(displayOptions('#display=1&desktop=xfce').desktop, 'xfce');
    assert.equal(displayOptions('#desktop=weston', '1').desktop, '1');
    assert.throws(() => displayOptions('#display=1&desktop=yes'), /desktop=/);
  },

  'options: auto in the screen\'s pixels, scale='() {
    assert.equal(displayOptions('#display=auto&scale=1').scale, 1);
    assert.equal(displayOptions('#display=auto&scale=4').scale, 4);
    for (const bad of ['0', '5', '1.5', 'x', '']) assert.throws(() => displayOptions(`#display=auto&scale=${bad}`), /scale=/);
    // The devicePixelRatio rounded by default: a desktop's 1 as before, a phone's 2.625 3.
    assert.deepEqual([1, 1.25, 1.5, 2, 2.625, 3, 5].map((r) => autoScale(null, r)), [1, 1, 2, 2, 3, 3, 4]);
    assert.equal(autoScale(1, 3), 1);
    assert.deepEqual(autoMode(1280, 520, 1, null), { width: 1280, height: 520 });
    // A Pixel 7's 412 x 565.25 CSS px: 1081.5 x 1483.8 screen px, 3 of them a guest pixel.
    assert.deepEqual(autoMode(412, 565.25, 2.625, null), { width: 360, height: 494 });
    assert.deepEqual(autoMode(412, 565.25, 2.625, 2), { width: 536, height: 741 });
    assert.deepEqual(autoMode(412, 565.25, 2.625, 1), { width: 1080, height: 1483 });
    // Capped at 2560x1600.
    assert.deepEqual(autoMode(2000, 1200, 2, 1), { width: 2560, height: 1600 });
  },

  'keys: characters as a US keyboard types them'() {
    const [SYN, KEY] = [[0, 0, 0], 1];
    assert.deepEqual(keyEvents('a'), [[KEY, 30, 1], SYN, [KEY, 30, 0]]);
    assert.deepEqual(keyEvents('A'), [[KEY, 42, 1], SYN, [KEY, 30, 1], SYN, [KEY, 30, 0], SYN, [KEY, 42, 0]]);
    assert.deepEqual(keyEvents('|'), [[KEY, 42, 1], SYN, [KEY, 43, 1], SYN, [KEY, 43, 0], SYN, [KEY, 42, 0]]);
    assert.deepEqual(keyEvents('\n'), [[KEY, 28, 1], SYN, [KEY, 28, 0]]);
    assert.deepEqual(keyEvents('c', { ctrl: true }), [[KEY, 29, 1], SYN, [KEY, 46, 1], SYN, [KEY, 46, 0], SYN, [KEY, 29, 0]]);
    assert.deepEqual(keyEvents('up', { alt: true }), [[KEY, 56, 1], SYN, [KEY, 103, 1], SYN, [KEY, 103, 0], SYN, [KEY, 56, 0]]);
    assert.deepEqual(keyEvents('Backspace'), [[KEY, 14, 1], SYN, [KEY, 14, 0]]);
    assert.equal(keyEvents('é'), null);
  },

  'keys: characters as the guest layout (kbd=) types them, with AltGr; kbd= checked'() {
    const [SYN, KEY] = [[0, 0, 0], 1];
    // Hungarian: z and y swapped, ö where 0 is on a US keyboard, @ is AltGr+V.
    assert.deepEqual(keyEvents('y', { kbd: 'hu' }), [[KEY, 44, 1], SYN, [KEY, 44, 0]]);
    assert.deepEqual(keyEvents('ö', { kbd: 'hu' }), [[KEY, 11, 1], SYN, [KEY, 11, 0]]);
    assert.deepEqual(keyEvents('0', { kbd: 'hu' }), [[KEY, 41, 1], SYN, [KEY, 41, 0]]);
    assert.deepEqual(keyEvents('@', { kbd: 'hu' }), [[KEY, 100, 1], SYN, [KEY, 47, 1], SYN, [KEY, 47, 0], SYN, [KEY, 100, 0]]);
    assert.deepEqual(keyEvents('Ő', { kbd: 'hu' }), [[KEY, 42, 1], SYN, [KEY, 26, 1], SYN, [KEY, 26, 0], SYN, [KEY, 42, 0]]);
    // German, a variant by its layout's table; an unknown layout as US.
    assert.deepEqual(keyEvents('z', { kbd: 'de-nodeadkeys' }), [[KEY, 21, 1], SYN, [KEY, 21, 0]]);
    assert.deepEqual(keyEvents('ß', { kbd: 'de' }), [[KEY, 12, 1], SYN, [KEY, 12, 0]]);
    assert.deepEqual(keyEvents('z', { kbd: 'xx' }), [[KEY, 44, 1], SYN, [KEY, 44, 0]]);
    assert.equal(keyEvents('ő', { kbd: 'de' }), null);
    assert.equal(displayOptions('#display=1&kbd=hu').kbd, 'hu');
    assert.equal(displayOptions('#display=1&kbd=de-nodeadkeys').kbd, 'de-nodeadkeys');
    assert.throws(() => displayOptions('#display=1&kbd=../x'), /kbd=/);
  },

  '2D: a new scanout all of it, then the damaged rectangle, counted; off clears'() {
    const { memory, u32, damage } = memoryWith({ width: 4, height: 3, rw: 6, rh: 5, sx: 1, sy: 2 });
    const canvas = canvas2d();
    const counts = new Float64Array(2);
    const screen = new Screen({ memory, address: ADDRESS, canvas, render: '2d', counts });
    assert.equal(screen.render, '2d');
    damage(1, 1, 2, 2);
    assert.equal(screen.frame(), true);
    assert.deepEqual([canvas.width, canvas.height], [4, 3]);
    assert.deepEqual(canvas.puts[0].rect, [0, 0, 4, 3]);
    // Pixel (x, y) of the scanout is (x + 1, y + 2) of the resource.
    assert.deepEqual([...canvas.puts[0].image.data.subarray(0, 4)], [1, 2, 7, 9]);
    assert.deepEqual([...canvas.puts[0].image.data.subarray((2 * 4 + 3) * 4, (2 * 4 + 3) * 4 + 4)], [4, 4, 7, 9]);
    assert.deepEqual([...counts], [1, 12]);
    assert.equal(u32[DIRTY + 2], 0);
    // No new serial: nothing; a damage: that rectangle (clipped to the scanout).
    assert.equal(screen.frame(), false);
    damage(2, 1, 9, 2);
    screen.frame();
    assert.deepEqual(canvas.puts[1].rect, [2, 1, 2, 1]);
    assert.deepEqual([...counts], [2, 14]);
    u32[ENABLED] = 0;
    damage(0, 0, 0, 0);
    screen.frame();
    assert.equal(canvas.puts[2], 'clear');
    assert.equal(screen.capture(), null);
  },

  'WebGL 2: the damaged rows straight from the shared memory, then a draw; capture reads it back top first'() {
    const { memory, u32, damage } = memoryWith({ width: 4, height: 3, rw: 6, rh: 5, sx: 1, sy: 2 });
    const canvas = canvasGl();
    const counts = new Float64Array(2);
    const screen = new Screen({ memory, address: ADDRESS, canvas, render: 'webgl', counts });
    assert.equal(screen.render, 'webgl');
    damage(0, 0, 1, 1);
    screen.frame();
    const at = (x, y) => POOL_AT + (y + 2) * 24 + (x + 1) * 4;
    assert.deepEqual(canvas.calls, [['storage', 4, 3], ['upload', 0, 0, 4, 3, 6, memory.buffer, at(0, 0)], ['draw']]);
    damage(1, 2, 3, 3);
    screen.frame();
    assert.deepEqual(canvas.calls.slice(3), [['upload', 1, 2, 2, 1, 6, memory.buffer, at(1, 2)], ['draw']]);
    assert.deepEqual([...counts], [2, 14]);
    // A new size: a new texture.
    u32[WIDTH] = 2;
    damage(0, 0, 2, 2);
    assert.equal(screen.frame(), true);
    assert.deepEqual(canvas.calls.slice(5, 7), [['storage', 2, 3], ['upload', 0, 0, 2, 3, 6, memory.buffer, at(0, 0)]]);
    const image = screen.capture();
    assert.deepEqual([image.width, image.height], [2, 3]);
    assert.deepEqual([image.data[0], image.data[2 * 4], image.data[2 * 2 * 4]], [2, 1, 0]);
  },
};

let failed = 0;
for (const [name, test] of Object.entries(tests)) {
  try {
    await test();
    console.log(`ok   ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL ${name}\n${e.stack}`);
  }
}
console.log(`${Object.keys(tests).length - failed} of ${Object.keys(tests).length} passed`);
process.exit(failed > 0 ? 1 : 0);
