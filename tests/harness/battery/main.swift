// Logic harness for the battery changes. Compiled against the REAL shared/*.swift
// (Packet wire format, StreamFramer, OpusEncoder/OpusDecoder, JitterBuffer, PCMRing).
// The Mac DTX sender and the iOS receive/playback loop are re-implemented here
// step for step from mac-helper/Session.swift and ios-client/Session.swift (those files depend on
// CoreAudio/Network and cannot be compiled standalone).
import Foundation

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if !cond { failures += 1 }
}

// MARK: (b) Packet encode/decode round trips for every PacketType

func stream(_ p: Packet) -> [Packet] {
    // Feed the stream framer one byte at a time to exercise partial frames.
    let d = StreamFramer.Deframer()
    var out: [Packet] = []
    for b in StreamFramer.frame(p) { out += d.append(Data([b])) }
    return out
}

let cases: [Packet] = [
    .hello(name: "Mac-Test"),
    .volume(0.25),
    .audio(seq: 65535, ts: 0xDEAD_BEEF, payload: Data([1, 2, 3]), flags: PacketFlags.pcm16),
    .audio(seq: 7, ts: 1, payload: Data(repeating: 9, count: 200)),
    .ping(ts: 42),
    .pong(ts: 42),
    .bye,
    .mode(profile: 1, bufferMs: 500, micNeeded: false),
    .mode(profile: 0, bufferMs: 60, micNeeded: true),
]
var typesSeen = Set<UInt8>()
for p in cases {
    typesSeen.insert(p.type.rawValue)
    let direct = Packet.decode(p.encode()) == p
    let framed = stream(p) == [p]
    check(direct && framed, "roundtrip type=\(p.type) seq=\(p.seq) flags=\(p.flags) payload=\(p.payload.count)B")
}
check(typesSeen == Set(UInt8(1)...UInt8(7)), "cases cover every PacketType (1...7)")
check(Packet.hello(name: "Mac-Test").helloName == "Mac-Test", "helloName accessor")
check(Packet.volume(0.25).volumeValue == 0.25, "volumeValue accessor")
check(Packet.mode(profile: 1, bufferMs: 500, micNeeded: true).modeProfile == 1 && Packet.mode(profile: 1, bufferMs: 500, micNeeded: true).modeBufferMs == 500, "mode accessors")
var bad = Packet.ping(ts: 1).encode(); bad[0] = 0
check(Packet.decode(bad) == nil, "bad magic rejected")
var unknown = Packet.ping(ts: 1).encode(); unknown[4] = 0x63
check(Packet.decode(unknown) == nil, "unknown type byte rejected")
check(Packet.decode(Data([0x49, 0x41])) == nil, "truncated header rejected")

// MARK: (b2) .mode payload: 3-byte (older Mac) vs 4-byte (flags) decoding

