#!/bin/bash
# demo.sh -- openzfs/zfs#20134 (@cgorski-airtime): the redaction list of a
# bookmark with more than 36 redaction snapshots keeps its header (the
# snapshot list) in a spill block.  master allocates that list object with
# a bonus length of 0, so its dnode gets three block pointers, and the third
# overlaps the spill block pointer at the end of the 512-byte dnode.  While
# the list fits in two 128K blocks (8192 entries of 32 bytes) nothing shows;
# the 8193rd redacted block needs a third block, its pointer is written over
# the spill block pointer, and the sync panics in dbuf_write_ready():
#   PANIC: POOL: blkptr at ... has invalid COMPRESS 52
# `zfs redact` never returns and the pool's sync is stopped.
#
# The demo: a file of 512-byte records, NSNAP clones that each overwrite the
# same NMOD blocks (every other one; a block is redacted only if every
# redaction snapshot changed it), then `zfs redact` with all NSNAP snapshots.
#   repro (master):   the panic above, RESULT BUG
#   fixed (the PR):   zfs redact completes; the list's dnode has 1 block
#                     pointer plus the spill block, grows through an
#                     indirect block; the redacted send/receive, the
#                     scrub and zdb -bcc are clean, RESULT OK
set -u
. /etc/demo-env 2>/dev/null
P=rl20134 NSNAP=${NSNAP:-40} NMOD=${NMOD:-8193}
x() { echo "# $*"; "$@" 2>&1; }
status() { echo "# zpool status -v $P"; timeout 30 zpool status -v $P 2>&1 | sed 's/^/    /'; }
kmsg() { dmesg | tail -n +$((kmsg0 + 1)); }

echo "=== openzfs/zfs#20134: zfs redact with $NSNAP redaction snapshots and $NMOD redacted blocks ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool export -a 2>/dev/null
x zpool create -f -o ashift=9 -O compression=off $P "$DEMO_DISK" ||
    { echo "RESULT ERROR: zpool create failed on $DEMO_DISK"; exit 2; }
status
x zfs create -o recordsize=512 $P/fs || { echo "RESULT ERROR: zfs create"; exit 2; }
NREC=$((NMOD * 2 + 16))
echo "# the base file: $NREC records of 512 bytes"
stride_dd -i /dev/urandom -o /$P/fs/f -b 512 -c $NREC -s 1 || { echo "RESULT ERROR: stride_dd"; exit 2; }
x zfs snapshot $P/fs@s
echo "# $NSNAP clones of $P/fs@s, each overwriting the same $NMOD blocks (every other one), each snapshotted"
snaps=
for i in $(seq $NSNAP); do
	zfs clone $P/fs@s $P/c$i || { echo "RESULT ERROR: zfs clone $i"; exit 2; }
	stride_dd -i /dev/urandom -o /$P/c$i/f -b 512 -c $NMOD -s 2 || { echo "RESULT ERROR: stride_dd $i"; exit 2; }
	zfs snapshot $P/c$i@s; snaps="$snaps $P/c$i@s"
done
x zpool sync $P
status
echo "# feature@redaction_list_spill before: $(zpool get -H -o value feature@redaction_list_spill $P)"

echo; echo "# zfs redact $P/fs@s book $P/c1@s ... $P/c$NSNAP@s   (list: $NMOD entries = 3 blocks of 128K)"
kmsg0=$(dmesg | wc -l)
t0=$(date +%s)
zfs redact $P/fs@s book $snaps >/run/redact.out 2>&1 & rp=$!
done=0 panic=0
for _ in $(seq 600); do
	kmsg | grep -qE 'PANIC|VERIFY|ASSERT' && { sleep 3; panic=1; break; }
	kill -0 $rp 2>/dev/null || { done=1; break; }
	sleep 1
done
if [ $panic = 1 ]; then
	echo "# the kernel, $(( $(date +%s) - t0 ))s later:"
	kmsg | grep -E -A16 'PANIC|VERIFY|ASSERT' | sed 's/^\[[^]]*\] //' | head -24 | sed 's/^/    /'
	kill -0 $rp 2>/dev/null && echo "# zfs redact has not returned (the pool's sync is stopped)"
	status
	echo "# (the pool cannot be exported now: power the VM off)"
	echo "RESULT BUG: zfs redact panics: $(kmsg | grep -m1 -oE '(PANIC|VERIFY|ASSERT).*' | sed -E 's/blkptr at [0-9a-fx]+/blkptr at .../')"
	exit 1
fi
if [ $done = 0 ]; then
	status
	echo "RESULT ERROR: zfs redact neither returned nor panicked in 600 s"; exit 2
