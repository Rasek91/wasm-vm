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
    getUniformBlockIndex: () => 0,
    getActiveUniformBlockParameter: () => 64,
    getBufferSubData: (target, src, dst, dstOffset, n) => {
      calls.push(['getBufferSubData', target, src, dstOffset, n]);
      dst.fill(0x5a, dstOffset, dstOffset + n);
    },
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
  // (Until the ring is empty: a slow machine's slice may be up before.)
  const run = () => quietly(() => {
    do r.loop();
    while (u32[1] !== u32[0] && !r.flip && !r.pending);
  });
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
const VS_INT = `VERT
DCL IN[0]
DCL IN[1]
DCL OUT[0], POSITION
DCL OUT[1], GENERIC[0]
DCL CONST[0]
DCL CONST[1][0..3]
DCL TEMP[0..1], LOCAL
DCL ADDR[0]
IMM[0] UINT32 {1, 2, 3, 4294967295}
  0: UARL ADDR[0].x, IN[1].xxxx
  1: MOV TEMP[0], CONST[1][ADDR[0].x+1]
  2: UADD TEMP[1], -TEMP[0], IMM[0]
  3: USHR TEMP[1].x, TEMP[1].xxxx, IMM[0].yyyy
  4: ISLT TEMP[1].y, IN[1].xxxx, IMM[0].zzzz
  5: UCMP TEMP[1].z, TEMP[1].yyyy, IMM[0].xxxx, IMM[0].wwww
  6: MOV OUT[1], TEMP[1]
  7: MOV OUT[0], IN[0]
  8: END
`;
const FS_INT = `FRAG
DCL IN[0], GENERIC[0], CONSTANT
DCL OUT[0], COLOR
DCL OUT[1], COLOR[1]
DCL SAMP[0]
DCL SVIEW[0], 2D, UINT
DCL TEMP[0..2], LOCAL
IMM[0] UINT32 {0, 7, 0, 0}
  0: MOV TEMP[0].xy, IN[0].xyyy
  1: MOV TEMP[0].w, IMM[0].xxxx
  2: TXF TEMP[1], TEMP[0], SAMP[0], 2D
  3: TXQ TEMP[2], IMM[0].xxxx, SAMP[0], 2D
  4: UDIV TEMP[1].x, TEMP[1].xxxx, IMM[0].yyyy
  5: UMAD TEMP[1].y, TEMP[2].wwww, TEMP[2].xxxx, IN[0].zzzz
  6: MOV OUT[0], TEMP[1]
  7: INEG OUT[1], TEMP[2]
  8: END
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
    assert.match(out.vs, /layout\(location = 0\) in highp vec4 vs_in0;/);
    assert.match(out.vs, /smooth out vec4 v_GENERIC0;/);
    // Registers hold bits: read as the instruction's type, written back as bits.
    assert.match(out.vs, /t0 = floatBitsToUint\(vs_in0 \* uintBitsToFloat\(vs_c\[0\]\) \+ uintBitsToFloat\(vs_c\[1\]\)\);/);
    assert.match(out.vs, /uniform uvec4 vs_c\[2\];/);
    assert.match(out.vs, /p = uintBitsToFloat\(o0\);\n  gl_Position = vec4\(p\.x, p\.y \* vs_adj\.x/);
    assert.match(out.fs, /smooth in vec4 v_GENERIC0;/);
    // The sampler view's swizzle (an X format: alpha 1), colour 0 to both colour buffers.
    assert.match(out.fs, /fs_tex0\(floatBitsToUint\(texture\(fs_s0, vec2\(fs_tc\.x, fs_tc\.y\)\)\)\)/);
    assert.match(out.fs, /return uvec4\(v\.x, v\.y, v\.z, 1065353216u\)/);
    assert.match(out.fs, /fs_out1 = uintBitsToFloat\(o0\);/);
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
    assert.match(vs, /uvec4\(2143289344u, 2147483648u, 1036831949u, 1u\)/);
  },

  'tgsi: integers, uniform buffers, integer textures, flat varyings, typed outputs, transform feedback'() {
    const vs = parseTgsi(VS_INT);
    const fs = parseTgsi(FS_INT);
    const out = linkTgsi(vs, fs, { cbufs: 2, cbufTypes: ['u', 'i'], attribTypes: { 1: 'i' },
      so: { strides: [5, 0, 0, 0], outputs: [{ register: 1, start: 0, count: 4, buffer: 0, offset: 0 },
        { register: 0, start: 3, count: 1, buffer: 0, offset: 4 }] } });
    // An integer attribute, a uniform buffer picked by index, UADD's negation an integer one.
    assert.match(out.vs, /layout\(location = 1\) in highp ivec4 vs_in1;/);
    assert.match(out.vs, /layout\(std140\) uniform vs_b1 \{ uvec4 vs_u1\[4\]; \};/);
    assert.match(out.vs, /vs_u1\[clamp\(vs_a0\.x \+ 1, 0, 3\)\]/);
    assert.match(out.vs, /uvec4\(-ivec4\(t0\)\)/);
    assert.match(out.vs, /flat out uvec4 v_GENERIC0;/);
    // Transform feedback: 5 words a vertex, interleaved.
    assert.deepEqual(out.xfb.varyings.map((v) => [v.name, v.type]), [['xfb_0_0', 'uvec4'], ['xfb_0_1', 'uint']]);
    assert.equal(out.xfb.mode, 'interleaved');
    assert.deepEqual(out.xfb.strides, [20]);
    assert.match(out.vs, /xfb_0_1 = uint\(o0\.w\);/);
    // A flat input as bits, an unsigned texture fetched, TXQ's levels, the outputs typed.
    assert.match(out.fs, /flat in uvec4 v_GENERIC0;/);
    assert.match(out.fs, /uniform highp usampler2D fs_s0;/);
    assert.match(out.fs, /texelFetch\(fs_s0, fs_tci\.xy, fs_tci\.w\)/);
    assert.match(out.fs, /fs_lv\[0\]/);
    assert.match(out.fs, /out highp uvec4 fs_out0;/);
    assert.match(out.fs, /out highp ivec4 fs_out1;/);
    assert.match(out.fs, /fs_out1 = ivec4\(o1\);/);
    assert.match(out.fs, /xx_udiv\(/);
    assert.deepEqual(out.ubos, { vs: [1], fs: [] });
    assert.deepEqual(out.levels, { vs: false, fs: true });
    // Separate buffers of more than 4 words: drawn, not captured.
    const sep = linkTgsi(vs, fs, { so: { strides: [8, 4, 0, 0], outputs: [{ register: 1, start: 0, count: 4, buffer: 0, offset: 0 },
      { register: 1, start: 0, count: 4, buffer: 0, offset: 4 }, { register: 0, start: 0, count: 4, buffer: 1, offset: 0 }] } });
    assert.match(sep.xfb.error, /separate/);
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
    const src = VS + FS + VS_INT + FS_INT;
    const shaders = [VS, FS, VS_INT, FS_INT];
    for (let i = 0; i < 6000; i++) {
      const chars = [...shaders[next() % 4]];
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
        const so = next() & 1 ? { strides: [next() % 70, 4, 0, 0], outputs: [{ register: next() % 4, start: next() % 4, count: 1,
          buffer: next() % 2, offset: next() % 70 }] } : undefined;
        if (sh.processor === 'vs') linkTgsi(sh, parseTgsi(next() & 1 ? FS : FS_INT), { so });
        else if (sh.processor === 'fs') linkTgsi(parseTgsi(VS_INT), sh, { so, cbufTypes: ['u', 'i'] });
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
    const draw = calls.find((c) => c[0] === 'drawArraysInstanced');
    assert.deepEqual(draw.slice(1), [4, 0, 3, 1]);
    assert.ok(calls.some((c) => c[0] === 'uniform4uiv' && c[1]?.name === 'vs_c'));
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

  async 'ring: entries left when a slice is up are taken without the device writing again'() {
    // A slow worker (a loaded host): every entry takes longer than a slice, so each take() stops
    // after one. The entries after it must still be taken, though the device writes nothing more:
    // a guest waiting for one of their replies would wait forever.
    const t = setup();
    let last = 0;
    for (let i = 0; i < 6; i++) last = t.push(OP.ctxCreate, [20 + i]);
    const saved = performance.now;
    let clock = 0;
    performance.now = () => (clock += 50);
    try {
      t.r.loop();
      assert.ok(t.u32[1] < t.u32[0], 'the slice was up before the ring was empty');
      for (let i = 0; i < 50 && t.u32[1] !== t.u32[0]; i++) await new Promise((r) => setTimeout(r, 5));
    } finally {
      performance.now = saved;
    }
    assert.equal(t.u32[1], t.u32[0]);
    assert.equal(t.u32[2], last);
    for (let i = 0; i < 6; i++) assert.ok(t.r.contexts.has(20 + i));
    // Then it waits for the device: one wait, woken by its next entry.
    assert.equal(t.r.waiting, t.u32[0]);
    const more = t.push(OP.ctxCreate, [30]);
    Atomics.notify(new Int32Array(t.memory.buffer, RING, 1), 0);
    for (let i = 0; i < 50 && t.u32[2] !== more; i++) await new Promise((r) => setTimeout(r, 5));
    assert.equal(t.u32[2], more);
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

  'ring: transform feedback, queries, integer clears, uniform buffers, primitive restart'() {
    const t = setup();
    withResources(t);
    // Buffers: 9 captured into (64 bytes), 10 a query's (32), 12 indexes (16), 13 a uniform buffer (64);
    // 11 an RGBA32UI texture 2x2.
    t.push(OP.resourceCreate, [9, 0, 64, 0x10, 64, 1, 1, 1, 0, 0, 0]);
    t.push(OP.resourceCreate, [10, 0, 64, 0x10, 32, 1, 1, 1, 0, 0, 0]);
    t.push(OP.resourceCreate, [11, 2, 196, 0x2, 2, 2, 1, 1, 0, 0, 0]);
    t.push(OP.resourceCreate, [12, 0, 64, 0x20, 16, 1, 1, 1, 0, 0, 0]);
    t.push(OP.resourceCreate, [13, 0, 64, 0x10, 64, 1, 1, 1, 0, 0, 0]);
    t.push(OP.attachBacking, [10, 1, 0x3000, 0, 32]);
    t.push(OP.attachBacking, [12, 1, 0x4000, 0, 16]);
    for (const id of [9, 10, 11, 12, 13]) t.push(OP.ctxAttach, [1, id]);
    t.ram.set(new Uint8Array(new Uint16Array([0, 1, 2, 7, 3, 4, 5, 0]).buffer), 0x4000);
    t.push(OP.toHost, [1, 12, 0, 0, 0, 0, 0, 0, 16, 1, 1, 0, 0]);
    const vsText = new TextEncoder().encode(`${VS}\0`).length;
    const stream = [
      // The vertex shader with stream output: OUT[0] (4 words) to buffer 0, 4 words a vertex.
      ...cmd(1, 4, [10, 0, vsText, 0, 1, 4, 0, 0, 0, 0 | (0 << 8) | (4 << 10) | (0 << 13) | (0 << 16), 0, ...text(VS)]),
      ...shader(11, 1, FS),
      ...cmd(31, 0, [10, 0]), ...cmd(31, 0, [11, 1]),
      ...cmd(1, 5, [12, 0, 0, 0, 30]), ...cmd(2, 5, [12]),
      ...cmd(6, 0, [12, 0, 8]),
      ...cmd(1, 8, [13, 7, 2, 0, 0]),
      ...cmd(5, 0, [1, 0, 13]),
      ...cmd(1, 10, [20, 9, 0, 64]), // streamout target: resource 9, all of it
      ...cmd(25, 0, [0, 20]),
      ...cmd(1, 9, [21, 6, 0, 10]), // query: primitives emitted, into resource 10
      ...cmd(1, 9, [22, 5, 16, 10]), // primitives generated
      ...cmd(19, 0, [21]), ...cmd(19, 0, [22]),
      ...cmd(8, 0, [0, 3, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0]), // 3 points, captured
      ...cmd(8, 0, [0, 6, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0]), // 6 more: 1 fits (64 bytes)
      ...cmd(20, 0, [21]), ...cmd(20, 0, [22]),
      ...cmd(25, 0, [0]),
      // Uniform buffer 1 of the vertex stage, constant buffer 0 from a buffer.
      ...cmd(27, 0, [0, 1, 0, 64, 13]),
      ...cmd(27, 0, [0, 0, 0, 32, 13]),
      // Indexes with 7 as the restart index: rewritten to WebGL's.
      ...cmd(11, 0, [12, 2, 0]),
      ...cmd(8, 0, [0, 7, 4, 1, 1, 0, 0, 1, 7, 0, 5, 0]),
      // An RGBA32UI colour buffer cleared to integers.
      ...cmd(1, 8, [14, 11, 196, 0, 0]),
      ...cmd(5, 0, [1, 0, 14]),
      ...cmd(7, 0, [4, 1, 2, 0xffffffff, 4, 0, 0, 0]),
    ];
    t.push(OP.submit, [1, stream.length * 4, ...stream]);
    t.run();
    assert.equal(t.r.stats.errors, 0, JSON.stringify(t.r.stats.lastErrors));
    const calls = t.gl.calls;
    assert.ok(calls.some((c) => c[0] === 'transformFeedbackVaryings'));
    assert.equal(calls.filter((c) => c[0] === 'beginTransformFeedback').length, 2);
    const reads = calls.filter((c) => c[0] === 'getBufferSubData');
    assert.deepEqual(reads.map((c) => [c[2], c[4]]), [[0, 48], [48, 16]]);
    assert.equal(t.r.resources.get(9).data[0], 0x5a);
    // The queries' results in the guest's memory: done, 8 bytes, 4 points written, 9 generated.
    const q = new DataView(t.ram.buffer, t.ram.byteOffset + 0x3000, 32);
    assert.deepEqual([q.getUint32(0, true), q.getUint32(4, true), Number(q.getBigUint64(8, true))], [1, 8, 4]);
    assert.equal(Number(q.getBigUint64(24, true)), 9);
    // The rest of the second draw, not captured.
    assert.ok(calls.some((c) => c[0] === 'drawArraysInstanced' && c[2] === 1 && c[3] === 5));
    // Indexes: 7 became 0xffffffff, as 32-bit ones.
    const idx = calls.find((c) => c[0] === 'bufferData' && c[2] instanceof Uint32Array);
    assert.deepEqual([...idx[2]], [0, 1, 2, 0xffffffff, 3, 4, 5]);
    assert.ok(calls.some((c) => c[0] === 'drawElementsInstanced' && c[2] === 7 && c[3] === t.gl.UNSIGNED_INT));
    assert.ok(calls.some((c) => c[0] === 'clearBufferuiv' && c[3][2] === 0xffffffff));
  },

  'streams: uniform buffers, streamout targets, queries and stream output with bad handles and sizes are refused'() {
    const t = setup();
    withResources(t);
    const bad = [
      cmd(27, 0, [0, 13, 0, 64, 8]), // uniform buffer 13
      cmd(27, 0, [0, 1, 0, 64, 7]), // a texture as a uniform buffer
      cmd(27, 0, [0, 1, 0, 64, 99]), // no resource 99
      cmd(1, 10, [30, 7, 0, 64]), // a texture as a streamout target
      cmd(1, 10, [31, 8, 0]), // too short
      cmd(25, 0, [0, 1, 2, 3, 4, 5]), // 5 targets
      cmd(25, 0, [0, 999]), // no such target
      cmd(1, 9, [32, 5, 0, 7]), // a query into a texture
      cmd(19, 0, [998]), // no such query
      cmd(1, 4, [33, 0, 8, 0, 65, ...new Array(140).fill(0)]), // 65 stream outputs
      cmd(1, 4, [34, 0, 8, 0, 1, 4, 0, 0, 0, (3 << 8) | (2 << 10), 0, ...text('VERT')]), // components past w
      cmd(1, 4, [35, 0, 8, 0, 2, 4, 0, 0, 0]), // stream outputs past the command
    ];
    const stream = bad.flat();
    // A query whose result lands past its buffer: taken, nothing written.
    const ok = [...cmd(1, 9, [36, 5, 60, 8]), ...cmd(19, 0, [36]), ...cmd(20, 0, [36]), ...cmd(26, 0, [36, 0, 0])];
    const last = t.push(OP.submit, [1, (stream.length + ok.length) * 4, ...stream, ...ok]);
    t.run();
    assert.equal(t.u32[2], last);
    assert.equal(t.r.stats.errors, bad.length, JSON.stringify(t.r.stats.lastErrors));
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

  'streams: random uses of uniform buffers, transform feedback, queries, integer clears and restarts'() {
    const t = setup();
    withResources(t);
    t.push(OP.resourceCreate, [9, 0, 64, 0x10, 256, 1, 1, 1, 0, 0, 0]);
    t.push(OP.resourceCreate, [11, 2, 196, 0x2, 2, 2, 1, 1, 0, 0, 0]);
    t.push(OP.attachBacking, [9, 1, 0x5000, 0, 256]);
    t.push(OP.ctxAttach, [1, 9]);
    t.push(OP.ctxAttach, [1, 11]);
    const next = random(23);
    // Mostly plausible values: handles that exist, sizes near the buffers', and garbage.
    const pick = (...v) => (next() % 4 === 0 ? next() : v[next() % v.length]);
    const vsLen = new TextEncoder().encode(`${VS_INT}\0`).length;
    const fsLen = new TextEncoder().encode(`${FS_INT}\0`).length;
    const setup0 = [
      ...cmd(1, 4, [10, 0, vsLen, 0, 2, 5, 0, 0, 0, (1 << 0) | (4 << 10), 0, (3 << 8) | (1 << 10) | (4 << 16), 0, ...text(VS_INT)]),
      ...cmd(1, 4, [11, 1, fsLen, 0, 0, ...text(FS_INT)]),
      ...cmd(31, 0, [10, 0]), ...cmd(31, 0, [11, 1]),
      ...cmd(1, 5, [12, 0, 0, 0, 31, 4, 0, 0, 196]), ...cmd(2, 5, [12]),
      ...cmd(6, 0, [16, 0, 8]),
      ...cmd(1, 8, [13, 11, 196, 0, 0]), ...cmd(5, 0, [1, 0, 13]),
    ];
    t.push(OP.submit, [1, setup0.length * 4, ...setup0]);
    let last = 0;
    for (let i = 0; i < 1500; i++) {
      const words = [];
      for (let k = 0; k < 1 + (next() % 12); k++) {
        switch (next() % 10) {
          case 0: words.push(...cmd(27, 0, [pick(0, 1, 2), pick(0, 1, 12, 13), pick(0, 16, 256, 60), pick(0, 64, 256, 4096), pick(8, 9, 7, 11)])); break;
          case 1: words.push(...cmd(1, 10, [pick(20, 21, 22), pick(8, 9, 7), pick(0, 4, 3, 250), pick(0, 64, 256, 1 << 30)])); break;
          case 2: words.push(...cmd(25, 0, [pick(0, 1, 3), ...Array.from({ length: next() % 6 }, () => pick(20, 21, 22, 0))])); break;
          case 3: words.push(...cmd(1, 9, [pick(30, 31), pick(0, 2, 4, 5, 6, 8, 12, 99), pick(0, 8, 240, 250), pick(8, 9, 7)])); break;
          case 4: words.push(...cmd(pick(19, 20, 21), 0, [pick(30, 31, 0), 1])); break;
          case 5: words.push(...cmd(8, 0, [pick(0, 1), pick(1, 3, 7, 1 << 20), pick(0, 1, 4, 5, 6, 9), pick(0, 1), pick(0, 1, 3),
            pick(0, -1 >>> 0, 5), 0, pick(0, 1), pick(0, 7, 0xffff), 0, 9, 0])); break;
          case 6: words.push(...cmd(11, 0, [pick(8, 9), pick(1, 2, 4, 3), pick(0, 2, 7)])); break;
          case 7: words.push(...cmd(7, 0, [pick(4, 12, 7), next(), next(), next(), next(), 0, 0, 0])); break;
          case 8: words.push(...cmd(3, pick(9, 10), [pick(20, 21, 22, 30, 31)])); break;
          default: words.push(...cmd(26, 0, [pick(30, 31), pick(0, 1), 0])); break;
        }
      }
      last = t.push(OP.submit, [1, words.length * 4, ...words]);
      if (i % 300 === 299) t.run(); // (before the ring wraps)
    }
    t.run();
    assert.equal(t.u32[2], last);
    assert.equal(t.u32[1], t.u32[0]);
    assert.ok(t.r.stats.draws > 0 && t.r.stats.xfb > 0, JSON.stringify(t.r.stats));
    if (process.env.VIRGL_FUZZ_STATS) console.log(JSON.stringify(t.r.stats));
    // What the guest wrote stays in its buffers: RAM outside the backings untouched.
    assert.ok(t.ram.subarray(0x5100, 0x6000).every((v) => v === 0));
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
