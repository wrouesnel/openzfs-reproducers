#!/bin/bash
# demo.sh -- wrouesnel/fix-import-cachefile-scan-v7: a healthy pool whose disk has another name now isn't imported by the
# command of zfs-import-cache.service, `zpool import -c /etc/zfs/zpool.cache -aN`.
#
#   three pools, tank, data and home, on "disks" that are files; the cachefile is as after a crash, with all three in it
#   1. the disk of data has another name in the same directory: ought to be found, as `zpool import -c` searches for it.
#      bug: the kernel has written the cachefile again when tank and home were imported, without data; the search reads
#      that file and doesn't know about data.  The command succeeds
#   2. the disk of tank is missing, too, and the cachefile is a copy, which the kernel doesn't write.
#      bug: the search for tank keeps its filter, data is skipped, "cannot import '(null)'"
#   bug   (without the fix): data isn't imported                              -> RESULT BUG
#   fixed (the branch head): data is imported both times, tank is named in 2  -> RESULT OK
# Run as root: /demo/demo.sh   (a few seconds).
set -u
W=${DEMO_WORK:-/var/tmp/demo-cachefile}
C=/etc/zfs/zpool.cache
build=${DEMO_BUILD:-}
POOLS="tank data home"

say() { echo; echo "\$ $*"; }
fail() { echo "RESULT ERROR: $*"; exit 2; }
setup() { # the three pools, exported, with a cachefile that has all of them
	local p
	for p in $POOLS; do zpool destroy -f $p 2>/dev/null; done
	mkdir -p $W/away /etc/zfs; rm -f $C $W/cache $W/away/disk
	for p in $POOLS; do
		mkdir -p $W/$p; rm -f $W/$p/*
		truncate -s 256M $W/$p/disk
		zpool create -f -O mountpoint=none -o cachefile=$C $p $W/$p/disk || fail "could not create $p"
	done
	cp $C $W/cache || fail "no cachefile"
	for p in $POOLS; do zpool export $p || fail "could not export $p"; done
	cp $W/cache $C
}
run() { # CACHEFILE
	say "zpool import -c $1 -aN"
	zpool import -c $1 -aN > $W/out 2>&1; ret=$?
	sed 's/^/  /' $W/out
	echo "  exit status $ret"
	say "zpool list -o name,health"
	zpool list -o name,health | sed 's/^/  /'
}
imported() { [ "$(zpool list -Ho health $1 2>/dev/null)" = ONLINE ]; }

echo "# $(uname -sr); module $(cat /sys/module/zfs/version); build ${build:-?}"
bad=0

echo; echo "== 1. The disk of data has another name now; the default cachefile"
setup
say "mv $W/data/disk $W/data/renamed"
mv $W/data/disk $W/data/renamed
run $C
imported tank && imported home || fail "tank and home aren't imported"
if imported data; then
	echo "  data is imported"
else
	echo "  ==> WRONG: data is healthy, but it isn't imported, and the command says it succeeded"; bad=$((bad + 1))
fi

echo; echo "== 2. The same, and the disk of tank is missing; a copy of the cachefile"
setup
say "mv $W/data/disk $W/data/renamed; mv $W/tank/disk $W/away"
mv $W/data/disk $W/data/renamed; mv $W/tank/disk $W/away
run $W/cache
imported home || fail "home isn't imported"
if imported data; then
	echo "  data is imported"
	grep -q "cannot import 'tank': no such pool available" $W/out && [ $ret -ne 0 ] || fail "nothing says that tank is missing"
else
	echo "  ==> WRONG: data is healthy, but it isn't imported"; bad=$((bad + 1))
fi

echo
if [ $bad -gt 0 ]; then
	echo "RESULT BUG: a healthy pool whose disk was renamed isn't imported ($bad of 2 cases)"
	exit 1
fi
echo "RESULT OK: the pool whose disk was renamed is imported"
