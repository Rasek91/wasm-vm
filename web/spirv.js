// SPIR-V (what Vulkan's shaders are) to WGSL (what WebGPU's are), for gpu=venus (venus.js): the
// subset GLSL shaders compiled by glslang use for drawing. Vertex and fragment shaders; their
// inputs and outputs by location, gl_Position, gl_VertexIndex, gl_InstanceIndex, gl_FragCoord,
// gl_FrontFacing, gl_FragDepth; uniform and storage buffers, push constants, textures and samplers
// (combined or separate); 32-bit scalars, vectors, matrices, arrays and structs; functions; if,
// loops and switch (structured, as SPIR-V's rules require), GLSL.std.450's functions.
//
// Not supported (translate throws SpirvError): compute, geometry and tessellation shaders, 16 and
// 64-bit types, arrays of textures, storage images, input attachments, row-major matrices or
// matrix strides WGSL can't lay out, atomics, subgroups, gl_ClipDistance (ignored), gl_PointSize
// (ignored: points are 1 pixel).
//
// How it maps (venus.js binds by this): descriptor set s, binding b becomes @group(s); a buffer or
// texture is @binding(2b), a sampler (of a combined image sampler, or a separate one) @binding(2b + 1).
// Push constants are a read-only storage buffer at @group(0) @binding(999). Vulkan's y points down
// in clip space, WebGPU's up: the vertex shader's gl_Position.y is negated (the pipeline swaps its
// front face to match).
//
// Every SSA value becomes a function variable (assigned where SPIR-V computes it), so the values a
// structured construct computes are visible after it, and OpPhi is assignments on the edges.
//
// The shader is the guest's: every count and id is checked, nesting is limited, and anything this
// doesn't understand is an error, never a guess.

export class SpirvError extends Error {}
const fail = (m) => {
  throw new SpirvError(m);
};

const MAX_WORDS = 1 << 20;
const MAX_IDS = 1 << 20;
const MAX_NESTING = 64;
const MAX_OUTPUT = 4 << 20;

// Storage classes.
const SC = { uniformConstant: 0, input: 1, uniform: 2, output: 3, workgroup: 4, private: 6, function: 7, pushConstant: 9,
  storageBuffer: 12 };
// Decorations.
const DEC = { specId: 1, block: 2, bufferBlock: 3, rowMajor: 4, colMajor: 5, arrayStride: 6, matrixStride: 7, builtIn: 11,
  noPerspective: 13, flat: 14, centroid: 16, nonWritable: 24, location: 30, component: 31, binding: 33, descriptorSet: 34,
  offset: 35 };
// Built-ins.
const BI = { position: 0, pointSize: 1, clipDistance: 3, cullDistance: 4, fragCoord: 15, pointCoord: 16, frontFacing: 17,
  sampleId: 18, fragDepth: 22, vertexIndex: 42, instanceIndex: 43, helper: 23 };

// GLSL.std.450: number -> [WGSL function, how its operands are typed: 'f' as they are, 's'/'u' as
// signed/unsigned integers of the result's shape].
const GLSL = {
  1: ['round'], 2: ['round'], 3: ['trunc'], 4: ['abs'], 5: ['abs', 's'], 6: ['sign'], 7: ['sign', 's'], 8: ['floor'], 9: ['ceil'],
  10: ['fract'], 11: ['radians'], 12: ['degrees'], 13: ['sin'], 14: ['cos'], 15: ['tan'], 16: ['asin'], 17: ['acos'], 18: ['atan'],
  19: ['sinh'], 20: ['cosh'], 21: ['tanh'], 22: ['asinh'], 23: ['acosh'], 24: ['atanh'], 25: ['atan2'], 26: ['pow'], 27: ['exp'],
  28: ['log'], 29: ['exp2'], 30: ['log2'], 31: ['sqrt'], 32: ['inverseSqrt'], 33: ['determinant'], 37: ['min'], 38: ['min', 'u'],
  39: ['min', 's'], 40: ['max'], 41: ['max', 'u'], 42: ['max', 's'], 43: ['clamp'], 44: ['clamp', 'u'], 45: ['clamp', 's'],
  46: ['mix'], 48: ['step'], 49: ['smoothstep'], 50: ['fma'], 53: ['ldexp'], 54: ['pack4x8snorm'], 55: ['pack4x8unorm'],
  56: ['pack2x16snorm'], 57: ['pack2x16unorm'], 58: ['pack2x16float'], 60: ['unpack2x16snorm'], 61: ['unpack2x16unorm'],
  62: ['unpack2x16float'], 63: ['unpack4x8snorm'], 64: ['unpack4x8unorm'], 66: ['length'], 67: ['distance'], 68: ['cross'],
  69: ['normalize'], 70: ['faceForward'], 71: ['reflect'], 72: ['refract'], 73: ['firstTrailingBit'], 74: ['firstLeadingBit', 's'],
  75: ['firstLeadingBit', 'u'], 79: ['min'], 80: ['max'], 81: ['clamp'],
};

// Binary operators: opcode -> [operator, how operands are typed ('r' the result's type, 's'/'u'
// signed/unsigned of the operands' shape, 'f' as they are)].
const BINARY = {
  128: ['+', 'r'], 129: ['+', 'f'], 130: ['-', 'r'], 131: ['-', 'f'], 132: ['*', 'r'], 133: ['*', 'f'], 134: ['/', 'r'],
  135: ['/', 'r'], 136: ['/', 'f'], 137: ['%', 'r'], 138: ['%', 'r'], 140: ['%', 'f'], 142: ['*', 'f'], 143: ['*', 'f'],
  144: ['*', 'f'], 145: ['*', 'f'], 146: ['*', 'f'], 164: ['==', 'f'], 165: ['!=', 'f'], 166: ['|', 'f'], 167: ['&', 'f'],
  170: ['==', 'u'], 171: ['!=', 'u'], 172: ['>', 'u'], 173: ['>', 's'], 174: ['>=', 'u'], 175: ['>=', 's'], 176: ['<', 'u'],
  177: ['<', 's'], 178: ['<=', 'u'], 179: ['<=', 's'], 180: ['==', 'f'], 181: ['==', 'f'], 182: ['!=', 'f'], 183: ['!=', 'f'],
  184: ['<', 'f'], 185: ['<', 'f'], 186: ['>', 'f'], 187: ['>', 'f'], 188: ['<=', 'f'], 189: ['<=', 'f'], 190: ['>=', 'f'],
  191: ['>=', 'f'], 197: ['|', 'r'], 198: ['^', 'r'], 199: ['&', 'r'],
};
const DERIVATIVES = { 207: 'dpdx', 208: 'dpdy', 209: 'fwidth', 210: 'dpdxFine', 211: 'dpdyFine', 212: 'fwidthFine',
  213: 'dpdxCoarse', 214: 'dpdyCoarse', 215: 'fwidthCoarse' };

function f32Literal(bits) {
  const v = new Float32Array(new Uint32Array([bits]).buffer)[0];
  if (!Number.isFinite(v)) return `bitcast<f32>(${bits >>> 0}u)`;
  let s = String(v);
  if (!/[.e]/.test(s)) s += '.0';
  if (Object.is(v, -0)) s = '-0.0';
  return s.startsWith('-') ? `(${s}f)` : `${s}f`;
}
function intLiteral(v, signed) {
  if (!signed) return `${v >>> 0}u`;
  v |= 0;
  if (v === -2147483648) return 'i32(-2147483648)';
  return v < 0 ? `(${v}i)` : `${v}i`;
}

