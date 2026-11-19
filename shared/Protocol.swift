// Wire protocol v1 shared by MacAudioBridge (macOS) and iPhoneAudioClient (iOS).
// Header (12 bytes, big-endian): magic u32 'IAB1' | type u8 | flags u8 | seq u16 | ts u32
// UDP: one Packet per datagram. TCP (USB): each Packet prefixed by u16 BE length (StreamFramer).
import Foundation

public enum IAB {
    public static let serviceType = "_iphoneaudio._udp"
    public static let usbPort: UInt16 = 47800          // TCP port the iPhone app listens on (reached via usbmuxd)
    public static let sampleRate: Double = 48_000
    public static let frameSamples = 960               // 20 ms @ 48 kHz
    public static let speakerChannels = 2              // Mac -> phone
    public static let micChannels = 1                  // phone -> Mac
    public static let magic: UInt32 = 0x4941_4231      // "IAB1"
    public static let headerSize = 12
    /// Capability bit (secHello / secAccept `caps`): this peer runs the now-playing feature.
    public static let capNowPlaying: UInt32 = 1 << 0
}

public enum PacketType: UInt8 {
    case hello = 1   // payload: UTF-8 device name
    case audio = 2   // payload: one Opus packet (or raw PCM16 LE interleaved if flags & PacketFlags.pcm16)
    case volume = 3  // payload: Float32 bit pattern, BE, 0...1
    case ping = 4    // payload: empty; ts = sender clock ms
    case pong = 5    // payload: empty; ts echoed from ping
    case bye = 6
    case mode = 7   // payload: u8 profile (0 = call, 1 = music) + u16 BE jitter target in ms
                    //          + u8 flags (bit0 = micNeeded). 3-byte payloads come from older Macs.
    // Protocol v2 (pairing + secure session, see SecureLink.swift). Pairing and handshake packets travel
    // in plain; after the handshake every v1 packet travels inside `sealed`. Payloads (integers big-endian):
    case pairCommit = 8   // phone -> Mac: P_s (32, Curve25519 raw) | C (32, SHA256(nonceP ‖ P_s)) | name (UTF-8, rest)
    case pairKey = 9      // Mac -> phone: M_s (32) | nonceM (32) | name (UTF-8, rest)
    case pairReveal = 10  // phone -> Mac: nonceP (32)
    case pairResult = 11  // Mac -> phone: u8 status (0 = ok, 1 = denied). Sent plain on deny, sealed on ok.
    case secHello = 12    // phone -> Mac: u16 version | u32 caps | deviceID (8) | E_p (32)
    case secAccept = 13   // Mac -> phone: deviceID (8) | E_m (32) | u16 version | u32 caps
    case secReject = 14   // Mac -> phone: u8 reason (1 = notPaired, 2 = versionMismatch) | u16 Mac version
    case sealed = 15      // either way: u64 counter | ChaCha20-Poly1305 (ciphertext ‖ 16-byte tag) of one inner Packet.
                          //   AAD = this packet's 12-byte outer header. Nonce = 4 zero bytes ‖ counter (BE).
    // Now playing (capability IAB.capNowPlaying). Inner packets, so they travel only inside `sealed`.
    // Layouts: see the "Now playing" section below.
    case nowPlaying = 16     // Mac -> phone: the current media, or stopped
    case artworkChunk = 17   // Mac -> phone: one piece of a JPEG cover
    case mediaCommand = 18   // phone -> Mac: play/pause/next/previous/seek, or ask for the cover again
}

public enum PacketFlags {
    public static let pcm16: UInt8 = 0x01   // fallback when the Opus codec is unavailable
}

public struct Packet: Equatable {
    public var type: PacketType
    public var flags: UInt8
    public var seq: UInt16
    public var ts: UInt32
    public var payload: Data

    public init(type: PacketType, flags: UInt8 = 0, seq: UInt16 = 0, ts: UInt32 = 0, payload: Data = Data()) {
        self.type = type; self.flags = flags; self.seq = seq; self.ts = ts; self.payload = payload
    }

    public func encode() -> Data {
        var d = Data(capacity: IAB.headerSize + payload.count)
        d.appendBE(IAB.magic)
        d.append(type.rawValue)
        d.append(flags)
        d.appendBE(seq)
        d.appendBE(ts)
        d.append(payload)
        return d
    }

