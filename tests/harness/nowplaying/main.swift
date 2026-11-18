// Harness for the now-playing feature. Compiled against the REAL shared/Protocol.swift, shared/SecureLink.swift,
// shared/SecureStores.swift and shared/Artwork.swift. The Mac and iPhone glue (AppleScript, MediaPlayer, CoreAudio)
// cannot be compiled standalone; those parts are gated by the build and by grep instead.
import CryptoKit
import Foundation

var failures = 0
var passes = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if cond { passes += 1 } else { failures += 1 }
}

/// Deterministic PRNG so the shuffles and the payload are the same on every run.
struct LCG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

func sends(_ e: [LinkEvent]) -> [Packet] {
    e.compactMap { if case .send(let p) = $0 { return p }; return nil }
}
func estab(_ e: [LinkEvent]) -> (SecureSession, PairedPeer, Bool)? {
    for x in e { if case .established(let s, let p, let b) = x { return (s, p, b) } }
    return nil
}

/// Encode, then decode the bytes as the wire would deliver them.
func wire(_ p: Packet) -> Packet? { Packet.decode(p.encode()) }

func info(_ title: String = "Song", artist: String = "Artist", album: String = "Album",
          state: NowPlayingState = .playing, source: NowPlayingSource = .music,
          duration: Double = 215.5, elapsed: Double = 12.25, artworkID: UInt32 = 0xABCD_1234) -> NowPlayingInfo {
    NowPlayingInfo(state: state, source: source, duration: duration, elapsed: elapsed,
                   artworkID: artworkID, title: title, artist: artist, album: album)
}

// MARK: (A) Codecs: nowPlaying

do {
    let original = info("Ça va 🎵 日本語", artist: "Björk", album: "Ünïcödé Ö")
    let got = wire(.nowPlaying(original))?.nowPlayingValue
    check(got == original, "nowPlaying round-trip with unicode title, artist, album")

    let fractional = info(duration: 215.123456, elapsed: 0.0009765625)
    check(wire(.nowPlaying(fractional))?.nowPlayingValue == fractional, "nowPlaying round-trip keeps fractional seconds exactly")

    check(wire(.nowPlaying(info(state: .stopped, source: .generic, duration: 0, elapsed: 0, artworkID: 0)))?.nowPlayingValue
          == info(state: .stopped, source: .generic, duration: 0, elapsed: 0, artworkID: 0),
          "nowPlaying round-trip for stopped, generic, unknown duration, no artwork")

    let longTitle = String(repeating: "a", count: 300)
    let t1 = wire(.nowPlaying(info(longTitle)))?.nowPlayingValue?.title ?? ""
    check(t1.utf8.count == 200 && t1 == String(repeating: "a", count: 200), "ASCII title truncated to exactly 200 bytes")

    // 150 x "é" = 300 bytes; 100 of them = 200 bytes exactly.
    let accents = String(repeating: "é", count: 150)
    let t2 = wire(.nowPlaying(info(accents)))?.nowPlayingValue?.title ?? ""
    check(t2.utf8.count == 200 && t2 == String(repeating: "é", count: 100), "2-byte characters cut at a character boundary, 200 bytes")

    // 60 x 4-byte emoji = 240 bytes; 50 of them = 200 bytes. Cut at 201 bytes must not split a scalar.
    let emoji = String(repeating: "🎵", count: 60)
    let t3 = wire(.nowPlaying(info(emoji)))?.nowPlayingValue?.title ?? ""
    check(t3.utf8.count == 200 && t3 == String(repeating: "🎵", count: 50), "4-byte emoji cut at a scalar boundary, valid UTF-8")

    // A 3-byte character straddling the 200-byte limit (199 ASCII + "日") must be dropped whole, not split.
    let straddle = String(repeating: "x", count: 199) + "日"
    let t4 = wire(.nowPlaying(info(straddle)))?.nowPlayingValue?.title ?? ""
    check(t4 == String(repeating: "x", count: 199) && t4.utf8.count == 199, "3-byte character that would cross 200 bytes is dropped whole")

    // Wrong or hostile payloads.
    var bad = Packet.nowPlaying(info()).payload
    bad[bad.startIndex] = 9   // unknown state
    check(Packet(type: .nowPlaying, payload: bad).nowPlayingValue == nil, "nowPlaying with unknown state is rejected")
    check(Packet(type: .nowPlaying, payload: Data([1, 1, 0, 0])).nowPlayingValue == nil, "short nowPlaying payload is rejected")
    var nan = Packet.nowPlaying(info(elapsed: 1)).payload
    nan.replaceSubrange(10..<18, with: Data([0x7f, 0xf8, 0, 0, 0, 0, 0, 0]))   // NaN elapsed
    check(Packet(type: .nowPlaying, payload: nan).nowPlayingValue == nil, "nowPlaying with NaN elapsed is rejected")
    var trunc = Packet.nowPlaying(info("abc")).payload
    trunc = trunc.dropLast(2)
    check(Packet(type: .nowPlaying, payload: trunc).nowPlayingValue == nil, "nowPlaying with a string cut short is rejected")
    check(Packet(type: .audio, payload: Packet.nowPlaying(info()).payload).nowPlayingValue == nil, "nowPlayingValue is nil for another packet type")
}

