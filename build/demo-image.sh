#!/bin/bash
# Builds the demo image: Alpine Linux for aarch64 (busybox, OpenRC, bash, curl, ssh, aplay, the QEMU guest
# agent, which the page asks for the guest's address and to shut down: web/agent.js) with its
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
# Weston by hand (the pixman renderer), weston-gl.sh with its GL renderer. The same image has XFCE
# too, the full desktop (Xorg's modesetting driver and libinput, xfwm4 without compositing, the
# panel, xfdesktop, Thunar, xfce4-terminal, Mousepad, Ristretto, the task manager, Firefox), started
# instead of Weston with wasmvm.desktop=xfce (#desktop=xfce; with &gpu=virgl Xorg's glamor draws
# with virgl) or by hand with xfce.sh; its settings are in /etc/xdg/wasm-vm (light ones: no
# compositing, animations, power manager, screensaver or thumbnailer), and wasmvm-x11-agent
# (build/wasmvm-x11-agent.c) shares its clipboard with the page, says when it's up and follows
# the display's size. Its logs: /tmp/Xorg.log, /tmp/xfce.log, /tmp/wasmvm-x11-agent.log.
# Alpine v3.24's Mesa is built without virgl (`virtio_gpu: driver missing`), v3.25's has it;
# glmark2 is only in edge/testing, so it comes from there, as `glmark2@testing` (a tagged
# repository in /etc/apk/repositories), and is left out, with a warning, if edge has moved on to
# libraries v3.25 doesn't have. Its work dir defaults to .../wasm-vm/desktop. Weston loads
# wasmvm-clipboard.so (build/wasmvm-clipboard.c, compiled here with `zig cc` against the headers of
# the branch's weston-dev, wayland-dev, pixman-dev and libxkbcommon-dev, which the image doesn't
# get), which shares the clipboard with the page; wasmvm-x11-agent is built the same way, against
# libxcb-dev's headers. The host builds XFCE's caches (GSettings schemas, the MIME database, the
# icon caches, gdk-pixbuf's loaders.cache), as the packages' triggers would in the guest.
# The disk: a 2 GiB filesystem (the desktop's: 4 GiB), room for `apk add build-base python3 git`
# (the desktop's: for Firefox); DISK_MIB=<MiB> sets another size. Its free space costs nothing to
# download (all-zero chunks aren't stored, the free inodes are zeros too) nor to keep (the page's
# overlay holds only the chunks the guest writes).
# Everything comes from the Alpine mirror over HTTPS (ALPINE_MIRROR, default dl-cdn): the
# minirootfs release and the latest packages of the branch, resolved with their dependencies from
# its APKINDEX (main, then community; the desktop: then edge/testing). All of it is checked
# before it is used (build/alpine.sh): the minirootfs against its SHA-256 there, the indexes'
# signatures with Alpine's keys (build/alpine-keys), the packages against the indexes.
# Downloads are kept in the work dir (default
# ${XDG_CACHE_HOME:-~/.cache}/wasm-vm/demo); nothing from them runs on the host (the .apk files are
# only extracted with tar). <out dir>/SOURCES.txt lists every file used, with its sha256, the
# APKINDEX's too (and its version, e.g. v3.24.4-272-g271f7eddc5f), and <out dir>/APKINDEX.tar.gz is
# that index (the other repositories': APKINDEX-community.tar.gz, the desktop's APKINDEX-testing.tar.gz).
# ALPINE_INDEX=<an APKINDEX.tar.gz> builds from that index instead of the branch's current one, and
# from the APKINDEX-<repository>.tar.gz next to it for the others (an image's own APKINDEX.tar.gz
# rebuilds it exactly, with this script as it was): its packages come from the work dir's apk/ if
# they are there, else from the mirror, as long as it still has them (it keeps only a branch's
# latest versions).
# The packages are installed as apk would install them, but for their scripts (the minirootfs ran
# the ones that matter, busybox's links): the apk database (/lib/apk/db/installed, scripts.tar.gz,
# triggers, /etc/apk/world) records every one of them, from the APKINDEX, their .PKGINFO and their
# files, so apk in the guest sees them installed. Times are clamped to the newest package's build
# time: the same index gives the same image, byte for byte, on any machine (with the same zstd;
# the desktop's: the same glib, shared-mime-info and gtk-update-icon-cache too).
# The kernel: linux-virt's vmlinuz-virt is an EFI zboot file, its Image inside compressed with gzip;
# the image gets that Image compressed with zstd instead, a sixth smaller, the most the page
# downloads before it boots (the engine unpacks either, src/engine/boot/image.zig).
# Needs: curl, python3, openssl, tar (GNU), gzip, zstd, awk, sha1sum, sha256sum, base64, od, and
# zig-out/bin/wasm-vm (`zig build`; or $WASM_VM); the desktop also zig ($ZIG), glib-compile-schemas,
# update-mime-database and gtk-update-icon-cache (Debian: libglib2.0-bin, shared-mime-info,
# gtk-update-icon-cache).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=$(realpath -m "$1")
DEMO=${DEMO:-alpine}
WASM_VM=${WASM_VM:-$REPO/zig-out/bin/wasm-vm}
# (MIRROR, and the functions that download and check.)
. "$REPO/build/alpine.sh"
PACKAGES="alpine-base openrc busybox-openrc bash curl ssl_client ca-certificates-bundle openssh-client-default linux-virt kbd-bkeymaps qemu-guest-agent alsa-utils"
# REPOS: <name>=<path under the mirror>, searched in this order (the first one with a package
# wins); the first is the branch's main, the others are named in SOURCES.txt by their path
# without the branch (community, edge/testing). A package wanted as <name>@<repository> may come
# from that repository, which /etc/apk/repositories gets as a tagged one (@testing <url>).
# OPTIONAL: wanted packages that are left out if they (or what they need) can't be found.
case $DEMO in
  alpine)
    BRANCH=v3.24
    ALPINE=3.24.0
    REPOS="main=$BRANCH/main community=$BRANCH/community"
    OPTIONAL=
    BUILD_PACKAGES=
    RAM=
    VM_DISPLAY=
    DISK=2048
    ;;
  desktop)
    # To move to a newer stable branch: BRANCH and ALPINE here, its SHA-256 in
    # build/alpine.sh (and if glmark2 reaches the branch's community, drop the testing repository and the @testing).
    BRANCH=v3.25
    ALPINE=3.25.0
    REPOS="main=$BRANCH/main community=$BRANCH/community testing=edge/testing"
    PACKAGES="$PACKAGES eudev seatd seatd-launch weston weston-backend-drm weston-shell-desktop weston-terminal
      weston-clients font-dejavu xkeyboard-config libdisplay-info-tools mesa-dri-gallium mesa-egl mesa-gles
      mesa-gbm mesa-gl mesa-utils kmscube mesa-vulkan-virtio vulkan-loader vulkan-tools
      xorg-server xf86-input-libinput xinit xrandr setxkbmap xprop dbus dbus-x11 xfce4-session xfwm4 xfce4-panel
      xfdesktop xfce4-settings xfconf thunar xfce4-terminal mousepad ristretto xfce4-taskmanager
      adwaita-xfce-icon-theme glycin-image-rs firefox"
    OPTIONAL="glmark2@testing"
    # Only their headers, for wasmvm-clipboard.so and wasmvm-x11-agent: not installed.
    BUILD_PACKAGES="weston-dev wayland-dev pixman-dev libxkbcommon-dev libxcb-dev"
    RAM=1024
    # The page shows its display by default, as large as the page (vm.json "display": #display=auto
    # without one in the URL).
    VM_DISPLAY=auto
    DISK=4096
    ;;
  *) echo "DEMO=$DEMO: alpine (the default) or desktop" >&2; exit 2 ;;