    public static func decode(_ d: Data) -> Packet? {
        guard d.count >= IAB.headerSize, d.beInt(at: 0, UInt32.self) == IAB.magic,
              let type = PacketType(rawValue: d[d.startIndex + 4]) else { return nil }
        return Packet(type: type, flags: d[d.startIndex + 5], seq: d.beInt(at: 6, UInt16.self),
                      ts: d.beInt(at: 8, UInt32.self), payload: Data(d.dropFirst(IAB.headerSize)))
    }

    // Convenience constructors
    public static func hello(name: String) -> Packet { Packet(type: .hello, payload: Data(name.utf8)) }
    public static func volume(_ v: Float) -> Packet {
        var p = Data(); p.appendBE(min(max(v, 0), 1).bitPattern); return Packet(type: .volume, payload: p)
    }
    public static func audio(seq: UInt16, ts: UInt32, payload: Data, flags: UInt8 = 0) -> Packet {
        Packet(type: .audio, flags: flags, seq: seq, ts: ts, payload: payload)
    }
    public static func ping(ts: UInt32) -> Packet { Packet(type: .ping, ts: ts) }
    public static func pong(ts: UInt32) -> Packet { Packet(type: .pong, ts: ts) }
    public static let bye = Packet(type: .bye)
    public static func mode(profile: UInt8, bufferMs: Int, micNeeded: Bool) -> Packet {
        var p = Data([profile]); p.appendBE(UInt16(clamping: bufferMs)); p.append(micNeeded ? 0x01 : 0x00)
        return Packet(type: .mode, payload: p)
    }

    public var helloName: String? { type == .hello ? String(data: payload, encoding: .utf8) : nil }
    public var volumeValue: Float? {
        guard type == .volume, payload.count >= 4 else { return nil }
        return Float(bitPattern: payload.beInt(at: 0, UInt32.self))
    }
    public var modeProfile: UInt8? {
        guard type == .mode, payload.count >= 3 else { return nil }
        return payload[payload.startIndex]
    }
    public var modeBufferMs: Int? {
        guard type == .mode, payload.count >= 3 else { return nil }
        return Int(payload.beInt(at: 1, UInt16.self))
    }
    /// nil when the payload has no flags byte (3-byte mode from an older Mac).
    public var modeMicNeeded: Bool? {
        guard type == .mode, payload.count >= 4 else { return nil }
        return payload[payload.startIndex + 3] & 0x01 != 0
    }
}

// MARK: - Now playing (protocol v2, capability IAB.capNowPlaying). All integers and floats big-endian.
//
// nowPlaying (16), Mac -> phone:
//   u8 state (0 stopped, 1 playing, 2 paused) | u8 source (0 generic, 1 Music, 2 Spotify)
//   | f64 duration (s, 0 = unknown) | f64 elapsed (s, at send time) | u32 artworkID (0 = none)
//   | u16 len + title | u16 len + artist | u16 len + album        (UTF-8, each cut to 200 bytes)
//   | u8 controls (trailing, optional: see MediaControl). Missing = all on (older Macs). Older phones ignore it.
// artworkChunk (17), Mac -> phone:
//   u32 artworkID | u16 index | u16 count | bytes (1...900 per chunk; JPEG, max 300x300, quality 0.7)
// mediaCommand (18), phone -> Mac:
//   u8 cmd: 0 toggle, 1 play, 2 pause, 3 next, 4 previous (nothing more)
//           5 seek + f64 position (s) | 6 requestArtwork + u32 artworkID
//           7 setVolume + f64 level (0...1, the Mac's output volume of the public device)
//         Old Macs decode code 7 as "unknown" and ignore it; the phone's own gain still moves at once.

public enum NowPlayingState: UInt8, Equatable {
    case stopped = 0, playing = 1, paused = 2
}

public enum NowPlayingSource: UInt8, Equatable {
    case generic = 0, music = 1, spotify = 2
}

/// Bits of the trailing `controls` byte of nowPlaying: which buttons the Mac can act on right now.
/// Generic audio loses playPause/next/previous while Accessibility is not granted, and nobody can seek it.
public enum MediaControl {
    public static let playPause: UInt8 = 1 << 0
    public static let next: UInt8 = 1 << 1
    public static let previous: UInt8 = 1 << 2
    public static let seek: UInt8 = 1 << 3
    public static let volume: UInt8 = 1 << 4
    /// Everything: what an older Mac (no trailing byte) is treated as.
    public static let all: UInt8 = 0x1F
}

