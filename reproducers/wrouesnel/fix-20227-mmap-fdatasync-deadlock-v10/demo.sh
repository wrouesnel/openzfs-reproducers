#!/bin/bash
# demo.sh -- openzfs/zfs#20227 and PR openzfs/zfs#20258, three cases
#
# The same script is in three images:
#   repro-...-deadlock-v10           master: cases 1 and 2 are fine, case 3
#                                    deadlocks
#   repro-...-previous-head          the PR's previous head c761b4b482, which
#                                    fixed the deadlock: case 1 stalls, and
#                                    before Linux 6.18 case 2 loses data
#   fixed-...-deadlock-v10           the PR now: all three cases are fine
#
# Case 1, the flusher (found by @tigerblue77 in the review of the PR): 400
# files of 64 KiB on a sync=always dataset are dirtied through shared
# mappings and nothing syncs them. The kernel's flusher runs every 5 s and
# should write them all in one run. If zpl_writepages() hands its page budget
# back near LONG_MAX, the flusher's count of pages to write overflows to a
# negative number and it stops after one or two files per run.
#
# Case 2, one page that can't be written: one record of a mapped 1 MiB file
# becomes unreadable (zinject), so writing back a page in it fails. The file
# is overwritten through the mapping and the dataset unmounted. The pages in
# the other seven records have to be on disk afterwards.
#
# Case 3, the deadlock (#20227, @shreeve): an unprivileged user (uid 1000)
# runs four threads on a one-page file mapped MAP_SHARED: S stores into the
# page, C calls fdatasync(), F syncs too, P pwrite()s the page. P holds the
# range lock and an assigned tx in zfs_write() and waits for the page lock;
# F waits for the page's writeback with the page locked; C's zil_commit(),
# which ends that writeback, waits for the range lock. The tx keeps the txg
# from quiescing, so every writer on the pool hangs. Three runs of 30 s:
#   F = fdatasync()       deadlocks on Linux 6.18+
#   F = sync_file_range() with all three flags, Linux 5.2+
#   F = syncfs()          every kernel
#
# RESULT BUG names what went wrong in cases 1 and 2; case 3 only runs if both
# were fine. A deadlock leaves the pool wedged; the runtime powers the VM off.
set -u
. /etc/demo-env 2>/dev/null
P=mmrepro SECS=30 NFILES=400 LIMIT=60 bug=
VM=/proc/sys/vm
x() { echo "# $*"; "$@"; }
txgs() { echo "# /proc/spl/kstat/zfs/$P/txgs (tail)"; tail -n 4 /proc/spl/kstat/zfs/$P/txgs | sed 's/^/    /'; }
dirty() { awk '$1 == "Dirty:" { print $2 " " $3 }' /proc/meminfo; }
# files with all their blocks allocated: only a file whose pages were written
# out has any, once that txg has synced (stat reads this, it writes nothing)
written() { find /run/$P/always -name 'f*' -printf '%b\n' | awk '$1 >= 128 { n++ } END { print n + 0 }'; }

echo "=== openzfs/zfs PR 20258: flusher and deadlock ($DEMO_BUILD build)"
echo "    kernel $(uname -r)"
echo "    build  $(head -n 1 /zfs/build.txt 2>/dev/null)"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O mountpoint=/run/$P -O recordsize=128K \
    -O compression=lz4 -O atime=off -O xattr=sa $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
echo 1 >/proc/sys/kernel/sysrq 2>/dev/null

# ---- case 1 ---------------------------------------------------------------
echo; echo "=============== case 1: the flusher, sync=always, $NFILES files ==============="
x zfs create -o sync=always -o compression=off $P/always ||
    { echo "RESULT ERROR: zfs create failed"; exit 2; }
expire=$(cat $VM/dirty_expire_centisecs) every=$(cat $VM/dirty_writeback_centisecs)
echo "# pages expire after 1 s, the flusher runs every 5 s"
echo 100 >$VM/dirty_expire_centisecs
echo 500 >$VM/dirty_writeback_centisecs
T=/sys/kernel/tracing
mount -t tracefs tracefs $T 2>/dev/null
echo 1 2>/dev/null >$T/events/writeback/writeback_written/enable
x /demo/mmap_dirty /run/$P/always/f $NFILES 65536 ||
    { echo "RESULT ERROR: mmap_dirty failed"; exit 2; }
echo "# all dirty now; nothing syncs them, only the flusher can write them out"
t=0
while :; do
	n=$(written)
	if [ $((t % 5)) = 0 ] || [ "$n" -ge $NFILES ]; then
		echo "    ${t}s: $n of $NFILES files written out, Dirty $(dirty)"
	fi
	if [ "$n" -ge $NFILES ] || [ $t -ge $LIMIT ]; then break; fi
	sleep 1; t=$((t + 1))
done
echo 0 2>/dev/null >$T/events/writeback/writeback_written/enable
if grep -q 'bdi zfs' $T/trace 2>/dev/null; then
	echo "# the flusher's count of pages left, after its last work items (writeback:writeback_written)"
	grep 'bdi zfs' $T/trace | tail -n 3 | sed 's/.*writeback_written:/   /; s/ range_cyclic.*reason/ reason/; s/ cgroup.*//'
