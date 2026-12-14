#!/bin/bash
# Builds the demo image: Alpine Linux for aarch64 (busybox, OpenRC, bash, curl, ssh) with its
# linux-virt kernel, root logged in on the console, eth0 on DHCP (with #wisp=), as an image
# directory for ?image= (`wasm-vm image`: vm.json, kernel, initrd, chunks/).
#   build/demo-image.sh <out dir> [work dir]
# Everything comes from the Alpine mirror over HTTPS (ALPINE_MIRROR, default dl-cdn): the
# minirootfs release (checked against its .sha256) and the latest packages of the branch, resolved
# with their dependencies from its APKINDEX. Downloads are kept in the work dir (default
# ${XDG_CACHE_HOME:-~/.cache}/wasm-vm/demo); nothing from them runs on the host (the .apk files are
# only extracted with tar). <out dir>/SOURCES.txt lists every file used, with its sha256, the
# APKINDEX's too (and its version, e.g. v3.24.4-272-g271f7eddc5f), and <out dir>/APKINDEX.tar.gz is
# that index. ALPINE_INDEX=<an APKINDEX.tar.gz> builds from that index instead of the branch's
# current one (an image's own APKINDEX.tar.gz rebuilds it exactly, with this script as it was):
# its packages come from the work dir's apk/ if they are there, else from the mirror, as long as
# it still has them (it keeps only a branch's latest versions).
# The packages are installed as apk would install them, but for their scripts (the minirootfs ran
# the ones that matter, busybox's links): the apk database (/lib/apk/db/installed, scripts.tar.gz,
# triggers, /etc/apk/world) records every one of them, from the APKINDEX, their .PKGINFO and their
# files, so apk in the guest sees them installed. Times are clamped to the newest package's build
# time: the same index gives the same image, byte for byte, on any machine.
# Needs: curl, tar (GNU), gzip, awk, sha1sum, sha256sum, base64, od, and zig-out/bin/wasm-vm
# (`zig build`; or $WASM_VM).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "$1")
WORK=$(realpath -m "${2:-${XDG_CACHE_HOME:-$HOME/.cache}/wasm-vm/demo}")
WASM_VM=${WASM_VM:-$REPO/zig-out/bin/wasm-vm}
BRANCH=v3.24
MINIROOTFS=alpine-minirootfs-3.24.0-aarch64.tar.gz
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
B=$MIRROR/$BRANCH
PACKAGES="alpine-base openrc busybox-openrc bash curl ssl_client ca-certificates-bundle openssh-client-default linux-virt"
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
# The index changes as the branch gets updates: fetched every time, unless one is given.
if [ -n "${ALPINE_INDEX:-}" ]; then
  cp "$ALPINE_INDEX" "$WORK/APKINDEX.tar.gz.part"
else
  curl -fsSL --retry 3 -o "$WORK/APKINDEX.tar.gz.part" "$B/main/aarch64/APKINDEX.tar.gz"
fi
rm -rf "$WORK/index" && mkdir -p "$WORK/index"
mv "$WORK/APKINDEX.tar.gz.part" "$WORK/index/APKINDEX.tar.gz"
tar -xzf "$WORK/index/APKINDEX.tar.gz" -C "$WORK/index" APKINDEX DESCRIPTION
INDEX_VERSION=$(cat "$WORK/index/DESCRIPTION")

# The packages wanted: ours, and the minirootfs's (in their latest versions, so every package
# installed is of the index); /etc/apk/world: ours and the minirootfs's.
MINI_PACKAGES=$(tar -xOzf "$WORK/release/$MINIROOTFS" ./lib/apk/db/installed | sed -n 's/^P://p' | tr '\n' ' ')
WORLD=$( (tar -xOzf "$WORK/release/$MINIROOTFS" ./etc/apk/world; printf '%s\n' $PACKAGES) | sort -u)

