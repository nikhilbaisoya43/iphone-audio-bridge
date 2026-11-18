// App entry point. AppModel owns the long-lived objects: Bonjour browser, USB listener, and the session.
import Combine
import SwiftUI
import UIKit

final class AppModel: ObservableObject {
    let session = Session()
    let browser = Browser()
    private let usb = USBListener()

    init() {
        usb.onConnection = { [weak self] conn in
            guard let self = self else { return }
            let t = TCPTransport(connection: conn, queue: self.session.queue)
            self.session.connect(t, macName: nil)
        }
        usb.start()
        browser.start()
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.usb.restart()       // listener may have gone stale while suspended
            self?.browser.restart()   // same for the Bonjour browser ("defunct connection")
        }
    }

    private var activeObserver: NSObjectProtocol?

    func connect(_ mac: MacEndpoint) {
        let t = UDPTransport(endpoint: mac.endpoint, queue: session.queue)
        session.connect(t, macName: mac.name)
    }

    func disconnect() {
        session.disconnect()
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
                onConnect: { model.connect($0) },
                onDisconnect: { model.disconnect() })
        }
    }
}
