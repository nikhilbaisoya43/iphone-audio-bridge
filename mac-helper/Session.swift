import CoreAudio
import Foundation

/// Helper-side transports (WiFiPeer, StreamTransport): a closed-state check and a bounded send,
/// so `.bye` can be written before the transport is closed.
protocol HelperTransport: Transport {
    var isClosed: Bool { get }
    /// Sends `p` and blocks the caller until it is written, or `timeout` passes. Never blocks on the main queue's work.
    func sendAndWait(_ p: Packet, timeout: TimeInterval)
}

/// Sends `.bye` and waits up to 150 ms for it to be written, so the close that follows does not drop it.
func deliverBye(_ t: Transport) {
    if let h = t as? HelperTransport {
        h.sendAndWait(.bye, timeout: 0.15)
    } else {
        t.send(.bye)
    }
}

/// One active bridge session over a Transport.
/// start/stop/sendVolume are called from the main queue. Timer, codecs, mic playout and seq live on `q`.
final class Session {
    let transport: Transport
    var onEnd: ((Session, String) -> Void)?          // main queue; fired once when the remote ends or times out
    var onRTT: ((Session, Int) -> Void)?             // main queue
    var onRemoteName: ((Session, String) -> Void)?   // main queue
    /// Main queue. True when Mac audio is actually pulled from the driver (pcmo returned frames in the last second).
    var onSpeakerFlow: ((Session, Bool) -> Void)?
    /// Main queue. A now-playing command (play, pause, next, ...) from the phone.
    var onMediaCommand: ((Session, Packet) -> Void)?

    private let deviceIO: DeviceIO
    private let q = DispatchQueue(label: "session.tick", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var stopped = false                      // guarded by q
    private var ended = false                        // guarded by q
    private var encoder: OpusEncoder?                // guarded by q; nil -> PCM16
    /// Phone -> Mac mic stream: decode, jitter buffer, concealment, drift correction for the pacer. guarded by q.
    private var mic: Playout?
    private var profile: LatencyProfile = .music     // guarded by q
    private var link = LinkKeeper(now: 0, pingImmediately: true)   // guarded by q
    private var seq: UInt16 = 0
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: IAB.frameSamples * IAB.speakerChannels)
    /// Property transport ('pcmo'/'pcmi'). nil = old driver: the IOProc fallback moves the audio instead.
    private var propAudio: PropertyAudio?            // guarded by q
    private var micNeeded = false                    // guarded by q
    private var micPacer = MicPacer()                // guarded by q
    private var lastPullUptime: TimeInterval = -.infinity   // guarded by q: last pcmo read that returned frames
    private var flowReported = false                 // guarded by q
    private let rxLock = NSLock()
    private var lastRxUptime = ProcessInfo.processInfo.systemUptime   // guarded by rxLock
    /// The internal device this session captured (AudioObjectID). Main queue.
    private(set) var captureDevice: AudioObjectID?
    /// True when the driver lacks 'pcmo'/'pcmi' and the old IOProc path runs. Main queue.
    private(set) var usesIOProcFallback = false
    private static var loggedFallback = false        // main queue (start runs there)

    init(transport: Transport, deviceIO: DeviceIO) {
        self.transport = transport
        self.deviceIO = deviceIO
    }

    deinit {
        scratch.deallocate()
    }

