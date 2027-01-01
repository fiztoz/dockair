#!/bin/bash
# Build a CLI-only or unified installer from existing binaries. No host installation,
# signing credentials, services, or user configuration are modified.
set -eu
umask 022

usage() {
  cat <<'USAGE'
Usage: build-pkg.sh --binary PATH --version VERSION --output PATH [--app PATH --pod PATH] [--sign IDENTITY] [--keychain PATH]

Package an existing arm64 DockAir executable for /usr/local/bin/dockair.
VERSION is a numeric dotted package version (for example, 1.2.3).
--sign uses an installed Developer ID Installer identity to sign the package.
--keychain selects the keychain containing that identity.
The binary must be signed separately before packaging when distributing it.
--app and --pod add Desktop and the optional LinuxPod component. No services are started.
USAGE
}
die() { printf 'build-pkg.sh: %s\n' "$*" >&2; exit 1; }
binary= version= output= identity= keychain= app= pod=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --binary|--version|--output|--sign|--keychain|--app|--pod)
      option=$1
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$option requires a value"
      case "$option" in
        --binary) binary=$2 ;;
        --version) version=$2 ;;
        --output) output=$2 ;;
        --sign) identity=$2 ;;
        --keychain) keychain=$2 ;;
        --app) app=$2 ;;
        --pod) pod=$2 ;;
      esac
      shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -z "$keychain" ] || [ -n "$identity" ] || die '--keychain requires --sign'
