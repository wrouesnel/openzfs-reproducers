#!/bin/bash
# demo.sh -- wrouesnel/fix-initramfs-libcurl-symlink (openzfs/zfs#19328).
# Since 2.4.4 (#18686) the initramfs-tools hook finds libcurl with
# `find /lib/ -type f -name libcurl.so.4`.  On Debian and Ubuntu
# libcurl.so.4 is a symlink to libcurl.so.4.8.0, so nothing matches, libcurl
# isn't copied into the initramfs, and an encryption root with an http:// or
# https:// keylocation can't be unlocked at boot.
#
# An Ubuntu 24.04 root (payload, made with the image) gets this build's
# userland and initramfs-tools hook (configured as Debian and Ubuntu package
# it: --prefix=/usr, libcurl loaded at run time) and the VM's zfs.ko.  In a
# chroot of it, for the stock /lib layout and a VMware-like one (#18582: a
# directory named libcurl.so.4 under /lib, the case #18686 was for):
#   1. mkinitramfs builds an initramfs; lsinitramfs lists its libcurl files
#   2. the initramfs is unpacked, and ITS OWN `zfs load-key` (chroot) loads
#      the key of an encryption root whose keylocation is
#      http://127.0.0.1:8719/key (busybox httpd, in the VM)
# The full root's own zfs loads the same key first, as the reference.
#   master: no libcurl.so.4 in the initramfs, its load-key fails with
#           "Couldn't load libcurl.so.4" (both layouts)
#   fix:    libcurl.so.4 and libcurl.so.4.8.0 are in it, the key loads (both)
set -u
. /etc/demo-env 2>/dev/null
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/demo/bin LANG=C
P=lkinit W=/w K=$(uname -r) PORT=8719
x() { echo "# $*"; "$@"; }
die() { echo "RESULT ERROR: $*"; exit 2; }
step() { echo; echo "=== $*"; }
PL=$(ls -d /demo/payload/*/ 2>/dev/null | head -1); PL=${PL%/}
[ -d "$PL/common/root" ] && [ -d "$PL/$DEMO_BUILD/root" ] || die "no payload in /demo/payload"
busybox httpd --help >/dev/null 2>&1 || die "busybox has no httpd applet"

step "initramfs-tools hook and libcurl ($DEMO_BUILD build: $(head -1 /etc/zfshunt-build), kernel $K)"
sed 's/^/   /' "$PL/$DEMO_BUILD/build/summary.txt"

# the Ubuntu root with this build, in a tmpfs (the standard base has no mkfs)
mkdir -p $W
mount -t tmpfs -o size=1536m demo-w $W || die "cannot mount a tmpfs on $W"
R=$W/root; mkdir -p $R
cp -a "$PL/common/root/." $R/ && cp -a "$PL/$DEMO_BUILD/root/." $R/ || die "cannot lay out the root"
# the VM's zfs.ko and spl.ko (this build), so the initramfs gets them as on a real system
mkdir -p $R/usr/lib/modules/$K/extra
cp /zfs/modules/spl.ko /zfs/modules/zfs.ko $R/usr/lib/modules/$K/extra/ 2>/dev/null
touch $R/usr/lib/modules/$K/modules.builtin $R/usr/lib/modules/$K/modules.order
chroot $R depmod -a $K 2>/dev/null
chroot $R ldconfig
# /dev (for /dev/zfs) and a proc in a chroot; plain mounts, unmounted one by one
# (busybox umount has no -R), and nothing under a chroot is ever deleted
mounts() { mkdir -p $1/dev $1/proc; mount --bind /dev $1/dev; mount -t proc proc $1/proc; }
umounts() { umount $1/proc; umount $1/dev; }
mounts $R
echo "# ls -l /usr/lib/x86_64-linux-gnu/libcurl.so.4*    (in the Ubuntu root)"
ls -l $R/usr/lib/x86_64-linux-gnu/libcurl.so.4* | sed "s|$R||"
echo "# grep -n 'find /lib' /usr/share/initramfs-tools/hooks/zfs"
grep -n 'find /lib' $R/usr/share/initramfs-tools/hooks/zfs

step "an encryption root with keylocation=http://127.0.0.1:$PORT/key"
mkdir -p $W/www
# the VM has no network: bring up loopback for the key server
ip link set lo up 2>/dev/null || ifconfig lo 127.0.0.1 up 2>/dev/null
{ head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; echo; } >$W/www/key
busybox httpd -f -p 127.0.0.1:$PORT -h $W/www & HTTPD=$!
sleep 1; kill -0 $HTTPD 2>/dev/null || die "httpd failed"
truncate -s 256M $W/disk
x zpool create -f -o cachefile=none -O mountpoint=none $P $W/disk || die "zpool create failed"
x zfs create -o encryption=on -o keyformat=hex -o keylocation=file://$W/www/key $P/enc || die "zfs create failed"
x zfs set keylocation=http://127.0.0.1:$PORT/key $P/enc
x zfs unload-key $P/enc
x zfs get -H -o property,value keylocation,keystatus $P/enc
echo "# zfs load-key $P/enc    (the Ubuntu root's own zfs, the reference)"
chroot $R zfs load-key $P/enc 2>&1 || die "the reference load-key failed"
x zfs get -H -o property,value keystatus $P/enc
x zfs unload-key $P/enc
echo "# zpool status -v $P"; zpool status -v $P

vmw_on() { mkdir -p $R/usr/lib/vmware/lib/libcurl.so.4 $R/usr/lib/vmware-ovftool
	cp -L $R/usr/lib/x86_64-linux-gnu/libcurl.so.4 $R/usr/lib/vmware/lib/libcurl.so.4/libcurl.so.4
	cp -L $R/usr/lib/x86_64-linux-gnu/libcurl.so.4 $R/usr/lib/vmware-ovftool/libcurl.so.4; }
ok=0 bad=0 other=0 summary=
for layout in stock vmware; do
	step "layout $layout$([ $layout = vmware ] && echo ': a directory named libcurl.so.4 under /lib (#18582)')"
	if [ $layout = vmware ]; then
		vmw_on
		echo "# find /lib/ -name libcurl.so.4 -exec ls -ld {} +"
		chroot $R find /lib/ -name libcurl.so.4 -exec ls -ld {} +
	fi
	echo "# mkinitramfs -o /boot/initrd.img-$K $K    (its warnings about the kernel config, linux-version and"
	echo "#   modules.builtin.modinfo come from the minimal chroot, which has no kernel package or perl)"
	chroot $R mkinitramfs -o /boot/initrd.img-$K $K 2>&1 | grep -v '^$' | head -20
	[ -s $R/boot/initrd.img-$K ] || die "mkinitramfs made no initramfs"
	echo "# lsinitramfs /boot/initrd.img-$K | grep -E 'libcurl|sbin/zfs$'"
	chroot $R lsinitramfs /boot/initrd.img-$K | grep -E 'libcurl|sbin/zfs$' || echo "(no libcurl)"
	chroot $R unmkinitramfs /boot/initrd.img-$K /tmp/x-$layout >/dev/null 2>&1
	X=$R/tmp/x-$layout; [ -d $X/main ] && X=$X/main
	[ -x $X/usr/sbin/zfs ] || die "unmkinitramfs gave no usr/sbin/zfs"
	mkdir -p $X/tmp; mounts $X
	echo "# zfs load-key $P/enc    (the initramfs's own zfs: chroot into the unpacked initramfs)"
	out=$(chroot $X /usr/sbin/zfs load-key $P/enc 2>&1); rc=$?
	echo "$out"; echo "exit=$rc"
	ks=$(zfs get -H -o value keystatus $P/enc)
	x zfs get -H -o property,value keystatus $P/enc
	[ "$ks" = available ] && zfs unload-key $P/enc
	umounts $X
	if [ $rc = 0 ] && [ "$ks" = available ]; then ok=$((ok + 1)); summary="$summary $layout: key loaded;"
	elif grep -q "Couldn't load libcurl" <<<"$out"; then bad=$((bad + 1)); summary="$summary $layout: \"$(head -1 <<<"$out")\";"
	else other=$((other + 1)); summary="$summary $layout: exit $rc, $(head -1 <<<"$out");"
	fi
done

step "end state"
echo "# zpool status -v $P"; zpool status -v $P
x zpool export $P
umounts $R; kill $HTTPD 2>/dev/null
echo
if [ $other -gt 0 ]; then
	echo "RESULT ERROR: the initramfs's zfs load-key failed for another reason:$summary"; exit 2
elif [ $bad -gt 0 ]; then
	echo "RESULT BUG: libcurl.so.4 is missing from the initramfs, so its zfs load-key can't fetch an http:// key:$summary"; exit 1
else
	echo "RESULT OK: the initramfs holds libcurl.so.4 and its zfs load-key loads the http:// key in both layouts:$summary"
fi
