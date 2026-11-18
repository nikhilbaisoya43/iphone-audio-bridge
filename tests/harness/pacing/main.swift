import Foundation
// Pacing harness for MicPacer (mac-helper/PropertyAudio.swift). Pure logic, no audio device.
var failures = 0
func check(_ ok: Bool, _ msg: String) {
    print(ok ? "PASS" : "FAIL", msg)
    if !ok { failures += 1 }
}

struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func range(_ lo: Int, _ hi: Int) -> Int { lo + Int(next() % UInt64(hi - lo + 1)) }
}

// Case 1: ticks jittered 5-25 ms over 60 s, starting at an arbitrary uptime (also near UInt32 wrap).
for start in [UInt32(1_000), UInt32.max - 20_000] {
    var pacer = MicPacer()
    var rng = SplitMix(state: 42)
    var now = start
    var pushed = 0
    var maxPerTick = 0
    _ = pacer.framesDue(nowMs: now, enabled: true)          // baseline tick
    while now &- start < 60_000 {
        var d = rng.range(5, 25)
        if now &- start + UInt32(d) > 60_000 { d = Int(60_000 - (now &- start)) }   // land exactly on 60 s
        now = now &+ UInt32(d)
        let n = pacer.framesDue(nowMs: now, enabled: true)
        pushed += n
        maxPerTick = max(maxPerTick, n)
    }
    check(abs(pushed - 3000) <= 2, "jitter 5-25 ms, 60 s, start \(start): pushed \(pushed) (want 3000 +-2)")
    check(maxPerTick <= 5, "jitter case max per tick \(maxPerTick) <= 5")
}

// Case 2: 200 ms stall in the middle of a 10 ms tick train.
do {
    var pacer = MicPacer()
    var now: UInt32 = 0
    var pushed = 0
    var maxPerTick = 0
    var stallTick = -1
    _ = pacer.framesDue(nowMs: now, enabled: true)
    var ticks: [Int] = []
    for i in 0..<300 {                                   // 3 s of 10 ms ticks, stall at tick 100
        now += (i == 100) ? 200 : 10
        let n = pacer.framesDue(nowMs: now, enabled: true)
        ticks.append(n)
        pushed += n
        maxPerTick = max(maxPerTick, n)
        if i == 100 { stallTick = n }
    }
    check(stallTick == 5, "200 ms stall: first tick after stall pushes \(stallTick) (want 5)")
    check(maxPerTick <= 5, "200 ms stall: max per tick \(maxPerTick) <= 5")
    // Elapsed = 299 x 10 ms + 200 ms = 3190 ms -> floor(3190/20) = 159 frames owed; all must be pushed by the end.
    check(pushed == Int(now) / 20, "200 ms stall: caught up, pushed \(pushed) (want \(Int(now) / 20))")
    let afterStall = ticks[100...103].map(String.init).joined(separator: ",")
    print("INFO ticks 100..103 pushes: \(afterStall)")
}

// Case 3: disabled resets; re-enable starts a fresh baseline (no burst from the disabled gap).
do {
    var pacer = MicPacer()
    _ = pacer.framesDue(nowMs: 0, enabled: true)
    let off = pacer.framesDue(nowMs: 5_000, enabled: false)
    let first = pacer.framesDue(nowMs: 5_010, enabled: true)
    let second = pacer.framesDue(nowMs: 5_030, enabled: true)
    check(off == 0 && first == 0 && second == 1, "disabled gap: off=\(off) first=\(first) second=\(second) (want 0,0,1)")
}

print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
