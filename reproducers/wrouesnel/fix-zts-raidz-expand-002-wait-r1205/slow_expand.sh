#!/bin/bash
# slow_expand.sh [DELAY_MS [SECONDS [POOL]]] -- the stand-in for the slow CI
# runner behind this reproducer (fork zfs-qemu fedora44, job 126335932883:
# txgs up to 48 s apart).  prep.sh of this reproducer starts it beside the
# ZTS run.
#
# raidz_expand_002_pos attaches disks one at a time with `zpool attach -w`.
# That returns when the reflow is done; the new space comes later: the
# expansion thread reopens the vdev at its new width and an async config
# update adds the metaslabs, a few txgs on.  For each attach this script
# sees the pool's leaf count grow, waits for the expansion to finish
# (`zpool wait -t raidz_expand`, which returns with the test's attach), and
# then delays every I/O to each leaf by DELAY_MS (default 1000), one at a
# time (zinject -D DELAY_MS:1), for SECONDS (default 20), so those txgs take
# as long as on the slow runner.  Then it clears the injection.  It logs the
# pool size at each step.
D=${1:-1000} S=${2:-20} P=${3:-testpool}
ts() { date +%T; }
leaves() { zpool list -vHP "$P" 2>/dev/null | awk '$1 ~ /^\// { n++ } END { print n + 0 }'; }
size() { zpool get -Hp -o value size "$P" 2>/dev/null; }
while :; do
	until zpool list -H -o name "$P" >/dev/null 2>&1; do sleep 0.2; done
	prev=$(leaves)
	echo "$(ts) slow_expand: $P imported, $prev leaves, size $(size)"
	while zpool list -H -o name "$P" >/dev/null 2>&1; do
		cur=$(leaves)
		if [ "$cur" -gt "$prev" ]; then
			echo "$(ts) slow_expand: a disk was attached ($prev -> $cur leaves); waiting for the expansion"
			zpool wait -t raidz_expand "$P" 2>/dev/null
			devs=$(zpool list -vHP "$P" 2>/dev/null | awk '$1 ~ /^\// { print $1 }')
			for d in $devs; do zinject -d "$d" -D "$D:1" "$P" >/dev/null; done
			echo "$(ts) slow_expand: expansion done, size $(size); every I/O to the $cur leaves delayed $D ms, one at a time (zinject -D $D:1), for $S s"
			for ((i = 0; i < S; i++)); do sleep 1; done
			s0=$(size)
			zinject -c all >/dev/null 2>&1
			echo "$(ts) slow_expand: injection cleared, size $s0"
			for ((i = 0; i < 100; i++)); do
				s1=$(size); [ -z "$s1" ] && { echo "$(ts) slow_expand: $P is gone (size still $s0)"; break; }
				[ "$s1" != "$s0" ] && { echo "$(ts) slow_expand: size grew to $s1"; break; }
				sleep 0.1
			done
		fi
		prev=$cur
		sleep 0.2
	done
	echo "$(ts) slow_expand: $P is gone"
done
