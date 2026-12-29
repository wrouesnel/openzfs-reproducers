#!/bin/bash
# demo.sh -- wrouesnel/fix-remount-xattr-dir (Linux).
# A ZFS file system with xattr=dir stores extended attributes as files in a
# hidden directory, one with xattr=sa in the file's own metadata (system
# attributes).  The mount table shows "xattr" for both.  "mount -o remount
# MOUNTPOINT" passes the options in the mount table back to the kernel, which
# took "xattr" as xattr=sa.
#
# For xattr=dir, sa and off the demo
#   - sets an attribute on a new file and shows with zdb where it is stored,
#   - remounts the file system by its mountpoint,
#   - does the same with another file, and compares.
# Control: a remount that names the dataset too, which passes no options from
# the mount table.  At the end, all attributes are read back.
set -u
. /etc/demo-env 2>/dev/null
P=xattrpool D=/run/$P
U=/demo/payload/$(ls /demo/payload | grep -v payload.sh | head -1)/common/util
LD=$(ls $U/lib/ld-linux-x86-64.so.2)
util() { local p=$1; shift; $LD --library-path $U/lib $U/$p "$@"; }
opts() { awk -v m="$1" '$2 == m { o = $4 } END { print o }' /proc/mounts; }
bad= ctl= lost=

stored() {	# NAME FILE: set an attribute on a new file, find it on disk, set $kind
	local fs=$P/$1 f=$D/$1/$2 out
	echo "# touch $f; setfattr -n user.color -v blue $f"
	touch "$f"
	if ! out=$(util setfattr -n user.color -v blue "$f" 2>&1); then
		echo "    ${out##*: }"; kind=off; return
	fi
	zpool sync $P
	out=$(zdb -dddddd $fs "$(stat -c %i "$f")")
	if grep -q 'user.color = blue' <<<"$out"; then
		kind=sa; echo "    zdb: in the file's system attributes:"
		grep -A3 'SA xattrs' <<<"$out" | grep -E 'SA xattrs|user\.' | sed 's/^[[:space:]]*/        /'
	elif grep -qE '^[[:space:]]+xattr[[:space:]]+[0-9]' <<<"$out"; then
		kind=dir; echo "    zdb: in an attribute directory:"
		grep -E '^[[:space:]]+xattr[[:space:]]+[0-9]' <<<"$out" | sed 's/^[[:space:]]*/        object of the directory: /; s/xattr[[:space:]]*//'
	else
		kind=unknown
	fi
}

echo "=== mount -o remount MOUNTPOINT and extended attributes ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build))"
echo "    kernel $(uname -r), $(util mount --version | sed 's/ (.*//')"
# without the helper, mount(8) would call the kernel itself
[ -x /sbin/mount.zfs ] || { echo "RESULT ERROR: no /sbin/mount.zfs in this image"; exit 2; }
zpool destroy $P 2>/dev/null
echo "# zpool create $P"
zpool create -f -o cachefile=none -O mountpoint=$D $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }

for x in dir sa off; do
	echo; echo "=============== xattr=$x ==============="
	echo "# zfs create -o xattr=$x $P/$x"
	zfs create -o xattr=$x $P/$x || { echo "RESULT ERROR: zfs create failed"; exit 2; }
	echo "    mount options: $(opts $D/$x)"
	stored $x before
	[ $kind = $x ] || { echo "RESULT ERROR: xattr=$x stores attributes as $kind"; exit 2; }
	echo "-- control: remount by dataset and mountpoint"
	echo "# mount -o remount $P/$x $D/$x"
	util mount -o remount $P/$x $D/$x || ctl="$ctl $x"
	stored $x control
	[ $kind = $x ] || ctl="$ctl $x"
	echo "-- remount by mountpoint"
	echo "# mount -o remount $D/$x"
	util mount -o remount $D/$x || { echo "RESULT ERROR: the remount failed"; exit 2; }
	echo "    mount options: $(opts $D/$x)"
	stored $x after
	echo "# zfs get xattr $P/$x"
	zfs get xattr $P/$x | sed 's/^/    /'
	if [ $kind = $x ]; then echo "    unchanged: $kind"
	else echo "    CHANGED: the property says $x, new attributes are stored as $kind"; bad="$bad $x->$kind"; fi
done

echo; echo "=============== all attributes, after an export and import ==============="
echo "# zpool export $P; zpool import $P"
zpool export $P && zpool import -o cachefile=none -d "$(dirname "$DEMO_DISK")" $P ||
    { echo "RESULT ERROR: export or import failed"; exit 2; }
for x in dir sa; do for f in before control after; do
	v=$(util getfattr --only-values -n user.color $D/$x/$f 2>/dev/null)
	echo "    $D/$x/$f: user.color=$v"
	[ "$v" = blue ] || lost="$lost $x/$f"
done; done
echo "# zpool status $P"; zpool status $P | sed 's/^/    /'
zpool export $P

echo
if [ -n "$ctl" ]; then
	echo "RESULT ERROR: a control remount failed or changed something:$ctl"; exit 2
elif [ -n "$lost" ]; then
	echo "RESULT ERROR: attributes can't be read back:$lost"; exit 2
elif [ -n "$bad" ]; then
	echo "RESULT BUG: a remount changed how new extended attributes are stored:$bad"
else
	echo "RESULT OK: a remount keeps how extended attributes are stored: dir, sa and off"
fi
