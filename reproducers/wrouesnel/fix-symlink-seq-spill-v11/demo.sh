#!/bin/bash
# demo.sh -- a system with /boot on ZFS stops booting after an "mv" of the
# symlink to its kernel.
#
# Boot loaders read a symlink's target from the bonus buffer of its dnode.
# Since d0b43ee2a5 (on master, in no release) the first change to an object
# adds the attribute SA_ZPL_SEQ, 8 bytes.  If a symlink has an xattr, such as
# the label that SELinux gives it, and a target that is long enough, the bonus
# buffer is then too small, and the target moves to the spill block.  ZFS reads
# it there, GRUB doesn't.
#
# The pool was made by zfs-2.4.4 on AlmaLinux 9.8 with SELinux enforcing (it is
# the one that the ZFS test bootfs_symlink_change uses).  It has five symlinks
# to "vmlinuz", with the label that the kernel gave them.  Their targets have
# 45 bytes: 19 times "./" stands for a long kernel name.
#   1. A kernel, an initrd and grub.cfg are put in the pool.  The symlinks are
#      not touched.  GRUB follows each, and another VM boots through one.
#   2. This build does one ordinary thing to each symlink: mv, touch -h,
#      chown -h, ln, and reading the kernel through it.
#   3. GRUB again, and the other VM boots again.
# "ls -l" reads the symlinks, which is enough to move their targets, so they
# are listed only at the end.
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# The pool is a file, as it was on AlmaLinux.  The run disk $DEMO_DISK gets a copy
# of the exported pool each time, for the other VM to boot from.
set -u
P=bpool V=${DEMO_DISK:-} T=/var/tmp/grubdemo H=$(cd "$(dirname "$0")" && pwd)
D=$T/pool F=$T/pool/bpool.img
LINKS="renamed touched owned linked followed"
set -- ${DEMO_DISKS:-}
G=${2:-}; G=${G%1}	# the whole of run disk 1: GRUB, and the way to and from the host
mkdir -p $D /etc/zfs
run() { echo "\$ $*"; "$@"; }
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
nfst= boot= E=$'\033'
look() {	# LABEL: GRUB's view of the exported pool; sets nfst (links followed) and boot
	local l n o where fst
	echo; echo "################ $1 ################"
	echo "# where each target is (zdb), and whether GRUB's own ZFS code (grub-fstest) reads"
	echo "# the kernel through the symlink:"
	nfst=0
	for l in $LINKS; do
		eval "o=\$obj_$l"
		zdb -e -p $D -ddddd $P/ "$o" >$T/dump 2>/dev/null
		grep -q 'dnode flags' $T/dump || die "zdb can't show $l"
		where="in the bonus buffer"; grep -q SPILL_BLKPTR $T/dump && where="in the SPILL BLOCK"
		if grub-fstest $F cmp "(loop0)/@/$l" $T/vmlinuz >$T/fst 2>&1; then
			fst="GRUB reads it"; nfst=$((nfst + 1))
		else
			fst="GRUB FAILS:$(sed 's/.*://' $T/fst | tail -n 1)"
		fi
		printf '  %-9s target %-20s %s\n' "$l" "$where" "$fst"
	done
	echo "\$ (another VM boots from a copy of the pool: its grub.cfg says \"linux /renamed\")"
	dd if=$F of="$V" bs=1M conv=fsync status=none || die "can't copy the pool to the disk"
	n=$(zr trigger grubboot) || die "the boot VM failed: $n"
	dd if="$G" iflag=direct bs=1M skip=128 count=$((n / 1048576 + 1)) status=none | head -c "$n" | tr -d '\r' |
	    sed "s/$E\[[0-9;?]*[A-Za-z]//g; s/${E}c//g; s/$E//g" >$T/boot.txt
	grep -aE 'GRUB:|error:|BOOTED|Press any key|Kernel panic' $T/boot.txt | sed 's/^ */    | /'
	boot=ok; grep -aq '^BOOTED' $T/boot.txt || boot="DOES NOT BOOT"
	echo "  boot: $boot"
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version); $(grub-fstest --version)"
[ -b "$V" ] && [ -b "$G" ] || die "needs two run disks"
dd if=/demo/grubdisk.img of="$G" oflag=direct bs=1M conv=sync status=none || die "can't write GRUB"
n=$(zr trigger kernel) || die "no kernel from the host"
dd if="$G" iflag=direct bs=1M skip=64 count=$((n / 1048576 + 1)) status=none | head -c "$n" >$T/vmlinuz
zpool destroy -f $P 2>/dev/null
echo "\$ bzcat symlink_label.dat.bz2 > $F   (the pool that zfs-2.4.4 made)"
bzcat "$H/symlink_label.dat.bz2" >$F || die "can't write the pool"
run zpool import -f -N -o cachefile=none -d $D symlabel $P || die "import failed"
zfs set mountpoint=/$P $P || die "can't set the mountpoint"
[ -e /$P/vmlinuz ] || zfs mount $P || die "can't mount"
echo "\$ cp vmlinuz initrd.img grub.cfg into /$P"
mkdir /$P/grub && cat $T/vmlinuz >/$P/vmlinuz && cp /demo/initrd.gz /$P/initrd.img || die "can't copy the kernel"
cat >/$P/grub/grub.cfg <<-EOF
	set timeout=0
	menuentry 'Linux' {
		echo 'GRUB: linux /renamed'
		linux /@/renamed console=ttyS0 quiet panic=-1
		initrd /@/initrd.img
	}
