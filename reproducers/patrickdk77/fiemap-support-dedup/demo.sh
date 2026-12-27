#!/bin/bash
# demo.sh -- openzfs/zfs#20429 (@patrickdk77): the shared flag with dedup=on.
#
# FIEMAP flags blocks that another file uses as well.  Three cases, each with
# a 512 KiB file (4 blocks) and default tunables:
#   1  a clone on a dataset without dedup (control)
#   2  a clone on a dataset with dedup=on
#   3  a duplicate written to the dataset with dedup=on
# The source file is mapped before the clone's txg has synced, right after it
# has, and then once a second until the flag shows (at most 120 s).
#
# Blocks of case 2 and 3 are counted in the DDT.  FIEMAP looks only at the
# DDT's ZAPs, and new entries wait in the DDT log for some txgs first.
#
# RESULT LATE: case 1 is shared at once, case 2 or 3 is not.
# RESULT OK: every case is shared right after its sync.
set -u
. /etc/demo-env 2>/dev/null
P=fmdd
T=/sys/module/zfs/parameters/zfs_txg_timeout
x() { echo "# $*"; "$@" 2>&1; }
txg() { awk 'END { print $1 }' /proc/spl/kstat/zfs/$P/txgs; }
shared() {	# FILE: is every extent of FILE shared?
	local m; m=$(filefrag -v -b512 "$1" 2>&1 | grep -E '^ +[0-9]+: ')
	[ -n "$m" ] && ! grep -qv shared <<<"$m"
}
show() {	# WHEN FILE
	filefrag -v -b512 "$2" 2>&1 | grep -E '^ +[0-9]+: ' | sed "s/^/    /"
	if shared "$2"; then S=yes; else S=no; fi
	printf '  %-28s shared: %s\n' "$1" $S
}

echo "=== FIEMAP and dedup ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null), kernel $(uname -r))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O recordsize=128k -O compression=off $P "$DEMO_DISK" &&
    x zfs create $P/plain && x zfs create -o dedup=on $P/dedup ||
    { echo "RESULT ERROR: no pool"; exit 2; }
old=$(cat $T)
declare -A NOW AFTER

wait_shared() {	# CASE FILE
	local t0=$SECONDS g0; g0=$(txg)
	while ! shared "$2"; do
		[ $((SECONDS - t0)) -lt 120 ] || { AFTER[$1]="not within 120 s, $(($(txg) - g0)) txgs"; return; }
		sleep 1
	done
	AFTER[$1]="after $((SECONDS - t0)) s, $(($(txg) - g0)) txgs"
}

for c in plain dedup; do
	echo; echo "== a clone on $P/$c"
	dd if=/dev/urandom of=/$P/$c/src bs=128k count=4 status=none
	zpool sync $P
	echo 600 > $T	# no txg of its own while the clone is pending
	clonefile -r /$P/$c/src /$P/$c/clone 0 0 524288 >/dev/null ||
	    { echo "RESULT ERROR: clonefile failed"; exit 2; }
	show "clone not synced yet" /$P/$c/src; NOW[$c-pending]=$S
	# before the sync: the sync thread sleeps for the timeout it reads after it
	echo "$old" > $T
	zpool sync $P
	show "right after the sync" /$P/$c/src; NOW[$c]=$S
	wait_shared $c /$P/$c/src
	echo "  shared ${AFTER[$c]}"
done

echo; echo "== a duplicate written to $P/dedup"
dd if=/dev/urandom of=/$P/dedup/a bs=128k count=4 status=none
zpool sync $P
dd if=/$P/dedup/a of=/$P/dedup/b bs=128k status=none
zpool sync $P
show "right after the sync" /$P/dedup/a; NOW[dup]=$S
wait_shared dup /$P/dedup/a
echo "  shared ${AFTER[dup]}"

echo; echo "== summary"
echo "  case                          before the sync   after it   shared"
printf '  %-29s %-17s %-10s %s\n' "clone, no dedup" "${NOW[plain-pending]}" "${NOW[plain]}" "${AFTER[plain]}" \
    "clone, dedup=on" "${NOW[dedup-pending]}" "${NOW[dedup]}" "${AFTER[dedup]}" \
    "duplicate, dedup=on" "-" "${NOW[dup]}" "${AFTER[dup]}"
echo
x zpool status -v $P
x zpool export $P
if [ "${NOW[plain]}" != yes ]; then
	echo "RESULT ERROR: the clone without dedup isn't shared either"; exit 2
elif [ "${NOW[dedup]}" = yes ] && [ "${NOW[dup]}" = yes ]; then
	echo "RESULT OK: clones and duplicates are shared right after their sync"
else
	echo "RESULT LATE: with dedup=on the clone is shared ${AFTER[dedup]}; the duplicate ${AFTER[dup]}"
fi
