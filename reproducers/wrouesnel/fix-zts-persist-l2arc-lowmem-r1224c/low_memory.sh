#!/bin/bash
# low_memory.sh [SECONDS [POOL]] -- the stand-in for the memory-starved CI
# runner behind this reproducer (fork freebsd14-4r, job 128407001720:
# "System running low on memory, aborting L2ARC rebuild", then
# persist_l2arc_001_pos failed with "test 267 -eq 250").  prep.sh of this
# reproducer starts it beside the ZTS run.
#
# persist_l2arc_001_pos fills the ARC and the L2ARC, exports the pool and
# imports it again, and expects the L2ARC rebuild to restore every log
# block the cache device's header lists.  The rebuild gives up as soon as
# the ARC reports the system low on memory (arc_reclaim_needed()).  This
# script waits for the test's pool to be exported, then sets
# zfs_arc_sys_free to all of the VM's memory for SECONDS (default 25), so
# the ARC reports memory as short, as on the runner while the ARC still
# held the test's reads; then it restores the value the ARC had in effect
# (the arc_sys_free kstat: writing 0 would not restore the default).  It
# logs memory_available_bytes and the l2_rebuild_* counters around it.
S=${1:-25} P=${2:-testpool}
A=/proc/spl/kstat/zfs/arcstats T=/sys/module/zfs/parameters/zfs_arc_sys_free
ts() { date +%T; }
ks() { awk -v k="$1" '$1 == k { print $3 }' $A; }
counters() { echo "memory_available_bytes $(ks memory_available_bytes), l2_rebuild_success $(ks l2_rebuild_success), l2_rebuild_lowmem $(ks l2_rebuild_lowmem), l2_rebuild_log_blks $(ks l2_rebuild_log_blks)"; }
until zpool list -H -o name "$P" >/dev/null 2>&1; do sleep 0.1; done
echo "$(ts) low_memory: $P created; $(counters)"
while zpool list -H -o name "$P" >/dev/null 2>&1; do sleep 0.1; done
saved=$(ks arc_sys_free)
r0=$(( $(ks l2_rebuild_success) + $(ks l2_rebuild_lowmem) ))
all=$(awk '$1 == "MemTotal:" { print $2 * 1024 }' /proc/meminfo)
echo "$all" >$T
echo "$(ts) low_memory: $P exported; zfs_arc_sys_free set to all memory ($all bytes, was $saved in effect) for $S s; $(counters)"
for ((i = 0; i < S; i++)); do
	sleep 1
	zpool list -H -o name "$P" >/dev/null 2>&1 && [ -z "$imp" ] && imp=1 && echo "$(ts) low_memory: $P imported again; $(counters)"
done
echo "$saved" >$T
echo "$(ts) low_memory: zfs_arc_sys_free restored to $saved; $(counters)"
# then: when the pool is imported (if it wasn't during the window), and
# when its rebuild has ended (l2_rebuild_success or _lowmem went up since
# the export)
for ((i = 0; i < 600; i++)); do
	zpool list -H -o name "$P" >/dev/null 2>&1 && [ -z "$imp" ] && imp=1 && echo "$(ts) low_memory: $P imported again; $(counters)"
	[ -n "$imp" ] && [ $(( $(ks l2_rebuild_success) + $(ks l2_rebuild_lowmem) )) -gt "$r0" ] && break
	sleep 0.1
done
echo "$(ts) low_memory: $([ $i -lt 600 ] && echo "rebuild ended" || echo "no rebuild ended in 60 s"); $(counters)"
