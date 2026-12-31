#!/bin/bash
# Verify release assets without changing them or installing into the host prefix.
set -euo pipefail
[ "$#" -eq 2 ] || { echo 'Usage: verify-downloaded.sh VERSION ARTIFACT_DIR' >&2; exit 2; }
version=$1
case "$version" in ''|*[!0-9.]*|.*|*.|*..*) echo 'Invalid version' >&2; exit 2 ;; esac
directory=$(cd "$2" && pwd -P)
root=$(cd "$(dirname "$0")/../.." && pwd -P)
name="DockAir-$version-macos-arm64"
archive="$directory/$name.tar.gz"
package=
for candidate in "$directory/$name.pkg" "$directory/$name-unsigned.pkg"; do
  if [ -f "$candidate" ]; then
    [ -z "$package" ] || { echo 'Expected exactly one installer package' >&2; exit 1; }
    package=$candidate
  fi
done
[ -n "$package" ] && [ -f "$archive" ] && [ -f "$directory/SHA256SUMS" ] || { echo 'Missing installer, archive, or SHA256SUMS' >&2; exit 1; }
case "${EXPECTED_SIGNING:-auto}:$(basename "$package")" in
  auto:*|unsigned:"$name-unsigned.pkg"|developer-id:"$name.pkg") ;;
  *) echo 'Unexpected installer signing mode' >&2; exit 1 ;;
esac
# Require exactly these two assets in the recorded manifest and verify before extraction.
python3 - "$directory" "$(basename "$package")" "$(basename "$archive")" <<'PY'
import hashlib, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
expected = set(sys.argv[2:])
seen = set()
for line in (root / 'SHA256SUMS').read_text(encoding='ascii').splitlines():
    match = re.fullmatch(r'([0-9a-fA-F]{64}) [ *]([^/]+)', line)
    if not match or match[2] not in expected or match[2] in seen:
        raise SystemExit('Invalid SHA256SUMS asset list')
    path = root / match[2]
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    if digest.hexdigest() != match[1].lower():
        raise SystemExit('Checksum mismatch: ' + match[2])
    seen.add(match[2])
if seen != expected:
    raise SystemExit('SHA256SUMS does not cover both assets')
PY
temp=$(mktemp -d "${TMPDIR:-/tmp}/dockair-downloaded.XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
mkdir "$temp/archive"
tar -xzf "$archive" -C "$temp/archive"
cli="$temp/archive/$name/dockair"
[ -x "$cli" ] || { echo 'Missing archive executable' >&2; exit 1; }
/usr/bin/lipo "$cli" -verify_arch arm64
/usr/bin/xcrun vtool -show-build "$cli" > "$temp/build-version"
python3 - "$temp/build-version" <<'PY'
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
blocks = re.split(r'Load command \d+\s*', text)[1:]
builds = [b for b in blocks if re.search(r'^\s*cmd LC_BUILD_VERSION\s*$', b, re.M)]
if len(builds) != 1 or not re.search(r'^\s*platform MACOS\s*$', builds[0], re.M) or not re.search(r'^\s*minos 26\.0(?:\.0)?\s*$', builds[0], re.M):
    raise SystemExit('Expected Mach-O macOS minimum deployment target 26.0')
PY
if [[ "$package" == "$directory/$name.pkg" ]]; then
  /usr/sbin/pkgutil --check-signature "$package" > "$temp/installer-signature"
  team=$(awk '/1[.] Developer ID Installer: / { print $NF }' "$temp/installer-signature" | tr -d '()')
  [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo 'Expected a Developer ID Installer leaf' >&2; exit 1; }
  /usr/bin/xcrun stapler validate "$package"
  /usr/sbin/spctl --assess --type install "$package"
  for binary in "$cli" "$temp/archive/$name/dockair-pod/PodSupervisor"; do
    /usr/bin/codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\"" "$binary"
  done
fi
/usr/sbin/pkgutil --expand-full "$package" "$temp/expanded"
[ "$("$cli" --version)" = "$version" ] || { echo 'Archive version mismatch' >&2; exit 1; }
payload="$temp/expanded/component.pkg/Payload/usr/local"
cmp "$payload/bin/dockair" "$cli"
[ "$("$payload/bin/dockair" --version)" = "$version" ] || { echo 'Package version mismatch' >&2; exit 1; }
test -s "$payload/share/doc/dockair/licenses/LICENSE"
test -s "$payload/share/doc/dockair/licenses/NOTICE"
python3 - "$temp/expanded/Distribution" <<'PY'
import sys, xml.etree.ElementTree as ET
distribution = ET.parse(sys.argv[1])
if distribution.find('options').get('hostArchitectures') != 'arm64':
    raise SystemExit('Missing Apple Silicon installer requirement')
if distribution.find('.//os-version').get('min') != '26.0':
    raise SystemExit('Missing macOS 26 installer requirement')
PY
"$root/scripts/release/smoke.sh" "$archive"
printf 'Downloaded release assets verified.\n'
