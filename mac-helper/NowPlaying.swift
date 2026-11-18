import AppKit
import ApplicationServices
import Foundation
import ImageIO

/// Now playing for the iPhone: the track of Music or Spotify (or "Playing on Mac" while Mac audio flows to the
/// phone), sent over the secure session, plus play / pause / next / previous / seek from the phone.
///
/// Sources, all official:
///   - the public distributed notifications of Music and Spotify (their own playback state, no polling);
///   - AppleScript of Music and Spotify. Every script sits inside `if application "X" is running`, so nothing
///     is ever launched;
///   - media-key events for everything else (needs Accessibility).
/// The private now-playing framework is not used (macOS 15.4+ blocks it for third-party apps).
///
/// Active only while a session with the capability exists. Main queue, except AppleScript (own serial queue).
final class NowPlaying {
    private struct Player {
        var source: NowPlayingSource
        var state: NowPlayingState
        var title: String
        var artist: String
        var album: String
        var duration: Double     // seconds, 0 = unknown
        var position: Double     // seconds, as of `at`
        var at: TimeInterval     // uptime when the position was read

        var key: String { "\(source.rawValue)|\(title)|\(artist)|\(album)" }

        func elapsed(now: TimeInterval) -> Double {
            var e = position + (state == .playing ? now - at : 0)
            if duration > 0 { e = min(e, duration) }
            return max(e, 0)
        }
    }

    private struct Cover {
        let key: String          // track key the cover belongs to
        let id: UInt32
        let jpeg: Data
    }

