#!/bin/bash
# demo.sh -- wrouesnel/fix-freebsd-zvol-dev-queued-io-v2 (bug #503): on FreeBSD, renaming a volume with volmode=dev while
# asynchronous reads (POSIX aio) on its device are outstanding can panic the kernel.  The rename destroys the old device
# and closes the volume.  destroy_dev() waits for calls into the driver, but a read that is only queued isn't one.
#
#   1. a pool on a file, with a volume with volmode=dev and primarycache=none, with known data in the first 1 MiB;
#   2. aio_reopen keeps 16 reads outstanding on the device and checks the data.  When a rename ends the reads with an
#      error, it opens the new device and goes on (aio_reopen.c, from the ZTS test zvol_misc_rename_dev_aio);
#   3. the volume is renamed back and forth, with a pause of 0.2 seconds after each rename.
#   bug   (below the branch's first commit): whether a read is still queued when the volume is closed is up to
#         chance.  Measured: a panic in 6 of 6 runs, after 11 to 231 renames (12 to 79 seconds)
#                                                 -> panic; if none comes, RESULT NONE: run it again
#   fixed (the branch head): the same number of renames                   -> RESULT OK
# Run as root: /demo/demo.sh   (about five minutes if nothing panics).
set -u
PATH=$PATH:$(dirname "$0")
P=demo503 W=/var/tmp/demo503
build=${DEMO_BUILD:-}
RENAMES=${RENAMES:-1000}
D=/dev/zvol/$P

say() { echo; echo "\$ $*"; }
within() { # tenths-of-a-second command...: does the command succeed in that time?
	local i n=$1; shift
	for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 0.1; done
	return 1
}
rename() { # from to
	local i
	zfs rename $P/$1 $P/$2 || { echo "RESULT ERROR: zfs rename failed"; exit 2; }
	for ((i = 0; i < 2000; i++)); do [ -c $D/$2 ] && return; sleep 0.01; done
	echo "RESULT ERROR: $D/$2 doesn't appear"; exit 2
}

echo "# $(uname -sr), $(sysctl -n hw.ncpu) CPUs; module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${build:-?}"
zpool destroy -f $P 2>/dev/null
mkdir -p $W; rm -f $W/a
truncate -s 1g $W/a
say zpool create -f -O mountpoint=none $P $W/a
zpool create -f -O mountpoint=none $P $W/a || { echo "RESULT ERROR: could not create pool $P"; exit 2; }
say zfs create -V 64M -o volmode=dev -o primarycache=none $P/a
zfs create -V 64M -o volmode=dev -o primarycache=none $P/a || { echo "RESULT ERROR: zfs create failed"; exit 2; }
within 100 test -c $D/a || { echo "RESULT ERROR: no $D/a"; exit 2; }
aio_reopen write 1 $D/a $D/b >/dev/null || { echo "RESULT ERROR: could not write to $D/a"; exit 2; }
zpool status $P | sed 's/^/  /'

say "aio_reopen read 30 $D/a $D/b &    (16 reads outstanding; again and again)"
say "zfs rename $P/a $P/b; sleep 0.2; zfs rename $P/b $P/a; sleep 0.2; ...    ($RENAMES renames)"
case $build in
bug*|repro*) echo "  # When it panics is up to chance: in 6 of 6 earlier runs, after 11 to 231 renames (12 to 79 seconds)" ;;
esac
n=0
while [ $n -lt $RENAMES ]; do
	aio_reopen read 30 $D/a $D/b >$W/out 2>&1 & p=$!
	while kill -0 $p 2>/dev/null; do
		[ $n -lt $RENAMES ] || { sleep 0.2; continue; }
		rename a b; sleep 0.2
		rename b a; sleep 0.2
		n=$((n + 2))
	done
	wait $p || { echo "RESULT ERROR: aio_reopen: $(cat $W/out)"; exit 2; }
	echo "  $n renames; $(cat $W/out)"
done

say zfs list -r $P
zfs list -r $P | sed 's/^/  /'
zpool status $P | sed 's/^/  /'
within 300 zpool export $P 2>/dev/null || { echo "RESULT ERROR: could not export the pool"; exit 2; }
echo
case $build in
bug*|repro*) echo "RESULT NONE: no panic in $n renames this time. It is up to chance: run it again"; exit 3 ;;
esac
echo "RESULT OK: $n renames during asynchronous reads, no panic, no wrong data"