# The packages and their dependencies: "<name>-<version>.apk<tab><licence>" per line. A dependency is a package
# name or something one provides (so:libc.musl-aarch64.so.1, cmd:sh, ...); a package of that name
# wins, else the provider with the highest k: (provider priority). "!name" (conflicts) is skipped.
awk -v want="$PACKAGES $MINI_PACKAGES" '
  BEGIN { RS = ""; FS = "\n" }
  {
    pkg = ""; ver = ""; deps = ""; provides = ""; prio = 0; lic = ""
    for (i = 1; i <= NF; i++) {
      f = substr($i, 1, 2); v = substr($i, 3)
      if (f == "P:") pkg = v; else if (f == "V:") ver = v; else if (f == "D:") deps = v
      else if (f == "p:") provides = v; else if (f == "k:") prio = v + 0; else if (f == "L:") lic = v
    }
    if (pkg == "") next
    version[pkg] = ver; depends[pkg] = deps; license[pkg] = lic
    own[pkg] = 1; prov[pkg] = pkg; provprio[pkg] = 1e9
    n = split(provides, list, " ")
    for (i = 1; i <= n; i++) {
      name = list[i]; sub(/=.*/, "", name)
      if (!(name in own) && (!(name in prov) || prio > provprio[name])) { prov[name] = pkg; provprio[name] = prio }
    }
  }
  function visit(dep,   name, p, n, i, list) {
    if (dep ~ /^!/) return
    name = dep; sub(/[<>=~].*$/, "", name)
    if (!(name in prov)) { print "nothing provides " dep > "/dev/stderr"; failed = 1; return }
    p = prov[name]
    if (p in chosen) return
    chosen[p] = 1; order[++count] = p
    n = split(depends[p], list, " ")
    for (i = 1; i <= n; i++) visit(list[i])
  }
  END {
    n = split(want, names, " ")
    for (i = 1; i <= n; i++) visit(names[i])
    for (i = 1; i <= count; i++) print order[i] "-" version[order[i]] ".apk\t" license[order[i]]
    exit failed
  }' "$WORK/index/APKINDEX" > "$WORK/packages.txt"
mkdir -p "$WORK/apk"
while IFS=$'\t' read -r apk _; do
  [ -s "$WORK/apk/$apk" ] && continue
  if ! curl -fsSL --retry 3 -o "$WORK/apk/$apk.part" "$B/main/aarch64/$apk"; then
    echo "$apk is not on $B/main/aarch64 (any more): put it into $WORK/apk/" >&2
    exit 1
  fi
  mv "$WORK/apk/$apk.part" "$WORK/apk/$apk"
done < "$WORK/packages.txt"

# The root filesystem: the minirootfs (its packages' scripts have run: busybox's links), then
# every package on top, the kernel too (/boot, /lib/modules).
R=$WORK/rootfs
P=$WORK/pkg
rm -rf "$R" "$P" "$WORK/db" && mkdir -p "$R" "$WORK/db/scripts"
tar -xpzf "$WORK/release/$MINIROOTFS" -C "$R"
: > "$WORK/db/installed"
: > "$WORK/db/triggers"
while IFS=$'\t' read -r apk _; do
  # The package's signature, control files (.PKGINFO, its scripts) and files, in a directory of
  # its own: its database entry is made from them, then its files go on top of the root.
  rm -rf "$P" && mkdir -p "$P"
  tar -xpzf "$WORK/apk/$apk" -C "$P" --warning=no-unknown-keyword
  pkginfo() { sed -n "s/^$1 = //p" "$P/.PKGINFO"; }
  name=$(pkginfo pkgname)
  # The identity apk knows the package by (the APKINDEX's C:, the SHA-1 of its control part), in hex.
  csum=$(awk -v p="$name" 'BEGIN { RS = ""; FS = "\n" } { for (i = 1; i <= NF; i++) if ($i == "P:" p) for (i = 1; i <= NF; i++) if ($i ~ /^C:/) print substr($i, 3) }' "$WORK/index/APKINDEX")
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
      -v index_file="$WORK/index/APKINDEX" -v sums="$WORK/db/sums" '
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
KVER=$(basename "$(ls -d "$R"/lib/modules/[0-9]*)")

