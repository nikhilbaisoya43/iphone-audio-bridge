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
