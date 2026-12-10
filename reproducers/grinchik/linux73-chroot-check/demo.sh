#!/bin/bash
# demo.sh -- .zfs/snapshot automount uses a stale mountpoint
# (openzfs/zfs#20154, PR #20210, zfs-2.4.6-staging).
#
# The automount builds "<mountpoint>/.zfs/snapshot/<snap>" for the mount
# helper from a cached mountpoint.  2.4 refreshes that cache only when the
# caller is not chrooted, by comparing its root with init_task's root.
#   - Before Linux 7.3: an automount from a chroot uses the cached path.
#     After the filesystem moved, that path is stale and the automount
#     fails (or mounts somewhere else).
#   - Linux 7.3: init_task has its own root, so every caller looks
#     chrooted.  The cache is never refreshed, and a remount (which empties
#     it) makes every later automount use "/.zfs/snapshot/<snap>" (#20154).
# #20210 gets the path in a taskq thread, whose root is the helper's root.
#
#   pool demo, demo/fs mounted at /mnt/a, file "marker" in it
#   1. snapshot s1, read it at /mnt/a           (fills the cache: /mnt/a)
#   2. remount demo/fs, snapshot s2, read it    (#20154: fails on 7.3)
#   3. bind / at /c, move demo/fs to /c/mnt/b, snapshot s3, and read it
#      from a chroot to /c, where it is /mnt/b  (stale /mnt/a before 7.3)
#
# Builds:
#   bug  openzfs/zfs zfs-2.4.6-staging (the PR's base)
#        -> "RESULT BUG: ..." (step 3 before Linux 7.3; steps 2 and 3 on 7.3)
#   fix  grinchik/zfs linux73-chroot-check (the head of #20210)
#        -> "RESULT OK: ..." (each snapshot read and mounted at its entry)
# Run as root:  /demo/demo.sh       a few seconds.
set -u
P=demo FS=demo/fs A=/mnt/a C=/c B=/mnt/b

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
mounts() {
	echo "## mounts of $FS and its snapshots (/proc/mounts)"
	awk -v d="$FS" '$1 == d || index($1, d "@") == 1 { print "   " $1 " on " $2 }' /proc/mounts
}
dbg() {
	echo "## zfs debug log: automount messages"
	grep -a -E 'automount|zfsctl_snapshot_mount' /proc/spl/kstat/zfs/dbgmsg | tail -3 | sed 's/^/   /'
	[ -n "$(grep -a -E 'automount|zfsctl_snapshot_mount' /proc/spl/kstat/zfs/dbgmsg)" ] || echo "   (none)"
}
# check SNAP SHOWN REAL CMD...: snapshot SNAP, read SHOWN/.zfs/snapshot/SNAP/marker
# with CMD, and check the snapshot got mounted at REAL/.zfs/snapshot/SNAP
FAILS=""
check() {
	local snap=$1 shown=$2 real=$3 out rc at; shift 3
	run zfs snapshot "$FS@$snap" || die "zfs snapshot $FS@$snap"
	echo "# $* cat $shown/.zfs/snapshot/$snap/marker"
	out=$("$@" cat "$shown/.zfs/snapshot/$snap/marker" 2>&1); rc=$?
	echo "   $out"; echo "   (exit status $rc)"
	at=$(awk -v d="$FS@$snap" '$1 == d { print $2 }' /proc/mounts | tr '\n' ' ')
	mounts; dbg
	if [ $rc -eq 0 ] && [ "$out" = marker ] && [ "$at" = "$real/.zfs/snapshot/$snap " ]; then
		echo "-> $snap: read and mounted at $real/.zfs/snapshot/$snap"
	else
		echo "-> $snap: NOT read/mounted at $real/.zfs/snapshot/$snap (mounted at: ${at:-nowhere})"
		FAILS="$FAILS $snap"
	fi
}
unsnap() {
	local m
	for m in $(awk -v d="$FS@" 'index($1, d) == 1 { print $2 }' /proc/mounts); do umount "$m" 2>/dev/null; done
}

echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version)"
echo 1 >/sys/module/zfs/parameters/zfs_dbgmsg_enable
echo 0 >/proc/spl/kstat/zfs/dbgmsg
unset ZFS_MOUNT_HELPER
zpool destroy -f $P 2>/dev/null
mkdir -p $A $B $C

step "setup: pool $P on $DEMO_DISK, $FS mounted at $A"
run zpool create -f -O mountpoint=none $P "$DEMO_DISK" || die "zpool create"
run zfs create -o mountpoint=$A $FS || die "zfs create"
echo marker >$A/marker
mounts

step "1. snapshot s1, read at $A (fills the cached mountpoint)"
check s1 $A $A

step "2. remount $FS (no mntpoint=, as mount -o remount does), snapshot s2"
run mount -o remount,rw $FS $A || die "remount"
check s2 $A $A
unsnap

step "3. move $FS into a chroot ($C is a bind of /); read s3 from inside it"
run mount --bind / $C || die "bind / $C"
run mount --move $A $C$B || die "mount --move $A $C$B"
mounts
check s3 $B $C$B chroot $C

step "end state"
unsnap
mounts
echo "## zpool status $P"; zpool status $P | sed 's/^/   /'
run zfs unmount $FS
run umount $C
run zpool export $P

echo
if [ -z "$FAILS" ]; then
	echo "RESULT OK: every snapshot was read and mounted at its entry (remount, chroot after a move)"
	exit 0
fi
echo "RESULT BUG: snapshot automount used a wrong mountpoint for:$FAILS (s2 = after a remount, s3 = from a chroot after a move)"
exit 1
