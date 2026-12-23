#!/bin/bash
# Unit checks. Opens no window, contacts no helper, writes no setting. The helper tests wait out the real
# delays, so this takes about a minute.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/hptest.XXXXXX")"
trap 'rm -rf "$W"' EXIT
clang -arch x86_64 -mmacosx-version-min=13.0 -Wno-unused-parameter "$HERE/tests/native_test.c" -o "$W/native" \
  -framework IOKit -framework CoreFoundation -lIOReport
"$W/native"
clang -arch x86_64 -mmacosx-version-min=13.0 -O2 -Wall -Wextra -Wno-unused-parameter -Wno-unused-function "-DHPTEST_DIR=\"$W\"" \
  "$HERE/tests/helper_test.c" -o "$W/helper" -framework CoreFoundation -framework IOKit
"$W/helper"
clang -arch x86_64 -mmacosx-version-min=13.0 -O2 -c "$HERE/src/app/cm_native.c" -o "$W/cm_native.o"
A="$HERE/src/app"; C="$HERE/src/camera"
swiftc -swift-version 5 -Onone -target x86_64-apple-macosx14.0 -import-objc-header "$A/cm_native.h" -module-name HPTests \
  "$HERE/tests/main.swift" "$A"/{tokens,ui,monitor,sources,perf,alerts,control,pages,camera,dashboard}.swift \
  "$C"/Common/{CameraCapture,Pipeline,Shared}.swift "$C"/App/{Controller,VirtualCameraLink,ExtensionInstaller,RemoteControl}.swift \
  "$W/cm_native.o" -o "$W/tests" -lIOReport -framework IOKit
"$W/tests"
