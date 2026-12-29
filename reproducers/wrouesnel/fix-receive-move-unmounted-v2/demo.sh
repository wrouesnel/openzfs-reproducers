#!/bin/bash
# demo.sh -- a replication stream moves a file system, and leaves it unmounted.
#
# If a file system was moved to another parent at the source, the next
# incremental "zfs receive -F" moves it at the replica too.  It unmounts the
# file system and its children for that.  Without the fix, they stay unmounted
# if they have a mountpoint of their own or a legacy one, with exit status 0.
#
# Steps:
#   1. a source and its replica; at the replica, one file system has its own
#      mountpoint, and its child is a legacy one, mounted with mount(8)
#   2. the file system is moved at the source, and an incremental replication
#      stream is received
#   3. RESULT BUG if both are unmounted after that, RESULT OK if both are
#      mounted where they were, with the new data
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; zpool export $P 2> /dev/null; exit 2; }
where() { awk -v d="$1" '$1 == d && $3 == "zfs" { print $2 }' /proc/self/mounts; }
see() {	# DATASET DIR TEXT: sets R
	if [ "$(where "$1")" = "$2" ] && [ "$(cat "$2/file" 2> /dev/null)" = "$3" ]; then
		note "$1 is mounted at $2, its file says \"$3\""; R=mounted
	elif [ -z "$(where "$1")" ]; then
		note "$1 isn't mounted: no $2/file"; R=unmounted
	else
		note "$1 is mounted at $(where "$1")"; R=unexpected
	fi
}

zpool destroy -f $P 2> /dev/null

step "1. a source and its replica"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
for f in src src/a src/b src/a/home src/a/home/mail; do run zfs create $P/$f || die "zfs create"; done
echo old > /$P/src/a/home/file; echo old > /$P/src/a/home/mail/file
run zfs snapshot -r $P/src@1
echo "# zfs send -R $P/src@1 | zfs receive $P/dst"
zfs send -R $P/src@1 | zfs receive $P/dst || die "the first receive"
note "at the replica, home has its own mountpoint, and mail is legacy:"
mkdir -p /mail
run zfs set mountpoint=/home2 $P/dst/a/home || die "mountpoint"
run zfs set mountpoint=legacy $P/dst/a/home/mail || die "legacy"
[ -z "$(where $P/dst/a/home/mail)" ] || die "still mounted"
run mount -t zfs $P/dst/a/home/mail /mail || die "mount"
see $P/dst/a/home /home2 old; [ $R = mounted ] || die "unexpected start"
see $P/dst/a/home/mail /mail old; [ $R = mounted ] || die "unexpected start"

step "2. home moves from a to b at the source, and the replica follows"
run zfs rename $P/src/a/home $P/src/b/home || die "zfs rename"
echo new > /$P/src/b/home/file; echo new > /$P/src/b/home/mail/file
run zfs snapshot -r $P/src@2
echo "# zfs send -R -i @1 $P/src@2 | zfs receive -F $P/dst"
zfs send -R -i @1 $P/src@2 | zfs receive -F $P/dst || die "the receive failed"
note "exit status 0"
run zfs list -r -t snapshot -o name $P/dst/b
zfs list $P/dst/b/home/mail@2 > /dev/null || die "the snapshots didn't arrive"

step "3. result"
run zfs get -r -t filesystem -o name,property,value mountpoint,mounted $P/dst/b/home
see $P/dst/b/home /home2 new; H=$R
see $P/dst/b/home/mail /mail new; M=$R
cd /; umount /mail 2> /dev/null; zpool export $P
case "$H $M" in
"unmounted unmounted") echo "RESULT BUG: the receive moved the file systems and left them unmounted" ;;
"mounted mounted") echo "RESULT OK: the receive moved the file systems, and they are still mounted" ;;
*) echo "RESULT ERROR: home is $H, mail is $M" ;;
esac