esac
DISK=${DISK_MIB:-$DISK}
MINIROOTFS=alpine-minirootfs-$ALPINE-aarch64.tar.gz
WORK=$(realpath -m "${2:-${XDG_CACHE_HOME:-$HOME/.cache}/wasm-vm/$([ "$DEMO" = alpine ] && echo demo || echo "$DEMO")}")
B=$MIRROR/$BRANCH
umask 022
export LC_ALL=C
mkdir -p "$WORK"

alpine_minirootfs "$ALPINE" "$WORK/release"
# The indexes change as the branches get updates: fetched every time, unless given. Each in
# index/<repository>/ (APKINDEX.tar.gz, APKINDEX, DESCRIPTION); REPO_PATH: the repositories' paths.
declare -A REPO_PATH
rm -rf "$WORK/index" "$WORK/checked"
for r in $REPOS; do
  name=${r%%=*}
  REPO_PATH[$name]=${r#*=}
  given=
  if [ -n "${ALPINE_INDEX:-}" ]; then
    if [ "$name" = main ]; then given=$ALPINE_INDEX; else given=$(dirname "$ALPINE_INDEX")/APKINDEX-$name.tar.gz; fi
  fi
  alpine_index "${REPO_PATH[$name]}" "$WORK/index/$name" "$given"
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
# apk/ keeps the packages as downloaded; what is unpacked is in checked/ (all of a package but its
# signature, which nothing vouches for).
alpine_packages "$WORK/packages.txt" "$WORK/index" "$WORK/apk" "$WORK/checked"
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
  [ -n "$found" ] || { echo "nothing provides $b (to build wasmvm-clipboard.so and wasmvm-x11-agent)" >&2; exit 1; }
done
alpine_packages "$WORK/build-packages.txt" "$WORK/index" "$WORK/apk" "$WORK/checked"

# The root filesystem: the minirootfs (its packages' scripts have run: busybox's links), then
# every package on top, the kernel too (/boot, /lib/modules).
R=$WORK/rootfs
P=$WORK/pkg
rm -rf "$R" "$P" "$WORK/db" && mkdir -p "$R" "$WORK/db/scripts"
tar -xpzf "$WORK/release/$MINIROOTFS" -C "$R"
: > "$WORK/db/installed"
: > "$WORK/db/triggers"
while IFS=$'\t' read -r repo apk _; do
  # The package's control files (.PKGINFO, its scripts) and files, in a directory of its own: its database entry is made from them, then its files go on top of the root.
  rm -rf "$P" && mkdir -p "$P"
  tar -xpzf "$WORK/checked/$apk" -C "$P" --warning=no-unknown-keyword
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
  rm -f "$P"/.PKGINFO "$P"/.pre-* "$P"/.post-* "$P"/.trigger
  tar -xzf "$WORK/checked/$apk" --warning=no-unknown-keyword \
    --to-command='printf "%s %s\n" "$(sha1sum | cut -c1-40)" "$TAR_FILENAME"' > "$WORK/db/sums"
  (cd "$P" && find . -type l -printf '%P\0%l\0') | while IFS= read -r -d '' path && IFS= read -r -d '' target; do
    echo "$(printf '%s' "$target" | sha1sum | cut -d' ' -f1) $path"
  done >> "$WORK/db/sums"
  # Its entry in /lib/apk/db/installed: the APKINDEX's lines, r: and q: from .PKGINFO, then its
  # directories (F:, with M:uid:gid:mode when not 0:0:755) in the archive's order, each with its
  # files (R:, a:uid:gid:mode when not 0:0:644, Z: the SHA-1 as Q1 and base64).
  tar -tvzf "$WORK/checked/$apk" --numeric-owner --quoting-style=literal --warning=no-unknown-keyword |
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
  tar -xpzf "$WORK/checked/$apk" -C "$R" --warning=no-unknown-keyword --anchored \
    --exclude=.PKGINFO --exclude='.pre-*' --exclude='.post-*' --exclude=.trigger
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
::once:/sbin/acpid -f
::once:/usr/local/sbin/guest-agent
hvc0::respawn:/usr/local/sbin/hvc-getty hvc0
hvc1::respawn:/usr/local/sbin/hvc-getty hvc1
::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
EOT
mkdir -p "$R/usr/local/sbin"
printf '#!/bin/sh\nexec /bin/login -f root\n' > "$R/usr/local/sbin/autologin"
# acpid (busybox's) listens to the machine's power button, which the page's Power off presses (a
# virtio-input keyboard's KEY_POWER): it runs /etc/acpi/PWRF/00000080 (busybox-openrc's: poweroff).
# From inittab, not its OpenRC service, which would cost the boot more; wasmvm-boot has loaded the
# drivers by then.
[ -x "$R/etc/acpi/PWRF/00000080" ] || { echo "no /etc/acpi/PWRF/00000080 for the power button" >&2; exit 1; }
# The QEMU guest agent on the page's port for it (virtio-console's, engine/dev/virtio/console.zig
# agent_port), from inittab too. The port is /dev/virtio-ports/org.qemu.guest_agent.0 only with udev's
# rules, which this image doesn't have, so it is found by its name in /sys. A machine without it
# (check mode, other hosts) runs no agent.
cat > "$R/usr/local/sbin/guest-agent" <<'EOT'
#!/bin/sh
for port in /sys/class/virtio-ports/*; do
	read -r name < "$port/name" && [ "$name" = org.qemu.guest_agent.0 ] || continue
	exec /usr/bin/qemu-ga -m virtio-serial -p "/dev/${port##*/}" -t /run
