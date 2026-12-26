#!/bin/bash
# demo.sh -- wrouesnel/fix-freebsd-zvol-open-spin-v3 (bug #485): on FreeBSD, opening a zvol needs the pool namespace lock.
# While the lock is busy, the open calls kern_yield() and tries again, without ever sleeping.  It uses up a CPU, can't
# be killed, and a few of them starve everyone who waits for the lock properly, such as `zpool import`.
#
#   1. a pool with a zvol, and a second pool, exported;
#   2. the import of the second pool is paused (zinject) where it holds the lock, for as long as this step takes;
#   3. `true < /dev/zvol/...`: the open waits for the lock.  Its CPU time after 5 seconds, from the shell's own `times`;
#   4. another open is killed with SIGKILL while it waits: does it end?  (2 to 4 for volmode=dev and volmode=geom)
#   5. how long `zpool import` of a pool with 100 zvols takes, alone and with 4 processes that keep opening zvols of it.
#      This depends on the host and doesn't count for the result.
#   bug   (master with the fix for `zfs rename`, the branch's first commit): the open used about
#         5 s of CPU time in 5 s, and doesn't end when killed             -> RESULT BUG
#   fixed (the branch head): next to no CPU time, and it ends at once     -> RESULT OK
# Run as root: /demo/demo.sh   (one to three minutes).
set -u
A=demo485 B=demo485b
W=/var/tmp/demo485
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
bad=0 good=0

say() { echo; echo "\$ $*"; }
now() { echo "${EPOCHREALTIME:-$(date +%s)}"; }
el() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }
gone() { # pid tenths-of-a-second: has the process ended?
	local i
	for ((i = 0; i < $2; i++)); do
		kill -0 "$1" 2>/dev/null || return 0
		sleep 0.1
	done
	return 1
}

echo "# $(uname -sr), $(sysctl -n hw.ncpu) CPUs; module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${build:-?}"
zinject -c all >/dev/null 2>&1
zpool destroy -f $A 2>/dev/null; zpool destroy -f $B 2>/dev/null
mkdir -p $W
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
truncate -s 128m $W/b

say zpool create -f -O mountpoint=none $A $V
zpool create -f -O mountpoint=none $A "$V" || { echo "RESULT ERROR: could not create pool $A on $V"; exit 2; }
say zpool create -f -O mountpoint=none $B $W/b
zpool create -f -O mountpoint=none $B $W/b || { echo "RESULT ERROR: could not create pool $B"; exit 2; }
zpool export $B

for mode in dev geom; do
	z=/dev/zvol/$A/$mode
	say zfs create -s -V 64M -o volmode=$mode $A/$mode
	zfs create -s -V 64M -o volmode=$mode $A/$mode || { echo "RESULT ERROR: zfs create failed"; exit 2; }
	for i in 1 2 3 4 5 6 7 8 9 10; do [ -e $z ] && break; sleep 0.5; done
	true <$z || { echo "RESULT ERROR: cannot open $z"; exit 2; }

	say "zinject -n spa_load:trusted-config -A pause $B; zpool import $B &    (paused, holds the namespace lock)"
	id=$(zinject -q -n spa_load:trusted-config -A pause -D 60000 $B)
	case $id in ''|*[!0-9]*) echo "RESULT ERROR: no injection points in this build"; exit 2 ;; esac
	zpool import -d $W $B & imp=$!
	sleep 2

	say "true <$z & kill -9 \$!"
	sh -c "true <$z" & p=$!
	sleep 1
	kill -9 $p
	if gone $p 30; then
		echo "  the process ended"; good=$((good + 1)); left=
	else
		echo "  ==> WRONG: the process is still there 3 s after kill -9:"; bad=$((bad + 1)); left=$p
		ps -o pid,stat,time,command -p $p | sed 's/^/  /'
	fi

	if [ -n "$left" ] && [ $mode = geom ]; then
		echo "  (a second open would only wait for this one in GEOM: its CPU time after 5 seconds)"
		sleep 5
		t=$(ps -o time= -p $left | awk -F: '{ print int($1 * 60 + $2) }')
	else
		say "sh -c 'true <$z; times' &    (5 seconds, then the import goes on)"
		sh -c "true <$z; times" >$W/times & q=$!
		sleep 5
		kill -0 $q 2>/dev/null || { echo "RESULT ERROR: the open did not wait"; exit 2; }
		t=
	fi
	zinject -c "$id" >/dev/null
	wait $imp
	if [ -z "$t" ]; then
		wait $q
		t=$(awk 'NR == 1 { split($2, x, /[ms]/); print int(x[1] * 60 + x[2]) }' $W/times)
	fi
	if [ "$t" -ge 2 ]; then
		echo "  ==> WRONG: the open used about $t s of CPU time while it waited"; bad=$((bad + 1))
	else
		echo "  the open used less than $((t + 1)) s of CPU time while it waited"; good=$((good + 1))
	fi
	wait
	zpool export $B
done
say zpool status
zpool status | sed 's/^/  /'

if [ -z "${QUICK:-}" ]; then
	echo
	echo "# How long an import takes with processes that keep opening zvols (for information)"
	say "zpool create $B; 100 x zfs create -s -V 8M -o volmode=dev $B/volN"
	zpool create -f -O mountpoint=none -O volmode=dev $B $W/b
	for ((i = 1; i <= 100; i++)); do zfs create -s -V 8M $B/vol$i; done
	for n in 0 4; do
		zpool export $B
		rm -f $W/stop
		for ((i = 1; i <= n; i++)); do
			( while [ ! -e $W/stop ]; do true </dev/zvol/$B/vol$i || [ -e /dev/zvol/$B/vol$i ] || sleep 0.1; done ) 2>/dev/null &
		done
		sleep 1
		a=$(now); zpool import -d $W $B; b=$(now)
		touch $W/stop; wait
		echo "  zpool import with $n processes opening zvols: $(el "$a" "$b") s"
	done
fi
until zpool destroy $B 2>/dev/null; do sleep 0.5; done
until zpool export $A 2>/dev/null; do sleep 0.5; done

echo
if [ $bad -gt 0 ]; then
	echo "RESULT BUG: opens of a zvol spin while the namespace lock is busy ($bad of $((bad + good)) checks failed)"
	exit 1
fi
echo "RESULT OK: opens of a zvol sleep while the namespace lock is busy, and can be killed"
