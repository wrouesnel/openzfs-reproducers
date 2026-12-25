#!/bin/bash
# demo.sh -- the two disks of a mirror are each used once without the other.
# When both are connected again, ZFS overwrites what was written to one of them.
#
# 1. A mirror of two disks, with a file on it.
# 2. Disk 2 is unplugged.  Disk 1 is imported alone and gets report.txt.
# 3. Disk 1 is unplugged, disk 2 is plugged in.  It is imported alone and gets
#    photos.txt.  Then the pool is only synced for a while.
# 4. Both disks are plugged in and the pool is imported.
# 5. Each disk is imported alone again: is its file still there?
#
# Unplugging is real: the disk is unbound from its driver and its device node
# goes away.  Release build, all settings at their defaults.  No command fails.
#
# Builds: repro  openzfs/zfs master plus the tests  -> "RESULT BUG: report.txt is gone ..."
#         fixed  the fix branch                     -> "RESULT OK: both disks still have their files ..."
# Run as root:  /demo/demo.sh     under a minute.
set -u
PATH=$PATH:/usr/sbin:/sbin
P=tank M=/run/tank DRV=/sys/bus/virtio/drivers/virtio_blk
read -r D1 D2 _ <<<"$DEMO_DISKS"

run() { echo "# $*"; "$@"; }
must() { run "$@" || die "'$*' failed"; }
step() { echo; echo "== $*"; }
die() { echo "RESULT ERROR: $*"; exit 2; }

# the virtio device behind a disk or a partition
virtio() { local b=${1##*/}; b=${b%%[0-9]*}; basename "$(readlink -f "/sys/block/$b/device")"; }
V1=$(virtio "$D1") V2=$(virtio "$D2")
unplug() { echo "-> unplug $1"; echo "$2" >$DRV/unbind; for _ in $(seq 50); do [ -b "$1" ] || return 0; sleep 0.1; done; die "$1 didn't go away"; }
plug() { echo "-> plug in $1"; echo "$2" >$DRV/bind; for _ in $(seq 50); do [ -b "$1" ] && return 0; sleep 0.1; done; die "$1 didn't come back"; }
show() { zpool status $P | grep -vE '^$|config:|^  pool'; echo "# ls $M"; echo "   $(ls $M | tr '\n' ' ')"; }

[ -n "${DEMO_BUILD:-}" ] && echo "build: $DEMO_BUILD"
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version 2>/dev/null)"
[ -b "$D1" ] || plug "$D1" "$V1"
[ -b "$D2" ] || plug "$D2" "$V2"
zpool destroy -f $P 2>/dev/null

step "1. a mirror of two disks"
must zpool create -f -O mountpoint=$M $P mirror "$D1" "$D2"
echo "the common file" >$M/common.txt
must zpool export $P

step "2. disk 1 is used alone: report.txt is written"
unplug "$D2" "$V2"
must zpool import -d /dev $P
echo "written to disk 1" >$M/report.txt
must zpool export $P

step "3. disk 2 is used alone: photos.txt is written, and the pool stays in use longer"
plug "$D2" "$V2"
unplug "$D1" "$V1"
must zpool import -d /dev $P
echo "written to disk 2" >$M/photos.txt
echo "# zpool sync -f $P   (40 times)"
for _ in $(seq 40); do zpool sync -f $P; done
must zpool export $P

step "4. both disks are connected again"
plug "$D1" "$V1"
must zpool import -d /dev $P
for _ in $(seq 20); do zpool status $P | grep -q 'scan: resilvered' && break; sleep 0.2; done
echo "# zpool status $P"
show
must zpool export $P

step "5. is each file still on its disk?"
have() { # DISK UNPLUG VIRTIO FILE
	unplug "$2" "$3"
	run zpool import -d /dev $P || { echo "   $1 can't be imported"; plug "$2" "$3"; return 1; }
	echo "   files on $1: $(ls $M | tr '\n' ' ')"
	[ -f "$M/$4" ] && [ -f $M/common.txt ]; local r=$?
	zpool export $P; plug "$2" "$3"; return $r; }
have "$D1" "$D2" "$V2" report.txt; a=$?
have "$D2" "$D1" "$V1" photos.txt; b=$?

echo
if [ $a = 0 ] && [ $b = 0 ]; then
	echo "RESULT OK: both disks still have their files, report.txt and photos.txt"
elif [ $a != 0 ] && [ $b = 0 ]; then
	echo "RESULT BUG: report.txt is gone from both disks, with no error"
else
	echo "RESULT ERROR: photos.txt is gone (report.txt: $a, photos.txt: $b)"
	exit 2
fi
