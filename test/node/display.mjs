// The display's options and its Screen (web/display.js), which puts the guest's frames on the
// canvas: against a display in memory laid out as gpu.zig's, with a 2D context and a WebGL 2
// context that record what they're given. Part of `zig build test`:
//   node test/node/display.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { Display, Screen, autoMode, autoScale, comboEvents, displayOptions, fitScale, gpuKinds, keyEvents, largePool, tabletPosition } from '../../web/display.js';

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
    assert.deepEqual(displayOptions('#display=1'), { width: 1024, height: 768, auto: false, view: 'fit', scale: null, render: 'webgl', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=auto&render=main'), { width: 1024, height: 768, auto: true, view: 'auto', scale: null, render: 'main', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=2560x1600&render=offscreen'), { width: 2560, height: 1600, auto: false, view: 'fit', scale: null, render: 'offscreen', gpu: '2d', kbd: null, desktop: '1' });
    assert.deepEqual(displayOptions('#display=800x600&gpu=virgl'), { width: 800, height: 600, auto: false, view: 'fit', scale: null, render: 'webgl', gpu: 'virgl', kbd: null, desktop: '1' });
    assert.throws(() => displayOptions('#display=3841x2160'), /3840x2160/);
    assert.deepEqual([displayOptions('#display=3840x2160').width, displayOptions('#display=3840x2160').height], [3840, 2160]);
    assert.throws(() => displayOptions('#display=1&render=gpu'), /render=/);
    // view=: for a mode that isn't auto.
    assert.equal(displayOptions('#display=1&view=100').view, '100');
    assert.equal(displayOptions('#display=800x600&view=fit').view, 'fit');
    assert.equal(displayOptions('#display=auto&view=100').view, 'auto');
    assert.throws(() => displayOptions('#display=1&view=200'), /view=/);
    assert.equal(displayOptions('#display=1&gpu=venus').gpu, 'venus');
    assert.equal(displayOptions('#display=1&gpu=venus,virgl').gpu, 'virgl,venus');
    assert.deepEqual(gpuKinds('virgl,venus'), { gl: true, venus: true });
    assert.deepEqual(gpuKinds('venus'), { gl: false, venus: true });
    assert.deepEqual(gpuKinds('2d'), { gl: false, venus: false });
    assert.throws(() => displayOptions('#display=1&gpu=vulkan'), /gpu=/);
  },

  'options: the image\'s display by default, #display=0, desktop='() {
    // An image whose vm.json has "display" (the desktop demo's auto): on without #display=.
    assert.equal(displayOptions('', null), null);
    assert.deepEqual(displayOptions('', '1'), { width: 1024, height: 768, auto: false, view: 'fit', scale: null, render: 'webgl', gpu: '2d', kbd: null, desktop: '1' });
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
    // Capped at 2560x1600, with the large pool at 3840x2160.
    assert.deepEqual(autoMode(2000, 1200, 2, 1), { width: 2560, height: 1600 });
    assert.deepEqual(autoMode(3840, 2010, 1, null, true), { width: 3840, height: 2010 });
    assert.deepEqual(autoMode(5120, 2880, 1, null, true), { width: 3840, height: 2160 });
  },

  'the large pool: only for a mode above 2560x1600, asked for or as large as the screen'() {
    const fixed = displayOptions('#display=1');
    const auto = displayOptions('#display=auto');
    assert.equal(largePool(fixed), false);
    assert.equal(largePool(displayOptions('#display=2560x1600')), false);
    assert.equal(largePool(displayOptions('#display=3840x2160')), true);
    assert.equal(largePool(displayOptions('#display=1920x1601')), true);
    // Screens, by their size in CSS px and their devicePixelRatio: Full HD, 1440p, a 4K one at 150 and 200 %,
    // a phone; a 4K one at 100 %, a wide one. (The View menu turns auto on later: the same for both.)
    for (const options of [fixed, auto]) {
      for (const [width, height, ratio] of [[1920, 1080, 1], [2560, 1440, 1], [2560, 1440, 1.5], [1920, 1080, 2], [412, 915, 2.625]]) {
        assert.equal(largePool(options, { width, height }, ratio), false, `${width}x${height}`);
      }
      assert.equal(largePool(options, { width: 3840, height: 2160 }, 1), true);
      assert.equal(largePool(options, { width: 3440, height: 1440 }, 1), true);
    }
    assert.equal(largePool(displayOptions('#display=auto&scale=1'), { width: 1920, height: 1080 }, 2), true);
  },

  'fit: a fixed mode as large as there\'s room, whole steps sharp; 100 % and auto a whole number of screen pixels'() {
    const of = (hash, w, h, area, ratio = 1) => {
      const { scale, sharp } = fitScale(displayOptions(hash), w, h, { width: area[0], height: area[1] }, ratio);
      return [Math.round(scale * 1000) / 1000, sharp];
    };
    const FIT = '#display=1';
    // Smaller, as before; larger too, smoothed between whole steps.
    assert.deepEqual(of(FIT, 1024, 768, [512, 600]), [0.5, false]);
    assert.deepEqual(of(FIT, 1024, 768, [1536, 1152]), [1.5, false]);
    // A whole step if that fills nine tenths of the room.
    assert.deepEqual(of(FIT, 1024, 768, [1100, 800]), [1, false]);
    assert.deepEqual(of(FIT, 1024, 768, [2048, 1536]), [2, true]);
    assert.deepEqual(of(FIT, 1024, 768, [2560, 1600]), [2, true]);
    assert.deepEqual(of(FIT, 1024, 768, [2560, 1800]), [2.344, false]);
    // In the screen's pixels: a phone's 2.625 of them a CSS px shows 1024x768 one to one.
    assert.deepEqual(of(FIT, 1024, 768, [412, 565], 2.625), [0.381, false]);
    assert.deepEqual(of(FIT, 1024, 768, [720, 560], 1.5), [0.667, false]);
    assert.deepEqual(of(FIT, 1024, 768, [1100, 800], 2), [1, true]);
    // 100 %: what auto takes, whatever the room.
    const FULL = '#display=1&view=100';
    assert.deepEqual(of(FULL, 1024, 768, [512, 600]), [1, false]);
    assert.deepEqual(of(FULL, 3840, 2160, [1280, 700], 2), [1, true]);
    assert.deepEqual(of(FULL, 1024, 768, [2560, 1600], 1.5), [1.333, true]);
    // auto: never larger, smaller until the guest has the new size.
    const AUTO = '#display=auto';
    assert.deepEqual(of(AUTO, 1024, 768, [2560, 1600]), [1, false]);
    assert.deepEqual(of(AUTO, 1024, 768, [2560, 1600], 2), [1, true]);
    assert.deepEqual(of(AUTO, 1024, 768, [512, 600]), [0.5, false]);
  },

  'pointer: the pixel under it is the one the guest gets, at every scale'() {
    // (As libinput and the kernel's users map it: 0 to 32767 onto the width.)
    const guest = (v, n) => (v * n) / 32768;
    for (const [w, h] of [[1024, 768], [64, 64], [2560, 1600], [3840, 2160], [1432, 817]]) {
      for (const scale of [1, 2, 3, 0.4, 1.5, 1 / 1.5, 2.344]) {
        const shown = { width: w * scale, height: h * scale };
        for (const [px, py] of [[0, 0], [1, 1], [w - 1, h - 1], [w >> 1, h >> 1], [w - 7, 5], [31, h - 2]]) {
          // The pixel's top left corner, its middle, and near its bottom right one.
          for (const part of [0, 0.5, 0.95]) {
            const [x, y] = tabletPosition((px + part) * scale, (py + part) * scale, shown, { width: w, height: h });
            assert.deepEqual([Math.floor(guest(x, w)), Math.floor(guest(y, h))], [px, py], `${w}x${h} at ${scale}: ${px},${py}`);
            // (Not at the pixel's edge: a guest may round.)
            assert.ok(guest(x, w) - px < 0.5 && guest(y, h) - py < 0.5);
          }
        }
        // Beyond the picture (a drag that left it): its edge.
        assert.deepEqual(tabletPosition(-50, 1e6, shown, { width: w, height: h }), [tabletPosition(0, 0, shown, { width: w, height: h })[0],
          tabletPosition(0, shown.height - 0.01, shown, { width: w, height: h })[1]]);
      }
    }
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

  'keys: the Keys menu\'s combinations: the modifiers in order, the key, all let go in the opposite order'() {
    const [SYN, KEY] = [[0, 0, 0], 1];
    // The keys pressed (+) and let go (-), a SYN between any two.
    const order = (events) => {
      events.forEach((e, i) => assert.equal(e[0], i % 2 ? SYN[0] : KEY));
      return events.filter((e) => e[0] === KEY).map(([, code, down]) => `${down ? '+' : '-'}${code}`).join(' ');
    };
    const html = readFileSync(new URL('../../web/console.html', import.meta.url), 'utf8');
    const menu = [...html.matchAll(/data-keys="([^"]+)"/g)].map((m) => m[1]);
    const consoles = [59, 60, 61, 62, 63, 64, 65].map((f) => `+29 +56 +${f} -${f} -56 -29`);
    assert.deepEqual(menu.map((combo) => order(comboEvents(combo))), ['+29 +56 +111 -111 -56 -29', '+29 +56 +14 -14 -56 -29',
      '+56 +15 -15 -56', '+56 +62 -62 -56', '+29 +17 -17 -29', '+29 +20 -20 -29', '+29 +49 -49 -29', '+125 -125', '+99 -99', ...consoles]);
    // A letter is the key that types it in the guest: w is where z is on a US keyboard.
    assert.equal(order(comboEvents('ctrl+w', { kbd: 'fr' })), '+29 +44 -44 -29');
    // With modifiers armed too; none twice, and none the visitor holds down himself is let go.
    assert.equal(order(comboEvents('PrintScreen', { alt: true, shift: true })), '+56 +42 +99 -99 -42 -56');
    assert.equal(order(comboEvents('alt+Tab', { alt: true, shift: true })), '+56 +42 +15 -15 -42 -56');
    assert.equal(order(comboEvents('Meta', { meta: true })), '+125 -125');
    assert.equal(order(comboEvents('alt+Tab', { held: new Set([56]) })), '+15 -15');
    assert.equal(order(keyEvents('A', { shift: true, meta: true })), '+42 +125 +30 -30 -125 -42');
  },

  'keys: modifiers armed for the next key wait for it and stay with none; keys held are let go'() {
    let armed = { ctrl: true, meta: true };
    const sent = [];
    const d = Object.assign(Object.create(Display.prototype), { pressed: new Set(), devices: { keyboard: 1 },
      send: (device, events) => sent.push(...events.filter((e) => e[0] === 1).map(([, code, down]) => (down ? code : -code))),
      modifiers: () => {
        const taken = armed;
        armed = {};
        return taken;
      } });
    // (Shift, pressed: not the next key yet.)
    assert.equal(d.armed(42), null);
    d.pressed.add(42);
    d.send(1, d.armed(33));
    assert.deepEqual(sent.splice(0), [29, 125, 33, -33, -125, -29]);
    assert.equal(d.armed(33), null);
    d.pressed.add(33);
    d.letGo();
    assert.deepEqual(sent.splice(0), [-42, -33]);
    d.letGo();
    assert.deepEqual(sent, []);
  },

  'keys: on a Mac, whose browsers report no release while Cmd is held, Cmd\'s own lets go of the other keys'() {
    const run = (apple, keys) => {
      const sent = [];
      const canvas = Object.assign(new EventTarget(), { style: {} });
      globalThis.document = new EventTarget();
      const d = Object.assign(Object.create(Display.prototype), { canvas, apple, pressed: new Set(), counters: { keys: 0 },
        devices: { keyboard: 1 }, closed: new AbortController(), send: (device, events) => sent.push(...events.map(([, code, down]) => (down ? code : -code))) });
      d.listen();
      for (const key of keys) {
        canvas.dispatchEvent(Object.assign(new Event(key[0] === '+' ? 'keydown' : 'keyup', { cancelable: true }), { code: key.slice(1), repeat: false }));
      }
      delete globalThis.document;
      return sent;
    };
    const [META, SHIFT, A, S, D] = [125, 42, 30, 31, 32];
    // Shift is still held after it (its release is reported); A was pressed before Cmd, S and D with it.
    const keys = ['+ShiftLeft', '+KeyA', '+MetaLeft', '+KeyS', '+KeyD', '-MetaLeft', '-ShiftLeft'];
    assert.deepEqual(run(true, keys), [SHIFT, A, META, S, D, -A, -S, -D, -META, -SHIFT]);
    // Elsewhere every release comes: D is still held, and let go once.
    assert.deepEqual(run(false, ['+MetaLeft', '+KeyS', '-KeyS', '+KeyD', '-MetaLeft', '-KeyD']), [META, S, -S, D, -META, -D]);
    // On a Mac too, a release that comes after all isn't sent twice.
    assert.deepEqual(run(true, ['+MetaLeft', '+KeyD', '-MetaLeft', '-KeyD']), [META, D, -D, -META]);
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
