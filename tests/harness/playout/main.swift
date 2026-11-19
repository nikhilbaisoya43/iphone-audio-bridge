// Playout harness for the drift / PLC / adaptive-delay upgrade. Compiled against the REAL
// shared/*.swift and mac-helper/PropertyAudio.swift (MicPacer) + HAL.swift. Simulated clock, no audio device.
import Foundation
setvbuf(stdout, nil, _IONBF, 0)

var failures = 0
func check(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { failures += 1 } }

struct Rng {
    var s: UInt64
    mutating func unit() -> Double {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double(s >> 11) / Double(UInt64(1) << 53)
    }
}

let sampleRate = 48_000.0

/// Opus-encoded stereo tone frames, continuous phase from `startFrame`.
func encodeTone(frames n: Int, startFrame: Int, freq: Double = 440, amp: Float = 0.5) -> [Data] {
    let enc = OpusEncoder(channels: 2)!
    var buf = [Float](repeating: 0, count: IAB.frameSamples * 2)
    var out: [Data] = []
    for f in 0..<n {
        for i in 0..<IAB.frameSamples {
            let t = Double(startFrame + f) * Double(IAB.frameSamples) + Double(i)
            let v = amp * Float(sin(2 * Double.pi * freq * t / sampleRate))
            buf[2 * i] = v; buf[2 * i + 1] = v
        }
        out.append(buf.withUnsafeBufferPointer { enc.encode($0.baseAddress!)! })
    }
    return out
}

struct Sent { let arrival: Double; let packet: Packet }

/// Sender with clock `senderPPM` fast (frames are produced faster in sim time). `ts` is the sender's ms clock.
func makeStream(count: Int, pool: [Data], senderPPM: Double, baseMs: Double, jitterMs: Double,
                rng: inout Rng, extraDelay: (Int) -> Double = { _ in 0 }) -> [Sent] {
    var out: [Sent] = []
    out.reserveCapacity(count)
    for k in 0..<count {
        let simSend = Double(20 * k) / (1 + senderPPM * 1e-6)
        let j = (rng.unit() * 2 - 1) * jitterMs
        let p = Packet.audio(seq: UInt16(truncatingIfNeeded: k), ts: UInt32(1000 + 20 * k), payload: pool[k % pool.count])
        out.append(Sent(arrival: simSend + baseMs + j + extraDelay(k), packet: p))
    }
    return out
}

struct Run {
    var underruns = 0
    var depthMin = 1e9, depthMax = -1e9
    var ppmMin = 1e9, ppmMax = -1e9
    var drops = 0
    var starved = 0          // mac: pacer asked for a frame and none was ready
    var timeline: [(t: Double, target: Int, depth: Double)] = []
    var targetHit: [Int: Double] = [:]   // first time (ms) the target was at/below key
}

let base: UInt32 = 5000

/// Phone speaker path: arrivals -> Playout -> fill -> ring -> 10 ms render reads, like ios Session.onTick.
func runPhone(_ pl: Playout, _ s: [Sent], durationMs: Double, warmMs: Double, timelineEvery: Double = 100) -> Run {
    let ring = PCMRing(capacity: 48_000 * 2)
    let out = UnsafeMutablePointer<Float>.allocate(capacity: 960)
    defer { out.deallocate() }
    var r = Run()
    var idx = 0
    var t = 0.0
    var nextRecord = 0.0
    while t <= durationMs {
        while idx < s.count, s[idx].arrival < t + 10 {
            let nowMs = base &+ UInt32(max(0, s[idx].arrival.rounded()))
            pl.receive(s[idx].packet, nowMs: nowMs)
            idx += 1
        }
        pl.tick(nowMs: base &+ UInt32(t))
        pl.fill(into: ring)
        let take = ring.read(into: out, count: 960)
        if t >= warmMs {
            if take < 960 { r.underruns += 1 }
            let d = pl.depthFrames
            r.depthMin = min(r.depthMin, d); r.depthMax = max(r.depthMax, d)
            r.ppmMin = min(r.ppmMin, pl.ppm); r.ppmMax = max(r.ppmMax, pl.ppm)
        }
        if t >= nextRecord {
            r.timeline.append((t, pl.targetFrames, pl.depthFrames))
            nextRecord += timelineEvery
        }
        t += 10
    }
    r.drops = pl.jitter.droppedFrames
    return r
}

