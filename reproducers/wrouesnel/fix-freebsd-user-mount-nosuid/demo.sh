#!/bin/bash
# demo.sh -- FreeBSD: is a file system that a non-root user mounts nosuid?
#
# With vfs.usermount=1, FreeBSD makes each mount by an unprivileged user
# nosuid. Root creates a file system and delegates `mount` to a user, the
# user mounts it, and the demo looks at the options in mount(8).
# The user is demouser, uid 65534; /demo/as65534 starts a program as that uid.
#
#   Without the fix: with setuid=on, ZFS clears the flag.   -> RESULT BUG
#   With the fix: the mount is nosuid.                      -> RESULT OK
#
# Run as root: /demo/demo.sh (a few seconds).
set -u
P=demo520 M=/demo520 U=demouser
V=${DEMO_DISK:-}
wrong=0 n=0

say() { echo; echo "$1 $2"; }
run() { say "#" "$*"; "$@"; }
result() { sysctl vfs.usermount=0 > /dev/null; echo; echo "$1"; echo; exit "$2"; }
options() { mount | grep "^$P/fs on "; }
# check WHO SETUID EXPECTED
check() {
	echo; echo "== mounted by $1, setuid=$2: expect $3"
	zfs set "setuid=$2" $P/fs
	if [ "$1" = root ]; then run zfs mount $P/fs
	else say "\$" "zfs mount $P/fs"; /demo/as65534 "$(command -v zfs)" mount $P/fs; fi || result "RESULT ERROR: can't mount" 2
	echo "   $(options)"; n=$((n + 1))
	if options | grep -q ", nosuid"; then is=nosuid; else is=suid; fi
	if [ $is = "$3" ]; then echo "   as expected"; else echo "   it is NOT $3"; wrong=$((wrong + 1)); fi
	zfs unmount $P/fs
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}; $(zfs version 2>/dev/null | tail -1)"
if [ -d /demo/etc ]; then cp /demo/etc/* /etc/; fi # the image has no other users
id $U > /dev/null 2>&1 || pw useradd $U -o -u 65534 -g nobody -d /nonexistent -s /usr/sbin/nologin || result "RESULT ERROR: no user" 2
zpool destroy -f $P 2>/dev/null
if [ -z "$V" ]; then mkdir -p /var/tmp/demo520; truncate -s 1g /var/tmp/demo520/vdev; V=/var/tmp/demo520/vdev; fi
run sysctl vfs.usermount=1
run zpool create -f -O mountpoint=none $P "$V" || result "RESULT ERROR: no pool" 2
mkdir -p $M/fs && chown $U $M/fs
run zfs create -o canmount=noauto -o mountpoint=$M/fs $P/fs || result "RESULT ERROR: no file system" 2
run zfs allow $U mount $P/fs || result "RESULT ERROR: can't delegate" 2

check root on suid
check $U off nosuid
[ $wrong = 0 ] || result "RESULT ERROR: a mount that isn't about the bug is wrong" 2
check $U on nosuid

run zpool status -x
zpool export $P
[ $wrong = 0 ] && result "RESULT OK: the file system that $U mounted is nosuid" 0
result "RESULT BUG: the file system that $U mounted isn't nosuid" 1
