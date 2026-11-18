// Minimal UI: nearby Macs, connection status, Mac-synced volume, and a wired-earphones hint.
import SwiftUI

struct ContentView: View {
    @ObservedObject var session: Session
    @ObservedObject var browser: Browser
    @ObservedObject var audio: AudioEngine
    let onConnect: (MacEndpoint) -> Void
    let onDisconnect: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("Status") {
                    Text(statusText)
                    if let mode = session.modeLabel {
                        Text("Mode: \(mode)")
                    }
                    if let rtt = session.rttMs {
                        Text("Round trip: \(rtt) ms")
                    }
                    if !audio.hasWiredOutput {
                        Label("Plug in wired earphones", systemImage: "headphones")
                    }
                    if audio.micOn {
                        Text("🎙 Mic in use by Mac").foregroundColor(.red)
                    }
                    if audio.micPending {
                        Text("Mic waiting — unlock iPhone").foregroundColor(.orange)
                    }
                    if let err = session.lastError ?? audio.lastError {
                        Text(err).foregroundColor(.red)
                    }
                    if session.phase != .idle {
                        Button("Disconnect", role: .destructive, action: onDisconnect)
                    }
                }

                Section("Volume") {
                    Slider(
                        value: Binding(
                            get: { Double(session.volume) },
                            set: { session.setVolume(Float($0)) }),
                        in: 0...1)
                }

                Section {
                    Toggle("Echo & noise cancellation", isOn: Binding(
                        get: { audio.callMode },
                        set: { audio.setCallMode($0) }))
                } footer: {
                    Text("On = iPhone echo and noise cancellation, phone-call sound quality. Off = full stereo quality (best with wired earphones). Applies only while the Mac uses the iPhone mic.")
                }

                Section("Macs on Wi-Fi") {
                    if browser.macs.isEmpty {
                        if let f = browser.failure {
                            Text(f).foregroundColor(.red)
                        } else {
                            Text("Searching...").foregroundColor(.secondary)
                        }
                    }
                    ForEach(browser.macs) { mac in
                        Button(mac.name) { onConnect(mac) }
                    }
                    if !browser.macs.isEmpty, let f = browser.failure {
                        Text(f).foregroundColor(.red)
                    }
                }

                Section {
                    Text("USB: plug the cable in and the Mac connects automatically.")
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Mac Audio")
        }
    }

    private var statusText: String {
        switch session.phase {
        case .idle:
            return "Not connected"
        case .connecting:
            return "Connecting via \(session.kind ?? "?")..."
        case .streaming:
            return "Connected to \(session.macName ?? "Mac") via \(session.kind ?? "?")"
        }
    }
}
