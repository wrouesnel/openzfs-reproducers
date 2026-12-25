#!/bin/bash
# demo.sh -- bug #447 (second bug): `zpool scrub -e -w` and
# `zpool wait -t scrub` return while an error scrub is still running.
#
# spa_activity_in_progress(ZPOOL_WAIT_SCRUB), which both commands wait on,
# looks only at the scan's state (scn_phys).  An error scrub (`zpool scrub
# -e`) keeps its state in errorscrub_phys, and dsl_errorscrub_done() never
# wakes the waiters.  A small error scrub ends inside the txg that starts it,
# before the ioctl returns, so -w looked right; one that needs more than one
# txg is still running when the commands return.
#
#   1. pool demo447w, one 200 MB file; the pool is exported and 80 MB of the
#      disk in the middle of the file's data are overwritten (real damage)
#   2. a full scrub: N data errors
#   3. zinject -D makes every read take 25 ms (a slow disk; tunables at their
#      defaults), so the error scrub needs more than one txg;
#      `zpool scrub -e -w`, then zpool status -v at once
#        repro: it returns while zpool status says "error scrub in progress"
#        fixed: it returns once the error scrub has finished
#   4. a full scrub (the error log back to N), then `zpool scrub -e` and,
#      while it runs, `zpool wait -t scrub`, then zpool status -v at once
#        repro / fixed: as in 3
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo447w on the run disk $DEMO_DISK.  Exported at the end.  About 2 min.
set -u
P=demo447w FS=demo447w/fs F=/demo447w/fs/file D=/var/tmp/demo447w DELAY=25
mkdir -p $D /etc/zfs
V=${DEMO_DISK:-}

run() { echo "\$ $*"; "$@"; }
st() {	# [label]: the pool's state after a step
	echo "--- zpool status -v $P${1:+   ($1)}"
	zpool status -v $P 2>&1 | sed 's/^/    /'
}
result() {
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
errs() {
	local n
	n=$(zpool status $P | sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	[ -z "$n" ] && zpool status $P | grep -q 'No known data errors' && n=0
	echo "${n:--1}"
}
running() { zpool status $P | grep -q 'error scrub in progress'; }
wait_end() { for i in $(seq 600); do running || break; sleep 1; done; }
tun() { cat /sys/module/zfs/parameters/zfs_$1; }

[ -n "$V" ] || die "no run disk"
zpool destroy $P 2>/dev/null

echo "=== 1. a pool with one 200 MB file, then 80 MB of its disk overwritten"
run zpool create -f -O compression=off -O recordsize=128k $P $V || die "zpool create"
run zfs create $FS
run dd if=/dev/urandom of=$F bs=1M count=200 status=none
run zpool export $P
echo "\$ dd if=/dev/urandom of=$V bs=1M seek=100 count=80 conv=notrunc   # the damage"
dd if=/dev/urandom of=$V bs=1M seek=100 count=80 conv=notrunc status=none
run zpool import -d /dev $P || die "zpool import"

echo; echo "=== 2. a full scrub finds the damage"
run zpool scrub -w $P
st "after the full scrub"
N=$(errs)
echo ">>> the error log holds $N blocks"
[ "$N" -gt 50 ] || die "the damage gave only $N errors"

echo; echo "=== 3. zpool scrub -e -w, every read taking ${DELAY} ms (tunables at their defaults:" \
    "zfs_scrub_error_blocks_per_txg=$(tun scrub_error_blocks_per_txg) zfs_txg_timeout=$(tun txg_timeout))"
run zinject -d $V -D $DELAY:1 $P
t0=$(date +%s)
run zpool scrub -e -w $P
t1=$(date +%s)
echo ">>> zpool scrub -e -w returned after $((t1 - t0)) s"
st "right after zpool scrub -e -w returned"
w1=ok; running && w1=early
echo ">>> the error scrub is $([ $w1 = early ] && echo STILL RUNNING || echo finished)"
wait_end
st "once the error scrub has ended"

echo; echo "=== 4. a full scrub, then zpool scrub -e and, while it runs, zpool wait -t scrub"
run zinject -c all
run zpool scrub -w $P
st "after the full scrub"
run zinject -d $V -D $DELAY:1 $P
run zpool scrub -e $P
running || die "the error scrub ended before zpool wait could start"
st "the error scrub is running"
t0=$(date +%s)
run zpool wait -t scrub $P
t1=$(date +%s)
echo ">>> zpool wait -t scrub returned after $((t1 - t0)) s"
st "right after zpool wait -t scrub returned"
w2=ok; running && w2=early
echo ">>> the error scrub is $([ $w2 = early ] && echo STILL RUNNING || echo finished)"
wait_end
run zinject -c all
st "once the error scrub has ended"

run zpool export $P
echo
if [ $w1 = ok ] && [ $w2 = ok ]; then
	result "RESULT OK: zpool scrub -e -w and zpool wait -t scrub returned only after the error scrub had finished"
elif [ $w1 = early ] && [ $w2 = early ]; then
	result "RESULT BUG: zpool scrub -e -w and zpool wait -t scrub both returned while the error scrub was still running"
else
	result "RESULT BUG: one of them returned early (scrub -e -w: $w1, wait -t scrub: $w2)"
fi
