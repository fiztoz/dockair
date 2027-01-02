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
app="$temp/expanded/component.pkg/Payload/Applications/DockAir.app"
helpers="$temp/expanded/helpers.pkg/Payload/usr/local/libexec/dockair-pod"
if [[ "$package" == "$directory/$name.pkg" ]]; then
  /bin/bash "$root/scripts/release/verify-desktop.sh" "$app" "$version" "$team"
else
  /bin/bash "$root/scripts/release/verify-desktop.sh" "$app" "$version"
fi
/usr/bin/diff -qr "$helpers" "$temp/archive/$name/dockair-pod"
/usr/sbin/installer -showChoicesXML -pkg "$package" -target / > "$temp/choices.plist"
/usr/bin/python3 -IB - "$temp" "$version" "$root" <<'PY'
from pathlib import Path
import plistlib, runpy, sys, xml.etree.ElementTree as ET
work, version, repo = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
expanded = work / 'expanded'
if {p.name for p in expanded.glob('*.pkg')} != {'component.pkg', 'helpers.pkg'}:
    raise SystemExit('Unexpected installer components')
base = 'io.github.fiztoz.dockair'
choices = {}
def visit(items):
    for item in items:
        choices[item['choiceIdentifier']] = item
        visit(item.get('childItems', []))
visit(plistlib.loads((work / 'choices.plist').read_bytes()))
assets = runpy.run_path(str(repo / 'runtime/pod/packaged_assets.py'))
for name, receipt, optional in [('component.pkg', base, False), ('helpers.pkg', base + '.pod', True)]:
    component = expanded / name
    choice = choices[receipt]
    if choice['choiceIsSelected'] != int(not optional) or choice['choiceIsEnabled'] != optional:
        raise SystemExit('Unexpected installer choices')
    info = ET.parse(component / 'PackageInfo').getroot()
    if (info.get('identifier'), info.get('version'), info.get('install-location')) != (receipt, version, '/'):
        raise SystemExit('Unexpected package receipt')
    expected = (repo / 'scripts/release/preinstall').read_bytes()
    if optional:
        expected = expected.replace(b'component=main', b'component=helpers')
    scripts = component / 'Scripts'
    if set(scripts.iterdir()) != {scripts / 'preinstall'} or (scripts / 'preinstall').read_bytes() != expected:
        raise SystemExit('Unexpected installer scripts')
    payload = component / 'Payload'
    if optional:
        assets['verify_bundle'](payload / 'usr/local/libexec/dockair-pod')
    for path in payload.rglob('*'):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise SystemExit('Invalid installer file type')
        if path.name.startswith('._'):
            continue
        executable = path.is_dir() or (path.name in (*assets['EXECUTABLES'], 'DockAir', 'dockair') and 'licenses' not in path.parts)
        mode = path.stat().st_mode
        if mode & 0o7022 or not mode & 0o004 or (executable and not mode & 0o001):
            raise SystemExit('Invalid installer permissions: ' + str(path.relative_to(payload)))
PY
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
