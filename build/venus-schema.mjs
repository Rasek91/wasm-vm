#!/usr/bin/env node
// Generates web/venus-schema.js: how the venus protocol (Mesa's Vulkan driver for virtio-gpu,
// "venus") lays out the commands web/venus.js takes and the replies it writes, as data that
// web/venus-codec.js reads and writes. The wire format is the one of venus-protocol's renderer
// side: this reads the C headers virglrenderer ships generated from it (as text; nothing in them
// runs), src/venus/venus-protocol/vn_protocol_renderer_*.h, and the Vulkan headers next to them
// for the enum values.
//   node build/venus-schema.mjs <virglrenderer checkout> [<venus-protocol>/xmls/vk.xml] > web/venus-schema.js
// The commands are the list below (COMMANDS); the structs are those they reach, with the pNext
// structs of Vulkan 1.0-1.2 and VK_MESA_venus_protocol only: the capset (gpu.zig venus) has no
// device extensions, so Mesa sends no others (its encoder leaves out the pNext structs of
// extensions the capset's mask doesn't have, and those of Vulkan 1.3+ above its version).
//
// The schema (web/venus-codec.js reads it): S, the structs by name, each { t: sType (absent without one), f:
// fields to decode, p: partial fields (an out struct the guest sends for the reply to fill), e:
// fields to encode, n: the pNext structs it takes, by sType }; C, the commands by name, each {
// id, a: arguments, r: the reply }. A field is [kind, name, ...]:
//   u32 i32 u64 i64 f32 f64 sz: a scalar (sz: size_t, 8 bytes); h: an object handle (8 bytes);
//   s: a struct [s, name, struct]; ps: a partial struct; p: [p, name, field, required] a pointer
//   that may be null (an 8-byte count, 0 or 1, then the field); a: [a, name, count, field] an
//   array (an 8-byte count, then the elements; count: [field, divisor, mode]: mode 0 the count
//   must match, 1 it isn't checked, 2 it's an out count (a pointer)); F: [F, name, n, field] a
//   fixed array (its count is checked); str: a string; blob: [blob, name, count] opaque bytes;
//   u: [u, name, union] a tagged union; o: an out pointer the reply fills (nothing on the wire).
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const root = process.argv[2];
if (!root) {
  console.error('usage: node build/venus-schema.mjs <virglrenderer checkout> [vk.xml]');
  process.exit(2);
}
const dir = join(root, 'src/venus/venus-protocol');
const files = readdirSync(dir).filter((f) => f.startsWith('vn_protocol_renderer') && f.endsWith('.h'));
const text = files.map((f) => readFileSync(join(dir, f), 'utf8')).join('\n');

