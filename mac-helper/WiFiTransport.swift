import Foundation
import Network

/// Wi-Fi side: a UDP listener advertised over Bonjour. Each UDP flow is one `WiFiPeer`.
/// Peers only become a session once they send `.hello` (AppState decides).
final class WiFiTransport {
    /// Called on the network queue for every new peer, before any of its datagrams are delivered.
    var onPeer: ((WiFiPeer) -> Void)?

    private let queue = DispatchQueue(label: "wifi.net")
    private var listener: NWListener?

    func start() {
        queue.async { self.open() }
    }

    private func open() {
        do {
            let l = try NWListener(using: .udp)   // any port
            l.service = NWListener.Service(name: Host.current().localizedName, type: IAB.serviceType)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                if case .failed = state {
                    self.listener?.cancel()
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 3) { self.open() }
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            queue.asyncAfter(deadline: .now() + 3) { self.open() }
        }
    }

    private func accept(_ conn: NWConnection) {
        let peer = WiFiPeer(conn)
        onPeer?(peer)                 // handlers are installed here, before any receive starts
        peer.start(queue: queue)
    }
}

/// One UDP flow from a phone. One datagram = one Packet.
final class WiFiPeer: Transport {
    let kind = "Wi-Fi"
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    private let conn: NWConnection
    private let lock = NSLock()
    private var closed = false

    init(_ conn: NWConnection) {
        self.conn = conn
    }

    func start(queue: DispatchQueue) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        conn.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if error != nil {
                self.finish()
                return
            }
            if let d = data, let p = Packet.decode(d) {
                self.onPacket?(p)
            }
            if !self.isClosed { self.receiveNext() }
        }
    }

    private var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func send(_ p: Packet) {
        conn.send(content: p.encode(), completion: .contentProcessed { _ in })
    }

    func close() {
        conn.cancel()
        finish()
    }

    private func finish() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        let cb = onClose
        onClose = nil
        onPacket = nil
        cb?()
    }
}
