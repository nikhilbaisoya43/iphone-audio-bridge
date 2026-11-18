// Receive side of one audio stream: packets in, decoded frames out, in order.
//   receive():  packet -> jitter buffer (+ RFC 3550 arrival jitter for the adaptive target)
//   nextFrame(): jitter pop, decode, concealment on a loss, fade-in on recovery
//   fill():     (speaker) frames -> drift resampler -> output ring, keeping ~60 ms queued
//   tick():     adaptive target and drift control, once per session tick
// Concealment: the Opus decoder's own PLC for the 1st lost frame and the 2nd (gain 1, then 0.5 fade),
// silence from the 3rd lost frame on; the envelope ramps across each concealed frame, so there are no steps
// at frame edges. A real frame after a loss fades in over 5 ms. PCM16 streams (no codec) repeat the last frame.
// Not thread-safe: use from one queue.
import Foundation

public final class Playout {
    public static let fadeInFrames = 240            // 5 ms at 48 kHz
    public static let maxPrefillFrames = 3         // speaker ring kept at up to ~60 ms (never more than the target)
    static let outageMs: UInt32 = 200              // no packets this long: re-prime on the next arrival

    public let channels: Int
    /// Speaker path: resample to the drift-corrected rate. Mic path: the pacer reads `ppm`.
    public let driftCorrection: Bool
    public private(set) var jitter: JitterBuffer
    public private(set) var drift: DriftController
    private let decoder: OpusDecoder?
    private var resampler: DriftResampler?
    private var delay: AdaptiveDelay?
    private var lossStreak = 0                      // consecutive lost frames before the current one
    private var lastGain: Float = 1                 // gain at the end of the last output frame
    private var lastWasOpus = false
    private var hasLast = false
    private let fixedMaxDepth: Int                  // maxDepth given at init; used when the target is fixed
    private var lastArrivalMs: UInt32?
    private var lastRingFrames = 0.0                // output ring level seen at the last fill, in frames
    private let frameFloats: Int
    private let lastGood: UnsafeMutablePointer<Float>
    private let work: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>

    /// driftCorrection: the speaker path resamples through DriftResampler; the mic path only exposes `ppm`.
    public init(channels: Int, decoder: OpusDecoder?, driftCorrection: Bool, targetDepth: Int, maxDepth: Int) {
        self.channels = channels
        self.decoder = decoder
        self.driftCorrection = driftCorrection
        fixedMaxDepth = maxDepth
        jitter = JitterBuffer(targetDepth: targetDepth, maxDepth: maxDepth)
        jitter.autoRePrime = false
        drift = DriftController(setpoint: Double(targetDepth))
        frameFloats = IAB.frameSamples * channels
        lastGood = .allocate(capacity: frameFloats); lastGood.initialize(repeating: 0, count: frameFloats)
        work = .allocate(capacity: frameFloats); work.initialize(repeating: 0, count: frameFloats)
        scratch = .allocate(capacity: frameFloats); scratch.initialize(repeating: 0, count: frameFloats)
        if driftCorrection {
            resampler = DriftResampler(channels: channels, capacity: IAB.frameSamples * 4)
        }
        jitter.decode = { [weak self] p in
            guard let self = self else { return nil }
            self.lastWasOpus = p.flags & PacketFlags.pcm16 == 0
            return decodeAudio(p, channels: self.channels, decoder: self.decoder)
        }
    }

    deinit {
        lastGood.deallocate(); work.deallocate(); scratch.deallocate()
    }

    /// Current drift correction, ppm (0 when not running).
    public var ppm: Double { drift.ppm }

    /// Target depth in frames (the jitter target, and the adaptive value when adaptive).
    public var targetFrames: Int { jitter.targetDepth }

    /// Buffered audio in frames: jitter buffer + resampler + output ring. At steady state this equals the target.
    public var depthFrames: Double {
        Double(jitter.heldCount) + (resampler?.buffered ?? 0) / Double(IAB.frameSamples) + lastRingFrames
    }

    /// Speaker path: adaptive target within `range`, starting at `startFrames`. Re-primes the buffer.
    public func configure(range: ClosedRange<Int>, startFrames: Int, nowMs: UInt32) {
        let d = AdaptiveDelay(range: range, start: startFrames, nowMs: nowMs)
        delay = d
        jitter.reset()
        resampler?.reset()
        setTarget(d.frames)
    }

    /// Fixed target (mic path, or a speaker path without adaptation).
    public func setFixedTarget(_ n: Int) {
        delay = nil
        jitter.reset()
        resampler?.reset()
        setTarget(n)
    }

    public func reset() {
        jitter.reset()
        resampler?.reset()
        drift.restart()
        lossStreak = 0; lastGain = 1; hasLast = false
    }

