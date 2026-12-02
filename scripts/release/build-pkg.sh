#!/bin/bash
# Build a macOS CLI installer from an existing binary. No host installation,
# signing credentials, services, or user configuration are modified.
set -eu
umask 022

usage() {
  cat <<'USAGE'
Usage: build-pkg.sh --binary PATH --version VERSION --output PATH [--sign IDENTITY] [--keychain PATH]

Package an existing arm64 DockAir executable for /usr/local/bin/dockair.
VERSION is a numeric dotted package version (for example, 1.2.3).
--sign uses an installed Developer ID Installer identity to sign the package.
--keychain selects the keychain containing that identity.
The binary must be signed separately before packaging when distributing it.
This package does not configure DockAir, start services, or include dockair-pod.
USAGE
}
die() { printf 'build-pkg.sh: %s\n' "$*" >&2; exit 1; }
binary= version= output= identity= keychain=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --binary|--version|--output|--sign|--keychain)
      option=$1
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$option requires a value"
      case "$option" in
        --binary) binary=$2 ;;
        --version) version=$2 ;;
        --output) output=$2 ;;
        --sign) identity=$2 ;;
        --keychain) keychain=$2 ;;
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
[ ! -d "$output" ] || die 'output is a directory'
output_dir=$(dirname "$output")
[ -d "$output_dir" ] || die 'output directory does not exist'
output_dir=$(cd "$output_dir" && pwd -P)
output="$output_dir/$(basename "$output")"
stage=$(mktemp -d "${TMPDIR:-/tmp}/dockair-pkg.XXXXXXXX") || die 'could not create staging directory'
trap 'rm -rf "$stage"' EXIT HUP INT TERM
script_dir=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$stage/root/usr/local/bin" "$stage/root/usr/local/share/doc/dockair/licenses"
/usr/bin/python3 "$script_dir/collect-notices.py" "$stage/root/usr/local/share/doc/dockair/licenses"
cp "$binary" "$stage/root/usr/local/bin/dockair"
chmod 755 "$stage/root/usr/local/bin/dockair"
/usr/bin/pkgbuild --root "$stage/root" --identifier io.github.fiztoz.dockair --version "$version" --install-location / "$stage/component.pkg"
cat > "$stage/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>os</key><array><string>26.0</string></array>
<key>arch</key><array><string>arm64</string></array>
</dict></plist>
PLIST
/usr/bin/productbuild --synthesize --product "$stage/requirements.plist" --package "$stage/component.pkg" --identifier io.github.fiztoz.dockair --version "$version" "$stage/distribution.xml"
# Give Installer a readable name while retaining the generated requirements.
/usr/bin/sed -i '' 's|<installer-gui-script minSpecVersion="2">|<installer-gui-script minSpecVersion="2"><title>DockAir</title>|' "$stage/distribution.xml"
set -- --distribution "$stage/distribution.xml" --package-path "$stage"
if [ -n "$identity" ]; then set -- "$@" --sign "$identity"; fi
if [ -n "$keychain" ]; then set -- "$@" --keychain "$keychain"; fi
# Build outside the output path so failures cannot leave a partial package.
/usr/bin/productbuild "$@" "$stage/dockair.pkg"
mv -f "$stage/dockair.pkg" "$output"
printf 'Created %s\n' "$output"
