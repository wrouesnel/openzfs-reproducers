#!/bin/bash
# demo.sh -- bug #457: a failed O_DIRECT write loses the earlier, fsynced
# write to the same block.
#
#   1. a file with contents A, synced
#   2. block 1 := B with write(2) and fsync(2); both succeed
#   3. in the same txg, device writes fail (zinject) and an O_DIRECT write of
#      C to block 1 fails with EIO; the fault is removed
#   4. what does block 1 hold: at once, after the txg synced, after an
#      export and import?
#
# dmu_write_direct() used to drop the block's dirty record, with B, before
# it issued the write.  When the write failed nothing was left but the
# block's last synced contents, A.
#   bug: block 1 is A again, although fsync(2) succeeded -> RESULT BUG
#   fix: block 1 is B at every step                      -> RESULT OK
# The same happens to block 2, changed with an earlier O_DIRECT write.
#
# Run as root: /demo/demo.sh, about 5 s.  Pool demo457 on the run disk
# $DEMO_DISK, or on /var/tmp/demo457/vdev.  Exported at the end.
set -u
D=/var/tmp/demo457; P=demo457; Z=/sys/module/zfs/parameters
V=${DEMO_DISK:-$D/vdev}; BS=131072
zinject -c all >/dev/null 2>&1
zpool destroy -f $P 2>/dev/null; rm -rf $D; mkdir -p $D
[ -n "${DEMO_DISK:-}" ] || truncate -s 1G $V
old_tt=$(cat $Z/zfs_txg_timeout); echo 600 >$Z/zfs_txg_timeout
die() { echo "RESULT ERROR: $*"; zinject -c all >/dev/null; echo "$old_tt" >$Z/zfs_txg_timeout; exit 2; }
zpool create -f -o cachefile=none -O recordsize=128k -O compression=off \
    -O atime=off $P $V && [ -d /$P ] || die "could not create pool $P on $V"
F=/$P/file
opentxg() { awk '$3 == "O" { t = $1 } END { print t }' /proc/spl/kstat/zfs/$P/txgs; }
block() { # NUMBER: what the block holds
	dd if=$F of=$D/b bs=$BS skip=$1 count=1 status=none 2>$D/err || { cat $D/err; return; }
	case $(tr -d "$(printf '\n')" <$D/b | head -c 1; tr -d 'ABC\000' <$D/b | wc -c) in
	A0) echo A ;; B0) echo B ;; C0) echo C ;; 0) echo zeros ;; *) echo mixed ;;
	esac
}
for c in A B C; do tr '\0' $c </dev/zero | head -c $((4 * BS)) >$D/$c; done

# With fsync: the first fsync(2) creates the ZIL, which syncs the txg.
echo "1. write A to blocks 0-3 of $F, fsync, and sync the pool"
dd if=$D/A of=$F bs=$BS conv=fsync status=none; zpool sync $P
t1=$(opentxg)
echo "2. txg $t1: block 1 := B with write() + fsync(); block 2 := B with O_DIRECT"
dd if=$D/B of=$F bs=$BS seek=2 count=1 conv=notrunc oflag=direct status=none || die "direct write"
dd if=$D/B of=$F bs=$BS seek=1 count=1 conv=notrunc,fsync status=none || die "write + fsync"
echo "   all succeeded: block 1 = $(block 1) (fsynced), block 2 = $(block 2)"
echo "3. device writes fail; O_DIRECT write of C to each of these blocks:"
zinject -d $V -e io -T write $P >/dev/null || die zinject
n=0
for b in 1 2; do
	if dd if=$D/C of=$F bs=$BS seek=$b count=1 conv=notrunc oflag=direct status=none 2>$D/err; then
		echo "   block $b: succeeded"
	else
		echo "   block $b: $(sed 's/.*: //' $D/err)"; grep -q 'Input/output error' $D/err && n=$((n + 1))
	fi
done
zinject -c all >/dev/null
t2=$(opentxg)
[ $n = 2 ] || die "the direct writes did not fail with EIO"
[ "$t1" = "$t2" ] || die "the txg changed ($t1, $t2)"
echo "   fault removed; still txg $t2"
bad=
show() {
	local b1 b2; b1=$(block 1) b2=$(block 2)
	printf '   %-22s block 1 = %-5s block 2 = %s\n' "$1" "$b1" "$b2"
	[ "$b1$b2" = BB ] || bad=1
}
echo "4. what the file holds (it should be B and B):"
show "at once:"
zpool sync $P; show "after the txg synced:"
zpool export $P && zpool import -o cachefile=none -d "$(dirname "$V")" $P || die "export/import"
show "after export/import:"
echo "   zpool status before a scrub: $(zpool status -v $P | sed -n '/^errors:/,$p' | tr -s '[:space:]' ' ')"
zpool scrub -w $P
zpool status -v $P
b1=$(block 1)
echo "$old_tt" >$Z/zfs_txg_timeout
zpool export $P && echo "pool $P exported (on $V)"
if [ -n "$bad" ]; then
	echo "fsync() of B in block 1 succeeded, but the block holds $b1, and a scrub finds no errors"
	echo "RESULT BUG: a failed O_DIRECT write lost the earlier, fsynced write to the same block"
	exit 1
fi
echo "RESULT OK: a failed O_DIRECT write left the earlier writes to its blocks in place"
