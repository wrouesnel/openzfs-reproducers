#!/bin/bash
# demo.sh -- bug #454: a file is lost when a directory's ZAP can't be shrunk.
#
# A directory with more than about 2000 names, or with a name of 50 bytes or
# more, is a fat ZAP: a header block, and leaf blocks that hold the names.
# When the last name of a leaf is removed, zap_shrink() reads the leaf next to
# it, to merge the two if both are empty.
# If no copy of that block can be read, fzap_remove() returns the error, but
# the name has already been removed:
#   mv         the old name is gone and the new one isn't created: the file
#              has no name, and its data can't be reached
#   mv -f over an existing file: that file's name is gone
#   rm, rmdir  the name is gone, but the object is never freed
# ZFS keeps two copies of a directory block (redundant_metadata=all).  Each
# round makes a filesystem with a directory of 3000 names, exports the pool,
# overwrites copies of the directory's last leaf on the disk with random
# bytes, imports the pool, and runs the command on every name:
#   control   mv, ONE of the two copies overwritten: nothing may fail
#   mv, mv-over, rm, rmdir   BOTH copies overwritten.  The names in that block
#             can't be read, so the command fails for them; that is expected.
#             All others must work, or leave the name in place.
# After another export and import, every name whose command failed is looked up
# again: "Invalid exchange" (a bad checksum) is a name in the bad block, "No
# such file or directory" is a name that is lost.
#   repro -> "RESULT BUG: ..."   fixed -> "RESULT OK: ..."
# Pool demo454 on the run disk $DEMO_DISK, exported at the end.
# About 3 minutes.
set -u
P=demo454 D=/var/tmp/demo454 N=3000
V=${DEMO_DISK:-}
mkdir -p $D /etc/zfs
run() { echo "\$ $*"; "$@"; }
result() {	# the RESULT line, also through the kernel's console
	echo N >/sys/module/printk/parameters/time 2>/dev/null
	echo "<2>$1" >/dev/kmsg 2>/dev/null
	echo; echo "$1"
}
die() { result "RESULT ERROR: $*"; exit 2; }
st() { echo "--- zpool status -v $P   ($1)"; zpool status -v $P | sed 's/^/    /'; }
import() { run zpool import -o cachefile=none -d "${V%/*}" $P || die "import failed"; }
lostops= nlost=0 badops=
# damage OBJECT COPIES: overwrite that many copies of the object's last leaf
damage() {
	local n=0 last d off sz
	echo "\$ zdb -e -p ${V%/*} -dddddd $FS $1   (the directory's blocks)"
	zdb -e -p "${V%/*}" -dddddd $FS $1 >$D/zdb.txt 2>&1
	last=$(awk '/Total blocks:/ { print $NF - 1; exit }' $D/zdb.txt)
	[ "${last:-0}" -gt 2 ] || die "the directory isn't a fat ZAP with several leaves"
	d=$(awk -v o="$(printf %x $((last * 16384)))" '$1 == o && $2 == "L0" {
	    for (i = 3; i <= NF; i++) if ($i ~ /^[0-9]+:[0-9a-f]+:[0-9a-f]+$/) print $i }' $D/zdb.txt)
	echo "  block 0 is the ZAP's header, blocks 1-$last are its leaves; block $last is at" $d
	[ "$(wc -w <<<"$d")" = 2 ] || die "expected two copies of block $last"
	for d in $d; do
		[ $n -lt $2 ] || break
		off=$((0x$(cut -d: -f2 <<<"$d"))) sz=$((0x$(cut -d: -f3 <<<"$d")))
		# a DVA's offset is from the end of the two front labels and the boot area (4 MiB)
		run dd if=/dev/urandom of="$V" bs=512 seek=$(((off + 0x400000) / 512)) count=$((sz / 512)) conv=notrunc,fsync status=none
		n=$((n + 1))
	done
	echo "  overwrote $n of 2 copies of block $last"
}
# wrong DIR PREFIX: readable files in DIR whose content isn't PREFIX + number
wrong() {
	local i l n=0
	for ((i = 1; i <= N; i++)); do
		[ -f $1/f$i ] || continue
		l=; read -r l <$1/f$i; [ "$l" = "$2$i" ] || n=$((n + 1))
	done 2>/dev/null
	echo $n
}
# op NAME COPIES: one round
op() {
	local name=$1 copies=$2 cmd=$1 kind=file i nfail neio=0 lost= bad e
	echo; echo "################ $name: $copies of 2 copies of one directory block damaged ################"
	[ $name = control ] && cmd=mv
	[ $name = rmdir ] && kind=directorie
	FS=$P/$name M=/$P/$name
	run zfs create $FS || die "zfs create failed"
	echo "\$ (mkdir $M/big $M/dst; $N ${kind}s big/f1..big/f$N$([ $kind = file ] && echo ', each contains its own name'))"
	mkdir $M/big $M/dst
	for ((i = 1; i <= N; i++)); do
		if [ $kind = file ]; then echo f$i >$M/big/f$i; else mkdir $M/big/f$i; fi || die "can't create big/f$i"
	done
	i=$(stat -c %i $M/big)
	run zpool export $P || die "export failed"
	damage $i $copies
	import
	: >$D/failed; : >$D/err
	case $cmd in
	mv)	echo "\$ for i in \$(seq $N); do mv big/f\$i dst/f\$i || echo f\$i >>failed; done" ;;
	mv-over) echo "\$ for i in \$(seq $N); do echo new\$i >dst/f\$i; mv -f dst/f\$i big/f\$i && rm big/f\$i || echo f\$i >>failed; done" ;;
	rm)	echo "\$ for i in \$(seq $N); do rm big/f\$i || echo f\$i >>failed; done" ;;
	rmdir)	echo "\$ for i in \$(seq $N); do rmdir big/f\$i || echo f\$i >>failed; done" ;;
	esac
	for ((i = 1; i <= N; i++)); do
		case $cmd in
		mv)	mv $M/big/f$i $M/dst/f$i ;;
		mv-over) echo new$i >$M/dst/f$i; mv -f $M/dst/f$i $M/big/f$i && rm $M/big/f$i ;;
		rm)	rm $M/big/f$i ;;
		rmdir)	rmdir $M/big/f$i ;;
		esac 2>>$D/err || echo f$i >>$D/failed
	done
	grep -v '^ *+' $D/err | tail -n 2 | sed 's/^/    /'
	run zpool sync $P
	st "after $name"
	run zpool export $P || die "export failed"
	import
	nfail=$(wc -l <$D/failed)
	for i in $(cat $D/failed); do
		e=$(LC_ALL=C stat $M/big/$i 2>&1 >/dev/null) && continue
		case $e in
		*"No such file"*) lost+="$i " ;;
		*) neio=$((neio + 1)) ;;
		esac
	done
	echo "  $cmd worked for $((N - nfail)) names and failed for $nfail; of those, $neio are in the bad block (Invalid exchange: a bad checksum)"
	bad=$(wrong $M/big f)
	if [ $cmd = mv ]; then
		echo "  files in dst: $(ls $M/dst | wc -l)"
		bad=$((bad + $(wrong $M/dst f)))
	fi
	echo "  files with the wrong contents: $bad"
	if [ -n "$lost" ]; then
		echo "  $cmd FAILED, BUT THE NAME IS GONE: $lost"
		for i in $lost; do
			grep -v '^ *+' $D/err | grep -w "$i" | tail -n 1 | sed 's/^/    then: /'
			ls -ld $M/big/$i $M/dst/$i 2>&1 | sed 's/^/    now:  /'
			[ $cmd = mv ] && echo "    the file that contained \"$i\" has no name anymore"
		done
		nlost=$((nlost + $(wc -w <<<"$lost"))) lostops+="$name "
	fi
	[ $bad = 0 ] || badops+="$name: $bad files with wrong contents; "
	if [ $name = control ]; then
		[ $nfail = 0 ] || badops+="control: $nfail failures with one good copy; "
	else
		[ $neio -gt 0 ] || badops+="$name: the damage wasn't hit; "
	fi
}

