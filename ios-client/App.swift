// App entry point. AppModel owns the long-lived objects: Bonjour browser, USB listener, and the session.
import Combine
import SwiftUI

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
    }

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
