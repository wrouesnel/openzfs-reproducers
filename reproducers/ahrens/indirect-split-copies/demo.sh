#!/bin/bash
# demo.sh -- after "zpool attach", split blocks of a removed vdev can't be
# read (openzfs/zfs#19920).
#
# When a top-level vdev is removed, a block can be copied to its new place in
# several segments ("split block").  Reading it means picking one copy of each
# segment and checking the whole block's checksum.  On a mirror with three
# children, one of them just attached and still missing the data, a block in
# 16 segments has 3^16 combinations; master tries 4096 random ones, misses the
# good combination for most blocks, and the resilver and the scrub after it
# report them as permanent errors.  #19920 first tries every segment from the
# same child, and leaves out the copies that the DTL says are missing.
#
#   mirror-0 (d0, d1) removed with zfs_remove_max_segment=8192
#     -> mirror-1 (d2, d3) holds every 128K block in 16 segments
#   zpool attach d4 to mirror-1, export/import, scrub
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base)
#        -> "RESULT BUG: blocks split into ... segments are unreadable ..."
#   fix  ahrens/zfs indirect-split-copies (the head of #19920)
#        -> "RESULT OK: every split block reads ..."
# Run as root:  /demo/demo.sh       under a minute.
set -u
P=attsplit D=/var/tmp/attsplit NBLK=64
PRM=/sys/module/zfs/parameters/zfs_remove_max_segment

run() { echo "# $*"; "$@"; }
st() { echo; echo "## zpool status -v $P"; zpool status -v $P | sed 's/^/   /'; echo; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
sum() { sha256sum /$P/file 2>/dev/null | cut -d' ' -f1 | grep . || echo "READ ERROR ($(cat /$P/file 2>&1 >/dev/null | head -1))"; }
errline() { zpool status -v $P | awk '/^errors:/ { sub(/^errors: /, ""); print; exit }'; }

zpool destroy -f $P 2>/dev/null
rm -rf $D; mkdir -p $D
truncate -s 256M $D/d0 $D/d1 $D/d2 $D/d3 $D/d4
oldmax=$(cat $PRM)

step "1. mirror d0,d1; write a file of $NBLK blocks of 128K"
run zpool create -f -O compression=off -O recordsize=128k -O primarycache=metadata \
    $P mirror $D/d0 $D/d1 || die "could not create $P"
run dd if=/dev/urandom of=/$P/file bs=128k count=$NBLK status=none
run zpool sync $P
GOOD=$(sum)
echo "-> sha256 of /$P/file: $GOOD"
st

step "2. add mirror d2,d3 and remove mirror-0, copying in 8K segments"
echo "# echo 8192 > $PRM"; echo 8192 >$PRM
run zpool add -f $P mirror $D/d2 $D/d3
run zpool remove -w $P mirror-0 || die "removal failed"
echo $oldmax >$PRM
run zpool sync $P
nseg=$(zdb -mmmm $P 0 | grep -c '^	<0:')
echo "-> the removed vdev's mapping has $nseg segments, each 128K block is in about 16"
st

step "3. zpool attach a third disk, d4, to mirror-1 and wait for the resilver"
run zpool attach -w $P $D/d2 $D/d4 || die "attach failed"
st

step "4. export/import (drop caches) and read the file"
run zpool export $P && run zpool import -d $D $P || die "export/import failed"
S4=$(sum)
echo "-> sha256 now: $S4"
echo "   expected:   $GOOD"
st

step "5. scrub"
run zpool scrub -w $P
st
E5=$(errline)

if [ "$E5" != "No known data errors" ] || [ "$S4" != "$GOOD" ]; then
	S6=$(sum)
	echo "-> sha256 after the scrub: $S6"
	echo "RESULT BUG: blocks split into 16 segments are unreadable after zpool attach + resilver (scrub: \"$E5\"; file: ${S6:0:16}...)"
	exit 0
fi

step "6. offline d2 and d3: d4, the attached disk, holds the only copy"
run zpool offline $P $D/d2
run zpool offline $P $D/d3
S6=$(sum)
echo "-> sha256 reading from d4 alone: $S6"
run zpool scrub -w $P
st
E6=$(errline)
[ "$S6" = "$GOOD" ] || { echo "RESULT FAIL: d4 doesn't hold the file ($S6)"; exit 0; }
[ "$E6" = "No known data errors" ] || { echo "RESULT FAIL: scrub of d4 alone: $E6"; exit 0; }
zpool destroy -f $P
echo "RESULT OK: every split block reads after zpool attach; the scrub is clean and d4 alone holds the file"
