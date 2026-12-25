#!/bin/bash
# payload.sh PART OUTDIR ...   (the target's builder, root)
# The build-time payload of wrouesnel/fix-mount-remount-seclabel-v2
# (docs/reproducer-format.md, "Payloads"), from the target's distribution:
#   common  OUTDIR/policy: its targeted SELinux policy, as its init loads it
#           OUTDIR/util/: its mount(8), umount(8) and findmnt(8), with their
#           libraries (the userland's mount is busybox's, which doesn't use
#           libmount)
#   repro | fixed   nothing
set -euo pipefail
PART=${1:?part} O=${2:?outdir}
mkdir -p "$O"
[ "$PART" = common ] || exit 0
W=$(mktemp -d /tmp/payload.XXXXXX)
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retry $i: $*" >&2; sleep $((i * 15)); done; return 1; }
retry dnf -y -q install --setopt=install_weak_deps=False dnf-plugins-core util-linux-core >/dev/null
(cd "$W" && retry dnf -q download selinux-policy-targeted)
mkdir -p "$W/pol"
(cd "$W/pol" && rpm2cpio ../selinux-policy-targeted-*.noarch.rpm | cpio -idm --quiet)
pol=$(find "$W/pol/etc/selinux/targeted/policy" -name 'policy.*' | sort -V | tail -1)
[ -s "$pol" ] || { echo "no binary policy in selinux-policy-targeted" >&2; exit 1; }
cp "$pol" "$O/policy"
mkdir -p "$O/util/lib"
for p in mount umount findmnt; do
	f=$(command -v $p); cp -L "$f" "$O/util/$p"
	ldd "$f" | grep -o '/[^ ]*' | sort -u | while read -r l; do cp -Ln "$l" "$O/util/lib/" 2>/dev/null || true; done
done
{
	. /etc/os-release
	echo "From $PRETTY_NAME (PACKAGE SOURCE-RPM):"
	(cd "$W" && rpm -qp --qf '  %{NAME}-%{VERSION}-%{RELEASE} %{SOURCERPM}\n' selinux-policy-targeted-*.noarch.rpm 2>/dev/null)
	for f in "$O"/util/mount "$O"/util/lib/*; do
		b=$(basename "$f"); for d in /usr/bin /usr/lib64 /lib64; do [ -e "$d/$b" ] && { rpm -qf --qf '  %{NAME}-%{VERSION}-%{RELEASE} %{SOURCERPM}\n' "$d/$b"; break; }; done
	done | grep -v 'not owned' | sort -u
} >"$O/SOURCES.txt"
basename "$pol" >"$O/policy.name"
