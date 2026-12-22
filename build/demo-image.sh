#!/bin/bash
# Builds the demo image: Alpine Linux for aarch64 (busybox, OpenRC, bash, curl, ssh) with its
# linux-virt kernel, root logged in on the console, eth0 on DHCP (with #wisp=), as an image
# directory for ?image= (`wasm-vm image`: vm.json, kernel, initrd, chunks/).
#   build/demo-image.sh <out dir> [work dir]
# DEMO=desktop builds the desktop demo instead, the site's desktop/ (opt-in, next to the demo):
# Alpine Linux v3.25 with Weston (drm backend, desktop shell, weston-terminal), Mesa with its virgl
# driver for #display=...&gpu=virgl (eglinfo, kmscube, glmark2-es2-wayland), its venus (Vulkan)
# driver for #display=...&gpu=venus (vulkaninfo, vkcube) and fonts, 1 GiB of RAM, the page's display
# on by default (vm.json "display"). With a display it boots into the desktop: /etc/init.d/desktop
# starts Weston with a maximized weston-terminal (root's), next to the console's login, unless the
# kernel command line has wasmvm.desktop=0 (the page's #desktop=0); /usr/local/bin/weston.sh starts
# Weston by hand (the pixman renderer), weston-gl.sh with its GL renderer.
# Alpine v3.24's Mesa is built without virgl (`virtio_gpu: driver missing`), v3.25's has it;
# glmark2 is only in edge/testing, so it comes from there, as `glmark2@testing` (a tagged
# repository in /etc/apk/repositories), and is left out, with a warning, if edge has moved on to
# libraries v3.25 doesn't have. Its work dir defaults to .../wasm-vm/desktop. Weston loads
# wasmvm-clipboard.so (build/wasmvm-clipboard.c, compiled here with `zig cc` against the headers of
# the branch's weston-dev, wayland-dev, pixman-dev and libxkbcommon-dev, which the image doesn't
# get), which shares the clipboard with the page.
# The disk: a 2 GiB filesystem (the desktop's: 4 GiB), room for `apk add build-base python3 git`
# (the desktop's: for Firefox); DISK_MIB=<MiB> sets another size. Its free space costs nothing to
# download (all-zero chunks aren't stored, the free inodes are zeros too) nor to keep (the page's
# overlay holds only the chunks the guest writes).
# Everything comes from the Alpine mirror over HTTPS (ALPINE_MIRROR, default dl-cdn): the
# minirootfs release (checked against its .sha256) and the latest packages of the branch, resolved
# with their dependencies from its APKINDEX (main; the desktop: main, then community, then
# edge/testing). Downloads are kept in the work dir (default
# ${XDG_CACHE_HOME:-~/.cache}/wasm-vm/demo); nothing from them runs on the host (the .apk files are
# only extracted with tar). <out dir>/SOURCES.txt lists every file used, with its sha256, the
# APKINDEX's too (and its version, e.g. v3.24.4-272-g271f7eddc5f), and <out dir>/APKINDEX.tar.gz is
# that index (the desktop's other repositories': APKINDEX-community.tar.gz, APKINDEX-testing.tar.gz).
# ALPINE_INDEX=<an APKINDEX.tar.gz> builds from that index instead of the branch's current one, and
# from the APKINDEX-<repository>.tar.gz next to it for the others (an image's own APKINDEX.tar.gz
# rebuilds it exactly, with this script as it was): its packages come from the work dir's apk/ if
# they are there, else from the mirror, as long as it still has them (it keeps only a branch's
# latest versions).
# The packages are installed as apk would install them, but for their scripts (the minirootfs ran
# the ones that matter, busybox's links): the apk database (/lib/apk/db/installed, scripts.tar.gz,
# triggers, /etc/apk/world) records every one of them, from the APKINDEX, their .PKGINFO and their
# files, so apk in the guest sees them installed. Times are clamped to the newest package's build
# time: the same index gives the same image, byte for byte, on any machine (with the same zstd).
# The kernel: linux-virt's vmlinuz-virt is an EFI zboot file, its Image inside compressed with gzip;
# the image gets that Image compressed with zstd instead, a sixth smaller, the most the page
# downloads before it boots (the engine unpacks either, src/engine/boot/image.zig).
# Needs: curl, tar (GNU), gzip, zstd, awk, sha1sum, sha256sum, base64, od, and zig-out/bin/wasm-vm
# (`zig build`; or $WASM_VM); the desktop also zig ($ZIG).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "$1")
DEMO=${DEMO:-alpine}
WASM_VM=${WASM_VM:-$REPO/zig-out/bin/wasm-vm}
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
PACKAGES="alpine-base openrc busybox-openrc bash curl ssl_client ca-certificates-bundle openssh-client-default linux-virt kbd-bkeymaps"
# REPOS: <name>=<path under the mirror>, searched in this order (the first one with a package
# wins); the first is the branch's main, the others are named in SOURCES.txt by their path
# without the branch (community, edge/testing). A package wanted as <name>@<repository> may come
# from that repository, which /etc/apk/repositories gets as a tagged one (@testing <url>).
# OPTIONAL: wanted packages that are left out if they (or what they need) can't be found.
case $DEMO in
  alpine)
    BRANCH=v3.24
    MINIROOTFS=alpine-minirootfs-3.24.0-aarch64.tar.gz
    REPOS="main=$BRANCH/main"
    OPTIONAL=
    BUILD_PACKAGES=
    RAM=
    VM_DISPLAY=
    DISK=2048
    ;;
  desktop)
    # To move to a newer stable branch: BRANCH and MINIROOTFS here (and if glmark2 reaches the
    # branch's community, drop the testing repository and the @testing).
    BRANCH=v3.25
    MINIROOTFS=alpine-minirootfs-3.25.0-aarch64.tar.gz
    REPOS="main=$BRANCH/main community=$BRANCH/community testing=edge/testing"
    PACKAGES="$PACKAGES eudev seatd seatd-launch weston weston-backend-drm weston-shell-desktop weston-terminal
      weston-clients font-dejavu xkeyboard-config libdisplay-info-tools mesa-dri-gallium mesa-egl mesa-gles
      mesa-gbm mesa-gl mesa-utils kmscube mesa-vulkan-virtio vulkan-loader vulkan-tools"
    OPTIONAL="glmark2@testing"
    # Only their headers, for wasmvm-clipboard.so: not installed.
    BUILD_PACKAGES="weston-dev wayland-dev pixman-dev libxkbcommon-dev"
    RAM=1024
    # The page shows its display by default (vm.json "display": #display=1 without one in the URL).
    VM_DISPLAY=1
    DISK=4096
    ;;
  *) echo "DEMO=$DEMO: alpine (the default) or desktop" >&2; exit 2 ;;
