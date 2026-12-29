#!/bin/bash
# demo.sh -- mount options that change under a mounted file system.
#
# exec is a property that is a mount option.  "zfs receive", "zfs rename -u"
# and a "zfs set" that fails for another property can change it.  "zfs get"
# shows the new value at once.  On Linux, without the fix, a file system that
# is mounted keeps its old mount options until it is mounted again.
#
# Steps:
#   1. a source, a mounted replica of it, and two other file systems
#   2. zfs receive -o exec=off into the replica
#   3. zfs rename -u of a file system to a parent with exec=off
#   4. zfs set exec=off together with a reservation that can't be set
#   5. RESULT BUG if none of the three took effect, RESULT OK if all did
# After each of 2 to 4: what "zfs get" says, whether a program in the file
# system runs, and the same after a new mount.
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; zpool export $P 2> /dev/null; exit 2; }
flags() { awk -v d="$1" '$5 == d { print $6 }' /proc/self/mountinfo; }
see() {	# DIR: sets R to whether exec is in force
	note "mount options of $1: $(flags "$1")"
	if "$1/true" 2> /dev/null; then R=on; else R=off; fi
	note "a program in it:     $([ $R = on ] && echo runs || echo "doesn't run")"
}
again() {	# FS: mount it again
	note "mounted again:"
	run zfs unmount "$1" || die "unmount"
	run zfs mount "$1" || die "mount"
	see "$(zfs get -H -o value mountpoint "$1")"
	[ $R = off ] || die "exec=off isn't in force after a new mount"
}

zpool destroy -f $P 2> /dev/null

step "1. a source, a replica, and two other file systems"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
for f in data old old/moved new other; do run zfs create $P/$f || die "zfs create"; done
for d in data old/moved other; do cp "$(type -P true)" /$P/$d/ || die "cp"; done
run zfs snapshot $P/data@1 || die "snapshot"
echo "# zfs send $P/data@1 | zfs receive $P/replica"
zfs send $P/data@1 | zfs receive $P/replica || die "receive"
run zfs snapshot $P/data@2 || die "snapshot"
for d in old/moved other; do see /$P/$d; [ $R = on ] || die "unexpected start"; done
# A program that runs in the replica would modify it (its access time).
note "mount options of /$P/replica: $(flags /$P/replica)"

step "2. zfs receive -o exec=off"
echo "# zfs send -i @1 $P/data@2 | zfs receive -o exec=off $P/replica"
zfs send -i @1 $P/data@2 | zfs receive -o exec=off $P/replica || die "receive"
run zfs get -o name,property,value,source exec $P/replica
see /$P/replica
R2=$R
again $P/replica

step "3. zfs rename -u to a parent with exec=off"
run zfs set exec=off $P/new || die "zfs set"
run zfs rename -u $P/old/moved $P/new/moved || die "rename"
run zfs get -o name,property,value,source exec $P/new/moved
see /$P/old/moved
R3=$R
again $P/new/moved

step "4. zfs set exec=off with a reservation that is larger than the pool"
run zfs set exec=off reservation=100T $P/other && die "the reservation was set"
run zfs get -o name,property,value,source exec,reservation $P/other
see /$P/other
R4=$R
again $P/other

step "5. result: exec before the new mount (off is right)"
note "after the receive:   $R2"
note "after the rename:    $R3"
note "after the zfs set:   $R4"
cd /; zpool export $P
case "$R2 $R3 $R4" in
"on on on") echo "RESULT BUG: the mounted file systems keep their old mount options until they are mounted again" ;;
"off off off") echo "RESULT OK: the mounted file systems have the new mount options at once" ;;
*) echo "RESULT ERROR: only some took effect: $R2 $R3 $R4" ;;
esac
