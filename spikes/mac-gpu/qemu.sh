#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# QEMU+HVF spike: Carryseed's VM kernel and root, the built-in VM's data disk as a snapshot (its
# writes are thrown away), and the guest's RAM in ram.bin, shared with this Mac.
R="$(cd "$(dirname "$0")/../.." && pwd)/build/vm"
DATA="$HOME/Library/Application Support/Carryseed/data.img"
exec qemu-system-aarch64 -machine virt,highmem=on,memory-backend=ram -accel hvf -cpu host -smp 8 -m 8192 \
  -object memory-backend-file,id=ram,mem-path=$PWD/ram.bin,size=8192M,share=on \
  -kernel $R/Image -append "console=ttyAMA0 root=/dev/vda ro init=/bin/sh hugepagesz=1G hugepages=1" \
  -drive if=none,id=root,file=$R/rootfs.img,format=raw,readonly=on -device virtio-blk-pci,drive=root \
  -drive if=none,id=data,file="$DATA",format=raw,snapshot=on -device virtio-blk-pci,drive=data \
  -virtfs local,path=$PWD/share,mount_tag=share,security_model=none \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:27242-:27042,hostfwd=tcp:127.0.0.1:27243-:27043,hostfwd=tcp:127.0.0.1:28080-:8080,hostfwd=tcp:127.0.0.1:27245-:27045,hostfwd=tcp:127.0.0.1:27246-:27046 -device virtio-net-pci,netdev=n0 \
  -nographic -serial unix:$PWD/serial.sock,server,nowait -monitor none
