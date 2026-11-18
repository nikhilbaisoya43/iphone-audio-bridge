// Keepalive for one session, the same on both ends: a ping every second; 5 s of silence ends the link.
// Times are iabNowMs() values (wrapping UInt32 milliseconds).
import Dispatch

/// The 10 ms session tick: a repeating timer on `queue`. The caller keeps and cancels it.
func makeSessionTimer(queue: DispatchQueue, handler: @escaping () -> Void) -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(5))
    t.setEventHandler(handler: handler)
    t.resume()
    return t
}

struct LinkKeeper {
    static let pingIntervalMs: UInt32 = 1_000
    static let silenceLimitMs: UInt32 = 5_000

    private var lastRx: UInt32
    private var lastPing: UInt32?
    private var pendingPing: UInt32?

    /// `pingImmediately`: the Mac pings on its first tick; the phone waits one interval.
    init(now: UInt32, pingImmediately: Bool) {
        lastRx = now
        lastPing = pingImmediately ? nil : now
    }

    mutating func heard(at now: UInt32) { lastRx = now }

    /// The timestamp of a ping to send now, or nil when none is due.
    mutating func pingIfDue(at now: UInt32) -> UInt32? {
        if let last = lastPing, now &- last < LinkKeeper.pingIntervalMs { return nil }
        lastPing = now
        pendingPing = now
        return now
    }

    /// RTT in ms when `pongTs` echoes the outstanding ping, else nil. Used by the Mac only:
    /// a pong counts once, against the latest ping.
    mutating func rtt(pongTs: UInt32, at now: UInt32) -> Int? {
        guard let sent = pendingPing, sent == pongTs else { return nil }
        pendingPing = nil
        return Int(now &- sent)
    }

    func isSilent(at now: UInt32) -> Bool { now &- lastRx > LinkKeeper.silenceLimitMs }
}
