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

    let audio = AudioEngine()
    /// Serial queue shared with the transports so all callbacks are serialized with session state.
    let queue = DispatchQueue(label: "iab.session", qos: .userInteractive)

    private var transport: Transport?
    private var timer: DispatchSourceTimer?
    private var tickCount = 0
    private var live = false
    private var encoder: OpusEncoder?
    private var decoder: OpusDecoder?
    private var jitter = JitterBuffer()
    private var micSeq: UInt16 = 0
    private var micWanted = false           // Mac says an app reads the iPhone mic: capture and send
    private var bufferDepth = 0             // jitter target in frames; a change re-primes the buffer
    private var lastRx: UInt32 = 0
    private var micFrame = [Float](repeating: 0, count: IAB.frameSamples)
    private let silence = [Float](repeating: 0, count: IAB.frameSamples * IAB.speakerChannels)

    // MARK: - Public (any thread for connect/disconnect; main for setVolume)

    /// Starts a session on `t`. A USB session is never replaced by Wi-Fi; a USB connection replaces anything.
    func connect(_ t: Transport, macName name: String?) {
        queue.async {
            if let current = self.transport {
                if current.kind == "USB" && t.kind != "USB" {
                    t.close()
                    self.ui { self.lastError = "USB is connected; Wi-Fi ignored" }
                    return
                }
                self.teardown(sendBye: true)
            }
            self.begin(t, macName: name)
        }
    }

    func disconnect() {
        queue.async { self.teardown(sendBye: true) }
    }

    /// Local gain only. The Mac's next .volume packet overrides it.
    func setVolume(_ v: Float) {
        volume = v
        audio.gain = v
    }

    // MARK: - Session lifecycle (queue only)

    private func begin(_ t: Transport, macName name: String?) {
        transport = t
        live = false
        lastRx = iabNowMs()
        t.onPacket = { [weak self] p in self?.handle(p) }
        t.onClose = { [weak self, weak t] in
            guard let self = self, let t = t, self.transport === t else { return }
            self.teardown(sendBye: false)
            self.ui { self.lastError = "\(t.kind) link closed" }
        }

        let enc = OpusEncoder(channels: IAB.micChannels)
        encoder = enc
        decoder = OpusDecoder(channels: IAB.speakerChannels)
        jitter.reset()
        micSeq = 0
        micWanted = false                   // until the Mac's first .mode says otherwise
        bufferDepth = 0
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
        }

        t.send(.hello(name: UIDevice.current.name))
        startTimer()
    }

    private func teardown(sendBye: Bool) {
        timer?.cancel()
        timer = nil
        live = false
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
        decoder = nil
        micWanted = false
        jitter.reset()
        ui {
            self.audio.stop()
            self.phase = .idle
            self.macName = nil
            self.kind = nil
            self.rttMs = nil
            self.modeLabel = nil
        }
    }

    private func startTimer() {
        let tm = DispatchSource.makeTimerSource(queue: queue)
        tm.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(5))
        tm.setEventHandler { [weak self] in self?.onTick() }
        timer = tm
        tm.resume()
    }

    private func markLive() {
        guard !live else { return }
        live = true
        ui { self.phase = .streaming }
    }

    // MARK: - Incoming (queue)

    private func handle(_ p: Packet) {
        lastRx = iabNowMs()
        switch p.type {
        case .hello:
            markLive()
            if let n = p.helloName, !n.isEmpty {
                ui { self.macName = n }
            }
        case .audio:
            markLive()
            let samples: [Float]?
            if (p.flags & PacketFlags.pcm16) != 0 {
                samples = PCM16.decode(p.payload)
            } else {
                samples = decoder?.decode(p.payload)
            }
            if let s = samples, s.count == IAB.frameSamples * IAB.speakerChannels {
                jitter.insert(seq: p.seq, samples: s)
            }
        case .volume:
            if let v = p.volumeValue {
                ui {
                    self.volume = v
                    self.audio.gain = v
                }
            }
        case .ping:
            transport?.send(.pong(ts: p.ts))
        case .pong:
            let rtt = Int(iabNowMs() &- p.ts)
            ui { self.rttMs = rtt }
        case .mode:
            guard let profile = p.modeProfile, let ms = p.modeBufferMs else { break }
            // Jitter target: frames to hold before playback (20 ms each), and a cap that trims
            // the buffer back to the target if it grows past it.
            let depth = max(2, ms / 20)
            // reset() re-primes at the new target. Changing targetDepth alone does nothing
            // while the buffer is already primed, so the new delay would never take effect.
            // The Mac also sends .mode when only the mic flag changes; that must not re-prime playback.
            if depth != bufferDepth {
                jitter.reset()
                jitter.targetDepth = depth
                jitter.maxDepth = depth * 2 + 5
                bufferDepth = depth
            }
            // Mic: from the Mac's flag, or for older Macs (3-byte mode) the call profile.
            let need = p.modeMicNeeded ?? (profile == 0)
            micWanted = need
            let name = profile == 0 ? "Call" : "Music"
            ui {
                self.modeLabel = "\(name) (\(ms) ms)"
                self.audio.setMicEnabled(need)
            }
        case .bye:
            teardown(sendBye: false)
            ui { self.lastError = "Mac disconnected" }
        }
    }

    // MARK: - 10 ms tick (queue)

    private func onTick() {
        guard let t = transport else { return }

        // (a) Mic -> encode -> send, one 20 ms frame per iteration. Only while the Mac wants the mic
        // (micWanted); otherwise captured audio is discarded. micSeq does not advance then, so the Mac
        // sees no seq gap and re-primes.
        if !micWanted { audio.micRing.clear() }
        while micWanted && audio.micRing.available >= IAB.frameSamples {
            _ = micFrame.withUnsafeMutableBufferPointer { buf in
                audio.micRing.read(into: buf.baseAddress!, count: IAB.frameSamples)
            }
            var payload: Data?
            var flags: UInt8 = 0
            if let enc = encoder {
                payload = micFrame.withUnsafeBufferPointer { enc.encode($0.baseAddress!) }
            }
            if payload == nil {
                // No Opus encoder (or it failed for this frame): send PCM16 and mark the packet.
                flags = PacketFlags.pcm16
                payload = micFrame.withUnsafeBufferPointer { PCM16.encode($0.baseAddress!, count: IAB.frameSamples) }
            }
            guard let data = payload else { continue }
            t.send(.audio(seq: micSeq, ts: iabNowMs(), payload: data, flags: flags))
            micSeq &+= 1
        }

        // (b) Jitter buffer -> speaker ring, keeping ~60 ms queued.
        let threshold = IAB.frameSamples * IAB.speakerChannels * 3
        drain: while audio.speakerRing.available < threshold {
            switch jitter.pop() {
            case .frame(let f):
                writeSpeaker(f)
            case .missing:
                writeSpeaker(silence)
            case .empty:
                break drain
            }
        }

        // (c) Keepalive and liveness.
        tickCount += 1
        if tickCount % 100 == 0 {          // ping about every 1 s at the 10 ms tick
            t.send(.ping(ts: iabNowMs()))
        }
        if iabNowMs() &- lastRx > 5_000 {
            teardown(sendBye: false)
            ui { self.lastError = "No data from Mac for 5 s" }
        }
    }

    private func writeSpeaker(_ f: [Float]) {
        _ = f.withUnsafeBufferPointer { audio.speakerRing.write($0.baseAddress!, count: $0.count) }
    }

    private func ui(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}
