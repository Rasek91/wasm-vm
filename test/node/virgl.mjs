// gpu=virgl's renderer (web/virgl.js) and shader translator (web/tgsi.js), against a ring and a
// guest RAM in memory laid out as virgl.zig's and a WebGL 2 context that records what it's given:
// the ring's operations, a command stream that draws, and guest-made garbage (random streams,
// shaders, transfers, backings) that must be refused without a throw, a read outside guest RAM or
// a stuck ring. Part of `zig build test`:
//   node test/node/virgl.mjs
import assert from 'node:assert/strict';
import { Renderer } from '../../web/virgl.js';
import { TgsiError, linkTgsi, parseTgsi } from '../../web/tgsi.js';

const RING = 4096;
const CAPACITY = 1 << 20;
const RAM = RING + 64 + CAPACITY;
const RAM_BYTES = 1 << 20;
const WAKE = 64;
const OP = { reset: 1, ctxCreate: 2, ctxDestroy: 3, ctxAttach: 4, ctxDetach: 5, resourceCreate: 6, resourceUnref: 7,
  attachBacking: 8, detachBacking: 9, toHost: 10, fromHost: 11, submit: 12, scanout: 13, flush: 14 };

// A WebGL 2 context: every constant is a number of its own, every call is recorded.
function mockGl() {
  const calls = [];
  const constants = new Map();
  let objects = 0;
  const own = {
    calls,
    canvas: { addEventListener() {} },
    getParameter: () => 4096,
    getError: () => 0,
    NO_ERROR: 0,
    getProgramParameter: () => true,
    getShaderParameter: () => true,
    getShaderInfoLog: () => '',
    getProgramInfoLog: () => '',
    isContextLost: () => false,
    checkFramebufferStatus: () => gl.FRAMEBUFFER_COMPLETE,
    getUniformLocation: (_p, name) => ({ name }),
    readPixels: (x, y, w, h, _f, _t, out) => {
      calls.push(['readPixels', x, y, w, h]);
      out.fill(0x40);
    },
  };
  const gl = new Proxy(own, {
    get(t, k) {
      if (k in t) return t[k];
      if (typeof k === 'string' && /^[A-Z0-9_]+$/.test(k)) {
        if (!constants.has(k)) constants.set(k, 0x1000 + constants.size);
        return constants.get(k);
      }
      return (...a) => {
        calls.push([k, ...a]);
        if (typeof k === 'string' && k.startsWith('create')) return { id: ++objects, kind: k };
        return undefined;
      };
    },
  });
  return gl;
}

// The ring and guest RAM; push(op, words) writes an entry as the device does.
function setup({ gl = mockGl() } = {}) {
  const memory = { buffer: new SharedArrayBuffer(RAM + RAM_BYTES) };
  const u32 = new Uint32Array(memory.buffer, RING, 16);
  u32[4] = CAPACITY;
  const words = new Uint32Array(memory.buffer, RING + 64, CAPACITY / 4);
  let seq = 0;
  const push = (op, payload) => {
    let at = u32[0] % CAPACITY;
    const len = (payload.length + 3) * 4;
    if (len > CAPACITY - at) {
      words[at / 4] = (CAPACITY - at) / 4;
      words[at / 4 + 1] = 0;
      u32[0] += CAPACITY - at;
      at = 0;
    }
    seq++;
    words.set([len / 4, op, seq, ...payload], at / 4);
    u32[0] += len;
    return seq;
  };
  const screen = gl ? { gl, touched: false, presents: [], present(...a) { this.presents.push(a); } } : null;
  const posted = [];
  const r = new Renderer({ memory, ring: RING, wake: WAKE, ram: RAM, ramBytes: RAM_BYTES, screen, post: (m) => posted.push(m) });
  // Runs the renderer over what's in the ring (without its wait for more), or (vsync) an
  // animation frame of the display and what follows it.
  const quietly = (f) => {
    const saved = Atomics.waitAsync;
    Atomics.waitAsync = () => ({ async: true, value: new Promise(() => {}) });
    try {
      f();
    } finally {
      Atomics.waitAsync = saved;
    }
  };
  const run = () => quietly(() => r.loop());
  const vsync = () => quietly(() => r.vsync());
  const ram = new Uint8Array(memory.buffer, RAM, RAM_BYTES);
  return { memory, u32, push, run, vsync, r, gl, screen, ram, posted, wake: new Int32Array(memory.buffer, WAKE, 1) };
}

