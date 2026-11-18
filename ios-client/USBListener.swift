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
            let l = try NWListener(using: .tcp, on: usbPort)
            l.newConnectionHandler = { [weak self] conn in
                self?.onConnection?(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    self?.restartLater()
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            restartLater()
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
