#!/bin/bash
# prep.sh ROOT -- run in the userland builder by builder/in/demo-disk.sh after
# the ZTS scripts are packed.  It edits this image's copy of the runner
# (ROOT/demo.sh = builder/in/zts-run.sh):
#   - after the oops watcher starts, it starts /demo/slow_expand.sh in the
#     background: after each raidz expansion the test makes, every I/O to the
#     pool's leaves is delayed 1000 ms, one at a time, for 20 s (the slow CI
#     runner), while the new space is being added;
#   - just before the RESULT, it prints slow_expand.sh's log.
# Any edit not applying exactly once fails the build.
set -euo pipefail
R=${1:?root}
f=$R/demo.sh
n=$(grep -c '^	oops_watch$' "$f" || true)
[ "$n" = 1 ] || { echo "prep.sh: the runner's oops_watch call not found ($n)" >&2; exit 1; }
sed -i '/^	oops_watch$/a\	# (prep.sh of this reproducer) a slow pool after each raidz expansion, as on the CI runner, beside the tests\
	( PATH=/usr/sbin:/usr/bin:/sbin:/bin /demo/slow_expand.sh 1000 20 >/run/zts/slow_expand.log 2>&1 ) \&' "$f"
n=$(grep -c '^	if \[ -n "\$fails" \]; then$' "$f" || true)
[ "$n" = 1 ] || { echo "prep.sh: the runner's RESULT block not found ($n)" >&2; exit 1; }
sed -i '/^	if \[ -n "\$fails" \]; then$/i\	# (prep.sh of this reproducer) the slow pool after each expansion\
	echo "# the delays after each raidz expansion (slow_expand.sh):"; fold -s -w 76 /run/zts/slow_expand.log 2>/dev/null | sed "s/^/    /"' "$f"
for L in repro fixed; do
	[ -f "$R/zts/$L/tests.list" ] && echo "prep.sh: $L ($(head -1 "$R/zts/$L/commit")): $(cut -d' ' -f2 "$R/zts/$L/tests.list" | tr '\n' ' ')"
done
{
	echo
	echo "# ======== slow_expand.sh (this reproducer; prep.sh starts it beside the tests)"
	cat "$R/slow_expand.sh"
} >>"$f"
