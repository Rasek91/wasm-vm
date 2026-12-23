// Where the page's OCI pull (web/oci-worker.js, with the installed ocipull.wasm) sends the
// credentials of #oci=...&auth=: to the token endpoint the registry's own challenge names, on
// another host too, and not to one named by a host the registry redirects to. The registry and the
// other host are two servers here; node's fetch() follows redirects as the browser's does.
//   node test/node/oci-credentials.mjs <zig install prefix, e.g. zig-out>
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const prefix = process.argv[2] ?? 'zig-out';
const seen = [];
const origins = [];
let redirect = false; // the registry redirects manifests to the other host

const servers = [0, 1].map((which) => createServer((request, response) => {
  const path = request.url.split('?')[0];
  const { authorization = '-' } = request.headers;
  seen.push(`${which}${path} ${authorization}`);
  if (path === '/token') return response.end('{"token":"t"}');
  if (which === 0 && redirect) return response.writeHead(302, { Location: `${origins[1]}/m` }).end();
  if (authorization === 'Bearer t') return response.writeHead(404).end();
  return response.writeHead(401, { 'WWW-Authenticate': `Bearer realm="${origins[1]}/token"` }).end();
}));
for (const s of servers) {
  await new Promise((done) => s.listen(0, '127.0.0.1', done));
  origins.push(`http://127.0.0.1:${s.address().port}`);
}

// What the worker has in the browser: files by fetch(), OPFS (empty), its messages.
const httpFetch = globalThis.fetch;
globalThis.fetch = async (url, init) =>
  String(url).startsWith('file:') ? new Response(readFileSync(fileURLToPath(url))) : httpFetch(url, init);
const directory = {
  getDirectoryHandle: async () => directory,
  getFileHandle: async () => { throw new DOMException('none', 'NotFoundError'); },
};
Object.defineProperty(globalThis, 'navigator', { value: { onLine: true, storage: { getDirectory: async () => directory } } });
let answered;
globalThis.postMessage = (message) => message.type !== 'progress' && answered(message);
globalThis.onmessage = null;
await import(pathToFileURL(resolve(prefix, 'web/oci-worker.js')));

async function pull() {
  seen.length = 0;
  const answer = new Promise((done) => { answered = done; });
  globalThis.onmessage({ data: { ref: `${origins[0]}/a:v1`, auth: { user: 'user', secret: 'pass' }, options: {} } });
  return (await answer).message;
}

let failures = 0;
function check(name, ok, detail) {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${ok ? '' : `: ${detail}`}`);
}

const manifest = '/v2/a/manifests/v1';
let message = await pull();
check('the registry\'s token endpoint, on another host, gets the credentials',
  seen.join() === [`0${manifest} -`, '1/token Basic dXNlcjpwYXNz', `0${manifest} Bearer t`].join() && /not found/.test(message),
  `${seen.join()}; ${message}`);
redirect = true;
message = await pull();
check('a host the registry redirects to doesn\'t name one',
  seen.join() === [`0${manifest} -`, '1/m -'].join() && message.includes(`redirects the tag to ${origins[1]}, which wants credentials`),
  `${seen.join()}; ${message}`);

for (const s of servers) s.close();
console.log(failures ? `${failures} failed` : 'all passed');
process.exit(failures ? 1 : 0);
