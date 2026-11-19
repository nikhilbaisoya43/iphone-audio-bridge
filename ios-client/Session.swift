// One connection to a Mac: handshake, mic encode/send, speaker jitter-buffer/decode, ping/RTT, timeout.
// Everything here runs on `queue` (serial, user-interactive). UI state is published on the main queue.
import Combine
import Foundation
import UIKit

final class Session: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case streaming
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var macName: String?
    @Published private(set) var kind: String?
    @Published private(set) var rttMs: Int?
    @Published private(set) var volume: Float = 1
    @Published private(set) var lastError: String?
    /// Mac-chosen latency profile, e.g. "Call (60 ms)". nil until the Mac sends one.
    @Published private(set) var modeLabel: String?
    /// The Mac's current media (nil when none). `.stopped` hides the card.
    @Published private(set) var nowPlaying: NowPlayingInfo?
    @Published private(set) var nowPlayingArtwork: UIImage?
    /// When `nowPlaying` arrived on this phone: the card and the lock screen count elapsed time from here.
    @Published private(set) var nowPlayingAt = Date()

    let audio = AudioEngine()
    /// Lock screen and Control Center for the Mac's media. Main queue.
    let nowPlayingCenter = NowPlayingCenter()
    /// Serial queue shared with the transports so all callbacks are serialized with session state.
    let queue = DispatchQueue(label: "iab.session", qos: .userInteractive)

    private var transport: Transport?
    private var timer: DispatchSourceTimer?
    private var live = false
    private var encoder: OpusEncoder?
    /// Mac -> phone stream: decode, jitter buffer, concealment, adaptive target, drift-corrected resampling.
    private var playout: Playout?
    private var modeName: String?           // "Call" / "Music" from the Mac's .mode
    private var macProfile: UInt8?          // last .mode profile and start buffer, to tell a real change from a repeat
    private var macStartMs: Int?
    private var link = LinkKeeper(now: 0, pingImmediately: false)
    private var micSeq: UInt16 = 0
    private var micWanted = false           // Mac says an app reads the iPhone mic: capture and send
    private var micFrame = [Float](repeating: 0, count: IAB.frameSamples)
    private var deviceName = ""
    private var macHeard = false            // any packet from the Mac in this session
    private var helloRetries = 0            // hello retransmits so far (max 5)
    private var lastHelloMs: UInt32 = 0
    private var nowPlayingCapable = false   // the Mac's secAccept/secHello caps include capNowPlaying
    private let artwork = ArtworkReceiver() // cover reassembly and its one-time re-request
    // Volume sent to the Mac: at most one setVolume per 100 ms, and the last value is always sent (queue).
    private var volumeSentMs: UInt32 = 0
    private var volumePending: Double?
    private var volumeFlush: DispatchWorkItem?
    /// When the slider last moved (main). Mac echoes that arrive while the user is still dragging are ignored.
    private var localVolumeAt = Date.distantPast

    // MARK: - Public (any thread for connect/disconnect; main for setVolume)

    /// Starts a session on `t`. A USB session is never replaced by Wi-Fi; a USB connection replaces anything.
    /// `nowPlaying`: the Mac advertised the now-playing capability in its handshake.
    func connect(_ t: Transport, macName name: String?, nowPlaying: Bool = false) {
        queue.async {
            if let current = self.transport {
                if current.kind == "USB" && t.kind != "USB" {
                    t.close()
                    self.ui { self.lastError = "USB is connected; Wi-Fi ignored" }
                    return
                }
                self.teardown(sendBye: true)
            }
            self.begin(t, macName: name, nowPlaying: nowPlaying)
        }
    }

    /// Any thread. A now-playing command for the Mac (ignored unless the session has the capability).
    func sendMediaCommand(_ cmd: MediaCommand) {
        queue.async {
            guard self.nowPlayingCapable else { return }
            self.transport?.send(.mediaCommand(cmd))
        }
    }

    func disconnect() {
        queue.async { self.teardown(sendBye: true) }
    }

    /// Main queue. Sets the local gain at once and sends the level to the Mac (throttled, see sendVolume).
    /// The Mac applies it to its output volume and echoes .volume, which then sets the gain as well.
    func setVolume(_ v: Float) {
        volume = v
        audio.gain = v
        localVolumeAt = Date()
        nowPlayingCenter.setVolume(v)
        queue.async { self.sendVolume(Double(v)) }
    }

    // MARK: - Session lifecycle (queue only)

    private func begin(_ t: Transport, macName name: String?, nowPlaying: Bool) {
        transport = t
        live = false
        nowPlayingCapable = nowPlaying
        artwork.reset()
        link = LinkKeeper(now: iabNowMs(), pingImmediately: false)
        t.onPacket = { [weak self] p in self?.handle(p) }
        t.onClose = { [weak self, weak t] in
            guard let self = self, let t = t, self.transport === t else { return }
            self.teardown(sendBye: false)
            self.ui { self.lastError = "\(t.kind) link closed" }
        }

        encoder = OpusEncoder(channels: IAB.micChannels)
        let pl = Playout(channels: IAB.speakerChannels, decoder: OpusDecoder(channels: IAB.speakerChannels),
                         driftCorrection: true, targetDepth: 3, maxDepth: 10)
        pl.configure(range: DelayRange.call.frames, startFrames: 3, nowMs: iabNowMs())
        playout = pl
        macProfile = nil
        macStartMs = nil
        modeName = nil
        micSeq = 0
        micWanted = false                   // until the Mac's first .mode says otherwise
        audio.speakerRing.clear()
        audio.micRing.clear()

        let kindName = t.kind
        ui {
            self.phase = .connecting
            self.kind = kindName
            self.macName = name
            self.rttMs = nil
            self.lastError = nil
            self.audio.start()
            if nowPlaying {
                self.nowPlayingCenter.activate { [weak self] cmd in self?.sendMediaCommand(cmd) }
                // Cleared in teardown, so this strong capture ends with the session.
                NowPlayingIntentRouter.handler = { action in self.lockScreen(action) }
            }
        }

        deviceName = UIDevice.current.name
        macHeard = false
        helloRetries = 0
        lastHelloMs = iabNowMs()
        t.send(.hello(name: deviceName))
        timer = makeSessionTimer(queue: queue) { [weak self] in self?.onTick() }
    }

    private func teardown(sendBye: Bool) {
        timer?.cancel()
        timer = nil
        live = false
        volumeFlush?.cancel()
        volumeFlush = nil
        volumePending = nil
        if let t = transport {
            transport = nil
            t.onPacket = nil
            t.onClose = nil
            if sendBye {
                t.send(.bye)
                // Give the bye a moment to flush before the socket is cancelled.
                queue.asyncAfter(deadline: .now() + 0.1) { t.close() }
            } else {
                t.close()
            }
        }
        encoder = nil
        playout = nil
        micWanted = false
        nowPlayingCapable = false
        artwork.reset()
        ui {
            self.audio.stop()
            self.phase = .idle
            self.macName = nil
            self.kind = nil
            self.rttMs = nil
            self.modeLabel = nil
            NowPlayingIntentRouter.handler = nil
            self.nowPlayingCenter.deactivate()
            self.nowPlaying = nil
            self.nowPlayingArtwork = nil
        }
    }

    private func markLive() {
        guard !live else { return }
        live = true
        ui { self.phase = .streaming }
    }

    // MARK: - Incoming (queue)

    private func handle(_ p: Packet) {
        macHeard = true
        link.heard(at: iabNowMs())
        switch p.type {
        case .hello:
            markLive()
            if let n = p.helloName, !n.isEmpty {
                ui { self.macName = n }
            }
        case .audio:
            markLive()
            playout?.receive(p, nowMs: iabNowMs())
        case .volume:
            if let v = p.volumeValue {
                ui {
                    // An echo of a slider move still in progress would make the slider jump back: ignore it for 0.5 s.
                    guard Date().timeIntervalSince(self.localVolumeAt) > 0.5 else { return }
                    self.volume = v
                    self.audio.gain = v
                    self.nowPlayingCenter.setVolume(v)
                }
            }
        case .ping:
            transport?.send(.pong(ts: p.ts))
        case .pong:
            // Any pong counts (no match against the last ping, unlike the Mac).
            let rtt = Int(iabNowMs() &- p.ts)
            ui { self.rttMs = rtt }
        case .mode:
            applyMode(p)
        case .bye:
            teardown(sendBye: false)
            ui { self.lastError = "Mac disconnected" }
        case .nowPlaying:
            guard nowPlayingCapable, let info = p.nowPlayingValue else { break }
            perform(artwork.expect(info.artworkID, now: ProcessInfo.processInfo.systemUptime))
            ui {
                self.nowPlaying = info
                self.nowPlayingAt = Date()
                self.nowPlayingCenter.update(info, macName: self.macName ?? "Mac",
                                             startDate: self.nowPlayingAt.addingTimeInterval(-info.elapsed))
            }
        case .artworkChunk:
            guard nowPlayingCapable, let c = p.artworkChunkValue else { break }
            perform(artwork.accept(c, now: ProcessInfo.processInfo.systemUptime))
        case .mediaCommand:
            break   // phone -> Mac only
        case .pairCommit, .pairKey, .pairReveal, .pairResult, .secHello, .secAccept, .secReject, .sealed:
            break   // handshake packets are consumed by PhoneLink before a session exists
        }
    }

    /// Main queue. A lock-screen button (Live Activity intent) lands here.
    private func lockScreen(_ action: NowPlayingAction) {
        switch action {
        case .playPause: sendMediaCommand(.toggle)
        case .next: sendMediaCommand(.next)
        case .previous: sendMediaCommand(.previous)
        case .volumeDown, .volumeUp: setVolume(NowPlayingButtons.stepped(volume, up: action == .volumeUp))
        }
    }

    /// Queue. At most one setVolume per 100 ms; a value that arrives inside the window is sent when it closes.
    private func sendVolume(_ v: Double) {
        let now = iabNowMs()
        if now &- volumeSentMs >= 100 {
            volumeSentMs = now
            volumeFlush?.cancel()
            volumeFlush = nil
            volumePending = nil
            transport?.send(.mediaCommand(.setVolume(v)))
            return
        }
        volumePending = v
        guard volumeFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushVolume() }
        volumeFlush = work
        queue.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func flushVolume() {
        volumeFlush = nil
        guard let v = volumePending else { return }
        volumePending = nil
        volumeSentMs = iabNowMs()
        transport?.send(.mediaCommand(.setVolume(v)))
    }

    /// Queue. Carries out an ArtworkReceiver decision: ask the Mac again, or show / hide the cover.
    private func perform(_ action: ArtworkReceiver.Action) {
        switch action {
        case .none:
            break
        case .request(let id):
            transport?.send(.mediaCommand(.requestArtwork(id)))
        case .show(_, let jpeg):
            let image = UIImage(data: jpeg)
            ui {
                self.nowPlayingArtwork = image
                self.nowPlayingCenter.setArtwork(image)
            }
        case .hide:
            ui {
                self.nowPlayingArtwork = nil
                self.nowPlayingCenter.setArtwork(nil)
            }
        }
    }

    private func applyMode(_ p: Packet) {
        guard let profile = p.modeProfile, let rawMs = p.modeBufferMs else { return }
        // The Mac's buffer is the starting point. The phone then adapts within the profile's range.
        // Clamp first: a bogus or hostile value must not make the target huge (or negative).
        let ms = min(max(rawMs, 20), 2000)
        // Re-prime only when the profile or the start buffer changes. The Mac also sends .mode when only
        // the mic flag changes; that must not re-prime playback.
        if profile != macProfile || ms != macStartMs {
            macProfile = profile
            macStartMs = ms
            let range = profile == 0 ? DelayRange.call : DelayRange.music
            playout?.configure(range: range.frames, startFrames: ms / 20, nowMs: iabNowMs())
        }
        // Mic: from the Mac's flag, or for older Macs (3-byte mode) the call profile.
        let need = p.modeMicNeeded ?? (profile == 0)
        micWanted = need
        modeName = profile == 0 ? "Call" : "Music"
        publishMode()
        ui { self.audio.setMicEnabled(need) }
    }

    /// Shows "Call (≈80 ms)": the buffer the phone is holding now, which the adaptive delay may change.
    private func publishMode() {
        guard let name = modeName, let pl = playout else { return }
        let text = "\(name) (≈\(pl.targetFrames * 20) ms)"
        ui { self.modeLabel = text }
    }

    // MARK: - 10 ms tick (queue)

    private func onTick() {
        guard let t = transport else { return }
        let now = iabNowMs()

        // (-1) Cover art: a cover that never completed is requested again once (see ArtworkReceiver).
        perform(artwork.tick(now: ProcessInfo.processInfo.systemUptime))

        // (0) Hello retransmit: UDP can lose the first datagram. Resend once a second until the Mac
        // sends anything (max 5 retransmits).
        if !macHeard && helloRetries < 5 && now &- lastHelloMs >= 1000 {
            helloRetries += 1
            lastHelloMs = now
            t.send(.hello(name: deviceName))
        }

        // (a) Mic -> encode -> send, one 20 ms frame per iteration. Only while the Mac wants the mic
        // (micWanted); otherwise captured audio is discarded. micSeq does not advance then, so the Mac
        // sees no seq gap and re-primes.
        if !micWanted { audio.micRing.clear() }
        while micWanted && audio.micRing.available >= IAB.frameSamples {
            _ = micFrame.withUnsafeMutableBufferPointer { buf in
                audio.micRing.read(into: buf.baseAddress!, count: IAB.frameSamples)
            }
            let packet = micFrame.withUnsafeBufferPointer {
                Packet.audioFrame($0.baseAddress!, channels: IAB.micChannels, encoder: encoder,
                                  seq: micSeq, ts: iabNowMs())
            }
            t.send(packet)
            micSeq &+= 1
        }

        // (b) Playout -> speaker ring, keeping ~60 ms queued. Adaptive target and drift control run in tick().
        if playout?.tick(nowMs: now) != nil { publishMode() }
        playout?.fill(into: audio.speakerRing)

        // (c) Keepalive and liveness.
        if let ts = link.pingIfDue(at: now) {
            t.send(.ping(ts: ts))
        }
        if link.isSilent(at: now) {
            teardown(sendBye: false)
            ui { self.lastError = "No data from Mac for 5 s" }
        }
    }

    private func ui(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
