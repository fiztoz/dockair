#!/bin/bash
# Package the desktop separately from the CLI. Never fall back to ad-hoc signing on a release request.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
[[ $# == 3 || ( $# == 4 && ${4:-} == --developer-id ) ]] ||
  fail 'Usage: build-desktop-app.sh BINARY VERSION OUTPUT.app [--developer-id]'
binary=$1
version=$2
output=$3
[[ -f "$binary" && -x "$binary" ]] || fail 'Expected an executable desktop binary'
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Expected a three-part version'
[[ "$output" == *.app && ! -e "$output" && ! -L "$output" ]] || fail 'Choose a new .app output path'
args=(--sign - --timestamp=none)
if [[ $# == 4 ]]; then
  [[ ${APPLE_TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || fail 'Set APPLE_TEAM_ID'
  [[ ${APPLE_APPLICATION_IDENTITY:-} == "Developer ID Application: "*" ($APPLE_TEAM_ID)" ]] ||
    fail 'Set a matching full Developer ID Application identity'
  args=(--sign "$APPLE_APPLICATION_IDENTITY" --timestamp)
  if [[ -n ${DOCKAIR_SIGNING_KEYCHAIN:-} ]]; then args+=(--keychain "$DOCKAIR_SIGNING_KEYCHAIN"); fi
fi
parent=$(cd "$(dirname "$output")" && pwd -P)
output="$parent/$(basename "$output")"
stage=$(mktemp -d "$parent/.dockair-desktop.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/DockAir.app"
mkdir -p "$app/Contents/MacOS"
/usr/bin/install -m 755 "$binary" "$app/Contents/MacOS/DockAir"
plist="$app/Contents/Info.plist"
/usr/bin/plutil -create xml1 "$plist"
field() { /usr/bin/plutil -insert "$1" -string "$2" "$plist"; }
field CFBundleIdentifier io.dockair.desktop
field CFBundleName DockAir
field CFBundleExecutable DockAir
field CFBundlePackageType APPL
field CFBundleInfoDictionaryVersion 6.0
field CFBundleVersion "$version"
field CFBundleShortVersionString "$version"
field LSMinimumSystemVersion 26.0
field NSPrincipalClass NSApplication
/usr/bin/plutil -lint "$plist" >/dev/null
/usr/bin/codesign --force --options runtime "${args[@]}" "$app"
/usr/bin/codesign --verify --strict "$app"
if [[ $# == 4 ]]; then
  /usr/bin/codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\"" "$app"
fi
/bin/mv -n "$app" "$output"
[[ ! -e "$app" ]] || fail 'Destination already exists'
echo "Built $output"
