#!/bin/bash
# demo.sh -- bug #496: clearing one dataset's error log entries also clears
# the entries of the same name of another dataset, whose blocks are still
# damaged.
#
# With head_errlog an error log entry is named object:level:blkid:birth in a
# log per dataset.  Files written in the same txg in two datasets get the
# same object numbers and births, so the same names.  When `zpool status -v`
# finds that a dataset no longer holds an entry's block (its file was
# rewritten), it removes the entry, and the removal took the name out of
# every dataset's log.
#
#   1. pool demo496, datasets a and b, a file of 8 blocks in each, both
#      written in one txg (the same object number and births); every block overwritten on the disk; a scrub logs
#      16 errors
#   2. a's file is rewritten (new blocks): a's 8 entries are stale
#   3. `zpool status -v`, twice, a txg after each
#        repro: b's entries go with a's
#        fixed: b's 8 errors stay, b's file listed
#   4. every block of b's file is read: all 8 still fail (the data is damaged)
#   5. a scrub: 8 errors again
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo496 on the run disk $DEMO_DISK.  Exported at the end.  About 1 min.
set -u
P=demo496 BS=65536 NF=8
mkdir -p /etc/zfs
V=${DEMO_DISK:-}

run() { echo "\$ $*"; "$@"; }
st() {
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
damage() {	# overwrite every L0 block of FILE (in dataset DS) on the disk
	local ds=$1 f=$2 obj
	obj=$(stat -c %i $f)
	zdb -dddddd "$ds/" $obj | awk '
	    /^$/ { looking = 0 }
	    looking && $2 == "L0" { split($3, d, ":"); print "0x"d[2], "0x"d[3] }
	    /^Indirect blocks:/ { looking = 1 }' |
	while read off len; do
		dd if=/dev/urandom of=$V bs=512 seek=$(( (off + (4 << 20)) / 512 )) \
		    count=$(( len / 512 )) conv=notrunc 2>/dev/null
	done
}
births() {	# object number and the physical births of the blocks of d/f
	local d=$1 obj
	obj=$(stat -c %i /$P/$d/f)
	echo "object $obj, blocks born" $(zdb -ddddd $P/$d $obj |
	    sed -n 's/.* L0 .* B=[0-9]*\/\([0-9]*\) .*/\1/p')
}
bad_b() {	# blocks of b/f that fail to read
	local b=0 i
	for i in $(seq 0 $((NF - 1))); do
		dd if=/$P/b/f of=/dev/null bs=$BS skip=$i count=1 2>/dev/null || b=$((b + 1))
	done
	echo $b
}

[ -n "$V" ] || die "no run disk"
zpool destroy $P 2>/dev/null

echo "=== 1. datasets a and b, a file of $NF blocks in each, written in one txg, every block damaged, a scrub"
run zpool create -f -O compression=off -O recordsize=$BS $P $V || die "zpool create"
old=$(cat /sys/module/zfs/parameters/zfs_txg_timeout)
echo 600 > /sys/module/zfs/parameters/zfs_txg_timeout
for try in 1 2 3; do
	run zfs create $P/a
	run zfs create $P/b
	run zpool sync $P
	run zpool wait -t free $P
	run dd if=/dev/urandom of=/$P/a/f bs=$BS count=$NF status=none
	run dd if=/dev/urandom of=/$P/b/f bs=$BS count=$NF status=none
	run zpool sync $P
	ba=$(births a); bb=$(births b)
	echo ">>> a/f: $ba"
	echo ">>> b/f: $bb"
	[ "$ba" = "$bb" ] && break
	echo ">>> not written in one txg; again"
	run zfs destroy -r $P/a; run zfs destroy -r $P/b
done
echo $old > /sys/module/zfs/parameters/zfs_txg_timeout
[ "$ba" = "$bb" ] || die "the files of a and b were not written in one txg"
echo "\$ # overwrite every block of the files on the disk (zdb gives the DVAs)"
damage $P/a /$P/a/f; damage $P/b /$P/b/f
run zpool export $P
run zpool import -d /dev $P || die "zpool import"
run zpool scrub -w $P
st "after the scrub"
N=$(errs)
echo ">>> the error log holds $N blocks"
[ "$N" -ge $((2 * NF)) ] || die "the damage gave only $N errors"

echo; echo "=== 2. a's file is rewritten (new blocks); b's stays damaged"
run dd if=/dev/urandom of=/$P/a/f bs=$BS count=$NF conv=notrunc status=none
run zpool sync $P
echo ">>> errors: $(errs); blocks of b/f that fail to read: $(bad_b) of $NF"
# the reads log b's errors again; let that reach the disk before step 3
run zpool sync $P; run zpool sync $P

echo; echo "=== 3. zpool status -v, twice (a read-only command)"
st "first"
run zpool sync $P; run zpool sync $P
st "second"
run zpool sync $P; run zpool sync $P
left=$(errs)
listed=$(zpool status -v $P | grep -c "/$P/b/f$")
st "after both"
echo ">>> the error log now holds $left blocks; b/f listed: $listed"

echo; echo "=== 4. is b's data still damaged?  Read every block of b/f"
bad=$(bad_b)
echo ">>> $bad of $NF blocks of b/f fail to read"

echo; echo "=== 5. a scrub again"
run zpool scrub -w $P
st "after the second scrub"
N2=$(errs)
echo ">>> the scrub finds $N2 blocks"

run zpool export $P
echo
if [ "$left" -ge $NF ] && [ "$listed" -ge 1 ]; then
	result "RESULT OK: zpool status -v dropped a's $NF stale errors and kept b's $left, b/f listed ($bad of $NF blocks of b/f still fail to read, the next scrub finds $N2)"
elif [ "$left" -lt $NF ]; then
	result "RESULT BUG: zpool status -v dropped b's errors with a's: $left of $NF left, although $bad of $NF blocks of b/f still fail to read and the next scrub finds $N2"
else
	die "unexpected: $left left, $listed listed, $bad bad, scrub $N2"
fi
