// gpu=virgl's shaders: Mesa's virgl driver sends them as TGSI text (tgsi_dump, floats as hex);
// this turns a vertex and a fragment shader into a GLSL ES 3.00 pair for WebGL 2 (virgl.js links
// and caches them). The caps virgl.zig reports (GLSL 1.40) give Mesa native integers, uniform
// buffers and transform feedback, so a register holds floats or integers by what the instructions
// make of it: every register is a uvec4 of bits here, read as floats, ints or uints by each
// instruction's operand types (TGSI's: modifiers such as a negation work in those types) and written
// back as bits. Nothing is converted on the way, so integers, NaNs and denormals keep their bits in
// moves, constants, immediates and flat varyings.
//
// parseTgsi(text) reads a shader (and throws on anything malformed or beyond the limits below: the
// text is the guest's); linkTgsi(vs, fs, key) writes the pair: the vertex shader's outputs go to
// the fragment shader's inputs by semantic, the parts the draw decides (sampler swizzles, the
// alpha test, the colour buffers and their types, the vertex attributes' types, transform feedback)
// come from `key`. Loops are bounded, indexes clamped: a guest's shader can't hang the GPU in a loop
// or read outside its registers.

const MAX_TEXT = 1 << 20;
const MAX_INSNS = 1 << 16;
const MAX_TEMPS = 4096;
const MAX_CONSTS = 4096;
const MAX_IO = 32;
const MAX_SAMPLERS = 16;
const MAX_IMMS = 4096;
const MAX_ADDRS = 4;
const MAX_NESTING = 64;
// Uniform buffers 1-12 a stage (virgl.zig: max_uniform_blocks 13 with constant buffer 0), of at most
// 16 KiB (1024 vec4s).
const MAX_UBOS = 12;
const MAX_UBO_VEC4S = 1024;
// Iterations of one loop at most (TGSI's BGNLOOP has no bound of its own).
const MAX_ITERATIONS = 65536;
// Transform feedback: components a vertex at most (interleaved), a buffer's in separate mode.
const MAX_XFB_COMPONENTS = 64;
const MAX_XFB_SEPARATE = 4;

const PROCESSORS = { VERT: 'vs', FRAG: 'fs', GEOM: 'gs', TESS_CTRL: 'tcs', TESS_EVAL: 'tes', COMP: 'cs' };
const TARGETS = new Set(['BUFFER', '1D', '2D', '3D', 'CUBE', 'RECT', 'SHADOW1D', 'SHADOW2D', 'SHADOWRECT', '1D_ARRAY',
  '2D_ARRAY', 'SHADOW1D_ARRAY', 'SHADOW2D_ARRAY', 'SHADOWCUBE', '2D_MSAA', '2D_ARRAY_MSAA', 'CUBEARRAY',
  'SHADOWCUBEARRAY', 'UNKNOWN']);
const RETURN_TYPES = { UNORM: 'f', SNORM: 'f', FLOAT: 'f', SINT: 'i', UINT: 'u' };

// Opcodes: [destinations, sources, destination type, source types (one for all, or per source)].
// Types: f float, i int, u uint, x untyped (bits as they are), a address. As tgsi_info.c's
// tgsi_opcode_infer_type and _src_type: a source's modifiers (negation, abs) work in its type.
const OPS = {
  ARL: [1, 1, 'a', 'f'], ARR: [1, 1, 'a', 'f'], UARL: [1, 1, 'a', 'i'], MOV: [1, 1, 'x', 'x'], LIT: [1, 1, 'f', 'f'],
  RCP: [1, 1, 'f', 'f'], RSQ: [1, 1, 'f', 'f'], EXP: [1, 1, 'f', 'f'], LOG: [1, 1, 'f', 'f'], MUL: [1, 2, 'f', 'f'],
  ADD: [1, 2, 'f', 'f'], DP2: [1, 2, 'f', 'f'], DP3: [1, 2, 'f', 'f'], DP4: [1, 2, 'f', 'f'], DPH: [1, 2, 'f', 'f'],
  DST: [1, 2, 'f', 'f'], MIN: [1, 2, 'f', 'f'], MAX: [1, 2, 'f', 'f'], SLT: [1, 2, 'f', 'f'], SGE: [1, 2, 'f', 'f'],
  SEQ: [1, 2, 'f', 'f'], SGT: [1, 2, 'f', 'f'], SLE: [1, 2, 'f', 'f'], SNE: [1, 2, 'f', 'f'], MAD: [1, 3, 'f', 'f'],
  FMA: [1, 3, 'f', 'f'], LRP: [1, 3, 'f', 'f'], SQRT: [1, 1, 'f', 'f'], FRC: [1, 1, 'f', 'f'], FLR: [1, 1, 'f', 'f'],
  ROUND: [1, 1, 'f', 'f'], TRUNC: [1, 1, 'f', 'f'], CEIL: [1, 1, 'f', 'f'], EX2: [1, 1, 'f', 'f'], LG2: [1, 1, 'f', 'f'],
  POW: [1, 2, 'f', 'f'], COS: [1, 1, 'f', 'f'], SIN: [1, 1, 'f', 'f'], DDX: [1, 1, 'f', 'f'], DDY: [1, 1, 'f', 'f'],
  DDX_FINE: [1, 1, 'f', 'f'], DDY_FINE: [1, 1, 'f', 'f'], KILL: [0, 0], KILL_IF: [0, 1, null, 'f'], DEMOTE: [0, 0],
  SSG: [1, 1, 'f', 'f'], CMP: [1, 3, 'x', ['f', 'x', 'x']], UCMP: [1, 3, 'x', ['u', 'x', 'x']], DIV: [1, 2, 'f', 'f'],
  XPD: [1, 2, 'f', 'f'], LDEXP: [1, 2, 'f', ['f', 'i']],
  TEX: [1, 2], TXP: [1, 2], TXB: [1, 2], TXL: [1, 2], TXD: [1, 4], TXF: [1, 2], TXQ: [1, 2], TEX_LZ: [1, 2],
  TXF_LZ: [1, 2], TEX2: [1, 3], TXB2: [1, 3], TXL2: [1, 3], TG4: [1, 3],
  IF: [0, 1, null, 'f'], UIF: [0, 1, null, 'u'], ELSE: [0, 0], ENDIF: [0, 0], BGNLOOP: [0, 0], ENDLOOP: [0, 0],
  BRK: [0, 0], CONT: [0, 0], RET: [0, 0], END: [0, 0], NOP: [0, 0],
  // Integers.
  I2F: [1, 1, 'f', 'i'], U2F: [1, 1, 'f', 'u'], F2I: [1, 1, 'i', 'f'], F2U: [1, 1, 'u', 'f'], NOT: [1, 1, 'u', 'u'],
  AND: [1, 2, 'u', 'u'], OR: [1, 2, 'u', 'u'], XOR: [1, 2, 'u', 'u'], SHL: [1, 2, 'u', 'u'], ISHR: [1, 2, 'i', 'i'],
  USHR: [1, 2, 'u', 'u'], UADD: [1, 2, 'u', 'u'], UMUL: [1, 2, 'u', 'u'], UMAD: [1, 3, 'u', 'u'], IMAX: [1, 2, 'i', 'i'],
  IMIN: [1, 2, 'i', 'i'], UMAX: [1, 2, 'u', 'u'], UMIN: [1, 2, 'u', 'u'], INEG: [1, 1, 'i', 'i'], IABS: [1, 1, 'i', 'i'],
  ISSG: [1, 1, 'i', 'i'], ISGE: [1, 2, 'u', 'i'], ISLT: [1, 2, 'u', 'i'], USEQ: [1, 2, 'u', 'u'], USNE: [1, 2, 'u', 'u'],
  USGE: [1, 2, 'u', 'u'], USLT: [1, 2, 'u', 'u'], FSEQ: [1, 2, 'u', 'f'], FSNE: [1, 2, 'u', 'f'], FSGE: [1, 2, 'u', 'f'],
  FSLT: [1, 2, 'u', 'f'], IDIV: [1, 2, 'i', 'i'], UDIV: [1, 2, 'u', 'u'], UMOD: [1, 2, 'u', 'u'], MOD: [1, 2, 'i', 'i'],
  IMUL_HI: [1, 2, 'i', 'i'], UMUL_HI: [1, 2, 'u', 'u'], IBFE: [1, 3, 'i', ['i', 'u', 'u']], UBFE: [1, 3, 'u', 'u'],
  BFI: [1, 4, 'u', 'u'], BREV: [1, 1, 'u', 'u'], POPC: [1, 1, 'u', 'u'], LSB: [1, 1, 'u', 'u'], IMSB: [1, 1, 'i', 'i'],
  UMSB: [1, 1, 'i', 'u'], PK2H: [1, 1, 'u', 'f'], UP2H: [1, 1, 'f', 'u'],
};
const TEXTURE_OPS = new Set(['TEX', 'TXP', 'TXB', 'TXL', 'TXD', 'TXF', 'TXQ', 'TEX_LZ', 'TXF_LZ', 'TEX2', 'TXB2', 'TXL2',
  'TG4']);

