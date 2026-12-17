#!/bin/bash
# Tests build/ghcr-cleanup.jq, the rules of build/ghcr-cleanup.sh, on made-up packages: which
# versions are kept and which deleted, multi-arch indexes and their untagged platform manifests
# above all. Reads and deletes nothing on ghcr.io.
#   build/ghcr-cleanup-test.sh
# Needs: jq.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0

# check <name> <input JSON> <expected: "digest action" lines, every version>
check() {
  local got
  if ! got=$(jq -r -f build/ghcr-cleanup.jq <<< "$2" | jq -r '.versions[] | "\(.digest) \(.action)"' | sort); then
    echo "FAIL $1: no plan"; fail=1; return
  fi
  if [ "$got" = "$(sort <<< "$3")" ]; then echo "ok   $1"; else
    echo "FAIL $1"; diff <(sort <<< "$3") <(echo "$got") | sed 's/^/     /' || true; fail=1
  fi
}
# fails <name> <input JSON> <error>: the plan must be refused with <error>.
fails() {
  local err
  if err=$(jq -f build/ghcr-cleanup.jq <<< "$2" 2>&1 >/dev/null); then echo "FAIL $1: planned anyway"; fail=1
  elif [[ $err == *"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1: $err"; fail=1; fi
}
# input <jq program building {versions, manifests, ...} from helpers>: the plan's input, with
# now = 2026-12-17T00:00:00Z, keep 2, min_age 6 h, no pull request open, main_shas sha-a1..sha-a9.
input() {
  jq -n '
    def v($id; $d; $hours_ago; $tags): {id: $id, digest: $d, created: (1797465600 - $hours_ago * 3600 | todate), tags: $tags};
    def image($n): {mediaType: "application/vnd.oci.image.manifest.v1+json",
      config: {digest: "sha256:c\($n)", size: 100}, layers: [{digest: "sha256:l\($n)", size: 1000}]};
    def index($c): {mediaType: "application/vnd.oci.image.index.v1+json", manifests: [$c[] | {digest: ., size: 500}]};
    {now: 1797465600, keep: 2, min_age: 21600, pr: null, open_prs: [],
     main_shas: [range(1; 10) | "sha-a\(.)000000"]} + ('"$1"')'
}

# Multi-arch: an index (tagged) and its platforms (untagged versions of their own).
check "multi-arch: a kept index keeps its untagged platforms, a deleted one takes them along" "$(input '
  {versions: [v(1; "i-old"; 100; ["sha-a1000000"]), v(2; "amd-old"; 100; []), v(3; "arm-old"; 100; []),
              v(4; "i-new"; 50; ["main", "sha-a2000000"]), v(5; "amd-new"; 50; []), v(6; "arm-new"; 50; []),
              v(7; "i-mid"; 70; ["sha-a3000000"]), v(8; "amd-mid"; 70; []), v(9; "arm-mid"; 70; [])],
   manifests: {"i-old": index(["amd-old", "arm-old"]), "amd-old": image(1), "arm-old": image(2),
               "i-mid": index(["amd-mid", "arm-mid"]), "amd-mid": image(5), "arm-mid": image(6),
               "i-new": index(["amd-new", "arm-new"]), "amd-new": image(3), "arm-new": image(4)}}')" \
"i-old delete
amd-old delete
arm-old delete
i-mid keep
amd-mid keep
arm-mid keep
i-new keep
amd-new keep
arm-new keep"

check "a platform manifest shared by a kept and a deleted index stays" "$(input '
  {versions: [v(1; "i-old"; 100; ["pr-7"]), v(2; "shared"; 100; []), v(3; "only-old"; 100; []),
              v(4; "i-new"; 50; ["main"])],
   manifests: {"i-old": index(["shared", "only-old"]), "i-new": index(["shared"]),
               "shared": image(1), "only-old": image(2)}}')" \
"i-old delete
shared keep
only-old delete
i-new keep"

check "the demo OCI image: 3.24/latest keep the index and its arm64 child, whatever pr- tags it has too" "$(input '
  {versions: [v(1; "idx"; 300; ["3.24", "latest", "pr-5", "pr-6"]), v(2; "arm64"; 300; [])],
   manifests: {"idx": index(["arm64"]), "arm64": image(1)}}')" \
"idx keep
arm64 keep"

check "version tags (1.2.3, 1.2, latest) are kept with what they refer to" "$(input '
  {versions: [v(1; "rel"; 900; ["1.2.3", "1.2", "sha-dead000"]), v(2; "rel-arm"; 900; []), v(3; "x"; 900; ["sha-dead111"])],
   manifests: {"rel": index(["rel-arm"]), "rel-arm": image(1), "x": image(2)}}')" \
"rel keep
rel-arm keep
x delete"

check "pr-<n>: kept while the pull request is open; its test-merge sha- tag doesn't keep it" "$(input '
  {open_prs: [8],
   versions: [v(1; "open"; 30; ["pr-8", "sha-b1000000"]), v(2; "closed"; 30; ["pr-7", "sha-b2000000"]),
              v(3; "stale-of-open"; 40; ["sha-b3000000"]), v(4; "on-main-too"; 30; ["pr-6", "sha-a9000000"])],
   manifests: {"open": image(1), "closed": image(2), "stale-of-open": image(3), "on-main-too": image(4)}}')" \
"open keep
closed delete
stale-of-open delete
on-main-too keep"

check "keep 2: only the newest two builds of main by sha- tag" "$(input '
  {versions: [v(1; "m1"; 300; ["sha-a1000000"]), v(2; "m2"; 200; ["sha-a2000000"]), v(3; "m3"; 100; ["sha-a3000000"]),
              v(4; "m4"; 10; ["main", "sha-a4000000"])],
   manifests: {"m1": image(1), "m2": image(2), "m3": image(3), "m4": image(4)}}')" \
"m1 delete
m2 delete
m3 keep
m4 keep"

check "untagged: newer than min_age kept (a push in progress), older deleted" "$(input '
  {versions: [v(1; "fresh"; 1; []), v(2; "old"; 7; []), v(3; "main"; 2; ["main"])],
   manifests: {"fresh": image(1), "old": image(2), "main": image(3)}}')" \
"fresh keep
old delete
main keep"

check "untagged platforms of an index that goes go with it, however new" "$(input '
  {versions: [v(1; "idx"; 1; ["sha-dd000000"]), v(2; "amd"; 1; []), v(3; "arm"; 1; []), v(4; "orphan"; 1; [])],
   manifests: {"idx": index(["amd", "arm"]), "amd": image(1), "arm": image(2), "orphan": image(3)}}')" \
"idx delete
amd delete
arm delete
orphan keep"

check "a signature or attestation (subject) of a kept version is kept, of a deleted one deleted" "$(input '
  {versions: [v(1; "img"; 100; ["main"]), v(2; "sig"; 100; []), v(3; "gone"; 100; ["pr-1"]), v(4; "gone-sig"; 100; []),
              v(5; "sig-of-child"; 100; []), v(6; "idx"; 100; ["latest"]), v(7; "child"; 100; [])],
   manifests: {"img": image(1), "sig": (image(2) + {subject: {digest: "img"}}),
               "gone": image(3), "gone-sig": (image(4) + {subject: {digest: "gone"}}),
               "idx": index(["child"]), "child": image(5), "sig-of-child": (image(6) + {subject: {digest: "child"}})}}')" \
"img keep
sig keep
gone delete
gone-sig delete
idx keep
child keep
sig-of-child keep"

check "an unreadable manifest that isn't kept anyway stays" "$(input '
  {versions: [v(1; "a"; 100; ["pr-1"]), v(2; "b"; 100; ["main"])], manifests: {"a": null, "b": image(1)}}')" \
"a keep
b keep"

fails "an unreadable manifest of a kept version stops the plan (its platforms are unknown)" "$(input '
  {versions: [v(1; "idx"; 100; ["main"]), v(2; "child"; 100; [])], manifests: {"idx": null, "child": image(1)}}')" \
  "can't read the manifest of a kept version"

check "--pr 7: only pull request #7's versions and their platforms" "$(input '
  {pr: 7,
   versions: [v(1; "p7"; 30; ["pr-7", "sha-c1000000"]), v(2; "p7-amd"; 30; []), v(3; "p7-arm"; 30; []),
              v(4; "p6"; 30; ["pr-6"]), v(5; "orphan"; 30; []), v(6; "shared-main"; 30; []), v(7; "main"; 30; ["main"]),
              v(8; "old-main"; 900; ["sha-a1000000"]), v(9; "both"; 30; ["pr-7", "latest"])],
   manifests: {"p7": index(["p7-amd", "p7-arm", "shared-main"]), "p7-amd": image(1), "p7-arm": image(2),
               "p6": image(3), "orphan": image(4), "shared-main": image(5), "main": index(["shared-main"]),
               "old-main": image(6), "both": image(7)}}')" \
"p7 delete
p7-amd delete
p7-arm delete
p6 keep
orphan keep
shared-main keep
main keep
old-main keep
both keep"

# The reasons and sizes on one case.
got=$(jq -c -f build/ghcr-cleanup.jq <<< "$(input '
  {versions: [v(1; "i"; 100; ["pr-3"]), v(2; "c1"; 100; []), v(3; "c2"; 100; []), v(4; "k"; 1; ["main"])],
   manifests: {"i": index(["c1", "c2"]), "c1": image(1), "c2": image(2), "k": (image(9) | .layers += [{digest: "sha256:l1", size: 1000}])}}')")
want='{"delete_size":2200,"freed":1200,"reasons":["main: tag main","c2: untagged, part of pr-3, which goes too","c1: untagged, part of pr-3, which goes too","i: pull request #3 is closed"]}'
got=$(jq -c '{delete_size, freed, reasons: [.versions[] | "\(.digest): \(.reason)"]} | .reasons |= (map(sub("^k:"; "main:")))' <<< "$got")
if [ "$got" = "$want" ]; then echo "ok   reasons and sizes"; else echo "FAIL reasons and sizes: $got"; fail=1; fi

exit $fail