class Module {
  constructor(code, spec) {
    this.spec = spec;
    if (!(code instanceof Uint32Array)) fail('the code must be words');
    if (code.length < 5 || code.length > MAX_WORDS) fail('a shader of a bad size');
    if (code[0] !== 0x07230203) fail('not SPIR-V (or not little-endian)');
    this.bound = code[3];
    if (this.bound > MAX_IDS) fail('too many ids');
    this.code = code;
    this.dec = new Map(); // id -> { decoration: value }
    this.member = new Map(); // id -> [{ decoration: value }]
    this.types = new Map();
    this.consts = new Map(); // id -> { type, expr, value? }
    this.globals = new Map(); // id -> { type (pointer), sc, init }
    this.functions = new Map();
    this.entries = [];
    this.glsl = 0;
    this.values = new Map(); // id -> type id (every SSA value and pointer)
    this.parse();
  }

  parse() {
    const w = this.code;
    let i = 5;
    let fn = null;
    let block = null;
    while (i < w.length) {
      const n = w[i] >>> 16;
      const op = w[i] & 0xffff;
      if (n === 0 || i + n > w.length) fail('an instruction past the end');
      const a = w.subarray(i + 1, i + n);
      i += n;
      if (fn) {
        this.inFunction(fn, op, a, (b) => {
          block = b;
        }, () => block);
        if (op === 56) fn = null;
        continue;
      }
      switch (op) {
        case 54: {
          this.id(a[1]);
          fn = { id: a[1], type: a[3], params: [], blocks: new Map(), order: [], vars: [] };
          this.functions.set(a[1], fn);
          break;
        }
        case 71: {
          const d = this.decorations(a[0]);
          d[a[1]] = a.length > 2 ? a[2] : true;
          break;
        }
        case 72: {
          if (a[1] > 4096) fail('a member out of range');
          if (!this.member.has(a[0])) this.member.set(a[0], []);
          const list = this.member.get(a[0]);
          list[a[1]] ??= {};
          list[a[1]][a[2]] = a.length > 3 ? a[3] : true;
          break;
        }
        case 11: {
          const name = this.string(a, 1);
          if (name !== 'GLSL.std.450') fail(`extended instructions ${name}`);
          this.glsl = a[0];
          break;
        }
        case 15:
          this.entries.push({ model: a[0], fn: a[1], name: this.string(a, 2), iface: [] });
          this.entries.at(-1).iface = [...a.subarray(2 + ((this.string(a, 2).length + 4) >> 2))];
          break;
        case 17: {
          // Matrix, Shader, dynamic indexing, ClipDistance, CullDistance (both ignored), cube
          // arrays, sample rate shading, 1D images, image queries, derivative control.
          if (![0, 1, 28, 29, 30, 32, 33, 34, 35, 43, 44, 45, 49, 50, 51].includes(a[0])) fail(`capability ${a[0]}`);
          break;
        }
        case 1: case 3: case 4: case 5: case 6: case 7: case 8: case 10: case 14: case 16: case 317: case 330: case 331: case 332:
          break;
        case 19: case 20: case 21: case 22: case 23: case 24: case 25: case 26: case 27: case 28: case 29: case 30: case 32: case 33:
          this.type(op, a);
          break;
        case 41: case 42: case 43: case 44: case 46: case 48: case 49: case 50: case 51: case 52:
          this.constant(op, a);
          break;
        case 59: {
          this.id(a[1]);
          const t = this.types.get(a[0]) ?? fail('a variable of no type');
          if (t.kind !== 'ptr') fail('a variable that isn\'t a pointer');
          this.globals.set(a[1], { type: a[0], sc: a[2], init: a.length > 3 ? a[3] : 0 });
          this.values.set(a[1], a[0]);
          break;
        }
        case 2: // OpUndef
          this.id(a[1]);
          this.consts.set(a[1], { type: a[0], expr: null });
          break;
        default:
          fail(`instruction ${op} outside a function`);
      }
    }
    if (fn) fail('a function without its end');
  }

  string(a, at) {
    const bytes = new Uint8Array(a.buffer, a.byteOffset + at * 4, (a.length - at) * 4);
    const z = bytes.indexOf(0);
    if (z < 0) fail('a string without its end');
    return new TextDecoder().decode(bytes.subarray(0, z));
  }

  id(id) {
    if (id === 0 || id >= this.bound) fail(`id ${id} out of range`);
    if (this.values.has(id) || this.types.has(id) || this.consts.has(id)) fail(`id ${id} defined twice`);
  }

  decorations(id) {
    if (!this.dec.has(id)) this.dec.set(id, {});
    return this.dec.get(id);
  }

  type(op, a) {
    const id = a[0];
    this.id(id);
    const t = (id2) => this.types.get(id2) ?? fail(`no type ${id2}`);
    let ty;
    switch (op) {
      case 19: ty = { kind: 'void' }; break;
      case 20: ty = { kind: 'bool' }; break;
      case 21:
        if (a[1] !== 32) fail(`${a[1]}-bit integers`);
        ty = { kind: a[2] ? 'i32' : 'u32' };
        break;
      case 22:
        if (a[1] !== 32) fail(`${a[1]}-bit floats`);
        ty = { kind: 'f32' };
        break;
      case 23: {
        const e = t(a[1]);
        if (!['bool', 'i32', 'u32', 'f32'].includes(e.kind) || a[2] < 2 || a[2] > 4) fail('a bad vector');
        ty = { kind: 'vec', elem: a[1], n: a[2] };
        break;
      }
      case 24: {
        const c = t(a[1]);
        if (c.kind !== 'vec' || t(c.elem).kind !== 'f32' || a[2] < 2 || a[2] > 4) fail('a bad matrix');
        ty = { kind: 'mat', col: a[1], cols: a[2], rows: c.n };
        break;
      }
      case 25: {
        const s = t(a[1]);
        if (!['f32', 'i32', 'u32'].includes(s.kind)) fail('an image of a bad type');
        if (a[6] !== 1) fail('storage images');
        if (a[5]) fail('multisampled images');
        if (a[2] > 3) fail(`image dimension ${a[2]}`);
        ty = { kind: 'image', sampled: s.kind, dim: a[2], depth: a[3] === 1, arrayed: !!a[4] };
        break;
      }
      case 26: ty = { kind: 'sampler' }; break;
      case 27:
        if (t(a[1]).kind !== 'image') fail('a sampled image of no image');
        ty = { kind: 'sampledImage', image: a[1] };
        break;
      case 28: {
        t(a[1]);
        const len = this.consts.get(a[2]);
        if (len?.value === undefined || len.value < 1 || len.value > 65536) fail('an array of a bad length');
        ty = { kind: 'array', elem: a[1], len: len.value };
        break;
      }
      case 29:
        t(a[1]);
        ty = { kind: 'array', elem: a[1], len: 0 };
        break;
      case 30:
        for (const m of a.subarray(1)) t(m);
        if (a.length - 1 > 256) fail('a struct with too many members');
        ty = { kind: 'struct', members: [...a.subarray(1)] };
        break;
      case 32:
        ty = { kind: 'ptr', sc: a[1], to: a[2] };
        break;
      case 33:
        ty = { kind: 'fn', ret: a[1], params: [...a.subarray(2)] };
        break;
      default:
        fail(`type ${op}`);
    }
    this.types.set(id, ty);
  }

