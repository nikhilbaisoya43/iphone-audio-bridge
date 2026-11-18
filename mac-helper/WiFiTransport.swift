import Foundation
import Network

/// Wi-Fi side: a UDP listener advertised over Bonjour. Each UDP flow is one `WiFiPeer`.
/// Peers only become a session once they send `.hello` (AppState decides).
final class WiFiTransport {
    /// Called on the network queue for every new peer, before any of its datagrams are delivered.
    var onPeer: ((WiFiPeer) -> Void)?

    private let queue = DispatchQueue(label: "wifi.net")
    private var listener: NWListener?
    /// Strong refs: nothing else owns a peer, and its receive loop only holds it weakly.
    /// Without this the peer is freed right after accept() and every datagram is dropped.
    private var peers: [ObjectIdentifier: WiFiPeer] = [:]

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

    /// Runs on `queue`.
    private func accept(_ conn: NWConnection) {
        let peer = WiFiPeer(conn, queue: queue)
        let id = ObjectIdentifier(peer)
        peers[id] = peer
        // Runs on the peer's queue, which is this queue.
        peer.onFinished = { [weak self] in self?.peers[id] = nil }
        onPeer?(peer)                 // handlers are installed here, before any receive starts
        peer.start()
        // A flow that never says hello (or a stale one) is dropped after 15 s of silence.
        peer.armIdleTimeout(seconds: 15)
    }
}

/// One UDP flow from a phone. One datagram = one Packet.
/// Threading: `onPacket`, `onClose`, `onFinished`, `idleTimer`, `lastRx` and the receive loop are touched only
/// on `queue` (the peer's network queue). `close()` hops onto it. `send`, `sendAndWait` and `isClosed`
/// may be called from any thread.
final class WiFiPeer: HelperTransport {
    let kind = "Wi-Fi"
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?
    /// Owner-only hook (WiFiTransport), independent of onClose.
    var onFinished: (() -> Void)?

    private let conn: NWConnection
    private let queue: DispatchQueue
    private var lastRx = DispatchTime.now()     // queue
    private var idleTimer: DispatchSourceTimer? // queue
    private let lock = NSLock()
    private var closed = false                  // guarded by lock

    init(_ conn: NWConnection, queue: DispatchQueue) {
        self.conn = conn
        self.queue = queue
    }

    /// Runs on `queue`.
    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        conn.start(queue: queue)
        receiveNext()
    }

    /// Runs on `queue`.
    private func receiveNext() {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if error != nil {
                self.finish()
                return
            }
            if let d = data, let p = Packet.decode(d) {
                self.lastRx = DispatchTime.now()
                self.onPacket?(p)
            }
            if !self.isClosed { self.receiveNext() }
        }
    }

    /// Runs on `queue`.
    func armIdleTimeout(seconds: Double) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + seconds, repeating: seconds)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let idle = Double(DispatchTime.now().uptimeNanoseconds - self.lastRx.uptimeNanoseconds) / 1e9
            if idle >= seconds { self.close() }
        }
        idleTimer = t
        t.resume()
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func send(_ p: Packet) {
        conn.send(content: p.encode(), completion: .contentProcessed { _ in })
    }

    /// Sends `p` and blocks the caller until NWConnection reports it processed, or `timeout` passes.
    func sendAndWait(_ p: Packet, timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        conn.send(content: p.encode(), completion: .contentProcessed { _ in done.signal() })
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Any thread: the cancel and the teardown run on the peer's queue.
    func close() {
        queue.async { [self] in
            conn.cancel()
            finish()
        }
    }

    /// Runs on `queue`.
    private func finish() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        idleTimer?.cancel()
        idleTimer = nil
        let cb = onClose
        let fin = onFinished
        onClose = nil
        onPacket = nil
        onFinished = nil
        cb?()
        fin?()
    }
}
