#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

DATA="${IDROID_DATA:-/data}"
DEVICE="${IDROID_DEVICE:-iPhone14,7}"
FW_DIR="$DATA/firmware"
ROOT_DIR="$DATA/root"
PANEL_PORT="${IDROID_PANEL_PORT:-27042}"
WEB_PORT="${IDROID_WEB_PORT:-8080}"
REFRESH="${IDROID_REFRESH:-60}"

export IDROID_SETUP_STATUS="${IDROID_SETUP_STATUS:-$DATA/setup.json}"
mkdir -p "$FW_DIR"

setup_stage() {
  python3 /opt/idroid/docker/setup_status.py "$1" "$DEVICE" "$FIRST_RUN"
}

FIRST_RUN=false

if [ ! -f "$ROOT_DIR/.system-volume" ] || [ ! -f "$ROOT_DIR/private/var/.data-volume" ]; then
  FIRST_RUN=true
  setup_stage download
else
  setup_stage boot
fi

if [ "$WEB_PORT" != "0" ]; then
  python3 /opt/idroid/docker/web-panel.py \
    --battery-socket "$DATA/battery.sock" --battery-state "$DATA/battery.json" \
    --panel-host 127.0.0.1 \
    --panel-port "$PANEL_PORT" \
    --listen-host 0.0.0.0 \
    --listen-port "$WEB_PORT" &
fi

if [ "$FIRST_RUN" = true ]; then
  echo "[idroid] rootfs not initialized in $ROOT_DIR (device=$DEVICE)"
  LOCAL_IPSW="$(find "$FW_DIR" -maxdepth 1 -name '*.ipsw' | head -n 1 || true)"
  KEEP_FLAG=()
  if [ "${IDROID_KEEP_FIRMWARE:-0}" = "1" ]; then
    KEEP_FLAG=(-keep)
  fi
  if [ -n "$LOCAL_IPSW" ]; then
    echo "[idroid] installing from local IPSW: $LOCAL_IPSW"
    setup_stage prepare
    fwprep install -local-ipsw -firmware "$FW_DIR" -root "$ROOT_DIR" -ikernel /usr/local/bin/ikernel -device "$DEVICE" "${KEEP_FLAG[@]}" < "$LOCAL_IPSW"
  else
    python3 /opt/idroid/docker/fetch-firmware.py --device "$DEVICE" --out "$FW_DIR"
    echo "[idroid] preparing iOS rootfs with fwprep install..."
    setup_stage prepare
    fwprep install -firmware "$FW_DIR" -root "$ROOT_DIR" -ikernel /usr/local/bin/ikernel -device "$DEVICE" "${KEEP_FLAG[@]}"
  fi
fi

# Refresh existing iOS cryptexes too. Already applied code patches are skipped.
CACHE_DIR="$ROOT_DIR/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld"
if [ -f "$CACHE_DIR/dyld_shared_cache_arm64e" ]; then
  fwprep cache -patch-only "$CACHE_DIR"
fi

# The IOKit registry of this fwprep: made again when an older one made it (new services,
# such as the motion coprocessor's compass), before the camera's services join it.
fwprep registry -root "$ROOT_DIR" || echo "fwprep registry failed; booting with the registry as it is" >&2

# Docker has no GPU host, so WebKit needs bitmap backing stores to draw pages.
fwprep drawing -root "$ROOT_DIR" -accelerated=false

# Install optional guest components if mounted under /opt/idroid/guest
if [ -f /opt/idroid/guest/idroid-dns ]; then
  mkdir -p "$ROOT_DIR/usr/libexec"
  cp -f /opt/idroid/guest/idroid-dns "$ROOT_DIR/usr/libexec/idroid-dns"
  chmod 755 "$ROOT_DIR/usr/libexec/idroid-dns"
fi

if [ -f /opt/idroid/guest/idroid-installd ]; then
  mkdir -p "$ROOT_DIR/usr/libexec"
  cp -f /opt/idroid/guest/idroid-installd "$ROOT_DIR/usr/libexec/idroid-installd"
  chmod 755 "$ROOT_DIR/usr/libexec/idroid-installd"
fi

if [ -f /opt/idroid/guest/iDroidAudio.driver/iDroidAudio ] && [ -f /opt/idroid/guest/iDroidAudio.driver/Info.plist ]; then
  HAL_DIR="$ROOT_DIR/Library/Audio/Plug-Ins/HAL/iDroidAudio.driver"
  mkdir -p "$HAL_DIR"
  cp -f /opt/idroid/guest/iDroidAudio.driver/iDroidAudio "$HAL_DIR/iDroidAudio"
  cp -f /opt/idroid/guest/iDroidAudio.driver/Info.plist "$HAL_DIR/Info.plist"
  chmod 755 "$HAL_DIR/iDroidAudio"
  chmod 644 "$HAL_DIR/Info.plist"
fi

PROVIDER=/opt/idroid/guest/ISP.mediacapture
if [ -f "$PROVIDER" ]; then
  cat > "$DATA/camera-capabilities.json" <<'JSON'
{
  "Back Camera": {"Width": 1280, "Height": 720, "PixelSize": 1.4, "FocalLength": 5.1, "LensFNumber": 1.6,
                  "HasAutoFocus": false},
  "Front Camera": {"Width": 1280, "Height": 720, "PixelSize": 1.0, "FocalLength": 2.7, "LensFNumber": 1.9,
                   "HasAutoFocus": false}
}
JSON
  fwprep camera "$ROOT_DIR" "$PROVIDER" "$DATA/camera-capabilities.json"
  python3 -I /opt/idroid/docker/camera-relay.py "$DATA/camera.sock" 27046 &