  constant(op, a) {
    const [type, id] = a;
    this.id(id);
    const t = this.types.get(type) ?? fail('a constant of no type');
    const specId = this.dec.get(id)?.[DEC.specId];
    const spec = specId !== undefined && this.spec?.has(specId) ? this.spec.get(specId) : undefined;
    let c;
    switch (op) {
      case 41: case 42: case 48: case 49: {
        if (t.kind !== 'bool') fail('a boolean constant of another type');
        let v = op === 41 || op === 48;
        if (op >= 48 && spec !== undefined) v = spec !== 0;
        c = { expr: String(v) };
        break;
      }
      case 43: case 50: {
        if (a.length !== 3) fail('a constant of a bad width');
        let bits = a[2];
        if (op === 50 && spec !== undefined) bits = spec;
        if (t.kind === 'f32') c = { expr: f32Literal(bits) };
        else if (t.kind === 'i32') c = { expr: intLiteral(bits, true), value: bits | 0 };
        else if (t.kind === 'u32') c = { expr: intLiteral(bits, false), value: bits >>> 0 };
        else fail('a constant of a bad type');
        break;
      }
      case 44: case 51: {
        const parts = [...a.subarray(2)].map((p) => this.constExpr(p));
        c = { expr: `${this.wgsl(type)}(${parts.join(', ')})` };
        break;
      }
      case 46:
        c = { expr: `${this.wgsl(type)}()` };
        break;
      case 52: {
        const inner = a[2];
        const fake = { op: inner, type, id, args: [...a.subarray(3)] };
        c = { expr: this.pureExpr(fake, (x) => this.constExpr(x)) ?? fail(`spec constant op ${inner}`) };
        break;
      }
      default:
        fail(`constant ${op}`);
    }
    c.type = type;
    this.consts.set(id, c);
    this.values.set(id, type);
  }

  constExpr(id) {
    const c = this.consts.get(id) ?? fail(`no constant ${id}`);
    return c.expr ?? `${this.wgsl(c.type)}()`;
  }

  inFunction(fn, op, a, setBlock, getBlock) {
    const block = getBlock();
    switch (op) {
      case 55:
        this.id(a[1]);
        fn.params.push({ id: a[1], type: a[0] });
        this.values.set(a[1], a[0]);
        return;
      case 248: {
        this.id(a[0]);
        if (fn.blocks.has(a[0])) fail('a block twice');
        const b = { label: a[0], insts: [], phis: [], merge: null, term: null };
        fn.blocks.set(a[0], b);
        fn.order.push(a[0]);
        this.values.set(a[0], 0);
        setBlock(b);
        return;
      }
      case 56:
        if (block && !block.term) fail('a block without its end');
        return;
      case 8: case 317: case 1:
        return;
      default:
    }
    if (!block || block.term) fail(`instruction ${op} outside a block`);
    const inst = { op, args: [...a] };
    switch (op) {
      case 59: {
        this.id(a[1]);
        if (a[2] !== SC.function) fail('a function variable of another storage class');
        fn.vars.push({ id: a[1], type: a[0], init: a.length > 3 ? a[3] : 0 });
        this.values.set(a[1], a[0]);
        return;
      }
      case 245: {
        this.id(a[1]);
        const pairs = [];
        for (let k = 2; k + 1 < a.length; k += 2) pairs.push([a[k], a[k + 1]]);
        block.phis.push({ id: a[1], type: a[0], pairs });
        this.values.set(a[1], a[0]);
        return;
      }
      case 246:
        block.merge = { kind: 'loop', merge: a[0], cont: a[1] };
        return;
      case 247:
        block.merge = { kind: 'selection', merge: a[0] };
        return;
      case 249: case 250: case 251: case 252: case 253: case 254: case 255: case 4416: case 5380:
        if (op === 5380) {
          block.insts.push({ op: 252, args: [] });
          return;
        }
        block.term = inst;
        return;
      default:
    }
    // A result: [type, id, ...] for the ops that have them.
    if (hasResult(op)) {
      this.id(a[1]);
      inst.type = a[0];
      inst.id = a[1];
      inst.args = [...a.subarray(2)];
      this.values.set(a[1], a[0]);
    }
    block.insts.push(inst);
  }

  // Types.

  t(id) {
    return this.types.get(id) ?? fail(`no type ${id}`);
  }

  wgsl(id) {
    const t = this.t(id);
    switch (t.kind) {
      case 'void': return '';
      case 'bool': case 'i32': case 'u32': case 'f32': return t.kind;
      case 'vec': return `vec${t.n}<${this.wgsl(t.elem)}>`;
      case 'mat': return `mat${t.cols}x${t.rows}<f32>`;
      case 'array': {
        const e = this.wrapped(id) ? `W${id}` : this.wgsl(t.elem);
        return t.len ? `array<${e}, ${t.len}>` : `array<${e}>`;
      }
      case 'struct': return `S${id}`;
      case 'image': return imageType(t);
      case 'sampler': return 'sampler';
      default: return fail(`a value of type ${t.kind}`);
    }
  }

  // The size and alignment WGSL gives a type.
  layout(id) {
    const t = this.t(id);
    switch (t.kind) {
      case 'bool': case 'i32': case 'u32': case 'f32': return { size: 4, align: 4 };
      case 'vec': return { size: 4 * t.n, align: t.n === 2 ? 8 : 16 };
      case 'mat': {
        const c = this.layout(t.col);
        return { size: t.cols * align(c.size, c.align), align: c.align, stride: align(c.size, c.align) };
      }
      case 'array': {
        const e = this.layout(t.elem);
        const stride = this.arrayStride(id);
        return { size: Math.max(1, t.len) * stride, align: e.align, stride };
      }
      case 'struct': return this.structLayout(id);
      default: return fail(`the layout of ${t.kind}`);
    }
  }

  arrayStride(id) {
    const t = this.t(id);
    const e = this.layout(t.elem);
    const natural = align(e.size, e.align);
    const want = this.dec.get(id)?.[DEC.arrayStride];
    if (want === undefined || want === natural) return natural;
    if (want > e.size && want % e.align === 0) return want;
    return fail(`an array stride of ${want} (WGSL's is ${natural})`);
  }

  wrapped(id) {
    const t = this.t(id);
    const want = this.dec.get(id)?.[DEC.arrayStride];
    if (want === undefined) return false;
    const e = this.layout(t.elem);
    return want !== align(e.size, e.align);
  }

  // A struct's members' offsets (the decorated ones), with the @size each needs to get there.
  structLayout(id) {
    const t = this.t(id);
    if (t.cache) return t.cache;
    const decs = this.member.get(id) ?? [];
    let at = 0;
    let maxAlign = 4;
    const sizes = [];
    const offsets = [];
    t.members.forEach((m, k) => {
      const l = this.layout(m);
      const d = decs[k] ?? {};
      if (d[DEC.rowMajor]) fail('row-major matrices');
      if (d[DEC.matrixStride] !== undefined && d[DEC.matrixStride] !== this.matStride(m)) fail(`a matrix stride of ${d[DEC.matrixStride]}`);
      const natural = align(at, l.align);
      let off = natural;
      const want = d[DEC.offset];
      if (want !== undefined && k > 0) {
        if (want < natural) fail(`member ${k} at ${want}, before WGSL can place it (${natural})`);
        if (want % l.align) fail(`member ${k} at ${want}, not aligned for WGSL`);
        sizes[k - 1] = want - offsets[k - 1];
        off = want;
      } else if (want !== undefined && want !== 0) fail('a first member not at 0');
      offsets[k] = off;
      sizes[k] = l.size;
      at = off + l.size;
      maxAlign = Math.max(maxAlign, l.align);
    });
    t.cache = { size: align(at, maxAlign), align: maxAlign, sizes, offsets };
    return t.cache;
  }

