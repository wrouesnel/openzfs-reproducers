#!/bin/bash
# demo.sh -- zfs send -R of a tree whose send root is a clone of its own
# child (openzfs/zfs#6066, PR #19692).
#
#   cs/top/a        file1, @s1
#   cs/top/a/c      clone of a@s1, file2; then "zfs promote cs/top/a/c"
#   -> cs/top/a is now a clone of cs/top/a/c@s1: the send root depends on
#      one of its own descendants, and a recursive send can't put either first.
#   zfs snapshot -r cs/top/a@final; zfs send -R cs/top/a@final | zfs receive cd/r
#
# Builds:
#   bug  openzfs/zfs master (the PR's merge base): libzfs can't order the
#        streams; a debug build aborts (Assertion 'progress' failed)
#        -> "RESULT BUG: zfs send -R ... aborted/failed ..."
#   fix  ooonea/zfs care/receive-clone-cycles-certified-20261102 (#19692):
#        the descendant is sent first and the clone relationship is restored
#        on receive -> "RESULT OK: the received tree matches ..."
# Run as root:  /demo/demo.sh       well under a minute.
set -u
S=cs D=cd IMG=/var/tmp/ccyc
SNAP=$S/top/a@final SR=$S/top/a DR=$D/r

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
tree() { echo; echo "## zfs list -r -t all -o name,origin $1"; zfs list -r -t all -o name,origin "$1" | sed 's/^/   /'; echo; }
w() { echo "# write 64K of random data to $1/$2"; dd if=/dev/urandom of="$(zfs get -H -o value mountpoint "$1")/$2" bs=64k count=1 status=none; }
holds() { zfs list -H -r -t snapshot -o name "$1" | xargs -r zfs holds -H | grep -c '\.send-'; }

zpool destroy -f $S 2>/dev/null; zpool destroy -f $D 2>/dev/null
rm -f $IMG.s $IMG.d $IMG.zs $IMG.err
truncate -s 512m $IMG.s $IMG.d
run zpool create -f -O mountpoint=/$S $S $IMG.s || die "zpool create $S"
run zpool create -f -O mountpoint=/$D $D $IMG.d || die "zpool create $D"

step "1. cs/top/a with a child cs/top/a/c cloned from a@s1"
run zfs create $S/top
run zfs create $S/top/a
w $SR file1
run zfs snapshot $SR@s1
run zfs clone $SR@s1 $SR/c
w $SR/c file2
w $SR file3
tree $S

step "2. zfs promote cs/top/a/c: the send root becomes a clone of its own child"
run zfs promote $SR/c || die "promote failed"
echo "-> origin of $SR: $(zfs get -H -o value origin $SR)"
run zfs snapshot -r $SNAP
tree $S

step "3. zfs send -R $SNAP > stream"
echo "# zfs send -R $SNAP > $IMG.zs"
timeout 60 zfs send -R $SNAP >$IMG.zs 2>$IMG.err
rc=$?
sed 's/^/   /' $IMG.err
bytes=$(wc -c <$IMG.zs)
h=$(holds $S)
echo "-> exit $rc, $bytes bytes of stream, $h .send- holds left"
[ $rc -ge 128 ] && echo "-> killed by signal $((rc - 128))$([ $rc = 134 ] && echo ' (SIGABRT)')"
[ $rc = 124 ] && echo "-> timed out after 60 s"
tree $S

if [ $rc != 0 ]; then
	zpool export $S; zpool export $D
	echo "RESULT BUG: zfs send -R of a send root that is a clone of its own child failed (exit $rc$([ $rc = 134 ] && echo ', SIGABRT'), $bytes bytes): $(grep -m1 . $IMG.err)"
	exit 0
fi

step "4. zfs receive -n, then zfs receive $DR"
echo "# zfs receive -n $DR < $IMG.zs"
zfs receive -n $DR <$IMG.zs 2>&1 || { echo "RESULT FAIL: zfs receive -n refused the stream"; exit 0; }
echo "# zfs receive $DR < $IMG.zs"
zfs receive $DR <$IMG.zs 2>&1 || { tree $D; echo "RESULT FAIL: zfs receive failed"; exit 0; }
tree $D

step "5. compare $SR with $DR: datasets, origins, snapshot GUIDs, file contents"
n=0
for ds in $(zfs list -H -r -t filesystem -o name $SR); do
	rel=${ds#$SR} dd=$DR${ds#$SR}
	if ! zfs list $dd >/dev/null 2>&1; then echo "   DIFF $dd missing"; n=$((n+1)); continue; fi
	so=$(zfs get -H -o value origin $ds) do=$(zfs get -H -o value origin $dd)
	[ "$so" != - ] && so=$DR${so#$SR}
	if [ "$so" = "$do" ]; then echo "   ok   origin of $dd: $do"
	else echo "   DIFF origin of $dd: $do, want $so"; n=$((n+1)); fi
	for s in $(zfs list -H -d 1 -t snapshot -o name $ds); do
		sg=$(zfs get -H -o value guid $s) dg=$(zfs get -H -o value guid $dd@${s#*@} 2>/dev/null)
		if [ "$sg" = "$dg" ]; then echo "   ok   guid of $dd@${s#*@}: $dg"
		else echo "   DIFF guid of $dd@${s#*@}: ${dg:-missing}, want $sg"; n=$((n+1)); fi
	done
	[ "$(zfs list -H -d 1 -t snapshot -o name $ds | wc -l)" = "$(zfs list -H -d 1 -t snapshot -o name $dd | wc -l)" ] ||
	    { echo "   DIFF snapshot count of $dd"; n=$((n+1)); }
	sm=$(zfs get -H -o value mountpoint $ds) dm=$(zfs get -H -o value mountpoint $dd)
	zfs mount $dd 2>/dev/null
	for f in $(ls -A $sm); do
		[ -f $sm/$f ] || continue
		if cmp -s $sm/$f $dm/$f; then echo "   ok   data $dd/$f"
		else echo "   DIFF data $dd/$f"; n=$((n+1)); fi
	done
done
echo "-> $n differences"
zpool export $S; zpool export $D
if [ $n != 0 ]; then
	echo "RESULT FAIL: the received tree differs from the source in $n places"
	exit 0
fi
echo "RESULT OK: the received tree matches (origins, snapshot GUIDs, data); $DR is a clone of $DR/c@s1 as $SR is of $SR/c@s1"
