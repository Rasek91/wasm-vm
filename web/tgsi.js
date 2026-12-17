// gpu=virgl's shaders: Mesa's virgl driver sends them as TGSI text (tgsi_dump, floats as hex);
// this turns a vertex and a fragment shader into a GLSL ES 3.00 pair for WebGL 2 (virgl.js links
// and caches them). The caps virgl.zig reports make Mesa's shaders float-only (GLSL 1.20 level:
// no integers, no UBOs, no geometry or tessellation), so every register is a vec4 of floats.
//
// parseTgsi(text) reads a shader (and throws on anything malformed or beyond the limits below: the
// text is the guest's); linkTgsi(vs, fs, key) writes the pair: the vertex shader's outputs go to
// the fragment shader's inputs by semantic, the parts the draw decides (sampler swizzles, the
// alpha test, how many colour buffers) come from `key`. Loops are bounded, indexes clamped: a
// guest's shader can't hang the GPU in a loop or read outside its registers.

const MAX_TEXT = 1 << 20;
const MAX_INSNS = 1 << 16;
const MAX_TEMPS = 4096;
const MAX_CONSTS = 4096;
const MAX_IO = 32;
const MAX_SAMPLERS = 16;
const MAX_IMMS = 4096;
const MAX_ADDRS = 4;
const MAX_NESTING = 64;
// Iterations of one loop at most (TGSI's BGNLOOP has no bound of its own).
const MAX_ITERATIONS = 65536;

const PROCESSORS = { VERT: 'vs', FRAG: 'fs', GEOM: 'gs', TESS_CTRL: 'tcs', TESS_EVAL: 'tes', COMP: 'cs' };
const TARGETS = new Set(['BUFFER', '1D', '2D', '3D', 'CUBE', 'RECT', 'SHADOW1D', 'SHADOW2D', 'SHADOWRECT', '1D_ARRAY',
  '2D_ARRAY', 'SHADOW1D_ARRAY', 'SHADOW2D_ARRAY', 'SHADOWCUBE', '2D_MSAA', '2D_ARRAY_MSAA', 'CUBEARRAY',
  'SHADOWCUBEARRAY', 'UNKNOWN']);

// Opcodes: [destinations, sources].
const OPS = {
  ARL: [1, 1], ARR: [1, 1], UARL: [1, 1], MOV: [1, 1], LIT: [1, 1], RCP: [1, 1], RSQ: [1, 1], EXP: [1, 1], LOG: [1, 1],
  MUL: [1, 2], ADD: [1, 2], DP2: [1, 2], DP3: [1, 2], DP4: [1, 2], DPH: [1, 2], DST: [1, 2], MIN: [1, 2], MAX: [1, 2],
  SLT: [1, 2], SGE: [1, 2], SEQ: [1, 2], SGT: [1, 2], SLE: [1, 2], SNE: [1, 2], MAD: [1, 3], FMA: [1, 3],
  LRP: [1, 3], SQRT: [1, 1], FRC: [1, 1], FLR: [1, 1], ROUND: [1, 1], TRUNC: [1, 1], CEIL: [1, 1], EX2: [1, 1],
  LG2: [1, 1], POW: [1, 2], COS: [1, 1], SIN: [1, 1], DDX: [1, 1], DDY: [1, 1], DDX_FINE: [1, 1], DDY_FINE: [1, 1],
  KILL: [0, 0], KILL_IF: [0, 1], DEMOTE: [0, 0], SSG: [1, 1], CMP: [1, 3], UCMP: [1, 3], DIV: [1, 2], XPD: [1, 2],
  LDEXP: [1, 2],
  TEX: [1, 2], TXP: [1, 2], TXB: [1, 2], TXL: [1, 2], TXD: [1, 4], TXF: [1, 2], TXQ: [1, 2], TEX_LZ: [1, 2],
  TXF_LZ: [1, 2], TEX2: [1, 3], TXB2: [1, 3], TXL2: [1, 3], TG4: [1, 3],
  IF: [0, 1], UIF: [0, 1], ELSE: [0, 0], ENDIF: [0, 0], BGNLOOP: [0, 0], ENDLOOP: [0, 0], BRK: [0, 0],
  CONT: [0, 0], RET: [0, 0], END: [0, 0], NOP: [0, 0],
  // Integer operations (not expected from a float-only driver): on the registers' bits.
  I2F: [1, 1], U2F: [1, 1], F2I: [1, 1], F2U: [1, 1], NOT: [1, 1], AND: [1, 2], OR: [1, 2], XOR: [1, 2], SHL: [1, 2],
  ISHR: [1, 2], USHR: [1, 2], UADD: [1, 2], UMUL: [1, 2], UMAD: [1, 3], IMAX: [1, 2], IMIN: [1, 2], UMAX: [1, 2],
  UMIN: [1, 2], INEG: [1, 1], IABS: [1, 1], ISSG: [1, 1], ISGE: [1, 2], ISLT: [1, 2], USEQ: [1, 2], USNE: [1, 2],
  USGE: [1, 2], USLT: [1, 2], FSEQ: [1, 2], FSNE: [1, 2], FSGE: [1, 2], FSLT: [1, 2], IDIV: [1, 2], UDIV: [1, 2],
  UMOD: [1, 2], MOD: [1, 2],
};
const TEXTURE_OPS = new Set(['TEX', 'TXP', 'TXB', 'TXL', 'TXD', 'TXF', 'TXQ', 'TEX_LZ', 'TXF_LZ', 'TEX2', 'TXB2', 'TXL2',
  'TG4']);

