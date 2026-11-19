// Pure model behind the lock-screen Live Activity and the in-app card: which buttons a `controls` bitmask shows, and
// the content state the widget renders. Foundation only, so the harness and every target compile it.
import Foundation

/// What a lock-screen button asks the iPhone app to do (routed to the active session).
public enum NowPlayingAction: Equatable {
    case playPause, next, previous, volumeDown, volumeUp
}

/// Lock-screen buttons, in display order.
public enum LockScreenButton: Hashable {
    case volumeDown, previous, playPause, next, volumeUp

    public var action: NowPlayingAction {
        switch self {
        case .volumeDown: return .volumeDown
        case .previous: return .previous
        case .playPause: return .playPause
        case .next: return .next
        case .volumeUp: return .volumeUp
        }
    }
}

public enum NowPlayingButtons {
    /// One lock-screen volume step, on the 0...1 scale.
    public static let volumeStep: Float = 0.1

    /// Transport buttons whose bit is set: previous, play/pause, next.
    public static func transport(_ controls: UInt8) -> [LockScreenButton] {
        var out: [LockScreenButton] = []
        if controls & MediaControl.previous != 0 { out.append(.previous) }
        if controls & MediaControl.playPause != 0 { out.append(.playPause) }
        if controls & MediaControl.next != 0 { out.append(.next) }
        return out
    }

    /// Volume − and + only when the volume bit is set.
    public static func volume(_ controls: UInt8) -> [LockScreenButton] {
        controls & MediaControl.volume != 0 ? [.volumeDown, .volumeUp] : []
    }

    /// Generic (browser) audio without Accessibility: play/pause, next and previous are off. The UI says why.
    public static func showsAccessibilityHint(generic: Bool, controls: UInt8) -> Bool {
        generic && controls & MediaControl.playPause == 0
    }

    /// The volume after one step up or down, clamped to 0...1.
    public static func stepped(_ volume: Float, up: Bool) -> Float {
        guard volume.isFinite else { return 0 }
        return min(max(volume + (up ? volumeStep : -volumeStep), 0), 1)
    }
}

/// The Live Activity's content state. Encoded as JSON by ActivityKit, which caps it at 4 KB: see `encodedSize`.
public struct NowPlayingContent: Codable, Hashable {
    /// Larger covers are dropped (the widget then shows the glyph). base64 adds a third on top.
    public static let maxThumbnailBytes = 1500
    /// Title and subtitle are cut to this many characters, so the worst-case JSON stays far below 4 KB.
    public static let maxTextChars = 120

    public var title: String
    public var subtitle: String
    public var generic: Bool
    public var isPlaying: Bool
    public var controls: UInt8
    public var volume: Float
    public var durationKnown: Bool
    public var elapsed: Double
    public var duration: Double
    /// Playback start on the phone's clock: the widget counts from here while playing (no per-second pushes).
    public var startDate: Date
    public var thumbnail: Data?

    public init(title: String, subtitle: String, generic: Bool, isPlaying: Bool, controls: UInt8, volume: Float,
                durationKnown: Bool, elapsed: Double, duration: Double, startDate: Date, thumbnail: Data?) {
        self.title = title; self.subtitle = subtitle; self.generic = generic; self.isPlaying = isPlaying
        self.controls = controls; self.volume = volume; self.durationKnown = durationKnown
        self.elapsed = elapsed; self.duration = duration; self.startDate = startDate; self.thumbnail = thumbnail
    }

    /// Mac state to content. `startDate` is now minus the elapsed time; `thumbnail` is already small (or nil).
    public static func make(_ info: NowPlayingInfo, startDate: Date, volume: Float, thumbnail: Data?) -> NowPlayingContent {
        let title = info.title.isEmpty ? "Unknown title" : info.title
        let subtitle = [info.artist, info.album].filter { !$0.isEmpty }.joined(separator: " · ")
        return NowPlayingContent(
            title: String(title.prefix(maxTextChars)),
            subtitle: String(subtitle.prefix(maxTextChars)),
            generic: info.source == .generic,
            isPlaying: info.state == .playing,
            controls: info.controls,
            volume: volume.isFinite ? min(max(volume, 0), 1) : 0,
            durationKnown: info.duration > 0,
            elapsed: info.elapsed,
            duration: info.duration,
            startDate: startDate,
            thumbnail: thumbnail.flatMap { $0.count <= maxThumbnailBytes ? $0 : nil })
    }

    /// Start to end, for `ProgressView(timerInterval:)`. Only meaningful when `durationKnown`.
    public var timerRange: ClosedRange<Date> {
        startDate...startDate.addingTimeInterval(max(duration, 1))
    }

    /// Bytes of this state as JSON (what ActivityKit carries, limit 4096).
    public var encodedSize: Int {
        (try? JSONEncoder().encode(self).count) ?? Int.max
    }
}