// MARK: (A) Codecs: artworkChunk and mediaCommand

do {
    let chunk = ArtworkChunk(id: 0xDEAD_BEEF, index: 3, count: 7, bytes: Data((0..<900).map { UInt8($0 % 251) }))
    check(wire(.artworkChunk(chunk))?.artworkChunkValue == chunk, "artworkChunk round-trip, 900-byte chunk")
    let tiny = ArtworkChunk(id: 1, index: 0, count: 1, bytes: Data([0x42]))
    check(wire(.artworkChunk(tiny))?.artworkChunkValue == tiny, "artworkChunk round-trip, 1-byte chunk")
    check(Packet(type: .artworkChunk, payload: Packet.artworkChunk(ArtworkChunk(id: 1, index: 0, count: 1,
                                                                                bytes: Data(count: 901))).payload).artworkChunkValue == nil,
          "artworkChunk over 900 bytes is rejected")
    check(Packet(type: .artworkChunk, payload: Packet.artworkChunk(ArtworkChunk(id: 1, index: 2, count: 2,
                                                                                bytes: Data([1]))).payload).artworkChunkValue == nil,
          "artworkChunk with index >= count is rejected")
    check(Packet(type: .artworkChunk, payload: Packet.artworkChunk(ArtworkChunk(id: 1, index: 0, count: 0,
                                                                                bytes: Data([1]))).payload).artworkChunkValue == nil,
          "artworkChunk with count 0 is rejected")
    check(Packet(type: .artworkChunk, payload: Data([0, 0, 0, 1, 0, 0])).artworkChunkValue == nil,
          "artworkChunk with no bytes is rejected")

    let cmds: [MediaCommand] = [.toggle, .play, .pause, .next, .previous, .seek(215.5), .seek(0), .requestArtwork(0xDEAD_BEEF),
                                .setVolume(0), .setVolume(0.42), .setVolume(1)]
    for c in cmds {
        check(wire(.mediaCommand(c))?.mediaCommandValue == c, "mediaCommand round-trip \(c)")
    }
    check(Packet(type: .mediaCommand, payload: Data([9])).mediaCommandValue == nil, "unknown mediaCommand code is rejected")
    check(Packet(type: .mediaCommand, payload: Data([7])).mediaCommandValue == nil, "setVolume without its level is rejected")
    check(Packet(type: .mediaCommand, payload: Data([5, 0, 0])).mediaCommandValue == nil, "short seek payload is rejected")
    check(Packet(type: .mediaCommand, payload: Packet.mediaCommand(.seek(-1)).payload).mediaCommandValue == nil,
          "negative seek is rejected")
    check(Packet(type: .mediaCommand, payload: Packet.mediaCommand(.seek(.nan)).payload).mediaCommandValue == nil,
          "NaN seek is rejected")
    check(Packet(type: .mediaCommand, payload: Data([6, 0])).mediaCommandValue == nil, "short requestArtwork payload is rejected")
}

// MARK: (A) setVolume (mediaCommand code 7): encode, decode, clamp

