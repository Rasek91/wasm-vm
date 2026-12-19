#!/bin/bash
# Builds tailnet.wasm, the Tailscale network's end in the page (#net=tailscale: web/tailnet.js,
# src/tailnet/), copies the Go toolchain's wasm_exec.js (which loads it) next to it, and writes
# tailnet-licenses.txt, the licence of every module compiled into it (Go's, Tailscale's, gVisor's...):
#   build/tailnet.sh [out dir (default zig-out/web)]
# Go: the version in src/tailnet/go.mod's toolchain line (with an older go, GOTOOLCHAIN=auto
# fetches it). Tailscale is pinned there too, every module checked against go.sum. The same Go and
# source give the same bytes (-trimpath, no build id; CI builds it twice and compares).
# Size budget: tailnet.wasm under MAX_BYTES (default 32 MB), and under MAX_GZIP_BYTES compressed
# with gzip -9 (default 8 MB; what GitHub Pages sends is about that). The page loads it only
# for #net=tailscale.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "${1:-$REPO/zig-out/web}")
MAX_BYTES=${MAX_BYTES:-32000000}
MAX_GZIP_BYTES=${MAX_GZIP_BYTES:-8000000}
mkdir -p "$OUT"
cd "$REPO/src/tailnet"
export CGO_ENABLED=0 GOFLAGS=-mod=readonly
# A ts_omit_ tag for every Tailscale feature the page's node doesn't use (cmd/tags).
tags=$(go run ./cmd/tags)
# Tailscale's version as the node reports it: the module's, not this repository's commit (no VCS
# stamping, which would also make the build depend on the checkout's state).
version=$(go list -m -f '{{.Version}}' tailscale.com)
version=${version#v}
GOOS=js GOARCH=wasm go build -trimpath -buildvcs=false -tags "$tags" -o "$OUT/tailnet.wasm" \
  -ldflags="-s -w -buildid= -X tailscale.com/version.shortStamp=$version -X tailscale.com/version.longStamp=$version-wasm-vm" ./cmd/tailnet
cp "$(go env GOROOT)/lib/wasm/wasm_exec.js" "$OUT/wasm_exec.js"
{
  echo "tailnet.wasm (wasm-vm's #net=tailscale, src/tailnet/, Apache License 2.0) is built with these modules, under these licences."
  echo
  echo "==== Go $(go env GOVERSION) (the runtime and standard library; wasm_exec.js)"
  # (distributions' packages keep it with their docs)
  golicense=
  for f in "$(go env GOROOT)/LICENSE" /usr/share/doc/golang-"$(go env GOVERSION | grep -o '1\.[0-9]*')"-go/copyright; do
    [ -f "$f" ] && { golicense=$f; break; }
  done
  [ -n "$golicense" ] || { echo "error: no LICENSE in $(go env GOROOT)" >&2; exit 1; }
  cat "$golicense"
  GOOS=js GOARCH=wasm go list -deps -tags "$tags" -f '{{with .Module}}{{if not .Main}}{{.Path}} {{.Version}} {{.Dir}}{{end}}{{end}}' ./cmd/tailnet |
    sort -u | while read -r path version dir; do
      echo
      echo "==== $path $version"
      found=0
      for f in "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/PATENTS; do
        [ -f "$f" ] || continue
        found=1
        echo "---- ${f##*/}"
        cat "$f"
      done
      [ $found = 1 ] || { echo "error: no licence file in $path $version" >&2; exit 1; }
    done
} > "$OUT/tailnet-licenses.txt"
chmod 644 "$OUT/tailnet.wasm" "$OUT/wasm_exec.js" "$OUT/tailnet-licenses.txt"
size=$(stat -c %s "$OUT/tailnet.wasm")
gzipped=$(gzip -9c "$OUT/tailnet.wasm" | wc -c)
echo "tailnet.wasm: $size bytes, $gzipped with gzip -9 ($(go env GOVERSION), $(go list -m -f '{{.Path}} {{.Version}}' tailscale.com))"
status=0
if [ "$size" -ge "$MAX_BYTES" ]; then
  echo "error: tailnet.wasm is over its budget of $MAX_BYTES bytes" >&2
  status=1
fi
if [ "$gzipped" -ge "$MAX_GZIP_BYTES" ]; then
  echo "error: tailnet.wasm is over its budget of $MAX_GZIP_BYTES bytes with gzip" >&2
  status=1
fi
exit $status