fi

# A Metal device on the CPU, where build/gpu-linux is mounted (scripts/build-gpu-linux.sh): the
# GPU host on lavapipe, and the Metal driver in the root. It is slow to draw with, so only the
# programs that cannot work without Metal get it (ikernel --gpu-only); everything else draws on
# Core Animation's CPU renderer as before. cameracaptured builds no picture without one.
# IDROID_GPU=0 boots with none.
GPU_DIR=/opt/idroid/guest/gpu
GPU_SOCKET=/run/idroid-gpu.sock
GPU_ARGS=()
BUNDLE="$ROOT_DIR/System/Library/Extensions/reims-graphics.bundle"
if [ -n "${IDROID_GPU_HOST:-}" ] && [ -d "$GPU_DIR/reims-graphics.bundle" ]; then
  # The Mac's GPU (the app's QEMU mode, vm/init): gpu-host runs on the Mac and the region lives
  # in this VM's RAM (docs/mac-gpu.md). A real GPU draws fast enough for every program, so all
  # get the device, with Core Animation's options as on Android (app/.../Gpu.java).
  rm -rf "$BUNDLE"
  cp -R "$GPU_DIR/reims-graphics.bundle" "$BUNDLE"
  GPU_ARGS=(--gpu "$IDROID_GPU_HOST"
            --guest-env CA_DISABLE_PRECOMPILED_PIPELINES=1 --guest-env CA_DISABLE_COMPRESSED_CG_IMAGES=1
            --guest-env RB_DISABLE_GPU=1 --guest-env CA_DISABLE_COMPUTE_BLUR=1
            --guest-env CA_DISABLE_BACKDROP_COMPUTE=1)
elif [ -x "$GPU_DIR/bin/gpu-host" ] && [ "${IDROID_GPU:-1}" != 0 ]; then
  rm -rf "$BUNDLE"
  cp -R "$GPU_DIR/reims-graphics.bundle" "$BUNDLE"
  mkdir -p "$DATA/gpu/tmp"
  rm -f "$GPU_SOCKET"
  HOME="$DATA/gpu" TMPDIR="$DATA/gpu/tmp" VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json \
    "$GPU_DIR/bin/gpu-host" "$GPU_SOCKET" > "$DATA/gpu/host.log" 2>&1 &
  for _ in $(seq 100); do
    grep -q 'listening on' "$DATA/gpu/host.log" 2>/dev/null && break
    sleep 0.2
  done
  if grep -q 'listening on' "$DATA/gpu/host.log"; then
    GPU_ARGS=(--gpu "$GPU_SOCKET" --gpu-only cameracaptured)
  else
    echo "GPU host did not start; booting without Metal (see $DATA/gpu/host.log)" >&2
  fi
else
  rm -rf "$BUNDLE"
fi

# Refresh launchd overrides and re-prune outdated roots even without guest helpers.
fwprep job -root "$ROOT_DIR" >/dev/null || echo "fwprep job failed; booting with the jobs as they are" >&2

# The guest's time zone: the one the Mac app last reported (POST /api/timezone, saved in
# /data/timezone), else IDROID_TIMEZONE. A fresh Data volume has UTC.
ZONE="$(cat "$DATA/timezone" 2>/dev/null || true)"
ZONE="${ZONE:-${IDROID_TIMEZONE:-}}"
if [ -n "$ZONE" ]; then
  python3 -c 'import importlib.util, sys
s = importlib.util.spec_from_file_location("web_panel", "/opt/idroid/docker/web-panel.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
m.set_time_zone(sys.argv[1])' "$ZONE" || echo "time zone $ZONE not applied" >&2
fi

# Location Services on, unless switched off in Settings: the Mac app gives the phone the Mac's
# position (POST /api/location, docker/web-panel.py).
python3 -c 'import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location("web_panel", "/opt/idroid/docker/web-panel.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
m.enable_location_services(pathlib.Path(sys.argv[1]))' "$ROOT_DIR" || echo "Location Services not turned on" >&2

# The lock screen, as the phone has it: iOS starts at it, the side button (the Mac app's Lock)
# locks and turns the screen off, and Auto-Lock does after a while. iDroid leaves none
# (fwprep data: SpringBoard's SBDontLockEver as a managed preference); IDROID_LOCKSCREEN=0
# keeps it that way. Removed at every boot, for a Data volume made before.
if [ "${IDROID_LOCKSCREEN:-1}" != 0 ]; then
  rm -f "$ROOT_DIR/private/var/Managed Preferences/mobile/com.apple.springboard.plist"
fi

# iOS's volume, for the Mac app: ikernel's volume link (beside the root) on TCP 27045.
python3 -I /opt/idroid/docker/volume-relay.py "$DATA/volume.sock" 27045 &

KERNEL_ARGS=(--root "$ROOT_DIR" --panel-port "$PANEL_PORT" --refresh "$REFRESH")
# Core Animation's asynchronous layer path races the CPU renderer and SpringBoard
# restarts now and then; the Android app passes the same (app/.../Kernel.java).
BOOT_ARGS=(--guest-env CA_DISABLE_ASYNCHRONOUS=1 "${GPU_ARGS[@]}")
if [ "$WEB_PORT" != "0" ]; then
  KERNEL_ARGS+=(--battery-socket "$DATA/battery.sock")
fi

setup_stage boot

if [ "$#" -gt 0 ]; then
  exec ikernel "${KERNEL_ARGS[@]}" "$@"
fi

# shellcheck disable=SC2086
exec ikernel "${KERNEL_ARGS[@]}" "${BOOT_ARGS[@]}" ${IDROID_ARGS:-} /sbin/launchd
