#!/bin/bash
# demo.sh -- wrouesnel/fix-removal-suspend-svr-lifetime-v10 (openzfs/zfs#9357,
# #20044).  The ZTS test removal_suspend_next, step by step.  A pool of five
# 256 MiB files with 4 MiB of data.  Three rounds:
#   1. Remove a vdev, held before its first copy
#      (zinject -n vdev_removal:copy -A pause).
#   2. Start "zpool remove -s", held once it has found that removal
#      (zinject -n vdev_removal:suspend -A pause).
#   3. Let the removal complete.  Without the fix, its state is now freed.
#   4. Rounds 2 and 3: start the next removal, held before its first copy.
#   5. Let "zpool remove -s" go on:
#        round 1:        it must fail, as no removal is running
#        rounds 2 and 3: it must cancel the next removal
#
# RESULT BUG needs proof: a kernel report whose stack is in the removal code
# (spa_vdev_remove_*), or a pool that shows that "zpool remove -s" did the
# wrong thing (it left the next removal running, or cancelled one that didn't
# exist).  The demo stops there, as the pool can't be used any more.
# A step that fails or takes too long without that proof is a RESULT ERROR.
# RESULT OK needs every check below to pass.
set -u
. /etc/demo-env 2>/dev/null
P=rmnext D=/var/tmp/rmnext pid= r=0
KREPORT='VERIFY|PANIC|Oops|general protection fault|BUG:|unable to handle|WARNING:'

die() { echo; echo "RESULT ERROR: $*"; exit 2; }
# the kernel's messages since the demo started
kmsg() { dmesg | awk '/zfs-repro demo starts/ { n = 0; next } { l[n++] = $0 } END { for (i = 0; i < n; i++) print l[i] }'; }
# is there a kernel report from the removal code?
crashed() { local k; k=$(kmsg); grep -qaE "$KREPORT" <<<"$k" && grep -qa 'spa_vdev_remove_' <<<"$k"; }
# lim SECONDS CMD...: run CMD; 124 if it hasn't ended by then.  timeout(1)
# would wait for a process that is stuck in the kernel; this doesn't.
lim() {
	local t=$(($1 * 10)) p; shift
	"$@" & p=$!
	while kill -0 $p 2>/dev/null; do [ $((t--)) -gt 0 ] || return 124; sleep 0.1; done
	wait $p
}

bug() {
	echo "  $1"
	echo "# dmesg (the kernel's report)"
	kmsg | grep -aE "$KREPORT|spa_vdev_remove_" | grep -av '? ' | head -8 | sed 's/^/  /'
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		echo "# /proc/$pid/stack of zpool remove -s, which is still there"
		head -6 "/proc/$pid/stack" | sed 's/^/  /'
	fi
	echo "# the pool now: zpool status -v $P"
	lim 5 zpool status -v $P || echo "  zpool status doesn't answer: the pool can't be used until a reboot (state in its kstat: $(cat /proc/spl/kstat/zfs/$P/state 2>/dev/null))"
	echo
	echo "RESULT BUG: zpool remove -s used a removal that was already freed (round $r: $1)"
	exit 1
}
# a step failed: is it the bug, or something else?
failed() { sleep 1; crashed && bug "kernel report in the removal code; then: $*"; die "$* (round $r)"; }
# must SECONDS CMD...: show and run CMD, which has to succeed
must() {
	local t=$1 rc; shift
	echo "# $*"
	lim "$t" "$@"; rc=$?
	[ $rc = 124 ] && failed "'$*' took more than $t s"
	[ $rc = 0 ] || failed "'$*' exited $rc"
}
status() { lim 20 zpool status "$@" $P >$D/status || failed "zpool status failed or took too long"; }
show() { echo "# zpool status $P"; status; sed 's/^/  /' $D/status; }
# the state of a vdev in the pool, or "gone"
vdev() { awk -v v="$D/$1" '$1 == v { print $2; f = 1 } END { if (!f) print "gone" }' $D/status; }
is() { [ "$2" = "$3" ] || die "$1: '$2', not '$3' (round $r)"; }

# hold POINT VAR: pause the pool's threads at POINT; the handler's ID goes to VAR
hold() {
	local id
	id=$(zinject -q -n "vdev_removal:$1" -A pause $P 2>&1)
	[[ $id =~ ^[0-9]+$ ]] || die "no handler for vdev_removal:$1 (a build without injection points?): $(head -1 <<<"$id")"
	printf -v "$2" %s "$id"
}
wait_hit() {	# ID: one thread is held there now
	for _ in $(seq 300); do
		[ "$(zinject | awk -v id="$1" '$1 == id { print $NF }')" = 1 ] && return 0
		sleep 0.1
	done
	failed "no thread reached the point of handler $1 in 30 s"
}
release() { zinject -c "$1" >/dev/null || failed "zinject -c $1"; }
remove_and_hold() {	# N
	hold copy copy
	must 30 zpool remove $P "$D/d$1"
	wait_hit "$copy"
	status
	grep -q 'remove: .*in progress' $D/status || failed "the removal of d$1 isn't in progress"
	echo "  the removal of d$1 is held before its first copy"
}

