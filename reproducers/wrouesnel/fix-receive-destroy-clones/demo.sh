#!/bin/bash
# demo.sh -- zfs receive -F unmounts clones that have nothing to do with it.
#
# A replica has a snapshot that two clones were made of, both mounted somewhere
# else in the pool.  The snapshot is destroyed at the source, so the next
# incremental "zfs receive -F" destroys it at the replica too.  Without the
# fix, it unmounts the clones for that.  One of them is in use, so the snapshot
# isn't destroyed, and the other one, which is legacy, stays unmounted.
# With the fix, both stay mounted, and the snapshot is marked for a deferred
# destroy.  The exit status is 1 in both cases while there is a clone.
#
# Steps:
#   1. a source, its replica, and two clones of a snapshot of the replica
#   2. the snapshot is destroyed at the source, and there is new data
#   3. two incremental replication streams are received
#   4. RESULT BUG if the legacy clone was unmounted and the snapshot is left
#      as it was, RESULT OK if both clones stayed mounted and the snapshot is
#      marked
#   5. without the clones, the next receive removes what was left
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; exec 9<&-; umount /legacy 2> /dev/null; zpool export $P 2> /dev/null; exit 2; }
yes() { "$@" > /dev/null 2>&1 && echo yes || echo no; }
mounted() { grep -q "^$P/$1 $2 " /proc/mounts; }
arrived() { [ "$(zfs get -H -o value guid $P/src@$1)" = "$(zfs get -H -o value guid $P/dst@$1 2> /dev/null)" ]; }
follow() {	# N: snapshot the source as @N and receive it
	run zfs snapshot -r $P/src@$1
	echo "# zfs send -R -i @$(($1 - 1)) $P/src@$1 | zfs receive -F $P/dst"
	zfs send -R -i @$(($1 - 1)) $P/src@$1 2> /dev/null | zfs receive -F $P/dst 2>&1; rc=$?
	note "exit status: $rc"
}

umount /legacy 2> /dev/null; zpool destroy -f $P 2> /dev/null

step "1. a source, its replica, and two clones"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
run zfs create $P/src && run zfs create $P/src/home || die "zfs create"
echo old > /$P/src/home/file
run zfs snapshot -r $P/src@1; run zfs snapshot -r $P/src@2
echo "# zfs send -R $P/src@2 | zfs receive $P/dst"
zfs send -R $P/src@2 | zfs receive $P/dst || die "the first receive"
run zfs clone $P/dst/home@1 $P/busy || die "zfs clone"
run zfs clone -o mountpoint=legacy $P/dst/home@1 $P/legacy || die "zfs clone"
mkdir -p /legacy; run mount -t zfs $P/legacy /legacy || die "mount"
exec 9< /$P/busy/file
note "$P/busy has an open file"

step "2. $P/src/home@1 is destroyed at the source"
run zfs destroy $P/src/home@1 || die "zfs destroy"

step "3. the replica follows, twice"
follow 3
a=$(yes mounted legacy /legacy) b=$(yes mounted busy /$P/busy)
note "$P/legacy is still mounted: $a"; note "$P/busy is still mounted: $b"
follow 4
c=$(yes arrived 3) d=$(yes arrived 4)
note "snapshot 3 arrived: $c, snapshot 4 arrived: $d"
m=$(zfs list -r -H -o defer_destroy -t snapshot $P/dst | grep -c on)
note "snapshots that are marked for a deferred destroy: $m"
a2=$(yes mounted legacy /legacy) b2=$(yes mounted busy /$P/busy)

step "4. result"
run zfs list -r -t snapshot -o name,defer_destroy $P
run zfs get -r -t filesystem mounted $P
e=$(cat <&9); note "the open file in $P/busy says: $e"
exec 9<&-

if [ "$c$d" = yesyes ]; then
	step "5. without the clones"
	umount /legacy; run zfs destroy $P/legacy; run zfs destroy $P/busy
	follow 5
	run zfs list -r -t snapshot -o name $P/dst
	left=$(zfs list -r -H -o name -t all $P/dst | grep -c "recv-")
else
	rc=- left=-
fi
umount /legacy 2> /dev/null
run zpool status -x
zpool export $P
echo
case "$a $b $a2 $b2 $c $d $m $e $rc $left" in
"yes yes yes yes yes yes 1 old 0 0") echo "RESULT OK: both clones stayed mounted, and the snapshot is marked for a deferred destroy" ;;
"no yes no yes yes yes 0 old 0 0") echo "RESULT BUG: the legacy clone was unmounted, and the snapshot wasn't destroyed, because the other clone is in use" ;;
*) echo "RESULT ERROR: clones mounted: $a $b $a2 $b2, arrived: $c $d, marked: $m, file: $e, last receive: $rc, left: $left" ;;
esac