func modePacket(_ payload: [UInt8]) -> Packet? {
    guard let d = Packet.decode(Packet(type: .mode, payload: Data(payload)).encode()) else { return nil }
    return stream(d).first ?? d   // also through the stream framer
}
let m3 = modePacket([1, 0x01, 0xF4])                         // profile 1, 500 ms, no flags byte
check(m3?.modeProfile == 1 && m3?.modeBufferMs == 500, "mode 3-byte: profile and buffer decode")
check(m3?.modeMicNeeded == nil, "mode 3-byte: modeMicNeeded is nil (phone falls back to profile == 0)")
let m3call = modePacket([0, 0, 60])
check(m3call?.modeMicNeeded == nil && (m3call?.modeProfile ?? 9) == 0, "mode 3-byte call: nil flag, fallback rule gives mic ON")
check(((m3call?.modeMicNeeded) ?? (m3call?.modeProfile == 0)) == true, "mode 3-byte call: phone fallback expression is true")
check(((m3?.modeMicNeeded) ?? (m3?.modeProfile == 0)) == false, "mode 3-byte music: phone fallback expression is false")
let m4on = modePacket([1, 0x01, 0xF4, 0x01])
let m4off = modePacket([0, 0, 60, 0x00])
let m4other = modePacket([0, 0, 60, 0x02])                    // only bit0 counts
check(m4on?.modeMicNeeded == true && m4on?.modeBufferMs == 500 && m4on?.modeProfile == 1, "mode 4-byte flag=1 -> true, profile/buffer intact")
check(m4off?.modeMicNeeded == false && m4off?.modeProfile == 0, "mode 4-byte flag=0 -> false")
check(m4other?.modeMicNeeded == false, "mode 4-byte flags=0x02 (bit0 clear) -> false")
check(Packet.mode(profile: 0, bufferMs: 60, micNeeded: true).payload.count == 4, "mode encoder writes 4 payload bytes")
check(Packet.mode(profile: 0, bufferMs: 60, micNeeded: true).modeMicNeeded == true, "mode round trip micNeeded=true")
check(Packet.mode(profile: 1, bufferMs: 500, micNeeded: false).modeMicNeeded == false, "mode round trip micNeeded=false")

// MARK: (c) PCMRing behaviour (non-realtime and realtime paths)

do {
    let r = PCMRing(capacity: 8)
    var src: [Float] = [1, 2, 3, 4, 5]
    r.write(&src, count: 5)
    check(r.available == 5, "ring: available after write 5")
    var dst = [Float](repeating: -1, count: 3)
    let got = r.read(into: &dst, count: 3)
    check(got == 3 && dst == [1, 2, 3] && r.available == 2, "ring: read 3 returns [1,2,3]")
    var src2: [Float] = [6, 7, 8, 9, 10, 11]
    r.write(&src2, count: 6)                       // wraps around the end
    var dst2 = [Float](repeating: -1, count: 8)
    let got2 = r.read(into: &dst2, count: 8)
    check(got2 == 8 && dst2 == [4, 5, 6, 7, 8, 9, 10, 11], "ring: wrap-around read [4..11]")
    var over: [Float] = (0..<10).map(Float.init)
    r.write(&over, count: 10)                      // larger than capacity: keeps newest 8
    var dst3 = [Float](repeating: -1, count: 8)
    _ = r.read(into: &dst3, count: 8)
    check(dst3 == [2, 3, 4, 5, 6, 7, 8, 9], "ring: overflow keeps newest samples")
    var dst4 = [Float](repeating: -1, count: 4)
    let got4 = r.read(into: &dst4, count: 4)
    check(got4 == 0 && dst4 == [0, 0, 0, 0], "ring: underrun zero-fills and returns 0")
    var rt: [Float] = [0.5, 0.25]
    let ok = r.write(&rt, count: 2, realtime: true)
    var rd = [Float](repeating: -1, count: 3)
    let rgot = r.read(into: &rd, count: 3, realtime: true)
    check(ok && rgot == 2 && rd == [0.5, 0.25, 0], "ring: realtime write/read, partial read zero-fills")
    r.clear()
    check(r.available == 0, "ring: clear empties")
}

// MARK: (a) DTX sender -> real Packet wire -> real JitterBuffer -> iOS-style playback

let frameSamples = IAB.frameSamples                        // 960 stereo frames = 20 ms
let frameFloats = frameSamples * IAB.speakerChannels       // 1920
let threshold = frameFloats * 3                            // iOS top-up threshold (60 ms)
let tickFloats = 480 * IAB.speakerChannels                 // 10 ms of playback

/// Same rule as mac-helper Session.isSilent (max |sample| < 1e-4).
func isSilent(_ s: [Float]) -> Bool {
    for x in s where abs(x) >= 1e-4 { return false }
    return true
}

struct Result {
    var sent = 0, seqContiguous = true, missing = 0, popped = 0
    var maxRxGapMs = 0, firstPopAfterGapMs: Int? = nil, underrunTicks = 0
    var gapUnderrunMs = 0
    var heldAtGapEnd: Int? = nil     // frames inserted but not yet popped, just before the gap ends
}

