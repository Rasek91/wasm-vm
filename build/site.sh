#!/bin/bash
# Builds the static site (GitHub Pages, or any static host) into <out dir>:
#   index.html, console.html, *.js, *.css, vendor/, engine32.wasm, engine64.wasm, fetchnet.wasm, ocipull.wasm, diskfile.wasm   the page (zig-out/web)
#   tailnet.wasm, wasm_exec.js, tailnet-licenses.txt   #net=tailscale's end in the page (build/tailnet.sh;
#                          needs Go), loaded only by pages that use it
#   sw.js                  the service worker: cross-origin isolation without COOP/COEP headers, and
#                          offline use; build/sw-version.sh writes its BUILD line (the version,
#                          and the SHA-256 of every file it keeps for offline use)
#   image/                 the demo, Alpine Linux (build/demo-image.sh): the page boots it by default
#   desktop/               the desktop demo, Alpine Linux with Weston, XFCE and Mesa's virgl and
#                          venus drivers (DEMO=desktop build/demo-image.sh), opt-in:
#                          ?image=desktop/ (XFCE: #desktop=xfce; 3D: #gpu=virgl, venus, virgl,venus)
#   bare/                  the bare test programs (?bare=bare/hello.elf)
#   registry/              a static OCI registry with the demo OCI image (build/demo-oci.sh, its
#                          layout in zig-out/oci/alpine): #oci=<the site's URL>registry/alpine:3.24
#   image/boot-chunks.json, desktop/boot-chunks.json, desktop/boot-chunks-xfce.json   each demo's
#                          (and the desktop's XFCE's) boot set: the disk chunks its
#                          boot reads up to the shell prompt, in order, which the page fetches 8 at
#                          a time once the kernel and initrd are in (web/disk.js `warm`). Recorded
#                          from a boot of the image just built, in headless Chrome (`zig build e2e
#                          -- --record`: the demo with the page's defaults, the desktop with
#                          #display=1, up to its terminal on the desktop, Weston's and XFCE's),
#                          so the list follows the image. Without Chrome (or with
#                          RECORD_BOOT=0) there is none, and the page reads the disk as the guest
#                          asks; a list of an older image only costs its own download (an entry
#                          whose chunk changed is skipped). More flags for that e2e (e.g. its
#                          ports) in RECORD_FLAGS.
#   image/boot-snapshot.snapshot, image/boot-snapshot.json   the demo's prebuilt boot snapshot: the
#                          image booted to its shell prompt in headless Chrome (`zig build e2e --
#                          --boot-snapshot`: the page's defaults, no network, 2 vCPUs, the image's
#                          512 MiB), snapshotted and exported, and what the page needs to resume it
#                          (its settings, engine build, size, the boot's last output). A visit with
#                          the defaults resumes it instead of booting (web/main.js). Made with the
#                          boot sets (and RECORD_FLAGS), by this build's engines, so every deploy has
#                          its own; BOOT_SNAPSHOT=0 makes none (the page boots then).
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

# The boot sets, if there is a browser to boot the demos in (as `zig build e2e` finds one).
browser=${CHROME:-}
for name in google-chrome google-chrome-stable chromium chromium-browser chrome; do
  [ -n "$browser" ] && break
  browser=$(command -v "$name" || true)
done
if [ "${RECORD_BOOT:-1}" = 0 ]; then
  echo "boot sets and boot snapshot: not made (RECORD_BOOT=0)"
elif [ -z "$browser" ]; then
  echo "boot sets and boot snapshot: not made, no Chrome or Chromium (\$CHROME): the page reads the disks as the guest asks, and boots" >&2
else
  for d in image desktop; do
    # shellcheck disable=SC2086
    zig build e2e ${ZIG_BUILD_FLAGS:-} -De2e-root="$OUT" -De2e-image="$OUT/$d" -- --record "$OUT/$d/boot-chunks.json" \
      $([ "$d" = desktop ] && echo --record-display) ${RECORD_FLAGS:-}
  done
  # shellcheck disable=SC2086
  zig build e2e ${ZIG_BUILD_FLAGS:-} -De2e-root="$OUT" -De2e-image="$OUT/desktop" -- --record "$OUT/desktop/boot-chunks-xfce.json" \
    --record-display --desktop xfce ${RECORD_FLAGS:-}
  # The demo's prebuilt boot snapshot (not the desktop's: its 3D renderer can't be snapshotted, and
  # its page has #display= anyway).
  if [ "${BOOT_SNAPSHOT:-1}" = 0 ]; then
    echo "boot snapshot: not made (BOOT_SNAPSHOT=0)"
  else
    # shellcheck disable=SC2086
    zig build e2e ${ZIG_BUILD_FLAGS:-} -De2e-root="$OUT" -De2e-image="$OUT/image" -- --boot-snapshot "$OUT/image" --smp 2 ${RECORD_FLAGS:-}
  fi
fi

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