// The commands web/venus.js carries out (or answers): the venus transport, instance and physical
// device queries, devices, memory, synchronization, resources, pipelines, descriptors, render
// passes, command buffers and the commands recorded into them.
const COMMANDS = `
vkSetReplyCommandStreamMESA vkSeekReplyCommandStreamMESA vkExecuteCommandStreamsMESA vkCreateRingMESA
vkDestroyRingMESA vkNotifyRingMESA vkWriteRingExtraMESA vkSubmitVirtqueueSeqnoMESA vkWaitVirtqueueSeqnoMESA
vkWaitRingSeqnoMESA vkGetMemoryResourcePropertiesMESA vkResetFenceResourceMESA vkWaitSemaphoreResourceMESA
vkImportSemaphoreResourceMESA
vkEnumerateInstanceVersion vkEnumerateInstanceExtensionProperties vkEnumerateInstanceLayerProperties
vkCreateInstance vkDestroyInstance vkEnumeratePhysicalDevices vkEnumeratePhysicalDeviceGroups
vkGetPhysicalDeviceProperties vkGetPhysicalDeviceProperties2 vkGetPhysicalDeviceFeatures vkGetPhysicalDeviceFeatures2
vkGetPhysicalDeviceQueueFamilyProperties vkGetPhysicalDeviceQueueFamilyProperties2 vkGetPhysicalDeviceMemoryProperties
vkGetPhysicalDeviceMemoryProperties2 vkGetPhysicalDeviceFormatProperties vkGetPhysicalDeviceFormatProperties2
vkGetPhysicalDeviceImageFormatProperties vkGetPhysicalDeviceImageFormatProperties2
vkGetPhysicalDeviceSparseImageFormatProperties vkGetPhysicalDeviceSparseImageFormatProperties2
vkGetPhysicalDeviceExternalBufferProperties vkGetPhysicalDeviceExternalSemaphoreProperties
vkGetPhysicalDeviceExternalFenceProperties vkEnumerateDeviceExtensionProperties vkEnumerateDeviceLayerProperties
vkCreateDevice vkDestroyDevice vkGetDeviceQueue vkGetDeviceQueue2 vkDeviceWaitIdle vkQueueSubmit vkQueueWaitIdle
vkQueueBindSparse vkAllocateMemory vkFreeMemory vkGetDeviceMemoryCommitment vkBindBufferMemory vkBindBufferMemory2
vkBindImageMemory vkBindImageMemory2 vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements2
vkGetImageMemoryRequirements vkGetImageMemoryRequirements2 vkGetImageSparseMemoryRequirements
vkGetImageSparseMemoryRequirements2 vkGetDeviceGroupPeerMemoryFeatures vkGetBufferDeviceAddress
vkGetDeviceMemoryOpaqueCaptureAddress vkCreateFence vkDestroyFence vkResetFences vkGetFenceStatus vkWaitForFences
vkCreateSemaphore vkDestroySemaphore vkGetSemaphoreCounterValue vkWaitSemaphores vkSignalSemaphore vkCreateEvent
vkDestroyEvent vkGetEventStatus vkSetEvent vkResetEvent vkCreateQueryPool vkDestroyQueryPool vkGetQueryPoolResults
vkResetQueryPool vkCreateBuffer vkDestroyBuffer vkCreateBufferView vkDestroyBufferView vkCreateImage vkDestroyImage
vkGetImageSubresourceLayout vkCreateImageView vkDestroyImageView vkCreateSampler vkDestroySampler
vkCreateShaderModule vkDestroyShaderModule vkCreatePipelineCache vkDestroyPipelineCache vkGetPipelineCacheData
vkMergePipelineCaches vkCreateGraphicsPipelines vkCreateComputePipelines vkDestroyPipeline vkCreatePipelineLayout
vkDestroyPipelineLayout vkCreateDescriptorSetLayout vkDestroyDescriptorSetLayout vkGetDescriptorSetLayoutSupport
vkCreateDescriptorPool vkDestroyDescriptorPool vkResetDescriptorPool vkAllocateDescriptorSets vkFreeDescriptorSets
vkUpdateDescriptorSets vkCreateDescriptorUpdateTemplate vkDestroyDescriptorUpdateTemplate vkCreateFramebuffer
vkDestroyFramebuffer vkCreateRenderPass vkCreateRenderPass2 vkDestroyRenderPass vkGetRenderAreaGranularity
vkCreateCommandPool vkDestroyCommandPool vkResetCommandPool vkTrimCommandPool vkAllocateCommandBuffers
vkFreeCommandBuffers vkBeginCommandBuffer vkEndCommandBuffer vkResetCommandBuffer vkCmdBindPipeline vkCmdSetViewport
vkCmdSetScissor vkCmdSetLineWidth vkCmdSetDepthBias vkCmdSetBlendConstants vkCmdSetDepthBounds
vkCmdSetStencilCompareMask vkCmdSetStencilWriteMask vkCmdSetStencilReference vkCmdBindDescriptorSets
vkCmdBindIndexBuffer vkCmdBindVertexBuffers vkCmdDraw vkCmdDrawIndexed vkCmdDrawIndirect vkCmdDrawIndexedIndirect
vkCmdDispatch vkCmdDispatchIndirect vkCmdDispatchBase vkCmdCopyBuffer vkCmdCopyImage vkCmdBlitImage
vkCmdCopyBufferToImage vkCmdCopyImageToBuffer vkCmdUpdateBuffer vkCmdFillBuffer vkCmdClearColorImage
vkCmdClearDepthStencilImage vkCmdClearAttachments vkCmdResolveImage vkCmdSetEvent vkCmdResetEvent vkCmdWaitEvents
vkCmdPipelineBarrier vkCmdBeginQuery vkCmdEndQuery vkCmdResetQueryPool vkCmdWriteTimestamp vkCmdCopyQueryPoolResults
vkCmdPushConstants vkCmdBeginRenderPass vkCmdNextSubpass vkCmdEndRenderPass vkCmdExecuteCommands
vkCmdBeginRenderPass2 vkCmdNextSubpass2 vkCmdEndRenderPass2 vkCmdSetDeviceMask vkCmdDrawIndirectCount
vkCmdDrawIndexedIndirectCount
`.trim().split(/\s+/);

