#!/bin/bash
# demo.sh -- wrouesnel/fiemap-brt-unlocked-read, on top of openzfs/zfs#20429.
#
# A file of 131072 blocks of 512 bytes is cloned, so the BRT has an entry for
# each block.  Then, twice, the pool is imported afresh (cold cache), reads
# are slowed to 30 ms each with zinject, and for 15 seconds small files are
# cloned and freed and each txg sync is timed:
#   alone     nothing else runs
#   fiemap    filefrag maps the big file at the same time
# On the PR's head, FIEMAP holds the BRT's lock during each read, and freeing
# clones and the sync wait for it.  With the change it doesn't.
#
# For information only, the demo also times a one-block write to the file
# being mapped: it waits until the map is complete on both builds.
#
# RESULT BUG: the median sync during FIEMAP takes more than 2.5 times as long.
set -u
. /etc/demo-env 2>/dev/null
P=fmsync N=131072
x() { echo "# $*"; "$@" 2>&1; }
now() { local t=${EPOCHREALTIME/[.,]/}; echo $((t / 1000)); }
die() { zinject -c all >/dev/null 2>&1; echo "RESULT ERROR: $*"; exit 2; }

echo "=== txg syncs during FIEMAP ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null), kernel $(uname -r))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O recordsize=512 -O compression=off -O atime=off $P "$DEMO_DISK" ||
    die "no pool"
echo "# a file of $N blocks of 512 bytes, and its clone"
dd if=/dev/urandom of=/$P/big bs=1M count=$((N / 2048)) status=none
dd if=/dev/urandom of=/$P/small bs=512 count=64 status=none
zpool sync $P
clonefile -r /$P/big /$P/bigclone 0 0 $((N * 512)) >/dev/null || die "clonefile failed"
zpool sync $P

probe() {	# SECONDS: clone 64 blocks, free the clone before, time the sync
	local i=0 t0 end=$(($(now) + $1 * 1000))
	while [ "$(now)" -lt $end ]; do
		clonefile -r /$P/small /$P/c$((i % 2)) 0 0 32768 >/dev/null 2>&1
		rm -f /$P/c$(((i + 1) % 2))
		t0=$(now); zpool sync $P; echo $(($(now) - t0))
		i=$((i + 1))
	done | sort -n > /run/syncs
	MED=$(awk '{ v[NR] = $1 } END { print v[int((NR + 1) / 2)] + 0 }' /run/syncs)
	echo "  $(wc -l < /run/syncs) syncs, median $MED ms, longest $(tail -n 1 /run/syncs) ms"
}
fresh() {	# import with a cold cache, slow reads
	zinject -c all >/dev/null
	zpool export $P && zpool import -o cachefile=none -d "$DEMO_DISK" $P || die "reimport failed"
	zinject -d "$DEMO_DISK" -D 30:4 -T read $P >/dev/null || die "zinject failed"
}

echo; echo "== alone"
fresh; probe 15; alone=$MED

echo; echo "== fiemap: filefrag /$P/big in the background"
fresh
t0=$(now)
( filefrag /$P/big > /run/ff 2>&1; echo $(($(now) - t0)) > /run/ff.ms ) & fp=$!
sleep 1
( w0=$(now); dd if=/dev/urandom of=/$P/big bs=512 count=1 seek=7 conv=notrunc status=none
  echo $(($(now) - w0)) > /run/write.ms ) & wp=$!
probe 15; during=$MED
still=no; kill -0 $fp 2>/dev/null && still=yes
echo "  filefrag still running at the end of the probe: $still"
wait $fp $wp
echo "  $(cat /run/ff), in $(cat /run/ff.ms) ms"
echo "  a one-block write to the mapped file took $(cat /run/write.ms) ms"
zinject -c all >/dev/null

echo
x zpool status -v $P
x zpool export $P
echo "median sync: alone $alone ms, during FIEMAP $during ms"
if [ $still = no ] || ! grep -q 'extents\? found' /run/ff; then
	echo "RESULT ERROR: FIEMAP didn't run during the whole probe"; exit 2
elif [ $((during * 10)) -gt $((alone * 25)) ]; then
	echo "RESULT BUG: txg syncs are delayed during FIEMAP (median $during ms, $alone ms without it)"
else
	echo "RESULT OK: FIEMAP does not delay txg syncs (median $during ms, $alone ms without it)"
fi
