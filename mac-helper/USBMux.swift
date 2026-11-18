import Darwin
import Foundation

// Minimal usbmuxd client (no external deps).
// Message: 16-byte little-endian header (length incl. header, version 1, type 8 = plist, tag) + XML plist.

// MARK: - Blocking fd helpers (never called on the audio thread)

func fdReadExact(_ fd: Int32, _ n: Int) -> Data? {
    var out = [UInt8](repeating: 0, count: n)
    var got = 0
    while got < n {
        let r = out.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(fd, raw.baseAddress! + got, n - got)
        }
        if r < 0 && errno == EINTR { continue }
        if r <= 0 { return nil }
        got += r
    }
    return Data(out)
}

func fdWriteAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return raw.count == 0 }
        var off = 0
        while off < raw.count {
            let w = Darwin.write(fd, base + off, raw.count - off)
            if w < 0 {
                if errno == EINTR { continue }
                return false
            }
            off += w
        }
        return true
    }
}

private func le32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)]
}

func usbSend(_ fd: Int32, _ dict: [String: Any], tag: UInt32) -> Bool {
    guard let body = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else {
        return false
    }
    var msg = Data(le32(UInt32(16 + body.count)) + le32(1) + le32(8) + le32(tag))
    msg.append(body)
    return fdWriteAll(fd, msg)
}

func usbRecv(_ fd: Int32) -> [String: Any]? {
    guard let h = fdReadExact(fd, 16) else { return nil }
    let hb = [UInt8](h)
    let len = Int(hb[0]) | Int(hb[1]) << 8 | Int(hb[2]) << 16 | Int(hb[3]) << 24
    guard len >= 16, len <= 1 << 20, let body = fdReadExact(fd, len - 16) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: body, options: [], format: nil)) as? [String: Any]
}

func usbmuxSocket() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let path = Array("/var/run/usbmuxd".utf8CString)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, c) in path.prefix(raw.count - 1).enumerated() {
            raw[i] = UInt8(bitPattern: c)
        }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
    }
    guard rc == 0 else {
        Darwin.close(fd)
        return -1
    }
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

// MARK: - Stream transport over a connected usbmux socket

/// Raw TCP stream to the iPhone app (after a successful Connect), framed with StreamFramer.
final class StreamTransport: HelperTransport {
    let kind = "USB"
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    private let fd: Int32
    private let sendQueue = DispatchQueue(label: "usb.send")
    private let stateLock = NSLock()
    private var closedFlag = false          // guarded by stateLock
    private let deframer = StreamFramer.Deframer()

    init(fd: Int32) {
        self.fd = fd   // SO_NOSIGPIPE is already set by usbmuxSocket()
    }

    /// Starts the blocking read thread. Install onPacket/onClose before calling.
    func start() {
        Thread { [self] in self.readLoop() }.start()
    }

    /// True once the reader thread has seen EOF or an error.
    var isClosed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return closedFlag
    }

    func send(_ p: Packet) {
        let data = StreamFramer.frame(p)
        sendQueue.async { [self] in
            self.stateLock.lock()
            let closed = self.closedFlag
            self.stateLock.unlock()
            if !closed { _ = fdWriteAll(self.fd, data) }
        }
    }

    /// Writes `p` on the send queue and blocks the caller until it is written, or `timeout` passes.
    func sendAndWait(_ p: Packet, timeout: TimeInterval) {
        let data = StreamFramer.frame(p)
        let done = DispatchSemaphore(value: 0)
        sendQueue.async { [self] in
            self.stateLock.lock()
            let closed = self.closedFlag
            self.stateLock.unlock()
            if !closed { _ = fdWriteAll(self.fd, data) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Wakes the reader (EOF) without closing the fd; the reader thread does the cleanup.
    func close() {
        stateLock.lock()
        defer { stateLock.unlock() }
        if !closedFlag { _ = shutdown(fd, SHUT_RDWR) }
    }

    private func readLoop() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            for p in deframer.append(Data(buf[0..<n])) {
                onPacket?(p)
            }
        }
        stateLock.lock()
        closedFlag = true
        stateLock.unlock()
        sendQueue.sync { _ = Darwin.close(fd) }   // waits for any in-flight write
        let cb = onClose
        onClose = nil
        onPacket = nil
        cb?()
    }
}

// MARK: - Connection manager

import os
let usbLog = Logger(subsystem: "com.hasslefree.iphoneaudio.helper", category: "usb")

