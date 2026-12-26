// The Screenshot button's parts (web/screenshot.js): the display's picture as a PNG of its own size, a
// terminal's text, and where they go: the clipboard, else a file. Part of `zig build test`:
//   node test/node/screenshot.mjs
import assert from 'node:assert/strict';
import { copyOrSave, screenPng, terminalText } from '../../web/screenshot.js';

const line = (text, isWrapped = false, cols = 6) => ({ isWrapped, translateToString: (trim) => (trim ? text.trimEnd() : text.padEnd(cols)) });
const terminal = (lines) => ({ buffer: { active: { length: lines.length, getLine: (y) => lines[y] } } });

const tests = {
  'a terminal\'s text: what scrolled away too, wrapped lines whole, no empty lines at the end'() {
    assert.equal(terminalText(terminal([line('# ls'), line('a b'), line(''), line('one tw'), line('o', true), line('# '), line(''), line('')])),
      '# ls\na b\n\none two\n#\n');
    // (A wrapped line keeps the spaces at the terminal's edge.)
    assert.equal(terminalText(terminal([line('ab'), line('cd', true)])), 'ab    cd\n');
    assert.equal(terminalText(terminal([line(''), line('')])), '');
  },

  async 'the screen: a PNG of the picture\'s size, opaque; off, silent'() {
    const made = [];
    globalThis.OffscreenCanvas = class {
      constructor(width, height) {
        Object.assign(this, { width, height });
      }
      getContext(kind, options) {
        assert.deepEqual([kind, options], ['2d', { alpha: false }]);
        return { putImageData: (image) => made.push(image) };
      }
      convertToBlob({ type }) {
        return Promise.resolve({ type, size: [this.width, this.height] });
      }
    };
    const image = { width: 1280, height: 800 };
    assert.deepEqual(await screenPng({ capture: () => Promise.resolve(image) }), { type: 'image/png', size: [1280, 800] });
    assert.deepEqual(made, [image]);
    await assert.rejects(screenPng({ capture: () => Promise.resolve(null) }), /off/);
  },

  async 'the clipboard gets it at once, as a promise; where it can\'t, a file is saved, once'() {
    let written = null;
    let allowed = true;
    globalThis.ClipboardItem = class {
      constructor(items) {
        this.items = items;
      }
    };
    Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { clipboard: {
      write: async ([item]) => {
        written = item.items;
        if (!allowed) throw new Error('not allowed');
        await Object.values(item.items)[0];
      },
    } } });
    const saved = [];
    let ready;
    const content = new Promise((resolve) => (ready = resolve));
    const done = copyOrSave('image/png', content, (b) => saved.push(b));
    assert.equal(written['image/png'], content);
    ready('a blob');
    assert.deepEqual(await done, { blob: 'a blob', copied: true });
    assert.deepEqual(saved, []);
    allowed = false;
    assert.deepEqual(await copyOrSave('image/png', Promise.resolve('b'), (b) => saved.push(b)), { blob: 'b', copied: false });
    delete globalThis.ClipboardItem; // (a browser without it)
    assert.equal((await copyOrSave('image/png', Promise.resolve('c'), (b) => saved.push(b))).copied, false);
    assert.deepEqual(saved, ['b', 'c']);
    // No picture: that's the error, and no file.
    await assert.rejects(copyOrSave('image/png', Promise.reject(new Error('off')), (b) => saved.push(b)), /off/);
    assert.equal(saved.length, 2);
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
