#!/bin/bash
# demo.sh -- zfs receive exits with 1 although everything arrived.
#
# If a file system with children was moved below a new parent at the source,
# the next incremental "zfs receive -F" moves it at the replica too.  Without
# the fix, the receive then sets the properties of the children's older
# snapshots with their old names.  That fails, so it prints an error and exits
# with 1, although every file system and snapshot was received.
#
# Steps:
#   1. a source and its replica
#   2. at the source, "home" is moved below the new "users", and a property of
#      an older snapshot is changed
#   3. an incremental replication stream is received
#   4. RESULT BUG if the receive fails although all snapshots arrived, RESULT OK
#      if it succeeds without a message, and the property has arrived as well
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; zpool export $P 2> /dev/null; exit 2; }
snaps() { zfs list -r -H -t snapshot -o name,guid "$1" | sed "s|^$1||" | sort; }

zpool destroy -f $P 2> /dev/null

step "1. a source and its replica"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
for f in src src/home src/home/mail; do run zfs create $P/$f || die "zfs create"; done
run zfs snapshot -r $P/src@1
run zfs set backup:state=old $P/src/home/mail@1 || die "zfs set"
echo "# zfs send -R $P/src@1 | zfs receive $P/dst"
zfs send -R $P/src@1 | zfs receive $P/dst || die "the first receive"

step "2. home moves below a new file system at the source"
run zfs create $P/src/users || die "zfs create"
run zfs rename $P/src/home $P/src/users/home || die "zfs rename"
run zfs set backup:state=new $P/src/users/home/mail@1 || die "zfs set"
run zfs snapshot -r $P/src@2

step "3. the replica follows"
echo "# zfs send -R -i @1 $P/src@2 | zfs receive -F $P/dst"
zfs send -R -i @1 $P/src@2 | zfs receive -F $P/dst 2> /run/recv.err; rc=$?
cat /run/recv.err
note "exit status of zfs receive: $rc"

step "4. result"
run zfs list -r -t snapshot -o name,backup:state $P
snaps $P/src > /run/src; snaps $P/dst > /run/dst
if diff /run/src /run/dst; then all=yes; else all=no; fi
note "all snapshots of the source are at the replica: $all"
prop=$(zfs get -H -o value backup:state $P/dst/users/home/mail@1)
note "backup:state of $P/dst/users/home/mail@1: $prop (at the source: new)"
msg=no; [ -s /run/recv.err ] && msg=yes
run zpool status -x
zpool export $P
case "$all $rc $msg $prop" in
"yes 1 yes old") echo "RESULT BUG: zfs receive failed with exit status 1, although all snapshots arrived" ;;
"yes 0 no new") echo "RESULT OK: zfs receive succeeded, and the snapshots and the property arrived" ;;
*) echo "RESULT ERROR: all snapshots: $all, exit status: $rc, message: $msg, property: $prop" ;;
esac
