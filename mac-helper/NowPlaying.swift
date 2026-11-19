import AppKit
import ApplicationServices
import CoreAudio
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
/// For "Playing on Mac" (generic audio) the title and icon come from the app behind the audio: Core Audio process
/// objects (macOS 14.4+), then NSWorkspace. Without them the Audio Bridge icon is used.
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

    /// What the phone shows for Mac audio: the app behind it, or the plain fallback.
    private struct Generic {
        let key: String          // app bundle path, "" for the fallback
        let appName: String      // "" for the fallback
        var pid: pid_t          // the app's main process, 0 if not running
        let macName: String
        var observed: Bool      // the window title is watched (Accessibility granted and pid known)
        var windowTitle: String? // cleaned title of the focused window, nil until read
        let cover: Cover?

        static let fallback = Generic(key: "", appName: "", pid: 0, macName: "", observed: false,
                                      windowTitle: nil, cover: nil)

        /// Title / artist / album on the phone. Observed: the window title, then the app name as artist.
        /// Not observed: the app name as title. The album says which Mac it plays on.
        var texts: (title: String, artist: String, album: String) {
            if appName.isEmpty { return ("Playing on Mac", "", "") }
            let album = "on \(macName)"
            if observed { return (windowTitle ?? appName, appName, album) }
            return (appName, "", album)
        }
    }

    /// Same value as DeviceIO.publicUID and the driver's kPublicDeviceUID.
    private static let publicUID = "com.hasslefree.iphoneaudio.public"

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
    /// Mac audio: playing while it flows; kept as paused for 10 min after it stops or the user pauses it.
    private var playback = GenericPlayback<Generic>()
    private var holdExpiry: DispatchWorkItem?
    /// Set by AppState: whether the public device's output volume is settable (the volume bit of `controls`).
    var volumeAvailable: () -> Bool = { false }
    private var axNoticeLogged = false
    private var processListBlock: AudioObjectPropertyListenerBlock?
    private var heartbeat: DispatchSourceTimer?
    private let scripts = DispatchQueue(label: "nowplaying.applescript")
    /// Window title of the generic app. Exists only while Mac audio flows (see leaveGeneric).
    private lazy var windowTitles: WindowTitleWatcher = {
        let w = WindowTitleWatcher()
        w.onTitle = { [weak self] raw in self?.windowTitleChanged(raw) }
        return w
    }()

    // MARK: - Session lifecycle (main queue)

    /// A session with the capability is up. `send` writes into it; `sendingAudio` is the current Mac-audio state.
    func start(sendingAudio: Bool, send: @escaping (Packet) -> Void) {
        guard !isActive else { return }
        isActive = true
        self.send = send
        self.sendingAudio = sendingAudio
        playback.clear()
        axNoticeLogged = false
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
        if sendingAudio { enterGeneric() }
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
        leaveGeneric()
        playback.clear()           // a disconnect ends the paused entry too
        scheduleHoldExpiry()       // nothing held now: cancels the expiry timer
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
        if on { enterGeneric() } else { leaveGeneric() }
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
        if st == .playing {
            playback.otherSourceStarted()
            scheduleHoldExpiry()
        }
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

    /// Music or Spotify playing > Mac audio playing > Music or Spotify paused > Mac audio paused > stopped.
    private func resolve(now: TimeInterval) -> (info: NowPlayingInfo, player: Player?) {
        let playing = players.values.filter { $0.state == .playing }.max { $0.at < $1.at }
        if let p = playing { return (info(for: p, now: now), p) }
        if let g = playback.playing { return (genericInfo(g, state: .playing), nil) }
        if let p = players.values.filter({ $0.state == .paused }).max(by: { $0.at < $1.at }) {
            return (info(for: p, now: now), p)
        }
        if let g = playback.pausedItem(now: now) { return (genericInfo(g, state: .paused), nil) }
        return (NowPlayingInfo(state: .stopped, source: .generic, duration: 0, elapsed: 0, artworkID: 0,
                               title: "", artist: "", album: "",
                               controls: NowPlaying.controls(source: .generic, axTrusted: false,
                                                             volumeAvailable: volumeAvailable())), nil)
    }

    private func info(for p: Player, now: TimeInterval) -> NowPlayingInfo {
        var artworkID: UInt32 = 0
        if let c = cover, c.key == p.key { artworkID = c.id }
        return NowPlayingInfo(state: p.state, source: p.source, duration: p.duration, elapsed: p.elapsed(now: now),
                              artworkID: artworkID, title: p.title, artist: p.artist, album: p.album,
                              controls: NowPlaying.controls(source: p.source, axTrusted: NowPlaying.mediaKeysTrusted,
                                                            volumeAvailable: volumeAvailable()))
    }

    /// Mac audio, or its paused entry, as the phone shows it.
    private func genericInfo(_ g: Generic, state: NowPlayingState) -> NowPlayingInfo {
        let t = g.texts
        return NowPlayingInfo(state: state, source: .generic, duration: 0, elapsed: 0,
                              artworkID: g.cover?.id ?? 0, title: t.title, artist: t.artist, album: t.album,
                              controls: NowPlaying.controls(source: .generic, axTrusted: NowPlaying.mediaKeysTrusted,
                                                            volumeAvailable: volumeAvailable()))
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
        } else if player == nil {
            coverKey = nil     // a track played again later gets its cover fetched again
        }
        let key = "\(info.state.rawValue)|\(info.source.rawValue)|\(info.title)|\(info.artist)|\(info.album)|\(info.duration)|\(info.artworkID)|\(info.controls)"
        if force || key != sentKey {
            sentKey = key
            emit(.nowPlaying(info))
            if let c = coverFor(info), coverSent != c.id {
                coverSent = c.id
                sendCover(c)
            }
        }
        syncHeartbeat(info.state)
    }

    /// The cover that `info` refers to: the app icon for generic audio, otherwise the current track's cover.
    private func coverFor(_ info: NowPlayingInfo) -> Cover? {
        let c = info.source == .generic ? playback.item?.cover : cover
        return c?.id == info.artworkID ? c : nil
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

    private func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// One timer for the paused entry's end (no polling). Cancelled when nothing is held any more.
    private func scheduleHoldExpiry() {
        holdExpiry?.cancel()
        holdExpiry = nil
        guard let at = playback.holdExpiry else { return }
        let work = DispatchWorkItem { [weak self] in self?.holdExpired() }
        holdExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at - uptime()), execute: work)
    }

    private func holdExpired() {
        holdExpiry = nil
        guard isActive else { return }
        playback.expire(now: uptime())
        refresh()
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

    // MARK: - Mac audio source ("Playing on Mac")

    /// Mac audio started flowing: find the app behind it, and listen for process-list changes while it flows.
    private func enterGeneric() {
        loadGeneric()
        installProcessListListener()
        if !NowPlaying.mediaKeysTrusted && !axNoticeLogged {
            axNoticeLogged = true
            usbLog.info("generic audio: Accessibility not granted, so play/pause/next/previous are off on the phone")
        }
    }

    /// Mac audio stopped (or the session ended). The item stays as paused for `GenericPlayback.holdSeconds`.
    private func leaveGeneric() {
        removeProcessListListener()
        windowTitles.stop()
        playback.paused(now: uptime())
        scheduleHoldExpiry()
    }

    /// Core Audio reads and one icon render. Runs on a change of the Mac audio episode only, never on a timer.
    /// The icon is rendered again only when the app changes. The window title is watched while the app is known.
    private func loadGeneric() {
        let macName = Host.current().localizedName ?? "Mac"
        if #available(macOS 14.4, *) {
            let me = getpid()
            let ordered = AudioProcessPick.ordered(AudioProcesses.candidates().filter { $0.pid != me },
                                                   publicUID: NowPlaying.publicUID)
            for c in ordered {
                guard let url = NowPlaying.appURL(for: c) else { continue }
                let pid = NowPlaying.mainPID(of: url)
                let observed = pid > 0 && WindowTitleWatcher.trusted
                if var same = playback.item, same.key == url.path {
                    // Same app as before (playing or paused): keep its cover, follow a restarted process.
                    same.pid = pid
                    same.observed = observed
                    playback.audioStarted(same)
                    watchWindowTitle(pid: observed ? pid : 0)
                    return
                }
                playback.audioStarted(Generic(key: url.path, appName: NowPlaying.displayName(url), pid: pid,
                                              macName: macName, observed: observed, windowTitle: nil,
                                              cover: makeCover(key: url.path, NowPlaying.iconJPEG(url))))
                watchWindowTitle(pid: observed ? pid : 0)
                return
            }
        }
        // Older macOS, or no app found: the plain title with the Audio Bridge icon.
        watchWindowTitle(pid: 0)
        if let same = playback.item, same.key == "" {
            playback.audioStarted(same)
            return
        }
        playback.audioStarted(Generic(key: "", appName: "", pid: 0, macName: macName, observed: false,
                                      windowTitle: nil, cover: makeCover(key: "", NowPlaying.iconJPEG(Bundle.main.bundleURL))))
    }

    /// pid 0 stops the watch. Otherwise the watcher follows that app's focused window.
    private func watchWindowTitle(pid: pid_t) {
        if pid > 0 { windowTitles.start(pid: pid) } else { windowTitles.stop() }
    }

    /// Main queue. The debounced focused-window title (raw), cleaned of the browser's app-name suffix.
    private func windowTitleChanged(_ raw: String?) {
        guard isActive, var g = playback.playing, g.observed else { return }
        let names = [g.appName, g.appName.replacingOccurrences(of: " Browser", with: "")]
        let cleaned = WindowTitleText.clean(raw, appNames: names)
        guard g.windowTitle != cleaned else { return }
        g.windowTitle = cleaned
        playback.audioStarted(g)
        refresh()
    }

    private func makeCover(key: String, _ jpeg: Data?) -> Cover? {
        jpeg.map { Cover(key: key, id: Artwork.id(for: $0), jpeg: $0) }
    }

    private func processListChanged() {
        guard isActive, sendingAudio else { return }
        loadGeneric()
        refresh()
    }

    private func installProcessListListener() {
        guard #available(macOS 14.4, *), processListBlock == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.processListChanged() }
        processListBlock = block
        HAL.listen(AudioObjectID(kAudioObjectSystemObject), HAL.address(kAudioHardwarePropertyProcessObjectList), block)
    }

    private func removeProcessListListener() {
        guard #available(macOS 14.4, *), let block = processListBlock else { return }
        processListBlock = nil
        HAL.unlisten(AudioObjectID(kAudioObjectSystemObject), HAL.address(kAudioHardwarePropertyProcessObjectList), block)
    }

    /// The app behind a Core Audio process: its bundle ID first. Browser and media helper processes have no app of
    /// their own, so their parent processes are checked too. Helper bundles nested inside an app resolve to that app.
    private static func appURL(for c: AudioProcessPick.Candidate) -> URL? {
        if let bid = c.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            return outermostApp(url)
        }
        var pid = c.pid
        for _ in 0..<8 {
            if let app = NSRunningApplication(processIdentifier: pid), let url = app.bundleURL { return outermostApp(url) }
            guard let parent = parentPID(of: pid), parent > 1, parent != pid else { return nil }
            pid = parent
        }
        return nil
    }

    /// "/Applications/Brave Browser.app/Contents/Frameworks/.../Brave Browser Helper.app" -> "/Applications/Brave Browser.app".
    static func outermostApp(_ url: URL) -> URL {
        let parts = url.pathComponents
        guard let i = parts.firstIndex(where: { $0.hasSuffix(".app") }), i >= 1 else { return url }
        return URL(fileURLWithPath: "/" + parts[1...i].joined(separator: "/"), isDirectory: true)
    }

    /// The main process of the app at `url` (0 when it is not running).
    private static func mainPID(of url: URL) -> pid_t {
        let target = url.standardizedFileURL.path.trimmingCharacters(in: ["/"])
        let app = NSWorkspace.shared.runningApplications.first {
            $0.bundleURL.map { $0.standardizedFileURL.path.trimmingCharacters(in: ["/"]) == target } ?? false
        }
        return app?.processIdentifier ?? 0
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.stride else { return nil }
        return info.kp_eproc.e_ppid
    }

    private static func displayName(_ url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// The app icon as a 300 x 300 JPEG (quality 0.7), like the Music and Spotify covers.
    static func iconJPEG(_ appURL: URL) -> Data? {
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        let side: CGFloat = 300
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 300,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let saved = NSGraphicsContext.current
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.current = saved
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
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

    /// Accessibility granted or revoked: window titles and the generic controls change, so re-read and resend.
    func accessibilityChanged() {
        guard isActive else { return }
        usbLog.info("accessibility \(NowPlaying.mediaKeysTrusted ? "granted" : "not granted", privacy: .public)")
        if sendingAudio { loadGeneric() }
        refresh(force: true)
    }

    /// One command from the phone (setVolume never gets here: AppState sends it to VolumeSync). Main queue.
    /// Music and Spotify go to AppleScript. Generic audio goes to a media key, or is ignored with the reason logged.
    func handle(_ cmd: MediaCommand) {
        guard isActive else { return }
        switch cmd {
        case .requestArtwork(let id):
            if let c = [cover, playback.item?.cover].compactMap({ $0 }).first(where: { $0.id == id }) {
                coverSent = c.id
                sendCover(c)
                usbLog.info("path cover: resent artwork \(id, privacy: .public)")
            } else {
                usbLog.info("ignored requestArtwork \(id, privacy: .public): no cover with that id")
            }
        case .setVolume:
            return
        case .toggle, .play, .pause, .next, .previous, .seek:
            let (info, _) = resolve(now: uptime())
            let src = "\(info.source)", st = "\(info.state)"
            usbLog.info("playback \(String(describing: cmd), privacy: .public) (source \(src, privacy: .public), state \(st, privacy: .public))")
            if info.source == .music || info.source == .spotify {
                let app = info.source == .music ? "Music" : "Spotify"
                guard let action = NowPlaying.action(for: cmd) else {
                    usbLog.info("ignored: no AppleScript for this command")
                    return
                }
                usbLog.info("path applescript \(app, privacy: .public) \(action, privacy: .public)")
                scripts.async { _ = NowPlaying.run(NowPlaying.commandScript(app: app, action: action)) }
                return
            }
            let shown: GenericShown = info.state == .playing ? .playing : (info.state == .paused ? .paused : .none)
            switch NowPlaying.genericRoute(cmd, shown: shown, trusted: NowPlaying.mediaKeysTrusted) {
            case .ignored(let why):
                usbLog.info("ignored: \(why, privacy: .public)")
            case .mediaKey(let key):
                usbLog.info("path mediakey \(key, privacy: .public)")
                NowPlaying.postMediaKey(key)
                if shown == .playing, cmd == .pause || cmd == .toggle {
                    // The key pauses the audio: show paused now, and keep the entry for play.
                    playback.paused(now: uptime())
                    scheduleHoldExpiry()
                    refresh()
                }
            }
        }
    }

    // MARK: - Media keys (Accessibility)

    static var mediaKeysTrusted: Bool { AXIsProcessTrusted() }

    /// The `controls` bitmask for a source. Music and Spotify: everything but volume. Generic audio: transport only
    /// while Accessibility is granted (it needs the media keys), never seek. Volume whenever the device's volume is settable.
    static func controls(source: NowPlayingSource, axTrusted: Bool, volumeAvailable: Bool) -> UInt8 {
        var c: UInt8 = 0
        switch source {
        case .music, .spotify: c = MediaControl.all & ~MediaControl.volume
        case .generic: c = axTrusted ? (MediaControl.playPause | MediaControl.next | MediaControl.previous) : 0
        }
        if volumeAvailable { c |= MediaControl.volume }
        return c
    }

    /// What a playback command does for generic audio. Pure (the harness tests it).
    static func genericRoute(_ cmd: MediaCommand, shown: GenericShown, trusted: Bool) -> GenericRoute {
        switch cmd {
        case .seek: return .ignored("generic audio has no seek")
        case .requestArtwork, .setVolume: return .ignored("not a playback command")
        case .toggle, .play, .pause, .next, .previous: break
        }
        if shown == .none { return .ignored("no Mac audio playing or paused") }
        if !trusted { return .ignored("Accessibility not granted") }
        switch cmd {
        case .play where shown == .playing: return .ignored("already playing")
        case .pause where shown == .paused: return .ignored("already paused")
        case .next: return .mediaKey(17)
        case .previous: return .mediaKey(18)
        default: return .mediaKey(16)      // play/pause key: toggles the audio
        }
    }

    /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
    static func requestMediaKeysAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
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
        case .requestArtwork, .setVolume: return nil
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

/// Which client process makes the Mac audio that reaches the phone. Pure logic (the harness tests it).
/// AudioProcesses below reads the Core Audio objects.
enum AudioProcessPick {
    struct Candidate: Equatable {
        let pid: Int32
        let bundleID: String?
        let runningOutput: Bool
        let deviceUIDs: [String]     // output devices the process uses
    }

    /// Running output processes only. Those writing to the public device come first (that is the audio the phone
    /// hears); the others follow in their given order as the fallback.
    static func ordered(_ all: [Candidate], publicUID: String) -> [Candidate] {
        let running = all.filter { $0.runningOutput }
        return running.filter { $0.deviceUIDs.contains(publicUID) }
            + running.filter { !$0.deviceUIDs.contains(publicUID) }
    }
}

/// Core Audio process objects (macOS 14.4+, official API): the client processes, their bundle IDs and devices.
@available(macOS 14.4, *)
enum AudioProcesses {
    static func candidates() -> [AudioProcessPick.Candidate] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        return objectIDs(system, HAL.address(kAudioHardwarePropertyProcessObjectList)).compactMap {
            (obj: AudioObjectID) -> AudioProcessPick.Candidate? in
            guard let pid: Int32 = HAL.value(obj, HAL.address(kAudioProcessPropertyPID), initial: Int32(0)) else {
                return nil
            }
            let running: UInt32? = HAL.value(obj, HAL.address(kAudioProcessPropertyIsRunningOutput), initial: UInt32(0))
            let bundle: CFString? = HAL.retained(obj, HAL.address(kAudioProcessPropertyBundleID)).value
            let devices = objectIDs(obj, HAL.address(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput))
            return AudioProcessPick.Candidate(pid: pid, bundleID: bundle as String?,
                                              runningOutput: (running ?? 0) != 0,
                                              deviceUIDs: devices.compactMap(deviceUID))
        }
    }

    private static func deviceUID(_ dev: AudioObjectID) -> String? {
        let uid: CFString? = HAL.retained(dev, HAL.address(kAudioDevicePropertyDeviceUID)).value
        return uid as String?
    }

    private static func objectIDs(_ obj: AudioObjectID, _ address: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var a = address
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size >= stride else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size / stride))
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
}

