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
    private var encoder: OpusEncoder?
    private var decoder: OpusDecoder?
    private var profile: LatencyProfile = .music   // guarded by q
    private let jitter = JitterBuffer(targetDepth: 3, maxDepth: 10)
    private var seq: UInt16 = 0
    private var lastRx: UInt32 = 0
    private var lastPing: UInt32 = 0
    private var pingTs: UInt32?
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
        let enc = OpusEncoder(channels: IAB.speakerChannels, bitRate: profile.bitRate)   // nil -> PCM16 fallback
        let dec = OpusDecoder(channels: IAB.micChannels)       // nil -> incoming Opus packets are dropped
        let pa = PropertyAudio(internalDevice: DeviceIO.internalDeviceID() ?? AudioObjectID(kAudioObjectUnknown))
        usesIOProcFallback = pa == nil
        if pa == nil && !Session.loggedFallback {
            Session.loggedFallback = true
            usbLog.error("driver lacks pcmo/pcmi, using IOProc fallback")
        }
        deviceIO.speakerRing.clear()
        deviceIO.micRing.clear()
        q.sync {
            encoder = enc
            decoder = dec
            propAudio = pa
            self.micNeeded = micNeeded
            micPacer = MicPacer()
            self.profile = profile
            lastRx = iabNowMs()
            lastPing = 0
            pingTs = nil
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
        let ok = deviceIO.setConn(true)
        guard ok else {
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
        lastRx = iabNowMs()
        switch p.type {
        case .audio:
            let frame: [Float]?
            if p.flags & PacketFlags.pcm16 != 0 {
                let f = PCM16.decode(p.payload)
                frame = f.count == IAB.frameSamples * IAB.micChannels ? f : nil
            } else {
                frame = decoder?.decode(p.payload)
            }
            if let f = frame { jitter.insert(seq: p.seq, samples: f) }
        case .ping:
            transport.send(.pong(ts: p.ts))
        case .pong:
            if let t = pingTs, t == p.ts {
                pingTs = nil
                let rtt = Int(iabNowMs() &- t)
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
        let frame = IAB.frameSamples
        let now = iabNowMs()

        // Uplink, property path: drain Mac audio from the driver, only while the public device runs (+ tail).
        if let pa = propAudio, deviceIO.speakerGate.isOpen(now: ProcessInfo.processInfo.systemUptime) {
            pa.pullSpeaker(into: deviceIO.speakerRing)
        }

        // Uplink: Mac system audio (stereo) -> Opus -> phone.
        let n = frame * IAB.speakerChannels
        while deviceIO.speakerRing.available >= n {
            deviceIO.speakerRing.read(into: scratch, count: n)
            // Silence suppression (DTX): silent frames are neither sent nor counted in seq, so the phone
            // sees contiguous seq numbers, under-runs during the gap and re-primes its jitter buffer.
            if Session.isSilent(scratch, count: n) { continue }
            if let enc = encoder, let data = enc.encode(scratch) {
                transport.send(.audio(seq: seq, ts: iabNowMs(), payload: data))
            } else {
                transport.send(.audio(seq: seq, ts: iabNowMs(), payload: PCM16.encode(scratch, count: n),
                                      flags: PacketFlags.pcm16))
            }
            seq &+= 1
        }

        if let pa = propAudio {
            // Downlink, property path: push jitter frames to the driver at the nominal rate.
            // Only while the Mac apps read the iPhone mic; otherwise the pacer just resets.
            let due = micPacer.framesDue(nowMs: now, enabled: micNeeded)
            for _ in 0..<due {
                switch jitter.pop() {
                case .frame(let f):
                    f.withUnsafeBufferPointer { _ = pa.pushMic($0.baseAddress!, count: f.count) }
                case .missing:
                    silence.withUnsafeBufferPointer { _ = pa.pushMic($0.baseAddress!, count: frame) }
                case .empty:
                    break
                }
            }
        } else {
            // Downlink, fallback: jitter buffer -> micRing, keeping ~60 ms queued (read by the IOProc).
            pump: while deviceIO.micRing.available < frame * 3 {
                switch jitter.pop() {
                case .frame(let f):
                    f.withUnsafeBufferPointer { _ = deviceIO.micRing.write($0.baseAddress!, count: f.count) }
                case .missing:
                    silence.withUnsafeBufferPointer { _ = deviceIO.micRing.write($0.baseAddress!, count: frame) }
                case .empty:
                    break pump
                }
            }
        }

        // Keepalive: ping every 1 s; no traffic for 5 s ends the session.
        if now &- lastPing >= 1000 {
            lastPing = now
            pingTs = now
            transport.send(.ping(ts: now))
        }
        if now &- lastRx > 5000 {
            report("timeout")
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