// Enum values: VK_STRUCTURE_TYPE_* from the Vulkan headers, VK_COMMAND_TYPE_* from the defines.
const enums = new Map();
function readEnums(src) {
  for (const m of src.matchAll(/^\s+(VK_[A-Z0-9_]+|VK_COMMAND_TYPE_vk\w+)\s*=\s*([-0-9A-Fa-fx]+|VK_[A-Z0-9_]+)\s*,/gm)) {
    const v = /^[-0-9]/.test(m[2]) ? Number(m[2]) : enums.get(m[2]);
    if (v !== undefined && !enums.has(m[1])) enums.set(m[1], v);
  }
}
for (const p of [join(root, 'src/venus/venus-protocol')]) {
  try {
    for (const f of readdirSync(p)) if (f.endsWith('.h')) readEnums(readFileSync(join(p, f), 'utf8'));
  } catch {}
}
readEnums(text);
for (const m of text.matchAll(/#define (VK_STRUCTURE_TYPE_\w+) \(\(VkStructureType\)(\d+)\)/g)) enums.set(m[1], Number(m[2]));
if (!enums.has('VK_STRUCTURE_TYPE_APPLICATION_INFO')) {
  console.error('no Vulkan headers found (vulkan_core.h) under', root);
  process.exit(1);
}

// Function bodies by name.
const funcs = new Map();
for (const m of text.matchAll(/^(?:static inline \w[\w *]*\n|static inline [\w *]+ )(vn_\w+)\(([^)]*)\)\n\{\n([\s\S]*?)\n\}\n/gm)) {
  funcs.set(m[1], { params: m[2], body: m[3] });
}

// Scalar types: what each vn_decode_<type> reads, followed to the primitive.
const PRIM = { uint32_t: 'u32', int32_t: 'i32', uint64_t: 'u64', int64_t: 'i64', float: 'f32', double: 'f64',
  size_t: 'sz', uint8_t: 'u8', uint16_t: 'u16', char: 'u8' };
function scalarOf(type) {
  if (PRIM[type]) return PRIM[type];
  const f = funcs.get(`vn_decode_${type}`);
  if (!f) return null;
  const m = f.body.match(/vn_decode_(\w+)\(dec, \((?:const )?\w+ \*\)val\)|vn_decode_(\w+)\(dec, val\)/);
  return m ? scalarOf(m[1] ?? m[2]) : null;
}
function isHandle(type) {
  return funcs.has(`vn_decode_${type}_lookup`) || /vn_decode_uint64_t\(dec, &id\)/.test(funcs.get(`vn_decode_${type}`)?.body ?? '');
}

// A tiny statement parser for the generated bodies.
function parseBlock(src) {
  const toks = src.match(/"(?:[^"\\]|\\.)*"|\/\*[\s\S]*?\*\/|[A-Za-z_]\w*|\d+\w*|->|\+\+|&&|\|\||==|!=|<=|>=|[{}()\[\];,?:<>=!&|*+\-\/.~]/g) ?? [];
  let i = 0;
  const peek = () => toks[i];
  const take = () => toks[i++];
  function until(endTok) {
    // tokens up to (not including) endTok at depth 0
    const out = [];
    let depth = 0;
    while (i < toks.length) {
      const t = toks[i];
      if (depth === 0 && t === endTok) break;
      if (t === '(' || t === '[' || t === '{') depth++;
      if (t === ')' || t === ']' || t === '}') depth--;
      out.push(t);
      i++;
    }
    return out;
  }
  function paren() {
    if (take() !== '(') throw new Error('expected (');
    const inner = until(')');
    take();
    return inner.join(' ');
  }
  function stmt() {
    const t = peek();
    if (t === undefined) return null;
    if (t.startsWith('/*')) {
      take();
      return { k: 'comment', text: t };
    }
    if (t === '{') {
      take();
      const body = [];
      while (peek() !== '}') body.push(stmt());
      take();
      return { k: 'block', body };
    }
    if (t === 'if') {
      take();
      const cond = paren();
      const then = stmt();
      let els = null;
      if (peek() === 'else') {
        take();
        els = stmt();
      }
      return { k: 'if', cond, then, els };
    }
    if (t === 'for') {
      take();
      const head = paren();
      return { k: 'for', head, body: stmt() };
    }
    if (t === 'switch') {
      take();
      const on = paren();
      take(); // {
      const cases = [];
      let cur = null;
      while (peek() !== '}') {
        if (peek() === 'case' || peek() === 'default') {
          const isDefault = take() === 'default';
          const label = isDefault ? 'default' : until(':').join(' ');
          take(); // :
          cur = { label, body: [] };
          cases.push(cur);
        } else cur.body.push(stmt());
      }
      take();
      return { k: 'switch', on, cases };
    }
    const toksOut = until(';');
    take();
    return { k: 'expr', text: toksOut.join(' ') };
  }
  const out = [];
  while (i < toks.length) out.push(stmt());
  return out;
}
// Leaves out what only sizes a reply (vkGetPipelineCacheData, vkGetQueryPoolResults).
const noise = (x) => x.k === 'comment' || x.k === 'expr' && /^(size_t offset|offset \+ =|const VkCommandTypeEXT cmd_type|VkResult ret$)/.test(x.text);
const flat = (s) => (s?.k === 'block' ? s.body : s ? [s] : []).filter((x) => !noise(x));