class TgsiError extends Error {}
const fail = (message) => {
  throw new TgsiError(message);
};

// A register operand: `-|FILE[dim][index]|.swizzle` with indirect indexes (FILE[ADDR[0].x+3](array)).
function parseOperand(text, dst) {
  let s = text.trim();
  const op = { neg: false, abs: false, file: '', dim: null, index: 0, ind: null, array: 0, swizzle: 'xyzw' };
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
    const end = s.indexOf(']', s.indexOf('[', 1) > 0 && s.indexOf('[', 1) < s.indexOf(']') ? s.indexOf(']') + 1 : 1);
    if (end < 0) fail(`bad operand ${text}`);
    const inner = s.slice(1, end);
    s = s.slice(end + 1);
    let b;
    let n;
    if (/^-?\d+$/.test(inner)) {
      b = { index: Number(inner), ind: null };
    } else if ((n = /^([A-Z]+)\[(\d+)\]\.([xyzw])([+-]\d+)?$/.exec(inner))) {
      b = { index: Number(n[4] ?? 0), ind: { file: n[1], index: Number(n[2]), comp: n[3] } };
    } else {
      fail(`bad index ${inner}`);
    }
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
    if (brackets[0].ind) fail(`indirect dimension in ${text}`);
    op.dim = brackets[0].index;
  }
  op.index = reg.index;
  op.ind = reg.ind;
  op.array = reg.array ?? 0;
  if (s.length > 0) {
    const w = /^\.([xyzw]{1,4})$/.exec(s);
    if (!w) fail(`bad operand ${text}`);
    op.swizzle = dst ? w[1] : w[1].padEnd(4, w[1][w[1].length - 1]);
  }
  if (op.ind && (op.ind.file !== 'ADDR' || op.ind.index >= MAX_ADDRS)) fail(`bad indirect ${text}`);
  if (Math.abs(op.index) > 1 << 20) fail(`bad index ${text}`);
  return op;
}

