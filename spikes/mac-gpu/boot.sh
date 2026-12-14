# SPDX-License-Identifier: GPL-3.0-or-later
# In the QEMU guest (spikes/mac-gpu/qemu.sh), at its /bin/sh: GPUARGS="..." sh /mnt/boot.sh
# Sets up the VM as vm/init does, then boots iOS with $GPUARGS added to ikernel's arguments.
# The 9p share (/mnt) carries the ikernel, the Metal bundle and the tests to use.
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
mount -t tmpfs tmpfs /tmp; mount -t tmpfs tmpfs /run; mount -t tmpfs tmpfs /var/tmp; mount -t tmpfs tmpfs /var/log; mount -t tmpfs tmpfs /root
mkdir -p /dev/shm /dev/pts; mount -t tmpfs tmpfs /dev/shm; mount -t devpts devpts /dev/pts
mount -t ext4 /dev/vdb /data; mount -t 9p -o trans=virtio share /mnt
ip link set lo up; ip link set eth0 up; busybox udhcpc -i eth0 -q -n -s /sbin/carryseed-dhcp >/dev/null 2>&1
cp /mnt/ikernel /tmp/ikernel; chmod 755 /tmp/ikernel; mount --bind /tmp/ikernel /usr/local/bin/ikernel
rm -rf /data/root/System/Library/Extensions/reims-graphics.bundle; cp -R /mnt/reims-graphics.bundle /data/root/System/Library/Extensions/
mkdir -p /data/root/usr/local/bin; cp /mnt/metaltri /mnt/metaldev /data/root/usr/local/bin/
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root PYTHONDONTWRITEBYTECODE=1
export IDROID_DATA=/data IDROID_DEVICE=iPhone14,7 IDROID_PANEL_BIND=0.0.0.0 IDROID_CAMERA_BIND=0.0.0.0
export IDROID_PANEL_PORT=27042 IDROID_WEB_PORT=8080 IDROID_REFRESH=60 IDROID_GPU=0
export IDROID_ARGS="$GPUARGS"
sed "s/^  rm -rf \"\$BUNDLE\"$/  :/" /opt/idroid/docker/entrypoint.sh > /tmp/entrypoint.sh; chmod 755 /tmp/entrypoint.sh; mount --bind /tmp/entrypoint.sh /opt/idroid/docker/entrypoint.sh
/usr/bin/tini -s -g -- /opt/idroid/docker/entrypoint.sh > /tmp/boot.log 2>&1 &
echo booting
