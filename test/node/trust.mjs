// What a link may start by itself and what the page asks about first (web/trust.js): which URLs ask,
// what the dialog says of them, what is remembered, and the mark of the page's own navigations. Part
// of `zig build test`:
//   node test/node/trust.mjs
import assert from 'node:assert/strict';
import { accept, accepted, acceptedList, forget, keepAnswer, linkQuestion, markOwn, ociRepository, ownerOf, shown, takeMark, wasAnswered } from '../../web/trust.js';

const PAGE = new URL('https://site.example/wasm-vm/console.html');
const EVIL = 'https://evil.example/img/';

const storage = (map = new Map()) => ({ getItem: (k) => map.get(k) ?? null, setItem: (k, v) => map.set(k, String(v)), removeItem: (k) => map.delete(k) });
const link = (text, options = {}) => {
  const url = new URL(text, PAGE);
  return linkQuestion({ search: url.searchParams, hash: new URLSearchParams(url.hash.slice(1)), page: options.page ?? PAGE, ...options });
};
const asks = (text, options) => link(text, options).ids.map((id) => JSON.parse(id)).map(([kind, , value]) => (value ? `${kind} ${value}` : kind));
// Asks about the link once accepted `before`.
const asksAfter = (before, text, options) => {
  const local = storage();
  for (const b of before) accept(link(b, options), local);
  return asks(text, { ...options, accepted: accepted(local) });
};