public struct NowPlayingInfo: Equatable {
    public var state: NowPlayingState
    public var source: NowPlayingSource
    public var duration: Double
    public var elapsed: Double
    public var artworkID: UInt32
    public var title: String
    public var artist: String
    public var album: String
    public var controls: UInt8

    public init(state: NowPlayingState, source: NowPlayingSource, duration: Double, elapsed: Double,
                artworkID: UInt32, title: String, artist: String, album: String, controls: UInt8 = MediaControl.all) {
        self.state = state; self.source = source; self.duration = duration; self.elapsed = elapsed
        self.artworkID = artworkID; self.title = title; self.artist = artist; self.album = album
        self.controls = controls
    }
}

public struct ArtworkChunk: Equatable {
    public var id: UInt32
    public var index: UInt16
    public var count: UInt16
    public var bytes: Data

    public init(id: UInt32, index: UInt16, count: UInt16, bytes: Data) {
        self.id = id; self.index = index; self.count = count; self.bytes = bytes
    }
}

public enum MediaCommand: Equatable {
    case toggle, play, pause, next, previous
    case seek(Double)            // seconds
    case requestArtwork(UInt32)  // resend the cover with this artworkID
    case setVolume(Double)       // Mac output volume, 0...1 (clamped on encode and on decode)
}

public enum NowPlayingWire {
    public static let maxTextBytes = 200
    public static let maxArtworkChunk = 900

    /// UTF-8 of `s`, cut to at most `maxTextBytes` at a scalar boundary (never inside a multi-byte character).
    public static func text(_ s: String) -> Data {
        var out = Data()
        for scalar in s.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if out.count + bytes.count > maxTextBytes { break }
            out.append(bytes)
        }
        return out
    }
}

/// Bounds-checked big-endian reader. Every read returns nil instead of trapping on a short or hostile payload.
struct WireReader {
    private let d: Data
    private var i: Int

    init(_ d: Data) {
        self.d = d
        self.i = d.startIndex
    }

    private mutating func take(_ n: Int) -> Data? {
        guard n >= 0, d.endIndex - i >= n else { return nil }
        let out = Data(d[i..<(i + n)])
        i += n
        return out
    }

    private mutating func uint(_ n: Int) -> UInt64? {
        guard let b = take(n) else { return nil }
        return b.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    mutating func u8() -> UInt8? { uint(1).map { UInt8($0) } }
    mutating func u16() -> UInt16? { uint(2).map { UInt16($0) } }
    mutating func u32() -> UInt32? { uint(4).map { UInt32($0) } }
    mutating func f64() -> Double? { uint(8).map { Double(bitPattern: $0) } }
    mutating func bytes(_ n: Int) -> Data? { take(n) }
    mutating func rest() -> Data { take(d.endIndex - i) ?? Data() }

    /// u16 length, then that many UTF-8 bytes.
    mutating func str16() -> String? {
        guard let n = u16(), let b = take(Int(n)) else { return nil }
        return String(decoding: b, as: UTF8.self)
    }
}

extension Packet {
    public static func nowPlaying(_ info: NowPlayingInfo) -> Packet {
        var d = Data([info.state.rawValue, info.source.rawValue])
        d.appendBE(info.duration.bitPattern)
        d.appendBE(info.elapsed.bitPattern)
        d.appendBE(info.artworkID)
        for text in [info.title, info.artist, info.album] {
            let t = NowPlayingWire.text(text)
            d.appendBE(UInt16(t.count))
            d.append(t)
        }
        d.append(info.controls)
        return Packet(type: .nowPlaying, payload: d)
    }

    /// nil for a wrong type, a short payload, an unknown state or source, or a non-finite time.
    public var nowPlayingValue: NowPlayingInfo? {
        guard type == .nowPlaying else { return nil }
        var r = WireReader(payload)
        guard let st = r.u8(), let state = NowPlayingState(rawValue: st),
              let so = r.u8(), let source = NowPlayingSource(rawValue: so),
              let duration = r.f64(), let elapsed = r.f64(), let artworkID = r.u32(),
              let title = r.str16(), let artist = r.str16(), let album = r.str16()
        else { return nil }
        guard duration.isFinite, elapsed.isFinite, duration >= 0, elapsed >= 0 else { return nil }
        // Trailing byte added in v2.1 of this feature. Missing (older Mac) or extra bytes are ignored.
        let controls = r.u8() ?? MediaControl.all
        return NowPlayingInfo(state: state, source: source, duration: duration, elapsed: elapsed,
                              artworkID: artworkID, title: title, artist: artist, album: album, controls: controls)
    }

