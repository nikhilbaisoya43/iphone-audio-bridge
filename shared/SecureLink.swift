// Authenticated, encrypted link for wire protocol v2. Apple CryptoKit only.
//   Identity: one Curve25519 key-agreement key per device (Keychain, see SecureStores.swift).
//   Pairing: commitment + 6-digit numeric comparison, so a man in the middle cannot make both screens show the same code.
//   Session: ephemeral X25519 plus static X25519 (four DH values in the IKM), HKDF-SHA256, ChaCha20-Poly1305 per packet.
// Pure logic: no Network, no CoreAudio. Compiled into both apps and into the scratchpad security harness.
import CryptoKit
import Foundation

public typealias X25519Private = Curve25519.KeyAgreement.PrivateKey
public typealias X25519Public = Curve25519.KeyAgreement.PublicKey

public enum Secure {
    public static let protocolVersion: UInt16 = 2
    public static let capabilities: UInt32 = IAB.capNowPlaying
    public static let pairingWindow: Double = 60        // seconds a pairing stays open (Mac side)
    public static let pairingAttemptsPerMinute = 3
    public static let nonceLength = 32
    public static let replyTimeout: Double = 5          // phone: no reply to a pairing or hello step
    static let replayWindow: UInt64 = 64
    /// AEAD additional data of every sealed packet: the 12-byte outer header of a type-15 packet with seq 0, ts 0.
    static let sealedHeaderPrefix = Data(Packet(type: .sealed).encode().prefix(IAB.headerSize))
}

/// deviceID = first 8 bytes of SHA256(raw public key).
public func secureDeviceID(_ key: X25519Public) -> Data {
    Data(SHA256.hash(data: key.rawRepresentation).prefix(8))
}

func secureRandom(_ n: Int) -> Data {
    Data((0..<n).map { _ in UInt8.random(in: 0...255) })
}

// MARK: - Stores

/// A Mac or iPhone this device has paired with. The public key is the only secret-free trust anchor.
public struct PairedPeer: Codable, Equatable {
    public let id: Data
    public let publicKey: Data
    public var name: String

    public init(key: X25519Public, name: String) {
        id = secureDeviceID(key)
        publicKey = key.rawRepresentation
        self.name = name
    }

    public var key: X25519Public? { try? X25519Public(rawRepresentation: publicKey) }
}

public protocol PairingStore: AnyObject {
    func peer(id: Data) -> PairedPeer?
    func allPeers() -> [PairedPeer]
    func save(_ peer: PairedPeer)
    func remove(id: Data)
}

public protocol IdentityStore: AnyObject {
    func identity() throws -> X25519Private
}

/// In-memory stores for tests. The apps use KeychainIdentityStore and KeychainPairingStore.
public final class MemoryPairingStore: PairingStore {
    private let lock = NSLock()
    private var peers: [Data: PairedPeer] = [:]
    public init() {}
    public func peer(id: Data) -> PairedPeer? { lock.lock(); defer { lock.unlock() }; return peers[id] }
    public func allPeers() -> [PairedPeer] { lock.lock(); defer { lock.unlock() }; return Array(peers.values) }
    public func save(_ peer: PairedPeer) { lock.lock(); peers[peer.id] = peer; lock.unlock() }
    public func remove(id: Data) { lock.lock(); peers[id] = nil; lock.unlock() }
}

public final class MemoryIdentityStore: IdentityStore {
    private var key: X25519Private?
    public init() {}
    public func identity() throws -> X25519Private {
        if let k = key { return k }
        let k = X25519Private()
        key = k
        return k
    }
}

// MARK: - Pairing code

public enum PairingCode {
    /// C = SHA256(nonceP ‖ P_s): sent by the phone before the Mac reveals anything.
    public static func commitment(nonce: Data, publicKey: Data) -> Data {
        Data(SHA256.hash(data: nonce + publicKey))
    }

    /// 6 decimal digits: HMAC-SHA256(key: SHA256(nonceP ‖ nonceM), data: P_s ‖ M_s), first 4 bytes BE, mod 1_000_000.
    public static func make(nonceP: Data, nonceM: Data, phoneKey: Data, macKey: Data) -> String {
        let key = SymmetricKey(data: Data(SHA256.hash(data: nonceP + nonceM)))
        let mac = Array(HMAC<SHA256>.authenticationCode(for: phoneKey + macKey, using: key))
        let v = (UInt32(mac[0]) << 24 | UInt32(mac[1]) << 16 | UInt32(mac[2]) << 8 | UInt32(mac[3])) % 1_000_000
        return String(format: "%06d", Int(v))
    }
}

