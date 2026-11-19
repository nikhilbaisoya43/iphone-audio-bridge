#!/bin/bash
# Compiles every harness against the REAL sources and prints one verdict line each.
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
H=tests/harness; B=build/tests; mkdir -p $B; fail=0
sw() { local name=$1; shift; xcrun swiftc -O "$H/$name/main.swift" "$@" -o "$B/$name" 2>"$B/$name.log" || { echo "== $name: COMPILE FAIL (see $B/$name.log)"; fail=1; return; }; run "$name"; }
run() { out=$("$B/$1" 2>&1); last=$(echo "$out" | grep -E "ALL PASS|FAIL" | tail -1); echo "== $1: ${last:-$(echo "$out" | tail -1)}"; echo "$out" | grep -q "ALL PASS" || fail=1; }
sw battery    shared/*.swift mac-helper/ModePolicy.swift
sw secure     shared/*.swift
sw nowplaying shared/*.swift mac-helper/HAL.swift mac-helper/NowPlaying.swift mac-helper/WindowTitle.swift $H/nowplaying/usblog_stub.swift
sw devices mac-helper/DefaultDevicePlan.swift
sw permissions shared/Permissions.swift
sw playout    shared/*.swift mac-helper/PropertyAudio.swift mac-helper/HAL.swift
sw pacing     shared/*.swift mac-helper/PropertyAudio.swift mac-helper/HAL.swift
sw proptest   shared/*.swift mac-helper/PropertyAudio.swift mac-helper/HAL.swift
if [ -d build/driver/_deps ]; then
  clang++ -std=c++17 -framework CoreAudio -framework CoreFoundation -I driver/src -I build/driver/_deps/libaspl-src/include \
    $H/driverprop.cpp driver/src/AudioProperty.cpp driver/src/BridgeDevices.cpp build/driver/_deps/libaspl-build/libASPL.a \
    -o $B/driverprop 2>$B/driverprop.log && run driverprop || { echo "== driverprop: COMPILE FAIL"; fail=1; }
fi
exit $fail