    public static func artworkChunk(_ c: ArtworkChunk) -> Packet {
        var d = Data()
        d.appendBE(c.id)
        d.appendBE(c.index)
        d.appendBE(c.count)
        d.append(c.bytes)
        return Packet(type: .artworkChunk, payload: d)
    }

    /// nil when count is 0, index is out of range, or the chunk is empty or larger than 900 bytes.
    public var artworkChunkValue: ArtworkChunk? {
        guard type == .artworkChunk else { return nil }
        var r = WireReader(payload)
        guard let id = r.u32(), let index = r.u16(), let count = r.u16() else { return nil }
        let bytes = r.rest()
        guard count > 0, index < count, !bytes.isEmpty, bytes.count <= NowPlayingWire.maxArtworkChunk else { return nil }
        return ArtworkChunk(id: id, index: index, count: count, bytes: bytes)
    }

    public static func mediaCommand(_ cmd: MediaCommand) -> Packet {
        var d = Data()
        switch cmd {
        case .toggle: d.append(0)
        case .play: d.append(1)
        case .pause: d.append(2)
        case .next: d.append(3)
        case .previous: d.append(4)
        case .seek(let position):
            d.append(5)
            d.appendBE(position.bitPattern)
        case .requestArtwork(let id):
            d.append(6)
            d.appendBE(id)
        case .setVolume(let level):
            d.append(7)
            d.appendBE(clampedVolume(level).bitPattern)
        }
        return Packet(type: .mediaCommand, payload: d)
    }

    /// nil for an unknown command or a short payload; a seek position must be finite and not negative;
    /// a volume must be finite (out-of-range values are clamped to 0...1).
    public var mediaCommandValue: MediaCommand? {
        guard type == .mediaCommand else { return nil }
        var r = WireReader(payload)
        switch r.u8() {
        case 0: return .toggle
        case 1: return .play
        case 2: return .pause
        case 3: return .next
        case 4: return .previous
        case 5:
            guard let p = r.f64(), p.isFinite, p >= 0 else { return nil }
            return .seek(p)
        case 6:
            guard let id = r.u32() else { return nil }
            return .requestArtwork(id)
        case 7:
            guard let v = r.f64(), v.isFinite else { return nil }
            return .setVolume(clampedVolume(v))
        default:
            return nil
        }
    }
}

/// 0...1. Non-finite input maps to 0 (callers that decode drop non-finite values before this).
public func clampedVolume(_ v: Double) -> Double {
    guard v.isFinite else { return 0 }
    return min(max(v, 0), 1)
}

/// Length-prefix framing for stream transports (USB/TCP).
public enum StreamFramer {
    public static func frame(_ packet: Packet) -> Data {
        let body = packet.encode()
        var d = Data(capacity: body.count + 2)
        d.appendBE(UInt16(body.count))
        d.append(body)
        return d
    }

    /// Accumulates stream bytes and yields complete packets.
    public final class Deframer {
        private var buf = Data()
        public init() {}
        public func append(_ data: Data) -> [Packet] {
            buf.append(data)
            var out: [Packet] = []
            while buf.count >= 2 {
                let b0 = buf[buf.startIndex], b1 = buf[buf.startIndex + 1]
                let len = Int(UInt16(b0) << 8 | UInt16(b1))
                guard buf.count >= 2 + len else { break }
                let body = buf.subdata(in: (buf.startIndex + 2)..<(buf.startIndex + 2 + len))
                buf.removeFirst(2 + len)
                if let p = Packet.decode(body) { out.append(p) }
            }
            if buf.isEmpty { buf = Data() } // reset indices
            return out
        }
    }
}

/// Monotonic milliseconds, used for Packet.ts / ping RTT.
public func iabNowMs() -> UInt32 {
    UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    /// Big-endian integer starting `offset` bytes after the first byte (the caller checks the length).
    func beInt<T: FixedWidthInteger>(at offset: Int, _ type: T.Type) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size {
            v = v << 8 | T(self[startIndex + offset + i])
        }
        return v
    }
}
