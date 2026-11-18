#!/usr/bin/env bash
# Removes iPhone Speaker & Mic: the audio driver and the Mac bridge app.
# Needs admin rights:  sudo installer/uninstall.sh
set -euo pipefail

DRIVER="/Library/Audio/Plug-Ins/HAL/iPhoneAudio.driver"
APP="/Applications/MacAudioBridge.app"
DRIVER_PKG_ID="com.hasslefree.iphoneaudio.driver.pkg"
HELPER_PKG_ID="com.hasslefree.iphoneaudio.helper.pkg"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "This script needs admin rights. Run: sudo $0"
    exit 1
fi

echo "This will remove:"
echo "  $DRIVER"
echo "  $APP"
read -r -p "Continue? [y/N] " answer
case "$answer" in
    y|Y|yes|YES) ;;
    *) echo "Cancelled."; exit 0 ;;
esac

pkill -x MacAudioBridge 2>/dev/null || true

if [[ -e "$DRIVER" ]]; then
    rm -rf -- "$DRIVER"
    echo "Removed $DRIVER"
fi
if [[ -e "$APP" ]]; then
    rm -rf -- "$APP"
    echo "Removed $APP"
fi

pkgutil --forget "$DRIVER_PKG_ID" >/dev/null 2>&1 || true
pkgutil --forget "$HELPER_PKG_ID" >/dev/null 2>&1 || true

launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod || true

echo "Done. The iPhone Speaker & Mic device is gone."
