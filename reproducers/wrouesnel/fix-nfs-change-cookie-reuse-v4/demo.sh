#!/bin/bash
# demo.sh -- an NFSv4 client keeps showing old file contents.
#
# The client keeps the data of a file that it has read, and asks the server for
# the file's change attribute to see if that is still good.  On Linux ZFS gives
# nfsd the attribute itself.  On master it is a counter that is stored in the
# file and goes up by one with each change.  "zfs receive -F" and "zfs rollback"
# set it back, and the next change gives a value again that the client has seen
# for other contents.  With the fix every change takes its value from one
# counter of the pool, so no value is used twice.
#
# Steps:
#   1. a pool; an NFSv4.2 server and a client of it, both in this VM, over
#      loopback, with the default mount options.  The server gives no
#      delegations: a client that holds one does not ask at all, which is a
#      separate matter
#   2. a replica that is updated with "zfs receive -F", after somebody changed
#      a file in the replica
#   3. a rollback, then another change; a file and a directory
#   4. the same reads 65 seconds later (the client's attribute cache lasts 60
#      seconds at most), and after the client's cache was dropped
#   5. RESULT BUG if the client showed old contents in both cases, RESULT OK if
#      it was right everywhere
#
# Run as root:  /demo/demo.sh       about 1.5 minutes
set -u
P=nfsdemo MNT=/mnt/nfs
CHANGE=/demo/nfs_change.py
V1='version 1, the original'
V2='version 2, now outdated'
V3='version 3, the new text'

