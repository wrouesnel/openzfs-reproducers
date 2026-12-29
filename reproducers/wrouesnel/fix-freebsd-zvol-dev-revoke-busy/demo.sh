#!/bin/bash
# demo.sh -- wrouesnel/fix-freebsd-zvol-dev-revoke-busy (bug #511): on FreeBSD, a volume with volmode=dev stays busy until
# the next reboot if its device is revoked with revoke(2) while two or more processes have it open.
#
#   1. a pool on a file, with a volume with volmode=dev;
#   2. two idle processes have its device open.  The device is revoked once, and then both exit;
#   3. nobody has the device open any more: zfs destroy of the volume, and zpool export of the pool.
#   bug   (below the branch's first commit): both fail as busy            -> RESULT BUG
#   fixed (the branch head): both work                                    -> RESULT OK
# revoke is a small program that calls revoke(2) (revoke.c next to this script in the repository).
# Run as root: /demo/demo.sh   (a few seconds).
set -u
PATH=$PATH:$(dirname "$0"):$(dirname "$0")/bin
P=tank W=/var/tmp/demo511
build=${DEMO_BUILD:-}
D=/dev/zvol/$P/vol

say() { echo; echo "\$ $*"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
run() { # command...: show it, its output and its exit status
	local rc
	say "$@"
	"$@" >$W/out 2>&1; rc=$?
	sed 's/^/  /' $W/out
	[ $rc = 0 ] || echo "  (exit status $rc)"
	return $rc
}
within() { # tenths-of-a-second command...: does the command succeed in that time?
	local i n=$1; shift
	for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 0.1; done
	return 1
}
openers() { [ "$(fstat $D 2>/dev/null | sed 1d | wc -l)" -eq "$1" ]; }

echo "# $(uname -sr); module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${build:-?}"
mkdir -p $W; rm -f $W/a
truncate -s 1g $W/a
run zpool create -f -O mountpoint=none $P $W/a || die "could not create pool $P"
run zfs create -V 64M -o volmode=dev $P/vol || die "zfs create failed"
within 100 test -c $D || die "no $D"

say "sleep 1000 <$D &    (twice)"
sleep 1000 <$D & a=$!
sleep 1000 <$D & b=$!
within 100 openers 2 || die "the device isn't open twice"
run fstat $D
run revoke $D || die "revoke failed"
say "kill $a $b; wait"
kill $a $b
wait $a $b 2>/dev/null
within 100 openers 0 || die "a process still has the device open"
run fstat $D

bad=0
run zfs destroy $P/vol || { bad=1; grep -q 'dataset is busy' $W/out || die "not the expected failure"; }
run zfs list -r $P
run zpool status $P
run zpool export $P || { bad=1; grep -q 'pool is busy' $W/out || die "not the expected failure"; }
echo
if [ $bad != 0 ]; then echo "RESULT BUG: no process has the volume open, but it is still busy"; exit 1; fi
echo "RESULT OK: the volume was destroyed and the pool exported"
