// The JIT's multiply-adds in each of V8's wasm compilers, and without the CPU's: runs the bare
// programs that have them (test/node/bare.mjs, which compares the JIT with the interpreter) in a
// node of its own for each, as V8 takes these options at its start only. Whether the host's
// multiply-adds round once (web/jit.js `fusedMadd`) must not depend on the compiler.
//
//   node test/node/fma.mjs <zig-out>
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { fusedMadd } from '../../web/jit.js';

const fused = fusedMadd();
const runs = [['--liftoff-only', fused], ['--no-liftoff', fused]];
// x64 has an option to do without; an arm64 CPU always has them.
if (process.arch === 'x64') runs.push(['--no-enable-fma3', false]);

let failed = 0;
for (const [option, want] of runs) {
  const bare = fileURLToPath(new URL('./bare.mjs', import.meta.url));
  const r = spawnSync(process.execPath, [option, bare, process.argv[2] ?? 'zig-out', 'simd,fp16'], { encoding: 'utf8' });
  const ok = r.status === 0 && r.stdout.includes(want ? 'round once' : 'round twice');
  if (!ok) failed++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} node ${option}, multiply-adds ${want ? 'used' : 'emulated'}\n${r.stdout}${r.stderr}`);
}
process.exit(failed ? 1 : 0);
