// Transports carry shared Packet values. Both implementations run their NWConnection on the
// queue passed in (the Session queue), so every callback is serialized with Session state.
import Foundation
import Network

protocol Transport: AnyObject {
    var kind: String { get }
    var onPacket: ((Packet) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func send(_ p: Packet)
    func close()
}

/// Wi-Fi: one Packet per UDP datagram.
final class UDPTransport: Transport {
    let kind = "Wi-Fi"
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    private let conn: NWConnection
    private let queue: DispatchQueue
    private var closed = false

    init(endpoint: NWEndpoint, queue: DispatchQueue) {
        self.queue = queue
        self.conn = NWConnection(to: endpoint, using: .udp)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.fail()
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive()
    }

    func send(_ p: Packet) {
        guard !closed else { return }
        conn.send(content: p.encode(), completion: .contentProcessed({ _ in }))
    }

    func close() {
        guard !closed else { return }
        closed = true
        onClose = nil
        onPacket = nil
        conn.cancel()
    }

    private func receive() {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self, !self.closed else { return }
            if let d = data, let p = Packet.decode(d) {
                self.onPacket?(p)
            }
            if error != nil {
                self.fail()
                return
            }
            self.receive()
        }
    }

    /// Connection died on its own: notify the owner once.
    private func fail() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        let cb = onClose
        onClose = nil
        onPacket = nil
        cb?()
    }
}

/// USB: TCP stream through usbmuxd, length-prefixed with StreamFramer.
final class TCPTransport: Transport {
    let kind = "USB"
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    private let conn: NWConnection
    private let queue: DispatchQueue
    private let deframer = StreamFramer.Deframer()
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.queue = queue
        self.conn = connection
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.fail()
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive()
    }

    func send(_ p: Packet) {
        guard !closed else { return }
        conn.send(content: StreamFramer.frame(p), completion: .contentProcessed({ _ in }))
    }

    func close() {
        guard !closed else { return }
        closed = true
        onClose = nil
        onPacket = nil
        conn.cancel()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let d = data, !d.isEmpty {
                for p in self.deframer.append(d) {
                    self.onPacket?(p)
                }
            }
            if error != nil || isComplete {
                self.fail()
                return
            }
            self.receive()
        }
    }

    private func fail() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        let cb = onClose
        onClose = nil
        onPacket = nil
        cb?()
    }
}
