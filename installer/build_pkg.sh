#!/usr/bin/env bash
# Builds iPhoneAudioBridge-<VERSION>.pkg: audio driver + Mac bridge app.
#
# Options (environment variables):
#   SKIP_BUILD=1         use existing artifacts, do not run cmake/xcodebuild
#   DRIVER_PATH          path to iPhoneAudio.driver   (default build/driver/iPhoneAudio.driver)
#   APP_PATH             path to MacAudioBridge.app   (default build/xcode/Build/Products/Release/MacAudioBridge.app)
#   OUT_DIR              output directory             (default build/pkg)
#   VERSION              package version              (default 1.0.0)
#   SIGN_APP             "Developer ID Application: ..." to codesign driver + app
#   SIGN_INSTALLER       "Developer ID Installer: ..." to sign the .pkg
#   NOTARY_PROFILE       notarytool keychain profile; notarizes + staples the .pkg
#   KEEP_STAGE=1         keep the staging folder ($OUT_DIR/.stage) for inspection
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SKIP_BUILD="${SKIP_BUILD:-0}"
VERSION="${VERSION:-1.0.0}"
OUT_DIR="${OUT_DIR:-$ROOT/build/pkg}"
DRIVER_PATH="${DRIVER_PATH:-$ROOT/build/driver/iPhoneAudio.driver}"
APP_PATH="${APP_PATH:-$ROOT/build/xcode/Build/Products/Release/MacAudioBridge.app}"
SIGN_APP="${SIGN_APP:-}"
SIGN_INSTALLER="${SIGN_INSTALLER:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

DRIVER_BUNDLE_ID="com.hasslefree.iphoneaudio.driver"
HELPER_BUNDLE_ID="com.hasslefree.iphoneaudio.helper"
DRIVER_PKG_ID="com.hasslefree.iphoneaudio.driver.pkg"
HELPER_PKG_ID="com.hasslefree.iphoneaudio.helper.pkg"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
APP_DIR="/Applications"
SCRIPTS_DIR="$ROOT/installer/scripts"
PKG="$OUT_DIR/iPhoneAudioBridge-$VERSION.pkg"
STAGE="$OUT_DIR/.stage"

die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*"; }

if [[ -n "$NOTARY_PROFILE" && -z "$SIGN_INSTALLER" ]]; then
    die "NOTARY_PROFILE needs SIGN_INSTALLER (notarization only accepts signed .pkg files)"
fi

build_artifacts() {
    command -v cmake >/dev/null 2>&1 || die "cmake not found. Install with: brew install cmake"
    if ! command -v xcodegen >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
        die "Xcode (the full app, not only Command Line Tools) and xcodegen are required to build the Mac app.
       Install Xcode 15+, run: brew install xcodegen, then run this script again.
       Or set SKIP_BUILD=1 and APP_PATH=/path/to/MacAudioBridge.app to use an existing build."
    fi

    log "Building driver (CMake)"
    cmake -S driver -B build/driver -DCMAKE_BUILD_TYPE=Release ${CMAKE_ARGS:-}  # e.g. CMAKE_ARGS=-DCMAKE_OSX_SYSROOT=...
    cmake --build build/driver

    log "Building Mac app (XcodeGen + xcodebuild)"
    xcodegen generate
    xcodebuild -project iPhoneAudioBridge.xcodeproj -scheme MacAudioBridge \
        -configuration Release -derivedDataPath build/xcode build
}

check_bundle() { # <bundle path> <expected bundle id>
    [[ -d "$1" ]] || die "bundle not found: $1"
    local got
    got="$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist" 2>/dev/null)" \
        || die "no CFBundleIdentifier in $1/Contents/Info.plist"
    [[ "$got" == "$2" ]] || die "bundle id mismatch in $1: got '$got', expected '$2'"
}

analyze_plist() { # <root dir> <plist out>
    # Stops pkgbuild from "relocating" the bundle to wherever an older copy lives.
    pkgbuild --analyze --root "$1" "$2"
    plutil -replace 0.BundleIsRelocatable -bool NO "$2"
}

if [[ "$SKIP_BUILD" == "1" ]]; then
    log "SKIP_BUILD=1: using existing artifacts"
else
    build_artifacts
fi
check_bundle "$DRIVER_PATH" "$DRIVER_BUNDLE_ID"
check_bundle "$APP_PATH" "$HELPER_BUNDLE_ID"

rm -rf "$STAGE"
mkdir -p "$STAGE/driver-root" "$STAGE/app-root" "$STAGE/components" "$OUT_DIR"
ditto "$DRIVER_PATH" "$STAGE/driver-root/iPhoneAudio.driver"
ditto "$APP_PATH" "$STAGE/app-root/MacAudioBridge.app"
# Strip xattrs/quarantine on the staged copies so pkgbuild does not add ._AppleDouble files
# (those break codesign of the bundle).
xattr -cr "$STAGE/driver-root" "$STAGE/app-root"

if [[ -n "$SIGN_APP" ]]; then
    log "Signing driver and app: $SIGN_APP"
    codesign --force --timestamp --options runtime --sign "$SIGN_APP" "$STAGE/driver-root/iPhoneAudio.driver"
    codesign --force --timestamp --options runtime --entitlements mac-helper/MacAudioBridge.entitlements --sign "$SIGN_APP" "$STAGE/app-root/MacAudioBridge.app"
fi

log "Creating component packages"
analyze_plist "$STAGE/driver-root" "$STAGE/driver.plist"
pkgbuild --root "$STAGE/driver-root" \
    --component-plist "$STAGE/driver.plist" \
    --install-location "$HAL_DIR" \
    --identifier "$DRIVER_PKG_ID" \
    --version "$VERSION" \
    --scripts "$SCRIPTS_DIR" \
    "$STAGE/components/driver.pkg"

analyze_plist "$STAGE/app-root" "$STAGE/app.plist"
pkgbuild --root "$STAGE/app-root" \
    --component-plist "$STAGE/app.plist" \
    --install-location "$APP_DIR" \
    --identifier "$HELPER_PKG_ID" \
    --version "$VERSION" \
    --scripts "$SCRIPTS_DIR" \
    "$STAGE/components/helper.pkg"

log "Creating product package"
sed "s|@VERSION@|$VERSION|g" "$ROOT/installer/Distribution.xml" > "$STAGE/Distribution.xml"
# Distribution.xml names the welcome/conclusion pages and the logo in installer/resources.
for f in welcome.html conclusion.html background.png; do
    [[ -f "$ROOT/installer/resources/$f" ]] || die "missing installer/resources/$f"
done
pb_args=(--distribution "$STAGE/Distribution.xml" --package-path "$STAGE/components" --resources "$ROOT/installer/resources")
if [[ -n "$SIGN_INSTALLER" ]]; then
    pb_args+=(--sign "$SIGN_INSTALLER" --timestamp)
fi
rm -f "$PKG"
productbuild "${pb_args[@]}" "$PKG"

if [[ -n "$NOTARY_PROFILE" ]]; then
    log "Notarizing (this can take a few minutes)"
    xcrun notarytool submit "$PKG" --wait --keychain-profile "$NOTARY_PROFILE"
    xcrun stapler staple "$PKG"
fi

if [[ "${KEEP_STAGE:-0}" != "1" ]]; then
    rm -rf "$STAGE"
fi
log "Built: $PKG"
