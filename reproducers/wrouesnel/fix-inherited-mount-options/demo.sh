#!/bin/bash
# demo.sh -- mount options set on a parent don't reach a mounted child.
#
# setuid, exec and devices are inherited properties.  Set on a parent, they
# show up at once in "zfs get" of the children.  On Linux master, a child that
# is mounted keeps its old mount options until it is mounted again.
#
# Steps:
#   1. a pool with a parent, a child, and a child with a value of its own
#   2. set setuid, exec and devices to off on the parent
#   3. what "zfs get" says about the mounted child, and what the child does: a
#      program is run, a user runs a set-user-ID "cat" on a file that only root
#      can read, and a device node is read
#   4. the child is mounted again, and the same is tried
#   5. back to the old values on the parent, and the same is tried
#   6. RESULT BUG if the child didn't follow in 3 or 5, RESULT OK if it did
#
# Run as root:  /demo/demo.sh       a few seconds
set -u
P=store
export PATH=$PATH:/usr/sbin:/sbin

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
die() { echo "RESULT ERROR: $*"; cd /; zpool export $P 2> /dev/null; exit 2; }
flags() { awk -v d="$1" '$5 == d { print $6 }' /proc/self/mountinfo; }
see() {	# FS: sets R to what is in force, as setuid/exec/devices
	local d=/$P/$1 e s v
	note "mount options of $d: $(flags "$d")"
	if "$d/true" 2> /dev/null; then e=on; else e=off; fi
	note "a program in it:                $([ $e = on ] && echo runs || echo "doesn't run")"
	if [ $e = off ]; then
		# exec=off also stops the set-user-ID program, so ask the mount
		case ",$(flags "$d")," in *,nosuid,*) s=off ;; *) s=on ;; esac
	elif [ "$(/demo/bin/setpriv --reuid=1000 --regid=1000 --clear-groups "$d/cat" "$d/secret" 2> /dev/null)" = secret ]; then
		s=on
	else
		s=off
	fi
	note "a set-user-ID root program:     $([ $s = on ] && echo "runs as root (a user reads a file of root)" || echo "runs as the user")"
	if head -c 1 "$d/zero" > /dev/null 2>&1; then v=on; else v=off; fi
	note "a device node in it:            $([ $v = on ] && echo "can be read" || echo "can't be read")"
	R=$s/$e/$v
}

zpool destroy -f $P 2> /dev/null

step "1. a parent, a child, and a child with values of its own"
run zpool create -f -O mountpoint=/$P $P "$DEMO_DISK" || die "could not create the pool"
run zfs create $P/home || die "zfs create"
run zfs create $P/home/anna || die "zfs create"
run zfs create -o setuid=on -o exec=on -o devices=on $P/home/tools || die "zfs create"
for d in anna tools; do
	cp "$(type -P true)" /demo/bin/cat /$P/home/$d/ || die "cp"
	chmod 4755 /$P/home/$d/cat
	echo secret > /$P/home/$d/secret
	chmod 600 /$P/home/$d/secret
	mknod /$P/home/$d/zero c 1 5 || die "mknod"
done
see home/anna
[ $R = on/on/on ] || die "unexpected start: $R"

step "2. setuid, exec and devices off, on the parent"
run zfs set setuid=off exec=off devices=off $P/home || die "zfs set"

step "3. the child that is mounted"
run zfs get -o name,property,value,source setuid,exec,devices $P/home/anna
see home/anna
R3=$R
note "the child with values of its own (all on):"
see home/tools
R3T=$R

step "4. the child mounted again"
run zfs unmount $P/home/anna || die "unmount"
run zfs mount $P/home/anna || die "mount"
see home/anna
R4=$R

step "5. back to on, on the parent"
run zfs set setuid=on exec=on devices=on $P/home || die "zfs set"
run zfs get -o name,property,value,source setuid,exec,devices $P/home/anna
see home/anna
R5=$R

step "6. result (setuid/exec/devices)"
note "child, after off on the parent:          $R3"
note "child with values of its own:            $R3T (has to be on/on/on)"
note "child, mounted again:                    $R4 (has to be off/off/off)"
note "child, after on on the parent:           $R5"
cd /; zpool export $P
[ $R3T = on/on/on ] || { echo "RESULT ERROR: a value of its own was lost"; exit 2; }
[ $R4 = off/off/off ] || { echo "RESULT ERROR: a new mount doesn't have the options"; exit 2; }
case "$R3 $R5" in
"on/on/on off/off/off") echo "RESULT BUG: the mounted child keeps its old mount options until it is mounted again" ;;
"off/off/off on/on/on") echo "RESULT OK: the mounted child has the new mount options at once" ;;
*) echo "RESULT ERROR: after off: $R3, after on: $R5" ;;
esac
