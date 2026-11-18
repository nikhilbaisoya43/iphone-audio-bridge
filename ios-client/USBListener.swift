// Listens on TCP IAB.usbPort. usbmuxd forwards the Mac's USB connection to this port while the app is alive.
import Foundation
import Network

final class USBListener {
    /// Called on the listener queue for each incoming connection (not yet started).
    var onConnection: ((NWConnection) -> Void)?

    private let queue = DispatchQueue(label: "iab.usb.listener")
    private var listener: NWListener?

    /// Safe to call from any thread; idempotent.
    func start() {
        queue.async { self.startOnQueue() }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        let port: NWEndpoint.Port? = NWEndpoint.Port(rawValue: IAB.usbPort)
        guard let usbPort = port else { return }
        do {
            // Loopback only: usbmuxd delivers the USB connection to the phone's loopback. Without this the
            // listener accepts LAN peers too, who could send hello + mode(micNeeded) and hear the mic.
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            let l = try NWListener(using: params, on: usbPort)
            l.newConnectionHandler = { [weak self] conn in
                self?.onConnection?(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .waiting: self?.restartLater()
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            restartLater()
        }
    }

    /// iOS silently invalidates listening sockets while the app is suspended (locked phone, no
    /// active stream). Call when the app becomes active to get a fresh listener. Accepted
    /// connections are not affected.
    func restart() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.startOnQueue()
        }
    }

    private func restartLater() {
        listener?.cancel()
        listener = nil
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.startOnQueue()
        }
    }
}
