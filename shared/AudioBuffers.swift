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

/// Jitter buffer for 20 ms frames, reordered by seq. Not thread-safe: use from one queue.
/// Encoded packets are decoded when popped (in playout order), so the decoder state is right for
/// packet-loss concealment. PCM frames are stored as they are.
public final class JitterBuffer {
    public enum Output { case frame([Float]), missing, empty }

    private enum Entry { case pcm([Float]), packet(Packet) }

    public var targetDepth: Int            // frames to hold before starting (3 = 60 ms)
    public var maxDepth: Int
    /// Decodes an encoded packet at pop time. nil = the frame cannot be decoded and counts as missing.
    public var decode: ((Packet) -> [Float]?)?
    /// Clock in milliseconds. Injectable so tests can drive time.
    public var clock: () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    /// After this long with no insert, held frames are played even if fewer than targetDepth
    /// (the tail of a talk-spurt that ended before the buffer primed).
    public static let tailHoldMs: Double = 60
    private var frames: [UInt16: Entry] = [:]
    private var nextSeq: UInt16?
    private(set) var primed = false
    /// After the target was raised: pops wait until the buffer refills to the new target (or stalls).
    private(set) var holding = false
    private var lastInsertMs: Double?
    /// Frames discarded to stay within maxDepth or after a target was lowered.
    public private(set) var droppedFrames = 0
    /// true (default): an empty buffer re-primes at once. false: the owner decides when to re-prime
    /// (`rePrime()`), so a steady stream that drains the buffer between packets does not underrun.
    public var autoRePrime = true

    public init(targetDepth: Int = 3, maxDepth: Int = 10) {
        self.targetDepth = targetDepth; self.maxDepth = maxDepth
    }

    /// Frames waiting in the buffer (not yet popped).
    public var heldCount: Int { frames.count }

    public func insert(seq: UInt16, samples: [Float]) { store(seq, .pcm(samples)) }

    public func insert(seq: UInt16, packet: Packet) { store(seq, .packet(packet)) }

    private func store(_ seq: UInt16, _ e: Entry) {
        if let n = nextSeq, Int16(bitPattern: seq &- n) < 0 { return } // late, already played
        frames[seq] = e
        lastInsertMs = clock()
        if nextSeq == nil { nextSeq = seq }
        if frames.count > maxDepth { // too far behind: jump to the oldest we hold
            nextSeq = frames.keys.min { Int16(bitPattern: $0 &- nextSeq!) < Int16(bitPattern: $1 &- nextSeq!) }
            while frames.count > targetDepth, let n = nextSeq { frames[n] = nil; nextSeq = n &+ 1; droppedFrames += 1 }
        }
    }

    /// Changes the target without a re-prime. Raised: pops pause until the buffer holds the new target.
    /// Lowered: the oldest frames are dropped down to the new target.
    public func setTargetDepth(_ n: Int) {
        if n > targetDepth { holding = primed } else { holding = false }
        targetDepth = n
        while frames.count > n, let s = nextSeq { frames[s] = nil; nextSeq = s &+ 1; droppedFrames += 1 }
    }

    /// Re-prime at targetDepth without dropping held frames (after an outage).
    public func rePrime() {
        primed = false
        holding = false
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
        } else if holding {
            let stalled = lastInsertMs.map { clock() - $0 >= JitterBuffer.tailHoldMs } ?? true
            if frames.count < targetDepth && !stalled { return .empty }
            holding = false
        }
        if let e = frames.removeValue(forKey: n) {
            nextSeq = n &+ 1
            if let f = materialize(e) { return .frame(f) }
            return .missing
        }
        if frames.isEmpty {
            if autoRePrime { primed = false; holding = false }   // underrun: re-buffer
            return .empty
        }
        nextSeq = n &+ 1
        return .missing
    }

    private func materialize(_ e: Entry) -> [Float]? {
        switch e {
        case .pcm(let f): return f
        case .packet(let p): return decode?(p)
        }
    }

    /// Next frame to play: the buffered frame, `silence` for a missing one, or nil when not ready.
    public func next(silence: [Float]) -> [Float]? {
        switch pop() {
        case .frame(let f): return f
        case .missing: return silence
        case .empty: return nil
        }
    }

    public func reset() {
        frames.removeAll(); nextSeq = nil; primed = false; holding = false; lastInsertMs = nil
    }
}