/// Listens to usbmuxd for attached devices and connects to the iPhone app on IAB.usbPort.
/// Retries every 2 s while a device is attached and not connected. All state lives on `q`.
final class USBMux {
    /// Called on the usbmux queue once a Connect succeeds. Install handlers on the transport here;
    /// the transport's read thread is started right after this returns.
    var onTransport: ((StreamTransport, Int) -> Void)?
    /// Called on the main queue when a USB iPhone is attached (after the ConnectionType check).
    var onAttached: (() -> Void)?

    private let q = DispatchQueue(label: "usbmux")
    private var attached = Set<Int>()
    private var current: StreamTransport?
    private var connecting = false
    private var paused = false
    private var driverMissing = false

    func start() {
        q.async { self.openListen() }
    }

    /// Pauses auto-connect (user pressed Disconnect). Cleared by the next Attached event.
    func setPaused(_ p: Bool) {
        q.async {
            self.paused = p
            self.tryConnect()
        }
    }

    /// No connect attempts while the driver is missing (no session could start anyway). Resumes on `false`.
    func setDriverMissing(_ missing: Bool) {
        q.async {
            self.driverMissing = missing
            self.tryConnect()
        }
    }

    /// Called from any thread when a stream transport has closed.
    func connectionClosed(_ oid: ObjectIdentifier) {
        q.async {
            if let c = self.current, ObjectIdentifier(c) == oid { self.current = nil }
            self.retryLater()
        }
    }

    // MARK: Listen

    private func openListen() {
        let fd = usbmuxSocket()
        guard fd >= 0 else {
            retryListen()
            return
        }
        let listenMsg: [String: Any] = [
            "MessageType": "Listen",
            "ClientVersionString": "MacAudioBridge-0.1",
            "ProgName": "MacAudioBridge",
        ]
        guard usbSend(fd, listenMsg, tag: 1) else {
            Darwin.close(fd)
            retryListen()
            return
        }
        Thread { [self] in self.listenLoop(fd) }.start()
    }

    private func listenLoop(_ fd: Int32) {
        while let msg = usbRecv(fd) {
            q.async { self.handle(msg) }
        }
        Darwin.close(fd)
        q.async {
            self.attached.removeAll()
            self.retryListen()
        }
    }

    private func handle(_ msg: [String: Any]) {
        switch msg["MessageType"] as? String ?? "" {
        case "Attached":
            guard let id = (msg["DeviceID"] as? NSNumber)?.intValue else { return }
            let props = msg["Properties"] as? [String: Any]
            let connType = props?["ConnectionType"] as? String ?? "USB"
            usbLog.info("attached device \(id) type \(connType, privacy: .public)")
            guard connType == "USB" else { return }   // ignore usbmux "Network" (Wi-Fi sync) devices
            attached.insert(id)
            paused = false
            if let cb = onAttached { DispatchQueue.main.async { cb() } }
            tryConnect()
        case "Detached":
            if let id = (msg["DeviceID"] as? NSNumber)?.intValue { attached.remove(id) }
        default:
            break
        }
    }

    // MARK: Connect

    private func tryConnect() {
        guard !paused, !driverMissing, !connecting, current == nil, let id = attached.sorted().first else { return }
        connecting = true
        Thread { [self] in
            let fd = usbmuxSocket()
            var ok = false
            if fd >= 0 {
                // Never hang on the Connect reply (would leave `connecting` stuck forever).
                var tv = timeval(tv_sec: 3, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let connectMsg: [String: Any] = [
                    "MessageType": "Connect",
                    "DeviceID": id,
                    "PortNumber": Int(IAB.usbPort.bigEndian),   // htons(port), as usbmuxd expects
                ]
                if usbSend(fd, connectMsg, tag: 2),
                   let reply = usbRecv(fd),
                   (reply["Number"] as? NSNumber)?.intValue == 0 {
                    ok = true
                    var zero = timeval(tv_sec: 0, tv_usec: 0)   // stream reads block normally
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
                }
            }
            usbLog.info("connect device \(id) -> \(ok ? "ok" : "refused/failed", privacy: .public)")
            if !ok && fd >= 0 { Darwin.close(fd) }
            self.q.async { self.connectDone(id, ok ? fd : -1) }
        }.start()
    }

    private func connectDone(_ id: Int, _ fd: Int32) {
        connecting = false
        guard fd >= 0 else {
            retryLater()
            return
        }
        guard attached.contains(id), !paused else {
            Darwin.close(fd)
            return
        }
        let t = StreamTransport(fd: fd)
        current = t
        onTransport?(t, id)
        t.start()
    }

    private func retryLater() {
        q.asyncAfter(deadline: .now() + 2) { self.tryConnect() }
    }

    private func retryListen() {
        q.asyncAfter(deadline: .now() + 2) { self.openListen() }
    }
}
