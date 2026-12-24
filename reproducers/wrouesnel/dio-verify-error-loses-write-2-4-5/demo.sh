#!/bin/bash
# demo.sh -- zfs-2.4.5: an O_DIRECT write whose buffer changes while it is
# written fails with EIO, and an earlier write to the same record, which
# write() and fsync() had confirmed, is lost with it.
#
# On Linux, ZFS checks an O_DIRECT write after writing it.  If the program
# changed the buffer meanwhile, the checksum doesn't match and the write
# fails.  By then ZFS has already dropped the older change to that record that
# was waiting for the next pool sync, and it isn't put back.  The record
# returns to what the last sync had stored.
#
# The pool is a mirror with every setting at its default.  No fault is
# injected.  Steps:
#   version 1  written to the whole file, fsync, zpool sync   (on disk)
#   version 2  written to record 3, fsync                     (confirmed)
#   version 3  written to record 3 with O_DIRECT, buffer changing: EIO
# Record 3 must then hold version 2.
#
# Builds: bug  openzfs/zfs zfs-2.4.5, release build -> "RESULT BUG: fsynced data is gone ..."
#         (no fix image yet)
# Run as root:  /demo/demo.sh     under a minute.
set -u
PATH=$PATH:$(dirname "$(readlink -f "$0")")	# diorace
P=tank F=/tank/file R=3
read -r D1 D2 _ <<<"$DEMO_DISKS"

run() { echo "# $*"; "$@"; }
step() { echo; echo "== $*"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
# the DIO column of `zpool status -d`: O_DIRECT writes that failed the check
# (on a mirror or raidz it is counted on that row, not on the disks)
st() { echo; echo "# zpool status -d $P"; zpool status -d $P | sed 's/^/   /'; echo; }
dio() { zpool status -dp $P | awk -v p=$P '$2 == "ONLINE" && $1 != p { n += $NF } END { print n + 0 }'; }

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
zpool destroy -f $P 2>/dev/null

step "1. a mirror, all settings at their defaults"
run zpool create -f $P mirror "$D1" "$D2" || die "zpool create failed"
zfs get -o property,value,source compression,recordsize,direct,sync $P | sed 's/^/   /'
echo "   zfs_vdev_direct_write_verify=$(cat /sys/module/zfs/parameters/zfs_vdev_direct_write_verify)"

lost=0
for round in 1 2 3 4 5; do
	step "2. version 1 of the whole file: write, fsync, zpool sync"
	run diorace fill $F 8 1 || die "fill failed"
	run zpool sync $P
	echo "-> record $R holds: $(diorace which $F $R)"

	step "3. version 2 of record $R: write, fsync. Then version 3 with O_DIRECT while its buffer changes"
	run diorace race $F $R 500; rc=$?
	[ $rc = 1 ] && die "the program failed"
	if [ $rc = 3 ]; then
		echo "RESULT OK: no O_DIRECT write failed"; zpool export $P; exit 0
	fi
	now=$(diorace which $F $R)
	echo "-> record $R holds: $now   (version 2 was confirmed by fsync)"
	st
	echo "# zpool events | grep dio_verify"
	zpool events | grep dio_verify | tail -3 | sed 's/^/   /'
	[ "$now" = "version 2" ] || { lost=1; break; }
	echo "-> the pool synced between the two writes; again"
done

step "4. after an export and import"
run zpool export $P && run zpool import $P || die "reimport failed"
after=$(diorace which $F $R)
echo "-> record $R holds: $after"
run zpool scrub -w $P
zpool status $P | grep -E 'scan:|errors:' | sed 's/^/   /'

step "5. the workaround: direct=disabled"
run zfs set direct=disabled $P
diorace fill $F 8 1; zpool sync $P
b=$(dio); run diorace race $F $R 500; rc5=$?
echo "-> new failed O_DIRECT writes: $(($(dio) - b))"

echo
zpool export $P
if [ $lost = 1 ] && [ "$after" = "version 1" ]; then
	echo "RESULT BUG: fsynced data is gone (record $R went back from version 2 to version 1; the pool reports no data errors)"
	[ $rc5 = 3 ] || echo "note: an O_DIRECT write also failed with direct=disabled"
elif [ $lost = 0 ]; then
	echo "RESULT OK: the fsynced data survived the failed write"
else
	echo "RESULT ERROR: record $R holds $after after the import, $now before"
fi