    /// Seconds since the transport last delivered any packet to this session. Any thread.
    var secondsSinceReceive: TimeInterval {
        rxLock.lock(); defer { rxLock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastRxUptime
    }

    /// Sets up codecs and the tick timer, then shows the public device (conn=1) and sends hello and the mode.
    /// Audio moves through PropertyAudio; the old IOProc is used only when the driver lacks the properties.
    func start(profile: LatencyProfile, micNeeded: Bool) -> Bool {
        captureDevice = DeviceIO.internalDeviceID()
        let pa = PropertyAudio(internalDevice: captureDevice ?? AudioObjectID(kAudioObjectUnknown))
        usesIOProcFallback = pa == nil
        if pa == nil && !Session.loggedFallback {
            Session.loggedFallback = true
            usbLog.error("driver lacks pcmo/pcmi, using IOProc fallback")
        }
        deviceIO.speakerRing.clear()
        deviceIO.micRing.clear()
        q.sync {
            encoder = OpusEncoder(channels: IAB.speakerChannels, bitRate: profile.bitRate)
            mic = Playout(channels: IAB.micChannels, decoder: OpusDecoder(channels: IAB.micChannels),
                          driftCorrection: true, targetDepth: 3, maxDepth: 10)
            propAudio = pa
            self.micNeeded = micNeeded
            micPacer = MicPacer()
            self.profile = profile
            link = LinkKeeper(now: iabNowMs(), pingImmediately: true)
            timer = makeSessionTimer(queue: q) { [weak self] in self?.tick() }
        }
        guard deviceIO.setConn(true) else {
            deviceIO.setConn(false)
            q.sync {
                timer?.cancel()
                timer = nil
                propAudio = nil
                stopped = true
            }
            return false
        }
        deviceIO.beginSession(ioProc: pa == nil)
        transport.send(.hello(name: Host.current().localizedName ?? "Mac"))
        transport.send(.mode(profile: profile.rawValue, bufferMs: profile.bufferMs, micNeeded: micNeeded))
        return true
    }

    /// Sends the profile (Opus bitrate and the phone's jitter target) and whether the phone mic is needed.
    /// Called when either changes.
    func setMode(_ p: LatencyProfile, micNeeded: Bool) {
        q.async { [self] in
            guard !self.stopped else { return }
            // A fresh encoder guarantees the new bitrate (AVAudioConverter may ignore a mid-stream change).
            if p != self.profile, self.encoder != nil, let fresh = OpusEncoder(channels: IAB.speakerChannels, bitRate: p.bitRate) {
                self.encoder = fresh
            }
            self.profile = p
            self.micNeeded = micNeeded
            self.transport.send(.mode(profile: p.rawValue, bufferMs: p.bufferMs, micNeeded: micNeeded))
        }
    }

    /// Idempotent. `sendBye` tells the remote before the transport closes; the bye is written
    /// (bounded wait) before close. Nothing else is sent after `stopped` is set, so the wait is race-free.
    func stop(sendBye: Bool) {
        let first: Bool = q.sync { () -> Bool in
            if stopped { return false }
            stopped = true
            timer?.cancel()
            timer = nil
            mic?.reset()
            encoder = nil
            mic = nil
            propAudio = nil
            return true
        }
        guard first else { return }
        if sendBye { deliverBye(transport) }
        deviceIO.endSession()
        deviceIO.setConn(false)
        deviceIO.speakerRing.clear()
        deviceIO.micRing.clear()
        transport.close()
    }

    func sendVolume(_ v: Float) {
        q.async { [self] in
            if !self.stopped { self.transport.send(.volume(v)) }
        }
    }

    /// Called from any thread with a packet received on the transport.
    func receive(_ p: Packet) {
        rxLock.lock()
        lastRxUptime = ProcessInfo.processInfo.systemUptime
        rxLock.unlock()
        q.async { [self] in self.process(p) }
    }

    // MARK: - Private (q)

    private func process(_ p: Packet) {
        guard !stopped else { return }
        link.heard(at: iabNowMs())
        switch p.type {
        case .audio:
            mic?.receive(p, nowMs: iabNowMs())
        case .ping:
            transport.send(.pong(ts: p.ts))
        case .pong:
            if let rtt = link.rtt(pongTs: p.ts, at: iabNowMs()) {
                onMain { s in s.onRTT?(s, rtt) }
            }
        case .hello:
            if let name = p.helloName {
                onMain { s in s.onRemoteName?(s, name) }
            }
        case .bye:
            report("bye")
        case .volume, .mode:
            break   // phone never sends volume or mode to the Mac
        case .mediaCommand:
            onMain { s in s.onMediaCommand?(s, p) }
        case .nowPlaying, .artworkChunk:
            break   // Mac -> phone only
        case .pairCommit, .pairKey, .pairReveal, .pairResult, .secHello, .secAccept, .secReject, .sealed:
            break   // handshake packets never reach a session (MacLink consumes them)
        }
    }

    private func tick() {
        guard !stopped else { return }
        let now = iabNowMs()
        let up = ProcessInfo.processInfo.systemUptime
        // Uplink, property path: drain Mac audio from the driver, only while the public device runs (+ tail).
        if let pa = propAudio, deviceIO.speakerGate.isOpen(now: up), pa.pullSpeaker(into: deviceIO.speakerRing) > 0 {
            lastPullUptime = up
        }
        reportSpeakerFlow(now: up)
        sendSpeakerFrames()
        mic?.tick(nowMs: now)           // drift control for the mic pacer
        if let pa = propAudio {
            pushMicFrames(to: pa, now: now)
        } else {
            fillMicRingFromPlayout()
        }
        if let ts = link.pingIfDue(at: now) {
            transport.send(.ping(ts: ts))
        }
        if link.isSilent(at: now) {
            report("timeout")
        }
    }

    /// Reports to the main queue when Mac audio starts or stops flowing (a pull returned frames within 1 s).
    private func reportSpeakerFlow(now: TimeInterval) {
        let flowing = now - lastPullUptime < 1.0
        guard flowing != flowReported else { return }
        flowReported = flowing
        onMain { s in s.onSpeakerFlow?(s, flowing) }
    }

    /// Uplink: Mac system audio (stereo) -> Opus (or PCM16) -> phone, one frame per loop pass.
    private func sendSpeakerFrames() {
        let n = IAB.frameSamples * IAB.speakerChannels
        while deviceIO.speakerRing.available >= n {
            deviceIO.speakerRing.read(into: scratch, count: n)
            // Silence suppression (DTX): silent frames are neither sent nor counted in seq, so the phone
            // sees contiguous seq numbers, under-runs during the gap and re-primes its jitter buffer.
            if Session.isSilent(scratch, count: n) { continue }
            transport.send(.audioFrame(scratch, channels: IAB.speakerChannels, encoder: encoder,
                                       seq: seq, ts: iabNowMs()))
            seq &+= 1
        }
    }

    /// Downlink, property path: push jitter frames to the driver. The pacer runs at the Mac's nominal rate,
    /// steered by the drift correction (+-300 ppm) so it neither starves nor overflows the phone's clock.
    /// Only while the Mac apps read the iPhone mic; otherwise the pacer just resets.
    private func pushMicFrames(to pa: PropertyAudio, now: UInt32) {
        guard let pl = mic else { return }
        for _ in 0..<micPacer.framesDue(nowMs: now, enabled: micNeeded, ppm: pl.ppm) {
            guard let f = pl.nextFrame() else { continue }
            pa.pushMic(f)
        }
    }

    /// Downlink, fallback (IOProc, no drift correction): jitter -> micRing, keeping ~60 ms queued.
    private func fillMicRingFromPlayout() {
        guard let pl = mic else { return }
        while deviceIO.micRing.available < IAB.frameSamples * 3, let f = pl.nextFrame() {
            deviceIO.micRing.write(f)
        }
    }

    /// True when every sample is below 1e-4 in magnitude (about -80 dBFS).
    private static func isSilent(_ p: UnsafeMutablePointer<Float>, count n: Int) -> Bool {
        for i in 0..<n where abs(p[i]) >= 1e-4 { return false }
        return true
    }

    private func report(_ reason: String) {
        guard !ended else { return }
        ended = true
        onMain { s in s.onEnd?(s, reason) }
    }

    private func onMain(_ body: @escaping (Session) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if let s = self { body(s) }
        }
    }
}
