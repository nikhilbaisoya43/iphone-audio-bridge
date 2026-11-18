// Finds Macs advertising IAB.serviceType over Bonjour (Wi-Fi path).
import Combine
import Foundation
import Network

struct MacEndpoint: Identifiable, Equatable {
    let name: String
    let endpoint: NWEndpoint

    var id: String { name }

    static func == (a: MacEndpoint, b: MacEndpoint) -> Bool { a.name == b.name }
}

final class Browser: ObservableObject {
    @Published private(set) var macs: [MacEndpoint] = []
    @Published private(set) var failure: String?

    private var browser: NWBrowser?
    /// Set while a session is active. No browser runs then, and deferred restarts are ignored.
    private var paused = false

    /// Starts browsing; results are delivered on the main queue.
    func start() {
        guard browser == nil, !paused else { return }
        let b = NWBrowser(for: .bonjour(type: IAB.serviceType, domain: nil), using: .udp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var seen = Set<String>()
            var list: [MacEndpoint] = []
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint, !seen.contains(name) else { continue }
                seen.insert(name)
                list.append(MacEndpoint(name: name, endpoint: r.endpoint))
            }
            list.sort { $0.name < $1.name }
            self?.macs = list
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self = self, let b = b, b === self.browser else { return }
            switch state {
            case .ready:
                self.failure = nil
            case .waiting(let error):
                // Local Network access denied: the browser waits forever. Say so instead of "Searching...".
                if Browser.isPermissionError(error) { self.failure = Browser.localNetworkMessage }
            case .failed(let error):
                self.failure = Browser.isPermissionError(error)
                    ? Browser.localNetworkMessage
                    : "Local network search failed: \(error)"
                // Typically "defunct connection" after the app was suspended: recreate it.
                self.restart(after: 1)
            default:
                break
            }
        }
        b.start(queue: .main)
        browser = b
    }

    static let localNetworkMessage = "Allow Local Network access for Audio Bridge in Settings"

    /// kDNSServiceErr_PolicyDenied (-65570) is what iOS reports when Local Network access is off.
    static func isPermissionError(_ e: NWError) -> Bool {
        switch e {
        case .dns(let code): return code == -65570
        case .posix(let code): return code == .EPERM || code == .EACCES
        default: return false
        }
    }

    /// Stops browsing (main queue). Used while a session is active to save battery.
    func stop() {
        paused = true
        browser?.cancel()
        browser = nil
    }

    /// Resumes browsing after `stop()` (main queue).
    func resume() {
        paused = false
        start()
    }

    /// Throws away the current browser and starts a fresh one. Call when the app becomes active:
    /// iOS kills mDNS connections of suspended apps.
    func restart(after delay: Double = 0) {
        browser?.cancel()
        browser = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.start() }
    }
}
