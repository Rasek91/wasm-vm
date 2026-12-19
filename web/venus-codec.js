// The venus protocol's wire format (Mesa's Vulkan driver for virtio-gpu): decodes the commands
// in a command stream and encodes their replies, by the schema build/venus-schema.mjs generates
// (venus-schema.js; its format is described there). Used by venus.js.
//
// Everything is little-endian and 4-byte aligned: 32-bit scalars, 64-bit ones (sizes, handles:
// an object id the guest picked), arrays and pointers as an 8-byte count and then the elements,
// strings and opaque bytes padded to 4. A struct with an sType has it first, then its pNext
// chain: for each struct in it a count of 1, its sType, the rest of the chain, then its fields;
// a count of 0 ends it. Commands are their type and flags (32 bits each) and then the arguments.
//
// The stream is the guest's: every count is checked against what is left of it, and a struct or
// command the schema doesn't have can't be skipped (its size is unknown), so it fails the
// stream (VenusError), as virglrenderer's decoder does.
//
// Values: 32-bit scalars as numbers, 64-bit ones as numbers too (exact below 2^53; ~0, as
// VK_WHOLE_SIZE, becomes 2^64), handles as numbers (ids above 2^53 fail). A decoded struct is an
// object with its fields and `next`: the structs of its pNext chain ({ $: name, ...fields }).

import { C, S } from './venus-schema.js';

export class VenusError extends Error {}
const fail = (m) => {
  throw new VenusError(m);
};

export const WHOLE_SIZE = 2 ** 64;
const MAX_ELEMENTS = 1 << 20; // per array: more than any real command has
const MAX_DEPTH = 32; // pNext chains and nested structs

// Commands by type, and their names.
export const COMMANDS = new Map();
export const NAMES = new Map();
for (const [name, c] of Object.entries(C)) {
  COMMANDS.set(c.id, { name, ...c });
  NAMES.set(name, c.id);
}

// The smallest encoding of an element (for checking a count against the bytes left).
function minSize(e) {
  switch (e[0]) {
    case 'u8':
      return 1;
    case 'u16':
      return 2;
    case 'u64': case 'i64': case 'f64': case 'sz': case 'h': case 'cs':
      return 8;
    case 'o':
      return 0;
    default:
      return 4;
  }
}

export class Decoder {
  constructor(bytes) {
    this.bytes = bytes;
    this.dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    this.at = 0;
    this.end = bytes.byteLength;
    this.depth = 0;
  }

  left() {
    return this.end - this.at;
  }

  need(n) {
    if (n > this.end - this.at) fail('the command stream ends inside a command');
  }

  u32() {
    this.need(4);
    const v = this.dv.getUint32(this.at, true);
    this.at += 4;
    return v;
  }

  i32() {
    this.need(4);
    const v = this.dv.getInt32(this.at, true);
    this.at += 4;
    return v;
  }

  f32() {
    this.need(4);
    const v = this.dv.getFloat32(this.at, true);
    this.at += 4;
    return v;
  }

  u64() {
    this.need(8);
    const lo = this.dv.getUint32(this.at, true);
    const hi = this.dv.getUint32(this.at + 4, true);
    this.at += 8;
    return hi * 2 ** 32 + lo;
  }

  f64() {
    this.need(8);
    const v = this.dv.getFloat64(this.at, true);
    this.at += 8;
    return v;
  }

  peek64() {
    this.need(8);
    return this.dv.getUint32(this.at + 4, true) * 2 ** 32 + this.dv.getUint32(this.at, true);
  }

  handle() {
    const v = this.u64();
    if (v > Number.MAX_SAFE_INTEGER) fail('an object id out of range');
    return v;
  }

  // n bytes (padded to 4), as a copy.
  bytesOf(n) {
    const padded = (n + 3) & ~3;
    this.need(padded);
    const out = this.bytes.slice(this.at, this.at + n);
    this.at += padded;
    return out;
  }

  string(n) {
    const b = this.bytesOf(n);
    const z = b.indexOf(0);
    return new TextDecoder().decode(z < 0 ? b : b.subarray(0, z));
  }

