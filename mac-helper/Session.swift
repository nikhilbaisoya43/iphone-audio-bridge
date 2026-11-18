import CoreAudio
import Foundation

/// One active bridge session over a Transport.
/// start/stop/sendVolume are called from the main queue. Timer, codecs, jitter buffer and seq live on `q`.
final class Session {
    let transport: Transport
    var onEnd: ((Session, String) -> Void)?          // main queue; fired once when the remote ends or times out
    var onRTT: ((Session, Int) -> Void)?             // main queue
    var onRemoteName: ((Session, String) -> Void)?   // main queue

    private let deviceIO: DeviceIO
    private let q = DispatchQueue(label: "session.tick", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var stopped = false                      // guarded by q
    private var ended = false                        // guarded by q
    private var encoder: OpusEncoder?                // guarded by q; nil -> PCM16
    private var decoder: OpusDecoder?                // guarded by q; nil -> incoming Opus is dropped
    private var profile: LatencyProfile = .music     // guarded by q
    private let jitter = JitterBuffer(targetDepth: 3, maxDepth: 10)
    private var link = LinkKeeper(now: 0, pingImmediately: true)   // guarded by q
    private var seq: UInt16 = 0
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: IAB.frameSamples * IAB.speakerChannels)
    private let silence = [Float](repeating: 0, count: IAB.frameSamples)
    /// Property transport ('pcmo'/'pcmi'). nil = old driver: the IOProc fallback moves the audio instead.
    private var propAudio: PropertyAudio?            // guarded by q
    private var micNeeded = false                    // guarded by q
    private var micPacer = MicPacer()                // guarded by q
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

    /// Sets up codecs and the tick timer, then shows the public device (conn=1) and sends hello and the mode.
    /// Audio moves through PropertyAudio; the old IOProc is used only when the driver lacks the properties.
    func start(profile: LatencyProfile, micNeeded: Bool) -> Bool {
        let pa = PropertyAudio(internalDevice: DeviceIO.internalDeviceID() ?? AudioObjectID(kAudioObjectUnknown))
        usesIOProcFallback = pa == nil
        if pa == nil && !Session.loggedFallback {
            Session.loggedFallback = true
            usbLog.error("driver lacks pcmo/pcmi, using IOProc fallback")
        }
        deviceIO.speakerRing.clear()
        deviceIO.micRing.clear()
        q.sync {
            encoder = OpusEncoder(channels: IAB.speakerChannels, bitRate: profile.bitRate)
            decoder = OpusDecoder(channels: IAB.micChannels)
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

    /// Idempotent. `sendBye` tells the remote before the transport closes.
    func stop(sendBye: Bool) {
        let first: Bool = q.sync { () -> Bool in
            if stopped { return false }
            stopped = true
            timer?.cancel()
            timer = nil
            if sendBye { transport.send(.bye) }
            jitter.reset()
            encoder = nil
            decoder = nil
            propAudio = nil
            return true
        }
        guard first else { return }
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
        q.async { [self] in self.process(p) }
    }

    // MARK: - Private (q)

    private func process(_ p: Packet) {
        guard !stopped else { return }
        link.heard(at: iabNowMs())
        switch p.type {
        case .audio:
            if let f = decodeAudio(p, channels: IAB.micChannels, decoder: decoder) {
                jitter.insert(seq: p.seq, samples: f)
            }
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
        }
    }

    private func tick() {
        guard !stopped else { return }
        let now = iabNowMs()
        // Uplink, property path: drain Mac audio from the driver, only while the public device runs (+ tail).
        if let pa = propAudio, deviceIO.speakerGate.isOpen(now: ProcessInfo.processInfo.systemUptime) {
            pa.pullSpeaker(into: deviceIO.speakerRing)
        }
        sendSpeakerFrames()
        if let pa = propAudio {
            pushMicFrames(to: pa, now: now)
        } else {
            fillMicRingFromJitter()
        }
        if let ts = link.pingIfDue(at: now) {
            transport.send(.ping(ts: ts))
        }
        if link.isSilent(at: now) {
            report("timeout")
        }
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

    /// Downlink, property path: push jitter frames to the driver at the nominal rate.
    /// Only while the Mac apps read the iPhone mic; otherwise the pacer just resets.
    private func pushMicFrames(to pa: PropertyAudio, now: UInt32) {
        for _ in 0..<micPacer.framesDue(nowMs: now, enabled: micNeeded) {
            guard let f = jitter.next(silence: silence) else { continue }
            pa.pushMic(f)
        }
    }

    /// Downlink, fallback: jitter buffer -> micRing, keeping ~60 ms queued (read by the IOProc).
    private func fillMicRingFromJitter() {
        while deviceIO.micRing.available < IAB.frameSamples * 3, let f = jitter.next(silence: silence) {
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