func runScenario(durationMs: Int, silentFrom: Int?, silentTo: Int?, gapEnd: Int?) -> Result {
    var res = Result()
    let enc = OpusEncoder(channels: IAB.speakerChannels)!
    let dec = OpusDecoder(channels: IAB.speakerChannels)!
    let jitter = JitterBuffer(targetDepth: 3, maxDepth: 10)   // phone: call profile target = 60 ms
    var t = 0                                                  // simulated ms
    jitter.clock = { Double(t) }                               // the jitter buffer's clock follows the simulation
    var seq: UInt16 = 0
    var expectSeq: UInt16 = 0
    var ring = 0
    var lastRx = 0

    func deliver(_ p: Packet, now: Int) {
        // Real wire format round trip.
        guard let wire = Packet.decode(p.encode()) else { res.seqContiguous = false; return }
        lastRx = now
        if wire.type == .audio {
            if wire.seq != expectSeq { res.seqContiguous = false }
            expectSeq = wire.seq &+ 1
            let samples: [Float]?
            if wire.flags & PacketFlags.pcm16 != 0 { samples = PCM16.decode(wire.payload) }
            else { samples = dec.decode(wire.payload) }
            if let s = samples, s.count == frameFloats { jitter.insert(seq: wire.seq, samples: s) }
        }
    }

    while t < durationMs {
        // Mac: one 20 ms frame becomes available every 20 ms; the 10 ms tick reads it.
        if t % 20 == 0 && t < durationMs {
            let k = t / 20
            let silentNow = (silentFrom.map { t >= $0 } ?? false) && (silentTo.map { t < $0 } ?? false)
            let pcm: [Float] = silentNow
                ? [Float](repeating: 0, count: frameFloats)
                : (0..<frameFloats).map { i in Float(0.3 * sin(Double(i / 2 + k * frameSamples) * 0.05)) }
            // DTX: silent frames are not sent and do not advance seq.
            if !isSilent(pcm) {
                var data: Data
                var flags: UInt8 = 0
                if let d = pcm.withUnsafeBufferPointer({ enc.encode($0.baseAddress!) }) { data = d }
                else { data = PCM16.encode(pcm, count: frameFloats); flags = PacketFlags.pcm16 }   // same fallback as Mac
                deliver(.audio(seq: seq, ts: UInt32(t), payload: data, flags: flags), now: t)
                seq &+= 1
                res.sent += 1
            }
        }
        // Mac keepalive every 1 s.
        if t % 1000 == 0 && t > 0 { deliver(.ping(ts: UInt32(t)), now: t) }

        // Phone: 10 ms tick (jitter -> speaker ring, then playback).
        if t % 10 == 0 {
            if t - lastRx > res.maxRxGapMs { res.maxRxGapMs = t - lastRx }
            loop: while ring < threshold {
                switch jitter.pop() {
                case .frame(let f):
                    ring += f.count
                    res.popped += 1
                    if let g = gapEnd, t >= g, res.firstPopAfterGapMs == nil { res.firstPopAfterGapMs = t - g }
                case .missing:
                    res.missing += 1
                    ring += frameFloats
                case .empty:
                    break loop
                }
            }
            if ring >= tickFloats { ring -= tickFloats } else {
                ring = 0
                res.underrunTicks += 1
                if let s = silentFrom, let e = silentTo, t >= s && t < e { res.gapUnderrunMs += 10 }
            }
        }
        if let e = silentTo, t == e - 1 { res.heldAtGapEnd = res.sent - res.popped }
        t += 1
    }
    return res
}

