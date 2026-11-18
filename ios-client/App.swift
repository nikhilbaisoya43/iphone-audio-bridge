// App entry point. AppModel owns the long-lived objects: Bonjour browser, USB listener, and the session.
import Combine
import SwiftUI
import UIKit

/// Pairing and paired-Mac state for the UI. Changed on the main queue.
final class PairingUI: ObservableObject {
    @Published var code: String?          // the 6-digit code to check against the Mac
    @Published var note: String?          // last pairing or security message
    @Published var connecting = false
    @Published var pairedMacs: [PairedPeer] = []
}

final class AppModel: ObservableObject {
    let session = Session()
    let browser = Browser()
    let pairingUI = PairingUI()
    private let usb = USBListener()
    private let pairings: PairingStore = KeychainPairingStore()
    /// nil when the Keychain identity cannot be created: connections are then refused with a message.
    private let identity: X25519Private?

    init() {
        identity = try? KeychainIdentityStore().identity()
        pairingUI.pairedMacs = pairings.allPeers()
        // Bonjour browsing only while no session is active (phase is published on main).
        phaseObserver = session.$phase.sink { [weak self] phase in
            if phase == .idle { self?.browser.resume() } else { self?.browser.stop() }
        }
        usb.onConnection = { [weak self] conn in
            guard let self = self else { return }
            let t = TCPTransport(connection: conn, queue: self.session.queue)
            self.session.queue.async { self.startLink(t, macName: nil) }
        }
        usb.start()
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.usb.restart()       // listener may have gone stale while suspended
            self?.browser.restart()   // same for the Bonjour browser ("defunct connection")
            self?.session.audio.appDidBecomeActive()   // retry a mic request waiting for an unlocked phone
        }
    }

    private var activeObserver: NSObjectProtocol?
    private var phaseObserver: AnyCancellable?

    func connect(_ mac: MacEndpoint) {
        let t = UDPTransport(endpoint: mac.endpoint, queue: session.queue)
        session.queue.async { self.startLink(t, macName: mac.name) }
    }

    func disconnect() {
        session.disconnect()
    }

    /// Removes a paired Mac. The next connection to it pairs again.
    func forget(_ peer: PairedPeer) {
        pairings.remove(id: peer.id)
        pairingUI.pairedMacs = pairings.allPeers()
    }

    // MARK: - Links (session queue)

    /// Runs the phone handshake on a raw transport. The session starts only when it establishes.
    private func startLink(_ raw: Transport, macName: String?) {
        guard let identity = identity else {
            publish { self.pairingUI.note = "Keychain unavailable: pairing is off." }
            raw.close()
            return
        }
        let handshake = PhoneHandshake(identity: identity, pairings: pairings, name: UIDevice.current.name)
        let link = PhoneLink(raw: raw, handshake: handshake, queue: session.queue)
        link.onEvent = { [weak self] l, e in self?.linkEvent(l, e) }
        raw.onPacket = { p in link.receive(p) }      // strong: the link lives as long as its transport
        raw.onClose = { link.rawClosed() }
        publish { self.pairingUI.note = nil; self.pairingUI.connecting = true }
        link.start()
    }

    private func linkEvent(_ link: PhoneLink, _ e: LinkEvent) {
        switch e {
        case .send, .pairingPrompt, .legacyPeer:
            break   // .send is written by PhoneLink; the phone never shows a Mac-side prompt
        case .pairingCode(let code):
            publish { self.pairingUI.code = code; self.pairingUI.note = nil }
        case .pairingEnded(let reason):
            publish { self.pairingUI.code = nil; self.pairingUI.connecting = false; self.pairingUI.note = reason }
            link.close()
        case .established(_, let peer, let paired):
            guard let secure = link.secureTransport else { return }
            publish {
                self.pairingUI.code = nil
                self.pairingUI.connecting = false
                self.pairingUI.note = paired ? "Paired with \(peer.name)" : nil
                self.pairingUI.pairedMacs = self.pairings.allPeers()
            }
            session.connect(secure, macName: peer.name, nowPlaying: secure.session.peerCaps & IAB.capNowPlaying != 0)
        case .versionMismatch:
            publish {
                self.pairingUI.code = nil
                self.pairingUI.connecting = false
                self.pairingUI.note = "Update the Mac app (v\(Secure.protocolVersion) needed)"
            }
            link.close()
        case .failed(let msg):
            publish { self.pairingUI.code = nil; self.pairingUI.connecting = false; self.pairingUI.note = msg }
            link.close()
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}

@main
struct IPhoneAudioClientApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(
                session: model.session,
                browser: model.browser,
                audio: model.session.audio,
                pairingUI: model.pairingUI,
                onConnect: { model.connect($0) },
                onDisconnect: { model.disconnect() },
                onForget: { model.forget($0) })
        }
    }
}
