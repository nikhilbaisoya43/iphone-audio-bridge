import Combine
import Foundation
import ServiceManagement

struct PairingPrompt: Equatable {
    let code: String
    let peerName: String
}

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
    /// A session with the now-playing capability is up (the panel shows the media-key permission line when needed).
    @Published private(set) var nowPlayingActive = false
    /// Accessibility is granted, so media keys can drive apps other than Music and Spotify.
    @Published private(set) var mediaKeysTrusted = NowPlaying.mediaKeysTrusted
    /// Permission rows in the panel. Re-read when the panel opens (refreshPermissions), never polled.
    @Published private(set) var notificationStatus: PermissionStatus = .unknown
    @Published private(set) var musicAutomation: PermissionStatus = .unknown
    @Published private(set) var spotifyAutomation: PermissionStatus = .unknown
    @Published private(set) var micStatus: PermissionStatus = .unknown
    /// Stored choice for Mac apps' mic (Ask / iPhone / This Mac). Applies at each session start.
    @Published private(set) var micChoice: MicChoice
    /// Stored choice for playback (iPhone / This Mac).
    @Published private(set) var speakerChoice: SpeakerChoice
    /// The session is waiting for the user's Yes / No on the mic question (panel card and notification).
    @Published private(set) var micQuestion = false

    private let deviceIO = DeviceIO()
    private let volume = VolumeSync()
    private let wifi = WiFiTransport()
    private let usb = USBMux()
    private let modePolicy = ModePolicy()
    private let nowPlaying = NowPlaying()
    private let systemDefaults = SystemDefaults()
    private let micNotifier = MicQuestionNotifier()
    private var modeTimer: DispatchSourceTimer?
    private var session: Session?
    /// Link (handshake + sealed transport) that the active session runs on, and its paired phone.
    private var sessionLink: MacLink?
    private var sessionPeerID: Data?
    /// Every raw transport that is still handshaking or running a session, keyed by its transport identity.
    private var links: [ObjectIdentifier: MacLink] = [:]
    private var pairingLink: MacLink?
    private let pairings: PairingStore = KeychainPairingStore()
    /// nil when the Keychain identity could not be created: pairing and secure sessions are then off.
    private let identityKey: X25519Private?
    /// The code the user checks against the iPhone. Allow / Deny answer it.
    @Published private(set) var pairingPrompt: PairingPrompt?
    @Published private(set) var pairedPeers: [PairedPeer] = []
    /// Last pairing or security message for the menu (e.g. "Paired with …", "iPhone app is outdated").
    @Published private(set) var notice: String?

    init() {
        identityKey = try? KeychainIdentityStore().identity()
        pairedPeers = pairings.allPeers()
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
        micChoice = UserDefaults.standard.string(forKey: "micChoice").flatMap(MicChoice.init(rawValue:)) ?? .ask
        speakerChoice = UserDefaults.standard.string(forKey: "speakerChoice").flatMap(SpeakerChoice.init(rawValue:)) ?? .iPhone
        micNotifier.install()
        micNotifier.onAnswer = { [weak self] useiPhone in self?.answerMicQuestion(useiPhone: useiPhone, remember: false) }
        refreshLoginItem()

        volume.onChange = { [weak self] v in self?.session?.sendVolume(v) }
        deviceIO.watchDevices { [weak self] in self?.devicesChanged() }
        nowPlaying.volumeAvailable = { [weak self] in self?.volume.isSettable ?? false }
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

    /// Re-reads the Accessibility state. The panel calls this when it opens.
    func refreshPermissions() {
        let trusted = NowPlaying.mediaKeysTrusted
        if mediaKeysTrusted != trusted {
            mediaKeysTrusted = trusted
            nowPlaying.accessibilityChanged()     // window titles start (or stop) for generic audio
        }
        let mic = MacPermissions.microphone()
        if micStatus != mic { micStatus = mic }
        MacPermissions.notifications { [weak self] st in
            guard let self, self.notificationStatus != st else { return }
            self.notificationStatus = st
        }
        MacPermissions.automation { [weak self] music, spotify in
            guard let self else { return }
            if self.musicAutomation != music { self.musicAutomation = music }
            if self.spotifyAutomation != spotify { self.spotifyAutomation = spotify }
        }
    }

    /// Permission buttons in the panel: the system prompt only on tap, then the row is re-read.
    func requestNotifications() { MacPermissions.requestNotifications { [weak self] in self?.refreshPermissions() } }
    func requestMicrophone() { MacPermissions.requestMicrophone { [weak self] in self?.refreshPermissions() } }
    func requestAutomation(_ bundleID: String) {
        MacPermissions.requestAutomation(bundleID) { [weak self] in self?.refreshPermissions() }
    }

    /// Mic for Mac apps / Speaker choices. Saved at once; a running session applies them now.
    func setMicChoice(_ c: MicChoice) {
        UserDefaults.standard.set(c.rawValue, forKey: "micChoice")
        micChoice = c
        systemDefaults.setChoices(mic: c, speaker: speakerChoice)
        refreshMicQuestion()
    }

    func setSpeakerChoice(_ c: SpeakerChoice) {
        UserDefaults.standard.set(c.rawValue, forKey: "speakerChoice")
        speakerChoice = c
        systemDefaults.setChoices(mic: micChoice, speaker: c)
    }

    /// Yes = iPhone mic, No = this Mac's mic. `remember` stores the answer as the new Mic choice.
    func answerMicQuestion(useiPhone: Bool, remember: Bool) {
        guard systemDefaults.isAsking else { return }
        let answer: MicChoice = useiPhone ? .iPhone : .thisMac
        systemDefaults.answerMic(answer)          // first: the answer must apply even though it also becomes the choice
        if remember {
            UserDefaults.standard.set(answer.rawValue, forKey: "micChoice")
            micChoice = answer
        }
        micNotifier.clear()
        refreshMicQuestion()
    }

    private func refreshMicQuestion() {
        let asking = systemDefaults.isAsking
        if micQuestion != asking { micQuestion = asking }
    }

    /// Opens the system prompt for Accessibility (media keys).
    func requestMediaKeysAccess() {
        NowPlaying.requestMediaKeysAccess()
        refreshPermissions()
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
        peer.onClose = { [weak self] in
            DispatchQueue.main.async { self?.transportClosed(oid) }
        }
        attach(peer)
    }

    /// Runs on the usbmux queue, before the stream's read thread starts.
    private func installUSB(_ t: StreamTransport) {
        let oid = ObjectIdentifier(t)
        t.onClose = { [weak self] in
            self?.usb.connectionClosed(oid)
            DispatchQueue.main.async { self?.transportClosed(oid) }
        }
        attach(t)
    }

    /// Every raw transport gets its own MacLink (pairing + handshake). Its packets hop to main here.
    /// Runs before the transport starts delivering.
    private func attach(_ raw: HelperTransport) {
        let oid = ObjectIdentifier(raw)
        guard let identity = identityKey else {
            notice = "Keychain unavailable: iPhone pairing is off."
            raw.close()
            return
        }
        let name = Host.current().localizedName ?? "Mac"
        let link = MacLink(raw: raw, handshake: MacHandshake(identity: identity, pairings: pairings, name: name))
        links[oid] = link
        link.onEvent = { [weak self] l, e in self?.linkEvent(oid, l, e) }
        raw.onPacket = { [weak self] p in
            DispatchQueue.main.async { self?.linkPacket(oid, p) }
        }
    }

    // MARK: - Main-queue logic

    private func linkPacket(_ oid: ObjectIdentifier, _ p: Packet) {
        links[oid]?.receive(p, now: ProcessInfo.processInfo.systemUptime)
    }

    /// Packets of an established session (already opened by SecureTransport).
    private func sessionPacket(_ oid: ObjectIdentifier, _ p: Packet) {
        guard let s = session, let l = links[oid], l === sessionLink else { return }
        s.receive(p)
    }

    private func linkEvent(_ oid: ObjectIdentifier, _ link: MacLink, _ e: LinkEvent) {
        switch e {
        case .send, .pairingCode:
            break   // .send was already written by MacLink; .pairingCode is phone-only
        case .pairingPrompt(let code, let name):
            pairingLink = link
            pairingPrompt = PairingPrompt(code: code, peerName: name)
            notice = nil
            // An unanswered prompt expires on the handshake's own 60 s window.
            DispatchQueue.main.asyncAfter(deadline: .now() + Secure.pairingWindow + 1) { [weak self, weak link] in
                guard let self = self, let l = link, l === self.pairingLink else { return }
                l.tick(now: ProcessInfo.processInfo.systemUptime)
            }
        case .pairingEnded(let reason):
            notice = reason
            if link === pairingLink { clearPairing() }
            deliverBye(link.raw)     // the pairResult before it is already written; bye tells the phone we are done
            link.raw.close()
        case .established(_, let peer, let paired):
            if link === pairingLink { clearPairing() }
            if paired {
                notice = "Paired with \(peer.name)"
                refreshPaired()
            }
            guard let secure = link.secure else { return }
            secure.onPacket = { [weak self] p in self?.sessionPacket(oid, p) }
            adopt(link, secure, peer: peer)
        case .versionMismatch(let v):
            notice = "iPhone app is a different version (v\(v)). Update the iPhone app."
        case .legacyPeer:
            notice = "iPhone app is outdated — update it"
            deliverBye(link.raw)
            link.raw.close()
        case .failed(let msg):
            notice = msg
            link.raw.close()
        }
    }

    /// The handshake succeeded: applies the one-session rules (USB wins; a silent or same-phone session is replaced).
    private func adopt(_ link: MacLink, _ secure: SecureTransport, peer: PairedPeer) {
        guard driverInstalled, !userDisconnected else {
            refuse(secure)
            return
        }
        if let s = session {
            if secure.kind == "USB" {
                guard s.transport.kind != "USB" else { refuse(secure); return }
                endSession(s, sendBye: true)   // USB wins over Wi-Fi
            } else {
                // B2: the same phone came back, or the current session has been silent for 1.5 s.
                // A USB session is not displaced by a Wi-Fi session with the same phone.
                let sameDevice = peer.id == sessionPeerID
                let silent = s.secondsSinceReceive > 1.5
                guard silent || (sameDevice && s.transport.kind != "USB") else {
                    refuse(secure)
                    return
                }
                usbLog.info("session replaced (silent: \(silent, privacy: .public), same phone: \(sameDevice, privacy: .public))")
                endSession(s, sendBye: false)
            }
        }
        startSession(secure, remoteName: peer.name, nowPlayingCapable: secure.session.peerCaps & IAB.capNowPlaying != 0)
        if let s = session, s.transport === secure {
            sessionLink = link
            sessionPeerID = peer.id
        }
    }

    /// Sends `.bye` (bounded wait) and drops the peer.
    private func refuse(_ t: Transport) {
        deliverBye(t)
        t.close()
    }

    // MARK: - Pairing actions (main queue)

    func decidePairing(_ allow: Bool) {
        guard let l = pairingLink else { return }
        l.decide(allow: allow, now: ProcessInfo.processInfo.systemUptime)
    }

    /// Removes a paired iPhone. Its session, if running, ends (bye first).
    func forget(_ peer: PairedPeer) {
        pairings.remove(id: peer.id)
        refreshPaired()
        if sessionPeerID == peer.id, let s = session { endSession(s, sendBye: true) }
        notice = "Forgot \(peer.name)"
    }

    /// Mac-side display name for a paired iPhone (iOS only reports "iPhone"). Kept until that phone pairs again.
    func renamePeer(_ peer: PairedPeer, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != peer.name else { return }
        var renamed = peer
        renamed.name = trimmed
        pairings.save(renamed)
        refreshPaired()
    }

    private func clearPairing() {
        pairingLink = nil
        pairingPrompt = nil
    }

    private func refreshPaired() {
        pairedPeers = pairings.allPeers()
    }

    private func startSession(_ t: Transport, remoteName: String?, nowPlayingCapable: Bool) {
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
        s.onMediaCommand = { [weak self] sess, p in
            guard let self = self, self.session === sess, let cmd = p.mediaCommandValue else { return }
            usbLog.info("mediaCommand received: \(String(describing: cmd), privacy: .public)")
            if case .setVolume(let level) = cmd {
                self.volume.set(Float(level))
            } else {
                self.nowPlaying.handle(cmd)
            }
        }
        // Remembers the system defaults before the public device is shown (s.start shows it).
        systemDefaults.begin(mic: micChoice, speaker: speakerChoice)
        let initial = modePolicy.begin()
        guard s.start(profile: initial, micNeeded: modePolicy.micNeeded) else {
            systemDefaults.end()
            refuse(t)
            return
        }
        refreshMicQuestion()
        if systemDefaults.isAsking {
            micNotifier.ask(deviceName: remoteName ?? "iPhone")
        }
        session = s
        usingFallback = s.usesIOProcFallback
        connection = ConnectionInfo(name: remoteName ?? "iPhone", kind: t.kind, rttMs: nil)
        profile = initial
        setMicNeeded(modePolicy.micNeeded)
        deviceIO.setDriverLatency(frames: initial.driverLatencyFrames)
        startModeTimer()
        if nowPlayingCapable {
            nowPlaying.start(sendingAudio: sendingAudio) { [weak s] p in s?.transport.send(p) }
            setNowPlayingActive(true)
        }
        usbLog.info("session start via \(t.kind, privacy: .public)")
        usbLog.info("profile -> \(initial.label.lowercased(), privacy: .public)")
    }

    private func endSession(_ s: Session, sendBye: Bool) {
        usbLog.info("session end (bye: \(sendBye))")
        if session === s {
            session = nil
            sessionLink = nil
            sessionPeerID = nil
            connection = nil
            profile = nil
            setMicNeeded(false)
            setSendingAudio(false)
            usingFallback = false
            systemDefaults.end()          // before the public device goes away (s.stop)
            micNotifier.clear()
            refreshMicQuestion()
            nowPlaying.stop()
            setNowPlayingActive(false)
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
        nowPlaying.setSendingAudio(on)
    }

    private func setNowPlayingActive(_ on: Bool) {
        if nowPlayingActive != on { nowPlayingActive = on }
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
        guard let l = links.removeValue(forKey: oid) else { return }
        if l === pairingLink { clearPairing() }
        if l === sessionLink, let s = session { endSession(s, sendBye: false) }
    }

    private func devicesChanged() {
        let internalID = DeviceIO.internalDeviceID()
        let installed = internalID != nil
        if driverInstalled != installed { driverInstalled = installed }
        usb.setDriverMissing(!installed)
        volume.refresh()
        deviceIO.devicesChanged()
        systemDefaults.devicesChanged()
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
