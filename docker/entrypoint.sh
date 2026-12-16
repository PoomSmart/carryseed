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

# WebKit draws pages on the GPU, as the firmware does (an older root may have bitmaps set).
fwprep drawing -root "$ROOT_DIR" -accelerated=true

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

if [ -f /opt/idroid/guest/idroid-pkgclient ]; then
  mkdir -p "$ROOT_DIR/usr/libexec"
  cp -f /opt/idroid/guest/idroid-pkgclient "$ROOT_DIR/usr/libexec/idroid-pkgclient"
  chmod 755 "$ROOT_DIR/usr/libexec/idroid-pkgclient"
fi

# Before fwprep jb, so a rootless boot can copy it into /var/jb/usr/lib.
if [ -f /opt/idroid/guest/libroot.dylib ]; then
  mkdir -p "$ROOT_DIR/usr/libexec"
  cp -f /opt/idroid/guest/libroot.dylib "$ROOT_DIR/usr/libexec/libroot.dylib"
  chmod 755 "$ROOT_DIR/usr/libexec/libroot.dylib"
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

# The Mac's GPU (vm/init, docs/mac-gpu.md): gpu-host runs on the Mac and the region lives in this
# VM's RAM. Every program gets the device, with Core Animation's options as on Android. There is no
# boot without it.
GPU_DIR=/opt/idroid/guest/gpu
BUNDLE="$ROOT_DIR/System/Library/Extensions/reims-graphics.bundle"
if [ -z "${IDROID_GPU_HOST:-}" ] || [ ! -d "$GPU_DIR/reims-graphics.bundle" ]; then
  echo "No GPU host (IDROID_GPU_HOST) or Metal bundle ($GPU_DIR); Carryseed needs the Mac's GPU" >&2
  exit 1
fi
rm -rf "$BUNDLE"
cp -R "$GPU_DIR/reims-graphics.bundle" "$BUNDLE"
GPU_ARGS=(--gpu "$IDROID_GPU_HOST"
          --guest-env CA_DISABLE_PRECOMPILED_PIPELINES=1 --guest-env CA_DISABLE_COMPRESSED_CG_IMAGES=1
          --guest-env RB_DISABLE_GPU=1 --guest-env CA_DISABLE_COMPUTE_BLUR=1
          --guest-env CA_DISABLE_BACKDROP_COMPUTE=1)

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

# The packages, as the Mac app's Settings has them (IDROID_PACKAGES, vm/init): "sileo" (with
# ",tweaks": injected into SpringBoard and apps) is rootless's, Sileo and the Procursus bootstrap
# in /var/jb (fwprep jb); "roothide" is roothide's, in a jbroot (fwprep jb -roothide), with
# tweaks in the apps picked in Settings (ikernel reads /private/var/idroid/tweak-apps.txt). The
# first boot with one on downloads its archives (pinned SHA-256s), later ones only refresh what
# Carryseed manages there; the two never share a root, and fwprep refuses one while the other
# is installed. Off, what is installed stays as it is and nothing reaches it. "remove"
# (Settings > Packages > Remove, with both off) deletes either and the downloads (fwprep jb
# -remove); idroid-installd then takes the packages' apps off the Home Screen. What happened,
# and which kind is installed, goes to $DATA/packages.json for the Mac app (GET /api/packages).
# Safe mode (ikernel, after SpringBoard crashed twice with tweaks) ends with this boot, so its
# notice of the boot before goes too.
rm -f "$ROOT_DIR/private/var/idroid/safe-mode.txt"
PACKAGE_ARGS=()
packages_status() {  # sileo tweaks roothide error
  local installed
  installed="$(fwprep jb -status -root "$ROOT_DIR" 2>/dev/null | cut -d' ' -f1)"
  python3 -c 'import json, sys; json.dump(dict(sileo=sys.argv[1] == "1", tweaks=sys.argv[2] == "1", roothide=sys.argv[3] == "1", error=sys.argv[4] or None, installed=bool(sys.argv[5]), scheme=sys.argv[5] or None), open(sys.argv[6] + ".new", "w"))' \
    "$1" "$2" "$3" "$4" "$installed" "$DATA/packages.json" &&
    mv "$DATA/packages.json.new" "$DATA/packages.json"
}
case ",${IDROID_PACKAGES:-}," in
*,roothide,*)
  setup_stage packages
  if JB_ERROR="$(fwprep jb -roothide -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
    JBROOT="$(fwprep jb -status -root "$ROOT_DIR" | sed -n 's/^roothide //p')"
    PACKAGE_ARGS=(--roothide "$JBROOT")
    packages_status 0 0 1 ""
  else
    echo "fwprep jb -roothide failed; booting without packages: $JB_ERROR" >&2
    packages_status 0 0 0 "$JB_ERROR"
  fi
  ;;
*,sileo,*)
  setup_stage packages
  if JB_ERROR="$(fwprep jb -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
    PACKAGE_ARGS=(--sileo)
    case ",$IDROID_PACKAGES," in *,tweaks,*) PACKAGE_ARGS+=(--tweaks) ;; esac
    packages_status 1 "$([ "${#PACKAGE_ARGS[@]}" = 2 ] && echo 1 || echo 0)" 0 ""
  else
    echo "fwprep jb failed; booting without packages: $JB_ERROR" >&2
    packages_status 0 0 0 "$JB_ERROR"
  fi
  ;;
*,remove,*)
  setup_stage packages
  if JB_ERROR="$(fwprep jb -remove -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
    packages_status 0 0 0 ""
  else
    echo "fwprep jb -remove failed: $JB_ERROR" >&2
    packages_status 0 0 0 "$JB_ERROR"
  fi
  ;;
*)
  packages_status 0 0 0 ""
  ;;
esac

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
exec ikernel "${KERNEL_ARGS[@]}" "${BOOT_ARGS[@]}" "${PACKAGE_ARGS[@]}" ${IDROID_ARGS:-} /sbin/launchd
