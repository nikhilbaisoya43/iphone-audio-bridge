import Foundation

/// One raw transport (Wi-Fi peer or USB stream) before and during its secure handshake.
/// Everything here runs on the main queue (AppState hops packets there).
/// Before the handshake completes, raw packets go to MacHandshake. After it, they go to `secure`.
final class MacLink {
    let raw: HelperTransport
    private let handshake: MacHandshake
    /// Set once the handshake has established a session. Every later raw packet goes through it.
    private(set) var secure: SecureTransport?
    /// Main queue. Pairing prompts, pairing end, established, legacy peers and failures reach AppState here.
    var onEvent: ((MacLink, LinkEvent) -> Void)?

    init(raw: HelperTransport, handshake: MacHandshake) {
        self.raw = raw
        self.handshake = handshake
    }

    /// Called with every raw packet from the transport.
    func receive(_ p: Packet, now: Double) {
        if let s = secure {
            s.receive(raw: p)
        } else {
            process(handshake.receive(p, now: now))
        }
    }

    /// The user's Allow / Deny for the pairing prompt.
    func decide(allow: Bool, now: Double) {
        process(handshake.decide(allow: allow, now: now))
    }

    /// Expires a pairing that nobody answered.
    func tick(now: Double) {
        process(handshake.tick(now: now))
    }

    private func process(_ events: [LinkEvent]) {
        for e in events {
            switch e {
            case .send(let p):
                raw.send(p)
            case .established(let session, _, _):
                // The handshake sent its last packets raw; from here on the transport seals everything.
                secure = SecureTransport(inner: raw, session: session)
                onEvent?(self, e)
            default:
                onEvent?(self, e)
            }
        }
    }
}

/// So `deliverBye` can wait for a sealed `.bye` to be written, the same as for the plain transports.
extension SecureTransport: HelperTransport {
    var isClosed: Bool { (inner as? HelperTransport)?.isClosed ?? false }

    func sendAndWait(_ p: Packet, timeout: TimeInterval) {
        guard let h = inner as? HelperTransport, let sealed = session.seal(p) else {
            send(p)
            return
        }
        h.sendAndWait(sealed, timeout: timeout)
    }
}