fi
echo $expire >$VM/dirty_expire_centisecs
echo $every >$VM/dirty_writeback_centisecs
if [ "$n" -lt $NFILES ]; then
	bug="flusher stalled: $n of $NFILES files written out after $t s on sync=always"
	echo "case 1 WRONG: $bug"
else
	flushed="$NFILES files written out in $t s"
	echo "case 1 ok: $flushed"
fi

# ---- case 2 ---------------------------------------------------------------
echo; echo "=============== case 2: one page that can't be written, sync=always ==============="
x zfs create -o sync=always -o compression=off -o recordsize=128k -o primarycache=metadata $P/bad ||
    { echo "RESULT ERROR: zfs create failed"; exit 2; }
f=/run/$P/bad/file
echo "# $f: 1 MiB of 'o' in 8 records"
head -c 1048576 /dev/zero | tr '\0' o >$f
zpool sync $P
b=$(printf '%x:%x:0:2' "$(zfs get -Hp -o value objsetid $P/bad)" "$(stat -c %i $f)")
echo "# record 2 becomes unreadable, then every page is overwritten with 'n' through the mapping"
x /demo/mmap_overwrite $f n "zinject -b $b -e io $P" ||
    { echo "RESULT ERROR: mmap_overwrite failed"; exit 2; }
x zfs unmount $P/bad; echo "    zfs unmount returned $?"
zinject -c all >/dev/null
echo "# injection cleared; export and import, to read from disk"
zpool export $P && zpool import -d "${DEMO_DISK%/*}" -N $P && zfs mount $P 2>/dev/null; zfs mount $P/bad ||
    { echo "RESULT ERROR: import failed"; exit 2; }
good=0
for r in 0 1 2 3 4 5 6 7; do
	k=$(dd if=$f bs=128k skip=$r count=1 2>/dev/null | tr -cd n | wc -c)
	k=$((k / 4096)); echo "    record $r: $k of 32 pages have the new data$([ $r = 2 ] && echo ' (the unreadable one: old data expected)')"
	[ $r = 2 ] || good=$((good + k))
done
if [ $good -lt 224 ]; then
	lost="unmount lost $((224 - good)) of 224 healthy pages after one that can't be written"
	echo "case 2 WRONG: $lost"
	bug="${bug:+$bug; }$lost"
else
	echo "case 2 ok: all 224 healthy pages have the new data"
fi
echo "# scrub: the injected read error leaves the pool's error log"
zpool scrub -w $P; zpool scrub -w $P
if [ -n "$bug" ]; then
	x zpool status -v $P
	echo "RESULT BUG: $bug"
	exit 1
fi

# ---- case 3 ---------------------------------------------------------------
mkdir -p /run/$P/t && chown 1000:1000 /run/$P/t && chmod 755 /run/$P /run/$P/t
run() {	# LABEL HELPER-FLAGS
	local label=$1 flags=$2 log=/run/mfp-$1.log pid t last= same=0 now k sp
	echo; echo "=============== case 3: the deadlock, F = $label, $SECS s ==============="
	echo "# as uid 1000: /demo/mfp -u 1000 $flags /run/$P/t/file $SECS"
	/demo/mfp -u 1000 $flags /run/$P/t/file $SECS >$log 2>&1 &
	pid=$!
	t=0
	while kill -0 $pid 2>/dev/null; do
		sleep 1; t=$((t + 1))
		now=$(tail -n 1 $log | sed -n 's/.* C=/C=/p')
		if [ -n "$now" ] && [ "$now" = "$last" ]; then same=$((same + 1)); else same=0; fi
		last=$now
		[ $((t % 10)) = 0 ] && echo "    ${t}s: $(tail -n 1 $log)"
		if [ $same -ge 15 ] || [ $t -ge $((SECS + 45)) ]; then
			echo "# no progress: C/F/P counters unchanged for $same s ($(tail -n 1 $log))"
			echo "# kernel stacks of the workload's threads:"
			for k in /proc/$pid/task/*; do
				echo "  -- tid ${k##*/} state $(awk '{print $3}' $k/stat)"
				sed 's/^/     /' $k/stack 2>/dev/null
			done
			txgs
			echo "# zpool sync $P (give it 20 s):"
			( zpool sync $P; echo "    zpool sync returned $?" ) &
			sp=$!
			sleep 20
			kill -0 $sp 2>/dev/null && echo "    zpool sync $P is still blocked after 20 s"
			txgs
			echo "RESULT BUG: deadlock in the $label run (pwrite, mapped stores and syncs on one file); the pool's txgs are stuck"
			exit 1
		fi
	done
	wait $pid; rc=$?
	echo "    end: $(tail -n 1 $log) (exit $rc)"
	[ $rc = 0 ] || { cat $log; echo "RESULT ERROR: helper failed (exit $rc)"; exit 2; }
	x zpool sync $P || { echo "RESULT ERROR: zpool sync failed"; exit 2; }
}

run fdatasync ''
run sync_file_range -r
run syncfs -s
echo
txgs
x zpool status -v $P
x zpool export $P
echo "RESULT OK: $flushed by the flusher on sync=always, no healthy page lost at unmount, and no deadlock in three runs (fdatasync, sync_file_range, syncfs)"
