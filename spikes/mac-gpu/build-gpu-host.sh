#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gpu-host for the Mac (the GPU mode): reims-vgpu's own dist (cargo xtask dist, with
# gpu/patches/reims-vgpu applied by scripts/gpu-sources.sh), and gpu-host over it with the Mac's
# display out (gpu/host/display_out_mac.mm), into reims-vgpu's target/dist-vulkan/bin, where
# tools/mac-panel/bundle-gpu.sh takes it from.
set -eu
repo=$(cd "$(dirname "$0")/../.." && pwd)
R="$repo/work/src/reims-vgpu"
D="$R/target/dist-vulkan"
(cd "$R" && cargo xtask dist)
mkdir -p "$repo/build"
flags="-arch arm64 -std=c++17 -O2 -g -Wall -Wextra -Werror -Wno-unused-parameter"
xcrun clang++ $flags -fobjc-arc -I "$D/include" -c "$repo/gpu/host/display_out_mac.mm" \
    -o "$repo/build/display_out_mac.o"
xcrun clang++ $flags -I "$D/include" -I "$R/crates/reims-vgpu-c/include" \
    -I "$R/crates/reims-vgpu-graphics/include" -I "$R/guest/kext/src" -I "$repo/kernel" \
    "$repo/gpu/host/gpu-host.cpp" "$repo/build/display_out_mac.o" -L "$D/lib" -lreims_vgpu \
    -framework QuartzCore -framework Foundation -framework CoreGraphics \
    -Wl,-rpath,@executable_path/../lib -o "$D/bin/gpu-host"
echo "$D/bin/gpu-host"
