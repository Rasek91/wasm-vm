#!/bin/bash
# Cleans up the container packages the workflows push to ghcr.io/<owner>/wasm-vm/<package>
# (.github/workflows/ghcr-cleanup.yml; README.md, Deploy): prints every version of each package,
# whether it is kept or deleted and why (the rules: build/ghcr-cleanup.jq). It deletes nothing
# unless --delete is given.
#   build/ghcr-cleanup.sh [options] <package>...       e.g. build/ghcr-cleanup.sh wisp demo alpine
#   --repo <owner>/<repo>   the repository (default: $GITHUB_REPOSITORY, else gh's current one)
#   --keep <n>              the builds of main kept by their sha-<commit> tag (default 10)
#   --min-age <hours>       untagged versions newer than this are kept (default 6)
#   --pr <n>                only what pull request #n's pr-<n> tag holds (#n closed)
#   --main <ref>            main in this clone (default origin/main); needs the full history
#   --versions <dir>        the version lists from <dir>/<package>.json (the API's JSON) instead
#                           of the API (dry run only)
#   --json <file>           the decisions as JSON as well
#   --delete                delete the versions marked delete (each checked again just before)
# Needs: gh (GH_TOKEN: packages read, write for --delete), curl, jq, git, sha256sum. The registry
# is read with GHCR_TOKEN if set (any token that may read the packages), anonymously otherwise.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=${GITHUB_REPOSITORY:-} KEEP=10 MIN_AGE=6 PR=null MAIN=origin/main VERSIONS= JSON= DELETE=
while [ $# -gt 0 ]; do
  case $1 in
    --repo) REPO=$2; shift 2 ;;
    --keep) KEEP=$2; shift 2 ;;
    --min-age) MIN_AGE=$2; shift 2 ;;
    --pr) PR=$2; shift 2 ;;
    --main) MAIN=$2; shift 2 ;;
    --versions) VERSIONS=$2; shift 2 ;;
    --json) JSON=$2; shift 2 ;;
    --delete) DELETE=1; shift ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || { echo "usage: $0 [options] <package>..." >&2; exit 2; }