  matStride(id) {
    const t = this.t(id);
    if (t.kind === 'mat') return this.layout(id).stride;
    if (t.kind === 'array') return this.matStride(t.elem);
    return undefined;
  }

  // The declarations of the structs (and array element wrappers) a shader uses.
  structs() {
    const out = [];
    for (const [id, t] of this.types) {
      if (t.kind === 'array' && this.wrapped(id)) {
        out.push(`struct W${id} { @size(${this.arrayStride(id)}) v: ${this.wgsl(t.elem)} }`);
      }
    }
    for (const [id, t] of this.types) {
      if (t.kind !== 'struct') continue;
      const l = this.structLayout(id);
      const members = t.members.map((m, k) => {
        const natural = this.layout(m).size;
        const size = l.sizes[k] !== natural ? `@size(${l.sizes[k]}) ` : '';
        return `${size}m${k}: ${this.wgsl(m)}`;
      });
      out.push(`struct S${id} { ${members.join(', ')} }`);
    }
    return out;
  }

  // The scalar kind of a type ('f32', 'i32', 'u32', 'bool') and its components.
  scalar(id) {
    const t = this.t(id);
    if (t.kind === 'vec') return this.t(t.elem).kind;
    return t.kind;
  }

  width(id) {
    const t = this.t(id);
    return t.kind === 'vec' ? t.n : 1;
  }

  // The type `kind` of the shape of type `id` (as WGSL).
  shaped(id, kind) {
    const n = this.width(id);
    return n === 1 ? kind : `vec${n}<${kind}>`;
  }

  typeOf(id) {
    const t = this.values.get(id);
    if (t === undefined) fail(`no value ${id}`);
    return t;
  }

  // An expression of a pure operation (also for spec constants), or null.
  pureExpr(inst, v) {
    const { op, type, args } = inst;
    const rt = () => this.wgsl(type);
    const as = (id, kind) => {
      const ty = this.typeOf(id);
      const s = this.scalar(ty);
      if (s === kind) return v(id);
      return `bitcast<${this.shaped(ty, kind)}>(${v(id)})`;
    };
    const asType = (id, want) => {
      const ty = this.typeOf(id);
      if (this.wgsl(ty) === this.wgsl(want)) return v(id);
      return `bitcast<${this.wgsl(want)}>(${v(id)})`;
    };
    if (BINARY[op]) {
      const [o, mode] = BINARY[op];
      let x;
      let y;
      if (mode === 'r') {
        x = asType(args[0], type);
        y = asType(args[1], type);
      } else if (mode === 's' || mode === 'u') {
        const k = mode === 's' ? 'i32' : 'u32';
        x = as(args[0], k);
        y = as(args[1], k);
      } else {
        x = v(args[0]);
        y = v(args[1]);
      }
      if ((op === 180 || op === 182 || (op >= 184 && op <= 191 && op % 2 === 0)) || op === 181 || op === 183) {
        // Ordered and unordered compares: WGSL's are ordered (unordered ones differ only with NaN).
      }
      return `(${x} ${o} ${y})`;
    }
    switch (op) {
      case 126: return `(-${asType(args[0], type)})`;
      case 127: return `(-${v(args[0])})`;
      case 139: {
        // SMod: the sign of the divisor.
        const a = asType(args[0], type);
        const b = asType(args[1], type);
        const r = `(${a} % ${b})`;
        const z = `${rt()}()`;
        return `select(${r}, ${r} + ${b}, (${r} != ${z}) & ((${r} < ${z}) != (${b} < ${z})))`;
      }
      case 141: {
        const a = v(args[0]);
        const b = v(args[1]);
        return `(${a} - ${b} * floor(${a} / ${b}))`;
      }
      case 147: {
        const t = this.t(type);
        const cols = Array.from({ length: t.cols }, (_, i) => `${v(args[0])} * ${v(args[1])}[${i}]`);
        return `${rt()}(${cols.join(', ')})`;
      }
      case 148: return `dot(${v(args[0])}, ${v(args[1])})`;
      case 84: return `transpose(${v(args[0])})`;
      case 154: return `any(${v(args[0])})`;
      case 155: return `all(${v(args[0])})`;
      case 156: case 157: {
        const ty = this.typeOf(args[0]);
        const u = this.shaped(ty, 'u32');
        const bits = `(bitcast<${u}>(${v(args[0])}) & ${u}(0x7fffffffu))`;
        return op === 156 ? `(${bits} > ${u}(0x7f800000u))` : `(${bits} == ${u}(0x7f800000u))`;
      }
      case 168: return `(!${v(args[0])})`;
      case 169: {
        const t = this.t(type);
        if (!['vec', 'bool', 'i32', 'u32', 'f32'].includes(t.kind)) fail('a select of composites');
        return `select(${v(args[2])}, ${v(args[1])}, ${v(args[0])})`;
      }
      case 194: return `bitcast<${rt()}>(${as(args[0], 'u32')} >> ${as(args[1], 'u32')})`;
      case 195: return `bitcast<${rt()}>(${as(args[0], 'i32')} >> ${as(args[1], 'u32')})`;
      case 196: return `(${asType(args[0], type)} << ${as(args[1], 'u32')})`;
      case 200: return `(~${asType(args[0], type)})`;
      case 201: return `insertBits(${asType(args[0], type)}, ${asType(args[1], type)}, ${as(args[2], 'u32')}, ${as(args[3], 'u32')})`;
      case 202: return `bitcast<${rt()}>(extractBits(${as(args[0], 'i32')}, ${as(args[1], 'u32')}, ${as(args[2], 'u32')}))`;
      case 203: return `bitcast<${rt()}>(extractBits(${as(args[0], 'u32')}, ${as(args[1], 'u32')}, ${as(args[2], 'u32')}))`;
      case 204: return `reverseBits(${asType(args[0], type)})`;
      case 205: return `bitcast<${rt()}>(countOneBits(${v(args[0])}))`;
      case 109: case 110: case 115: return `${rt()}(${v(args[0])})`;
      case 111: return `${rt()}(${as(args[0], 'i32')})`;
      case 112: return `${rt()}(${as(args[0], 'u32')})`;
      case 113: case 114: return asType(args[0], type);
      case 124: return asType(args[0], type);
      case 83: return v(args[0]);
      case 79: {
        const a = args[0];
        const b = args[1];
        const na = this.width(this.typeOf(a));
        const comps = args.slice(2);
        const swz = 'xyzw';
        if (comps.every((c) => c < na)) return `${v(a)}.${comps.map((c) => swz[c]).join('')}`;
        if (comps.every((c) => c >= na && c !== 0xffffffff)) return `${v(b)}.${comps.map((c) => swz[c - na]).join('')}`;
        const parts = comps.map((c) => (c === 0xffffffff ? `${this.wgsl(this.t(type).elem)}()` : c < na ? `${v(a)}[${c}]` : `${v(b)}[${c - na}]`));
        return `${rt()}(${parts.join(', ')})`;
      }
      case 80: {
        const t = this.t(type);
        if (t.kind === 'mat' || t.kind === 'array' || t.kind === 'struct') {
          if (t.kind === 'array' && this.wrapped(type)) return `${rt()}(${args.map((x) => `W${type}(${v(x)})`).join(', ')})`;
          return `${rt()}(${args.map(v).join(', ')})`;
        }
        return `${rt()}(${args.map(v).join(', ')})`;
      }
      case 81: {
        let e = v(args[0]);
        let ty = this.typeOf(args[0]);
        for (const k of args.slice(1)) {
          const t = this.t(ty);
          if (t.kind === 'struct') {
            if (k >= t.members.length) fail('a member out of range');
            e = `${e}.m${k}`;
            ty = t.members[k];
          } else if (t.kind === 'array') {
            if (t.len && k >= t.len) fail('an element out of range');
            e = `${e}[${k}]${this.wrapped(ty) ? '.v' : ''}`;
            ty = t.elem;
          } else if (t.kind === 'mat') {
            if (k >= t.cols) fail('a column out of range');
            e = `${e}[${k}]`;
            ty = t.col;
          } else if (t.kind === 'vec') {
            if (k >= t.n) fail('a component out of range');
            e = `${e}[${k}]`;
            ty = t.elem;
          } else fail('an extract from a scalar');
        }
        return e;
      }
      default:
    }
    if (DERIVATIVES[op]) return `${DERIVATIVES[op]}(${v(args[0])})`;
    return null;
  }
}

