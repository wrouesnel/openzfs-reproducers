#!/bin/bash
# demo.sh -- wrouesnel/fix-freebsd-zvol-rename-dev-v2 (bug #486): on FreeBSD, renaming a zvol with volmode=dev can get stuck
# for good while another process opens or closes it.  The kernel renames the device in the background.  It destroys the
# old device with the zvol's state lock held, and waits for opens and closes in progress; one of those may be waiting
# for the same lock.  `zfs rename` itself may return, but the new device never appears, and whatever needs a zvol
# device after that waits too.
#
#   1. a pool with a zvol with volmode=dev, and a second pool;
#   2. the zvol is renamed while a file descriptor has it open: the data must be there under the new name;
#   3. eight processes open and close the zvol all the time, and it is renamed back and forth for up to 3 minutes.
#      Each time, the new device has to appear within 20 seconds;
#   4. if it doesn't: is a new zvol in the second pool still possible?
#   bug   (master, below the branch's first commit): a rename gets stuck, within a few renames.  The
#         kernel stacks of the rename and of the opens are shown.  The pools can't be exported any more: the VM is
#         powered off hard                                                  -> RESULT BUG
#   fixed (the branch head): several hundred renames                        -> RESULT OK
# Release builds: a debug build of master panics at step 2, on a missing lock.
# Run as root: /demo/demo.sh   (up to four minutes).
set -u
P=demo486 Q=demo486b W=/var/tmp/demo486
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
SECS=${SECS:-180}

say() { echo; echo "\$ $*"; }
within() { # tenths-of-a-second command...: does the command succeed in that time?
	local i n=$1; shift
	for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 0.1; done
	return 1
}
ended() { ! kill -0 "$1" 2>/dev/null; }
idle() { [ -z "$(jobs -r)" ]; }
rename() { # from to: 0 done, 1 stuck, 2 failed
	local p
	zfs rename "$1" "$2" & p=$!
	within 200 ended $p || return 1
	wait $p || return 2
	within 200 test -e "/dev/zvol/$2" || return 1
}

echo "# $(uname -sr), $(sysctl -n hw.ncpu) CPUs; module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${build:-?}"
zpool destroy -f $P 2>/dev/null; zpool destroy -f $Q 2>/dev/null
mkdir -p $W; rm -f $W/stop
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
truncate -s 128m $W/b

say zpool create -f -O mountpoint=none $P $V
zpool create -f -O mountpoint=none $P "$V" || { echo "RESULT ERROR: could not create pool $P on $V"; exit 2; }
zpool create -f -O mountpoint=none $Q $W/b || { echo "RESULT ERROR: could not create pool $Q"; exit 2; }
say zfs create -V 64M -o volmode=dev $P/a
zfs create -V 64M -o volmode=dev $P/a || { echo "RESULT ERROR: zfs create failed"; exit 2; }
within 100 test -e /dev/zvol/$P/a
dd if=/dev/random of=$W/data bs=1m count=4 2>/dev/null
dd if=$W/data of=/dev/zvol/$P/a bs=1m 2>/dev/null
zpool status $P | sed 's/^/  /'

say "exec 9</dev/zvol/$P/a; zfs rename $P/a $P/b    (the device is open)"
exec 9</dev/zvol/$P/a
rename $P/a $P/b; rc=$?
exec 9<&-
[ $rc = 0 ] || { echo "RESULT ERROR: the rename failed ($rc)"; exit 2; }
dd if=/dev/zvol/$P/b bs=1m count=4 2>/dev/null | cmp - $W/data || { echo "RESULT ERROR: wrong data after the rename"; exit 2; }
echo "  renamed, same data"

say "8 x { while :; do true </dev/zvol/$P/a; true </dev/zvol/$P/b; done } &"
for i in 1 2 3 4 5 6 7 8; do
	( while [ ! -e $W/stop ]; do true </dev/zvol/$P/a; true </dev/zvol/$P/b; done ) 2>/dev/null &
done
say "zfs rename $P/b $P/a; zfs rename $P/a $P/b; ...    (up to $SECS seconds, waiting for the new device each time)"
n=0 end=$((SECONDS + SECS)) from=b to=a stuck=
while [ $SECONDS -lt $end ]; do
	rename $P/$from $P/$to; rc=$?
	if [ $rc = 1 ]; then stuck="rename number $((n + 1)): no /dev/zvol/$P/$to after 20 seconds"; break; fi
	[ $rc = 0 ] || { echo "RESULT ERROR: zfs rename failed"; exit 2; }
	n=$((n + 1)); x=$from from=$to to=$x
done
echo "  $n renames done after $((SECONDS + SECS - end)) seconds"

touch $W/stop
[ -z "$stuck" ] && { within 200 idle || stuck="after the last rename, an open doesn't return"; }
if [ -n "$stuck" ]; then
	echo "  ==> WRONG: $stuck"
	if command -v procstat >/dev/null; then
		say "procstat -kk -a    (the rename in the kernel, and the opens)"
		procstat -kk -a | grep -E 'zvol_os_rename_minor|zvol_cdev_(open|close)' | cut -c1-330 | sed 's/^/  /'
	fi
	say "zfs create -s -V 8M $Q/other    (a zvol in the other pool)"
	zfs create -s -V 8M $Q/other & l=$!
	if within 200 ended $l && within 50 test -e /dev/zvol/$Q/other; then echo "  works"; else echo "  ==> WRONG: not done after 20 seconds"; fi
	echo
	echo "RESULT BUG: renaming a volmode=dev zvol that is in use got stuck"
	exit 1
fi
wait
dd if=/dev/zvol/$P/$from bs=1m count=4 2>/dev/null | cmp - $W/data || { echo "RESULT ERROR: wrong data at the end"; exit 2; }
say zfs list -r $P
zfs list -r $P | sed 's/^/  /'
zpool status $P | sed 's/^/  /'
until zpool export $P 2>/dev/null; do sleep 0.5; done
zpool destroy $Q
echo
echo "RESULT OK: $n renames of a volmode=dev zvol in use, none got stuck"