// The shader: { processor, props, inputs, outputs, svs, temps, arrays, consts, samplers, views, addrs,
// imms, insns }.
export function parseTgsi(text) {
  if (typeof text !== 'string' || text.length > MAX_TEXT) fail('shader text too long');
  const sh = { processor: null, props: {}, inputs: new Map(), outputs: new Map(), svs: new Map(), temps: 0,
    arrays: new Map(), tempArray: [], consts: 0, samplers: new Set(), views: new Map(), addrs: 0, imms: [], insns: [] };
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
  for (const p of parts.slice(1)) {
    let a;
    if ((a = /^ARRAY\((\d+)\)$/.exec(p))) array = Number(a[1]);
    else if ((a = /^([A-Z_]+)(?:\[(\d+)\])?$/.exec(p))) {
      const word = a[1];
      if (['CONSTANT', 'LINEAR', 'PERSPECTIVE', 'COLOR'].includes(word) && file === 'IN' && sh.processor === 'fs' && semantic) interp = word;
      else if (['CENTER', 'CENTROID', 'SAMPLE'].includes(word) && semantic) location = word;
      else if (word === 'LOCAL' || word === 'INVARIANT' || ['FLOAT', 'UNORM', 'SNORM', 'SINT', 'UINT'].includes(word)) continue;
      else if (file === 'SVIEW' && TARGETS.has(word)) target = word;
      else if (!semantic) semantic = { name: word, index: Number(a[2] ?? 0) };
    } else if (file === 'SVIEW' && TARGETS.has(p)) {
      target = p;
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
    case 'CONST':
      if (m[3] !== undefined && Number(m[3]) !== 0) break; // a UBO: not offered
      if (last >= MAX_CONSTS) fail('too many constants');
      sh.consts = Math.max(sh.consts, last + 1);
      break;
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
      for (let i = first; i <= last; i++) sh.views.set(i, target ?? '2D');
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
    if (!/^-?\d+$/.test(t)) fail(`bad immediate ${line}`);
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

const f32 = new Float32Array(1);
const u32 = new Uint32Array(f32.buffer);

function floatLiteral(bits) {
  u32[0] = bits;
  const f = f32[0];
  // NaNs, infinities, -0 and denormals (which a GPU may flush) keep their bits.
  if (!Number.isFinite(f) || (f === 0 && bits !== 0) || (bits & 0x7f800000) === 0 && f !== 0) return `uintBitsToFloat(${bits >>> 0}u)`;
  let s;
  for (let p = 1; p <= 9; p++) {
    s = f.toPrecision(p);
    if (Math.fround(Number(s)) === f) break;
  }
  s = String(Number(s));
  if (!/[.eE]/.test(s)) s += '.0';
  return s;
}

// What a texture target is in GLSL: { sampler type, coordinate components, shadow, array, cube }.
function samplerOf(target) {
  switch (target) {
    case '1D': return { type: 'sampler2D', dims: 1, shadow: false };
    case '2D': return { type: 'sampler2D', dims: 2, shadow: false };
    case 'RECT': return { type: 'sampler2D', dims: 2, shadow: false, rect: true };
    case '3D': return { type: 'sampler3D', dims: 3, shadow: false };
    case 'CUBE': return { type: 'samplerCube', dims: 3, shadow: false };
    case '1D_ARRAY': return { type: 'sampler2DArray', dims: 1, shadow: false, array: true };
    case '2D_ARRAY': return { type: 'sampler2DArray', dims: 2, shadow: false, array: true };
    case 'SHADOW1D': return { type: 'sampler2DShadow', dims: 1, shadow: true };
    case 'SHADOW2D': return { type: 'sampler2DShadow', dims: 2, shadow: true };
    case 'SHADOWRECT': return { type: 'sampler2DShadow', dims: 2, shadow: true, rect: true };
    case 'SHADOWCUBE': return { type: 'samplerCubeShadow', dims: 3, shadow: true };
    case 'SHADOW1D_ARRAY': return { type: 'sampler2DArrayShadow', dims: 1, shadow: true, array: true };
    case 'SHADOW2D_ARRAY': return { type: 'sampler2DArrayShadow', dims: 2, shadow: true, array: true };
    default: return null;
  }
}

const SWIZZLE = ['x', 'y', 'z', 'w', '0.0', '1.0'];

// One stage's GLSL. `io` says how its inputs and outputs are named (from linkTgsi).
class Writer {
  constructor(sh, stage, io, key) {
    Object.assign(this, { sh, stage, io, key });
    this.p = stage; // uniform prefix: vs / fs
    this.lines = [];
    this.depth = 1;
    this.samplerTypes = new Map(); // sampler index -> GLSL sampler type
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

  register(op) {
    const sh = this.sh;
    switch (op.file) {
      case 'TEMP': {
        const array = op.array || (op.ind ? 0 : sh.tempArray[op.index]) || 0;
        if (array) {
          const a = sh.arrays.get(array) ?? fail(`no array ${array}`);
          const i = this.indexed(op, a.first, a.last - a.first + 1);
          return i === null ? 'vec4(0.0)' : `t_a${array}[${i}]`;
        }
        if (op.ind) fail('indirect temporary without an array');
        if (op.index < 0 || op.index >= sh.temps) fail(`TEMP[${op.index}] not declared`);
        return `t${op.index}`;
      }
      case 'CONST': {
        if (op.dim) return 'vec4(0.0)';
        if (sh.consts === 0) return 'vec4(0.0)';
        const i = this.indexed(op, 0, sh.consts);
        return i === null ? 'vec4(0.0)' : `${this.p}_c[${i}]`;
      }
      case 'IMM':
        if (op.ind) {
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
        return `vec4(${this.p}_a${op.index})`;
      default:
        fail(`unsupported register file ${op.file}`);
    }
  }

  src(op, n = 4) {
    let e = this.register(op);
    const swz = op.swizzle.slice(0, n);
    if (swz !== 'xyzw'.slice(0, n) || n < 4) e = `${e}.${swz}`;
    if (op.abs) e = `abs(${e})`;
    if (op.neg) e = `(-${e})`;
    return e;
  }

  // A scalar (the first component of the swizzle).
  s(op) {
    return this.src(op, 1);
  }

  // dst = value (a vec4 expression), with the write mask and saturation.
  assign(dst, value, sat) {
    if (sat) value = `clamp(${value}, 0.0, 1.0)`;
    const mask = dst.swizzle;
    if (dst.file === 'ADDR') {
      if (dst.index >= this.sh.addrs) fail(`ADDR[${dst.index}] not declared`);
      this.emit(`${this.p}_a${dst.index}.${mask} = ivec4(${value}).${mask};`);
      return;
    }
    let reg;
    if (dst.file === 'TEMP' || dst.file === 'OUT') reg = this.register({ ...dst, swizzle: 'xyzw', neg: false, abs: false });
    else fail(`can't write ${dst.file}`);
    if (reg === 'vec4(0.0)') return;
    if (mask === 'xyzw') this.emit(`${reg} = ${value};`);
    else this.emit(`${reg}.${mask} = (${value}).${mask};`);
  }

  sampler(index, target) {
    const info = samplerOf(target) ?? fail(`unsupported texture target ${target}`);
    if (!this.sh.samplers.has(index) && !this.sh.views.has(index)) fail(`SAMP[${index}] not declared`);
    const prev = this.samplerTypes.get(index);
    if (prev && prev !== info.type) fail(`SAMP[${index}] used as two kinds of texture`);
    this.samplerTypes.set(index, info.type);
    return { ...info, name: `${this.p}_s${index}`, index };
  }

  // The sampler view's swizzle (and an X format's alpha): from the draw.
  swizzled(index, value, shadow) {
    const swz = this.key.swizzles?.[index];
    if (shadow) return `vec4(${value})`;
    if (!swz || swz === '0123') return value;
    const v = `${this.p}_tex`;
    return `${v}${index}(${value})`;
  }

  texture(insn) {
    const { op, src } = insn;
    const sampIndex = op === 'TXD' ? 3 : ['TEX2', 'TXB2', 'TXL2', 'TG4'].includes(op) ? 2 : 1;
    const samp = src[sampIndex];
    if (samp.file !== 'SAMP') fail(`${op} without a sampler`);
    const t = this.sampler(samp.index, insn.target);
    const c = this.src(src[0]);
    const tc = `${this.p}_tc`;
    this.emit(`${tc} = ${c};`);
    if (t.rect) this.emit(`${tc}.xy /= vec2(textureSize(${t.name}, 0));`);
    // Coordinates: 1D textures are 2D ones of one row; arrays have the layer after the
    // coordinates; a shadow comparison's reference comes next (z or w, or src1.x).
    const n = t.dims + (t.array ? 1 : 0);
    const parts = [];
    if (t.dims === 1) parts.push(`${tc}.x`, '0.5', ...(t.array ? [`${tc}.y`] : []));
    else for (let i = 0; i < n; i++) parts.push(`${tc}.${'xyzw'[i]}`);
    if (t.shadow) parts.push(op.endsWith('2') ? this.s(src[1]) : `${tc}.${n < 3 ? 'z' : 'w'}`);
    const co = `vec${parts.length}(${parts.join(', ')})`;
    let value;
    const offset = insn.offsets.length ? this.offset(insn.offsets[0], t.dims) : null;
    switch (op) {
      case 'TEX':
      case 'TEX2':
        value = offset ? `textureOffset(${t.name}, ${co}, ${offset})` : `texture(${t.name}, ${co})`;
        break;
      case 'TXP':
        if (t.array || t.type === 'samplerCube') fail('TXP on an array or cube');
        if (t.dims === 1) value = `textureProj(${t.name}, vec3(${tc}.x, 0.5 * ${tc}.w, ${tc}.w))`;
        else if (t.shadow) value = `textureProj(${t.name}, vec4(${tc}.xy, ${tc}.z, ${tc}.w))`;
        else if (t.dims === 2) value = `textureProj(${t.name}, vec3(${tc}.xy, ${tc}.w))`;
        else value = `textureProj(${t.name}, ${tc})`;
        if (offset) value = value.replace('textureProj(', 'textureProjOffset(').replace(/\)$/, `, ${offset})`);
        break;
      case 'TXB':
      case 'TXB2': {
        const bias = op === 'TXB2' ? this.s(src[1]) : `${tc}.w`;
        value = offset ? `textureOffset(${t.name}, ${co}, ${offset}, ${bias})` : `texture(${t.name}, ${co}, ${bias})`;
        break;
      }
      case 'TXL':
      case 'TXL2':
      case 'TEX_LZ': {
        const lod = op === 'TEX_LZ' ? '0.0' : op === 'TXL2' ? this.s(src[1]) : `${tc}.w`;
        if (t.shadow && t.type !== 'sampler2DShadow') fail(`${op} on ${insn.target}`);
        value = offset ? `textureLodOffset(${t.name}, ${co}, ${lod}, ${offset})` : `textureLod(${t.name}, ${co}, ${lod})`;
        break;
      }
      case 'TXD': {
        const d = (o) => (t.dims === 1 ? `vec2(${this.s(o)}, 0.0)` : t.dims === 2 ? this.src(o, 2) : this.src(o, 3));
        value = `textureGrad(${t.name}, ${co}, ${d(src[1])}, ${d(src[2])})`;
        break;
      }
      case 'TXF':
      case 'TXF_LZ': {
        if (t.shadow || t.type === 'samplerCube') fail(`TXF on ${insn.target}`);
        const lod = op === 'TXF_LZ' ? '0' : `int(${tc}.w)`;
        const ic = t.dims === 1 ? (t.array ? `ivec3(${tc}.x, 0, ${tc}.y)` : `ivec2(${tc}.x, 0)`) :
          t.type === 'sampler2D' ? `ivec2(${tc}.xy)` : `ivec3(${tc}.xyz)`;
        value = offset ? `texelFetchOffset(${t.name}, ${ic}, ${lod}, ${offset})` : `texelFetch(${t.name}, ${ic}, ${lod})`;
        break;
      }
      case 'TXQ': {
        const size = `textureSize(${t.name}, int(${tc}.x))`;
        if (t.type === 'samplerCube' || t.type === 'samplerCubeShadow' || t.type.startsWith('sampler2D') && !t.array) {
          value = t.dims === 1 ? `vec4(float(${size}.x), 0.0, 0.0, 0.0)` : `vec4(vec2(${size}), 0.0, 0.0)`;
        } else if (t.dims === 1) {
          value = `vec4(float(${size}.x), float(${size}.z), 0.0, 0.0)`;
        } else {
          value = `vec4(vec3(${size}), 0.0)`;
        }
        this.assign(insn.dst, value, false);
        return;
      }
      case 'TG4': {
        if (t.shadow || t.dims === 1) fail(`TG4 on ${insn.target}`);
        const comp = this.s(src[1]);
        value = `textureGather(${t.name}, ${co}, int(${comp}))`;
        break;
      }
      default:
        fail(`unsupported texture instruction ${op}`);
    }
    this.assign(insn.dst, this.swizzled(samp.index, value, t.shadow), insn.sat);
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
    const ints = (o) => `floatBitsToInt(${this.src(o)})`;
    const uints = (o) => `floatBitsToUint(${this.src(o)})`;
    const fromInt = (e) => `intBitsToFloat(${e})`;
    const fromUint = (e) => `uintBitsToFloat(${e})`;
    const bools = (e) => `uintBitsToFloat(uvec4(${e}) * 0xffffffffu)`;
    let loops = 0;
    for (const insn of this.sh.insns) {
      const { op, src, dst, sat } = insn;
      const a = src[0] && (() => this.src(src[0]));
      const b = src[1] && (() => this.src(src[1]));
      const c = src[2] && (() => this.src(src[2]));
      const set = (value) => this.assign(dst, value, sat);
      const scalar = (e) => set(`vec4(${e})`);
      if (TEXTURE_OPS.has(op)) {
        this.texture(insn);
        continue;
      }
      switch (op) {
        case 'MOV': set(a()); break;
        case 'ADD': set(`${a()} + ${b()}`); break;
        case 'MUL': set(`${a()} * ${b()}`); break;
        case 'MAD':
        case 'FMA': set(`${a()} * ${b()} + ${c()}`); break;
        case 'LRP': set(`mix(${c()}, ${b()}, ${a()})`); break;
        case 'DP2': scalar(`dot(${this.src(src[0], 2)}, ${this.src(src[1], 2)})`); break;
        case 'DP3': scalar(`dot(${this.src(src[0], 3)}, ${this.src(src[1], 3)})`); break;
        case 'DP4': scalar(`dot(${a()}, ${b()})`); break;
        case 'DPH': scalar(`dot(${this.src(src[0], 3)}, ${this.src(src[1], 3)}) + ${this.s({ ...src[1], swizzle: src[1].swizzle.slice(3) })}`); break;
        case 'DST': set(`vec4(1.0, ${this.s({ ...src[0], swizzle: src[0].swizzle.slice(1) })} * ${this.s({ ...src[1], swizzle: src[1].swizzle.slice(1) })}, ${this.s({ ...src[0], swizzle: src[0].swizzle.slice(2) })}, ${this.s({ ...src[1], swizzle: src[1].swizzle.slice(3) })})`); break;
        case 'XPD': set(`vec4(cross(${this.src(src[0], 3)}, ${this.src(src[1], 3)}), 1.0)`); break;
        case 'RCP': scalar(`1.0 / ${this.s(src[0])}`); break;
        case 'RSQ': scalar(`inversesqrt(${this.s(src[0])})`); break;
        case 'SQRT': scalar(`sqrt(${this.s(src[0])})`); break;
        case 'EX2': scalar(`exp2(${this.s(src[0])})`); break;
        case 'LG2': scalar(`log2(${this.s(src[0])})`); break;
        case 'POW': scalar(`pow(${this.s(src[0])}, ${this.s(src[1])})`); break;
        case 'SIN': scalar(`sin(${this.s(src[0])})`); break;
        case 'COS': scalar(`cos(${this.s(src[0])})`); break;
        case 'EXP': {
          const x = this.s(src[0]);
          set(`vec4(exp2(floor(${x})), ${x} - floor(${x}), exp2(${x}), 1.0)`);
          break;
        }
        case 'LOG': {
          const x = `abs(${this.s(src[0])})`;
          set(`vec4(floor(log2(${x})), ${x} / exp2(floor(log2(${x}))), log2(${x}), 1.0)`);
          break;
        }
        case 'LIT': {
          const v = a();
          set(`vec4(1.0, max(${v}.x, 0.0), ${v}.x > 0.0 ? exp2(clamp(${v}.w, -128.0, 128.0) * log2(max(${v}.y, 0.0))) : 0.0, 1.0)`);
          break;
        }
        case 'MIN': set(`min(${a()}, ${b()})`); break;
        case 'MAX': set(`max(${a()}, ${b()})`); break;
        case 'SLT': set(`vec4(lessThan(${a()}, ${b()}))`); break;
        case 'SGE': set(`vec4(greaterThanEqual(${a()}, ${b()}))`); break;
        case 'SGT': set(`vec4(greaterThan(${a()}, ${b()}))`); break;
        case 'SLE': set(`vec4(lessThanEqual(${a()}, ${b()}))`); break;
        case 'SEQ': set(`vec4(equal(${a()}, ${b()}))`); break;
        case 'SNE': set(`vec4(notEqual(${a()}, ${b()}))`); break;
        case 'CMP': set(`mix(${c()}, ${b()}, lessThan(${a()}, vec4(0.0)))`); break;
        case 'UCMP': set(`mix(${c()}, ${b()}, notEqual(${uints(src[0])}, uvec4(0u)))`); break;
        case 'DIV': set(`${a()} / ${b()}`); break;
        case 'LDEXP': set(`${a()} * exp2(${b()})`); break;
        case 'FRC': set(`fract(${a()})`); break;
        case 'FLR': set(`floor(${a()})`); break;
        case 'CEIL': set(`ceil(${a()})`); break;
        case 'ROUND': set(`roundEven(${a()})`); break;
        case 'TRUNC': set(`trunc(${a()})`); break;
        case 'SSG': set(`sign(${a()})`); break;
        case 'DDX':
        case 'DDX_FINE': set(this.stage === 'fs' ? `dFdx(${a()})` : 'vec4(0.0)'); break;
        case 'DDY':
        case 'DDY_FINE': set(this.stage === 'fs' ? `dFdy(${a()})` : 'vec4(0.0)'); break;
        case 'ARL': set(`floor(${a()})`); break;
        case 'ARR': set(`roundEven(${a()})`); break;
        case 'UARL': set(`vec4(${ints(src[0])})`); break;
        case 'KILL':
        case 'DEMOTE':
          if (this.stage === 'fs') this.emit('discard;');
          break;
        case 'KILL_IF':
          if (this.stage === 'fs') this.emit(`if (any(lessThan(${a()}, vec4(0.0)))) discard;`);
          break;
        case 'IF':
          this.emit(`if (${this.s(src[0])} != 0.0) {`);
          this.open();
          break;
        case 'UIF':
          this.emit(`if (floatBitsToUint(${this.s(src[0])}) != 0u) {`);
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
        // On the registers' bits.
        case 'I2F': set(`vec4(${ints(src[0])})`); break;
        case 'U2F': set(`vec4(${uints(src[0])})`); break;
        case 'F2I': set(fromInt(`ivec4(${a()})`)); break;
        case 'F2U': set(fromUint(`uvec4(max(${a()}, vec4(0.0)))`)); break;
        case 'NOT': set(fromUint(`~${uints(src[0])}`)); break;
        case 'AND': set(fromUint(`${uints(src[0])} & ${uints(src[1])}`)); break;
        case 'OR': set(fromUint(`${uints(src[0])} | ${uints(src[1])}`)); break;
        case 'XOR': set(fromUint(`${uints(src[0])} ^ ${uints(src[1])}`)); break;
        case 'SHL': set(fromUint(`${uints(src[0])} << (${uints(src[1])} & 31u)`)); break;
        case 'ISHR': set(fromInt(`${ints(src[0])} >> (${ints(src[1])} & 31)`)); break;
        case 'USHR': set(fromUint(`${uints(src[0])} >> (${uints(src[1])} & 31u)`)); break;
        case 'UADD': set(fromUint(`${uints(src[0])} + ${uints(src[1])}`)); break;
        case 'UMUL': set(fromUint(`${uints(src[0])} * ${uints(src[1])}`)); break;
        case 'UMAD': set(fromUint(`${uints(src[0])} * ${uints(src[1])} + ${uints(src[2])}`)); break;
        case 'IMAX': set(fromInt(`max(${ints(src[0])}, ${ints(src[1])})`)); break;
        case 'IMIN': set(fromInt(`min(${ints(src[0])}, ${ints(src[1])})`)); break;
        case 'UMAX': set(fromUint(`max(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'UMIN': set(fromUint(`min(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'INEG': set(fromInt(`-${ints(src[0])}`)); break;
        case 'IABS': set(fromInt(`abs(${ints(src[0])})`)); break;
        case 'ISSG': set(fromInt(`sign(${ints(src[0])})`)); break;
        case 'ISGE': set(bools(`greaterThanEqual(${ints(src[0])}, ${ints(src[1])})`)); break;
        case 'ISLT': set(bools(`lessThan(${ints(src[0])}, ${ints(src[1])})`)); break;
        case 'USEQ': set(bools(`equal(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'USNE': set(bools(`notEqual(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'USGE': set(bools(`greaterThanEqual(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'USLT': set(bools(`lessThan(${uints(src[0])}, ${uints(src[1])})`)); break;
        case 'FSEQ': set(bools(`equal(${a()}, ${b()})`)); break;
        case 'FSNE': set(bools(`notEqual(${a()}, ${b()})`)); break;
        case 'FSGE': set(bools(`greaterThanEqual(${a()}, ${b()})`)); break;
        case 'FSLT': set(bools(`lessThan(${a()}, ${b()})`)); break;
        case 'IDIV': set(fromInt(`xx_idiv(${ints(src[0])}, ${ints(src[1])})`)); this.idiv = true; break;
        case 'UDIV': set(fromUint(`xx_udiv(${uints(src[0])}, ${uints(src[1])})`)); this.udiv = true; break;
        case 'UMOD': set(fromUint(`xx_umod(${uints(src[0])}, ${uints(src[1])})`)); this.udiv = true; break;
        case 'MOD': set(fromInt(`xx_imod(${ints(src[0])}, ${ints(src[1])})`)); this.idiv = true; break;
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

  // Declarations every stage has: registers, constants, immediates, samplers, helpers.
  header() {
    const sh = this.sh;
    const p = this.p;
    const out = [];
    if (sh.consts > 0) out.push(`uniform vec4 ${p}_c[${sh.consts}];`);
    if (sh.imms.length > 0) {
      const imms = [];
      for (let i = 0; i < sh.imms.length; i++) imms.push(`vec4(${(sh.imms[i] ?? [0, 0, 0, 0]).map(floatLiteral).join(', ')})`);
      out.push(`const vec4 ${p}_imm[${sh.imms.length}] = vec4[${sh.imms.length}](${imms.join(', ')});`);
    }
    for (const [index, type] of this.samplerTypes) out.push(`uniform highp ${type} ${p}_s${index};`);
    for (const [index] of this.samplerTypes) {
      const swz = this.key.swizzles?.[index];
      if (!swz || swz === '0123') continue;
      const comps = swz.split('').map((d) => (Number(d) < 4 ? `v.${SWIZZLE[Number(d)]}` : SWIZZLE[Number(d)]));
      out.push(`vec4 ${p}_tex${index}(vec4 v) { return vec4(${comps.join(', ')}); }`);
    }
    if (this.idiv) {
      out.push('ivec4 xx_idiv(ivec4 a, ivec4 b) { return mix(a / mix(b, ivec4(1), equal(b, ivec4(0))), ivec4(-1), equal(b, ivec4(0))); }');
      out.push('ivec4 xx_imod(ivec4 a, ivec4 b) { ivec4 d = mix(b, ivec4(1), equal(b, ivec4(0))); return a - d * (a / d); }');
    }
    if (this.udiv) {
      out.push('uvec4 xx_udiv(uvec4 a, uvec4 b) { return mix(a / max(b, uvec4(1u)), uvec4(0xffffffffu), equal(b, uvec4(0u))); }');
      out.push('uvec4 xx_umod(uvec4 a, uvec4 b) { return mix(a % max(b, uvec4(1u)), uvec4(0xffffffffu), equal(b, uvec4(0u))); }');
    }
    const locals = [];
    for (let i = 0; i < sh.temps; i++) if (!sh.tempArray[i]) locals.push(`t${i}`);
    if (locals.length) out.push(`vec4 ${locals.join(', ')};`);
    for (const [id, a] of sh.arrays) out.push(`vec4 t_a${id}[${a.last - a.first + 1}];`);
    for (let i = 0; i < sh.addrs; i++) out.push(`ivec4 ${p}_a${i};`);
    out.push(`vec4 ${p}_tc;`);
    for (const i of sh.outputs.keys()) out.push(`vec4 o${i} = vec4(0.0, 0.0, 0.0, 1.0);`);
    return out;
  }
}

function varyingName(sem) {
  return `v_${sem.name}${sem.index}`;
}

// What links: the vertex shader's outputs that the fragment shader reads (by semantic).
const VARYINGS = new Set(['GENERIC', 'TEXCOORD', 'COLOR', 'BCOLOR', 'FOG', 'CLIPVERTEX', 'PCOORD']);

function qualifier(input, key) {
  let q = 'smooth';
  if (input.interp === 'CONSTANT' || (input.interp === 'COLOR' && key.flatshade)) q = 'flat';
  if (input.location === 'CENTROID' && q !== 'flat') q = `centroid ${q === 'smooth' ? '' : q}`.trim();
  return q;
}

// The GLSL pair for the vertex shader `vs` and fragment shader `fs` (parseTgsi), the draw's `key`:
// { swizzles: { vs: [..], fs: [..] } (per sampler: four digits, 0-3 x-w, 4 zero, 5 one),
// alphaFunc (0-7, 7 or undefined: none), cbufs (colour buffers), flatshade }. Returns { vs, fs,
// samplers: { vs: [indexes], fs: [indexes] }, inputs: [vertex shader input indexes], uniforms }.
export function linkTgsi(vs, fs, key = {}) {
  if (vs.processor !== 'vs' || fs.processor !== 'fs') fail('not a vertex and a fragment shader');
  // The fragment shader's inputs that the vertex shader writes; the rest read as (0, 0, 0, 1).
  const vsOut = new Map();
  for (const [i, o] of vs.outputs) if (VARYINGS.has(o.name)) vsOut.set(varyingName(o), i);
  const linked = new Map();
  for (const [i, input] of fs.inputs) {
    if (!VARYINGS.has(input.name)) continue;
    const name = varyingName(input);
    if (vsOut.has(name)) linked.set(name, qualifier(input, key));
  }

  const vw = new Writer(vs, 'vs', {
    input: (i) => {
      if (!vs.inputs.has(i)) fail(`IN[${i}] not declared`);
      return `vs_in${i}`;
    },
    sv: (name) => {
      switch (name) {
        case 'VERTEXID':
        case 'VERTEXID_NOBASE': return 'vec4(intBitsToFloat(gl_VertexID))';
        case 'INSTANCEID': return 'vec4(intBitsToFloat(gl_InstanceID))';
        case 'BASEVERTEX':
        case 'BASEINSTANCE':
        case 'DRAWID': return 'vec4(0.0)';
        default: fail(`unsupported system value ${name}`);
      }
    },
  }, { swizzles: key.swizzles?.vs });
  vw.body();
  const vsLines = ['#version 300 es', 'precision highp float;', 'precision highp int;', 'uniform vec4 vs_adj;'];
  for (const i of vs.inputs.keys()) vsLines.push(`layout(location = ${i}) in vec4 vs_in${i};`);
  for (const [name, q] of linked) vsLines.push(`${q} out vec4 ${name};`);
  vsLines.push(...vw.header(), 'void body() {', ...vw.lines, '}', 'void main() {', '  body();');
  let position = null;
  let psize = null;
  for (const [i, o] of vs.outputs) {
    if (o.name === 'POSITION') position = i;
    else if (o.name === 'PSIZE') psize = i;
    else if (linked.has(varyingName(o))) vsLines.push(`  ${varyingName(o)} = o${i};`);
  }
  // vs_adj: y flip (the viewport's, GL's is always up), half-z clip, point size (without PSIZE).
  if (position !== null) {
    vsLines.push(`  gl_Position = vec4(o${position}.x, o${position}.y * vs_adj.x, vs_adj.y != 0.0 ? 2.0 * o${position}.z - o${position}.w : o${position}.z, o${position}.w);`);
  } else {
    vsLines.push('  gl_Position = vec4(0.0, 0.0, 0.0, 1.0);');
  }
  vsLines.push(psize !== null ? `  gl_PointSize = o${psize}.x;` : '  gl_PointSize = vs_adj.z;', '}');

  const fw = new Writer(fs, 'fs', {
    input: (i) => {
      const input = fs.inputs.get(i) ?? fail(`IN[${i}] not declared`);
      switch (input.name) {
        case 'POSITION': return 'fs_pos';
        case 'FACE': return 'vec4(gl_FrontFacing ? 1.0 : -1.0, 0.0, 0.0, 1.0)';
        case 'PCOORD': return 'vec4(gl_PointCoord, 0.0, 1.0)';
        default: {
          const name = varyingName(input);
          return linked.has(name) ? name : 'vec4(0.0, 0.0, 0.0, 1.0)';
        }
      }
    },
    sv: (name) => {
      switch (name) {
        case 'POSITION': return 'fs_pos';
        case 'FACE': return 'vec4(gl_FrontFacing ? 1.0 : -1.0, 0.0, 0.0, 1.0)';
        case 'SAMPLEID': return 'vec4(0.0)';
        case 'SAMPLEPOS': return 'vec4(0.5, 0.5, 0.0, 0.0)';
        case 'SAMPLEMASK': return 'vec4(intBitsToFloat(1))';
        case 'HELPER_INVOCATION': return 'vec4(0.0)';
        default: fail(`unsupported system value ${name}`);
      }
    },
  }, { swizzles: key.swizzles?.fs });
  fw.body();
  const center = fs.props.FS_COORD_PIXEL_CENTER === 'INTEGER' ? 0.5 : 0.0;
  const fsLines = ['#version 300 es', 'precision highp float;', 'precision highp int;',
    'precision highp sampler2D;', 'precision highp sampler3D;', 'precision highp samplerCube;',
    'precision highp sampler2DArray;', 'precision highp sampler2DShadow;', 'precision highp samplerCubeShadow;',
    'precision highp sampler2DArrayShadow;',
    // fs_adj: gl_FragCoord.y to the shader's convention (y * x + y), the alpha test's reference.
    'uniform vec4 fs_adj;'];
  for (const [name, q] of linked) fsLines.push(`${q} in vec4 ${name};`);
  let colours = 0;
  const outputs = [];
  let depth = null;
  for (const [i, o] of fs.outputs) {
    if (o.name === 'COLOR') {
      outputs.push([o.index, i]);
      colours = Math.max(colours, o.index + 1);
    } else if (o.name === 'POSITION') {
      depth = i;
    }
  }
  const allCbufs = fs.props.FS_COLOR0_WRITES_ALL_CBUFS === '1';
  const cbufs = Math.max(1, Math.min(key.cbufs ?? 1, 8));
  const nOut = allCbufs ? cbufs : colours;
  for (let i = 0; i < nOut; i++) fsLines.push(`layout(location = ${i}) out vec4 fs_out${i};`);
  fsLines.push('vec4 fs_pos;', ...fw.header(), 'void body() {', ...fw.lines, '}', 'void main() {');
  fsLines.push(`  fs_pos = vec4(gl_FragCoord.x - ${center.toFixed(1)}, gl_FragCoord.y * fs_adj.x + fs_adj.y, gl_FragCoord.z, gl_FragCoord.w);`);
  fsLines.push('  body();');
  const colour0 = outputs.find(([index]) => index === 0)?.[1];
  // The alpha test (GLES has none): on colour 0.
  const ALPHA = ['false', '<', '==', '<=', '>', '!=', '>=', 'true'];
  if (key.alphaFunc !== undefined && key.alphaFunc !== 7 && colour0 !== undefined) {
    const f = key.alphaFunc;
    if (f === 0) fsLines.push('  discard;');
    else fsLines.push(`  if (!(o${colour0}.w ${ALPHA[f]} fs_adj.z)) discard;`);
  }
  if (allCbufs && colour0 !== undefined) {
    for (let i = 0; i < nOut; i++) fsLines.push(`  fs_out${i} = o${colour0};`);
  } else {
    for (const [index, i] of outputs) if (index < nOut) fsLines.push(`  fs_out${index} = o${i};`);
  }
  if (depth !== null) fsLines.push(`  gl_FragDepth = o${depth}.z;`);
  fsLines.push('}');

  return {
    vs: vsLines.join('\n'),
    fs: fsLines.join('\n'),
    samplers: { vs: [...vw.samplerTypes.keys()], fs: [...fw.samplerTypes.keys()] },
    inputs: [...vs.inputs.keys()],
    consts: { vs: vs.consts, fs: fs.consts },
  };
}

export { TgsiError };
