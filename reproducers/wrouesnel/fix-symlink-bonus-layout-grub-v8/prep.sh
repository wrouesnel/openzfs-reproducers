#!/bin/bash
# prep.sh ROOT: (userland builder) make the GRUB boot disk and the test initrd.
#   ROOT/grubdisk.img  GRUB for a BIOS: boot.img, then the core image from sector 1
#   ROOT/initrd.gz     an initrd whose init says that the kernel runs, and powers off
set -euo pipefail
R=$1
RD=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d /tmp/grubprep.XXXXXX)
C=/work/cache/debs
deb=$(ls "$C"/grub-pc-bin_*.deb 2>/dev/null | tail -1)
if [ -z "$deb" ]; then
	(cd "$W" && apt-get download -qq grub-pc-bin)
	deb=$(ls "$W"/grub-pc-bin_*.deb)
fi
dpkg -x "$deb" "$W/pc"
M=$W/pc/usr/lib/grub/i386-pc
"$R/bin/grub-mkimage" -d "$M" -O i386-pc -o "$W/core.img" -c "$RD/early.cfg" -p '(hd1,gpt1)/@/grub' \
    biosdisk part_gpt zfs normal configfile linux serial terminal echo test ls cat sleep halt
cat "$M/boot.img" "$W/core.img" >"$R/grubdisk.img"
truncate -s %512 "$R/grubdisk.img"
mkdir -p "$W/ird/dev"
cc -static -O2 -s -o "$W/ird/init" "$RD/bootinit.c"
(cd "$W/ird" && find . | sort | cpio -o -H newc --quiet) | gzip -9n >"$R/initrd.gz"
# only grub-fstest is needed in the VM
rm -f "$R/bootinit" "$R/early.cfg"
find "$R/bin" -maxdepth 1 -name 'grub-*' ! -name grub-fstest -delete