// MARK: - Payload codecs (layouts are documented on PacketType in Protocol.swift)

enum SecWire {
    static func be16(_ v: UInt16) -> Data { var d = Data(); d.appendBE(v); return d }
    static func be32(_ v: UInt32) -> Data { var d = Data(); d.appendBE(v); return d }
    static func be64(_ v: UInt64) -> Data { var d = Data(); d.appendBE(v); return d }

    static func nameBytes(_ s: String) -> Data { Data(s.utf8.prefix(64)) }

    static func pairCommit(key: Data, commit: Data, name: String) -> Packet {
        Packet(type: .pairCommit, payload: key + commit + nameBytes(name))
    }
    static func pairKey(key: Data, nonce: Data, name: String) -> Packet {
        Packet(type: .pairKey, payload: key + nonce + nameBytes(name))
    }
    static func pairReveal(nonce: Data) -> Packet { Packet(type: .pairReveal, payload: nonce) }
    static func pairResult(ok: Bool) -> Packet { Packet(type: .pairResult, payload: Data([ok ? 0 : 1])) }
    static func secHello(deviceID: Data, eph: Data) -> Packet {
        Packet(type: .secHello, payload: be16(Secure.protocolVersion) + be32(Secure.capabilities) + deviceID + eph)
    }
    static func secAccept(deviceID: Data, eph: Data) -> Packet {
        Packet(type: .secAccept, payload: deviceID + eph + be16(Secure.protocolVersion) + be32(Secure.capabilities))
    }
    static func secReject(reason: UInt8, version: UInt16) -> Packet {
        Packet(type: .secReject, payload: Data([reason]) + be16(version))
    }
}

/// Big-endian reads from a byte array (indices start at 0).
private func rd(_ b: [UInt8], _ o: Int, _ n: Int) -> UInt64 {
    var v: UInt64 = 0
    for i in 0..<n { v = v << 8 | UInt64(b[o + i]) }
    return v
}

private extension UInt64 {
    var u32: UInt32 { UInt32(truncatingIfNeeded: self) }
}

private func nameFrom(_ b: ArraySlice<UInt8>) -> String {
    String(decoding: b.prefix(64), as: UTF8.self)
}

// MARK: - Session

/// One established session: two directional keys, a per-direction counter, and a 64-packet replay window
/// on the receive side. Packets are sealed with `seal` and opened with `open`.
public final class SecureSession {
    let sendKey: SymmetricKey
    let recvKey: SymmetricKey
    private let lock = NSLock()
    private var sendCounter: UInt64 = 0
    private var maxSeen: UInt64 = 0
    private var seenAny = false
    private var window: UInt64 = 0          // bit i set: counter (maxSeen - i) was accepted
    private var dropped = 0
    /// The peer's capability bits from its secHello / secAccept (IAB.capNowPlaying, ...). Set once by the handshake.
    public internal(set) var peerCaps: UInt32 = 0

    init(sendKey: SymmetricKey, recvKey: SymmetricKey) {
        self.sendKey = sendKey
        self.recvKey = recvKey
    }

    /// Number of packets rejected so far (decrypt failure, replay, malformed). Counted, never logged.
    public var droppedCount: Int { lock.lock(); defer { lock.unlock() }; return dropped }

    /// Wraps one inner packet. Counter increments per call, starting at 0.
    public func seal(_ inner: Packet) -> Packet? {
        lock.lock()
        let counter = sendCounter
        sendCounter &+= 1
        lock.unlock()
        guard let nonce = Self.nonce(counter),
              let box = try? ChaChaPoly.seal(inner.encode(), using: sendKey, nonce: nonce,
                                             authenticating: Secure.sealedHeaderPrefix)
        else { return nil }
        return Packet(type: .sealed, payload: SecWire.be64(counter) + box.ciphertext + box.tag)
    }

