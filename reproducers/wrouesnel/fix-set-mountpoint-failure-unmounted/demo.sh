#!/bin/bash
# demo.sh -- a zfs set of a mountpoint that fails for another property.
#
# "zfs set mountpoint=... quota=..." unmounts the file system and the children
# that inherit the mountpoint, sets the properties, and mounts them again.
# Without the fix, it doesn't mount them again if one of the properties can't
# be set.
#
# Steps:
#   1. a file system with a child, a file in each, and an unmounted child
#   2. zfs set mountpoint=/new with a quota that is too small
#   3. the same command with a pool that is read-only, so nothing can be set
#   4. RESULT BUG if the file systems are unmounted after both, RESULT OK if
#      they are mounted where the mountpoint property says
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; zpool export $P 2> /dev/null; exit 2; }
where() { awk -v d="$1" '$1 == d && $3 == "zfs" { print $2 }' /proc/self/mounts; }
see() {	# DIR: sets R to "mounted" if both are mounted below DIR with their files
	run zfs get -r -t filesystem -o name,property,value,source mountpoint,mounted $P/fs
	R=mounted
	for f in fs fs/child; do
		d=$1${f#fs}
		if [ "$(where $P/$f)" = "$d" ] && [ "$(cat "$d/file" 2> /dev/null)" = "$f" ]; then
			note "$P/$f is mounted at $d, and its file is there"
		else
			note "$P/$f isn't mounted: no $d/file"; R=unmounted
		fi
	done
	[ -z "$(where $P/fs/idle)" ] || die "$P/fs/idle wasn't mounted before, and is now"
	note "$P/fs/idle is unmounted, as before"
}

zpool destroy -f $P 2> /dev/null

step "1. a file system with a child, and an unmounted child"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
for f in fs fs/child fs/idle; do run zfs create $P/$f || die "zfs create"; done
run zfs unmount $P/fs/idle || die "unmount"
echo fs > /$P/fs/file; echo fs/child > /$P/fs/child/file
dd if=/dev/urandom of=/$P/fs/data bs=1M count=4 status=none; run zpool sync $P
see /$P/fs
[ $R = mounted ] || die "unexpected start"

step "2. a new mountpoint, with a quota that is smaller than the data"
run zfs set mountpoint=/new quota=1M $P/fs && die "the quota was set"
note "exit status $?"
[ "$(zfs get -H -o value mountpoint $P/fs)" = /new ] || die "the mountpoint wasn't set"
see /new
R2=$R
[ $R = mounted ] || { note "mounted by hand:"; run zfs mount $P/fs && run zfs mount $P/fs/child || die "mount"; }

step "3. a new mountpoint in a pool that was imported read-only"
run zpool export $P || die "export"
run zpool import -o readonly=on -d "$(dirname "$DEMO_DISK")" $P || die "import"
run zfs unmount $P/fs/idle || die "unmount"
run zfs set mountpoint=/other $P/fs && die "the mountpoint was set"
note "exit status $?"
see /new
R3=$R

step "4. result"
note "after the quota that failed:      $R2"
note "after the set in a read-only pool: $R3"
cd /; zpool export $P
case "$R2 $R3" in
"unmounted unmounted") echo "RESULT BUG: a zfs set that fails leaves the file systems unmounted" ;;
"mounted mounted") echo "RESULT OK: after a zfs set that fails, the file systems are mounted where their mountpoint says" ;;
*) echo "RESULT ERROR: $R2 after the first, $R3 after the second" ;;
esac
