#!/bin/bash
# prep.sh ROOT -- run in the userland builder by builder/in/demo-disk.sh after
# the ZTS scripts are packed.  It edits this image's copy of the runner
# (ROOT/demo.sh = builder/in/zts-run.sh):
#   - after the oops watcher starts, it starts /demo/low_memory.sh in the
#     background: once the test exports its pool, the ARC reports the
#     system low on memory for 25 s (zfs_arc_sys_free = all memory), as on
#     the memory-starved CI runner;
#   - just before the RESULT, it prints low_memory.sh's log.
# Any edit not applying exactly once fails the build.
set -euo pipefail
R=${1:?root}
f=$R/demo.sh
n=$(grep -c '^	oops_watch$' "$f" || true)
[ "$n" = 1 ] || { echo "prep.sh: the runner's oops_watch call not found ($n)" >&2; exit 1; }
sed -i '/^	oops_watch$/a\	# (prep.sh of this reproducer) low memory after the export, as on the CI runner, beside the tests\
	( PATH=/usr/sbin:/usr/bin:/sbin:/bin /demo/low_memory.sh 25 >/run/zts/low_memory.log 2>&1 ) \&' "$f"
n=$(grep -c '^	if \[ -n "\$fails" \]; then$' "$f" || true)
[ "$n" = 1 ] || { echo "prep.sh: the runner's RESULT block not found ($n)" >&2; exit 1; }
sed -i '/^	if \[ -n "\$fails" \]; then$/i\	# (prep.sh of this reproducer) the low-memory window\
	echo "# low memory after the export (low_memory.sh):"; fold -s -w 76 /run/zts/low_memory.log 2>/dev/null | sed "s/^/    /"' "$f"
for L in repro fixed; do
	[ -f "$R/zts/$L/tests.list" ] && echo "prep.sh: $L ($(head -1 "$R/zts/$L/commit")): $(cut -d' ' -f2 "$R/zts/$L/tests.list" | tr '\n' ' ')"
done
{
	echo
	echo "# ======== low_memory.sh (this reproducer; prep.sh starts it beside the tests)"
	cat "$R/low_memory.sh"
} >>"$f"
