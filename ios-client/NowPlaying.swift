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
            MPNowPlayingInfoPropertyElapsedPlaybackTime: i.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: i.state == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if i.duration > 0 { d[MPMediaItemPropertyPlaybackDuration] = i.duration }
        if let a = artwork { d[MPMediaItemPropertyArtwork] = a }
        info.nowPlayingInfo = d
        info.playbackState = i.state == .playing ? .playing : .paused
    }
}

/// The Now Playing card at the top of the app: artwork, title, artist, a progress bar that counts locally,
/// and the three buttons. Shown only while the Mac reports something playing or paused.
struct NowPlayingCard: View {
    let info: NowPlayingInfo
    let artwork: UIImage?
    let since: Date
    let onCommand: (MediaCommand) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let playing = info.state == .playing
            let raw = info.elapsed + (playing ? context.date.timeIntervalSince(since) : 0)
            let elapsed = info.duration > 0 ? min(max(0, raw), info.duration) : max(0, raw)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    cover
                    VStack(alignment: .leading, spacing: 2) {
                        Text(info.title.isEmpty ? "Unknown title" : info.title)
                            .font(.headline)
                            .lineLimit(2)
                        if !info.artist.isEmpty {
                            Text(info.artist)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        if !info.album.isEmpty {
                            Text(info.album)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                if info.duration > 0 {
                    ProgressView(value: elapsed, total: info.duration)
                    HStack {
                        Text(clock(elapsed))
                        Spacer()
                        Text("-" + clock(max(0, info.duration - elapsed)))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                }
                HStack(spacing: 40) {
                    Button { onCommand(.previous) } label: { Image(systemName: "backward.fill") }
                    Button { onCommand(.toggle) } label: { Image(systemName: playing ? "pause.fill" : "play.fill") }
                    Button { onCommand(.next) } label: { Image(systemName: "forward.fill") }
                }
                .font(.title2)
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 4)
        }
    }

    private var cover: some View {
        Group {
            if let artwork {
                Image(uiImage: artwork).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.2)
                    Image(systemName: "music.note").foregroundColor(.secondary)
                }
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func clock(_ seconds: Double) -> String {
        let t = Int(seconds.rounded(.down))
        return "\(t / 60):" + String(format: "%02d", t % 60)
    }
}
