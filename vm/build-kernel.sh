#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
LINUX_VERSION=${LINUX_VERSION:-6.12.121}
mkdir -p build/vm/src
docker run --rm -i --platform linux/arm64 -v "$PWD/build/vm:/out" -v "$PWD/vm:/vm:ro" \
    -e LINUX_VERSION="$LINUX_VERSION" -e LINUX_SHA256="${LINUX_SHA256:-}" debian:bookworm bash -seu <<'BUILD'
export DEBIAN_FRONTEND=noninteractive ARCH=arm64
apt-get update -qq </dev/null
apt-get install -y --no-install-recommends build-essential bc flex bison libssl-dev libelf-dev curl ca-certificates xz-utils </dev/null
[[ $LINUX_VERSION =~ ^6\.12\.[0-9]+$ ]] || { echo "Expected LINUX_VERSION=6.12.x" >&2; exit 1; }
archive=linux-$LINUX_VERSION.tar.xz
cd /out/src
if [[ ! -s $archive ]]; then
    curl -fL --retry 3 "https://cdn.kernel.org/pub/linux/kernel/v6.x/$archive" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
if [[ $LINUX_VERSION == 6.12.121 ]]; then
    LINUX_SHA256=7b2d2012e6ec4014dd5c4762100e110bc48ee03852ca687afde8a21e85d62608
fi
sha256sum "$archive"
if [[ -n $LINUX_SHA256 ]]; then
    echo "$LINUX_SHA256  $archive" | sha256sum -c -
else
    echo "No pinned digest for $archive. Set LINUX_SHA256 to verify it." >&2
fi
# Build on a Linux filesystem (case-sensitive, no host bind-mount overhead).
tar -xf "$archive" -C /tmp
cd "/tmp/linux-$LINUX_VERSION"
make defconfig
# Prevent disabling modules from promoting every modular driver to built-in.
sed -Ei 's/^(CONFIG_.*)=m$/# \1 is not set/; s/^(CONFIG_ARCH_[A-Z0-9_]+)=y$/# \1 is not set/' .config
scripts/kconfig/merge_config.sh -m .config /vm/kernel.config
make olddefconfig
while read -r option; do
    grep -Fxq "$option" .config || { echo "Missing kernel option $option" >&2; exit 1; }
done < <(grep '^CONFIG_.*=y$' /vm/kernel.config; echo CONFIG_ARM64_VA_BITS=48; echo '# CONFIG_MODULES is not set'; echo '# CONFIG_STRICT_DEVMEM is not set')
make -j"$(nproc)" Image
cp --sparse=never arch/arm64/boot/Image /out/Image
cp --sparse=never .config /out/kernel.config
cp --sparse=never /vm/kernel.config /out/kernel.fragment
cp --sparse=never LICENSES/preferred/GPL-2.0 /out/COPYING.linux
echo "$LINUX_VERSION" > /out/kernel-version.txt
ls -lh /out/Image
BUILD
