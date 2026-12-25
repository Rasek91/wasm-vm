// Text that a visitor typed, or that came with a link or an imported file, made fit to show (always as
// text: textContent).

// The characters that aren't seen and could make a text read as something else.
const UNSEEN = /[\p{Cc}\p{Cs}\u061c\u200b\u200e\u200f\u2028-\u202e\u2060-\u2069\ufeff]/gu;

const cut = (text, max) => [...text].slice(0, max).join('').trim();

// The name of a VM or a snapshot: one line of at most MAX_NAME characters.
export const MAX_NAME = 64;
export const nameText = (text) => cut(String(text).replace(/\s+/g, ' ').replace(UNSEEN, ''), MAX_NAME);

// One line of something longer: its spaces at the start stay.
export const lineText = (line) => line.replace(/\t/g, ' ').replace(UNSEEN, '').trimEnd();

// A snapshot's note: lines, at most MAX_NOTE characters.
export const MAX_NOTE = 2000;
export const noteText = (text) => cut(String(text).split(/\r\n?|\n/).map(lineText).join('\n'), MAX_NOTE);
