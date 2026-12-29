#!/bin/bash
# payload.sh PART OUTDIR ...   (the target's builder, root)
# The build-time payload of wrouesnel/fix-remount-xattr-dir
# (docs/reproducer-format.md, "Payloads"), from the target's distribution:
#   common  OUTDIR/util/: its mount(8), umount(8), setfattr(1) and getfattr(1),
#           with their libraries (the userland's mount is busybox's, which
#           doesn't use libmount and never passes the mount table's options)
#   repro | fixed   nothing
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
mkdir -p "$O"
[ "$PART" = common ] || exit 0
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
retry apt-get update -qq
retry apt-get install -y -qq --no-install-recommends mount attr >/dev/null
mkdir -p "$O/util/lib"
for p in mount umount setfattr getfattr; do
	f=$(command -v $p); cp -L "$f" "$O/util/$p"
	ldd "$f" | grep -o '/[^ ]*' | sort -u | while read -r l; do cp -Ln "$l" "$O/util/lib/" 2>/dev/null || true; done
done
{
	. /etc/os-release
	echo "From $PRETTY_NAME (PACKAGE VERSION SOURCE):"
	for p in mount attr libmount1 libblkid1 libselinux1 libpcre2-8-0 libattr1 libc6; do
		dpkg-query -W -f '  ${Package} ${Version} ${source:Package}\n' "$p" 2>/dev/null || true
	done
} >"$O/SOURCES.txt"
