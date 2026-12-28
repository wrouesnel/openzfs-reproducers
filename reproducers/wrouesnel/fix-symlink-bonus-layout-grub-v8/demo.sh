#!/bin/bash
# demo.sh -- a system with /boot on ZFS stops booting when the symlink to its
# kernel is recreated.
#
# GRUB's ZFS reader takes a symlink's target from a fixed place in the dnode,
# 160 bytes after the header of the system attributes.  Since e90badec11
# ("Inherit the project ID for every object type", in 2.4.5) every new symlink
# gets a project ID when the pool has project_quota active, and that is stored
# ahead of the target.  compatibility=grub2 includes project_quota.
#
# The pool is made with the features of compatibility=grub2, with a kernel, an
# initrd and grub.cfg.  GRUB loads the kernel through the link "vmlinuz", which
# is recreated the way Debian's and Ubuntu's kernel packages do it: a new link
# is made and renamed over the old one.  After each step
#   - the raw dnode shows where the target is
#   - grub-fstest (GRUB's own ZFS code, as a program) reads the kernel
#   - another VM boots from the pool with GRUB, and its console is shown
# First without the link, as a control: GRUB loads the kernel by its real name.
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool bpool on the run disk $DEMO_DISK, exported at the end.
set -u
P=bpool V=${DEMO_DISK:-} T=/var/tmp/grubdemo
set -- ${DEMO_DISKS:-}
G=${2:-}; G=${G%1}	# the whole of run disk 1: GRUB, and the way to and from the host
mkdir -p $T /etc/zfs
run() { echo "\$ $*"; "$@"; }
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
uint() { od -An -v -tu$2 -j $1 -N $2 $T/raw | tr -d ' \n'; }	# OFFSET SIZE
where() {	# FILE: where the target of symlink /bpool/FILE is on the disk
	local obj off dva size target dn bonus hdr o
	obj=$(stat -c %i /$P/$1) target=$(readlink /$P/$1)
	off=$(printf %x $((obj / 32 * 16384)))
	set -- $(zdb -e -p "${V%/*}" -ddddd $P/ 0 2>/dev/null | awk -v o=$off '$1 == o && $2 == "L0" {
	    for (i = 4; i <= NF; i++) if ($i ~ /L\/[0-9a-f]+P$/) { gsub(/[LP]/, "", $i); print $3, $i; exit } }')
	[ $# = 2 ] || { echo '?'; return; }
	dva=$1 size=$2
	zdb -e -p "${V%/*}" -R $P "${dva%:*}:$size:dr" >$T/raw 2>/dev/null
	dn=$((obj % 32 * 512)); bonus=$((dn + 64 + 128 * $(uint $((dn + 3)) 1)))
	hdr=$((($(uint $((bonus + 4)) 2) >> 10) * 8))
	for o in 160 168; do
		[ "$(tail -c +$((bonus + hdr + o + 1)) $T/raw | head -c ${#target})" = "$target" ] && { echo $o; return; }
	done
	echo '?'
}
nbad= nok=0
check() {	# LABEL FILE: grub-fstest, then a real boot, with grub.cfg loading FILE
	local at n fst boot
	echo; echo "################ $1 ################"
	run ls -l /$P | grep -v '^total'
	at=; [ -L /$P/$2 ] && { zpool sync $P; at=$(where $2); echo "  on the disk, the target of $2 is $at bytes after the header; GRUB reads it at 160"; }
	cat >/$P/grub/grub.cfg <<-EOF
	set timeout=0
	menuentry 'Linux' {
		echo 'GRUB: linux /$2'
		linux /@/$2 console=ttyS0 quiet panic=-1
		initrd /@/initrd.img-6.8.0
	}
	EOF
	run zpool export $P || die "export failed"
	echo "\$ grub-fstest $V cmp (loop0)/@/$2 vmlinuz-6.8.0"
	fst=ok; grub-fstest "$V" cmp "(loop0)/@/$2" $T/vmlinuz 2>&1 || fst=FAILED
	echo "  grub-fstest: $fst"
	echo "\$ (another VM boots from the pool with GRUB)"
	n=$(zr trigger grubboot) || die "the boot VM failed: $n"
	dd if="$G" iflag=direct bs=1M skip=128 count=$((n / 1048576 + 1)) status=none | head -c "$n" | tr -d '\r' |
	    sed 's/\x1b\[[0-9;?]*[A-Za-z]//g; s/\x1bc//g' >$T/boot.txt
	grep -aE 'GRUB:|error:|BOOTED|Press any key|Kernel panic' $T/boot.txt | sed 's/^ */    | /'
	boot=ok; grep -aq '^BOOTED' $T/boot.txt || boot="DOES NOT BOOT"
	echo "  boot: $boot"
	run zpool import -o cachefile=none -d "${V%/*}" $P || die "import failed"
	echo "\$ cmp /$P/$2 vmlinuz-6.8.0"; cmp /$P/$2 $T/vmlinuz || die "ZFS itself reads the wrong data"
	echo "  ZFS: ok"
	if [ $fst = ok ] && [ "$boot" = ok ]; then nok=$((nok + 1)); else nbad="$nbad${nbad:+, }$1"; fi
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version); $(grub-fstest --version)"
[ -b "$V" ] && [ -b "$G" ] || die "needs two run disks"
dd if=/demo/grubdisk.img of="$G" oflag=direct bs=1M conv=sync status=none || die "can't write GRUB"
n=$(zr trigger kernel) || die "no kernel from the host"
dd if="$G" iflag=direct bs=1M skip=64 count=$((n / 1048576 + 1)) status=none | head -c "$n" >$T/vmlinuz
zpool destroy -f $P 2>/dev/null; zpool labelclear -f "$V" 2>/dev/null
# the features in compatibility.d/grub2-2.12 (which grub2 is a link to)
F=
for f in allocation_classes async_destroy block_cloning bookmarks device_rebuild embedded_data empty_bpobj enabled_txg \
    extensible_dataset filesystem_limits hole_birth large_blocks livelist log_spacemap lz4_compress project_quota \
    resilver_defer spacemap_histogram spacemap_v2 userobj_accounting zilsaxattr zpool_checkpoint; do F="$F -o feature@$f=enabled"; done
echo "\$ zpool create -d -o feature@...=enabled (those of compatibility=grub2) -O mountpoint=/$P $P $V"
zpool create -f -d $F -o cachefile=none -O mountpoint=/$P $P "$V" || die "zpool create failed"
run zpool get -o property,value feature@project_quota $P
mkdir /$P/grub
cp $T/vmlinuz /$P/vmlinuz-6.8.0; cp /demo/initrd.gz /$P/initrd.img-6.8.0
check "control: grub.cfg names the kernel file itself" vmlinuz-6.8.0
[ -z "$nbad" ] || die "GRUB can't load the kernel by its real name"
echo; echo "\$ ln -s vmlinuz-6.8.0 vmlinuz.dpkg-tmp; mv -T vmlinuz.dpkg-tmp vmlinuz   (as a kernel update does)"
ln -s vmlinuz-6.8.0 /$P/vmlinuz.dpkg-tmp && mv -T /$P/vmlinuz.dpkg-tmp /$P/vmlinuz || die "no link"
check "grub.cfg names the symlink vmlinuz" vmlinuz
echo; run rm /$P/vmlinuz
run ln /$P/vmlinuz-6.8.0 /$P/vmlinuz
[ -n "$nbad" ] && linkbad=1 || linkbad=0
check "the symlink replaced by a hard link (the workaround)" vmlinuz
echo; echo "################ the end state ################"
run zpool scrub -w $P
run zpool status -v $P
run zpool export $P
[ $nok -ge 2 ] || die "a boot without a symlink failed: $nbad"
if [ $linkbad = 1 ]; then
	echo "# with the kernel's real name, and with a hard link, the same system boots"
	result "RESULT BUG: GRUB can't follow the new symlink; the system doesn't boot"
	exit 1
fi
result "RESULT OK: GRUB follows the new symlink, and the system boots"
exit 0
