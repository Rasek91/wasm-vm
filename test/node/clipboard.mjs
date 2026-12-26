// What a guest may put onto this device's clipboard by itself (web/clipboard.js), whose machine it has
// to be (web/trust.js trusted, web/snaptree.js sourceOf), and what waits behind the Clipboard button.
// Part of `zig build test`:
//   node test/node/clipboard.mjs
import assert from 'node:assert/strict';
import { CopyRules, GuestClipboard } from '../../web/clipboard.js';
import { fromFile, resetSource, sourceOf } from '../../web/snaptree.js';
import { accept, accepted, forget, linkQuestion, trusted } from '../../web/trust.js';

const PAGE = new URL('https://site.example/wasm-vm/console.html');
const EVIL = 'https://evil.example';

const storage = (map = new Map()) => ({ getItem: (k) => map.get(k) ?? null, setItem: (k, v) => map.set(k, String(v)), removeItem: (k) => map.delete(k) });
const link = (text) => {
  const url = new URL(text, PAGE);
  return linkQuestion({ search: url.searchParams, hash: new URLSearchParams(url.hash.slice(1)), page: PAGE });
};
const settled = () => new Promise((resolve) => setTimeout(resolve, 0));

// The page around a GuestClipboard: the bar's button, the panel, the device's clipboard.
function page({ allowed = () => true, focused = true } = {}) {
  const element = () => ({ value: '', textContent: '', hidden: true, focus() {}, select() {}, classList: new Set() });
  const button = element();
  button.classList = { all: new Set(), add(c) { this.all.add(c); }, remove(c) { this.all.delete(c); }, contains(c) { return this.all.has(c); } };
  const parts = new Map();
  const dialog = { open: false, querySelector: (q) => parts.get(q) ?? parts.set(q, element()).get(q), addEventListener() {},
    showModal() { this.open = true; }, close() { this.open = false; } };
  const said = [];
  const p = { device: 'the visitor\'s own', writes: 0, focused, said, button, dialog, part: (name) => dialog.querySelector(name === 'note' ? '.note' : `[name="${name}"]`),
    lit: () => button.classList.contains('new') };
  globalThis.window = {};
  Object.defineProperty(globalThis, 'navigator', { configurable: true, value: { clipboard: { async writeText(text) {
    if (!p.focused) throw new Error('not focused');
    p.device = text;
    p.writes++;
  } } } });
  p.clipboard = new GuestClipboard({ button, dialog, display: () => null, status: (text) => said.push(text), allowed });
  p.clipboard.ready(2, () => {});
  p.guest = async (text) => {
    p.clipboard.output(new TextEncoder().encode(`S ${Buffer.from(text).toString('base64')}\n`));
    await settled();
  };
  return p;
}

