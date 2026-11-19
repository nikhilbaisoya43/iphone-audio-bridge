// The lock-screen card for the Mac's media: a Live Activity, on demand. Main queue only.
// An activity exists only while a session shows playing or paused media. Updates are throttled to one per second
// (the latest state wins). Ending is immediate. The MPNowPlayingInfoCenter widget is the fallback (see NowPlayingCenter).
import ActivityKit
import Foundation
import os

private let liveLog = Logger(subsystem: "com.hasslefree.iphoneaudio.client", category: "live-activity")

@available(iOS 16.2, *)
final class NowPlayingLiveActivity {
    private var activity: Activity<NowPlayingAttributes>?
    private var wanted: (content: NowPlayingContent, macName: String)?
    private var lastPush = Date.distantPast
    private var pending: DispatchWorkItem?
    /// The user removed the card from the lock screen: it stays off until the Mac's playback stops (sync nil).
    private var dismissed = false

    /// The card is on the lock screen.
    var isActive: Bool { live() != nil }

    init() {
        // A leftover from an earlier launch would be a second card: end it.
        for stale in Activity<NowPlayingAttributes>.activities {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// nil ends the activity now. Otherwise the activity starts (at once) or is updated (at most once per second).
    func sync(_ content: NowPlayingContent?, macName: String) {
        pending?.cancel()
        pending = nil
        guard let content, ActivityAuthorizationInfo().areActivitiesEnabled else {
            dismissed = false
            wanted = nil
            end()
            return
        }
        wanted = (content, macName)
        let wait = lastPush.addingTimeInterval(1).timeIntervalSinceNow
        if live() == nil || wait <= 0 {
            apply()
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.apply() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The current activity, or nil. An activity the user dismissed or the system ended is forgotten here.
    private func live() -> Activity<NowPlayingAttributes>? {
        guard let a = activity else { return nil }
        switch a.activityState {
        case .active, .stale:
            return a
        case .dismissed:
            dismissed = true
        default:
            break
        }
        activity = nil
        return nil
    }

    private func apply() {
        pending = nil
        guard let next = wanted else {
            end()
            return
        }
        lastPush = Date()
        if let a = live() {
            Task { await a.update(ActivityContent(state: next.content, staleDate: nil)) }
            return
        }
        if dismissed { return }
        do {
            activity = try Activity.request(attributes: NowPlayingAttributes(macName: next.macName),
                                            content: ActivityContent(state: next.content, staleDate: nil),
                                            pushType: nil)
            liveLog.info("live activity started, \(next.content.encodedSize) bytes")
        } catch {
            liveLog.error("live activity request failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func end() {
        guard let a = activity else { return }
        activity = nil
        Task { await a.end(nil, dismissalPolicy: .immediate) }
        liveLog.info("live activity ended")
    }
}