const used = new Set(); // structs reached
const unions = new Set();
const problems = [];

// A decode call: vn_decode_<what>(dec, <target>).
function decodeCall(text) {
  const m = text.match(/^vn_decode_(\w+) \( dec , (.*)\)$/);
  if (!m) return null;
  return { fn: m[1], arg: m[2] };
}

// The field a decode of one element is (for arrays and pointers).
function elemOp(fn, ctx) {
  if (fn.endsWith('_partial_temp')) {
    const s = fn.slice(0, -'_partial_temp'.length);
    used.add(s);
    return ['ps', s];
  }
  if (fn.endsWith('_temp')) {
    const s = fn.slice(0, -'_temp'.length);
    if (isHandle(s)) return ['h'];
    if (text.includes(`/* union ${s} */`)) {
      unions.add(s);
      return ['u', s];
    }
    used.add(s);
    return ['s', s];
  }
  if (fn.endsWith('_lookup') || isHandle(fn)) return ['h'];
  const sc = scalarOf(fn);
  if (sc) return [sc];
  problems.push(`${ctx}: unknown element decode ${fn}`);
  return ['?', fn];
}

const fieldName = (target) => {
  const m = target.match(/(?:val|args) -> (\w+)/);
  return m ? m[1] : null;
};

function countSpec(expr, ctx) {
  // val->n, args->n, val->codeSize / 4, (args->pCount ? *args->pCount : 0), N, (val->x + 31) / 32
  let m;
  const e = expr.replace(/\s+/g, ' ').trim();
  if ((m = e.match(/^(?:val|args) -> (\w+)$/))) return [m[1], 1, 0];
  if ((m = e.match(/^(?:val|args) -> (\w+) \/ (\d+)$/))) return [m[1], Number(m[2]), 0];
  if ((m = e.match(/^\( (?:val|args) -> (\w+) \? \* (?:val|args) -> \w+ : 0 \)$/))) return [m[1], 1, 2];
  if ((m = e.match(/^\( (?:val|args) -> (\w+) \+ 31 \) \/ 32$/))) return [m[1], -32, 0];
  if ((m = e.match(/^\( (?:val|args) -> (\w+) \? (?:val|args) -> \w+ -> (\w+) : 0 \)$/))) return [`${m[1]}.${m[2]}`, 1, 3];
  if (CONSTS[e]) return [CONSTS[e], 1, 0];
  if ((m = e.match(/^(\d+)$/))) return [Number(m[1]), 1, 0];
  if ((m = e.match(/^(VK_\w+)$/)) && enums.has(m[1])) return [enums.get(m[1]), 1, 0];
  if ((m = e.match(/^(VK_[A-Z_]+_SIZE\w*)$/))) return [m[1], 1, 0];
  problems.push(`${ctx}: count ${e}`);
  return [e, 1, 0];
}

