#!/bin/bash
# demo.sh -- wrouesnel/fix-import-eoverflow-v3: one pool with a disk that is too small makes the command of
# zfs-import-cache.service, `zpool import -c ... -aN`, abort with an internal error, and keeps healthy pools out.
#
#   30 pools on "disks" that are files, with one cachefile; the path of pool p20's disk belongs to a disk of 1 MiB now, as
#   when disks are renumbered, or when a disk isn't fully there yet at boot.
#   bug   (without the fix): "internal error: ... Value too large for defined data type", abort; pools whose turn hasn't
#         come yet aren't imported                                                          -> RESULT BUG
#   fixed (the branch head): p20 is reported, the other 29 pools are imported               -> RESULT OK
#   An import that hasn't ended after 300 seconds, or fails in any other way, shows neither  -> RESULT ERROR
# Run as root: /demo/demo.sh   (about a minute).
set -u
W=${DEMO_WORK:-/var/tmp/demo-small}
N=30 SMALL=20 LIMIT=300
build=${DEMO_BUILD:-}

say() { echo; echo "\$ $*"; }
fail() { echo "RESULT ERROR: $*"; exit 2; }

echo "# $(uname -sr); module $(cat /sys/module/zfs/version); build ${build:-?}"
ulimit -c 0
mkdir -p $W; rm -f $W/cachefile $W/cache
say "for i in 1 ... $N: zpool create -o cachefile=$W/cachefile p\$i $W/\$i/disk    (files of 128 MiB), then zpool export"
for ((i = 1; i <= N; i++)); do
	zpool destroy -f p$i 2>/dev/null
	mkdir -p $W/$i; rm -f $W/$i/*; truncate -s 128M $W/$i/disk
	zpool create -f -O mountpoint=none -o cachefile=$W/cachefile p$i $W/$i/disk || fail "could not create p$i"
done
cp $W/cachefile $W/cache || fail "no cachefile"
for ((i = 1; i <= N; i++)); do zpool export p$i || fail "could not export p$i"; done
echo "  $N pools"

say "mv $W/$SMALL/disk $W/away; truncate -s 1M $W/$SMALL/disk"
mv $W/$SMALL/disk $W/away; truncate -s 1M $W/$SMALL/disk

say "zpool import -c $W/cache -aN"
SECONDS=0
timeout -k 10 $LIMIT zpool import -c $W/cache -aN > $W/out 2>&1; ret=$?; took=$SECONDS
sed 's/^/  /' $W/out
# timeout's own status differs: 124 (GNU), 143 (busybox), 137 when the command had to be killed
timedout=; case $ret in 124 | 137 | 143) timedout=1 ;; esac
echo "  exit status $ret after $took seconds$([ $ret -eq 134 ] && echo ' (killed by SIGABRT)'; [ -n "$timedout" ] && echo " (stopped, the limit is $LIMIT seconds)")"

say "zpool list -Ho name | wc -l"
n=$(zpool list -Ho name | grep -c '^p[0-9]')
missing=$((N - 1 - n))
echo "  $n of the $((N - 1)) healthy pools are imported"
[ $missing -gt 0 ] && echo "  ==> WRONG: $missing healthy pools are missing"

echo
[ -z "$timedout" ] || fail "zpool import was stopped after $took seconds, before it ended by itself; $n of the $((N - 1)) healthy pools were imported"
if grep -q 'internal error' $W/out || [ $ret -eq 134 ]; then
	[ $missing -gt 0 ] || fail "zpool import aborted (exit status $ret), but all $n healthy pools are imported"
	echo "RESULT BUG: zpool import aborts at a pool whose disk is too small, $missing healthy pools aren't imported"
	exit 1
fi
[ $ret -le 1 ] || fail "zpool import ended with exit status $ret"
grep -q "cannot import 'p$SMALL': one or more devices is less than the minimum size" $W/out || fail "nothing says that the disk of p$SMALL is too small"
[ $missing -eq 0 ] || fail "$n pools imported, expected $((N - 1))"
echo "RESULT OK: zpool import reports the pool whose disk is too small and imports all others"
