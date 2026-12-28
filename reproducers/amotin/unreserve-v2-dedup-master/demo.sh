#!/bin/bash
# demo.sh -- openzfs/zfs#20346 (@amotin, "Limit sync reservations by
# pool-wide dirty data"), the head of 2026-12-24: does an async destroy of a
# dedup=on dataset still progress while writers keep the pool's dirty data
# above the PR's threshold?
#
# The frees of deduplicated (and cloned) blocks reserve dirty space for
# their DDT (BRT) updates.  The PR pauses them once this txg has reserved
# anything and the pool's dirty data (all txgs) is above 90% of
# zfs_dirty_data_max.  Under writers that keep it there, the first free of
# a txg makes that true, so the txg stops after that one block.
#
# Setup: one run disk, slowed with `zinject -D 20:1` (20 ms per I/O, one
# lane: about 50 MiB/s of 1 MiB writes).  Every write throttle tunable is at
# its default; with this VM's 4 GiB, zfs_dirty_data_max is about 400 MiB and
# every txg fills it.  A 64 MiB file of unique data in 8K records on a dedup=on
# dataset (8192 blocks) is written and synced.  8 writers then do 1 MiB
# random buffered writes on another dataset (recordsize=1M, no dedup) for
# 150 s.  At t=20 s the dedup dataset is destroyed (async destroy), and
# `zpool get freeing` is sampled every 5 s.
#
# RESULT OK:  the destroy finished (freeing 0) while the writers ran.
# RESULT BUG: at least 3/4 of the dataset was still waiting to be freed when
#             the writers stopped; it drains only after they stop.
set -u
. /etc/demo-env 2>/dev/null
P=r20346
D=${DEMO_DISK:?}
M=/sys/module/zfs/parameters
WRITE_S=150 DESTROY_AT=20 VICTIM_MIB=64
x() { echo "# $*"; "$@"; }
freeing() { zpool get -Hp -o value freeing $P; }
lastc() { awk '$3=="C"{t=$1; d=$4} END{printf "txg %s dirtied %d MiB", t, d/1048576}' /proc/spl/kstat/zfs/$P/txgs; }
frees() { grep -aE 'freed [0-9]+ blocks' /proc/spl/kstat/zfs/dbgmsg; }
echo "=== openzfs/zfs#20346: async destroy of a dedup=on dataset under writers ($DEMO_BUILD build)"
echo "build: $(head -1 /etc/zfshunt-build 2>/dev/null)"
[ -f /demo/builds.txt ] && sed -n "s/^$DEMO_BUILD: /this image: /p" /demo/builds.txt
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O compression=off -O atime=off $P $D || { echo "RESULT ERROR: zpool create failed"; exit 2; }
x zfs create -o recordsize=8K -o dedup=on $P/victim
echo "# dd if=/dev/urandom of=/$P/victim/f bs=1M count=$VICTIM_MIB"
dd if=/dev/urandom of=/$P/victim/f bs=1M count=$VICTIM_MIB status=none
x zpool sync $P
x zfs create -o recordsize=1M $P/w
x zfs list -o name,used,referenced,recordsize,compression,dedup -r $P
x zpool status -v $P
max=$(cat $M/zfs_dirty_data_max)
echo "# zfs_dirty_data_max=$max ($((max >> 20)) MiB) zfs_delay_scale=$(cat $M/zfs_delay_scale) zfs_delay_min_dirty_percent=$(cat $M/zfs_delay_min_dirty_percent) (all defaults; the PR's threshold is $(((max / 10 * 9) >> 20)) MiB)"
x zinject -d $D -D 20:1 $P >/dev/null || { echo "RESULT ERROR: zinject -D failed"; exit 2; }
echo 1 > $M/zfs_dbgmsg_enable; echo 0 > /proc/spl/kstat/zfs/dbgmsg
echo "# /demo/bwriter /$P/w 8 256 $WRITE_S 1048576 &    (8 jobs, 1 MiB random buffered writes, ${WRITE_S} s)"
/demo/bwriter /$P/w 8 256 $WRITE_S 1048576 > /tmp/writers.txt 2>&1 &
wpid=$!
t0=$(date +%s)
el() { echo $(($(date +%s) - t0)); }
while [ "$(el)" -lt $DESTROY_AT ]; do sleep 1; done
echo "  t=$(el)s last synced $(lastc)"
x zfs destroy $P/victim
td=$(el) f0=$(freeing)
echo "  t=${td}s freeing=$((f0 >> 10)) KiB (zfs destroy returned)"
done_at= last=$f0
while kill -0 $wpid 2>/dev/null && [ "$(el)" -lt $((WRITE_S - 3)) ]; do
	sleep 5
	f=$(freeing)
	echo "  t=$(el)s freeing=$((f >> 10)) KiB   last synced $(lastc)"
	[ "$f" = 0 ] && [ -z "$done_at" ] && done_at=$(el)
	last=$f
done
echo "# async frees per txg while the writers ran (dbgmsg 'freed N blocks'):"
frees | sed 's/^/    /' | tail -30
sum=$(frees | awk '{for (i = 1; i <= NF; i++) if ($i == "freed") { n++; s += $(i+1) }} END {printf "%d blocks in %d txgs", s, n}')
echo "    total: $sum"
wait $wpid
echo "== writers stopped at t=$(el)s: $(cat /tmp/writers.txt)"
drained=
for i in $(seq 1 24); do
	f=$(freeing)
	echo "  +$((i*5-5))s after the writers: freeing=$((f >> 10)) KiB"
	[ "$f" = 0 ] && { drained=1; break; }
	sleep 5
done
x zinject -c all >/dev/null
x zpool status -v $P
x zfs list -r $P
x zpool export $P
if [ -z "$drained" ]; then
	echo "RESULT ERROR: freeing did not drain within 120 s after the writers stopped"; exit 2
elif [ -n "$done_at" ]; then
	echo "RESULT OK: the async destroy of the dedup=on dataset finished by t=${done_at}s while the writers ran ($sum)"
elif [ "$last" -ge $((VICTIM_MIB * 1048576 * 3 / 4)) ]; then
	echo "RESULT BUG: the async destroy of the dedup=on dataset stalled under the writers: $sum in $((WRITE_S - td)) s, $((last >> 10)) KiB still freeing when they stopped; freed only after that"
else
	echo "RESULT ERROR: partial progress: $sum, $((last >> 10)) KiB still freeing when the writers stopped"; exit 2
fi
