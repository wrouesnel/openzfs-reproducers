#!/bin/bash
# demo.sh -- wrouesnel/fix-ioctl-ro-bind-mount (Linux).
# A read-only bind mount of a writable dataset is read-only only in its
# mount (MNT_READONLY); the dataset's superblock stays writable.  On master,
# ZFS_IOC_SETDOSFLAGS checks only the superblock, so it changes a file's
# and a directory's DOS flags through the read-only bind mount.  The fix
# refuses it with EROFS, as the kernel does for writes, setxattr and
# (since Linux 5.13) chattr and project IDs through that mount.
#
# The demo makes a file and a directory on a writable dataset, bind mounts
# the dataset read-only on /mnt/robind, shows that the bind mount refuses
# an ordinary write, then sets the hidden and nodump DOS flags through it
# (/demo/dosflags: ZFS_IOC_SETDOSFLAGS on an O_RDONLY descriptor).  The
# flags are read back after the dataset is remounted.  A control file gets
# the same flags through the writable mount, which must work on both builds.
set -u
. /etc/demo-env 2>/dev/null
P=iorobind FS=iorobind/fs B=/mnt/robind H=/demo/dosflags
x() { echo "# $*"; "$@"; }

echo "=== DOS flags through a read-only bind mount ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null), kernel $(uname -r))"
umount $B 2>/dev/null; zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none $P $DEMO_DISK &&
    x zfs create $FS || { echo "RESULT ERROR: pool or dataset create failed"; exit 2; }
M=$(zfs get -H -o value mountpoint $FS)
echo data > $M/file; mkdir $M/dir; echo data > $M/control
mkdir -p $B
x mount --bind $M $B && x mount -o remount,bind,ro $B ||
    { echo "RESULT ERROR: could not make the read-only bind mount"; exit 2; }
echo "# mounts (the dataset rw, the bind mount ro):"
grep -E " ($M|$B) " /proc/mounts
echo "# echo x > $B/newfile    (an ordinary write through the bind mount)"
if out=$( (echo x > $B/newfile) 2>&1 ); then
	echo "RESULT ERROR: the bind mount is not read-only"; exit 2
fi
echo "  -> refused: ${out##*: }"

echo
declare -A BEFORE
for o in file dir; do
	BEFORE[$o]=$($H get $M/$o)
	echo "# $o DOS flags before: ${BEFORE[$o]}"
done
echo
echo "== set hidden,nodump through the READ-ONLY bind mount $B:"
ok=0
for o in file dir; do
	echo "# dosflags set $B/$o hidden nodump"
	$H set $B/$o hidden nodump && ok=$((ok + 1))
done
echo
echo "== control: set hidden,nodump through the WRITABLE mount $M:"
echo "# dosflags set $M/control hidden nodump"
$H set $M/control hidden nodump

echo
x umount $B
x zfs unmount $FS && x zfs mount $FS
echo "== after a remount of the dataset (read from disk):"
changed=0
for o in file dir; do
	a=$($H get $M/$o)
	echo "# $o DOS flags: before ${BEFORE[$o]}  after $a"
	[ "$a" != "${BEFORE[$o]}" ] && changed=$((changed + 1))
done
c=$($H get $M/control)
echo "# control DOS flags: $c"
echo
x zpool status -v $P
x zpool export $P && echo "pool $P exported (on $DEMO_DISK)"
echo
if [[ "$c" != *hidden*nodump* ]]; then
	echo "RESULT ERROR: the control file's flags did not change through the writable mount ($c)"
	exit 2
elif [ $ok -gt 0 ] || [ $changed -gt 0 ]; then
	echo "RESULT BUG: DOS flags changed through a read-only bind mount ($ok/2 ioctls succeeded, $changed/2 objects changed)"
else
	echo "RESULT OK: the read-only bind mount refused the DOS flag changes (EROFS), flags unchanged"
fi
