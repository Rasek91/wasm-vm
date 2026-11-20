// Spike driver: builds everything, serves spike/web with COOP/COEP, runs headless Chrome on
// bench.html and collects the JSON the page POSTs back.
//
//   node spike/run.mjs [--suites=a,b,...] [--js-flags="--no-liftoff"] [--out=name] [--chrome=path]
import { execFileSync, spawn } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { extname, join } from 'node:path';
import { gzipSync } from 'node:zlib';

const root = new URL('.', import.meta.url).pathname;
const web = join(root, 'web');
const gen = join(web, 'gen');
const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...v] = a.replace(/^--/, '').split('=');
  return [k, v.join('=') || true];
}));

function sh(cmd, argv, opts = {}) {
  return execFileSync(cmd, argv, { stdio: ['ignore', 'pipe', 'inherit'], ...opts }).toString();
}

// build
mkdirSync(gen, { recursive: true });
const sizes = {};
for (const opt of ['ReleaseSmall', 'ReleaseFast']) {
  const prefix = join(root, 'zig', 'zig-out', opt);
  sh('zig', ['build', `-Doptimize=${opt}`, '--prefix', prefix], { cwd: join(root, 'zig') });
  for (const m of [32, 64]) {
    const file = join(prefix, 'web', `spike${m}.wasm`);
    const bytes = readFileSync(file);
    sizes[`zig${m}-${opt}`] = { bytes: bytes.length, gzip: gzipSync(bytes, { level: 9 }).length };
    if (opt === 'ReleaseFast') copyFileSync(file, join(gen, `spike${m}.wasm`));
  }
}
const goEnv = { ...process.env, GOOS: 'js', GOARCH: 'wasm' };
sh('go', ['build', '-trimpath', '-o', join(gen, 'spike_go.wasm'), '.'], { cwd: join(root, 'go'), env: goEnv });
sh('go', ['build', '-trimpath', '-ldflags=-s -w', '-o', join(gen, 'spike_go_stripped.wasm'), '.'], { cwd: join(root, 'go'), env: goEnv });
for (const f of ['spike_go.wasm', 'spike_go_stripped.wasm']) {
  const bytes = readFileSync(join(gen, f));
  sizes[f.replace('.wasm', '')] = { bytes: bytes.length, gzip: gzipSync(bytes, { level: 9 }).length };
}
const goroot = sh('go', ['env', 'GOROOT']).trim();
copyFileSync(join(goroot, 'lib', 'wasm', 'wasm_exec.js'), join(gen, 'wasm_exec.js'));
for (const p of ['alu', 'mem']) {
  const obj = join(gen, `${p}.o`);
  sh('zig', ['cc', '-target', 'aarch64-freestanding', '-c', join(root, 'guest', `${p}.S`), '-o', obj]);
  sh('zig', ['objcopy', '-O', 'binary', '-j', '.text', obj, join(gen, `${p}.bin`)]);
  rmSync(obj);
}

const env = {
  cpu: sh('sh', ['-c', "lscpu | sed -n 's/^Model name: *//p'"]).trim(),
  cores: Number(sh('nproc', ['--all']).trim()),
  free: sh('free', ['-m']).trim(),
  chrome: sh(args.chrome || 'google-chrome', ['--version']).trim(),
  zig: sh('zig', ['version']).trim(),
  go: sh('go', ['version']).trim(),
  kernel: sh('uname', ['-r']).trim(),
  jsFlags: args['js-flags'] || '',
  sizes,
};

// serve
const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.wasm': 'application/wasm', '.bin': 'application/octet-stream' };
let finish;
const done = new Promise((resolve) => { finish = resolve; });
const server = createServer((req, res) => {
  const headers = {
    'Cross-Origin-Opener-Policy': 'same-origin',
    'Cross-Origin-Embedder-Policy': 'require-corp',
    'Cross-Origin-Resource-Policy': 'same-origin',
    'Cache-Control': 'no-store',
  };
  if (req.method === 'POST') {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      res.writeHead(204, headers).end();
      if (req.url === '/log') console.log('[page]', body);
      if (req.url === '/done') finish(JSON.parse(body));
    });
    return;
  }
  const path = join(web, decodeURIComponent(new URL(req.url, 'http://x').pathname));
  try {
    if (!path.startsWith(web) || !statSync(path).isFile()) throw new Error('not found');
    res.writeHead(200, { ...headers, 'Content-Type': types[extname(path)] || 'application/octet-stream' });
    res.end(readFileSync(path));
  } catch {
    res.writeHead(404, headers).end();
  }
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const url = `http://127.0.0.1:${server.address().port}/bench.html?suites=${args.suites || ''}`;
console.log('serving', url);

const profile = mkdtempSync(join(tmpdir(), 'spike-chrome-'));
const chromeArgs = [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
  `--user-data-dir=${profile}`,
];
if (args['js-flags']) chromeArgs.push(`--js-flags=${args['js-flags']}`);
const chrome = spawn(args.chrome || 'google-chrome', [...chromeArgs, url], { stdio: 'ignore' });
const timeout = setTimeout(() => finish({ error: 'timeout' }), Number(args.timeout || 1800) * 1000);
const results = await done;
clearTimeout(timeout);
const exited = new Promise((resolve) => chrome.on('exit', resolve));
chrome.kill();
await exited;
server.close();
try {
  rmSync(profile, { recursive: true, force: true });
} catch {
  // chrome helpers may still be writing
}

const outDir = join(root, 'results');
mkdirSync(outDir, { recursive: true });
const out = join(outDir, `${args.out || 'results'}.json`);
writeFileSync(out, JSON.stringify({ env, results }, null, 1));
console.log('wrote', out);
process.exit(0);
