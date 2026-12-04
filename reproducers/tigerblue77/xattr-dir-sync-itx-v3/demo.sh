#!/bin/bash
# demo.sh -- openzfs/zfs#20093 (@tigerblue77): xattrs kept as files of the
# hidden xattr directory are not carried by fsync() of their owner.
# Their TX_MKXATTR/TX_CREATE records are sync itxs, but the value's
# TX_TRUNCATE/TX_WRITE are async itxs of the xattr file's own object, and
# fsync(owner) = zil_commit(owner) promotes only the owner's async itxs.
#
# Each case: a fresh pool on file vdevs (main + slog) on the run disk, the
# ZIL header synced, `zpool freeze` (from here on only log blocks reach the
# vdevs), setfattr, fsync(2) of the OWNER only, the log records zdb sees,
# then a crash image (a copy of the vdevs while the pool is imported: what a
# power cut right after the fsync leaves), export, import of the copy
# (replays the log), and the value read back.
#
#   dir-new           xattr=dir, a new xattr
#   dir-overwrite     xattr=dir, a new value for an xattr already on disk
#   dir-acl           xattr=dir, acltype=posix: setfacl (the ACL is an xattr)
#   sa-big            xattr=sa (the default), a 53 KiB value: too big for the
#                     SA, so it goes to the xattr directory
#   sa-big-overwrite  xattr=sa, a 53 KiB value replacing a small one in the
#                     SA (the SA removal IS logged on the owner)
#   sa-small          xattr=sa, a small value in the SA (control: logged on
#                     the owner, survives on both builds)
set -u
. /etc/demo-env 2>/dev/null
P=xd93 M=/var/tmp/xd93 F=/demo/fsyncf
x() { echo "# $*"; "$@" 2>&1; }
status() { echo "# zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/    /'; }
desc() {	# VALUE: short form
	if [ ${#1} -le 40 ]; then printf "'%s'" "$1"
	else printf '%s bytes, sha256 %s' "${#1}" "$(printf %s "$1" | sha256sum | cut -c1-16)"; fi
}

echo "=== openzfs/zfs#20093: xattr directory xattrs after fsync(owner) and a crash ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build))"
zpool export -a 2>/dev/null
umount $M 2>/dev/null; mkdir -p $M
mke2fs -q -F -j -b 4096 -m 0 "$DEMO_DISK" >/dev/null 2>&1 && mount -t ext4 "$DEMO_DISK" $M ||
    { echo "RESULT ERROR: no file system on $DEMO_DISK"; exit 2; }
BIG=$(head -c 40000 /dev/urandom | base64 -w0)	# 53336 bytes > 32 KiB
declare -A RES
CASES="dir-new dir-overwrite dir-acl sa-big sa-big-overwrite sa-small"
for c in $CASES; do
	echo; echo "=============== $c ==============="
	rm -rf $M/live $M/crash; mkdir -p $M/live $M/crash
	truncate -s 256M $M/live/vdev; truncate -s 128M $M/live/ldev
	xa=dir; case $c in sa-*) xa=sa ;; esac
	x zpool create -f -o cachefile=none -O mountpoint=/run/$P $P $M/live/vdev log $M/live/ldev ||
	    { echo "RESULT ERROR: zpool create failed"; exit 2; }
	x zfs create -o xattr=$xa -o acltype=posix -o compression=off $P/fs || { echo "RESULT ERROR: zfs create"; exit 2; }
	f=/run/$P/fs/file
	dd if=/dev/urandom of=$f bs=4k count=1 status=none
	old= want=NEWVALUE-0123456789
	case $c in
	dir-overwrite) old=OLDVALUE-0123456789 ;;
	sa-big-overwrite) old=OLDVALUE-small ;;
	esac
	case $c in sa-big*) want=$BIG ;; esac
	if [ -n "$old" ]; then
		setfattr -n user.t -v "$old" $f
		echo "# user.t = $(desc "$old"), on disk before the freeze"
	fi
	# the ZIL header on disk before the freeze (slog_replay_fs_001 pattern)
	dd if=/dev/zero of=/run/$P/fs/sync conv=fdatasync,fsync bs=1 count=1 status=none
	x zpool sync $P
	x zpool freeze $P
	if [ $c = dir-acl ]; then
		x setfacl -m u:12345:r-- $f
		echo "# getfacl: $(getfacl -cpn $f 2>&1 | paste -sd' ' -)"
	else
		echo "# setfattr -n user.t -v $(desc "$want") $f"
		setfattr -n user.t -v "$want" $f || { echo "RESULT ERROR: setfattr failed"; exit 2; }
	fi
	echo "# fsync(2) of the owner only: $F $f"
	$F $f || { echo "RESULT ERROR: fsync failed"; exit 2; }
	echo "# the log after the fsync (zdb -ivv $P/fs):"
	zdb -ivv $P/fs 2>&1 | grep -E 'TX_[A-Z_]+ +len' | sed 's/^ */    /'
	echo "# crash image: copy the vdevs while the pool is imported (no sync: that would commit the whole log)"
	cp --sparse=always $M/live/vdev $M/live/ldev $M/crash/
	x zpool export $P
	echo "# import the crash image (replays the log)"
	x zpool import -f -d $M/crash $P || { echo "RESULT ERROR: import of the crash image failed"; exit 2; }
	status
	if [ $c = dir-acl ]; then
		a=$(getfacl -cpn $f 2>&1 | paste -sd' ' -)
		echo "# after replay: getfacl: $a"
		case "$a" in *user:12345:r--*) RES[$c]=OK ;; *) RES[$c]="ACL lost ($a)" ;; esac
	else
		v=$(getfattr --absolute-names --only-values -n user.t $f 2>/run/gf.err); rc=$?
		if [ $rc != 0 ]; then got="error: $(cat /run/gf.err)"
		else got=$(desc "$v"); fi
		echo "# after replay: user.t = $got   (fsynced: $(desc "$want"))"
		if [ $rc = 0 ] && [ "$v" = "$want" ]; then RES[$c]=OK
		elif [ $rc = 0 ] && [ -n "$old" ] && [ "$v" = "$old" ]; then RES[$c]="old value $(desc "$old")"
		else RES[$c]="lost ($got)"; fi
	fi
	echo "# names: $(getfattr --absolute-names -d -m - $f 2>&1 | grep -v '^#' | cut -d= -f1 | tr '\n' ' ')"
	echo "# $c: ${RES[$c]}"
	x zpool export $P
done
umount $M

echo; echo "=============== summary ==============="
bad=
for c in $CASES; do
	echo "  $c: ${RES[$c]}"
	[ "${RES[$c]}" = OK ] || bad="$bad $c: ${RES[$c]};"
done
if [ "${RES[sa-small]}" != OK ]; then
	echo "RESULT ERROR: the control (sa-small, a value in the SA) did not survive the replay either"; exit 2
elif [ -n "$bad" ]; then
	echo "RESULT BUG: xattrs fsync()ed before the crash are lost after replay:${bad%;}"
else
	echo "RESULT OK: every xattr fsync()ed before the crash has its value after replay (xattr=dir new, overwrite, POSIX ACL; xattr=sa 53 KiB new and replacing an SA value)"
fi