  scalar(kind) {
    switch (kind) {
      case 'u32':
        return this.u32();
      case 'i32':
        return this.i32();
      case 'f32':
        return this.f32();
      case 'u64': case 'i64': case 'sz':
        return this.u64();
      case 'f64':
        return this.f64();
      case 'h':
        return this.handle();
      default:
        return fail(`no scalar ${kind}`);
    }
  }

  // An array of scalars of `kind`, n of them (bytes padded to 4).
  scalars(kind, n) {
    if (kind === 'u8') return this.bytesOf(n);
    if (kind === 'u16') {
      const b = this.bytesOf(2 * n);
      return Array.from({ length: n }, (_, i) => b[2 * i] | (b[2 * i + 1] << 8));
    }
    this.need(n * minSize([kind]));
    const out = new Array(n);
    for (let i = 0; i < n; i++) out[i] = this.scalar(kind);
    return out;
  }

  // The element of an array or pointer.
  element(e, owner) {
    switch (e[0]) {
      case 's':
        return this.struct(e[1]);
      case 'ps':
        return this.partial(e[1]);
      case 'u':
        return this.union(e[1]);
      case 'cs':
        return this.string(this.count(this.u64(), 1));
      case 'o':
        return null;
      default:
        return this.scalar(e[0], owner);
    }
  }

  count(n, size) {
    if (n > MAX_ELEMENTS || n * size > this.end - this.at) fail('an array larger than the command stream');
    return n;
  }

  // The expected element count of an array: [field, divisor, mode] (build/venus-schema.mjs).
  expected(spec, obj) {
    const [field, div, mode] = spec;
    if (field === null) return null;
    let v;
    if (typeof field === 'number') v = field;
    else if (mode === 3) {
      const [a, b] = field.split('.');
      v = obj[a]?.[b] ?? 0;
    } else v = obj[field] ?? 0;
    if (div === -32) return Math.ceil(v / 32);
    return div > 1 ? Math.floor(v / div) : v;
  }

  fields(list, obj) {
    for (const f of list) {
      const [kind, name] = f;
      switch (kind) {
        case 's':
          obj[name] = this.struct(f[2]);
          break;
        case 'ps':
          obj[name] = this.partial(f[2]);
          break;
        case 'u':
          obj[name] = this.union(f[2]);
          break;
        case 'p': {
          const present = this.u64();
          if (present) obj[name] = this.element(f[2], obj);
          else if (f[3]) fail(`${name} may not be null`);
          else obj[name] = null;
          break;
        }
        case 'o': {
          const present = this.u64();
          if (f[2] === 'null') {
            if (present) fail(`${name} must be null`);
            obj[name] = null;
          } else {
            if (!present && f[2]) fail(`${name} may not be null`);
            obj[name] = present ? {} : null;
          }
          break;
        }
        case 'a': {
          const spec = f[2];
          const e = f[3];
          if (this.peek64() === 0) {
            this.u64();
            obj[name] = null;
            break;
          }
          const n = this.u64();
          const want = this.expected(spec, obj);
          if (spec[2] !== 1 && want !== null && n !== want) fail(`${name}: ${n} elements, not ${want}`);
          this.count(n, minSize(e));
          if (e[0] === 'o') obj[name] = new Array(n).fill(null);
          else if (e.length === 1 && e[0] !== 'cs') obj[name] = this.scalars(e[0], n);
          else {
            const out = new Array(n);
            for (let i = 0; i < n; i++) out[i] = this.element(e, obj);
            obj[name] = out;
          }
          break;
        }
        case 'F': {
          const n = this.u64();
          if (n !== f[2]) fail(`${name}: ${n} elements, not ${f[2]}`);
          const e = f[3];
          if (e.length === 1) obj[name] = this.scalars(e[0], n);
          else {
            const out = new Array(n);
            for (let i = 0; i < n; i++) out[i] = this.element(e, obj);
            obj[name] = out;
          }
          break;
        }
        case 'str': {
          if (this.peek64() === 0) {
            this.u64();
            obj[name] = null;
            break;
          }
          obj[name] = this.string(this.count(this.u64(), 1));
          break;
        }
        case 'blob': {
          if (this.peek64() === 0) {
            this.u64();
            obj[name] = null;
            break;
          }
          const n = this.u64();
          const want = this.expected(f[2], obj);
          if (f[2][2] !== 1 && want !== null && n !== want) fail(`${name}: ${n} bytes, not ${want}`);
          if (f[3] === 'out') {
            if (n > 1 << 28) fail(`${name}: too large`);
            obj[name] = { size: n };
          } else obj[name] = this.bytesOf(this.count(n, 1));
          break;
        }
        default:
          obj[name] = this.scalar(kind);
      }
    }
    return obj;
  }

