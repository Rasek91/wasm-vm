#!/bin/bash
# Builds the demo image: Alpine Linux for aarch64 (busybox, OpenRC, bash, curl, ssh) with its
# linux-virt kernel, root logged in on the console, eth0 on DHCP (with #wisp=), as an image
# directory for ?image= (`wasm-vm image`: vm.json, kernel, initrd, chunks/).
#   build/demo-image.sh <out dir> [work dir]
# Everything comes from the Alpine mirror over HTTPS (ALPINE_MIRROR, default dl-cdn): the
# minirootfs release (checked against its .sha256) and the latest packages of the branch, resolved
# with their dependencies from its APKINDEX. Downloads are kept in the work dir (default
# ${XDG_CACHE_HOME:-~/.cache}/wasm-vm/demo); nothing from them runs on the host (the .apk files are
# only extracted with tar). <out dir>/SOURCES.txt lists every file used, with its sha256.
# Needs: curl, tar (GNU), awk, sha256sum, and zig-out/bin/wasm-vm (`zig build`; or $WASM_VM).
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
# The index changes as the branch gets updates: fetched every time.
rm -rf "$WORK/index" && mkdir -p "$WORK/index"
curl -fsSL --retry 3 -o "$WORK/index/APKINDEX.tar.gz" "$B/main/aarch64/APKINDEX.tar.gz"
tar -xzf "$WORK/index/APKINDEX.tar.gz" -C "$WORK/index" APKINDEX

# The packages and their dependencies: "<name>-<version>.apk<tab><licence>" per line. A dependency is a package
# name or something one provides (so:libc.musl-aarch64.so.1, cmd:sh, ...); a package of that name
# wins, else the provider with the highest k: (provider priority). "!name" (conflicts) is skipped.
awk -v want="$PACKAGES" '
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
  curl -fsSL --retry 3 -o "$WORK/apk/$apk.part" "$B/main/aarch64/$apk"
  mv "$WORK/apk/$apk.part" "$WORK/apk/$apk"
done < "$WORK/packages.txt"

# The root filesystem: the minirootfs, then every package but the kernel on top.
R=$WORK/rootfs
K=$WORK/kernel
rm -rf "$R" "$K" && mkdir -p "$R" "$K"
tar -xpzf "$WORK/release/$MINIROOTFS" -C "$R"
extract() {
  tar -xpzf "$1" -C "$2" --warning=no-unknown-keyword \
    --exclude=.PKGINFO --exclude='.SIGN.*' --exclude='.pre-*' --exclude='.post-*' --exclude=.trigger
}
while IFS=$'\t' read -r apk _; do
  case $apk in
    linux-virt-*) extract "$WORK/apk/$apk" "$K" ;;
    *) extract "$WORK/apk/$apk" "$R" ;;
  esac
done < "$WORK/packages.txt"
# Files the owner can't read (bin/bbsuid is 4111) get u+r: the image builder reads them.
find "$R" -type f ! -perm -u=r -exec chmod u+r {} +
KVER=$(basename "$(ls -d "$K"/lib/modules/[0-9]*)")
mkdir -p "$R/lib/modules" && cp -a "$K/lib/modules/$KVER" "$R/lib/modules/"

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
# Networking: virtio_net at boot, eth0 on DHCP (busybox udhcpc through ifupdown-ng).
echo virtio_net > "$R/etc/modules"
cat > "$R/etc/network/interfaces" <<'EOT'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOT
for s in sysinit:devfs sysinit:dmesg boot:modules boot:hostname boot:bootmisc boot:syslog boot:networking; do
  lvl=${s%%:*}; svc=${s#*:}
  mkdir -p "$R/etc/runlevels/$lvl" && ln -sf "/etc/init.d/$svc" "$R/etc/runlevels/$lvl/$svc"
done
mkdir -p "$R/etc/runlevels/default" "$R/etc/runlevels/shutdown"
grep -qx /bin/bash "$R/etc/shells" || echo /bin/bash >> "$R/etc/shells"

rm -rf "$OUT"
"$WASM_VM" image --rootfs "$R" --kernel "$K/boot/vmlinuz-virt" --modules "$R/lib/modules/$KVER" --out "$OUT"
{
  echo "The demo image of wasm-vm (build/demo-image.sh): Alpine Linux $BRANCH for aarch64, kernel $KVER,"
  echo "made of the files below from $B, each under its own licence (SPDX, from the"
  echo "APKINDEX). Their sources: https://gitlab.alpinelinux.org/alpine/aports (branch ${BRANCH#v}-stable) and"
  echo "https://distfiles.alpinelinux.org. Columns: sha256, file, licence."
  echo
  (cd "$WORK/release" && echo "$(sha256sum "$MINIROOTFS" | cut -d' ' -f1)  releases/aarch64/$MINIROOTFS  (the packages below it)")
  while IFS=$'\t' read -r apk lic; do
    echo "$(sha256sum "$WORK/apk/$apk" | cut -d' ' -f1)  main/aarch64/$apk  $lic"
  done < "$WORK/packages.txt"
} > "$OUT/SOURCES.txt"
du -sh "$OUT"
