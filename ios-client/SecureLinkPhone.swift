// Phone side of the secure link: runs PhoneHandshake on one raw transport, then hands Session a SecureTransport.
// Everything runs on the session queue, where the raw transports deliver their packets.
import Foundation

final class PhoneLink {
    private let raw: Transport
    private let handshake: PhoneHandshake
    private let queue: DispatchQueue
    private var secure: SecureTransport?
    private var closed = false
    /// Called on the session queue.
    var onEvent: ((PhoneLink, LinkEvent) -> Void)?

    init(raw: Transport, handshake: PhoneHandshake, queue: DispatchQueue) {
        self.raw = raw
        self.handshake = handshake
        self.queue = queue
    }

    /// The sealed transport once the handshake has established a session.
    var secureTransport: SecureTransport? { secure }

    /// Session queue. Sends the first secHello and starts the reply timeout.
    func start() {
        process(handshake.start(now: clock()))
        scheduleTick()
    }

    /// Session queue. Called with every raw packet.
    func receive(_ p: Packet) {
        guard !closed else { return }
        if let s = secure {
            s.receive(raw: p)
        } else {
            process(handshake.receive(p, now: clock()))
        }
    }

    /// Session queue. The raw transport closed on its own (no handshake event is needed once a session runs).
    func rawClosed() {
        guard !closed else { return }
        closed = true
        if let s = secure {
            s.onClose?()
        } else {
            onEvent?(self, .failed("Connection closed"))
        }
    }

    /// Closes the raw transport. Used by the owner after a failure or a refusal.
    func close() {
        closed = true
        raw.close()
    }

    private func process(_ events: [LinkEvent]) {
        for e in events {
            switch e {
            case .send(let p):
                raw.send(p)
            case .established(let session, _, _):
                secure = SecureTransport(inner: raw, session: session)
                onEvent?(self, e)
            default:
                onEvent?(self, e)
            }
        }
    }

    /// Pairing and reply steps time out on the session queue (a lost datagram or an old Mac).
    private func scheduleTick() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, !self.closed, self.secure == nil else { return }
            self.process(self.handshake.tick(now: clock()))
            self.scheduleTick()
        }
    }

    private func clock() -> Double { ProcessInfo.processInfo.systemUptime }
}
