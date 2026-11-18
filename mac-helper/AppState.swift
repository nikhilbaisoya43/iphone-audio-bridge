import Combine
import Foundation
import ServiceManagement

struct ConnectionInfo: Equatable {
    var name: String
    var kind: String        // "USB" or "Wi-Fi"
    var rttMs: Int?
}

/// Owns everything in the helper. All mutations happen on the main queue;
/// transports and the session hop here with DispatchQueue.main.async.
/// Only one session is active; USB is preferred over Wi-Fi.
final class AppState: ObservableObject {
    @Published private(set) var connection: ConnectionInfo?
    @Published private(set) var driverInstalled: Bool
    @Published private(set) var launchAtLogin: Bool

    private let deviceIO = DeviceIO()
    private let volume = VolumeSync()
    private let wifi = WiFiTransport()
    private let usb = USBMux()
    private var session: Session?

    init() {
        driverInstalled = DeviceIO.internalDeviceID() != nil
        launchAtLogin = SMAppService.mainApp.status == .enabled

        volume.onChange = { [weak self] v in self?.session?.sendVolume(v) }
        deviceIO.watchDevices { [weak self] in self?.devicesChanged() }
        volume.refresh()

        wifi.onPeer = { [weak self] peer in self?.installWiFi(peer) }
        wifi.start()

        usb.onTransport = { [weak self] t, _ in self?.installUSB(t) }
        usb.start()
    }

    var statusLine: String {
        if !driverInstalled { return "Driver not installed" }
        guard let c = connection else { return "Waiting for iPhone…" }
        var s = "Connected to \(c.name) via \(c.kind)"
        if let r = c.rttMs { s += ", RTT \(r) ms" }
        return s
    }

    // MARK: - User actions

    func disconnect() {
        usb.setPaused(true)     // stays paused until the cable is re-attached
        if let s = session { endSession(s, sendBye: true) }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            // Registration can fail for unsigned/unbundled builds; the toggle reflects the real state below.
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: - Transport wiring (install runs on the transport's thread; state changes go to main)

    /// Runs on the network queue, before the peer's first datagram is delivered.
    private func installWiFi(_ peer: WiFiPeer) {
        let oid = ObjectIdentifier(peer)
        peer.onPacket = { [weak self, weak peer] p in
            DispatchQueue.main.async {
                if let peer = peer { self?.handle(p, from: peer) }
            }
        }
        peer.onClose = { [weak self] in
            DispatchQueue.main.async { self?.transportClosed(oid) }
        }
    }

    /// Runs on the usbmux queue, before the stream's read thread starts.
    private func installUSB(_ t: StreamTransport) {
        let oid = ObjectIdentifier(t)
        t.onPacket = { [weak self, weak t] p in
            DispatchQueue.main.async {
                if let t = t { self?.handle(p, from: t) }
            }
        }
        t.onClose = { [weak self] in
            self?.usb.connectionClosed(oid)
            DispatchQueue.main.async { self?.transportClosed(oid) }
        }
        DispatchQueue.main.async { [weak self] in self?.startUSB(t) }
    }

    // MARK: - Main-queue logic

    private func handle(_ p: Packet, from t: Transport) {
        if let s = session, s.transport === t {
            s.receive(p)
            return
        }
        guard p.type == .hello else { return }
        usbLog.info("hello via \(t.kind, privacy: .public), busy: \(self.session != nil)")
        if session != nil || !driverInstalled {
            t.send(.bye)           // busy (or no driver): tell the phone and drop this peer
            t.close()
            return
        }
        startSession(t, remoteName: p.helloName)
    }

    private func startUSB(_ t: StreamTransport) {
        guard driverInstalled else {
            t.close()
            return
        }
        if let s = session {
            if s.transport.kind == "USB" {
                t.close()
                return
            }
            endSession(s, sendBye: true)   // USB wins over Wi-Fi
        }
        startSession(t, remoteName: nil)
    }

    private func startSession(_ t: Transport, remoteName: String?) {
        let s = Session(transport: t, deviceIO: deviceIO)
        s.onEnd = { [weak self] sess, _ in
            guard let self = self, self.session === sess else { return }
            self.endSession(sess, sendBye: false)
        }
        s.onRTT = { [weak self] sess, ms in
            guard let self = self, self.session === sess else { return }
            self.connection?.rttMs = ms
        }
        s.onRemoteName = { [weak self] sess, name in
            guard let self = self, self.session === sess else { return }
            self.connection?.name = name
        }
        guard s.start() else {
            t.send(.bye)
            t.close()
            return
        }
        session = s
        connection = ConnectionInfo(name: remoteName ?? "iPhone", kind: t.kind, rttMs: nil)
        usbLog.info("session start via \(t.kind, privacy: .public)")
    }

    private func endSession(_ s: Session, sendBye: Bool) {
        usbLog.info("session end (bye: \(sendBye))")
        if session === s {
            session = nil
            connection = nil
        }
        s.stop(sendBye: sendBye)
    }

    private func transportClosed(_ oid: ObjectIdentifier) {
        guard let s = session, ObjectIdentifier(s.transport as AnyObject) == oid else { return }
        endSession(s, sendBye: false)
    }

    private func devicesChanged() {
        driverInstalled = DeviceIO.internalDeviceID() != nil
        volume.refresh()
        if !driverInstalled, let s = session {
            endSession(s, sendBye: false)
        }
    }
}