    /// Returns the inner packet, or nil (and counts a drop) for anything that fails authentication or replay checks.
    public func open(_ outer: Packet) -> Packet? {
        guard outer.type == .sealed, outer.payload.count >= 8 + 16 else { return drop() }
        let b = [UInt8](outer.payload)
        let counter = rd(b, 0, 8)
        lock.lock()
        let fresh = isFresh(counter)
        lock.unlock()
        guard fresh, let nonce = Self.nonce(counter) else { return drop() }
        let ct = Data(b[8..<(b.count - 16)])
        let tag = Data(b[(b.count - 16)...])
        let header = Data(outer.encode().prefix(IAB.headerSize))   // authenticated: the outer header as received
        guard let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let plain = try? ChaChaPoly.open(box, using: recvKey, authenticating: header),
              let inner = Packet.decode(plain)
        else { return drop() }
        lock.lock()
        defer { lock.unlock() }
        guard isFresh(counter) else { dropped += 1; return nil }   // a duplicate that raced past the first check
        mark(counter)
        return inner
    }

    private func drop() -> Packet? {
        lock.lock(); dropped += 1; lock.unlock()
        return nil
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce? {
        try? ChaChaPoly.Nonce(data: Data([0, 0, 0, 0]) + SecWire.be64(counter))
    }

    // Call with `lock` held.
    private func isFresh(_ c: UInt64) -> Bool {
        guard seenAny else { return true }
        if c > maxSeen { return true }
        let d = maxSeen - c
        return d < Secure.replayWindow && window & (UInt64(1) << d) == 0
    }

    // Call with `lock` held.
    private func mark(_ c: UInt64) {
        guard seenAny else {
            seenAny = true
            maxSeen = c
            window = 1
            return
        }
        if c > maxSeen {
            let s = c - maxSeen
            window = s >= 64 ? 0 : window << s
            window |= 1
            maxSeen = c
        } else {
            window |= UInt64(1) << (maxSeen - c)
        }
    }
}

/// Session key derivation. Both sides compute the same four DH values, in the same order:
///   d1 = DH(E_p, E_m), d2 = DH(P_s, M_s), d3 = DH(E_p, M_s), d4 = DH(P_s, E_m)
///   ikm = d1 ‖ d2 ‖ d3 ‖ d4
///   keys = HKDF-SHA256(ikm, salt: E_p ‖ E_m, info: "IAB2 session" ‖ phoneID ‖ macID, 64 bytes)
///   first 32 bytes: phone -> Mac key, last 32: Mac -> phone key.
enum SecureKeys {
    static func derive(isPhone: Bool, staticKey: X25519Private, ephemeral: X25519Private,
                       peerStatic: X25519Public, peerEphemeral: X25519Public) throws -> SecureSession {
        let phoneEph = isPhone ? ephemeral.publicKey : peerEphemeral
        let macEph = isPhone ? peerEphemeral : ephemeral.publicKey
        let phoneStatic = isPhone ? staticKey.publicKey : peerStatic
        let macStatic = isPhone ? peerStatic : staticKey.publicKey
        let d1: SharedSecret, d2: SharedSecret, d3: SharedSecret, d4: SharedSecret
        if isPhone {
            d1 = try ephemeral.sharedSecretFromKeyAgreement(with: peerEphemeral)
            d2 = try staticKey.sharedSecretFromKeyAgreement(with: peerStatic)
            d3 = try ephemeral.sharedSecretFromKeyAgreement(with: peerStatic)
            d4 = try staticKey.sharedSecretFromKeyAgreement(with: peerEphemeral)
        } else {
            d1 = try ephemeral.sharedSecretFromKeyAgreement(with: peerEphemeral)
            d2 = try staticKey.sharedSecretFromKeyAgreement(with: peerStatic)
            d3 = try staticKey.sharedSecretFromKeyAgreement(with: peerEphemeral)
            d4 = try ephemeral.sharedSecretFromKeyAgreement(with: peerStatic)
        }
        let ikm = [d1, d2, d3, d4].reduce(Data()) { acc, s in acc + s.withUnsafeBytes { Data($0) } }
        let salt = phoneEph.rawRepresentation + macEph.rawRepresentation
        let info = Data("IAB2 session".utf8) + secureDeviceID(phoneStatic) + secureDeviceID(macStatic)
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt,
                                         info: info, outputByteCount: 64)
        let bytes = okm.withUnsafeBytes { Data($0) }
        let phoneToMac = SymmetricKey(data: Data(bytes.prefix(32)))
        let macToPhone = SymmetricKey(data: Data(bytes.suffix(32)))
        return isPhone
            ? SecureSession(sendKey: phoneToMac, recvKey: macToPhone)
            : SecureSession(sendKey: macToPhone, recvKey: phoneToMac)
    }
}

