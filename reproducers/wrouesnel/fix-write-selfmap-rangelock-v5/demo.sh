#!/bin/bash
# demo.sh -- what a write does on Linux when a page of its source can't be
# read for a moment while it's copied, and can be read again right after.
# The source is mmap(2)ed from a small FUSE file system that fails that one
# read (passing_fault.c).
#
#   part 1, lost-log.sh: write(2) and fsync(2) succeed, then the machine
#           crashes before the txg syncs
#     bug: what was copied before the failure has the old data again
#   part 2, shift.sh: the block that was being copied isn't cached
#     bug: the write fails with EFAULT, and a write of more than 32M first
#          puts data from the wrong place in the source into the file
#
# Run as root: /demo/demo.sh, about 25 s.
set -u
cd "$(dirname "$0")" || exit 2
r=()
n=0
for part in lost-log shift; do
	n=$((n + 1))
	echo "=== part $n: $part"
	export PART_RESULT=/tmp/$part.result
	echo "no result" >$PART_RESULT
	bash ./$part.sh
	echo
	r+=("$(cat $PART_RESULT)")
done
case "${r[0]}|${r[1]}" in
"BUG"*"|BUG"*)
	echo "RESULT BUG: fsynced data was lost in a crash, and data from the wrong place was written"; exit 1 ;;
"OK"*"|OK"*)
	echo "RESULT OK: every write succeeded, and its data is right, also after the crash" ;;
*)	echo "RESULT ERROR: ${r[0]} / ${r[1]}"; exit 2 ;;
esac
