#!/bin/bash
# demo.sh -- data written through mmap is lost when a file system is made
# read-only and then unmounted or exported (Linux).
#
# Three files on each file system hold "version 1", safely on disk.  Each is
# then changed to "version 2" in a different way:
#   write   echo into the file (write(2)): the control
#   mmap    stored through a shared mapping, no msync; the file is closed
#   msync   as mmap, and then flushed with sync FILE (fsync): the workaround
# Then the file system is made read-only and unmounted, all within a second or
# two, and read again:
#   prop-export    zfs set readonly=on, zpool export, zpool import
#   prop-unmount   zfs set readonly=on, zfs unmount, zfs mount
#   remount        mount -o remount,ro, zfs unmount, zfs mount
#   ext4           mount -o remount,ro, umount, mount: the other control
# Every file must hold version 2.
#
# Release build, every ZFS and vm setting at its default.  No command fails.
#
# Builds: repro  openzfs/zfs master plus the test  -> "RESULT BUG: data written through mmap is gone ..."
#         fixed  the fix branch                    -> "RESULT OK: every file has the data written through mmap ..."
# Run as root:  /demo/demo.sh     under a minute.
set -u
PATH=$PATH:$(dirname "$(readlink -f "$0")"):/demo/bin:/usr/sbin:/sbin
P=tank E=/run/ext4
read -r D1 D2 _ <<<"$DEMO_DISKS"

run() { echo "# $*"; "$@"; }
must() { run "$@" || die "'$*' failed"; }
step() { echo; echo "== $*"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
first() { head -n 1 "$1" 2>/dev/null | tr -d '\0'; }

prepare() {	# DIR: version 1 of the three files
	for f in write mmap msync; do
		mmapw "$1/$f" "version 1" || die "mmapw failed"
		sync "$1/$f" || die "sync failed"
	done
	echo "-> $1/{write,mmap,msync} hold \"version 1\", fsynced"
}
change() {	# DIR: version 2, each file in its own way
	echo "# echo \"version 2\" > $1/write"
	echo "version 2" >"$1/write" || die "write failed"
	must mmapw "$1/mmap" "version 2"
	must mmapw "$1/msync" "version 2"
	must sync "$1/msync"
	echo "-> before going read-only, $1/mmap reads \"$(first "$1/mmap")\""
}
lost= ctl= n=0
check() {	# CASE DIR: expected and actual contents
	local f got want="version 2" mark
	printf '   %-8s %-12s %-12s\n' file expected actual
	for f in write mmap msync; do
		got=$(first "$2/$f"); mark=
		if [ "$got" != "$want" ]; then
			mark='<-- LOST'
			case $1/$f in
			ext4/*|*/write|*/msync) ctl="$ctl $1/$f" ;;
			*) lost="$lost $1" n=$((n + 1)) ;;
			esac
		fi
		printf '   %-8s %-12s %-12s %s\n' "$f" "$want" "${got:-(empty)}" "$mark"
	done
}

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
echo "vm.dirty_expire_centisecs=$(cat /proc/sys/vm/dirty_expire_centisecs) vm.dirty_writeback_centisecs=$(cat /proc/sys/vm/dirty_writeback_centisecs) (the kernel writes mmap changes back after about 30 s)"
zpool destroy -f $P 2>/dev/null
umount $E 2>/dev/null

step "a pool and an ext4 file system, all settings at their defaults"
must zpool create -f -O mountpoint=/run/$P $P "$D1"
for c in prop-export prop-unmount remount; do
	must zfs create $P/$c
	prepare /run/$P/$c
done
must mkfs.ext4 -q -F "$D2"
mkdir -p $E
must mount -t ext4 "$D2" $E
prepare $E

step "1. zfs set readonly=on, then export and import the pool"
change /run/$P/prop-export
must zfs set readonly=on $P/prop-export
must zpool export $P
must zpool import -d /dev $P
check prop-export /run/$P/prop-export

step "2. zfs set readonly=on, then unmount and mount"
change /run/$P/prop-unmount
must zfs set readonly=on $P/prop-unmount
must zfs unmount $P/prop-unmount
must zfs mount $P/prop-unmount
check prop-unmount /run/$P/prop-unmount

step "3. mount -o remount,ro, then unmount and mount"
change /run/$P/remount
must mount -o remount,ro /run/$P/remount
must zfs unmount $P/remount
must zfs mount $P/remount
check remount /run/$P/remount

step "4. the control: ext4, mount -o remount,ro, then unmount and mount"
change $E
must mount -o remount,ro $E
must umount $E
must mount -t ext4 "$D2" $E
check ext4 $E
must umount $E

step "what the system reported"
echo "# zpool status $P"
zpool status $P | grep -E 'state:|errors:' | sed 's/^/   /'
echo "   every command above exited 0"

echo
zpool export $P
if [ -n "$ctl" ]; then
	echo "RESULT ERROR: a control lost data:$ctl"
	exit 2
elif [ "$n" = 3 ]; then
	echo "RESULT BUG: data written through mmap is gone in $n of 3 cases on ZFS (${lost# }), with no error; write, msync and ext4 kept theirs"
elif [ "$n" = 0 ]; then
	echo "RESULT OK: every file has the data written through mmap, on ZFS and on ext4"
else
	echo "RESULT ERROR: only $n of 3 cases lost data (${lost# })"
	exit 2
fi
