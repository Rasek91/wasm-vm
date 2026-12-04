#!/bin/bash
# Builds the demo OCI image for #oci=: Alpine Linux's minirootfs for aarch64 as an image of one
# layer (the release tarball as it is, a gzip tar), tagged 3.24 and latest, as an OCI image
# layout in <out dir> (oci-layout, index.json, blobs/sha256/). Nothing in it depends on the time or
# the machine, so it has the same digests wherever it is built: the site's static registry
# (build/static-registry.sh) and ghcr.io/<owner>/wasm-vm/alpine (.github/workflows/pages.yml) agree.
#   build/demo-oci.sh <out dir> [work dir]
# The minirootfs comes from the Alpine mirror over HTTPS (ALPINE_MIRROR, default dl-cdn), checked
# against its .sha256, and is kept in the work dir (default ${XDG_CACHE_HOME:-~/.cache}/wasm-vm/demo,
# shared with build/demo-image.sh). OCI_SOURCE is the repository the image says it comes from (the
# org.opencontainers.image.source label and annotations; default https://github.com/Rasek91/wasm-vm).
# Needs: curl, gzip, sha256sum.
set -euo pipefail
OUT=$(realpath -m "$1")
WORK=$(realpath -m "${2:-${XDG_CACHE_HOME:-$HOME/.cache}/wasm-vm/demo}")
BRANCH=v3.24
VERSION=3.24.0
MINIROOTFS=alpine-minirootfs-$VERSION-aarch64.tar.gz
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
SOURCE=${OCI_SOURCE:-https://github.com/Rasek91/wasm-vm}
TAGS="3.24 latest"

R=$WORK/release
if [ ! -e "$R/.done" ]; then
  rm -rf "$R" && mkdir -p "$R"
  for u in "$MIRROR/$BRANCH/releases/aarch64/$MINIROOTFS" "$MIRROR/$BRANCH/releases/aarch64/$MINIROOTFS.sha256"; do
    (cd "$R" && curl -fsSLO --retry 3 "$u")
  done
  touch "$R/.done"
fi
(cd "$R" && sha256sum -c --quiet "$MINIROOTFS.sha256")

rm -rf "$OUT" && mkdir -p "$OUT/blobs/sha256"
# blob <file>: into blobs/, prints "<digest> <size>".
blob() {
  local hex size
  hex=$(sha256sum "$1" | cut -d' ' -f1)
  size=$(stat -c %s "$1")
  install -m 644 "$1" "$OUT/blobs/sha256/$hex"
  echo "sha256:$hex $size"
}
# text <string>: the same for a JSON document.
text() {
  local f
  f=$(mktemp)
  printf '%s' "$1" > "$f"
  blob "$f"
  rm -f "$f"
}

description="Alpine Linux $VERSION minirootfs (aarch64), the demo image for wasm-vm's #oci="
read -r layer layer_size < <(blob "$R/$MINIROOTFS")
diff_id=sha256:$(gzip -dc "$R/$MINIROOTFS" | sha256sum | cut -d' ' -f1)
read -r config config_size < <(text '{"architecture":"arm64","variant":"v8","os":"linux","config":{"Env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],"Cmd":["/bin/sh"],"Labels":{"org.opencontainers.image.source":"'"$SOURCE"'","org.opencontainers.image.description":"'"$description"'","org.opencontainers.image.version":"'"$VERSION"'"}},"rootfs":{"type":"layers","diff_ids":["'"$diff_id"'"]},"history":[{"created_by":"'"$MINIROOTFS"' (build/demo-oci.sh)"}]}')
annotations='"annotations":{"org.opencontainers.image.source":"'"$SOURCE"'","org.opencontainers.image.description":"'"$description"'","org.opencontainers.image.version":"'"$VERSION"'"}'
read -r manifest manifest_size < <(text '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"'"$config"'","size":'"$config_size"'},"layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"'"$layer"'","size":'"$layer_size"'}],'"$annotations"'}')
read -r index index_size < <(text '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"'"$manifest"'","size":'"$manifest_size"',"platform":{"architecture":"arm64","os":"linux","variant":"v8"}}],'"$annotations"'}')

printf '%s' '{"imageLayoutVersion":"1.0.0"}' > "$OUT/oci-layout"
entries=
for t in $TAGS; do
  entries="$entries${entries:+,}"'{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"'"$index"'","size":'"$index_size"',"annotations":{"org.opencontainers.image.ref.name":"'"$t"'"}}'
done
printf '%s' '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":['"$entries"']}' > "$OUT/index.json"
echo "alpine ($TAGS): $index (linux/arm64/v8 $manifest), $((layer_size + config_size + manifest_size + index_size)) bytes"
