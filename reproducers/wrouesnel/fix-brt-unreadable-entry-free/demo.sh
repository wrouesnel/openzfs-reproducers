#!/bin/bash
# demo.sh -- deleting a clone frees blocks that other files still use, if one
# block of the block cloning table (BRT) is damaged.
#
# The BRT counts how many more files share a block.  "original" has two clones,
# "copy1" and "copy2", so every block has a count of 2.  With the pool exported,
# all copies of one block of the BRT are overwritten on the disk.  Then
#   1. copy1 is deleted.  Two files still use every block, so none may be freed.
#   2. other files are written until the pool is full, a few times
#   3. original and copy2 are read again
#   4. only if they are intact: the other operations that need the table
#      (clone, delete everything), and another export and import
#
# Release build.  zdb shows where the table is, and checks the pool.
#
# Builds: repro  openzfs/zfs master plus the tests -> "RESULT BUG: files that were not touched are damaged ..."
#         fixed  the fix branch                    -> "RESULT OK: the files that were not deleted are intact ..."
# Run as root:  /demo/demo.sh     about a minute.
set -u
PATH=$PATH:/demo/bin:/usr/sbin:/sbin
P=tank M=/run/tank W=/run/work NB=512
read -r D _ <<<"$DEMO_DISKS"

run() { echo "# $*"; "$@"; }
must() { run "$@" || die "'$*' failed"; }
step() { echo; echo "== $*"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
sum() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
psync() { for _ in $(seq "${1:-1}"); do zpool sync $P && zfs set demo:sync=$RANDOM $P || die "sync failed"; done; }
get() { zpool get -Hpo value "$1" $P; }

show() {	# FILE...: compare with the checksum it had
	local f s
	printf '   %-10s %-18s %s\n' file "sha256 (start)" now
	for f in "$@"; do
		s=$(sum $M/$f)
		if [ "$s" = "$want" ]; then
			printf '   %-10s %-18s %s  intact\n' "$f" "$want" "$s"
		else
			printf '   %-10s %-18s %s  <-- DAMAGED\n' "$f" "$want" "${s:-(read error)}"
			damaged="$damaged $f"
		fi
	done
}
zdbview() {
	zdb -b $P >$W/zdb 2>&1; local rc=$?
	claims=$(grep -c 'block claim error' $W/zdb)
	echo "# zdb -b $P   (exit status $rc)"
	if [ $rc -ge 128 ]; then
		echo "   zdb itself stops at the entry it can't read:"
		grep -m2 -aE 'ASSERT|VERIFY|failed' $W/zdb | cut -c1-110 | sed 's/^/      /'
	else
		echo "   blocks that a file uses, but that are marked free: $claims"
	fi
	grep -m2 'block claim error' $W/zdb | cut -c1-110 | sed 's/^/      /'
	grep -E '^BRT entries' $W/zdb | sed 's/^/   /'
	grep -m1 -E 'No leaks|block traversal size' $W/zdb | sed 's/^[[:space:]]*/   /'
}

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
mkdir -p $W
zpool destroy -f $P 2>/dev/null
damaged=

step "a file of $NB blocks and two clones of it"
must zpool create -f -O mountpoint=$M -O recordsize=32k -O compression=off $P "$D"
must dd if=/dev/urandom of=$M/original bs=32k count=$NB status=none
psync
must cp --reflink=always $M/original $M/copy1; psync
must cp --reflink=always $M/original $M/copy2; psync
want=$(sum $M/original)
run zpool get bcloneused,bclonesaved,leaked $P

step "find one block of the table, and overwrite all of its copies on the disk"
v=$(zdb -dddd $P 1 | awk '/com.fudosecurity:brt:vdev:0 /{print $NF; exit}')
obj=
for i in 1 2 3 4 5 6 7 8; do
	for o in $((v - i)) $((v + i)); do
		zdb -dddd $P $o 2>/dev/null | grep -q "ZAP entries: $NB\$" && { obj=$o; break 2; }
	done
done
[ -n "$obj" ] || die "the table's object was not found"
zdb -dddddd $P $obj >$W/obj 2>&1
row=$(awk '$2 == "L0" && $1 != "0"' $W/obj | head -n 1)
dvas=$(grep -oE ' [0-9a-f]+:[0-9a-f]+:[0-9a-f]+' <<<"$row")
echo "the table is object $obj of the pool's metadata; one of its $(grep -c ' L0 ' $W/obj) blocks:"
echo "   $(echo $row | cut -c1-120)"
must zpool export $P
for d in $dvas; do
	IFS=: read -r _ off size <<<"$d"
	# 4 MiB: the labels and boot block at the start of the disk
	must dd if=/dev/urandom of="$D" bs=512 seek=$(((0x$off + 0x400000) / 512)) \
	    count=$((0x$size / 512)) conv=notrunc,fsync status=none
done
must zpool import -d /dev $P
psync 3
show original copy2

freednow() { awk '$1 == "decref_free_data_now" { print $3 }' /proc/spl/kstat/zfs/brtstats; }
step "1. delete copy1: original and copy2 still use every block"
n0=$(freednow)
must rm $M/copy1
psync 2
freed=$(($(freednow) - n0))
echo "-> blocks freed by that, of $NB (decref_free_data_now in the brtstats kstat): $freed"
run zpool get bcloneused,bclonesaved,leaked $P
run zpool status -v $P
zdbview

step "2. ordinary use: files are written and deleted until all free space was used"
for i in 1 2 3; do
	dd if=/dev/urandom of=$M/other bs=1M status=none 2>/dev/null
	psync; echo "-> wrote $(du -m $M/other | cut -f1) MiB, and deleted it"
	rm $M/other; psync 2
done

step "3. original and copy2 were not touched"
must zpool export $P
must zpool import -d /dev $P
show original copy2
run zpool status -v $P

if [ -n "$damaged" ]; then
	echo
	echo "RESULT BUG: files that were not touched are damaged:$damaged; deleting copy1 freed $freed blocks they use"
	exit 1
fi
[ "$claims" = 0 ] && [ "$freed" = 0 ] || { echo; echo "RESULT ERROR: files intact, but $freed blocks in use were freed (zdb: $claims)"; exit 2; }

step "4. the pool stays usable: clone, delete everything, export and import"
psync 3
run cp --reflink=always $M/original $M/copy3 && echo "-> cloned"
must cp $M/original $M/copy4
psync 2
show copy2 copy4
must rm -f $M/original $M/copy2 $M/copy3 $M/copy4
psync 3
must zpool export $P
must zpool import -d /dev $P
run zpool get allocated,leaked $P
zdbview
leaked=$(get leaked)
echo "   (leaked counts every reference that was leaked, so a block that three files shared counts three times)"
echo
dmesg | grep -i 'block cloning table' | tail -n 1
must zpool export $P
if [ -n "$damaged" ] || [ "$claims" != 0 ]; then
	echo "RESULT ERROR: damaged:$damaged, blocks free but in use: $claims"
	exit 2
fi
[ "$leaked" -gt 0 ] || { echo "RESULT ERROR: nothing leaked, so the damaged block was not used"; exit 2; }
echo "RESULT OK: the files that were not deleted are intact; $((leaked / 1024)) KiB leaked, and is reported"
