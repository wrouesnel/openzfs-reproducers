#!/bin/bash
# shift.sh -- part of demo.sh: when the source of a write can't be read for a
# moment, and the block being written isn't cached, the write loses its place
# in the source. It fails with EFAULT although the source can be read again,
# and if it's larger than 32M, it first writes data from the wrong place.
#
# recordsize 128K. Two files of old data, 1M and 40M, not cached. One write(2)
# overwrites each. The source is mmap(2)ed; one of its pages, in the middle of
# block 4, fails once while ZFS copies it (passing_fault.c). Each line of the
# source names its own offset, so the line at offset N of the file must be
# "source offset N".
#
# Run as root: /demo/shift.sh, about 20 s. Pool demo480 on the run disk.
set -u
result() { echo "$1" >"${PART_RESULT:-/dev/null}"; echo "result of this part: $1"; }
P=demo480 D=/var/tmp/demo480 M=1048576
read -r V _ <<<"${DEMO_DISKS:-}"
PF=$(dirname "$0")/passing_fault
zpool destroy -f $P 2>/dev/null; mkdir -p $D
[ -n "${V:-}" ] || { V=$D/vdev; truncate -s 512M $V; }
die() { result "ERROR: $*"; exit 2; }
zpool create -f -o cachefile=none -O recordsize=128k -O compression=off -O atime=off $P $V ||
    die "could not create pool $P on $V"
for mb in 1 40; do
	awk -v n=$((mb * M / 32)) 'BEGIN { for (i = 0; i < n; i++) printf "%-13s %10d       \n", "old data", i * 32 }' >/$P/f$mb
	[ "$(stat -c %s /$P/f$mb)" = $((mb * M)) ] || die "test data"
done
zpool sync $P; zfs unmount $P && zfs mount $P || die "remount"

failed=0 wrong=0
for mb in 1 40; do
	echo "$((mb / 40 + 1)). overwrite ${mb}M of old data; a source page fails once during the copy"
	$PF /$P/f$mb $((mb * M)) $((4 * 131072 + 16384)) || failed=$((failed + 1))
	echo "   what is in the file:"
	for off in 0 393216 524288 1048576 16777216 33554432 $((40 * M - 131072)); do
		[ $off -lt $((mb * M)) ] || continue
		printf '      at offset %8d: %s\n' $off "$(dd if=/$P/f$mb bs=32 skip=$((off / 32)) count=1 status=none | head -c 31)"
	done
	set -- $(awk '{ if ($1 == "old") o++; else if ($3 == (NR - 1) * 32) r++; else s++ } END { print r + 0, s + 0, o + 0 }' /$P/f$mb)
	echo "      right: $(($1 * 32)) bytes; from the wrong place in the source: $(($2 * 32)); old data: $(($3 * 32))"
	wrong=$((wrong + $2))
done
zpool status -v $P
zpool export $P && echo "pool $P exported"
if [ $wrong != 0 ]; then
	result "BUG: $failed of 2 writes failed with EFAULT, and data from the wrong place was written"
	exit 1
elif [ $failed != 0 ]; then
	result "BUG: $failed of 2 writes failed with EFAULT"
	exit 1
fi
result "OK: both writes succeeded and put the right data in the right place"
