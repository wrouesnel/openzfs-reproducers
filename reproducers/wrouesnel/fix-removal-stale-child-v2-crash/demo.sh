#!/bin/bash
# demo.sh -- wrouesnel/fix-removal-stale-child-v2-crash: when `zpool remove` can't read or write some of the data, it
# cancels the removal.  But until it does, the error is only remembered in memory, while the table of what was copied
# where is written to disk.  After a crash in between, the removal goes on behind the data that wasn't copied,
# completes, and the disk with the data is gone from the pool.
#
#   1. a pool on disk A with a file; disk C is added, and A is to be removed;
#   2. 80 MB in the middle of the file can't be read while they are copied (a device-mapper error target);
#   3. the power is cut after that, before the removal is canceled;
#   4. after the boot A can be read again.  The pool is imported, and the removal goes on;
#   5. is the file still what was written?
#   bug   : the removal completes, the file is damaged for good                          -> RESULT BUG
#   fixed : the error is on disk; the removal is canceled, the file is intact            -> RESULT OK
#
# How the power cut comes at the right moment.  On a large disk the removal goes on to the end of the metaslab (up to
# 16 GB) before it looks at the errors, which can take minutes.  Here it takes a second.  So the demo holds the cancel:
# it needs the lock on the list of pools, and that is held by a `zpool add` to another, unrelated pool whose disk
# doesn't answer (suspended with device-mapper).  The tunable zfs_removal_suspend_progress holds the removal until this
# is set up.  The bug needs neither of them.
# The demo waits until the `zpool add` has the lock and until the module's message says that the removal is about to be
# canceled, and checks after the boot that the pool on disk still has the removal in progress.  If not, it says so:
# RESULT ERROR.
# Run as root: /demo/demo.sh   (one to two minutes, with the power cut).
set -u
P=tank
PARAM=/sys/module/zfs/parameters
MSG=/proc/spl/kstat/zfs/dbgmsg
read -r A C D <<<"${DEMO_DISKS:-}"
[ -n "${D:-}" ] || { echo "RESULT ERROR: needs three disks in DEMO_DISKS"; exit 2; }
DM=/dev/mapper/diskA
OTHER=/dev/mapper/diskD

run() { echo; echo "\$ $*"; "$@"; local rc=$?; [ $rc = 0 ] || echo "  (exit status $rc)"; return $rc; }
status() { echo; echo "\$ zpool status -v $P"; zpool status -v $P | sed 's/^/  /' | head -n "${1:-40}"; }
sum() { sha256sum </$P/file 2>/dev/null | cut -c1-64; }
dm_disk() { modprobe dm-mod 2>/dev/null; dmsetup create "$1" --table "0 $(blockdev --getsz "$2") linear $2 0" && udevadm settle; }
wait_for() {	# SECONDS COMMAND...: wait until COMMAND succeeds; its output is printed
	local i n=$(($1 * 5)); shift
	for ((i = 0; i < n; i++)); do
		"$@" && return 0
		sleep 0.2
	done
	return 1
}
has_lock() {	# PID: is this zpool add waiting for its pool to sync?  It has the lock then
	grep -q spa_vdev_add "/proc/$1/stack" && grep -q txg_wait_synced "/proc/$1/stack"
}

