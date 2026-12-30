#!/bin/bash
# demo.sh -- openzfs/zfs#19909, #19873: `zinject -r` on a volume.
#
# `zinject -t data -r START,END PATH` has the kernel turn the byte range into
# block IDs (zio_calculate_range()).  On master that function releases the
# pool and the dataset first, and then uses the dataset's objset.  A debug
# build stops on an assertion every time.  This is a release build: if
# nothing else holds the dataset, its objset is evicted at the same moment.
# A mounted file system is held; a volume that nobody has open isn't.
#
# Each round: import the pool, `zinject -t data -e io -r 131072,262143` on
# the volume, list the handler, remove it, export the pool.
#   master: after a few rounds, one of
#           - zinject dies on a NULL pointer in the kernel (dnode_hold_impl())
#           - `zpool export` never returns (spa_evicting_os_wait())
#   PR:     every round lists the handler, with range [8, 15] (the volume has
#           16K blocks), and every export returns
#
# ROUNDS rounds (default 20; podman run -e ROUNDS=N); an export that hasn't
# returned after 30 seconds counts as stuck.
set -u
. /etc/demo-env 2>/dev/null
eval "$(zr env 2>/dev/null)"
P=zrange ROUNDS=${ROUNDS:-20} LIMIT=30 RANGE=131072,262143
O=/var/tmp/zrange.out

run() { echo "\$ $*"; "$@" 2>&1 | sed 's/^/  /'; return "${PIPESTATUS[0]}"; }
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
kmsg() { dmesg | tail -n +$((kmsg0 + 1)); }
oopsed() { kmsg | grep -qE 'BUG: |Oops|general protection|VERIFY|PANIC'; }
limited() {	# SECS CMD...: 124 if CMD hasn't returned after SECS (it is left running)
	local s=$1 i; shift
	"$@" >$O 2>&1 & pid=$!
	for i in $(seq $((s * 20))); do kill -0 $pid 2>/dev/null || break; sleep 0.05; done
	kill -0 $pid 2>/dev/null && return 124
	wait $pid 2>/dev/null
}
handler() { zinject | awk '/^ *[0-9]/ { print "level " $6 ", range " $8 " " $9 }'; }

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version), a release build (--disable-debug)"
case $ROUNDS in ''|*[!0-9]*) die "ROUNDS must be a number" ;; esac
[ "$(cat /sys/module/zfs/parameters/zfs_flags)" = 0 ] || die "this is a debug build"
# keep the system running after an oops, so that the end state can be shown
echo 0 >/proc/sys/kernel/panic_on_oops
mkdir -p /etc/zfs
zpool destroy -f $P 2>/dev/null; zpool labelclear -f "$DEMO_DISK" 2>/dev/null

echo; echo "## 1. a pool with a volume that nobody has open"
run zpool create -f -o cachefile=none -O mountpoint=none $P "$DEMO_DISK" || die "zpool create failed"
run zfs create -V 32M -o volblocksize=16k $P/vol || die "zfs create -V failed"
run zpool export $P || die "zpool export failed"
kmsg0=$(dmesg | wc -l)

echo; echo "## 2. up to $ROUNDS rounds: import, zinject -r on the volume, export"
bad=
for n in $(seq "$ROUNDS"); do
	zpool import -N -d "$DEMO_DISK" -o cachefile=none $P || die "round $n: zpool import failed"
	# without udev there is no /dev/zvol; the volume's device is the only zd
	dev=
	for i in $(seq 100); do
		for d in /dev/zd[0-9]*; do [ -b "$d" ] && dev=$d; done
		[ -n "$dev" ] && break
		sleep 0.05
	done
	[ -n "$dev" ] || die "round $n: the volume has no device"
	limited $LIMIT zinject -t data -e io -r $RANGE $dev; rc=$?
	zout=$(cat $O)
	if oopsed; then bad=oops; break; fi
	[ $rc = 124 ] && { bad="zinject"; break; }
	[ $rc = 0 ] || die "round $n: zinject exited $rc: $zout"
	h=$(handler)
	[ "$h" = "level 0, range [8, 15]" ] || die "round $n: the handler is '$h', not 'level 0, range [8, 15]'"
	if [ "$n" = 1 ]; then
		echo "\$ zinject -t data -e io -r $RANGE $dev   ($P/vol)"
		echo "\$ zinject"; zinject | sed 's/^/  /'
	fi
	zinject -c all >/dev/null
	limited $LIMIT zpool export $P; rc=$?
	if oopsed; then bad=oops; break; fi
	[ $rc = 124 ] && { bad=export; break; }
	[ $rc = 0 ] || die "round $n: zpool export exited $rc: $(cat $O)"
	if [ "$n" -le 5 ] || [ $((n % 10)) = 0 ]; then
		echo "round $n: handler at $h; exported"
	fi
done

echo; echo "## 3. the end state"
case $bad in
'')
	run zpool import -d "$DEMO_DISK" -o cachefile=none $P || die "the last import failed"
	echo "\$ zinject -t data -e io -r $RANGE $dev; zinject"
	zinject -t data -e io -r $RANGE $dev >/dev/null || die "the last zinject failed"
	zinject | sed 's/^/  /'
	run zinject -c all
	run zpool status -v $P
	run zpool export $P || die "the last export failed"
	echo "\$ dmesg: $(kmsg | grep -cE 'BUG: |Oops|VERIFY|PANIC') kernel errors"
	result "RESULT OK: $ROUNDS of $ROUNDS rounds: zinject -r listed its handler (level 0, range [8, 15]) and zpool export returned" ;;
oops)
	echo "round $n: zinject -t data -e io -r $RANGE $dev"
	echo "  $zout"
	echo "\$ dmesg"
	kmsg | grep -E 'BUG: |Oops|general protection|RIP: 0010|Comm:|dnode_hold|zio_inject_fault|zfs_ioc_inject|VERIFY|PANIC' | head -12 | cut -c1-150 | sed 's/^/  /'
	f=$(kmsg | sed -n 's/.*RIP: 0010:\([a-z_0-9]*\)+.*/\1/p' | head -1)
	result "RESULT BUG: kernel NULL pointer dereference or oops in ${f:-the kernel} during zinject -r on a volume (round $n of $ROUNDS)" ;;
zinject)
	echo "round $n: zinject has not returned after $LIMIT seconds"
	echo "\$ cat /proc/$pid/stack"; head -8 /proc/$pid/stack | sed 's/^/  /'
	result "RESULT BUG: zinject -r on a volume never returns (round $n of $ROUNDS)" ;;
export)
	echo "round $n: zinject -r had listed its handler at $h, and it was removed"
	echo "\$ zpool export $P   (has not returned after $LIMIT seconds)"
	echo "\$ grep State /proc/$pid/status"; grep State /proc/$pid/status | sed 's/^/  /'
	echo "\$ cat /proc/$pid/stack"; head -8 /proc/$pid/stack | sed 's/^/  /'
	result "RESULT BUG: zpool export never returns after zinject -r on a volume (round $n of $ROUNDS)" ;;
esac