/// Mac audio as the phone sees it: playing while it flows, and paused (same app, kept for play) for `holdSeconds`
/// after it stops or the user pauses it. Replaced by another source; cleared on disconnect. Pure: the harness tests it.
struct GenericPlayback<Item> {
    static var holdSeconds: Double { 600 }

    private(set) var playing: Item?
    private(set) var held: Item?
    private var heldAt: TimeInterval = 0

    /// The playing item, else the held one (even past its hold: `expire` removes that).
    var item: Item? { playing ?? held }

    /// Mac audio started, or changed app: this item plays, and no paused entry remains.
    mutating func audioStarted(_ item: Item) {
        playing = item
        held = nil
    }

    /// Audio stopped, or the user paused it: the playing item is kept as paused from `now`.
    mutating func paused(now: TimeInterval) {
        guard let p = playing else { return }
        playing = nil
        held = p
        heldAt = now
    }

    /// Music or Spotify started playing: the paused Mac-audio entry gives way.
    mutating func otherSourceStarted() { held = nil }

    /// Disconnect: nothing kept.
    mutating func clear() {
        playing = nil
        held = nil
    }

    /// Removes the paused entry once its hold has run out.
    mutating func expire(now: TimeInterval) {
        if held != nil, now - heldAt >= Self.holdSeconds { held = nil }
    }

    /// When the paused entry runs out (nil when nothing is held).
    var holdExpiry: TimeInterval? { held == nil ? nil : heldAt + Self.holdSeconds }

    /// The paused item while its hold lasts.
    func pausedItem(now: TimeInterval) -> Item? {
        guard let h = held, now - heldAt < Self.holdSeconds else { return nil }
        return h
    }
}

/// What the phone currently shows for Mac audio.
enum GenericShown: Equatable { case playing, paused, none }

/// What a playback command does for generic audio: a media key, or nothing (the reason is logged).
enum GenericRoute: Equatable {
    case mediaKey(Int)
    case ignored(String)
}
