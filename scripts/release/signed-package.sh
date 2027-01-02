#!/bin/bash
# Opt-in release signing for an ephemeral macOS runner. Never enable shell tracing.
set -euo pipefail
umask 077
usage() { echo 'Usage: signed-package.sh VERSION OUTPUT_DIR' >&2; }
die() { printf 'signed-package.sh: %s\n' "$*" >&2; exit 1; }
[ "$#" -eq 2 ] || { usage; exit 2; }
version=$1
output_dir=$2
case "$version" in ''|*[!0-9.]*|.*|*.|*..*) die 'version must contain numeric components separated by dots' ;; esac
[ -d "$output_dir" ] || die 'output directory does not exist'
output_dir=$(cd "$output_dir" && pwd -P)
for name in APPLE_CERTIFICATES_P12_BASE64 APPLE_CERTIFICATES_PASSWORD APPLE_APPLICATION_IDENTITY APPLE_INSTALLER_IDENTITY APPLE_ID APPLE_TEAM_ID APPLE_APP_PASSWORD; do
  [ -n "${!name:-}" ] || die "missing required environment variable: $name"
done
[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die 'invalid developer team'
[[ "$APPLE_APPLICATION_IDENTITY" == "Developer ID Application: "*" ($APPLE_TEAM_ID)" ]] || die 'expected a matching Developer ID Application identity'
[[ "$APPLE_INSTALLER_IDENTITY" == "Developer ID Installer: "*" ($APPLE_TEAM_ID)" ]] || die 'expected a matching Developer ID Installer identity'
script_dir=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$script_dir/../.." && pwd -P)
cli="$repo/bin/dockair"
supervisor="$repo/bin/dockair-pod/PodSupervisor"
[ -x "$cli" ] && [ -x "$supervisor" ] || die 'build bin/dockair and the dockair-pod bundle first'
stage=$(mktemp -d "${TMPDIR:-/tmp}/dockair-sign.XXXXXXXX") || die 'could not create temporary directory'
keychain="$stage/signing.keychain-db"
cleanup() {
  /usr/bin/security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# No keychain search list changes: every operation is scoped to this keychain.
keychain_password=$(/usr/bin/openssl rand -hex 32)
/usr/bin/python3 - "$stage/certificates.p12" <<'PY'
import base64, os, pathlib, sys
pathlib.Path(sys.argv[1]).write_bytes(base64.b64decode(os.environ['APPLE_CERTIFICATES_P12_BASE64'], validate=True))
PY
unset APPLE_CERTIFICATES_P12_BASE64
/usr/bin/security create-keychain -p "$keychain_password" "$keychain"
/usr/bin/security unlock-keychain -p "$keychain_password" "$keychain"
/usr/bin/security import "$stage/certificates.p12" -k "$keychain" -P "$APPLE_CERTIFICATES_PASSWORD" -T /usr/bin/codesign -T /usr/bin/productbuild -T /usr/bin/productsign
unset APPLE_CERTIFICATES_PASSWORD
rm -f "$stage/certificates.p12"
/usr/bin/security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
# Keep the existing, validated virtualization entitlement instead of replacing it.
/usr/bin/codesign --verify --strict "$supervisor"
/usr/bin/codesign -d --entitlements - --xml "$supervisor" > "$stage/entitlements.plist" 2>/dev/null
/usr/bin/python3 - "$stage/entitlements.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    entitlements = plistlib.load(f)
if entitlements != {'com.apple.security.virtualization': True}:
    raise SystemExit('Unexpected PodSupervisor entitlements')
PY
/usr/bin/codesign --force --sign "$APPLE_APPLICATION_IDENTITY" --keychain "$keychain" --options runtime --timestamp "$cli"
/usr/bin/codesign --force --sign "$APPLE_APPLICATION_IDENTITY" --keychain "$keychain" --options runtime --timestamp --entitlements "$stage/entitlements.plist" "$supervisor"
for binary in "$cli" "$supervisor"; do
  /usr/bin/codesign --verify --strict -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\"" "$binary"
done
# Keep the package checksum manifest in sync with the newly signed supervisor.
/usr/bin/python3 -IB - "$repo" <<'PY'
import pathlib, sys
repo = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(repo / 'runtime/pod'))
from packaged_assets import FILES, MANIFEST, digest, verify_bundle
bundle = repo / 'bin/dockair-pod'
(bundle / MANIFEST).write_text(''.join(f'{digest(bundle / name)}  {name}\n' for name in FILES), encoding='ascii')
verify_bundle(bundle)
PY
# notarytool can exit successfully for a completed but rejected submission;
# inspect its machine-readable status before allowing publication.
notarize() {
  /usr/bin/xcrun notarytool submit "$1" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait --output-format json > "$stage/notary-result.json"
  /usr/bin/python3 - "$stage/notary-result.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    result = json.load(f)
if result.get('status') != 'Accepted':
    raise SystemExit('Notarization failed: ' + str(result.get('status', 'unknown')))
PY
}
# Standalone Mach-O files cannot be stapled; Apple retains their notarization tickets.
for binary in "$cli" "$supervisor"; do
  archive="$stage/$(basename "$binary").zip"
  /usr/bin/ditto -c -k --keepParent "$binary" "$archive"
  notarize "$archive"
done
app="$stage/DockAir.app"
DOCKAIR_SIGNING_KEYCHAIN="$keychain" /bin/bash "$script_dir/build-desktop-app.sh" "$repo/bin/dockair-desktop" "$version" "$app" --developer-id
/usr/bin/ditto -c -k --keepParent "$app" "$stage/Desktop.zip"
notarize "$stage/Desktop.zip"
/usr/bin/xcrun stapler staple "$app"
package="$stage/DockAir-$version-macos-arm64.pkg"
"$script_dir/build-pkg.sh" --binary "$cli" --app "$app" --pod "$repo/bin/dockair-pod" --version "$version" --output "$package" --sign "$APPLE_INSTALLER_IDENTITY" --keychain "$keychain"
notarize "$package"
/usr/bin/xcrun stapler staple "$package"
/usr/bin/xcrun stapler validate "$package"
/usr/sbin/pkgutil --check-signature "$package" > "$stage/installer-signature"
/usr/bin/grep -Fq "1. $APPLE_INSTALLER_IDENTITY" "$stage/installer-signature" || die 'unexpected installer signing identity'
/usr/sbin/spctl --assess --type install --verbose "$package"
mv -f "$package" "$output_dir/DockAir-$version-macos-arm64.pkg"
printf 'Created notarized package: %s\n' "$output_dir/DockAir-$version-macos-arm64.pkg"
