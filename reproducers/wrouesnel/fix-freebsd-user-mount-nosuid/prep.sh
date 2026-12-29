#!/usr/bin/env bash
# prep.sh ROOT (FreeBSD, while the image is made): /demo/etc, the passwd files with uid 65534; the base has only root, and mount(8) crashes
# when it can't find the user who mounted a file system.
set -eu; mkdir -p "$1/etc"
printf 'root::0:0::0:0:Charlie &:/root:/usr/local/bin/bash\ndemouser:*:65534:65534::0:0:demo:/nonexistent:/usr/sbin/nologin\n' > "$1/etc/master.passwd"
pwd_mkdb -p -d "$1/etc" "$1/etc/master.passwd"
