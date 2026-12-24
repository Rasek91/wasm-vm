#!/bin/bash
# Tests build/alpine.sh and build/alpine-verify.py, what checks the demo images' downloads from
# Alpine, on a made-up mirror (a directory) signed with a key made here: what Alpine signed is
# taken, and anything changed on the way stops the build. Downloads nothing.
#   build/alpine-test.sh
# Needs: curl, sha256sum, python3, openssl.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
M=$T/mirror
ALPINE_MIRROR=file://$M
. build/alpine.sh
fail=0

# ok/refused <name> [error] <command>...: whether the command does it (refused: with <error>).
ok() {
  local name=$1 err; shift
  if err=$("$@" 2>&1); then echo "ok   $name"; else echo "FAIL $name: $err"; fail=1; fi
}
refused() {
  local name=$1 want=$2 err; shift 2
  if err=$("$@" 2>&1); then echo "FAIL $name: taken"; fail=1
  elif [[ $err == *"$want"* ]]; then echo "ok   $name"; else echo "FAIL $name: $err"; fail=1; fi
}

# The keys of the images are Alpine's (see build/alpine.sh), whatever a change here says.
ok "build/alpine-keys: Alpine's two keys for aarch64" sha256sum -c --quiet - <<'EOT'
73867d92083f2f8ab899a26ccda7ef63dfaa0032a938620eda605558958a8041  build/alpine-keys/alpine-devel@lists.alpinelinux.org-58199dcc.rsa.pub
d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d  build/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub
EOT
ok "build/alpine-keys: no other" test "$(find build/alpine-keys -type f | wc -l)" = 2

# From here on the keys are the test's own: ours (known), theirs (not known).
ALPINE_KEYS=$T/keys
mkdir -p "$ALPINE_KEYS"
for k in ours theirs; do
  openssl genrsa -out "$T/$k.pem" 2048 2>/dev/null
  openssl rsa -in "$T/$k.pem" -pubout -out "$T/$k.rsa.pub" 2>/dev/null
done
cp "$T/ours.rsa.pub" "$ALPINE_KEYS/"

# make <what> <file> [args]: the files of the mirror, right and changed.
cat > "$T/make.py" <<'EOT'
import base64, gzip, hashlib, io, subprocess, sys, tarfile, zlib

def tar(files, end=True):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w', format=tarfile.PAX_FORMAT) as t:
        for name, data in files:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
        size = t.offset
    # (abuild cuts the end-of-archive blocks off all but the last member.)
    return gzip.compress(out.getvalue() if end else out.getvalue()[:size], mtime=0)

def sign(rest, key, name=None, digest='sha1'):
    signature = subprocess.run(['openssl', 'dgst', '-' + digest, '-sign', f'{T}/{key}.pem'],
                               input=rest, stdout=subprocess.PIPE, check=True).stdout
    kind = 'RSA' if digest == 'sha1' else 'RSA256'
    return tar([(f'.SIGN.{kind}.{name or key}.rsa.pub', signature)], end=False)

def package(name, data=b'data', script=b'#!/bin/sh\n', key='ours'):
    files = tar([('usr/bin/' + name, data)])
    info = f'pkgname = {name}\npkgver = 1-r0\ndatahash = {hashlib.sha256(files).hexdigest()}\n'
    control = tar([('.PKGINFO', info.encode()), ('.post-install', script)], end=False)
    return sign(control, key), control, files

def index(description='v9.9.0-1-gabc', **more):
    entries = ''
    for name in ('one', 'two'):
        c = base64.b64encode(hashlib.sha1(package(name)[1]).digest()).decode()
        entries += f'C:Q1{c}\nP:{name}\nV:1-r0\nA:aarch64\nL:MIT\n\n'
    return tar([('DESCRIPTION', description.encode()), ('APKINDEX', entries.encode())])

T, what, out = sys.argv[1:4]
right, evil = index(), index('v9.9.0-2-gevil')
s, control, files = package('one')
_, evil_control, _ = package('one', script=b'evil')
_, evil_both, evil_files = package('one', data=b'evil')
open(out, 'wb').write(b''.join({
    'index': (sign(right, 'ours'), right),
    'index-sha256': (sign(right, 'ours', digest='sha256'), right),
    'index-other-branch': (lambda i: (sign(i, 'ours'), i))(index('v9.8.7-1-gabc')),
    'index-unsigned': (right,),
    'index-changed': (sign(right, 'ours'), evil),
    'index-appended': (sign(right, 'ours'), right, evil),
    'index-their-key': (sign(evil, 'theirs'), evil),
    'index-their-key-as-ours': (sign(evil, 'theirs', 'ours'), evil),
    'index-key-elsewhere': (sign(evil, 'theirs', '../theirs'), evil),
    'index-files-in-signature': (tar([('APKINDEX', b'evil'), ('DESCRIPTION', b'v9.9.evil')], end=False), sign(right, 'ours'), right),
    'one': (s, control, files),
    'two': package('two'),
    'one-control': (s, evil_control, files),
    'one-data': (s, control, evil_files),
    'one-control-and-data': package('one', data=b'evil'),
    'one-appended': (s, control, files, evil_files),
    'one-cut': (s, control, files[:-9]),
    'one-files-in-signature': (tar([('usr/bin/evil', b'evil')], end=False), control, files),
}[what]))
EOT
make() { mkdir -p "$(dirname "$2")" && python3 -I "$T/make.py" "$T" "$1" "$2"; }

