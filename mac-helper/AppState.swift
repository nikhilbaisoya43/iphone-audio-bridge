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
/// @Published setters are guarded so a value is published only when it changes.
final class AppState: ObservableObject {
    @Published private(set) var connection: ConnectionInfo?
    @Published private(set) var driverInstalled: Bool
    @Published private(set) var launchAtLogin = false
    /// The login item is registered but waits for approval in System Settings → Login Items.
    @Published private(set) var loginNeedsApproval = false
    @Published private(set) var latencyChoice: LatencyChoice
    /// Effective profile while a session is active, nil otherwise.
    @Published private(set) var profile: LatencyProfile?
    /// A Mac app reads the iPhone mic (driver 'mius'). Only meaningful while a session is active.
    @Published private(set) var micNeeded = false
    /// Mac audio is really going to the iPhone: pcmo returned frames recently (property path),
    /// or the IOProc runs (fallback). Not merely "the public device is running".
    @Published private(set) var sendingAudio = false
    /// The session runs on the old-driver IOProc fallback (driver lacks 'pcmo'/'pcmi').
    @Published private(set) var usingFallback = false
    /// The user pressed Disconnect: no new sessions (Wi-Fi or USB) until Reconnect or a cable re-attach.
    @Published private(set) var userDisconnected = false

    private let deviceIO = DeviceIO()
    private let volume = VolumeSync()
    private let wifi = WiFiTransport()
    private let usb = USBMux()
    private let modePolicy = ModePolicy()
    private var modeTimer: DispatchSourceTimer?
    private var session: Session?

