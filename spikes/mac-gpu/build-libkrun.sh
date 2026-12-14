#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# libkrun (Apache-2.0) with our patch (libkrun/*.patch: krun_set_ram_fd), and krun-vm, for the
# Mac GPU spike on libkrun (docs/mac-gpu.md). Needs Rust with the aarch64-unknown-linux-musl
# target, Homebrew's llvm (libclang for bindgen), lld and xz.
#   spikes/mac-gpu/build-libkrun.sh   -> work/src/libkrun/target/release/libkrun.dylib, build/krun-vm
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
src="$repo/work/src/libkrun"
base=3b6974bc  # stable-1.19.x, 2026-12-14
if [ ! -d "$src/.git" ]; then
    git clone -q https://github.com/containers/libkrun.git "$src"
fi
cd "$src"
if ! git rev-parse -q --verify refs/heads/idroid >/dev/null; then
    git checkout -q -b idroid "$base"
    git am -q "$here"/libkrun/*.patch
fi
git checkout -q idroid
# The Makefile makes the Linux sysroot that the guest's init blob builds against; cargo is run
# here directly, as /usr/bin/make drops DYLD_* (bindgen's build scripts load libclang by rpath).
printf 'print-cc:\n\t@echo $(CC_LINUX)\n' > .print-cc.mk
make -s linux-sysroot/.sysroot_ready
CC_LINUX=$(make -s -f Makefile -f .print-cc.mk print-cc)
rm -f .print-cc.mk
llvm=$(brew --prefix llvm)/lib
CC_LINUX="$CC_LINUX" LIBCLANG_PATH="$llvm" DYLD_FALLBACK_LIBRARY_PATH="$llvm" \
    cargo build --release --features blk --features net
mkdir -p "$repo/build"
xcrun clang -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-non-prototype \
    -Wl,-headerpad_max_install_names "$here/krun-vm.c" -o "$repo/build/krun-vm"
codesign -f -s - --entitlements "$repo/tools/mac-panel/hypervisor.entitlements" "$repo/build/krun-vm"
# The guest's network: gvproxy (gvisor-tap-vsock, Apache-2.0), which krun-vm starts with
# CARRYSEED_GVPROXY=PATH.
net="$repo/work/src/gvisor-tap-vsock"
[ -d "$net/.git" ] || git clone -q --depth 1 https://github.com/containers/gvisor-tap-vsock.git "$net"
(cd "$net" && go build -o "$repo/build/gvproxy" ./cmd/gvproxy)
echo "$src/target/release/libkrun.dylib $repo/build/krun-vm $repo/build/gvproxy"
