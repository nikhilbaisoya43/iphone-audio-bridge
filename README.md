# iPhone Speaker & Mic

Use a wired (or Wi-Fi connected) iPhone as a Mac audio device. Once connected, **"iPhone Speaker & Mic"** appears in System Settings > Sound and in apps like Zoom and Meet. Mac audio goes to the phone's speaker, and the phone's microphone is the Mac's input.

Scope v1: iPhone only, one phone at a time, USB cable or Wi-Fi.

Layout: `driver/` (Core Audio driver, C++), `mac-helper/` (menu bar app), `ios-client/` (iPhone app), `shared/` (protocol, Opus, jitter buffer), `installer/` (package scripts). Design: see `SPEC.md`.

## Requirements

- macOS 13+ on the Mac, iOS 16+ on the iPhone
- Xcode 15+ (full app, not only Command Line Tools)
- `brew install cmake xcodegen`
- Apple Developer account, only for a notarized `.pkg`. Without it, install by right-clicking the `.pkg` and choosing Open.

## Build

Driver:

```bash
cmake -S driver -B build/driver -DCMAKE_BUILD_TYPE=Release
cmake --build build/driver        # -> build/driver/iPhoneAudio.driver
```

Mac app:

```bash
xcodegen generate                 # creates iPhoneAudioBridge.xcodeproj
xcodebuild -project iPhoneAudioBridge.xcodeproj -scheme MacAudioBridge \
    -configuration Release -derivedDataPath build/xcode build
# -> build/xcode/Build/Products/Release/MacAudioBridge.app
```

iPhone app: open `iPhoneAudioBridge.xcodeproj` in Xcode, select the `iPhoneAudioClient` scheme and your iPhone, then Run.

### Signing

Set your Team ID in `project.yml` (`DEVELOPMENT_TEAM: "XXXXXXXXXX"`), then run `xcodegen generate` again. Without a Team ID, Xcode can sign with a free Apple ID; builds on a free account expire after 7 days.

## Make the installer (.pkg)

```bash
installer/build_pkg.sh
# -> build/pkg/iPhoneAudioBridge-1.0.0.pkg
```

This runs both builds above and packages the driver (to `/Library/Audio/Plug-Ins/HAL/`) and the Mac app (to `/Applications/`). The post-install step restarts Core Audio and opens the app.

Options (environment variables):

| Variable | Purpose |
|---|---|
| `SKIP_BUILD=1` | Use existing builds. Set `DRIVER_PATH` / `APP_PATH` if they are elsewhere. |
| `VERSION=1.2.0` | Package version (default `1.0.0`). |
| `OUT_DIR=...` | Output folder (default `build/pkg`). |
| `SIGN_APP="Developer ID Application: Name (TEAMID)"` | Sign the driver and app. |
| `SIGN_INSTALLER="Developer ID Installer: Name (TEAMID)"` | Sign the `.pkg`. |
| `NOTARY_PROFILE=name` | Notarize and staple the `.pkg`. Needs `SIGN_INSTALLER`, and a profile created with `xcrun notarytool store-credentials`. |

Example for a notarized release:

```bash
SIGN_APP="Developer ID Application: Your Name (TEAMID)" \
SIGN_INSTALLER="Developer ID Installer: Your Name (TEAMID)" \
NOTARY_PROFILE=iab-notary \
installer/build_pkg.sh
```

Uninstall (asks for confirmation):

```bash
sudo installer/uninstall.sh
```

## Install and test

1. Double-click the `.pkg`. Enter your admin password. The Mac app starts after install.
2. On the iPhone, open **iPhone Speaker & Mic** (the iPhone app). Pick your Mac in the list (Wi-Fi), or connect the cable and it appears directly. Tap **Connect**.
3. On the Mac, check System Settings > Sound: **iPhone Speaker & Mic** shows up while connected and disappears on disconnect.
4. In Zoom (or Meet), set **Speaker** and **Microphone** to **iPhone Speaker & Mic**. Call yourself or another device to check both directions.
5. Press the Mac volume keys. The iPhone output volume should change within about 200 ms.

USB vs Wi-Fi: USB gives lower and steadier latency. Wi-Fi works without a cable, but needs both devices on the same network.

## Troubleshooting

- **Device does not appear**: check the iPhone app says Connected. Then check the driver loaded:
  ```bash
  system_profiler SPAudioDataType | grep -A3 "iPhone"
  ```
  Restart Core Audio if needed: `sudo launchctl kickstart -kp system/com.apple.audio.coreaudiod`.
- **Core Audio logs**:
  ```bash
  log stream --predicate 'process == "coreaudiod" OR process == "Core Audio Driver Service"'
  ```
- **Wi-Fi not found**: on the iPhone, allow **Local Network** access for the app (Settings > Privacy & Security > Local Network). Both devices must be on the same network, and the network must allow local discovery (Bonjour).
- **No sound from the iPhone**: check the iPhone volume and the output in Zoom. Check that the iPhone is not in silent or Focus mode with audio blocked.
- **Mac microphone prompt**: if the Mac app asks for microphone access, allow it in System Settings > Privacy & Security > Microphone.

## Known limits

- Latency: about 40-60 ms over USB, 60-120 ms over Wi-Fi. Fine for calls, not for music production.
- One iPhone at a time.
- iPhone only in v1. The wire protocol is open for other phones later.
