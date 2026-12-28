#!/bin/bash
# demo.sh -- wrouesnel/fix-removal-stale-child-v2: `zpool remove` accepts a mirror with one side offline, since it copies
# from the other side.  If the offline side comes back while the data is copied, it is read too, although it is stale.
# The copy isn't verified, and the removed mirror is gone afterwards, so the stale data is all that is left.
#
#   1. a pool on a mirror of disks A and B, with a file "old"; then disk C is added;
#   2. A goes offline, and a file "new" is written: some of it to C, the rest only to B;
#   3. `zpool remove` starts to move the mirror's data to C, and A is brought online again;
#   4. when the removal is done: what does zpool status say, is "new" still what was written, what does a scrub find?
#   bug   : zpool status says that the pool is healthy, but "new" is damaged for good  -> RESULT BUG
#   fixed : A isn't read until it has been resilvered; the file is intact               -> RESULT OK
#
# Tunables.  The bug needs none of them; they make a run of a minute show it each time:
#   zfs_removal_suspend_progress, zfs_scan_suspend_progress
#       On real disks the removal and the resilver of A take hours.  Here they take a second.  The first holds the
#       removal until A is back, the second holds the resilver until the removal is done.
#   zfs_remove_max_segment (16 MB -> 128 KB), zfs_vdev_mirror_rotating_seek_inc (5 -> 0),
#   zfs_vdev_mirror_non_rotating_seek_inc (1 -> 0)
#       ZFS chooses the side of a mirror for each read.  It prefers the disk with fewer reads under way and with the
#       shorter seek, so a disk that has begun to read a file in order tends to go on with it.  The part of "new" on
#       the mirror is only about ten reads of 16 MB, and in some runs B gets all of them.  With small reads and no
#       preference for the shorter seek, each run reads from both sides.
# The demo measures how much of "new" was on the mirror and how much was read from A.  If the case didn't come about, it
# says so: RESULT ERROR.
# Run as root: /demo/demo.sh   (about a minute).
set -u
P=tank
PARAM=/sys/module/zfs/parameters
read -r A B C <<<"${DEMO_DISKS:-}"
[ -n "${C:-}" ] || { echo "RESULT ERROR: needs three disks in DEMO_DISKS"; exit 2; }

run() { echo; echo "\$ $*"; "$@"; local rc=$?; [ $rc = 0 ] || echo "  (exit status $rc)"; return $rc; }
status() { echo; echo "\$ zpool status -v $P"; zpool status -v $P | sed 's/^/  /' | head -n "${1:-40}"; }
sum() { sha256sum </$P/"$1" 2>/dev/null | cut -c1-64; }
hold() { echo; echo "\$ echo $2 > $PARAM/$1"; echo "$2" >"$PARAM/$1" || { echo "RESULT ERROR: can't set $1"; exit 2; }; }
kib_read() { awk '{print int($3 / 2)}' "/sys/class/block/${1#/dev/}/stat"; }	# KiB read from a partition

echo "# $(uname -sr), $(nproc) CPUs; module $(cat /sys/module/zfs/version); build ${DEMO_BUILD:-?}"
echo "# A=$A B=$B C=$C"

run zpool create -f -O compression=off $P mirror "$A" "$B" || { echo "RESULT ERROR: no pool"; exit 2; }
run dd if=/dev/urandom of=/$P/old bs=1M count=300 status=none
run zpool sync $P
run zpool add -f $P "$C"
run zpool offline $P "$A"
run dd if=/dev/urandom of=/$P/new bs=1M count=300 status=none
run zpool sync $P
want=$(sum new)
echo "  sha256 of 'new': $want"
read -r onmirror blocks <<<"$(zdb -ddddd $P/ "$(ls -i /$P/new | awk '{print $1}')" |
    awk '$2 == "L0" {split($3, d, ":"); n++; if (d[1] == 0) m++} END {print m + 0, n + 0}')"
echo "  blocks of 'new' on the mirror, so only on B: $onmirror of $blocks"
[ "$onmirror" -gt 0 ] || { echo "RESULT ERROR: nothing of 'new' is on the mirror, so A missed none of it"; exit 2; }
status
hold zfs_scan_suspend_progress 1
hold zfs_removal_suspend_progress 1
hold zfs_remove_max_segment 131072
hold zfs_vdev_mirror_rotating_seek_inc 0
hold zfs_vdev_mirror_non_rotating_seek_inc 0
run zpool remove $P mirror-0 || { echo "RESULT ERROR: the removal was refused"; exit 2; }
run zpool online $P "$A"
zpool sync $P
status
zpool status $P | grep -q "Evacuation of mirror in progress" || { echo "RESULT ERROR: the removal is not running"; exit 2; }
zpool status $P | awk -v a="${A#/dev/}" '$1 == a && $2 == "ONLINE" {ok = 1} END {exit !ok}' ||
    { echo "RESULT ERROR: A is not online"; exit 2; }
a0=$(kib_read "$A") b0=$(kib_read "$B")
hold zfs_removal_suspend_progress 0
run zpool wait -t remove $P
a=$((($(kib_read "$A") - a0) / 1024)) b=$((($(kib_read "$B") - b0) / 1024))
echo
echo "# The removal read $a MiB from A, which is stale, and $b MiB from B"
run zpool status -x $P
zpool status $P | grep -q "^remove: Removal of .* completed" || { echo "RESULT ERROR: the removal didn't complete"; exit 2; }
hold zfs_scan_suspend_progress 0
run zpool wait -t resilver $P
echo
echo "# Read the file from the disk: export and import first"
run zpool export $P
run zpool import -d /dev $P || { echo "RESULT BUG: zpool remove copied stale data, the file is lost (and the pool with it)"; exit 1; }
got=$(sum new)
echo
echo "\$ sha256sum /$P/new"
echo "  written: $want"
echo "  now:     ${got:-(unreadable)}"
run zpool scrub -w $P
status 30
errs=$(zpool status $P | sed -n 's/^errors: //p')
zpool export $P
echo
if [ "$got" = "$want" ] && [ "$errs" = "No known data errors" ]; then
	# Intact proves the fix only if it's because A wasn't read.
	if [ "${DEMO_BUILD:-}" = repro ] || [ "$a" -gt 0 ]; then
		echo "  The file is intact, but this run didn't test the bug: $a MiB were read from A, and none of 'new' by chance"
		echo "RESULT ERROR: no stale data was read, so this run shows nothing"
		exit 2
	fi
	echo "  All of it was read from B: A was online, but stale"
	echo "RESULT OK: the file is intact after the removal"
	exit 0
fi
echo "  ==> WRONG: the file was on B, which stayed online all the time"
echo "RESULT BUG: zpool remove copied stale data, the file is lost"
exit 1
