#!/bin/bash
# lost-log.sh -- part of demo.sh: when the source of a write can't be read for a
# moment, the part that was copied before that isn't logged. write(2) and
# fsync(2) succeed, and a crash loses it.
#
# recordsize 128K. Each file holds 1M (8 blocks) of old data, on disk. One
# write(2) of 1M overwrites it. The source is mmap(2)ed; one of its pages, the
# first of block 4, fails once while ZFS copies it (passing_fault.c).
#   file "fsync":  write(2), then fsync(2)
#   file "osync":  write(2) to the file opened with O_SYNC
# Then the machine crashes before the txg syncs: a copy of the disk is
# imported, which replays the ZIL.
#   bug: blocks 0-3, copied before the page failed, hold the old data again
#
# Run as root: /demo/lost-log.sh, about 15 s. Pool demo480 on the first run
# disk; the second holds the copy.
set -u
result() { echo "$1" >"${PART_RESULT:-/dev/null}"; echo "result of this part: $1"; }
P=demo480 D=/var/tmp/demo480 Z=/sys/module/zfs/parameters M=1048576
read -r V V2 _ <<<"${DEMO_DISKS:-}"
PF=$(dirname "$0")/passing_fault
zpool destroy -f $P 2>/dev/null; mkdir -p $D
[ -n "${V2:-}" ] || { V=$D/vdev V2=$D/copy; truncate -s 512M $V; }
old_tt=$(cat $Z/zfs_txg_timeout); echo 600 >$Z/zfs_txg_timeout
die() { result "ERROR: $*"; echo "$old_tt" >$Z/zfs_txg_timeout; exit 2; }
opentxg() { awk '$3 == "O" { t = $1 } END { print t }' /proc/spl/kstat/zfs/$P/txgs; }
lines() { awk -v w="$1" -v n=$((M / 32)) 'BEGIN { for (i = 0; i < n; i++) printf "%-13s %10d       \n", w, i * 32 }'; }
zpool create -f -o cachefile=none -O recordsize=128k -O compression=off -O atime=off $P $V ||
    die "could not create pool $P on $V"
lines "old data" >$D/old; lines "source offset" >$D/new
[ "$(stat -c %s $D/new)" = $M ] || die "test data"
for f in fsync osync; do cat $D/old >/$P/$f; done
sync /$P/fsync /$P/osync; zpool sync $P
t1=$(opentxg)

lost=0
show() {	# FILE: the first line of each block, and how much is wrong
	local b
	for b in 0 1 2 3 4 5 6 7; do
		printf '      block %d starts with: %s\n' $b "$(dd if=/$P/$1 bs=128K skip=$b count=1 status=none | head -c 31)"
	done
	w=$(cmp -l /$P/$1 $D/new | awk '{ s[int(($1 - 1) / 32)] = 1 } END { print length(s) * 32 }')
	echo "      $w of $M bytes aren't the new data"
}
echo "1. overwrite two files of old data, 1M each; a source page fails once during the copy"
echo "   file fsync:"; $PF /$P/fsync $M $((4 * 131072)) || die "the write or fsync failed"
echo "   file osync (O_SYNC):"; $PF -s /$P/osync $M $((4 * 131072)) || die "the write failed"
for f in fsync osync; do cmp /$P/$f $D/new || die "$f is wrong at once"; done
echo "2. both files read back right now"
[ "$(opentxg)" = "$t1" ] || die "the txg changed"
echo "3. crash before txg $t1 syncs, then import and replay the ZIL"
dd if=$V of=$V2 bs=1M status=none || die "copy"
[ "$(opentxg)" = "$t1" ] || die "the txg changed"
zpool export $P && zpool import -f -o cachefile=none -d $V2 $P || die "import of the copy"
for f in fsync osync; do echo "   file $f:"; show $f; lost=$((lost + w)); done
zpool status -v $P
echo "$old_tt" >$Z/zfs_txg_timeout; zpool export $P && echo "pool $P exported (on $V2)"
if [ $lost != 0 ]; then
	result "BUG: write(2) and fsync(2) succeeded, but the crash lost part of the data"
	exit 1
fi
result "OK: everything that was written and fsynced is there after the crash"
