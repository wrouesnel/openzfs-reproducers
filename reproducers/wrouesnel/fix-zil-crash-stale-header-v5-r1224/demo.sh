#!/bin/bash
# demo.sh -- openzfs/zfs#19524 (BUGS 126), the head of openzfs/zfs#19831.
#
# When the pool suspends while the ZIL waits for a txg, zil_crash() zeroes
# the ZIL header only in memory and zil_crash_clean() later frees the
# crashed log blocks.  Nothing dirties the dataset, so the header on disk
# keeps naming a freed block: zdb -b reports a log block claim error and a
# negative leak, an import claims the block, and a destroy frees it again.
# The fix (#19831) dirties the dataset in the txg of the frees, so the
# zeroed header is written with them.
#
# Five cases, each on a fresh pool (failmode=continue) on the run disk,
# each step followed by zpool status -v:
#  A. zil_create(): the first sync write to a file system with no log chain
#  B. the same on an encrypted file system (its key mapping is needed to
#     write the zeroed header)
#  C. zil_commit(): a sync write on a file system with an established chain;
#     on a clean result, also export/import, reuse the freed space and start
#     a new chain, then zdb -b again
#  D. zil_commit(), with the log block freed in the pass that also restarts
#     the ZIL: the block depends on the newest txg there can be, S+2 while S
#     syncs, and the file system is not dirty after S
#  E. the same on an encrypted file system: its key mapping must be held
#     until the dataset has been dirtied in that pass
# D and E use only zinject device delays and errors: writes are delayed so
# that S keeps syncing, a large truncate in another file system opens S+2, and
# an fsync logs 8 overwritten 1M blocks.  The first ones write their data in
# S+2, until the reservations for that reach the quota and the next one has
# to wait for S.  Then the delayed writes fail and the pool suspends.
# This is a release build: a debug build panics in D and E, on the
# zil_free_lwb() assertion of openzfs/zfs#19552, before the header matters.
# The crash in A, B and C: zinject write EIO + probe ENXIO, a 4K write, the pool suspends;
# then zinject -c, zpool clear and 6 txgs so the crashed ZIL frees its
# blocks and restarts.
set -u
P=p126 D=/var/tmp/r126
C=$D/zpool.cache
V=${DEMO_DISK:-$D/vdev}
PASSPHRASE=password
st() { echo; echo "## zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/   /'; echo; }
die() { echo "RESULT ERROR: $*"; exit 2; }
step() { echo; echo "=== $*"; }
run() { echo "# $*"; "$@"; }
head_of() {	# the head log block (zh_log) in $1's on-disk header, or "none"
	local out
	out=$(zdb -U $C -iiiii $1 2>&1) || { echo "(zdb could not read the header)"; return; }
	echo "$out" | grep -m1 -o 'DVA\[0\]=<[0-9]*:[0-9a-f]*:[0-9a-f]*>' || echo none
}
syncs() { for _ in $(seq 1 $1); do zpool sync $P; done; }
ecount() { awk '/zil_commit_error_count/ { print $3 }' /proc/spl/kstat/zfs/zil; }

crash() {	# $1 file: inject faults, write 4K, wait for the suspend, clear
	local f=$1 pid t=30 e0
	e0=$(ecount)
	run zinject -d $V -e io -T write $P
	run zinject -d $V -e nxio -T probe $P
	echo "# dd if=/dev/urandom of=$f bs=4k count=1 conv=notrunc &"
	dd if=/dev/urandom of=$f bs=4k count=1 conv=notrunc status=none > $D/w.out 2>&1 &
	pid=$!
	until [ "$(zpool list -H -o health $P)" = SUSPENDED ] || [ $t = 0 ]; do sleep 1; t=$((t-1)); done
	echo "pool health: $(zpool list -H -o health $P)"
	st
	run zinject -c all
	run zpool clear $P
	wait $pid; echo "the write during the fault: exit $? $(tr '\n' ' ' < $D/w.out)"
	echo "zil_commit_error_count: $e0 -> $(ecount) (the ZIL crashed)"
	syncs 6
}

bad=0 clean=0 decisive=
zdb_check() {	# $1 case label: zdb -b on the imported pool
	local rc line
	echo "# zdb -U $C -b $P"
	zdb -U $C -b $P > $D/zdbb.out 2>&1; rc=$?
	grep -E 'claim error|leaked|No leaks|segment|ASSERT' $D/zdbb.out | sed 's/^/   /'
	echo "zdb -b exit $rc"
	line=$(grep -m1 -E 'claim error|leaked -|not completely overlapped' $D/zdbb.out)
	if [ -n "$line" ] || [ $rc != 0 ]; then
		bad=$((bad + 1))
		decisive="${decisive}${decisive:+; }$1: ${line:-zdb exit $rc}"
		echo "-> $1: DAMAGED: a log block the on-disk header names is free in the space maps"
		return 1
	fi
	clean=$((clean + 1))
	echo "-> $1: clean"
	return 0
}

case_create() {	# $1 label, rest: extra zfs create options (encryption)
	local label=$1; shift
	local fs=$P/fs f=/$P/fs/datafile h
	step "$label.1 pool and file system $*"
	zpool destroy -f $P 2>/dev/null
	run zpool create -f -o cachefile=$C -o failmode=continue $P $V || die "could not create $P on $V"
	if [ $# -gt 0 ]; then
		echo "# echo \$PASSPHRASE | zfs create $* $fs"
		echo $PASSPHRASE | zfs create "$@" $fs || die "zfs create failed"
	else
		run zfs create $fs || die "zfs create failed"
	fi
	echo "# write the file before sync=always, so it starts no log chain"
	run dd if=/dev/urandom of=$f bs=128k count=1 status=none
	run zfs set sync=always $fs
	syncs 1
	echo "on-disk ZIL header of $fs: $(head_of $fs)"
	st
	step "$label.2 crash zil_create(): the first sync write, the pool suspends"
	crash $f
	h=$(head_of $fs)
	case $h in
	none) echo "on-disk ZIL header after the crash: empty (no stale header)" ;;
	DVA*) echo "on-disk ZIL header after the crash: $h  <- STALE: that block was freed" ;;
	*) echo "on-disk ZIL header after the crash: $h" ;;
	esac
	st
	step "$label.3 zdb -b (every allocated block against the space maps)"
	zdb_check "$label"
	st
	run zpool destroy -f $P
}

