#!/bin/bash
# deploy/pi/setup.sh: wasm-vm's Wisp server as a service on a Raspberry Pi (or any systemd Linux
# with a 64-bit ARM or x86 kernel), and the Pi as a Tailscale exit node. Run it on the Pi from a
# copy of this directory; running it again updates what it installed and keeps the token and
# the options you changed:
#   sudo ./setup.sh [options]
#     --image <ref>     the image to take the server from, a tag it follows or a digest it stays
#                       on: ghcr.io/<owner>/<repository>/wisp, built by that repository's wisp.yml
#                       for main or a version tag (default: ghcr.io/rasek91/wasm-vm/wisp:main)
#     --binary <file>   install this binary instead (zig build cli -Dtarget=aarch64-linux-musl);
#                       the update timer leaves it alone until wasm-vm-wisp-update --force
#     --port <n>        the port it listens on (default: 8080)
#     --origin <o>      a page that may use it (repeatable; default: https://rasek91.github.io,
#                       http://localhost:8080 and http://127.0.0.1:8080)
#     --rewrite-config  write /etc/wasm-vm-wisp/wisp.env anew from these options
#     --no-exit-node    leave Tailscale alone
#     --no-auto-update  don't enable the daily update timer
# What it does:
#   - /usr/local/lib/wasm-vm-wisp/wasm-vm: the static binary, out of the image on ghcr.io (by the
#     registry's HTTP API, no container engine; every download checked against its digest, and
#     the image against GitHub's attestation that the repository's wisp.yml built it);
#   - /etc/wasm-vm-wisp/token: a new random token (root only, never printed), unless there is one;
#   - /etc/wasm-vm-wisp/wisp.env: the server's options (WISP_ARGS) and image (WISP_IMAGE);
#   - wasm-vm-wisp.service (hardened, an unprivileged user of its own, Restart=always, with a
#     --deny for each network the machine is on: wasm-vm-wisp-start, wasm-vm-local-nets),
#     wasm-vm-wisp-health.timer (every minute: /healthz, a restart if it doesn't answer) and
#     wasm-vm-wisp-update.timer (daily: a newer image for WISP_IMAGE, rolled back if it fails);
#   - with Tailscale logged in: IP forwarding, wasm-vm-exit-node-guard.service (no forwarding
#     from the tailnet into the local network) and `tailscale set --advertise-exit-node`, which
#     the tailnet's admin then approves in the admin console.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
image=ghcr.io/rasek91/wasm-vm/wisp:main
binary= port=8080 rewrite=0 exit_node=1 auto_update=1 image_given=0
origins=()
while [ $# -gt 0 ]; do
  case $1 in
    --image) image=$2; image_given=1; shift ;;
    --binary) binary=$(realpath "$2"); shift ;;
    --port) port=$2; shift ;;
    --origin) origins+=("$2"); shift ;;
    --rewrite-config) rewrite=1 ;;
    --no-exit-node) exit_node=0 ;;
    --no-auto-update) auto_update=0 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1 (--help lists them)" >&2; exit 2 ;;
  esac
  shift
done
[ ${#origins[@]} -gt 0 ] || origins=(https://rasek91.github.io http://localhost:8080 http://127.0.0.1:8080)
[ "$(id -u)" = 0 ] || { echo "run it as root: sudo $0" >&2; exit 1; }
step() { echo "== $*"; }

step "the machine"
case $(uname -m) in
  aarch64|x86_64) echo "kernel $(uname -m), $(. /etc/os-release && echo "$PRETTY_NAME"), userland $(dpkg --print-architecture 2>/dev/null || echo ?)" ;;
  *) echo "wasm-vm's image has linux/arm64 and linux/amd64 binaries; this kernel is $(uname -m)" >&2
     echo "(a Raspberry Pi 3 or later runs a 64-bit kernel: arm_64bit=1 in config.txt, the default since Bookworm)" >&2
     exit 1 ;;
esac
need=()
command -v curl >/dev/null || need+=(curl)
command -v python3 >/dev/null || need+=(python3)
[ -e /etc/ssl/certs/ca-certificates.crt ] || need+=(ca-certificates)
if [ "$exit_node" = 1 ] && command -v tailscale >/dev/null; then
  command -v iptables >/dev/null || need+=(iptables)
