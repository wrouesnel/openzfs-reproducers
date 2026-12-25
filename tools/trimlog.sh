#!/bin/bash
# trimlog.sh LOGFILE: log every TRIM that the kernel sends to a disk, and every
# write to the first MiB after a multiple of 16 GiB.  It only watches: it
# changes nothing on the disks.  Root, Linux.  Stop it with Ctrl-C or kill.
#
# Each line: date time, D (TRIM) or W (write), device major,minor, first byte
# from the start of the disk, length in bytes.
set -u
log=${1:?usage: trimlog.sh LOGFILE}
[ -d /sys/kernel/tracing/events ] || mount -t tracefs none /sys/kernel/tracing || exit 1
T=/sys/kernel/tracing/instances/trimlog
mkdir "$T" || { echo "is it running already?  If not: rmdir $T" >&2; exit 1; }
E=$T/events/block/block_bio_queue
stop() {
	echo 0 >"$E/enable"
	kill "$cat" 2>/dev/null
	wait 2>/dev/null
	lost=$(awk '/^overrun|^dropped/ { n += $NF } END { print n + 0 }' "$T"/per_cpu/cpu*/stats)
	echo "# $(date '+%F %T') stopped, $lost events lost" >>"$log"
	rmdir "$T"
	exit 0
}
echo 4096 >"$T/buffer_size_kb"
# 0x1fff800: the sector bits between 1 MiB and 16 GiB
echo 'nr_sector > 0 && (rwbs ~ "*D*" || (rwbs ~ "*W*" && !(sector & 0x1fff800)))' >"$E/filter" || { rmdir "$T"; exit 1; }
echo "# $(date '+%F %T') started on $(hostname), kernel $(uname -r)" >>"$log"
cat "$T/trace_pipe" > >(exec python3 -u -c '
import re, sys, time
p = re.compile(r"block_bio_queue: (\d+,\d+) (\S+) (\d+) \+ (\d+)")
for line in sys.stdin:
    m = p.search(line)
    if m:
        print(time.strftime("%F %T"), "D" if "D" in m.group(2) else "W", m.group(1),
              int(m.group(3)) * 512, int(m.group(4)) * 512, flush=True)
' >>"$log") &
cat=$!
trap stop INT TERM
echo 1 >"$E/enable"
echo "logging to $log"
wait "$cat"