const CONSTS = { VK_MAX_PHYSICAL_DEVICE_NAME_SIZE: 256, VK_UUID_SIZE: 16, VK_LUID_SIZE: 8, VK_MAX_EXTENSION_NAME_SIZE: 256,
  VK_MAX_DESCRIPTION_SIZE: 256, VK_MAX_MEMORY_TYPES: 32, VK_MAX_MEMORY_HEAPS: 16, VK_MAX_DRIVER_NAME_SIZE: 256,
  VK_MAX_DRIVER_INFO_SIZE: 256, VK_MAX_DEVICE_GROUP_SIZE: 32 };

// Decode statements -> fields.
function decodeFields(stmts, ctx) {
  const out = [];
  for (const s of stmts) {
    if (noise(s)) continue;
    if (s.k === 'expr') {
      if (/^vn_cs_decoder_set_fatal/.test(s.text) || /^(VkStructureType|uint32_t|uint64_t) \w+$/.test(s.text)) continue;
      const c = decodeCall(s.text);
      if (c) {
        const name = fieldName(c.arg);
        if (!name) {
          problems.push(`${ctx}: decode target ${s.text}`);
          continue;
        }
        const e = elemOp(c.fn, ctx);
        out.push([e[0], name, ...e.slice(1)]);
        continue;
      }
      problems.push(`${ctx}: ${s.text}`);
      continue;
    }
    if (s.k === 'block') {
      // { const size_t array_size = vn_decode_array_size(dec, N); vn_decode_X_array(dec, val->f, array_size); }
      // { const uint32_t iter_count = vn_decode_array_size(dec, N); for (...) vn_decode_X(dec, &val->f[i]); }
      const b = flat(s);
      const m = b[0]?.text?.match(/^const \w+ (array_size|iter_count) = vn_decode_array_size \( dec , (.*) \)$/);
      if (m) {
        const n = countSpec(m[2], ctx);
        const last = b[b.length - 1];
        const inner = last.k === 'for' ? flat(last.body)[0] : last;
        const c = decodeCall(inner.text);
        const name = fieldName(c.arg);
        const fn = c.fn.replace(/_array$/, '');
        if (typeof n[0] === 'string' && CONSTS[n[0]]) n[0] = CONSTS[n[0]];
        out.push(['F', name, n[0], elemOp(fn, ctx)]);
        continue;
      }
      problems.push(`${ctx}: block ${JSON.stringify(s).slice(0, 200)}`);
      continue;
    }
    if (s.k === 'if') {
      const f = ifField(s, ctx);
      if (f) out.push(f);
      continue;
    }
    problems.push(`${ctx}: ${s.k}`);
  }
  return out;
}