run() { echo "# $*"; "$@"; }
sh() { echo "# $1"; eval "$1"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
look() { echo "   >> $*"; }
cleanup() {
	umount -l $MNT/replica $MNT/home 2> /dev/null
	exportfs -ua 2> /dev/null
	rpc.nfsd 0 2> /dev/null
	zpool export $P 2> /dev/null
}
die() { echo "RESULT ERROR: $*"; cleanup; exit 2; }
attr() { python3 $CHANGE get "$1" || die "can't read the change attribute of $1"; }

nfs_start() {
	run modprobe nfsd || return 1
	run modprobe nfsv4 || return 1
	grep -q ' /proc/fs/nfsd ' /proc/mounts || run mount -t nfsd nfsd /proc/fs/nfsd || return 1
	ip link set lo up 2> /dev/null || ifconfig lo 127.0.0.1 up
	# what a distribution's packages would set up
	grep -q '^_rpc:' /etc/passwd || echo '_rpc:x:998:65534::/run/rpcbind:/bin/false' >> /etc/passwd
	[ -f /etc/netconfig ] || printf '%s\n' \
	    'udp tpi_clts v inet udp - -' 'tcp tpi_cots_ord v inet tcp - -' \
	    'udp6 tpi_clts v inet6 udp - -' 'tcp6 tpi_cots_ord v inet6 tcp - -' \
	    'local tpi_cots_ord - loopback - - -' > /etc/netconfig
	mkdir -p /var/lib/nfs/sm /var/lib/nfs/sm.bak /var/lib/nfs/v4recovery /run/rpcbind $MNT/replica $MNT/home
	touch /var/lib/nfs/etab /var/lib/nfs/rmtab /etc/exports
	run rpcbind || return 1
	note "No delegations: with one, a client does not ask the server for the"
	note "change attribute at all, which is a separate matter."
	sh "echo 0 > /proc/sys/fs/leases-enable" || return 1
	run exportfs -o rw,no_root_squash,no_subtree_check,insecure,fsid=21 127.0.0.1:/$P/replica || return 1
	run exportfs -o rw,no_root_squash,no_subtree_check,insecure,fsid=22 127.0.0.1:/$P/home || return 1
	run rpc.mountd || return 1
	run rpc.nfsd 8 || return 1
	# no client can have anything to reclaim: end the grace period now
	echo Y > /proc/fs/nfsd/v4_end_grace 2> /dev/null
	run mount.nfs 127.0.0.1:/$P/replica $MNT/replica -o vers=4.2 || return 1
	run mount.nfs 127.0.0.1:/$P/home $MNT/home -o vers=4.2 || return 1
	grep " $MNT/" /proc/mounts | grep -o 'nfs4 .*vers=[0-9.]*' | sort -u
	grep -c ' nfs4 .*vers=4.2' /proc/mounts | grep -qx 2 || return 1
}

# compare NAME SERVER-SAYS CLIENT-SAYS: adds to BAD
# write TEXT FILE: change the text in place, as an application that updates a
# record does.  (A shell redirection would truncate the file first, a change
# of its own.)
write() { echo "# printf '%s\\n' '$1' | dd of=$2 conv=notrunc"; printf '%s\n' "$1" | dd of="$2" conv=notrunc 2> /dev/null; }
compare() {
	local w=right
	[ "$2" = "$3" ] || { w="WRONG: old contents"; BAD="$BAD $1"; }
	printf '   %-22s server: %-28s client: %-28s %s\n' "$1" "$2" "$3" "$w"
}
reads() {	# compare everything, server against client; sets BAD
	BAD=
	compare replica/file "$(cat /$P/replica/file)" "$(cat $MNT/replica/file)"
	[ "$1" = replica ] && return
	compare home/file "$(cat /$P/home/file)" "$(cat $MNT/home/file)"
	compare home/dir "$(ls /$P/home/dir | xargs)" "$(ls $MNT/home/dir | xargs)"
}

cleanup 2> /dev/null
zpool destroy -f $P 2> /dev/null

step "1. pool on $DEMO_DISK; NFSv4.2 server and client in this VM, over loopback"
run zpool create -f -O mountpoint=/$P -O atime=off $P "$DEMO_DISK" || die "could not create the pool"
run zfs create $P/source || die "could not create $P/source"
run zfs create $P/home || die "could not create $P/home"
echo "$V1" > /$P/source/file
echo "$V1" > /$P/home/file
mkdir /$P/home/dir
touch /$P/home/dir/notes
run zfs snapshot $P/source@1 || die "snapshot"
sh "zfs send $P/source@1 | zfs receive $P/replica" || die "receive"
nfs_start || die "the NFSv4.2 server or client didn't start"

step "2. a replica, updated with zfs receive -F"
note "Somebody changes a file in the replica. The client reads it."
write "$V2" /$P/replica/file
a=$(attr /$P/replica/file)
sh "cat $MNT/replica/file        # the NFS client"
[ "$(cat $MNT/replica/file)" = "$V2" ] || die "the client didn't read $V2"
echo
note "The file changes on the source, and the next update of the replica"
note "discards the change that was made there."
write "$V3" /$P/source/file
run zfs snapshot $P/source@2 || die "snapshot"
sh "zfs send -i @1 $P/source@2 | zfs receive -F $P/replica" || die "receive -F"
b=$(attr /$P/replica/file)
[ "$(cat /$P/replica/file)" = "$V3" ] || die "the server doesn't have $V3"
echo
note "change attribute with '$V2': $a"
note "change attribute with '$V3': $b"
[ "$a" = "$b" ] && look "the same value for two contents: the client can't see the change"
[ "$a" != "$b" ] && look "another value: the client sees the change"
echo
reads replica
B2=$BAD

step "3. zfs rollback, then another change"
run zfs snapshot $P/home@1 || die "snapshot"
write "$V2" /$P/home/file
run touch /$P/home/dir/only-in-version-2
a=$(attr /$P/home/file) ad=$(attr /$P/home/dir)
sh "cat $MNT/home/file; ls $MNT/home/dir        # the NFS client"
[ "$(cat $MNT/home/file)" = "$V2" ] || die "the client didn't read $V2"
run zfs rollback $P/home@1 || die "rollback"
write "$V3" /$P/home/file
run touch /$P/home/dir/only-in-version-3
b=$(attr /$P/home/file) bd=$(attr /$P/home/dir)
echo
note "change attribute of the file:      version 2 $a, version 3 $b"
note "change attribute of the directory: version 2 $ad, version 3 $bd"
echo
reads all
B3=$BAD

step "4. 65 seconds later, and after dropping the client's cache"
run sleep 65
reads all
B4=$BAD
echo
note "The data on the server was right all the time. A client without its"
note "cache reads it:"
for _ in 1 2 3; do echo 3 > /proc/sys/vm/drop_caches; done
reads all
[ -z "$BAD" ] || die "still wrong without the cache:$BAD"

step "5. result (NFSv4.2)"
note "wrong at the client after receive -F:  ${B2:- nothing}"
note "wrong at the client after a rollback: ${B3:- nothing}"
note "still wrong 65 seconds later:         ${B4:- nothing}"
cleanup
n=$(echo $B4 | wc -w)
case "$B2/$B3" in
*replica/file*/*home/file*) echo "RESULT BUG: the NFSv4.2 client shows old contents, also 65 s later ($n of 3)"
	;;
/) [ -z "$B4" ] && echo "RESULT OK: the NFSv4.2 client shows the new contents each time" ||
	echo "RESULT ERROR: right at first, wrong after 65 s:$B4" ;;
*) echo "RESULT ERROR: wrong in only one of the cases:$B2$B3" ;;
esac
