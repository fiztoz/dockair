#!/bin/bash
# Exercise a release archive entirely under a temporary HOME and prefix.
set -eu
[ "$#" -eq 1 ] || { echo 'Usage: scripts/release/smoke.sh ARCHIVE.tar.gz' >&2; exit 2; }
archive=$1
[ -f "$archive" ] || { echo "Archive not found: $archive" >&2; exit 1; }
archive=$(cd "$(dirname "$archive")" && pwd -P)/$(basename "$archive")
tmp=$(mktemp -d "${TMPDIR:-/tmp}/dockair-release-smoke.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/extract" "$tmp/home"
export HOME="$tmp/home"
export CI=1
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
tar -xzf "$archive" -C "$tmp/extract"
# Require exactly one release root.
shopt -s nullglob dotglob
roots=("$tmp/extract"/*)
[ "${#roots[@]}" -eq 1 ] && [ -d "${roots[0]}" ] || { echo 'Expected one release directory' >&2; exit 1; }
release=${roots[0]}
prefix="$tmp/prefix"
[ -x "$release/install.sh" ] && [ -x "$release/dockair" ] || { echo 'Archive is missing its installer or executable' >&2; exit 1; }
[ -d "$release/licenses" ] || { echo 'Archive is missing licenses' >&2; exit 1; }
# Missing runtime prerequisites are expected on CI; --check reports them with 1.
check_status=0
"$release/install.sh" --check --non-interactive || check_status=$?
[ "$check_status" -eq 0 ] || [ "$check_status" -eq 1 ] || exit "$check_status"
"$release/install.sh" --prefix "$prefix" --non-interactive
[ ! -e "$prefix/libexec/dockair/current/dockair-pod" ] || { echo 'Stock install unexpectedly included the pod bundle' >&2; exit 1; }
"$prefix/bin/dockair" --version
# Reinstall the same payload to exercise upgrade semantics without changing state outside the prefix.
"$release/install.sh" --prefix "$prefix" --non-interactive
if [ -d "$release/dockair-pod" ]; then
  "$release/install.sh" --prefix "$prefix" --with-pod --non-interactive
  [ -d "$prefix/libexec/dockair/current/dockair-pod" ] || { echo 'Pod bundle was not installed' >&2; exit 1; }
fi
"$release/install.sh" --prefix "$prefix" --uninstall
[ ! -e "$prefix/bin/dockair" ] && [ ! -L "$prefix/bin/dockair" ] || { echo 'Uninstall left the executable link' >&2; exit 1; }
[ ! -e "$prefix/libexec/dockair/receipt" ] || { echo 'Uninstall left the receipt' >&2; exit 1; }
printf 'Release smoke test passed.\n'
