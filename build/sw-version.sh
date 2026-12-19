#!/bin/bash
# Writes the BUILD line of the service worker <dir>/sw.js (web/sw.js): every file of the page in
# <dir> (not in its subdirectories that are links, nor sw.js) with its SHA-256, null for those it
# doesn't keep for offline use (tailnet.wasm: big, and of no use without a network); the version is
# the hash of that list, so any change of any file is a new version of the site. build/site.sh runs
# it before the images go in.
#   build/sw-version.sh <dir>
set -euo pipefail
OUT=$(realpath "$1")
files=$(cd "$OUT" && find . -type f ! -path ./sw.js ! -path ./sw.js.new -printf '%P\n' | LC_ALL=C sort | while read -r f; do
  case "$f" in
    tailnet.wasm | tailnet-licenses.txt) printf '"%s":null,%s\n' "$f" "$(sha256sum "$f" | cut -d' ' -f1)" ;;
    *) printf '"%s":"%s",\n' "$f" "$(sha256sum "$f" | cut -d' ' -f1)" ;;
  esac
done)
version=$(printf '%s' "$files" | sha256sum | cut -c1-16)
build="const BUILD = { version: '$version', files: {$(printf '%s' "$files" | sed 's/,[0-9a-f]*$/,/' | tr -d '\n' | sed 's/,$//')} };"
awk -v line="$build" '/^const BUILD = /{ print line; next } { print }' "$OUT/sw.js" > "$OUT/sw.js.new"
mv "$OUT/sw.js.new" "$OUT/sw.js"
grep -q "^const BUILD = { version: '$version'" "$OUT/sw.js" || { echo "error: sw.js has no BUILD line" >&2; exit 1; }
echo "sw.js: version $version"