  enter() {
    if (++this.depth > MAX_DEPTH) fail('structs nested too deep');
  }

  // A struct (its sType checked) with its pNext chain.
  struct(name) {
    const s = S[name] ?? fail(`no struct ${name}`);
    this.enter();
    const obj = {};
    if (s.t !== undefined) {
      const t = this.i32();
      if (t !== s.t) fail(`${name}: sType ${t}`);
      obj.next = this.chain(s.n, false);
    }
    this.fields(s.f ?? [], obj);
    this.depth--;
    return obj;
  }

  // An out struct as the guest sends it: its sType, its pNext chain (what it wants filled) and
  // the fields it gives (mostly none).
  partial(name) {
    const s = S[name] ?? fail(`no struct ${name}`);
    this.enter();
    const obj = {};
    if (s.t !== undefined) {
      const t = this.i32();
      if (t !== s.t) fail(`${name}: sType ${t}`);
      obj.next = this.chain(s.pn, true);
    }
    this.fields(s.p ?? [], obj);
    this.depth--;
    return obj;
  }

  chain(map, partial) {
    const out = [];
    const walk = () => {
      if (!this.u64()) return;
      const t = this.i32();
      const child = map?.[t] ?? fail(`a pNext struct ${t} the renderer doesn't know`);
      this.enter();
      const obj = { $: child };
      walk();
      const cs = S[child];
      this.fields((partial ? cs.p : cs.f) ?? [], obj);
      out.unshift(obj);
      this.depth--;
    };
    walk();
    return out;
  }

  union(name) {
    const tag = this.u32();
    if (name === 'VkClearValue') {
      if (tag === 0) return { color: this.union('VkClearColorValue') };
      if (tag === 1) return { depth: this.f32(), stencil: this.u32() };
      return fail(`VkClearValue tag ${tag}`);
    }
    if (name === 'VkClearColorValue') {
      if (tag > 2) fail(`VkClearColorValue tag ${tag}`);
      if (this.u64() !== 4) fail('VkClearColorValue: not 4 elements');
      return { kind: tag, v: this.scalars(['f32', 'i32', 'u32'][tag], 4) };
    }
    return fail(`no union ${name}`);
  }

  // The next command: { type, flags, name, args } (args decoded by the schema).
  command() {
    const type = this.u32();
    const flags = this.u32();
    const c = COMMANDS.get(type) ?? fail(`command ${type} isn't supported`);
    this.depth = 0;
    const args = this.fields(c.a, {});
    return { type, flags, name: c.name, args, schema: c };
  }
}

// Writes replies into `bytes` (a reply stream's room), from `at`; fails past `end`.
export class Encoder {
  constructor(bytes, at = 0, end = bytes.byteLength) {
    this.bytes = bytes;
    this.dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    this.at = at;
    this.end = end;
    this.depth = 0;
  }

  need(n) {
    if (n > this.end - this.at) fail('the reply stream is full');
  }

  u32(v) {
    this.need(4);
    this.dv.setUint32(this.at, v >>> 0, true);
    this.at += 4;
  }

  i32(v) {
    this.need(4);
    this.dv.setInt32(this.at, v | 0, true);
    this.at += 4;
  }

  f32(v) {
    this.need(4);
    this.dv.setFloat32(this.at, v, true);
    this.at += 4;
  }

  u64(v) {
    this.need(8);
    v = Math.max(0, Number(v) || 0);
    const hi = Math.min(0xffffffff, Math.floor(v / 2 ** 32));
    const lo = hi === 0xffffffff && v >= 2 ** 64 - 1 ? 0xffffffff : v % 2 ** 32;
    this.dv.setUint32(this.at, lo >>> 0, true);
    this.dv.setUint32(this.at + 4, hi >>> 0, true);
    this.at += 8;
  }