fi
wait $rp; rc=$?
cat /run/redact.out
echo "# zfs redact rc=$rc ($(( $(date +%s) - t0 ))s)"
[ $rc = 0 ] || { status; echo "RESULT ERROR: zfs redact failed (rc=$rc)"; exit 2; }
echo "# feature@redaction_list_spill after: $(zpool get -H -o value feature@redaction_list_spill $P)"
x zpool sync $P
status
bad=

echo; echo "# the bookmark (zdb -d $P/fs#book):"
zdb -d $P/fs#book 2>&1 | grep -E 'redaction_obj|Progress|Length' | sed 's/^/    /'
len=$(zdb -d $P/fs#book 2>/dev/null | sed -nE 's/.*Length: ([0-9]+).*/\1/p')
obj=$(zdb -d $P/fs#book 2>/dev/null | sed -nE 's/.*redaction_obj: ([0-9]+).*/\1/p')
[ "$len" = "$NMOD" ] || bad="$bad list Length ${len:-?}, want $NMOD;"

echo; echo "# the list object $obj in the MOS (zdb -dddd $P $obj):"
zdb -dddd $P "$obj" 2>&1 | sed -n '/Object/,$p' | head -8 | sed 's/^/    /'
# its on-disk dnode header: the meta-dnode block that holds it, raw
mb=$(zdb -dddddd $P 0 2>/dev/null | awk '$2 == "L0" { for (i = 3; i <= NF; i++) if ($i ~ /^[0-9a-f]+L\/[0-9a-f]+P$/) { print $1, $3, $i; break } }')
lsz=$(awk 'NR == 1 { split($3, a, "L"); print a[1] }' <<<"$mb")
if [ -n "$obj" ] && [ -n "$lsz" ]; then
	base=$(( (obj * 512) / 16#$lsz * 16#$lsz ))
	set -- $(awk -v b="$(printf %x $base)" '$1 == b { print $2, $3 }' <<<"$mb")
	off=$(cut -d: -f2 <<<"${1:-}") lp=${2:-}; lp=${lp%P}; lp=${lp/L\//\/}
	zdb -R $P "0:$off:$lp:dr" 2>/dev/null | tail -c $((16#$lsz)) >/run/mdn
	o=$(( (obj * 512) % 16#$lsz ))
	set -- $(od -An -tu1 -j $o -N 12 /run/mdn)
	nlevels=${3:-?} nblkptr=${4:-?} flags=${8:-0} bonuslen=$(( ${11:-0} * 256 + ${10:-0} ))
	xs=$(od -An -tu1 -j $((o + 12)) -N 1 /run/mdn | tr -d ' ')
	ssz=$((512 * (xs + 1)))
	spill=zero; od -An -tx1 -j $((o + ssz - 128)) -N 128 /run/mdn | grep -q '[1-9a-f]' && spill=set
	echo "# on-disk dnode: nlevels $nlevels, nblkptr $nblkptr, bonuslen $bonuslen, flags $flags (4 = SPILL_BLKPTR), spill block pointer $spill"
	[ "$nblkptr" = 1 ] || bad="$bad list dnode nblkptr $nblkptr, want 1;"
	[ $((flags & 4)) = 4 ] && [ $spill = set ] || bad="$bad list has no spill block;"
else
	bad="$bad could not read the list's dnode;"
fi

echo; echo "# redacted send and receive"
zfs send --redact book $P/fs@s >/run/s.zs 2>/run/e1; a=$?
zfs recv $P/r </run/s.zs 2>/run/e2; b=$?
echo "# zfs send --redact book $P/fs@s: rc=$a ($(stat -c %s /run/s.zs) bytes); zfs recv $P/r: rc=$b $(cat /run/e1 /run/e2 | head -c 300)"
rm -f /run/s.zs
[ $a$b = 00 ] || bad="$bad redacted send/recv rc=$a/$b;"
echo "# $P/r is a redacted dataset of $(zfs get -H -o value redact_snaps $P/r 2>&1 | tr ',' '\n' | wc -l) redaction snapshots"
x zpool scrub -w $P
status
timeout 30 zpool status -v $P | grep -q 'No known data errors' || bad="$bad scrub reports errors;"
x zpool export $P
echo "# zdb -bcc (exported):"
timeout 900 zdb -e -p "$(dirname "$DEMO_DISK")" -bcc $P >/run/zdb.out 2>&1; r=$?
grep -iE 'leak|error|assert|mismatch' /run/zdb.out | head -5 | sed 's/^/    /'
[ $r = 0 ] || bad="$bad zdb -bcc rc=$r;"
x zpool import -d "$(dirname "$DEMO_DISK")" $P
status
x zpool export $P

echo
if [ -n "$bad" ]; then
	echo "RESULT ERROR: zfs redact returned, but:${bad%;}"; exit 2
fi
echo "RESULT OK: zfs redact completed: $NSNAP snapshots, $NMOD entries, list dnode nblkptr 1 + spill block; redacted send/receive, scrub and zdb -bcc clean"
