#!/bin/bash
# Writes an OCI image layout's tagged images into a static registry: plain files laid out as the
# registry API's paths (the Distribution API's GETs), for a static host such as GitHub Pages:
#   <registry dir>/v2/<name>/manifests/<tag>             the tag's manifest or index
#   <registry dir>/v2/<name>/manifests/sha256:<hex>      every manifest and index, by digest
#   <registry dir>/v2/<name>/blobs/sha256:<hex>          the configs and layers
# The files are the layout's blobs byte for byte (each checked against its digest), so the digests
# are those of the registry the layout came from (or goes to). The page's #oci= pulls from it
# (#oci=https://<host>/<path>/<name>:<tag>, the registry's base URL being https://<host>/<path>/):
# it reads the media types from the documents, as a static host serves them all as
# application/octet-stream. docker and podman can't: they need the registry's Content-Type.
# Platforms of an index whose blobs aren't in the layout are left out (e.g. a layout of the
# linux/arm64 image only, `oras cp --platform linux/arm64 --to-oci-layout`).
#   build/static-registry.sh <layout dir> <name> <registry dir>
# Needs: jq, sha256sum.
set -euo pipefail
LAYOUT=$(realpath "$1")
NAME=$2
REG=$(realpath -m "$3")/v2/$NAME
mkdir -p "$REG/manifests" "$REG/blobs"

# copy <digest> <to>: the blob, checked.
copy() {
  local f=$LAYOUT/blobs/${1/://}
  [ "$(sha256sum "$f" | cut -d' ' -f1)" = "${1#sha256:}" ] || { echo "$f: not its digest" >&2; exit 1; }
  install -m 644 "$f" "$2"
}
# image <digest>: a manifest or index, and what it refers to.
image() {
  local f=$LAYOUT/blobs/${1/://} d
  copy "$1" "$REG/manifests/$1"
  if jq -e '.manifests' "$f" > /dev/null; then
    for d in $(jq -r '.manifests[].digest' "$f"); do
      if [ -e "$LAYOUT/blobs/${d/://}" ]; then image "$d"; else echo "  (not in the layout: $d)"; fi
    done
  else
    for d in $(jq -r '.config.digest, .layers[].digest' "$f"); do copy "$d" "$REG/blobs/$d"; done
  fi
}

n=0
while read -r digest tag; do
  image "$digest"
  cp "$REG/manifests/$digest" "$REG/manifests/$tag"
  echo "$NAME:$tag: $digest"
  n=$((n + 1))
done < <(jq -r '.manifests[] | select(.annotations["org.opencontainers.image.ref.name"]) |
  "\(.digest) \(.annotations["org.opencontainers.image.ref.name"] | sub("^.*:"; ""))"' "$LAYOUT/index.json")
[ "$n" -gt 0 ] || { echo "$LAYOUT: no tagged image (org.opencontainers.image.ref.name)" >&2; exit 1; }
