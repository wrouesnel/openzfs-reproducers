#!/bin/bash
# demo.sh -- wrouesnel/fix-zvol-recv-minors-deadlock-v3: `zfs receive` into a volume and `zfs set volmode` on that volume
# can wait for each other for good.  The receive has the volume suspended, and waits until the pool's only thread for
# volume tasks has made the device of the new snapshot.  That thread is changing the volmode, which waits until the volume
# is no longer suspended.
#
#   1. a pool with a volume that was received, and a stream with a newer snapshot of it;
#   2. the stream is received into the volume in one loop, which then rolls it back, and the volume's volmode is changed
#      in another.  Whether they meet at the wrong moment depends on timing, so the loops run until they hang, for at most
#      3 minutes.  They count as hung when neither or only one of them gets anywhere for 30 seconds;
#   3. if they hang: where, and can another volume still be created?  If not: does the volume have the right data?
#   bug   (without the last fix of the branch): hangs, mostly within seconds.  The pool can't be exported any more: the VM
#         is powered off hard                                               -> RESULT BUG
#   fixed (the branch head): the loops run for 3 minutes                    -> RESULT OK
# Run as root: /demo/demo.sh   (up to four minutes).
set -u
P=demoA
W=${DEMO_WORK:-/var/tmp/demo-recv}
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
SECS=${SECS:-180}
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
sum() { dd if="$1" bs=1M count=4 2>/dev/null | sha256sum | cut -c1-16; }
receive() { zfs receive -F $P/dst <$W/inc && zfs rollback -r $P/dst@1; }
volmode() { zfs set volmode=dev $P/dst && zfs set volmode=full $P/dst; }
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
		c=$(tr '\0' ' ' </proc/$p/cmdline); echo "${c:-[$(cat /proc/$p/comm)]    (the thread for volume tasks)}"
		sed 's/^\[<0>\] //; s/+0x.*//' /proc/$p/stack | grep -vE '^(__x64|do_syscall|x64_sys|entry_SYSCALL|__pfx)' | head -n 12 | sed 's/^/    /'
	done
}

echo "# $(uname -sr), $(nproc) CPUs; module $(cat /sys/module/zfs/version); build ${build:-?}"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; rm -f $W/stop $W/n.* $W/t.*
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
say zpool create -f -O mountpoint=none $P "$V"
zpool create -f -O mountpoint=none $P "$V" || { echo "RESULT ERROR: could not create pool $P on $V"; exit 2; }
say "zfs create -V 64M $P/src; two snapshots with 4 MiB of new data each"
zfs create -V 64M $P/src
wait_for 100 zvol_disk || { echo "RESULT ERROR: no device for $P/src"; exit 2; }
for i in 1 2; do
	dd if=/dev/urandom of=/dev/$D bs=1M count=4 conv=fsync 2>/dev/null
	zfs snapshot $P/src@$i
done
want=$(sum /dev/$D)
say "zfs send $P/src@1 | zfs receive $P/dst; zfs send -i @1 $P/src@2 >inc"
zfs send $P/src@1 | zfs receive $P/dst && zfs send -i @1 $P/src@2 >$W/inc || { echo "RESULT ERROR: send or receive failed"; exit 2; }
zfs destroy -r $P/src
zfs list -t all -r $P | sed 's/^/  /'

say "while :; do zfs receive -F $P/dst <inc; zfs rollback -r $P/dst@1; done &"
say "while :; do zfs set volmode=dev $P/dst; zfs set volmode=full $P/dst; done &"
echo "  until they hang, for up to $SECS seconds"
start=$SECONDS end=$((SECONDS + SECS)) hang= la= lb= ta=$SECONDS tb=$SECONDS
loop receive & loop volmode &
while [ $SECONDS -lt $end ]; do
	sleep 1
	a=$(cat $W/t.receive 2>/dev/null) b=$(cat $W/t.volmode 2>/dev/null)
	[ "$a" != "$la" ] && { la=$a ta=$SECONDS; }
	[ "$b" != "$lb" ] && { lb=$b tb=$SECONDS; }
	if [ $((SECONDS - ta)) -ge $STUCK ] || [ $((SECONDS - tb)) -ge $STUCK ]; then hang=1; break; fi
done
touch $W/stop
[ -z "$hang" ] && { wait_for $((STUCK * 10)) idle || hang=1; }
echo "  after $((SECONDS - start)) seconds: $(count receive) receives, $(count volmode) changes of volmode"

if [ -n "$hang" ]; then
	echo "  ==> WRONG: no progress for $STUCK seconds"
	say "cat /proc/PID/stack    (the commands that wait in the kernel)"
	stacks | sed 's/^/  /'
	say "zfs create -s -V 8M $P/other    (another volume)"
	zfs create -s -V 8M $P/other & l=$!
	ended() { ! kill -0 $l 2>/dev/null; }
	if wait_for 200 ended; then echo "  works"; else echo "  ==> WRONG: not done after 20 seconds"; fi
	echo
	echo "RESULT BUG: zfs receive and zfs set volmode wait for each other"
	exit 1
fi
wait
[ "$(count receive)" -gt 0 ] && [ "$(count volmode)" -gt 0 ] || { echo "RESULT ERROR: one of the loops never worked"; exit 2; }
say "zfs set volmode=full $P/dst; zfs receive -F $P/dst <inc    (the device and its data afterwards)"
zfs set volmode=full $P/dst
zfs receive -F $P/dst <$W/inc || { echo "RESULT ERROR: the last receive failed"; exit 2; }
wait_for 100 zvol_disk || { echo "RESULT ERROR: no device for $P/dst"; exit 2; }
got=$(sum /dev/$D)
echo "  /dev/$D: sha256 of the first 4 MiB $got, sent: $want"
[ "$got" = "$want" ] || { echo "RESULT ERROR: wrong data"; exit 2; }
zfs list -t all -r $P | sed 's/^/  /'
zpool status $P | sed 's/^/  /'
wait_for 300 zpool export $P 2>/dev/null
echo
echo "RESULT OK: zfs receive and zfs set volmode never hung, $(count receive) receives and $(count volmode) changes of volmode"
