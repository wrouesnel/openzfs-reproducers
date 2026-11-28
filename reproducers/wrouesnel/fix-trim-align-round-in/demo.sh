#!/bin/bash
# demo.sh -- wrouesnel/fix-trim-align-round-in (openzfs/zfs#14513: data
# corruption after TRIM on SSDs used with ashift=9).
#
# The two disks are emulated SSDs (ftl_nbd.py, served to the kernel's nbd
# driver): 512-byte sectors and TRIM, like the reporter's drive, but an FTL
# with 4K pages that drops a whole page when a TRIM covers only part of it
# (mode "out").  On an ashift=9 pool, ZFS trims free ranges to the sector,
# so a range that starts or ends inside a 4K page takes the live data
# sharing that page with it, on both sides of a mirror at once.
#
# A two-way ashift=9 mirror gets ~4000 small files and some big ones; 40%
# are removed; `zpool trim -w`; export, import, scrub twice.
#   master: the drive sees partial-page TRIMs, the scrubs find checksum
#           errors on both legs that can't be repaired, `zpool status -v`
#           lists permanent errors in files, and sha256 sums don't match
#   fix:    zfs_trim_align_shift=12 (the new, opt-in module parameter;
#           default 0) rounds every TRIM in to 4K: no partial-page TRIM
#           reaches the drive and the pool and every file stay intact
# TRIM_ALIGN_SHIFT (podman run -e TRIM_ALIGN_SHIFT=0 IMAGE) sets the
# parameter on the fix build (default 12), to show that 0 still corrupts.
# `zpool status -v` is shown after every step.
set -u
. /etc/demo-env 2>/dev/null
eval "$(zr env 2>/dev/null)"
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/demo/bin LANG=C
P=trimpool W=/w FTL=out
x() { echo "# $*"; "$@"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
step() { echo; echo "=== $*"; }
status() {	# zpool status -v, the error list cut at 40 lines
	echo "# zpool status -v $P"
	zpool status -v $P | awk '/^errors: Permanent/ {e=1} e && n++ >= 41 {m++; next} {print} END {if (m) printf "        ... and %d more\n", m}'
}

PARAM=/sys/module/zfs/parameters/zfs_trim_align_shift
if [ -e $PARAM ]; then
	SHIFT=${TRIM_ALIGN_SHIFT:-12}
	echo "$SHIFT" >$PARAM || die "cannot set zfs_trim_align_shift=$SHIFT"
	ALIGN="zfs_trim_align_shift=$(cat $PARAM)$([ -z "${TRIM_ALIGN_SHIFT:-}" ] && echo ' (the demo turns it on; its default is 0)')"
else
	ALIGN="no zfs_trim_align_shift in this build"
fi
step "openzfs#14513 TRIM on 4K-page SSDs with ashift=9 ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build), kernel $(uname -r))"
echo "   $ALIGN"

step "two emulated SSDs: 512-byte sectors, TRIM, an FTL that drops a whole 4K page on a partial-page TRIM"
mkdir -p $W
mkfs.ext4 -q -F "$DEMO_DISK" && mount "$DEMO_DISK" $W || die "cannot make the run disk"
modprobe nbd nbds_max=2 || die "no nbd module"
for n in 0 1; do
	truncate -s 1100M $W/d$n.img; : >$W/trim$n.log
	python3 /demo/ftl_nbd.py serve /dev/nbd$n $W/d$n.img $FTL $W/trim$n.log &
done
for i in $(seq 50); do [ "$(cat /sys/block/nbd1/size 2>/dev/null)" -gt 0 ] 2>/dev/null && break; sleep 0.2; done
for n in 0 1; do
	q=/sys/block/nbd$n/queue
	echo "   nbd$n: $(($(cat /sys/block/nbd$n/size) / 2048)) MiB, logical=$(cat $q/logical_block_size) physical=$(cat $q/physical_block_size) discard_granularity=$(cat $q/discard_granularity)"
done
[ "$(cat /sys/block/nbd1/queue/discard_granularity)" = 512 ] || die "the emulated disks don't support TRIM"
udevadm settle 2>/dev/null

step "an ashift=9 mirror on them"
x zpool create -f -o ashift=9 -o cachefile=none -O compression=off -O atime=off -m /$P $P mirror /dev/nbd0 /dev/nbd1 ||
    die "zpool create failed"
zfs create $P/fs
status

step "fill: 4000 small files (0.5-32K) and 40 big ones (1-6M), then remove 40% of them"
for i in $(seq 1 40); do head -c $(( (RANDOM % 6 + 1) * 1024 * 1024 )) /dev/urandom >/$P/fs/big_$i; done
for i in $(seq 1 4000); do head -c $(( (RANDOM % 64 + 1) * 512 )) /dev/urandom >/$P/fs/f_$i; done
sync; zpool sync $P
for f in /$P/fs/*; do [ $((RANDOM % 100)) -lt 40 ] && rm -f "$f"; done
sync; zpool sync $P
(cd /$P/fs && find . -type f | sort | xargs sha256sum) >$W/manifest
echo "   $(wc -l <$W/manifest) files left, $(du -sh /$P/fs | cut -f1); their sha256 sums saved"
status

step "TRIM the free space"
x zpool trim -w $P
sync; zpool sync $P
status
for n in 0 1; do
	awk -v n=$n '{t++; b += $2; if ($1 % 4096 || ($1 + $2) % 4096) p++; x += ($4 > $2) ? $4 - $2 : 0}
	    END {printf "   nbd%d: %d TRIMs, %d MB; %d start or end inside a 4K page; %d bytes of live data dropped beside them\n", n, t, b / 1e6, p, x}' $W/trim$n.log
done
partial=$(awk '$1 % 4096 || ($1 + $2) % 4096' $W/trim0.log $W/trim1.log | wc -l)
trims=$(cat $W/trim0.log $W/trim1.log | wc -l)

step "export, drop the caches, import"
x zpool export $P
sync; echo 3 >/proc/sys/vm/drop_caches
x zpool import -o cachefile=none -d /dev $P || die "zpool import failed"
status

step "scrub"
x zpool scrub -w $P
status
step "scrub again (what is left now is permanent)"
x zpool scrub -w $P
status

step "the files against their sha256 sums"
bad=$(cd /$P/fs && sha256sum -c $W/manifest 2>/dev/null | grep -c ': FAILED')
(cd /$P/fs && sha256sum -c $W/manifest 2>/dev/null | grep ': FAILED' | head -5)
echo "   $bad of $(wc -l <$W/manifest) files differ"
cks=$(zpool status -p $P | awk '$1 ~ /^nbd/ {s += $5} END {print s + 0}')
scrub=$(zpool status $P | sed -n 's/.*scan: scrub repaired \(.*\)/\1/p')
perm=$(zpool status -v $P | sed -n '/^errors: Permanent/,$p' | grep -c '^[[:space:]]')

step "end state"
status
x zpool export $P
for n in 0 1; do python3 /demo/ftl_nbd.py disconnect /dev/nbd$n; done
wait
echo
what="$trims TRIMs ($partial partial-page), checksum errors on the legs: $cks, last scrub: repaired $scrub, permanent-error files: $perm, sha256 mismatches: $bad ($ALIGN)"
if [ "$trims" -eq 0 ]; then
	echo "RESULT ERROR: nothing was trimmed: $what"; exit 2
elif [ "$bad" -gt 0 ] || [ "$perm" -gt 0 ] || [ "$cks" -gt 0 ]; then
	echo "RESULT BUG: data lost after TRIM: $what"; exit 1
elif [ "$partial" -eq 0 ]; then
	echo "RESULT OK: every TRIM was 4K-aligned and the pool and files are intact: $what"
else
	echo "RESULT ERROR: partial-page TRIMs reached the drive but nothing was lost: $what"; exit 2
fi
