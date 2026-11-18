// Clock-drift compensation for one audio stream. Two pure pieces, no clocks of their own:
//   DriftController: smooths the playout depth (EMA ~5 s) and turns its error into a rate correction,
//                    clamped to +-300 ppm (PI: proportional + integral, both clamped).
//   DriftResampler:  linear-interpolation resampler between a jitter-frame FIFO and an output ring.
//                    Real-time safe in the sense that it never allocates: all storage is allocated in init.
import Foundation

public struct DriftController {
    public static let maxPPM = 300.0
    static let kp = 200.0          // ppm per frame of depth error
    static let ki = 0.5            // ppm per (frame * second) of accumulated error (critically damped with kp)
    static let tauSeconds = 5.0    // depth EMA time constant
    static let controlPeriodS = 1.0

    /// Rate correction in ppm. Positive = consume input faster (the buffer is too deep).
    public private(set) var ppm = 0.0
    public private(set) var setpoint: Double
    private var smoothed: Double?
    private var lastSampleMs: UInt32 = 0
    private var lastControlMs: UInt32 = 0
    private var integral = 0.0

    public init(setpoint: Double) { self.setpoint = setpoint }

    /// New target depth: the EMA restarts from the next sample. The integral is kept.
    public mutating func retarget(_ s: Double) {
        setpoint = s
        smoothed = nil
    }

    /// Full reset (new session, or the buffer is not playing): rate back to 0.
    public mutating func restart() {
        smoothed = nil
        integral = 0
        ppm = 0
    }

    /// Call every tick. `enabled` false (not primed, or refilling) pauses the EMA and the control law.
    public mutating func update(depth: Double, nowMs: UInt32, enabled: Bool) {
        guard enabled else { smoothed = nil; return }
        guard let s = smoothed else {
            smoothed = depth; lastSampleMs = nowMs; lastControlMs = nowMs
            return
        }
        let dt = max(0, Double(Int32(bitPattern: nowMs &- lastSampleMs))) / 1000
        lastSampleMs = nowMs
        smoothed = s + (depth - s) * (dt / (DriftController.tauSeconds + dt))
        let since = Double(Int32(bitPattern: nowMs &- lastControlMs)) / 1000
        if since >= DriftController.controlPeriodS {
            lastControlMs = nowMs
            control(dt: since)
        }
    }

    private mutating func control(dt: Double) {
        let e = (smoothed ?? setpoint) - setpoint
        let lim = DriftController.maxPPM
        integral = min(max(integral + DriftController.ki * e * dt, -lim), lim)
        ppm = min(max(DriftController.kp * e + integral, -lim), lim)
    }
}

public final class DriftResampler {
    public let channels: Int
    /// Input capacity in sample frames (one sample frame = `channels` floats).
    public let capacity: Int
    private let buf: UnsafeMutablePointer<Float>
    private var head = 0
    private var count = 0            // buffered input sample frames
    private var phase = 0.0          // read position past `head`, in input sample frames, [0, 1) between calls
    public private(set) var ppm = 0.0

    public init(channels: Int, capacity: Int) {
        self.channels = channels
        self.capacity = capacity
        buf = .allocate(capacity: capacity * channels)
        buf.initialize(repeating: 0, count: capacity * channels)
    }
    deinit { buf.deallocate() }

    public func setPPM(_ p: Double) {
        ppm = min(max(p, -DriftController.maxPPM), DriftController.maxPPM)
    }

    /// Input sample frames not yet consumed (fractional).
    public var buffered: Double { Double(count) - phase }

    public func reset() { head = 0; count = 0; phase = 0 }

    /// Appends `n` interleaved sample frames. If the FIFO is full, the oldest frames are dropped.
    public func push(_ src: UnsafePointer<Float>, frames n: Int) {
        for i in 0..<n {
            if count == capacity { head = (head + 1) % capacity; count -= 1; phase = 0 }
            let w = (head + count) % capacity
            (buf + w * channels).update(from: src + i * channels, count: channels)
            count += 1
        }
    }

    /// True when `n` output frames can be produced now (enough input for the interpolation).
    public func canProduce(_ n: Int) -> Bool {
        guard n > 0 else { return true }
        let last = phase + Double(n - 1) * (1 + ppm * 1e-6)
        return Int(last) + 1 < count
    }

    /// Writes `n` interleaved output frames at the rate (1 + ppm) and consumes the matching input.
    /// Linear interpolation: output is continuous, and the rate changes never click.
    /// Returns false (writes nothing) when `canProduce(n)` is false.
    @discardableResult
    public func produce(into dst: UnsafeMutablePointer<Float>, frames n: Int) -> Bool {
        guard canProduce(n) else { return false }
        let s = 1 + ppm * 1e-6
        for k in 0..<n {
            let pos = phase + Double(k) * s
            let i = Int(pos)
            let f = Float(pos - Double(i))
            let a = buf + ((head + i) % capacity) * channels
            let b = buf + ((head + i + 1) % capacity) * channels
            for c in 0..<channels { dst[k * channels + c] = a[c] + f * (b[c] - a[c]) }
        }
        let end = phase + Double(n) * s
        let consumed = Int(end)
        head = (head + consumed) % capacity
        count -= consumed
        phase = end - Double(consumed)
        return true
    }
}