// MARK: - Events

/// What a handshake asks its owner to do. `.send` goes to the wire as is (plain or sealed).
public enum LinkEvent {
    case send(Packet)
    case pairingCode(String)                              // phone: "Check the Mac shows <code>"
    case pairingPrompt(code: String, peerName: String)    // Mac: show Allow / Deny
    case pairingEnded(String)                             // either side: denied, timed out, aborted
    case established(SecureSession, PairedPeer, paired: Bool)
    case versionMismatch(UInt16)                          // the other side's protocol version
    case legacyPeer                                       // Mac: a v1 app said hello in plain
    case failed(String)
}

// MARK: - Phone (initiator)

/// Phone side of one connection. Feed it every raw packet; it returns what to send and what happened.
/// Flow: secHello -> (secAccept | secReject(notPaired) -> pairing -> secAccept + sealed pairResult).
public final class PhoneHandshake {
    private enum State {
        case idle
        case helloSent(eph: X25519Private, at: Double)
        case committed(nonceP: Data, at: Double)
        case pairingHello(eph: X25519Private, macKey: X25519Public, macName: String, nonceP: Data)
        case pairingSession(SecureSession, macKey: X25519Public, macName: String)
        case done
    }

    private let identity: X25519Private
    private let pairings: PairingStore
    private let name: String
    private var state: State = .idle

    public init(identity: X25519Private, pairings: PairingStore, name: String) {
        self.identity = identity
        self.pairings = pairings
        self.name = name
    }

    /// First packet on every new connection.
    public func start(now: Double) -> [LinkEvent] {
        let eph = X25519Private()
        state = .helloSent(eph: eph, at: now)
        return [.send(SecWire.secHello(deviceID: secureDeviceID(identity.publicKey), eph: eph.publicKey.rawRepresentation))]
    }

    /// Call periodically. Gives up when the Mac does not answer (old Mac app, lost UDP datagram).
    public func tick(now: Double) -> [LinkEvent] {
        switch state {
        case .helloSent(_, let at) where now - at > Secure.replyTimeout,
             .committed(_, let at) where now - at > Secure.replyTimeout:
            state = .idle
            return [.failed("No reply from the Mac. Try again, or update the Mac app.")]
        default:
            return []
        }
    }

    public func receive(_ p: Packet, now: Double) -> [LinkEvent] {
        if p.type == .hello {
            state = .idle
            return [.failed("The Mac app is outdated. Update it.")]
        }
        switch state {
        case .helloSent(let eph, _):
            switch p.type {
            case .secAccept: return acceptKnownMac(p, eph: eph)
            case .secReject: return rejected(p, now: now)
            default: return []
            }
        case .committed(let nonceP, _):
            guard p.type == .pairKey else { return [] }
            return pairKey(p, nonceP: nonceP)
        case .pairingHello(let eph, let macKey, let macName, _):
            switch p.type {
            case .secAccept: return acceptPairing(p, eph: eph, macKey: macKey, macName: macName)
            case .pairResult where p.payload.first == 1:
                state = .idle
                return [.pairingEnded("The Mac denied pairing.")]
            default: return []
            }
        case .pairingSession(let session, let macKey, let macName):
            guard p.type == .sealed, let inner = session.open(p), inner.type == .pairResult,
                  inner.payload.first == 0 else { return [] }
            let peer = PairedPeer(key: macKey, name: macName)
            pairings.save(peer)
            state = .done
            return [.established(session, peer, paired: true)]
        case .idle, .done:
            return []
        }
    }