case_commit() {
	local label=C fs=$P/fs f=/$P/fs/datafile h
	step "C.1 pool, file system with sync=always, a log chain, 3 txgs"
	zpool destroy -f $P 2>/dev/null
	run zpool create -f -o cachefile=$C -o failmode=continue $P $V || die "could not create $P on $V"
	run zfs create -o sync=always $fs || die "zfs create failed"
	run dd if=/dev/urandom of=$f bs=4k count=1 status=none
	syncs 3
	echo "on-disk ZIL header of $fs (names the chain's next log block): $(head_of $fs)"
	st
	step "C.2 crash zil_commit(): a sync write on the chain, the pool suspends"
	crash $f
	h=$(head_of $fs)
	case $h in
	none) echo "on-disk ZIL header after the crash: empty (no stale header)" ;;
	DVA*) echo "on-disk ZIL header after the crash: $h  <- STALE: that block was freed" ;;
	*) echo "on-disk ZIL header after the crash: $h" ;;
	esac
	st
	step "C.3 zdb -b"
	if zdb_check C; then
		st
		step "C.4 export and import (the header is read back), 500 small files reuse the freed space, a new chain"
		run zpool export $P || die "export failed"
		run zpool import -d $V -o cachefile=$C $P || die "import failed"
		for i in $(seq 1 500); do echo $i > /$P/fs/small.$i || die "write small.$i"; done
		echo "wrote 500 small files"
		syncs 1
		run dd if=/dev/urandom of=$f bs=4k count=1 conv=notrunc status=none
		syncs 3
		echo "on-disk ZIL header now: $(head_of $fs)"
		st
		step "C.5 zdb -b"
		zdb_check C-after-reuse
	else
		echo "(C.4/C.5 skipped: zdb already shows the damage; an import would claim the freed block)"
	fi
	st
	run zpool destroy -f $P
}

par() { cat /sys/module/zfs/parameters/$1; }
ks() { awk -v k=$2 '$1 == k { print $3 }' /proc/spl/kstat/zfs/$1; }
txgs() { cat /proc/spl/kstat/zfs/$P/txgs; }
open_txg() { txgs | awk '$1 ~ /^[0-9]+$/ { t = $1 } END { print t }'; }
sync_txg() { txgs | awk '$3 == "S" { t = $1 } END { print t + 0 }'; }
until_ok() {	# $1 what, $2 condition: up to 60 s
	local t=600
	until eval "$2"; do
		[ $((t--)) -gt 0 ] || die "timed out waiting: $1"
		sleep 0.1
	done
}

