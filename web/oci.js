// The page's OCI pull: #oci=<ref> boots an image pulled straight from a registry that allows CORS,
// with the kernel and initramfs of the page's image (or ?kernel= and ?initrd=). The pull and the
// build run in oci-worker.js (ocipull.wasm); the disk they make (the one `wasm-vm image --oci`
// would make) is kept in OPFS and read from there by vCPU 0's worker, and the image's /init gets
// what to run as a cpio archive appended to the initramfs (/container/, as `wasm-vm image --oci`
// puts it into its initramfs).
//
// Fragment parameters: oci=<ref> (name[:tag] or name@sha256:<digest>, a registry first if not
// Docker Hub, http:// before it for a registry without TLS), cmd=<command>, entrypoint=<command>
// (JSON arrays of strings, or text for /bin/sh -c), shell=1 (/bin/sh instead), pull=1 (resolve
// the tag again, though it was before), max=<MiB> (the most layer data to build, compressed and
// unpacked; default 1536), auth=<user>:<token> (credentials for the registry; auth=<user> or a bare
// auth: the page asks for them when the registry wants some).
//
// The credentials: `takeAuth` takes them out of the URL before anything else reads it (the address
// bar, the history entry, a reload and the URLs the page makes from its own, ?resume= or a
// replay's, don't have them then), and they go to the pull's worker only, in memory, for that
// pull: never into OPFS, the check-mode input log, the console or a message.

// The OCI options from the URL fragment's parameters, or null without #oci=.
export function ociOptions(params) {
  const ref = params.get('oci');
  if (ref === null) return null;
  if (!ref) throw new Error('#oci= needs an image reference, e.g. #oci=ghcr.io/owner/name:tag');
  const max = params.has('max') ? Number(params.get('max')) : 0;
  if (!(Number.isInteger(max) && max >= 0 && max < 4096)) throw new Error(`#max= must be MiB, under 4096, not ${params.get('max')}`);
  const shell = params.get('shell') === '1';
  if (shell && params.has('entrypoint')) throw new Error('#oci=...&shell=1 and &entrypoint= exclude each other');
  return {
    ref,
    max,
    refresh: params.get('pull') === '1',
    options: { cmd: params.get('cmd'), entrypoint: params.get('entrypoint'), shell },
  };
}

// The credentials of the URL fragment's `auth` (null: none), taken out of the URL (the fragment's
// other parameters stay as they were). { user, secret } (secret null: to be asked for).
export function takeAuth() {
  const parts = location.hash.slice(1).split('&');
  const at = parts.findIndex((p) => p === 'auth' || p.startsWith('auth='));
  if (at < 0) return null;
  // (Not URLSearchParams: a token's '+' would be a space.)
  let value = parts[at].slice(5);
  try {
    value = decodeURIComponent(value);
  } catch {}
  for (let i = parts.length - 1; i >= 0; i--) if (parts[i] === 'auth' || parts[i].startsWith('auth=')) parts.splice(i, 1);
  const rest = parts.filter((p) => p !== '').join('&');
  history.replaceState(history.state, '', `${location.pathname}${location.search}${rest ? `#${rest}` : ''}`);
  const colon = value.indexOf(':');
  return colon >= 0 ? { user: value.slice(0, colon), secret: value.slice(colon + 1) } : { user: value, secret: null };
}

// Asks for the user name and token for `name`'s registry (index.html's form): { user, secret },
// or null if cancelled.
export function askAuth(name, user = '') {
  const form = document.getElementById('auth');
  const userInput = document.getElementById('auth-user');
  const secretInput = document.getElementById('auth-secret');
  document.getElementById('auth-what').textContent = `${name} wants credentials (they stay in this page, for this pull):`;
  userInput.value = user;
  secretInput.value = '';
  form.hidden = false;
  (user ? secretInput : userInput).focus();
  return new Promise((resolve) => {
    const done = (answer) => {
      form.hidden = true;
      secretInput.value = '';
      form.onsubmit = null;
      document.getElementById('auth-cancel').onclick = null;
      resolve(answer);
    };
    form.onsubmit = (e) => {
      e.preventDefault();
      done({ user: userInput.value, secret: secretInput.value });
    };
    document.getElementById('auth-cancel').onclick = () => done(null);
  });
}

// Pulls (or finds in OPFS) the image and builds its disk: { name, digest, cached, disk (vm.json's
// disk, with the pack's path and slots), cpio (/container/), requests, downloaded, ... }.
// `pin`: the digest to pull instead of the tag's (a replay's). `auth`: takeAuth's credentials;
// `ask(name, user)`: asks for them (a promise of { user, secret } or null) if the registry wants
// some and `auth` has no secret.
export function pullOci({ ref, max, refresh, options }, { pin = null, onProgress = () => {}, auth = null, ask = null } = {}) {
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./oci-worker.js', import.meta.url), { type: 'module' });
    worker.onmessage = ({ data }) => {
      if (data.type === 'progress') return onProgress(data.text);
      if (data.type === 'credentials') {
        const asked = ask ? ask(data.name, auth?.user ?? '') : Promise.resolve(null);
        asked.then((answer) => worker.postMessage({ type: 'credentials', auth: answer }), () => worker.postMessage({ type: 'credentials', auth: null }));
        return;
      }
      worker.terminate();
      if (data.type === 'failed') return reject(new Error(data.message));
      resolve({ ...data, disk: { ...data.disk, pack: data.pack } });
    };
    worker.onerror = (e) => {
      worker.terminate();
      reject(new Error(`the OCI pull's worker: ${e.message}`));
    };
    const known = auth?.secret !== null && auth?.secret !== undefined ? auth : null;
    worker.postMessage({ type: 'pull', ref, max, refresh, options, pin, auth: known, ask: !!auth && !known && !!ask });
  });
}