const tests = {
  'the site\'s own images and accepted origins, no others'() {
    const local = storage();
    const may = (url, ...more) => trusted([...link(url).owners, ...more], accepted(local));
    for (const url of ['', '?image=desktop/', '?image=https://site.example/x/', '#oci=https://site.example/registry/a:1']) assert.equal(may(url), true, url);
    const data = `?bare=${encodeURIComponent('data:application/octet-stream,x')}`;
    const others = [`?image=${EVIL}/img/`, `?image=desktop/&kernel=${EVIL}/kernel`, `?import=${EVIL}/a.snapshot`, '#oci=ghcr.io/owner/name:tag'];
    for (const url of [...others, data]) assert.equal(may(url), false, url);
    // The visitor's answer is for the origin or the repository; one to a program in the link isn't kept.
    accept(link(others[0]), local);
    accept(link(data), local);
    assert.deepEqual([...others, data].map((url) => may(url)), [true, true, true, false, false]);
    assert.equal(may(`?image=${EVIL}/img/&kernel=https://evil2.example/kernel`), false);
    accept(link(others[3]), local);
    assert.equal(may('#oci=ghcr.io/owner/name:other'), true);
    assert.equal(may('#oci=ghcr.io/owner/name2'), false);
    // An answer about a command or a server alone isn't one about the origin.
    accept({ ids: [JSON.stringify(['net', 'https://evil3.example', 'wisp wss://evil3.example/'])] }, local);
    assert.equal(may('?image=https://evil3.example/'), false);
    // Files, and what they brought into a machine of the site.
    assert.equal(may('', 'file'), false);
    assert.equal(may('', EVIL), true);
    assert.equal(may('', 'https://evil2.example'), false);
    // Taken back in Settings: from then on.
    forget([JSON.stringify(['run', EVIL])], local);
    assert.equal(may(others[0]), false);
  },

  'where a machine\'s state came from outlives the snapshot that was imported'() {
    const file = { id: 'a', imported: { name: 'a.snapshot', at: 1, from: 'file' }, source: '' };
    const site = { id: 'b', imported: { name: 'prebuilt boot snapshot', at: 1, from: '' } };
    const evil = { id: 'c', imported: { name: `${EVIL}/c.snapshot`, at: 1, from: EVIL } };
    assert.deepEqual([file, site, evil, {}, { id: 'd', parents: ['a'] }].map((m) => sourceOf(m)), ['file', '', EVIL, '', '']);
    // A snapshot of what was imported, and the machine's record, say it themselves.
    assert.equal(sourceOf({ id: 'd', parents: ['a'], source: 'file' }), 'file');
    assert.equal(sourceOf({ at: ['d', 'a'], source: 'file' }, []), 'file');
    assert.equal(sourceOf({ at: ['a'], source: '' }, [file]), '');
    // From before they did: the nearest one they come from that does. A file of the prebuilt one's name is a file.
    assert.equal(sourceOf({ at: ['d', 'a'] }, [{ id: 'd', parents: ['a'] }, file]), 'file');
    assert.equal(sourceOf({ at: ['b'] }, [{ id: 'b', imported: { name: 'prebuilt boot snapshot', at: 1 } }]), '');
    assert.equal(sourceOf({ at: ['e'] }, [{ id: 'e', imported: { name: 'e.snapshot', at: 1 } }]), 'file');
    assert.equal(sourceOf({ id: 'f', imported: { name: 'prebuilt boot snapshot', at: 1, from: 'file' } }), 'file');
  },

  'a machine\'s file is a file whatever it says, until a reset that leaves nothing of it'() {
    const site = { source: '', imported: { name: 'prebuilt boot snapshot', at: 1, from: '' } };
    assert.deepEqual(fromFile(site), { source: 'file', imported: { name: 'prebuilt boot snapshot', at: 1, from: 'file' } });
    assert.deepEqual([sourceOf(fromFile(site)), sourceOf(fromFile({ source: '' })), sourceOf(fromFile({}))], ['file', 'file', 'file']);
    const reset = (image) => resetSource({ image, source: 'file' });
    assert.deepEqual([reset({ url: '' }), reset({ url: '', oci: { oci: 'alpine' } }), reset(null)], ['', '', '']);
    assert.deepEqual([reset({ url: '', oci: { oci: 'alpine', cmd: 'x' } }), reset({ url: '', oci: { oci: 'alpine', proxy: 'https://x.test/' } })], ['file', 'file']);
    assert.equal(resetSource({ image: { url: '', oci: { oci: 'alpine', cmd: 'x' } }, source: '' }), '');
  },

  'a copy goes by itself once for what the visitor did on the display, and not without end'() {
    let now = 0;
    const rules = new CopyRules({ allowed: () => true, now: () => now });
    assert.equal(rules.take(), false);
    rules.use();
    assert.deepEqual([rules.take(), rules.take()], [true, false]);
    rules.use();
    rules.started();
    assert.equal(rules.take(), false);
    // Five in ten seconds, a restart of the guest's between them or not.
    const go = () => {
      rules.started();
      rules.use();
      return rules.take();
    };
    now = 1000;
    assert.deepEqual([go(), go(), go(), go(), go()], [true, true, true, true, false]);
    now = 10_000;
    assert.deepEqual([go(), go()], [true, false]);
    now = 11_000;
    assert.equal(go(), true);
    const others = new CopyRules({ allowed: () => false });
    others.use();
    assert.equal(others.take(), false);
  },

  async 'nothing before the display was used, nor after a start or a resume: it waits behind the button'() {
    const p = page();
    await p.guest('rm -rf /');
    assert.deepEqual([p.device, p.lit(), p.button.hidden, p.said.length], ['the visitor\'s own', true, false, 1]);
    assert.match(p.said[0], /the Clipboard button has it/);
    p.clipboard.use();
    await p.guest('copied');
    assert.deepEqual([p.device, p.lit(), window.vmClipboard.copied], ['copied', false, true]);
    // The same said again takes nothing from what the visitor copied elsewhere since.
    p.device = 'an address';
    await p.guest('copied');
    assert.deepEqual([p.device, p.lit()], ['an address', false]);
    await p.guest('another address');
    assert.deepEqual([p.device, p.lit()], ['an address', true]);
    p.clipboard.use();
    p.clipboard.ready(2, () => {});
    await p.guest('after the resume');
    assert.deepEqual([p.device, p.lit()], ['an address', true]);
  },

  async 'another\'s machine: only by the button, which copies what it shows'() {
    const p = page({ allowed: () => false });
    p.clipboard.use();
    await p.guest('one');
    await p.guest('two');
    // (Said once for both.)
    assert.deepEqual([p.device, p.lit(), p.said.length], ['the visitor\'s own', true, 1]);
    p.button.onclick();
    assert.equal(p.part('from-guest').value, 'two');
    assert.match(p.part('note').textContent, /isn't on this device's clipboard yet/);
    // Changed between the reading and the click.
    await p.guest('three');
    assert.equal(p.part('from-guest').value, 'two');
    assert.match(p.part('note').textContent, /something else since/);
    await p.part('copy').onclick();
    assert.deepEqual([p.device, p.lit()], ['two', true]);
    p.dialog.close();
    p.button.onclick();
    await p.part('copy').onclick();
    assert.deepEqual([p.device, p.lit(), p.writes], ['three', false, 2]);
  },

  async 'the browser refuses, or there\'s too much or nothing of it'() {
    const p = page({ focused: false });
    p.clipboard.use();
    await p.guest('text');
    assert.deepEqual([p.device, p.lit()], ['the visitor\'s own', true]);
    p.focused = true;
    for (const text of ['', 'x'.repeat((1 << 20) + 3)]) {
      p.clipboard.use();
      await p.guest(text);
      assert.equal(window.vmClipboard.guest, 'text');
    }
    assert.equal(p.writes, 0);
    await p.guest('y'.repeat(1 << 20));
    assert.equal(p.device.length, 1 << 20);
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