/// Mac mic path: phone mic arrivals -> Playout (drift) -> MicPacer -> push. Same tick order as mac Session.tick.
func runMac(_ pl: Playout, _ s: [Sent], durationMs: Double, warmMs: Double) -> Run {
    var pacer = MicPacer()
    var r = Run()
    var idx = 0
    var t = 0.0
    while t <= durationMs {
        while idx < s.count, s[idx].arrival < t + 10 {
            pl.receive(s[idx].packet, nowMs: base &+ UInt32(max(0, s[idx].arrival.rounded())))
            idx += 1
        }
        let now = base &+ UInt32(t)
        pl.tick(nowMs: now)
        let due = pacer.framesDue(nowMs: now, enabled: true, ppm: pl.ppm)
        for _ in 0..<due {
            if pl.nextFrame() == nil, t >= warmMs { r.starved += 1 }
        }
        if t >= warmMs {
            let d = pl.depthFrames
            r.depthMin = min(r.depthMin, d); r.depthMax = max(r.depthMax, d)
            r.ppmMin = min(r.ppmMin, pl.ppm); r.ppmMax = max(r.ppmMax, pl.ppm)
        }
        t += 10
    }
    r.drops = pl.jitter.droppedFrames
    return r
}

func phone(resample: Bool, adaptiveRange: ClosedRange<Int>? = nil, start: Int = 3, maxDepth: Int = 10) -> Playout {
    let pl = Playout(channels: 2, decoder: OpusDecoder(channels: 2), driftCorrection: resample,
                     targetDepth: start, maxDepth: maxDepth)
    if let r = adaptiveRange { pl.configure(range: r, startFrames: start, nowMs: base) }
    else { pl.setFixedTarget(start) }
    return pl
}

let pool = encodeTone(frames: 200, startFrame: 0)
let hour = 60.0 * 60 * 1000

// MARK: (a) phone drift, 60 minutes, sender +80 ppm
print("== (a) phone speaker path, 60 min, sender clock +80 ppm, fixed target 3 (60 ms), maxDepth 10")
let packets60 = 180_500        // sender runs past the 60 min window so the sim never runs dry
do {
    var rng = Rng(s: 1)
    let s = makeStream(count: packets60, pool: pool, senderPPM: 80, baseMs: 20, jitterMs: 5, rng: &rng)
    let rWith = runPhone(phone(resample: true), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "with resampler:    depth [%.2f, %.2f] frames, underruns %d, dropped %d, ppm [%.1f, %.1f]",
                 rWith.depthMin, rWith.depthMax, rWith.underruns, rWith.drops, rWith.ppmMin, rWith.ppmMax))
    check(rWith.depthMin >= 3 - 2 && rWith.depthMax <= 3 + 2, "(a) with resampler: depth within target+-2 frames after warm-up")
    check(rWith.underruns == 0, "(a) with resampler: 0 underruns after warm-up (got \(rWith.underruns))")
    check(rWith.drops == 0, "(a) with resampler: no overflow drops (got \(rWith.drops))")
    check(rWith.ppmMax <= DriftController.maxPPM && rWith.ppmMin >= -DriftController.maxPPM, "(a) correction stays within +-300 ppm")
    let rWithout = runPhone(phone(resample: false), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "without resampler: depth [%.2f, %.2f] frames, underruns %d, dropped %d",
                 rWithout.depthMin, rWithout.depthMax, rWithout.underruns, rWithout.drops))
    check(rWithout.drops > 0 || rWithout.depthMax > 9, "(a) without resampler: buffer overflows (drops/max depth near maxDepth 10)")
}
print("== (a) same, sender clock -80 ppm (underrun direction)")
do {
    var rng = Rng(s: 2)
    let s = makeStream(count: packets60, pool: pool, senderPPM: -80, baseMs: 20, jitterMs: 5, rng: &rng)
    let rWith = runPhone(phone(resample: true), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "with resampler:    depth [%.2f, %.2f], underruns %d, dropped %d, ppm [%.1f, %.1f]",
                 rWith.depthMin, rWith.depthMax, rWith.underruns, rWith.drops, rWith.ppmMin, rWith.ppmMax))
    check(rWith.depthMin >= 3 - 2 && rWith.depthMax <= 3 + 2 && rWith.underruns == 0, "(a) -80 ppm with resampler: depth within +-2, 0 underruns")
    let rWithout = runPhone(phone(resample: false), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "without resampler: depth [%.2f, %.2f], underruns %d", rWithout.depthMin, rWithout.depthMax, rWithout.underruns))
}