[[ $KEEP =~ ^[0-9]+$ && $MIN_AGE =~ ^[0-9]+$ && $PR =~ ^([0-9]+|null)$ ]] || { echo "--keep, --min-age, --pr: numbers" >&2; exit 2; }
[ -z "$DELETE" ] || [ -z "$VERSIONS" ] || { echo "--delete needs the API's version list, not --versions" >&2; exit 2; }
[ -n "$REPO" ] || REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
OWNER=${REPO%/*}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

# A shallow clone, or one without main, would make every sha-<commit> look like a pull request's.
[ "$(git rev-parse --is-shallow-repository)" = false ] || { echo "a shallow clone: fetch the full history" >&2; exit 1; }
git rev-parse -q --verify "$MAIN^{commit}" >/dev/null || { echo "no $MAIN in this clone" >&2; exit 1; }
if [ -z "$VERSIONS" ] || [ -n "$DELETE" ]; then
  case $(gh api "users/$OWNER" --jq .type) in
    Organization) API=orgs/$OWNER/packages/container ;;
    *) API=users/$OWNER/packages/container ;;
  esac
fi
gh api "repos/$REPO/pulls?state=open&per_page=100" --paginate --jq '.[].number' | jq -s . > "$W/open"
ACCEPT=application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json
status=0

for pkg in "$@"; do
  name=wasm-vm/$pkg
  path=${OWNER,,}/$name
  # The registry's tags, each with the digest it names: the source of truth for the tags (a
  # version's tags in the API are added to them). Read before the versions, so that a push in
  # between can only leave a tag on a version that has lost it (kept for it, this time); a tag on a
  # digest that isn't a version then means the list is incomplete.
  if [ -n "${GHCR_TOKEN:-}" ]; then auth=(-u "token:$GHCR_TOKEN"); else auth=(); fi
  token=$(curl -fsS "${auth[@]}" "https://ghcr.io/token?scope=repository:$path:pull" | jq -r .token)
  reg() { curl -fsS --retry 3 -H "Authorization: Bearer $token" "$@"; }
  reg -D "$W/headers" "https://ghcr.io/v2/$path/tags/list?n=10000" | jq -r '.tags // [] | .[]' > "$W/tags"
  ! grep -qi '^link:' "$W/headers" || { echo "$name: more tags than one page" >&2; exit 1; }
  : > "$W/tagmap"
  while read -r tag; do
    # A tag gone since the list (another run's delete, e.g. a closed pull request's) is skipped: it
    # keeps nothing any more. Any other error stops the plan.
    code=$(curl -sS --retry 3 -I -o "$W/head" -w '%{http_code}' -H "Authorization: Bearer $token" \
      -H "Accept: $ACCEPT" "https://ghcr.io/v2/$path/manifests/$tag")
    case $code in
      200) ;;
      404) echo "$name:$tag: gone since the tag list, skipped" >&2; continue ;;
      *) echo "$name:$tag: HTTP $code" >&2; exit 1 ;;
    esac
    d=$(tr -d '\r' < "$W/head" | sed -n 's/^docker-content-digest: //Ip')
    [ -n "$d" ] || { echo "$name:$tag: no digest" >&2; exit 1; }
    echo "$tag $d" >> "$W/tagmap"
  done < "$W/tags"
  # The versions: id, digest (name), created, tags.
  if [ -n "$VERSIONS" ]; then
    cp "$VERSIONS/$pkg.json" "$W/api"
  else
    gh api "$API/${name//\//%2F}/versions?per_page=100" --paginate | jq -s add > "$W/api"
  fi
  jq -R -s --slurpfile api "$W/api" '
    (split("\n") | map(select(length > 0) | split(" ") | {tag: .[0], digest: .[1]})) as $reg
    | ($api[0] | map(.name)) as $known
    | ([$reg[] | select(.digest | IN($known[]) | not) | "\(.tag) (\(.digest))"]) as $lost
    | if ($lost | length) > 0 then error("tags on digests that are not versions: \($lost | join(", "))") else . end
    | $api[0] | map({id, digest: .name, created: (.created_at // .updated_at),
        tags: ((.metadata.container.tags // []) + [.name as $d | $reg[] | select(.digest == $d) | .tag] | unique)})
  ' "$W/tagmap" > "$W/versions"

  # Every version's manifest, checked against its digest (null if it can't be read).
  mkdir -p "$W/m"
  for d in $(jq -r '.[].digest' "$W/versions"); do
    f=$W/m/${d#sha256:}
    if reg -H "Accept: $ACCEPT" -o "$f" "https://ghcr.io/v2/$path/manifests/$d" 2>/dev/null &&
      [ "sha256:$(sha256sum "$f" | cut -d' ' -f1)" = "$d" ]; then :; else echo "$name@$d: manifest unreadable" >&2; rm -f "$f"; fi
  done
  for d in $(jq -r '.[].digest' "$W/versions"); do
    f=$W/m/${d#sha256:}
    if [ -f "$f" ]; then jq -c --arg d "$d" '{($d): .}' "$f"; else jq -nc --arg d "$d" '{($d): null}'; fi
  done | jq -s add > "$W/manifests"

  # The sha-<commit> tags of commits of main. The commit `main` names has to be one of them, or
  # this clone doesn't know main's newest commits.
  for t in $(jq -r '.[].tags[] | select(test("^sha-[0-9a-f]{7,40}$"))' "$W/versions" | sort -u); do
    # (An if: a tag of a pull request's build last would fail the loop, and with it the script.)
    if c=$(git rev-parse -q --verify "${t#sha-}^{commit}" 2>/dev/null) && git merge-base --is-ancestor "$c" "$MAIN"; then echo "$t"; fi
  done | jq -R . | jq -s . > "$W/main"
  jq -e --slurpfile main "$W/main" '[.[] | select(.tags | index("main")) | .tags[] | select(startswith("sha-"))]
    | length == 0 or any(IN($main[0][]))' "$W/versions" >/dev/null ||
    { echo "$name: the commit of its main tag isn't on $MAIN here: fetch main and run again" >&2; exit 1; }

  jq -n --argjson now "$(date +%s)" --argjson keep "$KEEP" --argjson min_age $((MIN_AGE * 3600)) --argjson pr "$PR" \
    --slurpfile open "$W/open" --slurpfile main "$W/main" --slurpfile versions "$W/versions" --slurpfile manifests "$W/manifests" \
    '{now: $now, keep: $keep, min_age: $min_age, pr: $pr, open_prs: $open[0], main_shas: $main[0],
      versions: $versions[0], manifests: $manifests[0]}' > "$W/input"
  jq -f build/ghcr-cleanup.jq "$W/input" > "$W/plan"
  [ -z "$JSON" ] || jq --arg p "$name" '{($p): .}' "$W/plan" >> "$W/json"

  jq -r --arg p "ghcr.io/$path" '
    def mb: if . == null then "?" else (. / 100000 | round) / 10 | tostring + " MB" end;
    "== \($p): \(.versions | length) versions, keep \([.versions[] | select(.action == "keep")] | length), delete \([.versions[] | select(.action == "delete")] | length) (\(.delete_size | mb) of images, \(.freed | mb) of it in no kept version)",
    (.versions[] | "\(.action | ascii_upcase | if . == "KEEP" then "keep  " else . end) \(.id) \(.digest[7:19]) \(.created[0:16]) \(.size | mb) [\(.tags | join(","))] \(.reason)")
  ' "$W/plan"

  if [ -n "$DELETE" ]; then
    # Indexes first, so a run cut short never leaves an index without its platforms. Each version
    # is read again first: if its digest or tags changed since the list, it stays.
    while read -r v; do
      id=$(jq -r .id <<< "$v")
      now=$(gh api "$API/${name//\//%2F}/versions/$id" | jq -c '{digest: .name, tags: (.metadata.container.tags // [])}')
      if ! jq -e --argjson now "$now" '$now.digest == .digest and ($now.tags - .tags) == []' <<< "$v" >/dev/null; then
        echo "$name $id: changed since the list ($now), kept"
        continue
      fi
      if gh api -X DELETE "$API/${name//\//%2F}/versions/$id" >/dev/null; then
        echo "$name $id: deleted"
      else
        echo "$name $id: delete failed" >&2
        status=1
      fi
    done < <(jq -c --slurpfile mf "$W/manifests" '.versions | map(select(.action == "delete"))
      | sort_by(if $mf[0][.digest].manifests then 0 else 1 end) | .[]' "$W/plan")
  fi
done
[ -z "$JSON" ] || jq -s add "$W/json" > "$JSON"
exit $status
