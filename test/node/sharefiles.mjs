// The page's side of the shared folder (web/sharefiles.js), and the panel it is in (web/ui.js
// dismissable). Part of `zig build test`:
//   node test/node/sharefiles.mjs
import assert from 'node:assert/strict';
import { dismissable } from '../../web/ui.js';

const tests = {
  "the visitor's click elsewhere closes a panel, one the page makes itself doesn't"() {
    let listener;
    globalThis.document = { addEventListener: (type, f) => (listener = type === 'click' ? f : listener) };
    try {
      const panel = { hidden: false, isConnected: true };
      const toggle = {};
      dismissable(panel, [toggle]);
      const click = (path, isTrusted) => {
        panel.hidden = false;
        listener({ isTrusted, composedPath: () => path });
        return panel.hidden;
      };
      const input = {}; // "Add files" clicks the file input, which is outside the panel
      assert.equal(click([input], false), false);
      assert.equal(click([input], true), true);
      assert.equal(click([{}, panel], true), false);
      assert.equal(click([toggle], true), false);
    } finally {
      delete globalThis.document;
    }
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
