#!/bin/bash
# demo.sh -- bug #487: a read-only `zpool status -v` drops the error log
# entries of damaged blocks that only an older snapshot still holds.
#
# With head_errlog, `zpool status -v` resolves each error log entry in
# check_filesystem(): the head dataset if it still holds the block, then its
# snapshots, newest first, and it drops the entry when it finds the block in
# none of them.  For a block rewritten in the live dataset, only snapshots
# taken before the rewrite can hold the old block; the walk stops at the first
# snapshot taken after the rewrite instead of skipping it.
#
#   1. pool demo487, 20 files of one block each, snapshot @old; every block of
#      the files is overwritten on the disk; a scrub logs 20 errors
#   2. the files are rewritten (new blocks) and snapshot @new is taken
#   3. `zpool status -v`, twice, a txg after each
#        repro: the error log empties (the entries are dropped)
#        fixed: the 20 errors stay, listed in @old
#   4. every file of @old is read: all 20 still fail (the data is damaged)
#   5. a scrub: 20 errors again
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo487 on the run disk $DEMO_DISK.  Exported at the end.  About 1 min.
set -u
P=demo487 FS=demo487/fs M=/demo487/fs BS=65536 NF=20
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
damage() {	# overwrite every L0 block of FILE on the disk
	local f=$1 obj
	obj=$(stat -c %i $f)
	zdb -dddddd "$FS/" $obj | awk '
	    /^$/ { looking = 0 }
	    looking && $2 == "L0" { split($3, d, ":"); print "0x"d[2], "0x"d[3] }
	    /^Indirect blocks:/ { looking = 1 }' |
	while read off len; do
		dd if=/dev/urandom of=$V bs=512 seek=$(( (off + (4 << 20)) / 512 )) \
		    count=$(( len / 512 )) conv=notrunc 2>/dev/null
	done
}
bad_old() {
	local b=0 i
	for i in $(seq $NF); do cat $M/.zfs/snapshot/old/f$i > /dev/null 2>&1 || b=$((b + 1)); done
	echo $b
}

[ -n "$V" ] || die "no run disk"
zpool destroy $P 2>/dev/null

echo "=== 1. $NF one-block files, snapshot @old, every block damaged on the disk, a scrub"
run zpool create -f -O compression=off -O recordsize=$BS $P $V || die "zpool create"
run zfs create $FS
echo "\$ for i in \$(seq $NF); do dd if=/dev/urandom of=$M/f\$i bs=$BS count=1; done"
for i in $(seq $NF); do dd if=/dev/urandom of=$M/f$i bs=$BS count=1 status=none; done
run zpool sync $P
run zfs snapshot $FS@old
echo "\$ # overwrite every block of the files on the disk (zdb gives the DVAs)"
for i in $(seq $NF); do damage $M/f$i; done
run zpool export $P
run zpool import -d /dev $P || die "zpool import"
run zpool scrub -w $P
st "after the scrub"
N=$(errs)
echo ">>> the error log holds $N blocks"
[ "$N" -ge $NF ] || die "the damage gave only $N errors"

echo; echo "=== 2. the files are rewritten (new blocks), then snapshot @new"
echo "\$ for i in \$(seq $NF); do dd if=/dev/urandom of=$M/f\$i bs=$BS count=1 conv=notrunc; done"
for i in $(seq $NF); do dd if=/dev/urandom of=$M/f$i bs=$BS count=1 conv=notrunc status=none; done
run zpool sync $P
run zfs snapshot $FS@new
run zpool sync $P
echo ">>> errors: $(errs); files of @old that fail to read: $(bad_old) of $NF"

echo; echo "=== 3. zpool status -v, twice (a read-only command)"
st "first"
run zpool sync $P; run zpool sync $P
st "second"
run zpool sync $P; run zpool sync $P
left=$(errs)
# @old's files: "demo487/fs@old:/fN", or the path under .zfs/snapshot/old
# once the snapshot is mounted
listed=$(zpool status -v $P | grep -c -E "$FS@old:|\.zfs/snapshot/old/")
st "after both"
echo ">>> the error log now holds $left blocks; $listed files of @old listed"

echo; echo "=== 4. is the data still damaged?  Read every file of @old"
bad=$(bad_old)
echo ">>> $bad of $NF files of @old fail to read"

echo; echo "=== 5. a scrub again"
run zpool scrub -w $P
st "after the second scrub"
N2=$(errs)
echo ">>> the scrub finds $N2 blocks"

run zpool export $P
echo
if [ "$left" = "$N" ] && [ "$listed" -ge $NF ]; then
	result "RESULT OK: zpool status -v kept all $N errors and listed @old's files ($bad of $NF still fail to read, the next scrub finds $N2)"
elif [ "$left" -lt "$N" ]; then
	result "RESULT BUG: zpool status -v dropped the error log from $N to $left errors, although $bad of $NF files of @old still fail to read and the next scrub finds $N2"
else
	die "unexpected: $left of $N left, $listed listed, $bad bad, scrub $N2"
fi
