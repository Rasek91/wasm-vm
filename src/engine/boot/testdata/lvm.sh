#!/bin/bash
# Makes the LVM fixture of src/boot_test.zig with lvm2 (2.03) and mkfs.ext4 (e2fsprogs),
# zstd-compressed. Needs root and two free loop devices, but no device mapper.
#   lvm.img.zst  two physical volumes of 16 MiB, one after the other, of volume group vg-0, whose
#                metadata wraps around the end of its area on both:
#                root      linear, in three segments on both volumes: an ext4 filesystem with
#                          /etc/fstab, /etc/hostname and /data
#                striped, mirrored, pool and thin: other layouts, of zeros
# /data's contents are what boot_test.zig's `numbered` makes.
#   lvm.sh <output dir>
set -euo pipefail
out=$(realpath "$1")
w=$(mktemp -d)
a= b=
cleanup() {
  if [ -n "$a" ]; then losetup -d "$a"; fi
  if [ -n "$b" ]; then losetup -d "$b"; fi
  rm -rf "$w"
}
trap cleanup EXIT
truncate -s 16M "$w/a" "$w/b"
a=$(losetup -f --show "$w/a")
b=$(losetup -f --show "$w/b")
lv() { # lv <command> <arguments>: only these two devices, no device mapper
  local command=$1
  shift
  lvm "$command" --driverloaded n --config "devices { filter=[\"a|^$a\$|\",\"a|^$b\$|\",\"r|.*|\"] use_devicesfile=0 } backup { backup=0 archive=0 }" "$@"
}
create() { lv lvcreate -a n -Z n -W n "$@"; }
lv pvcreate --metadatasize 60k --dataalignment 64k "$a" "$b"
lv vgcreate -s 64k vg-0 "$a" "$b"
create -n root -l 50 vg-0 "$a"
create -n fill -l 7 vg-0 "$a"
lv lvextend -l +40 vg-0/root "$b"
lv lvextend -l +38 vg-0/root "$a"
lv lvremove -y vg-0/fill
create -n striped -i 2 -l 10 vg-0
# (lvcreate wants the device mapper for these: written into the metadata by hand, which lvm2 checks.)
lv vgcfgbackup -f "$w/vg" vg-0
python3 -I -c '
import re, sys
path = sys.argv[1]
text = open(path).read()
number = [0]
def volume(name, body, visible=True):
    number[0] += 1
    status = "\"READ\", \"WRITE\"" + (", \"VISIBLE\"" if visible else "")
    return "%s {\nid = \"AAAAAA-AAAA-AAAA-AAAA-AAAA-AAAA-AAAA%02d\"\nstatus = [%s]\nflags = []\nsegment_count = 1\nsegment1 {\nstart_extent = 0\n%s\n}\n}\n" % (name, number[0], status, body)
def linear(extents, pv, at):
    return "extent_count = %d\ntype = \"striped\"\nstripe_count = 1\nstripes = [\n\"%s\", %d\n]" % (extents, pv, at)
new = volume("mirrored", "extent_count = 4\ntype = \"raid1\"\ndevice_count = 2\nregion_size = 1024\nraids = [\n\"mirrored_rmeta_0\", \"mirrored_rimage_0\",\n\"mirrored_rmeta_1\", \"mirrored_rimage_1\"\n]")
for k in range(2):
    new += volume("mirrored_rimage_%d" % k, linear(4, "pv%d" % k, 200), False)
    new += volume("mirrored_rmeta_%d" % k, linear(1, "pv%d" % k, 204), False)
new += volume("pool", "extent_count = 16\ntype = \"thin-pool\"\nmetadata = \"pool_tmeta\"\npool = \"pool_tdata\"\ntransaction_id = 1\nchunk_size = 128\ndiscards = \"passdown\"\nzero_new_blocks = 1")
new += volume("pool_tdata", linear(16, "pv0", 210), False)
new += volume("pool_tmeta", linear(32, "pv1", 210), False)
new += volume("thin", "extent_count = 64\ntype = \"thin\"\nthin_pool = \"pool\"\ntransaction_id = 0\ndevice_id = 1")
at = re.search(r"logical_volumes \{\n", text).end()
open(path, "w").write(text[:at] + new + text[at:])' "$w/vg"
lv vgcfgrestore --force -f "$w/vg" vg-0

# Rewrites the metadata until its text wraps around the end of the area (a circular buffer).
wraps() { # wraps <image>: the first metadata area's header is at 4 KiB: its size, then the text's place
  python3 -I -c '
import struct, sys
b = open(sys.argv[1], "rb").read(8192)[4096:]
size, = struct.unpack_from("<Q", b, 32)
at, n = struct.unpack_from("<QQ", b, 40)
sys.exit(not at + n > size)' "$1"
}
n=0
until wraps "$w/a"; do
  n=$((n + 1))
  [ "$n" -lt 200 ]
  lv vgchange --addtag "t$n" vg-0
done

# The filesystem, put where the segments are.
mkdir -p "$w/root/etc"
echo '/dev/mapper/vg--0-root / ext4 defaults 0 1' > "$w/root/etc/fstab"
echo fixture > "$w/root/etc/hostname"
python3 -I -c '
import sys
open(sys.argv[1], "wb").write(b"".join(b"%07d\n" % (at // 1024) for at in range(0, 6000000, 8)))' "$w/root/data"
truncate -s 8M "$w/fs"
mkfs.ext4 -q -b 4096 -O ^has_journal -U 6e1a7e55-0123-4567-89ab-cdef01234567 -L lvmroot -d "$w/root" "$w/fs"
lv lvs --segments --noheadings -o seg_start_pe,seg_size_pe,devices vg-0/root > "$w/map" 2>/dev/null
while read -r start size device; do
  case $device in
    "$a"*) image=$w/a ;;
    *) image=$w/b ;;
  esac
  at=${device##*(}
  # (The volumes' data starts at 64 KiB, of extents of 64 KiB.)
  dd status=none conv=notrunc bs=64k count="$size" skip="$start" seek=$((1 + ${at%?})) if="$w/fs" of="$image"
done < "$w/map"
cat "$w/map"
cat "$w/a" "$w/b" > "$w/lvm.img"
zstd -q -19 -f "$w/lvm.img" -o "$out/lvm.img.zst"
ls -l "$out/lvm.img.zst"