echo "# $(uname -sr); build ${DEMO_BUILD:-?}: $(cat /sys/module/zfs/version)"
echo "# vdev: $V"
[ -n "$V" ] || die "needs a run disk (DEMO_DISK)"
zpool destroy -f $P 2>/dev/null; zpool labelclear -f "$V" 2>/dev/null
run zpool create -f -o cachefile=none -O atime=off -O mountpoint=/$P $P "$V" || die "zpool create failed"
run zfs get -o property,value,source copies,redundant_metadata $P
op control 1
for o in mv mv-over rm rmdir; do op $o 2; done
echo; echo "################ the end state ################"
run zpool scrub -w $P
st "after a scrub"
echo "\$ ls $P/mv/dst | wc -l; ls $P/mv/big"
ls /$P/mv/dst | wc -l; ls /$P/mv/big 2>&1 | tail -3
run zpool export $P
echo; echo "# summary: names lost: $nlost${lostops:+ (${lostops% })}"
[ -z "$badops" ] || die "$badops"
if [ $nlost -gt 0 ]; then
	result "RESULT BUG: ${lostops% }: with one directory block damaged on the disk (both copies), the command reported an error for a name in another block, but had removed the name: $nlost names lost; with one good copy nothing failed"
	exit 1
fi
result "RESULT OK: with one directory block damaged on the disk (both copies), only the names in that block failed, and no other name was lost; with one good copy nothing failed"
exit 0
