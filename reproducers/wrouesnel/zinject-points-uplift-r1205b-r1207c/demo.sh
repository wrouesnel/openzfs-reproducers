#!/bin/bash
# demo.sh -- zinject injection points with delay and pause actions
# (openzfs/zfs#19997): hold a raidz expansion still across an export.
#
# A test that needs a raidz expansion held at a known place has one tool on
# master, the test-only module parameter raidz_expand_max_reflow_bytes.  It
# holds the reflow once that many bytes are copied, but when the pool is
# exported the cancelled thread leaves its wait and copies one more chunk,
# so the exported pool's reflow offset is not the one the test held it at.
#
# The branch adds injection points ('zinject -n'), each with a delay or a
# pause action.  'zinject -n raidz_expand:reflow -A pause' holds the reflow
# before a copy; an export ends the pause without copying anything more,
# and the handler holds the reflow at the same place again after the
# import.  '-A pause -D MSECS' bounds a pause, so that a thread a test
# forgot (or could not reach in time) goes on by itself.
#
# 1. Both builds: hold the expansion with the module parameter, export,
#    and compare the reflow offset before and after the export.
# 2. Builds with injection points: the same with the pause handler, then
#    import and check that it is held again at the same offset.
# 3. Builds with injection points: an import held by a pause bounded by
#    -D 3000 at spa_load:vdev-metadata completes by itself, and the handler
#    stays, counting the pause that ran out.
set -u
P=zip D=/var/tmp/zip
C=$D/zpool.cache
PARAM=/sys/module/zfs/parameters/raidz_expand_max_reflow_bytes

run() { echo "\$ $*"; "$@" 2>&1 | sed 's/^/  /'; return "${PIPESTATUS[0]}"; }
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
	exit 0
}
status() { echo "--- zpool status -v $P  ($1)"; zpool status -v $P | sed '/^$/d; s/^/    /'; }
# the reflow offset in the uberblock: of the imported pool, or with
# "-e" of the exported pool
offset() {
	if [ "${1:-}" = -e ]; then zdb -e -p $D -u $P; else zdb -U $C -u $P; fi 2>/dev/null |
	    awk '/raidz_reflow/ { for (i = 1; i <= NF; i++) if (sub("^off=", "", $i)) print $i }'
}
# bytes the reflow has copied so far (zpool status -jp raidz_expand_stats)
copied() { zpool status -jp $P | tr ',{}' '\n\n\n' | sed -n 's/^ *"reflowed": *"\{0,1\}\([0-9]*\)"\{0,1\} *$/\1/p' | head -1; }
# field F (POINT, ACTION, MATCH, INJECT) of injection point handler ID
field() {
	zinject | awk -v id="$1" -v f="$2" '
	    $1 == "ID" && $3 == "POINT" { for (i = 1; i <= NF; i++) col[$i] = i; t = 1; next }
	    /^$/ { t = 0 }
	    t && $1 == id { print $col[f] }'
}
waitfor() {	# SECONDS COMMAND...: until COMMAND succeeds
	local n=$1; shift
	while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 1; n=$((n - 1)); done
	return 1
}
make_pool() {
	zpool destroy -f $P 2>/dev/null
	rm -f $D/dev-* $C
	for i in 0 1 2 3 4; do truncate -s 512M $D/dev-$i; done
	run zpool create -f -o cachefile=$C $P raidz1 $D/dev-0 $D/dev-1 $D/dev-2 $D/dev-3 ||
	    result "RESULT ERROR: zpool create failed"
	zfs set compression=off primarycache=metadata $P
	echo "\$ write 6 files of 64M to /$P"
	for i in 1 2 3 4 5 6; do dd if=/dev/urandom of=/$P/f$i bs=1M count=64 2>/dev/null; done
	zpool sync $P
}
finish_pool() {	# let the expansion complete, scrub, show the end state
	# the expansion starts a scrub when it completes; wait for both
	run zpool wait -t raidz_expand $P
	run zpool wait -t scrub $P
	status "end"
	zpool status $P | grep -q 'No known data errors' || result "RESULT ERROR: errors in pool $P after the expansion"
	run zpool destroy $P
}

# the pool's files on the run disk (ext2), not in the VM's memory
umount $D 2>/dev/null; mkdir -p $D
if [ -n "${DEMO_DISK:-}" ]; then
	mke2fs -q -F -b 4096 -N 8192 -m 0 "$DEMO_DISK" >/dev/null 2>&1 &&
	    mount -t ext4 "$DEMO_DISK" $D ||
	    result "RESULT ERROR: could not make the file system on $DEMO_DISK"
fi

echo "build: ${DEMO_BUILD:-?}"
cat /sys/module/zfs/version 2>/dev/null | sed 's/^/zfs module version: /'

# Does this build have injection points?
points=0
if id=$(zinject -q -n zts:probe -e io zts_inject_probe 2>/dev/null) &&
    [ -n "$id" ] && [ "$id" -eq "$id" ] 2>/dev/null; then
	points=1; zinject -c "$id" >/dev/null
fi
echo "injection points (zinject -n): $([ $points = 1 ] && echo yes || echo no)"