    private(set) var isActive = false
    /// Main queue. Writes one inner packet into the session's secure transport.
    private var send: ((Packet) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var sendingAudio = false
    private var players: [NowPlayingSource: Player] = [:]
    private var sentKey: String?
    private var coverKey: String?      // track whose cover was requested (or fetched)
    private var cover: Cover?
    private var coverSent: UInt32 = 0
    private var heartbeat: DispatchSourceTimer?
    private let scripts = DispatchQueue(label: "nowplaying.applescript")

    // MARK: - Session lifecycle (main queue)

    /// A session with the capability is up. `send` writes into it; `sendingAudio` is the current Mac-audio state.
    func start(sendingAudio: Bool, send: @escaping (Packet) -> Void) {
        guard !isActive else { return }
        isActive = true
        self.send = send
        self.sendingAudio = sendingAudio
        players = [:]
        sentKey = nil
        coverKey = nil
        cover = nil
        coverSent = 0

        let center = DistributedNotificationCenter.default()
        observers = [
            center.addObserver(forName: NSNotification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] n in
                self?.musicNotification(n.userInfo)
            },
            center.addObserver(forName: NSNotification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] n in
                self?.spotifyNotification(n.userInfo)
            },
        ]
        queryRunningPlayers()
        refresh(force: true)
    }

    /// The session ended. Nothing is sent; the phone clears its own state when the link goes away.
    func stop() {
        guard isActive else { return }
        isActive = false
        send = nil
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        observers = []
        heartbeat?.cancel()
        heartbeat = nil
        players = [:]
        sentKey = nil
        coverKey = nil
        cover = nil
        coverSent = 0
    }

    /// Mac audio started or stopped flowing to the phone.
    func setSendingAudio(_ on: Bool) {
        guard isActive, sendingAudio != on else { return }
        sendingAudio = on
        refresh()
    }

    // MARK: - Inputs

    private func musicNotification(_ info: [AnyHashable: Any]?) {
        guard let info else { return }
        ingest(.music, state: info["Player State"] as? String, position: optionalNumber(info["Player Position"]),
               durationSeconds: number(info["Total Time"]) / 1000,
               title: text(info["Name"]), artist: text(info["Artist"]), album: text(info["Album"]))
    }

    private func spotifyNotification(_ info: [AnyHashable: Any]?) {
        guard let info else { return }
        ingest(.spotify, state: info["Player State"] as? String, position: optionalNumber(info["Playback Position"]),
               durationSeconds: number(info["Duration"]) / 1000,
               title: text(info["Name"]), artist: text(info["Artist"]), album: text(info["Album"]))
    }

    /// One playback snapshot from a notification or the session-start query.
    private func ingest(_ source: NowPlayingSource, state: String?, position: Double?, durationSeconds: Double,
                        title: String, artist: String, album: String) {
        guard isActive, let st = NowPlaying.playbackState(state) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let old = players[source]
        let pos = position ?? old?.elapsed(now: now) ?? 0
        let player = Player(source: source, state: st, title: title, artist: artist, album: album,
                            duration: max(0, durationSeconds), position: pos, at: now)
        players[source] = player
        // A position far from where the same track was (a seek) is sent at once, not on the 15 s beat.
        var seeked = false
        if let o = old, o.key == player.key, abs(o.elapsed(now: now) - player.elapsed(now: now)) > 1.5 {
            seeked = true
        }
        refresh(force: seeked)
    }

    /// Session start: one AppleScript read per running player. Skipped for players that are not running.
    private func queryRunningPlayers() {
        scripts.async { [weak self] in
            let music = NowPlaying.run(NowPlaying.queryScript(app: "Music"))
            let spotify = NowPlaying.run(NowPlaying.queryScript(app: "Spotify"))
            DispatchQueue.main.async { [weak self] in
                self?.applyQuery(.music, music)
                self?.applyQuery(.spotify, spotify)
            }
        }
    }

    private func applyQuery(_ source: NowPlayingSource, _ d: NSAppleEventDescriptor?) {
        guard isActive, let text = d?.stringValue, !text.isEmpty else { return }
        let f = text.components(separatedBy: "\t")
        if f.count < 6 {
            ingest(source, state: "stopped", position: nil, durationSeconds: 0, title: "", artist: "", album: "")
            return
        }
        // Music reports seconds; Spotify reports milliseconds.
        let raw = Double(f[2]) ?? 0
        ingest(source, state: f[0], position: Double(f[1]),
               durationSeconds: source == .spotify ? raw / 1000 : raw,
               title: f[3], artist: f[4], album: f[5])
    }

    // MARK: - What the phone sees

    /// Music or Spotify playing > Mac audio flowing > Music or Spotify paused > stopped.
    private func resolve(now: TimeInterval) -> (info: NowPlayingInfo, player: Player?) {
        let playing = players.values.filter { $0.state == .playing }.max { $0.at < $1.at }
        if let p = playing { return (info(for: p, now: now), p) }
        if sendingAudio {
            return (NowPlayingInfo(state: .playing, source: .generic, duration: 0, elapsed: 0, artworkID: 0,
                                   title: "Playing on Mac", artist: "", album: ""), nil)
        }
        if let p = players.values.filter({ $0.state == .paused }).max(by: { $0.at < $1.at }) {
            return (info(for: p, now: now), p)
        }
        return (NowPlayingInfo(state: .stopped, source: .generic, duration: 0, elapsed: 0, artworkID: 0,
                               title: "", artist: "", album: ""), nil)
    }

    private func info(for p: Player, now: TimeInterval) -> NowPlayingInfo {
        var artworkID: UInt32 = 0
        if let c = cover, c.key == p.key { artworkID = c.id }
        return NowPlayingInfo(state: p.state, source: p.source, duration: p.duration, elapsed: p.elapsed(now: now),
                              artworkID: artworkID, title: p.title, artist: p.artist, album: p.album)
    }

    /// Sends the current state when something visible changed (or `force`). Starts the 15 s beat while playing.
    private func refresh(force: Bool = false) {
        guard isActive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let (info, player) = resolve(now: now)

        if let p = player, coverKey != p.key {
            coverKey = p.key
            cover = nil
            fetchCover(for: p)
        }
        let key = "\(info.state.rawValue)|\(info.source.rawValue)|\(info.title)|\(info.artist)|\(info.album)|\(info.duration)|\(info.artworkID)"
        if force || key != sentKey {
            sentKey = key
            emit(.nowPlaying(info))
            if let c = cover, c.id == info.artworkID, coverSent != c.id {
                coverSent = c.id
                sendCover(c)
            }
        }
        syncHeartbeat(info.state)
    }

    private func syncHeartbeat(_ state: NowPlayingState) {
        if state == .playing {
            guard heartbeat == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(1))
            t.setEventHandler { [weak self] in self?.refresh(force: true) }
            t.resume()
            heartbeat = t
        } else if let t = heartbeat {
            t.cancel()
            heartbeat = nil
        }
    }

    private func emit(_ p: Packet) {
        send?(p)
    }

    private func sendCover(_ c: Cover) {
        for chunk in Artwork.chunks(id: c.id, jpeg: c.jpeg) {
            emit(.artworkChunk(chunk))
        }
    }

    // MARK: - Cover art

    private func fetchCover(for p: Player) {
        let key = p.key
        let source = p.source
        scripts.async { [weak self] in
            let data: Data?
            switch source {
            case .music:
                data = NowPlaying.run(NowPlaying.musicCoverScript)?.data
            case .spotify:
                data = NowPlaying.spotifyCoverURL().flatMap(NowPlaying.download)
            case .generic:
                data = nil
            }
            let jpeg = data.flatMap(NowPlaying.jpeg(from:))
            DispatchQueue.main.async { [weak self] in
                self?.coverFetched(key: key, jpeg: jpeg)
            }
        }
    }

    private func coverFetched(key: String, jpeg: Data?) {
        guard isActive, coverKey == key, let jpeg, !jpeg.isEmpty else { return }
        cover = Cover(key: key, id: Artwork.id(for: jpeg), jpeg: jpeg)
        refresh()
    }

    /// Resized to at most 300 x 300 and JPEG at quality 0.7, as the protocol specifies.
    static func jpeg(from data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 300,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return out as Data
    }

    /// Download on the AppleScript queue (never the main queue), 5 s limit.
    private static func download(_ url: URL) -> Data? {
        final class Box { var data: Data? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { box.data = data }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 6)
        return box.data
    }

    // MARK: - Commands from the phone (main queue)

    func handle(_ cmd: MediaCommand) {
        guard isActive else { return }
        switch cmd {
        case .requestArtwork(let id):
            if let c = cover, c.id == id {
                coverSent = c.id
                sendCover(c)
            }
        case .toggle, .play, .pause, .next, .previous, .seek:
            let (info, _) = resolve(now: ProcessInfo.processInfo.systemUptime)
            if info.source == .music || info.source == .spotify {
                let app = info.source == .music ? "Music" : "Spotify"
                guard let action = NowPlaying.action(for: cmd) else { return }
                scripts.async { _ = NowPlaying.run(NowPlaying.commandScript(app: app, action: action)) }
            } else if case .seek = cmd {
                return      // generic audio has no seek
            } else {
                guard NowPlaying.mediaKeysTrusted else { return }
                NowPlaying.postMediaKey(NowPlaying.mediaKeyCode(for: cmd))
            }
        }
    }

    // MARK: - Media keys (Accessibility)

    static var mediaKeysTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
    static func requestMediaKeysAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // NX_KEYTYPE_PLAY = 16, NX_KEYTYPE_NEXT = 17, NX_KEYTYPE_PREVIOUS = 18.
    private static func mediaKeyCode(for cmd: MediaCommand) -> Int {
        switch cmd {
        case .next: return 17
        case .previous: return 18
        default: return 16      // play, pause and toggle all use the play/pause key
        }
    }

    /// Key down and key up as system-defined events (subtype 8), posted at the HID level.
    private static func postMediaKey(_ key: Int) {
        for down in [true, false] {
            let state = down ? 0xA : 0xB            // NX_KEYDOWN / NX_KEYUP
            let data1 = (key << 16) | (state << 8)
            guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                                 modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                                 timestamp: 0, windowNumber: 0, context: nil,
                                                 subtype: 8, data1: data1, data2: -1) else { continue }
            event.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: - AppleScript

    // Each script below runs only inside an `if application … is running` guard, so Music or Spotify is never launched.

    private static func queryScript(app: String) -> String {
        """
        if application "\(app)" is running then
          tell application "\(app)"
            if player state is stopped then return "stopped"
            set t to current track
            set d to duration of t
            return (player state as text) & tab & (player position as text) & tab & (d as text) & tab & (name of t) & tab & (artist of t) & tab & (album of t)
          end tell
        end if
        """
    }

    private static let musicCoverScript = """
        if application "Music" is running then
          tell application "Music" to return raw data of artwork 1 of current track
        end if
        """

    private static func spotifyCoverURL() -> URL? {
        let script = """
            if application "Spotify" is running then
              tell application "Spotify" to return artwork url of current track
            end if
            """
        return run(script)?.stringValue.flatMap(URL.init(string:))
    }

    private static func action(for cmd: MediaCommand) -> String? {
        switch cmd {
        case .toggle: return "playpause"
        case .play: return "play"
        case .pause: return "pause"
        case .next: return "next track"
        case .previous: return "previous track"
        case .seek(let p): return String(format: "set player position to %.3f", p)
        case .requestArtwork: return nil
        }
    }

    private static func commandScript(app: String, action: String) -> String {
        "if application \"\(app)\" is running then tell application \"\(app)\" to \(action)"
    }

    /// Runs on `scripts` only.
    private static func run(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&error)
    }

    private static func playbackState(_ s: String?) -> NowPlayingState? {
        switch s?.lowercased() {
        case "playing": return .playing
        case "paused": return .paused
        case "stopped": return .stopped
        default: return nil
        }
    }

    private func number(_ v: Any?) -> Double {
        (v as? NSNumber)?.doubleValue ?? 0
    }

    /// nil when the key is absent: the caller then keeps the extrapolated position.
    private func optionalNumber(_ v: Any?) -> Double? {
        (v as? NSNumber)?.doubleValue
    }

    private func text(_ v: Any?) -> String {
        (v as? String) ?? ""
    }
}