function hasResult(op) {
  // Instructions inside functions without a result id.
  return ![62, 63, 252, 253, 254, 255, 249, 250, 251, 246, 247, 4416].includes(op);
}

function align(v, n) {
  return Math.ceil(v / n) * n;
}

function imageType(t) {
  const dim = ['1d', '2d', '3d', 'cube'][t.dim];
  if (t.depth) {
    if (t.dim === 0 || t.dim === 2) fail('a depth image of that dimension');
    return `texture_depth_${dim}${t.arrayed ? '_array' : ''}`;
  }
  if (t.arrayed && (t.dim === 0 || t.dim === 2)) fail('an array of that dimension');
  return `texture_${dim}${t.arrayed ? '_array' : ''}<${t.sampled}>`;
}

// Writes a module's WGSL.
class Writer {
  constructor(m, stage, entryName) {
    this.m = m;
    this.stage = stage;
    const model = stage === 'vertex' ? 0 : stage === 'fragment' ? 4 : fail(`a ${stage} shader`);
    this.entry = m.entries.find((e) => e.model === model && e.name === entryName) ?? fail(`no ${stage} entry point ${entryName}`);
    this.lines = [];
    this.size = 0;
    this.bindings = [];
    this.inputs = new Set();
    this.outputs = new Set();
    this.aliases = new Map(); // id -> { tex, smp } of opaque values
    this.refs = new Map(); // id -> a reference expression (variables, access chains, pointer params)
  }

  line(s) {
    this.size += s.length + 1;
    if (this.size > MAX_OUTPUT) fail('the translated shader is too large');
    this.lines.push(`${'  '.repeat(this.indent ?? 0)}${s}`);
  }

  write() {
    const m = this.m;
    this.line('diagnostic(off, derivative_uniformity);');
    for (const s of m.structs()) this.line(s);
    this.globals();
    // Functions the entry point reaches.
    const reached = new Set();
    const visit = (id, depth) => {
      if (reached.has(id)) return;
      if (depth > MAX_NESTING) fail('calls nested too deep');
      const fn = m.functions.get(id) ?? fail(`no function ${id}`);
      reached.add(id);
      for (const b of fn.blocks.values()) for (const i of b.insts) if (i.op === 57) visit(i.args[0], depth + 1);
    };
    visit(this.entry.fn, 0);
    for (const id of [...reached].reverse()) this.fn(m.functions.get(id));
    this.wrapper();
    return this.lines.join('\n');
  }

  // Module-scope variables: inputs and outputs (private, copied by the entry point), resources.
  globals() {
    const m = this.m;
    this.io = { inputs: [], outputs: [] };
    for (const [id, g] of m.globals) {
      const pt = m.t(g.type);
      const ty = pt.to;
      const d = m.dec.get(id) ?? {};
      const t = m.t(ty);
      switch (g.sc) {
        case SC.input:
        case SC.output: {
          const io = g.sc === SC.input ? this.io.inputs : this.io.outputs;
          this.line(`var<private> v${id}: ${m.wgsl(ty)};`);
          this.refs.set(id, `v${id}`);
          if (d[DEC.builtIn] !== undefined) io.push({ id, builtin: d[DEC.builtIn], type: ty });
          else if (t.kind === 'struct' && (m.member.get(ty) ?? []).some((x) => x?.[DEC.builtIn] !== undefined)) {
            const decs = m.member.get(ty);
            t.members.forEach((mt, k) => {
              if (decs[k]?.[DEC.builtIn] !== undefined) io.push({ id, member: k, builtin: decs[k][DEC.builtIn], type: mt });
            });
          } else {
            if (d[DEC.location] === undefined) fail(`an ${g.sc === SC.input ? 'input' : 'output'} without a location`);
            if (d[DEC.component]) fail('components of locations');
            if (!['f32', 'i32', 'u32', 'vec'].includes(t.kind)) fail('an input or output that isn\'t a scalar or vector');
            io.push({ id, location: d[DEC.location], type: ty, flat: !!d[DEC.flat], linear: !!d[DEC.noPerspective], centroid: !!d[DEC.centroid] });
          }
          break;
        }
        case SC.private:
          this.line(`var<private> v${id}: ${m.wgsl(ty)}${g.init ? ` = ${m.constExpr(g.init)}` : ''};`);
          this.refs.set(id, `v${id}`);
          break;
        case SC.uniformConstant: {
          const set = d[DEC.descriptorSet] ?? 0;
          const b = d[DEC.binding] ?? 0;
          this.check(set, b);
          if (t.kind === 'sampledImage') {
            const img = m.t(t.image);
            this.line(`@group(${set}) @binding(${2 * b}) var u${id}: ${imageType(img)};`);
            this.line(`@group(${set}) @binding(${2 * b + 1}) var u${id}s: ${img.depth ? 'sampler_comparison' : 'sampler'};`);
            this.bindings.push({ group: set, binding: 2 * b, vkBinding: b, kind: 'texture' }, { group: set, binding: 2 * b + 1, vkBinding: b, kind: 'sampler' });
            this.aliases.set(id, { tex: `u${id}`, smp: `u${id}s`, image: t.image });
          } else if (t.kind === 'image') {
            this.line(`@group(${set}) @binding(${2 * b}) var u${id}: ${imageType(t)};`);
            this.bindings.push({ group: set, binding: 2 * b, vkBinding: b, kind: 'texture' });
            this.aliases.set(id, { tex: `u${id}`, image: ty });
          } else if (t.kind === 'sampler') {
            this.line(`@group(${set}) @binding(${2 * b + 1}) var u${id}: sampler;`);
            this.bindings.push({ group: set, binding: 2 * b + 1, vkBinding: b, kind: 'sampler' });
            this.aliases.set(id, { smp: `u${id}` });
          } else fail(`a uniform constant of ${t.kind} (arrays of textures?)`);
          break;
        }
        case SC.uniform:
        case SC.storageBuffer:
        case SC.pushConstant: {
          if (t.kind !== 'struct') fail('a buffer that isn\'t a block');
          const storage = g.sc === SC.storageBuffer || m.dec.get(ty)?.[DEC.bufferBlock];
          if (g.sc === SC.pushConstant) {
            this.line(`@group(0) @binding(999) var<storage, read> u${id}: ${m.wgsl(ty)};`);
            this.bindings.push({ group: 0, binding: 999, push: true, kind: 'buffer' });
          } else {
            const set = d[DEC.descriptorSet] ?? 0;
            const b = d[DEC.binding] ?? 0;
            this.check(set, b);
            const readOnly = this.stage === 'vertex' || d[DEC.nonWritable] || (m.member.get(ty) ?? []).every((x) => x?.[DEC.nonWritable]);
            const space = storage ? `storage, ${readOnly ? 'read' : 'read_write'}` : 'uniform';
            this.line(`@group(${set}) @binding(${2 * b}) var<${space}> u${id}: ${m.wgsl(ty)};`);
            this.bindings.push({ group: set, binding: 2 * b, vkBinding: b, kind: 'buffer' });
          }
          this.refs.set(id, `u${id}`);
          break;
        }
        default:
          fail(`a variable in storage class ${g.sc}`);
      }
    }
  }

