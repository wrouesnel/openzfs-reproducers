#!/bin/bash
# demo.sh -- a directory whose entries hold more than one integer, stored as a
# TinyZAP: ls lists the names, but no name can be looked up.
#
# zap_lookup() with a buffer for fewer integers than the entry has must
# transfer as many as fit and return EOVERFLOW (zap.h).  The Linux ZPL relies
# on that: zfs_match_find() asks for one integer, the object number, and takes
# EOVERFLOW as success.  tzap_lookup() returned EOVERFLOW without transferring
# anything, so the ZPL went on with an object number that was never set.
#
# OpenZFS itself only writes entries with one integer.  The helper module
# mkents.ko (/demo/payload/payload.sh has its source) rewrites a directory's
# entries as { object number, 0x200000401, n } while the file system is not
# mounted.  zfs.ko is this image's own, unchanged build.
#
# Four directories: case-sensitive and case-insensitive (which looks up with
# zap_lookup_norm()), each as a TinyZAP and, as the reference, as a fat ZAP
# (made with zap_tiny_enabled=0).
#
# RESULT BUG if names in a TinyZAP directory can't be looked up; RESULT OK if
# every lookup in all four finds the right object.
set -u
. /etc/demo-env 2>/dev/null
P=t448
x() { echo "# $*"; "$@" 2>&1 | sed 's/^/    /'; }
err() { echo "RESULT ERROR: $*"; exit 2; }
PT=/sys/module/zfs/parameters/zap_tiny_enabled
[ -w $PT ] || err "no $PT"
KO=
for d in /demo/payload/*/; do
	[ "$(cat "$d$DEMO_BUILD/kernel.txt" 2>/dev/null)" = "$(uname -r)" ] && KO=$d$DEMO_BUILD/mkents.ko
done
[ -n "$KO" ] || err "no mkents.ko for kernel $(uname -r) on /demo/payload"

echo "=== TinyZAP lookup with a short buffer ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build 2>/dev/null))"
zpool destroy $P 2>/dev/null
zpool create -f -o cachefile=none -O mountpoint=/run/$P $P "$DEMO_DISK" || err "zpool create"

badtiny=0 badfat=0 n=0
for cs in sensitive insensitive; do for f in tiny fat; do
	fs=$P/$cs-$f m=/run/$P/$cs-$f/d
	echo; echo "=== case-$cs file system, directory as a $f ZAP"
	[ $f = tiny ] && echo 1 >$PT || echo 0 >$PT
	zfs create -o casesensitivity=$cs $fs && mkdir $m || err "zfs create $fs"
	declare -A ino=()
	for i in f1 f2 f3 f4; do echo "contents of $i" >$m/$i; ino[$i]=$(stat -c %i $m/$i); done
	mkdir $m/sub; ino[sub]=$(stat -c %i $m/sub)
	o=$(stat -c %i $m)
	zfs unmount $fs || err "zfs unmount $fs"
	dmesg -c >/dev/null
	echo "# insmod mkents.ko ds=$fs dir=$o   (rewrites the entries with 3 integers, then fails to load on purpose)"
	insmod "$KO" ds=$fs dir=$o 2>/dev/null
	msg=$(dmesg | grep -o 'mkents: .*'); echo "    $msg"
	[[ $msg = *"5 entries rewritten with 3 integers, err 0" ]] || err "the entries were not rewritten"
	zfs mount $fs || err "zfs mount $fs"
	z=$(zdb -dddd $fs $o 2>/dev/null | grep -oiE 'tinyzap|fat zap|microzap' | head -1)
	case $f:${z,,} in tiny:tinyzap|"fat:fat zap") echo "    zdb: directory object $o is a $z" ;; *) err "directory $o is '$z', not $f" ;; esac
	x ls $m
	bad=0
	for i in f1 f2 f3 f4 sub; do
		n=$((n + 1))
		s=$(stat -c %i $m/$i 2>&1)
		if [ "$s" = "${ino[$i]}" ]; then
			echo "    stat $i: object $s, correct"
		else
			echo "    stat $i: ${s##*: }   (it is object ${ino[$i]})"; bad=$((bad + 1))
		fi
	done
	for i in f1 f2 f3 f4; do
		[ "$(cat $m/$i 2>/dev/null)" = "contents of $i" ] || r=wrong
	done
	x cat $m/f1
	[ $f = tiny ] && badtiny=$((badtiny + bad)) || badfat=$((badfat + bad))
done; done
echo 1 >$PT
echo
echo "# zpool status -v $P"; zpool status -v $P | sed 's/^/    /'
zpool export $P || err "zpool export"
echo
echo "lookups that failed: $badtiny of 10 in the TinyZAP directories, $badfat of 10 in the fat ZAP directories"
if [ $badfat -gt 0 ]; then
	err "lookups failed in the fat ZAP directories, the reference"
elif [ $badtiny -gt 0 ]; then
	echo "RESULT BUG: ls lists the names in the TinyZAP directories, but $badtiny of 10 can't be looked up"
	exit 1
elif [ "${r:-}" = wrong ]; then
	err "a file has the wrong contents"
fi
echo "RESULT OK: all $n names are looked up correctly, in TinyZAP and fat ZAP directories"
