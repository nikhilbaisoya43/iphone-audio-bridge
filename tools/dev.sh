#!/bin/bash
# One-word dev commands (keeps builds/tests short and repeatable).
# Usage: tools/dev.sh <mac|ios|driver|build|install-ios|pkg VERSION|test|ship VERSION>
# Local, untracked settings in .dev.env: TEAM=<team id>  DEVICE=<iPhone UDID>
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .dev.env ] && source .dev.env
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
DD=build/dd; SIGN=(DEVELOPMENT_TEAM="${TEAM:-}" -allowProvisioningUpdates)
# Run xcodebuild, show only errors/our warnings/result, and FAIL the script if the build failed.
xb() { local log=build/last_$1.log; shift; mkdir -p build; local rc=0; xcodebuild "$@" >"$log" 2>&1 || rc=$?
       grep -E "error:|warning: .*\.(swift|cpp|h):|BUILD (SUCCEEDED|FAILED)" "$log" || true
       [ $rc -eq 0 ] || { echo "build failed (rc=$rc), full log: $log"; return 1; }; }

mac()    { local app=$DD/Build/Products/Release/MacAudioBridge.app
           # a codesign killed mid-way leaves a broken bundle that makes the next sign fail
           [ -d "$app" ] && ! codesign -v "$app" 2>/dev/null && rm -rf "$app"
           xcodegen generate >/dev/null; xb mac -project iPhoneAudioBridge.xcodeproj -scheme MacAudioBridge -configuration Release -derivedDataPath $DD "${SIGN[@]}" build; }
ios()    { xcodegen generate >/dev/null; xb ios -project iPhoneAudioBridge.xcodeproj -scheme iPhoneAudioClient -configuration Debug -destination generic/platform=iOS -derivedDataPath $DD "${SIGN[@]}" build; }
driver() { [ -d build/driver ] || cmake -S driver -B build/driver -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_SYSROOT="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" >/dev/null
           cmake --build build/driver 2>&1 | grep -E "driver/src.*(warning|error)|Built target iPhoneAudio$" || true; }
install_ios() { : "${DEVICE:?set DEVICE in .dev.env}"; xcrun devicectl device install app --device "$DEVICE" $DD/Build/Products/Debug-iphoneos/iPhoneAudioClient.app 2>&1 | grep -E "App installed|rror|locked" | head -3; }
pkg()    { SKIP_BUILD=1 DRIVER_PATH=build/driver/iPhoneAudio.driver APP_PATH=$DD/Build/Products/Release/MacAudioBridge.app OUT_DIR=build/pkg VERSION="$1" installer/build_pkg.sh 2>&1 | tail -1; }
test_()  { tests/run.sh; }

case "${1:-}" in
  mac) mac ;; ios) ios ;; driver) driver ;;
  build) driver; mac; ios ;;
  install-ios) install_ios ;;
  pkg) pkg "${2:?version}" ;;
  test) test_ ;;
  ship) driver; mac; ios; test_; install_ios; pkg "${2:?version}"; open "build/pkg/iPhoneAudioBridge-$2.pkg" ;;
  *) sed -n 2,4p "$0"; exit 1 ;;
esac