function ifField(s, ctx) {
  const then = flat(s.then);
  const els = flat(s.els);
  if (s.cond === 'vn_decode_simple_pointer ( dec )') {
    // pointer: alloc, check, decode (or nothing: an out pointer)
    const alloc = then[0]?.text?.match(/^(?:val|args) -> (\w+) = vn_cs_decoder_alloc_temp/);
    if (!alloc) {
      if (then[0]?.text?.startsWith('vn_cs_decoder_set_fatal')) {
        // a pointer that must be null (pAllocator)
        return ['o', fieldName(els[0]?.text ?? '') ?? 'pAllocator', 'null'];
      }
      problems.push(`${ctx}: pointer ${JSON.stringify(then).slice(0, 200)}`);
      return null;
    }
    const name = alloc[1];
    const rest = then.slice(2);
    const required = els.some((x) => x.text?.startsWith('vn_cs_decoder_set_fatal'));
    if (rest.length === 0) return ['o', name, required ? 1 : 0];
    const c = decodeCall(rest[0].text);
    if (!c) {
      problems.push(`${ctx}: pointer body ${rest[0].text}`);
      return null;
    }
    return ['p', name, elemOp(c.fn, ctx), required ? 1 : 0];
  }
  if (s.cond === 'vn_peek_array_size ( dec )') {
    const m = then[0]?.text?.match(/^const \w+ (iter_count|array_size|string_size) = vn_decode_array_size(_unchecked)? \( dec(?: , (.*))? \)$/);
    if (!m) {
      problems.push(`${ctx}: array ${then[0]?.text}`);
      return null;
    }
    const alloc = then[1]?.text?.match(/^(?:val|args) -> (\w+) = /);
    const name = alloc?.[1];
    if (m[1] === 'string_size') return ['str', name];
    const n = m[2] ? [null, 1, 1] : countSpec(m[3] ?? '', ctx);
    const last = then[then.length - 1];
    if (last.k === 'for') {
      const inner = flat(last.body)[0];
      if (/string_size = vn_decode_array_size_unchecked/.test(inner.text)) return ['a', name, n, ['cs']];
      const c = decodeCall(inner.text);
      if (!c) {
        problems.push(`${ctx}: array element ${inner.text}`);
        return null;
      }
      return ['a', name, n, elemOp(c.fn, ctx)];
    }
    if (/vn_cs_encoder_get_blob_storage/.test(then[1]?.text ?? '')) return ['blob', name, n, 'out'];
    const c = last.k === 'expr' ? decodeCall(last.text) : null;
    if (!c) {
      // an out array: alloc only
      return ['a', name, n, ['o']];
    }
    if (c.fn === 'blob_array') return ['blob', name, n];
    return ['a', name, n, elemOp(c.fn.replace(/_array$/, ''), ctx)];
  }
  problems.push(`${ctx}: if (${s.cond})`);
  return null;
}

// Encode statements -> fields (replies and out structs).
function encodeFields(stmts, ctx) {
  const out = [];
  let pendingFixed = null;
  for (const s of stmts) {
    if (s.k === 'comment') continue;
    if (s.k === 'expr' && /^vn_encode_array_size \( enc , (VK_\w+|\d+) \)$/.test(s.text)) {
      pendingFixed = s.text.match(/^vn_encode_array_size \( enc , (VK_\w+|\d+) \)$/)[1];
      continue;
    }
    if (s.k === 'for' && pendingFixed) {
      const inner = flat(s.body)[0].text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
      const n = CONSTS[pendingFixed] ?? Number(pendingFixed);
      out.push(['F', fieldName(inner[2]), n, encElem(inner[1], ctx)]);
      pendingFixed = null;
      continue;
    }
    if (s.k === 'expr') {
      if (/^assert/.test(s.text)) continue;
      if (/^vn_encode_VkCommandTypeEXT/.test(s.text)) continue;
      const m = s.text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
      if (m && pendingFixed && /_array$/.test(m[1])) {
        // vn_encode_array_size(enc, N); vn_encode_X_array(enc, val->f, N);
        const n = CONSTS[pendingFixed] ?? Number(pendingFixed);
        out.push(['F', fieldName(m[2]), n, encElem(m[1], ctx)]);
        pendingFixed = null;
        continue;
      }
      if (m) {
        if (m[1] === 'VkStructureType' || /_pnext$/.test(m[1])) continue;
        const name = fieldName(m[2]);
        const e = encElem(m[1], ctx);
        out.push([e[0], name, ...e.slice(1)]);
        continue;
      }
      problems.push(`${ctx}: enc ${s.text}`);
      continue;
    }
    if (s.k === 'if') {
      const m = s.cond.match(/^vn_encode_simple_pointer \( enc , (?:val|args) -> (\w+) \)$/);
      if (m) {
        const inner = flat(s.then)[0];
        const c = inner.text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
        out.push(['p', m[1], encElem(c[1], ctx), 0]);
        continue;
      }
      const a = s.cond.match(/^(?:val|args) -> (\w+)$/);
      if (a) {
        const then = flat(s.then);
        const sz = then[0].text.match(/^vn_encode_array_size \( enc , (.*) \)$/);
        if (!sz) {
          problems.push(`${ctx}: enc if ${then[0].text}`);
          continue;
        }
        const n = countSpec(sz[1], ctx);
        const last = then[then.length - 1];
        if (last.k === 'for') {
          const inner = flat(last.body)[0].text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
          out.push(['a', a[1], n, encElem(inner[1], ctx)]);
        } else {
          const inner = last.text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
          if (inner[1] === 'blob_array') out.push(['blob', a[1], n]);
          else if (inner[1] === 'char_array') out.push(['str', a[1]]);
          else out.push(['a', a[1], n, encElem(inner[1].replace(/_array$/, ''), ctx)]);
        }
        continue;
      }
      problems.push(`${ctx}: enc if (${s.cond})`);
      continue;
    }
    if (s.k === 'block') {
      const b = flat(s);
      const sz = b[0].text.match(/^vn_encode_array_size \( enc , (.*) \)$/);
      if (sz) {
        let n = countSpec(sz[1], ctx)[0];
        if (typeof n === 'string' && CONSTS[n]) n = CONSTS[n];
        const last = b[b.length - 1];
        const inner = (last.k === 'for' ? flat(last.body)[0] : last).text.match(/^vn_encode_(\w+) \( enc , (.*)\)$/);
        const name = fieldName(inner[2]);
        out.push(['F', name, n, encElem(inner[1].replace(/_array$/, ''), ctx)]);
        continue;
      }
      problems.push(`${ctx}: enc block`);
      continue;
    }
    problems.push(`${ctx}: enc ${s.k}`);
  }
  return out;
}

