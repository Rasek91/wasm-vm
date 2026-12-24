#!/bin/bash
# Makes the btrfs fixtures of src/boot_test.zig with mkfs.btrfs (btrfs-progs 6.13 or later:
# --rootdir with --subvol and --compress), zstd-compressed (mostly zeros):
#   btrfs-zstd.img.zst  Fedora's layout: subvolumes root, boot and home under the top level
#                       (the default subvolume), BLS entries in boot, zstd, 16 KiB nodes
#   btrfs-lzo.img.zst   a default subvolume (@) with extlinux.conf, and a decoy in the top level;
#                       lzo, mixed block groups, a directory of 600 files
#   btrfs-zlib.img.zst  no subvolumes, zlib, 4 KiB nodes (a deeper tree): 2000 files, grub.cfg
#   btrfs-ubuntu.img.zst  Ubuntu's layout without a boot configuration: subvolume @ (not the
#                       default one) with /etc/fstab and a kernel in /boot (made by mounting it:
#                       needs root and a free loop device)
# The files' contents are what boot_test.zig's `fixtureBytes` makes from their names.
#   btrfs.sh <output dir>
set -euo pipefail
out=$(realpath "$1")
w=$(mktemp -d)
trap 'if mountpoint -q "$w/m"; then umount "$w/m"; fi; rm -rf "$w"' EXIT
gen() { # gen <file> <kind: random|text> <size> <seed>
  mkdir -p "$(dirname "$1")"
  python3 -I -c '
import sys
path, kind, size, seed = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
if kind == "random":
    x, out = seed, bytearray(size)
    for i in range(size):
        x = (x * 6364136223846793005 + 1442695040888963407) % 2**64
        out[i] = x >> 56
else:
    out, i = bytearray(), 0
    while len(out) < size:
        out += b"line %d of %d\n" % (i, seed)
        i += 1
    out = out[:size]
open(path, "wb").write(out)' "$1" "$2" "$3" "$4"
}

# Fedora's layout.
r=$w/zstd
gen "$r/boot/vmlinuz-6.1.0" random 40000 1
gen "$r/boot/initramfs-6.1.0.img" text 300000 2
mkdir -p "$r/boot/loader/entries" "$r/boot/grub2" "$r/root/etc" "$r/root/boot" "$r/home/user"
printf 'title Fedora Linux (6.1.0) 45 (Cloud Edition)\nversion 6.1.0\nlinux /boot/vmlinuz-6.1.0\ninitrd /boot/initramfs-6.1.0.img\noptions root=UUID=d751d330-1a8f-4e36-a511-d727edf3dbca rootflags=subvol=root console=ttyAMA0\n' \
  > "$r/boot/loader/entries/e6c88fc037cb40999c437411cd57ece5-6.1.0.conf"
gen "$r/boot/grub2/grub.cfg" text 1500 3
ln -s vmlinuz-6.1.0 "$r/boot/vmlinuz"
echo 'UUID=d751d330-1a8f-4e36-a511-d727edf3dbca / btrfs subvol=root 0 0' > "$r/root/etc/fstab"
gen "$r/root/etc/os-release" text 300 4
# A sparse file: a hole, 5000 bytes, a hole.
python3 -I -c 'import sys; f = open(sys.argv[1], "wb"); f.seek(300000); f.write(b"x" * 5000); f.truncate(700000)' "$r/root/sparse"
gen "$r/home/user/notes" text 10 5
touch "$w/zstd.img"
mkfs.btrfs -q -f -U d751d330-1a8f-4e36-a511-d727edf3dbca -L fedora --rootdir "$r" --subvol rw:root --subvol rw:boot \
  --subvol rw:home --compress zstd --shrink "$w/zstd.img"

# A default subvolume.
r=$w/lzo
gen "$r/@/boot/Image" random 40000 6
gen "$r/@/boot/initrd.img" text 200000 7
mkdir -p "$r/@/boot/extlinux" "$r/boot/extlinux"
printf 'default right\nlabel right\n  kernel /boot/Image\n  initrd /boot/initrd.img\n  append root=LABEL=lzo rw\n' > "$r/@/boot/extlinux/extlinux.conf"
printf 'default wrong\nlabel wrong\n  kernel /nope\n' > "$r/boot/extlinux/extlinux.conf"
mkdir -p "$r/@/etc/many"
for k in $(seq 0 599); do echo "file $k" > "$r/@/etc/many/entry-with-a-longer-name-$k"; done
ln -s /boot/Image "$r/@/vmlinuz"
gen "$r/@/etc/small" text 1800 9
touch "$w/lzo.img"
mkfs.btrfs -q -f -U 0f0e0d0c-0b0a-0908-0706-050403020100 -L lzo -M --rootdir "$r" --subvol default:@ --compress lzo --shrink "$w/lzo.img"

# Small nodes.
r=$w/zlib
gen "$r/boot/vmlinuz" text 300000 8
mkdir -p "$r/boot/grub" "$r/many"
printf 'menuentry "zlib" {\n  linux /boot/vmlinuz root=/dev/vda\n}\n' > "$r/boot/grub/grub.cfg"
for k in $(seq 0 1999); do echo "file $k" > "$r/many/f$k"; done
gen "$r/boot/small" text 1800 10
touch "$w/zlib.img"
mkfs.btrfs -q -f -U 11111111-2222-3333-4444-555555555555 -L zlib -M -n 4096 -s 4096 --rootdir "$r" --compress zlib --shrink "$w/zlib.img"

# Ubuntu's layout.
truncate -s 109M "$w/ubuntu.img"
mkfs.btrfs -q -f -U 22222222-3333-4444-5555-666666666666 -L ubuntu -m single "$w/ubuntu.img"
mkdir "$w/m"
mount -o loop "$w/ubuntu.img" "$w/m"
btrfs -q subvolume create "$w/m/@"
btrfs -q subvolume create "$w/m/@home"
mkdir -p "$w/m/@/etc" "$w/m/@/boot"
echo 'UUID=22222222-3333-4444-5555-666666666666 / btrfs defaults,subvol=@ 0 1' > "$w/m/@/etc/fstab"
python3 -I -c 'import sys; open(sys.argv[1], "wb").write(bytes(56) + b"ARM\x64" + b"kernel" * 1000)' "$w/m/@/boot/vmlinuz-6.14.0-27-generic"
gen "$w/m/@/boot/initrd.img-6.14.0-27-generic" text 9000 11
umount "$w/m"

for c in zstd lzo zlib ubuntu; do test -s "$w/$c.img"; zstd -q -19 -f "$w/$c.img" -o "$out/btrfs-$c.img.zst"; done
ls -l "$out"/btrfs-*.img.zst
