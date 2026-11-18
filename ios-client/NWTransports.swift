// Transports carry shared Packet values. Both implementations run their NWConnection on the
// queue passed in (the Session queue), so every callback is serialized with Session state.
// The Transport protocol itself lives in shared/Transport.swift.
import Foundation
import Network

/// Connection plumbing shared by both transports: state handling, close, and a single failure notification.
class NWTransportBase {
    var onPacket: ((Packet) -> Void)?
    var onClose: (() -> Void)?

    let conn: NWConnection
    let queue: DispatchQueue
    var closed = false

    init(conn: NWConnection, queue: DispatchQueue) {
        self.conn = conn
        self.queue = queue
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.fail()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func close() {
        guard !closed else { return }
        closed = true
        onClose = nil
        onPacket = nil
        conn.cancel()
    }

    /// Connection died on its own: notify the owner once.
    func fail() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        let cb = onClose
        onClose = nil
        onPacket = nil
        cb?()
    }
}

/// Wi-Fi: one Packet per UDP datagram.
final class UDPTransport: NWTransportBase, Transport {
    let kind = "Wi-Fi"

    init(endpoint: NWEndpoint, queue: DispatchQueue) {
        super.init(conn: NWConnection(to: endpoint, using: .udp), queue: queue)
        receive()
    }

    func send(_ p: Packet) {
        guard !closed else { return }
        conn.send(content: p.encode(), completion: .contentProcessed({ _ in }))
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
}

/// USB: TCP stream through usbmuxd, length-prefixed with StreamFramer.
final class TCPTransport: NWTransportBase, Transport {
    let kind = "USB"
    private let deframer = StreamFramer.Deframer()

    init(connection: NWConnection, queue: DispatchQueue) {
        super.init(conn: connection, queue: queue)
        receive()
    }

    func send(_ p: Packet) {
        guard !closed else { return }
        conn.send(content: StreamFramer.frame(p), completion: .contentProcessed({ _ in }))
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
}