function encElem(fn, ctx) {
  fn = fn.replace(/_array$/, '');
  if (PRIM[fn]) return [PRIM[fn]];
  if (fn === 'char') return ['u8'];
  if (isHandle(fn)) return ['h'];
  const sc = scalarOf(fn);
  if (sc) return [sc];
  if (text.includes(`/* union ${fn} */`)) {
    unions.add(fn);
    return ['u', fn];
  }
  if (funcs.has(`vn_encode_${fn}`)) {
    used.add(fn);
    return ['s', fn];
  }
  problems.push(`${ctx}: unknown encode ${fn}`);
  return ['?', fn];
}

// Which structs are core Vulkan 1.0-1.2 or VK_MESA_venus_protocol (the pNext structs kept).
const core = new Set();
{
  let vkxml = null;
  for (const p of [join(root, 'src/venus/venus-protocol/vk.xml'), process.argv[3]].filter(Boolean)) {
    try {
      vkxml = readFileSync(p, 'utf8');
      break;
    } catch {}
  }
  if (!vkxml) {
    console.error('needs vk.xml (venus-protocol xmls/vk.xml) as the second argument');
    process.exit(2);
  }
  for (const m of vkxml.matchAll(/<feature [^>]*number="1\.[012]"[^>]*>[\s\S]*?<\/feature>/g)) {
    for (const t of m[0].matchAll(/<type name="(\w+)"/g)) core.add(t[1]);
  }
  // Every struct of vk.xml's 1.0 core is in a feature's types only when it's required: add the
  // structs without an sType (plain 1.0 structs) as core anyway.
  const priv = (() => {
    try {
      return readFileSync(join(process.argv[3], '..', 'VK_MESA_venus_protocol.xml'), 'utf8');
    } catch {
      return '';
    }
  })();
  for (const t of priv.matchAll(/<type category="struct" name="(\w+)"/g)) core.add(t[1]);
}
const venusStruct = (s) => /MESA$/.test(s);

