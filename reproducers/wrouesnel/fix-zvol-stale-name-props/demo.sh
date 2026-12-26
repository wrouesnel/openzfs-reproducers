#!/bin/bash
# demo.sh -- wrouesnel/fix-zvol-stale-name-props (bug #490): after two volumes were swapped with `zfs rename`,
# `zfs set volsize` can resize the wrong one.  The device of a renamed volume is renamed later, by a task of the pool,
# and `zfs rename` doesn't wait for it.  Until then the old volume is still found by its old name.
#
#   1. a pool with the volumes "data" (64 MiB of random data, its device open, as with a running VM) and "new";
#   2. in the background, the devices of 400 snapshots of other volumes are created, which keeps the pool's task thread
#      busy: zfs set snapdev=visible;
#   3. data is renamed to old, and new to data; then `zfs set volsize=32M` on data;
#   4. size and checksum of the old volume, before and after, also after an export and import.
#      2 to 4 are repeated up to 5 times until the wrong volume is hit.
#   bug   (the branch's test commit; zvol.c as on master): the old volume was cut to 32 MiB, data still has 64 MiB,
#         and `zfs set` reported success                                    -> RESULT BUG
#   fixed (the branch head): data has 32 MiB, the old volume is unchanged   -> RESULT OK
# Run as root: /demo/demo.sh   (up to two minutes).
set -u
P=demo490
W=${DEMO_WORK:-/var/tmp/demo490}
V=${DEMO_DISK:-}
build=${DEMO_BUILD:-}
TRIES=${TRIES:-5}

say() { echo; echo "\$ $*"; }
size() { zfs get -Hpo value volsize "$P/$1"; }
sum() { dd if="$1" bs=1M count=64 2>/dev/null | sha256sum | cut -c1-16; }
# The image has no udev, so there are no /dev/zvol links: find /dev/zdN.
disks() { ls /sys/block | grep '^zd' | sort; }
new_disk() { # the disk that isn't in the list $1
	local i d
	for ((i = 0; i < 100; i++)); do
		for d in $(disks) ""; do case " "$1" " in *" $d "*) ;; *) break ;; esac; done
		[ -n "$d" ] && [ -b "/dev/$d" ] && { echo "/dev/$d"; return 0; }
		sleep 0.1
	done
	return 1
}
disk_of_size() { # bytes
	local i d
	for ((i = 0; i < 100; i++)); do
		for d in $(disks); do [ $(($(cat /sys/block/$d/size) * 512)) = "$1" ] && { echo "/dev/$d"; return 0; }; done
		sleep 0.1
	done
	return 1
}

echo "# $(uname -sr), $(nproc) CPUs; module $(cat /sys/module/zfs/version); build ${build:-?}"
zpool destroy -f $P 2>/dev/null
mkdir -p $W
if [ -z "$V" ]; then truncate -s 1g $W/a; V=$W/a; fi
say zpool create -f -O mountpoint=none $P "$V"
zpool create -f -O mountpoint=none $P "$V" || { echo "RESULT ERROR: could not create pool $P on $V"; exit 2; }
say "zfs create $P/vms; 20 x zfs create -s -V 8M $P/vms/N; 20 x zfs snapshot -r $P/vms@N"
zfs create $P/vms
for ((i = 1; i <= 20; i++)); do zfs create -s -V 8M $P/vms/$i; done
for ((i = 1; i <= 20; i++)); do zfs snapshot -r $P/vms@$i; done

hit=
for ((n = 1; n <= TRIES; n++)); do
	echo; echo "# try $n"
	have=$(disks | tr "\n" " ")
	say "zfs create -V 64M $P/data"
	zfs create -s -V 64M -o volmode=dev $P/data
	dev=$(new_disk "$have") || { echo "RESULT ERROR: no device for $P/data"; exit 2; }
	say "dd if=/dev/urandom of=$dev    (the device of $P/data)"
	dd if=/dev/urandom of="$dev" bs=1M count=64 conv=fsync 2>/dev/null
	before=$(sum "$dev")
	say "zfs create -V 64M $P/new"
	zfs create -s -V 64M -o volmode=dev $P/new
	echo "  before: data has $(size data) bytes, sha256 $before"

	say "exec 8<$dev; zfs set snapdev=visible $P/vms &    (data is in use; 400 devices are being created)"
	exec 8<"$dev"
	have=$(disks | tr "\n" " ")
	zfs set snapdev=visible $P/vms 8<&- & bg=$!
	new_disk "$have" >/dev/null
	say "zfs rename $P/data $P/old; zfs rename $P/new $P/data; zfs set volsize=32M $P/data"
	zfs rename $P/data $P/old && zfs rename $P/new $P/data && zfs set volsize=32M $P/data
	echo "  exit status $?"
	zfs list -o name,volsize $P/data $P/old | sed 's/^/  /'
	echo "  snapshot devices so far: $(($(disks | wc -l) - 22))"
	exec 8<&-
	wait $bg
	[ "$(size old)" = 67108864 ] || { hit=1; break; }
	[ $n = "$TRIES" ] && break
	zfs set snapdev=hidden $P/vms
	until zfs destroy $P/old && zfs destroy $P/data; do sleep 0.5; done 2>/dev/null
done

say "zpool export $P; zpool import $P"
until zpool export $P 2>/dev/null; do sleep 0.5; done
zpool import -d "$(dirname "$V")" $P || zpool import $P || { echo "RESULT ERROR: import failed"; exit 2; }
dev=$(disk_of_size "$(size old)") || { echo "RESULT ERROR: no device for $P/old"; exit 2; }
after=$(sum "$dev")
echo "  old:  $(size old) bytes, sha256 of the first 64 MiB $after (before: $before)"
echo "  data: $(size data) bytes"
zpool status $P | sed 's/^/  /'

old=$(size old) data=$(size data)
echo
if [ -n "$hit" ] || [ "$old" != 67108864 ] || [ "$after" != "$before" ]; then
	echo "  ==> WRONG: volsize was set on data, but old was changed, and half of its data is gone"
	echo "RESULT BUG: zfs set volsize resized the wrong volume (try $n)"
	exit 1
fi
[ "$data" = 33554432 ] || { echo "RESULT ERROR: data has $data bytes"; exit 2; }
echo "RESULT OK: zfs set volsize resized the right volume, $n times"
