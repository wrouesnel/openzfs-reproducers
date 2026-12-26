#!/bin/bash
# demo.sh -- wrouesnel/fix-zvol-rollback-import-deadlock-v3: `zfs rollback` of a volume and `zpool import` of a pool on
# that volume can wait for each other for good.  The import holds the pool namespace lock while it opens the volume,
# which waits until the rollback is done.  The rollback has the volume suspended, and needs the lock to look up its pool.
#
#   1. a pool with a volume, and a second pool on that volume, exported;
#   2. the volume is rolled back in one loop, and the second pool imported (read-only) and exported in another.  Whether
#      they meet at the wrong moment depends on timing, so the loops run until they hang, for at most 4 minutes.  They
#      count as hung when neither or only one of them gets anywhere for 30 seconds;
#   3. if they hang: where, and does `zpool list` still work?  If not: is the pool on the volume intact?
#   bug   (without the last fix of the branch): hangs, after a few to some hundred rounds.  The pools can't be exported
#         any more: the VM is powered off hard                              -> RESULT BUG
#   fixed (the branch head): the loops run for 4 minutes                    -> RESULT OK
# Run as root: /demo/demo.sh   (up to five minutes).
set -u
P=demoA Q=demoB
W=${DEMO_WORK:-/var/tmp/demo-rollback}
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
SECS=${SECS:-240}
STUCK=30

say() { echo; echo "\$ $*"; }
count() { cat "$W/n.$1" 2>/dev/null || echo 0; }
wait_for() { # tenths-of-a-second command...
	local i n=$1; shift
	for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 0.1; done
	return 1
}
idle() { [ -z "$(jobs -r)" ]; }
zvol_disk() { D=$(ls /sys/block | grep '^zd' | head -n 1); [ -n "$D" ] && [ -b "/dev/$D" ]; }
# The device has no partitions for a moment after each rollback.
importable() { zpool import -d /dev 2>/dev/null | grep -q "pool: $Q"; }
rollback() { zfs rollback $P/vol@snap && sleep 0.0$((RANDOM % 10)); }
import() { zpool import -N -o readonly=on -c $W/cache $Q && zpool export $Q; }
loop() { # name: runs the command of that name until told to stop, and counts how often it worked and ended
	local n=0 t=0
	while [ ! -e $W/stop ]; do
		"$1" >/dev/null 2>&1 && { n=$((n + 1)); echo $n >$W/n.$1; }
		t=$((t + 1)); echo $t >$W/t.$1
	done
}
stacks() {
	local p c
	for p in $(cd /proc && echo [0-9]*); do
		grep -qE '^(zfs|zpool|z_zvol)$' /proc/$p/comm 2>/dev/null || continue
		grep -q '^State:.*D' /proc/$p/status 2>/dev/null || continue
		echo "$(tr '\0' ' ' </proc/$p/cmdline)"
		sed 's/^\[<0>\] //; s/+0x.*//' /proc/$p/stack | grep -vE '^(__x64|do_syscall|x64_sys|entry_SYSCALL|__pfx)' | head -n 12 | sed 's/^/    /'
	done
}

echo "# $(uname -sr), $(nproc) CPUs; module $(cat /sys/module/zfs/version); build ${build:-?}"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; rm -f $W/stop $W/n.* $W/t.*
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
say zpool create -f -O mountpoint=none $P "$V"
zpool create -f -O mountpoint=none $P "$V" || { echo "RESULT ERROR: could not create pool $P on $V"; exit 2; }
say "zfs create -V 256M $P/vol; zpool create $Q /dev/zdN; zpool export $Q; zfs snapshot $P/vol@snap    (pool $Q is on the volume $P/vol)"
zfs create -V 256M $P/vol
wait_for 100 zvol_disk || { echo "RESULT ERROR: no device for $P/vol"; exit 2; }
zpool create -f -O mountpoint=none $Q /dev/$D || { echo "RESULT ERROR: could not create pool $Q on /dev/$D"; exit 2; }
zpool set cachefile=$W/zpool $Q && cp $W/zpool $W/cache    # so that the imports don't have to scan /dev
zpool status $P $Q | sed 's/^/  /'
wait_for 100 zpool export $Q || { echo "RESULT ERROR: could not export $Q"; exit 2; }
zfs snapshot $P/vol@snap

say "while :; do zfs rollback $P/vol@snap; sleep 0.0N; done &"
say "while :; do zpool import -N -o readonly=on -c cachefile $Q && zpool export $Q; done &"
echo "  until they hang, for up to $SECS seconds"
start=$SECONDS end=$((SECONDS + SECS)) hang= la= lb= ta=$SECONDS tb=$SECONDS
loop rollback & loop import &
while [ $SECONDS -lt $end ]; do
	sleep 1
	a=$(cat $W/t.rollback 2>/dev/null) b=$(cat $W/t.import 2>/dev/null)
	[ "$a" != "$la" ] && { la=$a ta=$SECONDS; }
	[ "$b" != "$lb" ] && { lb=$b tb=$SECONDS; }
	if [ $((SECONDS - ta)) -ge $STUCK ] || [ $((SECONDS - tb)) -ge $STUCK ]; then hang=1; break; fi
done
touch $W/stop
[ -z "$hang" ] && { wait_for $((STUCK * 10)) idle || hang=1; }
echo "  after $((SECONDS - start)) seconds: $(count rollback) rollbacks, $(count import) imports"

if [ -n "$hang" ]; then
	echo "  ==> WRONG: no progress for $STUCK seconds"
	say "cat /proc/PID/stack    (the commands that wait in the kernel)"
	stacks | sed 's/^/  /'
	say "zpool list    (needs the pool namespace lock too)"
	zpool list & l=$!
	ended() { ! kill -0 $l 2>/dev/null; }
	if wait_for 200 ended; then echo "  works"; else echo "  ==> WRONG: not done after 20 seconds"; fi
	echo
	echo "RESULT BUG: zfs rollback and zpool import wait for each other"
	exit 1
fi
wait
[ "$(count rollback)" -gt 0 ] && [ "$(count import)" -gt 0 ] || { echo "RESULT ERROR: one of the loops never worked"; exit 2; }
say "zfs rollback $P/vol@snap; zpool import -d /dev $Q; zpool scrub -w $Q"
zfs rollback $P/vol@snap
wait_for 100 importable
zpool import -N -d /dev $Q && zpool scrub -w $Q || { echo "RESULT ERROR: could not import $Q"; exit 2; }
zpool status $P $Q | sed 's/^/  /'
[ "$(zpool list -Ho health $Q)" = ONLINE ] || { echo "RESULT ERROR: $Q is damaged"; exit 2; }
zpool export $Q
wait_for 300 zpool export $P 2>/dev/null
echo
echo "RESULT OK: zfs rollback and zpool import never hung, $(count rollback) rollbacks and $(count import) imports"