// Structs: decode (self or plain), partial, encode, pNext.
const S = {};
function struct(name) {
  if (S[name]) return S[name];
  const out = { t: null, f: [], p: null, e: null, n: null, pn: null, en: null };
  S[name] = out;
  const temp = funcs.get(`vn_decode_${name}_temp`);
  const self = funcs.get(`vn_decode_${name}_self_temp`);
  if (temp) {
    const st = temp.body.match(/if \(stype != (VK_STRUCTURE_TYPE_\w+)\)/);
    if (st) out.t = enums.get(st[1]);
    if (self) out.f = decodeFields(parseBlock(self.body), name);
    else if (!st) out.f = decodeFields(parseBlock(temp.body), name);
  }
  const partialSelf = funcs.get(`vn_decode_${name}_self_partial_temp`);
  const partial = funcs.get(`vn_decode_${name}_partial_temp`);
  if (partial) {
    const st = partial.body.match(/if \(stype != (VK_STRUCTURE_TYPE_\w+)\)/);
    if (st) out.t = enums.get(st[1]);
    out.p = decodeFields(parseBlock((partialSelf ?? (st ? null : partial))?.body ?? ''), `${name} partial`);
  }
  const enc = funcs.get(`vn_encode_${name}`);
  const encSelf = funcs.get(`vn_encode_${name}_self`);
  if (enc) {
    const st = enc.body.match(/assert\(val->sType == (VK_STRUCTURE_TYPE_\w+)\)/);
    if (st) out.t = enums.get(st[1]);
    out.e = encodeFields(parseBlock((encSelf ?? enc).body), `${name} encode`);
  }
  // pNext: the structs the decoders take, by sType.
  const pnextOf = (fn) => {
    const f = funcs.get(fn);
    if (!f) return null;
    const map = {};
    for (const m of f.body.matchAll(/case (VK_STRUCTURE_TYPE_\w+):[\s\S]*?vn_(?:decode|encode)_(\w+?)_self(?:_partial)?(?:_temp)?\((?:dec|enc), \((?:const )?(\w+) \*\)pnext\)/g)) {
      const child = m[3];
      if (!core.has(child) && !venusStruct(child)) continue;
      map[enums.get(m[1])] = child;
    }
    return map;
  };
  out.n = pnextOf(`vn_decode_${name}_pnext_temp`);
  out.pn = pnextOf(`vn_decode_${name}_pnext_partial_temp`);
  out.en = pnextOf(`vn_encode_${name}_pnext`);
  for (const m of [out.n, out.pn, out.en]) for (const c of Object.values(m ?? {})) used.add(c);
  return out;
}

const C = {};
for (const name of COMMANDS) {
  const id = enums.get(`VK_COMMAND_TYPE_${name}_EXT`);
  const args = funcs.get(`vn_decode_${name}_args_temp`);
  const reply = funcs.get(`vn_encode_${name}_reply`);
  if (id === undefined || !args) {
    problems.push(`command ${name}: not in the headers`);
    continue;
  }
  const a = decodeFields(parseBlock(args.body), name);
  const custom = /vn_cs_encoder_get_blob_storage/.test(reply?.body ?? '');
  let r = reply && !custom ? encodeFields(parseBlock(reply.body), `${name} reply`) : null;
  // The reply's return value comes first.
  if (reply && /vn_encode_VkResult\(enc, &args->ret\)/.test(reply.body)) r = [['i32', 'ret'], ...r.filter((f) => f[f.length - 1] !== 'ret' && f[1] !== 'ret')];
  else if (reply && /vn_encode_(\w+)\(enc, &args->ret\)/.test(reply.body)) {
    const t = reply.body.match(/vn_encode_(\w+)\(enc, &args->ret\)/)[1];
    r = [[scalarOf(t) ?? PRIM[t] ?? 'u64', 'ret'], ...r.filter((f) => f[f.length - 1] !== 'ret')];
  }
  C[name] = custom ? { id, a, r, x: 1 } : { id, a, r };
}
// Reach every struct (until no new ones).
for (let changed = true; changed;) {
  changed = false;
  for (const s of [...used]) {
    if (!S[s]) {
      struct(s);
      changed = true;
    }
  }
}

for (const s of Object.values(S)) {
  for (const k of ['f', 'p', 'e', 'n', 'pn', 'en']) {
    if (s[k] === null || (Array.isArray(s[k]) ? false : Object.keys(s[k]).length === 0)) delete s[k];
  }
  if (s.t === null || s.t === undefined) delete s.t;
}
for (const c of Object.values(C)) {
  if (!c.r) delete c.r;
}

if (problems.length) {
  for (const p of [...new Set(problems)]) console.error(`venus-schema: ${p}`);
}
const json = (v) => JSON.stringify(v);
process.stdout.write(`// Generated by build/venus-schema.mjs from virglrenderer's venus-protocol headers (${files.length} files): do not edit.
// The venus protocol's commands and structs for web/venus-codec.js (the format: build/venus-schema.mjs).
export const S = ${json(S)};
export const C = ${json(C)};
export const UNIONS = ${json([...unions])};
`);