  check(set, b) {
    if (set > 3 || b > 498) fail(`descriptor set ${set}, binding ${b}: out of range`);
  }

  // The entry point: its inputs into the private variables, the shader's main, its outputs out.
  wrapper() {
    const m = this.m;
    const params = [];
    const copies = [];
    const vertex = this.stage === 'vertex';
    const builtinIn = { [BI.vertexIndex]: ['vertex_index', 'u32'], [BI.instanceIndex]: ['instance_index', 'u32'],
      [BI.fragCoord]: ['position', 'vec4<f32>'], [BI.frontFacing]: ['front_facing', 'bool'], [BI.sampleId]: ['sample_index', 'u32'] };
    const seen = new Set();
    for (const io of this.io.inputs) {
      const target = io.member !== undefined ? `v${io.id}.m${io.member}` : `v${io.id}`;
      const ty = m.wgsl(io.type);
      if (io.builtin !== undefined) {
        const b = builtinIn[io.builtin];
        if (!b) {
          copies.push(`${target} = ${ty}();`);
          continue;
        }
        if (!seen.has(b[0])) params.push(`@builtin(${b[0]}) b_${b[0]}: ${b[1]}`);
        seen.add(b[0]);
        copies.push(`${target} = ${b[1] === ty ? `b_${b[0]}` : `bitcast<${ty}>(b_${b[0]})`};`);
      } else {
        if (vertex) this.inputs.add(io.location);
        params.push(`@location(${io.location}) ${this.interpolation(io, !vertex)}i${io.location}: ${ty}`);
        copies.push(`${target} = i${io.location};`);
      }
    }
    const members = [];
    const outs = [];
    let position = null;
    for (const io of this.io.outputs) {
      const src = io.member !== undefined ? `v${io.id}.m${io.member}` : `v${io.id}`;
      const ty = m.wgsl(io.type);
      if (io.builtin !== undefined) {
        if (io.builtin === BI.position && vertex) position = src;
        else if (io.builtin === BI.fragDepth && !vertex) {
          members.push(`@builtin(frag_depth) depth: f32`);
          outs.push(`o.depth = ${src};`);
        }
        continue;
      }
      if (this.outputs.has(io.location)) fail(`location ${io.location} twice`);
      this.outputs.add(io.location);
      members.push(`@location(${io.location}) ${this.interpolation(io, vertex)}o${io.location}: ${ty}`);
      outs.push(`o.o${io.location} = ${src};`);
    }
    if (vertex) {
      members.unshift('@builtin(position) position: vec4<f32>');
      outs.unshift(`o.position = ${position ?? 'vec4<f32>()'};`, 'o.position.y = -o.position.y;');
    }
    if (members.length) this.line(`struct Out { ${members.join(', ')} }`);
    this.line(`@${this.stage} fn main(${params.join(', ')})${members.length ? ' -> Out' : ''} {`);
    this.indent = 1;
    for (const c of copies) this.line(c);
    this.line(`f${this.entry.fn}();`);
    if (members.length) {
      this.line('var o: Out;');
      for (const c of outs) this.line(c);
      this.line('return o;');
    }
    this.indent = 0;
    this.line('}');
  }

  interpolation(io, applies) {
    const k = this.m.scalar(io.type);
    if (k === 'i32' || k === 'u32') return '@interpolate(flat) ';
    if (!applies) return '';
    if (io.flat) return '@interpolate(flat) ';
    if (io.linear) return `@interpolate(linear${io.centroid ? ', centroid' : ''}) `;
    if (io.centroid) return '@interpolate(perspective, centroid) ';
    return '';
  }

  // Expressions.

  v(id) {
    const m = this.m;
    if (m.consts.has(id)) return m.constExpr(id);
    if (this.refs.has(id)) return this.refs.get(id);
    if (this.params?.has(id)) return `p${id}`;
    if (m.values.has(id)) return `t${id}`;
    return fail(`no value ${id}`);
  }

  ref(id) {
    return this.refs.get(id) ?? fail(`no pointer ${id}`);
  }

  alias(id) {
    return this.aliases.get(id) ?? fail(`no texture or sampler ${id}`);
  }

  // A function: its variables, one per SSA value, then its blocks, structured.
  fn(fn) {
    const m = this.m;
    const ft = m.t(fn.type);
    const ret = m.t(ft.ret).kind === 'void' ? '' : ` -> ${m.wgsl(ft.ret)}`;
    this.params = new Set();
    const params = fn.params.map((p) => {
      const t = m.t(p.type);
      if (t.kind === 'ptr') {
        if (t.sc !== SC.function && t.sc !== SC.private) fail('a pointer parameter to a resource');
        this.refs.set(p.id, `(*p${p.id})`);
        return `p${p.id}: ptr<${t.sc === SC.function ? 'function' : 'private'}, ${m.wgsl(t.to)}>`;
      }
      if (['image', 'sampler', 'sampledImage'].includes(t.kind)) fail('a texture or sampler parameter');
      this.params.add(p.id);
      return `p${p.id}: ${m.wgsl(p.type)}`;
    });
    this.fnRet = ft.ret;
    this.line(`fn f${fn.id}(${params.join(', ')})${ret} {`);
    this.indent = 1;
    for (const v of fn.vars) {
      this.line(`var v${v.id}: ${m.wgsl(m.t(v.type).to)}${v.init ? ` = ${this.v(v.init)}` : ''};`);
      this.refs.set(v.id, `v${v.id}`);
    }
    // A variable for every SSA value (but pointers and opaque values).
    for (const b of fn.blocks.values()) {
      for (const p of b.phis) this.declare(p.id, p.type);
      for (const i of b.insts) if (i.id !== undefined) this.declare(i.id, i.type);
    }
    this.fnBlocks = fn.blocks;
    this.visited = new Set();
    this.depth = 0;
    if (!fn.order.length) fail('a function without blocks');
    this.emit(fn.order[0], { stop: null, stops: [], loop: null, breakTarget: null, continuing: false });
    this.indent = 0;
    this.line('}');
  }

  declare(id, type) {
    const t = this.m.t(type);
    if (['ptr', 'void', 'image', 'sampler', 'sampledImage'].includes(t.kind)) return;
    this.line(`var t${id}: ${this.m.wgsl(type)};`);
  }

  block(label) {
    return this.fnBlocks.get(label) ?? fail(`no block ${label}`);
  }

  // Emits block `label` and what follows it, until a branch leaves the construct `ctx` describes.
  emit(label, ctx) {
    if (this.visited.has(label)) fail('unstructured control flow (a block reached twice)');
    this.visited.add(label);
    if (++this.depth > MAX_NESTING * 4) fail('control flow nested too deep');
    const b = this.block(label);
    if (b.merge?.kind === 'loop') {
      const { merge, cont } = b.merge;
      this.line('loop {');
      this.indent++;
      const inner = { stop: null, stops: [], loop: { header: label, merge, cont }, breakTarget: merge, continuing: false };
      for (const i of b.insts) this.inst(i);
      if (cont === label) {
        // The header is its own continue target: its branch decides whether to go round.
        this.line('continuing {');
        this.indent++;
        this.term(b, { ...inner, continuing: true });
        this.indent--;
        this.line('}');
      } else {
        this.term(b, inner);
        this.line('continuing {');
        this.indent++;
        this.emit(cont, { ...inner, continuing: true });
        this.indent--;
        this.line('}');
      }
      this.indent--;
      this.line('}');
      this.depth--;
      this.after(merge, ctx);
      return;
    }
    for (const i of b.insts) this.inst(i);
    this.term(b, ctx);
    this.depth--;
  }