    private func acceptKnownMac(_ p: Packet, eph: X25519Private) -> [LinkEvent] {
        let b = [UInt8](p.payload)
        guard b.count == 46 else { return fail("Malformed reply from the Mac.") }
        guard rd(b, 40, 2) == UInt64(Secure.protocolVersion) else {
            state = .idle
            return [.versionMismatch(UInt16(rd(b, 40, 2)))]
        }
        let id = Data(b[0..<8])
        guard let peer = pairings.peer(id: id), let macKey = peer.key,
              let macEph = try? X25519Public(rawRepresentation: Data(b[8..<40])),
              let session = try? SecureKeys.derive(isPhone: true, staticKey: identity, ephemeral: eph,
                                                   peerStatic: macKey, peerEphemeral: macEph)
        else {
            return fail("This iPhone is not paired with that Mac. Forget it on the Mac and pair again.")
        }
        session.peerCaps = rd(b, 42, 4).u32
        state = .done
        return [.established(session, peer, paired: false)]
    }

    private func rejected(_ p: Packet, now: Double) -> [LinkEvent] {
        let b = [UInt8](p.payload)
        guard b.count == 3 else { return fail("Malformed reject from the Mac.") }
        switch b[0] {
        case 1:   // notPaired: this iPhone is unknown to the Mac. Start pairing on the same connection.
            let nonceP = secureRandom(Secure.nonceLength)
            let commit = PairingCode.commitment(nonce: nonceP, publicKey: identity.publicKey.rawRepresentation)
            state = .committed(nonceP: nonceP, at: now)
            return [.send(SecWire.pairCommit(key: identity.publicKey.rawRepresentation, commit: commit, name: name))]
        case 2:
            state = .idle
            return [.versionMismatch(UInt16(rd(b, 1, 2)))]
        default:
            return fail("Unknown reject from the Mac.")
        }
    }

    private func pairKey(_ p: Packet, nonceP: Data) -> [LinkEvent] {
        guard p.payload.count >= 64 else { return fail("Malformed pairing message from the Mac.") }
        let b = [UInt8](p.payload)
        let macRaw = Data(b[0..<32])
        let nonceM = Data(b[32..<64])
        guard let macKey = try? X25519Public(rawRepresentation: macRaw) else {
            return fail("Pairing aborted: bad key from the Mac.")
        }
        let phoneRaw = identity.publicKey.rawRepresentation
        let code = PairingCode.make(nonceP: nonceP, nonceM: nonceM, phoneKey: phoneRaw, macKey: macRaw)
        let eph = X25519Private()
        state = .pairingHello(eph: eph, macKey: macKey, macName: nameFrom(b[64...]), nonceP: nonceP)
        return [
            .send(SecWire.pairReveal(nonce: nonceP)),
            .pairingCode(code),
            .send(SecWire.secHello(deviceID: secureDeviceID(identity.publicKey), eph: eph.publicKey.rawRepresentation)),
        ]
    }

    private func acceptPairing(_ p: Packet, eph: X25519Private, macKey: X25519Public, macName: String) -> [LinkEvent] {
        let b = [UInt8](p.payload)
        guard b.count == 46, rd(b, 40, 2) == UInt64(Secure.protocolVersion) else {
            return fail("Pairing aborted: version or format mismatch.")
        }
        guard Data(b[0..<8]) == secureDeviceID(macKey),
              let macEph = try? X25519Public(rawRepresentation: Data(b[8..<40])),
              let session = try? SecureKeys.derive(isPhone: true, staticKey: identity, ephemeral: eph,
                                                   peerStatic: macKey, peerEphemeral: macEph)
        else {
            return fail("Pairing aborted: the Mac's key does not match.")
        }
        session.peerCaps = rd(b, 42, 4).u32
        state = .pairingSession(session, macKey: macKey, macName: macName)
        return []
    }

    private func fail(_ msg: String) -> [LinkEvent] {
        state = .idle
        return [.failed(msg)]
    }
}

// MARK: - Mac (responder)

/// Mac side of one connection (one transport). Handles pairing (with the Allow/Deny decision from the UI)
/// and the session handshake for paired phones. Not thread-safe: the owner calls it from one queue.
public final class MacHandshake {
    private enum Stage { case idle, keySent, prompting, done }

    private struct Pending {
        var phoneRaw: Data
        var phoneName: String
        var commit: Data
        var nonceM: Data
        var code = ""
        var startedAt: Double
        var phoneEph: X25519Public?
        var decision: Bool?          // set by decide(_:) when the user answers
        var phoneCaps: UInt32 = 0    // from the phone's secHello (sent after the reveal)
    }