[ -n "$binary" ] && [ -n "$version" ] && [ -n "$output" ] || die 'expected --binary, --version, and --output (see --help)'
case "$version" in *[!0-9.]*|.*|*.|*..*|'') die 'version must contain numeric components separated by dots' ;; esac
[ -f "$binary" ] && [ -s "$binary" ] && [ -x "$binary" ] || die 'binary must be a nonempty executable file'
/usr/bin/lipo "$binary" -verify_arch arm64 >/dev/null 2>&1 || die 'binary must be a Mach-O executable containing arm64'
/usr/bin/file -b "$binary" | /usr/bin/grep -q 'executable' || die 'binary must be an executable Mach-O file'
case "$output" in -*) die 'output path must not begin with a dash' ;; esac
[[ ! -e "$output" && ! -L "$output" ]] || die 'output already exists'
output_dir=$(dirname "$output")
[ -d "$output_dir" ] || die 'output directory does not exist'
output_dir=$(cd "$output_dir" && pwd -P)
output="$output_dir/$(basename "$output")"
stage=$(mktemp -d "${TMPDIR:-/tmp}/dockair-pkg.XXXXXXXX") || die 'could not create staging directory'
trap 'rm -rf "$stage"' EXIT HUP INT TERM
script_dir=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$stage/root/usr/local/bin" "$stage/root/usr/local/share/doc/dockair/licenses"
stage_preinstall() {
  local component=$1 dir=$2
  mkdir "$dir"
  /usr/bin/sed "s/^component=main$/component=$component/" "$script_dir/preinstall" > "$dir/preinstall"
  /usr/bin/grep -qx "component=$component" "$dir/preinstall" || die 'invalid preinstall component'
  chmod 755 "$dir/preinstall"
}
main=(--root "$stage/root" --identifier io.github.fiztoz.dockair --version "$version" --install-location / --scripts "$stage/main-scripts")
components=(--package "$stage/component.pkg")
notices=("$stage/root/usr/local/share/doc/dockair/licenses")
if [[ -n "$app" || -n "$pod" ]]; then
  [[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/DockAir" ]] || die 'invalid desktop app'
  mkdir "$stage/root/Applications"
  desktop="$stage/root/Applications/DockAir.app"
  /usr/bin/ditto "$app" "$desktop"
  [[ -z $(/usr/bin/find "$desktop" ! -type d ! -type f -print -quit) ]] || die 'unexpected desktop link or special file'
  # Do not ship private build-directory modes to root-owned system paths.
  /usr/bin/find "$desktop" -type d -exec chmod 755 {} +
  /usr/bin/find "$desktop" -type f -exec chmod 644 {} +
  chmod 755 "$desktop/Contents/MacOS/DockAir"
  /bin/bash "$script_dir/verify-desktop.sh" "$desktop" "$version" || die 'desktop validation failed'
  [[ -d "$pod" && ! -L "$pod" ]] || die 'unified desktop installer requires --pod'
  if [[ -n "$identity" ]]; then
    [[ ${APPLE_TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || die 'missing desktop team'
    /bin/bash "$script_dir/verify-desktop.sh" "$desktop" "$version" "$APPLE_TEAM_ID"
  fi
  stage_preinstall main "$stage/main-scripts"
  stage_preinstall helpers "$stage/pod-scripts"
  /usr/bin/pkgbuild --analyze --root "$stage/root" "$stage/bundles.plist"
  /usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$stage/bundles.plist"
  /usr/bin/plutil -replace 0.BundleIsVersionChecked -bool YES "$stage/bundles.plist"
  /usr/bin/plutil -replace 0.BundleOverwriteAction -string upgrade "$stage/bundles.plist"
  main+=(--component-plist "$stage/bundles.plist")
  helpers="$stage/helpers/usr/local/libexec/dockair-pod"
  mkdir -p "$helpers"
  /usr/bin/ditto "$pod" "$helpers"
  /usr/bin/python3 -IB - "$script_dir/../../runtime/pod/packaged_assets.py" "$helpers" <<'PY'
from pathlib import Path
import runpy, sys
assets = runpy.run_path(sys.argv[1])
root = Path(sys.argv[2])
assets['verify_bundle'](root)
root.chmod(0o755)
for file in root.iterdir():
    file.chmod(0o755 if file.name in assets['EXECUTABLES'] else 0o644)
PY
  /usr/bin/pkgbuild --root "$stage/helpers" --identifier io.github.fiztoz.dockair.pod --version "$version" --install-location / --scripts "$stage/pod-scripts" "$stage/helpers.pkg"
  components+=(--package "$stage/helpers.pkg")
  notices+=(--with-pod)
else
  stage_preinstall cli "$stage/main-scripts"
fi
/usr/bin/python3 "$script_dir/collect-notices.py" "${notices[@]}"
/usr/bin/find "$stage/root/usr/local/share/doc/dockair/licenses" -type d -exec chmod 755 {} +
/usr/bin/find "$stage/root/usr/local/share/doc/dockair/licenses" -type f -exec chmod 644 {} +
/usr/bin/install -m 755 "$binary" "$stage/root/usr/local/bin/dockair"
/usr/bin/pkgbuild "${main[@]}" "$stage/component.pkg"
cat > "$stage/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>os</key><array><string>26.0</string></array>
<key>arch</key><array><string>arm64</string></array>
</dict></plist>
PLIST
/usr/bin/productbuild --synthesize --product "$stage/requirements.plist" "${components[@]}" --identifier io.github.fiztoz.dockair --version "$version" "$stage/distribution.xml"
# Give Installer a readable name while retaining the generated requirements.
/usr/bin/sed -i '' 's|<installer-gui-script minSpecVersion="2">|<installer-gui-script minSpecVersion="2"><title>DockAir</title>|' "$stage/distribution.xml"
if [[ -n "$app" ]]; then
  /usr/bin/python3 -IB - "$stage/distribution.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
xml = ET.parse(sys.argv[1])
xml.find('options').set('customize', 'always')
main = xml.find("choice[@id='io.github.fiztoz.dockair']")
main.attrib.update(visible='true', title='DockAir Desktop and CLI', enabled='false', selected='true')
pod = xml.find("choice[@id='io.github.fiztoz.dockair.pod']")
pod.attrib.update(visible='true', title='Optional LinuxPod helpers', start_selected='false')
xml.write(sys.argv[1], encoding='utf-8', xml_declaration=True)
PY
fi
set -- --distribution "$stage/distribution.xml" --package-path "$stage"
if [ -n "$identity" ]; then set -- "$@" --sign "$identity"; fi
if [ -n "$keychain" ]; then set -- "$@" --keychain "$keychain"; fi
# Build outside the output path so failures cannot leave a partial package.
/usr/bin/productbuild "$@" "$stage/dockair.pkg"
mv -n "$stage/dockair.pkg" "$output"
[[ ! -e "$stage/dockair.pkg" ]] || die 'output already exists'
printf 'Created %s\n' "$output"
