#!/bin/bash
# demo.sh -- bug #447: `zpool scrub -e` that needs more than one txg checks
# only part of the error log, and the blocks it never checked drop out of
# `zpool status -v` although they are still damaged.
#
# An error scrub reads the blocks listed in the error log.  It stops each txg
# at zfs_scrub_error_blocks_per_txg (default 4096) blocks, or when the txg has
# run out of time (zfs_scrub_min_time_ms with a txg waiting, or
# zfs_txg_timeout).  With head_errlog (the default), dsl_errorscrub_sync()
# walks the error log per dataset; at either limit only the inner loop over
# the dataset's entries stops, the outer cursor moves on past the dataset, and
# the next txg finds the end of the log and finishes the error scrub.  When an
# error scrub finishes, the error log is replaced by the errors it found.
#
#   1. pool demo447, one 200 MB file (recordsize 128K, no compression); the
#      pool is exported and 80 MB of the disk in the middle of the file's data
#      are overwritten (real damage, a few hundred blocks)
#   2. a full scrub: N data errors
#   3. tunables left at their defaults; zinject -D makes every read take 25 ms
#      (a slow disk), so the error scrub needs more than one txg's time
#      budget; `zpool scrub -e`, then wait for it to end
#        repro: "scrubbed n error blocks", n < N; the error log shrinks to n
#        fixed: "scrubbed N error blocks", N errors still logged
#   4. the delay is removed; every block of the file is read: N blocks still
#      fail (the data is still damaged)
#   5. a full scrub again: N data errors (they were only hidden)
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo447 on the run disk $DEMO_DISK.  Exported at the end.  About 2 min.
set -u
P=demo447 FS=demo447/fs M=/demo447/fs D=/var/tmp/demo447 F=/demo447/fs/file
BS=131072 DELAY=25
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
errs() {	# data errors in the error log (0 for none)
	local n
	n=$(zpool status $P | sed -n 's/^errors: \([0-9][0-9]*\) data errors.*/\1/p')
	[ -z "$n" ] && zpool status $P | grep -q 'No known data errors' && n=0
	echo "${n:--1}"
}
escrubbed() { zpool status $P | sed -n 's/.*scrubbed \([0-9][0-9]*\) error blocks.*/\1/p'; }
tun() { cat /sys/module/zfs/parameters/zfs_$1; }
# bad_blocks: read the file one block at a time; print how many reads fail
bad_blocks() {
	local n b bad=0
	n=$(( $(stat -c %s $F) / BS ))
	for ((b = 0; b < n; b++)); do
		dd if=$F of=/dev/null bs=$BS skip=$b count=1 2>/dev/null || bad=$((bad + 1))
	done
	echo $bad
}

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
st "after the import"

echo; echo "=== 2. a full scrub finds the damage"
run zpool scrub -w $P
st "after the full scrub"
N=$(errs)
echo ">>> the error log holds $N blocks"
[ "$N" -gt 50 ] || die "the damage gave only $N errors"

echo; echo "=== 3. zpool scrub -e, default tunables, every read taking ${DELAY} ms"
echo "    zfs_scrub_error_blocks_per_txg=$(tun scrub_error_blocks_per_txg)" \
    "zfs_scrub_min_time_ms=$(tun scrub_min_time_ms) zfs_txg_timeout=$(tun txg_timeout)   (defaults)"
run zinject -d $V -D $DELAY:1 $P
run zpool scrub -e $P
for i in $(seq 600); do zpool status $P | grep -q 'error scrub in progress' || break; sleep 1; done
run zinject -c all
st "after the error scrub"
n=$(escrubbed); left=$(errs)
echo ">>> the error scrub checked ${n:-?} of $N blocks; the error log now holds $left blocks"

echo; echo "=== 4. is the data still damaged?  Read every block of the file"
bad=$(bad_blocks)
echo ">>> $bad blocks of $F fail to read"
st "after reading the file (the reads log their errors again)"

echo; echo "=== 5. a full scrub again"
run zpool scrub -w $P
st "after the second full scrub"
N2=$(errs)
echo ">>> the full scrub finds $N2 blocks"

run zpool export $P
echo
if [ "${n:-0}" = "$N" ] && [ "$left" = "$N" ]; then
	result "RESULT OK: zpool scrub -e checked all $N blocks of the error log and kept them ($bad blocks of the file fail to read, the second full scrub finds $N2)"
elif [ -n "$n" ] && [ "$n" -lt "$N" ] && [ "$left" -lt "$N" ]; then
	result "RESULT BUG: zpool scrub -e checked $n of $N blocks, reported finished, and zpool status -v dropped to $left errors, although $bad blocks of the file still fail to read and the next full scrub finds $N2"
else
	die "unexpected: error scrub checked ${n:-?} of $N, $left errors left, $bad bad blocks, full scrub $N2"
fi
