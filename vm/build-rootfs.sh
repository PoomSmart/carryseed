#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
require_helper() {
    local dir="${3:-guest-$1}"
    if [[ ! -s build/$dir/$2 ]]; then
        echo "Missing build/$dir/$2. Run scripts/build-$1.sh first." >&2
        exit 1
    fi
}
require_helper dns idroid-dns
require_helper audio iDroidAudio.driver/iDroidAudio
require_helper audio iDroidAudio.driver/Info.plist
require_helper installer idroid-installd
require_helper installer idroid-pkgclient
require_helper installer libroot.dylib
require_helper camera ISP.mediacapture camera
require_helper gpu reims-graphics.bundle/reims-graphics gpu/bundle
# The Metal driver for iOS (scripts/build-gpu.sh bundle) and its projects' licenses.
mkdir -p build/vm
rm -rf build/vm/gpu
mkdir build/vm/gpu
cp -R build/gpu/bundle/reims-graphics.bundle build/vm/gpu/
for p in reims-vgpu metal2vulkan; do
    echo "== $p"; cat "work/src/$p/LICENSE"; echo
done > build/vm/gpu/LICENSES.txt
export DOCKER_DEFAULT_PLATFORM=linux/arm64
docker build -t carryseed-guest .
docker build -t carryseed-vm -f vm/Dockerfile.vm .
container=$(docker create carryseed-vm)
trap 'docker rm -v "$container" >/dev/null' EXIT
# Keep exported owners, symlinks and case-sensitive paths inside Linux.
docker export "$container" | docker run --rm -i \
    -v "$PWD/build/vm:/out" -v "$PWD/build/guest-dns:/dns:ro" \
    -v "$PWD/build/guest-audio:/audio:ro" -v "$PWD/build/guest-installer:/installer:ro" \
    -v "$PWD/build/camera:/camera:ro" -v "$PWD/build/vm/gpu:/gpu:ro" \
    debian:bookworm-slim bash -euc '
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq </dev/null
apt-get install -y --no-install-recommends e2fsprogs </dev/null
mkdir /tree
tar -xpf - --numeric-owner -C /tree
cd /tree
mkdir -p data proc sys dev run tmp var/tmp var/log root
guest=opt/idroid/guest
install -D /camera/ISP.mediacapture "$guest/ISP.mediacapture"
cp -R /gpu "$guest/gpu"
install -D /dns/idroid-dns "$guest/idroid-dns"
install -D /installer/idroid-installd "$guest/idroid-installd"
install -D /installer/idroid-pkgclient "$guest/idroid-pkgclient"
install -D -m 755 /installer/libroot.dylib "$guest/libroot.dylib"
for file in iDroidAudio Info.plist; do
    install -D -m 644 "/audio/iDroidAudio.driver/$file" "$guest/iDroidAudio.driver/$file"
done
chmod 755 "$guest/iDroidAudio.driver/iDroidAudio"
ln -sfn /run/resolv.conf etc/resolv.conf
size=$(du -sm . | cut -f1)
echo "Guest content: $size MiB"
rm -f /out/rootfs.img.tmp
truncate -s "$((size + 128))M" /out/rootfs.img.tmp
mke2fs -t ext4 -d /tree -L carryseed-root -F /out/rootfs.img.tmp
e2fsck -fy /out/rootfs.img.tmp || test $? = 1
mv /out/rootfs.img.tmp /out/rootfs.img
ls -lh /out/rootfs.img
'