phase=$(zr phase)
if [ "$phase" = 0 ]; then
	echo "# $(uname -sr), $(nproc) CPUs; module $(cat /sys/module/zfs/version); build ${DEMO_BUILD:-?}"
	dm_disk diskA "$A" || { echo "RESULT ERROR: no device-mapper"; exit 2; }
	echo "# diskA = $A through device-mapper, C = $C"
	dm_disk diskD "$D" && zpool create -f other $OTHER && truncate -s 64M /root/more ||
	    { echo "RESULT ERROR: no second pool"; exit 2; }
	run zpool create -f -O compression=off $P $DM || { echo "RESULT ERROR: no pool"; exit 2; }
	run dd if=/dev/urandom of=/$P/file bs=1M count=200 status=none
	run zpool sync $P
	want=$(sum)
	echo "  sha256 of the file: $want"
	echo "$want" >/$P/sum
	run zpool sync $P
	run zpool add -f $P "$C"
	status

	off=$(zdb -ddddd $P/ "$(ls -i /$P/file | awk '{print $1}')" | awk '$2 == "L0" {split($3, d, ":"); print d[2]}' | sed -n 600p)
	[ -n "$off" ] || { echo "RESULT ERROR: no block address of the file"; exit 2; }
	bad=$(((0x$off + 4194304) / 512)) n=163840 s=$(blockdev --getsz "$A")
	echo 1 >$PARAM/zfs_removal_suspend_progress
	run zpool remove $P diskA || { echo "RESULT ERROR: the removal was refused"; exit 2; }
	zpool sync $P
	status
	echo
	echo "# From now on 80 MB in the middle of the file can't be read"
	dmsetup suspend diskA
	printf '%s\n' "0 $bad linear $A 0" "$bad $n error" "$((bad + n)) $((s - bad - n)) linear $A $((bad + n))" | dmsetup load diskA
	dmsetup resume diskA
	echo
	echo "# Hold the cancel: another pool's disk stops answering, and a zpool add to that pool keeps the lock the cancel needs"
	zpool sync other
	run dmsetup suspend diskD || { echo "RESULT ERROR: can't suspend the other disk"; exit 2; }
	echo; echo "\$ zpool add -f other /root/more &"
	zpool add -f other /root/more &
	wait_for 60 has_lock $! || { echo "RESULT ERROR: the zpool add doesn't hold the lock"; exit 2; }
	echo
	echo "# Let the removal copy, and wait until it has seen the errors and wants to cancel"
	echo 0 >$PARAM/zfs_removal_suspend_progress
	wait_for 300 grep 'canceling removal due to IO errors' $MSG || { echo "RESULT ERROR: no copy failed"; exit 2; }
	echo
	echo "# The power is cut now, before the cancel"
	zr phase 1
	zr trigger powercut
	sleep 60
	echo "RESULT ERROR: the power wasn't cut"
	exit 2
fi

zr phase 0
echo "# After the power cut.  diskA can be read again"
dm_disk diskA "$A" || { echo "RESULT ERROR: no device-mapper"; exit 2; }
echo
echo "# What the crash left on disk, read-only: the removal must still be in progress"
run zpool import -o readonly=on -d /dev/mapper -d "$C" $P || { echo "RESULT ERROR: no read-only import after the power cut"; exit 2; }
status
zpool status $P | grep -q "^remove: Evacuation of .* in progress" ||
    { echo "RESULT ERROR: the removal was over before the power cut, so this run shows nothing"; exit 2; }
want=$(cat /$P/sum)
[ ${#want} = 64 ] || { echo "RESULT ERROR: no checksum of the file"; exit 2; }
[ "$(sum)" = "$want" ] && echo "  The file is intact at this point: diskA still has it"
run zpool export $P
echo
echo "# Now the normal import.  The removal goes on"
run zpool import -d /dev/mapper -d "$C" $P || { echo "RESULT BUG: the removal completed without data that it had not copied (no import)"; exit 1; }
run zpool wait -t remove $P
zpool sync $P
status
echo
echo "# Read the file from the disk: export and import first"
run zpool export $P
run zpool import -d /dev/mapper -d "$C" $P
got=$(sum)
echo
echo "\$ sha256sum /$P/file"
echo "  written: $want"
echo "  now:     ${got:-(unreadable)}"
run zpool scrub -w $P
status 30
errs=$(zpool status $P | sed -n 's/^errors: //p')
canceled=$(zpool status $P | grep -c '^remove: Removal of .* canceled')
run zpool history -i $P >/dev/null
zpool history -i $P | grep 'vdev remove' | sed 's/^/  /'
zpool export $P
echo
if [ "$got" = "$want" ] && [ "$errs" = "No known data errors" ]; then
	[ "$canceled" = 1 ] && { echo "RESULT OK: the removal was canceled, and the file is intact"; exit 0; }
	echo "RESULT ERROR: the file is intact, but the removal wasn't canceled: this run shows nothing"
	exit 2
fi
echo "  ==> WRONG: disk A can be read again, but it's no longer in the pool"
echo "RESULT BUG: the removal completed without data that it had not copied"
exit 1
