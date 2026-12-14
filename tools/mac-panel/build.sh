#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "$source_dir/../.." && pwd)
output_dir="$repo_dir/build/mac-panel"
mkdir -p "$output_dir"
module_cache=$(mktemp -d "$source_dir/.module-cache.XXXXXXXX")
trap 'rm -rf "$module_cache"' EXIT
swiftc -O -target arm64-apple-macos13 -framework Virtualization -framework AVFoundation -module-cache-path "$module_cache" \
    "$source_dir/GuestVM.swift" "$source_dir/MapPicker.swift" "$source_dir/MotionSensors.swift" \
    "$source_dir/CameraLink.swift" "$source_dir/main.swift" -o "$output_dir/mac-panel"

# The same binary as an application bundle, so that macOS gives it a name, a Dock icon
# and an identity that accessibility tools can address: open build/mac-panel/Carryseed.app
app="$output_dir/Carryseed.app/Contents"
mkdir -p "$app/MacOS"
cp "$output_dir/mac-panel" "$app/MacOS/mac-panel"
cp "$source_dir/Info.plist" "$app/Info.plist"
# The icon, from icon.svg.
icon="$app/Resources/Carryseed.icns"
if [ ! -s "$icon" ] || [ "$source_dir/icon.svg" -nt "$icon" ] || [ "$source_dir/render-icon.swift" -nt "$icon" ]; then
    iconset="$module_cache/Carryseed.iconset"
    mkdir -p "$iconset" "$app/Resources"
    swift -module-cache-path "$module_cache" "$source_dir/render-icon.swift" "$source_dir/icon.svg" "$iconset"
    iconutil -c icns -o "$icon" "$iconset"
fi

vm="$repo_dir/build/vm"
resources="$app/Resources/vm"
rm -rf "$resources"
if [ -f "$vm/Image" ] && [ -f "$vm/rootfs.img" ]; then
    mkdir -p "$resources"
    cp "$vm/Image" "$vm/rootfs.img" "$resources/"
    version=$(cat "$vm/kernel-version.txt")
    fragment="$vm/kernel.fragment"
    [ -f "$fragment" ] || fragment="$repo_dir/vm/kernel.config"
    cp "$fragment" "$resources/kernel.fragment"
    if [ -f "$vm/kernel.config" ]; then cp "$vm/kernel.config" "$resources/"; fi
    if [ -f "$vm/COPYING.linux" ]; then
        cp "$vm/COPYING.linux" "$resources/"
    elif [ -f "$vm/src/linux-$version.tar.xz" ]; then
        tar -xOf "$vm/src/linux-$version.tar.xz" "linux-$version/LICENSES/preferred/GPL-2.0" > "$resources/COPYING.linux"
    fi
    cat > "$resources/SOURCES.txt" <<SOURCES
Linux $version (GPL-2.0-only), unmodified source:
https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$version.tar.xz
See kernel.config for the full configuration and kernel.fragment for the overrides.
Build instructions and scripts: docs/vm.md and vm/build-kernel.sh in Carryseed.
SOURCES
else
    echo "Missing build/vm/Image or rootfs.img. Building for external service only." >&2
fi
"$source_dir/bundle-gpu.sh"
codesign -f -s - --entitlements "$source_dir/Carryseed.entitlements" "$output_dir/Carryseed.app"
