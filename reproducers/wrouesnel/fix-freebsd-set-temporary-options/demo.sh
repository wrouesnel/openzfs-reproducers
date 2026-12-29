#!/bin/bash
# demo.sh -- FreeBSD: temporary mount options and zfs set of another property
#
# Mounts a file system with a temporary option (zfs mount -o ro, noatime or
# noexec), sets another property, and looks at the options of the mount again.
#
#   Without the fix: zfs set remounts the file system with the values of all
#   properties, and the temporary option is gone.      -> RESULT BUG
#   With the fix: the option is still there.            -> RESULT OK
#
# Setting the property of the option itself overrides it, as zfsprops(7) says.
# That is checked too.
#
# Run as root: /demo/demo.sh (a few seconds).
set -u
P=demo518 M=/demo518
V=${DEMO_DISK:-}
wrong=0 n=0

say() { echo; echo "\$ $*"; }
run() { say "$*"; "$@"; }
result() { echo; echo "$1"; echo; exit "$2"; }
options() { echo "   $(mount | grep " on $M/fs (")"; }
has() { mount | grep " on $M/fs (" | grep -q "$1"; }
# check OPTION SHOWN PROPERTY VALUE: mount with OPTION, set PROPERTY, look for SHOWN
check() {
	echo; echo "== zfs mount -o $1, then zfs set $3=$4"
	zfs unmount $P/fs
	run zfs mount -o "$1" $P/fs || result "RESULT ERROR: can't mount" 2
	options; has "$2" || result "RESULT ERROR: the option $1 wasn't applied" 2
	run zfs set "$3=$4" $P/fs || result "RESULT ERROR: can't set $3" 2
	options; n=$((n + 1))
	if has "$2"; then echo "   $2 is still there, as expected"; else echo "   $2 is GONE"; wrong=$((wrong + 1)); fi
	zfs inherit "$3" $P/fs
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}; $(zfs version 2>/dev/null | tail -1)"
zpool destroy -f $P 2>/dev/null
if [ -z "$V" ]; then mkdir -p /var/tmp/demo518; truncate -s 1g /var/tmp/demo518/vdev; V=/var/tmp/demo518/vdev; fi
run zpool create -f -O mountpoint=$M $P "$V" || result "RESULT ERROR: no pool" 2
run zfs create $P/fs || result "RESULT ERROR: no file system" 2

check ro read-only atime off
say "touch $M/fs/file"
n=$((n + 1))
if touch $M/fs/file 2>&1; then echo "   the file system is writable"; wrong=$((wrong + 1)); else echo "   it is read-only, as expected"; fi
check noatime noatime readonly off
check noexec noexec atime off

echo; echo "== the property of the option itself overrides it"
zfs unmount $P/fs
run zfs mount -o noatime $P/fs; options
run zfs set atime=on $P/fs; options
has noatime && result "RESULT ERROR: atime=on didn't override noatime" 2
echo "   as expected"

run zpool status -x
zpool export $P
[ $wrong = 0 ] && result "RESULT OK: the temporary options were kept in all $n checks" 0
result "RESULT BUG: $wrong of $n checks: setting another property dropped the temporary mount option" 1
