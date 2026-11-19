// The widget extension: the Live Activity's lock-screen and Dynamic Island views. Built only into AudioBridgeWidgets.
import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

@main
struct AudioBridgeWidgets: WidgetBundle {
    var body: some Widget {
        NowPlayingLiveWidget()
    }
}

@available(iOS 16.2, *)
struct NowPlayingLiveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            NowPlayingLockView(macName: context.attributes.macName, content: context.state)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    NowPlayingArtwork(content: context.state, side: 44)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.state.title).font(.headline).lineLimit(1)
                        if !context.state.subtitle.isEmpty {
                            Text(context.state.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    NowPlayingControls(content: context.state)
                }
            } compactLeading: {
                Image(systemName: "music.note")
            } compactTrailing: {
                Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
            } minimal: {
                Image(systemName: NowPlayingArtwork.appSymbol)
            }
        }
    }
}

/// Lock screen: artwork 48 pt, title and subtitle, progress (timer while playing), buttons, volume bars.
@available(iOS 16.2, *)
struct NowPlayingLockView: View {
    let macName: String
    let content: NowPlayingContent

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                NowPlayingArtwork(content: content, side: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(content.title).font(.headline).lineLimit(1)
                    if !content.subtitle.isEmpty {
                        Text(content.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if !content.durationKnown { LiveCapsule() }
            }
            if content.durationKnown { progress }
            NowPlayingControls(content: content)
            if NowPlayingButtons.showsAccessibilityHint(generic: content.generic, controls: content.controls) {
                Text("Allow Accessibility on the Mac to control playback")
                    .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
    }

    /// Playing: the system counts from the start date (no pushes per second). Paused: the frozen position.
    @ViewBuilder
    private var progress: some View {
        if content.isPlaying {
            ProgressView(timerInterval: content.timerRange, countsDown: false,
                         label: { EmptyView() }, currentValueLabel: { EmptyView() })
                .tint(.accentColor)
        } else {
            ProgressView(value: content.elapsed, total: max(content.duration, 1))
                .tint(.accentColor)
        }
    }
}

/// The Mac's cover (a small JPEG from the app), or the app's glyph on its tinted tile when there is none.
struct NowPlayingArtwork: View {
    /// The symbol drawn in the app icon (tools/make_icon.swift), so the card is recognisable without artwork.
    static let appSymbol = "iphone.radiowaves.left.and.right"

    let content: NowPlayingContent
    let side: CGFloat

    var body: some View {
        Group {
            if let data = content.thumbnail, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.accentColor.opacity(0.25)
                    Image(systemName: Self.appSymbol)
                        .font(.system(size: side * 0.45))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
    }
}

/// The "LIVE" capsule for Mac audio, where the length is not known.
struct LiveCapsule: View {
    var body: some View {
        Text("LIVE")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.red.opacity(0.85)))
    }
}

/// Buttons whose control bit is set, and the volume bars. Buttons need iOS 17 (Button(intent:)); on iOS 16 the
/// card shows without them. The bars show on every version.
@available(iOS 16.2, *)
struct NowPlayingControls: View {
    let content: NowPlayingContent

    var body: some View {
        VStack(spacing: 6) {
            if #available(iOS 17.0, *) {
                HStack(spacing: 26) {
                    ForEach(NowPlayingButtons.volume(content.controls).prefix(1), id: \.self) { b in button(b) }
                    ForEach(NowPlayingButtons.transport(content.controls), id: \.self) { b in button(b) }
                    ForEach(NowPlayingButtons.volume(content.controls).dropFirst(), id: \.self) { b in button(b) }
                }
                .frame(maxWidth: .infinity)
            }
            if !NowPlayingButtons.volume(content.controls).isEmpty {
                VolumeBars(level: content.volume)
            }
        }
    }

    @available(iOS 17.0, *)
    @ViewBuilder
    private func button(_ b: LockScreenButton) -> some View {
        switch b {
        case .volumeDown: Button(intent: VolumeDownIntent()) { Image(systemName: "speaker.minus.fill") }.buttonStyle(.plain)
        case .volumeUp: Button(intent: VolumeUpIntent()) { Image(systemName: "speaker.plus.fill") }.buttonStyle(.plain)
        case .previous: Button(intent: PreviousTrackIntent()) { Image(systemName: "backward.fill").font(.title3) }.buttonStyle(.plain)
        case .next: Button(intent: NextTrackIntent()) { Image(systemName: "forward.fill").font(.title3) }.buttonStyle(.plain)
        case .playPause:
            Button(intent: PlayPauseIntent()) {
                Image(systemName: content.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 40))
            }
            .buttonStyle(.plain)
        }
    }
}

/// Five bars: ▮▮▮▯▯ for 60 %. Not a control; the buttons change it.
struct VolumeBars: View {
    let level: Float

    var body: some View {
        let filled = Int((level * 5).rounded())
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                Capsule()
                    .fill(i < filled ? Color.primary : Color.secondary.opacity(0.3))
                    .frame(width: 10, height: 6)
            }
        }
        .accessibilityLabel("Volume \(Int((level * 100).rounded())) percent")
    }
}
