#!/bin/bash
# demo.sh -- openzfs/zfs#20151 (@tigerblue77): on almalinux8 (EL8, Python
# 3.6.8) the ZTS test runner never kills a test that runs past its timeout.
# Cmd.run() arms threading.Timer(timeout, kill_cmd); kill_cmd() first builds
# the -O debug dump whenever /dev/kmsg exists, with
# run(..., capture_output=True, text=True), and only then sends the kill.
# Both keywords need Python 3.7: on 3.6 subprocess.run() raises TypeError,
# the Timer thread dies before the kill, and the runner waits for the test
# to finish by itself. In CI a hung test then takes the VM's remaining tests
# with it, and the almalinux8 job runs to its 300-minute limit with no
# summary for that VM.
#
# The demo runs each build's own test-runner.py (the repro image: openzfs
# master's; the fixed image: the PR head's) under EL8's python3 3.6.8, in a
# chroot of an AlmaLinux 8 root (/demo/payload/almalinux8/common/root), on a
# runfile with one test, `sleep 120`, and timeout = 3. It runs it twice: as
# CI does (-O, the timeout debug dump to /dev/kmsg) and without -O. A 40 s
# guard (timeout 40) stops a runner that never kills its test. The fake
# `sudo` (/demo/stubs/sudo, first in PATH) drops sudo's options: the VM is
# root. The OpenZFS modules of the build are loaded but not used: the bug
# is in the runner.
#   repro: Thread-1 TypeError ('capture_output'), the test still running at
#          20 s, the runner stopped by the guard -> RESULT BUG
#   fixed: the test is [KILLED] after 3 s in both runs -> RESULT OK
set -u
. /etc/demo-env 2>/dev/null
build=${DEMO_BUILD:-${1:-repro}}
P=/demo/payload/almalinux8 R=/demo/payload/almalinux8/common/root
runner=$P/$build/test-runner.py
# (EL8's /usr/bin/python3 is an absolute alternatives link: test it in the chroot)
[ -e "$R/usr/libexec/platform-python3.6" ] && chroot "$R" /usr/bin/python3 -V >/dev/null 2>&1 ||
	{ echo "RESULT ERROR: no AlmaLinux 8 root with python3 at $R"; exit 2; }
[ -f "$runner" ] || { echo "RESULT ERROR: no test runner for build '$build' ($runner)"; exit 2; }
mountpoint -q "$R/tmp" || mount -t tmpfs tmpfs "$R/tmp"
mountpoint -q "$R/proc" || mount -t proc proc "$R/proc"
mountpoint -q "$R/dev" || mount -o bind /dev "$R/dev"
mountpoint -q "$R/w" || mount -o bind /demo "$R/w"
inroot() { chroot "$R" /usr/bin/env -i PATH=/w/stubs:/usr/bin:/usr/sbin HOME=/root PYTHONUNBUFFERED=1 "$@"; }
# the runner kills a test with `sudo kill -TERM PID` (util-linux's kill on EL8)
[ -x "$R/usr/bin/kill" ] || { echo "RESULT ERROR: no kill program in the AlmaLinux 8 root"; exit 2; }

echo "# $build build: $(sed -n 's/^\([a-z]*\): //p' $P/$build/SOURCES.txt)"
echo "# python in the chroot: $(inroot python3 -V 2>&1)  ($(. $R/etc/os-release; echo "$PRETTY_NAME"))"
echo "# runfile (/demo/t.run):"; sed 's/^/    /' /demo/t.run
echo "# kill_cmd() of this runner:"
grep -nE 'capture_output|text=True|universal_newlines|def kill_cmd|def dump_debug_info' "$runner" | sed 's/^/    /'

killed=0 hung=0 runs=0 why=
for opt in -O ""; do
	runs=$((runs + 1))
	echo; echo "=== run $runs: test-runner.py ${opt:-(no -O)} under python3 3.6, 40 s guard"
	rm -rf "$R/tmp/zts-out"; mkdir -p "$R/tmp/zts-out"
	klines=$(dmesg | wc -l)
	(sleep 20; echo "--- at 20 s (the test's timeout is 3 s), its sleep 120:"
	 for p in /proc/[0-9]*; do c=$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null); case $c in *"sleep 120"*) echo "    pid ${p#/proc/}: still running";; esac; done) &
	watch=$!
	start=$(date +%s)
	out=$(inroot timeout 40 python3 "/w/payload/almalinux8/$build/test-runner.py" -c /w/t.run -i /w/tests -o /tmp/zts-out $opt 2>&1); rc=$?
	t=$(( $(date +%s) - start ))
	echo "$out" | sed 's/^/    /'
	[ $t -lt 20 ] && { kill $watch 2>/dev/null; }
	wait $watch 2>/dev/null
	echo "--- runner rc=$rc after ${t}s (124 = stopped by the 40 s guard)"
	echo "--- kernel log during this run (the -O dump of a runner that reaches its kill; first 6 lines):"
	dmesg | tail -n +$((klines + 1)) | head -6 | cut -c1-160 | sed 's/^/    /'
	for p in /proc/[0-9]*; do c=$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null); case $c in *"sleep 120"*) echo "--- cleanup: killing the leftover sleep 120 (pid ${p#/proc/}; a kill stops the test's shell, not its child)"; kill "${p#/proc/}" 2>/dev/null;; esac; done
	if [ "$rc" = 124 ]; then
		hung=$((hung + 1))
		te=$(echo "$out" | grep -m1 -o "TypeError: .*") || te=
		why+=" run $runs (${opt:-no -O}): not killed${te:+, $te};"
	elif echo "$out" | grep -q '\[KILLED\]'; then
		killed=$((killed + 1))
	else
		why+=" run $runs (${opt:-no -O}): no KILLED line (rc $rc);"
	fi
done
echo
if [ "$hung" -gt 0 ]; then
	echo "RESULT BUG: the ZTS runner never killed the timed-out test under Python 3.6 ($build build;${why%;})"
	exit 1
elif [ "$killed" = "$runs" ]; then
	echo "RESULT OK: the ZTS runner KILLED the timed-out test after 3 s under Python 3.6, with and without -O ($build build)"
	exit 0
fi
echo "RESULT ERROR: unexpected runner result ($build build;${why%;})"
exit 2