echo
echo "=== 1. Hold the expansion with raidz_expand_max_reflow_bytes, then export"
make_pool
run sh -c "echo 1 > $PARAM"
run zpool attach $P raidz1-0 $D/dev-4
# held once "copied" stops moving
prev=-1
started() { c=$(copied); [ -n "$c" ] && [ "$c" != 0 ]; }
waitfor 60 started ||
    result "RESULT ERROR: the expansion did not start"
for i in $(seq 1 30); do c=$(copied); [ "$c" = "$prev" ] && break; prev=$c; sleep 2; done
zpool sync $P
th=$(offset)
status "held by the module parameter"
echo "reflow offset in the uberblock while held: $th"
run zpool export $P
te=$(offset -e)
echo "reflow offset in the exported pool:        $te"
[ -n "$th" ] && [ -n "$te" ] || result "RESULT ERROR: no reflow offset in the uberblock (held '$th', exported '$te')"
tmoved=$((te - th))
if [ $tmoved != 0 ]; then
	echo ">>> the module parameter let the reflow move $tmoved bytes during the export"
else
	echo ">>> the module parameter held the reflow through the export"
fi
run zpool import -d $D -o cachefile=$C $P
run sh -c "echo 0 > $PARAM"
finish_pool

if [ $points = 0 ]; then
	echo
	echo "=== 2. Hold the expansion with an injection point: not possible on this build"
	run zinject -n raidz_expand:reflow -A pause $P
	result "RESULT BUG: raidz_expand_max_reflow_bytes let the reflow move $tmoved bytes during the export (held at $th, exported at $te), and this build has no injection points (zinject -n) to hold it in place"
fi

echo
echo "=== 2. Hold the expansion with zinject -n raidz_expand:reflow -A pause, then export and import"
make_pool
id=$(zinject -q -n raidz_expand:reflow -A pause $P)
echo "\$ zinject -n raidz_expand:reflow -A pause $P   -> handler $id"
run zpool attach $P raidz1-0 $D/dev-4
waitfor 60 sh -c "[ \"\$(zinject | awk -v id=$id '\$1 == id { print \$NF }')\" -ge 1 ] 2>/dev/null" ||
    result "RESULT ERROR: the reflow did not reach raidz_expand:reflow"
echo "\$ zinject"; zinject | sed 's/^/  /'
zpool sync $P
ph=$(offset)
status "held by zinject"
echo "reflow offset in the uberblock while held: $ph"
run zpool export $P
pe=$(offset -e)
echo "reflow offset in the exported pool:        $pe"
run zpool import -d $D -o cachefile=$C $P
waitfor 60 sh -c "[ \"\$(zinject | awk -v id=$id '\$1 == id { print \$NF }')\" -ge 2 ] 2>/dev/null" ||
    result "RESULT BUG: the reflow was not held again after the import"
c1=$(copied); sleep 5; c2=$(copied)
zpool sync $P
pi=$(offset)
echo "after the import: held again (\$ zinject below), copied $c1 then $c2 bytes 5 s later, offset $pi"
echo "\$ zinject"; zinject | sed 's/^/  /'
run zinject -c $id
finish_pool
[ -n "$ph" ] && [ "$ph" = "$pe" ] && [ "$ph" = "$pi" ] && [ "$c1" = "$c2" ] ||
    result "RESULT BUG: the pause did not hold the reflow in place (held $ph, exported $pe, after import $pi, copied $c1 -> $c2)"
echo ">>> zinject held the reflow at offset $ph through the export and the import"

echo
echo "=== 3. A pause bounded by -D 3000 ends by itself"
rm -f $D/dev-* $C
truncate -s 256M $D/dev-0
run zpool create -f -o cachefile=$C $P $D/dev-0 || result "RESULT ERROR: zpool create failed"
run zpool export $P
id=$(zinject -q -n spa_load:vdev-metadata -A pause -D 3000 $P)
echo "\$ zinject -n spa_load:vdev-metadata -A pause -D 3000 $P   -> handler $id"
echo "\$ zinject"; zinject | sed 's/^/  /'
t0=$(date +%s.%N)
run timeout 60 zpool import -d $D -o cachefile=$C $P
rc=$?
t1=$(date +%s.%N)
el=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
echo "the import took $el s"
echo "\$ zinject"; zinject | sed 's/^/  /'
m=$(field $id MATCH) n=$(field $id INJECT)
run zinject -c $id
status "end"
run zpool destroy $P
[ $rc = 0 ] && awk -v e="$el" 'BEGIN { exit !(e >= 3) }' && [ "$m" = 1 ] && [ "$n" = 2 ] ||
    result "RESULT BUG: the bounded pause did not end as expected (import rc $rc after $el s, MATCH $m, INJECT $n)"
echo ">>> the import was held for $el s and went on by itself; the handler stayed (MATCH $m, INJECT $n)"

result "RESULT OK: zinject -n raidz_expand:reflow -A pause held the reflow at offset $ph through export and import (the module parameter let it move $tmoved bytes), and a pause bounded by -D 3000 ended by itself"