    init() {
        driverInstalled = DeviceIO.internalDeviceID() != nil
        // First launch: start at login by default (user can turn it off in the menu).
        if !UserDefaults.standard.bool(forKey: "didAutoRegisterLogin") {
            UserDefaults.standard.set(true, forKey: "didAutoRegisterLogin")
            do {
                try SMAppService.mainApp.register()
            } catch {
                usbLog.error("first-launch login item register failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        latencyChoice = modePolicy.choice
        refreshLoginItem()

        volume.onChange = { [weak self] v in self?.session?.sendVolume(v) }
        deviceIO.watchDevices { [weak self] in self?.devicesChanged() }
        deviceIO.onIORunning = { [weak self] on in self?.setSendingAudio(on) }   // fallback path only
        volume.refresh()

        wifi.onPeer = { [weak self] peer in self?.installWiFi(peer) }
        wifi.start()

        usb.onTransport = { [weak self] t, _ in self?.installUSB(t) }
        usb.onAttached = { [weak self] in self?.clearUserDisconnect() }   // main queue
        usb.setDriverMissing(!driverInstalled)
        usb.start()
    }

    var statusLine: String {
        if !driverInstalled { return "Driver not installed" }
        if userDisconnected { return "Disconnected" }
        guard let c = connection else { return "Waiting for iPhone…" }
        var s = "Connected to \(c.name) via \(c.kind)"
        if let r = c.rttMs { s += ", RTT \(r) ms" }
        return s
    }

    /// Menu bar symbol. Priority: driver missing, no session, mic in use, connected.
    var menuIconName: String {
        if !driverInstalled { return "exclamationmark.triangle" }
        if connection == nil { return "iphone.slash" }
        if micNeeded { return "mic.fill" }
        return "iphone.radiowaves.left.and.right"
    }

    // MARK: - User actions

    /// Ends the session (bye delivered before close) and refuses new ones until `reconnect()` or a cable re-attach.
    func disconnect() {
        userDisconnected = true
        usb.setPaused(true)     // stays paused until Reconnect or the cable is re-attached
        if let s = session { endSession(s, sendBye: true) }
    }

    func reconnect() {
        userDisconnected = false
        usb.setPaused(false)
    }

    /// Mode picker. Takes effect at once while a session is active.
    func setLatencyChoice(_ c: LatencyChoice) {
        modePolicy.choice = c
        latencyChoice = c
        modeTick()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            usbLog.error("launch at login \(on ? "register" : "unregister") failed: \(error.localizedDescription, privacy: .public)")
        }
        refreshLoginItem()
    }

    /// Re-reads the login-item state from SMAppService. The menu calls this when it opens and after a toggle.
    func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        let enabled = status == .enabled
        if launchAtLogin != enabled { launchAtLogin = enabled }
        let approval = status == .requiresApproval
        if loginNeedsApproval != approval { loginNeedsApproval = approval }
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
        // A hello from a transport that already closed is stale (B5).
        if let h = t as? HelperTransport, h.isClosed { return }
        usbLog.info("hello via \(t.kind, privacy: .public), busy: \(self.session != nil), disconnected: \(self.userDisconnected)")
        guard !userDisconnected, driverInstalled else {
            refuse(t)
            return
        }
        if let s = session {
            // B2: the same phone came back (same name), or the current session has been silent for 1.5 s.
            // A USB session is not displaced by a Wi-Fi hello with the same name (USB wins).
            let sameName = p.helloName != nil && p.helloName == connection?.name
            let silent = s.secondsSinceReceive > 1.5
            guard silent || (sameName && s.transport.kind != "USB") else {
                refuse(t)
                return
            }
            usbLog.info("hello replaces session (silent: \(silent, privacy: .public), sameName: \(sameName, privacy: .public))")
            endSession(s, sendBye: false)
        }
        startSession(t, remoteName: p.helloName)
    }

    /// Sends `.bye` (bounded wait) and drops the peer.
    private func refuse(_ t: Transport) {
        deliverBye(t)
        t.close()
    }

    private func startUSB(_ t: StreamTransport) {
        guard driverInstalled, !userDisconnected else {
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
            if self.connection?.rttMs != ms { self.connection?.rttMs = ms }
        }
        s.onRemoteName = { [weak self] sess, name in
            guard let self = self, self.session === sess else { return }
            if self.connection?.name != name { self.connection?.name = name }
        }
        s.onSpeakerFlow = { [weak self] sess, on in
            guard let self = self, self.session === sess else { return }
            self.setSendingAudio(on)
        }
        let initial = modePolicy.begin()
        guard s.start(profile: initial, micNeeded: modePolicy.micNeeded) else {
            refuse(t)
            return
        }
        session = s
        usingFallback = s.usesIOProcFallback
        connection = ConnectionInfo(name: remoteName ?? "iPhone", kind: t.kind, rttMs: nil)
        profile = initial
        setMicNeeded(modePolicy.micNeeded)
        deviceIO.setDriverLatency(frames: initial.driverLatencyFrames)
        startModeTimer()
        usbLog.info("session start via \(t.kind, privacy: .public)")
        usbLog.info("profile -> \(initial.label.lowercased(), privacy: .public)")
    }

    private func endSession(_ s: Session, sendBye: Bool) {
        usbLog.info("session end (bye: \(sendBye))")
        if session === s {
            session = nil
            connection = nil
            profile = nil
            setMicNeeded(false)
            setSendingAudio(false)
            usingFallback = false
            stopModeTimer()
            deviceIO.setDriverLatency(frames: LatencyProfile.call.driverLatencyFrames)
        }
        s.stop(sendBye: sendBye)
    }

    /// Reconnect or a cable re-attach: new sessions are allowed again (main queue).
    private func clearUserDisconnect() {
        if userDisconnected { userDisconnected = false }
    }

    private func setMicNeeded(_ on: Bool) {
        if micNeeded != on { micNeeded = on }
    }

    private func setSendingAudio(_ on: Bool) {
        if sendingAudio != on { sendingAudio = on }
    }

    // MARK: - Mode (Auto latency), main queue

    /// Polls the driver's 'mius' every 500 ms while a session is active. A DispatchSource on the
    /// main queue keeps firing while the menu is open (a run-loop Timer would pause).
    private func startModeTimer() {
        stopModeTimer()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.modeTick() }
        modeTimer = t
        t.resume()
    }

    private func stopModeTimer() {
        modeTimer?.cancel()
        modeTimer = nil
    }

    private func modeTick() {
        guard let s = session else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let change = modePolicy.evaluate(inputActive: deviceIO.publicInputActive(), now: now)
        setMicNeeded(modePolicy.micNeeded)
        guard change.any else { return }
        let p = modePolicy.effective
        if change.profile {
            profile = p
            deviceIO.setDriverLatency(frames: p.driverLatencyFrames)
            usbLog.info("profile -> \(p.label.lowercased(), privacy: .public)")
        }
        if change.mic {
            usbLog.info("iPhone mic needed -> \(self.micNeeded, privacy: .public)")
        }
        s.setMode(p, micNeeded: modePolicy.micNeeded)
    }

    private func transportClosed(_ oid: ObjectIdentifier) {
        guard let s = session, ObjectIdentifier(s.transport as AnyObject) == oid else { return }
        endSession(s, sendBye: false)
    }

    private func devicesChanged() {
        let internalID = DeviceIO.internalDeviceID()
        let installed = internalID != nil
        if driverInstalled != installed { driverInstalled = installed }
        usb.setDriverMissing(!installed)
        volume.refresh()
        deviceIO.devicesChanged()
        guard let s = session else { return }
        if !installed {
            endSession(s, sendBye: false)
        } else if s.captureDevice != internalID {
            // The driver's internal device was replaced: the session's captured device is gone. The phone reconnects.
            usbLog.info("internal device changed, ending session")
            endSession(s, sendBye: true)
        }
    }
}
