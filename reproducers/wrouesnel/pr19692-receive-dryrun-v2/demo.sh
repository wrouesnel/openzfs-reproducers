#!/bin/bash
# demo.sh -- "zfs receive -nF" against "zfs receive -F" for a stream that
# brings a clone, when something is at the clone's destination already
# (openzfs/zfs#19692).
#
# The source is src/s with src/s/c, a clone of src/s@a, sent with
# "zfs send -R".  The destination is dst/d, and in each case there is
# something else at dst/d/c.  The dry run comes first, then the receive, with
# the same stream and the same destination.
#
# Builds:
#   bug  #19692's head -> "RESULT BUG: the dry run was wrong in 4 of 6 cases"
#   fix  #19692's head with the fix -> "RESULT OK: the dry run was right in
#        all 6 cases"
# The receive itself does the same with both.  If a case can't be set up, or a
# receive doesn't do what the case is about, it ends in RESULT ERROR.
# Run as root:  /demo/demo.sh       less than a minute.
set -u
W=/var/tmp/rdry
STREAM=$W/stream

run() { echo "# $*"; "$@" || die "this failed: $*"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
die() { echo "RESULT ERROR: $*"; exit 2; }
state() { zfs list -H -r -t all -o name,type,origin,guid dst; }
show() { zfs list -r -t all -o name,type,origin dst/d | sed 's/^/   /'; }
is() { [ "$(zfs get -H -o value "$2" "$1" 2>/dev/null)" = "$3" ] || die "$1: $2 is '$(zfs get -H -o value "$2" "$1" 2>&1)', not '$3'"; }

newpools()
{
	local p
	for p in src dst; do
		zpool list $p >/dev/null 2>&1 && { zpool destroy -f $p || die "zpool destroy $p"; }
		rm -f $W/$p.img
		truncate -s 512m $W/$p.img
		zpool create -O mountpoint=none $p $W/$p.img || die "zpool create $p"
	done
	run zfs create src/s
	run zfs snapshot src/s@a
	run zfs clone src/s@a src/s/c
	run zfs snapshot -r src/s@final
	is src/s/c origin src/s@a
}

send()	# send ARGS...: into $STREAM, and check that it brings a clone
{
	echo "# zfs send $* > stream"
	zfs send "$@" >$STREAM || die "zfs send $*"
	[ -s $STREAM ] || die "the stream is empty"
}

N=0 BAD=0 TABLE=

# case NAME WANT: dry run and receive; WANT is what the receive must do (ok, fail)
try()
{
	local name=$1 want=$2 before child dry real verdict
	N=$((N+1))
	echo; echo "before:"
	zfs list dst/d >/dev/null 2>&1 && show || echo "   dst/d does not exist"
	before=$(state)
	child=$(zfs get -H -o value guid dst/d/${CHILD:-c} 2>/dev/null)

	echo; echo "# zfs receive -nF dst/d < stream"
	zfs receive -nF dst/d <$STREAM 2>&1 | sed 's/^/   /'; dry=${PIPESTATUS[0]}
	echo "-> dry run: exit $dry"
	[ "$before" = "$(state)" ] || die "the dry run changed the destination"

	echo; echo "# zfs receive -uF dst/d < stream"
	zfs receive -uF dst/d <$STREAM 2>&1 | sed 's/^/   /'; real=${PIPESTATUS[0]}
	echo "-> receive: exit $real"
	echo; echo "after:"; show

	if [ $want = ok ]; then
		[ $real = 0 ] || die "$name: the receive should work, but failed"
		zfs list dst/d/${CHILD:-c}@${LAST:-final} >/dev/null 2>&1 || die "$name: the clone didn't arrive"
		is dst/d/${CHILD:-c} origin dst/d@${ORIGIN:-a}
	else
		[ $real = 1 ] || die "$name: the receive should fail with exit 1"
		[ "$child" = "$(zfs get -H -o value guid dst/d/c 2>/dev/null)" ] || die "$name: dst/d/c isn't the dataset from before"
	fi
	[ $dry = 0 ] || [ $dry = 1 ] || die "$name: the dry run died, exit $dry"
	if [ $dry = $real ]; then verdict=right; else verdict=WRONG; BAD=$((BAD+1)); fi
	echo; echo "=> the dry run was $verdict"
	TABLE="$TABLE$(printf '%-46s %-9s %-9s %s' "$name" "$([ $dry = 0 ] && echo works || echo fails)" "$([ $real = 0 ] && echo works || echo fails)" $verdict)
"
}

mkdir -p $W
modinfo -F version zfs 2>/dev/null | sed 's/^/zfs module: /'

step "1. nothing at the destination"
newpools; send -R src/s@final
zfs list dst/d >/dev/null 2>&1 && die "dst/d exists"
try "nothing" ok

step "2. a file system without snapshots at dst/d/c"
newpools; send -R src/s@final
run zfs create dst/d; run zfs create dst/d/c
is dst/d/c type filesystem; is dst/d/c origin -
[ -z "$(zfs list -H -r -t snapshot -o name dst)" ] || die "dst has snapshots"
try "a file system without snapshots" fail

step "3. a file system with a snapshot at dst/d/c"
newpools; send -R src/s@final
run zfs create dst/d; run zfs create dst/d/c; run zfs snapshot dst/d/c@old
is dst/d/c@old type snapshot
try "a file system with a snapshot" fail

step "4. a clone of another file system at dst/d/c"
newpools; send -R src/s@final
run zfs create dst/d; run zfs create dst/other; run zfs snapshot dst/other@x; run zfs clone dst/other@x dst/d/c
is dst/d/c origin dst/other@x
try "a clone of another file system" fail

step "5. an encrypted file system at dst/d/c"
newpools; send -R src/s@final
run zfs create dst/d
echo "# zfs create -o encryption=on -o keyformat=passphrase dst/d/c"
echo 12345678 | zfs create -o encryption=on -o keyformat=passphrase dst/d/c || die "can't create dst/d/c"
[ "$(zfs get -H -o value encryption dst/d/c)" != off ] || die "dst/d/c isn't encrypted"
try "an encrypted file system" fail

step "6. incremental stream with a new clone; -F destroys what is at dst/d/new"
newpools; send -R src/s@final
echo "# zfs receive -u dst/d < stream"
zfs receive -u dst/d <$STREAM || die "the first receive failed"
run zfs snapshot -r src/s@next
run zfs clone src/s@next src/s/new
run zfs snapshot src/s/new@next
send -R -I @final src/s@next
run zfs create dst/d/new; run zfs snapshot dst/d/new@old
is src/s/new origin src/s@next; is dst/d/new origin -; is dst/d/new@old type snapshot
CHILD=new LAST=next ORIGIN=next
try "incremental: destroyed first because of -F" ok
zfs list dst/d/new@old >/dev/null 2>&1 && die "dst/d/new@old is still there"

echo
printf '%-46s %-9s %-9s %s\n' "at the clone's destination" "receive -n" "receive" "the dry run is"
echo "$TABLE"
[ $N = 6 ] || die "only $N of 6 cases ran"
dmesg | grep -E 'VERIFY|PANIC|BUG:' && die "the kernel reported a problem"
if [ $BAD != 0 ]; then
	echo "RESULT BUG: the dry run was wrong in $BAD of 6 cases"
	exit 0
fi
echo "RESULT OK: the dry run was right in all 6 cases"