  f64(v) {
    this.need(8);
    this.dv.setFloat64(this.at, v, true);
    this.at += 8;
  }

  raw(b, n = b.length) {
    const padded = (n + 3) & ~3;
    this.need(padded);
    this.bytes.fill(0, this.at, this.at + padded);
    this.bytes.set(b.subarray ? b.subarray(0, Math.min(n, b.length)) : b.slice(0, n), this.at);
    this.at += padded;
  }

  scalar(kind, v) {
    switch (kind) {
      case 'u32':
        return this.u32(v ?? 0);
      case 'i32':
        return this.i32(v ?? 0);
      case 'f32':
        return this.f32(v ?? 0);
      case 'u64': case 'i64': case 'sz': case 'h':
        return this.u64(v ?? 0);
      case 'f64':
        return this.f64(v ?? 0);
      default:
        return fail(`no scalar ${kind}`);
    }
  }

  element(e, v) {
    switch (e[0]) {
      case 's': case 'ps':
        return this.struct(e[1], v ?? {});
      case 'u8': case 'u16':
        return fail('bytes outside an array');
      default:
        return this.scalar(e[0], v);
    }
  }

  // An array's elements: bytes for u8 (a string, or bytes), else one by one.
  elements(e, v, n) {
    if (e[0] === 'u8') {
      const b = typeof v === 'string' ? new TextEncoder().encode(v) : (v ?? new Uint8Array(0));
      const out = new Uint8Array(n);
      out.set(b.subarray(0, Math.min(b.length, typeof v === 'string' ? n - 1 : n)));
      this.raw(out, n);
      return;
    }
    for (let i = 0; i < n; i++) this.element(e, v?.[i]);
  }

  count(spec, obj) {
    const [field, div, mode] = spec;
    if (typeof field === 'number') return field;
    if (mode === 3) {
      const [a, b] = field.split('.');
      return obj[a]?.[b] ?? 0;
    }
    const v = obj[field] ?? 0;
    return div > 1 ? Math.floor(v / div) : v;
  }

  fields(list, obj) {
    for (const f of list) {
      const [kind, name] = f;
      const v = obj[name];
      switch (kind) {
        case 's': case 'ps':
          this.struct(f[2], v ?? {});
          break;
        case 'p':
          if (v === null || v === undefined) this.u64(0);
          else {
            this.u64(1);
            this.element(f[2], v);
          }
          break;
        case 'a':
          if (v === null || v === undefined) this.u64(0);
          else {
            const n = this.count(f[2], obj);
            this.u64(n);
            this.elements(f[3], v, n);
          }
          break;
        case 'F':
          this.u64(f[2]);
          this.elements(f[3], v, f[2]);
          break;
        case 'str':
          if (v === null || v === undefined) this.u64(0);
          else {
            const b = new TextEncoder().encode(v);
            this.u64(b.length + 1);
            const z = new Uint8Array(b.length + 1);
            z.set(b);
            this.raw(z);
          }
          break;
        case 'blob':
          if (v === null || v === undefined) this.u64(0);
          else {
            const n = this.count(f[2], obj);
            this.u64(n);
            this.raw(v, n);
          }
          break;
        default:
          this.scalar(kind, v);
      }
    }
  }

  struct(name, obj) {
    const s = S[name] ?? fail(`no struct ${name}`);
    if (++this.depth > MAX_DEPTH) fail('structs nested too deep');
    if (s.t !== undefined) {
      this.i32(s.t);
      this.chain(s.en ?? {}, obj.next ?? [], 0);
    }
    this.fields(s.e ?? s.f ?? [], obj);
    this.depth--;
  }

  chain(map, list, i) {
    const types = new Map(Object.entries(map).map(([t, n]) => [n, Number(t)]));
    for (; i < list.length; i++) {
      const t = types.get(list[i].$);
      if (t === undefined) continue;
      this.u64(1);
      this.i32(t);
      this.chain(map, list, i + 1);
      this.fields(S[list[i].$].e ?? [], list[i]);
      return;
    }
    this.u64(0);
  }

  // The reply of a command (decoded by Decoder.command, its out values filled in).
  reply(cmd) {
    this.u32(cmd.type);
    this.fields(cmd.schema.r ?? [], cmd.args);
  }
}