class TgsiError extends Error {}
const fail = (message) => {
  throw new TgsiError(message);
};

// A bracket's index: `5`, `ADDR[0].x+3` (an indirect one).
function bracket(inner, text) {
  let n;
  if (/^-?\d+$/.test(inner)) return { index: Number(inner), ind: null };
  if ((n = /^([A-Z]+)\[(\d+)\]\.([xyzw])([+-]\d+)?$/.exec(inner))) {
    const ind = { file: n[1], index: Number(n[2]), comp: n[3] };
    if (ind.file !== 'ADDR' || ind.index >= MAX_ADDRS) fail(`bad indirect ${text}`);
    return { index: Number(n[4] ?? 0), ind };
  }
  return fail(`bad index ${inner}`);
}

// A register operand: `-|FILE[dim][index]|.swizzle` with indirect indexes (FILE[ADDR[0].x+3](array)),
// the dimension's too (CONST[ADDR[1].x+1][2]: a uniform buffer picked at run time).
function parseOperand(text, dst) {
  let s = text.trim();
  const op = { neg: false, abs: false, file: '', dim: null, dimInd: null, index: 0, ind: null, array: 0, swizzle: 'xyzw' };
  if (s[0] === '-') {
    op.neg = true;
    s = s.slice(1);
  }
  if (s[0] === '|') {
    if (!s.endsWith('|')) fail(`bad operand ${text}`);
    op.abs = true;
    s = s.slice(1, -1);
  }
  const m = /^([A-Z]+)/.exec(s);
  if (!m) fail(`bad operand ${text}`);
  op.file = m[1];
  s = s.slice(m[1].length);
  const brackets = [];
  while (s[0] === '[') {
    // An indirect index has brackets of its own: ADDR[0].
    const inner = /^\[([A-Z]+\[\d+\]\.[xyzw](?:[+-]\d+)?|-?\d+)\]/.exec(s);
    if (!inner) fail(`bad operand ${text}`);
    s = s.slice(inner[0].length);
    const b = bracket(inner[1], text);
    const a = /^\((\d+)\)/.exec(s);
    if (a) {
      b.array = Number(a[1]);
      s = s.slice(a[0].length);
    }
    brackets.push(b);
  }
  if (brackets.length === 0 || brackets.length > 2) fail(`bad operand ${text}`);
  const reg = brackets[brackets.length - 1];
  if (brackets.length === 2) {
    op.dim = brackets[0].index;
    op.dimInd = brackets[0].ind;
    if (op.dimInd && op.file !== 'CONST') fail(`indirect dimension in ${text}`);
  }
  op.index = reg.index;
  op.ind = reg.ind;
  op.array = reg.array ?? 0;
  if (s.length > 0) {
    const w = /^\.([xyzw]{1,4})$/.exec(s);
    if (!w) fail(`bad operand ${text}`);
    op.swizzle = dst ? w[1] : w[1].padEnd(4, w[1][w[1].length - 1]);
  }
  if (Math.abs(op.index) > 1 << 20 || (op.dim !== null && Math.abs(op.dim) > 1 << 20)) fail(`bad index ${text}`);
  return op;
}

// The shader: { processor, props, inputs, outputs, svs, temps, arrays, consts, ubos, samplers, views,
// addrs, imms, insns }.
export function parseTgsi(text) {
  if (typeof text !== 'string' || text.length > MAX_TEXT) fail('shader text too long');
  const sh = { processor: null, props: {}, inputs: new Map(), outputs: new Map(), svs: new Map(), temps: 0,
    arrays: new Map(), tempArray: [], consts: 0, ubos: new Map(), samplers: new Set(), views: new Map(), addrs: 0,
    imms: [], insns: [] };
  for (const raw of text.split('\n')) {
    const line = raw.replace(/\0.*$/, '').trim();
    if (!line) continue;
    if (sh.processor === null) {
      sh.processor = PROCESSORS[line] ?? fail(`unknown processor ${line}`);
      continue;
    }
    if (line.startsWith('PROPERTY ')) {
      const [, name, value] = line.split(/\s+/);
      sh.props[name] = value;
    } else if (line.startsWith('DCL ')) {
      declaration(sh, line.slice(4));
    } else if (line.startsWith('IMM[')) {
      immediate(sh, line);
    } else {
      instruction(sh, line);
    }
  }
  if (sh.processor === null) fail('empty shader');
  return sh;
}

function declaration(sh, text) {
  const parts = text.split(',').map((p) => p.trim());
  const m = /^([A-Z]+)(\[\])?(?:\[(\d+)\])?\[(\d+)(?:\.\.(\d+))?\](?:\.[xyzw]+)?$/.exec(parts[0]);
  if (!m) fail(`bad declaration ${text}`);
  const file = m[1];
  const first = Number(m[4]);
  const last = m[5] === undefined ? first : Number(m[5]);
  if (last < first) fail(`bad range ${text}`);
  let array = 0;
  let semantic = null;
  let interp = null;
  let location = null;
  let target = null;
  let ret = null;
  for (const p of parts.slice(1)) {
    let a;
    if ((a = /^ARRAY\((\d+)\)$/.exec(p))) array = Number(a[1]);
    else if ((a = /^([A-Z0-9_]+)(?:\[(\d+)\])?$/.exec(p))) {
      const word = a[1];
      if (['CONSTANT', 'LINEAR', 'PERSPECTIVE', 'COLOR'].includes(word) && file === 'IN' && sh.processor === 'fs' && semantic) interp = word;
      else if (['CENTER', 'CENTROID', 'SAMPLE'].includes(word) && semantic) location = word;
      else if (file === 'SVIEW' && word in RETURN_TYPES) ret ??= RETURN_TYPES[word];
      else if (word === 'LOCAL' || word === 'INVARIANT' || word in RETURN_TYPES) continue;
      else if (file === 'SVIEW' && TARGETS.has(word)) target = word;
      else if (!semantic && /^[A-Z_]+$/.test(word)) semantic = { name: word, index: Number(a[2] ?? 0) };
    }
  }
  switch (file) {
    case 'TEMP':
      if (last >= MAX_TEMPS) fail('too many temporaries');
      sh.temps = Math.max(sh.temps, last + 1);
      if (array) {
        if (sh.arrays.has(array)) fail(`array ${array} declared twice`);
        sh.arrays.set(array, { first, last });
        for (let i = first; i <= last; i++) sh.tempArray[i] = array;
      }
      break;
    case 'CONST': {
      const dim = m[3] === undefined ? 0 : Number(m[3]);
      if (dim === 0) {
        if (last >= MAX_CONSTS) fail('too many constants');
        sh.consts = Math.max(sh.consts, last + 1);
      } else {
        if (dim > MAX_UBOS) fail(`uniform buffer ${dim}`);
        if (last >= MAX_UBO_VEC4S) fail('uniform buffer too large');
        sh.ubos.set(dim, Math.max(sh.ubos.get(dim) ?? 0, last + 1));
      }
      break;
    }
    case 'IN':
    case 'OUT': {
      if (last >= MAX_IO) fail('too many inputs or outputs');
      const map = file === 'IN' ? sh.inputs : sh.outputs;
      for (let i = first; i <= last; i++) {
        const sem = semantic ? { name: semantic.name, index: semantic.index + (i - first) } : { name: 'GENERIC', index: i };
        map.set(i, { ...sem, interp, location });
      }
      break;
    }
    case 'SV':
      if (last >= MAX_IO) fail('too many system values');
      for (let i = first; i <= last; i++) sh.svs.set(i, semantic?.name ?? 'UNKNOWN');
      break;
    case 'SAMP':
      if (last >= MAX_SAMPLERS) fail('too many samplers');
      for (let i = first; i <= last; i++) sh.samplers.add(i);
      break;
    case 'SVIEW':
      if (last >= MAX_SAMPLERS) fail('too many sampler views');
      for (let i = first; i <= last; i++) sh.views.set(i, { target: target ?? '2D', kind: ret ?? 'f' });
      break;
    case 'ADDR':
      if (last >= MAX_ADDRS) fail('too many address registers');
      sh.addrs = Math.max(sh.addrs, last + 1);
      break;
    default:
      fail(`unsupported declaration ${file}`);
  }
}