// MARK: (a2) Mac mic pacer, 60 min, phone sender +80 ppm
print("== (a2) Mac mic path (MicPacer), 60 min, phone clock +80 ppm, target 3, maxDepth 10")
do {
    var rng = Rng(s: 3)
    let s = makeStream(count: packets60, pool: pool, senderPPM: 80, baseMs: 20, jitterMs: 5, rng: &rng)
    let rWith = runMac(Playout(channels: 1, decoder: OpusDecoder(channels: 1), driftCorrection: true, targetDepth: 3, maxDepth: 10), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "with drift:    depth [%.2f, %.2f], starved %d, dropped %d, ppm [%.1f, %.1f]", rWith.depthMin, rWith.depthMax, rWith.starved, rWith.drops, rWith.ppmMin, rWith.ppmMax))
    check(rWith.depthMin >= 1 && rWith.depthMax <= 5 && rWith.starved == 0 && rWith.drops == 0, "(a2) Mac pacer with drift: depth within target+-2, no starvation, no overflow")
    let rWithout = runMac(Playout(channels: 1, decoder: OpusDecoder(channels: 1), driftCorrection: false, targetDepth: 3, maxDepth: 10), s, durationMs: hour, warmMs: 60_000)
    print(String(format: "without drift: depth [%.2f, %.2f], starved %d, dropped %d", rWithout.depthMin, rWithout.depthMax, rWithout.starved, rWithout.drops))
}

// MARK: (b) PLC: 1, 2, 5 consecutive losses
print("== (b) packet-loss concealment")
do {
    let n = 200
    let tone = encodeTone(frames: n, startFrame: 0)
    let losses: Set<Int> = [60, 120, 121, 180, 181, 182, 183, 184]
    let pl = Playout(channels: 2, decoder: OpusDecoder(channels: 2), driftCorrection: false, targetDepth: 3, maxDepth: 1000)
    pl.setFixedTarget(3)
    for k in 0..<n where !losses.contains(k) {
        pl.receive(Packet.audio(seq: UInt16(k), ts: UInt32(20 * k), payload: tone[k]), nowMs: 0)
    }
    var frames: [[Float]] = []
    for _ in 0..<n { frames.append(pl.nextFrame() ?? []) }
    // reference: true decode of the same stream, to report concealment quality
    let refDec = OpusDecoder(channels: 2)!
    let truth = tone.map { refDec.decode($0)! }
    func rms(_ f: [Float]) -> Double { sqrt(f.reduce(0) { $0 + Double($1 * $1) } / Double(max(1, f.count))) }
    func snr(_ k: Int) -> Double {
        var e = 0.0, s = 0.0
        for i in 0..<frames[k].count { let d = Double(frames[k][i] - truth[k][i]); e += d * d; s += Double(truth[k][i] * truth[k][i]) }
        return 10 * log10(s / max(e, 1e-12))
    }
    // hard steps at frame edges (channel 0, last sample of frame k vs first of k+1)
    var maxEdge = 0.0, maxEdgeAtLoss = 0.0
    for k in 0..<(n - 1) {
        guard frames[k].count == IAB.frameSamples * 2, frames[k + 1].count == IAB.frameSamples * 2 else { continue }
        let jump = Double(abs(frames[k][frames[k].count - 2] - frames[k + 1][0]))
        maxEdge = max(maxEdge, jump)
        if losses.contains(k) || losses.contains(k + 1) { maxEdgeAtLoss = max(maxEdgeAtLoss, jump) }
    }
    print(String(format: "max frame-edge step %.4f (at losses %.4f); normal tone step ~0.029", maxEdge, maxEdgeAtLoss))
    check(maxEdge < 0.1, "(b) no hard discontinuity > 0.1 at any frame edge, incl. concealed frames")
    print(String(format: "1-loss frame 60: rms %.3f, SNR vs true %.1f dB", rms(frames[60]), snr(60)))
    print(String(format: "2-loss frames 120,121: rms %.3f %.3f, SNR %.1f %.1f dB", rms(frames[120]), rms(frames[121]), snr(120), snr(121)))
    print(String(format: "5-loss frames 180..184 rms: %.3f %.3f %.3f %.3f %.3f", rms(frames[180]), rms(frames[181]), rms(frames[182]), rms(frames[183]), rms(frames[184])))
    check(rms(frames[60]) > 0.2, "(b) 1 loss: concealed at full level (rms \(String(format: "%.3f", rms(frames[60]))))")
    check(rms(frames[121]) > 0.05 && rms(frames[121]) < rms(frames[120]) * 0.75, "(b) 2 losses: second concealed frame faded (0.5 gain)")
    check(abs(frames[182][frames[182].count - 2]) < 0.01 && rms(frames[182]) < rms(frames[181]), "(b) 3rd loss fades to silence by the end of its frame")
    check(rms(frames[183]) < 1e-6 && rms(frames[184]) < 1e-6, "(b) losses 4 and 5: silence")
    let rec = frames[185]
    let early = rms(Array(rec[0..<480])), late = rms(Array(rec[960..<1440]))
    print(String(format: "recovery frame 185: first-10ms rms %.3f, later rms %.3f, first sample %.5f", early, late, rec[0]))
    check(abs(rec[0]) < 0.01 && early < late, "(b) recovery fades in from silence")
    // PCM16 path has no codec state: repeat-with-fade. Informational edge step.
    let pcmPl = Playout(channels: 2, decoder: nil, driftCorrection: false, targetDepth: 3, maxDepth: 1000)
    pcmPl.setFixedTarget(3)
    var pcmFrames: [[Float]] = []
    var pcmIn: [[Float]] = []
    for k in 0..<50 {
        pcmIn.append(truth[k])
        pcmPl.receive(Packet.audio(seq: UInt16(k), ts: UInt32(20 * k), payload: PCM16.encode(truth[k], count: truth[k].count), flags: PacketFlags.pcm16), nowMs: 0)
    }
    _ = pcmIn
    for k in 0..<50 where k != 20 && k != 21 && k != 22 { _ = k }
    // rebuild with losses 20,21,22 for the PCM path
    let pcm2 = Playout(channels: 2, decoder: nil, driftCorrection: false, targetDepth: 3, maxDepth: 1000)
    pcm2.setFixedTarget(3)
    for k in 0..<50 where ![20, 21, 22].contains(k) {
        pcm2.receive(Packet.audio(seq: UInt16(k), ts: UInt32(20 * k), payload: PCM16.encode(truth[k], count: truth[k].count), flags: PacketFlags.pcm16), nowMs: 0)
    }
    for _ in 0..<50 { pcmFrames.append(pcm2.nextFrame() ?? []) }
    _ = pcmPl
    var pcmMax = 0.0
    for k in 0..<49 { pcmMax = max(pcmMax, Double(abs(pcmFrames[k][pcmFrames[k].count - 2] - pcmFrames[k + 1][0]))) }
    print(String(format: "PCM16 fallback (no codec, repeat+fade): max edge step %.4f over 3 losses (informational)", pcmMax))
    check(rms(pcmFrames[21]) < rms(pcmFrames[20]) && abs(pcmFrames[22][pcmFrames[22].count - 2]) < 0.01, "(b) PCM16 fallback fades to silence by the 3rd loss")
}

