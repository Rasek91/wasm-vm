#!/bin/sh
# wasm-vm: trusts the page's fetch network CA (#net=fetch) exactly while the guest is on that
# network. The page puts the CA in the device tree (/chosen/wasm-vm,fetch-ca) only under
# #net=fetch. Run at every boot as root, this does what update-ca-certificates would, without its
# tens of seconds on an emulated CPU: the CA goes into /usr/local/share/ca-certificates (so a later
# update-ca-certificates keeps it) and into /etc/ssl/certs (the bundle, between marker lines, and
# its links), replacing an older one (a new browser profile has a new CA); a boot without it
# (#wisp=, no network) takes it out of both. The same CA as last time: nothing to do.
# `wasm-vm image --disk --cidata` adds it as cloud-init vendor-data (bootcmd: every boot, before
# logins); without cloud-init, run it from a systemd unit or /etc/local.d.
ca=/sys/firmware/devicetree/base/chosen/wasm-vm,fetch-ca
crt=/usr/local/share/ca-certificates/wasm-vm-fetch-ca.crt
certs=/etc/ssl/certs
bundle=$certs/ca-certificates.crt
new=
if [ -r "$ca" ]; then
  mkdir -p "${crt%/*}" && tr -d '\000' < "$ca" > "$crt.new" || exit 0
  if cmp -s "$crt.new" "$crt"; then
    rm -f "$crt.new"
    exit 0
  fi
  new=$crt.new
elif [ ! -e "$crt" ] && ! grep -qs '^# wasm-vm fetch network CA' "$bundle"; then
  exit 0
fi
# The bundle without the old CA, the new one (wherever update-ca-certificates put them) and the
# marker lines, then the new CA between the markers at its end.
if [ -f "$bundle" ]; then
  awk -v old="$crt" -v new="$new" '
    function slurp(f,   s, l) { s = ""; if (f == "") return s; while ((getline l < f) > 0) s = s l "\n"; close(f); return s }
    BEGIN { o = slurp(old); n = slurp(new) }
    /^# (end of the )?wasm-vm fetch network CA/ { next }
    /^-----BEGIN CERTIFICATE-----/ { b = $0 "\n"; in_b = 1; next }
    in_b { b = b $0 "\n"; if (/^-----END CERTIFICATE-----/) { in_b = 0; if (b != o && b != n) printf "%s", b }; next }
    { print }
    END {
      if (in_b) printf "%s", b
      if (n != "") printf "# wasm-vm fetch network CA (added at boot by wasm-vm fetch-ca.sh)\n%s# end of the wasm-vm fetch network CA\n", n
    }' "$bundle" > "$bundle.wasm-vm" && mv -f "$bundle.wasm-vm" "$bundle"
fi
# The links to it in /etc/ssl/certs (wasm-vm-fetch-ca.pem, and <subject hash>.N for OpenSSL).
[ -d "$certs" ] && ls -l "$certs" | awk '/ -> .*wasm-vm-fetch-ca/ { print $(NF - 2) }' | while read -r l; do rm -f "$certs/$l"; done
if [ -n "$new" ]; then
  mv -f "$new" "$crt"
  if [ -d "$certs" ]; then
    ln -s "$crt" "$certs/wasm-vm-fetch-ca.pem"
    if h=$(openssl x509 -hash -noout -in "$crt" 2>/dev/null); then
      i=0
      while [ -e "$certs/$h.$i" ]; do i=$((i + 1)); done
      ln -s wasm-vm-fetch-ca.pem "$certs/$h.$i"
    fi
  fi
  echo "wasm-vm: trusting the fetch network's CA ($crt)"
else
  rm -f "$crt"
  echo "wasm-vm: not on the fetch network: its CA is trusted no longer"
fi
exit 0