function immediate(sh, line) {
  const m = /^IMM\[(\d+)\]\s+(FLT32|UINT32|INT32)\s*\{([^}]*)\}$/.exec(line);
  if (!m) fail(`bad immediate ${line}`);
  const index = Number(m[1]);
  if (index >= MAX_IMMS) fail('too many immediates');
  const bits = m[3].split(',').map((v) => {
    const t = v.trim();
    if (m[2] === 'FLT32') {
      if (/^0x[0-9a-fA-F]{1,8}$/.test(t)) return Number(t) >>> 0;
      const f = Number(t);
      if (!Number.isFinite(f)) fail(`bad immediate ${line}`);
      return new Uint32Array(new Float32Array([f]).buffer)[0];
    }
    if (!/^-?\d{1,10}$/.test(t)) fail(`bad immediate ${line}`);
    return Number(t) >>> 0;
  });
  if (bits.length < 1 || bits.length > 4) fail(`bad immediate ${line}`);
  while (bits.length < 4) bits.push(0);
  sh.imms[index] = bits;
}

function instruction(sh, line) {
  const m = /^\d+:\s*([A-Z0-9_]+)\s*(.*)$/.exec(line);
  if (!m) fail(`bad line ${line}`);
  if (sh.insns.length >= MAX_INSNS) fail('too many instructions');
  let name = m[1];
  let sat = false;
  if (name.endsWith('_PRECISE')) name = name.slice(0, -8);
  if (name.endsWith('_SAT')) {
    sat = true;
    name = name.slice(0, -4);
  }
  const arity = OPS[name] ?? fail(`unsupported instruction ${name}`);
  const rest = m[2].replace(/(^|\s+):\d+$/, '').trim();
  const args = rest ? rest.split(',').map((a) => a.trim()) : [];
  if (args.length < arity[0] + arity[1]) fail(`bad instruction ${line}`);
  const insn = { op: name, sat, dst: null, src: [], target: null, offsets: [] };
  if (arity[0]) insn.dst = parseOperand(args[0], true);
  for (let i = 0; i < arity[1]; i++) insn.src.push(parseOperand(args[arity[0] + i], false));
  for (const extra of args.slice(arity[0] + arity[1])) {
    if (TARGETS.has(extra)) insn.target = extra;
    else insn.offsets.push(parseOperand(extra, false));
  }
  if (TEXTURE_OPS.has(name) && !insn.target) insn.target = '2D';
  sh.insns.push(insn);
}

// GLSL.

const ONE = 0x3f800000; // 1.0's bits
const VEC = { f: 'vec', i: 'ivec', u: 'uvec' };
const SCALAR = { f: 'float', i: 'int', u: 'uint' };
const vtype = (t, n) => (n === 1 ? SCALAR[t] : `${VEC[t]}${n}`);
const uvec = (words) => `uvec4(${words.map((w) => `${w >>> 0}u`).join(', ')})`;
// Bits of a value of type `t` (4 wide).
const toBits = (t, e) => (t === 'f' ? `floatBitsToUint(${e})` : t === 'i' ? `uvec4(${e})` : e);

// What a texture target is in GLSL: { sampler type, coordinate components, shadow, array, cube }.
function samplerOf(target, kind = 'f') {
  const k = kind === 'f' ? '' : kind;
  switch (target) {
    case '1D': return { type: `${k}sampler2D`, dims: 1, shadow: false };
    case '2D': return { type: `${k}sampler2D`, dims: 2, shadow: false };
    case 'RECT': return { type: `${k}sampler2D`, dims: 2, shadow: false, rect: true };
    case '3D': return { type: `${k}sampler3D`, dims: 3, shadow: false };
    case 'CUBE': return { type: `${k}samplerCube`, dims: 3, shadow: false, cube: true };
    case '1D_ARRAY': return { type: `${k}sampler2DArray`, dims: 1, shadow: false, array: true };
    case '2D_ARRAY': return { type: `${k}sampler2DArray`, dims: 2, shadow: false, array: true };
    case 'SHADOW1D': return { type: 'sampler2DShadow', dims: 1, shadow: true };
    case 'SHADOW2D': return { type: 'sampler2DShadow', dims: 2, shadow: true };
    case 'SHADOWRECT': return { type: 'sampler2DShadow', dims: 2, shadow: true, rect: true };
    case 'SHADOWCUBE': return { type: 'samplerCubeShadow', dims: 3, shadow: true, cube: true };
    case 'SHADOW1D_ARRAY': return { type: 'sampler2DArrayShadow', dims: 1, shadow: true, array: true };
    case 'SHADOW2D_ARRAY': return { type: 'sampler2DArrayShadow', dims: 2, shadow: true, array: true };
    default: return null;
  }
}

// Helpers a shader may need (GLSL ES 3.00 has no bitfield functions, no wide multiplies).
const HELPERS = {
  sel: 'uvec4 xx_sel(bvec4 c, uvec4 a, uvec4 b) { return uvec4(c.x ? a.x : b.x, c.y ? a.y : b.y, c.z ? a.z : b.z, c.w ? a.w : b.w); }',
  idiv: 'ivec4 xx_idiv(ivec4 a, ivec4 b) { ivec4 d = b + ivec4(equal(b, ivec4(0))); return ivec4(xx_sel(equal(b, ivec4(0)), uvec4(0xffffffffu), uvec4(a / d))); }\n' +
    'ivec4 xx_imod(ivec4 a, ivec4 b) { ivec4 d = b + ivec4(equal(b, ivec4(0))); return ivec4(xx_sel(equal(b, ivec4(0)), uvec4(0xffffffffu), uvec4(a - d * (a / d)))); }',
  udiv: 'uvec4 xx_udiv(uvec4 a, uvec4 b) { return xx_sel(equal(b, uvec4(0u)), uvec4(0xffffffffu), a / max(b, uvec4(1u))); }\n' +
    'uvec4 xx_umod(uvec4 a, uvec4 b) { return xx_sel(equal(b, uvec4(0u)), uvec4(0xffffffffu), a % max(b, uvec4(1u))); }',
  mulhi: 'uvec4 xx_umulhi(uvec4 a, uvec4 b) { uvec4 al = a & 0xffffu, ah = a >> 16, bl = b & 0xffffu, bh = b >> 16;\n' +
    '  uvec4 lh = al * bh, hl = ah * bl; uvec4 mid = ((al * bl) >> 16) + (lh & 0xffffu) + (hl & 0xffffu);\n' +
    '  return ah * bh + (lh >> 16) + (hl >> 16) + (mid >> 16); }\n' +
    'ivec4 xx_imulhi(ivec4 a, ivec4 b) { uvec4 h = xx_umulhi(uvec4(a), uvec4(b));\n' +
    '  return ivec4(h - uvec4(lessThan(a, ivec4(0))) * uvec4(b) - uvec4(lessThan(b, ivec4(0))) * uvec4(a)); }',
  bfe: 'uvec4 xx_ubfe(uvec4 a, uvec4 o, uvec4 w) { o &= 31u; w &= 31u; uvec4 r = a >> o;\n' +
    '  return xx_sel(greaterThanEqual(o + w, uvec4(32u)), r, r & ((uvec4(1u) << w) - 1u)); }\n' +
    'ivec4 xx_ibfe(ivec4 a, uvec4 o, uvec4 w) { o &= 31u; w &= 31u; uvec4 s = uvec4(32u) - w;\n' +
    '  uvec4 x = uvec4(ivec4(uvec4(a) << ((s - o) & 31u)) >> ivec4(s & 31u));\n' +
    '  return ivec4(xx_sel(equal(w, uvec4(0u)), uvec4(0u), xx_sel(greaterThanEqual(o + w, uvec4(32u)), uvec4(a >> ivec4(o)), x))); }\n' +
    'uvec4 xx_bfi(uvec4 b, uvec4 i, uvec4 o, uvec4 w) { o &= 31u; w &= 31u; uvec4 m = ((uvec4(1u) << w) - 1u) << o;\n' +
    '  return (b & ~m) | ((i << o) & m); }',
  bits: 'uvec4 xx_popc(uvec4 x) { x = x - ((x >> 1) & 0x55555555u); x = (x & 0x33333333u) + ((x >> 2) & 0x33333333u);\n' +
    '  return (((x + (x >> 4)) & 0x0f0f0f0fu) * 0x01010101u) >> 24; }\n' +
    'uvec4 xx_brev(uvec4 x) { x = ((x >> 1) & 0x55555555u) | ((x & 0x55555555u) << 1); x = ((x >> 2) & 0x33333333u) | ((x & 0x33333333u) << 2);\n' +
    '  x = ((x >> 4) & 0x0f0f0f0fu) | ((x & 0x0f0f0f0fu) << 4); x = ((x >> 8) & 0x00ff00ffu) | ((x & 0x00ff00ffu) << 8);\n' +
    '  return (x >> 16) | (x << 16); }\n' +
    'uvec4 xx_lsb(uvec4 x) { return xx_sel(equal(x, uvec4(0u)), uvec4(0xffffffffu), xx_popc((x & (~x + 1u)) - 1u)); }\n' +
    'ivec4 xx_umsb(uvec4 x) { uvec4 r = uvec4(0xffffffffu); for (uint i = 0u; i < 32u; i++) r = xx_sel(notEqual(x >> i, uvec4(0u)), uvec4(i), r); return ivec4(r); }\n' +
    'ivec4 xx_imsb(ivec4 x) { return xx_umsb(xx_sel(lessThan(x, ivec4(0)), uvec4(~x), uvec4(x))); }',
};

