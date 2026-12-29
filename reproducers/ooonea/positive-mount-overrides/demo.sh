#!/bin/bash
# demo.sh -- FreeBSD: is the mount option nosuid applied on ZFS? (openzfs/zfs #19674)
#
# zfsprops(7) lists suid/nosuid as the mount options for the setuid property.
# A mount option is temporary: it wins over the property for that mount, and
# "zfs get" shows it as temporary.
#
#   1. a control: tmpfs mounted with nosuid.  A set-id program that uid 65534
#      starts there keeps uid 65534.
#   2. a ZFS file system with setuid=on (the default), mounted with nosuid by
#      zfs mount and by mount(8).  The same program again.
#   3. the other direction: setuid=off and the mount option suid.
#
#   before #19674:  the option is accepted, but not applied     -> RESULT BUG
#   with #19674:    the option is applied, for that mount only  -> RESULT OK
# /demo/showuid prints its effective uid; /demo/as65534 starts a program as
# uid 65534.  Run as root: /demo/demo.sh (a few seconds).
set -u
P=demo517 M=/demo517 L=/demo517l T=/demo517t
V=${DEMO_DISK:-}
bad=0

say() { echo; echo "\$ $*"; }
run() { say "$*"; "$@"; }
result() { echo; echo "$1"; echo; exit "$2"; }
# check DIR WANT: the uid that the set-id program gets there
check() {
	local u
	say "as65534 $1/showuid"
	u=$(/demo/as65534 "$1/showuid"); echo "effective uid $u"
	if [ "$u" = "$2" ]; then echo "   as expected"; else echo "   EXPECTED $2"; bad=$((bad + 1)); fi
}
options() { mount | grep " $1 "; }

echo "# $(uname -sr); module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${DEMO_BUILD:-?}"
zpool destroy -f $P 2>/dev/null
if [ -z "$V" ]; then mkdir -p /var/tmp/demo517; truncate -s 1g /var/tmp/demo517/vdev; V=/var/tmp/demo517/vdev; fi
mkdir -p $L $T

echo; echo "== 1. control: tmpfs with nosuid"
run mount -t tmpfs -o nosuid tmpfs $T || result "RESULT ERROR: tmpfs can't be mounted" 2
cp /demo/showuid $T/ && chmod 4755 $T/showuid
options $T; check $T 65534
umount $T
[ $bad = 0 ] || result "RESULT ERROR: the control failed" 2

echo; echo "== 2. ZFS, setuid=on, mounted with nosuid"
run zpool create -f -O mountpoint=$M $P "$V" || result "RESULT ERROR: no pool" 2
run zfs create $P/fs || result "RESULT ERROR: no file system" 2
cp /demo/showuid $M/fs/ && chmod 4755 $M/fs/showuid
echo; echo "   without an option:"; check $M/fs 0
zfs unmount $P/fs
run zfs mount -o nosuid $P/fs || result "RESULT ERROR: zfs mount failed" 2
options $M/fs; check $M/fs 65534
run zfs get setuid $P/fs
zfs unmount $P/fs; zfs set mountpoint=legacy $P/fs
run mount -t zfs -o nosuid $P/fs $L || result "RESULT ERROR: mount failed" 2
options $L; check $L 65534
run zfs get setuid $P/fs
umount $L

echo; echo "== 3. ZFS, setuid=off, mounted with suid"
run zfs set setuid=off $P/fs
run mount -t zfs -o suid $P/fs $L || result "RESULT ERROR: mount failed" 2
options $L; check $L 0
run zfs get setuid $P/fs
umount $L
echo; echo "   and without an option again:"
mount -t zfs $P/fs $L; check $L 65534
umount $L

run zpool status -x
zpool export $P
if [ $bad = 0 ]; then
	result "RESULT OK: suid and nosuid were applied, for that mount only" 0
fi
result "RESULT BUG: $bad of 3 mounts with suid or nosuid ignored the option" 1