    private func setTarget(_ n: Int) {
        if jitter.targetDepth != n { jitter.setTargetDepth(n) } // lowers drop frames, raises hold
        jitter.maxDepth = delay == nil ? fixedMaxDepth : 2 * n + 5
        drift.retarget(Double(n))
    }

    /// Audio packets only. Other types are ignored.
    public func receive(_ p: Packet, nowMs: UInt32) {
        guard p.type == .audio else { return }
        lastArrivalMs = nowMs
        jitter.insert(seq: p.seq, packet: p)
        if let n = delay?.onPacket(ts: p.ts, arrivalMs: nowMs) { setTarget(n) }
    }

    /// Once per session tick: adaptive target (lowering), drift control.
    /// Returns the new target in frames when the adaptive target changed.
    @discardableResult
    public func tick(nowMs: UInt32) -> Int? {
        var changed: Int?
        if jitter.primed, jitter.heldCount == 0, let last = lastArrivalMs, nowMs &- last >= Playout.outageMs {
            jitter.rePrime()                        // outage (or a silent talk-spurt): wait for the target again
        }
        if let n = delay?.tick(nowMs: nowMs) { setTarget(n); changed = n }
        if driftCorrection {
            drift.update(depth: depthFrames, nowMs: nowMs, enabled: jitter.primed && !jitter.holding)
            resampler?.setPPM(drift.ppm)
        }
        return changed
    }

    /// Next frame: decoded, concealed, or nil when the buffer is not ready (underrun).
    public func nextFrame() -> [Float]? {
        switch jitter.pop() {
        case .empty:
            return nil
        case .frame(let f):
            guard f.count == frameFloats else { return nil }
            f.withUnsafeBufferPointer { work.update(from: $0.baseAddress!, count: frameFloats) }
            if lossStreak > 0 {
                // Recovery: ramp from the gain the concealment ended at to 1 over 5 ms. After a single
                // concealed frame that is 1 (no dip); after a silent burst it starts from silence.
                let n = min(Playout.fadeInFrames, IAB.frameSamples)
                for i in 0..<n {
                    let g = lastGain + (1 - lastGain) * Float(i + 1) / Float(Playout.fadeInFrames)
                    for c in 0..<channels { work[i * channels + c] *= g }
                }
                lossStreak = 0
            }
            lastGain = 1
            lastGood.update(from: work, count: frameFloats)   // the real frame, before any fade, for repeat-concealment
            hasLast = true
            return Array(UnsafeBufferPointer(start: work, count: frameFloats))
        case .missing:
            var ok = false
            if lastWasOpus, let dec = decoder {
                ok = dec.conceal(into: work)
            }
            if !ok {
                if hasLast { work.update(from: lastGood, count: frameFloats) }
                else { work.update(repeating: 0, count: frameFloats) }
            }
            let g0 = Playout.gain(lossStreak), g1 = Playout.gain(lossStreak + 1)
            lossStreak += 1
            lastGain = g1
            return conceal(from: g0, to: g1)
        }
    }

    /// Gain per consecutive loss: 1, 1, 0.5, then silence.
    static func gain(_ lossIndex: Int) -> Float {
        switch lossIndex {
        case 0, 1: return 1
        case 2: return 0.5
        default: return 0
        }
    }

    /// Applies the gain envelope from `g0` (frame start) to `g1` (frame end) to `work`, returns the frame.
    private func conceal(from g0: Float, to g1: Float) -> [Float] {
        let n = IAB.frameSamples
        for i in 0..<n {
            let g = g0 + (g1 - g0) * Float(i + 1) / Float(n)
            for c in 0..<channels { work[i * channels + c] *= g }
        }
        return Array(UnsafeBufferPointer(start: work, count: frameFloats))
    }

    /// Speaker path: fills `ring` up to min(target, 3) frames (60 ms at most). With drift correction,
    /// frames pass through the resampler.
    public func fill(into ring: PCMRing) {
        defer { lastRingFrames = Double(ring.available) / Double(frameFloats) }
        let threshold = frameFloats * min(max(targetFrames, 1), Playout.maxPrefillFrames)
        guard let rs = resampler else {
            while ring.available < threshold, let f = nextFrame() {
                f.withUnsafeBufferPointer { _ = ring.write($0.baseAddress!, count: frameFloats) }
            }
            return
        }
        while ring.available < threshold {
            if !rs.canProduce(IAB.frameSamples) {
                guard let f = nextFrame() else { break }
                f.withUnsafeBufferPointer { rs.push($0.baseAddress!, frames: IAB.frameSamples) }
                continue
            }
            rs.produce(into: scratch, frames: IAB.frameSamples)
            _ = ring.write(scratch, count: frameFloats)
        }
    }
}
