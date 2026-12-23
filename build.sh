#!/bin/bash
# Reproducible build of HP.app 2.2.0 (formerly CoreMonitor.app), its camera extension and its privileged helper.
# Command Line Tools only (no Xcode). The helper (1.1.1) and the camera extension (2.1.0 build 14) build to the same
# bytes as in 2.1.0.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/src"
OUT="${OUT_DIR:-$HERE}"
APP="$OUT/HP.app"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/coremon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export ZERO_AR_DATE=1
# build from a fixed relative path so no absolute source paths end up in the binaries
mkdir -p "$WORK/cam"
cp -R "$SRC/camera/Common" "$SRC/camera/App" "$SRC/camera/Extension" "$WORK/cam/"
APP_SRCS="main.swift tokens.swift ui.swift monitor.swift sources.swift perf.swift alerts.swift control.swift pages.swift camera.swift dashboard.swift"
for f in cm_native.c cm_native.h $APP_SRCS; do cp "$SRC/app/$f" "$WORK/"; done
cp "$SRC/helper/cmhelper.c" "$WORK/"
cd "$WORK"
clang -arch x86_64 -mmacosx-version-min=13.0 -O2 -Wall -Wextra -Wno-unused-parameter -c cm_native.c -o cm_native.o
swiftc -swift-version 5 -O -target x86_64-apple-macosx14.0 -import-objc-header cm_native.h \
  -module-name CoreMonitor $APP_SRCS cam/Common/CameraCapture.swift cam/Common/Pipeline.swift cam/Common/Shared.swift cam/App/Controller.swift cam/App/VirtualCameraLink.swift cam/App/ExtensionInstaller.swift cam/App/RemoteControl.swift cm_native.o -o CoreMonitor \
  -framework AppKit -framework SwiftUI -framework SystemConfiguration -framework UserNotifications -framework AVFoundation -framework CoreMediaIO -framework CoreImage -framework SystemExtensions -framework ServiceManagement -framework IOKit -framework CoreFoundation \
  -lIOReport -Xlinker -no_adhoc_codesign
EXT_ID=local.hp.CoreMonitor.camera
swiftc -swift-version 5 -O -target x86_64-apple-macos14.0 -module-name HPCamExtension -o "$EXT_ID" cam/Common/Shared.swift cam/Extension/Provider.swift cam/Extension/main.swift
clang -arch x86_64 -mmacosx-version-min=13.0 -O2 -Wall -Wextra -Wno-unused-parameter cmhelper.c -o local.hp.coremonitor.helper \
  -framework CoreFoundation -framework IOKit -Xlinker -no_adhoc_codesign
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchServices"
cp CoreMonitor "$APP/Contents/MacOS/CoreMonitor"
cp local.hp.coremonitor.helper "$APP/Contents/Library/LaunchServices/local.hp.coremonitor.helper"
cp "$SRC/app/Info.plist" "$APP/Contents/Info.plist"
cp "$SRC/app/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$SRC/helper/local.hp.coremonitor.helper.plist" "$APP/Contents/Resources/local.hp.coremonitor.helper.plist"
plutil -lint "$APP/Contents/Info.plist" "$APP/Contents/Resources/local.hp.coremonitor.helper.plist" >/dev/null
printf 'APPL????' > "$APP/Contents/PkgInfo"
EXT="$APP/Contents/Library/SystemExtensions/$EXT_ID.systemextension"
mkdir -p "$EXT/Contents/MacOS"
cp "$EXT_ID" "$EXT/Contents/MacOS/$EXT_ID"
sed -e "s/@VERSION@/${CAM_VERSION:-2.1.0}/g" -e "s/@BUILD@/${CAM_BUILD:-14}/g" "$SRC/camera/Extension-Info.plist" > "$EXT/Contents/Info.plist"
plutil -lint "$EXT/Contents/Info.plist" >/dev/null
codesign --force --sign - --timestamp=none --identifier "$EXT_ID" --entitlements "$SRC/camera/Extension.entitlements" "$EXT"
codesign --force --sign - --identifier local.hp.coremonitor.helper "$APP/Contents/Library/LaunchServices/local.hp.coremonitor.helper"
codesign --force --sign - --identifier local.hp.CoreMonitor --entitlements "$SRC/app/CoreMonitor.entitlements" "$APP"
codesign --verify --strict --deep "$APP"
shasum -a 256 "$APP/Contents/MacOS/CoreMonitor" "$APP/Contents/Library/LaunchServices/local.hp.coremonitor.helper"
echo "cdhash: $(codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p')"
echo "Built: $APP"
