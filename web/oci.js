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
// unpacked; default 1536).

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

// Pulls (or finds in OPFS) the image and builds its disk: { name, digest, cached, disk (vm.json's
// disk, with the pack's path and slots), cpio (/container/), requests, downloaded, ... }.
// `pin`: the digest to pull instead of the tag's (a replay's).
export function pullOci({ ref, max, refresh, options }, { pin = null, onProgress = () => {} } = {}) {
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL('./oci-worker.js', import.meta.url), { type: 'module' });
    worker.onmessage = ({ data }) => {
      if (data.type === 'progress') return onProgress(data.text);
      worker.terminate();
      if (data.type === 'failed') return reject(new Error(data.message));
      resolve({ ...data, disk: { ...data.disk, pack: data.pack } });
    };
    worker.onerror = (e) => {
      worker.terminate();
      reject(new Error(`the OCI pull's worker: ${e.message}`));
    };
    worker.postMessage({ ref, max, refresh, options, pin });
  });
}
