// Shared by the iPhone app and the widget extension: the Live Activity's attributes and its lock-screen buttons.
// The content state itself is the pure NowPlayingContent (shared/NowPlayingContent.swift).
import ActivityKit
import AppIntents
import Foundation

@available(iOS 16.2, *)
struct NowPlayingAttributes: ActivityAttributes {
    typealias ContentState = NowPlayingContent
    /// The Mac's name. Fixed for the life of the activity.
    var macName: String
}

/// Where lock-screen button taps go: the active session, set by the app on the main queue. nil in the widget extension.
enum NowPlayingIntentRouter {
    static var handler: ((NowPlayingAction) -> Void)?

    @MainActor
    static func send(_ action: NowPlayingAction) {
        handler?(action)
    }
}

// Each button is a LiveActivityIntent: its perform() runs in the app process (iOS 17+ shows them as Button(intent:)).

@available(iOS 17.0, *)
struct PlayPauseIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Play or pause"
    func perform() async throws -> some IntentResult {
        await NowPlayingIntentRouter.send(.playPause)
        return .result()
    }
}

@available(iOS 17.0, *)
struct NextTrackIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Next track"
    func perform() async throws -> some IntentResult {
        await NowPlayingIntentRouter.send(.next)
        return .result()
    }
}

@available(iOS 17.0, *)
struct PreviousTrackIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Previous track"
    func perform() async throws -> some IntentResult {
        await NowPlayingIntentRouter.send(.previous)
        return .result()
    }
}

@available(iOS 17.0, *)
struct VolumeDownIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Volume down"
    func perform() async throws -> some IntentResult {
        await NowPlayingIntentRouter.send(.volumeDown)
        return .result()
    }
}

@available(iOS 17.0, *)
struct VolumeUpIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Volume up"
    func perform() async throws -> some IntentResult {
        await NowPlayingIntentRouter.send(.volumeUp)
        return .result()
    }
}
