#!/bin/bash
# Makes the CD image fixtures of src/boot_test.zig, zstd-compressed: small ones with the layouts of
# distributions' media for arm64, made by the same tools (xorriso 1.5.6, genisoimage 1.1.11, mkfs.vfat,
# mtools).
#   iso-debian.img.zst  xorriso: Rock Ridge and Joliet, a GPT with an appended EFI system partition,
#                       whose grub.cfg leads to the one of the ISO 9660 filesystem, as Debian's netinst
#                       has them; symlinks, a long name and a long symlink (in continuation areas)
#   iso-fedora.img.zst  xorriso: the same with the configuration in EFI/BOOT/grub.cfg only, finding the
#                       filesystem by its label, as Fedora's
#   iso-deep.img.zst    genisoimage: Rock Ridge, directories so deep that they're moved to rr_moved
#   iso-joliet.img.zst  genisoimage: Joliet names next to the plain ones, no Rock Ridge
# The kernels' and initrds' contents are what boot_test.zig's `numbered` makes.
#   iso.sh <output dir>
set -euo pipefail
out=$(realpath "$1")
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
export SOURCE_DATE_EPOCH=1750000000 TZ=UTC
long=a-directory-with-quite-a-long-name-for-a-file-on-a-cd

kernel() { # kernel <file> <size>
  mkdir -p "$(dirname "$1")"
  python3 -I - "$1" "$2" <<'P'
import sys
data = bytearray(b"".join(b"%07d\n" % (at // 1024) for at in range(0, int(sys.argv[2]), 8)))
data[:64] = bytes(56) + b"ARM\x64" + bytes(4)
open(sys.argv[1], "wb").write(data)
P
}
initrd() { # initrd <file> <size>
  mkdir -p "$(dirname "$1")"
  python3 -I -c 'import sys; open(sys.argv[1], "wb").write(b"".join(b"%07d\n" % (at // 1024) for at in range(0, int(sys.argv[2]), 8)))' "$1" "$2"
}
esp() { # esp <image> <dir>: a FAT filesystem with the files of <dir>
  mkfs.vfat -C -F 12 -i 12345678 -n EFI "$1" 1440 >/dev/null
  mcopy -s -i "$1" "$2"/* ::
}
xorrisofs() { # xorrisofs <name> <label> <dir> <esp image>
  xorriso -as mkisofs -quiet -r -J -joliet-long -V "$2" -partition_offset 16 -append_partition 2 0xef "$4" -appended_part_as_gpt \
    -e --interval:appended_partition_2:all:: -no-emul-boot -o "$w/$1" "$3"
  finish "$1"
}
finish() {
  zstd -q -19 -f "$w/$1" -o "$out/$1.zst"
}

d=$w/debian
mkdir -p "$d/.disk" "$d/boot/grub/arm64-efi" "$d/pool/$long/$long"
echo 'Debian GNU/Linux 13.0.0 "Trixie" - Official arm64 NETINST with firmware 20250809-11:20' >"$d/.disk/info"
kernel "$d/install.a64/vmlinuz" 9000
initrd "$d/install.a64/initrd.gz" 18000
initrd "$d/install.a64/gtk/initrd.gz" 20000
cat >"$d/boot/grub/grub.cfg" <<'G'
if [ x$feature_default_font_path = xy ] ; then
   font=unicode
else
  font=$prefix/font.pf2
fi

if loadfont $font ; then
  set gfxmode=800x600
  set gfxpayload=keep
  insmod efi_gop
  insmod video_fb
  insmod gfxterm
  terminal_output gfxterm
fi

if background_image /isolinux/splash.png; then
  set color_normal=light-gray/black
elif background_image /splash.png; then
  set color_normal=light-gray/black
else
  set menu_color_normal=cyan/blue
fi

insmod play
play 960 440 1 0 4 440 1
set theme=/boot/grub/theme/1
menuentry --hotkey=i 'Install' {
    set background_color=black
    linux    /install.a64/vmlinuz  --- quiet 
    initrd   /install.a64/initrd.gz
}
menuentry --hotkey=g 'Graphical install' {
    set background_color=black
    linux    /install.a64/vmlinuz  --- quiet 
    initrd   /install.a64/gtk/initrd.gz
}
submenu --hotkey=a 'Advanced options ...' {
    set theme=/boot/grub/theme/1-1
    menuentry --hotkey=x '... Expert install' {
        linux    /install.a64/vmlinuz priority=low  --- 
        initrd   /install.a64/initrd.gz
    }
}
G
echo 'source /boot/grub/grub.cfg' >"$d/boot/grub/arm64-efi/grub.cfg"
ln -s . "$d/debian"
ln -s ../install.a64/vmlinuz "$d/pool/linux"
ln -s "/pool/$long/$long/../$long/../../../install.a64/initrd.gz" "$d/pool/$long/$long-link"
echo long >"$d/pool/$long/$long/$long-$long-$long-$long.txt"
mkdir -p "$w/debian-esp/EFI/debian"
cat >"$w/debian-esp/EFI/debian/grub.cfg" <<'G'
search --file --set=root /.disk/info
set prefix=($root)/boot/grub
source $prefix/arm64-efi/grub.cfg
G
esp "$w/debian.fat" "$w/debian-esp"
xorrisofs iso-debian.img 'Debian 13.0.0 arm64 n' "$d" "$w/debian.fat"

d=$w/fedora
mkdir -p "$d/EFI/BOOT"
kernel "$d/images/pxeboot/vmlinuz" 9000
initrd "$d/images/pxeboot/initrd.img" 18000
cat >"$d/EFI/BOOT/grub.cfg" <<'G'
set default="1"

function load_video {
  if [ x$feature_all_video_module = xy ]; then
    insmod all_video
  else
    insmod efi_gop
  fi
}

load_video
set gfxpayload=keep
insmod gzio
insmod part_gpt
insmod ext2

set timeout=60
### END /etc/grub.d/00_header ###

search --no-floppy --set=root -l 'Fedora-S-dvd-aarch64-42'

### BEGIN /etc/grub.d/10_linux ###
menuentry 'Install Fedora 42' --class fedora --class gnu-linux --class gnu --class os {
	linux /images/pxeboot/vmlinuz inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 ro
	initrd /images/pxeboot/initrd.img
}
menuentry 'Test this media & install Fedora 42' --class fedora --class gnu-linux --class gnu --class os {
	linux /images/pxeboot/vmlinuz inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 rd.live.check ro
	initrd /images/pxeboot/initrd.img
}
submenu 'Troubleshooting -->' {
	menuentry 'Rescue a Fedora system' --class fedora --class gnu-linux --class gnu --class os {
		linux /images/pxeboot/vmlinuz inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-42 inst.rescue ro
		initrd /images/pxeboot/initrd.img
	}
}
G
mkdir -p "$w/fedora-esp/EFI/BOOT"
cp "$d/EFI/BOOT/grub.cfg" "$w/fedora-esp/EFI/BOOT/"
esp "$w/fedora.fat" "$w/fedora-esp"
xorrisofs iso-fedora.img Fedora-S-dvd-aarch64-42 "$d" "$w/fedora.fat"

d=$w/deep
kernel "$d/1/2/3/4/5/6/7/8/9/vmlinuz" 9000
initrd "$d/1/2/3/4/5/6/7/8/9/10/initrd" 18000
mkdir -p "$d/boot/grub"
echo 'menuentry "Deep" { linux /1/2/3/4/5/6/7/8/9/vmlinuz quiet; initrd /1/2/3/4/5/6/7/8/9/10/../10/initrd; }' >"$d/boot/grub/grub.cfg"
genisoimage -quiet -R -V DEEP -o "$w/iso-deep.img" "$d"
finish iso-deep.img

d=$w/joliet
kernel "$d/boot/Vmlinuz-Long.Name-6.12.0-arm64" 9000
initrd "$d/boot/Initrd ä.img" 18000
mkdir -p "$d/boot/grub"
echo 'menuentry "Joliet" { linux /boot/Vmlinuz-Long.Name-6.12.0-arm64 quiet; initrd "/boot/Initrd ä.img"; }' >"$d/boot/grub/grub.cfg"
echo plain >"$d/readme.txt"
genisoimage -quiet -J -input-charset utf-8 -V JOLIET -o "$w/iso-joliet.img" "$d"
finish iso-joliet.img
