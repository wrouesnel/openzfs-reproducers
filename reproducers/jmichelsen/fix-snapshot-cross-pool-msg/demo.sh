#!/bin/bash
# demo.sh -- `zfs snapshot` of two pools blames "multiple snapshots of same
# fs" (openzfs/zfs#16457, PR #20176).
#
# One `zfs snapshot A B ...` is a single atomic request, so every snapshot
# has to be in the same pool.  The kernel rejects a snapshot in another pool
# with EXDEV, the same error it uses for two snapshots of one dataset, and
# libzfs turns every EXDEV into "multiple snapshots of same fs not allowed".
# #20176 checks the pools in libzfs first and says "all snapshots must be in
# the same pool"; two snapshots of one dataset still reach the kernel and
# keep their message.
#
#   pools snap1, snap2 and snap10 (whose name starts with "snap1")
#   zfs snapshot snap1@a snap2@b        two pools
#   zfs snapshot snap1@a snap10@b       two pools, one name a prefix of the other
#   zfs snapshot snap1@a snap1@b        one dataset twice (old message expected)
#   zfs snapshot snap1@a snap1/fs@b     one pool, two datasets (must succeed)
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base)
#        -> "RESULT BUG: snapshots in two pools: ... multiple snapshots of same fs ..."
#   fix  jmichelsen/zfs fix-snapshot-cross-pool-msg (the head of #20176)
#        -> "RESULT OK: snapshots in two pools: ... all snapshots must be in the same pool ..."
# Run as root:  /demo/demo.sh       a few seconds.
set -u
D=/var/tmp/snapx
P1=snap1 P2=snap2 P10=snap10

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
# try CMD...: run it, show its output and exit status; OUT and RC hold them
try() {
	echo "# $*"
	OUT=$("$@" 2>&1); RC=$?
	[ -n "$OUT" ] && printf '%s\n' "$OUT" | sed 's/^/   /'
	echo "   (exit status $RC)"
}
snaps() { echo; echo "## zfs list -t snapshot -o name"; zfs list -H -t snapshot -o name | sed 's/^/   /'; [ -n "$(zfs list -H -t snapshot -o name)" ] || echo "   (no snapshots)"; echo; }

for p in $P1 $P2 $P10; do zpool destroy -f $p 2>/dev/null; done
rm -f $D/d1 $D/d2 $D/d10; mkdir -p $D
truncate -s 128M $D/d1 $D/d2 $D/d10

step "1. three pools: $P1 (with $P1/fs), $P2 and $P10"
run zpool create -f $P1 $D/d1 || die "could not create $P1"
run zpool create -f $P2 $D/d2 || die "could not create $P2"
run zpool create -f $P10 $D/d10 || die "could not create $P10"
run zfs create $P1/fs || die "could not create $P1/fs"
echo; echo "## zpool list"; zpool list -o name,size,health | sed 's/^/   /'
snaps

step "2. snapshots in two pools: zfs snapshot $P1@a $P2@b"
try zfs snapshot $P1@a $P2@b
O2=$OUT R2=$RC
snaps

step "3. two pools, one name a prefix of the other: zfs snapshot $P1@a $P10@b"
try zfs snapshot $P1@a $P10@b
O3=$OUT R3=$RC
snaps

step "4. two snapshots of one dataset: zfs snapshot $P1@a $P1@b"
try zfs snapshot $P1@a $P1@b
O4=$OUT R4=$RC
snaps

step "5. one pool, two datasets: zfs snapshot $P1@a $P1/fs@b (must succeed)"
try zfs snapshot $P1@a $P1/fs@b
R5=$RC
snaps

step "end state"
echo "## zpool status"; zpool status $P1 $P2 $P10 | sed 's/^/   /'
echo; echo "## zfs list -t all"; zfs list -t all -o name,used,mountpoint | sed 's/^/   /'
NS=$(zfs list -H -t snapshot -o name | LC_ALL=C sort | tr '\n' ' ')
for p in $P1 $P2 $P10; do zpool destroy -f $p; done
rm -f $D/d1 $D/d2 $D/d10

echo
echo "-> step 2 (two pools):         $(printf '%s' "$O2" | head -1)"
echo "-> step 3 (prefix pool names): $(printf '%s' "$O3" | head -1)"
echo "-> step 4 (one dataset twice): $(printf '%s' "$O4" | head -1)"
echo "-> step 5 (one pool):          exit status $R5; snapshots now: $NS"
[ "$R2" -ne 0 ] && [ "$R3" -ne 0 ] && [ "$R4" -ne 0 ] || die "a snapshot that must fail succeeded (steps 2-4: $R2 $R3 $R4)"
[ "$R5" -eq 0 ] && [ "$NS" = "$P1/fs@b $P1@a " ] || die "only $P1@a and $P1/fs@b should exist (step 5 exit $R5; snapshots: $NS)"
case $O4 in
*"multiple snapshots of same fs not allowed"*) ;;
*) echo "RESULT FAIL: two snapshots of one dataset no longer say \"multiple snapshots of same fs not allowed\""; exit 0 ;;
esac
if [[ $O2 == *"multiple snapshots of same fs"* ]]; then
	echo "RESULT BUG: snapshots in two pools: \`zfs snapshot $P1@a $P2@b\` says \"multiple snapshots of same fs not allowed\""
	exit 0
fi
if [[ $O2 == *"all snapshots must be in the same pool"* && $O3 == *"all snapshots must be in the same pool"* ]]; then
	echo "RESULT OK: snapshots in two pools: \"all snapshots must be in the same pool\" (also for $P1/$P10); one dataset twice still says \"multiple snapshots of same fs not allowed\""
	exit 0
fi
echo "RESULT FAIL: unexpected message for snapshots in two pools: $(printf '%s' "$O2$O3" | tr '\n' ' ')"
