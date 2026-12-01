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
temp=$(mktemp -d "${TMPDIR:-/tmp}/dockair-package-test.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
pkgutil --expand-full "$package" "$temp/expanded"
payload="$temp/expanded/component.pkg/Payload/usr/local"
cmp "$payload/bin/dockair" "$root/bin/dockair"
test "$("$payload/bin/dockair" --version)" = "$version"
test -s "$payload/share/doc/dockair/licenses/LICENSE"
test -s "$payload/share/doc/dockair/licenses/NOTICE"
python3 - "$temp/expanded/Distribution" <<'PY'
import sys
import xml.etree.ElementTree as ET

distribution = ET.parse(sys.argv[1])
if distribution.find("options").get("hostArchitectures") != "arm64":
    sys.exit("Missing Apple Silicon installer requirement")
if distribution.find(".//os-version").get("min") != "26.0":
    sys.exit("Missing macOS 26 installer requirement")
PY
"$root/scripts/release/smoke.sh" "$archive"
(cd "$directory" && shasum -a 256 "$(basename "$package")" "$name.tar.gz" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