case_restart() {	# $1 label, rest: extra zfs create options (encryption)
	local label=$1; shift
	local fs=$P/fs f=/$P/fs/datafile big=/$P/other/big h
	local n=8 res nl1 used s q0 i0 e0 did pf pt ps i
	res=$((1048576 * $(par spa_asize_inflation)))
	nl1=$(($(par zfs_dirty_data_max) / 100 * $(par zfs_per_txg_dirty_frees_percent) / 131072 + 512))
	step "$label.1 pool, file system $* with a log chain, a second file system with a file of $nl1 L1 blocks"
	zpool destroy -f $P 2>/dev/null
	run zpool create -f -o cachefile=$C -o failmode=continue $P $V || die "could not create $P on $V"
	run zfs create -o compression=off -o recordsize=512 $P/other || die "zfs create failed"
	echo "# zfs create $* -o compression=off -o recordsize=1m -o logbias=throughput $fs"
	echo $PASSPHRASE | zfs create "$@" -o compression=off -o recordsize=1m -o logbias=throughput $fs || die "zfs create failed"
	for ((i = 0; i < nl1; i++)); do printf x | dd of=$big bs=1 seek=$((i * 524288)) conv=notrunc status=none; done
	run dd if=/dev/urandom of=$f bs=1M count=$n status=none
	run dd if=/dev/null of=$f conv=notrunc,fsync status=none
	syncs 4
	used=$(zfs get -Hpo value used $fs)
	run zfs set quota=$((used + (n + 4) * res)) $fs
	syncs 1
	echo "on-disk ZIL header of $fs (names the chain's next log block): $(head_of $fs)"
	st
	step "$label.2 crash zil_commit() while its log block depends on txg S+2"
	q0=$(ks dmu_tx dmu_tx_quota) i0=$(ks zil zil_itx_indirect_count) e0=$(ecount)
	run dd if=/dev/urandom of=$f bs=1M count=$n conv=notrunc status=none
	echo "# zinject -d $V -D 10000:256 -T write $P"
	did=$(zinject -q -d $V -D 10000:256 -T write $P) || die "zinject failed"
	echo "# zpool sync $P &"
	zpool sync $P & ps=$!
	until_ok "a txg syncs" '[ $(sync_txg) -gt 0 ]'
	s=$(sync_txg)
	echo "# truncate -s 0 $big &"
	truncate -s 0 $big & pt=$!
	until_ok "txg S+2 opens" '[ $(open_txg) = $((s + 2)) ]'
	echo "# dd if=/dev/null of=$f conv=notrunc,fsync &"
	dd if=/dev/null of=$f conv=notrunc,fsync status=none > $D/w.out 2>&1 & pf=$!
	until_ok "a record waits" '[ $(ks dmu_tx dmu_tx_quota) -gt $q0 ]'
	run zinject -d $V -e io -T write $P
	run zinject -d $V -e nxio -T probe $P
	run zinject -c $did
	[ "$(sync_txg)/$(open_txg)" = "$s/$((s + 2))" ] || die "txg $s finished too soon"
	i=$(($(ks zil zil_itx_indirect_count) - i0))
	echo "syncing txg S=$s, open txg $((s + 2)); record $i of $n waits for S, the ones before it write in $((s + 2))"
	[ $i -ge 2 ] || die "no record was written in txg $((s + 2))"
	until_ok "the pool suspends" '[ "$(zpool list -H -o health $P)" = SUSPENDED ]'
	until_ok "the ZIL crashes" '[ $(ecount) -gt $e0 ]'
	echo "pool health: $(zpool list -H -o health $P)"
	st
	run zinject -c all
	run zpool clear $P
	wait $pf; echo "the fsync during the fault: exit $? $(tr '\n' ' ' < $D/w.out)"
	wait $pt $ps
	echo "zil_commit_error_count: $e0 -> $(ecount) (the ZIL crashed; it restarts once txg $((s + 3)) has synced)"
	syncs 6
	echo "$fs last written in txg: $(zdb -U $C -dddd $fs 0 2>/dev/null | grep -o 'rootbp.*' | grep -o 'birth=[^ ]*' | head -1) (the frees of the restart pass are in $((s + 4)))"
	h=$(head_of $fs)
	case $h in
	none) echo "on-disk ZIL header after the crash: empty (no stale header)" ;;
	DVA*) echo "on-disk ZIL header after the crash: $h  <- STALE: that block was freed" ;;
	*) echo "on-disk ZIL header after the crash: $h" ;;
	esac
	st
	step "$label.3 zdb -b"
	zdb_check "$label"
	st
	run zpool destroy -f $P
}

zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null; mkdir -p $D
[ -n "${DEMO_DISK:-}" ] || truncate -s 2G $V
kmsg0=$(dmesg | wc -l)

case_create A
case_create B -o encryption=on -o keyformat=passphrase
case_commit
case_restart D
case_restart E -o encryption=on -o keyformat=passphrase

echo
echo "kernel log since the demo started (zfs, panics, asserts):"
dmesg | tail -n +$((kmsg0 + 1)) | grep -iE 'zfs|panic|verify|assert' | tail -8 | sed 's/^/   /'
echo "   (end of kernel log)"
echo
echo "cases damaged: $bad, clean: $clean"
if [ $bad -gt 0 ]; then
	echo "decisive: $decisive"
	echo "RESULT BUG: after a ZIL crash the on-disk ZIL header still names a freed log block (zdb -b claim error / leak)"
elif [ $clean -ge 6 ]; then
	echo "decisive: zdb -b clean after every crash (zil_create plain and encrypted, zil_commit, after reuse, restart pass plain and encrypted)"
	echo "RESULT OK: the zeroed ZIL header reached disk with the frees: no stale header, no leak"
else
	echo "RESULT ERROR: only $clean clean zdb runs"
fi
