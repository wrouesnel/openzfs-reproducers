#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the target's builder, root)
# The build-time payload of wrouesnel/fix-tinyzap-lookup-eoverflow-v2
# (docs/reproducer-format.md, "Payloads"): the helper module mkents.ko
# (mkents.c, below), built against each image's own OpenZFS commit.  It runs
# with the image's own zfs.ko: nothing in OpenZFS is changed.
#   common         nothing
#   repro | fixed  OUTDIR/mkents.ko, OUTDIR/kernel.txt, OUTDIR/mkents.c,
#                  OUTDIR/SOURCES.txt
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
K=${KERNEL:?KERNEL}
J=${MAKEJOBS:-$(nproc)}
mkdir -p "$O"
[ "$PART" = common ] && { echo "$K" >"$O/kernel.txt"; exit 0; }
REPO=${3:?repo} SHA=${4:?sha}; shift 4
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
W=$(mktemp -d /tmp/payload.XXXXXX)
. /kernel/env

git init -q "$W/src"; cd "$W/src"
git remote add origin "$REPO"
retry git fetch -q --filter=blob:none origin "$SHA"
git -c advice.detachedHead=false checkout -q "$SHA"
sh autogen.sh >"$W/autogen.log" 2>&1
./configure --with-config=kernel --with-linux="$KSRC" --with-linux-obj="$KOBJ" \
    "$@" >"$W/configure.log" 2>&1 || { tail -40 "$W/configure.log"; exit 1; }
# the whole build, for module/Module.symvers
make -s -j"$J" >"$W/make.log" 2>&1 || { grep -E 'error|Error' "$W/make.log" | head -60; exit 1; }

mkdir "$W/mk"
cat >"$W/mk/mkents.c" <<'EOF'
/*
 * mkents.c: give a directory the entry shape that TinyZAP was made for, the
 * object number and two more 64-bit integers.  Every entry of directory DIR
 * (an object number) in the unmounted dataset DS is removed and added again
 * as { dirent, 0x200000401, n }.
 *	insmod mkents.ko ds=POOL/FS dir=OBJ
 * It does this while it loads, and then fails to load on purpose.
 */
#include <linux/module.h>
#include <sys/zfs_context.h>
#include <sys/dmu.h>
#include <sys/dmu_objset.h>
#include <sys/dmu_tx.h>
#include <sys/zap.h>

static char *ds = "";
static unsigned long dir;
module_param(ds, charp, 0);
module_param(dir, ulong, 0);

#define	MAXE	64
static struct { char name[256]; uint64_t v[3]; } *e;

static int __init
mk_init(void)
{
	objset_t *os;
	zap_cursor_t zc;
	zap_attribute_t *za;
	dmu_tx_t *tx;
	int n = 0, i, err;

	err = dmu_objset_own(ds, DMU_OST_ZFS, B_FALSE, B_FALSE, FTAG, &os);
	if (err != 0) {
		pr_err("mkents: own %s: %d\n", ds, err);
		return (-ENODEV);
	}
	e = vmalloc(sizeof (*e) * MAXE);
	/* zap_attribute_long_alloc() isn't exported */
	za = kzalloc(sizeof (*za) + ZAP_MAXNAMELEN_NEW, GFP_KERNEL);
	if (e == NULL || za == NULL)
		goto out;
	za->za_name_len = ZAP_MAXNAMELEN_NEW;
	for (zap_cursor_init(&zc, os, dir); n < MAXE &&
	    zap_cursor_retrieve(&zc, za) == 0; zap_cursor_advance(&zc), n++) {
		strscpy(e[n].name, za->za_name, sizeof (e[n].name));
		e[n].v[0] = za->za_first_integer;
		e[n].v[1] = 0x200000401ULL;
		e[n].v[2] = n + 1;
	}
	zap_cursor_fini(&zc);
	tx = dmu_tx_create(os);
	dmu_tx_hold_zap(tx, dir, B_TRUE, NULL);
	err = dmu_tx_assign(tx, DMU_TX_WAIT);
	if (err != 0) {
		pr_err("mkents: assign %d\n", err);
		dmu_tx_abort(tx);
		goto out;
	}
	for (i = 0; i < n && err == 0; i++)
		err = zap_remove(os, dir, e[i].name, tx);
	for (i = 0; i < n && err == 0; i++)
		err = zap_add(os, dir, e[i].name, 8, 3, e[i].v, tx);
	dmu_tx_commit(tx);
	txg_wait_synced(dmu_objset_pool(os), 0);
	pr_info("mkents: %s dir %lu: %d entries rewritten with 3 integers, "
	    "err %d\n", ds, dir, n, err);
out:
	kfree(za);
	vfree(e);
	dmu_objset_disown(os, B_FALSE, FTAG);
	return (-ENODEV);
}
module_init(mk_init);
MODULE_LICENSE("CDDL");
EOF
Z=$W/src
cat >"$W/mk/Kbuild" <<EOF
obj-m := mkents.o
ccflags-y := -D_KERNEL -include $Z/zfs_config.h -I$Z/include/os/linux/kernel -I$Z/include/os/linux/spl -I$Z/include/os/linux/zfs -I$Z/include -std=gnu99 -Wno-declaration-after-statement
EOF
make -C "$KOBJ" M="$W/mk" KBUILD_EXTRA_SYMBOLS="$Z/module/Module.symvers" modules >"$W/mk.log" 2>&1 || { tail -40 "$W/mk.log"; exit 1; }
! grep -E 'undefined!' "$W/mk.log" || exit 1
[ "$(modinfo -F vermagic "$W/mk/mkents.ko" | cut -d' ' -f1)" = "$K" ] || { echo "mkents.ko is not for $K" >&2; exit 1; }
cp "$W/mk/mkents.ko" "$W/mk/mkents.c" "$O/"
strip --strip-debug "$O/mkents.ko"
echo "$K" >"$O/kernel.txt"
{
	echo "mkents.ko for $K, a helper module (mkents.c, made by payload.sh), built against:"
	echo "  ${REPO%.git}/commit/$SHA"
} >"$O/SOURCES.txt"
cat "$O/SOURCES.txt"
rm -rf "$W"
