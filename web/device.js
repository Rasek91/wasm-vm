// What the device can spare: the default guest RAM and the disk's chunk cache scaled to its memory,
// on the page (main.js, which hands the cache size to vCPU 0's worker: a worker has no screen).
//
// The device's memory is navigator.deviceMemory (Chrome and Edge: GB, rounded, at most 8, or
// more in newer versions). Safari
// and Firefox don't tell: an iPhone or iPad (every browser there is Safari, which reserves the
// whole shared memory up front and closes a tab that takes much more than a GB or two) counts as
// 2 GB, anything else as 4. A phone (a screen under 600 CSS px on its short side, as main.js) as
// 4 GB at most: a tab gets a smaller share of a phone's memory than of a PC's.
//
//   device (GB)          0.5   1     2     4     8
//   RAM at most (MiB)    128   256   512   1024  2048   (an image's own RAM, or 256, if less; and never
//                                                        more than engine32 takes: 3072)
//   chunk cache (MiB)    16    32    64    128   256
//
// ?ram= is taken as it is; ?cache=<MiB> sets the chunk cache.

// An iPhone or iPad (iPadOS says it's a Mac, one with a touch screen).
export function appleTouch() {
  const nav = globalThis.navigator;
  if (!nav) return false;
  return /iPhone|iPad|iPod/.test(nav.userAgent ?? '') || (nav.platform === 'MacIntel' && nav.maxTouchPoints > 1);
}

// A phone: a screen under 600 CSS px on its short side.
export function phone() {
  const s = globalThis.screen;
  return !!s && Math.min(s.width, s.height) < 600;
}

// The memory the page plans with, in GB.
export function deviceGb() {
  const told = Number(globalThis.navigator?.deviceMemory);
  let gb = told > 0 ? told : appleTouch() ? 2 : 4;
  if (phone()) gb = Math.min(gb, 4);
  return gb;
}

// The most guest RAM (MiB) of the engine builds: engine32's memory is 4 GiB (a wasm32 address),
// engine64's 16 GiB (Memory64's limit), and the engine's own part of it (vm.js `layout`) is 1 GiB
// at most.
export const MAX_RAM = { 32: 3072, 64: 15360 };

// The engine build (?mem=) for `ram` MiB when none is chosen: engine32, the faster, if it can.
export const engineFor = (ram) => (Number(ram) > MAX_RAM[32] ? '64' : '32');

// Whether this browser runs engine64: a wasm module with a 64-bit table and shared memory.
let memory64 = null;
export function hasMemory64() {
  memory64 ??= WebAssembly.validate(new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 4, 4, 1, 0x70, 4, 0, 5, 4, 1, 7, 1, 1]));
  return memory64;
}

// What to say about `ram` MiB on this device before it's tried, or '': more than half of its
// memory (the guest's RAM is the browser's memory, once the guest used it).
export function ramWarning(ram, gb = deviceGb(), told = Number(globalThis.navigator?.deviceMemory) > 0) {
  if (!(Number(ram) > gb * 512)) return '';
  return told ? `${ram} MiB of RAM is more than half of this device's memory (${gb} GB, says the browser): it may not fit` :
    `${ram} MiB of RAM may not fit: this browser doesn't say how much memory the device has`;
}

// The guest RAM (MiB) to use by default instead of `wanted` (the image's, or 256): at most a
// quarter of the device's memory, at least 128 MiB (or `wanted`, if less), and what engine32 takes.
export function defaultRam(wanted, gb = deviceGb()) {
  const most = Math.max(128, Math.floor(gb * 256));
  return Math.min(wanted, most, MAX_RAM[32]);
}

// The disk's chunk cache in bytes: 32 MiB per GB, 16 to 256 MiB.
export function chunkCacheBytes(gb = deviceGb()) {
  return Math.min(256, Math.max(16, Math.floor(gb * 32))) * 1048576;
}
