#!/bin/bash
# payload.sh PART OUTDIR [REPO SHA CONFIGURE...]   (the almalinux8 builder, root)
# The build-time payload of tigerblue77/test-runner-kill-py36-v3
# (docs/reproducer-format.md, "Payloads").
#   common          OUTDIR/root: a small AlmaLinux 8 root file system with
#                   EL8's python3 (3.6.8, the Python openzfs/zfs CI's almalinux8
#                   VMs run the ZTS runner with: configure picks python3,
#                   qemu-3-deps-vm.sh installs EL8's python3). The demo runs
#                   the runner in a chroot of it.
#   repro | fixed   OUTDIR/test-runner.py: tests/test-runner/bin/test-runner.py.in
#                   of that build's commit (REPO@SHA), with configure's one
#                   substitution (@PYTHON_SHEBANG@ -> python3).
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
DNF=(dnf -y -q --setopt=install_weak_deps=False --setopt=tsflags=nodocs)
mkdir -p "$O"
if [ "$PART" = common ]; then
	R=$O/root; mkdir -p "$R"
	PKGS='setup filesystem basesystem bash coreutils util-linux sed grep gawk findutils procps-ng python3'
	# shellcheck disable=SC2086
	retry "${DNF[@]}" --installroot="$R" --releasever=8 --setopt=reposdir=/etc/yum.repos.d \
	    --setopt=cachedir=/var/cache/dnf install $PKGS >/tmp/dnf.log 2>&1 || { tail -30 /tmp/dnf.log; exit 1; }
	rpm --root "$R" -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH} %{SOURCERPM}\n' | sort >/tmp/rpms.txt
	rm -rf "$R"/var/cache/dnf "$R"/var/lib/dnf "$R"/var/log/* "$R"/usr/share/{doc,man,info} \
	    "$R"/usr/lib/locale/locale-archive* 2>/dev/null || true
	find "$R/usr/share/locale" -mindepth 1 -maxdepth 1 ! -name 'en*' -exec rm -rf {} + 2>/dev/null || true
	mkdir -p "$R/w"		# the demo binds /demo here
	"$R/usr/bin/python3" -V >/dev/null 2>&1 || true
	{
		echo "AlmaLinux 8 root file system for the runner chroot (dnf --installroot, $(date -u +%F);"
		echo "AlmaLinux 8 BaseOS/AppStream). Packages: NAME VERSION SOURCE-RPM"
		echo "(sources: https://vault.almalinux.org/):"
		sed 's/^/  /' /tmp/rpms.txt
	} >"$O/SOURCES.txt"
	exit 0
fi
REPO=${3:?repo} SHA=${4:?sha}
U=${REPO#https://github.com/}; U=${U%.git}
command -v curl >/dev/null || retry "${DNF[@]}" install curl >/dev/null
retry curl -fsSL "https://raw.githubusercontent.com/$U/$SHA/tests/test-runner/bin/test-runner.py.in" -o "$O/test-runner.py.in"
sed 's|@PYTHON_SHEBANG@|python3|' "$O/test-runner.py.in" >"$O/test-runner.py"
rm -f "$O/test-runner.py.in"
chmod 755 "$O/test-runner.py"
echo "$PART: tests/test-runner/bin/test-runner.py.in of $REPO@$SHA (@PYTHON_SHEBANG@ -> python3)" >"$O/SOURCES.txt"
