#!/bin/bash
# Check a staged or extracted app without launching it.
set -euo pipefail
[[ $# == 2 || $# == 3 ]] || exit 2
app=$1
version=$2
plist="$app/Contents/Info.plist"
binary="$app/Contents/MacOS/DockAir"
[[ -d "$app" && ! -L "$app" && -f "$plist" && -x "$binary" ]]
[[ -z $(/usr/bin/find "$app" ! -type d ! -type f -print -quit) ]]
field() { [[ $(/usr/bin/plutil -extract "$1" raw "$plist") == "$2" ]]; }
field CFBundleIdentifier io.dockair.desktop
field CFBundleExecutable DockAir
field CFBundleVersion "$version"
field CFBundleShortVersionString "$version"
field LSMinimumSystemVersion 26.0
/usr/bin/lipo "$binary" -verify_arch arm64
/usr/bin/codesign --verify --strict "$app"
if [[ $# == 3 ]]; then
  [[ $3 =~ ^[A-Z0-9]{10}$ ]]
  /usr/bin/codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$3\"" "$app"
  /usr/bin/xcrun stapler validate "$app"
  /usr/sbin/spctl --assess --type execute "$app"
fi
