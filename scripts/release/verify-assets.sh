#!/bin/bash
# Exercise a finished release without installing files into the host prefix.
set -euo pipefail
[ "$#" -eq 2 ] || { echo 'Usage: verify-assets.sh VERSION OUTPUT_DIR' >&2; exit 2; }
version=$1
directory=$(cd "$2" && pwd -P)
root=$(cd "$(dirname "$0")/../.." && pwd -P)
name="DockAir-$version-macos-arm64"
archive="$directory/$name.tar.gz"
packages=("$directory/$name.pkg" "$directory/$name-unsigned.pkg")
package=
for candidate in "${packages[@]}"; do
  if [[ -f "$candidate" ]]; then
    [[ -z "$package" ]] || { echo 'Expected one installer package' >&2; exit 1; }
    package=$candidate
  fi
done
[[ -n "$package" && -f "$archive" ]] || { echo 'Missing installer or archive' >&2; exit 1; }
# Tie the archive to this source build. The download verifier also compares
# its executable with the installer payload and exercises both distributions.
tar -xzOf "$archive" "$name/dockair" | cmp "$root/bin/dockair" -
(cd "$directory" && shasum -a 256 "$(basename "$package")" "$name.tar.gz" > SHA256SUMS)
"$root/scripts/release/verify-downloaded.sh" "$version" "$directory"