done 2>/dev/null
EOT
chmod 755 "$R/usr/local/sbin/guest-agent"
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
# What busybox's mount tries without -t, and the kernel loads the module of: a CD's iso9660 too (/dev/sr0).
printf '%s\n' ext4 iso9660 udf vfat > "$R/etc/filesystems"
echo wasm-vm > "$R/etc/hostname"
cat > "$R/etc/motd" <<'EOT'
Alpine Linux on wasm-vm: an aarch64 VM in your browser tab (https://github.com/Rasek91/wasm-vm).
Disk writes stay in this browser (OPFS); "Reset disk" starts over. Networking: a Wisp server
(`wasm-vm wisp`) or Tailscale, on the start page's Network or in Settings, then try
  wget -qO- https://example.com     curl -I https://alpinelinux.org     apk update
Files dropped on the page (or added with Files) are in /root/share; files copied there can be
downloaded with the page's Files. Sound: speaker-test -t sine -l 1, or aplay <a .wav file>.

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
# 9p with a shared folder; virtio_snd and ALSA for the sound card), without hwdrivers' busybox mdev
# (devtmpfs has the device nodes), and the console's keymap (wasmvm.kbd=, above). Left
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
Alpine Linux with Weston, XFCE and Mesa on wasm-vm: an aarch64 VM in your browser tab
(https://github.com/Rasek91/wasm-vm). Disk writes stay in this browser (OPFS); "Reset disk" starts
over. The desktop starts by itself on the display: Weston with a weston-terminal (the panel's icon
opens more), or with #desktop=xfce in the URL (the start page's Desktop) XFCE on Xorg: the panel,
Thunar, xfce4-terminal, Mousepad, Ristretto, the task manager and Firefox (its logs: /tmp/Xorg.log,
/tmp/xfce.log). rc-service desktop stop|start stops and starts it, #desktop=0 keeps it off
(weston.sh or xfce.sh then starts one by hand, weston-gl.sh with the GL renderer). With &gpu=virgl
in the URL the guest has 3D: Mesa's virgl driver, drawn with the page's WebGL 2 (OpenGL ES 3.0,
OpenGL 3.1), and the desktop uses Weston's GL renderer (XFCE: Xorg's glamor). Then try, here or in
a terminal on the desktop:
  eglinfo -B -p gbm     the renderer: virgl (wasm-vm WebGL 2)
  glmark2-es2-wayland   GL clients on the desktop (Weston)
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
  # The desktop at boot: Weston with a weston-terminal, or XFCE with an xfce4-terminal (below),
  # root's (as its login on the console has them), in the background next to the console's login.
  # With a display only (/dev/dri/card0, which wasmvm-boot's drivers make); the kernel command
  # line's wasmvm.desktop= (the page's #desktop=) picks: 0 none at boot, gl Weston's GL renderer
  # (the page asks for it with &gpu=virgl), pixman (the default) Weston's pixman renderer, xfce
  # XFCE (Xorg without acceleration), xfce-gl XFCE with Xorg's glamor (with &gpu=virgl).
  cat > "$R/usr/local/bin/wasmvm-desktop" <<'EOT'
#!/bin/bash
# The desktop (/etc/init.d/desktop runs it): $1 pixman or gl, Weston with a weston-terminal and that
# renderer; xfce or xfce-gl, XFCE with an xfce4-terminal (xfce-gl: Xorg's glamor).
# (bash: /etc/profile.d has bash's files too.)
cd /root || exit 1
export HOME=/root USER=root LOGNAME=root SHELL=/bin/bash
. /etc/profile
i=0
while ! [ -e /dev/dri/card0 ]; do
  i=$((i + 1)); [ $i -gt 50 ] && { echo "no /dev/dri/card0: no display for the desktop"; exit 1; }
  sleep 0.1
done
case $1 in
xfce | xfce-gl)
  [ "$1" = xfce-gl ] && export XFCE_GLAMOR=1
  XFCE_FOREGROUND=1 exec /usr/local/bin/xfce.sh
  ;;