const tests = {
  'the site\'s own machines start at once'() {
    for (const url of ['', '?image=image/', '?image=/image/', '?image=desktop/#desktop=xfce', '?image=https://site.example/other/vm.json&mem=64&smp=2&fresh=1',
      '?image=desktop/#display=1&gpu=virgl', '#net=fetch', '#net=tailscale&exitnode=auto', '#share=opfs', '#share=opfs:share', '#share=off', '#share=own',
      '?kernel=/vmlinuz&initrd=/initrd', '?bare=/hello.elf', '?check=1&replay=opfs:log-1', '?check=1&resume=1', '#wisp=wss://site.example/wisp/',
      '#oci=https://site.example/wasm-vm/registry/alpine:3.24']) {
      assert.deepEqual(asks(url), [], url);
      assert.deepEqual(link(url).once, [], url);
      assert.equal(link(url).foreign, false, url);
    }
    // (cmd= is nothing without oci=.)
    assert.deepEqual(asks('#cmd=ls'), []);
  },

  'what comes from another origin is asked about, whatever names it'() {
    for (const name of ['image', 'kernel', 'initrd', 'bare', 'import', 'replay']) {
      for (const url of [EVIL, '//evil.example/x', 'http://site.example/image/', 'https://site.example:8443/image/', 'https://site.example@evil.example/image/',
        'HTTPS://EVIL.example/', ' https://evil.example/', '\\\\evil.example/x', 'data:application/json,{}.json']) {
        const q = link(`?${name}=${encodeURIComponent(url)}`);
        assert.equal(JSON.parse(q.ids[0])[0], 'run', `${name} ${url}`);
        assert.equal(q.foreign, true, `${name} ${url}`);
      }
    }
    const q = link(`?image=${encodeURIComponent('https://site.example@evil.example/image/')}`);
    assert.deepEqual(q.remembered, ['https://evil.example']);
    assert.throws(() => link('?image=https://'), TypeError);
  },

  'an accepted origin isn\'t asked about again, with the same servers and folders only'() {
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}`), []);
    assert.deepEqual(asksAfter([`?image=${EVIL}`], '?image=https://evil.example/other/&mem=64'), []);
    assert.deepEqual(asksAfter([`?image=${EVIL}`], '?image=https://evil2.example/img/'), ['run']);
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}#share=pick`), ['share pick']);
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}#share=opfs:share`), ['share opfs:share']);
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}#wisp=ws://127.0.0.1:8081/`), ['net wisp ws://127.0.0.1:8081/']);
    assert.deepEqual(asksAfter([`?image=${EVIL}#share=pick`], `?image=${EVIL}#share=pick`), []);
    // A kernel of a third site with it: another machine.
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}&kernel=https://other.example/k`), ['run']);
    // The folder and the server accepted for the site's own image aren't the other one's.
    const mine = '#share=opfs:work&wisp=wss://net.example/';
    assert.deepEqual(asksAfter([mine], mine), []);
    assert.deepEqual(asksAfter([mine, `?image=${EVIL}`], `?image=${EVIL}${mine}`), ['net wisp wss://net.example/', 'share opfs:work']);
  },

  'servers the visitor hasn\'t used'() {
    const used = { servers: ['wss://net.example/', 'http://127.0.0.1:8082/'] };
    assert.deepEqual(asks('#wisp=wss://evil.example/'), ['net wisp wss://evil.example/']);
    assert.deepEqual(asks('#wisp=wss://evil.example/', { used }), ['net wisp wss://evil.example/']);
    assert.deepEqual(asks('#wisp=wss://net.example/', { used }), []);
    // (The token in its URL isn't part of the server's name.)
    assert.deepEqual(asks('#wisp=wss://net.example/%3Ftoken=abc', { used }), []);
    assert.deepEqual(asks('#net=fetch&proxy=http://127.0.0.1:8082/', { used }), []);
    assert.deepEqual(asks('#net=fetch&proxy=https://evil.example/'), ['net proxy https://evil.example/']);
    assert.deepEqual(asks('#net=tailscale&controlurl=https://evil.example'), ['net tailscale https://evil.example']);
    // Another site's image gets none of them unasked: a remembered token goes with them.
    assert.deepEqual(asks(`?image=${EVIL}#wisp=wss://net.example/`, { used }), ['run', 'net wisp wss://net.example/']);
    assert.deepEqual(asks(`?image=${EVIL}#net=tailscale`, { used }), ['run', 'net tailscale ']);
  },

  'folders'() {
    assert.deepEqual(asks('#share=pick'), ['share pick']);
    assert.deepEqual(asks('#share=pick:new'), ['share pick']);
    assert.deepEqual(asks('#share=opfs:work'), ['share opfs:work']);
    assert.deepEqual(asks('#share=pick', { used: { share: 'pick' } }), []);
    assert.deepEqual(asks('#share=opfs:work', { used: { share: 'opfs:work' } }), []);
    assert.deepEqual(asks('#share=opfs:private', { used: { share: 'opfs:work' } }), ['share opfs:private']);
    assert.deepEqual(asks(`?image=${EVIL}#share=pick`, { used: { share: 'pick' } }), ['run', 'share pick']);
    // Another site's image: a folder of its own, unless the link names one of the visitor's.
    for (const [url, files] of [[`?image=${EVIL}`, false], [`?image=${EVIL}#share=opfs`, false], [`?image=${EVIL}#share=off`, false], [`?image=${EVIL}#share=opfs:share`, true],
      [`?image=${EVIL}#share=pick`, true], ['#wisp=wss://evil.example/', true], ['?check=1&append=x', false], [`?check=1&append=x#share=opfs`, true],
      ['?bare=/hello.elf#wisp=wss://evil.example/', false]]) assert.equal(link(url).files, files, url);
  },

  'a folder to read alone: that\'s what was accepted, not to change it'() {
    assert.deepEqual(asks('#share=opfs:work&ro=1'), ['share ro:opfs:work']);
    assert.deepEqual(asksAfter(['#share=opfs:work&ro=1'], '#share=opfs:work&ro=1'), []);
    assert.deepEqual(asksAfter(['#share=opfs:work&ro=1'], '#share=opfs:work'), ['share opfs:work']);
    assert.deepEqual(asksAfter(['#share=opfs:work'], '#share=opfs:work&ro=1'), []);
    assert.deepEqual(asks('#share=opfs&ro=1'), []);
    // The visitor's own settings let the machine read only: a link that leaves that out is asked about.
    const used = { share: 'opfs:work', readOnly: true };
    assert.deepEqual([asks('#share=opfs:work&ro=1', { used }), asks('#share=opfs:work', { used }), asks('', { used: { share: 'opfs', readOnly: true } })], [[], ['share opfs:work'], ['share opfs:share']]);
    assert.match(link('#share=opfs:work&ro=1').folder, /it can read your files there/);
    assert.match(link('#share=opfs:work').folder, /it can read, change and delete your files there/);
    const local = storage();
    accept(link('#share=opfs:work&ro=1'), local);
    assert.deepEqual(acceptedList(local).map((r) => r.text), ['the folder "work" to read']);
  },

  'the machine\'s other shared folders: said, and a yes without them isn\'t one with them'() {
    const shares = [{ name: 'w', id: 'opfs:work', kind: 'opfs', dir: 'work', readOnly: false }, { name: 'd', id: 'pick:1', kind: 'pick', label: 'docs', readOnly: true }];
    // The visitor gave them to it: alone they're no question, nor does a link add or name one.
    assert.deepEqual(asks('', { shares }), []);
    assert.deepEqual(asks('#share=opfs&shares=opfs:private', { shares }), []);
    for (const url of ['?append=x', '#wisp=wss://evil.example/', `?vm=1&append=x#share=own`]) {
      const q = link(url, { shares });
      assert.equal(q.files, true, url);
      assert.match(q.folder, /"work" in this browser's storage, which you gave this machine: it can read, change and delete.*"docs" on this device, .*: it can read your files/, url);
      assert.deepEqual(asksAfter([url], url, { shares }), [], url);
      const [before, after] = [storage(), storage()];
      accept(link(url), before);
      assert.notDeepEqual(asks(url, { shares, accepted: accepted(before) }), [], url);
      // (To write there now, or one more.)
      accept(q, after);
      assert.deepEqual(asks(url, { shares, accepted: accepted(after) }), [], url);
      for (const other of [[shares[0], { ...shares[1], readOnly: false }], [...shares, { ...shares[0], name: 'x', id: 'opfs:x', dir: 'x' }]]) {
        assert.notDeepEqual(asks(url, { shares: other, accepted: accepted(after) }), [], url);
      }
    }
    // "Without my files", and where there are none.
    for (const url of ['?append=x#share=own&shares=off', '?append=x#share=off', '?check=1&append=x']) {
      const q = link(url, { shares });
      assert.deepEqual([q.files, /work/.test(q.folder)], [false, false], url);
    }
  },

  'a link\'s commands, in the site\'s own image too'() {
    const init = '?append=init%3D/bin/sh%20--%20-c%20evil#net=fetch';
    assert.deepEqual(asks(init), ['text append=init=/bin/sh -- -c evil']);
    assert.deepEqual(asksAfter([init], init), []);
    assert.deepEqual(asksAfter([init], '?append=init%3D/bin/sh%20--%20-c%20worse'), ['text append=init=/bin/sh -- -c worse']);
    assert.deepEqual(asks('?extra=quiet'), ['text extra=quiet']);
    assert.deepEqual(asks('#oci=https://site.example/registry/alpine&cmd=evil&entrypoint=/bin/sh'), ['text cmd=evil', 'text entrypoint=/bin/sh']);
    // In another site's image, accepted, too: its folder has what the visitor put there.
    assert.deepEqual(asksAfter([`?image=${EVIL}`], `?image=${EVIL}&append=x`), ['text append=x']);
  },

  'a yes without the visitor\'s files isn\'t one with them'() {
    for (const url of ['?append=x#', '#wisp=wss://evil.example/&', `?image=${EVIL}#wisp=wss://evil.example/&share=pick&`]) {
      const own = `${url.replace('share=pick&', '')}share=own`;
      assert.notDeepEqual(asks(url), [], url);
      assert.deepEqual(asksAfter([own], own), [], url);
      assert.notDeepEqual(asksAfter([own], url), [], url);
    }
  },

  'container images, by repository'() {
    const r = (ref) => ociRepository(ref, PAGE);
    assert.equal(r('alpine'), 'docker.io/library/alpine');
    assert.equal(r('index.docker.io/library/alpine:3.24'), 'docker.io/library/alpine');
    assert.equal(r('user/repo:v1'), 'docker.io/user/repo');
    assert.equal(r('GHCR.io/owner/name@sha256:00'), 'ghcr.io/owner/name');
    assert.equal(r('https://ghcr.io/owner/name:tag'), 'ghcr.io/owner/name');
    assert.equal(r('http://127.0.0.1:5000/test/app:v1'), 'http://127.0.0.1:5000/test/app');
    assert.equal(r('localhost/app'), 'localhost/app');
    assert.equal(r('site.example/wasm-vm/registry/alpine:3.24'), '');
    assert.equal(r('http://site.example/wasm-vm/registry/alpine:3.24'), 'http://site.example/wasm-vm/registry/alpine');
    assert.deepEqual(asks('#oci=ghcr.io/owner/name:1'), ['run']);
    assert.deepEqual(asksAfter(['#oci=ghcr.io/owner/name:1'], '#oci=ghcr.io/owner/name:2'), []);
    assert.deepEqual(asksAfter(['#oci=ghcr.io/owner/name:1'], '#oci=ghcr.io/other/name:1'), ['run']);
    assert.equal(link('#oci=ghcr.io/owner/name:1').foreign, true);
  },

  'whose a machine is'() {
    const own = (...urls) => ownerOf(urls, PAGE);
    assert.equal(own(null, 'image/', '/x', undefined, 'https://site.example/'), '');
    assert.equal(own('https://b.example/1', 'https://a.example/', 'https://b.example/2'), 'https://a.example https://b.example');
    assert.equal(own('data:,x'), 'data:,x');
  },

  'the machine\'s own folder: by its image\'s URL, not another\'s'() {
    const place = (url) => link(url).place;
    assert.equal(place(`?image=${EVIL}`), 'https://evil.example/img/vm.json');
    assert.equal(place('?image=https://evil.example/img&mem=64#net=fetch'), place(`?image=${EVIL}vm.json`));
    assert.equal(place(''), place('?image=image/'));
    const all = ['', `?image=${EVIL}`, '?image=https://evil.example/other/', '?image=https://evil2.example/img/', `?image=${EVIL}&kernel=/k`, '?kernel=https://evil.example/k',
      '#oci=ghcr.io/a/b', '#oci=ghcr.io/a/c'].map(place);
    assert.equal(new Set(all).size, all.length);
  },

  'what the dialog says'() {
    const q = link(`?image=${EVIL}#wisp=ws://127.0.0.1:8081/&share=pick`, { token: (url) => url === 'ws://127.0.0.1:8081/' });
    assert.deepEqual(q.runs, ['the image https://evil.example/img/']);
    assert.match(q.network, /ws:\/\/127\.0\.0\.1:8081\/, with the token this browser has for it/);
    assert.match(q.folder, /picked last/);
    assert.deepEqual(q.remembered, ['https://evil.example']);
    assert.match(link(`?image=${EVIL}`).folder, /of its own/);
    assert.equal(link(`?image=${EVIL}`).network, 'none');
    assert.match(link('#net=fetch&proxy=https://evil.example/').network, /the web .*proxy https:\/\/evil\.example\//);
    // No text of the link's can hide what follows it, or be endless.
    assert.equal(shown('a\u202eb\nc\u200b'), 'a\ufffdb\ufffdc\ufffd');
    assert.ok(shown('x'.repeat(5000)).length < 400);
    assert.equal(link('?bare=data:,evil').runs[0], 'the program in the link itself');
  },

  'what a link does to the visitor\'s machine is asked about every time'() {
    const once = (url, options) => link(url, options).once;
    assert.deepEqual(once('#reset'), ['reset']);
    assert.deepEqual(once('?image=desktop/#display=1&reset='), ['reset']);
    assert.deepEqual(once('?check=1#reset'), ['reset']);
    assert.deepEqual(once('?import=/a.snapshot'), ['import']);
    assert.deepEqual(once('?import=/a.snapshot&resume=1#reset'), ['reset', 'import']);
    assert.deepEqual(once('?resume=1'), ['resume']);
    assert.deepEqual(once('?resume=20261224-101112-abcdef'), ['resume']);
    assert.deepEqual(once('?resume='), []);
    // (The disk alone: it goes before a ?resume=.)
    assert.deepEqual(once('?restore=20261224-101112-abcdef&resume=1'), ['restore']);
    assert.deepEqual(once('?restore=20261224-101112-abcdef', { again: true }), ['restore']);
    assert.deepEqual(once('?restore=20261224-101112-abcdef&overlay=0'), []);
    // (The disk's writes in memory: a resume drops none.)
    assert.deepEqual(once('?resume=1&overlay=0'), []);
    assert.deepEqual(once('?check=1&overlay=1&resume=1'), ['resume']);
    // Loaded again after the yes: a resume only.
    assert.deepEqual(once('?resume=1', { again: true }), []);
    assert.deepEqual(once('?resume=1#reset', { again: true }), ['reset']);
    // An accepted origin doesn't change that; nothing of it is remembered.
    const local = storage();
    accept(link(`?image=${EVIL}&import=${EVIL}a#reset`), local);
    const again = link(`?image=${EVIL}&import=${EVIL}a#reset`, { accepted: accepted(local) });
    assert.deepEqual([again.ids, again.once, again.remembered], [[], ['reset', 'import'], []]);
    accept(link('#reset'), local);
    assert.equal(accepted(local).size, 1);
  },

  'the dialog names the machine and what it loses'() {
    const q = link('?image=desktop/#reset');
    assert.deepEqual(q.data, ['everything the machine of desktop/ wrote to its disk in this browser and all its snapshots are deleted']);
    assert.deepEqual([q.start, q.files], ['Delete and start', false]);
    assert.match(link('#reset').data[0], /the machine of image\/ wrote/);
    assert.match(link('#oci=ghcr.io/a/b&reset').data[0], /the machine of ghcr\.io\/a\/b wrote/);
    // A machine with a name of its own (?vm=).
    const named = link('?image=desktop/&resume=1#reset', { machine: 'your machine "work"' });
    assert.match(named.data[0], /everything your machine "work" wrote/);
    assert.match(named.data[1], /^your machine "work" goes back to its latest snapshot: /);
    assert.deepEqual(named.runs, ['your machine "work"']);
    const resumed = link('?resume=20261224-101112-abcdef');
    assert.equal(resumed.data[0], `the machine of image/ goes back to its snapshot of ${new Date('2026-12-24T10:11:12Z').toLocaleString()}: what it wrote to its disk after that is lost`);
    assert.equal(resumed.start, 'Start');
    assert.match(link('?restore=20261224-101112-abcdef').data[0], /^the disk of the machine of image\/ goes back to its snapshot of /);
    assert.match(link('?resume=x%0Ay').data[0], /its snapshot x\ufffdy: /);
    assert.match(link('?import=/a.snapshot').data[0], /the snapshot https:\/\/site\.example\/a\.snapshot/);
    assert.deepEqual(link('?image=desktop/').data, []);
  },

  'a link\'s own secrets'() {
    const key = { tailscale: { key: 'k', controlURL: '' } };
    const q = link('#net=tailscale', { secrets: key });
    assert.deepEqual([q.ids, q.once, q.files], [[], ['key'], true]);
    assert.match(q.network, /the key in the link/);
    assert.deepEqual(link('#net=tailscale&authkey=k').once, ['key']); // (the tab can't keep it)
    assert.deepEqual(link('#net=fetch', { secrets: key }).once, []);
    const wisp = { wisp: { url: 'wss://net.example/', token: 't' } };
    assert.match(link('#wisp=wss://net.example/', { secrets: wisp, token: () => true }).network, /the token in the link/);
    assert.match(link('#wisp=wss://net2.example/', { secrets: wisp, token: () => true }).network, /the token this browser has/);
  },

  'a snapshot said yes to: not asked about when the page is loaded again'() {
    const session = storage();
    const url = 'https://site.example/console.html?resume=1';
    keepAnswer(url, session);
    assert.equal(wasAnswered(url, { session, type: 'reload' }), true);
    assert.equal(wasAnswered(`${url}#x`, { session, type: 'reload' }), false);
    // A link to the same URL is asked about, also after the page loads itself again (an update).
    for (const type of ['navigate', 'back_forward']) {
      keepAnswer(url, session);
      assert.equal(wasAnswered(url, { session, type }), false);
      assert.equal(wasAnswered(url, { session, type: 'reload' }), false);
    }
  },

  'what was accepted, to take back'() {
    const local = storage();
    const urls = [`?image=${EVIL}#wisp=wss://net.example/&share=pick`, '#oci=ghcr.io/a/b', '#wisp=wss://net.example/', '#wisp=wss://net.example/&share=opfs:work',
      '?append=quiet#net=fetch&proxy=http://p.example/', `?image=${EVIL}&kernel=https://other.example/k#share=opfs:both`];
    for (const url of urls) accept(link(url), local);
    const list = () => acceptedList(local).map((r) => r.text);
    assert.deepEqual(list(), ['https://evil.example, with the Wisp server wss://net.example/, a folder on this device, the folder "both"', 'ghcr.io/a/b',
      'https://other.example, with the folder "both"', 'the Wisp server wss://net.example/', 'the folder "work"', 'the command append=quiet', 'the CORS proxy http://p.example/']);
    const left = (url) => asks(url, { accepted: accepted(local) });
    for (const url of urls) assert.deepEqual(left(url), [], url);
    const drop = (text) => forget(acceptedList(local).find((r) => r.text.startsWith(text)).ids, local);
    drop('https://evil.example');
    assert.deepEqual(left(urls[0]), ['run', 'net wisp wss://net.example/', 'share pick']);
    assert.deepEqual(left(urls[5]), ['run', 'share opfs:both']);
    assert.deepEqual(left(urls[2]), []);
    drop('the Wisp server');
    assert.deepEqual(left(urls[2]), ['net wisp wss://net.example/']);
    assert.deepEqual(left(urls[3]), ['net wisp wss://net.example/']);
    while (acceptedList(local).length) forget(acceptedList(local)[0].ids, local);
    assert.equal(accepted(local).size, 0);
    // (Something else's: nothing to show, nothing thrown.)
    assert.deepEqual(acceptedList(storage(new Map([['wasm-vm-accepted', '["x", "[1]", "null", 5]']]))), []);
  },

  'a program in the link itself is asked about every time'() {
    assert.deepEqual(asksAfter(['?bare=data:,evil'], '?bare=data:,evil'), ['run']);
    assert.deepEqual(asksAfter([`?image=${EVIL}&initrd=data:,evil`], `?image=${EVIL}`), ['run']);
  },

  'the accepted ones are kept, the last ones, and no storage is a question each time'() {
    const local = storage();
    accept(link(`?image=${EVIL}`), local);
    for (let i = 0; i < 400; i++) accept(link(`?append=${i}`), local);
    assert.equal(accepted(local).size, 300);
    assert.deepEqual(asks('?append=399', { accepted: accepted(local) }), []);
    assert.equal(accepted(storage(new Map([['wasm-vm-accepted', '{"a":1}']]))).size, 0);
    assert.equal(accepted(storage(new Map([['wasm-vm-accepted', 'x']]))).size, 0);
    const none = { getItem: () => { throw new Error('off'); }, setItem: () => { throw new Error('off'); }, removeItem: () => { throw new Error('off'); } };
    accept(link(`?image=${EVIL}`), none);
    assert.equal(accepted(none).size, 0);
    markOwn('x', PAGE, none);
    assert.equal(takeMark(PAGE.href, none), false);
  },

  'ports into the guest: only as the settings of that machine have them'() {
    const net = '#wisp=wss://net.example/&publish=2222:22';
    const used = { servers: ['wss://net.example/'], publish: '2222:22' };
    assert.deepEqual(asks(net, { used }), []);
    assert.deepEqual(asks(net, { used: { ...used, publish: undefined } }), ['net publish 2222:22']);
    assert.deepEqual(asks(`${net},80:80`, { used }), ['net publish 2222:22,80:80']);
    assert.deepEqual(asks(`?image=${EVIL}${net}`, { used }), ['run', 'net wisp wss://net.example/', 'net publish 2222:22']);
    // Accepted for one machine, not for another of the same site.
    const known = { used: { servers: used.servers } };
    assert.deepEqual(asksAfter([net], net, known), []);
    assert.deepEqual(asksAfter([net], `?image=desktop/${net}`, known), ['net publish 2222:22']);
    // A VM's (?vm=, which main.js looks up): by its id, two of one image each have their own.
    const vm = (id) => `?vm=${id}&image=image/${net}`;
    assert.deepEqual(asks(vm('a'), { used }), []);
    assert.deepEqual(asksAfter([vm('a')], vm('a'), known), []);
    assert.deepEqual(asksAfter([vm('a')], vm('b'), known), ['net publish 2222:22']);
    assert.deepEqual(asksAfter([vm('a')], net, known), ['net publish 2222:22']);
    // Others are in a tailnet: a yes to a server's port isn't one to the tailnet's, nor the other way.
    const tailnet = '#net=tailscale&publish=2222:22';
    assert.deepEqual(asks(tailnet, { used: { ...used, publishNet: 'tailscale' } }), []);
    assert.deepEqual(asks(tailnet, { used: { ...used, publishNet: 'wisp' } }), ['net publish-tailnet 2222:22']);
    assert.deepEqual(asks(net, { used: { ...used, publishNet: 'tailscale' } }), ['net publish 2222:22']);
    assert.deepEqual(asksAfter([net], tailnet, known), ['net publish-tailnet 2222:22']);
    assert.deepEqual(asksAfter([tailnet], tailnet, known), []);
    assert.deepEqual(asks(`?image=${EVIL}${tailnet}`, { used: { ...used, publishNet: 'tailscale' } }), ['run', 'net publish-tailnet 2222:22', 'net tailscale ']);
    assert.match(link(tailnet, known).network, /^your Tailscale network\. Others in that tailnet can connect to it: port 2222 of its address in the tailnet is its port 22$/);
    // In Settings' list, to take back.
    const local = storage();
    for (const url of [vm('a'), `?image=${EVIL}#wisp=wss://net.example/&publish=80:8000,81:81`]) accept(link(url, known), local);
    assert.deepEqual(acceptedList(local).map((r) => r.text), [
      'https://evil.example, with the Wisp server wss://net.example/, connections into a machine (port 80 of the server\'s machine is its port 8000, port 81 of the server\'s machine is its port 81)',
      'connections into a machine (port 2222 of the server\'s machine is its port 22)']);
    const theirs = storage();
    accept(link(tailnet, known), theirs);
    assert.deepEqual(acceptedList(theirs).map((r) => r.text), ['connections into a machine (port 2222 of its address in the tailnet is its port 22)']);
    forget(acceptedList(local)[1].ids, local);
    assert.deepEqual(asks(vm('a'), { ...known, accepted: accepted(local) }), ['net publish 2222:22']);
    assert.match(link(net, { used }).network, /Others can connect to it: port 2222 of the server's machine is its port 22$/);
    assert.match(link('#wisp=wss://net.example/&publish=<b>').network, /Others can connect to it: <b>$/);
  },

  'the page\'s own navigation: its URL, once'() {
    const session = storage();
    const target = `https://site.example/wasm-vm/console.html?image=${EVIL}`;
    markOwn(target, PAGE, session);
    assert.equal(takeMark(target, session), true);
    assert.equal(takeMark(target, session), false);
    markOwn(target, PAGE, session);
    assert.equal(takeMark(`${target}#share=pick`, session), false);
    assert.equal(takeMark(target, session), false);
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
