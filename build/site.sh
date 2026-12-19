#!/bin/bash
# Builds the static site (GitHub Pages, or any static host) into <out dir>:
#   index.html, *.js, vendor/, engine32.wasm, engine64.wasm, fetchnet.wasm, ocipull.wasm   the page (zig-out/web)
#   tailnet.wasm, wasm_exec.js, tailnet-licenses.txt   #net=tailscale's end in the page (build/tailnet.sh;
#                          needs Go), loaded only by pages that use it
#   sw.js                  the service worker: cross-origin isolation without COOP/COEP headers, and
#                          offline use; build/sw-version.sh writes its BUILD line (the version,
#                          and the SHA-256 of every file it keeps for offline use)
#   image/                 the demo, Alpine Linux (build/demo-image.sh): the page boots it by default
#   desktop/               the desktop demo, Alpine Linux with Weston and Mesa's virgl and venus
#                          drivers (DEMO=desktop build/demo-image.sh), opt-in:
#                          ?image=desktop/#display=1&gpu=virgl (or &gpu=venus, &gpu=virgl,venus)
#   bare/                  the bare test programs (?bare=bare/hello.elf)
#   registry/              a static OCI registry with the demo OCI image (build/demo-oci.sh, its
#                          layout in zig-out/oci/alpine): #oci=<the site's URL>registry/alpine:3.24
# and checks GitHub Pages' limits: every file under 100 MB, the whole site under 1 GB.
#   build/site.sh [out dir (default zig-out/site)] [work dir (default: build/demo-image.sh's)]
# (the desktop's work dir: <work dir>-desktop, by default build/demo-image.sh's for DEMO=desktop)
# Extra `zig build` options in ZIG_BUILD_FLAGS (default: none, so ReleaseSafe).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "${1:-$REPO/zig-out/site}")
cd "$REPO"
# shellcheck disable=SC2086
zig build ${ZIG_BUILD_FLAGS:-}
rm -rf "$OUT" && mkdir -p "$OUT"
cp -R zig-out/web/. "$OUT/"
build/tailnet.sh "$OUT"
build/sw-version.sh "$OUT"
cp -R zig-out/bare "$OUT/bare"
build/demo-image.sh "$OUT/image" ${2:+"$2"}
DEMO=desktop build/demo-image.sh "$OUT/desktop" ${2:+"$2-desktop"}
build/demo-oci.sh zig-out/oci/alpine ${2:+"$2"}
build/static-registry.sh zig-out/oci/alpine alpine "$OUT/registry"

max_file=$((100 * 1000 * 1000))
max_site=$((1000 * 1000 * 1000))
total=$(find "$OUT" -type f -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }')
largest=$(find "$OUT" -type f -printf '%s %P\n' | sort -n | tail -1)
files=$(find "$OUT" -type f | wc -l)
echo "site: $OUT, $files files, $total bytes; largest: ${largest#* } (${largest%% *} bytes)"
for d in image desktop; do
  echo "$d/: $(find "$OUT/$d" -type f -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }') bytes"
done
status=0
if [ "${largest%% *}" -ge $max_file ]; then
  echo "error: ${largest#* } is over 100 MB, the largest file GitHub Pages serves" >&2
  status=1
fi
if [ "$total" -ge $max_site ]; then
  echo "error: the site is over 1 GB, GitHub Pages' limit" >&2
  status=1
fi
exit $status
