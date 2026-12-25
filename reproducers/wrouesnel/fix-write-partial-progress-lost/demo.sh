#!/bin/bash
# demo.sh -- bug #465: when an O_DIRECT write starts in the middle of a block
# and its direct part fails, write(2) returns the length of the part before
# it, but that part is not in the file, or not in the log after fsync(2).
#
# recordsize 128K.  The write starts at 192K, the middle of block 1, and is
# 448K long: its first 64K go through the ARC, the rest is written directly
# and fails (zinject).  write(2) returns 65536.
#   file "grow":  it ended at 192K, so these 64K extend it to 256K
#     bug: the size stays 192K, the 64K are missing at once
#   file "over":  it ended at 256K, so these 64K overwrite its end; fsync(2)
#     succeeds, then the machine crashes before the txg syncs (a copy of the
#     disk is imported, which replays the ZIL)
#     bug: the 64K hold the old data again
#   bug -> RESULT BUG, fix -> RESULT OK
#
# Run as root: /demo/demo.sh, about 10 s.  Pool demo465 on the first run disk;
# the second holds the copy.  Without run disks: files in /var/tmp/demo465.
set -u
D=/var/tmp/demo465; P=demo465; Z=/sys/module/zfs/parameters; K=1024
read -r V V2 _ <<<"${DEMO_DISKS:-}"
zinject -c all >/dev/null 2>&1; zpool destroy -f $P 2>/dev/null; rm -rf $D; mkdir -p $D
[ -n "${V2:-}" ] || { V=$D/vdev V2=$D/copy; truncate -s 512M $V; }
old_tt=$(cat $Z/zfs_txg_timeout); echo 600 >$Z/zfs_txg_timeout
die() { echo "RESULT ERROR: $*"; zinject -c all >/dev/null; echo "$old_tt" >$Z/zfs_txg_timeout; exit 2; }
opentxg() { awk '$3 == "O" { t = $1 } END { print t }' /proc/spl/kstat/zfs/$P/txgs; }
zpool create -f -o cachefile=none -O recordsize=128k -O compression=off -O atime=off $P $V ||
    die "could not create pool $P on $V"
tr '\0' A </dev/zero | head -c 256K >$D/A; tr '\0' H </dev/zero | head -c 448K >$D/H
head -c 192K $D/A >/$P/grow; cat $D/A >/$P/over
sync /$P/grow /$P/over; zpool sync $P; t1=$(opentxg)
# what the 64K from 192K hold
part() {
	local h; h=$(tail -c +$((192 * K + 1)) /$P/$1 | head -c 64K | tr -dc H | wc -c)
	echo "size $(stat -c %s /$P/$1), $h of the 65536 bytes are there"
}
bad=
want() { [ "$2" = "size 262144, 65536 of the 65536 bytes are there" ] || bad="$bad$1; "; printf '   %-30s %s\n' "$1:" "$2"; }

echo "1. 'grow' ends at 192K, 'over' at 256K; O_DIRECT write of 448K at 192K, device writes fail"
zinject -d $V -e io -T write $P >/dev/null || die zinject
for f in grow over; do
	# dd writes again what a short write left over, and that fails with EIO
	dd if=$D/H of=/$P/$f bs=448K count=1 seek=192K oflag=direct,seek_bytes conv=notrunc 2>$D/err
	echo "   $f: $(grep -v records $D/err | tr '\n' ';')"
	grep -q '^65536 bytes' $D/err || die "write(2) to $f did not return 65536"
done
zinject -c all >/dev/null
echo "2. 65536 bytes were reported as written to each:"
want "grow, at once" "$(part grow)"; want "over, at once" "$(part over)"
echo "3. fsync both (rc 0 means it succeeded), then crash before txg $t1 syncs"
sync /$P/grow /$P/over; echo "   fsync: rc $?"
[ "$(opentxg)" = "$t1" ] || die "the txg changed"
dd if=$V of=$V2 bs=1M status=none || die "copy"
zpool export $P && zpool import -o cachefile=none -d $V2 $P || die "import of the copy"
want "grow, after the crash" "$(part grow)"; want "over, after the crash" "$(part over)"
zpool status -v $P
echo "$old_tt" >$Z/zfs_txg_timeout; zpool export $P && echo "pool $P exported (on $V2)"
if [ -n "$bad" ]; then
	echo "wrong: $bad"
	echo "RESULT BUG: bytes that write() reported as written are not in the file"
	exit 1
fi
echo "RESULT OK: all bytes that write() reported as written are in the file"
