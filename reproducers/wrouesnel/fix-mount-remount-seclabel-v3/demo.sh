#!/bin/bash
# demo.sh -- wrouesnel/fix-mount-remount-seclabel-v3 (Linux with SELinux).
# Given only a mountpoint, "mount -o remount,ro MOUNTPOINT" takes the current
# options from the mount table and passes them to mount.zfs.  With SELinux
# enabled they include "seclabel", which the kernel shows for a file system
# that supports labels.  mount.zfs doesn't know it and refuses to remount.
#
# The demo loads the distribution's targeted SELinux policy into its kernel
# (there is no distribution init here to do it), then, in permissive and in
# enforcing mode, for a dataset with a native and one with a legacy
# mountpoint:
#   - shows the mount options,
#   - remounts read-only and read-write by the mountpoint alone,
#   - shows whether the file system really became read-only and read-write.
# Controls: a tmpfs remounted the same way, and the ZFS file system remounted
# by dataset and mountpoint.
set -u
. /etc/demo-env 2>/dev/null
P=seclpool D=/run/$P S=/sys/fs/selinux
PL=/demo/payload/$(ls /demo/payload | grep -v payload.sh | head -1)/common
U=$PL/util
LD=$(ls $U/lib/ld-linux-x86-64.so.2)
mnt() { $LD --library-path $U/lib $U/mount "$@"; }
opts() { awk -v m="$1" '$2 == m { o = $4 } END { print o }' /proc/mounts; }
bad= ctl=

remount() {	# MOUNTPOINT ro|rw NAME ARGS...: remount and check the state
	local m=$1 want=$2 name=$3 rc now; shift 3
	echo "# mount -o remount,$want $*"
	# (without the bash -x trace of an Up, Enter run)
	mnt -o "remount,$want" "$@" 2>&1 | sed '/^+/d; s/^/    /'
	rc=${PIPESTATUS[0]} now=$(opts "$m")
	echo "    exit status $rc; mount options now: $now"
	[ "$rc" = 0 ] && [ "${now%%,*}" = "$want" ] && return 0
	case $name in control*) ctl="$ctl $name:$want" ;; *) bad="$bad $name:$want" ;; esac
	return 1
}

echo "=== mount -o remount MOUNTPOINT with SELinux ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build))"
echo "    kernel $(uname -r), $(mnt --version | sed 's/ (.*//')"
[ -e $S/enforce ] || mount -t selinuxfs selinuxfs $S 2>/dev/null
[ -e $S/enforce ] || { echo "RESULT ERROR: this kernel has no SELinux"; exit 2; }
# every SELinux distribution has this file; without it, libselinux tells
# mount(8) that SELinux is disabled, and mount(8) drops seclabel itself
mkdir -p /etc/selinux
printf 'SELINUX=enforcing\nSELINUXTYPE=targeted\n' >/etc/selinux/config
# without the helper, mount(8) would call the kernel itself, and work
[ -x /sbin/mount.zfs ] || { echo "RESULT ERROR: no /sbin/mount.zfs in this image"; exit 2; }
if [ ! -e /run/policy-loaded ]; then
	echo "# load the SELinux policy ($(cat $PL/policy.name), selinux-policy-targeted)"
	dd if=$PL/policy of=$S/load bs=64M iflag=fullblock 2>/dev/null ||
	    { echo "RESULT ERROR: the SELinux policy didn't load"; exit 2; }
	: >/run/policy-loaded
fi
echo "    context of this shell: $(tr -d '\0' </proc/self/attr/current)"

zpool destroy $P 2>/dev/null
echo "# zpool create $P; zfs create -o mountpoint=legacy $P/legacy"
zpool create -f -o cachefile=none -O mountpoint=$D $P $DEMO_DISK ||
    { echo "RESULT ERROR: zpool create failed"; exit 2; }
zfs create -o mountpoint=legacy $P/legacy
mkdir -p /run/legacy /run/tmpctl
for e in 0 1; do
	echo $e >$S/enforce
	echo; echo "=============== SELinux $([ "$(cat $S/enforce)" = 1 ] && echo enforcing || echo permissive) ==============="
	mnt -t zfs $P/legacy /run/legacy || { echo "RESULT ERROR: mounting $P/legacy failed"; exit 2; }
	mnt -t tmpfs tmpfs /run/tmpctl
	for m in $D /run/legacy /run/tmpctl; do echo "    $m: $(opts $m)"; done
	case "$(opts $D)" in *seclabel*) ;; *) echo "RESULT ERROR: no seclabel in the ZFS mount options"; exit 2 ;; esac
	echo "-- control: tmpfs"
	remount /run/tmpctl ro control-tmpfs /run/tmpctl
	echo "-- control: ZFS, dataset and mountpoint"
	remount $D ro control-dataset $P $D
	remount $D rw control-dataset $P $D
	echo "-- ZFS, mountpoint alone"
	remount $D ro native $D
	mnt -o remount,ro $P $D	# so that going back to rw is tested by itself
	remount $D rw native $D
	mnt -o remount,rw $P $D
	echo "-- ZFS, legacy mountpoint alone"
	remount /run/legacy ro legacy /run/legacy
	umount /run/tmpctl; umount /run/legacy
done
echo 0 >$S/enforce
echo; echo "# zpool status -v $P"; zpool status -v $P | sed 's/^/    /'
zpool export $P

echo
if [ -n "$ctl" ]; then
	echo "RESULT ERROR: a control remount failed:$ctl"; exit 2
elif [ -n "$bad" ]; then
	echo "RESULT BUG: with SELinux enabled, remounting a ZFS file system by its mountpoint fails and leaves it as it was:$bad"
else
	echo "RESULT OK: with SELinux enabled, remounting a ZFS file system by its mountpoint works, read-only and read-write, native and legacy, permissive and enforcing"
fi