[ "$(id -u)" = 0 ] || die "run this as root"
echo "zfs-repro demo starts" >/dev/kmsg || die "can't write to /dev/kmsg"
echo "=== zpool remove -s after its removal has completed (${DEMO_BUILD:-?} build: $(head -1 /etc/zfshunt-build 2>/dev/null), kernel $(uname -r))"
mkdir -p $D && rm -f $D/d[1-5] && truncate -s 256M $D/d1 $D/d2 $D/d3 $D/d4 $D/d5 || die "can't make the vdev files"
must 60 zpool create -f $P $D/d1 $D/d2 $D/d3 $D/d4 $D/d5
must 60 dd if=/dev/urandom of=/$P/file bs=1M count=4 status=none
sum=$(sha256sum <"/$P/file") && is "size of the file" "$(stat -c %s /$P/file)" 4194304 || die "can't read the file"
must 60 zpool sync $P

for r in 1 2 3; do
	echo; echo "## round $r"
	remove_and_hold $r
	hold suspend suspend
	echo "# zpool remove -s $P &"
	zpool remove -s $P >$D/out 2>&1 & pid=$!
	wait_hit "$suspend"
	kill -0 $pid 2>/dev/null || die "zpool remove -s isn't held"
	echo "  zpool remove -s is held: it has found the removal of d$r"
	release "$copy"
	must 60 zpool wait -t remove $P
	must 60 zpool sync $P
	status
	grep -q 'remove: Removal of vdev .* completed on' $D/status || failed "the removal of d$r didn't complete"
	is "d$r" "$(vdev d$r)" gone
	kill -0 $pid 2>/dev/null || die "zpool remove -s didn't stay held"
	echo "  $(sed -n 's/^ *remove: //p' $D/status)"
	[ $r = 1 ] || remove_and_hold $((r + 1))

	echo "  zpool remove -s goes on"
	release "$suspend"
	for _ in $(seq 600); do
		kill -0 $pid 2>/dev/null || break
		crashed && { sleep 1; bug "kernel report in the removal code, and zpool remove -s hangs"; }
		sleep 0.1
	done
	kill -0 $pid 2>/dev/null && failed "zpool remove -s didn't end in 60 s"
	wait $pid; rc=$?; pid=
	echo "  zpool remove -s -> exit $rc: $(cat $D/out)"
	sleep 0.5; crashed && bug "kernel report in the removal code, zpool remove -s exit $rc"
	[ $rc -lt 128 ] || die "zpool remove -s was killed (exit $rc) without a kernel report"
	show
	if [ $r = 1 ]; then
		[ $rc != 0 ] || bug "zpool remove -s succeeded with no removal running"
		grep -q 'operation is not in progress' $D/out || die "zpool remove -s failed for another reason"
		echo "  right: there was no removal to cancel"
	else
		grep -q 'remove: .*in progress' $D/status && bug "zpool remove -s exited $rc and left the removal of d$((r + 1)) running"
		is "exit status of zpool remove -s" $rc 0
		grep -q "remove: Removal of .*d$((r + 1)) canceled on" $D/status || die "the removal of d$((r + 1)) wasn't cancelled"
		is "d$((r + 1))" "$(vdev d$((r + 1)))" ONLINE
		release "$copy"
		echo "  right: it cancelled the removal of d$((r + 1))"
	fi
done

echo; echo "## the pool after the three rounds"
must 60 zpool export $P
must 60 zpool import -d $D $P
must 120 zpool scrub -w $P
echo "# zpool status -v $P"; status -v; sed 's/^/  /' $D/status
is "state of the pool" "$(awk '$1 == "state:" { print $2 }' $D/status)" ONLINE
grep -q 'scan: scrub repaired 0B in .* with 0 errors' $D/status || die "the scrub didn't end clean"
grep -q '^errors: No known data errors$' $D/status || die "data errors"
for v in "d1 gone" "d2 gone" "d3 gone" "d4 ONLINE" "d5 ONLINE"; do is "${v% *}" "$(vdev "${v% *}")" "${v#* }"; done
now=$(sha256sum <"/$P/file") || die "can't read the file"
is "sha256 of the file" "$now" "$sum"
echo "  d1 to d3 are removed, d4 and d5 are ONLINE, the file is unchanged (sha256)"
echo "# zdb -cd $P"
lim 120 zdb -cd $P >$D/zdb.out 2>&1 || { tail -5 $D/zdb.out; die "zdb -cd failed or took too long"; }
echo "  zdb: no errors"
must 60 zpool export $P
k=$(kmsg | grep -aE "$KREPORT" | head -3); [ -z "$k" ] || { echo "$k"; die "the kernel reported a problem"; }
echo
echo "RESULT OK: zpool remove -s was safe after its removal had completed (3 rounds); data intact, scrub and zdb clean"