// One stage's GLSL. `io` says how its inputs and outputs are named (from linkTgsi).
class Writer {
  constructor(sh, stage, io, key) {
    Object.assign(this, { sh, stage, io, key });
    this.p = stage; // uniform prefix: vs / fs
    this.lines = [];
    this.depth = 1;
    this.samplerTypes = new Map(); // sampler index -> GLSL sampler type
    this.samplerKinds = new Map(); // sampler index -> f / i / u
    this.helpers = new Set(['sel']);
    this.levels = false;
  }

  emit(text) {
    this.lines.push('  '.repeat(this.depth) + text);
  }

  addr(ind) {
    return `${this.p}_a${ind.index}.${ind.comp}`;
  }

  // An index expression into an array of `size`: clamped.
  indexed(op, base, size) {
    if (!op.ind) {
      const i = op.index - base;
      if (i < 0 || i >= size) return null;
      return String(i);
    }
    return `clamp(${this.addr(op.ind)} + ${op.index - base}, 0, ${size - 1})`;
  }

  // A uniform buffer's vec4 (op.dim, or op.dimInd: picked at run time among those declared).
  ubo(op) {
    const sh = this.sh;
    const one = (d) => {
      const size = sh.ubos.get(d);
      if (!size) return 'uvec4(0u)';
      const i = this.indexed(op, 0, size);
      return i === null ? 'uvec4(0u)' : `${this.p}_u${d}[${i}]`;
    };
    if (!op.dimInd) return one(op.dim);
    // GLSL ES 3.00 indexes uniform blocks by constants only: one after the other.
    let e = 'uvec4(0u)';
    for (const d of [...sh.ubos.keys()].sort((a, b) => b - a)) {
      e = `(${this.addr(op.dimInd)} + ${op.dim} == ${d} ? ${one(d)} : ${e})`;
    }
    return e;
  }

  // A register's bits (a uvec4 expression).
  register(op) {
    const sh = this.sh;
    switch (op.file) {
      case 'TEMP': {
        const array = op.array || (op.ind ? 0 : sh.tempArray[op.index]) || 0;
        if (array) {
          const a = sh.arrays.get(array) ?? fail(`no array ${array}`);
          const i = this.indexed(op, a.first, a.last - a.first + 1);
          return i === null ? 'uvec4(0u)' : `t_a${array}[${i}]`;
        }
        if (op.ind) fail('indirect temporary without an array');
        if (op.index < 0 || op.index >= sh.temps) fail(`TEMP[${op.index}] not declared`);
        return `t${op.index}`;
      }
      case 'CONST': {
        if (op.dim || op.dimInd) return this.ubo(op);
        if (sh.consts === 0) return 'uvec4(0u)';
        const i = this.indexed(op, 0, sh.consts);
        return i === null ? 'uvec4(0u)' : `${this.p}_c[${i}]`;
      }
      case 'IMM':
        if (op.ind) {
          if (sh.imms.length === 0) return 'uvec4(0u)';
          const i = this.indexed(op, 0, sh.imms.length);
          return `${this.p}_imm[${i}]`;
        }
        if (!sh.imms[op.index]) fail(`IMM[${op.index}] not declared`);
        return `${this.p}_imm[${op.index}]`;
      case 'IN':
        if (op.ind) fail('indirect input');
        return this.io.input(op.index);
      case 'OUT':
        if (op.ind) fail('indirect output');
        if (!sh.outputs.has(op.index)) fail(`OUT[${op.index}] not declared`);
        return `o${op.index}`;
      case 'SV':
        return this.io.sv(sh.svs.get(op.index));
      case 'ADDR':
        if (op.index >= sh.addrs) fail(`ADDR[${op.index}] not declared`);
        return `uvec4(${this.p}_a${op.index})`;
      default:
        fail(`unsupported register file ${op.file}`);
    }
  }

  // An operand as `type` (f, i, u), `n` components of its swizzle, its modifiers applied in that type.
  read(op, type, n = 4) {
    let e = this.register(op);
    const swz = op.swizzle.slice(0, n);
    // A float input (an attribute, a varying) read as floats: as it is.
    const plain = type === 'f' && /^floatBitsToUint\(([A-Za-z_][A-Za-z0-9_]*)\)$/.exec(e);
    if (plain) e = plain[1];
    if (swz !== 'xyzw'.slice(0, n) || n < 4) e = `${e}.${swz}`;
    if (type === 'f' && !plain) e = `uintBitsToFloat(${e})`;
    else if (type === 'i') e = `${vtype('i', n)}(${e})`;
    if (op.abs) e = type === 'u' ? `${vtype('u', n)}(abs(${vtype('i', n)}(${e})))` : `abs(${e})`;
    if (op.neg) e = type === 'u' ? `${vtype('u', n)}(-${vtype('i', n)}(${e}))` : `(-${e})`;
    return e;
  }

  // An operand's bits: as they are without modifiers, else with them applied as floats.
  bits(op) {
    if (!op.neg && !op.abs) return this.read(op, 'u');
    return `floatBitsToUint(${this.read(op, 'f')})`;
  }

  // dst = value (a 4-wide expression of `type`), with the write mask and saturation.
  assign(dst, value, type, sat) {
    if (sat && type === 'f') value = `clamp(${value}, 0.0, 1.0)`;
    const mask = dst.swizzle;
    if (dst.file === 'ADDR') {
      if (dst.index >= this.sh.addrs) fail(`ADDR[${dst.index}] not declared`);
      this.emit(`${this.p}_a${dst.index}.${mask} = (${value}).${mask};`);
      return;
    }
    let reg;
    if (dst.file === 'TEMP' || dst.file === 'OUT') reg = this.register({ ...dst, swizzle: 'xyzw', neg: false, abs: false });
    else fail(`can't write ${dst.file}`);
    if (reg === 'uvec4(0u)') return;
    const bits = toBits(type, value);
    if (mask === 'xyzw') this.emit(`${reg} = ${bits};`);
    else this.emit(`${reg}.${mask} = (${bits}).${mask};`);
  }

  sampler(index, target) {
    const view = this.sh.views.get(index);
    const kind = view?.kind ?? 'f';
    const info = samplerOf(target, kind) ?? fail(`unsupported texture target ${target}`);
    if (!this.sh.samplers.has(index) && !view) fail(`SAMP[${index}] not declared`);
    const prev = this.samplerTypes.get(index);
    if (prev && prev !== info.type) fail(`SAMP[${index}] used as two kinds of texture`);
    this.samplerTypes.set(index, info.type);
    this.samplerKinds.set(index, info.shadow ? 'f' : kind);
    return { ...info, kind: info.shadow ? 'f' : kind, name: `${this.p}_s${index}`, index };
  }

  // A texture's value as bits, through the sampler view's swizzle (and an X format's alpha).
  swizzled(t, value) {
    const bits = t.shadow ? `floatBitsToUint(vec4(${value}))` : toBits(t.kind, value);
    const swz = this.key.swizzles?.[t.index];
    if (t.shadow || !swz || swz === '0123') return bits;
    return `${this.p}_tex${t.index}(${bits})`;
  }