do {
    check(Packet.mediaCommand(.setVolume(0.42)).payload.first == 7 && Packet.mediaCommand(.setVolume(0.42)).payload.count == 9,
          "setVolume encodes as code 7 + one f64 (9 bytes)")
    check(wire(.mediaCommand(.setVolume(1.7)))?.mediaCommandValue == .setVolume(1), "setVolume above 1 is clamped to 1 on encode")
    check(wire(.mediaCommand(.setVolume(-0.3)))?.mediaCommandValue == .setVolume(0), "setVolume below 0 is clamped to 0 on encode")
    check(wire(.mediaCommand(.setVolume(.nan)))?.mediaCommandValue == .setVolume(0), "setVolume NaN encodes as 0, never as NaN")
    var hostile = Data([7])
    hostile.appendBE(Double(2.5).bitPattern)
    check(Packet(type: .mediaCommand, payload: hostile).mediaCommandValue == .setVolume(1), "setVolume decode clamps 2.5 to 1")
    var nanPayload = Data([7])
    nanPayload.appendBE(Double.nan.bitPattern)
    check(Packet(type: .mediaCommand, payload: nanPayload).mediaCommandValue == nil, "setVolume decode rejects NaN")
    var infPayload = Data([7])
    infPayload.appendBE(Double.infinity.bitPattern)
    check(Packet(type: .mediaCommand, payload: infPayload).mediaCommandValue == nil, "setVolume decode rejects infinity")
    check(Packet(type: .mediaCommand, payload: Data([7, 0, 0, 0])).mediaCommandValue == nil, "short setVolume payload is rejected")
    check(clampedVolume(0.5) == 0.5 && clampedVolume(-1) == 0 && clampedVolume(9) == 1 && clampedVolume(.infinity) == 0,
          "clampedVolume: in range kept, out of range clamped, infinity to 0")
}

// MARK: (A2) Window title cleaning (pure text rule for generic audio)

do {
    check(WindowTitleText.clean("Joganiyan - YouTube - Brave", appNames: ["Brave Browser", "Brave"]) == "Joganiyan - YouTube",
          "browser suffix ' - Brave' is removed")
    check(WindowTitleText.clean("Inbox - Google Chrome", appNames: ["Google Chrome"]) == "Inbox", "Chrome suffix removed")
    check(WindowTitleText.clean("Docs — Safari", appNames: ["Safari"]) == "Docs", "em dash separator is removed too")
    check(WindowTitleText.clean("Brave", appNames: ["Brave"]) == "Brave", "a title that is only the app name is kept")
    check(WindowTitleText.clean("Song - Other App", appNames: ["Brave"]) == "Song - Other App", "other suffixes are kept")
    check(WindowTitleText.clean("  Padded  ", appNames: []) == "Padded", "whitespace is trimmed")
    check(WindowTitleText.clean("", appNames: ["Brave"]) == nil && WindowTitleText.clean("   ", appNames: []) == nil
          && WindowTitleText.clean(nil, appNames: []) == nil, "empty, blank and missing titles give nil")
    check(WindowTitleText.clean("Hi - Brave Browser", appNames: ["Brave Browser"]) == "Hi", "full app name suffix removed")
}

// MARK: (A2) Outermost app bundle (helper processes resolve to the app they live in)

