#!/bin/bash
# Package a prebuilt DockAir binary for macOS Apple Silicon.
set -eu
umask 022

usage() {
  echo 'Usage: scripts/release/package.sh VERSION BINARY [OUTPUT_DIR] [POD_BUNDLE]' >&2
}
[ "$#" -ge 2 ] && [ "$#" -le 4 ] || { usage; exit 2; }
version=$1
binary=$2
output=${3:-dist}
pod=${4:-}
case "$version" in ''|*[!A-Za-z0-9._+-]*|.*) echo 'Invalid version' >&2; exit 2 ;; esac
[ -f "$binary" ] && [ -s "$binary" ] && [ -x "$binary" ] || { echo 'Binary must be a nonempty executable file' >&2; exit 1; }
command -v lipo >/dev/null 2>&1 || { echo 'lipo is required to verify the binary architecture' >&2; exit 1; }
lipo "$binary" -verify_arch arm64 || { echo 'Binary must contain macOS arm64 code' >&2; exit 1; }
root=$(cd "$(dirname "$0")/../.." && pwd -P)
mkdir -p "$output"
output=$(cd "$output" && pwd -P)
name="DockAir-${version}-macos-arm64"
stage=$(mktemp -d "${TMPDIR:-/tmp}/dockair-release.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$name/installer/scripts"
cp "$binary" "$stage/$name/dockair"
chmod 755 "$stage/$name/dockair"
cp "$root/install.sh" "$stage/$name/installer/install.sh"
cp "$root/scripts/install-setup.sh" "$stage/$name/installer/scripts/install-setup.sh"
set -- "$stage/$name/licenses"
if [ -n "$pod" ]; then set -- "$@" --with-pod; fi
python3 "$root/scripts/release/collect-notices.py" "$@"
if [ -n "$pod" ]; then
  python3 -IB - "$root/runtime/pod/packaged_assets.py" "$pod" <<'POD'
from pathlib import Path
import runpy
import sys

runpy.run_path(sys.argv[1])["verify_bundle"](Path(sys.argv[2]))
POD
  cp -R "$pod" "$stage/$name/dockair-pod"
fi
cat > "$stage/$name/install.sh" <<'WRAPPER'
#!/bin/bash
# Forward to the standard installer with the bundled binary by default.
set -eu
root=$(cd "$(dirname "$0")" && pwd -P)
for arg in "$@"; do
  case "$arg" in
    --help|-h)
      echo 'Usage: ./install.sh [--prefix PATH] [--with-pod] [--check] [--interactive | --terminal | --non-interactive] [--uninstall]'
      echo 'Installs the included prebuilt binary for the current user. --with-pod requires a bundled pod.'
      echo 'The default prefix is ~/.local. --check reports prerequisites; --uninstall removes installer-owned files.'
      exit 0 ;;
    --binary|--binary=*) echo 'The release installer always uses its bundled binary.' >&2; exit 2 ;;
    --uninstall) exec "$root/installer/install.sh" "$@" ;;
  esac
done
exec "$root/installer/install.sh" --binary "$root/dockair" "$@"
WRAPPER
chmod 755 "$stage/$name/install.sh" "$stage/$name/installer/install.sh"
cat > "$stage/$name/README.txt" <<'README'
DockAir for macOS 26 or newer on Apple Silicon

Run ./install.sh to install the included executable for your user.
Run ./install.sh --check to check prerequisites, or ./install.sh --help
for options. Run ./install.sh --uninstall to remove the installed files.
Use --non-interactive to skip optional setup prompts. If this archive includes
an optional dockair-pod bundle, pass --with-pod to install it. The stock Apple
Container engine remains the default. Apple Container and Docker CLI are
separate prerequisites; see the installer output for setup guidance.
README
archive="$output/$name.tar.gz"
[ ! -e "$archive" ] || { echo "Output already exists: $archive" >&2; exit 1; }
tar -C "$stage" -czf "$archive" "$name"
printf '%s\n' "$archive"