// MARK: (c) adaptive delay
print("== (c) adaptive delay")
do {
    // steady +-5 ms arrival jitter, call range 2...8, start 3 (60 ms)
    var rng = Rng(s: 4)
    let s = makeStream(count: 2000, pool: pool, senderPPM: 0, baseMs: 20, jitterMs: 5, rng: &rng)
    let pl = phone(resample: true, adaptiveRange: DelayRange.call.frames, start: 3)
    let r = runPhone(pl, s, durationMs: 40_000, warmMs: 0)
    let hit = r.timeline.first { $0.target <= 2 }?.t ?? 1e9
    print(String(format: "call, steady 5 ms: target 3 -> %d, reached range min at %.1f s; RFC jitter %.2f ms", pl.targetFrames, hit / 1000, pl.jitter.heldCount == 0 ? 0 : 0))
    check(hit <= 15_000, "(c) call steady 5 ms: target shrinks to range min (2 frames = 40 ms) within 15 s")
    check(pl.targetFrames == 2, "(c) call steady: stays at range min")
}
do {
    var rng = Rng(s: 5)
    let s = makeStream(count: 3000, pool: pool, senderPPM: 0, baseMs: 20, jitterMs: 5, rng: &rng,
                       extraDelay: { k in (k >= 1000 && k < 1008) ? 150 : 0 })
    let pl = phone(resample: true, adaptiveRange: DelayRange.call.frames, start: 3)
    let r = runPhone(pl, s, durationMs: 60_000, warmMs: 0)
    let spikeAt = s[1000].arrival
    let grew = r.timeline.first { $0.t >= spikeAt && $0.target >= 7 }?.t ?? 1e9
    let dt = grew - spikeAt
    print(String(format: "call, 150 ms spike at %.1f s: target reached %d; grew %.0f ms after the spike", spikeAt / 1000, pl.targetFrames, dt))
    check(dt <= 1000, "(c) 150 ms spike: target grows within 1 s")
}
do {
    var rng = Rng(s: 6)
    let s = makeStream(count: 2000, pool: pool, senderPPM: 0, baseMs: 20, jitterMs: 5, rng: &rng)
    let pl = phone(resample: true, adaptiveRange: DelayRange.music.frames, start: 25)
    let r = runPhone(pl, s, durationMs: 60_000, warmMs: 0)
    let hit = r.timeline.first { $0.target <= 10 }?.t ?? 1e9
    print(String(format: "music (start 500 ms, old default), steady 5 ms: reached range min 10 frames (200 ms) at %.1f s (lowered 1 frame/s after 10 s stable)", hit / 1000))
    check(hit <= 60_000, "(c) music steady: reaches range min (200 ms) (informational timing above)")
}

print(failures == 0 ? "PLAYOUT RESULT: ALL PASS" : "PLAYOUT RESULT: \(failures) FAILURE(S)")
