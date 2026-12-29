#!/bin/bash
# demo.sh -- a mounted snapshot and the exec and setuid properties of its dataset
#
# A snapshot inherits exec and setuid from its dataset.  They are options of a
# mount.  This mounts a snapshot below .zfs/snapshot and with mount(8), before
# and after exec=off and setuid=off, runs a program in it, and shows the options.
#
#   FreeBSD without the fix: exec=off and setuid=off are never applied (below
#   .zfs/snapshot, nosuid is always set).
#   Linux without the fix: they are applied when the snapshot is mounted, but
#   a mounted snapshot doesn't follow a change.          -> RESULT BUG
#   With the fix: they are applied, and a change is followed.  -> RESULT OK
#
# Run as root: /demo/demo.sh (a few seconds).
set -u
P=demo516 M=/demo516 S=/demo516s
V=${DEMO_DISK:-}
wrong=0 n=0
fb=; [ "$(uname)" = FreeBSD ] && fb=1

say() { echo; echo "\$ $*"; }
run() { say "$*"; "$@"; }
result() { echo; echo "$1"; echo; exit "$2"; }
options() {
	if [ -n "$fb" ]; then mount -v | awk -v m="$1" '$3 == m' | sed 's/, fsid.*/)/'
	else awk -v m="$1" '$2 == m { l = $1 " on " $2 " (" $4 ")" } END { print l }' /proc/mounts; fi
}
# check DIR: with exec=off and setuid=off, the program must not run, and nosuid must be set
check() {
	n=$((n + 1))
	say "$1/prog"
	if "$1/prog" 2>/dev/null; then echo "   it runs, although exec=off"; wrong=$((wrong + 1))
	else echo "   it doesn't run, as expected"; fi
	n=$((n + 1))
	o=$(options "$1"); echo "   $o"
	case $o in *nosuid*) echo "   nosuid is set, as expected" ;; *) echo "   nosuid is NOT set, although setuid=off"; wrong=$((wrong + 1)) ;; esac
}
unmount_snap() { umount $S 2>/dev/null; umount $M/fs/.zfs/snapshot/snap 2>/dev/null; }
# mount_snap auto|manual: sets d
mount_snap() {
	unmount_snap
	if [ "$1" = auto ]; then d=$M/fs/.zfs/snapshot/snap; run ls $d || result "RESULT ERROR: the snapshot can't be read" 2
	else d=$S; run mount -t zfs $P/fs@snap $S || result "RESULT ERROR: the snapshot can't be mounted" 2; fi
	cmp $d/prog $M/fs/prog || result "RESULT ERROR: the snapshot's data can't be read" 2
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}; $(zfs version 2>/dev/null | tail -1)"
zpool destroy -f $P 2>/dev/null
if [ -z "$V" ]; then mkdir -p /var/tmp/demo516; truncate -s 1g /var/tmp/demo516/vdev; V=/var/tmp/demo516/vdev; fi
mkdir -p $S
run zpool create -f -O mountpoint=$M $P "$V" || result "RESULT ERROR: no pool" 2
run zfs create $P/fs || result "RESULT ERROR: no file system" 2
printf '#!/bin/sh\necho "   the program ran"\n' > $M/fs/prog && chmod 755 $M/fs/prog
run $M/fs/prog || result "RESULT ERROR: the program does not run in the file system" 2
run zfs snapshot $P/fs@snap

for how in auto manual; do
	[ $how = auto ] && t="below .zfs/snapshot" || t="with mount(8)"
	# busybox mount, in the Linux image, never looks up the properties
	if [ -n "$fb" ] || [ $how = auto ]; then
		echo; echo "== $t: exec and setuid are off when it is mounted"
		run zfs set exec=off setuid=off $P/fs
		mount_snap $how; check $d
		zfs inherit exec $P/fs; zfs inherit setuid $P/fs
	fi
	echo; echo "== $t: exec and setuid are turned off after it was mounted"
	mount_snap $how
	say "$d/prog"; "$d/prog" || result "RESULT ERROR: the program doesn't run with exec=on" 2
	run zfs set exec=off setuid=off $P/fs
	check $d
	zfs inherit exec $P/fs; zfs inherit setuid $P/fs
done
unmount_snap
run zpool status -x
zpool export $P
[ $wrong = 0 ] && result "RESULT OK: the snapshot had the right mount options in all $n checks" 0
result "RESULT BUG: $wrong of $n checks: a mounted snapshot didn't apply exec=off or setuid=off" 1
