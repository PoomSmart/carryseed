#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# QEMU+HVF spike: Carryseed's VM kernel and root, the built-in VM's data disk as a snapshot (its
# writes are thrown away). The guest has two NUMA nodes: node 0, 6 GiB of ordinary RAM, and
# node 1, 3 GiB backed by gpu.bin (shared with this Mac), from guest-physical 0x1C0000000. The
# kernel reserves the GPU's two 1 GiB huge pages (region, surfaces) on node 1. Backing all of the guest's RAM with a file
# stalls it for seconds at a time as macOS writes the file back; one node keeps that small.
R="${CARRYSEED_VM:-$(cd "$(dirname "$0")/../.." && pwd)/build/vm}"
DATA="$HOME/Library/Application Support/Carryseed/data.img"
exec qemu-system-aarch64 -machine virt,highmem=on -accel hvf -cpu host -smp 8 -m 9216 \
  -object memory-backend-ram,id=m0,size=6144M \
  -object memory-backend-file,id=m1,mem-path=$PWD/gpu.bin,size=3072M,share=on \
  -numa node,nodeid=0,cpus=0-7,memdev=m0 -numa node,nodeid=1,memdev=m1 \
  -kernel $R/Image -append "console=ttyAMA0 root=/dev/vda ro init=/bin/sh hugepagesz=1G hugepages=0:0,1:2" \
  -drive if=none,id=root,file=$R/rootfs.img,format=raw,readonly=on -device virtio-blk-pci,drive=root \
  -drive if=none,id=data,file="$DATA",format=raw,snapshot=on -device virtio-blk-pci,drive=data \
  -virtfs local,path=$PWD/share,mount_tag=share,security_model=none \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:27242-:27042,hostfwd=tcp:127.0.0.1:27243-:27043,hostfwd=tcp:127.0.0.1:28080-:8080,hostfwd=tcp:127.0.0.1:27245-:27045,hostfwd=tcp:127.0.0.1:27246-:27046 \
  -device virtio-net-pci,netdev=n0 \
  -nographic -serial unix:$PWD/serial.sock,server,nowait -monitor none
