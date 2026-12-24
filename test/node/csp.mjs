// The page's Content-Security-Policy as built (zig-out/web): every HTML file has it in a <meta>
// before anything it loads, with the hashes of exactly its inline scripts, and the header of the
// service worker (sw.js) and of `wasm-vm serve` say the same, and that nobody may frame the page.
//   node test/node/csp.mjs <zig install prefix, e.g. zig-out>
import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const web = join(process.argv[2] ?? 'zig-out', 'web');
const read = (path) => readFileSync(path, 'utf8');

let failures = 0;
function check(name, ok, detail = '') {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${ok || !detail ? '' : `: ${detail}`}`);
}

// (serve.zig is the source the binary was built from: a header's string has no escapes.)
const header = /^const CSP = "([^"\\]+)";$/m.exec(read(join(web, 'sw.js')))?.[1] ?? '';
const served = /^const csp = "([^"\\]+)";$/m.exec(read(new URL('../../src/cli/serve.zig', import.meta.url)))?.[1];
check('the service worker and wasm-vm serve send the same policy', header !== '' && header === served, `${header}\n${served}`);
check('no site may frame the page', header.endsWith("; frame-ancestors 'none'"), header);
check('only scripts of the page\'s own files, and no eval()', /; script-src 'self' 'wasm-unsafe-eval' 'unsafe-inline';/.test(header), header);

const pages = readdirSync(web, { recursive: true }).filter((f) => /\.html?$/.test(f)).sort();
check('the pages', pages.join() === 'console.html,index.html', pages.join());
for (const page of pages) {
  const html = read(join(web, page));
  // (Comments may name tags.)
  const text = html.replace(/<!--.*?-->/gs, '');
  const policy = /^<!doctype html>\s*<html[^>]*>\s*<head>\s*<meta charset="utf-8">\s*<meta http-equiv="Content-Security-Policy" content="([^"]*)">/.exec(text)?.[1];
  check(`${page}: the policy comes first`, !!policy);
  const scripts = [...text.matchAll(/<script([^>]*)>(.*?)<\/script>/gs)].filter(([, attributes]) => !/\ssrc=/.test(attributes));
  const hashes = scripts.map(([, , script]) => `'sha256-${createHash('sha256').update(script).digest('base64')}'`).join(' ');
  check(`${page}: the policy has the hashes of its ${scripts.length} inline scripts, and is the header's otherwise`,
    policy === header.replace("'unsafe-inline';", `${hashes};`).replace(/; frame-ancestors [^;]*$/, ''), `${policy}\n${hashes}`);
  // (A hash doesn't let them run.)
  check(`${page}: no on...= attributes, no javascript: links`, !/<[^>]*\s(on[a-z]+\s*=|href="?javascript:)/i.test(text));
}

console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