// Encodes a command (for tests: what Mesa would send). `args` as Decoder.command gives them.
export function encodeCommand(name, args, flags = 0) {
  const c = C[name] ?? fail(`no command ${name}`);
  const room = new Uint8Array(1 << 16);
  const e = new Encoder(room);
  e.u32(c.id);
  e.u32(flags);
  const enc = new ArgEncoder(e);
  enc.fields(c.a, args);
  return room.slice(0, e.at);
}

// Encodes arguments the way the guest does (in structs with their fields, partial out structs).
class ArgEncoder {
  constructor(e) {
    this.e = e;
  }

  fields(list, obj) {
    const e = this.e;
    for (const f of list) {
      const [kind, name] = f;
      const v = obj[name];
      switch (kind) {
        case 's':
          this.struct(f[2], v ?? {}, false);
          break;
        case 'ps':
          this.struct(f[2], v ?? {}, true);
          break;
        case 'u':
          this.union(f[2], v);
          break;
        case 'p':
          if (v === null || v === undefined) e.u64(0);
          else {
            e.u64(1);
            this.element(f[2], v);
          }
          break;
        case 'o':
          e.u64(v === null || v === undefined ? 0 : 1);
          break;
        case 'a':
          if (v === null || v === undefined || v.length === 0) e.u64(0);
          else {
            e.u64(v.length);
            if (f[3][0] === 'o') break;
            if (f[3][0] === 'u8') e.raw(v);
            else for (const x of v) this.element(f[3], x);
          }
          break;
        case 'F':
          e.u64(f[2]);
          if (f[3][0] === 'u8') e.raw(v ?? new Uint8Array(f[2]), f[2]);
          else for (let i = 0; i < f[2]; i++) this.element(f[3], v?.[i]);
          break;
        case 'str':
          if (v === null || v === undefined) e.u64(0);
          else {
            const b = new TextEncoder().encode(v);
            e.u64(b.length + 1);
            const z = new Uint8Array(b.length + 1);
            z.set(b);
            e.raw(z);
          }
          break;
        case 'blob':
          if (v === null || v === undefined) e.u64(0);
          else if (f[3] === 'out') e.u64(v.size);
          else {
            e.u64(v.length);
            e.raw(v);
          }
          break;
        default:
          e.scalar(kind, v);
      }
    }
  }

  element(el, v) {
    if (el[0] === 's') return this.struct(el[1], v ?? {}, false);
    if (el[0] === 'ps') return this.struct(el[1], v ?? {}, true);
    if (el[0] === 'u') return this.union(el[1], v);
    if (el[0] === 'cs') {
      const b = new TextEncoder().encode(v ?? '');
      this.e.u64(b.length + 1);
      const z = new Uint8Array(b.length + 1);
      z.set(b);
      return this.e.raw(z);
    }
    return this.e.scalar(el[0], v);
  }

  struct(name, obj, partial) {
    const s = S[name] ?? fail(`no struct ${name}`);
    const e = this.e;
    if (s.t !== undefined) {
      e.i32(s.t);
      const map = (partial ? s.pn : s.n) ?? {};
      const types = new Map(Object.entries(map).map(([t, n]) => [n, Number(t)]));
      const list = (obj.next ?? []).filter((c) => types.has(c.$));
      const walk = (i) => {
        if (i >= list.length) return e.u64(0);
        e.u64(1);
        e.i32(types.get(list[i].$));
        walk(i + 1);
        this.fields((partial ? S[list[i].$].p : S[list[i].$].f) ?? [], list[i]);
      };
      walk(0);
    }
    this.fields((partial ? s.p : s.f) ?? [], obj);
  }

  union(name, v) {
    const e = this.e;
    if (name === 'VkClearValue') {
      if (v?.color) {
        e.u32(0);
        this.union('VkClearColorValue', v.color);
      } else {
        e.u32(1);
        e.f32(v?.depth ?? 0);
        e.u32(v?.stencil ?? 0);
      }
      return;
    }
    e.u32(v?.kind ?? 0);
    e.u64(4);
    for (let i = 0; i < 4; i++) e.scalar(['f32', 'i32', 'u32'][v?.kind ?? 0], v?.v?.[i] ?? 0);
  }
}
