#!/bin/bash
# demo.sh -- on Linux 7.3, an NFS client gets "Stale file handle" for a
# snapshot that isn't mounted on the server.
#
# A snapshot in .zfs/snapshot is mounted when somebody first uses it.  When
# that is an NFS client, ZFS looks up the snapshot's path in the NFS server's
# thread.  Since Linux 7.3 kernel threads have an empty root directory, so the
# lookup fails and the client gets ESTALE, every time.
#
# Steps:
#   1. a pool with two snapshots, v3 and v4; an NFS server and a client of it,
#      both in this VM, over loopback
#   2. NFSv3: mount snapshot v3 and read a file in it
#   3. NFSv4.2: mount the file system and read a file in snapshot v4
#   4. for comparison: use both snapshots on the server, which mounts them, and
#      do the same again
#   5. RESULT BUG if both failed in 2 and 3 and worked in 4, RESULT OK if
#      everything worked
#
# Run as root:  /demo/demo.sh       about half a minute
set -u
P=nfsdemo FS=nfsdemo/fs D=/nfsdemo/fs MNT=/mnt/nfs
S=$D/.zfs/snapshot

run() { echo "# $*"; "$@"; }
step() { echo; echo "=============================================================="; echo "== $*"; echo "=============================================================="; }
note() { echo "   $*"; }
stop() {
	umount -f $MNT 2> /dev/null
	exportfs -ua 2> /dev/null
	rpc.nfsd 0 2> /dev/null
	sleep 1
}
die() { echo "RESULT ERROR: $*"; stop; zpool export $P 2> /dev/null; exit 2; }

nfs_start() {
	run modprobe nfsd || return 1
	run modprobe nfsv3 || return 1
	run modprobe nfsv4 || return 1
	grep -q ' /proc/fs/nfsd ' /proc/mounts || run mount -t nfsd nfsd /proc/fs/nfsd || return 1
	ip link set lo up 2> /dev/null || ifconfig lo 127.0.0.1 up
	# what a distribution's packages would set up
	grep -q '^_rpc:' /etc/passwd || echo '_rpc:x:998:65534::/run/rpcbind:/bin/false' >> /etc/passwd
	[ -f /etc/netconfig ] || printf '%s\n' \
	    'udp tpi_clts v inet udp - -' 'tcp tpi_cots_ord v inet tcp - -' \
	    'udp6 tpi_clts v inet6 udp - -' 'tcp6 tpi_cots_ord v inet6 tcp - -' \
	    'local tpi_cots_ord - loopback - - -' > /etc/netconfig
	mkdir -p /var/lib/nfs/sm /var/lib/nfs/sm.bak /var/lib/nfs/v4recovery /run/rpcbind $MNT
	touch /var/lib/nfs/etab /var/lib/nfs/rmtab /etc/exports
	run rpcbind || return 1
	run exportfs -o ro,crossmnt,no_root_squash,no_subtree_check,insecure "127.0.0.1:$D" || return 1
	run rpc.mountd || return 1
	# an NFSv4 client can't open a file in the server's first 90 seconds (the
	# grace period): make that 10
	run rpc.nfsd -L 10 -G 10 8 || return 1
	run sleep 12
}

snapmounts() {
	echo "   snapshots mounted on the server: $(awk -v d="$FS@" 'index($1, d) == 1 && $3 == "zfs" { print $1 }' /proc/mounts | xargs | grep . || echo none)"
}

# read_v3, read_v4: set GOT to the file's text or to the error.  The server
# answers the request that mounts a snapshot with ESTALE on purpose, so that the
# client looks it up again; mount.nfs doesn't always do that, so try 3 times.
read_v3() {
	local i
	for i in 1 2 3; do
		echo "# mount.nfs 127.0.0.1:$S/v3 $MNT -o ro,vers=3,nolock,soft,retry=0"
		if GOT=$(timeout 60 mount.nfs "127.0.0.1:$S/v3" $MNT -o ro,vers=3,nolock,soft,retry=0 2>&1); then
			echo "# cat $MNT/file"
			GOT=$(timeout 60 cat $MNT/file 2>&1)
			umount $MNT
			break
		fi
		GOT=$(echo "$GOT" | head -n 1)
		echo "   $GOT"
		sleep 1
	done
	echo "   NFSv3 client:   $GOT"
}
read_v4() {
	run timeout 60 mount.nfs "127.0.0.1:$D" $MNT -o ro,vers=4.2,soft || die "the NFSv4.2 mount of the file system failed"
	echo "# cat $MNT/.zfs/snapshot/v4/file"
	GOT=$(timeout 60 cat $MNT/.zfs/snapshot/v4/file 2>&1)
	echo "   NFSv4.2 client: $GOT"
	umount $MNT
}

stop 2> /dev/null
zpool destroy -f $P 2> /dev/null
echo "kernel $(uname -r), zfs $(cat /sys/module/zfs/version)"

step "1. pool on $DEMO_DISK with two snapshots; NFS server and client in this VM"
run zpool create -f $P "$DEMO_DISK" || die "could not create the pool"
run zfs create -o snapdir=visible $FS || die "could not create $FS"
for s in v3 v4; do
	echo "contents of snapshot $s" > $D/file
	run zfs snapshot $FS@$s || die "snapshot"
done
nfs_start || die "the NFS server didn't start"
snapmounts

step "2. NFSv3: mount snapshot v3, which isn't mounted on the server"
read_v3; A3=$GOT
snapmounts

step "3. NFSv4.2: read a file in snapshot v4, which isn't mounted on the server"
read_v4; A4=$GOT
snapmounts

step "4. the same with both snapshots mounted on the server by a local read"
run cat $S/v3/file $S/v4/file || die "the snapshots can't be read on the server"
snapmounts
read_v3; B3=$GOT
read_v4; B4=$GOT

step "5. result"
printf '   %-10s %-46s %s\n' client "snapshot not mounted on the server" "already mounted there" \
    NFSv3 "$(echo "$A3" | sed 's/ for 127.*//; s/^mount.nfs: //')" "$B3" \
    NFSv4.2 "$(echo "$A4" | sed 's/^cat: .*: //')" "$B4"
stop
echo; zpool status $P | sed 's/^/   /'
run zpool export $P
G3='contents of snapshot v3' G4='contents of snapshot v4'
[ "$B3/$B4" = "$G3/$G4" ] || { echo "RESULT ERROR: mounted snapshots can't be read over NFS either"; exit 2; }
case "$A3/$A4" in
"$G3/$G4") echo "RESULT OK: NFSv3 and NFSv4.2 clients can read snapshots that weren't mounted on the server"; exit 0 ;;
*[Ss]tale*/*[Ss]tale*) echo "RESULT BUG: Stale file handle over NFSv3 and NFSv4.2 for a snapshot that isn't mounted on the server"; exit 1 ;;
*) echo "RESULT ERROR: unexpected: $A3 / $A4"; exit 2 ;;
esac
