#!/bin/bash
# demo.sh -- an NFSv4 client with a delegation keeps showing old file contents.
#
# A client that holds a read delegation for a file reads it from its cache and
# does not ask the server any more.  The server has to recall the delegation
# before the file changes.  In Linux a delegation is a lease on the inode, and
# the VFS breaks it when somebody opens the file for writing.  "zfs receive -F"
# and "zfs rollback" replace the contents below the VFS.  Without the fix
# nothing recalls the delegation; with it, ZFS does that first.
#
# Steps:
#   1. a pool; an NFSv4.2 server and a client of it, both in this VM, over
#      loopback, with the default mount options
#   2. a replica that is updated with "zfs receive -F"
#   3. a rollback
#   4. the same reads 65 seconds later, and after a touch on the server
#   5. RESULT BUG if the client showed old contents in both cases, RESULT OK if
#      it was right everywhere
#
# Run as root:  /demo/demo.sh       about 1.5 to 3 minutes
set -u
P=nfsdemo MNT=/mnt/nfs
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
compare() {
	local w=right
	[ "$2" = "$3" ] || { w="WRONG: old contents"; BAD="$BAD $1"; }
	printf '   %-22s server: %-28s client: %-28s %s\n' "$1" "$2" "$3" "$w"
}
reads() {	# compare both files, server against client; sets BAD
	BAD=
	[ "$1" = home ] || compare replica/file "$(cat /$P/replica/file)" "$(cat $MNT/replica/file)"
	[ "$1" = replica ] || compare home/file "$(cat /$P/home/file)" "$(cat $MNT/home/file)"
}
delegations() { cat /proc/fs/nfsd/clients/*/states 2> /dev/null | grep "type: deleg"; }
# The server gives no delegations at first (grace period), so read until it did.
get_delegation() {	# FS
	local i n0=$1 want=$2
	for i in $(seq 150); do
		[ "$(cat $MNT/$n0/file)" = "$V2" ] || die "the client didn't read $V2"
		[ "$(delegations | wc -l)" -ge "$want" ] && break
		sleep 1
	done
	sh "cat $MNT/$n0/file        # the NFS client"
	echo "# grep 'type: deleg' /proc/fs/nfsd/clients/*/states"
	delegations | cut -c1-110
	[ "$(delegations | wc -l)" -ge "$want" ] || die "the server gave no delegation"
}

cleanup 2> /dev/null
zpool destroy -f $P 2> /dev/null

step "1. pool on $DEMO_DISK; NFSv4.2 server and client in this VM, over loopback"
run zpool create -f -O mountpoint=/$P -O atime=off $P "$DEMO_DISK" || die "could not create the pool"
run zfs create $P/source || die "could not create $P/source"
run zfs create $P/home || die "could not create $P/home"
echo "$V1" > /$P/source/file
echo "$V1" > /$P/home/file
run zfs snapshot $P/source@1 || die "snapshot"
run zfs snapshot $P/home@1 || die "snapshot"
sh "zfs send $P/source@1 | zfs receive $P/replica" || die "receive"
sh "echo '$V2' > /$P/replica/file"
sh "echo '$V2' > /$P/home/file"
nfs_start || die "the NFSv4.2 server or client didn't start"

step "2. a replica, updated with zfs receive -F"
note "The client reads the file in the replica, and gets a delegation for it."
get_delegation replica 1
echo
note "The file has changed on the source; the next update of the replica."
sh "echo '$V3' > /$P/source/file"
run zfs snapshot $P/source@2 || die "snapshot"
sh "zfs send -i @1 $P/source@2 | zfs receive -F $P/replica" || die "receive -F"
[ "$(cat /$P/replica/file)" = "$V3" ] || die "the server doesn't have $V3"
echo
reads replica
B2=$BAD

step "3. zfs rollback"
n=$(($(delegations | wc -l) + 1))
get_delegation home $n
run zfs rollback $P/home@1 || die "rollback"
[ "$(cat /$P/home/file)" = "$V1" ] || die "the server doesn't have $V1"
echo
reads home
B3=$BAD

step "4. 65 seconds later, and after a touch on the server"
run sleep 65
reads all
B4=$BAD
echo
run touch /$P/replica/file /$P/home/file
reads all
[ -z "$BAD" ] || die "still wrong after the touch:$BAD"

step "5. result (NFSv4.2)"
note "wrong at the client after receive -F:  ${B2:- nothing}"
note "wrong at the client after a rollback: ${B3:- nothing}"
note "still wrong 65 seconds later:         ${B4:- nothing}"
cleanup
case "$B2/$B3" in
*replica/file*/*home/file*) echo "RESULT BUG: the NFSv4.2 client shows old contents, also 65 s later ($(echo $B4 | wc -w) of 2)" ;;
/) [ -z "$B4" ] && echo "RESULT OK: the NFSv4.2 client shows the new contents each time" ||
	echo "RESULT ERROR: right at first, wrong after 65 s:$B4" ;;
*) echo "RESULT ERROR: wrong in only one of the cases:$B2$B3" ;;
esac
