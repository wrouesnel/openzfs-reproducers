#!/bin/bash
# demo.sh -- zfs-bug-hunt #268: a hung ztest run hangs zloop for good.
#
# In the zloop CI job a ztest run hung for over five hours with no output
# until the job's six-hour limit cancelled it (fork job 129579983318, seed
# 6950), and a cancelled job uploads no logs.  zloop's -t only decides
# whether to start another run, and ztest's -T and deadman cover only the
# child's main phase, so nothing bounds a run that hangs elsewhere.  The fix
# adds zloop -k SECONDS: a watchdog that, past that time, appends gdb
# backtraces of every ztest process (and its zdb) to ztest.out, kills them,
# and lets zloop store the run like a crash; zloop.yml passes -k 1800.
#
# This demo runs each build's own zloop.sh (from its commit: payload.sh) for
# one iteration with a fixed seed, the build's own ztest and zdb.  20 s into
# the ztest run it SIGSTOPs every ztest process: the stand-in for the CI
# hang.  If that build's zloop.yml passes -k, the demo passes -k 60 (the
# workflow's 1800 s, scaled down); then it waits up to 180 s for zloop.
# Builds:
#   bug  openzfs/zfs master: zloop has no -k (its zloop.yml passes none);
#        still waiting at 180 s with nothing stored -> "RESULT BUG"
#   fix  fix-zloop-ztest-timeout-v2-r1205: the watchdog kills the run at
#        60 s with backtraces, and zloop stores it -> "RESULT OK"
# Run as root:  /demo/demo.sh       about 2-4 minutes.
set -u
. /etc/demo-env 2>/dev/null
build=${DEMO_BUILD:-${1:-repro}}
die() { echo "RESULT ERROR: $*"; exit 2; }
src=$(ls -d /demo/payload/*/"$build" 2>/dev/null | head -1)
[ -f "$src/zloop.sh" ] || die "no zloop.sh for build $build"
W=/var/tmp/zl; umount $W 2>/dev/null; mkdir -p $W
if [ -n "${DEMO_DISK:-}" ]; then
	mke2fs -q -F -t ext4 "$DEMO_DISK" >/dev/null 2>&1 && mount "$DEMO_DISK" $W || die "no file system on $DEMO_DISK"
fi
mkdir -p $W/bin $W/core $W/vdev
cp "$src/zloop.sh" $W/bin/zloop.sh; chmod +x $W/bin/zloop.sh
# zloop.sh sources common.sh beside it (configure makes it from
# scripts/common.sh.in): only the tool paths it uses
cat >$W/bin/common.sh <<EOC
ZTEST=$(command -v ztest)
ZDB=$(command -v zdb)
EOC
echo "# $(cat "$src/SOURCES.txt" 2>/dev/null)"
echo "# zloop.yml of this build runs:"
grep -n 'zloop.sh' "$src/zloop.yml" | sed 's/^ */    /'
k=; grep -q 'zloop.sh.* -k ' "$src/zloop.yml" && k="-k 60"
cmd="$W/bin/zloop.sh -t 600 -I 1 -S 4242 -m 1 $k -c $W/core -f $W/vdev -- -T 120 -P 60"
echo "# cd $W && $cmd"
cd $W
$cmd >$W/zloop.log 2>&1 &
zl=$!
# the hang: find the ztest run, let it work 20 s, then stop all of it
pids() { for c in /proc/[0-9]*/comm; do [ "$(cat "$c" 2>/dev/null)" = ztest ] && { p=${c#/proc/}; echo "${p%/comm}"; }; done; }
for ((i = 0; i < 300; i++)); do [ -n "$(pids)" ] && break; sleep 0.1; done
[ -n "$(pids)" ] || { cat $W/zloop.log; die "ztest did not start"; }
t0=$SECONDS
sleep 20
stopped=$(pids | tr '\n' ' ')
kill -STOP $stopped 2>/dev/null
echo "# $(date +%T) 20 s into the run: SIGSTOP to every ztest process ($stopped) -- the hang"
while kill -0 $zl 2>/dev/null && [ $((SECONDS - t0)) -lt 180 ]; do sleep 1; done
el=$((SECONDS - t0))
if kill -0 $zl 2>/dev/null; then
	hung=1
	echo "# $(date +%T) zloop still running $el s after the ztest run started; ztest stopped since 20 s"
	echo "# ps of zloop's processes:"; ps -o pid,stat,etime,args 2>/dev/null | grep -E 'zloop|ztest|zdb' | grep -v grep | sed 's/^/    /'
	kill -9 $(pids) $zl 2>/dev/null; wait $zl 2>/dev/null
else
	hung=0; wait $zl; echo "# $(date +%T) zloop exited ($?) $el s after the ztest run started"
fi
# zloop moves a stored run's logs into the core directory
out=$W/ztest.out hist=$W/ztest.history
d=$(find $W/core -mindepth 1 -maxdepth 1 -type d | head -1)
[ -n "$d" ] && [ -f "$d/ztest.out" ] && out=$d/ztest.out hist=$d/ztest.history
echo "# zloop's output:"; sed 's/^/    /' $W/zloop.log | tail -15
echo "# ztest.history ($hist):"; sed 's/^/    /' $hist 2>/dev/null | tail -8
echo "# watchdog lines and backtrace excerpt in $out:"
grep -n -E '\*\*\* |^Thread [0-9]+ \(|^#[0-9]+ ' $out 2>/dev/null | head -12 | sed 's/^/    /'
echo "# $(grep -c '^#[0-9]' $out 2>/dev/null) backtrace frames in ztest.out"
echo "# stored runs in $W/core:"; ls -R $W/core 2>/dev/null | head -20 | sed 's/^/    /'
stored=$(find $W/core -mindepth 1 -maxdepth 1 -type d | wc -l)
wd=$(grep -c 'still running after' $out 2>/dev/null)
cd /; umount $W 2>/dev/null
if [ $hung = 1 ]; then
	echo "RESULT BUG: zloop still waiting on the stopped ztest after $el s, nothing stored ($stored runs in the core directory)"
elif [ "$stored" -gt 0 ] && [ "${wd:-0}" -gt 0 ]; then
	echo "RESULT OK: zloop's watchdog killed the hung ztest after 60 s, with backtraces, and stored the run"
else
	echo "RESULT ERROR: zloop exited without storing the hung run (stored $stored)"; exit 2
fi
