#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the target's builder, root)
# The build-time payload of wrouesnel/fix-zloop-ztest-timeout-v2-r1205
# (docs/reproducer-format.md, "Payloads"): each build's own scripts/zloop.sh
# and .github/workflows/zloop.yml, which the OpenZFS build disk doesn't
# carry (zloop.sh is installed under /usr/share/zfs).  Nothing is built.
#   common         nothing
#   repro | fixed  OUTDIR/zloop.sh, OUTDIR/zloop.yml of REPO@SHA
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
mkdir -p "$O"
[ "$PART" = common ] && { echo "nothing in common" >"$O/README"; exit 0; }
REPO=${3:?repo} SHA=${4:?sha}
W=$(mktemp -d /tmp/payload.XXXXXX)
git init -q "$W/src"
cd "$W/src"
for i in 1 2 3 4 5; do git fetch -q --depth 1 --filter=blob:none "$REPO" "$SHA" && break; sleep $((i * 15)); done
git -c advice.detachedHead=false checkout -q FETCH_HEAD -- scripts/zloop.sh .github/workflows/zloop.yml
cp scripts/zloop.sh "$O/zloop.sh"; cp .github/workflows/zloop.yml "$O/zloop.yml"
echo "zloop.sh and zloop.yml of ${REPO%.git}/commit/$SHA" >"$O/SOURCES.txt"
cd /; rm -rf "$W"