EOF
for l in $LINKS; do eval "obj_$l=$(stat -c %i /$P/$l)"; done
echo "# the label that SELinux gave a symlink on AlmaLinux, as zdb shows it:"
zpool sync $P
zdb -e -p $D -dddd $P/ "$obj_renamed" 2>/dev/null >$T/dump
grep -E '^[[:space:]]*target' $T/dump
printf '\tsecurity.selinux %b\n' "$(sed -n 's/^[[:space:]]*security.selinux = //p' $T/dump | sed 's/\\000$//')"
run zpool export $P || die "export failed"
look "before: the symlinks as zfs-2.4.4 made them"
[ $nfst = 5 ] && [ "$boot" = ok ] || die "GRUB doesn't follow the untouched symlinks"

echo; echo "################ this build changes them ################"
run zpool import -o cachefile=none -d $D $P || die "import failed"
run mv /$P/renamed /$P/tmp && run mv /$P/tmp /$P/renamed || die "mv failed"
run touch -h /$P/touched || die "touch failed"
run chown -h 1000 /$P/owned || die "chown failed"
run ln /$P/linked /$P/linked2 || die "ln failed"
run cmp /$P/followed $T/vmlinuz || die "ZFS itself reads the wrong data"
run zpool export $P || die "export failed"
look "after: the same symlinks"
after=$nfst afterboot=$boot

echo; echo "################ the end state ################"
run zpool import -o cachefile=none -d $D $P || die "import failed"
run ls -l /$P
for l in $LINKS; do cmp /$P/$l $T/vmlinuz || die "ZFS itself reads the wrong data through $l"; done
echo "# ZFS reads the kernel through all 5 symlinks"
run zpool scrub -w $P
run zpool status -v $P
run zpool export $P
echo; echo "# GRUB follows $after of the 5 symlinks that this build changed; the system's boot: $afterboot"
if [ $after = 0 ] && [ "$afterboot" != ok ]; then
	result "RESULT BUG: after an mv of the symlink the system doesn't boot; GRUB follows 0 of the 5 changed symlinks"
	exit 1
fi
[ $after = 5 ] && [ "$afterboot" = ok ] || die "GRUB follows $after of 5 symlinks, boot: $afterboot"
result "RESULT OK: the system still boots; GRUB follows all 5 changed symlinks"
exit 0
