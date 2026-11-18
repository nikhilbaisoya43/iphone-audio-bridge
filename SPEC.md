# iPhone Audio Bridge: Spec + Plan (v0.1, 2026-11-18)

## 1. Kya aur kyun (What / Why)
Wired earphones wala iPhone, Mac pe ek normal **"iPhone Speaker & Mic"** device ban jaaye (Control Center, System Settings, Zoom, Meet sab mein). User ko Terminal ya IP address kabhi nahi chhoona.

**v1 scope:** sirf iPhone (Android baad mein; wire protocol open rakhenge). Wi-Fi + USB cable.

**User flow:**
1. `.pkg` double-click → driver + helper install, coreaudiod restart, helper login item ban jaata hai.
2. iPhone app khole → list mein Mac dikhe (Wi-Fi) ya cable laga ho to turant → **Connect**.
3. Mac pe "iPhone Speaker & Mic" Sound menu mein aa jaaye. Disconnect → device gayab.
4. Mac ki volume keys → phone pe awaaz kam/zyada.

## 2. Prompt se design mein badlaav (kyun)
| Prompt mein | Asal mein kya karenge | Kyun |
|---|---|---|
| POSIX shm ring buffer | **Loopback**: driver 2 devices deta hai, public `iPhone Speaker & Mic` + hidden `iPhone Bridge (Internal)`. Ring buffers driver ke andar; helper hidden device ko normal CoreAudio se padhta/likhta hai | macOS 12+ pe driver sandboxed process mein chalta hai, `shm_open` block hota hai. BlackHole wala proven tareeka |
| `JackIsConnected` se hide | Helper hidden device pe ek **custom property `conn`** set karta hai → driver public device ko `AddDevice`/`RemoveDevice` karta hai | JackIsConnected se device Sound menu se hide nahi hota; device list badalne se hi hota hai |
| Driver volume helper ko forward kare | Public device pe `VolumeControl` (libASPL). Helper `AudioObjectAddPropertyListener` se `VolumeScalar` sunta hai → phone ko bhejta hai. Driver khud awaaz attenuate nahi karta | Volume keys apne aap kaam karte hain jab device pe volume control ho; IPC ki zarurat nahi |
| Phone system volume set kare | Phone app apne mixer ka gain set karega | iOS apps system volume set nahi kar sakte |
| PeerTalk (UDP) | USB pe **usbmuxd TCP** (chhota Swift client, PeerTalk jaisa protocol, koi ObjC dependency nahi). Wi-Fi pe UDP | usbmux sirf TCP deta hai; cable pe TCP ka latency fark nahi padta |
| libopus | Apple ka built-in **Opus** (`AVAudioConverter`, `kAudioFormatOpus`) dono taraf | Koi C dependency nahi, App Store safe |
| `.allowBluetooth` | `.playAndRecord` + `.voiceChat` + `inputNode.setVoiceProcessingEnabled(true)` (AEC + noise suppression) | AVAudioEngine pe AEC sirf voice processing on karne se lagta hai; wired route automatic |
| 10–20ms latency | **Frames** 20ms, par **end-to-end** realistic: USB ~40–60ms, Wi-Fi ~60–120ms (jitter buffer) | Meetings ke liye theek (Bluetooth AirPods ~150ms+); 20ms end-to-end possible nahi |

## 3. Architecture
```
Zoom/Meet ──play──▶ [iPhone Speaker & Mic] ─ring A─▶ [Bridge(Internal) input] ──▶ MacAudioBridge.app
Zoom/Meet ◀─record─ [iPhone Speaker & Mic] ◀─ring B─ [Bridge(Internal) output] ◀── MacAudioBridge.app
                                                                                      │ Opus 48k/20ms
                                                         Wi-Fi: UDP (Bonjour _iphoneaudio._udp)
                                                         USB:   TCP via usbmuxd (port 47800 on phone)
                                                                                      ▼
                                                                         iPhoneAudioClient (iOS)
                                                                AVAudioEngine + voice processing
```
**Wire protocol (v1, dono transports):** 12-byte header `magic 'IAB1' | type u8 | flags u8 | seq u16 | ts u32` + payload.
Types: `hello`(device name, version), `audio`(1 Opus packet), `volume`(float32), `ping/pong`, `bye`. TCP pe extra 2-byte length prefix.
Jitter buffer: adaptive 40–100ms, packet loss pe Opus PLC.

## 4. Folder structure
```
iphone-audio-bridge/
  SPEC.md  README.md  project.yml (XcodeGen)
  driver/       CMakeLists.txt, Info.plist.in, src/{Plugin,BridgeDevice,RingBuffer,ConnProperty}.{h,cpp}
  shared/       Protocol.swift, OpusCodec.swift, JitterBuffer.swift   (Mac + iOS dono)
  mac-helper/   App.swift, MenuBarView.swift, DeviceIO.swift (hidden device I/O), WiFiTransport.swift,
                USBMux.swift, Session.swift, VolumeSync.swift, Info.plist
  ios-client/   App.swift, ContentView.swift, AudioEngine.swift, Browser.swift, USBListener.swift,
                Session.swift, Info.plist
  installer/    build_pkg.sh, scripts/postinstall, Distribution.xml
```

## 5. Acceptance criteria (pass/fail)
- [ ] `cmake --build` se `iPhoneAudio.driver` bane, koi warning-as-error nahi.
- [ ] Install ke baad `system_profiler SPAudioDataType` mein public device **sirf connect hone pe** dikhe.
- [ ] Zoom mein output + input dono mein "iPhone Speaker & Mic" select ho sake, awaaz dono taraf.
- [ ] Mac volume keys → phone pe awaaz badle (≤200ms).
- [ ] iPhone lock karne ke 10 min baad bhi stream chale.
- [ ] USB cable pe bina Wi-Fi ke kaam kare.
- [ ] `build_pkg.sh` ek `.pkg` de; install pe coreaudiod restart ho.
- [ ] CLAUDE.md wala grep checklist (no `sleep(` in RT/audio path) 0 results.

**Laptop pe main kya verify kar sakta hoon:** C++ driver build + Swift compile (`xcodebuild build`). **Nahi kar sakta:** asli iPhone pe audio, Zoom test, notarization: ye aap karoge.

## 6. Tasks (order)
1. Driver: libASPL (FetchContent), 2 devices, ring buffers, custom `conn` property, volume control. Build verify.
2. shared/: protocol, Opus codec, jitter buffer.
3. Mac helper: hidden device I/O, Bonjour UDP, usbmux client, volume sync, menu bar UI, login item (SMAppService).
4. iOS app: browser, USB listener, audio engine (voice processing, background), minimal UI.
5. Installer: `pkgbuild` + `productbuild`, postinstall `launchctl kickstart -k system/com.apple.audio.coreaudiod`.
6. README: build + test steps, signing.

## 7. Aapko chahiye honge
- Xcode 15+, `brew install cmake xcodegen`.
- Apple Developer account ($99) agar `.pkg` bina Gatekeeper warning ke chahiye (Developer ID Application + Installer certs + notarize). Bina iske: right-click → Open se install hoga.
- iPhone pe app chalane ke liye free Apple ID se bhi sideload ho jaata hai (7 din valid).

## 8. Open questions
- Helper ka naam/bundle id: `com.<aapka>.MacAudioBridge`? (default: `com.hasslefree.iphoneaudio.*`)
- Ek saath ek hi phone (v1) theek hai?