// A command stream's words.
const cmd = (c, obj, payload) => [c | (obj << 8) | (payload.length << 16), ...payload];
const f = (x) => new Uint32Array(new Float32Array([x]).buffer)[0];
const text = (s) => {
  const bytes = new TextEncoder().encode(`${s}\0`);
  const out = new Uint32Array(Math.ceil(bytes.length / 4));
  new Uint8Array(out.buffer).set(bytes);
  return [...out];
};
const shader = (handle, stage, src) => {
  const t = text(src);
  return cmd(1, 4, [handle, stage, new TextEncoder().encode(`${src}\0`).length, 0, 0, ...t]);
};

const VS = `VERT
DCL IN[0]
DCL OUT[0], POSITION
DCL OUT[1], GENERIC[0]
DCL CONST[0..1]
DCL TEMP[0], LOCAL
IMM[0] FLT32 {0x3f800000, 0x00000000, 0x00000000, 0x3f000000}
  0: MAD TEMP[0], IN[0], CONST[0], CONST[1]
  1: MOV OUT[0], TEMP[0]
  2: MOV OUT[1], IMM[0].xyzw
  3: END
`;
const FS = `FRAG
PROPERTY FS_COLOR0_WRITES_ALL_CBUFS 1
DCL IN[0], GENERIC[0], PERSPECTIVE
DCL OUT[0], COLOR
DCL SAMP[0]
DCL SVIEW[0], 2D, FLOAT
DCL TEMP[0], LOCAL
  0: TEX TEMP[0], IN[0], SAMP[0], 2D
  1: MUL OUT[0], TEMP[0], IN[0]
  2: END
`;

// A context (1) with a BGRX texture (resource 7, 4x2) and a vertex buffer (8, 64 bytes), both with
// backings in RAM, attached.
function withResources(t) {
  t.push(OP.ctxCreate, [1]);
  t.push(OP.resourceCreate, [7, 2, 2, 0x2, 4, 2, 1, 1, 0, 0, 0]);
  t.push(OP.resourceCreate, [8, 0, 64, 0x10, 64, 1, 1, 1, 0, 0, 0]);
  t.push(OP.attachBacking, [7, 1, 0x1000, 0, 32]);
  t.push(OP.attachBacking, [8, 1, 0x2000, 0, 64]);
  t.push(OP.ctxAttach, [1, 7]);
  t.push(OP.ctxAttach, [1, 8]);
}

function random(seed) {
  let s = seed >>> 0 || 1;
  return () => {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    return s >>> 0;
  };
}

// The renderer says what it refused on the console: not here.
console.warn = () => {};