cat > "$R/etc/inittab" <<'EOT'
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default
ttyAMA0::respawn:/sbin/getty -L -n -l /usr/local/sbin/autologin 0 ttyAMA0 xterm-256color
tty1::respawn:/sbin/getty -n -l /usr/local/sbin/autologin 38400 tty1 linux
::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
EOT
mkdir -p "$R/usr/local/sbin"
printf '#!/bin/sh\nexec /bin/login -f root\n' > "$R/usr/local/sbin/autologin"
chmod 755 "$R/usr/local/sbin/autologin"
for t in ttyAMA0 tty1; do grep -qx $t "$R/etc/securetty" 2>/dev/null || echo $t >> "$R/etc/securetty"; done
sed -i 's/^root:[^:]*:/root::/' "$R/etc/shadow"
echo '/dev/vda / ext4 rw,noatime 0 1' > "$R/etc/fstab"
echo wasm-vm > "$R/etc/hostname"
cat > "$R/etc/motd" <<'EOT'
Alpine Linux on wasm-vm: an aarch64 VM in your browser tab (https://github.com/Rasek91/wasm-vm).
Disk writes stay in this browser (OPFS); "Reset disk" starts over. Networking needs a Wisp
server: #wisp=wss://<host>/&token=<token> in the URL (`wasm-vm wisp`), then try
  wget -qO- https://example.com     curl -I https://alpinelinux.org     apk update

EOT
# Networking: virtio_net at boot, eth0 on DHCP (busybox udhcpc through ifupdown-ng). hwdrivers
# loads the modules of the devices there are (#display=: virtio-gpu, virtio-input, evdev).
echo virtio_net > "$R/etc/modules"
cat > "$R/etc/network/interfaces" <<'EOT'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOT
for s in sysinit:devfs sysinit:dmesg sysinit:hwdrivers boot:modules boot:hostname boot:bootmisc boot:syslog boot:networking; do
  lvl=${s%%:*}; svc=${s#*:}
  mkdir -p "$R/etc/runlevels/$lvl" && ln -sf "/etc/init.d/$svc" "$R/etc/runlevels/$lvl/$svc"
done
mkdir -p "$R/etc/runlevels/default" "$R/etc/runlevels/shutdown"
grep -qx /bin/bash "$R/etc/shells" || echo /bin/bash >> "$R/etc/shells"

# The same files with the same times give the same image: everything the build touched gets the
# newest package's build time (as SOURCE_DATE_EPOCH clamps).
find "$R" -newermt "@$EPOCH" -print0 | xargs -0r touch -h -d "@$EPOCH"

rm -rf "$OUT"
"$WASM_VM" image --rootfs "$R" --kernel "$R/boot/vmlinuz-virt" --modules "$R/lib/modules/$KVER" --out "$OUT"
{
  echo "The demo image of wasm-vm (build/demo-image.sh): Alpine Linux $BRANCH for aarch64, kernel $KVER,"
  echo "made of the files below from $B, each under its own licence (SPDX, from the"
  echo "APKINDEX). Their sources: https://gitlab.alpinelinux.org/alpine/aports (branch ${BRANCH#v}-stable) and"
  echo "https://distfiles.alpinelinux.org. Columns: sha256, file, licence. The package index it was built"
  echo "from is APKINDEX.tar.gz next to this file: ALPINE_INDEX=<it> build/demo-image.sh builds this image again."
  echo
  echo "$(sha256sum "$WORK/index/APKINDEX.tar.gz" | cut -d' ' -f1)  main/aarch64/APKINDEX.tar.gz  (the package index, $INDEX_VERSION)"
  (cd "$WORK/release" && echo "$(sha256sum "$MINIROOTFS" | cut -d' ' -f1)  releases/aarch64/$MINIROOTFS  (the packages below it)")
  while IFS=$'\t' read -r apk lic; do
    echo "$(sha256sum "$WORK/apk/$apk" | cut -d' ' -f1)  main/aarch64/$apk  $lic"
  done < "$WORK/packages.txt"
} > "$OUT/SOURCES.txt"
cp "$WORK/index/APKINDEX.tar.gz" "$OUT/APKINDEX.tar.gz"
du -sh "$OUT"
