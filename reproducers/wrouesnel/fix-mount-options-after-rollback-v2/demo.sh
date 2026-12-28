#!/bin/bash
# demo.sh -- a replica that took over becomes read-only again.
#
# A replica has readonly=on and is updated with "zfs receive".  To take over,
# it is made writable with readonly=off, and applications write to it.  On
# master the next "zfs rollback" or "zfs receive -F" makes it read-only again,
# although the property is still off: the module had stored "read-only" when it
# received while the file system was read-only, and restores that.
#
# Steps:
#   1. a pool with a file system and its read-only replica, one update
#   2. the takeover: readonly=off, and a write
#   3. a rollback of the replica, and a write
#   4. readonly=off once more, then an update from the other side with
#      "zfs receive -F", and a write
#   5. for comparison: a temporary "zfs mount -o ro" has to stay in force over a
#      rollback, on both builds
#   6. RESULT BUG if both writes after 3 and 4 failed, RESULT OK if they worked
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store

run() { echo "# $*"; "$@"; }
sh() { echo "# $1"; eval "$1"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; zpool export $P 2> /dev/null; exit 2; }
try() {	# FS: an application writes; sets W
	echo "# echo data >> /$P/$1/file"
	if echo data >> "/$P/$1/file"; then W=works; else W=fails; fi
	echo "   >> the write $W"
}
show() { run zfs get -o name,property,value,source readonly "$P/$1"; }

zpool destroy -f $P 2> /dev/null

step "1. a file system and its read-only replica"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
run zfs create $P/primary || die "could not create $P/primary"
echo "contents" > /$P/primary/file
run zfs snapshot $P/primary@monday || die "snapshot"
sh "zfs send $P/primary@monday | zfs receive -o readonly=on $P/replica" || die "receive"
run zfs snapshot $P/primary@tuesday || die "snapshot"
sh "zfs send -i @monday $P/primary@tuesday | zfs receive $P/replica" || die "receive"
try replica
[ $W = fails ] || die "the replica is writable"

step "2. the replica takes over"
run zfs set readonly=off $P/replica || die "zfs set"
try replica
[ $W = works ] || die "the replica isn't writable after readonly=off"
run zfs snapshot $P/replica@wednesday || die "snapshot"

step "3. later, a rollback"
run zfs rollback $P/replica@wednesday || die "rollback"
show replica
try replica
W3=$W

step "4. readonly=off once more, then zfs receive -F"
run zfs set readonly=off $P/replica || die "zfs set"
try replica
[ $W = works ] || die "the replica isn't writable after readonly=off"
sh "zfs send $P/replica@wednesday | zfs receive $P/primary2" || die "receive"
run zfs snapshot $P/primary2@thursday || die "snapshot"
sh "zfs send -i @wednesday $P/primary2@thursday | zfs receive -F $P/replica" || die "receive -F"
show replica
try replica
W4=$W

step "5. a temporary mount option stays"
run zfs unmount $P/replica || die "unmount"
run zfs mount -o ro $P/replica || die "mount"
run zfs rollback $P/replica@thursday || die "rollback"
show replica
try replica
W5=$W

step "6. result"
note "write after the rollback:          $W3"
note "write after zfs receive -F:        $W4"
note "write with a temporary mount -o ro: $W5 (has to fail)"
zpool export $P
[ $W5 = fails ] || { echo "RESULT ERROR: the temporary option was lost"; exit 2; }
case $W3/$W4 in
fails/fails) echo "RESULT BUG: readonly=off is undone by zfs rollback and zfs receive -F" ;;
works/works) echo "RESULT OK: the replica stays writable" ;;
*) echo "RESULT ERROR: rollback: $W3, receive -F: $W4" ;;
esac