  texture(insn) {
    const { op, src } = insn;
    const sampIndex = op === 'TXD' ? 3 : ['TEX2', 'TXB2', 'TXL2', 'TG4'].includes(op) ? 2 : 1;
    const samp = src[sampIndex];
    if (samp.file !== 'SAMP') fail(`${op} without a sampler`);
    const t = this.sampler(samp.index, insn.target);
    if (op === 'TXQ') {
      this.textureSize(insn, t);
      return;
    }
    if (op === 'TXF' || op === 'TXF_LZ') {
      this.texelFetch(insn, t);
      return;
    }
    const tc = `${this.p}_tc`;
    this.emit(`${tc} = ${this.read(src[0], 'f')};`);
    if (t.rect) this.emit(`${tc}.xy /= vec2(textureSize(${t.name}, 0));`);
    // Coordinates: 1D textures are 2D ones of one row; arrays have the layer after the
    // coordinates; a shadow comparison's reference comes next (z or w, or src1.x).
    const n = t.dims + (t.array ? 1 : 0);
    const parts = [];
    if (t.dims === 1) parts.push(`${tc}.x`, '0.5', ...(t.array ? [`${tc}.y`] : []));
    else for (let i = 0; i < n; i++) parts.push(`${tc}.${'xyzw'[i]}`);
    if (t.shadow) parts.push(op.endsWith('2') ? this.read(src[1], 'f', 1) : `${tc}.${n < 3 ? 'z' : 'w'}`);
    const co = `vec${parts.length}(${parts.join(', ')})`;
    let value;
    // GLSL ES 3.00 has no offsets or bias for shadow arrays: without them.
    const arrayShadow = t.type === 'sampler2DArrayShadow';
    const offset = insn.offsets.length && !arrayShadow ? this.offset(insn.offsets[0], t.dims) : null;
    switch (op) {
      case 'TEX':
      case 'TEX2':
        value = offset ? `textureOffset(${t.name}, ${co}, ${offset})` : `texture(${t.name}, ${co})`;
        break;
      case 'TXP':
        if (t.array || t.cube) fail('TXP on an array or cube');
        if (t.dims === 1 && t.shadow) value = `textureProj(${t.name}, vec4(${tc}.x, 0.5 * ${tc}.w, ${tc}.z, ${tc}.w))`;
        else if (t.dims === 1) value = `textureProj(${t.name}, vec3(${tc}.x, 0.5 * ${tc}.w, ${tc}.w))`;
        else if (t.shadow) value = `textureProj(${t.name}, vec4(${tc}.xy, ${tc}.z, ${tc}.w))`;
        else if (t.dims === 2) value = `textureProj(${t.name}, vec3(${tc}.xy, ${tc}.w))`;
        else value = `textureProj(${t.name}, ${tc})`;
        if (offset) value = value.replace('textureProj(', 'textureProjOffset(').replace(/\)$/, `, ${offset})`);
        break;
      case 'TXB':
      case 'TXB2': {
        const bias = op === 'TXB2' ? this.read(src[1], 'f', 1) : `${tc}.w`;
        if (arrayShadow) value = `texture(${t.name}, ${co})`;
        else value = offset ? `textureOffset(${t.name}, ${co}, ${offset}, ${bias})` : `texture(${t.name}, ${co}, ${bias})`;
        break;
      }
      case 'TXL':
      case 'TXL2':
      case 'TEX_LZ': {
        const lod = op === 'TEX_LZ' ? '0.0' : op === 'TXL2' ? this.read(src[1], 'f', 1) : `${tc}.w`;
        if (t.shadow && t.type !== 'sampler2DShadow') fail(`${op} on ${insn.target}`);
        value = offset ? `textureLodOffset(${t.name}, ${co}, ${lod}, ${offset})` : `textureLod(${t.name}, ${co}, ${lod})`;
        break;
      }
      case 'TXD': {
        const d = (o) => (t.dims === 1 ? `vec2(${this.read(o, 'f', 1)}, 0.0)` : this.read(o, 'f', t.dims === 2 ? 2 : 3));
        value = offset ? `textureGradOffset(${t.name}, ${co}, ${d(src[1])}, ${d(src[2])}, ${offset})` :
          `textureGrad(${t.name}, ${co}, ${d(src[1])}, ${d(src[2])})`;
        break;
      }
      default:
        // TG4 (textureGather) is GLSL ES 3.10's; the caps offer no gather.
        fail(`unsupported texture instruction ${op}`);
    }
    this.assign(insn.dst, this.swizzled(t, value), 'u', false);
  }

  // TXF: integer coordinates (and level in w).
  texelFetch(insn, t) {
    if (t.shadow || t.cube) fail(`TXF on ${insn.target}`);
    const c = `${this.p}_tci`;
    this.emit(`${c} = ${this.read(insn.src[0], 'i')};`);
    const lod = insn.op === 'TXF_LZ' ? '0' : `${c}.w`;
    const ic = t.dims === 1 ? (t.array ? `ivec3(${c}.x, 0, ${c}.y)` : `ivec2(${c}.x, 0)`) :
      t.type.endsWith('sampler2D') ? `${c}.xy` : `${c}.xyz`;
    const offset = insn.offsets.length ? this.offset(insn.offsets[0], t.dims) : null;
    const value = offset ? `texelFetchOffset(${t.name}, ${ic}, ${lod}, ${offset})` : `texelFetch(${t.name}, ${ic}, ${lod})`;
    this.assign(insn.dst, this.swizzled({ ...t, shadow: false }, value), 'u', false);
  }

  // TXQ: the level's size (ints) and in w the view's levels (a uniform the draw sets).
  textureSize(insn, t) {
    const size = `textureSize(${t.name}, ${this.read(insn.src[0], 'i', 1)})`;
    let xyz;
    if (t.cube || (t.type.endsWith('sampler2D') || t.type === 'sampler2DShadow')) {
      xyz = t.dims === 1 ? `${size}.x, 0, 0` : `${size}, 0`;
    } else if (t.dims === 1) {
      xyz = `${size}.x, ${size}.z, 0`;
    } else {
      xyz = `${size}`;
    }
    this.levels = true;
    this.assign(insn.dst, `ivec4(${xyz}, ${this.p}_lv[${t.index}])`, 'i', false);
  }

  offset(op, dims) {
    if (op.file !== 'IMM' || op.ind) fail('texture offsets must be immediates');
    const imm = this.sh.imms[op.index] ?? fail(`IMM[${op.index}] not declared`);
    const comp = (ch) => imm['xyzw'.indexOf(ch)] | 0;
    const n = Math.max(2, Math.min(dims, 3));
    const v = op.swizzle.slice(0, n).split('').map(comp);
    if (dims === 1) v[1] = 0;
    return `ivec${n}(${v.join(', ')})`;
  }

  body() {
    let loops = 0;
    for (const insn of this.sh.insns) {
      const { op, src, dst, sat } = insn;
      if (TEXTURE_OPS.has(op)) {
        this.texture(insn);
        continue;
      }
      const [, , dtype, stypes] = OPS[op];
      const st = (i) => (Array.isArray(stypes) ? stypes[i] : stypes);
      // Operand i as its type, 4 wide; or a scalar (the first component of its swizzle).
      const a = (i, t = st(i)) => (t === 'x' ? this.bits(src[i]) : this.read(src[i], t));
      const s = (i, t = st(i)) => this.read(src[i], t === 'x' ? 'u' : t, 1);
      const set = (value, t = dtype) => this.assign(dst, value, t, sat);
      const scalar = (e, t = dtype) => set(`${VEC[t]}4(${e})`, t);
      const mask = (e) => set(`uvec4(${e}) * 0xffffffffu`, 'u');
      const helper = (name, call) => {
        this.helpers.add(name);
        set(call);
      };
      switch (op) {
        case 'MOV':
          if (sat) set(`clamp(${this.read(src[0], 'f')}, 0.0, 1.0)`, 'f');
          else set(a(0), 'u');
          break;
        case 'ADD': set(`${a(0)} + ${a(1)}`); break;
        case 'MUL': set(`${a(0)} * ${a(1)}`); break;
        case 'MAD':
        case 'FMA': set(`${a(0)} * ${a(1)} + ${a(2)}`); break;
        case 'LRP': set(`mix(${a(2)}, ${a(1)}, ${a(0)})`); break;
        case 'DP2': scalar(`dot(${this.read(src[0], 'f', 2)}, ${this.read(src[1], 'f', 2)})`); break;
        case 'DP3': scalar(`dot(${this.read(src[0], 'f', 3)}, ${this.read(src[1], 'f', 3)})`); break;
        case 'DP4': scalar(`dot(${a(0)}, ${a(1)})`); break;
        case 'DPH': scalar(`dot(${this.read(src[0], 'f', 3)}, ${this.read(src[1], 'f', 3)}) + ${this.read({ ...src[1], swizzle: src[1].swizzle.slice(3) }, 'f', 1)}`); break;
        case 'DST': {
          const c = (o, i) => this.read({ ...o, swizzle: o.swizzle.slice(i) }, 'f', 1);
          set(`vec4(1.0, ${c(src[0], 1)} * ${c(src[1], 1)}, ${c(src[0], 2)}, ${c(src[1], 3)})`);
          break;
        }
        case 'XPD': set(`vec4(cross(${this.read(src[0], 'f', 3)}, ${this.read(src[1], 'f', 3)}), 1.0)`); break;
        case 'RCP': scalar(`1.0 / ${s(0)}`); break;
        case 'RSQ': scalar(`inversesqrt(${s(0)})`); break;
        case 'SQRT': scalar(`sqrt(${s(0)})`); break;
        case 'EX2': scalar(`exp2(${s(0)})`); break;
        case 'LG2': scalar(`log2(${s(0)})`); break;
        case 'POW': scalar(`pow(${s(0)}, ${s(1)})`); break;
        case 'SIN': scalar(`sin(${s(0)})`); break;
        case 'COS': scalar(`cos(${s(0)})`); break;
        case 'EXP': {
          const x = s(0);
          set(`vec4(exp2(floor(${x})), ${x} - floor(${x}), exp2(${x}), 1.0)`);
          break;
        }
        case 'LOG': {
          const x = `abs(${s(0)})`;
          set(`vec4(floor(log2(${x})), ${x} / exp2(floor(log2(${x}))), log2(${x}), 1.0)`);
          break;
        }
        case 'LIT': {
          const v = a(0);
          set(`vec4(1.0, max(${v}.x, 0.0), ${v}.x > 0.0 ? exp2(clamp(${v}.w, -128.0, 128.0) * log2(max(${v}.y, 0.0))) : 0.0, 1.0)`);
          break;
        }
        case 'MIN': set(`min(${a(0)}, ${a(1)})`); break;
        case 'MAX': set(`max(${a(0)}, ${a(1)})`); break;
        case 'SLT': set(`vec4(lessThan(${a(0)}, ${a(1)}))`); break;
        case 'SGE': set(`vec4(greaterThanEqual(${a(0)}, ${a(1)}))`); break;
        case 'SGT': set(`vec4(greaterThan(${a(0)}, ${a(1)}))`); break;
        case 'SLE': set(`vec4(lessThanEqual(${a(0)}, ${a(1)}))`); break;
        case 'SEQ': set(`vec4(equal(${a(0)}, ${a(1)}))`); break;
        case 'SNE': set(`vec4(notEqual(${a(0)}, ${a(1)}))`); break;
        case 'CMP': set(`xx_sel(lessThan(${a(0)}, vec4(0.0)), ${a(1)}, ${a(2)})`, 'u'); break;
        case 'UCMP': set(`xx_sel(notEqual(${a(0)}, uvec4(0u)), ${a(1)}, ${a(2)})`, 'u'); break;
        case 'DIV': set(`${a(0)} / ${a(1)}`); break;
        case 'LDEXP': set(`${a(0)} * exp2(vec4(${a(1)}))`); break;
        case 'FRC': set(`fract(${a(0)})`); break;
        case 'FLR': set(`floor(${a(0)})`); break;
        case 'CEIL': set(`ceil(${a(0)})`); break;
        case 'ROUND': set(`roundEven(${a(0)})`); break;
        case 'TRUNC': set(`trunc(${a(0)})`); break;
        case 'SSG': set(`sign(${a(0)})`); break;
        case 'DDX':
        case 'DDX_FINE': set(this.stage === 'fs' ? `dFdx(${a(0)})` : 'vec4(0.0)'); break;
        case 'DDY':
        case 'DDY_FINE': set(this.stage === 'fs' ? `dFdy(${a(0)})` : 'vec4(0.0)'); break;
        case 'ARL': set(`ivec4(floor(${a(0)}))`, 'a'); break;
        case 'ARR': set(`ivec4(roundEven(${a(0)}))`, 'a'); break;
        case 'UARL': set(a(0), 'a'); break;
        case 'KILL':
        case 'DEMOTE':
          if (this.stage === 'fs') this.emit('discard;');
          break;
        case 'KILL_IF':
          if (this.stage === 'fs') this.emit(`if (any(lessThan(${a(0)}, vec4(0.0)))) discard;`);
          break;
        case 'IF':
          this.emit(`if (${s(0)} != 0.0) {`);
          this.open();
          break;
        case 'UIF':
          this.emit(`if (${s(0)} != 0u) {`);
          this.open();
          break;
        case 'ELSE':
          this.close();
          this.emit('} else {');
          this.open();
          break;
        case 'ENDIF':
        case 'ENDLOOP':
          this.close();
          this.emit('}');
          break;
        case 'BGNLOOP':
          this.emit(`for (int i${loops} = 0; i${loops} < ${MAX_ITERATIONS}; i${loops}++) {`);
          loops++;
          this.open();
          break;
        case 'BRK': this.emit('break;'); break;
        case 'CONT': this.emit('continue;'); break;
        case 'RET': this.emit('return;'); break;
        case 'END':
        case 'NOP':
          break;
        // Integers.
        case 'I2F':
        case 'U2F': set(`vec4(${a(0)})`); break;
        case 'F2I': set(`ivec4(${a(0)})`); break;
        case 'F2U': set(`uvec4(max(${a(0)}, vec4(0.0)))`); break;
        case 'NOT': set(`~${a(0)}`); break;
        case 'AND': set(`${a(0)} & ${a(1)}`); break;
        case 'OR': set(`${a(0)} | ${a(1)}`); break;
        case 'XOR': set(`${a(0)} ^ ${a(1)}`); break;
        case 'SHL': set(`${a(0)} << (${a(1)} & 31u)`); break;
        case 'ISHR': set(`${a(0)} >> (${a(1)} & 31)`); break;
        case 'USHR': set(`${a(0)} >> (${a(1)} & 31u)`); break;
        case 'UADD': set(`${a(0)} + ${a(1)}`); break;
        case 'UMUL': set(`${a(0)} * ${a(1)}`); break;
        case 'UMAD': set(`${a(0)} * ${a(1)} + ${a(2)}`); break;
        case 'IMAX':
        case 'UMAX': set(`max(${a(0)}, ${a(1)})`); break;
        case 'IMIN':
        case 'UMIN': set(`min(${a(0)}, ${a(1)})`); break;
        case 'INEG': set(`-${a(0)}`); break;
        case 'IABS': set(`abs(${a(0)})`); break;
        case 'ISSG': set(`sign(${a(0)})`); break;
        case 'ISGE':
        case 'USGE':
        case 'FSGE': mask(`greaterThanEqual(${a(0)}, ${a(1)})`); break;
        case 'ISLT':
        case 'USLT':
        case 'FSLT': mask(`lessThan(${a(0)}, ${a(1)})`); break;
        case 'USEQ':
        case 'FSEQ': mask(`equal(${a(0)}, ${a(1)})`); break;
        case 'USNE':
        case 'FSNE': mask(`notEqual(${a(0)}, ${a(1)})`); break;
        case 'IDIV': this.helpers.add('idiv'); set(`xx_idiv(${a(0)}, ${a(1)})`); break;
        case 'MOD': this.helpers.add('idiv'); set(`xx_imod(${a(0)}, ${a(1)})`); break;
        case 'UDIV': this.helpers.add('udiv'); set(`xx_udiv(${a(0)}, ${a(1)})`); break;
        case 'UMOD': this.helpers.add('udiv'); set(`xx_umod(${a(0)}, ${a(1)})`); break;
        case 'IMUL_HI': helper('mulhi', `xx_imulhi(${a(0)}, ${a(1)})`); break;
        case 'UMUL_HI': helper('mulhi', `xx_umulhi(${a(0)}, ${a(1)})`); break;
        case 'UBFE': helper('bfe', `xx_ubfe(${a(0)}, ${a(1)}, ${a(2)})`); break;
        case 'IBFE': helper('bfe', `xx_ibfe(${a(0)}, ${a(1)}, ${a(2)})`); break;
        case 'BFI': helper('bfe', `xx_bfi(${a(0)}, ${a(1)}, ${a(2)}, ${a(3)})`); break;
        case 'BREV': helper('bits', `xx_brev(${a(0)})`); break;
        case 'POPC': helper('bits', `xx_popc(${a(0)})`); break;
        case 'LSB': helper('bits', `xx_lsb(${a(0)})`); break;
        case 'UMSB': helper('bits', `xx_umsb(${a(0)})`); break;
        case 'IMSB': helper('bits', `xx_imsb(${a(0)})`); break;
        case 'PK2H': scalar(`packHalf2x16(${this.read(src[0], 'f', 2)})`); break;
        case 'UP2H': set(`unpackHalf2x16(${s(0)}).xyxy`); break;
        default:
          fail(`unsupported instruction ${op}`);
      }
    }
    if (this.depth !== 1) fail('unbalanced control flow');
  }

  open() {
    if (++this.depth > MAX_NESTING) fail('nesting too deep');
  }

  close() {
    if (--this.depth < 1) fail('unbalanced control flow');
  }

  // Declarations every stage has: registers, constants, uniform buffers, immediates, samplers,
  // helpers.
  header() {
    const sh = this.sh;
    const p = this.p;
    const out = [];
    if (sh.consts > 0) out.push(`uniform uvec4 ${p}_c[${sh.consts}];`);
    for (const [d, size] of sh.ubos) out.push(`layout(std140) uniform ${p}_b${d} { uvec4 ${p}_u${d}[${size}]; };`);
    if (sh.imms.length > 0) {
      const imms = [];
      for (let i = 0; i < sh.imms.length; i++) imms.push(uvec(sh.imms[i] ?? [0, 0, 0, 0]));
      out.push(`const uvec4 ${p}_imm[${sh.imms.length}] = uvec4[${sh.imms.length}](${imms.join(', ')});`);
    }
    for (const [index, type] of this.samplerTypes) out.push(`uniform highp ${type} ${p}_s${index};`);
    if (this.levels) out.push(`uniform int ${p}_lv[${MAX_SAMPLERS}];`);
    for (const [index] of this.samplerTypes) {
      const swz = this.key.swizzles?.[index];
      if (!swz || swz === '0123') continue;
      const one = this.samplerKinds.get(index) === 'f' ? `${ONE}u` : '1u';
      const comps = swz.split('').map((d) => (Number(d) < 4 ? `v.${'xyzw'[Number(d)]}` : Number(d) === 4 ? '0u' : one));
      out.push(`uvec4 ${p}_tex${index}(uvec4 v) { return uvec4(${comps.join(', ')}); }`);
    }
    for (const name of ['sel', 'idiv', 'udiv', 'mulhi', 'bfe', 'bits']) if (this.helpers.has(name)) out.push(HELPERS[name]);
    const locals = [];
    for (let i = 0; i < sh.temps; i++) if (!sh.tempArray[i]) locals.push(`t${i}`);
    if (locals.length) out.push(`uvec4 ${locals.join(', ')};`);
    for (const [id, a] of sh.arrays) out.push(`uvec4 t_a${id}[${a.last - a.first + 1}];`);
    for (let i = 0; i < sh.addrs; i++) out.push(`ivec4 ${p}_a${i};`);
    out.push(`vec4 ${p}_tc;`, `ivec4 ${p}_tci;`);
    for (const i of sh.outputs.keys()) out.push(`uvec4 o${i} = uvec4(0u, 0u, 0u, ${ONE}u);`);
    return out;
  }
}

