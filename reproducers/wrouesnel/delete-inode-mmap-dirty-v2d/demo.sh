#!/bin/bash
# demo.sh -- wrouesnel/delete-inode-mmap-dirty-v2d (Linux, zfs_delete_inode=1).
# Data written through a MAP_SHARED mapping lives only in dirty page-cache
# pages until writeback.  After munmap and close, the file's dentry holds the
# inode's last reference.  With zfs_delete_inode=1, releasing that dentry
# (drop_caches 2 or 3; or, with zfs_delete_dentry=1, just the last close)
# makes zpl_drop_inode() return generic_delete_inode(): iput() evicts the
# inode at once and zpl_evict_inode() -> truncate_setsize(ip, 0) drops the
# dirty pages without writing them.
#
# Each case gets its own file system; each file is 1 MiB.  For every file
# the demo prints its sha256 and what it holds (bytes of 'Z' = the data
# written, 'A' = the old data, NUL) after the write, after the reclaim,
# after sync, and after export/import.  Periodic writeback is stopped for
# the duration (dirty_writeback_centisecs=0, as the branch's ZTS test
# mmap/mmap_delete_inode does), so the window is the same on every run.
#
#   control-write   zfs_delete_inode=1, write(2), close, drop_caches=2
#   control-default zfs_delete_inode=0, mmap write, munmap, close, drop_caches=2
#   mmap-new        zfs_delete_inode=1, mmap write to a new file, drop_caches=2
#   mmap-overwrite  zfs_delete_inode=1, a synced file of 'A', overwritten
#                   with 'Z' through mmap, drop_caches=2
#   mmap-dentry     zfs_delete_inode=1 and zfs_delete_dentry=1, mmap write,
#                   munmap, close; no reclaim at all
#   mmap-unmount    zfs_delete_inode=1, mmap write, munmap, close, then
#                   "zfs unmount" and "zfs mount"; no reclaim, no sync
#   mmap-edquot     zfs_delete_inode=1, 400 synced one-page files of 'A' on a
#                   file system at its refquota, overwritten with 'Z' through
#                   mmap.  The kernel tries to write them back every 10 ms;
#                   that fails (EDQUOT) and the page is dirtied again to be
#                   retried.  Dentries are reclaimed 150 times meanwhile.  A
#                   file whose only page is under writeback right then has no
#                   dirty page.  Then the refquota is removed.
set -u
. /etc/demo-env 2>/dev/null
P=dimm SZ=1048576
PRM=/sys/module/zfs/parameters
x() { echo "# $*"; "$@"; }
par() { echo "$2" >$PRM/$1; echo "# $1=$2"; }
ZSUM=$(head -c $SZ /dev/zero | tr '\000' Z | sha256sum | cut -c1-16)
ASUM=$(head -c $SZ /dev/zero | tr '\000' A | sha256sum | cut -c1-16)
show() {	# FILE STAGE [NAME]: checksum and content
	local f=$1 s z a n sz
	sz=$(stat -c %s "$f" 2>/dev/null) || { printf '    %-16s %-22s MISSING\n' "${f##*/}" "$2"; return; }
	s=$(sha256sum <"$f" | cut -c1-16)
	z=$(tr -d -c Z <"$f" | wc -c) a=$(tr -d -c A <"$f" | wc -c) n=$(tr -d -c '\000' <"$f" | wc -c)
	printf '    %-16s %-22s size=%-8s sha256=%s  Z=%-8s A=%-8s NUL=%s\n' "${f##*/}" "$2" "$sz" "$s" "$z" "$a" "$n"
	echo "${3:-${f##*/}} $2 $s" >>/run/sums
}
status() { echo "# zpool status -v $P"; zpool status -v $P 2>&1 | sed 's/^/    /'; }
stage() {	# STAGE: show every file of the run
	for f in $FILES; do show "$f" "$1"; done
}

echo "=== zfs_delete_inode=1 and dirty MAP_SHARED pages ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build))"
echo "    sha256 of 1 MiB of 'Z' (the data written): $ZSUM   of 'A' (old data): $ASUM"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O mountpoint=/run/$P $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
wb=$(cat /proc/sys/vm/dirty_writeback_centisecs) ex=$(cat /proc/sys/vm/dirty_expire_centisecs)
echo 0 >/proc/sys/vm/dirty_writeback_centisecs
echo 360000 >/proc/sys/vm/dirty_expire_centisecs
echo "# periodic writeback stopped: dirty_writeback_centisecs=0 dirty_expire_centisecs=360000"
: >/run/sums
FILES=
for c in control-write control-default mmap-new mmap-overwrite mmap-dentry mmap-unmount; do
	echo; echo "=============== $c ==============="
	x zfs create $P/$c || { echo "RESULT ERROR: zfs create failed"; exit 2; }
	d=/run/$P/$c f1=$d/f1 f2=$d/f2
	par zfs_delete_inode 0; par zfs_delete_dentry 0
	if [ $c = mmap-overwrite ]; then
		for f in $f1 $f2; do head -c $SZ /dev/zero | tr '\000' A >$f; done
		x zpool sync $P; sync -f $d
		echo "# $f1 and $f2 hold 1 MiB of 'A', on disk"
	fi
	case $c in control-default) ;; *) par zfs_delete_inode 1 ;; esac
	[ $c = mmap-dentry ] && par zfs_delete_dentry 1
	FILES="$f1 $f2"
	for f in $f1 $f2; do
		if [ $c = control-write ]; then
			echo "# write(2) 1 MiB of 'Z' to $f, close"
			head -c $SZ /dev/zero | tr '\000' Z >$f
		else
			echo "# mmap(MAP_SHARED) $f, write 1 MiB of 'Z', munmap, close (no msync)"
			/demo/mmapw $f $SZ Z || { echo "RESULT ERROR: mmapw failed"; exit 2; }
		fi
	done
	echo "# $(grep -E '^Dirty:' /proc/meminfo | tr -s ' ')"
	[ $c = mmap-dentry ] || stage "after-close"
	if [ $c = mmap-unmount ]; then
		x zfs unmount $P/$c && x zfs mount $P/$c || { echo "RESULT ERROR: unmount or mount failed"; exit 2; }
		stage "after-unmount+mount"
	elif [ $c != mmap-dentry ]; then
		x eval "echo 2 > /proc/sys/vm/drop_caches"
		echo "# $(grep -E '^Dirty:' /proc/meminfo | tr -s ' ')"
		stage "after-drop_caches"
	else
		echo "# (no reclaim: zfs_delete_dentry=1 releases the dentry at the last close)"
		stage "after-close"
	fi
	x sync
	stage "after-sync"
	par zfs_delete_inode 0; par zfs_delete_dentry 0
	status