esac
[ "$1" = gl ] && export WESTON_RENDERER=gl WESTON_LOG_SUFFIX=-gl
WESTON_TERMINAL=1 WESTON_FOREGROUND=1 exec /usr/local/bin/weston.sh
EOT
  cat > "$R/etc/init.d/desktop" <<'EOT'
#!/sbin/openrc-run
description="The desktop on the display: Weston with a weston-terminal, or XFCE (wasmvm.desktop=xfce), or none (wasmvm.desktop=0)"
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
		einfo "The desktop isn't started at boot (wasmvm.desktop=0): weston.sh or xfce.sh starts one"
		return 0
	fi
	# (No display, no desktop: nothing to do.)
	[ -e /sys/class/drm/card0 ] || return 0
	case $mode in
	xfce) ebegin "Starting the desktop on the display (XFCE)" ;;
	xfce-gl) ebegin "Starting the desktop on the display (XFCE, Xorg's glamor)" ;;
	*) ebegin "Starting the desktop on the display (Weston, $mode renderer)" ;;
	esac
	start-stop-daemon --start --background --make-pidfile --pidfile "$pidfile" \
		--stdout /tmp/desktop.log --stderr /tmp/desktop.log --exec /usr/local/bin/wasmvm-desktop -- "$mode"
	eend $?
}