// Scenario 1: 2 s silence in the middle, 5 s total. Pings every 1 s keep the link alive.
let s1 = runScenario(durationMs: 5000, silentFrom: 1000, silentTo: 3000, gapEnd: 3000)
print("scenario 1 (2 s gap): sent=\(s1.sent) popped=\(s1.popped) missing=\(s1.missing) seqContiguous=\(s1.seqContiguous) firstPopAfterGapMs=\(s1.firstPopAfterGapMs ?? -1) underrunTicks=\(s1.underrunTicks) gapUnderrunMs=\(s1.gapUnderrunMs) maxRxGapMs=\(s1.maxRxGapMs)")
check(s1.sent == 150, "s1: 150 audio frames sent (100 before + 50 after the gap); silent frames skipped")
check(s1.seqContiguous, "s1: seq numbers on the wire are contiguous across the gap")
check(s1.missing == 0, "s1: no .missing flood after the gap (missing=\(s1.missing))")
check(s1.popped >= s1.sent - 3, "s1: every sent frame is played (popped=\(s1.popped) of \(s1.sent); tail of <=3 frames still buffered)")
check((s1.firstPopAfterGapMs ?? 999) <= 60, "s1: first post-gap frame plays within 60 ms of arrival (re-prime)")
check(s1.gapUnderrunMs >= 1500, "s1: playback under-ran (silence) during the gap, as designed")
check(s1.heldAtGapEnd == 0, "a: s1: DTX tail played before the gap ends (held=\(s1.heldAtGapEnd ?? -1), want 0)")
check(s1.maxRxGapMs < 5000, "s1: phone never sees 5 s without packets (max gap \(s1.maxRxGapMs) ms; pings every 1 s)")

// Scenario 2: 40 ms gap (2 frames) - short silence must not disturb the stream.
let s2 = runScenario(durationMs: 2000, silentFrom: 1000, silentTo: 1040, gapEnd: 1040)
print("scenario 2 (40 ms gap): sent=\(s2.sent) popped=\(s2.popped) missing=\(s2.missing) seqContiguous=\(s2.seqContiguous)")
check(s2.sent == 98 && s2.missing == 0 && s2.seqContiguous, "s2: 40 ms gap: 98 frames sent, no .missing, seq contiguous")

// Scenario 3: no silence - baseline must be unchanged.
let s3 = runScenario(durationMs: 2000, silentFrom: nil, silentTo: nil, gapEnd: nil)
print("scenario 3 (no silence): sent=\(s3.sent) popped=\(s3.popped) missing=\(s3.missing)")
check(s3.sent == 100 && s3.missing == 0 && s3.seqContiguous, "s3: no silence: 100 frames, no .missing, seq contiguous")

// MARK: (c) ModePolicy: micNeeded independent of the latency choice; Auto profile unchanged

let pinnedMusic = ModePolicy()
pinnedMusic.choice = .music
_ = pinnedMusic.begin()
var pc = pinnedMusic.evaluate(inputActive: true, now: 0)
check(pinnedMusic.micNeeded && pinnedMusic.effective == .music && pc.mic && !pc.profile,
      "c1: pinned Music + input active -> micNeeded true, profile stays Music")
pc = pinnedMusic.evaluate(inputActive: false, now: 2.9)
check(pinnedMusic.micNeeded && !pc.mic, "c2: pinned Music, input idle 2.9 s -> micNeeded still true")
pc = pinnedMusic.evaluate(inputActive: false, now: 3.0)
check(!pinnedMusic.micNeeded && pc.mic && pinnedMusic.effective == .music,
      "c3: pinned Music, input idle 3 s -> micNeeded false, profile still Music")

let pinnedCalls = ModePolicy()
pinnedCalls.choice = .calls
_ = pinnedCalls.begin()
pc = pinnedCalls.evaluate(inputActive: false, now: 0)
check(!pinnedCalls.micNeeded && pinnedCalls.effective == .call && !pc.mic && !pc.profile,
      "c4: pinned Calls, input idle -> micNeeded false, profile Call")

