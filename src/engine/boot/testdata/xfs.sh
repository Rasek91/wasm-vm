#!/bin/bash
# Makes the XFS fixtures of src/boot_test.zig with mkfs.xfs (xfsprogs 6.6) and the kernel's
# XFS, zstd-compressed (mostly zeros). Needs root, a free loop device and to mount XFS.
#   xfs-v5.img.zst     version 5 with the defaults (sparse inodes, reflink, bigtime, nrext64), 4 KiB
#                      blocks: /boot with three kernels and their initrds and
#                      without a configuration, /etc/fstab, directories in every form (/short,
#                      /block, /leaf, /node), symlinks, a sparse and a fragmented file, extended
#                      attributes
#   xfs-small.img.zst  1 KiB blocks, 8 KiB directory blocks: a file and a directory (/many) whose
#                      extents take a B+tree (the file's of two levels), a directory with holes
#   xfs-v4.img.zst     version 4 without file types in directories, 256-byte inodes
# The files' contents are what boot_test.zig's `numbered` makes.
#   xfs.sh <output dir>
set -euo pipefail
out=$(realpath "$1")
w=$(mktemp -d)
loop=
cleanup() {
  if mountpoint -q "$w/m"; then umount "$w/m"; fi
  if [ -n "$loop" ]; then losetup -d "$loop"; fi
  rm -rf "$w"
}
trap cleanup EXIT
mkdir "$w/m"