    private let identity: X25519Private
    private let pairings: PairingStore
    private let name: String
    private var stage: Stage = .idle
    private var pending: Pending?
    private var attempts: [Double] = []   // pairing attempts (pairCommit accepted) in the last minute

    public init(identity: X25519Private, pairings: PairingStore, name: String) {
        self.identity = identity
        self.pairings = pairings
        self.name = name
    }

    public func receive(_ p: Packet, now: Double) -> [LinkEvent] {
        if p.type == .hello { return [.legacyPeer] }
        guard stage != .done else { return [] }
        switch p.type {
        case .pairCommit: return pairCommit(p, now: now)
        case .pairReveal: return pairReveal(p, now: now)
        case .secHello: return secHello(p, now: now)
        default: return []
        }
    }

    /// The user's answer to `.pairingPrompt`. Allow stores the phone and completes the handshake once its hello is in.
    public func decide(allow: Bool, now: Double) -> [LinkEvent] {
        guard stage == .prompting, var pend = pending else { return [] }
        if now - pend.startedAt > Secure.pairingWindow || !allow {
            return endPairing(sendDenied: true, reason: allow ? "Pairing timed out." : "Pairing denied.")
        }
        guard let phoneKey = X25519Public(raw: pend.phoneRaw) else {
            return endPairing(sendDenied: true, reason: "Pairing aborted: bad key.")
        }
        pairings.save(PairedPeer(key: phoneKey, name: pend.phoneName))
        pend.decision = true
        pending = pend
        guard let eph = pend.phoneEph else { return [] }
        return complete(pend, phoneEph: eph)
    }

    /// Call periodically: expires an unanswered pairing after 60 s.
    public func tick(now: Double) -> [LinkEvent] {
        guard let pend = pending, stage == .keySent || stage == .prompting,
              now - pend.startedAt > Secure.pairingWindow else { return [] }
        return endPairing(sendDenied: true, reason: "Pairing timed out.")
    }

    private func pairCommit(_ p: Packet, now: Double) -> [LinkEvent] {
        guard p.payload.count >= 64 else { return [] }
        let b = [UInt8](p.payload)
        attempts = attempts.filter { now - $0 < 60 }
        guard attempts.count < Secure.pairingAttemptsPerMinute else {
            stage = .idle
            pending = nil
            return [.send(SecWire.pairResult(ok: false)), .pairingEnded("Too many pairing attempts. Wait a minute.")]
        }
        attempts.append(now)
        guard X25519Public(raw: Data(b[0..<32])) != nil else {
            return [.send(SecWire.pairResult(ok: false)), .pairingEnded("Pairing aborted: bad key from the iPhone.")]
        }
        let nonceM = secureRandom(Secure.nonceLength)
        let macRaw = identity.publicKey.rawRepresentation
        pending = Pending(phoneRaw: Data(b[0..<32]), phoneName: nameFrom(b[64...]), commit: Data(b[32..<64]),
                          nonceM: nonceM, startedAt: now)
        stage = .keySent
        return [.send(SecWire.pairKey(key: macRaw, nonce: nonceM, name: name))]
    }

    private func pairReveal(_ p: Packet, now: Double) -> [LinkEvent] {
        guard stage == .keySent, var pend = pending else { return [] }
        if now - pend.startedAt > Secure.pairingWindow {
            return endPairing(sendDenied: true, reason: "Pairing timed out.")
        }
        guard p.payload.count == Secure.nonceLength else { return endPairing(sendDenied: true, reason: "Pairing aborted: malformed reveal.") }
        let nonceP = p.payload
        guard PairingCode.commitment(nonce: nonceP, publicKey: pend.phoneRaw) == pend.commit else {
            return endPairing(sendDenied: true, reason: "Pairing aborted: commitment mismatch.")
        }
        pend.code = PairingCode.make(nonceP: nonceP, nonceM: pend.nonceM, phoneKey: pend.phoneRaw,
                                     macKey: identity.publicKey.rawRepresentation)
        pending = pend
        stage = .prompting
        return [.pairingPrompt(code: pend.code, peerName: pend.phoneName)]
    }

