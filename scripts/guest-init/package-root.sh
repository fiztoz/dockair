#!/bin/sh
set -eu
binary=${1:?compiled daemon required}
destination=${2:?staging directory required}
mkdir -p "$destination/sbin" "$destination/proc/self"
cp "$binary" "$destination/sbin/vminitd"
# glibc requires an absolute executable placeholder before procfs is mounted.
ln -s /sbin/vminitd "$destination/proc/self/exe"
ldd "$binary" > /tmp/guest-libraries
if grep -q 'not found' /tmp/guest-libraries; then
    cat /tmp/guest-libraries >&2
    exit 1
fi
{ awk '/=> \// {print $3}' /tmp/guest-libraries
  sed -n 's|^[[:space:]]*\(/[^[:space:]]*\).*|\1|p' /tmp/guest-libraries
} | sort -u > /tmp/guest-library-paths
while IFS= read -r library; do
    mkdir -p "$destination$(dirname "$library")"
    cp -L "$library" "$destination$library"
done < /tmp/guest-library-paths