fi
if [ ${#need[@]} -gt 0 ]; then
  echo "installing ${need[*]}"
  apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${need[@]}"
fi

step "the programs and units"
install -d -m 755 /usr/local/sbin /usr/local/lib/wasm-vm-wisp /var/lib/wasm-vm-wisp /etc/wasm-vm-wisp
install -m 755 "$here/wasm-vm-wisp-update" "$here/wasm-vm-wisp-healthcheck" "$here/wasm-vm-wisp-start" \
  "$here/wasm-vm-local-nets" "$here/wasm-vm-exit-node-guard" /usr/local/sbin/
install -m 644 "$here"/systemd/*.service "$here"/systemd/*.timer /etc/systemd/system/

step "the token"
if [ -s /etc/wasm-vm-wisp/token ]; then
  echo "kept /etc/wasm-vm-wisp/token"
else
  (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > /etc/wasm-vm-wisp/token.new)
  mv /etc/wasm-vm-wisp/token.new /etc/wasm-vm-wisp/token
  echo "made /etc/wasm-vm-wisp/token (64 hex digits; sudo cat it for the page's link)"
fi
chown root:root /etc/wasm-vm-wisp/token
chmod 600 /etc/wasm-vm-wisp/token

step "the options"
if [ -e /etc/wasm-vm-wisp/wisp.env ] && [ "$rewrite" = 0 ]; then
  echo "kept /etc/wasm-vm-wisp/wisp.env (--rewrite-config writes it anew)"
else
  args=
  for o in "${origins[@]}"; do args+="--origin $o "; done
  cat > /etc/wasm-vm-wisp/wisp.env.new <<CONF
# wasm-vm-wisp.service's options (deploy/pi/setup.sh). After a change:
#   sudo systemctl restart wasm-vm-wisp
# The image the daily update follows: a tag (it moves to the tag's newest digest), or
# ...@sha256:<digest> to stay on one. sudo wasm-vm-wisp-update --image <ref> --save switches.
WISP_IMAGE=$image
# Where it listens: every address (the router forwards the port; the tailnet reaches it too).
WISP_ADDR=0.0.0.0
WISP_PORT=$port
# The pages that may use it (--origin, exact: scheme, host and port), a few browsers at once
# (--max-conns), each up to 8 MiB/s each way (--rate). No SMTP. Web, DNS and ssh only: the
# port rules with --allow-only allow those ports and no others, to any public address (private,
# loopback, link-local and CGNAT addresses stay refused, and the service adds a --deny for each
# network this machine is on, the LAN's public IPv6 prefix too: the guests can't reach the LAN).
# Keep WISP_ADDR an IPv4 address: 0.0.0.0 doesn't listen on the machine's public IPv6 address.
# \`wasm-vm wisp\` lists the options.
WISP_ARGS="${args}--max-conns 16 --max-streams 128 --rate 8M --deny port:25 --allow port:22 --allow port:53 --allow port:80 --allow port:443 --allow-only"
CONF
  chmod 644 /etc/wasm-vm-wisp/wisp.env.new
  mv /etc/wasm-vm-wisp/wisp.env.new /etc/wasm-vm-wisp/wisp.env
  echo "wrote /etc/wasm-vm-wisp/wisp.env"
fi
systemctl daemon-reload

step "the binary"
if [ -n "$binary" ]; then
  wasm-vm-wisp-update --binary "$binary" --no-restart
elif [ "$image_given" = 1 ]; then
  wasm-vm-wisp-update --image "$image" --save --no-restart
else
  wasm-vm-wisp-update --no-restart   # WISP_IMAGE
fi

step "the services"
timers=(wasm-vm-wisp-health.timer)
[ "$auto_update" = 1 ] && timers+=(wasm-vm-wisp-update.timer) || systemctl disable --now wasm-vm-wisp-update.timer 2>/dev/null || true
systemctl enable --quiet wasm-vm-wisp.service "${timers[@]}"
systemctl restart wasm-vm-wisp.service
systemctl start "${timers[@]}"
ok=0
for _ in $(seq 30); do
  if curl -fs -o /dev/null --max-time 3 "http://127.0.0.1:$port/healthz"; then ok=1; break; fi
  sleep 1
done
if [ "$ok" = 1 ]; then
  echo "wasm-vm-wisp is up: http://127.0.0.1:$port/healthz answers"
else
  echo "wasm-vm-wisp doesn't answer on :$port; journalctl -u wasm-vm-wisp says:" >&2
  journalctl -u wasm-vm-wisp -n 20 --no-pager >&2
  exit 1
fi
journalctl -u wasm-vm-wisp -n 50 --no-pager -o cat | grep "listening on" | tail -1

step "Tailscale"
if [ "$exit_node" = 0 ]; then
  echo "skipped (--no-exit-node)"
elif ! command -v tailscale >/dev/null; then
  echo "not installed: curl -fsSL https://tailscale.com/install.sh | sh, then sudo tailscale up, and run this again"
elif ! tailscale status >/dev/null 2>&1; then
  echo "not logged in: sudo tailscale up, and run this again"
else
  cat > /etc/sysctl.d/99-wasm-vm-exit-node.conf <<'CONF'
# A Tailscale exit node forwards its clients' traffic (deploy/pi/setup.sh). Whether IPv6 is
# forwarded is all.forwarding's call; the interfaces themselves stay hosts (forwarding 0), or the
# kernel and dhcpcd would ignore the router's advertisements on them and the machine would lose
# its own IPv6 route (wasm-vm-exit-node-guard sets the ones already up back to 0 at boot).
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.default.forwarding = 0
CONF
  sysctl -q -p /etc/sysctl.d/99-wasm-vm-exit-node.conf
  systemctl enable --quiet --now wasm-vm-exit-node-guard.service
  systemctl restart wasm-vm-exit-node-guard.service
  tailscale set --advertise-exit-node
  echo "advertised as an exit node: approve it in the admin console (Machines > this machine > Edit route settings > Use as exit node)"
fi

step "done"
echo "the page: #wisp=ws://<this machine's address>:$port/, with the token (sudo cat /etc/wasm-vm-wisp/token) on its start page or in Settings, never in the URL"
