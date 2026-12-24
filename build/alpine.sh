# shellcheck shell=bash
# Alpine Linux's files for the demo images (sourced by build/demo-image.sh and build/demo-oci.sh):
# downloads the minirootfs, the package indexes and the packages from a mirror and checks them, so
# that a mirror (or who can change what it sends) can't put anything of its own into an image.
# What it can still do is serve something else that Alpine signed: an older index of the branch, or
# edge's (whose version isn't checked) of any time.
#   - The minirootfs: its SHA-256 is here (ALPINE_MINIROOTFS). For a new one: download it and its
#     .asc from <mirror>/<branch>/releases/aarch64/, `gpg --verify` it with the release key of
#     Natanael Copa, 0482 D840 22F5 2DF1 C4E7 CD43 293A CD09 07D9 495A
#     (https://alpinelinux.org/keys/ncopa.asc), and write its sha256sum here. (Both here were
#     checked so, with the key from keyserver.ubuntu.com.)
#   - The indexes: signed with one of build/alpine-keys/, Alpine's two keys for aarch64
#     (-616ae350, the 4096-bit one, signs now). They are of the alpine-keys package 2.6-r0 (v3.25/main,
#     usr/share/apk/keys/aarch64/), and the same, byte for byte, in Alpine's aports repository
#     (its mirror github.com/alpinelinux/aports, main/alpine-keys) and in the /etc/apk/keys of the
#     two minirootfs above. A new key, once Alpine signs with one, is added the same way.
#   - The packages: the checksums of the index (build/alpine-verify.py).
# build/alpine-test.sh tests it. Needs: curl, sha256sum, python3, openssl.
ALPINE_BUILD=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ALPINE_KEYS=$ALPINE_BUILD/alpine-keys
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
declare -A ALPINE_MINIROOTFS=(
  [3.24.0]=4b8cd66a6688b2a87276c39843ed89c3a06d9534fc6a5823c586aff2696c1f2a
  [3.25.0]=d5b86450b26f7c28fd3a9384615e5b7054d1fb16addcabd8444478598dfb7672
)

# alpine_download <file> <path under the mirror>: whole, or not at all.
alpine_download() {
  curl -fsSL --retry 3 -o "$1.part" "$MIRROR/$2" || return 1
  mv "$1.part" "$1"
}

# alpine_minirootfs <version> <dir>: alpine-minirootfs-<version>-aarch64.tar.gz in <dir>, downloaded
# if it isn't there (or isn't the right one).
alpine_minirootfs() {
  local file=alpine-minirootfs-$1-aarch64.tar.gz sum=${ALPINE_MINIROOTFS[$1]:-}
  [ -n "$sum" ] || { echo "$file: its SHA-256 isn't in build/alpine.sh" >&2; return 1; }
  mkdir -p "$2"
  # (Quiet: of a file that isn't there yet, some versions say "FAILED" even with --status.)
  echo "$sum  $2/$file" | sha256sum -c > /dev/null 2>&1 && return
  alpine_download "$2/$file" "v${1%.*}/releases/aarch64/$file" || return 1
  echo "$sum  $2/$file" | sha256sum -c --status && return
  echo "$MIRROR: $file isn't Alpine's: its SHA-256 isn't the one in build/alpine.sh" >&2
  return 1
}

# alpine_index <path under the mirror, e.g. v3.24/main> <dir> [index]: the repository's index as
# APKINDEX.tar.gz in <dir> (downloaded, or the file given), checked, with its APKINDEX and
# DESCRIPTION next to it.
alpine_index() {
  mkdir -p "$2"
  if [ -n "${3:-}" ]; then cp "$3" "$2/APKINDEX.tar.gz" || return 1; else
    alpine_download "$2/APKINDEX.tar.gz" "$1/aarch64/APKINDEX.tar.gz" || return 1
  fi
  python3 -I "$ALPINE_BUILD/alpine-verify.py" index "$2/APKINDEX.tar.gz" "$ALPINE_KEYS" "$2" || return 1
  # The same keys sign every branch, old ones too: a release's index has its version. (edge has none.)
  case $1 in
    edge/*) ;;
    *) case $(cat "$2/DESCRIPTION") in "${1%%/*}".*) ;; *)
        echo "$1: the index is of another branch ($(cat "$2/DESCRIPTION"))" >&2
        return 1
      esac ;;
  esac
}

# alpine_packages <list> <index dir> <apk dir> <out dir>: the packages of <list> in <apk dir>, those
# it doesn't have (or not as the index has them) downloaded, all checked; what is to be unpacked of
# each in <out dir>, under the same name. <list>: "<repository><tab><file>..." lines, <index dir>:
# alpine_index's directories by the repositories' names, whose paths are in REPO_PATH.
alpine_packages() {
  local wanted repo apk url
  mkdir -p "$3" "$4"
  wanted=$(python3 -I "$ALPINE_BUILD/alpine-verify.py" packages "$@") && return
  while IFS=$'\t' read -r repo apk; do
    [ -n "$apk" ] || continue
    url=${REPO_PATH[$repo]}/aarch64
    if ! alpine_download "$3/$apk" "$url/$apk"; then
      echo "$apk is not on $MIRROR/$url (any more): put it into $3/" >&2
      return 1
    fi
  done <<< "$wanted"
  python3 -I "$ALPINE_BUILD/alpine-verify.py" packages "$@" > /dev/null && return
  echo "$MIRROR: packages that aren't the index's: nothing is built from them" >&2
  return 1
}
