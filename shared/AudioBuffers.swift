// PCMRing: single-producer/single-consumer float ring, safe to read/write from a real-time audio thread
//          (RT side uses os_unfair_lock_trylock and never blocks; on contention it outputs silence / drops).
// JitterBuffer: reorders decoded 20 ms frames by seq; non-RT only.
import Foundation
import os

public final class PCMRing {
    public let capacity: Int
    private let buf: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var readPos = 0
    private var count = 0

    public init(capacity: Int) {
        self.capacity = capacity
        buf = .allocate(capacity: capacity); buf.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
    }
    deinit { buf.deallocate(); lock.deallocate() }

    /// Samples currently stored (approximate when called without the lock held).
    public var available: Int { count }

    /// Writes `n` samples; if full, oldest samples are overwritten. `realtime`: never block (drops on contention).
    @discardableResult
    public func write(_ src: UnsafePointer<Float>, count n: Int, realtime: Bool = false) -> Bool {
        if realtime { guard os_unfair_lock_trylock(lock) else { return false } } else { os_unfair_lock_lock(lock) }
        defer { os_unfair_lock_unlock(lock) }
        var n = n, s = src
        if n > capacity { s = src + (n - capacity); n = capacity }
        let overflow = max(0, count + n - capacity)
        if overflow > 0 { readPos = (readPos + overflow) % capacity; count -= overflow }
        var w = (readPos + count) % capacity
        var left = n
        while left > 0 {
            let chunk = min(left, capacity - w)
            (buf + w).update(from: s + (n - left), count: chunk)
            w = (w + chunk) % capacity; left -= chunk
        }
        count += n
        return true
    }

    /// Reads up to `n` samples into dst; zero-fills the rest. Returns samples actually read.
    @discardableResult
    public func read(into dst: UnsafeMutablePointer<Float>, count n: Int, realtime: Bool = false) -> Int {
        if realtime {
            guard os_unfair_lock_trylock(lock) else { dst.update(repeating: 0, count: n); return 0 }
        } else { os_unfair_lock_lock(lock) }
        defer { os_unfair_lock_unlock(lock) }
        let take = min(n, count)
        var left = take
        while left > 0 {
            let chunk = min(left, capacity - readPos)
            (dst + (take - left)).update(from: buf + readPos, count: chunk)
            readPos = (readPos + chunk) % capacity; left -= chunk
        }
        count -= take
        if take < n { (dst + take).update(repeating: 0, count: n - take) }
        return take
    }

    public func clear() { os_unfair_lock_lock(lock); readPos = 0; count = 0; os_unfair_lock_unlock(lock) }

    @discardableResult
    public func write(_ samples: [Float]) -> Bool {
        samples.withUnsafeBufferPointer { $0.isEmpty ? true : write($0.baseAddress!, count: $0.count) }
    }
}

/// Adaptive-ish jitter buffer for 20 ms frames. Not thread-safe: use from one queue.
public final class JitterBuffer {
    public enum Output { case frame([Float]), missing, empty }

    public var targetDepth: Int            // frames to hold before starting (3 = 60 ms)
    public var maxDepth: Int
    /// Clock in milliseconds. Injectable so tests can drive time.
    public var clock: () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    /// After this long with no insert, held frames are played even if fewer than targetDepth
    /// (the tail of a talk-spurt that ended before the buffer primed).
    public static let tailHoldMs: Double = 60
    private var frames: [UInt16: [Float]] = [:]
    private var nextSeq: UInt16?
    private var primed = false
    private var lastInsertMs: Double?

    public init(targetDepth: Int = 3, maxDepth: Int = 10) {
        self.targetDepth = targetDepth; self.maxDepth = maxDepth
    }

    public func insert(seq: UInt16, samples: [Float]) {
        if let n = nextSeq, Int16(bitPattern: seq &- n) < 0 { return } // late, already played
        frames[seq] = samples
        lastInsertMs = clock()
        if nextSeq == nil { nextSeq = seq }
        if frames.count > maxDepth { // too far behind: jump to the oldest we hold
            nextSeq = frames.keys.min { Int16(bitPattern: $0 &- nextSeq!) < Int16(bitPattern: $1 &- nextSeq!) }
            while frames.count > targetDepth, let n = nextSeq { frames[n] = nil; nextSeq = n &+ 1 }
        }
    }

    public func pop() -> Output {
        guard var n = nextSeq else { return .empty }
        if !primed {
            // Re-prime at targetDepth, or play a short tail once no frame has arrived for tailHoldMs.
            let stalled = !frames.isEmpty && lastInsertMs.map { clock() - $0 >= JitterBuffer.tailHoldMs } == true
            guard frames.count >= targetDepth || stalled else { return .empty }
            primed = true
            // After an underrun the held frames may start far ahead of nextSeq (lost packets). Jump to them
            // instead of emitting one .missing per lost frame and staying behind live.
            if let oldest = frames.keys.min(by: { Int16(bitPattern: $0 &- n) < Int16(bitPattern: $1 &- n) }),
               Int16(bitPattern: oldest &- n) > Int16(targetDepth) {
                n = oldest
                nextSeq = oldest
            }
        }
        if let f = frames.removeValue(forKey: n) { nextSeq = n &+ 1; return .frame(f) }
        if frames.isEmpty { primed = false; return .empty } // underrun: re-buffer
        nextSeq = n &+ 1
        return .missing
    }

    /// Next frame to play: the buffered frame, `silence` for a missing one, or nil when not ready.
    public func next(silence: [Float]) -> [Float]? {
        switch pop() {
        case .frame(let f): return f
        case .missing: return silence
        case .empty: return nil
        }
    }

    public func reset() { frames.removeAll(); nextSeq = nil; primed = false; lastInsertMs = nil }
}