  // Where a construct goes on: its merge block, in the enclosing construct.
  after(label, ctx) {
    if (label === ctx.stop) return;
    if (label === ctx.breakTarget) {
      this.line('break;');
      return;
    }
    if (ctx.loop && label === ctx.loop.cont && !ctx.continuing) {
      this.line('continue;');
      return;
    }
    if (ctx.loop && label === ctx.loop.header && ctx.continuing) return;
    if (ctx.stops.includes(label)) fail('a branch out of an enclosing selection');
    if (ctx.loop && label === ctx.loop.merge) fail('a branch out of a loop from a switch');
    this.emit(label, ctx);
  }

  phis(from, to) {
    const b = this.block(to);
    const copies = [];
    for (const p of b.phis) {
      const pair = p.pairs.find((x) => x[1] === from);
      if (!pair) fail(`a phi without a value from block ${from}`);
      copies.push([p.id, this.v(pair[0])]);
    }
    if (copies.length === 1) this.line(`t${copies[0][0]} = ${copies[0][1]};`);
    else if (copies.length > 1) {
      copies.forEach(([id, e], k) => this.line(`let q${to}_${k} = ${e};`));
      copies.forEach(([id], k) => this.line(`t${id} = q${to}_${k};`));
    }
  }

  go(from, to, ctx) {
    this.phis(from, to);
    this.after(to, ctx);
  }

  term(b, ctx) {
    const t = b.term ?? fail('a block without its end');
    const a = t.args;
    const m = this.m;
    switch (t.op) {
      case 249:
        this.go(b.label, a[0], ctx);
        return;
      case 250: {
        const cond = this.v(a[0]);
        if (ctx.continuing && ctx.loop) {
          const { header, merge } = ctx.loop;
          if ((a[1] === header && a[2] === merge) || (a[1] === merge && a[2] === header)) {
            this.phis(b.label, header);
            this.phis(b.label, merge);
            this.line(`break if ${a[1] === merge ? cond : `!(${cond})`};`);
            return;
          }
        }
        if (b.merge?.kind === 'selection') {
          const merge = b.merge.merge;
          const inner = { ...ctx, stop: merge, stops: ctx.stop !== null ? [...ctx.stops, ctx.stop] : ctx.stops };
          this.line(`if (${cond}) {`);
          this.indent++;
          this.go(b.label, a[1], inner);
          this.indent--;
          this.line('} else {');
          this.indent++;
          this.go(b.label, a[2], inner);
          this.indent--;
          this.line('}');
          if (!this.visited.has(merge)) this.after(merge, ctx);
          return;
        }
        this.line(`if (${cond}) {`);
        this.indent++;
        this.go(b.label, a[1], ctx);
        this.indent--;
        this.line('} else {');
        this.indent++;
        this.go(b.label, a[2], ctx);
        this.indent--;
        this.line('}');
        return;
      }
      case 251: {
        if (b.merge?.kind !== 'selection') fail('a switch without its merge');
        const merge = b.merge.merge;
        const selType = m.typeOf(a[0]);
        const k = m.scalar(selType);
        if (k !== 'i32' && k !== 'u32') fail('a switch on a non-integer');
        const targets = new Map();
        for (let i = 2; i + 1 < a.length; i += 2) {
          if (!targets.has(a[i + 1])) targets.set(a[i + 1], []);
          targets.get(a[i + 1]).push(intLiteral(a[i], k === 'i32'));
        }
        const inner = { ...ctx, stop: merge, stops: ctx.stop !== null ? [...ctx.stops, ctx.stop] : ctx.stops, breakTarget: merge, loop: ctx.loop && { ...ctx.loop, merge: -1 } };
        this.line(`switch (${this.v(a[0])}) {`);
        this.indent++;
        const dflt = a[1];
        for (const [target, lits] of targets) {
          if (target === dflt) continue;
          this.line(`case ${lits.join(', ')}: {`);
          this.indent++;
          this.go(b.label, target, inner);
          this.indent--;
          this.line('}');
        }
        this.line(`${targets.has(dflt) ? `case ${targets.get(dflt).join(', ')}, ` : ''}default: {`);
        this.indent++;
        this.go(b.label, dflt, inner);
        this.indent--;
        this.line('}');
        this.indent--;
        this.line('}');
        if (!this.visited.has(merge)) this.after(merge, ctx);
        return;
      }
      case 252: case 4416:
        this.line('discard;');
        this.line(m.t(this.fnRet).kind === 'void' ? 'return;' : `return ${m.wgsl(this.fnRet)}();`);
        return;
      case 253:
        this.line('return;');
        return;
      case 254:
        this.line(`return ${this.v(a[0])};`);
        return;
      case 255:
        if (m.t(this.fnRet).kind !== 'void') this.line(`return ${m.wgsl(this.fnRet)}();`);
        return;
      default:
        fail(`terminator ${t.op}`);
    }
  }

  // An access chain's reference expression.
  chain(base, indexes) {
    const m = this.m;
    let e = this.ref(base);
    let ty = m.t(m.typeOf(base)).to;
    for (const idx of indexes) {
      const t = m.t(ty);
      if (t.kind === 'struct') {
        const c = m.consts.get(idx);
        if (c?.value === undefined || c.value < 0 || c.value >= t.members.length) fail('a struct member out of range');
        e = `${e}.m${c.value}`;
        ty = t.members[c.value];
      } else if (t.kind === 'array') {
        e = `${e}[${this.v(idx)}]${m.wrapped(ty) ? '.v' : ''}`;
        ty = t.elem;
      } else if (t.kind === 'mat') {
        e = `${e}[${this.v(idx)}]`;
        ty = t.col;
      } else if (t.kind === 'vec') {
        e = `${e}[${this.v(idx)}]`;
        ty = t.elem;
      } else fail('an access into a scalar');
    }
    return e;
  }

