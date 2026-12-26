// What tells one snapshot from another for a person, in its meta.json (snapshot.js) beside the machine:
//   name      the visitor's, or the default, "Snapshot 3"
//   note      the visitor's, any lines
//   picture   what the display showed: a small WebP or PNG as a data: URL
//   text      without a display, the terminal's last lines
// Each may be missing (a snapshot of an older page) or be anything (one from a file somebody made), and the
// picture and the text are the guest's: they are read through this file only, which cuts and checks them,
// and only ever shown as text, or as an <img>.
import { lineText, nameText, noteText } from './text.js';

// A picture's most pixels to a side and most bytes: a meta.json stays small, and an <img> of a few bytes
// doesn't take the browser's memory. (Bigger than what this page makes: another version's may be.)
const MAX_SIDE = 1024;
const MAX_BYTES = 64 << 10;
const SIDE = 320; // ... and what this page makes
const LINES = 24;
const COLUMNS = 100;

const string = (v) => (typeof v === 'string' ? v : '');

// Its name, or what it is if it has none.
export const titleOf = (m) => nameText(string(m.name)) || (m.suspended ? 'Suspended' : m.auto ? 'Automatic snapshot' : m.periodic ? `Automatic, ${new Date(m.created).toLocaleString()}` : m.imported ? 'Imported snapshot' :
  `Snapshot of ${new Date(m.created).toLocaleString()}`);
export const noteOf = (m) => noteText(string(m.note));
export const textOf = (m) => string(m.text).slice(0, 4 * LINES * COLUMNS).split('\n').slice(-LINES).map((line) => lineText(line.slice(0, COLUMNS))).join('\n');

// The default name of the next snapshot after `list`.
export function nextName(list) {
  const last = list.reduce((n, m) => Math.max(n, Number(/^Snapshot (\d{1,6})$/.exec(string(m.name))?.[1] ?? 0)), 0);
  return `Snapshot ${last + 1}`;
}

// Its picture (a data: URL), if it is one: WebP or PNG, and small, whatever it says it is.
export function pictureOf(m) {
  const url = string(m.picture);
  if (url.length > MAX_BYTES * 1.4) return null;
  const [, type, base64] = /^data:image\/(webp|png);base64,([A-Za-z0-9+/]+={0,2})$/.exec(url) ?? [];
  if (!type) return null;
  let bytes;
  try {
    bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
  const size = bytes.length > MAX_BYTES ? null : type === 'png' ? pngSize(bytes) : webpSize(bytes);
  return size && size.every((n) => n > 0 && n <= MAX_SIDE) ? url : null;
}

const ascii = (bytes, at, text) => [...text].every((c, i) => bytes[at + i] === c.charCodeAt(0));

function pngSize(bytes) {
  if (bytes.length < 33 || !ascii(bytes, 0, '\x89PNG\r\n\x1a\n') || !ascii(bytes, 12, 'IHDR')) return null;
  const view = new DataView(bytes.buffer);
  return [view.getUint32(16), view.getUint32(20)];
}

function webpSize(bytes) {
  if (bytes.length < 30 || !ascii(bytes, 0, 'RIFF') || !ascii(bytes, 8, 'WEBP')) return null;
  const view = new DataView(bytes.buffer);
  if (ascii(bytes, 12, 'VP8 ')) return view.getUint8(23) === 0x9d && view.getUint16(24, true) === 0x2a01 ? [view.getUint16(26, true) & 0x3fff, view.getUint16(28, true) & 0x3fff] : null;
  if (ascii(bytes, 12, 'VP8L')) {
    const bits = view.getUint32(21, true);
    return bytes[20] === 0x2f ? [(bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1] : null;
  }
  if (ascii(bytes, 12, 'VP8X')) return [(view.getUint32(24, true) & 0xffffff) + 1, (view.getUint32(26, true) >>> 8) + 1];
  return null;
}

// `meta` with these four as they may be: cleaned, or none (an imported file's, a visitor's).
export function cleaned({ name, note, picture, text, ...meta }) {
  const info = { name: nameText(string(name)), note: noteOf({ note }), picture: pictureOf({ picture }), text: textOf({ text }) };
  return { ...meta, ...Object.fromEntries(Object.entries(info).filter(([, value]) => value)) };
}

// The picture of `image` (an ImageData: what the display shows), or null if the browser can't make a small one.
export async function pictureFrom(image) {
  for (let side = SIDE; side >= SIDE / 4; side /= 2) {
    const scale = Math.min(1, side / image.width, side / image.height);
    const width = Math.max(1, Math.round(image.width * scale));
    const height = Math.max(1, Math.round(image.height * scale));
    const bitmap = await createImageBitmap(image, { resizeWidth: width, resizeHeight: height, resizeQuality: 'medium' });
    const canvas = new OffscreenCanvas(width, height);
    canvas.getContext('2d', { alpha: false }).drawImage(bitmap, 0, 0, width, height);
    bitmap.close();
    // (A PNG where the browser writes no WebP.)
    const blob = await canvas.convertToBlob({ type: 'image/webp', quality: 0.75 });
    const bytes = new Uint8Array(await blob.arrayBuffer());
    const picture = `data:${blob.type};base64,${btoa(Array.from(bytes, (b) => String.fromCharCode(b)).join(''))}`;
    if (pictureOf({ picture })) return picture;
  }
  return null;
}

// The last lines terminal `term` (an xterm.js Terminal) shows.
export function linesOf(term) {
  const b = term.buffer.active;
  const line = (y) => b.getLine(y)?.translateToString(true).slice(0, COLUMNS) ?? '';
  let end = b.baseY + term.rows;
  while (end > 0 && line(end - 1).trim() === '') end--;
  return Array.from({ length: Math.min(end, LINES) }, (_, i) => line(end - Math.min(end, LINES) + i)).join('\n');
}
