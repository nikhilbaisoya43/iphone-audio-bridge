<p align="center">
  <img src="docs/icon-256.png" width="128" height="128" alt="iPhone Audio Bridge icon">
</p>

<h1 align="center">iPhone Audio Bridge</h1>

<p align="center">
  Turn your iPhone and its wired earphones into a real Mac speaker and microphone.<br>
  <b>"iPhone Speaker &amp; Mic"</b> appears in Control Center, System Settings and every app: Zoom, Meet, FaceTime, Music.
</p>

<p align="center">
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-black?logo=apple">
  <img alt="iOS 16+" src="https://img.shields.io/badge/iOS-16%2B-black?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5-orange?logo=swift">
  <img alt="C++17" src="https://img.shields.io/badge/C%2B%2B-17-blue?logo=cplusplus">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-green">
</p>

---

## Why

Your Mac's built-in mic picks up the room, and Bluetooth headsets add lag and switch to low-quality "headset mode" in calls. Most people already have an iPhone and a pair of wired earphones. iPhone Audio Bridge makes that pair a native Mac audio device. You don't need Terminal, IP addresses or a dongle.

## Features

- **Native Mac audio device.** A Core Audio driver adds "iPhone Speaker & Mic" as an output and an input. It shows up only while a phone is connected.
- **USB or Wi-Fi.**
  - Plug in the cable and it connects automatically (via `usbmuxd`), with no Wi-Fi needed.
  - Without a cable, the Mac is found on the local network (Bonjour) and you connect with one tap.
- **Opus audio.** Mac → iPhone is 48 kHz stereo at 128 kbps. iPhone → Mac is 48 kHz mono. A jitter buffer covers Wi-Fi hiccups.
- **HiFi or Call mode.**
  - HiFi (default) gives full-band stereo.
  - Call mode switches on the iPhone's own echo cancellation and noise suppression.
- **Auto mode.** When any app uses the iPhone mic (a call), it switches to low delay (~60 ms). When only playback is running (music or video), it switches to a smooth 500 ms buffer at 256 kbps. In that case the driver reports the delay to macOS so video stays lip-synced. You can override it from the menu bar (Auto / Calls / Music).
- **Keeps playing with the iPhone locked**, using background audio.
- **Volume keys.** The Mac volume keys control the iPhone output.
- **Menu bar app** on the Mac, and a one-screen app on the iPhone.

## How it works

```
 Zoom / Meet / Music                                  iPhone + wired earphones
        │  ▲                                                    ▲  │
 play   ▼  │ record                                     speaker │  ▼ mic
 ┌──────────────────────┐     ┌──────────────────┐     ┌──────────────────────┐
 │ iPhone Speaker & Mic │◀──▶│  MacAudioBridge  │◀──▶│     Audio Bridge     │
 │ Core Audio driver    │ HAL │  menu bar app    │Opus │     iOS app          │
 │ (libASPL, C++)       │loop-│  Opus · jitter   │ over│ AVAudioEngine        │
 │                      │back │  usbmux · Bonjour│ USB │ voice processing     │
 └──────────────────────┘     └──────────────────┘ /UDP└──────────────────────┘
```

