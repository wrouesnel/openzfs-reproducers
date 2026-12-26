#!/bin/bash
# demo.sh -- wrouesnel/fix-freebsd-zvol-dev-readonly-v2: on FreeBSD, writes and trims of a zvol with volmode=dev lack two
# checks: whether the volume is read-only, and, for a trim, whether the file descriptor was opened for writing.
#
#   1. a volume is opened for writing, and then gets readonly=on.  A write through that descriptor;
#   2. the volume is opened read-only.  A trim through that descriptor;
#   3. the same as 2 with the device of a snapshot.
#      After each of them, the first 1 MiB of the device is compared with what was there before.
#   bug   (master, below the branch's first commit): 1 and 2 change the data, 3 panics the system
#                                                      -> panic: dirtying snapshot!
#   fixed (the branch head): each gives an error, as it does with volmode=geom; the data is unchanged   -> RESULT OK
# trimfd is a small program that trims the first 1 MiB of its standard input (trimfd.c next to this script in the
# repository).  trim(8) can't be used for this, as it opens the device for writing.
# Run as root: /demo/demo.sh   (a few seconds).
set -u
P=demo
W=/var/tmp/demo-readonly
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
D=/dev/zvol/$P/vol
bad=0

say() { echo; echo "\$ $*"; }
wait_for() { # tenths-of-a-second command...
	local i n=$1; shift
	for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 0.1; done
	return 1
}
fill() { # new random data at the start of the volume, also in $W/data
	dd if=/dev/random of=$W/data bs=1m count=1 2>/dev/null
	dd if=$W/data of=$D bs=1m 2>/dev/null || { echo "RESULT ERROR: could not write to $D"; exit 2; }
}
result() { # exit status of the command, device: should have failed, and changed nothing
	if [ "$1" = 0 ]; then echo "  done"; else echo "  failed, as it should"; fi
	if dd if="$2" bs=1m count=1 2>/dev/null | cmp -s - $W/data; then echo "  the data is unchanged"
	else echo "  ==> WRONG: the data has changed"; bad=1; fi
	[ "$1" != 0 ] || bad=1
}

echo "# $(uname -sr); module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${build:-?}"
zpool destroy -f $P 2>/dev/null
mkdir -p $W
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
say zpool create -f -O mountpoint=none $P "$V"
zpool create -f -O mountpoint=none $P "$V" || { echo "RESULT ERROR: could not create pool $P on $V"; exit 2; }
say zfs create -V 64M -o volmode=dev $P/vol
zfs create -V 64M -o volmode=dev $P/vol || { echo "RESULT ERROR: zfs create failed"; exit 2; }
wait_for 100 test -e $D
ls -l /dev/zvol/$P/ | sed 's/^/  /'

echo; echo "# 1. a write after readonly=on, through a descriptor from before"
fill
say "exec 9<>$D; zfs set readonly=on $P/vol"
exec 9<>$D
zfs set readonly=on $P/vol
zfs get readonly $P/vol | sed 's/^/  /'
say "dd if=/dev/random bs=1m count=1 >&9"
dd if=/dev/random bs=1m count=1 >&9 2>$W/err; rc=$?
grep -v -e records -e transferred $W/err | sed 's/^/  /'
result $rc $D
exec 9>&-
zfs set readonly=off $P/vol

echo; echo "# 2. a trim through a descriptor that was opened read-only"
fill
say "trimfd <$D"
trimfd <$D 2>&1 | sed 's/^/  /'; rc=${PIPESTATUS[0]}
result "$rc" $D

echo; echo "# 3. the same with the device of a snapshot"
fill
say "zfs snapshot $P/vol@snap; zfs set snapdev=visible $P/vol"
zfs snapshot $P/vol@snap
zfs set snapdev=visible $P/vol
wait_for 100 test -e $D@snap || { echo "RESULT ERROR: no $D@snap"; exit 2; }
zpool sync $P
say "trimfd <$D@snap"
sleep 2	# let the console catch up before the panic
trimfd <$D@snap 2>&1 | sed 's/^/  /'; rc=${PIPESTATUS[0]}
result "$rc" $D@snap

say zpool status $P
zpool status $P | sed 's/^/  /'
wait_for 300 zpool export $P 2>/dev/null
echo
if [ $bad != 0 ]; then echo "RESULT BUG: a read-only volmode=dev zvol was changed"; exit 1; fi
echo "RESULT OK: the write and both trims were refused"