stop() {
	ebegin "Stopping the desktop"
	pkill -x weston-terminal
	pkill -x weston
	pkill -x xfce4-session
	pkill -x Xorg
	i=0
	while pgrep -x 'weston|Xorg' >/dev/null && [ $i -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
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
    tar -xzf "$WORK/checked/$apk" -C "$S" --warning=no-unknown-keyword usr/include
  done < "$WORK/build-packages.txt"
  I=$S/usr/include
  "${ZIG:-zig}" cc -target aarch64-linux-musl -c -fPIC -O2 -Wall -Wextra -Wno-unused-parameter -Werror \
    -I"$(echo "$I"/libweston-*)" -I"$I/pixman-1" -I"$I" -o "$S/wasmvm-clipboard.o" "$REPO/build/wasmvm-clipboard.c"
  mkdir -p "$R/usr/local/lib/weston"
  "${ZIG:-zig}" cc -target aarch64-linux-musl -shared -nostdlib -s -o "$R/usr/local/lib/weston/wasmvm-clipboard.so" "$S/wasmvm-clipboard.o"
  chmod 755 "$R/usr/local/lib/weston/wasmvm-clipboard.so"

  # XFCE on Xorg, the other desktop (wasmvm.desktop=xfce, the page's #desktop=xfce; xfce.sh by
  # hand): Xorg's modesetting driver on virtio-gpu (no acceleration; glamor with
  # wasmvm.desktop=xfce-gl, the page's &gpu=virgl), libinput, and an XFCE session (xfwm4 without its
  # compositor, the panel, xfdesktop, xfsettingsd) with a maximized xfce4-terminal, all root's.
  # The image's own XFCE defaults are in /etc/xdg/wasm-vm (XDG_CONFIG_DIRS puts it before
  # /etc/xdg): what keeps it light on an emulated CPU. wasmvm-x11-agent (build/wasmvm-x11-agent.c)
  # shares the clipboard with the page, tells it when the desktop is up, and follows its display
  # size (xrandr).
  cat > "$R/usr/local/bin/xfce.sh" <<'EOT'
#!/bin/sh
# Starts XFCE on Xorg on the display (#display=): Xorg's modesetting driver, without acceleration
# (XFCE_GLAMOR=1: glamor, OpenGL with Mesa's virgl driver, for #display=...&gpu=virgl), libinput
# with udevd, the display's keyboard layout (#display=...&kbd=: wasmvm.kbd=<layout>[-<variant>]),
# then the session (wasmvm-xsession). Its logs: /tmp/xfce.log (the session's), /tmp/Xorg.log.
# Clients: DISPLAY=:0 (/etc/profile.d/x11.sh).
# XFCE_FOREGROUND=1: xinit runs in the foreground (the desktop service, /etc/init.d/desktop,
# starts it so); by hand it starts in the background through start-stop-daemon (not the shell's
# `&`: a script's background job ignores Ctrl-C, and the terminals' programs would too).
if pgrep -x 'Xorg|weston' >/dev/null; then
  echo "A desktop runs on the display already (the desktop started at boot): rc-service desktop stop stops it"
  exit 0
fi
pgrep udevd >/dev/null || udevd --daemon
udevadm trigger --action=add && udevadm settle
# The font cache, once (a few seconds here; it stays on the disk; weston.sh's too).
[ -e /var/cache/fontconfig/.done ] || { fc-cache -f >/dev/null 2>&1; mkdir -p /var/cache/fontconfig; touch /var/cache/fontconfig/.done; }
export XDG_RUNTIME_DIR=/tmp/xdg
mkdir -p -m 0700 $XDG_RUNTIME_DIR
# (/tmp outlives a boot here: the lock and socket of an X server before are gone with it.)
rm -f /tmp/.X0-lock /tmp/.X11-unix/X0
kbd=$(/usr/local/bin/wasmvm-kbd)
variant=
case $kbd in *-*) variant=${kbd#*-} ;; esac
# Without glamor no GLX either: it would be Mesa's software renderer (llvmpipe), and GTK loads
# Mesa, LLVM with it, into every program to look at its visuals (hundreds of MB read, seconds of CPU).
accel=none glx=Disable
[ "${XFCE_GLAMOR:-0}" = 1 ] && accel=glamor glx=Load
# No screen saver nor DPMS (Xorg's own blanking: a black screen after 10 minutes).
cat > $XDG_RUNTIME_DIR/xorg.conf <<EOF
Section "Module"
	$glx "glx"
EndSection
Section "ServerFlags"
	Option "BlankTime" "0"
	Option "StandbyTime" "0"
	Option "SuspendTime" "0"
	Option "OffTime" "0"
EndSection
Section "Device"
	Identifier "virtio-gpu"
	Driver "modesetting"
	Option "AccelMethod" "$accel"
EndSection
Section "InputClass"
	Identifier "the display's keyboard layout"
	MatchIsKeyboard "on"
	Option "XkbLayout" "${kbd%%-*}"
$([ -n "$variant" ] && printf '\tOption "XkbVariant" "%s"' "$variant")
EndSection
EOF
set -- /usr/local/bin/wasmvm-xsession -- /usr/bin/Xorg :0 vt7 -config $XDG_RUNTIME_DIR/xorg.conf \
  -logfile /tmp/Xorg.log -nolisten tcp -noreset -s 0 -dpms
[ "${XFCE_FOREGROUND:-0}" = 1 ] && exec xinit "$@" >/tmp/xfce.log 2>&1
start-stop-daemon --start --background --stdout /tmp/xfce.log --stderr /tmp/xfce.log --exec /usr/bin/xinit -- "$@"
echo "XFCE is starting on the display; its logs: /tmp/xfce.log, /tmp/Xorg.log"
EOT
  cat > "$R/usr/local/bin/wasmvm-xsession" <<'EOT'
#!/bin/sh
# The XFCE session on Xorg (xfce.sh's xinit runs it): the image's XFCE defaults first
# (/etc/xdg/wasm-vm), no accessibility bus (nothing reads it, and it would start more processes),
# X11 for GTK, a D-Bus session bus, wasmvm-x11-agent (the page's clipboard and display size, and
# "the desktop is up" once the first terminal is), xfce4-session and a terminal.
export XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=XFCE XDG_MENU_PREFIX=xfce- DESKTOP_SESSION=xfce
export XDG_CONFIG_DIRS=/etc/xdg/wasm-vm:/etc/xdg GDK_BACKEND=x11 NO_AT_BRIDGE=1
# Images (icons too: PNG, SVG) are read by glycin's loaders, a process each per program: without
# bubblewrap's sandbox around each (two more processes, namespaces and seccomp, for every program
# that shows an icon). Everything here runs as root anyway, and the guest is the page's sandbox.
export GLYCIN_DISABLE_SANDBOX=1
# GTK doesn't look for OpenGL (no program here draws with it): it would load Mesa, LLVM with it,
# into every program at its start (hundreds of MB read, seconds of CPU each).
export GDK_GL=disable
unset WAYLAND_DISPLAY
# (D-Bus wants a machine ID: this machine's own, made once.)
[ -s /etc/machine-id ] || dbus-uuidgen --ensure=/etc/machine-id
/usr/local/bin/wasmvm-x11-agent --ready-class xfce4-terminal --name XFCE >/tmp/wasmvm-x11-agent.log 2>&1 &
# The first terminal, maximized, started with the session's own programs rather than after them
# (as its autostart would be): the window manager takes it on when it's up.
exec dbus-run-session -- sh -c 'xfce4-terminal --maximize >/tmp/xfce4-terminal.log 2>&1 & exec xfce4-session' 
EOT
  chmod 755 "$R/usr/local/bin/xfce.sh" "$R/usr/local/bin/wasmvm-xsession"
  printf 'export DISPLAY=:0\n' > "$R/etc/profile.d/x11.sh"
  # Fontconfig's font directories (its fonts.conf): DejaVu's and those of the font packages one
  # would add, instead of all of /usr/share/fonts: the first font cache (fc-cache, at the desktop's
  # first start) would read every font there, the X server's bitmap fonts (misc, 75dpi, ...) and
  # vte's Adwaita fonts too, about 12 MiB more of the disk to download at the first boot, for fonts
  # it then doesn't use (70-no-bitmaps; DejaVu is the one font, on Weston and XFCE alike). Fonts
  # from elsewhere go in /usr/local/share/fonts, ~/.local/share/fonts or ~/.fonts, or get a <dir> there.
  dirs=
  for d in dejavu noto liberation freefont ubuntu opensans cantarell inconsolata roboto droid TTF OTF; do
    dirs="$dirs\t<dir>/usr/share/fonts/$d</dir>\n"
  done
  for l in '<dir>/usr/share/fonts</dir>' '<dir prefix="xdg">fonts</dir>'; do
    grep -qxF $'\t'"$l" "$R/etc/fonts/fonts.conf" || { echo "fontconfig's fonts.conf has no $l" >&2; exit 1; }
  done
  # (<dir prefix="xdg">fonts</dir> is every XDG data directory's fonts/, /usr/share/fonts too: the
  # user's own instead.)
  awk -v dirs="$dirs\t<dir>/usr/local/share/fonts</dir>" '$0 == "\t<dir>/usr/share/fonts</dir>" { printf "%s\n", dirs; next }
    $0 == "\t<dir prefix=\"xdg\">fonts</dir>" { print "\t<dir>~/.local/share/fonts</dir>"; next } { print }' \
    "$R/etc/fonts/fonts.conf" > "$R/etc/fonts/fonts.conf.new"
  mv "$R/etc/fonts/fonts.conf.new" "$R/etc/fonts/fonts.conf"
  X=$R/etc/xdg/wasm-vm
  mkdir -p "$X/xfce4/xfconf/xfce-perchannel-xml"
  XC=$X/xfce4/xfconf/xfce-perchannel-xml
  # The session: the window manager, the settings daemon, the panel and the desktop, started
  # together (the usual priorities would start them one after the other, each once the one before
  # is up: seconds each here), no Thunar daemon (Thunar starts when it's opened), nothing saved at
  # logout.
  cat > "$XC/xfce4-session.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-session" version="1.0">
  <property name="general" type="empty">
    <property name="FailsafeSessionName" type="string" value="Failsafe"/>
    <property name="SaveOnExit" type="bool" value="false"/>
    <property name="LockCommand" type="string" value=""/>
  </property>
  <property name="compat" type="empty">
    <property name="LaunchGNOME" type="bool" value="false"/>
    <property name="LaunchKDE" type="bool" value="false"/>
  </property>
  <property name="sessions" type="empty">
    <property name="Failsafe" type="empty">
      <property name="IsFailsafe" type="bool" value="true"/>
      <property name="Count" type="int" value="4"/>
      <property name="Client0_Command" type="array">
        <value type="string" value="xfwm4"/>
      </property>
      <property name="Client0_Priority" type="int" value="15"/>
      <property name="Client0_PerScreen" type="bool" value="false"/>
      <property name="Client1_Command" type="array">
        <value type="string" value="xfsettingsd"/>
      </property>
      <property name="Client1_Priority" type="int" value="15"/>
      <property name="Client1_PerScreen" type="bool" value="false"/>
      <property name="Client2_Command" type="array">
        <value type="string" value="xfce4-panel"/>
      </property>
      <property name="Client2_Priority" type="int" value="15"/>
      <property name="Client2_PerScreen" type="bool" value="false"/>
      <property name="Client3_Command" type="array">
        <value type="string" value="xfdesktop"/>
      </property>
      <property name="Client3_Priority" type="int" value="15"/>
      <property name="Client3_PerScreen" type="bool" value="false"/>
    </property>
  </property>
</channel>
EOT
  # The window manager: no compositor (every move and redraw would go through it), no previews
  # of the windows when switching, one workspace, and the Default theme's window frames from its
  # XPM images alone (Default-xpm, below).
  cat > "$XC/xfwm4.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="use_compositing" type="bool" value="false"/>
    <property name="cycle_preview" type="bool" value="false"/>
    <property name="zoom_desktop" type="bool" value="false"/>
    <property name="workspace_count" type="int" value="1"/>
    <property name="theme" type="string" value="Default-xpm"/>
    <property name="title_font" type="string" value="Sans Bold 9"/>
  </property>
</channel>
EOT
  # GTK: no animations, no blinking cursors (each blink is a redraw), grayscale antialiasing.
  cat > "$XC/xsettings.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="Adwaita"/>
    <property name="IconThemeName" type="string" value="Adwaita"/>
    <property name="CursorBlink" type="bool" value="false"/>
    <property name="EnableEventSounds" type="bool" value="false"/>
    <property name="EnableInputFeedbackSounds" type="bool" value="false"/>
  </property>
  <property name="Xft" type="empty">
    <property name="DPI" type="int" value="96"/>
    <property name="Antialias" type="int" value="1"/>
    <property name="Hinting" type="int" value="1"/>
    <property name="HintStyle" type="string" value="hintslight"/>
    <property name="RGBA" type="string" value="none"/>
  </property>
  <property name="Gtk" type="empty">
    <property name="FontName" type="string" value="Sans 10"/>
    <property name="MonospaceFontName" type="string" value="Monospace 10"/>
    <property name="EnableAnimations" type="bool" value="false"/>
    <property name="CursorThemeName" type="string" value="Adwaita"/>
    <property name="DecorationLayout" type="string" value="menu:minimize,maximize,close"/>
    <property name="DialogsUseHeader" type="bool" value="false"/>
  </property>
</channel>
EOT
  # The desktop: a plain colour (no wallpaper to scale and draw), no icons (they would start Thunar
  # at boot, for the desktop's files; the panel's launcher opens it).
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<channel name="xfce4-desktop" version="1.0">'
    echo '  <property name="backdrop" type="empty">'
    echo '    <property name="single-workspace-mode" type="bool" value="true"/>'
    echo '    <property name="screen0" type="empty">'
    for m in Virtual-1 0; do
      echo "      <property name=\"monitor$m\" type=\"empty\">"
      echo '        <property name="workspace0" type="empty">'
      echo '          <property name="color-style" type="int" value="0"/>'
      echo '          <property name="image-style" type="int" value="0"/>'
      echo '          <property name="rgba1" type="array">'
      echo '            <value type="double" value="0.121569"/><value type="double" value="0.305882"/>'
      echo '            <value type="double" value="0.474510"/><value type="double" value="1.000000"/>'
      echo '          </property>'
      echo '        </property>'
      echo '      </property>'
    done
    echo '    </property>'
    echo '  </property>'
    echo '  <property name="desktop-icons" type="empty">'
    echo '    <property name="style" type="int" value="0"/>'
    echo '  </property>'
    echo '</channel>'
  } > "$XC/xfce4-desktop.xml"
  # One panel at the top: the applications menu (Log Out is at its end), launchers (terminal,
  # files, web browser), the windows and the clock (minutes: a redraw a minute). No notification
  # area nor actions button: each is a plugin of its own process.
  cat > "$XC/xfce4-panel.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-panel" version="1.0">
  <property name="configver" type="int" value="2"/>
  <property name="panels" type="array">
    <value type="int" value="1"/>
    <property name="dark-mode" type="bool" value="false"/>
    <property name="panel-1" type="empty">
      <property name="position" type="string" value="p=6;x=0;y=0"/>
      <property name="length" type="uint" value="100"/>
      <property name="position-locked" type="bool" value="true"/>
      <property name="icon-size" type="uint" value="16"/>
      <property name="size" type="uint" value="28"/>
      <property name="plugin-ids" type="array">
        <value type="int" value="1"/>
        <value type="int" value="2"/>
        <value type="int" value="3"/>
        <value type="int" value="4"/>
        <value type="int" value="5"/>
        <value type="int" value="6"/>
        <value type="int" value="7"/>
        <value type="int" value="8"/>
      </property>
    </property>
  </property>
  <property name="plugins" type="empty">
    <property name="plugin-1" type="string" value="applicationsmenu"/>
    <property name="plugin-2" type="string" value="launcher">
      <property name="items" type="array">
        <value type="string" value="xfce4-terminal-emulator.desktop"/>
      </property>
    </property>
    <property name="plugin-3" type="string" value="launcher">
      <property name="items" type="array">
        <value type="string" value="xfce4-file-manager.desktop"/>
      </property>
    </property>
    <property name="plugin-4" type="string" value="launcher">
      <property name="items" type="array">
        <value type="string" value="xfce4-web-browser.desktop"/>
      </property>
    </property>
    <property name="plugin-5" type="string" value="separator">
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-6" type="string" value="tasklist">
      <property name="grouping" type="uint" value="1"/>
    </property>
    <property name="plugin-7" type="string" value="separator">
      <property name="expand" type="bool" value="true"/>
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-8" type="string" value="clock">
      <property name="digital-layout" type="uint" value="3"/>
      <property name="digital-time-format" type="string" value="%a %d %b %H:%M"/>
    </property>
  </property>
</channel>
EOT
  # xfwm4's Default theme without its PNG images (the same frames as XPM): xfwm4 reads XPM itself,
  # but each PNG goes through gdk-pixbuf to glycin's loader process (decoded there, sent back over
  # D-Bus), 60 of them: half a minute of the boot here.
  mkdir -p "$R/usr/local/share/themes/Default-xpm/xfwm4"
  cp "$R"/usr/share/themes/Default/xfwm4/*.xpm "$R/usr/share/themes/Default/xfwm4/themerc" "$R/usr/local/share/themes/Default-xpm/xfwm4/"
  # The display: nothing to ask when the page's display changes size (wasmvm-x11-agent sets it).
  cat > "$XC/displays.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="displays" version="1.0">
  <property name="Notify" type="int" value="0"/>
  <property name="AutoEnableProfiles" type="int" value="0"/>
</channel>
EOT
  # The terminal: white on black, as weston-terminal and the console, and no question before a
  # paste of more than one line (the page's Paste) or when its window closes.
  cat > "$XC/xfce4-terminal.xml" <<'EOT'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-terminal" version="1.0">
  <property name="color-use-theme" type="bool" value="false"/>
  <property name="color-foreground" type="string" value="#ffffff"/>
  <property name="color-background" type="string" value="#000000"/>
  <property name="color-cursor" type="string" value="#ffffff"/>
  <property name="color-cursor-use-default" type="bool" value="true"/>
  <property name="misc-cursor-blinks" type="bool" value="false"/>
  <property name="misc-show-unsafe-paste-dialog" type="bool" value="false"/>
  <property name="misc-confirm-close" type="bool" value="false"/>
  <property name="font-use-system" type="bool" value="true"/>
</channel>
EOT
  # The agent (build/wasmvm-x11-agent.c), linked against the image's libxcb (headers from
  # BUILD_PACKAGES' libxcb-dev).
  "${ZIG:-zig}" cc -target aarch64-linux-musl -dynamic -O2 -Wall -Wextra -Wno-unused-parameter -Werror -s -I"$I" \
    -o "$R/usr/local/bin/wasmvm-x11-agent" "$REPO/build/wasmvm-x11-agent.c" \
    "$R/usr/lib/libxcb.so.1" "$R/usr/lib/libxcb-xfixes.so.0" "$R/usr/lib/libxcb-randr.so.0"
  chmod 755 "$R/usr/local/bin/wasmvm-x11-agent"
  # The packages' triggers that GTK needs (the build runs no package scripts): the GSettings schemas,
  # the MIME database, the icon themes' caches and gdk-pixbuf's loaders, made with the host's tools
  # (their files are the same on any CPU). The font cache isn't (the host's fontconfig writes
  # another version of it): the guest makes it the first time a desktop starts.
  glib-compile-schemas "$R/usr/share/glib-2.0/schemas"
  update-mime-database "$R/usr/share/mime"
  for t in "$R"/usr/share/icons/*/; do
    [ -e "$t/index.theme" ] && gtk-update-icon-cache -q -f -t "$t"
  done
  cat > "$R/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache" <<'EOT'
# GdkPixbuf Image Loader Modules file
# (build/demo-image.sh: what gdk-pixbuf-query-loaders writes for these loaders)
#
"/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-xpm.so"
"xpm" 4 "gdk-pixbuf" "The XPM image format" "LGPL"
"image/x-xpixmap" ""
"xpm" ""
"/* XPM */" "" 100

EOT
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
    echo "Only their headers, to build /usr/local/lib/weston/wasmvm-clipboard.so (build/wasmvm-clipboard.c) and /usr/local/bin/wasmvm-x11-agent (build/wasmvm-x11-agent.c):"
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