# The index.
I=$M/v9.9/main/aarch64/APKINDEX.tar.gz
index() { make "$1" "$I" && rm -rf "$T/index" && alpine_index v9.9/main "$T/index/main"; }
ok "index: signed" index index
ok "index: its APKINDEX is written" grep -qx 'P:one' "$T/index/main/APKINDEX"
ok "index: signed with SHA-256" index index-sha256
refused "index: not signed" "not signed" index index-unsigned
refused "index: changed" "the signature is wrong" index index-changed
refused "index: with something after it" "the signature is wrong" index index-appended
refused "index: signed with another key" "not a key of" index index-their-key
refused "index: signed with another key, by the name of ours" "the signature is wrong" index index-their-key-as-ours
refused "index: signed with a key outside the keys directory" "not a key of" index index-key-elsewhere
refused "index: files in front of the signature" "not signed" index index-files-in-signature
ok "index: nothing is written of a refused one" test ! -e "$T/index/main/APKINDEX"
refused "index: of another branch" "of another branch" index index-other-branch
given() { make "$1" "$T/given.tar.gz" && rm -rf "$T/index" && alpine_index v9.9/main "$T/index/main" "$T/given.tar.gz"; }
refused "index: a given one (ALPINE_INDEX), changed" "the signature is wrong" given index-changed
ok "index: a given one" given index

# The packages. packages <one>: one-1-r0.apk as given and two-1-r0.apk, from the mirror.
declare -A REPO_PATH=([main]=v9.9/main)
printf 'main\t%s-1-r0.apk\tMIT\n' one two > "$T/packages.txt"
from_apk() { rm -rf "$T/checked" && alpine_packages "$T/packages.txt" "$T/index" "$T/apk" "$T/checked"; }
packages() {
  rm -rf "$T/apk" && make "$1" "$M/v9.9/main/aarch64/one-1-r0.apk" && make two "$M/v9.9/main/aarch64/two-1-r0.apk" && from_apk
}
ok "packages: the index's" packages one
ok "packages: what is unpacked has the files" test "$(tar -xOzf "$T/checked/one-1-r0.apk" usr/bin/one)" = data
rm "$M"/v9.9/main/aarch64/*.apk
ok "packages: those there already aren't downloaded again" from_apk
make one-data "$T/apk/one-1-r0.apk"
refused "packages: a changed one there already, not on the mirror" "put it into" from_apk
make one "$M/v9.9/main/aarch64/one-1-r0.apk"
make one-data "$T/apk/one-1-r0.apk"
ok "packages: a changed one there already is downloaded again" from_apk
ok "packages: ... and is the right one" test "$(tar -xOzf "$T/checked/one-1-r0.apk" usr/bin/one)" = data
refused "packages: control files changed" "the index's checksum" packages one-control
refused "packages: files changed" "the checksum of its .PKGINFO" packages one-data
refused "packages: both changed, signed with our key" "the index's checksum" packages one-control-and-data
refused "packages: files after the end" "the checksum of its .PKGINFO" packages one-appended
refused "packages: cut short" "the checksum of its .PKGINFO" packages one-cut
refused "packages: another package by its name" "the index's checksum" packages two
ok "packages: nothing is written of a refused one" test ! -e "$T/checked/one-1-r0.apk"
ok "packages: files in the signature part" packages one-files-in-signature
ok "packages: ... aren't unpacked" test "$(tar -tzf "$T/checked/one-1-r0.apk" | tr '\n' ' ')" = ".PKGINFO .post-install usr/bin/one "
printf 'main\tthree-1-r0.apk\tMIT\n' > "$T/packages.txt"
make one "$M/v9.9/main/aarch64/three-1-r0.apk"
refused "packages: one that isn't in the index" "the index's checksum" from_apk

# The minirootfs.
R=$M/v9.9/releases/aarch64/alpine-minirootfs-9.9.0-aarch64.tar.gz
mkdir -p "$(dirname "$R")"
echo minirootfs > "$R"
refused "minirootfs: a version without its SHA-256" "isn't in build/alpine.sh" alpine_minirootfs 9.9.0 "$T/release"
ALPINE_MINIROOTFS[9.9.0]=$(sha256sum < "$R" | cut -d' ' -f1)
ok "minirootfs: the right one, downloaded without a word" test -z "$(alpine_minirootfs 9.9.0 "$T/release" 2>&1)"
ok "minirootfs: ... it is there" cmp "$R" "$T/release/${R##*/}"
echo changed > "$T/release/${R##*/}"
ok "minirootfs: a changed one there already is downloaded again" alpine_minirootfs 9.9.0 "$T/release"
ok "minirootfs: ... and is the right one" cmp "$R" "$T/release/${R##*/}"
echo changed > "$R"
(cd "$(dirname "$R")" && sha256sum "${R##*/}" > "${R##*/}.sha256")
rm -rf "$T/release"
refused "minirootfs: changed, with a .sha256 to match" "isn't Alpine's" alpine_minirootfs 9.9.0 "$T/release"

exit $fail