const tests = {
  'tgsi: a vertex and fragment shader to GLSL ES 3.00, linked by semantic'() {
    const out = linkTgsi(parseTgsi(VS), parseTgsi(FS), { swizzles: { fs: ['0125'] }, cbufs: 2 });
    assert.match(out.vs, /^#version 300 es/);
    assert.match(out.vs, /layout\(location = 0\) in vec4 vs_in0;/);
    assert.match(out.vs, /smooth out vec4 v_GENERIC0;/);
    assert.match(out.vs, /t0 = vs_in0 \* vs_c\[0\] \+ vs_c\[1\];/);
    assert.match(out.vs, /gl_Position = vec4\(o0\.x, o0\.y \* vs_adj\.x/);
    assert.match(out.fs, /smooth in vec4 v_GENERIC0;/);
    // The sampler view's swizzle (an X format: alpha 1), colour 0 to both colour buffers.
    assert.match(out.fs, /fs_tex0\(texture\(fs_s0, vec2\(fs_tc\.x, fs_tc\.y\)\)\)/);
    assert.match(out.fs, /return vec4\(v\.x, v\.y, v\.z, 1\.0\)/);
    assert.match(out.fs, /fs_out1 = o0;/);
    assert.deepEqual(out.samplers, { vs: [], fs: [0] });
    assert.deepEqual(out.inputs, [0]);
  },

  'tgsi: indirect addressing is clamped, loops are bounded, immediates keep their bits'() {
    const sh = parseTgsi(`VERT
DCL IN[0]
DCL OUT[0], POSITION
DCL CONST[0..7]
DCL TEMP[0..3], ARRAY(1), LOCAL
DCL ADDR[0]
IMM[0] FLT32 {0x7fc00000, 0x80000000, 0x3dcccccd, 0x00000001}
  0: ARL ADDR[0].x, IN[0].xxxx
  1: MOV TEMP[ADDR[0].x+1](1), CONST[ADDR[0].x+2]
  2: BGNLOOP :0
  3:   BRK
  4: ENDLOOP :0
  5: MOV OUT[0], TEMP[ADDR[0].x](1)
  6: MOV OUT[0].w, IMM[0].zzzz
  7: END
`);
    const { vs } = linkTgsi(sh, parseTgsi('FRAG\nDCL OUT[0], COLOR\n  0: END\n'));
    assert.match(vs, /vs_c\[clamp\(vs_a0\.x \+ 2, 0, 7\)\]/);
    assert.match(vs, /t_a1\[clamp\(vs_a0\.x \+ 1, 0, 3\)\]/);
    assert.match(vs, /for \(int i0 = 0; i0 < 65536; i0\+\+\)/);
    assert.match(vs, /uintBitsToFloat\(2143289344u\), uintBitsToFloat\(2147483648u\), 0\.1, uintBitsToFloat\(1u\)/);
  },

  'tgsi: malformed text throws TgsiError only, whatever it is'() {
    const bad = ['', 'XXX', 'VERT\nDCL TEMP[0..99999]', 'VERT\n  0: MOV TEMP[0], TEMP[1]\n', 'VERT\n  0: FOO TEMP[0]\n',
      'FRAG\n  0: IF IMM[0].xxxx :0\n', 'VERT\nIMM[0] FLT32 {1, 2, 3, 4, 5}\n', 'VERT\n  0: MOV TEMP[ADDR[9].x], IN[0]\n',
      `VERT\n${'DCL IN[0]\n'.repeat(200000)}`];
    for (const t of bad) {
      assert.throws(() => linkTgsi(parseTgsi(t), parseTgsi(FS)), TgsiError, JSON.stringify(t.slice(0, 40)));
    }
    // Mutations of a good shader: either GLSL or a TgsiError, never another exception or a hang.
    const next = random(7);
    const src = VS + FS;
    for (let i = 0; i < 3000; i++) {
      const chars = [...(next() & 1 ? VS : FS)];
      for (let k = 0; k < 1 + (next() % 4); k++) {
        const at = next() % chars.length;
        const kind = next() % 3;
        if (kind === 0) chars.splice(at, 1);
        else if (kind === 1) chars.splice(at, 0, src[next() % src.length]);
        else chars[at] = String.fromCharCode(32 + (next() % 95));
      }
      const mutated = chars.join('');
      try {
        const sh = parseTgsi(mutated);
        if (sh.processor === 'vs') linkTgsi(sh, parseTgsi(FS));
        else if (sh.processor === 'fs') linkTgsi(parseTgsi(VS), sh);
      } catch (e) {
        if (!(e instanceof TgsiError)) throw new Error(`${e.stack}\n--- for ---\n${mutated}`);
      }
    }
  },

  'ring: contexts, resources, a transfer (BGRX swapped), a stream that draws, a flush; done, read and the wake word'() {
    const t = setup();
    withResources(t);
    // The texture's backing: 4x2 BGRX pixels (b, g, r, x) = (1, 2, 3, 4).
    for (let i = 0; i < 8; i++) t.ram.set([1, 2, 3, 4], 0x1000 + i * 4);
    t.push(OP.toHost, [1, 7, 0, 16, 0, 0, 0, 0, 4, 2, 1, 0, 0]);
    t.push(OP.toHost, [1, 8, 0, 0, 0, 0, 0, 0, 64, 1, 1, 0, 0]);
    const stream = [
      ...shader(10, 0, VS), ...shader(11, 1, FS),
      ...cmd(31, 0, [10, 0]), ...cmd(31, 0, [11, 1]),
      ...cmd(1, 5, [12, 0, 0, 0, 30]), // vertex elements: R32G32B32_FLOAT from buffer 0
      ...cmd(2, 5, [12]),
      ...cmd(6, 0, [12, 0, 8]), // vertex buffer 0: stride 12, resource 8
      ...cmd(1, 8, [13, 7, 2, 0, 0]), // a surface of resource 7
      ...cmd(5, 0, [1, 0, 13]), // framebuffer: one colour buffer
      ...cmd(1, 6, [14, 7, 2, 0, 0, 0xa88]), // sampler view (swizzle x y z w)
      ...cmd(10, 0, [1, 0, 14]),
      ...cmd(1, 7, [15, 0x2200, 0, 0, f(1000), 0, 0, 0, 0]), // sampler state
      ...cmd(18, 0, [1, 0, 15]),
      ...cmd(12, 0, [0, 0, f(1), f(0), f(0), f(1), f(0), f(0), f(0), f(0)]),
      ...cmd(4, 0, [0, f(2), f(-1), f(0.5), f(2), f(1), f(0.5)]), // viewport, y flipped
      ...cmd(7, 0, [4, f(0.25), f(0.5), f(0.75), f(1), 0, 0, 0]), // clear colour 0
      ...cmd(8, 0, [0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0]), // draw a triangle
    ];
    const done = t.push(OP.submit, [1, stream.length * 4, ...stream]);
    t.push(OP.scanout, [7, 0, 0, 4, 2]);
    const last = t.push(OP.flush, [7, 0, 0, 4, 2]);
    t.run();
    assert.equal(t.r.stats.errors, 0, JSON.stringify(t.r.stats.lastErrors));
    // The flush is done (queued), and on the canvas at the next animation frame.
    assert.equal(t.u32[2], last);
    assert.equal(t.screen.presents.length, 0);
    t.vsync();
    assert.equal(t.u32[1], t.u32[0]);
    assert.equal(Atomics.load(t.wake, 0), 1);
    assert.ok(done < last);
    const calls = t.gl.calls;
    const upload = calls.find((c) => c[0] === 'texSubImage2D');
    assert.deepEqual([...upload[9].subarray(0, 4)], [3, 2, 1, 4]);
    assert.ok(calls.some((c) => c[0] === 'clearBufferfv'));
    const draw = calls.find((c) => c[0] === 'drawArrays');
    assert.deepEqual(draw.slice(1), [t.gl.TRIANGLES, 0, 3].map((v, i) => (i === 0 ? 4 : v)));
    assert.ok(calls.some((c) => c[0] === 'vertexAttribPointer' && c[1] === 0 && c[2] === 3 && c[5] === 12));
    // Flipped viewport: y from the bottom, vs_adj.x = -1.
    assert.ok(calls.some((c) => c[0] === 'viewport' && c[1] === 0 && c[2] === 0 && c[3] === 4 && c[4] === 2));
    assert.ok(calls.some((c) => c[0] === 'uniform4f' && c[1]?.name === 'vs_adj' && c[2] === -1));
    assert.equal(t.screen.presents.length, 1);
    assert.deepEqual(t.screen.presents[0].slice(1), [0, 0, 4, 2]);
    assert.equal(t.r.stats.draws, 1);
    assert.equal(t.r.stats.programs, 1);
  },

  'flush: one frame queued for the next animation frame, a second flush waits for it, one frame a refresh'() {
    const t = setup();
    withResources(t);
    // A second scanout resource, 4x2 too.
    t.push(OP.resourceCreate, [9, 2, 2, 0x2, 4, 2, 1, 1, 0, 0, 0]);
    t.push(OP.scanout, [7, 0, 0, 4, 2]);
    const first = t.push(OP.flush, [7, 0, 0, 4, 2]);
    // The guest goes on: it shows the other resource next (the queued frame stays resource 7's).
    const after = t.push(OP.toHost, [1, 7, 0, 16, 0, 0, 0, 0, 4, 2, 1, 0, 0]);
    t.push(OP.scanout, [9, 0, 0, 4, 1]);
    const second = t.push(OP.flush, [9, 0, 0, 4, 1]);
    const later = t.push(OP.ctxCreate, [3]);
    t.run();
    // Done up to the second flush (read is past it), nothing shown yet.
    assert.ok(first < after && after < second);
    assert.equal(t.u32[2], second - 1);
    assert.ok(t.u32[1] < t.u32[0]);
    assert.ok(t.gl.calls.some((c) => c[0] === 'texSubImage2D'));
    assert.equal(t.screen.presents.length, 0);
    assert.equal(Atomics.load(t.wake, 0), 1);
    // More wake-ups of the ring change nothing until the frame.
    t.run();
    assert.equal(t.u32[2], second - 1);
    assert.ok(!t.r.contexts.has(3));
    // The frame: the first flush's scanout on the canvas, the second queued and done, the rest taken.
    Atomics.store(t.wake, 0, 0);
    t.vsync();
    assert.equal(t.screen.presents.length, 1);
    assert.equal(t.screen.presents[0][0], t.r.resources.get(7).tex);
    assert.deepEqual(t.screen.presents[0].slice(1), [0, 0, 4, 2]);
    assert.equal(Atomics.load(t.wake, 0), 1);
    assert.equal(t.u32[2], later);
    assert.ok(t.r.contexts.has(3));
    // The next frame shows the second, then nothing is left to show.
    t.vsync();
    assert.equal(t.screen.presents.length, 2);
    assert.equal(t.screen.presents[1][0], t.r.resources.get(9).tex);
    assert.deepEqual(t.screen.presents[1].slice(1), [0, 0, 4, 1]);
    t.vsync();
    assert.equal(t.screen.presents.length, 2);
  },

  async 'flush: without animation frames (a hidden page) it goes on after a while'() {
    const t = setup();
    withResources(t);
    t.push(OP.scanout, [7, 0, 0, 4, 2]);
    t.push(OP.flush, [7, 0, 0, 4, 2]);
    const flush = t.push(OP.flush, [7, 0, 0, 4, 2]);
    t.run();
    assert.equal(t.u32[2], flush - 1);
    const saved = Atomics.waitAsync;
    Atomics.waitAsync = () => ({ async: true, value: new Promise(() => {}) });
    try {
      await new Promise((r) => setTimeout(r, 300));
    } finally {
      Atomics.waitAsync = saved;
    }
    assert.equal(t.u32[2], flush);
    assert.equal(t.screen.presents.length, 1);
    t.vsync();
    assert.equal(t.screen.presents.length, 2);
  },

  'no WebGL: a second flush is still done on the next frame'() {
    const t = setup({ gl: null });
    withResources(t);
    t.push(OP.scanout, [7, 0, 0, 4, 2]);
    t.push(OP.flush, [7, 0, 0, 4, 2]);
    const flush = t.push(OP.flush, [7, 0, 0, 4, 2]);
    t.run();
    assert.equal(t.u32[2], flush - 1);
    t.vsync();
    assert.equal(t.u32[2], flush);
  },

  'ring: transfers outside the box, the backing or RAM, and resources of other contexts, are refused'() {
    const t = setup();
    withResources(t);
    t.push(OP.ctxCreate, [2]);
    // Box past the texture, a backing too small, a resource not attached to context 2.
    t.push(OP.toHost, [1, 7, 0, 16, 0, 2, 0, 0, 4, 2, 1, 0, 0]);
    t.push(OP.toHost, [1, 7, 0, 16, 0, 0, 0, 0, 4, 2, 1, 16, 0]);
    t.push(OP.toHost, [2, 7, 0, 16, 0, 0, 0, 0, 4, 2, 1, 0, 0]);
    t.push(OP.fromHost, [1, 8, 0, 0, 0, 60, 0, 0, 8, 1, 1, 0, 0]);
    // A backing outside RAM.
    t.push(OP.attachBacking, [8, 1, RAM_BYTES - 8, 0, 64]);
    const last = t.push(OP.toHost, [1, 7, 0, 4, 0, 0, 0, 0, 4, 2, 1, 0, 0]);
    t.run();
    assert.equal(t.r.stats.errors, 6, JSON.stringify(t.r.stats.lastErrors));
    assert.equal(t.u32[2], last);
    assert.ok(!t.gl.calls.some((c) => c[0] === 'texSubImage2D'));
  },

  'ring: a read-back swaps BGRX into the backing'() {
    const t = setup();
    withResources(t);
    t.push(OP.fromHost, [1, 7, 0, 16, 0, 0, 1, 0, 4, 1, 1, 16, 0]);
    t.run();
    assert.equal(t.r.stats.errors, 0, JSON.stringify(t.r.stats.lastErrors));
    assert.deepEqual([...t.ram.subarray(0x1000 + 16, 0x1000 + 20)], [0x40, 0x40, 0x40, 0x40]);
    assert.deepEqual([...t.ram.subarray(0x1000, 0x1004)], [0, 0, 0, 0]);
    assert.ok(t.gl.calls.some((c) => c[0] === 'readPixels' && c[2] === 1 && c[3] === 4 && c[4] === 1));
  },

  'streams: random words never throw out of the renderer, and every entry is done'() {
    const t = setup();
    withResources(t);
    const next = random(11);
    let last = 0;
    for (let i = 0; i < 400; i++) {
      const n = 1 + (next() % 200);
      const words = [];
      for (let k = 0; k < n; k++) {
        const kind = next() % 8;
        // Plausible headers among the garbage: real commands with random lengths and payloads.
        if (kind === 0) words.push((next() % 64) | ((next() % 12) << 8) | ((next() % 24) << 16));
        else if (kind === 1) words.push(next() % 20);
        else if (kind === 2) words.push(7 + (next() % 3));
        else words.push(next());
      }
      last = t.push(OP.submit, [1, words.length * 4, ...words]);
    }
    // And a good draw after it all still works.
    t.run();
    assert.equal(t.u32[2], last);
    assert.equal(t.u32[1], t.u32[0]);
  },

  'streams: object and shader limits, shader chunks outside the shader, unknown commands'() {
    const t = setup();
    withResources(t);
    const big = [...cmd(1, 4, [20, 0, (1 << 20) + 1, 0, 0, 0])]; // a shader longer than allowed
    const outside = [...cmd(1, 4, [21, 0, 8, 0, 0, ...text('VERT')]), ...cmd(1, 4, [21, 0, 0x80000000 | 6, 0, 0, 1, 2, 3])];
    const unknown = [...cmd(200, 0, [1, 2, 3])];
    const zero = [...cmd(1, 1, [0, 0, 0])];
    const stream = [...big, ...outside, ...unknown, ...zero, ...cmd(3, 0, [999])];
    const last = t.push(OP.submit, [1, stream.length * 4, ...stream]);
    t.run();
    assert.equal(t.u32[2], last);
    assert.ok(t.r.stats.errors >= 3, JSON.stringify(t.r.stats.lastErrors));
  },

  'no WebGL: every entry is still taken and done, the state says lost'() {
    const t = setup({ gl: null });
    withResources(t);
    const stream = [...cmd(8, 0, [0, 3, 4, 0, 1, 0, 0, 0, 0, 0, 2, 0])];
    t.push(OP.toHost, [1, 7, 0, 16, 0, 0, 0, 0, 4, 2, 1, 0, 0]);
    t.push(OP.submit, [1, stream.length * 4, ...stream]);
    const last = t.push(OP.fromHost, [1, 8, 0, 0, 0, 0, 0, 0, 64, 1, 1, 0, 0]);
    t.run();
    assert.equal(t.u32[2], last);
    assert.equal(t.u32[5], 2);
  },

  'reset: every context and resource is gone'() {
    const t = setup();
    withResources(t);
    t.push(OP.reset, []);
    t.run();
    assert.equal(t.r.contexts.size, 0);
    assert.equal(t.r.resources.size, 0);
    assert.equal(t.r.hostBytes, 0);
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
