// Adaptive playout delay for the phone's speaker path. Pure logic, no clocks: callers pass wrapping UInt32 ms
// (iabNowMs() values). Arrival jitter is the RFC 3550 interarrival estimate, D = (R_i - R_j) - (S_i - S_j),
// J += (|D| - J) / 16, using the packet `ts` as the sender clock S.
// Target: raised at once when the wanted depth exceeds the current one (within one packet of a spike).
// Lowered one frame at a time, at most once per second, and only after 10 s with no spike.
import Foundation

public struct DelayRange {
    public let frames: ClosedRange<Int>      // 20 ms frames
    public static let call = DelayRange(frames: 2...8)      // 40...160 ms
    public static let music = DelayRange(frames: 10...40)   // 200...800 ms
}

public struct AdaptiveDelay {
    public static let frameMs = 20.0
    static let stableMs: UInt32 = 10_000
    static let lowerEveryMs: UInt32 = 1_000
    static let spikeMs = 15.0
    static let peakTauS = 10.0

    public let range: ClosedRange<Int>
    /// Current target in frames.
    public private(set) var frames: Int
    /// RFC 3550 smoothed interarrival jitter, ms.
    public private(set) var jitterMs = 0.0
    private var peakMs = 0.0
    private var lastArrival: UInt32?
    private var lastTs: UInt32?
    private var lastNow: UInt32
    private var lastSpike: UInt32
    private var lastLower: UInt32

    public init(range: ClosedRange<Int>, start: Int, nowMs: UInt32) {
        self.range = range
        frames = min(max(start, range.lowerBound), range.upperBound)
        lastNow = nowMs; lastSpike = nowMs; lastLower = nowMs
    }

    /// Wanted depth: enough to absorb the jitter seen recently (3 x RFC jitter or the decaying peak) plus one frame.
    public var wantedFrames: Int {
        let ms = max(3 * jitterMs, peakMs) + AdaptiveDelay.frameMs
        return min(max(Int((ms / AdaptiveDelay.frameMs).rounded(.up)), range.lowerBound), range.upperBound)
    }

    /// Feeds one audio packet. Returns the new target when it was raised.
    public mutating func onPacket(ts: UInt32, arrivalMs: UInt32) -> Int? {
        decayPeak(to: arrivalMs)
        if let la = lastArrival, let lt = lastTs {
            let d = abs(Double(Int32(bitPattern: arrivalMs &- la)) - Double(Int32(bitPattern: ts &- lt)))
            jitterMs += (d - jitterMs) / 16
            peakMs = max(peakMs, d)
            if d > AdaptiveDelay.spikeMs { lastSpike = arrivalMs }
        }
        lastArrival = arrivalMs
        lastTs = ts
        let w = wantedFrames
        guard w > frames else { return nil }
        frames = w
        lastSpike = arrivalMs          // no lowering until 10 s after this raise
        return frames
    }

    /// Called every tick. Returns the new target when it was lowered by one frame.
    public mutating func tick(nowMs: UInt32) -> Int? {
        decayPeak(to: nowMs)
        guard wantedFrames < frames,
              nowMs &- lastSpike >= AdaptiveDelay.stableMs,
              nowMs &- lastLower >= AdaptiveDelay.lowerEveryMs else { return nil }
        frames -= 1
        lastLower = nowMs
        return frames
    }

    private mutating func decayPeak(to now: UInt32) {
        let dt = max(0, Double(Int32(bitPattern: now &- lastNow))) / 1000
        lastNow = now
        peakMs *= exp(-dt / AdaptiveDelay.peakTauS)
    }
}