do {
    let helper = URL(fileURLWithPath: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Browser Framework.framework/Helpers/Brave Browser Helper (Renderer).app")
    check(NowPlaying.outermostApp(helper).path == "/Applications/Brave Browser.app", "a nested helper bundle resolves to its outer app")
    let plain = URL(fileURLWithPath: "/Applications/Safari.app")
    check(NowPlaying.outermostApp(plain).path == "/Applications/Safari.app", "a plain app bundle is unchanged")
}

// MARK: (A) Framing and unknown types (an old peer must just drop what it does not know)

do {
    let d = StreamFramer.Deframer()
    var out: [Packet] = []
    for b in StreamFramer.frame(.nowPlaying(info("Stream"))) + StreamFramer.frame(.mediaCommand(.toggle)) {
        out += d.append(Data([b]))
    }
    check(out.count == 2 && out[0].nowPlayingValue?.title == "Stream" && out[1].mediaCommandValue == .toggle,
          "StreamFramer delivers two new packets sent byte by byte")
    var unknown = Packet(type: .audio).encode()
    unknown[unknown.startIndex + 4] = 19
    check(Packet.decode(unknown) == nil, "a type this build does not know decodes to nil (dropped, no trap)")
}

// MARK: (B) Artwork: 30 KB split, shuffled, reassembled identical

do {
    var rng = LCG(state: 42)
    let jpeg = Data((0..<30_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
    let id = Artwork.id(for: jpeg)
    check(id != 0 && id == Artwork.id(for: jpeg), "artworkID is a stable nonzero FNV-1a of the JPEG")
    let chunks = Artwork.chunks(id: id, jpeg: jpeg)
    check(chunks.count == 34, "30 000 bytes split into 34 chunks (got \(chunks.count))")
    check(chunks.allSatisfy { $0.bytes.count <= 900 && $0.count == 34 }, "every chunk is at most 900 bytes and carries the count")
    check(chunks.last?.bytes.count == 300, "last chunk holds the 300-byte remainder")
    check(chunks.reduce(Data()) { $0 + $1.bytes } == jpeg, "chunks concatenated in order give the original bytes")

    let receiver = ArtworkReceiver()
    check(receiver.expect(id, now: 0) == .none, "expect(id) before any chunk: nothing shown yet")
    var shuffled = chunks
    shuffled.shuffle(using: &rng)
    var shown: Data?
    var showCount = 0
    for c in shuffled {
        if case .show(let sid, let bytes) = receiver.accept(c, now: 0.1) {
            shown = bytes
            showCount += 1
            check(sid == id, "show carries the artworkID")
        }
    }
    check(showCount == 1 && shown == jpeg, "shuffled chunks reassemble to the identical 30 000 bytes, shown once")
    check(receiver.shownID == id, "receiver reports the artworkID on screen")

    // Duplicate chunks after completion are harmless.
    check(receiver.accept(chunks[0], now: 0.2) == .none, "a duplicate chunk after completion does nothing")

    // nowPlaying arrives after the chunks: the complete cover is shown straight away.
    let late = ArtworkReceiver()
    for c in chunks { _ = late.accept(c, now: 0) }
    check(late.expect(id, now: 1) == .show(id, jpeg), "cover completed before its nowPlaying is shown when nowPlaying arrives")
    check(late.expect(0, now: 2) == .hide, "artworkID 0 hides the cover")
    check(late.shownID == 0, "hidden cover reports shownID 0")
}

// MARK: (B) Artwork: missing chunk -> timeout -> one request -> give up

do {
    var rng = LCG(state: 7)
    let jpeg = Data((0..<10_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
    let id = Artwork.id(for: jpeg)
    let chunks = Artwork.chunks(id: id, jpeg: jpeg)
    let missing = 4
    let r = ArtworkReceiver()
    _ = r.expect(id, now: 0)
    for (i, c) in chunks.enumerated() where i != missing { check(r.accept(c, now: 0) == .none, "partial chunk \(i) does not complete") }
    check(r.tick(now: 4.9) == .none, "no request before the 5 s timeout")
    check(r.tick(now: 5.0) == .request(id), "missing chunk: the phone asks for the cover once after 5 s")
    check(r.tick(now: 7.0) == .none, "no second request while the first is pending")
    check(r.tick(now: 10.1) == .none, "after the second 5 s with nothing received the phone gives up")
    check(r.tick(now: 30) == .none, "no request for the given-up cover, even much later")
    _ = r.expect(id, now: 31)
    check(r.tick(now: 40) == .none, "a repeated nowPlaying for the given-up cover does not restart the request cycle")

    // The partial transfer was dropped at the timeout, so the late chunk alone does not complete the cover.
    let r2 = ArtworkReceiver()
    _ = r2.expect(id, now: 0)
    for (i, c) in chunks.enumerated() where i != missing { _ = r2.accept(c, now: 0) }
    _ = r2.tick(now: 5.0)                         // request issued, partial dropped
    check(r2.accept(chunks[missing], now: 5.5) == .none, "one late chunk after the drop does not complete a fresh transfer")
    // The Mac answers the request by resending everything.
    var answered: ArtworkReceiver.Action = .none
    for c in chunks {
        let a = r2.accept(c, now: 5.6)
        if case .show = a { answered = a }
    }
    check(answered == .show(id, jpeg), "the resent cover is shown after the request")
    check(r2.shownID == id, "answered cover is on screen")
}

// MARK: (D) Sealed datagrams: real handshake, real session, sizes below 1200 bytes

do {
    let macID = MemoryIdentityStore()
    let phoneID = MemoryIdentityStore()
    let macPairs = MemoryPairingStore()
    let phonePairs = MemoryPairingStore()
    let macKey = try macID.identity()
    let phoneKey = try phoneID.identity()
    macPairs.save(PairedPeer(key: phoneKey.publicKey, name: "iPhone"))
    phonePairs.save(PairedPeer(key: macKey.publicKey, name: "Mac"))

    let ph = PhoneHandshake(identity: phoneKey, pairings: phonePairs, name: "iPhone")
    let mh = MacHandshake(identity: macKey, pairings: macPairs, name: "Mac")
    let hello = sends(ph.start(now: 0)).first!
    let macEvents = mh.receive(hello, now: 0)
    let accept = sends(macEvents).first { $0.type == .secAccept }!
    guard let macEst = estab(macEvents), let phoneEst = estab(ph.receive(accept, now: 0)) else {
        check(false, "session established on both sides"); exit(1)
    }
    let macSession = macEst.0, phoneSession = phoneEst.0
    check(true, "session established over a paired handshake")

    check(macSession.peerCaps & IAB.capNowPlaying != 0, "Mac sees the phone's nowPlaying capability in secHello")
    check(phoneSession.peerCaps & IAB.capNowPlaying != 0, "phone sees the Mac's nowPlaying capability in secAccept")

    let big = ArtworkChunk(id: 1, index: 0, count: 1, bytes: Data(count: 900))
    let longNP = info(String(repeating: "W", count: 300), artist: String(repeating: "é", count: 150),
                      album: String(repeating: "🎵", count: 60))
    var maxSealed = 0
    for p in [Packet.artworkChunk(big), Packet.nowPlaying(longNP), Packet.mediaCommand(.requestArtwork(1))] {
        guard let sealed = macSession.seal(p) else { check(false, "seal"); continue }
        let datagram = sealed.encode()
        maxSealed = max(maxSealed, datagram.count)
        // Phone opens it through the same path a UDP datagram takes.
        let outer = Packet.decode(datagram)!
        let opened = phoneSession.open(outer)
        check(opened == p, "sealed \(p.type) opens to the identical inner packet")
    }
    check(maxSealed < 1200, "largest sealed now-playing datagram is \(maxSealed) bytes (< 1200)")

    // Phone -> Mac command travels sealed too.
    let cmd = Packet.mediaCommand(.seek(99.5))
    let back = macSession.open(Packet.decode(phoneSession.seal(cmd)!.encode())!)
    check(back?.mediaCommandValue == .seek(99.5), "phone -> Mac mediaCommand seek arrives intact")
}

// MARK: (E) Mac audio source: which Core Audio process is the audio the phone hears

do {
    typealias C = AudioProcessPick.Candidate
    let pub = "com.hasslefree.iphoneaudio.public"
    let music = C(pid: 10, bundleID: "com.apple.Music", runningOutput: true, deviceUIDs: ["BuiltInSpeakers"])
    let webkit = C(pid: 11, bundleID: "com.apple.WebKit.WebContent", runningOutput: true, deviceUIDs: ["BuiltInSpeakers", pub])
    let idleSafari = C(pid: 12, bundleID: "com.apple.Safari", runningOutput: false, deviceUIDs: [pub])
    let chrome = C(pid: 13, bundleID: "com.google.Chrome.helper", runningOutput: true, deviceUIDs: [pub])
    check(AudioProcessPick.ordered([music, webkit, idleSafari, chrome], publicUID: pub) == [webkit, chrome, music],
          "processes writing to the public device come first; idle processes are dropped")
    check(AudioProcessPick.ordered([], publicUID: pub).isEmpty, "no processes gives no candidates")
    check(AudioProcessPick.ordered([idleSafari], publicUID: pub).isEmpty, "an idle process is never a candidate")
    check(AudioProcessPick.ordered([music], publicUID: pub) == [music],
          "no public-device process: running processes stay as the fallback, in their order")
    check(AudioProcessPick.ordered([chrome, webkit], publicUID: pub) == [chrome, webkit],
          "public-device processes keep their given order among themselves")
    check(AudioProcessPick.ordered([music, webkit], publicUID: "other.device").first == music,
          "the public UID is a parameter: another UID puts the public-device process behind")
}

print("HARNESS RESULT: \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") (\(passes) passed)")
exit(failures == 0 ? 0 : 1)
