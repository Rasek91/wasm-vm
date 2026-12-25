#!/bin/bash
# Makes the fixtures of src/diskfile/root_test.zig with qemu-img (QEMU 8.2): one disk in each format,
# zstd-compressed.
#   formats.sh <output dir>
# The disk is 5 MiB + 512 bytes: numbered lines (as root_test.zig's `content` makes them) at 0 (100 KiB),
# around 2 MiB (300 KiB, in two blocks of the VDI and the VHD) and in its last 1536 bytes; zeros
# elsewhere.
set -euo pipefail
out=$(realpath "$1")
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
python3 -I - "$w/raw" <<'P'
import sys
size = (5 << 20) + 512
disk = bytearray(size)
for at, length in ((0, 100 << 10), ((2 << 20) - (100 << 10), 300 << 10), (size - 1536, 1536)):
    for k in range(at, at + length, 8):
        disk[k:k + 8] = b"%07d\n" % (k // 512)
open(sys.argv[1], "wb").write(disk)
P
make() { # make <name> <qemu-img convert's options>
  local name=$1
  shift
  qemu-img convert -f raw "$@" "$w/raw" "$w/$name"
  zstd -q -19 -f "$w/$name" -o "$out/$name.zst"
}
make v2.qcow2 -O qcow2 -o compat=0.10,cluster_size=4096
make v3.qcow2 -O qcow2
make deflate.qcow2 -c -O qcow2
make zstd.qcow2 -c -O qcow2 -o compression_type=zstd
make sparse.vmdk -O vmdk -o subformat=monolithicSparse
make stream.vmdk -O vmdk -o subformat=streamOptimized
make dynamic.vdi -O vdi
make fixed.vdi -O vdi -o static=on
make dynamic.vhd -O vpc -o force_size=on
make fixed.vhd -O vpc -o subformat=fixed,force_size=on
make dynamic.vhdx -O vhdx
make fixed.vhdx -O vhdx -o subformat=fixed
