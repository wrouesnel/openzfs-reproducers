#!/bin/bash
# demo.sh -- openzfs/zfs#19552, fixed by openzfs/zfs#19953 (@tigerblue77).
#
# When the pool suspends while zil_commit() fills a log block, the crashed
# ZIL leaves that log block closed and never issues it.  Once the pool
# resumes, zil_crash_clean() frees it all the same: a debug build fails the
# assertion in zil_free_lwb() (lwb_state == NEW || FLUSH_DONE) in txg_sync,
# and no txg syncs any more.
#
# The state is reached with zinject device faults and an ordinary workload,
# on a fresh pool with failmode=continue:
#  1. writes are delayed, so that txg S keeps syncing
#  2. a large truncate in another file system opens txg S+2
#  3. an fsync logs 8 overwritten 1M blocks in one log block: the first
#     records write their data in S+2, until the space reserved for that
#     reaches the file system's quota, and the next record waits for S
#  4. the delayed writes fail, the pool suspends, the wait fails and
#     crashes the ZIL while the log block is being filled
#  5. zinject -c, zpool clear, 6 txgs
# Then: do txgs sync, does the ZIL commit again, does the pool export.
set -u
P=p19953 D=/var/tmp/r19953
C=$D/zpool.cache
V=${DEMO_DISK:-$D/vdev}
st() { echo; echo "## zpool status -v $P"; timeout 20 zpool status -v $P 2>&1 | sed 's/^/   /'; echo; }
die() { echo "RESULT ERROR: $*"; exit 2; }
step() { echo; echo "=== $*"; }
run() { echo "# $*"; "$@"; }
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
klog() { dmesg | tail -n +$((kmsg0 + 1)); }
bug() {
	echo
	echo "kernel log:"
	klog | grep -E 'VERIFY|PANIC|zil_|spa_sync|txg_sync' | head -9 | sed 's/^/   /'
	echo "RESULT BUG: $*"
	exit 1
}
sync_n() {	# $1 txgs, each with a limit
	local i
	for ((i = 1; i <= $1; i++)); do
		zpool sync $P & local p=$! t=90
		while kill -0 $p 2>/dev/null; do
			klog | grep -q 'PANIC at zil.c' && bug "the crashed ZIL frees a log block it never issued: assertion in zil_free_lwb(), txg_sync is dead"
			[ $((t--)) -gt 0 ] || bug "no txg syncs after the resume"
			sleep 1
		done
		echo "txg sync $i of $1 done"
	done
}

mkdir -p $D
zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null
[ -n "${DEMO_DISK:-}" ] || truncate -s 16G $V
kmsg0=$(dmesg | wc -l)
fs=$P/fs f=/$P/fs/datafile big=/$P/other/big n=8
res=$((1048576 * $(par spa_asize_inflation)))
nl1=$(($(par zfs_dirty_data_max) / 100 * $(par zfs_per_txg_dirty_frees_percent) / 131072 + 512))

step "1. pool, a file system with a log chain, a second one with a file of $nl1 L1 blocks"
run zpool create -f -o cachefile=$C -o failmode=continue $P $V || die "could not create $P on $V"
run zfs create -o compression=off -o recordsize=512 $P/other || die "zfs create failed"
run zfs create -o compression=off -o recordsize=1m -o logbias=throughput $fs || die "zfs create failed"
for ((i = 0; i < nl1; i++)); do printf x | dd of=$big bs=1 seek=$((i * 524288)) conv=notrunc status=none; done
run dd if=/dev/urandom of=$f bs=1M count=$n conv=fsync status=none
for i in 1 2 3 4; do zpool sync $P; done
used=$(zfs get -Hpo value used $fs)
run zfs set quota=$((used + (n + 4) * res)) $fs
zpool sync $P
st

step "2. suspend the pool while a log block is being filled"
q0=$(ks dmu_tx dmu_tx_quota) i0=$(ks zil zil_itx_indirect_count) e0=$(ks zil zil_commit_error_count)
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
echo "syncing txg S=$s, open txg $((s + 2)); record $i of $n waits for S"
[ $i -ge 2 ] || die "no record was written in txg $((s + 2))"
until_ok "the pool suspends" '[ "$(zpool list -H -o health $P)" = SUSPENDED ]'
until_ok "the ZIL crashes" '[ $(ks zil zil_commit_error_count) -gt $e0 ]'
echo "pool health: $(zpool list -H -o health $P)"
st

step "3. resume the pool and sync 6 txgs"
run zinject -c all
run zpool clear $P
wait $pf; echo "the fsync during the fault: exit $? $(tr '\n' ' ' < $D/w.out)"
sync_n 6
wait $pt $ps
st

step "4. the ZIL has restarted: a sync write goes through it again"
c0=$(ks zil zil_commit_count) k0=$(ks zil zil_commit_crash_count)
run dd if=/dev/urandom of=/$P/fs/after bs=4k count=1 oflag=sync status=none || bug "a sync write fails after the resume"
echo "zil_commit_count +$(($(ks zil zil_commit_count) - c0)), zil_commit_crash_count +$(($(ks zil zil_commit_crash_count) - k0))"
[ $(ks zil zil_commit_crash_count) = $k0 ] || bug "the ZIL didn't restart"
run timeout 120 zpool export $P || bug "the pool can't be exported"
run zpool import -d $V -o cachefile=$C $P || die "import failed"
st
run zpool destroy -f $P
klog | grep -E 'VERIFY|PANIC' && bug "assertion in the kernel log"
echo
echo "RESULT OK: the crashed ZIL retired its unissued log block: txgs sync, the ZIL restarted, the pool exports"
