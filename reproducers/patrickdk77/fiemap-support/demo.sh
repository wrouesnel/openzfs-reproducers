#!/bin/bash
# demo.sh -- openzfs/zfs#20429 (@patrickdk77): FIEMAP on ZFS (Linux).
#
# Files with known layouts are written to a pool on one disk and mapped with
# filefrag -v straight away, without a sync (FIEMAP itself writes out what is
# dirty).  Then every address is checked twice:
#   zdb    each data block zdb shows must lie in an extent, at the same address
#   disk   for uncompressed data, the bytes at that address on the pool's disk
#          must be the file's bytes (allocations start 4 MiB into the disk)
# and the flags must fit: encoded for compressed blocks, inline for a block
# kept in its block pointer, shared for a clone.
#
#   plain   1 MiB of random data          tiny    4 KiB that compresses into
#   holes   blocks 0, 3 and 7 of 8                the block pointer
#   zip     512 KiB of text, lz4          clone   a clone of plain
#
# repro (master): filefrag gets no map.  fixed (the PR): RESULT OK.
set -u
. /etc/demo-env 2>/dev/null
P=fmap
x() { echo "# $*"; "$@" 2>&1; }

echo "=== FIEMAP ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null), kernel $(uname -r))"
zpool destroy $P 2>/dev/null
x zpool create -f -o cachefile=none -O recordsize=128k -O compression=off $P "$DEMO_DISK" &&
    x zfs create $P/off && x zfs create -o compression=lz4 $P/lz4 ||
    { echo "RESULT ERROR: no pool"; exit 2; }

dd if=/dev/urandom of=/$P/off/plain bs=128k count=8 status=none
for b in 0 3 7; do
	dd if=/dev/urandom of=/$P/off/holes bs=128k count=1 seek=$b conv=notrunc status=none
done
for ((i = 0; i < 14000; i++)); do echo "line $i of a text that compresses, $((i * 7919 % 1000))"; done |
    head -c 524288 > /$P/lz4/zip
printf 'a%.0s' {1..4096} > /$P/lz4/tiny
x zpool sync $P		# only so that the source can be cloned
clonefile -r /$P/off/plain /$P/off/clone 0 0 1048576 >/dev/null ||
    { echo "RESULT ERROR: clonefile failed"; exit 2; }
# dirty again: the map below has to write this block out first
dd if=/dev/urandom of=/$P/off/holes bs=128k count=1 seek=7 conv=notrunc status=none

declare -A MAP
nomap=0
for f in off/plain off/holes lz4/zip lz4/tiny off/clone; do
	echo; echo "# filefrag -v -b512 /$P/$f      (units of 512 bytes)"
	MAP[$f]=$(filefrag -v -b512 /$P/$f 2>&1)
	echo "${MAP[$f]}"
	grep -qE '^ +0: ' <<<"${MAP[$f]}" || nomap=$((nomap + 1))
done
echo
if [ $nomap = 5 ]; then
	x zpool status -v $P; x zpool export $P
	echo "RESULT UNSUPPORTED: filefrag got no map of any file"
	exit 0
fi

bad=0 blocks=0 read=0
err() { echo "    WRONG: $*"; bad=$((bad + 1)); }
check() {	# FILE FLAG: compare the map of FILE; FLAG must be on every extent
	local f=$1 flag=$2 obj ds=$P/${1%/*} n=0 e log phys len fl s0 s1 p0 off dva asize want hit nz=0
	local -a S0=() S1=() P0=() FL=() used=()
	grep -E '^ +[0-9]+: ' <<<"${MAP[$f]}" > /run/extents
	while IFS=: read -r e log phys len fl; do
		s0=$((${log%%..*})) s1=$((${log##*..})) p0=$((${phys%%..*}))
		# filefrag shows inline extents in bytes
		[[ $fl == *inline* ]] && s0=$((s0 / 512)) s1=$(((s1 + 1) / 512 - 1))
		S0+=($s0) S1+=($s1) P0+=($p0) FL+=("$fl")
	done < /run/extents
	for ((e = 0; e < ${#S0[@]}; e++)); do
		[ -z "$flag" ] || [[ ${FL[e]} == *$flag* ]] || err "$f extent $e isn't $flag"
	done
	obj=$(stat -c %i /$P/$f)
	zdb -ddddd "$ds" "$obj" 2>/dev/null | awk '$2 == "L0" {
		if ($0 ~ /EMBEDDED/) d = "EMBEDDED"; else { split($3, a, ":"); d = a[2] " " a[3] }
		print $1, d }' > /run/blocks
	while read -r off dva asize; do
		off=$((16#$off)); [ "$dva" = EMBEDDED ] || dva=$((16#$dva))
		n=$((n + 1)) hit=0
		for ((e = 0; e < ${#S0[@]}; e++)); do
			[ $((off / 512)) -ge ${S0[e]} ] && [ $((off / 512)) -le ${S1[e]} ] || continue
			hit=1
			[ "$dva" = EMBEDDED ] && break
			# compressed blocks take less space on disk than in the
			# file: in one extent they follow each other there
			if [[ ${FL[e]} == *encoded* ]]; then
				want=$((P0[e] + used[e]))
				used[e]=$((used[e] + 16#$asize / 512))
			else
				want=$((P0[e] + off / 512 - S0[e]))
			fi
			[ $want = $((dva / 512)) ] ||
			    err "$f at $off: zdb $((dva / 512)), FIEMAP $want"
			[[ ${FL[e]} == *encoded* ]] && break
			# the file's bytes, read from the disk at FIEMAP's address
			[ "$(dd if="$DEMO_DISK" bs=512 skip=$((8192 + P0[e] + off / 512 - S0[e])) count=256 status=none | sha256sum)" = \
			  "$(dd if=/$P/$f bs=512 skip=$((off / 512)) count=256 status=none | sha256sum)" ] ||
			    err "$f at $off: other bytes on the disk"
			read=$((read + 1))
			break
		done
		[ $hit = 1 ] || err "$f at $off: in zdb, not in the map"
	done < /run/blocks
	# every extent must hold as many blocks as it is long: no data in holes
	for ((e = 0; e < ${#S0[@]}; e++)); do nz=$((nz + S1[e] - S0[e] + 1)); done
	[ $((nz * 512)) = "$3" ] || err "$f: the map covers $((nz * 512)) bytes, the data is $3"
	[ $n -gt 0 ] || err "$f: zdb shows no blocks"
	blocks=$((blocks + n))
	printf '    %-10s %d extents, %d blocks in zdb\n' "$f" ${#S0[@]} $n
}
x zpool sync $P
echo "# each map against zdb -ddddd and the bytes on $DEMO_DISK:"
check off/plain shared 1048576		# plain and its clone share their blocks
check off/clone shared 1048576
check off/holes "" 393216
check lz4/zip encoded 524288
check lz4/tiny inline 4096

echo
x zpool status -v $P
x zpool export $P
if [ $bad = 0 ] && [ $read = 19 ]; then
	echo "RESULT OK: every address FIEMAP gave is right ($blocks blocks as in zdb, $read of them read back from the disk)"
else
	echo "RESULT BUG: $bad differences ($blocks blocks, $read read back, 19 expected)"
fi
