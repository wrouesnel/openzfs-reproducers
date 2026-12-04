#!/bin/bash
# demo.sh -- openzfs/zfs#20131: a dedup copy that OpenZFS 2.3.0-2.4.4 wrote
# after a RAID-Z expansion, under the dedup entry's older birth, is refused
# for good on master and 2.4.5 (since #18826).  copies=2 then means one
# usable copy, and every scrub adds READ 1 WRITE 1 to the raidz vdev.
#
# The pool is upstream's own ZTS image raidz_dedup_overrun (made by OpenZFS
# before #18826): raidz1 of three 64 MiB files expanded to four, target-1
# one 128K block of 'T' written before the expansion, target-2 the same
# contents written with copies=2 after it, so its dedup BP has DVA[0] at the
# old width (ASIZE 0x30000) and DVA[1] at the new width (0x2c000), with the
# old birth.  victim/file is copies=2 data written right after.
#
# Steps (each followed by zpool status -v):
#   0. unpack the four vdevs, show target-2's two copies with zdb
#   1. import
#   2. scrub, twice
#        bug: raidz1-0 READ 1 WRITE 1 per scrub ("0 errors", replace-device
#             status), dbgmsg "rejecting raidz vdev ..."
#        fix: no errors, dbgmsg "reading raidz vdev ... at width 4"
#   3. re-import (cold cache), fail target-2's first copy with
#      zinject -t data -C 0 -e checksum, read target-2
#        bug: Input/output error although its second copy is intact
#        fix: the file reads back from the second copy
#   4. clear, re-import, compare every file, export
set -u
P=dedup_overrun D=/var/tmp/demo326 H=$(dirname "$0")
st() { echo; echo "## zpool status -v $P"; zpool status -v $P | sed 's/^/   /'; echo; }
die() { echo "RESULT ERROR: $*"; exit 2; }
# READ and WRITE counts of the top-level raidz vdev
rzrw() { zpool status -p $P | awk '$1 ~ /^raidz/ { print $3 + $4; exit }'; }
dbg() { grep -E 'raidz vdev' /proc/spl/kstat/zfs/dbgmsg | sed 's/^[0-9]* *//; s/^/   dbgmsg: /' | sort -u | head -4; echo 0 >/proc/spl/kstat/zfs/dbgmsg; }

zinject -c all >/dev/null 2>&1; zpool destroy -f $P 2>/dev/null
rm -rf $D; mkdir -p $D /etc/zfs  # zdb finds the pool through the default cachefile
echo 1 >/sys/module/zfs/parameters/zfs_dbgmsg_enable 2>/dev/null
echo 0 >/proc/spl/kstat/zfs/dbgmsg 2>/dev/null

echo "# 0. the pool: upstream's raidz_dedup_overrun image (raidz1 3 -> 4 disks, written before #18826)"
for i in 0 1 2 3; do
	bzcat "$H/raidz_dedup_overrun-$i.dat.bz2" >$D/dedup_overrun-$i.dat || die "no image $i"
done
head -c 131072 /dev/zero | tr '\0' T >$D/target

echo; echo "# 1. import"
zpool import -d $D $P || die "import failed"
obj=$(ls -i /$P/target-2 | awk '{print $1}')
echo "   \$ zdb -ddddddbbbbbb $P/ $obj   (target-2: one copy at each width, birth before the expansion)"
zdb -ddddddbbbbbb $P/ "$obj" | grep -E ' L0 ' | sed 's/^ */   /'
zdb -ddddddbbbbbb $P/ "$obj" | grep -qE 'DVA\[0\]=<0:[0-9a-f]*:30000> DVA\[1\]=<0:[0-9a-f]*:2c000>' ||
    die "target-2 has no mixed-width copies"
st

echo "# 2. scrub, twice"
zpool scrub -w $P; echo "   scrub 1:"; dbg; st
zpool scrub -w $P; echo "   scrub 2:"; dbg; st
scrub_rw=$(rzrw)
echo "   -> raidz1-0 READ+WRITE after two scrubs: $scrub_rw"

echo "# 3. re-import, fail target-2's FIRST copy, read the file (only the second copy is left)"
zpool export $P && zpool import -d $D $P || die "re-import failed"
echo "   \$ zinject -t data -C 0 -e checksum -f 100 /$P/target-2"
zinject -t data -C 0 -e checksum -f 100 /$P/target-2 >/dev/null || die "zinject failed"
echo "   \$ cmp target /$P/target-2"
if out=$(cmp $D/target /$P/target-2 2>&1); then read=OK; echo "   read OK: 128K of 'T', as written"
else read=EIO; echo "   $out"; fi
zinject -c all >/dev/null
dbg; st

echo "# 4. clear, re-import, check every file"
zpool clear $P
zpool export $P && zpool import -d $D $P || die "re-import failed"
files=ok
cmp -s $D/target /$P/target-1 || files=bad
cmp -s $D/target /$P/target-2 || files=bad
for ((b = 0; b < 16; b++)); do printf 'victim %02d' $b; head -c 131063 /dev/zero | tr '\0' V; done >$D/victim
cmp -s $D/victim /$P/victim/file || files=bad
echo "   target-1, target-2, victim/file: $files"
st
zpool export $P

echo
if [ "$scrub_rw" -gt 0 ] && [ $read = EIO ] && [ $files = ok ]; then
	echo "RESULT BUG: the mixed-width dedup copy is refused: every scrub reports raidz1-0 READ/WRITE errors ($scrub_rw after two), and with the first copy failed target-2 reads EIO although its second copy is intact"
	exit 1
elif [ "$scrub_rw" -eq 0 ] && [ $read = OK ] && [ $files = ok ]; then
	echo "RESULT OK: the mixed-width dedup copy is read at its own width: clean scrubs, and with the first copy failed target-2 reads back from its second copy"
else
	die "mixed result: raidz READ+WRITE $scrub_rw, read $read, files $files"
fi
