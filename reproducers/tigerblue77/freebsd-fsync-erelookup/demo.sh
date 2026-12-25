#!/bin/bash
# demo.sh -- tigerblue77/freebsd-fsync-erelookup (openzfs/zfs#20024): on FreeBSD, the pool
# cache file is written and then removed again if it is the first file in a new directory
# on UFS with soft updates.  VOP_FSYNC() returns ERELOOKUP there, which asks the caller to
# retry.  ZFS takes it for an error, removes the file it has just written, posts
# ereport.fs.zfs.config_cache_write and tries again 300 seconds later.
#
#   1. UFS with soft updates on the first disk, a directory for the second one's pool;
#   2. in a new directory each time: zpool create -o cachefile=DIR/zpool.cache.  Is the
#      file there, and was the event posted?
#   3. the same with zpool set cachefile= on an existing pool;
#   4. UFS without soft updates, for comparison.
#   repro (master, where the PR branched off): the file is missing   -> RESULT BUG
#   fixed (the PR head): every file is there, no event               -> RESULT OK
# Run as root: /demo/demo.sh   (a few seconds)
set -u
export PATH=$PATH:/sbin:/usr/sbin
P=tank
read -r D1 D2 _ <<<"${DEMO_DISKS:-}"
M=/var/run/ufs
bad=0 good=0 ctl=0

run() { echo "# $*"; "$@"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
[ -n "${D2:-}" ] || die "needs two disks (DEMO_DISKS)"

look() { # cache file: is it there, is the event posted?
	local ev; ev=$(zpool events | grep -c config_cache_write)
	if [ -s "$1" ]; then
		echo "  -> $1: there, $(stat -f %z "$1") bytes; config_cache_write events: $ev"
		[ "$ev" = 0 ]
	else
		echo "  -> $1: MISSING; config_cache_write events: $ev"
		return 1
	fi
}

echo "# $(uname -sr); module $(sysctl -n vfs.zfs.version.module 2>/dev/null); build ${DEMO_BUILD:-?}"
zpool destroy -f $P 2>/dev/null
umount $M 2>/dev/null
mkdir -p $M || die "mkdir $M"

echo; echo "== 1. UFS with soft updates"
echo "# newfs -U $D1"; newfs -U "$D1" >/dev/null || die newfs
run mount "$D1" $M || die mount
mount | grep " $M " | sed 's/^/  /'

echo; echo "== 2. zpool create, with the cache file in a new directory"
for i in 1 2 3; do
	zpool events -c >/dev/null
	run mkdir $M/new$i
	run zpool create -f -o cachefile=$M/new$i/zpool.cache $P "$D2" || die "zpool create"
	if look $M/new$i/zpool.cache; then good=$((good + 1)); else bad=$((bad + 1)); fi
	zpool destroy $P
done

echo; echo "== 3. zpool set cachefile, to a file in a new directory"
zpool create -f -o cachefile=none $P "$D2" || die "zpool create"
zpool events -c >/dev/null
run mkdir $M/new4
run zpool set cachefile=$M/new4/zpool.cache $P
if look $M/new4/zpool.cache; then good=$((good + 1)); else bad=$((bad + 1)); fi
echo "the same again: the directory isn't new any more"
zpool set cachefile=none $P; zpool events -c >/dev/null
run zpool set cachefile=$M/new4/zpool.cache $P
look $M/new4/zpool.cache
zpool destroy $P
run umount $M || die umount

echo; echo "== 4. for comparison: UFS without soft updates"
echo "# newfs -u $D1"; newfs -u "$D1" >/dev/null || die newfs
run mount "$D1" $M || die mount
zpool events -c >/dev/null
run mkdir $M/new
run zpool create -f -o cachefile=$M/new/zpool.cache $P "$D2" || die "zpool create"
look $M/new/zpool.cache && ctl=1
zpool destroy $P; umount $M

echo
if [ $ctl = 0 ]; then
	echo "RESULT ERROR: the comparison without soft updates failed"; exit 2
elif [ $bad = 4 ]; then
	echo "RESULT BUG: the cache file is missing in 4 of 4 new directories"; exit 1
elif [ $good = 4 ]; then
	echo "RESULT OK: the cache file is there in 4 of 4 new directories"; exit 0
fi
echo "RESULT BUG: the cache file is missing in $bad of 4 new directories"; exit 1
