// Lock screen and Control Center "Now Playing" for the Mac's media, with the remote controls.
// Main queue only. The commands are enabled only while a session with the now-playing capability is active,
// and deactivate clears the info. Audio stays non-mixable (AudioEngine sets no .mixWithOthers), which is what
// lets iOS show this widget for the app's playback.
import MediaPlayer
import SwiftUI
import UIKit

final class NowPlayingCenter {
    private let info = MPNowPlayingInfoCenter.default()
    private let remote = MPRemoteCommandCenter.shared()
    private var commands: [MPRemoteCommand] = []
    private var onCommand: ((MediaCommand) -> Void)?
    private var current: NowPlayingInfo?
    private var artwork: MPMediaItemArtwork?

    init() {
        add(remote.togglePlayPauseCommand) { _ in MediaCommand.toggle }
        add(remote.playCommand) { _ in MediaCommand.play }
        add(remote.pauseCommand) { _ in MediaCommand.pause }
        add(remote.nextTrackCommand) { _ in MediaCommand.next }
        add(remote.previousTrackCommand) { _ in MediaCommand.previous }
        add(remote.changePlaybackPositionCommand) { event in
            (event as? MPChangePlaybackPositionCommandEvent).map { MediaCommand.seek($0.positionTime) }
        }
        setCommandsEnabled(false)
    }

    /// Targets are added once, in init. Here they are only enabled, and they forward to `onCommand` while set.
    private func add(_ command: MPRemoteCommand, _ make: @escaping (MPRemoteCommandEvent) -> MediaCommand?) {
        command.addTarget { [weak self] event in
            guard let self = self, let cmd = make(event), let send = self.onCommand else { return .commandFailed }
            send(cmd)
            return .success
        }
        commands.append(command)
    }

    private func setCommandsEnabled(_ on: Bool) {
        commands.forEach { $0.isEnabled = on }
    }

    func activate(onCommand: @escaping (MediaCommand) -> Void) {
        self.onCommand = onCommand
        setCommandsEnabled(true)
        publish()
    }

    func deactivate() {
        onCommand = nil
        setCommandsEnabled(false)
        current = nil
        artwork = nil
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
    }

    func update(_ i: NowPlayingInfo) {
        current = i
        publish()
    }

    func setArtwork(_ image: UIImage?) {
        artwork = image.map { img in MPMediaItemArtwork(boundsSize: img.size) { _ in img } }
        publish()
    }

    private func publish() {
        guard onCommand != nil, let i = current, i.state != .stopped else {
            info.nowPlayingInfo = nil
            info.playbackState = .stopped
            return
        }
        var d: [String: Any] = [
            MPMediaItemPropertyTitle: i.title,
            MPMediaItemPropertyArtist: i.artist,
            MPMediaItemPropertyAlbumTitle: i.album,
            MPNowPlayingInfoPropertyPlaybackRate: i.state == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        // Progress only when the Mac knows the length. Without it, no duration and no elapsed time: no fake bar.
        if i.duration > 0 {
            d[MPMediaItemPropertyPlaybackDuration] = i.duration
            d[MPNowPlayingInfoPropertyElapsedPlaybackTime] = i.elapsed
        }
        if let a = artwork { d[MPMediaItemPropertyArtwork] = a }
        info.nowPlayingInfo = d
        info.playbackState = i.state == .playing ? .playing : .paused
    }
}

/// The Now Playing card at the top of the app: artwork (or the app icon for Mac audio) on a blurred backdrop, title,
/// subtitle, a progress bar when the length is known (otherwise a "live" equalizer), the three transport buttons and
/// the volume slider. Shown only while the Mac reports something playing or paused.
struct NowPlayingCard: View {
    let info: NowPlayingInfo
    let artwork: UIImage?
    let since: Date
    let volume: Float
    let onCommand: (MediaCommand) -> Void
    let onVolume: (Float) -> Void

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let playing = info.state == .playing
        VStack(spacing: 14) {
            VStack(spacing: 12) {
                cover
                VStack(spacing: 4) {
                    Text(info.title.isEmpty ? "Unknown title" : info.title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                    }
                }
                progress(playing: playing)
                transport(playing: playing)
            }
            volumeRow
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(backdrop)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Parts

    /// "Brave Browser · on OV's MacBook Pro", or "Artist · Album" for Music and Spotify.
    private var subtitle: String {
        [info.artist, info.album].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var cover: some View {
        Group {
            if let artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.2)
                    Image(systemName: "music.note").font(.largeTitle).foregroundColor(.secondary)
                }
            }
        }
        .frame(width: 120, height: 120)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
    }

    /// Blurred cover behind the card. Without a cover, a faint accent wash.
    private var backdrop: some View {
        ZStack {
            Color(.secondarySystemBackground)
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 28)
                    .opacity(0.45)
            } else {
                Color.accentColor.opacity(0.12)
            }
        }
        .clipped()
    }

    /// Known length: elapsed / remaining. Unknown length: live bars, animating only while playing and in the foreground.
    @ViewBuilder
    private func progress(playing: Bool) -> some View {
        if info.duration > 0 {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let raw = info.elapsed + (playing ? context.date.timeIntervalSince(since) : 0)
                let elapsed = min(max(0, raw), info.duration)
                VStack(spacing: 4) {
                    ProgressView(value: elapsed, total: info.duration)
                    HStack {
                        Text(clock(elapsed))
                        Spacer()
                        Text("-" + clock(max(0, info.duration - elapsed)))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                }
            }
        } else {
            HStack(spacing: 8) {
                LiveBars(active: playing && scenePhase == .active)
                Text("Live")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .frame(height: 24)
        }
    }

    private func transport(playing: Bool) -> some View {
        HStack(spacing: 36) {
            Button { onCommand(.previous) } label: {
                Image(systemName: "backward.end.fill").font(.system(size: 30))
            }
            Button { onCommand(.toggle) } label: {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 60))
            }
            Button { onCommand(.next) } label: {
                Image(systemName: "forward.end.fill").font(.system(size: 30))
            }
        }
        .buttonStyle(.borderless)
        .foregroundColor(.primary)
        .frame(maxWidth: .infinity)
    }

    private var volumeRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill").foregroundColor(.secondary)
            Slider(value: Binding(get: { Double(volume) }, set: { onVolume(Float($0)) }), in: 0...1)
            Image(systemName: "speaker.wave.3.fill").foregroundColor(.secondary)
        }
    }

    private func clock(_ seconds: Double) -> String {
        let t = Int(seconds.rounded(.down))
        return "\(t / 60):" + String(format: "%02d", t % 60)
    }
}

/// Four bars that move while `active` (playing, app in the foreground) and sit still otherwise.
/// TimelineView is paused when inactive, so nothing redraws in the background.
private struct LiveBars: View {
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.15, paused: !active)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<4, id: \.self) { i in
                    let speed = 3.0 + Double(i) * 0.7
                    let level = active ? 0.3 + 0.7 * abs(sin(t * speed + Double(i) * 1.3)) : 0.3
                    RoundedRectangle(cornerRadius: 1.5)
                        .frame(width: 4, height: 24 * level)
                }
            }
            .frame(height: 24, alignment: .bottom)
            .foregroundColor(.accentColor)
        }
    }
}
