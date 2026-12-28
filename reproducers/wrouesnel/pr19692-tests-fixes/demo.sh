#!/bin/bash
# demo.sh -- the promotion cycles that "zfs send -R" can't replicate
# (openzfs/zfs#19692).
#
# #19692's first commit makes "zfs send -R" work when the send root itself is
# a clone of one of its descendants.  Three trees stay out of reach; its other
# four commits (two tests, two fixes) refuse them:
#
#   below  clones of descendants BELOW an ordinary send root: cs/top/a is a
#          clone of cs/top/a/c@s1 and cs/top/d of cs/top/d/e/f@s1; send
#          cs/top@final.  A debug build of the first commit aborts (Assertion
#          'progress' failed) after writing part of a stream.
#   c1495  (Copilot review, line 1495) the seed's origin is another file system
#          in the tree that isn't sent first: the send succeeds but writes a
#          stream that zfs receive refuses.
#   c1556  (Copilot review, line 1556) the seed snapshot is the snapshot being
#          sent: the send fails after writing part of a stream.
#
# Builds:
#   bug  #19692's first commit alone -> "RESULT BUG: ..." with what each case
#        did
#   fix  #19692's head (also wrouesnel/zfs pr19692-tests-fixes): each send is
#        refused up front with an error, exit 1, no stream written, no .send-
#        holds left
#        -> "RESULT OK: every case is refused cleanly ..."
# Run as root:  /demo/demo.sh       about a minute.
set -u
S=cs D=cd IMG=/var/tmp/ccyc

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
tree() { echo; echo "## zfs list -r -t all -o name,origin $1"; zfs list -r -t all -o name,origin "$1" | sed 's/^/   /'; echo; }
w() { echo "# write 64K of random data to $1/$2"; dd if=/dev/urandom of="$(zfs get -H -o value mountpoint "$1")/$2" bs=64k count=1 status=none; }
holds() { zfs list -H -r -t snapshot -o name "$1" | xargs -r zfs holds -H | grep -c '\.send-'; }

mkpools()
{
	zpool destroy -f $S 2>/dev/null; zpool destroy -f $D 2>/dev/null
	rm -f $IMG.s $IMG.d $IMG.zs $IMG.err
	truncate -s 512m $IMG.s $IMG.d
	zpool create -f -O mountpoint=/$S $S $IMG.s || die "zpool create $S"
	zpool create -f -O mountpoint=/$D $D $IMG.d || die "zpool create $D"
}

mktree()	# mktree FS CHILD: FS becomes a clone of FS/CHILD@s1
{
	w $1 file1
	run zfs snapshot $1@s1
	run zfs create -p "$(dirname $1/$2)"
	run zfs clone $1@s1 $1/$2
	w $1/$2 file2
	w $1 file3
	run zfs promote $1/$2 || die "promote $1/$2"
	echo "-> origin of $1: $(zfs get -H -o value origin $1)"
}

# try CASE SNAP: send -R SNAP; refused cleanly, or replicated; sets OUT
try()
{
	local c=$1 snap=$2 rc bytes h rrc
	local sr=${snap%@*}
	tree $S
	echo "# zfs send -R $snap > stream"
	timeout 60 zfs send -R $snap >$IMG.zs 2>$IMG.err
	rc=$?
	sed 's/^/   /' $IMG.err
	bytes=$(wc -c <$IMG.zs) h=$(holds $S)
	echo "-> exit $rc, $bytes bytes of stream, $h .send- holds left"
	if [ $rc -ge 128 ]; then
		echo "-> killed by signal $((rc - 128))$([ $rc = 134 ] && echo ' (SIGABRT)')"
		OUT="$c: send aborted (exit $rc) after $bytes bytes"; BAD=$((BAD+1)); return
	fi
	[ $rc = 124 ] && { OUT="$c: send hung (60 s timeout)"; BAD=$((BAD+1)); return; }
	if [ $rc != 0 ]; then
		if [ "$bytes" = 0 ] && [ "$h" = 0 ] && grep -q '^cannot send' $IMG.err; then
			echo "-> refused before writing anything"
			OUT="$c: refused"; return
		fi
		OUT="$c: send failed (exit $rc) after writing $bytes bytes"; BAD=$((BAD+1)); return
	fi
	echo "# zfs receive -n $D/r < stream"
	zfs receive -n $D/r <$IMG.zs 2>&1; echo "-> exit $?"
	echo "# zfs receive $D/r < stream"
	zfs receive $D/r <$IMG.zs 2>&1
	rrc=$?
	echo "-> exit $rrc"
	zfs list $D/r >/dev/null 2>&1 && tree $D
	if [ $rrc != 0 ]; then
		OUT="$c: send wrote a $bytes-byte stream that zfs receive refuses"; BAD=$((BAD+1)); return
	fi
	# a received tree is fine as long as the origins came across
	local so do n=0 ds
	for ds in $(zfs list -H -r -t filesystem -o name $sr); do
		so=$(zfs get -H -o value origin $ds)
		do=$(zfs get -H -o value origin $D/r${ds#$sr} 2>/dev/null)
		[ "$so" != - ] && so=$D/r${so#$sr}
		[ "$so" = "$do" ] || { echo "   DIFF origin of $D/r${ds#$sr}: ${do:-missing}, want $so"; n=$((n+1)); }
	done
	if [ $n = 0 ]; then OUT="$c: replicated"; else OUT="$c: received with $n wrong origins"; BAD=$((BAD+1)); fi
}

BAD=0 SUMMARY=

step "1. below: two cycles below the ordinary send root cs/top"
mkpools
run zfs create $S/top; run zfs create $S/top/a; run zfs create $S/top/d
w $S/top file0
mktree $S/top/a c
mktree $S/top/d e/f
run zfs snapshot -r $S/top@final
try below $S/top@final
echo "=> $OUT"; SUMMARY="$OUT"
tree $S
zpool export $S; zpool export $D

step "2. c1495: the seed's origin is another unsent file system in the tree"
mkpools
run zfs create $S/ext; w $S/ext efile
run zfs snapshot $S/ext@base
run zfs clone $S/ext@base $S/src; w $S/src sfile
run zfs snapshot $S/src@a
run zfs clone $S/src@a $S/src/clone; w $S/src/clone cfile
run zfs promote $S/src/clone
run zfs rename $S/ext $S/src/ext
run zfs snapshot -r $S/src@final
try c1495 $S/src@final
echo "=> $OUT"; SUMMARY="$SUMMARY; $OUT"
tree $S
zpool export $S; zpool export $D

step "3. c1556: the seed snapshot is the snapshot being sent"
mkpools
run zfs create $S/src; w $S/src file1
run zfs snapshot $S/src@base
run zfs clone $S/src@base $S/src/clone; w $S/src/clone file2
run zfs promote $S/src/clone
w $S/src file3
run zfs snapshot $S/src@base
try c1556 $S/src@base
echo "=> $OUT"; SUMMARY="$SUMMARY; $OUT"
tree $S
zpool export $S; zpool export $D

echo
echo "Summary: $SUMMARY"
if [ $BAD != 0 ]; then
	echo "RESULT BUG: zfs send -R of promotion cycles it can't order: $SUMMARY"
	exit 0
fi
echo "RESULT OK: every case is refused cleanly or replicated (no abort, no partial or bad stream, no holds left): $SUMMARY"