    private func secHello(_ p: Packet, now: Double) -> [LinkEvent] {
        guard p.payload.count == 46 else { return [] }
        let b = [UInt8](p.payload)
        let version = UInt16(rd(b, 0, 2))
        let id = Data(b[6..<14])
        let phoneEph: X25519Public
        do { phoneEph = try X25519Public(rawRepresentation: Data(b[14..<46])) } catch { return [] }

        // Pairing in progress for this phone: this hello belongs to it.
        if let pend = pending, stage == .keySent || stage == .prompting,
           id == Data(SHA256.hash(data: pend.phoneRaw).prefix(8)) {
            guard version == Secure.protocolVersion else {
                return endPairing(sendDenied: false, reason: "Pairing stopped: the iPhone app is a different version.",
                                  extra: [.send(SecWire.secReject(reason: 2, version: Secure.protocolVersion)),
                                          .versionMismatch(version)])
            }
            var updated = pend
            updated.phoneEph = phoneEph
            updated.phoneCaps = rd(b, 2, 4).u32
            pending = updated
            if updated.decision == true { return complete(updated, phoneEph: phoneEph) }
            return []
        }

        // Normal session: the phone must be paired.
        guard let peer = pairings.peer(id: id), let phoneKey = peer.key else {
            return [.send(SecWire.secReject(reason: 1, version: Secure.protocolVersion))]
        }
        guard version == Secure.protocolVersion else {
            return [.send(SecWire.secReject(reason: 2, version: Secure.protocolVersion)), .versionMismatch(version)]
        }
        let eph = X25519Private()
        guard let session = try? SecureKeys.derive(isPhone: false, staticKey: identity, ephemeral: eph,
                                                   peerStatic: phoneKey, peerEphemeral: phoneEph)
        else { return [] }
        session.peerCaps = rd(b, 2, 4).u32
        stage = .done
        return [
            .send(SecWire.secAccept(deviceID: secureDeviceID(identity.publicKey), eph: eph.publicKey.rawRepresentation)),
            .established(session, peer, paired: false),
        ]
    }

    /// Sends secAccept and the sealed pairResult(ok), then the session is live.
    private func complete(_ pend: Pending, phoneEph: X25519Public) -> [LinkEvent] {
        guard let phoneKey = X25519Public(raw: pend.phoneRaw) else {
            return endPairing(sendDenied: true, reason: "Pairing aborted: bad key.")
        }
        let eph = X25519Private()
        guard let session = try? SecureKeys.derive(isPhone: false, staticKey: identity, ephemeral: eph,
                                                   peerStatic: phoneKey, peerEphemeral: phoneEph),
              let sealed = session.seal(SecWire.pairResult(ok: true))
        else { return endPairing(sendDenied: true, reason: "Pairing aborted.") }
        session.peerCaps = pend.phoneCaps
        let peer = PairedPeer(key: phoneKey, name: pend.phoneName)
        pending = nil
        stage = .done
        return [
            .send(SecWire.secAccept(deviceID: secureDeviceID(identity.publicKey), eph: eph.publicKey.rawRepresentation)),
            .send(sealed),
            .established(session, peer, paired: true),
        ]
    }

    private func endPairing(sendDenied: Bool, reason: String, extra: [LinkEvent] = []) -> [LinkEvent] {
        pending = nil
        stage = .idle
        var out: [LinkEvent] = extra
        if sendDenied { out.append(.send(SecWire.pairResult(ok: false))) }
        out.append(.pairingEnded(reason))
        return out
    }
}

private extension X25519Public {
    /// Convenience for stored raw bytes (nil when malformed).
    init?(raw: Data) { try? self.init(rawRepresentation: raw) }
}

// MARK: - Transport wrapper

/// Wraps a raw (plain) transport after the handshake: every send is sealed, every incoming sealed packet is opened.
/// The owner routes raw packets into `receive(_:)` and keeps ownership of `inner`.
final class SecureTransport: Transport {
    let inner: Transport
    let session: SecureSession
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    init(inner: Transport, session: SecureSession) {
        self.inner = inner
        self.session = session
    }

    var kind: String { inner.kind }

    func send(_ p: Packet) {
        guard let sealed = session.seal(p) else { return }
        inner.send(sealed)
    }

    func close() { inner.close() }

    /// Called with every raw packet that arrives after the handshake. Unauthenticated packets are dropped.
    func receive(raw: Packet) {
        guard let inner = session.open(raw) else { return }
        onPacket?(inner)
    }
}