let auto = ModePolicy()
auto.choice = .auto
_ = auto.begin()
pc = auto.evaluate(inputActive: true, now: 0)
check(auto.effective == .call && auto.micNeeded && pc.profile && pc.mic, "c5: Auto: input active -> Call + micNeeded")
pc = auto.evaluate(inputActive: false, now: 2.9)
check(auto.effective == .call && auto.micNeeded && !pc.any, "c6: Auto: idle 2.9 s -> still Call, mic still on")
pc = auto.evaluate(inputActive: false, now: 3.0)
check(auto.effective == .music && !auto.micNeeded && pc.profile && pc.mic, "c7: Auto: idle 3 s -> Music and micNeeded false")

// MARK: (d) Fix 10: 50 lost packets (seq gap) mid-stream. After the re-prime, playback must be
// <= targetDepth+1 frames behind live, not 50 frames behind (one .missing per lost frame).

// maxDepth 10 = call profile (overflow jump can cut a run short); maxDepth 100 removes that path, so only fix 10 can pass.
for maxD in [10, 100] {
    let j = JitterBuffer(targetDepth: 3, maxDepth: maxD)   // targetDepth 3 = 60 ms
    var tt = 0
    j.clock = { Double(tt) }
    let lostFrom = 100, lostTo = 150                       // seq 100..149 never arrive
    let totalFrames = 300
    var sentIdx = 0                                        // frames the Mac generated (lost ones included)
    var ring = 0
    var missing = 0
    var lagAtReprime: Int? = nil                           // live - played, at the first frame after the gap
    var playedAfterGap = 0
    while tt < 7000 {
        // Mac: one frame every 20 ms; lost frames are generated but never delivered.
        if tt % 20 == 0 && sentIdx < totalFrames {
            if !(sentIdx >= lostFrom && sentIdx < lostTo) {
                var s = [Float](repeating: 0, count: frameFloats)
                s[0] = Float(sentIdx)                      // tag the frame with its seq
                j.insert(seq: UInt16(sentIdx), samples: s)
            }
            sentIdx += 1
        }
        // Phone: 10 ms tick, top up to ~60 ms like Session.onTick.
        if tt % 10 == 0 {
            loop: while ring < threshold {
                switch j.pop() {
                case .frame(let f):
                    ring += f.count
                    let played = Int(f[0])
                    if played >= lostTo {
                        playedAfterGap += 1
                        if lagAtReprime == nil { lagAtReprime = (sentIdx - 1) - played }
                    }
                case .missing:
                    missing += 1
                    ring += frameFloats
                case .empty:
                    break loop
                }
            }
            ring = ring >= tickFloats ? ring - tickFloats : 0
        }
        tt += 1
    }
    print("fix10 scenario maxDepth=\(maxD): missing=\(missing) lagAtReprime=\(lagAtReprime ?? -1) playedAfterGap=\(playedAfterGap)")
    check((lagAtReprime ?? 999) <= 3 + 1, "fix10 maxDepth=\(maxD): after 50 lost frames, re-prime is <= targetDepth+1 (3+1) frames behind live (lag=\(lagAtReprime ?? -1))")
    check(missing <= 3, "fix10 maxDepth=\(maxD): no .missing flood after the gap (missing=\(missing), was 50 before the fix)")
    check(playedAfterGap >= totalFrames - lostTo - 5, "fix10 maxDepth=\(maxD): post-gap frames keep playing (played \(playedAfterGap) of \(totalFrames - lostTo))")
}

// Music start buffer lowered to 200 ms (was 500 ms, user saw a stuck 500 ms delay); driver latency follows for lip-sync.
check(LatencyProfile.music.bufferMs == 200 && LatencyProfile.music.bufferMs / 20 >= 10, "music start buffer 200 ms, inside DelayRange.music")
check(LatencyProfile.music.driverLatencyFrames == 14_400, "music driver latency 300 ms")
print(failures == 0 ? "HARNESS RESULT: ALL PASS" : "HARNESS RESULT: \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