function varyingName(sem) {
  return `v_${sem.name}${sem.index}`;
}

// What links: the vertex shader's outputs that the fragment shader reads (by semantic).
const VARYINGS = new Set(['GENERIC', 'TEXCOORD', 'COLOR', 'BCOLOR', 'FOG', 'CLIPVERTEX', 'PCOORD']);

// A varying's interpolation: flat ones (integers among them) go as bits.
function qualifier(input, key) {
  if (input.interp === 'CONSTANT' || (input.interp === 'COLOR' && key.flatshade)) return 'flat';
  if (input.location === 'CENTROID') return 'centroid';
  return 'smooth';
}

// Transform feedback (the vertex shader's stream output, from its CREATE_OBJECT): the varyings
// WebGL captures. One buffer: interleaved, its stride in uvec4s and a remainder; several: separate,
// a varying each (WebGL captures at most 4 components a buffer then). Words no output writes are
// zeros. Returns { mode, varyings: [{ name, type, words }], buffers: [buffer index of each
// binding], strides: [bytes a vertex, per buffer] } or throws.
function streamOutput(so, vs) {
  const used = [...new Set(so.outputs.map((o) => o.buffer))].sort((a, b) => a - b);
  const words = new Map();
  for (const b of used) {
    const n = Math.max(so.strides[b] ?? 0, ...so.outputs.filter((o) => o.buffer === b).map((o) => o.offset + o.count));
    if (n > MAX_XFB_COMPONENTS) fail('transform feedback: too many components');
    words.set(b, new Array(n).fill('0u'));
  }
  for (const o of so.outputs) {
    if (!vs.outputs.has(o.register)) fail(`transform feedback: OUT[${o.register}] not declared`);
    for (let c = 0; c < o.count; c++) {
      if (o.start + c > 3) fail('transform feedback: bad component');
      words.get(o.buffer)[o.offset + c] = `o${o.register}.${'xyzw'[o.start + c]}`;
    }
  }
  const separate = used.length > 1;
  const varyings = [];
  for (const b of used) {
    const w = words.get(b);
    if (separate && w.length > MAX_XFB_SEPARATE) fail('transform feedback: more than 4 components in a separate buffer');
    for (let i = 0; i < w.length; i += 4) {
      const part = w.slice(i, i + 4);
      const type = part.length === 1 ? 'uint' : `uvec${part.length}`;
      varyings.push({ name: `xfb_${b}_${i / 4}`, type, value: `${type}(${part.join(', ')})` });
    }
  }
  return { mode: separate ? 'separate' : 'interleaved', varyings, buffers: used,
    strides: used.map((b) => words.get(b).length * 4) };
}