done

echo; echo "=============== mmap-edquot ==============="
N=400 PZ=4096
E=/run/$P/mmap-edquot
pages() {	# STAGE: how many of the one-page files hold only Z, only A
	local z a
	z=$(cat $E/p* | tr -d -c Z | wc -c) a=$(cat $E/p* | tr -d -c A | wc -c)
	echo "    $N one-page files, $1: $((z / PZ)) hold the new data (Z), $((a / PZ)) the old data (A)"
	NEW=$((z / PZ))
}
txq() { awk '$1 == "dmu_tx_quota" { print $3 }' /proc/spl/kstat/zfs/dmu_tx; }
x zfs create $P/mmap-edquot || { echo "RESULT ERROR: zfs create failed"; exit 2; }
par zfs_delete_inode 0; par zfs_delete_dentry 0
echo "# mmap write of 4 KiB of 'A' to each of $N files, sync"
for ((i = 0; i < N; i++)); do /demo/mmapw $E/p$i $PZ A || { echo "RESULT ERROR: mmapw failed"; exit 2; }; done
x sync; x zpool sync $P
x zfs set refquota=$(zfs get -Hpo value referenced $P/mmap-edquot) $P/mmap-edquot
par zfs_delete_inode 1
echo "# mmap write of 4 KiB of 'Z' over each of them, munmap, close"
for ((i = 0; i < N; i++)); do /demo/mmapw $E/p$i $PZ Z || { echo "RESULT ERROR: mmapw failed"; exit 2; }; done
pages "after the writes"
q0=$(txq)
echo "# writeback every 10 ms, and 150 times: echo 2 > /proc/sys/vm/drop_caches; ls -l (looks the files up again)"
echo 1 >/proc/sys/vm/dirty_expire_centisecs
echo 1 >/proc/sys/vm/dirty_writeback_centisecs
# the bug build's first reclaim can free most inodes, so see a failure first
for ((i = 0; i < 300; i++)); do [ "$(txq)" -gt "$q0" ] && break; sleep 0.1; done
[ "$(txq)" -gt "$q0" ] || { echo "RESULT ERROR: writeback didn't fail"; exit 2; }
for ((i = 0; i < 150; i++)); do echo 2 >/proc/sys/vm/drop_caches; ls -l $E >/dev/null; done
echo 0 >/proc/sys/vm/dirty_writeback_centisecs
echo 360000 >/proc/sys/vm/dirty_expire_centisecs
q1=$(txq)
echo "    writebacks that failed with EDQUOT before and meanwhile: $((q1 - q0))"
pages "after the reclaims"
x zfs set refquota=none $P/mmap-edquot
x sync
pages "refquota removed, after sync"
par zfs_delete_inode 0
status

echo; echo "=============== export/import ==============="
x zpool export $P
x zpool import -d /dev $P || { echo "RESULT ERROR: zpool import failed"; exit 2; }
status
for c in control-write control-default mmap-new mmap-overwrite mmap-dentry mmap-unmount; do
	echo "  $c:"
	FILES="/run/$P/$c/f1 /run/$P/$c/f2"
	for f in $FILES; do
		show "$f" after-export/import "$c:${f##*/}"
	done
done
echo "  mmap-edquot:"
pages after-export/import
echo $wb >/proc/sys/vm/dirty_writeback_centisecs
echo $ex >/proc/sys/vm/dirty_expire_centisecs
x zpool export $P

echo
# every file of every case must read as 'Z' after export/import
bad= ctl=
while read -r name stage sum; do
	case $name in *:*) ;; *) continue ;; esac
	c=${name%%:*}
	[ "$sum" = "$ZSUM" ] && continue
	what=lost; [ "$sum" = "$ASUM" ] && what="old data back"
	case $c in control-*) ctl="$ctl $name($what)" ;; *) bad="$bad $name($what)" ;; esac
done </run/sums
[ "$NEW" = $N ] || bad="$bad mmap-edquot:$((N - NEW))-of-$N-files(old data back)"
if [ -n "$ctl" ]; then
	echo "RESULT ERROR: a control case lost data:$ctl"; exit 2
elif [ -n "$bad" ]; then
	echo "RESULT BUG: zfs_delete_inode=1 discarded data written through MAP_SHARED mappings:$bad (after export/import; write(2) and zfs_delete_inode=0 intact)"
else
	echo "RESULT OK: zfs_delete_inode=1 kept the data written through MAP_SHARED mappings: every file reads 1 MiB of 'Z' after export/import (new file, overwrite, zfs_delete_dentry=1, unmount), and so do all $N files whose writeback failed with EDQUOT"
fi