  inst(i) {
    const m = this.m;
    const a = i.args;
    const set = (e) => this.line(`t${i.id} = ${e};`);
    switch (i.op) {
      case 61: {
        const t = m.t(i.type);
        if (['image', 'sampler', 'sampledImage'].includes(t.kind)) {
          this.aliases.set(i.id, this.alias(a[0]));
          return;
        }
        set(this.ref(a[0]));
        return;
      }
      case 62:
        this.line(`${this.ref(a[0])} = ${this.v(a[1])};`);
        return;
      case 63:
        this.line(`${this.ref(a[0])} = ${this.ref(a[1])};`);
        return;
      case 65: case 66:
        this.refs.set(i.id, this.chain(a[0], a.slice(1)));
        return;
      case 57: {
        const fn = m.functions.get(a[0]) ?? fail(`no function ${a[0]}`);
        const args = a.slice(1).map((x, k) => {
          const pt = m.t(fn.params[k]?.type ?? fail('a call with too many arguments'));
          return pt.kind === 'ptr' ? `&${this.ref(x)}` : this.v(x);
        });
        if (args.length !== fn.params.length) fail('a call with too few arguments');
        const call = `f${a[0]}(${args.join(', ')})`;
        if (m.t(i.type).kind === 'void') this.line(`${call};`);
        else set(call);
        return;
      }
      case 82: {
        // CompositeInsert: object, composite, indexes.
        set(this.v(a[1]));
        let e = `t${i.id}`;
        let ty = i.type;
        for (const k of a.slice(2)) {
          const t = m.t(ty);
          if (t.kind === 'struct') {
            e += `.m${k}`;
            ty = t.members[k] ?? fail('a member out of range');
          } else {
            e += `[${k}]${t.kind === 'array' && m.wrapped(ty) ? '.v' : ''}`;
            ty = t.kind === 'mat' ? t.col : t.elem;
          }
        }
        this.line(`${e} = ${this.v(a[0])};`);
        return;
      }
      case 86:
        this.aliases.set(i.id, { tex: this.alias(a[0]).tex, smp: this.alias(a[1]).smp, image: this.alias(a[0]).image });
        return;
      case 100:
        this.aliases.set(i.id, { tex: this.alias(a[0]).tex, image: this.alias(a[0]).image });
        return;
      case 87: case 88: case 89: case 90: case 91: case 92: case 93: case 94:
        set(this.sample(i));
        return;
      case 95: {
        const al = this.alias(a[0]);
        const img = m.t(al.image);
        const ops = this.imageOperands(a, 2);
        const c = this.v(a[1]);
        const n = img.dim === 0 ? 1 : img.dim === 2 ? 3 : 2;
        const coord = img.arrayed ? `${n === 1 ? `${c}.x` : `${c}.xy`}, ${c}[${n}]` : c;
        const e = `textureLoad(${al.tex}, ${coord}, ${ops.lod ? this.v(ops.lod) : '0'})`;
        set(img.depth ? `vec4<f32>(${e}, 0.0, 0.0, 1.0)` : e);
        return;
      }
      case 103: case 104: {
        const al = this.alias(a[0]);
        const img = m.t(al.image);
        const lod = i.op === 103 ? `, ${this.v(a[1])}` : '';
        let e = `textureDimensions(${al.tex}${lod})`;
        if (img.arrayed) e = `vec${img.dim === 0 ? 2 : 3}<u32>(${e}, textureNumLayers(${al.tex}))`;
        set(`${m.wgsl(i.type)}(${e})`);
        return;
      }
      case 106:
        set(`${m.wgsl(i.type)}(textureNumLevels(${this.alias(a[0]).tex}))`);
        return;
      case 12: {
        if (a[0] !== m.glsl) fail('an unknown extended instruction set');
        const f = GLSL[a[1]] ?? fail(`GLSL.std.450 function ${a[1]}`);
        const ops = a.slice(2).map((x) => {
          if (!f[1]) return this.v(x);
          const ty = m.typeOf(x);
          const want = f[1] === 's' ? 'i32' : 'u32';
          return m.scalar(ty) === want ? this.v(x) : `bitcast<${m.shaped(ty, want)}>(${this.v(x)})`;
        });
        let e = `${f[0]}(${ops.join(', ')})`;
        if (f[1] && m.scalar(i.type) !== (f[1] === 's' ? 'i32' : 'u32')) e = `bitcast<${m.wgsl(i.type)}>(${e})`;
        if ((a[1] === 74 || a[1] === 75 || a[1] === 73) && m.scalar(i.type) !== m.scalar(m.typeOf(a[2]))) e = `bitcast<${m.wgsl(i.type)}>(${e})`;
        set(e);
        return;
      }
      case 252:
        this.line('discard;');
        return;
      default: {
        if (DERIVATIVES[i.op] && this.stage !== 'fragment') fail('derivatives outside a fragment shader');
        const e = m.pureExpr(i, (x) => this.v(x));
        if (e === null) fail(`instruction ${i.op}`);
        set(e);
      }
    }
  }

  // Image operands from a[at]: { bias, lod, grad: [dx, dy], offset }.
  imageOperands(a, at) {
    const out = {};
    if (at >= a.length) return out;
    const mask = a[at];
    let k = at + 1;
    const next = () => (k < a.length ? a[k++] : fail('image operands past the end'));
    if (mask & ~0x9f) fail(`image operands ${mask}`);
    if (mask & 0x1) out.bias = next();
    if (mask & 0x2) out.lod = next();
    if (mask & 0x4) out.grad = [next(), next()];
    if (mask & 0x8) out.offset = next();
    if (mask & 0x10) fail('a non-constant texel offset');
    if (mask & 0x80) next();
    return out;
  }

  sample(i) {
    const m = this.m;
    const a = i.args;
    const al = this.alias(a[0]);
    if (!al.tex || !al.smp) fail('a sample of no sampled image');
    const img = m.t(al.image);
    const proj = i.op >= 91;
    const dref = i.op === 89 || i.op === 90 || i.op === 93 || i.op === 94;
    const explicit = i.op === 88 || i.op === 90 || i.op === 92 || i.op === 94;
    const n = img.dim === 1 ? 2 : img.dim === 0 ? 1 : 3;
    let c = this.v(a[1]);
    if (proj) {
      const cw = m.width(m.typeOf(a[1]));
      const sw = 'xyzw';
      c = `(${c}.${sw.slice(0, n)} / ${c}.${sw[cw - 1]})`;
    }
    const sw = 'xyzw'.slice(0, n);
    let coord = img.arrayed ? `${c}.${sw}, i32(${c}[${n}])` : m.width(m.typeOf(a[1])) === n || proj ? c : `${c}.${sw}`;
    if (n === 1 && !img.arrayed && m.width(m.typeOf(a[1])) > 1 && !proj) coord = `${c}.x`;
    const ops = this.imageOperands(a, dref ? 3 : 2);
    const off = ops.offset ? `, ${this.v(ops.offset)}` : '';
    const vertex = this.stage !== 'fragment';
    if (dref) {
      const ref = this.v(a[2]);
      if (explicit || vertex) return `textureSampleCompareLevel(${al.tex}, ${al.smp}, ${coord}, ${ref}${off})`;
      return `textureSampleCompare(${al.tex}, ${al.smp}, ${coord}, ${ref}${off})`;
    }
    let e;
    if (ops.grad) e = `textureSampleGrad(${al.tex}, ${al.smp}, ${coord}, ${this.v(ops.grad[0])}, ${this.v(ops.grad[1])}${off})`;
    else if (ops.lod !== undefined || explicit || vertex) {
      const lod = ops.lod !== undefined ? this.v(ops.lod) : '0.0';
      e = `textureSampleLevel(${al.tex}, ${al.smp}, ${coord}, ${img.depth ? `i32(${lod})` : lod}${off})`;
    } else if (ops.bias !== undefined) e = `textureSampleBias(${al.tex}, ${al.smp}, ${coord}, ${this.v(ops.bias)}${off})`;
    else e = `textureSample(${al.tex}, ${al.smp}, ${coord}${off})`;
    if (img.depth) e = `vec4<f32>(${e}, 0.0, 0.0, 1.0)`;
    return e;
  }
}

// Translates SPIR-V words to WGSL: { wgsl, entry (the WGSL entry point), inputs (the vertex
// shader's input locations), outputs (its output locations), bindings ([{ group, binding,
// vkBinding, kind: 'buffer' | 'texture' | 'sampler', push }]) }. spec: specialization constants
// (constant id -> its 32 bits).
export function translate(code, { stage, entry = 'main', spec = new Map() } = {}) {
  const words = code instanceof Uint32Array ? code : Uint32Array.from(code);
  const m = new Module(words, spec);
  const w = new Writer(m, stage, entry);
  const wgsl = w.write();
  return { wgsl, entry: 'main', inputs: w.inputs, outputs: w.outputs, bindings: w.bindings };
}
