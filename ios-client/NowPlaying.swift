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
    private var artworkImage: UIImage?
    private var thumbnail: Data?             // the cover, small, for the Live Activity
    private var volume: Float = 1
    private var macName = "Mac"
    private var startDate = Date()
    /// Lock-screen card (a NowPlayingLiveActivity on iOS 16.2+; nil on older systems).
    private let live: Any?

    init() {
        if #available(iOS 16.2, *) { live = NowPlayingLiveActivity() } else { live = nil }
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
    /// These stay registered while the Live Activity shows the card: headphone and remote buttons keep working.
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
        artworkImage = nil
        thumbnail = nil
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
        pushLive()
    }

    /// Mac media changed. `startDate` is the playback start on this phone's clock (elapsed time counts from it).
    func update(_ i: NowPlayingInfo, macName: String, startDate: Date) {
        current = i
        self.macName = macName
        self.startDate = startDate
        publish()
    }

    func setArtwork(_ image: UIImage?) {
        artwork = image.map { img in MPMediaItemArtwork(boundsSize: img.size) { _ in img } }
        artworkImage = image
        thumbnail = image.flatMap(NowPlayingCenter.thumbnailJPEG)
        publish()
    }

    /// The phone's volume, as shown by the Live Activity's volume bars.
    func setVolume(_ v: Float) {
        volume = v
        pushLive()
    }

    /// True while the Live Activity shows the card. Then Apple's widget (MPNowPlayingInfoCenter) is left empty.
    private var liveShowing: Bool {
        if #available(iOS 16.2, *), let l = live as? NowPlayingLiveActivity { return l.isActive }
        return false
    }

    /// Starts, updates or ends the Live Activity from the current state. Nil content (or no session) ends it.
    private func pushLive() {
        guard #available(iOS 16.2, *), let l = live as? NowPlayingLiveActivity else { return }
        guard onCommand != nil, let i = current, i.state != .stopped else {
            l.sync(nil, macName: macName)
            return
        }
        l.sync(NowPlayingContent.make(i, startDate: startDate, volume: volume, thumbnail: thumbnail), macName: macName)
    }

    private func publish() {
        pushLive()
        guard onCommand != nil, let i = current, i.state != .stopped else {
            info.nowPlayingInfo = nil
            info.playbackState = .stopped
            return
        }
        info.playbackState = i.state == .playing ? .playing : .paused
        if liveShowing {
            info.nowPlayingInfo = nil
            return
        }
        // Fallback (no Live Activity: disabled by the user, or iOS 16.0/16.1): Apple's widget as before.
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
    }

    /// A 60 x 60 JPEG of the cover, within NowPlayingContent.maxThumbnailBytes (nil when it cannot fit).
    static func thumbnailJPEG(_ image: UIImage) -> Data? {
        let side: CGFloat = 60
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        // JPEG has no alpha: an app icon (transparent corners, e.g. Brave for browser audio) would turn into a black
        // square. Images with alpha are drawn aspect-fit on a light tile instead; covers fill the square as before.
        let alpha: Bool = {
            switch image.cgImage?.alphaInfo {
            case .none?, .noneSkipFirst?, .noneSkipLast?: return false
            default: return image.cgImage != nil
            }
        }()
        let small = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            if alpha {
                UIColor(white: 0.94, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
                let inset: CGFloat = 6, box = side - 2 * inset
                let k = min(box / max(image.size.width, 1), box / max(image.size.height, 1))
                let w = image.size.width * k, h = image.size.height * k
                image.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
            } else {
                image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            }
        }
        for quality in [0.6, 0.4, 0.25] as [CGFloat] {
            if let d = small.jpegData(compressionQuality: quality), d.count <= NowPlayingContent.maxThumbnailBytes {
                return d
            }
        }
        return nil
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
                if NowPlayingButtons.showsAccessibilityHint(generic: info.source == .generic, controls: info.controls) {
                    Text("Allow Accessibility on the Mac to control playback")
                        .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
                }
            }
            if !NowPlayingButtons.volume(info.controls).isEmpty { volumeRow }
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

    /// Only the buttons whose control bit the Mac sent (see NowPlayingButtons).
    private func transport(playing: Bool) -> some View {
        HStack(spacing: 36) {
            ForEach(NowPlayingButtons.transport(info.controls), id: \.self) { b in transportButton(b, playing: playing) }
        }
        .buttonStyle(.borderless)
        .foregroundColor(.primary)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func transportButton(_ b: LockScreenButton, playing: Bool) -> some View {
        switch b {
        case .previous:
            Button { onCommand(.previous) } label: { Image(systemName: "backward.end.fill").font(.system(size: 30)) }
        case .playPause:
            Button { onCommand(.toggle) } label: {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 60))
            }
        case .next:
            Button { onCommand(.next) } label: { Image(systemName: "forward.end.fill").font(.system(size: 30)) }
        case .volumeDown, .volumeUp:
            EmptyView()
        }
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