// The GLSL pair for the vertex shader `vs` and fragment shader `fs` (parseTgsi), the draw's `key`:
// { swizzles: { vs: [..], fs: [..] } (per sampler: four digits, 0-3 x-w, 4 zero, 5 one),
// alphaFunc (0-7, 7 or undefined: none), cbufs (colour buffers), cbufTypes ([f|i|u|r] a colour
// buffer: what its format holds; r an sRGB one written without encoding), attribTypes ([f|i|u] a vertex input), flatshade, so (the vertex
// shader's stream output: { strides: [4], outputs: [{ register, start, count, buffer, offset }] }) }.
// Returns { vs, fs, samplers: { vs: [indexes], fs: [indexes] }, inputs: [vertex shader input
// indexes], consts: { vs, fs } (vec4s), ubos: { vs: [indexes], fs: [indexes] }, levels: { vs, fs }
// (whether the shader asks for the views' levels), attribTypes ({ input: f|i|u }), xfb
// (streamOutput's, { error } if WebGL can't capture it, or null) }.
export function linkTgsi(vs, fs, key = {}) {
  if (vs.processor !== 'vs' || fs.processor !== 'fs') fail('not a vertex and a fragment shader');
  // The fragment shader's inputs that the vertex shader writes; the rest read as (0, 0, 0, 1).
  const vsOut = new Map();
  for (const [i, o] of vs.outputs) if (VARYINGS.has(o.name)) vsOut.set(varyingName(o), i);
  const linked = new Map();
  for (const [, input] of fs.inputs) {
    if (!VARYINGS.has(input.name)) continue;
    const name = varyingName(input);
    if (vsOut.has(name)) linked.set(name, qualifier(input, key));
  }
  const attribType = (i) => (['i', 'u'].includes(key.attribTypes?.[i]) ? key.attribTypes[i] : 'f');

  const vw = new Writer(vs, 'vs', {
    input: (i) => {
      if (!vs.inputs.has(i)) fail(`IN[${i}] not declared`);
      return attribType(i) === 'f' ? `floatBitsToUint(vs_in${i})` : attribType(i) === 'i' ? `uvec4(vs_in${i})` : `vs_in${i}`;
    },
    sv: (name) => {
      switch (name) {
        case 'VERTEXID': return 'uvec4(uint(gl_VertexID))';
        case 'VERTEXID_NOBASE': return 'uvec4(uint(gl_VertexID - int(vs_adj.w)))';
        case 'BASEVERTEX': return 'uvec4(uint(int(vs_adj.w)))';
        case 'INSTANCEID': return 'uvec4(uint(gl_InstanceID))';
        case 'BASEINSTANCE':
        case 'DRAWID': return 'uvec4(0u)';
        default: fail(`unsupported system value ${name}`);
      }
    },
  }, { swizzles: key.swizzles?.vs });
  vw.body();
  // Stream output WebGL can't capture: the program draws, without it (xfb.error says why).
  let xfb = null;
  if (key.so?.outputs?.length) {
    try {
      xfb = streamOutput(key.so, vs);
    } catch (e) {
      if (!(e instanceof TgsiError)) throw e;
      xfb = { error: e.message, varyings: [] };
    }
  }
  const vsLines = ['#version 300 es', 'precision highp float;', 'precision highp int;', 'uniform vec4 vs_adj;'];
  for (const i of vs.inputs.keys()) vsLines.push(`layout(location = ${i}) in highp ${VEC[attribType(i)]}4 vs_in${i};`);
  for (const [name, q] of linked) vsLines.push(q === 'flat' ? `flat out uvec4 ${name};` : `${q} out vec4 ${name};`);
  for (const v of xfb?.varyings ?? []) vsLines.push(`flat out highp ${v.type} ${v.name};`);
  vsLines.push(...vw.header(), 'void body() {', ...vw.lines, '}', 'void main() {', '  body();');
  let position = null;
  let psize = null;
  for (const [i, o] of vs.outputs) {
    if (o.name === 'POSITION') position = i;
    else if (o.name === 'PSIZE') psize = i;
    else if (linked.has(varyingName(o))) {
      const flat = linked.get(varyingName(o)) === 'flat';
      vsLines.push(`  ${varyingName(o)} = ${flat ? `o${i}` : `uintBitsToFloat(o${i})`};`);
    }
  }
  for (const v of xfb?.varyings ?? []) vsLines.push(`  ${v.name} = ${v.value};`);
  // vs_adj: y flip (the viewport's, GL's is always up), half-z clip, point size (without PSIZE),
  // the draw's index bias.
  if (position !== null) {
    vsLines.push(`  vec4 p = uintBitsToFloat(o${position});`,
      '  gl_Position = vec4(p.x, p.y * vs_adj.x, vs_adj.y != 0.0 ? 2.0 * p.z - p.w : p.z, p.w);');
  } else {
    vsLines.push('  gl_Position = vec4(0.0, 0.0, 0.0, 1.0);');
  }
  vsLines.push(psize !== null ? `  gl_PointSize = uintBitsToFloat(o${psize}.x);` : '  gl_PointSize = vs_adj.z;', '}');

  const fw = new Writer(fs, 'fs', {
    input: (i) => {
      const input = fs.inputs.get(i) ?? fail(`IN[${i}] not declared`);
      switch (input.name) {
        case 'POSITION': return 'fs_pos';
        case 'FACE': return 'floatBitsToUint(vec4(gl_FrontFacing ? 1.0 : -1.0, 0.0, 0.0, 1.0))';
        case 'PCOORD': return 'floatBitsToUint(vec4(gl_PointCoord, 0.0, 1.0))';
        default: {
          const name = varyingName(input);
          if (!linked.has(name)) return `uvec4(0u, 0u, 0u, ${ONE}u)`;
          return linked.get(name) === 'flat' ? name : `floatBitsToUint(${name})`;
        }
      }
    },
    sv: (name) => {
      switch (name) {
        case 'POSITION': return 'fs_pos';
        case 'FACE': return 'floatBitsToUint(vec4(gl_FrontFacing ? 1.0 : -1.0, 0.0, 0.0, 1.0))';
        case 'SAMPLEID':
        case 'HELPER_INVOCATION': return 'uvec4(0u)';
        case 'SAMPLEPOS': return 'floatBitsToUint(vec4(0.5, 0.5, 0.0, 0.0))';
        case 'SAMPLEMASK': return 'uvec4(1u)';
        default: fail(`unsupported system value ${name}`);
      }
    },
  }, { swizzles: key.swizzles?.fs });
  fw.body();
  const center = fs.props.FS_COORD_PIXEL_CENTER === 'INTEGER' ? 0.5 : 0.0;
  const fsLines = ['#version 300 es', 'precision highp float;', 'precision highp int;',
    // fs_adj: gl_FragCoord.y to the shader's convention (y * x + y), the alpha test's reference.
    'uniform vec4 fs_adj;'];
  for (const [name, q] of linked) fsLines.push(q === 'flat' ? `flat in uvec4 ${name};` : `${q} in vec4 ${name};`);
  let colours = 0;
  const outputs = [];
  let depth = null;
  for (const [i, o] of fs.outputs) {
    if (o.name === 'COLOR') {
      if (o.index >= 8) fail(`COLOR[${o.index}]`);
      outputs.push([o.index, i]);
      colours = Math.max(colours, o.index + 1);
    } else if (o.name === 'POSITION') {
      depth = i;
    }
  }
  const allCbufs = fs.props.FS_COLOR0_WRITES_ALL_CBUFS === '1';
  const cbufs = Math.max(1, Math.min(key.cbufs ?? 1, 8));
  const nOut = allCbufs ? cbufs : colours;
  // r: an sRGB buffer written as it is (its surface is the linear format's: GL_FRAMEBUFFER_SRGB
  // off): what WebGL encodes on the way in, decoded first.
  const cbufType = (i) => (['i', 'u', 'r'].includes(key.cbufTypes?.[i]) ? key.cbufTypes[i] : 'f');
  const fromBits = (i, e) => ({ f: `uintBitsToFloat(${e})`, i: `ivec4(${e})`, u: e, r: `xx_raw(uintBitsToFloat(${e}))` })[cbufType(i)];
  for (let i = 0; i < nOut; i++) fsLines.push(`layout(location = ${i}) out highp ${VEC[cbufType(i) === 'r' ? 'f' : cbufType(i)]}4 fs_out${i};`);
  if ([...Array(nOut).keys()].some((i) => cbufType(i) === 'r')) {
    fsLines.push('vec4 xx_raw(vec4 c) { vec3 x = clamp(c.rgb, 0.0, 1.0);',
      '  return vec4(mix(x / 12.92, pow((x + 0.055) / 1.055, vec3(2.4)), greaterThan(x, vec3(0.04045))), c.a); }');
  }
  fsLines.push('uvec4 fs_pos;', ...fw.header(), 'void body() {', ...fw.lines, '}', 'void main() {');
  fsLines.push(`  fs_pos = floatBitsToUint(vec4(gl_FragCoord.x - ${center.toFixed(1)}, gl_FragCoord.y * fs_adj.x + fs_adj.y, gl_FragCoord.z, gl_FragCoord.w));`);
  fsLines.push('  body();');
  const colour0 = outputs.find(([index]) => index === 0)?.[1];
  // The alpha test (GLES has none): on colour 0.
  const ALPHA = ['false', '<', '==', '<=', '>', '!=', '>=', 'true'];
  if (key.alphaFunc !== undefined && key.alphaFunc !== 7 && colour0 !== undefined) {
    const f = key.alphaFunc;
    if (f === 0) fsLines.push('  discard;');
    else fsLines.push(`  if (!(uintBitsToFloat(o${colour0}.w) ${ALPHA[f]} fs_adj.z)) discard;`);
  }
  if (allCbufs && colour0 !== undefined) {
    for (let i = 0; i < nOut; i++) fsLines.push(`  fs_out${i} = ${fromBits(i, `o${colour0}`)};`);
  } else {
    for (const [index, i] of outputs) if (index < nOut) fsLines.push(`  fs_out${index} = ${fromBits(index, `o${i}`)};`);
  }
  if (depth !== null) fsLines.push(`  gl_FragDepth = uintBitsToFloat(o${depth}.z);`);
  fsLines.push('}');

  return {
    vs: vsLines.join('\n'),
    fs: fsLines.join('\n'),
    samplers: { vs: [...vw.samplerTypes.keys()], fs: [...fw.samplerTypes.keys()] },
    inputs: [...vs.inputs.keys()],
    consts: { vs: vs.consts, fs: fs.consts },
    ubos: { vs: [...vs.ubos.keys()], fs: [...fs.ubos.keys()] },
    levels: { vs: vw.levels, fs: fw.levels },
    attribTypes: Object.fromEntries([...vs.inputs.keys()].map((i) => [i, attribType(i)])),
    xfb,
  };
}

export { TgsiError };
