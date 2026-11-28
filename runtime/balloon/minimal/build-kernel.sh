#!/bin/sh
# Run inside a disposable native arm64 Alpine build container.
# /source contains the kernel.org tarball, /recipe this directory, /output is empty.
set -eu
version=6.18.56
digest=4633bbda2ab95eaf2a7af4041236451d6759c72e6946265531af4b3aacefbf89
archive="/source/linux-$version.tar.xz"
printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
test "$(uname -m)" = aarch64
for page_kib in 4 16; do test ! -e "/output/${page_kib}k"; done
apk add --no-cache build-base bc bison flex perl openssl-dev elfutils-dev linux-headers xz
build_dir=$(mktemp -d)
cd "$build_dir"
tar -xJf "$archive" --strip-components=1
export ARCH=arm64 KBUILD_BUILD_USER=dockair KBUILD_BUILD_HOST=diagnostic
export KBUILD_BUILD_TIMESTAMP='2026-01-01 00:00:00 UTC' KBUILD_BUILD_VERSION=1 LOCALVERSION=-dockair-probe
for page_kib in 4 16; do
    obj="$build_dir/obj-${page_kib}k"
    mkdir "$obj"
    sed "s/CONFIG_ARM64_4K_PAGES=y/CONFIG_ARM64_${page_kib}K_PAGES=y/" /recipe/kernel.config > "$obj/fragment"
    make O="$obj" KCONFIG_ALLCONFIG="$obj/fragment" allnoconfig
    for symbol in "ARM64_${page_kib}K_PAGES" PCI_HOST_GENERIC VIRTIO_BALLOON VIRTIO_CONSOLE VIRTIO_BLK VIRTIO_VSOCKETS MEMCG BINFMT_MISC EXT4_FS RD_GZIP; do
        grep -qx "CONFIG_${symbol}=y" "$obj/.config" || { echo "Missing built-in $symbol" >&2; exit 1; }
    done
    make O="$obj" -j"${BUILD_JOBS:-4}" Image > "$obj/build.log" 2>&1 || { tail -60 "$obj/build.log"; exit 1; }
    dest="/output/${page_kib}k"
    mkdir "$dest"
    cp "$obj/.config" "$dest/resolved.config"
    cp "$obj/arch/arm64/boot/Image" "$dest/Image"
    (cd "$dest" && sha256sum Image resolved.config > SHA256SUMS && cat SHA256SUMS)
done
apk info -v | sort > /output/packages
