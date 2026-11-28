#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
revision=a15b46097aa4c2325da13c1fb5192b9274aab083
upstream="$repo/.build/checkouts/container"
work="$repo/.build/dockair-balloon"
plugin=container-runtime-dockair

if ! git -C "$upstream" cat-file -e "$revision^{commit}" 2>/dev/null; then
    echo "Resolve DockAir's Swift package dependencies to obtain apple/container 1.7.1." >&2
    exit 1
fi
mkdir -p "$work"
stage=$(mktemp -d "$work/stage.XXXXXXXX")
source="$stage/source"
mkdir "$source"
git -C "$upstream" archive "$revision" | tar -x -C "$source"
patch -d "$source" -p1 -F 0 < "$here/container-1.7.1.patch"
cp "$here/DockAirBalloon.swift" "$here/IdleBalloonPolicy.swift" "$here/DockAirBalloonProbe.swift" \
    "$source/Sources/Services/RuntimeLinux/Server/"
cp "$here/Benchmark.swift" "$source/Sources/Plugins/RuntimeLinux/"

export RELEASE_VERSION=1.7.1-dockair
export GIT_COMMIT="$revision"
export CLANG_MODULE_CACHE_PATH="$work/modules"
export SWIFTPM_MODULECACHE_OVERRIDE="$work/modules"
options=(--package-path "$source" --scratch-path "$work/swiftpm" --cache-path "$work/cache"
         --disable-automatic-resolution --configuration debug)
swift build "${options[@]}" --jobs 4 --product container-runtime-linux
binary=$(swift build "${options[@]}" --show-bin-path)
bundle="$stage/$plugin"
mkdir -p "$bundle/bin"
install -m 755 "$binary/container-runtime-linux" "$bundle/bin/$plugin"
cp "$source/Sources/Plugins/RuntimeLinux/config.toml" "$source/LICENSE" "$source/NOTICE.md" "$bundle/"
codesign --force --sign - --timestamp=none --identifier org.dockair.container-runtime-dockair \
    --entitlements "$source/signing/container-runtime-linux.entitlements" "$bundle/bin/$plugin"
codesign --verify --strict "$bundle/bin/$plugin"
"$bundle/bin/$plugin" --version
echo "$bundle"
