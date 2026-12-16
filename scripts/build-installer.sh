#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the app installer's daemon (guest/installer, arm64e, iOS SDK) into
# build/guest-installer/idroid-installd, ad hoc signed with its entitlements. The app puts it
# into the root's /usr/libexec at every boot (GuestFiles); scripts/install-installer.sh does
# from a computer.
set -e
cd "$(dirname "$0")/.."
O=build/guest-installer
mkdir -p "$O"
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -g -Wall -fobjc-arc \
  -framework Foundation -framework CoreLocation guest/installer/idroid-installd.m -o "$O/idroid-installd"
rm -rf "$O/idroid-installd.dSYM"
codesign -f -s - --entitlements guest/installer/entitlements.plist "$O/idroid-installd" 2>/dev/null
ls -l "$O/idroid-installd"

# Sileo's client for the package service (idroid-installd runs dpkg and apt for it).
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall \
  guest/installer/idroid-pkgclient.c -o "$O/idroid-pkgclient"
codesign -f -s - "$O/idroid-pkgclient" 2>/dev/null
ls -l "$O/idroid-pkgclient"

# Rootless tweaks dlopen this for the bootstrap path. fwprep jb copies it to /var/jb/usr/lib.
xcrun -sdk iphoneos clang -arch arm64 -arch arm64e -miphoneos-version-min=15.0 -O2 -Wall -Wextra \
  -fvisibility=hidden -dynamiclib -install_name @rpath/libroot.dylib \
  guest/libroot/libroot.c -o "$O/libroot.dylib"
codesign -f -s - "$O/libroot.dylib" 2>/dev/null
ls -l "$O/libroot.dylib"

# A foreground UIKit client for user-initiated text transfers. Install only on request.
app="$O/clip/Payload/Clip.app"
mkdir -p "$app"
cp guest/clipboard/Info.plist "$app/"
xcrun -sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0 -O1 -Wall -fobjc-arc \
  -framework Foundation -framework UIKit guest/clipboard/main.m -o "$app/Clip"
codesign -f -s - "$app"
