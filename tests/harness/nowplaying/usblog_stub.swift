// The harness compiles NowPlaying.swift without USBMux.swift, which owns the real usbLog. Same name, same subsystem.
import OSLog

let usbLog = Logger(subsystem: "com.hasslefree.iphoneaudio.helper", category: "usb")
