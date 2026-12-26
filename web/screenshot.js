// "Screenshot" (main.js): the guest's screen as a PNG of its mode's size, however the page scales it,
// or a terminal's text. It goes onto this device's clipboard, or into a file where the browser doesn't
// let the page (no clipboard for pictures, or not allowed: the page never asks for a permission).

const CAPTURE_MS = 5000;

// What `display` (display.js) shows, as a PNG. The mouse pointer isn't in it: it's a layer of its own.
export async function screenPng(display) {
  const late = new Promise((resolve, reject) => setTimeout(reject, CAPTURE_MS, new Error('the screen didn\'t answer')));
  const image = await Promise.race([display.capture(), late]);
  if (!image) throw new Error('the guest\'s screen is off');
  const canvas = new OffscreenCanvas(image.width, image.height);
  canvas.getContext('2d', { alpha: false }).putImageData(image, 0, 0);
  return canvas.convertToBlob({ type: 'image/png' });
}

// The text of terminal `term` (an xterm.js Terminal), with what scrolled out of sight. A line the
// terminal wrapped is one line again.
export function terminalText(term) {
  const b = term.buffer.active;
  const lines = [];
  for (let y = 0; y < b.length; y++) {
    const line = b.getLine(y);
    const text = line.translateToString(!b.getLine(y + 1)?.isWrapped);
    if (line.isWrapped && lines.length > 0) lines[lines.length - 1] += text;
    else lines.push(text);
  }
  while (lines.length > 0 && lines.at(-1).trim() === '') lines.pop();
  return lines.map((line) => `${line}\n`).join('');
}

// Puts `content` (a promise of a Blob of `type`) onto the clipboard, else `save`s it. Returns { blob,
// copied }. Call it from the click itself: the browsers let a page write only then, and Safari not
// after anything that takes time, so the clipboard gets the promise.
export async function copyOrSave(type, content, save) {
  let copied = false;
  content.catch(() => {}); // (thrown below)
  try {
    await navigator.clipboard.write([new ClipboardItem({ [type]: content })]);
    copied = true;
  } catch {}
  const blob = await content;
  if (!copied) save(blob);
  return { blob, copied };
}