- **Driver** (`driver/`): an AudioServerPlugIn built with [libASPL](https://github.com/gavv/libASPL). It exposes two devices:
  - the public **iPhone Speaker & Mic**;
  - a hidden **iPhone Bridge (Internal)**. Two lock-free ring buffers loop audio between the two devices, so the helper app reads and writes plain Core Audio. There is no shared memory, which matters because the driver runs sandboxed.
- **Mac helper** (`mac-helper/`): a SwiftUI menu bar app. It does Opus encode and decode, and runs a Bonjour UDP listener and a minimal `usbmuxd` client for USB. It also syncs the volume and shows or hides the public device through a custom driver property.
- **iOS app** (`ios-client/`): SwiftUI, `AVAudioEngine`, and `Network.framework` (`NWBrowser` and a TCP listener for USB).
- **Shared** (`shared/`): a 12-byte wire protocol, the Opus codec (Apple's built-in, no libopus), the jitter buffer and a real-time-safe ring buffer.

The full design notes are in [SPEC.md](SPEC.md).

## Status

Early but working. Tested on an iPhone 12 (iOS 26) with macOS 26 (Apple Silicon), over both USB and Wi-Fi.

| | |
|---|---|
| Driver loads; device appears and disappears on connect | ✅ |
| USB auto-connect, Wi-Fi discovery + connect | ✅ |
| Mac audio → iPhone earphones | ✅ |
| iPhone mic → Mac | ✅ streaming. Not yet tested in a Zoom or Meet call |
| Volume keys → iPhone | ⏳ not yet tested |
| Auto mode (Call ↔ Music switching) | ⏳ new in v0.2.0, not yet tested on device |
| Notarized installer / App Store / TestFlight | ⏳ needs a paid Apple Developer account |

## Install

### Mac

No Xcode needed. Open Terminal and paste:

```bash
curl -fsSL https://raw.githubusercontent.com/nikhilbaisoya43/iphone-audio-bridge/main/install.sh | bash
```

The script downloads the latest release, checks it, and installs it with one admin password prompt. It needs macOS 13 or later. It installs:
- the driver to `/Library/Audio/Plug-Ins/HAL/`;
- the menu bar app to `/Applications/`.

It then restarts Core Audio and opens the app. Allow the **Microphone** and **Local Network** prompts when they appear.

Options: `... | IAB_VERSION=v0.2.0 bash` installs a specific release. `... | IAB_PKG=/path/to/file.pkg bash` installs a package you already have.

**Alternative: download the package.** Get `iPhoneAudioBridge-<version>.pkg` from the [Releases](../../releases) page and double-click it. The package is ad-hoc signed, not notarized, because there is no paid Apple Developer account. macOS may block it when you open it. If it does:
1. Click **Done** on the warning.
2. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the package name. Confirm with your password.

**Uninstall:**

```bash
curl -fsSL https://raw.githubusercontent.com/nikhilbaisoya43/iphone-audio-bridge/main/install.sh | bash -s -- --uninstall
```

It asks before it deletes anything.

### iPhone

Apple only allows signed apps on an iPhone. There are three ways to get this one on your phone:

| Way | Cost | Note |
|---|---|---|
| **Xcode** + free Apple ID (recommended to start) | Free | Open the project, pick your iPhone, Run. The free signature expires after **7 days**; Run again to refresh. |
| AltStore / Sideloadly with the CI-built `.ipa` | Free | The `.ipa` is in the [Actions](../../actions) artifacts. These tools can refresh the app automatically. |
| TestFlight / App Store | $99/yr Apple Developer | No expiry and no cable, but needs that account. Not set up yet. |

First run on the iPhone:
1. Turn on **Settings → Privacy & Security → Developer Mode**.
2. Trust the developer under **Settings → General → VPN & Device Management**.
3. Allow **Microphone** and **Local Network** when the app asks.

## Use

1. Plug in your wired earphones and open **Audio Bridge** on the iPhone.
2. **USB:** connect the cable and it connects by itself. **Wi-Fi:** tap your Mac in the list.
3. On the Mac, choose **iPhone Speaker & Mic** in Control Center → Sound, or in your meeting app.
4. Lock the phone if you like; audio keeps playing.

> The iPhone app must be **open** to start a connection. iOS does not let a suspended app accept a new connection. Once audio is streaming, it keeps running in the background.

## Build

Requirements:
- **Xcode 15+**, the full app, not only the Command Line Tools;
- `brew install cmake xcodegen`;
- macOS 13+, iOS 16+.

```bash
# Driver
cmake -S driver -B build/driver -DCMAKE_BUILD_TYPE=Release
cmake --build build/driver                      # -> build/driver/iPhoneAudio.driver

# Xcode project (Mac helper + iOS app)
xcodegen generate                               # -> iPhoneAudioBridge.xcodeproj

# Mac helper
xcodebuild -project iPhoneAudioBridge.xcodeproj -scheme MacAudioBridge \
  -configuration Release -derivedDataPath build/dd build

# iOS app: build and install to a connected iPhone
xcodebuild -project iPhoneAudioBridge.xcodeproj -scheme iPhoneAudioClient \
  -destination 'generic/platform=iOS' -derivedDataPath build/dd \
  DEVELOPMENT_TEAM=<your team id> -allowProvisioningUpdates build
xcrun devicectl device install app --device <udid> \
  build/dd/Build/Products/Debug-iphoneos/iPhoneAudioClient.app

# Mac installer
installer/build_pkg.sh                          # -> build/pkg/iPhoneAudioBridge-1.0.0.pkg
```

Installer options are set through environment variables:

| Variable | Purpose |
|---|---|
| `SKIP_BUILD=1` | Use existing builds (`DRIVER_PATH`, `APP_PATH` to override). |
| `VERSION=1.2.0` | Package version. |
| `CMAKE_ARGS=...` | Extra CMake flags, e.g. `-DCMAKE_OSX_SYSROOT=...`. |
| `SIGN_APP="Developer ID Application: …"` | Sign the driver and app. |
| `SIGN_INSTALLER="Developer ID Installer: …"` | Sign the `.pkg`. |
| `NOTARY_PROFILE=name` | Notarize and staple (`xcrun notarytool store-credentials` first). |

The app icon is generated by `tools/make_icon.swift`.

Uninstall: `sudo installer/uninstall.sh`. It asks before it deletes anything.

## Troubleshooting

**Device doesn't appear on the Mac**
- Make sure the iPhone app is open and shows *Connected*.
- `system_profiler SPAudioDataType | grep -A3 iPhone`
- Restart Core Audio: `sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod`

**Wi-Fi: Mac not in the list, or "No data from Mac"**
- Allow **Local Network** for the app on both sides:
  - iPhone: Settings → Privacy & Security → Local Network;
  - Mac: System Settings → Privacy & Security → Local Network.
- Some office and hotel networks block devices from talking to each other. Use the iPhone's Personal Hotspot or the cable instead.

**Sound is "phone-call" quality**
- Turn **Call mode** off in the iPhone app. Wired earphones don't need echo cancellation.

**iPhone 12 or later without a headphone jack**
- Lightning or USB-C earphones and the USB cable share one port. Use Wi-Fi, or a splitter/dock.

**Logs**
```bash
log stream --predicate 'subsystem == "com.hasslefree.iphoneaudio.helper"'      # Mac helper
log stream --predicate 'process == "coreaudiod" OR process == "Core Audio Driver Service"'
```

## Limits

- Latency is about 40–60 ms over USB and 60–120 ms over Wi-Fi. That's fine for calls and video, but not for music production.
- One iPhone at a time.
- iPhone only for now. The wire protocol is simple and open, so an Android client is possible.
- Bluetooth isn't supported. iOS can't act as a Bluetooth headset for a Mac, and BLE is too slow for two-way audio.

## Project layout

```
driver/        Core Audio HAL plug-in (C++17, libASPL, CMake)
mac-helper/    macOS menu bar app (Swift, SwiftUI)
ios-client/    iPhone app (Swift, SwiftUI, AVAudioEngine)
shared/        Wire protocol, Opus codec, jitter + ring buffers (Swift, both apps)
installer/     pkgbuild/productbuild scripts, postinstall, uninstall
tools/         Icon generator
SPEC.md        Design notes
```

## License

[MIT](LICENSE) © 2026 Nikhil Baisoya

Built on [libASPL](https://github.com/gavv/libASPL) (MIT). Not affiliated with Apple. iPhone, Mac and macOS are trademarks of Apple Inc.
