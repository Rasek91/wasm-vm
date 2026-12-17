# Which versions of one ghcr.io package build/ghcr-cleanup.sh keeps and which it deletes, and why.
# Input:
#   {now: <unix time>, keep: <n>, min_age: <seconds>, pr: <number or null>,
#    open_prs: [<number>...], main_shas: ["sha-<commit>"...] (those of commits of main),
#    versions: [{id, digest, created: "<ISO 8601>", tags: [...]}...],
#    manifests: {"<digest>": <the manifest or index, null if it couldn't be read>}}
# Output: {versions: [{id, digest, created, tags, size, action: "keep"|"delete", reason}...] (newest
# first), delete_size, freed} or an error if the input can't be decided safely.
#
# The rules:
# - Only `pr-<n>` and `sha-<commit>` tags can go; a version with any other tag (main, latest,
#   3.24, 1.2.3, ...) is kept. A version goes only if all its tags can go: ghcr.io can't remove a
#   tag, only a version with all its tags.
# - `pr-<n>`: kept while pull request #n is open.
# - `sha-<commit>` of a commit of main: the newest `keep` such versions are kept, older ones go;
#   of a commit that isn't on main (a pull request's test merge commit): goes.
# - What a kept version refers to is kept too: the platform manifests of a multi-arch index (they
#   are untagged versions of their own; deleting one breaks the kept tag), and what refers to a
#   kept version through `subject` (signatures, attestations), until nothing changes.
# - Any other untagged version goes: with the index that refers to it, or, if nothing does, once
#   it is older than min_age (a newer one may be a platform manifest of a push that hasn't put up
#   its index yet).
# - With pr set (a pull request was closed), only that pull request's `pr-<n>` versions and what
#   they alone refer to go; everything else is left to the scheduled cleanup.
def kind: if test("^pr-[0-9]+$") then "pr" elif test("^sha-[0-9a-f]{7,40}$") then "sha" else "protected" end;
def ts: sub("\\.[0-9]+"; "") | fromdateiso8601;

. as $in
| ($in.versions | map({key: .digest, value: .}) | from_entries) as $byd
| $in.manifests as $m
| ($in.open_prs | map("pr-\(.)")) as $open
| def children($d): [(($m[$d] // {}).manifests // [])[] | .digest | select($byd[.] != null)];
  def tagname($d): ($byd[$d].tags // []) as $t | if ($t | length) > 0 then $t[0] else $d[7:19] end;
  def closure(f): until(.n == (.set | length); .n = (.set | length) | f);
  # The newest `keep` builds of main.
  ($in.versions
    | map(select(.tags | any(IN($in.main_shas[]))))
    | sort_by((.created | ts), .id) | reverse | .[:$in.keep] | map(.digest)) as $recent
  # Why a version is kept for itself.
| ($in.versions | map(
      (.tags | map(select(kind == "protected"))) as $p
      | (.tags | map(select(IN($open[])))) as $o
      | {key: .digest, value:
          (if ($p | length) > 0 then "tag " + ($p | join(", "))
           elif ($o | length) > 0 then "pull request " + ($o | map("#" + .[3:]) | join(", ")) + " is open"
           elif (.digest | IN($recent[])) then
             "one of the last \($in.keep) builds of main (" + (.tags | map(select(kind == "sha")) | join(", ")) + ")"
           else null end)}
      | select(.value != null)) | from_entries) as $roots
  # Kept: the roots, what they refer to and what refers to them, until nothing changes.
| ({set: $roots, n: -1} | closure(
      reduce (.set | keys[]) as $d (.;
        reduce children($d)[] as $c (.; if .set[$c] then . else .set[$c] = "part of \(tagname($d)), which is kept" end))
      | reduce $in.versions[] as $v (.;
          (($m[$v.digest] // {}).subject.digest) as $s
          | if .set[$v.digest] or $s == null or (.set[$s] | not) then .
            else .set[$v.digest] = "refers to \(tagname($s)), which is kept" end))
    | .set) as $kept
| ([$kept | keys[] | select($m[.] == null)] | if length > 0 then
      error("can't read the manifest of a kept version, so what it refers to is unknown: \(join(", "))")
    else . end)
  # With pr: that pull request's versions and what they refer to.
| (if $in.pr == null then null else
      {set: ($in.versions | map(select(.tags | index("pr-\($in.pr)")) | {key: .digest, value: true}) | from_entries), n: -1}
      | closure(reduce (.set | keys[]) as $d (.; reduce children($d)[] as $c (.; .set[$c] = true)))
      | .set end) as $scope
| (reduce $in.versions[] as $v ({}; reduce children($v.digest)[] as $c (.; .[$c] += [$v.digest]))) as $parents
| def blobs($d): ($m[$d] // {}) as $x
    | if $x.manifests then [children($d)[] as $c | blobs($c)[]] else [$x.config // empty, ($x.layers // [])[]] end;
  def size($d): ($m[$d] // null) as $x
    | if $x == null then null else [blobs($d)[].size] | add // 0 end;
  [$in.versions[] as $v
    | ($v | {id, digest, created, tags, size: size($v.digest)}) as $o
    | if $kept[$v.digest] then $o + {action: "keep", reason: $kept[$v.digest]}
      elif ($v.tags | length) == 0 and ($parents[$v.digest] | not) and $in.now - ($v.created | ts) < $in.min_age then
        $o + {action: "keep", reason: "untagged, nothing refers to it yet and newer than \($in.min_age / 3600) hours (a push may be in progress)"}
      elif $m[$v.digest] == null then $o + {action: "keep", reason: "its manifest can't be read"}
      elif $scope != null and ($scope[$v.digest] | not) then
        $o + {action: "keep", reason: "not part of pull request #\($in.pr) (left to the scheduled cleanup)"}
      else $o + {action: "delete", reason: (
        if ($v.tags | length) == 0 then
          (($parents[$v.digest] // []) | if length > 0 then "untagged, part of " + (map(tagname(.)) | join(", ")) + ", which goes too"
           else "untagged, nothing kept refers to it" end)
        else $v.tags | map(
          if kind == "pr" then "pull request #\(.[3:]) is closed"
          elif IN($in.main_shas[]) then "\(.): older than the last \($in.keep) builds of main"
          else "\(.): not a commit of main (a pull request's test merge)" end) | join("; ")
        end)}
      end]
  | sort_by((.created | ts), .id) | reverse
  | . as $all
  # Safety: nothing with a protected tag and nothing a kept version refers to goes.
  | (map(select(.action == "delete")) | map(.digest)) as $del
  | if any($all[] | select(.action == "delete"); .tags | any(kind == "protected")) then error("would delete a protected tag")
    elif any($kept | keys[]; IN($del[])) then error("would delete a kept version")
    else . end
  | ([$all[] | select(.action == "keep") | .digest | blobs(.)[]] | map(.digest) | unique) as $keptblobs
  | {versions: $all,
     delete_size: ([$all[] | select(.action == "delete" and ($m[.digest].manifests | not)) | .size // 0] | add // 0),
     freed: ([$all[] | select(.action == "delete") | .digest | blobs(.)[] | select(.digest | IN($keptblobs[]) | not)]
             | unique_by(.digest) | map(.size) | add // 0)}