esac
DISK=${DISK_MIB:-$DISK}
WORK=$(realpath -m "${2:-${XDG_CACHE_HOME:-$HOME/.cache}/wasm-vm/$([ "$DEMO" = alpine ] && echo demo || echo "$DEMO")}")
B=$MIRROR/$BRANCH
umask 022
export LC_ALL=C
mkdir -p "$WORK"

# fetch <dir> <url>...: downloads into <dir> once (a fresh directory each time it isn't complete).
fetch() {
  local d=$1; shift
  [ -e "$d/.done" ] && return
  rm -rf "$d" && mkdir -p "$d"
  for u in "$@"; do (cd "$d" && curl -fsSLO --retry 3 "$u"); done
  touch "$d/.done"
}

fetch "$WORK/release" "$B/releases/aarch64/$MINIROOTFS" "$B/releases/aarch64/$MINIROOTFS.sha256"
(cd "$WORK/release" && sha256sum -c --quiet "$MINIROOTFS.sha256")
# The indexes change as the branches get updates: fetched every time, unless given. Each in
# index/<repository>/ (APKINDEX.tar.gz, APKINDEX, DESCRIPTION); REPO_PATH: the repositories' paths.
declare -A REPO_PATH
rm -rf "$WORK/index"
for r in $REPOS; do
  name=${r%%=*}
  REPO_PATH[$name]=${r#*=}
  mkdir -p "$WORK/index/$name"
  if [ -n "${ALPINE_INDEX:-}" ]; then
    if [ "$name" = main ]; then given=$ALPINE_INDEX; else given=$(dirname "$ALPINE_INDEX")/APKINDEX-$name.tar.gz; fi
    cp "$given" "$WORK/index/$name/APKINDEX.tar.gz.part"
  else
    curl -fsSL --retry 3 -o "$WORK/index/$name/APKINDEX.tar.gz.part" "$MIRROR/${REPO_PATH[$name]}/aarch64/APKINDEX.tar.gz"
  fi
  mv "$WORK/index/$name/APKINDEX.tar.gz.part" "$WORK/index/$name/APKINDEX.tar.gz"
  tar -xzf "$WORK/index/$name/APKINDEX.tar.gz" -C "$WORK/index/$name" APKINDEX DESCRIPTION
done
# label <repository>: its path without the branch, as SOURCES.txt names it (main, edge/testing).
label() { local p=${REPO_PATH[$1]}; echo "${p#"$BRANCH"/}"; }

# The packages wanted: ours, and the minirootfs's (in their latest versions, so every package
# installed is of the index).
MINI_PACKAGES=$(tar -xOzf "$WORK/release/$MINIROOTFS" ./lib/apk/db/installed | sed -n 's/^P://p' | tr '\n' ' ')

# The packages and their dependencies: "<repository><tab><name>-<version>.apk<tab><licence>" per
# line. The first repository with a package of a name has it. A dependency is a package name
# (<name>@<repository> as one) or something one provides (so:libc.musl-aarch64.so.1, cmd:sh,
# ...); a package of that name wins, else the provider with the highest k: (provider priority).
# "!name" (conflicts) is skipped. An optional package that can't be had, or one of whose
# dependencies can't, is left out with what it brought (index/left-out).
: > "$WORK/index/left-out"
awk -v want="$PACKAGES $MINI_PACKAGES" -v optional="$OPTIONAL" -v repos="$(for r in $REPOS; do printf '%s ' "${r%%=*}"; done)" \
    -v left_out="$WORK/index/left-out" '
  BEGIN { RS = ""; FS = "\n"; split(repos, repo_names, " ") }
  FILENAME != last_file { last_file = FILENAME; file++ }
  {
    pkg = ""; ver = ""; deps = ""; provides = ""; prio = 0; lic = ""
    for (i = 1; i <= NF; i++) {
      f = substr($i, 1, 2); v = substr($i, 3)
      if (f == "P:") pkg = v; else if (f == "V:") ver = v; else if (f == "D:") deps = v
      else if (f == "p:") provides = v; else if (f == "k:") prio = v + 0; else if (f == "L:") lic = v
    }
    if (pkg == "" || pkg in own) next
    version[pkg] = ver; depends[pkg] = deps; license[pkg] = lic; repo[pkg] = repo_names[file]
    own[pkg] = 1; prov[pkg] = pkg; provprio[pkg] = 1e9
    n = split(provides, list, " ")
    for (i = 1; i <= n; i++) {
      name = list[i]; sub(/=.*/, "", name)
      if (!(name in own) && (!(name in prov) || prio > provprio[name])) { prov[name] = pkg; provprio[name] = prio }
    }
  }
  function visit(dep,   name, p, n, i, list) {
    if (dep ~ /^!/) return
    name = dep; sub(/@.*$/, "", name); sub(/[<>=~].*$/, "", name)
    if (!(name in prov)) {
      print "nothing provides " dep (trying ? " (for the optional " trying ")" : "") > "/dev/stderr"
      if (trying) missing = 1; else failed = 1
      return
    }
    p = prov[name]
    if (p in chosen) return
    chosen[p] = 1; order[++count] = p
    n = split(depends[p], list, " ")
    for (i = 1; i <= n; i++) visit(list[i])
  }
  END {
    n = split(want, names, " ")
    for (i = 1; i <= n; i++) visit(names[i])
    n = split(optional, names, " ")
    for (i = 1; i <= n; i++) {
      before = count; trying = names[i]; missing = 0
      visit(names[i])
      if (missing) {
        for (k = before + 1; k <= count; k++) delete chosen[order[k]]
        count = before
        print names[i] > left_out
      }
      trying = ""
    }
    for (i = 1; i <= count; i++) print repo[order[i]] "\t" order[i] "-" version[order[i]] ".apk\t" license[order[i]]
    exit failed
  }' $(for r in $REPOS; do printf '%s ' "$WORK/index/${r%%=*}/APKINDEX"; done) > "$WORK/packages.txt"
# /etc/apk/world: ours (the optional ones that are in) and the minirootfs's.
INSTALLED=$PACKAGES
for o in $OPTIONAL; do
  if grep -qxF "$o" "$WORK/index/left-out"; then
    echo "warning: $o left out: it, or something it needs, isn't in the repositories" >&2
  else
    INSTALLED="$INSTALLED $o"
  fi
done
WORLD=$( (tar -xOzf "$WORK/release/$MINIROOTFS" ./etc/apk/world; printf '%s\n' $INSTALLED) | sort -u)
mkdir -p "$WORK/apk"
while IFS=$'\t' read -r repo apk _; do
  [ -s "$WORK/apk/$apk" ] && continue
  url=$MIRROR/${REPO_PATH[$repo]}/aarch64
  if ! curl -fsSL --retry 3 -o "$WORK/apk/$apk.part" "$url/$apk"; then
    echo "$apk is not on $url (any more): put it into $WORK/apk/" >&2
    exit 1
  fi
  mv "$WORK/apk/$apk.part" "$WORK/apk/$apk"
done < "$WORK/packages.txt"
# The packages only built with (BUILD_PACKAGES), in the same format, from the same repositories.
: > "$WORK/build-packages.txt"
for b in $BUILD_PACKAGES; do
  found=
  for r in $REPOS; do
    v=$(awk -v p="$b" 'BEGIN { RS = ""; FS = "\n" } { pkg = ""; ver = ""; lic = ""
        for (i = 1; i <= NF; i++) { f = substr($i, 1, 2); if (f == "P:") pkg = substr($i, 3); else if (f == "V:") ver = substr($i, 3); else if (f == "L:") lic = substr($i, 3) }
        if (pkg == p) { print ver "\t" lic; exit } }' "$WORK/index/${r%%=*}/APKINDEX")
    if [ -n "$v" ]; then printf '%s\t%s-%s.apk\t%s\n' "${r%%=*}" "$b" "${v%%$'\t'*}" "${v#*$'\t'}" >> "$WORK/build-packages.txt"; found=1; break; fi
  done
  [ -n "$found" ] || { echo "nothing provides $b (to build wasmvm-clipboard.so)" >&2; exit 1; }
done
while IFS=$'\t' read -r repo apk _; do
  [ -s "$WORK/apk/$apk" ] && continue
  curl -fsSL --retry 3 -o "$WORK/apk/$apk.part" "$MIRROR/${REPO_PATH[$repo]}/aarch64/$apk"
  mv "$WORK/apk/$apk.part" "$WORK/apk/$apk"
done < "$WORK/build-packages.txt"

# The root filesystem: the minirootfs (its packages' scripts have run: busybox's links), then
# every package on top, the kernel too (/boot, /lib/modules).
R=$WORK/rootfs
P=$WORK/pkg
rm -rf "$R" "$P" "$WORK/db" && mkdir -p "$R" "$WORK/db/scripts"
tar -xpzf "$WORK/release/$MINIROOTFS" -C "$R"
: > "$WORK/db/installed"
: > "$WORK/db/triggers"
while IFS=$'\t' read -r repo apk _; do
  # The package's signature, control files (.PKGINFO, its scripts) and files, in a directory of
  # its own: its database entry is made from them, then its files go on top of the root.
  rm -rf "$P" && mkdir -p "$P"
  tar -xpzf "$WORK/apk/$apk" -C "$P" --warning=no-unknown-keyword
  pkginfo() { sed -n "s/^$1 = //p" "$P/.PKGINFO"; }
  name=$(pkginfo pkgname)
  # The identity apk knows the package by (the APKINDEX's C:, the SHA-1 of its control part), in hex.
  csum=$(awk -v p="$name" 'BEGIN { RS = ""; FS = "\n" } { for (i = 1; i <= NF; i++) if ($i == "P:" p) for (i = 1; i <= NF; i++) if ($i ~ /^C:/) print substr($i, 3) }' "$WORK/index/$repo/APKINDEX")
  hex=$(printf '%s' "${csum#Q1}" | base64 -d | od -An -v -tx1 | tr -d ' \n')
  for s in "$P"/.pre-* "$P"/.post-* "$P"/.trigger; do
    if [ -e "$s" ]; then install -m 755 "$s" "$WORK/db/scripts/$name-$(pkginfo pkgver).X1$hex.${s##*/.}"; fi
  done
  triggers=$(pkginfo triggers | tr '\n' ' ')
  replaces=$(pkginfo replaces | tr '\n' ' ')
  priority=$(pkginfo replaces_priority)
  if [ -e "$P/.trigger" ] && [ -n "$triggers" ]; then echo "$csum ${triggers% }" >> "$WORK/db/triggers"; fi
  # The SHA-1 of every file's data (from the archive: some files their owner may not read, such
  # as bin/bbsuid, 4111) and every symlink's target: "<hex> <path>". Hard links: their target's.
  rm -f "$P"/.PKGINFO "$P"/.SIGN.* "$P"/.pre-* "$P"/.post-* "$P"/.trigger
  tar -xzf "$WORK/apk/$apk" --warning=no-unknown-keyword \
    --to-command='printf "%s %s\n" "$(sha1sum | cut -c1-40)" "$TAR_FILENAME"' > "$WORK/db/sums"
  (cd "$P" && find . -type l -printf '%P\0%l\0') | while IFS= read -r -d '' path && IFS= read -r -d '' target; do
    echo "$(printf '%s' "$target" | sha1sum | cut -d' ' -f1) $path"
  done >> "$WORK/db/sums"
  # Its entry in /lib/apk/db/installed: the APKINDEX's lines, r: and q: from .PKGINFO, then its
  # directories (F:, with M:uid:gid:mode when not 0:0:755) in the archive's order, each with its
  # files (R:, a:uid:gid:mode when not 0:0:644, Z: the SHA-1 as Q1 and base64).
  tar -tvzf "$WORK/apk/$apk" --numeric-owner --quoting-style=literal --warning=no-unknown-keyword |
    awk -v p="$name" -v replaces="$replaces" -v priority="$priority" \
      -v index_file="$WORK/index/$repo/APKINDEX" -v sums="$WORK/db/sums" '
    function mode(perm,   m, i, c) {
      m = 0
      for (i = 2; i <= 10; i++) {
        c = substr(perm, i, 1)
        m = m * 2 + (c != "-" && c != "S" && c != "T")
      }
      if (substr(perm, 4, 1) ~ /[sS]/) m += 2048
      if (substr(perm, 7, 1) ~ /[sS]/) m += 1024
      if (substr(perm, 10, 1) ~ /[tT]/) m += 512
      return sprintf("%o", m)
    }
    function b64(h,   chars, out, i, n, v, k, bytes) {
      chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
      out = ""
      for (i = 1; i <= length(h); i += 6) {
        n = length(substr(h, i, 6)) / 2; v = 0
        for (k = 0; k < 3; k++) v = v * 256 + (k < n ? hexval[substr(h, i + 2 * k, 2)] : 0)
        for (k = 0; k < 4; k++) out = out (k <= n ? substr(chars, int(v / 2 ^ (18 - 6 * k)) % 64 + 1, 1) : "=")
      }
      return out
    }
    BEGIN {
      for (i = 0; i < 256; i++) hexval[sprintf("%02x", i)] = i
      while ((getline line < sums) > 0) sum[substr(line, 42)] = substr(line, 1, 40)
      RS = ""; FS = "\n"
      while ((getline < index_file) > 0) for (i = 1; i <= NF; i++) if ($i == "P:" p) print
      RS = "\n"; FS = " "
      sub(/ $/, "", replaces)
      if (replaces != "") print "r:" replaces
      if (priority != "") print "q:" priority
    }
    {
      # "<perm> <uid>/<gid> <size> <date> <time> <name>[ -> <target>]"
      perm = $1; split($2, owner, "/")
      line = $0; for (i = 1; i <= 5; i++) sub(/^[^ ]+ +/, "", line)
      if (line ~ /^\.[^\/]*$/) next
      kind = substr(perm, 1, 1)
      if (kind == "l") sub(/ -> .*/, "", line)
      if (kind == "h") { target = line; sub(/^.* link to /, "", target); sub(/ link to .*/, "", line); sum[line] = sum[target] }
      acl = owner[1] ":" owner[2] ":" mode(perm)
      if (kind == "d") {
        sub(/\/$/, "", line)
        if (!(line in seen)) { seen[line] = 1; dirs[++ndirs] = line }
        if (acl != "0:0:755") dacl[line] = acl
        next
      }
      dir = line; file = line
      if (sub(/\/[^\/]*$/, "", dir)) sub(/^.*\//, "", file); else dir = ""
      if (!(dir in seen)) { seen[dir] = 1; dirs[++ndirs] = dir }
      if (!(line in sum)) { print "no checksum for " line > "/dev/stderr"; exit 1 }
      files[dir] = files[dir] "R:" file "\n" (acl != "0:0:644" ? "a:" acl "\n" : "") "Z:Q1" b64(sum[line]) "\n"
    }
    END {
      for (i = 1; i <= ndirs; i++) {
        print "F:" dirs[i]
        if (dirs[i] in dacl) print "M:" dacl[dirs[i]]
        printf "%s", files[dirs[i]]
      }
      print ""
    }' >> "$WORK/db/installed"
  tar -xpzf "$WORK/apk/$apk" -C "$R" --warning=no-unknown-keyword --anchored \
    --exclude=.PKGINFO --exclude='.SIGN.*' --exclude='.pre-*' --exclude='.post-*' --exclude=.trigger
done < "$WORK/packages.txt"
rm -rf "$P"
# A directory of several packages has the mode of the first one (apk's owner of the directory,
# unless one replaces the other: none here), not the last one's: var/empty is alpine-baselayout's
# 555, not openssh-client-common's 755.
awk '/^F:/ { d = substr($0, 3); n[d]++; if (n[d] == 1) mode[d] = "755"; next }
     /^M:/ { if (n[d] == 1) { split(substr($0, 3), a, ":"); mode[d] = a[3] } }
     END { for (d in n) if (n[d] > 1 && d != "") print mode[d], d }' "$WORK/db/installed" |
  while read -r mode dir; do chmod "$mode" "$R/$dir"; done
install -m 644 "$WORK/db/installed" "$WORK/db/triggers" "$R/lib/apk/db/"
rm -f "$R/lib/apk/db/scripts.tar.gz"
EPOCH=$(awk '/^t:/ { t = substr($0, 3) + 0; if (t > max) max = t } END { print max }' "$WORK/db/installed")
(cd "$WORK/db/scripts" && tar -cf - --format=gnu --owner=0 --group=0 --numeric-owner --mtime="@$EPOCH" -- *) |
  gzip -9n > "$R/lib/apk/db/scripts.tar.gz"
chmod 644 "$R/lib/apk/db/scripts.tar.gz"
printf '%s\n' $WORLD > "$R/etc/apk/world"
# The repositories of other branches as tagged ones (@testing <mirror>/edge/testing), on the
# minirootfs's mirror: their packages are in world as <name>@<tag>.
mirror_base=$(sed -n "s|/$BRANCH/main\$||p" "$R/etc/apk/repositories" | head -1)
for r in $REPOS; do
  case ${r#*=} in "$BRANCH"/*) ;; *) echo "@${r%%=*} $mirror_base/${r#*=}" >> "$R/etc/apk/repositories" ;; esac
done
KVER=$(basename "$(ls -d "$R"/lib/modules/[0-9]*)")

# The display's console cursor doesn't blink (it stays shown): a blink is a redraw five times a
# second, all the guest does while it's idle.
cat > "$R/etc/inittab" <<'EOT'
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::sysinit:/bin/sh -c 'echo 0 > /sys/class/graphics/fbcon/cursor_blink' 2>/dev/null
::wait:/sbin/openrc default
ttyAMA0::respawn:/sbin/getty -L -n -l /usr/local/sbin/autologin 0 ttyAMA0 xterm-256color
tty1::respawn:/sbin/getty -n -l /usr/local/sbin/autologin 38400 tty1 linux
hvc0::respawn:/usr/local/sbin/hvc-getty hvc0
hvc1::respawn:/usr/local/sbin/hvc-getty hvc1
::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
EOT
mkdir -p "$R/usr/local/sbin"
printf '#!/bin/sh\nexec /bin/login -f root\n' > "$R/usr/local/sbin/autologin"
# The page's extra terminals ("+ Terminal": virtio-console's ports, hvc0 and hvc1): a getty on each
# that logs root in at the first Enter (-w; the page types one when it opens the terminal), so
# nothing runs for a terminal nobody opened. A machine without them (check mode, other hosts) gets
# no getty there: a sleep instead of one failing every second.
cat > "$R/usr/local/sbin/hvc-getty" <<'EOT'
#!/bin/sh
[ -e "/sys/class/tty/$1" ] && stty -F "/dev/$1" >/dev/null 2>&1 || exec sleep 2147483647
exec /sbin/getty -w -L -n -l /usr/local/sbin/autologin 0 "$1" xterm-256color
EOT
chmod 755 "$R/usr/local/sbin/autologin" "$R/usr/local/sbin/hvc-getty"
for t in ttyAMA0 tty1 hvc0 hvc1; do grep -qx $t "$R/etc/securetty" 2>/dev/null || echo $t >> "$R/etc/securetty"; done
sed -i 's/^root:[^:]*:/root::/' "$R/etc/shadow"
# root's shell is bash (it asks the terminal for its size before each command: winsize.sh, below).
sed -i '/^root:/s|:/bin/sh$|:/bin/bash|' "$R/etc/passwd"
# The terminal's size on the serial console, which can't carry it: before each command (PS0) the
# shell asks the terminal (the page's xterm.js answers CSI 18 t with CSI 8;rows;cols t) and sets it
# with stty when it changed, so programs see the page's size, after it changed too. Not while input
# is waiting (a paste, typing ahead): it would be read with the answer. read writes the question
# itself (-p), after it turned the echo off, so an answer that comes at once isn't echoed. On
# wasm-vm (the device tree's model) the console is the page, which always answers: the shell
# waits for it however slow the page is (a busy tab, check mode), so no answer comes late, into a
# command's input or onto the prompt. Elsewhere a terminal that doesn't answer within 2 s isn't
# asked again in that shell.
mkdir -p "$R/etc/profile.d"
cat > "$R/etc/profile.d/winsize.sh" <<'EOT'
if [ -n "$BASH_VERSION" ] && [[ $- == *i* ]]; then
  case $(tty 2>/dev/null) in
  /dev/ttyAMA* | /dev/ttyS* | /dev/hvc*)
    __winsize_t=(-t 2)
    { read -r -d '' __winsize_m; [[ $__winsize_m == wasm-vm* ]] && __winsize_t=(); } 2>/dev/null </proc/device-tree/model
    __winsize() {
      local reply
      [ -z "${__winsize_off-}" ] || return
      {
        read -t 0 && return
        # (A terminal that doesn't answer: not asked again.)
        IFS= read -rs -d t "${__winsize_t[@]}" -p $'\e[18t' reply || { __winsize_off=1; return; }
      } </dev/tty >/dev/tty 2>/dev/tty
      [[ $reply =~ \[8\;([0-9]+)\;([0-9]+)$ ]] || return
      [ "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}" = "${__winsize_set-}" ] && return
      stty rows "${BASH_REMATCH[1]}" cols "${BASH_REMATCH[2]}" </dev/tty
      __winsize_set="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    }
    __winsize
    PS0='${ __winsize; }'
    ;;
  esac
fi
EOT
echo '/dev/vda / ext4 rw,noatime 0 1' > "$R/etc/fstab"
echo wasm-vm > "$R/etc/hostname"
cat > "$R/etc/motd" <<'EOT'
Alpine Linux on wasm-vm: an aarch64 VM in your browser tab (https://github.com/Rasek91/wasm-vm).
Disk writes stay in this browser (OPFS); "Reset disk" starts over. Networking: a Wisp server
(`wasm-vm wisp`) or Tailscale, on the start page's Network or in Settings, then try
  wget -qO- https://example.com     curl -I https://alpinelinux.org     apk update
Files dropped on the page (or added with Files) are in /root/share; files copied there can be
downloaded with the page's Files.

EOT
# Networking: eth0 on DHCP (busybox udhcpc through ifupdown-ng), when the machine has a network
# card (#wisp=, #net=): without one, networking brings up lo alone (no failing eth0).
cat > "$R/etc/network/interfaces" <<'EOT'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOT
# The display's keyboard layout (#display=...&kbd=, web/keymap.js): the kernel command line's
# wasmvm.kbd=<layout>[-<variant>] (none: us) is the console's keymap (kbd-bkeymaps' file of that
# name, busybox loadkmap: wasmvm-boot) and Weston's xkb layout (weston.sh).
mkdir -p "$R/usr/local/bin"
cat > "$R/usr/local/bin/wasmvm-kbd" <<'EOT'
#!/bin/sh
# Prints the display's keyboard layout from the kernel command line (wasmvm.kbd=, else us).
for a in $(cat /proc/cmdline); do
  case $a in wasmvm.kbd=*) kbd=${a#wasmvm.kbd=} ;; esac
done
echo "${kbd:-us}"
EOT
chmod 755 "$R/usr/local/bin/wasmvm-kbd"
printf '%s\n' '# eth0 only when the machine has it (the page'"'"'s network card: #wisp=, #net=).' \
  '[ -e /sys/class/net/eth0 ] || cfgfile=/etc/network/interfaces.lo' > "$R/etc/conf.d/networking"
printf 'auto lo\niface lo inet loopback\n' > "$R/etc/network/interfaces.lo"
# A lean boot: every OpenRC service costs the emulated CPU a few tenths of a second, so the
# runlevels have only what the VM needs. wasmvm-boot does in one service what devfs's neighbours
# did in several: /sys (sysfs mounted debugfs, tracefs, pstore, bpf and more too), the console's log
# level (dmesg), the login records (bootmisc) and the drivers of the devices there are, as hwdrivers
# loads them (virtio_net with a network card; #display=: virtio-gpu, fbcon, virtio-input, evdev;
# 9p with a shared folder), without hwdrivers' busybox mdev (devtmpfs has the device nodes), and
# the console's keymap (wasmvm.kbd=, above). Left
# out: modules (/etc/modules), bootmisc's /tmp cleaning and hwclock (the kernel set the clock from
# the RTC already: osclock is the clock). OpenRC's dependency cache (savecache) stays off: a tab
# closed during the boot leaves it empty on the disk, and the next boot then starts no service.
cat > "$R/etc/init.d/wasmvm-boot" <<'EOT'
#!/sbin/openrc-run
description="wasm-vm's boot: /sys, the console's log level, the login records, the drivers of the devices there are and the console's keymap"

depend() {
	after devfs
	keyword -docker -lxc -podman -prefix -systemd-nspawn -vserver -wsl
}

start() {
	mountinfo -q /sys || mount -n -t sysfs -o noexec,nosuid,nodev sysfs /sys
	dmesg -n 1
	: > /run/utmp && chgrp utmp /run/utmp && chmod 0664 /run/utmp
	[ -e /var/log/wtmp ] || { : > /var/log/wtmp && chgrp utmp /var/log/wtmp && chmod 0664 /var/log/wtmp; }
	ebegin "Loading hardware drivers"
	# Twice, as hwdrivers does: the first drivers add devices (virtio-gpu's fb0, the input devices).
	for i in 1 2; do
		find /sys/devices -name modalias -type f -print0 2>/dev/null | xargs -0 sort -u | xargs modprobe -b -a 2>/dev/null
	done
	[ -e /dev/fb0 ] && ! [ -e /sys/module/fbcon ] && modprobe -b -q fbcon
	eend 0
	# The display's keyboard layout (wasmvm.kbd=) as the console's keymap.
	kbd=$(/usr/local/bin/wasmvm-kbd)
	[ "$kbd" = us ] || zcat "/usr/share/bkeymaps/${kbd%%-*}/$kbd.bmap.gz" | loadkmap || ewarn "no $kbd keymap"
}
EOT
chmod 755 "$R/etc/init.d/wasmvm-boot"
for s in sysinit:devfs sysinit:wasmvm-boot boot:osclock boot:hostname boot:syslog boot:networking; do
  lvl=${s%%:*}; svc=${s#*:}
  mkdir -p "$R/etc/runlevels/$lvl" && ln -sf "/etc/init.d/$svc" "$R/etc/runlevels/$lvl/$svc"
done
mkdir -p "$R/etc/runlevels/default" "$R/etc/runlevels/shutdown"
# The page's shared folder (#share=; on by default), mounted at /root/share before the login when
# the machine has one with the tag share: the page's "Files" puts files there and downloads them.
# No cache, so the guest sees the files the page adds at once and the page the guest's writes.
cat > "$R/etc/init.d/share" <<'EOT'
#!/sbin/openrc-run
description="Mounts the page's shared folder at /root/share"

depend() {
	after modules
}

start() {
	modprobe -q 9pnet_virtio 2>/dev/null
	grep -qs share /sys/bus/virtio/drivers/9pnet_virtio/virtio*/mount_tag || return 0
	mountpoint -q /root/share && return 0
	ebegin "Mounting the page's shared folder at /root/share"
	mkdir -p /root/share
	mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 share /root/share
	eend $?
}
EOT
chmod 755 "$R/etc/init.d/share"
ln -sf /etc/init.d/share "$R/etc/runlevels/default/share"
grep -qx /bin/bash "$R/etc/shells" || echo /bin/bash >> "$R/etc/shells"

# The desktop: Weston (at boot: /etc/init.d/desktop; by hand: weston.sh, weston-gl.sh) with udevd
# for libinput and seatd-launch for the seat, its clients' environment in every login shell, and Mesa.
if [ "$DEMO" = desktop ]; then
  cat > "$R/etc/motd" <<'EOT'
Alpine Linux with Weston and Mesa on wasm-vm: an aarch64 VM in your browser tab
(https://github.com/Rasek91/wasm-vm). Disk writes stay in this browser (OPFS); "Reset disk" starts
over. The desktop starts by itself on the display: Weston with a weston-terminal (the panel's icon
opens more); rc-service desktop stop|start stops and starts it, #desktop=0 in the URL keeps it off
(weston.sh then starts it by hand, weston-gl.sh with the GL renderer). With &gpu=virgl in the URL
the guest has 3D: Mesa's virgl driver, drawn with the page's WebGL 2 (OpenGL ES 3.0, OpenGL 3.1),
and the desktop uses Weston's GL renderer. Then try, here or in a weston-terminal:
  eglinfo -B -p gbm     the renderer: virgl (wasm-vm WebGL 2)
  glmark2-es2-wayland   GL clients on the desktop
  kmscube               a spinning cube on the display (without the desktop: rc-service desktop stop)
With &gpu=venus (or &gpu=virgl,venus) it has Vulkan 1.1 too, drawn with the page's WebGPU:
vulkaninfo --summary, and on the (pixman) desktop: vkcube --wsi wayland. Networking: a Wisp
server (`wasm-vm wisp`) or Tailscale, on the start page's Network or in Settings. Files dropped on the
page (or added with Files) are in /root/share, and the page's Files downloads the files there.

EOT
  mkdir -p "$R/etc/xdg/weston"
  cat > "$R/etc/xdg/weston/weston.ini" <<'EOT'
[core]
idle-time=0
require-input=false

[shell]
background-color=0xff1f4e79
panel-position=top
clock-format=seconds
animation=none
startup-animation=none
EOT
  mkdir -p "$R/usr/local/bin" "$R/etc/profile.d"
  cat > "$R/usr/local/bin/weston.sh" <<'EOT'
#!/bin/sh
# Starts Weston on the display (#display=): drm backend, desktop shell, the pixman renderer
# (weston-gl.sh: the GL renderer, 3D with #display=...&gpu=virgl), udevd for libinput. Its log:
# /tmp/weston.log. Clients: XDG_RUNTIME_DIR=/tmp/xdg WAYLAND_DISPLAY=wayland-1 (/etc/profile.d/wayland.sh).
# WESTON_TERMINAL=1: a maximized weston-terminal once it's up (Weston's [autolaunch]);
# WESTON_FOREGROUND=1: Weston runs in the foreground (the desktop service, /etc/init.d/desktop,
# starts it so). By hand it starts in the background through start-stop-daemon, not the shell's
# `&`: a script's background job ignores Ctrl-C (SIGINT), and Weston's clients, the terminals,
# their shells and what they run, would too.
renderer=${WESTON_RENDERER:-pixman}
if pgrep -x weston >/dev/null; then
  echo "Weston runs on the display already (the desktop started at boot): rc-service desktop stop stops it"
  exit 0
fi
pgrep udevd >/dev/null || udevd --daemon
udevadm trigger --action=add && udevadm settle
# The font cache, once (a few seconds here; it stays on the disk).
[ -e /var/cache/fontconfig/.done ] || { fc-cache -f >/dev/null 2>&1; mkdir -p /var/cache/fontconfig; touch /var/cache/fontconfig/.done; }
export XDG_RUNTIME_DIR=/tmp/xdg
mkdir -p -m 0700 $XDG_RUNTIME_DIR
# (/tmp outlives a boot here: the socket of a Weston before is gone with it.)
rm -f $XDG_RUNTIME_DIR/wayland-1 $XDG_RUNTIME_DIR/wayland-1.lock
# A copy of weston.ini (the user's, else /etc/xdg's) with the display's keyboard layout
# (#display=...&kbd=: wasmvm.kbd=<layout>[-<variant>]) in [keyboard], unless it has a keymap_layout
# of its own, and with WESTON_TERMINAL=1 the terminal as [autolaunch], unless it has one.
kbd=$(/usr/local/bin/wasmvm-kbd)
conf=${XDG_CONFIG_HOME:-$HOME/.config}/weston.ini
[ -e "$conf" ] || conf=/etc/xdg/weston/weston.ini
layout=; variant=
if ! grep -q '^keymap_layout' "$conf"; then
  layout="keymap_layout=${kbd%%-*}"
  case $kbd in *-*) variant="keymap_variant=${kbd#*-}" ;; esac
fi
terminal=
[ "${WESTON_TERMINAL:-0}" = 1 ] && ! grep -q '^\[autolaunch\]' "$conf" && terminal=/usr/local/bin/wasmvm-terminal
awk -v layout="$layout" -v variant="$variant" -v terminal="$terminal" '
  { print } /^\[keyboard\]/ && layout { print layout; if (variant) print variant; done = 1 }
  END { if (layout && !done) { print "[keyboard]"; print layout; if (variant) print variant }
        if (terminal) { print "[autolaunch]"; print "path=" terminal } }' "$conf" > $XDG_RUNTIME_DIR/weston.ini
set -- --config=$XDG_RUNTIME_DIR/weston.ini "$@"
# wasmvm-clipboard.so shares the clipboard with the page (its Clipboard button, Ctrl+Shift+V on the
# display): the selection's text, both ways.
set -- --backend=drm --renderer="$renderer" --shell=desktop --socket=wayland-1 \
  --log=/tmp/weston${WESTON_LOG_SUFFIX:-}.log --modules=/usr/local/lib/weston/wasmvm-clipboard.so "$@"
[ "${WESTON_FOREGROUND:-0}" = 1 ] && exec seatd-launch -- weston "$@"
start-stop-daemon --start --background --exec /usr/bin/seatd-launch -- -- weston "$@"
echo "Weston ($renderer renderer) is starting on the display; its log: /tmp/weston${WESTON_LOG_SUFFIX:-}.log"
EOT
  cat > "$R/usr/local/bin/wasmvm-terminal" <<'EOT'
#!/bin/sh
# The desktop's first terminal (weston.sh's WESTON_TERMINAL=1: Weston's [autolaunch] runs it).
exec weston-terminal --maximized >/tmp/weston-terminal.log 2>&1
EOT
  cat > "$R/usr/local/bin/weston-gl.sh" <<'EOT'
#!/bin/sh
# Weston with its GL renderer: weston.sh. With #display=...&gpu=virgl it renders with Mesa's virgl
# driver; without it Mesa falls back to llvmpipe (slow): weston.sh (pixman) is the better choice then.
WESTON_RENDERER=gl WESTON_LOG_SUFFIX=-gl exec /usr/local/bin/weston.sh "$@"
EOT
  # The desktop at boot: Weston with a weston-terminal, root's (as its login on the console has
  # them), in the background next to the console's login. With a display only (/dev/dri/card0, which
  # wasmvm-boot's drivers make); the kernel command line's wasmvm.desktop= (the page's #desktop=)
  # picks: 0 not at boot, gl Weston's GL renderer (the page asks for it with &gpu=virgl), pixman
  # (the default) the pixman renderer.
  cat > "$R/usr/local/bin/wasmvm-desktop" <<'EOT'
#!/bin/bash
# Weston's desktop with a weston-terminal (/etc/init.d/desktop runs it): $1 the renderer (pixman, gl).
# (bash: /etc/profile.d has bash's files too.)
cd /root || exit 1
export HOME=/root USER=root LOGNAME=root SHELL=/bin/bash
. /etc/profile
i=0
while ! [ -e /dev/dri/card0 ]; do
  i=$((i + 1)); [ $i -gt 50 ] && { echo "no /dev/dri/card0: no display for the desktop"; exit 1; }
  sleep 0.1
done
[ "$1" = gl ] && export WESTON_RENDERER=gl WESTON_LOG_SUFFIX=-gl
WESTON_TERMINAL=1 WESTON_FOREGROUND=1 exec /usr/local/bin/weston.sh
EOT
  cat > "$R/etc/init.d/desktop" <<'EOT'
#!/sbin/openrc-run
description="Weston's desktop on the display with a weston-terminal (wasmvm.desktop=0: not at boot)"
pidfile=/run/desktop.pid

depend() {
	keyword -docker -lxc -podman -prefix -systemd-nspawn -vserver -wsl
}

start() {
	mode=pixman
	for a in $(cat /proc/cmdline); do
		case $a in wasmvm.desktop=*) mode=${a#wasmvm.desktop=} ;; esac
	done
	if [ "$mode" = 0 ]; then
		einfo "The desktop isn't started at boot (wasmvm.desktop=0): weston.sh starts it"
		return 0
	fi
	# (No display, no desktop: nothing to do.)
	[ -e /sys/class/drm/card0 ] || return 0
	ebegin "Starting the desktop on the display (Weston, $mode renderer)"
	start-stop-daemon --start --background --make-pidfile --pidfile "$pidfile" \
		--stdout /tmp/desktop.log --stderr /tmp/desktop.log --exec /usr/local/bin/wasmvm-desktop -- "$mode"
	eend $?
}

stop() {
	ebegin "Stopping the desktop"
	pkill -x weston-terminal
	pkill -x weston
	i=0
	while pgrep -x weston >/dev/null && [ $i -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
	rm -f "$pidfile"
	eend 0
}
EOT
  chmod 755 "$R/usr/local/bin/weston.sh" "$R/usr/local/bin/weston-gl.sh" "$R/usr/local/bin/wasmvm-desktop" \
    "$R/usr/local/bin/wasmvm-terminal" "$R/etc/init.d/desktop"
  ln -sf /etc/init.d/desktop "$R/etc/runlevels/default/desktop"
  printf 'export XDG_RUNTIME_DIR=/tmp/xdg WAYLAND_DISPLAY=wayland-1\n' > "$R/etc/profile.d/wayland.sh"
  # The clipboard module (build/wasmvm-clipboard.c), against the headers of BUILD_PACKAGES (in a
  # directory of their own) and resolved in Weston's process: no libc of its own to need.
  S=$WORK/build-sysroot
  rm -rf "$S" && mkdir -p "$S"
  while IFS=$'\t' read -r _ apk _; do
    tar -xzf "$WORK/apk/$apk" -C "$S" --warning=no-unknown-keyword usr/include
  done < "$WORK/build-packages.txt"
  I=$S/usr/include
  "${ZIG:-zig}" cc -target aarch64-linux-musl -c -fPIC -O2 -Wall -Wextra -Wno-unused-parameter -Werror \
    -I"$(echo "$I"/libweston-*)" -I"$I/pixman-1" -I"$I" -o "$S/wasmvm-clipboard.o" "$REPO/build/wasmvm-clipboard.c"
  mkdir -p "$R/usr/local/lib/weston"
  "${ZIG:-zig}" cc -target aarch64-linux-musl -shared -nostdlib -s -o "$R/usr/local/lib/weston/wasmvm-clipboard.so" "$S/wasmvm-clipboard.o"
  chmod 755 "$R/usr/local/lib/weston/wasmvm-clipboard.so"
fi

# The same files with the same times give the same image: everything the build touched gets the
# newest package's build time (as SOURCE_DATE_EPOCH clamps).
find "$R" -newermt "@$EPOCH" -print0 | xargs -0r touch -h -d "@$EPOCH"

# The zboot header: the payload's offset and size at 8 and 12, its compression's name at 24.
kernel=$(mktemp "$WORK/Image.XXXXXX.zst")
trap 'rm -f "$kernel"' EXIT
zboot="$R/boot/vmlinuz-virt"
[ "$(dd if="$zboot" bs=1 skip=24 count=4 status=none)" = gzip ] || { echo "$zboot: not a gzip zboot image" >&2; exit 1; }
dd if="$zboot" iflag=skip_bytes,count_bytes skip=$(($(od -An -tu4 -j8 -N4 "$zboot"))) count=$(($(od -An -tu4 -j12 -N4 "$zboot"))) status=none |
  gzip -dc | zstd -q --ultra -22 -T1 -f -o "$kernel"
rm -rf "$OUT"
"$WASM_VM" image --rootfs "$R" --kernel "$kernel" --modules "$R/lib/modules/$KVER" --out "$OUT" --size "$DISK" ${RAM:+--ram "$RAM"} ${VM_DISPLAY:+--display "$VM_DISPLAY"}
{
  if [ "$DEMO" = alpine ]; then
    echo "The demo image of wasm-vm (build/demo-image.sh): Alpine Linux $BRANCH for aarch64, kernel $KVER,"
    echo "made of the files below from $B, each under its own licence (SPDX, from the"
    echo "APKINDEX). Their sources: https://gitlab.alpinelinux.org/alpine/aports (branch ${BRANCH#v}-stable) and"
    echo "https://distfiles.alpinelinux.org. Columns: sha256, file, licence. The package index it was built"
    echo "from is APKINDEX.tar.gz next to this file: ALPINE_INDEX=<it> build/demo-image.sh builds this image again."
  else
    echo "The $DEMO demo image of wasm-vm (DEMO=$DEMO build/demo-image.sh): Alpine Linux $BRANCH for aarch64 with"
    echo "Weston and Mesa, kernel $KVER, made of the files below from $B (edge/...: from"
    echo "$MIRROR/edge), each under its own licence (SPDX, from the APKINDEX). Their sources:"
    echo "https://gitlab.alpinelinux.org/alpine/aports (branch ${BRANCH#v}-stable; edge: master) and"
    echo "https://distfiles.alpinelinux.org. Columns: sha256, file, licence. The package indexes it was built"
    echo "from are APKINDEX.tar.gz (main) and APKINDEX-<repository>.tar.gz next to this file:"
    echo "ALPINE_INDEX=<APKINDEX.tar.gz> DEMO=$DEMO build/demo-image.sh builds this image again."
  fi
  echo
  for r in $REPOS; do
    name=${r%%=*}
    echo "$(sha256sum "$WORK/index/$name/APKINDEX.tar.gz" | cut -d' ' -f1)  $(label "$name")/aarch64/APKINDEX.tar.gz  (the package index, $(cat "$WORK/index/$name/DESCRIPTION"))"
  done
  (cd "$WORK/release" && echo "$(sha256sum "$MINIROOTFS" | cut -d' ' -f1)  releases/aarch64/$MINIROOTFS  (the packages below it)")
  while IFS=$'\t' read -r repo apk lic; do
    echo "$(sha256sum "$WORK/apk/$apk" | cut -d' ' -f1)  $(label "$repo")/aarch64/$apk  $lic"
  done < "$WORK/packages.txt"
  if [ -s "$WORK/build-packages.txt" ]; then
    echo
    echo "Only their headers, to build /usr/local/lib/weston/wasmvm-clipboard.so (build/wasmvm-clipboard.c):"
    while IFS=$'\t' read -r repo apk lic; do
      echo "$(sha256sum "$WORK/apk/$apk" | cut -d' ' -f1)  $(label "$repo")/aarch64/$apk  $lic"
    done < "$WORK/build-packages.txt"
  fi
} > "$OUT/SOURCES.txt"
for r in $REPOS; do
  name=${r%%=*}
  cp "$WORK/index/$name/APKINDEX.tar.gz" "$OUT/APKINDEX$([ "$name" = main ] || echo "-$name").tar.gz"
done
du -sh "$OUT"