fill() { # fill <v5|small> <dir>: what is on them
  python3 -I - "$1" "$2" <<'P'
import os, subprocess, sys
which, root = sys.argv[1:]
def numbered(size, start=0):
    return b"".join(b"%07d\n" % (at // 1024) for at in range(start, start + size, 8))[:size]
def put(path, data):
    path = root + path
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
def fragments(path, block, count):
    # Every other block written: an extent each.
    fd = os.open(root + path, os.O_WRONLY | os.O_CREAT)
    for k in range(count):
        os.pwrite(fd, numbered(block, 2 * k * block), 2 * k * block)
    os.fsync(fd)
    os.close(fd)
def kernel(size):
    data = bytearray(numbered(size))
    data[:64] = bytes(56) + b"ARM\x64" + bytes(4)
    return bytes(data)
if which == "v5":
    for name, size in ("6.9.12-200.fc42", 9000), ("6.10.3-200.fc42", 100000), ("0-rescue-0123456789abcdef", 5000):
        put("/boot/vmlinuz-%s" % name, kernel(size))
        put("/boot/initramfs-%s.img" % name, numbered(size * 2))
    put("/boot/config-6.10.3-200.fc42", b"CONFIG_XFS_FS=y\n")
    put("/boot/.vmlinuz-6.10.3-200.fc42.hmac", b"x\n")
    os.symlink("vmlinuz-6.9.12-200.fc42", root + "/boot/vmlinuz")
    put("/etc/fstab", b"# a comment\nUUID=5f1d7a52-0123-4567-89ab-0123456789ab / xfs defaults 0 0\n")
    for name, count in ("short", 5), ("block", 40), ("leaf", 300), ("node", 3000):
        put("/%s/entry-with-a-longer-name-0" % name, b"%s\n" % name.encode())
        for k in range(1, count):
            os.link(root + "/%s/entry-with-a-longer-name-0" % name, root + "/%s/entry-with-a-longer-name-%d" % (name, k))
    os.symlink("/etc/../etc/fstab", root + "/short/absolute")
    os.symlink("x" * 200 + "/../etc/fstab", root + "/slow")
    os.symlink("loop", root + "/loop")
    os.mkdir(root + "/" + "x" * 200)
    fragments("/fragmented", 4096, 100)
    put("/sparse", b"")
    with open(root + "/sparse", "r+b") as f:
        f.truncate(3000000)
        os.pwrite(f.fileno(), numbered(5000, 1000000), 1000000)
        os.posix_fallocate(f.fileno(), 2000000, 100000)
    put("/labelled", numbered(3000))
    os.setxattr(root + "/labelled", "user.selinux", b"system_u:object_r:boot_t:s0")
    os.setxattr(root + "/boot", "user.selinux", b"system_u:object_r:boot_t:s0")
else:
    fragments("/fragmented", 1024, 2600)
    put("/many/first", numbered(2000))
    os.mkdir(root + "/other")
    # An attribute that leaves room for few extents in the inode.
    os.setxattr(root + "/many", "user.long", b"z" * 230)
    # The free space in pieces of 8 KiB while the directories grow, so that none is in one piece.
    free = os.statvfs(root)
    size = (free.f_bavail * free.f_frsize - (128 << 10)) & -16384
    with open(root + "/filler", "wb") as f:
        os.posix_fallocate(f.fileno(), 0, size)
    punch = "".join("fpunch %d 8k\n" % at for at in range(0, size, 16384))
    subprocess.run(["xfs_io", root + "/filler"], input=punch.encode(), stdout=subprocess.DEVNULL, check=True)
    for k in range(1100):
        for d in "many", "other":
            os.link(root + "/many/first", root + "/%s/%04d-%s" % (d, k, "y" * 200))
    # Whole data blocks of it freed.
    for k in range(300, 700):
        os.unlink(root + "/other/%04d-%s" % (k, "y" * 200))
    os.unlink(root + "/filler")
    os.symlink("many/../" * 125 + "many/first", root + "/slow")
P
}

make() { # make <v5|small> <mkfs.xfs options...>: a filesystem of 32 MiB, filled through the kernel
  local name=$1
  shift
  truncate -s 32M "$w/$name.img"
  mkfs.xfs --unsupported -q "$@" "$w/$name.img" 2>&1
  loop=$(losetup -f --show "$w/$name.img")
  mount -t xfs "$loop" "$w/m"
  fill "$name" "$w/m"
  umount "$w/m"
  losetup -d "$loop"
  loop=
  # The log emptied (it was unmounted clean), so that it compresses.
  xfs_repair -L "$w/$name.img" > "$w/repair" 2>&1
}

expect() { # expect <v5|small> <path> <xfs_db field> <value>: that the file has the form it is there for
  [ "$(xfs_db -r -c "path $2" -c "print $3" "$w/$1.img" | sed 's/.* = //; s/ .*//')" = "$4" ] || { echo "$1 $2: not $3 = $4" >&2; exit 1; }
}

make v5 -L fedora-root -i nrext64=1 -m uuid=5f1d7a52-0123-4567-89ab-0123456789ab
expect v5 /short core.format 1
expect v5 /block core.size 4096
expect v5 /leaf core.format 2
expect v5 /node core.format 3
expect v5 /fragmented u3.bmbt.level 1
make small -L small -b size=1024 -n size=8192 -m uuid=5f1d7a52-aaaa-bbbb-cccc-0123456789ab
expect small /fragmented u3.bmbt.level 2
expect small /many core.format 3

# Version 4: kernels are built without it by now, so from a prototype file.
dd status=none if=/dev/zero of="$w/zeros" bs=1000 count=1
python3 -I -c '
import sys
open(sys.argv[1], "wb").write(b"".join(b"%07d\n" % (at // 1024) for at in range(0, 50000, 8)))
names = "".join("entry-with-a-longer-name-%d ---644 0 0 %s\n" % (k, sys.argv[2]) for k in range(150))
open(sys.argv[3], "w").write("""boot
0 0
d--755 0 0
boot d--755 0 0
Image ---644 0 0 %s
Image.link l--777 0 0 ../boot/Image
$
many d--755 0 0
%s$
$
""" % (sys.argv[1], names))' "$w/Image" "$w/zeros" "$w/proto"
truncate -s 32M "$w/v4.img"
mkfs.xfs --unsupported -q -m crc=0,uuid=5f1d7a52-dddd-eeee-ffff-0123456789ab -n ftype=0 -i size=256 -L old -p "$w/proto" "$w/v4.img" 2>&1

for c in v5 small v4; do zstd -q -19 -f "$w/$c.img" -o "$out/xfs-$c.img.zst"; done
ls -l "$out"/xfs-*.img.zst
